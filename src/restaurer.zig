//! Remet la version d'avant un changement. C'est le seul endroit du programme
//! qui modifie les vrais réglages, et toujours un élément à la fois.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const depot = @import("depot.zig");
const dconf = @import("dconf.zig");
const balayage = @import("balayage.zig");
const filtre = @import("filtre.zig");
const historique = @import("historique.zig");
const Clavier = @import("clavier.zig").Clavier;

/// Ce qu'il faut pour réparer, sans rien supposer de l'affichage.
pub const Socle = struct {
    arena: Allocator,
    io: Io,
    d: *depot.Depot,
    /// Dossier de réglages, et son chemin complet.
    racine: Io.Dir,
    chemin_racine: []const u8,
    regles: filtre.Regles,
    lecteur: dconf.Lecteur,

    pub fn balayer(s: Socle) !void {
        const bilan = try s.d.balayer(s.arena, .{
            .racine = s.racine,
            .chemin_racine = s.chemin_racine,
            .regles = s.regles,
            .bureau = .{ .lecteur = s.lecteur },
        });
        if (bilan.erreur_bureau) |err| return err;
    }

    fn contenuActuel(s: Socle, chemin: []const u8) !depot.Contenu {
        const maintenant: i64 = @intCast(Io.Timestamp.now(s.io, .real).nanoseconds);
        for (try s.d.etatA(s.arena, maintenant)) |etat| if (std.mem.eql(u8, etat.chemin, chemin)) return etat.contenu;
        return .inconnu;
    }
};

/// Une réparation vérifiée, prête à être confirmée par l'utilisateur.
pub const Plan = struct {
    chemin: []const u8,
    actuel: depot.Contenu,
    cible: depot.Contenu,
    /// Changements plus récents du même élément, qui seront annulés aussi.
    suivants: usize,
    /// Programme ouvert qui risque de réécrire ce réglage.
    programme: ?[]const u8,

    pub fn estCle(p: Plan) bool {
        return std.mem.startsWith(u8, p.chemin, dconf.prefixe);
    }
};

/// Prépare l'annulation du changement `id`, sans rien modifier.
pub fn preparer(s: Socle, id: i64) !Plan {
    const trouve = try s.d.trouver(s.arena, id) orelse return error.ChangementInconnu;
    const chemin = trouve.apres.chemin;
    // L'état présent est enregistré d'abord : c'est ce qui permettra de revenir en arrière.
    try s.balayer();

    const cible: depot.Contenu = if (trouve.avant) |avant|
        try avant.contenu()
    else if (trouve.apres.type == .cree) .absent else .inconnu;
    if (cible == .inconnu) return error.VersionInconnue;
    const actuel = try s.contenuActuel(chemin);
    if (actuel == .inconnu) return error.ActuelInconnu;
    if (actuel.egal(cible)) return error.DejaEnPlace;

    // Rien n'est touché si l'une des deux versions ne peut pas être relue.
    for ([_]depot.Contenu{ actuel, cible }) |contenu| {
        if (contenu == .present) _ = try s.d.lireCopie(s.arena, contenu.present.empreinte);
    }
    var plan: Plan = .{ .chemin = chemin, .actuel = actuel, .cible = cible, .suivants = try s.d.changementsApres(id), .programme = null };
    if (!plan.estCle()) plan.programme = try programmeOuvert(s.arena, s.io, balayage.appDe(chemin));
    return plan;
}

/// Applique une réparation confirmée. Renvoie le numéro à restaurer pour revenir en arrière.
pub fn executer(s: Socle, plan: Plan) !i64 {
    // La réponse a pu prendre du temps : ce qui est remplacé doit être ce qui a été montré.
    try s.balayer();
    if (!(try s.contenuActuel(plan.chemin)).egal(plan.actuel)) return error.ChangeEntreTemps;

    if (plan.estCle()) {
        const valeur = if (plan.cible == .present) try s.d.lireCopie(s.arena, plan.cible.present.empreinte) else null;
        try dconf.ecrire(s.arena, s.io, s.lecteur, plan.chemin, valeur);
    } else try appliquer(s, plan.chemin, plan.cible);

    try s.balayer();
    if (!(try s.contenuActuel(plan.chemin)).egal(plan.cible)) return error.NonApplique;
    return (try s.d.dernierChangement(plan.chemin)).?;
}

/// Explication à montrer à l'utilisateur, ou `null` pour une erreur imprévue.
pub fn expliquer(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.DejaEnPlace => "Cette version est déjà en place.",
        error.VersionInconnue => "La version d'avant n'est pas connue : rien n'a été modifié.",
        error.ActuelInconnu => "La version actuelle n'est pas enregistrée (élément écarté ou illisible). La remplacer serait sans retour : rien n'a été modifié.",
        error.ChangeEntreTemps => "Ce réglage vient de changer : rien n'a été modifié. Recommence.",
        error.NonApplique => "L'ancienne version n'est pas restée en place. Une application l'a sans doute réécrite : ferme-la et recommence.",
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => "Écriture refusée : rien n'a été modifié.",
        error.DconfEnEchec, error.DconfAbsent => "dconf n'a pas pu modifier ce réglage du bureau.",
        error.CopieAbimee => "Une copie enregistrée est abîmée : rien n'a été modifié.",
        error.DepotOccupe => "Un autre whodunnix est en train d'écrire. Réessaie dans un instant.",
        else => null,
    };
}

