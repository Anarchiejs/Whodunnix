//! Conduit une enquête, sans rien supposer de l'interface : terminal ou fenêtre.
//!
//! L'interface fournit un `dialogue`, avec trois méthodes :
//! - `commencer(debut: Debut) !void`
//! - `annoncer(essai: Essai) !void`, avant de lancer l'application
//! - `repondre(b: *bac.Bac) !?recherche.Reponse`, qui la lance et renvoie `null` pour recommencer

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const depot = @import("depot.zig");
const dconf = @import("dconf.zig");
const apps = @import("apps.zig");
const bac = @import("bac.zig");
const balayage = @import("balayage.zig");
const filtre = @import("filtre.zig");
const paquets = @import("paquets.zig");
const recherche = @import("recherche.zig");

/// Ce que l'utilisateur a demandé, conservé pour pouvoir reprendre plus tard.
pub const Demande = struct {
    app: ?[]const u8,
    commande: []const []const u8,
    depuis_ns: i64,
    jusqu_ns: i64,
    reseau: bool,
    ecran_separe: bool,
    approfondir: bool,
    /// Commande qui répond à la place de l'utilisateur.
    verdict: ?[]const u8,
    /// Numéros des changements examinés, dans l'ordre des essais.
    changements: []const i64 = &.{},
};

pub const Socle = struct {
    arena: Allocator,
    io: Io,
    d: *depot.Depot,
    bac: *bac.Bac,
    lecteur: dconf.Lecteur,
    regles: filtre.Regles,
    /// `null` si seule la commande de verdict est lancée.
    app: ?apps.App,
};

pub const Debut = struct {
    changements: usize,
    /// Parmi eux, ceux de l'application visée.
    prioritaires: usize,
    lancements: usize,
    /// Des réglages d'apparence ont changé.
    apparence: bool,
    /// Pour une reprise : nombre de réponses déjà données.
    reprise: ?usize,
    erreur_bureau: ?anyerror,
};

pub const Essai = struct {
    /// À partir de 1.
    numero: usize,
    etape: recherche.Etape,
    applique: []const bool,
};

pub const Issue = union(enum) {
    /// Aucun réglage suivi n'a changé.
    rien,
    interrompue,
    conclue: struct {
        conclusion: recherche.Conclusion,
        /// Numéro de chaque changement cité par la conclusion.
        ids: []const i64,

        /// Les changements à annuler pour réparer l'application, si c'est vérifié.
        pub fn aAnnuler(c: @This(), arena: Allocator) ![]const i64 {
            if (c.conclusion != .trouve or !c.conclusion.trouve.verifie) return &.{};
            const liste = try arena.alloc(i64, c.conclusion.trouve.coupables.len);
            for (c.conclusion.trouve.coupables, liste) |i, *id| id.* = c.ids[i];
            return liste;
        }
    },
};

const Changement = struct { evolution: usize, etape: usize, groupe: u32 = 0 };

