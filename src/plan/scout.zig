//! Scouting a place for a factory (`fac scout`): where to stand it so one
//! transport line collects what it needs. Each candidate place is a node of
//! a resource the plan mines; at each, fac takes its best line
//! (`transport.best`) and measures it. What it gives back is not one answer
//! but the candidates no other beats on every count, with those counts as
//! typed features, so the player, an agent, or a decision model picks by
//! what matters to them (a short line, few stations, short spurs, near
//! their other factories).
//!
//! Everything is exact: lengths in whole centimeters, rates as rationals,
//! and the order of candidates fixed, so the same question gives the same
//! answer.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;
const MapPoint = @import("../core/map_point.zig").MapPoint;
const catalog = @import("../catalog/catalog.zig");
const resolve = @import("../resolve/resolve.zig");
const state = @import("../state/state.zig");
const plan_ = @import("plan.zig");
const transport = @import("transport.zig");

const Catalog = catalog.Catalog;
const ItemRate = resolve.ItemRate;
const Position = catalog.Position;
const Error = plan_.Error;

/// What a candidate's line comes to, each a count to compare.
pub const Features = struct {
    /// Line and spurs, `Transport.cost`.
    cost_cm: u64,
    length_cm: u64,
    spur_cm: u64,
    /// The longest one spur: the one belt run to a node that is hardest
    /// to build.
    longest_spur_cm: u64,
    stations: usize,
    /// What joins the line at its busiest station, items or fluid alike.
    most_per_station: Rational,
    /// How many resources the line collects.
    resources: usize,
    /// Whether the plan fits the state: power and tier as well as supply.
    fits: bool,
    /// MW at most, as the plan's.
    power: Rational,
    /// To the nearest factory the state has built or committed, its
    /// origin; null when it has none.
    nearest_factory_cm: ?u64,
};

pub const Candidate = struct {
    /// The node the factory stands on.
    place_node: state.NodeIndex,
    place: MapPoint,
    best: transport.Best,
    features: Features,
};

pub const Scout = struct {
    /// The candidates no other beats on every count (`dominates`), by
    /// cost, then stations, then the map's order.
    candidates: []const Candidate,
    /// Places tried, and of those, how many have a line that covers the
    /// supply.
    places: usize,
    covered: usize,
};

/// Where candidate places may be: within `within_cm` of `near`.
pub const Area = struct { near: MapPoint, within_cm: u64 };

/// Scouts places for `goals` under `s`, whose radius sets each line's
/// reach; its origin and line are ignored, as each place brings its own.
/// A place is a node no factory in `s` uses.
/// No candidates without a radius.
pub fn scout(arena: Allocator, c: Catalog, d: resolve.Defaults, map: catalog.Map, s: state.State, goals: []const ItemRate, area: ?Area) (Error || error{NotPositive})!Scout {
    if (s.radius == null) return .{ .candidates = &.{}, .places = 0, .covered = 0 };
    var bare = s;
    bare.origin = null;
    bare.toward = null;
    const round = try plan_.planGoals(arena, c, d, map, bare, goals);
    var all: std.ArrayList(Candidate) = .empty;
    var places: usize = 0;
    for (map.nodes, 0..) |node, index| {
        const mined = for (round.extraction) |e| {
            if (e.resource == node.resource and e.site == node.site()) break true;
        } else false;
        // A node another factory uses is taken, so no place.
        if (!mined or s.isOccupied(@intCast(index))) continue;
        if (area) |in| {
            const center: Position = .{ .x = in.near.x, .y = in.near.y, .z = 0 };
            if (!node.position.within(center, in.within_cm)) continue;
        }
        // Two nodes at one spot (a well's satellites) are one place.
        const seen = for (map.nodes[0..index], 0..) |earlier, k| {
            if (earlier.position.x == node.position.x and earlier.position.y == node.position.y and isCandidate(s, round, map, area, k)) break true;
        } else false;
        if (seen) continue;
        places += 1;
        var at = s;
        at.origin = .{ .x = node.position.x, .y = node.position.y };
        at.toward = null;
        const b = try transport.best(arena, c, d, map, at, goals) orelse continue;
        try all.append(arena, .{
            .place_node = @intCast(index),
            .place = at.origin.?,
            .best = b,
            .features = try measure(s, b),
        });
    }
    const covered = all.items.len;
    var front: std.ArrayList(Candidate) = .empty;
    for (all.items, 0..) |x, i| {
        const beaten = for (all.items, 0..) |y, j| {
            if (dominates(y.features, x.features)) break true;
            // Of candidates alike on every count, the first stands.
            if (j < i and same(y.features, x.features)) break true;
        } else false;
        if (!beaten) try front.append(arena, x);
    }
    std.mem.sort(Candidate, front.items, {}, lessCandidate);
    return .{ .candidates = front.items, .places = places, .covered = covered };
}

