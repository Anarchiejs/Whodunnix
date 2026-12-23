//! Parcourt un dossier de réglages, en lecture seule, et applique le filtre.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const filtre = @import("filtre.zig");
const dconf = @import("dconf.zig");
const Raison = filtre.Raison;

pub const Element = struct {
    /// Relatif au dossier parcouru.
    chemin: []const u8,
    genre: enum { fichier, lien, dossier, special, cle },
    taille: u64 = 0,
    mtime_ns: i96 = 0,
    ctime_ns: i96 = 0,
    droits: u32 = 0,
    /// `null` : l'élément est suivi.
    raison: ?Raison = null,
    /// Suivi parce qu'une règle de l'utilisateur le demande.
    force: bool = false,
    /// Une règle donne son chemin exact : un contenu sensible est accepté.
    sensible_autorise: bool = false,
    /// Seulement pour une clé dconf.
    valeur: []const u8 = "",

    pub fn app(element: Element) []const u8 {
        return if (element.genre == .dossier and std.mem.findScalar(u8, element.chemin, '/') == null)
            element.chemin
        else
            appDe(element.chemin);
    }

    fn premierNiveau(element: Element) bool {
        return std.mem.countScalar(u8, element.chemin, '/') <= 1;
    }
};

/// Premier dossier du chemin d'un fichier. Vide pour un fichier posé à la racine.
pub fn appDe(chemin: []const u8) []const u8 {
    if (std.mem.startsWith(u8, chemin, dconf.prefixe)) return dconf.appDe(chemin);
    return chemin[0 .. std.mem.findScalar(u8, chemin, '/') orelse 0];
}

pub const Apps = std.StringHashMapUnmanaged(void);

pub const Recensement = struct {
    elements: []Element,
    /// Dossiers parcourus dont le contenu peut être suivi. `""` est la racine.
    dossiers: []const []const u8,
    /// Applications limitées à leur premier niveau.
    volumineuses: Apps,
};

/// Le résultat et tout ce qu'il contient appartiennent à `arena`.
/// Les dossiers de cache et illisibles y figurent sans leur contenu.
/// Les contenus ne sont pas encore contrôlés : voir `lire`.
pub fn recenser(arena: std.mem.Allocator, io: Io, racine: Dir, regles: filtre.Regles) !Recensement {
    var p: Parcours = .{ .arena = arena, .io = io, .regles = regles };
    try p.dossiers.append(arena, "");
    try p.dossier(racine, "", null);
    var volumineuses: Apps = .empty;
    var suivis = try p.compterParApp();
    var it = suivis.iterator();
    while (it.next()) |e| if (e.value_ptr.* > filtre.fichiers_max_par_app) try volumineuses.put(arena, e.key_ptr.*, {});
    return p.terminer(volumineuses);
}

/// Ne regarde que ces chemins, fichiers ou dossiers entiers. Un chemin disparu ne donne rien.
/// Aucun chemin ne doit en contenir un autre. `volumineuses` vient du dernier recensement complet.
pub fn recenserSous(arena: std.mem.Allocator, io: Io, racine: Dir, regles: filtre.Regles, chemins: []const []const u8, volumineuses: Apps) !Recensement {
    var p: Parcours = .{ .arena = arena, .io = io, .regles = regles };
    for (chemins) |chemin| try p.partirDe(racine, chemin);
    // Une application qui grossit d'un coup : seul un recensement complet peut la juger.
    var suivis = try p.compterParApp();
    var it = suivis.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* > filtre.fichiers_max_par_app and !volumineuses.contains(e.key_ptr.*)) return error.TropLarge;
    }
    return p.terminer(volumineuses);
}

