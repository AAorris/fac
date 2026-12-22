//! The state log's text format: one event per line, a keyword and
//! its value, such as `tier 3`, `power 300`, `origin -249,899 / -190,381`,
//! `claim BP_ResourceNode555`, `unlock Recipe_Alternate_PureIronIngot_C`,
//! `built Desc_IronPlateReinforced_C 5; power 44; nodes BP_ResourceNode462`,
//! `commit`, which reads as `built` does,
//! `pack anneal; of Desc_IronPlateReinforced_C 5; origin -104,000 / -203,000`,
//! or `undo`. Blank lines and lines
//! starting with `#` are skipped, so the file is easy to read and edit by
//! hand. Claims and unlocks name exact ids
//! and keys, which fac writes after resolving the player's loose names, so
//! a log replays the same everywhere.
//!
//! fac writes UTF-8. A log may also be saved by Windows tools as UTF-8 with
//! a byte order mark, or as UTF-16 with one, which is what PowerShell 5's
//! `>` and `Out-File` write. fac reads all of them, and appends to a log in
//! the encoding it already has (`Encoding`).
//!
//! The file is the player's, so `decode` treats it as outside bytes: it is
//! bounded, and every problem comes back as an error with its line
//! (ROADMAP.md Q1.2).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Rational = @import("../core/rational.zig").Rational;
const state = @import("state.zig");
const map_point = @import("../core/map_point.zig");
const Event = state.Event;
const Kind = state.Kind;
const World = state.World;

/// The largest log `decode` reads: tens of thousands of events.
pub const max_bytes = 1024 * 1024;
/// Why a log over `max_bytes` is refused.
pub const too_large = std.fmt.comptimePrint("the log is larger than {d} bytes", .{max_bytes});

pub const DecodeError = Allocator.Error || error{InvalidLog};

/// Where and why a log was refused.
pub const Diagnostic = struct {
    /// 1-based; 0 when the problem is the whole file.
    line: usize = 0,
    detail: []const u8 = "",
};

/// Reads every event in `bytes`. Events and the diagnostic's detail are
/// allocated with `arena`.
pub fn decode(arena: Allocator, bytes: []const u8, world: World, diagnostic: *Diagnostic) DecodeError![]const Event {
    if (bytes.len > max_bytes) {
        diagnostic.* = .{ .detail = too_large };
        return error.InvalidLog;
    }
    var events: std.ArrayList(Event) = .empty;
    // UTF-32 LE's mark starts with UTF-16 LE's; name it rather than misread it.
    if (std.mem.startsWith(u8, bytes, "\xFF\xFE\x00\x00")) {
        diagnostic.* = .{ .detail = "the log is UTF-32; save it as UTF-8 or UTF-16" };
        return error.InvalidLog;
    }
    const encoding: Encoding = .of(bytes);
    const body = bytes[encoding.bom().len..];
    const text = switch (encoding) {
        .utf8, .utf8_bom => body,
        .utf16le => try utf16ToUtf8(arena, body, .little),
        .utf16be => try utf16ToUtf8(arena, body, .big),
    };
    const text_name = switch (encoding) {
        .utf8, .utf8_bom => "UTF-8",
        .utf16le, .utf16be => "UTF-16",
    };
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    var draws: state.Draws = .{};
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const event = decodeLine(arena, line, text_name, world, &diagnostic.detail) catch |err| {
            diagnostic.line = number;
            return err;
        };
        switch (event) {
            .built, .commit => |logged| draws.add(logged.power) catch {
                diagnostic.line = number;
                return refuse(arena, &diagnostic.detail, "{t}: power {f} and the built and committed lines before it add past what fac computes exactly; write it as a decimal of at most 6 places, rounded up", .{ event, logged.power.exact() });
            },
            else => {},
        }
        try events.append(arena, event);
    }
    return events.items;
}

/// How a log's file holds its text, told by its byte order mark. A file
/// with no mark is UTF-8.
pub const Encoding = enum {
    utf8,
    utf8_bom,
    utf16le,
    utf16be,

    pub fn of(bytes: []const u8) Encoding {
        for ([_]Encoding{ .utf8_bom, .utf16le, .utf16be }) |encoding| {
            if (std.mem.startsWith(u8, bytes, encoding.bom())) return encoding;
        }
        return .utf8;
    }

    /// The byte order mark a file in this encoding starts with.
    pub fn bom(encoding: Encoding) []const u8 {
        return switch (encoding) {
            .utf8 => "",
            .utf8_bom => "\xEF\xBB\xBF",
            .utf16le => "\xFF\xFE",
            .utf16be => "\xFE\xFF",
        };
    }

    /// `text`, which fac wrote and so is UTF-8, as this encoding holds it,
    /// without a byte order mark: what to append to a log in this encoding.
    pub fn encode(encoding: Encoding, arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
        const endian: std.builtin.Endian = switch (encoding) {
            .utf8, .utf8_bom => return text,
            .utf16le => .little,
            .utf16be => .big,
        };
        const units = std.unicode.utf8ToUtf16LeAlloc(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => unreachable, // fac writes events as UTF-8
        };
        const bytes = try arena.alloc(u8, units.len * 2);
        for (units, 0..) |unit, at| {
            std.mem.writeInt(u16, bytes[at * 2 ..][0..2], std.mem.littleToNative(u16, unit), endian);
        }
        return bytes;
    }

    /// Whether `bytes`, a log in this encoding, has text that does not end
    /// with a newline, so the next event needs one before it.
    pub fn needsNewline(encoding: Encoding, bytes: []const u8) bool {
        const body = if (std.mem.startsWith(u8, bytes, encoding.bom())) bytes[encoding.bom().len..] else bytes;
        const newline: []const u8 = switch (encoding) {
            .utf8, .utf8_bom => "\n",
            .utf16le => "\n\x00",
            .utf16be => "\x00\n",
        };
        return body.len > 0 and !std.mem.endsWith(u8, body, newline);
    }
};

/// UTF-16 `body`, after its byte order mark, as UTF-8. A unit that is not
/// UTF-16, a lone surrogate or an odd last byte, becomes the byte 0xFF,
/// which is never UTF-8: a comment may hold it, as a UTF-8 log's comment
/// may hold bad bytes, and an event line holding it is refused with its line.
fn utf16ToUtf8(arena: Allocator, body: []const u8, endian: std.builtin.Endian) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = try .initCapacity(arena, body.len / 2 + 1);
    var at: usize = 0;
    while (at + 2 <= body.len) : (at += 2) {
        const unit = std.mem.readInt(u16, body[at..][0..2], endian);
        const code_point: ?u21 = switch (unit) {
            0xD800...0xDBFF => pair: {
                if (at + 4 > body.len) break :pair null;
                const low = std.mem.readInt(u16, body[at + 2 ..][0..2], endian);
                if (low < 0xDC00 or low > 0xDFFF) break :pair null;
                at += 2;
                break :pair 0x10000 + (@as(u21, unit - 0xD800) << 10) + (low - 0xDC00);
            },
            0xDC00...0xDFFF => null,
            else => unit,
        };
        if (code_point) |point| {
            var encoded: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(point, &encoded) catch unreachable; // surrogates never reach here
            try text.appendSlice(arena, encoded[0..len]);
        } else try text.append(arena, 0xFF);
    }
    if (at < body.len) try text.append(arena, 0xFF);
    return text.items;
}

/// One event from a trimmed, non-empty line. On error.InvalidLog,
/// `detail` says why.
fn decodeLine(arena: Allocator, line: []const u8, text_name: []const u8, world: World, detail: *[]const u8) DecodeError!Event {
    if (!std.unicode.utf8ValidateSlice(line)) return refuse(arena, detail, "the line is not {s} text", .{text_name});
    const space = std.mem.findAny(u8, line, " \t") orelse line.len;
    const keyword = line[0..space];
    const value = std.mem.trim(u8, line[space..], " \t");
    const kind = std.meta.stringToEnum(Kind, keyword) orelse
        return refuse(arena, detail, "unknown event '{f}'; events are {s}", .{ shown(keyword), keywords });
    switch (kind) {
        .undo => {
            if (value.len > 0) return refuse(arena, detail, "undo takes no value, but got '{f}'", .{shown(value)});
            return .undo;
        },
        .claim => {
            const node = world.nodeById(value) orelse
                return refuse(arena, detail, "claim '{f}' is not the id of a map node", .{shown(value)});
            return .{ .claim = node };
        },
        .built => return .{ .built = try decodeBuilt(arena, value, world, detail, "built") },
        .commit => {
            const commit = try decodeBuilt(arena, value, world, detail, "commit");
            if (commit.steps == null) return refuse(arena, detail, "commit needs the steps of its plan: 'steps <steps>', or none", .{});
            if (commit.parts.len > 0) return refuse(arena, detail, "commit takes no part: a commit is the rest of its plan", .{});
            return .{ .commit = commit };
        },
        .free => return .{ .free = try decodeFree(arena, value, world, detail) },
        .pack => return .{ .pack = try decodeRepack(arena, value, world, detail) },
        .rail => return .{ .rail = try decodeRail(arena, value, world, detail, null) },
        .unlock => {
            const recipe = world.recipeByKey(value) orelse
                return refuse(arena, detail, "unlock '{f}' is not the key of a recipe", .{shown(value)});
            if (!world.recipes[recipe].alternate)
                return refuse(arena, detail, "unlock '{s}' is not an alternate recipe", .{world.recipes[recipe].key});
            return .{ .unlock = recipe };
        },
        else => return state.parseValue(kind, value) orelse
            return refuse(arena, detail, "{t} '{f}' is not {s}", .{ kind, shown(value), state.expected(kind) }),
    }
}

