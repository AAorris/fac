//! fac's command line: arguments, dispatch, and rendering. Every command
//! builds one snapshot and renders it as text or as JSON (ROADMAP.md Q2.2).
//! Results go to stdout and diagnostics to stderr; exit 0 on success, 1 when
//! a query fails, 2 on a usage error (Q2.1).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Rational = @import("../core/rational.zig").Rational;
const catalog = @import("../catalog/catalog.zig");
const docs = @import("../docs/docs.zig");
const mapdata = @import("../mapdata/mapdata.zig");
const resolve = @import("../resolve/resolve.zig");
const map_point = @import("../core/map_point.zig");
const MapPoint = map_point.MapPoint;
const MapNumber = map_point.MapNumber;
const cmToMeters = map_point.cmToMeters;
const state = @import("../state/state.zig");
const plan = @import("../plan/plan.zig");
const balance = @import("../plan/balance.zig");
const space = @import("../space/space.zig");
const floor = @import("../floor/floor.zig");
const ramp = @import("../floor/ramp.zig");
const floor_plan = plan.floor_plan;
const floor_split = plan.floor_split;
const json_out = @import("json.zig");
const view = @import("../view/view.zig");
const session_mod = @import("../session/session.zig");
/// What follows a JSON field's name to name its exact fraction: `per_minute_fraction`.
pub const fraction_suffix = json_out.fraction_suffix;

const Catalog = catalog.Catalog;

pub const version = "0.1.0";

pub const exit_ok: u8 = 0;
pub const exit_failed: u8 = 1;
pub const exit_usage: u8 = 2;

pub const Context = struct {
    /// Holds everything one run allocates; the caller frees it.
    arena: Allocator,
    stdout: *Writer,
    stderr: *Writer,
    /// What fac knows: in the binary, the IR compiled in.
    data: *const catalog.Dataset,
    io: std.Io,
    /// Where a relative `--state` path, and the default log, are found.
    dir: std.Io.Dir,
    /// What `fac map` and `fac design` read lines from, when no script is
    /// given; null reads none.
    stdin: ?*std.Io.Reader = null,
    /// Whether stdin is a person at a terminal: a session asks for lines.
    interactive: bool = false,
    /// For a session, which lives longer than one command.
    gpa: Allocator = std.heap.page_allocator,
};

pub const Error = Writer.Error || Allocator.Error || Rational.Error;

/// Runs fac in this process for a session or fac-view (`view.Fac`): every
/// answer they show is the CLI's own.
pub const InProcess = struct {
    data: *const catalog.Dataset,
    io: std.Io,
    dir: std.Io.Dir,

    /// The runner. `in` must outlive it.
    pub fn fac(in: *const InProcess) view.Fac {
        return .{ .context = in, .runFn = runIn };
    }

    fn runIn(context: *const anyopaque, arena: Allocator, args: []const [:0]const u8, stdout: *Writer, stderr: *Writer) view.Fac.Error!u8 {
        const in: *const InProcess = @ptrCast(@alignCast(context));
        return run(.{ .arena = arena, .stdout = stdout, .stderr = stderr, .data = in.data, .io = in.io, .dir = in.dir }, args) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.WriteFailed => error.WriteFailed,
            else => error.FacFailed,
        };
    }
};

/// Runs one fac command. `args` excludes the program name. Returns the exit
/// code; an error means fac itself failed, such as a closed stdout.
///
/// With `--json` (or `--events`) anywhere in `args`, a failure prints
/// exactly one JSON object on stderr, a `Failure`, in place of the text
/// diagnostic.
pub fn run(ctx: Context, args: []const [:0]const u8) Error!u8 {
    var usage_error: UsageError = undefined;
    const parsed = parse(ctx.arena, args, &usage_error) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Usage => {
            const json = for (args) |arg| {
                if (std.mem.eql(u8, arg, "--json") or std.mem.eql(u8, arg, "--events")) break true;
            } else false;
            const failure: Failure = .{
                .@"error" = .usage,
                .message = try ctx.arena.print("{f}", .{usage_error}),
                .exit_code = exit_usage,
                .candidates = try usage_error.suggestions(ctx.arena),
            };
            return failure.write(ctx.stderr, json);
        },
    };
    switch (parsed.command) {
        .help => return if (parsed.help_topic.len > 0) render(ctx, parsed.json, try TopicHelp.of(ctx.arena, parsed.help_topic)) else render(ctx, parsed.json, HelpSnapshot.value),
        .version => return render(ctx, parsed.json, VersionSnapshot{}),
        else => {},
    }
    // A session answers line by line as it goes, and it and `state commit
    // --design` write their own failures.
    if (!parsed.json or parsed.command == .map or parsed.command == .design or (parsed.command == .state_commit and parsed.design_file != null)) return dispatch(ctx, parsed, null);

    // With --json, every diagnostic is held back; a failure becomes one
    // JSON object: the one the command gave, or its text wrapped. Other
    // text from a failed command is dropped; after a success it follows.
    var held: Writer.Allocating = .init(ctx.arena);
    var given: ?Failure = null;
    var quiet = ctx;
    quiet.stderr = &held.writer;
    const code = dispatch(quiet, parsed, &given) catch |err| switch (err) {
        // Numbers past what fac computes exactly: fac's own failure, which
        // text reports as an internal error, still one JSON object here.
        error.Overflow, error.DivisionByZero => |e| {
            const failure: Failure = .{ .@"error" = .failed, .message = try ctx.arena.print("internal error: {t}", .{e}), .exit_code = exit_failed, .query = if (parsed.query.len > 0) parsed.query else null };
            return failure.write(ctx.stderr, true);
        },
        else => |e| return e,
    };
    if (code == exit_ok) {
        try ctx.stderr.writeAll(held.written());
        return code;
    }
    const failure = given orelse try Failure.wrap(ctx.arena, code, held.written());
    return failure.write(ctx.stderr, true);
}

/// Runs a command other than help and version. Failures that know their
/// shape go to `given` when it is set, and to `ctx.stderr` as text when not.
fn dispatch(ctx: Context, parsed: Parsed, given: ?*?Failure) Error!u8 {
    var data = try Catalog.init(ctx.arena, ctx.data.items, ctx.data.recipes, ctx.data.machines);
    // The default recipe rule reads which purchases unlock a recipe.
    data.schematics = ctx.data.schematics;
    const session: Session = .{ .ctx = ctx, .data = data, .map = ctx.data.map, .json = parsed.json, .given = given };
    return switch (parsed.command) {
        .help, .version => unreachable, // answered above
        .items => session.listItems(),
        .item => session.showItem(parsed.query),
        .recipes => session.listRecipes(parsed),
        .recipe => session.showRecipe(parsed.query),
        .machines => session.listMachines(),
        .machine => session.showMachine(parsed.query),
        .resources => session.listResources(),
        .resource => session.showResource(parsed.query),
        .nodes => session.listNodes(parsed),
        .scout => session.scoutPlaces(parsed),
        .layout_row, .layout_grid, .layout_pair => session.showLayout(parsed),
        .layout_floor => session.showFloor(parsed),
        .plan => session.showPlan(parsed),
        .state_commit => if (parsed.design_file) |path| commitDesign(ctx, parsed, path) else session.logEvent(parsed),
        .state_tier, .state_power, .state_belt, .state_pipe, .state_origin, .state_radius, .state_claim, .state_unlock, .state_built, .state_free, .state_pack, .state_rail, .state_undo => session.logEvent(parsed),
        .map, .design => openSession(ctx, parsed),
        .state_show => session.showState(parsed),
        .state_log => session.listEvents(parsed),
        .world => session.showWorld(parsed),
        .sheet => session.showSheet(parsed),
    };
}

// -------------------------------------------------------------- sessions

/// `fac map` and `fac design`: a session (`src/session/`) that reads lines
/// from the script or stdin, or with `--ui`, fac-view's window.
fn openSession(ctx: Context, parsed: Parsed) Error!u8 {
    if (parsed.ui) return launchView(ctx, parsed);
    // Read the script before the session opens, so one that cannot be read
    // fails before anything is printed or a new design file is made.
    const script: ?[]const u8 = if (parsed.script_file) |path|
        ctx.dir.readFileAlloc(ctx.io, path, ctx.arena, .limited(1 << 20)) catch |err|
            return sessionFailure(ctx, parsed, try ctx.arena.print("cannot read {s}: {t}", .{ path, err }))
    else
        null;
    const in: InProcess = .{ .data = ctx.data, .io = ctx.io, .dir = ctx.dir };
    const options = try sessionOptions(ctx.arena, parsed);
    var why: []const u8 = "";
    var s = session_mod.Session.init(ctx.gpa, ctx.io, ctx.dir, ctx.data, in.fac(), options, ctx.stdout, ctx.arena, &why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WriteFailed => return error.WriteFailed,
        error.Refused => return sessionFailure(ctx, parsed, why),
        else => |e| return sessionFailure(ctx, parsed, try ctx.arena.print("cannot open {s}: {t}", .{ parsed.design_file orelse "the session", e })),
    };
    defer s.deinit();
    const code = runSession(ctx, parsed, &s, script) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WriteFailed => return error.WriteFailed,
        else => |e| return sessionFailure(ctx, parsed, try ctx.arena.print("the session stopped: {t}", .{e})),
    };
    try ctx.stdout.flush();
    return code;
}

fn runSession(ctx: Context, parsed: Parsed, s: *session_mod.Session, script: ?[]const u8) !u8 {
    var record_buffer: [4096]u8 = undefined;
    var record_file: ?std.Io.File = null;
    var record: std.Io.File.Writer = undefined;
    if (parsed.record_file) |path| {
        record_file = try ctx.dir.createFile(ctx.io, path, .{});
        record = record_file.?.writer(ctx.io, &record_buffer);
        // What the recording starts from: replay it with the same command,
        // `--script` in place of `--record`.
        try record.interface.writeAll("# recorded from: fac");
        for (parsed.args) |arg| try session_mod.writeShellWord(&record.interface, arg);
        try record.interface.writeByte('\n');
        s.startRecording(&record.interface);
    }
    defer if (record_file) |file| {
        record.interface.flush() catch {}; // what was recorded is all there is to keep
        file.close(ctx.io);
    };
    if (script) |text| {
        const path = parsed.script_file.?; // script is read from it
        var lines: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| try lines.append(ctx.arena, line);
        s.echo = true;
        const code = try s.runScript(lines.items, path, ctx.stdout, ctx.stderr);
        if (parsed.json) if (s.script_failure) |message| {
            const failure: Failure = .{ .@"error" = .usage, .message = message, .exit_code = code };
            return failure.write(ctx.stderr, true);
        };
        return code;
    }
    if (ctx.stdin) |reader| try s.repl(reader, ctx.stdout, ctx.interactive and !parsed.json);
    return exit_ok;
}

/// What a session's command line asks for, as `src/session/` takes it.
fn sessionOptions(arena: Allocator, parsed: Parsed) Allocator.Error!session_mod.Options {
    const Command_ = view.command.Command;
    var decisions: std.ArrayList(Command_) = .empty;
    if (parsed.command == .design) {
        if (parsed.goal_words.len > 0) {
            var words: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeScalar(u8, parsed.goal_words, ' ');
            while (it.next()) |word| try words.append(arena, word);
            try decisions.append(arena, .{ .goal = words.items });
        }
        for (parsed.passes) |item| try decisions.append(arena, .{ .pass = item });
        for (parsed.imports) |item| try decisions.append(arena, .{ .import = item });
        for (parsed.byproducts) |pick| {
            var buffer: [32]u8 = undefined;
            const handling = pick.handling.text(&buffer);
            try decisions.append(arena, if (std.mem.eql(u8, handling, "export")) .{ .@"export" = pick.item } else .{ .byproduct = try arena.print("{s}={s}", .{ pick.item, handling }) });
        }
        if (parsed.in) |text| try decisions.append(arena, .{ .in = view.command.parseSide(text).? }); // checked in parse
        if (parsed.out) |text| try decisions.append(arena, .{ .out = view.command.parseSide(text).? });
    }
    return .{
        .kind = if (parsed.command == .design) .design else .map,
        .design_path = parsed.design_file,
        .decisions = decisions.items,
        .state_path = parsed.state_file,
        .script_path = parsed.script_file,
        .record_path = parsed.record_file,
        .json = parsed.json,
        .ui = parsed.ui,
    };
}

/// For fac-view: reads `map` or `design` arguments as fac does. Null, with
/// `message` set, on a usage error or another command.
pub fn parseSession(arena: Allocator, args: []const [:0]const u8, message: *[]const u8) Allocator.Error!?session_mod.Options {
    var usage_error: UsageError = undefined;
    const parsed = parse(arena, args, &usage_error) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Usage => {
            message.* = try arena.print("{f}", .{usage_error});
            return null;
        },
    };
    if (parsed.command != .map and parsed.command != .design) {
        message.* = "fac-view opens a session: map, or design <file> [<item> <rate> ...]";
        return null;
    }
    return try sessionOptions(arena, parsed);
}

fn sessionFailure(ctx: Context, parsed: Parsed, message: []const u8) Error!u8 {
    const failure: Failure = .{ .@"error" = .failed, .message = message, .exit_code = exit_failed };
    return failure.write(ctx.stderr, parsed.json);
}

/// `--ui`: runs fac-view, found beside fac or on PATH, with the same
/// arguments, and answers with its exit code. fac itself draws nothing.
fn launchView(ctx: Context, parsed: Parsed) Error!u8 {
    const name = if (builtin.os.tag == .windows) "fac-view.exe" else "fac-view";
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(ctx.arena, name);
    for (parsed.args) |arg| try argv.append(ctx.arena, arg);
    try ctx.stdout.flush();
    try ctx.stderr.flush();
    var candidates: std.ArrayList([]const u8) = .empty;
    if (std.process.executableDirPathAlloc(ctx.io, ctx.arena)) |dir| {
        try candidates.append(ctx.arena, try std.Io.Dir.path.join(ctx.arena, &.{ dir, name }));
    } else |_| {} // with no path of its own, fac looks on PATH only
    try candidates.append(ctx.arena, name);
    for (candidates.items) |exe| {
        argv.items[0] = exe;
        var child = std.process.spawn(ctx.io, .{ .argv = argv.items }) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied, error.InvalidExe => continue,
            else => |e| return sessionFailure(ctx, parsed, try ctx.arena.print("cannot start {s}: {t}", .{ exe, e })),
        };
        const term = child.wait(ctx.io) catch |err| return sessionFailure(ctx, parsed, try ctx.arena.print("lost fac-view: {t}", .{err}));
        return switch (term) {
            .exited => |code| code,
            else => exit_failed,
        };
    }
    return sessionFailure(ctx, parsed, "fac-view not found beside fac or on PATH: build it in view/ ('cd view' then 'zig build'), which puts fac and fac-view side by side in view/zig-out/bin");
}

/// `fac state commit --design <file>`: `state commit` with the design's
/// goals and choices. A design placed elsewhere than your origin is a
/// failure: one command logs one event, and the place names the factory.
fn commitDesign(ctx: Context, parsed: Parsed, path: []const u8) Error!u8 {
    const text = ctx.dir.readFileAlloc(ctx.io, path, ctx.arena, .limited(1 << 20)) catch |err|
        return sessionFailure(ctx, parsed, try ctx.arena.print("cannot read {s}: {t}", .{ path, err }));
    var bad: usize = 0;
    const log = session_mod.design.parseFile(ctx.arena, text, &bad) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadLine, error.NothingToUndo => |e| return sessionFailure(ctx, parsed, try ctx.arena.print("{s}; fix it and commit again", .{try session_mod.design.problem(ctx.arena, path, text, e, bad)})),
    };
    const d = session_mod.design.replay(ctx.arena, log) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NothingToUndo => unreachable, // parseFile checked the undos
    };
    if (d.goal.len == 0) return sessionFailure(ctx, parsed, try ctx.arena.print("nothing to commit: {s} has no goal yet", .{path}));
    var words: std.ArrayList([:0]const u8) = .empty;
    if (parsed.state_file) |file| try words.appendSlice(ctx.arena, &.{ "--state", try ctx.arena.dupeSentinel(u8, file, 0) });
    if (d.place) |place| {
        // The state's origin, as `state show --json` gives it.
        var show_out: Writer.Allocating = .init(ctx.arena);
        var show_err: Writer.Allocating = .init(ctx.arena);
        var show_args: std.ArrayList([:0]const u8) = .empty;
        try show_args.appendSlice(ctx.arena, &.{ "state", "show", "--json" });
        try show_args.appendSlice(ctx.arena, words.items);
        var quiet = ctx;
        quiet.stdout = &show_out.writer;
        quiet.stderr = &show_err.writer;
        if (try run(quiet, show_args.items) != exit_ok) {
            try ctx.stderr.writeAll(show_err.written());
            return exit_failed;
        }
        const Shown = struct { origin: ?struct { x: i32, y: i32 } = null };
        const shown = std.json.parseFromSliceLeaky(Shown, ctx.arena, show_out.written(), .{ .ignore_unknown_fields = true }) catch Shown{};
        const here = if (shown.origin) |o| MapPoint{ .x = o.x, .y = o.y } else null;
        if (here == null or here.?.x != place.x or here.?.y != place.y) {
            return sessionFailure(ctx, parsed, try ctx.arena.print("{s} places the factory at {f}, but your origin is {s}: log it first with fac state origin \"{f}\", as a place names its factory, then commit", .{
                path, place, if (here) |h| try ctx.arena.print("{f}", .{h}) else "not set", place,
            }));
        }
    }
    var args: std.ArrayList([:0]const u8) = .empty;
    try args.appendSlice(ctx.arena, &.{ "state", "commit" });
    for (try d.args(ctx.arena)) |word| try args.append(ctx.arena, try ctx.arena.dupeSentinel(u8, word, 0));
    try args.appendSlice(ctx.arena, words.items);
    if (parsed.json) try args.append(ctx.arena, "--json");
    return run(ctx, args.items);
}

// ------------------------------------------------------------- arguments

/// A command's words on the command line are its tag split at `_`:
/// `state_tier` is `fac state tier`.
const Command = enum {
    help,
    version,
    plan,
    items,
    item,
    recipes,
    recipe,
    machines,
    machine,
    resources,
    resource,
    nodes,
    scout,
    layout_row,
    layout_grid,
    layout_pair,
    layout_floor,
    state_tier,
    state_power,
    state_belt,
    state_pipe,
    state_origin,
    state_radius,
    state_claim,
    state_unlock,
    state_commit,
    state_built,
    state_free,
    state_pack,
    state_rail,
    state_undo,
    state_show,
    state_log,
    world,
    sheet,
    map,
    design,

    /// The kind of event a `state` command logs, if it logs one.
    fn eventKind(command: Command) ?state.Kind {
        return switch (command) {
            inline .state_tier, .state_power, .state_belt, .state_pipe, .state_origin, .state_radius, .state_claim, .state_unlock, .state_commit, .state_built, .state_free, .state_pack, .state_rail, .state_undo => |tag| @field(state.Kind, @tagName(tag)["state_".len..]),
            else => null,
        };
    }
};

const Flag = enum {
    json,
    machine,
    produces,
    consumes,
    alternate,
    resource,
    near,
    within,
    origin,
    toward,
    state,
    at,
    part,
    pitch,
    yaw,
    aisle,
    floors,
    in,
    out,
    @"export",
    byproduct,
    pass,
    import,
    pack,
    fill,
    fold,
    split,
    use,
    design,
    ui,
    script,
    record,
    events,

    fn takesValue(flag: Flag) bool {
        return switch (flag) {
            .machine, .produces, .consumes, .resource, .near, .within, .origin, .toward, .state, .at, .part, .pitch, .yaw, .aisle, .floors, .in, .out, .@"export", .byproduct, .pass, .import, .pack, .fill, .fold, .use, .design, .script, .record => true,
            .json, .alternate, .ui, .events, .split => false,
        };
    }

    fn name(flag: Flag) []const u8 {
        return switch (flag) {
            inline else => |tag| "--" ++ @tagName(tag),
        };
    }

    /// What the flag's value looks like in help, or null for a switch.
    fn placeholder(flag: Flag) ?[]const u8 {
        return switch (flag) {
            .json, .alternate, .ui, .events, .split => null,
            .design, .script, .record => "<file>",
            .machine, .produces, .consumes, .resource => "<name or key>",
            .near, .origin => "\"<x> / <y>\"",
            .toward => "\"<x> / <y>\"|best",
            .within => "<meters>",
            .state => "<path>",
            .at => "<n>",
            .part => "<id>",
            .pitch, .aisle => "<meters>",
            .yaw => "<0|90|180|270>",
            .floors => "<n>",
            .in, .out => "<north|east|south|west>",
            .@"export" => "<item>",
            .byproduct => "<item>=<recycle|export|store|sink, joined by +>",
            .pass => "<raw item>",
            .import => "<item>",
            .pack => "<columns|anneal|spring|spine>",
            .fill => "<percent>",
            .fold => "<machines|auto>",
            .use => "<alternate recipe>",
        };
    }

    /// What the flag does. Help prefixes it with the command when only one
    /// command takes the flag.
    fn help(flag: Flag) []const u8 {
        return switch (flag) {
            .json => "Print JSON instead of text",
            .events => "print the search as it goes, one JSON line an event: each place tried, its line, and the candidates that join and leave the front",
            .machine => "only those made in this machine",
            .produces => "only those that output this item",
            .consumes => "only those that take this item",
            .alternate => "only alternate recipes",
            .resource => "only nodes of this resource",
            .near => "only nodes near this map position, nearest first; for scout, only places near it",
            .within => "the radius for --near (default 300)",
            .origin => "plan as if your origin were this map position, logging nothing: the nodes in reach and the factory are those of that place; for state pack, the place of the factory to pack",
            .toward => "run the factory's transport line from your origin toward this map position: nodes are in reach within your radius of the line, not of the origin alone, and among nodes alike the nearest the line go first; best lets fac pick the line that covers the plan with the least line and spurs. state commit and state built keep it with the factory, and its later plans use it; plan and layout floor log nothing",
            .state => "the log to use (default " ++ default_state_path ++ ")",
            .at => "replay only the first n events",
            .part => "log only this part of the plan, with all it needs, by its id in 'fac plan'; repeat for more",
            .pitch => "how far apart machines stand along a row (default the least that fits, in whole meters)",
            .yaw => "which way every machine turns, in degrees (default 0)",
            .aisle => "the clear floor between the two rows (default 4)",
            .floors => "stack the layout this many floors high (default 1)",
            .in => "the side where what the floor needs comes in (default west)",
            .out => "the side where what the floor makes leaves (default east)",
            .@"export" => "let this item's byproducts leave the factory, and make what the plan uses of it fresh; the same as --byproduct <item>=export; repeat for more",
            .byproduct => "where this byproduct goes, one or more of recycle, export, store and sink joined by + (default recycle): with recycle, the plan uses it and the rest take the overflow; without, it leaves, the first first and the rest as overflow; repeat for more",
            .pass => "run every extractor of this raw item at full clock and pass what the plan does not use out the output side; repeat for more",
            .import => "take this item in, made elsewhere, rather than make it here: what the plan uses of it comes in on the input side, and 'fac world' shows it short until another factory makes it; repeat for more",
            .pack => "how blocks are placed: in columns by depth (default), packed by annealing as chip floorplanners do, pulled together by springs along belts and spread out, or on one grid either side of a bus spine, with belts that cross ramped a level over one another. state commit and state built keep it with the factory, and its later floors use it; for world, the packing of factories that keep none",
            .fill => "with --pack anneal or spring, the fill to aim at: the percent of the floor blocks cover, from 10 to 90 (default: try 80 down to 30 and keep the lowest score)",
            .fold => "fold each block's machines into rows side by side, each row with its own manifolds: at most this many machines a row, or auto for the rows that make each block squarest (default: one row)",
            .split => "split the floor in two or more: each step that makes more items than it takes (Screws from Iron Rod) stands on a local floor by what uses its output, so only the compact item travels between floors; the rest is the main floor",
            .use => "make what this alternate recipe makes with it, in place of the default, in this plan only (nothing is logged); repeat for more",
            .design => "commit what this design file says, in place of goals and flags (see 'design')",
            .ui => "open the session in fac-view's window too: what you do there is typed here as commands",
            .script => "run these commands, one a line, then end (with --ui, the window stays open)",
            .record => "write each command done to this file, the camera as where it ended: a script that replays the session",
        };
    }
};

/// Each command's surface, in help order. Help (text and JSON), parsing,
/// and the golden tests all follow this table (Q2.3).
const Spec = struct {
    command: Command,
    usage: []const u8,
    summary: []const u8,
    takes_query: bool = false,
    /// What the query is, for the message when it is missing.
    operand: []const u8 = "a name or key",
    flags: []const Flag = &.{},
    /// One whole command line that works, for `fac help --json`.
    example: ?[]const u8 = null,
};

const specs = [_]Spec{
    .{ .command = .plan, .usage = "plan <item> <rate|max> ...", .summary = "Plan making items, each at a rate per minute, under your state", .takes_query = true, .operand = "an item and a rate per minute or max, such as 'heavy modular frame 1', or several items and rates, such as 'rip 5 rotor 4'", .flags = &.{ .json, .state, .origin, .toward, .@"export", .byproduct, .pass, .import }, .example = "fac plan heavy modular frame 1 --state example.state --json" },
    .{ .command = .items, .usage = "items", .summary = "List every item", .flags = &.{.json}, .example = "fac items --json" },
    .{ .command = .item, .usage = "item <name or key>", .summary = "Describe an item and the recipes that make and use it", .takes_query = true, .flags = &.{.json}, .example = "fac item heavy modular frame --json" },
    .{ .command = .recipes, .usage = "recipes", .summary = "List production recipes", .flags = &.{ .json, .machine, .produces, .consumes, .alternate }, .example = "fac recipes --produces computer --json" },
    .{ .command = .recipe, .usage = "recipe <name or key>", .summary = "Describe a recipe and its rates", .takes_query = true, .flags = &.{.json}, .example = "fac recipe Recipe_Computer_C --json" },
    .{ .command = .machines, .usage = "machines", .summary = "List manufacturers and extractors, with power, size, and the tier that unlocks each", .flags = &.{.json}, .example = "fac machines --json" },
    .{ .command = .machine, .usage = "machine <name or key>", .summary = "Describe a machine: power, size, the milestone that unlocks it, and what it makes or extracts", .takes_query = true, .flags = &.{.json}, .example = "fac machine manufacturer --json" },
    .{ .command = .resources, .usage = "resources", .summary = "List raw resources, their map nodes, and map limits", .flags = &.{.json}, .example = "fac resources --json" },
    .{ .command = .resource, .usage = "resource <name or key>", .summary = "Describe a raw resource: nodes by purity, extraction", .takes_query = true, .flags = &.{.json}, .example = "fac resource iron ore --json" },
    .{ .command = .scout, .usage = "scout <item> <rate> ...", .summary = "Find places to stand a factory so one transport line collects what it needs: the candidates no other beats on line and spurs, stations, longest spur, and nearness to your factories, under your radius (300 m when the state sets none)", .takes_query = true, .operand = "an item and a rate per minute, such as 'heavy modular frame 1', or several items and rates", .flags = &.{ .json, .events, .state, .near, .within }, .example = "fac scout heavy modular frame 1 --near \"-113,216 / -44,145\" --within 1000 --json" },
    .{ .command = .nodes, .usage = "nodes", .summary = "List map nodes and wells with their positions", .flags = &.{ .json, .resource, .near, .within }, .example = "fac nodes --resource \"iron ore\" --near \"-104,000 / -203,000\" --within 500 --json" },
    .{ .command = .layout_row, .usage = "layout row <machine> <n>", .summary = "Lay out n machines in a row at their real size: the floor they take, and any overlaps", .takes_query = true, .operand = layout_operand, .flags = &.{ .json, .pitch, .yaw, .floors }, .example = "fac layout row constructor 8 --json" },
    .{ .command = .layout_grid, .usage = "layout grid <machine> <n> <rows>", .summary = "Lay out rows of n machines side by side, each row as 'layout row' sets it", .takes_query = true, .operand = layout_grid_operand, .flags = &.{ .json, .pitch, .yaw, .floors }, .example = "fac layout grid smelter 4 3 --json" },
    .{ .command = .layout_pair, .usage = "layout pair <machine> <n>", .summary = "Lay out two rows of n machines facing each other across an aisle", .takes_query = true, .operand = layout_operand, .flags = &.{ .json, .pitch, .yaw, .aisle, .floors }, .example = "fac layout pair assembler 6 --aisle 4 --json" },
    .{ .command = .layout_floor, .usage = "layout floor <item> <rate|max> ...", .summary = "Lay out a plan as a floor plan: a block of machines a step, belts between them like a circuit's traces, inputs and outputs on the sides you pick", .takes_query = true, .operand = "an item and a rate per minute or max, such as 'heavy modular frame 1', or several items and rates, such as 'rip 5 rotor 4'", .flags = &.{ .json, .state, .origin, .toward, .in, .out, .@"export", .byproduct, .pass, .import, .pack, .fill, .fold, .split, .use }, .example = "fac layout floor heavy modular frame 1 --in south --out north --json" },
    .{ .command = .state_tier, .usage = "state tier <0-9>", .summary = "Log the highest milestone tier you have unlocked", .takes_query = true, .operand = state.expected(.tier), .flags = &.{ .json, .state }, .example = "fac state tier 3 --state example.state --json" },
    .{ .command = .state_power, .usage = "state power <MW>", .summary = "Log your power budget", .takes_query = true, .operand = state.expected(.power), .flags = &.{ .json, .state }, .example = "fac state power 300 --state example.state --json" },
    .{ .command = .state_belt, .usage = "state belt <Mk>", .summary = "Log the fastest conveyor belt you have unlocked", .takes_query = true, .operand = state.expected(.belt), .flags = &.{ .json, .state }, .example = "fac state belt 2 --state example.state --json" },
    .{ .command = .state_pipe, .usage = "state pipe <Mk>", .summary = "Log the fastest pipeline you have unlocked", .takes_query = true, .operand = state.expected(.pipe), .flags = &.{ .json, .state }, .example = "fac state pipe 1 --state example.state --json" },
    .{ .command = .state_origin, .usage = "state origin \"<x> / <y>\"", .summary = "Log where you build, as the map shows it: a new place starts a new factory", .takes_query = true, .operand = state.expected(.origin), .flags = &.{ .json, .state }, .example = "fac state origin \"-104,000 / -203,000\" --state example.state --json" },
    .{ .command = .state_radius, .usage = "state radius <meters>", .summary = "Log how far from the origin nodes are in reach", .takes_query = true, .operand = state.expected(.radius), .flags = &.{ .json, .state }, .example = "fac state radius 500 --state example.state --json" },
    .{ .command = .state_claim, .usage = "state claim <node id>", .summary = "Log a map node you use, by its id in 'fac nodes'", .takes_query = true, .operand = state.expected(.claim), .flags = &.{ .json, .state }, .example = "fac state claim BP_ResourceNode632 --state example.state --json" },
    .{ .command = .state_unlock, .usage = "state unlock <name or key>", .summary = "Log an alternate recipe you have unlocked", .takes_query = true, .operand = state.expected(.unlock), .flags = &.{ .json, .state }, .example = "fac state unlock pure iron ingot --state example.state --json" },
    .{ .command = .state_commit, .usage = "state commit <item> <rate>", .summary = "Log the plan you will build next, at your origin: its power and nodes are held for it, and its byproduct picks, passes, and sides are kept", .takes_query = true, .operand = state.expected(.commit), .flags = &.{ .json, .state, .toward, .@"export", .byproduct, .pass, .import, .in, .out, .pack, .design }, .example = "fac state commit rip 5 --state example.state --json" },
    .{ .command = .state_built, .usage = "state built [<item> <rate>]", .summary = "Log a line you built at your origin, or a part of it, as planned: its power and nodes are spent; with no goals, the plan you committed last here, else last anywhere", .takes_query = true, .operand = state.expected(.built), .flags = &.{ .json, .state, .toward, .part, .@"export", .byproduct, .pass, .import, .in, .out, .pack }, .example = "fac state built rip 5 --part screws --state example.state --json" },
    .{ .command = .state_free, .usage = "state free <item> <rate>", .summary = "Log that what a factory you built makes now feeds other factories: a later plan of another factory takes it first", .takes_query = true, .operand = state.expected(.free), .flags = &.{ .json, .state }, .example = "fac state free screws 60 --state example.state --json" },
    .{ .command = .state_pack, .usage = "state pack <packing> [<item> <rate>]", .summary = "Log how a factory's floor is laid out from now on, as --pack names the placers: its lines and its next plans keep it, and 'fac world' lays it out so; with no goals, the factory you committed last at your origin, else the one you built last there", .takes_query = true, .operand = state.expected(.pack), .flags = &.{ .json, .state, .origin }, .example = "fac state pack anneal rip 5 --state example.state --json" },
    .{ .command = .state_rail, .usage = "state rail \"<line>; stop <n>; stop <n> ...\"", .summary = "Log a train line between factories, as you draw it in fac-view: its stops by their numbers in 'fac world', and its trains, the points its legs run through, and what each car does at each stop, parts split by ';'; it takes the place of the line of its number, and a line with no stops takes it off (docs/lines.md)", .takes_query = true, .operand = state.expected(.rail), .flags = &.{ .json, .state }, .example = "fac state rail 1 --state example.state --json" },
    .{ .command = .state_undo, .usage = "state undo", .summary = "Log an undo of the latest event still in effect", .flags = &.{ .json, .state }, .example = "fac state undo --state example.state --json" },
    .{ .command = .state_show, .usage = "state show", .summary = "Replay the log and show your state, built and committed parts by factory", .flags = &.{ .json, .state, .at }, .example = "fac state show --state example.state --json" },
    .{ .command = .state_log, .usage = "state log", .summary = "List the log's events, numbered, with their undos", .flags = &.{ .json, .state }, .example = "fac state log --state example.state --json" },
    .{ .command = .world, .usage = "world", .summary = "Show every factory in your state as fac lays it out: its place, its floor, its transport line, what it makes, and whether it is built or committed", .flags = &.{ .json, .state, .pack }, .example = "fac world --state example.state --json" },
    .{ .command = .sheet, .usage = "sheet [<factory>]", .summary = "Print a factory's build sheet: what to bring and what to place in the game, in the order to build it, as a Markdown checklist (fac sheet 1 > sheet.md keeps it); with no number, the latest factory not built in full, else the last", .takes_query = true, .operand = "a factory's number in 'fac world', such as 1", .flags = &.{ .json, .state, .pack }, .example = "fac sheet 1 --state example.state --json" },
    .{ .command = .map, .usage = "map", .summary = "Open a session on the map: one command a line sets your origin and radius, shows the nodes in reach, and saves them to your state; 'help' in it lists the commands, and --ui opens fac-view's window on it, the map in 3D", .flags = &.{ .json, .state, .ui, .script, .record }, .example = "fac map --state example.state --json" },
    .{ .command = .design, .usage = "design <file> [<item> <rate> ...]", .summary = "Open a design session: its decisions (goals, passes, picks, sides, place) are kept in the file as a log, its floor laid out after each, and 'commit' logs it to your state; --ui opens fac-view's window on it, the map and its floor in 3D", .takes_query = true, .operand = "a design file, then any goals, such as 'rip.design rip 5'", .flags = &.{ .json, .state, .ui, .script, .record, .@"export", .byproduct, .pass, .import, .in, .out }, .example = "fac design example.design rip 5 --pass \"iron ore\" --state example.state --json" },
    .{ .command = .help, .usage = "help [<command>]", .summary = "Show this help, or one command's or group's, such as 'fac help map' or 'fac help state'", .takes_query = true, .operand = "a command or group, such as 'map' or 'state'", .flags = &.{.json}, .example = "fac help map --json" },
    .{ .command = .version, .usage = "version", .summary = "Show fac's version", .flags = &.{.json}, .example = "fac version --json" },
};

/// The commands that take `flag`, in help order.
fn commandsTaking(comptime flag: Flag) []const Command {
    comptime {
        var list: []const Command = &.{};
        for (specs) |spec| {
            if (std.mem.findScalar(Flag, spec.flags, flag) != null) list = list ++ .{spec.command};
        }
        return list;
    }
}

/// A flag as help shows it: `--near "<x> / <y>"`.
fn flagLabel(comptime flag: Flag) []const u8 {
    return if (flag.placeholder()) |value| flag.name() ++ " " ++ value else flag.name();
}

/// A flag's help line: its help, after the names of the commands that take
/// it unless every command does. A group, such as `state`, whose every
/// command takes it is named once, as `state`.
fn flagLine(comptime flag: Flag) []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        const commands = commandsTaking(flag);
        if (commands.len == specs.len) return flag.help();
        var line: []const u8 = "";
        var listed: []const []const u8 = &.{};
        for (commands) |command| {
            const name = if (groupOf(command)) |group| named: {
                for (specs) |spec| {
                    const other = groupOf(spec.command) orelse continue;
                    if (std.mem.eql(u8, other, group) and std.mem.findScalar(Command, commands, spec.command) == null) break :named commandName(command);
                }
                break :named group;
            } else commandName(command);
            const seen = for (listed) |done| {
                if (std.mem.eql(u8, done, name)) break true;
            } else false;
            if (seen) continue;
            line = line ++ (if (listed.len > 0) ", " else "") ++ name;
            listed = listed ++ .{name};
        }
        return line ++ ": " ++ flag.help();
    }
}

/// The group a command belongs to, its first word when it has several:
/// `state` for `state_tier`, null for `plan`.
fn groupOf(comptime command: Command) ?[]const u8 {
    comptime {
        const parts = std.mem.cutScalar(u8, @tagName(command), '_') orelse return null;
        var members = 0;
        for (specs) |spec| {
            const other = std.mem.cutScalar(u8, @tagName(spec.command), '_') orelse continue;
            if (std.mem.eql(u8, other[0], parts[0])) members += 1;
        }
        return if (members > 1) parts[0] else null;
    }
}

/// A command as typed: `state tier` for `state_tier`.
fn commandName(comptime command: Command) []const u8 {
    comptime {
        var name = @tagName(command)[0..].*;
        std.mem.replaceScalar(u8, &name, '_', ' ');
        const final = name;
        return &final;
    }
}

const usage_line = "fac <command> [<name or key>] [flags]";

const help_notes =
    \\Names match loosely: "iron plate", "Iron-Plate", and "IronPlate" all find
    \\Iron Plate, and when no name matches, initials do: "hmf" finds Heavy
    \\Modular Frame. Rates are per machine at 100% clock speed, per minute. Fluids
    \\are in cubic meters (m3). 'plan' takes several goals at once, each an item
    \\and its rate: 'fac plan rip 5 rotor 4' makes both in one plan, what they
    \\share made once. Your state is an event log: a text file, fac.state
    \\in the current directory unless --state names another. Each 'state' command
    \\that changes something appends one line; 'state show' replays them in order.
    \\'state built rip 5' logs a line you built, as fac plans it now: later plans
    \\count its power and nodes as spent, and never use what it makes. The loop is
    \\move, plan, commit, build: 'state commit hmf 1' logs the plan you will build
    \\next, which holds its power and nodes from other plans, and 'state built'
    \\alone marks it built. A factory is a place and goals: lines record the origin
    \\they were planned at, so after 'state origin' to a new place, 'plan rip 5'
    \\plans a new factory there; go back to a place to build more of its factory.
    \\'layout row constructor 8' lays machines out at their real size, in meters
    \\from the layout's middle, x along the row and z up: the floor it takes, the
    \\8 m foundations under it, and whether any machines overlap.
;

/// Where text help starts each summary: two spaces past the longest usage
/// or flag, and no nearer than the 29 columns help has always used.
const help_column = blk: {
    var width: usize = 27;
    for (specs) |spec| width = @max(width, spec.usage.len);
    for (std.enums.values(Flag)) |flag| width = @max(width, flagLabel(flag).len);
    break :blk width + 2;
};

const help_text = blk: {
    @setEvalBranchQuota(1_000_000);
    var text: []const u8 = "fac: an exact planner for Satisfactory factories\n\nUsage: " ++ usage_line ++ "\n\nCommands:\n";
    for (specs) |spec| text = text ++ std.fmt.comptimePrint("  {[0]s: <[1]}{[2]s}\n", .{ spec.usage, help_column, spec.summary });
    text = text ++ "\nFlags:\n";
    for (std.enums.values(Flag)) |flag| text = text ++ std.fmt.comptimePrint("  {[0]s: <[1]}{[2]s}\n", .{ flagLabel(flag), help_column, flagLine(flag) });
    text = text ++ "\n" ++ help_notes ++ "\n" ++
        \\
        \\For agents: 'fac help --json' describes every command and flag as JSON.
        \\
    ;
    break :blk text;
};

/// `fac help --json`: the same table as the text help, for programs.
const HelpSnapshot = struct {
    name: []const u8 = "fac",
    version: []const u8 = version,
    usage: []const u8 = usage_line,
    commands: []const CommandHelp,
    flags: []const FlagHelp,
    exit_codes: []const ExitCodeHelp = &.{
        .{ .code = exit_ok, .meaning = "success: the result is on stdout" },
        .{ .code = exit_failed, .meaning = "the query failed (not found, ambiguous, the wrong kind of thing, a plan that does not fit, machines in a layout that overlap, or a state log that cannot be read or changed as asked); why is on stderr" },
        .{ .code = exit_usage, .meaning = "usage error: the arguments are wrong; why is on stderr" },
    },
    notes: []const u8,
    /// How numbers read under `--json` (`json.zig`).
    numbers: []const u8 = "Every number is exact in fac. In JSON it prints as a decimal rounded to 6 places, " ++
        "and a field x that holds one is followed by x" ++ fraction_suffix ++ ", the same value exactly as a string in lowest terms: " ++
        "\"10/3\", \"-3/2\", or \"20\"; null when x is null. Compute with the fractions, not the rounded decimals. " ++
        "Counts that are whole by nature (machines, count, events) and positions and sizes in centimeters are plain integers with no fraction.",
    /// How a failure reads under `--json`.
    errors: []const u8 = blk: {
        var reasons: []const u8 = "";
        for (std.meta.fieldNames(Failure.Reason), 0..) |reason, index| reasons = reasons ++ (if (index > 0) ", " else "") ++ reason;
        break :blk "With --json, a failure prints nothing on stdout and one JSON object on stderr: " ++
            "{error, message, exit_code, query, candidates}. error is one of " ++ reasons ++
            ". candidates are {key, name} objects: the nearest names when not_found, every match when ambiguous " ++
            "(pick one by key), the nearest commands or flags when usage, the one thing found when not_raw or not_alternate. " ++
            "infeasible (a plan that does not fit your state) adds limits, the binding ones; suggestions, what makes it fit; and plan, the whole plan. " ++
            "From 'state built', infeasible adds limits only: the line does not fit, so nothing was logged. " ++
            "overlap (machines in a layout overlap) adds layout, the whole layout with the overlapping pairs.";
    },

    fn text(_: HelpSnapshot, out: *Output) Error!void {
        try out.w.writeAll(help_text);
    }

    const CommandHelp = struct {
        name: []const u8,
        usage: []const u8,
        summary: []const u8,
        /// The positional words a command reads as one name or key, or null.
        query: ?[]const u8,
        flags: []const []const u8,
        example: ?[]const u8,
    };

    const FlagHelp = struct {
        name: []const u8,
        /// What the value looks like, or null for a switch.
        value: ?[]const u8,
        help: []const u8,
        commands: []const []const u8,
    };

    const ExitCodeHelp = struct { code: u8, meaning: []const u8 };

    const value: HelpSnapshot = blk: {
        @setEvalBranchQuota(50000);
        var commands: []const CommandHelp = &.{};
        for (specs) |spec| {
            var flags: []const []const u8 = &.{};
            for (spec.flags) |flag| flags = flags ++ .{flag.name()};
            commands = commands ++ .{CommandHelp{
                .name = commandName(spec.command),
                .usage = spec.usage,
                .summary = spec.summary,
                // The usage after the command's name: `<name or key>`.
                // The usage after the command's name, without shell quotes:
                // `<name or key>`, `<x> / <y>`.
                .query = if (spec.takes_query) std.mem.trim(u8, spec.usage[commandName(spec.command).len + 1 ..], "\"") else null,
                .flags = flags,
                .example = spec.example,
            }};
        }
        var flags: []const FlagHelp = &.{};
        for (std.enums.values(Flag)) |flag| {
            var names: []const []const u8 = &.{};
            for (commandsTaking(flag)) |command| names = names ++ .{commandName(command)};
            flags = flags ++ .{FlagHelp{ .name = flag.name(), .value = flag.placeholder(), .help = flag.help(), .commands = names }};
        }
        var notes: [help_notes.len]u8 = help_notes.*;
        std.mem.replaceScalar(u8, &notes, '\n', ' ');
        const final = notes;
        break :blk .{ .commands = commands, .flags = flags, .notes = &final };
    };
};

/// `fac help <topic>`: one command, or a group's, with the flags they take
/// and, for a session, how its window works. Its JSON entries are those
/// of `fac help --json`.
const TopicHelp = struct {
    commands: []const HelpSnapshot.CommandHelp,
    flags: []const HelpSnapshot.FlagHelp,
    /// What more there is to know: for `map` and `design`, the window.
    notes: ?[]const u8,

    fn of(arena: Allocator, topic: []const Spec) Allocator.Error!TopicHelp {
        var commands: std.ArrayList(HelpSnapshot.CommandHelp) = .empty;
        var notes: std.ArrayList(u8) = .empty;
        for (HelpSnapshot.value.commands) |entry| {
            for (topic) |spec| {
                if (!std.mem.eql(u8, entry.name, nameOf(spec.command))) continue;
                try commands.append(arena, entry);
                const note = window_notes.get(spec.command) orelse break;
                if (notes.items.len > 0) try notes.append(arena, ' ');
                try notes.appendSlice(arena, note);
                break;
            }
        }
        var flags: std.ArrayList(HelpSnapshot.FlagHelp) = .empty;
        for (HelpSnapshot.value.flags) |flag| {
            var taken = false;
            for (flag.commands) |name| {
                for (commands.items) |command| taken = taken or std.mem.eql(u8, name, command.name);
            }
            if (taken) try flags.append(arena, flag);
        }
        return .{ .commands = commands.items, .flags = flags.items, .notes = if (notes.items.len > 0) notes.items else null };
    }

    /// `commandName` for a command known only at run time.
    fn nameOf(command: Command) []const u8 {
        for (specs, topic_names) |spec, names| {
            if (spec.command == command) return names[0];
        }
        return @tagName(command);
    }

    /// One line of a list: `label` after two spaces, then `help` at
    /// `column`, or under it when `label` leaves less than two spaces.
    fn listLine(w: *Writer, label: []const u8, column: usize, help: []const u8) Writer.Error!void {
        if (label.len + 4 > column) return w.print("  {s}\n  {[2]s: <[3]}{[1]s}\n", .{ label, help, "", column - 2 });
        try w.print("  {[0]s: <[1]}{[2]s}\n", .{ label, column - 2, help });
    }

    fn text(t: TopicHelp, out: *Output) Error!void {
        const w = out.w;
        var column: usize = 0;
        for (t.commands) |command| column = @max(column, command.usage.len);
        for (t.flags) |flag| column = @max(column, flag.name.len + if (flag.value) |value| value.len + 1 else 0);
        // A label past 30 columns takes its own line, its help under it.
        column = @as(usize, @min(column, 30)) + 4;
        if (t.commands.len == 1) {
            try w.print("Usage: fac {s}{s}\n\n{s}.\n", .{ t.commands[0].usage, if (t.flags.len > 0) " [flags]" else "", t.commands[0].summary });
        } else {
            try w.writeAll("Commands:\n");
            for (t.commands) |command| try listLine(w, command.usage, column, command.summary);
        }
        if (t.flags.len > 0) {
            try w.writeAll("\nFlags:\n");
            for (t.flags) |flag| {
                const label = if (flag.value) |value| try out.arena.print("{s} {s}", .{ flag.name, value }) else flag.name;
                try listLine(w, label, column, flag.help);
            }
        }
        if (t.notes) |notes| {
            // Wrapped as the notes of 'fac help' are, at 78 columns.
            try w.writeAll("\n");
            var line: usize = 0;
            var words = std.mem.tokenizeScalar(u8, notes, ' ');
            while (words.next()) |word| {
                if (line > 0 and line + 1 + word.len > 78) {
                    try w.writeAll("\n");
                    line = 0;
                } else if (line > 0) {
                    try w.writeAll(" ");
                    line += 1;
                }
                try w.writeAll(word);
                line += word.len;
            }
            try w.writeAll("\n");
        }
        try w.writeAll("\n'fac help' lists every command.\n");
    }
};

/// What `fac help map` and `fac help design` say of fac-view's window.
const window_notes: std.EnumArray(Command, ?[]const u8) = blk: {
    var notes: std.EnumArray(Command, ?[]const u8) = .initFill(null);
    const common = "Left drag orbits, right drag pans, the wheel zooms, F frames the scene, T looks straight down, V turns to an isometric view, " ++
        "F12 writes a shot, and Esc closes the window; ? in the window lists every key, and / types a command there. " ++
        "Lines typed here run in the window too, and 'help' lists them. fac-view builds in fac's view/ folder: 'cd view' then 'zig build'.";
    notes.set(.map, "The window: 'fac map --ui' opens fac-view on the session, the map's nodes in 3D, and what you do there is typed here as commands. " ++
        "A click on the map sets your origin, [ and ] change the radius, and S logs them to your state. " ++ common);
    notes.set(.design, "The window: 'fac design <file> --ui' opens fac-view on the session, the factory on the map and its floor in 3D, and what you do there is typed here as commands. " ++
        "A click on the map moves the factory and a shift-click sets its place, Shift-S scouts places and 1 to 9 pick one, M shows its floor or the map, U undoes, and C commits it to your state. " ++ common);
    break :blk notes;
};

const Parsed = struct {
    command: Command,
    /// `fac help <topic>`: the commands it names, one or a group's.
    help_topic: []const Spec = &.{},
    /// The positional words joined by spaces, for commands that take a query.
    query: []const u8 = "",
    json: bool = false,
    /// `--events`: JSON lines, so failures come as JSON too.
    events: bool = false,
    machine: ?[]const u8 = null,
    produces: ?[]const u8 = null,
    consumes: ?[]const u8 = null,
    alternate: bool = false,
    resource: ?[]const u8 = null,
    near: ?[]const u8 = null,
    within: ?[]const u8 = null,
    /// `--origin`, and read: where to plan as if the player stood.
    origin: ?[]const u8 = null,
    origin_point: ?MapPoint = null,
    /// `--toward`, and read: which way the factory's line runs.
    toward: ?[]const u8 = null,
    toward_point: ?MapPoint = null,
    /// `--toward best`: fac picks the line.
    toward_best: bool = false,
    /// `near` and `within`, read: a map point in centimeters, and a radius.
    center: ?catalog.Position = null,
    radius_cm: u64 = default_radius_m * catalog.Position.cm_per_meter,
    /// `--state`; without it, `default_state_path`.
    state_file: ?[]const u8 = null,
    at: ?[]const u8 = null,
    /// `at`, read: how many events to replay.
    at_count: ?u32 = null,
    /// For `state` commands that log a value: the event, read from `query`.
    /// Claims and unlocks are looked up later, since they need the data.
    event: ?state.Event = null,
    /// For `plan`: each goal, an item's words and its rate, in the order
    /// typed. With one goal `query` is its item; with several, every word.
    goals: []const GoalWords = &.{},
    /// `--part`, each time it is given, in order.
    parts: []const []const u8 = &.{},
    pitch: ?[]const u8 = null,
    yaw: ?[]const u8 = null,
    aisle: ?[]const u8 = null,
    floors: ?[]const u8 = null,
    in: ?[]const u8 = null,
    out: ?[]const u8 = null,
    pack: ?[]const u8 = null,
    /// For `state pack`: its first word, read.
    packing: ?state.Packing = null,
    fill: ?[]const u8 = null,
    fold: ?[]const u8 = null,
    /// For `layout floor`: `--fold`, read.
    fold_read: floor_plan.Fold = .none,
    split: bool = false,
    /// `--use`, each time it is given, in order.
    uses: []const []const u8 = &.{},
    /// `--export` and `--byproduct`, each time one is given, in order:
    /// `--export <item>` is `--byproduct <item>=export`.
    byproducts: []const ByproductPick = &.{},
    /// `--pass`, each time it is given, in order.
    passes: []const []const u8 = &.{},
    /// `--import`, each time it is given, in order.
    imports: []const []const u8 = &.{},
    /// For `layout floor`: `in` and `out`, read.
    sides: floor.Options = .{},
    /// For `layout` commands: the arguments, read.
    layout: LayoutWords = .{},
    /// `--design`, or for `fac design` its file.
    design_file: ?[]const u8 = null,
    ui: bool = false,
    script_file: ?[]const u8 = null,
    record_file: ?[]const u8 = null,
    /// The arguments as given, for `--ui` to hand to fac-view.
    args: []const [:0]const u8 = &.{},
    /// For `fac design`: the goals' words as typed, before `query` becomes
    /// the first goal's item.
    goal_words: []const u8 = "",
    /// For `fac world`: plan this factory as it was built, its own lines
    /// left out of the state and its choices those of its latest line.
    as_built: ?AsBuilt = null,
    /// For `fac sheet`: the factory's number, read from `query`.
    sheet_number: ?u32 = null,
};

const AsBuilt = struct {
    factory: state.FactoryRef,
    choices: state.Choices,
    /// How many of the log's events were before its latest line.
    until: usize,
};

/// What a `layout` command asks for, read from its words and flags. The
/// machine is looked up later, since it needs the data.
const LayoutWords = struct {
    /// Machines in a row.
    per_row: u32 = 0,
    /// Rows side by side, for `layout grid`.
    rows: u32 = 1,
    /// `--pitch`, in centimeters, or null for the least that fits.
    pitch_cm: ?i64 = null,
    yaw: space.Yaw = .r0,
    /// `--aisle`, in centimeters.
    aisle_cm: i64 = default_aisle_m * map_point.cm_per_meter,
    floors: u32 = 1,
};

/// The aisle `layout pair` leaves between its rows without `--aisle`: half
/// a foundation, room for a belt and to walk.
const default_aisle_m = 4;
/// The most machines a layout holds, all floors together, so its overlap
/// check stays quick.
const max_layout_machines = 1000;
/// The widest `--pitch` or `--aisle` accepted, in meters.
const max_layout_m = 1000;

/// What `layout row` and `layout pair` take, for the message when it is
/// missing.
const layout_operand = "a machine and how many in a row, such as 'constructor 8'";
const layout_grid_operand = "a machine, how many in a row, and how many rows, such as 'smelter 4 3'";

/// One goal of `fac plan`, as typed: the item's words, borrowed from the
/// query, and its rate per minute; null after `max`, the most that fits.
const GoalWords = struct {
    query: []const u8,
    rate: ?Rational,
};

/// The log `fac state` reads and appends when `--state` is not given.
const default_state_path = "fac.state";

/// The radius `nodes --near` uses without `--within`.
const default_radius_m = 300;
/// The largest `--within` accepted, in meters: wider than the whole map.
const max_radius_m = 20_000;

/// One `--byproduct` or `--export`: an item by name or key, and where it goes.
const ByproductPick = struct {
    item: []const u8,
    handling: resolve.Handling,

    /// `<item>=<words>`, split at the last '='.
    fn parse(spec: []const u8) ?ByproductPick {
        const at = std.mem.findScalarLast(u8, spec, '=') orelse return null;
        const item = std.mem.trim(u8, spec[0..at], " ");
        if (item.len == 0) return null;
        return .{ .item = item, .handling = resolve.Handling.parse(spec[at + 1 ..]) orelse return null };
    }
};

/// Why arguments were refused. Fields borrow the arguments.
const UsageError = union(enum) {
    unknown_command: []const u8,
    unknown_flag: []const u8,
    flag_not_allowed: struct { flag: []const u8, command: []const u8 },
    missing_value: []const u8,
    repeated_flag: []const u8,
    missing_query: struct { command: []const u8, operand: []const u8 },
    missing_subcommand: []const u8,
    unexpected_argument: struct { argument: []const u8, command: []const u8 },
    invalid_value: struct { flag: []const u8, value: []const u8, expected: []const u8 },
    needs_flag: struct { flag: []const u8, needs: []const u8 },
    command_not_first: []const u8,

    /// The commands or flags nearest an unknown one, closest first.
    fn suggestions(err: UsageError, arena: Allocator) Allocator.Error![]const Ref {
        const Named = struct { key: []const u8, name: []const u8 };
        var names: []const Named = &.{};
        var wanted: []const u8 = undefined;
        switch (err) {
            .unknown_command => |name| {
                wanted = name;
                names = comptime blk: {
                    var list: []const Named = &.{};
                    for (specs) |spec| list = list ++ .{Named{ .key = commandName(spec.command), .name = commandName(spec.command) }};
                    break :blk list;
                };
            },
            .unknown_flag => |name| {
                wanted = name;
                names = comptime blk: {
                    var list: []const Named = &.{};
                    for (std.enums.values(Flag)) |flag| list = list ++ .{Named{ .key = flag.name(), .name = flag.name() }};
                    break :blk list;
                };
            },
            else => return &.{},
        }
        return switch (try catalog.find(Named, names, arena, wanted)) {
            // Loosely equal, such as `Items` for `items`.
            .one => |index| refs(Named, arena, names, &.{index}),
            .many, .none => |indexes| refs(Named, arena, names, indexes),
        };
    }

    pub fn format(err: UsageError, writer: *Writer) Writer.Error!void {
        switch (err) {
            .invalid_value => |e| try writer.print("{s} '{s}' is not {s}", .{ e.flag, e.value, e.expected }),
            .needs_flag => |e| try writer.print("{s} needs {s}", .{ e.flag, e.needs }),
            .command_not_first => |flag| try writer.print("{s} comes before the command; the command comes first, then flags", .{flag}),
            .unknown_command => |name| try writer.print("unknown command '{s}'", .{name}),
            .unknown_flag => |name| try writer.print("unknown flag '{s}'", .{name}),
            .flag_not_allowed => |e| try writer.print("'{s}' does not take {s}", .{ e.command, e.flag }),
            .missing_value => |name| try writer.print("{s} needs a value", .{name}),
            .repeated_flag => |name| try writer.print("{s} is given twice", .{name}),
            .missing_query => |e| try writer.print("'{s}' needs {s}", .{ e.command, e.operand }),
            .missing_subcommand => |name| try writer.print("'{s}' needs a subcommand right after it: {s}", .{ name, if (std.mem.eql(u8, name, "layout")) layout_subcommands else state_subcommands }),
            .unexpected_argument => |e| try writer.print("'{s}' takes no arguments, but got '{s}'", .{ e.command, e.argument }),
        }
    }
};

/// Parses `given` (the arguments without the program name). On
/// `error.Usage`, `usage_error` says why. `--help` or `-h` anywhere asks for
/// help, and `--json` may also come before the command.
fn parse(arena: Allocator, given: []const [:0]const u8, usage_error: *UsageError) (Allocator.Error || error{Usage})!Parsed {
    // `fac --json items` reads as `fac items --json`, and `fac state --json
    // tier 3` as `fac state tier 3 --json`: a --json before or among the
    // command's words moves after them. `fac --json` alone asks for help.
    var command_words: std.ArrayList([:0]const u8) = .empty;
    var jsons: usize = 0;
    var rest = given;
    while (rest.len > 0) : (rest = rest[1..]) {
        if (std.mem.eql(u8, rest[0], "--json")) {
            jsons += 1;
        } else if (command_words.items.len == 0 or (command_words.items.len == 1 and
            isGroup(command_words.items[0]) and !std.mem.startsWith(u8, rest[0], "--")))
        {
            try command_words.append(arena, rest[0]);
        } else break;
    }
    if (jsons > 0 and command_words.items.len == 0) return .{ .command = .help, .json = true };
    const args = if (jsons == 0) given else blk: {
        const moved = try arena.alloc([:0]const u8, given.len);
        @memcpy(moved[0..command_words.items.len], command_words.items);
        @memset(moved[command_words.items.len..][0..jsons], "--json");
        @memcpy(moved[command_words.items.len + jsons ..], rest);
        break :blk moved;
    };
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            // Help answers whatever else is wrong, in JSON if asked.
            const json = for (args) |other| {
                if (std.mem.eql(u8, other, "--json")) break true;
            } else false;
            return .{ .command = .help, .json = json };
        }
    }
    if (args.len == 0) return .{ .command = .help };
    if (std.mem.startsWith(u8, args[0], "--") and !std.mem.eql(u8, args[0], "--version")) {
        const flag_name = args[0][0 .. std.mem.findScalar(u8, args[0], '=') orelse args[0].len];
        usage_error.* = if (std.meta.stringToEnum(Flag, flag_name[2..]) == null)
            .{ .unknown_flag = flag_name }
        else
            .{ .command_not_first = flag_name };
        return error.Usage;
    }
    const spec, const name_words = for (specs) |spec| {
        // `--version` is the `version` command, flags and all.
        if (spec.command == .version and std.mem.eql(u8, args[0], "--version")) break .{ spec, 1 };
        if (commandWords(spec.command, args)) |used| break .{ spec, used };
    } else {
        if (!isGroup(args[0])) {
            usage_error.* = .{ .unknown_command = args[0] };
        } else if (args.len == 1 or std.mem.startsWith(u8, args[1], "--")) {
            usage_error.* = .{ .missing_subcommand = args[0] };
        } else {
            usage_error.* = .{ .unknown_command = try std.mem.join(arena, " ", &.{ args[0], args[1] }) };
        }
        return error.Usage;
    };
    const command_name = if (spec.command == .version) "version" else try std.mem.join(arena, " ", args[0..name_words]);

    var parsed: Parsed = .{ .command = spec.command };
    var words: std.ArrayList(u8) = .empty;
    var parts: std.ArrayList([]const u8) = .empty;
    var byproducts: std.ArrayList(ByproductPick) = .empty;
    var passes: std.ArrayList([]const u8) = .empty;
    var imports: std.ArrayList([]const u8) = .empty;
    var uses: std.ArrayList([]const u8) = .empty;
    var index: usize = name_words;
    while (index < args.len) : (index += 1) {
        const arg: []const u8 = args[index];
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (!spec.takes_query) {
                usage_error.* = .{ .unexpected_argument = .{ .argument = arg, .command = command_name } };
                return error.Usage;
            }
            // `fac design <file> <goals>`: the first word is the file.
            if (spec.command == .design and parsed.design_file == null) {
                parsed.design_file = arg;
                continue;
            }
            if (words.items.len > 0) try words.append(arena, ' ');
            try words.appendSlice(arena, arg);
            continue;
        }
        const equals = std.mem.findScalar(u8, arg, '=');
        const flag_name = arg[0 .. equals orelse arg.len];
        const flag = std.meta.stringToEnum(Flag, flag_name[2..]) orelse {
            usage_error.* = .{ .unknown_flag = flag_name };
            return error.Usage;
        };
        if (std.mem.findScalar(Flag, spec.flags, flag) == null) {
            usage_error.* = .{ .flag_not_allowed = .{ .flag = flag_name, .command = command_name } };
            return error.Usage;
        }
        var value: ?[]const u8 = null;
        if (flag.takesValue()) {
            if (equals) |at| {
                value = arg[at + 1 ..];
            } else if (index + 1 < args.len) {
                index += 1;
                value = args[index];
            }
            // A value never starts with "--": `--machine --json` lacks one.
            if (value == null or value.?.len == 0 or std.mem.startsWith(u8, value.?, "--")) {
                usage_error.* = .{ .missing_value = flag_name };
                return error.Usage;
            }
        } else if (equals != null) {
            usage_error.* = .{ .unknown_flag = arg };
            return error.Usage;
        }
        const repeated = switch (flag) {
            .json => set(&parsed.json),
            .events => set(&parsed.events),
            .alternate => set(&parsed.alternate),
            .machine => setValue(&parsed.machine, value.?),
            .produces => setValue(&parsed.produces, value.?),
            .consumes => setValue(&parsed.consumes, value.?),
            .resource => setValue(&parsed.resource, value.?),
            .near => setValue(&parsed.near, value.?),
            .within => setValue(&parsed.within, value.?),
            .origin => setValue(&parsed.origin, value.?),
            .toward => setValue(&parsed.toward, value.?),
            .state => setValue(&parsed.state_file, value.?),
            .at => setValue(&parsed.at, value.?),
            .part => repeatable: {
                try parts.append(arena, value.?);
                break :repeatable false;
            },
            .pitch => setValue(&parsed.pitch, value.?),
            .yaw => setValue(&parsed.yaw, value.?),
            .aisle => setValue(&parsed.aisle, value.?),
            .floors => setValue(&parsed.floors, value.?),
            .in => setValue(&parsed.in, value.?),
            .out => setValue(&parsed.out, value.?),
            .pack => setValue(&parsed.pack, value.?),
            .use => repeatable: {
                try uses.append(arena, value.?);
                break :repeatable false;
            },
            .fill => setValue(&parsed.fill, value.?),
            .fold => setValue(&parsed.fold, value.?),
            .split => set(&parsed.split),
            .@"export" => repeatable: {
                try byproducts.append(arena, .{ .item = value.?, .handling = .{ .recycle = false, .@"export" = true } });
                break :repeatable false;
            },
            .byproduct => repeatable: {
                const picked = ByproductPick.parse(value.?) orelse {
                    usage_error.* = .{ .invalid_value = .{ .flag = flag_name, .value = value.?, .expected = "<item>=<words>: an item, '=', then one or more of recycle, export, store and sink joined by +, each once, such as 'water=recycle+sink'" } };
                    return error.Usage;
                };
                try byproducts.append(arena, picked);
                break :repeatable false;
            },
            .pass => repeatable: {
                try passes.append(arena, value.?);
                break :repeatable false;
            },
            .import => repeatable: {
                try imports.append(arena, value.?);
                break :repeatable false;
            },
            .design => setValue(&parsed.design_file, value.?),
            .ui => set(&parsed.ui),
            .script => setValue(&parsed.script_file, value.?),
            .record => setValue(&parsed.record_file, value.?),
        };
        if (repeated) {
            usage_error.* = .{ .repeated_flag = flag.name() };
            return error.Usage;
        }
    }
    parsed.args = args;
    // `state built` with no goals logs the latest committed plan, `state
    // commit --design` what the file says, and `design <file>` opens it.
    const commit_design = spec.command == .state_commit and parsed.design_file != null;
    if (commit_design and words.items.len > 0) {
        usage_error.* = .{ .unexpected_argument = .{ .argument = words.items, .command = "state commit --design" } };
        return error.Usage;
    }
    const goals_optional = spec.command == .help or spec.command == .sheet or spec.command == .state_built or commit_design or (spec.command == .design and parsed.design_file != null);
    if (spec.command == .help and words.items.len > 0) {
        parsed.help_topic = try helpTopic(arena, words.items);
        if (parsed.help_topic.len == 0) {
            usage_error.* = .{ .unknown_command = words.items };
            return error.Usage;
        }
    }
    if (spec.takes_query and words.items.len == 0 and !goals_optional) {
        usage_error.* = .{ .missing_query = .{ .command = command_name, .operand = spec.operand } };
        return error.Usage;
    }
    if (spec.command == .design and (parsed.in != null or parsed.out != null)) {
        inline for (.{ "in", "out" }) |field| {
            if (@field(parsed, field)) |text| _ = parseSide(text) orelse {
                usage_error.* = .{ .invalid_value = .{ .flag = "--" ++ field, .value = text, .expected = "a side: north, east, south, or west" } };
                return error.Usage;
            };
        }
    }
    // `state pack <packing> [<goals>]`: the packing, then any goals.
    if (spec.command == .state_pack) {
        const gap = std.mem.findScalar(u8, words.items, ' ') orelse words.items.len;
        const word = words.items[0..gap];
        parsed.packing = std.meta.stringToEnum(state.Packing, word) orelse {
            usage_error.* = .{ .invalid_value = .{ .flag = command_name, .value = word, .expected = "a packing: columns, spine, anneal, or spring, then the goals of a factory" } };
            return error.Usage;
        };
        words.items = @constCast(std.mem.trimStart(u8, words.items[gap..], " "));
    }
    parsed.query = words.items;
    parsed.goal_words = words.items;
    parsed.parts = parts.items;
    parsed.byproducts = byproducts.items;
    parsed.passes = passes.items;
    parsed.imports = imports.items;
    parsed.uses = uses.items;
    if (spec.command == .plan or spec.command == .layout_floor or spec.command == .scout or (spec.command == .state_commit and !commit_design) or spec.command == .state_free or ((spec.command == .state_built or spec.command == .state_pack) and words.items.len > 0) or (spec.command == .design and words.items.len > 0)) {
        parsed.goals = parseGoals(arena, parsed.query, spec.command, usage_error) catch |err| switch (err) {
            error.MissingRate => {
                usage_error.* = .{ .missing_query = .{ .command = command_name, .operand = spec.operand } };
                return error.Usage;
            },
            else => |e| return e,
        };
        if (parsed.goals.len == 1) parsed.query = parsed.goals[0].query;
    }
    if (spec.command == .layout_row or spec.command == .layout_grid or spec.command == .layout_pair) {
        parsed.layout, parsed.query = try parseLayout(parsed, spec, command_name, usage_error);
    }
    if (spec.command == .layout_floor or spec.command == .state_commit or spec.command == .state_built) {
        inline for (.{ "in", "out" }) |field| {
            if (@field(parsed, field)) |text| {
                @field(parsed.sides, field) = parseSide(text) orelse {
                    usage_error.* = .{ .invalid_value = .{ .flag = "--" ++ field, .value = text, .expected = "a side: north, east, south, or west" } };
                    return error.Usage;
                };
            }
        }
    }
    if (spec.command == .sheet and parsed.query.len > 0) {
        const n = std.fmt.parseInt(u32, parsed.query, 10) catch 0;
        if (n == 0) {
            usage_error.* = .{ .invalid_value = .{ .flag = command_name, .value = parsed.query, .expected = "a factory's number in 'fac world', such as 1" } };
            return error.Usage;
        }
        parsed.sheet_number = n;
    }
    // `world` and `sheet` lay every floor out with the placer asked for.
    if (spec.command == .world or spec.command == .sheet) if (parsed.pack) |text| {
        parsed.sides.pack.placer = std.meta.stringToEnum(floor.Placer, text) orelse {
            usage_error.* = .{ .invalid_value = .{ .flag = "--pack", .value = text, .expected = "a placer: columns, anneal, spring, or spine" } };
            return error.Usage;
        };
    };
    // A commit or built line keeps its packing with the factory.
    if (spec.command == .state_commit or spec.command == .state_built) if (parsed.pack) |text| {
        parsed.sides.pack.placer = std.meta.stringToEnum(floor.Placer, text) orelse {
            usage_error.* = .{ .invalid_value = .{ .flag = "--pack", .value = text, .expected = "a placer: columns, anneal, spring, or spine" } };
            return error.Usage;
        };
    };
    if (spec.command == .layout_floor) {
        if (parsed.pack) |text| {
            parsed.sides.pack.placer = std.meta.stringToEnum(floor.Placer, text) orelse {
                usage_error.* = .{ .invalid_value = .{ .flag = "--pack", .value = text, .expected = "a placer: columns, anneal, spring, or spine" } };
                return error.Usage;
            };
        }
        if (parsed.fill) |text| {
            const percent = std.fmt.parseInt(u8, text, 10) catch null;
            if (percent == null or percent.? < 10 or percent.? > 90) {
                usage_error.* = .{ .invalid_value = .{ .flag = "--fill", .value = text, .expected = "a whole percent from 10 to 90" } };
                return error.Usage;
            }
            if (parsed.sides.pack.placer == .columns or parsed.sides.pack.placer == .spine) {
                usage_error.* = .{ .needs_flag = .{ .flag = "--fill", .needs = "--pack anneal or --pack spring" } };
                return error.Usage;
            }
            parsed.sides.pack.fill = percent;
        }
        if (parsed.fold) |text| {
            if (std.ascii.eqlIgnoreCase(text, "auto")) {
                parsed.fold_read = .auto;
            } else {
                const most = std.fmt.parseInt(u32, text, 10) catch null;
                if (most == null or most.? < 1 or most.? > max_floor_machines) {
                    usage_error.* = .{ .invalid_value = .{ .flag = "--fold", .value = text, .expected = "auto or the most machines a row, a whole number from 1" } };
                    return error.Usage;
                }
                parsed.fold_read = .{ .rows_of = most.? };
            }
        }
    }
    if (spec.command.eventKind()) |kind| switch (kind) {
        .claim, .unlock, .built, .commit, .free, .pack, .rail => {}, // looked up in the data
        .undo => parsed.event = .undo,
        else => parsed.event = state.parseValue(kind, parsed.query) orelse {
            usage_error.* = .{ .invalid_value = .{ .flag = command_name, .value = parsed.query, .expected = state.expected(kind) } };
            return error.Usage;
        },
    };
    if (parsed.at) |text| {
        parsed.at_count = parseCount(text) orelse {
            usage_error.* = .{ .invalid_value = .{ .flag = "--at", .value = text, .expected = "a number of events, such as 3" } };
            return error.Usage;
        };
    }
    // Events are JSON lines: a failure is JSON too.
    if (parsed.events) parsed.json = true;
    if (parsed.near) |text| {
        const point = MapPoint.parse(text) orelse {
            usage_error.* = .{ .invalid_value = .{ .flag = "--near", .value = text, .expected = "a map position as the map shows it, such as \"-249,899 / -190,381\"" } };
            return error.Usage;
        };
        parsed.center = .{ .x = point.x, .y = point.y, .z = 0 };
    }
    if (parsed.origin) |text| {
        parsed.origin_point = MapPoint.parse(text) orelse {
            usage_error.* = .{ .invalid_value = .{ .flag = "--origin", .value = text, .expected = "a map position as the map shows it, such as \"-249,899 / -190,381\"" } };
            return error.Usage;
        };
    }
    if (parsed.toward) |text| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, text, " "), "best")) {
            parsed.toward_best = true;
        } else parsed.toward_point = MapPoint.parse(text) orelse {
            usage_error.* = .{ .invalid_value = .{ .flag = "--toward", .value = text, .expected = "a map position as the map shows it, such as \"-249,899 / -190,381\", or best" } };
            return error.Usage;
        };
    }
    if (parsed.within) |text| {
        if (parsed.near == null) {
            usage_error.* = .{ .needs_flag = .{ .flag = "--within", .needs = "--near" } };
            return error.Usage;
        }
        parsed.radius_cm = map_point.parseMeters(text, max_radius_m) orelse {
            usage_error.* = .{ .invalid_value = .{ .flag = "--within", .value = text, .expected = "a distance in meters from 0 to 20000" } };
            return error.Usage;
        };
    }
    return parsed;
}

/// A floor side as the log keeps it.
fn sideOf(side: floor.Side) state.Side {
    return switch (side) {
        inline else => |tag| @field(state.Side, @tagName(tag)),
    };
}

/// A placer as the log keeps it, a factory's packing.
fn packingOf(placer: floor.Placer) state.Packing {
    return switch (placer) {
        inline else => |tag| @field(state.Packing, @tagName(tag)),
    };
}

fn placerOf(packing: state.Packing) floor.Placer {
    return switch (packing) {
        inline else => |tag| @field(floor.Placer, @tagName(tag)),
    };
}

fn floorSide(side: state.Side) floor.Side {
    return switch (side) {
        inline else => |tag| @field(floor.Side, @tagName(tag)),
    };
}

/// `Water recycle+sink, Silica sink; pass Iron Ore; in north`, or `none`.
fn choicesText(arena: Allocator, c: Catalog, choices: state.Choices) Allocator.Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    if (choices.picks.len > 0) {
        var picks: std.ArrayList([]const u8) = .empty;
        for (choices.picks) |pick| {
            var buffer: [32]u8 = undefined;
            try picks.append(arena, try arena.print("{s} {s}", .{ c.items[pick.item].name, pick.handling.text(&buffer) }));
        }
        try parts.append(arena, try std.mem.join(arena, ", ", picks.items));
    }
    if (choices.passed.len > 0) {
        var names: std.ArrayList([]const u8) = .empty;
        for (choices.passed) |item| try names.append(arena, c.items[item].name);
        try parts.append(arena, try arena.print("pass {s}", .{try std.mem.join(arena, ", ", names.items)}));
    }
    if (choices.imported.len > 0) {
        var names: std.ArrayList([]const u8) = .empty;
        for (choices.imported) |item| try names.append(arena, c.items[item].name);
        try parts.append(arena, try arena.print("import {s}", .{try std.mem.join(arena, ", ", names.items)}));
    }
    if (choices.in) |side| try parts.append(arena, try arena.print("in {t}", .{side}));
    if (choices.out) |side| try parts.append(arena, try arena.print("out {t}", .{side}));
    if (choices.toward) |point| try parts.append(arena, try arena.print("toward {f}", .{point}));
    if (choices.pack) |packing| try parts.append(arena, try arena.print("pack {t}", .{packing}));
    if (parts.items.len == 0) return "none";
    return std.mem.join(arena, "; ", parts.items);
}

/// A side of the floor, as `--in` and `--out` take it, in any case.
fn parseSide(text: []const u8) ?floor.Side {
    inline for (@typeInfo(floor.Side).@"enum".field_names) |name| {
        if (std.ascii.eqlIgnoreCase(text, name)) return @field(floor.Side, name);
    }
    return null;
}

/// Reads `fac plan`'s words as goals, each an item's words and then its
/// rate: `rip 5 rotor 4` is two. A word ends a goal when it is a rate
/// after at least one word of a name: `max`, or a number as typed (it
/// starts with a digit, a point, or a sign, and holds a digit), unless the
/// next word is one too, so `day 1 5` is `day 1` at 5. The last word
/// ends the last goal when it is `max` or holds any digit, so `iron
/// ingot x5` names a bad rate, not a longer name. MissingRate when words
/// are left with no rate after them; a usage error when a rate does not
/// read or `max` comes with other goals. For `state built`, `max` is
/// never a rate: a built line is built at a rate.
fn parseGoals(arena: Allocator, words: []const u8, command: Command, usage_error: *UsageError) (Allocator.Error || error{ Usage, MissingRate })![]const GoalWords {
    const label = switch (command) {
        .state_built => "state built rate",
        .state_commit => "state commit rate",
        .design => "design rate",
        .state_free => "state free rate",
        .state_pack => "state pack rate",
        .layout_floor => "layout floor rate",
        .scout => "scout rate",
        else => "plan rate",
    };
    // A line is built, committed, and freed at a rate.
    const at_rate: ?[]const u8 = switch (command) {
        .state_built => built_rate,
        .state_commit => commit_rate,
        .state_free => free_rate,
        .state_pack => pack_rate,
        .scout => scout_rate,
        else => null,
    };
    const isMax = struct {
        fn f(word: []const u8) bool {
            return std.ascii.eqlIgnoreCase(word, "max");
        }
    }.f;
    const looksLikeRate = struct {
        fn f(word: []const u8) bool {
            if (isMax(word)) return true;
            return std.mem.findScalar(u8, "0123456789.+-", word[0]) != null and std.mem.findAny(u8, word, "0123456789") != null;
        }
    }.f;
    var spans: std.ArrayList(struct { start: usize, end: usize }) = .empty;
    var it = std.mem.tokenizeScalar(u8, words, ' ');
    while (it.next()) |word| {
        const start = @intFromPtr(word.ptr) - @intFromPtr(words.ptr);
        try spans.append(arena, .{ .start = start, .end = start + word.len });
    }
    var goals: std.ArrayList(struct { name: []const u8, rate: []const u8 }) = .empty;
    var name_start: ?usize = null;
    for (spans.items, 0..) |span, index| {
        const word = words[span.start..span.end];
        const last = index + 1 == spans.items.len;
        const rate = if (last)
            isMax(word) or std.mem.findAny(u8, word, "0123456789") != null
        else
            looksLikeRate(word) and !looksLikeRate(words[spans.items[index + 1].start..spans.items[index + 1].end]);
        if (rate) if (name_start) |from| {
            try goals.append(arena, .{ .name = words[from..spans.items[index - 1].end], .rate = word });
            name_start = null;
            continue;
        };
        if (name_start == null) name_start = span.start;
    }
    if (name_start != null or goals.items.len == 0) return error.MissingRate;

    const result = try arena.alloc(GoalWords, goals.items.len);
    for (goals.items, result) |goal, *out| {
        if (isMax(goal.rate)) {
            if (at_rate) |expected_rate| {
                usage_error.* = .{ .invalid_value = .{ .flag = label, .value = goal.rate, .expected = expected_rate } };
                return error.Usage;
            }
            if (goals.items.len > 1) {
                usage_error.* = .{ .invalid_value = .{ .flag = label, .value = goal.rate, .expected = several_goals_rate } };
                return error.Usage;
            }
            out.* = .{ .query = goal.name, .rate = null };
            continue;
        }
        out.* = .{ .query = goal.name, .rate = plan.parseRate(goal.rate) orelse {
            usage_error.* = .{ .invalid_value = .{ .flag = label, .value = goal.rate, .expected = at_rate orelse plan.expected_rate } };
            return error.Usage;
        } };
    }
    return result;
}

/// What a built line's rate must be, to finish "... is not <built_rate>".
const built_rate = "the rate you built per minute, such as 5, 2.5, or 10/3: plan with max first, then log the rate it gave";
/// What a committed plan's rate must be.
const scout_rate = "a rate per minute to scout for, such as 5, 2.5, or 10/3: a line depends on the rate, so plan with max first, then scout the rate it gave";
const commit_rate = "the rate you will build per minute, such as 5, 2.5, or 10/3: plan with max first, then commit the rate it gave";

/// Goals as a line shows them: "5 Reinforced Iron Plate and 4 Rotor".
fn writeGoalsText(writer: *Writer, c: Catalog, goals: []const state.Goal) Writer.Error!void {
    for (goals, 0..) |goal, index| {
        if (index > 0) try writer.writeAll(if (index + 1 == goals.len) " and " else ", ");
        try writer.print("{f} {s}", .{ goal.per_minute, c.items[goal.item].name });
    }
}

/// What a packed factory's rate must be, to finish "... is not <pack_rate>".
const pack_rate = "the rate of the factory's goal per minute, as it was logged, such as 5, 2.5, or 10/3: 'fac world' lists your factories";
/// What a freed rate must be, to finish "... is not <free_rate>".
const free_rate = "the rate to free per minute, such as 5, 2.5, or 10/3: 'fac state show' lists what built lines make";

/// What a rate must look like beside other goals, to finish "... is not
/// <several_goals_rate>".
const several_goals_rate = "a rate beside other goals, such as 1 or 2.5: max plans one item alone, " ++
    "and a plan of several says the most of them that fits together";

/// How many of `args` name `command`, when they do: `state tier` takes
/// two, `items` one.
fn commandWords(command: Command, args: []const [:0]const u8) ?usize {
    var words = std.mem.splitScalar(u8, @tagName(command), '_');
    var used: usize = 0;
    while (words.next()) |word| : (used += 1) {
        if (used == args.len or !std.mem.eql(u8, args[used], word)) return null;
    }
    return used;
}

/// The `state` and `layout` subcommands, for the message when none is
/// given.
const state_subcommands = subcommandsOf("state");
const layout_subcommands = subcommandsOf("layout");

fn subcommandsOf(comptime group: []const u8) []const u8 {
    comptime {
        var text: []const u8 = "";
        for (specs) |spec| {
            const name = @tagName(spec.command);
            if (!std.mem.startsWith(u8, name, group ++ "_")) continue;
            if (text.len > 0) text = text ++ ", ";
            text = text ++ name[group.len + 1 ..];
        }
        return text;
    }
}

/// Each spec's name and its group's, if any, for `helpTopic`.
const topic_names = blk: {
    @setEvalBranchQuota(1_000_000);
    var names: [specs.len]struct { []const u8, ?[]const u8 } = undefined;
    for (specs, &names) |spec, *name| name.* = .{ commandName(spec.command), groupOf(spec.command) };
    break :blk names;
};

/// The commands `fac help <topic>` describes: the one named, as typed
/// (`state tier`), or every command of a group (`state`); empty when the
/// topic names none. Case does not matter.
fn helpTopic(arena: Allocator, topic: []const u8) Allocator.Error![]const Spec {
    const wanted = std.mem.trim(u8, topic, " ");
    var found: std.ArrayList(Spec) = .empty;
    for (specs, topic_names) |spec, names| {
        if (std.ascii.eqlIgnoreCase(wanted, names[0]) or (names[1] != null and std.ascii.eqlIgnoreCase(wanted, names[1].?))) try found.append(arena, spec);
    }
    return found.items;
}

/// Whether `word` names a group of commands, whose second word picks one:
/// `state tier`, `layout row`.
fn isGroup(word: []const u8) bool {
    return std.mem.eql(u8, word, "state") or std.mem.eql(u8, word, "layout");
}

/// Reads a `layout` command's words and flags: the machine's words, then
/// how many in a row, then for `grid` how many rows. Returns them with
/// the machine's words as the query.
fn parseLayout(parsed: Parsed, spec: Spec, command_name: []const u8, usage_error: *UsageError) error{Usage}!struct { LayoutWords, []const u8 } {
    var words: LayoutWords = .{};
    const numbers: usize = if (spec.command == .layout_grid) 2 else 1;
    var query = parsed.query;
    var counts: [2]u32 = undefined;
    for (0..numbers) |done| {
        const space_at = std.mem.findScalarLast(u8, query, ' ');
        const last = if (space_at) |at| query[at + 1 ..] else query;
        // A machine's name comes first, so the counts leave words before
        // them.
        if (space_at == null or !isDigits(last)) {
            usage_error.* = .{ .missing_query = .{ .command = command_name, .operand = spec.operand } };
            return error.Usage;
        }
        counts[numbers - 1 - done] = parseCount(last) orelse 0;
        if (counts[numbers - 1 - done] == 0) {
            usage_error.* = .{ .invalid_value = .{ .flag = command_name, .value = last, .expected = "a count of machines or rows from 1 to 1000" } };
            return error.Usage;
        }
        query = query[0..space_at.?];
    }
    words.per_row = counts[0];
    if (spec.command == .layout_grid) words.rows = counts[1];
    if (spec.command == .layout_pair) words.rows = 2;
    if (parsed.pitch) |text| {
        const cm = map_point.parseMeters(text, max_layout_m) orelse 0;
        if (cm == 0) {
            usage_error.* = .{ .invalid_value = .{ .flag = "--pitch", .value = text, .expected = "a distance in meters above 0, up to 1000" } };
            return error.Usage;
        }
        words.pitch_cm = cm;
    }
    if (parsed.yaw) |text| {
        words.yaw = for ([_][]const u8{ "0", "90", "180", "270" }, 0..) |degrees, quarters| {
            if (std.mem.eql(u8, text, degrees)) break @fromBackingInt(@intCast(quarters));
        } else {
            usage_error.* = .{ .invalid_value = .{ .flag = "--yaw", .value = text, .expected = "a quarter turn in degrees: 0, 90, 180, or 270" } };
            return error.Usage;
        };
    }
    if (parsed.aisle) |text| {
        words.aisle_cm = map_point.parseMeters(text, max_layout_m) orelse {
            usage_error.* = .{ .invalid_value = .{ .flag = "--aisle", .value = text, .expected = "a distance in meters from 0 to 1000" } };
            return error.Usage;
        };
    }
    if (parsed.floors) |text| {
        words.floors = parseCount(text) orelse 0;
        if (words.floors == 0) {
            usage_error.* = .{ .invalid_value = .{ .flag = "--floors", .value = text, .expected = "a number of floors from 1 to 1000" } };
            return error.Usage;
        }
    }
    const total = std.math.mul(u64, @as(u64, words.per_row) * words.rows, words.floors) catch std.math.maxInt(u64);
    if (total > max_layout_machines) {
        usage_error.* = .{ .invalid_value = .{
            .flag = command_name,
            .value = parsed.query,
            .expected = std.fmt.comptimePrint("a layout of at most {d} machines, all floors together", .{max_layout_machines}),
        } };
        return error.Usage;
    }
    return .{ words, query };
}

fn isDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |char| if (char < '0' or char > '9') return false;
    return true;
}

/// A count of events, digits only.
fn parseCount(text: []const u8) ?u32 {
    if (text.len == 0 or text.len > 9) return null;
    for (text) |char| if (char < '0' or char > '9') return null;
    return std.fmt.parseInt(u32, text, 10) catch null;
}

/// Sets a boolean flag; true when it was already set.
fn set(field: *bool) bool {
    defer field.* = true;
    return field.*;
}

fn setValue(field: *?[]const u8, value: []const u8) bool {
    defer field.* = value;
    return field.* != null;
}

// -------------------------------------------------------------- snapshots

/// Names one item, recipe, or machine: its key and its display name.
const Ref = struct {
    key: []const u8,
    name: []const u8,

    fn of(entry: anytype) Ref {
        return .{ .key = entry.key, .name = entry.name };
    }
};

/// Why a command failed. Text prints it as lines that start "fac: ";
/// `--json` prints it as one JSON object on stderr (ROADMAP.md Q2.1).
const Failure = struct {
    @"error": Reason,
    /// One line, as text prints it after "fac: ".
    message: []const u8,
    exit_code: u8,
    /// The name or key looked up, when a lookup failed.
    query: ?[]const u8 = null,
    /// `not_found`: the nearest names, closest first. `ambiguous`: every
    /// match, any of whose keys picks one. `usage`: the nearest commands or
    /// flags to an unknown one. `not_raw`, `not_alternate`: the one thing
    /// the query found.
    candidates: []const Ref = &.{},
    /// `infeasible` only: the limits that bind, and below the whole plan,
    /// as `fac plan` prints it when the plan fits. Left out of other
    /// failures.
    limits: ?[]const PlanSnapshot.LimitRow = null,
    /// `infeasible` only: what makes the plan fit, as in the plan's own
    /// `suggestions`.
    suggestions: ?*const PlanSnapshot.SuggestionsRow = null,
    plan: ?*const PlanSnapshot = null,
    /// `overlap` only: the whole layout, as `fac layout` prints it when no
    /// machines overlap.
    layout: ?*const LayoutSnapshot = null,

    const Reason = enum {
        /// The arguments are wrong (exit 2).
        usage,
        /// Nothing has this name or key.
        not_found,
        /// More than one thing has this name; use a key.
        ambiguous,
        /// The thing exists but is not a raw resource.
        not_raw,
        /// The recipe exists but is standard, not an alternate to unlock.
        not_alternate,
        /// A plan does not fit the limits in the player's state.
        infeasible,
        /// Machines in a layout overlap.
        overlap,
        /// Any other failure; the message says why.
        failed,
    };

    /// A failure that a command gave only as text, such as
    /// "fac: cannot read x\n", for `--json`.
    /// Its lines become one, each without its "fac: ".
    fn wrap(arena: Allocator, code: u8, text: []const u8) Allocator.Error!Failure {
        var message: std.ArrayList(u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            var line = std.mem.trim(u8, raw, " \r");
            if (std.mem.startsWith(u8, line, "fac: ")) line = line["fac: ".len..];
            if (line.len == 0) continue;
            if (message.items.len > 0) try message.append(arena, ' ');
            try message.appendSlice(arena, line);
        }
        return .{ .@"error" = if (code == exit_usage) .usage else .failed, .message = message.items, .exit_code = code };
    }

    /// The JSON object: every field, but `limits`, `suggestions`, `plan`,
    /// and `layout` only when set.
    pub fn jsonStringify(f: Failure, jw: anytype) !void {
        try jw.beginObject();
        inline for (comptime std.meta.fieldNames(Failure)) |name| {
            const value = @field(f, name);
            const optional = comptime std.mem.eql(u8, name, "limits") or std.mem.eql(u8, name, "suggestions") or
                std.mem.eql(u8, name, "plan") or std.mem.eql(u8, name, "layout");
            if (!optional or value != null) try jw.field(name, value);
        }
        try jw.endObject();
    }

    /// Writes the failure to `w`, as JSON or text, and returns its exit code.
    fn write(f: Failure, w: *Writer, json: bool) Error!u8 {
        if (json) {
            try json_out.write(w, f);
            return f.exit_code;
        }
        try w.print("fac: {s}{s}\n", .{ f.message, if (f.@"error" == .ambiguous) ":" else "" });
        const listed = switch (f.@"error") {
            .ambiguous => f.candidates,
            .not_found, .usage => if (f.candidates.len > 0) blk: {
                try w.writeAll("Did you mean:\n");
                break :blk f.candidates;
            } else f.candidates,
            // The message names the one thing found, or every limit.
            .not_raw, .not_alternate, .infeasible, .overlap, .failed => &.{},
        };
        for (listed) |ref| {
            if (std.mem.eql(u8, ref.key, ref.name)) {
                try w.print("  {s}\n", .{ref.name});
            } else {
                try w.print("  {s} ({s})\n", .{ ref.name, ref.key });
            }
        }
        switch (f.@"error") {
            .ambiguous => try w.writeAll("Use a key to pick one.\n"),
            .usage => try w.writeAll("Run 'fac help' for usage.\n"),
            .not_found, .not_raw, .not_alternate, .infeasible, .overlap, .failed => {},
        }
        return f.exit_code;
    }
};

/// How one recipe makes or uses one item.
const RecipeRate = struct {
    recipe: Ref,
    machine: Ref,
    per_minute: Rational,
};

/// How fast one extractor extracts a resource from a normal node.
const ExtractorRate = struct {
    machine: Ref,
    per_minute: Rational,
};

const ItemsSnapshot = struct {
    items: []const Row,

    const Row = struct {
        key: []const u8,
        name: []const u8,
        form: catalog.Form,
        raw: bool,
        sink_points: ?u32,
    };

    fn text(s: ItemsSnapshot, out: *Output) Error!void {
        var table = try out.table(&.{ "Name", "Form", "Raw", "Sink points", "Key" });
        for (s.items) |row| {
            try table.row(&.{ row.name, @tagName(row.form), if (row.raw) "raw" else "", try out.optionalInt(row.sink_points), row.key });
        }
        try table.finish();
    }
};

const ItemSnapshot = struct {
    key: []const u8,
    name: []const u8,
    form: catalog.Form,
    unit: []const u8,
    raw: bool,
    sink_points: ?u32,
    description: []const u8,
    /// Where the item comes from by default (ROADMAP.md step 3).
    default_source: std.meta.Tag(resolve.Source),
    /// The recipe that makes it by default, when `default_source` is
    /// `recipe`.
    default_recipe: ?DefaultRecipe,
    extracted_by: []const ExtractorRate,
    produced_by: []const RecipeRate,
    consumed_by: []const RecipeRate,

    const DefaultRecipe = struct { recipe: Ref, machine: Ref };

    fn text(s: ItemSnapshot, out: *Output) Error!void {
        try out.heading(s.name, s.key);
        try out.w.print("Form: {s}{s}   Unit: {s}   Sink points: {s}\n", .{
            @tagName(s.form),
            if (s.raw) " (raw resource)" else "",
            s.unit,
            try out.optionalInt(s.sink_points),
        });
        try out.paragraph(s.description);
        switch (s.default_source) {
            .raw => try out.w.writeAll("\nBy default: extracted, as a raw resource.\n"),
            .unmade => try out.w.writeAll("\nBy default: taken in; no recipe fac knows makes it.\n"),
            .recipe => {
                const default = s.default_recipe.?; // set with .recipe
                try out.w.print("\nBy default: made by {s}, in a {s}.\n", .{ default.recipe.name, default.machine.name });
            },
        }
        if (s.extracted_by.len > 0) {
            try out.w.print("\nExtracted by {f} ({s} per minute each at normal purity; 'fac resource {s}' has the map):\n", .{
                count(s.extracted_by.len, "machine"),
                s.unit,
                s.key,
            });
            var table = try out.table(null);
            for (s.extracted_by) |rate| try table.row(&.{ rate.machine.name, try out.number(rate.per_minute) });
            try table.finish();
        }
        try recipeRates(out, "Made by", s.produced_by, s.unit);
        try recipeRates(out, "Used by", s.consumed_by, s.unit);
    }

    fn recipeRates(out: *Output, title: []const u8, rates: []const RecipeRate, unit: []const u8) Error!void {
        if (rates.len == 0) {
            try out.w.print("\n{s} no recipes.\n", .{title});
            return;
        }
        try out.w.print("\n{s} {f} ({s} per minute per machine):\n", .{ title, count(rates.len, "recipe"), unit });
        var table = try out.table(null);
        for (rates) |rate| try table.row(&.{ rate.recipe.name, rate.machine.name, try out.number(rate.per_minute) });
        try table.finish();
    }
};

const RecipesSnapshot = struct {
    recipes: []const Row,

    const Row = struct {
        key: []const u8,
        name: []const u8,
        machine: Ref,
        alternate: bool,
        outputs: []const Flow,
    };

    fn text(s: RecipesSnapshot, out: *Output) Error!void {
        var table = try out.table(&.{ "Name", "Machine", "Alt", "Outputs per minute", "Key" });
        for (s.recipes) |row| {
            var outputs: std.Io.Writer.Allocating = .init(out.arena);
            for (row.outputs, 0..) |flow, index| {
                if (index > 0) try outputs.writer.writeAll(", ");
                try outputs.writer.print("{f} {s}", .{ flow.per_minute, flow.item.name });
            }
            try table.row(&.{ row.name, row.machine.name, if (row.alternate) "alt" else "", outputs.written(), row.key });
        }
        try table.finish();
    }
};

/// One input or output of a recipe.
const Flow = struct {
    item: Ref,
    unit: []const u8,
    per_cycle: Rational,
    per_minute: Rational,
};

const RecipeSnapshot = struct {
    key: []const u8,
    name: []const u8,
    machine: Ref,
    alternate: bool,
    /// What the recipe is for (ROADMAP.md step 3).
    role: resolve.Role,
    /// The items this recipe makes by default, in key order.
    default_for: []const Ref,
    cycle_seconds: Rational,
    /// The machine's draw, or the average over a cycle when it varies.
    power_mw: Rational,
    power_range_mw: ?catalog.PowerRange,
    inputs: []const Flow,
    outputs: []const Flow,

    fn text(s: RecipeSnapshot, out: *Output) Error!void {
        try out.heading(s.name, s.key);
        try out.w.print("{s} {s} recipe in a {s}. Cycle: {f} s. Power: {f} MW", .{
            if (s.alternate) "Alternate" else "Standard",
            roleWords(s.role),
            s.machine.name,
            s.cycle_seconds,
            s.power_mw,
        });
        if (s.power_range_mw) |range| try out.w.print(" average ({f} to {f} MW)", .{ range.min, range.max });
        try out.w.writeAll(".\n");
        if (s.default_for.len > 0) {
            try out.w.writeAll("Default recipe for ");
            for (s.default_for, 0..) |item, index| {
                if (index > 0) try out.w.writeAll(if (index == s.default_for.len - 1) " and " else ", ");
                try out.w.writeAll(item.name);
            }
            try out.w.writeAll(".\n");
        }
        try out.w.writeAll("\n");
        var table = try out.table(&.{ "", "Unit", "Per cycle", "Per minute" });
        try flows(&table, out, "Inputs", s.inputs);
        try flows(&table, out, "Outputs", s.outputs);
        try table.finish();
    }

    fn flows(table: *Table, out: *Output, title: []const u8, list: []const Flow) Error!void {
        try table.row(&.{ title, "", "", "" });
        if (list.len == 0) try table.row(&.{ "  (none)", "", "", "" });
        for (list) |flow| {
            try table.row(&.{ try out.arena.print("  {s}", .{flow.item.name}), flow.unit, try out.number(flow.per_cycle), try out.number(flow.per_minute) });
        }
    }
};

fn roleWords(role: resolve.Role) []const u8 {
    return switch (role) {
        .production => "production",
        .packaging => "packaging",
        .unpackaging => "unpackaging",
        .conversion => "conversion",
        .byproduct_recovery => "byproduct recovery",
        .event => "event",
    };
}

const MachinesSnapshot = struct {
    machines: []const Row,

    const Row = struct {
        key: []const u8,
        name: []const u8,
        kind: Kind,
        power_mw: Rational,
        variable_power: bool,
        size_cm: ?SizeCm,
        /// The milestone that unlocks it; null when fac does not know.
        unlock: ?catalog.Unlock,
    };

    fn text(s: MachinesSnapshot, out: *Output) Error!void {
        var table = try out.table(&.{ "Name", "Kind", "Power (MW)", "Tier", "W x L x H (m)", "Key" });
        for (s.machines) |row| {
            const power = if (row.variable_power) "by recipe" else try out.number(row.power_mw);
            const tier = if (row.unlock) |u| try out.int(u.tier) else "unknown";
            const size = if (row.size_cm) |size| try out.arena.print("{f} x {f} x {f}", .{ meters(size.width), meters(size.length), meters(size.height) }) else "";
            try table.row(&.{ row.name, @tagName(row.kind), power, tier, size, row.key });
        }
        try table.finish();
    }
};

const Kind = enum { manufacturer, extractor };

/// A machine's box in whole centimeters (`catalog.Size`): width and length
/// across the floor, height up.
const SizeCm = struct {
    width: u32,
    length: u32,
    height: u32,

    fn of(key: []const u8) ?SizeCm {
        const size = catalog.sizeOf(key) orelse return null;
        return .{ .width = size.width_cm, .length = size.length_cm, .height = size.height_cm };
    }
};

/// Whole centimeters as meters, exactly: 850 is 8.5.
fn meters(cm: u32) Rational {
    // A u32 over 100 always fits an i64 rational, so this cannot fail.
    return Rational.init(cm, 100) catch unreachable;
}

const MachineSnapshot = struct {
    key: []const u8,
    name: []const u8,
    kind: Kind,
    description: []const u8,
    power_mw: Rational,
    variable_power: bool,
    /// The recipes a manufacturer makes; empty for an extractor.
    recipes: []const Ref,
    extractor: ?Extraction,
    /// The box the machine takes; null when fac has no size for it.
    size_cm: ?SizeCm,
    /// The milestone that unlocks it, from the Satisfactory wiki for 1.0
    /// until step 4 reads docs.json; null when fac does not know.
    unlock: ?catalog.Unlock,

    const Extraction = struct {
        cycle_seconds: Rational,
        unit: []const u8,
        per_cycle: Rational,
        /// On a normal node or satellite, or on water.
        per_minute: Rational,
        resources: []const Ref,
        site: catalog.Site,
    };

    fn text(s: MachineSnapshot, out: *Output) Error!void {
        try out.heading(s.name, s.key);
        if (s.variable_power) {
            try out.w.print("{s}. Power: set by each recipe.\n", .{if (s.kind == .manufacturer) "Manufacturer" else "Extractor"});
        } else {
            try out.w.print("{s}. Power: {f} MW.\n", .{ if (s.kind == .manufacturer) "Manufacturer" else "Extractor", s.power_mw });
        }
        if (s.size_cm) |size| {
            try out.w.print("Size: {f} x {f} m, {f} m tall.\n", .{ meters(size.width), meters(size.length), meters(size.height) });
        }
        if (s.extractor) |e| {
            const from = switch (e.site) {
                .node => "a normal resource node",
                .well => "a normal well satellite",
                .water => "any deep water",
            };
            try out.w.print("Extracts {f} {s} per minute from {s} ({f} per {f} s cycle).\n", .{ e.per_minute, e.unit, from, e.per_cycle, e.cycle_seconds });
        }
        if (s.unlock) |u| {
            try out.w.print("Unlocked by: tier {d}, {s}.\n", .{ u.tier, u.milestone });
        } else try out.w.writeAll("Unlocked by: not known to fac.\n");
        try out.paragraph(s.description);
        if (s.extractor) |e| {
            try out.w.print("\nExtracts {f}:\n", .{count(e.resources.len, "resource")});
            var table = try out.table(null);
            for (e.resources) |resource| try table.row(&.{ resource.name, resource.key });
            try table.finish();
        } else {
            try out.w.print("\nMakes {f}:\n", .{count(s.recipes.len, "recipe")});
            var table = try out.table(null);
            for (s.recipes) |recipe| try table.row(&.{ recipe.name, recipe.key });
            try table.finish();
        }
    }
};

const ResourcesSnapshot = struct {
    map_version: []const u8,
    resources: []const Row,

    const Row = struct {
        key: []const u8,
        name: []const u8,
        form: catalog.Form,
        unit: []const u8,
        /// Each extractor's rate on a normal node or satellite.
        extracted_by: []const ExtractorRate,
        nodes: catalog.PurityCounts,
        well_satellites: catalog.PurityCounts,
        wells: usize,
        /// See `ResourceSnapshot.map_max_per_minute`.
        map_max_per_minute: ?Rational,
    };

    fn text(s: ResourcesSnapshot, out: *Output) Error!void {
        try out.w.print("Map data version {s}. Purity counts are impure/normal/pure; rates are at 100% clock.\n\n", .{s.map_version});
        var table = try out.table(&.{ "Name", "Form", "Nodes", "Well satellites", "Map max per minute", "Key" });
        for (s.resources) |row| {
            try table.row(&.{
                row.name,
                @tagName(row.form),
                try out.purityCounts(row.nodes),
                try out.purityCounts(row.well_satellites),
                try out.limit(row.map_max_per_minute),
                row.key,
            });
        }
        try table.finish();
    }
};

/// Per extractor at 100% clock, on a node or satellite of each purity.
const PurityRates = struct {
    impure: Rational,
    normal: Rational,
    pure: Rational,
};

const ResourceSnapshot = struct {
    key: []const u8,
    name: []const u8,
    form: catalog.Form,
    unit: []const u8,
    map_version: []const u8,
    nodes: catalog.PurityCounts,
    well_satellites: catalog.PurityCounts,
    /// Wells with at least one satellite of this resource.
    wells: usize,
    extraction: []const Extraction,
    /// Per minute at 100% clock, with the fastest extractor on every node and
    /// every satellite. Null when water extractors make it unlimited.
    map_max_per_minute: ?Rational,

    const Extraction = struct {
        machine: Ref,
        site: catalog.Site,
        /// On a normal node or satellite, or on water.
        per_minute: Rational,
        /// Null on water, which has no purity.
        per_minute_by_purity: ?PurityRates,
        /// With this extractor on every node or satellite it can stand on.
        /// Null when nothing limits it (water).
        map_per_minute: ?Rational,
    };

    fn text(s: ResourceSnapshot, out: *Output) Error!void {
        try out.heading(s.name, s.key);
        try out.w.print("Form: {s}   Unit: {s}\n", .{ @tagName(s.form), s.unit });
        try out.w.print("\nOn the map (map data version {s}):\n", .{s.map_version});
        var places = try out.table(null);
        try places.row(&.{ "Resource nodes", try out.int(s.nodes.total()), try out.purityWords(s.nodes), "" });
        try places.row(&.{
            "Well satellites",
            try out.int(s.well_satellites.total()),
            try out.purityWords(s.well_satellites),
            if (s.wells > 0) try out.arena.print("in {f}", .{count(s.wells, "well")}) else "",
        });
        try places.finish();

        try out.w.print("\nExtraction at 100% clock speed ({s} per minute):\n", .{s.unit});
        var table = try out.table(&.{ "  Extractor", "Stands on", "Each (impure / normal / pure)", "Whole map" });
        for (s.extraction) |e| {
            const each = if (e.per_minute_by_purity) |r|
                try out.arena.print("{f} / {f} / {f}", .{ r.impure, r.normal, r.pure })
            else
                try out.number(e.per_minute);
            const site = switch (e.site) {
                .node => "resource nodes",
                .well => "well satellites",
                .water => "any deep water",
            };
            try table.row(&.{ try out.arena.print("  {s}", .{e.machine.name}), site, each, try out.limit(e.map_per_minute) });
        }
        try table.finish();
        if (s.map_max_per_minute) |max| {
            try out.w.print("\nMap maximum: {f} {s} per minute, with the fastest extractor on every node and satellite.\n", .{ max, s.unit });
        } else {
            try out.w.print("\nMap maximum: unlimited, since water extractors stand on any deep water.\n", .{});
        }
    }
};

/// A node's position in the game's units (centimeters); z is height.
const Point = struct {
    x: i32,
    y: i32,
    z: i32,

    fn of(position: catalog.Position) Point {
        return .{ .x = position.x, .y = position.y, .z = position.z };
    }
};

/// `fac scout`: places to stand a factory, each with fac's best line from
/// it, the candidates no other beats (`plan.scout`).
const ScoutSnapshot = struct {
    goals: []const PlanSnapshot.GoalRow,
    /// How far either side of a line nodes are in reach: the state's, else
    /// 300 m.
    radius_m: Rational,
    /// Whether the state sets the radius.
    radius_set: bool,
    /// The area places were looked for in (`--near`, `--within`); null for
    /// the whole map.
    near: ?MapPoint,
    within_m: ?Rational,
    /// Places tried (a node of each resource the plan mines), and how many
    /// have a line that covers the supply.
    places: usize,
    covered: usize,
    /// What a candidate must not lose on to every other to stand.
    counts: []const []const u8 = &.{ "fits", "cost_m", "stations", "longest_spur_m", "nearest_factory_m" },
    candidates: []const Row,

    const Row = struct {
        /// Its number in this answer, from 1: cheapest first.
        rank: usize,
        /// The node it stands on, and where: `--origin` or a design's place.
        place_node: []const u8,
        place: MapPoint,
        /// Where its line runs: `--toward` or a design's toward.
        toward: MapPoint,
        fits: bool,
        /// What stops it fitting, each as `fac plan` names it: "power",
        /// a resource for supply, a machine for tier. Empty when it fits.
        binds: []const []const u8,
        cost_m: Rational,
        length_m: Rational,
        spur_m: Rational,
        longest_spur_m: Rational,
        stations: usize,
        /// What joins at the busiest station, per minute.
        most_per_station: Rational,
        /// The resources the line collects, by name.
        resources: []const []const u8,
        power_mw: Rational,
        /// To the nearest factory you built or committed; null with none.
        nearest_factory_m: ?Rational,
        /// The line as `fac plan --toward` gives it.
        transport: PlanSnapshot.TransportRow,
    };

    fn text(s: ScoutSnapshot, out: *Output) Error!void {
        const goals = try out.arena.alloc([]const u8, s.goals.len);
        for (s.goals, goals) |goal, *words| words.* = try PlanSnapshot.goalText(out, goal.per_minute, goal.unit, goal.item.name, .nearest);
        try out.w.print("Scout: places for {s} per minute, each with the line from it that covers the most with least line and spurs, {f} m either side{s}.\n", .{ try PlanSnapshot.listText(out, goals), s.radius_m, if (s.radius_set) "" else " (fac's default; set yours with 'fac state radius')" });
        if (s.near) |p| try out.w.print("Places within {f} m of {f}.\n", .{ s.within_m.?, p });
        try out.w.print("Tried {f}; {d} with a line that covers the supply. ", .{ count(s.places, "place"), s.covered });
        if (s.places == 0) {
            try out.w.writeAll("No candidate: no free node of a resource it mines is there; widen --within or move --near.\n");
            return;
        }
        if (s.candidates.len == 0) {
            try out.w.writeAll("No candidate: a wider radius ('fac state radius') lets a line reach more.\n");
            return;
        }
        try out.w.print("{f} that no other beats on line and spurs, stations, longest spur{s}:\n\n", .{ count(s.candidates.len, "candidate"), if (s.candidates[0].nearest_factory_m != null) ", and nearness to your factories" else "" });
        const near = s.candidates[0].nearest_factory_m != null;
        const headers = [_][]const u8{ "#", "Place", "Toward", "Cost m", "Line m", "Spurs m", "Longest spur m", "Stations", "Collects", "Nearest factory m", "Fits, or what binds" };
        var table = try out.table(if (near) &headers else &(headers[0..9].* ++ headers[10..11].*));
        for (s.candidates) |row| {
            var names: std.ArrayList([]const u8) = .empty;
            for (row.resources) |name| try names.append(out.arena, name);
            const cells = [_][]const u8{
                try out.arena.print("{d}", .{row.rank}),
                try out.arena.print("{f}", .{row.place}),
                try out.arena.print("{f}", .{row.toward}),
                try out.number(row.cost_m),
                try out.number(row.length_m),
                try out.number(row.spur_m),
                try out.number(row.longest_spur_m),
                try out.arena.print("{d}", .{row.stations}),
                try std.mem.join(out.arena, ", ", names.items),
                if (row.nearest_factory_m) |d| try out.number(d) else "",
                if (row.fits) "yes" else try std.mem.join(out.arena, ", ", row.binds),
            };
            try table.row(if (near) &cells else &(cells[0..9].* ++ cells[10..11].*));
        }
        try table.finish();
        try out.w.writeAll("\nTo take one: fac plan <goals> --origin <place> --toward <toward>, or in a design, place and toward.\n");
    }
};

/// `fac scout --events`: the search as JSON lines, each with `event` first.
/// Candidates are numbered from 0 in the order found; `done` lists the
/// front by rank, as `fac scout` gives it.
const ScoutEvents = struct {
    const Start = struct {
        event: []const u8 = "start",
        goals: []const PlanSnapshot.GoalRow,
        radius_m: Rational,
        radius_set: bool,
        near: ?MapPoint,
        within_m: ?Rational,
        /// How many places the search will try.
        places: usize,
    };
    const Place = struct {
        event: []const u8 = "place",
        place_node: []const u8,
        place: MapPoint,
        /// The least a line from here can cost; places go in this order.
        bound_m: Rational,
    };
    const None = struct {
        event: []const u8 = "none",
        place_node: []const u8,
    };
    /// The place's best line: a candidate, with `fac scout`'s row (`rank`
    /// 0, as no rank is known yet).
    const Line = struct {
        candidate: usize,
        row: ScoutSnapshot.Row,

        pub fn jsonStringify(l: Line, jw: anytype) !void {
            try jw.beginObject();
            try jw.field("event", "line");
            try jw.field("candidate", l.candidate);
            inline for (@typeInfo(ScoutSnapshot.Row).@"struct".field_names) |name| {
                if (comptime !std.mem.eql(u8, name, "rank")) try jw.field(name, @field(l.row, name));
            }
            try jw.endObject();
        }
    };
    const Joins = struct {
        event: []const u8 = "joins",
        candidate: usize,
    };
    const Beaten = struct {
        event: []const u8 = "beaten",
        candidate: usize,
        by: usize,
    };
    const Done = struct {
        event: []const u8 = "done",
        places: usize,
        covered: usize,
        /// The front, as candidate numbers, by rank.
        candidates: []const usize,
    };
};

const NodesSnapshot = struct {
    map_version: []const u8,
    /// The point asked for with `--near`, and its radius in meters.
    near: ?MapPoint,
    within_m: ?Rational,
    nodes: []const Row,
    /// Per resource among the listed nodes, in name order.
    totals: []const Total,

    const Row = struct {
        id: []const u8,
        resource: Ref,
        unit: []const u8,
        purity: catalog.Purity,
        site: catalog.Site,
        /// The well's core, for a well satellite.
        well: ?[]const u8,
        position: Point,
        /// Horizontal, from the `--near` point, rounded down to the centimeter.
        distance_m: ?Rational,
        /// The fastest extractor that stands here, and what it yields at 100%.
        fastest: ?Ref,
        per_minute: Rational,
    };

    const Total = struct {
        resource: Ref,
        unit: []const u8,
        nodes: catalog.PurityCounts,
        well_satellites: catalog.PurityCounts,
        /// The listed nodes' `per_minute`, summed.
        per_minute: Rational,
    };

    fn text(s: NodesSnapshot, out: *Output) Error!void {
        if (s.near) |p| {
            try out.w.print("Nodes within {f} m of {f} / {f}, nearest first.", .{ s.within_m.?, MapNumber{ .value = p.x }, MapNumber{ .value = p.y } });
        } else {
            try out.w.print("{f} listed.", .{count(s.nodes.len, "node")});
        }
        try out.w.print(" Map data version {s}.\n", .{s.map_version});
        if (s.nodes.len == 0) {
            try out.w.writeAll("No nodes match.\n");
            return;
        }
        try out.w.writeAll("Positions are as the map shows them; distances are in meters. Rates are per\nminute at 100% clock with the fastest extractor.\n\n");
        var table = if (s.near != null)
            try out.table(&.{ "Distance", "Resource", "Purity", "Site", "Fastest extractor", "Per minute", "Position", "Height", "Id" })
        else
            try out.table(&.{ "Resource", "Purity", "Site", "Fastest extractor", "Per minute", "Position", "Height", "Id" });
        for (s.nodes) |row| {
            const cells = [_][]const u8{
                if (row.distance_m) |d| try out.number(d) else "",
                row.resource.name,
                @tagName(row.purity),
                @tagName(row.site),
                if (row.fastest) |f| f.name else "-",
                try out.number(row.per_minute),
                try out.arena.print("{f} / {f}", .{ MapNumber{ .value = row.position.x }, MapNumber{ .value = row.position.y } }),
                try out.arena.print("{f}", .{MapNumber{ .value = row.position.z }}),
                row.id,
            };
            try table.row(if (s.near != null) &cells else cells[1..]);
        }
        try table.finish();

        try out.w.writeAll("\nTotals (impure/normal/pure):\n");
        var totals = try out.table(null);
        for (s.totals) |t| {
            try totals.row(&.{
                t.resource.name,
                try out.arena.print("{f}", .{count(t.nodes.total(), "node")}),
                try out.purityCounts(t.nodes),
                try out.arena.print("{f}", .{count(t.well_satellites.total(), "well satellite")}),
                try out.purityCounts(t.well_satellites),
                try out.arena.print("{f} {s} per minute", .{ t.per_minute, t.unit }),
            });
        }
        try totals.finish();
    }
};

/// The state a log replays to (`fac state show`).
const StateSnapshot = struct {
    path: []const u8,
    /// Whether the log exists; a missing log is an empty one.
    exists: bool,
    /// Events in the log, and how many were replayed (all, without `--at`).
    events: usize,
    replayed: usize,
    tier: ?u8,
    power_mw: ?Rational,
    belt: ?u8,
    pipe: ?u8,
    origin: ?MapPoint,
    radius_m: ?Rational,
    /// In id order.
    claimed: []const ClaimedNode,
    /// In name order.
    unlocked: []const Ref,
    /// The lines built and still in effect, in log order. Plans count
    /// their power and nodes as spent.
    built: []const BuiltLine,
    /// What the built lines draw at most, in MW; 0 with none.
    built_power_mw: Rational,
    /// The budget less `built_power_mw`: below 0 when they draw more.
    /// Null without a budget.
    power_left_mw: ?Rational,
    /// The nodes the built lines stand on, in id order: no plan uses them.
    built_nodes: []const ClaimedNode,
    /// The committed plans not yet built in full, in log order: the last
    /// is the latest, which `fac state built` alone logs.
    committed: []const CommittedPlan,
    /// The built lines and committed plans by factory, a place and goals:
    /// by place, then goals, each in the order first listed in `built`,
    /// then in `committed`.
    factories: []const Factory,

    /// What is freed of built factories' output for other factories and
    /// still in effect, in log order: a plan of another factory takes it
    /// first.
    freed: []const Freed,

    const Freed = struct {
        /// What is freed, each item at its rate.
        items: []const ItemFlow,
        /// The goals of the factory it comes from.
        from: []const ItemFlow,
        /// Where that factory was planned; null for lines logged with no
        /// origin, which are of the factory of their goals at any place.
        origin: ?MapPoint,
    };

    /// A factory: the lines planned at one place for the same goals at the
    /// same rates. Its goals are what it makes, its net output.
    const Factory = struct {
        /// Where its lines were planned; null for lines logged with no
        /// origin, which are of the factory of their goals at any place.
        origin: ?MapPoint,
        /// What it makes, in the order first logged.
        goals: []const ItemFlow,
        /// Its built lines, as indexes into `built`, in log order.
        built: []const usize,
        /// Its committed plans, as indexes into `committed`, in log order.
        committed: []const usize,
    };

    const CommittedPlan = struct {
        /// What it makes, in the order committed.
        goals: []const ItemFlow,
        /// What it draws at most, in MW, as committed.
        power_mw: Rational,
        /// What it still holds from every other plan, in MW: `power_mw`
        /// less what the lines built of it since draw, at least 0.
        held_power_mw: Rational,
        /// The ids of the nodes its extractors stand on, as committed.
        nodes: []const []const u8,
        /// How many of `nodes` it still holds: those no built line stands on.
        held_nodes: usize,
        /// Its steps, as committed, each `committed`, or `built` once
        /// lines built of its factory since run the step in full.
        steps: []const CommittedStepRow,
        /// Where it was planned: the state's origin when committed; null
        /// when the state set none.
        origin: ?MapPoint,
        /// What its steps take of what other factories free, by the
        /// factory it comes from, as committed; empty when none. Until
        /// lines of its factory take it over, no other plan takes it.
        takes: []const Freed,
        /// Its byproduct picks, passes, and floor sides, as logged.
        choices: ChoicesRow = .{},
    };

    const CommittedStepRow = struct {
        /// The part this step is, as `fac plan` names it.
        part: []const u8,
        state: PlanSnapshot.PartState,
        recipe: Ref,
        machine: Ref,
        machines: u32,
        clock_percent: Rational,
    };

    /// A line's `state.Choices`, by name.
    const ChoicesRow = struct {
        byproducts: []const PickRow = &.{},
        passed: []const Ref = &.{},
        /// Items the factory takes in, made elsewhere (`--import`).
        imported: []const Ref = &.{},
        in: ?state.Side = null,
        out: ?state.Side = null,
        /// Which way the factory's transport line runs from its origin.
        toward: ?MapPoint = null,
        /// How its floor is laid out (`--pack`, `fac state pack`); null
        /// for none chosen.
        pack: ?state.Packing = null,

        const PickRow = struct { item: Ref, handling: []const u8 };

        fn of(arena: Allocator, c: Catalog, choices: state.Choices) Allocator.Error!ChoicesRow {
            const picks = try arena.alloc(PickRow, choices.picks.len);
            for (picks, choices.picks) |*row, pick| {
                var buffer: [32]u8 = undefined;
                row.* = .{ .item = .of(c.items[pick.item]), .handling = try arena.dupe(u8, pick.handling.text(&buffer)) };
            }
            const passed = try arena.alloc(Ref, choices.passed.len);
            for (passed, choices.passed) |*ref, item| ref.* = .of(c.items[item]);
            const imported = try arena.alloc(Ref, choices.imported.len);
            for (imported, choices.imported) |*ref, item| ref.* = .of(c.items[item]);
            return .{ .byproducts = picks, .passed = passed, .imported = imported, .in = choices.in, .out = choices.out, .toward = choices.toward, .pack = choices.pack };
        }

        /// `Water recycle+sink; pass Iron Ore; in north`, or empty.
        fn text(row: ChoicesRow, out: *Output) Error![]const u8 {
            var parts: std.ArrayList([]const u8) = .empty;
            for (row.byproducts) |pick| try parts.append(out.arena, try out.arena.print("{s} {s}", .{ pick.item.name, pick.handling }));
            if (row.passed.len > 0) {
                const names = try out.arena.alloc([]const u8, row.passed.len);
                for (names, row.passed) |*name, ref| name.* = ref.name;
                try parts.append(out.arena, try out.arena.print("pass {s}", .{try std.mem.join(out.arena, ", ", names)}));
            }
            if (row.imported.len > 0) {
                const names = try out.arena.alloc([]const u8, row.imported.len);
                for (names, row.imported) |*name, ref| name.* = ref.name;
                try parts.append(out.arena, try out.arena.print("import {s}", .{try std.mem.join(out.arena, ", ", names)}));
            }
            if (row.in) |side| try parts.append(out.arena, try out.arena.print("in {t}", .{side}));
            if (row.out) |side| try parts.append(out.arena, try out.arena.print("out {t}", .{side}));
            if (row.toward) |point| try parts.append(out.arena, try out.arena.print("toward {f}", .{point}));
            if (row.pack) |packing| try parts.append(out.arena, try out.arena.print("pack {t}", .{packing}));
            return std.mem.join(out.arena, "; ", parts.items);
        }
    };

    const BuiltLine = struct {
        /// What it makes, in the order logged.
        goals: []const ItemFlow,
        /// What it draws at most, in MW.
        power_mw: Rational,
        /// The ids of the nodes its extractors stand on, in the order the
        /// plan picked them.
        nodes: []const []const u8,
        /// What share of the plan of `goals` the line is.
        share: Share,
        /// The ids of the parts of the plan of `goals` logged built, as
        /// typed with `--part`; empty unless `share` is `parts`.
        parts: []const []const u8,
        /// What the parts make, when `parts` is not empty; null otherwise,
        /// as the line makes its goals.
        makes: ?[]const ItemFlow,
        /// Its steps, as planned when logged; null for a line logged before
        /// fac recorded steps, which no later plan builds on.
        steps: ?[]const BuiltStepRow,
        /// Where it was planned: the state's origin when logged; null when
        /// the state set none, and for a line logged before fac recorded
        /// places, which is of the factory of its goals at any place.
        origin: ?MapPoint,
        /// What its steps take of other lines' output freed for other
        /// goals, by the line it comes from, which no later plan takes
        /// again; empty when none.
        takes: []const Freed,
        /// Its byproduct picks, passes, and floor sides, as logged.
        choices: ChoicesRow = .{},
    };

    /// `whole`: the plan, logged with nothing of it built; `parts`: the
    /// parts typed with `--part`; `rest`: what was left of the plan once
    /// some of its parts were built.
    const Share = enum { whole, parts, rest };

    const BuiltStepRow = struct {
        /// The part this step is, as `fac plan` names it.
        part: []const u8,
        recipe: Ref,
        machine: Ref,
        /// Whole machines, all at `clock_percent`.
        machines: u32,
        clock_percent: Rational,
    };

    const ClaimedNode = struct {
        id: []const u8,
        resource: Ref,
        purity: catalog.Purity,
        site: catalog.Site,
        position: Point,
        /// Horizontal, from the origin, rounded down to the centimeter;
        /// null without an origin.
        distance_m: ?Rational,
    };

    fn text(s: StateSnapshot, out: *Output) Error!void {
        try writeSafe(out.w, s.path);
        if (!s.exists) {
            try out.w.writeAll(" does not exist yet, so nothing is set.\n\n");
        } else if (s.replayed == s.events) {
            try out.w.print(": {f}.\n\n", .{count(s.events, "event")});
        } else {
            try out.w.print(": replayed {d} of {f}.\n\n", .{ s.replayed, count(s.events, "event") });
        }
        const not_set = "not set";
        var limits = try out.table(&.{ "Tier", if (s.tier) |t| try out.int(t) else not_set });
        const power = if (s.power_mw) |p| try out.arena.print("{f} MW", .{p}) else not_set;
        try limits.row(&.{ "Power", if (s.built.len == 0) power else if (s.power_left_mw) |left| switch (left.order(.zero)) {
            .lt => try out.arena.print("{s}, up to {f} MW built, {f} MW over", .{ power, s.built_power_mw, try left.neg() }),
            else => try out.arena.print("{s}, up to {f} MW built, {f} MW left", .{ power, s.built_power_mw, left }),
        } else try out.arena.print("{s}, up to {f} MW built", .{ power, s.built_power_mw }) });
        try limits.row(&.{ "Belt", if (s.belt) |mk| try out.arena.print("Mk {d}", .{mk}) else not_set });
        try limits.row(&.{ "Pipe", if (s.pipe) |mk| try out.arena.print("Mk {d}", .{mk}) else not_set });
        try limits.row(&.{ "Origin", if (s.origin) |p| try out.arena.print("{f}", .{p}) else not_set });
        try limits.row(&.{ "Radius", if (s.radius_m) |r| try out.arena.print("{f} m", .{r}) else not_set });
        try limits.finish();

        try nodesText(out, "Claimed nodes", s.claimed, s.origin != null);
        if (s.built.len == 0) {
            try out.w.writeAll("\nBuilt lines: none.\n");
        } else {
            try out.w.print("\nBuilt lines ({d}), up to {f} MW in all; what they make is spoken for, but a plan of their goals from the same origin builds on their parts and plans only the rest:\n", .{ s.built.len, s.built_power_mw });
            var table = try out.table(null);
            for (s.built) |line| {
                const goals = try out.arena.alloc([]const u8, line.goals.len);
                for (line.goals, goals) |goal, *words| words.* = try PlanSnapshot.goalText(out, goal.per_minute, goal.unit, goal.item.name, .nearest);
                const share = switch (line.share) {
                    // Logged before fac recorded parts: no plan builds on it.
                    .whole => if (line.steps == null) "whole plan, no parts recorded" else "whole plan",
                    .rest => "rest of the plan",
                    .parts => try out.arena.print("part {s}", .{try std.mem.join(out.arena, ", ", line.parts)}),
                };
                try table.row(&.{
                    try placeText(out, line.origin),
                    try out.arena.print("{s} per minute", .{try PlanSnapshot.listText(out, goals)}),
                    try takesText(out, share, line.takes),
                    try out.arena.print("up to {f} MW", .{line.power_mw}),
                    try out.arena.print("{f}", .{count(line.nodes.len, "node")}),
                    try line.choices.text(out),
                });
            }
            try table.finish();
            try nodesText(out, "Nodes built on, which no plan uses", s.built_nodes, s.origin != null);
        }
        if (s.committed.len > 0) {
            try out.w.print("\nCommitted plans ({d}), to build next; each holds what is left of its power and nodes from every other plan, and 'fac state built' alone logs the latest:\n", .{s.committed.len});
            var table = try out.table(null);
            for (s.committed) |line| {
                const goals = try out.arena.alloc([]const u8, line.goals.len);
                for (line.goals, goals) |goal, *words| words.* = try PlanSnapshot.goalText(out, goal.per_minute, goal.unit, goal.item.name, .nearest);
                try table.row(&.{
                    try placeText(out, line.origin),
                    try out.arena.print("{s} per minute", .{try PlanSnapshot.listText(out, goals)}),
                    try out.arena.print("up to {f} MW, {f}", .{ line.power_mw, count(line.nodes.len, "node") }),
                    try out.arena.print("holding up to {f} MW, {f}", .{ line.held_power_mw, count(line.held_nodes, "node") }),
                    try line.choices.text(out),
                });
            }
            try table.finish();
        }
        if (s.factories.len > 0) {
            try out.w.print("\nParts by factory ({d}), by place, then goals; a plan of the same goals from the same origin builds on its built parts:\n", .{s.factories.len});
            for (s.factories) |factory| {
                const goals = try out.arena.alloc([]const u8, factory.goals.len);
                for (factory.goals, goals) |goal, *words| words.* = try PlanSnapshot.goalText(out, goal.per_minute, goal.unit, goal.item.name, .nearest);
                const where = if (factory.origin) |point| try out.arena.print("At {f}", .{point}) else "With no origin logged, so at every origin";
                try out.w.print("  {s}: {s} per minute\n", .{ where, try PlanSnapshot.listText(out, goals) });
                // Indented under the factory: an empty first cell.
                var rows = try out.table(null);
                for (factory.built) |index| {
                    const steps = s.built[index].steps orelse {
                        try rows.row(&.{ "", "built", "whole plan, no parts recorded", "" });
                        continue;
                    };
                    for (steps) |step| try rows.row(&.{
                        "",
                        "built",
                        step.part,
                        try out.arena.print("{d} x {s} at {f}%", .{ step.machines, step.machine.name, step.clock_percent }),
                    });
                }
                // A committed step built in full is built by lines of its
                // factory, which may have no origin and show elsewhere.
                for (factory.committed) |index| for (s.committed[index].steps) |step| try rows.row(&.{
                    "",
                    if (step.state == .built) "committed, built" else "committed",
                    step.part,
                    try out.arena.print("{d} x {s} at {f}%", .{ step.machines, step.machine.name, step.clock_percent }),
                });
                try rows.finish();
            }
        }
        if (s.freed.len > 0) {
            try out.w.print("\nFreed for other factories ({d}): another factory's plan takes it first, up to what its factory makes:\n", .{s.freed.len});
            var table = try out.table(null);
            for (s.freed) |row| {
                const items = try out.arena.alloc([]const u8, row.items.len);
                for (row.items, items) |goal, *words| words.* = try PlanSnapshot.goalText(out, goal.per_minute, goal.unit, goal.item.name, .nearest);
                const goals = try out.arena.alloc([]const u8, row.from.len);
                for (row.from, goals) |goal, *words| words.* = try PlanSnapshot.goalText(out, goal.per_minute, goal.unit, goal.item.name, .nearest);
                try table.row(&.{
                    try out.arena.print("{s} per minute", .{try PlanSnapshot.listText(out, items)}),
                    try out.arena.print("from the factory for {s}", .{try PlanSnapshot.listText(out, goals)}),
                    if (row.origin) |at| try out.arena.print("at {f}", .{at}) else "no origin logged",
                });
            }
            try table.finish();
        }
        if (s.unlocked.len == 0) {
            try out.w.writeAll("\nUnlocked alternate recipes: none.\n");
        } else {
            try out.w.print("\nUnlocked alternate recipes ({d}):\n", .{s.unlocked.len});
            var table = try out.table(null);
            for (s.unlocked) |recipe| try table.row(&.{ recipe.name, recipe.key });
            try table.finish();
        }
    }
};

/// Where a line was planned, as `fac state show` lists it.
fn placeText(out: *Output, origin: ?MapPoint) Error![]const u8 {
    return if (origin) |point| try out.arena.print("at {f}", .{point}) else "no origin logged";
}

/// A built line's share, then what it takes of freed output, by factory:
/// `whole plan, takes 5 Iron Rod from the factory for 10 Iron Rod at
/// -104,000 / -203,000`.
fn takesText(out: *Output, share: []const u8, takes: []const StateSnapshot.Freed) Error![]const u8 {
    var text = share;
    for (takes) |taken| {
        const goals = try out.arena.alloc([]const u8, taken.from.len);
        for (taken.from, goals) |goal, *words| words.* = try PlanSnapshot.goalText(out, goal.per_minute, goal.unit, goal.item.name, .nearest);
        text = try out.arena.print("{s}, takes {s} from the factory for {s} {s}", .{ text, try PlanSnapshot.flowList(out, taken.items), try PlanSnapshot.listText(out, goals), try placeText(out, taken.origin) });
    }
    return text;
}

/// A list of nodes under `title`, with meters from the origin when there
/// is one, or "none".
fn nodesText(out: *Output, title: []const u8, nodes: []const StateSnapshot.ClaimedNode, origin: bool) Error!void {
    if (nodes.len == 0) {
        try out.w.print("\n{s}: none.\n", .{title});
        return;
    }
    try out.w.print("\n{s} ({d}){s}:\n", .{ title, nodes.len, if (origin) ", with meters from the origin" else "" });
    var table = try out.table(null);
    for (nodes) |node| {
        try table.row(&.{
            node.resource.name,
            @tagName(node.purity),
            @tagName(node.site),
            try out.arena.print("{f}", .{MapPoint{ .x = node.position.x, .y = node.position.y }}),
            if (node.distance_m) |d| try out.number(d) else "",
            node.id,
        });
    }
    try table.finish();
}

/// What a `state` command that logs an event did.
const LoggedSnapshot = struct {
    path: []const u8,
    /// False when the event would change nothing, so it was not logged.
    logged: bool,
    /// The event's number in the log, when logged.
    number: ?usize,
    /// As the log writes it.
    event: []const u8,
    /// For an undo, the number of the event it cancels, as `state log`
    /// gives it, and that event's log line.
    undoes: ?usize,
    undone_event: ?[]const u8,
    /// For a commit, what it holds; for a line built of a committed
    /// plan, what is left of that plan. Null otherwise.
    note: ?[]const u8,

    fn text(s: LoggedSnapshot, out: *Output) Error!void {
        if (s.number) |number| {
            try out.w.print("Logged event {d} to ", .{number});
            try writeSafe(out.w, s.path);
            try out.w.print(": {s}", .{s.event});
            if (s.undoes) |n| try out.w.print(", which cancels event {d}: {s}", .{ n, s.undone_event.? });
        } else {
            try out.w.writeAll("No change, so nothing was logged: ");
            try writeSafe(out.w, s.path);
            try out.w.print(" already says {s}.", .{s.event});
        }
        try out.w.writeByte('\n');
        if (s.note) |note| try out.w.print("{s}\n", .{note});
    }
};

/// A log's events (`fac state log`).
const EventsSnapshot = struct {
    path: []const u8,
    exists: bool,
    events: []const Row,

    const Row = struct {
        /// From 1, counting events only, not blank or comment lines.
        number: usize,
        /// As the log writes it.
        event: []const u8,
        /// For an undo, the event it cancels; null when there was none.
        undoes: ?usize,
        /// The undo that cancels this event, if one does.
        undone_by: ?usize,
    };

    fn text(s: EventsSnapshot, out: *Output) Error!void {
        try writeSafe(out.w, s.path);
        if (!s.exists) {
            try out.w.writeAll(" does not exist yet: no events.\n");
            return;
        }
        try out.w.print(": {f}.\n", .{count(s.events.len, "event")});
        var table = try out.table(null);
        for (s.events) |row| {
            const note = if (row.undoes) |n|
                try out.arena.print("undoes {d}", .{n})
            else if (std.mem.eql(u8, row.event, "undo"))
                "nothing to undo"
            else if (row.undone_by) |n|
                try out.arena.print("undone by {d}", .{n})
            else
                "";
            try table.row(&.{ try out.int(row.number), row.event, note });
        }
        try table.finish();
    }
};

/// `fac world`: every factory in the state, as fac lays it out.
const WorldSnapshot = struct {
    path: []const u8,
    exists: bool,
    /// The power budget, and what built lines draw at most, in MW.
    power_mw: ?Rational,
    built_power_mw: Rational,
    factories: []const Row,
    /// Across every factory: power against the budget, and each item's
    /// net once each factory's outputs meet the others' inputs.
    balance: BalanceRow,
    /// The train lines drawn between factories (`fac state rail`), by
    /// number.
    rails: []const RailRow = &.{},

    const Status = enum { built, committed, part_built };

    const RailRow = struct {
        number: u32,
        /// Its stops in order, by factory number; null where the factory
        /// it names is no longer in the world.
        stops: []const ?usize,
        trains: u8,
        /// The points its legs are dragged through: leg 1 from the first
        /// stop to the second.
        via: []const struct { leg: u32, at: MapPoint },
        /// What each car does at each stop (a stop of the line, from 1).
        cars: []const struct { car: u8, stop: u32, job: enum { load, unload }, item: Ref },
    };

    const BalanceRow = struct {
        power: PowerRow,
        /// Every item a factory makes, leaves, or takes in, in key order.
        items: []const ItemRow,

        const PowerRow = struct {
            budget_mw: ?Rational,
            /// What built lines draw at most, and the latest committed plan
            /// of each factory.
            built_mw: Rational,
            committed_mw: Rational,
            /// The budget less both; negative when they draw more. Null
            /// with no budget.
            spare_mw: ?Rational,
        };

        const ItemRow = struct {
            item: Ref,
            unit: []const u8,
            /// `short`: taken in beyond what is made, so make it elsewhere;
            /// `unprocessed`: made beyond what is taken, some of it a
            /// byproduct or pass-through; `unused`: a goal no other factory
            /// takes; `balanced`; `kept`: only stored or sunk.
            status: balance.Status,
            /// Made as goals; left on the world's belts (byproducts,
            /// surplus, pass-through); taken in.
            made_per_minute: Rational,
            left_per_minute: Rational,
            taken_per_minute: Rational,
            /// Off the belts, into storage and the sink.
            stored_per_minute: Rational,
            sunk_per_minute: Rational,
            /// Made plus left less taken.
            net_per_minute: Rational,
            /// The factories, by number, that make or leave it, and that take
            /// it in.
            makers: []const usize,
            takers: []const usize,
        };
    };

    const Row = struct {
        /// From 1, in the order `state show` lists factories.
        number: usize,
        /// Where it was planned; null for lines logged with no origin.
        place: ?MapPoint,
        goals: []const ItemFlow,
        /// `built`: its lines cover it; `committed`: planned, nothing
        /// built; `part_built`: committed, with lines built since.
        status: Status,
        built_lines: usize,
        committed_plans: usize,
        /// What its built lines draw at most, in MW, and the nodes they
        /// stand on, by id.
        built_power_mw: Rational,
        nodes: []const []const u8,
        /// Its latest committed plan's draw at most, in MW, and the nodes
        /// it picked, by id; null when none is in effect.
        committed_power_mw: ?Rational,
        committed_nodes: []const []const u8,
        /// Its choices, as its latest line keeps them.
        choices: StateSnapshot.ChoicesRow,
        /// Its transport line as fac plans it now; null with none.
        transport: ?PlanSnapshot.TransportRow,
        /// Its floor, as `fac layout floor` gives it, planned as built:
        /// whole, its own lines left out of the state. Null with no place.
        floor: ?FloorSnapshot,
    };

    fn text(s: WorldSnapshot, out: *Output) Error!void {
        const w = out.w;
        try w.writeAll("World in ");
        try writeSafe(w, s.path);
        if (s.factories.len == 0) {
            try w.writeAll(": no factories yet; 'fac state commit' and 'fac state built' add them.\n");
            return;
        }
        try w.print(": {d} {s}, up to {f} MW built", .{ s.factories.len, if (s.factories.len == 1) "factory" else "factories", s.built_power_mw });
        if (s.power_mw) |budget| try w.print(" of {f} MW", .{budget});
        try w.writeAll(".\n");
        for (s.factories) |f| {
            const goals = try out.arena.alloc([]const u8, f.goals.len);
            for (f.goals, goals) |goal, *words| words.* = try PlanSnapshot.goalText(out, goal.per_minute, goal.unit, goal.item.name, .nearest);
            const where = if (f.place) |point| try out.arena.print("at {f}", .{point}) else "with no place logged";
            const status = switch (f.status) {
                .built => "built",
                .committed => "committed",
                .part_built => "committed, part built",
            };
            try w.print("\n{d}. {s} per minute {s}: {s}.\n", .{ f.number, try PlanSnapshot.listText(out, goals), where, status });
            if (f.floor) |fl| {
                const cell = fl.cell_m;
                try w.print("   Floor {d} x {d} m on {d} foundations, in {t}, out {t}", .{ fl.width * cell, fl.height * cell, fl.foundations, fl.in, fl.out });
                // How it is laid out, when not in columns or the factory
                // keeps a packing of its own (`fac state pack`).
                const kept = f.choices.pack != null;
                if (fl.placed_by != .columns or kept) try w.print(", {s}{s}", .{ switch (fl.placed_by) {
                    .columns => "in columns",
                    .spine => "on a bus spine",
                    .anneal => "packed by annealing",
                    .spring => "pulled together by springs",
                }, if (!kept) "" else if (std.mem.eql(u8, @tagName(f.choices.pack.?), @tagName(fl.placed_by))) ", as the factory keeps it" else try out.arena.print(", since its packing, {t}, found no floor that routes", .{f.choices.pack.?}) });
                var outs: std.ArrayList([]const u8) = .empty;
                for (fl.outputs) |t| try outs.append(out.arena, try PlanSnapshot.goalText(out, t.per_minute, t.unit, t.item.name, .nearest));
                if (outs.items.len > 0) try w.print("; out: {s}", .{try PlanSnapshot.listText(out, outs.items)});
                try w.writeAll(".\n");
            }
            if (f.transport) |t| try w.print("   Line toward {f}: {f} m of line and {f} m of spurs, {f}.\n", .{ t.toward, t.length_m, t.spur_m, count(t.stations.len, "station") });
            if (f.built_lines > 0) try w.print("   Built: {f}, up to {f} MW, {f}.\n", .{ count(f.built_lines, "line"), f.built_power_mw, count(f.nodes.len, "node") });
            if (f.committed_power_mw) |mw| try w.print("   Committed: up to {f} MW, {f}.\n", .{ mw, count(f.committed_nodes.len, "node") });
        }
        if (s.rails.len > 0) try w.writeAll("\nTrain lines:\n");
        for (s.rails) |r| {
            try w.print("  Line {d}: factor{s}", .{ r.number, if (r.stops.len == 1) "y" else "ies" });
            for (r.stops, 0..) |stop, k| {
                if (k > 0) try w.writeAll(if (k == r.stops.len - 1) " and" else ",");
                if (stop) |n| try w.print(" {d}", .{n}) else try w.writeAll(" (gone)");
            }
            try w.print(", round and back; {f}, {f}", .{ count(r.trains, "train"), count(r.cars.len, "car job") });
            if (r.via.len > 0) try w.print(", {f} dragged", .{count(r.via.len, "leg")});
            try w.writeAll(".\n");
        }
        try s.balanceText(out);
    }

    fn balanceText(s: WorldSnapshot, out: *Output) Error!void {
        const w = out.w;
        const b = s.balance;
        try w.writeAll("\nBalance across the world, per minute:\n");
        try w.print("  Power: up to {f} MW built and {f} MW committed", .{ b.power.built_mw, b.power.committed_mw });
        if (b.power.spare_mw) |spare| {
            if (spare.order(.zero) == .lt) {
                try w.print(" of {f} MW: {f} MW short.\n", .{ b.power.budget_mw.?, try spare.neg() });
            } else try w.print(" of {f} MW: {f} MW spare.\n", .{ b.power.budget_mw.?, spare });
        } else try w.writeAll("; your state sets no power budget ('fac state power').\n");
        if (b.items.len == 0) return;
        var table = try out.table(null);
        for ([_]balance.Status{ .short, .unprocessed, .unused, .balanced, .kept }) |status| {
            for (b.items) |row| {
                if (row.status != status) continue;
                try table.row(&.{ @tagName(status), row.item.name, try balanceWords(out, row) });
            }
        }
        try table.finish();
    }

    /// `60 made by factory 1, 90 taken in by factory 2: 30 short, make it
    /// elsewhere`, and the like.
    fn balanceWords(out: *Output, row: BalanceRow.ItemRow) Error![]const u8 {
        const a = out.arena;
        const m3 = std.mem.eql(u8, row.unit, catalog.Form.liquid.unit());
        const Amount = struct {
            rate: Rational,
            m3: bool,
            pub fn format(x: @This(), w: *Writer) Writer.Error!void {
                try w.print("{f}{s}", .{ x.rate, if (x.m3) " m3" else "" });
            }
        };
        var parts: std.ArrayList([]const u8) = .empty;
        if (row.made_per_minute.isPositive()) try parts.append(a, try a.print("{f} made by {s}", .{ Amount{ .rate = row.made_per_minute, .m3 = m3 }, try numbersText(a, row.makers) }));
        if (row.left_per_minute.isPositive()) try parts.append(a, try a.print("{f} left over{s}", .{ Amount{ .rate = row.left_per_minute, .m3 = m3 }, if (row.made_per_minute.isPositive()) "" else try a.print(" by {s}", .{try numbersText(a, row.makers)}) }));
        if (row.taken_per_minute.isPositive()) try parts.append(a, try a.print("{f} taken in by {s}", .{ Amount{ .rate = row.taken_per_minute, .m3 = m3 }, try numbersText(a, row.takers) }));
        if (row.stored_per_minute.isPositive()) try parts.append(a, try a.print("{f} stored", .{Amount{ .rate = row.stored_per_minute, .m3 = m3 }}));
        if (row.sunk_per_minute.isPositive()) try parts.append(a, try a.print("{f} sunk", .{Amount{ .rate = row.sunk_per_minute, .m3 = m3 }}));
        const joined = try std.mem.join(a, ", ", parts.items);
        return switch (row.status) {
            .short => a.print("{s}: {f} short, make it elsewhere", .{ joined, Amount{ .rate = try row.net_per_minute.neg(), .m3 = m3 } }),
            .unprocessed => a.print("{s}: {f} over, nothing takes it", .{ joined, Amount{ .rate = row.net_per_minute, .m3 = m3 } }),
            .unused => a.print("{s}: no other factory takes it", .{joined}),
            .balanced, .kept => joined,
        };
    }

    /// `factory 2`, `factories 1 and 3`, `factories 1, 2, and 4`.
    fn numbersText(a: Allocator, numbers: []const usize) Allocator.Error![]const u8 {
        if (numbers.len == 1) return a.print("factory {d}", .{numbers[0]});
        var words: std.ArrayList(u8) = .empty;
        try words.appendSlice(a, "factories ");
        for (numbers, 0..) |n, k| {
            if (k > 0) try words.appendSlice(a, if (k == numbers.len - 1) (if (numbers.len == 2) " and " else ", and ") else ", ");
            try words.print(a, "{d}", .{n});
        }
        return words.items;
    }
};

/// An item and a rate per minute, in its unit.
const ItemFlow = struct {
    item: Ref,
    unit: []const u8,
    per_minute: Rational,
};

/// What it takes to put an item in the AWESOME Sink (`plan.sinkOf`):
/// `as_is` for `points` an item; `process` through `recipe` in `machine`,
/// which makes `makes`, all of which sink; or `cannot`.
const SinkRow = struct {
    item: Ref,
    sink: enum { as_is, process, cannot },
    points: ?u32,
    recipe: ?Ref,
    machine: ?Ref,
    makes: []const Ref,

    fn of(arena: Allocator, c: Catalog, d: resolve.Defaults, item: catalog.ItemIndex) Allocator.Error!SinkRow {
        return switch (plan.sinkOf(c, d, item)) {
            .points => |points| .{ .item = .of(c.items[item]), .sink = .as_is, .points = points, .recipe = null, .machine = null, .makes = &.{} },
            .cannot => .{ .item = .of(c.items[item]), .sink = .cannot, .points = null, .recipe = null, .machine = null, .makes = &.{} },
            .process => |index| process: {
                const recipe = c.recipes[index];
                const makes = try arena.alloc(Ref, recipe.outputs.len);
                for (makes, recipe.outputs) |*ref, output| ref.* = .of(c.items[output.item]);
                break :process .{ .item = .of(c.items[item]), .sink = .process, .points = null, .recipe = .of(recipe), .machine = .of(c.machines[recipe.machine]), .makes = makes };
            },
        };
    }

    /// `Heavy Oil Residue: not as is; Petroleum Coke in a Refinery first`.
    fn text(row: SinkRow, out: *Output) Error![]const u8 {
        return switch (row.sink) {
            .as_is => out.arena.print("{s}: as is, {d} points each", .{ row.item.name, row.points.? }),
            .cannot => out.arena.print("{s}: cannot be sunk; export it or use it", .{row.item.name}),
            .process => out.arena.print("{s}: not as is; run {s} in a {s} first", .{ row.item.name, row.recipe.?.name, row.machine.?.name }),
        };
    }
};

/// A byproduct and where it goes: `made_per_minute` is `recycled` plus
/// `leaving` plus `extra`.
const ByproductRow = struct {
    item: Ref,
    unit: []const u8,
    made_per_minute: Rational,
    /// Used again in the factory.
    recycled_per_minute: Rational,
    /// Leaving by `to`, since recycle is not picked.
    leaving_per_minute: Rational,
    /// Recycled but beyond what the factory uses: it overflows from the
    /// start.
    extra_per_minute: Rational,
    /// The picks, `recycle+sink` and the like.
    handling: []const u8,
    /// Where what leaves goes first: export, store, or sink; null when
    /// recycled.
    to: ?[]const u8,
    /// Where the overflow goes when the first way backs up: storage
    /// fills, and a recycled byproduct backs up whenever its user takes
    /// less. Null when nothing takes it, and the line can stop.
    overflow: ?[]const u8,
    /// With sink picked: what it takes to sink it.
    sink: ?SinkRow,

    fn of(arena: Allocator, c: Catalog, d: resolve.Defaults, made: resolve.ItemRate, r: resolve.Resolution) Error!ByproductRow {
        const item = c.items[made.item];
        const h = d.handlingOf(made.item);
        var leaving = Rational.zero;
        for (r.exported) |out| {
            if (out.item == made.item) leaving = try leaving.add(out.per_minute);
        }
        var surplus = Rational.zero;
        for (r.surplus) |out| {
            if (out.item == made.item) surplus = try surplus.add(out.per_minute);
        }
        // What leaves can be more than this step's share when other makers
        // add to it: never below zero.
        const extra = try surplus.sub(leaving);
        const recycled = try made.per_minute.sub(surplus);
        var buffer: [32]u8 = undefined;
        const first = if (h.recycle) null else h.destination();
        const overflow = if (h.recycle) h.destination() else if (first) |f| h.after(f) else null;
        return .{
            .item = .of(item),
            .unit = item.form.unit(),
            .made_per_minute = made.per_minute,
            .recycled_per_minute = if (recycled.isPositive()) recycled else .zero,
            .leaving_per_minute = leaving,
            .extra_per_minute = if (extra.isPositive()) extra else .zero,
            .handling = try arena.dupe(u8, h.text(&buffer)),
            .to = if (first) |f| destinationWord(f) else null,
            .overflow = if (overflow) |o| destinationWord(o) else null,
            .sink = if (h.sink) try .of(arena, c, d, made.item) else null,
        };
    }

    /// `Water 40 m3: recycle+sink; 40 used again, overflow to the sink`.
    fn text(row: ByproductRow, out: *Output) Error![]const u8 {
        const fluid = std.mem.eql(u8, row.unit, catalog.Form.liquid.unit());
        const m3 = if (fluid) " m3" else "";
        var parts: std.ArrayList([]const u8) = .empty;
        if (row.recycled_per_minute.isPositive()) try parts.append(out.arena, try out.arena.print("{f}{s} used again", .{ row.recycled_per_minute, m3 }));
        if (row.leaving_per_minute.isPositive()) try parts.append(out.arena, try out.arena.print("{f}{s} {s}", .{ row.leaving_per_minute, m3, destinationPhrase(row.to.?) }));
        if (row.extra_per_minute.isPositive()) try parts.append(out.arena, try out.arena.print("{f}{s} more than is used, {s}", .{ row.extra_per_minute, m3, if (row.overflow) |o| destinationPhrase(o) else "out the output side, unpicked" }));
        if (row.overflow) |o| {
            try parts.append(out.arena, try out.arena.print("overflow {s}", .{destinationPhrase(o)}));
        } else if (row.recycled_per_minute.isPositive()) {
            try parts.append(out.arena, "no overflow: if its user takes less, it backs up and stops its maker");
        } else if (row.to != null and std.mem.eql(u8, row.to.?, "store")) {
            try parts.append(out.arena, "no overflow: when storage fills, its maker stops");
        }
        if (row.sink) |sink| if (sink.sink == .process) try parts.append(out.arena, try out.arena.print("to sink it, run {s} in a {s} first", .{ sink.recipe.?.name, sink.machine.?.name }));
        return out.arena.print("{s} {f}{s}: {s}; {s}", .{ row.item.name, row.made_per_minute, m3, row.handling, try std.mem.join(out.arena, ", ", parts.items) });
    }
};

fn destinationWord(destination: resolve.Destination) []const u8 {
    return @tagName(destination);
}

/// `exported`, `to storage`, `to the sink`.
fn destinationPhrase(word: []const u8) []const u8 {
    if (std.mem.eql(u8, word, "export")) return "exported";
    if (std.mem.eql(u8, word, "store")) return "to storage";
    return "to the sink";
}

/// A plan (`fac plan`, ROADMAP.md step 6): the flow tree, the steps and
/// extraction behind it, every limit the state sets, and the totals. When
/// it does not fit, `--json` puts this whole object in the failure's
/// `plan`.
const PlanSnapshot = struct {
    /// The first goal: `item`, `query`, `unit`, and `per_minute`; `goals`
    /// holds every goal, this one first.
    item: Ref,
    /// What to type for the item: its name, or its key when the name also
    /// finds another (Fuel finds Packaged Fuel's key). Text only: not in
    /// the JSON.
    query: []const u8,
    unit: []const u8,
    per_minute: Rational,
    /// Every goal, in the order asked: one plan makes them all.
    goals: []const GoalRow,
    /// The state the plan was made under.
    state: PlanState,
    /// Whether no limit binds. When one does, fac exits 1.
    fits: bool,
    /// Every limit the state sets, binding or not: power first, then each
    /// extracted resource, in key order.
    limits: []const LimitRow,
    /// What makes the plan fit, or how far it goes (ROADMAP.md step 7).
    suggestions: SuggestionsRow,
    /// The flow tree, top down: the goal at depth 0, and below each item
    /// the items its step uses, at depth + 1.
    flow: []const FlowRow,
    /// Each default recipe that runs, in resolution order: a step comes
    /// before the steps that feed it. `flow` rows point here by index.
    steps: []const StepRow,
    /// Each raw resource, in key order. `flow` rows point here by index.
    extraction: []const ExtractionRow,
    /// The factory's transport line (`--toward`): where its nodes join it,
    /// and what each stretch carries. Null without a line.
    transport: ?TransportRow = null,
    /// Every part of the plan by id, each a step and the branch of the
    /// supply chain it roots: the planned ones, in step order, then the
    /// ones already built of the factory these goals name, in log order.
    parts: []const PartRow,
    /// Items no recipe fac knows makes, in key order.
    taken_in: []const ItemFlow,
    /// Made beyond what the plan uses, such as byproducts, in key order.
    surplus: []const ItemFlow,
    /// What it takes to sink each item of `surplus`, in its order.
    sinks: []const SinkRow = &.{},
    /// Items whose byproducts leave the factory (`--export`), by name:
    /// the plan makes what it uses of them fresh. Only those it makes as
    /// a byproduct.
    exported: []const Ref = &.{},
    /// Each byproduct the plan makes, in key order: how much, and where it
    /// goes, as picked with `--byproduct` (default recycle).
    byproducts: []const ByproductRow = &.{},
    /// Whether picks, passes, or sides come from the factory's latest
    /// committed or built line in the log, not from flags: `notes` says
    /// which.
    choices_from_log: bool = false,
    /// What it takes of what other factories free (`fac state free`),
    /// before it plans the rest: never more than is freed or than
    /// the lines make.
    fed: []const FedRow,
    totals: Totals,
    /// What the plan assumes or leaves out, in words.
    notes: []const []const u8,

    const TransportRow = struct {
        from: MapPoint,
        toward: MapPoint,
        /// Whether fac chose `toward` (`--toward best`).
        chosen: bool = false,
        /// From the origin to the farthest station, rounded down to the
        /// centimeter: as far as the line runs.
        length_m: Rational,
        /// Every spur added up.
        spur_m: Rational,
        /// What a line is judged by: its length and its spurs.
        cost_m: Rational,
        /// Out from the factory; the first is the factory's own, where
        /// nodes behind the line join.
        stations: []const StationRow,
        /// Between each station and the next out: what it carries in.
        segments: []const SegmentRow,
        /// A line from the same origin that costs less, of the lines toward
        /// every node the plan mines (`fac plan` only); null when none does
        /// or fac chose this one.
        better: ?BetterRow = null,

        const StationRow = struct { along_m: Rational, at: MapPoint, joins: []const JoinRow };
        const JoinRow = struct { id: []const u8, resource: Ref, unit: []const u8, per_minute: Rational, spur_m: Rational };
        const SegmentRow = struct { from_m: Rational, to_m: Rational, load: []const LoadRow };
        const LoadRow = struct { item: Ref, unit: []const u8, per_minute: Rational, line: plan.Line };
        const BetterRow = struct { toward: MapPoint, length_m: Rational, spur_m: Rational, cost_m: Rational, tried: usize };
    };

    const GoalRow = struct {
        item: Ref,
        /// As `query` above. Text only: not in the JSON.
        query: []const u8,
        unit: []const u8,
        per_minute: Rational,

        pub fn jsonStringify(g: GoalRow, jw: anytype) !void {
            try jw.beginObject();
            try jw.field("item", g.item);
            try jw.field("unit", g.unit);
            try jw.field("per_minute", g.per_minute);
            try jw.endObject();
        }
    };

    const PlanState = struct {
        path: []const u8,
        exists: bool,
        events: usize,
        tier: ?u8,
        power_mw: ?Rational,
        belt: ?u8,
        pipe: ?u8,
        origin: ?MapPoint,
        /// Which way the factory's line runs from the origin (`--toward`):
        /// the radius reaches from that line. Null without one.
        toward: ?MapPoint,
        radius_m: ?Rational,
        claimed: usize,
        unlocked: usize,
        /// Built lines in effect: their power and nodes are spent, so the
        /// power limit is the budget less `built_power_mw`, and no
        /// extractor goes on one of their `built_nodes` nodes.
        built: usize,
        built_power_mw: Rational,
        built_nodes: usize,
        /// Committed plans in effect, not yet built in full.
        committed: usize,
        /// What committed plans of other goals hold from this plan: their
        /// power, less what was built of them, and their nodes no built
        /// line stands on. Both count in the power limit and the nodes
        /// as `built_power_mw` and `built_nodes` do.
        held_power_mw: Rational,
        held_nodes: usize,
    };

    const LimitRow = struct {
        kind: @FieldType(plan.Limit, "kind"),
        /// For supply: the raw resource.
        resource: ?Ref,
        /// `MW` for power; the resource's unit, per minute, for supply;
        /// `tier` for tier.
        unit: []const u8,
        /// For supply: `reach` (nodes within the radius, and claimed ones)
        /// or `map` (no reach is set: every node on the map).
        scope: ?plan.Scope,
        /// For tier: a machine the plan builds, and the milestone that
        /// unlocks it. `needed` is that milestone's tier, `available` the
        /// state's.
        machine: ?Ref,
        milestone: ?[]const u8,
        needed: Rational,
        available: Rational,
        binding: bool,
        message: []const u8,
    };

    const SuggestionsRow = struct {
        /// The most of the first goal per minute that fits the state, up
        /// to the most fac plans: exact when `fac plan` takes it as a rate
        /// (a denominator of at most 1,000,000), else rounded down to 6
        /// decimals. Null when no rate fits. With several goals, the first
        /// goal's of `goals`.
        max_per_minute: ?Rational,
        /// The same rate as `fac plan` takes it, exactly: `2/3`, `1.25`.
        /// A number printed to 6 places can round up past the most that
        /// fits; this cannot.
        max_rate: ?[]const u8,
        /// The smallest radius, in meters, that puts enough nodes in reach
        /// for every supply limit that binds. Null when none binds in
        /// reach, when no radius up to 20,000 m covers one that binds, or
        /// when the plan at that radius passes what fac computes exactly.
        radius_m: ?Rational,
        /// The power budget the plan needs, rounded up to 6 decimals, with
        /// `radius_m` in the state when it is set, else as the plan stands.
        /// Null when the state sets no budget or it fits. Above 10,000,000,
        /// the most `fac state power` takes, no budget fits this rate.
        power_mw: ?Rational,
        /// Each supply limit that binds, in limit order.
        supply: []const SupplyRow,
        /// The most of every goal that fits together, scaled as one so
        /// their ratio holds, in goal order: each as `max_per_minute` and
        /// `max_rate` are for the first.
        goals: []const GoalMost = &.{},
        /// The lowest tier that unlocks every machine the plan builds,
        /// when a tier limit binds; else null. No rate fits until then.
        tier: ?u8 = null,
        /// With `tier`: the most of the first goal per minute that fits
        /// once the state has it, read as `max_per_minute` is. Null when
        /// no rate fits even then (another limit binds at any rate), or
        /// without `tier`. With several goals, the first goal's of
        /// `goals`.
        max_per_minute_at_tier: ?Rational = null,
        /// The same rate as `fac plan` takes it, exactly.
        max_rate_at_tier: ?[]const u8 = null,
    };

    const GoalMost = struct {
        item: Ref,
        unit: []const u8,
        max_per_minute: ?Rational,
        max_rate: ?[]const u8,
        /// With `tier` in the suggestions: the most of this goal that
        /// fits together once the state has it; else null.
        max_per_minute_at_tier: ?Rational = null,
        max_rate_at_tier: ?[]const u8 = null,
    };

    const SupplyRow = struct {
        resource: Ref,
        unit: []const u8,
        /// The plan's extractor, the slowest that works the resource.
        machine: Ref,
        needed: Rational,
        available: Rational,
        /// What every node of the resource on the map gives at 100% clock
        /// with the plan's extractor.
        map_per_minute: Rational,
        /// With a reach, the smallest radius around the origin that covers
        /// `needed`, in meters. Null without a reach, when the whole map
        /// does not cover it, or past 20,000 m, the widest radius.
        radius_m: ?Rational,
        /// With a reach, the fewest nodes outside it to claim instead,
        /// richest first, then nearest. Empty without a reach, or when the
        /// whole map does not cover it.
        claim: []const NodeRow,
    };

    const FlowRow = struct {
        depth: u32,
        item: Ref,
        unit: []const u8,
        /// On the edge to the row above, at depth - 1; for the goal, out.
        per_minute: Rational,
        /// What the whole plan uses of the item.
        total_per_minute: Rational,
        /// The item's first row. Only a first row has its inputs below it.
        first: bool,
        source: plan.Source,
        /// Index into `steps`, for `recipe`.
        step: ?u32,
        /// Whether this row shows its step, with the step's inputs below.
        shows_step: bool,
        /// Index into `extraction`, for `extracted`.
        extraction: ?u32,
        /// Made by steps other than the item's default.
        byproduct_per_minute: Rational,
        /// Taken from what other factories free (`fed`); all of it when `source` is `fed`.
        fed_per_minute: Rational,
        /// The belt or pipe this edge takes.
        line: plan.Line,
    };

    /// What the plan takes of another factory's output, freed for other
    /// factories with `fac state free`.
    const FedRow = struct {
        item: Ref,
        unit: []const u8,
        per_minute: Rational,
        /// The goals of the factory it comes from.
        from: []const ItemFlow,
        /// The id of the built part of that factory that makes it; null
        /// when none of its built steps does.
        part: ?[]const u8,
        /// Where that factory was planned; null for lines logged with no
        /// origin.
        origin: ?MapPoint,
        /// How far that factory is from your origin, in a straight line on
        /// the map, in meters; null unless both have a place. Its output
        /// has to come that far.
        distance_m: ?Rational,
        /// Raw, mined on that factory's nodes in reach: what its
        /// extractors leave unmined, theirs to run faster (`plan.Feed.mined`).
        mined: bool = false,
    };

    const StepRow = struct {
        recipe: Ref,
        machine: Ref,
        /// The items this step is the default recipe for.
        makes: []const Ref,
        /// Whole machines, all at `clock_percent`.
        machines: u64,
        clock_percent: Rational,
        /// Machines at 100% clock, exactly.
        machines_exact: Rational,
        /// At most: `machines_exact` at the machine's 100% draw.
        power_mw: Rational,
        inputs: []const ItemFlow,
        outputs: []const ItemFlow,
        /// Alternates in the state that also make what this step makes.
        /// Not used: plans use default recipes.
        unlocked_alternates: []const Ref,
        /// The part this step is, by id: `fac state built <goals> --part
        /// <id>` logs it and every step that feeds it.
        part: []const u8,
        /// `planned`, or `committed` when the plan is committed: a built
        /// step is in `parts`, not here.
        state: PartState,
    };

    /// Where a part stands: `committed` parts are of a plan committed
    /// to with `fac state commit`. Later: placed, as the layout is
    /// planned.
    const PartState = enum { planned, committed, built };

    const PartRow = struct {
        id: []const u8,
        state: PartState,
        /// The item the part makes, its step's first.
        item: Ref,
        recipe: Ref,
        machine: Ref,
        /// Whole machines, all at `clock_percent`.
        machines: u64,
        clock_percent: Rational,
        machines_exact: Rational,
    };

    /// Whether all it takes of other factories is what their extractors
    /// leave unmined: then the most of one goal that fits is offered.
    fn minedOnly(s: PlanSnapshot) bool {
        for (s.fed) |row| if (!row.mined) return false;
        return true;
    }

    fn partsBuilt(s: PlanSnapshot) usize {
        var n: usize = 0;
        for (s.parts) |part| n += @intFromBool(part.state == .built);
        return n;
    }

    const ExtractionRow = struct {
        resource: Ref,
        unit: []const u8,
        per_minute: Rational,
        /// The slowest extractor that works the resource.
        machine: Ref,
        site: catalog.Site,
        /// One per node, all at `clock_percent`.
        machines: u64,
        clock_percent: Rational,
        machines_exact: Rational,
        power_mw: Rational,
        /// `unlimited` (water), `map`, or `reach`.
        scope: plan.Scope,
        /// What the scope gives at 100% clock; null when unlimited.
        available_per_minute: ?Rational,
        /// The nodes picked: richest first, then claimed, then nearest.
        nodes: []const NodeRow,
        /// Without a reach, extractors counted on the map's other nodes
        /// by purity, richest first, for the player to pick.
        assumed_nodes: catalog.PurityCounts,
        /// With `--pass`: made at 100% clock beyond `per_minute`, passing
        /// through.
        passed_per_minute: Rational = .zero,
        /// With `--pass`: the line that carries all the extractors make,
        /// used and passed, into the factory; null without a pass.
        through_line: ?plan.Line = null,
    };

    const NodeRow = struct {
        id: []const u8,
        purity: catalog.Purity,
        claimed: bool,
        position: Point,
        /// From the origin, rounded down to the centimeter; null without
        /// an origin.
        distance_m: ?Rational,
        /// From the factory's line (`--toward`), the spur a belt runs to
        /// join it, rounded down to the centimeter; null without a line.
        line_m: ?Rational = null,
        /// What the extractor yields here at 100% clock.
        per_minute: Rational,
    };

    const Totals = struct {
        /// At most: every step and extractor.
        power_mw: Rational,
        /// Each raw resource extracted.
        raw: []const ItemFlow,
        /// Each raw resource passed through with `--pass`: what its
        /// extractors make at 100% clock beyond `raw`, out the output side.
        passed: []const ItemFlow = &.{},
        /// Whole machines by kind, in name order.
        machines: []const MachineTotal,
        /// The fastest belt and pipe Mk any edge takes; null when none.
        belt_mk: ?u8,
        pipe_mk: ?u8,
    };

    const MachineTotal = struct { machine: Ref, count: u64 };

    /// The JSON object: every field but `query`.
    pub fn jsonStringify(s: PlanSnapshot, jw: anytype) !void {
        try jw.beginObject();
        inline for (comptime std.meta.fieldNames(PlanSnapshot)) |name| {
            if (comptime !std.mem.eql(u8, name, "query")) try jw.field(name, @field(s, name));
        }
        try jw.endObject();
    }

    fn text(s: PlanSnapshot, out: *Output) Error!void {
        const w = out.w;
        // At the most that fits, a goal's rate rounds down, here and in
        // its flow row, as "Fits, up to" does, so they agree.
        const at_most = try out.arena.alloc(bool, s.goals.len);
        const planned = try out.arena.alloc([]const u8, s.goals.len);
        for (s.goals, s.suggestions.goals, at_most, planned) |goal, best, *down, *words| {
            down.* = if (best.max_per_minute) |most| most.eql(goal.per_minute) else false;
            words.* = try goalText(out, goal.per_minute, goal.unit, goal.item.name, if (down.*) .down else .nearest);
        }
        try w.print("Plan: {s} per minute.\n", .{try listText(out, planned)});
        try w.writeAll("State: ");
        try writeSafe(w, s.state.path);
        if (!s.state.exists) {
            try w.writeAll(" does not exist yet, so only the map limits the plan.\n");
        } else {
            var parts: std.ArrayList([]const u8) = .empty;
            const st = s.state;
            if (st.tier) |t| try parts.append(out.arena, try out.arena.print("tier {d}", .{t}));
            if (st.power_mw) |p| try parts.append(out.arena, try out.arena.print("power {f} MW", .{p}));
            if (st.belt) |mk| try parts.append(out.arena, try out.arena.print("belt Mk {d}", .{mk}));
            if (st.pipe) |mk| try parts.append(out.arena, try out.arena.print("pipe Mk {d}", .{mk}));
            if (st.origin) |o| try parts.append(out.arena, try out.arena.print("origin {f}", .{o}));
            if (st.toward) |t| try parts.append(out.arena, try out.arena.print("toward {f}", .{t}));
            if (st.radius_m) |r| try parts.append(out.arena, try out.arena.print("radius {f} m", .{r}));
            if (st.claimed > 0) try parts.append(out.arena, try out.arena.print("{f}", .{count(st.claimed, "claimed node")}));
            if (st.unlocked > 0) try parts.append(out.arena, try out.arena.print("{f}", .{count(st.unlocked, "unlocked alternate")}));
            if (st.built > 0) try parts.append(out.arena, try out.arena.print("{f} (up to {f} MW, {f})", .{ count(st.built, "built line"), st.built_power_mw, count(st.built_nodes, "node") }));
            if (st.committed > 0) try parts.append(out.arena, if (st.held_power_mw.isPositive() or st.held_nodes > 0)
                try out.arena.print("{f} (holding up to {f} MW, {f} from this plan)", .{ count(st.committed, "committed plan"), st.held_power_mw, count(st.held_nodes, "node") })
            else
                try out.arena.print("{f}", .{count(st.committed, "committed plan")}));
            try w.print(", {f}: {s}.\n", .{ count(st.events, "event"), if (parts.items.len == 0) "nothing that limits a plan" else try std.mem.join(out.arena, ", ", parts.items) });
        }

        // Every goal at its most, together. One goal at the most fac plans
        // fits at any rate; of several, the others still stop there, since
        // the set keeps its ratio.
        const mosts = try out.arena.alloc([]const u8, s.goals.len);
        const capped = for (s.suggestions.goals, mosts) |best, *words| {
            const most = best.max_per_minute orelse break true;
            if (s.goals.len == 1 and most.order(.int(plan.max_rate)) != .lt) break true;
            words.* = try goalText(out, most, best.unit, best.item.name, .down);
        } else false;
        if (!s.fits) {
            try w.writeAll("\nDoes not fit.\n");
        } else if (!capped) {
            try w.print("\nFits, up to {s} per minute{s}.\n", .{ try listText(out, mosts), if (s.goals.len > 1) ", together" else "" });
        } else if (s.partsBuilt() > 0 or (s.fed.len > 0 and (s.goals.len > 1 or !s.minedOnly()))) {
            try w.writeAll("\nFits.\n");
        } else try w.writeAll("\nFits, at any rate fac plans.\n");
        if (s.limits.len > 0) {
            var limits = try out.table(null);
            for (s.limits) |limit| try limits.row(&.{ if (limit.binding) "binds" else "fits", limit.message });
            try limits.finish();
        }
        if (!s.fits) try s.suggestionsText(out);

        try w.writeAll("\nFlow, per minute. An item's later rows refer to its first; \"of\" is its total.\n");
        var flow = try out.table(&.{ "Per minute", "Item", "Made by", "Clock", "Line" });
        var goal_rows: usize = 0;
        for (s.flow) |row| {
            // The rows at depth 0 are the goals, in order.
            const goal_at_most = row.depth == 0 and at_most[goal_rows];
            if (row.depth == 0) goal_rows += 1;
            const rate = if (row.first and !row.per_minute.eql(row.total_per_minute))
                try out.arena.print("{s} of {f}", .{ if (goal_at_most) try readableRate(out.arena, row.per_minute, .down) else try out.number(row.per_minute), row.total_per_minute })
            else if (goal_at_most)
                try readableRate(out.arena, row.per_minute, .down)
            else
                try out.number(row.per_minute);
            var item: Writer.Allocating = .init(out.arena);
            try item.writer.splatByteAll(' ', 2 * row.depth);
            try item.writer.writeAll(row.item.name);
            var made: []const u8 = "";
            var clock: []const u8 = "";
            if (!row.first) {
                made = "(above)";
            } else switch (row.source) {
                .recipe => if (row.shows_step) {
                    const step = s.steps[row.step.?];
                    made = try out.arena.print("{d} x {s}", .{ step.machines, step.machine.name });
                    clock = try out.arena.print("{f}%", .{step.clock_percent});
                } else {
                    made = try out.arena.print("with {s}", .{s.steps[row.step.?].recipe.name});
                },
                .extracted => {
                    const e = s.extraction[row.extraction.?];
                    made = try out.arena.print("{d} x {s}", .{ e.machines, e.machine.name });
                    if (e.machines > 0) clock = try out.arena.print("{f}%", .{e.clock_percent});
                },
                .taken_in => made = "taken in",
                .byproduct => made = "byproduct",
                .built => made = "built",
                .fed => made = "from another factory",
            }
            if (row.first and row.source != .byproduct and row.byproduct_per_minute.isPositive()) {
                made = try out.arena.print("{s}, + {f} byproduct", .{ made, row.byproduct_per_minute });
            }
            if (row.first and row.source != .fed and row.fed_per_minute.isPositive()) {
                made = try out.arena.print("{s}, + {f} from another factory", .{ made, row.fed_per_minute });
            }
            try flow.row(&.{ rate, item.written(), made, clock, try lineText(out, row.line) });
        }
        try flow.finish();

        if (s.fed.len > 0) {
            const mined = for (s.fed) |row| {
                if (row.mined) break true;
            } else false;
            try w.writeAll(if (mined)
                "\nFrom other factories, per minute: what this plan takes of their output, freed for it, or mined on their nodes, before it plans the rest.\n"
            else
                "\nFrom other factories, per minute: what this plan takes of their output, freed for it, before it plans the rest.\n");
            var fed = try out.table(null);
            for (s.fed) |row| {
                const goals = try out.arena.alloc([]const u8, row.from.len);
                for (row.from, goals) |goal, *words| words.* = try goalText(out, goal.per_minute, goal.unit, goal.item.name, .nearest);
                const factory = if (row.mined)
                    try out.arena.print("mined on the nodes of the factory for {s}: run its extractors faster", .{try listText(out, goals)})
                else if (row.part) |part|
                    try out.arena.print("from the factory for {s}/{s}", .{ try listText(out, goals), part })
                else
                    try out.arena.print("from the factory for {s}", .{try listText(out, goals)});
                try fed.row(&.{
                    try out.number(row.per_minute),
                    row.item.name,
                    factory,
                    if (row.origin) |point| try out.arena.print("at {f}", .{point}) else "no origin logged",
                    if (row.distance_m) |d| try out.arena.print("{f} m away", .{d}) else "",
                });
            }
            try fed.finish();
        }

        if (s.parts.len > 0) {
            try w.writeAll("\nParts, by id: each is a step and every step that feeds it. Log one built: fac state built");
            for (s.goals) |goal| {
                try w.writeByte(' ');
                try writeSafe(w, goal.query);
                try w.print(" {s}", .{try exactRate(out.arena, goal.per_minute)});
            }
            try w.writeAll(" --part <id>\n");
            var parts = try out.table(null);
            for (s.parts) |part| try parts.row(&.{
                @tagName(part.state),
                part.id,
                try out.arena.print("{d} x {s} at {f}%", .{ part.machines, part.machine.name, part.clock_percent }),
            });
            try parts.finish();
        }

        if (s.extraction.len > 0) {
            try w.writeAll("\nExtraction. Node rates are at 100% clock; every extractor runs at the clock shown.\n");
            for (s.extraction) |e| {
                try w.print("{s}: {s} per minute", .{ e.resource.name, try amountText(out, e.per_minute, e.unit, "") });
                if (e.through_line) |line| try w.print(" and {s} passed through, all {s} in on {s}", .{ try amountText(out, e.passed_per_minute, e.unit, ""), try amountText(out, try e.per_minute.add(e.passed_per_minute), e.unit, ""), try lineText(out, line) });
                try w.print(", {d} x {s}", .{ e.machines, e.machine.name });
                if (e.machines > 0) try w.print(" at {f}%", .{e.clock_percent});
                switch (e.scope) {
                    .unlimited => try w.writeAll(", on any water.\n"),
                    .reach => try w.print(", on nodes in reach ({f} per minute there).\n", .{e.available_per_minute.?}),
                    .map => {
                        if (e.nodes.len > 0) {
                            try w.writeAll(", on claimed nodes");
                        } else if (e.assumed_nodes.total() == 0) {
                            try w.writeAll(", on no nodes");
                        } else try w.writeAll(",");
                        if (e.assumed_nodes.total() > 0) {
                            try w.writeAll(if (e.nodes.len > 0) " and on" else " on");
                            var first = true;
                            for ([_]catalog.Purity{ .pure, .normal, .impure }) |purity| {
                                const n = e.assumed_nodes.get(purity);
                                if (n == 0) continue;
                                const noun = try out.arena.print("{t} node", .{purity});
                                try w.print("{s} {f}", .{ if (first) "" else ",", count(n, noun) });
                                first = false;
                            }
                            try w.writeAll(" of your choice");
                        }
                        try w.print(" (the whole map gives {f}).\n", .{e.available_per_minute.?});
                    },
                }
                if (e.nodes.len == 0) continue;
                var nodes = try out.table(null);
                for (e.nodes) |node| {
                    var cells: std.ArrayList([]const u8) = .empty;
                    try cells.appendSlice(out.arena, &.{
                        @tagName(node.purity),
                        try out.number(node.per_minute),
                        try out.arena.print("{f}", .{MapPoint{ .x = node.position.x, .y = node.position.y }}),
                        if (node.distance_m) |d| try out.arena.print("{f} m", .{d}) else "",
                    });
                    // Every node of a plan has a line or none: the column
                    // is there only with one.
                    if (node.line_m) |d| try cells.append(out.arena, try out.arena.print("{f} m off the line", .{d}));
                    try cells.appendSlice(out.arena, &.{ if (node.claimed) "claimed" else "", node.id });
                    try nodes.row(cells.items);
                }
                try nodes.finish();
            }
        }
        if (s.transport) |t| try transportText(out, t);

        var alternates = false;
        for (s.steps) |step| {
            if (step.unlocked_alternates.len == 0) continue;
            if (!alternates) try w.writeAll("\nUnlocked alternates that also make these, not used (plans use default recipes):\n");
            alternates = true;
            var names: std.ArrayList([]const u8) = .empty;
            for (step.makes) |ref| try names.append(out.arena, ref.name);
            var alternate_names: std.ArrayList([]const u8) = .empty;
            for (step.unlocked_alternates) |ref| try alternate_names.append(out.arena, ref.name);
            try w.print("  {s}: {s}\n", .{ try std.mem.join(out.arena, ", ", names.items), try std.mem.join(out.arena, ", ", alternate_names.items) });
        }

        try w.writeAll("\nTotals:\n");
        var totals = try out.table(null);
        try totals.row(&.{ "Raw input per minute", try flowList(out, s.totals.raw) });
        if (s.totals.passed.len > 0) try totals.row(&.{ "Passed through", try flowList(out, s.totals.passed) });
        if (s.taken_in.len > 0) try totals.row(&.{ "Taken in per minute", try flowList(out, s.taken_in) });
        try totals.row(&.{ "Surplus per minute", try flowList(out, s.surplus) });
        for (s.sinks, 0..) |sink, index| try totals.row(&.{ if (index == 0) "To sink" else "", try sink.text(out) });
        for (s.byproducts, 0..) |row, index| try totals.row(&.{ if (index == 0) "Byproducts" else "", try row.text(out) });
        var machines: usize = 0;
        for (s.totals.machines) |m| machines += @intCast(m.count);
        try totals.row(&.{ "Machines", try out.arena.print("{d}, all whole", .{machines}) });
        for (s.totals.machines) |m| try totals.row(&.{ "", try out.arena.print("{d} x {s}", .{ m.count, m.machine.name }) });
        // Over a budget, the power rounds up as the binding limit does, so
        // it never reads as the budget.
        const power_binds = for (s.limits) |limit| {
            if (limit.kind == .power and limit.binding) break true;
        } else false;
        const power = if (power_binds) try plan.ceilScaled(s.totals.power_mw) else s.totals.power_mw;
        try totals.row(&.{ "Power", try out.arena.print("up to {f} MW", .{power}) });
        const belt = if (s.totals.belt_mk) |mk| try out.arena.print("belt Mk {d}", .{mk}) else "no belt";
        const pipe = if (s.totals.pipe_mk) |mk| try out.arena.print("pipe Mk {d}", .{mk}) else "no pipe";
        try totals.row(&.{ "Fastest line", try out.arena.print("{s}, {s}", .{ belt, pipe }) });
        try totals.finish();

        try w.writeAll("\nNotes:\n");
        for (s.notes) |note| try w.print("- {s}\n", .{note});
    }

    /// What makes the plan fit: a lower rate, or a wider reach and more
    /// power, and per resource the radius or the claims that cover it.
    fn suggestionsText(s: PlanSnapshot, out: *Output) Error!void {
        const w = out.w;
        const lift = s.suggestions;
        try w.writeAll("\nTo fit:\n");
        const several = s.goals.len > 1;
        if (s.partsBuilt() > 0) {
            try w.writeAll("  Parts of this plan are built, so no lower rate is offered: the same goals at other rates are another factory.\n");
        } else if (s.fed.len > 0 and (several or !s.minedOnly())) {
            try w.writeAll("  This plan takes from other factories, which give the same at any rate, so no lower rate is offered.\n");
        } else if (lift.max_per_minute == null) {
            const names = try out.arena.alloc([]const u8, s.goals.len);
            for (s.goals, names) |goal, *name| name.* = goal.item.name;
            const listed = try listText(out, names);
            if (lift.tier) |t| {
                // No rate fits below the tier; the most at it, if any.
                if (lift.max_per_minute_at_tier != null) {
                    const mosts = try out.arena.alloc([]const u8, s.goals.len);
                    for (lift.goals, mosts) |best, *words| words.* = try goalText(out, best.max_per_minute_at_tier.?, best.unit, best.item.name, .down);
                    if (several) {
                        try w.print("  No rates of {s} fit together below tier {d}; at tier {d}, at most {s} per minute, together.\n", .{ listed, t, t, try listText(out, mosts) });
                    } else if (lift.max_per_minute_at_tier.?.order(.int(plan.max_rate)) != .lt) {
                        // The most fac plans is no limit of the game's.
                        try w.print("  No rate of {s} fits below tier {d}; at tier {d}, any rate fac plans fits.\n", .{ listed, t, t });
                    } else try w.print("  No rate of {s} fits below tier {d}; at tier {d}, at most {s} per minute.\n", .{ listed, t, t, mosts[0] });
                } else if (several) {
                    try w.print("  No rates of {s} fit this state together, nor at tier {d} alone.\n", .{ listed, t });
                } else try w.print("  No rate of {s} fits this state, nor at tier {d} alone.\n", .{ listed, t });
            } else if (several) {
                try w.print("  No rates of {s} fit this state together.\n", .{listed});
            } else try w.print("  No rate of {s} fits this state.\n", .{listed});
        } else if (several) {
            // Every goal scaled as one; the command names each rate.
            const mosts = try out.arena.alloc([]const u8, s.goals.len);
            for (lift.goals, mosts) |best, *words| words.* = try goalText(out, best.max_per_minute.?, best.unit, best.item.name, .down);
            try w.print("  Plan at most {s} per minute, together: fac plan", .{try listText(out, mosts)});
            for (s.goals, lift.goals) |goal, best| {
                try w.writeByte(' ');
                try writeSafe(w, goal.query);
                try w.print(" {s}", .{best.max_rate.?});
            }
            try w.writeByte('\n');
        } else {
            try w.print("  Plan at most {s} per minute: fac plan ", .{try goalText(out, lift.max_per_minute.?, s.unit, s.item.name, .down)});
            try writeSafe(w, s.query);
            try w.writeAll(" max\n");
        }
        // The goals as planned, for "keep" and "at": `5 Reinforced Iron
        // Plate and 4 Rotor`, or one goal's bare rate.
        const kept = if (several) kept: {
            const parts = try out.arena.alloc([]const u8, s.goals.len);
            for (s.goals, parts) |goal, *words| words.* = try goalText(out, goal.per_minute, goal.unit, goal.item.name, .nearest);
            break :kept try listText(out, parts);
        } else try readableRate(out.arena, s.per_minute, .nearest);
        // The tier is needed whatever else is.
        if (lift.tier) |t| try w.print("  Unlock tier {d}, then log it:\n    fac state tier {d}\n", .{ t, t });
        var lifts: std.ArrayList([]const u8) = .empty;
        var commands: std.ArrayList([]const u8) = .empty;
        if (lift.radius_m) |r| {
            try lifts.append(out.arena, try out.arena.print("a radius of {f} m", .{r}));
            try commands.append(out.arena, try out.arena.print("fac state radius {f}", .{r}));
        }
        // A budget past the most the state takes cannot be set.
        const settable = if (lift.power_mw) |mw| mw.order(.int(state.max_power_mw)) != .gt else true;
        if (lift.power_mw) |mw| if (settable) {
            try lifts.append(out.arena, try out.arena.print("a power budget of {f} MW", .{mw}));
            try commands.append(out.arena, try out.arena.print("fac state power {f}", .{mw}));
        };
        // The radius covers every supply limit that binds, or none binds.
        // A row's own radius is not enough: the radius goes unsuggested when
        // the plan there passes what fac computes exactly.
        const lifted = lift.supply.len == 0 or lift.radius_m != null;
        if (!settable) {
            try w.print("  At {s} per minute the plan needs up to {f} MW, past the {d} MW a budget can be.\n", .{ kept, lift.power_mw.?, state.max_power_mw });
        } else if (!lifted and lift.power_mw != null) {
            // Claims change the extractors too; this is the plan as it is.
            try w.print("  Power: the plan as it stands needs a budget of {f} MW:\n    fac state power {f}\n", .{ lift.power_mw.?, lift.power_mw.? });
        }
        if (settable and lifted and lifts.items.len > 0) {
            const unit = if (!several and std.mem.eql(u8, s.unit, catalog.Form.liquid.unit())) " m3" else "";
            const lead = if (lift.tier) |t| try out.arena.print("At tier {d}, keep", .{t}) else "Or keep";
            try w.print("  {s} {s}{s} per minute with {s}:\n", .{ lead, kept, unit, try std.mem.join(out.arena, " and ", lifts.items) });
            for (commands.items) |command| try w.print("    {s}\n", .{command});
        }
        // Every row has a radius, yet none is offered: fac cannot plan at
        // the widest of them.
        const widest = widest: {
            if (lifted) break :widest null;
            var most: ?Rational = null;
            for (lift.supply) |row| {
                const r = row.radius_m orelse break :widest null;
                if (most == null or r.order(most.?) == .gt) most = r;
            }
            break :widest most;
        };
        if (widest) |r| try w.print("  No radius is offered: the plan at {f} m passes what fac computes exactly, and the claims below may too.\n", .{r});
        for (lift.supply) |row| {
            try w.print("  {s}: ", .{row.resource.name});
            const fluid = std.mem.eql(u8, row.unit, catalog.Form.liquid.unit());
            const unit = if (fluid) " m3" else "";
            if (row.radius_m) |radius| {
                try w.print("a radius of {f} m covers {f}{s} per minute, or claim {f}:\n", .{ radius, row.needed, unit, count(row.claim.len, "node") });
            } else if (row.claim.len > 0) {
                try w.print("no radius up to {d} m covers {f}{s} per minute; claim {f}:\n", .{ state.max_radius_m, row.needed, unit, count(row.claim.len, "node") });
            } else {
                try w.print("the whole map gives {f}{s} per minute with {s}, short of {f}{s}.\n", .{ row.map_per_minute, unit, row.machine.name, row.needed, unit });
                continue;
            }
            var nodes = try out.table(null);
            for (row.claim) |node| {
                var cells: std.ArrayList([]const u8) = .empty;
                try cells.appendSlice(out.arena, &.{
                    try out.arena.print("  {t}", .{node.purity}),
                    try out.number(node.per_minute),
                    try out.arena.print("{f}", .{MapPoint{ .x = node.position.x, .y = node.position.y }}),
                    try out.arena.print("{f} m", .{node.distance_m.?}),
                });
                if (node.line_m) |d| try cells.append(out.arena, try out.arena.print("{f} m off the line", .{d}));
                try cells.append(out.arena, node.id);
                try nodes.row(cells.items);
            }
            try nodes.finish();
        }
    }

    /// `a`, `a and b`, or `a, b, and c`.
    fn listText(out: *Output, parts: []const []const u8) Error![]const u8 {
        if (parts.len < 3) return std.mem.join(out.arena, " and ", parts);
        return out.arena.print("{s}, and {s}", .{ try std.mem.join(out.arena, ", ", parts[0 .. parts.len - 1]), parts[parts.len - 1] });
    }

    /// A goal, its rate as a player reads it (`readableRate`): `2/3 Heavy
    /// Modular Frame`, `30 m3 of Water`.
    fn goalText(out: *Output, rate: Rational, unit: []const u8, name: []const u8, rounding: Rounding) Error![]const u8 {
        const readable = try readableRate(out.arena, rate, rounding);
        const fluid = std.mem.eql(u8, unit, catalog.Form.liquid.unit());
        return if (fluid) out.arena.print("{s} m3 of {s}", .{ readable, name }) else out.arena.print("{s} {s}", .{ readable, name });
    }

    /// `1 Heavy Modular Frame`, `30 m3 of Water`; without a name, `255
    /// items` or `30 m3`.
    fn amountText(out: *Output, rate: Rational, unit: []const u8, name: []const u8) Error![]const u8 {
        const fluid = std.mem.eql(u8, unit, catalog.Form.liquid.unit());
        if (name.len == 0) return if (fluid) out.arena.print("{f} m3", .{rate}) else out.arena.print("{f} items", .{rate});
        return if (fluid) out.arena.print("{f} m3 of {s}", .{ rate, name }) else out.arena.print("{f} {s}", .{ rate, name });
    }

    /// `Iron Ore 255, Water 30 m3`, or `none`.
    fn flowList(out: *Output, list: []const ItemFlow) Error![]const u8 {
        if (list.len == 0) return "none";
        var parts: std.ArrayList([]const u8) = .empty;
        for (list) |f| {
            const fluid = std.mem.eql(u8, f.unit, catalog.Form.liquid.unit());
            try parts.append(out.arena, try out.arena.print("{s} {f}{s}", .{ f.item.name, f.per_minute, if (fluid) " m3" else "" }));
        }
        return std.mem.join(out.arena, ", ", parts.items);
    }

    /// `belt Mk 2`, `3 x belt Mk 6`, `pipe Mk 1`.
    fn transportText(out: *Output, t: TransportRow) Error!void {
        const w = out.w;
        try w.print("\nTransport line from {f} toward {f}{s}: {f} m of line and {f} m of spurs, {f}.\n", .{
            t.from, t.toward, if (t.chosen) " (fac chose it)" else "", t.length_m, t.spur_m, count(t.stations.len, "station"),
        });
        var rows = try out.table(null);
        for (t.stations, 0..) |station, index| {
            var joins: std.ArrayList([]const u8) = .empty;
            for (station.joins) |join| try joins.append(out.arena, try out.arena.print("{s} ({f} m spur)", .{ try amountText(out, join.per_minute, join.unit, join.resource.name), join.spur_m }));
            const carried: []const u8 = if (index < t.segments.len) carried: {
                var load: std.ArrayList([]const u8) = .empty;
                for (t.segments[index].load) |row| try load.append(out.arena, try out.arena.print("{s} on {s}", .{ try amountText(out, row.per_minute, row.unit, row.item.name), try lineText(out, row.line) }));
                break :carried try out.arena.print("then in from further out: {s}", .{try std.mem.join(out.arena, ", ", load.items)});
            } else "";
            try rows.row(&.{
                try out.arena.print("  {f} m", .{station.along_m}),
                try out.arena.print("{f}", .{station.at}),
                if (index == 0) "the factory" else "",
                if (joins.items.len == 0) "nothing joins" else try std.mem.join(out.arena, ", ", joins.items),
                carried,
            });
        }
        try rows.finish();
        if (t.better) |b| try w.print("A line toward {f} costs less: {f} m of line and {f} m of spurs ({f} m in all, against {f}), the least of {d} lines toward the nodes the plan mines: --toward \"{f}\", or --toward best.\n", .{
            b.toward, b.length_m, b.spur_m, b.cost_m, t.cost_m, b.tried, b.toward,
        });
    }

    fn lineText(out: *Output, line: plan.Line) Error![]const u8 {
        if (line.count == 1) return out.arena.print("{t} Mk {d}", .{ line.carrier, line.mk });
        return out.arena.print("{d} x {t} Mk {d}", .{ line.count, line.carrier, line.mk });
    }
};

/// `fac sheet`: one factory of the world as a build sheet, what to place in
/// the game and in what order, from the floor `fac world` lays out for it
/// and the plan that floor comes from. Text is Markdown with a box to tick
/// on each line, so it reads in any editor and as a checklist.
const SheetSnapshot = struct {
    path: []const u8,
    /// The factory, by its number in `fac world`, and how many there are.
    number: usize,
    factories: usize,
    /// Where it was planned; null for lines logged with no origin.
    place: ?MapPoint,
    goals: []const ItemFlow,
    status: WorldSnapshot.Status,
    /// Its floor's size, in meters, and the 8 m foundations that cover it,
    /// set from its north-west corner. Null with no place.
    floor: ?FloorRow,
    /// What to have on hand, in build order: foundations, extractors and
    /// machines, then belts, pipes, what splits, merges, and lifts them,
    /// and power poles and lines. Belts and pipes are measured along each
    /// block's manifolds to its machines' ports and along the floor's
    /// cells between blocks (`unknown` says what is left out).
    bring: []const BringRow,
    /// Every extractor and machine at full clock, at most, in MW.
    power_mw: Rational,
    /// The poles and lines that wire it up.
    power: PowerRow,
    /// Everything in `bring`, in the parts the build gun takes, in the
    /// order they first come up.
    costs: []const CostRow,
    /// Extractors and the nodes they stand on, as `fac plan` gives them.
    mine: []const PlanSnapshot.ExtractionRow,
    /// Its transport line, as `fac world` gives it; null with none.
    transport: ?PlanSnapshot.TransportRow,
    /// What comes in on the input side, and what leaves the output side.
    inputs: []const FloorSnapshot.TerminalRow,
    outputs: []const FloorSnapshot.TerminalRow,
    /// Its blocks of machines, from the input side: the order to build.
    blocks: []const BlockRow,
    /// Its belts and pipes between blocks and sides, in flow order.
    belts: []const BeltRow,
    /// What fac cannot tell yet, in words.
    unknown: []const []const u8,
    /// The floor drawn, as `fac layout floor` draws it: a row of 2 m
    /// cells a line, north up.
    map: []const []const u8,

    const FloorRow = struct {
        width_m: i64,
        height_m: i64,
        foundation_m: i64 = foundation_m,
        foundations: u64,
        /// Foundations west to east, and north to south.
        foundations_across: i64,
        foundations_down: i64,
        in: floor.Side,
        out: floor.Side,
        placed_by: floor.Placer,
        crossings: u64,
        ramps: u64,
        lifts: u64,
    };

    const BringKind = enum { foundation, extractor, machine, belt, pipe, splitter, merger, junction, lift, pole, line };

    const BringRow = struct {
        kind: BringKind,
        /// The building's docs.json class name (`catalog.build`).
        key: []const u8,
        name: []const u8,
        /// Buildings, or meters for belts and pipes.
        count: u64,
        unit: enum { buildings, m },
        /// How many times it takes its build cost's parts: a building
        /// each, a belt or pipe every 2 m of each run, a line every 25 m.
        cost_units: u64,
    };

    const CostRow = struct {
        item: Ref,
        amount: u64,
    };

    /// Power Pole Mk.1s in a chain on the floor, each wired to
    /// `machines_a_pole` machines and the poles either side; then a line of
    /// poles out to each node, so no line is longer than 100 m.
    const PowerRow = struct {
        pole: Ref,
        machines_a_pole: u64,
        floor_poles: u64,
        /// From each pole to its machines and the next pole, and one in from
        /// your grid: each short, a Cable.
        floor_lines: u64,
        /// The same chain of Mk.2 or Mk.3 poles, which take more lines.
        floor_poles_mk2: u64,
        floor_poles_mk3: u64,
        nodes: []const NodePower,
        /// Extractors whose node fac has no distance to.
        unplaced: u64,

        const NodePower = struct {
            id: []const u8,
            purity: catalog.Purity,
            position: Point,
            /// From the factory, rounded up to the meter.
            distance_m: u64,
            /// Poles between the floor's chain and the extractor.
            poles: u64,
            /// The lines from pole to pole, the last to the extractor, each
            /// as long as the others.
            lines: u64,
            cables: u64,
        };
    };

    const BlockRow = struct {
        label: []const u8,
        /// From the input side, from 0.
        column: u32,
        recipe: Ref,
        machine: Ref,
        machines: u64,
        rows: u32,
        clock_percent: Rational,
        /// Its north-west corner and size, in meters from the floor's
        /// north-west corner, x east and y south.
        x_m: i64,
        y_m: i64,
        width_m: i64,
        height_m: i64,
        /// The foundation its north-west corner stands on, counted from 1
        /// east and south of the floor's north-west corner.
        foundation_x: i64,
        foundation_y: i64,
        /// Which way its machines face, in degrees, as `layout floor`
        /// places them; null when it places none.
        yaw_degrees: ?u16,
        inputs: []const FloorSnapshot.PortRow,
        outputs: []const FloorSnapshot.PortRow,
        /// Its manifolds: one splitter (pipe junction) a machine but the
        /// last on each input, and one merger a machine but the last on
        /// each output.
        splitters: u64,
        mergers: u64,
    };

    const BeltRow = struct {
        item: Ref,
        unit: []const u8,
        per_minute: Rational,
        line: plan.Line,
        from: FloorSnapshot.EndRow,
        to: FloorSnapshot.EndRow,
        /// The cells it covers, ends and all, times its lines.
        length_m: u64,
        /// Whether it goes a level up over a belt it crosses.
        lifted: bool,
        loop: bool,
    };

    const foundation_m = 8;

    fn text(s: SheetSnapshot, out: *Output) Error!void {
        const w = out.w;
        const goals = try out.arena.alloc([]const u8, s.goals.len);
        for (s.goals, goals) |goal, *words| words.* = try PlanSnapshot.goalText(out, goal.per_minute, goal.unit, goal.item.name, .nearest);
        try w.print("# Build sheet: factory {d}, {s} per minute\n\n", .{ s.number, try PlanSnapshot.listText(out, goals) });
        const where = if (s.place) |p| try out.arena.print("at {f}", .{p}) else "with no place";
        try w.print("{s} {s}", .{ switch (s.status) {
            .committed => "Committed",
            .part_built => "Committed and part built",
            .built => "Built",
        }, where });
        try w.writeAll(switch (s.status) {
            .committed => ", not built yet. ",
            .part_built => ". ",
            .built => "; this sheet is the floor as fac laid it out, to check or build again. ",
        });
        try w.print("From your state in ", .{});
        try writeSafe(w, s.path);
        try w.print(", as 'fac world' lays it out; 'fac sheet {d} --json' gives it all as JSON. Tick each box as you go.\n", .{s.number});

        try w.writeAll("\n## What to bring\n\n");
        for (s.bring) |b| {
            switch (b.unit) {
                .m => try w.print("- [ ] {d} m of {s}\n", .{ b.count, b.name }),
                .buildings => if (b.kind == .foundation) {
                    const f = s.floor.?;
                    try w.print("- [ ] {d} x {s}, {d} x {d} m ({d} west to east by {d} north to south)\n", .{ b.count, b.name, f.foundation_m, f.foundation_m, f.foundations_across, f.foundations_down });
                } else {
                    try w.print("- [ ] {d} x {s}\n", .{ b.count, b.name });
                },
            }
        }
        try w.print("- [ ] Power for up to {f} MW, every machine at full clock\n", .{s.power_mw});

        if (s.costs.len > 0) {
            try w.writeAll("\n## What it costs to build\n\nEverything above, in the parts the build gun takes (belts and pipes about one part every 2 m, rounded up a run):\n\n");
            for (s.costs) |cost| try w.print("- [ ] {d} x {s}\n", .{ cost.amount, cost.item.name });
        }

        try w.writeAll("\n## Build it, in this order\n");
        var step: usize = 0;
        if (s.floor) |f| {
            step += 1;
            try w.print("\n### {d}. Lay the floor\n\n", .{step});
            try w.print("- [ ] {d} foundations, {d} west to east by {d} north to south: {d} x {d} m, for a floor of {d} x {d} m. Places below are in meters from its north-west corner, east then south.\n", .{ f.foundations, f.foundations_across, f.foundations_down, f.foundations_across * f.foundation_m, f.foundations_down * f.foundation_m, f.width_m, f.height_m });
            try w.print("- [ ] What it needs comes in on the {t} side; what it makes leaves by the {t} side.\n", .{ f.in, f.out });
            if (f.ramps > 0 and f.lifts > 0) {
                try w.print("- [ ] Where belts cross, one goes a level up: {f}, and {f} where a ramp found no room.\n", .{ count(f.ramps, "ramp"), count(f.lifts, "lift") });
            } else if (f.ramps + f.lifts > 0) {
                try w.print("- [ ] Where belts cross, one goes a level up: {f}.\n", .{if (f.ramps > 0) count(f.ramps, "ramp") else count(f.lifts, "lift")});
            }
            if (s.map.len > 0) {
                var station = false;
                for (s.map) |line| station = station or std.mem.findScalar(u8, line, '=') != null;
                try w.print("\nThe floor, a character a 2 m cell, north up: letters are blocks, arrows belts, + a crossing or a split, {s}. open floor.\n\n```text\n", .{if (station) "= the transport line's station, " else ""});
                for (s.map) |line| try w.print("{s}\n", .{line});
                try w.writeAll("```\n");
            }
        }

        if (s.mine.len > 0) {
            step += 1;
            try w.print("\n### {d}. Mine\n\n", .{step});
            for (s.mine) |e| {
                if (e.machines == 0) continue;
                try w.print("- [ ] {d} x {s} at {f}% for {s} per minute", .{ e.machines, e.machine.name, e.clock_percent, try PlanSnapshot.amountText(out, e.per_minute, e.unit, e.resource.name) });
                if (e.through_line) |line| try w.print(", all of it in on {s} ({s} passed through)", .{ try PlanSnapshot.lineText(out, line), try PlanSnapshot.amountText(out, e.passed_per_minute, e.unit, "") });
                switch (e.scope) {
                    .unlimited => try w.writeAll(", anywhere on water.\n"),
                    else => {
                        if (e.nodes.len == 0 and e.assumed_nodes.total() == 0) {
                            try w.writeAll(".\n");
                        } else try w.writeAll(", one on each node:\n");
                        for (e.nodes) |node| {
                            try w.print("  - [ ] {t} node at {f}", .{ node.purity, MapPoint{ .x = node.position.x, .y = node.position.y } });
                            if (node.distance_m) |d| try w.print(", {f} m from the factory", .{d});
                            try w.print(" ({s})\n", .{node.id});
                        }
                        for ([_]catalog.Purity{ .pure, .normal, .impure }) |purity| {
                            const n = e.assumed_nodes.get(purity);
                            if (n == 0) continue;
                            try w.print("  - [ ] {f} of your choice (no reach set, so fac picked none)\n", .{count(n, try out.arena.print("{t} node", .{purity}))});
                        }
                    },
                }
            }
        }

        if (s.transport) |t| {
            step += 1;
            try w.print("\n### {d}. The transport line\n\n", .{step});
            try w.print("- [ ] A line {f} m from the factory toward {f}, with {f}; spurs add {f} m.\n", .{ t.length_m, t.toward, count(t.stations.len, "station"), t.spur_m });
            for (t.stations, 1..) |station, k| {
                try w.print("  - [ ] Station {d}, {f} m out at {f}", .{ k, station.along_m, station.at });
                for (station.joins, 0..) |join, j| {
                    try w.print("{s}{s} from {s} by a {f} m spur", .{ if (j == 0) ": " else "; ", try PlanSnapshot.amountText(out, join.per_minute, join.unit, join.resource.name), join.id, join.spur_m });
                }
                try w.writeAll("\n");
            }
        }

        if (s.blocks.len > 0) {
            step += 1;
            try w.print("\n### {d}. Machines, from the input side\n\n", .{step});
            for (s.blocks) |b| {
                try w.print("- [ ] {s}: {d} x {s} at {f}%, {s}. Block {d} x {d} m at {d} m east, {d} m south (on foundation {d} east, {d} south)", .{ b.label, b.machines, b.machine.name, b.clock_percent, b.recipe.name, b.width_m, b.height_m, b.x_m, b.y_m, b.foundation_x, b.foundation_y });
                if (b.rows > 1) try w.print(", in {d} rows", .{b.rows});
                try w.writeAll(". Takes ");
                try ports(out, b.inputs);
                try w.writeAll("; makes ");
                try ports(out, b.outputs);
                if (b.splitters + b.mergers > 0) {
                    const split_noun = if (b.inputs.len > 0 and b.inputs[0].line.carrier == .pipe) "junction" else "splitter";
                    try w.print("; manifolds: {f}, {f}", .{ count(b.splitters, split_noun), count(b.mergers, "merger") });
                }
                try w.writeAll(".\n");
            }
        }

        if (s.belts.len > 0) {
            step += 1;
            var pipes = false;
            for (s.belts) |b| pipes = pipes or b.line.carrier == .pipe;
            try w.print("\n### {d}. {s}\n\n", .{ step, if (pipes) "Belts and pipes" else "Belts" });
            for (s.belts) |b| {
                try w.print("- [ ] {s} per minute on {s}, from {s} to {s}, about {d} m", .{ try PlanSnapshot.amountText(out, b.per_minute, b.unit, b.item.name), try PlanSnapshot.lineText(out, b.line), try FloorSnapshot.endText(out, b.from), try FloorSnapshot.endText(out, b.to), b.length_m });
                if (b.lifted) try w.writeAll(", a level up where it crosses");
                if (b.loop) try w.writeAll(", back against the flow");
                try w.writeAll("\n");
            }
        }

        if (s.outputs.len > 0) {
            step += 1;
            try w.print("\n### {d}. What leaves\n\n", .{step});
            for (s.outputs) |t| {
                try w.print("- [ ] {s} per minute", .{try PlanSnapshot.amountText(out, t.per_minute, t.unit, t.item.name)});
                if (t.overflow) {
                    try w.print(", an overflow, {s}", .{destinationPhrase(t.to.?)});
                } else if (t.surplus and t.to != null) {
                    try w.print(", surplus, {s}", .{destinationPhrase(t.to.?)});
                } else if (t.surplus) {
                    try w.writeAll(", surplus");
                }
                try w.writeAll("\n");
            }
        }

        step += 1;
        try w.print("\n### {d}. Power it, then mark it built\n\n", .{step});
        const pw = s.power;
        if (pw.floor_poles > 0) {
            try w.print("- [ ] {d} x {s} on the floor in a chain, each wired to {d} machines and the poles either side, and one line in from your grid: {f}, each under 25 m. In Mk.2 poles it takes {d}, in Mk.3 {d}.\n", .{ pw.floor_poles, pw.pole.name, pw.machines_a_pole, count(pw.floor_lines, "power line"), pw.floor_poles_mk2, pw.floor_poles_mk3 });
        }
        for (pw.nodes) |n| {
            try w.print("- [ ] To the extractor on the {t} node at {f}, {d} m away: ", .{ n.purity, MapPoint{ .x = n.position.x, .y = n.position.y }, n.distance_m });
            if (n.poles == 0) {
                try w.writeAll("a line straight from the floor's chain.\n");
            } else {
                try w.print("{d} x {s} on the way, and {f} of {d} m or less.\n", .{ n.poles, pw.pole.name, count(n.lines, "line"), std.math.divCeil(u64, n.distance_m, n.lines) catch unreachable }); // lines > 0
            }
        }
        try w.print("- [ ] Wire every machine to power: up to {f} MW.\n", .{s.power_mw});
        if (s.status == .built) {
            try w.writeAll("- [ ] It is marked built already.\n");
        } else {
            try w.writeAll("- [ ] Mark it built: Build in fac-view's play panel, or 'fac state built' at its place.\n");
        }

        if (s.unknown.len > 0) {
            try w.writeAll("\n## What fac does not know yet\n\n");
            for (s.unknown) |line| try w.print("- {s}\n", .{line});
        }
    }

    fn ports(out: *Output, list: []const FloorSnapshot.PortRow) Error!void {
        if (list.len == 0) return out.w.writeAll("nothing");
        for (list, 0..) |p, k| {
            if (k > 0) try out.w.writeAll(", ");
            try out.w.print("{s} on {s}", .{ try PlanSnapshot.amountText(out, p.per_minute, p.unit, p.item.name), try PlanSnapshot.lineText(out, p.line) });
        }
    }
};

/// The build sheet of a factory from its row in `fac world` and the plan
/// its floor was laid out from.
fn sheetOf(arena: Allocator, c: Catalog, path: []const u8, factories: usize, row: WorldSnapshot.Row, planned: *const PlanSnapshot) Error!SheetSnapshot {
    const Bring = SheetSnapshot.BringRow;
    var bring: std.ArrayList(Bring) = .empty;
    var unknown: std.ArrayList([]const u8) = .empty;
    var floor_row: ?SheetSnapshot.FloorRow = null;
    var blocks: []SheetSnapshot.BlockRow = &.{};
    var belts: []SheetSnapshot.BeltRow = &.{};
    var inputs: []const FloorSnapshot.TerminalRow = &.{};
    var outputs: []const FloorSnapshot.TerminalRow = &.{};

    // Lengths by carrier and Mk, the build cost's units they take, and
    // what splits and merges them.
    var belt_m: [2][8]u64 = @splat(@splat(0));
    var belt_units: [2][8]u64 = @splat(@splat(0));
    var splitters: u64 = 0;
    var mergers: u64 = 0;
    var junctions: u64 = 0;
    var top_belt: u8 = 0;

    if (row.floor) |f| {
        const cell: i64 = f.cell_m;
        const width_m = f.width * cell;
        const height_m = f.height * cell;
        const fm = SheetSnapshot.foundation_m;
        floor_row = .{
            .width_m = width_m,
            .height_m = height_m,
            .foundations = f.foundations,
            .foundations_across = std.math.divCeil(i64, width_m, fm) catch unreachable, // fm is not 0
            .foundations_down = std.math.divCeil(i64, height_m, fm) catch unreachable, // fm is not 0
            .in = f.in,
            .out = f.out,
            .placed_by = f.placed_by,
            .crossings = f.crossings,
            .ramps = f.ramps,
            .lifts = f.lifts,
        };
        inputs = f.inputs;
        outputs = f.outputs;

        // Blocks from the input side, column by column, as the floor lists
        // them within a column.
        blocks = try arena.alloc(SheetSnapshot.BlockRow, f.blocks.len);
        const order = try arena.alloc(usize, f.blocks.len);
        for (order, 0..) |*o, k| o.* = k;
        std.mem.sort(usize, order, f.blocks, struct {
            fn less(list: []const FloorSnapshot.BlockRow, a: usize, b: usize) bool {
                if (list[a].column != list[b].column) return list[a].column < list[b].column;
                return a < b;
            }
        }.less);
        for (order, blocks) |k, *b| {
            const src = f.blocks[k];
            const between = src.machines -| 1;
            var b_split: u64 = 0;
            var b_merge: u64 = 0;
            for (src.inputs) |p| {
                b_split += between;
                try addRun(&belt_m, &belt_units, &top_belt, p.line, p.manifold_m);
                if (p.line.carrier == .pipe) junctions += between else splitters += between;
            }
            for (src.outputs) |p| {
                b_merge += between;
                try addRun(&belt_m, &belt_units, &top_belt, p.line, p.manifold_m);
                if (p.line.carrier == .pipe) junctions += between else mergers += between;
            }
            b.* = .{
                .label = src.label,
                .column = src.column,
                .recipe = src.recipe,
                .machine = src.machine,
                .machines = src.machines,
                .rows = src.rows,
                .clock_percent = src.clock_percent,
                .x_m = src.at.x * cell,
                .y_m = src.at.y * cell,
                .width_m = src.at.width * cell,
                .height_m = src.at.height * cell,
                .foundation_x = @divFloor(src.at.x * cell, fm) + 1,
                .foundation_y = @divFloor(src.at.y * cell, fm) + 1,
                .yaw_degrees = if (src.placements.len > 0) src.placements[0].yaw_degrees else null,
                .inputs = src.inputs,
                .outputs = src.outputs,
                .splitters = b_split,
                .mergers = b_merge,
            };
        }

        // Belts: along their turns, and where one end feeds or takes
        // several, a splitter or a merger for each past the first.
        belts = try arena.alloc(SheetSnapshot.BeltRow, f.belts.len);
        for (f.belts, belts, 0..) |src, *b, k| {
            // Every cell it covers, its ends too.
            var cells: u64 = 1;
            if (src.path.len > 1) for (src.path[0 .. src.path.len - 1], src.path[1..]) |p, q| {
                cells += @abs(q.x - p.x) + @abs(q.y - p.y);
            };
            const one = cells * @as(u64, @intCast(cell));
            try addLine(&belt_m, &belt_units, &top_belt, src.line, one);
            const length = one * src.line.count;
            var lifted = false;
            for (f.routes) |r| {
                if (r.belt != k) continue;
                for (r.points) |p| lifted = lifted or p.level > 0;
            }
            b.* = .{ .item = src.item, .unit = src.unit, .per_minute = src.per_minute, .line = src.line, .from = src.from, .to = src.to, .length_m = length, .lifted = lifted, .loop = src.loop };
        }
        // In flow order: by the column each comes from, then goes to.
        const BeltOrder = struct {
            blocks: []const FloorSnapshot.BlockRow,
            fn rank(o: @This(), end: FloorSnapshot.EndRow) i64 {
                return switch (end.kind) {
                    .input => -1,
                    .block => o.blocks[end.index].column,
                    .output => std.math.maxInt(i32),
                };
            }
            fn less(o: @This(), a: SheetSnapshot.BeltRow, b: SheetSnapshot.BeltRow) bool {
                if (o.rank(a.from) != o.rank(b.from)) return o.rank(a.from) < o.rank(b.from);
                if (a.from.index != b.from.index) return a.from.index < b.from.index;
                return o.rank(a.to) < o.rank(b.to);
            }
        };
        std.mem.sort(SheetSnapshot.BeltRow, belts, BeltOrder{ .blocks = f.blocks }, BeltOrder.less);
        for (f.belts, 0..) |src, k| {
            // Count each end once, at its first belt.
            var first_from = true;
            var first_to = true;
            var from_n: u64 = 0;
            var to_n: u64 = 0;
            for (f.belts[0..k]) |other| {
                if (sameEnd(other.from, src.from) and std.mem.eql(u8, other.item.key, src.item.key)) first_from = false;
                if (sameEnd(other.to, src.to) and std.mem.eql(u8, other.item.key, src.item.key)) first_to = false;
            }
            for (f.belts) |other| {
                if (sameEnd(other.from, src.from) and std.mem.eql(u8, other.item.key, src.item.key)) from_n += 1;
                if (sameEnd(other.to, src.to) and std.mem.eql(u8, other.item.key, src.item.key)) to_n += 1;
            }
            const pipe = src.line.carrier == .pipe;
            if (first_from and from_n > 1) {
                if (pipe) junctions += from_n - 1 else splitters += from_n - 1;
            }
            if (first_to and to_n > 1) {
                if (pipe) junctions += to_n - 1 else mergers += to_n - 1;
            }
        }
        try bring.append(arena, .{ .kind = .foundation, .key = foundation_key, .name = "Foundation", .count = f.foundations, .unit = .buildings, .cost_units = f.foundations });
    } else {
        try unknown.append(arena, "Where it stands: it has no place, so fac lays no floor out for it; 'fac state origin' at the place, then build it there again.");
    }

    // Extractors, then machines, each in name order.
    var floor_machines: u64 = 0;
    for ([_]bool{ true, false }) |extractors| {
        for (planned.totals.machines) |m| {
            var is_extractor = false;
            for (planned.extraction) |e| is_extractor = is_extractor or std.mem.eql(u8, e.machine.key, m.machine.key);
            if (is_extractor != extractors) continue;
            if (!extractors) floor_machines += m.count;
            try bring.append(arena, .{ .kind = if (extractors) .extractor else .machine, .key = m.machine.key, .name = m.machine.name, .count = m.count, .unit = .buildings, .cost_units = m.count });
        }
    }
    for ([_]plan.Carrier{ .belt, .pipe }, 0..) |carrier, k| {
        for (belt_m[k], belt_units[k], 0..) |m, units, mk| {
            if (m == 0) continue;
            const name = switch (carrier) {
                .belt => try arena.print("Conveyor Belt Mk.{d}", .{mk}),
                .pipe => try arena.print("Pipeline Mk.{d}", .{mk}),
            };
            const key = switch (carrier) {
                .belt => try arena.print("Build_ConveyorBeltMk{d}_C", .{mk}),
                .pipe => if (mk == 1) "Build_Pipeline_C" else try arena.print("Build_PipelineMK{d}_C", .{mk}),
            };
            try bring.append(arena, .{ .kind = if (carrier == .belt) .belt else .pipe, .key = key, .name = name, .count = m, .unit = .m, .cost_units = units });
        }
    }
    if (splitters > 0) try bring.append(arena, .{ .kind = .splitter, .key = "Build_ConveyorAttachmentSplitter_C", .name = "Conveyor Splitter", .count = splitters, .unit = .buildings, .cost_units = splitters });
    if (mergers > 0) try bring.append(arena, .{ .kind = .merger, .key = "Build_ConveyorAttachmentMerger_C", .name = "Conveyor Merger", .count = mergers, .unit = .buildings, .cost_units = mergers });
    if (junctions > 0) try bring.append(arena, .{ .kind = .junction, .key = "Build_PipelineJunction_Cross_C", .name = "Pipeline Junction Cross", .count = junctions, .unit = .buildings, .cost_units = junctions });
    if (floor_row) |f| if (f.lifts > 0) {
        const rise_m = @max(row.floor.?.ramp_rise_m, catalog.build.lift_least_m);
        try bring.append(arena, .{
            .kind = .lift,
            .key = try arena.print("Build_ConveyorLiftMk{d}_C", .{@max(top_belt, 1)}),
            .name = try arena.print("Conveyor Lift Mk.{d}", .{@max(top_belt, 1)}),
            .count = f.lifts,
            .unit = .buildings,
            .cost_units = f.lifts * catalog.build.units(.two_m_up, rise_m),
        });
    };

    // Power: a chain of Mk.1 poles on the floor, and a line of them out to
    // each node fac knows the distance to.
    const power = try powerOf(arena, floor_machines, planned.extraction);
    if (power.floor_poles + power.nodes.len > 0) {
        var poles = power.floor_poles;
        var lines = power.floor_lines;
        var cables = power.floor_lines;
        for (power.nodes) |n| {
            poles += n.poles;
            lines += n.lines;
            cables += n.cables;
        }
        try bring.append(arena, .{ .kind = .pole, .key = power.pole.key, .name = power.pole.name, .count = poles, .unit = .buildings, .cost_units = poles });
        try bring.append(arena, .{ .kind = .line, .key = "Build_PowerLine_C", .name = "Power Line", .count = lines, .unit = .buildings, .cost_units = cables });
    }

    // The parts, in the order they first come up.
    var costs: std.ArrayList(SheetSnapshot.CostRow) = .empty;
    for (bring.items) |b| {
        const cost = catalog.build.costOf(b.key) orelse {
            try unknown.append(arena, try arena.print("What a {s} costs to build: fac has no build cost for it.", .{b.name}));
            continue;
        };
        for (cost.parts) |part| {
            const index = catalog.indexOfKey(catalog.Item, c.items, part.item) orelse continue;
            const amount = @as(u64, part.amount) * b.cost_units;
            for (costs.items) |*have| {
                if (std.mem.eql(u8, have.item.key, part.item)) {
                    have.amount += amount;
                    break;
                }
            } else try costs.append(arena, .{ .item = .of(c.items[index]), .amount = amount });
        }
    }

    if (row.floor != null) {
        try unknown.append(arena, "Where along its end each machine's ports sit: fac takes the middle of the end, so a run from a manifold across to a machine may be a meter or two off.");
        try unknown.append(arena, "Belts between blocks are measured along the floor's 2 m cells, ends and all, so each may be up to 2 m shorter in the game.");
        if (floor_row.?.ramps > 0) try unknown.append(arena, try arena.print("How the {d} belt ramps stand: each climbs {d} m over {d} m where belts cross, on poles or a raised floor as you like.", .{ floor_row.?.ramps, row.floor.?.ramp_rise_m, row.floor.?.ramp_run_m }));
    }
    if (power.floor_poles > 0) try unknown.append(arena, "How long each power line on the floor is: fac counts them, each under 25 m and so a Cable, not measured.");
    if (power.unplaced > 0) try unknown.append(arena, try arena.print("Power out to {f}: fac knows no distance to them, so counts no poles for them.", .{count(power.unplaced, "extractor")}));
    if (planned.extraction.len > 0) {
        if (row.transport != null) {
            try unknown.append(arena, "What the transport line is built of: fac gives its length, stations, and spurs, not the belts or rails along them.");
        } else {
            try unknown.append(arena, "The belts from the nodes to the floor: fac gives how far each node is, not the route.");
        }
    }

    return .{
        .path = path,
        .number = row.number,
        .factories = factories,
        .place = row.place,
        .goals = row.goals,
        .status = row.status,
        .floor = floor_row,
        .bring = bring.items,
        .power_mw = planned.totals.power_mw,
        .power = power,
        .costs = costs.items,
        .mine = planned.extraction,
        .transport = row.transport,
        .inputs = inputs,
        .outputs = outputs,
        .blocks = blocks,
        .belts = belts,
        .unknown = unknown.items,
        .map = if (row.floor) |f| f.map else &.{},
    };
}

/// The foundation a sheet's floor takes; every height costs the same.
const foundation_key = "Build_Foundation_8x1_01_C";

/// The poles and lines that wire up `floor_machines` machines on a floor,
/// in a chain of Mk.1 poles, and each extractor in `extraction` out on its
/// node, by lines straight from the factory, poles between them so none
/// is longer than 100 m.
fn powerOf(arena: Allocator, floor_machines: u64, extraction: []const PlanSnapshot.ExtractionRow) Error!SheetSnapshot.PowerRow {
    const build = catalog.build;
    const pole = build.costOf(build.poles[0].key).?; // the table's own row
    // Two of a pole's lines go to the poles either side.
    const chain = struct {
        fn poles(machines: u64, connections: u64) u64 {
            return std.math.divCeil(u64, machines, connections - 2) catch unreachable; // connections > 2
        }
    }.poles;
    const floor_poles = chain(floor_machines, build.poles[0].connections);
    var nodes: std.ArrayList(SheetSnapshot.PowerRow.NodePower) = .empty;
    var unplaced: u64 = 0;
    for (extraction) |e| {
        if (e.machines == 0) continue;
        if (e.scope == .unlimited) {
            unplaced += e.machines;
            continue;
        }
        unplaced += e.assumed_nodes.total();
        for (e.nodes) |node| {
            const d = node.distance_m orelse {
                unplaced += 1;
                continue;
            };
            const far: u64 = @intCast(@max(@divFloor(d.num + d.den - 1, d.den), 1));
            const lines = std.math.divCeil(u64, far, build.line_most_m) catch unreachable; // line_most_m > 0
            // Equal lines, each a Cable every 25 m.
            const each = std.math.divCeil(u64, far, lines) catch unreachable; // lines > 0
            try nodes.append(arena, .{
                .id = node.id,
                .purity = node.purity,
                .position = node.position,
                .distance_m = far,
                .poles = lines - 1,
                .lines = lines,
                .cables = lines * build.units(.twenty_five_m, each),
            });
        }
    }
    return .{
        .pole = .{ .key = pole.key, .name = pole.name },
        .machines_a_pole = build.poles[0].connections - 2,
        .floor_poles = floor_poles,
        .floor_lines = if (floor_machines == 0) 0 else floor_machines + floor_poles,
        .floor_poles_mk2 = chain(floor_machines, build.poles[1].connections),
        .floor_poles_mk3 = chain(floor_machines, build.poles[2].connections),
        .nodes = nodes.items,
        .unplaced = unplaced,
    };
}

/// Adds a block port's run inside its block, `run_m` rounded up to a
/// whole meter, to `line`'s carrier and Mk: the run counts every line it
/// takes already.
fn addRun(by: *[2][8]u64, units: *[2][8]u64, top_belt: *u8, line: plan.Line, run_m: ?Rational) Error!void {
    const m = run_m orelse return;
    const whole: u64 = @intCast(@divFloor(m.num + m.den - 1, m.den));
    try addLine(by, units, top_belt, .{ .carrier = line.carrier, .mk = line.mk, .count = 1 }, whole);
}

/// Adds `length` meters of each of `line`'s lines to its carrier and Mk,
/// and the build cost's units each run takes; keeps the fastest belt Mk.
fn addLine(by: *[2][8]u64, units: *[2][8]u64, top_belt: *u8, line: plan.Line, length: u64) Error!void {
    const c: usize = if (line.carrier == .pipe) 1 else 0;
    const mk = @min(line.mk, 7);
    by[c][mk] += length * line.count;
    units[c][mk] += catalog.build.units(.two_m, length) * line.count;
    if (line.carrier == .belt) top_belt.* = @max(top_belt.*, line.mk);
}

fn sameEnd(a: FloorSnapshot.EndRow, b: FloorSnapshot.EndRow) bool {
    return a.kind == b.kind and a.index == b.index;
}

// --------------------------------------------------------------- commands

/// Writes a snapshot to stdout as text, or as JSON indented by two spaces
/// with one trailing newline, each exact number with its `_fraction` string
/// (`json.zig`; Q2.2).
fn render(ctx: Context, json: bool, snapshot: anytype) Error!u8 {
    if (json) {
        try json_out.write(ctx.stdout, snapshot);
    } else {
        var out: Output = .{ .arena = ctx.arena, .w = ctx.stdout };
        try snapshot.text(&out);
    }
    return exit_ok;
}

/// `fac layout`: machines set out in rows, pairs of rows, or grids, on one
/// floor or several, at their real size (src/space/).
const LayoutSnapshot = struct {
    arrangement: Arrangement,
    machine: Ref,
    per_row: u32,
    rows: u32,
    floors: u32,
    /// Machines in all, every floor.
    count: usize,
    yaw_degrees: u16,
    /// Between neighbours in a row, along x: `--pitch`, else the least
    /// whole meter at or above `pitch_least_cm`.
    pitch_cm: i64,
    /// The least pitch that keeps neighbours apart: a machine's extent
    /// along the row.
    pitch_least_cm: i64,
    /// Whether `pitch_cm` came from `--pitch`.
    pitch_given: bool,
    /// Between the middles of rows side by side, along y; null for a row.
    row_pitch_cm: ?i64,
    /// `pair` only: the clear floor between its two rows.
    aisle_cm: ?i64,
    /// Between floors; null for one floor. The least that clears every
    /// machine and a 1 m foundation above it.
    floor_height_cm: ?i64,
    size_cm: SizeCm,
    /// The box that holds every machine.
    bounds_cm: space.Box,
    /// 8 m foundations under one floor, set from the layout's corner.
    foundations_per_floor: u64,
    /// Pairs of machines whose boxes overlap, by number, at most
    /// `max_overlaps_listed` of them.
    overlaps: []const OverlapRow,
    overlap_count: usize,
    placements: []const PlacementRow,

    const Arrangement = enum { row, grid, pair };
    const OverlapRow = struct { a: usize, b: usize };
    const PlacementRow = struct {
        number: usize,
        at_cm: space.Vec3,
        yaw_degrees: u16,
    };

    fn text(s: LayoutSnapshot, out: *Output) Error!void {
        try out.heading(s.machine.name, s.machine.key);
        const floors = if (s.floors == 1) "" else try out.arena.print(", on {d} floors", .{s.floors});
        switch (s.arrangement) {
            .row => try out.w.print("A row of {d}, at yaw {d}{s}.\n", .{ s.per_row, s.yaw_degrees, floors }),
            .grid => try out.w.print("{d} rows of {d}, at yaw {d}{s}.\n", .{ s.rows, s.per_row, s.yaw_degrees, floors }),
            .pair => try out.w.print("Two rows of {d} facing each other across the aisle, at yaw {d} and {d}{s}.\n", .{ s.per_row, s.yaw_degrees, (s.yaw_degrees + 180) % 360, floors }),
        }
        try out.w.print("Each: {f} x {f} m, {f} m tall.\n", .{ meters(s.size_cm.width), meters(s.size_cm.length), meters(s.size_cm.height) });
        if (!s.pitch_given) {
            try out.w.print("Pitch: {f} m, the least whole meter that fits (--pitch to change).\n", .{lengthMeters(s.pitch_cm)});
        } else {
            try out.w.print("Pitch: {f} m; the least that fits is {f} m.\n", .{ lengthMeters(s.pitch_cm), lengthMeters(s.pitch_least_cm) });
        }
        if (s.aisle_cm) |aisle| {
            try out.w.print("Aisle: {f} m (--aisle to change); rows {f} m apart.\n", .{ lengthMeters(aisle), lengthMeters(s.row_pitch_cm.?) });
        } else if (s.row_pitch_cm) |apart| {
            try out.w.print("Rows: {f} m apart, the least that fits.\n", .{lengthMeters(apart)});
        }
        if (s.floor_height_cm) |height| {
            try out.w.print("Floors: {f} m apart, the least that clears a machine and a 1 m foundation.\n", .{lengthMeters(height)});
        }
        const b = s.bounds_cm;
        try out.w.print("Takes: {f} x {f} m, {f} m tall, on {d} foundation{s} a floor.\n", .{
            lengthMeters(b.max.x - b.min.x),
            lengthMeters(b.max.y - b.min.y),
            lengthMeters(b.max.z - b.min.z),
            s.foundations_per_floor,
            if (s.foundations_per_floor == 1) "" else "s",
        });
        if (s.overlap_count == 0) {
            try out.w.writeAll("No machines overlap.\n");
        } else {
            try out.w.writeAll("Overlapping:");
            const shown = @min(s.overlaps.len, max_overlaps_shown);
            for (s.overlaps[0..shown], 0..) |o, index| {
                try out.w.print("{s} {d} and {d}", .{ if (index == 0) "" else ",", o.a, o.b });
            }
            if (s.overlap_count > shown) try out.w.print(", and {d} more", .{s.overlap_count - shown});
            try out.w.writeAll(".\n");
        }
        try out.w.writeByte('\n');
        var table = try out.table(&.{ "Machine", "x (m)", "y (m)", "z (m)", "Yaw" });
        for (s.placements) |p| {
            try table.row(&.{
                try out.int(p.number),
                try out.number(lengthMeters(p.at_cm.x)),
                try out.number(lengthMeters(p.at_cm.y)),
                try out.number(lengthMeters(p.at_cm.z)),
                try out.int(p.yaw_degrees),
            });
        }
        try table.finish();
    }
};

/// `fac layout floor`: a plan laid out as a floor plan (`floor_plan`), each
/// step a block of machines, belts between them, inputs and outputs on the
/// sides asked for. Cells are 2 m; `x` runs east and `y` south from the
/// floor's northwest corner.
const FloorSnapshot = struct {
    /// Every goal, in the order asked.
    goals: []const PlanSnapshot.GoalRow,
    /// Whether the plan fits the state. The floor is laid out either way.
    fits: bool,
    /// With `max`: no rate fits, so the floor is the plan at 1 a minute.
    no_rate_fits: bool,
    /// What binds when it does not fit, as `fac plan` says it.
    limits: []const []const u8,
    in: floor.Side,
    out: floor.Side,
    cell_m: u32 = floor_plan.cell_cm / map_point.cm_per_meter,
    /// In cells.
    width: i64,
    height: i64,
    /// 8 m foundations that cover it, set from its corner.
    foundations: u64,
    blocks: []const BlockRow,
    /// What comes in on `in`, and what leaves by `out`.
    inputs: []const TerminalRow,
    outputs: []const TerminalRow,
    /// With a transport line (`--toward`): everything in `inputs` comes in
    /// on it at one cell, to a station that sends each item on; belts from
    /// `input` start at the station. Null when each input has its own cell.
    ingress: ?IngressRow = null,
    belts: []const BeltRow,
    /// Block inputs a recycled byproduct feeds, where the floor can back
    /// up and stop, in block order.
    risks: []const RiskRow,
    /// Items whose byproducts leave the factory (`--export`), by name.
    exported: []const Ref,
    /// Each byproduct and where it goes, as `fac plan` gives them.
    byproducts: []const ByproductRow = &.{},
    /// Cells where two belts cross.
    crossings: u64,
    /// With `--pack spine`, where belts cross, the one across the flow
    /// goes a level up over the other: ramps up and down, each a straight
    /// run of `ramp_run_m` climbing `ramp_rise_m`, and lifts where no
    /// ramp found room.
    ramps: u64 = 0,
    lifts: u64 = 0,
    /// Crossings still on one level, where both belts share their cells
    /// with others (a split or a merge) and neither can leave the floor.
    level_crossings: u64 = 0,
    ramp_rise_m: u32 = ramp.level_cm / map_point.cm_per_meter,
    ramp_run_m: u32 = ramp.ramp_cells * ramp.cell_cm / map_point.cm_per_meter,
    /// The belts that leave the floor: by belt, into `belts`, its cells
    /// in order, each turn and each ramp's foot and top, at its level (0
    /// on the floor, 1 a level up).
    routes: []const RouteRow = &.{},
    /// Belts that run back against the flow.
    loops: u64,
    /// What the floor is scored by, fewer the better: `belt_cells` plus
    /// `empty_cells` plus `bends`. fac tries each way of putting blocks in
    /// columns and keeps the lowest, then the fewest crossings.
    fitness: u64 = 0,
    /// Cells belts cover, each once.
    belt_cells: u64 = 0,
    /// Cells inside the floor that nothing covers.
    empty_cells: u64 = 0,
    /// Turns along belts, a belt's start or end counted when it leaves or
    /// meets its side other than straight.
    bends: u64 = 0,
    /// `early`: blocks as near the input side as they go; `late`: as near
    /// what they feed.
    columns_by: floor.Columns = .early,
    /// How blocks were placed (`--pack`): `columns`, `anneal`, `spring`,
    /// or `spine`; with `columns`, `columns_by` says which rule.
    placed_by: floor.Placer = .columns,
    /// The fill the packer aimed at, in percent; null for `columns`.
    fill_target: ?u8 = null,
    /// The placer `--pack` asked for. When it differs from `placed_by`,
    /// no packed floor routed and blocks stand in columns.
    pack_asked: floor.Placer = .columns,
    /// Cells blocks cover. Over `width` times `height`, the floor's fill.
    block_cells: u64 = 0,
    /// Whether byproduct picks, passes, or sides come from the factory's
    /// latest line in the log, as `fac plan` notes.
    choices_from_log: bool = false,
    /// The floor drawn, a row of cells a line, north up.
    map: []const []const u8,

    const BlockRow = struct {
        /// Its letter on the map.
        label: []const u8,
        /// Counted from the input side, from 0.
        column: u32,
        recipe: Ref,
        machine: Ref,
        machines: u64,
        /// Rows the machines stand in, side by side (`--fold`).
        rows: u32 = 1,
        clock_percent: Rational,
        /// The cells it covers.
        at: floor.Rect,
        /// A manifold an item down its input side, then its output side,
        /// with one tap a machine.
        inputs: []const PortRow,
        outputs: []const PortRow,
        /// Where each machine stands, in row order (`floor_plan.placements`).
        placements: []const PlacementRow = &.{},
    };

    /// A machine's middle, in meters from the floor's north-west corner, x
    /// east and y south as the cells; and which way it faces, in degrees,
    /// quarter turns only, a quarter taking east to south.
    const PlacementRow = struct {
        x_m: Rational,
        y_m: Rational,
        yaw_degrees: u16,
    };

    const PortRow = struct {
        item: Ref,
        unit: []const u8,
        per_minute: Rational,
        line: plan.Line,
        /// A block's port: its belt or pipe inside the block, down each
        /// row's manifold and across to each machine's port
        /// (`floor_plan.portRuns`), in meters.
        manifold_m: ?Rational = null,
    };

    const IngressRow = struct {
        /// The edge cell the line comes in at, on the `in` side.
        at: ?floor.Point,
        /// The station's cells; a block of ports, not a building fac sizes.
        station: floor.Rect,
        /// Counted from the input side, from 0.
        column: u32,
        /// The line's cells from the edge to the station.
        path: []const floor.Point,
        /// What the line brings, in `inputs` order.
        items: []const ItemRow,

        const ItemRow = struct { item: Ref, unit: []const u8, per_minute: Rational };
    };

    const TerminalRow = struct {
        item: Ref,
        unit: []const u8,
        per_minute: Rational,
        /// The edge cell its first belt starts or ends at.
        at: ?floor.Point,
        /// Made beyond what the plan uses, not a goal.
        surplus: bool,
        /// For a surplus: what it takes to sink it.
        sink: ?SinkRow,
        /// For a surplus: where it goes, as picked with `--byproduct`:
        /// export, store, or sink; null when nothing is picked.
        to: ?[]const u8 = null,
        /// A recycled byproduct's overflow, at up to `per_minute`: none
        /// while its users take it all.
        overflow: bool = false,
        /// A raw item passed through (`--pass`): of an input, the part that
        /// runs straight to the output side; of an output, all of it.
        passed_per_minute: Rational = .zero,
    };

    /// A recycled byproduct into a block's input. When the block takes
    /// less than comes, the byproduct backs up and its maker stops; fresh
    /// input of the same item can fill the belt first, and a loop waits
    /// on itself.
    const RouteRow = struct { belt: u32, points: []const floor.Point3 };

    const RiskRow = struct {
        block: EndRow,
        item: Ref,
        unit: []const u8,
        recycled: Rational,
        fresh: Rational,
        loop: bool,
        /// Where it overflows to, so it never backs up: export, store, or
        /// sink, picked with recycle. Null when nothing takes it.
        overflow: ?[]const u8 = null,
    };

    const BeltRow = struct {
        item: Ref,
        unit: []const u8,
        per_minute: Rational,
        line: plan.Line,
        from: EndRow,
        to: EndRow,
        loop: bool,
        /// Whether it carries a byproduct, made by a step that is not the
        /// item's default.
        byproduct: bool,
        /// Whether it carries a recycled byproduct's overflow out, at up
        /// to `per_minute`.
        overflow: bool = false,
        /// The cells where it turns, in the order it flows.
        path: []const floor.Point,
    };

    /// A block by its index and letter, or an input or output by index.
    const EndRow = struct {
        kind: enum { input, block, output },
        index: u32,
        label: ?[]const u8,
    };

    fn text(s: FloorSnapshot, out: *Output) Error!void {
        const w = out.w;
        const goals = try out.arena.alloc([]const u8, s.goals.len);
        for (s.goals, goals) |goal, *words| words.* = try PlanSnapshot.goalText(out, goal.per_minute, goal.unit, goal.item.name, .nearest);
        try w.print("Floor plan: {s} per minute.\n", .{try PlanSnapshot.listText(out, goals)});
        if (s.no_rate_fits) {
            try w.print("No rate fits your state ({s}); this is the floor at 1 per minute.\n", .{try std.mem.join(out.arena, "; ", s.limits)});
        } else if (!s.fits) {
            try w.print("It does not fit your state ({s}); laid out anyway.\n", .{try std.mem.join(out.arena, "; ", s.limits)});
        }
        try w.print("In on the {t} side, out on the {t} side (--in and --out to change).\n", .{ s.in, s.out });
        if (s.choices_from_log) try w.writeAll("Picks or sides kept with this factory in your log; flags change them ('fac plan' names them).\n");
        if (s.ingress) |in| try w.print("Everything comes in on the transport line, to the station = in column {d}, which sends each item on.\n", .{in.column + 1});
        try w.print("Takes {d} m west to east by {d} m north to south, on {f}.\n", .{ s.width * s.cell_m, s.height * s.cell_m, count(s.foundations, "foundation") });
        try w.print("Belts: {d}, {f}, {f}.\n", .{ s.belts.len, count(s.crossings, "crossing"), count(s.loops, "loop") });
        if (s.ramps + s.lifts > 0) {
            if (s.level_crossings == 0) {
                try w.writeAll("Every crossing goes a level up over the other belt");
            } else {
                try w.print("Crossings go a level up over the other belt, but for {d} where both share a split or a merge", .{s.level_crossings});
            }
            try w.print(": {f}, each {d} m up over {d} m", .{ count(s.ramps, "ramp"), s.ramp_rise_m, s.ramp_run_m });
            if (s.lifts > 0) try w.print(", and {f} where a ramp found no room", .{count(s.lifts, "lift")});
            try w.writeAll(".\n");
        }
        switch (s.placed_by) {
            .columns => {
                try w.print("Score: {d} cells, lower is better: {d} of belt, {d} empty, and {f} at a cell each. Blocks stand {s}.\n", .{ s.fitness, s.belt_cells, s.empty_cells, count(s.bends, "turn"), switch (s.columns_by) {
                    .early => "as near the input side as they go",
                    .late => "as near what they feed as they go",
                } });
                if (s.pack_asked != .columns) try w.writeAll("Packing found no floor whose belts all route, so blocks stand in columns; try a lower --fill.\n");
            },
            .spine => {
                try w.print("Score: {d} cells, lower is better: {d} of belt, {d} empty, and {f} at a cell each. Blocks stand on one grid either side of a bus spine, {s}.\n", .{ s.fitness, s.belt_cells, s.empty_cells, count(s.bends, "turn"), switch (s.columns_by) {
                    .early => "each as near the input side as it goes",
                    .late => "each as near what it feeds as it goes",
                } });
            },
            .anneal, .spring => {
                try w.print("Score: {d} cells, lower is better: {d} of belt, {d} empty, and {f} at a cell each. Blocks packed {s}.\n", .{ s.fitness, s.belt_cells, s.empty_cells, count(s.bends, "turn"), switch (s.placed_by) {
                    .anneal => "by annealing, as chip floorplanners pack",
                    else => "by springs along belts, then spread",
                } });
                const area: u64 = @intCast(s.width * s.height);
                try w.print("Fill: {d}% of the floor is blocks, aiming at {d}%.\n", .{ s.block_cells * 100 / area, s.fill_target orelse 0 });
            },
        }

        try w.writeAll("\nBlocks, from the input side:\n");
        const order = try out.arena.dupe(BlockRow, s.blocks);
        std.mem.sort(BlockRow, order, {}, struct {
            fn less(_: void, a: BlockRow, b: BlockRow) bool {
                return a.column < b.column;
            }
        }.less);
        for (order) |b| {
            try w.print("  {s}  {d} x ", .{ b.label, b.machines });
            try out.safe(b.machine.name);
            try w.print(" at {f}%, ", .{b.clock_percent});
            try out.safe(b.recipe.name);
            try w.print(": {d} x {d} m, column {d}", .{ b.at.width * s.cell_m, b.at.height * s.cell_m, b.column + 1 });
            if (b.rows > 1) try w.print(", in {d} rows", .{b.rows});
            try w.writeAll("\n");
            var ports = try out.table(null);
            for (b.inputs) |port| try ports.row(&.{ "  in", try PlanSnapshot.amountText(out, port.per_minute, port.unit, port.item.name), try PlanSnapshot.lineText(out, port.line) });
            for (b.outputs) |port| try ports.row(&.{ "  out", try PlanSnapshot.amountText(out, port.per_minute, port.unit, port.item.name), try PlanSnapshot.lineText(out, port.line) });
            try ports.finish();
        }
        try terminals(out, "Comes in", s.inputs);
        try terminals(out, "Goes out", s.outputs);
        // One line an item, though it may leave by more than one belt.
        for (s.outputs, 0..) |t, index| {
            const sink = t.sink orelse continue;
            const seen = for (s.outputs[0..index]) |earlier| {
                if (earlier.sink != null and std.mem.eql(u8, earlier.item.key, t.item.key)) break true;
            } else false;
            if (!seen) try w.print("  to sink {s}\n", .{try sink.text(out)});
        }
        if (s.byproducts.len > 0) {
            try w.writeAll("Byproducts (--byproduct <item>=<picks> to change):\n");
            for (s.byproducts) |row| try w.print("  {s}\n", .{try row.text(out)});
        }
        if (s.loops > 0) {
            try w.writeAll("Loops back:\n");
            for (s.belts) |belt| {
                if (!belt.loop) continue;
                try w.print("  {s} from {s} to {s}\n", .{ try PlanSnapshot.amountText(out, belt.per_minute, belt.unit, belt.item.name), try endText(out, belt.from), try endText(out, belt.to) });
            }
        }
        if (s.risks.len > 0) {
            try w.writeAll("Overflow risks, where a recycled byproduct feeds a block. If the block takes\nless than comes, the byproduct backs up and stops its maker. Give the\nrecycled belt priority and pick where the rest overflows, such as\n--byproduct water=recycle+sink, or let it leave with --export:\n");
            for (s.risks) |risk| {
                try w.print("  {s}  {s} recycled", .{ risk.block.label.?, try PlanSnapshot.amountText(out, risk.recycled, risk.unit, risk.item.name) });
                if (risk.fresh.isPositive()) try w.print(", {s} fresh on the same input", .{try PlanSnapshot.amountText(out, risk.fresh, risk.unit, risk.item.name)});
                if (risk.loop) try w.writeAll(", in a loop");
                if (risk.overflow) |o| try w.print("; overflows {s}, so it never backs up", .{destinationPhrase(o)});
                try w.writeAll("\n");
            }
        }
        try w.print("\nMap: a character a 2 m cell, north up. Letters are blocks, arrows belts,\n+ a crossing or a split, {s}. open floor.\n\n", .{if (s.ingress != null) "= the station, " else ""});
        for (s.map) |row| try w.print("  {s}\n", .{row});
    }

    fn terminals(out: *Output, title: []const u8, list: []const TerminalRow) Error!void {
        if (list.len == 0) return;
        const parts = try out.arena.alloc([]const u8, list.len);
        for (list, parts) |t, *part| {
            const amount = try PlanSnapshot.amountText(out, t.per_minute, t.unit, t.item.name);
            part.* = if (t.passed_per_minute.isPositive() and t.surplus)
                try out.arena.print("{s} (passed through)", .{amount})
            else if (t.passed_per_minute.isPositive())
                try out.arena.print("{s} ({s} passed through)", .{ amount, try PlanSnapshot.amountText(out, t.passed_per_minute, t.unit, "") })
            else if (t.overflow)
                try out.arena.print("up to {s} (overflow {s})", .{ amount, destinationPhrase(t.to.?) })
            else if (t.surplus and t.to != null)
                try out.arena.print("{s} (surplus, {s})", .{ amount, destinationPhrase(t.to.?) })
            else if (t.surplus)
                try out.arena.print("{s} (surplus)", .{amount})
            else
                amount;
        }
        try out.w.print("{s}: {s}.\n", .{ title, try std.mem.join(out.arena, ", ", parts) });
    }

    fn endText(out: *Output, end: EndRow) Error![]const u8 {
        return switch (end.kind) {
            .block => out.arena.print("block {s}", .{end.label.?}),
            .input => "the input side",
            .output => "the output side",
        };
    }
};

/// `fac layout floor --split`: a main floor and a local floor by each user
/// of a decompressing step's output (`floor_split.zig`), and what travels
/// between them, measured against the same floors with every step on the
/// main floor's side (`kept`) and against the plan as one floor.
const SplitSnapshot = struct {
    goals: []const PlanSnapshot.GoalRow,
    /// Steps that make more items than they take, by belt.
    decompressing: []const StepRow,
    /// What one floor sends another, by item.
    links: []const LinkRow,
    /// Of `links`: items on belts, and m3 in pipes.
    items_per_minute: Rational,
    fluid_per_minute: Rational,
    /// Belt cells plus empty cells, every floor.
    score: u64,
    machines: u64,
    /// The same floors with each decompressing step on the main floor.
    kept: Kept,
    one_floor: OneFloor,
    /// Main first.
    floors: []const FloorRow,

    const StepRow = struct {
        recipe: Ref,
        /// Items out over items in, by belt.
        ratio: Rational,
    };

    const LinkRow = struct {
        item: Ref,
        unit: []const u8,
        per_minute: Rational,
        /// Floor numbers, from 1, main first.
        from: u32,
        to: u32,
    };

    const Kept = struct {
        items_per_minute: Rational,
        fluid_per_minute: Rational,
        score: u64,
        machines: u64,
    };

    const OneFloor = struct {
        score: u64,
        machines: u64,
    };

    const FloorRow = struct {
        /// From 1, main first.
        number: u32,
        kind: floor_split.Kind,
        /// For a local floor, the recipe of the step it stands by.
        by: ?Ref,
        floor: FloorSnapshot,
    };

    fn text(s: SplitSnapshot, out: *Output) Error!void {
        const w = out.w;
        const goals = try out.arena.alloc([]const u8, s.goals.len);
        for (s.goals, goals) |goal, *words| words.* = try PlanSnapshot.goalText(out, goal.per_minute, goal.unit, goal.item.name, .nearest);
        try w.print("Split floors: {s} per minute.\n", .{try PlanSnapshot.listText(out, goals)});
        if (s.decompressing.len == 0) {
            try w.writeAll("No step makes more items than it takes, so there is one floor.\n");
        } else {
            const parts = try out.arena.alloc([]const u8, s.decompressing.len);
            for (s.decompressing, parts) |step, *part| part.* = try out.arena.print("{s} {f} to 1", .{ step.recipe.name, step.ratio });
            try w.print("Decompressing, items out to items in: {s}.\n", .{try std.mem.join(out.arena, ", ", parts)});
            try w.print("{f}: the main floor, and a local floor by each step that uses what one makes.\n", .{count(s.floors.len, "floor")});
        }
        if (s.decompressing.len > 0) try s.compared(out);
        for (s.floors) |row| {
            var buffer: std.Io.Writer.Allocating = .init(out.arena);
            var inner: Output = .{ .arena = out.arena, .w = &buffer.writer };
            try row.floor.text(&inner);
            const all = buffer.written();
            // Its own first line names the goals: the heading says which floor.
            const rest = if (std.mem.findScalar(u8, all, '\n')) |end| all[end + 1 ..] else all;
            if (row.by) |by| {
                try w.print("\nFloor {d}, local, by {s}:\n", .{ row.number, by.name });
            } else {
                try w.print("\nFloor {d}, main:\n", .{row.number});
            }
            try w.writeAll(rest);
        }
    }

    /// What travels and the score, against the same floors with every
    /// decompressing step on the main floor, and against one floor.
    fn compared(s: SplitSnapshot, out: *Output) Error!void {
        const w = out.w;
        try w.print("Between floors: {s}; with decompressing steps on the main floor, {s}.\n", .{ try trafficText(out, s.items_per_minute, s.fluid_per_minute), try trafficText(out, s.kept.items_per_minute, s.kept.fluid_per_minute) });
        try w.print("Score: {d} cells over every floor; with decompressing steps on the main floor, {d}; as one floor, {d}.\n", .{ s.score, s.kept.score, s.one_floor.score });
        try w.print("Machines: {d}; as one floor, {d}.\n", .{ s.machines, s.one_floor.machines });
        for (s.links) |link| {
            try w.print("  {s} from floor {d} to floor {d}\n", .{ try PlanSnapshot.amountText(out, link.per_minute, link.unit, link.item.name), link.from, link.to });
        }
    }

    fn trafficText(out: *Output, items: Rational, fluid: Rational) Error![]const u8 {
        const solid = try out.arena.print("{f} items a minute", .{items});
        if (!fluid.isPositive()) return solid;
        return out.arena.print("{s} and {f} m3 a minute", .{ solid, fluid });
    }
};

/// The most machines `fac layout floor` lays out, all blocks together, so
/// its map stays a size to print: a late-game goal at 1 a minute needs a
/// few hundred.
const max_floor_machines = 2000;

/// `space.boxes` for a layout of one machine that has a size, which
/// `showLayout` looked up and checked.
fn layoutBoxes(arena: Allocator, machines: []const catalog.Machine, layout: space.Layout) Allocator.Error![]space.Box {
    return space.boxes(arena, machines, layout) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnknownMachine, error.NoSize => unreachable,
    };
}

/// The overlapping pairs `fac layout` keeps, and the fewer its text names.
const max_overlaps_listed = 100;
const max_overlaps_shown = 10;

/// Whole centimeters as meters, exactly, for a length or position in a
/// layout, which `max_layout_machines` and `max_layout_m` keep far inside
/// an i64.
fn lengthMeters(cm: i64) Rational {
    return map_point.cmToMeters(cm) catch unreachable;
}

const VersionSnapshot = struct {
    name: []const u8 = "fac",
    version: []const u8 = version,

    fn text(s: VersionSnapshot, out: *Output) Error!void {
        try out.w.print("{s} {s}\n", .{ s.name, s.version });
    }
};

const Session = struct {
    ctx: Context,
    data: Catalog,
    map: catalog.Map,
    json: bool,
    /// Where a failure goes under `--json`; see `run`.
    given: ?*?Failure,

    fn emit(session: Session, snapshot: anytype) Error!u8 {
        return render(session.ctx, session.json, snapshot);
    }

    /// Reports a failure: to `run` under `--json`, else as text on stderr.
    fn fail(session: Session, failure: Failure) Error!u8 {
        if (session.given) |given| {
            given.* = failure;
            return failure.exit_code;
        }
        return failure.write(session.ctx.stderr, false);
    }

    fn listItems(session: Session) Error!u8 {
        const order = try byName(catalog.Item, session.ctx.arena, session.data.items);
        const rows = try session.ctx.arena.alloc(ItemsSnapshot.Row, order.len);
        for (order, rows) |index, *row| {
            const item = session.data.items[index];
            row.* = .{ .key = item.key, .name = item.name, .form = item.form, .raw = item.raw, .sink_points = item.sink_points };
        }
        return session.emit(ItemsSnapshot{ .items = rows });
    }

    fn showItem(session: Session, query: []const u8) Error!u8 {
        const index = try session.lookup(catalog.Item, "item", "items", session.data.items, query) orelse return exit_failed;
        const found = session.data.items[index];
        const defaults = try session.defaultRule() orelse return exit_failed;
        const source = defaults.sources[index];
        var extracted_by: std.ArrayList(ExtractorRate) = .empty;
        for (try byName(catalog.Machine, session.ctx.arena, session.data.machines)) |machine_index| {
            const machine = session.data.machines[machine_index];
            if (machine.kind != .extractor) continue;
            const extractor = machine.kind.extractor;
            if (std.mem.findScalar(catalog.ItemIndex, extractor.resources, index) == null) continue;
            const rate = extractor.perMinute() catch return session.failDataTooBig(query, try session.ctx.arena.print("{s}'s rate per minute", .{machine.name}), found.name);
            try extracted_by.append(session.ctx.arena, .{ .machine = .of(machine), .per_minute = rate });
        }
        const recipe_past = try session.ctx.arena.print("a rate per minute of a recipe that makes or takes {s}", .{found.name});
        const produced_by = session.recipeRates(session.data.producers[index], index, .outputs) catch |err| switch (err) {
            error.Overflow, error.DivisionByZero => return session.failDataTooBig(query, recipe_past, found.name),
            else => |e| return e,
        };
        const consumed_by = session.recipeRates(session.data.consumers[index], index, .inputs) catch |err| switch (err) {
            error.Overflow, error.DivisionByZero => return session.failDataTooBig(query, recipe_past, found.name),
            else => |e| return e,
        };
        return session.emit(ItemSnapshot{
            .key = found.key,
            .name = found.name,
            .form = found.form,
            .unit = found.form.unit(),
            .raw = found.raw,
            .sink_points = found.sink_points,
            .description = found.description,
            .default_source = source,
            .default_recipe = switch (source) {
                .recipe => |recipe_index| .{
                    .recipe = .of(session.data.recipes[recipe_index]),
                    .machine = .of(session.data.machines[session.data.recipes[recipe_index].machine]),
                },
                else => null,
            },
            .extracted_by = extracted_by.items,
            .produced_by = produced_by,
            .consumed_by = consumed_by,
        });
    }

    /// The rate of `item` in each recipe, sorted by recipe name.
    fn recipeRates(
        session: Session,
        recipe_indexes: []const catalog.RecipeIndex,
        item: catalog.ItemIndex,
        comptime side: enum { inputs, outputs },
    ) Error![]const RecipeRate {
        const order = try session.ctx.arena.dupe(catalog.RecipeIndex, recipe_indexes);
        std.mem.sort(catalog.RecipeIndex, order, session.data.recipes, lessRecipeByName);
        const rates = try session.ctx.arena.alloc(RecipeRate, order.len);
        for (order, rates) |recipe_index, *rate| {
            const recipe = session.data.recipes[recipe_index];
            var total = Rational.zero;
            for (if (side == .inputs) recipe.inputs else recipe.outputs) |amount| {
                if (amount.item == item) total = try total.add(amount.amount);
            }
            rate.* = .{
                .recipe = .of(recipe),
                .machine = .of(session.data.machines[recipe.machine]),
                .per_minute = try recipe.perMinute(total),
            };
        }
        return rates;
    }

    fn listRecipes(session: Session, parsed: Parsed) Error!u8 {
        const arena = session.ctx.arena;
        const machine_filter = if (parsed.machine) |q| try session.lookup(catalog.Machine, "machine", "machines", session.data.machines, q) orelse return exit_failed else null;
        const produces = if (parsed.produces) |q| try session.lookup(catalog.Item, "item", "items", session.data.items, q) orelse return exit_failed else null;
        const consumes = if (parsed.consumes) |q| try session.lookup(catalog.Item, "item", "items", session.data.items, q) orelse return exit_failed else null;

        var rows: std.ArrayList(RecipesSnapshot.Row) = .empty;
        for (try byName(catalog.Recipe, arena, session.data.recipes)) |index| {
            const recipe = session.data.recipes[index];
            if (machine_filter) |m| if (recipe.machine != m) continue;
            if (produces) |i| if (!hasItem(recipe.outputs, i)) continue;
            if (consumes) |i| if (!hasItem(recipe.inputs, i)) continue;
            if (parsed.alternate and !recipe.alternate) continue;
            try rows.append(arena, .{
                .key = recipe.key,
                .name = recipe.name,
                .machine = .of(session.data.machines[recipe.machine]),
                .alternate = recipe.alternate,
                .outputs = try session.flows(recipe, recipe.outputs),
            });
        }
        return session.emit(RecipesSnapshot{ .recipes = rows.items });
    }

    fn showRecipe(session: Session, query: []const u8) Error!u8 {
        const index = try session.lookup(catalog.Recipe, "recipe", "recipes", session.data.recipes, query) orelse return exit_failed;
        const found = session.data.recipes[index];
        const machine = session.data.machines[found.machine];
        const defaults = try session.defaultRule() orelse return exit_failed;
        const default_items = try defaults.defaultFor(session.ctx.arena, index);
        const default_for = try session.ctx.arena.alloc(Ref, default_items.len);
        for (default_items, default_for) |item, *ref| ref.* = .of(session.data.items[item]);
        const past = try session.ctx.arena.print("{s}'s rate per minute", .{found.name});
        const inputs = session.flows(found, found.inputs) catch |err| switch (err) {
            error.Overflow, error.DivisionByZero => return session.failDataTooBig(query, past, found.name),
            else => |e| return e,
        };
        const outputs = session.flows(found, found.outputs) catch |err| switch (err) {
            error.Overflow, error.DivisionByZero => return session.failDataTooBig(query, past, found.name),
            else => |e| return e,
        };
        return session.emit(RecipeSnapshot{
            .key = found.key,
            .name = found.name,
            .machine = .of(machine),
            .alternate = found.alternate,
            .role = defaults.roles[index],
            .default_for = default_for,
            .cycle_seconds = found.duration,
            .power_mw = if (found.power) |range| try range.average() else machine.power,
            .power_range_mw = found.power,
            .inputs = inputs,
            .outputs = outputs,
        });
    }

    /// The default recipe rule applied to the data, or null after telling
    /// stderr why it does not apply. On the compiled-in data it always does:
    /// `src/dataset_test.zig` proves it.
    fn defaultRule(session: Session) Error!?resolve.Defaults {
        var diagnostic: resolve.Defaults.Diagnostic = .{};
        return resolve.Defaults.init(session.ctx.arena, session.data, &diagnostic) catch |err| switch (err) {
            error.OutOfMemory, error.Overflow, error.DivisionByZero => |e| return e,
            error.Ambiguous, error.NoDefault, error.Loop, error.StalePreference => {
                try session.ctx.stderr.print("fac: the default recipe rule fails for {s}: {t}\n", .{ session.data.items[diagnostic.item].key, err });
                return null;
            },
        };
    }

    fn flows(session: Session, recipe_: catalog.Recipe, amounts: []const catalog.Amount) Error![]const Flow {
        const list = try session.ctx.arena.alloc(Flow, amounts.len);
        for (amounts, list) |amount, *flow| {
            const it = session.data.items[amount.item];
            flow.* = .{
                .item = .of(it),
                .unit = it.form.unit(),
                .per_cycle = amount.amount,
                .per_minute = try recipe_.perMinute(amount.amount),
            };
        }
        return list;
    }

    fn listMachines(session: Session) Error!u8 {
        const order = try byName(catalog.Machine, session.ctx.arena, session.data.machines);
        const rows = try session.ctx.arena.alloc(MachinesSnapshot.Row, order.len);
        for (order, rows) |index, *row| {
            const machine = session.data.machines[index];
            row.* = .{
                .key = machine.key,
                .name = machine.name,
                .kind = kindOf(machine),
                .power_mw = machine.power,
                .variable_power = variablePower(machine),
                .size_cm = .of(machine.key),
                .unlock = session.data.unlocks[index],
            };
        }
        return session.emit(MachinesSnapshot{ .machines = rows });
    }

    fn showMachine(session: Session, query: []const u8) Error!u8 {
        const arena = session.ctx.arena;
        const index = try session.lookup(catalog.Machine, "machine", "machines", session.data.machines, query) orelse return exit_failed;
        const found = session.data.machines[index];
        var made: std.ArrayList(Ref) = .empty;
        var extraction: ?MachineSnapshot.Extraction = null;
        switch (found.kind) {
            .manufacturer => for (try byName(catalog.Recipe, arena, session.data.recipes)) |recipe_index| {
                const r = session.data.recipes[recipe_index];
                if (r.machine == index) try made.append(arena, .of(r));
            },
            .extractor => |extractor| {
                var resources: std.ArrayList(Ref) = .empty;
                for (try byName(catalog.Item, arena, session.data.items)) |item_index| {
                    if (std.mem.findScalar(catalog.ItemIndex, extractor.resources, item_index) == null) continue;
                    const it = session.data.items[item_index];
                    try resources.append(arena, .of(it));
                }
                const fluid = extractor.resources.len > 0 and session.data.items[extractor.resources[0]].form.isFluid();
                extraction = .{
                    .cycle_seconds = extractor.cycle,
                    .unit = if (fluid) catalog.Form.liquid.unit() else catalog.Form.solid.unit(),
                    .per_cycle = extractor.per_cycle,
                    .per_minute = extractor.perMinute() catch return session.failDataTooBig(query, try arena.print("{s}'s rate per minute", .{found.name}), found.name),
                    .resources = resources.items,
                    .site = extractor.site,
                };
            },
        }
        return session.emit(MachineSnapshot{
            .key = found.key,
            .name = found.name,
            .kind = kindOf(found),
            .description = found.description,
            .power_mw = found.power,
            .variable_power = variablePower(found),
            .recipes = made.items,
            .extractor = extraction,
            .size_cm = .of(found.key),
            .unlock = session.data.unlocks[index],
        });
    }

    fn listResources(session: Session) Error!u8 {
        const arena = session.ctx.arena;
        const map = session.map;
        var rows: std.ArrayList(ResourcesSnapshot.Row) = .empty;
        for (try byName(catalog.Item, arena, session.data.items)) |index| {
            const it = session.data.items[index];
            if (!it.raw) continue;
            const extraction = try session.extractionOf(map, index, null, "the resources") orelse return exit_failed;
            const by = try arena.alloc(ExtractorRate, extraction.len);
            for (extraction, by) |e, *rate| rate.* = .{ .machine = e.machine, .per_minute = e.per_minute };
            try rows.append(arena, .{
                .key = it.key,
                .name = it.name,
                .form = it.form,
                .unit = it.form.unit(),
                .extracted_by = by,
                .nodes = map.count(index, .node),
                .well_satellites = map.count(index, .well),
                .wells = map.wellCount(index),
                .map_max_per_minute = mapMaximum(extraction) catch return session.failDataTooBig(null, try arena.print("{s}'s map maximum", .{it.name}), "the resources"),
            });
        }
        return session.emit(ResourcesSnapshot{ .map_version = map.version, .resources = rows.items });
    }

    fn showResource(session: Session, query: []const u8) Error!u8 {
        const index = try session.lookup(catalog.Item, "resource", "items", session.data.items, query) orelse return exit_failed;
        const found = session.data.items[index];
        if (!found.raw) {
            _ = try session.fail(.{
                .@"error" = .not_raw,
                .message = try session.ctx.arena.print("{s} ({s}) is not a raw resource; see 'fac item {s}'", .{ found.name, found.key, found.key }),
                .exit_code = exit_failed,
                .query = query,
                .candidates = try session.ctx.arena.dupe(Ref, &.{.of(found)}),
            });
            return exit_failed;
        }
        const map = session.map;
        const extraction = try session.extractionOf(map, index, query, found.name) orelse return exit_failed;
        const map_max = mapMaximum(extraction) catch return session.failDataTooBig(query, try session.ctx.arena.print("{s}'s map maximum", .{found.name}), found.name);
        return session.emit(ResourceSnapshot{
            .key = found.key,
            .name = found.name,
            .form = found.form,
            .unit = found.form.unit(),
            .map_version = map.version,
            .nodes = map.count(index, .node),
            .well_satellites = map.count(index, .well),
            .wells = map.wellCount(index),
            .extraction = extraction,
            .map_max_per_minute = map_max,
        });
    }

    fn lessName(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    /// `fac scout`: places for the goals, each with its best line, the
    /// candidates no other beats (`plan.scout`).
    fn scoutPlaces(session: Session, parsed: Parsed) Error!u8 {
        const arena = session.ctx.arena;
        const c = session.data;
        const looked = switch (try session.lookupGoals(parsed)) {
            .goals => |goals| goals,
            .exit => |code| return code,
        };
        const path = parsed.state_file orelse default_state_path;
        const log = try session.readLog(path) orelse return exit_failed;
        const now = try state.replay(arena, log.events);
        // A line's reach is the state's radius, else fac's default: a
        // scout helps choose where to start, before any radius is set.
        const radius = now.radius orelse default_radius_m * map_point.cm_per_meter;
        const defaults = try session.defaultRule() orelse return exit_failed;
        const named = try arena.alloc(state.Goal, looked.targets.len);
        const goals = try arena.alloc(resolve.ItemRate, looked.targets.len);
        for (named, goals, looked.targets, looked.rates) |*goal, *rate, item, per_minute| {
            goal.* = .{ .item = item, .per_minute = per_minute.? }; // parseGoals refuses max for scout
            rate.* = .{ .item = item, .per_minute = per_minute.? };
        }
        // Committed plans of other goals hold their power and nodes.
        const seen = now.seenBy(arena, named) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return session.failTooBig(parsed),
        };
        const area: ?plan.scout.Area = if (parsed.center) |p| .{ .near = .{ .x = p.x, .y = p.y }, .within_cm = parsed.radius_cm } else null;
        var reach = seen;
        reach.radius = radius;
        if (parsed.events) return session.scoutEvents(reach, goals, area, radius, now.radius != null);
        const found = plan.scout.scout(arena, c, defaults, session.map, reach, goals, area) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotPositive => unreachable, // parseRate refuses it
            error.Overflow, error.DivisionByZero => return session.failTooBig(parsed),
        };
        const rows = try arena.alloc(ScoutSnapshot.Row, found.candidates.len);
        for (rows, found.candidates, 1..) |*row, cand, rank| row.* = try session.scoutRow(cand, rank);
        return session.emit(ScoutSnapshot{
            .goals = try session.goalRows(goals),
            .radius_m = try cmToMeters(radius),
            .radius_set = now.radius != null,
            .near = if (area) |in| in.near else null,
            .within_m = if (area) |in| try cmToMeters(@intCast(in.within_cm)) else null,
            .places = found.places,
            .covered = found.covered,
            .candidates = rows,
        });
    }

    fn goalRows(session: Session, goals: []const resolve.ItemRate) Error![]const PlanSnapshot.GoalRow {
        const arena = session.ctx.arena;
        const c = session.data;
        const goal_rows = try arena.alloc(PlanSnapshot.GoalRow, goals.len);
        for (goal_rows, goals) |*row, goal| {
            const item = c.items[goal.item];
            row.* = .{ .item = .of(item), .query = item.name, .unit = item.form.unit(), .per_minute = goal.per_minute };
        }
        return goal_rows;
    }

    /// A candidate as `fac scout` shows it; `rank` from 1, or 0 for one
    /// the search has just found.
    fn scoutRow(session: Session, cand: plan.scout.Candidate, rank: usize) Error!ScoutSnapshot.Row {
        const arena = session.ctx.arena;
        const c = session.data;
        const f = cand.features;
        const t = cand.best.transport;
        var names: std.ArrayList([]const u8) = .empty;
        for (t.stations) |station| for (station.joins) |join| {
            const name = c.items[join.resource].name;
            for (names.items) |have| {
                if (std.mem.eql(u8, have, name)) break;
            } else try names.append(arena, name);
        };
        std.mem.sort([]const u8, names.items, {}, lessName);
        var binds: std.ArrayList([]const u8) = .empty;
        for (cand.best.plan.limits) |limit| {
            if (!limit.binding()) continue;
            try binds.append(arena, switch (limit.kind) {
                .power => "power",
                .supply => c.items[limit.resource.?].name,
                .tier => c.machines[limit.machine.?].name,
            });
        }
        return .{
            .rank = rank,
            .place_node = session.map.nodes[cand.place_node].id,
            .place = cand.place,
            .toward = cand.best.toward,
            .fits = f.fits,
            .binds = binds.items,
            .cost_m = try cmToMeters(@intCast(f.cost_cm)),
            .length_m = try cmToMeters(@intCast(f.length_cm)),
            .spur_m = try cmToMeters(@intCast(f.spur_cm)),
            .longest_spur_m = try cmToMeters(@intCast(f.longest_spur_cm)),
            .stations = f.stations,
            .most_per_station = f.most_per_station,
            .resources = names.items,
            .power_mw = f.power,
            .nearest_factory_m = if (f.nearest_factory_cm) |d| try cmToMeters(@intCast(d)) else null,
            .transport = try session.transportRow(t, cand.best.plan),
        };
    }

    /// `fac scout --events`: the search as it goes, one JSON line an
    /// event (`ScoutEvents`), flushed as each place is tried.
    fn scoutEvents(session: Session, s: state.State, goals: []const resolve.ItemRate, area: ?plan.scout.Area, radius: u32, radius_set: bool) Error!u8 {
        const arena = session.ctx.arena;
        const w = session.ctx.stdout;
        const too_big: Failure = .{ .@"error" = .failed, .message = "scout: numbers past what fac computes exactly", .exit_code = exit_failed };
        const defaults = try session.defaultRule() orelse return exit_failed;
        var search = plan.scout.Search.init(arena, session.data, defaults, session.map, s, goals, area) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotPositive => unreachable, // parseRate refuses it
            error.Overflow, error.DivisionByZero => return session.fail(too_big),
        };
        try json_out.writeLine(w, ScoutEvents.Start{
            .goals = try session.goalRows(goals),
            .radius_m = try cmToMeters(radius),
            .radius_set = radius_set,
            .near = if (area) |in| in.near else null,
            .within_m = if (area) |in| try cmToMeters(@intCast(in.within_cm)) else null,
            .places = search.order.len,
        });
        var events: std.ArrayList(plan.scout.Event) = .empty;
        while (true) {
            events.clearRetainingCapacity();
            const more = search.step(&events) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotPositive => unreachable, // parseRate refuses it
                error.Overflow, error.DivisionByZero => return session.fail(too_big),
            };
            for (events.items) |event| switch (event) {
                .place => |p| try json_out.writeLine(w, ScoutEvents.Place{ .place_node = session.map.nodes[p.node].id, .place = p.at, .bound_m = try cmToMeters(@intCast(p.bound_cm)) }),
                .none => |n| try json_out.writeLine(w, ScoutEvents.None{ .place_node = session.map.nodes[n.node].id }),
                .line => |l| try json_out.writeLine(w, ScoutEvents.Line{ .candidate = l.candidate, .row = try session.scoutRow(search.all.items[l.candidate], 0) }),
                .joins => |j| try json_out.writeLine(w, ScoutEvents.Joins{ .candidate = j.candidate }),
                .beaten => |b| try json_out.writeLine(w, ScoutEvents.Beaten{ .candidate = b.candidate, .by = b.by }),
                .done => {
                    const answer = try search.result();
                    const ranked = try arena.alloc(usize, answer.candidates.len);
                    for (ranked, answer.candidates) |*index, cand| {
                        index.* = for (search.all.items, 0..) |found, k| {
                            if (found.place_node == cand.place_node) break k;
                        } else unreachable; // the answer is drawn from `all`
                    }
                    try json_out.writeLine(w, ScoutEvents.Done{ .places = answer.places, .covered = answer.covered, .candidates = ranked });
                },
            };
            try w.flush();
            if (!more) break;
        }
        return exit_ok;
    }

    fn listNodes(session: Session, parsed: Parsed) Error!u8 {
        const arena = session.ctx.arena;
        var only: ?catalog.ItemIndex = null;
        if (parsed.resource) |query| {
            const index = try session.lookup(catalog.Item, "resource", "items", session.data.items, query) orelse return exit_failed;
            const found = session.data.items[index];
            if (!found.raw) {
                return session.fail(.{
                    .@"error" = .not_raw,
                    .message = try arena.print("{s} ({s}) is not a raw resource, so it has no nodes", .{ found.name, found.key }),
                    .exit_code = exit_failed,
                    .query = query,
                    .candidates = try arena.dupe(Ref, &.{.of(found)}),
                });
            }
            only = index;
        }
        const map = session.map;

        var picked: std.ArrayList(Picked) = .empty;
        for (map.nodes) |node| {
            if (only) |resource| if (node.resource != resource) continue;
            var distance_squared: u128 = 0;
            if (parsed.center) |center| {
                if (!node.position.within(center, parsed.radius_cm)) continue;
                distance_squared = node.position.horizontalDistanceSquared(center);
            }
            try picked.append(arena, .{ .node = node, .distance_squared = distance_squared });
        }
        const SortContext = struct { items: []const catalog.Item, by_distance: bool };
        std.mem.sort(Picked, picked.items, SortContext{ .items = session.data.items, .by_distance = parsed.center != null }, struct {
            fn less(context: SortContext, a: Picked, b: Picked) bool {
                if (context.by_distance and a.distance_squared != b.distance_squared) return a.distance_squared < b.distance_squared;
                if (!context.by_distance and a.node.resource != b.node.resource) {
                    return lessByName(context.items[a.node.resource], context.items[b.node.resource]);
                }
                // Richest first, then by id so the order never depends on the file.
                if (a.node.purity != b.node.purity) return @backingInt(a.node.purity) > @backingInt(b.node.purity);
                return std.mem.lessThan(u8, a.node.id, b.node.id);
            }
        }.less);

        const rows = try arena.alloc(NodesSnapshot.Row, picked.items.len);
        const totals = try arena.alloc(?NodesSnapshot.Total, session.data.items.len);
        @memset(totals, null);
        for (picked.items, rows) |p, *row| {
            const node = p.node;
            const it = session.data.items[node.resource];
            const fastest = session.fastestExtractor(node.resource, node.site());
            const per_minute = if (fastest) |f| try f.per_minute.mul(node.purity.multiplier()) else Rational.zero;
            row.* = .{
                .id = node.id,
                .resource = .of(it),
                .unit = it.form.unit(),
                .purity = node.purity,
                .site = node.site(),
                .well = if (node.well) |well| map.wells[well] else null,
                .position = Point.of(node.position),
                .distance_m = if (parsed.center != null) try cmToMeters(@intCast(std.math.sqrt(p.distance_squared))) else null,
                .fastest = if (fastest) |f| Ref.of(session.data.machines[f.machine]) else null,
                .per_minute = per_minute,
            };
            const total = &totals[node.resource];
            if (total.* == null) total.* = .{ .resource = .of(it), .unit = it.form.unit(), .nodes = .{}, .well_satellites = .{}, .per_minute = .zero };
            switch (node.site()) {
                .node => total.*.?.nodes.add(node.purity),
                .well => total.*.?.well_satellites.add(node.purity),
                .water => unreachable, // a map node never stands on open water
            }
            total.*.?.per_minute = try total.*.?.per_minute.add(per_minute);
        }
        var summary: std.ArrayList(NodesSnapshot.Total) = .empty;
        for (try byName(catalog.Item, arena, session.data.items)) |index| {
            if (totals[index]) |total| try summary.append(arena, total);
        }
        return session.emit(NodesSnapshot{
            .map_version = map.version,
            .near = if (parsed.center) |c| .{ .x = c.x, .y = c.y } else null,
            .within_m = if (parsed.center != null) try cmToMeters(@intCast(parsed.radius_cm)) else null,
            .nodes = rows,
            .totals = summary.items,
        });
    }

    const Picked = struct { node: catalog.Node, distance_squared: u128 };
    const Fastest = struct { machine: catalog.MachineIndex, per_minute: Rational };

    /// The extractor with the highest rate that can stand on `site` and
    /// extract `resource`; ties go to the name that sorts first.
    fn fastestExtractor(session: Session, resource: catalog.ItemIndex, site: catalog.Site) ?Fastest {
        var best: ?Fastest = null;
        for (session.data.machines, 0..) |m, index| {
            if (m.kind != .extractor) continue;
            const extractor = m.kind.extractor;
            if (extractor.site != site) continue;
            if (std.mem.findScalar(catalog.ItemIndex, extractor.resources, resource) == null) continue;
            const rate = extractor.perMinute() catch continue; // a rate that overflows is never the fastest
            if (best) |b| {
                switch (rate.order(b.per_minute)) {
                    .lt => continue,
                    .eq => if (!lessByName(m, session.data.machines[b.machine])) continue,
                    .gt => {},
                }
            }
            best = .{ .machine = @intCast(index), .per_minute = rate };
        }
        return best;
    }

    /// Every extractor of `resource`, in name order, with its rates on the
    /// map. Null, the failure written, when the game data's numbers pass
    /// what fac computes exactly: `query` and `what` go in that failure.
    fn extractionOf(session: Session, map: catalog.Map, resource: catalog.ItemIndex, query: ?[]const u8, what: []const u8) Error!?[]const ResourceSnapshot.Extraction {
        const arena = session.ctx.arena;
        var list: std.ArrayList(ResourceSnapshot.Extraction) = .empty;
        for (try byName(catalog.Machine, arena, session.data.machines)) |machine_index| {
            const m = session.data.machines[machine_index];
            if (m.kind != .extractor) continue;
            const extractor = m.kind.extractor;
            if (std.mem.findScalar(catalog.ItemIndex, extractor.resources, resource) == null) continue;
            const base = extractor.perMinute() catch {
                _ = try session.failDataTooBig(query, try arena.print("{s}'s rate per minute", .{m.name}), what);
                return null;
            };
            const rates = extractionRates(map, extractor, resource, base) catch {
                _ = try session.failDataTooBig(query, try arena.print("{s}'s rate on the map", .{m.name}), what);
                return null;
            };
            try list.append(arena, .{
                .machine = .of(m),
                .site = extractor.site,
                .per_minute = base,
                .per_minute_by_purity = rates.by_purity,
                .map_per_minute = rates.map,
            });
        }
        return list.items;
    }

    // ------------------------------------------------------- state

    fn world(session: Session) state.World {
        return .{ .items = session.data.items, .recipes = session.data.recipes, .nodes = session.map.nodes };
    }

    /// Reads and decodes the log at `path`, or explains on stderr why not
    /// (null). A log that does not exist is empty.
    fn readLog(session: Session, path: []const u8) Error!?Log {
        const ctx = session.ctx;
        // A shared lock waits out an append that is under way.
        const file = ctx.dir.openFile(ctx.io, path, .{ .lock = .shared }) catch |err| switch (err) {
            error.FileNotFound => return .{ .exists = false, .bytes = "", .events = &.{} },
            else => {
                try session.cannot("open", path, err);
                return null;
            },
        };
        defer file.close(ctx.io);
        const bytes = try session.readAll(file, path) orelse return null;
        return session.decodeLog(path, bytes);
    }

    /// The bytes of the log `file`, at most `state.log.max_bytes`, or null
    /// after explaining on stderr.
    fn readAll(session: Session, file: std.Io.File, path: []const u8) Error!?[]const u8 {
        const ctx = session.ctx;
        var reader = file.reader(ctx.io, &.{});
        return reader.interface.allocRemaining(ctx.arena, .limited(state.log.max_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => {
                try session.cannot("read", path, reader.err orelse err);
                return null;
            },
            error.StreamTooLong => {
                try session.ctx.stderr.writeAll("fac: ");
                try writeSafe(session.ctx.stderr, path);
                try session.ctx.stderr.print(": {s}\n", .{state.log.too_large});
                return null;
            },
        };
    }

    fn decodeLog(session: Session, path: []const u8, bytes: []const u8) Error!?Log {
        var diagnostic: state.log.Diagnostic = .{};
        const events = state.log.decode(session.ctx.arena, bytes, session.world(), &diagnostic) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLog => {
                const stderr = session.ctx.stderr;
                try stderr.writeAll("fac: ");
                try writeSafe(stderr, path);
                if (diagnostic.line > 0) try stderr.print(":{d}", .{diagnostic.line});
                try stderr.print(": {s}\n", .{diagnostic.detail});
                return null;
            },
        };
        return .{ .exists = true, .bytes = bytes, .events = events };
    }

    fn cannot(session: Session, verb: []const u8, path: []const u8, err: anyerror) Error!void {
        const stderr = session.ctx.stderr;
        try stderr.print("fac: cannot {s} ", .{verb});
        try writeSafe(stderr, path);
        try stderr.print(": {t}\n", .{err});
    }

    /// `fac state tier 3` and the like: appends one event to the log,
    /// unless it would change nothing. `fac state built` and `fac state
    /// commit` plan their goals under the log as it stands, read under
    /// the log's lock, and log the line as planned.
    fn logEvent(session: Session, parsed: Parsed) Error!u8 {
        const ctx = session.ctx;
        const kind = parsed.command.eventKind().?;
        const goals: ?Goals = if (((kind == .built or kind == .commit or kind == .pack) and parsed.goals.len > 0) or kind == .free) switch (try session.lookupGoals(parsed)) {
            .goals => |goals| goals,
            .exit => |code| return code,
        } else null;
        const given: ?state.Event = if (parsed.event) |event| event else switch (kind) {
            .claim => state.Event{ .claim = session.world().nodeById(parsed.query) orelse {
                var id: Writer.Allocating = .init(ctx.arena);
                try writeSafe(&id.writer, parsed.query);
                return session.fail(.{
                    .@"error" = .not_found,
                    .message = try ctx.arena.print("no map node has the id '{s}'; 'fac nodes' lists them", .{id.written()}),
                    .exit_code = exit_failed,
                    .query = parsed.query,
                });
            } },
            .unlock => state.Event{ .unlock = try session.findAlternate(parsed.query) orelse return exit_failed },
            .built, .commit, .free, .pack, .rail => null, // planned once the log is read
            else => unreachable, // parse reads every other value
        };
        const path = parsed.state_file orelse default_state_path;

        // Hold the log locked from reading to appending, so two fac runs
        // cannot interleave. A missing log is created only to append to it.
        var opened: ?std.Io.File = ctx.dir.openFile(ctx.io, path, .{ .mode = .read_write, .lock = .exclusive }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => {
                try session.cannot("open", path, err);
                return exit_failed;
            },
        };
        defer if (opened) |file| file.close(ctx.io);
        const bytes = if (opened) |file| try session.readAll(file, path) orelse return exit_failed else "";
        const log = try session.decodeLog(path, bytes) orelse return exit_failed;
        const event = given orelse switch (kind) {
            .free => try session.freeEvent(log.events, goals.?, parsed.query),
            .pack => try session.packEvent(log.events, goals, parsed),
            .rail => try session.railEvent(log.events, parsed),
            else => try session.builtEvent(kind, log.events, goals, parsed),
        } orelse return exit_failed;

        const events = try std.mem.concat(ctx.arena, state.Event, &.{ log.events, &.{event} });
        const targets = try state.undoTargets(ctx.arena, events);
        var line: Writer.Allocating = .init(ctx.arena);
        try state.log.writeEvent(&line.writer, event, session.world());
        var cancels: ?u32 = null;
        if (event == .undo) {
            cancels = targets[targets.len - 1] orelse {
                try ctx.stderr.writeAll("fac: nothing to undo in ");
                try writeSafe(ctx.stderr, path);
                try ctx.stderr.writeAll("\n");
                return exit_failed;
            };
        } else if ((try state.replay(ctx.arena, log.events)).eql(try state.replay(ctx.arena, events))) {
            return session.emit(LoggedSnapshot{ .path = path, .logged = false, .number = null, .event = line.written(), .undoes = null, .undone_event = null, .note = null });
        }
        // Append in the log's own encoding, so a log saved as UTF-16 by
        // PowerShell stays one file in one encoding.
        const encoding: state.log.Encoding = .of(bytes);
        const separator = if (encoding.needsNewline(bytes)) "\n" else "";
        const appended = try encoding.encode(ctx.arena, try std.mem.concat(ctx.arena, u8, &.{ separator, line.written(), "\n" }));
        if (bytes.len + appended.len > state.log.max_bytes) {
            try ctx.stderr.writeAll("fac: ");
            try writeSafe(ctx.stderr, path);
            try ctx.stderr.print(": the event would make the log larger than {d} bytes; start another with --state\n", .{state.log.max_bytes});
            return exit_failed;
        }
        const file = opened orelse created: {
            const new = ctx.dir.createFile(ctx.io, path, .{ .read = true, .exclusive = true, .lock = .exclusive }) catch |err| switch (err) {
                // Another run created the log since we looked: start over and
                // read what it wrote.
                error.PathAlreadyExists => return session.logEvent(parsed),
                else => {
                    try session.cannot("create", path, err);
                    return exit_failed;
                },
            };
            // The lock is taken after the file is created, so another run
            // can lock it first and append. Then start over and read that.
            const length = new.length(ctx.io) catch |err| {
                new.close(ctx.io);
                try session.cannot("read", path, err);
                return exit_failed;
            };
            if (length > 0) {
                new.close(ctx.io);
                return session.logEvent(parsed);
            }
            break :created new;
        };
        opened = file;
        file.writePositionalAll(ctx.io, appended, bytes.len) catch |err| {
            try session.cannot("write", path, err);
            return exit_failed;
        };
        var undone_event: ?[]const u8 = null;
        if (cancels) |target| {
            var text: Writer.Allocating = .init(ctx.arena);
            try state.log.writeEvent(&text.writer, events[target], session.world());
            undone_event = text.written();
        }
        return session.emit(LoggedSnapshot{
            .path = path,
            .logged = true,
            .number = events.len,
            .event = line.written(),
            .undoes = if (cancels) |target| target + 1 else null,
            .undone_event = undone_event,
            .note = try session.committedNote(log.events, events),
        });
    }

    /// What a commit holds, or what is left of the committed plan a built
    /// line is part of; null for any other event.
    fn committedNote(session: Session, before: []const state.Event, after: []const state.Event) Error!?[]const u8 {
        const arena = session.ctx.arena;
        switch (after[after.len - 1]) {
            .commit => |line| return try arena.print(
                "Committed: until you log it built, it holds up to {f} MW and {f} from every other plan. Build it, then log it: fac state built",
                .{ line.power, count(line.nodes.len, "node") },
            ),
            .built => |line| {
                const was = for ((try state.replay(arena, before)).committed) |commit| {
                    if (commit.line.isOf(line.origin, line.goals)) break commit;
                } else return null;
                const open = for ((try state.replay(arena, after)).committed) |commit| {
                    if (commit.line.eql(was.line)) break true;
                } else false;
                return if (open)
                    "Part of your committed plan is built; 'fac state built' logs the rest, or --part <id> one more part."
                else
                    "Your committed plan is built in full: plan the next one on top of it.";
            },
            else => return null,
        }
    }

    /// The line `goals` make, as fac plans it under `events`: what
    /// `fac state built` logs. What is already built of the factory of the
    /// goals at the state's origin is not planned again (`plan.builtFor`),
    /// so the line is
    /// the rest of the plan, or with `part_queries` (`--part`) only those
    /// parts and what they need. Null after explaining why it is not
    /// logged: a part id the plan does not have, nothing left to build,
    /// the line does not fit, or its extractors stand on nodes it did not
    /// pick, since the state sets no origin and radius.
    fn builtEvent(session: Session, kind: state.Kind, events: []const state.Event, given: ?Goals, parsed: Parsed) Error!?state.Event {
        const typed = parsed.query;
        const part_queries = parsed.parts;
        const arena = session.ctx.arena;
        const c = session.data;
        var now = try state.replay(arena, events);
        const flagged = try session.picking(try session.defaultRule() orelse return null, parsed.byproducts, parsed.passes, parsed.imports) orelse return null;
        const pick_flag = parsed.byproducts.len > 0 or parsed.passes.len > 0 or parsed.imports.len > 0;
        var query = typed;
        const rated: []resolve.ItemRate = if (given) |goals| rated: {
            const rated = try arena.alloc(resolve.ItemRate, goals.targets.len);
            for (goals.targets, goals.rates, rated) |item, rate, *goal| goal.* = .{ .item = item, .per_minute = rate.? }; // parse refuses max here
            break :rated rated;
        } else latest: {
            // `fac state built` alone: the latest committed plan.
            if (now.committed.len == 0) {
                _ = try session.fail(.{
                    .@"error" = .failed,
                    .message = "nothing was logged: no committed plan is waiting to be built; " ++
                        "commit one first ('fac state commit <item> <rate>'), or name what you built ('fac state built <item> <rate>')",
                    .exit_code = exit_failed,
                    .query = typed,
                });
                return null;
            }
            // The latest of the factories here, else the latest anywhere;
            // it is planned at its own place, so its rest and parts are its
            // factory's wherever the player stands.
            const commit = for (0..now.committed.len) |back| {
                const open = now.committed[now.committed.len - 1 - back];
                if (state.samePlace(open.line.origin, now.origin)) break open;
            } else now.committed[now.committed.len - 1];
            const latest = commit.line;
            if (latest.origin) |place| now.origin = place;
            // Nothing of it built since, and all of it built now: the line
            // is the plan as committed, on the nodes the player built on,
            // whatever moved since.
            // A line flag replans: the line picks the nodes.
            if (part_queries.len == 0 and commit.since.len == 0 and !pick_flag and parsed.toward == null) {
                var draws = state.Draws.of(events) catch unreachable; // the log decoded, so its lines are in bounds
                draws.add(latest.power) catch {
                    _ = try session.fail(.{
                        .@"error" = .failed,
                        .message = "nothing was logged: the line's numbers grow past what fac computes exactly",
                        .exit_code = exit_failed,
                        .query = typed,
                    });
                    return null;
                };
                // A side flag changes only the side it names.
                var built = latest;
                if (parsed.in != null) built.choices.in = sideOf(parsed.sides.in);
                if (parsed.out != null) built.choices.out = sideOf(parsed.sides.out);
                if (parsed.pack != null) built.choices.pack = packingOf(parsed.sides.pack.placer);
                return .{ .built = built };
            }
            const rated = try arena.alloc(resolve.ItemRate, latest.goals.len);
            var words: std.ArrayList(u8) = .empty;
            for (latest.goals, rated, 0..) |goal, *out, index| {
                out.* = .{ .item = goal.item, .per_minute = goal.per_minute };
                const item = c.items[goal.item];
                const name = switch (try c.findItem(arena, item.name)) {
                    .one => |found| if (found == goal.item) item.name else item.key,
                    .many, .none => item.key,
                };
                try words.print(arena, "{s}{s} {s}", .{ if (index > 0) " " else "", name, try exactRate(arena, goal.per_minute) });
            }
            query = words.items;
            break :latest rated;
        };
        const what = if (kind == .commit) "plan" else "line";
        const too_big: Failure = .{
            .@"error" = .failed,
            .message = try arena.print("nothing was logged: the {s}'s numbers grow past what fac computes exactly", .{what}),
            .exit_code = exit_failed,
            .query = query,
        };
        const built_goals = try arena.alloc(state.Goal, rated.len);
        for (rated, built_goals) |goal, *out| out.* = .{ .item = goal.item, .per_minute = goal.per_minute };
        var chosen = try session.choose(flagged, parsed, now, built_goals);
        const defaults = chosen.defaults;
        // A line runs from an origin: with none, there is none to keep.
        if (now.origin == null) chosen.choices.toward = null;
        now.toward = chosen.choices.toward;
        if (kind == .commit) for (now.committed) |commit| {
            if (!commit.line.isOf(now.origin, built_goals)) continue;
            _ = try session.fail(.{
                .@"error" = .failed,
                .message = "nothing was logged: this plan is already committed at your origin; build it, then log it: fac state built",
                .exit_code = exit_failed,
                .query = query,
            });
            return null;
        };
        // Committed plans of other goals hold their power and nodes.
        var seen = now.seenBy(arena, built_goals) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                _ = try session.fail(too_big);
                return null;
            },
        };
        // `--toward best`: the line `fac plan --toward best` shows.
        if (parsed.toward_best) {
            const b = plan.transport.best(arena, c, defaults, session.map, seen, rated) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotPositive => unreachable, // every rate parsed is positive
                error.Overflow, error.DivisionByZero => {
                    _ = try session.fail(too_big);
                    return null;
                },
            } orelse {
                _ = try session.fail(.{
                    .@"error" = .failed,
                    .message = "nothing was logged: --toward best found no line; it needs an origin and a radius, and a line from the origin toward a node of a resource it mines that covers what it takes",
                    .exit_code = exit_failed,
                    .query = query,
                });
                return null;
            };
            seen.toward = b.toward;
            chosen.choices.toward = b.toward;
        }
        const holding = seen.built.len - now.built.len;
        const planned = session.plannedLine(defaults, seen, rated, query, part_queries) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return error.WriteFailed,
            error.NotPositive => unreachable, // every rate parsed is positive, and so is what a step makes
            error.Overflow, error.DivisionByZero => {
                _ = try session.fail(too_big);
                return null;
            },
            error.Explained => return null,
        };
        const p = planned.plan;
        if (p.resolution.runs.len == 0 and p.resolution.imports.len == 0) {
            // Lines with no origin count at every place, so moving does
            // not start another factory of their goals.
            const placeless = for (p.built) |index| {
                if (seen.built[index].origin == null) break true;
            } else false;
            _ = try session.fail(.{
                .@"error" = .failed,
                .message = if (p.fed.len > 0)
                    "nothing was logged: this plan builds nothing, as it takes all it needs from what other factories free; 'fac state show' lists what is freed"
                else if (placeless)
                    "nothing was logged: every part of this plan is already built, by lines logged with no origin, which count at every origin; " ++
                        "to start another factory of these goals elsewhere, first add '; origin <x> / <y>' to those lines in your log, where you built them"
                else
                    "nothing was logged: every part of this plan is already built at your origin; 'fac state show' lists the built parts, and a new 'fac state origin' starts another factory of the same goals",
                .exit_code = exit_failed,
                .query = query,
            });
            return null;
        }
        const limits = session.limitRows(p, seen, holding) catch |err| switch (err) {
            error.Overflow, error.DivisionByZero => {
                _ = try session.fail(too_big);
                return null;
            },
            else => |e| return e,
        };
        if (!p.fits()) {
            var binding: std.ArrayList(PlanSnapshot.LimitRow) = .empty;
            var messages: std.ArrayList([]const u8) = .empty;
            var tier_binds = false;
            for (limits) |limit| {
                if (!limit.binding) continue;
                try binding.append(arena, limit);
                try messages.append(arena, limit.message);
                if (limit.kind == .tier) tier_binds = true;
            }
            // Name the change the player can log: a tier when one binds.
            const such_as = if (tier_binds) "a higher tier" else "more power or reach";
            _ = try session.fail(.{
                .@"error" = .infeasible,
                .message = try arena.print("nothing was logged: the {s} does not fit your state: {s}; log what changed first, such as {s}, then the {s}", .{ what, try std.mem.join(arena, "; ", messages.items), such_as, what }),
                .exit_code = exit_failed,
                .query = query,
                .limits = binding.items,
            });
            return null;
        }
        var nodes: std.ArrayList(state.NodeIndex) = .empty;
        for (p.extraction) |e| {
            if (e.assumed.total() > 0) {
                _ = try session.fail(.{
                    .@"error" = .failed,
                    .message = try arena.print("nothing was logged: the plan does not pick the {s} nodes, since your state sets no origin and radius; " ++
                        "set them ('fac state origin', 'fac state radius') or claim the nodes you built on ('fac state claim'), then log the {s}", .{ c.items[e.resource].name, what }),
                    .exit_code = exit_failed,
                    .query = query,
                });
                return null;
            }
            for (e.nodes) |used| try nodes.append(arena, used.node);
        }
        // Recorded exactly, so the parts of a plan built one by one draw
        // what the plan does (Q1.1), unless the log's lines would then add
        // past what fac computes: then rounded up to 6 decimals, as a
        // budget is, which adds nothing to their denominators.
        var draws = state.Draws.of(events) catch unreachable; // the log decoded, so its lines are in bounds
        const recorded: ?Rational = exact: {
            draws.add(p.power) catch {
                const rounded = plan.ceilScaled(p.power) catch break :exact null;
                draws.add(rounded) catch break :exact null;
                break :exact rounded;
            };
            break :exact p.power;
        };
        const power = recorded orelse {
            _ = try session.fail(too_big);
            return null;
        };
        if (power.order(.int(state.max_power_mw)) == .gt) {
            _ = try session.fail(.{
                .@"error" = .failed,
                .message = try arena.print("nothing was logged: the {s} draws up to {f} MW, more than the {d} MW a state takes", .{ what, power, state.max_power_mw }),
                .exit_code = exit_failed,
                .query = query,
            });
            return null;
        }
        const steps = plan.builtSteps(arena, p) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                _ = try session.fail(too_big);
                return null;
            },
        };
        // What it takes of other factories' freed output, by the factory it
        // comes from, each item once in it.
        const Taken = struct { from: []const state.Goal, at: ?MapPoint, items: std.ArrayList(state.Goal) = .empty };
        var by_factory: std.ArrayList(Taken) = .empty;
        for (p.fed) |feed| {
            const factory = for (by_factory.items) |*factory| {
                if (std.meta.eql(factory.at, feed.at) and state.sameGoals(factory.from, feed.from)) break factory;
            } else factory: {
                try by_factory.append(arena, .{ .from = feed.from, .at = feed.at });
                break :factory &by_factory.items[by_factory.items.len - 1];
            };
            for (factory.items.items) |*taken| {
                if (taken.item == feed.item) {
                    taken.per_minute = taken.per_minute.add(feed.per_minute) catch {
                        _ = try session.fail(too_big);
                        return null;
                    };
                    break;
                }
            } else try factory.items.append(arena, .{ .item = feed.item, .per_minute = feed.per_minute });
        }
        const takes = try arena.alloc(state.Free, by_factory.items.len);
        for (by_factory.items, takes) |factory, *taken| taken.* = .{ .items = factory.items.items, .from = factory.from, .at = factory.at };
        const line: state.Built = .{
            .goals = built_goals,
            .origin = now.origin,
            .power = power,
            .nodes = nodes.items,
            .parts = planned.ids,
            .makes = planned.makes,
            .steps = steps,
            .takes = takes,
            .choices = chosen.choices,
        };
        return if (kind == .commit) .{ .commit = line } else .{ .built = line };
    }

    /// What `fac state free` logs: `goals`, freed from the first factory
    /// in the log whose built lines make all of them, less what earlier
    /// frees took. Null after explaining why none does.
    fn freeEvent(session: Session, events: []const state.Event, goals: Goals, query: []const u8) Error!?state.Event {
        const arena = session.ctx.arena;
        const c = session.data;
        const now = try state.replay(arena, events);
        const defaults = try session.defaultRule() orelse return null;
        const items = try arena.alloc(state.Goal, goals.targets.len);
        for (goals.targets, goals.rates, items) |item, rate, *goal| goal.* = .{ .item = item, .per_minute = rate.? }; // parse refuses max here
        const too_big: Failure = .{
            .@"error" = .failed,
            .message = "nothing was logged: the built lines' numbers grow past what fac computes exactly",
            .exit_code = exit_failed,
            .query = query,
        };
        const free = plan.freeFrom(arena, c, defaults, now, items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Overflow, error.DivisionByZero => {
                _ = try session.fail(too_big);
                return null;
            },
        };
        if (free.from) |from| return .{ .free = from };
        if (free.choices.len > 0) {
            // Several factories could give it all, none at your origin:
            // which one is the player's to say, by standing there.
            var places: Writer.Allocating = .init(arena);
            for (free.choices, 0..) |factory, index| {
                if (index > 0) try places.writer.writeAll("; ");
                try places.writer.writeAll("the factory for ");
                try writeGoalsText(&places.writer, c, factory.from);
                if (factory.at) |point| try places.writer.print(" at {f}", .{point}) else try places.writer.writeAll(" logged with no origin");
            }
            _ = try session.fail(.{
                .@"error" = .failed,
                .message = try arena.print("nothing was logged: {d} factories you built make all of that: {s}; 'fac state origin' to the one it comes from, then free it again", .{ free.choices.len, places.written() }),
                .exit_code = exit_failed,
                .query = query,
            });
            return null;
        }
        // No factory makes them all: say what built factories have left to free.
        var left: Writer.Allocating = .init(arena);
        for (free.left, 0..) |feed, index| {
            if (index > 0) try left.writer.writeAll("; ");
            try left.writer.print("{s} {f} from the factory for ", .{ c.items[feed.item].name, feed.per_minute });
            try writeGoalsText(&left.writer, c, feed.from);
            if (feed.at) |point| try left.writer.print(" at {f}", .{point});
        }
        _ = try session.fail(.{
            .@"error" = .failed,
            .message = if (free.left.len == 0)
                "nothing was logged: no factory you built makes that, or all it makes is freed already; 'fac state show' lists what built lines make"
            else
                try arena.print("nothing was logged: no one factory you built makes all of that and has it left to free; per minute, built factories have left: {s}", .{left.written()}),
            .exit_code = exit_failed,
            .query = query,
        });
        return null;
    }

    /// The pack `fac state pack` logs: the factory of `given` goals at
    /// the place (`--origin`, else the state's origin), or with none the
    /// latest committed there, else the latest built there. Null after
    /// explaining that no factory is there.
    /// `fac state rail "1; stop 1; stop 3"`: a train line, its stops named
    /// by their numbers in `fac world` and logged by their goals and place,
    /// so the line keeps its factories when a later one is numbered before
    /// them.
    fn railEvent(session: Session, events: []const state.Event, parsed: Parsed) Error!?state.Event {
        const arena = session.ctx.arena;
        const now = try state.replay(arena, events);
        const factories = try now.factories(arena);
        const named = try arena.alloc(state.FactoryRef, factories.len);
        for (factories, named) |f, *r| r.* = f.ref();
        var detail: []const u8 = "";
        const rail = state.log.decodeRail(arena, parsed.query, session.world(), &detail, named) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLog => {
                _ = try session.fail(.{
                    .@"error" = .failed,
                    .message = try arena.print("nothing was logged: {s}", .{detail}),
                    .exit_code = exit_failed,
                    .query = parsed.query,
                });
                return null;
            },
        };
        return .{ .rail = rail };
    }

    fn packEvent(session: Session, events: []const state.Event, given: ?Goals, parsed: Parsed) Error!?state.Event {
        const arena = session.ctx.arena;
        const now = try state.replay(arena, events);
        const place = parsed.origin_point orelse now.origin;
        const packing = parsed.packing.?; // parse reads it
        const where = if (place) |p| try arena.print("at {f}", .{p}) else try arena.dupe(u8, "with no origin");
        if (given) |goals| {
            const items = try arena.alloc(state.Goal, goals.targets.len);
            for (goals.targets, goals.rates, items) |item, rate, *goal| goal.* = .{ .item = item, .per_minute = rate.? }; // parse refuses max here
            // At the place itself first, then a factory logged with none;
            // with no place, the one factory of those goals.
            var found: ?state.Factory = null;
            var others: usize = 0;
            for (try now.factories(arena)) |f| {
                if (!state.sameGoals(f.goals, items) or !state.samePlace(f.origin, place)) continue;
                if (found == null or (f.origin != null and found.?.origin == null)) {
                    if (found != null) others += 1;
                    found = f;
                } else others += 1;
            }
            if (found) |f| {
                if (place == null and others > 0) {
                    _ = try session.fail(.{
                        .@"error" = .failed,
                        .message = "nothing was logged: factories of those goals stand at more than one place; --origin names the place of one, as 'fac world' lists them",
                        .exit_code = exit_failed,
                        .query = parsed.query,
                    });
                    return null;
                }
                return .{ .pack = .{ .packing = packing, .of = f.goals, .at = f.origin } };
            }
            var named: Writer.Allocating = .init(arena);
            try writeGoalsText(&named.writer, session.data, items);
            _ = try session.fail(.{
                .@"error" = .not_found,
                .message = try arena.print("nothing was logged: no factory for {s} is committed or built {s}; 'fac world' lists your factories, and --origin names the place of one", .{ named.written(), where }),
                .exit_code = exit_failed,
                .query = parsed.query,
            });
            return null;
        }
        // The latest committed here, else the latest built here.
        var k = now.committed.len;
        while (k > 0) {
            k -= 1;
            const line = now.committed[k].line;
            if (state.samePlace(line.origin, place)) return .{ .pack = .{ .packing = packing, .of = line.goals, .at = line.origin } };
        }
        k = now.built.len;
        while (k > 0) {
            k -= 1;
            const line = now.built[k];
            if (state.samePlace(line.origin, place)) return .{ .pack = .{ .packing = packing, .of = line.goals, .at = line.origin } };
        }
        _ = try session.fail(.{
            .@"error" = .failed,
            .message = try arena.print("nothing was logged: no factory is committed or built {s}; name one by its goals and --origin, as 'fac world' lists them", .{where}),
            .exit_code = exit_failed,
            .query = parsed.query,
        });
        return null;
    }

    const PlannedLine = struct { plan: plan.Plan, ids: []const []const u8, makes: ?[]const state.Goal };

    /// The plan of the line `fac state built` logs: the rest of the plan
    /// of `goals`, or with `part_queries` the parts they name, each with
    /// what it needs, and their ids and what they make. Explained after
    /// saying why a part query names no part.
    fn plannedLine(
        session: Session,
        d: resolve.Defaults,
        now: state.State,
        goals: []const resolve.ItemRate,
        query: []const u8,
        part_queries: []const []const u8,
    ) (plan.Error || error{ NotPositive, Explained } || Writer.Error)!PlannedLine {
        const arena = session.ctx.arena;
        const c = session.data;
        const factory = try plan.builtFor(arena, c, d, session.map, now, goals);
        const whole = try plan.planWith(arena, c, d, session.map, now, goals, factory);
        if (part_queries.len == 0) return .{ .plan = whole, .ids = &.{}, .makes = null };

        // The plan's parts, by id and by the name of the item each makes,
        // and the parts of this factory already built.
        const Named = struct { key: []const u8, name: []const u8 };
        const planned = try arena.alloc(Named, whole.steps.len);
        for (whole.steps, planned) |step, *named| named.* = .{ .key = try plan.partId(arena, c, step.makes[0]), .name = c.items[step.makes[0]].name };
        var built: std.ArrayList(Named) = .empty;
        for (factory.lines) |index| for (now.built[index].steps.?) |step| {
            const id = try plan.partIdOfRecipe(arena, c, d, step.recipe);
            const made = d.defaultFor(arena, step.recipe) catch |err| return err;
            try built.append(arena, .{ .key = id, .name = if (made.len > 0) c.items[made[0]].name else c.recipes[step.recipe].name });
        };
        var roots: std.ArrayList(u32) = .empty;
        for (part_queries) |wanted| {
            // A built part's exact id means that part, before any planned
            // part its words also match loosely.
            const planned_exactly = for (planned) |named| {
                if (std.mem.eql(u8, named.key, wanted)) break true;
            } else false;
            const built_exactly = for (built.items) |named| {
                if (std.mem.eql(u8, named.key, wanted)) break true;
            } else false;
            const found: catalog.Match = if (built_exactly and !planned_exactly) .{ .none = &.{} } else try catalog.find(Named, planned, arena, wanted);
            switch (found) {
                .one => |index| try roots.append(arena, index),
                .many => |indexes| {
                    _ = try session.fail(.{
                        .@"error" = .ambiguous,
                        .message = try arena.print("part '{s}' matches {d} parts of this plan; give one by its id", .{ wanted, indexes.len }),
                        .exit_code = exit_failed,
                        .query = wanted,
                        .candidates = try refs(Named, arena, planned, indexes),
                    });
                    return error.Explained;
                },
                .none => |near| {
                    if (try catalog.find(Named, built.items, arena, wanted) != .none) {
                        _ = try session.fail(.{
                            .@"error" = .failed,
                            .message = try arena.print("nothing was logged: part '{s}' of this plan is already built; 'fac state show' lists the built parts", .{wanted}),
                            .exit_code = exit_failed,
                            .query = wanted,
                        });
                        return error.Explained;
                    }
                    // The near misses, or every part when none is near.
                    var all: std.ArrayList(u16) = .empty;
                    for (0..planned.len) |index| try all.append(arena, @intCast(index));
                    _ = try session.fail(.{
                        .@"error" = .not_found,
                        .message = if (planned.len == 0)
                            try arena.print("this plan has no part '{s}': nothing of it is left to build", .{wanted})
                        else
                            try arena.print("this plan has no part '{s}'; 'fac plan {s}' lists its parts by id", .{ wanted, query }),
                        .exit_code = exit_failed,
                        .query = wanted,
                        .candidates = try refs(Named, arena, planned, if (near.len > 0) near else all.items),
                    });
                    return error.Explained;
                },
            }
        }
        const made = try plan.partGoals(arena, c, d, whole, roots.items);
        // The ids of the parts that count: a part the others use up makes
        // nothing beyond their branches.
        var ids: std.ArrayList([]const u8) = .empty;
        for (roots.items) |root| {
            const kept = for (made) |goal| {
                if (std.mem.findScalar(catalog.ItemIndex, whole.steps[root].makes, goal.item) != null) break true;
            } else false;
            if (!kept) continue;
            const seen = for (ids.items) |id| {
                if (std.mem.eql(u8, id, planned[root].key)) break true;
            } else false;
            if (!seen) try ids.append(arena, planned[root].key);
        }
        const makes = try arena.alloc(state.Goal, made.len);
        for (made, makes) |goal, *out| out.* = .{ .item = goal.item, .per_minute = goal.per_minute };
        return .{ .plan = try plan.planWith(arena, c, d, session.map, now, made, factory), .ids = ids.items, .makes = makes };
    }

    /// The alternate recipe `query` names. "pure iron ingot" finds
    /// "Alternate: Pure Iron Ingot". Null after explaining why not.
    fn findAlternate(session: Session, query: []const u8) Error!?catalog.RecipeIndex {
        const recipes = session.data.recipes;
        const arena = session.ctx.arena;
        const named = try catalog.find(catalog.Recipe, recipes, arena, query);
        if (named == .one and recipes[named.one].alternate) return named.one;
        // An alternate named "Alternate: <query>". By name first: a key can
        // hold a standard recipe's name, as Recipe_Alternate_Rotor_C does
        // for Alternate: Steel Rotor, and "rotor" means the standard Rotor.
        const prefixed = try std.mem.concat(arena, u8, &.{ "alternate ", query });
        var found: ?catalog.RecipeIndex = null;
        var matches: usize = 0;
        for (recipes, 0..) |recipe, index| {
            if (!recipe.alternate or !catalog.looselyNamed(recipe.name, prefixed)) continue;
            found = @intCast(index);
            matches += 1;
        }
        if (matches == 1) return found;
        if (matches > 1) {
            const indexes = try arena.alloc(u16, matches);
            var at: usize = 0;
            for (recipes, 0..) |recipe, index| {
                if (!recipe.alternate or !catalog.looselyNamed(recipe.name, prefixed)) continue;
                indexes[at] = @intCast(index);
                at += 1;
            }
            _ = try session.fail(.{
                .@"error" = .ambiguous,
                .message = try arena.print("'{s}' matches {d} alternate recipes", .{ query, matches }),
                .exit_code = exit_failed,
                .query = query,
                .candidates = try refs(catalog.Recipe, arena, recipes, indexes),
            });
            return null;
        }
        // By the words of a key ("coal 1" is Recipe_Alternate_Coal_1_C),
        // only when no recipe at all answers to the query.
        if (named == .none) {
            const keyed = try catalog.find(catalog.Recipe, recipes, arena, prefixed);
            if (keyed == .one and recipes[keyed.one].alternate) return keyed.one;
        }
        const index = if (named == .one) named.one else try session.lookup(catalog.Recipe, "recipe", "recipes", recipes, query) orelse return null;
        // Only a standard recipe is left: an alternate returned above.
        const recipe = recipes[index];
        _ = try session.fail(.{
            .@"error" = .not_alternate,
            .message = try arena.print("{s} ({s}) is a standard recipe; only alternate recipes are unlocked one by one", .{ recipe.name, recipe.key }),
            .exit_code = exit_failed,
            .query = query,
            .candidates = try arena.dupe(Ref, &.{.of(recipe)}),
        });
        return null;
    }

    fn showState(session: Session, parsed: Parsed) Error!u8 {
        const arena = session.ctx.arena;
        const path = parsed.state_file orelse default_state_path;
        const log = try session.readLog(path) orelse return exit_failed;
        const replayed = parsed.at_count orelse log.events.len;
        if (replayed > log.events.len) {
            try session.ctx.stderr.print("fac: --at {d} is past the end: ", .{replayed});
            try writeSafe(session.ctx.stderr, path);
            try session.ctx.stderr.print(" has {f}\n", .{count(log.events.len, "event")});
            return exit_failed;
        }
        const now = try state.replay(arena, log.events[0..replayed]);
        const origin: ?catalog.Position = if (now.origin) |p| .{ .x = p.x, .y = p.y, .z = 0 } else null;
        const claimed = try session.stateNodes(now.claimed, origin);
        const built = try arena.alloc(StateSnapshot.BuiltLine, now.built.len);
        // The default recipes name a step's part; only lines with steps
        // need them.
        var defaults: ?resolve.Defaults = null;
        for (now.built, built, 0..) |line, *row, at| {
            const goals = try arena.alloc(ItemFlow, line.goals.len);
            for (line.goals, goals) |goal, *flow| {
                const item = session.data.items[goal.item];
                flow.* = .{ .item = .of(item), .unit = item.form.unit(), .per_minute = goal.per_minute };
            }
            const ids = try arena.alloc([]const u8, line.nodes.len);
            for (line.nodes, ids) |index, *id| id.* = session.map.nodes[index].id;
            const makes: ?[]const ItemFlow = if (line.makes) |made| made: {
                const flows_ = try arena.alloc(ItemFlow, made.len);
                for (made, flows_) |amount, *flow| {
                    const item = session.data.items[amount.item];
                    flow.* = .{ .item = .of(item), .unit = item.form.unit(), .per_minute = amount.per_minute };
                }
                break :made flows_;
            } else null;
            const steps: ?[]const StateSnapshot.BuiltStepRow = if (line.steps) |logged| steps: {
                if (defaults == null) defaults = try session.defaultRule() orelse return exit_failed;
                const rows = try arena.alloc(StateSnapshot.BuiltStepRow, logged.len);
                for (logged, rows) |step, *step_row| {
                    const recipe = session.data.recipes[step.recipe];
                    step_row.* = .{
                        .part = try plan.partIdOfRecipe(arena, session.data, defaults.?, step.recipe),
                        .recipe = .of(recipe),
                        .machine = .of(session.data.machines[recipe.machine]),
                        .machines = step.machines,
                        .clock_percent = try step.clock.mul(.int(100)),
                    };
                }
                break :steps rows;
            } else null;
            const share: StateSnapshot.Share = if (line.parts.len > 0) .parts else for (now.built[0..at]) |earlier| {
                if (line.steps != null and earlier.feeds(line.origin, line.goals)) break .rest;
            } else .whole;
            row.* = .{
                .goals = goals,
                .power_mw = line.power,
                .nodes = ids,
                .share = share,
                .parts = line.parts,
                .makes = makes,
                .steps = steps,
                .origin = line.origin,
                .takes = try session.freedRows(line.takes),
                .choices = try .of(arena, session.data, line.choices),
            };
        }
        const committed = try arena.alloc(StateSnapshot.CommittedPlan, now.committed.len);
        for (now.committed, committed) |commit, *row| {
            const line = commit.line;
            const goals = try arena.alloc(ItemFlow, line.goals.len);
            for (line.goals, goals) |goal, *flow| {
                const item = session.data.items[goal.item];
                flow.* = .{ .item = .of(item), .unit = item.form.unit(), .per_minute = goal.per_minute };
            }
            const ids = try arena.alloc([]const u8, line.nodes.len);
            for (line.nodes, ids) |index, *id| id.* = session.map.nodes[index].id;
            if (defaults == null) defaults = try session.defaultRule() orelse return exit_failed;
            const steps = try arena.alloc(StateSnapshot.CommittedStepRow, line.steps.?.len); // a commit has its steps (`state.log`)
            for (line.steps.?, steps) |step, *step_row| {
                const recipe = session.data.recipes[step.recipe];
                step_row.* = .{
                    .part = try plan.partIdOfRecipe(arena, session.data, defaults.?, step.recipe),
                    .state = if (commit.isBuilt(now.built, step.recipe)) .built else .committed,
                    .recipe = .of(recipe),
                    .machine = .of(session.data.machines[recipe.machine]),
                    .machines = step.machines,
                    .clock_percent = try step.clock.mul(.int(100)),
                };
            }
            var held_nodes: usize = 0;
            for (line.nodes) |node| held_nodes += @intFromBool(!now.isOccupied(node));
            row.* = .{ .goals = goals, .power_mw = line.power, .held_power_mw = try now.heldPower(commit), .nodes = ids, .held_nodes = held_nodes, .steps = steps, .origin = line.origin, .takes = try session.freedRows(line.takes), .choices = try .of(arena, session.data, line.choices) };
        }
        // Factories: a place and goals, each line and plan in the first
        // whose place is the same point, or no origin for both, and whose
        // goals are the same items at the same rates.
        const Grouped = struct { line: state.Built, goals: []const ItemFlow, built: std.ArrayList(usize) = .empty, committed: std.ArrayList(usize) = .empty };
        var grouped: std.ArrayList(Grouped) = .empty;
        for (0..now.built.len + now.committed.len) |at| {
            const is_built = at < now.built.len;
            const line = if (is_built) now.built[at] else now.committed[at - now.built.len].line;
            const group = for (grouped.items) |*group| {
                if (std.meta.eql(group.line.origin, line.origin) and group.line.names(line.goals)) break group;
            } else new: {
                try grouped.append(arena, .{ .line = line, .goals = if (is_built) built[at].goals else committed[at - now.built.len].goals });
                break :new &grouped.items[grouped.items.len - 1];
            };
            if (is_built) try group.built.append(arena, at) else try group.committed.append(arena, at - now.built.len);
        }
        var factories: std.ArrayList(StateSnapshot.Factory) = .empty;
        for (grouped.items, 0..) |first, index| {
            // The first factory at each place leads its place's factories.
            const placed = for (grouped.items[0..index]) |earlier| {
                if (std.meta.eql(earlier.line.origin, first.line.origin)) break true;
            } else false;
            if (placed) continue;
            for (grouped.items[index..]) |group| {
                if (!std.meta.eql(group.line.origin, first.line.origin)) continue;
                try factories.append(arena, .{ .origin = group.line.origin, .goals = group.goals, .built = group.built.items, .committed = group.committed.items });
            }
        }
        const built_power = try now.builtPower();
        const unlocked = try arena.dupe(catalog.RecipeIndex, now.unlocked);
        std.mem.sort(catalog.RecipeIndex, unlocked, session.data.recipes, lessRecipeByName);
        const unlocked_refs = try arena.alloc(Ref, unlocked.len);
        for (unlocked, unlocked_refs) |index, *ref| ref.* = .of(session.data.recipes[index]);
        const freed = try session.freedRows(now.freed);
        return session.emit(StateSnapshot{
            .path = path,
            .exists = log.exists,
            .events = log.events.len,
            .replayed = replayed,
            .tier = now.tier,
            .power_mw = now.power,
            .belt = now.belt,
            .pipe = now.pipe,
            .origin = now.origin,
            .radius_m = if (now.radius) |cm| try cmToMeters(cm) else null,
            .claimed = claimed,
            .unlocked = unlocked_refs,
            .built = built,
            .built_power_mw = built_power,
            .power_left_mw = if (now.power) |budget| try budget.sub(built_power) else null,
            .built_nodes = try session.stateNodes(now.occupied, origin),
            .committed = committed,
            .factories = factories.items,
            .freed = freed,
        });
    }

    /// `fac world`: each factory in the state laid out as it was built.
    /// Every factory of the state as `fac world` lays it out: its row, its
    /// part of the world's balance, and the plan its floor was laid from.
    const WorldFactories = struct {
        path: []const u8,
        exists: bool,
        now: state.State,
        rows: []const WorldSnapshot.Row,
        parts: []const balance.Factory,
        /// The plan each factory was laid out from, in `rows` order.
        plans: []const *const PlanSnapshot,
        /// The latest committed plan of each factory, its draw added up.
        committed_mw: Rational,
    };

    fn worldFactories(session: Session, parsed: Parsed) Error!union(enum) { world: WorldFactories, exit: u8 } {
        const arena = session.ctx.arena;
        const path = parsed.state_file orelse default_state_path;
        const log = try session.readLog(path) orelse return .{ .exit = exit_failed };
        const now = try state.replay(arena, log.events);
        const factories = try now.factories(arena);
        const cancelled = try arena.alloc(bool, log.events.len);
        @memset(cancelled, false);
        for (try state.undoTargets(arena, log.events)) |target| {
            if (target) |index| cancelled[index] = true;
        }
        const rows = try arena.alloc(WorldSnapshot.Row, factories.len);
        const parts = try arena.alloc(balance.Factory, factories.len);
        const plans = try arena.alloc(*const PlanSnapshot, factories.len);
        var committed_total: Rational = .zero;
        for (factories, rows, parts, plans, 1..) |f, *row, *part, *planned_by, number| {
            const latest = f.latest(now);
            var power: Rational = .zero;
            var nodes: std.ArrayList([]const u8) = .empty;
            for (f.built) |index| {
                const line = now.built[index];
                power = try power.add(line.power);
                for (line.nodes) |node| try nodes.append(arena, session.map.nodes[node].id);
            }
            var committed_power: ?Rational = null;
            var committed_nodes: std.ArrayList([]const u8) = .empty;
            if (f.committed.len > 0) {
                const commit = now.committed[f.committed[f.committed.len - 1]].line;
                committed_power = commit.power;
                for (commit.nodes) |node| try committed_nodes.append(arena, session.map.nodes[node].id);
            }
            const goals = try arena.alloc(ItemFlow, f.goals.len);
            const words = try arena.alloc(GoalWords, f.goals.len);
            for (f.goals, goals, words) |goal, *flow, *word| {
                const item = session.data.items[goal.item];
                flow.* = .{ .item = .of(item), .unit = item.form.unit(), .per_minute = goal.per_minute };
                word.* = .{ .query = item.key, .rate = goal.per_minute };
            }
            var floor_row: ?FloorSnapshot = null;
            var transport: ?PlanSnapshot.TransportRow = null;
            var sub: Parsed = .{ .command = .layout_floor, .json = parsed.json, .state_file = parsed.state_file, .query = words[0].query, .goals = words };
            sub.as_built = .{ .factory = f.ref(), .choices = latest.choices, .until = latestEvent(log.events, cancelled, f) };
            if (f.origin) |place| {
                sub.origin_point = place;
                // Each floor laid out as its factory keeps it, else by the
                // placer asked for (`layFloor`).
                sub.sides.pack = parsed.sides.pack;
                switch (try session.layFloor(sub)) {
                    .laid => |laid| {
                        floor_row = laid.floor;
                        transport = laid.planned.snapshot.transport;
                        part.* = try balance.of(arena, laid.planned.defaults, laid.planned.plan);
                        planned_by.* = laid.planned.snapshot;
                    },
                    .exit => |code| return .{ .exit = code },
                }
            } else {
                sub.command = .plan;
                switch (try session.planGoals(sub)) {
                    .planned => |planned| {
                        part.* = try balance.of(arena, planned.defaults, planned.plan);
                        planned_by.* = planned.snapshot;
                    },
                    .exit => |code| return .{ .exit = code },
                }
            }
            if (committed_power) |mw| committed_total = try committed_total.add(mw);
            row.* = .{
                .number = number,
                .place = f.origin,
                .goals = goals,
                .status = if (f.committed.len == 0) .built else if (f.built.len == 0) .committed else .part_built,
                .built_lines = f.built.len,
                .committed_plans = f.committed.len,
                .built_power_mw = power,
                .nodes = nodes.items,
                .committed_power_mw = committed_power,
                .committed_nodes = committed_nodes.items,
                .choices = try .of(arena, session.data, latest.choices),
                .transport = transport,
                .floor = floor_row,
            };
        }
        return .{ .world = .{ .path = path, .exists = log.exists, .now = now, .rows = rows, .parts = parts, .plans = plans, .committed_mw = committed_total } };
    }

    fn showWorld(session: Session, parsed: Parsed) Error!u8 {
        const arena = session.ctx.arena;
        const world_now = switch (try session.worldFactories(parsed)) {
            .world => |w| w,
            .exit => |code| return code,
        };
        const now = world_now.now;
        const built_power = try now.builtPower();
        const power = try balance.Power.of(now.power, built_power, world_now.committed_mw);
        const parts = world_now.parts;
        const items = try balance.world(arena, parts);
        const item_rows = try arena.alloc(WorldSnapshot.BalanceRow.ItemRow, items.len);
        for (items, item_rows) |b, *row| {
            const item = session.data.items[b.item];
            const makers = try arena.alloc(usize, b.makers.len);
            for (makers, b.makers) |*n, k| n.* = k + 1;
            const takers = try arena.alloc(usize, b.takers.len);
            for (takers, b.takers) |*n, k| n.* = k + 1;
            row.* = .{
                .item = .of(item),
                .unit = item.form.unit(),
                .status = b.status,
                .made_per_minute = b.made,
                .left_per_minute = b.left,
                .taken_per_minute = b.taken,
                .stored_per_minute = b.stored,
                .sunk_per_minute = b.sunk,
                .net_per_minute = b.net,
                .makers = makers,
                .takers = takers,
            };
        }
        // Key order, as every other item list in fac's answers.
        std.mem.sort(WorldSnapshot.BalanceRow.ItemRow, item_rows, {}, struct {
            fn less(_: void, x: WorldSnapshot.BalanceRow.ItemRow, y: WorldSnapshot.BalanceRow.ItemRow) bool {
                return std.mem.order(u8, x.item.key, y.item.key) == .lt;
            }
        }.less);
        const factories = try now.factories(arena);
        const rails = try arena.alloc(WorldSnapshot.RailRow, now.rails.len);
        for (now.rails, rails) |r, *row| {
            const stops = try arena.alloc(?usize, r.stops.len);
            for (r.stops, stops) |stop, *n| {
                n.* = for (factories, 1..) |f, number| {
                    if (state.samePlace(f.origin, stop.origin) and state.sameGoals(f.goals, stop.goals)) break number;
                } else null;
            }
            const Via = @typeInfo(@FieldType(WorldSnapshot.RailRow, "via")).pointer.child;
            const via = try arena.alloc(Via, r.via.len);
            for (r.via, via) |v, *o| o.* = .{ .leg = v.leg, .at = v.at };
            const Car = @typeInfo(@FieldType(WorldSnapshot.RailRow, "cars")).pointer.child;
            const cars = try arena.alloc(Car, r.cars.len);
            for (r.cars, cars) |c, *o| o.* = .{ .car = c.car, .stop = c.stop, .job = if (c.load) .load else .unload, .item = .of(session.data.items[c.item]) };
            row.* = .{ .number = r.number, .stops = stops, .trains = r.trains, .via = via, .cars = cars };
        }
        return session.emit(WorldSnapshot{
            .rails = rails,
            .path = world_now.path,
            .exists = world_now.exists,
            .power_mw = now.power,
            .built_power_mw = built_power,
            .factories = world_now.rows,
            .balance = .{
                .power = .{ .budget_mw = power.budget, .built_mw = power.built, .committed_mw = power.committed, .spare_mw = power.spare },
                .items = item_rows,
            },
        });
    }

    /// `fac sheet`: the build sheet of one factory of the world, the one
    /// numbered, else the latest not built in full, else the last.
    fn showSheet(session: Session, parsed: Parsed) Error!u8 {
        const arena = session.ctx.arena;
        const world_now = switch (try session.worldFactories(parsed)) {
            .world => |w| w,
            .exit => |code| return code,
        };
        const rows = world_now.rows;
        if (rows.len == 0) return session.fail(.{
            .@"error" = .failed,
            .message = "no factory in your state to build yet: plan one and commit it ('fac state commit <item> <rate>'), then ask for its sheet",
            .exit_code = exit_failed,
        });
        const index: usize = if (parsed.sheet_number) |n| blk: {
            if (n > rows.len) return session.fail(.{
                .@"error" = .failed,
                .message = if (rows.len == 1)
                    try arena.print("no factory {d} in your world: it has factory 1 only; 'fac world' lists it", .{n})
                else if (rows.len == 2)
                    try arena.print("no factory {d} in your world: it has 1 and 2; 'fac world' lists them", .{n})
                else
                    try arena.print("no factory {d} in your world: it has 1 to {d}; 'fac world' lists them", .{ n, rows.len }),
                .exit_code = exit_failed,
                .query = parsed.query,
            });
            break :blk n - 1;
        } else blk: {
            var latest: ?usize = null;
            for (rows, 0..) |r, k| {
                if (r.status != .built) latest = k;
            }
            break :blk latest orelse rows.len - 1;
        };
        const row = rows[index];
        const planned = world_now.plans[index];
        return session.emit(try sheetOf(arena, session.data, world_now.path, rows.len, row, planned));
    }

    /// The index of the factory's latest built line or commit in effect in
    /// `events`: how many events came before it.
    fn latestEvent(events: []const state.Event, cancelled: []const bool, f: state.Factory) usize {
        var k = events.len;
        while (k > 0) {
            k -= 1;
            if (cancelled[k]) continue;
            const line = switch (events[k]) {
                .built, .commit => |line| line,
                else => continue,
            };
            if (line.isOf(f.origin, f.goals)) return k;
        }
        return events.len;
    }

    /// `goals` as rows of items and rates.
    /// Frees, or what a line takes, as `fac state show` lists them.
    fn freedRows(session: Session, frees: []const state.Free) Allocator.Error![]const StateSnapshot.Freed {
        const rows = try session.ctx.arena.alloc(StateSnapshot.Freed, frees.len);
        for (frees, rows) |given, *row| row.* = .{ .items = try session.goalFlows(given.items), .from = try session.goalFlows(given.from), .origin = given.at };
        return rows;
    }

    fn goalFlows(session: Session, goals: []const state.Goal) Allocator.Error![]const ItemFlow {
        const rows = try session.ctx.arena.alloc(ItemFlow, goals.len);
        for (goals, rows) |goal, *row| {
            const item = session.data.items[goal.item];
            row.* = .{ .item = .of(item), .unit = item.form.unit(), .per_minute = goal.per_minute };
        }
        return rows;
    }

    /// The nodes at `indexes`, as `fac state show` lists them.
    fn stateNodes(session: Session, indexes: []const state.NodeIndex, origin: ?catalog.Position) Error![]const StateSnapshot.ClaimedNode {
        const rows = try session.ctx.arena.alloc(StateSnapshot.ClaimedNode, indexes.len);
        for (indexes, rows) |index, *row| {
            const node = session.map.nodes[index];
            row.* = .{
                .id = node.id,
                .resource = .of(session.data.items[node.resource]),
                .purity = node.purity,
                .site = node.site(),
                .position = Point.of(node.position),
                .distance_m = if (origin) |o| try cmToMeters(@intCast(std.math.sqrt(node.position.horizontalDistanceSquared(o)))) else null,
            };
        }
        return rows;
    }

    fn listEvents(session: Session, parsed: Parsed) Error!u8 {
        const arena = session.ctx.arena;
        const path = parsed.state_file orelse default_state_path;
        const log = try session.readLog(path) orelse return exit_failed;
        const targets = try state.undoTargets(arena, log.events);
        const rows = try arena.alloc(EventsSnapshot.Row, log.events.len);
        for (log.events, targets, rows, 1..) |event, target, *row, number| {
            var line: Writer.Allocating = .init(arena);
            try state.log.writeEvent(&line.writer, event, session.world());
            row.* = .{ .number = number, .event = line.written(), .undoes = if (target) |t| t + 1 else null, .undone_by = null };
        }
        for (targets, 1..) |target, number| {
            if (target) |t| rows[t].undone_by = number;
        }
        return session.emit(EventsSnapshot{ .path = path, .exists = log.exists, .events = rows });
    }

    // ----------------------------------------------------- layout

    /// `fac layout row`, `grid`, and `pair`: the machines set out, with
    /// the floor they take; exit 1 when any overlap.
    fn showLayout(session: Session, parsed: Parsed) Error!u8 {
        const arena = session.ctx.arena;
        const words = parsed.layout;
        const index = try session.lookup(catalog.Machine, "machine", "machines", session.data.machines, parsed.query) orelse return exit_failed;
        const found = session.data.machines[index];
        const footprint = space.Footprint.ofKey(found.key) orelse return session.fail(.{
            .@"error" = .failed,
            .message = try arena.print("fac has no size for {s}, so it cannot lay it out", .{found.name}),
            .exit_code = exit_failed,
            .query = parsed.query,
        });
        const arrangement: LayoutSnapshot.Arrangement = switch (parsed.command) {
            .layout_row => .row,
            .layout_grid => .grid,
            .layout_pair => .pair,
            else => unreachable,
        };
        // The least that keeps neighbours apart is a machine's extent
        // along the row; without --pitch fac rounds it up to whole meters.
        const least = footprint.extent(words.yaw).x;
        const pitch = words.pitch_cm orelse space.minPitch(footprint, words.yaw, .x);
        const one_row = try space.row(arena, index, words.per_row, words.yaw, pitch);
        var row_pitch: ?i64 = null;
        const one_floor: []space.Placement = switch (arrangement) {
            .row => one_row,
            .grid => blk: {
                row_pitch = space.minPitch(footprint, words.yaw, .y);
                break :blk try space.grid(arena, one_row, words.rows, row_pitch.?);
            },
            .pair => blk: {
                row_pitch = footprint.extent(words.yaw).y + words.aisle_cm;
                break :blk try space.pair(arena, one_row, row_pitch.?);
            },
        };
        const floor_boxes = try layoutBoxes(arena, session.data.machines, one_floor);
        // A floor above stands on a 1 m foundation over the tallest machine.
        const floor_height = space.minFloorHeight(floor_boxes) + space.Grid.foundation_step_cm;
        const all = try space.stack(arena, one_floor, words.floors, floor_height);
        const all_boxes = try layoutBoxes(arena, session.data.machines, all);
        const bounds = space.bounds(all_boxes).?;
        const floor_bounds = space.bounds(floor_boxes).?;
        const foundations = try space.foundations(arena, floor_boxes, .{
            .origin = floor_bounds.min,
            .step = space.Grid.foundation.step,
        });
        const overlaps = try space.overlaps(arena, all_boxes);
        const overlap_rows = try arena.alloc(LayoutSnapshot.OverlapRow, @min(overlaps.len, max_overlaps_listed));
        for (overlap_rows, overlaps[0..overlap_rows.len]) |*row, o| row.* = .{ .a = o.a + 1, .b = o.b + 1 };
        const placement_rows = try arena.alloc(LayoutSnapshot.PlacementRow, all.len);
        for (placement_rows, all, 1..) |*row, p, number| row.* = .{
            .number = number,
            .at_cm = p.at,
            .yaw_degrees = @as(u16, @backingInt(p.yaw)) * 90,
        };
        const snapshot = try arena.create(LayoutSnapshot);
        snapshot.* = .{
            .arrangement = arrangement,
            .machine = .of(found),
            .per_row = words.per_row,
            .rows = words.rows,
            .floors = words.floors,
            .count = all.len,
            .yaw_degrees = @as(u16, @backingInt(words.yaw)) * 90,
            .pitch_cm = pitch,
            .pitch_least_cm = least,
            .pitch_given = words.pitch_cm != null,
            .row_pitch_cm = row_pitch,
            .aisle_cm = if (arrangement == .pair) words.aisle_cm else null,
            .floor_height_cm = if (words.floors > 1) floor_height else null,
            .size_cm = SizeCm.of(found.key).?,
            .bounds_cm = bounds,
            .foundations_per_floor = foundations,
            .overlaps = overlap_rows,
            .overlap_count = overlaps.len,
            .placements = placement_rows,
        };
        if (overlaps.len == 0) return session.emit(snapshot.*);
        if (!session.json) _ = try session.emit(snapshot.*);
        return session.fail(.{
            .@"error" = .overlap,
            .message = try arena.print("{d} {s}; the least pitch that fits is {f} m", .{
                overlaps.len,
                if (overlaps.len == 1) "pair of machines overlaps" else "pairs of machines overlap",
                lengthMeters(least),
            }),
            .exit_code = exit_failed,
            .query = parsed.query,
            .layout = snapshot,
        });
    }

    // ------------------------------------------------------- plan

    /// `fac plan` and `fac layout floor`: the plan of `parsed.goals` under
    /// the state, and its snapshot; or, after explaining, the exit code.
    fn planGoals(session: Session, parsed: Parsed) Error!union(enum) { planned: Planned, exit: u8 } {
        const arena = session.ctx.arena;
        const looked = switch (try session.lookupGoals(parsed)) {
            .goals => |goals| goals,
            .exit => |code| return .{ .exit = code },
        };
        const targets = looked.targets;
        const rates = looked.rates;
        const path = parsed.state_file orelse default_state_path;
        const log = try session.readLog(path) orelse return .{ .exit = exit_failed };
        // `--origin` plans as if the player stood there: an origin event
        // after the log's own, which is never written.
        // As built: the log as it stood when the factory's latest line was
        // logged, so its tier, belts, and the nodes others held are those
        // it was planned under.
        const logged = if (parsed.as_built) |built| log.events[0..built.until] else log.events;
        const events = if (parsed.origin_point) |point| try std.mem.concat(arena, state.Event, &.{ logged, &.{.{ .origin = point }} }) else logged;
        var now = if (parsed.as_built) |built| try state.replayExcept(arena, events, built.factory) else try state.replay(arena, events);
        // `--toward` runs the factory's line that way, for this plan only.
        if (parsed.toward_point) |point| now.toward = point;
        const flagged = try session.picking(try session.defaultRule() orelse return .{ .exit = exit_failed }, parsed.byproducts, parsed.passes, parsed.imports) orelse return .{ .exit = exit_failed };
        // Committed plans of other goals hold their power and nodes; with
        // max, every committed plan does, since a plan at its most is of
        // no rate yet.
        const at_rates = for (rates) |rate| {
            if (rate == null) break false;
        } else true;
        const named = try arena.alloc(state.Goal, if (at_rates) targets.len else 0);
        for (named, 0..) |*goal, index| goal.* = .{ .item = targets[index], .per_minute = rates[index].? };
        // The factory's choices from the log, unless flags give them.
        var chosen = try session.choose(flagged, parsed, now, named);
        var defaults = chosen.defaults;
        for (parsed.uses) |name| {
            const recipe = try session.findAlternate(name) orelse return .{ .exit = exit_failed };
            const made = session.data.recipes[recipe].outputs[0].item;
            if (session.data.items[made].raw) return .{ .exit = try session.fail(.{
                .@"error" = .failed,
                .message = try arena.print("{s} makes {s}, a raw resource, which fac extracts and never makes", .{ session.data.recipes[recipe].name, session.data.items[made].name }),
                .exit_code = exit_failed,
                .query = name,
            }) };
            var diagnostic: resolve.Defaults.Diagnostic = .{};
            defaults = defaults.using(arena, session.data, recipe, &diagnostic) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .exit = try session.fail(.{
                    .@"error" = .failed,
                    .message = try arena.print("with {s}, the recipes that make {s} would loop through each other", .{ session.data.recipes[recipe].name, session.data.items[diagnostic.item].name }),
                    .exit_code = exit_failed,
                    .query = name,
                }) },
            };
        }
        now.toward = chosen.choices.toward;
        var seen = now.seenBy(arena, named) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .exit = try session.failTooBig(parsed) },
        };
        // `--toward best`: fac picks the line, of those toward every node
        // the plan mines, that covers it with the least line and spurs.
        var picked_line: ?plan.transport.Best = null;
        if (parsed.toward_best) {
            if (!at_rates) return .{ .exit = try session.fail(.{
                .@"error" = .usage,
                .message = "--toward best picks a line for goals at rates, not max: give a rate",
                .exit_code = exit_usage,
                .query = parsed.query,
            }) };
            const goals = try arena.alloc(resolve.ItemRate, named.len);
            for (named, goals) |goal, *out| out.* = .{ .item = goal.item, .per_minute = goal.per_minute };
            picked_line = plan.transport.best(arena, session.data, defaults, session.map, seen, goals) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotPositive => unreachable, // parseRate refuses it
                error.Overflow, error.DivisionByZero => return .{ .exit = try session.failTooBig(parsed) },
            };
            if (picked_line) |b| {
                now.toward = b.toward;
                seen.toward = b.toward;
                chosen.choices.toward = b.toward;
            }
        }
        const planned = session.planAndSuggest(defaults, seen, targets, rates) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotPositive => unreachable, // parseRate refuses it, and maxRate gives none
            error.Overflow, error.DivisionByZero => return .{ .exit = try session.failTooBig(parsed) },
        };
        const snapshot = try arena.create(PlanSnapshot);
        snapshot.* = session.planSnapshot(planned.plan, planned.lift, defaults, now, seen, path, log) catch |err| switch (err) {
            error.Overflow, error.DivisionByZero => return .{ .exit = try session.failTooBig(parsed) },
            else => |e| return e,
        };
        if (snapshot.transport) |*line| {
            if (picked_line) |b| {
                line.chosen = true;
                var notes: std.ArrayList([]const u8) = .fromOwnedSlice(@constCast(snapshot.notes));
                try notes.append(arena, try arena.print("fac chose the line toward {f}: of {d} lines from your origin toward the nodes the plan mines, it covers the supply with the least line and spurs.", .{ b.toward, b.tried }));
                snapshot.notes = notes.items;
            } else if (parsed.command == .plan) better: {
                // A line the player gave: say when another costs less.
                const goals = try arena.alloc(resolve.ItemRate, planned.plan.goals.len);
                @memcpy(goals, planned.plan.goals);
                const b = plan.transport.best(arena, session.data, defaults, session.map, seen, goals) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // No better line to offer: the plan stands as it is.
                    error.NotPositive, error.Overflow, error.DivisionByZero => break :better,
                } orelse break :better;
                const cost = try cmToMeters(@intCast(b.transport.cost()));
                if (cost.order(line.cost_m) != .lt) break :better;
                line.better = .{
                    .toward = b.toward,
                    .length_m = try cmToMeters(@intCast(b.transport.length_cm)),
                    .spur_m = try cmToMeters(@intCast(b.transport.spur_cm)),
                    .cost_m = cost,
                    .tried = b.tried,
                };
            }
        } else if (parsed.toward_best) {
            var notes: std.ArrayList([]const u8) = .fromOwnedSlice(@constCast(snapshot.notes));
            try notes.append(arena, "--toward best found no line: it needs an origin and a radius, and a line from the origin toward a node the plan mines that covers the supply.");
            snapshot.notes = notes.items;
        }
        if (chosen.from_log or !chosen.replaced.isEmpty()) {
            var notes: std.ArrayList([]const u8) = .fromOwnedSlice(@constCast(snapshot.notes));
            if (chosen.from_log) try notes.append(arena, try arena.print("Kept with this factory in your log: {s}. Give --byproduct, --export, --pass, --import, --in, --out, or --toward to change them{s}.", .{ try choicesText(arena, session.data, chosen.kept), if (chosen.kept.pack != null) ", and 'fac state pack' its packing" else "" }));
            if (!chosen.replaced.isEmpty()) try notes.append(arena, try arena.print("Your flags replace these kept with this factory in your log, in this plan only: {s}.", .{try choicesText(arena, session.data, chosen.replaced)}));
            snapshot.notes = notes.items;
            snapshot.choices_from_log = chosen.from_log;
        }
        return .{ .planned = .{ .plan = planned.plan, .defaults = defaults, .snapshot = snapshot, .none_fits = planned.none_fits, .choices = chosen.choices } };
    }

    const Chosen = struct {
        defaults: resolve.Defaults,
        choices: state.Choices,
        from_log: bool,
        /// The parts of `choices` taken from the log.
        kept: state.Choices = .{},
        /// The log's picks and passes that flags replace.
        replaced: state.Choices = .{},
    };

    /// The choices a plan of `goals` at the state's origin is made with:
    /// the flags' (`picking`) over those of the latest line of the factory
    /// in the log, committed or built. A byproduct flag replaces its item's
    /// picks, `--pass` all the passes, `--import` all the imports, and a
    /// side flag its side.
    fn choose(session: Session, flagged: Flagged, parsed: Parsed, now: state.State, goals: []const state.Goal) Error!Chosen {
        const arena = session.ctx.arena;
        const n = session.data.items.len;
        const d = flagged.defaults;
        const stored: state.Choices = if (parsed.as_built) |built| built.choices else if (goals.len == 0) .{} else latestChoices(now, goals);
        var with = d;
        var kept: state.Choices = .{};
        var replaced: state.Choices = .{};

        // Byproduct picks, item by item.
        const handling = try arena.alloc(resolve.Handling, n);
        for (handling, 0..) |*h, item| h.* = d.handlingOf(@intCast(item));
        var kept_picks: std.ArrayList(state.Pick) = .empty;
        var replaced_picks: std.ArrayList(state.Pick) = .empty;
        for (stored.picks) |pick| {
            if (flagged.named.len > 0 and flagged.named[pick.item]) {
                try replaced_picks.append(arena, pick);
            } else {
                handling[pick.item] = pick.handling;
                try kept_picks.append(arena, pick);
            }
        }
        with.handling = handling;
        kept.picks = kept_picks.items;
        replaced.picks = replaced_picks.items;
        var picks: std.ArrayList(state.Pick) = .empty;
        for (handling, 0..) |h, item| if (h != resolve.Handling{}) try picks.append(arena, .{ .item = @intCast(item), .handling = h });

        // Passes, all at once.
        var passed: []const catalog.ItemIndex = stored.passed;
        if (parsed.passes.len > 0) {
            replaced.passed = stored.passed;
            var list: std.ArrayList(catalog.ItemIndex) = .empty;
            for (d.passed, 0..) |is_passed, item| if (is_passed) try list.append(arena, @intCast(item));
            passed = list.items;
        } else if (stored.passed.len > 0) {
            kept.passed = stored.passed;
            const mask = try arena.alloc(bool, n);
            @memset(mask, false);
            for (stored.passed) |item| mask[item] = true;
            with.passed = mask;
        }

        // Imports, all at once, as passes are.
        var imported: []const catalog.ItemIndex = stored.imported;
        if (parsed.imports.len > 0) {
            replaced.imported = stored.imported;
            var list: std.ArrayList(catalog.ItemIndex) = .empty;
            for (d.imported, 0..) |is_imported, item| if (is_imported) try list.append(arena, @intCast(item));
            imported = list.items;
        } else if (stored.imported.len > 0) {
            kept.imported = stored.imported;
            const mask = try arena.alloc(bool, n);
            @memset(mask, false);
            for (stored.imported) |item| mask[item] = true;
            with.imported = mask;
        }

        if (parsed.in == null) kept.in = stored.in;
        if (parsed.out == null) kept.out = stored.out;
        if (parsed.pack == null) {
            kept.pack = stored.pack;
        } else if (stored.pack) |logged| {
            if (logged != packingOf(parsed.sides.pack.placer)) replaced.pack = logged;
        }
        // The line: `--toward`'s, else the one logged with the factory.
        // `--toward best` picks its own later (`pickLine`).
        if (parsed.toward == null) {
            kept.toward = stored.toward;
        } else if (stored.toward) |logged| {
            if (!std.meta.eql(parsed.toward_point, @as(?MapPoint, logged))) replaced.toward = logged;
        }
        const choices: state.Choices = .{
            .picks = picks.items,
            .passed = passed,
            .imported = imported,
            .in = if (parsed.in != null) sideOf(parsed.sides.in) else stored.in,
            .out = if (parsed.out != null) sideOf(parsed.sides.out) else stored.out,
            .toward = if (parsed.toward != null) parsed.toward_point else stored.toward,
            .pack = if (parsed.pack != null) packingOf(parsed.sides.pack.placer) else stored.pack,
        };
        return .{ .defaults = with, .choices = choices, .from_log = !kept.isEmpty(), .kept = kept, .replaced = replaced };
    }

    /// The choices of the latest line of the factory of `goals` at the
    /// state's origin: a committed plan first, else a built line.
    fn latestChoices(now: state.State, goals: []const state.Goal) state.Choices {
        var k = now.committed.len;
        while (k > 0) {
            k -= 1;
            if (now.committed[k].line.isOf(now.origin, goals)) return now.committed[k].line.choices;
        }
        k = now.built.len;
        while (k > 0) {
            k -= 1;
            if (now.built[k].isOf(now.origin, goals)) return now.built[k].choices;
        }
        return .{};
    }

    /// `d` with `--byproduct` and `--export`'s picks; null after
    /// explaining.
    /// Defaults with the byproduct and pass flags' picks, and which items
    /// the byproduct flags name.
    const Flagged = struct { defaults: resolve.Defaults, named: []const bool = &.{} };

    fn picking(session: Session, d: resolve.Defaults, picks: []const ByproductPick, passes: []const []const u8, imports: []const []const u8) Error!?Flagged {
        if (picks.len == 0 and passes.len == 0 and imports.len == 0) return .{ .defaults = d };
        var with = d;
        if (imports.len > 0) {
            const imported = try session.ctx.arena.alloc(bool, session.data.items.len);
            @memset(imported, false);
            for (imports) |name| {
                const item = try session.lookup(catalog.Item, "item", "items", session.data.items, name) orelse return null;
                imported[item] = true;
            }
            with.imported = imported;
        }
        if (passes.len > 0) {
            const passed = try session.ctx.arena.alloc(bool, session.data.items.len);
            @memset(passed, false);
            for (passes) |name| {
                const item = try session.lookup(catalog.Item, "item", "items", session.data.items, name) orelse return null;
                const it = session.data.items[item];
                if (!it.raw) {
                    _ = try session.fail(.{ .@"error" = .not_raw, .exit_code = exit_failed, .query = name, .candidates = try session.ctx.arena.dupe(Ref, &.{.of(it)}), .message = try session.ctx.arena.print("{s} is not a raw resource: --pass runs extractors at full clock, so it takes only what they extract.", .{it.name}) });
                    return null;
                }
                passed[item] = true;
            }
            with.passed = passed;
        }
        if (picks.len == 0) return .{ .defaults = with };
        const handling = try session.ctx.arena.alloc(resolve.Handling, session.data.items.len);
        @memset(handling, .{});
        const named = try session.ctx.arena.alloc(bool, session.data.items.len);
        @memset(named, false);
        for (picks) |pick| {
            const item = try session.lookup(catalog.Item, "item", "items", session.data.items, pick.item) orelse return null;
            const it = session.data.items[item];
            if (named[item]) {
                _ = try session.fail(.{ .@"error" = .failed, .exit_code = exit_failed, .query = pick.item, .message = try session.ctx.arena.print("{s} is picked twice: give it once, with all its picks joined by +, such as '{s}=recycle+sink'.", .{ it.name, it.name }) });
                return null;
            }
            named[item] = true;
            if (pick.handling.sink and plan.sinkOf(session.data, d, item) == .cannot) {
                _ = try session.fail(.{ .@"error" = .failed, .exit_code = exit_failed, .query = pick.item, .message = try session.ctx.arena.print("{s} cannot go to the sink: the sink takes it neither as is nor after one recipe fac knows. Pick export or store.", .{it.name}) });
                return null;
            }
            handling[item] = pick.handling;
        }
        with.handling = handling;
        return .{ .defaults = with, .named = named };
    }

    const Planned = struct { plan: plan.Plan, defaults: resolve.Defaults, snapshot: *PlanSnapshot, none_fits: bool, choices: state.Choices = .{} };

    /// Fails as a plan whose numbers pass what fac computes exactly. When
    /// a rate in the game data passes it too, a simpler rate may not help,
    /// so the message names that rate instead of suggesting one.
    fn failTooBig(session: Session, parsed: Parsed) Error!u8 {
        const base = "the plan's numbers grow past what fac computes exactly";
        return session.fail(.{
            .@"error" = .failed,
            .message = if (try session.dataPastExact()) |whose|
                try session.ctx.arena.print(base ++ ", and so does {s} in the game data itself; a simpler rate may not help", .{whose})
            else
                base ++ "; try a simpler rate",
            .exit_code = exit_failed,
            .query = parsed.query,
        });
    }

    /// The first rate in the game data that passes what fac computes
    /// exactly: an extractor's rate per minute, else a recipe's, by name.
    /// Null when none does, as in the game's own data.
    fn dataPastExact(session: Session) Error!?[]const u8 {
        const arena = session.ctx.arena;
        for (try byName(catalog.Machine, arena, session.data.machines)) |index| {
            const m = session.data.machines[index];
            if (m.kind != .extractor) continue;
            _ = m.kind.extractor.perMinute() catch return try arena.print("{s}'s rate per minute", .{m.name});
        }
        for (try byName(catalog.Recipe, arena, session.data.recipes)) |index| {
            const r = session.data.recipes[index];
            for ([_][]const catalog.Amount{ r.inputs, r.outputs }) |amounts| {
                for (amounts) |amount| {
                    _ = r.perMinute(amount.amount) catch return try arena.print("the {s} recipe's rate per minute", .{r.name});
                }
            }
        }
        return null;
    }

    /// Fails as numbers from the game data that pass what fac computes
    /// exactly: `whose` names them, `what` is what fac cannot show.
    fn failDataTooBig(session: Session, query: ?[]const u8, whose: []const u8, what: []const u8) Error!u8 {
        return session.fail(.{
            .@"error" = .failed,
            .message = try session.ctx.arena.print("{s} passes what fac computes exactly, in the game data itself, so fac cannot show {s}", .{ whose, what }),
            .exit_code = exit_failed,
            .query = query,
        });
    }

    /// `fac plan <item> <rate> ...`: the plan of every goal at once under
    /// the state. A plan that does not fit is a failure (exit 1): text
    /// prints the plan and then the binding limits on stderr; `--json`
    /// prints one failure object that holds the limits and the whole plan.
    fn showPlan(session: Session, parsed: Parsed) Error!u8 {
        const arena = session.ctx.arena;
        const planned = switch (try session.planGoals(parsed)) {
            .planned => |planned| planned,
            .exit => |code| return code,
        };
        const p = planned.plan;
        const snapshot = planned.snapshot;
        if (snapshot.fits) return session.emit(snapshot.*);

        var binding: std.ArrayList(PlanSnapshot.LimitRow) = .empty;
        var messages: std.ArrayList([]const u8) = .empty;
        for (snapshot.limits) |limit| {
            if (!limit.binding) continue;
            try binding.append(arena, limit);
            try messages.append(arena, limit.message);
        }
        if (!session.json) _ = try session.emit(snapshot.*);
        const reasons = try std.mem.join(arena, "; ", messages.items);
        return session.fail(.{
            .@"error" = .infeasible,
            .message = if (planned.none_fits)
                try arena.print("no rate fits; at {f} per minute the plan does not fit: {s}", .{ p.goals[0].per_minute, reasons })
            else
                try arena.print("the plan does not fit: {s}", .{reasons}),
            .exit_code = exit_failed,
            .query = parsed.query,
            .limits = binding.items,
            .suggestions = &snapshot.suggestions,
            .plan = snapshot,
        });
    }

    fn showFloor(session: Session, parsed: Parsed) Error!u8 {
        return switch (try session.layFloor(parsed)) {
            .laid => |laid| session.emit(laid.floor),
            .exit => |code| code,
        };
    }

    /// The floor `layout floor` shows, and the plan it lays out; or the
    /// exit code of a failure already written.
    fn layFloor(session: Session, parsed: Parsed) Error!union(enum) { laid: struct { floor: FloorSnapshot, planned: Planned }, exit: u8 } {
        const arena = session.ctx.arena;
        const c = session.data;
        const planned = switch (try session.planGoals(parsed)) {
            .planned => |planned| planned,
            .exit => |code| return .{ .exit = code },
        };
        var machines: u64 = 0;
        for (planned.plan.steps) |step| machines +|= step.whole.count;
        if (machines > max_floor_machines) return .{ .exit = try session.fail(.{
            .@"error" = .failed,
            .message = try arena.print("the floor would hold {d} machines, past the {d} fac lays out; try a lower rate", .{ machines, max_floor_machines }),
            .exit_code = exit_failed,
            .query = parsed.query,
        }) };
        const sides: floor.Options = .{
            .in = if (planned.choices.in) |side| floorSide(side) else parsed.sides.in,
            .out = if (planned.choices.out) |side| floorSide(side) else parsed.sides.out,
            // The factory's own packing, else as asked: `--pack`, or
            // for `fac world` the packing of factories that keep none.
            .pack = .{ .placer = if (planned.choices.pack) |packing| placerOf(packing) else parsed.sides.pack.placer, .fill = parsed.sides.pack.fill },
        };
        if (parsed.split) return .{ .exit = try session.showSplit(parsed, planned, sides) };
        // With a transport line, everything comes in on it, to a station.
        const laid = floor_plan.layFolded(arena, c, planned.defaults, planned.plan, sides, planned.snapshot.transport != null, parsed.fold_read) catch |err| return .{ .exit = try session.layFailure(parsed, err) };
        return switch (try session.floorSnapshot(parsed, planned, planned.plan, laid, sides)) {
            .snapshot => |snap| .{ .laid = .{ .floor = snap, .planned = planned } },
            .exit => |code| .{ .exit = code },
        };
    }

    fn layFailure(session: Session, parsed: Parsed, err: floor_plan.Error) Error!u8 {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Overflow, error.DivisionByZero => session.failTooBig(parsed),
            error.NoSize => session.fail(.{
                .@"error" = .failed,
                .message = "a machine in the plan has no size in fac, so it cannot be laid out",
                .exit_code = exit_failed,
                .query = parsed.query,
            }),
        };
    }

    /// The snapshot of `laid`, a floor of `p`: the plan `planned` made, or
    /// one floor's share of it.
    fn floorSnapshot(session: Session, parsed: Parsed, planned: anytype, floor_p: plan.Plan, laid: floor_plan.Floor, sides: floor.Options) Error!union(enum) { snapshot: FloorSnapshot, exit: u8 } {
        const arena = session.ctx.arena;
        const c = session.data;
        const snapshot = planned.snapshot;
        var limits: std.ArrayList([]const u8) = .empty;
        for (snapshot.limits) |limit| {
            if (limit.binding) try limits.append(arena, limit.message);
        }
        const letters = try arena.alloc([]const u8, laid.blocks.len);
        // Past the map's letters, `#` on the map and its number here.
        for (letters, 0..) |*letter, index| letter.* = if (index < floor_plan.labels.len)
            try arena.dupe(u8, &.{floor_plan.label(index)})
        else
            try arena.print("#{d}", .{index + 1});
        const blocks = try arena.alloc(FloorSnapshot.BlockRow, laid.blocks.len);
        for (blocks, laid.blocks, letters) |*row, block, letter| {
            const recipe = c.recipes[floor_p.steps[block.step].recipe];
            const runs = floor_plan.portRuns(arena, c, floor_p, block) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .exit = try session.failTooBig(parsed) },
            };
            row.* = .{
                .label = letter,
                .column = block.column,
                .recipe = .of(recipe),
                .machine = .of(c.machines[block.machine]),
                .machines = block.machines,
                .rows = block.rows,
                .clock_percent = block.clock.mul(.int(100)) catch return .{ .exit = try session.failTooBig(parsed) },
                .at = block.at,
                .inputs = try floorPorts(arena, c, block.inputs, runs[0..block.inputs.len]),
                .outputs = try floorPorts(arena, c, block.outputs, runs[block.inputs.len..]),
                .placements = placements: {
                    const placed = try floor_plan.placements(arena, laid, block);
                    const rows = try arena.alloc(FloorSnapshot.PlacementRow, placed.len);
                    for (rows, placed) |*placement, p| placement.* = .{
                        .x_m = Rational.init(p.at.x, map_point.cm_per_meter) catch return .{ .exit = try session.failTooBig(parsed) },
                        .y_m = Rational.init(p.at.y, map_point.cm_per_meter) catch return .{ .exit = try session.failTooBig(parsed) },
                        .yaw_degrees = @as(u16, @backingInt(p.yaw)) * 90,
                    };
                    break :placements rows;
                },
            };
        }
        const belts = try arena.alloc(FloorSnapshot.BeltRow, laid.belts.len);
        for (belts, laid.belts) |*row, belt| {
            const item = c.items[belt.item];
            row.* = .{
                .item = .of(item),
                .unit = item.form.unit(),
                .per_minute = belt.per_minute,
                .line = belt.line,
                .from = floorEnd(belt.from, letters),
                .to = floorEnd(belt.to, letters),
                .loop = belt.loop,
                .byproduct = belt.byproduct,
                .overflow = belt.overflow,
                .path = belt.path,
            };
        }
        var routes: std.ArrayList(FloorSnapshot.RouteRow) = .empty;
        for (laid.belts, 0..) |belt, b| {
            if (belt.route.len > 0) try routes.append(arena, .{ .belt = @intCast(b), .points = belt.route });
        }
        const foundation_cells = 8 * map_point.cm_per_meter / floor_plan.cell_cm;
        return .{ .snapshot = FloorSnapshot{
            .goals = snapshot.goals,
            .fits = snapshot.fits,
            .no_rate_fits = planned.none_fits,
            .limits = limits.items,
            .in = laid.in,
            .out = laid.out,
            .width = laid.width,
            .height = laid.height,
            .foundations = @intCast(@divFloor(laid.width + foundation_cells - 1, foundation_cells) * @divFloor(laid.height + foundation_cells - 1, foundation_cells)),
            .blocks = blocks,
            .inputs = try floorTerminals(arena, c, planned.defaults, laid.inputs),
            .outputs = try floorTerminals(arena, c, planned.defaults, laid.outputs),
            .ingress = if (laid.ingress) |in| .{
                .at = in.at,
                .station = in.station,
                .column = in.column,
                .path = in.path,
                .items = items: {
                    const rows = try arena.alloc(FloorSnapshot.IngressRow.ItemRow, laid.inputs.len);
                    for (rows, laid.inputs) |*row, t| {
                        const item = c.items[t.item];
                        row.* = .{ .item = .of(item), .unit = item.form.unit(), .per_minute = t.per_minute };
                    }
                    break :items rows;
                },
            } else null,
            .belts = belts,
            .risks = risks: {
                const rows = try arena.alloc(FloorSnapshot.RiskRow, laid.risks.len);
                for (rows, laid.risks) |*row, risk| {
                    const item = c.items[risk.item];
                    row.* = .{ .block = floorEnd(.{ .block = risk.block }, letters), .item = .of(item), .unit = item.form.unit(), .recycled = risk.recycled, .fresh = risk.fresh, .loop = risk.loop, .overflow = if (risk.overflow) |o| destinationWord(o) else null };
                }
                break :risks rows;
            },
            .exported = snapshot.exported,
            .byproducts = snapshot.byproducts,
            .crossings = laid.crossings,
            .ramps = laid.ramps,
            .lifts = laid.lifts,
            .level_crossings = laid.level_crossings,
            .routes = routes.items,
            .loops = laid.loops,
            .fitness = laid.belt_cells + laid.empty_cells + laid.bends,
            .belt_cells = laid.belt_cells,
            .empty_cells = laid.empty_cells,
            .bends = laid.bends,
            .columns_by = laid.columns_by,
            .placed_by = laid.placed_by,
            .fill_target = laid.fill_target,
            .pack_asked = sides.pack.placer,
            .block_cells = laid.block_cells,
            .choices_from_log = snapshot.choices_from_log,
            .map = laid.map,
        } };
    }

    /// `layout floor --split`: the floors, and against them the same
    /// floors with each decompressing step on the main floor, and the plan
    /// as one floor.
    fn showSplit(session: Session, parsed: Parsed, planned: anytype, sides: floor.Options) Error!u8 {
        const arena = session.ctx.arena;
        const c = session.data;
        const d = planned.defaults;
        const p = planned.plan;
        const one = floor_plan.layFolded(arena, c, d, p, sides, false, parsed.fold_read) catch |err| return session.layFailure(parsed, err);
        const kept = floor_split.split(arena, c, d, p, sides, parsed.fold_read, false) catch |err| return session.layFailure(parsed, err);
        const done = floor_split.split(arena, c, d, p, sides, parsed.fold_read, true) catch |err| return session.layFailure(parsed, err);
        var one_machines: u64 = 0;
        for (p.steps) |step| one_machines += step.whole.count;
        const floors = try arena.alloc(SplitSnapshot.FloorRow, done.parts.len);
        for (floors, done.parts, 0..) |*row, part, f| {
            var snap = switch (try session.floorSnapshot(parsed, planned, part.plan, part.floor, sides)) {
                .snapshot => |snap| snap,
                .exit => |code| return code,
            };
            // What leaves for another floor is no surplus: it is sent on.
            const outputs = try arena.dupe(FloorSnapshot.TerminalRow, snap.outputs);
            for (outputs, part.floor.outputs) |*t, terminal| {
                const sent = for (done.links) |link| {
                    if (link.from == f and link.item == terminal.item) break true;
                } else false;
                if (!sent) continue;
                t.surplus = false;
                t.sink = null;
                t.to = null;
            }
            snap.outputs = outputs;
            row.* = .{
                .number = @intCast(f + 1),
                .kind = part.kind,
                .by = if (part.anchor) |step| .of(c.recipes[p.steps[step].recipe]) else null,
                .floor = snap,
            };
        }
        const decompressing = try arena.alloc(SplitSnapshot.StepRow, done.decompressing.len);
        for (decompressing, done.decompressing) |*row, step| {
            row.* = .{
                .recipe = .of(c.recipes[p.steps[step].recipe]),
                .ratio = (floor_split.ratio(arena, c, p.steps[step]) catch return session.failTooBig(parsed)).?,
            };
        }
        const links = try arena.alloc(SplitSnapshot.LinkRow, done.links.len);
        for (links, done.links) |*row, link| {
            const item = c.items[link.item];
            row.* = .{ .item = .of(item), .unit = item.form.unit(), .per_minute = link.per_minute, .from = link.from + 1, .to = link.to + 1 };
        }
        return session.emit(SplitSnapshot{
            .goals = planned.snapshot.goals,
            .decompressing = decompressing,
            .links = links,
            .items_per_minute = done.items,
            .fluid_per_minute = done.fluid,
            .score = done.score,
            .machines = done.machines,
            .kept = .{ .items_per_minute = kept.items, .fluid_per_minute = kept.fluid, .score = kept.score, .machines = kept.machines },
            .one_floor = .{ .score = one.belt_cells + one.empty_cells, .machines = one_machines },
            .floors = floors,
        });
    }

    /// A block's ports, each with its run inside the block in `runs_cm`.
    fn floorPorts(arena: Allocator, c: Catalog, ports: []const floor_plan.Port, runs_cm: []const i64) Allocator.Error![]const FloorSnapshot.PortRow {
        const rows = try arena.alloc(FloorSnapshot.PortRow, ports.len);
        for (rows, ports, runs_cm) |*row, port, cm| {
            const item = c.items[port.item];
            // Whole centimeters over 100: a run never overflows.
            const run_m = Rational.init(cm, map_point.cm_per_meter) catch unreachable;
            row.* = .{ .item = .of(item), .unit = item.form.unit(), .per_minute = port.per_minute, .line = port.line, .manifold_m = run_m };
        }
        return rows;
    }

    fn floorTerminals(arena: Allocator, c: Catalog, d: resolve.Defaults, terminals: []const floor_plan.Terminal) Allocator.Error![]const FloorSnapshot.TerminalRow {
        const rows = try arena.alloc(FloorSnapshot.TerminalRow, terminals.len);
        for (rows, terminals) |*row, t| {
            const item = c.items[t.item];
            const leftover = t.surplus and !t.passed.isPositive();
            const to = if (leftover) d.handlingOf(t.item).destination() else null;
            row.* = .{ .item = .of(item), .unit = item.form.unit(), .per_minute = t.per_minute, .at = t.at, .surplus = t.surplus, .sink = if (leftover) try .of(arena, c, d, t.item) else null, .to = if (to) |dest| destinationWord(dest) else null, .overflow = t.overflow, .passed_per_minute = t.passed };
        }
        return rows;
    }

    fn floorEnd(end: floor_plan.End, letters: []const []const u8) FloorSnapshot.EndRow {
        return switch (end) {
            .input => |i| .{ .kind = .input, .index = i, .label = null },
            .block => |b| .{ .kind = .block, .index = b, .label = letters[b] },
            .output => |o| .{ .kind = .output, .index = o, .label = null },
        };
    }

    /// `fac plan` and `fac state built`: the items of `parsed.goals`, with
    /// their rates, null for `max`. An item named twice is one goal, at
    /// the sum of its rates, which stays within what fac plans. Only one
    /// goal takes `max`. Null after explaining.
    fn lookupGoals(session: Session, parsed: Parsed) Error!union(enum) { goals: Goals, exit: u8 } {
        const arena = session.ctx.arena;
        var targets: std.ArrayList(catalog.ItemIndex) = .empty;
        var rates: std.ArrayList(?Rational) = .empty;
        for (parsed.goals) |goal| {
            const target = try session.lookup(catalog.Item, "item", "items", session.data.items, goal.query) orelse return .{ .exit = exit_failed };
            const earlier = std.mem.findScalar(catalog.ItemIndex, targets.items, target) orelse {
                try targets.append(arena, target);
                try rates.append(arena, goal.rate);
                continue;
            };
            const sum = try rates.items[earlier].?.add(goal.rate.?);
            const label = switch (parsed.command) {
                .state_built => "state built",
                .state_commit => "state commit",
                .state_free => "state free",
                .state_pack => "state pack",
                .layout_floor => "layout floor",
                .scout => "scout",
                else => "plan",
            };
            if (sum.order(.int(plan.max_rate)) == .gt) return .{ .exit = try session.fail(.{
                .@"error" = .usage,
                .message = try arena.print("{s} rates of {s}, named more than once, add up to {f}, past the most fac plans, {d}", .{ label, session.data.items[target].name, sum, plan.max_rate }),
                .exit_code = exit_usage,
                .query = goal.query,
            }) };
            // A sum is a rate too: its denominator stays as small as a
            // typed rate's, so a built line's log reads it back.
            if (sum.den > plan.max_rate_den) return .{ .exit = try session.fail(.{
                .@"error" = .usage,
                .message = try arena.print("{s} rates of {s}, named more than once, add up to {f}, finer than a rate fac takes, with a denominator of at most {d}", .{ label, session.data.items[target].name, sum.exact(), plan.max_rate_den }),
                .exit_code = exit_usage,
                .query = goal.query,
            }) };
            rates.items[earlier] = sum;
        }
        return .{ .goals = .{ .targets = targets.items, .rates = rates.items } };
    }

    /// Goals as `lookupGoals` reads them: items, each once, and their
    /// rates, null for `max`.
    const Goals = struct { targets: []const catalog.ItemIndex, rates: []const ?Rational };

    /// The plan of `targets`, each at its rate, and its suggestions.
    /// Without a rate (`fac plan <item> max`, one goal only), the plan at
    /// the most that fits, or at 1 a minute when no rate fits
    /// (`none_fits`), so the plan shows why.
    fn planAndSuggest(session: Session, d: resolve.Defaults, now: state.State, targets: []const catalog.ItemIndex, rates: []const ?Rational) (plan.Error || error{NotPositive})!struct { plan: plan.Plan, lift: plan.Suggestions, none_fits: bool } {
        const arena = session.ctx.arena;
        const c = session.data;
        var none_fits = false;
        const goals = try arena.alloc(resolve.ItemRate, targets.len);
        for (targets, rates, goals) |target, rate, *goal| goal.* = .{
            .item = target,
            .per_minute = rate orelse most: {
                const most = try plan.mostOf(arena, c, d, session.map, now, target);
                none_fits = most == null;
                break :most most orelse Rational.one;
            },
        };
        const p = try plan.planGoals(arena, c, d, session.map, now, goals);
        return .{ .plan = p, .lift = try plan.suggest(arena, c, d, session.map, now, p), .none_fits = none_fits };
    }

    /// `seen` is `now` as the plan sees it (`state.State.seenBy`).
    fn planSnapshot(session: Session, p: plan.Plan, lift: plan.Suggestions, d: resolve.Defaults, now: state.State, seen: state.State, path: []const u8, log: Log) Error!PlanSnapshot {
        const arena = session.ctx.arena;
        const c = session.data;
        const hundred = Rational.int(100);

        const goal_rates = try arena.alloc(state.Goal, p.goals.len);
        for (p.goals, goal_rates) |goal, *out| out.* = .{ .item = goal.item, .per_minute = goal.per_minute };
        const committed = for (now.committed) |commit| {
            if (commit.line.isOf(now.origin, goal_rates)) break true;
        } else false;
        const steps = try arena.alloc(PlanSnapshot.StepRow, p.steps.len);
        for (p.steps, steps) |step, *row| {
            const recipe = c.recipes[step.recipe];
            const makes = try arena.alloc(Ref, step.makes.len);
            for (step.makes, makes) |item, *ref| ref.* = .of(c.items[item]);
            const alternates = try arena.alloc(Ref, step.alternates.len);
            for (step.alternates, alternates) |index, *ref| ref.* = .of(c.recipes[index]);
            row.* = .{
                .recipe = .of(recipe),
                .machine = .of(c.machines[recipe.machine]),
                .makes = makes,
                .machines = step.whole.count,
                .clock_percent = try step.whole.clock.mul(hundred),
                .machines_exact = step.exact,
                .power_mw = step.power,
                .inputs = try session.itemFlows(try plan.flows(arena, c, step, .inputs)),
                .outputs = try session.itemFlows(try plan.flows(arena, c, step, .outputs)),
                .unlocked_alternates = alternates,
                .part = try plan.partId(arena, c, step.makes[0]),
                .state = if (committed) .committed else .planned,
            };
        }
        var parts: std.ArrayList(PlanSnapshot.PartRow) = .empty;
        for (steps) |row| try parts.append(arena, .{
            .id = row.part,
            .state = row.state,
            .item = row.makes[0],
            .recipe = row.recipe,
            .machine = row.machine,
            .machines = row.machines,
            .clock_percent = row.clock_percent,
            .machines_exact = row.machines_exact,
        });
        for (p.built) |index| for (now.built[index].steps.?) |step| {
            const recipe = c.recipes[step.recipe];
            const made = try d.defaultFor(arena, step.recipe);
            try parts.append(arena, .{
                .id = try plan.partIdOfRecipe(arena, c, d, step.recipe),
                .state = .built,
                .item = if (made.len > 0) .of(c.items[made[0]]) else .of(c.items[recipe.outputs[0].item]),
                .recipe = .of(recipe),
                .machine = .of(c.machines[recipe.machine]),
                .machines = step.machines,
                .clock_percent = try step.clock.mul(hundred),
                .machines_exact = try step.exact(),
            });
        };

        const origin: ?catalog.Position = if (now.origin) |o| .{ .x = o.x, .y = o.y, .z = 0 } else null;
        // A line runs from the origin: without one, `--toward` has none.
        const on_line = origin != null and now.toward != null;
        const extraction = try arena.alloc(PlanSnapshot.ExtractionRow, p.extraction.len);
        const raw = try arena.alloc(ItemFlow, p.extraction.len);
        var passed: std.ArrayList(ItemFlow) = .empty;
        var wells = false;
        var assumed = false;
        for (p.extraction, extraction, raw) |e, *row, *total| {
            const resource = c.items[e.resource];
            const nodes = try session.nodeRows(e.nodes, origin, on_line);
            row.* = .{
                .resource = .of(resource),
                .unit = resource.form.unit(),
                .per_minute = e.per_minute,
                .machine = .of(c.machines[e.machine]),
                .site = e.site,
                .machines = e.whole.count,
                .clock_percent = try e.whole.clock.mul(hundred),
                .machines_exact = e.exact,
                .power_mw = e.power,
                .scope = e.scope,
                .available_per_minute = e.available,
                .nodes = nodes,
                .assumed_nodes = e.assumed,
                .passed_per_minute = e.passed,
                .through_line = if (e.passed.isPositive()) try .of(resource.form, try e.per_minute.add(e.passed), if (resource.form.isFluid()) p.pipe else p.belt) else null,
            };
            total.* = .{ .item = .of(resource), .unit = resource.form.unit(), .per_minute = e.per_minute };
            if (e.passed.isPositive()) try passed.append(arena, .{ .item = .of(resource), .unit = resource.form.unit(), .per_minute = e.passed });
            if (e.site == .well) wells = true;
            if (e.assumed.total() > 0) assumed = true;
        }

        const holding = seen.built.len - now.built.len;
        const limits = try session.limitRows(p, seen, holding);

        const supply = try arena.alloc(PlanSnapshot.SupplyRow, lift.supply.len);
        for (lift.supply, supply) |lifted, *row| {
            const resource = c.items[lifted.resource];
            row.* = .{
                .resource = .of(resource),
                .unit = resource.form.unit(),
                .machine = .of(c.machines[lifted.machine]),
                .needed = lifted.needed,
                .available = lifted.available,
                .map_per_minute = lifted.map_per_minute,
                .radius_m = if (lifted.radius) |cm| try cmToMeters(cm) else null,
                .claim = try session.nodeRows(lifted.claim, origin, on_line),
            };
        }

        const rows = try plan.flow(arena, c, d, p);
        const flow = try arena.alloc(PlanSnapshot.FlowRow, rows.len);
        var belt_mk: ?u8 = null;
        var pipe_mk: ?u8 = null;
        var several_lines = false;
        for (rows, flow) |row, *out| {
            const it = c.items[row.item];
            out.* = .{
                .depth = row.depth,
                .item = .of(it),
                .unit = it.form.unit(),
                .per_minute = row.per_minute,
                .total_per_minute = row.total,
                .first = row.first,
                .source = row.source,
                .step = row.step,
                .shows_step = row.shows_step,
                .extraction = row.extraction,
                .byproduct_per_minute = row.byproduct,
                .fed_per_minute = row.fed,
                .line = row.line,
            };
            const fastest = if (row.line.carrier == .belt) &belt_mk else &pipe_mk;
            fastest.* = @max(fastest.* orelse 0, row.line.mk);
            if (row.line.count > 1) several_lines = true;
        }
        // A through line carries what passes too, so it may need more.
        for (extraction) |e| {
            const line = e.through_line orelse continue;
            const fastest = if (line.carrier == .belt) &belt_mk else &pipe_mk;
            fastest.* = @max(fastest.* orelse 0, line.mk);
            if (line.count > 1) several_lines = true;
        }

        const fed_rows = try arena.alloc(PlanSnapshot.FedRow, p.fed.len);
        for (p.fed, fed_rows) |feed, *row| {
            const it = c.items[feed.item];
            const from = try arena.alloc(ItemFlow, feed.from.len);
            for (feed.from, from) |goal, *out| out.* = .{ .item = .of(c.items[goal.item]), .unit = c.items[goal.item].form.unit(), .per_minute = goal.per_minute };
            // The built step of that factory that makes it, by its part id.
            const part: ?[]const u8 = part: for (now.built) |line| {
                if (!line.feeds(feed.at, feed.from)) continue;
                for (line.steps orelse &.{}) |step| for (c.recipes[step.recipe].outputs) |output| {
                    if (output.item == feed.item) break :part try plan.partIdOfRecipe(arena, c, d, step.recipe);
                };
            } else null;
            const distance_m: ?Rational = if (feed.at != null and now.origin != null) distance: {
                const here: catalog.Position = .{ .x = now.origin.?.x, .y = now.origin.?.y, .z = 0 };
                const there: catalog.Position = .{ .x = feed.at.?.x, .y = feed.at.?.y, .z = 0 };
                break :distance try cmToMeters(@intCast(std.math.sqrt(here.horizontalDistanceSquared(there))));
            } else null;
            row.* = .{ .item = .of(it), .unit = it.form.unit(), .per_minute = feed.per_minute, .from = from, .part = part, .origin = feed.at, .distance_m = distance_m, .mined = feed.mined };
        }

        const counts = try plan.machineCounts(arena, c, p);
        const machines = try arena.alloc(PlanSnapshot.MachineTotal, counts.len);
        std.mem.sort(plan.MachineCount, counts, c.machines, struct {
            fn less(list: []const catalog.Machine, a: plan.MachineCount, b: plan.MachineCount) bool {
                return lessByName(list[a.machine], list[b.machine]);
            }
        }.less);
        for (counts, machines) |m, *row| row.* = .{ .machine = .of(c.machines[m.machine]), .count = m.count };

        var notes: std.ArrayList([]const u8) = .empty;
        try notes.append(arena, "Power is an upper bound: each machine's draw at 100% clock, times the work it does. " ++
            "Underclocked machines draw less, by the game's power curve, which fac does not model yet (step 9).");
        try notes.append(arena, if (now.tier != null)
            "Machines are checked against your tier, as if you had every milestone in it; the milestone that unlocks each is from the Satisfactory wiki (1.0). " ++
                "Recipes are not checked yet (step 4): the plan may use recipes you have not unlocked, and extracts with the slowest extractor of each kind."
        else
            "Your state sets no tier ('fac state tier'), so machines are not checked against one. " ++
                "Recipes are not checked yet (step 4): the plan may use recipes you have not unlocked, and extracts with the slowest extractor of each kind.");
        if (now.origin != null and now.radius == null) {
            try notes.append(arena, "Your state sets an origin but no radius, so nodes are not limited to a reach.");
        } else if (now.origin == null and now.radius != null) {
            try notes.append(arena, "Your state sets a radius but no origin, so nodes are not limited to a reach.");
        }
        if (now.toward) |t| try notes.append(arena, if (now.origin) |o|
            try arena.print("The factory's line runs from {f} toward {f}: nodes within the radius of the line are in reach, and among nodes alike the nearest the line go first.", .{ o, t })
        else
            "--toward runs the factory's line from your origin, which your state does not set ('fac state origin' or --origin), so there is no line.");
        if (assumed) try notes.append(arena, "Without an origin and a radius, extractors are counted on the map's richest nodes, of your choice; " ++
            "'fac state origin' and 'fac state radius' plan on the real nodes near you.");
        if (wells) try notes.append(arena, "Resource Well Extractors draw 0 MW in the game data; " ++
            "the Resource Well Pressurizer each well needs is not counted in power yet.");
        var imported_in: usize = 0;
        for (p.taken_in) |t| {
            if (d.imports(t.item)) imported_in += 1;
        }
        if (imported_in > 0) try notes.append(arena, "What is imported (--import, or as kept in your log) is taken in, made elsewhere: 'fac world' shows it short until another factory makes it.");
        if (p.taken_in.len > imported_in) try notes.append(arena, "No recipe fac knows makes what is taken in: gather it, or bring it in.");
        for (d.passed, 0..) |is_passed, index| {
            if (!is_passed) continue;
            const extracted = for (p.extraction) |e| {
                if (e.resource == index) break e;
            } else null;
            if (extracted == null) {
                try notes.append(arena, try arena.print("{s} is passed, with --pass or as kept in your log, but the plan extracts none, so the pass changes nothing.", .{c.items[index].name}));
            } else if (!extracted.?.passed.isPositive()) {
                try notes.append(arena, try arena.print("{s}'s extractors already run at full clock, so nothing is left to pass through.", .{c.items[index].name}));
            }
        }
        const made_byproducts = try plan.byproducts(arena, c, d, p);
        for (d.handling, 0..) |h, index| {
            if (@as(u4, @bitCast(h)) == @as(u4, @bitCast(resolve.Handling{}))) continue;
            const made = for (made_byproducts) |one| {
                if (one.item == index) break true;
            } else false;
            if (!made) try notes.append(arena, try arena.print("{s} is picked, with --byproduct or --export or as kept in your log, but the plan makes none as a byproduct, so the pick changes nothing.", .{c.items[index].name}));
        }
        // What it takes of other factories: their freed output, and what
        // their extractors leave unmined (`plan.Feed.mined`).
        const takes_freed = for (p.fed) |feed| {
            if (!feed.mined) break true;
        } else false;
        const takes_mined = for (p.fed) |feed| {
            if (feed.mined) break true;
        } else false;
        if (now.built.len > 0 and p.built.len == 0 and !takes_freed) try notes.append(arena, try arena.print(
            "Your built lines ({d}) keep their power, up to {f} MW, and their {f}: this plan gets what is left. " ++
                "What they make is spoken for, so this plan makes everything it needs anew.",
            .{ now.built.len, try now.builtPower(), count(now.occupied.len, "node") },
        ));
        if (p.built.len == 0 and takes_freed) try notes.append(arena, try arena.print(
            "Your built lines ({d}) keep their power, up to {f} MW, and their {f}: this plan gets what is left. " ++
                "What you freed of their output for other factories ('fac state free') this plan takes first, never more than is freed " ++
                "or than their factory makes, and plans only the rest; the rest of what they make is spoken for.",
            .{ now.built.len, try now.builtPower(), count(now.occupied.len, "node") },
        ));
        if (p.built.len > 0) try notes.append(arena, try arena.print(
            "Your built lines ({d}) keep their power, up to {f} MW, and their {f}: this plan gets what is left. " ++
                "{s} of this factory, the same goals at the same rates from this origin: what {s} counts as made, so this plan makes only the rest{s}.",
            .{
                now.built.len,
                try now.builtPower(),
                count(now.occupied.len, "node"),
                if (p.built.len == 1) "One of them is part" else try arena.print("{d} of them are parts", .{p.built.len}),
                if (p.built.len == 1) "it makes" else "they make",
                if (now.built.len > p.built.len) "; what the others make is spoken for" else "",
            },
        ));
        const held_power = try (try seen.builtPower()).sub(try now.builtPower());
        const held_nodes = seen.occupied.len - now.occupied.len;
        if (holding > 0) try notes.append(arena, try arena.print(
            "Your committed plans ({d}) of other factories hold up to {f} MW and {f} for when you build them: this plan gets what is left.",
            .{ holding, held_power, count(held_nodes, "node") },
        ));
        if (committed) try notes.append(arena, "This plan is committed: build it, then log it with 'fac state built', or one part with 'fac state built --part <id>'.");
        if (p.built.len > 0) {
            // What was freed of this factory's own lines goes to other
            // factories.
            const freed_own = for (now.freed) |freed| {
                if (!state.samePlace(freed.at, now.origin) or freed.from.len != p.goals.len) continue;
                for (freed.from) |a| {
                    const same = for (p.goals) |b| {
                        if (a.item == b.item) break a.per_minute.eql(b.per_minute);
                    } else false;
                    if (!same) break;
                } else break true;
            } else false;
            if (freed_own) try notes.append(arena, "What you freed of this factory's output ('fac state free') goes to other factories, so this plan makes it again.");
            if (takes_freed) try notes.append(arena, "It also takes first what you freed of other factories' output " ++
                "('fac state free'), never more than is freed or than their built lines make.");
        }
        if (takes_mined) try notes.append(arena, "It takes first what other factories' extractors leave unmined on their nodes in reach: " ++
            "a node holds one extractor, so run theirs faster, up to 100%, and belt the rest over; this plan's power counts what they draw more.");
        if (several_lines) try notes.append(arena, "Some flows need more than one line of your fastest belt or pipe; the Line column says how many.");

        const goals = try arena.alloc(PlanSnapshot.GoalRow, p.goals.len);
        const most = try arena.alloc(PlanSnapshot.GoalMost, p.goals.len);
        for (p.goals, goals, most, 0..) |goal, *row, *best, index| {
            const item = c.items[goal.item];
            row.* = .{
                .item = .of(item),
                .query = switch (try c.findItem(arena, item.name)) {
                    .one => |found| if (found == goal.item) item.name else item.key,
                    .many, .none => item.key,
                },
                .unit = item.form.unit(),
                .per_minute = goal.per_minute,
            };
            const rate: ?Rational = if (lift.max_rates) |rates| rates[index] else null;
            const at_tier: ?Rational = if (lift.max_rates_at_tier) |rates| rates[index] else null;
            best.* = .{
                .item = .of(item),
                .unit = item.form.unit(),
                .max_per_minute = rate,
                .max_rate = if (rate) |r| try exactRate(arena, r) else null,
                .max_per_minute_at_tier = at_tier,
                .max_rate_at_tier = if (at_tier) |r| try exactRate(arena, r) else null,
            };
        }
        return .{
            .item = goals[0].item,
            .query = goals[0].query,
            .unit = goals[0].unit,
            .per_minute = goals[0].per_minute,
            .goals = goals,
            .state = .{
                .path = path,
                .exists = log.exists,
                .events = log.events.len,
                .tier = now.tier,
                .power_mw = now.power,
                .belt = now.belt,
                .pipe = now.pipe,
                .origin = now.origin,
                .toward = now.toward,
                .radius_m = if (now.radius) |cm| try cmToMeters(cm) else null,
                .claimed = now.claimed.len,
                .unlocked = now.unlocked.len,
                .built = now.built.len,
                .built_power_mw = try now.builtPower(),
                .built_nodes = now.occupied.len,
                .committed = now.committed.len,
                .held_power_mw = held_power,
                .held_nodes = held_nodes,
            },
            .fits = p.fits(),
            .limits = limits,
            .suggestions = .{
                .max_per_minute = most[0].max_per_minute,
                .max_rate = most[0].max_rate,
                .radius_m = if (lift.radius) |cm| try cmToMeters(cm) else null,
                .power_mw = lift.power,
                .supply = supply,
                .goals = most,
                .tier = lift.tier,
                .max_per_minute_at_tier = most[0].max_per_minute_at_tier,
                .max_rate_at_tier = most[0].max_rate_at_tier,
            },
            .flow = flow,
            .steps = steps,
            .extraction = extraction,
            .transport = if (try plan.transport.of(arena, session.map, seen, p)) |t| try session.transportRow(t, p) else null,
            .parts = parts.items,
            .taken_in = try session.itemFlows(p.taken_in),
            .surplus = try session.itemFlows(p.resolution.surplus),
            .sinks = sinks: {
                const sink_rows = try arena.alloc(SinkRow, p.resolution.surplus.len);
                for (sink_rows, p.resolution.surplus) |*row, sur| row.* = try .of(arena, c, d, sur.item);
                break :sinks sink_rows;
            },
            .exported = exported: {
                var names: std.ArrayList(Ref) = .empty;
                // Only what leaves: an item named but made as no byproduct
                // is not listed.
                for (try byName(catalog.Item, arena, c.items)) |index| {
                    const leaves = for (p.resolution.exported) |out| {
                        if (out.item == index) break true;
                    } else false;
                    if (leaves) try names.append(arena, .of(c.items[index]));
                }
                break :exported names.items;
            },
            .byproducts = byproducts: {
                const made = try plan.byproducts(arena, c, d, p);
                const byproduct_rows = try arena.alloc(ByproductRow, made.len);
                for (byproduct_rows, made) |*row, one| row.* = try .of(arena, c, d, one, p.resolution);
                break :byproducts byproduct_rows;
            },
            .fed = fed_rows,
            .totals = .{
                .power_mw = p.power,
                .raw = raw,
                .passed = passed.items,
                .machines = machines,
                .belt_mk = belt_mk,
                .pipe_mk = pipe_mk,
            },
            .notes = notes.items,
        };
    }

    /// Every limit of `p`, planned under `now`, as a plan shows it.
    /// `holding` of `now`'s built lines are committed plans that hold
    /// their power and nodes (`state.State.seenBy`).
    fn limitRows(session: Session, p: plan.Plan, now: state.State, holding: usize) Error![]const PlanSnapshot.LimitRow {
        const spent = if (holding == 0) "built" else if (holding == now.built.len) "committed" else "built and committed";
        const arena = session.ctx.arena;
        const c = session.data;
        const built_power = try now.builtPower();
        const limits = try arena.alloc(PlanSnapshot.LimitRow, p.limits.len);
        for (p.limits, limits) |limit, *row| {
            // A limit that binds never reads as needing what is available:
            // its need is rounded up and what is left down, not to the
            // nearest.
            const needed = if (limit.binding()) try plan.ceilScaled(limit.needed) else limit.needed;
            const available = if (limit.binding()) try plan.floorScaled(limit.available) else limit.available;
            row.* = .{
                .kind = limit.kind,
                .resource = if (limit.resource) |r| Ref.of(c.items[r]) else null,
                .unit = switch (limit.kind) {
                    .power => "MW",
                    .supply => c.items[limit.resource.?].form.unit(),
                    .tier => "tier",
                },
                .scope = limit.scope,
                .machine = if (limit.machine) |m| Ref.of(c.machines[m]) else null,
                .milestone = if (limit.machine) |m| c.unlocks[m].?.milestone else null, // a tier limit's machine has an unlock
                .needed = limit.needed,
                .available = limit.available,
                .binding = limit.binding(),
                .message = switch (limit.kind) {
                    .power => if (now.built.len == 0)
                        try arena.print("power: needs up to {f} MW, budget {f} MW", .{ needed, available })
                    else
                        try arena.print("power: needs up to {f} MW, {f} MW left of the {f} MW budget after {f} MW {s}", .{ needed, available, now.power.?, built_power, spent }),
                    .supply => blk: {
                        const resource = c.items[limit.resource.?];
                        const e = for (p.extraction) |e| {
                            if (e.resource == limit.resource.?) break e;
                        } else unreachable; // every supply limit is an extraction's
                        const where = if (limit.scope.? == .reach) "in reach" else "on the whole map";
                        // The built-on nodes the scope would hold: in reach,
                        // the claimed ones and those within the radius.
                        var built_on: usize = 0;
                        for (now.occupied) |index| {
                            const node = session.map.nodes[index];
                            if (node.resource != e.resource or node.site() != e.site) continue;
                            if (limit.scope.? == .reach and !plan.isClaimed(now, index) and
                                !node.position.within(.{ .x = now.origin.?.x, .y = now.origin.?.y, .z = 0 }, now.radius.?)) continue;
                            built_on += 1;
                        }
                        const besides = if (built_on == 0) "" else try arena.print(", not counting {f}", .{count(built_on, try arena.print("{s} node", .{if (holding == 0) "built-on" else "built-on or committed"}))});
                        break :blk try arena.print("{s}: needs {f} {s} per minute, {f} {s} with {s}{s}", .{
                            resource.name, needed, resource.form.unit(), limit.available, where, c.machines[e.machine].name, besides,
                        });
                    },
                    .tier => blk: {
                        const machine = limit.machine.?;
                        break :blk try arena.print("{s}: needs tier {f} ({s}), you have tier {f}", .{
                            c.machines[machine].name, limit.needed, c.unlocks[machine].?.milestone, limit.available,
                        });
                    },
                },
            };
        }
        return limits;
    }

    /// A transport line as the plan's snapshot shows it, its loads on
    /// belts and pipes no faster than the player's in `p`.
    fn transportRow(session: Session, t: plan.transport.Transport, p: plan.Plan) Error!PlanSnapshot.TransportRow {
        const arena = session.ctx.arena;
        const Row = PlanSnapshot.TransportRow;
        const stations = try arena.alloc(Row.StationRow, t.stations.len);
        for (t.stations, stations) |station, *row| {
            const joins = try arena.alloc(Row.JoinRow, station.joins.len);
            for (station.joins, joins) |join, *out| {
                const item = session.data.items[join.resource];
                out.* = .{ .id = session.map.nodes[join.node].id, .resource = .of(item), .unit = item.form.unit(), .per_minute = join.per_minute, .spur_m = try cmToMeters(@intCast(join.spur_cm)) };
            }
            row.* = .{ .along_m = try cmToMeters(@intCast(station.along_cm)), .at = .{ .x = station.at.x, .y = station.at.y }, .joins = joins };
        }
        const segments = try arena.alloc(Row.SegmentRow, t.segments.len);
        for (t.segments, segments) |segment, *row| {
            const load = try arena.alloc(Row.LoadRow, segment.load.len);
            for (segment.load, load) |rate, *out| {
                const item = session.data.items[rate.item];
                out.* = .{ .item = .of(item), .unit = item.form.unit(), .per_minute = rate.per_minute, .line = try plan.Line.of(item.form, rate.per_minute, if (item.form.isFluid()) p.pipe else p.belt) };
            }
            row.* = .{ .from_m = try cmToMeters(@intCast(segment.from_cm)), .to_m = try cmToMeters(@intCast(segment.to_cm)), .load = load };
        }
        return .{
            .from = .{ .x = t.from.x, .y = t.from.y },
            .toward = .{ .x = t.toward.x, .y = t.toward.y },
            .length_m = try cmToMeters(@intCast(t.length_cm)),
            .spur_m = try cmToMeters(@intCast(t.spur_cm)),
            .cost_m = try cmToMeters(@intCast(t.cost())),
            .stations = stations,
            .segments = segments,
        };
    }

    fn nodeRows(session: Session, used: []const plan.UsedNode, origin: ?catalog.Position, line: bool) Error![]const PlanSnapshot.NodeRow {
        const rows = try session.ctx.arena.alloc(PlanSnapshot.NodeRow, used.len);
        for (used, rows) |u, *row| {
            const node = session.map.nodes[u.node];
            row.* = .{
                .id = node.id,
                .purity = node.purity,
                .claimed = u.claimed,
                .position = Point.of(node.position),
                .distance_m = if (origin) |o| try cmToMeters(@intCast(std.math.sqrt(node.position.horizontalDistanceSquared(o)))) else null,
                .line_m = if (line) try cmToMeters(@intCast(u.reach_distance.?.floorCm())) else null,
                .per_minute = u.per_minute,
            };
        }
        return rows;
    }

    fn itemFlows(session: Session, rates: []const resolve.ItemRate) Allocator.Error![]const ItemFlow {
        const list = try session.ctx.arena.alloc(ItemFlow, rates.len);
        for (rates, list) |rate, *f| {
            const it = session.data.items[rate.item];
            f.* = .{ .item = .of(it), .unit = it.form.unit(), .per_minute = rate.per_minute };
        }
        return list;
    }

    /// Finds one entry or explains on stderr why not (exit 1).
    fn lookup(
        session: Session,
        comptime T: type,
        noun: []const u8,
        plural: []const u8,
        list: []const T,
        query: []const u8,
    ) Error!?u16 {
        const arena = session.ctx.arena;
        const failure: Failure = switch (try catalog.find(T, list, arena, query)) {
            .one => |index| return index,
            .many => |indexes| .{
                .@"error" = .ambiguous,
                .message = try arena.print("'{s}' matches {d} {s}", .{ query, indexes.len, plural }),
                .exit_code = exit_failed,
                .query = query,
                .candidates = try refs(T, arena, list, indexes),
            },
            .none => |suggestions| .{
                .@"error" = .not_found,
                .message = try arena.print("no {s} matches '{s}'", .{ noun, query }),
                .exit_code = exit_failed,
                .query = query,
                .candidates = try refs(T, arena, list, suggestions),
            },
        };
        _ = try session.fail(failure);
        return null;
    }
};

/// A rate as `fac plan` reads it, exactly: a decimal when it ends within 6
/// places, else a fraction such as `432000/497309`.
fn exactRate(arena: Allocator, rate: Rational) Error![]const u8 {
    if ((try rate.mul(.int(1_000_000))).den == 1) return arena.print("{f}", .{rate});
    return arena.print("{d}/{d}", .{ rate.num, rate.den });
}

const Rounding = enum { nearest, down };

/// A rate for a player to read: exact when it is a decimal of 6 places
/// or a fraction of twelfths or less (`10/3`), else a decimal to 6 places,
/// rounded as every number fac prints, or rounded down for a most that
/// fits, so that the rate shown fits too.
fn readableRate(arena: Allocator, rate: Rational, rounding: Rounding) Error![]const u8 {
    if (rate.den <= 12) return exactRate(arena, rate);
    if (rounding == .nearest) return arena.print("{f}", .{rate});
    const millionths = std.math.cast(i64, @divFloor(@as(i128, rate.num) * 1_000_000, rate.den)) orelse return error.Overflow;
    return arena.print("{f}", .{try Rational.init(millionths, 1_000_000)});
}

fn refs(comptime T: type, arena: Allocator, list: []const T, indexes: []const u16) Allocator.Error![]const Ref {
    const result = try arena.alloc(Ref, indexes.len);
    for (indexes, result) |index, *ref| ref.* = .of(list[index]);
    return result;
}

/// A state log, read and decoded.
const Log = struct {
    exists: bool,
    bytes: []const u8,
    events: []const state.Event,
};

/// Writes text from outside fac, such as a path, on one line: every control
/// character, newlines included, is dropped.
fn writeSafe(writer: *Writer, text: []const u8) Writer.Error!void {
    for (text) |char| {
        if (char >= 0x20 and char != 0x7F) try writer.writeByte(char);
    }
}

fn kindOf(machine: catalog.Machine) Kind {
    return switch (machine.kind) {
        .manufacturer => .manufacturer,
        .extractor => .extractor,
    };
}

fn variablePower(machine: catalog.Machine) bool {
    return switch (machine.kind) {
        .manufacturer => |m| m.variable_power,
        .extractor => false,
    };
}

/// The most a resource yields across the map at 100% clock: on each kind of
/// site, the fastest extractor on every node there, summed over sites. Null
/// when an extractor stands on water, which nothing limits.
/// An extractor's rates for `fac resource` from `base`, its rate on a
/// normal node: by purity, and on the whole map.
fn extractionRates(map: catalog.Map, extractor: catalog.Extractor, resource: catalog.ItemIndex, base: Rational) Rational.Error!struct { by_purity: ?PurityRates, map: ?Rational } {
    return .{
        .by_purity = if (extractor.site == .water) null else .{
            .impure = try base.mul(catalog.Purity.impure.multiplier()),
            .normal = try base.mul(catalog.Purity.normal.multiplier()),
            .pure = try base.mul(catalog.Purity.pure.multiplier()),
        },
        .map = try map.capacity(extractor, resource),
    };
}

fn mapMaximum(extraction: []const ResourceSnapshot.Extraction) Rational.Error!?Rational {
    var best: std.EnumArray(catalog.Site, Rational) = .initFill(.zero);
    for (extraction) |e| {
        const limit = e.map_per_minute orelse return null;
        if (limit.order(best.get(e.site)) == .gt) best.set(e.site, limit);
    }
    var total = Rational.zero;
    for (best.values) |site_best| total = try total.add(site_best);
    return total;
}

fn hasItem(amounts: []const catalog.Amount, item: catalog.ItemIndex) bool {
    for (amounts) |amount| if (amount.item == item) return true;
    return false;
}

/// Indexes of `list` sorted by name ignoring case, then by exact name, then
/// by key, so listings read alphabetically and never depend on input order
/// (Q1.4).
fn byName(comptime T: type, arena: Allocator, list: []const T) Allocator.Error![]const u16 {
    const order = try arena.alloc(u16, list.len);
    for (order, 0..) |*slot, index| slot.* = @intCast(index);
    std.mem.sort(u16, order, list, struct {
        fn less(context: []const T, a: u16, b: u16) bool {
            return lessByName(context[a], context[b]);
        }
    }.less);
    return order;
}

fn lessByName(a: anytype, b: @TypeOf(a)) bool {
    const order = switch (std.ascii.orderIgnoreCase(a.name, b.name)) {
        .eq => std.mem.order(u8, a.name, b.name),
        else => |o| o,
    };
    return switch (order) {
        .lt => true,
        .gt => false,
        .eq => std.mem.lessThan(u8, a.key, b.key),
    };
}

fn lessRecipeByName(recipes: []const catalog.Recipe, a: catalog.RecipeIndex, b: catalog.RecipeIndex) bool {
    return lessByName(recipes[a], recipes[b]);
}

// ----------------------------------------------------------------- output

/// Text rendering helpers. Text from docs.json goes through `safe`, so no
/// control character from the data reaches the terminal.
const Output = struct {
    arena: Allocator,
    w: *Writer,

    fn heading(out: *Output, name: []const u8, key: []const u8) Error!void {
        try out.safe(name);
        try out.w.print(" ({s})\n", .{key});
    }

    /// Writes `text` as a paragraph after a blank line, if it is not empty,
    /// with no line ending in spaces.
    fn paragraph(out: *Output, text: []const u8) Error!void {
        if (text.len == 0) return;
        try out.w.writeByte('\n');
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            try out.safe(std.mem.trimEnd(u8, line, " \t\r"));
            try out.w.writeByte('\n');
        }
    }

    fn safe(out: *Output, text: []const u8) Error!void {
        for (text) |char| {
            if (char == '\n' or char >= 0x20 and char != 0x7F) try out.w.writeByte(char);
        }
    }

    fn number(out: *Output, value: Rational) Error![]const u8 {
        return out.arena.print("{f}", .{value});
    }

    /// A count, or "-" when there is none.
    fn optionalInt(out: *Output, value: ?u32) Error![]const u8 {
        return if (value) |v| out.arena.print("{d}", .{v}) else "-";
    }

    fn int(out: *Output, value: usize) Error![]const u8 {
        return out.arena.print("{d}", .{value});
    }

    /// `39/42/46` (impure/normal/pure), or "-" when there are none.
    fn purityCounts(out: *Output, counts: catalog.PurityCounts) Error![]const u8 {
        if (counts.total() == 0) return "-";
        return out.arena.print("{d}/{d}/{d}", .{ counts.impure, counts.normal, counts.pure });
    }

    /// `(39 impure, 42 normal, 46 pure)`, or nothing when there are none.
    fn purityWords(out: *Output, counts: catalog.PurityCounts) Error![]const u8 {
        if (counts.total() == 0) return "";
        return out.arena.print("({d} impure, {d} normal, {d} pure)", .{ counts.impure, counts.normal, counts.pure });
    }

    /// A rate, or "unlimited" when nothing limits it.
    fn limit(out: *Output, value: ?Rational) Error![]const u8 {
        return if (value) |v| out.number(v) else "unlimited";
    }

    fn table(out: *Output, header: ?[]const []const u8) Error!Table {
        var t: Table = .{ .out = out };
        if (header) |cells| try t.row(cells);
        t.has_header = header != null;
        return t;
    }
};

/// Collects rows, then writes them with each column padded to its widest
/// cell. Headed tables indent nothing; unheaded ones indent by two spaces.
const Table = struct {
    out: *Output,
    rows: std.ArrayList([]const []const u8) = .empty,
    has_header: bool = false,

    fn row(t: *Table, cells: []const []const u8) Error!void {
        try t.rows.append(t.out.arena, try t.out.arena.dupe([]const u8, cells));
    }

    fn finish(t: *Table) Error!void {
        if (t.rows.items.len == 0) return;
        const columns = t.rows.items[0].len;
        const widths = try t.out.arena.alloc(usize, columns);
        @memset(widths, 0);
        for (t.rows.items) |cells| {
            for (cells, widths) |cell, *width| width.* = @max(width.*, displayWidth(cell));
        }
        for (t.rows.items) |cells| {
            if (!t.has_header) try t.out.w.writeAll("  ");
            // Trailing empty cells are not padded, so no line ends in spaces.
            var last = cells.len;
            while (last > 1 and cells[last - 1].len == 0) last -= 1;
            for (cells[0..last], widths[0..last], 0..) |cell, width, index| {
                try t.out.safe(cell);
                if (index + 1 < last) try t.out.w.splatByteAll(' ', width - displayWidth(cell) + 2);
            }
            try t.out.w.writeByte('\n');
        }
    }
};

/// "1 recipe", "2 recipes": a count with its noun in the right number.
fn count(n: usize, noun: []const u8) Count {
    return .{ .n = n, .noun = noun };
}

const Count = struct {
    n: usize,
    noun: []const u8,

    pub fn format(c: Count, writer: *Writer) Writer.Error!void {
        try writer.print("{d} {s}{s}", .{ c.n, c.noun, if (c.n == 1) "" else "s" });
    }
};

/// Columns a cell takes: one per UTF-8 code point.
fn displayWidth(text: []const u8) usize {
    var width: usize = 0;
    for (text) |byte| {
        if (byte & 0xC0 != 0x80 and (byte >= 0x20 and byte != 0x7F)) width += 1;
    }
    return width;
}

const testing = std.testing;

const RunResult = struct { code: u8, stdout: []const u8, stderr: []const u8 };

/// Runs the CLI on the small test fixtures of `docs` and `mapdata`, decoded
/// as `fac-ir` would.
fn runForTest(arena: Allocator, args: []const [:0]const u8) !RunResult {
    return runInDir(arena, std.Io.Dir.cwd(), args);
}

/// `runForTest`, with `dir` as the current directory, where state logs go.
fn runInDir(arena: Allocator, dir: std.Io.Dir, args: []const [:0]const u8) !RunResult {
    var docs_diagnostic: docs.Diagnostic = .{};
    const fixture = try docs.decode(arena, docs.minimal_docs, &docs_diagnostic);
    var map_diagnostic: mapdata.Diagnostic = .{};
    const data = try arena.create(catalog.Dataset);
    data.* = .{
        .items = fixture.items,
        .recipes = fixture.recipes,
        .machines = fixture.machines,
        .map = try mapdata.decode(arena, mapdata.minimal_mapdata, fixture.items, &map_diagnostic),
    };
    return runOn(arena, dir, data, args);
}

/// `runInDir` on `data`.
fn runOn(arena: Allocator, dir: std.Io.Dir, data: *const catalog.Dataset, args: []const [:0]const u8) !RunResult {
    var stdout: std.Io.Writer.Allocating = .init(arena);
    var stderr: std.Io.Writer.Allocating = .init(arena);
    const code = try run(.{ .arena = arena, .stdout = &stdout.writer, .stderr = &stderr.writer, .data = data, .io = testing.io, .dir = dir }, args);
    return .{ .code = code, .stdout = stdout.written(), .stderr = stderr.written() };
}

test "a resource counts its nodes by purity and its map limits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One impure and two pure iron nodes; a 60 per minute miner.
    const iron = try runForTest(a, &.{ "resource", "--json", "iron", "ore" });
    try testing.expectEqual(exit_ok, iron.code);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, iron.stdout, .{});
    const nodes = parsed.object.get("nodes").?.object;
    try testing.expectEqual(@as(i64, 1), nodes.get("impure").?.integer);
    try testing.expectEqual(@as(i64, 2), nodes.get("pure").?.integer);
    try testing.expectEqual(@as(i64, 30 + 2 * 120), parsed.object.get("map_max_per_minute").?.integer);

    // Water extractors make water unlimited, wells or not.
    const water = try runForTest(a, &.{ "resource", "water" });
    try testing.expectEqual(exit_ok, water.code);
    try testing.expect(std.mem.find(u8, water.stdout, "Map maximum: unlimited") != null);
    try testing.expect(std.mem.find(u8, water.stdout, "(0 impure, 1 normal, 1 pure)") != null);

    const ingot = try runForTest(a, &.{ "resource", "iron", "ingot" });
    try testing.expectEqual(exit_failed, ingot.code);
    try testing.expectEqualStrings("fac: Iron Ingot (Desc_IronIngot_C) is not a raw resource; see 'fac item Desc_IronIngot_C'\n", ingot.stderr);
}

test "nodes near a point are filtered by exact distance, nearest first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Fixture iron nodes sit at (10, 20) m and (510, 20) m: 22.36 m and
    // 510.39 m from the origin.
    const close = try runForTest(a, &.{ "nodes", "--near", "0 / 0", "--within", "500", "--json" });
    try testing.expectEqual(exit_ok, close.code);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, close.stdout, .{});
    const nodes = parsed.object.get("nodes").?.array.items;
    try testing.expectEqual(@as(usize, 1), nodes.len);
    try testing.expectEqualStrings("Level.BP_ResourceNode2", nodes[0].object.get("id").?.string);
    try testing.expect(std.mem.find(u8, close.stdout, "\"distance_m\": 22.36,") != null);
    // A pure node with a 60 per minute miner yields 120.
    try testing.expectEqual(@as(i64, 120), nodes[0].object.get("per_minute").?.integer);

    const wider = try runForTest(a, &.{ "nodes", "--near=0/0", "--within=510.4", "--resource", "iron ore" });
    try testing.expectEqual(exit_ok, wider.code);
    const second = std.mem.find(u8, wider.stdout, "Level.BP_ResourceNode3").?;
    try testing.expect(std.mem.find(u8, wider.stdout, "Level.BP_ResourceNode2").? < second);

    const empty = try runForTest(a, &.{ "nodes", "--near", "-300,000 / -300,000", "--within", "10" });
    try testing.expectEqual(exit_ok, empty.code);
    try testing.expect(std.mem.find(u8, empty.stdout, "No nodes match.") != null);

    const ingot = try runForTest(a, &.{ "nodes", "--resource", "iron ingot" });
    try testing.expectEqual(exit_failed, ingot.code);
    try testing.expectEqualStrings("fac: Iron Ingot (Desc_IronIngot_C) is not a raw resource, so it has no nodes\n", ingot.stderr);
}

test "nodes refuses a bad point or radius as a usage error" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { args: []const [:0]const u8, message: []const u8 }{
        .{ .args = &.{ "nodes", "--within", "10" }, .message = "--within needs --near" },
        .{ .args = &.{ "nodes", "--near", "12" }, .message = "--near '12' is not a map position as the map shows it" },
        .{ .args = &.{ "nodes", "--near", "a / b" }, .message = "--near 'a / b' is not a map position" },
        .{ .args = &.{ "nodes", "--near", "1,2 / 0" }, .message = "--near '1,2 / 0' is not a map position" },
        .{ .args = &.{ "nodes", "--near", "-249,89 / 0" }, .message = "--near '-249,89 / 0' is not a map position" },
        .{ .args = &.{ "nodes", "--near", "9,999,999,999 / 0" }, .message = "--near '9,999,999,999 / 0' is not a map position" },
        .{ .args = &.{ "nodes", "--near", "0 / 0", "--within", "-5" }, .message = "--within '-5' is not a distance" },
        .{ .args = &.{ "nodes", "--near", "0 / 0", "--within", "20001" }, .message = "--within '20001' is not a distance" },
        .{ .args = &.{ "recipes", "--near", "0 / 0" }, .message = "'recipes' does not take --near" },
    };
    for (cases) |case| {
        const result = try runForTest(a, case.args);
        try testing.expectEqual(exit_usage, result.code);
        try testing.expect(std.mem.find(u8, result.stderr, case.message) != null);
    }
}

test "state commands append events that show replays" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;

    // A missing log is an empty state.
    const empty = try runInDir(a, dir, &.{ "state", "show", "--json" });
    try testing.expectEqual(exit_ok, empty.code);
    try testing.expect(std.mem.find(u8, empty.stdout, "\"exists\": false") != null);

    for ([_][]const [:0]const u8{
        &.{ "state", "tier", "3" },
        &.{ "state", "tier", "4" },
        &.{ "state", "power", "300.5" },
        &.{ "state", "origin", "1,000", "/", "2,000" },
        &.{ "state", "claim", "Level.BP_ResourceNode2" },
        &.{ "state", "undo" },
        &.{ "state", "undo" },
    }) |args| {
        const result = try runInDir(a, dir, args);
        try testing.expectEqual(exit_ok, result.code);
        try testing.expectEqualStrings("", result.stderr);
    }
    const log = try dir.readFileAlloc(testing.io, default_state_path, a, .limited(4096));
    try testing.expectEqualStrings("tier 3\ntier 4\npower 300.5\norigin 1,000 / 2,000\nclaim Level.BP_ResourceNode2\nundo\nundo\n", log);

    const shown = try runInDir(a, dir, &.{ "state", "show", "--json" });
    try testing.expectEqual(exit_ok, shown.code);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, shown.stdout, .{});
    try testing.expectEqual(@as(i64, 4), parsed.object.get("tier").?.integer);
    try testing.expectEqual(std.json.Value.null, parsed.object.get("origin").?);
    try testing.expectEqual(@as(usize, 0), parsed.object.get("claimed").?.array.items.len);
    // What-if: replay only the first event.
    const early = try runInDir(a, dir, &.{ "state", "show", "--at", "1" });
    try testing.expect(std.mem.find(u8, early.stdout, "replayed 1 of 7 events") != null);

    // A value already in effect logs nothing.
    const same = try runInDir(a, dir, &.{ "state", "tier", "4" });
    try testing.expectEqual(exit_ok, same.code);
    try testing.expect(std.mem.startsWith(u8, same.stdout, "No change"));
    // Three more undos: power, tier 4, tier 3; then nothing is left.
    for (0..3) |_| try testing.expectEqual(exit_ok, (try runInDir(a, dir, &.{ "state", "undo" })).code);
    const nothing = try runInDir(a, dir, &.{ "state", "undo" });
    try testing.expectEqual(exit_failed, nothing.code);
    try testing.expectEqualStrings("fac: nothing to undo in fac.state\n", nothing.stderr);

    // A path with a newline in it stays on one line of text output. Windows
    // refuses such a name, so there the failure that says so is one line.
    for ([_][]const [:0]const u8{
        &.{ "state", "tier", "1", "--state", "two\nlines" },
        &.{ "state", "show", "--state", "two\nlines" },
        &.{ "state", "log", "--state", "two\nlines" },
    }) |args| {
        const result = try runInDir(a, dir, args);
        if (builtin.os.tag == .windows) {
            try testing.expectEqual(exit_failed, result.code);
            try testing.expect(std.mem.find(u8, result.stderr, "twolines") != null);
            try testing.expectEqual(result.stderr.len - 1, std.mem.findScalar(u8, result.stderr, '\n').?);
        } else {
            try testing.expectEqual(exit_ok, result.code);
            try testing.expect(std.mem.find(u8, result.stdout, "twolines") != null);
        }
    }

    // --json may come before or among the command's words.
    for ([_][]const [:0]const u8{
        &.{ "--json", "state", "show" },
        &.{ "state", "--json", "show" },
        &.{ "state", "show", "--json" },
    }) |args| {
        const result = try runInDir(a, dir, args);
        try testing.expectEqual(exit_ok, result.code);
        try testing.expect(std.mem.startsWith(u8, result.stdout, "{"));
    }
}

test "state commit holds a plan's power and nodes for it, and state built alone logs it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    for ([_][]const [:0]const u8{
        &.{ "state", "power", "10" },
        &.{ "state", "origin", "0 / 0" },
        &.{ "state", "radius", "1000" },
    }) |args| try testing.expectEqual(exit_ok, (try runInDir(a, dir, args)).code);

    // With nothing committed, built alone logs nothing.
    const nothing = try runInDir(a, dir, &.{ "state", "built", "--part", "iron-ingot" });
    try testing.expectEqual(exit_failed, nothing.code);
    try testing.expect(std.mem.startsWith(u8, nothing.stderr, "fac: nothing was logged: no committed plan is waiting to be built"));

    const committed = try runInDir(a, dir, &.{ "state", "commit", "iron ingot", "45", "--json" });
    try testing.expectEqual(exit_ok, committed.code);
    const commit = try std.json.parseFromSliceLeaky(std.json.Value, a, committed.stdout, .{});
    const event = commit.object.get("event").?.string;
    try testing.expect(std.mem.startsWith(u8, event, "commit Desc_IronIngot_C 45; steps Recipe_IngotIron_C "));
    try testing.expect(std.mem.startsWith(u8, commit.object.get("note").?.string, "Committed: until you log it built, it holds up to "));
    // Once is enough.
    try testing.expectEqual(exit_failed, (try runInDir(a, dir, &.{ "state", "commit", "iron ingot", "45" })).code);

    // Its own plan shows its parts committed; another plan takes the other
    // node, under what power the commit leaves.
    const own = try std.json.parseFromSliceLeaky(std.json.Value, a, (try runInDir(a, dir, &.{ "plan", "iron ingot", "45", "--json" })).stdout, .{});
    try testing.expectEqualStrings("committed", own.object.get("parts").?.array.items[0].object.get("state").?.string);
    try testing.expectEqual(@as(i64, 1), own.object.get("state").?.object.get("committed").?.integer);
    try testing.expectEqualStrings("0", own.object.get("state").?.object.get("held_power_mw_fraction").?.string);
    const other = try runInDir(a, dir, &.{ "plan", "iron ingot", "30", "--json" });
    const other_json = try std.json.parseFromSliceLeaky(std.json.Value, a, if (other.code == exit_ok) other.stdout else other.stderr, .{});
    const whole = if (other.code == exit_ok) other_json.object else other_json.object.get("plan").?.object;
    try testing.expectEqualStrings("Level.BP_ResourceNode3", whole.get("extraction").?.array.items[0].object.get("nodes").?.array.items[0].object.get("id").?.string);
    try testing.expectEqual(@as(i64, 1), whole.get("state").?.object.get("held_nodes").?.integer);

    // Built alone logs the committed plan, as committed, and it is done.
    const built = try runInDir(a, dir, &.{ "state", "built", "--json" });
    try testing.expectEqual(exit_ok, built.code);
    const line = (try std.json.parseFromSliceLeaky(std.json.Value, a, built.stdout, .{})).object;
    try testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "built", event["commit".len..] }), line.get("event").?.string);
    try testing.expectEqualStrings("Your committed plan is built in full: plan the next one on top of it.", line.get("note").?.string);
    const shown = try std.json.parseFromSliceLeaky(std.json.Value, a, (try runInDir(a, dir, &.{ "state", "show", "--json" })).stdout, .{});
    try testing.expectEqual(@as(usize, 0), shown.object.get("committed").?.array.items.len);
    try testing.expectEqual(@as(usize, 1), shown.object.get("built").?.array.items.len);
    try testing.expectEqual(exit_failed, (try runInDir(a, dir, &.{ "state", "built" })).code);
    // Undo, and the commit holds again.
    try testing.expectEqual(exit_ok, (try runInDir(a, dir, &.{ "state", "undo" })).code);
    const undone = try std.json.parseFromSliceLeaky(std.json.Value, a, (try runInDir(a, dir, &.{ "state", "show", "--json" })).stdout, .{});
    try testing.expectEqual(@as(usize, 1), undone.object.get("committed").?.array.items.len);
}

test "state built logs a line as planned, and later plans count its power and nodes as spent" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;

    // Without an origin and a radius the plan picks no nodes, so there is
    // nothing to record: nothing is logged.
    const unpicked = try runInDir(a, dir, &.{ "state", "built", "iron ingot", "45" });
    try testing.expectEqual(exit_failed, unpicked.code);
    try testing.expect(std.mem.startsWith(u8, unpicked.stderr, "fac: nothing was logged: the plan does not pick the Iron Ore nodes"));
    try testing.expectError(error.FileNotFound, dir.access(testing.io, default_state_path, .{}));

    for ([_][]const [:0]const u8{
        &.{ "state", "power", "10" },
        &.{ "state", "origin", "0 / 0" },
        &.{ "state", "radius", "1000" },
    }) |args| try testing.expectEqual(exit_ok, (try runInDir(a, dir, args)).code);
    // The near pure node first; the far one is left.
    const before = try runInDir(a, dir, &.{ "plan", "iron ingot", "45", "--json" });
    try testing.expectEqual(exit_ok, before.code);
    const logged = try runInDir(a, dir, &.{ "state", "built", "iron ingot", "45", "--json" });
    try testing.expectEqual(exit_ok, logged.code);
    const event = (try std.json.parseFromSliceLeaky(std.json.Value, a, logged.stdout, .{})).object.get("event").?.string;
    try testing.expect(std.mem.startsWith(u8, event, "built Desc_IronIngot_C 45; steps Recipe_IngotIron_C "));
    try testing.expect(std.mem.endsWith(u8, event, "; nodes Level.BP_ResourceNode2; origin 0 / 0"));

    // A plan of the same goals builds on the line: nothing is left to plan,
    // and every part shows built; logging it again logs nothing.
    const same = try std.json.parseFromSliceLeaky(std.json.Value, a, (try runInDir(a, dir, &.{ "plan", "iron ingot", "45", "--json" })).stdout, .{});
    try testing.expectEqual(@as(usize, 0), same.object.get("steps").?.array.items.len);
    try testing.expectEqualStrings("built", same.object.get("parts").?.array.items[0].object.get("state").?.string);
    const again = try runInDir(a, dir, &.{ "state", "built", "iron ingot", "45" });
    try testing.expectEqual(exit_failed, again.code);
    try testing.expect(std.mem.find(u8, again.stderr, "every part of this plan is already built") != null);

    // A plan of other goals takes first what the line's miner leaves of
    // its node (45 of the pure node's 120 mined, 75 left), then the
    // other node, under what power is left.
    const after = try runInDir(a, dir, &.{ "plan", "iron ingot", "100", "--json" });
    const plan_before = try std.json.parseFromSliceLeaky(std.json.Value, a, before.stdout, .{});
    const plan_after = try std.json.parseFromSliceLeaky(std.json.Value, a, if (after.code == exit_ok) after.stdout else after.stderr, .{});
    const whole = if (after.code == exit_ok) plan_after.object else plan_after.object.get("plan").?.object;
    const node_id = whole.get("extraction").?.array.items[0].object.get("nodes").?.array.items[0].object.get("id").?.string;
    try testing.expectEqualStrings("Level.BP_ResourceNode3", node_id);
    const fed = whole.get("fed").?.array.items;
    try testing.expectEqual(@as(usize, 1), fed.len);
    try testing.expect(fed[0].object.get("mined").?.bool);
    try testing.expectEqual(@as(i64, 75), fed[0].object.get("per_minute").?.integer);
    const power_before = plan_before.object.get("limits").?.array.items[0].object.get("available_fraction").?.string;
    const power_after = whole.get("limits").?.array.items[0].object.get("available_fraction").?.string;
    try testing.expectEqualStrings("10", power_before);
    try testing.expect(!std.mem.eql(u8, power_before, power_after));
    try testing.expectEqual(@as(i64, 1), whole.get("state").?.object.get("built").?.integer);

    // Show lists the line, its power, and its node; the budget less it is left.
    const shown = try std.json.parseFromSliceLeaky(std.json.Value, a, (try runInDir(a, dir, &.{ "state", "show", "--json" })).stdout, .{});
    try testing.expectEqual(@as(usize, 1), shown.object.get("built").?.array.items.len);
    try testing.expectEqualStrings("Level.BP_ResourceNode2", shown.object.get("built_nodes").?.array.items[0].object.get("id").?.string);
    try testing.expectEqualStrings(power_after, shown.object.get("power_left_mw_fraction").?.string);

    // A line past what is left is not logged, and the log is unchanged.
    const log_before = try dir.readFileAlloc(testing.io, default_state_path, a, .limited(4096));
    const over = try runInDir(a, dir, &.{ "state", "built", "iron ingot", "200", "--json" });
    try testing.expectEqual(exit_failed, over.code);
    const refusal = try std.json.parseFromSliceLeaky(std.json.Value, a, over.stderr, .{});
    try testing.expectEqualStrings("infeasible", refusal.object.get("error").?.string);
    try testing.expect(refusal.object.get("limits").?.array.items.len > 0);
    try testing.expectEqualStrings(log_before, try dir.readFileAlloc(testing.io, default_state_path, a, .limited(4096)));
    // A built line takes a rate, not max.
    try testing.expectEqual(exit_usage, (try runInDir(a, dir, &.{ "state", "built", "iron ingot", "max" })).code);

    // Undo releases the node and the power: the plan is the first again.
    try testing.expectEqual(exit_ok, (try runInDir(a, dir, &.{ "state", "undo" })).code);
    const undone = try std.json.parseFromSliceLeaky(std.json.Value, a, (try runInDir(a, dir, &.{ "plan", "iron ingot", "45", "--json" })).stdout, .{});
    try testing.expectEqualStrings("Level.BP_ResourceNode2", undone.object.get("extraction").?.array.items[0].object.get("nodes").?.array.items[0].object.get("id").?.string);
    try testing.expectEqualStrings("10", undone.object.get("limits").?.array.items[0].object.get("available_fraction").?.string);

    // A supply limit names built-on nodes only where its scope would hold
    // them: with the reach moved away from the line's node, it does not.
    try testing.expectEqual(exit_ok, (try runInDir(a, dir, &.{ "state", "built", "iron ingot", "45" })).code);
    // (Past what the line's miner leaves of its node: 75 of 120.)
    const near = try runInDir(a, dir, &.{ "plan", "iron ingot", "100" });
    try testing.expect(std.mem.find(u8, near.stdout, "not counting 1 built-on node") != null);
    try testing.expectEqual(exit_ok, (try runInDir(a, dir, &.{ "state", "origin", "51,000 / 2,000" })).code);
    try testing.expectEqual(exit_ok, (try runInDir(a, dir, &.{ "state", "radius", "100" })).code);
    const moved = try runInDir(a, dir, &.{ "plan", "iron ingot", "1" });
    try testing.expect(std.mem.find(u8, moved.stdout, "in reach with") != null);
    try testing.expect(std.mem.find(u8, moved.stdout, "built-on") == null);

    // The same goals at another place are another factory: the plan there
    // builds on nothing of the line at 0 / 0, and makes it all anew.
    try testing.expectEqual(exit_ok, (try runInDir(a, dir, &.{ "state", "radius", "1000" })).code);
    // It may not fit what power is left; the plan is the same either way.
    const there = try runInDir(a, dir, &.{ "plan", "iron ingot", "45", "--json" });
    const parsed_there = try std.json.parseFromSliceLeaky(std.json.Value, a, if (there.code == exit_ok) there.stdout else there.stderr, .{});
    const elsewhere = if (there.code == exit_ok) parsed_there.object else parsed_there.object.get("plan").?.object;
    try testing.expect(elsewhere.get("steps").?.array.items.len > 0);
    for (elsewhere.get("parts").?.array.items) |part| try testing.expectEqualStrings("planned", part.object.get("state").?.string);
    // Back at 0 / 0, the plan of those goals is the line's factory again.
    try testing.expectEqual(exit_ok, (try runInDir(a, dir, &.{ "state", "origin", "0 / 0" })).code);
    const home = try std.json.parseFromSliceLeaky(std.json.Value, a, (try runInDir(a, dir, &.{ "plan", "iron ingot", "45", "--json" })).stdout, .{});
    try testing.expectEqual(@as(usize, 0), home.object.get("steps").?.array.items.len);
}

test "state commands that race to create a log keep every event" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const Logger = struct {
        fn run(dir: std.Io.Dir, args: []const [:0]const u8, code: *u8) void {
            var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer arena.deinit();
            const result = runInDir(arena.allocator(), dir, args) catch {
                code.* = 255;
                return;
            };
            code.* = result.code;
        }
    };
    // Four runs, each logging an event of another kind, start together on
    // a log that does not exist yet. Whichever creates it, none may write
    // over another: the log ends with all four, in some order.
    var scratch: [64]u8 = undefined;
    for (0..200) |round| {
        const path = try std.fmt.bufPrintSentinel(&scratch, "race{d}.state", .{round}, 0);
        const commands = [_][3][:0]const u8{ .{ "state", "tier", "1" }, .{ "state", "power", "10" }, .{ "state", "belt", "2" }, .{ "state", "pipe", "1" } };
        var args: [commands.len][5][:0]const u8 = undefined;
        var codes: [commands.len]u8 = undefined;
        var threads: [commands.len]std.Thread = undefined;
        for (&args, commands, &codes, &threads) |*a, command, *code, *thread| {
            a.* = .{ command[0], command[1], command[2], "--state", path };
            thread.* = try std.Thread.spawn(.{}, Logger.run, .{ tmp.dir, a, code });
        }
        for (threads) |thread| thread.join();
        for (codes) |code| try testing.expectEqual(exit_ok, code);
        var buffer: [256]u8 = undefined;
        const log = try tmp.dir.readFile(testing.io, path, &buffer);
        var lines: usize = 0;
        for (log) |char| lines += @intFromBool(char == '\n');
        try testing.expectEqual(@as(usize, 4), lines);
        for ([_][]const u8{ "tier 1\n", "power 10\n", "belt 2\n", "pipe 1\n" }) |line| {
            try testing.expect(std.mem.find(u8, log, line) != null);
        }
    }
}

test "state unlock: alternates by name, then by a key's words, and every match" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var docs_diagnostic: docs.Diagnostic = .{};
    const fixture = try docs.decode(a, docs.minimal_docs, &docs_diagnostic);
    var map_diagnostic: mapdata.Diagnostic = .{};
    // Two alternates of one name beside the standard Iron Ingot, as a game
    // update could make.
    const standard = for (fixture.recipes) |recipe| {
        if (std.mem.eql(u8, recipe.key, "Recipe_IngotIron_C")) break recipe;
    } else unreachable;
    var first = standard;
    first.key = "Recipe_Alternate_First_C";
    first.name = "Alternate: Iron Ingot";
    first.alternate = true;
    var second = first;
    second.key = "Recipe_Alternate_Second_C";
    const recipes = try std.mem.concat(a, catalog.Recipe, &.{ fixture.recipes, &.{ first, second } });
    const data: catalog.Dataset = .{
        .items = fixture.items,
        .recipes = recipes,
        .machines = fixture.machines,
        .map = try mapdata.decode(a, mapdata.minimal_mapdata, fixture.items, &map_diagnostic),
    };
    const Case = struct { args: []const [:0]const u8, code: u8, out: []const u8 };
    for ([_]Case{
        // The name finds both alternates: every match, not the standard one.
        .{ .args = &.{ "state", "unlock", "iron", "ingot", "--json" }, .code = exit_failed, .out = "\"error\": \"ambiguous\"" },
        // No recipe answers to "first", so the words of a key do.
        .{ .args = &.{ "state", "unlock", "first", "--json" }, .code = exit_ok, .out = "unlock Recipe_Alternate_First_C" },
    }) |case| {
        var stdout: std.Io.Writer.Allocating = .init(a);
        var stderr: std.Io.Writer.Allocating = .init(a);
        const code = try run(.{ .arena = a, .stdout = &stdout.writer, .stderr = &stderr.writer, .data = &data, .io = testing.io, .dir = tmp.dir }, case.args);
        try testing.expectEqual(case.code, code);
        const out = if (code == exit_ok) stdout.written() else stderr.written();
        try testing.expect(std.mem.find(u8, out, case.out) != null);
        if (code != exit_ok) {
            const parsed = try std.json.parseFromSliceLeaky(Failure, a, out, .{});
            try testing.expectEqual(@as(usize, 2), parsed.candidates.len);
            try testing.expectEqualStrings("Recipe_Alternate_First_C", parsed.candidates[0].key);
            try testing.expectEqualStrings("Recipe_Alternate_Second_C", parsed.candidates[1].key);
        }
    }
}

test "state commands refuse bad values, lookups, and logs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const usage = [_]struct { args: []const [:0]const u8, message: []const u8 }{
        .{ .args = &.{"state"}, .message = "'state' needs a subcommand right after it: tier, power, belt, pipe, origin, radius, claim, unlock, commit, built, free, pack, rail, undo, show, log" },
        .{ .args = &.{ "state", "teir", "3" }, .message = "unknown command 'state teir'" },
        .{ .args = &.{ "state", "tier" }, .message = "'state tier' needs a tier from 0 to 9" },
        .{ .args = &.{ "state", "tier", "10" }, .message = "state tier '10' is not a tier from 0 to 9" },
        .{ .args = &.{ "state", "belt", "mk", "3" }, .message = "state belt 'mk 3' is not a belt Mk" },
        .{ .args = &.{ "state", "undo", "2" }, .message = "'state undo' takes no arguments, but got '2'" },
        .{ .args = &.{ "state", "undo", "--at", "1" }, .message = "'state undo' does not take --at" },
        .{ .args = &.{ "state", "show", "--at", "-1" }, .message = "--at '-1' is not a number of events" },
        .{ .args = &.{ "state", "commit" }, .message = "'state commit' needs the plan you will build next: an item and its rate per minute" },
        .{ .args = &.{ "state", "commit", "iron ingot", "max" }, .message = "state commit rate 'max' is not the rate you will build per minute" },
        .{ .args = &.{ "state", "built", "iron ingot" }, .message = "'state built' needs what you built" },
        .{ .args = &.{ "state", "built", "iron ingot", "max" }, .message = "state built rate 'max' is not the rate you built per minute" },
        .{ .args = &.{ "state", "built", "iron ingot", "x5" }, .message = "state built rate 'x5' is not the rate you built per minute" },
        .{ .args = &.{ "state", "built", "iron ingot", "5", "iron ore", "max" }, .message = "state built rate 'max' is not the rate you built" },
        // A sum of rates is held to a rate's bounds, so the log reads it back.
        .{ .args = &.{ "state", "built", "iron ingot", "1/999983", "iron ingot", "1/999979" }, .message = "state built rates of Iron Ingot, named more than once, add up to 1999962/999962000357, finer than a rate fac takes" },
        .{ .args = &.{ "state", "built", "iron ingot", "600000", "iron ingot", "600000" }, .message = "state built rates of Iron Ingot, named more than once, add up to 1200000, past the most fac plans" },
        .{ .args = &.{ "state", "free" }, .message = "'state free' needs what a factory you built makes that now feeds other factories" },
        .{ .args = &.{ "state", "free", "iron ingot", "max" }, .message = "state free rate 'max' is not the rate to free per minute" },
        .{ .args = &.{ "state", "free", "iron ingot", "600000", "iron ingot", "600000" }, .message = "state free rates of Iron Ingot, named more than once, add up to 1200000, past the most fac plans" },
        .{ .args = &.{ "state", "pack" }, .message = "'state pack' needs a packing, columns, spine, anneal, or spring, then the goals of a factory" },
        .{ .args = &.{ "state", "pack", "rows" }, .message = "state pack 'rows' is not a packing: columns, spine, anneal, or spring" },
        .{ .args = &.{ "state", "pack", "anneal", "iron ingot" }, .message = "'state pack' needs a packing" },
        .{ .args = &.{ "state", "pack", "anneal", "iron ingot", "max" }, .message = "state pack rate 'max' is not the rate of the factory's goal per minute" },
        .{ .args = &.{ "state", "commit", "iron ingot", "5", "--pack", "rows" }, .message = "--pack 'rows' is not a placer" },
    };
    for (usage) |case| {
        const result = try runInDir(a, dir, case.args);
        try testing.expectEqual(exit_usage, result.code);
        try testing.expect(std.mem.find(u8, result.stderr, case.message) != null);
    }
    // No usage error created a log.
    try testing.expectError(error.FileNotFound, dir.access(testing.io, default_state_path, .{}));

    const failures = [_]struct { args: []const [:0]const u8, message: []const u8 }{
        .{ .args = &.{ "state", "claim", "BP_ResourceNode9" }, .message = "fac: no map node has the id 'BP_ResourceNode9'; 'fac nodes' lists them\n" },
        .{ .args = &.{ "state", "unlock", "iron", "ingot" }, .message = "fac: Iron Ingot (Recipe_IngotIron_C) is a standard recipe; only alternate recipes are unlocked one by one\n" },
        .{ .args = &.{ "state", "show", "--at", "1" }, .message = "fac: --at 1 is past the end: fac.state has 0 events\n" },
    };
    for (failures) |case| {
        const result = try runInDir(a, dir, case.args);
        try testing.expectEqual(exit_failed, result.code);
        try testing.expectEqualStrings(case.message, result.stderr);
    }

    try dir.writeFile(testing.io, .{ .sub_path = "broken.state", .data = "tier 3\n\nwarp 9" });
    for ([_][]const [:0]const u8{
        &.{ "state", "show", "--state", "broken.state" },
        &.{ "state", "tier", "4", "--state=broken.state" },
    }) |args| {
        const result = try runInDir(a, dir, args);
        try testing.expectEqual(exit_failed, result.code);
        try testing.expectEqualStrings("", result.stdout);
        try testing.expect(std.mem.startsWith(u8, result.stderr, "fac: broken.state:3: unknown event 'warp'"));
    }
    // A log near the limit refuses an event that would carry it past, so it
    // stays readable; one past the limit says so.
    const full = try a.alloc(u8, state.log.max_bytes - 3);
    @memset(full, '\n');
    try dir.writeFile(testing.io, .{ .sub_path = "full.state", .data = full });
    const past = try runInDir(a, dir, &.{ "state", "tier", "4", "--state", "full.state" });
    try testing.expectEqual(exit_failed, past.code);
    try testing.expectEqualStrings("fac: full.state: the event would make the log larger than 1048576 bytes; start another with --state\n", past.stderr);
    try testing.expectEqual(exit_ok, (try runInDir(a, dir, &.{ "state", "show", "--state", "full.state" })).code);
    const over = try a.alloc(u8, state.log.max_bytes + 1);
    @memset(over, '\n');
    try dir.writeFile(testing.io, .{ .sub_path = "over.state", .data = over });
    for ([_][]const [:0]const u8{ &.{ "state", "log", "--state", "over.state" }, &.{ "state", "undo", "--state", "over.state" } }) |args| {
        const result = try runInDir(a, dir, args);
        try testing.expectEqual(exit_failed, result.code);
        try testing.expectEqualStrings("fac: over.state: the log is larger than 1048576 bytes\n", result.stderr);
    }

    // A log without a final newline gets one before the next event.
    try dir.writeFile(testing.io, .{ .sub_path = "short.state", .data = "tier 3" });
    try testing.expectEqual(exit_ok, (try runInDir(a, dir, &.{ "state", "belt", "2", "--state", "short.state" })).code);
    try testing.expectEqualStrings("tier 3\nbelt 2\n", try dir.readFileAlloc(testing.io, "short.state", a, .limited(64)));

    // A log PowerShell 5 saved with `>` is UTF-16 LE with a mark and CRLF.
    // fac reads it and appends in UTF-16 LE, so the file stays one encoding.
    try dir.writeFile(testing.io, .{ .sub_path = "windows.state", .data = "\xFF\xFEt\x00i\x00e\x00r\x00 \x003\x00\r\x00\n\x00" });
    try testing.expectEqual(exit_ok, (try runInDir(a, dir, &.{ "state", "belt", "2", "--state", "windows.state" })).code);
    try testing.expectEqualStrings(
        "\xFF\xFEt\x00i\x00e\x00r\x00 \x003\x00\r\x00\n\x00b\x00e\x00l\x00t\x00 \x002\x00\n\x00",
        try dir.readFileAlloc(testing.io, "windows.state", a, .limited(64)),
    );
    const shown_log = try runInDir(a, dir, &.{ "state", "log", "--state", "windows.state" });
    try testing.expectEqual(exit_ok, shown_log.code);
    try testing.expect(std.mem.find(u8, shown_log.stdout, "tier 3") != null);
    try testing.expect(std.mem.find(u8, shown_log.stdout, "belt 2") != null);
    // One with no final newline gets one, in UTF-16 too.
    try dir.writeFile(testing.io, .{ .sub_path = "short16.state", .data = "\xFE\xFF\x00t\x00i\x00e\x00r\x00 \x003" });
    try testing.expectEqual(exit_ok, (try runInDir(a, dir, &.{ "state", "pipe", "1", "--state", "short16.state" })).code);
    try testing.expectEqualStrings(
        "\xFE\xFF\x00t\x00i\x00e\x00r\x00 \x003\x00\n\x00p\x00i\x00p\x00e\x00 \x001\x00\n",
        try dir.readFileAlloc(testing.io, "short16.state", a, .limited(64)),
    );
}

test "help lists every command and flag in the spec table" {
    for (specs) |spec| try testing.expect(std.mem.find(u8, help_text, spec.usage) != null);
    for (std.enums.values(Flag)) |flag| try testing.expect(std.mem.find(u8, help_text, flag.name()) != null);
    // A group that takes a flag in every command is named once.
    try testing.expectEqualStrings("plan, scout, layout floor, state, world, sheet, map, design: the log to use (default fac.state)", comptime flagLine(.state));
    try testing.expectEqualStrings("state show: replay only the first n events", comptime flagLine(.at));
    try testing.expectEqualStrings("recipes: only alternate recipes", comptime flagLine(.alternate));
}

test "help as JSON lists every command and flag" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const [:0]const u8{ &.{ "help", "--json" }, &.{ "--json", "--help" }, &.{ "items", "-h", "--json" }, &.{"--json"}, &.{ "--json", "help" } }) |args| {
        const result = try runForTest(a, args);
        try testing.expectEqual(exit_ok, result.code);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{});
        const commands = parsed.object.get("commands").?.array.items;
        try testing.expectEqual(specs.len, commands.len);
        inline for (specs, commands) |spec, command| {
            try testing.expectEqualStrings(comptime commandName(spec.command), command.object.get("name").?.string);
            try testing.expectEqual(spec.flags.len, command.object.get("flags").?.array.items.len);
        }
        const flags = parsed.object.get("flags").?.array.items;
        try testing.expectEqual(std.enums.values(Flag).len, flags.len);
    }
    // Help's flag lines name the commands that take a flag, unless all do.
    const json_line = help_text[std.mem.find(u8, help_text, "\n  --json ").? + 1 ..];
    try testing.expect(std.mem.startsWith(u8, json_line[2 + help_column ..], "Print JSON"));
    try testing.expect(std.mem.find(u8, help_text, "recipes: only those made in this machine") != null);
}

test "usage errors exit 2 with a reason on stderr" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { args: []const [:0]const u8, message: []const u8 }{
        .{ .args = &.{"frobnicate"}, .message = "unknown command 'frobnicate'" },
        .{ .args = &.{ "items", "--nope" }, .message = "unknown flag '--nope'" },
        .{ .args = &.{ "items", "--machine", "x" }, .message = "'items' does not take --machine" },
        .{ .args = &.{ "recipes", "--machine" }, .message = "--machine needs a value" },
        .{ .args = &.{ "recipes", "--machine=" }, .message = "--machine needs a value" },
        .{ .args = &.{ "recipes", "--json", "--json" }, .message = "--json is given twice" },
        .{ .args = &.{ "recipes", "--json=yes" }, .message = "unknown flag '--json=yes'" },
        .{ .args = &.{"item"}, .message = "'item' needs a name or key" },
        .{ .args = &.{ "items", "iron" }, .message = "'items' takes no arguments, but got 'iron'" },
    };
    for (cases) |case| {
        const result = try runForTest(a, case.args);
        try testing.expectEqual(exit_usage, result.code);
        try testing.expectEqualStrings("", result.stdout);
        try testing.expect(std.mem.find(u8, result.stderr, case.message) != null);
    }
}

test "help and version answer for every way of asking" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const [:0]const u8{ &.{}, &.{"help"}, &.{ "items", "--help" }, &.{"-h"} }) |args| {
        const result = try runForTest(a, args);
        try testing.expectEqual(exit_ok, result.code);
        try testing.expectEqualStrings(help_text, result.stdout);
    }
    for ([_][]const [:0]const u8{ &.{"version"}, &.{"--version"} }) |args| {
        try testing.expectEqualStrings("fac " ++ version ++ "\n", (try runForTest(a, args)).stdout);
    }
    for ([_][]const [:0]const u8{ &.{ "version", "--json" }, &.{ "--version", "--json" } }) |args| {
        const result = try runForTest(a, args);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{});
        try testing.expectEqualStrings(version, parsed.object.get("version").?.string);
    }
    // `--version` is the version command, so it refuses what version refuses.
    const extra = try runForTest(a, &.{ "--version", "extra" });
    try testing.expectEqual(exit_usage, extra.code);
}

test "help names one command, a group, or neither" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each command, as typed: its usage, and only it.
    inline for (specs) |spec| {
        const name = comptime commandName(spec.command);
        var words: std.ArrayList([:0]const u8) = .empty;
        try words.append(a, "help");
        var it = std.mem.splitScalar(u8, name, ' ');
        while (it.next()) |word| try words.append(a, try a.dupeSentinel(u8, word, 0));
        const result = try runForTest(a, words.items);
        try testing.expectEqual(exit_ok, result.code);
        try testing.expect(std.mem.startsWith(u8, result.stdout, "Usage: fac " ++ spec.usage));
        for (spec.flags) |flag| try testing.expect(std.mem.find(u8, result.stdout, flag.name()) != null);
    }
    // fac-view's --help sends people to these two; both say how its window works.
    for ([_][]const u8{ "map", "design" }) |topic| {
        const result = try runForTest(a, &.{ "help", try a.dupeSentinel(u8, topic, 0) });
        try testing.expect(std.mem.find(u8, result.stdout, "The window:") != null);
        const json = try runForTest(a, &.{ "help", try a.dupeSentinel(u8, topic, 0), "--json" });
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, json.stdout, .{});
        try testing.expectEqual(@as(usize, 1), parsed.object.get("commands").?.array.items.len);
        try testing.expect(parsed.object.get("notes").? == .string);
    }
    // A group lists each of its commands; case does not matter.
    const group = try runForTest(a, &.{ "help", "STATE" });
    try testing.expectEqual(exit_ok, group.code);
    for (specs) |spec| {
        if (std.mem.startsWith(u8, @tagName(spec.command), "state_")) try testing.expect(std.mem.find(u8, group.stdout, spec.usage) != null);
    }
    try testing.expect(std.mem.find(u8, group.stdout, "layout row") == null);
    // A topic that names nothing is a usage error with the nearest command.
    const unknown = try runForTest(a, &.{ "help", "desing" });
    try testing.expectEqual(exit_usage, unknown.code);
    try testing.expect(std.mem.find(u8, unknown.stderr, "design") != null);
}

test "a recipe renders the same numbers in text and JSON" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try runForTest(a, &.{ "recipe", "iron", "ingot" });
    try testing.expectEqual(exit_ok, text.code);
    try testing.expectEqualStrings(
        \\Iron Ingot (Recipe_IngotIron_C)
        \\Standard production recipe in a Smelter. Cycle: 2 s. Power: 4 MW.
        \\Default recipe for Iron Ingot.
        \\
        \\              Unit   Per cycle  Per minute
        \\Inputs
        \\  Iron Ore    items  1          30
        \\Outputs
        \\  Iron Ingot  items  1          30
        \\
    , text.stdout);
    const json = try runForTest(a, &.{ "recipe", "Recipe_IngotIron_C", "--json" });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, json.stdout, .{});
    const output = parsed.object.get("outputs").?.array.items[0].object;
    try testing.expectEqual(@as(i64, 30), output.get("per_minute").?.integer);
    try testing.expectEqualStrings("Desc_IronIngot_C", output.get("item").?.object.get("key").?.string);
}

test "lookups that fail exit 1 and explain" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const missing = try runForTest(a, &.{ "item", "iron" });
    try testing.expectEqual(exit_failed, missing.code);
    try testing.expectEqualStrings(
        \\fac: no item matches 'iron'
        \\Did you mean:
        \\  Iron Ore (Desc_OreIron_C)
        \\  Iron Ingot (Desc_IronIngot_C)
        \\
    , missing.stderr);
    const typo = try runForTest(a, &.{ "recipe", "iron", "ingto" });
    try testing.expectEqual(exit_failed, typo.code);
    try testing.expect(std.mem.find(u8, typo.stderr, "Did you mean:\n  Iron Ingot (Recipe_IngotIron_C)\n") != null);
    const filtered = try runForTest(a, &.{ "recipes", "--machine", "nothing" });
    try testing.expectEqual(exit_failed, filtered.code);
    try testing.expectEqualStrings("", filtered.stdout);
}

test "with --json, a failure is one JSON object on stderr" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { args: []const [:0]const u8, code: u8, reason: []const u8, candidate: ?[]const u8 };
    const cases = [_]Case{
        .{ .args = &.{ "recipies", "--json" }, .code = exit_usage, .reason = "usage", .candidate = "recipes" },
        .{ .args = &.{ "items", "--jsonn", "--json" }, .code = exit_usage, .reason = "usage", .candidate = "--json" },
        // --json may come first, as global flags often do.
        .{ .args = &.{ "--json", "recipies" }, .code = exit_usage, .reason = "usage", .candidate = "recipes" },
        .{ .args = &.{ "item", "iron", "ingto", "--json" }, .code = exit_failed, .reason = "not_found", .candidate = "Desc_IronIngot_C" },
        .{ .args = &.{ "item", "zzzz", "--json" }, .code = exit_failed, .reason = "not_found", .candidate = null },
        .{ .args = &.{ "resource", "iron", "ingot", "--json" }, .code = exit_failed, .reason = "not_raw", .candidate = "Desc_IronIngot_C" },
    };
    for (cases) |case| {
        const result = try runForTest(a, case.args);
        try testing.expectEqual(case.code, result.code);
        try testing.expectEqualStrings("", result.stdout);
        const parsed = try std.json.parseFromSliceLeaky(Failure, a, result.stderr, .{});
        try testing.expectEqualStrings(case.reason, @tagName(parsed.@"error"));
        try testing.expectEqual(case.code, parsed.exit_code);
        if (case.candidate) |key| {
            try testing.expectEqualStrings(key, parsed.candidates[0].key);
        } else {
            try testing.expectEqual(@as(usize, 0), parsed.candidates.len);
        }
    }
    // Text a command printed by itself is wrapped, without its prefix.
    const wrapped = try Failure.wrap(a, exit_failed, "fac: cannot read fac.state: denied\nfac: try again\n");
    try testing.expectEqual(Failure.Reason.failed, wrapped.@"error");
    try testing.expectEqualStrings("cannot read fac.state: denied try again", wrapped.message);
    try testing.expectEqual(Failure.Reason.usage, (try Failure.wrap(a, exit_usage, "")).@"error");
    // --json as another flag's value is no value, and still asks for JSON.
    const valueless = try runForTest(a, &.{ "recipes", "--machine", "--json" });
    try testing.expectEqual(exit_usage, valueless.code);
    const failure = try std.json.parseFromSliceLeaky(Failure, a, valueless.stderr, .{});
    try testing.expectEqualStrings("--machine needs a value", failure.message);
}

test "with --json, numbers past what fac computes are one JSON failure too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var docs_diagnostic: docs.Diagnostic = .{};
    const fixture = try docs.decode(a, docs.minimal_docs, &docs_diagnostic);
    var map_diagnostic: mapdata.Diagnostic = .{};
    // A cycle so short that a rate per minute passes i64.
    const recipes = try a.dupe(catalog.Recipe, fixture.recipes);
    for (recipes) |*recipe| recipe.duration = .{ .num = 1, .den = std.math.maxInt(i64) };
    const data: catalog.Dataset = .{
        .items = fixture.items,
        .recipes = recipes,
        .machines = fixture.machines,
        .map = try mapdata.decode(a, mapdata.minimal_mapdata, fixture.items, &map_diagnostic),
    };
    var stdout: std.Io.Writer.Allocating = .init(a);
    var stderr: std.Io.Writer.Allocating = .init(a);
    const code = try run(.{ .arena = a, .stdout = &stdout.writer, .stderr = &stderr.writer, .data = &data, .io = testing.io, .dir = std.Io.Dir.cwd() }, &.{ "recipe", "iron", "ingot", "--json" });
    try testing.expectEqual(exit_failed, code);
    try testing.expectEqualStrings("", stdout.written());
    const parsed = try std.json.parseFromSliceLeaky(Failure, a, stderr.written(), .{});
    try testing.expectEqual(Failure.Reason.failed, parsed.@"error");
    try testing.expectEqualStrings("Iron Ingot's rate per minute passes what fac computes exactly, in the game data itself, so fac cannot show Iron Ingot", parsed.message);
    try testing.expectEqualStrings("iron ingot", parsed.query.?);
}

test "a plan whose numbers pass what fac computes fails, and a simpler rate plans" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var docs_diagnostic: docs.Diagnostic = .{};
    const fixture = try docs.decode(a, docs.minimal_docs, &docs_diagnostic);
    var map_diagnostic: mapdata.Diagnostic = .{};
    // Cycles of 1/7^15 seconds: at 1 a minute the plan's numbers fit i64,
    // at 999999/999983 they do not.
    const recipes = try a.dupe(catalog.Recipe, fixture.recipes);
    for (recipes) |*recipe| recipe.duration = try .init(1, 4_747_561_509_943);
    const data: catalog.Dataset = .{
        .items = fixture.items,
        .recipes = recipes,
        .machines = fixture.machines,
        .map = try mapdata.decode(a, mapdata.minimal_mapdata, fixture.items, &map_diagnostic),
    };
    const message = "the plan's numbers grow past what fac computes exactly; try a simpler rate";

    const simple = try runOn(a, tmp.dir, &data, &.{ "plan", "iron ingot", "1" });
    try testing.expectEqual(exit_ok, simple.code);
    try testing.expectEqualStrings("", simple.stderr);
    try testing.expect(std.mem.startsWith(u8, simple.stdout, "Plan: 1 Iron Ingot per minute."));

    const text = try runOn(a, tmp.dir, &data, &.{ "plan", "iron ingot", "999999/999983" });
    try testing.expectEqual(exit_failed, text.code);
    try testing.expectEqualStrings("", text.stdout);
    try testing.expectEqualStrings("fac: " ++ message ++ "\n", text.stderr);

    const json = try runOn(a, tmp.dir, &data, &.{ "plan", "iron ingot", "999999/999983", "--json" });
    try testing.expectEqual(exit_failed, json.code);
    try testing.expectEqualStrings("", json.stdout);
    const failure = try std.json.parseFromSliceLeaky(Failure, a, json.stderr, .{});
    try testing.expectEqual(Failure.Reason.failed, failure.@"error");
    try testing.expectEqualStrings(message, failure.message);
    try testing.expectEqualStrings("iron ingot", failure.query.?);
}

test "an extractor whose own rate passes what fac computes fails clearly, and offers no simpler rate" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var docs_diagnostic: docs.Diagnostic = .{};
    const fixture = try docs.decode(a, docs.minimal_docs, &docs_diagnostic);
    var map_diagnostic: mapdata.Diagnostic = .{};
    // The Miner mines so much a cycle that its rate per minute passes i64,
    // and it is the only extractor of Iron Ore.
    const machines = try a.dupe(catalog.Machine, fixture.machines);
    for (machines) |*m| {
        if (m.kind == .extractor and std.mem.eql(u8, m.name, "Miner Mk.1")) m.kind.extractor.per_cycle = .int(std.math.maxInt(i64) / 2);
    }
    const data: catalog.Dataset = .{
        .items = fixture.items,
        .recipes = fixture.recipes,
        .machines = machines,
        .map = try mapdata.decode(a, mapdata.minimal_mapdata, fixture.items, &map_diagnostic),
    };
    const past = " passes what fac computes exactly, in the game data itself, so fac cannot show ";

    // A plan that mines the ore: no rate plans it, so none is offered.
    const planned = try runOn(a, tmp.dir, &data, &.{ "plan", "iron ingot", "1" });
    try testing.expectEqual(exit_failed, planned.code);
    try testing.expectEqualStrings("", planned.stdout);
    try testing.expectEqualStrings("fac: the plan's numbers grow past what fac computes exactly, and so does Miner Mk.1's rate per minute in the game data itself; a simpler rate may not help\n", planned.stderr);

    // The commands that show the Miner's rate say why they cannot.
    const cases = [_]struct { args: []const [:0]const u8, message: []const u8 }{
        .{ .args = &.{ "item", "iron ore" }, .message = "Miner Mk.1's rate per minute" ++ past ++ "Iron Ore" },
        .{ .args = &.{ "machine", "miner mk.1" }, .message = "Miner Mk.1's rate per minute" ++ past ++ "Miner Mk.1" },
        .{ .args = &.{ "resource", "iron ore" }, .message = "Miner Mk.1's rate per minute" ++ past ++ "Iron Ore" },
        .{ .args = &.{"resources"}, .message = "Miner Mk.1's rate per minute" ++ past ++ "the resources" },
    };
    for (cases) |case| {
        const text = try runOn(a, tmp.dir, &data, case.args);
        try testing.expectEqual(exit_failed, text.code);
        try testing.expectEqualStrings("", text.stdout);
        try testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "fac: ", case.message, "\n" }), text.stderr);
        const json = try runOn(a, tmp.dir, &data, try std.mem.concat(a, [:0]const u8, &.{ case.args, &.{"--json"} }));
        try testing.expectEqual(exit_failed, json.code);
        const failure = try std.json.parseFromSliceLeaky(Failure, a, json.stderr, .{});
        try testing.expectEqual(Failure.Reason.failed, failure.@"error");
        try testing.expectEqualStrings(case.message, failure.message);
    }

    // Water, which the Miner does not mine, still shows.
    const water = try runOn(a, tmp.dir, &data, &.{ "item", "water" });
    try testing.expectEqual(exit_ok, water.code);
    try testing.expectEqualStrings("", water.stderr);
}

test "a plan gives the same numbers as text and as JSON" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // 45 ingots a minute at 30 a Smelter: 2 Smelters at 75%, on 45 ore.
    const text = try runInDir(a, tmp.dir, &.{ "plan", "iron ingot", "45" });
    try testing.expectEqual(exit_ok, text.code);
    try testing.expectEqualStrings("", text.stderr);
    try testing.expect(std.mem.find(u8, text.stdout, "2 x Smelter") != null);
    try testing.expect(std.mem.find(u8, text.stdout, "75%") != null);
    const json = try runInDir(a, tmp.dir, &.{ "plan", "iron ingot", "45", "--json" });
    try testing.expectEqual(exit_ok, json.code);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, json.stdout, .{});
    try testing.expect(parsed.object.get("fits").?.bool);
    const step = parsed.object.get("steps").?.array.items[0].object;
    try testing.expectEqual(@as(i64, 2), step.get("machines").?.integer);
    try testing.expectEqual(@as(i64, 75), step.get("clock_percent").?.integer);
    const extraction = parsed.object.get("extraction").?.array.items[0].object;
    try testing.expectEqual(@as(i64, 45), extraction.get("per_minute").?.integer);
    // Fractions are exact: 10/3 a minute is 1/9 of a Smelter.
    const third = try runInDir(a, tmp.dir, &.{ "plan", "iron ingot", "10/3", "--json" });
    try testing.expect(std.mem.find(u8, third.stdout, "\"machines_exact\": 0.111111,") != null);
}

test "a plan that does not fit prints it, says why, and exits 1" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectEqual(exit_ok, (try runInDir(a, tmp.dir, &.{ "state", "power", "1" })).code);
    const text = try runInDir(a, tmp.dir, &.{ "plan", "iron ingot", "45" });
    try testing.expectEqual(exit_failed, text.code);
    try testing.expect(std.mem.startsWith(u8, text.stdout, "Plan: 45 Iron Ingot per minute."));
    try testing.expect(std.mem.startsWith(u8, text.stderr, "fac: the plan does not fit: power: needs up to "));
    // As JSON, nothing on stdout; the failure carries the binding limits and the whole plan.
    const json = try runInDir(a, tmp.dir, &.{ "plan", "iron ingot", "45", "--json" });
    try testing.expectEqual(exit_failed, json.code);
    try testing.expectEqualStrings("", json.stdout);
    const failure = try std.json.parseFromSliceLeaky(std.json.Value, a, json.stderr, .{});
    try testing.expectEqualStrings("infeasible", failure.object.get("error").?.string);
    const limits = failure.object.get("limits").?.array.items;
    try testing.expectEqual(@as(usize, 1), limits.len);
    try testing.expectEqualStrings("power", limits[0].object.get("kind").?.string);
    const whole = failure.object.get("plan").?.object;
    try testing.expect(!whole.get("fits").?.bool);
    try testing.expectEqual(@as(i64, 45), whole.get("per_minute").?.integer);
    // Past the map's 270 ore a minute, supply binds too.
    const big = try runInDir(a, tmp.dir, &.{ "plan", "iron ingot", "300", "--json" });
    const too_much = try std.json.parseFromSliceLeaky(std.json.Value, a, big.stderr, .{});
    const binding = too_much.object.get("limits").?.array.items;
    try testing.expectEqual(@as(usize, 2), binding.len);
    try testing.expectEqualStrings("supply", binding[1].object.get("kind").?.string);
    try testing.expectEqualStrings("map", binding[1].object.get("scope").?.string);
    // Other failures carry none of the plan's fields.
    const missing = try runInDir(a, tmp.dir, &.{ "plan", "nothing", "1", "--json" });
    try testing.expectEqual(exit_failed, missing.code);
    try testing.expect(std.mem.find(u8, missing.stderr, "\"not_found\"") != null);
    try testing.expect(std.mem.find(u8, missing.stderr, "\"limits\"") == null);
    try testing.expect(std.mem.find(u8, missing.stderr, "\"suggestions\"") == null);
    try testing.expect(std.mem.find(u8, missing.stderr, "\"plan\"") == null);
}

test "a plan's rate is parsed with bounds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][:0]const u8{ "0", "-1", "1/0", "1000001", "1e3", "0x10", "1/", "2,5", "1/3/2" }) |rate| {
        const result = try runForTest(a, &.{ "plan", "iron ingot", rate });
        try testing.expectEqual(exit_usage, result.code);
        try testing.expect(std.mem.find(u8, result.stderr, "is not a rate per minute") != null);
    }
    // No rate, after a name of one word or several: the rate is missing.
    for ([_][]const [:0]const u8{ &.{ "plan", "ingot" }, &.{ "plan", "iron", "ingot" }, &.{ "plan", "iron ingot", "many" }, &.{ "plan", "max" }, &.{ "plan", "iron ingot", "maximum" } }) |args| {
        const missing = try runForTest(a, args);
        try testing.expectEqual(exit_usage, missing.code);
        try testing.expect(std.mem.find(u8, missing.stderr, "'plan' needs an item and a rate per minute") != null);
    }
}

test "plan reads several goals, each a name and then its rate" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var usage_error: UsageError = undefined;
    const Case = struct { []const u8, []const []const u8, []const ?Rational };
    for ([_]Case{
        .{ "rip 5", &.{"rip"}, &.{.int(5)} },
        .{ "rip 5 rotor 4", &.{ "rip", "rotor" }, &.{ .int(5), .int(4) } },
        .{ "heavy modular frame 1 computer 2.5 acu 10/3", &.{ "heavy modular frame", "computer", "acu" }, &.{ .one, try .init(5, 2), try .init(10, 3) } },
        .{ "computer MAX", &.{"computer"}, &.{null} },
        // A number before a rate is part of the name.
        .{ "ficsmas data cartridge day 1 5", &.{"ficsmas data cartridge day 1"}, &.{.int(5)} },
        .{ "day 14 2 rip 3", &.{ "day 14", "rip" }, &.{ .int(2), .int(3) } },
        // Words that start with a letter are names, digits or not.
        .{ "mm1 2 Desc_SpaceElevatorPart_1_C 3", &.{ "mm1", "Desc_SpaceElevatorPart_1_C" }, &.{ .int(2), .int(3) } },
        // Spaces inside one argument split words the same way.
        .{ "iron  plate 30  rip 5", &.{ "iron  plate", "rip" }, &.{ .int(30), .int(5) } },
    }) |case| {
        const goals = try parseGoals(a, case[0], .plan, &usage_error);
        try testing.expectEqual(case[1].len, goals.len);
        for (case[1], case[2], goals) |name, rate, goal| {
            try testing.expectEqualStrings(name, goal.query);
            try testing.expectEqual(rate, goal.rate);
        }
    }
    // A name with no rate after it, or a rate with no name before it.
    for ([_][]const u8{ "rip", "rip 5 rotor", "max", "5", "rip 5 6 7 rotor" }) |words| {
        try testing.expectError(error.MissingRate, parseGoals(a, words, .plan, &usage_error));
    }
    // A rate that does not read, wherever it is, and max beside other goals.
    for ([_][]const u8{ "rip 0 rotor 4", "rip 5 rotor 1/0", "rip 5 rotor x5", "rip max rotor 4", "rip 5 rotor 4 max" }) |words| {
        try testing.expectError(error.Usage, parseGoals(a, words, .plan, &usage_error));
        try testing.expectEqualStrings("plan rate", usage_error.invalid_value.flag);
    }
}

test "property: reading goals never crashes, and every goal has a name and a rate in bounds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x60A1_0001);
    const random = prng.random();
    // Words a player types, rates good and bad among them, and random bytes.
    const words = [_][]const u8{ "rip", "iron", "plate", "Day", "mm1", "5", "2.5", "10/3", "14", "0", "-1", "1e3", "x5", "max", "MAX", ".5", "1/0" };
    const alphabet = "ab0123456789./-+ mxMAX";
    var read: usize = 0;
    for (0..20000) |round| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var typed: std.ArrayList(u8) = .empty;
        if (round % 2 == 0) {
            for (0..random.intRangeAtMost(usize, 1, 8)) |index| {
                if (index > 0) try typed.appendNTimes(a, ' ', random.intRangeAtMost(usize, 1, 2));
                try typed.appendSlice(a, words[random.uintLessThan(usize, words.len)]);
            }
        } else for (0..random.intRangeAtMost(usize, 1, 48)) |_| try typed.append(a, alphabet[random.uintLessThan(usize, alphabet.len)]);
        var usage_error: UsageError = undefined;
        const goals = parseGoals(a, typed.items, .plan, &usage_error) catch continue;
        read += 1;
        for (goals) |goal| {
            try testing.expect(std.mem.trim(u8, goal.query, " ").len > 0);
            if (goal.rate) |rate| try testing.expect(rate.isPositive() and rate.order(.int(plan.max_rate)) != .gt);
            if (goal.rate == null) try testing.expectEqual(@as(usize, 1), goals.len);
        }
    }
    try testing.expect(read > 1000);
}

test "a plan of several goals: one plan, and its most together plans as typed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectEqual(exit_ok, (try runInDir(a, tmp.dir, &.{ "state", "power", "4" })).code);
    // Iron Ingot and Iron Ore: the ingots' ore and the ore goal come from
    // one extraction, and 4 MW binds.
    const over = try runInDir(a, tmp.dir, &.{ "plan", "iron ingot", "30", "iron ore", "60", "--json" });
    try testing.expectEqual(exit_failed, over.code);
    const failure = try std.json.parseFromSliceLeaky(std.json.Value, a, over.stderr, .{});
    try testing.expectEqualStrings("iron ingot 30 iron ore 60", failure.object.get("query").?.string);
    const whole = failure.object.get("plan").?.object;
    try testing.expectEqual(@as(usize, 2), whole.get("goals").?.array.items.len);
    try testing.expectEqualStrings("Iron Ingot", whole.get("item").?.object.get("name").?.string);
    const extraction = whole.get("extraction").?.array.items;
    try testing.expectEqual(@as(usize, 1), extraction.len);
    try testing.expectEqualStrings("90", extraction[0].object.get("per_minute_fraction").?.string);
    const most = failure.object.get("suggestions").?.object.get("goals").?.array.items;
    try testing.expectEqual(@as(usize, 2), most.len);
    const ingots = most[0].object.get("max_rate").?.string;
    const ores = most[1].object.get("max_rate").?.string;
    // The text names the command, and that command fits.
    const text = try runInDir(a, tmp.dir, &.{ "plan", "iron ingot", "30", "iron ore", "60" });
    const command = try std.fmt.allocPrint(a, "together: fac plan Iron Ingot {s} Iron Ore {s}\n", .{ ingots, ores });
    try testing.expect(std.mem.find(u8, text.stdout, command) != null);
    const fits = try runInDir(a, tmp.dir, &.{ "plan", "Iron Ingot", try a.dupeSentinel(u8, ingots, 0), "Iron Ore", try a.dupeSentinel(u8, ores, 0) });
    try testing.expectEqual(exit_ok, fits.code);
    const max = try runInDir(a, tmp.dir, &.{ "plan", "iron ingot", "10", "iron ore", "max" });
    try testing.expectEqual(exit_usage, max.code);
    try testing.expect(std.mem.find(u8, max.stderr, "max plans one item alone") != null);
}

/// A plan snapshot with one flow row, the goal, for tests of the text.
fn snapshotForTest(per_minute: Rational, total: Rational, fits: bool, given: PlanSnapshot.SuggestionsRow) PlanSnapshot {
    const item: Ref = .{ .key = "Desc_Goal_C", .name = "Goal" };
    const flow = struct {
        var rows: [1]PlanSnapshot.FlowRow = undefined;
        var goals: [1]PlanSnapshot.GoalRow = undefined;
        var most: [1]PlanSnapshot.GoalMost = undefined;
    };
    flow.goals[0] = .{ .item = item, .query = item.name, .unit = "items", .per_minute = per_minute };
    flow.most[0] = .{
        .item = item,
        .unit = "items",
        .max_per_minute = given.max_per_minute,
        .max_rate = given.max_rate,
        .max_per_minute_at_tier = given.max_per_minute_at_tier,
        .max_rate_at_tier = given.max_rate_at_tier,
    };
    var suggestions = given;
    suggestions.goals = &flow.most;
    flow.rows[0] = .{
        .depth = 0,
        .item = item,
        .unit = "items",
        .per_minute = per_minute,
        .total_per_minute = total,
        .first = true,
        .source = .taken_in,
        .step = null,
        .shows_step = false,
        .extraction = null,
        .byproduct_per_minute = .zero,
        .fed_per_minute = .zero,
        .line = .{ .carrier = .belt, .mk = 1, .count = 1 },
    };
    return .{
        .item = item,
        .query = item.name,
        .unit = "items",
        .per_minute = per_minute,
        .goals = &flow.goals,
        .state = .{ .path = "fac.state", .exists = false, .events = 0, .tier = null, .power_mw = null, .belt = null, .pipe = null, .origin = null, .toward = null, .radius_m = null, .claimed = 0, .unlocked = 0, .built = 0, .built_power_mw = .zero, .built_nodes = 0, .committed = 0, .held_power_mw = .zero, .held_nodes = 0 },
        .fits = fits,
        .limits = &.{},
        .suggestions = suggestions,
        .flow = &flow.rows,
        .steps = &.{},
        .parts = &.{},
        .extraction = &.{},
        .taken_in = &.{},
        .surplus = &.{},
        .fed = &.{},
        .totals = .{ .power_mw = .zero, .raw = &.{}, .machines = &.{}, .belt_mk = null, .pipe_mk = null },
        .notes = &.{},
    };
}

test "plan text: the goal's rate reads down at the most, also beside its total" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 0.3333336..., which rounds to 0.333334 but fits only as 0.333333.
    const most = try Rational.init(1000001, 3000000);
    const s = snapshotForTest(most, try most.add(.one), true, .{ .max_per_minute = most, .max_rate = "1000001/3000000", .radius_m = null, .power_mw = null, .supply = &.{}, .tier = null, .max_per_minute_at_tier = null });
    var text: Writer.Allocating = .init(a);
    var out: Output = .{ .arena = a, .w = &text.writer };
    try s.text(&out);
    try testing.expect(std.mem.find(u8, text.written(), "0.333333 of 1.333334") != null);
    try testing.expect(std.mem.find(u8, text.written(), "0.333334 of") == null);
}

test "plan text: power alone is never offered while a supply limit still binds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The supply row has its own radius, but the radius that lifts every
    // limit went unsuggested (the plan there passed i64), so power alone
    // does not make the plan fit.
    const supply = [_]PlanSnapshot.SupplyRow{.{
        .resource = .{ .key = "Desc_OreIron_C", .name = "Iron Ore" },
        .unit = "items",
        .machine = .{ .key = "Build_MinerMk1_C", .name = "Miner Mk.1" },
        .needed = .int(100),
        .available = .int(50),
        .map_per_minute = .int(1000),
        .radius_m = .int(800),
        .claim = &.{},
    }};
    const s = snapshotForTest(.one, .one, false, .{ .max_per_minute = null, .max_rate = null, .radius_m = null, .power_mw = .int(90), .supply = &supply, .tier = null, .max_per_minute_at_tier = null });
    var text: Writer.Allocating = .init(a);
    var out: Output = .{ .arena = a, .w = &text.writer };
    try s.text(&out);
    try testing.expect(std.mem.find(u8, text.written(), "Or keep") == null);
    try testing.expect(std.mem.find(u8, text.written(), "Power: the plan as it stands needs a budget of 90 MW") != null);
    // And it says why no radius is offered, before the row's own.
    const why = std.mem.find(u8, text.written(), "  No radius is offered: the plan at 800 m passes what fac computes exactly, and the claims below may too.\n").?;
    try testing.expect(why < std.mem.find(u8, text.written(), "Iron Ore: a radius of 800 m covers").?);
    // A row with no radius of its own is no such case.
    var short = supply;
    short[0].radius_m = null;
    const plain = snapshotForTest(.one, .one, false, .{ .max_per_minute = null, .max_rate = null, .radius_m = null, .power_mw = .int(90), .supply = &short, .tier = null, .max_per_minute_at_tier = null });
    var again: Writer.Allocating = .init(a);
    var out_again: Output = .{ .arena = a, .w = &again.writer };
    try plain.text(&out_again);
    try testing.expect(std.mem.find(u8, again.written(), "No radius is offered") == null);
}

test "a plan's suggestions: the most that fits, and 'max' plans it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // 4 MW: a Smelter draws 4 MW for 30 ingots, a Miner Mk.1 5 MW for 120
    // ore on the map's richest node, so an ingot a minute takes 4/30 +
    // 5/120 = 7/40 MW, and 4 MW makes 160/7.
    try testing.expectEqual(exit_ok, (try runInDir(a, tmp.dir, &.{ "state", "power", "4" })).code);
    const over = try runInDir(a, tmp.dir, &.{ "plan", "iron ingot", "45", "--json" });
    try testing.expectEqual(exit_failed, over.code);
    const failure = try std.json.parseFromSliceLeaky(std.json.Value, a, over.stderr, .{});
    const lift = failure.object.get("suggestions").?.object;
    try testing.expectEqualStrings("160/7", lift.get("max_rate").?.string);
    // The plan's own suggestions say the same.
    try testing.expectEqualStrings("160/7", failure.object.get("plan").?.object.get("suggestions").?.object.get("max_rate").?.string);
    // Text names it as a player reads it: sevenths as a fraction.
    const text = try runInDir(a, tmp.dir, &.{ "plan", "iron ingot", "45" });
    try testing.expect(std.mem.find(u8, text.stdout, "Plan at most 160/7 Iron Ingot per minute: fac plan Iron Ingot max\n") != null);
    // 'max', in any case, plans exactly that, and it fits.
    for ([_][:0]const u8{ "max", "Max" }) |word| {
        const most = try runInDir(a, tmp.dir, &.{ "plan", "iron ingot", word, "--json" });
        try testing.expectEqual(exit_ok, most.code);
        const plan_json = try std.json.parseFromSliceLeaky(std.json.Value, a, most.stdout, .{});
        try testing.expectEqual(@as(f64, 22.857143), plan_json.object.get("per_minute").?.float);
        try testing.expect(plan_json.object.get("fits").?.bool);
    }
}

test "unknown commands and flags suggest the nearest ones" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const command = try runForTest(a, &.{"resourse"});
    try testing.expectEqualStrings("fac: unknown command 'resourse'\nDid you mean:\n  resource\n  resources\nRun 'fac help' for usage.\n", command.stderr);
    const flag = try runForTest(a, &.{ "nodes", "--withn", "5" });
    try testing.expect(std.mem.find(u8, flag.stderr, "Did you mean:\n  --within\n") != null);
    // Case and punctuation aside, an exact name is the suggestion.
    const case = try runForTest(a, &.{ "Items", "--Json" });
    try testing.expect(std.mem.find(u8, case.stderr, "Did you mean:\n  items\n") != null);
    // A flag where the command goes.
    const flag_first = try runForTest(a, &.{ "--machine", "smelter", "recipes" });
    try testing.expect(std.mem.find(u8, flag_first.stderr, "--machine comes before the command") != null);
    const typo_first = try runForTest(a, &.{ "--json", "--jsonn" });
    try testing.expect(std.mem.find(u8, typo_first.stderr, "\"message\": \"unknown flag '--jsonn'\"") != null);
    // Nothing near: no suggestion at all.
    const none = try runForTest(a, &.{"launch"});
    try testing.expectEqualStrings("fac: unknown command 'launch'\nRun 'fac help' for usage.\n", none.stderr);
}

test "property: random arguments never crash the CLI" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0xC11_0001);
    const random = prng.random();
    const words = [_][:0]const u8{
        "items",       "item",      "recipes",    "recipe",     "machines",    "machine",  "resources",  "help",     "version",
        "--json",      "--machine", "--produces", "--consumes", "--alternate", "--help",   "iron",       "Iron Ore", "Desc_Water_C",
        "--machine=x", "",          "-",          "--",         "smelter",     "\x1b[31m", "water",      "resource", "ore",
        "nodes",       "--near",    "0 / 0",      "1,2 / 3",    "--within",    "50",       "--resource", "state",    "tier",
        "3",           "undo",      "show",       "log",        "claim",       "unlock",   "--state",    "--at",     "origin",
        "power",       "radius",    "belt",       "pipe",       "plan",        "2.5",      "10/3",       "0",        "computer",
        "plastic",
    };
    // State commands write their logs here.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..2000) |_| {
        _ = arena.reset(.retain_capacity);
        var args: [5][:0]const u8 = undefined;
        const len = random.uintAtMost(usize, args.len);
        for (args[0..len]) |*arg| arg.* = words[random.uintLessThan(usize, words.len)];
        const result = try runInDir(arena.allocator(), tmp.dir, args[0..len]);
        try testing.expect(result.code <= exit_usage);
        // A command either answers or explains: never silence on failure.
        if (result.code != exit_ok) try testing.expect(result.stderr.len > 0);
        // Asked for JSON, a failure is exactly one JSON object on stderr.
        const json = for (args[0..len]) |arg| {
            if (std.mem.eql(u8, arg, "--json")) break true;
        } else false;
        if (json and result.code != exit_ok) {
            try testing.expectEqualStrings("", result.stdout);
            const failure = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), result.stderr, .{});
            try testing.expectEqual(@as(i64, result.code), failure.object.get("exit_code").?.integer);
            try testing.expect(failure.object.get("message").? == .string);
        }
    }
}
