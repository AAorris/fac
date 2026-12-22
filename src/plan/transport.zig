//! A factory's transport line (ROADMAP.md step 9): the line from its origin
//! toward a point (`--toward`) that the plan's nodes join, each by a straight
//! spur to its foot on the line. Where nodes join is a station; between two
//! stations a segment carries what joined beyond it, toward the factory. The
//! line says nothing of belts or trains: it is stations and loads, and what
//! it costs in length.
//!
//! Positions are the map's, whole centimeters. The order of stations along
//! the line is exact; a foot, a length, and a spur are rounded once to the
//! centimeter (a foot to the nearest, a length down), as map positions are
//! (ROADMAP.md Q1.1). Rates are exact.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;
const MapPoint = @import("../core/map_point.zig").MapPoint;
const catalog = @import("../catalog/catalog.zig");
const resolve = @import("../resolve/resolve.zig");
const state = @import("../state/state.zig");
const plan_ = @import("plan.zig");

const Catalog = catalog.Catalog;
const ItemIndex = catalog.ItemIndex;
const Position = catalog.Position;
const ItemRate = resolve.ItemRate;
const Plan = plan_.Plan;
const Error = plan_.Error;

/// One node's spur onto the line.
pub const Join = struct {
    node: state.NodeIndex,
    resource: ItemIndex,
    /// What its extractor puts on the line: its yield at 100% times the
    /// clock every extractor of the resource runs at.
    per_minute: Rational,
    /// The node to its foot on the line, rounded down to the centimeter.
    spur_cm: u64,
};

/// A place on the line where nodes join; the first is the factory's own,
/// at the origin, where nodes behind the line join too.
pub const Station = struct {
    /// From the origin along the line, rounded down to the centimeter.
    along_cm: u64,
    /// Its foot on the map, to the nearest centimeter.
    at: Position,
    joins: []const Join,
};

/// The line between two stations, and what it carries toward the factory:
/// every item that joined beyond it, by item index.
pub const Segment = struct {
    from_cm: u64,
    to_cm: u64,
    load: []const ItemRate,
};

pub const Transport = struct {
    from: Position,
    toward: Position,
    /// From the origin to the farthest station: as far as the line needs
    /// to run, rounded down to the centimeter.
    length_cm: u64,
    /// Every spur's length added up.
    spur_cm: u64,
    /// In order out from the factory; the first is the factory's.
    stations: []const Station,
    /// `stations.len - 1` of them, in the same order.
    segments: []const Segment,

    /// What a line is judged by: centimeters of line and spurs to build.
    pub fn cost(t: Transport) u64 {
        return t.length_cm +| t.spur_cm;
    }
};

