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

pub const Outils = struct {
    arena: Allocator,
    io: Io,
    sortie: *Io.Writer,
    clavier: *Clavier,
    d: *depot.Depot,
    chemin_depot: []const u8,
    /// Dossier de réglages, et son chemin complet.
    racine: Io.Dir,
    chemin_racine: []const u8,
    regles: filtre.Regles,
    lecteur: dconf.Lecteur,
    /// Sans demander confirmation.
    oui: bool = false,

    fn balayer(o: Outils) !void {
        const bilan = try o.d.balayer(o.arena, .{
            .racine = o.racine,
            .chemin_racine = o.chemin_racine,
            .regles = o.regles,
            .bureau = .{ .lecteur = o.lecteur },
        });
        if (bilan.erreur_bureau) |err| return err;
    }

    fn contenuActuel(o: Outils, chemin: []const u8) !depot.Contenu {
        const maintenant: i64 = @intCast(Io.Timestamp.now(o.io, .real).nanoseconds);
        for (try o.d.etatA(o.arena, maintenant)) |etat| if (std.mem.eql(u8, etat.chemin, chemin)) return etat.contenu;
        return .inconnu;
    }
};

pub const Affichage = enum {
    /// Montrer ce qui va changer.
    complet,
    /// Le changement vient d'être affiché : inutile de le répéter, sauf s'il y en a eu d'autres depuis.
    deja_montre,
};

/// Annule le changement `id` : son élément reprend la version qu'il avait juste avant.
pub fn annuler(o: Outils, id: i64, affichage: Affichage) !void {
    const w = o.sortie;
    const trouve = try o.d.trouver(o.arena, id) orelse return error.ChangementInconnu;
    const chemin = trouve.apres.chemin;
    // L'état présent est enregistré d'abord : c'est ce qui permettra de revenir en arrière.
    try o.balayer();

    const cible: depot.Contenu = if (trouve.avant) |avant|
        try avant.contenu()
    else if (trouve.apres.type == .cree) .absent else .inconnu;
    if (cible == .inconnu) return error.VersionInconnue;
    const actuel = try o.contenuActuel(chemin);
    if (actuel == .inconnu) return error.ActuelInconnu;
    if (actuel.egal(cible)) return w.writeAll("Cette version est déjà en place.\n");

    // Rien n'est touché si l'une des deux versions ne peut pas être relue.
    for ([_]depot.Contenu{ actuel, cible }) |contenu| {
        if (contenu == .present) _ = try o.d.lireCopie(o.arena, contenu.present.empreinte);
    }

    const suivants = try o.d.changementsApres(id);
    if (suivants > 0) {
        try w.print("\nAttention : « {s} » a encore changé {d} fois depuis. Ces changements seront annulés aussi.\n", .{ chemin, suivants });
    }
    if (affichage == .complet or suivants > 0) {
        try w.writeAll("\n");
        try historique.ecrirePropre(w, chemin);
        try w.writeAll(switch (cible) {
            .absent => " sera supprimé\n\n",
            else => if (actuel == .absent) " sera recréé\n\n" else " sera modifié ainsi :\n\n",
        });
        try historique.comparer(w, o.arena, o.io, o.d, o.chemin_depot, versionDe(actuel), versionDe(cible));
    }

    const est_cle = std.mem.startsWith(u8, chemin, dconf.prefixe);
    if (!est_cle) if (try programmeOuvert(o.arena, o.io, balayage.appDe(chemin))) |programme| {
        try w.print("\n« {s} » est ouvert. Ferme-le d'abord, sinon il risque de réécrire ce réglage.\n", .{programme});
    };
    if (!o.oui and !try o.clavier.confirmer(w, "\nRemettre l'ancienne version ?", .{})) {
        return w.writeAll("Rien n'a été modifié.\n");
    }

    // La réponse a pu prendre du temps : ce qui est remplacé doit être ce qui a été montré.
    try o.balayer();
    if (!(try o.contenuActuel(chemin)).egal(actuel)) return error.ChangeEntreTemps;

    if (est_cle) {
        const valeur = if (cible == .present) try o.d.lireCopie(o.arena, cible.present.empreinte) else null;
        try dconf.ecrire(o.arena, o.io, o.lecteur, chemin, valeur);
    } else try appliquer(o, chemin, cible);

    try o.balayer();
    if (!(try o.contenuActuel(chemin)).egal(cible)) return error.NonApplique;
    const nouveau = (try o.d.dernierChangement(chemin)).?;
    try w.print("C'est fait. Pour revenir en arrière : whodunnix restaurer {d}\n", .{nouveau});
    if (std.mem.eql(u8, balayage.appDe(chemin), "cinnamon") and !est_cle) {
        try w.writeAll("Si rien ne change à l'écran, redémarre Cinnamon : Alt+F2, puis r et Entrée.\n");
    }
}

fn versionDe(contenu: depot.Contenu) ?depot.Version {
    return if (contenu == .present) contenu.present else null;
}

/// Le fichier est remplacé d'un seul coup : une application qui le lit au même moment
/// voit l'ancien ou le nouveau, jamais un mélange.
fn appliquer(o: Outils, chemin: []const u8, cible: depot.Contenu) !void {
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
