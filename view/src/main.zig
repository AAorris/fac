//! fac-view's window: sokol draws what a session (`fac.session`) holds, and
//! turns the mouse and keyboard into the same command lines a person types
//! or a script gives. Everything the session does lives in fac; this file
//! only wires a window and the terminal to it.
//!
//!   fac-view map [--state <path>] [--script <file>] [--record <file>] [--json]
//!   fac-view design <file> [<item> <rate> ...] [flags]
//!
//! The arguments are `fac map` and `fac design`'s, and `fac ... --ui` runs
//! fac-view with them. Lines typed on stdin run as the window draws, and
//! what the window does is answered there as a line, so the terminal reads
//! as a transcript. A script runs a command a frame; one that ends in
//! `quit` closes the window, so a machine with no screen can run it under
//! a virtual display.
//!
//! A person's lines and input run on a worker thread (`fac.session.
//! Background`), one at a time, so the window keeps drawing and its camera
//! keeps moving while fac lays a floor out: it draws the last answer until
//! the new one is in. A script runs on the window's thread, a line a frame,
//! so its frames are the same every run.

const std = @import("std");
const fac = @import("fac");
const dataset = @import("dataset").dataset;
const c = @import("c");
const view = fac.view;
const Session = fac.session.Session;
const Background = fac.session.Background;

const usage =
    \\usage: fac-view map [--state <path>] [--script <file>] [--record <file>] [--json]
    \\       fac-view design <file> [<item> <rate> ...] [--pass <item>] [--in <side>] ... [same flags]
    \\  The arguments are fac's: see 'fac help map' and 'fac help design'.
    \\  --new-state <path>  start this state log empty, replacing any log there,
    \\                      so a script that saves logs the same every run
    \\  --new-design        start the design file empty, likewise
    \\
;

const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    in: fac.cli.InProcess,
    /// Runs the session's work on its own thread; its lock guards `s`.
    bg: Background,
    s: Session,
    runner: ?view.Runner = null,
    record: ?std.Io.File = null,
    record_writer: std.Io.File.Writer = undefined,
    stdout: std.Io.File.Writer,
    stderr: std.Io.File.Writer,
    frame_arena: std.heap.ArenaAllocator,
    exit_code: u8 = 0,
    depth_pipeline: c.sgl_pipeline = .{},
    overlay_pipeline: c.sgl_pipeline = .{},
    /// Text at twice the font's size: a block's name and the HUD's title.
    big_text: c.sdtx_context = .{},
    /// The mouse: which button is down, where it went down, and whether it
    /// moved far enough to be a drag rather than a click.
    button: ?c.sapp_mousebutton = null,
    down_at: [2]f32 = .{ 0, 0 },
    moved: bool = false,
    /// Where the mouse last was, in pixels: R faces the factory at it.
    mouse: [2]f32 = .{ 0, 0 },
    /// The last left click, and the frame it came in: a second one soon
    /// after and near it is a double-click.
    last_click: [2]f32 = .{ 0, 0 },
    last_click_frame: u64 = 0,
    /// A shot asked for by key or stdin, taken after the next frame draws.
    pending_shot: ?[]const u8 = null,
    pending_shot_buffer: [256]u8 = undefined,
    /// Seconds since the files were last checked for changes.
    since_poll: f64 = 0,
    /// Lines typed on stdin, queued by the reader thread for the next frame.
    typed: std.ArrayList([]u8) = .empty,
    typed_mutex: std.Io.Mutex = .init,
    /// Typed lines wait this many frames more, after a typed `wait`.
    typed_wait: u32 = 0,
    /// Typed lines wait up to this many frames more for the camera to
    /// settle, after a typed `settle`.
    typed_settle: u32 = 0,
    /// Set when the window closed: the reader thread keeps no more lines.
    closed: bool = false,
    /// Input that is not the camera's, as lines, waiting for the worker:
    /// it runs before typed lines.
    input: std.ArrayList([]u8) = .empty,
    /// Whether the worker's job is a typed line, so its effect paces the
    /// typed lines after it.
    bg_typed: bool = false,
};

/// A second click this many frames after the first, or sooner, is a
/// double-click.
const double_click_frames = 24;

/// How often a session looks at the state log and design file.
const poll_seconds = 0.5;

