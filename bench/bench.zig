//! `bench <fac> <budgets.zon>`: times a ReleaseSafe fac against the budgets
//! in budgets.zon and fails when a median is over its budget (ROADMAP.md
//! Q3.1). Floats are fine here: these are measurements, not the model.

const std = @import("std");
const fac = @import("fac");

/// Budgets in milliseconds, read from budgets.zon.
const Budgets = struct {
    decode_ms: f64,
    map_decode_ms: f64,
    help_cold_ms: f64,
    recipe_cold_ms: f64,
    resources_cold_ms: f64,
};

const warmup_runs = 2;
const measured_runs = 15;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {}; // The exit code still reports the result.

    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        try out.writeAll("usage: bench <fac> <budgets.zon>\n");
        return 2;
    }
    const fac_path = args[1];
    const source = try std.Io.Dir.cwd().readFileAllocOptions(io, args[2], arena, .limited(64 * 1024), .of(u8), 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const budgets = std.zon.parse.fromSlice(Budgets, .{
        .gpa = init.gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| {
        if (err == error.ParseZon) diagnostics.log(args[2]);
        return err;
    };

    // The map decodes against a catalog, so decode one first, untimed.
    var catalog_arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer catalog_arena.deinit();
    var docs_diagnostic: fac.docs.Diagnostic = .{};
    const catalog = try fac.docs.decode(catalog_arena.allocator(), fac.dataset, &docs_diagnostic);

    const results = [_]Result{
        try measure(io, "decode dataset (in process)", budgets.decode_ms, decodeOnce, .{init.gpa}),
        try measure(io, "decode map (in process)", budgets.map_decode_ms, decodeMapOnce, .{ init.gpa, &catalog }),
        try measure(io, "fac help (cold process)", budgets.help_cold_ms, runFac, .{ init.gpa, io, fac_path, &.{"help"} }),
        try measure(io, "fac recipe (cold process)", budgets.recipe_cold_ms, runFac, .{ init.gpa, io, fac_path, &.{ "recipe", "iron-plate" } }),
        try measure(io, "fac resources (cold process)", budgets.resources_cold_ms, runFac, .{ init.gpa, io, fac_path, &.{"resources"} }),
    };

    try out.print("{s: <30}{s: >11}{s: >11}{s: >11}  result\n", .{ "benchmark", "median", "min", "budget" });
    var over: usize = 0;
    for (results) |r| {
        const ok = r.median_ms <= r.budget_ms;
        if (!ok) over += 1;
        try out.print("{s: <30}{d: >8.2} ms{d: >8.2} ms{d: >8.2} ms  {s}\n", .{
            r.name, r.median_ms, r.min_ms, r.budget_ms, if (ok) "ok" else "OVER BUDGET",
        });
    }
    try out.print("ReleaseSafe, {d} runs each after {d} warmup runs.\n", .{ measured_runs, warmup_runs });
    return if (over == 0) 0 else 1;
}

const Result = struct {
    name: []const u8,
    median_ms: f64,
    min_ms: f64,
    budget_ms: f64,
};

fn measure(io: std.Io, name: []const u8, budget_ms: f64, comptime func: anytype, args: anytype) !Result {
    for (0..warmup_runs) |_| try @call(.auto, func, args);
    var samples: [measured_runs]f64 = undefined;
    for (&samples) |*sample| {
        const start = std.Io.Timestamp.now(io, .awake);
        try @call(.auto, func, args);
        const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake));
        sample.* = @as(f64, @floatFromInt(elapsed.nanoseconds)) / std.time.ns_per_ms;
    }
    std.mem.sort(f64, &samples, {}, std.sort.asc(f64));
    return .{ .name = name, .median_ms = samples[measured_runs / 2], .min_ms = samples[0], .budget_ms = budget_ms };
}

fn decodeMapOnce(gpa: std.mem.Allocator, catalog: *const fac.catalog.Catalog) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diagnostic: fac.mapdata.Diagnostic = .{};
    const map = try fac.mapdata.decode(arena.allocator(), fac.map_dataset, catalog.items, &diagnostic);
    std.mem.doNotOptimizeAway(map.nodes.len);
}

fn decodeOnce(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diagnostic: fac.docs.Diagnostic = .{};
    const data = try fac.docs.decode(arena.allocator(), fac.dataset, &diagnostic);
    std.mem.doNotOptimizeAway(data.recipes.len);
}

fn runFac(gpa: std.mem.Allocator, io: std.Io, fac_path: []const u8, args: []const []const u8) !void {
    var argv: [8][]const u8 = undefined;
    argv[0] = fac_path;
    @memcpy(argv[1..][0..args.len], args);
    const result = try std.process.run(gpa, io, .{ .argv = argv[0 .. args.len + 1] });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) return error.FacFailed;
}
