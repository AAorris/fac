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

const std = @import("std");
const fac = @import("fac");
const dataset = @import("dataset").dataset;
const c = @import("c");
const view = fac.view;
const Session = fac.session.Session;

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
    /// The mouse: which button is down, where it went down, and whether it
    /// moved far enough to be a drag rather than a click.
    button: ?c.sapp_mousebutton = null,
    down_at: [2]f32 = .{ 0, 0 },
    moved: bool = false,
    /// Where the mouse last was, in pixels: R faces the factory at it.
    mouse: [2]f32 = .{ 0, 0 },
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
};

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
        .s = undefined,
        .runner = if (options.script_path != null) .{ .lines = lines } else null,
        .stdout = std.Io.File.stdout().writerStreaming(init.io, &stdout_buffer),
        .stderr = stderr,
        .frame_arena = .init(init.gpa),
    };
    defer app.frame_arena.deinit();
    var why: []const u8 = "";
    app.s = Session.init(init.gpa, init.io, cwd, &dataset, app.in.fac(), options, &app.stdout.interface, arena, &why) catch |err| {
        try app.stderr.interface.print("fac-view: {s}\n", .{if (err == error.Refused) why else @errorName(err)});
        try app.stderr.interface.flush();
        return 1;
    };
    defer app.s.deinit();
    app.s.echo = true;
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
    const cam = &app.s.view.camera;
    if (app.typed_wait > 0) {
        app.typed_wait -= 1;
        return;
    }
    if (app.typed_settle > 0) {
        app.typed_settle -= 1;
        if (!cam.settled() and app.typed_settle > 0) return;
        cam.snap();
        app.typed_settle = 0;
    }
    // A shot asked for is taken after this frame draws: the lines after it
    // run on the next.
    if (app.pending_shot != null) return;
    while (true) {
        app.typed_mutex.lockUncancelable(app.io);
        const typed = if (app.typed.items.len > 0) app.typed.orderedRemove(0) else null;
        app.typed_mutex.unlock(app.io);
        const text = typed orelse return;
        defer app.gpa.free(text);
        const e = try app.s.applyTyped(arena, text, &app.stdout.interface);
        try effect(e);
        switch (e) {
            .none => {},
            .shot, .quit => return,
            .wait => |n| if (n > 0) {
                app.typed_wait = n - 1;
                return;
            },
            .settle => if (!cam.settled()) {
                app.typed_settle = typed_settle_frames;
                return;
            } else cam.snap(),
        }
    }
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
    c.sgl_setup(&.{ .max_vertices = 1 << 20, .max_commands = 1 << 14, .logger = .{ .func = c.slog_func } });
    var text: c.sdtx_desc_t = .{ .logger = .{ .func = c.slog_func } };
    text.fonts[0] = c.sdtx_font_cpc();
    c.sdtx_setup(&text);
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
    if (app.since_poll >= poll_seconds) {
        app.since_poll = 0;
        try app.s.poll(&app.stdout.interface);
    }
    try runTyped(arena);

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

// Drawing. Everything is in meters, x east, y north, z up
// (`view.camera`); sokol_gl does the matrices.

const background = [3]f32{ 0.07, 0.08, 0.10 };

fn draw(arena: std.mem.Allocator) void {
    const v = &app.s.view;
    var pass: c.sg_pass = .{ .swapchain = c.sglue_swapchain() };
    pass.action.colors[0] = .{ .load_action = c.SG_LOADACTION_CLEAR, .clear_value = .{ .r = background[0], .g = background[1], .b = background[2], .a = 1 } };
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

    switch (v.scene) {
        .map => drawMap(v, arena),
        .floor => drawFloor(v, arena),
    }
    c.sgl_draw();
    drawText(v, arena);
}

fn f(x: f64) f32 {
    return @floatCast(x);
}

fn color(rgb: [3]f32, scale: f32) void {
    c.sgl_c3f(rgb[0] * scale, rgb[1] * scale, rgb[2] * scale);
}