/// A built line's value: its goals, each an item key and its rate, then
/// named sections in any order: `power <MW>`, which every line has; when
/// its extractors stand on any, `nodes <id> ...`; since parts, `steps`,
/// each `<recipe key> <machines> at <clock>%`, comma-separated, or
/// `none`; for a line of some parts only, `part <id> ...` and `makes
/// <item key> <amount> ...`; and since places, when the state set one,
/// `origin <x> / <y>`, where it was planned.
fn decodeBuilt(arena: Allocator, value: []const u8, world: World, detail: *[]const u8, label: []const u8) DecodeError!state.Built {
    var parts = std.mem.splitScalar(u8, value, ';');
    const goals = try decodeGoals(arena, parts.first(), world, detail, label, .rate);
    if (goals.len == 0) return refuse(arena, detail, "{s} needs what it makes, each an item key and its rate: {s}", .{ label, built_example });
    var power: ?Rational = null;
    var nodes: ?[]const state.NodeIndex = null;
    var ids: ?[]const []const u8 = null;
    var makes: ?[]const state.Goal = null;
    var steps: ?[]const state.BuiltStep = null;
    var origin: ?map_point.MapPoint = null;
    var takes: std.ArrayList(state.Free) = .empty;
    var choices: state.Choices = .{};
    var picked = false;
    var passed = false;
    var imported = false;
    while (parts.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t");
        const space = std.mem.findAny(u8, part, " \t") orelse part.len;
        const name = part[0..space];
        const rest = std.mem.trim(u8, part[space..], " \t");
        if (std.mem.eql(u8, name, "power")) {
            if (power != null) return refuse(arena, detail, "{s}: power is given twice", .{label});
            power = state.parseDraw(rest) orelse
                return refuse(arena, detail, "{s}: power '{f}' is not {s}", .{ label, shown(rest), draw_expected });
        } else if (std.mem.eql(u8, name, "nodes")) {
            if (nodes != null) return refuse(arena, detail, "{s}: nodes are given twice", .{label});
            var list: std.ArrayList(state.NodeIndex) = .empty;
            var words = std.mem.tokenizeAny(u8, rest, " \t");
            while (words.next()) |id| {
                try list.append(arena, world.nodeById(id) orelse
                    return refuse(arena, detail, "{s}: node '{f}' is not the id of a map node", .{ label, shown(id) }));
            }
            if (list.items.len == 0) return refuse(arena, detail, "{s}: nodes needs at least one node id", .{label});
            nodes = list.items;
        } else if (std.mem.eql(u8, name, "part")) {
            if (ids != null) return refuse(arena, detail, "{s}: part is given twice", .{label});
            var list: std.ArrayList([]const u8) = .empty;
            var words = std.mem.tokenizeAny(u8, rest, " \t");
            while (words.next()) |id| {
                if (!state.isPartId(id)) return refuse(arena, detail, "{s}: part '{f}' is not a part id, such as iron-plate", .{ label, shown(id) });
                try list.append(arena, id);
            }
            if (list.items.len == 0) return refuse(arena, detail, "{s}: part needs at least one part id", .{label});
            ids = list.items;
        } else if (std.mem.eql(u8, name, "makes")) {
            if (makes != null) return refuse(arena, detail, "{s}: makes is given twice", .{label});
            makes = try decodeGoals(arena, rest, world, detail, try std.fmt.allocPrint(arena, "{s}: makes", .{label}), .amount);
            if (makes.?.len == 0) return refuse(arena, detail, "{s}: makes needs an item key and its amount per minute", .{label});
        } else if (std.mem.eql(u8, name, "steps")) {
            if (steps != null) return refuse(arena, detail, "{s}: steps are given twice", .{label});
            steps = try decodeSteps(arena, rest, world, detail, label);
        } else if (std.mem.eql(u8, name, "origin")) {
            if (origin != null) return refuse(arena, detail, "{s}: origin is given twice", .{label});
            origin = map_point.MapPoint.parse(rest) orelse
                return refuse(arena, detail, "{s}: origin '{f}' is not a map position as the map shows it, such as -249,899 / -190,381", .{ label, shown(rest) });
        } else if (std.mem.eql(u8, name, "takes")) {
            const taken = try decodeTakes(arena, rest, world, detail, label);
            for (takes.items) |earlier| if (earlier.sameFactory(taken))
                return refuse(arena, detail, "{s}: takes names a factory twice; name it once, with all it takes from it", .{label});
            try takes.append(arena, taken);
        } else if (std.mem.eql(u8, name, "byproduct")) {
            if (picked) return refuse(arena, detail, "{s}: byproduct is given twice; give each item once, joined by commas", .{label});
            picked = true;
            var list: std.ArrayList(state.Pick) = .empty;
            var entries = std.mem.splitScalar(u8, rest, ',');
            while (entries.next()) |entry_raw| {
                const entry = std.mem.trim(u8, entry_raw, " \t");
                var words = std.mem.tokenizeAny(u8, entry, " \t");
                const key = words.next() orelse return refuse(arena, detail, "{s}: byproduct needs an item key and its picks, such as Desc_Water_C recycle+sink", .{label});
                const item = world.itemByKey(key) orelse return refuse(arena, detail, "{s}: byproduct '{f}' is not the key of an item", .{ label, shown(key) });
                const spec = words.next() orelse "";
                const handling = state.Handling.parse(spec) orelse
                    return refuse(arena, detail, "{s}: byproduct {s}: '{f}' is not one or more of recycle, export, store and sink joined by +", .{ label, key, shown(spec) });
                if (words.next() != null) return refuse(arena, detail, "{s}: byproduct {s}: give its picks joined by +, then a comma before the next item", .{ label, key });
                if (list.items.len > 0 and list.items[list.items.len - 1].item >= item) return refuse(arena, detail, "{s}: byproduct: list each item once, in key order", .{label});
                try list.append(arena, .{ .item = item, .handling = handling });
            }
            choices.picks = list.items;
        } else if (std.mem.eql(u8, name, "pass")) {
            if (passed) return refuse(arena, detail, "{s}: pass is given twice", .{label});
            passed = true;
            var list: std.ArrayList(@FieldType(state.Pick, "item")) = .empty;
            var words = std.mem.tokenizeAny(u8, rest, " \t");
            while (words.next()) |key| {
                const item = world.itemByKey(key) orelse return refuse(arena, detail, "{s}: pass '{f}' is not the key of an item", .{ label, shown(key) });
                if (list.items.len > 0 and list.items[list.items.len - 1] >= item) return refuse(arena, detail, "{s}: pass: list each item once, in key order", .{label});
                try list.append(arena, item);
            }
            if (list.items.len == 0) return refuse(arena, detail, "{s}: pass needs at least one item key", .{label});
            choices.passed = list.items;
        } else if (std.mem.eql(u8, name, "import")) {
            if (imported) return refuse(arena, detail, "{s}: import is given twice", .{label});
            imported = true;
            var list: std.ArrayList(@FieldType(state.Pick, "item")) = .empty;
            var words = std.mem.tokenizeAny(u8, rest, " \t");
            while (words.next()) |key| {
                const item = world.itemByKey(key) orelse return refuse(arena, detail, "{s}: import '{f}' is not the key of an item", .{ label, shown(key) });
                if (list.items.len > 0 and list.items[list.items.len - 1] >= item) return refuse(arena, detail, "{s}: import: list each item once, in key order", .{label});
                try list.append(arena, item);
            }
            if (list.items.len == 0) return refuse(arena, detail, "{s}: import needs at least one item key", .{label});
            choices.imported = list.items;
        } else if (std.mem.eql(u8, name, "toward")) {
            if (choices.toward != null) return refuse(arena, detail, "{s}: toward is given twice", .{label});
            choices.toward = map_point.MapPoint.parse(rest) orelse
                return refuse(arena, detail, "{s}: toward '{f}' is not a map position as the map shows it, such as -249,899 / -190,381", .{ label, shown(rest) });
        } else if (std.mem.eql(u8, name, "in") or std.mem.eql(u8, name, "out")) {
            const side = if (name[0] == 'i') &choices.in else &choices.out;
            if (side.* != null) return refuse(arena, detail, "{s}: {s} is given twice", .{ label, name });
            side.* = std.meta.stringToEnum(state.Side, rest) orelse
                return refuse(arena, detail, "{s}: {s} '{f}' is not north, east, south, or west", .{ label, name, shown(rest) });
        } else if (std.mem.eql(u8, name, "pack")) {
            if (choices.pack != null) return refuse(arena, detail, "{s}: pack is given twice", .{label});
            choices.pack = std.meta.stringToEnum(state.Packing, rest) orelse
                return refuse(arena, detail, "{s}: pack '{f}' is not columns, spine, anneal, or spring", .{ label, shown(rest) });
        } else return refuse(arena, detail, "{s}: '{f}' is not 'power <MW>', 'nodes <ids>', 'steps <steps>', 'part <ids>', 'makes <items>', 'origin <x> / <y>', 'toward <x> / <y>', 'takes <items>', 'byproduct <items>', 'pass <items>', 'import <items>', 'in <side>', 'out <side>', or 'pack <packing>': {s}", .{ label, shown(part), built_example });
    }
    if ((ids == null) != (makes == null)) return refuse(arena, detail, "{s}: part and makes go together: the parts, and what they make", .{label});
    if (ids != null and steps == null) return refuse(arena, detail, "{s}: part needs the steps built", .{label});
    if (takes.items.len > 0 and steps == null) return refuse(arena, detail, "{s}: takes needs the steps built", .{label});
    if (choices.toward != null and origin == null) return refuse(arena, detail, "{s}: toward needs the origin its line runs from", .{label});
    return .{
        .goals = goals,
        .origin = origin,
        .power = power orelse return refuse(arena, detail, "{s} needs the power it draws: {s}", .{ label, built_example }),
        .nodes = nodes orelse &.{},
        .parts = ids orelse &.{},
        .makes = makes,
        .steps = steps,
        .takes = takes.items,
        .choices = choices,
    };
}

/// A pack's value: the packing; then `of` and the goals of the factory it
/// lays out; then, when that factory was planned at a place, `origin` and
/// the place.
fn decodeRepack(arena: Allocator, value: []const u8, world: World, detail: *[]const u8) DecodeError!state.Repack {
    var sections = std.mem.splitScalar(u8, value, ';');
    const first = std.mem.trim(u8, sections.first(), " \t");
    const packing = std.meta.stringToEnum(state.Packing, first) orelse
        return refuse(arena, detail, "pack '{f}' is not columns, spine, anneal, or spring: {s}", .{ shown(first), pack_example });
    var of: ?[]const state.Goal = null;
    var at: ?map_point.MapPoint = null;
    while (sections.next()) |raw| {
        const section = std.mem.trim(u8, raw, " \t");
        const space = std.mem.findAny(u8, section, " \t") orelse section.len;
        const name = section[0..space];
        const rest = std.mem.trim(u8, section[space..], " \t");
        if (std.mem.eql(u8, name, "of")) {
            if (of != null) return refuse(arena, detail, "pack: of is given twice", .{});
            of = try decodeGoals(arena, rest, world, detail, "pack: of", .rate);
            if (of.?.len == 0) return refuse(arena, detail, "pack: of needs the goals of a factory: {s}", .{pack_example});
        } else if (std.mem.eql(u8, name, "origin")) {
            if (at != null) return refuse(arena, detail, "pack: origin is given twice", .{});
            at = map_point.MapPoint.parse(rest) orelse
                return refuse(arena, detail, "pack: origin '{f}' is not a map position as the map shows it, such as -249,899 / -190,381", .{shown(rest)});
        } else return refuse(arena, detail, "pack: '{f}' is not 'of <goals>' or 'origin <x> / <y>': {s}", .{ shown(section), pack_example });
    }
    return .{ .packing = packing, .of = of orelse return refuse(arena, detail, "pack needs the factory it lays out: {s}", .{pack_example}), .at = at };
}

