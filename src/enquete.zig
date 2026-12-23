//! L'enquête dans le terminal : pose les questions et présente le résultat.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const apps = @import("apps.zig");
const bac = @import("bac.zig");
const conduite = @import("conduite.zig");
const dates = @import("dates.zig");
const historique = @import("historique.zig");
const paquets = @import("paquets.zig");
const recherche = @import("recherche.zig");
const Clavier = @import("clavier.zig").Clavier;
const Demande = conduite.Demande;

pub const Outils = struct {
    s: conduite.Socle,
    sortie: *Io.Writer,
    clavier: *Clavier,
    chemin_depot: []const u8,
};

/// Renvoie les changements à annuler pour réparer l'application, si c'est vérifié.
pub fn mener(o: Outils, demande: Demande, numero: ?i64) ![]const i64 {
    const w = o.sortie;
    switch (try conduite.mener(o.s, demande, numero, Terminal{ .o = o, .demande = demande })) {
        .rien => {
            try w.writeAll("Aucun réglage suivi n'a changé depuis ");
            try ecrireDate(w, demande.depuis_ns);
            try w.writeAll(".\n");
            try signalerPaquets(o, demande);
            try signalerEcartes(o, demande);
            return &.{};
        },
        .interrompue => {
            try w.writeAll("\nEnquête interrompue. Pour la reprendre : whodunnix enquete --reprendre\n");
            return &.{};
        },
        .conclue => |c| {
            try presenter(o, demande, c.conclusion, c.ids);
            return c.aAnnuler(o.s.arena);
        },
    }
}

