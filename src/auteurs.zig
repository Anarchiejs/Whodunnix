//! Côté utilisateur : retient quel programme vient de toucher quel réglage.
//!
//! Pour les fichiers, l'information vient du service système `whodunnix-auteurs`, s'il est installé.
//! Pour le bureau, elle vient du bus de session : c'est toujours dconf-service qui écrit la
//! base, et seul le message qu'il a reçu dit qui l'a demandé.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const programme = @import("programme.zig");
const dconf = @import("dconf.zig");

pub const prise = "/run/whodunnix/auteurs.sock";
/// Au-delà, un signal ne peut plus expliquer un changement qu'on enregistre maintenant.
const memoire_ns = 60 * std.time.ns_per_s;

pub const Auteurs = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    chemin_prise: []const u8,

    fd: i32 = -1,
    fichiers: std.StringHashMapUnmanaged(Signal) = .empty,

    moniteur: ?std.process.Child = null,
    texte: std.ArrayList(u8) = .empty,
    en_cours: ?Demande = null,
    demandes: std.ArrayList(Demande) = .empty,

    pub const Signal = struct { auteur: programme.Nom, date_ns: i64 };
    /// Un message reçu par dconf-service : qui, quand, et quelles clés.
    const Demande = struct { auteur: programme.Nom, date_ns: i64, octets: std.ArrayList(u8) = .empty };

    pub fn deinit(a: *Auteurs) void {
        a.couper();
        if (a.moniteur) |*m| m.kill(a.io);
        var it = a.fichiers.keyIterator();
        while (it.next()) |chemin| a.gpa.free(chemin.*);
        a.fichiers.deinit(a.gpa);
        a.texte.deinit(a.gpa);
        if (a.en_cours) |*d| d.octets.deinit(a.gpa);
        for (a.demandes.items) |*d| d.octets.deinit(a.gpa);
        a.demandes.deinit(a.gpa);
    }

    /// Se relie à ce qui est disponible. Sans effet si c'est déjà fait ; peut être rappelé.
    pub fn relier(a: *Auteurs) void {
        if (a.fd < 0) a.fd = connecter(a.chemin_prise) orelse -1;
        if (a.moniteur == null and a.env.get("DBUS_SESSION_BUS_ADDRESS") != null) {
            a.moniteur = std.process.spawn(a.io, .{
                .argv = &.{ "dbus-monitor", "--session", "type='method_call',interface='ca.desrt.dconf.Writer',member='Change'" },
                .environ_map = a.env,
                .stdin = .ignore,
                .stdout = .pipe,
                .stderr = .ignore,
            }) catch null;
            if (a.moniteur) |m| {
                const drapeaux = linux.fcntl(m.stdout.?.handle, linux.F.GETFL, 0);
                const non_bloquant: u32 = @bitCast(linux.O{ .NONBLOCK = true });
                _ = linux.fcntl(m.stdout.?.handle, linux.F.SETFL, drapeaux | non_bloquant);
            }
        }
    }

    /// À surveiller avec poll ; -1 pour ce qui n'est pas relié.
    pub fn descripteurs(a: *const Auteurs) [2]i32 {
        return .{ a.fd, if (a.moniteur) |m| m.stdout.?.handle else -1 };
    }

    fn couper(a: *Auteurs) void {
        if (a.fd >= 0) _ = linux.close(a.fd);
        a.fd = -1;
    }

    pub fn lire(a: *Auteurs) !void {
        if (a.fd >= 0) try a.lireService();
        if (a.moniteur != null) try a.lireMoniteur();
    }

    fn lireService(a: *Auteurs) !void {
        var tampon: [linux.PATH_MAX + 512]u8 = undefined;
        while (true) {
            const lu = linux.read(a.fd, &tampon, tampon.len);
            switch (linux.errno(lu)) {
                .SUCCESS => if (lu == 0) return a.couper(),
                .INTR => continue,
                .AGAIN => return,
                else => return a.couper(),
            }
            var champs = std.mem.splitScalar(u8, tampon[0..lu], 0);
            const date = std.fmt.parseInt(i64, champs.next() orelse continue, 10) catch continue;
            const nom = champs.next() orelse continue;
            const chemin = champs.rest();
            if (nom.len == 0 or chemin.len == 0) continue;
            var auteur: programme.Nom = .{};
            auteur.taille = @min(nom.len, auteur.tampon.len);
            @memcpy(auteur.tampon[0..auteur.taille], nom[0..auteur.taille]);
            try a.noter(chemin, .{ .auteur = auteur, .date_ns = date });
        }
    }

    pub fn noter(a: *Auteurs, chemin: []const u8, signal: Signal) !void {
        if (a.fichiers.count() >= 4096) a.oublierAnciens(signal.date_ns);
        const place = try a.fichiers.getOrPut(a.gpa, chemin);
        if (!place.found_existing) {
            errdefer _ = a.fichiers.remove(chemin);
            place.key_ptr.* = try a.gpa.dupe(u8, chemin);
        }
        place.value_ptr.* = signal;
    }

    fn oublierAnciens(a: *Auteurs, date_ns: i64) void {
        while (true) {
            const vieux = cherche: {
                var it = a.fichiers.iterator();
                while (it.next()) |e| if (date_ns - e.value_ptr.date_ns > memoire_ns) break :cherche e.key_ptr.*;
                break :cherche null;
            } orelse break;
            _ = a.fichiers.remove(vieux);
            a.gpa.free(vieux);
        }
        // Une rafale de fichiers récents : mieux vaut perdre des noms que grossir sans fin.
        if (a.fichiers.count() < 4096) return;
        var it = a.fichiers.keyIterator();
        while (it.next()) |chemin| a.gpa.free(chemin.*);
        a.fichiers.clearRetainingCapacity();
    }

    fn lireMoniteur(a: *Auteurs) !void {
        var tampon: [8192]u8 = undefined;
        while (true) {
            const lu = linux.read(a.moniteur.?.stdout.?.handle, &tampon, tampon.len);
            switch (linux.errno(lu)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => break,
                else => return a.fermerMoniteur(),
            }
            if (lu == 0) return a.fermerMoniteur();
            try a.texte.appendSlice(a.gpa, tampon[0..lu]);
        }
        var debut: usize = 0;
        while (std.mem.findScalarPos(u8, a.texte.items, debut, '\n')) |fin| : (debut = fin + 1) {
            try a.ligneMoniteur(a.texte.items[debut..fin]);
        }
        a.texte.replaceRangeAssumeCapacity(0, debut, "");
    }

    fn fermerMoniteur(a: *Auteurs) void {
        a.moniteur.?.kill(a.io);
        a.moniteur = null;
        a.texte.clearRetainingCapacity();
    }

    fn ligneMoniteur(a: *Auteurs, ligne: []const u8) !void {
        if (std.mem.startsWith(u8, ligne, "method call ")) {
            if (a.en_cours) |*d| d.octets.deinit(a.gpa);
            a.en_cours = null;
            const expediteur = entre(ligne, "sender=", " ") orelse return;
            // Tout de suite : une commande comme « gsettings set » se termine en quelques millisecondes.
            const auteur = programme.nomDe(a.numeroDe(expediteur) orelse return) orelse return;
            a.en_cours = .{ .auteur = auteur, .date_ns = @intCast(Io.Timestamp.now(a.io, .real).nanoseconds) };
        } else if (a.en_cours) |*d| {
            const propre = std.mem.trim(u8, ligne, " ");
            if (std.mem.eql(u8, propre, "]")) {
                if (a.demandes.items.len >= 256) {
                    var vieille = a.demandes.orderedRemove(0);
                    vieille.octets.deinit(a.gpa);
                }
                try a.demandes.append(a.gpa, d.*);
                a.en_cours = null;
            } else if (!std.mem.startsWith(u8, propre, "array")) {
                var it = std.mem.tokenizeScalar(u8, propre, ' ');
                while (it.next()) |hexa| try d.octets.append(a.gpa, std.fmt.parseInt(u8, hexa, 16) catch return);
            }
        }
    }

    fn numeroDe(a: *Auteurs, expediteur: []const u8) ?i32 {
        var arena: std.heap.ArenaAllocator = .init(a.gpa);
        defer arena.deinit();
        const argument = std.fmt.allocPrint(arena.allocator(), "string:{s}", .{expediteur}) catch return null;
        const r = std.process.run(arena.allocator(), a.io, .{
            .argv = &.{ "dbus-send", "--session", "--print-reply=literal", "--dest=org.freedesktop.DBus", "/", "org.freedesktop.DBus.GetConnectionUnixProcessID", argument },
            .environ_map = a.env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
        }) catch return null;
        const numero = entre(r.stdout, "uint32 ", "\n") orelse return null;
        return std.fmt.parseInt(i32, std.mem.trim(u8, numero, " "), 10) catch null;
    }

    /// Le programme qui vient de modifier cet élément, s'il est connu.
    pub fn de(a: *const Auteurs, chemin: []const u8, maintenant_ns: i64) ?[]const u8 {
        if (std.mem.startsWith(u8, chemin, dconf.prefixe)) return a.deLaCle(chemin, maintenant_ns);
        // Un dossier déplacé ou supprimé explique ce qui arrive à son contenu.
        var fin = chemin.len;
        while (true) {
            if (a.fichiers.getPtr(chemin[0..fin])) |signal| {
                if (maintenant_ns - signal.date_ns <= memoire_ns) return signal.auteur.texte();
            }
            fin = std.mem.findScalarLast(u8, chemin[0..fin], '/') orelse return null;
        }
    }

    /// Qui a demandé de modifier cette clé, en dernier ?
    fn deLaCle(a: *const Auteurs, chemin: []const u8, maintenant_ns: i64) ?[]const u8 {
        const cle = chemin[dconf.prefixe.len..];
        var i = a.demandes.items.len;
        while (i > 0) {
            i -= 1;
            const d = &a.demandes.items[i];
            if (maintenant_ns - d.date_ns > memoire_ns) return null;
            if (nomme(d.octets.items, cle)) return d.auteur.texte();
        }
        return null;
    }
};

