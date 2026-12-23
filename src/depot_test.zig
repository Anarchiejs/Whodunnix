//! Tests du dépôt, toujours sur de faux dossiers.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const io = testing.io;
const depot = @import("depot.zig");
const filtre = @import("filtre.zig");
const dconf = @import("dconf.zig");
const Depot = depot.Depot;

const Essai = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    config: Io.Dir,
    depot: Depot,
    bureau: depot.Bureau = .{ .cles = &.{} },

    fn init() !Essai {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDir(io, "config", .default_dir);
        const chemin = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}/depot", .{tmp.sub_path});
        return .{
            .config = try tmp.dir.openDir(io, "config", .{ .iterate = true }),
            .depot = try .ouvrir(arena.allocator(), io, chemin, true),
            .arena = arena,
            .tmp = tmp,
        };
    }

    fn deinit(e: *Essai) void {
        e.depot.fermer();
        e.config.close(io);
        e.tmp.cleanup();
        e.arena.deinit();
    }

    fn ecrire(e: *Essai, chemin: []const u8, contenu: []const u8) !void {
        if (std.fs.path.dirname(chemin)) |parent| try e.config.createDirPath(io, parent);
        try e.config.writeFile(io, .{ .sub_path = chemin, .data = contenu });
    }

    fn balayerAvec(e: *Essai, texte: []const u8) !depot.Bilan {
        var ligne: usize = 0;
        const arena = e.arena.allocator();
        return e.depot.balayer(arena, .{ .racine = e.config, .chemin_racine = "/faux", .regles = try .lire(arena, texte, &ligne), .bureau = e.bureau });
    }

    fn balayer(e: *Essai) !depot.Bilan {
        return e.balayerAvec("");
    }

    fn instant(_: *Essai) i64 {
        return @intCast(Io.Timestamp.now(io, .real).nanoseconds);
    }

    fn attendreTypes(e: *Essai, chemin: []const u8, attendus: []const depot.Type) !void {
        var trouves: std.ArrayList(depot.Type) = .empty;
        const arena = e.arena.allocator();
        for (try e.depot.changements(arena, 0, null)) |c| {
            if (std.mem.eql(u8, c.chemin, chemin)) try trouves.append(arena, c.type);
        }
        try testing.expectEqualSlices(depot.Type, attendus, trouves.items);
    }

    fn nombreDeCopies(e: *Essai) !usize {
        var copies = try e.tmp.dir.openDir(io, "depot/copies", .{ .iterate = true });
        defer copies.close(io);
        var parcours = try copies.walk(testing.allocator);
        defer parcours.deinit();
        var n: usize = 0;
        while (try parcours.next(io)) |entree| n += @intFromBool(entree.kind == .file);
        return n;
    }
};

test "départ, puis création, modification, droits et suppression" {
    var e: Essai = try .init();
    defer e.deinit();
    try e.ecrire("app/a.conf", "1");
    try e.ecrire("app/b.conf", "1");
    const premier = try e.balayer();
    try testing.expect(premier.premier);
    try testing.expectEqual(2, premier.departs);
    try testing.expectEqual(0, premier.changements);
    try testing.expectEqual(0, (try e.balayer()).changements);

    try e.ecrire("app/a.conf", "2");
    try e.ecrire("app/c.conf", "1");
    try e.config.deleteFile(io, "app/b.conf");
    try testing.expectEqual(3, (try e.balayer()).changements);
    try e.config.setFilePermissions(io, "app/a.conf", .fromMode(0o600), .{});
    try testing.expectEqual(1, (try e.balayer()).changements);
    try testing.expectEqual(0, (try e.balayer()).changements);

    try e.attendreTypes("app/a.conf", &.{ .modifie, .modifie });
    try e.attendreTypes("app/b.conf", &.{.supprime});
    try e.attendreTypes("app/c.conf", &.{.cree});
    // Contenus « 1 » et « 2 » : deux copies seulement pour trois fichiers.
    try testing.expectEqual(2, try e.nombreDeCopies());
}

