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
//!
//! A `built` event records a line the player built and keeps: its goals,
//! the power it draws at most, and the nodes its extractors stand on, as
//! the plan picked them when it was logged. Every later plan treats that
//! power and those nodes as spent. The event holds the facts rather than
//! the goals alone, so the state keeps its meaning when the map or the
//! game data changes, and replay stays a pure function of the events.
//! Since parts, it also holds the steps built (recipe, machines, clock),
//! and when only some parts of the plan were built, their ids and what
//! they make: a later plan of the same goals plans only the rest.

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

/// The largest rate a goal takes, per minute: far beyond any factory.
pub const max_rate = 1_000_000;
/// The largest denominator a rate may have once reduced, so the exact
/// arithmetic of a whole chain stays far from overflow.
pub const max_rate_den = 1_000_000;

/// Reads a rate per minute as typed, or as the log writes it: a decimal
/// (`2.5`) or a fraction of two decimals (`10/3`). Null unless it is above
/// 0 and at most `max_rate`, with a denominator of at most `max_rate_den`.
pub fn parseRate(text: []const u8) ?Rational {
    if (text.len == 0 or text.len > 32) return null;
    const slash = std.mem.findScalar(u8, text, '/');
    const top = parseUnsigned(text[0 .. slash orelse text.len]) orelse return null;
    const bottom = if (slash) |at| parseUnsigned(text[at + 1 ..]) orelse return null else Rational.one;
    const rate = top.div(bottom) catch return null;
    if (!rate.isPositive() or rate.order(.int(max_rate)) == .gt or rate.den > max_rate_den) return null;
    return rate;
}

fn parseUnsigned(text: []const u8) ?Rational {
    if (text.len == 0 or text[0] == '-' or text[0] == '+') return null;
    return Rational.parseDecimal(text) catch null;
}

pub const Kind = enum { tier, power, belt, pipe, origin, radius, claim, unlock, built, free, undo };

/// An item made at a rate per minute.
pub const Goal = struct {
    item: catalog.ItemIndex,
    /// Above 0, as `parseRate` reads it.
    per_minute: Rational,
};

/// A line the player built and keeps, as fac planned it when it was
/// logged: the whole plan of its goals, or some of its parts.
///
/// A line logged before parts existed holds only goals, power, and nodes
/// (`steps` null): it keeps its old meaning, power and nodes spent and
/// nothing more. A line with `steps` is also part of the factory its
/// goals name: a later plan of the same goals counts what its steps make
/// as made, and plans only the rest.
pub const Built = struct {
    /// The goals of the plan it is built from, each item once, in the
    /// order asked; at least one. They name the factory.
    goals: []const Goal,
    /// What it draws at most, in MW: the plan's upper bound, exactly, so
    /// the parts of a plan built one by one draw what the plan does. A
    /// line logged before draws were exact holds the decimal it wrote,
    /// rounded up to 6 places.
    power: Rational,
    /// The nodes and well satellites its extractors stand on, in the
    /// order the plan picked them.
    nodes: []const NodeIndex,
    /// The ids of the parts marked built, as the plan named them; empty
    /// when the line is the whole plan (what was left of it).
    parts: []const []const u8 = &.{},
    /// What the parts make for the goals, each item once; null when the
    /// line is the whole plan, which makes the goals.
    makes: ?[]const Goal = null,
    /// The steps built, in plan order; null on a line logged before steps
    /// were recorded.
    steps: ?[]const BuiltStep = null,
    /// What its steps take of other lines' output that was freed for
    /// other goals, by the line it comes from: each entry's `from` once,
    /// each item once in it. No later plan takes it again.
    takes: []const Free = &.{},

    /// What the line makes: `makes`, or the goals.
    pub fn outputs(line: Built) []const Goal {
        return line.makes orelse line.goals;
    }

    /// Whether the line is part of the factory `goals` name: it records
    /// its steps, and its goals are the same items at the same rates, in
    /// any order. `goals` holds each item once.
    pub fn feeds(line: Built, goals: []const Goal) bool {
        return line.steps != null and sameGoals(line.goals, goals);
    }

    pub fn eql(a: Built, b: Built) bool {
        if (!goalsEql(a.goals, b.goals) or !a.power.eql(b.power)) return false;
        if (!std.mem.eql(NodeIndex, a.nodes, b.nodes) or a.parts.len != b.parts.len) return false;
        for (a.parts, b.parts) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        if ((a.makes == null) != (b.makes == null) or (a.steps == null) != (b.steps == null)) return false;
        if (a.makes) |makes| if (!goalsEql(makes, b.makes.?)) return false;
        if (a.takes.len != b.takes.len) return false;
        for (a.takes, b.takes) |x, y| if (!x.eql(y)) return false;
        if (a.steps) |steps| {
            if (steps.len != b.steps.?.len) return false;
            for (steps, b.steps.?) |x, y| if (x.recipe != y.recipe or x.machines != y.machines or !x.clock.eql(y.clock)) return false;
        }
        return true;
    }

    fn goalsEql(a: []const Goal, b: []const Goal) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (x.item != y.item or !x.per_minute.eql(y.per_minute)) return false;
        return true;
    }
};