/// A rail's value: the line's number; then, parts split by `;`, each stop
/// as `stop` and the goals of its factory, with `at` and its place when it
/// was planned at one, `trains <n>`, `via <leg> <x> / <y>`, and `car <car>
/// at <stop> load|unload <item key>`. With no stops, the line taken off,
/// and nothing else. Where `numbered` is given, a stop may be a bare
/// number from 1, the factory of that number in it (`fac state rail`).
pub fn decodeRail(arena: Allocator, value: []const u8, world: World, detail: *[]const u8, numbered: ?[]const state.FactoryRef) DecodeError!state.Rail {
    var sections = std.mem.splitScalar(u8, value, ';');
    const first = std.mem.trim(u8, sections.first(), " \t");
    const number = std.fmt.parseInt(u32, first, 10) catch 0;
    if (number == 0 or first.len > 6 or first[0] == '+') return refuse(arena, detail, "rail '{f}' is not a line's number from 1: {s}", .{ shown(first), rail_example });
    var rail: state.Rail = .{ .number = number };
    var stops: std.ArrayList(state.FactoryRef) = .empty;
    var via: std.ArrayList(state.Rail.Via) = .empty;
    var cars: std.ArrayList(state.Rail.CarJob) = .empty;
    var trains_given = false;
    while (sections.next()) |raw| {
        const section = std.mem.trim(u8, raw, " \t");
        const space = std.mem.findAny(u8, section, " \t") orelse section.len;
        const name = section[0..space];
        const rest = std.mem.trim(u8, section[space..], " \t");
        if (std.mem.eql(u8, name, "stop")) {
            if (numbered) |factories| if (std.fmt.parseInt(u32, rest, 10)) |n| {
                if (n == 0 or n > factories.len) return refuse(arena, detail, "rail {d}: stop {d} is not a factory's number in 'fac world', 1 to {d}", .{ number, n, factories.len });
                try stops.append(arena, factories[n - 1]);
                continue;
            } else |_| {};
            const place_at = std.mem.find(u8, rest, " at ");
            const goals = try decodeGoals(arena, rest[0 .. place_at orelse rest.len], world, detail, try std.fmt.allocPrint(arena, "rail {d}: stop", .{number}), .rate);
            if (goals.len == 0) return refuse(arena, detail, "rail {d}: stop needs the goals of a factory: {s}", .{ number, rail_example });
            const at: ?map_point.MapPoint = if (place_at) |where| blk: {
                const place = std.mem.trim(u8, rest[where + " at ".len ..], " \t");
                break :blk map_point.MapPoint.parse(place) orelse
                    return refuse(arena, detail, "rail {d}: stop at '{f}' is not a map position as the map shows it, such as -249,899 / -190,381", .{ number, shown(place) });
            } else null;
            try stops.append(arena, .{ .origin = at, .goals = goals });
        } else if (std.mem.eql(u8, name, "trains")) {
            if (trains_given) return refuse(arena, detail, "rail {d}: trains is given twice", .{number});
            trains_given = true;
            const n = std.fmt.parseInt(u8, rest, 10) catch 0;
            if (n == 0 or n > state.max_trains or rest[0] == '+') return refuse(arena, detail, "rail {d}: trains '{f}' is not a number of trains from 1 to {d}", .{ number, shown(rest), state.max_trains });
            rail.trains = n;
        } else if (std.mem.eql(u8, name, "via")) {
            const gap = std.mem.findAny(u8, rest, " \t") orelse rest.len;
            const leg = std.fmt.parseInt(u32, rest[0..gap], 10) catch 0;
            const place = std.mem.trim(u8, rest[gap..], " \t");
            const at = map_point.MapPoint.parse(place);
            if (leg == 0 or rest[0] == '+' or at == null) return refuse(arena, detail, "rail {d}: '{f}' is not 'via <leg> <x> / <y>', a leg from 1 and a map position: {s}", .{ number, shown(section), rail_example });
            for (via.items) |v| if (v.leg == leg) return refuse(arena, detail, "rail {d}: leg {d} has two vias", .{ number, leg });
            try via.append(arena, .{ .leg = leg, .at = at.? });
        } else if (std.mem.eql(u8, name, "car")) {
            var words = std.mem.tokenizeAny(u8, rest, " \t");
            const car_text = words.next() orelse "";
            const at_word = words.next() orelse "";
            const stop_text = words.next() orelse "";
            const job = words.next() orelse "";
            const key = words.next() orelse "";
            const car = std.fmt.parseInt(u8, car_text, 10) catch 0;
            const stop = std.fmt.parseInt(u32, stop_text, 10) catch 0;
            if (car == 0 or car > state.max_cars or stop == 0 or !std.mem.eql(u8, at_word, "at") or words.next() != null or car_text[0] == '+' or stop_text[0] == '+')
                return refuse(arena, detail, "rail {d}: '{f}' is not 'car <car> at <stop> load|unload <item key>', a car from 1 to {d} and a stop of the line from 1: {s}", .{ number, shown(section), state.max_cars, rail_example });
            const load = if (std.mem.eql(u8, job, "load")) true else if (std.mem.eql(u8, job, "unload")) false else return refuse(arena, detail, "rail {d}: car {d} at {d}: '{f}' is not load or unload", .{ number, car, stop, shown(job) });
            const item = world.itemByKey(key) orelse return refuse(arena, detail, "rail {d}: car {d} at {d}: '{f}' is not the key of an item", .{ number, car, stop, shown(key) });
            try cars.append(arena, .{ .car = car, .stop = stop, .load = load, .item = item });
        } else return refuse(arena, detail, "rail {d}: '{f}' is not 'stop <goals> [at <x> / <y>]', 'trains <n>', 'via <leg> <x> / <y>', or 'car <car> at <stop> load|unload <item key>': {s}", .{ number, shown(section), rail_example });
    }
    if (stops.items.len == 0) {
        if (trains_given or via.items.len > 0 or cars.items.len > 0) return refuse(arena, detail, "rail {d} has no stops, so it takes the line off and takes nothing else", .{number});
        return rail;
    }
    if (stops.items.len < 2) return refuse(arena, detail, "rail {d} needs two stops or more, or none to take it off", .{number});
    const legs: usize = if (stops.items.len == 2) 1 else stops.items.len;
    for (via.items) |v| if (v.leg > legs) return refuse(arena, detail, "rail {d}: via {d}: the line has {d} leg{s}", .{ number, v.leg, legs, if (legs == 1) "" else "s" });
    for (cars.items) |c| if (c.stop > stops.items.len) return refuse(arena, detail, "rail {d}: car {d} at {d}: the line has {d} stops", .{ number, c.car, c.stop, stops.items.len });
    rail.stops = stops.items;
    rail.via = via.items;
    rail.cars = cars.items;
    return rail;
}

/// A free's value: what is freed, each an item key and its amount per
/// minute; then `from` and the goals of the factory it comes from; then,
/// when that factory was planned at a place, `origin` and the place.
fn decodeFree(arena: Allocator, value: []const u8, world: World, detail: *[]const u8) DecodeError!state.Free {
    var sections = std.mem.splitScalar(u8, value, ';');
    const items = try decodeGoals(arena, sections.first(), world, detail, "free", .amount);
    if (items.len == 0) return refuse(arena, detail, "free needs what it frees, each an item key and its amount: {s}", .{free_example});
    var from: ?[]const state.Goal = null;
    var at: ?map_point.MapPoint = null;
    while (sections.next()) |raw| {
        const section = std.mem.trim(u8, raw, " \t");
        const space = std.mem.findAny(u8, section, " \t") orelse section.len;
        const name = section[0..space];
        const rest = std.mem.trim(u8, section[space..], " \t");
        if (std.mem.eql(u8, name, "from")) {
            if (from != null) return refuse(arena, detail, "free: from is given twice", .{});
            from = try decodeGoals(arena, rest, world, detail, "free: from", .rate);
            if (from.?.len == 0) return refuse(arena, detail, "free: from needs the goals of a built factory: {s}", .{free_example});
        } else if (std.mem.eql(u8, name, "origin")) {
            if (at != null) return refuse(arena, detail, "free: origin is given twice", .{});
            at = map_point.MapPoint.parse(rest) orelse
                return refuse(arena, detail, "free: origin '{f}' is not a map position as the map shows it, such as -249,899 / -190,381", .{shown(rest)});
        } else return refuse(arena, detail, "free: '{f}' is not 'from <goals>' or 'origin <x> / <y>': {s}", .{ shown(section), free_example });
    }
    return .{ .items = items, .from = from orelse return refuse(arena, detail, "free needs what it frees, then where from: {s}", .{free_example}), .at = at };
}

/// A `takes` section of a built line or commit: what it takes, `from`
/// and the goals of the factory it comes from, and, when that factory was
/// planned at a place, `at` and the place.
fn decodeTakes(arena: Allocator, text: []const u8, world: World, detail: *[]const u8, label: []const u8) DecodeError!state.Free {
    const from_at = std.mem.find(u8, text, " from ") orelse
        return refuse(arena, detail, "{s}: takes needs what it takes, then the goals of the factory it comes from: {s}", .{ label, takes_example });
    const after = text[from_at + " from ".len ..];
    const place_at = std.mem.find(u8, after, " at ");
    const items = try decodeGoals(arena, text[0..from_at], world, detail, try std.fmt.allocPrint(arena, "{s}: takes", .{label}), .amount);
    const from = try decodeGoals(arena, after[0 .. place_at orelse after.len], world, detail, try std.fmt.allocPrint(arena, "{s}: takes from", .{label}), .rate);
    if (items.len == 0 or from.len == 0)
        return refuse(arena, detail, "{s}: takes needs what it takes, then the goals of the factory it comes from: {s}", .{ label, takes_example });
    const at: ?map_point.MapPoint = if (place_at) |where| blk: {
        const place = std.mem.trim(u8, after[where + " at ".len ..], " \t");
        break :blk map_point.MapPoint.parse(place) orelse
            return refuse(arena, detail, "{s}: takes at '{f}' is not a map position as the map shows it, such as -249,899 / -190,381", .{ label, shown(place) });
    } else null;
    return .{ .items = items, .from = from, .at = at };
}

