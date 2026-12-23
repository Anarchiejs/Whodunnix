//! Une enquête qui tourne à part, pour ne jamais figer la fenêtre.
//!
//! Le fil de travail lance les essais et attend. Il ne touche à aucun élément de la
//! fenêtre : il lui envoie des messages, et elle lui répond par une simple valeur.

const std = @import("std");
const glib = @import("glib");
const noyau = @import("noyau");

const conduite = noyau.conduite;
const recherche = noyau.recherche;

pub const barres_max = 60;

pub const Choix = enum(u8) { aucun, marche, casse, inconnu, rouvrir, pause };

pub const Barre = enum(u8) { innocente, annulee, appliquee };

pub const Essai = struct {
    numero: usize,
    etape: std.meta.Tag(recherche.Etape),
    /// Essais encore nécessaires au plus, pendant la recherche.
    reste: usize,
    /// Pendant la recherche seulement.
    suspects: ?usize,
    /// Tous les changements annulés, ou seulement ceux de l'application.
    tout_annule: bool,
    barres: []const Barre,
};

pub const Fin = struct {
    demande: conduite.Demande,
    issue: conduite.Issue,
    a_annuler: []const i64,
    paquets: conduite.Paquets,
    ecartes: usize,
};

pub const Message = union(enum) {
    debut: conduite.Debut,
    essai: Essai,
    /// L'application vient d'être lancée : on peut répondre.
    ouverte,
    /// Elle s'est terminée avant la réponse.
    fermee: struct { plantage: ?u8 },
    fin: Fin,
    erreur: anyerror,
};

