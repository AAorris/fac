//! The state log's text format: UTF-8, one event per line, a keyword and
//! its value, such as `tier 3`, `power 300`, `origin -249,899 / -190,381`,
//! `claim BP_ResourceNode555`, `unlock Recipe_Alternate_PureIronIngot_C`,
//! or `undo`. Blank lines and lines starting with `#` are skipped, so the
//! file is easy to read and edit by hand. Claims and unlocks name exact ids
//! and keys, which fac writes after resolving the player's loose names, so
//! a log replays the same everywhere.
//!
//! The file is the player's, so `decode` treats it as outside bytes: it is
//! bounded, and every problem comes back as an error with its line
//! (ROADMAP.md Q1.2).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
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
    // Some Windows editors start a UTF-8 file with a byte order mark.
    const text = if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) bytes[3..] else bytes;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const event = decodeLine(arena, line, world, &diagnostic.detail) catch |err| {
            diagnostic.line = number;
            return err;
        };
        try events.append(arena, event);
    }
    return events.items;
}

/// One event from a trimmed, non-empty line. On error.InvalidLog,
/// `detail` says why.
fn decodeLine(arena: Allocator, line: []const u8, world: World, detail: *[]const u8) DecodeError!Event {
    if (!std.unicode.utf8ValidateSlice(line)) return refuse(arena, detail, "the line is not UTF-8 text", .{});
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
        .undo => {},
    }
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

test "a bad line is refused with its number and why" {
    try expectRefused("tier 3\nteir 4\n", 2, "unknown event 'teir'; events are tier, power, belt, pipe, origin, radius, claim, unlock, and undo");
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
        try testing.expectEqualSlices(Event, events[0..len], try decodeForTest(arena.allocator(), text.written()));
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
        \\undo
        \\
    ;
    var buffer: [valid.len]u8 = undefined;
    for (0..5000) |round| {
        _ = arena.reset(.retain_capacity);
        @memcpy(&buffer, valid);
        var len: usize = buffer.len;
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
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            error.InvalidLog => try testing.expect(diagnostic.line > 0 and diagnostic.detail.len > 0),
        }
    }
}