/// Item keys, each with its rate: a goal's, as `fac plan` takes it, or an
/// amount, bounded only by its size. Each item once.
fn decodeGoals(arena: Allocator, text: []const u8, world: World, detail: *[]const u8, label: []const u8, kind: enum { rate, amount }) DecodeError![]const state.Goal {
    var goals: std.ArrayList(state.Goal) = .empty;
    var words = std.mem.tokenizeAny(u8, text, " \t");
    while (words.next()) |key| {
        const item = world.itemByKey(key) orelse
            return refuse(arena, detail, "{s}: '{f}' is not the key of an item", .{ label, shown(key) });
        const rate_text = words.next() orelse
            return refuse(arena, detail, "{s}: {s} needs a rate per minute after it", .{ label, key });
        const rate = (if (kind == .rate) state.parseRate(rate_text) else state.parseAmount(rate_text)) orelse
            return refuse(arena, detail, "{s}: {s} at '{f}' is not a rate per minute above 0", .{ label, key, shown(rate_text) });
        for (goals.items) |goal| if (goal.item == item)
            return refuse(arena, detail, "{s}: {s} is named twice; name it once, at the sum of its rates", .{ label, key });
        try goals.append(arena, .{ .item = item, .per_minute = rate });
    }
    return goals.items;
}

/// A built line's steps: `none`, or each `<recipe key> <machines> at
/// <clock>%`, comma-separated.
fn decodeSteps(arena: Allocator, text: []const u8, world: World, detail: *[]const u8, label: []const u8) DecodeError![]const state.BuiltStep {
    if (std.mem.eql(u8, text, "none")) return &.{};
    var steps: std.ArrayList(state.BuiltStep) = .empty;
    var list = std.mem.splitScalar(u8, text, ',');
    while (list.next()) |raw| {
        const step = std.mem.trim(u8, raw, " \t");
        var words = std.mem.tokenizeAny(u8, step, " \t");
        const key = words.next() orelse
            return refuse(arena, detail, "{s}: steps needs each step as '<recipe key> <machines> at <clock>%', or none", .{label});
        const recipe = world.recipeByKey(key) orelse
            return refuse(arena, detail, "{s}: step '{f}' is not the key of a recipe", .{ label, shown(key) });
        const count_text = words.next() orelse "";
        const at = words.next() orelse "";
        const clock_text = words.next() orelse "";
        if (words.next() != null or !std.mem.eql(u8, at, "at") or !std.mem.endsWith(u8, clock_text, "%"))
            return refuse(arena, detail, "{s}: step '{f}' is not '<recipe key> <machines> at <clock>%'", .{ label, shown(step) });
        const machines = parseMachines(count_text) orelse
            return refuse(arena, detail, "{s}: step {s} has '{f}' machines, not a whole number from 1 to {d}", .{ label, key, shown(count_text), state.max_step_machines });
        const percent = state.parseAmount(clock_text[0 .. clock_text.len - 1]) orelse
            return refuse(arena, detail, "{s}: step {s} at '{f}' is not a clock above 0% and at most 100%", .{ label, key, shown(clock_text) });
        if (percent.order(.int(100)) == .gt)
            return refuse(arena, detail, "{s}: step {s} at '{f}' is not a clock above 0% and at most 100%", .{ label, key, shown(clock_text) });
        const clock = percent.div(.int(100)) catch
            return refuse(arena, detail, "{s}: step {s} at '{f}' is a clock finer than fac computes exactly", .{ label, key, shown(clock_text) });
        try steps.append(arena, .{ .recipe = recipe, .machines = machines, .clock = clock });
    }
    return steps.items;
}

fn parseMachines(text: []const u8) ?u32 {
    if (text.len == 0 or text.len > 7) return null;
    for (text) |char| if (char < '0' or char > '9') return null;
    const n = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (n >= 1 and n <= state.max_step_machines) n else null;
}

const built_example = "'built Desc_IronPlate_C 5; power 4; nodes BP_ResourceNode2'";
const pack_example = "'pack anneal; of Desc_IronPlate_C 5; origin -104,000 / -203,000'";
const free_example = "'free Desc_IronPlate_C 5; from Desc_IronPlate_C 5; origin -104,000 / -203,000'";
const rail_example = "'rail 1; stop Desc_IronPlate_C 30 at -47,000 / -128,000; stop Desc_IronPlateReinforced_C 5 at -28,000 / -146,000; car 1 at 1 load Desc_IronPlate_C; car 1 at 2 unload Desc_IronPlate_C'";
const takes_example = "'takes Desc_IronPlate_C 2 from Desc_IronPlate_C 5 at -104,000 / -203,000'";
const draw_expected = std.fmt.comptimePrint("a power in MW from 0 to {d}, as a decimal or a fraction such as 80/3", .{state.max_power_mw});

/// The keywords, for messages: "tier, power, ..., and undo".
const keywords = blk: {
    var text: []const u8 = "";
    const kinds = std.enums.values(Kind);
    for (kinds, 0..) |kind, index| {
        if (index > 0) text = text ++ if (index == kinds.len - 1) ", and " else ", ";
        text = text ++ @tagName(kind);
    }
    break :blk text;
};

fn refuse(arena: Allocator, detail: *[]const u8, comptime format: []const u8, args: anytype) DecodeError {
    detail.* = std.fmt.allocPrint(arena, format, args) catch return error.OutOfMemory;
    return error.InvalidLog;
}

/// Bytes from the log as a message shows them: printable ASCII as is,
/// anything else as `\xNN`, and at most 60 bytes, so no control byte from
/// the file reaches the terminal.
fn shown(bytes: []const u8) Shown {
    return .{ .bytes = bytes };
}

const Shown = struct {
    bytes: []const u8,

    const max = 60;

    pub fn format(s: Shown, writer: *Writer) Writer.Error!void {
        for (s.bytes[0..@min(s.bytes.len, max)]) |byte| {
            if (byte >= 0x20 and byte < 0x7F) {
                try writer.writeByte(byte);
            } else {
                try writer.print("\\x{X:0>2}", .{byte});
            }
        }
        if (s.bytes.len > max) try writer.writeAll("...");
    }
};

/// Writes `event` as its log line, without the newline. `decode` reads it
/// back as the same event.
pub fn writeEvent(writer: *Writer, event: Event, world: World) Writer.Error!void {
    try writer.writeAll(@tagName(event));
    switch (event) {
        .tier, .belt, .pipe => |n| try writer.print(" {d}", .{n}),
        .power => |mw| try writer.print(" {f}", .{mw}),
        .origin => |point| try writer.print(" {f}", .{point}),
        .radius => |cm| try writer.print(" {f}", .{map_point.cmToMeters(cm) catch unreachable}), // cm / 100 is in range
        .claim => |node| try writer.print(" {s}", .{world.nodes[node].id}),
        .unlock => |recipe| try writer.print(" {s}", .{world.recipes[recipe].key}),
        .built, .commit => |line| {
            for (line.goals) |goal| {
                try writer.print(" {s} ", .{world.items[goal.item].key});
                try writeRate(writer, goal.per_minute);
            }
            if (line.parts.len > 0) try writer.writeAll("; part");
            for (line.parts) |id| try writer.print(" {s}", .{id});
            if (line.makes) |makes| {
                try writer.writeAll("; makes");
                for (makes) |goal| {
                    try writer.print(" {s} ", .{world.items[goal.item].key});
                    try writeRate(writer, goal.per_minute);
                }
            }
            if (line.steps) |steps| {
                try writer.writeAll("; steps");
                if (steps.len == 0) try writer.writeAll(" none");
                for (steps, 0..) |step, index| {
                    try writer.print("{s} {s} {d} at ", .{ if (index > 0) "," else "", world.recipes[step.recipe].key, step.machines });
                    try writeRate(writer, step.clock.mul(.int(100)) catch unreachable); // a step's percent fits (`state.BuiltStep`)
                    try writer.writeByte('%');
                }
            }
            for (line.takes) |taken| {
                try writer.writeAll("; takes");
                for (taken.items) |goal| {
                    try writer.print(" {s} ", .{world.items[goal.item].key});
                    try writeRate(writer, goal.per_minute);
                }
                try writer.writeAll(" from");
                for (taken.from) |goal| {
                    try writer.print(" {s} ", .{world.items[goal.item].key});
                    try writeRate(writer, goal.per_minute);
                }
                if (taken.at) |point| try writer.print(" at {f}", .{point});
            }
            try writer.writeAll("; power ");
            try writeRate(writer, line.power);
            if (line.nodes.len > 0) try writer.writeAll("; nodes");
            for (line.nodes) |node| try writer.print(" {s}", .{world.nodes[node].id});
            if (line.origin) |point| try writer.print("; origin {f}", .{point});
            if (line.choices.toward) |point| try writer.print("; toward {f}", .{point});
            if (line.choices.picks.len > 0) try writer.writeAll("; byproduct");
            for (line.choices.picks, 0..) |pick, index| {
                var buffer: [32]u8 = undefined;
                try writer.print("{s} {s} {s}", .{ if (index > 0) "," else "", world.items[pick.item].key, pick.handling.text(&buffer) });
            }
            if (line.choices.passed.len > 0) try writer.writeAll("; pass");
            for (line.choices.passed) |item| try writer.print(" {s}", .{world.items[item].key});
            if (line.choices.imported.len > 0) try writer.writeAll("; import");
            for (line.choices.imported) |item| try writer.print(" {s}", .{world.items[item].key});
            if (line.choices.in) |side| try writer.print("; in {t}", .{side});
            if (line.choices.out) |side| try writer.print("; out {t}", .{side});
            if (line.choices.pack) |packing| try writer.print("; pack {t}", .{packing});
        },
        .rail => |rail| {
            try writer.print(" {d}", .{rail.number});
            if (rail.stops.len == 0) return;
            if (rail.trains != 1) try writer.print("; trains {d}", .{rail.trains});
            for (rail.stops) |stop| {
                try writer.writeAll("; stop");
                for (stop.goals) |goal| {
                    try writer.print(" {s} ", .{world.items[goal.item].key});
                    try writeRate(writer, goal.per_minute);
                }
                if (stop.origin) |point| try writer.print(" at {f}", .{point});
            }
            for (rail.via) |v| try writer.print("; via {d} {f}", .{ v.leg, v.at });
            for (rail.cars) |c| try writer.print("; car {d} at {d} {s} {s}", .{ c.car, c.stop, if (c.load) "load" else "unload", world.items[c.item].key });
        },
        .pack => |repack| {
            try writer.print(" {t}; of", .{repack.packing});
            for (repack.of) |goal| {
                try writer.print(" {s} ", .{world.items[goal.item].key});
                try writeRate(writer, goal.per_minute);
            }
            if (repack.at) |point| try writer.print("; origin {f}", .{point});
        },
        .free => |freed| {
            for (freed.items) |goal| {
                try writer.print(" {s} ", .{world.items[goal.item].key});
                try writeRate(writer, goal.per_minute);
            }
            try writer.writeAll("; from");
            for (freed.from) |goal| {
                try writer.print(" {s} ", .{world.items[goal.item].key});
                try writeRate(writer, goal.per_minute);
            }
            if (freed.at) |point| try writer.print("; origin {f}", .{point});
        },
        .undo => {},
    }
}