var app: App = undefined;
var stdout_buffer: [64 * 1024]u8 = undefined;
var stderr_buffer: [4 * 1024]u8 = undefined;
var stdin_buffer: [4 * 1024]u8 = undefined;
var record_buffer: [4 * 1024]u8 = undefined;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &stderr_buffer);
    const cwd = std.Io.Dir.cwd();

    // fac-view's own flags come out; the rest are fac's.
    var fac_args: std.ArrayList([:0]const u8) = .empty;
    var new_design = false;
    var new_state: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--new-state") and i + 1 < args.len) {
            i += 1;
            new_state = args[i];
            try fac_args.appendSlice(arena, &.{ "--state", args[i] });
        } else if (std.mem.eql(u8, arg, "--new-design")) {
            new_design = true;
        } else if (std.mem.eql(u8, arg, "--ui") or std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            if (!std.mem.eql(u8, arg, "--ui")) {
                try stderr.interface.writeAll(usage);
                try stderr.interface.flush();
                return 0;
            }
        } else try fac_args.append(arena, args[i]);
    }
    if (fac_args.items.len == 0) try fac_args.append(arena, "map");
    var message: []const u8 = "";
    const options = try fac.cli.parseSession(arena, fac_args.items, &message) orelse {
        try stderr.interface.print("fac-view: {s}\n{s}", .{ message, usage });
        try stderr.interface.flush();
        return 2;
    };
    var emptied: std.ArrayList([]const u8) = .empty;
    if (new_state) |path| try emptied.append(arena, path);
    if (new_design) if (options.design_path) |path| try emptied.append(arena, path);
    for (emptied.items) |path| {
        if (std.Io.Dir.path.dirname(path)) |parent| cwd.createDirPath(init.io, parent) catch {}; // createFile names the failure
        const empty = cwd.createFile(init.io, path, .{ .truncate = true }) catch |err| {
            try stderr.interface.print("fac-view: cannot start {s}: {t}\n", .{ path, err });
            try stderr.interface.flush();
            return 2;
        };
        empty.close(init.io);
    }

    var lines: []const []const u8 = &.{};
    var size: [2]u32 = .{ 1280, 720 };
    if (options.script_path) |path| {
        const text = cwd.readFileAlloc(init.io, path, arena, .limited(1 << 20)) catch |err| {
            try stderr.interface.print("fac-view: cannot read {s}: {t}\n", .{ path, err });
            try stderr.interface.flush();
            return 2;
        };
        var list: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |text_line| try list.append(arena, text_line);
        lines = list.items;
        // The window opens at the script's first size, if it sets one.
        for (lines) |text_line| {
            const command = view.command.parse(arena, text_line) catch continue;
            if (command == .size) size = .{ command.size.width, command.size.height };
            break;
        }
    }

    app = .{
        .gpa = init.gpa,
        .io = init.io,
        .in = .{ .data = &dataset, .io = init.io, .dir = cwd },
        .bg = undefined,
        .s = undefined,
        .runner = if (options.script_path != null) .{ .lines = lines } else null,
        .stdout = std.Io.File.stdout().writerStreaming(init.io, &stdout_buffer),
        .stderr = stderr,
        .frame_arena = .init(init.gpa),
    };
    defer app.frame_arena.deinit();
    app.bg = .init(init.gpa, init.io, app.in.fac());
    defer app.bg.arena.deinit();
    var why: []const u8 = "";
    app.s = Session.init(init.gpa, init.io, cwd, &dataset, app.bg.fac(), options, &app.stdout.interface, arena, &why) catch |err| {
        try app.stderr.interface.print("fac-view: {s}\n", .{if (err == error.Refused) why else @errorName(err)});
        try app.stderr.interface.flush();
        return 1;
    };
    defer app.s.deinit();
    app.s.echo = true;
    bakeTerrain(init.gpa);
    defer terrain_arena.deinit();
    if (terrain) |t| app.s.view.ground = t.ground;
    app.s.view.width = size[0];
    app.s.view.height = size[1];
    if (options.record_path) |path| {
        app.record = try cwd.createFile(init.io, path, .{});
        app.record_writer = app.record.?.writer(init.io, &record_buffer);
        const w = &app.record_writer.interface;
        try w.writeAll("# recorded from: fac");
        for (fac_args.items) |arg| try fac.session.writeShellWord(w, arg);
        try w.writeByte('\n');
        app.s.startRecording(w);
    }
    defer if (app.record) |file| {
        app.record_writer.interface.flush() catch {}; // the window is gone; nothing to tell
        file.close(init.io);
    };
    try app.stdout.interface.flush();

    // Lines typed while the window is open. The thread blocks on stdin
    // until a line or its end; it outlives the window only as long as the
    // process, which ends when the window closes.
    if (std.Thread.spawn(.{}, readStdin, .{})) |thread| thread.detach() else |err| {
        try app.stderr.interface.print("fac-view: no typed commands this run: {t}\n", .{err});
    }
    // Stopped before the session goes; a job it runs ends first.
    app.bg.start(&app.s, &app.stdout.interface) catch |err| {
        try app.stderr.interface.print("fac-view: {t}\n", .{err});
        return 1;
    };
    defer app.bg.stop();

    c.sapp_run(&.{
        .init_cb = onInit,
        .frame_cb = onFrame,
        .cleanup_cb = onCleanup,
        .event_cb = onEvent,
        .width = @intCast(size[0]),
        .height = @intCast(size[1]),
        .sample_count = 4,
        .high_dpi = false,
        .window_title = "fac-view",
        .logger = .{ .func = c.slog_func },
    });
    app.typed_mutex.lockUncancelable(init.io);
    app.closed = true;
    for (app.typed.items) |typed| app.gpa.free(typed);
    app.typed.deinit(app.gpa);
    app.typed_mutex.unlock(init.io);
    for (app.input.items) |text| app.gpa.free(text);
    app.input.deinit(app.gpa);
    app.stdout.interface.flush() catch {}; // stdout closed: the answers had nowhere to go
    app.stderr.interface.flush() catch {}; // the last resort
    return app.exit_code;
}

fn readStdin() void {
    var reader = std.Io.File.stdin().readerStreaming(app.io, &stdin_buffer);
    while (true) {
        const typed = reader.interface.takeDelimiter('\n') catch return orelse return; // stdin ended or failed: the window goes on
        const copy = app.gpa.dupe(u8, typed) catch return;
        app.typed_mutex.lockUncancelable(app.io);
        defer app.typed_mutex.unlock(app.io);
        if (app.closed) {
            app.gpa.free(copy);
            return;
        }
        app.typed.append(app.gpa, copy) catch app.gpa.free(copy);
    }
}

/// Runs the lines typed since the last frame.
/// Runs the lines typed since the last frame, paced as a script's are: a
/// `shot` is taken once the frame it asks for draws, before the lines after
/// it run; `wait` and `settle` hold the lines after them.
fn runTyped(arena: std.mem.Allocator) !void {
    while (typedReady()) {
        const text = nextTyped() orelse return;
        defer app.gpa.free(text);
        if (!try typedEffect(try app.s.applyTyped(arena, text, &app.stdout.interface))) return;
    }
}

