//! Montre ce qui distingue deux versions : deux cartes pour une valeur, les lignes pour un fichier.

const std = @import("std");
const gtk = @import("gtk");
const noyau = @import("noyau");
const o = @import("outils.zig");

const depot = noyau.depot;
const texteZ = o.texteZ;

pub const lignes_max = 400;

pub const Noms = struct {
    avant: [:0]const u8 = "Avant",
    apres: [:0]const u8 = "Après",
    classe_avant: ?[:0]const u8 = null,
    classe_apres: [:0]const u8 = "apres",
};

pub fn ajouter(boite: *gtk.Box, arena: std.mem.Allocator, session: *noyau.Session, avant: ?depot.Version, apres: ?depot.Version, noms: Noms) !void {
    const d = &session.d;
    const textes: [2]?[]const u8 = .{
        if (avant) |v| try d.lireCopie(arena, v.empreinte) else null,
        if (apres) |v| try d.lireCopie(arena, v.empreinte) else null,
    };
    if (!estCourt(textes[0]) or !estCourt(textes[1])) {
        var w: std.Io.Writer.Allocating = .init(arena);
        try noyau.historique.comparer(&w.writer, arena, session.io, d, session.chemin_depot, avant, apres);
        return ajouterLignes(boite, arena, w.written());
    }
    for (textes, [_][:0]const u8{ noms.avant, noms.apres }, [_]?[:0]const u8{ noms.classe_avant, noms.classe_apres }, 0..) |texte, nom, classe, n| {
        const carte = gtk.Box.new(.vertical, 4);
        carte.as(gtk.Widget).addCssClass("valeur");
        if (classe) |c| carte.as(gtk.Widget).addCssClass(c.ptr);
        carte.append(o.etiquette(nom, &.{ "dim-label", "caption" }).as(gtk.Widget));
        carte.append((if (texte) |t|
            o.etiquette(try propre(arena, std.mem.trimEnd(u8, t, "\n")), &.{"monospace"})
        else
            o.etiquette(if (n == 0) "n’existait pas" else "n’existe plus", &.{"dim-label"})).as(gtk.Widget));
        boite.append(carte.as(gtk.Widget));
    }
}

/// Reprend la sortie du terminal : `- ` retiré, `+ ` ajouté, le reste sert de contexte.
fn ajouterLignes(boite: *gtk.Box, arena: std.mem.Allocator, texte: []const u8) !void {
    const cadre = gtk.Box.new(.vertical, 0);
    cadre.as(gtk.Widget).addCssClass("lignes");
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, texte, "\n"), '\n');
    var n: usize = 0;
    while (it.next()) |ligne| : (n += 1) {
        if (n == lignes_max) {
            cadre.append(o.etiquette("… la suite avec « whodunnix historique »", &.{"dim-label"}).as(gtk.Widget));
            break;
        }
        const l = o.etiquette(try propre(arena, ligne), &.{ "monospace", "caption" });
        if (std.mem.startsWith(u8, ligne, "- ")) l.as(gtk.Widget).addCssClass("moins");
        if (std.mem.startsWith(u8, ligne, "+ ")) l.as(gtk.Widget).addCssClass("plus");
        cadre.append(l.as(gtk.Widget));
    }
    boite.append(cadre.as(gtk.Widget));
}

/// `prefs.js` pour un fichier, `theme › name` pour une clé : seule, « name » ne dirait rien.
pub fn nommer(arena: std.mem.Allocator, chemin: []const u8) ![:0]const u8 {
    const base = std.fs.path.basename(chemin);
    if (!estCle(chemin)) return propre(arena, base);
    const parent = std.fs.path.basename(std.fs.path.dirname(chemin) orelse "");
    if (parent.len == 0 or std.mem.eql(u8, parent, noyau.dconf.prefixe)) return propre(arena, base);
    return texteZ(arena, "{s} › {s}", .{ try propre(arena, parent), try propre(arena, base) });
}

pub fn estCle(chemin: []const u8) bool {
    return std.mem.startsWith(u8, chemin, noyau.dconf.prefixe);
}

/// Une valeur qui tient en quelques mots se montre en entier, avant et après.
fn estCourt(texte: ?[]const u8) bool {
    const t = std.mem.trimEnd(u8, texte orelse return true, "\n");
    return t.len <= 240 and std.mem.findAny(u8, t, "\n\x00") == null;
}

pub fn couper(texte: []const u8, max: usize) []const u8 {
    if (texte.len <= max) return texte;
    var fin = max;
    while (fin > 0 and texte[fin] & 0xC0 == 0x80) fin -= 1;
    return texte[0..fin];
}

/// GTK refuse un texte qui n'est pas de l'UTF-8 valide.
pub fn propre(arena: std.mem.Allocator, texte: []const u8) ![:0]const u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    try noyau.historique.ecrirePropre(&w.writer, texte);
    return arena.dupeSentinel(u8, w.written(), 0);
}
