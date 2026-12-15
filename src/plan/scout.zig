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

/// One thing the search did, in the order it did it: what a watcher
/// draws as it happens. Candidates are named by their index in
/// `Search.all`, in the order they were found.
pub const Event = union(enum) {
    /// A place to try: the node it stands on, and the least any line from
    /// it can cost (`Search.bound`), the order places are tried in.
    place: struct { node: state.NodeIndex, at: MapPoint, bound_cm: u64 },
    /// The place's best line: candidate `candidate`.
    line: struct { candidate: usize },
    /// No line from the place covers the supply.
    none: struct { node: state.NodeIndex },
    /// The candidate joins the front: nothing found so far beats it.
    joins: struct { candidate: usize },
    /// The candidate leaves the front, or never joins it: `by` beats it,
    /// or is alike on every count and was found first.
    beaten: struct { candidate: usize, by: usize },
    /// Every place is tried.
    done,
};

/// The scout as steps: each `step` tries one place and says what changed.
/// Places go in order of `bound_cm`, the least a line from each can cost,
/// so cheap candidates come early and a search stopped part way holds good
/// ones. The front is kept as it goes: a found candidate that nothing
/// beats joins it, and what it beats leaves. Run to the end, it is
/// `scout`'s answer, exactly.
pub const Search = struct {
    arena: Allocator,
    c: Catalog,
    d: resolve.Defaults,
    map: catalog.Map,
    s: state.State,
    goals: []const ItemRate,
    /// Places in the order they are tried.
    order: []const Place,
    next: usize = 0,
    finished: bool = false,
    /// Every candidate found, in the order found.
    all: std.ArrayList(Candidate) = .empty,
    /// The front: indexes into `all`, in the order they joined.
    front: std.ArrayList(usize) = .empty,

    pub const Place = struct { node: state.NodeIndex, bound_cm: u64 };

    /// No places without a radius.
    pub fn init(arena: Allocator, c: Catalog, d: resolve.Defaults, map: catalog.Map, s: state.State, goals: []const ItemRate, area: ?Area) (Error || error{NotPositive})!Search {
        var search: Search = .{ .arena = arena, .c = c, .d = d, .map = map, .s = s, .goals = goals, .order = &.{} };
        if (s.radius == null) return search;
        var bare = s;
        bare.origin = null;
        bare.toward = null;
        const round = try plan_.planGoals(arena, c, d, map, bare, goals);
        var places: std.ArrayList(Place) = .empty;
        for (map.nodes, 0..) |node, index| {
            if (!isCandidate(s, round, map, area, index)) continue;
            // Two nodes at one spot (a well's satellites) are one place.
            const seen = for (map.nodes[0..index], 0..) |earlier, k| {
                if (earlier.position.x == node.position.x and earlier.position.y == node.position.y and isCandidate(s, round, map, area, k)) break true;
            } else false;
            if (seen) continue;
            try places.append(arena, .{ .node = @intCast(index), .bound_cm = bound(s, round, map, node.position) });
        }
        std.mem.sort(Place, places.items, {}, lessPlace);
        search.order = places.items;
        return search;
    }

    /// Tries the next place, and appends what changed to `events`; the
    /// last step appends `done`. False once done.
    pub fn step(search: *Search, events: *std.ArrayList(Event)) (Error || error{NotPositive})!bool {
        const arena = search.arena;
        if (search.next == search.order.len) {
            if (search.finished) return false;
            search.finished = true;
            try events.append(arena, .done);
            return false;
        }
        const place = search.order[search.next];
        search.next += 1;
        const node = search.map.nodes[place.node];
        const at_point: MapPoint = .{ .x = node.position.x, .y = node.position.y };
        try events.append(arena, .{ .place = .{ .node = place.node, .at = at_point, .bound_cm = place.bound_cm } });
        var at = search.s;
        at.origin = at_point;
        at.toward = null;
        const b = try transport.best(arena, search.c, search.d, search.map, at, search.goals) orelse {
            try events.append(arena, .{ .none = .{ .node = place.node } });
            return true;
        };
        const x = search.all.items.len;
        try search.all.append(arena, .{ .place_node = place.node, .place = at_point, .best = b, .features = try measure(search.s, b) });
        try events.append(arena, .{ .line = .{ .candidate = x } });
        const mine = search.all.items[x].features;
        for (search.front.items) |y| {
            const theirs = search.all.items[y].features;
            if (dominates(theirs, mine) or same(theirs, mine)) {
                try events.append(arena, .{ .beaten = .{ .candidate = x, .by = y } });
                return true;
            }
        }
        // It joins, and what it beats leaves.
        var kept: usize = 0;
        for (search.front.items) |y| {
            if (dominates(mine, search.all.items[y].features)) {
                try events.append(arena, .{ .beaten = .{ .candidate = y, .by = x } });
            } else {
                search.front.items[kept] = y;
                kept += 1;
            }
        }
        search.front.shrinkRetainingCapacity(kept);
        try search.front.append(arena, x);
        try events.append(arena, .{ .joins = .{ .candidate = x } });
        return true;
    }

    /// The answer so far: the front by cost, then stations, then the
    /// map's order.
    pub fn result(search: Search) Allocator.Error!Scout {
        const front = try search.arena.alloc(Candidate, search.front.items.len);
        for (front, search.front.items) |*out, i| out.* = search.all.items[i];
        std.mem.sort(Candidate, front, {}, lessCandidate);
        return .{ .candidates = front, .places = search.next, .covered = search.all.items.len };
    }
};

