//! Affichage de l'historique et des lignes changées.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const depot = @import("depot.zig");
const dates = @import("dates.zig");
const filtre = @import("filtre.zig");
const dconf = @import("dconf.zig");
const paquets = @import("paquets.zig");

pub fn lister(w: *Io.Writer, arena: Allocator, d: *depot.Depot, changements: []const depot.Changement, reperes: []const depot.Repere, evenements: []const paquets.Evenement) !void {
    var dernier_jour: ?i64 = null;
    var annexes: Annexes = .{ .reperes = reperes, .evenements = evenements };
    for (changements) |c| {
        try annexes.ecrireAvant(w, c.date_ns, &dernier_jour);
        try entete(w, c.date_ns, &dernier_jour);
        try w.print("  {d:>6}  ", .{@as(u64, @intCast(c.id))});
        try dates.ecrireHeure(w, c.date_ns);
        try w.print("  {s}", .{c.type.texte()});
        // La largeur de {s} compte les octets, pas les lettres accentuées.
        try w.splatByteAll(' ', 14 -| (std.unicode.utf8CountCodepoints(c.type.texte()) catch 14));
        try ecrirePropre(w, c.chemin);
        if (c.raison) |raison| {
            const texte = if (std.meta.stringToEnum(filtre.Raison, raison)) |connue| connue.texte() else raison;
            try w.print("  ({s})", .{texte});
        }
        if (c.auteur) |auteur| {
            try w.writeAll("  par ");
            try ecrirePropre(w, auteur);
        }
        // Une clé tient sur une ligne : autant montrer directement ce qui a changé.
        if (std.mem.startsWith(u8, c.chemin, dconf.prefixe) and (c.type == .modifie or c.type == .cree)) {
            const paire = (try d.trouver(arena, c.id)).?;
            try w.writeAll("  ");
            if (paire.avant) |avant| if (avant.version) |v| {
                try ecrireCourt(w, try d.lireCopie(arena, v.empreinte));
                try w.writeAll(" → ");
            };
            try ecrireCourt(w, try d.lireCopie(arena, c.version.?.empreinte));
        }
        try w.writeByte('\n');
    }
    try annexes.ecrireAvant(w, std.math.maxInt(i64), &dernier_jour);
}

/// Repères et paquets, à glisser entre les changements selon leur date.
const Annexes = struct {
    reperes: []const depot.Repere,
    evenements: []const paquets.Evenement,

    fn ecrireAvant(a: *Annexes, w: *Io.Writer, date_ns: i64, dernier_jour: *?i64) !void {
        while (true) {
            const repere = if (a.reperes.len > 0) a.reperes[0].date_ns else std.math.maxInt(i64);
            const paquet = if (a.evenements.len > 0) a.evenements[0].date_ns else std.math.maxInt(i64);
            if (@min(repere, paquet) >= date_ns) return;
            if (repere <= paquet) {
                try ligneRepere(w, a.reperes[0], dernier_jour);
                a.reperes = a.reperes[1..];
            } else {
                const lot = paquets.suite(a.evenements);
                try entete(w, paquet, dernier_jour);
                try w.writeAll(" paquets  ");
                try dates.ecrireHeure(w, paquet);
                try w.writeAll("  ");
                try paquets.resumer(w, lot);
                try w.writeByte('\n');
                a.evenements = a.evenements[lot.len..];
            }
        }
    }
};

fn ecrireCourt(w: *Io.Writer, texte: []const u8) !void {
    const largeur = 40;
    if (texte.len <= largeur) return ecrirePropre(w, texte);
    var fin: usize = largeur;
    while (fin > 0 and texte[fin] & 0xC0 == 0x80) fin -= 1;
    try ecrirePropre(w, texte[0..fin]);
    try w.writeAll("…");
}

pub fn entete(w: *Io.Writer, date_ns: i64, dernier_jour: *?i64) !void {
    if (dernier_jour.*) |jour| if (dates.memeJour(jour, date_ns)) return;
    if (dernier_jour.* != null) try w.writeByte('\n');
    try dates.ecrireJour(w, date_ns);
    try w.writeByte('\n');
    dernier_jour.* = date_ns;
}

fn ligneRepere(w: *Io.Writer, repere: depot.Repere, dernier_jour: *?i64) !void {
    try entete(w, repere.date_ns, dernier_jour);
    try w.writeAll("  repère  ");
    try dates.ecrireHeure(w, repere.date_ns);
    try w.writeAll("  « ");
    try ecrirePropre(w, repere.texte);
    try w.writeAll(" »\n");
}

