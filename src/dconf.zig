//! Réglages du bureau. Ils tiennent tous dans un seul fichier binaire, `dconf/user` :
//! chaque clé est donc suivie séparément, sous un chemin comme `dconf:/org/cinnamon/theme/name`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const filtre = @import("filtre.zig");
const Element = @import("balayage.zig").Element;

pub const prefixe = "dconf:";
/// Relatif au dossier de réglages.
pub const chemin_base = "dconf/user";

pub const Cle = struct {
    /// Avec le préfixe `dconf:`.
    chemin: []const u8,
    /// En notation GVariant, sur une seule ligne : `'texte'`, `12`, `['a', 'b']`.
    valeur: []const u8,
};

pub const Lecteur = struct {
    /// Chemin complet du dossier de réglages.
    config: []const u8,
    env: *const std.process.Environ.Map,
    /// Profil qui se limite à la base de l'utilisateur, sans celles du système.
    profil: ?[]const u8 = null,

    /// Lecture seule. Une base absente donne une liste vide, une base abîmée une erreur.
    pub fn lire(l: Lecteur, arena: Allocator, io: Io) ![]Cle {
        const chemin = try std.fs.path.join(arena, &.{ l.config, chemin_base });
        const taille = tailleControlee(io, chemin) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        const sortie = try dconf(arena, io, l.env, &.{
            .{ "XDG_CONFIG_HOME", l.config },
            .{ "DCONF_PROFILE", l.profil orelse "" },
        }, &.{ "dconf", "dump", "/" });
        const cles = try analyser(arena, sortie);
        // `dconf dump` ne signale pas une base abîmée : il affiche seulement une liste vide.
        if (cles.len == 0 and taille > taille_base_vide_max) return error.BaseDconfAbimee;
        return cles;
    }
};

/// Une base réellement vide fait 32 ou 61 octets selon l'outil qui l'a écrite.
const taille_base_vide_max = 100;

/// Contrôle l'en-tête GVDB : signature, version, options, début et fin de la table principale.
fn tailleControlee(io: Io, chemin: []const u8) !u64 {
    const fichier = try Io.Dir.cwd().openFile(io, chemin, .{});
    defer fichier.close(io);
    const taille = try fichier.length(io);
    var tete: [24]u8 = undefined;
    if (try fichier.readPositionalAll(io, &tete, 0) < tete.len) return error.BaseDconfAbimee;
    const debut = std.mem.readInt(u32, tete[16..20], .little);
    const fin = std.mem.readInt(u32, tete[20..24], .little);
    if (!std.mem.eql(u8, tete[0..8], "GVariant") or debut > fin or fin > taille) return error.BaseDconfAbimee;
    return taille;
}

fn dconf(arena: Allocator, io: Io, env: *const std.process.Environ.Map, ajouts: []const [2][]const u8, argv: []const []const u8) ![]const u8 {
    var copie: std.process.Environ.Map = .init(arena);
    for (env.keys(), env.values()) |cle, valeur| try copie.put(cle, valeur);
    for (ajouts) |ajout| {
        if (ajout[1].len > 0) try copie.put(ajout[0], ajout[1]);
    }
    const resultat = std.process.run(arena, io, .{
        .argv = argv,
        .environ_map = &copie,
        .stdout_limit = .limited(64 << 20),
        .stderr_limit = .limited(1 << 20),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    }) catch |err| return switch (err) {
        error.FileNotFound => error.DconfAbsent,
        else => err,
    };
    if (resultat.term != .exited or resultat.term.exited != 0) return error.DconfEnEchec;
    return resultat.stdout;
}

/// Lit la sortie de `dconf dump /`.
fn analyser(arena: Allocator, sortie: []const u8) ![]Cle {
    var cles: std.ArrayList(Cle) = .empty;
    var groupe: ?[]const u8 = null;
    var lignes = std.mem.splitScalar(u8, sortie, '\n');
    while (lignes.next()) |ligne| {
        if (ligne.len == 0) continue;
        if (ligne[0] == '[' and ligne[ligne.len - 1] == ']') {
            groupe = std.mem.trim(u8, ligne[1 .. ligne.len - 1], "/");
            continue;
        }
        const nom, const valeur = std.mem.cutScalar(u8, ligne, '=') orelse return error.DconfIncompris;
        const g = groupe orelse return error.DconfIncompris;
        try cles.append(arena, .{
            .chemin = try std.fmt.allocPrint(arena, prefixe ++ "/{s}{s}{s}", .{ g, if (g.len == 0) "" else "/", nom }),
            .valeur = valeur,
        });
    }
    return cles.items;
}

