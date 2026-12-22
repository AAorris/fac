//! Suggestions (ROADMAP.md step 7): what makes a plan fit the state, from
//! the plan's own data, exactly.
//!
//! - **The most that fits.** Every limit a plan checks grows with the
//!   rate: the resolver scales every step linearly, so steps' power and
//!   raw demand are linear in the rate. A plan of several goals scales
//!   them together, keeping their ratio, as a milestone asks for its
//!   parts: the walk below runs on that one scale, and each goal's most
//!   is its rate times the largest scale that fits. Extraction power is not: it is the
//!   work of the extractors the plan takes, `k * demand / capacity(k)` for
//!   the fewest `k` from the front of the scope's rungs that cover the
//!   demand. That is linear between the demands where one more extractor
//!   is taken, and jumps there. So power is linear through 0 on each piece
//!   between those breakpoints, and the largest rate that fits is found
//!   exactly by walking the pieces from the top. With a reach, the rungs
//!   are richest first, so the jumps only go up and power grows with the
//!   rate; without one, claimed nodes come first whatever their purity,
//!   so power can drop where a rich node joins a poor claimed one, and the
//!   rates that fit need not be one interval. The walk finds the largest
//!   either way.
//! - **More reach.** For each resource that binds in reach, the smallest
//!   radius around the origin whose nodes, with the claimed ones, cover the
//!   demand at the plan's extractor; and the fewest nodes outside reach to
//!   claim, the nearest such set.
//! - **More power.** The budget the plan needs, with the wider radius when
//!   one is suggested: more nodes in reach changes the extractors, and so
//!   the power. Built lines keep drawing theirs, so the budget to set is
//!   the plan's power plus theirs.
//!
//! Nodes built lines stand on are no one's to take, so no suggestion
//! counts or names them.
//!
//! - **A higher tier.** When a machine the plan builds is unlocked above
//!   the state's tier, no rate fits, and the tier that unlocks every one
//!   of them is the suggestion. No other unlock is suggested: what a tier
//!   unlocks beyond machines (a recipe, an alternate) is step 4 data, not
//!   in fac yet.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;
const catalog = @import("../catalog/catalog.zig");
const resolve = @import("../resolve/resolve.zig");
const state = @import("../state/state.zig");
const plan_ = @import("plan.zig");

const Catalog = catalog.Catalog;
const ItemIndex = catalog.ItemIndex;
const Plan = plan_.Plan;
const UsedNode = plan_.UsedNode;
const Error = plan_.Error;

/// The decimals a rate or power figure takes when typed, as `fac plan` and
/// `fac state power` read them.
const scale: i64 = 1_000_000;

pub const Suggestions = struct {
    /// The most of each goal per minute that fits the state together, in
    /// goal order, each as `fac plan` takes a rate: exactly when its
    /// denominator is at most 1,000,000 (`2/3`), else rounded down to 6
    /// decimals; at most `plan.max_rate`. Null when no such rates fit,
    /// and when parts of the plan's factory are built (`Plan.built`): the
    /// goals at other rates are another factory; and when the plan takes
    /// from other built lines (`Plan.fed`), which give the same at any
    /// rate.
    max_rates: ?[]const Rational,
    /// Each supply limit that binds, in limit order.
    supply: []const Supply,
    /// The smallest radius, in cm, that puts enough nodes in reach for
    /// every binding supply limit. Null when none binds in reach, when
    /// the map cannot cover one that binds (then no radius makes it fit),
    /// or when the plan at that radius passes what fac computes exactly.
    radius: ?u32,
    /// The power budget the plan needs, in MW, rounded up to 6 decimals,
    /// with `radius` in the state when it is set, else as the plan
    /// stands, and what built lines draw added: the budget to set. Null
    /// when the state sets no budget or it fits. It can pass
    /// `state.max_power_mw`: then no budget fits the plan's rate.
    power: ?Rational,
    /// The lowest tier that unlocks every machine the plan builds, when a
    /// tier limit binds; else null.
    tier: ?u8,
    /// With `tier`: the most of each goal that fits together once the
    /// state has it, as `max_rates` reads; null when no rates fit even
    /// then, or without `tier`.
    max_rates_at_tier: ?[]const Rational,
};

/// What would lift one binding supply limit.
pub const Supply = struct {
    resource: ItemIndex,
    /// The plan's extractor for it.
    machine: catalog.MachineIndex,
    needed: Rational,
    available: Rational,
    /// What every node of the resource on the map gives at 100% clock with
    /// the plan's extractor, but those built lines stand on.
    map_per_minute: Rational,
    /// With a reach: the smallest radius, in cm, around the origin whose
    /// nodes and the claimed ones cover `needed`. Null without a reach,
    /// when the whole map does not cover it, or when the radius it takes
    /// is past `state.max_radius_m`.
    radius: ?u32,
    /// With a reach: the fewest nodes outside it to claim so that it
    /// covers `needed`, and of those the set whose farthest node is
    /// nearest; richest first, then nearest. Empty without a reach, when
    /// the whole map does not cover it, or when the plan with every
    /// suggested claim made passes i64.
    claim: []const UsedNode,
};

/// Suggestions for `p`, planned under `s`. Allocated with `arena`.
/// Whether every feed is what another factory's extractors leave
/// unmined (`plan.Feed.mined`).
fn allMined(fed: []const plan_.Feed) bool {
    for (fed) |feed| if (!feed.mined) return false;
    return true;
}

/// The most of `target` that fits `s`, as `max_rates` holds one goal's:
/// null when none fits.
fn mostOfOne(arena: Allocator, c: Catalog, d: resolve.Defaults, map: catalog.Map, s: state.State, target: catalog.ItemIndex) (Error || error{NotPositive})!?[]const Rational {
    const most = (try plan_.mostOf(arena, c, d, map, s, target)) orelse return null;
    return try arena.dupe(Rational, &.{most});
}

