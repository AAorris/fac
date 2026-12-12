//! Space: where machines stand and the room they take. The building block
//! of layout (ROADMAP.md step 9): a placement is a machine, a point, and a
//! quarter turn; everything else here is an observation of placements
//! (their boxes, which overlap, the box around them all, the foundations
//! under them, how closely they line up and stack), exact in whole
//! centimeters, made available for the arrangements built on top later.
//!
//! The frame is the game's own, Unreal's: x and y horizontal, z up, whole
//! centimeters, as on the map (`catalog.map.Position`). A machine's size is
//! its clearance box (`catalog.machine_sizes`). Boxes are half-open, so two
//! machines that only touch do not overlap. A box is derived from its
//! placement, never stored.
//!
//! Coordinates are i64; observations stay exact for any layout within a
//! few thousand kilometers of the origin, far beyond the map (about 8 km
//! across).

const std = @import("std");
const catalog = @import("../catalog/catalog.zig");

/// A point or an offset in whole centimeters.
pub const Vec3 = struct {
    x: i64,
    y: i64,
    z: i64,

    pub const zero: Vec3 = .{ .x = 0, .y = 0, .z = 0 };

    pub fn add(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }

    pub fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }

    /// `v` turned `quarters` quarter turns about the vertical axis through
    /// the origin. One quarter turn takes +x to +y, as a step of yaw does in
    /// the game.
    pub fn turned(v: Vec3, quarters: u2) Vec3 {
        return switch (quarters) {
            0 => v,
            1 => .{ .x = -v.y, .y = v.x, .z = v.z },
            2 => .{ .x = -v.x, .y = -v.y, .z = v.z },
            3 => .{ .x = v.y, .y = -v.x, .z = v.z },
        };
    }
};

/// Which way a machine faces, in quarter turns only: the steps the game
/// snaps to on foundations.
pub const Yaw = enum(u2) {
    r0,
    r90,
    r180,
    r270,

    /// `yaw` turned `quarters` more quarter turns.
    pub fn turned(yaw: Yaw, quarters: u2) Yaw {
        return @fromBackingInt(@intCast(@backingInt(yaw) +% quarters));
    }

    /// Whether a machine at this yaw lies across: its width along y and its
    /// length along x.
    pub fn across(yaw: Yaw) bool {
        return yaw == .r90 or yaw == .r270;
    }
};

/// A machine's clearance box at r0, in whole centimeters: width along x,
/// length along y, height along z.
pub const Footprint = struct {
    width: i64,
    length: i64,
    height: i64,

    pub fn of(size: catalog.Size) Footprint {
        return .{ .width = size.width_cm, .length = size.length_cm, .height = size.height_cm };
    }

    /// The footprint of the machine whose docs.json class name is `key`, or
    /// null when fac has no size for it.
    pub fn ofKey(key: []const u8) ?Footprint {
        return if (catalog.sizeOf(key)) |size| of(size) else null;
    }

    /// How far the box reaches along each axis at `yaw`: a quarter turn
    /// swaps width and length.
    pub fn extent(footprint: Footprint, yaw: Yaw) Vec3 {
        return if (yaw.across())
            .{ .x = footprint.length, .y = footprint.width, .z = footprint.height }
        else
            .{ .x = footprint.width, .y = footprint.length, .z = footprint.height };
    }
};

/// One machine in a layout: which machine, where the centre of its base
/// stands, and which way it faces.
pub const Placement = struct {
    machine: catalog.MachineIndex,
    at: Vec3,
    yaw: Yaw = .r0,

    /// The placement moved by `by`.
    pub fn translated(p: Placement, by: Vec3) Placement {
        return .{ .machine = p.machine, .at = p.at.add(by), .yaw = p.yaw };
    }

    /// The placement turned `quarters` quarter turns about the vertical
    /// axis through `pivot`: its point swings around the pivot and its yaw
    /// turns with it, as when a whole blueprint is turned.
    pub fn rotated(p: Placement, pivot: Vec3, quarters: u2) Placement {
        return .{
            .machine = p.machine,
            .at = pivot.add(p.at.sub(pivot).turned(quarters)),
            .yaw = p.yaw.turned(quarters),
        };
    }
};

/// A layout is the placements, in the order they were made. Observations
/// refer to a placement by its index here.
pub const Layout = []const Placement;