/// Ce dossier peut-il contenir un fichier suivi ?
pub fn meriteVeille(regles: filtre.Regles, volumineuses: Apps, dossier: []const u8) bool {
    if (dossier.len == 0 or regles.viseDans(dossier)) return true;
    var it = std.mem.splitScalar(u8, dossier, '/');
    while (it.next()) |nom| if (filtre.raisonDossier(nom) != null) return false;
    if (regles.trouver(dossier)) |regle| if (regle.action == .ecarter) return false;
    const fin_app = std.mem.findScalar(u8, dossier, '/') orelse return true;
    return !volumineuses.contains(dossier[0..fin_app]);
}

pub const chemin_regles = "whodunnix/regles.conf";

/// Les règles de l'utilisateur, ou aucune si le fichier n'existe pas.
pub fn chargerRegles(arena: std.mem.Allocator, io: Io, racine: Dir, ligne_fautive: *usize) !filtre.Regles {
    const texte = racine.readFileAlloc(io, chemin_regles, arena, .limited(filtre.taille_max)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    return .lire(arena, texte, ligne_fautive);
}

/// Comme `recenser`, en écartant aussi les fichiers dont le contenu semble secret.
pub fn parcourir(arena: std.mem.Allocator, io: Io, racine: Dir, regles: filtre.Regles) ![]Element {
    const elements = (try recenser(arena, io, racine, regles)).elements;
    const tampon = try arena.alloc(u8, taille_tampon);
    var gardes: usize = 0;
    for (elements) |e| {
        var element = e;
        if (e.raison == null and e.genre == .fichier) switch (try lire(io, racine, e, tampon)) {
            .ok => {},
            .refus => |raison| element.raison = raison,
            .disparu => continue,
        };
        elements[gardes] = element;
        gardes += 1;
    }
    return elements[0..gardes];
}

pub const taille_tampon = filtre.taille_max + 1;

pub const Lecture = union(enum) {
    ok: struct { contenu: []const u8, stat: Io.File.Stat },
    refus: Raison,
    disparu,
};

/// Lit un fichier retenu et contrôle son contenu. Le contrôle porte sur les octets
/// renvoyés : c'est cette lecture, et aucune autre, qui peut être copiée.
pub fn lire(io: Io, racine: Dir, element: Element, tampon: []u8) Io.Cancelable!Lecture {
    for (0..3) |essai| {
        if (essai > 0) try io.sleep(.fromMilliseconds(50), .awake);
        const lecture = lireUneFois(io, racine, element.chemin, tampon) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.FileNotFound, error.NotDir => return .disparu,
            else => return .{ .refus = .illisible },
        } orelse continue;
        if (lecture.contenu.len > filtre.taille_max) return .{ .refus = .trop_gros };
        if (!element.sensible_autorise and filtre.contientSecret(lecture.contenu)) return .{ .refus = .sensible_contenu };
        return .{ .ok = .{ .contenu = lecture.contenu, .stat = lecture.stat } };
    }
    return .{ .refus = .instable };
}

/// `null` si le fichier a changé pendant la lecture : on n'aurait qu'une moitié de version.
fn lireUneFois(io: Io, racine: Dir, chemin: []const u8, tampon: []u8) !?struct { contenu: []const u8, stat: Io.File.Stat } {
    const fichier = try racine.openFile(io, chemin, .{ .follow_symlinks = false });
    defer fichier.close(io);
    const debut = try fichier.stat(io);
    if (debut.kind != .file) return error.PasUnFichier;
    const taille = try fichier.readPositionalAll(io, tampon, 0);
    const fin = try fichier.stat(io);
    const stable = debut.size == fin.size and
        debut.mtime.nanoseconds == fin.mtime.nanoseconds and
        debut.ctime.nanoseconds == fin.ctime.nanoseconds and
        taille == @min(fin.size, tampon.len);
    return if (stable) .{ .contenu = tampon[0..taille], .stat = fin } else null;
}

fn avant(_: void, a: Element, b: Element) bool {
    return std.mem.lessThan(u8, a.chemin, b.chemin);
}

