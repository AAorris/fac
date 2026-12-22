//! The map's ground, as fac-view draws it under the factories, cut as the
//! Terrain plates page cuts it: the land in height bands, each band's
//! ground a flat plate, a wall where a plate steps down to the next with a
//! light rim along its top, and the sea one flat sheet. It reads a grid of
//! heights over the whole map (`view/terrain/terrain.py` makes one from a
//! heightmap), and says how high the ground stands at a map point, so the
//! map can stand a factory, a node, and the origin on it.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The grid's square on the map, in meters: x east, y south.
pub const x0_m = -3246.9883;
pub const y0_m = -3750.0;
pub const size_m = 7500.0;
/// A gray level's height, and where level 0 would stand: the line through
/// the resource nodes' heights.
pub const m_per_level = 1.9479;
pub const zero_level_m = -117.2794;
/// The sea's gray level; 0 is off the map.
pub const sea_level = 46;

pub fn levelM(level: f64) f64 {
    return level * m_per_level + zero_level_m;
}

/// The sea's height, in meters.
pub const sea_m = levelM(sea_level);

/// A corner of a quad or an end of a line: meters, x east, y north, z up.
pub const Point = [3]f32;
pub const Quad = struct { corners: [4]Point, rgb: [3]f32 };
pub const Line = struct { ends: [2]Point, rgb: [3]f32 };

/// The ground's plates, a cell each: how high the ground stands at a map
/// point. The sea, and anywhere off the map, stand at the sea's height.
pub const Ground = struct {
    cells: u32,
    /// Row by row from the north-west: each cell's plate as a gray level,
    /// 0 for no land.
    plates: []const u8,

    /// The ground's height in meters at a map point in meters, x east and
    /// y south.
    pub fn at(g: Ground, x_m: f64, y_south_m: f64) f64 {
        return g.landAt(x_m, y_south_m) orelse sea_m;
    }

    /// The land's height in meters at a map point in meters, x east and
    /// y south; null on the sea or off the map.
    pub fn landAt(g: Ground, x_m: f64, y_south_m: f64) ?f64 {
        const n: f64 = @floatFromInt(g.cells);
        const fx = (x_m - x0_m) / size_m * n;
        const fy = (y_south_m - y0_m) / size_m * n;
        if (!(fx >= 0 and fy >= 0 and fx < n and fy < n)) return null;
        const i: usize = @intFromFloat(fx);
        const j: usize = @intFromFloat(fy);
        const level = g.plates[j * g.cells + i];
        return if (level == 0) null else levelM(@floatFromInt(level));
    }

    /// The highest ground under a box over `corners` (meters, x east, y
    /// south): its corners, its middle, and points between, a cell or
    /// so apart, so a plate inside the box counts too.
    pub fn highest(g: Ground, corners: [4][2]f64) f64 {
        var top: f64 = sea_m;
        const step = size_m / @as(f64, @floatFromInt(g.cells)) / 2;
        const u = .{ corners[1][0] - corners[0][0], corners[1][1] - corners[0][1] };
        const v = .{ corners[3][0] - corners[0][0], corners[3][1] - corners[0][1] };
        const nu: usize = @min(64, @as(usize, @intFromFloat(@ceil(@sqrt(u[0] * u[0] + u[1] * u[1]) / step))) + 1);
        const nv: usize = @min(64, @as(usize, @intFromFloat(@ceil(@sqrt(v[0] * v[0] + v[1] * v[1]) / step))) + 1);
        for (0..nu + 1) |a| for (0..nv + 1) |b| {
            const s = @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(nu));
            const t = @as(f64, @floatFromInt(b)) / @as(f64, @floatFromInt(nv));
            top = @max(top, g.at(corners[0][0] + u[0] * s + v[0] * t, corners[0][1] + u[1] * s + v[1] * t));
        };
        return top;
    }
};

/// What the map draws for the ground.
pub const Terrain = struct {
    quads: []const Quad,
    lines: []const Line,
    ground: Ground,
};

pub const Error = error{Malformed} || Allocator.Error;

/// A node this far over the sea stands on land, whatever the grid says, in
/// meters: the grid's cells are 14.6 m, and a ledge or a stack of rock a
/// node stands on can be narrower than one, so the grid reads the sea
/// there. Nodes lower than this stand at the shore, as the grid has them.
pub const node_over_sea_m = 15;
/// How far around such a node the ground stands at the node's height, in
/// meters: room for a factory's floor on the node.
pub const node_ground_m = 48;

