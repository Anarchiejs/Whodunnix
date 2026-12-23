//! Fenêtre de Whodunnix.

const std = @import("std");
const adw = @import("adw");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gio = @import("gio");
const noyau = @import("noyau");
const Historique = @import("historique.zig").Historique;
const Enquete = @import("enquete.zig").Enquete;
const Reparation = @import("reparation.zig").Reparation;
const outils = @import("outils.zig");

// Le volet central suit la couleur de la fenêtre : beaucoup de thèmes ne le prévoient pas.
const css =
    \\:root { --secondary-sidebar-bg-color: var(--window-bg-color); --secondary-sidebar-backdrop-color: var(--window-bg-color); }
    \\.valeur { padding: 14px 16px; border-radius: 12px; background: var(--card-bg-color); }
    \\.apres { background: color-mix(in srgb, var(--accent-bg-color) 28%, transparent); }
    \\.lignes { padding: 10px 0; border-radius: 12px; background: var(--card-bg-color); }
    \\.lignes > label { padding: 2px 16px; }
    \\.moins { background: color-mix(in srgb, #e8883a 24%, transparent); }
    \\.plus { background: color-mix(in srgb, #3f8fe0 28%, transparent); }
    \\row.combo popover listview { min-width: 340px; }
    \\.question { font-size: 30px; font-weight: 800; }
    \\.barre { min-height: 14px; border-radius: 5px; transition: min-height 250ms ease, background-color 250ms ease; }
    \\.pastille { min-width: 12px; min-height: 18px; border-radius: 4px; }
    \\.pastille.innocente { min-height: 8px; }
    \\.innocente { background-color: color-mix(in srgb, currentColor 18%, transparent); }
    \\.barre.annulee, .barre.appliquee { min-height: 56px; }
    \\.annulee { background-color: color-mix(in srgb, var(--accent-bg-color) 34%, transparent); }
    \\.appliquee { background-color: var(--accent-bg-color); }
    \\.grand { border-radius: 18px; font-size: 18px; font-weight: 700; }
    \\.oui { background: color-mix(in srgb, #3f8fe0 32%, transparent); }
    \\.non { background: color-mix(in srgb, #e8883a 32%, transparent); }
    \\scrolledwindow.redessin { background: color-mix(in srgb, var(--window-bg-color) 99.8%, var(--window-fg-color)); }
    \\row.choisie { background: color-mix(in srgb, var(--accent-bg-color) 28%, transparent); }
;

const Appli = struct {
    session: *noyau.Session,
    historique: Historique = undefined,
    enquete: Enquete = undefined,
    reparation: Reparation = undefined,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    // Relancé dans le bac à sable pour surveiller l'application essayée, sans aucune fenêtre.
    const args = try init.minimal.args.toSlice(arena);
    if (args.len > 3 and std.mem.eql(u8, args[1], noyau.bac.commande_interieure)) {
        const dedans = try arena.alloc([]const u8, args.len - 2);
        for (args[2..], dedans) |arg, *d| d.* = arg;
        try noyau.bac.interieur(init.io, dedans);
        return 0;
    }

    // Une session absente n'empêche pas la fenêtre de s'ouvrir : elle explique quoi faire.
    var session: ?noyau.Session = noyau.Session.ouvrir(arena, init.io, init.environ_map) catch |err| absent: {
        std.debug.print("whodunnix-fenetre : {t}\n", .{err});
        break :absent null;
    };
    defer if (session) |*s| s.fermer();

    const app = adw.Application.new("io.github.whodunnix.Whodunnix", .{});
    defer app.unref();
    var appli: Appli = undefined;
    if (session) |*s| {
        appli = .{ .session = s };
        _ = gio.Application.signals.activate.connect(app, *Appli, &activer, &appli, .{});
    } else _ = gio.Application.signals.activate.connect(app, ?*anyopaque, &sansHistorique, null, .{});
    return @intCast(app.as(gio.Application).run(0, null));
}

fn chargerStyle() void {
    const style = gtk.CssProvider.new();
    defer style.unref();
    style.loadFromString(css);
    gtk.StyleContext.addProviderForDisplay(gdk.Display.getDefault().?, style.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_USER + 1);
}

fn nouvelleFenetre(app: *adw.Application) *adw.ApplicationWindow {
    const f = adw.ApplicationWindow.new(app.as(gtk.Application));
    f.as(gtk.Window).setTitle("Whodunnix");
    f.as(gtk.Window).setIconName("io.github.whodunnix.Whodunnix");
    f.as(gtk.Window).setDefaultSize(1240, 800);
    f.as(gtk.Widget).setSizeRequest(360, 480);
    return f;
}

fn sansHistorique(app: *adw.Application, _: ?*anyopaque) callconv(.c) void {
    const f = nouvelleFenetre(app);
    const vue = adw.ToolbarView.new();
    vue.addTopBar(adw.HeaderBar.new().as(gtk.Widget));
    vue.setContent(outils.pageVide("document-open-recent-symbolic", "Rien n’est encore enregistré", "Lance « whodunnix balayer » dans un terminal, puis rouvre cette fenêtre.").as(gtk.Widget));
    f.setContent(vue.as(gtk.Widget));
    f.as(gtk.Window).present();
}

fn activer(app: *adw.Application, a: *Appli) callconv(.c) void {
    // Relancer l'application ramène la fenêtre déjà ouverte.
    if (app.as(gtk.Application).getActiveWindow()) |f| return f.present();
    construire(app, a) catch |err| std.debug.print("whodunnix-fenetre : {t}\n", .{err});
}

/// Une application essayée ne doit pas survivre à la fenêtre.
fn surFermeture(_: *adw.ApplicationWindow, a: *Appli) callconv(.c) c_int {
    a.enquete.arreter();
    return 0;
}

fn construire(app: *adw.Application, a: *Appli) !void {
    chargerStyle();
    const f = nouvelleFenetre(app);

    const pages = gtk.Stack.new();
    const separation = adw.NavigationSplitView.new();
    const etroit = adw.Breakpoint.new(adw.BreakpointCondition.parse("max-width: 640sp"));
    outils.replierAu(etroit, separation);

    const toasts = adw.ToastOverlay.new();
    a.reparation = .init(a.session, f, toasts);
    try a.historique.construire(a.session, &a.reparation, f);
    _ = pages.addNamed(a.historique.racine.as(gtk.Widget), "historique");

    try a.enquete.construire(a.session, &a.reparation);
    _ = pages.addNamed(a.enquete.racine.as(gtk.Widget), "enquete");
    _ = gtk.Window.signals.close_request.connect(f, *Appli, &surFermeture, a, .{});

    const nav = gtk.ListBox.new();
    nav.as(gtk.Widget).addCssClass("navigation-sidebar");
    for ([_][3][:0]const u8{
        .{ "historique", "Historique", "document-open-recent-symbolic" },
        .{ "enquete", "Enquête", "system-search-symbolic" },
    }) |e| {
        const ligne = outils.boite(.horizontal, 12, 6);
        ligne.append(gtk.Image.newFromIconName(e[2].ptr).as(gtk.Widget));
        ligne.append(outils.etiquette(e[1], &.{}).as(gtk.Widget));
        const rangee = gtk.ListBoxRow.new();
        rangee.setChild(ligne.as(gtk.Widget));
        rangee.as(gtk.Widget).setName(e[0].ptr);
        nav.append(rangee.as(gtk.Widget));
    }
    const lien = struct {
        var piles: struct { pages: *gtk.Stack, separation: *adw.NavigationSplitView } = undefined;
        fn choisir(_: *gtk.ListBox, rangee: *gtk.ListBoxRow, _: ?*anyopaque) callconv(.c) void {
            piles.pages.setVisibleChildName(rangee.as(gtk.Widget).getName());
            piles.separation.setShowContent(1);
        }
    };
    lien.piles = .{ .pages = pages, .separation = separation };
    _ = gtk.ListBox.signals.row_activated.connect(nav, ?*anyopaque, &lien.choisir, null, .{});

    const vue_nav = adw.ToolbarView.new();
    vue_nav.addTopBar(adw.HeaderBar.new().as(gtk.Widget));
    vue_nav.setContent(nav.as(gtk.Widget));
    vue_nav.addBottomBar(a.historique.pied.as(gtk.Widget));

    separation.setSidebar(adw.NavigationPage.new(vue_nav.as(gtk.Widget), "Whodunnix"));
    separation.setContent(adw.NavigationPage.new(pages.as(gtk.Widget), "Historique"));
    separation.setMaxSidebarWidth(230);
    separation.setShowContent(1);
    toasts.setChild(separation.as(gtk.Widget));
    f.setContent(toasts.as(gtk.Widget));

    // Du plus large au plus étroit : la dernière condition remplie l'emporte.
    const moyen = adw.Breakpoint.new(adw.BreakpointCondition.parse("max-width: 980sp"));
    outils.replierAu(moyen, a.historique.racine);
    outils.replierAu(etroit, a.historique.racine);
    f.addBreakpoint(moyen);
    f.addBreakpoint(etroit);
    f.as(gtk.Window).present();
}
