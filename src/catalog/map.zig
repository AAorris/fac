//! The map: every resource node and resource well satellite in the world,
//! with its resource and purity, so fac counts real node limits instead of
//! assuming every node is normal. `src/mapdata/` builds it.

const std = @import("std");
const Rational = @import("../core/rational.zig").Rational;
const catalog = @import("catalog.zig");

pub const WellIndex = u16;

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

    fn add(counts: *PurityCounts, purity: catalog.Purity) void {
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
    return .{ .id = id, .resource = resource, .purity = purity, .well = well };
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
