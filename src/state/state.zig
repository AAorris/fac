//! The player's state as an event log (ROADMAP.md step 5). Each `fac state`
//! command appends one event; the state is the replay of the log, so
//! history, undo, and what-ifs from any event come free. `replay` is a pure
//! function of the events. The log's text format is `log.zig`; reading and
//! writing the file is the CLI's job.
//!
//! Undo is an event too, so the log only ever grows. An undo cancels the
//! latest event still in effect that is not itself an undo; a second undo
//! cancels the one before that, and so on back to the start. Undos are
//! never undone (there is no redo), and an undo with nothing left to cancel
//! changes nothing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;
const map_point = @import("../core/map_point.zig");
const MapPoint = map_point.MapPoint;
const catalog = @import("../catalog/catalog.zig");

pub const log = @import("log.zig");

/// An index into `catalog.Map.nodes`.
pub const NodeIndex = u32;

/// The limits fac owns until step 4 brings tiers, belts, and pipes in from
/// docs.json: milestone tiers 0 to 9, and belts and pipes up to the fastest
/// Mk in `catalog.belt_per_minute` and `catalog.pipe_per_minute`.
pub const max_tier = 9;
pub const max_belt = catalog.belt_per_minute.len;
pub const max_pipe = catalog.pipe_per_minute.len;
/// The largest power budget accepted, in MW: far above any factory.
pub const max_power_mw = 10_000_000;
/// The largest radius accepted, in meters: wider than the whole map.
pub const max_radius_m = 20_000;

pub const Kind = enum { tier, power, belt, pipe, origin, radius, claim, unlock, undo };

pub const Event = union(Kind) {
    /// The highest milestone tier unlocked, 0 to `max_tier`.
    tier: u8,
    /// The power budget in MW: at least 0, with at most 6 decimals, so the
    /// log writes it exactly.
    power: Rational,
    /// The fastest conveyor belt unlocked, as its Mk number.
    belt: u8,
    /// The fastest pipeline unlocked, as its Mk number.
    pipe: u8,
    /// Where the player builds, as the map shows it.
    origin: MapPoint,
    /// How far from the origin, in a straight line, nodes are in reach, in
    /// whole centimeters.
    radius: u32,
    /// A map node the player uses.
    claim: NodeIndex,
    /// An alternate recipe the player has unlocked.
    unlock: catalog.RecipeIndex,
    /// Cancels the latest event still in effect.
    undo,
};

/// What events refer to: the recipes (sorted by key) and the map's nodes
/// (sorted by id). Events hold indexes into these; the log holds keys and
/// ids, so it replays the same after the data changes.
pub const World = struct {
    recipes: []const catalog.Recipe,
    nodes: []const catalog.Node,

    /// The node whose id is exactly `id`.
    pub fn nodeById(world: World, id: []const u8) ?NodeIndex {
        const Compare = struct {
            fn compare(wanted: []const u8, node: catalog.Node) std.math.Order {
                return std.mem.order(u8, wanted, node.id);
            }
        };
        const index = std.sort.binarySearch(catalog.Node, world.nodes, id, Compare.compare) orelse return null;
        return @intCast(index);
    }

    /// The recipe whose key is exactly `key`.
    pub fn recipeByKey(world: World, key: []const u8) ?catalog.RecipeIndex {
        return catalog.indexOfKey(catalog.Recipe, world.recipes, key);
    }
};

/// Reads the value of a `kind` event that refers to nothing in the world
/// (all but claim, unlock, and undo), as typed or as the log writes it.
/// Null when `text` is not one; `expected` says what is.
pub fn parseValue(kind: Kind, text: []const u8) ?Event {
    return switch (kind) {
        .tier => .{ .tier = parseSmall(text, 0, max_tier) orelse return null },
        .belt => .{ .belt = parseSmall(text, 1, max_belt) orelse return null },
        .pipe => .{ .pipe = parseSmall(text, 1, max_pipe) orelse return null },
        .power => .{ .power = parsePower(text) orelse return null },
        .origin => .{ .origin = MapPoint.parse(text) orelse return null },
        .radius => .{ .radius = map_point.parseMeters(text, max_radius_m) orelse return null },
        .claim, .unlock, .undo => null,
    };
}

