//! `chaos <budgets.zon> [--seed <n>] [--sizes <n,n,...>] [--frames <n>]
//! [--commit-every <n>] [--state <path>] [--csv <path>]`: fac-view's frame
//! with no window as a world of factories grows (`fac.view.chaos`).
//!
//! A session watches a state log, as `fac map --ui` does. For each size in
//! turn, factories are committed to the log all over the map, one every few
//! frames, as a player or an agent commits them from fac while the window is
//! open, and the camera flies. Then the camera flies on over the world as
//! it stands. Every frame runs what fac-view's frame runs, but for the GPU:
//! the camera's step, the session's watch on the log (every half second;
//! when the log changed it reads the state and the world again), the
//! drawing calls kept by a `draw.Recorder`, and the HUD's lines and labels.
//! The committing itself is not timed: it runs in another process.
//!
//! Then what one design decision costs fac, by floor, and a floor scene
//! orbited. Fails when a budget in the budgets file is broken or a frame
//! overflows sokol_gl's buffers (ROADMAP.md Q3.1). Floats are fine here:
//! these are measurements, not the model.

const std = @import("std");
const fac = @import("fac");
const dataset = @import("dataset").dataset;
const chaos = fac.view.chaos;
const draw = fac.view.draw;
const Writer = std.Io.Writer;

/// Budgets in milliseconds, read from chaos_budgets.zon.
const Budgets = struct {
    /// p99 of a frame flying over the largest world, the log unchanged.
    fly_p99_ms: f64,
    /// The slowest such frame.
    fly_max_ms: f64,
    /// p99 of a frame orbiting a floor.
    floor_p99_ms: f64,
    /// The slowest frame while factories are committed, the world read
    /// again included.
    commit_max_ms: f64,
    /// Whether `commit_max_ms` fails the run. fac's work runs on the frame
    /// today, so reading a large world again stalls it; this is reported
    /// until that work leaves the frame, then enforced.
    enforce_commit: bool,
};

const Options = struct {
    seed: u64 = 0xFAC_C4A05,
    sizes: []const usize = &.{ 0, 10, 25, 50, 100 },
    frames: u32 = 600,
    /// 30 frames is the session's half second between looks at the log.
    commit_every: u32 = 30,
    state: []const u8 = "zig-out/chaos.state",
    csv: ?[]const u8 = null,
};

const usage = "usage: chaos <budgets.zon> [--seed <n>] [--sizes <n,n,...>] [--frames <n>] [--commit-every <n>] [--state <path>] [--csv <path>]\n";

/// How often fac-view's session looks at the state log (`view/src/main.zig`).
const poll_seconds = 0.5;