test "dépôt privé" {
    var e: Essai = try .init();
    defer e.deinit();
    try e.ecrire("a.conf", "1");
    _ = try e.balayer();
    var parcours = try (try e.tmp.dir.openDir(io, "depot", .{ .iterate = true })).walk(testing.allocator);
    defer parcours.deinit();
    defer e.depot.dir.access(io, "journal.db", .{}) catch {};
    var vus: usize = 0;
    while (try parcours.next(io)) |entree| {
        const stat = try entree.dir.statFile(io, entree.basename, .{});
        errdefer std.debug.print("droits trop larges : {s}\n", .{entree.path});
        try testing.expectEqual(0, stat.permissions.toMode() & 0o077);
        vus += 1;
    }
    try testing.expect(vus >= 4);
    try testing.expectEqual(0, (try e.depot.dir.stat(io)).permissions.toMode() & 0o077);
}

test "un secret apparu dans un fichier suivi n'est jamais copié" {
    var e: Essai = try .init();
    defer e.deinit();
    try e.ecrire("app/a.conf", "taille=1");
    _ = try e.balayer();
    try e.ecrire("app/a.conf", "password=hunter2");
    _ = try e.balayer();
    _ = try e.balayer();
    try e.attendreTypes("app/a.conf", &.{.arret});
    try testing.expectEqual(1, try e.nombreDeCopies());
    try e.ecrire("app/a.conf", "taille=2");
    _ = try e.balayer();
    try e.attendreTypes("app/a.conf", &.{ .arret, .reprise });
}

test "dossier illisible ou écarté : le suivi s'arrête, rien n'est déclaré supprimé" {
    var e: Essai = try .init();
    defer e.deinit();
    try e.ecrire("app/x/a.conf", "1");
    try e.ecrire("bruit/b.conf", "1");
    _ = try e.balayer();

    try e.config.setFilePermissions(io, "app/x", .fromMode(0), .{});
    _ = try e.balayerAvec("ecarter bruit");
    try e.config.setFilePermissions(io, "app/x", .fromMode(0o700), .{});
    try e.attendreTypes("app/x/a.conf", &.{.arret});
    try e.attendreTypes("bruit/b.conf", &.{.arret});
    _ = try e.balayer();
    try e.attendreTypes("app/x/a.conf", &.{ .arret, .reprise });

    // Un fichier d'abord écarté n'est pas « créé » quand on se met à le suivre.
    try e.ecrire("app/cache/c.conf", "1");
    _ = try e.balayer();
    _ = try e.balayerAvec("suivre app/cache/c.conf");
    try e.attendreTypes("app/cache/c.conf", &.{.reprise});
}

test "un dépôt ne mélange pas deux dossiers" {
    var e: Essai = try .init();
    defer e.deinit();
    try e.ecrire("a.conf", "1");
    _ = try e.balayer();
    try testing.expectError(error.AutreRacine, e.depot.balayer(e.arena.allocator(), .{ .racine = e.config, .chemin_racine = "/autre", .regles = .{}, .bureau = e.bureau }));
    try testing.expectEqual(0, (try e.balayer()).changements);
}

test "date du changement : celle du fichier si elle est crédible" {
    var e: Essai = try .init();
    defer e.deinit();
    try e.ecrire("a.conf", "1");
    try e.ecrire("b.conf", "1");
    _ = try e.balayer();
    try io.sleep(.fromMilliseconds(20), .awake);
    try e.ecrire("a.conf", "2");
    const ecriture = (try e.config.statFile(io, "a.conf", .{})).mtime.nanoseconds;
    try e.ecrire("b.conf", "2");
    // Une date de 1970, comme pour un fichier extrait d'une archive.
    try e.config.setTimestamps(io, "b.conf", .{ .modify_timestamp = .init(.{ .nanoseconds = 0 }) });
    const avant_balayage = e.instant();
    _ = try e.balayer();
    for (try e.depot.changements(e.arena.allocator(), 0, null)) |c| {
        if (std.mem.eql(u8, c.chemin, "a.conf")) try testing.expectEqual(ecriture, c.date_ns);
        try testing.expect(c.date_ns > ecriture - 1 and c.date_ns <= e.instant());
        try testing.expect(c.date_ns <= avant_balayage);
    }
}