/// An axis-aligned box, half-open: it holds a point p when
/// min <= p < max on every axis.
pub const Box = struct {
    min: Vec3,
    max: Vec3,

    /// The box a machine with `footprint` takes at `p`: centred on `p.at`
    /// across the floor and rising from it. Odd sizes put the extra
    /// centimeter on the positive side, so turning a layout can move it;
    /// fac's sizes are all even, so every box is centred exactly
    /// (`src/dataset_test.zig`) and turning keeps which machines overlap.
    pub fn of(footprint: Footprint, p: Placement) Box {
        const e = footprint.extent(p.yaw);
        const min: Vec3 = .{ .x = p.at.x - @divFloor(e.x, 2), .y = p.at.y - @divFloor(e.y, 2), .z = p.at.z };
        return .{ .min = min, .max = min.add(e) };
    }

    /// Whether the two boxes share any volume. Boxes that only touch, face
    /// to face, do not.
    pub fn overlaps(a: Box, b: Box) bool {
        return a.min.x < b.max.x and b.min.x < a.max.x and
            a.min.y < b.max.y and b.min.y < a.max.y and
            a.min.z < b.max.z and b.min.z < a.max.z;
    }

    /// Whether `inner` lies wholly inside `outer`.
    pub fn contains(outer: Box, inner: Box) bool {
        return outer.min.x <= inner.min.x and inner.max.x <= outer.max.x and
            outer.min.y <= inner.min.y and inner.max.y <= outer.max.y and
            outer.min.z <= inner.min.z and inner.max.z <= outer.max.z;
    }

    /// The smallest box that holds both.
    pub fn hull(a: Box, b: Box) Box {
        return .{
            .min = .{ .x = @min(a.min.x, b.min.x), .y = @min(a.min.y, b.min.y), .z = @min(a.min.z, b.min.z) },
            .max = .{ .x = @max(a.max.x, b.max.x), .y = @max(a.max.y, b.max.y), .z = @max(a.max.z, b.max.z) },
        };
    }
};

/// A grid to snap to: points at `origin` plus whole multiples of `step` on
/// each axis. Every step is positive.
pub const Grid = struct {
    origin: Vec3 = .zero,
    step: Vec3,

    /// Foundations: 8 m squares, and 1 m between the heights a foundation
    /// steps to.
    pub const foundation_cm: i64 = 800;
    pub const foundation_step_cm: i64 = 100;
    pub const foundation: Grid = .{ .step = .{ .x = foundation_cm, .y = foundation_cm, .z = foundation_step_cm } };

    /// The grid point nearest `v`; a point halfway between two goes to the
    /// greater.
    pub fn snap(grid: Grid, v: Vec3) Vec3 {
        return .{
            .x = snapAxis(v.x, grid.origin.x, grid.step.x),
            .y = snapAxis(v.y, grid.origin.y, grid.step.y),
            .z = snapAxis(v.z, grid.origin.z, grid.step.z),
        };
    }

    fn snapAxis(v: i64, origin: i64, step: i64) i64 {
        std.debug.assert(step > 0);
        return origin + @divFloor(v - origin + @divFloor(step, 2), step) * step;
    }
};

/// A placement names a machine past the end of the list (`UnknownMachine`),
/// or one fac has no size for (`NoSize`).
pub const Error = error{ UnknownMachine, NoSize };

/// Each placement's box, in layout order. The caller owns the slice.
pub fn boxes(allocator: std.mem.Allocator, machines: []const catalog.Machine, layout: Layout) (Error || std.mem.Allocator.Error)![]Box {
    const result = try allocator.alloc(Box, layout.len);
    errdefer allocator.free(result);
    for (layout, result) |p, *box| {
        if (p.machine >= machines.len) return error.UnknownMachine;
        const footprint = Footprint.ofKey(machines[p.machine].key) orelse return error.NoSize;
        box.* = .of(footprint, p);
    }
    return result;
}

/// Two placements, by index in the layout, whose boxes overlap; `a < b`.
pub const Overlap = struct { a: usize, b: usize };

/// Every pair of boxes that overlap, ordered by `a`, then `b`. The caller
/// owns the slice. Quadratic in the layout's size, which is fine for the
/// tens of machines a floor holds.
pub fn overlaps(allocator: std.mem.Allocator, bs: []const Box) std.mem.Allocator.Error![]Overlap {
    var list: std.ArrayList(Overlap) = .empty;
    errdefer list.deinit(allocator);
    for (bs, 0..) |a, i| {
        for (bs[i + 1 ..], i + 1..) |b, j| {
            if (a.overlaps(b)) try list.append(allocator, .{ .a = i, .b = j });
        }
    }
    return list.toOwnedSlice(allocator);
}