/// A rate, amount, percent, or power as a decimal when it has at most 6
/// decimals (`2.5`), else as a fraction (`10/3`): exact either way, as
/// `state.parseRate`, `parseAmount`, and `parseDraw` read it.
fn writeRate(writer: *Writer, rate: Rational) Writer.Error!void {
    const decimal = if (rate.mul(.int(1_000_000))) |scaled| scaled.den == 1 else |_| false;
    if (decimal) try writer.print("{f}", .{rate}) else try writer.print("{f}", .{rate.exact()});
}

const testing = std.testing;
const test_world = state.test_world;

fn decodeForTest(arena: Allocator, bytes: []const u8) DecodeError![]const Event {
    var diagnostic: Diagnostic = .{};
    return decode(arena, bytes, test_world, &diagnostic);
}

fn expectRefused(bytes: []const u8, line: usize, detail: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostic: Diagnostic = .{};
    try testing.expectError(error.InvalidLog, decode(arena.allocator(), bytes, test_world, &diagnostic));
    try testing.expectEqual(line, diagnostic.line);
    try testing.expectEqualStrings(detail, diagnostic.detail);
}

test "a log reads one event per line, skipping blanks and comments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const events = try decodeForTest(arena.allocator(),
        \\# my save
        \\tier 3
        \\
        \\  power   300.5  
        \\belt 2
        \\pipe 1
        \\origin -249,899 / -190,381
        \\radius 500
        \\claim BP_ResourceNode2
        \\unlock Recipe_Alternate_PureIronIngot_C
        \\undo
    ++ "\r\ntier 4\r\n");
    try testing.expectEqualSlices(Event, &.{
        .{ .tier = 3 },
        .{ .power = try .init(601, 2) },
        .{ .belt = 2 },
        .{ .pipe = 1 },
        .{ .origin = .{ .x = -249899, .y = -190381 } },
        .{ .radius = 50000 },
        .{ .claim = 1 },
        .{ .unlock = 0 },
        .undo,
        .{ .tier = 4 },
    }, events);
    try testing.expectEqual(@as(usize, 0), (try decodeForTest(arena.allocator(), "")).len);
    try testing.expectEqualSlices(Event, &.{.{ .tier = 1 }}, try decodeForTest(arena.allocator(), "\xEF\xBB\xBFtier 1\n"));
}

/// `text` as a whole file in `encoding`: its byte order mark, then the text.
fn fileForTest(arena: Allocator, text: []const u8, encoding: Encoding) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ encoding.bom(), try encoding.encode(arena, text) });
}

test "a log saved as UTF-16, as PowerShell 5 saves it, reads as the same events" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `fac state tier 3 > fac.state` style output: CRLF, UTF-16 LE, a mark.
    const powershell = "\xFF\xFEt\x00i\x00e\x00r\x00 \x003\x00\r\x00\n\x00b\x00e\x00l\x00t\x00 \x002\x00\r\x00\n\x00";
    try testing.expectEqualSlices(Event, &.{ .{ .tier = 3 }, .{ .belt = 2 } }, try decodeForTest(a, powershell));
    try testing.expectEqual(Encoding.utf16le, Encoding.of(powershell));
    const text = "# caf\u{e9}, \u{1F3ED}\ntier 3\norigin -249,899 / -190,381\n";
    for (std.enums.values(Encoding)) |encoding| {
        const file = try fileForTest(a, text, encoding);
        try testing.expectEqual(encoding, Encoding.of(file));
        try testing.expectEqualSlices(Event, &.{ .{ .tier = 3 }, .{ .origin = .{ .x = -249899, .y = -190381 } } }, try decodeForTest(a, file));
    }
    // A mark alone is an empty log.
    try testing.expectEqual(@as(usize, 0), (try decodeForTest(a, "\xFF\xFE")).len);
    try testing.expectEqual(@as(usize, 0), (try decodeForTest(a, "\xFE\xFF")).len);
}

test "UTF-16 a log cannot decode is refused with its line" {
    // A low surrogate with no high one, on line 2.
    try expectRefused("\xFF\xFEt\x00i\x00e\x00r\x00 \x003\x00\n\x00\x00\xDC", 2, "the line is not UTF-16 text");
    // A high surrogate with no low one, big-endian, on line 1.
    try expectRefused("\xFE\xFF\xD8\x3D\x00a", 1, "the line is not UTF-16 text");
    try expectRefused("\xFF\xFEa\x00\x00\xD8", 1, "the line is not UTF-16 text");
    // An odd number of bytes: the file was cut partway through a character.
    try expectRefused("\xFF\xFEt\x00i\x00e\x00r\x00 \x003\x00\n\x00t", 2, "the line is not UTF-16 text");
    // UTF-32 LE starts with UTF-16 LE's mark; it is named, not misread.
    try expectRefused("\xFF\xFE\x00\x00t\x00\x00\x00", 0, "the log is UTF-32; save it as UTF-8 or UTF-16");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // A UTF-16 file that decodes is still a log: a bad event keeps its line.
    try expectRefused(try fileForTest(arena.allocator(), "tier 3\nteir 4\n", .utf16be), 2, "unknown event 'teir'; events are tier, power, belt, pipe, origin, radius, claim, unlock, commit, built, free, pack, rail, and undo");
    // A comment may hold a lone surrogate, as a UTF-8 comment may hold bad bytes.
    try testing.expectEqualSlices(Event, &.{.{ .tier = 3 }}, try decodeForTest(arena.allocator(), "\xFF\xFE#\x00\x00\xD8\n\x00t\x00i\x00e\x00r\x00 \x003\x00"));
    try testing.expectEqualSlices(Event, &.{.{ .tier = 3 }}, try decodeForTest(arena.allocator(), "#\xff\ntier 3"));
}

test "an appended event follows the log's encoding and its last newline" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (std.enums.values(Encoding)) |encoding| {
        try testing.expect(!encoding.needsNewline(""));
        try testing.expect(!encoding.needsNewline(encoding.bom()));
        try testing.expect(!encoding.needsNewline(try fileForTest(a, "tier 3\n", encoding)));
        try testing.expect(!encoding.needsNewline(try fileForTest(a, "tier 3\r\n", encoding)));
        const short = try fileForTest(a, "tier 3", encoding);
        try testing.expect(encoding.needsNewline(short));
        const grown = try std.mem.concat(a, u8, &.{ short, try encoding.encode(a, "\nbelt 2\n") });
        try testing.expectEqual(encoding, Encoding.of(grown));
        try testing.expectEqualSlices(Event, &.{ .{ .tier = 3 }, .{ .belt = 2 } }, try decodeForTest(a, grown));
    }
}

/// Events compared by value, a built line's lists item by item.
fn expectEvents(expected_events: []const Event, actual: []const Event) !void {
    try testing.expectEqual(expected_events.len, actual.len);
    for (expected_events, actual) |want, got| try testing.expect(want.eql(got));
}

test "a built line reads its goals, power, and nodes, and writes back the same" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const events = try decodeForTest(a,
        \\built Desc_IronPlate_C 5; power 44; nodes BP_ResourceNode2
        \\built  Desc_IronPlate_C 10/3  Desc_IronIngot_C 2.5 ;nodes BP_ResourceNode3 BP_FrackingSatellite1;  power 1.000001
        \\built Desc_IronIngot_C 1/7; power 0
    );
    try expectEvents(&.{
        .{ .built = state.test_built[0] },
        .{ .built = .{ .goals = state.test_built[1].goals, .power = state.test_built[1].power, .nodes = &.{ 2, 0 } } },
        .{ .built = state.test_built[2] },
    }, events);
    // fac writes one canonical form: goals, power, then nodes.
    var text: std.Io.Writer.Allocating = .init(a);
    try writeEvent(&text.writer, events[1], test_world);
    try testing.expectEqualStrings("built Desc_IronPlate_C 10/3 Desc_IronIngot_C 2.5; power 1.000001; nodes BP_ResourceNode3 BP_FrackingSatellite1", text.written());
    text.clearRetainingCapacity();
    try writeEvent(&text.writer, events[2], test_world);
    try testing.expectEqualStrings("built Desc_IronIngot_C 1/7; power 0", text.written());
}

test "a built line's power is exact: a fraction where it is no short decimal, and an old rounded decimal reads as written" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = state.test_built[6];
    var text: std.Io.Writer.Allocating = .init(a);
    try writeEvent(&text.writer, .{ .built = line }, test_world);
    try testing.expectEqualStrings("built Desc_IronPlate_C 5; part x; makes Desc_IronIngot_C 5; steps Recipe_IngotIron_C 3 at 800/9%; power 80/3", text.written());
    try expectEvents(&.{.{ .built = line }}, try decodeForTest(a, text.written()));
    // A line logged when power was rounded to 6 decimals.
    var old = line;
    old.power = try .init(26666667, 1000000);
    try expectEvents(&.{.{ .built = old }}, try decodeForTest(a, "built Desc_IronPlate_C 5; part x; makes Desc_IronIngot_C 5; steps Recipe_IngotIron_C 3 at 800/9%; power 26.666667"));
    // Powers whose sum, or the budget less it, would pass what fac
    // computes are refused with their line, not replayed into an overflow.
    try expectRefused("built Desc_IronPlate_C 5; power 1/7919\nbuilt Desc_IronPlate_C 5; power 1/7907\n", 2, "built: power 1/7907 and the built and committed lines before it add past what fac computes exactly; write it as a decimal of at most 6 places, rounded up");
}

