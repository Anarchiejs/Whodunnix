//! Dates en heure locale : lecture de ce que l'utilisateur tape, et affichage.

const std = @import("std");

/// `struct tm` de la glibc.
const Tm = extern struct {
    sec: c_int = 0,
    min: c_int = 0,
    hour: c_int = 0,
    mday: c_int = 0,
    mon: c_int = 0,
    year: c_int = 0,
    wday: c_int = 0,
    yday: c_int = 0,
    isdst: c_int = -1,
    gmtoff: c_long = 0,
    zone: ?[*:0]const u8 = null,
};
extern "c" fn localtime_r(*const c_long, *Tm) ?*Tm;
extern "c" fn mktime(*Tm) c_long;

fn local(ns: i64) Tm {
    const s: c_long = @intCast(@divFloor(ns, std.time.ns_per_s));
    var tm: Tm = .{};
    _ = localtime_r(&s, &tm);
    return tm;
}

pub fn ecrireJour(w: *std.Io.Writer, ns: i64) !void {
    const t = local(ns);
    try w.print("{d:0>2}/{d:0>2}/{d}", .{ abs(t.mday), abs(t.mon + 1), abs(t.year + 1900) });
}

pub fn ecrireHeure(w: *std.Io.Writer, ns: i64) !void {
    const t = local(ns);
    try w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ abs(t.hour), abs(t.min), abs(t.sec) });
}

pub fn memeJour(a: i64, b: i64) bool {
    const x = local(a);
    const y = local(b);
    return x.yday == y.yday and x.year == y.year;
}

/// Un entier signé s'afficherait avec un `+` quand une largeur est demandée.
fn abs(n: c_int) c_uint {
    return @abs(n);
}

pub const exemples = "« hier 18:00 », « 18:00 », « 2026-12-20 9:30 », « 20/12/2026 », « 3j », « 2h » ou « 30min »";

/// Comprend une date passée. Un jour sans heure commence à minuit.
pub fn lire(texte: []const u8, maintenant_ns: i64) ?i64 {
    const propre = std.mem.trim(u8, texte, " ");
    if (duree(propre)) |ns| return maintenant_ns - ns;

    var morceaux = std.mem.tokenizeScalar(u8, propre, ' ');
    const premier = morceaux.next() orelse return null;
    const second = morceaux.next();
    if (morceaux.next() != null) return null;

    var tm: Tm = local(maintenant_ns);
    tm.isdst = -1;
    var heure = second;
    if (std.mem.eql(u8, premier, "hier")) {
        tm.mday -= 1;
    } else if (std.mem.eql(u8, premier, "aujourd'hui")) {
        // la date du jour est déjà en place
    } else if (jour(premier)) |j| {
        tm.mday = j.jour;
        tm.mon = j.mois - 1;
        tm.year = j.annee - 1900;
    } else if (second == null) {
        heure = premier;
    } else return null;

    const h = if (heure) |h| lireHeure(h) orelse return null else .{ 0, 0, 0 };
    tm.hour, tm.min, tm.sec = h;

    const attendu = tm;
    const s = mktime(&tm);
    if (s == -1) return null;
    // mktime accepte le 31 février et le décale : on le refuse.
    if (attendu.mday > 0 and (tm.mday != attendu.mday or tm.mon != attendu.mon)) return null;
    const ns = std.math.mul(i64, s, std.time.ns_per_s) catch return null;
    return if (ns <= maintenant_ns) ns else null;
}

fn duree(texte: []const u8) ?i64 {
    const fin = std.mem.findNone(u8, texte, "0123456789") orelse return null;
    if (fin == 0) return null;
    const nombre = std.fmt.parseInt(i64, texte[0..fin], 10) catch return null;
    const unite = std.mem.trimStart(u8, texte[fin..], " ");
    const ns: i64 = for ([_]struct { []const u8, i64 }{
        .{ "min", std.time.ns_per_min },
        .{ "h", std.time.ns_per_hour },
        .{ "j", std.time.ns_per_day },
    }) |u| {
        if (std.mem.eql(u8, unite, u[0])) break u[1];
    } else return null;
    if (nombre > 100 * 366 * 24 * 60) return null;
    return std.math.mul(i64, nombre, ns) catch null;
}

