//! Lance une application avec d'autres réglages, dans un bac à sable bubblewrap.
//!
//! Le disque est en lecture seule. Le dossier personnel paraît modifiable, mais tout
//! ce qui y est écrit reste en mémoire et disparaît à la fin de l'essai.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;
const depot = @import("depot.zig");
const dconf = @import("dconf.zig");
const apps = @import("apps.zig");

pub const Options = struct {
    /// Chemins complets.
    config: []const u8,
    maison: []const u8,
    /// Où préparer l'essai : de préférence un dossier en mémoire, propre à l'utilisateur.
    travail: []const u8,
    env: *const Map,
    reseau: bool = false,
    /// Le thème vient sinon du vrai bureau, et non des réglages essayés.
    ecran_separe: bool = false,
};

pub const Resultat = union(enum) {
    /// Code de sortie de l'application, une fois toutes ses fenêtres fermées.
    fini: u8,
    /// Arrêtée par un signal, comme un plantage.
    plante: u8,
    /// L'essai a été coupé avant la fin.
    interrompu,
    introuvable,
    /// Le bac à sable lui-même n'a pas démarré.
    bac_en_echec,
};

/// Commande interne, exécutée dans le bac : voir `interieur`.
pub const commande_interieure = "__interieur";

const dans_bac = struct {
    const programme = "/tmp/whodunnix-programme";
    const bus = "/tmp/whodunnix-bus.conf";
    const signal = "/tmp/whodunnix-signal";
};

/// La configuration de session habituelle. Sans la ligne AppArmor, dconf ne peut
/// rien écrire quand le système est en lecture seule.
const bus_conf =
    \\<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
    \\<busconfig><include>/usr/share/dbus-1/session.conf</include><apparmor mode="disabled"/></busconfig>
    \\
;

/// Ces variables relieraient l'application au vrai bureau ou à ses secrets.
const variables_retirees = [_][]const u8{
    "DBUS_SESSION_BUS_ADDRESS", "SESSION_MANAGER",    "SSH_AUTH_SOCK",        "GNOME_KEYRING_CONTROL",
    "AT_SPI_BUS_ADDRESS",       "DESKTOP_STARTUP_ID", "XDG_ACTIVATION_TOKEN", "GPG_AGENT_INFO",
};

const xsettings = [_][]const u8{
    "/usr/libexec/csd-xsettings",
    "/usr/lib/x86_64-linux-gnu/cinnamon-settings-daemon/csd-xsettings",
};