/// The smallest box that holds every box, or null for none.
pub fn bounds(bs: []const Box) ?Box {
    if (bs.len == 0) return null;
    var result = bs[0];
    for (bs[1..]) |b| result = result.hull(b);
    return result;
}

/// How many foundation squares of `grid` the boxes stand over: the squares
/// that the boxes, seen from above, touch with any area. A square under two
/// machines counts once. Work grows with the squares covered, so the grid
/// is meant to be foundation-sized, not centimeter-fine.
pub fn foundations(allocator: std.mem.Allocator, bs: []const Box, grid: Grid) std.mem.Allocator.Error!u64 {
    std.debug.assert(grid.step.x > 0 and grid.step.y > 0);
    const Square = struct {
        x: i64,
        y: i64,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.x < b.x or (a.x == b.x and a.y < b.y);
        }
    };
    var squares: std.ArrayList(Square) = .empty;
    defer squares.deinit(allocator);
    for (bs) |b| {
        if (b.min.x >= b.max.x or b.min.y >= b.max.y) continue;
        const x0 = @divFloor(b.min.x - grid.origin.x, grid.step.x);
        const x1 = @divFloor(b.max.x - 1 - grid.origin.x, grid.step.x);
        const y0 = @divFloor(b.min.y - grid.origin.y, grid.step.y);
        const y1 = @divFloor(b.max.y - 1 - grid.origin.y, grid.step.y);
        var x = x0;
        while (x <= x1) : (x += 1) {
            var y = y0;
            while (y <= y1) : (y += 1) try squares.append(allocator, .{ .x = x, .y = y });
        }
    }
    std.mem.sortUnstable(Square, squares.items, {}, Square.lessThan);
    var count: u64 = 0;
    for (squares.items, 0..) |s, i| {
        if (i == 0 or !std.meta.eql(s, squares.items[i - 1])) count += 1;
    }
    return count;
}

/// A horizontal direction to line machines up along.
pub const Axis = enum { x, y };

/// The least distance, a whole number of foundation steps (1 m), between
/// the points of machines with `footprint` at `yaw` set in a row along
/// `axis` that keeps them from overlapping.
pub fn minPitch(footprint: Footprint, yaw: Yaw, axis: Axis) i64 {
    const e = footprint.extent(yaw);
    return roundUp(switch (axis) {
        .x => e.x,
        .y => e.y,
    }, Grid.foundation_step_cm);
}

/// The least height, a whole number of foundation steps (1 m), between a
/// floor at the bottom of `bs` and a floor above that clears every box; 0
/// for none.
pub fn minFloorHeight(bs: []const Box) i64 {
    const b = bounds(bs) orelse return 0;
    return roundUp(b.max.z - b.min.z, Grid.foundation_step_cm);
}

fn roundUp(v: i64, step: i64) i64 {
    return @divFloor(v + step - 1, step) * step;
}

const testing = std.testing;

const constructor: Footprint = .{ .width = 800, .length = 1000, .height = 850 };

fn testMachines() [2]catalog.Machine {
    const blank: catalog.Machine = .{ .key = "", .name = "", .description = "", .power = .zero, .kind = .{ .manufacturer = .{ .variable_power = false } } };
    var machines: [2]catalog.Machine = .{ blank, blank };
    machines[0].key = "Build_ConstructorMk1_C";
    machines[1].key = "Build_NotAMachine_C";
    return machines;
}

test "a box is centred on its point across the floor and rises from it" {
    try testing.expectEqual(Box{
        .min = .{ .x = -400, .y = -500, .z = 0 },
        .max = .{ .x = 400, .y = 500, .z = 850 },
    }, Box.of(constructor, .{ .machine = 0, .at = .zero }));
    // A quarter turn swaps width and length.
    try testing.expectEqual(Box{
        .min = .{ .x = 500, .y = 1600, .z = 100 },
        .max = .{ .x = 1500, .y = 2400, .z = 950 },
    }, Box.of(constructor, .{ .machine = 0, .at = .{ .x = 1000, .y = 2000, .z = 100 }, .yaw = .r90 }));
    try testing.expectEqual(constructor.extent(.r0), constructor.extent(.r180));
    try testing.expectEqual(constructor.extent(.r90), constructor.extent(.r270));
}