/// What a `kind` event's value must be, to finish "... is not <expected>".
pub fn expected(kind: Kind) []const u8 {
    return switch (kind) {
        .tier => std.fmt.comptimePrint("a tier from 0 to {d}", .{max_tier}),
        .belt => std.fmt.comptimePrint("a belt Mk from 1 to {d}", .{max_belt}),
        .pipe => std.fmt.comptimePrint("a pipe Mk from 1 to {d}", .{max_pipe}),
        .power => std.fmt.comptimePrint("a power budget in MW from 0 to {d}, with at most 6 decimals", .{max_power_mw}),
        .origin => "a map position as the map shows it, such as \"-249,899 / -190,381\"",
        .radius => std.fmt.comptimePrint("a distance in meters from 0 to {d}", .{max_radius_m}),
        .claim => "a map node id, as 'fac nodes' lists them",
        .unlock => "an alternate recipe",
        .undo => "empty",
    };
}

/// A whole number from `min` to `max`, digits only.
fn parseSmall(text: []const u8, min: u8, max: u8) ?u8 {
    if (text.len == 0 or text.len > 3) return null;
    var value: u16 = 0;
    for (text) |char| {
        if (char < '0' or char > '9') return null;
        value = value * 10 + (char - '0');
    }
    if (value < min or value > max) return null;
    return @intCast(value);
}

fn parsePower(text: []const u8) ?Rational {
    const mw = Rational.parseDecimal(text) catch return null;
    if (mw.num < 0 or mw.order(Rational.int(max_power_mw)) == .gt) return null;
    // At most 6 decimals: then `Rational.format` writes it exactly.
    const scaled = mw.mul(Rational.int(1_000_000)) catch return null;
    if (scaled.den != 1) return null;
    return mw;
}

/// The state after replaying a log. Unset limits are null: the log never
/// said. Lists are sorted by index and hold no duplicates.
pub const State = struct {
    tier: ?u8 = null,
    /// MW.
    power: ?Rational = null,
    belt: ?u8 = null,
    pipe: ?u8 = null,
    origin: ?MapPoint = null,
    /// Whole centimeters.
    radius: ?u32 = null,
    claimed: []const NodeIndex = &.{},
    unlocked: []const catalog.RecipeIndex = &.{},

    pub fn eql(a: State, b: State) bool {
        return std.meta.eql(a.tier, b.tier) and
            std.meta.eql(a.power, b.power) and
            std.meta.eql(a.belt, b.belt) and
            std.meta.eql(a.pipe, b.pipe) and
            std.meta.eql(a.origin, b.origin) and
            std.meta.eql(a.radius, b.radius) and
            std.mem.eql(NodeIndex, a.claimed, b.claimed) and
            std.mem.eql(catalog.RecipeIndex, a.unlocked, b.unlocked);
    }
};

/// For each event, the index of the event it cancels: set only for an undo
/// that cancels one. Allocated with `arena`.
pub fn undoTargets(arena: Allocator, events: []const Event) Allocator.Error![]const ?u32 {
    const targets = try arena.alloc(?u32, events.len);
    var in_effect: std.ArrayList(u32) = .empty;
    for (events, targets, 0..) |event, *target, index| {
        target.* = null;
        if (event == .undo) {
            target.* = in_effect.pop();
        } else {
            try in_effect.append(arena, @intCast(index));
        }
    }
    return targets;
}

/// The state that `events` leave, in order, after undos. Pure: the same
/// events give the same state. Lists are allocated with `arena`.
pub fn replay(arena: Allocator, events: []const Event) Allocator.Error!State {
    const cancelled = try arena.alloc(bool, events.len);
    @memset(cancelled, false);
    for (try undoTargets(arena, events)) |target| {
        if (target) |index| cancelled[index] = true;
    }
    var state: State = .{};
    var claimed: std.ArrayList(NodeIndex) = .empty;
    var unlocked: std.ArrayList(catalog.RecipeIndex) = .empty;
    for (events, cancelled) |event, skip| {
        if (skip) continue;
        switch (event) {
            .tier => |tier| state.tier = tier,
            .power => |mw| state.power = mw,
            .belt => |mk| state.belt = mk,
            .pipe => |mk| state.pipe = mk,
            .origin => |point| state.origin = point,
            .radius => |cm| state.radius = cm,
            .claim => |node| try insertSorted(NodeIndex, arena, &claimed, node),
            .unlock => |recipe| try insertSorted(catalog.RecipeIndex, arena, &unlocked, recipe),
            .undo => {},
        }
    }
    state.claimed = claimed.items;
    state.unlocked = unlocked.items;
    return state;
}

