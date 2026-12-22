//! The map: every resource node and resource well satellite in the world,
//! with its resource and purity, so fac counts real node limits instead of
//! assuming every node is normal. `src/mapdata/` builds it.

const std = @import("std");
const Rational = @import("../core/rational.zig").Rational;
const catalog = @import("catalog.zig");

pub const WellIndex = u16;

/// A point on the map in whole centimeters, the game's own unit: x and y are
/// horizontal, z is height. The map file writes coordinates as float-like
/// decimals; they are rounded to the centimeter once, on decoding, so
/// distances compare exactly in integers. This is the one place fac rounds
/// outside data (ROADMAP.md Q1.1): a centimeter is far below any building
/// decision, and exact fractions of those decimals overflow when squared.
pub const Position = struct {
    x: i32,
    y: i32,
    z: i32,

    pub const cm_per_meter = 100;

    /// The squared horizontal distance to `other`, in cm², exactly.
    pub fn horizontalDistanceSquared(a: Position, b: Position) u128 {
        const dx: i128 = @as(i128, a.x) - b.x;
        const dy: i128 = @as(i128, a.y) - b.y;
        return @intCast(dx * dx + dy * dy);
    }

    /// Whether `a` lies within `radius_cm` of `center`, horizontally. A point
    /// exactly on the circle is within.
    pub fn within(a: Position, center: Position, radius_cm: u64) bool {
        const radius: u128 = radius_cm;
        return a.horizontalDistanceSquared(center) <= radius * radius;
    }

    /// A squared horizontal distance in cm², exactly, as `num / den` with
    /// `den` above 0, not reduced. A distance to a line is a fraction even
    /// between whole centimeters; `u256` holds every one between points of
    /// the map, and the products that compare two.
    pub const Squared = struct {
        num: u256,
        den: u256,

        pub fn order(a: Squared, b: Squared) std.math.Order {
            return std.math.order(a.num * b.den, b.num * a.den);
        }

        /// Whether the distance is at most `cm`: a point exactly that far
        /// is within, as on a circle.
        pub fn within(d: Squared, cm: u64) bool {
            const r: u256 = cm;
            return d.num <= r * r * d.den;
        }

        /// The distance in whole centimeters, rounded down.
        pub fn floorCm(d: Squared) u128 {
            // Between points of the map, under 2^66: a u128 root, far
            // quicker than a u256 one.
            const whole: u128 = @intCast(d.num / d.den);
            return std.math.sqrt(whole);
        }

        /// The least whole centimeters at which the distance is `within`.
        pub fn ceilCm(d: Squared) u128 {
            // sqrt(x) <= r exactly when ceil(x) <= r², for whole r.
            const at_least = (d.num + d.den - 1) / d.den;
            const root = std.math.sqrt(at_least);
            return @intCast(if (root * root == at_least) root else root + 1);
        }
    };

    /// The squared horizontal distance from `p` to the segment from `a` to
    /// `b`, exactly: to `a` before the segment starts, to `b` past its
    /// end, else straight across. A segment of one point is that point.
    pub fn lineDistanceSquared(p: Position, a: Position, b: Position) Squared {
        const dx: i128 = @as(i128, b.x) - a.x;
        const dy: i128 = @as(i128, b.y) - a.y;
        const rx: i128 = @as(i128, p.x) - a.x;
        const ry: i128 = @as(i128, p.y) - a.y;
        const len2 = dx * dx + dy * dy;
        const dot = rx * dx + ry * dy;
        if (len2 == 0 or dot <= 0) return .{ .num = p.horizontalDistanceSquared(a), .den = 1 };
        if (dot >= len2) return .{ .num = p.horizontalDistanceSquared(b), .den = 1 };
        // Across: the cross product squared over the length squared. Each
        // term is under 2^67, so the product fits i128 and its square u256.
        const cross: u256 = @abs(rx * dy - ry * dx);
        return .{ .num = cross * cross, .den = @intCast(len2) };
    }
};

pub const Node = struct {
    /// The map's own name for the node, such as
    /// `Persistent_Level:PersistentLevel.BP_ResourceNode555`. Unique.
    id: []const u8,
    /// A raw item.
    resource: catalog.ItemIndex,
    purity: catalog.Purity,
    /// For a satellite of a resource well, its well in `Map.wells`; null for
    /// a resource node.
    well: ?WellIndex,
    position: Position,

    pub fn site(node: Node) catalog.Site {
        return if (node.well == null) .node else .well;
    }
};