test "repères, changements depuis une date et par application" {
    var e: Essai = try .init();
    defer e.deinit();
    const arena = e.arena.allocator();
    try e.ecrire("Nemo/a.conf", "1");
    _ = try e.balayer();
    try e.ecrire("Nemo/a.conf", "2");
    _ = try e.balayer();
    try e.depot.marquer("tout va bien");
    const repere = (try e.depot.reperes(arena, 0))[0];
    try testing.expectEqualStrings("tout va bien", repere.texte);
    try e.ecrire("Nemo/a.conf", "3");
    try e.ecrire("autre/b.conf", "1");
    _ = try e.balayer();

    try testing.expectEqual(3, (try e.depot.changements(arena, 0, null)).len);
    try testing.expectEqual(2, (try e.depot.changements(arena, repere.date_ns, null)).len);
    const nemo = try e.depot.changements(arena, repere.date_ns, "nemo");
    try testing.expectEqual(1, nemo.len);
    const detail = (try e.depot.trouver(arena, nemo[0].id)).?;
    try testing.expectEqualStrings("2", try e.depot.lireCopie(arena, detail.avant.?.version.?.empreinte));
    try testing.expectEqualStrings("3", try e.depot.lireCopie(arena, detail.apres.version.?.empreinte));
    try testing.expectEqual(null, try e.depot.trouver(arena, 9999));
}

test "oublier efface les copies, mais pas celles qui servent ailleurs" {
    var e: Essai = try .init();
    defer e.deinit();
    try e.ecrire("app/prive.conf", "unique");
    try e.ecrire("app/commun.conf", "partage");
    try e.ecrire("application/commun.conf", "partage");
    _ = try e.balayer();
    try testing.expectEqual(2, try e.nombreDeCopies());
    try testing.expectEqual(2, try e.depot.compterVersions("app"));
    try e.depot.oublier("app");
    try testing.expectEqual(0, try e.depot.compterVersions("app"));
    try testing.expectEqual(1, try e.depot.compterVersions("application"));
    try testing.expectEqual(1, try e.nombreDeCopies());
    _ = try e.balayer();
    try e.attendreTypes("app/prive.conf", &.{.reprise});
}

test "une écriture faite juste après un repère est toujours datée après lui" {
    var e: Essai = try .init();
    defer e.deinit();
    const arena = e.arena.allocator();
    try e.ecrire("a.conf", "0");
    _ = try e.balayer();
    for (0..50) |i| {
        try e.depot.marquer("ici");
        const chemin = try std.fmt.allocPrint(arena, "f{d}", .{i});
        try e.ecrire(chemin, "x");
        _ = try e.balayer();
        const reperes = try e.depot.reperes(arena, 0);
        const apres = try e.depot.changements(arena, reperes[reperes.len - 1].date_ns, null);
        try testing.expectEqual(1, apres.len);
        try testing.expectEqualStrings(chemin, apres[0].chemin);
    }
}

