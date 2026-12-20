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
    /// Whether the mouse is over the window, so its hint shows by it.
    hovering: bool = false,
    /// Whether Shift is held, so the hint says what a shift-click does.
    shift: bool = false,
    /// A key that asked to be pressed again before it acts (C, Del, Esc):
    /// its command, its question, and how long it waits.
    armed: ?Armed = null,
    /// A shot asked for by key or stdin, taken after the next frame draws.
    pending_shot: ?[]const u8 = null,
    pending_shot_buffer: [256]u8 = undefined,
    /// The camera's goal as the session opened, framed before the HUD's
    /// panel was drawn: the first frame frames it again clear of the panel,
    /// unless something moved it first.
    opening_goal: ?view.camera.Pose = null,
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
    /// The command bar: lines typed in the window itself.
    bar: Bar = .{},
    /// The `?` list of every key, over the scene, until ? or Esc.
    keys_open: bool = false,
    /// The note, bottom left: the session's latest answer, bright for a
    /// few seconds when it is new, then dim. `note_seen` is the count of
    /// answers it last showed (`Session.said`).
    note_seen: u64 = 0,
    note_seconds: f64 = 0,
    /// What the next answer answers, shown before it: the key pressed, the
    /// click, or the bar's line; `note_label_at` the count it waits after.
    note_label: [Bar.max_len + 2]u8 = undefined,
    note_label_len: usize = 0,
    note_label_at: ?u64 = null,
};

/// How long a new answer shows bright before it dims.
const note_bright_seconds = 6.0;

/// The next answer the session gives answers `label`.
fn labelNext(label: []const u8) void {
    const n = @min(label.len, app.note_label.len);
    @memcpy(app.note_label[0..n], label[0..n]);
    app.note_label_len = n;
    app.note_label_at = app.s.said;
}

/// Answers in the window alone, as the note: a key with nothing to do, a
/// shot written. The terminal's answers are the session's commands'.
fn sayHere(label: []const u8, text: []const u8, ok: bool) void {
    const s = &app.s;
    s.view.message = s.view.keep(text) catch return; // a note short of memory is a note not shown
    labelNext(label);
    s.said += 1;
    s.said_ok = ok;
}

/// The command bar, along the bottom of the window: a line typed there
/// runs as a line typed in the terminal does, and is answered the same.
/// `/` opens it, and Enter when nothing else takes Enter; Enter runs the
/// line, Esc closes it, Up and Down go through the lines run before, and
/// Tab fills in the command the window's message names. While it is open,
/// the keys are the bar's, so typing `plan` presses no P or L.
const Bar = struct {
    open: bool = false,
    buffer: [max_len]u8 = undefined,
    len: usize = 0,
    cursor: usize = 0,
    /// Lines run from the bar this run, oldest first, owned.
    history: std.ArrayList([]u8) = .empty,
    /// The line of `history` shown, while Up and Down go through it.
    browsing: ?usize = null,
    /// What was typed before Up, given back by Down past the newest line.
    draft: [max_len]u8 = undefined,
    draft_len: usize = 0,

    const max_len = 240;
    const history_max = 100;

    fn text(bar: *const Bar) []const u8 {
        return bar.buffer[0..bar.len];
    }

    fn set(bar: *Bar, given: []const u8) void {
        const n = @min(given.len, max_len);
        @memcpy(bar.buffer[0..n], given[0..n]);
        bar.len = n;
        bar.cursor = n;
    }

    fn insert(bar: *Bar, byte: u8) void {
        if (bar.len >= max_len) return;
        std.mem.copyBackwards(u8, bar.buffer[bar.cursor + 1 .. bar.len + 1], bar.buffer[bar.cursor..bar.len]);
        bar.buffer[bar.cursor] = byte;
        bar.len += 1;
        bar.cursor += 1;
        bar.browsing = null;
    }

    /// Takes out the bytes from `from` up to `to`, and leaves the cursor
    /// where they were.
    fn erase(bar: *Bar, from: usize, to: usize) void {
        if (to <= from) return;
        std.mem.copyForwards(u8, bar.buffer[from .. bar.len - (to - from)], bar.buffer[to..bar.len]);
        bar.len -= to - from;
        bar.cursor = from;
        bar.browsing = null;
    }

    /// Where the word before the cursor starts.
    fn wordStart(bar: *const Bar) usize {
        var k = bar.cursor;
        while (k > 0 and bar.buffer[k - 1] == ' ') k -= 1;
        while (k > 0 and bar.buffer[k - 1] != ' ') k -= 1;
        return k;
    }

    /// Up (`back`) shows the line run before the one shown; Down the one
    /// after, and past the newest what was being typed.
    fn browse(bar: *Bar, back: bool) void {
        const lines = bar.history.items;
        if (lines.len == 0) return;
        if (back) {
            const k = if (bar.browsing) |k| k -| 1 else blk: {
                @memcpy(bar.draft[0..bar.len], bar.buffer[0..bar.len]);
                bar.draft_len = bar.len;
                break :blk lines.len - 1;
            };
            bar.set(lines[k]);
            bar.browsing = k;
            return;
        }
        const k = bar.browsing orelse return;
        if (k + 1 < lines.len) {
            bar.set(lines[k + 1]);
            bar.browsing = k + 1;
        } else {
            bar.set(bar.draft[0..bar.draft_len]);
            bar.browsing = null;
        }
    }

    fn close(bar: *Bar) void {
        bar.open = false;
        bar.len = 0;
        bar.cursor = 0;
        bar.browsing = null;
    }
};

/// The command the window's message names, for Tab: an example it gives
/// (`such as 'goal rip 5'`), else the command it says to type, else the
/// first it names with a blank to fill, up to the blank (`'plan <item>
/// <rate>'` gives `plan `), else `help`. A whole command the message only
/// mentions, like `'commit'` or `'drop'`, is never offered: Tab then
/// Enter would run it.
fn suggestion(message: []const u8) []const u8 {
    var typed: ?[]const u8 = null;
    var blank: ?[]const u8 = null;
    var before: []const u8 = "";
    var it = std.mem.splitScalar(u8, message, '\'');
    var k: usize = 0;
    while (it.next()) |part| : (k += 1) {
        // Even parts are between quotes; odd parts quoted, when a quote
        // closes them.
        if (k % 2 == 0) {
            before = part;
            continue;
        }
        if (it.peek() == null) break;
        if (part.len == 0 or part.len > Bar.max_len or std.mem.indexOfAny(u8, part, "\n\r") != null) continue;
        const filled = if (std.mem.indexOfScalar(u8, part, '<')) |angle| part[0..angle] else part;
        if (filled.len == 0) continue;
        if (std.mem.endsWith(u8, before, "such as ") and filled.len == part.len) return part;
        if (typed == null and std.mem.endsWith(u8, before, "type ")) typed = filled;
        if (blank == null and filled.len < part.len) blank = filled;
    }
    return typed orelse blank orelse "help";
}

/// How often a session looks at the state log and design file.
const poll_seconds = 0.5;

/// A key pressed once that acts only when pressed again: the question
/// shows over the scene until then, and any other key, a click, or the
/// time running out leaves everything as it was.
const Armed = struct {
    key: c.sapp_keycode,
    command: view.Command,
    /// Both texts in `gpa`, freed when the key is pressed again or not.
    prompt: []const u8,
    kept: []const u8,
    seconds_left: f64 = armed_seconds,

    fn deinit(a: Armed) void {
        app.gpa.free(a.prompt);
        app.gpa.free(a.kept);
    }
};

/// How long a key waits to be pressed again.
const armed_seconds = 6.0;

/// Lets an armed key go without acting: its `kept` line shows in the HUD.
fn disarm() void {
    const a = app.armed orelse return;
    app.armed = null;
    app.s.view.message = app.s.view.keep(a.kept) catch ""; // a line short of memory is a line not shown
    a.deinit();
}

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
        // The framebuffer at the screen's own pixels; `uiScale` grows the
        // overlay to match, so text reads at its size on any screen.
        .high_dpi = true,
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
    for (app.bar.history.items) |text| app.gpa.free(text);
    app.bar.history.deinit(app.gpa);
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
    c.sgl_setup(&.{ .max_vertices = 1 << 20, .max_commands = 1 << 14, .logger = .{ .func = c.slog_func } });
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
    app.opening_goal = app.s.view.camera.goal;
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
    if (app.armed) |*a| {
        a.seconds_left -= dt;
        if (a.seconds_left <= 0) disarm();
    }
    // A new answer shows bright for a few seconds, then dims.
    if (app.s.said != app.note_seen) {
        app.note_seen = app.s.said;
        app.note_seconds = note_bright_seconds;
    } else app.note_seconds = @max(0, app.note_seconds - dt);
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
    if (app.opening_goal) |goal| {
        app.opening_goal = null;
        if (std.meta.eql(goal, v.camera.goal)) {
            v.fit();
            v.camera.snap();
        }
    }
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
            // Where it went, in the window too: a person's shot, not a script's.
            if (app.runner == null) {
                const full = std.Io.Dir.cwd().realPathFileAlloc(app.io, path, arena) catch path;
                sayHere("Shot", std.fmt.allocPrint(arena, "saved the window: {s}", .{full}) catch path, true);
            }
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

/// fac-view's palette, from its mockup: a dark, flat ground, blocks in
/// greys lit from above (the top lightest, the south and east sides
/// darker), color kept for belts and resources, and one accent.
const palette = struct {
    const background = rgb(0x121519);
    const slab = rgb(0x15191E);
    const slab_edge = rgb(0x2A2F36);
    const grid = rgb(0x1F242B);
    const footprint = rgb(0x1A1E24);
    const footprint_edge = rgb(0x3A424D);
    const top = rgb(0x2A313A);
    const south = rgb(0x20262E);
    const east = rgb(0x181D23);
    const north = rgb(0x252B33);
    const west = rgb(0x1C2128);
    const top_edge = rgb(0x5A636F);
    const side_edge = rgb(0x4A525E);
    const accent = rgb(0xE5B567);
    const text = rgb(0xE5E8EC);
    const body = rgb(0xC9CED6);
    const detail = rgb(0x9AA1AB);
    const muted = rgb(0x8A919C);
    const chip_edge = rgb(0x2A2F36);
    const accent_edge = rgb(0x5A4A2A);
    const map_major = rgb(0x2A2F36);
    const map_minor = rgb(0x1E232A);
    const dimmed = rgb(0x353B44);
    /// What Tab would fill in the command bar.
    const ghost = rgb(0x5A636F);
    /// The note's edge: an answer that went through, one that did not.
    const ok = rgb(0x7FBF8E);
    const fail = rgb(0xE0786B);
    /// Why a key does nothing now, in the `?` list.
    const why = rgb(0xB89A66);
    /// A belt's running surface, and a lift's top edge.
    const belt_top = rgb(0x6E7580);
    const belt_edge = rgb(0xB4BAC3);

    fn rgb(hex: u24) [3]f32 {
        return view.rgbOf(hex);
    }
};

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

    switch (v.scene) {
        .map => drawMap(v, arena),
        .floor => drawFloor(v, arena),
    }
    // One sgl_draw a frame, in drawText: sokol_gl uploads its vertices at
    // the first draw of a frame, so a second would miss the overlay's.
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
    prism(lo, hi, .{
        .top = rgb,
        .south = scaled(rgb, 0.77),
        .north = scaled(rgb, 0.85),
        .east = scaled(rgb, 0.58),
        .west = scaled(rgb, 0.66),
    });
}

