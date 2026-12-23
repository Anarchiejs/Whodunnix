//! Décide quoi suivre et quoi écarter, d'après les noms et les contenus.
//! Aucun accès au disque ici : tout est testable avec de simples textes.

const std = @import("std");
const ascii = std.ascii;

pub const taille_max = 1 << 20;
/// Au-delà, seuls les fichiers de premier niveau de l'application sont suivis.
pub const fichiers_max_par_app = 500;

pub const Raison = enum {
    cache,
    donnees,
    special,
    trop_gros,
    sensible_nom,
    sensible_contenu,
    app_volumineuse,
    regle,
    illisible,
    instable,
    dconf,
    bruit,
    bavard,

    pub fn sensible(raison: Raison) bool {
        return raison == .sensible_nom or raison == .sensible_contenu;
    }

    pub fn texte(raison: Raison) []const u8 {
        return switch (raison) {
            .cache => "cache",
            .donnees => "données internes, pas un réglage",
            .special => "socket, tube ou périphérique",
            .trop_gros => "plus de 1 Mo",
            .sensible_nom => "nom de fichier sensible",
            .sensible_contenu => "contient sans doute un secret",
            .app_volumineuse => "application trop volumineuse",
            .regle => "écarté par tes règles",
            .illisible => "lecture impossible",
            .dconf => "suivi clé par clé",
            .bruit => "change sans arrêt tout seul",
            .bavard => "change trop souvent, mis de côté",
            .instable => "modifié sans arrêt pendant la lecture",
        };
    }
};

const dossiers_cache = [_][]const u8{
    "*cache",              "*caches",         "cacheddata",       "cachedextensionvsixs",
    "crashpad",            "crashes",         "crash reports",    "logs",
    "log",                 "tmp",             "temp",             "node_modules",
    "blob_storage",        "indexeddb",       "local storage",    "session storage",
    "service worker",      "webstorage",      "file system",      "shared dictionary",
    "shared_proto_db",     "extension state", "videodecodestats", "websitestorage",
    "component_crx_cache", "sentry",          "datareporting",    "saved-telemetry-pings",
    "security_state",      "storage",         "gmp-*",            "weave",
};

const dossiers_sensibles = [_][]const u8{
    "*credential*", "secure-keys", "keyrings",  ".ssh",
    ".gnupg",       "gnupg",       "hoptodesk", "sessionstore-backups",
    "*secret*",
};

const fichiers_sensibles = [_][]const u8{
    "cookie*",       "login data*", "web data*",    "trust tokens*",
    "key?.db",       "cert?.db",    "logins*.json", "signons*",
    "sessionstore*", "*token*",     "*secret*",     "*credential*",
    "*password*",    "*passwd*",    "*apikey*",     "*api_key*",
    "*api-key*",     "*oauth*",     "auth.*",       "*-auth.*",
    "*_auth.*",      "*.pem",       "*.key",        "*.p12",
    "*.pfx",         "*.kdbx",      "*.gpg",        "*.enc",
    "id_rsa*",       "id_ed25519*", "id_ecdsa*",    ".env*",
    ".netrc",        ".npmrc",      ".pgpass",      "copyq_tab_*",
};

const fichiers_donnees = [_][]const u8{
    "*.sqlite",              "*.sqlite-*",               "*.sqlite3",         "*.db",
    "*.db-*",                "*.ldb",                    "*.log",             "*.log.old",
    "*.lock",                "*.pid",                    ".lock",             "lock",
    ".parentlock",           "singleton*",               "dips",              "dips-*",
    "sharedstorage",         "network persistent state", "transportsecurity", "*.so",
    "*.so.*",                "*.xpi",                    "*.webm",            "*.mp3",
    "*.mp4",                 "*.img",                    "sharedstorage-*",   "*.network persistent state.*",
    "*.transportsecurity.*", "*.png",                    "*.jpg",
};

/// `*` remplace n'importe quelle suite de caractères, `/` compris, et `?` un seul.
/// La casse des lettres sans accent est ignorée.
pub fn correspond(motif: []const u8, texte: []const u8) bool {
    var m: usize = 0;
    var t: usize = 0;
    var retour: ?struct { m: usize, t: usize } = null;
    while (t < texte.len) {
        if (m < motif.len and motif[m] == '*') {
            m += 1;
            retour = .{ .m = m, .t = t };
        } else if (m < motif.len and (motif[m] == '?' or ascii.toLower(motif[m]) == ascii.toLower(texte[t]))) {
            m += 1;
            t += 1;
        } else if (retour) |*r| {
            r.t += 1;
            m = r.m;
            t = r.t;
        } else return false;
    }
    while (m < motif.len and motif[m] == '*') m += 1;
    return m == motif.len;
}