/// Whether a typed line may run this frame: a `wait` or `settle` before
/// it is over, and a shot asked for is taken (it is taken after this frame
/// draws, so the lines after it run on the next).
fn typedReady() bool {
    const cam = &app.s.view.camera;
    if (app.typed_wait > 0) {
        app.typed_wait -= 1;
        return false;
    }
    if (app.typed_settle > 0) {
        app.typed_settle -= 1;
        if (!cam.settled() and app.typed_settle > 0) return false;
        cam.snap();
        app.typed_settle = 0;
    }
    return app.pending_shot == null;
}

/// The next line typed on stdin, owned, or null.
fn nextTyped() ?[]u8 {
    app.typed_mutex.lockUncancelable(app.io);
    defer app.typed_mutex.unlock(app.io);
    return if (app.typed.items.len > 0) app.typed.orderedRemove(0) else null;
}

/// Does what a typed line's effect asks; false when the lines after it
/// wait for a later frame.
fn typedEffect(e: view.View.Effect) !bool {
    const cam = &app.s.view.camera;
    try effect(e);
    switch (e) {
        .none => return true,
        .shot, .quit => return false,
        .wait => |n| if (n > 0) {
            app.typed_wait = n - 1;
            return false;
        } else return true,
        .settle => if (!cam.settled()) {
            app.typed_settle = typed_settle_frames;
            return false;
        } else {
            cam.snap();
            return true;
        },
    }
}

/// What the worker last finished taken, then its next job handed over
/// when it is free: a look at the files when due, else input, else a
/// typed line when the pacing lets one run. One job a frame at most, so
/// lines keep their order and pacing.
fn runWork() !void {
    if (app.bg.take()) |done| {
        const e = try done;
        if (app.bg_typed) _ = try typedEffect(e) else try effect(e);
    }
    if (!app.bg.idle()) return;
    if (app.since_poll >= poll_seconds) {
        app.since_poll = 0;
        app.bg_typed = false;
        return app.bg.post(.poll);
    }
    if (app.input.items.len > 0) {
        const queued = app.input.orderedRemove(0);
        defer app.gpa.free(queued);
        app.bg_typed = false;
        return app.bg.post(.{ .line = queued });
    }
    if (!typedReady()) return;
    const text = nextTyped() orelse return;
    defer app.gpa.free(text);
    app.bg_typed = true;
    try app.bg.post(.{ .line = text });
}

/// The most frames a typed `settle` holds the lines after it.
const typed_settle_frames = 600;

fn effect(e: view.View.Effect) !void {
    switch (e) {
        .none, .wait, .settle => {},
        // Taken after the next frame draws.
        .shot => |path| app.pending_shot = std.fmt.bufPrint(&app.pending_shot_buffer, "{s}", .{path}) catch null,
        .quit => c.sapp_request_quit(),
    }
}
fn onInit() callconv(.c) void {
    c.sg_setup(&.{ .environment = c.sglue_environment(), .logger = .{ .func = c.slog_func } });
    c.sgl_setup(&.{ .max_vertices = view.draw.max_vertices, .max_commands = view.draw.max_commands, .logger = .{ .func = c.slog_func } });
    var text: c.sdtx_desc_t = .{ .logger = .{ .func = c.slog_func } };
    text.fonts[0] = font();
    c.sdtx_setup(&text);
    app.big_text = c.sdtx_make_context(&.{ .char_buf_size = 1 << 14 });
    var depth: c.sg_pipeline_desc = .{};
    depth.depth.write_enabled = true;
    depth.depth.compare = c.SG_COMPAREFUNC_LESS_EQUAL;
    depth.cull_mode = c.SG_CULLMODE_NONE;
    app.depth_pipeline = c.sgl_make_pipeline(&depth);
    var overlay: c.sg_pipeline_desc = .{};
    overlay.colors[0].blend = .{
        .enabled = true,
        .src_factor_rgb = c.SG_BLENDFACTOR_SRC_ALPHA,
        .dst_factor_rgb = c.SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
    };
    app.overlay_pipeline = c.sgl_make_pipeline(&overlay);
}

fn onCleanup() callconv(.c) void {
    c.sdtx_shutdown();
    c.sgl_shutdown();
    c.sg_shutdown();
}

fn onFrame() callconv(.c) void {
    frame() catch |err| {
        app.stderr.interface.print("fac-view: {t}\n", .{err}) catch {}; // stderr is the last resort
        app.exit_code = 1;
        c.sapp_request_quit();
    };
}

fn frame() !void {
    // The worker lets the session go while fac runs: the frame takes it
    // then, and draws what the session holds.
    app.bg.lock.lockUncancelable(app.io);
    defer app.bg.lock.unlock(app.io);
    _ = app.frame_arena.reset(.retain_capacity);
    const arena = app.frame_arena.allocator();
    const v = &app.s.view;
    v.width = @intCast(c.sapp_width());
    v.height = @intCast(c.sapp_height());
    // A script's frames are fixed steps, so it gives the same frames every
    // run; a person's follow the clock.
    const scripted = app.runner != null;
    const dt = if (scripted) view.frame_dt else std.math.clamp(c.sapp_frame_duration(), 0, 0.1);
    v.stepFrame(dt);
    app.since_poll += dt;
    if (scripted) {
        if (app.since_poll >= poll_seconds) {
            app.since_poll = 0;
            try app.s.poll(&app.stdout.interface);
        }
        try runTyped(arena);
    } else try runWork();

    var step: view.Runner.Step = .draw;
    if (app.runner) |*runner| {
        step = runner.tick(&app.s, arena, &app.stdout.interface) catch |err| {
            try app.stderr.interface.print("fac-view: script line {d}: {t}\n", .{ runner.failed_line, err });
            app.exit_code = 2;
            c.sapp_request_quit();
            return;
        };
        if (step == .done) app.runner = null;
    }

    draw(arena);
    {
        // The pass ends even when a shot fails, so the next frame can
        // begin one.
        defer {
            c.sg_end_pass();
            c.sg_commit();
        }
        if (step == .shot) try shoot(arena, step.shot);
        if (app.pending_shot) |path| {
            app.pending_shot = null;
            try shoot(arena, path);
        }
    }
    if (step == .quit) c.sapp_request_quit();
}

