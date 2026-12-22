//! The world's factories and the lines between them, as fac-view lays
//! them over the ground (`rail.zig`): each factory's floor projected onto
//! the terrain as a block of foundations, its top 1 m over the lowest
//! ground under it (higher ground inside its box stands through the
//! floor, as it does in the game); a station beside its input
//! side; and the train-ready lines the operator chose, each through the
//! stations of the factories they named in their order, past others on
//! their bypass tracks. Factories are an unordered set: no line is laid
//! until the operator draws one.
//!
//! The ground is read once per foundation, into whole meters; everything
//! after is whole foundations and whole meters (ROADMAP.md Q1.1).

const std = @import("std");
const Allocator = std.mem.Allocator;
const rail = @import("rail.zig");
const plates_mod = @import("ground.zig");
const ghost = @import("ghost.zig");
const command = @import("command.zig");
const world_scene = @import("world_scene.zig");

/// The ground as the planner reads it: the map's plates, or flat at sea
/// level where the view has none.
pub const Terrain = struct {
    plates: ?plates_mod.Ground,

    /// The ground under a foundation: its lowest and highest of its four
    /// corners and middle, a little inside its edges. Where land and sea
    /// both lie under it, the land's: it stands on the land and reaches
    /// out over the water.
    pub fn ground(t: Terrain, c: rail.Cell) rail.Ground {
        const g = t.plates orelse return .{ .lo = 0, .hi = 0 };
        const x0: f64 = @as(f64, @floatFromInt(c.x)) * rail.cell_m;
        const y0: f64 = @as(f64, @floatFromInt(c.y)) * rail.cell_m;
        var lo: f64 = std.math.inf(f64);
        var hi: f64 = -std.math.inf(f64);
        var sea = false;
        for ([_][2]f64{ .{ 0.05, 0.05 }, .{ 7.95, 0.05 }, .{ 0.05, 7.95 }, .{ 7.95, 7.95 }, .{ 4, 4 } }) |o| {
            const z = g.landAt(x0 + o[0], y0 + o[1]) orelse {
                sea = true;
                continue;
            };
            lo = @min(lo, z);
            hi = @max(hi, z);
        }
        if (lo > hi) {
            const s: i32 = @intFromFloat(@floor(plates_mod.sea_m));
            return .{ .lo = s, .hi = s, .land = false, .sea = true };
        }
        return .{ .lo = @intFromFloat(@floor(lo)), .hi = @intFromFloat(@ceil(hi)), .sea = sea };
    }
};

/// A factory's floor as it stands on the ground: the foundations under
/// its box, its top, and the lowest ground its foundations reach down to.
pub const Floor = struct {
    number: u32,
    /// The foundations its box covers, turned or not.
    box: rail.Rect,
    /// The floor's top and the lowest ground under it, in meters.
    top: i32,
    low: i32,
    /// Its station, an index into `Network.stations`.
    station: usize,
};

pub const Network = struct {
    floors: []const Floor,
    /// One a floor, in the floors' order (by factory number).
    stations: []const rail.Station,
    /// The legs of every line, `rail.lines`; each says its line.
    legs: []const rail.Leg,
    /// Each line's stops, as indexes into `floors` and `stations`; a
    /// factory not on the map is left out.
    orders: []const []const usize,

    /// The floor of the world's factory `number`, if it stands on the map.
    pub fn floorOf(n: Network, number: u32) ?Floor {
        for (n.floors) |f| if (f.number == number) return f;
        return null;
    }

    /// The first rule any leg breaks, by leg; null when every leg keeps
    /// every rule.
    pub fn broken(n: Network, terrain: Terrain, gpa: Allocator) Allocator.Error!?struct { leg: usize, why: rail.Broken } {
        const blocked = try blockedOf(gpa, n.floors, n.stations);
        defer gpa.free(blocked);
        for (n.legs, 0..) |leg, k| {
            if (rail.check(terrain, blocked, n.stations[leg.from], n.stations[leg.to], leg)) |why| return .{ .leg = k, .why = why };
        }
        return null;
    }
};

/// A factory floor's top over a turned box of map points (meters, y
/// south), and the lowest ground its foundations reach down to.
pub fn floorTop(terrain: Terrain, corners: [4]ghost.Point) struct { top: i32, low: i32 } {
    const u = under(terrain, corners);
    return .{ .top = floorOver(u.ground), .low = u.ground.lo };
}

/// A floor's top over the ground under it: 1 m over its lowest point.
/// Standing it on the highest would raise a floor at a cliff's foot as a
/// tower of foundations as tall as the cliff.
pub fn floorOver(g: rail.Ground) i32 {
    return g.lo + 1;
}