/// A box from `lo` to `hi`, its six faces shaded by which way they face.
fn box(lo: view.Vec3, hi: view.Vec3, rgb: [3]f32) void {
    const x0 = f(lo[0]);
    const y0 = f(lo[1]);
    const z0 = f(lo[2]);
    const x1 = f(hi[0]);
    const y1 = f(hi[1]);
    const z1 = f(hi[2]);
    c.sgl_begin_quads();
    color(rgb, 1.0); // top
    quad(.{ x0, y0, z1 }, .{ x1, y0, z1 }, .{ x1, y1, z1 }, .{ x0, y1, z1 });
    color(rgb, 0.8); // south and north
    quad(.{ x0, y0, z0 }, .{ x1, y0, z0 }, .{ x1, y0, z1 }, .{ x0, y0, z1 });
    quad(.{ x0, y1, z0 }, .{ x1, y1, z0 }, .{ x1, y1, z1 }, .{ x0, y1, z1 });
    color(rgb, 0.62); // west and east
    quad(.{ x0, y0, z0 }, .{ x0, y1, z0 }, .{ x0, y1, z1 }, .{ x0, y0, z1 });
    quad(.{ x1, y0, z0 }, .{ x1, y1, z0 }, .{ x1, y1, z1 }, .{ x1, y0, z1 });
    c.sgl_end();
}

fn quad(a: [3]f32, b: [3]f32, d: [3]f32, e: [3]f32) void {
    for ([_][3]f32{ a, b, d, e }) |p| c.sgl_v3f(p[0], p[1], p[2]);
}

fn line(a: view.Vec3, b: view.Vec3) void {
    c.sgl_v3f(f(a[0]), f(a[1]), f(a[2]));
    c.sgl_v3f(f(b[0]), f(b[1]), f(b[2]));
}

/// Lines every `step` meters across the rectangle, at height `z`.
fn grid(lo: [2]f64, hi: [2]f64, step: f64, z: f64, rgb: [3]f32) void {
    c.sgl_begin_lines();
    color(rgb, 1);
    var x = @ceil(lo[0] / step) * step;
    while (x <= hi[0]) : (x += step) line(.{ x, lo[1], z }, .{ x, hi[1], z });
    var y = @ceil(lo[1] / step) * step;
    while (y <= hi[1]) : (y += step) line(.{ lo[0], y, z }, .{ hi[0], y, z });
    c.sgl_end();
}

fn drawMap(v: *view.View, arena: std.mem.Allocator) void {
    const nodes = v.data.map.nodes;
    // The map's extent, with a margin.
    var lo: [2]f64 = .{ std.math.inf(f64), std.math.inf(f64) };
    var hi: [2]f64 = .{ -std.math.inf(f64), -std.math.inf(f64) };
    for (nodes) |node| {
        const p = view.camera.toRender(node.position.x, node.position.y, 0);
        for (0..2) |k| {
            lo[k] = @min(lo[k], p[k] - 500);
            hi[k] = @max(hi[k], p[k] + 500);
        }
    }
    c.sgl_begin_quads();
    c.sgl_c3f(0.11, 0.13, 0.15);
    quad(.{ f(lo[0]), f(lo[1]), -0.5 }, .{ f(hi[0]), f(lo[1]), -0.5 }, .{ f(hi[0]), f(hi[1]), -0.5 }, .{ f(lo[0]), f(hi[1]), -0.5 });
    c.sgl_end();
    grid(lo, hi, 1000, 0, .{ 0.26, 0.29, 0.33 });
    if (v.camera.now.distance < 2500) grid(lo, hi, 100, 0, .{ 0.17, 0.19, 0.22 });

    // Each node a column, its height by purity, its color by resource;
    // with an origin set, those out of reach dimmed.
    const any_origin = v.origin != null;
    const half: f64 = @max(6, v.camera.now.distance / 250);
    for (nodes, v.in_reach) |node, in| {
        const p = view.camera.toRender(node.position.x, node.position.y, 0);
        const tall = @as(f64, switch (node.purity) {
            .impure => 25,
            .normal => 50,
            .pure => 100,
        }) * @max(1, v.camera.now.distance / 2500);
        const rgb = view.colorOf(v.data.items[node.resource].key);
        const scale: f32 = if (!any_origin or in) 1 else 0.35;
        box(.{ p[0] - half, p[1] - half, 0 }, .{ p[0] + half, p[1] + half, tall }, .{ rgb[0] * scale, rgb[1] * scale, rgb[2] * scale });
    }

    if (v.origin) |o| {
        const center = view.camera.toRender(o.x, o.y, 0);
        const r = @as(f64, @floatFromInt(v.radius_cm)) / 100;
        c.sgl_begin_line_strip();
        c.sgl_c3f(1, 0.85, 0.3);
        for (0..129) |k| {
            const a = @as(f64, @floatFromInt(k)) / 128 * std.math.tau;
            c.sgl_v3f(f(center[0] + @cos(a) * r), f(center[1] + @sin(a) * r), 1);
        }
        c.sgl_end();
        const pin = @max(4, v.camera.now.distance / 400);
        box(.{ center[0] - pin, center[1] - pin, 0 }, .{ center[0] + pin, center[1] + pin, pin * 12 }, .{ 1, 0.85, 0.3 });
    }
    drawWorld(v, arena);
    if (v.factory) |g| drawFactory(v, g, arena, .selected);
    if (v.scout) |sc| drawScout(v, sc);
}