const Jour = struct { jour: c_int, mois: c_int, annee: c_int };

fn jour(texte: []const u8) ?Jour {
    const n = nombres(texte, '-') orelse {
        const f = nombres(texte, '/') orelse return null;
        return valider(.{ .jour = f[0], .mois = f[1], .annee = f[2] });
    };
    return valider(.{ .jour = n[2], .mois = n[1], .annee = n[0] });
}

fn valider(j: Jour) ?Jour {
    return if (j.jour >= 1 and j.jour <= 31 and j.mois >= 1 and j.mois <= 12 and j.annee >= 1970 and j.annee < 2200) j else null;
}

fn nombres(texte: []const u8, separateur: u8) ?[3]c_int {
    var it = std.mem.splitScalar(u8, texte, separateur);
    var n: [3]c_int = undefined;
    for (&n) |*x| x.* = std.fmt.parseInt(u15, it.next() orelse return null, 10) catch return null;
    return if (it.next() == null) n else null;
}

fn lireHeure(texte: []const u8) ?[3]c_int {
    var n: [3]c_int = .{ 0, 0, 0 };
    var it = std.mem.splitScalar(u8, texte, ':');
    var i: usize = 0;
    while (it.next()) |morceau| : (i += 1) {
        if (i == 3) return null;
        n[i] = std.fmt.parseInt(u7, morceau, 10) catch return null;
    }
    return if (i >= 2 and n[0] < 24 and n[1] < 60 and n[2] < 60) n else null;
}

const testing = std.testing;

fn enTexte(ns: i64) ![19]u8 {
    var tampon: [19]u8 = undefined;
    var w: std.Io.Writer = .fixed(&tampon);
    try ecrireJour(&w, ns);
    try w.writeByte(' ');
    try ecrireHeure(&w, ns);
    return tampon;
}

test "lire et afficher" {
    // Le point de départ est lui-même exprimé en heure locale : le test vaut dans tout fuseau.
    const loin = 4_000_000_000 * std.time.ns_per_s;
    const maintenant = lire("2026-12-22 21:14:05", loin).?;
    for ([_][2][]const u8{
        .{ "2026-12-20 9:30", "20/12/2026 09:30:00" },
        .{ "20/12/2026", "20/12/2026 00:00:00" },
        .{ "hier", "21/12/2026 00:00:00" },
        .{ "hier 18:00", "21/12/2026 18:00:00" },
        .{ "aujourd'hui 8:00", "22/12/2026 08:00:00" },
        .{ "18:00", "22/12/2026 18:00:00" },
        .{ "2h", "22/12/2026 19:14:05" },
        .{ "3 j", "19/12/2026 21:14:05" },
        .{ "30min", "22/12/2026 20:44:05" },
    }) |cas| {
        errdefer std.debug.print("pour {s}\n", .{cas[0]});
        try testing.expectEqualStrings(cas[1], &try enTexte(lire(cas[0], maintenant).?));
    }
    // Le premier du mois, « hier » change de mois.
    try testing.expectEqualStrings("30/11/2026 10:00:00", &try enTexte(lire("hier 10:00", lire("2026-12-01 12:00", loin).?).?));
}

test "dates refusées" {
    const maintenant = lire("2026-12-22 21:14:05", 4_000_000_000 * std.time.ns_per_s).?;
    for ([_][]const u8{
        "", "demain", "22:00", "2027-01-01", "2026-02-31", "2026-13-01", "25:00", "18:60", "hier soir", "3 semaines", "18", "-2h", "1:2:3:4", "hier 1 2",
    }) |texte| {
        errdefer std.debug.print("accepté à tort : {s}\n", .{texte});
        try testing.expectEqual(null, lire(texte, maintenant));
    }
}