/// Construit une base dconf à partir de ses clés. `travail` est un dossier vide
/// réservé à cet usage ; les deux chemins sont complets.
pub fn construire(arena: Allocator, io: Io, env: *const std.process.Environ.Map, cles: []const Cle, travail: []const u8, cible: []const u8) !void {
    const triees = try arena.dupe(Cle, cles);
    // Triées par groupe : une clé et un sous-dossier peuvent être mélangés dans l'ordre des chemins.
    std.mem.sort(Cle, triees, {}, struct {
        fn avant(_: void, a: Cle, b: Cle) bool {
            return switch (std.mem.order(u8, groupeDe(a.chemin), groupeDe(b.chemin))) {
                .lt => true,
                .gt => false,
                .eq => std.mem.lessThan(u8, a.chemin, b.chemin),
            };
        }
    }.avant);

    var texte: Io.Writer.Allocating = .init(arena);
    var groupe: ?[]const u8 = null;
    for (triees) |cle| {
        const g = groupeDe(cle.chemin);
        if (groupe == null or !std.mem.eql(u8, groupe.?, g)) {
            try texte.writer.print("[{s}]\n", .{if (g.len == 0) "/" else g});
            groupe = g;
        }
        try texte.writer.print("{s}={s}\n", .{ std.fs.path.basename(cle.chemin), cle.valeur });
    }
    var dossier = try Io.Dir.cwd().openDir(io, travail, .{});
    defer dossier.close(io);
    try dossier.writeFile(io, .{ .sub_path = "cles", .data = texte.written(), .flags = .{ .permissions = .fromMode(0o600), .exclusive = true } });
    _ = try dconf(arena, io, env, &.{}, &.{ "dconf", "compile", cible, travail });
}

