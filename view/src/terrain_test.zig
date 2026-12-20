//! The terrain lines up with the map: the heights in terrain/ground.u8 put
//! the map's resource nodes where the game has them. The player's test:
//! bauxite (aluminium) stands high, and at least one uranium node stands
//! very high. And each node on land is near the ground's height there.

const std = @import("std");
const fac = @import("fac");
const dataset = @import("dataset").dataset;
const ground = fac.view.ground;

const heights = @embedFile("terrain_heights");

/// The ground with each cell at its own height, not cut into bands.
fn rawGround(arena: std.mem.Allocator) !ground.Ground {
    const n = std.math.sqrt(heights.len);
    const plates = try arena.alloc(u8, heights.len);
    for (plates, heights) |*p, h| p.* = if (h > ground.sea_level) h else 0;
    return .{ .cells = @intCast(n), .plates = plates };
}

/// The land's height in meters at fraction `q` of the way up its cells.
fn landQuantile(arena: std.mem.Allocator, q: f64) !f64 {
    var land: std.ArrayList(u8) = .empty;
    for (heights) |h| if (h > ground.sea_level) try land.append(arena, h);
    std.mem.sortUnstable(u8, land.items, {}, std.sort.asc(u8));
    const at: usize = @intFromFloat(@as(f64, @floatFromInt(land.items.len)) * q);
    return ground.levelM(@floatFromInt(land.items[at]));
}

/// Where the ground stands under each node of the resource named `name`.
fn standing(arena: std.mem.Allocator, g: ground.Ground, name: []const u8) ![]const f64 {
    var out: std.ArrayList(f64) = .empty;
    for (dataset.map.nodes) |node| {
        if (!std.mem.eql(u8, dataset.items[node.resource].name, name)) continue;
        try out.append(arena, g.at(@as(f64, @floatFromInt(node.position.x)) / 100, @as(f64, @floatFromInt(node.position.y)) / 100));
    }
    return out.items;
}

test "bauxite stands high on the terrain, and a uranium node very high" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try rawGround(a);
    const p75 = try landQuantile(a, 0.75);
    const p95 = try landQuantile(a, 0.95);
    const bauxite = try standing(a, g, "Bauxite");
    try std.testing.expect(bauxite.len > 0);
    var high: usize = 0;
    for (bauxite) |z| high += @intFromBool(z > p75);
    // More than half of the bauxite nodes on the land's top quarter.
    try std.testing.expect(high * 2 > bauxite.len);
    var top: usize = 0;
    for (try standing(a, g, "Uranium")) |z| top += @intFromBool(z >= p95);
    // At least one uranium node on the land's top twentieth.
    try std.testing.expect(top >= 1);
}

test "nodes on land stand near the ground's height there" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try rawGround(a);
    var misses: std.ArrayList(f64) = .empty;
    for (dataset.map.nodes) |node| {
        const z = g.at(@as(f64, @floatFromInt(node.position.x)) / 100, @as(f64, @floatFromInt(node.position.y)) / 100);
        if (z <= ground.sea_m) continue;
        try misses.append(a, @abs(z - @as(f64, @floatFromInt(node.position.z)) / 100));
    }
    // Most nodes are on land, and the middle one misses by little: moved
    // 200 m any way, fewer stand on land and the miss doubles.
    try std.testing.expect(misses.items.len * 10 > dataset.map.nodes.len * 8);
    std.mem.sortUnstable(f64, misses.items, {}, std.sort.asc(f64));
    try std.testing.expect(misses.items[misses.items.len / 2] < 15);
}