pub const Travail = struct {
    memoire: std.heap.ArenaAllocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    demande: conduite.Demande,
    numero: ?i64,
    choix: std.atomic.Value(Choix) = .init(.aucun),
    fil: ?std.Thread = null,
    app: noyau.apps.App = undefined,
    prioritaires: usize = 0,

    recevoir: *const fn (donnee: *anyopaque, t: *Travail, message: Message) void,
    donnee: *anyopaque,

    /// `demande` est copiée. Le résultat reste valable jusqu'à `liberer`.
    pub fn lancer(io: std.Io, env: *const std.process.Environ.Map, demande: conduite.Demande, numero: ?i64, donnee: *anyopaque, recevoir: *const fn (*anyopaque, *Travail, Message) void) !*Travail {
        const c = std.heap.c_allocator;
        const t = try c.create(Travail);
        errdefer c.destroy(t);
        t.* = .{ .memoire = .init(c), .io = io, .env = env, .demande = demande, .numero = numero, .donnee = donnee, .recevoir = recevoir };
        errdefer t.memoire.deinit();
        const arena = t.memoire.allocator();
        t.demande.app = try arena.dupe(u8, demande.app.?);
        t.demande.commande = &.{};
        t.demande.changements = try arena.dupe(i64, demande.changements);
        t.fil = try std.Thread.spawn(.{}, travailler, .{t});
        return t;
    }

    /// Demande une pause et attend que l'application essayée soit fermée.
    pub fn arreter(t: *Travail) void {
        t.choix.store(.pause, .seq_cst);
        if (t.fil) |fil| fil.join();
        t.fil = null;
    }

    pub fn liberer(t: *Travail) void {
        if (t.fil) |fil| fil.join();
        t.memoire.deinit();
        std.heap.c_allocator.destroy(t);
    }

    // ---- Fil de travail ----

    fn travailler(t: *Travail) void {
        t.conduire() catch |err| t.poster(.{ .erreur = err });
    }

    fn conduire(t: *Travail) !void {
        const arena = t.memoire.allocator();
        // Sa propre connexion : la fenêtre continue d'utiliser la sienne.
        var session: noyau.Session = try .ouvrir(arena, t.io, t.env);
        defer session.fermer();
        const reparation = try session.socle(arena);
        if (t.numero == null) {
            // L'état présent doit être enregistré : c'est lui qui casse.
            try reparation.balayer();
            t.demande.jusqu_ns = @intCast(std.Io.Timestamp.now(t.io, .real).nanoseconds);
        }
        t.app = try noyau.apps.trouver(arena, t.io, t.env, t.demande.app.?);
        var b = try session.creerBac(arena, t.demande.reseau, t.demande.ecran_separe);
        defer b.detruire();

        const socle: conduite.Socle = .{
            .arena = arena,
            .io = t.io,
            .d = &session.d,
            .bac = &b,
            .lecteur = reparation.lecteur,
            .regles = reparation.regles,
            .app = t.app,
        };
        const issue = try conduite.mener(socle, t.demande, t.numero, t);
        var fin: Fin = .{ .demande = t.demande, .issue = issue, .a_annuler = &.{}, .paquets = .{ .proches = &.{}, .tous = &.{} }, .ecartes = 0 };
        if (issue == .conclue) fin.a_annuler = try issue.conclue.aAnnuler(arena);
        if (issue == .rien or (issue == .conclue and issue.conclue.conclusion == .ailleurs)) {
            fin.paquets = try conduite.paquetsChanges(socle, t.demande);
            fin.ecartes = (try conduite.fichiersEcartes(socle, t.demande)).len;
        }
        t.poster(.{ .fin = fin });
    }

    pub fn commencer(t: *Travail, debut: conduite.Debut) !void {
        t.prioritaires = debut.prioritaires;
        t.poster(.{ .debut = debut });
    }

    pub fn annoncer(t: *Travail, e: conduite.Essai) !void {
        const n = e.applique.len;
        const barres = try t.memoire.allocator().alloc(Barre, @min(n, barres_max));
        @memset(barres, .innocente);
        const suspects: ?[]const usize = if (e.etape == .recherche) e.etape.recherche.suspects else null;
        for (e.applique, 0..) |applique, i| {
            // Pendant un contrôle, tout est encore suspect. Pour la vérification, seul ce qui est annulé l'est.
            const suspect = if (suspects) |liste|
                std.mem.findScalar(usize, liste, i) != null
            else switch (e.etape) {
                .controle_avant => !applique,
                .controle_apres => true,
                else => !applique,
            };
            if (!suspect) continue;
            const barre = &barres[i * barres.len / n];
            if (applique) barre.* = .appliquee else if (barre.* == .innocente) barre.* = .annulee;
        }
        t.poster(.{ .essai = .{
            .numero = e.numero,
            .etape = e.etape,
            .reste = if (e.etape == .recherche) e.etape.recherche.reste else 0,
            .suspects = if (suspects) |liste| liste.len else null,
            .tout_annule = std.mem.findScalar(bool, e.applique, true) == null,
            .barres = barres,
        } });
    }

    pub fn repondre(t: *Travail, b: *noyau.bac.Bac) !?recherche.Reponse {
        // Une réponse donnée pendant la préparation ne vaut pas pour cet essai, sauf une pause.
        if (t.choix.load(.seq_cst) == .pause) return error.Quitter;
        t.choix.store(.aucun, .seq_cst);
        var essai = try b.demarrer(t.app);
        var terminee = false;
        defer if (!terminee) essai.arreter();
        t.poster(.ouverte);
        while (true) {
            switch (t.choix.swap(.aucun, .seq_cst)) {
                .aucun => {},
                .marche => return .marche,
                .casse => return .casse,
                .inconnu => return .inconnu,
                .rouvrir => return null,
                .pause => return error.Quitter,
            }
            if (!terminee and !essai.vivant()) {
                terminee = true;
                switch (try essai.attendre()) {
                    .fini => t.poster(.{ .fermee = .{ .plantage = null } }),
                    .plante => |signal| t.poster(.{ .fermee = .{ .plantage = signal } }),
                    .interrompu => return error.Quitter,
                    .introuvable, .bac_en_echec => return error.BacEnEchec,
                }
            }
            try t.io.sleep(.fromMilliseconds(50), .awake);
        }
    }

    // ---- Vers la fenêtre ----

    const Courrier = struct { t: *Travail, message: Message };

    fn poster(t: *Travail, message: Message) void {
        const courrier = std.heap.c_allocator.create(Courrier) catch return;
        courrier.* = .{ .t = t, .message = message };
        // Seule fonction de GTK autorisée depuis un autre fil.
        _ = glib.idleAdd(&distribuer, courrier);
    }

    fn distribuer(donnee: ?*anyopaque) callconv(.c) c_int {
        const courrier: *Courrier = @ptrCast(@alignCast(donnee.?));
        const c = courrier.*;
        std.heap.c_allocator.destroy(courrier);
        c.t.recevoir(c.t.donnee, c.t, c.message);
        return 0;
    }
};
