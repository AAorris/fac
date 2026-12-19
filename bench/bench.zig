//! `bench <fac> <budgets.zon>`: times a ReleaseSafe fac against the budgets
//! in budgets.zon and fails when a median is over its budget (ROADMAP.md
//! Q3.1). Floats are fine here: these are measurements, not the model.

const std = @import("std");
const fac = @import("fac");
const dataset = @import("dataset").dataset;

/// Budgets in milliseconds, read from budgets.zon.
const Budgets = struct {
    catalog_init_ms: f64,
    help_cold_ms: f64,
    recipe_cold_ms: f64,
    resources_cold_ms: f64,
    plan_every_item_ms: f64,
    suggest_every_item_ms: f64,
    plan_hmf_cold_ms: f64,
    plan_acu_cold_ms: f64,
    plan_goals_cold_ms: f64,
    floor_hmf_cold_ms: f64,
    floor_hmf_anneal_cold_ms: f64,
    floor_hmf_spring_cold_ms: f64,
    line_best_hmf_ms: f64,
    layout_floor_line_hmf_ms: f64,
    scout_hmf_ms: f64,
    world_four_cold_ms: f64,
};

const warmup_runs = 2;
const measured_runs = 15;
/// A case over budget is measured again, up to this many times in all, and
/// keeps its best median. A machine that slows for a moment (on a shared
/// host, now and then a case runs 1.5 times slower for tens of
/// milliseconds) then fails no budget, while a real regression fails every
/// attempt.
const max_attempts = 3;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {}; // The exit code still reports the result.

    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        try out.writeAll("usage: bench <fac> <budgets.zon> <world.state>\n");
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

    const results = [_]Result{
        try measure(io, "catalog from the IR (in process)", budgets.catalog_init_ms, catalogOnce, .{init.gpa}),
        try measure(io, "fac help (cold process)", budgets.help_cold_ms, runFac, .{ init.gpa, io, fac_path, &.{"help"} }),
        try measure(io, "fac recipe (cold process)", budgets.recipe_cold_ms, runFac, .{ init.gpa, io, fac_path, &.{ "recipe", "iron-plate" } }),
        try measure(io, "fac resources (cold process)", budgets.resources_cold_ms, runFac, .{ init.gpa, io, fac_path, &.{"resources"} }),
        try measure(io, "plan every item (in process)", budgets.plan_every_item_ms, planEveryItem, .{init.gpa}),
        try measure(io, "suggest each item (in process)", budgets.suggest_every_item_ms, suggestEveryItem, .{init.gpa}),
        // No log at this path, so the plan runs under an empty state.
        try measure(io, "fac plan HMF (cold process)", budgets.plan_hmf_cold_ms, runFac, .{ init.gpa, io, fac_path, &.{ "plan", "heavy modular frame", "1", "--json", "--state", "bench-no-such.state" } }),
        try measure(io, "fac plan ACU (cold process)", budgets.plan_acu_cold_ms, runFac, .{ init.gpa, io, fac_path, &.{ "plan", "adaptive control unit", "1", "--json", "--state", "bench-no-such.state" } }),
        // Three goals in one plan, as a milestone asks.
        try measure(io, "fac plan 3 goals (cold process)", budgets.plan_goals_cold_ms, runFac, .{ init.gpa, io, fac_path, &.{ "plan", "heavy modular frame", "1", "computer", "2", "smart plating", "2", "--json", "--state", "bench-no-such.state" } }),
        // A floor in columns, then packed: each packer tries six fills.
        try measure(io, "fac layout floor HMF (cold)", budgets.floor_hmf_cold_ms, runFac, .{ init.gpa, io, fac_path, &.{ "layout", "floor", "heavy modular frame", "1", "--json", "--state", "bench-no-such.state" } }),
        try measure(io, "floor HMF --pack anneal (cold)", budgets.floor_hmf_anneal_cold_ms, runFac, .{ init.gpa, io, fac_path, &.{ "layout", "floor", "heavy modular frame", "1", "--pack", "anneal", "--json", "--state", "bench-no-such.state" } }),
        try measure(io, "floor HMF --pack spring (cold)", budgets.floor_hmf_spring_cold_ms, runFac, .{ init.gpa, io, fac_path, &.{ "layout", "floor", "heavy modular frame", "1", "--pack", "spring", "--json", "--state", "bench-no-such.state" } }),
        // A design's line, as the view asks it each time the line moves.
        try measure(io, "line best HMF (in process)", budgets.line_best_hmf_ms, lineBestHmf, .{init.gpa}),
        try measure(io, "floor on a line HMF (in process)", budgets.layout_floor_line_hmf_ms, layoutFloorLineHmf, .{init.gpa}),
        try measure(io, "scout HMF, 1 km (in process)", budgets.scout_hmf_ms, scoutHmf, .{init.gpa}),
        // Four factories from a playthrough, each planned and laid out.
        try measure(io, "fac world, 4 factories (cold)", budgets.world_four_cold_ms, runFac, .{ init.gpa, io, fac_path, &.{ "world", "--json", "--state", args[3] } }),
    };

    try out.print("{s: <34}{s: >11}{s: >11}{s: >11}  result\n", .{ "benchmark", "median", "min", "budget" });
    var over: usize = 0;
    for (results) |r| {
        const ok = r.median_ms <= r.budget_ms;
        if (!ok) over += 1;
        try out.print("{s: <34}{d: >8.2} ms{d: >8.2} ms{d: >8.2} ms  {s}", .{
            r.name, r.median_ms, r.min_ms, r.budget_ms, if (ok) "ok" else "OVER BUDGET",
        });
        if (r.attempts > 1) try out.print(" (best of {d} attempts)", .{r.attempts});
        try out.writeByte('\n');
    }
    try out.print("ReleaseSafe, {d} runs each after {d} warmup runs; a case over budget is measured again, up to {d} attempts.\n", .{ measured_runs, warmup_runs, max_attempts });
    return if (over == 0) 0 else 1;
}