pub fn suggest(
    arena: Allocator,
    c: Catalog,
    d: resolve.Defaults,
    map: catalog.Map,
    s: state.State,
    p: Plan,
) (Error || error{NotPositive})!Suggestions {
    var supply: std.ArrayList(Supply) = .empty;
    var radius: ?u32 = null;
    var coverable = true;
    for (p.limits) |limit| {
        if (limit.kind != .supply or !limit.binding()) continue;
        const e = for (p.extraction) |e| {
            if (e.resource == limit.resource.?) break e;
        } else unreachable; // every supply limit is an extraction's
        const lift = try reachFor(arena, c, map, s, e);
        try supply.append(arena, lift);
        if (lift.radius) |r| {
            radius = @max(radius orelse 0, r);
        } else coverable = false;
    }
    if (!coverable) radius = null;

    // The plan at the radius, with or without a budget: other extractors
    // can pass i64 where the plan's did not. Then the radius goes
    // unsuggested, and the power is the plan's as it stands. Each
    // resource's own radius stays: it is the map's fact.
    var needed = p.power;
    if (radius) |r| {
        var wider = s;
        wider.radius = r;
        if (plan_.powerUnder(arena, c, d, map, wider, p)) |at_radius| {
            needed = at_radius;
        } else |err| switch (err) {
            error.Overflow => radius = null,
            else => |e| return e,
        }
    }
    // The plan with every suggested claim made passes i64 the same way:
    // then no claim is suggested.
    if (try claimsOverflow(arena, c, d, map, s, p, supply.items)) {
        for (supply.items) |*lift| lift.claim = &.{};
    }
    var power: ?Rational = null;
    if (s.power) |budget| {
        // What built lines leave, as the plan's power limit has it; the
        // budget suggested is what they and the plan draw, rounded up.
        const built = try s.builtPower();
        const left = if (built.order(budget) == .lt) try budget.sub(built) else Rational.zero;
        if (needed.order(left) == .gt) power = try ceilScaled(try needed.add(built));
    }
    var tier: ?u8 = null;
    for (p.limits) |limit| {
        if (limit.kind != .tier or !limit.binding()) continue;
        const needs: u8 = @intCast(limit.needed.num); // a whole tier, from `catalog.Unlock`
        tier = @max(tier orelse 0, needs);
    }
    return .{
        // A plan of other rates is another factory, which the built parts
        // of this one do not feed: no lower rate is offered for the rest.
        // What a plan takes from built lines does not scale with its rate,
        // so none is offered then either.
        // But what other factories' extractors leave unmined does not
        // grow either, and a plan near one is common: of one goal, the
        // most that fits is found by planning again (`plan.mostOf`).
        .max_rates = if (p.built.len > 0)
            null
        else if (p.fed.len == 0)
            try maxRates(arena, c, p)
        else if (p.goals.len == 1 and allMined(p.fed))
            try mostOfOne(arena, c, d, map, s, p.goals[0].item)
        else
            null,
        .supply = supply.items,
        .radius = radius,
        .power = power,
        .tier = tier,
        // The plan builds the same machines at any tier, so at `tier` its
        // other limits are what they are now.
        .max_rates_at_tier = if (tier != null) try maxRatesAnyTier(arena, c, p) else null,
    };
}

/// Whether the plan of `p`'s goals, with every node in `supply`'s claims
/// claimed too, passes i64. False when no claim is suggested.
fn claimsOverflow(
    arena: Allocator,
    c: Catalog,
    d: resolve.Defaults,
    map: catalog.Map,
    s: state.State,
    p: Plan,
    supply: []const Supply,
) Error!bool {
    var claimed: std.ArrayList(state.NodeIndex) = .empty;
    for (supply) |lift| {
        for (lift.claim) |node| try claimed.append(arena, node.node);
    }
    if (claimed.items.len == 0) return false;
    try claimed.appendSlice(arena, s.claimed);
    std.mem.sort(state.NodeIndex, claimed.items, {}, std.sort.asc(state.NodeIndex));
    var with = s;
    with.claimed = claimed.items;
    _ = plan_.powerUnder(arena, c, d, map, with, p) catch |err| switch (err) {
        error.Overflow => return true,
        else => |e| return e,
    };
    return false;
}

/// The smallest radius and the fewest claims that cover extraction `e`.
fn reachFor(arena: Allocator, c: Catalog, map: catalog.Map, s: state.State, e: plan_.Extraction) Error!Supply {
    const base = try c.machines[e.machine].kind.extractor.perMinute();
    var lift: Supply = .{
        .resource = e.resource,
        .machine = e.machine,
        .needed = e.per_minute,
        .available = e.available.?,
        .map_per_minute = .zero,
        .radius = null,
        .claim = &.{},
    };
    // Every node of the resource: the claimed ones count wherever they are,
    // the rest by distance from the origin.
    const origin: ?catalog.Position = if (s.origin) |o| .{ .x = o.x, .y = o.y, .z = 0 } else null;
    var claimed = Rational.zero;
    var outside: std.ArrayList(UsedNode) = .empty;
    for (map.nodes, 0..) |node, index| {
        if (node.resource != e.resource or node.site() != e.site) continue;
        if (s.isOccupied(@intCast(index))) continue;
        const rate = try base.mul(node.purity.multiplier());
        lift.map_per_minute = try lift.map_per_minute.add(rate);
        if (plan_.isClaimed(s, @intCast(index))) {
            claimed = try claimed.add(rate);
            continue;
        }
        try outside.append(arena, .{
            .node = @intCast(index),
            .claimed = false,
            .distance_squared = if (origin) |o| node.position.horizontalDistanceSquared(o) else null,
            .reach_distance = plan_.reachDistance(s, node.position),
            .per_minute = rate,
        });
    }
    if (e.scope != .reach or lift.map_per_minute.order(e.per_minute) == .lt) return lift;
    const radius_cm = s.radius.?;

    // The radius: nearest the reach first (its line, when it has one),
    // until they cover the need.
    std.mem.sort(UsedNode, outside.items, {}, struct {
        fn less(_: void, a: UsedNode, b: UsedNode) bool {
            const order = a.reach_distance.?.order(b.reach_distance.?);
            if (order != .eq) return order == .lt;
            return a.node < b.node;
        }
    }.less);
    var capacity = claimed;
    for (outside.items) |node| {
        capacity = try capacity.add(node.per_minute);
        if (capacity.order(e.per_minute) == .lt) continue;
        // A point exactly at the radius is in reach, so the radius is the
        // distance rounded up to the centimeter.
        const cm = node.reach_distance.?.ceilCm();
        // Past the widest radius the state takes, no radius covers it;
        // claims still do.
        if (cm <= state.max_radius_m * catalog.Position.cm_per_meter) lift.radius = @intCast(cm);
        break;
    }

    // The claims: the fewest nodes outside reach that cover the shortfall,
    // and of those the set whose farthest node is nearest. Nodes of one
    // resource differ only by purity, so the richest k of the nearest
    // nodes are their pure ones first, nearest first, then normal, then
    // impure; the first prefix, by distance, whose richest k cover it
    // holds the set. `outside` is sorted nearest first.
    var unreached: std.ArrayList(UsedNode) = .empty;
    for (outside.items) |node| {
        if (!node.reach_distance.?.within(radius_cm)) try unreached.append(arena, node);
    }
    const shortfall = try e.per_minute.sub(lift.available);
    const fewest = try fewestCovering(map, unreached.items, shortfall, unreached.items.len);
    if (fewest > unreached.items.len) return lift; // the radius above proves they cover it
    var end: usize = fewest;
    while (end < unreached.items.len) : (end += 1) {
        if (try fewestCovering(map, unreached.items, shortfall, end) == fewest) break;
    }
    const near = unreached.items[0..end];
    var claim: std.ArrayList(UsedNode) = try .initCapacity(arena, fewest);
    for ([_]catalog.Purity{ .pure, .normal, .impure }) |purity| {
        for (near) |node| {
            if (claim.items.len == fewest) break;
            if (map.nodes[node.node].purity == purity) claim.appendAssumeCapacity(node);
        }
    }
    lift.claim = claim.items;
    return lift;
}