fn isCandidate(s: state.State, round: plan_.Plan, map: catalog.Map, area: ?Area, index: usize) bool {
    const node = map.nodes[index];
    const mined = for (round.extraction) |e| {
        if (e.resource == node.resource and e.site == node.site()) break true;
    } else false;
    if (!mined or s.isOccupied(@intCast(index))) return false;
    if (area) |in| return node.position.within(.{ .x = in.near.x, .y = in.near.y, .z = 0 }, in.within_cm);
    return true;
}

fn measure(s: state.State, b: transport.Best) Error!Features {
    const t = b.transport;
    var longest: u64 = 0;
    var most: Rational = .zero;
    // A line collects a few resources: a short list to look through.
    var kinds: [16]catalog.ItemIndex = undefined;
    var resources: usize = 0;
    for (t.stations) |station| {
        var here: Rational = .zero;
        for (station.joins) |join| {
            longest = @max(longest, join.spur_cm);
            here = try here.add(join.per_minute);
            const known = for (kinds[0..@min(resources, kinds.len)]) |k| {
                if (k == join.resource) break true;
            } else false;
            if (!known) {
                if (resources < kinds.len) kinds[resources] = join.resource;
                resources += 1;
            }
        }
        if (here.order(most) == .gt) most = here;
    }
    const at: Position = .{ .x = t.from.x, .y = t.from.y, .z = 0 };
    var nearest: ?u128 = null;
    for (s.built) |line| consider(&nearest, at, line.origin);
    for (s.committed) |commit| consider(&nearest, at, commit.line.origin);
    return .{
        .cost_cm = t.cost(),
        .length_cm = t.length_cm,
        .spur_cm = t.spur_cm,
        .longest_spur_cm = longest,
        .stations = t.stations.len,
        .most_per_station = most,
        .resources = resources,
        .fits = b.plan.fits(),
        .power = b.plan.power,
        .nearest_factory_cm = if (nearest) |d2| @intCast(std.math.sqrt(d2)) else null,
    };
}

fn consider(nearest: *?u128, at: Position, origin: ?MapPoint) void {
    const o = origin orelse return;
    const d2 = at.horizontalDistanceSquared(.{ .x = o.x, .y = o.y, .z = 0 });
    if (nearest.* == null or d2 < nearest.*.?) nearest.* = d2;
}

/// Whether `a` beats `b`: at least as good on every count and better on
/// one. The counts: fitting the state, then less cost, fewer stations, a
/// shorter longest spur, and nearer the nearest factory. Power and what
/// joins a station describe a candidate, but are not counts to beat it on.
pub fn dominates(a: Features, b: Features) bool {
    const fits = order(@intFromBool(b.fits), @intFromBool(a.fits));
    const counts = [_]std.math.Order{
        fits,
        order(a.cost_cm, b.cost_cm),
        order(a.stations, b.stations),
        order(a.longest_spur_cm, b.longest_spur_cm),
        order(a.nearest_factory_cm orelse 0, b.nearest_factory_cm orelse 0),
    };
    var better = false;
    for (counts) |o| switch (o) {
        .gt => return false,
        .lt => better = true,
        .eq => {},
    };
    return better;
}

fn same(a: Features, b: Features) bool {
    return a.fits == b.fits and a.cost_cm == b.cost_cm and a.stations == b.stations and
        a.longest_spur_cm == b.longest_spur_cm and std.meta.eql(a.nearest_factory_cm, b.nearest_factory_cm);
}

fn order(a: anytype, b: @TypeOf(a)) std.math.Order {
    return std.math.order(a, b);
}

fn lessCandidate(_: void, a: Candidate, b: Candidate) bool {
    if (a.features.cost_cm != b.features.cost_cm) return a.features.cost_cm < b.features.cost_cm;
    if (a.features.stations != b.features.stations) return a.features.stations < b.features.stations;
    return a.place_node < b.place_node;
}

// ------------------------------------------------------------------- tests

const testing = std.testing;
const F = plan_.Fixture;