/// How many nodes there are of each purity.
pub const PurityCounts = struct {
    impure: u32 = 0,
    normal: u32 = 0,
    pure: u32 = 0,

    pub fn total(counts: PurityCounts) u32 {
        return counts.impure + counts.normal + counts.pure;
    }

    pub fn get(counts: PurityCounts, purity: catalog.Purity) u32 {
        return switch (purity) {
            .impure => counts.impure,
            .normal => counts.normal,
            .pure => counts.pure,
        };
    }

    pub fn add(counts: *PurityCounts, purity: catalog.Purity) void {
        switch (purity) {
            .impure => counts.impure += 1,
            .normal => counts.normal += 1,
            .pure => counts.pure += 1,
        }
    }

    /// The nodes as a number of normal nodes with the same output: an impure
    /// node counts half, a pure one twice.
    pub fn normalEquivalent(counts: PurityCounts) Rational.Error!Rational {
        var sum = Rational.zero;
        for (std.enums.values(catalog.Purity)) |purity| {
            sum = try sum.add(try Rational.int(counts.get(purity)).mul(purity.multiplier()));
        }
        return sum;
    }
};

pub const Map = struct {
    /// Sorted by id.
    nodes: []const catalog.Node,
    /// Each resource well, named by its core, sorted. A well's satellites
    /// point here.
    wells: []const []const u8,
    /// The map data's own version stamp, so a report can say which map it
    /// counted.
    version: []const u8,

    /// The nodes of `resource` at `site`, by purity. Water sites have none.
    pub fn count(map: Map, resource: catalog.ItemIndex, site: catalog.Site) PurityCounts {
        var counts: PurityCounts = .{};
        for (map.nodes) |node| {
            if (node.resource == resource and node.site() == site) counts.add(node.purity);
        }
        return counts;
    }

    /// How many wells have at least one satellite of `resource`.
    pub fn wellCount(map: Map, resource: catalog.ItemIndex) usize {
        var seen = std.bit_set.Static(1 << 16).empty;
        for (map.nodes) |node| {
            const well = node.well orelse continue;
            if (node.resource == resource) seen.set(well);
        }
        return seen.count();
    }

    /// Per minute, at 100% clock, what `extractor` yields from `resource`
    /// with one on every node of it the extractor can stand on. Null when no
    /// node limits the extractor (water). Zero when it cannot extract the
    /// resource.
    pub fn capacity(map: Map, extractor: catalog.Extractor, resource: catalog.ItemIndex) Rational.Error!?Rational {
        if (extractor.site == .water) return null;
        if (std.mem.findScalar(catalog.ItemIndex, extractor.resources, resource) == null) return Rational.zero;
        const nodes = try map.count(resource, extractor.site).normalEquivalent();
        return try (try extractor.perMinute()).mul(nodes);
    }
};

const testing = std.testing;

fn testNode(id: []const u8, resource: catalog.ItemIndex, purity: catalog.Purity, well: ?WellIndex) catalog.Node {
    return .{ .id = id, .resource = resource, .purity = purity, .well = well, .position = .{ .x = 0, .y = 0, .z = 0 } };
}

test "horizontal distance is exact and ignores height" {
    const origin: Position = .{ .x = 0, .y = 0, .z = 0 };
    const p: Position = .{ .x = 30000, .y = -40000, .z = 999999 };
    try testing.expectEqual(@as(u128, 50000 * 50000), p.horizontalDistanceSquared(origin));
    try testing.expect(p.within(origin, 50000));
    try testing.expect(!p.within(origin, 49999));
    // The extremes of i32 do not overflow.
    const far: Position = .{ .x = std.math.minInt(i32), .y = std.math.minInt(i32), .z = 0 };
    const other: Position = .{ .x = std.math.maxInt(i32), .y = std.math.maxInt(i32), .z = 0 };
    try testing.expect(!far.within(other, std.math.maxInt(u32)));
}