/// fac's scout as it plays back: a short post at each place tried (red
/// where no line covers the supply), each candidate's line from its place
/// to its last station, bright while it stands and faint once beaten, and
/// the picked one green. A ring marks where fac looks now.
fn drawScout(v: *view.View, sc: view.scout_scene.Scout) void {
    const unit = @max(1, v.camera.now.distance / 600);
    var last_place: ?[2]f64 = null;
    for (sc.events[0..sc.shown]) |event| switch (event) {
        .place => |p| {
            last_place = p.at;
            box(.{ p.at[0] - unit * 2, -p.at[1] - unit * 2, 0 }, .{ p.at[0] + unit * 2, -p.at[1] + unit * 2, unit * 6 }, .{ 0.55, 0.55, 0.6 });
        },
        .none => if (last_place) |at| box(.{ at[0] - unit * 2.5, -at[1] - unit * 2.5, 0 }, .{ at[0] + unit * 2.5, -at[1] + unit * 2.5, unit * 8 }, .{ 0.8, 0.25, 0.2 }),
        else => {},
    };
    const gold = [3]f32{ 1, 0.8, 0.25 };
    const green = [3]f32{ 0.4, 1, 0.5 };
    // Beaten first, so standing lines draw over them.
    for (sc.candidates, sc.status) |cand, status| {
        if (status != .beaten or sc.picked == cand.number) continue;
        c.sgl_begin_lines();
        color(.{ 0.6, 0.5, 0.35 }, 0.6);
        line(flat(cand.line.from, 2.2), flat(cand.line.end(), 2.2));
        c.sgl_end();
    }
    for (sc.candidates, sc.status) |cand, status| {
        const picked = sc.picked == cand.number;
        if (status != .standing and !picked) continue;
        const rgb = if (picked) green else gold;
        const width: f64 = if (picked) 2.2 else 1.4;
        ribbon(cand.line.from, cand.line.end(), width * unit, 2.4, rgb);
        for (cand.line.stations) |station| box(.{ station.at[0] - unit * 1.5, -station.at[1] - unit * 1.5, 0 }, .{ station.at[0] + unit * 1.5, -station.at[1] + unit * 1.5, unit * 8 }, rgb);
        const at = cand.line.from;
        box(.{ at[0] - unit * 3, -at[1] - unit * 3, 0 }, .{ at[0] + unit * 3, -at[1] + unit * 3, unit * 24 }, rgb);
    }
    if (!sc.done()) if (sc.looking()) |at| {
        const r = 12 * unit;
        c.sgl_begin_line_strip();
        c.sgl_c3f(1, 1, 1);
        for (0..49) |k| {
            const a = @as(f64, @floatFromInt(k)) / 48 * std.math.tau;
            c.sgl_v3f(f(at[0] + @cos(a) * r), f(-at[1] + @sin(a) * r), 3);
        }
        c.sgl_end();
    };
}

