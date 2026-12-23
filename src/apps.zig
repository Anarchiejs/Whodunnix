//! Retrouve la commande d'une application dans ses fichiers `.desktop`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;

pub const App = struct {
    nom: []const u8,
    /// Nom dans la langue de l'utilisateur.
    titre: []const u8 = "",
    /// Nom de sa fiche `.desktop`, s'il y en a une.
    id: []const u8 = "",
    argv: []const []const u8,
    dossier: ?[]const u8 = null,
    /// L'application s'utilise dans un terminal.
    terminal: bool = false,
};

const Fiche = struct {
    id: []const u8,
    app: App,
    noms: []const []const u8,
    genre: enum { native, flatpak, snap },
    cachee: bool,

    /// Plus c'est petit, plus la fiche correspond à la demande.
    fn rang(f: Fiche, demande: []const u8) ?u32 {
        const base: u32 = if (std.ascii.eqlIgnoreCase(f.id, demande) or std.ascii.eqlIgnoreCase(sansSuffixe(f.id), demande))
            0
        else if (std.mem.eql(u8, std.fs.path.basename(programme(f.app.argv)), demande))
            1
        else for (f.noms) |nom| {
            if (std.ascii.eqlIgnoreCase(nom, demande)) break 2;
        } else return null;
        // À égalité : une fiche visible, puis la commande la plus simple.
        return base * 1000 + @as(u32, if (f.cachee) 500 else 0) + @as(u32, @intCast(@min(f.app.argv.len, 499)));
    }
};

pub fn trouver(arena: Allocator, io: Io, env: *const Map, demande: []const u8) !App {
    var meilleure: ?Fiche = null;
    var refusee: ?Fiche = null;
    for (try lireFiches(arena, io, env)) |f| {
        const rang = f.rang(demande) orelse continue;
        const place = if (f.genre == .native) &meilleure else &refusee;
        if (place.* == null or rang < place.*.?.rang(demande).?) place.* = f;
    }
    if (meilleure) |f| return f.app;
    if (refusee) |f| return if (f.genre == .flatpak) error.AppFlatpak else error.AppSnap;

    if (try dansPath(arena, io, env, demande)) return .{ .nom = demande, .argv = try arena.dupe([]const u8, &.{demande}) };
    return error.AppIntrouvable;
}

/// Les applications qu'une enquête peut ouvrir dans une fenêtre, par ordre alphabétique.
pub fn lister(arena: Allocator, io: Io, env: *const Map) ![]App {
    var liste: std.ArrayList(App) = .empty;
    for (try lireFiches(arena, io, env)) |f| {
        if (f.genre == .native and !f.cachee and !f.app.terminal) try liste.append(arena, f.app);
    }
    std.mem.sort(App, liste.items, {}, struct {
        fn avant(_: void, a: App, b: App) bool {
            return std.ascii.lessThanIgnoreCase(a.titre, b.titre);
        }
    }.avant);
    return liste.items;
}

/// `fr_FR.UTF-8` → `fr`.
fn langueDe(env: *const Map) []const u8 {
    for ([_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |variable| {
        const valeur = env.get(variable) orelse continue;
        if (valeur.len >= 2) return valeur[0 .. std.mem.findAny(u8, valeur, "_.@") orelse valeur.len];
    }
    return "";
}

fn dansPath(arena: Allocator, io: Io, env: *const Map, demande: []const u8) !bool {
    if (std.mem.findScalar(u8, demande, '/') != null) return executable(io, demande);
    var it = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ':');
    while (it.next()) |dossier| {
        if (executable(io, try std.fs.path.join(arena, &.{ dossier, demande }))) return true;
    }
    return false;
}

fn executable(io: Io, chemin: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, chemin, .{}) catch return false;
    if (stat.kind != .file) return false;
    Io.Dir.cwd().access(io, chemin, .{ .execute = true }) catch return false;
    return true;
}

