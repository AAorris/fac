const std = @import("std");

/// Steps, from fastest to broadest:
///   zig build              build zig-out/bin/fac and zig-out/bin/fac-docs
///   zig build test         unit, property, and real-dataset tests
///   zig build e2e          run the built fac against tests/e2e golden files
///   zig build verify       format check, build, test, and e2e: the done gate
///   zig build bench        ReleaseSafe timings against bench/budgets.zon
///   zig build dist-linux   a static Linux x86_64 fac in zig-out/dist
/// `-Dupdate-golden` makes `e2e` rewrite the golden files instead of
/// comparing them (ROADMAP.md Q5.3: read the diff afterwards).
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const update_golden = b.option(bool, "update-golden", "Rewrite e2e golden files from the current output") orelse false;

    // Step 0: the docs processor runs on the build host and turns the game's
    // docs.json into the dataset fac embeds. The file is copied into the
    // gitignored bootstrap/ folder, never committed (CLAUDE.md, Data).
    const docs_json = b.path("bootstrap/docs.json");
    const processor = b.addExecutable(.{
        .name = "fac-docs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/docs_processor/main.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    b.installArtifact(processor);
    const process_docs = b.addRunArtifact(processor);
    process_docs.addFileArg2(docs_json, .{});
    const dataset = process_docs.addOutputFileArg2("dataset", .{});

    const fac_module = facModule(b, target, optimize, dataset);
    const exe = facExe(b, fac_module, target, optimize);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Build and run fac").dependOn(&run_cmd.step);

    // A Linux build to hand to another machine: static (musl), ReleaseSafe,
    // stripped, whatever -Dtarget and -Doptimize say. It embeds the
    // bootstrap data, so it is a private artifact, never a public release.
    const linux_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl });
    const linux_exe = facExe(b, facModule(b, linux_target, .safe, dataset), linux_target, .safe);
    linux_exe.root_module.strip = true;
    const install_linux = b.addInstallArtifact(linux_exe, .{
        .dest_dir = .{ .override = .{ .custom = "dist" } },
        .dest_sub_path = "fac-linux-x86_64",
    });
    b.step("dist-linux", "Build zig-out/dist/fac-linux-x86_64: static, ReleaseSafe, stripped").dependOn(&install_linux.step);

    // Unit, property, and real-dataset tests.
    const test_step = b.step("test", "Run unit, property, and real-dataset tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fac_module })).step);
    const processor_tests = b.addTest(.{ .root_module = processor.root_module });
    test_step.dependOn(&b.addRunArtifact(processor_tests).step);
    // The build's dataset is what the processor makes of docs.json.
    const pipeline_module = b.createModule(.{
        .root_source_file = b.path("src/docs_processor/pipeline_test.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    pipeline_module.addAnonymousImport("input", .{ .root_source_file = docs_json });
    pipeline_module.addAnonymousImport("output", .{ .root_source_file = dataset });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = pipeline_module })).step);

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
    const bench_fac_module = facModule(b, b.graph.host, .safe, dataset);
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
    const run_bench = b.addRunArtifact(bench);
    run_bench.addArtifactArg2(bench_exe, .{});
    run_bench.addFileArg2(b.path("bench/budgets.zon"), .{});
    run_bench.has_side_effects = true;
    b.step("bench", "Time fac (ReleaseSafe) against bench/budgets.zon").dependOn(&run_bench.step);
}

fn facModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, dataset: std.Build.LazyPath) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/fac.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addAnonymousImport("dataset", .{ .root_source_file = dataset });
    // The map is embedded as is; compaction (ROADMAP step 0) will cover it too.
    module.addAnonymousImport("mapdata", .{ .root_source_file = b.path("bootstrap/mapdata.json") });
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
    return exe;
}