/// The grid of heights (as `bake` takes it) with land under every node the
/// game puts more than `node_over_sea_m` over the sea: each cell the grid
/// calls the sea within `node_ground_m` of such a node stands at the
/// node's height. Land the grid has stays as it is. Nodes are map points
/// in meters, x east, y south, z up.
pub fn standNodes(arena: Allocator, heights: []const u8, nodes: []const [3]f64) Error![]u8 {
    const n = std.math.sqrt(heights.len);
    if (n < 2 or n * n != heights.len) return error.Malformed;
    const out = try arena.dupe(u8, heights);
    const cell_m = size_m / @as(f64, @floatFromInt(n));
    const reach: i64 = @intFromFloat(@ceil(node_ground_m / cell_m));
    for (nodes) |p| {
        if (!(p[2] > sea_m + node_over_sea_m)) continue;
        const level: u8 = @intFromFloat(std.math.clamp(@round((p[2] - zero_level_m) / m_per_level), sea_level + 1, 255));
        const ci: i64 = @intFromFloat(@floor((p[0] - x0_m) / cell_m));
        const cj: i64 = @intFromFloat(@floor((p[1] - y0_m) / cell_m));
        var j = cj - reach;
        while (j <= cj + reach) : (j += 1) {
            var i = ci - reach;
            while (i <= ci + reach) : (i += 1) {
                if (i < 0 or j < 0 or i >= n or j >= n) continue;
                const mx = x0_m + (@as(f64, @floatFromInt(i)) + 0.5) * cell_m - p[0];
                const my = y0_m + (@as(f64, @floatFromInt(j)) + 0.5) * cell_m - p[1];
                if (mx * mx + my * my > node_ground_m * node_ground_m) continue;
                const k: usize = @intCast(j * @as(i64, @intCast(n)) + i);
                if (out[k] <= sea_level) out[k] = level;
            }
        }
    }
    return out;
}

