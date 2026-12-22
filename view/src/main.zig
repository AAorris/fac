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
    /// Whether the mouse is over the window, so its hint shows by it.
    hovering: bool = false,
    /// Whether Shift is held, so the hint says what a shift-click does.
    shift: bool = false,
    /// Whether Ctrl (Cmd on a Mac) is held, so the hint says what a
    /// Ctrl-click does: it moves what a plain click only picks.
    ctrl: bool = false,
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

/// A second click this many frames after the first, or sooner, is a
/// double-click.
const double_click_frames = 24;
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
    // A first run, with nothing in the state and nothing planned, opens on
    // the guide: what do you want to make? A script starts as it says.
    if (options.script_path == null and options.kind == .map and app.s.planned.items.len == 0 and app.s.view.state_origin == null and
        (if (app.s.view.world) |w| w.factories.len == 0 else true))
    {
        _ = try app.s.apply(arena, .{ .guide = .on }, &app.stdout.interface);
    }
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
    v.ui = uiScale(@floatFromInt(v.width), @floatFromInt(v.height));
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
        var target: ScriptTarget = .{ .view = &app.s.view };
        step = runner.tick(&target, arena, &app.stdout.interface) catch |err| {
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
    const a = terrain_arena.allocator();
    // The grid misses ledges narrower than its cells: the map's nodes say
    // where the game has land over the sea.
    const nodes = a.alloc([3]f64, dataset.map.nodes.len) catch return;
    for (nodes, dataset.map.nodes) |*p, node| p.* = .{
        @as(f64, @floatFromInt(node.position.x)) / 100,
        @as(f64, @floatFromInt(node.position.y)) / 100,
        @as(f64, @floatFromInt(node.position.z)) / 100,
    };
    const heights = view.ground.standNodes(a, @embedFile("terrain_heights"), nodes) catch return;
    terrain = view.ground.bake(a, heights, terrain_band) catch null;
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
    // The window in points; labels project in pixels, then scale down.
    const pixels_w: f32 = @floatFromInt(v.width);
    const pixels_h: f32 = @floatFromInt(v.height);
    const ui = uiScale(pixels_w, pixels_h);
    const w = pixels_w / ui;
    const h = pixels_h / ui;
    var lines = app.s.hud(arena) catch &.{};
    // The latest answer is the note's, at the bottom, not the HUD's last line.
    if (lines.len > 0 and lines[lines.len - 1].ptr == v.message.ptr) lines = lines[0 .. lines.len - 1];
    // Brief until H opens the rest, so the panel leaves the scene clear.
    if (!v.hud_open) lines = view.View.hudBrief(arena, v.scene, lines) catch lines;
    // In play, a planned factory is the new one (`playNames`).
    if (v.play and v.scene == .map) if (arena.alloc([]const u8, lines.len)) |named| {
        for (lines, named) |line, *n| n.* = playNames(arena, line, v.planned.len > 0) catch line;
        lines = named;
    } else |_| {};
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
        // A factory's label steps aside once its floor is up close.
        if (!v.labelShows(label)) continue;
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

    drawButtons(v, arena);

    // A line being drawn: from where the drag started to the mouse, in the
    // accent, until it lets go.
    if (v.lines_tool and v.scene == .map and app.button == c.SAPP_MOUSEBUTTON_LEFT and app.moved) {
        c.sgl_begin_lines();
        c.sgl_c4f(palette.accent[0], palette.accent[1], palette.accent[2], 1);
        for ([_]f32{ -0.5, 0.5 }) |o| {
            c.sgl_v2f(app.down_at[0] / ui + o, app.down_at[1] / ui);
            c.sgl_v2f(app.mouse[0] / ui + o, app.mouse[1] / ui);
        }
        c.sgl_end();
    }

    // In play, a planned factory is the new one (`playNames`).
    const play_names = v.play and v.scene == .map;
    if (app.armed) |a| {
        var shown = a;
        if (play_names) shown.prompt = playNames(arena, a.prompt, v.planned.len > 0) catch a.prompt;
        drawAsk(arena, shown, w, h);
    } else if (app.hovering and app.button == null and !app.bar.open) {
        // The hint picks at the mouse's pixels, and draws in points.
        if (app.s.clickHint(arena, app.mouse[0], app.mouse[1], if (app.shift) .place else if (app.ctrl) .move else .plain) catch null) |said| {
            const hint = if (play_names) playNames(arena, said, v.planned.len > 0) catch said else said;
            const over = v.buttonAt(arena, app.mouse[0], app.mouse[1]) catch null;
            drawHint(arena, hint, .{ app.mouse[0] / ui, app.mouse[1] / ui }, if (over) |b| .{ b.x, b.y, b.w, b.h } else null, w, h);
        }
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

/// `text` as the play panel's note says it: the lines it names for the
/// terminal, said as the window's keys and buttons, and the sentence on
/// typed lines a design takes left to the terminal.
fn playWords(arena: std.mem.Allocator, text: []const u8, several: bool) []const u8 {
    var out: []const u8 = playNames(arena, text, several) catch text;
    if (std.mem.indexOf(u8, out, " Its decisions go to it:")) |at| out = out[0..at];
    const swaps = [_][2][]const u8{
        .{ "; 'save' logs it to your state", "; S or the Move button logs it" },
        .{ "'help' lists the commands", "? lists every key" },
        .{ ", then 'save'", " (a Fit button)" },
    };
    for (swaps) |swap| out = std.mem.replaceOwned(u8, arena, out, swap[0], swap[1]) catch out;
    // 'radius 605' and ('fac state tier 6'): the Fit buttons log them.
    out = unquote(arena, out, "'radius ", "'", true, " m") catch out;
    out = unquote(arena, out, " ('fac state tier ", "')", false, " (a Fit button, once you have it)") catch out;
    return out;
}

/// `text` with each planned factory named as the play panel names it
/// (`View.newName`): the world numbers factories once they are committed,
/// so "planned factory 1" reads as a factory 1 the map already has. A
/// planned one is the new factory, and with `several` planned, its
/// planned number tells it from the others.
fn playNames(arena: std.mem.Allocator, text: []const u8, several: bool) ![]const u8 {
    // Each way a session names one, and how the panel says it.
    const names = [_][2][]const u8{
        .{ "planned factory ", "new factory" },
        .{ "Planned factory ", "New factory" },
        .{ "Planned ", "New factory" },
    };
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    scan: while (rest.len > 0) {
        // The first name in what is left, the longest where two start there.
        var first: ?struct { at: usize, name: [2][]const u8 } = null;
        for (names) |name| if (std.mem.indexOf(u8, rest, name[0])) |at| {
            if (first == null or at < first.?.at) first = .{ .at = at, .name = name };
        };
        const found = first orelse break :scan;
        const digits = rest[found.at + found.name[0].len ..];
        var n: usize = 0;
        while (n < digits.len and std.ascii.isDigit(digits[n])) n += 1;
        try out.appendSlice(arena, rest[0..found.at]);
        if (n == 0) {
            try out.appendSlice(arena, found.name[0]);
        } else {
            try out.appendSlice(arena, found.name[1]);
            if (several) try out.print(arena, " (planned {s})", .{digits[0..n]});
        }
        rest = digits[n..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

/// Each `open` ... `close` in `text` as what stood between them (when
/// `keep`), then `after`.
fn unquote(arena: std.mem.Allocator, text: []const u8, open: []const u8, close: []const u8, keep: bool, after: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.indexOf(u8, rest, open)) |at| {
        const inner = rest[at + open.len ..];
        const end = std.mem.indexOf(u8, inner, close) orelse break;
        try out.appendSlice(arena, rest[0..at]);
        if (keep) try out.appendSlice(arena, inner[0..end]);
        try out.appendSlice(arena, after);
        rest = inner[end + close.len ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

test "the play panel's note names keys and buttons, not typed lines" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "new factory: Iron Plate 1; it does not fit: Iron Ore: needs 1.5 items per minute. To fit, reach further: 660 m (a Fit button).",
        playWords(a, "planned factory 1: Iron Plate 1; it does not fit: Iron Ore: needs 1.5 items per minute. To fit, reach further: 'radius 660', then 'save'. Its decisions go to it: 'commit' logs it to your state, 'save <file>' keeps it in a design file, 'drop' takes it out", false),
    );
    try std.testing.expectEqualStrings(
        "logged radius 1164; it does not fit: Manufacturer: needs tier 6. To fit, reach tier 6 (a Fit button, once you have it)",
        playWords(a, "logged radius 1164; it does not fit: Manufacturer: needs tier 6. To fit, reach tier 6 ('fac state tier 6')", false),
    );
    try std.testing.expectEqualStrings(
        "origin 4,643 / -34,244: 0 nodes in reach within 300 m; S or the Move button logs it",
        playWords(a, "origin 4,643 / -34,244: 0 nodes in reach within 300 m; 'save' logs it to your state", false),
    );
}

test "the play panel names a planned factory the new one, not a number the map has" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "commit pack spring; new factory is in the world now, committed",
        try playNames(a, "commit pack spring; planned factory 1 is in the world now, committed", false),
    );
    try std.testing.expectEqualStrings(
        "Quit and lose new factory (planned 2)? no planned factory yet; new factory (planned 12)'s box",
        try playNames(a, "Quit and lose planned factory 2? no planned factory yet; planned factory 12's box", true),
    );
    // The HUD's and the keys' list's names too.
    try std.testing.expectEqualStrings("New factory: rip 5; Planned factories", try playNames(a, "Planned 1: rip 5; Planned factories", false));
    try std.testing.expectEqualStrings("New factory (planned 3) keys", try playNames(a, "Planned factory 3 keys", true));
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
    // Over the buttons on the left: the map's chips and Enter.
    for (v.buttons(arena) catch &.{}) |b| {
        if (b.x < @as(f64, w) / 2 and b.y > @as(f64, h) / 2) bottom = @min(bottom, b.y - 8);
    }
    const max_w = @min(@as(f64, w) - margin * 2, 760);
    const label_w = if (label.len > 0) @min(textWidth(label, 1), 200) + 12 else 0;
    const room: usize = @intFromFloat(@max(16, (max_w - pad * 2 - 4 - label_w) / 8));
    var lines = wrap(arena, barWords(arena, if (v.play and v.scene == .map) playWords(arena, message, v.planned.len > 0) else message), room);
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
/// mouse (`mouse`, in points), kept on the screen. Over a button
/// (`button`, x, y, w, h in points) it stands beside the button, to its
/// left, else above it, so it covers neither its label nor the buttons
/// stacked under it.
fn drawHint(arena: std.mem.Allocator, hint: []const u8, mouse: [2]f32, button: ?[4]f64, w: f32, h: f32) void {
    const pad = 6.0;
    const tw = textWidth(hint, 1) + pad * 2;
    const th = 8 + pad * 2;
    var x: f64 = mouse[0] + 16;
    var y: f64 = mouse[1] + 20;
    if (button) |b| {
        x = b[0] - 8 - tw;
        y = b[1] + (b[3] - th) / 2;
        if (x < 4) {
            x = @max(4, @min(b[0], w - 4 - tw));
            y = b[1] - 6 - th;
            if (y < 4) y = b[1] + b[3] + 6;
        }
    }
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

/// The view's buttons: a dark plate, an edge in the accent for the one to
/// press, lighter under the mouse, and the label inside.
fn drawButtons(v: *view.View, arena: std.mem.Allocator) void {
    const list = v.buttons(arena) catch return;
    for (list) |b| {
        const m: [2]f64 = .{ app.mouse[0] / v.ui, app.mouse[1] / v.ui };
        const hover = m[0] >= b.x and m[1] >= b.y and m[0] < b.x + b.w and m[1] < b.y + b.h;
        // A quiet line: where things stand, as words, not a button. A
        // faint plate only as wide as its words, so they read over the
        // map, no edge, and no plate that brightens under the mouse.
        if (b.quiet) {
            const words_w = @min(b.w, textWidth(b.label, 1) + 20);
            pixelRect(b.x, b.y + 2, words_w, b.h - 4, palette.background, 0.55, true);
            textAt(arena, b.label, b.x + 10, b.y + (b.h - 8) / 2, 1, if (hover) palette.body else palette.muted);
            continue;
        }
        pixelRect(b.x, b.y, b.w, b.h, if (b.primary) palette.accent_fill else palette.background, if (hover) 1 else 0.88, true);
        pixelRect(b.x, b.y, b.w, b.h, if (b.primary) palette.accent else if (hover) palette.body else palette.chip_edge, 1, false);
        textAt(arena, b.label, b.x + 10, b.y + (b.h - 8) / 2, 1, if (b.primary) palette.accent else if (hover) palette.text else palette.body);
    }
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
    // A person's input stops a script that is still running.
    if (app.runner != null and e.type != c.SAPP_EVENTTYPE_MOUSE_MOVE) {
        if (e.type == c.SAPP_EVENTTYPE_KEY_DOWN or e.type == c.SAPP_EVENTTYPE_MOUSE_DOWN) app.runner = null else return;
    }
    return handleEvent(e);
}

/// An event of the window's input, with the session held: a person's, or
/// one a script's `key`, `type`, or `press` line makes.
fn handleEvent(e: c.sapp_event) !void {
    const arena = app.frame_arena.allocator();
    const v = &app.s.view;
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
    // The goal picker takes typing while it shows: signs narrow it,
    // Backspace erases one, Enter takes the first goal, Esc closes it.
    // The keys that type signs act as nothing else meanwhile.
    if (v.picker_open and v.scene == .map) switch (e.type) {
        c.SAPP_EVENTTYPE_CHAR => if (e.char_code >= 0x20 and e.char_code < 0x7F and e.modifiers & (c.SAPP_MODIFIER_CTRL | c.SAPP_MODIFIER_SUPER) == 0) {
            if (v.picker_len < view.View.picker_max) {
                v.picker_buf[v.picker_len] = @intCast(e.char_code);
                v.picker_len += 1;
            }
            return;
        },
        c.SAPP_EVENTTYPE_KEY_DOWN => switch (e.key_code) {
            c.SAPP_KEYCODE_ESCAPE => {
                if (!e.key_repeat) try run(arena, .{ .goals = null });
                return;
            },
            c.SAPP_KEYCODE_BACKSPACE => {
                v.picker_len -|= 1;
                return;
            },
            c.SAPP_KEYCODE_ENTER, c.SAPP_KEYCODE_KP_ENTER => {
                if (e.key_repeat) return;
                const items = try v.pickerItems(arena);
                if (items.len > 0) {
                    labelNext("Enter");
                    try run(arena, try v.pickerCommand(arena, items[0]));
                }
                return;
            },
            else => if ((e.key_code >= c.SAPP_KEYCODE_A and e.key_code <= c.SAPP_KEYCODE_Z) or
                (e.key_code >= c.SAPP_KEYCODE_0 and e.key_code <= c.SAPP_KEYCODE_9) or
                e.key_code == c.SAPP_KEYCODE_SPACE or e.key_code == c.SAPP_KEYCODE_MINUS or e.key_code == c.SAPP_KEYCODE_PERIOD) return,
        },
        c.SAPP_EVENTTYPE_KEY_UP => return,
        else => {},
    };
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
            app.ctrl = movesMods(e.modifiers);
        },
        c.SAPP_EVENTTYPE_MOUSE_ENTER => app.hovering = true,
        c.SAPP_EVENTTYPE_MOUSE_LEAVE => app.hovering = false,
        c.SAPP_EVENTTYPE_KEY_DOWN, c.SAPP_EVENTTYPE_KEY_UP => switch (e.key_code) {
            // Shift's own key reports itself held only on the way down.
            c.SAPP_KEYCODE_LEFT_SHIFT, c.SAPP_KEYCODE_RIGHT_SHIFT => app.shift = e.type == c.SAPP_EVENTTYPE_KEY_DOWN,
            c.SAPP_KEYCODE_LEFT_CONTROL, c.SAPP_KEYCODE_RIGHT_CONTROL, c.SAPP_KEYCODE_LEFT_SUPER, c.SAPP_KEYCODE_RIGHT_SUPER => app.ctrl = e.type == c.SAPP_EVENTTYPE_KEY_DOWN,
            else => {
                app.shift = e.modifiers & c.SAPP_MODIFIER_SHIFT != 0;
                app.ctrl = movesMods(e.modifiers);
            },
        },
        else => {},
    }
    // A key that asked to be pressed again: pressed, it acts; another key
    // or a click leaves everything as it was. Shift, Ctrl, Alt, or Super
    // alone, F12, and a held key's repeats do neither.
    if (app.armed) |a| switch (e.type) {
        c.SAPP_EVENTTYPE_KEY_DOWN => {
            if (e.key_repeat or isModifierKey(e.key_code)) return;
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
    // H opens the HUD's every line, or folds it back to the few that
    // matter now: the window's own, so it sends no command.
    if (e.type == c.SAPP_EVENTTYPE_KEY_DOWN and e.key_code == c.SAPP_KEYCODE_H and e.modifiers & (c.SAPP_MODIFIER_CTRL | c.SAPP_MODIFIER_ALT | c.SAPP_MODIFIER_SUPER) == 0) {
        if (!e.key_repeat) v.hud_open = !v.hud_open;
        return;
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
            // Mouse positions are in the framebuffer's pixels: on a 200%
            // screen, twice a hand's move. The click's slack and the orbit
            // go by the hand's; a pan by pixels keeps the ground under it.
            const dpi = @max(1, c.sapp_dpi_scale());
            if (@abs(e.mouse_x - app.down_at[0]) + @abs(e.mouse_y - app.down_at[1]) > 4 * dpi) app.moved = true;
            if (!app.moved) break :blk null;
            // Drawing lines, a left drag is a line or a leg moved, sent
            // when it lets go: the camera stays.
            if (button == c.SAPP_MOUSEBUTTON_LEFT and v.lines_tool and v.scene == .map) break :blk null;
            const d: [2]f64 = .{ e.mouse_dx, e.mouse_dy };
            break :blk if (button == c.SAPP_MOUSEBUTTON_LEFT) .{ .drag = .{ .dx = d[0] / dpi, .dy = d[1] / dpi } } else .{ .pan = .{ .dx = d[0], .dy = d[1] } };
        },
        c.SAPP_EVENTTYPE_MOUSE_UP => blk: {
            const was = app.button;
            app.button = null;
            if (was == c.SAPP_MOUSEBUTTON_LEFT and app.moved and v.lines_tool and v.scene == .map)
                break :blk .{ .line_drag = .{ .x0 = app.down_at[0], .y0 = app.down_at[1], .x1 = e.mouse_x, .y1 = e.mouse_y } };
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
                // A plain click picks; Ctrl-click moves, Shift-click places.
                const place = e.modifiers & c.SAPP_MODIFIER_SHIFT != 0;
                break :blk .{ .click = .{ .x = e.mouse_x, .y = e.mouse_y, .place = place, .move = !place and movesMods(e.modifiers) } };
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
            // on the map Esc quits, and with a planned factory only this
            // session keeps, it asks first.
            c.SAPP_KEYCODE_ESCAPE => if (v.scene == .floor) .leave else .quit,
            c.SAPP_KEYCODE_BACKSPACE => if (v.scene == .floor) .leave else null,
            // Enter goes inside the picked factory.
            c.SAPP_KEYCODE_ENTER, c.SAPP_KEYCODE_KP_ENTER => if (v.scene == .map and v.picked != null and !e.key_repeat) .{ .enter = null } else null,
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
            // N says what's next in the play loop, as the panel's title does.
            c.SAPP_KEYCODE_N => .next,
            // F1 opens the guide, a step at a time, and closes it.
            c.SAPP_KEYCODE_F1 => .{ .guide = if (v.guide) .off else .on },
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
        c.SAPP_EVENTTYPE_MOUSE_UP => if (cmd == .click) labelNext(if (cmd.click.place) "Shift-click" else if (cmd.click.move) "Ctrl-click" else "Click"),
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
        c.SAPP_KEYCODE_ENTER, c.SAPP_KEYCODE_KP_ENTER => "Enter",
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

/// Whether a click with these modifiers moves what a plain click only
/// picks: Ctrl, or Cmd on a Mac, where Ctrl-click is the right button.
fn movesMods(modifiers: u32) bool {
    return modifiers & (c.SAPP_MODIFIER_CTRL | c.SAPP_MODIFIER_SUPER) != 0;
}

/// Shift, Ctrl, Alt, and Super only change other keys and clicks.
fn isModifierKey(k: c.sapp_keycode) bool {
    return switch (k) {
        c.SAPP_KEYCODE_LEFT_SHIFT, c.SAPP_KEYCODE_RIGHT_SHIFT, c.SAPP_KEYCODE_LEFT_CONTROL, c.SAPP_KEYCODE_RIGHT_CONTROL, c.SAPP_KEYCODE_LEFT_ALT, c.SAPP_KEYCODE_RIGHT_ALT, c.SAPP_KEYCODE_LEFT_SUPER, c.SAPP_KEYCODE_RIGHT_SUPER => true,
        else => false,
    };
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

/// What a script runs: the session's lines, and three that go through the
/// window's own input, as a person's hands would, so a script can play by
/// the keys and buttons alone and check what a player meets:
///
///   key <name>       a key pressed and let go: `C`, `Shift-S`, `Esc`,
///                    `Enter`, `Tab`, `Del`, `[`, `]`, `F12`, `/`, `?`
///   type <text>      signs typed, as into the goal picker or the bar
///   press <label>    a click on the button whose label starts so
///   mouse <a> to <b> a left drag from one place on the map to another:
///                    a map position, `factory <n>`, or `line <n> leg <k>`
const ScriptTarget = struct {
    view: *view.View,

    pub fn applyLine(_: *ScriptTarget, arena: std.mem.Allocator, line: []const u8, out: *std.Io.Writer) !view.View.Effect {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        const space = std.mem.indexOfScalar(u8, trimmed, ' ') orelse trimmed.len;
        const verb = trimmed[0..space];
        const rest = std.mem.trim(u8, trimmed[space..], " \t");
        if (std.mem.eql(u8, verb, "key")) {
            try scriptKey(rest);
            return .none;
        }
        if (std.mem.eql(u8, verb, "type")) {
            if (rest.len == 0) return error.Invalid;
            for (rest) |sign| try scriptSign(sign);
            return .none;
        }
        if (std.mem.eql(u8, verb, "press")) {
            try scriptPress(arena, rest);
            return .none;
        }
        if (std.mem.eql(u8, verb, "mouse")) {
            try scriptMouse(rest);
            return .none;
        }
        return app.s.applyLine(arena, line, out);
    }
};

/// A key's name as `key` takes it, to sokol's code for it.
fn keyCode(name: []const u8) ?c.sapp_keycode {
    if (name.len == 1) switch (name[0]) {
        'A'...'Z' => return @intCast(c.SAPP_KEYCODE_A + (name[0] - 'A')),
        'a'...'z' => return @intCast(c.SAPP_KEYCODE_A + (name[0] - 'a')),
        '0'...'9' => return @intCast(c.SAPP_KEYCODE_0 + (name[0] - '0')),
        '[' => return c.SAPP_KEYCODE_LEFT_BRACKET,
        ']' => return c.SAPP_KEYCODE_RIGHT_BRACKET,
        '-' => return c.SAPP_KEYCODE_MINUS,
        '.' => return c.SAPP_KEYCODE_PERIOD,
        ' ' => return c.SAPP_KEYCODE_SPACE,
        else => return null,
    };
    if (name.len >= 2 and name.len <= 3 and name[0] == 'F') {
        const n = std.fmt.parseInt(u8, name[1..], 10) catch return null;
        if (n >= 1 and n <= 12) return @intCast(c.SAPP_KEYCODE_F1 + (n - 1));
        return null;
    }
    const named = [_]struct { []const u8, c.sapp_keycode }{
        .{ "Esc", c.SAPP_KEYCODE_ESCAPE },          .{ "Enter", c.SAPP_KEYCODE_ENTER },
        .{ "Tab", c.SAPP_KEYCODE_TAB },             .{ "Del", c.SAPP_KEYCODE_DELETE },
        .{ "Backspace", c.SAPP_KEYCODE_BACKSPACE }, .{ "Space", c.SAPP_KEYCODE_SPACE },
        .{ "Up", c.SAPP_KEYCODE_UP },               .{ "Down", c.SAPP_KEYCODE_DOWN },
        .{ "Left", c.SAPP_KEYCODE_LEFT },           .{ "Right", c.SAPP_KEYCODE_RIGHT },
        .{ "Home", c.SAPP_KEYCODE_HOME },           .{ "End", c.SAPP_KEYCODE_END },
    };
    for (named) |entry| if (std.ascii.eqlIgnoreCase(entry[0], name)) return entry[1];
    return null;
}

/// A script's `key`: down, the sign it types if it types one, and up.
fn scriptKey(given: []const u8) !void {
    var name = given;
    var mods: u32 = 0;
    while (true) {
        if (std.ascii.startsWithIgnoreCase(name, "Shift-") and name.len > 6) {
            mods |= c.SAPP_MODIFIER_SHIFT;
            name = name[6..];
        } else if (std.ascii.startsWithIgnoreCase(name, "Ctrl-") and name.len > 5) {
            mods |= c.SAPP_MODIFIER_CTRL;
            name = name[5..];
        } else break;
    }
    // `/` and `?` come as signs, whichever key types them.
    if (name.len == 1 and (name[0] == '/' or name[0] == '?') and mods == 0) return scriptSign(name[0]);
    const code = keyCode(name) orelse return error.Invalid;
    var e = scriptEvent(c.SAPP_EVENTTYPE_KEY_DOWN);
    e.key_code = code;
    e.modifiers = mods;
    try handleEvent(e);
    if (mods & c.SAPP_MODIFIER_CTRL == 0 and name.len == 1 and name[0] != ' ') {
        var ch = scriptEvent(c.SAPP_EVENTTYPE_CHAR);
        const sign = if (mods & c.SAPP_MODIFIER_SHIFT != 0) std.ascii.toUpper(name[0]) else std.ascii.toLower(name[0]);
        ch.char_code = sign;
        ch.modifiers = mods;
        try handleEvent(ch);
    }
    e.type = c.SAPP_EVENTTYPE_KEY_UP;
    try handleEvent(e);
}

/// A script's sign, typed: its key down when it has one, the sign, and up.
fn scriptSign(sign: u8) !void {
    const code: ?c.sapp_keycode = if (sign == '/' or sign == '?') null else keyCode(&.{sign});
    const mods: u32 = if (std.ascii.isUpper(sign)) c.SAPP_MODIFIER_SHIFT else 0;
    var e = scriptEvent(c.SAPP_EVENTTYPE_KEY_DOWN);
    e.modifiers = mods;
    if (code) |k| {
        e.key_code = k;
        try handleEvent(e);
    }
    var ch = scriptEvent(c.SAPP_EVENTTYPE_CHAR);
    ch.char_code = sign;
    ch.modifiers = mods;
    try handleEvent(ch);
    if (code != null) {
        e.type = c.SAPP_EVENTTYPE_KEY_UP;
        try handleEvent(e);
    }
}

/// A script's `press`: the mouse moves to the middle of the button whose
/// label starts with the words, any case, and clicks it there. A script
/// names what a player reads, so a moved button does not break it, and a
/// label that is gone fails the line.
fn scriptPress(arena: std.mem.Allocator, words: []const u8) !void {
    if (words.len == 0) return error.Invalid;
    const v = &app.s.view;
    const all = try v.buttons(arena);
    // A quiet row, such as a title, only says where things stand: a
    // button that acts goes first.
    var found: ?view.View.Button = null;
    for (all) |b| {
        if (!std.ascii.startsWithIgnoreCase(b.label, words)) continue;
        if (found == null or (found.?.quiet and !b.quiet)) found = b;
    }
    if (found) |b| {
        const x: f32 = @floatCast((b.x + b.w / 2) * v.ui);
        const y: f32 = @floatCast((b.y + b.h / 2) * v.ui);
        var e = scriptEvent(c.SAPP_EVENTTYPE_MOUSE_MOVE);
        e.mouse_x = x;
        e.mouse_y = y;
        try handleEvent(e);
        e.type = c.SAPP_EVENTTYPE_MOUSE_DOWN;
        e.mouse_button = c.SAPP_MOUSEBUTTON_LEFT;
        try handleEvent(e);
        e.type = c.SAPP_EVENTTYPE_MOUSE_UP;
        try handleEvent(e);
        return;
    }
    try app.stderr.interface.print("fac-view: no button reads '{s}'; there are:\n", .{words});
    for (all) |b| try app.stderr.interface.print("  {s}\n", .{b.label});
    return error.NoSuchButton;
}

/// A script's `mouse <from> to <to>`: a left drag from one place to the
/// other through the window's input, as a hand would, each place a map
/// position (`-30,000 / -140,000`), `factory <n>`, the middle of its box,
/// or `line <n> leg <k>`, a spot on that leg's track.
fn scriptMouse(words: []const u8) !void {
    const v = &app.s.view;
    const cut = std.mem.indexOf(u8, words, " to ") orelse return error.Invalid;
    const ends = [_][]const u8{ std.mem.trim(u8, words[0..cut], " "), std.mem.trim(u8, words[cut + 4 ..], " ") };
    var px: [2][2]f64 = undefined;
    for (ends, &px) |text, *p| {
        const point = if (std.mem.startsWith(u8, text, "factory "))
            v.factoryPoint(std.fmt.parseInt(u32, text["factory ".len..], 10) catch return error.Invalid)
        else if (std.mem.startsWith(u8, text, "line ")) blk: {
            var it = std.mem.tokenizeScalar(u8, text, ' ');
            _ = it.next();
            const line = std.fmt.parseInt(u32, it.next() orelse "", 10) catch return error.Invalid;
            if (!std.mem.eql(u8, it.next() orelse "", "leg")) return error.Invalid;
            const leg = std.fmt.parseInt(u32, it.next() orelse "", 10) catch return error.Invalid;
            break :blk v.legPoint(line, leg);
        } else view.map_point.MapPoint.parse(text);
        const at = point orelse {
            try app.stderr.interface.print("fac-view: no place on the map is '{s}'\n", .{text});
            return error.Invalid;
        };
        p.* = v.pixelOf(at) orelse {
            try app.stderr.interface.print("fac-view: '{s}' is behind the camera\n", .{text});
            return error.Invalid;
        };
    }
    var e = scriptEvent(c.SAPP_EVENTTYPE_MOUSE_MOVE);
    e.mouse_x = @floatCast(px[0][0]);
    e.mouse_y = @floatCast(px[0][1]);
    try handleEvent(e);
    e.type = c.SAPP_EVENTTYPE_MOUSE_DOWN;
    e.mouse_button = c.SAPP_MOUSEBUTTON_LEFT;
    try handleEvent(e);
    // In steps, as a hand moves.
    e.type = c.SAPP_EVENTTYPE_MOUSE_MOVE;
    for (1..9) |k| {
        const t: f64 = @as(f64, @floatFromInt(k)) / 8;
        const x: f32 = @floatCast(px[0][0] + (px[1][0] - px[0][0]) * t);
        const y: f32 = @floatCast(px[0][1] + (px[1][1] - px[0][1]) * t);
        e.mouse_dx = x - e.mouse_x;
        e.mouse_dy = y - e.mouse_y;
        e.mouse_x = x;
        e.mouse_y = y;
        try handleEvent(e);
    }
    e.type = c.SAPP_EVENTTYPE_MOUSE_UP;
    e.mouse_dx = 0;
    e.mouse_dy = 0;
    try handleEvent(e);
}

/// An event of this kind, at the mouse's last place, as sokol would give.
fn scriptEvent(kind: c.sapp_event_type) c.sapp_event {
    var e = std.mem.zeroes(c.sapp_event);
    e.type = kind;
    e.mouse_x = app.mouse[0];
    e.mouse_y = app.mouse[1];
    e.window_width = @intCast(app.s.view.width);
    e.window_height = @intCast(app.s.view.height);
    e.framebuffer_width = e.window_width;
    e.framebuffer_height = e.window_height;
    return e;
}
