//! Lecture du clavier, ligne par ligne et sans bloquer.

const std = @import("std");
const bac = @import("bac.zig");

pub const Clavier = struct {
    tampon: [512]u8 = undefined,
    fin: usize = 0,
    rendu: usize = 0,

    /// Attend une ligne au plus `attente_ms`. Elle reste valable jusqu'à l'appel suivant.
    pub fn lire(c: *Clavier, attente_ms: i32) !union(enum) { ligne: []const u8, rien, fin } {
        std.mem.copyForwards(u8, &c.tampon, c.tampon[c.rendu..c.fin]);
        c.fin -= c.rendu;
        c.rendu = 0;
        while (true) {
            if (std.mem.findScalar(u8, c.tampon[0..c.fin], '\n')) |i| {
                c.rendu = i + 1;
                return .{ .ligne = c.tampon[0..i] };
            }
            if (c.fin == c.tampon.len) c.fin = 0; // une ligne absurde : on l'ignore
            var attendus = [_]std.posix.pollfd{.{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&attendus, attente_ms) == 0) return .rien;
            const lu = try std.posix.read(0, c.tampon[c.fin..]);
            if (lu == 0) return .fin;
            c.fin += lu;
        }
    }

    /// Vrai seulement pour un oui explicite. Une ligne vide, Ctrl+C ou la fin de l'entrée valent non.
    pub fn confirmer(c: *Clavier, w: *std.Io.Writer, comptime question: []const u8, valeurs: anytype) !bool {
        try w.print(question ++ " [o/N] ", valeurs);
        try w.flush();
        while (!bac.interrompu.load(.seq_cst)) switch (try c.lire(200)) {
            .rien => {},
            .fin => break,
            .ligne => |ligne| {
                const propre = std.mem.trim(u8, ligne, " \t\r");
                return std.ascii.eqlIgnoreCase(propre, "o") or std.ascii.eqlIgnoreCase(propre, "oui");
            },
        };
        try w.writeAll("\n");
        return false;
    }
};