test "clés du bureau : suivies une à une, sans bruit ni secret" {
    var e: Essai = try .init();
    defer e.deinit();
    const arena = e.arena.allocator();
    const theme = "dconf:/org/cinnamon/theme/name";
    const taille = "dconf:/org/nemo/window-state/geometry";
    const secret = "dconf:/org/app/proxy/password";

    // Un historique commencé avant le suivi des clés.
    try e.ecrire("a.conf", "1");
    _ = try e.balayer();

    // Une première lecture ratée ne décide de rien.
    try e.ecrire("dconf/user", "binaire 1");
    e.bureau = .panne;
    try testing.expect((try e.balayer()).erreur_bureau != null);

    e.bureau = .{ .cles = &.{
        .{ .chemin = theme, .valeur = "'Mint-Y'" },
        .{ .chemin = taille, .valeur = "'800x600'" },
        .{ .chemin = secret, .valeur = "'hunter2'" },
    } };
    const premier = try e.balayer();
    try testing.expectEqual(1, premier.departs_cles);
    try testing.expectEqual(0, premier.changements);
    const debut_cles = e.instant();
    try io.sleep(.fromMilliseconds(10), .awake);

    try e.ecrire("dconf/user", "binaire 2");
    const ecriture = (try e.config.statFile(io, "dconf/user", .{})).mtime.nanoseconds;
    e.bureau = .{ .cles = &.{
        .{ .chemin = theme, .valeur = "'Mint-X'" },
        .{ .chemin = taille, .valeur = "'1024x768'" },
        .{ .chemin = "dconf:/org/cinnamon/nouvelle", .valeur = "true" },
    } };
    try testing.expectEqual(2, (try e.balayer()).changements);
    try testing.expectEqual(0, (try e.balayer()).changements);
    try e.attendreTypes(theme, &.{.modifie});
    try e.attendreTypes("dconf:/org/cinnamon/nouvelle", &.{.cree});
    try e.attendreTypes("dconf/user", &.{});
    const liste = try e.depot.changements(arena, 0, "cinnamon");
    try testing.expectEqual(2, liste.len);
    try testing.expectEqual(ecriture, liste[0].date_ns);

    // Panne : le dernier état connu reste, rien n'est déclaré supprimé.
    e.bureau = .panne;
    const panne = try e.balayer();
    try testing.expectEqual(0, panne.changements);
    try testing.expect(panne.erreur_bureau != null);

    // Remise à zéro par l'utilisateur : là, c'est bien une suppression.
    e.bureau = .{ .cles = &.{.{ .chemin = theme, .valeur = "'Mint-X'" }} };
    try testing.expectEqual(1, (try e.balayer()).changements);
    try e.attendreTypes("dconf:/org/cinnamon/nouvelle", &.{ .cree, .supprime });

    // Retour dans le passé : le thème revient, la clé écartée garde sa valeur actuelle.
    const cles = try e.depot.clesA(arena, debut_cles, &.{
        .{ .chemin = theme, .valeur = "'Mint-X'" },
        .{ .chemin = taille, .valeur = "'1x1'" },
        .{ .chemin = "dconf:/org/cinnamon/nouvelle", .valeur = "true" },
    });
    try testing.expectEqual(2, cles.len);
    for (cles) |cle| try testing.expectEqualStrings(if (std.mem.eql(u8, cle.chemin, theme)) "'Mint-Y'" else "'1x1'", cle.valeur);

    // Base écartée par une règle : on arrête de suivre, on ne supprime pas.
    _ = try e.balayerAvec("ecarter dconf");
    try e.attendreTypes(theme, &.{ .modifie, .arret });
}