/// How many of the first `end` of `nodes` it takes, richest first, to
/// cover `shortfall`; `nodes.len + 1` when they all do not.
fn fewestCovering(map: catalog.Map, nodes: []const UsedNode, shortfall: Rational, end: usize) Error!usize {
    var by_purity: [3]Rational = @splat(.zero); // impure, normal, pure
    var counts: catalog.PurityCounts = .{};
    for (nodes[0..end]) |node| {
        const purity = map.nodes[node.node].purity;
        counts.add(purity);
        by_purity[@backingInt(purity)] = node.per_minute;
    }
    var capacity = Rational.zero;
    var taken: usize = 0;
    for ([_]catalog.Purity{ .pure, .normal, .impure }) |purity| {
        for (0..counts.get(purity)) |_| {
            if (capacity.order(shortfall) != .lt) return taken;
            capacity = try capacity.add(by_purity[@backingInt(purity)]);
            taken += 1;
        }
    }
    return if (capacity.order(shortfall) != .lt) taken else nodes.len + 1;
}

/// The extractors of one resource, as the plan takes them: `thresholds[k]`
/// is what the first k + 1 yield at 100% clock. `N` is `Small` or `Wide`.
fn Ladder(comptime N: type) type {
    return struct {
        /// Demand per unit of the goals' scale.
        per_rate: N,
        /// MW per extractor at 100% clock.
        draw: N,
        thresholds: []const N,

        /// The extractors' work in machines at 100% clock, at `demand`: the
        /// fewest k from the front that cover it, at a shared clock, or all
        /// of them at 100% when they do not.
        fn work(ladder: @This(), arena: Allocator, demand: N) !N {
            if (!demand.isPositive()) return N.of(arena, .zero);
            // The first threshold at or above the demand.
            var at: usize = 0;
            var end = ladder.thresholds.len;
            while (at < end) {
                const middle = at + (end - at) / 2;
                if (try ladder.thresholds[middle].order(demand) == .lt) at = middle + 1 else end = middle;
            }
            if (at == ladder.thresholds.len) return N.of(arena, .int(@intCast(ladder.thresholds.len)));
            return (try (try N.of(arena, .int(@intCast(at + 1)))).mul(demand)).div(ladder.thresholds[at]);
        }
    };
}

/// The most of `p`'s first goal per minute that fits the state `p` was
/// planned under, as `maxRates` gives it: for a plan of one goal, the
/// most of it that fits.
pub fn maxRate(arena: Allocator, c: Catalog, p: Plan) Error!?Rational {
    return if (try maxRates(arena, c, p)) |most| most[0] else null;
}

/// The most of each of `p`'s goals per minute that fits the state `p` was
/// planned under, scaling every goal together, in goal order: each as
/// `fac plan` takes a rate, exactly when it can, else rounded down to 6
/// decimals; each at most `plan.max_rate`. Null when no such rates fit,
/// which includes a most below 0.000001, the least rate `fac plan` takes,
/// and a machine above the state's tier, which no rate lifts.
pub fn maxRates(arena: Allocator, c: Catalog, p: Plan) Error!?[]const Rational {
    for (p.limits) |limit| if (limit.kind == .tier and limit.binding()) return null;
    return maxRatesAnyTier(arena, c, p);
}

/// `maxRates` as if every tier limit fit: power and supply alone.
fn maxRatesAnyTier(arena: Allocator, c: Catalog, p: Plan) Error!?[]const Rational {
    // In i64 first; the rare plan whose walk passes it walks again,
    // exactly, on big integers.
    return mostThatFits(Small, arena, c, p) catch |err| switch (err) {
        error.Overflow => mostThatFits(Wide, arena, c, p),
        else => |e| e,
    };
}

/// Each goal's rate at the scale `at` (of the goals as planned), as `fac plan`
/// takes it, when every one is above its rate at `floor`; else null.
/// Rounding each down keeps the set inside the piece the walk found, so
/// it fits: every extractor count stays, and every limit only shrinks.
fn typeables(comptime N: type, arena: Allocator, goals: []const resolve.ItemRate, at: N, floor: N) !?[]const Rational {
    const rates = try arena.alloc(Rational, goals.len);
    for (goals, rates) |goal, *rate| {
        const r = try N.of(arena, goal.per_minute);
        rate.* = try N.typeable(try r.mul(at), try r.mul(floor)) orelse return null;
    }
    return rates;
}

