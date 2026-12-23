//! Installations et mises à jour de paquets, lues dans le journal de dpkg.
//! Rien n'est stocké : le système garde lui-même un an de journaux.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const dates = @import("dates.zig");
const historique = @import("historique.zig");

pub const dossier_journaux = "/var/log";

pub const Action = enum {
    installe,
    mis_a_jour,
    reinstalle,
    supprime,

    pub fn texte(a: Action) []const u8 {
        return switch (a) {
            .installe => "installé",
            .mis_a_jour => "mis à jour",
            .reinstalle => "réinstallé",
            .supprime => "supprimé",
        };
    }
};

pub const Evenement = struct {
    date_ns: i64,
    action: Action,
    /// Sans l'architecture : `xed`, et non `xed:amd64`.
    nom: []const u8,
    avant: ?[]const u8,
    apres: ?[]const u8,

    pub fn concerne(e: Evenement, app: []const u8) bool {
        return app.len > 0 and std.ascii.findIgnoreCase(e.nom, app) != null;
    }
};

/// Les événements après `depuis_ns` et jusqu'à `jusqu_ns`, dans l'ordre du temps.
pub fn lire(arena: Allocator, io: Io, dossier: []const u8, depuis_ns: i64, jusqu_ns: i64) ![]Evenement {
    var dir = Io.Dir.cwd().openDir(io, dossier, .{}) catch return &.{};
    defer dir.close(io);
    var liste: std.ArrayList(Evenement) = .empty;
    // Du journal le plus récent au plus ancien, tant que la période n'est pas couverte.
    for (0..13) |n| {
        const texte = try lireJournal(arena, io, dir, n) orelse continue;
        const debut = try analyser(arena, &liste, texte, depuis_ns, jusqu_ns);
        if (debut != null and debut.? <= depuis_ns) break;
    }
    std.mem.sort(Evenement, liste.items, {}, struct {
        fn avant(_: void, a: Evenement, b: Evenement) bool {
            return a.date_ns < b.date_ns;
        }
    }.avant);
    return liste.items;
}

/// logrotate nomme les anciens journaux `dpkg.log.1`, puis `dpkg.log.2.gz`.
fn lireJournal(arena: Allocator, io: Io, dir: Io.Dir, n: usize) !?[]const u8 {
    const limite: Io.Limit = .limited(64 << 20);
    const nom = if (n == 0) "dpkg.log" else try std.fmt.allocPrint(arena, "dpkg.log.{d}", .{n});
    if (dir.readFileAlloc(io, nom, arena, limite)) |texte| return texte else |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => {},
    }
    const comprime = dir.readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}.gz", .{nom}), arena, limite) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return null,
    };
    var entree: Io.Reader = .fixed(comprime);
    const tampon = try arena.alloc(u8, std.compress.flate.max_window_len);
    var flux: std.compress.flate.Decompress = .init(&entree, .gzip, tampon);
    return flux.reader.allocRemaining(arena, limite) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}

/// Renvoie la date de la première ligne du journal.
fn analyser(arena: Allocator, liste: *std.ArrayList(Evenement), texte: []const u8, depuis_ns: i64, jusqu_ns: i64) !?i64 {
    const sans_limite = std.math.maxInt(i64) / 2;
    var premiere: ?i64 = null;
    var lignes = std.mem.splitScalar(u8, texte, '\n');
    while (lignes.next()) |ligne| {
        if (ligne.len < 21) continue;
        if (premiere == null) premiere = dates.lire(ligne[0..19], sans_limite);
        var mots = std.mem.tokenizeScalar(u8, ligne[20..], ' ');
        const verbe = mots.next() orelse continue;
        const Verbe = enum { install, upgrade, remove, purge };
        const v = std.meta.stringToEnum(Verbe, verbe) orelse continue;
        const nom = mots.next() orelse continue;
        const avant = version(mots.next() orelse continue);
        const apres = version(mots.next() orelse continue);
        const date_ns = dates.lire(ligne[0..19], sans_limite) orelse continue;
        if (date_ns <= depuis_ns or date_ns > jusqu_ns) continue;
        const action: Action = switch (v) {
            .install => .installe,
            .upgrade => if (avant != null and apres != null and std.mem.eql(u8, avant.?, apres.?)) .reinstalle else .mis_a_jour,
            .remove => .supprime,
            // Efface les restes d'un paquet déjà supprimé : rien de nouveau pour l'utilisateur.
            .purge => continue,
        };
        try liste.append(arena, .{
            .date_ns = date_ns,
            .action = action,
            .nom = nom[0 .. std.mem.findScalar(u8, nom, ':') orelse nom.len],
            .avant = if (action == .installe) null else avant,
            .apres = apres,
        });
    }
    return premiere;
}

fn version(texte: []const u8) ?[]const u8 {
    return if (std.mem.eql(u8, texte, "<none>")) null else texte;
}

/// Les paquets traités par une même commande, à moins d'une minute d'intervalle.
pub fn suite(evenements: []const Evenement) []const Evenement {
    for (evenements[1..], 1..) |e, i| {
        if (e.date_ns - evenements[i - 1].date_ns > std.time.ns_per_min) return evenements[0..i];
    }
    return evenements;
}

