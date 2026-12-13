//! Space: where machines stand and the room they take. The building block
//! of layout (ROADMAP.md step 9): a placement is a machine, a point, and a
//! quarter turn; everything else here is an observation of placements
//! (their boxes, which overlap, the box around them all, the foundations
//! under them, how closely they line up and stack), exact in whole
//! centimeters; arrangements (rows, grids, pairs, stacks) are built from
//! placements alone, below the observations.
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
    pub fn snap(g: Grid, v: Vec3) Vec3 {
        return .{
            .x = snapAxis(v.x, g.origin.x, g.step.x),
            .y = snapAxis(v.y, g.origin.y, g.step.y),
            .z = snapAxis(v.z, g.origin.z, g.step.z),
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

/// How many foundation squares of `squares` the boxes stand over: the squares
/// that the boxes, seen from above, touch with any area. A square under two
/// machines counts once. Work grows with the squares covered, so the grid
/// is meant to be foundation-sized, not centimeter-fine.
pub fn foundations(allocator: std.mem.Allocator, bs: []const Box, squares: Grid) std.mem.Allocator.Error!u64 {
    std.debug.assert(squares.step.x > 0 and squares.step.y > 0);
    const Square = struct {
        x: i64,
        y: i64,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.x < b.x or (a.x == b.x and a.y < b.y);
        }
    };
    var covered: std.ArrayList(Square) = .empty;
    defer covered.deinit(allocator);
    for (bs) |b| {
        if (b.min.x >= b.max.x or b.min.y >= b.max.y) continue;
        const x0 = @divFloor(b.min.x - squares.origin.x, squares.step.x);
        const x1 = @divFloor(b.max.x - 1 - squares.origin.x, squares.step.x);
        const y0 = @divFloor(b.min.y - squares.origin.y, squares.step.y);
        const y1 = @divFloor(b.max.y - 1 - squares.origin.y, squares.step.y);
        var x = x0;
        while (x <= x1) : (x += 1) {
            var y = y0;
            while (y <= y1) : (y += 1) try covered.append(allocator, .{ .x = x, .y = y });
        }
    }
    std.mem.sortUnstable(Square, covered.items, {}, Square.lessThan);
    var count: u64 = 0;
    for (covered.items, 0..) |s, i| {
        if (i == 0 or !std.meta.eql(s, covered.items[i - 1])) count += 1;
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

// ---------------------------------------------------------- arrangements
//
// Plain constructions on the placements above: each returns a new layout,
// which the caller owns, in build order (copy by copy, machine by machine),
// and decides nothing about whether it is a good one. The observations say
// that.

/// Moves every placement of `layout` by `by`, in place.
pub fn translate(layout: []Placement, by: Vec3) void {
    for (layout) |*p| p.* = p.translated(by);
}

/// Turns every placement of `layout` `quarters` quarter turns about the
/// vertical axis through `pivot`, in place.
pub fn rotate(layout: []Placement, pivot: Vec3, quarters: u2) void {
    for (layout) |*p| p.* = p.rotated(pivot, quarters);
}

/// Stands `layout` on a floor whose top is `z`: moves it up or down so its
/// lowest placement stands at `z`, in place.
pub fn standOn(layout: []Placement, z: i64) void {
    if (layout.len == 0) return;
    var lowest = layout[0].at.z;
    for (layout[1..]) |p| lowest = @min(lowest, p.at.z);
    translate(layout, .{ .x = 0, .y = 0, .z = z - lowest });
}

/// `times` copies of `layout`, the k-th moved by k times `step`.
pub fn repeat(allocator: std.mem.Allocator, layout: Layout, times: usize, step: Vec3) std.mem.Allocator.Error![]Placement {
    const result = try allocator.alloc(Placement, layout.len * times);
    for (0..times) |k| {
        const n: i64 = @intCast(k);
        const by: Vec3 = .{ .x = step.x * n, .y = step.y * n, .z = step.z * n };
        for (layout, result[k * layout.len ..][0..layout.len]) |p, *out| out.* = p.translated(by);
    }
    return result;
}

/// `n` machines in a row along x, `pitch` apart, all at `yaw`, the middle
/// of the row on the origin (an odd span puts the extra centimeter on the
/// positive side).
pub fn row(allocator: std.mem.Allocator, machine: catalog.MachineIndex, n: usize, yaw: Yaw, pitch: i64) std.mem.Allocator.Error![]Placement {
    const one = [_]Placement{.{ .machine = machine, .at = .zero, .yaw = yaw }};
    const result = try repeat(allocator, &one, n, .{ .x = pitch, .y = 0, .z = 0 });
    centreAlong(result, .x, pitch, n);
    return result;
}

/// `rows` copies of `layout` side by side along y, `row_pitch` apart, their
/// middle where `layout` was.
pub fn grid(allocator: std.mem.Allocator, layout: Layout, rows: usize, row_pitch: i64) std.mem.Allocator.Error![]Placement {
    const result = try repeat(allocator, layout, rows, .{ .x = 0, .y = row_pitch, .z = 0 });
    centreAlong(result, .y, row_pitch, rows);
    return result;
}

/// Two copies of `layout`, `spacing` apart along y, the second turned a
/// half turn about its own middle (halfway between its least and greatest
/// point along x) so the two face each other, machine across from machine:
/// the pair of rows that share a belt down the aisle between them. For a
/// layout centred on the origin, such as a row, the pair is too. fac has no
/// machine's port positions yet (see `Port`), so facing means turned
/// toward each other, not that the ports meet.
pub fn pair(allocator: std.mem.Allocator, layout: Layout, spacing: i64) std.mem.Allocator.Error![]Placement {
    const result = try repeat(allocator, layout, 2, .{ .x = 0, .y = spacing, .z = 0 });
    const second = result[layout.len..];
    rotate(second, .{ .x = 0, .y = spacing, .z = 0 }, 2);
    // The turn about x = 0 sent x to -x; send it about the middle instead,
    // which may be a half centimeter: x to least + greatest - x.
    if (layout.len > 0) {
        var least = layout[0].at.x;
        var greatest = least;
        for (layout[1..]) |p| {
            least = @min(least, p.at.x);
            greatest = @max(greatest, p.at.x);
        }
        translate(second, .{ .x = least + greatest, .y = 0, .z = 0 });
    }
    centreAlong(result, .y, spacing, 2);
    return result;
}

/// `floors` copies of `layout`, one above another, `floor_height` apart:
/// the first where `layout` stands, the rest above it.
pub fn stack(allocator: std.mem.Allocator, layout: Layout, floors: usize, floor_height: i64) std.mem.Allocator.Error![]Placement {
    return repeat(allocator, layout, floors, .{ .x = 0, .y = 0, .z = floor_height });
}

/// Moves `n` copies spaced `step` apart along `axis` back by half their
/// span, so their middle is where the first copy was.
fn centreAlong(layout: []Placement, axis: Axis, step: i64, n: usize) void {
    if (n == 0) return;
    const half = @divFloor(step * @as(i64, @intCast(n - 1)), 2);
    translate(layout, switch (axis) {
        .x => .{ .x = -half, .y = 0, .z = 0 },
        .y => .{ .x = 0, .y = -half, .z = 0 },
    });
}

// ---------------------------------------------------------------- ports
//
// Where belts and pipes meet a machine. A port is data about a machine,
// in its own frame at r0, like its footprint; where it lands in the world
// follows from the placement, and a manifold is an observation of where
// one belt along a row would meet each machine's port.

/// What a port carries.
pub const Carries = enum { belt, pipe };

/// Whether a port takes items in or gives them out.
pub const Flow = enum { input, output };

/// One port of a machine at r0: what it carries, which way it flows,
/// where its face is from the centre of the machine's base, and the way
/// it points out of the machine (r0 toward +x, r90 toward +y).
pub const Port = struct {
    carries: Carries,
    flow: Flow,
    at: Vec3,
    faces: Yaw,

    /// Where the port's face is in the world for a machine at `p`.
    pub fn of(port: Port, p: Placement) Vec3 {
        return p.at.add(port.at.turned(@backingInt(p.yaw)));
    }

    /// The way the port points in the world for a machine at `p`.
    pub fn facing(port: Port, p: Placement) Yaw {
        return port.faces.turned(@backingInt(p.yaw));
    }
};

/// One step of `distance` in the direction `yaw` points.
pub fn toward(yaw: Yaw, distance: i64) Vec3 {
    return (Vec3{ .x = distance, .y = 0, .z = 0 }).turned(@backingInt(yaw));
}

/// The `nth` port of `ports` that carries `carries` and flows `flow`,
/// counting from 0, or null when there are fewer.
pub fn nthPort(ports: []const Port, carries: Carries, flow: Flow, nth: usize) ?Port {
    var seen: usize = 0;
    for (ports) |port| {
        if (port.carries != carries or port.flow != flow) continue;
        if (seen == nth) return port;
        seen += 1;
    }
    return null;
}

/// One straight belt or pipe that meets a port of every machine in a
/// layout: its two ends, and where on it each machine is fed or drained.
pub const Manifold = struct {
    /// The line's ends, the lesser first along the axis it runs on.
    from: Vec3,
    to: Vec3,
    /// One for each placement, in layout order.
    taps: []Tap,

    /// Where one machine meets the line: a splitter (for an input) or a
    /// merger (for an output) at `on_line`, and a short run from there to
    /// the machine's port.
    pub const Tap = struct {
        placement: usize,
        on_line: Vec3,
        port: Vec3,
    };
};

pub const ManifoldError = error{
    /// A placement names a machine past the end of `ports`.
    UnknownMachine,
    /// A machine has no `nth` port of the kind asked for.
    NoSuchPort,
    /// The taps do not fall on one straight horizontal line: the ports
    /// do not line up, or point along the line rather than across it.
    NotInLine,
};

/// The manifold that meets, for every placement of `layout`, its `nth`
/// port that carries `carries` and flows `flow`, `lane` out from the
/// port's face: the line runs across the way the ports point. `ports` holds
/// each machine's ports, by machine index. The caller owns `taps`.
///
/// Ports facing each other across an aisle meet one line between them
/// when `lane` is half the gap, as in a pair of rows. `lane` is at least
/// 0, so the line is never behind a port.
pub fn manifold(
    allocator: std.mem.Allocator,
    layout: Layout,
    ports: []const []const Port,
    carries: Carries,
    flow: Flow,
    nth: usize,
    lane: i64,
) (ManifoldError || std.mem.Allocator.Error)!Manifold {
    std.debug.assert(lane >= 0);
    const taps = try allocator.alloc(Manifold.Tap, layout.len);
    errdefer allocator.free(taps);
    var axis: ?Axis = null;
    for (layout, taps, 0..) |p, *tap, index| {
        if (p.machine >= ports.len) return error.UnknownMachine;
        const port = nthPort(ports[p.machine], carries, flow, nth) orelse return error.NoSuchPort;
        const face = port.of(p);
        const facing = port.facing(p);
        tap.* = .{ .placement = index, .on_line = face.add(toward(facing, lane)), .port = face };
        // A port pointing along y feeds a line along x, and the other way.
        const across: Axis = if (facing.across()) .x else .y;
        if (axis) |a| {
            if (a != across) return error.NotInLine;
        } else axis = across;
        const first = taps[0].on_line;
        const off = switch (across) {
            .x => tap.on_line.y != first.y,
            .y => tap.on_line.x != first.x,
        };
        if (off or tap.on_line.z != first.z) return error.NotInLine;
    }
    if (layout.len == 0) return .{ .from = .zero, .to = .zero, .taps = taps };
    var from = taps[0].on_line;
    var to = from;
    for (taps[1..]) |tap| switch (axis.?) {
        .x => {
            if (tap.on_line.x < from.x) from = tap.on_line;
            if (tap.on_line.x > to.x) to = tap.on_line;
        },
        .y => {
            if (tap.on_line.y < from.y) from = tap.on_line;
            if (tap.on_line.y > to.y) to = tap.on_line;
        },
    };
    return .{ .from = from, .to = to, .taps = taps };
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
    for (catalog.machine_sizes) |entry| {
        const f: Footprint = .of(entry.size);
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
        const squares: Grid = .{ .origin = randomVec(random, 800), .step = Grid.foundation.step };
        // Brute force: every square in reach, asked whether any box covers
        // some of it.
        var expected: u64 = 0;
        var sx: i64 = -10;
        while (sx <= 10) : (sx += 1) {
            var sy: i64 = -10;
            while (sy <= 10) : (sy += 1) {
                const x0 = squares.origin.x + sx * 800;
                const y0 = squares.origin.y + sy * 800;
                for (bs[0..n]) |b| {
                    if (b.min.x < x0 + 800 and x0 < b.max.x and b.min.y < y0 + 800 and y0 < b.max.y) {
                        expected += 1;
                        break;
                    }
                }
            }
        }
        try testing.expectEqual(expected, try foundations(testing.allocator, bs[0..n], squares));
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

fn boxesOf(footprint: Footprint, layout: Layout) ![]Box {
    const result = try testing.allocator.alloc(Box, layout.len);
    for (layout, result) |p, *b| b.* = .of(footprint, p);
    return result;
}

test "a row: n machines along x, the middle on the origin" {
    const placed = try row(testing.allocator, 3, 4, .r90, 1000);
    defer testing.allocator.free(placed);
    const xs = [_]i64{ -1500, -500, 500, 1500 };
    for (placed, xs) |p, x| try testing.expectEqual(Placement{ .machine = 3, .at = .{ .x = x, .y = 0, .z = 0 }, .yaw = .r90 }, p);
    const none = try row(testing.allocator, 0, 0, .r0, 800);
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "a pair: two rows facing each other across an aisle" {
    const one = try row(testing.allocator, 0, 2, .r0, 800);
    defer testing.allocator.free(one);
    // Constructors are 10 m deep along y: 14 m apart leaves a 4 m aisle.
    const two = try pair(testing.allocator, one, 1400);
    defer testing.allocator.free(two);
    try testing.expectEqualSlices(Placement, &.{
        .{ .machine = 0, .at = .{ .x = -400, .y = -700, .z = 0 }, .yaw = .r0 },
        .{ .machine = 0, .at = .{ .x = 400, .y = -700, .z = 0 }, .yaw = .r0 },
        .{ .machine = 0, .at = .{ .x = 400, .y = 700, .z = 0 }, .yaw = .r180 },
        .{ .machine = 0, .at = .{ .x = -400, .y = 700, .z = 0 }, .yaw = .r180 },
    }, two);
    const bs = try boxesOf(constructor, two);
    defer testing.allocator.free(bs);
    try testing.expectEqual(@as(i64, 400), bs[2].min.y - bs[0].max.y);

    // A row whose span is odd sits half a centimeter off the origin; the
    // second row still stands machine across from machine.
    const odd = try row(testing.allocator, 0, 2, .r0, 801);
    defer testing.allocator.free(odd);
    const odd_two = try pair(testing.allocator, odd, 1400);
    defer testing.allocator.free(odd_two);
    try testing.expectEqual(odd_two[0].at.x, odd_two[3].at.x);
    try testing.expectEqual(odd_two[1].at.x, odd_two[2].at.x);
}

test "a grid, stood on a floor and stacked" {
    const one = try row(testing.allocator, 0, 3, .r0, 800);
    defer testing.allocator.free(one);
    const rows = try grid(testing.allocator, one, 2, 1000);
    defer testing.allocator.free(rows);
    try testing.expectEqual(@as(usize, 6), rows.len);
    try testing.expectEqual(Vec3{ .x = -800, .y = -500, .z = 0 }, rows[0].at);
    try testing.expectEqual(Vec3{ .x = 800, .y = 500, .z = 0 }, rows[5].at);
    standOn(rows, 400);
    try testing.expectEqual(@as(i64, 400), rows[3].at.z);
    const floors = try stack(testing.allocator, rows, 3, 1000);
    defer testing.allocator.free(floors);
    try testing.expectEqual(@as(usize, 18), floors.len);
    try testing.expectEqual(@as(i64, 2400), floors[17].at.z);
    try testing.expectEqual(rows[5].at.x, floors[17].at.x);
}

test "property: rows, grids, pairs, and stacks at the least spacing never overlap, and are as big as their parts" {
    var prng: std.Random.DefaultPrng = .init(0x5BACE_0007);
    const random = prng.random();
    for (0..300) |_| {
        const f = randomFootprint(random);
        const yaw = randomYaw(random);
        const n = random.intRangeAtMost(usize, 1, 6);
        const rows = random.intRangeAtMost(usize, 1, 3);
        const floors = random.intRangeAtMost(usize, 1, 3);
        const aisle = 100 * random.intRangeAtMost(i64, 0, 8);
        const depth = minPitch(f, yaw, .y);
        const one = try row(testing.allocator, 0, n, yaw, minPitch(f, yaw, .x));
        defer testing.allocator.free(one);
        const paired = try pair(testing.allocator, one, depth + aisle);
        defer testing.allocator.free(paired);
        const plane = try grid(testing.allocator, paired, rows, 2 * depth + aisle);
        defer testing.allocator.free(plane);
        const plane_boxes = try boxesOf(f, plane);
        defer testing.allocator.free(plane_boxes);
        const tower = try stack(testing.allocator, plane, floors, minFloorHeight(plane_boxes));
        defer testing.allocator.free(tower);
        const bs = try boxesOf(f, tower);
        defer testing.allocator.free(bs);
        try testing.expectEqual(n * 2 * rows * floors, tower.len);
        const got = try overlaps(testing.allocator, bs);
        defer testing.allocator.free(got);
        try testing.expectEqual(@as(usize, 0), got.len);
        // Flush along the row, an aisle inside each pair, flush between
        // pairs and floors: the bounds are the parts added up.
        const e = f.extent(yaw);
        const all = bounds(bs).?;
        try testing.expectEqual(@as(i64, @intCast(n - 1)) * minPitch(f, yaw, .x) + e.x, all.max.x - all.min.x);
        try testing.expectEqual(@as(i64, @intCast(rows)) * (2 * depth + aisle) - (depth - e.y), all.max.y - all.min.y);
        try testing.expectEqual(@as(i64, @intCast(floors - 1)) * minFloorHeight(plane_boxes) + e.z, all.max.z - all.min.z);
        // A pair's second row faces the first.
        for (paired[0..n], paired[n..]) |a, b| try testing.expectEqual(a.yaw.turned(2), b.yaw);
    }
}

test "property: a stack one step lower than its least floor height always overlaps" {
    for (catalog.machine_sizes) |entry| {
        const f: Footprint = .of(entry.size);
        const one = [_]Placement{.{ .machine = 0, .at = .zero }};
        const height = minFloorHeight(&.{Box.of(f, one[0])});
        const tower = try stack(testing.allocator, &one, 2, height - Grid.foundation_step_cm);
        defer testing.allocator.free(tower);
        try testing.expect(Box.of(f, tower[0]).overlaps(.of(f, tower[1])));
    }
}

test "property: translating and rotating a whole layout in place match each placement's own" {
    var prng: std.Random.DefaultPrng = .init(0x5BACE_0008);
    const random = prng.random();
    for (0..2000) |_| {
        var layout: [6]Placement = undefined;
        for (&layout) |*p| p.* = .{ .machine = random.int(u16), .at = randomVec(random, 1 << 30), .yaw = randomYaw(random) };
        var moved = layout;
        const by = randomVec(random, 1 << 30);
        translate(&moved, by);
        var turned = layout;
        const pivot = randomVec(random, 1 << 30);
        const quarters = random.int(u2);
        rotate(&turned, pivot, quarters);
        for (layout, moved, turned) |p, m, t| {
            try testing.expectEqual(p.translated(by), m);
            try testing.expectEqual(p.rotated(pivot, quarters), t);
        }
    }
}

// A made-up machine with a constructor's box and one belt port at each
// end, a metre up: the input on the back (-y), the output on the front.
const test_ports = [_]Port{
    .{ .carries = .belt, .flow = .input, .at = .{ .x = 0, .y = -500, .z = 100 }, .faces = .r270 },
    .{ .carries = .belt, .flow = .output, .at = .{ .x = 0, .y = 500, .z = 100 }, .faces = .r90 },
};

test "a port turns and moves with its machine" {
    const p: Placement = .{ .machine = 0, .at = .{ .x = 1000, .y = 0, .z = 400 }, .yaw = .r90 };
    // At r90 the back (-y) turns to +x.
    try testing.expectEqual(Vec3{ .x = 1500, .y = 0, .z = 500 }, test_ports[0].of(p));
    try testing.expectEqual(Yaw.r0, test_ports[0].facing(p));
    try testing.expectEqual(Vec3{ .x = 0, .y = -300, .z = 0 }, toward(.r270, 300));
    try testing.expectEqual(@as(?Port, null), nthPort(&test_ports, .belt, .input, 1));
    try testing.expectEqual(@as(?Port, null), nthPort(&test_ports, .pipe, .input, 0));
}

test "a manifold behind a row meets every input" {
    const ports = [_][]const Port{&test_ports};
    const one = try row(testing.allocator, 0, 3, .r0, 800);
    defer testing.allocator.free(one);
    const m = try manifold(testing.allocator, one, &ports, .belt, .input, 0, 200);
    defer testing.allocator.free(m.taps);
    try testing.expectEqual(Vec3{ .x = -800, .y = -700, .z = 100 }, m.from);
    try testing.expectEqual(Vec3{ .x = 800, .y = -700, .z = 100 }, m.to);
    for (m.taps, one, 0..) |tap, p, index| {
        try testing.expectEqual(index, tap.placement);
        try testing.expectEqual(Vec3{ .x = p.at.x, .y = -500, .z = 100 }, tap.port);
        try testing.expectEqual(Vec3{ .x = p.at.x, .y = -700, .z = 100 }, tap.on_line);
    }
    // The outputs meet a line on the other side.
    const out = try manifold(testing.allocator, one, &ports, .belt, .output, 0, 200);
    defer testing.allocator.free(out.taps);
    try testing.expectEqual(@as(i64, 700), out.from.y);
    try testing.expectError(error.NoSuchPort, manifold(testing.allocator, one, &ports, .belt, .input, 1, 200));
    try testing.expectError(error.NoSuchPort, manifold(testing.allocator, one, &ports, .pipe, .input, 0, 200));
    try testing.expectError(error.UnknownMachine, manifold(testing.allocator, one, &.{}, .belt, .input, 0, 200));
}

test "a pair whose outputs face the aisle shares one line down its middle" {
    const ports = [_][]const Port{&test_ports};
    const one = try row(testing.allocator, 0, 2, .r0, 800);
    defer testing.allocator.free(one);
    // 10 m deep, 14 m apart: a 4 m aisle between the fronts, so 2 m each.
    const two = try pair(testing.allocator, one, 1400);
    defer testing.allocator.free(two);
    const m = try manifold(testing.allocator, two, &ports, .belt, .output, 0, 200);
    defer testing.allocator.free(m.taps);
    try testing.expectEqual(Vec3{ .x = -400, .y = 0, .z = 100 }, m.from);
    try testing.expectEqual(Vec3{ .x = 400, .y = 0, .z = 100 }, m.to);
    // A row turned a quarter has its ports pointing along the row.
    const turned_row = try row(testing.allocator, 0, 2, .r90, 1000);
    defer testing.allocator.free(turned_row);
    try testing.expectError(error.NotInLine, manifold(testing.allocator, turned_row, &ports, .belt, .input, 0, 200));
    // Any other lane leaves the two rows' taps on two lines.
    try testing.expectError(error.NotInLine, manifold(testing.allocator, two, &ports, .belt, .output, 0, 100));
    // The inputs point away from the aisle, to two lines.
    try testing.expectError(error.NotInLine, manifold(testing.allocator, two, &ports, .belt, .input, 0, 200));
}

test "property: a manifold moves and turns with its row (seed 0x5BACE_0009)" {
    var prng = std.Random.DefaultPrng.init(0x5BACE_0009);
    const random = prng.random();
    const ports = [_][]const Port{&test_ports};
    for (0..200) |_| {
        const n = random.intRangeAtMost(usize, 1, 6);
        // Across the row; at r90 or r270 the ports point along it.
        const yaw: Yaw = if (random.boolean()) .r0 else .r180;
        const lane = random.intRangeAtMost(i64, 0, 1000);
        const layout = try row(testing.allocator, 0, n, yaw, random.intRangeAtMost(i64, 100, 2000));
        defer testing.allocator.free(layout);
        const m = try manifold(testing.allocator, layout, &ports, .belt, .input, 0, lane);
        defer testing.allocator.free(m.taps);
        const by = randomVec(random, 100_000);
        const quarters: u2 = @intCast(random.intRangeAtMost(u8, 0, 3));
        const pivot = randomVec(random, 100_000);
        translate(layout, by);
        rotate(layout, pivot, quarters);
        const moved = try manifold(testing.allocator, layout, &ports, .belt, .input, 0, lane);
        defer testing.allocator.free(moved.taps);
        // The ends move and turn too, though a turn may swap which is
        // the lesser.
        const ends = [2]Vec3{
            pivot.add(m.from.add(by).sub(pivot).turned(quarters)),
            pivot.add(m.to.add(by).sub(pivot).turned(quarters)),
        };
        try testing.expect((std.meta.eql(ends[0], moved.from) and std.meta.eql(ends[1], moved.to)) or
            (std.meta.eql(ends[1], moved.from) and std.meta.eql(ends[0], moved.to)));
        for (m.taps, moved.taps) |a, b| {
            try testing.expectEqual(pivot.add(a.on_line.add(by).sub(pivot).turned(quarters)), b.on_line);
            try testing.expectEqual(pivot.add(a.port.add(by).sub(pivot).turned(quarters)), b.port);
        }
        // Every tap is `lane` from its port.
        for (moved.taps) |tap| {
            const d = tap.on_line.sub(tap.port);
            try testing.expectEqual(lane, @as(i64, @intCast(@abs(d.x) + @abs(d.y))));
            try testing.expectEqual(@as(i64, 0), d.z);
        }
    }
}