fn mostThatFits(comptime N: type, arena: Allocator, c: Catalog, p: Plan) !?[]const Rational {
    // The walk's unknown is the scale of the goals as planned: 1 is `p`.
    const zero = try N.of(arena, .zero);
    // No goal past `plan.max_rate`.
    var cap: ?N = null;
    for (p.goals) |goal| {
        const most = try (try N.of(arena, .int(plan_.max_rate))).div(try N.of(arena, goal.per_minute));
        if (cap == null or try most.order(cap.?) == .lt) cap = most;
    }
    // The supply limits: needed grows with the scale, available does not.
    var top: ?N = null;
    for (p.limits) |limit| {
        if (limit.kind != .supply) continue;
        const most = try (try N.of(arena, limit.available)).div(try N.of(arena, limit.needed));
        if (top == null or try most.order(top.?) == .lt) top = most;
    }
    const budget: ?Rational = for (p.limits) |limit| {
        if (limit.kind == .power) break limit.available;
    } else null;

    // Power: linear in the scale but for the extractors on nodes.
    var ladders: std.ArrayList(Ladder(N)) = .empty;
    var linear = try N.of(arena, p.power);
    for (p.extraction) |e| {
        if (e.site == .water) continue;
        linear = try linear.sub(try N.of(arena, e.power));
        var thresholds: std.ArrayList(N) = .empty;
        var capacity = Rational.zero;
        for (e.rungs) |rung| for (0..rung.count) |_| {
            capacity = try capacity.add(rung.per_minute);
            try thresholds.append(arena, try N.of(arena, capacity));
        };
        try ladders.append(arena, .{
            .per_rate = try N.of(arena, e.per_minute),
            .draw = try N.of(arena, c.machines[e.machine].power),
            .thresholds = thresholds.items,
        });
    }

    const limit_b = try N.of(arena, budget orelse return typeables(N, arena, p.goals, if (top) |t| try t.min(cap.?) else cap.?, zero));
    // No resource limits the scale: power alone, linear.
    const highest = top orelse {
        if (!linear.isPositive()) return typeables(N, arena, p.goals, cap.?, zero);
        return typeables(N, arena, p.goals, try (try limit_b.div(linear)).min(cap.?), zero);
    };

    // The scales where an extractor joins, below the supply's top: power is
    // linear through 0 between two of them.
    var breaks: std.ArrayList(N) = .empty;
    for (ladders.items) |ladder| {
        for (ladder.thresholds) |threshold| {
            const at = try threshold.div(ladder.per_rate);
            if (try at.order(highest) == .lt) try breaks.append(arena, at);
        }
    }
    try breaks.append(arena, highest);
    // Ordering big integers allocates; a failure ends the sort's meaning
    // and the walk.
    const Sorting = struct {
        failed: bool = false,
        fn less(sorting: *@This(), a: N, b: N) bool {
            const order = a.order(b) catch {
                sorting.failed = true;
                return false;
            };
            return order == .lt;
        }
    };
    var sorting: Sorting = .{};
    std.mem.sort(N, breaks.items, &sorting, Sorting.less);
    if (sorting.failed) return error.OutOfMemory;

    // From the top piece down, the first that holds a rate that fits.
    var index = breaks.items.len;
    while (index > 0) {
        index -= 1;
        const hi = breaks.items[index];
        const lo = if (index > 0) breaks.items[index - 1] else zero;
        if (!hi.isPositive() or try hi.order(lo) == .eq) continue;
        var power = try linear.mul(hi);
        for (ladders.items) |ladder| {
            const work = try ladder.work(arena, try ladder.per_rate.mul(hi));
            power = try power.add(try ladder.draw.mul(work));
        }
        // On (lo, hi], power is hi's power scaled: the most that fits is
        // where it meets the budget, or hi.
        const most = if (try power.order(limit_b) != .gt) hi else try (try hi.mul(limit_b)).div(power);
        if (try typeables(N, arena, p.goals, try most.min(cap.?), lo)) |found| return found;
    }
    return null;
}

/// `Rational`, as the walk's numbers: fast, and bounded by i64.
const Small = struct {
    r: Rational,

    fn of(_: Allocator, r: Rational) Rational.Error!Small {
        return .{ .r = r };
    }
    fn add(a: Small, b: Small) Rational.Error!Small {
        return .{ .r = try a.r.add(b.r) };
    }
    fn sub(a: Small, b: Small) Rational.Error!Small {
        return .{ .r = try a.r.sub(b.r) };
    }
    fn mul(a: Small, b: Small) Rational.Error!Small {
        return .{ .r = try a.r.mul(b.r) };
    }
    fn div(a: Small, b: Small) Rational.Error!Small {
        return .{ .r = try a.r.div(b.r) };
    }
    fn order(a: Small, b: Small) error{}!std.math.Order {
        return a.r.order(b.r);
    }
    fn isPositive(a: Small) bool {
        return a.r.isPositive();
    }
    fn min(a: Small, b: Small) error{}!Small {
        return if (a.r.order(b.r) == .gt) b else a;
    }
    fn typeable(value: Small, floor: Small) Rational.Error!?Rational {
        return typeableRate(value.r, floor.r);
    }
};

/// An exact rational on big integers, unreduced, for the rare walk whose
/// numbers pass i64. The denominator is positive.
const Wide = struct {
    num: Managed,
    den: Managed,

    const Managed = std.math.big.int.Managed;
    const WideError = Allocator.Error || error{DivisionByZero};

    fn of(arena: Allocator, r: Rational) Allocator.Error!Wide {
        return .{ .num = try .initSet(arena, r.num), .den = try .initSet(arena, r.den) };
    }
    fn product(a: Managed, b: Managed) Allocator.Error!Managed {
        var r: Managed = try .init(a.allocator);
        try r.mul(&a, &b);
        return r;
    }
    fn add(a: Wide, b: Wide) Allocator.Error!Wide {
        var num = try product(a.num, b.den);
        try num.add(&num, &(try product(b.num, a.den)));
        return .{ .num = num, .den = try product(a.den, b.den) };
    }
    fn sub(a: Wide, b: Wide) Allocator.Error!Wide {
        var num = try product(a.num, b.den);
        try num.sub(&num, &(try product(b.num, a.den)));
        return .{ .num = num, .den = try product(a.den, b.den) };
    }
    fn mul(a: Wide, b: Wide) Allocator.Error!Wide {
        return .{ .num = try product(a.num, b.num), .den = try product(a.den, b.den) };
    }
    fn div(a: Wide, b: Wide) WideError!Wide {
        if (b.num.eqlZero()) return error.DivisionByZero;
        var num = try product(a.num, b.den);
        var den = try product(a.den, b.num);
        if (!den.isPositive()) {
            num.negate();
            den.negate();
        }
        return .{ .num = num, .den = den };
    }
    fn order(a: Wide, b: Wide) Allocator.Error!std.math.Order {
        // Both denominators are positive, so cross products compare.
        return (try product(a.num, b.den)).order(try product(b.num, a.den));
    }
    fn isPositive(a: Wide) bool {
        return a.num.isPositive() and !a.num.eqlZero();
    }
    fn min(a: Wide, b: Wide) Allocator.Error!Wide {
        return if (try a.order(b) == .gt) b else a;
    }
    /// As `typeableRate`: `value` is at most `plan.max_rate`, so its
    /// 6-decimal floor fits i64.
    fn typeable(value: Wide, floor: Wide) WideError!?Rational {
        const allocator = value.num.allocator;
        var divisor: Managed = try .init(allocator);
        try divisor.gcd(&value.num, &value.den);
        var num: Managed = try .init(allocator);
        var den: Managed = try .init(allocator);
        var rest: Managed = try .init(allocator);
        try num.divFloor(&rest, &value.num, &divisor);
        try den.divFloor(&rest, &value.den, &divisor);
        const rate = if (den.toInt(i64)) |small_den| (if (small_den <= plan_.max_rate_den)
            Rational.init(num.toInt(i64) catch unreachable, small_den) catch unreachable
        else
            null) else |_| null;
        const typed = rate orelse rounded: {
            const scaled = try product(num, try .initSet(allocator, scale));
            var floored: Managed = try .init(allocator);
            try floored.divFloor(&rest, &scaled, &den);
            break :rounded Rational.init(floored.toInt(i64) catch unreachable, scale) catch unreachable;
        };
        if (!typed.isPositive()) return null;
        if (try (try of(allocator, typed)).order(floor) != .gt) return null;
        return typed;
    }
};

