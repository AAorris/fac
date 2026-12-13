//! fac-view's window: sokol draws what `fac.view.View` holds, and turns the
//! mouse and keyboard into the same commands a script gives. Everything the
//! view does lives in fac (`src/view/`); this file only wires a window to it.
//!
//!   fac-view [--state <path> | --new-state <path>] [--script <file>] [--record <file>]
//!
//! A script runs a command a frame as the window draws (`src/view/
//! command.zig` lists them); one that ends in `quit` closes the window, so
//! a machine with no screen can run it under a virtual display.

const std = @import("std");
const fac = @import("fac");
const dataset = @import("dataset").dataset;
const c = @import("c");
const view = fac.view;

const usage =
    \\usage: fac-view [--state <path> | --new-state <path>] [--script <file>] [--record <file>]
    \\  --state <path>      the state log, as for fac (default fac.state)
    \\  --new-state <path>  start this state log empty, replacing any log there,
    \\                      so a script that saves logs the same every run
    \\  --script <file>  run these commands, one a line (see docs/agents.md)
    \\  --record <file>  write each thing you do as a command line
    \\
;

const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    v: view.View,
    runner: ?view.Runner = null,
    record: ?std.Io.File = null,
    record_writer: ?std.Io.File.Writer = null,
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
    /// A shot asked for by key, taken after the next frame draws.
    pending_shot: ?[]const u8 = null,
    pending_shot_buffer: [256]u8 = undefined,
    /// `--record`: the view's frame count when the last command was
    /// written, so the record waits as many frames between commands.
    recorded_at: u64 = 0,
};