/// Whether `a` and `b` are the same items at the same rates, in any
/// order. Each holds each item once.
pub fn sameGoals(a: []const Goal, b: []const Goal) bool {
    if (a.len != b.len) return false;
    for (a) |mine| {
        const same = for (b) |goal| {
            if (goal.item == mine.item) break goal.per_minute.eql(mine.per_minute);
        } else false;
        if (!same) return false;
    }
    return true;
}

/// Output of a built factory that the player frees for other goals: from
/// now on it is supply for any plan of other goals, and no longer made
/// for its own. Only what the factory's built lines make can be taken,
/// so a plan caps it there (`plan.builtFor`); the event holds what the
/// player said, and replay stays pure.
pub const Free = struct {
    /// What is freed, each item once, each at a positive amount per
    /// minute.
    items: []const Goal,
    /// The goals of the factory it comes from, each item once: its built
    /// lines are those whose goals these are (`Built.feeds`).
    from: []const Goal,

    pub fn eql(a: Free, b: Free) bool {
        return Built.goalsEql(a.items, b.items) and Built.goalsEql(a.from, b.from);
    }
};

/// One step of a built line: whole machines on one recipe, sharing one
/// clock, as the plan built them.
pub const BuiltStep = struct {
    recipe: catalog.RecipeIndex,
    /// From 1 to `max_step_machines`.
    machines: u32,
    /// The clock they share, as a fraction: in (0, 1]. As a percent,
    /// `clock * 100`, it fits a `Rational` too: the log writes it so, and
    /// both the decoder and `fac state built` check it.
    clock: Rational,

    /// Machines at 100% clock, exactly: `machines * clock`.
    pub fn exact(step: BuiltStep) Rational.Error!Rational {
        return step.clock.mul(.int(step.machines));
    }
};

/// The most machines one built step takes: far beyond any factory.
pub const max_step_machines = 1_000_000;

/// The longest part id a log takes.
pub const max_part_id = 64;

/// Whether `id` reads as a part id: lowercase letters and digits, with
/// single hyphens between them, as `plan.partId` writes them.
pub fn isPartId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_part_id or id[0] == '-' or id[id.len - 1] == '-') return false;
    var hyphen = false;
    for (id) |char| switch (char) {
        'a'...'z', '0'...'9' => hyphen = false,
        '-' => {
            if (hyphen) return false;
            hyphen = true;
        },
        else => return false,
    };
    return true;
}

/// Reads a positive amount as the log writes one: a decimal (`2.5`) or a
/// fraction of two decimals (`10/3`), bounded only by its size. Null
/// otherwise.
pub fn parseAmount(text: []const u8) ?Rational {
    const amount = parseQuotient(text) orelse return null;
    return if (amount.isPositive()) amount else null;
}

/// The power of a log's built lines, every one, in effect or undone, kept
/// small enough that what any of them draw, alone or with a power budget,
/// computes exactly: the lcm of their denominators and a budget's
/// 1,000,000, times their sum and the largest budget, fits an i64. A
/// line's exact power can have any denominator, and a few coprime ones
/// would pass that.
pub const Draws = struct {
    den: i64 = 1_000_000,
    sum: Rational = .zero,

    /// Counts a line drawing `mw`, at least 0; Overflow, and nothing
    /// counted, when the lines would pass the bound.
    pub fn add(draws: *Draws, mw: Rational) error{Overflow}!void {
        const common: i64 = @intCast(std.math.gcd(@as(u64, @intCast(draws.den)), @as(u64, @intCast(mw.den))));
        const den = std.math.mul(i64, @divExact(draws.den, common), mw.den) catch return error.Overflow;
        const sum = draws.sum.add(mw) catch return error.Overflow;
        const most = sum.add(.int(max_power_mw)) catch return error.Overflow;
        _ = most.mul(.int(den)) catch return error.Overflow;
        draws.* = .{ .den = den, .sum = sum };
    }

    /// The draws of the built lines among `events`.
    pub fn of(events: []const Event) error{Overflow}!Draws {
        var draws: Draws = .{};
        for (events) |event| if (event == .built) try draws.add(event.built.power);
        return draws;
    }
};