test "un journal de la version 1 est repris avec tout son historique" {
    var e: Essai = try .init();
    defer e.deinit();
    const arena = e.arena.allocator();
    try e.ecrire("a.conf", "1");
    _ = try e.balayer();
    try e.ecrire("a.conf", "2");
    _ = try e.balayer();
    const avant = try e.depot.changements(arena, 0, null);

    // On remet la table telle que la version 1 la créait.
    try e.depot.db.execMulti(
        \\CREATE TABLE v1 (id INTEGER PRIMARY KEY AUTOINCREMENT, element INTEGER NOT NULL REFERENCES element(id),
        \\  date_ns INTEGER NOT NULL, type TEXT NOT NULL, genre TEXT CHECK (genre IN ('fichier','lien')),
        \\  empreinte TEXT REFERENCES copie(empreinte), droits INTEGER, raison TEXT);
        \\DROP TABLE bavard;
        \\DROP TABLE essai;
        \\DROP TABLE enquete;
        \\INSERT INTO v1 SELECT id, element, date_ns, type, genre, empreinte, droits, raison FROM changement;
        \\DROP TABLE changement;
        \\ALTER TABLE v1 RENAME TO changement;
        \\CREATE INDEX changement_element ON changement(element, date_ns, id);
        \\CREATE INDEX changement_date ON changement(date_ns);
        \\CREATE INDEX changement_empreinte ON changement(empreinte);
        \\PRAGMA user_version = 1;
    , .{});
    e.depot.fermer();
    e.depot = try .ouvrir(arena, io, try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/depot", .{e.tmp.sub_path}), false);

    const apres = try e.depot.changements(arena, 0, null);
    try testing.expectEqual(1, apres.len);
    try testing.expectEqual(avant[0].id, apres[0].id);
    try testing.expectEqual(avant[0].date_ns, apres[0].date_ns);
    try testing.expectEqualStrings("2", try e.depot.lireCopie(arena, apres[0].version.?.empreinte));
    try e.ecrire("dconf/user", "binaire");
    e.bureau = .{ .cles = &.{.{ .chemin = "dconf:/a/b", .valeur = "1" }} };
    try testing.expectEqual(1, (try e.balayer()).departs_cles);
}

test "auteur : enregistré s'il est connu, y compris pour un dossier supprimé" {
    var e: Essai = try .init();
    defer e.deinit();
    const arena = e.arena.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var auteurs: @import("auteurs.zig").Auteurs = .{ .gpa = testing.allocator, .io = io, .env = &env, .chemin_prise = "/nulle/part" };
    defer auteurs.deinit();
    try e.ecrire("app/a.conf", "1");
    try e.ecrire("app/b.conf", "1");
    try e.ecrire("app/sous/c.conf", "1");
    try e.ecrire("app/vieux.conf", "1");
    _ = try e.balayer();

    try e.ecrire("app/a.conf", "2");
    try e.ecrire("app/b.conf", "2");
    try e.ecrire("app/vieux.conf", "2");
    try e.config.deleteTree(io, "app/sous");
    var nom: @import("programme.zig").Nom = .{ .taille = 5 };
    @memcpy(nom.tampon[0..5], "copyq");
    try auteurs.noter("app/a.conf", .{ .auteur = nom, .date_ns = e.instant() });
    try auteurs.noter("app/sous", .{ .auteur = nom, .date_ns = e.instant() });
    // Un signal trop ancien n'explique rien.
    try auteurs.noter("app/vieux.conf", .{ .auteur = nom, .date_ns = e.instant() - 10 * std.time.ns_per_min });
    _ = try e.depot.balayer(arena, .{ .racine = e.config, .chemin_racine = "/faux", .regles = .{}, .bureau = e.bureau, .auteurs = &auteurs });

    const liste = try e.depot.changements(arena, 0, null);
    try testing.expectEqual(4, liste.len);
    for (liste) |c| {
        const connu = std.mem.eql(u8, c.chemin, "app/a.conf") or std.mem.eql(u8, c.chemin, "app/sous/c.conf");
        errdefer std.debug.print("pour {s}\n", .{c.chemin});
        if (connu) try testing.expectEqualStrings("copyq", c.auteur.?) else try testing.expectEqual(null, c.auteur);
    }
}

test "évolutions : ce qui a changé pendant une période, et l'état d'avant" {
    var e: Essai = try .init();
    defer e.deinit();
    const arena = e.arena.allocator();
    try e.ecrire("app/a.conf", "1");
    try e.ecrire("app/fixe.conf", "1");
    try e.ecrire("app/cache/tard.conf", "ancien");
    _ = try e.balayer();
    try e.ecrire("app/a.conf", "avant la période");
    _ = try e.balayer();
    try e.depot.marquer("début");
    const debut = (try e.depot.reperes(arena, 0))[0].date_ns;

    try e.ecrire("app/a.conf", "2");
    try e.ecrire("app/neuf.conf", "1");
    // Suivi seulement en cours de période : sa version d'avant est inconnue.
    _ = try e.balayerAvec("suivre app/cache/tard.conf");
    try e.config.deleteFile(io, "app/a.conf");
    try e.ecrire("app/cache/tard.conf", "nouveau");
    _ = try e.balayerAvec("suivre app/cache/tard.conf");
    const fin = e.instant();
    try io.sleep(.fromMilliseconds(10), .awake);
    try e.ecrire("app/fixe.conf", "après la période");
    _ = try e.balayerAvec("suivre app/cache/tard.conf");

    const liste = try e.depot.evolutions(arena, debut, fin);
    try testing.expectEqual(3, liste.len);
    for (liste) |ev| {
        if (std.mem.eql(u8, ev.chemin, "app/a.conf")) {
            try testing.expectEqualStrings("avant la période", try e.depot.lireCopie(arena, ev.base.present.empreinte));
            try testing.expectEqual(2, ev.etapes.len);
            try testing.expect(ev.etapes[1].contenu == .absent);
        } else if (std.mem.eql(u8, ev.chemin, "app/neuf.conf")) {
            try testing.expect(ev.base == .absent);
        } else {
            // Faute de mieux, la plus ancienne version connue sert de point de départ.
            try testing.expectEqualStrings("app/cache/tard.conf", ev.chemin);
            try testing.expectEqualStrings("ancien", try e.depot.lireCopie(arena, ev.base.present.empreinte));
            try testing.expectEqual(1, ev.etapes.len);
        }
    }
    try testing.expectError(error.AvantHistorique, e.depot.evolutions(arena, 0, fin));
}

test "enregistrement interrompu : rien n'est perdu ni à moitié écrit" {
    var e: Essai = try .init();
    defer e.deinit();
    const arena = e.arena.allocator();
    try e.ecrire("a.conf", "1");
    _ = try e.balayer();
    try e.ecrire("a.conf", "2");
    try e.ecrire("b.conf", "3");

    // Fermé sans validation, au moment où les copies sont faites et le journal modifié.
    const chemin = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/depot", .{e.tmp.sub_path});
    {
        var coupe: Depot = try .ouvrir(arena, io, chemin, false);
        defer coupe.fermer();
        try coupe.db.exec("BEGIN IMMEDIATE", .{}, .{});
        _ = try coupe.stocker("2");
        _ = try coupe.stocker("3");
        try coupe.db.exec("DELETE FROM ecarte", .{}, .{});
        try coupe.db.exec("UPDATE suivi SET dernier_ns = 0", .{}, .{});
        // Pendant ce temps, un autre balayage attend, puis renonce proprement.
        try testing.expectError(error.DepotOccupe, e.balayer());
    }
    try testing.expectEqual(3, try e.nombreDeCopies());
    try testing.expectEqual(2, (try e.balayer()).changements);
    try e.attendreTypes("a.conf", &.{.modifie});
    try e.attendreTypes("b.conf", &.{.cree});
    for (try e.depot.etatA(arena, e.instant())) |etat| _ = try e.depot.lireCopie(arena, etat.contenu.present.empreinte);
}

test "copie abîmée détectée" {
    var e: Essai = try .init();
    defer e.deinit();
    try e.ecrire("a.conf", "bon");
    _ = try e.balayer();
    const arena = e.arena.allocator();
    const etats = try e.depot.etatA(arena, e.instant());
    const empreinte = etats[0].contenu.present.empreinte;
    try e.depot.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "copies/{s}/{s}", .{ empreinte[0..2], empreinte[2..] }), .data = "faux" });
    try testing.expectError(error.CopieAbimee, e.depot.lireCopie(arena, empreinte));
}