var app: App = undefined;
var stdout_buffer: [64 * 1024]u8 = undefined;
var stderr_buffer: [4 * 1024]u8 = undefined;
var record_buffer: [4 * 1024]u8 = undefined;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var state_path: ?[]const u8 = null;
    var script_path: ?[]const u8 = null;
    var record_path: ?[]const u8 = null;
    var stderr = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        const value = if (i + 1 < args.len) args[i + 1] else null;
        if (std.mem.eql(u8, arg, "--state") and value != null) {
            state_path = value;
        } else if (std.mem.eql(u8, arg, "--new-state") and value != null) {
            state_path = value;
            const empty = std.Io.Dir.cwd().createFile(init.io, value.?, .{ .truncate = true }) catch |err| {
                try stderr.interface.print("fac-view: cannot start {s}: {t}\n", .{ value.?, err });
                try stderr.interface.flush();
                return 2;
            };
            empty.close(init.io);
        } else if (std.mem.eql(u8, arg, "--script") and value != null) {
            script_path = value;
        } else if (std.mem.eql(u8, arg, "--record") and value != null) {
            record_path = value;
        } else {
            try stderr.interface.writeAll(usage);
            try stderr.interface.flush();
            return 2;
        }
        i += 1;
    }

    var lines: []const []const u8 = &.{};
    var size: [2]u32 = .{ 1280, 720 };
    if (script_path) |path| {
        const text = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(1 << 20)) catch |err| {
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
        .v = try view.View.init(init.gpa, init.io, &dataset, std.Io.Dir.cwd(), state_path),
        .runner = if (script_path != null) .{ .lines = lines } else null,
        .stdout = std.Io.File.stdout().writer(init.io, &stdout_buffer),
        .stderr = stderr,
        .frame_arena = .init(init.gpa),
    };
    defer app.v.deinit();
    defer app.frame_arena.deinit();
    app.v.width = size[0];
    app.v.height = size[1];
    if (record_path) |path| {
        app.record = try std.Io.Dir.cwd().createFile(init.io, path, .{});
        app.record_writer = app.record.?.writer(init.io, &record_buffer);
        // A replay opens the window at the size the person had.
        try view.command.format(.{ .size = .{ .width = size[0], .height = size[1] } }, &app.record_writer.?.interface);
        try app.record_writer.?.interface.writeByte('\n');
    }
    defer if (app.record) |file| {
        app.record_writer.?.interface.flush() catch {}; // the window is gone; nothing to tell
        file.close(init.io);
    };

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
    app.stdout.interface.flush() catch {}; // stdout closed: the dumps had nowhere to go
    app.stderr.interface.flush() catch {}; // the last resort
    return app.exit_code;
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
    const v = &app.v;
    v.width = @intCast(c.sapp_width());
    v.height = @intCast(c.sapp_height());
    // A script's frames are fixed steps, so it gives the same frames every
    // run; a person's follow the clock.
    const scripted = app.runner != null;
    v.stepFrame(if (scripted) view.frame_dt else std.math.clamp(c.sapp_frame_duration(), 0, 0.1));

    var step: view.Runner.Step = .draw;
    if (app.runner) |*runner| {
        step = runner.tick(v, arena, &app.stdout.interface) catch |err| {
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
    const w = app.v.width;
    const h = app.v.height;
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
    const v = &app.v;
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
    c.sgl_perspective(@floatCast(view.camera.radians(cam.fov_y)), w / h, @floatCast(depth[0]), @floatCast(depth[1]));
    c.sgl_matrix_mode_modelview();
    c.sgl_lookat(f(eye[0]), f(eye[1]), f(eye[2]), f(cam.now.target[0]), f(cam.now.target[1]), f(cam.now.target[2]), 0, 0, 1);

    switch (v.scene) {
        .map => drawMap(v),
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

fn drawMap(v: *view.View) void {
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
    const lines = v.hud(arena) catch &.{};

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
    const v = &app.v;
    // A person's input stops a script that is still running.
    if (app.runner != null and e.type != c.SAPP_EVENTTYPE_MOUSE_MOVE) {
        if (e.type == c.SAPP_EVENTTYPE_KEY_DOWN or e.type == c.SAPP_EVENTTYPE_MOUSE_DOWN) app.runner = null else return;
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
            if (was == c.SAPP_MOUSEBUTTON_LEFT and !app.moved) break :blk .{ .click = .{ .x = e.mouse_x, .y = e.mouse_y } };
            break :blk null;
        },
        c.SAPP_EVENTTYPE_MOUSE_SCROLL => .{ .scroll = e.scroll_y },
        c.SAPP_EVENTTYPE_KEY_DOWN => switch (e.key_code) {
            c.SAPP_KEYCODE_LEFT_BRACKET => .{ .radius = @max(100, v.radius_cm / 5 * 4 / 100 * 100) },
            c.SAPP_KEYCODE_RIGHT_BRACKET => .{ .radius = @min(fac.view.command.max_radius_m * 100, @max(100, (v.radius_cm / 4 * 5 + 99) / 100 * 100)) },
            c.SAPP_KEYCODE_S => .save,
            c.SAPP_KEYCODE_F => .camera_fit,
            c.SAPP_KEYCODE_T => .camera_top,
            c.SAPP_KEYCODE_F12 => .{ .shot = try arena.print("fac-view-{d}.png", .{v.frames}) },
            c.SAPP_KEYCODE_ESCAPE => .quit,
            else => null,
        },
        else => null,
    };
    const cmd = command orelse return;
    if (app.record_writer) |*writer| {
        // The frames that passed, so the camera eases as far on replay; a
        // click on a settled camera settles first, so it picks the same
        // point whatever the frame times were.
        const frames = v.frames - app.recorded_at;
        app.recorded_at = v.frames;
        if (frames > 0) {
            try view.command.format(.{ .wait = std.math.cast(u32, frames) orelse std.math.maxInt(u32) }, &writer.interface);
            try writer.interface.writeByte('\n');
        }
        if (cmd == .click and v.camera.settled()) try writer.interface.writeAll("settle\n");
        try view.command.format(cmd, &writer.interface);
        try writer.interface.writeByte('\n');
    }
    switch (try v.apply(cmd, &app.stdout.interface)) {
        .none, .wait, .settle => {},
        // A shot asked for by key: run it as a one-line script, so it is
        // taken after the frame draws.
        .shot => |path| {
            app.pending_shot = std.mem.print(&app.pending_shot_buffer, "{s}", .{path}) catch null;
        },
        .quit => c.sapp_request_quit(),
    }
}
