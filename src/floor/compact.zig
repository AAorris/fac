//! Compaction: rows and columns that carry nothing but belts running
//! straight through them are taken out of the floor.
//!
//! Columns and channels give every belt room to move; once the belts are
//! straight, much of that room is rows where nothing stands and belts only
//! pass across. Such a row can go: each belt through it gets one cell
//! shorter, and nothing else changes. So can such a column. A row (or a
//! column) goes when no block stands in it and every belt in it runs
//! straight across it there: no belt starts, ends, or turns in it, and
//! none runs along it. Two blocks never come to touch: a row stays when
//! blocks stand on both sides of it, over the same columns.
//!
//! Every floor rule still holds (`floor.checkFloor`): a crossing is a cell
//! with a belt each way, so its row and column stay, and belts keep their
//! order. The floor faces west, as `floor.lay` builds it before turning.

const std = @import("std");
const Allocator = std.mem.Allocator;
const floor = @import("floor.zig");

const Floor = floor.Floor;
const Point = floor.Point;
const Rect = floor.Rect;

/// Takes out of `f` every row and column that only belts cross, one at a
/// time, until none is left, and sets nothing else: measure `f` again
/// after. Belts are copied before they change.
pub fn compact(arena: Allocator, f: *Floor) Allocator.Error!void {
    const nodes = try arena.dupe(Rect, f.nodes);
    const belts = try arena.alloc([]const Point, f.belts.len);
    for (f.belts, belts) |belt, *copy| copy.* = try arena.dupe(Point, belt);
    f.nodes = nodes;
    f.belts = belts;
    // Rows, then columns: a column freed by a row's going is taken after.
    while (true) {
        const row = try loose(arena, f.*, .row) orelse break;
        cut(f, .row, row);
    }
    while (true) {
        const column = try loose(arena, f.*, .column) orelse break;
        cut(f, .column, column);
    }
}

const Axis = enum { row, column };

/// Where `p` is along `axis`: its row, or its column.
fn at(p: Point, axis: Axis) i64 {
    return switch (axis) {
        .row => p.y,
        .column => p.x,
    };
}

/// The first row (or column) of `f` that only belts cross, or null.
fn loose(arena: Allocator, f: Floor, axis: Axis) Allocator.Error!?i64 {
    const count: usize = @intCast(switch (axis) {
        .row => f.height,
        .column => f.width,
    });
    // A floor keeps at least a cell each way.
    if (count <= 1) return null;
    const held = try arena.alloc(bool, count);
    @memset(held, false);
    for (f.nodes) |r| {
        const from, const len = switch (axis) {
            .row => .{ r.y, r.height },
            .column => .{ r.x, r.width },
        };
        @memset(held[@intCast(from)..][0..@intCast(len)], true);
    }
    for (f.belts) |belt| {
        // Ends and turns hold their row and column.
        for (belt) |p| held[@intCast(at(p, axis))] = true;
        // A run along the axis holds its line: a row run holds its row.
        for (belt[0 .. belt.len - 1], belt[1..]) |a, b| {
            const along = switch (axis) {
                .row => a.y == b.y,
                .column => a.x == b.x,
            };
            if (along) held[@intCast(at(a, axis))] = true;
        }
    }
    for (held, 0..) |h, index| {
        if (h) continue;
        const line: i64 = @intCast(index);
        if (!keepsApart(f, axis, line)) continue;
        return line;
    }
    return null;
}

/// Whether taking `line` out leaves every two blocks at least a cell
/// apart: no block ends just before it with another starting just after
/// it, over the same span the other way.
fn keepsApart(f: Floor, axis: Axis, line: i64) bool {
    for (f.nodes) |a| for (f.nodes) |b| {
        const a_end, const b_start, const overlap = switch (axis) {
            .row => .{ a.y + a.height, b.y, a.x < b.x + b.width and b.x < a.x + a.width },
            .column => .{ a.x + a.width, b.x, a.y < b.y + b.height and b.y < a.y + a.height },
        };
        if (overlap and a_end == line and b_start == line + 1) return false;
    };
    return true;
}

/// Takes `line` out of `f`: everything past it moves one cell back.
fn cut(f: *Floor, axis: Axis, line: i64) void {
    for (@constCast(f.nodes)) |*r| switch (axis) {
        .row => if (r.y > line) {
            r.y -= 1;
        },
        .column => if (r.x > line) {
            r.x -= 1;
        },
    };
    for (f.belts) |belt| for (@constCast(belt)) |*p| switch (axis) {
        .row => if (p.y > line) {
            p.y -= 1;
        },
        .column => if (p.x > line) {
            p.x -= 1;
        },
    };
    switch (axis) {
        .row => f.height -= 1,
        .column => f.width -= 1,
    }
}

test "a row only a belt crosses goes, and blocks stay apart" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A over B in one column, a gap of two rows between them; a belt runs
    // down beside them through the gap.
    var f: Floor = .{
        .width = 5,
        .height = 8,
        .nodes = &.{ .{ .x = 0, .y = 0, .width = 2, .height = 3 }, .{ .x = 0, .y = 5, .width = 2, .height = 3 } },
        .columns = &.{ 0, 0 },
        .inputs = &.{},
        .outputs = &.{},
        .belts = &.{&.{ .{ .x = 3, .y = 0 }, .{ .x = 3, .y = 7 } }},
        .loops = &.{false},
        .crossings = 0,
    };
    try compact(arena, &f);
    // Rows 3 and 4 were empty but for the belt; one goes, one keeps A and
    // B apart. Column 2 goes; column 4 holds nothing and goes too.
    try testing.expectEqual(@as(i64, 7), f.height);
    try testing.expectEqual(@as(i64, 3), f.width);
    try testing.expectEqual(@as(i64, 4), f.nodes[1].y);
    try testing.expectEqual(@as(i64, 2), f.belts[0][0].x);
    try testing.expectEqual(@as(i64, 6), f.belts[0][1].y);
}