pub const Affichage = enum {
    /// Montrer ce qui va changer.
    complet,
    /// Le changement vient d'être affiché : inutile de le répéter, sauf s'il y en a eu d'autres depuis.
    deja_montre,
};

/// Dans le terminal : annule le changement `id` après confirmation.
pub fn annuler(s: Socle, chemin_depot: []const u8, w: *Io.Writer, clavier: *Clavier, id: i64, affichage: Affichage, oui: bool) !void {
    const plan = preparer(s, id) catch |err| switch (err) {
        error.DejaEnPlace => return w.print("{s}\n", .{expliquer(err).?}),
        else => return err,
    };
    if (plan.suivants > 0) {
        try w.print("\nAttention : « {s} » a encore changé {d} fois depuis. Ces changements seront annulés aussi.\n", .{ plan.chemin, plan.suivants });
    }
    if (affichage == .complet or plan.suivants > 0) {
        try w.writeAll("\n");
        try historique.ecrirePropre(w, plan.chemin);
        try w.writeAll(switch (plan.cible) {
            .absent => " sera supprimé\n\n",
            else => if (plan.actuel == .absent) " sera recréé\n\n" else " sera modifié ainsi :\n\n",
        });
        try historique.comparer(w, s.arena, s.io, s.d, chemin_depot, versionDe(plan.actuel), versionDe(plan.cible));
    }
    if (plan.programme) |programme| {
        try w.print("\n« {s} » est ouvert. Ferme-le d'abord, sinon il risque de réécrire ce réglage.\n", .{programme});
    }
    if (!oui and !try clavier.confirmer(w, "\nRemettre l'ancienne version ?", .{})) {
        return w.writeAll("Rien n'a été modifié.\n");
    }
    const nouveau = try executer(s, plan);
    try w.print("C'est fait. Pour revenir en arrière : whodunnix restaurer {d}\n", .{nouveau});
    if (std.mem.eql(u8, balayage.appDe(plan.chemin), "cinnamon") and !plan.estCle()) {
        try w.writeAll("Si rien ne change à l'écran, redémarre Cinnamon : Alt+F2, puis r et Entrée.\n");
    }
}

fn versionDe(contenu: depot.Contenu) ?depot.Version {
    return if (contenu == .present) contenu.present else null;
}

/// Le fichier est remplacé d'un seul coup : une application qui le lit au même moment
/// voit l'ancien ou le nouveau, jamais un mélange.
fn appliquer(o: Socle, chemin: []const u8, cible: depot.Contenu) !void {
    const version = switch (cible) {
        .absent => return o.racine.deleteFile(o.io, chemin),
        .inconnu => unreachable,
        .present => |version| version,
    };
    const contenu = try o.d.lireCopie(o.arena, version.empreinte);
    if (std.fs.path.dirname(chemin)) |parent| try o.racine.createDirPath(o.io, parent);
    switch (version.genre) {
        .lien => try o.racine.symLinkAtomic(o.io, contenu, chemin, .{}),
        .fichier => {
            var fichier = try o.racine.createFileAtomic(o.io, chemin, .{ .permissions = .fromMode(0o600), .replace = true });
            defer fichier.deinit(o.io);
            try fichier.file.writeStreamingAll(o.io, contenu);
            try fichier.file.setPermissions(o.io, .fromMode(@intCast(version.droits)));
            try fichier.file.sync(o.io);
            try fichier.replace(o.io);
        },
        .cle => unreachable,
    }
}

/// Un programme de l'utilisateur qui porte le nom de cette application, s'il tourne.
fn programmeOuvert(arena: Allocator, io: Io, app: []const u8) !?[]const u8 {
    // Le bureau tourne toujours, et relit ses réglages.
    if (app.len == 0 or std.mem.eql(u8, app, "cinnamon")) return null;
    const nom = if (std.mem.eql(u8, app, "mozilla")) "firefox" else app;
    var proc = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return null;
    defer proc.close(io);
    var it = proc.iterate();
    while (it.next(io) catch null) |entree| {
        if (entree.name[0] < '0' or entree.name[0] > '9') continue;
        // /proc/N/exe n'est lisible que pour ses propres programmes.
        var chemin: [64]u8 = undefined;
        var tampon: [std.fs.max_path_bytes]u8 = undefined;
        const taille = proc.readLink(io, std.fmt.bufPrint(&chemin, "{s}/exe", .{entree.name}) catch continue, &tampon) catch continue;
        const comm = proc.readFile(io, std.fmt.bufPrint(&chemin, "{s}/comm", .{entree.name}) catch continue, tampon[taille..]) catch continue;
        for ([_][]const u8{ std.fs.path.basename(tampon[0..taille]), std.mem.trimEnd(u8, comm, "\n") }) |trouve| {
            if (std.ascii.eqlIgnoreCase(trouve, nom)) return try arena.dupe(u8, trouve);
        }
    }
    return null;
}
