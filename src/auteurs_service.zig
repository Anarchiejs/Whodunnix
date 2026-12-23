//! Service système, lancé en root : dit quel programme modifie un réglage.
//!
//! Le noyau ne donne cette information qu'à root. Ce programme reste donc séparé et
//! minuscule : il ne lit aucun contenu, n'écrit aucun fichier, et n'accepte aucune demande.
//! Un utilisateur qui se connecte reçoit seulement les événements de son propre ~/.config.
//!
//! Chaque message : date en nanosecondes, NUL, programme, NUL, chemin relatif.

const std = @import("std");
const linux = std.os.linux;
const fanotify = linux.fanotify;
const programme = @import("programme.zig");

const prise_par_defaut = "/run/whodunnix/auteurs.sock";
const clients_max = 16;

const masque: fanotify.MarkMask = .{
    .CLOSE_WRITE = true,
    .MOVED_FROM = true,
    .MOVED_TO = true,
    .CREATE = true,
    .DELETE = true,
    .ATTRIB = true,
    .ONDIR = true,
};

const Client = struct {
    fd: i32,
    /// Ouvert une fois pour toutes sur le dossier de réglages de cet utilisateur.
    config: i32,
    chemin: [linux.PATH_MAX]u8 = undefined,
    taille: usize = 0,
};

var clients: [clients_max]?Client = @splat(null);
/// Pour les tests : un autre dossier que ~/.config, choisi au lancement par l'administrateur.
var dossier_impose: ?[]const u8 = null;

pub fn main(init: std.process.Init.Minimal) !u8 {
    if (linux.getuid() != 0) {
        std.debug.print("whodunnix-auteurs doit être lancé par le système, en root.\n", .{});
        return 1;
    }
    var args = init.args.iterate();
    _ = args.next();
    const prise = try ecouter(args.next() orelse prise_par_defaut);
    dossier_impose = args.next();

    const f = fanotify.InitFlags{ .CLOEXEC = true, .NONBLOCK = true, .REPORT_DIR_FID = true, .REPORT_NAME = true };
    const fan: i32 = @intCast(try verifier(linux.fanotify_init(f, 0)));

    while (true) {
        var attendus: [2 + clients_max]std.posix.pollfd = undefined;
        attendus[0] = .{ .fd = prise, .events = std.posix.POLL.IN, .revents = 0 };
        attendus[1] = .{ .fd = fan, .events = std.posix.POLL.IN, .revents = 0 };
        for (clients, attendus[2..]) |client, *a| {
            // Seule la déconnexion intéresse : rien de ce qu'un client envoie n'est lu.
            a.* = .{ .fd = if (client) |c| c.fd else -1, .events = 0, .revents = 0 };
        }
        _ = try std.posix.poll(&attendus, -1);
        for (attendus[2..], 0..) |a, i| if (a.revents != 0) retirer(fan, i);
        if (attendus[1].revents != 0) try lireEvenements(fan);
        if (attendus[0].revents != 0) accueillir(prise, fan);
    }
}

fn verifier(rc: usize) !usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .PERM, .ACCES => error.DroitsInsuffisants,
        else => |e| {
            std.debug.print("appel système refusé : {t}\n", .{e});
            return error.AppelSysteme;
        },
    };
}

fn ecouter(chemin: [:0]const u8) !i32 {
    const fd: i32 = @intCast(try verifier(linux.socket(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)));
    var adresse: linux.sockaddr.un = .{ .path = @splat(0) };
    if (chemin.len >= adresse.path.len) return error.CheminTropLong;
    @memcpy(adresse.path[0..chemin.len], chemin);
    _ = linux.unlink(chemin);
    _ = try verifier(linux.bind(fd, @ptrCast(&adresse), @sizeOf(linux.sockaddr.un)));
    // Tout le monde peut se connecter : chacun ne reçoit que ce qui le concerne.
    _ = try verifier(linux.chmod(chemin, 0o666));
    _ = try verifier(linux.listen(fd, 8));
    return fd;
}

const Compte = extern struct {
    nom: ?[*:0]const u8,
    passe: ?[*:0]const u8,
    uid: c_uint,
    gid: c_uint,
    infos: ?[*:0]const u8,
    maison: ?[*:0]const u8,
    shell: ?[*:0]const u8,
};
extern "c" fn getpwuid(uid: c_uint) ?*const Compte;