/// A map point in meters, y south, in the drawing frame, y north.
fn flat(p: [2]f64, z: f64) view.Vec3 {
    return .{ p[0], -p[1], z };
}

fn flat3(p: [2]f64, z: f64) [3]f32 {
    return .{ f(p[0]), f(-p[1]), f(z) };
}

/// A flat ribbon from `a` to `b`, `half` meters to each side, at height `z`.
fn ribbon(a: [2]f64, b: [2]f64, half: f64, z: f64, rgb: [3]f32) void {
    const dx = b[0] - a[0];
    const dy = b[1] - a[1];
    const len = @sqrt(dx * dx + dy * dy);
    if (len < 1e-6) return;
    const nx = -dy / len * half;
    const ny = dx / len * half;
    c.sgl_begin_quads();
    color(rgb, 1);
    quad(flat3(.{ a[0] + nx, a[1] + ny }, z), flat3(.{ b[0] + nx, b[1] + ny }, z), flat3(.{ b[0] - nx, b[1] - ny }, z), flat3(.{ a[0] - nx, a[1] - ny }, z));
    c.sgl_end();
}

/// The world: each factory in the state as fac laid it out, built ones
/// solid, part-built ones lower and tan, committed ones an outline; and the
/// planned factories not selected, a violet outline.
fn drawWorld(v: *view.View, arena: std.mem.Allocator) void {
    if (v.world) |w| for (w.factories) |wf| {
        const g = wf.ghost orelse continue;
        drawFactory(v, g, arena, switch (wf.status) {
            .built => .built,
            .part_built => .part_built,
            .committed => .committed,
        });
    };
    for (v.planned) |p| if (p.ghost) |g| drawFactory(v, g, arena, .planned);
}

/// How a factory's box is drawn: the selected planned one as a dark tile,
/// a built one as a slab, a committed or other planned one as an outline.
const Look = enum {
    selected,
    built,
    part_built,
    committed,
    planned,

    /// The slab's fill and height in meters, or none.
    fn fill(look: Look) ?struct { rgb: [3]f32, height: f64 } {
        return switch (look) {
            .selected => .{ .rgb = .{ 0.10, 0.30, 0.36 }, .height = 0.6 },
            .built => .{ .rgb = .{ 0.30, 0.36, 0.44 }, .height = 4 },
            .part_built => .{ .rgb = .{ 0.44, 0.38, 0.26 }, .height = 2 },
            .committed, .planned => null,
        };
    }

    fn edge(look: Look) [3]f32 {
        return switch (look) {
            .selected => .{ 0.55, 0.95, 1 },
            .built => .{ 0.82, 0.87, 0.93 },
            .part_built => .{ 0.95, 0.8, 0.5 },
            .committed => .{ 0.95, 0.95, 0.95 },
            .planned => .{ 0.75, 0.55, 1 },
        };
    }
};

/// A slab over a turned box: its top at `height`, and its four sides.
fn slab(corners: [4][2]f64, height: f64, rgb: [3]f32) void {
    c.sgl_begin_quads();
    color(rgb, 1);
    quad(flat3(corners[0], height), flat3(corners[1], height), flat3(corners[2], height), flat3(corners[3], height));
    color(rgb, 0.75);
    for (0..4) |k| {
        const a = corners[k];
        const b = corners[(k + 1) % 4];
        quad(flat3(a, 0), flat3(b, 0), flat3(b, height), flat3(a, height));
    }
    c.sgl_end();
}