/// Texte décrivant un dossier : chemins, droits, liens et contenus.
fn photographier(arena: std.mem.Allocator, dir: Io.Dir) ![]const u8 {
    var lignes: std.ArrayList([]const u8) = .empty;
    var parcours = try dir.walk(arena);
    while (try parcours.next(io)) |entree| {
        if (entree.kind == .directory) continue; // les dossiers vides ne sont pas suivis
        const stat = try entree.dir.statFile(io, entree.basename, .{ .follow_symlinks = false });
        var tampon: [256]u8 = undefined;
        const contenu = if (entree.kind == .sym_link)
            tampon[0..try entree.dir.readLink(io, entree.basename, &tampon)]
        else
            try entree.dir.readFile(io, entree.basename, &tampon);
        const droits = if (entree.kind == .sym_link) 0 else stat.permissions.toMode() & 0o7777;
        try lignes.append(arena, try std.fmt.allocPrint(arena, "{s}|{t}|{o}|{x}\n", .{ entree.path, entree.kind, droits, contenu }));
    }
    std.mem.sort([]const u8, lignes.items, {}, struct {
        fn avant(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.avant);
    return std.mem.concat(arena, u8, lignes.items);
}

fn verifierReconstruction(e: *Essai, nom: []const u8, date_ns: i64, attendu: []const u8) !void {
    const arena = e.arena.allocator();
    var cible = try e.tmp.dir.createDirPathOpen(io, nom, .{ .open_options = .{ .iterate = true } });
    defer cible.close(io);
    for (try e.depot.etatA(arena, date_ns)) |etat| switch (etat.contenu) {
        .present => |version| try e.depot.ecrireVersion(arena, cible, etat.chemin, version),
        .absent => {},
        .inconnu => return error.EtatInconnu,
    };
    try testing.expectEqualStrings(attendu, try photographier(arena, cible));
}

test "reconstruction à l'octet près, à toutes les dates, même après purge" {
    var e: Essai = try .init();
    defer e.deinit();
    const arena = e.arena.allocator();
    var hasard: std.Random.DefaultPrng = .init(42);
    const r = hasard.random();

    const Photo = struct { date_ns: i64, contenu: []const u8 };
    var photos: std.ArrayList(Photo) = .empty;
    for (0..60) |_| {
        for (0..r.uintLessThan(usize, 6)) |_| {
            const chemin = try std.fmt.allocPrint(arena, "app{d}/d{d}/f{d}", .{ r.uintLessThan(u8, 3), r.uintLessThan(u8, 2), r.uintLessThan(u8, 5) });
            e.config.deleteFile(io, chemin) catch {};
            switch (r.uintLessThan(u8, 5)) {
                0 => {},
                1 => {
                    try e.config.createDirPath(io, std.fs.path.dirname(chemin).?);
                    try e.config.symLink(io, if (r.boolean()) "../ailleurs" else "nulle-part", chemin, .{});
                },
                else => {
                    var octets: [100]u8 = undefined;
                    const contenu = octets[0..r.uintLessThan(usize, octets.len)];
                    r.bytes(contenu);
                    try e.ecrire(chemin, contenu);
                    try e.config.setFilePermissions(io, chemin, .fromMode(if (r.boolean()) 0o755 else 0o640), .{});
                },
            }
        }
        _ = try e.balayer();
        try photos.append(arena, .{ .date_ns = e.instant(), .contenu = try photographier(arena, e.config) });
        // Linux date une écriture à la milliseconde près, parfois un peu trop tôt : sans pause,
        // la suivante pourrait sembler précéder cette photo.
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    for (photos.items, 0..) |photo, i| {
        try verifierReconstruction(&e, try std.fmt.allocPrint(arena, "avant{d}", .{i}), photo.date_ns, photo.contenu);
    }

    // On ne garde que ce qui suit la photo 30.
    const copies = try e.nombreDeCopies();
    try testing.expect(try e.depot.purger(.{ .age_ns = e.instant() - photos.items[30].date_ns }));
    try testing.expect(try e.nombreDeCopies() < copies);
    try testing.expectError(error.AvantHistorique, e.depot.etatA(arena, photos.items[29].date_ns));
    for (photos.items[31..], 0..) |photo, i| {
        try verifierReconstruction(&e, try std.fmt.allocPrint(arena, "apres{d}", .{i}), photo.date_ns, photo.contenu);
    }

    // Même avec une limite de taille impossible à tenir, l'état actuel reste complet.
    try testing.expect(try e.depot.purger(.{ .octets = 0 }));
    try testing.expectEqual(0, (try e.depot.resumer()).?.changements);
    try verifierReconstruction(&e, "final", photos.getLast().date_ns, photos.getLast().contenu);
    try testing.expectEqual(0, (try e.balayer()).changements);
}