/// Scouts places for `goals` under `s`, whose radius sets each line's
/// reach; its origin and line are ignored, as each place brings its own.
/// A place is a node no factory in `s` uses. No candidates without a
/// radius. `Search` run to the end.
pub fn scout(arena: Allocator, c: Catalog, d: resolve.Defaults, map: catalog.Map, s: state.State, goals: []const ItemRate, area: ?Area) (Error || error{NotPositive})!Scout {
    var search: Search = try .init(arena, c, d, map, s, goals, area);
    var events: std.ArrayList(Event) = .empty;
    while (try search.step(&events)) events.clearRetainingCapacity();
    return search.result();
}

/// The least a line from `at` can cost: every resource the plan mines on
/// nodes joins the line at a node of it, and a node joins no nearer the
/// factory than it stands (along the line, then its spur), so the line and
/// its spurs come to at least the distance to the nearest free node of
/// each such resource, the farthest of those. Whole centimeters, down.
fn bound(s: state.State, round: plan_.Plan, map: catalog.Map, at: Position) u64 {
    var most: u128 = 0;
    for (round.extraction) |e| {
        if (e.site != .node) continue;
        var nearest: ?u128 = null;
        for (map.nodes, 0..) |node, index| {
            if (node.resource != e.resource or node.site() != .node or s.isOccupied(@intCast(index))) continue;
            const d2 = at.horizontalDistanceSquared(node.position);
            if (nearest == null or d2 < nearest.?) nearest = d2;
        }
        if (nearest) |d2| most = @max(most, d2);
    }
    return @intCast(std.math.sqrt(most));
}

fn lessPlace(_: void, a: Search.Place, b: Search.Place) bool {
    if (a.bound_cm != b.bound_cm) return a.bound_cm < b.bound_cm;
    return a.node < b.node;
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

test "property: the search's events tell its answer: what joined and was not beaten since is the front" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try F.world(a);
    var prng: std.Random.DefaultPrng = .init(0x5c08);
    const random = prng.random();
    for (0..200) |_| {
        const s: state.State = .{ .radius = random.intRangeAtMost(u32, 1000, 120000) };
        const goals = [_]ItemRate{.{ .item = F.ore, .per_minute = .int(random.intRangeAtMost(i64, 1, 210)) }};
        var search: Search = try .init(a, w.c, w.d, F.map, s, &goals, null);
        var events: std.ArrayList(Event) = .empty;
        while (try search.step(&events)) {}
        try testing.expect(!try search.step(&events));
        // Replay the events as a watcher would.
        var standing: std.ArrayList(usize) = .empty;
        var places: usize = 0;
        var lines: usize = 0;
        var last_bound: u64 = 0;
        for (events.items, 0..) |event, i| switch (event) {
            .place => |p| {
                places += 1;
                try testing.expect(p.bound_cm >= last_bound);
                last_bound = p.bound_cm;
                // A line costs no less than its bound.
                if (i + 1 < events.items.len) switch (events.items[i + 1]) {
                    .line => |l| try testing.expect(search.all.items[l.candidate].features.cost_cm >= p.bound_cm),
                    .none => {},
                    else => return error.TestUnexpectedResult,
                };
            },
            .line => lines += 1,
            .none => {},
            .joins => |j| try standing.append(a, j.candidate),
            .beaten => |b| {
                try testing.expect(dominates(search.all.items[b.by].features, search.all.items[b.candidate].features) or same(search.all.items[b.by].features, search.all.items[b.candidate].features));
                for (standing.items, 0..) |x, k| if (x == b.candidate) {
                    _ = standing.orderedRemove(k);
                    break;
                };
            },
            .done => try testing.expectEqual(events.items.len - 1, i),
        };
        const answer = try search.result();
        try testing.expectEqual(answer.places, places);
        try testing.expectEqual(answer.covered, lines);
        try testing.expectEqual(answer.candidates.len, standing.items.len);
        for (answer.candidates) |cand| {
            const found = for (standing.items) |x| {
                if (search.all.items[x].place_node == cand.place_node) break true;
            } else false;
            try testing.expect(found);
        }
        // The batch call is the same search run to the end.
        const batch = try scout(a, w.c, w.d, F.map, s, &goals, null);
        try testing.expectEqual(batch.candidates.len, answer.candidates.len);
        for (batch.candidates, answer.candidates) |x, y| try testing.expectEqual(x.place_node, y.place_node);
    }
}