/// `value` as `fac plan` takes it, when that is above `floor`: exactly,
/// when its denominator is small enough, else rounded down to 6 decimals.
fn typeableRate(value: Rational, floor: Rational) Rational.Error!?Rational {
    const rate = if (value.den <= plan_.max_rate_den) value else try floorScaled(value);
    if (rate.order(floor) != .gt or !rate.isPositive()) return null;
    return rate;
}

/// `value` rounded down to 6 decimals.
pub fn floorScaled(value: Rational) Rational.Error!Rational {
    const scaled = @divFloor(@as(i128, value.num) * scale, value.den);
    return Rational.init(std.math.cast(i64, scaled) orelse return error.Overflow, scale);
}

/// `value` rounded up to 6 decimals.
pub fn ceilScaled(value: Rational) Rational.Error!Rational {
    const scaled = -@divFloor(-@as(i128, value.num) * scale, value.den);
    return Rational.init(std.math.cast(i64, scaled) orelse return error.Overflow, scale);
}

const testing = std.testing;
const F = plan_.Fixture;

fn fits(arena: Allocator, s: state.State, target: ItemIndex, rate: Rational) !bool {
    return (try F.planned(arena, s, target, rate)).fits();
}

/// One millionth: the step between two rates `fac plan` takes.
const tick: Rational = .{ .num = 1, .den = scale };

test "the most that fits: supply alone, power alone, both, and neither" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try F.world(a);
    // 250 m of the origin reaches 90 ore a minute: 90 ore at most.
    const near: state.State = .{ .origin = .{ .x = 0, .y = 0 }, .radius = 25000 };
    try testing.expectEqual(Rational.int(90), (try maxRate(a, w.c, try F.planned(a, near, F.ore, .int(100)))).?);
    // The same from any rate: the answer is the state's, not the plan's.
    try testing.expectEqual(Rational.int(90), (try maxRate(a, w.c, try F.planned(a, near, F.ore, try .init(1, 7)))).?);

    // Plates under 18 MW with no reach. A plate a minute takes 4/5 MW of
    // steps and 1 MW of pumped water, and 2 ore, which go on the pure node
    // (120 a minute, 5 MW) first: 1/12 MW. So power is 113/60 MW per plate
    // until the ore passes 120, at 60 plates, and 18 MW fits 1080/113.
    const budget: state.State = .{ .power = .int(18) };
    const most = (try maxRate(a, w.c, try F.planned(a, budget, F.plate, .int(10)))).?;
    try testing.expectEqual(try Rational.init(1080, 113), most);
    try testing.expect(try fits(a, budget, F.plate, most));
    try testing.expect(!try fits(a, budget, F.plate, try most.add(tick)));

    // No limit at all on water, or on a gift no recipe makes: the most fac
    // plans. A budget limits the Constructor that makes ornaments, 4 MW each.
    try testing.expectEqual(Rational.int(plan_.max_rate), (try maxRate(a, w.c, try F.planned(a, .{}, F.water, .one))).?);
    try testing.expectEqual(Rational.int(plan_.max_rate), (try maxRate(a, w.c, try F.planned(a, .{}, F.ornament, .one))).?);
    try testing.expectEqual(try Rational.init(5, 4), (try maxRate(a, w.c, try F.planned(a, .{ .power = .int(5) }, F.ornament, .one))).?);
    // Water under a budget: 20 MW a pump of 120 m3 a minute.
    try testing.expectEqual(Rational.int(30), (try maxRate(a, w.c, try F.planned(a, .{ .power = .int(5) }, F.water, .one))).?);

    // Nothing in reach: no rate fits. A budget of 0 fits no rate either.
    const none: state.State = .{ .origin = .{ .x = -500000, .y = 0 }, .radius = 100 };
    try testing.expectEqual(@as(?Rational, null), try maxRate(a, w.c, try F.planned(a, none, F.ore, .one)));
    try testing.expectEqual(@as(?Rational, null), try maxRate(a, w.c, try F.planned(a, .{ .power = .zero }, F.plate, .one)));
}

test "a machine above the tier: no rate fits, and the tier that unlocks every machine lifts it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try F.world(a);
    const at = struct {
        fn tier(t: u8) ?catalog.Unlock {
            return .{ .tier = t, .milestone = "M" };
        }
    };
    // Smelter, Constructor, Miner, Miner Mk2, Pump, Well.
    w.c.unlocks = &.{ at.tier(0), at.tier(4), at.tier(0), at.tier(4), at.tier(3), at.tier(8) };
    // Plates take the Constructor (tier 4) and the Pump (tier 3): at tier
    // 2 both bind, so tier 4 is the suggestion, under a budget too.
    const s: state.State = .{ .tier = 2, .power = .int(18) };
    const p = try plan_.plan(a, w.c, w.d, F.map, s, F.plate, .int(10));
    try testing.expectEqual(@as(?Rational, null), try maxRate(a, w.c, p));
    const lift = try suggest(a, w.c, w.d, F.map, s, p);
    try testing.expectEqual(@as(?u8, 4), lift.tier);
    try testing.expectEqual(@as(?[]const Rational, null), lift.max_rates);
    try testing.expectEqual(try Rational.init(1080, 113), lift.max_rates_at_tier.?[0]);
    // At tier 4 the budget alone limits the rate, as without a tier.
    var lifted = s;
    lifted.tier = lift.tier;
    const at_tier = try plan_.plan(a, w.c, w.d, F.map, lifted, F.plate, .int(10));
    const after = try suggest(a, w.c, w.d, F.map, lifted, at_tier);
    try testing.expectEqual(@as(?u8, null), after.tier);
    try testing.expectEqual(@as(?[]const Rational, null), after.max_rates_at_tier);
    try testing.expectEqual(try Rational.init(1080, 113), (try maxRate(a, w.c, at_tier)).?);

    // Below the tier with nothing in reach either: no rate fits at the
    // suggested tier, and the suggestion says so.
    const none: state.State = .{ .tier = 2, .origin = .{ .x = -500000, .y = 0 }, .radius = 100 };
    const short = try suggest(a, w.c, w.d, F.map, none, try plan_.plan(a, w.c, w.d, F.map, none, F.plate, .int(10)));
    try testing.expectEqual(@as(?u8, 4), short.tier);
    try testing.expectEqual(@as(?[]const Rational, null), short.max_rates_at_tier);

    // Two goals: Ingots alone need only tier 0 machines, Plates the
    // Constructor and the Pump. Together they bind at tier 2 as Plates
    // alone do, and the most of both at tier 4 is the most once the
    // state has it, in the same ratio.
    const goals = [_]resolve.ItemRate{ .{ .item = F.ingot, .per_minute = .int(30) }, .{ .item = F.plate, .per_minute = .int(10) } };
    try testing.expect((try plan_.plan(a, w.c, w.d, F.map, s, F.ingot, .int(30))).fits());
    const both = try plan_.planGoals(a, w.c, w.d, F.map, s, &goals);
    try testing.expect(!both.fits());
    try testing.expectEqual(@as(?[]const Rational, null), try maxRates(a, w.c, both));
    const together = try suggest(a, w.c, w.d, F.map, s, both);
    try testing.expectEqual(@as(?u8, 4), together.tier);
    const at_four = try plan_.planGoals(a, w.c, w.d, F.map, lifted, &goals);
    const most = (try maxRates(a, w.c, at_four)).?;
    const most_at_tier = together.max_rates_at_tier.?;
    try testing.expectEqual(@as(usize, 2), most_at_tier.len);
    for (most, most_at_tier) |want, got| try testing.expectEqual(want, got);
    try testing.expectEqual(try most_at_tier[0].mul(.int(10)), try most_at_tier[1].mul(.int(30)));
}