fn shoot(arena: std.mem.Allocator, path: []const u8) !void {
    const w = app.s.view.width;
    const h = app.s.view.height;
    const rgba = try arena.alloc(u8, @as(usize, w) * h * 4);
    c.fv_read_pixels(@intCast(w), @intCast(h), rgba.ptr);
    // OpenGL gives the bottom row first; a PNG wants the top.
    const rgb = try arena.alloc(u8, @as(usize, w) * h * 3);
    for (0..h) |y| {
        const from = rgba[(h - 1 - y) * w * 4 ..][0 .. w * 4];
        const to = rgb[y * w * 3 ..][0 .. w * 3];
        for (0..w) |x| to[x * 3 ..][0..3].* = from[x * 4 ..][0..3].*;
    }
    const dir = std.Io.Dir.cwd();
    if (std.Io.Dir.path.dirname(path)) |parent| try dir.createDirPath(app.io, parent);
    const file = try dir.createFile(app.io, path, .{});
    defer file.close(app.io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writer(app.io, &buffer);
    try view.png.write(&writer.interface, w, h, rgb);
    try writer.interface.flush();
    try app.stderr.interface.print("fac-view: wrote {s}\n", .{path});
    try app.stderr.interface.flush();
}

// Drawing: `view.draw` makes the calls, here on sokol_gl, which does the
// matrices.

const palette = view.draw.palette;
const f = view.draw.f;

/// sokol_gl as `view.draw` calls it.
const Sgl = struct {
    pub fn beginQuads(_: Sgl) void {
        c.sgl_begin_quads();
    }
    pub fn beginLines(_: Sgl) void {
        c.sgl_begin_lines();
    }
    pub fn beginLineStrip(_: Sgl) void {
        c.sgl_begin_line_strip();
    }
    pub fn end(_: Sgl) void {
        c.sgl_end();
    }
    pub fn c3f(_: Sgl, r: f32, g: f32, b: f32) void {
        c.sgl_c3f(r, g, b);
    }
    pub fn c4f(_: Sgl, r: f32, g: f32, b: f32, a: f32) void {
        c.sgl_c4f(r, g, b, a);
    }
    pub fn v3f(_: Sgl, x: f32, y: f32, z: f32) void {
        c.sgl_v3f(x, y, z);
    }
    pub fn pushZ(_: Sgl, z: f32) void {
        c.sgl_push_matrix();
        c.sgl_translate(0, 0, z);
    }
    pub fn popZ(_: Sgl) void {
        c.sgl_pop_matrix();
    }
};

/// The map's terrain: its plates and walls cut from the heights
/// `terrain/terrain.py` made, built in, when the window opens.
var terrain: ?view.ground.Terrain = null;
var terrain_arena: std.heap.ArenaAllocator = undefined;

/// How many gray levels tall a plate is.
const terrain_band = 10;

fn bakeTerrain(gpa: std.mem.Allocator) void {
    terrain_arena = .init(gpa);
    terrain = view.ground.bake(terrain_arena.allocator(), @embedFile("terrain_heights"), terrain_band) catch null;
}

/// The terrain under the map: its plates and walls, the sea, and the rims.
fn drawTerrain() void {
    const t = terrain orelse return;
    c.sgl_begin_quads();
    for (t.quads) |q| {
        c.sgl_c3f(q.rgb[0], q.rgb[1], q.rgb[2]);
        for (q.corners) |p| c.sgl_v3f(p[0], p[1], p[2]);
    }
    c.sgl_end();
    c.sgl_begin_lines();
    for (t.lines) |l| {
        c.sgl_c3f(l.rgb[0], l.rgb[1], l.rgb[2]);
        for (l.ends) |p| c.sgl_v3f(p[0], p[1], p[2]);
    }
    c.sgl_end();
}

const pen: view.draw.Pen(Sgl) = .{ .gl = .{} };

fn draw(arena: std.mem.Allocator) void {
    const v = &app.s.view;
    var pass: c.sg_pass = .{ .swapchain = c.sglue_swapchain() };
    const bg = palette.background;
    pass.action.colors[0] = .{ .load_action = c.SG_LOADACTION_CLEAR, .clear_value = .{ .r = bg[0], .g = bg[1], .b = bg[2], .a = 1 } };
    c.sg_begin_pass(&pass);

    const w: f32 = @floatFromInt(v.width);
    const h: f32 = @floatFromInt(v.height);
    const cam = v.camera;
    const eye = cam.eye();
    const depth = cam.depthRange();
    c.sgl_defaults();
    c.sgl_load_pipeline(app.depth_pipeline);
    c.sgl_matrix_mode_projection();
    if (cam.now.ortho) {
        const hh: f32 = @floatCast(cam.halfHeight());
        c.sgl_ortho(-hh * w / h, hh * w / h, -hh, hh, @floatCast(depth[0]), @floatCast(depth[1]));
    } else {
        c.sgl_perspective(@floatCast(view.camera.radians(cam.fov_y)), w / h, @floatCast(depth[0]), @floatCast(depth[1]));
    }
    c.sgl_matrix_mode_modelview();
    c.sgl_lookat(f(eye[0]), f(eye[1]), f(eye[2]), f(cam.now.target[0]), f(cam.now.target[1]), f(cam.now.target[2]), 0, 0, 1);

    if (v.scene == .map and v.onGround() != null) drawTerrain();
    pen.scene(v, arena);
    // One sgl_draw a frame, in drawText: sokol_gl uploads its vertices at
    // the first draw of a frame, so a second would miss the overlay's.
    drawText(v, arena);
}

// Text. sokol_debugtext works in character cells of 8 pixels, scaled by
// its canvas: the default context draws at 8 pixels, `app.big_text` at
// `title_scale` times that, for names.
const title_scale = 1.5;

/// The font: the CPC's, with the few signs fac-view writes that it lacks
/// put where Latin-1 has them, so `printText` can map them.
fn font() c.sdtx_font_desc_t {
    const Font = struct {
        var data: [2048]u8 = undefined;
    };
    const cpc = c.sdtx_font_cpc();
    const from: [*]const u8 = @ptrCast(cpc.data.ptr.?);
    @memcpy(&Font.data, from[0..2048]);
    for ([_]struct { u8, [8]u8 }{
        .{ 0xB7, .{ 0, 0, 0, 0x18, 0x18, 0, 0, 0 } }, // middle dot
        .{ 0xD7, .{ 0, 0, 0x66, 0x3C, 0x18, 0x3C, 0x66, 0 } }, // multiplication sign
        .{ 0xB0, .{ 0x38, 0x6C, 0x38, 0, 0, 0, 0, 0 } }, // degree sign
    }) |glyph| @memcpy(Font.data[@as(usize, glyph[0]) * 8 ..][0..8], &glyph[1]);
    return .{ .data = .{ .ptr = &Font.data, .size = Font.data.len }, .first_char = 0, .last_char = 255 };
}

/// `text`, UTF-8, as the font's bytes: the signs it has where it has
/// them, a minus as a hyphen, and anything else as a question mark.
fn fontBytes(arena: std.mem.Allocator, text: []const u8) [:0]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const view_utf8 = std.unicode.Utf8View.init(text) catch return arena.dupeSentinel(u8, text, 0) catch "";
    var it = view_utf8.iterator();
    while (it.nextCodepoint()) |cp| {
        const byte: u8 = switch (cp) {
            0x20...0x7E, 0xB0, 0xB7, 0xD7 => @intCast(cp),
            0x2212, 0x2013, 0x2014 => '-',
            else => '?',
        };
        out.append(arena, byte) catch return "";
    }
    return out.toOwnedSliceSentinel(arena, 0) catch "";
}

