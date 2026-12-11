//! fac's command line: arguments, dispatch, and rendering. Every command
//! builds one snapshot and renders it as text or as JSON (ROADMAP.md Q2.2).
//! Results go to stdout and diagnostics to stderr; exit 0 on success, 1 when
//! a query fails, 2 on a usage error (Q2.1).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Rational = @import("../core/rational.zig").Rational;
const catalog = @import("../catalog/catalog.zig");
const docs = @import("../docs/docs.zig");
const mapdata = @import("../mapdata/mapdata.zig");
const resolve = @import("../resolve/resolve.zig");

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
};

pub const Error = Writer.Error || Allocator.Error || Rational.Error;

/// Runs one fac command. `args` excludes the program name. Returns the exit
/// code; an error means fac itself failed, such as a closed stdout.
///
/// With `--json` anywhere in `args`, a failure prints exactly one JSON
/// object on stderr, a `Failure`, in place of the text diagnostic.
pub fn run(ctx: Context, args: []const [:0]const u8) Error!u8 {
    var usage_error: UsageError = undefined;
    const parsed = parse(ctx.arena, args, &usage_error) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Usage => {
            const json = for (args) |arg| {
                if (std.mem.eql(u8, arg, "--json")) break true;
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
        .help => return render(ctx, parsed.json, HelpSnapshot.value),
        .version => return render(ctx, parsed.json, VersionSnapshot{}),
        else => {},
    }
    if (!parsed.json) return dispatch(ctx, parsed, null);

    // With --json, every diagnostic is held back; a failure becomes one
    // JSON object: the one the command gave, or its text wrapped. Other
    // text from a failed command is dropped; after a success it follows.
    var held: Writer.Allocating = .init(ctx.arena);
    var given: ?Failure = null;
    var quiet = ctx;
    quiet.stderr = &held.writer;
    const code = try dispatch(quiet, parsed, &given);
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
    const data = try Catalog.init(ctx.arena, ctx.data.items, ctx.data.recipes, ctx.data.machines);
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
    };
}

// ------------------------------------------------------------- arguments

const Command = enum { help, version, items, item, recipes, recipe, machines, machine, resources, resource, nodes };