fn accueillir(prise: i32, fan: i32) void {
    const rc = linux.accept4(prise, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: i32 = @intCast(rc);
    const place = for (&clients) |*c| {
        if (c.* == null) break c;
    } else {
        _ = linux.close(fd);
        return;
    };
    place.* = preparer(fd) orelse {
        _ = linux.close(fd);
        return;
    };
    const ajout = linux.fanotify_mark(fan, .{ .ADD = true, .FILESYSTEM = true }, masque, place.*.?.config, null);
    if (linux.errno(ajout) != .SUCCESS) {
        std.debug.print("surveillance refusée : {t}\n", .{linux.errno(ajout)});
        _ = linux.close(place.*.?.config);
        _ = linux.close(fd);
        place.* = null;
    }
}

/// Le dossier vient du compte de celui qui se connecte, jamais de ce qu'il demande.
fn preparer(fd: i32) ?Client {
    var identite: extern struct { pid: i32, uid: u32, gid: u32 } = undefined;
    var taille: linux.socklen_t = @sizeOf(@TypeOf(identite));
    if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&identite), &taille)) != .SUCCESS) return null;
    const compte = getpwuid(identite.uid) orelse return null;
    const maison = std.mem.span(compte.maison orelse return null);

    var c: Client = .{ .fd = fd, .config = undefined };
    const chemin = (if (dossier_impose) |dossier|
        std.fmt.bufPrintSentinel(&c.chemin, "{s}", .{dossier}, 0)
    else
        std.fmt.bufPrintSentinel(&c.chemin, "{s}/.config", .{maison}, 0)) catch return null;
    const config = linux.open(chemin, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(config) != .SUCCESS) return null;
    c.config = @intCast(config);

    // Un lien pourrait mener chez quelqu'un d'autre : le dossier réel doit lui appartenir.
    var stat: linux.Statx = undefined;
    const ok = linux.errno(linux.statx(c.config, "", linux.AT.EMPTY_PATH, .{ .UID = true }, &stat)) == .SUCCESS and stat.uid == identite.uid;
    const reel = if (ok) cheminDe(c.config, &c.chemin) else null;
    if (reel) |texte| {
        c.taille = texte.len;
        return c;
    }
    _ = linux.close(c.config);
    return null;
}

fn retirer(fan: i32, i: usize) void {
    const c = clients[i].?;
    _ = linux.close(c.fd);
    _ = linux.close(c.config);
    clients[i] = null;
    for (clients) |autre| if (autre != null) return;
    // Plus personne n'écoute : le noyau n'a plus rien à signaler.
    _ = linux.fanotify_mark(fan, .{ .FLUSH = true, .FILESYSTEM = true }, .{}, linux.AT.FDCWD, "/");
}

fn cheminDe(fd: i32, tampon: []u8) ?[]const u8 {
    var lien: [32]u8 = undefined;
    const nom = std.fmt.bufPrintSentinel(&lien, "/proc/self/fd/{d}", .{fd}, 0) catch return null;
    const n = linux.readlink(nom, tampon.ptr, tampon.len);
    return if (linux.errno(n) == .SUCCESS) tampon[0..n] else null;
}

fn lireEvenements(fan: i32) !void {
    var tampon: [64 * 1024]u8 align(8) = undefined;
    while (true) {
        const lu = linux.read(fan, &tampon, tampon.len);
        switch (linux.errno(lu)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => return,
            else => return error.LectureFanotify,
        }
        var i: usize = 0;
        while (i + @sizeOf(fanotify.event_metadata) <= lu) {
            // Copié : le noyau n'aligne les événements que sur 4 octets.
            const e = std.mem.bytesToValue(fanotify.event_metadata, tampon[i..][0..@sizeOf(fanotify.event_metadata)]);
            if (e.event_len < e.metadata_len or e.metadata_len < @sizeOf(fanotify.event_metadata) or i + e.event_len > lu) break;
            traiter(e.pid, tampon[i + e.metadata_len .. i + e.event_len]);
            i += e.event_len;
        }
    }
}

fn traiter(pid: i32, infos: []const u8) void {
    if (pid <= 0 or infos.len < 20 or infos[0] != @backingInt(fanotify.EVENT_INFO_TYPE.DFID_NAME)) return;
    // En-tête (4 octets), système de fichiers (8), puis la poignée du dossier et le nom.
    const poignee = infos[12..];
    const taille = std.mem.readInt(u32, poignee[0..4], .native);
    if (taille > 128 or 8 + taille >= poignee.len) return;
    const nom = std.mem.sliceTo(poignee[8 + taille ..], 0);
    if (nom.len == 0 or std.mem.eql(u8, nom, ".")) return;

    var copie: [8 + 128]u8 align(8) = undefined;
    @memcpy(copie[0 .. 8 + taille], poignee[0 .. 8 + taille]);

    var auteur: ?programme.Nom = null;
    for (&clients) |*place| {
        const c = if (place.*) |*c| c else continue;
        const rc = linux.syscall3(.open_by_handle_at, @as(u32, @bitCast(c.config)), @intFromPtr(&copie), @as(u32, @bitCast(linux.O{ .PATH = true, .CLOEXEC = true })));
        if (linux.errno(rc) != .SUCCESS) continue; // autre disque, ou dossier disparu
        const fd: i32 = @intCast(rc);
        defer _ = linux.close(fd);
        var tampon: [linux.PATH_MAX]u8 = undefined;
        const dossier = cheminDe(fd, &tampon) orelse continue;
        const dedans = std.mem.cutPrefix(u8, dossier, c.chemin[0..c.taille]) orelse continue;
        if (dedans.len > 0 and dedans[0] != '/') continue;

        // Cherché seulement pour les réglages, et une seule fois.
        if (auteur == null) auteur = programme.nomDe(pid) orelse return;
        var message: [linux.PATH_MAX + 512]u8 = undefined;
        const relatif = std.mem.trimStart(u8, dedans, "/");
        const texte = std.fmt.bufPrint(&message, "{d}\x00{s}\x00{s}{s}{s}", .{
            maintenant(), auteur.?.texte(), relatif, if (relatif.len > 0) "/" else "", nom,
        }) catch continue;
        // Un client trop lent perd des messages : il ne doit jamais ralentir le service.
        _ = linux.sendto(c.fd, texte.ptr, texte.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
    }
}

fn maintenant() i64 {
    var t: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &t);
    return @as(i64, t.sec) * std.time.ns_per_s + t.nsec;
}
