//! Chaos: a world of many factories, committed all over the map while the
//! camera flies about it, and what each frame of fac-view costs. The pieces
//! that need no session live here: the kinds of factory, a seeded list of
//! where each goes, the camera's path, and the statistics of frame times.
//! `bench/chaos.zig` (`zig build chaos`) runs them through a session's own
//! frame with no window: the camera's step, the session's watch on the
//! state log (which reads the world again from `fac world` when it
//! changes), the drawing calls (`draw.zig`) kept by a `draw.Recorder` as
//! sokol_gl would keep them, and the HUD's lines and labels. What it cannot
//! time is the GPU: sokol_gl's upload and draw, the text, and the swap.
//!
//! Everything is seeded: the same seed commits the same factories in the
//! same places and flies the same path, so two runs differ only in how long
//! each frame took. Timings are floats; fac's numbers are not touched
//! (ROADMAP.md Q1.1).

const std = @import("std");
const Allocator = std.mem.Allocator;
const map_point = @import("../core/map_point.zig");
const catalog = @import("../catalog/catalog.zig");
const view = @import("view.zig");
const camera = @import("camera.zig");

pub const MapPoint = map_point.MapPoint;

/// The frame budget: 60 frames a second.
pub const frame_budget_ms: f64 = 1000.0 / 60.0;

pub const Size = enum { small, medium, large, huge };

/// A kind of factory the world spawns: its goals, as `fac plan` takes
/// them.
pub const Kind = struct {
    size: Size,
    goals: []const []const u8,
    /// How often it is picked, against the others' weights.
    weight: u32,

    pub fn name(k: Kind, arena: Allocator) Allocator.Error![]const u8 {
        return std.mem.join(arena, " ", k.goals);
    }
};

/// Small factories are common and large ones rarer, as in a base.
pub const kinds = [_]Kind{
    .{ .size = .small, .goals = &.{ "iron plate", "30" }, .weight = 14 },
    .{ .size = .small, .goals = &.{ "wire", "60" }, .weight = 13 },
    .{ .size = .small, .goals = &.{ "concrete", "30" }, .weight = 13 },
    .{ .size = .medium, .goals = &.{ "reinforced iron plate", "5" }, .weight = 12 },
    .{ .size = .medium, .goals = &.{ "rotor", "4" }, .weight = 12 },
    .{ .size = .medium, .goals = &.{ "modular frame", "2" }, .weight = 12 },
    .{ .size = .large, .goals = &.{ "heavy modular frame", "1" }, .weight = 12 },
    .{ .size = .large, .goals = &.{ "computer", "1" }, .weight = 12 },
};

/// A design decision's floors, from small to the slowest fac lays out
/// today: each is what one decision in `fac design` asks fac for.
pub const decisions = [_][]const []const u8{
    &.{ "iron plate", "30" },
    &.{ "reinforced iron plate", "5" },
    &.{ "modular frame", "2" },
    &.{ "computer", "1" },
    &.{ "heavy modular frame", "1" },
    &.{ "heavy modular frame", "1", "--pack", "anneal" },
    &.{ "heavy modular frame", "1", "--pack", "spring" },
};

/// One factory to commit: which kind, where, and whether it is built too.
pub const Spec = struct {
    kind: usize,
    place: map_point.MapPoint,
    built: bool,
};

/// How far from a resource node a factory may stand, in meters.
const scatter_m = 300;

/// `count` factories for `seed`, each at a random node of the map, moved
/// up to `scatter_m` either way, half of them built.
pub fn generate(arena: Allocator, seed: u64, count: usize, nodes: []const catalog.Node) Allocator.Error![]const Spec {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var total: u32 = 0;
    for (kinds) |k| total += k.weight;
    const specs = try arena.alloc(Spec, count);
    for (specs) |*spec| {
        var pick = random.uintLessThan(u32, total);
        const kind = for (kinds, 0..) |k, index| {
            if (pick < k.weight) break index;
            pick -= k.weight;
        } else unreachable; // `pick` is under the weights' total
        const at: map_point.MapPoint = if (nodes.len == 0) .{ .x = 0, .y = 0 } else blk: {
            const node = nodes[random.uintLessThan(usize, nodes.len)];
            break :blk .{ .x = node.position.x, .y = node.position.y };
        };
        const reach = scatter_m * map_point.cm_per_meter;
        spec.* = .{
            .kind = kind,
            .place = .{
                .x = at.x +| random.intRangeAtMost(i32, -reach, reach),
                .y = at.y +| random.intRangeAtMost(i32, -reach, reach),
            },
            .built = random.boolean(),
        };
    }
    return specs;
}