const Parcours = struct {
    arena: std.mem.Allocator,
    io: Io,
    regles: filtre.Regles,
    elements: std.ArrayList(Element) = .empty,
    dossiers: std.ArrayList([]const u8) = .empty,

    const Erreur = std.mem.Allocator.Error || Io.Cancelable;

    fn dossier(p: *Parcours, dir: Dir, prefixe: []const u8, heritee: ?Raison) Erreur!void {
        var it = dir.iterate();
        while (true) {
            const entree = it.next(p.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return p.ajouter(.{ .chemin = prefixe, .genre = .dossier, .raison = .illisible }),
            } orelse return;
            const chemin = if (prefixe.len == 0)
                try p.arena.dupe(u8, entree.name)
            else
                try std.fmt.allocPrint(p.arena, "{s}/{s}", .{ prefixe, entree.name });
            try p.examiner(dir, std.fs.path.basename(chemin), chemin, heritee);
        }
    }

    fn examiner(p: *Parcours, dir: Dir, nom: []const u8, chemin: []const u8, heritee: ?Raison) Erreur!void {
        const stat = dir.statFile(p.io, nom, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // Disparu entre la lecture du dossier et maintenant : rien à noter.
            error.FileNotFound => return,
            else => return p.ajouter(.{ .chemin = chemin, .genre = .special, .raison = .illisible }),
        };
        var element: Element = .{
            .chemin = chemin,
            .genre = switch (stat.kind) {
                .file => .fichier,
                .sym_link => .lien,
                .directory => .dossier,
                else => .special,
            },
            .taille = stat.size,
            .mtime_ns = stat.mtime.nanoseconds,
            .ctime_ns = stat.ctime.nanoseconds,
            .droits = @intCast(stat.permissions.toMode() & 0o7777),
            .sensible_autorise = p.regles.autoriseSensible(chemin),
        };

        if (element.genre == .dossier) {
            // Ce nom est réservé aux clés du bureau.
            if (std.mem.eql(u8, chemin, dconf.prefixe)) return p.ajouter(.{ .chemin = chemin, .genre = .special, .raison = .special });
            const raison = heritee orelse filtre.raisonDossier(nom);
            // Le contenu d'un cache n'est pas parcouru, sauf si une règle y vise un fichier.
            if (raison == .cache and !p.regles.viseDans(chemin)) {
                if (heritee == null) try p.ajouter(.{ .chemin = chemin, .genre = .dossier, .raison = .cache });
                return;
            }
            var enfant = dir.openDir(p.io, nom, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.FileNotFound => return,
                else => return p.ajouter(.{ .chemin = chemin, .genre = .dossier, .raison = .illisible }),
            };
            defer enfant.close(p.io);
            try p.dossiers.append(p.arena, chemin);
            return p.dossier(enfant, chemin, raison);
        }

        element.raison = p.juger(element, nom, heritee);
        element.force = element.raison == null and p.regles.trouver(chemin) != null;
        try p.ajouter(element);
    }

    fn juger(p: *Parcours, element: Element, nom: []const u8, heritee: ?Raison) ?Raison {
        if (element.genre == .special) return .special;
        if (std.mem.eql(u8, element.chemin, dconf.chemin_base) and element.genre == .fichier) {
            const regle = p.regles.trouver(element.chemin);
            return if (regle != null and regle.?.action == .ecarter) .regle else .dconf;
        }
        // Fichier provisoire que dconf renomme aussitôt.
        if (std.mem.startsWith(u8, element.chemin, dconf.chemin_base ++ ".")) return .donnees;

        const par_nom = if (heritee == .sensible_nom) heritee else filtre.raisonFichier(nom) orelse heritee;
        if (par_nom == .sensible_nom and !element.sensible_autorise) return .sensible_nom;
        // Limite absolue, même pour un fichier demandé : son contenu doit pouvoir être contrôlé.
        if (element.taille > filtre.taille_max) return .trop_gros;

        if (p.regles.trouver(element.chemin)) |regle| return switch (regle.action) {
            .suivre => null,
            .ecarter => .regle,
        };
        return par_nom;
    }

    fn compterParApp(p: *Parcours) Erreur!std.StringHashMapUnmanaged(usize) {
        var suivis: std.StringHashMapUnmanaged(usize) = .empty;
        for (p.elements.items) |e| {
            if (e.raison != null or e.force or e.app().len == 0) continue;
            const compte = try suivis.getOrPutValue(p.arena, e.app(), 0);
            compte.value_ptr.* += 1;
        }
        return suivis;
    }

    fn terminer(p: *Parcours, volumineuses: Apps) Recensement {
        for (p.elements.items) |*e| {
            if (e.raison != null or e.force or e.premierNiveau()) continue;
            if (volumineuses.contains(e.app())) e.raison = .app_volumineuse;
        }
        std.mem.sort(Element, p.elements.items, {}, avant);
        return .{ .elements = p.elements.items, .dossiers = p.dossiers.items, .volumineuses = volumineuses };
    }

    /// Reprend le parcours à cet endroit, avec ce que les dossiers au-dessus imposent.
    fn partirDe(p: *Parcours, racine: Dir, chemin: []const u8) Erreur!void {
        var heritee: ?Raison = null;
        for (chemin, 0..) |c, i| {
            if (c != '/') continue;
            const au_dessus = chemin[0..i];
            heritee = heritee orelse filtre.raisonDossier(std.fs.path.basename(au_dessus));
            if (heritee == .cache and !p.regles.viseDans(au_dessus)) return;
        }
        const propre = try p.arena.dupe(u8, chemin);
        const nom = std.fs.path.basename(propre);
        const parent = std.fs.path.dirname(propre) orelse return p.examiner(racine, nom, propre, heritee);
        var dir = racine.openDir(p.io, parent, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.FileNotFound, error.NotDir => return,
            else => return p.ajouter(.{ .chemin = propre, .genre = .special, .raison = .illisible }),
        };
        defer dir.close(p.io);
        try p.examiner(dir, nom, propre, heritee);
    }

    fn ajouter(p: *Parcours, element: Element) Erreur!void {
        try p.elements.append(p.arena, element);
    }
};