pub const Bac = struct {
    arena: Allocator,
    io: Io,
    o: Options,
    chemin: []const u8,
    dir: Dir,
    avec_reglages: bool = false,

    /// Crée le dossier privé de l'essai.
    pub fn creer(arena: Allocator, io: Io, o: Options) !Bac {
        try nettoyerRestes(arena, io, o.travail);
        const chemin = try std.fmt.allocPrint(arena, "{s}/" ++ prefixe_travail ++ "{d}", .{ o.travail, linux.getpid() });
        Dir.cwd().createDir(io, chemin, .fromMode(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
        var dir = try Dir.cwd().openDir(io, chemin, .{ .iterate = true });
        errdefer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "bus.conf", .data = bus_conf });
        return .{ .arena = arena, .io = io, .o = o, .chemin = chemin, .dir = dir };
    }

    pub fn detruire(b: *Bac) void {
        b.dir.close(b.io);
        Dir.cwd().deleteTree(b.io, b.chemin) catch {};
    }

    /// Prépare les réglages à présenter à l'application. Ce qui est inconnu garde sa
    /// version actuelle. `cles` : toutes les clés du bureau, ou `null` pour les laisser telles quelles.
    pub fn preparer(b: *Bac, d: *depot.Depot, etats: []const depot.Etat, cles: ?[]const dconf.Cle) !void {
        const io = b.io;
        b.dir.deleteTree(io, "reglages") catch {};
        try b.dir.createDir(io, "reglages", .fromMode(0o700));
        var couche = try b.dir.openDir(io, "reglages", .{ .iterate = true });
        defer couche.close(io);
        var config = try Dir.cwd().openDir(io, b.o.config, .{});
        defer config.close(io);

        var dossiers: std.StringArrayHashMapUnmanaged(void) = .empty;
        // D'abord ce qui existait : un fichier d'alors peut occuper la place d'un dossier d'aujourd'hui.
        for (etats) |etat| {
            if (estCle(etat.chemin)) continue;
            const version = switch (etat.contenu) {
                .present => |version| version,
                else => continue,
            };
            try b.noterDossiers(&dossiers, etat.chemin);
            try d.ecrireVersion(b.arena, couche, etat.chemin, version);
        }
        for (etats) |etat| {
            if (estCle(etat.chemin) or etat.contenu != .absent) continue;
            // Déjà absent aujourd'hui : rien à cacher.
            _ = config.statFile(io, etat.chemin, .{ .follow_symlinks = false }) catch continue;
            if (std.fs.path.dirname(etat.chemin)) |parent| {
                couche.createDirPath(io, parent) catch |err| switch (err) {
                    error.NotDir, error.PathAlreadyExists => continue, // un fichier d'alors le cache déjà
                    else => return err,
                };
                try b.noterDossiers(&dossiers, etat.chemin);
            }
            // Un « whiteout » : pour overlayfs, ce fichier n'existe pas. Aucun droit spécial n'est requis.
            const nom = try b.arena.dupeSentinel(u8, etat.chemin, 0);
            switch (linux.errno(linux.mknodat(couche.handle, nom, linux.S.IFCHR, 0))) {
                .SUCCESS, .EXIST => {},
                else => return error.MasquageImpossible,
            }
        }

        if (cles) |liste| {
            try couche.createDirPath(io, "dconf");
            try dossiers.put(b.arena, "dconf", {});
            b.dir.deleteTree(io, "cles") catch {};
            try b.dir.createDir(io, "cles", .fromMode(0o700));
            try dconf.construire(b.arena, io, b.o.env, liste, try b.sous("cles"), try b.sous("reglages/" ++ dconf.chemin_base));
        }

        // Le dossier du dessus impose ses droits : on reprend ceux des vrais.
        try dossiers.put(b.arena, ".", {});
        for (dossiers.keys()) |dossier| {
            const stat = config.statFile(io, dossier, .{}) catch continue;
            if (stat.kind != .directory or stat.permissions.toMode() & 0o700 != 0o700) continue;
            couche.setFilePermissions(io, dossier, stat.permissions, .{}) catch {};
        }
        b.avec_reglages = true;
    }

    fn noterDossiers(b: *Bac, dossiers: *std.StringArrayHashMapUnmanaged(void), chemin: []const u8) !void {
        var parent = std.fs.path.dirname(chemin);
        while (parent) |dossier| : (parent = std.fs.path.dirname(dossier)) try dossiers.put(b.arena, dossier, {});
    }

    fn sous(b: *Bac, nom: []const u8) ![]const u8 {
        return std.fs.path.join(b.arena, &.{ b.chemin, nom });
    }

    /// Démarre l'application. L'essai continue jusqu'à `attendre` ou `arreter`.
    pub fn demarrer(b: *Bac, app: apps.App) !Essai {
        const io = b.io;
        const arena = b.arena;
        b.dir.deleteTree(io, "signal") catch {};
        try b.dir.createDir(io, "signal", .fromMode(0o700));

        var env: Map = .init(arena);
        for (b.o.env.keys(), b.o.env.values()) |cle, valeur| try env.put(cle, valeur);
        for (variables_retirees) |variable| _ = env.swapRemove(variable);
        // Une AppImage se monte d'habitude avec FUSE, impossible ici : elle se décompresse à la place.
        try env.put("APPIMAGE_EXTRACT_AND_RUN", "1");
        // Electron veut créer son propre bac à sable, ce que le système refuse dans le nôtre.
        // On ne l'en dispense que sans réseau : aucune page extérieure ne peut alors être ouverte.
        if (!b.o.reseau) try env.put("ELECTRON_DISABLE_SANDBOX", "1");

        var ecran: ?std.process.Child = null;
        errdefer if (ecran) |*e| e.kill(io);
        if (b.o.ecran_separe) {
            const numero, ecran = try ouvrirEcran(arena, io, b.o.env);
            try env.put("DISPLAY", try std.fmt.allocPrint(arena, ":{d}", .{numero}));
            _ = env.swapRemove("XAUTHORITY");
            _ = env.swapRemove("WAYLAND_DISPLAY");
            try env.put("GDK_BACKEND", "x11");
        }

        var a: std.ArrayList([]const u8) = .empty;
        try a.appendSlice(arena, &.{
            "bwrap",             "--ro-bind", "/",    "/",
            "--dev-bind",        "/dev",      "/dev", "--proc",
            "/proc",             "--tmpfs",   "/tmp", "--unshare-pid",
            "--die-with-parent",
        });
        if (!b.o.reseau) try a.append(arena, "--unshare-net");
        // Chaque bus D-Bus interroge AppArmor par ce fichier, y compris celui de l'accessibilité,
        // et échoue s'il est en lecture seule. Il ne permet que de poser des questions.
        try lier(arena, &a, "--bind-try", "/sys/kernel/security/apparmor/.access");

        if (env.get("XDG_RUNTIME_DIR")) |runtime| if (std.fs.path.isAbsolute(runtime)) {
            try a.appendSlice(arena, &.{ "--perms", "0700", "--tmpfs", runtime });
            // Le son passe ; le reste (bus, trousseau, agent SSH) reste caché.
            for ([_][]const u8{ "pulse", "pipewire-0" }) |nom| try lier(arena, &a, "--ro-bind-try", try std.fs.path.join(arena, &.{ runtime, nom }));
            // Un nom vide relierait tout le dossier, bus compris.
            if (env.get("WAYLAND_DISPLAY")) |nom| if (nom.len > 0 and std.mem.findScalar(u8, nom, '/') == null) {
                try lier(arena, &a, "--ro-bind-try", try std.fs.path.join(arena, &.{ runtime, nom }));
            };
        };
        if (env.get("DISPLAY")) |affichage| if (numeroEcran(affichage)) |numero| {
            try lier(arena, &a, "--ro-bind-try", try std.fmt.allocPrint(arena, "/tmp/.X11-unix/X{s}", .{numero}));
        };

        try a.appendSlice(arena, &.{ "--overlay-src", b.o.maison, "--tmp-overlay", b.o.maison });
        try a.appendSlice(arena, &.{ "--overlay-src", b.o.config });
        if (b.avec_reglages) try a.appendSlice(arena, &.{ "--overlay-src", try b.sous("reglages") });
        try a.appendSlice(arena, &.{ "--tmp-overlay", b.o.config });
        // Après le dossier personnel, qui l'aurait recouvert.
        if (env.get("XAUTHORITY")) |fichier| if (std.fs.path.isAbsolute(fichier)) {
            const stat = Dir.cwd().statFile(io, fichier, .{}) catch null;
            if (stat != null and stat.?.kind == .file) try lier(arena, &a, "--ro-bind-try", fichier);
        };

        const moi = try Dir.cwd().realPathFileAlloc(io, "/proc/self/exe", arena);
        try a.appendSlice(arena, &.{
            "--ro-bind", moi,                    dans_bac.programme,
            "--ro-bind", try b.sous("bus.conf"), dans_bac.bus,
            "--bind",    try b.sous("signal"),   dans_bac.signal,
        });
        if (app.dossier) |dossier| try a.appendSlice(arena, &.{ "--chdir", dossier });
        try a.appendSlice(arena, &.{ "--", "dbus-run-session", "--config-file=" ++ dans_bac.bus, "--", dans_bac.programme, commande_interieure });
        try a.append(arena, if (b.o.ecran_separe) "ecran-separe" else "ecran-commun");
        try a.appendSlice(arena, app.argv);

        const journal = try b.dir.createFile(io, "sortie.txt", .{ .permissions = .fromMode(0o600) });
        defer journal.close(io);
        const canal: std.process.SpawnOptions.StdIo = if (app.terminal) .inherit else .{ .file = journal };
        const enfant = std.process.spawn(io, .{
            .argv = a.items,
            .environ_map = &env,
            .stdin = if (app.terminal) .inherit else .ignore,
            .stdout = canal,
            .stderr = canal,
            // Ctrl+C ne doit atteindre que ce programme, qui arrête l'essai proprement.
            .pgid = if (app.terminal) null else 0,
        }) catch |err| return if (err == error.FileNotFound) error.BwrapAbsent else err;
        return .{ .bac = b, .enfant = enfant, .ecran = ecran };
    }

    /// Ce que l'application a écrit, sans les messages du bus privé.
    pub fn sortie(b: *Bac) ![]const u8 {
        const brute = b.dir.readFileAlloc(b.io, "sortie.txt", b.arena, .limited(4 << 20)) catch return "";
        var propre: std.ArrayList(u8) = .empty;
        var lignes = std.mem.splitScalar(u8, std.mem.trimEnd(u8, brute, "\n"), '\n');
        while (lignes.next()) |ligne| {
            if (ligne.len == 0 or std.mem.startsWith(u8, ligne, "dbus-daemon[") or std.mem.startsWith(u8, ligne, "fusermount3:")) continue;
            try propre.appendSlice(b.arena, ligne);
            try propre.append(b.arena, '\n');
        }
        return propre.items;
    }
};

