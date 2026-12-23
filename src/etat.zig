//! Affiche ce qui est suivi, ce qui est écarté, et pourquoi.

const std = @import("std");
const Raison = @import("filtre.zig").Raison;
const Element = @import("balayage.zig").Element;

pub const Vue = union(enum) { general, tout, app: []const u8 };

pub fn afficher(w: *std.Io.Writer, arena: std.mem.Allocator, chemin: []const u8, elements: []const Element, vue: Vue) !void {
    switch (vue) {
        .general => try resumer(w, arena, chemin, elements),
        .tout => for (elements) |e| try ligne(w, e),
        .app => |nom| {
            var trouve = false;
            for (elements) |e| {
                if (!std.ascii.eqlIgnoreCase(e.app(), nom)) continue;
                trouve = true;
                try ligne(w, e);
            }
            if (!trouve) try w.print("Aucune application « {s} » dans {s}.\n", .{ nom, chemin });
        },
    }
}

fn ligne(w: *std.Io.Writer, e: Element) !void {
    const fin = if (e.genre == .dossier) "/" else "";
    if (e.raison) |raison| {
        try w.print("écarté  {s}{s}  ({s})\n", .{ e.chemin, fin, raison.texte() });
    } else if (e.genre == .cle) {
        try w.print("suivi   {s} = ", .{e.chemin});
        try @import("historique.zig").ecrirePropre(w, e.valeur);
        try w.writeByte('\n');
    } else {
        try w.print("suivi   {s}{s}\n", .{ e.chemin, fin });
    }
}

const Bilan = struct { suivis: usize = 0, cles: usize = 0, octets: u64 = 0, limites: usize = 0 };

fn resumer(w: *std.Io.Writer, arena: std.mem.Allocator, chemin: []const u8, elements: []const Element) !void {
    var total: Bilan = .{};
    var raisons: std.EnumArray(Raison, usize) = .initFill(0);
    var apps: std.StringArrayHashMapUnmanaged(Bilan) = .empty;

    for (elements) |e| {
        const app = (try apps.getOrPutValue(arena, e.app(), .{})).value_ptr;
        if (e.raison) |raison| {
            raisons.getPtr(raison).* += 1;
            if (raison == .app_volumineuse) app.limites += 1;
            continue;
        }
        for ([_]*Bilan{ &total, app }) |bilan| {
            bilan.suivis += 1;
            if (e.genre == .cle) bilan.cles += 1;
            // Un lien ne pèse rien : seule sa cible est notée.
            if (e.genre == .fichier) bilan.octets += e.taille;
        }
    }

    try w.print("Dossier : {s}\n\nSuivi : {d} fichiers ({d:.1} Mo) et {d} réglages du bureau\n", .{ chemin, total.suivis - total.cles, mega(total.octets), total.cles });

    const Tri = struct {
        bilans: []const Bilan,
        pub fn lessThan(t: @This(), a: usize, b: usize) bool {
            return t.bilans[a].suivis > t.bilans[b].suivis;
        }
    };
    apps.sort(Tri{ .bilans = apps.values() });
    for (apps.keys(), apps.values()) |nom, bilan| {
        if (bilan.suivis == 0) break;
        try w.print("  {d:>6}  {s}\n", .{ bilan.suivis, if (nom.len == 0) "(à la racine)" else nom });
    }

    try w.writeAll("\nÉcarté :\n");
    for (std.enums.values(Raison)) |raison| {
        const nombre = raisons.get(raison);
        if (nombre == 0) continue;
        try w.print("  {d:>6}  {s}{s}\n", .{ nombre, raison.texte(), if (raison == .cache) " (dossiers entiers)" else "" });
    }

    for (apps.keys(), apps.values()) |nom, bilan| {
        if (bilan.limites == 0) continue;
        try w.print("\n{s} contient trop de fichiers : seuls ceux du premier niveau sont suivis.\n", .{nom});
    }
    try w.writeAll("\nDétail : whodunnix etat --app NOM, ou whodunnix etat --tout\n");
}

fn mega(octets: u64) f64 {
    return @as(f64, @floatFromInt(octets)) / 1_000_000;
}

test "résumé et détail" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const elements = [_]Element{
        .{ .chemin = "racine.conf", .genre = .fichier, .taille = 500_000 },
        .{ .chemin = "app/a.conf", .genre = .fichier, .taille = 1_000_000 },
        .{ .chemin = "app/b.conf", .genre = .fichier },
        .{ .chemin = "dconf:/org/app/police", .genre = .cle, .valeur = "'Sans\x1b 10'" },
        .{ .chemin = "app/cache", .genre = .dossier, .raison = .cache },
        .{ .chemin = "grosse/x/y", .genre = .fichier, .raison = .app_volumineuse },
    };

    var sortie: std.Io.Writer.Allocating = .init(arena.allocator());
    try afficher(&sortie.writer, arena.allocator(), "/faux", &elements, .general);
    const texte = sortie.written();
    try std.testing.expect(std.mem.find(u8, texte, "Suivi : 3 fichiers (1.5 Mo) et 1 réglages du bureau") != null);
    try std.testing.expect(std.mem.find(u8, texte, "3  app\n") != null);
    try std.testing.expect(std.mem.find(u8, texte, "grosse contient trop de fichiers") != null);

    sortie.clearRetainingCapacity();
    try afficher(&sortie.writer, arena.allocator(), "/faux", &elements, .{ .app = "APP" });
    try std.testing.expectEqualStrings(
        \\suivi   app/a.conf
        \\suivi   app/b.conf
        \\suivi   dconf:/org/app/police = 'Sans? 10'
        \\écarté  app/cache/  (cache)
        \\
    , sortie.written());
}