/// The transport line of plan `p` under `s`, the state it was planned
/// with: null without an origin and a toward. Water, pumped anywhere, and
/// extractors counted on no node join no line.
pub fn of(arena: Allocator, map: catalog.Map, s: state.State, p: Plan) Error!?Transport {
    const o = s.origin orelse return null;
    const t = s.toward orelse return null;
    const from: Position = .{ .x = o.x, .y = o.y, .z = 0 };
    const toward: Position = .{ .x = t.x, .y = t.y, .z = 0 };
    const dx: i128 = @as(i128, toward.x) - from.x;
    const dy: i128 = @as(i128, toward.y) - from.y;
    const len2 = dx * dx + dy * dy;

    // Each node's foot as `dot`, along the line in units of 1 / len2: the
    // projection clamped to the line, so stations order exactly.
    const Foot = struct { dot: i128, join: Join };
    var feet: std.ArrayList(Foot) = .empty;
    for (p.extraction) |e| {
        for (e.nodes) |used| {
            const at = map.nodes[used.node].position;
            const rx: i128 = @as(i128, at.x) - from.x;
            const ry: i128 = @as(i128, at.y) - from.y;
            const dot = if (len2 == 0) 0 else std.math.clamp(rx * dx + ry * dy, 0, len2);
            const away = at.lineDistanceSquared(from, toward);
            try feet.append(arena, .{ .dot = dot, .join = .{
                .node = used.node,
                .resource = e.resource,
                .per_minute = try used.per_minute.mul(e.whole.clock),
                .spur_cm = @intCast(away.floorCm()),
            } });
        }
    }
    // Feet are told apart by node, so any sort gives this order.
    std.sort.pdq(Foot, feet.items, {}, struct {
        fn less(_: void, a: Foot, b: Foot) bool {
            if (a.dot != b.dot) return a.dot < b.dot;
            return a.join.node < b.join.node;
        }
    }.less);

    // Stations: the factory's at 0, then one for each foot further out.
    var stations: std.ArrayList(Station) = .empty;
    var joins: std.ArrayList(Join) = .empty;
    var spur_cm: u64 = 0;
    var at_dot: i128 = 0;
    for (feet.items) |foot| {
        if (foot.dot != at_dot) {
            try stations.append(arena, try station(arena, from, dx, dy, len2, at_dot, joins.items));
            joins = .empty;
            at_dot = foot.dot;
        }
        try joins.append(arena, foot.join);
        spur_cm +|= foot.join.spur_cm;
    }
    try stations.append(arena, try station(arena, from, dx, dy, len2, at_dot, joins.items));

    // Each segment carries what joined beyond it.
    const segments = try arena.alloc(Segment, stations.items.len - 1);
    for (segments, 0..) |*segment, index| {
        var load: std.ArrayList(ItemRate) = .empty;
        for (stations.items[index + 1 ..]) |beyond| {
            for (beyond.joins) |join| try addTo(arena, &load, join.resource, join.per_minute);
        }
        std.mem.sort(ItemRate, load.items, {}, struct {
            fn less(_: void, a: ItemRate, b: ItemRate) bool {
                return a.item < b.item;
            }
        }.less);
        segment.* = .{ .from_cm = stations.items[index].along_cm, .to_cm = stations.items[index + 1].along_cm, .load = load.items };
    }
    return .{
        .from = from,
        .toward = toward,
        .length_cm = stations.items[stations.items.len - 1].along_cm,
        .spur_cm = spur_cm,
        .stations = stations.items,
        .segments = segments,
    };
}

fn station(arena: Allocator, from: Position, dx: i128, dy: i128, len2: i128, dot: i128, joins: []const Join) Allocator.Error!Station {
    if (len2 == 0) return .{ .along_cm = 0, .at = from, .joins = try arena.dupe(Join, joins) };
    // dot / sqrt(len2), and the foot at from + d * dot / len2. `dot` is at
    // most len2, under 2^67, so dot² fits u256 and d * dot i128; dot² /
    // len2 is at most dot, so its root is a u128's.
    const d: u256 = @intCast(dot);
    const along_squared: u128 = @intCast(d * d / @as(u256, @intCast(len2)));
    const along: u64 = std.math.sqrt(along_squared);
    return .{
        .along_cm = along,
        .at = .{
            .x = @intCast(from.x + roundDiv(dx * dot, len2)),
            .y = @intCast(from.y + roundDiv(dy * dot, len2)),
            .z = 0,
        },
        .joins = try arena.dupe(Join, joins),
    };
}

/// `n / d` to the nearest whole number, halves away from 0; `d` above 0.
fn roundDiv(n: i128, d: i128) i128 {
    const half = @divTrunc(d, 2);
    return if (n >= 0) @divTrunc(n + half, d) else -@divTrunc(-n + half, d);
}

fn addTo(arena: Allocator, list: *std.ArrayList(ItemRate), item: ItemIndex, per_minute: Rational) Error!void {
    for (list.items) |*have| {
        if (have.item == item) {
            have.per_minute = try have.per_minute.add(per_minute);
            return;
        }
    }
    try list.append(arena, .{ .item = item, .per_minute = per_minute });
}

/// The best line for `goals` under `s`, and the plan along it.
pub const Best = struct {
    toward: MapPoint,
    transport: Transport,
    plan: Plan,
    /// How many lines were tried.
    tried: usize,
};