test "the most that fits when power drops as a rich node joins a poor claimed one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try F.world(a);
    // No reach, the impure node claimed: it goes first. Up to 30 ore a
    // minute one miner works it, 5 MW at 30. Past 30 the pure node joins
    // and both run at r / 150: 31 ore draws 2 * 31 / 150 * 5 = 2.07 MW.
    // So under a 4 MW budget, 24 ore fits (4 MW), 25 to 30 do not, and
    // above 30 the rates up to 60 fit again (two miners at 60/150: 4 MW).
    const s: state.State = .{ .claimed = &.{0}, .power = .int(4) };
    try testing.expect(try fits(a, s, F.ore, .int(24)));
    try testing.expect(!try fits(a, s, F.ore, .int(27)));
    try testing.expect(try fits(a, s, F.ore, .int(31)));
    try testing.expectEqual(Rational.int(60), (try maxRate(a, w.c, try F.planned(a, s, F.ore, .int(27)))).?);
    try testing.expect(!try fits(a, s, F.ore, try Rational.int(60).add(tick)));
}

test "the radius and the claims that put enough ore in reach" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try F.world(a);
    // 100 ore within 150 m: only the impure node (30) is in reach. The
    // normal one at 200 m gives 90; the pure one at 1000 m covers it.
    const s: state.State = .{ .origin = .{ .x = 0, .y = 0 }, .radius = 15000, .power = .int(4) };
    const p = try F.planned(a, s, F.ore, .int(100));
    const lift = try suggest(a, w.c, w.d, F.map, s, p);
    try testing.expectEqual(@as(usize, 1), lift.supply.len);
    const ore = lift.supply[0];
    try testing.expectEqual(Rational.int(30), ore.available);
    try testing.expectEqual(Rational.int(210), ore.map_per_minute);
    try testing.expectEqual(@as(?u32, 100000), ore.radius);
    try testing.expectEqual(@as(?u32, 100000), lift.radius);
    // Claiming the pure node alone covers it: fewest first.
    try testing.expectEqual(@as(usize, 1), ore.claim.len);
    try testing.expectEqualStrings("C", F.map.nodes[ore.claim[0].node].id);
    // With 1000 m the pure node covers it, one miner at 100/120: 25/6 MW,
    // past the 4 MW budget.
    try testing.expectEqual(try ceilScaled(try Rational.init(25, 6)), lift.power.?);
    // In reach now, the impure node at 5 MW for 30 ore: 4 MW gives 24.
    try testing.expectEqual(Rational.int(24), lift.max_rates.?[0]);

    // 80 ore: one node covers the 50 short, the normal one nearer than the
    // pure one, so it is the one to claim.
    const some = try suggest(a, w.c, w.d, F.map, s, try F.planned(a, s, F.ore, .int(80)));
    try testing.expectEqual(@as(usize, 1), some.supply[0].claim.len);
    try testing.expectEqualStrings("B", F.map.nodes[some.supply[0].claim[0].node].id);
    try testing.expectEqual(@as(?u32, 20000), some.radius);

    // 300 ore: more than the whole map gives.
    const huge = try suggest(a, w.c, w.d, F.map, s, try F.planned(a, s, F.ore, .int(300)));
    try testing.expectEqual(@as(?u32, null), huge.supply[0].radius);
    try testing.expectEqual(@as(usize, 0), huge.supply[0].claim.len);
    try testing.expectEqual(@as(?u32, null), huge.radius);

    // 25 km west of the nodes, past the widest radius: no radius covers
    // the ore, but claiming the pure node does.
    const far: state.State = .{ .origin = .{ .x = -2_500_000, .y = 0 }, .radius = 10000 };
    const away = try suggest(a, w.c, w.d, F.map, far, try F.planned(a, far, F.ore, .int(100)));
    try testing.expectEqual(@as(?u32, null), away.supply[0].radius);
    try testing.expectEqual(@as(?u32, null), away.radius);
    try testing.expectEqual(@as(usize, 1), away.supply[0].claim.len);
    try testing.expectEqualStrings("C", F.map.nodes[away.supply[0].claim[0].node].id);

    // A plan that fits suggests nothing but how far it goes.
    const easy = try suggest(a, w.c, w.d, F.map, s, try F.planned(a, s, F.ore, .int(10)));
    try testing.expectEqual(@as(usize, 0), easy.supply.len);
    try testing.expectEqual(@as(?u32, null), easy.radius);
    try testing.expectEqual(@as(?Rational, null), easy.power);
}

