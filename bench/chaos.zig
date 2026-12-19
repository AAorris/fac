//! `chaos <budgets.zon> [--seed <n>] [--sizes <n,n,...>] [--frames <n>]
//! [--commit-every <n>] [--state <path>] [--csv <path>]`: fac-view's frame
//! with no window as a world of factories grows (`fac.view.chaos`).
//!
//! A session watches a state log, as `fac map --ui` does, its work on a
//! worker thread as the window runs it (`fac.session.Background`). For
//! each size in turn, factories are committed to the log all over the map,
//! one every few frames, as a player or an agent commits them from fac
//! while the window is open, and the camera flies, the frames paced at 60
//! a second. Then the camera flies on over the world as it stands. Every
//! frame runs what fac-view's frame runs, but for the GPU: what the worker
//! finished, a look at the log every half second handed to it (when the log
//! changed it reads the state and the world again), the wait for the
//! session's lock, the camera's step, the drawing calls kept by a
//! `draw.Recorder`, and the HUD's lines and labels. The committing itself
//! is not timed: it runs in another process. Each commit also reports how
//! long until the world on screen shows it.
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
    /// The slowest frame while factories are committed and the worker
    /// reads the world again, waiting for its hold on the session included.
    commit_max_ms: f64,
    /// Whether `commit_max_ms` fails the run.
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