/// A belt's slab: 1.2 m wide in a 2 m cell, 0.4 m deep, its underside
/// a little off the floor.
const belt_half = 0.6;
const belt_depth = 0.4;
const belt_base = 0.1;

/// A run of belt from `lo` to `hi`: the top grey, as a belt's surface
/// reads in the game, and the sides the item's color, lit as a box is.
fn beltSlab(lo: view.Vec3, hi: view.Vec3, side: [3]f32) void {
    prism(lo, hi, .{
        .top = palette.belt_top,
        .south = scaled(side, 0.85),
        .north = scaled(side, 0.95),
        .east = scaled(side, 0.7),
        .west = scaled(side, 0.78),
    });
    // The item's color along the top's edges too, so a belt seen from
    // above still says what it carries.
    edges(lo, hi, side, scaled(side, 0.85));
}

/// A run of belt from `a` at height `za` to `b` at `zb`, along x or y:
/// flat, or a straight ramp. Its top grey and its sides the item's color,
/// a little past each end so runs meet at turns.
fn beam(a: [2]f64, za: f64, b: [2]f64, zb: f64, side: [3]f32) void {
    const len = @sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]));
    if (len == 0) return;
    const d: [2]f64 = .{ (b[0] - a[0]) / len * belt_half, (b[1] - a[1]) / len * belt_half };
    const n: [2]f64 = .{ -d[1], d[0] };
    const a0: [2]f64 = .{ a[0] - d[0], a[1] - d[1] };
    const b0: [2]f64 = .{ b[0] + d[0], b[1] + d[1] };
    const corner = struct {
        fn of(p: [2]f64, off: [2]f64, k: f64, z: f64) [3]f32 {
            return .{ f(p[0] + off[0] * k), f(p[1] + off[1] * k), f(z) };
        }
    }.of;
    const top_a = za + belt_depth;
    const top_b = zb + belt_depth;
    c.sgl_begin_quads();
    color(palette.belt_top, 1);
    quad(corner(a0, n, 1, top_a), corner(b0, n, 1, top_b), corner(b0, n, -1, top_b), corner(a0, n, -1, top_a));
    color(side, 0.95);
    quad(corner(a0, n, 1, za), corner(b0, n, 1, zb), corner(b0, n, 1, top_b), corner(a0, n, 1, top_a));
    color(side, 0.75);
    quad(corner(a0, n, -1, za), corner(b0, n, -1, zb), corner(b0, n, -1, top_b), corner(a0, n, -1, top_a));
    color(side, 0.85);
    quad(corner(a0, n, 1, za), corner(a0, n, -1, za), corner(a0, n, -1, top_a), corner(a0, n, 1, top_a));
    quad(corner(b0, n, 1, zb), corner(b0, n, -1, zb), corner(b0, n, -1, top_b), corner(b0, n, 1, top_b));
    c.sgl_end();
    // The item's color along the top's two long edges.
    c.sgl_begin_lines();
    color(side, 1);
    for ([_]f64{ 1, -1 }) |k| {
        const p = corner(a0, n, k * 1.02, top_a + 0.03);
        const q = corner(b0, n, k * 1.02, top_b + 0.03);
        c.sgl_v3f(p[0], p[1], p[2]);
        c.sgl_v3f(q[0], q[1], q[2]);
    }
    c.sgl_end();
}

/// A thin grey pole from the floor up to a belt a level up.
fn pole(at: [2]f64, z: f64) void {
    box(.{ at[0] - 0.15, at[1] - 0.15, 0 }, .{ at[0] + 0.15, at[1] + 0.15, z }, palette.belt_top);
}

/// A lift at `at`: a post from the floor belt's level up to the lifted
/// run's, a little wider than the belt, grey on top and the item's color
/// down its sides.
fn liftPost(at: [2]f64, z0: f64, z1: f64, side: [3]f32) void {
    const r = belt_half + 0.2;
    beltSlab(.{ at[0] - r, at[1] - r, z0 }, .{ at[0] + r, at[1] + r, z1 + 0.05 }, scaled(side, 0.8));
    edges(.{ at[0] - r, at[1] - r, z0 }, .{ at[0] + r, at[1] + r, z1 + 0.05 }, palette.belt_edge, scaled(side, 0.6));
}

fn scaled(rgb: [3]f32, k: f32) [3]f32 {
    return .{ rgb[0] * k, rgb[1] * k, rgb[2] * k };
}

const Faces = struct { top: [3]f32, south: [3]f32, north: [3]f32, east: [3]f32, west: [3]f32 };

/// A box from `lo` to `hi`, each face its own flat color.
fn prism(lo: view.Vec3, hi: view.Vec3, faces: Faces) void {
    const x0 = f(lo[0]);
    const y0 = f(lo[1]);
    const z0 = f(lo[2]);
    const x1 = f(hi[0]);
    const y1 = f(hi[1]);
    const z1 = f(hi[2]);
    c.sgl_begin_quads();
    color(faces.top, 1);
    quad(.{ x0, y0, z1 }, .{ x1, y0, z1 }, .{ x1, y1, z1 }, .{ x0, y1, z1 });
    color(faces.south, 1);
    quad(.{ x0, y0, z0 }, .{ x1, y0, z0 }, .{ x1, y0, z1 }, .{ x0, y0, z1 });
    color(faces.north, 1);
    quad(.{ x0, y1, z0 }, .{ x1, y1, z0 }, .{ x1, y1, z1 }, .{ x0, y1, z1 });
    color(faces.west, 1);
    quad(.{ x0, y0, z0 }, .{ x0, y1, z0 }, .{ x0, y1, z1 }, .{ x0, y0, z1 });
    color(faces.east, 1);
    quad(.{ x1, y0, z0 }, .{ x1, y1, z0 }, .{ x1, y1, z1 }, .{ x1, y0, z1 });
    c.sgl_end();
}

/// The edges of a box from `lo` to `hi`, a hair outside its faces so the
/// depth test keeps them: the top's in `top`, the rest in `sides`.
fn edges(lo: view.Vec3, hi: view.Vec3, top: [3]f32, sides: [3]f32) void {
    const e = 0.03;
    const x0 = lo[0] - e;
    const y0 = lo[1] - e;
    const z0 = lo[2];
    const x1 = hi[0] + e;
    const y1 = hi[1] + e;
    const z1 = hi[2] + e;
    c.sgl_begin_lines();
    color(sides, 1);
    for ([_][2]f64{ .{ x0, y0 }, .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 } }) |p| line(.{ p[0], p[1], z0 }, .{ p[0], p[1], z1 });
    rect(x0, y0, x1, y1, z0);
    color(top, 1);
    rect(x0, y0, x1, y1, z1);
    c.sgl_end();
}

