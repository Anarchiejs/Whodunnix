//! Tests de la veille, toujours sur de faux dossiers.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const io = testing.io;
const depot = @import("depot.zig");
const Veille = @import("veille.zig").Veille;

const Essai = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    config: Io.Dir,
    d: *depot.Depot,
    v: Veille,

    fn init(e: *Essai) !void {
        e.arena = .init(testing.allocator);
        const arena = e.arena.allocator();
        e.tmp = testing.tmpDir(.{});
        try e.tmp.dir.createDir(io, "config", .default_dir);
        e.config = try e.tmp.dir.openDir(io, "config", .{ .iterate = true });
        e.d = try arena.create(depot.Depot);
        e.d.* = try .ouvrir(arena, io, try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/depot", .{e.tmp.sub_path}), true);
        e.v = try .init(testing.allocator, io, e.d, e.config, try e.config.realPathFileAlloc(io, ".", arena), .{ .cles = &.{} }, .{
            .calme_ms = 40,
            .attente_max_ms = 200,
            .nouvel_essai_ms = 50,
        });
    }

    fn deinit(e: *Essai) void {
        e.v.deinit();
        e.d.fermer();
        e.config.close(io);
        e.tmp.cleanup();
        e.arena.deinit();
    }

    fn ecrire(e: *Essai, chemin: []const u8, contenu: []const u8) !void {
        if (std.fs.path.dirname(chemin)) |parent| try e.config.createDirPath(io, parent);
        try e.config.writeFile(io, .{ .sub_path = chemin, .data = contenu });
    }

    /// Laisse la veille travailler jusqu'à ce qu'il ne reste rien en attente.
    fn laisserFaire(e: *Essai) !void {
        try e.v.tour(100);
        for (0..500) |_| {
            if (e.v.lots.count() == 0 and e.v.prochain_complet_ms > 0) {
                const avant = e.v.changements;
                try e.v.tour(20);
                if (e.v.lots.count() == 0 and e.v.changements == avant) return;
            } else try e.v.tour(50);
        }
        return error.VeilleSansFin;
    }

    /// L'état enregistré doit être exactement celui du disque.
    fn comparerAuDisque(e: *Essai) !usize {
        const arena = e.arena.allocator();
        var n: usize = 0;
        for (try e.d.etatA(arena, @intCast(Io.Timestamp.now(io, .real).nanoseconds))) |etat| {
            errdefer std.debug.print("pour {s}\n", .{etat.chemin});
            switch (etat.contenu) {
                .present => |version| {
                    const reel = try e.config.readFileAlloc(io, etat.chemin, arena, .unlimited);
                    try testing.expectEqualStrings(reel, try e.d.lireCopie(arena, version.empreinte));
                    n += 1;
                },
                .absent => try testing.expectError(error.FileNotFound, e.config.access(io, etat.chemin, .{})),
                .inconnu => return error.EtatInconnu,
            }
        }
        var sur_disque: usize = 0;
        var parcours = try e.config.walk(arena);
        while (try parcours.next(io)) |entree| sur_disque += @intFromBool(entree.kind == .file);
        try testing.expectEqual(sur_disque, n);
        return n;
    }

    fn types(e: *Essai, chemin: []const u8) ![]const depot.Type {
        const arena = e.arena.allocator();
        var liste: std.ArrayList(depot.Type) = .empty;
        for (try e.d.changements(arena, 0, null)) |c| if (std.mem.eql(u8, c.chemin, chemin)) try liste.append(arena, c.type);
        return liste.items;
    }
};

test "1 000 fichiers créés, renommés, modifiés et supprimés : tout est retrouvé" {
    var e: Essai = undefined;
    try e.init();
    defer e.deinit();
    try e.ecrire("depart.conf", "0");
    try e.v.demarrer();

    var tampon: [2][64]u8 = undefined;
    for (0..1000) |i| {
        const chemin = try std.fmt.bufPrint(&tampon[0], "app{d}/d{d}/f{d}.conf", .{ i % 5, i % 7, i });
        try e.ecrire(chemin, chemin);
        // Certaines opérations pendant que la veille travaille, d'autres d'une traite.
        if (i % 100 == 50) try e.v.tour(1);
        switch (i % 4) {
            0 => {},
            1 => try e.config.rename(chemin, e.config, try std.fmt.bufPrint(&tampon[1], "app{d}/r{d}.conf", .{ i % 3, i }), io),
            2 => try e.config.deleteFile(io, chemin),
            else => {
                // Comme beaucoup d'applications : fichier provisoire, puis renommage.
                const provisoire = try std.fmt.bufPrint(&tampon[1], "{s}.tmp", .{chemin});
                try e.ecrire(provisoire, "nouvelle version");
                try e.config.rename(provisoire, e.config, chemin, io);
            },
        }
    }
    try e.laisserFaire();
    try testing.expectEqual(751, try e.comparerAuDisque());
    // Tout vient des signaux : aucun balayage complet n'est venu aider.
    try testing.expectEqual(1, e.v.complets);
}