pub const Essai = struct {
    bac: *Bac,
    enfant: std.process.Child,
    ecran: ?std.process.Child,

    /// L'application, ou un processus qu'elle a lancé, tourne-t-elle encore ?
    pub fn vivant(e: *Essai) bool {
        const pid = e.enfant.id orelse return false;
        var info = std.mem.zeroes(linux.siginfo_t);
        // NOWAIT : `attendre` pourra encore recueillir le résultat.
        const rc = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
        return linux.errno(rc) == .SUCCESS and std.mem.readInt(i32, std.mem.asBytes(&info)[0..4], .native) == 0;
    }

    /// Attend que l'application se termine d'elle-même, ou que l'utilisateur coupe l'essai.
    pub fn attendre(e: *Essai) !Resultat {
        while (e.vivant()) {
            if (interrompu.load(.seq_cst)) {
                e.arreter();
                return .interrompu;
            }
            try e.bac.io.sleep(.fromMilliseconds(20), .awake);
        }
        const fin = e.enfant.wait(e.bac.io);
        if (e.ecran) |*ecran| ecran.kill(e.bac.io);
        _ = try fin;
        return e.lireResultat();
    }

    /// Coupe l'application et tout ce qu'elle a lancé : le noyau s'en charge
    /// quand le premier processus du bac disparaît.
    pub fn arreter(e: *Essai) void {
        // Pendant sa préparation, bwrap n'a pas encore lié son processus intérieur à lui :
        // coupé à cet instant, il laisserait l'application lui survivre.
        for (0..150) |_| {
            if (!e.vivant()) break;
            e.bac.dir.access(e.bac.io, "signal/debut", .{}) catch {
                e.bac.io.sleep(.fromMilliseconds(20), .awake) catch break;
                continue;
            };
            break;
        }
        e.enfant.kill(e.bac.io);
        if (e.ecran) |*ecran| ecran.kill(e.bac.io);
    }

    fn lireResultat(e: *Essai) Resultat {
        const b = e.bac;
        b.dir.access(b.io, "signal/debut", .{}) catch return .bac_en_echec;
        var tampon: [64]u8 = undefined;
        const texte = b.dir.readFile(b.io, "signal/fin", &tampon) catch return .interrompu;
        const genre, const nombre = std.mem.cutScalar(u8, texte, ' ') orelse return .introuvable;
        const code = std.fmt.parseInt(u8, nombre, 10) catch return .interrompu;
        return if (std.mem.eql(u8, genre, "code")) .{ .fini = code } else .{ .plante = code };
    }
};

