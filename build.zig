const std = @import("std");
const zon = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const sqlite = b.dependency("sqlite", .{ .target = target, .optimize = optimize });

    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "sqlite", .module = sqlite.module("sqlite") },
            .{ .name = "options", .module = options.createModule() },
        },
    });

    const exe = b.addExecutable(.{ .name = "whodunnix", .root_module = module });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Lancer whodunnix").dependOn(&run.step);

    // Service root, séparé du reste : seul le noyau peut nommer le programme qui modifie un fichier.
    const auteurs = b.addExecutable(.{ .name = "whodunnix-auteurs", .root_module = b.createModule(.{
        .root_source_file = b.path("src/auteurs_service.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    b.step("auteurs", "Construire le service whodunnix-auteurs").dependOn(&b.addInstallArtifact(auteurs, .{}).step);

    const tests = b.addTest(.{ .root_module = module });
    const etape_tests = b.step("test", "Lancer les tests");
    etape_tests.dependOn(&b.addRunArtifact(tests).step);
    // Les tests ne compilent pas `main` : on vérifie aussi que le programme se construit.
    etape_tests.dependOn(&exe.step);
    etape_tests.dependOn(&auteurs.step);

    // Le bac à sable et les enquêtes se testent avec le vrai programme, dans un faux dossier personnel.
    for ([_][]const u8{ "isolation", "enquete", "restaurer", "scenario-50", "auteurs" }) |nom| {
        const script = b.addSystemCommand(&.{"sh"});
        script.addFileArg(b.path(b.fmt("tests/{s}.sh", .{nom})));
        script.addArtifactArg(exe);
        _ = script.addOutputDirectoryArg(nom);
        script.addFileInput(b.path("tests/temoin.sh"));
        etape_tests.dependOn(&script.step);
    }
}