/// Writes `text` with its left end at pixel `x`, its top at pixel `y`, in
/// the current context at `scale` (1 for 8 pixels, 2 for 16).
fn textAt(arena: std.mem.Allocator, text: []const u8, x: f64, y: f64, scale: f64, rgb: [3]f32) void {
    const cellpx = 8 * scale;
    c.sdtx_pos(@floatCast(x / cellpx), @floatCast(y / cellpx));
    c.sdtx_color3f(rgb[0], rgb[1], rgb[2]);
    c.sdtx_puts(fontBytes(arena, text).ptr);
}

/// How wide `text` draws, in pixels, at `scale`.
fn textWidth(text: []const u8, scale: f64) f64 {
    const n = std.unicode.utf8CountCodepoints(text) catch text.len;
    return @as(f64, @floatFromInt(n)) * 8 * scale;
}

/// A rectangle in pixels on the overlay, filled or outlined.
fn pixelRect(x: f64, y: f64, w: f64, h: f64, rgb: [3]f32, alpha: f32, filled: bool) void {
    if (filled) {
        c.sgl_begin_quads();
        c.sgl_c4f(rgb[0], rgb[1], rgb[2], alpha);
        pen.quad(.{ f(x), f(y), 0 }, .{ f(x + w), f(y), 0 }, .{ f(x + w), f(y + h), 0 }, .{ f(x), f(y + h), 0 });
    } else {
        c.sgl_begin_lines();
        c.sgl_c4f(rgb[0], rgb[1], rgb[2], alpha);
        const x0 = x + 0.5;
        const y0 = y + 0.5;
        pen.rect(x0, y0, x0 + w - 1, y0 + h - 1, 0);
    }
    c.sgl_end();
}

/// The HUD, top left: its first line the title, in the accent; then the
/// rest, the keys dimmer. On a floor, what it holds as
/// chips along the bottom and the camera under them, as the mockup has.
/// Labels sit beside what they name.
fn drawText(v: *view.View, arena: std.mem.Allocator) void {
    const w: f32 = @floatFromInt(v.width);
    const h: f32 = @floatFromInt(v.height);
    const lines = app.s.hud(arena) catch &.{};
    const laid = if (v.scene == .floor) v.laidFloor() else null;

    c.sgl_defaults();
    c.sgl_load_pipeline(app.overlay_pipeline);
    c.sgl_matrix_mode_projection();
    c.sgl_ortho(0, w, h, 0, -1, 1);

    c.sdtx_set_context(app.big_text);
    c.sdtx_canvas(w / title_scale, h / title_scale);
    c.sdtx_set_context(c.sdtx_default_context());
    c.sdtx_canvas(w, h);

    // The lines the chips say again are left out of the HUD.
    const stats = if (laid) |l| std.fmt.allocPrint(arena, "{d} x {d} m, ", .{ l.width * l.cell_m, l.height * l.cell_m }) catch "" else "";
    var hud_lines: std.ArrayList([]const u8) = .empty;
    for (lines) |l| {
        if (stats.len > 0 and std.mem.startsWith(u8, l, stats)) continue;
        hud_lines.append(arena, l) catch {}; // a line short of memory is a line not shown
    }

    // A faint panel behind the HUD, so it reads over the map.
    var widest: f64 = 0;
    for (hud_lines.items) |l| widest = @max(widest, textWidth(l, 1));
    const pad = 12.0;
    const title_h = 15.0;
    const line_h = 13.0;
    const panel_h = pad * 2 + title_h + @as(f64, @floatFromInt(hud_lines.items.len -| 1)) * line_h;
    if (hud_lines.items.len > 0) pixelRect(0, 0, widest + pad * 2, panel_h, palette.background, 0.82, true);

    for (hud_lines.items, 0..) |l, k| {
        if (k == 0) {
            textAt(arena, l, pad, pad, 1, palette.accent);
            continue;
        }
        const keys = std.mem.indexOf(u8, l, "drag ") != null or std.mem.startsWith(u8, l, "Click a block");
        textAt(arena, l, pad, pad + title_h + @as(f64, @floatFromInt(k - 1)) * line_h, 1, if (keys) palette.muted else palette.body);
    }

    if (laid) |l| drawChips(v, arena, l, w, h);

    // Labels: a block's on its top, a port's beside it.
    const labels = v.labels(arena) catch &.{};
    for (labels) |label| {
        const p = v.camera.project(label.at, w, h) orelse continue;
        if (p[0] < 0 or p[1] < 0 or p[0] > w or p[1] > h) continue;
        drawLabel(arena, v.scene, label, p, w);
    }

    drawButtons(v, arena);

    c.sgl_draw();
    c.sdtx_context_draw(c.sdtx_default_context());
    c.sdtx_context_draw(app.big_text);
}