/// A rectangle's outline at height `z`, inside a `sgl_begin_lines`.
fn rect(x0: f64, y0: f64, x1: f64, y1: f64, z: f64) void {
    line(.{ x0, y0, z }, .{ x1, y0, z });
    line(.{ x1, y0, z }, .{ x1, y1, z });
    line(.{ x1, y1, z }, .{ x0, y1, z });
    line(.{ x0, y1, z }, .{ x0, y0, z });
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
    color(palette.slab, 1);
    quad(.{ f(lo[0]), f(lo[1]), -0.5 }, .{ f(hi[0]), f(lo[1]), -0.5 }, .{ f(hi[0]), f(hi[1]), -0.5 }, .{ f(lo[0]), f(hi[1]), -0.5 });
    c.sgl_end();
    if (v.camera.now.distance < 2500) grid(lo, hi, 100, 0, palette.map_minor);
    grid(lo, hi, 1000, 0.1, palette.map_major);

    // Each node a column, its height by purity, its color by resource;
    // with an origin set, those out of reach grey.
    const any_origin = v.origin != null;
    const half: f64 = @max(6, v.camera.now.distance / 250);
    for (nodes, v.in_reach) |node, in| {
        const p = view.camera.toRender(node.position.x, node.position.y, 0);
        const tall = @as(f64, switch (node.purity) {
            .impure => 25,
            .normal => 50,
            .pure => 100,
        }) * @max(1, v.camera.now.distance / 2500);
        const rgb = if (!any_origin or in) view.colorOf(v.data.items[node.resource].key) else palette.dimmed;
        box(.{ p[0] - half, p[1] - half, 0 }, .{ p[0] + half, p[1] + half, tall }, rgb);
    }

    if (v.origin) |o| {
        const center = view.camera.toRender(o.x, o.y, 0);
        const r = @as(f64, @floatFromInt(v.radius_cm)) / 100;
        // The reach, dashed as the mockup draws it.
        c.sgl_begin_lines();
        color(palette.accent, 1);
        const dashes = 96;
        for (0..dashes) |k| {
            const a0 = @as(f64, @floatFromInt(k)) / dashes * std.math.tau;
            const a1 = (@as(f64, @floatFromInt(k)) + 0.55) / dashes * std.math.tau;
            line(.{ center[0] + @cos(a0) * r, center[1] + @sin(a0) * r, 1 }, .{ center[0] + @cos(a1) * r, center[1] + @sin(a1) * r, 1 });
        }
        c.sgl_end();
        const pin = @max(4, v.camera.now.distance / 400);
        box(.{ center[0] - pin, center[1] - pin, 0 }, .{ center[0] + pin, center[1] + pin, pin * 12 }, palette.accent);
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
    const gold = palette.accent;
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
    const unit = @max(1, v.camera.now.distance / 600);
    if (v.world) |w| for (w.factories) |wf| {
        const look: Look = switch (wf.status) {
            .built => .built,
            .part_built => .part_built,
            .committed => .committed,
        };
        const g = wf.ghost orelse {
            // No floor to draw: a post marks its place, so it is still seen.
            const p = wf.place orelse continue;
            const r = 3 * unit;
            box(.{ p[0] - r, -p[1] - r, 0 }, .{ p[0] + r, -p[1] + r, 40 * unit }, if (v.picked == wf.number) palette.accent else look.edge());
            continue;
        };
        drawFactory(v, g, arena, look);
        // The picked one: a ring in the accent just outside its box.
        if (v.picked == wf.number) {
            const corners = g.corners();
            const mid = g.center;
            var out: [4][2]f64 = undefined;
            for (corners, &out) |corner, *o| {
                const d = .{ corner[0] - mid[0], corner[1] - mid[1] };
                const len = @max(1e-6, std.math.hypot(d[0], d[1]));
                o.* = .{ corner[0] + d[0] / len * 4 * unit, corner[1] + d[1] / len * 4 * unit };
            }
            for (0..4) |k| ribbon(out[k], out[(k + 1) % 4], 1.4 * unit, 5, palette.accent);
        }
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

/// A floor cell's middle, in meters, in the drawing frame (y north).
fn cellMiddle(at: view.floor_scene.Cell, cell: f64) [2]f64 {
    return .{ (@as(f64, @floatFromInt(at.x)) + 0.5) * cell, -(@as(f64, @floatFromInt(at.y)) + 0.5) * cell };
}

fn drawFloor(v: *view.View, arena: std.mem.Allocator) void {
    const laid = v.laidFloor() orelse return;
    const cell: f64 = @floatFromInt(laid.cell_m);
    const fw = @as(f64, @floatFromInt(laid.width)) * cell;
    const fh = @as(f64, @floatFromInt(laid.height)) * cell;
    // The floor, its edge, and an 8 m grid: y south in fac's floor, y
    // north here.
    c.sgl_begin_quads();
    color(palette.slab, 1);
    quad(.{ 0, 0, 0 }, .{ f(fw), 0, 0 }, .{ f(fw), f(-fh), 0 }, .{ 0, f(-fh), 0 });
    c.sgl_end();
    grid(.{ 0, -fh }, .{ fw, 0 }, 8, 0.01, palette.grid);
    c.sgl_begin_lines();
    color(palette.slab_edge, 1);
    rect(0, -fh, fw, 0, 0.02);
    c.sgl_end();

    // Belts as solids, the way they stand in the game: a slab across the
    // cells where each turns, its top grey and its sides the item's color.
    // Loops and byproducts ride a little higher so they read apart. A belt
    // that crosses over another (`--pack spine`) climbs a ramp to a level
    // up, rides it on poles, and comes down on another ramp.
    const rise = laid.ramp_rise_m;
    for (laid.belts, 0..) |belt, index| {
        const shade: f32 = if (belt.overflow) 0.55 else 1;
        const side = scaled(view.colorOf(belt.item.key), shade);
        const base: f64 = if (belt.loop) belt_base + 0.2 else if (belt.byproduct) belt_base + 0.1 else belt_base;
        if (belt.path.len == 1) {
            const p = cellMiddle(belt.path[0], cell);
            beltSlab(.{ p[0] - belt_half, p[1] - belt_half, base }, .{ p[0] + belt_half, p[1] + belt_half, base + belt_depth }, side);
        }
        if (laid.routeOf(index)) |route| {
            if (route.len >= 2) for (route[0 .. route.len - 1], route[1..]) |a, b| {
                const pa = cellMiddle(.{ .x = a.x, .y = a.y }, cell);
                const pb = cellMiddle(.{ .x = b.x, .y = b.y }, cell);
                const za = base + @as(f64, @floatFromInt(a.level)) * rise;
                const zb = base + @as(f64, @floatFromInt(b.level)) * rise;
                if (a.x == b.x and a.y == b.y) {
                    liftPost(pa, base, @max(za, zb) + belt_depth, side);
                    continue;
                }
                beam(pa, za, pb, zb, side);
                // Poles under a run a level up, a cell or so apart.
                if (a.level == 1 and b.level == 1) {
                    const n: usize = @intFromFloat(@max(@abs(pb[0] - pa[0]), @abs(pb[1] - pa[1])) / (2 * cell));
                    for (0..n + 1) |k| {
                        const t = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(@max(n, 1)));
                        pole(.{ pa[0] + (pb[0] - pa[0]) * t, pa[1] + (pb[1] - pa[1]) * t }, za);
                    }
                }
            };
        } else if (belt.path.len >= 2) for (belt.path[0 .. belt.path.len - 1], belt.path[1..]) |a, b| {
            beam(cellMiddle(a, cell), base, cellMiddle(b, cell), base, side);
        };
    }
    for (crossings(arena, laid) catch &.{}) |at| ring(cellMiddle(at, cell), 2.4, 0.3, 1.5, palette.accent);

    // Each block: its footprint, a dark plate with a lit edge, then its
    // machines as one prism inset on it, the top lit and the south and
    // east sides darker, with a line on top between machines.
    for (laid.blocks) |b| {
        const x0 = @as(f64, @floatFromInt(b.at.x)) * cell;
        const y0 = @as(f64, @floatFromInt(b.at.y)) * cell;
        const x1 = x0 + @as(f64, @floatFromInt(b.at.width)) * cell;
        const y1 = y0 + @as(f64, @floatFromInt(b.at.height)) * cell;
        c.sgl_begin_quads();
        color(palette.footprint, 1);
        quad(.{ f(x0), f(-y1), 0.05 }, .{ f(x1), f(-y1), 0.05 }, .{ f(x1), f(-y0), 0.05 }, .{ f(x0), f(-y0), 0.05 });
        c.sgl_end();
        c.sgl_begin_lines();
        color(palette.footprint_edge, 1);
        rect(x0, -y1, x1, -y0, 0.06);
        c.sgl_end();
    }
    const machines = v.machineBoxes(arena) catch &.{};
    const flow: Frame = .of(laid.in);
    for (laid.blocks, 0..) |b, index| {
        const rows = blockRows(arena, machines, index, flow) catch continue;
        drawManifolds(laid, b, index, rows, flow, cell);
        // One prism a row, so a folded block's manifolds between its rows
        // stay in sight.
        for (rows) |row| {
            var lo: view.Vec3 = .{ std.math.inf(f64), std.math.inf(f64), 0.15 };
            var hi: view.Vec3 = .{ -std.math.inf(f64), -std.math.inf(f64), 0 };
            for (row.machines) |m| {
                lo = .{ @min(lo[0], cm(m.box.min.x)), @min(lo[1], -cm(m.box.max.y)), lo[2] };
                hi = .{ @max(hi[0], cm(m.box.max.x)), @max(hi[1], -cm(m.box.min.y)), @max(hi[2], cm(m.box.max.z)) };
            }
            if (hi[2] <= lo[2]) continue;
            prism(lo, hi, .{ .top = palette.top, .south = palette.south, .north = palette.north, .east = palette.east, .west = palette.west });
            edges(lo, hi, palette.top_edge, palette.side_edge);
            c.sgl_begin_lines();
            color(palette.top_edge, 1);
            for (row.machines) |m| {
                const x = [2]f64{ cm(m.box.min.x), cm(m.box.max.x) };
                const y = [2]f64{ -cm(m.box.max.y), -cm(m.box.min.y) };
                // Only the sides inside the prism: its own edges are drawn.
                const z = hi[2] + 0.03;
                for (x) |at| if (at > lo[0] + 0.05 and at < hi[0] - 0.05) line(.{ at, y[0], z }, .{ at, y[1], z });
                for (y) |at| if (at > lo[1] + 0.05 and at < hi[1] - 0.05) line(.{ x[0], at, z }, .{ x[1], at, z });
            }
            c.sgl_end();
        }
    }
}

/// The floor seen along its flow: `u` from the input side to the output
/// side, `v` along a block's row of machines. In the view's meters, y north.
const Frame = struct {
    /// Whether the flow runs along x (in west or east) or along y.
    along_x: bool,
    /// +1 when the flow runs toward +x or +y.
    sign: f64,

    fn of(in: []const u8) Frame {
        if (std.mem.eql(u8, in, "east")) return .{ .along_x = true, .sign = -1 };
        if (std.mem.eql(u8, in, "north")) return .{ .along_x = false, .sign = -1 };
        if (std.mem.eql(u8, in, "south")) return .{ .along_x = false, .sign = 1 };
        return .{ .along_x = true, .sign = 1 };
    }

    /// A view point as `u`, `v`.
    fn uv(fr: Frame, p: [2]f64) [2]f64 {
        return if (fr.along_x) .{ fr.sign * p[0], p[1] } else .{ fr.sign * p[1], p[0] };
    }

    /// `u`, `v` back as a view point.
    fn point(fr: Frame, u: f64, v: f64) [2]f64 {
        return if (fr.along_x) .{ fr.sign * u, v } else .{ v, fr.sign * u };
    }

    /// A box's reach along the flow and along the row.
    fn spans(fr: Frame, lo: [2]f64, hi: [2]f64) struct { u: [2]f64, v: [2]f64 } {
        const a = fr.uv(lo);
        const b = fr.uv(hi);
        return .{ .u = .{ @min(a[0], b[0]), @max(a[0], b[0]) }, .v = .{ @min(a[1], b[1]), @max(a[1], b[1]) } };
    }
};

/// One row of a block's machines, across the flow.
const Row = struct {
    machines: []const view.View.MachineBox,
    /// Where its machines start and end along the flow.
    u: [2]f64,
};

/// A block's machines by row, from the input side: machines that start
/// at the same place along the flow stand in one row.
fn blockRows(arena: std.mem.Allocator, machines: []const view.View.MachineBox, index: usize, flow: Frame) ![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    var members: std.ArrayList(std.ArrayList(view.View.MachineBox)) = .empty;
    for (machines) |m| {
        if (m.block != index) continue;
        const span = flow.spans(.{ cm(m.box.min.x), -cm(m.box.max.y) }, .{ cm(m.box.max.x), -cm(m.box.min.y) });
        const k = for (rows.items, 0..) |row, k| {
            if (@abs(row.u[0] - span.u[0]) < 0.5) break k;
        } else blk: {
            try rows.append(arena, .{ .machines = &.{}, .u = span.u });
            try members.append(arena, .empty);
            break :blk rows.items.len - 1;
        };
        rows.items[k].u = .{ @min(rows.items[k].u[0], span.u[0]), @max(rows.items[k].u[1], span.u[1]) };
        try members.items[k].append(arena, m);
    }
    for (rows.items, members.items) |*row, list| row.machines = list.items;
    std.mem.sort(Row, rows.items, {}, struct {
        fn less(_: void, a: Row, b: Row) bool {
            return a.u[0] < b.u[0];
        }
    }.less);
    return rows.items;
}

/// A block's manifolds, flat on its plate: in each row a line for each
/// item in, beside its machines on the input side, and a line for each
/// item out on the output side, with a tap to every machine. A belt from
/// outside joins its item's line at the block's side; a folded block's
/// rows share a lane across one end, where fac feeds and collects them.
fn drawManifolds(laid: view.floor_scene.Floor, b: view.floor_scene.Block, index: usize, rows: []const Row, flow: Frame, cell: f64) void {
    if (rows.len == 0) return;
    _ = index;
    const x0 = @as(f64, @floatFromInt(b.at.x)) * cell;
    const y0 = @as(f64, @floatFromInt(b.at.y)) * cell;
    const x1 = x0 + @as(f64, @floatFromInt(b.at.width)) * cell;
    const y1 = y0 + @as(f64, @floatFromInt(b.at.height)) * cell;
    const block = flow.spans(.{ x0, -y1 }, .{ x1, -y0 });
    const row_w = (block.u[1] - block.u[0]) / @as(f64, @floatFromInt(rows.len));
    // Along the row: where the machines stand, and the shared lane at the
    // end with more room, for a folded block.
    var mv: [2]f64 = .{ std.math.inf(f64), -std.math.inf(f64) };
    for (rows) |row| for (row.machines) |m| {
        const span = flow.spans(.{ cm(m.box.min.x), -cm(m.box.max.y) }, .{ cm(m.box.max.x), -cm(m.box.min.y) });
        mv = .{ @min(mv[0], span.v[0]), @max(mv[1], span.v[1]) };
    };
    const shared: ?f64 = if (rows.len < 2) null else if (mv[0] - block.v[0] >= block.v[1] - mv[1])
        (block.v[0] + mv[0]) / 2
    else
        (mv[1] + block.v[1]) / 2;
    const z = 0.2;
    const half = 0.3;
    for ([_][]const view.floor_scene.Port{ b.inputs, b.outputs }, 0..) |ports, side| {
        const into = side == 0;
        for (ports, 0..) |port, k| {
            const rgb = view.colorOf(port.item.key);
            const n: f64 = @floatFromInt(ports.len);
            const lane = struct {
                fn at(row: Row, r: usize, into_: bool, k_: usize, n_: f64, start: f64, w: f64) f64 {
                    const rs = start + @as(f64, @floatFromInt(r)) * w;
                    const lo = if (into_) rs else row.u[1];
                    const hi = if (into_) row.u[0] else rs + w;
                    return lo + (@as(f64, @floatFromInt(k_)) + 0.5) * (hi - lo) / n_;
                }
            }.at;
            // Where the belt meets this side, along the row: its end beside
            // the block, or the side's middle.
            const port_v = portV(laid, port.item.key, block, flow, cell, into) orelse (block.v[0] + block.v[1]) / 2;
            const port_row = if (into) 0 else rows.len - 1;
            for (rows, 0..) |row, r| {
                const lu = lane(row, r, into, k, n, block.u[0], row_w);
                var reach: [2]f64 = .{ std.math.inf(f64), -std.math.inf(f64) };
                for (row.machines) |m| {
                    const span = flow.spans(.{ cm(m.box.min.x), -cm(m.box.max.y) }, .{ cm(m.box.max.x), -cm(m.box.min.y) });
                    const mid = (span.v[0] + span.v[1]) / 2;
                    reach = .{ @min(reach[0], mid), @max(reach[1], mid) };
                    // The tap, from the line to the machine's face.
                    segment(flow.point(lu, mid), flow.point(if (into) row.u[0] else row.u[1], mid), half, z, rgb);
                }
                if (r == port_row) reach = .{ @min(reach[0], port_v), @max(reach[1], port_v) };
                if (shared) |sv| reach = .{ @min(reach[0], sv), @max(reach[1], sv) };
                segment(flow.point(lu, reach[0]), flow.point(lu, reach[1]), half, z, rgb);
                if (r == port_row) {
                    // From the block's side, where the belt ends, to the line.
                    const edge = if (into) block.u[0] - cell / 2 else block.u[1] + cell / 2;
                    segment(flow.point(edge, port_v), flow.point(lu, port_v), half, z, rgb);
                }
            }
            if (shared) |sv| {
                const first = lane(rows[0], 0, into, k, n, block.u[0], row_w);
                const last = lane(rows[rows.len - 1], rows.len - 1, into, k, n, block.u[0], row_w);
                segment(flow.point(first, sv), flow.point(last, sv), half, z, rgb);
            }
        }
    }
}

/// Along the row, where a belt carrying `key` ends beside the block's
/// input side (`into`) or starts beside its output side, if one does.
fn portV(laid: view.floor_scene.Floor, key: []const u8, block: anytype, flow: Frame, cell: f64, into: bool) ?f64 {
    for (laid.belts) |belt| {
        if (belt.path.len == 0 or !std.mem.eql(u8, belt.item.key, key)) continue;
        const end = flow.uv(cellMiddle(if (into) belt.path[belt.path.len - 1] else belt.path[0], cell));
        const beside = if (into) block.u[0] - cell else block.u[1] + cell;
        if (@abs(end[0] - beside) < 0.5 * cell + 0.01 and end[1] > block.v[0] and end[1] < block.v[1]) return end[1];
    }
    return null;
}

/// A flat belt from `a` to `b`, along x or y, `half` meters to each side.
fn segment(a: [2]f64, b: [2]f64, half: f64, z: f64, rgb: [3]f32) void {
    c.sgl_begin_quads();
    color(rgb, 1);
    const lx = @min(a[0], b[0]) - half;
    const hx = @max(a[0], b[0]) + half;
    const ly = @min(a[1], b[1]) - half;
    const hy = @max(a[1], b[1]) + half;
    quad(.{ f(lx), f(ly), f(z) }, .{ f(hx), f(ly), f(z) }, .{ f(hx), f(hy), f(z) }, .{ f(lx), f(hy), f(z) });
    c.sgl_end();
}

/// Where two belts cross at right angles, away from either one's ends:
/// the cells the floor's crossings are in, to mark.
/// Where belts cross on one level: a belt a level over another is no
/// crossing.
fn crossings(arena: std.mem.Allocator, laid: view.floor_scene.Floor) ![]const view.floor_scene.Cell {
    const belts = laid.belts;
    var out: std.ArrayList(view.floor_scene.Cell) = .empty;
    for (belts, 0..) |a, i| {
        for (belts[i + 1 ..], i + 1..) |b, j| {
            if (a.path.len < 2 or b.path.len < 2) continue;
            for (a.path[0 .. a.path.len - 1], a.path[1..]) |a0, a1| {
                for (b.path[0 .. b.path.len - 1], b.path[1..]) |b0, b1| {
                    const at = (crossing(a0, a1, b0, b1) orelse crossing(b0, b1, a0, a1)) orelse continue;
                    if (@abs(laid.levelAt(i, at) - laid.levelAt(j, at)) >= 0.5) continue;
                    for (out.items) |seen| {
                        if (seen.x == at.x and seen.y == at.y) break;
                    } else try out.append(arena, at);
                }
            }
        }
    }
    return out.items;
}

/// Where a run along x from `h0` to `h1` crosses a run along y from `v0`
/// to `v1`, inside both and not at either's end.
fn crossing(h0: view.floor_scene.Cell, h1: view.floor_scene.Cell, v0: view.floor_scene.Cell, v1: view.floor_scene.Cell) ?view.floor_scene.Cell {
    if (h0.y != h1.y or v0.x != v1.x or h0.x == h1.x or v0.y == v1.y) return null;
    const x = v0.x;
    const y = h0.y;
    if (x <= @min(h0.x, h1.x) or x >= @max(h0.x, h1.x)) return null;
    if (y <= @min(v0.y, v1.y) or y >= @max(v0.y, v1.y)) return null;
    return .{ .x = x, .y = y };
}

/// A flat ring around `at`, `r` meters out and `width` wide, at height `z`.
fn ring(at: [2]f64, r: f64, width: f64, z: f64, rgb: [3]f32) void {
    c.sgl_begin_quads();
    color(rgb, 1);
    const n = 32;
    for (0..n) |k| {
        const a0 = @as(f64, @floatFromInt(k)) / n * std.math.tau;
        const a1 = @as(f64, @floatFromInt(k + 1)) / n * std.math.tau;
        const r0 = r - width / 2;
        const r1 = r + width / 2;
        quad(
            .{ f(at[0] + @cos(a0) * r0), f(at[1] + @sin(a0) * r0), f(z) },
            .{ f(at[0] + @cos(a0) * r1), f(at[1] + @sin(a0) * r1), f(z) },
            .{ f(at[0] + @cos(a1) * r1), f(at[1] + @sin(a1) * r1), f(z) },
            .{ f(at[0] + @cos(a1) * r0), f(at[1] + @sin(a1) * r0), f(z) },
        );
    }
    c.sgl_end();
}

fn cm(x: i64) f64 {
    return @as(f64, @floatFromInt(x)) / 100;
}

// Text. sokol_debugtext works in character cells of 8 pixels, scaled by
// its canvas: the default context draws at 8 pixels, `app.big_text` at
// `title_scale` times that, for names. Both, and everything else on the
// overlay, are laid out in points: `uiScale` pixels each.
const title_scale = 1.5;

/// Pixels to a point of the overlay: the screen's scale (2 on a Retina or
/// 200% display), times a half step more for each half again a 1280 x 720
/// window is in both ways, so the 8-point font grows with the window: 1
/// at 1280 x 720, 1.5 at 1920 x 1080, 2 at 2560 x 1440.
fn uiScale(width: f32, height: f32) f32 {
    const dpi = @max(1, c.sapp_dpi_scale());
    const fit = @min(width / dpi / 1280, height / dpi / 720);
    return dpi * @max(1, @floor(fit * 2) / 2);
}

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
        quad(.{ f(x), f(y), 0 }, .{ f(x + w), f(y), 0 }, .{ f(x + w), f(y + h), 0 }, .{ f(x), f(y + h), 0 });
    } else {
        c.sgl_begin_lines();
        c.sgl_c4f(rgb[0], rgb[1], rgb[2], alpha);
        const x0 = x + 0.5;
        const y0 = y + 0.5;
        rect(x0, y0, x0 + w - 1, y0 + h - 1, 0);
    }
    c.sgl_end();
}