/// The factory as a black box on the map: its edges, the side its inputs
/// come in (green) and the side its outputs leave (orange), a post at each
/// input and output, and the trunk out of the input side, a lane per mined resource,
/// with a straight spur from every node the plan picked. With a transport
/// line, fac's line instead: a station where each spur joins it.
fn drawFactory(v: *view.View, g: view.ghost.Ghost, arena: std.mem.Allocator, look: Look) void {
    // Meters a pixel or so across, so lines stay seen from far away.
    const unit = @max(1, v.camera.now.distance / 600);
    const corners = g.corners();
    const top: f64 = if (look.fill()) |fill| fill.height else 0;
    if (look.fill()) |fill| slab(corners, fill.height, fill.rgb);
    // An outline a little wider than a line, so a committed factory reads
    // from afar.
    for (0..4) |k| ribbon(corners[k], corners[(k + 1) % 4], if (look == .selected) 0.3 * unit else 0.8 * unit, top + 0.4, look.edge());

    // A floor's side is a pair of its corners, whatever the turn: west is
    // the south-west corner to the north-west one.
    const in_side = view.command.parseSide(g.floor.in) orelse .west;
    const out_side = view.command.parseSide(g.floor.out) orelse .east;
    for ([_]struct { view.command.Side, [3]f32 }{ .{ in_side, .{ 0.35, 0.95, 0.45 } }, .{ out_side, .{ 1, 0.6, 0.2 } } }) |edge| {
        const ends: [2]usize = switch (edge[0]) {
            .north => .{ 0, 1 },
            .east => .{ 1, 2 },
            .south => .{ 2, 3 },
            .west => .{ 3, 0 },
        };
        ribbon(corners[ends[0]], corners[ends[1]], 1.2 * unit, top + 0.8, edge[1]);
    }

    // A node the plan picked stands taller than the columns around it.
    const half: f64 = @max(6, v.camera.now.distance / 250);
    const tall = 160 * @max(1, v.camera.now.distance / 2500);
    for ((g.buses(arena) catch &.{})) |bus| {
        // The item's color lifted toward white, so a dark ore still reads
        // against the dark map.
        const base = view.colorOf(bus.item.key);
        const rgb = [3]f32{ 0.45 + base[0] * 0.55, 0.45 + base[1] * 0.55, 0.45 + base[2] * 0.55 };
        ribbon(bus.from, bus.to, 1.2 * unit, 1.6, rgb);
        box(.{ bus.from[0] - unit * 1.5, -bus.from[1] - unit * 1.5, 0 }, .{ bus.from[0] + unit * 1.5, -bus.from[1] + unit * 1.5, unit * 8 }, rgb);
        // A node behind the input has no straight line onto the bus: its
        // line runs to the bus's start, dimmer, as a thing to fix.
        c.sgl_begin_lines();
        for (bus.spurs) |spur| {
            color(rgb, if (spur.along_m < 0) 0.4 else 1);
            line(flat(spur.node, 2), flat(spur.foot, 2));
        }
        c.sgl_end();
        for (bus.spurs) |spur| box(.{ spur.node[0] - half * 0.45, -spur.node[1] - half * 0.45, 0 }, .{ spur.node[0] + half * 0.45, -spur.node[1] + half * 0.45, tall }, .{ 1, 1, 0.7 });
    }
    if (g.line) |l| drawLine(g, l, unit, half, tall);
    for (g.floor.outputs) |t| {
        const edge = g.port(out_side, t) orelse continue;
        box(.{ edge.at[0] - unit * 1.5, -edge.at[1] - unit * 1.5, 0 }, .{ edge.at[0] + unit * 1.5, -edge.at[1] + unit * 1.5, unit * 10 }, .{ 1, 0.6, 0.2 });
    }
}

/// fac's transport line: the line from the place to its farthest station,
/// a post at each station, and each node's spur to the station it joins,
/// in its resource's color.
fn drawLine(g: view.ghost.Ghost, l: view.ghost.Line, unit: f64, half: f64, tall: f64) void {
    const white = [3]f32{ 0.92, 0.92, 0.85 };
    ribbon(l.from, l.end(), 1.6 * unit, 1.8, white);
    // Where it would run on, past the last station, dim.
    c.sgl_begin_lines();
    color(white, 0.35);
    line(flat(l.end(), 1.8), flat(l.toward, 1.8));
    c.sgl_end();
    for (l.stations) |station| {
        box(.{ station.at[0] - unit * 2.5, -station.at[1] - unit * 2.5, 0 }, .{ station.at[0] + unit * 2.5, -station.at[1] + unit * 2.5, unit * 12 }, white);
        for (station.joins) |join| {
            const node = g.siteOf(join.id) orelse continue;
            const base = view.colorOf(join.resource.key);
            const rgb = [3]f32{ 0.45 + base[0] * 0.55, 0.45 + base[1] * 0.55, 0.45 + base[2] * 0.55 };
            c.sgl_begin_lines();
            color(rgb, 1);
            line(flat(node, 2), flat(station.at, 2));
            c.sgl_end();
            box(.{ node[0] - half * 0.45, -node[1] - half * 0.45, 0 }, .{ node[0] + half * 0.45, -node[1] + half * 0.45, tall }, .{ 1, 1, 0.7 });
        }
    }
}

