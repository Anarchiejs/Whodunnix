//! Écran Historique : la liste des changements et le détail de celui qui est choisi.

const std = @import("std");
const adw = @import("adw");
const gtk = @import("gtk");
const glib = @import("glib");
const gobject = @import("gobject");
const noyau = @import("noyau");
const o = @import("outils.zig");
const comparaison = @import("comparaison.zig");
const Reparation = @import("reparation.zig").Reparation;
const Evenement = @import("reparation.zig").Evenement;

const depot = noyau.depot;
const dates = noyau.dates;
const paquets = noyau.paquets;
const propre = comparaison.propre;
const nommer = comparaison.nommer;
const couper = comparaison.couper;
const estCle = comparaison.estCle;
const texteZ = o.texteZ;

const page_de = 150;
const lignes_max = comparaison.lignes_max;

const Entree = struct {
    date_ns: i64,
    quoi: union(enum) {
        changement: depot.Changement,
        paquets: []const paquets.Evenement,
        repere: []const u8,
    },

    fn famille(e: Entree) []const u8 {
        return switch (e.quoi) {
            .changement => |c| if (estCle(c.chemin)) "bureau" else "fichiers",
            .paquets => "paquets",
            .repere => "",
        };
    }
};

pub const Historique = struct {
    session: *noyau.Session,
    fenetre: *adw.ApplicationWindow,
    reparation: *Reparation,
    /// Liste à gauche, détail à droite.
    racine: *adw.NavigationSplitView,
    pied: *gtk.Label,

    filtres: *adw.ToggleGroup,
    banniere: *adw.Banner,
    liste: *gtk.Box,
    detail: *gtk.Box,
    volet_detail: *gtk.ScrolledWindow,
    redessin: bool,
    page_detail: *adw.NavigationPage,

    /// Les entrées affichées ; remplacées à chaque chargement.
    memoire: std.heap.ArenaAllocator,
    memoire_detail: std.heap.ArenaAllocator,

    entrees: []Entree,
    limite: usize,
    numero_charge: i64,
    /// L'entrée dont le détail est affiché, et sa ligne.
    choisi: ?usize,
    choisie: ?*gtk.Widget,

    const Clic = struct { h: *Historique, i: usize };

    pub fn construire(h: *Historique, session: *noyau.Session, reparation: *Reparation, fenetre: *adw.ApplicationWindow) !void {
        const pages = std.heap.c_allocator;
        h.* = .{
            .session = session,
            .fenetre = fenetre,
            .reparation = reparation,
            .racine = adw.NavigationSplitView.new(),
            .pied = o.etiquette("", &.{ "dim-label", "caption" }),
            .filtres = adw.ToggleGroup.new(),
            .banniere = adw.Banner.new("De nouveaux changements sont arrivés"),
            .liste = o.boite(.vertical, 24, 20),
            .detail = o.boite(.vertical, 16, 28),
            .volet_detail = gtk.ScrolledWindow.new(),
            .redessin = false,
            .page_detail = undefined,
            .memoire = .init(pages),
            .memoire_detail = .init(pages),
            .entrees = &.{},
            .limite = page_de,
            .numero_charge = 0,
            .choisi = null,
            .choisie = null,
        };

        for ([_][2][:0]const u8{ .{ "tout", "Tout" }, .{ "fichiers", "Fichiers" }, .{ "bureau", "Bureau" }, .{ "paquets", "Paquets" } }) |f| {
            const t = adw.Toggle.new();
            t.setName(f[0].ptr);
            t.setLabel(f[1].ptr);
            h.filtres.add(t);
        }
        h.filtres.setActiveName("tout");
        _ = gobject.Object.signals.notify.connect(h.filtres, *Historique, &surFiltre, h, .{ .detail = "active-name" });

        const barre = adw.HeaderBar.new();
        barre.setTitleWidget(h.filtres.as(gtk.Widget));
        const repere = gtk.Button.newFromIconName("bookmark-new-symbolic");
        repere.as(gtk.Widget).setTooltipText("Poser un repère : tout marche en ce moment");
        _ = gtk.Button.signals.clicked.connect(repere, *Historique, &demanderRepere, h, .{});
        barre.packStart(repere.as(gtk.Widget));

        h.banniere.setButtonLabel("Afficher");
        _ = adw.Banner.signals.button_clicked.connect(h.banniere, *Historique, &surNouveautes, h, .{});

        const defile = gtk.ScrolledWindow.new();
        defile.setPolicy(.never, .automatic);
        defile.setChild(h.liste.as(gtk.Widget));
        const vue_liste = adw.ToolbarView.new();
        vue_liste.addTopBar(barre.as(gtk.Widget));
        vue_liste.addTopBar(h.banniere.as(gtk.Widget));
        vue_liste.setContent(defile.as(gtk.Widget));

        const defile_detail = h.volet_detail;
        defile_detail.setPolicy(.never, .automatic);
        defile_detail.setChild(h.detail.as(gtk.Widget));
        const vue_detail = adw.ToolbarView.new();
        const barre_detail = adw.HeaderBar.new();
        barre_detail.setShowTitle(0);
        vue_detail.addTopBar(barre_detail.as(gtk.Widget));
        vue_detail.setContent(defile_detail.as(gtk.Widget));
        h.page_detail = adw.NavigationPage.new(vue_detail.as(gtk.Widget), "Détail");

        h.racine.setSidebar(adw.NavigationPage.new(vue_liste.as(gtk.Widget), "Historique"));
        h.racine.setContent(h.page_detail);
        h.racine.setMinSidebarWidth(360);
        h.racine.setMaxSidebarWidth(620);
        h.racine.setSidebarWidthFraction(0.55);

        o_marges(h.pied);
        try h.charger();
        _ = glib.timeoutAddSeconds(4, &surMinuterie, h);
    }

    fn o_marges(l: *gtk.Label) void {
        const w = l.as(gtk.Widget);
        w.setMarginStart(18);
        w.setMarginEnd(18);
        w.setMarginTop(10);
        w.setMarginBottom(14);
    }

    fn premierChangement(h: *Historique) ?usize {
        for (h.entrees, 0..) |e, i| if (e.quoi == .changement) return i;
        return null;
    }

    fn signaler(h: *Historique, err: anyerror) void {
        h.reparation.signaler(err);
    }

    // ---- Chargement ----

    fn charger(h: *Historique) !void {
        _ = h.memoire.reset(.free_all);
        const arena = h.memoire.allocator();
        const d = &h.session.d;
        const r = try d.resumer() orelse return error.HistoriqueVide;

        var liste: std.ArrayList(Entree) = .empty;
        for (try d.changements(arena, r.debut_ns, null)) |c| try liste.append(arena, .{ .date_ns = c.date_ns, .quoi = .{ .changement = c } });
        for (try d.reperes(arena, r.debut_ns)) |x| try liste.append(arena, .{ .date_ns = x.date_ns, .quoi = .{ .repere = x.texte } });
        var evenements: []const paquets.Evenement = try paquets.lire(arena, h.session.io, paquets.dossier_journaux, r.debut_ns, std.math.maxInt(i64));
        while (evenements.len > 0) {
            const lot = paquets.suite(evenements);
            try liste.append(arena, .{ .date_ns = lot[0].date_ns, .quoi = .{ .paquets = lot } });
            evenements = evenements[lot.len..];
        }
        std.mem.sort(Entree, liste.items, {}, struct {
            fn recent(_: void, a: Entree, b: Entree) bool {
                return a.date_ns > b.date_ns;
            }
        }.recent);
        h.entrees = liste.items;
        h.numero_charge = try d.dernierNumero();
        h.choisi = h.premierChangement();
        h.banniere.setRevealed(0);

        var debut: std.Io.Writer.Allocating = .init(arena);
        try dates.ecrireJour(&debut.writer, r.debut_ns);
        const verrou = try d.verrouVeille();
        if (verrou) |fichier| fichier.close(h.session.io);
        h.pied.setText(try texteZ(arena, "{s}\n{d} changements depuis le {s}", .{ if (verrou == null) "Veille en cours" else "Veille arrêtée", r.changements, debut.written() }));
        try h.afficher();
        if (h.choisi) |i| try h.montrer(i);
    }

    fn marquer(h: *Historique, ligne: *gtk.Widget) void {
        if (h.choisie) |ancienne| ancienne.removeCssClass("choisie");
        h.choisie = ligne;
        ligne.addCssClass("choisie");
    }

    fn afficher(h: *Historique) !void {
        o.vider(h.liste);
        h.choisie = null;
        const arena = h.memoire.allocator();
        const filtre = std.mem.span(h.filtres.getActiveName() orelse "tout");

        var groupe: ?*adw.PreferencesGroup = null;
        var jour: ?i64 = null;
        var montrees: usize = 0;
        for (h.entrees, 0..) |e, i| {
            if (!std.mem.eql(u8, filtre, "tout") and !std.mem.eql(u8, filtre, e.famille())) continue;
            if (montrees == h.limite) {
                const plus = gtk.Button.newWithLabel("Afficher plus");
                plus.as(gtk.Widget).addCssClass("pill");
                plus.as(gtk.Widget).setHalign(.center);
                _ = gtk.Button.signals.clicked.connect(plus, *Historique, &surPlus, h, .{});
                h.liste.append(plus.as(gtk.Widget));
                break;
            }
            montrees += 1;
            if (jour == null or !dates.memeJour(jour.?, e.date_ns)) {
                jour = e.date_ns;
                const g = adw.PreferencesGroup.new();
                g.setTitle(try h.nomDuJour(arena, e.date_ns));
                h.liste.append(g.as(gtk.Widget));
                groupe = g;
            }
            const ligne = try h.creerLigne(arena, e);
            const clic = try arena.create(Clic);
            clic.* = .{ .h = h, .i = i };
            _ = adw.ActionRow.signals.activated.connect(ligne, *Clic, &surLigne, clic, .{});
            groupe.?.add(ligne.as(gtk.Widget));
            if (h.choisi != null and h.choisi.? == i) h.marquer(ligne.as(gtk.Widget));
        }
        if (montrees == 0) {
            h.liste.append(o.pageVide("edit-find-symbolic", "Rien ici", "Aucun changement de ce type depuis le début de l’historique.").as(gtk.Widget));
        }
    }

    fn creerLigne(h: *Historique, arena: std.mem.Allocator, e: Entree) !*adw.ActionRow {
        const ligne = adw.ActionRow.new();
        ligne.as(adw.PreferencesRow).setUseMarkup(0);
        ligne.as(gtk.ListBoxRow).setActivatable(1);
        ligne.setTitleLines(1);
        ligne.setSubtitleLines(1);
        const titre, const sous = switch (e.quoi) {
            .changement => |c| .{ try nommer(arena, c.chemin), try h.resumer(arena, c) },
            .paquets => |lot| lot: {
                var w: std.Io.Writer.Allocating = .init(arena);
                try paquets.resumer(&w.writer, lot);
                break :lot .{ if (lot.len == 1) try propre(arena, lot[0].nom) else try texteZ(arena, "{d} paquets", .{lot.len}), try arena.dupeSentinel(u8, w.written(), 0) };
            },
            .repere => |texte| .{ try texteZ(arena, "Repère : {s}", .{try propre(arena, texte)}), @as([:0]const u8, "Point de départ possible pour une enquête") },
        };
        ligne.as(adw.PreferencesRow).setTitle(titre.ptr);
        ligne.setSubtitle(sous.ptr);
        const heure = o.etiquette(try texteZ(arena, "{s}", .{(try heureDe(arena, e.date_ns))[0..5]}), &.{ "dim-label", "numeric" });
        heure.setWrap(0);
        ligne.addPrefix(heure.as(gtk.Widget));
        if (e.quoi == .repere) ligne.addSuffix(gtk.Image.newFromIconName("bookmark-new-symbolic").as(gtk.Widget));
        return ligne;
    }

    /// `gnome · 'Mint-Y' → 'Mint-X', par xed`, ou `Claude · modifié par claude-desktop`.
    fn resumer(h: *Historique, arena: std.mem.Allocator, c: depot.Changement) ![:0]const u8 {
        var w: std.Io.Writer.Allocating = .init(arena);
        const app = noyau.balayage.appDe(c.chemin);
        if (app.len > 0) try w.writer.print("{s} · ", .{app});
        const valeurs = if (estCle(c.chemin) and c.type == .modifie) try h.session.d.trouver(arena, c.id) else null;
        if (valeurs) |v| {
            for ([_]?depot.Version{ if (v.avant) |a| a.version else null, c.version }, 0..) |version, i| {
                if (i > 0) try w.writer.writeAll(" → ");
                const texte = if (version) |x| try h.session.d.lireCopie(arena, x.empreinte) else "?";
                try noyau.historique.ecrirePropre(&w.writer, couper(texte, 40));
            }
            if (c.auteur) |auteur| try w.writer.print(", par {s}", .{auteur});
        } else {
            try w.writer.writeAll(c.type.texte());
            if (c.auteur) |auteur| try w.writer.print(" par {s}", .{auteur});
        }
        return propre(arena, w.written());
    }

    /// Toujours `HH:MM:SS`.
    fn heureDe(arena: std.mem.Allocator, ns: i64) ![]const u8 {
        var w: std.Io.Writer.Allocating = .init(arena);
        try dates.ecrireHeure(&w.writer, ns);
        return w.written();
    }

    fn nomDuJour(h: *Historique, arena: std.mem.Allocator, ns: i64) ![:0]const u8 {
        const t: i64 = @intCast(std.Io.Timestamp.now(h.session.io, .real).nanoseconds);
        if (dates.memeJour(ns, t)) return "Aujourd’hui";
        if (dates.memeJour(ns, t - std.time.ns_per_day)) return "Hier";
        var w: std.Io.Writer.Allocating = .init(arena);
        try dates.ecrireJour(&w.writer, ns);
        return arena.dupeSentinel(u8, w.written(), 0);
    }

    // ---- Détail ----

    fn montrer(h: *Historique, i: usize) !void {
        _ = h.memoire_detail.reset(.free_all);
        const arena = h.memoire_detail.allocator();
        const e = h.entrees[i];
        o.vider(h.detail);
        // GTK ne redessine que ce qui change, et laisse parfois des traces de l'ancien texte.
        // Un fond imperceptiblement différent l'oblige à redessiner tout le volet.
        h.redessin = !h.redessin;
        const volet = h.volet_detail.as(gtk.Widget);
        if (h.redessin) volet.addCssClass("redessin") else volet.removeCssClass("redessin");

        var quand: std.Io.Writer.Allocating = .init(arena);
        try quand.writer.print("{s} à {s}", .{ try h.nomDuJour(arena, e.date_ns), try heureDe(arena, e.date_ns) });
        switch (e.quoi) {
            .changement => |c| try h.montrerChangement(arena, c, try arena.dupeSentinel(u8, quand.written(), 0)),
            .repere => |texte| {
                h.entete(try propre(arena, texte), try arena.dupeSentinel(u8, quand.written(), 0));
                h.detail.append(o.etiquette("Tout marchait à ce moment-là. Une enquête peut partir de ce repère.", &.{}).as(gtk.Widget));
            },
            .paquets => |lot| {
                h.entete(if (lot.len == 1) try propre(arena, lot[0].nom) else try texteZ(arena, "{d} paquets", .{lot.len}), try arena.dupeSentinel(u8, quand.written(), 0));
                const groupe = adw.PreferencesGroup.new();
                for (lot[0..@min(lot.len, lignes_max)]) |p| {
                    const ligne = adw.ActionRow.new();
                    ligne.as(adw.PreferencesRow).setUseMarkup(0);
                    ligne.as(adw.PreferencesRow).setTitle((try propre(arena, p.nom)).ptr);
                    const versions = if (p.avant != null and p.apres != null and p.action == .mis_a_jour)
                        try texteZ(arena, "{s} : {s} → {s}", .{ p.action.texte(), p.avant.?, p.apres.? })
                    else
                        try texteZ(arena, "{s} : {s}", .{ p.action.texte(), p.apres orelse p.avant orelse "" });
                    ligne.setSubtitle(versions.ptr);
                    groupe.add(ligne.as(gtk.Widget));
                }
                h.detail.append(groupe.as(gtk.Widget));
            },
        }
    }

    fn entete(h: *Historique, titre: [:0]const u8, quand: [:0]const u8) void {
        h.detail.append(o.etiquette(titre, &.{"title-1"}).as(gtk.Widget));
        h.detail.append(o.etiquette(quand, &.{"dim-label"}).as(gtk.Widget));
    }

    fn montrerChangement(h: *Historique, arena: std.mem.Allocator, choisi: depot.Changement, quand: [:0]const u8) !void {
        const paire = try h.session.d.trouver(arena, choisi.id) orelse return error.ChangementInconnu;
        const c = paire.apres;
        h.entete(try nommer(arena, c.chemin), quand);

        if (c.type == .arret) {
            h.detail.append(o.etiquette("Le contenu n’est plus enregistré depuis ce moment.", &.{}).as(gtk.Widget));
        } else try comparaison.ajouter(h.detail, arena, h.session, if (paire.avant) |a| a.version else null, c.version, .{});

        if (c.auteur) |auteur| h.detail.append(o.etiquette(try texteZ(arena, "Modifié par {s}", .{try propre(arena, auteur)}), &.{"heading"}).as(gtk.Widget));
        const chemin = o.etiquette(try propre(arena, c.chemin), &.{ "monospace", "dim-label", "caption" });
        chemin.setSelectable(1);
        chemin.as(gtk.Widget).setCanFocus(0);
        h.detail.append(chemin.as(gtk.Widget));

        if (c.type == .cree or c.type == .modifie or c.type == .supprime) {
            const bouton = gtk.Button.newWithLabel("Remettre l’ancienne version…");
            for ([_][:0]const u8{ "suggested-action", "pill" }) |classe| bouton.as(gtk.Widget).addCssClass(classe.ptr);
            bouton.as(gtk.Widget).setHalign(.start);
            bouton.as(gtk.Widget).setMarginTop(8);
            const clic = try arena.create(Clic);
            clic.* = .{ .h = h, .i = @intCast(c.id) };
            _ = gtk.Button.signals.clicked.connect(bouton, *Clic, &surRemettre, clic, .{});
            h.detail.append(bouton.as(gtk.Widget));
        }
    }

    fn poserRepere(h: *Historique, texte: []const u8) !void {
        const propre_ = std.mem.trim(u8, texte, " ");
        if (propre_.len == 0) return;
        var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
        defer arena.deinit();
        // Le repère désigne l'état présent : il faut donc l'avoir enregistré.
        try (try h.session.socle(arena.allocator())).balayer();
        try h.session.d.marquer(propre_);
        h.reparation.notifier(adw.Toast.new("Repère posé"));
        try h.charger();
    }

    // ---- Signaux ----

    fn surFiltre(_: *adw.ToggleGroup, _: *gobject.ParamSpec, h: *Historique) callconv(.c) void {
        h.limite = page_de;
        h.afficher() catch |err| h.signaler(err);
    }

    fn surPlus(_: *gtk.Button, h: *Historique) callconv(.c) void {
        h.limite += page_de;
        h.afficher() catch |err| h.signaler(err);
    }

    fn surLigne(ligne: *adw.ActionRow, clic: *Clic) callconv(.c) void {
        const h = clic.h;
        h.choisi = clic.i;
        h.marquer(ligne.as(gtk.Widget));
        h.montrer(clic.i) catch |err| h.signaler(err);
        h.racine.setShowContent(1);
    }

    fn surRemettre(_: *gtk.Button, clic: *Clic) callconv(.c) void {
        clic.h.reparation.proposer(@intCast(clic.i), .{ .donnee = clic.h, .fonction = &surReparation });
    }

    fn surReparation(donnee: *anyopaque, _: Evenement) void {
        const h: *Historique = @ptrCast(@alignCast(donnee));
        h.charger() catch |err| h.signaler(err);
    }

    fn surNouveautes(_: *adw.Banner, h: *Historique) callconv(.c) void {
        h.charger() catch |err| h.signaler(err);
    }

    fn surMinuterie(donnee: ?*anyopaque) callconv(.c) c_int {
        const h: *Historique = @ptrCast(@alignCast(donnee.?));
        const numero = h.session.d.dernierNumero() catch return 1;
        // La liste n'est pas rechargée d'office : elle sauterait sous les yeux de l'utilisateur.
        h.banniere.setRevealed(@intFromBool(numero != h.numero_charge));
        return 1;
    }

    fn demanderRepere(_: *gtk.Button, h: *Historique) callconv(.c) void {
        const champ = gtk.Entry.new();
        champ.as(gtk.Editable).setText("Tout va bien");
        champ.setActivatesDefault(1);
        const dialogue = adw.AlertDialog.new("Poser un repère", "Un repère marque un moment où tout marche. Il sert de point de départ à une enquête.");
        dialogue.setExtraChild(champ.as(gtk.Widget));
        dialogue.addResponse("non", "Annuler");
        dialogue.addResponse("oui", "Poser");
        dialogue.setResponseAppearance("oui", .suggested);
        dialogue.setDefaultResponse("oui");
        dialogue.setCloseResponse("non");
        _ = adw.AlertDialog.signals.response.connect(dialogue, *Historique, &surRepere, h, .{});
        dialogue.as(adw.Dialog).setFocus(champ.as(gtk.Widget));
        dialogue.as(adw.Dialog).present(h.fenetre.as(gtk.Widget));
    }

    fn surRepere(dialogue: *adw.AlertDialog, reponse: [*:0]u8, h: *Historique) callconv(.c) void {
        if (!std.mem.eql(u8, std.mem.span(reponse), "oui")) return;
        const champ = gobject.ext.cast(gtk.Editable, dialogue.getExtraChild().?) orelse return;
        h.poserRepere(std.mem.span(champ.getText())) catch |err| h.signaler(err);
    }
};