const testing = std.testing;

/// Un faux dossier de réglages, jamais le vrai.
const Essai = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,

    fn init() Essai {
        return .{ .arena = .init(testing.allocator), .tmp = testing.tmpDir(.{ .iterate = true }) };
    }

    fn deinit(essai: *Essai) void {
        essai.tmp.cleanup();
        essai.arena.deinit();
    }

    fn ecrire(essai: *Essai, chemin: []const u8, contenu: []const u8) !void {
        if (std.fs.path.dirname(chemin)) |parent| try essai.tmp.dir.createDirPath(testing.io, parent);
        try essai.tmp.dir.writeFile(testing.io, .{ .sub_path = chemin, .data = contenu });
    }

    fn parcourirAvec(essai: *Essai, texte_regles: []const u8) ![]Element {
        const arena = essai.arena.allocator();
        var ligne: usize = 0;
        return parcourir(arena, testing.io, essai.tmp.dir, try .lire(arena, texte_regles, &ligne));
    }
};

fn attendre(elements: []const Element, chemin: []const u8, raison: ?Raison) !void {
    for (elements) |e| {
        if (!std.mem.eql(u8, e.chemin, chemin)) continue;
        errdefer std.debug.print("pour {s}\n", .{chemin});
        return testing.expectEqual(raison, e.raison);
    }
    std.debug.print("absent : {s}\n", .{chemin});
    return error.ElementAbsent;
}