test "a built line that does not read is refused with why" {
    const example = "'built Desc_IronPlate_C 5; power 4; nodes BP_ResourceNode2'";
    try expectRefused("built", 1, "built needs what it makes, each an item key and its rate: " ++ example);
    try expectRefused("built ; power 4", 1, "built needs what it makes, each an item key and its rate: " ++ example);
    try expectRefused("built Desc_IronPlate_C 5", 1, "built needs the power it draws: " ++ example);
    try expectRefused("built iron plate 5; power 4", 1, "built: 'iron' is not the key of an item");
    try expectRefused("built Desc_IronPlate_C; power 4", 1, "built: Desc_IronPlate_C needs a rate per minute after it");
    try expectRefused("built Desc_IronPlate_C 5 Desc_IronPlate_C 3; power 4", 1, "built: Desc_IronPlate_C is named twice; name it once, at the sum of its rates");
    try expectRefused("built Desc_IronPlate_C 0; power 4", 1, "built: Desc_IronPlate_C at '0' is not a rate per minute above 0");
    try expectRefused("built Desc_IronPlate_C 5; power -4", 1, "built: power '-4' is not a power in MW from 0 to 10000000, as a decimal or a fraction such as 80/3");
    try expectRefused("built Desc_IronPlate_C 5; power 80/0", 1, "built: power '80/0' is not a power in MW from 0 to 10000000, as a decimal or a fraction such as 80/3");
    try expectRefused("built Desc_IronPlate_C 5; power 30000001/3", 1, "built: power '30000001/3' is not a power in MW from 0 to 10000000, as a decimal or a fraction such as 80/3");
    try expectRefused("built Desc_IronPlate_C 5; power 4; power 5", 1, "built: power is given twice");
    try expectRefused("built Desc_IronPlate_C 5; power 4; nodes BP_ResourceNode9", 1, "built: node 'BP_ResourceNode9' is not the id of a map node");
    try expectRefused("built Desc_IronPlate_C 5; power 4; nodes", 1, "built: nodes needs at least one node id");
    try expectRefused("built Desc_IronPlate_C 5; power 4; nodes BP_ResourceNode2; nodes BP_ResourceNode3", 1, "built: nodes are given twice");
    try expectRefused("built Desc_IronPlate_C 5; power 4; claim BP_ResourceNode2", 1, "built: 'claim BP_ResourceNode2' is not 'power <MW>', 'nodes <ids>', 'steps <steps>', 'part <ids>', 'makes <items>', 'origin <x> / <y>', 'toward <x> / <y>', 'takes <items>', 'byproduct <items>', 'pass <items>', 'import <items>', 'in <side>', 'out <side>', or 'pack <packing>': " ++ example);
    try expectRefused("built Desc_IronPlate_C 5; power 4; origin 12", 1, "built: origin '12' is not a map position as the map shows it, such as -249,899 / -190,381");
    try expectRefused("built Desc_IronPlate_C 5; power 4; origin 0 / 0; origin 1 / 1", 1, "built: origin is given twice");
    // Steps, parts, and what they make.
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps", 1, "built: steps needs each step as '<recipe key> <machines> at <clock>%', or none");
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps Recipe_Plate_C 1 at 50%", 1, "built: step 'Recipe_Plate_C' is not the key of a recipe");
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps Recipe_IronPlate_C 1 50%", 1, "built: step 'Recipe_IronPlate_C 1 50%' is not '<recipe key> <machines> at <clock>%'");
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps Recipe_IronPlate_C 0 at 50%", 1, "built: step Recipe_IronPlate_C has '0' machines, not a whole number from 1 to 1000000");
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps Recipe_IronPlate_C 1 at 101%", 1, "built: step Recipe_IronPlate_C at '101%' is not a clock above 0% and at most 100%");
    // A percent fits, but the clock it divides down to would not.
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps Recipe_IronPlate_C 1 at 1/99999999999999999%", 1, "built: step Recipe_IronPlate_C at '1/99999999999999999%' is a clock finer than fac computes exactly");
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps Recipe_IronPlate_C 1 at 0%", 1, "built: step Recipe_IronPlate_C at '0%' is not a clock above 0% and at most 100%");
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps none; steps none", 1, "built: steps are given twice");
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps none; part iron-ingot", 1, "built: part and makes go together: the parts, and what they make");
    try expectRefused("built Desc_IronPlate_C 5; power 4; part iron-ingot; makes Desc_IronIngot_C 3", 1, "built: part needs the steps built");
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps none; part Iron_Ingot; makes Desc_IronIngot_C 3", 1, "built: part 'Iron_Ingot' is not a part id, such as iron-plate");
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps none; part; makes Desc_IronIngot_C 3", 1, "built: part needs at least one part id");
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps none; part a; makes", 1, "built: makes needs an item key and its amount per minute");
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps none; part a; makes Desc_IronIngot_C -3", 1, "built: makes: Desc_IronIngot_C at '-3' is not a rate per minute above 0");
}

test "a free reads what it frees and where from, writes back the same, and is refused with why" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const events = try decodeForTest(a,
        \\free Desc_IronPlate_C 5; from Desc_IronPlate_C 5
        \\free  Desc_IronIngot_C 7/3 ;from  Desc_IronPlate_C 10/3 Desc_IronIngot_C 2.5
        \\free Desc_IronIngot_C 2; origin -104000/-203000; from Desc_IronPlate_C 5
    );
    try expectEvents(&.{ .{ .free = state.test_free[0] }, .{ .free = state.test_free[1] }, .{ .free = state.test_free[2] } }, events);
    var text: std.Io.Writer.Allocating = .init(a);
    try writeEvent(&text.writer, events[1], test_world);
    try testing.expectEqualStrings("free Desc_IronIngot_C 7/3; from Desc_IronPlate_C 10/3 Desc_IronIngot_C 2.5", text.written());
    text.clearRetainingCapacity();
    try writeEvent(&text.writer, events[2], test_world);
    try testing.expectEqualStrings("free Desc_IronIngot_C 2; from Desc_IronPlate_C 5; origin -104,000 / -203,000", text.written());
    const example = "'free Desc_IronPlate_C 5; from Desc_IronPlate_C 5; origin -104,000 / -203,000'";
    try expectRefused("free Desc_IronPlate_C 5", 1, "free needs what it frees, then where from: " ++ example);
    try expectRefused("free ; from Desc_IronPlate_C 5", 1, "free needs what it frees, each an item key and its amount: " ++ example);
    try expectRefused("free Desc_IronPlate_C 5; of Desc_IronPlate_C 5", 1, "free: 'of Desc_IronPlate_C 5' is not 'from <goals>' or 'origin <x> / <y>': " ++ example);
    try expectRefused("free Desc_IronPlate_C 5; from", 1, "free: from needs the goals of a built factory: " ++ example);
    try expectRefused("free Desc_IronPlate_C 5; from Desc_IronPlate_C 5; from Desc_IronPlate_C 5", 1, "free: from is given twice");
    try expectRefused("free Desc_IronPlate_C 5; from Desc_IronPlate_C 5; origin 12", 1, "free: origin '12' is not a map position as the map shows it, such as -249,899 / -190,381");
    try expectRefused("free Desc_IronPlate_C 5; from Desc_IronPlate_C 5; origin 0 / 0; origin 0 / 0", 1, "free: origin is given twice");
    try expectRefused("free Desc_IronPlate_C 5; origin 0 / 0", 1, "free needs what it frees, then where from: " ++ example);
    try expectRefused("free Desc_IronPlate_C 0; from Desc_IronPlate_C 5", 1, "free: Desc_IronPlate_C at '0' is not a rate per minute above 0");
    try expectRefused("free Desc_IronPlate_C 5; from Desc_IronPlate_C 1/0", 1, "free: from: Desc_IronPlate_C at '1/0' is not a rate per minute above 0");
    // A line built on freed output says what it takes, and from where.
    for ([_]usize{ 9, 10 }) |index| {
        text.clearRetainingCapacity();
        try writeEvent(&text.writer, .{ .built = state.test_built[index] }, test_world);
        try expectEvents(&.{.{ .built = state.test_built[index] }}, try decodeForTest(a, text.written()));
    }
    text.clearRetainingCapacity();
    try writeEvent(&text.writer, .{ .built = state.test_built[9] }, test_world);
    try testing.expectEqualStrings("built Desc_IronPlate_C 5; steps Recipe_IronPlate_C 2 at 250/3%; takes Desc_IronIngot_C 7.5 from Desc_IronIngot_C 10; power 4", text.written());
    text.clearRetainingCapacity();
    try writeEvent(&text.writer, .{ .commit = state.test_built[10] }, test_world);
    try testing.expectEqualStrings("commit Desc_IronPlate_C 5; steps Recipe_IronPlate_C 2 at 250/3%; takes Desc_IronIngot_C 7.5 from Desc_IronIngot_C 10 at -104,000 / -203,000; power 4; origin 0 / 0", text.written());
    try expectEvents(&.{.{ .commit = state.test_built[10] }}, try decodeForTest(a, text.written()));
    const takes_needs = "built: takes needs what it takes, then the goals of the factory it comes from: " ++ takes_example;
    try expectRefused("built Desc_IronPlate_C 5; power 4; takes Desc_IronIngot_C 1 from Desc_IronIngot_C 1", 1, "built: takes needs the steps built");
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps none; takes", 1, takes_needs);
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps none; takes Desc_IronIngot_C 1", 1, takes_needs);
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps none; takes from Desc_IronIngot_C 1", 1, takes_needs);
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps none; takes Desc_IronIngot_C 1 from Desc_IronIngot_C 2 at 12", 1, "built: takes at '12' is not a map position as the map shows it, such as -249,899 / -190,381");
    try expectRefused("built Desc_IronPlate_C 5; power 4; steps none; takes Desc_IronIngot_C 1 from Desc_IronIngot_C 2; takes Desc_IronIngot_C 1 from Desc_IronIngot_C 2", 1, "built: takes names a factory twice; name it once, with all it takes from it");
    try expectRefused("commit Desc_IronPlate_C 5; power 4; steps none; takes Desc_IronIngot_C 1 from Desc_IronIngot_C 2 at 0 / 0; takes Desc_IronIngot_C 1 from Desc_IronIngot_C 2 at 0/0", 1, "commit: takes names a factory twice; name it once, with all it takes from it");
    // The same goals at two places are two factories: each its own section.
    const two = "built Desc_IronPlate_C 5; steps none; takes Desc_IronIngot_C 1 from Desc_IronIngot_C 2; takes Desc_IronIngot_C 1/3 from Desc_IronIngot_C 2 at 0 / 0; power 0";
    const read = try decodeForTest(a, two);
    try testing.expectEqual(@as(usize, 2), read[0].built.takes.len);
    text.clearRetainingCapacity();
    try writeEvent(&text.writer, read[0], test_world);
    try testing.expectEqualStrings(two, text.written());
}