/// The view's buttons: a dark plate, an edge in the accent for the one to
/// press, lighter under the mouse, and the label inside.
fn drawButtons(v: *view.View, arena: std.mem.Allocator) void {
    const list = v.buttons(arena) catch return;
    for (list) |b| {
        const hover = app.mouse[0] >= b.x and app.mouse[1] >= b.y and app.mouse[0] < b.x + b.w and app.mouse[1] < b.y + b.h;
        pixelRect(b.x, b.y, b.w, b.h, if (b.primary) palette.accent_fill else palette.background, if (hover) 1 else 0.88, true);
        pixelRect(b.x, b.y, b.w, b.h, if (b.primary) palette.accent else if (hover) palette.body else palette.chip_edge, 1, false);
        textAt(arena, b.label, b.x + 10, b.y + (b.h - 8) / 2, 1, if (b.primary) palette.accent else if (hover) palette.text else palette.body);
    }
}

/// One label at pixel `p`: on the floor a block's letter in the accent and
/// its name at twice the size over what makes it, or a port's swatch with
/// its way and its flow beside it; on the map one line.
fn drawLabel(arena: std.mem.Allocator, scene: view.Scene, label: view.View.Label, p: [2]f64, w: f32) void {
    if (scene == .map) {
        // Pulled back left when it would run off the right edge.
        const x = @max(0, @min(p[0], @as(f64, w) - textWidth(label.text, 1)));
        textAt(arena, label.text, x, p[1], 1, palette.body);
        return;
    }
    if (label.lead.len > 0) {
        // A block: two lines centered on its top.
        const title_w = textWidth(label.lead, title_scale) + textWidth(label.text, title_scale);
        const x = p[0] - title_w / 2;
        const y = p[1] - 8 * title_scale - 2;
        c.sdtx_set_context(app.big_text);
        textAt(arena, label.lead, x, y, title_scale, palette.accent);
        textAt(arena, label.text, x + textWidth(label.lead, title_scale), y, title_scale, palette.text);
        c.sdtx_set_context(c.sdtx_default_context());
        textAt(arena, label.detail, p[0] - textWidth(label.detail, 1) / 2, p[1] + 3, 1, palette.detail);
        return;
    }
    // A port: a swatch at it, its way above its flow beside it.
    const swatch = 10.0;
    pixelRect(p[0] - swatch / 2, p[1] - swatch / 2, swatch, swatch, if (label.item.len > 0) view.colorOf(label.item) else palette.body, 1, true);
    const gap = 10.0;
    const wide = @max(textWidth(label.heading, 1), textWidth(label.text, 1));
    const beside = switch (label.anchor) {
        .start => p[0] + swatch / 2 + gap,
        .end => p[0] - swatch / 2 - gap - wide,
        .center => p[0] - wide / 2,
    };
    // Kept on the screen when the port is near its edge.
    const x = std.math.clamp(beside, 4, @max(4, @as(f64, w) - wide - 4));
    const y = if (label.anchor == .center) p[1] + swatch else p[1] - 11;
    const align_right = label.anchor == .end;
    textAt(arena, label.heading, if (align_right) x + wide - textWidth(label.heading, 1) else x, y, 1, palette.muted);
    textAt(arena, label.text, if (align_right) x + wide - textWidth(label.text, 1) else x, y + 12, 1, palette.body);
}