const Flag = enum {
    json,
    machine,
    produces,
    consumes,
    alternate,
    resource,
    near,
    within,

    fn takesValue(flag: Flag) bool {
        return switch (flag) {
            .machine, .produces, .consumes, .resource, .near, .within => true,
            .json, .alternate => false,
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
            .json, .alternate => null,
            .machine, .produces, .consumes, .resource => "<name or key>",
            .near => "\"<x> / <y>\"",
            .within => "<meters>",
        };
    }

    /// What the flag does. Help prefixes it with the command when only one
    /// command takes the flag.
    fn help(flag: Flag) []const u8 {
        return switch (flag) {
            .json => "Print JSON instead of text",
            .machine => "only those made in this machine",
            .produces => "only those that output this item",
            .consumes => "only those that take this item",
            .alternate => "only alternate recipes",
            .resource => "only nodes of this resource",
            .near => "only those near this map position, nearest first",
            .within => "the radius for --near (default 300)",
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
    flags: []const Flag = &.{},
    /// One whole command line that works, for `fac help --json`.
    example: ?[]const u8 = null,
};

const specs = [_]Spec{
    .{ .command = .items, .usage = "items", .summary = "List every item", .flags = &.{.json}, .example = "fac items --json" },
    .{ .command = .item, .usage = "item <name or key>", .summary = "Describe an item and the recipes that make and use it", .takes_query = true, .flags = &.{.json}, .example = "fac item heavy modular frame --json" },
    .{ .command = .recipes, .usage = "recipes", .summary = "List production recipes", .flags = &.{ .json, .machine, .produces, .consumes, .alternate }, .example = "fac recipes --produces computer --json" },
    .{ .command = .recipe, .usage = "recipe <name or key>", .summary = "Describe a recipe and its rates", .takes_query = true, .flags = &.{.json}, .example = "fac recipe Recipe_Computer_C --json" },
    .{ .command = .machines, .usage = "machines", .summary = "List manufacturers and extractors", .flags = &.{.json}, .example = "fac machines --json" },
    .{ .command = .machine, .usage = "machine <name or key>", .summary = "Describe a machine", .takes_query = true, .flags = &.{.json}, .example = "fac machine manufacturer --json" },
    .{ .command = .resources, .usage = "resources", .summary = "List raw resources, their map nodes, and map limits", .flags = &.{.json}, .example = "fac resources --json" },
    .{ .command = .resource, .usage = "resource <name or key>", .summary = "Describe a raw resource: nodes by purity, extraction", .takes_query = true, .flags = &.{.json}, .example = "fac resource iron ore --json" },
    .{ .command = .nodes, .usage = "nodes", .summary = "List map nodes and wells with their positions", .flags = &.{ .json, .resource, .near, .within }, .example = "fac nodes --resource \"iron ore\" --near \"-104,000 / -203,000\" --within 500 --json" },
    .{ .command = .help, .usage = "help", .summary = "Show this help", .flags = &.{.json}, .example = "fac help --json" },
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
/// it unless every command does.
fn flagLine(comptime flag: Flag) []const u8 {
    comptime {
        const commands = commandsTaking(flag);
        if (commands.len == specs.len) return flag.help();
        var line: []const u8 = "";
        for (commands, 0..) |command, index| line = line ++ (if (index > 0) ", " else "") ++ @tagName(command);
        return line ++ ": " ++ flag.help();
    }
}

const usage_line = "fac <command> [<name or key>] [flags]";

const help_notes =
    \\Names match loosely: "iron plate", "Iron-Plate", and "IronPlate" all find
    \\Iron Plate. Rates are per machine at 100% clock speed, per minute. Fluids
    \\are in cubic meters (m3).
;

const help_text = blk: {
    @setEvalBranchQuota(50000);
    var text: []const u8 = "fac: an exact planner for Satisfactory factories\n\nUsage: " ++ usage_line ++ "\n\nCommands:\n";
    for (specs) |spec| text = text ++ std.fmt.comptimePrint("  {s: <27}{s}\n", .{ spec.usage, spec.summary });
    text = text ++ "\nFlags:\n";
    for (std.enums.values(Flag)) |flag| text = text ++ std.fmt.comptimePrint("  {s: <27}{s}\n", .{ flagLabel(flag), flagLine(flag) });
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
        .{ .code = exit_failed, .meaning = "the query failed (not found, ambiguous, or the wrong kind of thing); why is on stderr" },
        .{ .code = exit_usage, .meaning = "usage error: the arguments are wrong; why is on stderr" },
    },
    notes: []const u8,
    /// How a failure reads under `--json`.
    errors: []const u8 = blk: {
        var reasons: []const u8 = "";
        for (std.meta.fieldNames(Failure.Reason), 0..) |reason, index| reasons = reasons ++ (if (index > 0) ", " else "") ++ reason;
        break :blk "With --json, a failure prints nothing on stdout and one JSON object on stderr: " ++
            "{error, message, exit_code, query, candidates}. error is one of " ++ reasons ++
            ". candidates are {key, name} objects: the nearest names when not_found, every match when ambiguous " ++
            "(pick one by key), the nearest commands or flags when usage, the one thing found when not_raw.";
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
                .name = @tagName(spec.command),
                .usage = spec.usage,
                .summary = spec.summary,
                // The usage after the command's name: `<name or key>`.
                .query = if (spec.takes_query) spec.usage[@tagName(spec.command).len + 1 ..] else null,
                .flags = flags,
                .example = spec.example,
            }};
        }
        var flags: []const FlagHelp = &.{};
        for (std.enums.values(Flag)) |flag| {
            var names: []const []const u8 = &.{};
            for (commandsTaking(flag)) |command| names = names ++ .{@tagName(command)};
            flags = flags ++ .{FlagHelp{ .name = flag.name(), .value = flag.placeholder(), .help = flag.help(), .commands = names }};
        }
        var notes: [help_notes.len]u8 = help_notes.*;
        std.mem.replaceScalar(u8, &notes, '\n', ' ');
        const final = notes;
        break :blk .{ .commands = commands, .flags = flags, .notes = &final };
    };
};

const Parsed = struct {
    command: Command,
    /// The positional words joined by spaces, for commands that take a query.
    query: []const u8 = "",
    json: bool = false,
    machine: ?[]const u8 = null,
    produces: ?[]const u8 = null,
    consumes: ?[]const u8 = null,
    alternate: bool = false,
    resource: ?[]const u8 = null,
    near: ?[]const u8 = null,
    within: ?[]const u8 = null,
    /// `near` and `within`, read: a map point in centimeters, and a radius.
    center: ?catalog.Position = null,
    radius_cm: u64 = default_radius_m * catalog.Position.cm_per_meter,
};