/// `numero` : une enquête à reprendre.
pub fn mener(s: Socle, demande_: Demande, numero: ?i64, dialogue: anytype) !Issue {
    var demande = demande_;
    const evolutions = try s.d.evolutions(s.arena, demande.depuis_ns, demande.jusqu_ns);
    const liste = try ordonner(s.arena, evolutions);
    if (liste.len == 0) return .rien;

    const ids = try s.arena.alloc(i64, liste.len);
    const element = try s.arena.alloc(u32, liste.len);
    const groupe = try s.arena.alloc(u32, liste.len);
    const prioritaire = try s.arena.alloc(bool, liste.len);
    var prioritaires: usize = 0;
    var apparence = false;
    for (liste, 0..) |c, i| {
        const evolution = evolutions[c.evolution];
        ids[i] = evolution.etapes[c.etape].changement.id;
        element[i] = @intCast(c.evolution);
        groupe[i] = c.groupe;
        prioritaire[i] = concerne(s.app, demande, evolution.app);
        prioritaires += @intFromBool(prioritaire[i]);
        apparence = apparence or estApparence(evolution.chemin);
    }

    var debut: Debut = .{
        .changements = liste.len,
        .prioritaires = prioritaires,
        .lancements = recherche.essaisPour(if (prioritaires > 0) prioritaires else liste.len) + 3,
        .apparence = apparence,
        .reprise = null,
        .erreur_bureau = null,
    };
    var oracle: Oracle(@TypeOf(dialogue)) = .{
        .s = s,
        .dialogue = dialogue,
        .evolutions = evolutions,
        .liste = liste,
        .numero = undefined,
        .etats = try s.d.etatA(s.arena, demande.jusqu_ns),
        .cles = if (s.lecteur.lire(s.arena, s.io)) |cles| cles else |err| sans: {
            debut.erreur_bureau = err;
            break :sans null;
        },
    };
    if (numero) |n| {
        // Un changement oublié ou purgé depuis fausserait les réponses déjà données.
        if (!std.mem.eql(i64, ids, demande.changements)) return error.HistoriqueModifie;
        oracle.numero = n;
        for (try s.d.reponses(s.arena, n)) |r| {
            const reponse = std.meta.stringToEnum(recherche.Reponse, r.reponse) orelse return error.JournalAbime;
            try oracle.connues.put(s.arena, r.essai, reponse);
        }
        debut.reprise = oracle.connues.count();
    } else {
        demande.changements = ids;
        oracle.numero = try s.d.ouvrirEnquete(try std.json.Stringify.valueAlloc(s.arena, demande, .{}));
    }
    try dialogue.commencer(debut);

    const conclusion = recherche.enqueter(s.arena, .{
        .element = element,
        .groupe = groupe,
        .prioritaire = prioritaire,
    }, &oracle, demande.approfondir) catch |err| switch (err) {
        error.Quitter => return .interrompue,
        else => return err,
    };
    try s.d.finirEnquete(oracle.numero);
    return .{ .conclue = .{ .conclusion = conclusion, .ids = ids } };
}

/// Met les changements dans l'ordre du temps, ceux d'un même groupe côte à côte.
/// Un groupe : une même application, à moins de 2 secondes d'intervalle, sur 15 secondes au plus.
fn ordonner(arena: Allocator, evolutions: []const depot.Evolution) ![]Changement {
    var liste: std.ArrayList(Changement) = .empty;
    for (evolutions, 0..) |evolution, e| {
        for (0..evolution.etapes.len) |etape| try liste.append(arena, .{ .evolution = e, .etape = etape });
    }
    const Tri = struct {
        evolutions: []const depot.Evolution,
        fin: []const i64 = &.{},
        fn brut(t: @This(), c: Changement) depot.Changement {
            return t.evolutions[c.evolution].etapes[c.etape].changement;
        }
        fn parDate(t: @This(), a: Changement, b: Changement) bool {
            const x = t.brut(a);
            const y = t.brut(b);
            return if (x.date_ns != y.date_ns) x.date_ns < y.date_ns else x.id < y.id;
        }
        fn parGroupe(t: @This(), a: Changement, b: Changement) bool {
            if (a.groupe == b.groupe) return t.parDate(a, b);
            return if (t.fin[a.groupe] != t.fin[b.groupe]) t.fin[a.groupe] < t.fin[b.groupe] else a.groupe < b.groupe;
        }
    };
    std.mem.sort(Changement, liste.items, Tri{ .evolutions = evolutions }, Tri.parDate);

    const Groupe = struct { numero: u32, debut: i64 };
    var ouverts: std.StringHashMapUnmanaged(Groupe) = .empty;
    var fins: std.ArrayList(i64) = .empty;
    for (liste.items) |*c| {
        const brut = (Tri{ .evolutions = evolutions }).brut(c.*);
        const g = try ouverts.getOrPut(arena, evolutions[c.evolution].app);
        const suite = g.found_existing and
            brut.date_ns - fins.items[g.value_ptr.numero] <= 2 * std.time.ns_per_s and
            brut.date_ns - g.value_ptr.debut <= 15 * std.time.ns_per_s;
        if (!suite) {
            g.value_ptr.* = .{ .numero = @intCast(fins.items.len), .debut = brut.date_ns };
            try fins.append(arena, brut.date_ns);
        }
        c.groupe = g.value_ptr.numero;
        fins.items[c.groupe] = brut.date_ns;
    }
    std.mem.sort(Changement, liste.items, Tri{ .evolutions = evolutions, .fin = fins.items }, Tri.parGroupe);
    return liste.items;
}