/// Along the bottom of a floor: what it holds as chips, a crossing in the
/// accent, and under them how the camera looks.
fn drawChips(v: *view.View, arena: std.mem.Allocator, laid: view.floor_scene.Floor, w: f32, h: f32) void {
    _ = w;
    var byproducts: usize = 0;
    for (laid.belts) |belt| byproducts += @intFromBool(belt.byproduct);
    const left: u64 = if (view.draw.crossings(arena, laid)) |list| list.len else |_| 0;
    const Chip = struct { text: []const u8, rgb: [3]f32, edge: [3]f32 };
    const plural = struct {
        fn s(n: anytype) []const u8 {
            return if (n == 1) "" else "s";
        }
    }.s;
    const chips = [_]Chip{
        .{ .text = std.fmt.allocPrint(arena, "{d} block{s}", .{ laid.blocks.len, plural(laid.blocks.len) }) catch "", .rgb = palette.body, .edge = palette.chip_edge },
        .{ .text = std.fmt.allocPrint(arena, "{d} belt{s}", .{ laid.belts.len, plural(laid.belts.len) }) catch "", .rgb = palette.body, .edge = palette.chip_edge },
        // A crossing lifted a level is no crossing on the floor: the chip
        // marks only those left, and counts the lifts.
        if (laid.ramps + laid.lifts > 0)
            .{ .text = std.fmt.allocPrint(arena, "{d} crossing{s} over, {d} ramps{s}", .{ laid.crossings - @min(laid.crossings, left), plural(laid.crossings - @min(laid.crossings, left)), laid.ramps, if (laid.lifts > 0) std.fmt.allocPrint(arena, ", {d} lifts", .{laid.lifts}) catch "" else "" }) catch "", .rgb = if (left > 0) palette.accent else palette.body, .edge = if (left > 0) palette.accent_edge else palette.chip_edge }
        else
            .{ .text = std.fmt.allocPrint(arena, "{d} crossing{s}", .{ laid.crossings, plural(laid.crossings) }) catch "", .rgb = if (laid.crossings > 0) palette.accent else palette.body, .edge = if (laid.crossings > 0) palette.accent_edge else palette.chip_edge },
        .{ .text = std.fmt.allocPrint(arena, "{d} foundation{s}", .{ laid.foundations, plural(laid.foundations) }) catch "", .rgb = palette.body, .edge = palette.chip_edge },
        .{ .text = if (byproducts == 0) "byproducts: none" else std.fmt.allocPrint(arena, "byproducts: {d} belt{s}", .{ byproducts, plural(byproducts) }) catch "", .rgb = palette.muted, .edge = palette.chip_edge },
        .{ .text = if (laid.fits) "fits" else "does not fit", .rgb = if (laid.fits) palette.muted else palette.accent, .edge = if (laid.fits) palette.chip_edge else palette.accent_edge },
    };
    const caption_y = @as(f64, h) - 22;
    const chip_h = 20.0;
    const chip_y = caption_y - chip_h - 10;
    var x: f64 = 12;
    for (chips) |chip| {
        const cw = textWidth(chip.text, 1) + 16;
        pixelRect(x, chip_y, cw, chip_h, chip.edge, 1, false);
        textAt(arena, chip.text, x + 8, chip_y + 6, 1, chip.rgb);
        x += cw + 8;
    }
    const cam = v.camera.now;
    const caption = std.fmt.allocPrint(arena, "{d} \u{d7} {d} m \u{b7} {d} m grid \u{b7} {s}, yaw {d:.0}\u{b0}, pitch {d:.1}\u{b0}", .{
        laid.width * laid.cell_m, laid.height * laid.cell_m, 8, if (cam.ortho) "orthographic" else "perspective", cam.yaw, cam.pitch,
    }) catch "";
    textAt(arena, caption, 12, caption_y, 1, palette.muted);
}

// Input: every event becomes a command, the same a script would give.

fn onEvent(event: [*c]const c.sapp_event) callconv(.c) void {
    handle(event.*) catch |err| {
        app.stderr.interface.print("fac-view: {t}\n", .{err}) catch {}; // stderr is the last resort
    };
}

