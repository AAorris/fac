const std = @import("std");

/// fac-view, a window on fac: the map's nodes and a plan's floor in 3D,
/// driven by the mouse or by a script of commands.
///   zig build              build zig-out/bin/fac-view
///   zig build run -- ...   build and run it
///   zig build shots        run scripts/*.txt; PNGs land in zig-out/shots
///   zig build test         its unit tests
/// It is its own package so fac's build fetches nothing and needs no
/// graphics libraries; this one depends on fac by path and on sokol.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const fac_dep = b.dependency("fac", .{ .target = target, .optimize = optimize });
    const sokol_dep = b.dependency("sokol", .{});

    const sokol_h = b.addTranslateC(.{
        .root_source_file = b.path("src/sokol.h"),
        .target = target,
        .optimize = optimize,
    });
    sokol_h.addIncludePath(sokol_dep.path(""));
    sokol_h.defineCMacro("SOKOL_GLCORE", "1");

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("fac", fac_dep.module("fac"));
    module.addImport("dataset", fac_dep.module("dataset"));
    module.addImport("c", sokol_h.createModule());
    // The map's ground: heights over the whole map, from a heightmap by
    // terrain/terrain.py, which fac-view cuts into plates.
    module.addAnonymousImport("terrain_heights", .{ .root_source_file = b.path("terrain/ground.u8") });
    module.addIncludePath(sokol_dep.path(""));
    module.addIncludePath(b.path("src"));
    module.addCSourceFile(.{ .file = b.path("src/sokol.c"), .flags = &.{"-DSOKOL_GLCORE"} });
    switch (target.result.os.tag) {
        .windows => for ([_][]const u8{ "kernel32", "user32", "gdi32", "ole32", "shell32" }) |lib| module.linkSystemLibrary(lib, .{}),
        .linux => for ([_][]const u8{ "X11", "Xi", "Xcursor", "GL", "dl", "pthread", "m" }) |lib| module.linkSystemLibrary(lib, .{}),
        else => {},
    }

    // The terrain lines up with the map: no window, no sokol.
    const terrain_tests = b.createModule(.{
        .root_source_file = b.path("src/terrain_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    terrain_tests.addImport("fac", fac_dep.module("fac"));
    terrain_tests.addImport("dataset", fac_dep.module("dataset"));
    terrain_tests.addAnonymousImport("terrain_heights", .{ .root_source_file = b.path("terrain/ground.u8") });
    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = terrain_tests }));

    const exe = b.addExecutable(.{ .name = "fac-view", .root_module = module });
    b.installArtifact(exe);

    // From the repository root, so a person's run reads and saves the
    // same fac.state that fac does there.
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path(".."));
    run.addPassthruArgs();
    b.step("run", "Build and run fac-view").dependOn(&run.step);

    // The window's own logic that needs no window, like the command bar.
    // And the terrain's check that it lines up with the map's nodes.
    const tests = b.addTest(.{ .root_module = module });
    const test_step = b.step("test", "Run fac-view's unit tests and check the terrain lines up with the map's nodes");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&run_tests.step);

    // fac beside fac-view, so `fac map --ui` in zig-out/bin finds it.
    b.installArtifact(fac_dep.artifact("fac"));

    // Each script runs in zig-out, so its shots land in zig-out/shots, with
    // a state log (and a design file) of its own started empty each run,
    // so nothing touches the player's and a save logs the same every run.
    const shots = b.step("shots", "Run scripts/*.txt with fac-view; PNGs land in zig-out/shots");
    for ([_]struct { name: []const u8, args: []const []const u8 }{
        .{ .name = "map", .args = &.{"map"} },
        .{ .name = "floor", .args = &.{"map"} },
        .{ .name = "iso", .args = &.{"map"} },
        .{ .name = "spine", .args = &.{"map"} },
        .{ .name = "design", .args = &.{ "design", "shots/rip.design", "rip", "5", "--new-design" } },
        .{ .name = "scout", .args = &.{ "design", "shots/hmf.design", "heavy modular frame", "1", "--new-design" } },
        .{ .name = "world", .args = &.{"map"} },
        .{ .name = "scene", .args = &.{"map"} },
        .{ .name = "terrain", .args = &.{"map"} },
        .{ .name = "balance", .args = &.{"map"} },
        .{ .name = "rails", .args = &.{"map"} },
        .{ .name = "lines", .args = &.{"map"} },
        .{ .name = "enter", .args = &.{"map"} },
        .{ .name = "play", .args = &.{"map"} },
        .{ .name = "sheet", .args = &.{"map"} },
        .{ .name = "climb", .args = &.{"map"} },
        .{ .name = "guide", .args = &.{"map"} },
    }) |script| {
        const shot = b.addRunArtifact(exe);
        shot.setCwd(.{ .relative = .{ .base = .install_prefix } });
        shot.addArgs(script.args);
        shot.addArg("--new-state");
        _ = shot.addOutputFileArg2(b.fmt("{s}.state", .{script.name}), .{});
        shot.addArg("--script");
        shot.addFileArg2(b.path(b.fmt("scripts/{s}.txt", .{script.name})), .{});
        shot.has_side_effects = true;
        shot.step.dependOn(b.getInstallStep());
        shots.dependOn(&shot.step);
    }
}