const Result = struct {
    name: []const u8,
    median_ms: f64,
    min_ms: f64,
    budget_ms: f64,
    attempts: usize,
};

/// Times `func`: its median and fastest of `measured_runs`, after
/// `warmup_runs`. Over budget, it measures again, up to `max_attempts`.
fn measure(io: std.Io, name: []const u8, budget_ms: f64, comptime func: anytype, args: anytype) !Result {
    var best: ?Result = null;
    var attempts: usize = 0;
    while (attempts < max_attempts) {
        attempts += 1;
        for (0..warmup_runs) |_| try @call(.auto, func, args);
        var samples: [measured_runs]f64 = undefined;
        for (&samples) |*sample| {
            const start = std.Io.Timestamp.now(io, .awake);
            try @call(.auto, func, args);
            const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake));
            sample.* = @as(f64, @floatFromInt(elapsed.nanoseconds)) / std.time.ns_per_ms;
        }
        std.mem.sort(f64, &samples, {}, std.sort.asc(f64));
        const median = samples[measured_runs / 2];
        // The best median, and the fastest run of any attempt.
        const fastest = if (best) |b| @min(b.min_ms, samples[0]) else samples[0];
        if (best == null or median < best.?.median_ms) {
            best = .{ .name = name, .median_ms = median, .min_ms = fastest, .budget_ms = budget_ms, .attempts = 0 };
        } else best.?.min_ms = fastest;
        if (best.?.median_ms <= budget_ms) break;
    }
    var result = best.?;
    result.attempts = attempts;
    return result;
}

/// What every data command does before its own work: index the IR.
fn catalogOnce(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const catalog = try fac.catalog.Catalog.init(arena.allocator(), dataset.items, dataset.recipes, dataset.machines);
    std.mem.doNotOptimizeAway(catalog.producers.len);
}

/// Plans every item in the game at 1 a minute on the whole map, from the IR
/// up: the catalog, the default recipe rule, then one plan and its flow tree
/// per item.
fn planEveryItem(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try fac.catalog.Catalog.init(a, dataset.items, dataset.recipes, dataset.machines);
    var diagnostic: fac.resolve.Defaults.Diagnostic = .{};
    const d = try fac.resolve.Defaults.init(a, c, &diagnostic);
    for (0..c.items.len) |index| {
        const p = try fac.plan.plan(a, c, d, dataset.map, .{}, @intCast(index), .one);
        std.mem.doNotOptimizeAway((try fac.plan.flow(a, c, d, p)).len);
    }
}