pub fn detailler(w: *Io.Writer, arena: Allocator, io: Io, d: *depot.Depot, chemin_depot: []const u8, avant: ?depot.Changement, apres: depot.Changement) !void {
    try ecrirePropre(w, apres.chemin);
    try w.print(", {s} le ", .{apres.type.texte()});
    try dates.ecrireJour(w, apres.date_ns);
    try w.writeAll(" à ");
    try dates.ecrireHeure(w, apres.date_ns);
    if (apres.auteur) |auteur| {
        try w.writeAll(" par ");
        try ecrirePropre(w, auteur);
    }
    try w.writeAll("\n\n");

    if (apres.type == .arret) return w.writeAll("Le contenu n'est plus enregistré depuis ce moment.\n");
    const ancienne = if (avant) |a| a.version else null;
    if (apres.type == .reprise and ancienne == null) return w.writeAll("La version précédente n'est pas connue.\n");
    try comparer(w, arena, io, d, chemin_depot, ancienne, apres.version);
}

/// Montre ce qui distingue deux versions. `null` : pas de fichier.
pub fn comparer(w: *Io.Writer, arena: Allocator, io: Io, d: *depot.Depot, chemin_depot: []const u8, ancienne: ?depot.Version, nouvelle: ?depot.Version) !void {
    if (ancienne) |a| if (nouvelle) |n| {
        if (a.genre == .fichier and n.genre == .fichier and a.droits != n.droits) {
            try w.print("Droits : {o} → {o}\n", .{ a.droits, n.droits });
        }
        if (std.mem.eql(u8, &a.empreinte, &n.empreinte) and a.genre == n.genre) return;
    };

    const textes: [2]?[]const u8 = .{ try contenu(d, arena, ancienne), try contenu(d, arena, nouvelle) };
    if (estLien(ancienne) or estLien(nouvelle)) {
        for ([_]?depot.Version{ ancienne, nouvelle }, textes, [_][]const u8{ "- ", "+ " }) |version, texte, signe| {
            const t = texte orelse continue;
            try w.writeAll(signe);
            if (estLien(version)) {
                try w.writeAll("lien vers ");
                try ecrirePropre(w, t);
            } else try w.print("fichier de {d} octets", .{t.len});
            try w.writeByte('\n');
        }
        return;
    }
    for (textes) |texte| if (texte) |t| if (std.mem.findScalar(u8, t, 0) != null) {
        return w.print("Fichier binaire : {d} octets → {d} octets\n", .{ longueur(textes[0]), longueur(textes[1]) });
    };

    var chemins: [2][]const u8 = undefined;
    for ([_]?depot.Version{ ancienne, nouvelle }, &chemins) |version, *chemin| {
        chemin.* = if (version) |v| try depot.cheminDeCopie(arena, chemin_depot, v.empreinte) else "/dev/null";
    }
    const resultat = try std.process.run(arena, io, .{ .argv = &.{ "diff", "-a", "-U2", "--", chemins[0], chemins[1] } });
    switch (resultat.term) {
        .exited => |code| if (code > 1) return error.DiffImpossible,
        else => return error.DiffImpossible,
    }
    try mettreEnForme(w, arena, resultat.stdout);
}

fn contenu(d: *depot.Depot, arena: Allocator, version: ?depot.Version) !?[]const u8 {
    return if (version) |v| try d.lireCopie(arena, v.empreinte) else null;
}

fn estLien(version: ?depot.Version) bool {
    return if (version) |v| v.genre == .lien else false;
}

fn longueur(texte: ?[]const u8) usize {
    return if (texte) |t| t.len else 0;
}

const largeur_max = 160;