test "boxes look machines up by index, and fail without a size" {
    const machines = testMachines();
    const got = try boxes(testing.allocator, &machines, &.{.{ .machine = 0, .at = .zero }});
    defer testing.allocator.free(got);
    try testing.expectEqual(Box.of(constructor, .{ .machine = 0, .at = .zero }), got[0]);
    try testing.expectError(error.NoSize, boxes(testing.allocator, &machines, &.{.{ .machine = 1, .at = .zero }}));
    try testing.expectError(error.UnknownMachine, boxes(testing.allocator, &machines, &.{.{ .machine = 2, .at = .zero }}));
}

test "machines that only touch do not overlap; one centimeter more does" {
    const a = Box.of(constructor, .{ .machine = 0, .at = .zero });
    const touching = Box.of(constructor, .{ .machine = 0, .at = .{ .x = 800, .y = 0, .z = 0 } });
    const into = Box.of(constructor, .{ .machine = 0, .at = .{ .x = 799, .y = 0, .z = 0 } });
    const above = Box.of(constructor, .{ .machine = 0, .at = .{ .x = 0, .y = 0, .z = 850 } });
    try testing.expect(!a.overlaps(touching));
    try testing.expect(a.overlaps(into));
    try testing.expect(!a.overlaps(above));
    const got = try overlaps(testing.allocator, &.{ a, touching, into, above });
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(Overlap, &.{ .{ .a = 0, .b = 2 }, .{ .a = 1, .b = 2 } }, got);
}

test "bounds, foundations, and floor height of two constructors" {
    const bs = [_]Box{
        Box.of(constructor, .{ .machine = 0, .at = .zero }),
        Box.of(constructor, .{ .machine = 0, .at = .{ .x = 1600, .y = 0, .z = 0 }, .yaw = .r90 }),
    };
    try testing.expectEqual(Box{
        .min = .{ .x = -400, .y = -500, .z = 0 },
        .max = .{ .x = 2100, .y = 500, .z = 850 },
    }, bounds(&bs).?);
    try testing.expectEqual(@as(?Box, null), bounds(&.{}));
    // The first stands over x squares -1 and 0, the second over 1 and 2;
    // both over y squares -1 and 0.
    try testing.expectEqual(@as(u64, 8), try foundations(testing.allocator, &bs, .foundation));
    // On a grid set to the first machine's corner, it takes exactly one
    // square across and two along.
    const cornered: Grid = .{ .origin = .{ .x = -400, .y = -500, .z = 0 }, .step = Grid.foundation.step };
    try testing.expectEqual(@as(u64, 2), try foundations(testing.allocator, bs[0..1], cornered));
    try testing.expectEqual(@as(u64, 0), try foundations(testing.allocator, &.{}, .foundation));
    try testing.expectEqual(@as(i64, 900), minFloorHeight(&bs));
    try testing.expectEqual(@as(i64, 0), minFloorHeight(&.{}));
}

test "pitch: a row's spacing in whole meters" {
    try testing.expectEqual(@as(i64, 800), minPitch(constructor, .r0, .x));
    try testing.expectEqual(@as(i64, 1000), minPitch(constructor, .r0, .y));
    try testing.expectEqual(@as(i64, 1000), minPitch(constructor, .r90, .x));
    // The Water Extractor is 19.5 m long: 20 m apart.
    try testing.expectEqual(@as(i64, 2000), minPitch(.{ .width = 2000, .length = 1950, .height = 2600 }, .r0, .y));
}

test "snap: to the nearest foundation point, halfway up" {
    const g = Grid.foundation;
    try testing.expectEqual(Vec3{ .x = 0, .y = 800, .z = 100 }, g.snap(.{ .x = 399, .y = 400, .z = 50 }));
    try testing.expectEqual(Vec3{ .x = -800, .y = -800, .z = -100 }, g.snap(.{ .x = -401, .y = -1199, .z = -51 }));
    const offset: Grid = .{ .origin = .{ .x = 50, .y = -30, .z = 7 }, .step = g.step };
    try testing.expectEqual(Vec3{ .x = 850, .y = -30, .z = 107 }, offset.snap(.{ .x = 900, .y = 100, .z = 100 }));
}

