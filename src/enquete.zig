//! Mène l'enquête : prépare chaque essai, recueille la réponse et présente le résultat.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const depot = @import("depot.zig");
const dconf = @import("dconf.zig");
const apps = @import("apps.zig");
const bac = @import("bac.zig");
const balayage = @import("balayage.zig");
const filtre = @import("filtre.zig");
const dates = @import("dates.zig");
const historique = @import("historique.zig");
const recherche = @import("recherche.zig");
const Clavier = @import("clavier.zig").Clavier;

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

pub const Outils = struct {
    arena: Allocator,
    io: Io,
    sortie: *Io.Writer,
    clavier: *Clavier,
    d: *depot.Depot,
    chemin_depot: []const u8,
    bac: *bac.Bac,
    lecteur: dconf.Lecteur,
    regles: filtre.Regles,
    /// `null` si seule la commande de verdict est lancée.
    app: ?apps.App,
};

const Changement = struct { evolution: usize, etape: usize, groupe: u32 = 0 };

/// `numero` : une enquête à reprendre.
/// Renvoie les changements à annuler pour réparer l'application, si c'est vérifié.
pub fn mener(o: Outils, demande_: Demande, numero: ?i64) ![]const i64 {
    var demande = demande_;
    const w = o.sortie;
    const evolutions = try o.d.evolutions(o.arena, demande.depuis_ns, demande.jusqu_ns);
    const liste = try ordonner(o.arena, evolutions);
    if (liste.len == 0) {
        try w.writeAll("Aucun réglage suivi n'a changé depuis ");
        try ecrireDate(w, demande.depuis_ns);
        try w.writeAll(".\n");
        try signalerEcartes(o, demande);
        return &.{};
    }

    const ids = try o.arena.alloc(i64, liste.len);
    const element = try o.arena.alloc(u32, liste.len);
    const groupe = try o.arena.alloc(u32, liste.len);
    const prioritaire = try o.arena.alloc(bool, liste.len);
    var prioritaires: usize = 0;
    var apparence = false;
    for (liste, 0..) |c, i| {
        const evolution = evolutions[c.evolution];
        ids[i] = evolution.etapes[c.etape].changement.id;
        element[i] = @intCast(c.evolution);
        groupe[i] = c.groupe;
        prioritaire[i] = concerne(o.app, demande, evolution.app);
        prioritaires += @intFromBool(prioritaire[i]);
        apparence = apparence or estApparence(evolution.chemin);
    }

    var oracle: Oracle = .{
        .o = o,
        .demande = demande,
        .evolutions = evolutions,
        .liste = liste,
        .numero = undefined,
        .etats = try o.d.etatA(o.arena, demande.jusqu_ns),
        .cles = if (o.lecteur.lire(o.arena, o.io)) |cles| cles else |err| sans: {
            try w.print("Réglages du bureau non lus ({t}) : ils resteront ceux d'aujourd'hui.\n", .{err});
            break :sans null;
        },
    };
    if (numero) |n| {
        // Un changement oublié ou purgé depuis fausserait les réponses déjà données.
        if (!std.mem.eql(i64, ids, demande.changements)) return error.HistoriqueModifie;
        oracle.numero = n;
        for (try o.d.reponses(o.arena, n)) |r| {
            const reponse = std.meta.stringToEnum(recherche.Reponse, r.reponse) orelse return error.JournalAbime;
            try oracle.connues.put(o.arena, r.essai, reponse);
        }
        try w.print("Reprise : {d} réponses déjà données.\n", .{oracle.connues.count()});
    } else {
        demande.changements = ids;
        oracle.demande = demande;
        oracle.numero = try o.d.ouvrirEnquete(try std.json.Stringify.valueAlloc(o.arena, demande, .{}));
        const a_chercher = if (prioritaires > 0) prioritaires else liste.len;
        try w.print("{d} changement{s} depuis ", .{ liste.len, if (liste.len > 1) "s" else "" });
        try ecrireDate(w, demande.depuis_ns);
        if (prioritaires > 0 and prioritaires < liste.len) try w.print(", dont {d} pour cette application", .{prioritaires});
        try w.print(".\nEnviron {d} lancements à prévoir. Rien de ce que tu y feras ne sera gardé.\n", .{recherche.essaisPour(a_chercher) + 3});
        if (apparence and !demande.ecran_separe) {
            try w.writeAll("Des réglages d'apparence ont changé. Si le problème est visuel, ajoute --ecran-separe.\n");
        }
    }

    const conclusion = recherche.enqueter(o.arena, .{
        .element = element,
        .groupe = groupe,
        .prioritaire = prioritaire,
    }, &oracle, demande.approfondir) catch |err| switch (err) {
        error.Quitter => {
            try w.writeAll("\nEnquête interrompue. Pour la reprendre : whodunnix enquete --reprendre\n");
            return &.{};
        },
        else => return err,
    };
    try o.d.finirEnquete(oracle.numero);
    try presenter(o, demande, conclusion, ids);

    if (conclusion != .trouve or !conclusion.trouve.verifie) return &.{};
    const a_annuler = try o.arena.alloc(i64, conclusion.trouve.coupables.len);
    for (conclusion.trouve.coupables, a_annuler) |i, *id| id.* = ids[i];
    return a_annuler;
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
fn concerne(app: ?apps.App, demande: Demande, nom: []const u8) bool {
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

const Oracle = struct {
    o: Outils,
    demande: Demande,
    evolutions: []const depot.Evolution,
    liste: []const Changement,
    numero: i64,
    /// Tous les éléments, à la fin de la période.
    etats: []const depot.Etat,
    cles: ?[]const dconf.Cle,
    connues: std.StringHashMapUnmanaged(recherche.Reponse) = .empty,
    essais: usize = 0,

    pub fn demander(oracle: *Oracle, applique: []const bool, etape: recherche.Etape) !recherche.Reponse {
        const o = oracle.o;
        const nom = try o.arena.alloc(u8, applique.len);
        for (applique, nom) |oui, *c| c.* = if (oui) '1' else '0';
        if (oracle.connues.get(nom)) |reponse| return reponse;

        oracle.essais += 1;
        try oracle.annoncer(applique, etape);
        const reponse = try oracle.essayer(applique);
        try o.d.noterReponse(oracle.numero, nom, @tagName(reponse));
        try oracle.connues.put(o.arena, nom, reponse);
        return reponse;
    }

    fn annoncer(oracle: *Oracle, applique: []const bool, etape: recherche.Etape) !void {
        const w = oracle.o.sortie;
        const n = std.mem.countScalar(bool, applique, true);
        try w.print("\nEssai {d}. ", .{oracle.essais});
        switch (etape) {
            .controle_avant => if (n == 0)
                try w.writeAll("Contrôle : réglages d'avant")
            else
                try w.writeAll("Contrôle : réglages d'avant pour cette application seulement"),
            .controle_apres => try w.writeAll("Contrôle : réglages actuels"),
            .recherche => |reste| try w.print("Recherche : {d} changements sur {d} appliqués (encore {d} au plus)", .{ n, applique.len, reste }),
            .verification => try w.writeAll("Vérification : réglages actuels, sans le suspect"),
            .complice => try w.writeAll("Approfondissement : le suspect a-t-il besoin d'un autre changement ?"),
        }
        try w.writeAll("\n");
        try w.flush();
    }

    fn preparer(oracle: *Oracle, applique: []const bool) !void {
        const o = oracle.o;
        const contenus = try o.arena.alloc(depot.Contenu, oracle.evolutions.len);
        for (oracle.evolutions, contenus) |evolution, *contenu| contenu.* = evolution.base;
        // Les changements d'un même élément se suivent dans l'ordre du temps : le dernier l'emporte.
        for (oracle.liste, applique) |c, oui| {
            if (oui) contenus[c.evolution] = oracle.evolutions[c.evolution].etapes[c.etape].contenu;
        }
        var par_chemin: std.StringHashMapUnmanaged(depot.Contenu) = .empty;
        for (oracle.evolutions, contenus) |evolution, contenu| try par_chemin.put(o.arena, evolution.chemin, contenu);
        const etats = try o.arena.dupe(depot.Etat, oracle.etats);
        for (etats) |*etat| if (par_chemin.get(etat.chemin)) |contenu| {
            etat.contenu = contenu;
        };
        const cles = if (oracle.cles) |actuelles| try o.d.clesSelon(o.arena, etats, actuelles) else null;
        try o.bac.preparer(o.d, etats, cles);
    }

    fn essayer(oracle: *Oracle, applique: []const bool) !recherche.Reponse {
        const o = oracle.o;
        try oracle.preparer(applique);
        while (true) {
            const reponse = if (oracle.demande.verdict) |commande|
                try oracle.verdict(commande)
            else
                try oracle.interroger(o.app.?);
            if (reponse) |r| {
                if (oracle.demande.verdict != null) try o.sortie.print("  → {s}\n", .{texteReponse(r)});
                try o.sortie.flush();
                return r;
            }
        }
    }

    /// Comme avec `git bisect run` : 0 ça marche, 125 on ne sait pas, le reste ça casse.
    fn verdict(oracle: *Oracle, commande: []const u8) !?recherche.Reponse {
        const o = oracle.o;
        var essai = try o.bac.demarrer(.{ .nom = commande, .argv = &.{ "/bin/sh", "-c", commande } });
        const limite_ms = 120_000;
        const debut = Io.Timestamp.now(o.io, .awake).toMilliseconds();
        while (essai.vivant()) {
            if (Io.Timestamp.now(o.io, .awake).toMilliseconds() - debut > limite_ms) {
                essai.arreter();
                try o.sortie.writeAll("  Le test dure plus de 2 minutes, il est arrêté.\n");
                return .inconnu;
            }
            try o.io.sleep(.fromMilliseconds(20), .awake);
        }
        return switch (try essai.attendre()) {
            .fini => |code| switch (code) {
                0 => .marche,
                125 => .inconnu,
                // Codes du shell pour une commande absente ou non exécutable.
                126, 127 => {
                    try historique.ecrirePropreLignes(o.sortie, try o.bac.sortie());
                    return error.TestIntrouvable;
                },
                else => .casse,
            },
            .plante => .casse,
            .interrompu => error.Quitter,
            .introuvable, .bac_en_echec => oracle.echecBac(),
        };
    }

    /// `null` pour relancer le même essai.
    fn interroger(oracle: *Oracle, app: apps.App) !?recherche.Reponse {
        const o = oracle.o;
        const w = o.sortie;
        var essai = try o.bac.demarrer(app);
        var terminee = false;
        defer if (!terminee) essai.arreter();
        // Une application de terminal occupe l'écran : la question vient après.
        if (app.terminal) {
            _ = try essai.attendre();
            terminee = true;
        }
        while (true) {
            try w.writeAll("Ça marche ? [o]ui, [n]on, [?] je ne sais pas, [r]elancer, [q]uitter : ");
            try w.flush();
            const ligne = while (true) {
                if (bac.interrompu.load(.seq_cst)) return error.Quitter;
                switch (try o.clavier.lire(200)) {
                    .rien => {},
                    .fin => return error.Quitter,
                    .ligne => |ligne| break ligne,
                }
                if (terminee or essai.vivant()) continue;
                terminee = true;
                switch (try essai.attendre()) {
                    .fini => try w.writeAll("\n(L'application s'est fermée.) Ça marchait ? "),
                    .plante => |signal| try w.print("\n(L'application a planté, signal {d}.) Ça marche ? ", .{signal}),
                    .interrompu => return error.Quitter,
                    .introuvable, .bac_en_echec => return oracle.echecBac(),
                }
                try w.flush();
            };
            return lireReponse(ligne) catch |err| switch (err) {
                error.Relancer => null,
                error.Quitter => error.Quitter,
                error.Incomprise => continue,
            };
        }
    }

    fn echecBac(oracle: *Oracle) error{ BacEnEchec, WriteFailed, OutOfMemory } {
        historique.ecrirePropreLignes(oracle.o.sortie, try oracle.o.bac.sortie()) catch return error.WriteFailed;
        return error.BacEnEchec;
    }
};

fn texteReponse(r: recherche.Reponse) []const u8 {
    return switch (r) {
        .marche => "ça marche",
        .casse => "ça casse",
        .inconnu => "sans réponse",
    };
}

fn lireReponse(ligne: []const u8) error{ Relancer, Quitter, Incomprise }!recherche.Reponse {
    const propre = std.mem.trim(u8, ligne, " \t\r");
    const Sens = enum { oui, non, doute, relancer, quitter };
    for ([_]struct { []const u8, Sens }{
        .{ "o", .oui },     .{ "oui", .oui },              .{ "n", .non },      .{ "non", .non },
        .{ "?", .doute },   .{ "je ne sais pas", .doute }, .{ "r", .relancer }, .{ "relancer", .relancer },
        .{ "q", .quitter }, .{ "quitter", .quitter },
    }) |cas| {
        if (std.ascii.eqlIgnoreCase(propre, cas[0])) return switch (cas[1]) {
            .oui => .marche,
            .non => .casse,
            .doute => .inconnu,
            .relancer => error.Relancer,
            .quitter => error.Quitter,
        };
    }
    return error.Incomprise;
}

fn presenter(o: Outils, demande: Demande, conclusion: recherche.Conclusion, ids: []const i64) !void {
    const w = o.sortie;
    try w.writeAll("\n");
    switch (conclusion) {
        .trouve => |t| {
            for (t.coupables, 1..) |i, n| {
                if (t.coupables.len > 1) try w.print("Coupable {d} sur {d}, chacun suffit à casser l'application : ", .{ n, t.coupables.len }) else try w.writeAll("Coupable : ");
                try detailler(o, ids[i]);
            }
            if (t.complice) |i| {
                try w.writeAll("\nIl ne casse l'application qu'avec cet autre changement, plus ancien : ");
                try detailler(o, ids[i]);
            }
            try w.writeAll(if (t.verifie)
                "\nVérifié : avec les réglages actuels et l'ancienne version de ce qui précède, ça marche.\n"
            else
                "\nNon vérifié : la dernière question est restée sans réponse.\n");
        },
        .zone => |zone| {
            try w.print("Impossible de trancher entre ces {d} changements :\n", .{zone.len});
            for (zone) |i| {
                const c = (try o.d.trouver(o.arena, ids[i])).?.apres;
                try w.print("  {d:>6}  ", .{@as(u64, @intCast(c.id))});
                try historique.ecrirePropre(w, c.chemin);
                try w.writeAll("\n");
            }
            try w.writeAll("\nLignes changées : whodunnix historique NUMÉRO\n");
        },
        .ailleurs => {
            try w.writeAll("Même avec les réglages d'avant, ça casse. La cause n'est donc pas dans les réglages suivis :\n" ++
                "peut-être un paquet mis à jour, des données de l'application, ou une date trop récente.\n");
            try signalerEcartes(o, demande);
        },
        .non_reproduit => {
            try w.writeAll("Ici, l'application marche avec les réglages actuels : la panne ne se reproduit pas dans le bac à sable.\n");
            if (!demande.reseau) try w.writeAll("Si elle dépend d'Internet, réessaie avec --reseau.\n");
            if (!demande.ecran_separe) try w.writeAll("Si elle est visuelle, réessaie avec --ecran-separe.\n");
        },
        .indecis => try w.writeAll("Les réponses manquent ou se contredisent. La panne n'arrive peut-être pas à chaque fois.\n"),
    }
}

fn detailler(o: Outils, id: i64) !void {
    const c = (try o.d.trouver(o.arena, id)).?;
    try historique.detailler(o.sortie, o.arena, o.io, o.d, o.chemin_depot, c.avant, c.apres);
}

/// Des fichiers non suivis ont pu changer pendant la période : autant le dire.
fn signalerEcartes(o: Outils, demande: Demande) !void {
    var config = try Io.Dir.cwd().openDir(o.io, o.lecteur.config, .{ .iterate = true });
    defer config.close(o.io);
    const elements = try balayage.parcourir(o.arena, o.io, config, o.regles);
    var trouves: std.ArrayList(balayage.Element) = .empty;
    for ([_]bool{ true, false }) |de_l_app| for (elements) |e| {
        if (e.raison == null or e.raison == .dconf or e.genre != .fichier) continue;
        if (e.mtime_ns <= demande.depuis_ns or e.mtime_ns > demande.jusqu_ns) continue;
        if (concerne(o.app, demande, e.app()) == de_l_app) try trouves.append(o.arena, e);
    };
    if (trouves.items.len == 0) return;
    const w = o.sortie;
    try w.print("\n{d} fichiers non suivis ont aussi changé pendant cette période, par exemple :\n", .{trouves.items.len});
    for (trouves.items[0..@min(trouves.items.len, 8)]) |e| {
        try w.writeAll("  ");
        try historique.ecrirePropre(w, e.chemin);
        try w.print("  ({s})\n", .{e.raison.?.texte()});
    }
}

fn ecrireDate(w: *Io.Writer, ns: i64) !void {
    try w.writeAll("le ");
    try dates.ecrireJour(w, ns);
    try w.writeAll(" à ");
    try dates.ecrireHeure(w, ns);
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

test "lireReponse" {
    try testing.expectEqual(.marche, try lireReponse(" O "));
    try testing.expectEqual(.casse, try lireReponse("non"));
    try testing.expectEqual(.inconnu, try lireReponse("?"));
    try testing.expectError(error.Relancer, lireReponse("r"));
    try testing.expectError(error.Quitter, lireReponse("q"));
    try testing.expectError(error.Incomprise, lireReponse(""));
    try testing.expectError(error.Incomprise, lireReponse("peut-être"));
}