/// fac-view's frame, as `view/src/main.zig` runs it for a person, with no
/// window: the session's work (its look at the state log) runs on the
/// worker thread (`fac.session.Background`), and the frame takes the
/// session's lock to step the camera and draw what it holds.
const Sim = struct {
    io: std.Io,
    s: *fac.session.Session,
    bg: *fac.session.Background,
    path: chaos.Path,
    places: std.ArrayList(chaos.MapPoint) = .empty,
    recorder: draw.Recorder,
    frame_arena: std.heap.ArenaAllocator,
    since_poll: f64 = 0,
    /// Whether the camera follows `path`.
    fly: bool = true,
    /// Whether a frame waits out the rest of its 1/60 s, as a window's
    /// does at 60 frames a second, so the worker has the time a window
    /// leaves it.
    paced: bool = false,

    fn frame(sim: *Sim) !chaos.Sample {
        _ = sim.frame_arena.reset(.retain_capacity);
        const t = sim.frame_arena.allocator();
        const v = &sim.s.view;
        const start = std.Io.Timestamp.now(sim.io, .awake);
        // What the worker finished, then a look at the files when due.
        if (sim.bg.take()) |done| _ = try done;
        sim.since_poll += fac.view.frame_dt;
        if (sim.since_poll >= poll_seconds and sim.bg.idle()) {
            sim.since_poll = 0;
            try sim.bg.post(.poll);
        }
        sim.bg.lock.lockUncancelable(sim.io);
        const locked = std.Io.Timestamp.now(sim.io, .awake);
        if (sim.fly) sim.path.step(v, sim.places.items);
        v.stepFrame(fac.view.frame_dt);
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
        const factories = if (v.world) |world| world.factories.len else 0;
        const drawn = std.Io.Timestamp.now(sim.io, .awake);
        // Not timed: how many factories the map drew as their floor.
        var detailed: usize = 0;
        if (v.scene == .map) if (v.world) |world| for (world.factories) |wf| {
            if (wf.ghost) |g| detailed += @intFromBool(draw.detailed(v.camera, v.width, v.height, g));
        };
        sim.bg.lock.unlock(sim.io);
        if (sim.paced) {
            const spent = start.durationTo(drawn).nanoseconds;
            const budget: i96 = @intFromFloat(fac.view.frame_dt * std.time.ns_per_s);
            if (spent < budget) try sim.io.sleep(.fromNanoseconds(budget - spent), .awake);
        }
        return .{
            .detailed = detailed,
            .fac_ms = chaos.ms(start.durationTo(locked)),
            .draw_ms = chaos.ms(locked.durationTo(drawn)),
            .vertices = sim.recorder.vertices.items.len,
            .commands = sim.recorder.commands,
            .fits = sim.recorder.fits(),
            .factories = factories,
        };
    }

    /// Waits for the worker's job to end, so the window's thread may run
    /// fac itself.
    fn settle(sim: *Sim) !void {
        while (!sim.bg.idle()) {
            if (sim.bg.take()) |done| _ = try done else try sim.io.sleep(.fromMilliseconds(1), .awake);
        }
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
    var bg: fac.session.Background = .init(gpa, io, in.fac());
    defer bg.arena.deinit();
    var why: []const u8 = "";
    var s = fac.session.Session.init(gpa, io, cwd, &dataset, bg.fac(), session_options, &discarding.writer, arena, &why) catch |err| {
        try out.print("chaos: {s}\n", .{if (err == error.Refused) why else @errorName(err)});
        return 1;
    };
    defer s.deinit();
    s.view.width = 1280;
    s.view.height = 720;
    // Stopped before the session goes.
    try bg.start(&s, &discarding.writer);
    defer bg.stop();

    var sim: Sim = .{
        .io = io,
        .s = &s,
        .bg = &bg,
        .path = .init(options.seed),
        .recorder = .init(gpa),
        .frame_arena = .init(gpa),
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

    try out.print("chaos: seed {d}; a factory committed every {d} frames while flying, frames paced at 60 a second; then {d} frames flying at each size; 1280 x 720, ReleaseSafe, no GPU\n\n", .{ options.seed, options.commit_every, options.frames });
    try out.print("{s: >9} | {s: <33} | {s: >9} {s: >7} {s: >5} | {s}\n", .{ "", "flying: frame ms (camera + draw)", "", "", "", "committing: frame ms, then shown after" });
    try out.print("{s: >9} | {s: >7} {s: >7} {s: >7} {s: >7} | {s: >9} {s: >7} {s: >5} | {s: >7} {s: >7} {s: >7} {s: >7}\n", .{ "factories", "p50", "p95", "p99", "max", "vertices", "cmds", "near", "p99", "max", "waited", "shown" });

    var fly_last: chaos.Stats = .{};
    var commit_frames: std.ArrayList(f64) = .empty;
    var shown_all: std.ArrayList(f64) = .empty;
    var overflow = false;
    var next: usize = 0;
    var refused: usize = 0;
    var last_refusal: []const u8 = "";
    var frame_number: u64 = 0;
    // The commit the world has yet to show: when, and how many factories
    // the world had then.
    var pending: ?struct { at: std.Io.Timestamp, had: usize } = null;
    var shown_factories: usize = 0;

    for (options.sizes) |size| {
        // Committing up to `size`, one every few frames, while flying, the
        // frames paced as a window's are: the worker reads the world again
        // while the frames go on.
        var frames: std.ArrayList(f64) = .empty;
        var waited: f64 = 0;
        var shown: std.ArrayList(f64) = .empty;
        sim.paced = true;
        var k: u64 = 0;
        while (next < size or k % options.commit_every != 0 or pending != null) : (k += 1) {
            if (k % options.commit_every == 0 and next < size) {
                if (try commit(arena, in, options.state, specs[next])) |why_not| {
                    refused += 1;
                    last_refusal = why_not;
                } else {
                    try sim.places.append(arena, specs[next].place);
                    pending = .{ .at = std.Io.Timestamp.now(io, .awake), .had = shown_factories };
                }
                next += 1;
            }
            const sample = try sim.frame();
            if (sample.factories != shown_factories) {
                shown_factories = sample.factories;
                if (pending) |p| if (shown_factories > p.had) {
                    try shown.append(arena, chaos.ms(p.at.durationTo(std.Io.Timestamp.now(io, .awake))));
                    pending = null;
                };
            }
            // A commit fac refused shows no new factory: give up on it after
            // a few seconds.
            if (pending) |p| if (chaos.ms(p.at.durationTo(std.Io.Timestamp.now(io, .awake))) > 10_000) {
                pending = null;
            };
            try frames.append(arena, sample.total());
            try commit_frames.append(arena, sample.total());
            waited = @max(waited, sample.fac_ms);
            overflow = overflow or !sample.fits;
            try row(&csv_writer, "commit", size, frame_number, sample);
            frame_number += 1;
        }
        sim.paced = false;
        try shown_all.appendSlice(arena, shown.items);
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
        const fs = chaos.Stats.of(frames.items);
        const sh = chaos.Stats.of(shown.items);
        try out.print("{d: >9} | {d: >7.2} {d: >7.2} {d: >7.2} {d: >7.2} | {d: >9} {d: >7} {d: >5} | ", .{ factories, fly.p50, fly.p95, fly.p99, fly.max, vertices, commands, near });
        if (fs.count == 0) try out.print("{s: >7}\n", .{"-"}) else try out.print("{d: >7.2} {d: >7.2} {d: >7.2} {d: >7.0}\n", .{ fs.p99, fs.max, waited, sh.p50 });
    }
    try sim.settle();
    if (refused > 0) try out.print("\nfac refused {d} of {d} commits, the last: {s}\n", .{ refused, next, last_refusal });
    try out.writeAll("near: the most factories drawn as their floor in one frame, not a slab. committing: p99 and slowest frame; waited: the longest a frame waited for the worker's hold on the session; shown: the median ms from a commit until the world on screen has it.\n");

    // The worst the map can ask of sokol_gl: every factory in the world
    // drawn as its floor in one frame, as if all were close at once.
    {
        sim.bg.lock.lockUncancelable(io);
        defer sim.bg.lock.unlock(io);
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

    // Of the wait to show a commit, how much is `fac world` laying every
    // factory out again.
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
        try sim.settle();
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
    std.mem.doNotOptimizeAway(shown_all.items.len);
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
