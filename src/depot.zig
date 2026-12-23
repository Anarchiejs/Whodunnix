//! Dépôt des changements : un journal SQLite et une copie de chaque version.
//!
//! Le journal ne contient que des changements. L'état des réglages à une date
//! donnée se déduit du dernier changement de chaque élément avant cette date.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const sqlite = @import("sqlite");
const filtre = @import("filtre.zig");
const balayage = @import("balayage.zig");
const dconf = @import("dconf.zig");
const Auteurs = @import("auteurs.zig").Auteurs;
const Element = balayage.Element;

pub const Type = enum {
    /// Déjà là au début de l'historique.
    depart,
    cree,
    modifie,
    supprime,
    /// Le fichier existe peut-être encore, mais il est désormais écarté.
    arret,
    /// Suivi à partir de maintenant, alors qu'il existait déjà.
    reprise,

    pub fn texte(t: Type) []const u8 {
        return switch (t) {
            .depart => "départ",
            .cree => "créé",
            .modifie => "modifié",
            .supprime => "supprimé",
            .arret => "suivi arrêté",
            .reprise => "suivi repris",
        };
    }

    fn present(t: Type) bool {
        return switch (t) {
            .depart, .cree, .modifie, .reprise => true,
            .supprime, .arret => false,
        };
    }
};

pub const Genre = enum { fichier, lien, cle };

/// Empreinte BLAKE3 en hexadécimal : c'est aussi le nom de la copie.
pub const Empreinte = [64]u8;

pub const Version = struct {
    genre: Genre,
    empreinte: Empreinte,
    droits: u32,

    fn egale(a: Version, b: Version) bool {
        return a.genre == b.genre and a.droits == b.droits and std.mem.eql(u8, &a.empreinte, &b.empreinte);
    }
};

pub const Changement = struct {
    id: i64,
    date_ns: i64,
    type: Type,
    chemin: []const u8,
    app: []const u8,
    raison: ?[]const u8,
    /// Programme à l'origine du changement, s'il est connu.
    auteur: ?[]const u8,
    /// `null` pour une suppression ou un arrêt du suivi.
    version: ?Version,

    /// Ce que valait l'élément juste après ce changement.
    pub fn contenu(c: Changement) !Contenu {
        return switch (c.type) {
            .supprime => .absent,
            .arret => .inconnu,
            else => .{ .present = c.version orelse return error.JournalAbime },
        };
    }
};

pub const Contenu = union(enum) {
    present: Version,
    absent,
    inconnu,

    pub fn egal(a: Contenu, b: Contenu) bool {
        return switch (a) {
            .present => |v| b == .present and v.egale(b.present),
            .absent => b == .absent,
            .inconnu => b == .inconnu,
        };
    }
};

/// Ce qu'on sait d'un élément à une date donnée.
pub const Etat = struct { chemin: []const u8, contenu: Contenu };

/// Un élément qui a changé pendant une période.
pub const Evolution = struct {
    chemin: []const u8,
    app: []const u8,
    /// Au début de la période, ou la plus ancienne version connue ensuite.
    base: Contenu,
    etapes: []const Etape,

    pub const Etape = struct { changement: Changement, contenu: Contenu };
};

/// Une enquête en cours. `demande` est rédigée par `enquete.zig`.
pub const Dossier = struct { id: i64, demande: []const u8 };
pub const Reponse = struct { essai: []const u8, reponse: []const u8 };

pub const Repere = struct { date_ns: i64, texte: []const u8 };

pub const Limites = struct {
    age_ns: i64 = 90 * std.time.ns_per_day,
    octets: u64 = 1 << 30,
};

/// D'où viennent les clés du bureau.
pub const Bureau = union(enum) {
    lecteur: dconf.Lecteur,
    /// Pour les tests.
    cles: []const dconf.Cle,
    panne,

    fn lire(b: Bureau, arena: Allocator, io: Io) ![]const dconf.Cle {
        return switch (b) {
            .lecteur => |l| l.lire(arena, io),
            .cles => |cles| cles,
            .panne => error.DconfEnEchec,
        };
    }
};

/// Un chemin signalé par la veille, et l'heure du signal.
pub const Touche = struct { chemin: []const u8, date_ns: i64 };

pub const Demande = struct {
    racine: Dir,
    /// Identifie le dossier : un dépôt n'en suit qu'un seul.
    chemin_racine: []const u8,
    regles: filtre.Regles,
    bureau: Bureau,
    auteurs: ?*const Auteurs = null,
    portee: union(enum) {
        tout,
        /// Seulement ces chemins, après au moins un balayage complet.
        partie: struct { touches: []const Touche, volumineuses: balayage.Apps },
    } = .tout,
};

pub const Bilan = struct {
    /// Tout premier balayage de ce dépôt.
    premier: bool,
    /// Éléments dont le suivi commence, sans que ce soit un changement.
    departs: usize = 0,
    departs_cles: usize = 0,
    changements: usize = 0,
    /// Les clés du bureau n'ont pas pu être lues : leur dernier état connu est conservé.
    erreur_bureau: ?anyerror = null,
    recensement: balayage.Recensement,
};

pub const Resume = struct { debut_ns: i64, dernier_ns: i64, changements: usize, octets: u64 };

const schema =
    \\CREATE TABLE suivi (
    \\  racine TEXT NOT NULL, debut_ns INTEGER NOT NULL, dernier_ns INTEGER NOT NULL
    \\);
    \\CREATE TABLE copie (
    \\  empreinte TEXT PRIMARY KEY, taille INTEGER NOT NULL
    \\) WITHOUT ROWID;
    \\CREATE TABLE element (
    \\  id INTEGER PRIMARY KEY, chemin TEXT NOT NULL UNIQUE, app TEXT NOT NULL
    \\);
    \\CREATE TABLE changement (
    \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\  element INTEGER NOT NULL REFERENCES element(id),
    \\  date_ns INTEGER NOT NULL,
    \\  type TEXT NOT NULL CHECK (type IN ('depart','cree','modifie','supprime','arret','reprise')),
    \\  genre TEXT CHECK (genre IN ('fichier','lien','cle')),
    \\  empreinte TEXT REFERENCES copie(empreinte),
    \\  droits INTEGER,
    \\  raison TEXT,
    \\  CHECK ((type IN ('supprime','arret')) = (empreinte IS NULL)),
    \\  CHECK ((empreinte IS NULL) = (genre IS NULL) AND (empreinte IS NULL) = (droits IS NULL))
    \\);
    \\CREATE INDEX changement_element ON changement(element, date_ns, id);
    \\CREATE INDEX changement_date ON changement(date_ns);
    \\CREATE INDEX changement_empreinte ON changement(empreinte);
    \\CREATE TABLE ecarte (chemin TEXT PRIMARY KEY, raison TEXT NOT NULL) WITHOUT ROWID;
    \\CREATE TABLE repere (id INTEGER PRIMARY KEY, date_ns INTEGER NOT NULL, texte TEXT NOT NULL);
    \\CREATE TABLE bavard (chemin TEXT PRIMARY KEY, nombre INTEGER NOT NULL, jusqu_ns INTEGER NOT NULL) WITHOUT ROWID;
    \\