fn parmi(motifs: []const []const u8, nom: []const u8) bool {
    for (motifs) |motif| if (correspond(motif, nom)) return true;
    return false;
}

pub fn raisonDossier(nom: []const u8) ?Raison {
    // Un dossier à la fois sensible et de cache doit rester signalé comme sensible.
    if (parmi(&dossiers_sensibles, nom)) return .sensible_nom;
    if (parmi(&dossiers_cache, nom)) return .cache;
    return null;
}

pub fn raisonFichier(nom: []const u8) ?Raison {
    if (parmi(&fichiers_sensibles, nom)) return .sensible_nom;
    if (parmi(&fichiers_donnees, nom)) return .donnees;
    return null;
}

const mots_secrets = [_][]const u8{
    "password",    "passwd",        "passphrase", "secret",     "api_key",
    "apikey",      "api-key",       "token",      "credential", "credentials",
    "private_key", "privatekey",    "access_key", "accesskey",  "oauth",
    "autologin",   "authorization", "cookie",
};

const debuts_de_jetons = [_][]const u8{
    "ghp_",  "gho_",  "github_pat_", "glpat-", "sk-ant-", "sk-proj-",
    "xoxb-", "xoxp-", "AKIA",        "AIzaSy", "hf_",     "eyJhbGci",
};

/// Cherche un secret probable. Volontairement prudent : mieux vaut écarter
/// un réglage de trop que copier un mot de passe.
pub fn contientSecret(contenu: []const u8) bool {
    if (std.mem.find(u8, contenu, "PRIVATE KEY-----") != null) return true;

    for (debuts_de_jetons) |debut| {
        var i: usize = 0;
        while (std.mem.findPos(u8, contenu, i, debut)) |pos| : (i = pos + 1) {
            if (pos > 0 and ascii.isAlphanumeric(contenu[pos - 1])) continue;
            var fin = pos + debut.len;
            while (fin < contenu.len and estCaractereDeJeton(contenu[fin])) fin += 1;
            if (fin - pos >= 20) return true;
        }
    }

    for (mots_secrets) |mot| {
        var i: usize = 0;
        while (ascii.findIgnoreCasePos(contenu, i, mot)) |pos| : (i = pos + 1) {
            if (valeurSecrete(contenu[pos + mot.len ..])) return true;
        }
    }
    return false;
}