/// The radius `nodes --near` uses without `--within`.
const default_radius_m = 300;
/// The largest `--within` accepted, in meters: wider than the whole map.
const max_radius_m = 20_000;

/// Why arguments were refused. Fields borrow the arguments.
const UsageError = union(enum) {
    unknown_command: []const u8,
    unknown_flag: []const u8,
    flag_not_allowed: struct { flag: []const u8, command: []const u8 },
    missing_value: []const u8,
    repeated_flag: []const u8,
    missing_query: []const u8,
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
                    for (specs) |spec| list = list ++ .{Named{ .key = @tagName(spec.command), .name = @tagName(spec.command) }};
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
            .missing_query => |name| try writer.print("'{s}' needs a name or key", .{name}),
            .unexpected_argument => |e| try writer.print("'{s}' takes no arguments, but got '{s}'", .{ e.command, e.argument }),
        }
    }
};

/// Parses `given` (the arguments without the program name). On
/// `error.Usage`, `usage_error` says why. `--help` or `-h` anywhere asks for
/// help, and `--json` may also come before the command.
fn parse(arena: Allocator, given: []const [:0]const u8, usage_error: *UsageError) (Allocator.Error || error{Usage})!Parsed {
    // `fac --json items` reads as `fac items --json`; `fac --json` alone
    // asks for help.
    var leading: usize = 0;
    while (leading < given.len and std.mem.eql(u8, given[leading], "--json")) leading += 1;
    if (leading > 0 and leading == given.len) return .{ .command = .help, .json = true };
    const args = if (leading == 0) given else blk: {
        const moved = try arena.alloc([:0]const u8, given.len);
        moved[0] = given[leading];
        @memcpy(moved[1 .. leading + 1], given[0..leading]);
        @memcpy(moved[leading + 1 ..], given[leading + 1 ..]);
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
    // `--version` is the `version` command, flags and all.
    const command_name = if (std.mem.eql(u8, args[0], "--version")) "version" else args[0];
    if (std.mem.startsWith(u8, args[0], "--") and !std.mem.eql(u8, command_name, "version")) {
        const flag_name = args[0][0 .. std.mem.findScalar(u8, args[0], '=') orelse args[0].len];
        usage_error.* = if (std.meta.stringToEnum(Flag, flag_name[2..]) == null)
            .{ .unknown_flag = flag_name }
        else
            .{ .command_not_first = flag_name };
        return error.Usage;
    }
    const spec = for (specs) |spec| {
        if (std.mem.eql(u8, command_name, @tagName(spec.command))) break spec;
    } else {
        usage_error.* = .{ .unknown_command = args[0] };
        return error.Usage;
    };

    var parsed: Parsed = .{ .command = spec.command };
    var words: std.ArrayList(u8) = .empty;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg: []const u8 = args[index];
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (!spec.takes_query) {
                usage_error.* = .{ .unexpected_argument = .{ .argument = arg, .command = args[0] } };
                return error.Usage;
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
            usage_error.* = .{ .flag_not_allowed = .{ .flag = flag_name, .command = args[0] } };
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
            .alternate => set(&parsed.alternate),
            .machine => setValue(&parsed.machine, value.?),
            .produces => setValue(&parsed.produces, value.?),
            .consumes => setValue(&parsed.consumes, value.?),
            .resource => setValue(&parsed.resource, value.?),
            .near => setValue(&parsed.near, value.?),
            .within => setValue(&parsed.within, value.?),
        };
        if (repeated) {
            usage_error.* = .{ .repeated_flag = flag.name() };
            return error.Usage;
        }
    }
    if (spec.takes_query and words.items.len == 0) {
        usage_error.* = .{ .missing_query = args[0] };
        return error.Usage;
    }
    parsed.query = words.items;
    if (parsed.near) |text| {
        parsed.center = parsePoint(text) orelse {
            usage_error.* = .{ .invalid_value = .{ .flag = "--near", .value = text, .expected = "a map position as the map shows it, such as \"-249,899 / -190,381\"" } };
            return error.Usage;
        };
    }
    if (parsed.within) |text| {
        if (parsed.near == null) {
            usage_error.* = .{ .needs_flag = .{ .flag = "--within", .needs = "--near" } };
            return error.Usage;
        }
        parsed.radius_cm = parseRadius(text) orelse {
            usage_error.* = .{ .invalid_value = .{ .flag = "--within", .value = text, .expected = "a distance in meters from 0 to 20000" } };
            return error.Usage;
        };
    }
    return parsed;
}