fn randomVec(random: std.Random, range: i64) Vec3 {
    return .{
        .x = random.intRangeAtMost(i64, -range, range),
        .y = random.intRangeAtMost(i64, -range, range),
        .z = random.intRangeAtMost(i64, -range, range),
    };
}

fn randomYaw(random: std.Random) Yaw {
    return @fromBackingInt(@intCast(random.int(u2)));
}

/// A real machine's footprint: even sizes, as every one of fac's is.
fn randomFootprint(random: std.Random) Footprint {
    return .of(catalog.machine_sizes[random.uintLessThan(usize, catalog.machine_sizes.len)].size);
}

fn randomLayout(random: std.Random, footprints: []Footprint, placements: []Placement, range: i64) void {
    for (footprints, placements) |*f, *p| {
        f.* = randomFootprint(random);
        p.* = .{ .machine = 0, .at = randomVec(random, range), .yaw = randomYaw(random) };
    }
}

fn overlapMatrix(footprints: []const Footprint, placements: []const Placement) [8][8]bool {
    var m = std.mem.zeroes([8][8]bool);
    for (footprints, placements, 0..) |fa, pa, i| {
        for (footprints, placements, 0..) |fb, pb, j| {
            m[i][j] = Box.of(fa, pa).overlaps(Box.of(fb, pb));
        }
    }
    return m;
}

test "property: four quarter turns about any pivot bring a placement back" {
    var prng: std.Random.DefaultPrng = .init(0x5BACE_0001);
    const random = prng.random();
    for (0..10000) |_| {
        const p: Placement = .{ .machine = random.int(u16), .at = randomVec(random, 1 << 30), .yaw = randomYaw(random) };
        const pivot = randomVec(random, 1 << 30);
        var q = p;
        for (0..4) |_| q = q.rotated(pivot, 1);
        try testing.expectEqual(p, q);
        // Two half turns, and a turn then its inverse, too.
        try testing.expectEqual(p, p.rotated(pivot, 2).rotated(pivot, 2));
        try testing.expectEqual(p, p.rotated(pivot, 1).rotated(pivot, 3));
    }
}

test "property: overlap is symmetric, and a box overlaps itself" {
    var prng: std.Random.DefaultPrng = .init(0x5BACE_0002);
    const random = prng.random();
    for (0..10000) |_| {
        const a = Box.of(randomFootprint(random), .{ .machine = 0, .at = randomVec(random, 3000), .yaw = randomYaw(random) });
        const b = Box.of(randomFootprint(random), .{ .machine = 0, .at = randomVec(random, 3000), .yaw = randomYaw(random) });
        try testing.expectEqual(a.overlaps(b), b.overlaps(a));
        try testing.expect(a.overlaps(a));
    }
}

test "property: moving or turning a whole layout keeps which machines overlap" {
    var prng: std.Random.DefaultPrng = .init(0x5BACE_0003);
    const random = prng.random();
    for (0..5000) |_| {
        var footprints: [8]Footprint = undefined;
        var placements: [8]Placement = undefined;
        randomLayout(random, &footprints, &placements, 2500);
        const before = overlapMatrix(&footprints, &placements);
        const by = randomVec(random, 1 << 30);
        const pivot = randomVec(random, 1 << 30);
        const quarters = random.int(u2);
        var moved: [8]Placement = undefined;
        var turned: [8]Placement = undefined;
        for (placements, &moved, &turned) |p, *m, *t| {
            m.* = p.translated(by);
            t.* = p.rotated(pivot, quarters);
        }
        try testing.expectEqual(before, overlapMatrix(&footprints, &moved));
        try testing.expectEqual(before, overlapMatrix(&footprints, &turned));
    }
}

test "property: a row at the least pitch never overlaps, and 1 m closer always does" {
    for (catalog.machine_sizes) |row| {
        const f: Footprint = .of(row.size);
        for ([_]Yaw{ .r0, .r90, .r180, .r270 }) |yaw| {
            for ([_]Axis{ .x, .y }) |axis| {
                const pitch = minPitch(f, yaw, axis);
                try testing.expect(@mod(pitch, Grid.foundation_step_cm) == 0);
                const step: Vec3 = switch (axis) {
                    .x => .{ .x = pitch, .y = 0, .z = 0 },
                    .y => .{ .x = 0, .y = pitch, .z = 0 },
                };
                const closer: Vec3 = switch (axis) {
                    .x => .{ .x = pitch - Grid.foundation_step_cm, .y = 0, .z = 0 },
                    .y => .{ .x = 0, .y = pitch - Grid.foundation_step_cm, .z = 0 },
                };
                var row_boxes: [6]Box = undefined;
                for (&row_boxes, 0..) |*b, i| {
                    const at: Vec3 = .{ .x = step.x * @as(i64, @intCast(i)), .y = step.y * @as(i64, @intCast(i)), .z = 0 };
                    b.* = .of(f, .{ .machine = 0, .at = at, .yaw = yaw });
                }
                const got = try overlaps(testing.allocator, &row_boxes);
                defer testing.allocator.free(got);
                try testing.expectEqual(@as(usize, 0), got.len);
                const first = Box.of(f, .{ .machine = 0, .at = .zero, .yaw = yaw });
                try testing.expect(first.overlaps(.of(f, .{ .machine = 0, .at = closer, .yaw = yaw })));
            }
        }
    }
}