fn lireFiches(arena: Allocator, io: Io, env: *const Map) ![]Fiche {
    var bases: std.ArrayList([]const u8) = .empty;
    if (env.get("XDG_DATA_HOME")) |chemin| {
        try bases.append(arena, chemin);
    } else if (env.get("HOME")) |maison| try bases.append(arena, try std.fs.path.join(arena, &.{ maison, ".local/share" }));
    var it = std.mem.tokenizeScalar(u8, env.get("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share", ':');
    while (it.next()) |chemin| try bases.append(arena, chemin);

    var fiches: std.ArrayList(Fiche) = .empty;
    // Une fiche personnelle remplace celle du système qui porte le même nom.
    var vues: std.StringHashMapUnmanaged(void) = .empty;
    for (bases.items) |base| {
        var dir = Io.Dir.cwd().openDir(io, try std.fs.path.join(arena, &.{ base, "applications" }), .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var parcours = try dir.walk(arena);
        while (parcours.next(io) catch null) |entree| {
            if (entree.kind != .file and entree.kind != .sym_link) continue;
            const chemin = std.mem.cutSuffix(u8, entree.path, ".desktop") orelse continue;
            const id = try arena.dupe(u8, chemin);
            std.mem.replaceScalar(u8, id, '/', '-');
            if ((try vues.getOrPut(arena, id)).found_existing) continue;
            const texte = dir.readFileAlloc(io, entree.path, arena, .limited(1 << 20)) catch continue;
            if (try analyser(arena, id, texte, langueDe(env))) |fiche| try fiches.append(arena, fiche);
        }
    }
    return fiches.items;
}

fn analyser(arena: Allocator, id: []const u8, texte: []const u8, langue: []const u8) !?Fiche {
    var f: Fiche = .{ .id = id, .app = .{ .nom = id, .id = id, .argv = &.{} }, .noms = &.{}, .genre = .native, .cachee = false };
    var noms: std.ArrayList([]const u8) = .empty;
    var dedans = false;
    var lignes = std.mem.splitScalar(u8, texte, '\n');
    while (lignes.next()) |brute| {
        const ligne = std.mem.trim(u8, brute, " \t\r");
        if (ligne.len == 0 or ligne[0] == '#') continue;
        if (ligne[0] == '[') {
            // Les autres groupes décrivent des actions, comme « nouvelle fenêtre ».
            if (dedans) break;
            dedans = std.mem.eql(u8, ligne, "[Desktop Entry]");
            continue;
        }
        if (!dedans) continue;
        const cle_brute, const valeur_brute = std.mem.cutScalar(u8, ligne, '=') orelse continue;
        const cle = std.mem.trimEnd(u8, cle_brute, " ");
        const valeur = std.mem.trimStart(u8, valeur_brute, " ");
        const vrai = std.mem.eql(u8, valeur, "true");
        if (std.mem.eql(u8, cle, "Name")) {
            f.app.nom = valeur;
            try noms.append(arena, valeur);
        } else if (std.mem.startsWith(u8, cle, "Name[")) {
            try noms.append(arena, valeur);
            if (langue.len > 0 and std.mem.eql(u8, cle[5 .. cle.len - 1], langue)) f.app.titre = valeur;
        } else if (std.mem.eql(u8, cle, "Exec")) {
            f.app.argv = try decouper(arena, valeur) orelse return null;
        } else if (std.mem.eql(u8, cle, "Path")) {
            if (valeur.len > 0) f.app.dossier = valeur;
        } else if (std.mem.eql(u8, cle, "Terminal")) {
            f.app.terminal = vrai;
        } else if (std.mem.eql(u8, cle, "NoDisplay")) {
            f.cachee = vrai;
        } else if (std.mem.eql(u8, cle, "Hidden")) {
            if (vrai) return null; // fiche supprimée par l'utilisateur
        } else if (std.mem.startsWith(u8, cle, "X-Flatpak")) {
            f.genre = .flatpak;
        } else if (std.mem.startsWith(u8, cle, "X-Snap")) {
            f.genre = .snap;
        }
    }
    if (f.app.argv.len == 0) return null;
    f.noms = noms.items;
    if (f.app.titre.len == 0) f.app.titre = f.app.nom;
    const prog = programme(f.app.argv);
    if (std.mem.eql(u8, std.fs.path.basename(prog), "flatpak")) f.genre = .flatpak;
    if (std.mem.startsWith(u8, prog, "/snap/") or std.mem.eql(u8, std.fs.path.basename(prog), "snap")) f.genre = .snap;
    return f;
}

/// Découpe une ligne `Exec` et retire les codes comme `%U`, qui désignent des fichiers à ouvrir.
/// `null` si un guillemet n'est pas fermé.
fn decouper(arena: Allocator, texte: []const u8) !?[]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    var mot: std.ArrayList(u8) = .empty;
    var commence = false;
    var guillemets = false;
    var i: usize = 0;
    while (i < texte.len) : (i += 1) {
        const c = texte[i];
        if (c == '"') {
            guillemets = !guillemets;
            commence = true;
        } else if (c == '\\' and i + 1 < texte.len) {
            i += 1;
            // Deux niveaux d'échappement : celui du fichier, puis celui des guillemets.
            if (texte[i] == '\\' and guillemets and i + 1 < texte.len and std.mem.findScalar(u8, "\"`$\\", texte[i + 1]) != null) i += 1;
            try mot.append(arena, texte[i]);
            commence = true;
        } else if (c == '%' and i + 1 < texte.len) {
            i += 1;
            if (texte[i] == '%') {
                try mot.append(arena, '%');
                commence = true;
            }
        } else if (c == ' ' and !guillemets) {
            if (commence) try argv.append(arena, try mot.toOwnedSlice(arena));
            commence = false;
        } else {
            try mot.append(arena, c);
            commence = true;
        }
    }
    if (guillemets) return null;
    if (commence) try argv.append(arena, try mot.toOwnedSlice(arena));
    return argv.items;
}

pub fn nomDuProgramme(argv: []const []const u8) []const u8 {
    return std.fs.path.basename(programme(argv));
}

/// Le vrai programme, sans le `env VARIABLE=valeur` qui le précède parfois.
fn programme(argv: []const []const u8) []const u8 {
    if (argv.len == 0) return "";
    if (!std.mem.eql(u8, std.fs.path.basename(argv[0]), "env")) return argv[0];
    for (argv[1..]) |mot| {
        if (std.mem.startsWith(u8, mot, "-") or std.mem.findScalar(u8, mot, '=') != null) continue;
        return mot;
    }
    return argv[0];
}

/// `org.x.editor` se demande aussi « editor ».
fn sansSuffixe(id: []const u8) []const u8 {
    const point = std.mem.findScalarLast(u8, id, '.') orelse return id;
    return id[point + 1 ..];
}

const testing = std.testing;

test "decouper" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const arena = arena_.allocator();
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "xed %U", &.{"xed"} },
        .{ "env A=1 /opt/x.appimage --no-sandbox %U", &.{ "env", "A=1", "/opt/x.appimage", "--no-sandbox" } },
        .{ "a \"b c\"  \"\" d%%", &.{ "a", "b c", "", "d%" } },
        .{ "a \"prix \\\\$5\"", &.{ "a", "prix $5" } },
        .{ "a --nom=%c fin", &.{ "a", "--nom=", "fin" } },
    }) |cas| {
        const argv = (try decouper(arena, cas[0])).?;
        try testing.expectEqual(cas[1].len, argv.len);
        for (cas[1], argv) |attendu, mot| try testing.expectEqualStrings(attendu, mot);
    }
    try testing.expectEqual(null, try decouper(arena, "a \"b"));
}

