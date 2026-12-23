//! Recherche du changement coupable, sans aucun accès au disque.
//!
//! Un essai est décrit par la liste des changements appliqués. Tous les autres
//! sont annulés. L'oracle répond : ça marche, ça casse, ou on ne sait pas.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Reponse = enum { marche, casse, inconnu };

/// Pourquoi cet essai est demandé, pour l'expliquer à l'utilisateur.
pub const Etape = union(enum) {
    controle_avant,
    controle_apres,
    recherche: struct {
        /// Nombre d'essais encore nécessaires au plus, celui-ci compris.
        reste: usize,
        /// Les changements encore suspects.
        suspects: []const usize,
    },
    verification,
    complice,
};

pub const Probleme = struct {
    /// Pour chaque changement, dans l'ordre du temps : le numéro de son élément.
    element: []const u32,
    /// Et celui de son groupe. Les changements d'un groupe se suivent.
    groupe: []const u32,
    /// Ceux de l'application visée, examinés d'abord.
    prioritaire: []const bool,
};

pub const Conclusion = union(enum) {
    trouve: struct {
        /// Annuler tous ceux-là répare l'application.
        coupables: []const usize,
        /// Avec `approfondir` : ce changement ne casse qu'en présence du coupable.
        complice: ?usize = null,
        verifie: bool,
    },
    /// Le coupable est parmi ceux-ci, sans pouvoir trancher.
    zone: []const usize,
    /// Même avec tous les changements annulés, ça casse.
    ailleurs,
    /// Avec tous les changements, ça marche.
    non_reproduit,
    /// Réponses manquantes ou contradictoires.
    indecis,
};

const doutes_max = 5;

/// `oracle.demander(applique: []const bool, etape: Etape) !Reponse`
pub fn enqueter(arena: Allocator, p: Probleme, oracle: anytype, approfondir: bool) !Conclusion {
    const n = p.element.len;
    var portee: std.ArrayList(usize) = .empty;
    for (p.prioritaire, 0..) |oui, i| if (oui) try portee.append(arena, i);

    const applique = try arena.alloc(bool, n);
    if (portee.items.len > 0 and portee.items.len < n) {
        poser(applique, portee.items, &.{});
        if (try oracle.demander(applique, .controle_avant) != .marche) portee.clearRetainingCapacity();
    }
    // Annuler les seuls changements de l'application ne suffit pas : on les prend tous.
    if (portee.items.len == 0 or portee.items.len == n) {
        portee.clearRetainingCapacity();
        for (0..n) |i| try portee.append(arena, i);
        poser(applique, portee.items, &.{});
        switch (try oracle.demander(applique, .controle_avant)) {
            .marche => {},
            .casse => return .ailleurs,
            .inconnu => return .indecis,
        }
    }
    @memset(applique, true);
    switch (try oracle.demander(applique, .controle_apres)) {
        .casse => {},
        .marche => return .non_reproduit,
        .inconnu => return .indecis,
    }

    var coupables: std.ArrayList(usize) = .empty;
    var liste = portee.items;
    while (liste.len > 0) {
        const coupable = switch (try chercher(arena, p, oracle, applique, portee.items, liste, null)) {
            .un => |i| i,
            .plusieurs => |zone| return if (coupables.items.len == 0) .{ .zone = zone } else .indecis,
        };
        try coupables.append(arena, coupable);

        // Vérification : tout est appliqué, sauf les coupables.
        const reste = try sansCoupables(arena, p, portee.items, coupables.items);
        poser(applique, portee.items, reste);
        switch (try oracle.demander(applique, .verification)) {
            .marche => {
                var complice: ?usize = null;
                if (approfondir and coupables.items.len == 1) complice = try chercherComplice(arena, p, oracle, applique, portee.items, coupable);
                return .{ .trouve = .{ .coupables = coupables.items, .complice = complice, .verifie = true } };
            },
            .inconnu => return .{ .trouve = .{ .coupables = coupables.items, .verifie = false } },
            // Un autre changement casse aussi l'application, indépendamment.
            .casse => liste = reste,
        }
    }
    // Plus rien à annuler, et pourtant ça cassait encore : les réponses se contredisent.
    return .indecis;
}