/// A position as the map shows it, `-249,899 / -190,381`: x and y in the
/// game's units (centimeters), split by a slash, with optional thousands
/// separators.
fn parsePoint(text: []const u8) ?catalog.Position {
    const slash = std.mem.findScalar(u8, text, '/') orelse return null;
    const x = parseMapNumber(std.mem.trim(u8, text[0..slash], " ")) orelse return null;
    const y = parseMapNumber(std.mem.trim(u8, text[slash + 1 ..], " ")) orelse return null;
    return .{ .x = x, .y = y, .z = 0 };
}

/// `-249,899`, `-249899`, or `-249899.5`, rounded to a whole unit. Commas
/// must group thousands, so `1,2` is refused rather than read as 12.
fn parseMapNumber(text: []const u8) ?i32 {
    var digits: [32]u8 = undefined;
    var len: usize = 0;
    const point = std.mem.findScalar(u8, text, '.') orelse text.len;
    const sign: usize = if (text.len > 0 and text[0] == '-') 1 else 0;
    const whole = text[sign..point];
    if (std.mem.findScalar(u8, whole, ',') != null) {
        var groups = std.mem.splitScalar(u8, whole, ',');
        const first = groups.first();
        if (first.len == 0 or first.len > 3) return null;
        while (groups.next()) |group| if (group.len != 3) return null;
    }
    for (text) |char| {
        if (char == ',') continue;
        if (len == digits.len) return null;
        digits[len] = char;
        len += 1;
    }
    const value = Rational.parseDecimal(digits[0..len]) catch return null;
    return std.math.cast(i32, value.round());
}

fn parseRadius(text: []const u8) ?u64 {
    const meters = Rational.parseDecimal(text) catch return null;
    if (meters.num < 0 or meters.order(Rational.int(max_radius_m)) == .gt) return null;
    return @intCast(metersToCm(text) orelse return null);
}