/// Modifie une clé, ou lui rend sa valeur par défaut si `valeur` est `null`.
/// Passe par le service dconf, pour que les applications ouvertes en tiennent compte.
pub fn ecrire(arena: Allocator, io: Io, l: Lecteur, chemin: []const u8, valeur: ?[]const u8) !void {
    const cle = chemin[prefixe.len..];
    var argv: std.ArrayList([]const u8) = .empty;
    // Le service de la session n'écrit que dans le vrai ~/.config. Pour un autre dossier,
    // il en faut un à part, sinon les vrais réglages seraient modifiés à sa place.
    if (!try estDossierHabituel(arena, io, l.config)) try argv.appendSlice(arena, &.{ "dbus-run-session", "--" });
    if (valeur) |v| {
        try argv.appendSlice(arena, &.{ "dconf", "write", cle, v });
    } else try argv.appendSlice(arena, &.{ "dconf", "reset", cle });
    _ = try dconf(arena, io, l.env, &.{.{ "XDG_CONFIG_HOME", l.config }}, argv.items);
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

/// D'après le compte de l'utilisateur, et non d'après HOME, qui peut avoir été remplacé.
fn estDossierHabituel(arena: Allocator, io: Io, config: []const u8) !bool {
    const compte = getpwuid(std.os.linux.getuid()) orelse return false;
    const attendu = try std.fs.path.join(arena, &.{ std.mem.span(compte.maison orelse return false), ".config" });
    const reel = Io.Dir.cwd().realPathFileAlloc(io, attendu, arena) catch return false;
    return std.mem.eql(u8, reel, config);
}

fn groupeDe(chemin: []const u8) []const u8 {
    return std.mem.trim(u8, std.fs.path.dirname(chemin[prefixe.len..]) orelse "", "/");
}

/// Clés que les applications modifient toutes seules, sans que l'utilisateur règle quoi que ce soit.
const bruit = [_][]const u8{
    "*/window-state/*",      "*/state/*",      "*window-size",          "*window-position",
    "*window-width",         "*window-height", "*window-pane-position", "*window-maximized",
    "*geometry*",            "*/last-*",       "*-last-*",              "*sidebar-width",
    "*/recent-files",        "*/recent-*list", "*/history",             "*-history",
    "*session-locked-state", "*/first-run",    "*/show-welcome-page",
};

/// Applique le filtre et les règles de l'utilisateur à chaque clé.
pub fn elements(arena: Allocator, cles: []const Cle, regles: filtre.Regles) ![]Element {
    const liste = try arena.alloc(Element, cles.len);
    for (cles, liste) |cle, *e| e.* = .{
        .chemin = cle.chemin,
        .genre = .cle,
        .taille = cle.valeur.len,
        .valeur = cle.valeur,
        .raison = try juger(arena, cle, regles),
    };
    return liste;
}

fn juger(arena: Allocator, cle: Cle, regles: filtre.Regles) !?filtre.Raison {
    const nom = std.fs.path.basename(cle.chemin);
    if (!regles.autoriseSensible(cle.chemin)) {
        if (filtre.raisonFichier(nom) == .sensible_nom) return .sensible_nom;
        if (filtre.contientSecret(try std.fmt.allocPrint(arena, "{s}={s}", .{ nom, cle.valeur }))) return .sensible_contenu;
    }
    if (regles.trouver(cle.chemin)) |regle| return switch (regle.action) {
        .suivre => null,
        .ecarter => .regle,
    };
    for (bruit) |motif| if (filtre.correspond(motif, cle.chemin)) return .bruit;
    return null;
}

/// `dconf:/org/cinnamon/theme/name` appartient à `cinnamon`, `dconf:/org/gnome/gedit/x` à `gedit`.
pub fn appDe(chemin: []const u8) []const u8 {
    // Quelques applications de Mint portent ici un autre nom que leur programme.
    for ([_][2][]const u8{
        .{ "org/x/editor/", "xed" },     .{ "org/x/player/", "xplayer" },    .{ "org/x/viewer/", "xviewer" },
        .{ "org/x/reader/", "xreader" }, .{ "org/gnome/desktop/", "gnome" },
    }) |cas| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, chemin[prefixe.len..], "/"), cas[0])) return cas[1];
    }
    var it = std.mem.tokenizeScalar(u8, chemin[prefixe.len..], '/');
    const domaine = it.next() orelse return "";
    if (domaine.len > 3) return domaine;
    const editeur = it.next() orelse return domaine;
    for ([_][]const u8{ "gnome", "x", "mate", "linuxmint", "gtk", "freedesktop", "github" }) |famille| {
        if (std.mem.eql(u8, editeur, famille)) {
            const app = it.next() orelse return editeur;
            // Une clé posée directement sous la famille : son dernier morceau est un nom de réglage.
            return if (it.peek() == null) editeur else app;
        }
    }
    return editeur;
}

const testing = std.testing;

test "analyser" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cles = try analyser(arena.allocator(), "[/]\nracine=1\n\n[org/essai]\na='x=y'\nb=[1, 2]\n");
    try testing.expectEqual(3, cles.len);
    try testing.expectEqualStrings("dconf:/racine", cles[0].chemin);
    try testing.expectEqualStrings("dconf:/org/essai/a", cles[1].chemin);
    try testing.expectEqualStrings("'x=y'", cles[1].valeur);
    try testing.expectEqualStrings("[1, 2]", cles[2].valeur);
    try testing.expectError(error.DconfIncompris, analyser(arena.allocator(), "avertissement"));
}

test "appDe" {
    for ([_][2][]const u8{
        .{ "dconf:/org/cinnamon/theme/name", "cinnamon" },
        .{ "dconf:/org/x/editor/preferences/ui/statusbar-visible", "xed" },
        .{ "dconf:/org/x/sticky/first-run", "sticky" },
        .{ "dconf:/org/gnome/desktop/interface/gtk-theme", "gnome" },
        .{ "dconf:/com/linuxmint/updates/window-width", "updates" },
        .{ "dconf:/org/nemo/desktop/font", "nemo" },
        .{ "dconf:/desktop/ibus/general/version", "desktop" },
        .{ "dconf:/racine", "racine" },
    }) |cas| try testing.expectEqualStrings(cas[1], appDe(cas[0]));
}