fn insertSorted(comptime T: type, arena: Allocator, list: *std.ArrayList(T), value: T) Allocator.Error!void {
    const at = std.sort.lowerBound(T, list.items, value, struct {
        fn order(wanted: T, item: T) std.math.Order {
            return std.math.order(wanted, item);
        }
    }.order);
    if (at < list.items.len and list.items[at] == value) return;
    try list.insert(arena, at, value);
}

const testing = std.testing;

/// A world of three recipes (one alternate) and three nodes.
pub const test_world: World = .{
    .recipes = &.{
        testRecipe("Recipe_Alternate_PureIronIngot_C", "Pure Iron Ingot", true),
        testRecipe("Recipe_IngotIron_C", "Iron Ingot", false),
        testRecipe("Recipe_IronPlate_C", "Iron Plate", false),
    },
    .nodes = &.{
        testNode("BP_FrackingSatellite1"),
        testNode("BP_ResourceNode2"),
        testNode("BP_ResourceNode3"),
    },
};

fn testRecipe(key: []const u8, name: []const u8, alternate: bool) catalog.Recipe {
    return .{ .key = key, .name = name, .machine = 0, .duration = .one, .inputs = &.{}, .outputs = &.{}, .alternate = alternate, .power = null };
}

fn testNode(id: []const u8) catalog.Node {
    return .{ .id = id, .resource = 0, .purity = .normal, .well = null, .position = .{ .x = 0, .y = 0, .z = 0 } };
}

test "values read as typed and refuse what is out of range" {
    try testing.expectEqual(Event{ .tier = 0 }, parseValue(.tier, "0").?);
    try testing.expectEqual(Event{ .tier = 9 }, parseValue(.tier, "9").?);
    try testing.expectEqual(Event{ .belt = 6 }, parseValue(.belt, "6").?);
    try testing.expectEqual(Event{ .pipe = 2 }, parseValue(.pipe, "2").?);
    try testing.expectEqual(Event{ .power = try Rational.init(3001, 10) }, parseValue(.power, "300.1").?);
    try testing.expectEqual(Event{ .origin = .{ .x = -249899, .y = -190381 } }, parseValue(.origin, "-249,899 / -190,381").?);
    try testing.expectEqual(Event{ .radius = 50025 }, parseValue(.radius, "500.25").?);
    const bad = [_]struct { Kind, []const u8 }{
        .{ .tier, "10" },      .{ .tier, "-1" },         .{ .tier, "+3" },        .{ .tier, "1_0" },  .{ .tier, "" },
        .{ .belt, "0" },       .{ .belt, "7" },          .{ .belt, "mk3" },       .{ .pipe, "3" },    .{ .power, "-1" },
        .{ .power, "1e3" },    .{ .power, "0.0000001" }, .{ .power, "10000001" }, .{ .origin, "12" }, .{ .radius, "-1" },
        .{ .radius, "20001" }, .{ .claim, "x" },         .{ .undo, "" },
    };
    for (bad) |case| try testing.expectEqual(@as(?Event, null), parseValue(case[0], case[1]));
}

test "the world finds nodes by id and recipes by key, exactly" {
    try testing.expectEqual(@as(?NodeIndex, 1), test_world.nodeById("BP_ResourceNode2"));
    try testing.expectEqual(@as(?NodeIndex, null), test_world.nodeById("bp_resourcenode2"));
    try testing.expectEqual(@as(?catalog.RecipeIndex, 2), test_world.recipeByKey("Recipe_IronPlate_C"));
    try testing.expectEqual(@as(?catalog.RecipeIndex, null), test_world.recipeByKey("Iron Plate"));
}

test "replay applies events in order, latest value wins, sets stay sorted" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const state = try replay(arena.allocator(), &.{
        .{ .tier = 2 },  .{ .claim = 2 },  .{ .tier = 3 }, .{ .claim = 0 },
        .{ .claim = 2 }, .{ .unlock = 0 }, .{ .belt = 3 }, .{ .power = .int(300) },
    });
    try testing.expectEqual(@as(?u8, 3), state.tier);
    try testing.expectEqual(@as(?u8, 3), state.belt);
    try testing.expectEqual(@as(?u8, null), state.pipe);
    try testing.expectEqualSlices(NodeIndex, &.{ 0, 2 }, state.claimed);
    try testing.expectEqualSlices(catalog.RecipeIndex, &.{0}, state.unlocked);
    try testing.expect((try replay(arena.allocator(), &.{})).eql(.{}));
}