/// Les changements de `portee` valent ce que dit `actifs` ; les autres sont appliqués.
fn poser(applique: []bool, portee: []const usize, actifs: []const usize) void {
    @memset(applique, true);
    for (portee) |i| applique[i] = false;
    for (actifs) |i| applique[i] = true;
}

/// Annuler un changement annule aussi les suivants sur le même élément :
/// leur contenu a été écrit par-dessus le sien.
fn sansCoupables(arena: Allocator, p: Probleme, portee: []const usize, coupables: []const usize) ![]usize {
    var reste: std.ArrayList(usize) = .empty;
    suivant: for (portee) |i| {
        for (coupables) |c| if (i >= c and p.element[i] == p.element[c]) continue :suivant;
        try reste.append(arena, i);
    }
    return reste.items;
}

const Trouvaille = union(enum) { un: usize, plusieurs: []const usize };

/// Dichotomie dans l'ordre du temps. Rien de `liste` : ça marche. Tout : ça casse.
/// `fixe` est un changement laissé appliqué pendant toute la recherche.
fn chercher(arena: Allocator, p: Probleme, oracle: anytype, applique: []bool, portee: []const usize, liste: []const usize, fixe: ?usize) !Trouvaille {
    var bon: usize = 0;
    var mauvais = liste.len;
    const douteux = try arena.alloc(bool, liste.len + 1);
    @memset(douteux, false);
    var doutes: usize = 0;
    while (mauvais - bon > 1) {
        const coupe = choisirCoupe(p, liste, bon, mauvais, douteux) orelse break;
        poser(applique, portee, liste[0..coupe]);
        if (fixe) |i| applique[i] = true;
        switch (try oracle.demander(applique, if (fixe == null) .{ .recherche = .{ .reste = essaisPour(mauvais - bon), .suspects = liste[bon..mauvais] } } else .complice)) {
            .marche => bon = coupe,
            .casse => mauvais = coupe,
            .inconnu => {
                douteux[coupe] = true;
                doutes += 1;
                if (doutes == doutes_max) break;
            },
        }
    }
    return if (mauvais - bon == 1) .{ .un = liste[bon] } else .{ .plusieurs = liste[bon..mauvais] };
}

/// Essais nécessaires pour trouver un coupable parmi `n`.
pub fn essaisPour(n: usize) usize {
    return if (n <= 1) 0 else std.math.log2_int_ceil(usize, n);
}

/// Coupe au plus près du milieu, de préférence entre deux groupes : les changements
/// faits ensemble vont ensemble. Jamais au prix d'un essai de plus.
fn choisirCoupe(p: Probleme, liste: []const usize, bon: usize, mauvais: usize, douteux: []const bool) ?usize {
    const taille = mauvais - bon;
    const moitie_max = @as(usize, 1) << @intCast(essaisPour(taille) - 1);
    const milieu = bon + taille / 2;
    var meilleure: ?struct { coupe: usize, cout: usize } = null;
    for (bon + 1..mauvais) |coupe| {
        if (douteux[coupe]) continue;
        const entre_groupes = p.groupe[liste[coupe - 1]] != p.groupe[liste[coupe]];
        const equilibree = coupe - bon <= moitie_max and mauvais - coupe <= moitie_max;
        const ecart = if (coupe > milieu) coupe - milieu else milieu - coupe;
        const cout = ecart + (if (entre_groupes) 0 else liste.len) + (if (equilibree) 0 else 2 * liste.len);
        if (meilleure == null or cout < meilleure.?.cout) meilleure = .{ .coupe = coupe, .cout = cout };
    }
    return if (meilleure) |m| m.coupe else null;
}