/// The HUD, top left: its first line the title, in the accent; then the
/// rest, the keys dimmer. On a floor, what it holds as
/// chips along the bottom and the camera under them, as the mockup has.
/// Labels sit beside what they name.
fn drawText(v: *view.View, arena: std.mem.Allocator) void {
    // The window in points; labels project in pixels, then scale down.
    const pixels_w: f32 = @floatFromInt(v.width);
    const pixels_h: f32 = @floatFromInt(v.height);
    const ui = uiScale(pixels_w, pixels_h);
    const w = pixels_w / ui;
    const h = pixels_h / ui;
    var lines = app.s.hud(arena) catch &.{};
    // The latest answer is the note's, at the bottom, not the HUD's last line.
    if (lines.len > 0 and lines[lines.len - 1].ptr == v.message.ptr) lines = lines[0 .. lines.len - 1];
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
    // The panel stays narrow, so the scene shows beside it: a long line
    // wraps at a space, its rest indented.
    const pad = 12.0;
    const wrap_w = @max(480, @min(@as(f64, w) * 0.5, @as(f64, w) - pad * 2));
    const HudLine = struct { text: []const u8, keys: bool };
    var hud_lines: std.ArrayList(HudLine) = .empty;
    for (lines) |l| {
        if (stats.len > 0 and std.mem.startsWith(u8, l, stats)) continue;
        const keys = std.mem.indexOf(u8, l, "drag ") != null or std.mem.startsWith(u8, l, "Keys:") or std.mem.startsWith(u8, l, "Click a ");
        // What to type is typed in the window's bar; an answer of many
        // lines, like help's, is as many lines.
        // A line wider than the panel goes on under itself, indented.
        const room: usize = @intFromFloat(@max(24, wrap_w / 8));
        const indent = std.mem.indexOfNone(u8, l, " ") orelse 0;
        for (wrap(arena, barWords(arena, l), room -| (indent + 2)), 0..) |part, i| {
            const shown = if (i == 0) part else std.fmt.allocPrint(arena, "{s}  {s}", .{ l[0..indent], part }) catch part;
            hud_lines.append(arena, .{ .text = shown, .keys = keys }) catch {}; // a line short of memory is a line not shown
        }
    }

    // A faint panel behind the HUD, so it reads over the map.
    var widest: f64 = 0;
    for (hud_lines.items) |l| widest = @max(widest, textWidth(l.text, 1));
    const title_h = 15.0;
    const line_h = 13.0;
    const panel_w = widest + pad * 2;
    const panel_h = pad * 2 + title_h + @as(f64, @floatFromInt(hud_lines.items.len -| 1)) * line_h;
    if (hud_lines.items.len > 0) pixelRect(0, 0, panel_w, panel_h, palette.background, 0.82, true);
    // Framing keeps what it frames clear of the panel, in the window's pixels.
    v.covered = if (hud_lines.items.len > 0) .{ panel_w * ui, panel_h * ui } else .{ 0, 0 };

    for (hud_lines.items, 0..) |l, k| {
        if (k == 0) {
            textAt(arena, l.text, pad, pad, 1, palette.accent);
            continue;
        }
        textAt(arena, l.text, pad, pad + title_h + @as(f64, @floatFromInt(k - 1)) * line_h, 1, if (l.keys) palette.muted else palette.body);
    }

    if (laid) |l| drawChips(v, arena, l, w, h);

    // Labels: a block's on its top, a port's beside it. Each keeps clear of
    // the panel and of those drawn before it, moved down or up a line or
    // two; one with no room is left off on the map, where the HUD lists
    // it. The picked factory's goes first.
    const labels = v.labels(arena) catch &.{};
    var taken: std.ArrayList([4]f64) = .empty;
    if (hud_lines.items.len > 0) taken.append(arena, .{ 0, 0, panel_w, panel_h }) catch {}; // no room to note it: labels may cross the panel
    for ([_]bool{ true, false }) |leads| for (labels) |label| {
        if ((v.scene == .map and label.lead.len > 0) != leads) continue;
        const at = v.camera.project(label.at, pixels_w, pixels_h) orelse continue;
        const p: [2]f64 = .{ at[0] / ui, at[1] / ui };
        if (p[0] < 0 or p[1] < 0 or p[0] > w or p[1] > h) continue;
        const r = labelRect(v.scene, label, p, w);
        // A port's swatch stays on its port: its label is not moved.
        if (v.scene == .floor and label.lead.len == 0) {
            taken.append(arena, r) catch {}; // no room to note it: a later label may cross it
            drawLabel(arena, v.scene, label, p, w);
            continue;
        }
        const step = r[3] + 3;
        const moved = for ([_]f64{ 0, step, -step, 2 * step, -2 * step }) |dy| {
            const tried: [4]f64 = .{ r[0], r[1] + dy, r[2], r[3] };
            const clear = for (taken.items) |t| {
                if (overlaps(t, tried)) break false;
            } else true;
            if (clear) break dy;
        } else null;
        const dy = moved orelse if (v.scene == .map) continue else 0;
        taken.append(arena, .{ r[0], r[1] + dy, r[2], r[3] }) catch {}; // no room to note it: a later label may cross it
        drawLabel(arena, v.scene, label, .{ p[0], p[1] + dy }, w);
    };

    if (app.armed) |a| {
        drawAsk(arena, a, w, h);
    } else if (app.hovering and app.button == null and !app.bar.open) {
        // The hint picks at the mouse's pixels, and draws in points.
        if (app.s.clickHint(arena, app.mouse[0], app.mouse[1], app.shift) catch null) |hint| drawHint(arena, hint, .{ app.mouse[0] / ui, app.mouse[1] / ui }, w, h);
    }

    drawBar(arena, w, h);
    drawNote(arena, v, w, h);
    if (app.keys_open) drawKeys(arena, w, h);

    // Layer 1, the bar, the note, and the keys, over everything else.
    c.sgl_draw_layer(0);
    c.sdtx_context_draw_layer(c.sdtx_default_context(), 0);
    c.sdtx_context_draw_layer(app.big_text, 0);
    c.sgl_draw_layer(1);
    c.sdtx_context_draw_layer(c.sdtx_default_context(), 1);
    c.sdtx_context_draw_layer(app.big_text, 1);
}