/// Ce changement vient-il de l'application visée ?
pub fn concerne(app: ?apps.App, demande: Demande, nom: []const u8) bool {
    if (nom.len == 0) return false;
    if (demande.app) |a| if (std.ascii.eqlIgnoreCase(a, nom)) return true;
    const a = app orelse return false;
    for ([_][]const u8{ a.nom, a.id, apps.nomDuProgramme(a.argv) }) |autre| if (std.ascii.eqlIgnoreCase(autre, nom)) return true;
    return false;
}

fn estApparence(chemin: []const u8) bool {
    if (!std.mem.startsWith(u8, chemin, dconf.prefixe)) return std.mem.startsWith(u8, chemin, "gtk-");
    for ([_][]const u8{ "*theme*", "*font*", "*color-scheme", "*scaling*", "*cursor*" }) |motif| {
        if (filtre.correspond(motif, chemin)) return true;
    }
    return false;
}

fn Oracle(comptime Dialogue: type) type {
    return struct {
        s: Socle,
        dialogue: Dialogue,
        evolutions: []const depot.Evolution,
        liste: []const Changement,
        numero: i64,
        /// Tous les éléments, à la fin de la période.
        etats: []const depot.Etat,
        cles: ?[]const dconf.Cle,
        connues: std.StringHashMapUnmanaged(recherche.Reponse) = .empty,
        essais: usize = 0,

        const Moi = @This();

        pub fn demander(oracle: *Moi, applique: []const bool, etape: recherche.Etape) !recherche.Reponse {
            const s = oracle.s;
            const nom = try s.arena.alloc(u8, applique.len);
            for (applique, nom) |oui, *c| c.* = if (oui) '1' else '0';
            if (oracle.connues.get(nom)) |reponse| return reponse;

            oracle.essais += 1;
            try oracle.dialogue.annoncer(.{ .numero = oracle.essais, .etape = etape, .applique = applique });
            try oracle.preparer(applique);
            const reponse = while (true) {
                if (try oracle.dialogue.repondre(s.bac)) |r| break r;
            };
            try s.d.noterReponse(oracle.numero, nom, @tagName(reponse));
            try oracle.connues.put(s.arena, nom, reponse);
            return reponse;
        }

        fn preparer(oracle: *Moi, applique: []const bool) !void {
            const s = oracle.s;
            const contenus = try s.arena.alloc(depot.Contenu, oracle.evolutions.len);
            for (oracle.evolutions, contenus) |evolution, *contenu| contenu.* = evolution.base;
            // Les changements d'un même élément se suivent dans l'ordre du temps : le dernier l'emporte.
            for (oracle.liste, applique) |c, oui| {
                if (oui) contenus[c.evolution] = oracle.evolutions[c.evolution].etapes[c.etape].contenu;
            }
            var par_chemin: std.StringHashMapUnmanaged(depot.Contenu) = .empty;
            for (oracle.evolutions, contenus) |evolution, contenu| try par_chemin.put(s.arena, evolution.chemin, contenu);
            const etats = try s.arena.dupe(depot.Etat, oracle.etats);
            for (etats) |*etat| if (par_chemin.get(etat.chemin)) |contenu| {
                etat.contenu = contenu;
            };
            const cles = if (oracle.cles) |actuelles| try s.d.clesSelon(s.arena, etats, actuelles) else null;
            try s.bac.preparer(s.d, etats, cles);
        }
    };
}