const Terminal = struct {
    o: Outils,
    demande: Demande,

    pub fn commencer(t: Terminal, debut: conduite.Debut) !void {
        const w = t.o.sortie;
        if (debut.erreur_bureau) |err| try w.print("Réglages du bureau non lus ({t}) : ils resteront ceux d'aujourd'hui.\n", .{err});
        if (debut.reprise) |n| return w.print("Reprise : {d} réponses déjà données.\n", .{n});
        try w.print("{d} changement{s} depuis ", .{ debut.changements, if (debut.changements > 1) "s" else "" });
        try ecrireDate(w, t.demande.depuis_ns);
        if (debut.prioritaires > 0 and debut.prioritaires < debut.changements) try w.print(", dont {d} pour cette application", .{debut.prioritaires});
        try w.print(".\nEnviron {d} lancements à prévoir. Rien de ce que tu y feras ne sera gardé.\n", .{debut.lancements});
        if (debut.apparence and !t.demande.ecran_separe) {
            try w.writeAll("Des réglages d'apparence ont changé. Si le problème est visuel, ajoute --ecran-separe.\n");
        }
    }

    pub fn annoncer(t: Terminal, essai: conduite.Essai) !void {
        const w = t.o.sortie;
        const n = std.mem.countScalar(bool, essai.applique, true);
        try w.print("\nEssai {d}. ", .{essai.numero});
        switch (essai.etape) {
            .controle_avant => if (n == 0)
                try w.writeAll("Contrôle : réglages d'avant")
            else
                try w.writeAll("Contrôle : réglages d'avant pour cette application seulement"),
            .controle_apres => try w.writeAll("Contrôle : réglages actuels"),
            .recherche => |r| try w.print("Recherche : {d} changements sur {d} appliqués (encore {d} au plus)", .{ n, essai.applique.len, r.reste }),
            .verification => try w.writeAll("Vérification : réglages actuels, sans le suspect"),
            .complice => try w.writeAll("Approfondissement : le suspect a-t-il besoin d'un autre changement ?"),
        }
        try w.writeAll("\n");
        try w.flush();
    }

    pub fn repondre(t: Terminal, b: *bac.Bac) !?recherche.Reponse {
        const commande = t.demande.verdict orelse return t.interroger(b, t.o.s.app.?);
        const r = try t.verdict(b, commande);
        try t.o.sortie.print("  → {s}\n", .{texteReponse(r)});
        try t.o.sortie.flush();
        return r;
    }

    /// Comme avec `git bisect run` : 0 ça marche, 125 on ne sait pas, le reste ça casse.
    fn verdict(t: Terminal, b: *bac.Bac, commande: []const u8) !recherche.Reponse {
        const o = t.o;
        var essai = try b.demarrer(.{ .nom = commande, .argv = &.{ "/bin/sh", "-c", commande } });
        const limite_ms = 120_000;
        const debut = Io.Timestamp.now(o.s.io, .awake).toMilliseconds();
        while (essai.vivant()) {
            if (Io.Timestamp.now(o.s.io, .awake).toMilliseconds() - debut > limite_ms) {
                essai.arreter();
                try o.sortie.writeAll("  Le test dure plus de 2 minutes, il est arrêté.\n");
                return .inconnu;
            }
            try o.s.io.sleep(.fromMilliseconds(20), .awake);
        }
        return switch (try essai.attendre()) {
            .fini => |code| switch (code) {
                0 => .marche,
                125 => .inconnu,
                // Codes du shell pour une commande absente ou non exécutable.
                126, 127 => {
                    try historique.ecrirePropreLignes(o.sortie, try b.sortie());
                    return error.TestIntrouvable;
                },
                else => .casse,
            },
            .plante => .casse,
            .interrompu => error.Quitter,
            .introuvable, .bac_en_echec => t.echecBac(b),
        };
    }

    /// `null` pour relancer le même essai.
    fn interroger(t: Terminal, b: *bac.Bac, app: apps.App) !?recherche.Reponse {
        const o = t.o;
        const w = o.sortie;
        var essai = try b.demarrer(app);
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
                    .introuvable, .bac_en_echec => return t.echecBac(b),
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

    fn echecBac(t: Terminal, b: *bac.Bac) error{ BacEnEchec, WriteFailed, OutOfMemory } {
        historique.ecrirePropreLignes(t.o.sortie, try b.sortie()) catch return error.WriteFailed;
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
                const c = (try o.s.d.trouver(o.s.arena, ids[i])).?.apres;
                try w.print("  {d:>6}  ", .{@as(u64, @intCast(c.id))});
                try historique.ecrirePropre(w, c.chemin);
                try w.writeAll("\n");
            }
            try w.writeAll("\nLignes changées : whodunnix historique NUMÉRO\n");
        },
        .ailleurs => {
            try w.writeAll("Même avec les réglages d'avant, ça casse. La cause n'est donc pas dans les réglages suivis :\n" ++
                "peut-être un paquet, des données de l'application, ou une date trop récente.\n");
            try signalerPaquets(o, demande);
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
    const c = (try o.s.d.trouver(o.s.arena, id)).?;
    try historique.detailler(o.sortie, o.s.arena, o.s.io, o.s.d, o.chemin_depot, c.avant, c.apres);
}

fn signalerPaquets(o: Outils, demande: Demande) !void {
    const changes = try conduite.paquetsChanges(o.s, demande);
    const w = o.sortie;
    if (changes.proches.len > 0) {
        try w.writeAll("\nLe paquet de cette application a changé pendant cette période, c'est une piste sérieuse :\n");
        try paquets.lister(w, changes.proches);
    }
    if (changes.tous.len > changes.proches.len) {
        try w.writeAll("\nPaquets changés pendant cette période : ");
        try paquets.resumer(w, changes.tous);
        try w.writeAll("\nListe complète : whodunnix paquets\n");
    }
}

/// Des fichiers non suivis ont pu changer pendant la période : autant le dire.
fn signalerEcartes(o: Outils, demande: Demande) !void {
    const trouves = try conduite.fichiersEcartes(o.s, demande);
    if (trouves.len == 0) return;
    const w = o.sortie;
    try w.print("\n{d} fichiers non suivis ont aussi changé pendant cette période, par exemple :\n", .{trouves.len});
    for (trouves[0..@min(trouves.len, 8)]) |e| {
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

test "lireReponse" {
    try testing.expectEqual(.marche, try lireReponse(" O "));
    try testing.expectEqual(.casse, try lireReponse("non"));
    try testing.expectEqual(.inconnu, try lireReponse("?"));
    try testing.expectError(error.Relancer, lireReponse("r"));
    try testing.expectError(error.Quitter, lireReponse("q"));
    try testing.expectError(error.Incomprise, lireReponse(""));
    try testing.expectError(error.Incomprise, lireReponse("peut-être"));
}