/// `text` as the window says it: what a message says to type is typed in
/// the bar, which `/` opens.
fn barWords(arena: std.mem.Allocator, text: []const u8) []const u8 {
    return std.mem.replaceOwned(u8, arena, text, "type '", "press / and type '") catch text;
}

/// Along the bottom: the bar while it is open, else a quiet note that `?`
/// lists the keys and `/` opens the bar. Drawn in layer 1, over the labels
/// and the HUD.
fn drawBar(arena: std.mem.Allocator, w: f32, h: f32) void {
    const bar = &app.bar;
    onLayer(1);
    defer onLayer(0);
    const margin = 12.0;
    const bar_h = 32.0;
    const x0 = margin;
    const y0 = @as(f64, h) - margin - bar_h;
    const width = @as(f64, w) - margin * 2;
    const big = title_scale * 8;
    const text_y = y0 + (bar_h - big) / 2;

    if (!bar.open) {
        // A quiet reminder of the two keys that open the rest.
        const note = "? every key   / a command";
        const x = @as(f64, w) - margin - textWidth(note, 1);
        textAt(arena, note, x, @as(f64, h) - 22, 1, palette.muted);
        textAt(arena, "?", x, @as(f64, h) - 22, 1, palette.accent);
        textAt(arena, "/", x + textWidth("? every key   ", 1), @as(f64, h) - 22, 1, palette.accent);
        return;
    }

    pixelRect(x0, y0, width, bar_h, palette.background, 0.96, true);
    pixelRect(x0, y0, width, bar_h, palette.accent_edge, 1, false);

    const keys = "Enter runs  Esc closes  Up/Down earlier  Tab fills";
    const keys_w = textWidth(keys, 1);
    const show_keys = width > keys_w + 320;
    if (show_keys) textAt(arena, keys, x0 + width - keys_w - 12, y0 + (bar_h - 8) / 2, 1, palette.muted);

    c.sdtx_set_context(app.big_text);
    defer c.sdtx_set_context(c.sdtx_default_context());
    textAt(arena, "/", x0 + 10, text_y, title_scale, palette.accent);
    const start_x = x0 + 10 + big * 2;
    const room_px = width - (start_x - x0) - 12 - (if (show_keys) keys_w + 24 else 0);
    const room: usize = @intFromFloat(@max(4, room_px / big));
    // The part around the cursor, when the line is longer than the bar.
    const first = if (bar.cursor >= room) bar.cursor + 1 - room else 0;
    const shown = bar.text()[first..@min(bar.len, first + room)];
    textAt(arena, shown, start_x, text_y, title_scale, palette.text);
    // What Tab fills, after what is typed, dim.
    const fill = suggestion(app.s.view.message);
    if (bar.len < fill.len and std.mem.startsWith(u8, fill, bar.text()) and first == 0) {
        const rest = fill[bar.len..@max(bar.len, @min(fill.len, room))];
        textAt(arena, rest, start_x + big * @as(f64, @floatFromInt(shown.len)), text_y, title_scale, palette.ghost);
        if (bar.len == 0 and fill.len + 6 < room) textAt(arena, "  Tab", start_x + big * @as(f64, @floatFromInt(fill.len)), text_y, title_scale, palette.muted);
    }
    // The cursor, a bar that blinks.
    if (c.sapp_frame_count() / 30 % 2 == 0 or app.runner != null) {
        const cx = start_x + big * @as(f64, @floatFromInt(bar.cursor - first));
        pixelRect(cx, text_y - 2, 2, big + 4, palette.accent, 1, true);
    }
}

/// Draws what comes after in layer `n`: 1 is over the labels and the HUD.
fn onLayer(n: i32) void {
    c.sgl_layer(n);
    c.sdtx_set_context(app.big_text);
    c.sdtx_layer(n);
    c.sdtx_set_context(c.sdtx_default_context());
    c.sdtx_layer(n);
}

/// `text`'s lines, each cut at spaces to at most `room` letters; a word
/// longer than that is cut where it must be.
fn wrap(arena: std.mem.Allocator, text: []const u8, room: usize) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const width = @max(room, 8);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |whole| {
        var rest = std.mem.trimEnd(u8, whole, " ");
        if (rest.len == 0) out.append(arena, "") catch return out.items;
        while (rest.len > 0) {
            if (rest.len <= width) {
                out.append(arena, rest) catch return out.items;
                break;
            }
            const cut = if (std.mem.lastIndexOfScalar(u8, rest[0 .. width + 1], ' ')) |at| (if (at > width / 3) at else width) else width;
            out.append(arena, std.mem.trimEnd(u8, rest[0..cut], " ")) catch return out.items;
            rest = std.mem.trimStart(u8, rest[cut..], " ");
        }
    }
    return out.items;
}

