//! Suit les réglages en continu avec inotify.
//!
//! inotify signale les chemins touchés. Après un court calme, seuls ces chemins sont
//! relus. Un balayage complet, au démarrage puis de temps en temps, rattrape le reste.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const IN = linux.IN;
const Allocator = std.mem.Allocator;
const filtre = @import("filtre.zig");
const balayage = @import("balayage.zig");
const dconf = @import("dconf.zig");
const depot = @import("depot.zig");
const Auteurs = @import("auteurs.zig").Auteurs;

const log = std.log.scoped(.veille);

const masque = IN.CLOSE_WRITE | IN.MOVED_FROM | IN.MOVED_TO | IN.CREATE | IN.DELETE | IN.ATTRIB |
    IN.ONLYDIR | IN.DONT_FOLLOW | IN.EXCL_UNLINK;

pub const Reglage = struct {
    /// Une application doit rester calme ce temps avant d'être enregistrée.
    calme_ms: i64 = 2_000,
    /// Si elle ne se calme jamais, on enregistre quand même.
    attente_max_ms: i64 = 15_000,
    complet_ms: i64 = 30 * std.time.ms_per_min,
    /// Après une erreur, par exemple si le dépôt est occupé.
    nouvel_essai_ms: i64 = 5_000,
};

/// Les chemins touchés d'une même application, enregistrés ensemble.
const Lot = struct {
    /// Chemin → heure réelle du dernier signal.
    touches: std.StringArrayHashMapUnmanaged(i64) = .empty,
    premier_ms: i64,
    dernier_ms: i64,

    fn echeance(lot: Lot, r: Reglage) i64 {
        return @min(lot.dernier_ms + r.calme_ms, lot.premier_ms + r.attente_max_ms);
    }
};