/// Le coupable casse-t-il tout seul ? Sinon, quel changement antérieur faut-il en plus ?
fn chercherComplice(arena: Allocator, p: Probleme, oracle: anytype, applique: []bool, portee: []const usize, coupable: usize) !?usize {
    poser(applique, portee, &.{coupable});
    if (try oracle.demander(applique, .complice) != .marche) return null;
    var avant: std.ArrayList(usize) = .empty;
    for (portee) |i| if (i < coupable) try avant.append(arena, i);
    if (avant.items.len == 0) return null;
    return switch (try chercher(arena, p, oracle, applique, portee, avant.items, coupable)) {
        .un => |i| i,
        .plusieurs => null,
    };
}

const testing = std.testing;

/// Un oracle qui connaît la réponse, et compte les essais.
const Simulation = struct {
    casse: *const fn (s: *const Simulation, applique: []const bool) bool,
    a: usize = 0,
    b: usize = 0,
    recherches: usize = 0,
    total: usize = 0,
    /// Un essai sur `doute` reste sans réponse, jamais pour un contrôle.
    doute: usize = 0,

    pub fn demander(s: *Simulation, applique: []const bool, etape: Etape) !Reponse {
        s.total += 1;
        if (etape == .recherche) {
            s.recherches += 1;
            if (s.doute > 0 and s.recherches % s.doute == 0) return .inconnu;
        }
        return if (s.casse(s, applique)) .casse else .marche;
    }

    fn seul(s: *const Simulation, x: []const bool) bool {
        return x[s.a];
    }
    fn ensemble(s: *const Simulation, x: []const bool) bool {
        return x[s.a] and x[s.b];
    }
    fn chacun(s: *const Simulation, x: []const bool) bool {
        return x[s.a] or x[s.b];
    }
    fn toujours(_: *const Simulation, _: []const bool) bool {
        return true;
    }
    fn jamais(_: *const Simulation, _: []const bool) bool {
        return false;
    }
};

/// `n` changements sur des éléments distincts, groupés par `par_groupe`.
fn probleme(arena: Allocator, n: usize, par_groupe: usize) !Probleme {
    const element = try arena.alloc(u32, n);
    const groupe = try arena.alloc(u32, n);
    const prioritaire = try arena.alloc(bool, n);
    for (0..n) |i| {
        element[i] = @intCast(i);
        groupe[i] = @intCast(i / par_groupe);
        prioritaire[i] = false;
    }
    return .{ .element = element, .groupe = groupe, .prioritaire = prioritaire };
}

test "un coupable : toutes les positions, quels que soient les groupes" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    for ([_]usize{ 1, 2, 3, 50, 64, 65 }) |n| for ([_]usize{ 1, 3, 7, 40 }) |par_groupe| for (0..n) |x| {
        defer _ = arena_.reset(.retain_capacity);
        const arena = arena_.allocator();
        var s: Simulation = .{ .casse = Simulation.seul, .a = x };
        const c = try enqueter(arena, try probleme(arena, n, par_groupe), &s, false);
        try testing.expectEqualSlices(usize, &.{x}, c.trouve.coupables);
        try testing.expect(c.trouve.verifie);
        try testing.expect(s.recherches <= essaisPour(n));
        // Deux contrôles et une vérification en plus.
        try testing.expectEqual(s.recherches + 3, s.total);
    };
    try testing.expectEqual(6, essaisPour(50));
}

test "deux changements qui cassent ensemble : les 1 225 paires parmi 50" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    for (0..50) |a| for (a + 1..50) |b| {
        defer _ = arena_.reset(.retain_capacity);
        const arena = arena_.allocator();
        var s: Simulation = .{ .casse = Simulation.ensemble, .a = a, .b = b };
        const c = try enqueter(arena, try probleme(arena, 50, 3), &s, true);
        try testing.expectEqualSlices(usize, &.{b}, c.trouve.coupables);
        try testing.expectEqual(a, c.trouve.complice.?);
        try testing.expect(s.total <= 3 + 6 + 1 + 6);
    };
}

test "deux coupables indépendants : les 1 225 paires parmi 50" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    for (0..50) |a| for (a + 1..50) |b| {
        defer _ = arena_.reset(.retain_capacity);
        const arena = arena_.allocator();
        var s: Simulation = .{ .casse = Simulation.chacun, .a = a, .b = b };
        const c = try enqueter(arena, try probleme(arena, 50, 1), &s, true);
        try testing.expectEqualSlices(usize, &.{ a, b }, c.trouve.coupables);
        try testing.expect(s.total <= 2 + 2 * (6 + 1));
    };
}