/// Reads what a built line draws, in MW, as the log writes it: a decimal
/// (`18.375`) or a fraction of two decimals (`80/3`), from 0 to
/// `max_power_mw`. Null otherwise.
pub fn parseDraw(text: []const u8) ?Rational {
    const mw = parseQuotient(text) orelse return null;
    if (mw.order(Rational.int(max_power_mw)) == .gt) return null;
    return mw;
}

/// A decimal or a fraction of two decimals, at least 0, bounded only by
/// its size.
fn parseQuotient(text: []const u8) ?Rational {
    if (text.len == 0 or text.len > 48) return null;
    const slash = std.mem.findScalar(u8, text, '/');
    const top = parseUnsigned(text[0 .. slash orelse text.len]) orelse return null;
    const bottom = if (slash) |at| parseUnsigned(text[at + 1 ..]) orelse return null else Rational.one;
    return top.div(bottom) catch null;
}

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
    /// A line the player built: its power and nodes are spent.
    built: Built,
    /// Output of built lines freed for other goals.
    free: Free,
    /// Cancels the latest event still in effect.
    undo,

    /// Whether two events are the same, a built line's lists compared
    /// item by item.
    pub fn eql(a: Event, b: Event) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .built => |line| line.eql(b.built),
            .free => |freed| freed.eql(b.free),
            else => std.meta.eql(a, b),
        };
    }
};