/// `2 mis à jour, 63 installés : claude-desktop, elixir…`
pub fn resumer(w: *Io.Writer, lot: []const Evenement) !void {
    if (lot.len == 1) {
        try w.print("{s} : ", .{lot[0].action.texte()});
        return ecrireVersions(w, lot[0]);
    }
    var virgule = false;
    for (std.enums.values(Action)) |action| {
        var n: usize = 0;
        for (lot) |e| n += @intFromBool(e.action == action);
        if (n == 0) continue;
        try w.print("{s}{d} {s}{s}", .{ if (virgule) ", " else "", n, action.texte(), if (n > 1 and action != .mis_a_jour) "s" else "" });
        virgule = true;
    }
    try w.writeAll(" : ");
    for (lot[0..@min(lot.len, 4)], 0..) |e, i| {
        if (i > 0) try w.writeAll(", ");
        try historique.ecrirePropre(w, e.nom);
    }
    if (lot.len > 4) try w.writeAll("…");
}

fn ecrireVersions(w: *Io.Writer, e: Evenement) !void {
    try historique.ecrirePropre(w, e.nom);
    try w.writeAll("  ");
    if (e.avant) |v| try historique.ecrirePropre(w, v);
    if (e.avant != null and e.apres != null and e.action != .reinstalle) try w.writeAll(" → ");
    if (e.action != .reinstalle) if (e.apres) |v| try historique.ecrirePropre(w, v);
}

pub fn lister(w: *Io.Writer, evenements: []const Evenement) !void {
    var jour: ?i64 = null;
    for (evenements) |e| {
        try historique.entete(w, e.date_ns, &jour);
        try w.writeAll("  ");
        try dates.ecrireHeure(w, e.date_ns);
        try w.print("  {s}", .{e.action.texte()});
        try w.splatByteAll(' ', 12 -| (std.unicode.utf8CountCodepoints(e.action.texte()) catch 12));
        try ecrireVersions(w, e);
        try w.writeByte('\n');
    }
}

const testing = std.testing;

const exemple =
    \\2026-12-20 10:00:00 startup packages upgrade
    \\2026-12-20 10:00:01 upgrade xed:amd64 3.8 3.9
    \\2026-12-20 10:00:01 status half-configured xed:amd64 3.8
    \\2026-12-20 10:00:02 install libneuve:amd64 <none> 1:2.0-1
    \\2026-12-20 10:00:03 upgrade meme:all 1.0 1.0
    \\2026-12-21 09:00:00 remove vieux:amd64 0.5 <none>
    \\2026-12-21 09:00:01 purge vieux:amd64 0.5 <none>
    \\ligne abîmée
    \\
;

test "analyser le journal de dpkg" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const arena = arena_.allocator();
    const loin = std.math.maxInt(i64) / 2;
    var liste: std.ArrayList(Evenement) = .empty;
    const debut = try analyser(arena, &liste, exemple, 0, loin);
    try testing.expectEqual(dates.lire("2026-12-20 10:00:00", loin), debut);
    try testing.expectEqual(4, liste.items.len);
    try testing.expectEqual(.mis_a_jour, liste.items[0].action);
    try testing.expectEqualStrings("xed", liste.items[0].nom);
    try testing.expectEqualStrings("3.8", liste.items[0].avant.?);
    try testing.expectEqualStrings("3.9", liste.items[0].apres.?);
    try testing.expectEqual(null, liste.items[1].avant);
    try testing.expectEqual(.reinstalle, liste.items[2].action);
    try testing.expectEqual(.supprime, liste.items[3].action);

    try testing.expectEqual(3, suite(liste.items).len);
    var w: Io.Writer.Allocating = .init(arena);
    try resumer(&w.writer, suite(liste.items));
    try testing.expectEqualStrings("1 installé, 1 mis à jour, 1 réinstallé : xed, libneuve, meme", w.written());
    w.clearRetainingCapacity();
    try resumer(&w.writer, liste.items[0..1]);
    try testing.expectEqualStrings("mis à jour : xed  3.8 → 3.9", w.written());
}

test "journaux archivés, compressés ou absents" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const arena = arena_.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const loin = std.math.maxInt(i64) / 2;
    const chemin = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try testing.expectEqual(0, (try lire(arena, io, chemin, 0, loin)).len);
    try testing.expectEqual(0, (try lire(arena, io, "/nulle/part", 0, loin)).len);

    try tmp.dir.writeFile(io, .{ .sub_path = "dpkg.log", .data = "2026-12-22 08:00:00 startup archives unpack\n2026-12-22 08:00:01 install recent:all <none> 1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dpkg.log.1", .data = exemple });
    try tmp.dir.writeFile(io, .{ .sub_path = "ancien", .data = "2026-10-01 08:00:00 startup archives unpack\n2026-10-01 08:00:01 install ancien:all <none> 1\n" });
    const gzip = try std.process.run(arena, io, .{ .argv = &.{ "gzip", "-c", try std.fs.path.join(arena, &.{ chemin, "ancien" }) } });
    try tmp.dir.writeFile(io, .{ .sub_path = "dpkg.log.2.gz", .data = gzip.stdout });

    const tous = try lire(arena, io, chemin, 0, loin);
    try testing.expectEqual(6, tous.len);
    try testing.expectEqualStrings("ancien", tous[0].nom);
    try testing.expectEqualStrings("recent", tous[5].nom);
    const depuis = dates.lire("2026-12-20 12:00:00", loin).?;
    try testing.expectEqual(2, (try lire(arena, io, chemin, depuis, loin)).len);
}