fn lier(arena: Allocator, a: *std.ArrayList([]const u8), mode: []const u8, chemin: []const u8) !void {
    try a.appendSlice(arena, &.{ mode, chemin, chemin });
}

fn estCle(chemin: []const u8) bool {
    return std.mem.startsWith(u8, chemin, dconf.prefixe) or std.mem.eql(u8, chemin, dconf.chemin_base);
}

/// `:0.0` → `0`. `null` pour un écran distant, qui passe par le réseau.
fn numeroEcran(affichage: []const u8) ?[]const u8 {
    const reste = std.mem.cutPrefix(u8, affichage, ":") orelse std.mem.cutPrefix(u8, affichage, "unix:") orelse return null;
    const numero = reste[0 .. std.mem.findScalar(u8, reste, '.') orelse reste.len];
    return if (numero.len > 0 and std.mem.findNone(u8, numero, "0123456789") == null) numero else null;
}

fn ouvrirEcran(arena: Allocator, io: Io, env: *const Map) !struct { u32, std.process.Child } {
    for (90..190) |i| {
        const numero: u32 = @intCast(i);
        const prise = try std.fmt.allocPrint(arena, "/tmp/.X11-unix/X{d}", .{numero});
        const verrou = try std.fmt.allocPrint(arena, "/tmp/.X{d}-lock", .{numero});
        if (existe(io, prise) or existe(io, verrou)) continue;
        var ecran = std.process.spawn(io, .{
            .argv = &.{ "Xephyr", try std.fmt.allocPrint(arena, ":{d}", .{numero}), "-screen", "1280x800", "-resizeable", "-nolisten", "tcp", "-title", "Whodunnix : essai" },
            .environ_map = env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| return if (err == error.FileNotFound) error.XephyrAbsent else err;
        for (0..100) |_| {
            if (existe(io, prise)) return .{ numero, ecran };
            try io.sleep(.fromMilliseconds(50), .awake);
        }
        ecran.kill(io);
        return error.EcranEnEchec;
    }
    return error.EcranEnEchec;
}

fn existe(io: Io, chemin: []const u8) bool {
    Dir.cwd().access(io, chemin, .{}) catch return false;
    return true;
}

const prefixe_travail = "whodunnix-essai-";

/// Retire les dossiers d'essais dont le programme n'existe plus.
fn nettoyerRestes(arena: Allocator, io: Io, travail: []const u8) !void {
    var dir = try Dir.cwd().openDir(io, travail, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var restes: std.ArrayList([]const u8) = .empty;
    while (it.next(io) catch null) |entree| {
        const numero = std.mem.cutPrefix(u8, entree.name, prefixe_travail) orelse continue;
        const pid = std.fmt.parseInt(linux.pid_t, numero, 10) catch continue;
        if (pid <= 0 or linux.errno(linux.kill(pid, @fromBackingInt(0))) != .SRCH) continue;
        try restes.append(arena, try arena.dupe(u8, entree.name));
    }
    for (restes.items) |nom| dir.deleteTree(io, nom) catch {};
}

/// L'utilisateur a demandé l'arrêt.
pub var interrompu: std.atomic.Value(bool) = .init(false);

fn surSignal(_: linux.SIG) callconv(.c) void {
    interrompu.store(true, .seq_cst);
}

/// Ctrl+C coupe l'essai, mais laisse le programme effacer son dossier de travail.
pub fn intercepterSignaux() void {
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = surSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for ([_]linux.SIG{ .INT, .TERM, .HUP }) |signal| std.posix.sigaction(signal, &action, null);
}

/// Dans le bac : lance l'application et attend aussi les processus qu'elle laisse derrière elle.
/// Beaucoup de lanceurs se terminent aussitôt, alors que leur fenêtre reste ouverte.
pub fn interieur(io: Io, args: []const []const u8) !void {
    var signal = try Dir.cwd().openDir(io, dans_bac.signal, .{});
    try signal.writeFile(io, .{ .sub_path = "debut", .data = "" });

    var theme: ?linux.pid_t = null;
    if (std.mem.eql(u8, args[0], "ecran-separe")) {
        for (xsettings) |chemin| {
            if (!existe(io, chemin)) continue;
            const service = std.process.spawn(io, .{ .argv = &.{chemin}, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch break;
            theme = service.id;
            // Les applications lisent le thème à leur ouverture : il doit être prêt avant.
            try io.sleep(.fromMilliseconds(1000), .awake);
            break;
        }
    }

    const PR_SET_CHILD_SUBREAPER = 36;
    _ = linux.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0);
    const app = std.process.spawn(io, .{ .argv = args[1..] }) catch {
        return signal.writeFile(io, .{ .sub_path = "fin", .data = "introuvable" });
    };

    var texte: []const u8 = "code 0";
    var tampon: [32]u8 = undefined;
    while (resteAutreQue(io, theme)) {
        var statut: i32 = 0;
        const rc = linux.wait4(-1, &statut, 0, null);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => break,
        }
        if (rc != @as(usize, @intCast(app.id.?))) continue;
        const s: u32 = @bitCast(statut);
        texte = if (linux.W.IFEXITED(s))
            try std.fmt.bufPrint(&tampon, "code {d}", .{linux.W.EXITSTATUS(s)})
        else
            try std.fmt.bufPrint(&tampon, "signal {d}", .{@as(u32, s & 0x7f)});
    }
    try signal.writeFile(io, .{ .sub_path = "fin", .data = texte });
    if (theme) |pid| _ = linux.kill(pid, .TERM);
}

/// Reste-t-il un enfant, à part le service de thème qui ne s'arrête jamais seul ?
fn resteAutreQue(io: Io, exclu: ?linux.pid_t) bool {
    var chemin: [64]u8 = undefined;
    const pid = linux.getpid();
    var tampon: [4096]u8 = undefined;
    const texte = Dir.cwd().readFile(io, std.fmt.bufPrint(&chemin, "/proc/{d}/task/{d}/children", .{ pid, pid }) catch return true, &tampon) catch return true;
    var it = std.mem.tokenizeScalar(u8, texte, ' ');
    while (it.next()) |numero| {
        if ((std.fmt.parseInt(linux.pid_t, numero, 10) catch return true) != exclu) return true;
    }
    return false;
}

test "numeroEcran" {
    try std.testing.expectEqualStrings("0", numeroEcran(":0").?);
    try std.testing.expectEqualStrings("12", numeroEcran(":12.0").?);
    try std.testing.expectEqual(null, numeroEcran("machine:10.0"));
    try std.testing.expectEqual(null, numeroEcran(":../x"));
}