test "the candidates no other beats: two ways to collect the same ore" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try F.world(a);
    // Ore at 100 (impure), 200 (normal), and 1000 m (pure) east; 210 a
    // minute takes all three, each line 150 m either side.
    const s: state.State = .{ .radius = 15000 };
    const goals = [_]ItemRate{.{ .item = F.ore, .per_minute = .int(210) }};
    const found = try scout(a, w.c, w.d, F.map, s, &goals, null);
    try testing.expectEqual(@as(usize, 3), found.places);
    try testing.expectEqual(@as(usize, 3), found.covered);
    // At B the line runs 800 m to C with A behind it: 100 m of spur, two
    // stations. At A or C it runs 900 m through every node: no spur,
    // three stations. Both cost 900 m; A and C alike, so A stands.
    try testing.expectEqual(@as(usize, 2), found.candidates.len);
    const first = found.candidates[0].features;
    try testing.expectEqualStrings("B", F.map.nodes[found.candidates[0].place_node].id);
    try testing.expectEqual(@as(u64, 90000), first.cost_cm);
    try testing.expectEqual(@as(usize, 2), first.stations);
    try testing.expectEqual(@as(u64, 10000), first.longest_spur_cm);
    try testing.expectEqual(@as(usize, 1), first.resources);
    try testing.expectEqualStrings("A", F.map.nodes[found.candidates[1].place_node].id);
    try testing.expectEqual(@as(usize, 3), found.candidates[1].features.stations);
    try testing.expectEqual(@as(u64, 0), found.candidates[1].features.longest_spur_cm);
    try testing.expect(first.nearest_factory_cm == null);

    // Only near C: one place.
    const near = try scout(a, w.c, w.d, F.map, s, &goals, .{ .near = .{ .x = 100000, .y = 0 }, .within_cm = 5000 });
    try testing.expectEqual(@as(usize, 1), near.places);
    try testing.expectEqualStrings("C", F.map.nodes[near.candidates[0].place_node].id);
    // No radius, no lines.
    try testing.expectEqual(@as(usize, 0), (try scout(a, w.c, w.d, F.map, .{}, &goals, null)).candidates.len);
}

test "a factory in the state makes nearness a count" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try F.world(a);
    const built = [_]state.Built{.{ .goals = &.{.{ .item = F.plate, .per_minute = .one }}, .origin = .{ .x = 110000, .y = 0 }, .power = .zero, .nodes = &.{} }};
    const s: state.State = .{ .radius = 15000, .built = &built };
    const goals = [_]ItemRate{.{ .item = F.ore, .per_minute = .int(210) }};
    const found = try scout(a, w.c, w.d, F.map, s, &goals, null);
    // C's line, like B's, runs to B with A on a 100 m spur: two stations,
    // 900 m. C is 100 m from the factory and B 900 m, so C beats B; A,
    // with no spur, still stands.
    var ids: std.ArrayList(u8) = .empty;
    for (found.candidates) |cand| try ids.appendSlice(a, F.map.nodes[cand.place_node].id);
    try testing.expectEqualStrings("CA", ids.items);
    try testing.expectEqual(@as(?u64, 10000), found.candidates[0].features.nearest_factory_cm);
    try testing.expectEqual(@as(u64, 10000), found.candidates[0].features.longest_spur_cm);
}

test "property: no candidate beats another, and every place with a line is beaten by one or is one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try F.world(a);
    var prng: std.Random.DefaultPrng = .init(0x5c07);
    const random = prng.random();
    for (0..40) |_| {
        const s: state.State = .{ .radius = random.intRangeAtMost(u32, 1000, 120000) };
        const goals = [_]ItemRate{.{ .item = F.ore, .per_minute = .int(random.intRangeAtMost(i64, 1, 210)) }};
        const found = try scout(a, w.c, w.d, F.map, s, &goals, null);
        for (found.candidates) |x| for (found.candidates) |y| try testing.expect(!dominates(x.features, y.features));
        try testing.expect(found.candidates.len <= found.covered and found.covered <= found.places);
        try testing.expectEqual(found.covered > 0, found.candidates.len > 0);
        // Each place's own best line is a candidate, or one beats it or
        // matches it.
        for (F.map.nodes, 0..) |node, index| {
            if (node.resource != F.ore) continue;
            var at = s;
            at.origin = .{ .x = node.position.x, .y = node.position.y };
            const b = try transport.best(a, w.c, w.d, F.map, at, &goals) orelse continue;
            const mine = try measure(s, b);
            const answered = for (found.candidates) |cand| {
                if (cand.place_node == index or dominates(cand.features, mine) or same(cand.features, mine)) break true;
            } else false;
            try testing.expect(answered);
        }
    }
}

test "a node another factory uses is no place" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try F.world(a);
    // A factory built on A, the impure node.
    const built = [_]state.Built{.{ .goals = &.{.{ .item = F.plate, .per_minute = .one }}, .origin = .{ .x = 10000, .y = 0 }, .power = .zero, .nodes = &.{0} }};
    const s: state.State = .{ .radius = 15000, .built = &built, .occupied = &.{0} };
    const goals = [_]ItemRate{.{ .item = F.ore, .per_minute = .int(45) }};
    const found = try scout(a, w.c, w.d, F.map, s, &goals, null);
    try testing.expectEqual(@as(usize, 2), found.places);
    for (found.candidates) |cand| try testing.expect(cand.place_node != 0);
}