test "trouver" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const arena = arena_.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "perso/applications");
    try tmp.dir.createDirPath(io, "sys/applications/kde");
    for ([_][2][]const u8{
        .{ "sys/applications/org.x.editor.desktop", "[Desktop Entry]\nName=Text Editor\nName[fr]=Éditeur de texte\nExec=xed %U\n[Desktop Action n]\nExec=xed --new-window\n" },
        .{ "sys/applications/outil.desktop", "[Desktop Entry]\nName=Outil\nExec=outil-systeme\n" },
        .{ "perso/applications/outil.desktop", "[Desktop Entry]\nName=Outil\nExec=\"/opt/mon outil\" --a\nPath=/opt\nTerminal=true\n" },
        .{ "sys/applications/reglage-a.desktop", "[Desktop Entry]\nName=Thèmes\nExec=reglages themes\n" },
        .{ "sys/applications/reglage-b.desktop", "[Desktop Entry]\nName=Réglages\nExec=reglages\n" },
        .{ "sys/applications/md.obsidian.Obsidian.desktop", "[Desktop Entry]\nName=Obsidian\nExec=/usr/bin/flatpak run md.obsidian.Obsidian\nX-Flatpak=md.obsidian.Obsidian\n" },
        .{ "sys/applications/kde/lecteur.desktop", "[Desktop Entry]\nName=Lecteur\nExec=/snap/bin/lecteur\n" },
        .{ "perso/applications/retire.desktop", "[Desktop Entry]\nHidden=true\n" },
        .{ "sys/applications/retire.desktop", "[Desktop Entry]\nName=Retire\nExec=retire\n" },
    }) |f| try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });

    var env: Map = .init(arena);
    const racine = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try env.put("XDG_DATA_HOME", try std.fs.path.join(arena, &.{ racine, "perso" }));
    try env.put("XDG_DATA_DIRS", try std.fs.path.join(arena, &.{ racine, "sys" }));
    try env.put("PATH", "/usr/bin:/bin");

    for ([_][]const u8{ "xed", "org.x.editor", "Text Editor" }) |demande| {
        const app = try trouver(arena, io, &env, demande);
        try testing.expectEqual(1, app.argv.len);
        try testing.expectEqualStrings("xed", app.argv[0]);
    }
    try env.put("LANG", "fr_FR.UTF-8");
    const liste = try lister(arena, io, &env);
    // Ni Flatpak, ni Snap, ni application de terminal, ni fiche supprimée.
    try testing.expectEqual(3, liste.len);
    try testing.expectEqualStrings("Réglages", liste[0].titre);
    try testing.expectEqualStrings("Thèmes", liste[1].titre);
    try testing.expectEqualStrings("Éditeur de texte", liste[2].titre);
    const outil = try trouver(arena, io, &env, "outil");
    try testing.expectEqualStrings("/opt/mon outil", outil.argv[0]);
    try testing.expectEqualStrings("/opt", outil.dossier.?);
    try testing.expect(outil.terminal);
    try testing.expectEqual(1, (try trouver(arena, io, &env, "reglages")).argv.len);
    try testing.expectError(error.AppFlatpak, trouver(arena, io, &env, "obsidian"));
    try testing.expectError(error.AppSnap, trouver(arena, io, &env, "kde-lecteur"));
    try testing.expectError(error.AppIntrouvable, trouver(arena, io, &env, "retire"));
    try testing.expectEqualStrings("sh", (try trouver(arena, io, &env, "sh")).argv[0]);
}
