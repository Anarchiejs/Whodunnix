//! Ce que l'interface graphique utilise de Whodunnix.

const std = @import("std");
const Io = std.Io;

pub const apps = @import("apps.zig");
pub const bac = @import("bac.zig");
pub const balayage = @import("balayage.zig");
pub const conduite = @import("conduite.zig");
pub const dates = @import("dates.zig");
pub const dconf = @import("dconf.zig");
pub const depot = @import("depot.zig");
pub const historique = @import("historique.zig");
pub const paquets = @import("paquets.zig");
pub const recherche = @import("recherche.zig");
pub const restaurer = @import("restaurer.zig");

/// Tout ce qui reste ouvert pendant que la fenêtre est affichée.
pub const Session = struct {
    io: Io,
    env: *const std.process.Environ.Map,
    d: depot.Depot,
    chemin_depot: []const u8,
    config: Io.Dir,
    chemin_config: []const u8,

    pub fn ouvrir(arena: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) !Session {
        const chemin_depot = try std.fs.path.join(arena, &.{ try dossier(arena, env, "XDG_DATA_HOME", ".local/share"), "whodunnix" });
        const chemin_config = try dossier(arena, env, "XDG_CONFIG_HOME", ".config");
        const config = try Io.Dir.cwd().openDir(io, chemin_config, .{ .iterate = true });
        errdefer config.close(io);
        return .{
            .io = io,
            .env = env,
            .d = try .ouvrir(arena, io, chemin_depot, false),
            .chemin_depot = chemin_depot,
            .config = config,
            .chemin_config = try Io.Dir.cwd().realPathFileAlloc(io, chemin_config, arena),
        };
    }

    pub fn fermer(s: *Session) void {
        s.d.fermer();
        s.config.close(s.io);
    }

    pub fn creerBac(s: *Session, arena: std.mem.Allocator, reseau: bool, ecran_separe: bool) !bac.Bac {
        const maison = s.env.get("HOME") orelse return error.SansDossierPersonnel;
        return .creer(arena, s.io, .{
            .config = s.chemin_config,
            .maison = try Io.Dir.cwd().realPathFileAlloc(s.io, maison, arena),
            .travail = s.env.get("XDG_RUNTIME_DIR") orelse s.chemin_depot,
            .env = s.env,
            .reseau = reseau,
            .ecran_separe = ecran_separe,
        });
    }

    /// Les règles sont relues à chaque fois : l'utilisateur a pu les changer entre-temps.
    pub fn socle(s: *Session, arena: std.mem.Allocator) !restaurer.Socle {
        var ligne: usize = 0;
        return .{
            .arena = arena,
            .io = s.io,
            .d = &s.d,
            .racine = s.config,
            .chemin_racine = s.chemin_config,
            .regles = try balayage.chargerRegles(arena, s.io, s.config, &ligne),
            .lecteur = .{
                .config = s.chemin_config,
                .env = s.env,
                .profil = try std.fs.path.join(arena, &.{ s.chemin_depot, depot.nom_profil }),
            },
        };
    }
};

fn dossier(arena: std.mem.Allocator, env: *const std.process.Environ.Map, variable: []const u8, defaut: []const u8) ![]const u8 {
    if (env.get(variable)) |chemin| if (std.fs.path.isAbsolute(chemin)) return chemin;
    return std.fs.path.join(arena, &.{ env.get("HOME") orelse return error.SansDossierPersonnel, defaut });
}