/// The line of least `cost` that keeps every supply fitting: a line from
/// the origin toward each node of a resource the plan mines, every one
/// tried in node order. Of lines that tie on cost, the fewest stations,
/// then the nearest `toward` (so a line of no length, every node at the
/// factory's station, points at the nearest node, not the first on the
/// map), then the first kept. Null without an origin and a radius, when the plan
/// mines nothing on nodes, or when no line covers the supply.
pub fn best(arena: Allocator, c: Catalog, d: resolve.Defaults, map: catalog.Map, s: state.State, goals: []const ItemRate) (Error || error{NotPositive})!?Best {
    const o = s.origin orelse return null;
    if (s.radius == null) return null;
    var bare = s;
    bare.toward = null;
    const round = try plan_.planGoals(arena, c, d, map, bare, goals);
    var found: ?Best = null;
    var tried: usize = 0;
    for (map.nodes, 0..) |node, index| {
        const mined = for (round.extraction) |e| {
            if (e.resource == node.resource and e.site == node.site()) break true;
        } else false;
        if (!mined or s.isOccupied(@intCast(index))) continue;
        if (node.position.x == o.x and node.position.y == o.y) continue;
        var trial = s;
        trial.toward = .{ .x = node.position.x, .y = node.position.y };
        // Only the line differs from `round`'s state: what the goals make
        // stays, and only the extraction is planned again.
        const p = try plan_.alongLine(arena, c, d, map, trial, round);
        tried += 1;
        if (!suppliesFit(p)) continue;
        const t = (try of(arena, map, trial, p)).?;
        if (found) |b| {
            const was = b.transport.cost();
            if (t.cost() > was) continue;
            if (t.cost() == was) {
                if (t.stations.len > b.transport.stations.len) continue;
                if (t.stations.len == b.transport.stations.len and
                    t.from.horizontalDistanceSquared(t.toward) >= b.transport.from.horizontalDistanceSquared(b.transport.toward)) continue;
            }
        }
        found = .{ .toward = trial.toward.?, .transport = t, .plan = p, .tried = 0 };
    }
    if (found) |*b| b.tried = tried;
    return found;
}

fn suppliesFit(p: Plan) bool {
    for (p.limits) |limit| {
        if (limit.kind == .supply and limit.binding()) return false;
    }
    return true;
}

// ------------------------------------------------------------------- tests

const testing = std.testing;
const F = plan_.Fixture;

test "stations stand where the nodes' spurs meet the line, and each segment carries what joined beyond it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Ore at 100, 200, and 1000 m east; a line east past them all, 50 m
    // either side.
    const s: state.State = .{ .origin = .{ .x = 0, .y = 0 }, .toward = .{ .x = 120000, .y = 0 }, .radius = 5000 };
    const p = try F.planned(a, s, F.ore, .int(210));
    const t = (try of(a, F.map, s, p)).?;
    // The factory's station, then one at each node.
    try testing.expectEqual(@as(usize, 4), t.stations.len);
    try testing.expectEqual(@as(usize, 0), t.stations[0].joins.len);
    try testing.expectEqual([_]u64{ 0, 10000, 20000, 100000 }, [_]u64{ t.stations[0].along_cm, t.stations[1].along_cm, t.stations[2].along_cm, t.stations[3].along_cm });
    try testing.expectEqual(Position{ .x = 20000, .y = 0, .z = 0 }, t.stations[2].at);
    // The line runs to the pure node at 1000 m, no further; no spurs.
    try testing.expectEqual(@as(u64, 100000), t.length_cm);
    try testing.expectEqual(@as(u64, 0), t.spur_cm);
    try testing.expectEqual(@as(u64, 100000), t.cost());
    // 210 at 100%: 30 + 60 + 120. The first segment carries it all.
    try testing.expectEqual(@as(usize, 3), t.segments.len);
    try testing.expect(t.segments[0].load[0].per_minute.eql(.int(210)));
    try testing.expect(t.segments[1].load[0].per_minute.eql(.int(180)));
    try testing.expect(t.segments[2].load[0].per_minute.eql(.int(120)));
    // No toward, no line.
    try testing.expect((try of(a, F.map, .{ .origin = .{ .x = 0, .y = 0 }, .radius = 5000 }, p)) == null);
}