fn handle(e: c.sapp_event) !void {
    app.bg.lock.lockUncancelable(app.io);
    defer app.bg.lock.unlock(app.io);
    const arena = app.frame_arena.allocator();
    const v = &app.s.view;
    // A person's input stops a script that is still running.
    if (app.runner != null and e.type != c.SAPP_EVENTTYPE_MOUSE_MOVE) {
        if (e.type == c.SAPP_EVENTTYPE_KEY_DOWN or e.type == c.SAPP_EVENTTYPE_MOUSE_DOWN) app.runner = null else return;
    }
    switch (e.type) {
        c.SAPP_EVENTTYPE_MOUSE_MOVE, c.SAPP_EVENTTYPE_MOUSE_DOWN, c.SAPP_EVENTTYPE_MOUSE_UP, c.SAPP_EVENTTYPE_MOUSE_SCROLL => app.mouse = .{ e.mouse_x, e.mouse_y },
        else => {},
    }
    const command: ?view.Command = switch (e.type) {
        c.SAPP_EVENTTYPE_MOUSE_DOWN => blk: {
            app.button = e.mouse_button;
            app.down_at = .{ e.mouse_x, e.mouse_y };
            app.moved = false;
            break :blk null;
        },
        c.SAPP_EVENTTYPE_MOUSE_MOVE => blk: {
            const button = app.button orelse break :blk null;
            if (@abs(e.mouse_x - app.down_at[0]) + @abs(e.mouse_y - app.down_at[1]) > 4) app.moved = true;
            if (!app.moved) break :blk null;
            const d: [2]f64 = .{ e.mouse_dx, e.mouse_dy };
            break :blk if (button == c.SAPP_MOUSEBUTTON_LEFT) .{ .drag = .{ .dx = d[0], .dy = d[1] } } else .{ .pan = .{ .dx = d[0], .dy = d[1] } };
        },
        c.SAPP_EVENTTYPE_MOUSE_UP => blk: {
            const was = app.button;
            app.button = null;
            if (was == c.SAPP_MOUSEBUTTON_LEFT and !app.moved) {
                // A second click on the map, soon and near the first, on
                // the factory the first picked, goes inside it.
                const again = v.frames -| app.last_click_frame <= double_click_frames and
                    @abs(e.mouse_x - app.last_click[0]) + @abs(e.mouse_y - app.last_click[1]) < 8;
                app.last_click_frame = v.frames;
                app.last_click = .{ e.mouse_x, e.mouse_y };
                if (again and v.scene == .map and v.picked != null and (try v.buttonAt(arena, e.mouse_x, e.mouse_y)) == null) {
                    if (v.pickMap(e.mouse_x, e.mouse_y)) |point| if (v.factoryAt(point) == v.picked) {
                        app.last_click_frame = 0;
                        break :blk .{ .enter = v.picked };
                    };
                }
                break :blk .{ .click = .{ .x = e.mouse_x, .y = e.mouse_y, .place = e.modifiers & c.SAPP_MODIFIER_SHIFT != 0 } };
            }
            break :blk null;
        },
        c.SAPP_EVENTTYPE_MOUSE_SCROLL => .{ .scroll = e.scroll_y },
        c.SAPP_EVENTTYPE_KEY_DOWN => switch (e.key_code) {
            c.SAPP_KEYCODE_LEFT_BRACKET => .{ .radius = @max(100, v.radius_cm / 5 * 4 / 100 * 100) },
            c.SAPP_KEYCODE_RIGHT_BRACKET => .{ .radius = @min(fac.view.command.max_radius_m * 100, @max(100, (v.radius_cm / 4 * 5 + 99) / 100 * 100)) },
            // S saves; Shift-S scouts places for the design's goals.
            c.SAPP_KEYCODE_S => if (e.modifiers & c.SAPP_MODIFIER_SHIFT != 0) .{ .scout = .{ .around = fac.view.command.default_scout_m } } else .save,
            // 1 to 9 pick that candidate of the scout.
            c.SAPP_KEYCODE_1, c.SAPP_KEYCODE_2, c.SAPP_KEYCODE_3, c.SAPP_KEYCODE_4, c.SAPP_KEYCODE_5, c.SAPP_KEYCODE_6, c.SAPP_KEYCODE_7, c.SAPP_KEYCODE_8, c.SAPP_KEYCODE_9 => .{ .pick = @intCast(e.key_code - c.SAPP_KEYCODE_0) },
            c.SAPP_KEYCODE_F => .camera_fit,
            // G shows the ground, or the flat map.
            c.SAPP_KEYCODE_G => .{ .terrain = !v.terrain },
            c.SAPP_KEYCODE_T => .camera_top,
            c.SAPP_KEYCODE_V => if (v.camera.goal.ortho) .camera_persp else .camera_iso,
            c.SAPP_KEYCODE_F12 => .{ .shot = try arena.print("fac-view-{d}.png", .{v.frames}) },
            // Inside a factory, Esc and Backspace go back to the map;
            // on the map Esc closes the window.
            c.SAPP_KEYCODE_ESCAPE => if (v.inside != null) .leave else .quit,
            c.SAPP_KEYCODE_BACKSPACE => if (v.inside != null) .leave else null,
            // Enter goes inside the picked factory.
            c.SAPP_KEYCODE_ENTER, c.SAPP_KEYCODE_KP_ENTER => if (v.scene == .map and v.picked != null) .{ .enter = null } else null,
            // The planned factories: Tab selects the next, Shift-Tab none,
            // Delete drops the selected one.
            c.SAPP_KEYCODE_TAB => .{ .select = if (e.modifiers & c.SAPP_MODIFIER_SHIFT != 0) .none else .next },
            c.SAPP_KEYCODE_DELETE => .drop,
            // A design's decisions, as their lines.
            c.SAPP_KEYCODE_P => passSelected(),
            c.SAPP_KEYCODE_I => .{ .in = nextSide(app.s.design.in, .west) },
            c.SAPP_KEYCODE_O => .{ .out = nextSide(app.s.design.out, .east) },
            // R faces the input at the mouse; Shift-R turns on to the next
            // multiple of 15 degrees clockwise.
            c.SAPP_KEYCODE_R => if (e.modifiers & c.SAPP_MODIFIER_SHIFT != 0) .{ .turn = (app.s.design.turn / 15 + 1) * 15 % 360 } else faceMouse(),
            // L runs the transport line toward the mouse; Shift-L lets fac
            // pick it (`toward best`).
            c.SAPP_KEYCODE_L => if (e.modifiers & c.SAPP_MODIFIER_SHIFT != 0) .{ .toward = .best } else towardMouse(),
            c.SAPP_KEYCODE_U => .undo,
            c.SAPP_KEYCODE_C => .commit,
            c.SAPP_KEYCODE_M => .{ .scene = .{ .kind = if (v.scene == .map) .floor else .map, .args = &.{} } },
            else => null,
        },
        else => null,
    };
    const cmd = command orelse return;
    // The camera moves at once, and a script's input runs as it did; the
    // rest waits for the worker, in order.
    if (app.runner != null or cmd.movesCamera()) return effect(try app.s.apply(arena, cmd, &app.stdout.interface));
    var text: std.Io.Writer.Allocating = .init(app.gpa);
    errdefer text.deinit();
    try view.command.format(cmd, &text.writer);
    const owned = try text.toOwnedSlice();
    errdefer app.gpa.free(owned);
    try app.input.append(app.gpa, owned);
}

/// `turn toward` the map point under the mouse, on the map.
fn faceMouse() ?view.Command {
    const v = &app.s.view;
    if (v.scene != .map) return null;
    const point = v.pickMap(app.mouse[0], app.mouse[1]) orelse return null;
    return .{ .turn_toward = point };
}

/// `toward` the map point under the mouse, on the map.
fn towardMouse() ?view.Command {
    const v = &app.s.view;
    if (v.scene != .map) return null;
    const point = v.pickMap(app.mouse[0], app.mouse[1]) orelse return null;
    return .{ .toward = .{ .point = point } };
}

/// `pass` for the selected input, when one is: the session says whether
/// it can be passed.
fn passSelected() ?view.Command {
    const selected = app.s.view.selected orelse return null;
    const laid = app.s.view.laidFloor() orelse return null;
    return switch (selected) {
        .input => |k| .{ .pass = laid.inputs[k].item.name },
        .output => |k| .{ .pass = laid.outputs[k].item.name },
        .block => null,
    };
}

/// The side after `side` going clockwise, or `first` with none set.
fn nextSide(side: ?view.command.Side, first: view.command.Side) view.command.Side {
    const now = side orelse return first;
    return @fromBackingInt(@intCast(@backingInt(now) +% 1));
}