/// The ground under a turned box of map points (meters, y south): the
/// foundations it covers, and their lowest and highest ground.
fn under(terrain: Terrain, corners: [4]ghost.Point) struct { box: rail.Rect, ground: rail.Ground } {
    var lo: [2]f64 = corners[0];
    var hi: [2]f64 = corners[0];
    for (corners[1..]) |p| {
        lo = .{ @min(lo[0], p[0]), @min(lo[1], p[1]) };
        hi = .{ @max(hi[0], p[0]), @max(hi[1], p[1]) };
    }
    const a = rail.Cell.of(lo[0], lo[1]);
    const b = rail.Cell.of(hi[0], hi[1]);
    var g = terrain.ground(a);
    var y = a.y;
    while (y <= b.y) : (y += 1) {
        var x = a.x;
        while (x <= b.x) : (x += 1) g = g.merge(terrain.ground(.{ .x = x, .y = y }));
    }
    return .{ .box = .{ .min = a, .max = .{ .x = b.x + 1, .y = b.y + 1 } }, .ground = g };
}

/// A factory's station: beside the foundations under its box, on the side
/// its input faces (to the nearest of the four), its platform the row next
/// to the box and its bypass the row beyond, centered on where the line
/// comes in.
pub fn stationOf(g: ghost.Ghost, box: rail.Rect) rail.Station {
    const in_side = command.parseSide(g.floor.in) orelse .west;
    const face = g.bearing(in_side);
    const out: rail.Dir = switch ((face + 45) / 90 % 4) {
        0 => .north,
        1 => .east,
        2 => .south,
        else => .west,
    };
    const w = g.widthM();
    const h = g.heightM();
    const mid: ghost.Point = switch (in_side) {
        .west => .{ 0, h / 2 },
        .east => .{ w, h / 2 },
        .north => .{ w / 2, 0 },
        .south => .{ w / 2, h },
    };
    const at_m = g.ingressAt() orelse g.toMap(mid);
    const at = rail.Cell.of(at_m[0], at_m[1]);
    const axis: rail.Dir = switch (out) {
        .east, .west => .south,
        .north, .south => .east,
    };
    const half = rail.station_cells / 2;
    const start: rail.Cell = switch (out) {
        .west => .{ .x = box.min.x - 2, .y = at.y - half },
        .east => .{ .x = box.max.x + 1, .y = at.y - half },
        .north => .{ .x = at.x - half, .y = box.min.y - 2 },
        .south => .{ .x = at.x - half, .y = box.max.y + 1 },
    };
    return .{ .start = start, .axis = axis, .side = out.back(), .height = 0 };
}

fn blockedOf(gpa: Allocator, floors: []const Floor, stations: []const rail.Station) Allocator.Error![]rail.Rect {
    const blocked = try gpa.alloc(rail.Rect, floors.len + stations.len);
    for (floors, blocked[0..floors.len]) |f, *r| r.* = f.box;
    for (stations, blocked[floors.len..]) |s, *r| r.* = s.rect();
    return blocked;
}

/// Lays the world's floors, stations, and the operator's lines (each the
/// factory numbers it stops at, in order, and the foundations its legs
/// are dragged through, `vias` by line) over `terrain`: memory from
/// `arena`, scratch from `gpa`.
pub fn build(arena: Allocator, gpa: Allocator, terrain: Terrain, w: world_scene.World, chosen: []const []const u32, vias: []const []const rail.Via) Allocator.Error!Network {
    var floors: std.ArrayList(Floor) = .empty;
    var stations: std.ArrayList(rail.Station) = .empty;
    const order = try gpa.alloc(usize, w.factories.len);
    defer gpa.free(order);
    for (order, 0..) |*o, k| o.* = k;
    std.mem.sort(usize, order, w.factories, struct {
        fn less(fs: []const world_scene.Factory, a: usize, b: usize) bool {
            return fs[a].number < fs[b].number;
        }
    }.less);
    for (order) |k| {
        const f = w.factories[k];
        const g = f.ghost orelse continue;
        const u = under(terrain, g.corners());
        const top = floorOver(u.ground);
        var s = stationOf(g, u.box);
        s.height = rail.stationTop(terrain, s, top);
        try floors.append(arena, .{ .number = f.number, .box = u.box, .top = top, .low = u.ground.lo, .station = stations.items.len });
        try stations.append(arena, s);
    }
    const blocked = try blockedOf(gpa, floors.items, stations.items);
    defer gpa.free(blocked);
    const orders = try arena.alloc([]const usize, chosen.len);
    for (orders, chosen) |*o, numbers| {
        var at: std.ArrayList(usize) = .empty;
        for (numbers) |n| for (floors.items, 0..) |fl, k| {
            if (fl.number == n) try at.append(arena, k);
        };
        o.* = at.items;
    }
    const legs = try rail.linesVia(arena, gpa, terrain, blocked, stations.items, orders, vias);
    return .{ .floors = floors.items, .stations = stations.items, .legs = legs, .orders = orders };
}