pub const Veille = struct {
    gpa: Allocator,
    io: Io,
    d: *depot.Depot,
    racine: Io.Dir,
    chemin_racine: [:0]const u8,
    bureau: depot.Bureau,
    reglage: Reglage,
    /// Facultatif : dit quel programme est à l'origine d'un changement.
    auteurs: ?*Auteurs = null,

    fd: i32,
    chemins: std.AutoHashMapUnmanaged(i32, []const u8) = .empty,
    /// Partage ses clés avec `chemins`.
    numeros: std.StringHashMapUnmanaged(i32) = .empty,
    lots: std.StringArrayHashMapUnmanaged(Lot) = .empty,
    prochain_complet_ms: i64 = 0,
    limite_atteinte: bool = false,

    /// Règles, applications volumineuses et bavards : remplacés à chaque balayage complet.
    memoire: std.heap.ArenaAllocator,
    regles: filtre.Regles = .{},
    volumineuses: balayage.Apps = .empty,
    bavards: balayage.Apps = .empty,

    /// Compteurs, pour les tests et le journal.
    complets: usize = 0,
    changements: usize = 0,

    pub fn init(gpa: Allocator, io: Io, d: *depot.Depot, racine: Io.Dir, chemin_racine: [:0]const u8, bureau: depot.Bureau, reglage: Reglage) !Veille {
        const fd = linux.inotify_init1(IN.CLOEXEC | IN.NONBLOCK);
        if (linux.errno(fd) != .SUCCESS) return error.InotifyIndisponible;
        return .{
            .gpa = gpa,
            .io = io,
            .d = d,
            .racine = racine,
            .chemin_racine = chemin_racine,
            .bureau = bureau,
            .reglage = reglage,
            .fd = @intCast(fd),
            .memoire = .init(gpa),
        };
    }

    pub fn deinit(v: *Veille) void {
        _ = linux.close(v.fd);
        var it = v.chemins.valueIterator();
        while (it.next()) |chemin| v.gpa.free(chemin.*);
        v.chemins.deinit(v.gpa);
        v.numeros.deinit(v.gpa);
        v.viderLots();
        v.lots.deinit(v.gpa);
        v.memoire.deinit();
    }

    /// Surveille d'abord, balaie ensuite : ce qui change entre les deux n'échappe pas.
    pub fn demarrer(v: *Veille) !void {
        if (v.auteurs) |a| a.relier();
        try v.surveillerSous("");
        try v.balayerTout();
        log.info("{d} dossiers surveillés", .{v.chemins.count()});
    }

    pub fn boucler(v: *Veille) !void {
        while (true) try v.tour(std.math.maxInt(i32));
    }

    /// Attend un signal ou une échéance, au plus `max_ms`, puis traite ce qui est prêt.
    pub fn tour(v: *Veille, max_ms: i64) !void {
        var echeance = v.prochain_complet_ms;
        for (v.lots.values()) |lot| echeance = @min(echeance, lot.echeance(v.reglage));
        const attente = std.math.clamp(echeance - v.maintenantMs(), 0, max_ms);

        const autres: [2]i32 = if (v.auteurs) |a| a.descripteurs() else .{ -1, -1 };
        var attendus: [3]std.posix.pollfd = undefined;
        for (&attendus, [_]i32{ v.fd, autres[0], autres[1] }) |*attendu, fd| {
            attendu.* = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
        }
        if (try std.posix.poll(&attendus, @intCast(@min(attente, std.math.maxInt(i32)))) > 0) {
            if (attendus[0].revents != 0) try v.lireSignaux();
            if (attendus[1].revents != 0 or attendus[2].revents != 0) try v.auteurs.?.lire();
        }

        const t = v.maintenantMs();
        if (t >= v.prochain_complet_ms) return v.balayerTout();
        try v.balayerLots(t);
    }

    fn maintenantMs(v: *Veille) i64 {
        return Io.Timestamp.now(v.io, .awake).toMilliseconds();
    }

    fn lireSignaux(v: *Veille) !void {
        var tampon: [64 * 1024]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const lu = linux.read(v.fd, &tampon, tampon.len);
            switch (linux.errno(lu)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => return,
                else => return error.LectureInotify,
            }
            const heure: i64 = @intCast(Io.Timestamp.now(v.io, .real).nanoseconds);
            var i: usize = 0;
            while (i < lu) {
                const signal: *const linux.inotify_event = @ptrCast(@alignCast(&tampon[i]));
                i += @sizeOf(linux.inotify_event) + signal.len;
                try v.traiter(signal.wd, signal.mask, signal.getName() orelse "", heure);
            }
        }
    }

    fn traiter(v: *Veille, wd: i32, mask: u32, nom: []const u8, heure: i64) !void {
        if (mask & IN.Q_OVERFLOW != 0) {
            log.warn("signaux perdus, balayage complet", .{});
            v.prochain_complet_ms = 0;
            return;
        }
        if (mask & IN.IGNORED != 0) return v.oublierNumero(wd);
        const dossier = v.chemins.get(wd) orelse return; // surveillance déjà retirée
        if (nom.len == 0) {
            // Les droits du dossier principal ont changé. Pour les autres, le parent le signale aussi.
            if (dossier.len == 0) v.prochain_complet_ms = 0;
            return;
        }

        var tampon: [linux.PATH_MAX]u8 = undefined;
        const chemin = if (dossier.len == 0) nom else std.fmt.bufPrint(&tampon, "{s}/{s}", .{ dossier, nom }) catch return;

        if (mask & IN.ISDIR != 0) {
            if (mask & (IN.MOVED_FROM | IN.DELETE) != 0) v.retirerSous(chemin);
            if (mask & (IN.CREATE | IN.MOVED_TO | IN.ATTRIB) != 0) try v.surveillerSous(chemin);
        } else if (v.sansInteret(chemin, nom)) return;

        if (std.mem.eql(u8, chemin, balayage.chemin_regles) or std.mem.eql(u8, chemin, std.fs.path.dirname(balayage.chemin_regles).?)) {
            // Les règles décident de tout le reste. Un court délai laisse finir l'écriture.
            v.prochain_complet_ms = @min(v.prochain_complet_ms, v.maintenantMs() + v.reglage.calme_ms);
        }
        try v.toucher(chemin, heure);
    }

    /// Évite de relire sans cesse ce qui ne sera de toute façon pas suivi.
    fn sansInteret(v: *Veille, chemin: []const u8, nom: []const u8) bool {
        if (std.mem.startsWith(u8, chemin, dconf.chemin_base ++ ".")) return true;
        if (v.regles.trouver(chemin)) |regle| return regle.action == .ecarter;
        return filtre.raisonFichier(nom) != null or v.bavards.contains(chemin) or v.bavards.contains(balayage.appDe(chemin));
    }

    fn toucher(v: *Veille, chemin: []const u8, heure: i64) !void {
        const t = v.maintenantMs();
        const app = if (std.mem.findScalar(u8, chemin, '/')) |fin| chemin[0..fin] else chemin;
        const lot = try v.lots.getOrPut(v.gpa, app);
        if (!lot.found_existing) {
            errdefer v.lots.swapRemoveAt(lot.index);
            lot.key_ptr.* = try v.gpa.dupe(u8, app);
            lot.value_ptr.* = .{ .premier_ms = t, .dernier_ms = t };
        }
        lot.value_ptr.dernier_ms = t;
        const touche = try lot.value_ptr.touches.getOrPut(v.gpa, chemin);
        if (!touche.found_existing) {
            errdefer lot.value_ptr.touches.swapRemoveAt(touche.index);
            touche.key_ptr.* = try v.gpa.dupe(u8, chemin);
        }
        touche.value_ptr.* = heure;
    }

    fn viderLots(v: *Veille) void {
        while (v.lots.count() > 0) v.retirerLot(v.lots.count() - 1);
    }

    fn retirerLot(v: *Veille, i: usize) void {
        var lot = v.lots.values()[i];
        for (lot.touches.keys()) |chemin| v.gpa.free(chemin);
        lot.touches.deinit(v.gpa);
        const app = v.lots.keys()[i];
        v.lots.swapRemoveAt(i);
        v.gpa.free(app);
    }

    fn balayerLots(v: *Veille, t: i64) !void {
        var arena: std.heap.ArenaAllocator = .init(v.gpa);
        defer arena.deinit();
        var touches: std.ArrayList(depot.Touche) = .empty;
        for (v.lots.values()) |lot| {
            if (lot.echeance(v.reglage) > t) continue;
            for (lot.touches.keys(), lot.touches.values()) |chemin, date_ns| {
                try touches.append(arena.allocator(), .{ .chemin = chemin, .date_ns = date_ns });
            }
        }
        if (touches.items.len == 0) return;

        const bilan = v.d.balayer(arena.allocator(), .{
            .racine = v.racine,
            .chemin_racine = v.chemin_racine,
            .regles = v.regles,
            .bureau = v.bureau,
            .auteurs = v.auteurs,
            .portee = .{ .partie = .{ .touches = touches.items, .volumineuses = v.volumineuses } },
        }) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            error.TropLarge => {
                v.prochain_complet_ms = 0;
                return;
            },
            else => {
                // Les lots restent en place. Le balayage complet les reprendra.
                log.warn("enregistrement reporté : {t}", .{err});
                v.prochain_complet_ms = t + v.reglage.nouvel_essai_ms;
                for (v.lots.values()) |*lot| {
                    lot.premier_ms = t + v.reglage.nouvel_essai_ms;
                    lot.dernier_ms = lot.premier_ms;
                }
                return;
            },
        };
        var i = v.lots.count();
        while (i > 0) {
            i -= 1;
            if (v.lots.values()[i].echeance(v.reglage) <= t) v.retirerLot(i);
        }
        try v.apresBalayage(bilan);
    }

    fn balayerTout(v: *Veille) !void {
        var arena: std.heap.ArenaAllocator = .init(v.gpa);
        defer arena.deinit();
        // Le service a pu être installé ou relancé depuis.
        if (v.auteurs) |a| a.relier();
        v.rechargerMemoire() catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => log.warn("règles illisibles ({t}), les précédentes restent en vigueur", .{err}),
        };
        const bilan = v.d.balayer(arena.allocator(), .{
            .racine = v.racine,
            .chemin_racine = v.chemin_racine,
            .regles = v.regles,
            .bureau = v.bureau,
            .auteurs = v.auteurs,
        }) catch |err| switch (err) {
            // Rien ne s'arrangerait en réessayant.
            error.OutOfMemory, error.Canceled, error.AutreRacine => return err,
            else => {
                log.warn("balayage reporté : {t}", .{err});
                v.prochain_complet_ms = v.maintenantMs() + v.reglage.nouvel_essai_ms;
                return;
            },
        };
        v.viderLots();
        v.complets += 1;
        v.prochain_complet_ms = v.maintenantMs() + v.reglage.complet_ms;

        const memoire = v.memoire.allocator();
        v.volumineuses = .empty;
        var it = bilan.recensement.volumineuses.keyIterator();
        while (it.next()) |app| try v.volumineuses.put(memoire, try memoire.dupe(u8, app.*), {});
        try v.synchroniser(arena.allocator(), bilan.recensement.dossiers);
        _ = v.d.purger(.{}) catch |err| log.warn("ménage reporté : {t}", .{err});
        try v.apresBalayage(bilan);
    }

    fn apresBalayage(v: *Veille, bilan: depot.Bilan) !void {
        v.changements += bilan.changements;
        if (bilan.erreur_bureau) |err| log.warn("réglages du bureau non lus : {t}", .{err});
        if (bilan.changements == 0) return;
        const nouveaux = v.d.reperer() catch |err| {
            log.warn("contrôle des bavards reporté : {t}", .{err});
            return;
        };
        if (nouveaux > 0) {
            log.info("{d} élément(s) mis de côté, voir « whodunnix etat »", .{nouveaux});
            v.prochain_complet_ms = 0;
        }
    }

    /// Les nouvelles règles ne remplacent les anciennes que si elles sont lisibles.
    fn rechargerMemoire(v: *Veille) !void {
        var neuve: std.heap.ArenaAllocator = .init(v.gpa);
        errdefer neuve.deinit();
        var ligne: usize = 0;
        const regles = try balayage.chargerRegles(neuve.allocator(), v.io, v.racine, &ligne);
        const bavards = try v.d.bavards(neuve.allocator());
        v.memoire.deinit();
        v.memoire = neuve;
        v.regles = regles;
        v.bavards = bavards;
        v.volumineuses = .empty;
    }

    /// Aligne les surveillances sur les dossiers réellement utiles.
    fn synchroniser(v: *Veille, arena: Allocator, dossiers: []const []const u8) !void {
        var utiles: balayage.Apps = .empty;
        for (dossiers) |dossier| {
            if (balayage.meriteVeille(v.regles, v.volumineuses, dossier)) try utiles.put(arena, dossier, {});
        }
        var a_retirer: std.ArrayList(i32) = .empty;
        var it = v.chemins.iterator();
        while (it.next()) |e| {
            if (!utiles.contains(e.value_ptr.*)) try a_retirer.append(arena, e.key_ptr.*);
        }
        for (a_retirer.items) |wd| v.retirer(wd);

        const heure: i64 = @intCast(Io.Timestamp.now(v.io, .real).nanoseconds);
        var it2 = utiles.keyIterator();
        while (it2.next()) |dossier| {
            if (v.numeros.contains(dossier.*)) continue;
            // Surveillé seulement maintenant : il a pu changer depuis le balayage.
            if (try v.surveiller(dossier.*) and dossier.len > 0) try v.toucher(dossier.*, heure);
        }
    }

    /// Surveille ce dossier puis ses sous-dossiers, toujours avant de lire leur contenu.
    fn surveillerSous(v: *Veille, dossier: []const u8) Allocator.Error!void {
        if (!balayage.meriteVeille(v.regles, v.volumineuses, dossier)) return;
        if (!try v.surveiller(dossier)) return;
        var dir = (if (dossier.len == 0)
            v.racine.openDir(v.io, ".", .{ .iterate = true })
        else
            v.racine.openDir(v.io, dossier, .{ .iterate = true, .follow_symlinks = false })) catch return;
        defer dir.close(v.io);
        var it = dir.iterate();
        while (it.next(v.io) catch null) |entree| {
            if (entree.kind != .directory) continue;
            const chemin = if (dossier.len == 0)
                try v.gpa.dupe(u8, entree.name)
            else
                try std.fmt.allocPrint(v.gpa, "{s}/{s}", .{ dossier, entree.name });
            defer v.gpa.free(chemin);
            try v.surveillerSous(chemin);
        }
    }

    /// `false` si le dossier n'est pas surveillable.
    fn surveiller(v: *Veille, dossier: []const u8) Allocator.Error!bool {
        const complet = try std.fs.path.joinZ(v.gpa, &.{ v.chemin_racine, dossier });
        defer v.gpa.free(complet);
        const resultat = linux.inotify_add_watch(v.fd, complet, masque);
        switch (linux.errno(resultat)) {
            .SUCCESS => {},
            .NOSPC => {
                if (!v.limite_atteinte) log.warn("trop de dossiers pour inotify : certains ne seront vus qu'au balayage complet", .{});
                v.limite_atteinte = true;
                return false;
            },
            else => return false, // disparu ou illisible : le balayage en jugera
        }
        const wd: i32 = @intCast(resultat);
        if (v.chemins.get(wd)) |connu| {
            if (std.mem.eql(u8, connu, dossier)) return true;
            v.oublierNumero(wd); // même dossier, déplacé
        }
        // Un autre dossier a pris la place d'un ancien.
        if (v.numeros.get(dossier)) |ancien| v.retirer(ancien);

        const copie = try v.gpa.dupe(u8, dossier);
        errdefer v.gpa.free(copie);
        try v.chemins.ensureUnusedCapacity(v.gpa, 1);
        try v.numeros.put(v.gpa, copie, wd);
        v.chemins.putAssumeCapacity(wd, copie);
        return true;
    }

    fn retirerSous(v: *Veille, dossier: []const u8) void {
        // La table change à chaque retrait : on recommence jusqu'à ne plus rien trouver.
        while (true) {
            const wd = cherche: {
                var it = v.chemins.iterator();
                while (it.next()) |e| {
                    if (depot.contient(dossier, e.value_ptr.*)) break :cherche e.key_ptr.*;
                }
                return;
            };
            v.retirer(wd);
        }
    }

    fn retirer(v: *Veille, wd: i32) void {
        _ = linux.inotify_rm_watch(v.fd, wd);
        v.oublierNumero(wd);
    }

    fn oublierNumero(v: *Veille, wd: i32) void {
        const e = v.chemins.fetchRemove(wd) orelse return;
        _ = v.numeros.remove(e.value);
        v.gpa.free(e.value);
    }
};

test {
    _ = @import("veille_test.zig");
}