test "a line logged before parts reads as it did: no steps, no parts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // abc40e4's format, as the player's logs hold it.
    const old = try decodeForTest(a, "built Desc_IronPlate_C 5; power 44; nodes BP_ResourceNode2");
    try testing.expectEqual(@as(?[]const state.BuiltStep, null), old[0].built.steps);
    try testing.expectEqual(@as(usize, 0), old[0].built.parts.len);
    try testing.expect(!old[0].built.feeds(null, old[0].built.goals));
    var text: std.Io.Writer.Allocating = .init(a);
    try writeEvent(&text.writer, old[0], test_world);
    try testing.expectEqualStrings("built Desc_IronPlate_C 5; power 44; nodes BP_ResourceNode2", text.written());
    // A part: its ids, what it makes, its steps with their clocks exactly.
    const part = try decodeForTest(a, "built Desc_IronPlate_C 5; part iron-ingot x2; makes Desc_IronIngot_C 10/3; steps Recipe_IngotIron_C 1 at 100/9999991%; power 3.5");
    try expectEvents(&.{.{ .built = state.test_built[4] }}, part);
    text.clearRetainingCapacity();
    try writeEvent(&text.writer, part[0], test_world);
    try testing.expectEqualStrings("built Desc_IronPlate_C 5; part iron-ingot x2; makes Desc_IronIngot_C 10/3; steps Recipe_IngotIron_C 1 at 100/9999991%; power 3.5", text.written());
    text.clearRetainingCapacity();
    try writeEvent(&text.writer, .{ .built = state.test_built[3] }, test_world);
    try testing.expectEqualStrings("built Desc_IronPlate_C 5; steps Recipe_IronPlate_C 2 at 250/3%, Recipe_IngotIron_C 1 at 100%; power 44; nodes BP_ResourceNode2", text.written());
    text.clearRetainingCapacity();
    try writeEvent(&text.writer, .{ .built = state.test_built[5] }, test_world);
    try testing.expectEqualStrings("built Desc_IronIngot_C 3; steps none; power 0; nodes BP_ResourceNode3", text.written());
}

test "a bad line is refused with its number and why" {
    try expectRefused("tier 3\nteir 4\n", 2, "unknown event 'teir'; events are tier, power, belt, pipe, origin, radius, claim, unlock, commit, built, free, pack, rail, and undo");
    try expectRefused("tier 12", 1, "tier '12' is not a tier from 0 to 9");
    try expectRefused("tier", 1, "tier '' is not a tier from 0 to 9");
    try expectRefused("\n\nbelt mk2", 3, "belt 'mk2' is not a belt Mk from 1 to 6");
    try expectRefused("undo 2", 1, "undo takes no value, but got '2'");
    try expectRefused("claim BP_ResourceNode9", 1, "claim 'BP_ResourceNode9' is not the id of a map node");
    try expectRefused("unlock pure iron ingot", 1, "unlock 'pure iron ingot' is not the key of a recipe");
    try expectRefused("unlock Recipe_IronPlate_C", 1, "unlock 'Recipe_IronPlate_C' is not an alternate recipe");
    try expectRefused("tier \x1b[31m", 1, "tier '\\x1B[31m' is not a tier from 0 to 9");
    try expectRefused("tier 3\n\xff\xfe", 2, "the line is not UTF-8 text");
    const huge = try testing.allocator.alloc(u8, max_bytes + 1);
    defer testing.allocator.free(huge);
    @memset(huge, '\n');
    try expectRefused(huge, 0, "the log is larger than 1048576 bytes");
}

test "property: every event writes a line that reads back as itself" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x57A7E_0003);
    const random = prng.random();
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    var events: [32]Event = undefined;
    for (0..2000) |_| {
        _ = arena.reset(.retain_capacity);
        text.clearRetainingCapacity();
        const len = random.uintAtMost(usize, events.len);
        for (events[0..len]) |*event| {
            event.* = state.randomEvent(random);
            try writeEvent(&text.writer, event.*, test_world);
            try text.writer.writeByte('\n');
        }
        const encoding = std.enums.values(Encoding)[random.uintLessThan(usize, 4)];
        const file = try fileForTest(arena.allocator(), text.written(), encoding);
        try expectEvents(events[0..len], try decodeForTest(arena.allocator(), file));
    }
}

test "property: random bytes and mutated logs never crash the decoder" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x57A7E_0004);
    const random = prng.random();
    const valid =
        \\tier 3
        \\power 300.5
        \\belt 2
        \\pipe 1
        \\origin -249,899 / -190,381
        \\radius 500.25
        \\claim BP_ResourceNode2
        \\unlock Recipe_Alternate_PureIronIngot_C
        \\built Desc_IronPlate_C 10/3 Desc_IronIngot_C 2.5; power 44.25; nodes BP_ResourceNode2 BP_ResourceNode3
        \\built Desc_IronPlate_C 5; part iron-ingot; makes Desc_IronIngot_C 7/3; steps Recipe_IngotIron_C 1 at 250/3%, Recipe_IronPlate_C 2 at 50%; power 4
        \\commit Desc_IronPlate_C 5; steps Recipe_IronPlate_C 1 at 100%; power 4; nodes BP_ResourceNode3; origin -104,000 / -203,000
        \\undo
        \\
    ;
    // The valid log in every encoding, so mutations reach the UTF-16 decoder.
    var files_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer files_arena.deinit();
    var files: [4][]const u8 = undefined;
    for (&files, std.enums.values(Encoding)) |*file, encoding| file.* = try fileForTest(files_arena.allocator(), valid, encoding);
    var buffer: [valid.len * 2 + 2]u8 = undefined;
    for (0..5000) |round| {
        _ = arena.reset(.retain_capacity);
        const file = files[round % files.len];
        @memcpy(buffer[0..file.len], file);
        var len: usize = file.len;
        if (round % 3 == 0) {
            len = random.uintAtMost(usize, buffer.len);
            random.bytes(buffer[0..len]);
        } else {
            for (0..random.uintAtMost(usize, 4)) |_| {
                buffer[random.uintLessThan(usize, len)] = " \t\r\n#,./-019aeZ_\xff"[random.uintLessThan(usize, 18)];
            }
            if (random.uintLessThan(u8, 4) == 0) len = random.uintAtMost(usize, len);
        }
        var diagnostic: Diagnostic = .{};
        if (decode(arena.allocator(), buffer[0..len], test_world, &diagnostic)) |events| {
            // Whatever decodes, replays, and refers only to the world.
            const replayed = try state.replay(arena.allocator(), events);
            for (replayed.claimed) |node| try testing.expect(node < test_world.nodes.len);
            for (replayed.unlocked) |recipe| try testing.expect(test_world.recipes[recipe].alternate);
            for (replayed.occupied) |node| try testing.expect(node < test_world.nodes.len);
            for (replayed.built) |line| {
                try testing.expect(line.goals.len > 0);
                for (line.goals) |goal| try testing.expect(goal.item < test_world.items.len and goal.per_minute.isPositive());
                for (line.outputs()) |goal| try testing.expect(goal.item < test_world.items.len and goal.per_minute.isPositive());
                for (line.parts) |id| try testing.expect(state.isPartId(id));
                for (line.steps orelse &.{}) |step| {
                    try testing.expect(step.recipe < test_world.recipes.len and step.machines > 0);
                    try testing.expect(step.clock.isPositive() and step.clock.order(.one) != .gt);
                    _ = try step.clock.mul(.int(100));
                }
            }
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            // Every refusal has its line, but a UTF-32 log's, which is the whole file.
            error.InvalidLog => try testing.expect(diagnostic.detail.len > 0 and
                (diagnostic.line > 0 or std.mem.startsWith(u8, buffer[0..len], "\xFF\xFE\x00\x00"))),
        }
    }
}

test "a commit reads and writes as a built line does, with its steps and no parts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.Io.Writer.Allocating = .init(a);
    try writeEvent(&text.writer, .{ .commit = state.test_built[3] }, test_world);
    try testing.expectEqualStrings("commit Desc_IronPlate_C 5; steps Recipe_IronPlate_C 2 at 250/3%, Recipe_IngotIron_C 1 at 100%; power 44; nodes BP_ResourceNode2", text.written());
    try expectEvents(&.{.{ .commit = state.test_built[3] }}, try decodeForTest(a, text.written()));
    // Its problems name it, and it needs its steps, with no part.
    try expectRefused("commit Desc_IronPlate_C 5; power -4; steps none", 1, "commit: power '-4' is not a power in MW from 0 to 10000000, as a decimal or a fraction such as 80/3");
    try expectRefused("commit Desc_IronPlate_C 5; power 4; steps Recipe_Plate_C 1 at 50%", 1, "commit: step 'Recipe_Plate_C' is not the key of a recipe");
    try expectRefused("commit Desc_IronPlate_C 5; power 4", 1, "commit needs the steps of its plan: 'steps <steps>', or none");
    try expectRefused("commit Desc_IronPlate_C 5; part x; makes Desc_IronIngot_C 5; steps Recipe_IngotIron_C 1 at 100%; power 4", 1, "commit takes no part: a commit is the rest of its plan");
    // Its power counts toward the bound built lines share.
    try expectRefused("commit Desc_IronPlate_C 5; power 1/7919; steps none\nbuilt Desc_IronPlate_C 5; power 1/7907\n", 2, "built: power 1/7907 and the built and committed lines before it add past what fac computes exactly; write it as a decimal of at most 6 places, rounded up");
}

test "a line records where it was planned, and one with no place reads and writes as before" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.Io.Writer.Allocating = .init(a);
    try writeEvent(&text.writer, .{ .built = state.test_built[7] }, test_world);
    try testing.expectEqualStrings("built Desc_IronPlate_C 5; steps Recipe_IronPlate_C 2 at 250/3%, Recipe_IngotIron_C 1 at 100%; power 44; nodes BP_ResourceNode2; origin -104,000 / -203,000", text.written());
    try expectEvents(&.{.{ .built = state.test_built[7] }}, try decodeForTest(a, text.written()));
    text.clearRetainingCapacity();
    try writeEvent(&text.writer, .{ .commit = state.test_built[7] }, test_world);
    try testing.expectEqualStrings("commit Desc_IronPlate_C 5; steps Recipe_IronPlate_C 2 at 250/3%, Recipe_IngotIron_C 1 at 100%; power 44; nodes BP_ResourceNode2; origin -104,000 / -203,000", text.written());
    try expectEvents(&.{.{ .commit = state.test_built[7] }}, try decodeForTest(a, text.written()));
    // In any place among the sections, and without separators.
    const read = try decodeForTest(a, "built Desc_IronPlate_C 5; origin -104000/-203000; power 44; steps Recipe_IronPlate_C 2 at 250/3%, Recipe_IngotIron_C 1 at 100%; nodes BP_ResourceNode2");
    try expectEvents(&.{.{ .built = state.test_built[7] }}, read);
    // The same line with no origin is another event: one of every place.
    try testing.expect(!read[0].eql(.{ .built = state.test_built[3] }));
}