test "undo walks back one event at a time and never undoes an undo" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Nothing to undo: no change.
    try testing.expect((try replay(a, &.{.undo})).eql(.{}));
    try testing.expectEqualSlices(?u32, &.{null}, try undoTargets(a, &.{.undo}));
    // An undo restores the value before the event it cancels.
    try testing.expectEqual(@as(?u8, 2), (try replay(a, &.{ .{ .tier = 2 }, .{ .tier = 3 }, .undo })).tier);
    // Two undos cancel the last two events, not each other.
    const events = [_]Event{ .{ .tier = 1 }, .{ .tier = 2 }, .{ .tier = 3 }, .undo, .undo };
    try testing.expectEqual(@as(?u8, 1), (try replay(a, &events)).tier);
    try testing.expectEqualSlices(?u32, &.{ null, null, null, 2, 1 }, try undoTargets(a, &events));
    // An undo after a new event cancels the new event, skipping cancelled ones.
    const later = [_]Event{ .{ .tier = 1 }, .{ .tier = 2 }, .undo, .{ .belt = 4 }, .undo, .undo };
    try testing.expectEqualSlices(?u32, &.{ null, null, 1, null, 3, 0 }, try undoTargets(a, &later));
    try testing.expect((try replay(a, &later)).eql(.{}));
    // Undoing a claim releases the node.
    try testing.expectEqual(@as(usize, 0), (try replay(a, &.{ .{ .claim = 1 }, .undo })).claimed.len);
    // An extra undo at the start changes nothing later.
    try testing.expectEqual(@as(?u8, 4), (try replay(a, &.{ .undo, .{ .tier = 4 } })).tier);
}

/// A random event that refers only to `test_world`.
pub fn randomEvent(random: std.Random) Event {
    return switch (random.enumValue(Kind)) {
        .tier => .{ .tier = random.uintAtMost(u8, max_tier) },
        .power => .{ .power = Rational.init(random.intRangeAtMost(i64, 0, 1_000_000_000), 1000) catch unreachable }, // den is positive
        .belt => .{ .belt = random.intRangeAtMost(u8, 1, max_belt) },
        .pipe => .{ .pipe = random.intRangeAtMost(u8, 1, max_pipe) },
        .origin => .{ .origin = .{ .x = random.int(i32), .y = random.int(i32) } },
        .radius => .{ .radius = random.uintAtMost(u32, max_radius_m * map_point.cm_per_meter) },
        .claim => .{ .claim = random.uintLessThan(NodeIndex, test_world.nodes.len) },
        .unlock => .{ .unlock = 0 }, // the world's one alternate recipe
        .undo => .undo,
    };
}

test "property: an event followed by an undo changes nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x57A7E_0001);
    const random = prng.random();
    var events: [40]Event = undefined;
    for (0..3000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const len = random.uintAtMost(usize, events.len - 2);
        for (events[0..len]) |*event| event.* = randomEvent(random);
        var event = randomEvent(random);
        if (event == .undo) event = .{ .tier = 0 };
        events[len] = event;
        events[len + 1] = .undo;
        const before = try replay(a, events[0..len]);
        try testing.expect(before.eql(try replay(a, events[0 .. len + 2])));
        // And replay is a function: the same events give the same state.
        try testing.expect(before.eql(try replay(a, events[0..len])));
    }
}

test "property: replay agrees with a log that has its undone events removed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x57A7E_0002);
    const random = prng.random();
    var events: [40]Event = undefined;
    for (0..3000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const len = random.uintAtMost(usize, events.len);
        for (events[0..len]) |*event| event.* = randomEvent(random);
        // A model of undo: a stack of the events in effect.
        var kept: std.ArrayList(Event) = .empty;
        for (events[0..len]) |event| {
            if (event == .undo) {
                _ = kept.pop();
            } else {
                try kept.append(a, event);
            }
        }
        try testing.expect((try replay(a, events[0..len])).eql(try replay(a, kept.items)));
    }
}