++ tables_enquete ++ colonne_auteur ++
    \\PRAGMA user_version = 5;
;
const version_schema = 5;

/// Version 5 : le programme à l'origine de chaque changement.
const colonne_auteur = "ALTER TABLE changement ADD COLUMN auteur TEXT;\n";
const migration_4_vers_5 = colonne_auteur ++ "PRAGMA user_version = 5;";

/// Version 4 : les enquêtes, pour les reprendre après une interruption.
const tables_enquete =
    \\CREATE TABLE enquete (id INTEGER PRIMARY KEY, date_ns INTEGER NOT NULL, demande TEXT NOT NULL, finie INTEGER NOT NULL DEFAULT 0);
    \\CREATE TABLE essai (
    \\  enquete INTEGER NOT NULL REFERENCES enquete(id), essai TEXT NOT NULL, reponse TEXT NOT NULL,
    \\  PRIMARY KEY (enquete, essai)
    \\) WITHOUT ROWID;
    \\
;
const migration_3_vers_4 = tables_enquete ++ "PRAGMA user_version = 4;";

/// Version 3 : les éléments qui changent trop souvent.
const migration_2_vers_3 =
    \\CREATE TABLE bavard (chemin TEXT PRIMARY KEY, nombre INTEGER NOT NULL, jusqu_ns INTEGER NOT NULL) WITHOUT ROWID;
    \\PRAGMA user_version = 3;
;

/// Version 2 : les clés du bureau. SQLite ne sait pas modifier une contrainte,
/// la table est donc recopiée avec ses numéros.
const migration_1_vers_2 =
    \\CREATE TABLE nouveau (
    \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\  element INTEGER NOT NULL REFERENCES element(id),
    \\  date_ns INTEGER NOT NULL,
    \\  type TEXT NOT NULL CHECK (type IN ('depart','cree','modifie','supprime','arret','reprise')),
    \\  genre TEXT CHECK (genre IN ('fichier','lien','cle')),
    \\  empreinte TEXT REFERENCES copie(empreinte),
    \\  droits INTEGER,
    \\  raison TEXT,
    \\  CHECK ((type IN ('supprime','arret')) = (empreinte IS NULL)),
    \\  CHECK ((empreinte IS NULL) = (genre IS NULL) AND (empreinte IS NULL) = (droits IS NULL))
    \\);
    \\INSERT INTO nouveau SELECT id, element, date_ns, type, genre, empreinte, droits, raison FROM changement;
    \\DROP TABLE changement;
    \\ALTER TABLE nouveau RENAME TO changement;
    \\CREATE INDEX changement_element ON changement(element, date_ns, id);
    \\CREATE INDEX changement_date ON changement(date_ns);
    \\CREATE INDEX changement_empreinte ON changement(empreinte);
    \\PRAGMA user_version = 2;
;

/// Profil dconf limité à la base de l'utilisateur.
pub const nom_profil = "profil-dconf";

const droits_fichier: Io.File.Permissions = .fromMode(0o600);
const droits_dossier: Io.File.Permissions = .fromMode(0o700);