test "a line keeps its byproduct picks, passes, imports, and sides, and reads them back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "commit Desc_IronPlate_C 5; steps Recipe_IronPlate_C 2 at 250/3%; power 4; byproduct Desc_IronIngot_C recycle+sink, Desc_IronPlate_C store; pass Desc_IronIngot_C; import Desc_IronIngot_C; in south; out north";
    const events = try decodeForTest(a, text);
    const choices = events[0].commit.choices;
    try testing.expectEqual(@as(usize, 2), choices.picks.len);
    try testing.expectEqual(state.Handling{ .recycle = true, .sink = true }, choices.picks[0].handling);
    try testing.expectEqual(state.Handling{ .recycle = false, .store = true }, choices.picks[1].handling);
    try testing.expectEqual(@as(usize, 1), choices.passed.len);
    try testing.expectEqual(@as(usize, 1), choices.imported.len);
    try testing.expectEqual(state.Side.south, choices.in.?);
    try testing.expectEqual(state.Side.north, choices.out.?);
    var written: std.Io.Writer.Allocating = .init(a);
    try writeEvent(&written.writer, events[0], test_world);
    try testing.expectEqualStrings(text, written.written());
    // A line logged before choices has none.
    try testing.expect((try decodeForTest(a, "built Desc_IronPlate_C 5; power 4"))[0].built.choices.isEmpty());

    try expectRefused("built Desc_IronPlate_C 5; power 4; byproduct Desc_IronIngot_C burn", 1, "built: byproduct Desc_IronIngot_C: 'burn' is not one or more of recycle, export, store and sink joined by +");
    try expectRefused("built Desc_IronPlate_C 5; power 4; byproduct Desc_IronPlate_C sink, Desc_IronIngot_C sink", 1, "built: byproduct: list each item once, in key order");
    try expectRefused("built Desc_IronPlate_C 5; power 4; byproduct Nope sink", 1, "built: byproduct 'Nope' is not the key of an item");
    try expectRefused("built Desc_IronPlate_C 5; power 4; pass", 1, "built: pass needs at least one item key");
    try expectRefused("built Desc_IronPlate_C 5; power 4; import", 1, "built: import needs at least one item key");
    try expectRefused("built Desc_IronPlate_C 5; power 4; import Desc_IronPlate_C; import Desc_IronIngot_C", 1, "built: import is given twice");
    try expectRefused("built Desc_IronPlate_C 5; power 4; in up", 1, "built: in 'up' is not north, east, south, or west");
    try expectRefused("built Desc_IronPlate_C 5; power 4; out east; out west", 1, "built: out is given twice");
}

test "a line keeps its packing last, a pack names its factory, and both read back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.Io.Writer.Allocating = .init(a);
    try writeEvent(&text.writer, .{ .commit = state.test_built[12] }, test_world);
    try testing.expectEqualStrings("commit Desc_IronPlate_C 5; steps Recipe_IronPlate_C 2 at 250/3%; power 44; nodes BP_ResourceNode2; origin -104,000 / -203,000; out north; pack anneal", text.written());
    try expectEvents(&.{.{ .commit = state.test_built[12] }}, try decodeForTest(a, text.written()));
    for (state.test_repack) |repack| {
        text.clearRetainingCapacity();
        try writeEvent(&text.writer, .{ .pack = repack }, test_world);
        try expectEvents(&.{.{ .pack = repack }}, try decodeForTest(a, text.written()));
    }
    text.clearRetainingCapacity();
    try writeEvent(&text.writer, .{ .pack = state.test_repack[2] }, test_world);
    try testing.expectEqualStrings("pack spring; of Desc_IronPlate_C 5; origin -104,000 / -203,000", text.written());
    // In any order, with the place first.
    try expectEvents(&.{.{ .pack = state.test_repack[2] }}, try decodeForTest(a, "pack spring; origin -104000 / -203000; of Desc_IronPlate_C 5"));

    try expectRefused("built Desc_IronPlate_C 5; power 4; pack rows", 1, "built: pack 'rows' is not columns, spine, anneal, or spring");
    try expectRefused("built Desc_IronPlate_C 5; power 4; pack spine; pack anneal", 1, "built: pack is given twice");
    try expectRefused("pack rows; of Desc_IronPlate_C 5", 1, "pack 'rows' is not columns, spine, anneal, or spring: " ++ pack_example);
    try expectRefused("pack spine", 1, "pack needs the factory it lays out: " ++ pack_example);
    try expectRefused("pack spine; of", 1, "pack: of needs the goals of a factory: " ++ pack_example);
    try expectRefused("pack spine; of Desc_IronPlate_C 5; of Desc_IronPlate_C 5", 1, "pack: of is given twice");
    try expectRefused("pack spine; of Desc_IronPlate_C 5; origin up", 1, "pack: origin 'up' is not a map position as the map shows it, such as -249,899 / -190,381");
    try expectRefused("pack spine; of Desc_IronPlate_C 5; near 0 / 0", 1, "pack: 'near 0 / 0' is not 'of <goals>' or 'origin <x> / <y>': " ++ pack_example);
}

test "a rail writes its stops by goals and place, its trains, vias, and cars, and reads back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.Io.Writer.Allocating = .init(a);
    for (state.test_rails) |rail| {
        text.clearRetainingCapacity();
        try writeEvent(&text.writer, .{ .rail = rail }, test_world);
        try expectEvents(&.{.{ .rail = rail }}, try decodeForTest(a, text.written()));
    }
    text.clearRetainingCapacity();
    try writeEvent(&text.writer, .{ .rail = state.test_rails[1] }, test_world);
    try testing.expectEqualStrings("rail 2; trains 2; stop Desc_IronPlate_C 5 at -104,000 / -203,000; stop Desc_IronPlate_C 10/3 Desc_IronIngot_C 2.5 at 0 / 0; stop Desc_IronIngot_C 3 at 50,000 / -1,000; via 1 -50,000 / -100,000; via 3 20,000 / -90,000; car 1 at 1 load Desc_IronPlate_C; car 1 at 2 unload Desc_IronPlate_C; car 2 at 3 load Desc_IronIngot_C", text.written());
    text.clearRetainingCapacity();
    try writeEvent(&text.writer, .{ .rail = state.test_rails[2] }, test_world);
    try testing.expectEqualStrings("rail 1", text.written());
    // A bare number names a factory only where the caller numbers them.
    var detail: []const u8 = "";
    const numbered = [_]state.FactoryRef{ state.test_rails[1].stops[0], state.test_rails[1].stops[2] };
    const by_number = try decodeRail(a, "4; stop 2; stop 1", test_world, &detail, &numbered);
    try testing.expectEqual(@as(usize, 2), by_number.stops.len);
    try testing.expectEqual(numbered[1].origin, by_number.stops[0].origin);
    try testing.expectError(error.InvalidLog, decodeRail(a, "4; stop 3; stop 1", test_world, &detail, &numbered));
    try testing.expectEqualStrings("rail 4: stop 3 is not a factory's number in 'fac world', 1 to 2", detail);

    try expectRefused("rail 0", 1, "rail '0' is not a line's number from 1: " ++ rail_example);
    try expectRefused("rail 1; stop Desc_IronPlate_C 5", 1, "rail 1 needs two stops or more, or none to take it off");
    try expectRefused("rail 1; trains 2", 1, "rail 1 has no stops, so it takes the line off and takes nothing else");
    try expectRefused("rail 1; stop 2; stop 1", 1, "rail 1: stop: '2' is not the key of an item");
    try expectRefused("rail 1; stop Desc_IronPlate_C 5; stop Desc_IronIngot_C 3; trains 0", 1, "rail 1: trains '0' is not a number of trains from 1 to 16");
    try expectRefused("rail 1; stop Desc_IronPlate_C 5; stop Desc_IronIngot_C 3; via 2 0 / 0", 1, "rail 1: via 2: the line has 1 leg");
    try expectRefused("rail 1; stop Desc_IronPlate_C 5; stop Desc_IronIngot_C 3; via 1 0 / 0; via 1 5 / 5", 1, "rail 1: leg 1 has two vias");
    try expectRefused("rail 1; stop Desc_IronPlate_C 5; stop Desc_IronIngot_C 3; car 1 at 3 load Desc_IronPlate_C", 1, "rail 1: car 1 at 3: the line has 2 stops");
    try expectRefused("rail 1; stop Desc_IronPlate_C 5; stop Desc_IronIngot_C 3; car 1 at 1 take Desc_IronPlate_C", 1, "rail 1: car 1 at 1: 'take' is not load or unload");
    try expectRefused("rail 1; stop Desc_IronPlate_C 5; stop Desc_IronIngot_C 3; bridge", 1, "rail 1: 'bridge' is not 'stop <goals> [at <x> / <y>]', 'trains <n>', 'via <leg> <x> / <y>', or 'car <car> at <stop> load|unload <item key>': " ++ rail_example);
}

test "a line keeps its transport line after its origin, and reads it back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.Io.Writer.Allocating = .init(a);
    try writeEvent(&text.writer, .{ .commit = state.test_built[11] }, test_world);
    try testing.expectEqualStrings("commit Desc_IronPlate_C 5; steps Recipe_IronPlate_C 2 at 250/3%; power 44; nodes BP_ResourceNode2; origin -104,000 / -203,000; toward -40,000 / -140,000; in south", text.written());
    try expectEvents(&.{.{ .commit = state.test_built[11] }}, try decodeForTest(a, text.written()));
    // In any order, as a player may write it.
    try expectEvents(&.{.{ .built = state.test_built[11] }}, try decodeForTest(a, "built Desc_IronPlate_C 5; toward -40000/-140000; in south; origin -104,000 / -203,000; power 44; steps Recipe_IronPlate_C 2 at 250/3%; nodes BP_ResourceNode2"));
    // Another line is another factory's line.
    try testing.expect(!(state.Event{ .built = state.test_built[11] }).eql(.{ .built = state.test_built[7] }));

    try expectRefused("built Desc_IronPlate_C 5; power 4; origin 0 / 0; toward 12", 1, "built: toward '12' is not a map position as the map shows it, such as -249,899 / -190,381");
    try expectRefused("built Desc_IronPlate_C 5; power 4; origin 0 / 0; toward 1 / 1; toward 2 / 2", 1, "built: toward is given twice");
    try expectRefused("built Desc_IronPlate_C 5; power 4; toward 1 / 1", 1, "built: toward needs the origin its line runs from");
}