/// What events refer to: the items and recipes (sorted by key) and the
/// map's nodes (sorted by id). Events hold indexes into these; the log
/// holds keys and ids, so it replays the same after the data changes.
pub const World = struct {
    items: []const catalog.Item,
    recipes: []const catalog.Recipe,
    nodes: []const catalog.Node,

    /// The item whose key is exactly `key`.
    pub fn itemByKey(world: World, key: []const u8) ?catalog.ItemIndex {
        return catalog.indexOfKey(catalog.Item, world.items, key);
    }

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
/// (all but claim, unlock, built, and undo), as typed or as the log writes it.
/// Null when `text` is not one; `expected` says what is.
pub fn parseValue(kind: Kind, text: []const u8) ?Event {
    return switch (kind) {
        .tier => .{ .tier = parseSmall(text, 0, max_tier) orelse return null },
        .belt => .{ .belt = parseSmall(text, 1, max_belt) orelse return null },
        .pipe => .{ .pipe = parseSmall(text, 1, max_pipe) orelse return null },
        .power => .{ .power = parsePower(text) orelse return null },
        .origin => .{ .origin = MapPoint.parse(text) orelse return null },
        .radius => .{ .radius = map_point.parseMeters(text, max_radius_m) orelse return null },
        .claim, .unlock, .built, .free, .undo => null,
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
        .built => "what you built, as you planned it: an item and its rate per minute, such as 'rip 5', or several, such as 'rip 5 rotor 4'; with --part, only that part of the plan",
        .free => "what a built line makes that now feeds other goals: an item and its rate per minute, such as 'rip 5', or several, such as 'rip 5 rotor 4'",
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

/// A power figure in MW: from 0 to `max_power_mw`, with at most 6
/// decimals.
pub fn parsePower(text: []const u8) ?Rational {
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
    /// The lines built and still in effect, in log order.
    built: []const Built = &.{},
    /// The nodes the built lines stand on, sorted: no plan uses them.
    occupied: []const NodeIndex = &.{},
    /// What is freed of built lines' output and still in effect, in log
    /// order.
    freed: []const Free = &.{},

    /// What the built lines draw at most, in MW: the sum of their power.
    pub fn builtPower(s: State) Rational.Error!Rational {
        var sum = Rational.zero;
        for (s.built) |line| sum = try sum.add(line.power);
        return sum;
    }

    /// Whether a built line stands on the node at `index`.
    pub fn isOccupied(s: State, index: NodeIndex) bool {
        return std.sort.binarySearch(NodeIndex, s.occupied, index, struct {
            fn order(wanted: NodeIndex, item: NodeIndex) std.math.Order {
                return std.math.order(wanted, item);
            }
        }.order) != null;
    }

    pub fn eql(a: State, b: State) bool {
        if (a.built.len != b.built.len or a.freed.len != b.freed.len) return false;
        for (a.built, b.built) |x, y| if (!x.eql(y)) return false;
        for (a.freed, b.freed) |x, y| if (!x.eql(y)) return false;
        return std.meta.eql(a.tier, b.tier) and
            std.meta.eql(a.power, b.power) and
            std.meta.eql(a.belt, b.belt) and
            std.meta.eql(a.pipe, b.pipe) and
            std.meta.eql(a.origin, b.origin) and
            std.meta.eql(a.radius, b.radius) and
            std.mem.eql(NodeIndex, a.claimed, b.claimed) and
            std.mem.eql(catalog.RecipeIndex, a.unlocked, b.unlocked) and
            std.mem.eql(NodeIndex, a.occupied, b.occupied);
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
    var built: std.ArrayList(Built) = .empty;
    var occupied: std.ArrayList(NodeIndex) = .empty;
    var freed: std.ArrayList(Free) = .empty;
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
            .built => |line| {
                try built.append(arena, line);
                for (line.nodes) |node| try insertSorted(NodeIndex, arena, &occupied, node);
            },
            .free => |given| try freed.append(arena, given),
            .undo => {},
        }
    }
    state.claimed = claimed.items;
    state.unlocked = unlocked.items;
    state.built = built.items;
    state.occupied = occupied.items;
    state.freed = freed.items;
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

/// A world of two items, three recipes (one alternate), and three nodes.
pub const test_world: World = .{
    .items = &.{
        .{ .key = "Desc_IronIngot_C", .name = "Iron Ingot", .description = "", .form = .solid, .raw = false, .sink_points = null },
        .{ .key = "Desc_IronPlate_C", .name = "Iron Plate", .description = "", .form = .solid, .raw = false, .sink_points = null },
    },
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
        .built => .{ .built = test_built[random.uintLessThan(usize, test_built.len)] },
        .free => .{ .free = test_free[random.uintLessThan(usize, test_free.len)] },
        .undo => .undo,
    };
}

/// Built lines in `test_world`: one goal or two, rates and power that the
/// log writes as decimals and as fractions, with nodes and without.
pub const test_built = [_]Built{
    .{ .goals = &.{.{ .item = 1, .per_minute = .int(5) }}, .power = .int(44), .nodes = &.{1} },
    .{ .goals = &.{ .{ .item = 1, .per_minute = .{ .num = 10, .den = 3 } }, .{ .item = 0, .per_minute = .{ .num = 5, .den = 2 } } }, .power = .{ .num = 1000001, .den = 1000000 }, .nodes = &.{ 2, 0 } },
    .{ .goals = &.{.{ .item = 0, .per_minute = .{ .num = 1, .den = 7 } }}, .power = .zero, .nodes = &.{} },
    // With its steps: the whole plan, then one part of it, then none left
    // but a raw goal's extraction.
    .{ .goals = &.{.{ .item = 1, .per_minute = .int(5) }}, .power = .int(44), .nodes = &.{1}, .steps = &.{ .{ .recipe = 2, .machines = 2, .clock = .{ .num = 5, .den = 6 } }, .{ .recipe = 1, .machines = 1, .clock = .one } } },
    .{ .goals = &.{.{ .item = 1, .per_minute = .int(5) }}, .power = .{ .num = 7, .den = 2 }, .nodes = &.{}, .parts = &.{ "iron-ingot", "x2" }, .makes = &.{.{ .item = 0, .per_minute = .{ .num = 10, .den = 3 } }}, .steps = &.{.{ .recipe = 1, .machines = 1, .clock = .{ .num = 1, .den = 9999991 } }} },
    .{ .goals = &.{.{ .item = 0, .per_minute = .int(3) }}, .power = .zero, .nodes = &.{2}, .steps = &.{} },
    // A part whose power is no short decimal.
    .{ .goals = &.{.{ .item = 1, .per_minute = .int(5) }}, .power = .{ .num = 80, .den = 3 }, .nodes = &.{}, .parts = &.{"x"}, .makes = &.{.{ .item = 0, .per_minute = .int(5) }}, .steps = &.{.{ .recipe = 1, .machines = 3, .clock = .{ .num = 8, .den = 9 } }} },
    // A line built on freed output: it takes ingots from another line.
    .{ .goals = &.{.{ .item = 1, .per_minute = .int(5) }}, .power = .int(4), .nodes = &.{}, .steps = &.{.{ .recipe = 2, .machines = 2, .clock = .{ .num = 5, .den = 6 } }}, .takes = &.{.{ .items = &.{.{ .item = 0, .per_minute = .{ .num = 15, .den = 2 } }}, .from = &.{.{ .item = 0, .per_minute = .int(10) }} }} },
};

/// Frees in `test_world`: all a line makes, and some of it, at rates
/// the log writes as decimals and as fractions.
pub const test_free = [_]Free{
    .{ .items = &.{.{ .item = 1, .per_minute = .int(5) }}, .from = &.{.{ .item = 1, .per_minute = .int(5) }} },
    .{ .items = &.{.{ .item = 0, .per_minute = .{ .num = 7, .den = 3 } }}, .from = &.{ .{ .item = 1, .per_minute = .{ .num = 10, .den = 3 } }, .{ .item = 0, .per_minute = .{ .num = 5, .den = 2 } } } },
};

test "property: draws within bounds sum exactly, any of them, and less from any budget" {
    var prng: std.Random.DefaultPrng = .init(0xD4A3_0001);
    const random = prng.random();
    for (0..2000) |_| {
        var draws: Draws = .{};
        var kept: [8]Rational = undefined;
        var len: usize = 0;
        for (0..8) |_| {
            const mw = Rational.init(random.intRangeAtMost(i64, 0, 1_000_000_000), random.intRangeAtMost(i64, 1, 5_000)) catch unreachable; // den is positive
            if (mw.order(.int(max_power_mw)) == .gt) continue;
            draws.add(mw) catch continue;
            kept[len] = mw;
            len += 1;
        }
        // Any lines of them in effect, as undo leaves some, sum, and a
        // budget less that sum computes.
        for (0..16) |_| {
            var sum = Rational.zero;
            for (kept[0..len]) |mw| {
                if (random.boolean()) sum = try sum.add(mw);
            }
            const budget = Rational.init(random.intRangeAtMost(i64, 0, max_power_mw * 1_000_000), 1_000_000) catch unreachable; // den is positive
            _ = try budget.sub(sum);
        }
    }
    // Two coprime denominators near 8,000 pass the bound together.
    var draws: Draws = .{};
    try draws.add(try .init(1, 7919));
    try testing.expectError(error.Overflow, draws.add(try .init(1, 7907)));
    try testing.expectEqual(try Rational.init(1, 7919), draws.sum);
}

test "a built line spends its nodes and power until it is undone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const two = try replay(a, &.{ .{ .built = test_built[0] }, .{ .claim = 1 }, .{ .built = test_built[1] } });
    try testing.expectEqual(@as(usize, 2), two.built.len);
    // Sorted, each node once; a claimed node can be built on too.
    try testing.expectEqualSlices(NodeIndex, &.{ 0, 1, 2 }, two.occupied);
    try testing.expectEqualSlices(NodeIndex, &.{1}, two.claimed);
    try testing.expect(two.isOccupied(2) and two.isOccupied(0));
    try testing.expectEqual(try Rational.init(45000001, 1000000), try two.builtPower());
    // Undoing the second releases its nodes and power, and only those.
    const one = try replay(a, &.{ .{ .built = test_built[0] }, .{ .claim = 1 }, .{ .built = test_built[1] }, .undo });
    try testing.expectEqualSlices(NodeIndex, &.{1}, one.occupied);
    try testing.expectEqual(Rational.int(44), try one.builtPower());
    try testing.expect(!one.isOccupied(2));
    try testing.expect(!one.eql(two));
    try testing.expectEqual(Rational.zero, try (State{}).builtPower());
    // Equal lines compare by value, not by where their lists live.
    const copy: Built = .{ .goals = try a.dupe(Goal, test_built[1].goals), .power = test_built[1].power, .nodes = try a.dupe(NodeIndex, test_built[1].nodes) };
    try testing.expect((Event{ .built = copy }).eql(.{ .built = test_built[1] }));
    try testing.expect(!(Event{ .built = test_built[0] }).eql(.{ .built = test_built[1] }));
    try testing.expect(!(Event{ .tier = 1 }).eql(.undo));
}

test "rates read as decimals or fractions, within bounds" {
    try testing.expectEqual(Rational.one, parseRate("1").?);
    try testing.expectEqual(try Rational.init(5, 2), parseRate("2.5").?);
    try testing.expectEqual(try Rational.init(10, 3), parseRate("10/3").?);
    try testing.expectEqual(try Rational.init(1, 2), parseRate(".5").?);
    try testing.expectEqual(try Rational.init(5, 3), parseRate("2.5/1.5").?);
    try testing.expectEqual(Rational.int(max_rate), parseRate("1000000").?);
    for ([_][]const u8{
        "",          "0",          "-1",      "+1", "1/0", "0/5", "1000000.5", "1e3", "x", "1/", "/2", "1/2/3", " 1",
        "1/1000001", "0.00000001", "2,000/1", "1 ", "--1", "/",   "1.2.3",
    }) |bad| {
        try testing.expectEqual(@as(?Rational, null), parseRate(bad));
    }
}

test "property: parseRate never crashes and only returns rates in bounds" {
    var prng: std.Random.DefaultPrng = .init(0x9A7E_0001);
    const random = prng.random();
    const alphabet = "0123456789./-+e ";
    var buffer: [40]u8 = undefined;
    for (0..20000) |_| {
        const len = random.uintAtMost(usize, buffer.len);
        for (buffer[0..len]) |*char| char.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const rate = parseRate(buffer[0..len]) orelse continue;
        try testing.expect(rate.isPositive() and rate.order(.int(max_rate)) != .gt and rate.den <= max_rate_den);
    }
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

test "a built line with steps feeds a plan of the same goals, in any order, and an old line feeds none" {
    const plate: Goal = .{ .item = 1, .per_minute = .int(5) };
    const ingot: Goal = .{ .item = 0, .per_minute = .int(3) };
    const line: Built = .{ .goals = &.{ plate, ingot }, .power = .zero, .nodes = &.{}, .steps = &.{} };
    try testing.expect(line.feeds(&.{ plate, ingot }));
    try testing.expect(line.feeds(&.{ ingot, plate }));
    try testing.expect(!line.feeds(&.{plate}));
    try testing.expect(!line.feeds(&.{ plate, .{ .item = 0, .per_minute = .int(4) } }));
    var old = line;
    old.steps = null;
    try testing.expect(!old.feeds(&.{ plate, ingot }));
    // What a line makes: its parts', or the goals.
    try testing.expectEqual(@as(usize, 2), line.outputs().len);
    try testing.expectEqual(try Rational.init(10, 3), test_built[4].outputs()[0].per_minute);
}

test "part ids are lowercase words joined by single hyphens; amounts are positive" {
    for ([_][]const u8{ "iron-plate", "screws", "x2", "heavy-modular-frame", "a" }) |id| try testing.expect(isPartId(id));
    for ([_][]const u8{ "", "-a", "a-", "a--b", "Iron", "a_b", "a b", &(@as([65]u8, @splat('a'))) }) |id| try testing.expect(!isPartId(id));
    try testing.expectEqual(try Rational.init(1, 9999991), parseAmount("1/9999991").?);
    try testing.expectEqual(Rational.int(3000000), parseAmount("3000000").?);
    for ([_][]const u8{ "", "0", "-1", "1/0", "x", "0/3" }) |bad| try testing.expectEqual(@as(?Rational, null), parseAmount(bad));
}

test "a free stays in effect, in log order, until it is undone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const both = try replay(a, &.{ .{ .built = test_built[3] }, .{ .free = test_free[0] }, .{ .free = test_free[1] } });
    try testing.expectEqual(@as(usize, 2), both.freed.len);
    try testing.expect(both.freed[0].eql(test_free[0]));
    const one = try replay(a, &.{ .{ .built = test_built[3] }, .{ .free = test_free[0] }, .{ .free = test_free[1] }, .undo });
    try testing.expectEqual(@as(usize, 1), one.freed.len);
    try testing.expect(!one.eql(both));
    try testing.expect(!(Event{ .free = test_free[0] }).eql(.{ .free = test_free[1] }));
    // The goals a free names match a line's in any order.
    try testing.expect(sameGoals(test_free[1].from, &.{ test_free[1].from[1], test_free[1].from[0] }));
}