/// fac-view's frame, as `view/src/main.zig` runs it, with no window.
const Sim = struct {
    io: std.Io,
    s: *fac.session.Session,
    path: chaos.Path,
    places: std.ArrayList(chaos.MapPoint) = .empty,
    recorder: draw.Recorder,
    frame_arena: std.heap.ArenaAllocator,
    since_poll: f64 = 0,
    /// Whether the camera follows `path`.
    fly: bool = true,
    /// Where the session's answers go: nowhere.
    discard: *Writer,

    fn frame(sim: *Sim) !chaos.Sample {
        _ = sim.frame_arena.reset(.retain_capacity);
        const t = sim.frame_arena.allocator();
        const v = &sim.s.view;
        const start = std.Io.Timestamp.now(sim.io, .awake);
        if (sim.fly) sim.path.step(v, sim.places.items);
        v.stepFrame(fac.view.frame_dt);
        const stepped = std.Io.Timestamp.now(sim.io, .awake);
        sim.since_poll += fac.view.frame_dt;
        if (sim.since_poll >= poll_seconds) {
            sim.since_poll = 0;
            try sim.s.poll(sim.discard);
        }
        const polled = std.Io.Timestamp.now(sim.io, .awake);
        sim.recorder.reset();
        const pen: draw.Pen(*draw.Recorder) = .{ .gl = &sim.recorder };
        pen.scene(v, t);
        // What the HUD and labels ask of the session each frame, short of
        // sokol_debugtext's own work.
        const hud = sim.s.hud(t) catch &.{};
        std.mem.doNotOptimizeAway(hud.len);
        const w: f64 = @floatFromInt(v.width);
        const h: f64 = @floatFromInt(v.height);
        for (v.labels(t) catch &.{}) |label| std.mem.doNotOptimizeAway(v.camera.project(label.at, w, h));
        const drawn = std.Io.Timestamp.now(sim.io, .awake);
        var detailed: usize = 0;
        if (v.scene == .map) if (v.world) |world| for (world.factories) |wf| {
            if (wf.ghost) |g| detailed += @intFromBool(draw.detailed(v.camera, v.width, v.height, g));
        };
        return .{
            .detailed = detailed,
            .fac_ms = chaos.ms(stepped.durationTo(polled)),
            .draw_ms = chaos.ms(start.durationTo(stepped)) + chaos.ms(polled.durationTo(drawn)),
            .vertices = sim.recorder.vertices.items.len,
            .commands = sim.recorder.commands,
            .fits = sim.recorder.fits(),
            .factories = if (v.world) |world| world.factories.len else 0,
        };
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;
    var stdout_buffer: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {}; // The exit code still reports the result.

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        try out.writeAll(usage);
        return 2;
    }
    const options = parseOptions(arena, args[2..]) catch {
        try out.writeAll(usage);
        return 2;
    };
    const cwd = std.Io.Dir.cwd();
    const source = try cwd.readFileAllocOptions(io, args[1], arena, .limited(64 * 1024), .of(u8), 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const budgets = std.zon.parse.fromSlice(Budgets, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| {
        if (err == error.ParseZon) diagnostics.log(args[1]);
        return err;
    };

    var csv_buffer: [64 * 1024]u8 = undefined;
    var csv_writer: ?std.Io.File.Writer = null;
    const csv_file = if (options.csv) |path| try cwd.createFile(io, path, .{}) else null;
    defer if (csv_file) |file| file.close(io);
    if (csv_file) |file| {
        csv_writer = file.writer(io, &csv_buffer);
        try csv_writer.?.interface.writeAll("phase,size,frame,factories,fac_ms,draw_ms,total_ms,vertices,commands,fits\n");
    }
    defer if (csv_writer) |*w| w.interface.flush() catch {}; // the table still reports

    // A state log of its own, empty to start with.
    if (std.Io.Dir.path.dirname(options.state)) |parent| try cwd.createDirPath(io, parent);
    (try cwd.createFile(io, options.state, .{ .truncate = true })).close(io);

    const in: fac.cli.InProcess = .{ .data = &dataset, .io = io, .dir = cwd };
    var message: []const u8 = "";
    const session_args = [_][:0]const u8{ "map", "--state", try arena.dupeSentinel(u8, options.state, 0) };
    const session_options = try fac.cli.parseSession(arena, &session_args, &message) orelse {
        try out.print("chaos: {s}\n", .{message});
        return 2;
    };
    var discard_buffer: [4096]u8 = undefined;
    var discarding: Writer.Discarding = .init(&discard_buffer);
    var why: []const u8 = "";
    var s = fac.session.Session.init(gpa, io, cwd, &dataset, in.fac(), session_options, &discarding.writer, arena, &why) catch |err| {
        try out.print("chaos: {s}\n", .{if (err == error.Refused) why else @errorName(err)});
        return 1;
    };
    defer s.deinit();
    s.view.width = 1280;
    s.view.height = 720;

    var sim: Sim = .{
        .io = io,
        .s = &s,
        .path = .init(options.seed),
        .recorder = .init(gpa),
        .frame_arena = .init(gpa),
        .discard = &discarding.writer,
    };
    defer sim.recorder.deinit();
    defer sim.frame_arena.deinit();

    // A radius wide enough that every kind finds the nodes it mines near
    // most places, as a player's base sets one.
    if (try runFac(arena, in, &.{ "state", "radius", reach_m, "--state", try arena.dupeSentinel(u8, options.state, 0) })) |why_not| {
        try out.print("chaos: {s}\n", .{why_not});
        return 1;
    }

    var max_size: usize = 0;
    for (options.sizes) |n| max_size = @max(max_size, n);
    const specs = try chaos.generate(arena, options.seed, max_size, dataset.map.nodes);

    try out.print("chaos: seed {d}; a factory committed every {d} frames while flying, then {d} frames flying at each size; 1280 x 720, ReleaseSafe, no GPU\n\n", .{ options.seed, options.commit_every, options.frames });
    try out.print("{s: >9} | {s: <33} | {s: >9} {s: >7} {s: >5} | {s}\n", .{ "", "flying: frame ms (camera + draw)", "", "", "", "committing: frame ms" });
    try out.print("{s: >9} | {s: >7} {s: >7} {s: >7} {s: >7} | {s: >9} {s: >7} {s: >5} | {s: >7} {s: >7} {s: >7}\n", .{ "factories", "p50", "p95", "p99", "max", "vertices", "cmds", "near", "re-read", "max", "between" });

    var fly_last: chaos.Stats = .{};
    var commit_frames: std.ArrayList(f64) = .empty;
    var overflow = false;
    var next: usize = 0;
    var refused: usize = 0;
    var last_refusal: []const u8 = "";
    var frame_number: u64 = 0;

    for (options.sizes) |size| {
        // Committing up to `size`, one every few frames, while flying. The
        // frames where the session reads the world again are the ones to
        // watch.
        var reread: std.ArrayList(f64) = .empty;
        var between: std.ArrayList(f64) = .empty;
        var k: u64 = 0;
        while (next < size or k % options.commit_every != 0) : (k += 1) {
            if (k % options.commit_every == 0 and next < size) {
                if (try commit(arena, in, options.state, specs[next])) |why_not| {
                    refused += 1;
                    last_refusal = why_not;
                } else try sim.places.append(arena, specs[next].place);
                next += 1;
            }
            const sample = try sim.frame();
            try commit_frames.append(arena, sample.total());
            // A frame that read the state again did fac's work.
            if (sample.fac_ms > 0.2) try reread.append(arena, sample.total()) else try between.append(arena, sample.total());
            overflow = overflow or !sample.fits;
            try row(&csv_writer, "commit", size, frame_number, sample);
            frame_number += 1;
        }
        // Flying over the world as it stands.
        const fly_times = try arena.alloc(f64, options.frames);
        var vertices: usize = 0;
        var commands: usize = 0;
        var factories: usize = 0;
        var near: usize = 0;
        for (fly_times) |*t| {
            const sample = try sim.frame();
            t.* = sample.total();
            vertices = @max(vertices, sample.vertices);
            commands = @max(commands, sample.commands);
            near = @max(near, sample.detailed);
            factories = sample.factories;
            overflow = overflow or !sample.fits;
            try row(&csv_writer, "fly", size, frame_number, sample);
            frame_number += 1;
        }
        const fly = chaos.Stats.of(fly_times);
        fly_last = fly;
        const re = chaos.Stats.of(reread.items);
        const gaps = chaos.Stats.of(between.items);
        try out.print("{d: >9} | {d: >7.2} {d: >7.2} {d: >7.2} {d: >7.2} | {d: >9} {d: >7} {d: >5} | ", .{ factories, fly.p50, fly.p95, fly.p99, fly.max, vertices, commands, near });
        if (re.count == 0) try out.print("{s: >7}\n", .{"-"}) else try out.print("{d: >7.2} {d: >7.2} {d: >7.2}\n", .{ re.p50, re.max, gaps.max });
    }
    if (refused > 0) try out.print("\nfac refused {d} of {d} commits, the last: {s}\n", .{ refused, next, last_refusal });
    try out.writeAll("near: the most factories drawn as their floor in one frame, not a slab. re-read: median frame where the session read the state and the world again; max: the slowest; between: the slowest frame between them.\n");

    // The worst the map can ask of sokol_gl: every factory in the world
    // drawn as its floor in one frame, as if all were close at once.
    {
        const v = &s.view;
        var times: [5]f64 = undefined;
        var n: usize = 0;
        for (&times) |*t| {
            _ = sim.frame_arena.reset(.retain_capacity);
            sim.recorder.reset();
            const pen: draw.Pen(*draw.Recorder) = .{ .gl = &sim.recorder };
            const start = std.Io.Timestamp.now(io, .awake);
            n = 0;
            if (v.world) |world| for (world.factories) |wf| {
                const g = wf.ghost orelse continue;
                pen.floorOnMap(g, sim.frame_arena.allocator(), .built);
                n += 1;
            };
            t.* = chaos.ms(start.durationTo(std.Io.Timestamp.now(io, .awake)));
        }
        const st = chaos.Stats.of(&times);
        const per = if (n > 0) sim.recorder.vertices.items.len / n else 0;
        try out.print("every factory's floor at once ({d}): {d:.2} ms, {d} vertices ({d} a factory), {d} commands{s}\n", .{ n, st.p50, sim.recorder.vertices.items.len, per, sim.recorder.commands, if (sim.recorder.fits()) "" else ", OVER sokol_gl's buffers" });
    }

    // Of a re-read, how much is `fac world` laying every factory out again.
    const v = &s.view;
    {
        var times: [5]f64 = undefined;
        for (&times) |*t| {
            const start = std.Io.Timestamp.now(io, .awake);
            try v.loadWorld();
            t.* = chaos.ms(start.durationTo(std.Io.Timestamp.now(io, .awake)));
        }
        const st = chaos.Stats.of(&times);
        const n = if (v.world) |world| world.factories.len else 0;
        try out.print("of that, fac world alone with {d} factories: {d:.2} ms (median of 5)\n", .{ n, st.p50 });
    }

    // One design decision: what `fac design` asks fac for when a decision
    // changes the floor, on the frame (`View.layGhost`: `layout floor`,
    // then `plan`).
    try out.writeAll("\nfac's work for one design decision, by floor, with that state (ms, median of 5):\n");
    for (chaos.decisions) |words| {
        var goals: std.ArrayList([]const u8) = .empty;
        for (words) |word| {
            if (std.mem.startsWith(u8, word, "--")) break;
            try goals.append(arena, word);
        }
        var times: [5]f64 = undefined;
        for (&times) |*t| {
            var scratch: std.heap.ArenaAllocator = .init(gpa);
            defer scratch.deinit();
            const start = std.Io.Timestamp.now(io, .awake);
            const laid = try v.layGhost(scratch.allocator(), .{ .x = -104_000, .y = -203_000 }, words, goals.items, null, 0);
            t.* = chaos.ms(start.durationTo(std.Io.Timestamp.now(io, .awake)));
            if (laid.ghost == null) try out.print("  fac said: {s}\n", .{laid.note});
        }
        const st = chaos.Stats.of(&times);
        try out.print("  {s: <44}{d: >9.2}{s}\n", .{ try std.mem.join(arena, " ", words), st.p50, if (st.p50 > chaos.frame_budget_ms) "  over a frame" else "" });
    }

    // A floor seen close, orbited: its belts, crossings, blocks and
    // manifolds, drawn each frame.
    try out.writeAll("\nfloor scene, orbited (camera + draw, ms):\n");
    try out.print("  {s: <44}{s: >8}{s: >8}{s: >8}{s: >10}\n", .{ "floor", "p50", "p99", "max", "vertices" });
    var floor_worst: chaos.Stats = .{};
    sim.fly = false;
    for ([_][]const []const u8{
        &.{ "heavy modular frame", "1" },
        &.{ "heavy modular frame", "1", "--pack", "spring" },
        &.{ "computer", "2" },
    }) |words| {
        try v.setScene(.floor, words);
        v.camera.snap();
        const times = try arena.alloc(f64, options.frames);
        var vertices: usize = 0;
        for (times, 0..) |*t, i| {
            v.camera.goal.yaw = @as(f64, @floatFromInt(i)) * 0.6;
            const sample = try sim.frame();
            t.* = sample.total();
            vertices = @max(vertices, sample.vertices);
            overflow = overflow or !sample.fits;
            try row(&csv_writer, "floor", 0, frame_number, sample);
            frame_number += 1;
        }
        const st = chaos.Stats.of(times);
        if (st.p99 > floor_worst.p99) floor_worst = st;
        try out.print("  {s: <44}{d: >8.2}{d: >8.2}{d: >8.2}{d: >10}\n", .{ try std.mem.join(arena, " ", words), st.p50, st.p99, st.max, vertices });
        if (v.message.len > 0) try out.print("  fac said: {s}\n", .{v.message});
    }

    // The budgets.
    const committing = chaos.Stats.of(commit_frames.items);
    const Check = struct { name: []const u8, value: f64, budget: f64, enforced: bool };
    const checks = [_]Check{
        .{ .name = "flying, largest world, p99", .value = fly_last.p99, .budget = budgets.fly_p99_ms, .enforced = true },
        .{ .name = "flying, largest world, max", .value = fly_last.max, .budget = budgets.fly_max_ms, .enforced = true },
        .{ .name = "floor orbited, worst p99", .value = floor_worst.p99, .budget = budgets.floor_p99_ms, .enforced = true },
        .{ .name = "committing, max", .value = committing.max, .budget = budgets.commit_max_ms, .enforced = budgets.enforce_commit },
    };
    try out.print("\n{s: <30}{s: >10}{s: >10}  result\n", .{ "budget", "ms", "budget" });
    var failed = false;
    for (checks) |check| {
        const ok = check.value <= check.budget;
        if (!ok and check.enforced) failed = true;
        try out.print("{s: <30}{d: >10.2}{d: >10.2}  {s}\n", .{ check.name, check.value, check.budget, if (ok) "ok" else if (check.enforced) "OVER BUDGET" else "over (reported, not enforced)" });
    }
    try out.print("{s: <30}{s: >20}  {s}\n", .{ "sokol_gl buffers", if (overflow) "overflowed" else "fit", if (overflow) "OVER BUDGET" else "ok" });
    try out.print("committing: {d} of {d} frames over {d:.1} ms\n", .{ committing.over, committing.count, chaos.frame_budget_ms });
    return if (failed or overflow) 1 else 0;
}

/// Commits `spec` to the state log at `state` as fac would from the
/// command line, under the radius set at the start: its place, its
/// goals, and `built` for half of them. Null
/// when fac took it all, else what fac said.
fn commit(arena: std.mem.Allocator, in: fac.cli.InProcess, state: []const u8, spec: chaos.Spec) !?[]const u8 {
    const kind = chaos.kinds[spec.kind];
    const place = try arena.dupeSentinel(u8, try arena.print("{f}", .{spec.place}), 0);
    const path = try arena.dupeSentinel(u8, state, 0);
    var commit_args: std.ArrayList([:0]const u8) = .empty;
    try commit_args.appendSlice(arena, &.{ "state", "commit" });
    for (kind.goals) |goal| try commit_args.append(arena, try arena.dupeSentinel(u8, goal, 0));
    try commit_args.appendSlice(arena, &.{ "--state", path });
    var lines: std.ArrayList([]const [:0]const u8) = .empty;
    try lines.append(arena, &.{ "state", "origin", place, "--state", path });
    try lines.append(arena, commit_args.items);
    if (spec.built) try lines.append(arena, &.{ "state", "built", "--state", path });
    for (lines.items) |words| if (try runFac(arena, in, words)) |why_not| return why_not;
    return null;
}

/// The radius each factory's nodes are picked in, in meters.
const reach_m = "1500";

/// Runs one fac command in process: null when it succeeded, else what fac
/// said.
fn runFac(arena: std.mem.Allocator, in: fac.cli.InProcess, words: []const [:0]const u8) !?[]const u8 {
    var stdout: Writer.Allocating = .init(arena);
    var stderr: Writer.Allocating = .init(arena);
    const code = try in.fac().run(arena, words, &stdout.writer, &stderr.writer);
    if (code != 0) return std.mem.trimEnd(u8, stderr.written(), "\n");
    return null;
}

fn row(csv: *?std.Io.File.Writer, phase: []const u8, size: usize, frame: u64, s: chaos.Sample) !void {
    const w = if (csv.*) |*writer| &writer.interface else return;
    try w.print("{s},{d},{d},{d},{d:.4},{d:.4},{d:.4},{d},{d},{}\n", .{ phase, size, frame, s.factories, s.fac_ms, s.draw_ms, s.total(), s.vertices, s.commands, s.fits });
}

fn parseOptions(arena: std.mem.Allocator, args: []const [:0]const u8) !Options {
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (i + 1 >= args.len) return error.Usage;
        i += 1;
        const value: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--seed")) {
            o.seed = try std.fmt.parseInt(u64, value, 0);
        } else if (std.mem.eql(u8, arg, "--frames")) {
            o.frames = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, arg, "--commit-every")) {
            o.commit_every = @max(1, try std.fmt.parseInt(u32, value, 10));
        } else if (std.mem.eql(u8, arg, "--state")) {
            o.state = value;
        } else if (std.mem.eql(u8, arg, "--csv")) {
            o.csv = value;
        } else if (std.mem.eql(u8, arg, "--sizes")) {
            var sizes: std.ArrayList(usize) = .empty;
            var it = std.mem.splitScalar(u8, value, ',');
            while (it.next()) |n| try sizes.append(arena, try std.fmt.parseInt(usize, n, 10));
            o.sizes = sizes.items;
        } else return error.Usage;
    }
    return o;
}