test "aucun secret retenu, réglages ordinaires suivis" {
    var essai: Essai = .init();
    defer essai.deinit();
    try essai.ecrire("racine.conf", "a=1");
    try essai.ecrire("app/reglages.conf", "taille=12");
    try essai.ecrire("app/jeton.json", "{\"access_token\": \"abcdefgh\"}");
    try essai.ecrire("app/Cookies", "x");
    try essai.ecrire("app/credentials/profond/fichier.txt", "x");
    try essai.ecrire("app/Code Cache/js/index", "x");
    try essai.ecrire("app/base.sqlite", "x");
    try essai.ecrire("app/gros.bin", &@as([filtre.taille_max + 1]u8, @splat('x')));
    try essai.ecrire("app/limite.bin", &@as([filtre.taille_max]u8, @splat('x')));

    const e = try essai.parcourirAvec("");
    try attendre(e, "racine.conf", null);
    try attendre(e, "app/reglages.conf", null);
    try attendre(e, "app/jeton.json", .sensible_contenu);
    try attendre(e, "app/Cookies", .sensible_nom);
    try attendre(e, "app/credentials/profond/fichier.txt", .sensible_nom);
    try attendre(e, "app/Code Cache", .cache);
    try attendre(e, "app/base.sqlite", .donnees);
    try attendre(e, "app/gros.bin", .trop_gros);
    try attendre(e, "app/limite.bin", null);
    try testing.expectEqual(9, e.len);
}

test "un lien est gardé sans être suivi, un tube est écarté sans bloquer" {
    var essai: Essai = .init();
    defer essai.deinit();
    try essai.ecrire("dehors/secret.txt", "x");
    try essai.tmp.dir.symLink(testing.io, "..", "dehors/boucle", .{});
    try essai.tmp.dir.symLink(testing.io, "nulle-part", "casse", .{});
    const linux = std.os.linux;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mknodat(essai.tmp.dir.handle, "tube", linux.S.IFIFO | 0o600, 0)));

    const e = try essai.parcourirAvec("");
    try attendre(e, "dehors/boucle", null);
    try attendre(e, "casse", null);
    try attendre(e, "tube", .special);
    try testing.expectEqual(4, e.len);
}

test "application volumineuse : seul le premier niveau reste suivi" {
    var essai: Essai = .init();
    defer essai.deinit();
    try essai.ecrire("grosse/settings.json", "{}");
    var tampon: [64]u8 = undefined;
    for (0..filtre.fichiers_max_par_app) |i| {
        try essai.ecrire(try std.fmt.bufPrint(&tampon, "grosse/profil/{d}.json", .{i}), "{}");
    }
    try essai.ecrire("petite/profil/a.json", "{}");

    const e = try essai.parcourirAvec("suivre grosse/profil/7.json");
    try attendre(e, "petite/profil/a.json", null);
    // 500 fichiers comptés (le fichier demandé ne compte pas) : la limite n'est pas dépassée.
    try attendre(e, "grosse/profil/1.json", null);

    try essai.ecrire("grosse/profil/de-trop.json", "{}");
    const f = try essai.parcourirAvec("suivre grosse/profil/7.json");
    try attendre(f, "grosse/settings.json", null);
    try attendre(f, "grosse/profil/1.json", .app_volumineuse);
    try attendre(f, "grosse/profil/7.json", null);
}

test "les règles rattrapent un cache, mais jamais un secret par motif large" {
    var essai: Essai = .init();
    defer essai.deinit();
    try essai.ecrire("app/cache/utile.conf", "a=1");
    try essai.ecrire("app/cache/autre.conf", "a=1");
    try essai.ecrire("app/token.json", "x");
    try essai.ecrire("app/design-tokens.json", "x");
    try essai.ecrire("app/interne.conf", "password=abcdef");
    try essai.ecrire("bruit/a.conf", "a=1");

    const e = try essai.parcourirAvec(
        \\suivre app/*
        \\ecarter app/cache/autre.conf
        \\suivre app/design-tokens.json
        \\ecarter bruit
    );
    try attendre(e, "app/cache/utile.conf", null);
    try attendre(e, "app/cache/autre.conf", .regle);
    try attendre(e, "app/token.json", .sensible_nom);
    try attendre(e, "app/design-tokens.json", null);
    try attendre(e, "app/interne.conf", .sensible_contenu);
    try attendre(e, "bruit/a.conf", .regle);
}