test "tri des clés" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const arena = arena_.allocator();
    var ligne: usize = 0;
    const regles: filtre.Regles = try .lire(arena, "suivre dconf:/org/nemo/window-state/geometry\necarter dconf:/org/mate", &ligne);
    const attendus = [_]struct { Cle, ?filtre.Raison }{
        .{ .{ .chemin = "dconf:/org/cinnamon/theme/name", .valeur = "'Mint-Y'" }, null },
        .{ .{ .chemin = "dconf:/org/cinnamon/desktop/keybindings/looking-glass-keybinding", .valeur = "['<Super>l']" }, null },
        .{ .{ .chemin = "dconf:/org/gnome/desktop/privacy/remember-recent-files", .valeur = "true" }, null },
        .{ .{ .chemin = "dconf:/org/mate/panel/position", .valeur = "1" }, .regle },
        .{ .{ .chemin = "dconf:/org/x/editor/state/window/size", .valeur = "(1, 2)" }, .bruit },
        .{ .{ .chemin = "dconf:/org/nemo/window-state/geometry", .valeur = "'1x2'" }, null },
        .{ .{ .chemin = "dconf:/org/app/proxy/password", .valeur = "''" }, .sensible_nom },
        .{ .{ .chemin = "dconf:/org/app/compte", .valeur = "'token=abcdefgh'" }, .sensible_contenu },
    };
    for (attendus) |cas| {
        errdefer std.debug.print("pour {s}\n", .{cas[0].chemin});
        try testing.expectEqual(cas[1], (try elements(arena, &.{cas[0]}, regles))[0].raison);
    }
}

test "aller-retour avec la vraie commande dconf, base absente et base abîmée" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const arena = arena_.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try testing.environ.createMap(arena);
    const racine = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const lecteur: Lecteur = .{ .config = racine, .env = &env };

    try testing.expectEqual(0, (try lecteur.lire(arena, io)).len);

    try tmp.dir.createDir(io, "dconf", .default_dir);
    try tmp.dir.createDir(io, "travail", .default_dir);
    const cles = [_]Cle{
        .{ .chemin = "dconf:/org/a/z", .valeur = "['x', 'y']" },
        .{ .chemin = "dconf:/org/a/b/c", .valeur = "'l1\\nl2 = [é]'" },
        .{ .chemin = "dconf:/org/a/c", .valeur = "uint32 5" },
        .{ .chemin = "dconf:/racine", .valeur = "@as []" },
        .{ .chemin = "dconf:/org/a/chemin avec espace:x/k", .valeur = "true" },
    };
    const base = try std.fs.path.join(arena, &.{ racine, chemin_base });
    try construire(arena, io, &env, &cles, try std.fs.path.join(arena, &.{ racine, "travail" }), base);
    const relues = try lecteur.lire(arena, io);
    try testing.expectEqual(cles.len, relues.len);
    for (cles) |attendue| {
        const trouvee = for (relues) |r| {
            if (std.mem.eql(u8, r.chemin, attendue.chemin)) break r;
        } else return error.CleAbsente;
        try testing.expectEqualStrings(attendue.valeur, trouvee.valeur);
    }

    const octets = try tmp.dir.readFileAlloc(io, chemin_base, arena, .unlimited);
    // Coupée, puis avec un intérieur effacé : dconf n'y voit qu'une liste vide.
    try tmp.dir.writeFile(io, .{ .sub_path = chemin_base, .data = octets[0..40] });
    try testing.expectError(error.BaseDconfAbimee, lecteur.lire(arena, io));
    const efface = try arena.dupe(u8, octets);
    @memset(efface[24..], 0);
    try tmp.dir.writeFile(io, .{ .sub_path = chemin_base, .data = efface });
    try testing.expectError(error.BaseDconfAbimee, lecteur.lire(arena, io));
}