test "changements de l'application visée examinés d'abord" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const arena = arena_.allocator();
    const p = try probleme(arena, 50, 1);
    const prioritaire = @constCast(p.prioritaire);
    for ([_]usize{ 5, 20, 21, 40 }) |i| prioritaire[i] = true;

    var dedans: Simulation = .{ .casse = Simulation.seul, .a = 21 };
    try testing.expectEqualSlices(usize, &.{21}, (try enqueter(arena, p, &dedans, false)).trouve.coupables);
    try testing.expectEqual(2, dedans.recherches);

    var dehors: Simulation = .{ .casse = Simulation.seul, .a = 30 };
    try testing.expectEqualSlices(usize, &.{30}, (try enqueter(arena, p, &dehors, false)).trouve.coupables);
    try testing.expect(dehors.total <= 1 + 2 + 6 + 1);
}

test "coupable suivi d'autres changements sur le même fichier" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const arena = arena_.allocator();
    // Un seul fichier modifié 8 fois ; la version 3 casse, les suivantes gardent le défaut.
    var element: [8]u32 = @splat(0);
    const groupe = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7 };
    const prioritaire: [8]bool = @splat(true);
    var s: Simulation = .{ .casse = struct {
        fn f(_: *const Simulation, x: []const bool) bool {
            var version: usize = 0;
            for (x, 1..) |oui, v| if (oui) {
                version = v;
            };
            return version >= 3;
        }
    }.f };
    const c = try enqueter(arena, .{ .element = &element, .groupe = &groupe, .prioritaire = &prioritaire }, &s, false);
    try testing.expectEqualSlices(usize, &.{2}, c.trouve.coupables);
    try testing.expect(c.trouve.verifie);
}

test "rien à trouver dans les réglages" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const arena = arena_.allocator();
    const p = try probleme(arena, 10, 1);
    var toujours: Simulation = .{ .casse = Simulation.toujours };
    try testing.expectEqual(.ailleurs, std.meta.activeTag(try enqueter(arena, p, &toujours, false)));
    var jamais: Simulation = .{ .casse = Simulation.jamais };
    try testing.expectEqual(.non_reproduit, std.meta.activeTag(try enqueter(arena, p, &jamais, false)));
}

test "sans réponse : un voisin est essayé, et la zone annoncée contient toujours le coupable" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    for (1..5) |doute| for (0..50) |x| {
        defer _ = arena_.reset(.retain_capacity);
        const arena = arena_.allocator();
        var s: Simulation = .{ .casse = Simulation.seul, .a = x, .doute = doute };
        switch (try enqueter(arena, try probleme(arena, 50, 1), &s, false)) {
            .trouve => |t| try testing.expectEqualSlices(usize, &.{x}, t.coupables),
            .zone => |zone| {
                try testing.expect(std.mem.findScalar(usize, zone, x) != null);
                // Une réponse sur deux suffit à ne laisser que quelques suspects.
                if (doute > 1) try testing.expect(zone.len <= 4);
            },
            else => return error.MauvaiseConclusion,
        }
        try testing.expect(s.total <= 3 + 6 + doutes_max + 5);
    };
}

test "panne capricieuse : jamais de boucle sans fin" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const Hasard = struct {
        r: std.Random,
        total: usize = 0,
        pub fn demander(h: *@This(), _: []const bool, _: Etape) !Reponse {
            h.total += 1;
            return h.r.enumValue(Reponse);
        }
    };
    var generateur: std.Random.DefaultPrng = .init(7);
    for (0..3000) |_| {
        defer _ = arena_.reset(.retain_capacity);
        const arena = arena_.allocator();
        var h: Hasard = .{ .r = generateur.random() };
        _ = try enqueter(arena, try probleme(arena, 20, 2), &h, true);
        try testing.expect(h.total < 200);
    }
}