// ------------------------------------------------------------------- tests

const testing = std.testing;
const floor_scene = @import("floor_scene.zig");

fn testFloor() floor_scene.Floor {
    return .{
        .goals = &.{},
        .fits = true,
        .in = "west",
        .out = "east",
        .cell_m = 2,
        .width = 20,
        .height = 30,
        .foundations = 0,
        .blocks = &.{},
        .belts = &.{},
        .crossings = 0,
        .loops = 0,
        .inputs = &.{},
        .outputs = &.{},
    };
}

fn factory(number: u32, center: ghost.Point, degrees: u16) world_scene.Factory {
    return .{
        .number = number,
        .status = .built,
        .goals = "",
        .place = center,
        .ghost = .{ .floor = testFloor(), .sites = &.{}, .center = center, .degrees = degrees },
    };
}

test "a floor's top stands 1 m over the lowest ground under it; a line's never cuts the ground" {
    try testing.expectEqual(@as(i32, 1), floorOver(.{ .lo = 0, .hi = 0 }));
    try testing.expectEqual(@as(i32, 1), floorOver(.{ .lo = 0, .hi = 20 }));
    try testing.expectEqual(@as(i32, 6), floorOver(.{ .lo = 5, .hi = 5 }));
    try testing.expectEqual(@as(i32, 1), rail.top(.{ .lo = 0, .hi = 0 }));
    try testing.expectEqual(@as(i32, 20), rail.top(.{ .lo = 0, .hi = 20 }));
}

test "a floor on plates stands 1 m over the lowest plate under it, and so does its station where the ground lets it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // A 64 x 64 grid of heights, 10 levels a plate: low to the west, a
    // high plate east of the middle.
    var heights: [64 * 64]u8 = undefined;
    for (0..64) |j| for (0..64) |i| {
        heights[j * 64 + i] = if (i < 32) 80 else 120;
    };
    const t = try plates_mod.bake(arena.allocator(), &heights, 10);
    const terrain: Terrain = .{ .plates = t.ground };
    // Astride the step, a little east of the grid's middle.
    const x_mid = plates_mod.x0_m + plates_mod.size_m / 2;
    const y_mid = plates_mod.y0_m + plates_mod.size_m / 2;
    const f = factory(1, .{ x_mid, y_mid }, 0);
    const ft = floorTop(terrain, f.ghost.?.corners());
    const low = plates_mod.levelM(80);
    try testing.expectEqual(@as(i32, @intFromFloat(@floor(low))) + 1, ft.top);
    try testing.expect(ft.top < @as(i32, @intFromFloat(plates_mod.levelM(120))));
}

test "a station stands beside the input side, outside the box, whichever way the box is turned" {
    const terrain: Terrain = .{ .plates = null };
    for ([_]u16{ 0, 30, 90, 135, 180, 260, 300 }) |degrees| {
        const f = factory(1, .{ 400, -200 }, degrees);
        const u = under(terrain, f.ghost.?.corners());
        const s = stationOf(f.ghost.?, u.box);
        const r = s.rect();
        // Apart from the box, and touching its side.
        const apart = r.max.x <= u.box.min.x or u.box.max.x <= r.min.x or r.max.y <= u.box.min.y or u.box.max.y <= r.min.y;
        try testing.expect(apart);
        // The platform is the row next to the box.
        const p = s.platform(0);
        const next = p.add(s.side, 1);
        try testing.expect(next.x >= u.box.min.x - 1 and next.x <= u.box.max.x and next.y >= u.box.min.y - 1 and next.y <= u.box.max.y);
    }
}

test "no line until the operator draws one; a line through three factories in their order, round and back, keeps every rule" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const terrain: Terrain = .{ .plates = null };
    const fs = [_]world_scene.Factory{
        factory(3, .{ 900, 300 }, 90),
        factory(1, .{ 0, 0 }, 0),
        factory(2, .{ 400, -500 }, 200),
    };
    const w: world_scene.World = .{ .factories = &fs, .power_mw = null, .built_power_mw = 0 };
    const none = try build(arena.allocator(), testing.allocator, terrain, w, &.{}, &.{});
    try testing.expectEqual(@as(usize, 3), none.floors.len);
    try testing.expectEqual(@as(usize, 0), none.legs.len);
    const n = try build(arena.allocator(), testing.allocator, terrain, w, &.{&.{ 3, 1, 2 }}, &.{});
    try testing.expectEqual(@as(u32, 1), n.floors[0].number);
    try testing.expectEqual(@as(u32, 3), n.floors[2].number);
    try testing.expectEqual(@as(usize, 3), n.legs.len);
    try testing.expectEqual(@as(usize, 2), n.legs[0].from);
    for (n.legs) |leg| try testing.expect(leg.routed and leg.level);
    try testing.expectEqual(null, try n.broken(terrain, testing.allocator));
}