fn estCaractereDeJeton(c: u8) bool {
    return ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

/// `suite` commence juste après un mot comme « password ». Vrai si une valeur suit.
fn valeurSecrete(suite: []const u8) bool {
    const debut = suite[0..@min(suite.len, 512)];
    var fin_cle: usize = 0;
    while (fin_cle < debut.len and (estCaractereDeJeton(debut[fin_cle]) or debut[fin_cle] == ':')) {
        // `oauth:tokenCache` est une seule clé, mais `token:valeur` sépare clé et valeur.
        if (debut[fin_cle] == ':' and fin_cle == 0) break;
        fin_cle += 1;
    }
    // Une clé entre guillemets finit par un guillemet, sinon par son dernier séparateur.
    if (fin_cle < debut.len and debut[fin_cle] != '"' and debut[fin_cle] != '\'') {
        if (std.mem.findScalar(u8, debut[0..fin_cle], ':')) |deux_points| fin_cle = deux_points;
    }

    const avant = std.mem.trimStart(u8, debut[fin_cle..], " \t\"'");
    if (avant.len == 0 or (avant[0] != '=' and avant[0] != ':')) return false;
    const reste = std.mem.trimStart(u8, avant[1..], " \t\"'");
    const valeur = reste[0 .. std.mem.findAny(u8, reste, " \t\r\n\"',;}]") orelse reste.len];

    // `password=abcd` suffit. Pour `tokenCache` ou `passwordTimeout`, seule une
    // longue valeur est suspecte.
    const cle_exacte = fin_cle == 0 or ascii.eqlIgnoreCase(debut[0..fin_cle], "_hash");
    if (valeur.len < @as(usize, if (cle_exacte) 4 else 20)) return false;
    if (std.mem.findScalar(u8, "{[$", valeur[0]) != null) return false;
    if (!cle_exacte and std.mem.find(u8, valeur, "://") != null) return false;
    for ([_][]const u8{ "true", "false", "null", "none" }) |vide| {
        if (ascii.eqlIgnoreCase(valeur, vide)) return false;
    }
    return true;
}

pub const Regle = struct {
    action: enum { suivre, ecarter },
    motif: []const u8,

    fn couvre(regle: Regle, chemin: []const u8) bool {
        if (correspond(regle.motif, chemin)) return true;
        // Une règle sur un dossier vaut pour tout ce qu'il contient.
        for (chemin, 0..) |c, i| {
            if (c == '/' and correspond(regle.motif, chemin[0..i])) return true;
        }
        return false;
    }
};

pub const Regles = struct {
    liste: []const Regle = &.{},

    pub const ErreurLecture = error{ RegleInvalide, OutOfMemory };

    /// Une règle par ligne : `suivre MOTIF` ou `ecarter MOTIF`. `#` ouvre un commentaire.
    /// En cas d'erreur, `ligne_fautive` reçoit le numéro de la ligne.
    pub fn lire(gpa: std.mem.Allocator, texte: []const u8, ligne_fautive: *usize) ErreurLecture!Regles {
        var liste: std.ArrayList(Regle) = .empty;
        errdefer liste.deinit(gpa);
        var lignes = std.mem.splitScalar(u8, texte, '\n');
        var numero: usize = 0;
        while (lignes.next()) |brute| {
            numero += 1;
            ligne_fautive.* = numero;
            const ligne = std.mem.trim(u8, brute, " \t\r");
            if (ligne.len == 0 or ligne[0] == '#') continue;
            const espace = std.mem.findAny(u8, ligne, " \t") orelse return error.RegleInvalide;
            const action = std.meta.stringToEnum(@FieldType(Regle, "action"), ligne[0..espace]) orelse
                return error.RegleInvalide;
            const motif = std.mem.trimEnd(u8, std.mem.trim(u8, ligne[espace..], " \t"), "/");
            if (motif.len == 0 or motif[0] == '/' or motif[0] == '~') return error.RegleInvalide;
            try liste.append(gpa, .{ .action = action, .motif = motif });
        }
        return .{ .liste = try liste.toOwnedSlice(gpa) };
    }

    /// La dernière règle qui correspond l'emporte.
    pub fn trouver(regles: Regles, chemin: []const u8) ?Regle {
        var i = regles.liste.len;
        while (i > 0) {
            i -= 1;
            if (regles.liste[i].couvre(chemin)) return regles.liste[i];
        }
        return null;
    }

    /// Faut-il entrer dans ce dossier de cache parce qu'une règle y suit un fichier ?
    pub fn viseDans(regles: Regles, dossier: []const u8) bool {
        for (regles.liste) |regle| {
            if (regle.action != .suivre) continue;
            const debut = regle.motif[0 .. std.mem.findAny(u8, regle.motif, "*?") orelse regle.motif.len];
            if (ascii.startsWithIgnoreCase(debut, dossier) or ascii.startsWithIgnoreCase(dossier, debut)) return true;
        }
        return false;
    }

    /// Un fichier sensible n'est suivi que si une règle donne son chemin exact :
    /// un motif large ne doit jamais ramener un secret par accident.
    pub fn autoriseSensible(regles: Regles, chemin: []const u8) bool {
        const regle = regles.trouver(chemin) orelse return false;
        return regle.action == .suivre and ascii.eqlIgnoreCase(regle.motif, chemin);
    }
};

const testing = std.testing;

test "correspond" {
    try testing.expect(correspond("*cache", "Code Cache"));
    try testing.expect(correspond("*token*", "auth-token.bin"));
    try testing.expect(correspond("key?.db", "key4.db"));
    try testing.expect(correspond("a*b*c", "a-b-b-c"));
    try testing.expect(correspond("*", ""));
    try testing.expect(!correspond("*cache", "cached"));
    try testing.expect(!correspond("key?.db", "key.db"));
    try testing.expect(!correspond("", "a"));
}

test "noms sensibles, y compris ceux relevés sur une vraie machine" {
    for ([_][]const u8{
        "Cookies",    "Cookies-journal", "cookies.sqlite",         "Login Data",
        "key4.db",    "logins.json",     "auth-token.bin",         "comfy-cloud-auth.bin",
        "token.json", "api_key",         ".env.local",             "serveur.pem",
        "cookie",     "auth.json",       "copyq_tab_JnByZXNz.dat", "master-key-backup.enc",
    }) |nom| {
        errdefer std.debug.print("non reconnu : {s}\n", .{nom});
        try testing.expectEqual(.sensible_nom, raisonFichier(nom));
    }
    for ([_][]const u8{ "credentials", "secure-keys", "hoptodesk", "sessionstore-backups" }) |nom| {
        try testing.expectEqual(.sensible_nom, raisonDossier(nom));
    }
}

test "réglages ordinaires conservés" {
    for ([_][]const u8{
        "settings.json", "conky.conf", "gtk.css",      "prefs",        "Preferences",
        "keyboard.json", "user",       "OpenRGB.json", "monitors.xml", "authors.conf",
    }) |nom| {
        errdefer std.debug.print("écarté à tort : {s}\n", .{nom});
        try testing.expectEqual(null, raisonFichier(nom));
    }
    for ([_][]const u8{ "cinnamon", "spices", "autostart", "User" }) |nom| {
        try testing.expectEqual(null, raisonDossier(nom));
    }
}

test "contientSecret" {
    for ([_][]const u8{
        "password=hunter2",
        "\"password\": \"hunter2\"",
        "proxy_password : 'abcd'",
        "{\"refreshToken\":\"abc123def\"}",
        "API_KEY = 0123456789",
        "-----BEGIN OPENSSH PRIVATE KEY-----",
        "url = https://ghp_0123456789abcdefghijABCDEFGHIJ012345@exemple.org",
        "password=\"\"\npassword=vrai-secret",
        "{\"oauth:tokenCache\":\"ZmF1c3NlLXZhbGV1ci1pbnZlbnRlZQ==\"}",
        "{\"oauth:tokenCacheV2\": \"ZmF1c3NlLXZhbGV1ci1pbnZlbnRlZQ==\"}",
        "autologin.blob=\"ZmF1c3NlLXZhbGV1ci1pbnZlbnRlZQ==\"",
        "token:abcdefgh",
        "tokenCache:ZmF1c3NlLXZhbGV1ci1pbnZlbnRlZQ==",
        "Authorization: Bearer abcdefgh",
    }) |texte| {
        errdefer std.debug.print("secret manqué : {s}\n", .{texte});
        try testing.expect(contientSecret(texte));
    }
    for ([_][]const u8{
        "",
        "password",
        "password=",
        "\"password\": \"\"",
        "\"password\": null",
        "savePassword = false",
        "passwordManagerEnabled: true",
        "max_tokens = 4096",
        "tokenizer: rapide",
        "token_url = https://exemple.org/connexion/page",
        "cookiesEnabled=1",
        "secret = $VARIABLE",
        "theme = Mint-Y-Dark",
    }) |texte| {
        errdefer std.debug.print("fausse alerte : {s}\n", .{texte});
        try testing.expect(!contientSecret(texte));
    }
}

test "règles : la dernière l'emporte, un dossier couvre son contenu" {
    var ligne: usize = 0;
    const regles = try Regles.lire(testing.allocator,
        \\# mes règles
        \\ecarter discord/
        \\suivre  discord/settings.json
        \\
        \\suivre  Code/User/*.json
    , &ligne);
    defer testing.allocator.free(regles.liste);

    try testing.expectEqual(.ecarter, regles.trouver("discord/a/b.json").?.action);
    try testing.expectEqual(.suivre, regles.trouver("discord/settings.json").?.action);
    try testing.expectEqual(null, regles.trouver("discordeur/x"));
    try testing.expect(regles.viseDans("Code/User"));
    try testing.expect(!regles.viseDans("Code/Cache"));
    try testing.expect(regles.autoriseSensible("discord/settings.json"));
    try testing.expect(!regles.autoriseSensible("Code/User/token.json"));
}

test "règles : une ligne fausse est signalée par son numéro" {
    for ([_][]const u8{ "suivre a\nignorer b", "suivre a\nsuivre", "suivre a\necarter /etc" }) |texte| {
        var ligne: usize = 0;
        try testing.expectError(error.RegleInvalide, Regles.lire(testing.allocator, texte, &ligne));
        try testing.expectEqual(2, ligne);
    }
}