/// Cuts a grid of heights (cells x cells gray levels, row by row from the
/// north-west: 0 off the map, the sea's level the sea, above it land) into
/// plates `band` levels tall.
pub fn bake(arena: Allocator, heights: []const u8, band: u8) Error!Terrain {
    const n = std.math.sqrt(heights.len);
    if (n < 2 or n * n != heights.len or band == 0) return error.Malformed;
    const cell_m = size_m / @as(f64, @floatFromInt(n));
    const Kind = enum(u2) { off, sea, land };
    const kind = try arena.alloc(Kind, n * n);
    const plates = try arena.alloc(u8, n * n);
    for (heights, kind, plates) |h, *k, *p| {
        k.* = if (h == 0) .off else if (h <= sea_level) .sea else .land;
        p.* = if (k.* == .land) @max(sea_level + 1, h / band * band) else 0;
    }
    // How open each cell is to the sky: the land around it, a few cells
    // out, against its own height.
    const blur_r: usize = @max(2, n / 40);
    const sums = try arena.alloc(f64, (n + 1) * (n + 1));
    @memset(sums, 0);
    for (0..n) |j| for (0..n) |i| {
        const h: f64 = @floatFromInt(@max(heights[j * n + i], sea_level));
        sums[(j + 1) * (n + 1) + i + 1] = h + sums[j * (n + 1) + i + 1] + sums[(j + 1) * (n + 1) + i] - sums[j * (n + 1) + i];
    };
    const open = try arena.alloc(f32, n * n);
    for (0..n) |j| for (0..n) |i| {
        const r_lo = j -| blur_r;
        const c_lo = i -| blur_r;
        const r_hi = @min(n, j + blur_r + 1);
        const c_hi = @min(n, i + blur_r + 1);
        const area: f64 = @floatFromInt((r_hi - r_lo) * (c_hi - c_lo));
        const mean = (sums[r_hi * (n + 1) + c_hi] - sums[r_lo * (n + 1) + c_hi] - sums[r_hi * (n + 1) + c_lo] + sums[r_lo * (n + 1) + c_lo]) / area;
        const h: f64 = @floatFromInt(@max(heights[j * n + i], sea_level));
        open[j * n + i] = @floatCast(std.math.clamp(1 - (mean - h) / 25, 0.45, 1));
    };

    var quads: std.ArrayList(Quad) = .empty;
    var lines: std.ArrayList(Line) = .empty;
    const xy = struct {
        fn at(i: usize, j: usize, c: f64) [2]f32 {
            return .{ @floatCast(x0_m + @as(f64, @floatFromInt(i)) * c), @floatCast(-(y0_m + @as(f64, @floatFromInt(j)) * c)) };
        }
    }.at;
    const flat = struct {
        fn quad(a: [2]f32, b: [2]f32, z: f32, rgb: [3]f32) Quad {
            return .{ .corners = .{ .{ a[0], b[1], z }, .{ b[0], b[1], z }, .{ b[0], a[1], z }, .{ a[0], a[1], z } }, .rgb = rgb };
        }
    }.quad;

    // Plates: runs of land at one height along a row, joined down the rows
    // while they match, as rectangles.
    const done = try arena.alloc(bool, n * n);
    @memset(done, false);
    for (0..n) |j| {
        var i: usize = 0;
        while (i < n) {
            const k = j * n + i;
            if (kind[k] != .land or done[k]) {
                i += 1;
                continue;
            }
            const z = plates[k];
            var run_end = i;
            while (run_end + 1 < n and kind[j * n + run_end + 1] == .land and plates[j * n + run_end + 1] == z and !done[j * n + run_end + 1]) run_end += 1;
            var rows_end = j;
            grow: while (rows_end + 1 < n) {
                for (i..run_end + 1) |c| {
                    const kk = (rows_end + 1) * n + c;
                    if (kind[kk] != .land or plates[kk] != z or done[kk]) break :grow;
                }
                rows_end += 1;
            }
            var light: f32 = 0;
            for (j..rows_end + 1) |r| for (i..run_end + 1) |c| {
                done[r * n + c] = true;
                light += open[r * n + c];
            };
            light /= @floatFromInt((rows_end - j + 1) * (run_end - i + 1));
            const t: f32 = @floatCast(std.math.clamp((@as(f64, @floatFromInt(z)) - sea_level) / (200.0 - sea_level), 0, 1));
            const v = (0.22 + 0.34 * t) * (0.55 + 0.45 * light);
            try quads.append(arena, flat(xy(i, j, cell_m), xy(run_end + 1, rows_end + 1, cell_m), @floatCast(levelM(@floatFromInt(z))), .{ v * 0.96, v * 0.99, v * 1.04 }));
            i = run_end + 1;
        }
    }
    // The sea: one sheet over every cell on the map, as runs along rows.
    const sea_z: f32 = @floatCast(sea_m);
    for (0..n) |j| {
        var i: usize = 0;
        while (i < n) {
            if (kind[j * n + i] == .off) {
                i += 1;
                continue;
            }
            var run_end = i;
            while (run_end + 1 < n and kind[j * n + run_end + 1] != .off) run_end += 1;
            try quads.append(arena, flat(xy(i, j, cell_m), xy(run_end + 1, j + 1, cell_m), sea_z, .{ 0x26.0 / 255.0, 0x30.0 / 255.0, 0x37.0 / 255.0 }));
            i = run_end + 1;
        }
    }

    // Walls: where a plate stands over its neighbor, a face down to it,
    // shaded by the way it faces, and a rim along its top; a run of cells
    // with the same step is one face.
    const Step = struct { low: f32, high: f32 };
    const stepAt = struct {
        fn f(kinds: []const Kind, ps: []const u8, size: usize, j: usize, i: usize, dj: i8, di: i8) ?Step {
            const k = j * size + i;
            if (kinds[k] != .land) return null;
            const here: f32 = @floatCast(levelM(@floatFromInt(ps[k])));
            const jj = @as(isize, @intCast(j)) + dj;
            const ii = @as(isize, @intCast(i)) + di;
            const s: isize = @intCast(size);
            const low: f32 = if (jj < 0 or ii < 0 or jj >= s or ii >= s) @floatCast(sea_m) else blk: {
                const kk: usize = @intCast(jj * s + ii);
                break :blk if (kinds[kk] == .land) @floatCast(levelM(@floatFromInt(ps[kk]))) else @floatCast(sea_m);
            };
            return if (low >= here - 1e-4) null else .{ .low = low, .high = here };
        }
    }.f;
    const rim: [3]f32 = .{ 0xC8.0 / 255.0 * 0.55, 0xCD.0 / 255.0 * 0.55, 0xD4.0 / 255.0 * 0.55 };
    const Face = struct { dj: i8, di: i8, shade: f32 };
    for ([_]Face{ .{ .dj = -1, .di = 0, .shade = 0.85 }, .{ .dj = 1, .di = 0, .shade = 0.62 }, .{ .dj = 0, .di = -1, .shade = 0.7 }, .{ .dj = 0, .di = 1, .shade = 0.55 } }) |face| {
        const along_row = face.dj != 0;
        for (0..n) |line_index| {
            var a: usize = 0;
            while (a < n) {
                const j = if (along_row) line_index else a;
                const i = if (along_row) a else line_index;
                const st = stepAt(kind, plates, n, j, i, face.dj, face.di) orelse {
                    a += 1;
                    continue;
                };
                var b = a;
                while (b + 1 < n) {
                    const nj = if (along_row) line_index else b + 1;
                    const ni = if (along_row) b + 1 else line_index;
                    const next = stepAt(kind, plates, n, nj, ni, face.dj, face.di) orelse break;
                    if (next.low != st.low or next.high != st.high) break;
                    b += 1;
                }
                const p, const q = if (along_row) blk: {
                    const row = line_index + @as(usize, @intFromBool(face.dj > 0));
                    break :blk .{ xy(a, row, cell_m), xy(b + 1, row, cell_m) };
                } else blk: {
                    const col = line_index + @as(usize, @intFromBool(face.di > 0));
                    break :blk .{ xy(col, a, cell_m), xy(col, b + 1, cell_m) };
                };
                const v = 0.16 * face.shade;
                try quads.append(arena, .{ .corners = .{ .{ p[0], p[1], st.low }, .{ q[0], q[1], st.low }, .{ q[0], q[1], st.high }, .{ p[0], p[1], st.high } }, .rgb = .{ v * 0.97, v * 0.99, v * 1.05 } });
                try lines.append(arena, .{ .ends = .{ .{ p[0], p[1], st.high + 0.3 }, .{ q[0], q[1], st.high + 0.3 } }, .rgb = rim });
                a = b + 1;
            }
        }
    }
    return .{ .quads = quads.items, .lines = lines.items, .ground = .{ .cells = @intCast(n), .plates = plates } };
}

