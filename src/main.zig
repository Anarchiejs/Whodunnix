const std = @import("std");
const Io = std.Io;
const options = @import("options");
const filtre = @import("filtre.zig");
const balayage = @import("balayage.zig");
const etat = @import("etat.zig");
const depot = @import("depot.zig");
const dconf = @import("dconf.zig");
const dates = @import("dates.zig");
const historique = @import("historique.zig");
const veille = @import("veille.zig");
const apps = @import("apps.zig");
const bac = @import("bac.zig");
const conduite = @import("conduite.zig");
const enquete = @import("enquete.zig");
const restaurer = @import("restaurer.zig");
const paquets = @import("paquets.zig");
const auteurs = @import("auteurs.zig");
const Clavier = @import("clavier.zig").Clavier;

const aide =
    \\whodunnix : retrouve le réglage qui a cassé une application.
    \\
    \\Usage : whodunnix <commande>
    \\
    \\  veille                   enregistre les changements en continu, jusqu'à Ctrl+C
    \\  balayer                  enregistre les changements depuis la dernière fois
    \\  historique               affiche les changements par date
    \\      --app NOM            seulement ceux d'une application
    \\      --depuis DATE        seulement les plus récents
    \\  historique NUMÉRO        montre les lignes changées
    \\  paquets                  affiche les paquets installés, mis à jour ou supprimés
    \\      --app NOM, --depuis DATE
    \\  enquete APP --depuis DATE
    \\                           cherche le réglage qui a cassé APP depuis cette date
    \\      --test COMMANDE      cette commande répond à ta place (0 : ça marche)
    \\      --approfondir        cherche aussi si le coupable a besoin d'un autre changement
    \\      --reprendre          reprend la dernière enquête interrompue
    \\  essayer APP              lance une application sans qu'elle puisse modifier tes réglages
    \\      --date DATE          avec les réglages de ce moment-là
    \\      --ecran-separe       dans une fenêtre à part, avec le thème de l'époque
    \\      --reseau             en lui laissant l'accès au réseau
    \\      -- COMMANDE ...      une commande précise, à la place de APP
    \\  restaurer NUMÉRO         annule un changement : remet la version d'avant
    \\      --oui                sans demander confirmation
    \\  repere TEXTE             marque un moment où tout marche
    \\  oublier CHEMIN           supprime toutes les copies d'un fichier ou d'un dossier
    \\      --oui                sans demander confirmation
    \\  etat                     résume ce qui est suivi, ce qui est écarté, et pourquoi
    \\      --app NOM            détaille une application
    \\      --tout               détaille tous les fichiers
    \\  aide, version
    \\
    \\DATE :
