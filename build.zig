const std = @import("std");

/// Steps, from fastest to broadest:
///   zig build              build zig-out/bin/fac
///   zig build test         unit, property, and real-data tests
///   zig build e2e          run the built fac against tests/e2e golden files
///   zig build verify       format check, build, test, and e2e: the done gate
///   zig build bench        ReleaseSafe timings against bench/budgets.zon
///   zig build chaos        fac-view's frame, no window, as a world of
///                          factories grows, against bench/chaos_budgets.zon
///   zig build dist-linux   a static Linux x86_64 fac in zig-out/dist
///   zig build ir           regenerate src/data/fac.zon from bootstrap/
///   zig build ir-check     fail if src/data/fac.zon is stale against bootstrap/
/// `-Dupdate-golden` makes `e2e` rewrite the golden files instead of
/// comparing them (ROADMAP.md Q5.3: read the diff afterwards). Only the two
/// `ir` steps read bootstrap/; everything else builds from the committed IR.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const update_golden = b.option(bool, "update-golden", "Rewrite e2e golden files from the current output") orelse false;

    // Named, so a package that depends on fac (`view/`, fac-view) imports
    // the same `fac` and `dataset` modules the binary does.
    const fac_module = b.addModule("fac", .{
        .root_source_file = b.path("src/fac.zig"),
        .target = target,
        .optimize = optimize,
    });
    const dataset_module = b.addModule("dataset", .{
        .root_source_file = b.path("src/data/dataset.zig"),
        .target = target,
        .optimize = optimize,
    });
    dataset_module.addImport("fac", fac_module);
    const exe = facExe(b, fac_module, target, optimize);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Build and run fac").dependOn(&run_cmd.step);

    // A Linux build to hand to another machine: static (musl), ReleaseSafe,
    // stripped, whatever -Dtarget and -Doptimize say.
    const linux_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl });
    const linux_exe = facExe(b, facModule(b, linux_target, .safe), linux_target, .safe);
    linux_exe.root_module.strip = true;
    const install_linux = b.addInstallArtifact(linux_exe, .{
        .dest_dir = .{ .override = .{ .custom = "dist" } },
        .dest_sub_path = "fac-linux-x86_64",
    });
    b.step("dist-linux", "Build zig-out/dist/fac-linux-x86_64: static, ReleaseSafe, stripped").dependOn(&install_linux.step);

    // Step 0: fac-ir compiles the originals in bootstrap/ (local, not
    // committed) into the IR, src/data/fac.zon (committed). fac imports the
    // IR at compile time (CLAUDE.md, Data).
    const ir_tool = b.addExecutable(.{
        .name = "fac-ir",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ir/main.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    ir_tool.root_module.addImport("fac", facModule(b, b.graph.host, .safe));
    const generate = b.addRunArtifact(ir_tool);
    generate.addFileArg2(b.path("bootstrap/docs.json"), .{});
    generate.addFileArg2(b.path("bootstrap/mapdata.json"), .{});
    const generated = generate.addOutputFileArg2("fac.zon", .{});
    const update_ir = b.addUpdateSourceFiles();
    update_ir.addCopyFileToSource(generated, ir_path);
    b.step("ir", "Regenerate " ++ ir_path ++ " from bootstrap/ (read its diff)").dependOn(&update_ir.step);
    const check_ir = b.addRunArtifact(ir_tool);
    check_ir.addFileArg2(b.path("bootstrap/docs.json"), .{});
    check_ir.addFileArg2(b.path("bootstrap/mapdata.json"), .{});
    check_ir.addFileArg2(b.path(ir_path), .{});
    check_ir.addArg("--check");
    b.step("ir-check", "Fail if " ++ ir_path ++ " is stale against bootstrap/").dependOn(&check_ir.step);

    // Unit, property, and real-data tests.
    const test_step = b.step("test", "Run unit, property, and real-data tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fac_module })).step);
    const data_tests = b.createModule(.{
        .root_source_file = b.path("src/dataset_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    data_tests.addImport("fac", fac_module);
    data_tests.addImport("dataset", datasetModule(b, fac_module, target, optimize));
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = data_tests })).step);

    // End-to-end: the built binary against golden transcripts.
    const runner = b.addExecutable(.{
        .name = "e2e-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/e2e/runner.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    const run_e2e = b.addRunArtifact(runner);
    run_e2e.addArtifactArg2(exe, .{});
    run_e2e.addFileArg2(b.path("tests/e2e/cases.zon"), .{});
    run_e2e.addDirectoryArg2(b.path("tests/e2e/golden"), .{});
    if (update_golden) run_e2e.addArg("--update");
    // Docs that quote fac's output, checked against the golden files.
    run_e2e.addFileArg2(b.path("README.md"), .{});
    run_e2e.addFileArg2(b.path(".claude/skills/play/SKILL.md"), .{});
    // The feature map: every case under the feature it tests, and quotes.
    run_e2e.addFileArg2(b.path("docs/features.md"), .{ .prefix = "--features=" });
    run_e2e.has_side_effects = true;
    const e2e_step = b.step("e2e", "Run the built fac against tests/e2e golden files");
    e2e_step.dependOn(&run_e2e.step);

    const fmt = b.addFmt(.{ .paths = b.pathList(&.{ "build.zig", "src", "tests", "bench" }), .check = true });
    b.step("fmt", "Check formatting").dependOn(&fmt.step);

    const verify = b.step("verify", "Format check, build, tests, and e2e: the gate before calling work done");
    verify.dependOn(&fmt.step);
    verify.dependOn(b.getInstallStep());
    verify.dependOn(test_step);
    verify.dependOn(e2e_step);

    // Performance: always ReleaseSafe, the mode fac ships in, whatever
    // -Doptimize says, so budgets compare like with like (Q3.1).
    const bench_fac_module = facModule(b, b.graph.host, .safe);
    const bench_exe = facExe(b, bench_fac_module, b.graph.host, .safe);
    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/bench.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    bench.root_module.addImport("fac", bench_fac_module);
    bench.root_module.addImport("dataset", datasetModule(b, bench_fac_module, b.graph.host, .safe));
    const run_bench = b.addRunArtifact(bench);
    run_bench.addArtifactArg2(bench_exe, .{});
    run_bench.addFileArg2(b.path("bench/budgets.zon"), .{});
    run_bench.addFileArg2(b.path("bench/world.state"), .{});
    run_bench.has_side_effects = true;
    b.step("bench", "Time fac (ReleaseSafe) against bench/budgets.zon").dependOn(&run_bench.step);

    // fac-view's frame with no window, as factories spawn all over the map
    // and the camera flies (`src/view/chaos.zig`). Arguments after `--`
    // go to it: `zig build chaos -- --sizes 0,100 --csv frames.csv`.
    const chaos = b.addExecutable(.{
        .name = "chaos",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/chaos.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    chaos.root_module.addImport("fac", bench_fac_module);
    chaos.root_module.addImport("dataset", datasetModule(b, bench_fac_module, b.graph.host, .safe));
    const run_chaos = b.addRunArtifact(chaos);
    run_chaos.addFileArg2(b.path("bench/chaos_budgets.zon"), .{});
    run_chaos.addPassthruArgs();
    run_chaos.has_side_effects = true;
    b.step("chaos", "Time fac-view's frame (ReleaseSafe, no window) as a world of factories grows").dependOn(&run_chaos.step);
}

/// The IR, committed: fac's only data at build and run time.
const ir_path = "src/data/fac.zon";

fn facModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/fac.zig"),
        .target = target,
        .optimize = optimize,
    });
}

/// The IR compiled in, as `@import("dataset").dataset`.
fn datasetModule(b: *std.Build, fac_module: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/data/dataset.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("fac", fac_module);
    return module;
}

fn facExe(b: *std.Build, fac_module: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "fac",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("fac", fac_module);
    exe.root_module.addImport("dataset", datasetModule(b, fac_module, target, optimize));
    return exe;
}
