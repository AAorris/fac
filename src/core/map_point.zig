//! Map positions and distances as the player reads and types them: a point
//! as the map shows it, `-249,899 / -190,381` (x and y in the game's units,
//! centimeters, with thousands separators), and a distance in meters held
//! as whole centimeters. `fac nodes --near` and the state log both read
//! them, so they live here, once.

const std = @import("std");
const Writer = std.Io.Writer;
const Rational = @import("rational.zig").Rational;

pub const cm_per_meter = 100;

/// A horizontal map position in the game's units (centimeters).
pub const MapPoint = struct {
    x: i32,
    y: i32,

    /// Reads a position as the map shows it, `-249,899 / -190,381`: x and y
    /// split by a slash, with optional thousands separators. Null when
    /// `text` is not one.
    pub fn parse(text: []const u8) ?MapPoint {
        const slash = std.mem.findScalar(u8, text, '/') orelse return null;
        const x = parseNumber(std.mem.trim(u8, text[0..slash], " ")) orelse return null;
        const y = parseNumber(std.mem.trim(u8, text[slash + 1 ..], " ")) orelse return null;
        return .{ .x = x, .y = y };
    }

    /// Writes the point as the map shows it, so `parse` reads it back.
    pub fn format(p: MapPoint, writer: *Writer) Writer.Error!void {
        try writer.print("{f} / {f}", .{ MapNumber{ .value = p.x }, MapNumber{ .value = p.y } });
    }
};

/// `-249,899`: a map coordinate with thousands separators, as the map
/// shows it.
pub const MapNumber = struct {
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

/// `-249,899`, `-249899`, or `-249899.5`, rounded to a whole unit. Commas
/// group thousands before the point, so `1,2` and `1.5,0` are refused
/// rather than read as 12 and 1.50.
pub fn parseNumber(text: []const u8) ?i32 {
    var digits: [32]u8 = undefined;
    var len: usize = 0;
    const point = std.mem.findScalar(u8, text, '.') orelse text.len;
    const sign: usize = if (text.len > 0 and text[0] == '-') 1 else 0;
    const whole = text[sign..point];
    if (std.mem.findScalar(u8, text[point..], ',') != null) return null;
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

/// A distance typed in meters, such as `300` or `512.25`, as whole
/// centimeters, rounded. Null unless it is a decimal from 0 to `max_m`.
pub fn parseMeters(text: []const u8, max_m: u32) ?u32 {
    const meters = Rational.parseDecimal(text) catch return null;
    if (meters.num < 0 or meters.order(Rational.int(max_m)) == .gt) return null;
    const cm = meters.mul(Rational.int(cm_per_meter)) catch return null;
    return std.math.cast(u32, cm.round());
}

/// Whole centimeters as exact meters.
pub fn cmToMeters(cm: i64) Rational.Error!Rational {
    return Rational.init(cm, cm_per_meter);
}

const testing = std.testing;

test "map positions read as the map writes them" {
    try testing.expectEqual(MapPoint{ .x = -249899, .y = -190381 }, MapPoint.parse("-249,899 / -190,381").?);
    try testing.expectEqual(MapPoint{ .x = -249899, .y = 1000 }, MapPoint.parse("-249899/1000").?);
    try testing.expectEqual(@as(?MapPoint, null), MapPoint.parse("12"));
    try testing.expectEqual(@as(?i32, 2), parseNumber("1.5"));
    try testing.expectEqual(@as(?i32, 999), parseNumber("999"));
    for ([_][]const u8{ "", "-", ",123", "1,23", "1234,567", "12,345,67", "1,,234", "x", "1,234.5,6", "1.5,0" }) |bad| {
        try testing.expectEqual(@as(?i32, null), parseNumber(bad));
    }
    var buffer: [32]u8 = undefined;
    try testing.expectEqualStrings("-249,899", try std.mem.print(&buffer, "{f}", .{MapNumber{ .value = -249899 }}));
    try testing.expectEqualStrings("0", try std.mem.print(&buffer, "{f}", .{MapNumber{ .value = 0 }}));
    try testing.expectEqualStrings("999", try std.mem.print(&buffer, "{f}", .{MapNumber{ .value = 999 }}));
    try testing.expectEqualStrings("-2,147,483,648", try std.mem.print(&buffer, "{f}", .{MapNumber{ .value = std.math.minInt(i32) }}));
    try testing.expectEqualStrings("-249,899 / 1,000", try std.mem.print(&buffer, "{f}", .{MapPoint{ .x = -249899, .y = 1000 }}));
}

test "meters read to the centimeter within a limit" {
    try testing.expectEqual(@as(?u32, 30000), parseMeters("300", 20_000));
    try testing.expectEqual(@as(?u32, 51225), parseMeters("512.25", 20_000));
    try testing.expectEqual(@as(?u32, 1), parseMeters("0.005", 20_000));
    try testing.expectEqual(@as(?u32, 2_000_000), parseMeters("20000", 20_000));
    for ([_][]const u8{ "", "-5", "20000.01", "x", "1e3" }) |bad| {
        try testing.expectEqual(@as(?u32, null), parseMeters(bad, 20_000));
    }
}

test "property: a map point prints as the map does and parses back" {
    var prng: std.Random.DefaultPrng = .init(0x3A9_9E7);
    const random = prng.random();
    var buffer: [64]u8 = undefined;
    for (0..5000) |_| {
        const value = random.int(i32);
        const text = try std.mem.print(&buffer, "{f}", .{MapNumber{ .value = value }});
        try testing.expectEqual(@as(?i32, value), parseNumber(text));
        const point: MapPoint = .{ .x = value, .y = random.int(i32) };
        try testing.expectEqual(@as(?MapPoint, point), MapPoint.parse(try std.mem.print(&buffer, "{f}", .{point})));
    }
}