/// Plans every item in the game at 1 a minute under a state where power and
/// reach bind for many of them, as a player's base does, with the
/// suggestions every plan carries: the most that fits, and the radius,
/// claims, and power that lift its limits.
fn suggestEveryItem(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try fac.catalog.Catalog.init(a, dataset.items, dataset.recipes, dataset.machines);
    var diagnostic: fac.resolve.Defaults.Diagnostic = .{};
    const d = try fac.resolve.Defaults.init(a, c, &diagnostic);
    const s: fac.state.State = .{ .power = .int(300), .origin = .{ .x = -104_000, .y = -203_000 }, .radius = 80_000 };
    for (0..c.items.len) |index| {
        const p = try fac.plan.plan(a, c, d, dataset.map, s, @intCast(index), .one);
        std.mem.doNotOptimizeAway((try fac.plan.suggest(a, c, d, dataset.map, s, p)).supply.len);
    }
}

/// The state a line is planned under: the stakeholder's HMF place, with a
/// radius wide enough that every resource has many nodes to choose from.
const line_state: fac.state.State = .{ .origin = .{ .x = -57_720, .y = 267_264 }, .radius = 200_000 };

fn hmfOne(c: fac.catalog.Catalog) [1]fac.resolve.ItemRate {
    const item = fac.catalog.indexOfKey(fac.catalog.Item, c.items, "Desc_ModularFrameHeavy_C").?; // in the game's data
    return .{.{ .item = item, .per_minute = .one }};
}

/// `--toward best` for one Heavy Modular Frame a minute: a plan along a
/// line toward every node of a resource it mines, keeping the cheapest.
fn lineBestHmf(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try fac.catalog.Catalog.init(a, dataset.items, dataset.recipes, dataset.machines);
    var diagnostic: fac.resolve.Defaults.Diagnostic = .{};
    const d = try fac.resolve.Defaults.init(a, c, &diagnostic);
    const goals = hmfOne(c);
    std.mem.doNotOptimizeAway((try fac.plan.transport.best(a, c, d, dataset.map, line_state, &goals)).?.tried);
}

/// `fac scout` for one Heavy Modular Frame a minute within 1 km of a coal
/// node: the best line at each of 20 places, and the front of them.
fn scoutHmf(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try fac.catalog.Catalog.init(a, dataset.items, dataset.recipes, dataset.machines);
    var diagnostic: fac.resolve.Defaults.Diagnostic = .{};
    const d = try fac.resolve.Defaults.init(a, c, &diagnostic);
    const goals = hmfOne(c);
    const area: fac.plan.scout.Area = .{ .near = .{ .x = -113_216, .y = -44_145 }, .within_cm = 100_000 };
    std.mem.doNotOptimizeAway((try fac.plan.scout.scout(a, c, d, dataset.map, .{ .radius = 35_000 }, &goals, area)).candidates.len);
}

/// One Heavy Modular Frame a minute planned along a given line, and its
/// floor laid out with one ingress.
fn layoutFloorLineHmf(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try fac.catalog.Catalog.init(a, dataset.items, dataset.recipes, dataset.machines);
    var diagnostic: fac.resolve.Defaults.Diagnostic = .{};
    const d = try fac.resolve.Defaults.init(a, c, &diagnostic);
    var s = line_state;
    s.toward = .{ .x = -20_000, .y = 280_000 };
    const goals = hmfOne(c);
    const p = try fac.plan.plan(a, c, d, dataset.map, s, goals[0].item, goals[0].per_minute);
    std.mem.doNotOptimizeAway((try fac.plan.transport.of(a, dataset.map, s, p)).?.stations.len);
    std.mem.doNotOptimizeAway((try fac.floor_plan.layIngress(a, c, d, p, .{ .in = .west, .out = .east }, true)).belts.len);
}

fn runFac(gpa: std.mem.Allocator, io: std.Io, fac_path: []const u8, args: []const []const u8) !void {
    var argv: [16][]const u8 = undefined;
    argv[0] = fac_path;
    @memcpy(argv[1..][0..args.len], args);
    const result = try std.process.run(gpa, io, .{ .argv = argv[0 .. args.len + 1] });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) return error.FacFailed;
}