pub const Depot = struct {
    io: Io,
    dir: Dir,
    db: sqlite.Db,

    /// `chemin` est le dossier privé du dépôt. Sans `creer`, un dépôt absent donne `error.DepotAbsent`.
    pub fn ouvrir(arena: Allocator, io: Io, chemin: []const u8, creer: bool) !Depot {
        const cwd = Dir.cwd();
        if (creer) {
            if (std.fs.path.dirname(chemin)) |parent| try cwd.createDirPath(io, parent);
            cwd.createDir(io, chemin, droits_dossier) catch |err| if (err != error.PathAlreadyExists) return err;
        }
        const dir = cwd.openDir(io, chemin, .{ .iterate = true }) catch |err| return switch (err) {
            error.FileNotFound => error.DepotAbsent,
            else => err,
        };
        errdefer dir.close(io);

        if (creer) {
            try dir.setPermissions(io, droits_dossier);
            // Créé avant SQLite, qui lui donnerait des droits plus larges.
            const journal = try dir.createFile(io, "journal.db", .{ .truncate = false, .permissions = droits_fichier });
            journal.close(io);
            try dir.writeFile(io, .{ .sub_path = nom_profil, .data = "user-db:user\n", .flags = .{ .permissions = droits_fichier } });
        } else dir.access(io, "journal.db", .{}) catch return error.DepotAbsent;

        var db = try sqlite.Db.init(.{
            .mode = .{ .File = try std.fs.path.joinZ(arena, &.{ chemin, "journal.db" }) },
            .open_flags = .{ .write = true },
        });
        errdefer db.deinit();
        _ = sqlite.c.sqlite3_busy_timeout(db.db, 5000);
        try sql(&db, "PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON; PRAGMA secure_delete = ON;");

        var depot: Depot = .{ .io = io, .dir = dir, .db = db };
        try depot.commencer();
        errdefer depot.annuler();
        switch ((try depot.db.one(i64, "PRAGMA user_version", .{}, .{})).?) {
            0 => try sql(&depot.db, schema),
            1 => try sql(&depot.db, migration_1_vers_2 ++ migration_2_vers_3 ++ migration_3_vers_4 ++ migration_4_vers_5),
            2 => try sql(&depot.db, migration_2_vers_3 ++ migration_3_vers_4 ++ migration_4_vers_5),
            3 => try sql(&depot.db, migration_3_vers_4 ++ migration_4_vers_5),
            4 => try sql(&depot.db, migration_4_vers_5),
            version_schema => {},
            else => return error.DepotTropRecent,
        }
        try depot.valider();
        return depot;
    }

    pub fn fermer(d: *Depot) void {
        d.db.deinit();
        d.dir.close(d.io);
    }

    // La transaction immédiate sert aussi de verrou : un seul balayage à la fois.
    fn commencer(d: *Depot) !void {
        try sql(&d.db, "BEGIN IMMEDIATE");
    }
    fn valider(d: *Depot) !void {
        try sql(&d.db, "COMMIT");
    }
    fn annuler(d: *Depot) void {
        sql(&d.db, "ROLLBACK") catch {};
    }

    fn maintenant(d: *Depot) i64 {
        return @intCast(Io.Timestamp.now(d.io, .real).nanoseconds);
    }

    const Connu = struct { element: i64, date_ns: i64, type: Type, version: ?Version, vu: bool = false };
    const AFaire = struct {
        element: ?i64,
        chemin: []const u8,
        app: []const u8,
        type: Type,
        version: ?Version = null,
        raison: ?[]const u8 = null,
        /// Dates du fichier, pour situer le changement. Vide s'il n'y a pas mieux que « maintenant ».
        indices: []const i96 = &.{},
        apres_ns: i64 = 0,
    };

    /// Compare les réglages au dernier état connu et enregistre les différences.
    pub fn balayer(d: *Depot, arena: Allocator, demande: Demande) !Bilan {
        const racine = demande.racine;
        const regles = demande.regles;
        try d.commencer();
        errdefer d.annuler();

        const suivi = try d.db.oneAlloc(struct { racine: []const u8, dernier_ns: i64 }, arena, "SELECT racine, dernier_ns FROM suivi", .{}, .{});
        if (suivi) |s| if (!std.mem.eql(u8, s.racine, demande.chemin_racine)) return error.AutreRacine;

        var connus: Connus = .empty;
        var anciens_ecartes: Ecartes = .empty;
        // Dossiers écartés au-dessus de la portée : utiles à consulter, mais pas à mettre à jour.
        var au_dessus: Ecartes = .empty;
        const recensement = switch (demande.portee) {
            .tout => complet: {
                try d.chargerConnus(arena, &connus, null);
                try d.chargerEcartes(arena, &anciens_ecartes, null);
                break :complet try balayage.recenser(arena, d.io, racine, regles);
            },
            .partie => |partie| partiel: {
                if (suivi == null) return error.HistoriqueVide;
                const chemins = try sansDoublons(arena, partie.touches);
                for (chemins) |chemin| {
                    try d.chargerConnus(arena, &connus, chemin);
                    try d.chargerEcartes(arena, &anciens_ecartes, chemin);
                    try d.chargerAuDessus(arena, &au_dessus, chemin);
                    if (std.mem.eql(u8, chemin, dconf.chemin_base) or std.mem.eql(u8, chemin, std.fs.path.dirname(dconf.chemin_base).?)) {
                        try d.chargerConnus(arena, &connus, dconf.prefixe);
                        try d.chargerEcartes(arena, &anciens_ecartes, dconf.prefixe);
                    }
                }
                break :partiel try balayage.recenserSous(arena, d.io, racine, regles, chemins, partie.volumineuses);
            },
        };
        var elements = recensement.elements;

        // Les clés du bureau s'ajoutent aux fichiers.
        const ancien_dconf = anciens_ecartes.get(dconf.chemin_base);
        const cles_deja_suivies = ancien_dconf != null and std.mem.eql(u8, ancien_dconf.?, @tagName(filtre.Raison.dconf));
        var erreur_bureau: ?anyerror = null;
        var dates_base: []const i96 = &.{};
        const base: ?*Element = for (elements) |*e| {
            if (std.mem.eql(u8, e.chemin, dconf.chemin_base)) break e;
        } else null;
        if (base) |b| if (b.raison == .dconf) {
            if (demande.bureau.lire(arena, d.io)) |cles| {
                // Relues après les clés : la date ne peut pas être trop ancienne.
                dates_base = if (racine.statFile(d.io, dconf.chemin_base, .{})) |stat|
                    try arena.dupe(i96, &.{ stat.mtime.nanoseconds, stat.ctime.nanoseconds })
                else |_|
                    &.{};
                elements = try std.mem.concat(arena, Element, &.{ elements, try dconf.elements(arena, cles, regles) });
            } else |err| switch (err) {
                error.Canceled, error.OutOfMemory => return err,
                else => {
                    erreur_bureau = err;
                    // Rien n'est décidé tant qu'une première lecture n'a pas réussi.
                    if (!cles_deja_suivies) b.raison = .instable;
                },
            }
        };
        ecarterBavards(elements, try d.bavards(arena));

        const tampon = try arena.alloc(u8, balayage.taille_tampon);
        var ecartes: Ecartes = .empty;
        var a_faire: std.ArrayList(AFaire) = .empty;

        for (elements) |e| {
            const connu = connus.getPtr(e.chemin);
            var indices: []const i96 = &.{};
            const est_cle = e.genre == .cle;
            const version: Version = lue: {
                const raison = e.raison orelse switch (try d.copier(racine, e, tampon)) {
                    .version => |v| {
                        indices = if (est_cle) dates_base else try arena.dupe(i96, &v.indices);
                        break :lue v.version;
                    },
                    .disparu => continue,
                    .refus => |raison| raison,
                };
                if (connu) |c| c.vu = true;
                // Un fichier en pleine écriture : on garde l'état connu jusqu'au prochain balayage.
                if (raison == .instable) continue;
                try ecartes.put(arena, e.chemin, @tagName(raison));
                if (connu) |c| if (c.type != .arret) try a_faire.append(arena, .{
                    .element = c.element,
                    .chemin = e.chemin,
                    .app = e.app(),
                    .type = .arret,
                    .raison = @tagName(raison),
                    .apres_ns = c.date_ns,
                });
                continue;
            };

            var ajout: AFaire = .{
                .element = null,
                .chemin = e.chemin,
                .app = e.app(),
                .type = undefined,
                .version = version,
                .indices = indices,
            };
            if (connu) |c| {
                c.vu = true;
                if (c.version) |ancienne| if (ancienne.egale(version)) continue;
                ajout.element = c.element;
                ajout.apres_ns = c.date_ns;
                ajout.type = switch (c.type) {
                    .supprime => .cree,
                    .arret => .reprise,
                    else => .modifie,
                };
            } else if (suivi == null or (est_cle and !cles_deja_suivies)) {
                ajout.type = .depart;
            } else {
                const deja_la = couvert(anciens_ecartes, e.chemin) orelse couvert(au_dessus, e.chemin);
                ajout.type = if (deja_la != null) .reprise else .cree;
            }
            // Pour une reprise ou un départ, la date du fichier est celle d'un changement non suivi.
            if (ajout.type == .reprise or ajout.type == .depart) ajout.indices = &.{};
            try a_faire.append(arena, ajout);
        }

        // Base écartée ou illisible, et non simplement absente : on ne sait plus rien des clés.
        const base_ecartee: ?[]const u8 = if (base) |b|
            (if (b.raison) |raison| (if (raison == .dconf or raison == .instable) null else @tagName(raison)) else @tagName(filtre.Raison.illisible))
        else
            couvert(ecartes, dconf.chemin_base);
        if (base_ecartee) |raison| try ecartes.put(arena, dconf.prefixe, raison);

        var it = connus.iterator();
        while (it.next()) |entree| {
            const c = entree.value_ptr;
            if (c.vu) continue;
            const est_cle = std.mem.startsWith(u8, entree.key_ptr.*, dconf.prefixe);
            if (est_cle and erreur_bureau != null) continue;
            // Absent parce qu'un dossier au-dessus n'est plus lu : ce n'est pas une suppression.
            const raison = couvert(ecartes, entree.key_ptr.*);
            const nouveau: Type = if (raison != null) .arret else .supprime;
            if (c.type == nouveau) continue;
            const chemin = entree.key_ptr.*;
            try a_faire.append(arena, .{
                .element = c.element,
                .chemin = chemin,
                .app = balayage.appDe(chemin),
                .type = nouveau,
                .raison = raison,
                .indices = if (nouveau == .arret)
                    &.{}
                else if (est_cle)
                    dates_base
                else
                    try dateSignal(arena, demande, chemin),
                .apres_ns = c.date_ns,
            });
        }

        const fin = d.maintenant();
        const dernier_repere = (try d.db.one(i64, "SELECT coalesce(max(date_ns), 0) FROM repere", .{}, .{})).?;
        const plancher = @max(if (suivi) |s| s.dernier_ns else 0, dernier_repere);
        for (a_faire.items) |ajout| try d.inserer(ajout, dater(ajout, plancher, fin), auteurDe(demande, ajout, fin));
        try d.enregistrerEcartes(anciens_ecartes, ecartes);

        if (suivi == null) {
            try d.db.exec("INSERT INTO suivi VALUES (?, ?, ?)", .{}, .{ demande.chemin_racine, fin, fin });
        } else if (demande.portee == .tout) {
            // Un balayage partiel ne dit rien des autres fichiers : il ne compte pas ici.
            try d.db.exec("UPDATE suivi SET dernier_ns = max(dernier_ns, ?)", .{}, .{fin});
        }
        try d.valider();
        var bilan: Bilan = .{ .premier = suivi == null, .erreur_bureau = erreur_bureau, .recensement = recensement };
        for (a_faire.items) |ajout| {
            if (ajout.type != .depart) {
                bilan.changements += 1;
            } else if (ajout.version.?.genre == .cle) {
                bilan.departs_cles += 1;
            } else bilan.departs += 1;
        }
        return bilan;
    }

    /// Une suppression ne laisse pas de date : on prend celle du signal, s'il y en a un.
    fn dateSignal(arena: Allocator, demande: Demande, chemin: []const u8) ![]const i96 {
        if (demande.portee != .partie) return &.{};
        var date: ?i96 = null;
        for (demande.portee.partie.touches) |t| {
            if (contient(t.chemin, chemin)) date = @min(date orelse t.date_ns, t.date_ns);
        }
        return if (date) |x| try arena.dupe(i96, &.{x}) else &.{};
    }

    /// La date du fichier n'est crue que si elle tombe entre le balayage précédent et celui-ci.
    /// Sinon (fichier déplacé, horloge modifiée), on prend la date du constat.
    fn dater(ajout: AFaire, plancher: i64, fin: i64) i64 {
        const date: i64 = for (ajout.indices) |indice| {
            if (indice > plancher and indice <= fin) break @intCast(indice);
        } else fin;
        // Les changements d'un même élément restent toujours dans l'ordre.
        return @max(date, ajout.apres_ns + 1);
    }

    fn auteurDe(demande: Demande, ajout: AFaire, fin: i64) ?[]const u8 {
        const auteurs = demande.auteurs orelse return null;
        return switch (ajout.type) {
            .cree, .modifie, .supprime => auteurs.de(ajout.chemin, fin),
            .depart, .arret, .reprise => null, // personne n'a rien modifié
        };
    }

    fn inserer(d: *Depot, ajout: AFaire, date_ns: i64, auteur: ?[]const u8) !void {
        const element = ajout.element orelse nouveau: {
            try d.db.exec("INSERT INTO element (chemin, app) VALUES (?, ?)", .{}, .{ ajout.chemin, ajout.app });
            break :nouveau d.db.getLastInsertRowID();
        };
        const genre: ?[]const u8 = if (ajout.version) |v| @tagName(v.genre) else null;
        const empreinte: ?[]const u8 = if (ajout.version) |*v| &v.empreinte else null;
        const droits: ?i64 = if (ajout.version) |v| v.droits else null;
        try d.db.exec(
            "INSERT INTO changement (element, date_ns, type, genre, empreinte, droits, raison, auteur) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            .{},
            .{ element, date_ns, @as([]const u8, @tagName(ajout.type)), genre, empreinte, droits, ajout.raison, auteur },
        );
    }

    const Copie = union(enum) {
        version: struct { version: Version, indices: [2]i96 },
        refus: filtre.Raison,
        disparu,
    };

    fn copier(d: *Depot, racine: Dir, e: Element, tampon: []u8) !Copie {
        var contenu: []const u8 = undefined;
        var version: Version = .{ .genre = undefined, .empreinte = undefined, .droits = 0 };
        var indices: [2]i96 = .{ e.mtime_ns, e.ctime_ns };
        switch (e.genre) {
            .fichier => switch (try balayage.lire(d.io, racine, e, tampon)) {
                .disparu => return .disparu,
                .refus => |raison| return .{ .refus = raison },
                .ok => |lecture| {
                    contenu = lecture.contenu;
                    version.genre = .fichier;
                    version.droits = @intCast(lecture.stat.permissions.toMode() & 0o7777);
                    indices = .{ lecture.stat.mtime.nanoseconds, lecture.stat.ctime.nanoseconds };
                },
            },
            .lien => {
                const taille = racine.readLink(d.io, e.chemin, tampon) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.FileNotFound => return .disparu,
                    else => return .{ .refus = .illisible },
                };
                contenu = tampon[0..taille];
                version.genre = .lien;
            },
            .cle => {
                contenu = e.valeur;
                version.genre = .cle;
            },
            .dossier, .special => unreachable, // toujours écartés
        }
        version.empreinte = try d.stocker(contenu);
        return .{ .version = .{ .version = version, .indices = indices } };
    }

    /// Public pour les tests.
    pub fn stocker(d: *Depot, contenu: []const u8) !Empreinte {
        const empreinte = empreinteDe(contenu);
        const chemin = cheminCopie(empreinte);
        if (d.dir.access(d.io, &chemin, .{})) |_| {} else |_| {
            for ([_][]const u8{ "copies", chemin[0..dossier_copie_len] }) |dossier| {
                d.dir.createDir(d.io, dossier, droits_dossier) catch |err| if (err != error.PathAlreadyExists) return err;
            }
            var fichier = try d.dir.createFileAtomic(d.io, &chemin, .{ .permissions = droits_fichier, .replace = true });
            defer fichier.deinit(d.io);
            try fichier.file.writeStreamingAll(d.io, contenu);
            // Sur le disque avant le journal, sinon une coupure laisserait une copie vide.
            try fichier.file.sync(d.io);
            try fichier.replace(d.io);
        }
        try d.db.exec("INSERT OR IGNORE INTO copie VALUES (?, ?)", .{}, .{ @as([]const u8, &empreinte), @as(i64, @intCast(contenu.len)) });
        return empreinte;
    }

    /// Relit une copie en contrôlant qu'elle n'a pas été abîmée.
    pub fn lireCopie(d: *Depot, gpa: Allocator, empreinte: Empreinte) ![]u8 {
        const contenu = try d.dir.readFileAlloc(d.io, &cheminCopie(empreinte), gpa, .limited(balayage.taille_tampon));
        errdefer gpa.free(contenu);
        if (!std.mem.eql(u8, &empreinteDe(contenu), &empreinte)) return error.CopieAbimee;
        return contenu;
    }

    /// Écrit une version dans `cible`, en créant les dossiers nécessaires.
    pub fn ecrireVersion(d: *Depot, arena: Allocator, cible: Dir, chemin: []const u8, version: Version) !void {
        const contenu = try d.lireCopie(arena, version.empreinte);
        if (std.fs.path.dirname(chemin)) |parent| try cible.createDirPath(d.io, parent);
        switch (version.genre) {
            .cle => return error.PasUnFichier, // voir `clesA`
            .lien => try cible.symLink(d.io, contenu, chemin, .{}),
            .fichier => {
                const fichier = try cible.createFile(d.io, chemin, .{ .exclusive = true, .permissions = droits_fichier });
                defer fichier.close(d.io);
                try fichier.writeStreamingAll(d.io, contenu);
                try fichier.setPermissions(d.io, .fromMode(@intCast(version.droits)));
            },
        }
    }

    const Ligne = struct {
        id: i64,
        element: i64,
        date_ns: i64,
        type: []const u8,
        chemin: []const u8,
        app: []const u8,
        raison: ?[]const u8,
        auteur: ?[]const u8,
        genre: ?[]const u8,
        empreinte: ?[]const u8,
        droits: ?i64,

        fn typer(l: Ligne) !Type {
            return std.meta.stringToEnum(Type, l.type) orelse error.JournalAbime;
        }

        fn version(l: Ligne) !?Version {
            const empreinte = l.empreinte orelse return null;
            if (empreinte.len != 64) return error.JournalAbime;
            return .{
                .genre = std.meta.stringToEnum(Genre, l.genre orelse "") orelse return error.JournalAbime,
                .empreinte = empreinte[0..64].*,
                .droits = @intCast(l.droits orelse return error.JournalAbime),
            };
        }

        fn contenu(l: Ligne) !Contenu {
            return (try l.changement()).contenu();
        }

        fn changement(l: Ligne) !Changement {
            return .{
                .id = l.id,
                .date_ns = l.date_ns,
                .type = try l.typer(),
                .chemin = l.chemin,
                .app = l.app,
                .raison = l.raison,
                .auteur = l.auteur,
                .version = try l.version(),
            };
        }
    };

    const colonnes = "SELECT c.id, c.element, c.date_ns, c.type, e.chemin, e.app, c.raison, c.auteur, c.genre, c.empreinte, c.droits " ++
        "FROM changement c JOIN element e ON e.id = c.element ";

    fn lignes(d: *Depot, arena: Allocator, comptime suite: []const u8, valeurs: anytype) ![]Ligne {
        var requete = try d.db.prepare(colonnes ++ suite);
        defer requete.deinit();
        return requete.all(Ligne, arena, .{}, valeurs);
    }

    const Connus = std.StringArrayHashMapUnmanaged(Connu);
    const Ecartes = std.StringHashMapUnmanaged([]const u8);

    /// Ce chemin et tout ce qu'il contient, en se servant de l'index : `0` suit `/` en ASCII.
    fn sous(comptime colonne: []const u8) []const u8 {
        return "(" ++ colonne ++ " = ?1 OR (" ++ colonne ++ " > ?1 || '/' AND " ++ colonne ++ " < ?1 || '0'))";
    }

    fn chargerConnus(d: *Depot, arena: Allocator, connus: *Connus, chemin: ?[]const u8) !void {
        const ordre = " ORDER BY c.element, c.date_ns, c.id";
        const trouvees = if (chemin) |racine|
            try d.lignes(arena, "WHERE " ++ comptime sous("e.chemin") ++ ordre, .{racine})
        else
            try d.lignes(arena, ordre, .{});
        // Triées par date : la dernière ligne de chaque élément remplace les précédentes.
        for (trouvees) |l| {
            try connus.put(arena, l.chemin, .{
                .element = l.element,
                .date_ns = l.date_ns,
                .type = try l.typer(),
                .version = try l.version(),
            });
        }
    }

    const Ecarte = struct { chemin: []const u8, raison: []const u8 };

    fn chargerEcartes(d: *Depot, arena: Allocator, ecartes: *Ecartes, chemin: ?[]const u8) !void {
        const debut = "SELECT chemin, raison FROM ecarte";
        if (chemin) |racine| {
            var requete = try d.db.prepare(debut ++ " WHERE " ++ comptime sous("chemin"));
            defer requete.deinit();
            for (try requete.all(Ecarte, arena, .{}, .{racine})) |e| try ecartes.put(arena, e.chemin, e.raison);
        } else {
            var requete = try d.db.prepare(debut);
            defer requete.deinit();
            for (try requete.all(Ecarte, arena, .{}, .{})) |e| try ecartes.put(arena, e.chemin, e.raison);
        }
    }

    fn chargerAuDessus(d: *Depot, arena: Allocator, ecartes: *Ecartes, chemin: []const u8) !void {
        var fin: usize = chemin.len;
        while (fin > 0) {
            fin = std.mem.findScalarLast(u8, chemin[0..fin], '/') orelse 0;
            const raison = try d.db.oneAlloc([]const u8, arena, "SELECT raison FROM ecarte WHERE chemin = ?", .{}, .{chemin[0..fin]}) orelse continue;
            try ecartes.put(arena, chemin[0..fin], raison);
        }
    }

    /// Chemins actuellement mis de côté parce qu'ils changent trop souvent.
    pub fn bavards(d: *Depot, arena: Allocator) !balayage.Apps {
        var liste: balayage.Apps = .empty;
        var requete = try d.db.prepare("SELECT chemin FROM bavard WHERE jusqu_ns > ?");
        defer requete.deinit();
        for (try requete.all([]const u8, arena, .{}, .{d.maintenant()})) |chemin| try liste.put(arena, chemin, {});
        return liste;
    }

    pub const changements_max_par_jour = 200;
    pub const changements_max_app_par_heure = 200;
    /// Une installation change beaucoup de fichiers en peu de temps ; un bavard ne s'arrête jamais.
    const minutes_min_app = 20;

    /// Met de côté ce qui change trop souvent : un fichier ou une clé pour 7 jours,
    /// une application entière pour un jour. Renvoie le nombre de nouveaux.
    pub fn reperer(d: *Depot) !usize {
        const t = d.maintenant();
        try d.commencer();
        errdefer d.annuler();
        try d.db.exec("DELETE FROM bavard WHERE jusqu_ns <= ?", .{}, .{t});
        const avant = (try d.db.one(usize, "SELECT count(*) FROM bavard", .{}, .{})).?;
        try d.db.exec(
            \\INSERT OR IGNORE INTO bavard SELECT e.chemin, count(*), ? FROM changement c JOIN element e ON e.id = c.element
            \\WHERE c.date_ns > ? AND c.type IN ('cree', 'modifie', 'supprime') GROUP BY e.id HAVING count(*) > ?
        , .{}, .{ t + 7 * std.time.ns_per_day, t - std.time.ns_per_day, @as(i64, changements_max_par_jour) });
        try d.db.exec(
            \\INSERT OR IGNORE INTO bavard SELECT e.app, count(*), ? FROM changement c JOIN element e ON e.id = c.element
            \\WHERE c.date_ns > ? AND c.type IN ('cree', 'modifie', 'supprime') AND e.app <> '' AND c.genre IS NOT 'cle'
            \\AND substr(e.chemin, 1, length(e.app) + 1) = e.app || '/'
            \\GROUP BY e.app HAVING count(*) > ? AND count(DISTINCT c.date_ns / 60000000000) >= ?
        , .{}, .{ t + std.time.ns_per_day, t - std.time.ns_per_hour, @as(i64, changements_max_app_par_heure), @as(i64, minutes_min_app) });
        const apres = (try d.db.one(usize, "SELECT count(*) FROM bavard", .{}, .{})).?;
        try d.valider();
        return apres - avant;
    }

    /// `null` si une veille est déjà en cours sur ce dépôt. À garder ouvert tant qu'elle dure.
    pub fn verrouVeille(d: *Depot) !?Io.File {
        return d.dir.createFile(d.io, "veille.verrou", .{
            .truncate = false,
            .permissions = droits_fichier,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| switch (err) {
            error.WouldBlock => null,
            else => err,
        };
    }

    fn enregistrerEcartes(d: *Depot, anciens: Ecartes, nouveaux: Ecartes) !void {
        var retirer = try d.db.prepare("DELETE FROM ecarte WHERE chemin = ?");
        defer retirer.deinit();
        var it = anciens.keyIterator();
        while (it.next()) |chemin| if (!nouveaux.contains(chemin.*)) {
            retirer.reset();
            try retirer.exec(.{}, .{chemin.*});
        };
        var poser = try d.db.prepare("INSERT OR REPLACE INTO ecarte VALUES (?, ?)");
        defer poser.deinit();
        var it2 = nouveaux.iterator();
        while (it2.next()) |e| {
            if (anciens.get(e.key_ptr.*)) |raison| if (std.mem.eql(u8, raison, e.value_ptr.*)) continue;
            poser.reset();
            try poser.exec(.{}, .{ e.key_ptr.*, e.value_ptr.* });
        }
    }

    pub fn resumer(d: *Depot) !?Resume {
        const suivi = try d.db.one(struct { debut_ns: i64, dernier_ns: i64 }, "SELECT debut_ns, dernier_ns FROM suivi", .{}, .{}) orelse return null;
        return .{
            .debut_ns = suivi.debut_ns,
            .dernier_ns = suivi.dernier_ns,
            .changements = (try d.db.one(usize, "SELECT count(*) FROM changement WHERE type <> 'depart'", .{}, .{})).?,
            .octets = (try d.db.one(u64, "SELECT coalesce(sum(taille), 0) FROM copie", .{}, .{})).?,
        };
    }

    /// Du plus ancien au plus récent, sans les états de départ.
    pub fn changements(d: *Depot, arena: Allocator, depuis_ns: i64, app: ?[]const u8) ![]Changement {
        const brutes = try d.lignes(
            arena,
            "WHERE c.type <> 'depart' AND c.date_ns > ? AND (?2 IS NULL OR e.app = ?2 COLLATE NOCASE) ORDER BY c.date_ns, c.id",
            .{ depuis_ns, app },
        );
        const liste = try arena.alloc(Changement, brutes.len);
        for (brutes, liste) |l, *c| c.* = try l.changement();
        return liste;
    }

    /// Un changement et, s'il y en a un, celui qui le précède pour le même élément.
    pub fn trouver(d: *Depot, arena: Allocator, id: i64) !?struct { avant: ?Changement, apres: Changement } {
        const cible = try d.lignes(arena, "WHERE c.id = ?", .{id});
        if (cible.len == 0) return null;
        var avant: ?Changement = null;
        for (try d.lignes(arena, "WHERE c.element = ? ORDER BY c.date_ns, c.id", .{cible[0].element})) |l| {
            if (l.id == id) break;
            avant = try l.changement();
        }
        return .{ .avant = avant, .apres = try cible[0].changement() };
    }

    /// Combien de fois le même élément a changé après ce changement.
    pub fn changementsApres(d: *Depot, id: i64) !usize {
        return (try d.db.one(usize,
            \\SELECT count(*) FROM changement s JOIN changement c ON s.element = c.element
            \\WHERE c.id = ? AND (s.date_ns, s.id) > (c.date_ns, c.id)
        , .{}, .{id})).?;
    }

    /// Augmente à chaque enregistrement : sert à savoir s'il y a du nouveau.
    pub fn dernierNumero(d: *Depot) !i64 {
        return (try d.db.one(i64, "SELECT coalesce(max(id), 0) FROM changement", .{}, .{})).?;
    }

    pub fn dernierChangement(d: *Depot, chemin: []const u8) !?i64 {
        return d.db.one(i64,
            \\SELECT c.id FROM changement c JOIN element e ON e.id = c.element WHERE e.chemin = ?
            \\ORDER BY c.date_ns DESC, c.id DESC LIMIT 1
        , .{}, .{chemin});
    }

    /// L'état de chaque élément connu à cette date.
    pub fn etatA(d: *Depot, arena: Allocator, date_ns: i64) ![]Etat {
        const r = try d.resumer() orelse return error.HistoriqueVide;
        if (date_ns < r.debut_ns) return error.AvantHistorique;

        var etats: std.ArrayList(Etat) = .empty;
        var element: ?i64 = null;
        for (try d.lignes(arena, "ORDER BY e.chemin, c.date_ns, c.id", .{})) |l| {
            const t = try l.typer();
            if (element != l.element) {
                element = l.element;
                // Avant son premier changement, un fichier créé n'existait pas.
                // Pour tous les autres, on ne sait pas.
                try etats.append(arena, .{ .chemin = l.chemin, .contenu = if (t == .cree) .absent else .inconnu });
            }
            if (l.date_ns > date_ns) continue;
            etats.items[etats.items.len - 1].contenu = try l.contenu();
        }
        return etats.items;
    }

    /// Ce qui a changé après `depuis_ns` et jusqu'à `jusqu_ns` compris.
    pub fn evolutions(d: *Depot, arena: Allocator, depuis_ns: i64, jusqu_ns: i64) ![]Evolution {
        const r = try d.resumer() orelse return error.HistoriqueVide;
        if (depuis_ns < r.debut_ns) return error.AvantHistorique;

        var liste: std.ArrayList(Evolution) = .empty;
        const toutes = try d.lignes(arena, "ORDER BY c.element, c.date_ns, c.id", .{});
        var i: usize = 0;
        while (i < toutes.len) {
            const premiere = toutes[i];
            var base: Contenu = if (try premiere.typer() == .cree) .absent else .inconnu;
            var courant = base;
            var etapes: std.ArrayList(Evolution.Etape) = .empty;
            while (i < toutes.len and toutes[i].element == premiere.element) : (i += 1) {
                const l = toutes[i];
                if (l.date_ns > jusqu_ns) continue;
                const nouveau = try l.contenu();
                if (l.date_ns <= depuis_ns or base == .inconnu) {
                    base = nouveau;
                } else if (!nouveau.egal(courant)) {
                    try etapes.append(arena, .{ .changement = try l.changement(), .contenu = nouveau });
                }
                courant = nouveau;
            }
            // Le fichier dconf lui-même est remplacé par ses clés.
            if (etapes.items.len == 0 or std.mem.eql(u8, premiere.chemin, dconf.chemin_base)) continue;
            try liste.append(arena, .{ .chemin = premiere.chemin, .app = premiere.app, .base = base, .etapes = etapes.items });
        }
        return liste.items;
    }

    pub fn ouvrirEnquete(d: *Depot, demande: []const u8) !i64 {
        try d.db.exec("INSERT INTO enquete (date_ns, demande) VALUES (?, ?)", .{}, .{ d.maintenant(), demande });
        return d.db.getLastInsertRowID();
    }

    pub fn enqueteEnCours(d: *Depot, arena: Allocator) !?Dossier {
        return d.db.oneAlloc(Dossier, arena, "SELECT id, demande FROM enquete WHERE finie = 0 ORDER BY id DESC LIMIT 1", .{}, .{});
    }

    pub fn noterReponse(d: *Depot, enquete: i64, essai: []const u8, reponse: []const u8) !void {
        try d.db.exec("INSERT OR REPLACE INTO essai VALUES (?, ?, ?)", .{}, .{ enquete, essai, reponse });
    }

    pub fn reponses(d: *Depot, arena: Allocator, enquete: i64) ![]Reponse {
        var requete = try d.db.prepare("SELECT essai, reponse FROM essai WHERE enquete = ?");
        defer requete.deinit();
        return requete.all(Reponse, arena, .{}, .{enquete});
    }

    pub fn finirEnquete(d: *Depot, enquete: i64) !void {
        try d.db.exec("UPDATE enquete SET finie = 1 WHERE id = ?", .{}, .{enquete});
    }

    /// Les clés du bureau telles qu'elles étaient à cette date, prêtes pour `dconf.construire`.
    /// Une clé dont on ne sait rien garde sa valeur actuelle.
    pub fn clesA(d: *Depot, arena: Allocator, date_ns: i64, actuelles: []const dconf.Cle) ![]dconf.Cle {
        return d.clesSelon(arena, try d.etatA(arena, date_ns), actuelles);
    }

    pub fn clesSelon(d: *Depot, arena: Allocator, etats: []const Etat, actuelles: []const dconf.Cle) ![]dconf.Cle {
        var cles: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        for (actuelles) |cle| try cles.put(arena, cle.chemin, cle.valeur);
        for (etats) |etat| {
            if (!std.mem.startsWith(u8, etat.chemin, dconf.prefixe)) continue;
            switch (etat.contenu) {
                .present => |version| try cles.put(arena, etat.chemin, try d.lireCopie(arena, version.empreinte)),
                .absent => _ = cles.swapRemove(etat.chemin),
                .inconnu => {},
            }
        }
        const liste = try arena.alloc(dconf.Cle, cles.count());
        for (liste, cles.keys(), cles.values()) |*cle, chemin, valeur| cle.* = .{ .chemin = chemin, .valeur = valeur };
        return liste;
    }

    pub fn marquer(d: *Depot, texte: []const u8) !void {
        // Jamais avant le dernier balayage, dont le repère désigne le résultat.
        try d.db.exec("INSERT INTO repere (date_ns, texte) SELECT max(?, dernier_ns), ? FROM suivi", .{}, .{ d.maintenant(), texte });
    }

    pub fn reperes(d: *Depot, arena: Allocator, depuis_ns: i64) ![]Repere {
        var requete = try d.db.prepare("SELECT date_ns, texte FROM repere WHERE date_ns >= ? ORDER BY date_ns, id");
        defer requete.deinit();
        return requete.all(Repere, arena, .{}, .{depuis_ns});
    }

    /// Nombre de versions enregistrées pour ce fichier, ou pour tout ce dossier.
    pub fn compterVersions(d: *Depot, chemin: []const u8) !usize {
        return (try d.db.one(usize, "SELECT count(*) FROM changement WHERE element IN " ++ sous_chemin, .{}, .{chemin})).?;
    }

    const sous_chemin = "(SELECT id FROM element WHERE chemin = ?1 OR substr(chemin, 1, length(?1) + 1) = ?1 || '/')";

    /// Supprime toute trace de ce fichier, ou de tout ce dossier. Irréversible.
    pub fn oublier(d: *Depot, chemin: []const u8) !void {
        {
            try d.commencer();
            errdefer d.annuler();
            // S'il est suivi de nouveau, ce sera une reprise et non une création.
            try d.db.exec("INSERT OR REPLACE INTO ecarte SELECT chemin, 'oublie' FROM element WHERE id IN " ++ sous_chemin, .{}, .{chemin});
            try d.db.exec("DELETE FROM changement WHERE element IN " ++ sous_chemin, .{}, .{chemin});
            try d.retirerInutiles();
            try d.valider();
        }
        try d.supprimerCopiesInutiles();
        // Le journal d'écriture de SQLite garde sinon d'anciennes pages.
        try sql(&d.db, "PRAGMA wal_checkpoint(TRUNCATE)");
    }

    /// Fait avancer le début de l'historique pour respecter les limites.
    /// L'état à la nouvelle date de début devient l'état de départ.
    pub fn purger(d: *Depot, limites: Limites) !bool {
        var change = false;
        {
            try d.commencer();
            errdefer d.annuler();
            const suivi = try d.resumer() orelse {
                d.annuler();
                return false;
            };
            const age = d.maintenant() - limites.age_ns;
            const ancien = (try d.db.one(usize, "SELECT count(*) FROM changement WHERE type <> 'depart' AND date_ns <= ?", .{}, .{age})).?;
            if (age > suivi.debut_ns and ancien > 0) {
                try d.replier(age);
                change = true;
            }
            while ((try d.resumer()).?.octets > limites.octets) {
                // Par tranches d'un dixième, pour garder le plus d'historique possible.
                const date = try d.db.one(i64,
                    \\SELECT date_ns FROM changement WHERE date_ns > (SELECT debut_ns FROM suivi) ORDER BY date_ns
                    \\LIMIT 1 OFFSET (SELECT count(*) / 10 FROM changement WHERE date_ns > (SELECT debut_ns FROM suivi))
                , .{}, .{}) orelse break;
                try d.replier(date);
                change = true;
            }
            try d.valider();
        }
        if (change) try d.supprimerCopiesInutiles();
        return change;
    }

    fn replier(d: *Depot, date_ns: i64) !void {
        try d.db.exec(
            \\DELETE FROM changement WHERE date_ns <= ?1 AND EXISTS (
            \\  SELECT 1 FROM changement s WHERE s.element = changement.element AND s.date_ns <= ?1
            \\  AND (s.date_ns, s.id) > (changement.date_ns, changement.id))
        , .{}, .{date_ns});
        try d.db.exec("DELETE FROM changement WHERE date_ns <= ? AND type = 'supprime'", .{}, .{date_ns});
        try d.db.exec("UPDATE changement SET type = 'depart' WHERE date_ns <= ? AND type IN ('cree', 'modifie', 'reprise')", .{}, .{date_ns});
        try d.db.exec("DELETE FROM repere WHERE date_ns < ?", .{}, .{date_ns});
        try d.db.exec("UPDATE suivi SET debut_ns = max(debut_ns, ?)", .{}, .{date_ns});
        try d.retirerInutiles();
    }

    fn retirerInutiles(d: *Depot) !void {
        try d.db.exec("DELETE FROM element WHERE id NOT IN (SELECT element FROM changement)", .{}, .{});
        try d.db.exec("DELETE FROM copie WHERE empreinte NOT IN (SELECT empreinte FROM changement WHERE empreinte IS NOT NULL)", .{}, .{});
    }

    /// Après validation seulement : le journal ne doit jamais citer une copie déjà supprimée.
    fn supprimerCopiesInutiles(d: *Depot) !void {
        try d.commencer();
        defer d.annuler(); // rien n'est écrit, le verrou suffit
        var requete = try d.db.prepare("SELECT count(*) FROM copie WHERE empreinte = ?");
        defer requete.deinit();

        var copies = d.dir.openDir(d.io, "copies", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer copies.close(d.io);
        var it = copies.iterate();
        while (try it.next(d.io)) |groupe| {
            if (groupe.kind != .directory) continue;
            var dossier = try copies.openDir(d.io, groupe.name, .{ .iterate = true });
            defer dossier.close(d.io);
            var it2 = dossier.iterate();
            while (try it2.next(d.io)) |copie| {
                if (groupe.name.len == 2 and copie.name.len == 62) {
                    const empreinte: Empreinte = (groupe.name[0..2] ++ copie.name[0..62]).*;
                    requete.reset();
                    if ((try requete.one(usize, .{}, .{@as([]const u8, &empreinte)})).? > 0) continue;
                }
                try dossier.deleteFile(d.io, copie.name);
            }
        }
    }
};

const dossier_copie_len = "copies/ab".len;

fn cheminCopie(empreinte: Empreinte) ["copies/ab/".len + 62]u8 {
    return ("copies/" ++ empreinte[0..2] ++ "/" ++ empreinte[2..64]).*;
}

pub fn cheminDeCopie(arena: Allocator, depot: []const u8, empreinte: Empreinte) ![]const u8 {
    return std.fs.path.join(arena, &.{ depot, &cheminCopie(empreinte) });
}

fn empreinteDe(contenu: []const u8) Empreinte {
    var brute: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(contenu, &brute, .{});
    return std.fmt.bytesToHex(brute, .lower);
}

/// `dossier` est-il ce chemin, ou l'un des dossiers qui le contiennent ?
pub fn contient(dossier: []const u8, chemin: []const u8) bool {
    const reste = std.mem.cutPrefix(u8, chemin, dossier) orelse return false;
    return reste.len == 0 or reste[0] == '/';
}

/// Retire les chemins déjà contenus dans un autre.
fn sansDoublons(arena: Allocator, touches: []const Touche) ![]const []const u8 {
    var gardes: std.ArrayList([]const u8) = .empty;
    suivant: for (touches, 0..) |t, i| {
        for (touches, 0..) |autre, j| {
            if (i == j or !contient(autre.chemin, t.chemin)) continue;
            // De deux chemins identiques, on garde le premier.
            if (autre.chemin.len < t.chemin.len or j < i) continue :suivant;
        }
        try gardes.append(arena, t.chemin);
    }
    return gardes.items;
}

pub fn ecarterBavards(elements: []Element, bavards: balayage.Apps) void {
    if (bavards.count() == 0) return;
    for (elements) |*e| {
        if (e.raison != null or e.force) continue;
        if (bavards.contains(e.chemin) or (e.genre != .cle and e.app().len > 0 and bavards.contains(e.app()))) e.raison = .bavard;
    }
}

/// La raison qui écarte ce chemin ou l'un des dossiers au-dessus.
fn couvert(ecartes: std.StringHashMapUnmanaged([]const u8), chemin: []const u8) ?[]const u8 {
    if (ecartes.get("")) |raison| return raison; // la racine elle-même était illisible
    var fin = chemin.len;
    while (true) {
        if (ecartes.get(chemin[0..fin])) |raison| return raison;
        fin = std.mem.findScalarLast(u8, chemin[0..fin], '/') orelse return null;
    }
}

/// Pour ce que zig-sqlite ne sait pas faire : plusieurs ordres, ou un PRAGMA qui renvoie une ligne.
fn sql(db: *sqlite.Db, ordres: [:0]const u8) !void {
    const code = sqlite.c.sqlite3_exec(db.db, ordres.ptr, null, null, null);
    if (code == sqlite.c.SQLITE_BUSY) return error.DepotOccupe;
    if (code != sqlite.c.SQLITE_OK) {
        std.log.err("SQLite : {s}", .{std.mem.span(sqlite.c.sqlite3_errmsg(db.db))});
        return error.Journal;
    }
}

test {
    _ = @import("depot_test.zig");
}