fn drawFloor(v: *view.View, arena: std.mem.Allocator) void {
    const laid = v.laidFloor() orelse return;
    const cell: f64 = @floatFromInt(laid.cell_m);
    const fw = @as(f64, @floatFromInt(laid.width)) * cell;
    const fh = @as(f64, @floatFromInt(laid.height)) * cell;
    // The floor: y south in fac's floor, y north here.
    c.sgl_begin_quads();
    c.sgl_c3f(0.2, 0.22, 0.25);
    quad(.{ 0, 0, 0 }, .{ f(fw), 0, 0 }, .{ f(fw), f(-fh), 0 }, .{ 0, f(-fh), 0 });
    c.sgl_end();
    grid(.{ 0, -fh }, .{ fw, 0 }, 8, 0.02, .{ 0.32, 0.35, 0.39 });

    // Blocks: a low slab each, then its machines as fac placed them.
    for (laid.blocks) |b| {
        const x0 = @as(f64, @floatFromInt(b.at.x)) * cell;
        const y0 = @as(f64, @floatFromInt(b.at.y)) * cell;
        const x1 = x0 + @as(f64, @floatFromInt(b.at.width)) * cell;
        const y1 = y0 + @as(f64, @floatFromInt(b.at.height)) * cell;
        const rgb = view.colorOf(b.machine.key);
        box(.{ x0, -y1, 0 }, .{ x1, -y0, 0.15 }, .{ rgb[0] * 0.4, rgb[1] * 0.4, rgb[2] * 0.4 });
    }
    const machines = v.machineBoxes(arena) catch &.{};
    for (machines) |m| {
        const rgb = view.colorOf(laid.blocks[m.block].machine.key);
        const lo = m.box.min;
        const hi = m.box.max;
        box(.{ cm(lo.x), -cm(hi.y), 0.15 }, .{ cm(hi.x), -cm(lo.y), cm(hi.z) }, rgb);
    }

    // Belts: a flat ribbon a meter wide through the cells where each turns,
    // colored by item; loops ride higher so they read apart.
    for (laid.belts) |belt| {
        const rgb = view.colorOf(belt.item.key);
        const z: f64 = if (belt.loop) 1.2 else if (belt.byproduct) 0.8 else 0.5;
        const shade: f32 = if (belt.overflow) 0.55 else 1;
        c.sgl_begin_quads();
        color(rgb, shade);
        if (belt.path.len >= 2) for (belt.path[0 .. belt.path.len - 1], belt.path[1..]) |a, b| {
            const ax = (@as(f64, @floatFromInt(a.x)) + 0.5) * cell;
            const ay = -(@as(f64, @floatFromInt(a.y)) + 0.5) * cell;
            const bx = (@as(f64, @floatFromInt(b.x)) + 0.5) * cell;
            const by = -(@as(f64, @floatFromInt(b.y)) + 0.5) * cell;
            const lx = @min(ax, bx) - 0.5;
            const hx = @max(ax, bx) + 0.5;
            const ly = @min(ay, by) - 0.5;
            const hy = @max(ay, by) + 0.5;
            quad(.{ f(lx), f(ly), f(z) }, .{ f(hx), f(ly), f(z) }, .{ f(hx), f(hy), f(z) }, .{ f(lx), f(hy), f(z) });
        };
        c.sgl_end();
    }

    // Terminals: a post at each edge cell a belt starts or ends at.
    for ([_][]const view.floor_scene.Terminal{ laid.inputs, laid.outputs }, 0..) |list, side| {
        for (list) |t| {
            const at = t.at orelse continue;
            const x = (@as(f64, @floatFromInt(at.x)) + 0.5) * cell;
            const y = -(@as(f64, @floatFromInt(at.y)) + 0.5) * cell;
            const rgb = view.colorOf(t.item.key);
            const tall: f64 = if (side == 0) 3 else 5;
            box(.{ x - 0.8, y - 0.8, 0 }, .{ x + 0.8, y + 0.8, tall }, rgb);
        }
    }
}

