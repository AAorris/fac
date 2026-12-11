//! The state log's text format: one event per line, a keyword and
//! its value, such as `tier 3`, `power 300`, `origin -249,899 / -190,381`,
//! `claim BP_ResourceNode555`, `unlock Recipe_Alternate_PureIronIngot_C`,
//! or `undo`. Blank lines and lines starting with `#` are skipped, so the
//! file is easy to read and edit by hand. Claims and unlocks name exact ids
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
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const event = decodeLine(arena, line, text_name, world, &diagnostic.detail) catch |err| {
            diagnostic.line = number;
            return err;
        };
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
    try expectRefused(try fileForTest(arena.allocator(), "tier 3\nteir 4\n", .utf16be), 2, "unknown event 'teir'; events are tier, power, belt, pipe, origin, radius, claim, unlock, and undo");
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
        const encoding = std.enums.values(Encoding)[random.uintLessThan(usize, 4)];
        const file = try fileForTest(arena.allocator(), text.written(), encoding);
        try testing.expectEqualSlices(Event, events[0..len], try decodeForTest(arena.allocator(), file));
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
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            // Every refusal has its line, but a UTF-32 log's, which is the whole file.
            error.InvalidLog => try testing.expect(diagnostic.detail.len > 0 and
                (diagnostic.line > 0 or std.mem.startsWith(u8, buffer[0..len], "\xFF\xFE\x00\x00"))),
        }
    }
}