test "dossiers créés, déplacés et supprimés" {
    var e: Essai = undefined;
    try e.init();
    defer e.deinit();
    try e.ecrire("app/a/b/c.conf", "1");
    try e.v.demarrer();

    try e.config.rename("app/a", e.config, "app/z", io);
    try e.ecrire("app/z/b/c.conf", "2");
    try e.laisserFaire();
    _ = try e.comparerAuDisque();
    try testing.expectEqualSlices(depot.Type, &.{.supprime}, try e.types("app/a/b/c.conf"));

    // Après le déplacement, le dossier est toujours surveillé, sous son nouveau nom.
    try e.ecrire("app/z/b/c.conf", "3");
    try e.laisserFaire();
    try testing.expectEqualSlices(depot.Type, &.{ .cree, .modifie }, try e.types("app/z/b/c.conf"));

    try e.config.deleteTree(io, "app");
    try e.ecrire("app/z/b/c.conf", "4");
    try e.laisserFaire();
    try e.ecrire("app/z/b/c.conf", "5");
    try e.laisserFaire();
    try testing.expectEqual(1, try e.comparerAuDisque());
    try testing.expectEqual(1, e.v.complets);
}

test "date d'une suppression : celle du signal, pas celle de l'enregistrement" {
    var e: Essai = undefined;
    try e.init();
    defer e.deinit();
    try e.ecrire("app/a.conf", "1");
    try e.v.demarrer();
    e.v.reglage.calme_ms = 300;
    e.v.reglage.attente_max_ms = 1000;
    try e.config.deleteFile(io, "app/a.conf");
    const suppression = Io.Timestamp.now(io, .real).nanoseconds;
    try e.laisserFaire();
    const c = (try e.d.changements(e.arena.allocator(), 0, null))[0];
    try testing.expectEqual(.supprime, c.type);
    try testing.expect(@abs(c.date_ns - suppression) < 150 * std.time.ns_per_ms);
}

test "caches et fichiers sensibles : ni surveillés, ni relus" {
    var e: Essai = undefined;
    try e.init();
    defer e.deinit();
    try e.ecrire("app/Cache/x", "1");
    try e.ecrire("app/credentials/cle", "1");
    try e.v.demarrer();
    try testing.expect(e.v.numeros.contains("app"));
    try testing.expect(!e.v.numeros.contains("app/Cache"));
    try testing.expect(!e.v.numeros.contains("app/credentials"));
    try e.ecrire("app/Cookies-journal", "1");
    try e.v.tour(50);
    try testing.expectEqual(0, e.v.lots.count());
}

test "nouvelles règles prises en compte, règles fausses ignorées" {
    var e: Essai = undefined;
    try e.init();
    defer e.deinit();
    try e.ecrire("bruit/a.conf", "1");
    try e.v.demarrer();
    try e.ecrire("whodunnix/regles.conf", "ecarter bruit");
    try e.laisserFaire();
    try testing.expectEqualSlices(depot.Type, &.{.arret}, try e.types("bruit/a.conf"));
    try testing.expect(!e.v.numeros.contains("bruit"));
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;
    try e.ecrire("whodunnix/regles.conf", "n'importe quoi");
    try e.laisserFaire();
    try testing.expectEqualSlices(depot.Type, &.{.arret}, try e.types("bruit/a.conf"));
}

test "application qui grossit d'un coup : reprise par un balayage complet" {
    var e: Essai = undefined;
    try e.init();
    defer e.deinit();
    try e.ecrire("app/settings.json", "{}");
    try e.v.demarrer();
    var tampon: [64]u8 = undefined;
    for (0..600) |i| try e.ecrire(try std.fmt.bufPrint(&tampon, "app/profil/{d}", .{i}), "x");
    try e.laisserFaire();
    try testing.expect(e.v.complets > 1);
    try testing.expect(e.v.volumineuses.contains("app"));
    try testing.expect(e.v.numeros.contains("app"));
    try testing.expect(!e.v.numeros.contains("app/profil"));
    try testing.expectEqual(0, (try e.types("app/profil/7")).len);
}

test "un fichier bavard est mis de côté, ses voisins restent suivis" {
    var e: Essai = undefined;
    try e.init();
    defer e.deinit();
    try e.ecrire("app/bavard.json", "x");
    try e.ecrire("app/calme.json", "x");
    try e.v.demarrer();
    const arena = e.arena.allocator();
    for (0..depot.Depot.changements_max_par_jour + 1) |i| {
        try e.ecrire("app/bavard.json", try std.fmt.allocPrint(arena, "{d}", .{i}));
        _ = try e.d.balayer(arena, .{ .racine = e.config, .chemin_racine = e.v.chemin_racine, .regles = .{}, .bureau = .{ .cles = &.{} } });
    }
    try e.ecrire("app/bavard.json", "encore");
    try e.laisserFaire();
    try testing.expect(e.v.bavards.contains("app/bavard.json"));
    const vus = try e.types("app/bavard.json");
    try testing.expectEqual(.arret, vus[vus.len - 1]);
    try e.ecrire("app/bavard.json", "toujours");
    try e.ecrire("app/calme.json", "y");
    try e.laisserFaire();
    try testing.expectEqual(vus.len, (try e.types("app/bavard.json")).len);
    try testing.expectEqualSlices(depot.Type, &.{.modifie}, try e.types("app/calme.json"));
}

test "une seule veille à la fois" {
    var e: Essai = undefined;
    try e.init();
    defer e.deinit();
    const verrou = (try e.d.verrouVeille()).?;
    try testing.expectEqual(null, try e.d.verrouVeille());
    verrou.close(io);
    const libre = (try e.d.verrouVeille()).?;
    libre.close(io);
}