/// The note, bottom left, over the floor's chips and the bar: the
/// session's latest answer, after what it answers (a key, a click, the
/// bar's line). New, it shows whole and bright for a few seconds, edged
/// green when it went through, red when it did not, and in the accent
/// when the plan does not fit; then it dims to its first line.
fn drawNote(arena: std.mem.Allocator, v: *view.View, w: f32, h: f32) void {
    const message = v.message;
    if (message.len == 0) return;
    onLayer(1);
    defer onLayer(0);
    const bright = app.note_seconds > 0;
    const tone = if (!app.s.said_ok) palette.fail else if (std.mem.indexOf(u8, message, "does not fit") != null) palette.accent else palette.ok;
    const label = if (app.note_label_at) |at| (if (app.s.said == at + 1) app.note_label[0..app.note_label_len] else "") else "";

    const margin: f64 = 12.0;
    const pad: f64 = 8.0;
    const line_h: f64 = 12.0;
    var bottom: f64 = @as(f64, h) - margin - 20;
    // Over the floor's chips, and over the bar while it is open.
    if (v.scene == .floor and v.laidFloor() != null) bottom = @as(f64, h) - 22 - 30 - 8;
    if (app.bar.open) bottom = @min(bottom, @as(f64, h) - margin - 32 - 8);
    const max_w = @min(@as(f64, w) - margin * 2, 760);
    const label_w = if (label.len > 0) @min(textWidth(label, 1), 200) + 12 else 0;
    const room: usize = @intFromFloat(@max(16, (max_w - pad * 2 - 4 - label_w) / 8));
    var lines = wrap(arena, barWords(arena, message), room);
    // Bright, as many lines as there is room for; dim, or under the
    // keys' list, the first.
    const fit: usize = @intFromFloat(@max(1, @min(14, (bottom - @as(f64, h) * 0.3) / line_h)));
    const most: usize = if (bright and !app.keys_open) fit else 1;
    var more: []const u8 = "";
    if (lines.len > most) {
        if (most > 1) {
            more = std.fmt.allocPrint(arena, "... {d} more lines in the terminal", .{lines.len - most + 1}) catch "";
            lines = lines[0 .. most - 1];
        } else lines = lines[0..1];
    }
    var widest: f64 = textWidth(more, 1);
    for (lines) |l| widest = @max(widest, textWidth(l, 1));
    const n_lines = lines.len + @intFromBool(more.len > 0);
    const box_w = 4 + pad * 2 + label_w + widest;
    const box_h = pad * 2 + 8 + @as(f64, @floatFromInt(n_lines - 1)) * line_h;
    const x0 = margin;
    const y0 = bottom - box_h;
    pixelRect(x0, y0, box_w, box_h, palette.background, if (bright) 0.95 else 0.7, true);
    pixelRect(x0, y0, 3, box_h, tone, if (bright) 1 else 0.5, true);
    if (bright) pixelRect(x0, y0, box_w, box_h, palette.chip_edge, 1, false);
    const tx = x0 + 4 + pad;
    if (label.len > 0) {
        const shown = label[0..@min(label.len, 25)];
        textAt(arena, shown, tx, y0 + pad, 1, if (bright) palette.accent else palette.muted);
    }
    for (lines, 0..) |l, k| textAt(arena, l, tx + label_w, y0 + pad + @as(f64, @floatFromInt(k)) * line_h, 1, if (bright) palette.text else palette.muted);
    if (more.len > 0) textAt(arena, more, tx + label_w, y0 + pad + @as(f64, @floatFromInt(lines.len)) * line_h, 1, palette.muted);
}

/// The `?` list: every key of the window, grouped, over the scene. A key
/// that acts now is in the accent with what it does; one that does
/// nothing now is dim, with why under it (or under its group's title).
fn drawKeys(arena: std.mem.Allocator, w: f32, h: f32) void {
    const groups = app.s.keyGroups(arena) catch return;
    onLayer(1);
    defer onLayer(0);
    const pad: f64 = 16.0;
    const line_h: f64 = 12.0;
    const title_gap: f64 = 18.0;
    const group_gap: f64 = 12.0;
    const key_w: f64 = 13 * 8.0;
    const panel_w = @min(@as(f64, w) - 48, 1040);
    const columns: usize = if (panel_w >= 760) 2 else 1;
    const col_w = (panel_w - pad * @as(f64, @floatFromInt(columns + 1))) / @as(f64, @floatFromInt(columns));
    const room: usize = @intFromFloat(@max(16, (col_w - key_w) / 8));
    const why_room: usize = @intFromFloat(@max(16, col_w / 8 - 2));

    // Each group's lines, to lay the groups out in columns by height.
    const Line = struct { key: []const u8 = "", text: []const u8, rgb: [3]f32, key_rgb: [3]f32 = palette.accent, title: bool = false, under_key: bool = true };
    var laid: std.ArrayList([]const Line) = .empty;
    var heights: std.ArrayList(f64) = .empty;
    var total: f64 = 0;
    for (groups) |g| {
        var rows: std.ArrayList(Line) = .empty;
        rows.append(arena, .{ .text = g.title, .rgb = if (g.why == null) palette.text else palette.muted, .title = true }) catch return;
        if (g.why) |why| for (wrap(arena, barWords(arena, why), why_room)) |l| rows.append(arena, .{ .text = l, .rgb = palette.why, .under_key = false }) catch return;
        for (g.keys) |k| {
            const acts = g.why == null and k.why == null;
            for (wrap(arena, k.does, room), 0..) |l, i| rows.append(arena, .{
                .key = if (i == 0) k.key else "",
                .text = l,
                .rgb = if (acts) palette.body else palette.muted,
                .key_rgb = if (acts) palette.accent else palette.muted,
            }) catch return;
            if (g.why == null) if (k.why) |why| for (wrap(arena, barWords(arena, why), room)) |l| rows.append(arena, .{ .text = l, .rgb = palette.why }) catch return;
        }
        var height: f64 = title_gap + group_gap;
        height += @as(f64, @floatFromInt(rows.items.len - 1)) * line_h;
        laid.append(arena, rows.items) catch return;
        heights.append(arena, height) catch return;
        total += height;
    }
    // Groups fill the first column to about half, then the next.
    var split: usize = groups.len;
    var col_h: [2]f64 = .{ 0, 0 };
    if (columns == 2) {
        var sum: f64 = 0;
        for (heights.items, 0..) |hh, i| {
            if (sum > 0 and sum + hh / 2 > total / 2) {
                split = i;
                break;
            }
            sum += hh;
        }
        col_h = .{ sum, total - sum };
    } else col_h = .{ total, 0 };

    const header_h: f64 = 36.0;
    const panel_h = @min(@as(f64, h) - 72, header_h + @max(col_h[0], col_h[1]) + pad);
    const x0 = (@as(f64, w) - panel_w) / 2;
    const y0 = @max(24, (@as(f64, h) - 60 - panel_h) / 2);
    pixelRect(x0, y0, panel_w, panel_h, palette.background, 0.96, true);
    pixelRect(x0, y0, panel_w, panel_h, palette.accent_edge, 1, false);
    const scene = if (app.s.view.scene == .map) "Every key, on the map" else "Every key, on the floor";
    textAt(arena, scene, x0 + pad, y0 + pad, 1, palette.accent);
    const closes = "? or Esc closes; keys still work while it shows";
    textAt(arena, closes, x0 + panel_w - pad - textWidth(closes, 1), y0 + pad, 1, palette.muted);

    for (laid.items, 0..) |rows, gi| {
        const col: usize = if (gi < split) 0 else 1;
        var y = y0 + header_h;
        for (laid.items[if (col == 0) 0 else split..gi], 0..) |_, j| y += heights.items[(if (col == 0) 0 else split) + j];
        const x = x0 + pad + @as(f64, @floatFromInt(col)) * (col_w + pad);
        for (rows, 0..) |r, k| {
            const ry = if (k == 0) y else y + title_gap + @as(f64, @floatFromInt(k - 1)) * line_h;
            if (ry + 8 > y0 + panel_h - 4) break;
            if (r.title) {
                textAt(arena, r.text, x, ry, 1, r.rgb);
                pixelRect(x, ry + 11, @min(col_w, textWidth(r.text, 1)), 1, palette.chip_edge, 1, true);
                continue;
            }
            if (r.key.len > 0) textAt(arena, r.key, x, ry, 1, r.key_rgb);
            textAt(arena, r.text, x + (if (r.under_key) key_w else 0), ry, 1, r.rgb);
        }
    }
}

/// What a left click will do, on a small panel below and right of the
/// mouse (`mouse`, in points), kept on the screen.
fn drawHint(arena: std.mem.Allocator, hint: []const u8, mouse: [2]f32, w: f32, h: f32) void {
    const pad = 6.0;
    const tw = textWidth(hint, 1) + pad * 2;
    const th = 8 + pad * 2;
    var x: f64 = mouse[0] + 16;
    var y: f64 = mouse[1] + 20;
    if (x + tw > w - 4) x = @max(4, mouse[0] - 8 - tw);
    if (y + th > h - 4) y = @max(4, mouse[1] - 12 - th);
    pixelRect(x, y, tw, th, palette.background, 0.9, true);
    pixelRect(x, y, tw, th, palette.chip_edge, 1, false);
    textAt(arena, hint, x + pad, y + pad, 1, palette.text);
}

/// An armed key's question, across the middle of the window in the
/// accent, with the seconds it still waits, until the key is pressed
/// again or not.
fn drawAsk(arena: std.mem.Allocator, a: Armed, w: f32, h: f32) void {
    // Two lines: the question, then which key does it, split at its "Press".
    const cut = std.mem.indexOf(u8, a.prompt, " Press ") orelse a.prompt.len;
    const first = a.prompt[0..cut];
    const second = if (cut < a.prompt.len)
        std.fmt.allocPrint(arena, "{s} ({d:.0} s)", .{ a.prompt[cut + 1 ..], @ceil(a.seconds_left) }) catch ""
    else
        "";
    const pad = 14.0;
    const line_h = 16.0;
    const tw = @max(textWidth(first, 1), textWidth(second, 1)) + pad * 2;
    const th: f64 = pad * 2 + 8 + @as(f64, if (second.len > 0) line_h else 0);
    const x = @max(4, (@as(f64, w) - tw) / 2);
    const y = @as(f64, h) * 0.62;
    pixelRect(x, y, tw, th, palette.background, 0.94, true);
    pixelRect(x, y, tw, th, palette.accent_edge, 1, false);
    pixelRect(x + 1, y + 1, tw - 2, th - 2, palette.accent_edge, 1, false);
    textAt(arena, first, x + pad, y + pad, 1, palette.accent);
    if (second.len > 0) textAt(arena, second, x + pad, y + pad + line_h, 1, palette.body);
}

/// Whether two rects, as x, y, width, height, overlap.
fn overlaps(a: [4]f64, b: [4]f64) bool {
    return a[0] < b[0] + b[2] and b[0] < a[0] + a[2] and a[1] < b[1] + b[3] and b[1] < a[1] + a[3];
}