/// Le message cite chaque clé en entier, ou un dossier qui finit par `/` pour une remise à zéro.
fn nomme(octets: []const u8, cle: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, octets, 0);
    while (it.next()) |morceau| {
        const debut = std.mem.findScalar(u8, morceau, '/') orelse continue;
        const chemin = morceau[debut..];
        if (std.mem.eql(u8, chemin, cle)) return true;
        if (chemin.len > 1 and chemin[chemin.len - 1] == '/' and std.mem.startsWith(u8, cle, chemin)) return true;
    }
    return false;
}

fn entre(texte: []const u8, avant: []const u8, apres: []const u8) ?[]const u8 {
    const debut = (std.mem.find(u8, texte, avant) orelse return null) + avant.len;
    const fin = std.mem.findPos(u8, texte, debut, apres) orelse texte.len;
    return texte[debut..fin];
}

pub fn serviceActif(chemin: []const u8) bool {
    const fd = connecter(chemin) orelse return false;
    _ = linux.close(fd);
    return true;
}

fn connecter(chemin: []const u8) ?i32 {
    var adresse: linux.sockaddr.un = .{ .path = @splat(0) };
    if (chemin.len >= adresse.path.len) return null;
    @memcpy(adresse.path[0..chemin.len], chemin);
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    if (linux.errno(linux.connect(fd, @ptrCast(&adresse), @sizeOf(linux.sockaddr.un))) != .SUCCESS) {
        _ = linux.close(fd);
        return null;
    }
    return fd;
}

test "nomme : clé entière, dossier remis à zéro, et pas de ressemblance trompeuse" {
    const message = "/org/essai/lot/a\x00\x00\x00\x00\x01\x00\x00\x00\x00i\x00\x11/org/essai/lot/b\x00\x00x\x00";
    try std.testing.expect(nomme(message, "/org/essai/lot/a"));
    try std.testing.expect(nomme(message, "/org/essai/lot/b"));
    try std.testing.expect(!nomme(message, "/org/essai/lot/ab"));
    try std.testing.expect(!nomme(message, "/org/essai/lot"));
    try std.testing.expect(nomme("/org/essai/\x00\x00", "/org/essai/lot/a"));
}