fn metersToCm(text: []const u8) ?i32 {
    const meters = Rational.parseDecimal(text) catch return null;
    const cm = meters.mul(Rational.int(catalog.Position.cm_per_meter)) catch return null;
    return std.math.cast(i32, cm.round());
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
    /// flags to an unknown one. `not_raw`: the one thing the query found.
    candidates: []const Ref = &.{},

    const Reason = enum {
        /// The arguments are wrong (exit 2).
        usage,
        /// Nothing has this name or key.
        not_found,
        /// More than one thing has this name; use a key.
        ambiguous,
        /// The thing exists but is not a raw resource.
        not_raw,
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

    /// Writes the failure to `w`, as JSON or text, and returns its exit code.
    fn write(f: Failure, w: *Writer, json: bool) Error!u8 {
        if (json) {
            try std.json.Stringify.value(f, .{ .whitespace = .indent_2 }, w);
            try w.writeByte('\n');
            return f.exit_code;
        }
        try w.print("fac: {s}{s}\n", .{ f.message, if (f.@"error" == .ambiguous) ":" else "" });
        const listed = switch (f.@"error") {
            .ambiguous => f.candidates,
            .not_found, .usage => if (f.candidates.len > 0) blk: {
                try w.writeAll("Did you mean:\n");
                break :blk f.candidates;
            } else f.candidates,
            // The message names the one thing found.
            .not_raw, .failed => &.{},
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
            .not_found, .not_raw, .failed => {},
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
    };

    fn text(s: MachinesSnapshot, out: *Output) Error!void {
        var table = try out.table(&.{ "Name", "Kind", "Power (MW)", "Key" });
        for (s.machines) |row| {
            const power = if (row.variable_power) "by recipe" else try out.number(row.power_mw);
            try table.row(&.{ row.name, @tagName(row.kind), power, row.key });
        }
        try table.finish();
    }
};

const Kind = enum { manufacturer, extractor };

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
        if (s.extractor) |e| {
            const from = switch (e.site) {
                .node => "a normal resource node",
                .well => "a normal well satellite",
                .water => "any deep water",
            };
            try out.w.print("Extracts {f} {s} per minute from {s} ({f} per {f} s cycle).\n", .{ e.per_minute, e.unit, from, e.per_cycle, e.cycle_seconds });
        }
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

/// A horizontal map position in the game's units (centimeters), as the map
/// shows it and as `--near` takes it.
const MapPoint = struct {
    x: i32,
    y: i32,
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

/// `-249,899`: a map coordinate with thousands separators, as the map
/// shows it.
const MapNumber = struct {
    value: i32,

    pub fn format(n: MapNumber, writer: *Writer) Writer.Error!void {
        var digits: [16]u8 = undefined;
        const text = std.mem.print(&digits, "{d}", .{@abs(n.value)}) catch unreachable; // 10 digits at most
        if (n.value < 0) try writer.writeByte('-');
        for (text, 0..) |digit, index| {
            if (index > 0 and (text.len - index) % 3 == 0) try writer.writeByte(',');
            try writer.writeByte(digit);
        }
    }
};

fn cmToMeters(cm: i64) Rational.Error!Rational {
    return Rational.init(cm, catalog.Position.cm_per_meter);
}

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

// --------------------------------------------------------------- commands

/// Writes a snapshot to stdout as text, or as JSON indented by two spaces
/// with one trailing newline (Q2.2).
fn render(ctx: Context, json: bool, snapshot: anytype) Error!u8 {
    if (json) {
        try std.json.Stringify.value(snapshot, .{ .whitespace = .indent_2 }, ctx.stdout);
        try ctx.stdout.writeByte('\n');
    } else {
        var out: Output = .{ .arena = ctx.arena, .w = ctx.stdout };
        try snapshot.text(&out);
    }
    return exit_ok;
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
            try extracted_by.append(session.ctx.arena, .{ .machine = .of(machine), .per_minute = try extractor.perMinute() });
        }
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
            .produced_by = try session.recipeRates(session.data.producers[index], index, .outputs),
            .consumed_by = try session.recipeRates(session.data.consumers[index], index, .inputs),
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
            .inputs = try session.flows(found, found.inputs),
            .outputs = try session.flows(found, found.outputs),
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
                    .per_minute = try extractor.perMinute(),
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
        });
    }

    fn listResources(session: Session) Error!u8 {
        const arena = session.ctx.arena;
        const map = session.map;
        var rows: std.ArrayList(ResourcesSnapshot.Row) = .empty;
        for (try byName(catalog.Item, arena, session.data.items)) |index| {
            const it = session.data.items[index];
            if (!it.raw) continue;
            const extraction = try session.extractionOf(map, index);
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
                .map_max_per_minute = try mapMaximum(extraction),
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
        const extraction = try session.extractionOf(map, index);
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
            .map_max_per_minute = try mapMaximum(extraction),
        });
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

    /// Every extractor of `resource`, in name order, with its rates on the map.
    fn extractionOf(session: Session, map: catalog.Map, resource: catalog.ItemIndex) Error![]const ResourceSnapshot.Extraction {
        const arena = session.ctx.arena;
        var list: std.ArrayList(ResourceSnapshot.Extraction) = .empty;
        for (try byName(catalog.Machine, arena, session.data.machines)) |machine_index| {
            const m = session.data.machines[machine_index];
            if (m.kind != .extractor) continue;
            const extractor = m.kind.extractor;
            if (std.mem.findScalar(catalog.ItemIndex, extractor.resources, resource) == null) continue;
            const base = try extractor.perMinute();
            try list.append(arena, .{
                .machine = .of(m),
                .site = extractor.site,
                .per_minute = base,
                .per_minute_by_purity = if (extractor.site == .water) null else .{
                    .impure = try base.mul(catalog.Purity.impure.multiplier()),
                    .normal = try base.mul(catalog.Purity.normal.multiplier()),
                    .pure = try base.mul(catalog.Purity.pure.multiplier()),
                },
                .map_per_minute = try map.capacity(extractor, resource),
            });
        }
        return list.items;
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

fn refs(comptime T: type, arena: Allocator, list: []const T, indexes: []const u16) Allocator.Error![]const Ref {
    const result = try arena.alloc(Ref, indexes.len);
    for (indexes, result) |index, *ref| ref.* = .of(list[index]);
    return result;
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
    var stdout: std.Io.Writer.Allocating = .init(arena);
    var stderr: std.Io.Writer.Allocating = .init(arena);
    const code = try run(.{ .arena = arena, .stdout = &stdout.writer, .stderr = &stderr.writer, .data = data }, args);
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

test "map positions read as the map writes them" {
    try testing.expectEqual(catalog.Position{ .x = -249899, .y = -190381, .z = 0 }, parsePoint("-249,899 / -190,381").?);
    try testing.expectEqual(catalog.Position{ .x = -249899, .y = 1000, .z = 0 }, parsePoint("-249899/1000").?);
    try testing.expectEqual(@as(?i32, 2), parseMapNumber("1.5"));
    try testing.expectEqual(@as(?i32, 999), parseMapNumber("999"));
    for ([_][]const u8{ "", "-", ",123", "1,23", "1234,567", "12,345,67", "1,,234", "x" }) |bad| {
        try testing.expectEqual(@as(?i32, null), parseMapNumber(bad));
    }
    var buffer: [32]u8 = undefined;
    try testing.expectEqualStrings("-249,899", try std.mem.print(&buffer, "{f}", .{MapNumber{ .value = -249899 }}));
    try testing.expectEqualStrings("0", try std.mem.print(&buffer, "{f}", .{MapNumber{ .value = 0 }}));
    try testing.expectEqualStrings("999", try std.mem.print(&buffer, "{f}", .{MapNumber{ .value = 999 }}));
    try testing.expectEqualStrings("-2,147,483,648", try std.mem.print(&buffer, "{f}", .{MapNumber{ .value = std.math.minInt(i32) }}));
}

test "property: a map number prints as the map does and parses back" {
    var prng: std.Random.DefaultPrng = .init(0x3A9_9E7);
    const random = prng.random();
    var buffer: [32]u8 = undefined;
    for (0..5000) |_| {
        const value = random.int(i32);
        const text = try std.mem.print(&buffer, "{f}", .{MapNumber{ .value = value }});
        try testing.expectEqual(@as(?i32, value), parseMapNumber(text));
    }
}

test "help lists every command and flag in the spec table" {
    for (specs) |spec| try testing.expect(std.mem.find(u8, help_text, spec.usage) != null);
    for (std.enums.values(Flag)) |flag| try testing.expect(std.mem.find(u8, help_text, flag.name()) != null);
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
        for (specs, commands) |spec, command| {
            try testing.expectEqualStrings(@tagName(spec.command), command.object.get("name").?.string);
            try testing.expectEqual(spec.flags.len, command.object.get("flags").?.array.items.len);
        }
        const flags = parsed.object.get("flags").?.array.items;
        try testing.expectEqual(std.enums.values(Flag).len, flags.len);
    }
    // Help's flag lines name the commands that take a flag, unless all do.
    try testing.expect(std.mem.find(u8, help_text, "  --json                     Print JSON") != null);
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
    const none = try runForTest(a, &.{"plan"});
    try testing.expectEqualStrings("fac: unknown command 'plan'\nRun 'fac help' for usage.\n", none.stderr);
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
        "nodes",       "--near",    "0 / 0",      "1,2 / 3",    "--within",    "50",       "--resource",
    };
    for (0..2000) |_| {
        _ = arena.reset(.retain_capacity);
        var args: [5][:0]const u8 = undefined;
        const len = random.uintAtMost(usize, args.len);
        for (args[0..len]) |*arg| arg.* = words[random.uintLessThan(usize, words.len)];
        const result = try runForTest(arena.allocator(), args[0..len]);
        try testing.expect(result.code <= exit_usage);
        // A command either answers or explains: never silence on failure.
        if (result.code != exit_ok) try testing.expect(result.stderr.len > 0);
        // Asked for JSON, a failure is exactly one JSON object on stderr.
        const json = for (args[0..len]) |arg| {
            if (std.mem.eql(u8, arg, "--json")) break true;
        } else false;
        if (json and result.code != exit_ok) {
            try testing.expectEqualStrings("", result.stdout);
            const failure = try std.json.parseFromSliceLeaky(Failure, arena.allocator(), result.stderr, .{});
            try testing.expectEqual(result.code, failure.exit_code);
        }
    }
}