fn cm(x: i64) f64 {
    return @as(f64, @floatFromInt(x)) / 100;
}

/// The HUD, top left, and labels beside what they name. sokol_debugtext
/// works in character cells of 8 pixels, scaled by its canvas.
fn drawText(v: *view.View, arena: std.mem.Allocator) void {
    const w: f32 = @floatFromInt(v.width);
    const h: f32 = @floatFromInt(v.height);
    const lines = app.s.hud(arena) catch &.{};

    // A dark panel behind the HUD.
    var longest: usize = 0;
    for (lines) |l| longest = @max(longest, l.len);
    c.sgl_defaults();
    c.sgl_load_pipeline(app.overlay_pipeline);
    c.sgl_matrix_mode_projection();
    c.sgl_ortho(0, w, h, 0, -1, 1);
    c.sgl_begin_quads();
    c.sgl_c4f(0, 0, 0, 0.6);
    const pw: f32 = @floatFromInt(longest * 8 + 16);
    const ph: f32 = @floatFromInt(lines.len * 12 + 12);
    quad(.{ 0, 0, 0 }, .{ pw, 0, 0 }, .{ pw, ph, 0 }, .{ 0, ph, 0 });
    c.sgl_end();
    c.sgl_draw();

    c.sdtx_canvas(w, h);
    c.sdtx_color3f(0.92, 0.94, 0.96);
    for (lines, 0..) |l, k| {
        c.sdtx_pos(1, 1 + @as(f32, @floatFromInt(k)) * 1.5);
        printText(arena, l);
    }

    const labels = v.labels(arena) catch &.{};
    c.sdtx_color3f(1, 0.9, 0.55);
    for (labels) |label| {
        const p = v.camera.project(label.at, w, h) orelse continue;
        if (p[0] < 0 or p[1] < 0 or p[0] > w or p[1] > h) continue;
        // Pulled back left when it would run off the right edge.
        const text_w: f64 = @floatFromInt(label.text.len * 8);
        const x = @max(0, @min(p[0], @as(f64, w) - text_w));
        c.sdtx_pos(@floatCast(x / 8), @floatCast(p[1] / 8));
        printText(arena, label.text);
    }
    c.sdtx_draw();
}

fn printText(arena: std.mem.Allocator, text: []const u8) void {
    const z = arena.dupeSentinel(u8, text, 0) catch return;
    c.sdtx_puts(z.ptr);
}

// Input: every event becomes a command, the same a script would give.

fn onEvent(event: [*c]const c.sapp_event) callconv(.c) void {
    handle(event.*) catch |err| {
        app.stderr.interface.print("fac-view: {t}\n", .{err}) catch {}; // stderr is the last resort
    };
}

fn handle(e: c.sapp_event) !void {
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
            if (was == c.SAPP_MOUSEBUTTON_LEFT and !app.moved) break :blk .{ .click = .{ .x = e.mouse_x, .y = e.mouse_y, .place = e.modifiers & c.SAPP_MODIFIER_SHIFT != 0 } };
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
            c.SAPP_KEYCODE_T => .camera_top,
            c.SAPP_KEYCODE_V => if (v.camera.goal.ortho) .camera_persp else .camera_iso,
            c.SAPP_KEYCODE_F12 => .{ .shot = try arena.print("fac-view-{d}.png", .{v.frames}) },
            c.SAPP_KEYCODE_ESCAPE => .quit,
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
    try effect(try app.s.apply(arena, cmd, &app.stdout.interface));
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