test "a radius or claims whose plan passes i64 go unsuggested, and the power is the plan's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A Miner with a cycle's yield and a draw of large primes. Within
    // 150 m the impure node runs at 100%, and the plan's numbers stay in
    // i64. At 200 m the normal node joins and both share a clock, whose
    // power, the draw times that clock, passes i64.
    var machines = F.machines;
    machines[2].kind.extractor.per_cycle = try .init(999_959, 999_999_937);
    machines[2].power = .int(999_983);
    const c: Catalog = try .init(a, &F.items, &F.recipes, &machines);
    var diagnostic: resolve.Defaults.Diagnostic = .{};
    const d = try resolve.Defaults.init(a, c, &diagnostic);
    const s: state.State = .{ .origin = .{ .x = 0, .y = 0 }, .radius = 15000, .power = .int(4) };
    const rate = try Rational.init(37_286, 999_979);
    const p = try plan_.plan(a, c, d, F.map, s, F.ore, rate);
    try testing.expect(!p.fits());
    var wider = s;
    wider.radius = 20000;
    try testing.expectError(error.Overflow, plan_.plan(a, c, d, F.map, wider, F.ore, rate));

    // Claiming the normal node instead puts the same two nodes in the plan.
    var claiming = s;
    claiming.claimed = &.{1}; // B
    try testing.expectEqualStrings("B", F.map.nodes[1].id);
    try testing.expectError(error.Overflow, plan_.plan(a, c, d, F.map, claiming, F.ore, rate));

    const lift = try suggest(a, c, d, F.map, s, p);
    // The ore still says 200 m covers it: a fact of the map. But fac
    // cannot plan at 200 m, so the plan's radius goes unsuggested, and
    // the power is the plan's, one Miner at 100%. Nor can it plan with the
    // normal node claimed, so no claim is suggested either.
    try testing.expectEqual(@as(usize, 1), lift.supply.len);
    try testing.expectEqual(@as(?u32, 20000), lift.supply[0].radius);
    try testing.expectEqual(@as(usize, 0), lift.supply[0].claim.len);
    try testing.expectEqual(@as(?u32, null), lift.radius);
    try testing.expectEqual(Rational.int(999_983), p.power);
    try testing.expectEqual(try ceilScaled(p.power), lift.power.?);
    // The most that fits is answered all the same: 4 MW runs the one
    // Miner in reach for about 0.00000012 ore a minute, below the least
    // rate fac plans, so none.
    try testing.expectEqual(@as(?[]const Rational, null), lift.max_rates);
    try testing.expect(!(try plan_.plan(a, c, d, F.map, s, F.ore, tick)).fits());

    // With no budget, the radius is checked all the same.
    var unbudgeted = s;
    unbudgeted.power = null;
    const free = try suggest(a, c, d, F.map, unbudgeted, try plan_.plan(a, c, d, F.map, unbudgeted, F.ore, rate));
    try testing.expectEqual(@as(?u32, 20000), free.supply[0].radius);
    try testing.expectEqual(@as(?u32, null), free.radius);
    try testing.expectEqual(@as(?Rational, null), free.power);
}

test "ceil and floor to 6 decimals" {
    try testing.expectEqual(try Rational.init(333334, scale), try ceilScaled(try .init(1, 3)));
    try testing.expectEqual(try Rational.init(333333, scale), try floorScaled(try .init(1, 3)));
    try testing.expectEqual(Rational.int(2), try ceilScaled(.int(2)));
    try testing.expectEqual(Rational.int(2), try floorScaled(.int(2)));
}

/// A random state over the fixture's map: a budget, a reach, claims.
fn randomState(arena: Allocator, random: std.Random) !state.State {
    var s: state.State = .{};
    if (random.boolean()) s.power = try Rational.init(random.intRangeAtMost(i64, 0, 4000), random.intRangeAtMost(i64, 1, 100));
    if (random.boolean()) {
        s.origin = .{ .x = random.intRangeAtMost(i32, -50000, 150000), .y = random.intRangeAtMost(i32, -20000, 20000) };
        s.radius = random.uintAtMost(u32, 120000);
        // Half the reaches run along a line, so every property here holds
        // of a line as of a circle.
        if (random.boolean()) s.toward = .{ .x = random.intRangeAtMost(i32, -50000, 150000), .y = random.intRangeAtMost(i32, -20000, 20000) };
    }
    var claimed: std.ArrayList(state.NodeIndex) = .empty;
    for (0..F.map.nodes.len) |index| {
        if (random.uintLessThan(u8, 4) == 0) try claimed.append(arena, @intCast(index));
    }
    s.claimed = claimed.items;
    return s;
}

test "property: the most that fits fits, one tick more binds, and no larger rate fits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x57E9_0007);
    const random = prng.random();
    var bounded: usize = 0;
    var none: usize = 0;
    for (0..1500) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const w = try F.world(a);
        const s = try randomState(a, random);
        const target = random.uintLessThan(ItemIndex, F.items.len);
        const rate = try Rational.init(random.intRangeAtMost(i64, 1, 3000), random.intRangeAtMost(i64, 1, 60));
        const p = try F.planned(a, s, target, rate);
        const most = try maxRate(a, w.c, p);
        // The walk on big integers, for plans past i64, agrees.
        try testing.expectEqual(most, if (try mostThatFits(Wide, a, w.c, p)) |rates| rates[0] else null);
        // Planned from another rate, the answer is the same.
        try testing.expectEqual(most, try maxRate(a, w.c, try F.planned(a, s, target, try rate.mul(.int(3)))));
        if (most) |m| {
            try testing.expect(try fits(a, s, target, m));
            if (m.order(.int(plan_.max_rate)) == .lt) {
                try testing.expect(!try fits(a, s, target, try m.add(tick)));
                bounded += 1;
            }
            // A larger rate of 6 decimals that fac plans never fits.
            const larger = try m.add(try Rational.init(random.intRangeAtMost(i64, 1, 1 << 24), scale));
            if (larger.order(.int(plan_.max_rate)) != .gt) try testing.expect(!try fits(a, s, target, larger));
        }
        // A rate the most does not hold exactly is rounded down: then it
        // has 6 decimals.
        if (most) |m| try testing.expect(m.den <= plan_.max_rate_den);
        // Any rate of 6 decimals that fits is at most the most.
        const probe = try Rational.init(random.intRangeAtMost(i64, 1, 400 * scale), scale);
        if (try fits(a, s, target, probe)) try testing.expect(most != null and probe.order(most.?) != .gt);
        if (most == null) none += 1;
    }
    // The cases hold limits that bind, and some that fit no rate.
    try testing.expect(bounded > 500 and none > 20);
}