test "distance to a line: across it, before it, past it, and a point line" {
    const a: Position = .{ .x = 0, .y = 0, .z = 0 };
    const b: Position = .{ .x = 10000, .y = 0, .z = 0 };
    // 30 m across the middle.
    const across = Position.lineDistanceSquared(.{ .x = 5000, .y = 3000, .z = 9 }, a, b);
    try testing.expectEqual(std.math.Order.eq, across.order(.{ .num = 3000 * 3000, .den = 1 }));
    try testing.expect(across.within(3000));
    try testing.expect(!across.within(2999));
    try testing.expectEqual(@as(u128, 3000), across.floorCm());
    try testing.expectEqual(@as(u128, 3000), across.ceilCm());
    // Behind the start and past the end: to the nearer end.
    try testing.expectEqual(std.math.Order.eq, Position.lineDistanceSquared(.{ .x = -400, .y = 300, .z = 0 }, a, b).order(.{ .num = 250000, .den = 1 }));
    try testing.expectEqual(std.math.Order.eq, Position.lineDistanceSquared(.{ .x = 10300, .y = -400, .z = 0 }, a, b).order(.{ .num = 250000, .den = 1 }));
    // A slanted line gives a fraction: (1, 0) from the line through (0, 0)
    // and (1, 1) is sqrt(1/2) cm away.
    const slant = Position.lineDistanceSquared(.{ .x = 1, .y = 0, .z = 0 }, a, .{ .x = 100, .y = 100, .z = 0 });
    try testing.expectEqual(std.math.Order.eq, slant.order(.{ .num = 1, .den = 2 }));
    try testing.expectEqual(@as(u128, 0), slant.floorCm());
    try testing.expectEqual(@as(u128, 1), slant.ceilCm());
    // A line of one point is that point: a circle.
    const p: Position = .{ .x = 300, .y = 400, .z = 0 };
    try testing.expectEqual(std.math.Order.eq, Position.lineDistanceSquared(p, a, a).order(.{ .num = p.horizontalDistanceSquared(a), .den = 1 }));
    // The extremes of i32 do not overflow.
    const lo: Position = .{ .x = std.math.minInt(i32), .y = std.math.minInt(i32), .z = 0 };
    const hi: Position = .{ .x = std.math.maxInt(i32), .y = std.math.maxInt(i32), .z = 0 };
    const corner: Position = .{ .x = std.math.maxInt(i32), .y = std.math.minInt(i32), .z = 0 };
    const far = Position.lineDistanceSquared(corner, lo, hi);
    // (2^32 - 1) / sqrt(2) cm across the diagonal.
    try testing.expectEqual(@as(u128, 3037000499), far.floorCm());
    try testing.expect(far.within(3037000500) and !far.within(3037000499));
}

test "property: the distance to a line agrees with floats, is the same either way along it, and is never more than to either end" {
    var prng: std.Random.DefaultPrng = .init(0x11e);
    const random = prng.random();
    for (0..20_000) |_| {
        const span = 2_000_000;
        const a: Position = .{ .x = random.intRangeAtMost(i32, -span, span), .y = random.intRangeAtMost(i32, -span, span), .z = 0 };
        const b: Position = if (random.uintLessThan(u8, 10) == 0) a else .{ .x = random.intRangeAtMost(i32, -span, span), .y = random.intRangeAtMost(i32, -span, span), .z = 0 };
        const p: Position = .{ .x = random.intRangeAtMost(i32, -span, span), .y = random.intRangeAtMost(i32, -span, span), .z = 0 };
        const d = Position.lineDistanceSquared(p, a, b);
        try testing.expectEqual(std.math.Order.eq, d.order(Position.lineDistanceSquared(p, b, a)));
        try testing.expect(d.order(.{ .num = p.horizontalDistanceSquared(a), .den = 1 }) != .gt);
        try testing.expect(d.order(.{ .num = p.horizontalDistanceSquared(b), .den = 1 }) != .gt);
        // Against floats, away from a whole centimeter.
        const ax: f64 = @floatFromInt(a.x);
        const ay: f64 = @floatFromInt(a.y);
        const dx = @as(f64, @floatFromInt(b.x)) - ax;
        const dy = @as(f64, @floatFromInt(b.y)) - ay;
        const px = @as(f64, @floatFromInt(p.x)) - ax;
        const py = @as(f64, @floatFromInt(p.y)) - ay;
        const len2 = dx * dx + dy * dy;
        const t = if (len2 == 0) 0 else std.math.clamp((px * dx + py * dy) / len2, 0, 1);
        const float = std.math.hypot(px - t * dx, py - t * dy);
        const floor_cm: f64 = @floatFromInt(d.floorCm());
        if (float - @floor(float) > 1e-3 and float - @floor(float) < 1 - 1e-3) {
            try testing.expectEqual(@floor(float), floor_cm);
            try testing.expectEqual(@floor(float) + 1, @as(f64, @floatFromInt(d.ceilCm())));
        }
        // Within is exactly at the ceiling, not a centimeter before.
        const up: u64 = @intCast(d.ceilCm());
        try testing.expect(d.within(up));
        if (up > 0) try testing.expect(!d.within(up - 1));
    }
}