/// The rect a label covers when drawn at `p`, as `drawLabel` lays it out:
/// x, y, width, height in points.
fn labelRect(scene: view.Scene, label: view.View.Label, p: [2]f64, w: f32) [4]f64 {
    if (scene == .map) {
        const wide = textWidth(label.lead, 1) + textWidth(label.text, 1);
        const x = @max(0, @min(p[0], @as(f64, w) - wide));
        return .{ x - 2, p[1] - 2, wide + 4, 12 };
    }
    if (label.lead.len > 0) {
        const title_w = textWidth(label.lead, title_scale) + textWidth(label.text, title_scale);
        const wide = @max(title_w, textWidth(label.detail, 1));
        const top = p[1] - 8 * title_scale - 2;
        return .{ p[0] - wide / 2 - 2, top - 2, wide + 4, (p[1] + 3 + 8) - top + 4 };
    }
    const swatch = 10.0;
    const gap = 10.0;
    const wide = @max(textWidth(label.heading, 1), textWidth(label.text, 1));
    const beside = switch (label.anchor) {
        .start => p[0] + swatch / 2 + gap,
        .end => p[0] - swatch / 2 - gap - wide,
        .center => p[0] - wide / 2,
    };
    const x = std.math.clamp(beside, 4, @max(4, @as(f64, w) - wide - 4));
    const y = if (label.anchor == .center) p[1] + swatch else p[1] - 11;
    const lo_x = @min(x, p[0] - swatch / 2);
    const hi_x = @max(x + wide, p[0] + swatch / 2);
    const lo_y = @min(y, p[1] - swatch / 2);
    return .{ lo_x - 2, lo_y - 2, hi_x - lo_x + 4, y + 12 + 8 - lo_y + 4 };
}