const testing = std.testing;

test "a plate over the sea stands on it, walled, and the ground says how high" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Off the map in one corner, the sea, and land at level 100.
    const heights = [_]u8{
        0,  46,  46,  46,
        46, 100, 100, 46,
        46, 100, 100, 46,
        46, 46,  46,  46,
    };
    const t = try bake(arena.allocator(), &heights, 6);
    // 100 cut to bands of 6 is 96.
    const cell = size_m / 4;
    try testing.expectApproxEqAbs(levelM(96), t.ground.at(x0_m + cell * 1.5, y0_m + cell * 1.5), 1e-9);
    try testing.expectEqual(sea_m, t.ground.at(x0_m + cell * 0.5, y0_m + cell * 0.5));
    try testing.expectEqual(sea_m, t.ground.at(x0_m - 1, y0_m));
    // One plate, the sea in four runs, and a wall and a rim on each side.
    try testing.expectEqual(@as(usize, 1 + 4 + 4), t.quads.len);
    try testing.expectEqual(@as(usize, 4), t.lines.len);
    // A box with one corner on the plate stands on it.
    try testing.expectApproxEqAbs(levelM(96), t.ground.highest(.{ .{ x0_m + cell * 0.2, y0_m + cell * 0.2 }, .{ x0_m + cell * 1.2, y0_m + cell * 0.2 }, .{ x0_m + cell * 1.2, y0_m + cell * 1.2 }, .{ x0_m + cell * 0.2, y0_m + cell * 1.2 } }), 1e-9);
    try testing.expectError(error.Malformed, bake(arena.allocator(), heights[0..5], 6));
}

test "a node well over the sea stands on land, and one at the shore stays there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // All sea, 512 cells a side as the map's grid: cells of 14.6 m.
    const heights = try arena.allocator().alloc(u8, 512 * 512);
    @memset(heights, sea_level);
    heights[0] = 0;
    const high: [3]f64 = .{ 0, 0, 69 };
    const shore: [3]f64 = .{ 1000, 1000, -17 };
    const stood = try standNodes(arena.allocator(), heights, &.{ high, shore });
    const t = try bake(arena.allocator(), stood, 1);
    // The ledge stands at the node, and so does the ground 40 m out.
    try testing.expectApproxEqAbs(@as(f64, 69), t.ground.at(0, 0), m_per_level);
    try testing.expectApproxEqAbs(@as(f64, 69), t.ground.at(40, 0), m_per_level);
    // Past its reach, and at the shore, the sea.
    try testing.expectEqual(@as(?f64, null), t.ground.landAt(80, 0));
    try testing.expectEqual(@as(?f64, null), t.ground.landAt(1000, 1000));
    // Land the grid has is left as it is.
    @memset(heights, 120);
    const kept = try standNodes(arena.allocator(), heights, &.{high});
    try testing.expectEqualSlices(u8, heights, kept);
}