/// Fichiers non suivis qui ont changé pendant la période, ceux de l'application d'abord.
pub fn fichiersEcartes(s: Socle, demande: Demande) ![]const balayage.Element {
    var config = try Io.Dir.cwd().openDir(s.io, s.lecteur.config, .{ .iterate = true });
    defer config.close(s.io);
    const elements = try balayage.parcourir(s.arena, s.io, config, s.regles);
    var trouves: std.ArrayList(balayage.Element) = .empty;
    for ([_]bool{ true, false }) |de_l_app| for (elements) |e| {
        if (e.raison == null or e.raison == .dconf or e.genre != .fichier) continue;
        if (e.mtime_ns <= demande.depuis_ns or e.mtime_ns > demande.jusqu_ns) continue;
        if (concerne(s.app, demande, e.app()) == de_l_app) try trouves.append(s.arena, e);
    };
    return trouves.items;
}

/// Une mise à jour casse aussi des applications. Ceux de l'application d'abord.
pub const Paquets = struct { proches: []const paquets.Evenement, tous: []const paquets.Evenement };

pub fn paquetsChanges(s: Socle, demande: Demande) !Paquets {
    const tous = try paquets.lire(s.arena, s.io, paquets.dossier_journaux, demande.depuis_ns, demande.jusqu_ns);
    const nom = if (s.app) |app| apps.nomDuProgramme(app.argv) else demande.app orelse "";
    var proches: std.ArrayList(paquets.Evenement) = .empty;
    for (tous) |e| if (e.concerne(nom) or e.concerne(demande.app orelse "")) try proches.append(s.arena, e);
    return .{ .proches = proches.items, .tous = tous };
}

const testing = std.testing;

fn evolutionDe(arena: Allocator, app: []const u8, dates_s: []const f64, id: *i64) !depot.Evolution {
    const etapes = try arena.alloc(depot.Evolution.Etape, dates_s.len);
    for (etapes, dates_s) |*etape, s| {
        id.* += 1;
        etape.* = .{ .contenu = .absent, .changement = .{
            .id = id.*,
            .date_ns = @trunc(s * std.time.ns_per_s),
            .type = .supprime,
            .chemin = app,
            .app = app,
            .raison = null,
            .auteur = null,
            .version = null,
        } };
    }
    return .{ .chemin = app, .app = app, .base = .inconnu, .etapes = etapes };
}

test "ordonner : les groupes restent d'un seul tenant, chaque élément dans l'ordre" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const arena = arena_.allocator();
    var id: i64 = 0;
    const evolutions = [_]depot.Evolution{
        try evolutionDe(arena, "a", &.{ 1, 2.5, 100 }, &id),
        try evolutionDe(arena, "b", &.{ 2, 3 }, &id),
        try evolutionDe(arena, "a", &.{4}, &id),
        // Sans pause pendant 20 secondes : coupé en deux.
        try evolutionDe(arena, "c", &.{ 200, 201.5, 203, 204.5, 206, 207.5, 209, 210.5, 212, 213.5, 215, 216.5, 218, 219.5 }, &id),
    };
    const liste = try ordonner(arena, &evolutions);
    try testing.expectEqual(20, liste.len);

    var vus: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var prochaine: [4]usize = @splat(0);
    for (liste, 0..) |c, i| {
        if (i == 0 or liste[i - 1].groupe != c.groupe) try testing.expect(!(try vus.getOrPut(arena, c.groupe)).found_existing);
        try testing.expectEqual(prochaine[c.evolution], c.etape);
        prochaine[c.evolution] += 1;
    }
    // b (2 à 3 s), a (1 à 4 s, sur deux fichiers), a (100 s), puis c en deux morceaux.
    try testing.expectEqual(5, vus.count());
    try testing.expectEqual(1, liste[0].evolution);
    try testing.expectEqual(liste[2].groupe, liste[4].groupe);
}