test "property: the most of several goals fits together, keeps their ratio, and no larger set fits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x57E9_000A);
    const random = prng.random();
    var bounded: usize = 0;
    var none: usize = 0;
    for (0..1500) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const w = try F.world(a);
        const s = try randomState(a, random);
        // Two or three goals at whole rates, so a scale of 6 decimals
        // gives each a rate of 6 decimals.
        var goals: [3]resolve.ItemRate = undefined;
        const n = random.intRangeAtMost(usize, 2, goals.len);
        for (goals[0..n]) |*goal| goal.* = .{
            .item = random.uintLessThan(ItemIndex, F.items.len),
            .per_minute = .int(random.intRangeAtMost(i64, 1, 300)),
        };
        const p = try F.plannedGoals(a, s, goals[0..n]);
        const most = try maxRates(a, w.c, p);
        // The walk on big integers agrees.
        try testing.expectEqualDeep(most, try mostThatFits(Wide, a, w.c, p));
        // Planned at three times the rates, the answer is the same.
        var tripled: [3]resolve.ItemRate = undefined;
        for (goals[0..n], tripled[0..n]) |goal, *more| more.* = .{ .item = goal.item, .per_minute = try goal.per_minute.mul(.int(3)) };
        try testing.expectEqualDeep(most, try maxRates(a, w.c, try F.plannedGoals(a, s, tripled[0..n])));
        if (most) |rates| {
            var at: [3]resolve.ItemRate = undefined;
            for (goals[0..n], rates, at[0..n]) |goal, rate, *set| {
                try testing.expect(rate.isPositive() and rate.order(.int(plan_.max_rate)) != .gt);
                set.* = .{ .item = goal.item, .per_minute = rate };
            }
            try testing.expect((try F.plannedGoals(a, s, at[0..n])).fits());
            // Each rate is the goal's at one scale, rounded down by less
            // than a tick: the ratio holds.
            for (goals[1..n], rates[1..n]) |goal, rate| {
                const along = try (try rates[0].div(goals[0].per_minute)).mul(goal.per_minute);
                try testing.expect((try along.sub(rate)).order(tick) == .lt);
                try testing.expect((try rate.sub(along)).order(try (try tick.mul(goal.per_minute)).div(goals[0].per_minute)) == .lt);
            }
            if (rates[0].order(.int(plan_.max_rate)) == .lt) bounded += 1;
        } else none += 1;
        // The goals at a scale of 6 decimals, each a rate fac plans, fit
        // only at or below the most.
        const probe = try Rational.init(random.intRangeAtMost(i64, 1, 3 * scale), scale);
        var set: [3]resolve.ItemRate = undefined;
        for (goals[0..n], set[0..n]) |goal, *at| at.* = .{ .item = goal.item, .per_minute = try goal.per_minute.mul(probe) };
        if ((try F.plannedGoals(a, s, set[0..n])).fits()) {
            try testing.expect(most != null);
            for (set[0..n], most.?) |at, rate| try testing.expect(at.per_minute.order(rate) != .gt);
        }
    }
    try testing.expect(bounded > 500 and none > 20);
}

test "property: a ladder's work is the plan's own extractor work at any demand" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x57E9_0008);
    const random = prng.random();
    for (0..1500) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const s = try randomState(a, random);
        const target: ItemIndex = if (random.boolean()) F.ore else F.gas;
        const p = try F.planned(a, s, target, try Rational.init(random.intRangeAtMost(i64, 1, 3000), random.intRangeAtMost(i64, 1, 12)));
        const e = p.extraction[0];
        var small: std.ArrayList(Small) = .empty;
        var wide: std.ArrayList(Wide) = .empty;
        var capacity = Rational.zero;
        for (e.rungs) |rung| for (0..rung.count) |_| {
            capacity = try capacity.add(rung.per_minute);
            try small.append(a, .{ .r = capacity });
            try wide.append(a, try .of(a, capacity));
        };
        // In i64 and on big integers alike.
        const in_i64: Ladder(Small) = .{ .per_rate = .{ .r = .one }, .draw = .{ .r = .one }, .thresholds = small.items };
        try testing.expectEqual(e.exact, (try in_i64.work(a, .{ .r = e.per_minute })).r);
        const one: Wide = try .of(a, .one);
        const in_big: Ladder(Wide) = .{ .per_rate = one, .draw = one, .thresholds = wide.items };
        const work = try in_big.work(a, try .of(a, e.per_minute));
        try testing.expectEqual(std.math.Order.eq, try work.order(try .of(a, e.exact)));
    }
}

test "property: a plan's power under another reach is the power of the plan made there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x57E9_000A);
    const random = prng.random();
    for (0..1500) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const w = try F.world(a);
        const s = try randomState(a, random);
        const target = random.uintLessThan(ItemIndex, F.items.len);
        const rate = try Rational.init(random.intRangeAtMost(i64, 1, 300), random.intRangeAtMost(i64, 1, 6));
        const p = try F.planned(a, s, target, rate);
        // Another reach and other claims: suggestions only add nodes, but
        // any state plans the same way.
        const other = try randomState(a, random);
        var there = s;
        there.origin = other.origin;
        there.radius = other.radius;
        there.toward = other.toward;
        there.claimed = other.claimed;
        const planned = try F.planned(a, there, target, rate);
        try testing.expectEqual(planned.power, try plan_.powerUnder(a, w.c, w.d, F.map, there, p));
    }
}

test "property: the suggested radius and power make the plan fit, and a centimeter less does not" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x57E9_0009);
    const random = prng.random();
    var lifted: usize = 0;
    for (0..1500) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const w = try F.world(a);
        var s = try randomState(a, random);
        if (s.origin == null) {
            s.origin = .{ .x = random.intRangeAtMost(i32, -50000, 150000), .y = 0 };
            s.radius = random.uintAtMost(u32, 120000);
        }
        const target = random.uintLessThan(ItemIndex, F.items.len);
        const rate = try Rational.init(random.intRangeAtMost(i64, 1, 300), random.intRangeAtMost(i64, 1, 6));
        const p = try F.planned(a, s, target, rate);
        const lift = try suggest(a, w.c, w.d, F.map, s, p);
        for (lift.supply) |supply| {
            const r = supply.radius orelse continue;
            // That resource fits at r, and binds a centimeter closer.
            var at = s;
            at.radius = r;
            try testing.expect(supplyFits(try F.planned(a, at, target, rate), supply.resource));
            at.radius = r - 1;
            try testing.expect(!supplyFits(try F.planned(a, at, target, rate), supply.resource));
            // Claiming the suggested nodes instead covers it too.
            var claims: std.ArrayList(state.NodeIndex) = .empty;
            try claims.appendSlice(a, s.claimed);
            for (supply.claim) |node| try claims.append(a, node.node);
            std.mem.sort(state.NodeIndex, claims.items, {}, std.sort.asc(state.NodeIndex));
            var claimed = s;
            claimed.claimed = claims.items;
            try testing.expect(supplyFits(try F.planned(a, claimed, target, rate), supply.resource));
        }
        const can_lift = for (lift.supply) |supply| {
            if (supply.radius == null) break false;
        } else true;
        if (!can_lift) continue;
        var all = s;
        if (lift.radius) |r| all.radius = r;
        if (lift.power) |mw| all.power = mw;
        try testing.expect(try fits(a, all, target, rate));
        if (!p.fits()) lifted += 1;
    }
    // Enough of the cases lift a plan that did not fit.
    try testing.expect(lifted > 100);
}

fn supplyFits(p: Plan, resource: ItemIndex) bool {
    for (p.limits) |limit| {
        if (limit.kind == .supply and limit.resource.? == resource) return !limit.binding();
    }
    return true;
}
