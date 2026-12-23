const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sqlite = b.dependency("sqlite", .{ .target = target, .optimize = optimize });
    const gobject = b.dependency("gobject", .{ .target = target, .optimize = optimize });
    const noyau = b.createModule(.{
        .root_source_file = b.path("../src/noyau.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "sqlite", .module = sqlite.module("sqlite") }},
    });
    const exe = b.addExecutable(.{ .name = "whodunnix-fenetre", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "noyau", .module = noyau },
            .{ .name = "adw", .module = gobject.module("adw1") },
            .{ .name = "gtk", .module = gobject.module("gtk4") },
            .{ .name = "gdk", .module = gobject.module("gdk4") },
            .{ .name = "gio", .module = gobject.module("gio2") },
            .{ .name = "gobject", .module = gobject.module("gobject2") },
            .{ .name = "glib", .module = gobject.module("glib2") },
        },
    }) });
    b.installArtifact(exe);

    // Entrée de menu et icône.
    const nom = "io.github.whodunnix.Whodunnix";
    b.installFile("donnees/" ++ nom ++ ".desktop", "share/applications/" ++ nom ++ ".desktop");
    b.installFile("donnees/" ++ nom ++ ".svg", "share/icons/hicolor/scalable/apps/" ++ nom ++ ".svg");
}