/// Reprend la sortie de `diff -U`. Une très longue ligne (JSON compacté) est
/// recadrée autour de sa première différence, sinon le changement serait invisible.
fn mettreEnForme(w: *Io.Writer, arena: Allocator, sortie: []const u8) !void {
    var lignes: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, sortie, "\n"), '\n');
    while (it.next()) |l| try lignes.append(arena, l);
    const l = lignes.items;

    var i: usize = @min(2, l.len); // les deux premières lignes nomment les fichiers comparés
    while (i < l.len) {
        const retraits = compter(l[i..], '-');
        const ajouts = compter(l[i + retraits ..], '+');
        if (retraits + ajouts == 0) {
            if (std.mem.startsWith(u8, l[i], "@@")) {
                if (i > 2) try w.writeAll("  …\n");
            } else if (!std.mem.startsWith(u8, l[i], "\\")) {
                try ligne(w, ' ', l[i][@min(1, l[i].len)..], 0);
            }
            i += 1;
            continue;
        }
        const moins = l[i..][0..retraits];
        const plus = l[i + retraits ..][0..ajouts];
        for ([_][]const []const u8{ moins, plus }, [_][]const []const u8{ plus, moins }) |bloc, autre| {
            for (bloc, 0..) |texte, n| {
                const difference = if (n < autre.len) std.mem.findDiff(u8, texte[1..], autre[n][1..]) orelse 0 else 0;
                try ligne(w, texte[0], texte[1..], difference);
            }
        }
        i += retraits + ajouts;
    }
}

fn compter(lignes: []const []const u8, signe: u8) usize {
    for (lignes, 0..) |l, n| if (l.len == 0 or l[0] != signe) return n;
    return lignes.len;
}

fn ligne(w: *Io.Writer, signe: u8, texte: []const u8, difference: usize) !void {
    try w.writeByte(signe);
    try w.writeByte(' ');
    if (texte.len <= largeur_max) {
        try ecrirePropre(w, texte);
    } else {
        var debut = difference -| 40;
        var fin = @min(texte.len, debut + largeur_max);
        // Ne pas couper une lettre accentuée en deux.
        while (debut > 0 and texte[debut] & 0xC0 == 0x80) debut -= 1;
        while (fin < texte.len and texte[fin] & 0xC0 == 0x80) fin += 1;
        if (debut > 0) try w.writeAll("…");
        try ecrirePropre(w, texte[debut..fin]);
        if (fin < texte.len) try w.writeAll("…");
    }
    try w.writeByte('\n');
}

/// Un fichier peut contenir des codes qui pilotent le terminal : ils sont neutralisés.
pub fn ecrirePropre(w: *Io.Writer, texte: []const u8) !void {
    var i: usize = 0;
    while (i < texte.len) {
        const n = std.unicode.utf8ByteSequenceLength(texte[i]) catch 0;
        const valide = n > 0 and i + n <= texte.len and std.unicode.utf8ValidateSlice(texte[i..][0..n]);
        const controle = !valide or (n == 1 and std.ascii.isControl(texte[i]) and texte[i] != '\t') or
            (n == 2 and texte[i] == 0xC2 and texte[i + 1] < 0xA0);
        if (controle) try w.writeByte('?') else try w.writeAll(texte[i..][0..n]);
        i += if (valide) n else 1;
    }
}

/// Comme `ecrirePropre`, en gardant les fins de ligne.
pub fn ecrirePropreLignes(w: *Io.Writer, texte: []const u8) !void {
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, texte, "\n"), '\n');
    while (it.next()) |l| {
        if (texte.len == 0) return;
        try ecrirePropre(w, l);
        try w.writeByte('\n');
    }
}

const testing = std.testing;

test "ecrirePropre neutralise les codes de terminal" {
    var w: Io.Writer.Allocating = .init(testing.allocator);
    defer w.deinit();
    try ecrirePropre(&w.writer, "a\x1b[31mé\u{9b}\xff\tz\xc3");
    try testing.expectEqualStrings("a?[31mé??\tz?", w.written());
}

test "mise en forme : longue ligne recadrée autour de la différence" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var w: Io.Writer.Allocating = .init(arena.allocator());
    const long: [500]u8 = @splat('x');
    try mettreEnForme(&w.writer, arena.allocator(), "--- a\n+++ b\n@@ -1 +1 @@\n contexte\n-" ++ long ++ "taille=12\n+" ++ long ++ "taille=-1\n\\ No newline at end of file\n");
    const texte = w.written();
    try testing.expect(std.mem.startsWith(u8, texte, "  contexte\n- …"));
    try testing.expect(std.mem.find(u8, texte, "taille=12\n+ …") != null);
    try testing.expect(std.mem.endsWith(u8, texte, "taille=-1\n"));
    try testing.expect(texte.len < 250);
}

test "une ligne retirée qui commence par des tirets n'est pas prise pour un en-tête" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var w: Io.Writer.Allocating = .init(arena.allocator());
    try mettreEnForme(&w.writer, arena.allocator(), "--- a\n+++ b\n@@ -1 +0,0 @@\n--- commentaire lua\n");
    try testing.expectEqualStrings("- -- commentaire lua\n", w.written());
}