/// One label at pixel `p`: on the floor a block's letter in the accent and
/// its name at twice the size over what makes it, or a port's swatch with
/// its way and its flow beside it; on the map one line.
fn drawLabel(arena: std.mem.Allocator, scene: view.Scene, label: view.View.Label, p: [2]f64, w: f32) void {
    if (scene == .map) {
        // Pulled back left when it would run off the right edge; a lead,
        // the picked factory's mark, in the accent before it.
        const lead_w = textWidth(label.lead, 1);
        const x = @max(0, @min(p[0], @as(f64, w) - textWidth(label.text, 1) - lead_w));
        textAt(arena, label.lead, x, p[1], 1, palette.accent);
        textAt(arena, label.text, x + lead_w, p[1], 1, if (label.lead.len > 0) palette.text else palette.body);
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
    const left: u64 = if (crossings(arena, laid)) |list| list.len else |_| 0;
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
    // The keyboard is the bar's while it is open; `/` opens it. A `/`
    // comes as a character, so it opens on any keyboard layout.
    if (app.bar.open) switch (e.type) {
        c.SAPP_EVENTTYPE_KEY_DOWN => return barKey(e),
        c.SAPP_EVENTTYPE_CHAR => return barChar(e),
        c.SAPP_EVENTTYPE_KEY_UP => return,
        else => {},
    } else if (e.type == c.SAPP_EVENTTYPE_CHAR and e.char_code == '/') {
        app.bar.open = true;
        return;
    } else if (e.type == c.SAPP_EVENTTYPE_CHAR and e.char_code == '?') {
        // `?` comes as a character too, whichever key types it.
        app.keys_open = !app.keys_open;
        return;
    }
    // Esc closes the keys' list before it would quit.
    if (app.keys_open and e.type == c.SAPP_EVENTTYPE_KEY_DOWN and e.key_code == c.SAPP_KEYCODE_ESCAPE and !e.key_repeat) {
        app.keys_open = false;
        return;
    }
    // A held Esc that closed the bar does not go on to quit.
    if (e.type == c.SAPP_EVENTTYPE_KEY_DOWN and e.key_repeat and e.key_code == c.SAPP_KEYCODE_ESCAPE) return;
    switch (e.type) {
        c.SAPP_EVENTTYPE_MOUSE_MOVE, c.SAPP_EVENTTYPE_MOUSE_DOWN, c.SAPP_EVENTTYPE_MOUSE_UP, c.SAPP_EVENTTYPE_MOUSE_SCROLL => {
            app.mouse = .{ e.mouse_x, e.mouse_y };
            app.hovering = true;
            app.shift = e.modifiers & c.SAPP_MODIFIER_SHIFT != 0;
        },
        c.SAPP_EVENTTYPE_MOUSE_ENTER => app.hovering = true,
        c.SAPP_EVENTTYPE_MOUSE_LEAVE => app.hovering = false,
        c.SAPP_EVENTTYPE_KEY_DOWN, c.SAPP_EVENTTYPE_KEY_UP => switch (e.key_code) {
            // Shift's own key reports itself held only on the way down.
            c.SAPP_KEYCODE_LEFT_SHIFT, c.SAPP_KEYCODE_RIGHT_SHIFT => app.shift = e.type == c.SAPP_EVENTTYPE_KEY_DOWN,
            else => app.shift = e.modifiers & c.SAPP_MODIFIER_SHIFT != 0,
        },
        else => {},
    }
    // A key that asked to be pressed again: pressed, it acts; another key
    // or a click leaves everything as it was. Shift alone, F12, and a held
    // key's repeats do neither.
    if (app.armed) |a| switch (e.type) {
        c.SAPP_EVENTTYPE_KEY_DOWN => {
            if (e.key_repeat or e.key_code == c.SAPP_KEYCODE_LEFT_SHIFT or e.key_code == c.SAPP_KEYCODE_RIGHT_SHIFT) return;
            // F12 takes a shot of the question and leaves it asked.
            if (e.key_code == c.SAPP_KEYCODE_F12) {
                app.pending_shot = try std.fmt.bufPrint(&app.pending_shot_buffer, "fac-view-{d}.png", .{app.s.view.frames});
                return;
            }
            if (e.key_code != a.key) return disarm();
            app.armed = null;
            defer a.deinit();
            labelNext(keyLabel(arena, e));
            return run(arena, a.command);
        },
        c.SAPP_EVENTTYPE_MOUSE_DOWN => disarm(),
        else => {},
    };
    const command: ?view.Command = switch (e.type) {
        c.SAPP_EVENTTYPE_MOUSE_DOWN => blk: {
            app.button = e.mouse_button;
            app.down_at = .{ e.mouse_x, e.mouse_y };
            app.moved = false;
            break :blk null;
        },
        c.SAPP_EVENTTYPE_MOUSE_MOVE => blk: {
            const button = app.button orelse break :blk null;
            // Mouse positions are in the framebuffer's pixels: on a 200%
            // screen, twice a hand's move. The click's slack and the orbit
            // go by the hand's; a pan by pixels keeps the ground under it.
            const dpi = @max(1, c.sapp_dpi_scale());
            if (@abs(e.mouse_x - app.down_at[0]) + @abs(e.mouse_y - app.down_at[1]) > 4 * dpi) app.moved = true;
            if (!app.moved) break :blk null;
            const d: [2]f64 = .{ e.mouse_dx, e.mouse_dy };
            break :blk if (button == c.SAPP_MOUSEBUTTON_LEFT) .{ .drag = .{ .dx = d[0] / dpi, .dy = d[1] / dpi } } else .{ .pan = .{ .dx = d[0], .dy = d[1] } };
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
            // Esc on a floor goes back to the map; on the map it quits, and
            // with a planned factory only this session keeps, it asks first.
            c.SAPP_KEYCODE_ESCAPE => if (v.scene == .floor) .leave else .quit,
            c.SAPP_KEYCODE_BACKSPACE => if (v.scene == .floor) .leave else null,
            // The planned factories: Tab selects the next, Shift-Tab none,
            // Delete drops the selected one. With none planned, Tab picks
            // the world's next factory, Shift-Tab the one before.
            c.SAPP_KEYCODE_TAB => if (app.s.planned.items.len == 0 and v.nextFactory(false) != null)
                .{ .factory = v.nextFactory(e.modifiers & c.SAPP_MODIFIER_SHIFT != 0).? }
            else
                .{ .select = if (e.modifiers & c.SAPP_MODIFIER_SHIFT != 0) .none else .next },
            c.SAPP_KEYCODE_DELETE => .drop,
            // A design's decisions, as their lines.
            c.SAPP_KEYCODE_P => passSelected(),
            // The sides turn clockwise from where they are; the HUD names the next.
            c.SAPP_KEYCODE_I => .{ .in = (app.s.design.in orelse view.command.Side.default_in).clockwise() },
            c.SAPP_KEYCODE_O => .{ .out = (app.s.design.out orelse view.command.Side.default_out).clockwise() },
            // R faces the input at the mouse; Shift-R turns on to the next
            // multiple of 15 degrees clockwise.
            c.SAPP_KEYCODE_R => if (e.modifiers & c.SAPP_MODIFIER_SHIFT != 0) .{ .turn = (app.s.design.turn / 15 + 1) * 15 % 360 } else faceMouse(),
            // L runs the transport line toward the mouse; Shift-L lets fac
            // pick it (`toward best`).
            c.SAPP_KEYCODE_L => if (e.modifiers & c.SAPP_MODIFIER_SHIFT != 0) .{ .toward = .best } else towardMouse(),
            c.SAPP_KEYCODE_U => .undo,
            c.SAPP_KEYCODE_C => .commit,
            // M goes inside the selected design's floor or the picked
            // factory, and back out.
            c.SAPP_KEYCODE_M => if (v.scene == .map) .{ .scene = .{ .kind = .floor, .args = &.{} } } else .leave,
            // Enter goes inside the picked factory; with none, it opens the bar.
            c.SAPP_KEYCODE_ENTER, c.SAPP_KEYCODE_KP_ENTER => if (v.scene == .map and v.picked != null and !e.key_repeat) .{ .enter = null } else null,
            else => null,
        },
        else => null,
    };
    const cmd = command orelse {
        if (e.type != c.SAPP_EVENTTYPE_KEY_DOWN or e.key_repeat) return;
        // Enter opens the bar when no key above takes it.
        if (e.key_code == c.SAPP_KEYCODE_ENTER or e.key_code == c.SAPP_KEYCODE_KP_ENTER) {
            app.bar.open = true;
            return;
        }
        // Any other key answers, though it has nothing to do.
        if (quietKey(arena, e)) |answer| sayHere(answer.label, answer.text, false);
        return;
    };
    // What the command's answer answers, shown with it.
    switch (e.type) {
        c.SAPP_EVENTTYPE_KEY_DOWN => if (!cmd.movesCamera() and cmd != .shot) labelNext(keyLabel(arena, e)),
        c.SAPP_EVENTTYPE_MOUSE_UP => if (cmd == .click) labelNext(if (cmd.click.place) "Shift-click" else "Click"),
        else => {},
    }
    // A key that commits, drops, or quits with a plan only this session
    // keeps asks to be pressed again first (`Session.askFirst`).
    if (e.type == c.SAPP_EVENTTYPE_KEY_DOWN and !e.key_repeat) {
        if (try app.s.askFirst(arena, cmd)) |ask| {
            const prompt = try app.gpa.dupe(u8, ask.prompt);
            errdefer app.gpa.free(prompt);
            app.armed = .{ .key = e.key_code, .command = cmd, .prompt = prompt, .kept = try app.gpa.dupe(u8, ask.kept) };
            return;
        }
    }
    return run(arena, cmd);
}

/// Runs a command from the window's input: the camera moves at once, and
/// a script's input runs as it did; the rest waits for the worker, in
/// order.
fn run(arena: std.mem.Allocator, cmd: view.Command) !void {
    if (app.runner != null or cmd.movesCamera()) return effect(try app.s.apply(arena, cmd, &app.stdout.interface));
    var text: std.Io.Writer.Allocating = .init(app.gpa);
    errdefer text.deinit();
    try view.command.format(cmd, &text.writer);
    const owned = try text.toOwnedSlice();
    errdefer app.gpa.free(owned);
    try app.input.append(app.gpa, owned);
}

/// A key as the `?` list names it (`Session.Key.key`): "S", "Shift-S",
/// "1-9", "[ ]", "Del"; "" for a key it has no name for.
fn keyLabel(arena: std.mem.Allocator, e: c.sapp_event) []const u8 {
    const k = e.key_code;
    const shift = e.modifiers & c.SAPP_MODIFIER_SHIFT != 0;
    const name: []const u8 = if (k >= c.SAPP_KEYCODE_A and k <= c.SAPP_KEYCODE_Z)
        arena.dupe(u8, &.{@intCast(k)}) catch return ""
    else if (k >= c.SAPP_KEYCODE_1 and k <= c.SAPP_KEYCODE_9)
        "1-9"
    else if (k >= c.SAPP_KEYCODE_F1 and k <= c.SAPP_KEYCODE_F12)
        std.fmt.allocPrint(arena, "F{d}", .{k - c.SAPP_KEYCODE_F1 + 1}) catch return ""
    else switch (k) {
        c.SAPP_KEYCODE_0 => "0",
        c.SAPP_KEYCODE_LEFT_BRACKET, c.SAPP_KEYCODE_RIGHT_BRACKET => "[ ]",
        c.SAPP_KEYCODE_TAB => "Tab",
        c.SAPP_KEYCODE_DELETE => "Del",
        c.SAPP_KEYCODE_ESCAPE => "Esc",
        c.SAPP_KEYCODE_SPACE => "Space",
        c.SAPP_KEYCODE_BACKSPACE => "Backspace",
        c.SAPP_KEYCODE_INSERT => "Insert",
        c.SAPP_KEYCODE_HOME => "Home",
        c.SAPP_KEYCODE_END => "End",
        c.SAPP_KEYCODE_PAGE_UP => "Page Up",
        c.SAPP_KEYCODE_PAGE_DOWN => "Page Down",
        c.SAPP_KEYCODE_UP => "Up",
        c.SAPP_KEYCODE_DOWN => "Down",
        c.SAPP_KEYCODE_LEFT => "Left",
        c.SAPP_KEYCODE_RIGHT => "Right",
        else => return "",
    };
    // Shift changes what a letter, Tab, or F12 does; the rest are the same.
    const shifted = shift and ((k >= c.SAPP_KEYCODE_A and k <= c.SAPP_KEYCODE_Z) or k == c.SAPP_KEYCODE_TAB);
    return if (shifted) std.fmt.allocPrint(arena, "Shift-{s}", .{name}) catch name else name;
}

/// The answer to a key that sent no command: why the `?` list says it
/// does nothing now, else what it needs, else that it does nothing here.
/// Null for keys that only change others (Shift, Ctrl) or type signs.
fn quietKey(arena: std.mem.Allocator, e: c.sapp_event) ?struct { label: []const u8, text: []const u8 } {
    // A shortcut with Ctrl, Alt, or Super is the system's.
    if (e.modifiers & (c.SAPP_MODIFIER_CTRL | c.SAPP_MODIFIER_ALT | c.SAPP_MODIFIER_SUPER) != 0) return null;
    const label = keyLabel(arena, e);
    if (label.len == 0) return null;
    if (app.s.keyWhy(arena, label) catch null) |why| return .{ .label = label, .text = why };
    const text: []const u8 = switch (e.key_code) {
        // R and L act on the map at the mouse.
        c.SAPP_KEYCODE_R, c.SAPP_KEYCODE_L => "point the mouse at the ground on the map first",
        c.SAPP_KEYCODE_P => "click an input or an output on the floor first",
        else => "does nothing here: ? lists every key",
    };
    return .{ .label = label, .text = text };
}

/// A key while the bar is open: editing, history, Tab, and Enter or Esc.
fn barKey(e: c.sapp_event) !void {
    const bar = &app.bar;
    const word = e.modifiers & (c.SAPP_MODIFIER_CTRL | c.SAPP_MODIFIER_ALT | c.SAPP_MODIFIER_SUPER) != 0;
    const ctrl = e.modifiers & c.SAPP_MODIFIER_CTRL != 0;
    switch (e.key_code) {
        c.SAPP_KEYCODE_ESCAPE => bar.close(),
        c.SAPP_KEYCODE_ENTER, c.SAPP_KEYCODE_KP_ENTER => if (!e.key_repeat) try runBar(),
        c.SAPP_KEYCODE_BACKSPACE => if (word) bar.erase(bar.wordStart(), bar.cursor) else if (bar.cursor > 0) bar.erase(bar.cursor - 1, bar.cursor),
        c.SAPP_KEYCODE_DELETE => if (bar.cursor < bar.len) bar.erase(bar.cursor, bar.cursor + 1),
        c.SAPP_KEYCODE_LEFT => bar.cursor = if (word) bar.wordStart() else bar.cursor -| 1,
        c.SAPP_KEYCODE_RIGHT => bar.cursor = @min(bar.len, bar.cursor + 1),
        c.SAPP_KEYCODE_HOME => bar.cursor = 0,
        c.SAPP_KEYCODE_END => bar.cursor = bar.len,
        c.SAPP_KEYCODE_UP => bar.browse(true),
        c.SAPP_KEYCODE_DOWN => bar.browse(false),
        c.SAPP_KEYCODE_TAB => {
            const fill = suggestion(app.s.view.message);
            if (std.mem.startsWith(u8, fill, bar.text())) {
                bar.set(fill);
                bar.browsing = null;
            }
        },
        // As a terminal's line: Ctrl-A start, Ctrl-E end, Ctrl-U clear
        // back to the start, Ctrl-W the word before.
        c.SAPP_KEYCODE_A => if (ctrl) {
            bar.cursor = 0;
        },
        c.SAPP_KEYCODE_E => if (ctrl) {
            bar.cursor = bar.len;
        },
        c.SAPP_KEYCODE_U => if (ctrl) bar.erase(0, bar.cursor),
        c.SAPP_KEYCODE_W => if (ctrl) bar.erase(bar.wordStart(), bar.cursor),
        else => {},
    }
}

/// A character typed into the bar. The font draws ASCII, as fac's names
/// and numbers are.
fn barChar(e: c.sapp_event) void {
    if (e.modifiers & (c.SAPP_MODIFIER_CTRL | c.SAPP_MODIFIER_SUPER) != 0) return;
    if (e.char_code < 0x20 or e.char_code > 0x7E) return;
    app.bar.insert(@intCast(e.char_code));
}

/// Runs the bar's line as a line typed in the terminal: in its turn after
/// the lines typed before it, answered in the terminal and the window.
fn runBar() !void {
    const bar = &app.bar;
    defer bar.close();
    const typed = std.mem.trim(u8, bar.text(), " \t");
    if (typed.len == 0) return;
    const lines = &bar.history;
    if (lines.items.len == 0 or !std.mem.eql(u8, lines.items[lines.items.len - 1], typed)) {
        if (lines.items.len >= Bar.history_max) app.gpa.free(lines.orderedRemove(0));
        const kept = try app.gpa.dupe(u8, typed);
        errdefer app.gpa.free(kept);
        try lines.append(app.gpa, kept);
    }
    // Its answer shows as the note, after the line.
    var label: [Bar.max_len + 2]u8 = undefined;
    label[0..2].* = "/ ".*;
    @memcpy(label[2..][0..typed.len], typed);
    labelNext(label[0 .. typed.len + 2]);
    const copy = try app.gpa.dupe(u8, typed);
    app.typed_mutex.lockUncancelable(app.io);
    defer app.typed_mutex.unlock(app.io);
    app.typed.append(app.gpa, copy) catch |err| {
        app.gpa.free(copy);
        return err;
    };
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

test "suggestion: an example, else the command to type, else a blank's start, else help" {
    try std.testing.expectEqualStrings("goal rip 5", suggestion("no goal yet: type 'goal <item> <rate>', such as 'goal rip 5'"));
    try std.testing.expectEqualStrings("scene floor rip 5", suggestion("scene floor needs goals, such as 'scene floor rip 5'"));
    try std.testing.expectEqualStrings("origin ", suggestion("no origin yet: click the map or type 'origin <x> / <y>'. Its decisions go to it: 'commit' logs it, 'drop' takes it out"));
    try std.testing.expectEqualStrings("plan ", suggestion("no planned factory selected: 'plan <item> <rate>' starts one, 'select <n>' picks one"));
    // A whole command only mentioned is not offered, nor a quote left open.
    try std.testing.expectEqualStrings("help", suggestion("'commit' logs it, 'drop' takes it out"));
    try std.testing.expectEqualStrings("help", suggestion("type 'origin"));
    try std.testing.expectEqualStrings("help", suggestion(""));
}

test "bar: typing, erasing a word, and going through earlier lines" {
    var bar: Bar = .{};
    defer bar.history.deinit(std.testing.allocator);
    for ("plan rip 5") |byte| bar.insert(byte);
    try std.testing.expectEqualStrings("plan rip 5", bar.text());
    bar.erase(bar.wordStart(), bar.cursor);
    try std.testing.expectEqualStrings("plan rip ", bar.text());
    bar.cursor = 0;
    bar.insert('x');
    try std.testing.expectEqualStrings("xplan rip ", bar.text());
    bar.erase(0, 1);

    var first = "scene floor".*;
    var second = "show".*;
    try bar.history.append(std.testing.allocator, &first);
    try bar.history.append(std.testing.allocator, &second);
    bar.browse(true);
    try std.testing.expectEqualStrings("show", bar.text());
    bar.browse(true);
    bar.browse(true);
    try std.testing.expectEqualStrings("scene floor", bar.text());
    bar.browse(false);
    bar.browse(false);
    // Past the newest, what was being typed comes back.
    try std.testing.expectEqualStrings("plan rip ", bar.text());
}

test "wrap: lines cut at spaces to the room, a long word where it must be, a blank line kept" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = wrap(a, "one two three four\n\nabcdefghijklmnop", 9);
    const want = [_][]const u8{ "one two", "three", "four", "", "abcdefghi", "jklmnop" };
    try std.testing.expectEqual(want.len, lines.len);
    for (want, lines) |w, got| try std.testing.expectEqualStrings(w, got);
}

test "labels that touch overlap; labels side by side do not" {
    try std.testing.expect(overlaps(.{ 0, 0, 10, 10 }, .{ 5, 5, 10, 10 }));
    try std.testing.expect(!overlaps(.{ 0, 0, 10, 10 }, .{ 10, 0, 10, 10 }));
}