test "property: within agrees with a float distance away from the boundary" {
    var prng: std.Random.DefaultPrng = .init(0x9_05_17);
    const random = prng.random();
    for (0..5000) |_| {
        const a: Position = .{ .x = random.intRangeAtMost(i32, -500_000, 500_000), .y = random.intRangeAtMost(i32, -500_000, 500_000), .z = 0 };
        const b: Position = .{ .x = random.intRangeAtMost(i32, -500_000, 500_000), .y = random.intRangeAtMost(i32, -500_000, 500_000), .z = 0 };
        const radius = random.uintAtMost(u64, 1_000_000);
        const dx: f64 = @floatFromInt(@as(i64, a.x) - b.x);
        const dy: f64 = @floatFromInt(@as(i64, a.y) - b.y);
        const distance = @sqrt(dx * dx + dy * dy);
        const r: f64 = @floatFromInt(radius);
        if (@abs(distance - r) < 1) continue; // too close to call in floats
        try testing.expectEqual(distance < r, a.within(b, radius));
        try testing.expect(a.within(a, radius));
    }
}

const sample: Map = .{
    .nodes = &.{
        testNode("a", 0, .impure, null),
        testNode("b", 0, .normal, null),
        testNode("c", 0, .pure, null),
        testNode("d", 0, .pure, null),
        testNode("e", 1, .normal, null),
        testNode("f", 1, .pure, 0),
        testNode("g", 1, .impure, 1),
        testNode("h", 1, .impure, 1),
    },
    .wells = &.{ "core0", "core1" },
    .version = "test",
};

test "purity multipliers are the game's" {
    try testing.expectEqual(try Rational.init(1, 2), catalog.Purity.impure.multiplier());
    try testing.expectEqual(Rational.one, catalog.Purity.normal.multiplier());
    try testing.expectEqual(Rational.int(2), catalog.Purity.pure.multiplier());
}

test "counts split nodes from well satellites" {
    const nodes = sample.count(0, .node);
    try testing.expectEqual(PurityCounts{ .impure = 1, .normal = 1, .pure = 2 }, nodes);
    try testing.expectEqual(@as(u32, 4), nodes.total());
    try testing.expectEqual(try Rational.init(11, 2), try nodes.normalEquivalent());
    try testing.expectEqual(PurityCounts{ .impure = 2, .pure = 1 }, sample.count(1, .well));
    try testing.expectEqual(PurityCounts{}, sample.count(1, .water));
    try testing.expectEqual(@as(usize, 2), sample.wellCount(1));
    try testing.expectEqual(@as(usize, 0), sample.wellCount(0));
}

test "capacity counts each node at its purity" {
    const miner: catalog.Extractor = .{ .site = .node, .cycle = .one, .per_cycle = .one, .resources = &.{0} };
    // 60 per minute per normal node: 30 + 60 + 120 + 120.
    try testing.expectEqual(Rational.int(330), (try sample.capacity(miner, 0)).?);
    try testing.expectEqual(Rational.zero, (try sample.capacity(miner, 1)).?);
    const well: catalog.Extractor = .{ .site = .well, .cycle = .one, .per_cycle = .one, .resources = &.{1} };
    try testing.expectEqual(Rational.int(180), (try sample.capacity(well, 1)).?);
    const pump: catalog.Extractor = .{ .site = .water, .cycle = .one, .per_cycle = .int(2), .resources = &.{1} };
    try testing.expectEqual(@as(?Rational, null), try sample.capacity(pump, 1));
}

test "property: capacity is the sum of every node's own rate" {
    var prng: std.Random.DefaultPrng = .init(0x3A9_0001);
    const random = prng.random();
    var nodes: [64]catalog.Node = undefined;
    for (0..500) |_| {
        const len = random.uintAtMost(usize, nodes.len);
        for (nodes[0..len]) |*n| n.* = testNode("n", random.uintLessThan(u16, 3), random.enumValue(catalog.Purity), if (random.boolean()) null else 0);
        const map: Map = .{ .nodes = nodes[0..len], .wells = &.{"core"}, .version = "" };
        const extractor: catalog.Extractor = .{
            .site = if (random.boolean()) .node else .well,
            .cycle = try Rational.init(random.intRangeAtMost(i64, 1, 60), random.intRangeAtMost(i64, 1, 10)),
            .per_cycle = .int(random.intRangeAtMost(i64, 1, 2000)),
            .resources = &.{ 0, 1, 2 },
        };
        const resource = random.uintLessThan(u16, 3);
        var expected = Rational.zero;
        for (nodes[0..len]) |n| {
            if (n.resource != resource or n.site() != extractor.site) continue;
            expected = try expected.add(try (try extractor.perMinute()).mul(n.purity.multiplier()));
        }
        try testing.expect((try map.capacity(extractor, resource)).?.eql(expected));
    }
}