test "property: bounds hold every box, and touch each side" {
    var prng: std.Random.DefaultPrng = .init(0x5BACE_0004);
    const random = prng.random();
    for (0..5000) |_| {
        var bs: [8]Box = undefined;
        const n = random.intRangeAtMost(usize, 1, bs.len);
        for (bs[0..n]) |*b| b.* = .of(randomFootprint(random), .{ .machine = 0, .at = randomVec(random, 1 << 20), .yaw = randomYaw(random) });
        const all = bounds(bs[0..n]).?;
        var lo = all.max;
        var hi = all.min;
        for (bs[0..n]) |b| {
            try testing.expect(all.contains(b));
            lo = .{ .x = @min(lo.x, b.min.x), .y = @min(lo.y, b.min.y), .z = @min(lo.z, b.min.z) };
            hi = .{ .x = @max(hi.x, b.max.x), .y = @max(hi.y, b.max.y), .z = @max(hi.z, b.max.z) };
        }
        try testing.expectEqual(all, Box{ .min = lo, .max = hi });
        const height = minFloorHeight(bs[0..n]);
        try testing.expect(height >= all.max.z - all.min.z and height - Grid.foundation_step_cm < all.max.z - all.min.z);
    }
}

test "property: foundations count the squares any box covers, once each" {
    var prng: std.Random.DefaultPrng = .init(0x5BACE_0005);
    const random = prng.random();
    for (0..2000) |_| {
        var bs: [5]Box = undefined;
        const n = random.intRangeAtMost(usize, 0, bs.len);
        for (bs[0..n]) |*b| b.* = .of(randomFootprint(random), .{ .machine = 0, .at = randomVec(random, 4000), .yaw = randomYaw(random) });
        const grid: Grid = .{ .origin = randomVec(random, 800), .step = Grid.foundation.step };
        // Brute force: every square in reach, asked whether any box covers
        // some of it.
        var expected: u64 = 0;
        var sx: i64 = -10;
        while (sx <= 10) : (sx += 1) {
            var sy: i64 = -10;
            while (sy <= 10) : (sy += 1) {
                const x0 = grid.origin.x + sx * 800;
                const y0 = grid.origin.y + sy * 800;
                for (bs[0..n]) |b| {
                    if (b.min.x < x0 + 800 and x0 < b.max.x and b.min.y < y0 + 800 and y0 < b.max.y) {
                        expected += 1;
                        break;
                    }
                }
            }
        }
        try testing.expectEqual(expected, try foundations(testing.allocator, bs[0..n], grid));
    }
}

test "property: observations do not depend on anything but the layout" {
    var prng: std.Random.DefaultPrng = .init(0x5BACE_0006);
    const random = prng.random();
    for (0..500) |_| {
        var bs: [8]Box = undefined;
        for (&bs) |*b| b.* = .of(randomFootprint(random), .{ .machine = 0, .at = randomVec(random, 2500), .yaw = randomYaw(random) });
        const once = try overlaps(testing.allocator, &bs);
        defer testing.allocator.free(once);
        const again = try overlaps(testing.allocator, &bs);
        defer testing.allocator.free(again);
        try testing.expectEqualSlices(Overlap, once, again);
        for (once, 0..) |o, i| {
            try testing.expect(o.a < o.b);
            if (i > 0) try testing.expect(once[i - 1].a < o.a or (once[i - 1].a == o.a and once[i - 1].b < o.b));
        }
        try testing.expectEqual(try foundations(testing.allocator, &bs, .foundation), try foundations(testing.allocator, &bs, .foundation));
    }
}
