//! Nom lisible d'un programme en cours, d'après son numéro.

const std = @import("std");
const linux = std.os.linux;

pub const Nom = struct {
    tampon: [64]u8 = undefined,
    taille: usize = 0,

    pub fn texte(n: *const Nom) []const u8 {
        return n.tampon[0..n.taille];
    }

    fn poser(n: *Nom, valeur: []const u8) void {
        n.taille = @min(valeur.len, n.tampon.len);
        @memcpy(n.tampon[0..n.taille], valeur[0..n.taille]);
    }
};

/// `null` si le programme s'est déjà terminé.
pub fn nomDe(pid: i32) ?Nom {
    var nom: Nom = .{};
    var tampon: [4096]u8 = undefined;
    const comm = lire(pid, "comm", &tampon) orelse return null;
    nom.poser(std.mem.trimEnd(u8, comm, "\n"));
    if (nom.taille == 0) return null;

    // « python3 » ou « sh » ne disent rien : c'est le script qui intéresse.
    if (!estInterprete(nom.texte())) return nom;
    const cmdline = lire(pid, "cmdline", &tampon) orelse return nom;
    if (scriptDe(cmdline)) |script| nom.poser(script);
    return nom;
}

fn estInterprete(nom: []const u8) bool {
    for ([_][]const u8{ "sh", "bash", "dash", "zsh", "fish", "node", "perl", "ruby", "gjs", "cjs" }) |i| {
        if (std.mem.eql(u8, nom, i)) return true;
    }
    return std.mem.startsWith(u8, nom, "python");
}

/// Premier argument qui n'est pas une option. Rien après `-c` : c'est du code, pas un nom.
fn scriptDe(cmdline: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, cmdline, 0);
    _ = it.next();
    while (it.next()) |mot| {
        if (std.mem.eql(u8, mot, "-c") or std.mem.eql(u8, mot, "-e")) return null;
        if (mot[0] == '-') continue;
        const base = std.fs.path.basename(mot);
        return if (base.len > 0) base else null;
    }
    return null;
}

/// Appels directs, sans allocation : un programme bref peut disparaître d'un instant à l'autre.
fn lire(pid: i32, fichier: []const u8, tampon: []u8) ?[]const u8 {
    var chemin: [64]u8 = undefined;
    const complet = std.fmt.bufPrintSentinel(&chemin, "/proc/{d}/{s}", .{ pid, fichier }, 0) catch return null;
    const fd = linux.open(complet, .{ .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(fd));
    const n = linux.read(@intCast(fd), tampon.ptr, tampon.len);
    return if (linux.errno(n) == .SUCCESS) tampon[0..n] else null;
}

test "scriptDe" {
    try std.testing.expectEqualStrings("cinnamon-settings.py", scriptDe("python3\x00/usr/share/cinnamon/cinnamon-settings.py\x00themes\x00").?);
    try std.testing.expectEqualStrings("x.sh", scriptDe("bash\x00-x\x00/opt/x.sh\x00").?);
    try std.testing.expectEqual(null, scriptDe("sh\x00-c\x00echo secret > f\x00"));
    try std.testing.expectEqual(null, scriptDe("bash\x00"));
}

test "nomDe" {
    try std.testing.expect(nomDe(linux.getpid()) != null);
    try std.testing.expectEqual(null, nomDe(std.math.maxInt(i32)));
}