/// The camera's flight: every `leg_frames` a new goal, eased toward as
/// fac-view eases: down to a factory, seen from a new angle and distance,
/// and every fourth leg out to the whole map, so the frame has the most to
/// draw.
pub const Path = struct {
    prng: std.Random.DefaultPrng,
    leg_frames: u32 = 45,
    frame: u64 = 0,

    pub fn init(seed: u64) Path {
        return .{ .prng = .init(seed ^ 0xCA3E_7A7B) };
    }

    /// Sets the camera's goal when a leg begins, toward one of `places`.
    pub fn step(p: *Path, v: *view.View, places: []const map_point.MapPoint) void {
        defer p.frame += 1;
        if (p.frame % p.leg_frames != 0) return;
        const random = p.prng.random();
        const leg = p.frame / p.leg_frames;
        const goal = &v.camera.goal;
        goal.yaw = random.float(f64) * 360 - 180;
        goal.pitch = camera.min_pitch + 10 + random.float(f64) * (camera.max_pitch - camera.min_pitch - 10);
        if (leg % 4 == 3 or places.len == 0) {
            goal.target = .{ 0, 0, 0 };
            goal.distance = 12_000;
            return;
        }
        const place = places[random.uintLessThan(usize, places.len)];
        goal.target = camera.toRender(place.x, place.y, 0);
        goal.distance = 150 + random.float(f64) * 2500;
    }
};

/// What one frame cost.
pub const Sample = struct {
    /// fac's work on the frame: the session reading the state log and the
    /// world again.
    fac_ms: f64,
    /// The camera's step, the drawing calls, and the HUD's lines and
    /// labels, with no GPU.
    draw_ms: f64,
    vertices: usize,
    commands: usize,
    fits: bool,
    factories: usize,
    /// Factories whose floor the map drew, not a slab (`draw.detailed`).
    detailed: usize = 0,

    pub fn total(s: Sample) f64 {
        return s.fac_ms + s.draw_ms;
    }
};

/// A duration in milliseconds.
pub fn ms(d: std.Io.Duration) f64 {
    return @as(f64, @floatFromInt(d.nanoseconds)) / std.time.ns_per_ms;
}

/// Percentiles of a set of frame times, in milliseconds.
pub const Stats = struct {
    count: usize = 0,
    p50: f64 = 0,
    p95: f64 = 0,
    p99: f64 = 0,
    max: f64 = 0,
    /// Frames over `frame_budget_ms`.
    over: usize = 0,

    /// Of `times`, which it sorts.
    pub fn of(times: []f64) Stats {
        if (times.len == 0) return .{};
        std.mem.sort(f64, times, {}, std.sort.asc(f64));
        var over: usize = 0;
        for (times) |t| over += @intFromBool(t > frame_budget_ms);
        return .{
            .count = times.len,
            .p50 = rank(times, 50),
            .p95 = rank(times, 95),
            .p99 = rank(times, 99),
            .max = times[times.len - 1],
            .over = over,
        };
    }

    /// The nearest-rank percentile of sorted `times`.
    fn rank(times: []const f64, percent: usize) f64 {
        const k = (percent * times.len + 99) / 100;
        return times[@max(k, 1) - 1];
    }
};

test "the same seed spawns the same world" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nodes = [_]catalog.Node{
        .{ .id = "a", .resource = 0, .purity = .pure, .well = null, .position = .{ .x = 10_000, .y = -20_000, .z = 0 } },
        .{ .id = "b", .resource = 0, .purity = .normal, .well = null, .position = .{ .x = -300_000, .y = 150_000, .z = 0 } },
    };
    const first = try generate(a, 7, 200, &nodes);
    const again = try generate(a, 7, 200, &nodes);
    const other = try generate(a, 8, 200, &nodes);
    try std.testing.expectEqualSlices(Spec, first, again);
    try std.testing.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(first), std.mem.sliceAsBytes(other)));
    var seen: [kinds.len]usize = @splat(0);
    for (first) |spec| {
        seen[spec.kind] += 1;
        // Within the scatter of one of the nodes.
        const reach = scatter_m * map_point.cm_per_meter;
        const near = for (nodes) |n| {
            if (@abs(spec.place.x - n.position.x) <= reach and @abs(spec.place.y - n.position.y) <= reach) break true;
        } else false;
        try std.testing.expect(near);
    }
    // 200 picks reach every kind.
    for (seen) |n| try std.testing.expect(n > 0);
}

test "stats take nearest-rank percentiles and count frames over budget" {
    var times = [_]f64{ 5, 1, 4, 2, 3, 20, 6, 7, 8, 9 };
    const s = Stats.of(&times);
    try std.testing.expectEqual(10, s.count);
    try std.testing.expectEqual(5, s.p50);
    try std.testing.expectEqual(20, s.p95);
    try std.testing.expectEqual(20, s.max);
    try std.testing.expectEqual(1, s.over);
    try std.testing.expectEqual(Stats{}, Stats.of(&.{}));
}
