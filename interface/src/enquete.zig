//! Écran Enquête : choisir l'application, répondre aux essais, puis voir et réparer le coupable.

const std = @import("std");
const adw = @import("adw");
const gtk = @import("gtk");
const gio = @import("gio");
const gobject = @import("gobject");
const noyau = @import("noyau");
const o = @import("outils.zig");
const comparaison = @import("comparaison.zig");
const Reparation = @import("reparation.zig").Reparation;
const Evenement = @import("reparation.zig").Evenement;
const travail = @import("travail.zig");

const conduite = noyau.conduite;
const dates = noyau.dates;
const paquets = noyau.paquets;
const Travail = travail.Travail;
const propre = comparaison.propre;
const texteZ = o.texteZ;

/// `null` : la date est à écrire dans le champ prévu.
const Depart = struct { nom: [:0]const u8, ns: ?i64 };

pub const Enquete = struct {
    session: *noyau.Session,
    reparation: *Reparation,
    racine: *adw.ToolbarView,
    pages: *gtk.Stack,

    // Choix de départ.
    pause: *adw.PreferencesGroup,
    ligne_pause: *adw.ActionRow,
    choix_app: *adw.ComboRow,
    choix_date: *adw.ComboRow,
    autre_date: *adw.EntryRow,
    reseau: *adw.SwitchRow,
    ecran: *adw.SwitchRow,
    apps: []noyau.apps.App = &.{},
    departs: []Depart = &.{},

    // Essai en cours.
    compte: *gtk.Label,
    sous_compte: *gtk.Label,
    barres: *gtk.Box,
    question: *gtk.Label,
    consigne: *gtk.Label,
    attente: *adw.Spinner,
    reponses: [5]*gtk.Button = undefined,

    resultat: *gtk.Box,

    /// Applications : lues une seule fois. Départs : relus à chaque affichage.
    memoire_apps: std.heap.ArenaAllocator,
    memoire_departs: std.heap.ArenaAllocator,
    memoire_essai: std.heap.ArenaAllocator,
    memoire_resultat: std.heap.ArenaAllocator,

    en_cours: ?*Travail = null,
    /// Gardé tant que son résultat est affiché.
    conclu: ?*Travail = null,
    debut: ?conduite.Debut = null,
    /// Les coupables réparés, dans l'ordre d'affichage.
    a_reparer: []const i64 = &.{},
    reparees: usize = 0,

    pub fn construire(e: *Enquete, session: *noyau.Session, reparation: *Reparation) !void {
        const c = std.heap.c_allocator;
        e.* = .{
            .session = session,
            .reparation = reparation,
            .racine = adw.ToolbarView.new(),
            .pages = gtk.Stack.new(),
            .pause = adw.PreferencesGroup.new(),
            .ligne_pause = adw.ActionRow.new(),
            .choix_app = adw.ComboRow.new(),
            .choix_date = adw.ComboRow.new(),
            .autre_date = adw.EntryRow.new(),
            .reseau = adw.SwitchRow.new(),
            .ecran = adw.SwitchRow.new(),
            .compte = o.etiquette("", &.{"title-3"}),
            .sous_compte = o.etiquette("", &.{"dim-label"}),
            .barres = gtk.Box.new(.horizontal, 4),
            .question = o.etiquette("", &.{"question"}),
            .consigne = o.etiquette("", &.{"dim-label"}),
            .attente = adw.Spinner.new(),
            .resultat = o.boite(.vertical, 20, 28),
            .memoire_apps = .init(c),
            .memoire_departs = .init(c),
            .memoire_essai = .init(c),
            .memoire_resultat = .init(c),
        };
        const barre = adw.HeaderBar.new();
        barre.setTitleWidget(adw.WindowTitle.new("Enquête", "").as(gtk.Widget));
        e.racine.addTopBar(barre.as(gtk.Widget));
        e.racine.setContent(e.pages.as(gtk.Widget));
        e.pages.setTransitionType(.crossfade);

        try e.construireDepart();
        try e.construireEssai();
        _ = e.pages.addNamed(centrer(e.resultat.as(gtk.Widget), 780).as(gtk.Widget), "resultat");
        try e.rafraichirDepart();
    }

    fn centrer(enfant: *gtk.Widget, largeur: c_int) *gtk.ScrolledWindow {
        const clamp = adw.Clamp.new();
        clamp.setMaximumSize(largeur);
        clamp.setChild(enfant);
        const defile = gtk.ScrolledWindow.new();
        defile.setPolicy(.never, .automatic);
        defile.setChild(clamp.as(gtk.Widget));
        return defile;
    }

    // ---- Départ ----

    fn construireDepart(e: *Enquete) !void {
        const boite = o.boite(.vertical, 24, 28);
        boite.append(o.etiquette("Quelle application ne marche plus ?", &.{"title-1"}).as(gtk.Widget));
        boite.append(o.etiquette("Whodunnix l’ouvre plusieurs fois, chaque fois avec une partie des réglages d’avant, et te demande si elle marche. Tes vrais réglages ne bougent pas.", &.{"dim-label"}).as(gtk.Widget));

        e.ligne_pause.as(adw.PreferencesRow).setUseMarkup(0);
        for ([_]struct { [:0]const u8, *const fn (*gtk.Button, *Enquete) callconv(.c) void, bool }{
            .{ "Abandonner", &surAbandon, false }, .{ "Reprendre", &surReprise, true },
        }) |b| {
            const bouton = gtk.Button.newWithLabel(b[0].ptr);
            bouton.as(gtk.Widget).setValign(.center);
            if (b[2]) bouton.as(gtk.Widget).addCssClass("suggested-action") else bouton.as(gtk.Widget).addCssClass("flat");
            _ = gtk.Button.signals.clicked.connect(bouton, *Enquete, b[1], e, .{});
            e.ligne_pause.addSuffix(bouton.as(gtk.Widget));
        }
        e.pause.add(e.ligne_pause.as(gtk.Widget));
        boite.append(e.pause.as(gtk.Widget));

        const arena = e.memoire_apps.allocator();
        e.apps = try noyau.apps.lister(arena, e.session.io, e.session.env);
        const noms = gtk.StringList.new(null);
        for (e.apps) |app| {
            // On cherche aussi bien « éditeur » que « xed ».
            const programme = noyau.apps.nomDuProgramme(app.argv);
            const nom = if (std.ascii.findIgnoreCase(app.titre, programme) != null) app.titre else try std.fmt.allocPrint(arena, "{s} · {s}", .{ app.titre, programme });
            noms.append((try propre(arena, nom)).ptr);
        }
        const choix = adw.PreferencesGroup.new();
        titrer(e.choix_app, "Application");
        // Sans cette indication, la recherche ne saurait pas quel texte comparer.
        const expression = gtk.PropertyExpression.new(gtk.StringObject.getGObjectType(), null, "string");
        e.choix_app.setExpression(expression.as(gtk.Expression));
        e.choix_app.setEnableSearch(1);
        e.choix_app.setSearchMatchMode(.substring);
        choix.add(e.choix_app.as(gtk.Widget));
        titrer(e.choix_date, "Elle marchait encore");
        // La valeur choisie s'affiche sous le titre : à droite, une date serait coupée.
        e.choix_app.setUseSubtitle(1);
        e.choix_date.setUseSubtitle(1);
        e.choix_app.setModel(noms.as(gio.ListModel));
        choix.add(e.choix_date.as(gtk.Widget));
        _ = gobject.Object.signals.notify.connect(e.choix_date, *Enquete, &surDate, e, .{ .detail = "selected" });
        titrer(e.autre_date, "Date, par exemple « hier 18:00 »");
        choix.add(e.autre_date.as(gtk.Widget));
        boite.append(choix.as(gtk.Widget));

        const options = adw.PreferencesGroup.new();
        titrer(e.reseau, "Laisser l’accès à Internet");
        e.reseau.as(adw.ActionRow).setSubtitle("Certaines applications, comme VS Code, ne s’ouvrent alors pas.");
        titrer(e.ecran, "Ouvrir dans une fenêtre à part");
        e.ecran.as(adw.ActionRow).setSubtitle("Utile si le problème est visuel : le thème d’avant est aussi appliqué.");
        options.add(e.reseau.as(gtk.Widget));
        options.add(e.ecran.as(gtk.Widget));
        boite.append(options.as(gtk.Widget));

        const lancer = gtk.Button.newWithLabel("Commencer l’enquête");
        for ([_][:0]const u8{ "suggested-action", "pill" }) |classe| lancer.as(gtk.Widget).addCssClass(classe.ptr);
        lancer.as(gtk.Widget).setHalign(.center);
        _ = gtk.Button.signals.clicked.connect(lancer, *Enquete, &surLancement, e, .{});
        boite.append(lancer.as(gtk.Widget));

        const page = centrer(boite.as(gtk.Widget), 620);
        _ = gtk.Widget.signals.map.connect(page, *Enquete, &surAffichage, e, .{});
        _ = e.pages.addNamed(page.as(gtk.Widget), "depart");
    }

    fn titrer(ligne: anytype, titre: [:0]const u8) void {
        ligne.as(adw.PreferencesRow).setTitle(titre.ptr);
    }

    fn rafraichirDepart(e: *Enquete) !void {
        _ = e.memoire_departs.reset(.free_all);
        const arena = e.memoire_departs.allocator();
        const d = &e.session.d;
        const r = try d.resumer() orelse return error.HistoriqueVide;
        const t: i64 = @intCast(std.Io.Timestamp.now(e.session.io, .real).nanoseconds);

        var liste: std.ArrayList(Depart) = .empty;
        const reperes = try d.reperes(arena, r.debut_ns);
        var i = reperes.len;
        while (i > 0 and liste.items.len < 6) {
            i -= 1;
            try liste.append(arena, .{
                .nom = try texteZ(arena, "Au repère « {s} », {s}", .{ try propre(arena, reperes[i].texte), try quand(arena, reperes[i].date_ns) }),
                .ns = reperes[i].date_ns,
            });
        }
        for ([_]struct { [:0]const u8, i64 }{
            .{ "Il y a une heure", std.time.ns_per_hour },      .{ "Il y a trois heures", 3 * std.time.ns_per_hour },
            .{ "Hier, à la même heure", std.time.ns_per_day },
            .{ "Il y a trois jours", 3 * std.time.ns_per_day }, .{ "Il y a une semaine", 7 * std.time.ns_per_day },
        }) |choix| {
            if (t - choix[1] > r.debut_ns) try liste.append(arena, .{ .nom = choix[0], .ns = t - choix[1] });
        }
        try liste.append(arena, .{ .nom = try texteZ(arena, "Au début de l’historique, {s}", .{try quand(arena, r.debut_ns)}), .ns = r.debut_ns });
        try liste.append(arena, .{ .nom = "Autre date…", .ns = null });
        e.departs = liste.items;

        const noms = gtk.StringList.new(null);
        for (e.departs) |depart| noms.append(depart.nom.ptr);
        e.choix_date.setModel(noms.as(gio.ListModel));
        e.montrerAutreDate();

        const dossier = try e.dossierEnPause(arena);
        e.pause.as(gtk.Widget).setVisible(@intFromBool(dossier != null));
        if (dossier) |x| {
            titrer(e.ligne_pause, try texteZ(arena, "Enquête en pause sur {s}", .{try propre(arena, e.titreDe(x.demande.app.?))}));
            const n = (try d.reponses(arena, x.numero)).len;
            e.ligne_pause.setSubtitle((try texteZ(arena, "{d} réponse{s} déjà donnée{s}", .{ n, pluriel(n), pluriel(n) })).ptr);
        }
    }

    const EnPause = struct { numero: i64, demande: conduite.Demande };

    /// La dernière enquête interrompue, si cette fenêtre sait la reprendre.
    fn dossierEnPause(e: *Enquete, arena: std.mem.Allocator) !?EnPause {
        if (e.en_cours != null) return null;
        const dossier = try e.session.d.enqueteEnCours(arena) orelse return null;
        const demande = std.json.parseFromSliceLeaky(conduite.Demande, arena, dossier.demande, .{}) catch return null;
        // Une enquête automatique, ou sur une commande précise, se reprend dans le terminal.
        if (demande.verdict != null or demande.commande.len > 0 or demande.app == null) return null;
        return .{ .numero = dossier.id, .demande = demande };
    }

    fn titreDe(e: *Enquete, nom: []const u8) []const u8 {
        for (e.apps) |app| if (std.mem.eql(u8, app.id, nom)) return app.titre;
        return nom;
    }

    fn montrerAutreDate(e: *Enquete) void {
        const i = e.choix_date.getSelected();
        const autre = i < e.departs.len and e.departs[i].ns == null;
        e.autre_date.as(gtk.Widget).setVisible(@intFromBool(autre));
    }

    fn lancerEnquete(e: *Enquete) !void {
        const i = e.choix_app.getSelected();
        const j = e.choix_date.getSelected();
        if (i >= e.apps.len or j >= e.departs.len) return;
        const depuis = e.departs[j].ns orelse date: {
            const t: i64 = @intCast(std.Io.Timestamp.now(e.session.io, .real).nanoseconds);
            const texte = std.mem.span(e.autre_date.as(gtk.Editable).getText());
            const debut = (try e.session.d.resumer()).?.debut_ns;
            const ns = dates.lire(texte, t) orelse return e.avertir("Date non comprise. Exemples : hier 18:00, 3j, 20/12/2026.");
            if (ns < debut) return e.avertir("L’historique ne remonte pas aussi loin.");
            break :date ns;
        };
        try e.demarrer(.{
            .app = e.apps[i].id,
            .commande = &.{},
            .depuis_ns = depuis,
            .jusqu_ns = 0,
            .reseau = e.reseau.getActive() != 0,
            .ecran_separe = e.ecran.getActive() != 0,
            .approfondir = false,
            .verdict = null,
        }, null);
    }

    fn avertir(e: *Enquete, texte: [:0]const u8) void {
        e.reparation.notifier(adw.Toast.new(texte.ptr));
    }

    fn demarrer(e: *Enquete, demande: conduite.Demande, numero: ?i64) !void {
        if (e.en_cours != null) return;
        if (e.conclu) |t| t.liberer();
        e.conclu = null;
        e.debut = null;
        _ = e.memoire_essai.reset(.free_all);
        const arena = e.memoire_essai.allocator();
        const nom = try propre(arena, e.titreDe(demande.app.?));
        e.question.setText((try texteZ(arena, "Est-ce que « {s} » marche ?", .{nom})).ptr);
        e.compte.setText("Préparation…");
        e.sous_compte.setText("");
        e.consigne.setText("Enregistrement des réglages actuels.");
        o.vider(e.barres);
        e.attendre(true);
        e.en_cours = try Travail.lancer(e.session.io, e.session.env, demande, numero, e, &surMessage);
        e.pages.setVisibleChildName("essai");
    }

    /// Avant de fermer la fenêtre : l'application essayée ne doit pas lui survivre.
    pub fn arreter(e: *Enquete) void {
        if (e.en_cours) |t| t.arreter();
        // Ses derniers messages arriveront après la fermeture : ils seront ignorés.
        e.en_cours = null;
    }

    // ---- Essai ----

    fn construireEssai(e: *Enquete) !void {
        const boite = o.boite(.vertical, 36, 28);
        boite.as(gtk.Widget).setValign(.center);

        const suspects = gtk.Box.new(.vertical, 12);
        const tete = gtk.Box.new(.horizontal, 16);
        e.compte.as(gtk.Widget).setHexpand(1);
        tete.append(e.compte.as(gtk.Widget));
        tete.append(e.sous_compte.as(gtk.Widget));
        suspects.append(tete.as(gtk.Widget));
        e.barres.setHomogeneous(1);
        e.barres.as(gtk.Widget).setSizeRequest(-1, 58);
        suspects.append(e.barres.as(gtk.Widget));
        const legende = adw.WrapBox.new();
        legende.setChildSpacing(20);
        legende.setLineSpacing(6);
        for ([_][2][:0]const u8{ .{ "appliquee", "suspect, présent dans cet essai" }, .{ "annulee", "suspect, retiré de cet essai" }, .{ "innocente", "écarté pour l’instant" } }) |l| {
            const couple = gtk.Box.new(.horizontal, 8);
            const pastille = gtk.Box.new(.horizontal, 0);
            pastille.as(gtk.Widget).addCssClass("pastille");
            pastille.as(gtk.Widget).addCssClass(l[0].ptr);
            pastille.as(gtk.Widget).setValign(.center);
            couple.append(pastille.as(gtk.Widget));
            couple.append(o.etiquette(l[1], &.{ "dim-label", "caption" }).as(gtk.Widget));
            legende.append(couple.as(gtk.Widget));
        }
        suspects.append(legende.as(gtk.Widget));
        boite.append(suspects.as(gtk.Widget));

        const texte = gtk.Box.new(.vertical, 10);
        for ([_]*gtk.Label{ e.question, e.consigne }) |l| {
            l.setXalign(0.5);
            l.setJustify(.center);
            texte.append(l.as(gtk.Widget));
        }
        e.attente.as(gtk.Widget).setSizeRequest(28, 28);
        texte.append(e.attente.as(gtk.Widget));
        boite.append(texte.as(gtk.Widget));

        const grands = adw.WrapBox.new();
        grands.setChildSpacing(14);
        grands.setLineSpacing(14);
        grands.setJustify(.fill);
        grands.setJustifyLastLine(1);
        const petits = adw.WrapBox.new();
        petits.setChildSpacing(10);
        petits.setLineSpacing(10);
        petits.setAlign(0.5);
        for ([_]struct { [:0]const u8, travail.Choix, [:0]const u8, ?[:0]const u8 }{
            .{ "Ça marche", .marche, "oui", "object-select-symbolic" },
            .{ "Ça ne marche pas", .casse, "non", "window-close-symbolic" },
            .{ "Je ne sais pas", .inconnu, "petit", null },
            .{ "Rouvrir", .rouvrir, "petit", null },
            .{ "Continuer plus tard", .pause, "flat", null },
        }, 0..) |b, i| {
            const bouton = gtk.Button.new();
            if (b[3]) |icone| {
                const contenu = adw.ButtonContent.new();
                contenu.setLabel(b[0].ptr);
                contenu.setIconName(icone.ptr);
                contenu.as(gtk.Widget).setHalign(.center);
                bouton.setChild(contenu.as(gtk.Widget));
                bouton.as(gtk.Widget).addCssClass("grand");
                bouton.as(gtk.Widget).setSizeRequest(260, 84);
                bouton.as(gtk.Widget).setHexpand(1);
            } else bouton.setLabel(b[0].ptr);
            bouton.as(gtk.Widget).addCssClass(b[2].ptr);
            const reponse = try e.memoire_apps.allocator().create(Reponse);
            reponse.* = .{ .e = e, .choix = b[1] };
            _ = gtk.Button.signals.clicked.connect(bouton, *Reponse, &surReponse, reponse, .{});
            e.reponses[i] = bouton;
            if (i < 2) grands.append(bouton.as(gtk.Widget)) else petits.append(bouton.as(gtk.Widget));
        }
        boite.append(grands.as(gtk.Widget));
        boite.append(petits.as(gtk.Widget));
        _ = e.pages.addNamed(centrer(boite.as(gtk.Widget), 780).as(gtk.Widget), "essai");
    }

    const Reponse = struct { e: *Enquete, choix: travail.Choix };

    /// Pendant la préparation, seule la pause reste possible.
    fn attendre(e: *Enquete, oui: bool) void {
        for (e.reponses[0..4]) |b| b.as(gtk.Widget).setSensitive(@intFromBool(!oui));
        // Toujours présent, pour que rien ne bouge à l'écran quand il disparaît.
        e.attente.as(gtk.Widget).setOpacity(if (oui) 1 else 0);
    }

    fn montrerEssai(e: *Enquete, x: travail.Essai) !void {
        const arena = e.memoire_essai.allocator();
        const compte: [:0]const u8 = if (x.suspects) |n|
            try texteZ(arena, "{d} suspects", .{n})
        else if (x.etape == .verification) "Dernière vérification" else "Contrôle de départ";
        e.compte.setText(compte.ptr);
        const etape: []const u8 = switch (x.etape) {
            .controle_avant => if (x.tout_annule) "avec tous les réglages d’avant" else "avec ses réglages d’avant",
            .controle_apres => "avec les réglages actuels",
            .recherche => if (x.reste == 1) "le dernier de la recherche" else try std.fmt.allocPrint(arena, "encore {d} au plus", .{x.reste}),
            .verification => "les réglages actuels, sans le suspect",
            .complice => "un autre changement est-il nécessaire ?",
        };
        e.consigne.setText((try texteZ(arena, "Essai {d}, {s}. Ouverture en cours…", .{ x.numero + (if (e.debut) |d| d.reprise orelse 0 else 0), etape })).ptr);

        // Les mêmes barres d'un essai à l'autre : elles rapetissent au lieu de sauter.
        if (nombreDenfants(e.barres) != x.barres.len) {
            o.vider(e.barres);
            for (x.barres) |_| {
                const barre = gtk.Box.new(.horizontal, 0);
                barre.as(gtk.Widget).addCssClass("barre");
                barre.as(gtk.Widget).setValign(.end);
                e.barres.append(barre.as(gtk.Widget));
            }
        }
        var enfant = e.barres.as(gtk.Widget).getFirstChild();
        for (x.barres) |etat| {
            const barre = enfant.?;
            for (std.enums.values(travail.Barre)) |autre| {
                if (autre == etat) barre.addCssClass(@tagName(autre)) else barre.removeCssClass(@tagName(autre));
            }
            enfant = barre.getNextSibling();
        }
    }

    fn nombreDenfants(b: *gtk.Box) usize {
        var n: usize = 0;
        var enfant = b.as(gtk.Widget).getFirstChild();
        while (enfant) |x| : (enfant = x.getNextSibling()) n += 1;
        return n;
    }

    // ---- Résultat ----

    fn montrerFin(e: *Enquete, fin: travail.Fin) !void {
        _ = e.memoire_resultat.reset(.free_all);
        const arena = e.memoire_resultat.allocator();
        o.vider(e.resultat);
        e.a_reparer = fin.a_annuler;
        e.reparees = 0;
        const app = try propre(arena, e.titreDe(fin.demande.app.?));
        switch (fin.issue) {
            .interrompue => return e.pages.setVisibleChildName("depart"),
            .rien => {
                e.annoncerResultat("Aucun réglage n’a changé.", try texteZ(arena, "Rien de ce que Whodunnix suit n’a bougé depuis {s}. La cause est donc ailleurs.", .{try quand(arena, fin.demande.depuis_ns)}));
                try e.montrerPistes(arena, fin);
            },
            .conclue => |c| switch (c.conclusion) {
                .trouve => |t| {
                    const n = t.coupables.len;
                    const grand: [:0]const u8 = if (n == 1) "C’est ce réglage." else try texteZ(arena, "Ce sont ces {d} réglages.", .{n});
                    const petit: [:0]const u8 = if (t.verifie)
                        try texteZ(arena, "Vérifié : sans {s}, {s} marche.", .{ @as([]const u8, if (n == 1) "ce changement" else "ces changements"), app })
                    else
                        "Non vérifié : la dernière question est restée sans réponse.";
                    e.annoncerResultat(grand, petit);
                    for (t.coupables) |i| try e.montrerCoupable(arena, c.ids[i], t.verifie);
                },
                .zone => |zone| {
                    e.annoncerResultat("Impossible de trancher.", try texteZ(arena, "Le coupable est l’un de ces {d} changements. Tu peux les annuler un par un dans l’historique.", .{zone.len}));
                    const groupe = adw.PreferencesGroup.new();
                    for (zone) |i| {
                        const x = (try e.session.d.trouver(arena, c.ids[i])).?.apres;
                        const ligne = adw.ActionRow.new();
                        ligne.as(adw.PreferencesRow).setUseMarkup(0);
                        titrer(ligne, try comparaison.nommer(arena, x.chemin));
                        ligne.setSubtitle((try texteZ(arena, "{s} · {s}, {s}", .{ noyau.balayage.appDe(x.chemin), x.type.texte(), try quand(arena, x.date_ns) })).ptr);
                        groupe.add(ligne.as(gtk.Widget));
                    }
                    e.resultat.append(groupe.as(gtk.Widget));
                },
                .ailleurs => {
                    e.annoncerResultat("La cause est ailleurs.", try texteZ(arena, "Même avec les réglages d’avant, {s} ne marche pas. Aucun réglage suivi n’est en cause.", .{app}));
                    try e.montrerPistes(arena, fin);
                },
                .non_reproduit => {
                    var w: std.Io.Writer.Allocating = .init(arena);
                    try w.writer.print("Ouvert à part, {s} marche avec les réglages actuels.", .{app});
                    if (!fin.demande.reseau) try w.writer.writeAll(" Si la panne dépend d’Internet, recommence en laissant l’accès.");
                    if (!fin.demande.ecran_separe) try w.writer.writeAll(" Si elle est visuelle, recommence dans une fenêtre à part.");
                    e.annoncerResultat("La panne ne se reproduit pas.", try arena.dupeSentinel(u8, w.written(), 0));
                },
                .indecis => e.annoncerResultat("Les réponses se contredisent.", "Il en manque, ou la panne n’arrive pas à chaque fois. Recommence en essayant plusieurs fois avant de répondre."),
            },
        }
        const nouvelle = gtk.Button.newWithLabel("Nouvelle enquête");
        nouvelle.as(gtk.Widget).setHalign(.start);
        nouvelle.as(gtk.Widget).setMarginTop(12);
        _ = gtk.Button.signals.clicked.connect(nouvelle, *Enquete, &surNouvelle, e, .{});
        e.resultat.append(nouvelle.as(gtk.Widget));
        e.pages.setVisibleChildName("resultat");
    }

    fn annoncerResultat(e: *Enquete, grand: [:0]const u8, petit: [:0]const u8) void {
        const boite = gtk.Box.new(.vertical, 10);
        boite.append(o.etiquette(grand, &.{"question"}).as(gtk.Widget));
        boite.append(o.etiquette(petit, &.{"dim-label"}).as(gtk.Widget));
        e.resultat.append(boite.as(gtk.Widget));
    }

    const Coupable = struct { e: *Enquete, id: i64, bouton: *gtk.Button, etat: *gtk.Label };

    fn montrerCoupable(e: *Enquete, arena: std.mem.Allocator, id: i64, verifie: bool) !void {
        const paire = (try e.session.d.trouver(arena, id)).?;
        const c = paire.apres;
        const boite = gtk.Box.new(.vertical, 12);
        boite.append(o.etiquette(try comparaison.nommer(arena, c.chemin), &.{"title-2"}).as(gtk.Widget));
        boite.append(o.etiquette(if (c.auteur) |auteur|
            try texteZ(arena, "{s} {s}, par {s}", .{ c.type.texte(), try quand(arena, c.date_ns), try propre(arena, auteur) })
        else
            try texteZ(arena, "{s} {s}", .{ c.type.texte(), try quand(arena, c.date_ns) }), &.{"dim-label"}).as(gtk.Widget));
        try comparaison.ajouter(boite, arena, e.session, if (paire.avant) |a| a.version else null, c.version, .{
            .avant = "Quand ça marchait",
            .apres = "Depuis",
            .classe_avant = "plus",
            .classe_apres = "moins",
        });
        boite.append(o.etiquette(try propre(arena, c.chemin), &.{ "monospace", "dim-label", "caption" }).as(gtk.Widget));

        if (verifie) {
            const bouton = gtk.Button.newWithLabel("Remettre l’ancienne version…");
            for ([_][:0]const u8{ "suggested-action", "pill" }) |classe| bouton.as(gtk.Widget).addCssClass(classe.ptr);
            bouton.as(gtk.Widget).setHalign(.start);
            const etat = o.etiquette("", &.{"title-4"});
            etat.as(gtk.Widget).setVisible(0);
            const x = try arena.create(Coupable);
            x.* = .{ .e = e, .id = id, .bouton = bouton, .etat = etat };
            _ = gtk.Button.signals.clicked.connect(bouton, *Coupable, &surRemettre, x, .{});
            boite.append(bouton.as(gtk.Widget));
            boite.append(etat.as(gtk.Widget));
        }
        e.resultat.append(boite.as(gtk.Widget));
    }

    /// Ce qui a changé en dehors des réglages suivis.
    fn montrerPistes(e: *Enquete, arena: std.mem.Allocator, fin: travail.Fin) !void {
        const liste = if (fin.paquets.proches.len > 0) fin.paquets.proches else fin.paquets.tous;
        if (liste.len > 0) {
            const groupe = adw.PreferencesGroup.new();
            groupe.setTitle(if (fin.paquets.proches.len > 0) "Son paquet a changé : c’est une piste sérieuse" else "Paquets changés pendant cette période");
            for (liste[0..@min(liste.len, 8)]) |p| {
                const ligne = adw.ActionRow.new();
                ligne.as(adw.PreferencesRow).setUseMarkup(0);
                titrer(ligne, try propre(arena, p.nom));
                var w: std.Io.Writer.Allocating = .init(arena);
                try w.writer.print("{s} {s}", .{ p.action.texte(), try quand(arena, p.date_ns) });
                if (p.avant != null and p.apres != null and p.action == .mis_a_jour) try w.writer.print(" : {s} → {s}", .{ p.avant.?, p.apres.? });
                ligne.setSubtitle((try propre(arena, w.written())).ptr);
                groupe.add(ligne.as(gtk.Widget));
            }
            e.resultat.append(groupe.as(gtk.Widget));
        }
        if (fin.ecartes > 0) {
            e.resultat.append(o.etiquette(try texteZ(arena, "{d} fichier{s} non suivi{s} {s} aussi changé. La commande « whodunnix enquete » en donne des exemples.", .{
                fin.ecartes, pluriel(fin.ecartes), pluriel(fin.ecartes), @as([]const u8, if (fin.ecartes > 1) "ont" else "a"),
            }), &.{"dim-label"}).as(gtk.Widget));
        }
    }

    // ---- Messages du fil de travail ----

    fn surMessage(donnee: *anyopaque, t: *Travail, message: travail.Message) void {
        const e: *Enquete = @ptrCast(@alignCast(donnee));
        if (e.en_cours != t) return;
        e.traiter(t, message) catch |err| e.reparation.signaler(err);
    }

    fn traiter(e: *Enquete, t: *Travail, message: travail.Message) !void {
        const arena = e.memoire_essai.allocator();
        switch (message) {
            .debut => |d| {
                e.debut = d;
                e.sous_compte.setText((try texteZ(arena, "{d} changement{s}, environ {d} essais", .{ d.changements, pluriel(d.changements), d.lancements })).ptr);
                if (d.apparence and !t.demande.ecran_separe) e.avertir("Des réglages d’apparence ont changé. Si le problème est visuel, utilise plutôt une fenêtre à part.");
            },
            .essai => |x| {
                e.attendre(true);
                try e.montrerEssai(x);
            },
            .ouverte => {
                e.attendre(false);
                const texte = std.mem.span(e.consigne.getText());
                const debut = std.mem.cutSuffix(u8, texte, " Ouverture en cours…") orelse return;
                e.consigne.setText((try texteZ(arena, "{s} Essaie l’application qui vient de s’ouvrir.", .{debut})).ptr);
            },
            .fermee => |f| e.consigne.setText(if (f.plantage != null)
                "L’application a planté. Est-ce bien la panne que tu cherches ?"
            else
                "L’application s’est fermée. Est-ce qu’elle marchait ?"),
            .fin => |fin| {
                e.terminer(t);
                try e.montrerFin(fin);
            },
            .erreur => |err| {
                e.terminer(t);
                e.pages.setVisibleChildName("depart");
                switch (err) {
                    error.BacEnEchec => e.avertir("L’application n’a pas pu s’ouvrir dans le bac à sable."),
                    error.BwrapAbsent => e.avertir("Il manque un programme : sudo apt install bubblewrap"),
                    error.XephyrAbsent => e.avertir("Il manque un programme : sudo apt install xserver-xephyr"),
                    error.HistoriqueModifie => e.avertir("L’historique a changé depuis : cette enquête ne peut plus être reprise."),
                    error.AppIntrouvable => e.avertir("Cette application n’est plus installée."),
                    else => e.reparation.signaler(err),
                }
            },
        }
    }

    fn terminer(e: *Enquete, t: *Travail) void {
        e.en_cours = null;
        e.conclu = t;
    }

    // ---- Signaux ----

    fn surAffichage(_: *gtk.ScrolledWindow, e: *Enquete) callconv(.c) void {
        e.rafraichirDepart() catch |err| e.reparation.signaler(err);
    }

    fn surDate(_: *adw.ComboRow, _: *gobject.ParamSpec, e: *Enquete) callconv(.c) void {
        e.montrerAutreDate();
    }

    fn surLancement(_: *gtk.Button, e: *Enquete) callconv(.c) void {
        e.lancerEnquete() catch |err| e.reparation.signaler(err);
    }

    fn surReprise(_: *gtk.Button, e: *Enquete) callconv(.c) void {
        const dossier = (e.dossierEnPause(e.memoire_departs.allocator()) catch null) orelse return;
        e.demarrer(dossier.demande, dossier.numero) catch |err| e.reparation.signaler(err);
    }

    fn surAbandon(_: *gtk.Button, e: *Enquete) callconv(.c) void {
        const dossier = (e.dossierEnPause(e.memoire_departs.allocator()) catch null) orelse return;
        e.session.d.finirEnquete(dossier.numero) catch |err| return e.reparation.signaler(err);
        e.rafraichirDepart() catch |err| e.reparation.signaler(err);
    }

    fn surReponse(_: *gtk.Button, r: *Reponse) callconv(.c) void {
        const t = r.e.en_cours orelse return;
        r.e.attendre(true);
        if (r.choix == .rouvrir) r.e.consigne.setText("Nouvelle ouverture avec les mêmes réglages…");
        t.choix.store(r.choix, .seq_cst);
    }

    fn surNouvelle(_: *gtk.Button, e: *Enquete) callconv(.c) void {
        e.pages.setVisibleChildName("depart");
    }

    fn surRemettre(_: *gtk.Button, x: *Coupable) callconv(.c) void {
        x.e.reparation.proposer(x.id, .{ .donnee = x, .fonction = &surReparation });
    }

    fn surReparation(donnee: *anyopaque, evenement: Evenement) void {
        const x: *Coupable = @ptrCast(@alignCast(donnee));
        const faite = evenement == .reparee;
        x.bouton.as(gtk.Widget).setVisible(@intFromBool(!faite));
        x.etat.setText("C’est réparé.");
        x.etat.as(gtk.Widget).setVisible(@intFromBool(faite));
    }
};

fn pluriel(n: usize) []const u8 {
    return if (n > 1) "s" else "";
}

/// `le 23/12/2026 à 14:42`
fn quand(arena: std.mem.Allocator, ns: i64) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    try w.writer.writeAll("le ");
    try dates.ecrireJour(&w.writer, ns);
    try w.writer.writeAll(" à ");
    try dates.ecrireHeure(&w.writer, ns);
    const texte = w.written();
    return texte[0 .. texte.len - ":00".len];
}
