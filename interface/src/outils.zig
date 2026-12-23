//! Petites briques communes aux écrans.

const std = @import("std");
const adw = @import("adw");
const gtk = @import("gtk");
const gobject = @import("gobject");

pub fn etiquette(texte: [:0]const u8, classes: []const [:0]const u8) *gtk.Label {
    const l = gtk.Label.new(texte.ptr);
    l.setXalign(0);
    l.setWrap(1);
    l.setWrapMode(.word_char);
    for (classes) |c| l.as(gtk.Widget).addCssClass(c.ptr);
    return l;
}

pub fn boite(sens: gtk.Orientation, ecart: c_int, marge: c_int) *gtk.Box {
    const b = gtk.Box.new(sens, ecart);
    const w = b.as(gtk.Widget);
    w.setMarginTop(marge);
    w.setMarginBottom(marge);
    w.setMarginStart(marge);
    w.setMarginEnd(marge);
    return b;
}

pub fn vider(b: *gtk.Box) void {
    while (b.as(gtk.Widget).getFirstChild()) |enfant| b.remove(enfant);
}

pub fn pageVide(icone: [:0]const u8, titre: [:0]const u8, texte: [:0]const u8) *adw.StatusPage {
    const p = adw.StatusPage.new();
    p.setIconName(icone.ptr);
    p.setTitle(titre.ptr);
    p.setDescription(texte.ptr);
    return p;
}

/// Sous cette largeur, les deux volets deviennent deux pages successives.
pub fn replierAu(seuil: *adw.Breakpoint, volets: *adw.NavigationSplitView) void {
    var vrai = gobject.ext.Value.newFrom(true);
    defer vrai.unset();
    seuil.addSetter(volets.as(gobject.Object), "collapsed", &vrai);
}

/// Texte affichable : tronqué proprement, sans codes de contrôle, avec le zéro final attendu par GTK.
pub fn texteZ(arena: std.mem.Allocator, comptime modele: []const u8, valeurs: anytype) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, modele, valeurs, 0);
}