++ " " ++ dates.exemples ++ ",\n" ++
    \\ou « repere » pour le dernier repère.
    \\
    \\Règles personnelles, dans ~/.config/whodunnix/regles.conf :
    \\
    \\  ecarter discord
    \\  suivre  Code/User/*.json
    \\  ecarter dconf:/org/mate
    \\
    \\Un fichier sensible n'est suivi que si une règle donne son chemin exact.
    \\
;

pub const std_options: std.Options = .{ .log_level = .info };

const Commande = union(enum) {
    aide,
    version,
    etat: etat.Vue,
    balayer,
    veille,
    historique: Periode,
    paquets: Periode,
    changement: i64,
    essayer: Essayer,
    enquete: Enqueter,
    repere: []const u8,
    oublier: struct { chemin: []const u8, oui: bool = false },
    restaurer: struct { id: i64, oui: bool },
};

const Periode = struct {
    app: ?[]const u8 = null,
    depuis: ?[]const u8 = null,

    fn lire(args: []const []const u8) error{Usage}!Periode {
        var p: Periode = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 2) {
            if (i + 1 == args.len) return error.Usage;
            const champ = if (std.mem.eql(u8, args[i], "--app"))
                &p.app
            else if (std.mem.eql(u8, args[i], "--depuis"))
                &p.depuis
            else
                return error.Usage;
            champ.* = args[i + 1];
        }
        return p;
    }
};

const Enqueter = struct {
    app: ?[]const u8 = null,
    commande: []const []const u8 = &.{},
    depuis: ?[]const u8 = null,
    verdict: ?[]const u8 = null,
    approfondir: bool = false,
    reprendre: bool = false,
    reseau: bool = false,
    ecran_separe: bool = false,

    fn lire(args: []const []const u8) error{Usage}!Enqueter {
        if (args.len == 1 and std.mem.eql(u8, args[0], "--reprendre")) return .{ .reprendre = true };
        var e: Enqueter = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--")) {
                e.commande = args[i + 1 ..];
                if (e.commande.len == 0) return error.Usage;
                break;
            } else if (std.mem.eql(u8, arg, "--depuis") or std.mem.eql(u8, arg, "--test")) {
                i += 1;
                if (i == args.len) return error.Usage;
                if (arg[2] == 'd') e.depuis = args[i] else e.verdict = args[i];
            } else if (std.mem.eql(u8, arg, "--approfondir")) {
                e.approfondir = true;
            } else if (std.mem.eql(u8, arg, "--reseau")) {
                e.reseau = true;
            } else if (std.mem.eql(u8, arg, "--ecran-separe")) {
                e.ecran_separe = true;
            } else if (e.app == null and arg.len > 0 and arg[0] != '-') {
                e.app = arg;
            } else return error.Usage;
        }
        if (e.depuis == null) return error.Usage;
        // Un seul des deux, sauf avec --test, où le nom suffit à cibler les réglages.
        if (e.app != null and e.commande.len > 0) return error.Usage;
        if (e.app == null and e.commande.len == 0 and e.verdict == null) return error.Usage;
        return e;
    }
};

const Essayer = struct {
    app: ?[]const u8 = null,
    commande: []const []const u8 = &.{},
    date: ?[]const u8 = null,
    reseau: bool = false,
    ecran_separe: bool = false,

    fn lire(args: []const []const u8) error{Usage}!Essayer {
        var e: Essayer = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--")) {
                e.commande = args[i + 1 ..];
                break;
            } else if (std.mem.eql(u8, arg, "--reseau")) {
                e.reseau = true;
            } else if (std.mem.eql(u8, arg, "--ecran-separe")) {
                e.ecran_separe = true;
            } else if (std.mem.eql(u8, arg, "--date")) {
                i += 1;
                if (i == args.len) return error.Usage;
                e.date = args[i];
            } else if (e.app == null and arg.len > 0 and arg[0] != '-') {
                e.app = arg;
            } else return error.Usage;
        }
        if ((e.app == null) == (e.commande.len == 0)) return error.Usage;
        return e;
    }
};

fn lireCommande(args: []const []const u8) error{Usage}!Commande {
    if (args.len == 0) return .aide;
    const suite = args[1..];
    const nom = std.meta.stringToEnum(std.meta.Tag(Commande), args[0]) orelse return error.Usage;
    switch (nom) {
        inline .aide, .version, .balayer, .veille => |tag| return if (suite.len == 0) tag else error.Usage,
        .etat => {
            if (suite.len == 0) return .{ .etat = .general };
            if (suite.len == 1 and std.mem.eql(u8, suite[0], "--tout")) return .{ .etat = .tout };
            if (suite.len == 2 and std.mem.eql(u8, suite[0], "--app")) return .{ .etat = .{ .app = suite[1] } };
            return error.Usage;
        },
        .historique => {
            if (suite.len == 1) return .{
                .changement = try lireNumero(suite[0]),
            };
            return .{ .historique = try .lire(suite) };
        },
        .paquets => return .{ .paquets = try .lire(suite) },
        .essayer => return .{ .essayer = try .lire(suite) },
        .enquete => return .{ .enquete = try .lire(suite) },
        .repere => return if (suite.len == 1 and suite[0].len > 0) .{ .repere = suite[0] } else error.Usage,
        .restaurer => {
            if (suite.len == 0 or suite.len > 2) return error.Usage;
            if (suite.len == 2 and !std.mem.eql(u8, suite[1], "--oui")) return error.Usage;
            return .{ .restaurer = .{ .id = try lireNumero(suite[0]), .oui = suite.len == 2 } };
        },
        .oublier => {
            if (suite.len == 0 or suite.len > 2) return error.Usage;
            if (suite.len == 2 and !std.mem.eql(u8, suite[1], "--oui")) return error.Usage;
            return .{ .oublier = .{ .chemin = suite[0], .oui = suite.len == 2 } };
        },
        .changement => return error.Usage, // nom interne
    }
}

fn lireNumero(texte: []const u8) error{Usage}!i64 {
    return std.fmt.parseInt(u32, std.mem.trimStart(u8, texte, "#"), 10) catch error.Usage;
}

/// L'explication a déjà été affichée.
const Arret = error{Arret};

fn arreter(comptime message: []const u8, valeurs: anytype) Arret {
    std.debug.print(message ++ "\n", valeurs);
    return error.Arret;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len > 3 and std.mem.eql(u8, args[1], bac.commande_interieure)) {
        const dedans = try arena.alloc([]const u8, args.len - 2);
        for (args[2..], dedans) |arg, *d| d.* = arg;
        try bac.interieur(init.io, dedans);
        return 0;
    }

    const commande = lireCommande(args[@min(1, args.len)..]) catch {
        std.debug.print("Commande non reconnue. Essaie « whodunnix aide ».\n", .{});
        return 2;
    };

    var tampon: [4096]u8 = undefined;
    // Mode continu : `.init` écrit à partir du début et écraserait un fichier redirigé.
    var sortie_fichier: Io.File.Writer = .initStreaming(.stdout(), init.io, &tampon);
    var clavier: Clavier = .{};
    const contexte: Contexte = .{
        .arena = arena,
        .io = init.io,
        .env = init.environ_map,
        .sortie = &sortie_fichier.interface,
        .clavier = &clavier,
    };
    contexte.lancer(commande) catch |err| {
        contexte.sortie.flush() catch {};
        switch (err) {
            error.Arret => {},
            // Lecteur parti, comme dans `whodunnix historique | head` : rien d'anormal.
            error.WriteFailed => return if (sortie_fichier.err) |cause| (if (cause == error.BrokenPipe) 0 else cause) else err,
            error.DepotAbsent, error.HistoriqueVide => std.debug.print("Rien n'est encore enregistré. Lance d'abord « whodunnix balayer ».\n", .{}),
            error.DepotOccupe => std.debug.print("Un autre whodunnix est en train d'écrire. Réessaie dans un instant.\n", .{}),
            error.DepotTropRecent => std.debug.print("L'historique vient d'une version plus récente de whodunnix.\n", .{}),
            error.CopieAbimee => std.debug.print("Une copie enregistrée est abîmée : ce contenu n'est plus fiable.\n", .{}),
            else => return err,
        }
        return 1;
    };
    return 0;
}

const Contexte = struct {
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    sortie: *Io.Writer,
    clavier: *Clavier,

    fn lancer(c: Contexte, commande: Commande) !void {
        try c.executer(commande);
        try c.sortie.flush();
    }

    fn executer(c: Contexte, commande: Commande) !void {
        switch (commande) {
            .aide => try c.sortie.writeAll(aide),
            .version => try c.sortie.print("whodunnix {s}\n", .{options.version}),
            .etat => |vue| try c.montrerEtat(vue),
            .balayer => {
                var d = try c.ouvrirDepot(true);
                defer d.fermer();
                try c.balayer(&d);
            },
            .veille => try c.veiller(),
            .historique => |h| try c.montrerHistorique(h.app, h.depuis),
            .paquets => |p| try c.montrerPaquets(p),
            .changement => |id| {
                var d = try c.ouvrirDepot(false);
                defer d.fermer();
                const trouve = try d.trouver(c.arena, id) orelse return arreter("Aucun changement numéro {d}.", .{id});
                try historique.detailler(c.sortie, c.arena, c.io, &d, try c.dossierDepot(), trouve.avant, trouve.apres);
            },
            .essayer => |e| try c.essayer(e),
            .enquete => |e| try c.enqueter(e),
            .repere => |texte| {
                var d = try c.ouvrirDepot(true);
                defer d.fermer();
                // Le repère désigne l'état présent : il faut donc l'avoir enregistré.
                try c.balayer(&d);
                try d.marquer(texte);
                try c.sortie.writeAll("Repère posé.\n");
            },
            .oublier => |o| try c.oublier(o.chemin, o.oui),
            .restaurer => |r| {
                var d = try c.ouvrirDepot(false);
                defer d.fermer();
                try c.restaurerTous(&d, &.{r.id}, .complet, r.oui);
            },
        }
    }

    fn dossier(c: Contexte, variable: []const u8, defaut: []const u8) ![]const u8 {
        // La norme XDG demande d'ignorer un chemin relatif.
        if (c.env.get(variable)) |chemin| if (std.fs.path.isAbsolute(chemin)) return chemin;
        const maison = c.env.get("HOME") orelse return arreter("Dossier personnel introuvable : HOME n'est pas défini.", .{});
        return std.fs.path.join(c.arena, &.{ maison, defaut });
    }

    fn dossierDepot(c: Contexte) ![]const u8 {
        return std.fs.path.join(c.arena, &.{ try c.dossier("XDG_DATA_HOME", ".local/share"), "whodunnix" });
    }

    fn ouvrirDepot(c: Contexte, creer: bool) !depot.Depot {
        return depot.Depot.ouvrir(c.arena, c.io, try c.dossierDepot(), creer);
    }

    fn ouvrirReglages(c: Contexte) !struct { dir: Io.Dir, chemin: []const u8, regles: filtre.Regles } {
        const chemin = try c.dossier("XDG_CONFIG_HOME", ".config");
        const dir = Io.Dir.cwd().openDir(c.io, chemin, .{ .iterate = true }) catch |err|
            return arreter("Impossible d'ouvrir {s} : {t}", .{ chemin, err });
        errdefer dir.close(c.io);
        return .{
            .dir = dir,
            .chemin = try Io.Dir.cwd().realPathFileAlloc(c.io, chemin, c.arena),
            .regles = try c.chargerRegles(dir),
        };
    }

    /// `config` est un chemin complet.
    fn lecteurDconf(c: Contexte, config: []const u8) !dconf.Lecteur {
        const profil = try std.fs.path.join(c.arena, &.{ try c.dossierDepot(), depot.nom_profil });
        const present = if (Io.Dir.cwd().access(c.io, profil, .{})) |_| true else |_| false;
        return .{ .config = config, .env = c.env, .profil = if (present) profil else null };
    }

    fn balayer(c: Contexte, d: *depot.Depot) !void {
        const reglages = try c.ouvrirReglages();
        defer reglages.dir.close(c.io);
        const bilan = d.balayer(c.arena, .{
            .racine = reglages.dir,
            .chemin_racine = reglages.chemin,
            .regles = reglages.regles,
            .bureau = .{ .lecteur = try c.lecteurDconf(reglages.chemin) },
        }) catch |err| switch (err) {
            error.AutreRacine => return arreter("L'historique enregistré concerne un autre dossier que {s}.", .{reglages.chemin}),
            else => return err,
        };
        if (bilan.erreur_bureau) |err| {
            std.debug.print("Réglages du bureau non lus ({t}) : leur dernier état connu est conservé.\n", .{err});
        }
        if (bilan.premier) {
            try c.sortie.print("Copie de départ faite : {d} fichiers et {d} réglages du bureau.\n", .{ bilan.departs, bilan.departs_cles });
        } else if (bilan.departs_cles > 0) {
            try c.sortie.print("Le suivi de {d} réglages du bureau commence.\n", .{bilan.departs_cles});
        }
        if (!bilan.premier) try switch (bilan.changements) {
            0 => c.sortie.writeAll("Aucun changement.\n"),
            1 => c.sortie.writeAll("1 changement enregistré.\n"),
            else => |n| c.sortie.print("{d} changements enregistrés.\n", .{n}),
        };
        if (try d.purger(.{})) try c.sortie.writeAll("Les changements les plus anciens ont été retirés (limite : 90 jours ou 1 Go).\n");
    }

    /// La variable ne sert qu'aux tests.
    fn priseAuteurs(c: Contexte) []const u8 {
        return c.env.get("WHODUNNIX_AUTEURS") orelse auteurs.prise;
    }

    fn veiller(c: Contexte) !void {
        var d = try c.ouvrirDepot(true);
        defer d.fermer();
        const verrou = try d.verrouVeille() orelse return arreter("Une veille est déjà en cours.", .{});
        defer verrou.close(c.io);
        const reglages = try c.ouvrirReglages();
        defer reglages.dir.close(c.io);
        var v = try veille.Veille.init(
            std.heap.c_allocator,
            c.io,
            &d,
            reglages.dir,
            try c.arena.dupeSentinel(u8, reglages.chemin, 0),
            .{ .lecteur = try c.lecteurDconf(reglages.chemin) },
            .{},
        );
        defer v.deinit();
        var noms: auteurs.Auteurs = .{ .gpa = std.heap.c_allocator, .io = c.io, .env = c.env, .chemin_prise = c.priseAuteurs() };
        defer noms.deinit();
        v.auteurs = &noms;
        v.demarrer() catch |err| switch (err) {
            error.AutreRacine => return arreter("L'historique enregistré concerne un autre dossier que {s}.", .{reglages.chemin}),
            else => return err,
        };
        try v.boucler();
    }

    fn montrerEtat(c: Contexte, vue: etat.Vue) !void {
        const reglages = try c.ouvrirReglages();
        defer reglages.dir.close(c.io);
        var elements = try balayage.parcourir(c.arena, c.io, reglages.dir, reglages.regles);
        const suivre_cles = for (elements) |e| {
            if (e.raison == .dconf) break true;
        } else false;
        if (suivre_cles) {
            const lecteur = try c.lecteurDconf(reglages.chemin);
            if (lecteur.lire(c.arena, c.io)) |cles| {
                elements = try std.mem.concat(c.arena, balayage.Element, &.{ elements, try dconf.elements(c.arena, cles, reglages.regles) });
            } else |err| std.debug.print("Réglages du bureau non lus : {t}\n", .{err});
        }
        var ouvert: ?depot.Depot = c.ouvrirDepot(false) catch |err| switch (err) {
            error.DepotAbsent => null,
            else => return err,
        };
        defer if (ouvert) |*d| d.fermer();
        if (ouvert) |*d| depot.ecarterBavards(elements, try d.bavards(c.arena));
        try etat.afficher(c.sortie, c.arena, reglages.chemin, elements, vue);
        if (vue != .general) return;

        const d = if (ouvert) |*d| d else return c.sortie.writeAll("\nHistorique : rien d'enregistré pour l'instant.\n");
        const r = try d.resumer() orelse return;
        try c.sortie.writeAll("\nHistorique : depuis le ");
        try c.ecrireDate(r.debut_ns);
        try c.sortie.print(", {d} changements, {d:.1} Mo de copies\nDernier balayage complet : ", .{ r.changements, @as(f64, @floatFromInt(r.octets)) / 1e6 });
        try c.ecrireDate(r.dernier_ns);
        const verrou = try d.verrouVeille();
        if (verrou) |fichier| fichier.close(c.io);
        try c.sortie.print("\nVeille : {s}\n", .{if (verrou == null) "en cours" else "arrêtée"});
        try c.sortie.print("Programmes responsables : {s}\n", .{if (auteurs.serviceActif(c.priseAuteurs()))
            "identifiés pour les fichiers et le bureau"
        else
            "identifiés seulement pour le bureau (service whodunnix-auteurs absent)"});
    }

    fn lireDate(c: Contexte, d: *depot.Depot, texte: []const u8) !i64 {
        if (std.mem.eql(u8, texte, "repere")) {
            const reperes = try d.reperes(c.arena, 0);
            if (reperes.len == 0) return arreter("Aucun repère. Pose-en un avec « whodunnix repere \"tout va bien\" ».", .{});
            return reperes[reperes.len - 1].date_ns;
        }
        const maintenant: i64 = @intCast(Io.Timestamp.now(c.io, .real).nanoseconds);
        return dates.lire(texte, maintenant) orelse
            arreter("Date passée non comprise : « {s} ».\nExemples : {s}.", .{ texte, dates.exemples });
    }

    fn trouverApp(c: Contexte, nom: []const u8) !apps.App {
        return apps.trouver(c.arena, c.io, c.env, nom) catch |err| switch (err) {
            error.AppIntrouvable => arreter("Application introuvable : « {s} ».", .{nom}),
            error.AppFlatpak => arreter("« {s} » est une application Flatpak : elle range ses réglages ailleurs et ne peut pas encore être essayée.", .{nom}),
            error.AppSnap => arreter("« {s} » est une application Snap : elle range ses réglages ailleurs et ne peut pas encore être essayée.", .{nom}),
            else => err,
        };
    }

    fn creerBac(c: Contexte, reseau: bool, ecran_separe: bool) !bac.Bac {
        const config = try c.dossier("XDG_CONFIG_HOME", ".config");
        const maison = c.env.get("HOME") orelse return arreter("Dossier personnel introuvable : HOME n'est pas défini.", .{});
        bac.intercepterSignaux();
        return .creer(c.arena, c.io, .{
            .config = try Io.Dir.cwd().realPathFileAlloc(c.io, config, c.arena),
            .maison = try Io.Dir.cwd().realPathFileAlloc(c.io, maison, c.arena),
            .travail = c.env.get("XDG_RUNTIME_DIR") orelse try c.dossierDepot(),
            .env = c.env,
            .reseau = reseau,
            .ecran_separe = ecran_separe,
        });
    }

    fn enqueter(c: Contexte, e: Enqueter) !void {
        var d = try c.ouvrirDepot(false);
        defer d.fermer();
        const reglages = try c.ouvrirReglages();
        defer reglages.dir.close(c.io);

        var numero: ?i64 = null;
        const demande: conduite.Demande = if (e.reprendre) reprise: {
            const dossier_enquete = try d.enqueteEnCours(c.arena) orelse return arreter("Aucune enquête à reprendre.", .{});
            numero = dossier_enquete.id;
            break :reprise std.json.parseFromSliceLeaky(conduite.Demande, c.arena, dossier_enquete.demande, .{}) catch return error.JournalAbime;
        } else nouvelle: {
            const depuis = try c.lireDate(&d, e.depuis.?);
            // L'état présent doit être enregistré : c'est lui qui casse.
            _ = d.balayer(c.arena, .{
                .racine = reglages.dir,
                .chemin_racine = reglages.chemin,
                .regles = reglages.regles,
                .bureau = .{ .lecteur = try c.lecteurDconf(reglages.chemin) },
            }) catch |err| switch (err) {
                error.AutreRacine => return arreter("L'historique enregistré concerne un autre dossier que {s}.", .{reglages.chemin}),
                else => return err,
            };
            break :nouvelle .{
                .app = e.app,
                .commande = e.commande,
                .depuis_ns = depuis,
                .jusqu_ns = @intCast(Io.Timestamp.now(c.io, .real).nanoseconds),
                .reseau = e.reseau,
                .ecran_separe = e.ecran_separe,
                .approfondir = e.approfondir,
                .verdict = e.verdict,
            };
        };

        // Avec --test, l'application elle-même n'est pas lancée : son nom suffit.
        const app: ?apps.App = if (demande.commande.len > 0)
            .{ .nom = apps.nomDuProgramme(demande.commande), .argv = demande.commande }
        else if (demande.verdict == null)
            try c.trouverApp(demande.app.?)
        else if (demande.app) |nom|
            apps.trouver(c.arena, c.io, c.env, nom) catch null
        else
            null;

        var b = try c.creerBac(demande.reseau, demande.ecran_separe);
        defer b.detruire();
        const coupables = enquete.mener(.{
            .s = .{
                .arena = c.arena,
                .io = c.io,
                .d = &d,
                .bac = &b,
                .lecteur = try c.lecteurDconf(reglages.chemin),
                .regles = reglages.regles,
                .app = app,
            },
            .sortie = c.sortie,
            .clavier = c.clavier,
            .chemin_depot = try c.dossierDepot(),
        }, demande, numero) catch |err| switch (err) {
            error.AvantHistorique => return c.avantHistorique(&d),
            error.HistoriqueModifie => return arreter("L'historique a changé depuis : cette enquête ne peut plus être reprise. Lances-en une nouvelle.", .{}),
            error.TestIntrouvable => return arreter("La commande de test est introuvable dans le bac à sable.", .{}),
            error.BacEnEchec => return arreter("L'essai n'a pas pu démarrer.", .{}),
            error.BwrapAbsent, error.XephyrAbsent => |x| return manque(x),
            else => return err,
        };
        if (coupables.len == 0) return;
        if (demande.verdict == null) return c.restaurerTous(&d, coupables, .deja_montre, false);
        // Personne n'est forcément devant l'écran : on ne fait qu'indiquer la suite.
        try c.sortie.writeAll("Pour remettre l'ancienne version :");
        for (coupables, 0..) |id, i| try c.sortie.print("{s} whodunnix restaurer {d}", .{ if (i > 0) " puis" else "", id });
        try c.sortie.writeAll("\n");
    }

    fn restaurerTous(c: Contexte, d: *depot.Depot, ids: []const i64, affichage: restaurer.Affichage, oui: bool) !void {
        const reglages = try c.ouvrirReglages();
        defer reglages.dir.close(c.io);
        const socle: restaurer.Socle = .{
            .arena = c.arena,
            .io = c.io,
            .d = d,
            .racine = reglages.dir,
            .chemin_racine = reglages.chemin,
            .regles = reglages.regles,
            .lecteur = try c.lecteurDconf(reglages.chemin),
        };
        for (ids) |id| restaurer.annuler(socle, try c.dossierDepot(), c.sortie, c.clavier, id, affichage, oui) catch |err| switch (err) {
            error.ChangementInconnu => return arreter("Aucun changement numéro {d}.", .{id}),
            error.AutreRacine => return arreter("L'historique enregistré concerne un autre dossier que {s}.", .{reglages.chemin}),
            else => return arreter("{s}", .{restaurer.expliquer(err) orelse return err}),
        };
    }

    fn avantHistorique(c: Contexte, d: *depot.Depot) !void {
        try c.sortie.writeAll("L'historique ne commence que le ");
        try c.ecrireDate((try d.resumer()).?.debut_ns);
        try c.sortie.writeAll(".\n");
        return error.Arret;
    }

    fn manque(err: error{ BwrapAbsent, XephyrAbsent }) Arret {
        return switch (err) {
            error.BwrapAbsent => arreter("bubblewrap manque : sudo apt install bubblewrap", .{}),
            error.XephyrAbsent => arreter("Xephyr manque : sudo apt install xserver-xephyr", .{}),
        };
    }

    fn essayer(c: Contexte, e: Essayer) !void {
        const app: apps.App = if (e.app) |nom| try c.trouverApp(nom) else .{ .nom = e.commande[0], .argv = e.commande };
        var b = try c.creerBac(e.reseau, e.ecran_separe);
        defer b.detruire();

        if (e.date) |texte| {
            var d = try c.ouvrirDepot(false);
            defer d.fermer();
            const date = try c.lireDate(&d, texte);
            const etats = d.etatA(c.arena, date) catch |err| switch (err) {
                error.AvantHistorique => return c.avantHistorique(&d),
                else => return err,
            };
            const cles: ?[]const dconf.Cle = if ((try c.lecteurDconf(b.o.config)).lire(c.arena, c.io)) |actuelles|
                try d.clesA(c.arena, date, actuelles)
            else |err| sans_cles: {
                std.debug.print("Réglages du bureau non lus ({t}) : ils resteront ceux d'aujourd'hui.\n", .{err});
                break :sans_cles null;
            };
            try b.preparer(&d, etats, cles);
            try c.sortie.print("{s} : réglages du ", .{app.nom});
            try c.ecrireDate(date);
        } else try c.sortie.print("{s} : réglages actuels", .{app.nom});
        try c.sortie.writeAll(". Rien de ce que tu y feras ne sera gardé.\n");
        try c.sortie.flush();

        var essai = b.demarrer(app) catch |err| switch (err) {
            error.BwrapAbsent, error.XephyrAbsent => |x| return manque(x),
            else => return err,
        };
        const resultat = try essai.attendre();
        const reussi = resultat == .fini and resultat.fini == 0;
        if (e.commande.len > 0 or !reussi) try historique.ecrirePropreLignes(c.sortie, try b.sortie());
        switch (resultat) {
            .fini => |code| if (code != 0) return arreter("Terminé avec le code {d}.", .{code}),
            .plante => |signal| if (e.reseau and std.mem.find(u8, try b.sortie(), "SUID sandbox") != null) {
                return arreter("« {s} » a besoin de son propre bac à sable, impossible ici avec le réseau. Réessaie sans --reseau.", .{app.nom});
            } else return arreter("L'application a planté (signal {d}).", .{signal}),
            .interrompu => return arreter("Essai interrompu.", .{}),
            .introuvable => return arreter("Impossible de lancer « {s} ».", .{app.argv[0]}),
            .bac_en_echec => return arreter("Le bac à sable n'a pas pu démarrer.", .{}),
        }
    }

    fn lirePaquets(c: Contexte, depuis_ns: i64, app: ?[]const u8) ![]paquets.Evenement {
        const tous = try paquets.lire(c.arena, c.io, paquets.dossier_journaux, depuis_ns, std.math.maxInt(i64));
        const nom = app orelse return tous;
        var gardes: usize = 0;
        for (tous) |e| if (e.concerne(nom)) {
            tous[gardes] = e;
            gardes += 1;
        };
        return tous[0..gardes];
    }

    fn montrerPaquets(c: Contexte, p: Periode) !void {
        // Le journal des paquets existe même sans historique de réglages.
        var ouvert: ?depot.Depot = c.ouvrirDepot(false) catch |err| if (err == error.DepotAbsent) null else return err;
        defer if (ouvert) |*d| d.fermer();
        const bilan = if (ouvert) |*d| try d.resumer() else null;
        const depuis_ns = if (p.depuis) |texte|
            (if (ouvert) |*d| try c.lireDate(d, texte) else return error.DepotAbsent)
        else if (bilan) |r| r.debut_ns else 0;
        const liste = try c.lirePaquets(depuis_ns, p.app);
        if (liste.len == 0) return c.sortie.writeAll("Aucun paquet n'a changé sur cette période.\n");
        try paquets.lister(c.sortie, liste);
    }

    fn montrerHistorique(c: Contexte, app: ?[]const u8, depuis: ?[]const u8) !void {
        var d = try c.ouvrirDepot(false);
        defer d.fermer();
        const r = try d.resumer() orelse return error.HistoriqueVide;

        var depuis_ns = r.debut_ns;
        if (depuis) |texte| {
            depuis_ns = try c.lireDate(&d, texte);
        }
        if (depuis_ns < r.debut_ns) {
            try c.sortie.writeAll("L'historique ne commence que le ");
            try c.ecrireDate(r.debut_ns);
            try c.sortie.writeAll(".\n\n");
        }

        const liste = try d.changements(c.arena, depuis_ns, app);
        const evenements = try c.lirePaquets(@max(depuis_ns, r.debut_ns), app);
        try historique.lister(c.sortie, c.arena, &d, liste, try d.reperes(c.arena, depuis_ns), evenements);
        if (liste.len == 0) return c.sortie.writeAll("Aucun changement enregistré sur cette période.\n");
        try c.sortie.writeAll("\nLignes changées : whodunnix historique NUMÉRO\n");
    }

    fn oublier(c: Contexte, demande: []const u8, oui: bool) !void {
        var d = try c.ouvrirDepot(false);
        defer d.fermer();
        var chemin = std.mem.trimEnd(u8, demande, "/");
        // `whodunnix oublier ~/.config/app` : le terminal donne un chemin complet.
        const racine = try c.dossier("XDG_CONFIG_HOME", ".config");
        if (std.mem.cutPrefix(u8, chemin, racine)) |reste| {
            if (std.mem.startsWith(u8, reste, "/")) chemin = std.mem.trimStart(u8, reste, "/");
        }
        const nombre = if (chemin.len == 0) 0 else try d.compterVersions(chemin);
        if (nombre == 0) return arreter("Rien d'enregistré pour « {s} ». Donne un chemin relatif à ~/.config.", .{demande});

        if (!oui and !try c.clavier.confirmer(c.sortie, "Supprimer définitivement {d} version(s) de « {s} » ? Le fichier lui-même ne change pas.", .{ nombre, chemin })) {
            return c.sortie.writeAll("Rien n'a été supprimé.\n");
        }
        try d.oublier(chemin);
        try c.sortie.print("C'est oublié. Pour ne plus le suivre, ajoute « ecarter {s} » dans ~/.config/{s}.\n", .{ chemin, balayage.chemin_regles });
    }

    fn ecrireDate(c: Contexte, ns: i64) !void {
        try dates.ecrireJour(c.sortie, ns);
        try c.sortie.writeAll(" à ");
        try dates.ecrireHeure(c.sortie, ns);
    }

    fn chargerRegles(c: Contexte, dir: Io.Dir) !filtre.Regles {
        var ligne: usize = 0;
        return balayage.chargerRegles(c.arena, c.io, dir, &ligne) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.RegleInvalide => return arreter(
                "{s}, ligne {d} : règle non comprise.\nÉcris « suivre CHEMIN » ou « ecarter CHEMIN », avec un chemin relatif à ~/.config.",
                .{ balayage.chemin_regles, ligne },
            ),
            else => return arreter("Impossible de lire {s} : {t}", .{ balayage.chemin_regles, err }),
        };
    }
};

test {
    _ = depot;
    _ = filtre;
    _ = balayage;
    _ = etat;
    _ = dates;
    _ = dconf;
    _ = historique;
    _ = veille;
    _ = apps;
    _ = bac;
    _ = @import("recherche.zig");
    _ = enquete;
    _ = conduite;
    _ = restaurer;
    _ = paquets;
    _ = auteurs;
    _ = @import("programme.zig");
}

test "enquete : arguments" {
    const e = (try lireCommande(&.{ "enquete", "xed", "--depuis", "hier", "--test", "vrai" })).enquete;
    try std.testing.expectEqualStrings("hier", e.depuis.?);
    try std.testing.expectEqualStrings("vrai", e.verdict.?);
    try std.testing.expect((try lireCommande(&.{ "enquete", "--reprendre" })).enquete.reprendre);
    for ([_][]const []const u8{ &.{"enquete"}, &.{ "enquete", "xed" }, &.{ "enquete", "--depuis", "hier" }, &.{ "enquete", "xed", "--depuis" }, &.{ "enquete", "xed", "--reprendre" }, &.{ "enquete", "a", "--depuis", "b", "--", "c" } }) |args| {
        try std.testing.expectError(error.Usage, lireCommande(args));
    }
}

test "essayer : arguments" {
    const e = (try lireCommande(&.{ "essayer", "xed", "--date", "hier 18:00", "--reseau" })).essayer;
    try std.testing.expectEqualStrings("xed", e.app.?);
    try std.testing.expectEqualStrings("hier 18:00", e.date.?);
    try std.testing.expect(e.reseau and !e.ecran_separe);
    try std.testing.expectEqual(2, (try lireCommande(&.{ "essayer", "--", "sh", "--date" })).essayer.commande.len);
    for ([_][]const []const u8{ &.{"essayer"}, &.{ "essayer", "a", "--", "b" }, &.{ "essayer", "a", "--date" }, &.{ "essayer", "--x" }, &.{ "essayer", "--" }, &.{ "essayer", "a", "b" } }) |args| {
        try std.testing.expectError(error.Usage, lireCommande(args));
    }
}

test "lireCommande" {
    try std.testing.expectEqual(.aide, try lireCommande(&.{}));
    try std.testing.expectEqual(.veille, try lireCommande(&.{"veille"}));
    try std.testing.expectEqual(.balayer, try lireCommande(&.{"balayer"}));
    try std.testing.expectEqual(Commande{ .etat = .general }, try lireCommande(&.{"etat"}));
    try std.testing.expectEqualStrings("nemo", (try lireCommande(&.{ "etat", "--app", "nemo" })).etat.app);
    try std.testing.expectEqual(12, (try lireCommande(&.{ "historique", "#12" })).changement);
    const h = (try lireCommande(&.{ "historique", "--depuis", "hier 18:00", "--app", "nemo" })).historique;
    try std.testing.expectEqualStrings("hier 18:00", h.depuis.?);
    try std.testing.expectEqualStrings("nemo", h.app.?);
    try std.testing.expect(!(try lireCommande(&.{ "oublier", "a" })).oublier.oui);
    try std.testing.expect((try lireCommande(&.{ "oublier", "a", "--oui" })).oublier.oui);
    const x = (try lireCommande(&.{ "restaurer", "#7" })).restaurer;
    try std.testing.expect(x.id == 7 and !x.oui);
    for ([_][]const []const u8{ &.{"restaurer"}, &.{ "restaurer", "abc" }, &.{ "restaurer", "7", "8" } }) |args| try std.testing.expectError(error.Usage, lireCommande(args));
    for ([_][]const []const u8{
        &.{"zzz"},                                    &.{ "etat", "--app" },       &.{ "etat", "nemo" },     &.{ "aide", "x" },
        &.{"oublier"},                                &.{ "oublier", "a", "b" },   &.{"repere"},             &.{ "repere", "" },
        &.{"changement"},                             &.{ "historique", "--app" }, &.{ "historique", "-3" }, &.{ "balayer", "x" },
        &.{ "historique", "--app", "a", "--depuis" },
    }) |args| {
        errdefer std.debug.print("accepté à tort : {s}\n", .{args[0]});
        try std.testing.expectError(error.Usage, lireCommande(args));
    }
}