test "nodes behind the factory join at its station, and the shared clock scales what joins" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A line west, 250 m wide: A and B lie behind it, so their spurs run
    // to the factory's own station.
    const s: state.State = .{ .origin = .{ .x = 0, .y = 0 }, .toward = .{ .x = -50000, .y = 0 }, .radius = 25000 };
    const p = try F.planned(a, s, F.ore, .int(45));
    const t = (try of(a, F.map, s, p)).?;
    try testing.expectEqual(@as(usize, 1), t.stations.len);
    try testing.expectEqual(@as(usize, 0), t.segments.len);
    try testing.expectEqual(@as(u64, 0), t.length_cm);
    // 45: the normal node B alone, the richer, at 3/4 clock.
    try testing.expectEqual(@as(usize, 1), t.stations[0].joins.len);
    try testing.expect(t.stations[0].joins[0].per_minute.eql(.int(45)));
    try testing.expectEqual(@as(u64, 20000), t.spur_cm);
    // 80 takes A too, both at 8/9: 80/3 + 160/3.
    const both = (try of(a, F.map, s, try F.planned(a, s, F.ore, .int(80)))).?;
    try testing.expectEqual(@as(usize, 2), both.stations[0].joins.len);
    try testing.expect(both.stations[0].joins[0].per_minute.eql(try .init(80, 3)));
    try testing.expectEqual(@as(u64, 10000 + 20000), both.spur_cm);
}

test "property: segments conserve what joins, stations go out in order, and the first segment carries the extraction" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x7ea5);
    const random = prng.random();
    for (0..400) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const s: state.State = .{
            .origin = .{ .x = random.intRangeAtMost(i32, -50000, 150000), .y = random.intRangeAtMost(i32, -20000, 20000) },
            .toward = .{ .x = random.intRangeAtMost(i32, -150000, 250000), .y = random.intRangeAtMost(i32, -50000, 50000) },
            .radius = random.uintAtMost(u32, 120000),
        };
        const rate = try Rational.init(random.intRangeAtMost(i64, 1, 300), random.intRangeAtMost(i64, 1, 6));
        const p = try F.planned(a, s, F.ore, rate);
        const t = (try of(a, F.map, s, p)).?;
        for (t.stations[1..], t.stations[0 .. t.stations.len - 1]) |out, in| try testing.expect(out.along_cm >= in.along_cm);
        try testing.expectEqual(t.length_cm, t.stations[t.stations.len - 1].along_cm);
        var joined = Rational.zero;
        for (t.stations) |st| for (st.joins) |join| {
            joined = try joined.add(join.per_minute);
        };
        // When the reach covers the demand, the line brings exactly it.
        if (suppliesFit(p)) try testing.expect(joined.eql(p.extraction[0].per_minute));
        for (t.segments, 0..) |segment, index| {
            var beyond = Rational.zero;
            for (t.stations[index + 1 ..]) |st| for (st.joins) |join| {
                beyond = try beyond.add(join.per_minute);
            };
            var carried = Rational.zero;
            for (segment.load) |rate_| carried = try carried.add(rate_.per_minute);
            try testing.expect(carried.eql(beyond));
        }
    }
}

test "the best line runs through the nodes, and costs no more than any line tried" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try F.world(a);
    // 50 m from a line: no circle reaches ore, and 100 a minute needs the
    // pure node at 1000 m east.
    const s: state.State = .{ .origin = .{ .x = 0, .y = 0 }, .radius = 5000 };
    const goals = [_]ItemRate{.{ .item = F.ore, .per_minute = .int(100) }};
    const b = (try best(a, w.c, w.d, F.map, s, &goals)).?;
    try testing.expectEqual(MapPoint{ .x = 100000, .y = 0 }, b.toward);
    try testing.expectEqual(@as(u64, 100000), b.transport.cost());
    try testing.expect(b.tried >= 3);
    // 30 a minute: a line to A, 100 m, reaches A alone, and A covers it.
    // Lines further reach richer nodes, which the plan takes first, so
    // they run further: the line to A costs least.
    const small = [_]ItemRate{.{ .item = F.ore, .per_minute = .int(30) }};
    const near = (try best(a, w.c, w.d, F.map, s, &small)).?;
    try testing.expectEqual(MapPoint{ .x = 10000, .y = 0 }, near.toward);
    try testing.expectEqual(@as(u64, 10000), near.transport.cost());
    // No radius: nothing to search.
    try testing.expect((try best(a, w.c, w.d, F.map, .{ .origin = .{ .x = 0, .y = 0 } }, &goals)) == null);
}
