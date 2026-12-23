//! Remise d'une ancienne version : confirmation, exécution et retour en arrière.
//! Partagée par tous les écrans.

const std = @import("std");
const adw = @import("adw");
const gtk = @import("gtk");
const noyau = @import("noyau");
const comparaison = @import("comparaison.zig");
const o = @import("outils.zig");

const restaurer = noyau.restaurer;

pub const Evenement = enum { reparee, annulee };

/// Appelée une fois la réparation faite ou défaite.
pub const Suite = struct {
    donnee: *anyopaque,
    fonction: *const fn (donnee: *anyopaque, evenement: Evenement) void,
};

pub const Reparation = struct {
    session: *noyau.Session,
    fenetre: *adw.ApplicationWindow,
    toasts: *adw.ToastOverlay,
    memoire: std.heap.ArenaAllocator,
    plan: ?restaurer.Plan = null,
    suite: ?Suite = null,
    /// Changement à annuler pour défaire la dernière réparation.
    retour: i64 = 0,

    pub fn init(session: *noyau.Session, fenetre: *adw.ApplicationWindow, toasts: *adw.ToastOverlay) Reparation {
        return .{ .session = session, .fenetre = fenetre, .toasts = toasts, .memoire = .init(std.heap.c_allocator) };
    }

    /// Une seule notification à la fois : une ancienne cacherait « Revenir en arrière ».
    pub fn notifier(r: *Reparation, toast: *adw.Toast) void {
        r.toasts.dismissAll();
        r.toasts.addToast(toast);
    }

    pub fn signaler(r: *Reparation, err: anyerror) void {
        var tampon: [256]u8 = undefined;
        const explication = restaurer.expliquer(err) orelse switch (err) {
            error.RegleInvalide => "Une ligne de regles.conf n'est pas comprise. Lance « whodunnix etat » pour savoir laquelle.",
            else => std.fmt.bufPrint(&tampon, "Erreur inattendue : {t}", .{err}) catch "Erreur inattendue",
        };
        const texte = o.texteZ(std.heap.c_allocator, "{s}", .{explication}) catch return;
        defer std.heap.c_allocator.free(texte);
        const toast = adw.Toast.new(texte.ptr);
        toast.setUseMarkup(0);
        toast.setTimeout(8);
        r.notifier(toast);
    }

    /// Prépare l'annulation du changement `id` et demande confirmation.
    pub fn proposer(r: *Reparation, id: i64, suite: Suite) void {
        r.essayerProposer(id, suite) catch |err| r.signaler(err);
    }

    fn essayerProposer(r: *Reparation, id: i64, suite: Suite) !void {
        r.plan = null;
        _ = r.memoire.reset(.free_all);
        const arena = r.memoire.allocator();
        const plan = try restaurer.preparer(try r.session.socle(arena), id);
        r.plan = plan;
        r.suite = suite;

        var w: std.Io.Writer.Allocating = .init(arena);
        try w.writer.print("« {s} » {s}.", .{ try comparaison.nommer(arena, plan.chemin), switch (plan.cible) {
            .absent => @as([]const u8, if (plan.estCle()) "reprendra sa valeur par défaut" else "sera supprimé"),
            else => if (plan.actuel == .absent) "sera recréé" else "reprendra sa version d’avant",
        } });
        if (plan.suivants > 0) try w.writer.print("\n\nIl a encore changé {d} fois depuis : ces changements seront annulés aussi.", .{plan.suivants});
        if (plan.programme) |p| try w.writer.print("\n\n« {s} » est ouvert. Ferme-le d’abord, sinon il risque de réécrire ce réglage.", .{p});
        try w.writer.writeAll("\n\nTu pourras revenir en arrière.");

        const dialogue = adw.AlertDialog.new("Remettre l’ancienne version ?", null);
        dialogue.setBody((try arena.dupeSentinel(u8, w.written(), 0)).ptr);
        dialogue.addResponse("non", "Annuler");
        dialogue.addResponse("oui", "Remettre");
        dialogue.setResponseAppearance("oui", .suggested);
        // Entrée ou Échap ne modifient rien : il faut choisir « Remettre ».
        dialogue.setDefaultResponse("non");
        dialogue.setCloseResponse("non");
        _ = adw.AlertDialog.signals.response.connect(dialogue, *Reparation, &surConfirmation, r, .{});
        dialogue.as(adw.Dialog).present(r.fenetre.as(gtk.Widget));
    }

    fn surConfirmation(_: *adw.AlertDialog, reponse: [*:0]u8, r: *Reparation) callconv(.c) void {
        const plan = r.plan orelse return;
        r.plan = null;
        if (!std.mem.eql(u8, std.mem.span(reponse), "oui")) return;
        r.executer(plan) catch |err| r.signaler(err);
    }

    fn executer(r: *Reparation, plan: restaurer.Plan) !void {
        r.retour = try restaurer.executer(try r.session.socle(r.memoire.allocator()), plan);
        const toast = adw.Toast.new("Ancienne version remise");
        toast.setButtonLabel("Revenir en arrière");
        toast.setTimeout(12);
        _ = adw.Toast.signals.button_clicked.connect(toast, *Reparation, &surRetour, r, .{});
        r.notifier(toast);
        if (r.suite) |s| s.fonction(s.donnee, .reparee);
    }

    fn surRetour(_: *adw.Toast, r: *Reparation) callconv(.c) void {
        r.defaire();
    }

    /// Annule la dernière réparation.
    pub fn defaire(r: *Reparation) void {
        r.essayerDefaire() catch |err| r.signaler(err);
    }

    fn essayerDefaire(r: *Reparation) !void {
        var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
        defer arena.deinit();
        const socle = try r.session.socle(arena.allocator());
        _ = try restaurer.executer(socle, try restaurer.preparer(socle, r.retour));
        r.notifier(adw.Toast.new("Réparation annulée"));
        if (r.suite) |s| s.fonction(s.donnee, .annulee);
    }
};
