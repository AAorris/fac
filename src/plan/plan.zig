//! The plan (ROADMAP.md step 6): what it takes to make one item at a rate,
//! or several items at once, each at its own rate, under the player's
//! state, with default recipes, whole machines, the nodes it extracts
//! from, belts and pipes, and every limit the state sets, checked exactly.
//! Several goals are one plan: what two goals both need is made once, from
//! one extraction, under one set of limits.
//!
//! It builds on `resolve`, which balances the default chain with exact
//! machine counts, and adds what a player builds:
//!
//! - **Whole machines at one clock.** A step that needs 2.4 machines gets 3,
//!   all at 80%: the fewest whole machines, sharing one clock (`Whole`).
//! - **Power, as an upper bound.** A step's power is its exact machine
//!   count times the machine's draw at 100% (a variable-power recipe's
//!   average). The game's power curve makes an underclocked machine draw
//!   less than its share of that, but the curve is not rational and
//!   belongs to step 9, so fac reports the bound and never less.
//! - **Extraction on real nodes.** Each raw resource has one extractor: the
//!   slowest that works it (Miner Mk.1, say), the first one the game
//!   unlocks, whatever the tier. Water comes from Water Extractors, whose
//!   supply nothing limits. Other resources come from nodes, or for Nitrogen Gas
//!   well satellites. With an origin and a radius, the nodes in reach are
//!   those within the radius and those the player claimed, wherever they
//!   are; extractors go on the richest first, then claimed, then nearest,
//!   so the plan needs the fewest. Without both, claimed nodes are used
//!   first and the rest of the need is counted on the map's other nodes,
//!   richest first and by purity only, checked against the whole map.
//! - **Limits.** Power against the budget, each resource against what
//!   its nodes give at 100%, and with a tier in the state, each machine the
//!   plan builds against the tier whose milestone unlocks it
//!   (`catalog.machine_unlocks`). A limit binds when the plan needs more
//!   than it allows. Recipes are not checked against the tier: what a
//!   tier unlocks beyond machines is step 4. Lines already built are not
//!   checked: they stand.
//! - **What is built is spent.** Lines the state records as built keep
//!   their power and their nodes: the power limit is the budget less what
//!   they draw, and no extractor goes on a node one stands on. Their
//!   outputs feed what the player built them for, so a plan never counts
//!   them as supply: it makes everything it needs anew, unless the player
//!   frees some of a line's output for other goals (`state.Free`). Then a
//!   plan of other goals takes what it needs of that first, never more
//!   than is freed or than the line makes, and plans only the rest.
//! - **Belts and pipes.** Every edge of the flow gets the slowest belt or
//!   pipe that carries it in one line, up to the player's fastest; past
//!   that, as many lines of their fastest as it takes. That is a note for
//!   the player, never a binding limit.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;
const catalog = @import("../catalog/catalog.zig");
const resolve = @import("../resolve/resolve.zig");
const state = @import("../state/state.zig");

const Catalog = catalog.Catalog;
const ItemIndex = catalog.ItemIndex;
const RecipeIndex = catalog.RecipeIndex;
const MachineIndex = catalog.MachineIndex;
const ItemRate = resolve.ItemRate;

pub const Error = Rational.Error || Allocator.Error;

/// What it takes to put an item in the AWESOME Sink, which takes items
/// off a belt and refuses those it gives no points: fluids and gases never
/// reach it, and an item worth no points clogs it.
pub const Sink = union(enum) {
    /// Sinks as is, for these points an item.
    points: u32,
    /// Not as is, but this recipe makes from it only items that sink: the
    /// first of those with the fewest inputs, standard recipes before
    /// alternates, by name.
    process: catalog.RecipeIndex,
    /// Nothing fac knows turns it into an item that sinks in one step.
    cannot,
};

pub fn sinkOf(c: Catalog, d: resolve.Defaults, item: ItemIndex) Sink {
    const it = c.items[item];
    if (!it.form.isFluid()) if (it.sink_points) |points| if (points > 0) return .{ .points = points };
    var best: ?catalog.RecipeIndex = null;
    for (c.consumers[item]) |index| {
        const recipe = c.recipes[index];
        if (d.roles[index] == .event) continue;
        const sinks = for (recipe.outputs) |output| {
            const made = c.items[output.item];
            if (made.form.isFluid() or (made.sink_points orelse 0) == 0) break false;
        } else recipe.outputs.len > 0;
        if (!sinks) continue;
        if (best) |b| {
            const other = c.recipes[b];
            const before = if (recipe.alternate != other.alternate)
                !recipe.alternate
            else if (recipe.inputs.len != other.inputs.len)
                recipe.inputs.len < other.inputs.len
            else
                std.mem.order(u8, recipe.name, other.name) == .lt;
            if (!before) continue;
        }
        best = index;
    }
    return if (best) |b| .{ .process = b } else .cannot;
}

/// A plan laid out as a floor plan (ROADMAP.md step 9): `floor_plan.zig`.
pub const floor_plan = @import("floor_plan.zig");
/// A plan split into a main floor and local floors: `floor_split.zig`.
pub const floor_split = @import("floor_split.zig");

/// A factory's transport line (`--toward`): `transport.zig`.
pub const transport = @import("transport.zig");
pub const scout = @import("scout.zig");
const suggestions = @import("suggest.zig");
/// What makes a plan fit (ROADMAP.md step 7): `suggest.zig`.
pub const Suggestions = suggestions.Suggestions;
pub const suggest = suggestions.suggest;
pub const maxRate = suggestions.maxRate;
pub const maxRates = suggestions.maxRates;
/// A value rounded up to 6 decimals, as a figure that must not read low.
pub const ceilScaled = suggestions.ceilScaled;
/// A value rounded down to 6 decimals, as a figure that must not read high.
pub const floorScaled = suggestions.floorScaled;

/// The largest rate a plan takes, per minute: far beyond any factory.
pub const max_rate = state.max_rate;
/// The largest denominator a rate may have once reduced, so the exact
/// arithmetic of a whole chain stays far from overflow.
pub const max_rate_den = state.max_rate_den;

/// What a rate must look like, to finish "... is not <expected_rate>".
pub const expected_rate = std.fmt.comptimePrint(
    "a rate per minute after the item, such as 1, 2.5, or 10/3, above 0 and at most {d}, or max",
    .{max_rate},
);

/// Reads a rate per minute as typed: a decimal (`2.5`) or a fraction of
/// two decimals (`10/3`). Null unless it is above 0 and at most `max_rate`.
pub const parseRate = state.parseRate;

/// Whole machines sharing one clock speed: 2.4 machines' work is 3 at 80%.
pub const Whole = struct {
    /// The fewest machines that do the work at 100% clock or less.
    count: u64,
    /// The clock they share, as a fraction: in (0, 1], or 0 with no
    /// machines.
    clock: Rational,

    /// The whole machines for `exact` machines' work at 100%, which must
    /// not be negative.
    pub fn of(exact: Rational) Rational.Error!Whole {
        const count = exact.ceil();
        if (count <= 0) return .{ .count = 0, .clock = .zero };
        return .{ .count = @intCast(count), .clock = try exact.div(.int(count)) };
    }
};

pub const Carrier = enum { belt, pipe };

/// How an edge's flow is carried: `count` lines of a belt or pipe Mk.
pub const Line = struct {
    carrier: Carrier,
    mk: u8,
    count: u64,

    /// The slowest Mk up to `cap` (the player's fastest, or the game's
    /// when null) that carries `per_minute` of an item of `form` in one
    /// line; past `cap`, the lines of `cap` it takes.
    pub fn of(form: catalog.Form, per_minute: Rational, cap: ?u8) Rational.Error!Line {
        const carrier: Carrier = if (form.isFluid()) .pipe else .belt;
        const speeds: []const i64 = if (carrier == .pipe) &catalog.pipe_per_minute else &catalog.belt_per_minute;
        const top: usize = if (cap) |mk| std.math.clamp(mk, 1, speeds.len) else speeds.len;
        for (speeds[0..top], 1..) |speed, mk| {
            if (per_minute.order(.int(speed)) != .gt) return .{ .carrier = carrier, .mk = @intCast(mk), .count = 1 };
        }
        const lines = (try per_minute.div(.int(speeds[top - 1]))).ceil();
        return .{ .carrier = carrier, .mk = @intCast(top), .count = @intCast(lines) };
    }
};

/// One default recipe running in the plan.
pub const Step = struct {
    recipe: RecipeIndex,
    /// Machines at 100% clock, exactly.
    exact: Rational,
    whole: Whole,
    /// MW, at most: `exact` machines at 100% clock.
    power: Rational,
    /// The items this recipe is the default for, in item order.
    makes: []const ItemIndex,
    /// Alternates the player unlocked that also make one of `makes`, in
    /// recipe order. The plan does not use them (that is step 8).
    alternates: []const RecipeIndex,
};

/// What limits a resource's extraction.
pub const Scope = enum {
    /// Water Extractors stand on any water.
    unlimited,
    /// No reach is set: the whole map's nodes.
    map,
    /// The nodes within the radius of the origin, and the claimed ones.
    reach,
};

/// A node an extractor stands on.
pub const UsedNode = struct {
    node: state.NodeIndex,
    claimed: bool,
    /// Horizontal, from the origin, in cm²; null without an origin.
    distance_squared: ?u128,
    /// From the factory's reach, its line when the state sets a toward,
    /// else its origin (`reachDistance`); null without an origin.
    reach_distance: ?catalog.Position.Squared = null,
    /// What the extractor yields here at 100% clock.
    per_minute: Rational,
};

/// How one raw resource is extracted.
pub const Extraction = struct {
    resource: ItemIndex,
    per_minute: Rational,
    machine: MachineIndex,
    site: catalog.Site,
    /// The nodes or satellites extractors stand on, in the order picked.
    /// Empty on water.
    nodes: []const UsedNode,
    /// Without a reach, extractors counted on the map's other nodes, by
    /// purity, after `nodes`: the richest first, and never more than the
    /// map has. fac knows no position to pick them by, so the player does.
    assumed: catalog.PurityCounts,
    /// Every extractor the scope allows, in the order the plan takes them:
    /// with a reach, the nodes in it (richest first, then claimed, then
    /// nearest); without one, the claimed nodes so ordered, then the map's
    /// other nodes by purity, richest first. The plan takes the fewest from
    /// the front that cover the demand (`take`). Empty on water.
    rungs: []const Rung,
    /// The extractors' work in machines at 100% clock.
    exact: Rational,
    /// On nodes, `count` is one extractor per node, and every one runs at
    /// the shared clock, whatever its purity.
    whole: Whole,
    /// MW, at most.
    power: Rational,
    scope: Scope,
    /// What the scope gives at 100% clock; null when unlimited.
    available: ?Rational,
    /// With `--pass` (`resolve.Defaults.passes`): what the extractors make
    /// at 100% clock beyond `per_minute`, passing through the factory.
    passed: Rational = .zero,
};

/// Extractors that each yield `per_minute` at 100% clock: one node, or
/// `count` nodes of one purity.
pub const Rung = struct {
    per_minute: Rational,
    count: u32,
};

/// Takes extractors from the front of `rungs`, whole rungs and then part
/// of one, until they cover `demand` at 100% clock, and returns what they
/// yield then: all the rungs give when that is less than `demand`.
/// `taken[i]` is how many it took of `rungs[i]`; the rest are 0. So the
/// plan uses the fewest extractors, in the rungs' order.
pub fn take(rungs: []const Rung, demand: Rational, taken: []u32) Rational.Error!Rational {
    std.debug.assert(rungs.len == taken.len);
    @memset(taken, 0);
    var capacity = Rational.zero;
    for (rungs, taken) |rung, *n| {
        if (capacity.order(demand) != .lt) break;
        const wanted = (try (try demand.sub(capacity)).div(rung.per_minute)).ceil();
        n.* = @intCast(@min(wanted, rung.count));
        capacity = try capacity.add(try rung.per_minute.mul(.int(n.*)));
    }
    return capacity;
}

pub const Limit = struct {
    kind: enum { power, supply, tier },
    /// For supply: the resource, and whether the reach or the map limits it.
    resource: ?ItemIndex = null,
    scope: ?Scope = null,
    /// For tier: the machine, built by a step or extracting.
    machine: ?MachineIndex = null,
    /// In MW for power, per minute for supply; for tier, the tier that
    /// unlocks the machine, and the state's tier.
    needed: Rational,
    available: Rational,

    pub fn binding(limit: Limit) bool {
        return limit.needed.order(limit.available) == .gt;
    }
};

pub const Plan = struct {
    /// What the plan makes, each item at its rate, in the order asked; at
    /// least one. An item may be named twice: its rates add up.
    goals: []const ItemRate,
    resolution: resolve.Resolution,
    /// In resolution order: a step comes before the steps that feed it.
    steps: []const Step,
    /// By resource index.
    extraction: []const Extraction,
    /// Items no recipe fac knows makes, and items the factory imports
    /// (`--import`), by item index.
    taken_in: []const ItemRate,
    /// MW, at most: every step and extractor.
    power: Rational,
    /// Every limit the state sets, binding or not: power first, then
    /// supply by resource index, then tier by machine index.
    limits: []const Limit,
    /// The player's fastest belt and pipe, when the state says.
    belt: ?u8,
    pipe: ?u8,
    /// What parts of this factory already built make for it, net of what
    /// their steps use, by item index: the plan makes only the rest.
    supply: []const ItemRate = &.{},
    /// The built lines of this factory, as indexes into the state's
    /// `built`, in log order: those whose goals are the plan's.
    built: []const u32 = &.{},
    /// What other factories' built lines free for this plan to take
    /// (`Factory.feeds`), whether it takes it or not.
    feeds: []const Feed = &.{},
    /// What the plan takes of `feeds`: at most what each offers, and only
    /// what it uses, each positive, in the order of `feeds`.
    fed: []const Feed = &.{},

    pub fn fits(p: Plan) bool {
        for (p.limits) |limit| if (limit.binding()) return false;
        return true;
    }
};

/// Plans `per_minute` of `target` under the state `s`: `planGoals` with
/// one goal.
pub fn plan(
    arena: Allocator,
    c: Catalog,
    d: resolve.Defaults,
    map: catalog.Map,
    s: state.State,
    target: ItemIndex,
    per_minute: Rational,
) (Error || error{NotPositive})!Plan {
    const goals = try arena.dupe(ItemRate, &.{.{ .item = target, .per_minute = per_minute }});
    return planGoals(arena, c, d, map, s, goals);
}

/// The most of `target` per minute that fits the state `s`, as `fac plan`
/// takes a rate: `maxRate` of the plan of 1 a minute, which scales it.
/// A plan that takes what built lines free (`Plan.fed`) does not scale,
/// as the freed output stays the same at any rate: then the most that
/// fits is found by planning again, the rates in millionths halved
/// apart, since a higher rate never needs less. Null when none fits.
pub fn mostOf(
    arena: Allocator,
    c: Catalog,
    d: resolve.Defaults,
    map: catalog.Map,
    s: state.State,
    target: ItemIndex,
) (Error || error{NotPositive})!?Rational {
    const probe = try plan(arena, c, d, map, s, target, .one);
    if (probe.fed.len == 0) return maxRate(arena, c, probe);
    const scale = 1_000_000;
    const Fit = struct {
        fn at(a: Allocator, cc: Catalog, dd: resolve.Defaults, m: catalog.Map, st: state.State, t: ItemIndex, millionths: i64) (Allocator.Error || error{NotPositive})!bool {
            const rate = Rational.int(millionths).div(.int(scale)) catch return false;
            const p = plan(a, cc, dd, m, st, t, rate) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotPositive => return error.NotPositive,
                // Past what fac computes exactly: it does not fit.
                else => return false,
            };
            return p.fits();
        }
    };
    var lo: i64 = 1; // the least rate `fac plan` takes
    var hi: i64 = max_rate * scale;
    if (!try Fit.at(arena, c, d, map, s, target, lo)) return null;
    if (try Fit.at(arena, c, d, map, s, target, hi)) return .int(max_rate);
    // lo fits, hi does not.
    while (hi - lo > 1) {
        const middle = lo + @divFloor(hi - lo, 2);
        if (try Fit.at(arena, c, d, map, s, target, middle)) lo = middle else hi = middle;
    }
    return try Rational.int(lo).div(.int(scale));
}

/// Plans every goal in `goals` at once under the state `s`: one
/// resolution, so shared items are made once, and one extraction, power,
/// and set of limits. `goals` is not empty and every rate in it is
/// positive. The plan keeps `goals`; everything else is allocated with
/// `arena`.
pub fn planGoals(
    arena: Allocator,
    c: Catalog,
    d: resolve.Defaults,
    map: catalog.Map,
    s: state.State,
    goals: []const ItemRate,
) (Error || error{NotPositive})!Plan {
    const factory = try builtFor(arena, c, d, map, s, goals);
    return planWith(arena, c, d, map, s, goals, factory);
}

/// The built lines of the factory of `goals` at the state's origin, and
/// what they make for it: the lines with steps whose goals are the same
/// items at the same rates, planned at the same place
/// (`state.Built.feeds`).
pub const Factory = struct {
    /// Indexes into the state's `built`, in log order.
    lines: []const u32 = &.{},
    /// What the lines make for the factory, net of what their steps use,
    /// by item index, each positive. An item with a default recipe counts
    /// what the steps make of it less what they use; any other item (raw,
    /// or made by no recipe) counts what the lines make of it as their
    /// goals or parts, and what their steps make of it beyond what they
    /// use, since the lines' own extraction or intake covers what their
    /// steps use of it. What the player freed of it for other goals is not
    /// made for it any more.
    supply: []const ItemRate = &.{},
    /// What other factories' built lines free for these goals to take,
    /// each positive: at most what is freed, and what the lines make.
    feeds: []const Feed = &.{},
};

/// Output of another factory's built lines that a plan may take, or
/// takes (`state.Free`).
pub const Feed = struct {
    item: ItemIndex,
    per_minute: Rational,
    /// The goals of the factory whose built lines make it.
    from: []const state.Goal,
    /// Where that factory was planned; null when its lines were logged
    /// with no place.
    at: ?state.MapPoint = null,
    /// Raw, and not output: what that factory's extractors leave unmined
    /// on nodes in this plan's reach, theirs to run faster (`spareFeeds`).
    /// A node holds one extractor, so another factory's plan takes the
    /// rest of its node this way rather than standing on it.
    mined: bool = false,
    /// For a `mined` feed, the MW its extractors draw more for each item
    /// a minute they give: the taker draws it.
    power_per: Rational = .zero,

    /// Whether it comes from the factory `taken` names.
    pub fn isFrom(feed: Feed, taken: state.Free) bool {
        return std.meta.eql(feed.at, taken.at) and state.sameGoals(feed.from, taken.from);
    }
};

/// The built lines of the factory of `goals` at the origin of the state
/// `s`, what they make for it, and what other factories free for it.
pub fn builtFor(arena: Allocator, c: Catalog, d: resolve.Defaults, map: catalog.Map, s: state.State, goals: []const ItemRate) Error!Factory {
    const wanted = try arena.alloc(state.Goal, goals.len);
    for (goals, wanted) |goal, *w| w.* = .{ .item = goal.item, .per_minute = goal.per_minute };
    var factory = try madeBy(arena, c, d, s, s.origin, wanted);
    // What the player freed of this factory's output is made for other
    // factories now, not for this one.
    if (factory.lines.len > 0) {
        const supply = try arena.dupe(ItemRate, factory.supply);
        for (s.freed) |freed| {
            if (!freed.isOf(s.origin, wanted)) continue;
            for (freed.items) |item| for (supply) |*given| {
                if (given.item != item.item) continue;
                given.per_minute = if (given.per_minute.order(item.per_minute) == .gt) try given.per_minute.sub(item.per_minute) else .zero;
            };
        }
        var kept: std.ArrayList(ItemRate) = .empty;
        for (supply) |given| if (given.per_minute.isPositive()) try kept.append(arena, given);
        factory.supply = kept.items;
    }
    factory.feeds = try feedsFor(arena, c, d, map, s, s.origin, wanted);
    return factory;
}

/// What other factories' built lines free for the factory of `goals` at
/// `origin` to take: for each factory, in the order the log first frees
/// from it, each item it frees, at most what its built lines make, less
/// what earlier frees took and what lines built or plans committed
/// elsewhere take of it.
fn feedsFor(arena: Allocator, c: Catalog, d: resolve.Defaults, map: catalog.Map, s: state.State, origin: ?state.MapPoint, goals: []const state.Goal) Error![]const Feed {
    var feeds: std.ArrayList(Feed) = .empty;
    for (s.freed, 0..) |freed, index| {
        if (freed.isOf(origin, goals)) continue;
        const first = for (s.freed[0..index]) |earlier| {
            if (earlier.sameFactory(freed)) break false;
        } else true;
        if (!first) continue;
        // Every free from this factory, capped at what its lines make.
        const made = (try madeBy(arena, c, d, s, freed.at, freed.from)).supply;
        const left = try arena.alloc(Rational, made.len);
        for (made, left) |given, *rate| rate.* = given.per_minute;
        const start = feeds.items.len;
        for (s.freed[index..]) |later| {
            if (!later.sameFactory(freed)) continue;
            for (later.items) |item| for (made, left) |given, *rate| {
                if (given.item != item.item or !rate.isPositive()) continue;
                const freeing = if (item.per_minute.order(rate.*) == .lt) item.per_minute else rate.*;
                rate.* = try rate.sub(freeing);
                for (feeds.items[start..]) |*feed| {
                    if (feed.item == item.item) {
                        feed.per_minute = try feed.per_minute.add(freeing);
                        break;
                    }
                } else try feeds.append(arena, .{ .item = item.item, .per_minute = freeing, .from = freed.from, .at = freed.at });
            };
        }
    }
    try spareFeeds(arena, c, d, map, s, origin, goals, &feeds);
    // What built lines, and committed plans that hold it, already take.
    for (s.built) |line| for (line.takes) |taken| for (taken.items) |item| for (feeds.items) |*feed| {
        if (feed.item != item.item or !feed.isFrom(taken)) continue;
        feed.per_minute = if (feed.per_minute.order(item.per_minute) == .gt) try feed.per_minute.sub(item.per_minute) else .zero;
    };
    var kept: std.ArrayList(Feed) = .empty;
    for (feeds.items) |feed| if (feed.per_minute.isPositive()) try kept.append(arena, feed);
    return kept.items;
}

/// What other factories' built lines leave unmined on the nodes they
/// stand on, within the reach of `s` (or claimed; anywhere with no
/// reach), as feeds of the raw items: a node holds one extractor, so a
/// plan takes the rest of a built-on node from the factory whose
/// extractor stands on it, which runs it faster. All of a line's
/// extractors of an item share one clock, so each node leaves the same
/// share of its rate unmined: what the line's steps use of the item,
/// less what it takes of other factories, against what its nodes give
/// at 100%. A line that passes or imports the item, or logged no steps,
/// leaves none; so does a factory that already frees the item. Each
/// feed's `power_per` is the draw of those extractors, a minute's item
/// at a time.
fn spareFeeds(arena: Allocator, c: Catalog, d: resolve.Defaults, map: catalog.Map, s: state.State, origin: ?state.MapPoint, goals: []const state.Goal, feeds: *std.ArrayList(Feed)) Error!void {
    _ = d;
    const reach: ?Reach = if (s.origin != null and s.radius != null) .{
        .origin = .{ .x = s.origin.?.x, .y = s.origin.?.y, .z = 0 },
        .radius_cm = s.radius.?,
    } else null;
    const used = try arena.alloc(Rational, c.items.len);
    for (s.built) |line| {
        const steps = line.steps orelse continue;
        if (line.isOf(origin, goals) or line.nodes.len == 0) continue;
        // What its steps use of each item, net of what they make.
        @memset(used, .zero);
        for (steps) |step| {
            const recipe = c.recipes[step.recipe];
            const exact = try step.exact();
            for (recipe.inputs) |input| used[input.item] = try used[input.item].add(try exact.mul(try recipe.perMinute(input.amount)));
            for (recipe.outputs) |output| used[output.item] = try used[output.item].sub(try exact.mul(try recipe.perMinute(output.amount)));
        }
        for (line.takes) |taken| for (taken.items) |item| {
            used[item.item] = try used[item.item].sub(item.per_minute);
        };
        // Each raw item it stands on nodes of, once.
        for (line.nodes, 0..) |first, k| {
            const resource = map.nodes[first].resource;
            const seen = for (line.nodes[0..k]) |earlier| {
                if (map.nodes[earlier].resource == resource) break true;
            } else false;
            if (seen or !c.items[resource].raw) continue;
            if (std.mem.findScalar(catalog.ItemIndex, line.choices.passed, resource) != null) continue;
            if (std.mem.findScalar(catalog.ItemIndex, line.choices.imported, resource) != null) continue;
            const choice = (try extractorFor(c, map, resource)) orelse continue;
            if (choice.site == .water) continue;
            const machine = c.machines[choice.machine];
            const base = try machine.kind.extractor.perMinute();
            // Its nodes' rate at 100%, and those in reach.
            var all = Rational.zero;
            var near = Rational.zero;
            var near_count: i64 = 0;
            for (line.nodes) |index| {
                const node = map.nodes[index];
                if (node.resource != resource or node.site() != choice.site) continue;
                const rate = try base.mul(node.purity.multiplier());
                all = try all.add(rate);
                const in_reach = if (reach) |r| (isClaimed(s, index) or reachDistance(s, node.position).?.within(r.radius_cm)) else true;
                if (!in_reach) continue;
                near = try near.add(rate);
                near_count += 1;
            }
            if (near_count == 0 or used[resource].order(all) != .lt) continue;
            const mining = if (used[resource].isPositive()) used[resource] else Rational.zero;
            // The share each node leaves, of those in reach.
            const left = try Rational.one.sub(try mining.div(all));
            const spare = try near.mul(left);
            if (!spare.isPositive()) continue;
            const freed = for (feeds.items) |feed| {
                if (feed.item == resource and std.meta.eql(feed.at, line.origin) and state.sameGoals(feed.from, line.goals)) break true;
            } else false;
            if (freed) continue;
            try feeds.append(arena, .{
                .item = resource,
                .per_minute = spare,
                .from = line.goals,
                .at = line.origin,
                .mined = true,
                .power_per = try (try Rational.int(near_count).mul(machine.power)).div(near),
            });
        }
    }
}

/// Where `fac state free` frees `items` from, under the state `s`: the
/// factory, a place and goals, whose built lines make every one of them
/// at its rate beyond what earlier frees took. Of several, the one at the
/// state's origin; else, of several, none is picked (`choices`). With
/// none, what every factory has left to free (`left`).
pub const FreeFrom = struct {
    /// The factory picked, as a free names it: `from` and `at`.
    from: ?state.Free,
    /// Every factory that could give it all, when more than one could
    /// and none is at the state's origin, in log order.
    choices: []const state.Free,
    left: []const Feed,
};

/// Finds where `items`, each once, are freed from under the state `s`.
pub fn freeFrom(arena: Allocator, c: Catalog, d: resolve.Defaults, s: state.State, items: []const state.Goal) Error!FreeFrom {
    var left: std.ArrayList(Feed) = .empty;
    var can: std.ArrayList(state.Free) = .empty;
    for (s.built, 0..) |line, index| {
        if (line.steps == null) continue;
        const factory: state.Free = .{ .items = items, .from = line.goals, .at = line.origin };
        const seen = for (s.built[0..index]) |earlier| {
            if (earlier.steps != null and std.meta.eql(earlier.origin, line.origin) and earlier.names(line.goals)) break true;
        } else false;
        if (seen) continue;
        const start = left.items.len;
        for ((try madeBy(arena, c, d, s, line.origin, line.goals)).supply) |given| {
            var rest = given.per_minute;
            for (s.freed) |freed| {
                if (!freed.sameFactory(factory)) continue;
                for (freed.items) |item| {
                    if (item.item == given.item) rest = if (rest.order(item.per_minute) == .gt) try rest.sub(item.per_minute) else .zero;
                }
            }
            if (rest.isPositive()) try left.append(arena, .{ .item = given.item, .per_minute = rest, .from = line.goals, .at = line.origin });
        }
        const all = for (items) |item| {
            const enough = for (left.items[start..]) |feed| {
                if (feed.item == item.item) break feed.per_minute.order(item.per_minute) != .lt;
            } else false;
            if (!enough) break false;
        } else true;
        if (all) try can.append(arena, factory);
    }
    if (can.items.len == 1) return .{ .from = can.items[0], .choices = &.{}, .left = left.items };
    if (s.origin) |here| {
        var at_here: ?state.Free = null;
        var count: usize = 0;
        for (can.items) |factory| if (std.meta.eql(factory.at, @as(?state.MapPoint, here))) {
            at_here = factory;
            count += 1;
        };
        if (count == 1) return .{ .from = at_here, .choices = &.{}, .left = left.items };
    }
    return .{ .from = null, .choices = can.items, .left = left.items };
}

/// The built lines of the factory of `wanted` at `origin`, and what they
/// make for it, before any of it is freed.
fn madeBy(arena: Allocator, c: Catalog, d: resolve.Defaults, s: state.State, origin: ?state.MapPoint, wanted: []const state.Goal) Error!Factory {
    var lines: std.ArrayList(u32) = .empty;
    for (s.built, 0..) |line, index| {
        if (line.feeds(origin, wanted)) try lines.append(arena, @intCast(index));
    }
    if (lines.items.len == 0) return .{};
    const net = try arena.alloc(Rational, c.items.len);
    const outside = try arena.alloc(Rational, c.items.len);
    @memset(net, .zero);
    @memset(outside, .zero);
    for (lines.items) |index| {
        const line = s.built[index];
        for (line.steps.?) |step| {
            const recipe = c.recipes[step.recipe];
            const exact = try step.exact();
            for (recipe.inputs) |input| net[input.item] = try net[input.item].sub(try exact.mul(try recipe.perMinute(input.amount)));
            for (recipe.outputs) |output| net[output.item] = try net[output.item].add(try exact.mul(try recipe.perMinute(output.amount)));
        }
        for (line.outputs()) |made| outside[made.item] = try outside[made.item].add(made.per_minute);
    }
    var supply: std.ArrayList(ItemRate) = .empty;
    for (net, outside, 0..) |made, given, item| {
        const rate = if (d.sources[item] == .recipe) made else try given.add(if (made.isPositive()) made else .zero);
        if (rate.isPositive()) try supply.append(arena, .{ .item = @intCast(item), .per_minute = rate });
    }
    return .{ .lines = lines.items, .supply = supply.items };
}

/// `planGoals` with the built lines of its factory given: what they make
/// counts as made, so the plan makes only the rest. A part of the plan
/// (`partGoals`) is planned with the factory of the whole plan's goals.
pub fn planWith(
    arena: Allocator,
    c: Catalog,
    d: resolve.Defaults,
    map: catalog.Map,
    s: state.State,
    goals: []const ItemRate,
    factory: Factory,
) (Error || error{NotPositive})!Plan {
    const fed = try takeFeeds(arena, c, d, goals, factory);
    const resolution = try resolve.goalsWith(arena, c, d, goals, try withFeeds(arena, factory.supply, fed));
    var power = Rational.zero;

    const steps = try arena.alloc(Step, resolution.runs.len);
    for (resolution.runs, steps) |run, *step| {
        const recipe = c.recipes[run.recipe];
        const draw = if (recipe.power) |range| try range.average() else c.machines[recipe.machine].power;
        const makes = try d.defaultFor(arena, run.recipe);
        var alternates: std.ArrayList(RecipeIndex) = .empty;
        for (s.unlocked) |unlocked| {
            // The default rule may itself pick an alternate; one the plan
            // runs is used, not listed.
            const runs = for (resolution.runs) |other| {
                if (other.recipe == unlocked) break true;
            } else false;
            // An alternate counts when its main product is one this step makes.
            const outputs = c.recipes[unlocked].outputs;
            if (runs or outputs.len == 0) continue;
            if (std.mem.findScalar(ItemIndex, makes, outputs[0].item) != null) try alternates.append(arena, unlocked);
        }
        step.* = .{
            .recipe = run.recipe,
            .exact = run.machines,
            .whole = try .of(run.machines),
            .power = try run.machines.mul(draw),
            .makes = makes,
            .alternates = alternates.items,
        };
        power = try power.add(step.power);
    }
    return extractedWith(arena, c, d, map, s, goals, resolution, steps, power, factory, fed);
}

/// `p`, planned under some state, planned again under `s`, a state that
/// differs from that one only in its line (`toward`): what it makes and
/// takes, its steps and their power, stay as they are, and only what the
/// line changes, its extraction and limits, is planned again. The same
/// plan as `planGoals` of `p.goals` under `s`, without resolving the goals
/// again: for trying many lines from one place (`transport.best`).
pub fn alongLine(
    arena: Allocator,
    c: Catalog,
    d: resolve.Defaults,
    map: catalog.Map,
    s: state.State,
    p: Plan,
) Error!Plan {
    var power = Rational.zero;
    for (p.steps) |step| power = try power.add(step.power);
    const factory: Factory = .{ .lines = p.built, .supply = p.supply, .feeds = p.feeds };
    return extractedWith(arena, c, d, map, s, p.goals, p.resolution, p.steps, power, factory, p.fed);
}

/// The rest of `planWith` once the goals are resolved and the steps
/// planned: extraction under `s`, and the limits it sets.
fn extractedWith(
    arena: Allocator,
    c: Catalog,
    d: resolve.Defaults,
    map: catalog.Map,
    s: state.State,
    goals: []const ItemRate,
    resolution: resolve.Resolution,
    steps: []const Step,
    steps_power: Rational,
    factory: Factory,
    fed: []const Feed,
) Error!Plan {
    var power = steps_power;
    const extracted = try extractAll(arena, c, d, map, s, resolution.imports, power);
    power = try extracted.power.add(try minedPower(fed));
    var limits = extracted.limits;
    if (s.power) |budget| {
        // The budget less what built lines draw; none left when they draw
        // it all, or more.
        const built = try s.builtPower();
        const left = if (built.order(budget) == .lt) try budget.sub(built) else Rational.zero;
        try limits.insert(arena, 0, .{ .kind = .power, .needed = power, .available = left });
    }
    if (s.tier) |tier| {
        // Each machine the plan builds once, in machine order.
        const used = try arena.alloc(bool, c.machines.len);
        @memset(used, false);
        for (steps) |step| used[c.recipes[step.recipe].machine] = true;
        for (extracted.extraction) |e| used[e.machine] = true;
        for (used, c.unlocks, 0..) |is_used, unlock, index| {
            if (!is_used) continue;
            const u = unlock orelse continue; // a machine fac has no unlock for is not checked
            try limits.append(arena, .{
                .kind = .tier,
                .machine = @intCast(index),
                .needed = .int(u.tier),
                .available = .int(tier),
            });
        }
    }

    return .{
        .goals = goals,
        .resolution = resolution,
        .steps = steps,
        .extraction = extracted.extraction,
        .taken_in = extracted.taken_in,
        .power = power,
        .limits = limits.items,
        .belt = s.belt,
        .pipe = s.pipe,
        .supply = factory.supply,
        .built = factory.lines,
        .feeds = factory.feeds,
        .fed = fed,
    };
}

/// A plan's extraction of `imports` under `s`: what the nodes in reach
/// decide. `limits` holds a supply limit for each extraction that has
/// one, and `power` is `steps_power` with the extractors' draw added.
const Extracted = struct {
    extraction: []const Extraction,
    taken_in: []const ItemRate,
    limits: std.ArrayList(Limit),
    power: Rational,
};

fn extractAll(
    arena: Allocator,
    c: Catalog,
    d: resolve.Defaults,
    map: catalog.Map,
    s: state.State,
    imports: []const ItemRate,
    steps_power: Rational,
) Error!Extracted {
    const reach: ?Reach = if (s.origin != null and s.radius != null) .{
        .origin = .{ .x = s.origin.?.x, .y = s.origin.?.y, .z = 0 },
        .radius_cm = s.radius.?,
    } else null;
    const origin: ?catalog.Position = if (s.origin) |o| .{ .x = o.x, .y = o.y, .z = 0 } else null;
    var power = steps_power;
    var extraction: std.ArrayList(Extraction) = .empty;
    var taken_in: std.ArrayList(ItemRate) = .empty;
    var limits: std.ArrayList(Limit) = .empty;
    for (imports) |import| {
        // An imported raw item is brought in, made elsewhere, like any
        // other import: nothing extracts it here.
        const choice = if (c.items[import.item].raw and !d.imports(import.item)) try extractorFor(c, map, import.item) else null;
        const how = choice orelse {
            try taken_in.append(arena, import);
            continue;
        };
        const e = try extract(arena, c, map, s, reach, origin, import, how, d.passes(import.item));
        power = try power.add(e.power);
        try extraction.append(arena, e);
        if (e.available) |available| try limits.append(arena, .{
            .kind = .supply,
            .resource = e.resource,
            .scope = e.scope,
            .needed = e.per_minute,
            .available = available,
        });
    }
    return .{ .extraction = extraction.items, .taken_in = taken_in.items, .limits = limits, .power = power };
}

/// The power `p` draws with its nodes in reach as `s` has them, as
/// `planWith` would plan it under `s`: its steps draw the same whatever
/// is in reach, so only its extraction is planned again. Overflow when
/// that passes i64. For suggestions that put more nodes in reach.
pub fn powerUnder(arena: Allocator, c: Catalog, d: resolve.Defaults, map: catalog.Map, s: state.State, p: Plan) Error!Rational {
    var power = Rational.zero;
    for (p.steps) |step| power = try power.add(step.power);
    return try (try extractAll(arena, c, d, map, s, p.resolution.imports, power)).power.add(try minedPower(p.fed));
}

/// What other factories' extractors draw more to give what `fed` takes
/// of their nodes (`Feed.mined`), in MW.
fn minedPower(fed: []const Feed) Rational.Error!Rational {
    var power = Rational.zero;
    for (fed) |feed| if (feed.mined) {
        power = try power.add(try feed.per_minute.mul(feed.power_per));
    };
    return power;
}

/// What a plan of `goals` takes of `factory.feeds`: only what it uses,
/// each item's feeds taken in order. Each positive.
fn takeFeeds(arena: Allocator, c: Catalog, d: resolve.Defaults, goals: []const ItemRate, factory: Factory) (Error || error{NotPositive})![]const Feed {
    if (factory.feeds.len == 0) return &.{};
    // Planned with every feed, what is left over of an item fed is
    // surplus: that much of its feeds goes untaken.
    const all = try resolve.goalsWith(arena, c, d, goals, try withFeeds(arena, factory.supply, factory.feeds));
    var fed: std.ArrayList(Feed) = .empty;
    for (factory.feeds, 0..) |feed, index| {
        var offered: Rational = .zero;
        for (factory.feeds) |other| {
            if (other.item == feed.item) offered = try offered.add(other.per_minute);
        }
        // An exported byproduct of the item leaves whatever is fed, so
        // only the rest of its surplus is feed left untaken.
        var left: Rational = .zero;
        for (all.surplus) |surplus| {
            if (surplus.item == feed.item) left = surplus.per_minute;
        }
        for (all.exported) |out| {
            if (out.item == feed.item) left = try left.sub(out.per_minute);
        }
        // What the plan uses of the item's feeds, less what the earlier
        // ones give.
        var used = if (left.order(offered) == .lt) try offered.sub(left) else Rational.zero;
        for (factory.feeds[0..index]) |earlier| {
            if (earlier.item == feed.item) used = if (used.order(earlier.per_minute) == .gt) try used.sub(earlier.per_minute) else .zero;
        }
        const taking = if (used.order(feed.per_minute) == .lt) used else feed.per_minute;
        if (taking.isPositive()) try fed.append(arena, .{ .item = feed.item, .per_minute = taking, .from = feed.from, .at = feed.at, .mined = feed.mined, .power_per = feed.power_per });
    }
    return fed.items;
}

/// `supply` and what `fed` gives, as one supply.
fn withFeeds(arena: Allocator, supply: []const ItemRate, fed: []const Feed) Allocator.Error![]const ItemRate {
    const all = try arena.alloc(ItemRate, supply.len + fed.len);
    @memcpy(all[0..supply.len], supply);
    for (fed, all[supply.len..]) |feed, *given| given.* = .{ .item = feed.item, .per_minute = feed.per_minute };
    return all;
}

const Reach = struct { origin: catalog.Position, radius_cm: u32 };

/// The box around a factory's reach, the line from its origin to its
/// toward (or the origin alone) and `radius_cm` beyond it every way: no
/// point outside is within the radius of the line.
const Box = struct {
    min_x: i64,
    max_x: i64,
    min_y: i64,
    max_y: i64,

    fn around(s: state.State, radius_cm: u32) Box {
        const o = s.origin.?;
        const t = s.toward orelse o;
        const r: i64 = radius_cm;
        return .{
            .min_x = @as(i64, @min(o.x, t.x)) - r,
            .max_x = @as(i64, @max(o.x, t.x)) + r,
            .min_y = @as(i64, @min(o.y, t.y)) - r,
            .max_y = @as(i64, @max(o.y, t.y)) + r,
        };
    }

    fn holds(b: Box, p: catalog.Position) bool {
        return p.x >= b.min_x and p.x <= b.max_x and p.y >= b.min_y and p.y <= b.max_y;
    }
};
const Choice = struct { machine: MachineIndex, site: catalog.Site };

/// The extractor and site for `resource`: water when a Water Extractor
/// works it, since nothing limits water; else its nodes, else its well
/// satellites, wherever the map has some; else wherever an extractor
/// stands, though the map has none. Null when nothing extracts it.
/// A site whose extractors' rates all pass i64 is skipped. Overflow when
/// extractors work the resource but every one's rate does: fac cannot
/// plan it, and taking it in would hide its limits.
pub fn extractorFor(c: Catalog, map: catalog.Map, resource: ItemIndex) Rational.Error!?Choice {
    // A site whose extractors all pass i64 gives way to the next.
    var failed: ?Rational.Error = null;
    if (slowestExtractor(c, resource, .water)) |found| {
        if (found) |machine| return .{ .machine = machine, .site = .water };
    } else |err| failed = err;
    for ([_]catalog.Site{ .node, .well }) |site| {
        if (map.count(resource, site).total() == 0) continue;
        if (slowestExtractor(c, resource, site)) |found| {
            if (found) |machine| return .{ .machine = machine, .site = site };
        } else |err| failed = err;
    }
    for ([_]catalog.Site{ .node, .well }) |site| {
        if (slowestExtractor(c, resource, site)) |found| {
            if (found) |machine| return .{ .machine = machine, .site = site };
        } else |err| failed = err;
    }
    return failed orelse null;
}

/// The extractor with the lowest rate that stands on `site` and works
/// `resource`; ties go to the name, then the key, that sorts first. A rate
/// that passes i64 is never the slowest; when every one's does, its error.
fn slowestExtractor(c: Catalog, resource: ItemIndex, site: catalog.Site) Rational.Error!?MachineIndex {
    var best: ?MachineIndex = null;
    var best_rate: Rational = .zero;
    var failed: ?Rational.Error = null;
    for (c.machines, 0..) |machine, index| {
        if (machine.kind != .extractor) continue;
        const extractor = machine.kind.extractor;
        if (extractor.site != site) continue;
        if (std.mem.findScalar(ItemIndex, extractor.resources, resource) == null) continue;
        const rate = extractor.perMinute() catch |err| {
            failed = err;
            continue;
        };
        if (best) |b| {
            switch (rate.order(best_rate)) {
                .gt => continue,
                .eq => {
                    const other = c.machines[b];
                    const by_name = std.mem.order(u8, machine.name, other.name);
                    if (by_name == .gt or (by_name == .eq and std.mem.order(u8, machine.key, other.key) != .lt)) continue;
                },
                .lt => {},
            }
        }
        best = @intCast(index);
        best_rate = rate;
    }
    if (best == null) if (failed) |err| return err;
    return best;
}

fn extract(
    arena: Allocator,
    c: Catalog,
    map: catalog.Map,
    s: state.State,
    reach: ?Reach,
    origin: ?catalog.Position,
    import: ItemRate,
    choice: Choice,
    /// Run every extractor at 100% clock, the extra passing through.
    full: bool,
) Error!Extraction {
    const machine = c.machines[choice.machine];
    const extractor = machine.kind.extractor;
    const base = try extractor.perMinute();
    const demand = import.per_minute;
    var e: Extraction = .{
        .resource = import.item,
        .per_minute = demand,
        .machine = choice.machine,
        .site = choice.site,
        .nodes = &.{},
        .assumed = .{},
        .rungs = &.{},
        .exact = undefined,
        .whole = undefined,
        .power = undefined,
        .scope = .unlimited,
        .available = null,
    };
    if (choice.site == .water) {
        e.exact = try demand.div(base);
        e.whole = try .of(e.exact);
        if (full) {
            e.whole.clock = .one;
            e.exact = .int(@intCast(e.whole.count));
            e.passed = try (try e.exact.mul(base)).sub(demand);
        }
        e.power = try e.exact.mul(machine.power);
        return e;
    }

    // The nodes in reach: claimed ones, and with a reach those within it.
    // A node a built line stands on is no one's to take.
    var candidates: std.ArrayList(UsedNode) = .empty;
    var in_reach = Rational.zero;
    var others: catalog.PurityCounts = .{};
    // The reach's box: the line's ends, and the radius around them. A node
    // outside it is further than the radius from the line, so it is not
    // near, and its distance need not be worked out.
    const box: ?Box = if (reach) |r| .around(s, r.radius_cm) else null;
    // What an extractor yields at 100% on each purity, worked out once.
    const rates: std.EnumArray(catalog.Purity, Rational) = .init(.{
        .impure = try base.mul(catalog.Purity.impure.multiplier()),
        .normal = try base.mul(catalog.Purity.normal.multiplier()),
        .pure = try base.mul(catalog.Purity.pure.multiplier()),
    });
    for (map.nodes, 0..) |node, index| {
        if (node.resource != import.item or node.site() != choice.site) continue;
        if (s.isOccupied(@intCast(index))) continue;
        const claimed = isClaimed(s, @intCast(index));
        if (!claimed) if (box) |b| if (!b.holds(node.position)) {
            others.add(node.purity);
            continue;
        };
        const away = reachDistance(s, node.position);
        const near = if (reach) |r| away.?.within(r.radius_cm) else false;
        if (!claimed and !near) {
            others.add(node.purity);
            continue;
        }
        const rate = rates.get(node.purity);
        in_reach = try in_reach.add(rate);
        try candidates.append(arena, .{
            .node = @intCast(index),
            .claimed = claimed,
            .distance_squared = if (origin) |o| node.position.horizontalDistanceSquared(o) else null,
            .reach_distance = away,
            .per_minute = rate,
        });
    }
    try sortUsed(arena, map, candidates.items);

    // Every extractor in the scope, in the order the plan takes them: the
    // nodes, then without a reach one rung per purity of the map's others.
    const purities = [_]catalog.Purity{ .pure, .normal, .impure };
    var rungs: std.ArrayList(Rung) = try .initCapacity(arena, candidates.items.len + purities.len);
    for (candidates.items) |used| rungs.appendAssumeCapacity(.{ .per_minute = used.per_minute, .count = 1 });
    if (reach == null) for (purities) |purity| {
        rungs.appendAssumeCapacity(.{ .per_minute = try base.mul(purity.multiplier()), .count = others.get(purity) });
    };
    e.rungs = rungs.items;

    // The fewest of them, from the front, that cover the demand.
    const taken = try arena.alloc(u32, rungs.items.len);
    const capacity = try take(rungs.items, demand, taken);
    var picked: usize = 0;
    while (picked < candidates.items.len and taken[picked] == 1) picked += 1;
    e.nodes = candidates.items[0..picked];
    if (reach == null) {
        const assumed = taken[candidates.items.len..];
        e.assumed = .{ .pure = assumed[0], .normal = assumed[1], .impure = assumed[2] };
    }
    if (reach != null) {
        e.scope = .reach;
        e.available = in_reach;
    } else {
        // The whole map's nodes but those built on: the claimed ones and
        // the others.
        e.scope = .map;
        e.available = try in_reach.add(try base.mul(try others.normalEquivalent()));
    }
    const count: u64 = e.nodes.len + e.assumed.total();
    // Every extractor shares one clock; short of nodes, all run at 100%.
    const clock: Rational = if (count == 0) .zero else if (full or capacity.order(demand) == .lt) .one else try demand.div(capacity);
    if (full and capacity.order(demand) == .gt) e.passed = try capacity.sub(demand);
    e.whole = .{ .count = count, .clock = clock };
    e.exact = try clock.mul(.int(@intCast(count)));
    e.power = try e.exact.mul(machine.power);
    return e;
}

/// Whether the state claims the node at `index`.
pub fn isClaimed(s: state.State, index: state.NodeIndex) bool {
    return std.sort.binarySearch(state.NodeIndex, s.claimed, index, struct {
        fn order(wanted: state.NodeIndex, item: state.NodeIndex) std.math.Order {
            return std.math.order(wanted, item);
        }
    }.order) != null;
}

/// Sorts `used` by `lessUsed`. A node is large, so its index is sorted
/// and the nodes moved once. `lessUsed` orders every two nodes, so any
/// sort gives this order.
fn sortUsed(arena: Allocator, map: catalog.Map, used: []UsedNode) Allocator.Error!void {
    if (used.len < 2) return;
    const order = try arena.alloc(u32, used.len);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    const Context = struct {
        map: catalog.Map,
        used: []const UsedNode,
        fn less(ctx: @This(), a: u32, b: u32) bool {
            return lessUsed(ctx.map, ctx.used[a], ctx.used[b]);
        }
    };
    std.sort.pdq(u32, order, Context{ .map = map, .used = used }, Context.less);
    const was = try arena.dupe(UsedNode, used);
    for (used, order) |*u, o| u.* = was[o];
}

/// Richest first, then claimed, then nearest the reach (the line, when
/// there is one), then nearest the origin, then by id.
fn lessUsed(map: catalog.Map, a: UsedNode, b: UsedNode) bool {
    const purity_a = map.nodes[a.node].purity;
    const purity_b = map.nodes[b.node].purity;
    if (purity_a != purity_b) return @backingInt(purity_a) > @backingInt(purity_b);
    if (a.claimed != b.claimed) return a.claimed;
    if (a.reach_distance != null and b.reach_distance != null) {
        const order = a.reach_distance.?.order(b.reach_distance.?);
        if (order != .eq) return order == .lt;
    }
    if (a.distance_squared != null and b.distance_squared != null and a.distance_squared.? != b.distance_squared.?) {
        return a.distance_squared.? < b.distance_squared.?;
    }
    return a.node < b.node;
}

/// How far `p` is from the factory's reach, exactly: from its line, the
/// origin to the toward, when the state sets a toward; else from the
/// origin, a line of one point. Null without an origin.
pub fn reachDistance(s: state.State, p: catalog.Position) ?catalog.Position.Squared {
    const o = s.origin orelse return null;
    const from: catalog.Position = .{ .x = o.x, .y = o.y, .z = 0 };
    const to: catalog.Position = if (s.toward) |t| .{ .x = t.x, .y = t.y, .z = 0 } else from;
    return p.lineDistanceSquared(from, to);
}

/// What one step uses or makes per minute, an item listed twice counted
/// once, in the recipe's order.
pub fn flows(arena: Allocator, c: Catalog, step: Step, side: enum { inputs, outputs }) Error![]const ItemRate {
    const recipe = c.recipes[step.recipe];
    const amounts = if (side == .inputs) recipe.inputs else recipe.outputs;
    var list: std.ArrayList(ItemRate) = .empty;
    for (amounts) |amount| {
        const rate = try step.exact.mul(try recipe.perMinute(amount.amount));
        for (list.items) |*existing| {
            if (existing.item == amount.item) {
                existing.per_minute = try existing.per_minute.add(rate);
                break;
            }
        } else try list.append(arena, .{ .item = amount.item, .per_minute = rate });
    }
    return list.items;
}

/// Where a row's item comes from in the plan.
pub const Source = enum {
    /// Its default recipe runs.
    recipe,
    /// Extracted from the world.
    extracted,
    /// No recipe fac knows makes it.
    taken_in,
    /// Only other recipes make it, as a byproduct.
    byproduct,
    /// Parts of this factory already built make it (`Plan.supply`).
    built,
    /// Other factories' built lines make it, freed for this plan
    /// (`Plan.fed`).
    fed,
};

/// One line of the flow tree: an item, and the edge that carries it to
/// the row above it at depth - 1 (for the goal, out of the factory).
pub const FlowRow = struct {
    depth: u32,
    item: ItemIndex,
    /// On this edge.
    per_minute: Rational,
    /// What the whole plan uses of the item, the goals included.
    total: Rational,
    /// Whether this is the item's first row. Only a first row has the rows
    /// that feed it below it; later rows refer back to it.
    first: bool,
    source: Source,
    /// The step that makes it, for `recipe`.
    step: ?u32,
    /// Whether this row's step is shown here first, with its inputs below.
    /// False on a later row, and on an item whose step another item showed
    /// first (a step that is the default for two items).
    shows_step: bool,
    /// The extraction, for `extracted`.
    extraction: ?u32,
    /// Per minute made of it by steps other than its default.
    byproduct: Rational,
    /// Per minute taken of it from other factories' built lines
    /// (`Plan.fed`).
    fed: Rational = .zero,
    line: Line,
};

/// Every item a step makes beyond what it runs for, at what all steps
/// make of it, by item index: recycled, leaving, or both.
pub fn byproducts(arena: Allocator, c: Catalog, d: resolve.Defaults, p: Plan) Error![]const ItemRate {
    const made = try arena.alloc(Rational, c.items.len);
    @memset(made, .zero);
    for (p.steps) |step| {
        for (try flows(arena, c, step, .outputs)) |output| {
            const default = d.sources[output.item];
            if (default == .recipe and default.recipe == step.recipe) continue;
            made[output.item] = try made[output.item].add(output.per_minute);
        }
    }
    var list: std.ArrayList(ItemRate) = .empty;
    for (made, 0..) |rate, item| {
        if (rate.isPositive()) try list.append(arena, .{ .item = @intCast(item), .per_minute = rate });
    }
    return list.items;
}

/// The plan as a tree: each goal on top, in the order asked, each item's
/// inputs below it, an item that feeds several others shown in full once
/// and referred back to after, so the tree grows with the plan's edges,
/// never with its paths. An item two goals share is shown under the first
/// that reaches it.
pub fn flow(arena: Allocator, c: Catalog, d: resolve.Defaults, p: Plan) Error![]const FlowRow {
    const n = c.items.len;
    const step_of = try arena.alloc(?u32, n);
    const extraction_of = try arena.alloc(?u32, n);
    const total = try arena.alloc(Rational, n);
    const byproduct = try arena.alloc(Rational, n);
    const taken = try arena.alloc(bool, n);
    @memset(step_of, null);
    @memset(extraction_of, null);
    @memset(total, .zero);
    @memset(byproduct, .zero);
    @memset(taken, false);
    for (p.goals) |goal| total[goal.item] = try total[goal.item].add(goal.per_minute);
    const inputs = try arena.alloc([]const ItemRate, p.steps.len);
    for (p.steps, inputs, 0..) |step, *list, index| {
        for (step.makes) |item| step_of[item] = @intCast(index);
        list.* = try flows(arena, c, step, .inputs);
        for (list.*) |input| total[input.item] = try total[input.item].add(input.per_minute);
        for (try flows(arena, c, step, .outputs)) |output| {
            const default = d.sources[output.item];
            if (default == .recipe and default.recipe == step.recipe) continue;
            // An exported byproduct leaves, and feeds nothing here.
            if (d.leaves(output.item)) continue;
            byproduct[output.item] = try byproduct[output.item].add(output.per_minute);
        }
    }
    for (p.extraction, 0..) |e, index| extraction_of[e.resource] = @intCast(index);
    for (p.taken_in) |t| taken[t.item] = true;
    var supplied = try std.bit_set.Dynamic.initEmpty(arena, n);
    for (p.supply) |given| supplied.set(given.item);
    const fed = try arena.alloc(Rational, n);
    @memset(fed, .zero);
    for (p.fed) |feed| fed[feed.item] = try fed[feed.item].add(feed.per_minute);

    var walk: Walk = .{
        .arena = arena,
        .c = c,
        .p = p,
        .step_of = step_of,
        .extraction_of = extraction_of,
        .total = total,
        .byproduct = byproduct,
        .taken = taken,
        .inputs = inputs,
        .supplied = supplied,
        .fed = fed,
        .seen = try std.bit_set.Dynamic.initEmpty(arena, n),
        .shown = try std.bit_set.Dynamic.initEmpty(arena, p.steps.len),
    };
    for (p.goals) |goal| try walk.visit(goal.item, goal.per_minute, 0);
    return walk.rows.items;
}

const Walk = struct {
    arena: Allocator,
    c: Catalog,
    p: Plan,
    step_of: []const ?u32,
    extraction_of: []const ?u32,
    total: []const Rational,
    byproduct: []const Rational,
    taken: []const bool,
    inputs: []const []const ItemRate,
    /// Items parts already built make.
    supplied: std.bit_set.Dynamic,
    /// Per item, what the plan takes from other factories' built lines.
    fed: []const Rational,
    seen: std.bit_set.Dynamic,
    shown: std.bit_set.Dynamic,
    rows: std.ArrayList(FlowRow) = .empty,

    /// Depth is bounded by the number of steps: default recipes never
    /// loop (`resolve.Defaults` refuses a loop).
    fn visit(w: *Walk, item: ItemIndex, per_minute: Rational, depth: u32) Error!void {
        const first = !w.seen.isSet(item);
        w.seen.set(item);
        const step = w.step_of[item];
        const shows_step = first and step != null and !w.shown.isSet(step.?);
        const source: Source = if (w.extraction_of[item] != null)
            .extracted
        else if (w.taken[item])
            .taken_in
        else if (step != null)
            .recipe
        else if (w.supplied.isSet(item))
            .built
        else if (w.fed[item].isPositive())
            .fed
        else
            .byproduct;
        try w.rows.append(w.arena, .{
            .depth = depth,
            .item = item,
            .per_minute = per_minute,
            .total = w.total[item],
            .first = first,
            .source = source,
            .step = if (source == .recipe) step else null,
            .shows_step = shows_step and source == .recipe,
            .extraction = w.extraction_of[item],
            .byproduct = w.byproduct[item],
            .fed = w.fed[item],
            .line = try .of(w.c.items[item].form, per_minute, if (w.c.items[item].form.isFluid()) w.p.pipe else w.p.belt),
        });
        if (!shows_step or source != .recipe) return;
        w.shown.set(step.?);
        for (w.inputs[step.?]) |input| try w.visit(input.item, input.per_minute, depth + 1);
    }
};

/// A part's id: the item its step makes, as a CLI word, such as
/// `iron-plate` for Iron Plate: its name in lowercase, each run of other
/// characters a hyphen. When another item's name reads the same, or the
/// name has no letters or digits, its key instead (`desc-ironplate-c`).
/// The same items and data give the same id, whatever the plan.
pub fn partId(arena: Allocator, c: Catalog, item: ItemIndex) Allocator.Error![]const u8 {
    var buffer: [state.max_part_id]u8 = undefined;
    const name = slug(c.items[item].name, &buffer);
    const shared = name.len == 0 or for (c.items, 0..) |other, index| {
        var other_buffer: [state.max_part_id]u8 = undefined;
        if (index != item and std.mem.eql(u8, slug(other.name, &other_buffer), name)) break true;
    } else false;
    if (!shared) return arena.dupe(u8, name);
    return arena.dupe(u8, slug(c.items[item].key, &buffer));
}

/// The id of the part a step on `recipe` is: `partId` of the first item
/// it is the default for.
pub fn partIdOfRecipe(arena: Allocator, c: Catalog, d: resolve.Defaults, recipe: RecipeIndex) Allocator.Error![]const u8 {
    for (d.sources, 0..) |source, item| {
        if (source == .recipe and source.recipe == recipe) return partId(arena, c, @intCast(item));
    }
    // A step built on a recipe that no longer is a default (the data
    // changed since): its key names it.
    var buffer: [state.max_part_id]u8 = undefined;
    return arena.dupe(u8, slug(c.recipes[recipe].key, &buffer));
}

/// `text` as a part id: ASCII letters and digits in lowercase, each run of
/// anything else one hyphen, none at either end; cut at `buffer.len`.
fn slug(text: []const u8, buffer: *[state.max_part_id]u8) []const u8 {
    var len: usize = 0;
    var gap = false;
    for (text) |char| {
        const lower = std.ascii.toLower(char);
        const word = (lower >= 'a' and lower <= 'z') or (lower >= '0' and lower <= '9');
        if (!word) {
            gap = len > 0;
            continue;
        }
        if (gap) {
            if (len + 2 > buffer.len) break;
            buffer[len] = '-';
            len += 1;
            gap = false;
        }
        if (len == buffer.len) break;
        buffer[len] = lower;
        len += 1;
    }
    return buffer[0..len];
}

/// What the parts rooted at `roots` (indexes into `p.steps`) make for the
/// plan: a branch is its step and every step that feeds it, and each root
/// step runs whole, as in `p`. A root that feeds another root makes what
/// that one's branch uses of it and the rest of its step, so a root the
/// other branches use up adds nothing. Each root makes the items it is the
/// default for. Planning these goals with the plan's factory (`planWith`,
/// with `p.supply` and `p.feeds`) plans exactly the union of those
/// branches.
pub fn partGoals(arena: Allocator, c: Catalog, d: resolve.Defaults, p: Plan, roots: []const u32) (Error || error{NotPositive})![]const ItemRate {
    const step_of = try arena.alloc(?u32, c.items.len);
    @memset(step_of, null);
    for (p.steps, 0..) |step, index| for (step.makes) |item| {
        step_of[item] = @intCast(index);
    };
    // How many roots' branches hold each step: a step feeds the steps that
    // use what it makes, and default recipes never loop, so a root under
    // another is under every root over that one, and counts more.
    const over = try arena.alloc(u32, p.steps.len);
    @memset(over, 0);
    var unique: std.ArrayList(u32) = .empty;
    var stack: std.ArrayList(u32) = .empty;
    for (roots) |root| {
        if (std.mem.findScalar(u32, unique.items, root) != null) continue;
        try unique.append(arena, root);
        var seen = try std.bit_set.Dynamic.initEmpty(arena, p.steps.len);
        try stack.append(arena, root);
        while (stack.pop()) |at| {
            for (try flows(arena, c, p.steps[at], .inputs)) |input| {
                const feeder = step_of[input.item] orelse continue;
                if (seen.isSet(feeder)) continue;
                seen.set(feeder);
                over[feeder] += 1;
                try stack.append(arena, feeder);
            }
        }
    }
    const Order = struct {
        fn less(counts: []const u32, x: u32, y: u32) bool {
            return counts[x] < counts[y];
        }
    };
    std.mem.sort(u32, unique.items, @as([]const u32, over), Order.less);
    // Top roots run whole for their own items. Each root under them, from
    // the top down, adds what its step makes beyond what the branches over
    // it use: then it runs whole too, and the roots under it see that.
    var goals: std.ArrayList(ItemRate) = .empty;
    const supply = try withFeeds(arena, p.supply, p.fed);
    for (unique.items) |root| {
        const step = p.steps[root];
        var share: Rational = .zero;
        if (goals.items.len > 0) {
            const so_far = try resolve.goalsWith(arena, c, d, goals.items, supply);
            for (so_far.runs) |run| {
                if (run.recipe == step.recipe) share = run.machines;
            }
        }
        const rest = try step.exact.sub(share);
        if (!rest.isPositive()) continue;
        const recipe = c.recipes[step.recipe];
        for (step.makes) |item| {
            var rate: Rational = .zero;
            for (recipe.outputs) |output| {
                if (output.item == item) rate = try rate.add(try rest.mul(try recipe.perMinute(output.amount)));
            }
            if (rate.isPositive()) try goals.append(arena, .{ .item = item, .per_minute = rate });
        }
    }
    return goals.items;
}

/// The steps of `p` as a built line records them: each recipe, its whole
/// machines, and their clock. Overflow when a step has more machines than
/// a line takes, or a clock whose percent passes what fac computes.
pub fn builtSteps(arena: Allocator, p: Plan) Error![]const state.BuiltStep {
    const steps = try arena.alloc(state.BuiltStep, p.steps.len);
    for (p.steps, steps) |step, *out| {
        _ = try step.whole.clock.mul(.int(100));
        if (step.whole.count > state.max_step_machines) return error.Overflow;
        out.* = .{ .recipe = step.recipe, .machines = std.math.cast(u32, step.whole.count) orelse return error.Overflow, .clock = step.whole.clock };
    }
    return steps;
}

/// Whole machines in the plan, by machine index, every step and
/// extractor counted; machines the plan does not use are left out.
pub const MachineCount = struct { machine: MachineIndex, count: u64 };

pub fn machineCounts(arena: Allocator, c: Catalog, p: Plan) Allocator.Error![]MachineCount {
    const counts = try arena.alloc(u64, c.machines.len);
    @memset(counts, 0);
    for (p.steps) |step| counts[c.recipes[step.recipe].machine] += step.whole.count;
    for (p.extraction) |e| counts[e.machine] += e.whole.count;
    var list: std.ArrayList(MachineCount) = .empty;
    for (counts, 0..) |count, machine| {
        if (count > 0) try list.append(arena, .{ .machine = @intCast(machine), .count = count });
    }
    return list.items;
}

const testing = std.testing;

test "whole machines: 2.4 Constructors are 3 at 80%" {
    const w = try Whole.of(try .init(12, 5));
    try testing.expectEqual(@as(u64, 3), w.count);
    try testing.expectEqual(try Rational.init(4, 5), w.clock);
    try testing.expectEqual(Whole{ .count = 2, .clock = .one }, try Whole.of(.int(2)));
    try testing.expectEqual(Whole{ .count = 1, .clock = try .init(1, 1000) }, try Whole.of(try .init(1, 1000)));
    try testing.expectEqual(Whole{ .count = 0, .clock = .zero }, try Whole.of(.zero));
}

test "property: whole machines do exactly the work, at most 100%, and are the fewest" {
    var prng: std.Random.DefaultPrng = .init(0x91A4_0001);
    const random = prng.random();
    for (0..10000) |_| {
        const exact = try Rational.init(random.intRangeAtMost(i64, 1, 1 << 30), random.intRangeAtMost(i64, 1, 1 << 20));
        const w = try Whole.of(exact);
        const count = Rational.int(@intCast(w.count));
        // n * clock == exact, 0 < clock <= 1.
        try testing.expect((try count.mul(w.clock)).eql(exact));
        try testing.expect(w.clock.isPositive() and w.clock.order(.one) != .gt);
        // One machine fewer would need more than 100%.
        try testing.expect((try count.sub(.one)).order(exact) == .lt);
    }
}

test "lines: the slowest belt or pipe that carries a flow, or lines of the fastest allowed" {
    try testing.expectEqual(Line{ .carrier = .belt, .mk = 1, .count = 1 }, try Line.of(.solid, .int(60), null));
    try testing.expectEqual(Line{ .carrier = .belt, .mk = 3, .count = 1 }, try Line.of(.solid, .int(121), null));
    try testing.expectEqual(Line{ .carrier = .belt, .mk = 6, .count = 2 }, try Line.of(.solid, .int(1201), null));
    // The player's fastest is Mk 2: 270 takes three lines of it.
    try testing.expectEqual(Line{ .carrier = .belt, .mk = 2, .count = 3 }, try Line.of(.solid, .int(270), 2));
    try testing.expectEqual(Line{ .carrier = .belt, .mk = 1, .count = 1 }, try Line.of(.solid, try .init(1, 3), 2));
    try testing.expectEqual(Line{ .carrier = .pipe, .mk = 2, .count = 1 }, try Line.of(.liquid, .int(301), null));
    try testing.expectEqual(Line{ .carrier = .pipe, .mk = 1, .count = 2 }, try Line.of(.gas, .int(301), 1));
}

test "property: a line carries its flow, and one fewer would not" {
    var prng: std.Random.DefaultPrng = .init(0x11E_0001);
    const random = prng.random();
    for (0..5000) |_| {
        const rate = try Rational.init(random.intRangeAtMost(i64, 1, 5000 * 7), 7);
        const fluid = random.boolean();
        const speeds: []const i64 = if (fluid) &catalog.pipe_per_minute else &catalog.belt_per_minute;
        const cap: ?u8 = if (random.boolean()) null else random.intRangeAtMost(u8, 1, @intCast(speeds.len));
        const line = try Line.of(if (fluid) .liquid else .solid, rate, cap);
        const speed = Rational.int(speeds[line.mk - 1]);
        try testing.expect((try speed.mul(.int(@intCast(line.count)))).order(rate) != .lt);
        try testing.expect((try speed.mul(.int(@intCast(line.count - 1)))).order(rate) == .lt);
        try testing.expect(line.mk <= cap orelse speeds.len);
        // One line of a slower Mk would not carry it.
        if (line.count == 1 and line.mk > 1) try testing.expect(Rational.int(speeds[line.mk - 2]).order(rate) == .lt);
    }
}

/// For tests here and in `suggest.zig`. A small world: ore mined on nodes, water pumped, ingots, rods, and
/// plates from both, and a gift no recipe makes. Every cycle is 60 s, so
/// per cycle is per minute.
pub const Fixture = struct {
    pub const ingot = 0;
    pub const ore = 1;
    pub const plate = 2;
    pub const rod = 3;
    pub const water = 4;
    pub const gift = 5;
    pub const ornament = 6;
    pub const gas = 7;

    fn item(key: []const u8, name: []const u8, form: catalog.Form, raw: bool) catalog.Item {
        return .{ .key = key, .name = name, .description = "", .form = form, .raw = raw, .sink_points = null };
    }

    /// Sorted by key, as every catalog list is.
    pub const items = [_]catalog.Item{
        item("Desc_AIngot_C", "Ingot", .solid, false),       item("Desc_BOre_C", "Ore", .solid, true),
        item("Desc_CPlate_C", "Plate", .solid, false),       item("Desc_DRod_C", "Rod", .solid, false),
        item("Desc_EWater_C", "Water", .liquid, true),       item("Desc_FGift_C", "Gift", .solid, false),
        item("Desc_GOrnament_C", "Ornament", .solid, false), item("Desc_HGas_C", "Gas", .gas, true),
    };

    fn amount(i: ItemIndex, n: i64) catalog.Amount {
        return .{ .item = i, .amount = .int(n) };
    }

    fn recipe(key: []const u8, machine: MachineIndex, inputs: []const catalog.Amount, outputs: []const catalog.Amount) catalog.Recipe {
        return .{ .key = key, .name = key[7 .. key.len - 2], .machine = machine, .duration = .int(60), .inputs = inputs, .outputs = outputs, .alternate = std.mem.startsWith(u8, key, "Recipe_Alternate_"), .power = null };
    }

    pub const recipes = [_]catalog.Recipe{
        recipe("Recipe_Alternate_Rod_C", 1, &.{amount(ore, 2)}, &.{amount(rod, 1)}),
        recipe("Recipe_Ingot_C", 0, &.{amount(ore, 30)}, &.{amount(ingot, 30)}),
        recipe("Recipe_Ornament_C", 1, &.{amount(gift, 1)}, &.{amount(ornament, 1)}),
        recipe("Recipe_Plate_C", 1, &.{ amount(ingot, 15), amount(rod, 5), amount(water, 60) }, &.{amount(plate, 10)}),
        recipe("Recipe_Rod_C", 1, &.{amount(ingot, 15)}, &.{amount(rod, 15)}),
    };

    pub const machines = [_]catalog.Machine{
        .{ .key = "Build_A_Smelter_C", .name = "Smelter", .description = "", .power = .int(4), .kind = .{ .manufacturer = .{ .variable_power = false } } },
        .{ .key = "Build_B_Constructor_C", .name = "Constructor", .description = "", .power = .int(4), .kind = .{ .manufacturer = .{ .variable_power = false } } },
        // 60 ore a minute on a normal node.
        .{ .key = "Build_C_Miner_C", .name = "Miner", .description = "", .power = .int(5), .kind = .{ .extractor = .{ .site = .node, .cycle = .one, .per_cycle = .one, .resources = &.{ore} } } },
        // Faster, so never the one a plan picks.
        .{ .key = "Build_D_MinerMk2_C", .name = "Miner Mk2", .description = "", .power = .int(15), .kind = .{ .extractor = .{ .site = .node, .cycle = .one, .per_cycle = .int(2), .resources = &.{ore} } } },
        .{ .key = "Build_E_Pump_C", .name = "Pump", .description = "", .power = .int(20), .kind = .{ .extractor = .{ .site = .water, .cycle = .one, .per_cycle = .int(2), .resources = &.{water} } } },
        .{ .key = "Build_F_Well_C", .name = "Well", .description = "", .power = .zero, .kind = .{ .extractor = .{ .site = .well, .cycle = .one, .per_cycle = .one, .resources = &.{gas} } } },
    };

    fn node(id: []const u8, resource: ItemIndex, purity: catalog.Purity, x_m: i32, well: ?catalog.WellIndex) catalog.Node {
        return .{ .id = id, .resource = resource, .purity = purity, .well = well, .position = .{ .x = x_m * 100, .y = 0, .z = 0 } };
    }

    /// Ore: an impure node 100 m east, a normal one 200 m, and a pure one
    /// 1000 m; gas on two satellites of one well.
    pub const map: catalog.Map = .{
        .nodes = &.{
            node("A", ore, .impure, 100, null),
            node("B", ore, .normal, 200, null),
            node("C", ore, .pure, 1000, null),
            node("D", gas, .normal, 300, 0),
            node("E", gas, .pure, 310, 0),
        },
        .wells = &.{"core"},
        .version = "test",
    };

    pub const World = struct { c: Catalog, d: resolve.Defaults };

    pub fn world(arena: Allocator) !World {
        const c: Catalog = try .init(arena, &items, &recipes, &machines);
        var diagnostic: resolve.Defaults.Diagnostic = .{};
        return .{ .c = c, .d = try resolve.Defaults.init(arena, c, &diagnostic) };
    }

    pub fn planned(arena: Allocator, s: state.State, target: ItemIndex, rate: Rational) !Plan {
        const w = try world(arena);
        return plan(arena, w.c, w.d, map, s, target, rate);
    }

    pub fn plannedGoals(arena: Allocator, s: state.State, goals: []const ItemRate) !Plan {
        const w = try world(arena);
        return planGoals(arena, w.c, w.d, map, s, goals);
    }
};

test "a plan with no state: whole machines, the richest nodes, water, power" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    // 10 plates: 1 Constructor; 5 rods: 1/3 Constructor; 15 + 5 ingots:
    // 2/3 Smelter; 20 ore: a sixth of the pure node; 60 water: half a pump.
    const p = try F.planned(a, .{}, F.plate, .int(10));
    try testing.expectEqual(@as(usize, 3), p.steps.len);
    const Expected = struct { []const u8, u64, Rational };
    for ([_]Expected{
        .{ "Recipe_Plate_C", 1, .one },
        .{ "Recipe_Rod_C", 1, try .init(1, 3) },
        .{ "Recipe_Ingot_C", 1, try .init(2, 3) },
    }, p.steps) |want, step| {
        try testing.expectEqualStrings(want[0], F.recipes[step.recipe].key);
        try testing.expectEqual(want[1], step.whole.count);
        try testing.expectEqual(want[2], step.whole.clock);
    }
    try testing.expectEqual(@as(usize, 2), p.extraction.len);
    const ore = p.extraction[0];
    try testing.expectEqual(catalog.Site.node, ore.site);
    try testing.expectEqualStrings("Miner", F.machines[ore.machine].name);
    try testing.expectEqual(Scope.map, ore.scope);
    try testing.expectEqual(@as(usize, 0), ore.nodes.len);
    // 20 ore a minute on the one pure node, the richest: 120 at 1/6.
    try testing.expectEqual(catalog.PurityCounts{ .pure = 1 }, ore.assumed);
    try testing.expectEqual(Whole{ .count = 1, .clock = try .init(1, 6) }, ore.whole);
    // The whole map: 30 + 60 + 120 with the slowest miner.
    try testing.expectEqual(Rational.int(210), ore.available.?);
    const water = p.extraction[1];
    try testing.expectEqual(Scope.unlimited, water.scope);
    try testing.expectEqual(Whole{ .count = 1, .clock = try .init(1, 2) }, water.whole);
    // Power: 4 * (1 + 1/3 + 2/3) + 5/6 + 20/2.
    try testing.expectEqual(try Rational.init(113, 6), p.power);
    // No budget, so only the map's ore limit, and it fits.
    try testing.expectEqual(@as(usize, 1), p.limits.len);
    try testing.expect(p.fits());
}

test "with a tier, each machine the plan builds is a limit, binding above it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    var w = try F.world(a);
    const at = struct {
        fn tier(t: u8) ?catalog.Unlock {
            return .{ .tier = t, .milestone = "M" };
        }
    };
    // Smelter, Constructor, Miner, Miner Mk2, Pump, and a Well fac has no
    // unlock for.
    w.c.unlocks = &.{ at.tier(0), at.tier(1), at.tier(0), at.tier(4), at.tier(3), null };

    // No tier in the state: no tier limits.
    const free = try plan(a, w.c, w.d, F.map, .{}, F.plate, .int(10));
    for (free.limits) |limit| try testing.expect(limit.kind != .tier);

    // At tier 2 the plate's Smelter, Constructor, Miner, and Pump are each
    // a limit, in machine order after the ore; only the Pump binds. The
    // Miner Mk2 is not built, so it is no limit.
    const low = try plan(a, w.c, w.d, F.map, .{ .tier = 2 }, F.plate, .int(10));
    try testing.expect(!low.fits());
    try testing.expectEqual(@as(usize, 5), low.limits.len);
    try testing.expectEqual(low.limits[0].kind, .supply);
    const Expected = struct { MachineIndex, i64, bool };
    for ([_]Expected{ .{ 0, 0, false }, .{ 1, 1, false }, .{ 2, 0, false }, .{ 4, 3, true } }, low.limits[1..]) |want, limit| {
        try testing.expectEqual(limit.kind, .tier);
        try testing.expectEqual(want[0], limit.machine.?);
        try testing.expectEqual(Rational.int(want[1]), limit.needed);
        try testing.expectEqual(Rational.int(2), limit.available);
        try testing.expectEqual(want[2], limit.binding());
    }
    // At the Pump's tier it fits.
    try testing.expect((try plan(a, w.c, w.d, F.map, .{ .tier = 3 }, F.plate, .int(10))).fits());

    // Gas from the Well, which fac has no unlock for, is not checked.
    const gas = try plan(a, w.c, w.d, F.map, .{ .tier = 0 }, F.gas, .int(1));
    for (gas.limits) |limit| try testing.expect(limit.kind != .tier or limit.machine.? != 5);
}

test "a power budget binds exactly when the plan needs more" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    const tight = try F.planned(a, .{ .power = .int(18) }, F.plate, .int(10));
    try testing.expect(!tight.fits());
    try testing.expectEqual(tight.limits[0].kind, .power);
    try testing.expectEqual(try Rational.init(113, 6), tight.limits[0].needed);
    try testing.expectEqual(Rational.int(18), tight.limits[0].available);
    // Exactly the need fits.
    try testing.expect((try F.planned(a, .{ .power = try .init(113, 6) }, F.plate, .int(10))).fits());
}

test "nodes in reach: richest first, then claimed, then nearest; short of ore binds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    // 250 m of the origin reaches the impure and normal nodes: 90 ore.
    const near: state.State = .{ .origin = .{ .x = 0, .y = 0 }, .radius = 25000 };
    const small = try F.planned(a, near, F.ore, .int(50));
    const e = small.extraction[0];
    try testing.expectEqual(Scope.reach, e.scope);
    try testing.expectEqual(Rational.int(90), e.available.?);
    // The normal node alone covers 50, at 5/6 clock.
    try testing.expectEqual(@as(usize, 1), e.nodes.len);
    try testing.expectEqualStrings("B", F.map.nodes[e.nodes[0].node].id);
    try testing.expectEqual(@as(?u128, 20000 * 20000), e.nodes[0].distance_squared);
    try testing.expectEqual(Whole{ .count = 1, .clock = try .init(5, 6) }, e.whole);
    try testing.expect(small.fits());

    // 80 takes both, at 8/9.
    const both = try F.planned(a, near, F.ore, .int(80));
    try testing.expectEqual(@as(usize, 2), both.extraction[0].nodes.len);
    try testing.expectEqual(try Rational.init(8, 9), both.extraction[0].whole.clock);

    // 100 is more than the reach gives: every node at 100%, and it binds.
    const short = try F.planned(a, near, F.ore, .int(100));
    try testing.expect(!short.fits());
    try testing.expectEqual(Whole{ .count = 2, .clock = .one }, short.extraction[0].whole);
    const limit = short.limits[0];
    try testing.expectEqual(F.ore, limit.resource.?);
    try testing.expectEqual(Rational.int(100), limit.needed);
    try testing.expectEqual(Rational.int(90), limit.available);

    // Claiming the far pure node brings it into reach; it goes first.
    const claimed: state.State = .{ .origin = .{ .x = 0, .y = 0 }, .radius = 25000, .claimed = &.{2} };
    const far = try F.planned(a, claimed, F.ore, .int(100));
    try testing.expect(far.fits());
    try testing.expectEqual(@as(usize, 1), far.extraction[0].nodes.len);
    try testing.expect(far.extraction[0].nodes[0].claimed);
    try testing.expectEqual(Rational.int(210), far.extraction[0].available.?);

    // No reach: the claimed node first, then the map's other nodes,
    // richest first, only as many as it has.
    const assumed = try F.planned(a, .{ .claimed = &.{0} }, F.ore, .int(100));
    const x = assumed.extraction[0];
    try testing.expectEqual(@as(usize, 1), x.nodes.len);
    try testing.expectEqual(catalog.PurityCounts{ .pure = 1 }, x.assumed);
    // 30 + 120 = 150 at 100: a 2/3 clock on two miners.
    try testing.expectEqual(Whole{ .count = 2, .clock = try .init(2, 3) }, x.whole);
    try testing.expectEqual(try Rational.init(4, 3), x.exact);
    // 200: the one pure node, then the one normal node, then the impure.
    const all = (try F.planned(a, .{}, F.ore, .int(200))).extraction[0];
    try testing.expectEqual(catalog.PurityCounts{ .impure = 1, .normal = 1, .pure = 1 }, all.assumed);
    try testing.expectEqual(Whole{ .count = 3, .clock = try .init(20, 21) }, all.whole);

    // More than the whole map gives binds, with the map as its scope.
    const huge = try F.planned(a, .{}, F.ore, .int(300));
    try testing.expect(!huge.fits());
    try testing.expectEqual(Scope.map, huge.limits[0].scope.?);
    // Every node, and no more: 3 miners at 100%.
    try testing.expectEqual(Whole{ .count = 3, .clock = .one }, huge.extraction[0].whole);

    // An origin with nothing in reach: no extractors, and it binds.
    const none = try F.planned(a, .{ .origin = .{ .x = -500000, .y = 0 }, .radius = 100 }, F.ore, .int(1));
    try testing.expectEqual(Whole{ .count = 0, .clock = .zero }, none.extraction[0].whole);
    try testing.expectEqual(Rational.zero, none.limits[0].available);
    try testing.expect(!none.fits());
}

test "a line reaches along itself: the radius is from the line, not the origin" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    // 50 m of the origin reaches no ore; a line 1000 m east, 50 m wide
    // either side, reaches all three nodes, and takes the pure one first.
    const circle: state.State = .{ .origin = .{ .x = 0, .y = 0 }, .radius = 5000 };
    try testing.expectEqual(Rational.zero, (try F.planned(a, circle, F.ore, .int(50))).extraction[0].available.?);
    var line = circle;
    line.toward = .{ .x = 100000, .y = 0 };
    const along = try F.planned(a, line, F.ore, .int(100));
    const e = along.extraction[0];
    try testing.expectEqual(Rational.int(210), e.available.?);
    try testing.expect(along.fits());
    try testing.expectEqualStrings("C", F.map.nodes[e.nodes[0].node].id);
    // On the line: no spur at all.
    try testing.expectEqual(std.math.Order.eq, e.nodes[0].reach_distance.?.order(.{ .num = 0, .den = 1 }));
    // West, the line runs away from every node, which lie behind it.
    line.toward = .{ .x = -100000, .y = 0 };
    try testing.expectEqual(Rational.zero, (try F.planned(a, line, F.ore, .int(50))).extraction[0].available.?);
    // Short of the far node: a line 300 m east reaches the two near ones,
    // and the pure one is 700 m past its end.
    line.toward = .{ .x = 30000, .y = 0 };
    try testing.expectEqual(Rational.int(90), (try F.planned(a, line, F.ore, .int(50))).extraction[0].available.?);
    // Purity still comes before the line: north-east, A (100 m east) is 71
    // m from the line and B (200 m east) 141 m, both inside 150 m, and the
    // richer B goes first.
    line.radius = 15000;
    line.toward = .{ .x = 100000, .y = -100000 };
    const slant = (try F.planned(a, line, F.ore, .int(80))).extraction[0];
    try testing.expectEqual(@as(usize, 2), slant.nodes.len);
    try testing.expectEqualStrings("B", F.map.nodes[slant.nodes[0].node].id);
}

test "nodes alike go nearest the line first, though farther from the origin" {
    const F = Fixture;
    // Two normal nodes: one 900 m out on the line's way and 10 m off it,
    // one 100 m from the origin and 80 m off the line.
    const map: catalog.Map = .{
        .nodes = &.{
            .{ .id = "far", .resource = F.ore, .purity = .normal, .well = null, .position = .{ .x = 90000, .y = 1000, .z = 0 } },
            .{ .id = "near", .resource = F.ore, .purity = .normal, .well = null, .position = .{ .x = 6000, .y = 8000, .z = 0 } },
        },
        .wells = &.{},
        .version = "test",
    };
    const s: state.State = .{ .origin = .{ .x = 0, .y = 0 }, .toward = .{ .x = 100000, .y = 0 }, .radius = 10000 };
    var used: [2]UsedNode = undefined;
    for (&used, map.nodes, 0..) |*u, n, i| u.* = .{
        .node = @intCast(i),
        .claimed = false,
        .distance_squared = n.position.horizontalDistanceSquared(.{ .x = 0, .y = 0, .z = 0 }),
        .reach_distance = reachDistance(s, n.position),
        .per_minute = .int(60),
    };
    try testing.expect(lessUsed(map, used[0], used[1]));
    try testing.expect(!lessUsed(map, used[1], used[0]));
    // With no line, the circle puts the near one first.
    var round = s;
    round.toward = null;
    for (&used, map.nodes) |*u, n| u.reach_distance = reachDistance(round, n.position);
    try testing.expect(lessUsed(map, used[1], used[0]));
}

test "property: no point outside a reach's box is within its radius of the line" {
    var prng: std.Random.DefaultPrng = .init(0xB0C5_0001);
    const random = prng.random();
    const span = 1_000_000;
    for (0..20_000) |_| {
        const o: state.MapPoint = .{ .x = random.intRangeAtMost(i32, -span, span), .y = random.intRangeAtMost(i32, -span, span) };
        const toward: ?state.MapPoint = if (random.boolean()) .{ .x = random.intRangeAtMost(i32, -span, span), .y = random.intRangeAtMost(i32, -span, span) } else null;
        const radius = random.uintAtMost(u32, 100_000);
        const s: state.State = .{ .origin = o, .toward = toward, .radius = radius };
        const box: Box = .around(s, radius);
        // Half the points anywhere, half near the box's edge.
        const near: i32 = @intCast(radius + 1000);
        const p: catalog.Position = if (random.boolean())
            .{ .x = random.intRangeAtMost(i32, -span, span), .y = random.intRangeAtMost(i32, -span, span), .z = 0 }
        else
            .{ .x = o.x + random.intRangeAtMost(i32, -near, near), .y = o.y + random.intRangeAtMost(i32, -near, near), .z = 0 };
        if (!box.holds(p)) try testing.expect(!reachDistance(s, p).?.within(radius));
        // The line's own ends are in the box.
        try testing.expect(box.holds(.{ .x = o.x, .y = o.y, .z = 0 }));
    }
}

test "property: a line of one point plans as the circle does" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const F = Fixture;
    var prng: std.Random.DefaultPrng = .init(0x7041d);
    const random = prng.random();
    for (0..500) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var s: state.State = .{
            .origin = .{ .x = random.intRangeAtMost(i32, -50000, 150000), .y = random.intRangeAtMost(i32, -20000, 20000) },
            .radius = random.uintAtMost(u32, 120000),
        };
        const rate = try Rational.init(random.intRangeAtMost(i64, 1, 300), random.intRangeAtMost(i64, 1, 6));
        const round = try F.planned(a, s, F.ore, rate);
        s.toward = s.origin;
        const point = try F.planned(a, s, F.ore, rate);
        try testing.expectEqual(round.extraction[0].nodes.len, point.extraction[0].nodes.len);
        for (round.extraction[0].nodes, point.extraction[0].nodes) |x, y| try testing.expectEqual(x.node, y.node);
        try testing.expect(round.extraction[0].available.?.eql(point.extraction[0].available.?));
        try testing.expect(round.power.eql(point.power));
    }
}

test "a built line's power and nodes are spent: the next plan gets what is left" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    // In reach: the impure node A (30) and the normal node B (60). A line
    // built on B, drawing 10 MW of a 20 MW budget.
    const line: state.Built = .{ .goals = &.{.{ .item = F.ore, .per_minute = .int(50) }}, .power = .int(10), .nodes = &.{1} };
    const built: state.State = .{ .power = .int(20), .origin = .{ .x = 0, .y = 0 }, .radius = 25000, .built = &.{line}, .occupied = &.{1} };
    const p = try F.planned(a, built, F.ore, .int(20));
    // B is taken, so the 20 ore come from A, at 2/3 clock.
    const e = p.extraction[0];
    try testing.expectEqual(@as(usize, 1), e.nodes.len);
    try testing.expectEqualStrings("A", F.map.nodes[e.nodes[0].node].id);
    try testing.expectEqual(Rational.int(30), e.available.?);
    // 10 MW left of 20: the plan's 10/3 MW fits.
    try testing.expectEqual(Rational.int(10), p.limits[0].available);
    try testing.expect(p.fits());
    // 40 ore: more than A gives, and B is not offered.
    const short = try F.planned(a, built, F.ore, .int(40));
    try testing.expect(!short.fits());
    try testing.expectEqual(Rational.int(30), short.limits[1].available);
    // Nor do suggestions count it: the radius reaches out to C, 1000 m,
    // not to B at 200 m, and C is the node to claim.
    const reach_lift = try suggest(a, (try F.world(a)).c, (try F.world(a)).d, F.map, built, short);
    try testing.expectEqual(@as(?u32, 100000), reach_lift.radius);
    try testing.expectEqual(Rational.int(210 - 60), reach_lift.supply[0].map_per_minute);
    try testing.expectEqual(@as(usize, 1), reach_lift.supply[0].claim.len);
    try testing.expectEqualStrings("C", F.map.nodes[reach_lift.supply[0].claim[0].node].id);
    // A line that draws the whole budget, or more, leaves none.
    var over = built;
    over.built = &.{.{ .goals = line.goals, .power = .int(25), .nodes = &.{} }};
    over.occupied = &.{};
    const none = try F.planned(a, over, F.ore, .int(1));
    try testing.expectEqual(Rational.zero, none.limits[0].available);
    try testing.expect(!none.fits());
    // Without a reach, the map's other nodes are counted without B: the
    // pure node C, then A.
    const map_wide = try F.planned(a, .{ .built = &.{line}, .occupied = &.{1} }, F.ore, .int(130));
    try testing.expectEqual(catalog.PurityCounts{ .pure = 1, .impure = 1 }, map_wide.extraction[0].assumed);
    try testing.expectEqual(Rational.int(150), map_wide.extraction[0].available.?);
    // The suggested budget keeps the built line's power: 10 MW more than
    // the plan's own.
    const w = try F.world(a);
    var tight = built;
    tight.power = .int(11);
    const small = try F.planned(a, tight, F.ore, .int(20));
    try testing.expect(!small.fits());
    const lift = try suggest(a, w.c, w.d, F.map, tight, small);
    try testing.expectEqual(try (try ceilScaled(small.power)).add(.int(10)), lift.power.?);
}

test "a built line's extractor below 100% leaves the rest of its node to other factories' plans" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    // 30 ingots a minute on the normal node B (60 ore at 100%): its miner
    // runs at half, so B leaves 30 ore unmined.
    const here: state.MapPoint = .{ .x = 0, .y = 0 };
    const ingots: []const state.Goal = &.{.{ .item = F.ingot, .per_minute = .int(30) }};
    const steps: []const state.BuiltStep = &.{.{ .recipe = 1, .machines = 1, .clock = .one }};
    const line: state.Built = .{ .goals = ingots, .origin = here, .power = .int(4), .nodes = &.{1}, .steps = steps };
    const s: state.State = .{ .origin = here, .radius = 25000, .built = &.{line}, .occupied = &.{1} };

    // 20 ingots: another factory here, its goals not the line's.
    const small = try F.planned(a, s, F.ingot, .int(20));
    try testing.expect(small.fits());
    try testing.expectEqual(@as(usize, 1), small.fed.len);
    try testing.expect(small.fed[0].mined);
    try testing.expectEqual(Rational.int(20), small.fed[0].per_minute);
    try testing.expect(state.sameGoals(ingots, small.fed[0].from));
    // No extractor of its own, and B's miner draws more for it: 5 MW at
    // 100% for 60 ore, so 20 ore is 5/3 MW, beside the smelter's 8/3.
    try testing.expectEqual(@as(usize, 0), small.extraction.len);
    try testing.expectEqual(Rational.int(13).div(.int(3)) catch unreachable, small.power);

    // More than B leaves: its 30 first, then A (impure, 30) for the rest.
    const more = try F.planned(a, s, F.ingot, .int(50));
    try testing.expect(more.fits());
    try testing.expectEqual(Rational.int(30), more.fed[0].per_minute);
    try testing.expectEqual(@as(usize, 1), more.extraction[0].nodes.len);
    try testing.expectEqualStrings("A", F.map.nodes[more.extraction[0].nodes[0].node].id);

    // A line that takes it already leaves none for the next.
    const takes: []const state.Free = &.{.{ .items = &.{.{ .item = F.ore, .per_minute = .int(30) }}, .from = ingots, .at = here }};
    const taker: state.Built = .{ .goals = &.{.{ .item = F.ingot, .per_minute = .int(31) }}, .origin = here, .power = .int(4), .nodes = &.{}, .steps = steps, .takes = takes };
    var taken = s;
    taken.built = &.{ line, taker };
    try testing.expectEqual(@as(usize, 0), (try F.planned(a, taken, F.ingot, .int(20))).fed.len);

    // Out of reach (B is 200 m away), passed, or the same factory's own
    // plan: none.
    var near = s;
    near.radius = 15000;
    try testing.expectEqual(@as(usize, 0), (try F.planned(a, near, F.ingot, .int(20))).fed.len);
    var passing = s;
    passing.built = &.{.{ .goals = ingots, .origin = here, .power = .int(4), .nodes = &.{1}, .steps = steps, .choices = .{ .passed = &.{F.ore} } }};
    try testing.expectEqual(@as(usize, 0), (try F.planned(a, passing, F.ingot, .int(20))).fed.len);
    try testing.expectEqual(@as(usize, 0), (try F.planned(a, s, F.ingot, .int(30))).fed.len);
    // Not taken from the world's belts: the world's balance counts no
    // ore taken in.
    const part = try @import("balance.zig").of(a, (try F.world(a)).d, small);
    try testing.expectEqual(@as(usize, 0), part.takes.len);
}

test "property: a built line's nodes plan as if gone from the map, and its power as if gone from the budget" {
    var world_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer world_arena.deinit();
    const F = Fixture;
    const w = try F.world(world_arena.allocator());
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0xB017_0001);
    const random = prng.random();
    const nodes = F.map.nodes;
    for (0..3000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        // Random nodes built on and claimed, a reach or none, a budget or none.
        var occupied: std.ArrayList(state.NodeIndex) = .empty;
        var claimed: std.ArrayList(state.NodeIndex) = .empty;
        var kept: std.ArrayList(catalog.Node) = .empty;
        var kept_claimed: std.ArrayList(state.NodeIndex) = .empty;
        for (nodes, 0..) |node, index| {
            const claim = random.boolean();
            if (claim) try claimed.append(a, @intCast(index));
            if (random.uintLessThan(u8, 3) == 0) {
                try occupied.append(a, @intCast(index));
                continue;
            }
            if (claim) try kept_claimed.append(a, @intCast(kept.items.len));
            try kept.append(a, node);
        }
        const built_power = Rational.int(random.uintAtMost(u8, 40));
        const budget: ?Rational = if (random.boolean()) .int(random.uintAtMost(u8, 60)) else null;
        const reach = random.boolean();
        var with: state.State = .{
            .power = budget,
            .claimed = claimed.items,
            .built = &.{.{ .goals = &.{.{ .item = F.plate, .per_minute = .one }}, .power = built_power, .nodes = occupied.items }},
            .occupied = occupied.items,
        };
        var without: state.State = .{
            .power = if (budget) |b| (if (built_power.order(b) == .lt) try b.sub(built_power) else .zero) else null,
            .claimed = kept_claimed.items,
        };
        if (reach) {
            const radius = random.uintAtMost(u32, 150_000);
            with.origin = .{ .x = 0, .y = 0 };
            with.radius = radius;
            without.origin = with.origin;
            without.radius = radius;
        }
        const target = ([_]ItemIndex{ F.ore, F.gas, F.plate })[random.uintLessThan(usize, 3)];
        const rate = Rational.int(random.intRangeAtMost(i64, 1, 250));
        const map: catalog.Map = .{ .nodes = kept.items, .wells = F.map.wells, .version = F.map.version };
        const p = try plan(a, w.c, w.d, F.map, with, target, rate);
        const q = try plan(a, w.c, w.d, map, without, target, rate);
        try testing.expect(p.power.eql(q.power));
        try testing.expectEqual(p.fits(), q.fits());
        try testing.expectEqual(p.limits.len, q.limits.len);
        for (p.limits, q.limits) |x, y| {
            try testing.expect(x.needed.eql(y.needed) and x.available.eql(y.available));
        }
        for (p.extraction, q.extraction) |x, y| {
            try testing.expectEqual(x.whole, y.whole);
            try testing.expectEqual(x.assumed, y.assumed);
            try testing.expectEqual(x.nodes.len, y.nodes.len);
            for (x.nodes, y.nodes) |u, v| try testing.expectEqualStrings(nodes[u.node].id, map.nodes[v.node].id);
        }
    }
}

test "a gas from well satellites, and an item no recipe makes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    const gas = try F.planned(a, .{ .origin = .{ .x = 0, .y = 0 }, .radius = 50000 }, F.gas, .int(150));
    const e = gas.extraction[0];
    try testing.expectEqual(catalog.Site.well, e.site);
    // The pure satellite (120) and the normal one (60), at 5/6.
    try testing.expectEqual(@as(usize, 2), e.nodes.len);
    try testing.expectEqualStrings("E", F.map.nodes[e.nodes[0].node].id);
    try testing.expectEqual(Rational.zero, gas.power);

    const gift = try F.planned(a, .{}, F.ornament, .int(2));
    try testing.expectEqual(@as(usize, 0), gift.extraction.len);
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.gift, .per_minute = .int(2) }}, gift.taken_in);
}

test "an extractor whose rate passes i64 is never the slowest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    // The Miner mines so much a cycle that its rate per minute passes
    // i64. The Miner Mk2, the faster one in the game's terms, is then the
    // slowest whose rate fac can compute, and plans the ore.
    var machines = F.machines;
    machines[2].kind.extractor.per_cycle = .int(std.math.maxInt(i64) / 2);
    try testing.expectError(error.Overflow, machines[2].kind.extractor.perMinute());
    const c: Catalog = try .init(a, &F.items, &F.recipes, &machines);
    var diagnostic: resolve.Defaults.Diagnostic = .{};
    const d = try resolve.Defaults.init(a, c, &diagnostic);
    try testing.expectEqual(Choice{ .machine = 3, .site = .node }, (try extractorFor(c, F.map, F.ore)).?);
    const p = try plan(a, c, d, F.map, .{}, F.ore, .int(100));
    try testing.expectEqual(@as(usize, 1), p.extraction.len);
    try testing.expectEqualStrings("Miner Mk2", c.machines[p.extraction[0].machine].name);
    // 240 ore a minute on the pure node: 100 at 5/12, 15 MW at 100%.
    try testing.expectEqual(Whole{ .count = 1, .clock = try .init(5, 12) }, p.extraction[0].whole);
    try testing.expectEqual(try Rational.init(25, 4), p.power);

    // When every extractor of a resource passes i64, fac cannot plan it.
    // Taking the ore in instead would drop its limit: 30 ore in reach
    // would read as fitting 100.
    machines[3].kind.extractor.per_cycle = .int(std.math.maxInt(i64) / 2);
    const none: Catalog = try .init(a, &F.items, &F.recipes, &machines);
    try testing.expectError(error.Overflow, extractorFor(none, F.map, F.ore));
    const near: state.State = .{ .origin = .{ .x = 0, .y = 0 }, .radius = 15000 };
    try testing.expectError(error.Overflow, plan(a, none, try resolve.Defaults.init(a, none, &diagnostic), F.map, near, F.ore, .int(100)));
    // A resource no extractor works is still taken in.
    try testing.expectEqual(@as(?Choice, null), try extractorFor(none, F.map, F.gift));

    // A site whose extractors all pass i64 gives way to the next: with the
    // Pump's rate past i64, a Well that worked water would work it.
    var wells = F.machines;
    wells[4].kind.extractor.per_cycle = .int(std.math.maxInt(i64) / 2);
    wells[5].kind.extractor.resources = &.{ F.water, F.gas };
    const pumpless: Catalog = try .init(a, &F.items, &F.recipes, &wells);
    try testing.expectEqual(Choice{ .machine = 5, .site = .well }, (try extractorFor(pumpless, F.map, F.water)).?);
}

test "the flow tree shows each item's inputs once and refers back after" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    const w = try F.world(a);
    const p = try plan(a, w.c, w.d, F.map, .{ .belt = 1 }, F.plate, .int(10));
    const rows = try flow(a, w.c, w.d, p);
    const Expected = struct { u32, ItemIndex, Rational, bool, Source };
    const expected = [_]Expected{
        .{ 0, F.plate, .int(10), true, .recipe },
        .{ 1, F.ingot, .int(15), true, .recipe },
        .{ 2, F.ore, .int(20), true, .extracted },
        .{ 1, F.rod, .int(5), true, .recipe },
        // Rods' ingots: the ingot row above holds the ingot step.
        .{ 2, F.ingot, .int(5), false, .recipe },
        .{ 1, F.water, .int(60), true, .extracted },
    };
    try testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |want, row| {
        try testing.expectEqual(want[0], row.depth);
        try testing.expectEqual(want[1], row.item);
        try testing.expectEqual(want[2], row.per_minute);
        try testing.expectEqual(want[3], row.first);
        try testing.expectEqual(want[4], row.source);
    }
    // The ingot row says what the whole plan uses: 15 + 5.
    try testing.expectEqual(Rational.int(20), rows[1].total);
    try testing.expect(rows[1].shows_step and !rows[4].shows_step);
    // Water goes by pipe; a belt of the player's Mk 1 carries the rest.
    try testing.expectEqual(Line{ .carrier = .pipe, .mk = 1, .count = 1 }, rows[5].line);
    try testing.expectEqual(Line{ .carrier = .belt, .mk = 1, .count = 1 }, rows[0].line);

    const counts = try machineCounts(a, w.c, p);
    try testing.expectEqualSlices(MachineCount, &.{
        .{ .machine = 0, .count = 1 }, .{ .machine = 1, .count = 2 },
        .{ .machine = 2, .count = 1 }, .{ .machine = 4, .count = 1 },
    }, counts);
}

test "several goals are one plan: what both need is made once, from one extraction" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    // 10 plates use 5 rods; 5 more rods are a goal of their own. One rod
    // step makes all 10 (2/3 Constructor), one ingot step the 15 + 10
    // ingots (5/6 Smelter), one ore extraction the 25 ore.
    const p = try F.plannedGoals(a, .{}, &.{ .{ .item = F.plate, .per_minute = .int(10) }, .{ .item = F.rod, .per_minute = .int(5) } });
    try testing.expectEqual(@as(usize, 3), p.steps.len);
    for ([_]struct { []const u8, Rational }{
        .{ "Recipe_Plate_C", .one },
        .{ "Recipe_Rod_C", try .init(2, 3) },
        .{ "Recipe_Ingot_C", try .init(5, 6) },
    }, p.steps) |want, step| {
        try testing.expectEqualStrings(want[0], F.recipes[step.recipe].key);
        try testing.expectEqual(want[1], step.exact);
    }
    try testing.expectEqual(@as(usize, 2), p.extraction.len);
    try testing.expectEqual(Rational.int(25), p.extraction[0].per_minute);
    // The steps' work adds up, and the 25 ore fit the pure node as the 20
    // and the 5 did alone, so here power adds up too.
    const plates = try F.planned(a, .{}, F.plate, .int(10));
    const rods = try F.planned(a, .{}, F.rod, .int(5));
    try testing.expectEqual(try plates.power.add(rods.power), p.power);

    // The flow: each goal at depth 0, in the order asked; the rod goal
    // refers back to the rods the plates showed first, whose total is 10.
    const w = try F.world(a);
    const rows = try flow(a, w.c, w.d, p);
    const Expected = struct { u32, ItemIndex, Rational, bool };
    const expected = [_]Expected{
        .{ 0, F.plate, .int(10), true },
        .{ 1, F.ingot, .int(15), true },
        .{ 2, F.ore, .int(25), true },
        .{ 1, F.rod, .int(5), true },
        .{ 2, F.ingot, .int(10), false },
        .{ 1, F.water, .int(60), true },
        .{ 0, F.rod, .int(5), false },
    };
    try testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |want, row| {
        try testing.expectEqual(want[0], row.depth);
        try testing.expectEqual(want[1], row.item);
        try testing.expectEqual(want[2], row.per_minute);
        try testing.expectEqual(want[3], row.first);
    }
    try testing.expectEqual(Rational.int(10), rows[3].total);
    try testing.expectEqual(Rational.int(25), rows[1].total);
}

test "unlocked alternates that also make a step's item are listed, not used" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    const p = try F.planned(a, .{ .unlocked = &.{0} }, F.rod, .int(15));
    try testing.expectEqual(@as(usize, 2), p.steps.len);
    try testing.expectEqualStrings("Recipe_Rod_C", F.recipes[p.steps[0].recipe].key);
    try testing.expectEqualSlices(RecipeIndex, &.{0}, p.steps[0].alternates);
    try testing.expectEqual(@as(usize, 0), p.steps[1].alternates.len);
}

test "property: random targets and rates plan without error, and machines cover the work" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x91A4_0002);
    const random = prng.random();
    const F = Fixture;
    for (0..2000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const w = try F.world(a);
        const target = random.uintLessThan(ItemIndex, F.items.len);
        const rate = try Rational.init(random.intRangeAtMost(i64, 1, 3000), random.intRangeAtMost(i64, 1, 60));
        var s: state.State = .{};
        if (random.boolean()) s = .{ .origin = .{ .x = random.intRangeAtMost(i32, -50000, 50000), .y = 0 }, .radius = random.uintAtMost(u32, 200000) };
        const p = try plan(a, w.c, w.d, F.map, s, target, rate);
        for (p.steps) |step| {
            try testing.expect((try Rational.int(@intCast(step.whole.count)).mul(step.whole.clock)).eql(step.exact));
        }
        for (p.extraction) |e| {
            try testing.expect(e.whole.clock.order(.one) != .gt);
            const base = try w.c.machines[e.machine].kind.extractor.perMinute();
            var capacity = Rational.zero;
            for ([_]catalog.Purity{ .impure, .normal, .pure }) |purity| {
                const assumed: i64 = e.assumed.get(purity);
                capacity = try capacity.add(try (try base.mul(purity.multiplier())).mul(.int(assumed)));
            }
            for (e.nodes) |used| capacity = try capacity.add(used.per_minute);
            // The extractors at their clock yield the demand, or all they can.
            if (e.site != .water and e.whole.count > 0) {
                const yield = try capacity.mul(e.whole.clock);
                if (e.whole.clock.eql(.one)) {
                    try testing.expect(yield.order(e.per_minute) != .gt);
                } else {
                    try testing.expect(yield.eql(e.per_minute));
                }
            }
        }
        _ = try flow(a, w.c, w.d, p);
    }
}

test "part ids read as the item's name, the same in any plan" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    const w = try F.world(a);
    try testing.expectEqualStrings("plate", try partId(a, w.c, F.plate));
    try testing.expectEqualStrings("ingot", try partIdOfRecipe(a, w.c, w.d, 1));
    var buffer: [state.max_part_id]u8 = undefined;
    try testing.expectEqualStrings("heavy-modular-frame", slug("Heavy Modular Frame", &buffer));
    try testing.expectEqualStrings("ai-limiter", slug("  AI Limiter!", &buffer));
    try testing.expectEqualStrings("alternate-pure-iron-ingot", slug("Alternate: Pure Iron Ingot", &buffer));
    try testing.expectEqualStrings("", slug("\u{2603}", &buffer));
    try testing.expect(state.isPartId(slug("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx y", &buffer)));
    // Two items whose names read the same take their keys.
    var items = F.items;
    items[F.rod].name = "Plate!";
    const twins: Catalog = try .init(a, &items, &F.recipes, &F.machines);
    try testing.expectEqualStrings("desc-cplate-c", try partId(a, twins, F.plate));
    try testing.expectEqualStrings("desc-drod-c", try partId(a, twins, F.rod));
}

test "a part is its step and the steps that feed it; one another uses up adds nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    const w = try F.world(a);
    const p = try F.planned(a, .{}, F.plate, .int(10));
    // Steps: plate 0, rod 1, ingot 2.
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.rod, .per_minute = .int(5) }}, try partGoals(a, w.c, w.d, p, &.{1}));
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.plate, .per_minute = .int(10) }}, try partGoals(a, w.c, w.d, p, &.{ 1, 0 }));
    // The ingot step alone makes all 20 ingots, for the plates and the rods.
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.ingot, .per_minute = .int(20) }}, try partGoals(a, w.c, w.d, p, &.{2}));
    // With the rods, still all 20: 5 for the rods, 15 that leave the part.
    const both = try partGoals(a, w.c, w.d, p, &.{ 2, 1, 1 });
    try testing.expectEqualSlices(ItemRate, &.{
        .{ .item = F.rod, .per_minute = .int(5) },
        .{ .item = F.ingot, .per_minute = .int(15) },
    }, both);
    const planned = try planWith(a, w.c, w.d, F.map, .{}, both, .{});
    try testing.expectEqual(@as(usize, 2), planned.steps.len);
    for (planned.steps) |step| {
        for (p.steps) |whole| if (whole.recipe == step.recipe) try testing.expect(whole.exact.eql(step.exact));
    }
}

test "a built line records each step, but never more machines than a log reads back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    const steps = try builtSteps(a, try F.planned(a, .{}, F.plate, .int(10)));
    try testing.expectEqual(@as(usize, 3), steps.len);
    // A step past `state.max_step_machines` machines is not logged.
    try testing.expectError(error.Overflow, builtSteps(a, try F.planned(a, .{}, F.plate, .int(1_000_000_000))));
}

test "parts built feed a later plan of the same goals, which plans only the rest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    const w = try F.world(a);
    const goals = [_]ItemRate{.{ .item = F.plate, .per_minute = .int(10) }};
    const whole = try F.plannedGoals(a, .{}, &goals);
    // The rods' branch: 1/3 Constructor of rods, 1/6 Smelter of ingots.
    const part = try planWith(a, w.c, w.d, F.map, .{}, try partGoals(a, w.c, w.d, whole, &.{1}), .{});
    try testing.expectEqual(@as(usize, 2), part.steps.len);
    try testing.expectEqual(try Rational.init(1, 6), part.steps[1].exact);
    const line: state.Built = .{
        .goals = &.{.{ .item = F.plate, .per_minute = .int(10) }},
        .power = .zero,
        .nodes = &.{},
        .parts = &.{"rod"},
        .makes = &.{.{ .item = F.rod, .per_minute = .int(5) }},
        .steps = try builtSteps(a, part),
    };
    const s: state.State = .{ .built = &.{line} };
    const rest = try planGoals(a, w.c, w.d, F.map, s, &goals);
    try testing.expectEqualSlices(u32, &.{0}, rest.built);
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.rod, .per_minute = .int(5) }}, rest.supply);
    // The plates and their 15 ingots are left.
    try testing.expectEqual(@as(usize, 2), rest.steps.len);
    try testing.expectEqual(try Rational.init(1, 2), rest.steps[1].exact);
    const rows = try flow(a, w.c, w.d, rest);
    try testing.expectEqual(Source.built, rows[3].source);
    try testing.expectEqual(F.rod, rows[3].item);
    // Another factory gets nothing from it: other goals, or the same at
    // another rate.
    try testing.expectEqual(@as(usize, 0), (try planGoals(a, w.c, w.d, F.map, s, &.{.{ .item = F.plate, .per_minute = .int(11) }})).built.len);
    // A factory is a place too: the line planned at one origin feeds the
    // plan there, and not the plan of the same goals from another.
    var placed = line;
    placed.origin = .{ .x = 0, .y = 0 };
    try testing.expectEqualSlices(u32, &.{0}, (try planGoals(a, w.c, w.d, F.map, .{ .origin = .{ .x = 0, .y = 0 }, .built = &.{placed} }, &goals)).built);
    const elsewhere = try planGoals(a, w.c, w.d, F.map, .{ .origin = .{ .x = 100, .y = 0 }, .built = &.{placed} }, &goals);
    try testing.expectEqual(@as(usize, 0), elsewhere.built.len);
    try testing.expectEqual(whole.steps.len, elsewhere.steps.len);
    // Suggestions offer no lower rate for the rest: that is another factory.
    try testing.expectEqual(@as(?[]const Rational, null), (try suggest(a, w.c, w.d, F.map, s, rest)).max_rates);
    // Built in full, nothing is left.
    var all = line;
    all.parts = &.{};
    all.makes = null;
    all.steps = try builtSteps(a, whole);
    const done = try planGoals(a, w.c, w.d, F.map, .{ .built = &.{all} }, &goals);
    try testing.expectEqual(@as(usize, 0), done.steps.len + done.extraction.len + done.resolution.surplus.len);
    // A raw goal built in full is made too, by the line's extraction.
    const ore = [_]ItemRate{ .{ .item = F.ore, .per_minute = .int(7) }, .{ .item = F.plate, .per_minute = .int(10) } };
    var with_ore = all;
    with_ore.goals = &.{ .{ .item = F.ore, .per_minute = .int(7) }, .{ .item = F.plate, .per_minute = .int(10) } };
    const none_left = try planGoals(a, w.c, w.d, F.map, .{ .built = &.{with_ore} }, &ore);
    try testing.expectEqual(@as(usize, 0), none_left.steps.len + none_left.extraction.len + none_left.resolution.surplus.len);
}

test "freed output feeds other goals first, never past what is freed, made, or taken by lines built on it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    const w = try F.world(a);
    // A line built for 15 rods a minute, 10 of them freed.
    const rods = [_]ItemRate{.{ .item = F.rod, .per_minute = .int(15) }};
    const line: state.Built = .{ .goals = &.{.{ .item = F.rod, .per_minute = .int(15) }}, .power = .zero, .nodes = &.{}, .steps = try builtSteps(a, try F.plannedGoals(a, .{}, &rods)) };
    const freed: state.Free = .{ .items = &.{.{ .item = F.rod, .per_minute = .int(10) }}, .from = line.goals };
    const s: state.State = .{ .built = &.{line}, .freed = &.{freed} };
    // 10 plates use 5 rods: all from the line, so no rod step.
    const small = try F.plannedGoals(a, s, &.{.{ .item = F.plate, .per_minute = .int(10) }});
    try testing.expectEqual(@as(usize, 1), small.fed.len);
    try testing.expectEqual(Rational.int(5), small.fed[0].per_minute);
    try testing.expect(state.sameGoals(line.goals, small.fed[0].from));
    for (small.steps) |step| try testing.expect(firstOutput(w.c, step.recipe) != F.rod);
    const rows = try flow(a, w.c, w.d, small);
    const rod_row = for (rows) |row| {
        if (row.item == F.rod) break row;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(Source.fed, rod_row.source);
    try testing.expectEqual(Rational.int(5), rod_row.fed);
    try testing.expectEqual(@as(usize, 0), small.resolution.surplus.len);
    try testing.expectEqual(@as(?[]const Rational, null), (try suggest(a, w.c, w.d, F.map, s, small)).max_rates);
    // 30 plates use 15: 10 from the line, the rest planned.
    const big = try F.plannedGoals(a, s, &.{.{ .item = F.plate, .per_minute = .int(30) }});
    try testing.expectEqual(Rational.int(10), big.fed[0].per_minute);
    const rod_step = for (big.steps) |step| {
        if (firstOutput(w.c, step.recipe) == F.rod) break step;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(try Rational.init(1, 3), rod_step.exact);
    // The line's own goals plan only what is not freed: 10 rods again.
    const own = try F.plannedGoals(a, s, &rods);
    try testing.expectEqual(@as(usize, 0), own.fed.len);
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.rod, .per_minute = .int(5) }}, own.supply);
    // Freed past what the line makes, a plan takes only what it makes.
    var over = s;
    over.freed = &.{ freed, .{ .items = &.{.{ .item = F.rod, .per_minute = .int(10) }}, .from = line.goals } };
    try testing.expectEqual(Rational.int(15), (try F.plannedGoals(a, over, &.{.{ .item = F.plate, .per_minute = .int(40) }})).fed[0].per_minute);
    // A line built on it takes 5: 5 are left for the next plan.
    var on_it = line;
    on_it.goals = &.{.{ .item = F.plate, .per_minute = .int(10) }};
    on_it.takes = &.{.{ .items = &.{.{ .item = F.rod, .per_minute = .int(5) }}, .from = line.goals }};
    const taken: state.State = .{ .built = &.{ line, on_it }, .freed = &.{freed} };
    try testing.expectEqual(Rational.int(5), (try F.plannedGoals(a, taken, &.{.{ .item = F.plate, .per_minute = .int(20) }})).fed[0].per_minute);
    // What it takes of one line leaves another line's free whole.
    const other: state.Built = .{ .goals = &.{.{ .item = F.rod, .per_minute = .int(20) }}, .power = .zero, .nodes = &.{}, .steps = try builtSteps(a, try F.plannedGoals(a, .{}, &.{.{ .item = F.rod, .per_minute = .int(20) }})) };
    const two: state.State = .{ .built = &.{ line, other, on_it }, .freed = &.{ freed, .{ .items = &.{.{ .item = F.rod, .per_minute = .int(10) }}, .from = other.goals } } };
    const both = try F.plannedGoals(a, two, &.{.{ .item = F.plate, .per_minute = .int(60) }});
    try testing.expectEqual(@as(usize, 2), both.fed.len);
    try testing.expect(state.sameGoals(line.goals, both.fed[0].from));
    try testing.expectEqual(Rational.int(5), both.fed[0].per_minute);
    try testing.expect(state.sameGoals(other.goals, both.fed[1].from));
    try testing.expectEqual(Rational.int(10), both.fed[1].per_minute);
    // Undone, the line feeds nothing.
    try testing.expectEqual(@as(usize, 0), (try F.plannedGoals(a, .{ .built = &.{line} }, &.{.{ .item = F.plate, .per_minute = .int(10) }})).fed.len);
    // Where a free comes from: the one factory that makes it all.
    const found = try freeFrom(a, w.c, w.d, .{ .built = &.{line} }, &.{.{ .item = F.rod, .per_minute = .int(15) }});
    try testing.expect(state.sameGoals(line.goals, found.from.?.from));
    const short = try freeFrom(a, w.c, w.d, s, &.{.{ .item = F.rod, .per_minute = .int(6) }});
    try testing.expectEqual(@as(?state.Free, null), short.from);
    try testing.expectEqual(@as(usize, 0), short.choices.len);
    try testing.expectEqual(Rational.int(5), short.left[0].per_minute);
}

test "a free names its factory's place: the same goals elsewhere are another factory, which takes it, and several give it only from where you stand" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    const w = try F.world(a);
    const here: state.MapPoint = .{ .x = 0, .y = 0 };
    const there: state.MapPoint = .{ .x = 100000, .y = 0 };
    const elsewhere: state.MapPoint = .{ .x = 0, .y = 100000 };
    const rods = [_]ItemRate{.{ .item = F.rod, .per_minute = .int(15) }};
    const steps = try builtSteps(a, try F.plannedGoals(a, .{}, &rods));
    const at_here: state.Built = .{ .goals = &.{.{ .item = F.rod, .per_minute = .int(15) }}, .origin = here, .power = .zero, .nodes = &.{}, .steps = steps };
    var at_there = at_here;
    at_there.origin = there;
    const freed: state.Free = .{ .items = &.{.{ .item = F.rod, .per_minute = .int(10) }}, .from = at_here.goals, .at = here };
    // Standing at the freed factory, a plan of its goals is that factory:
    // it plans again what it freed, and takes none of it.
    const own = try F.plannedGoals(a, .{ .origin = here, .built = &.{at_here}, .freed = &.{freed} }, &rods);
    try testing.expectEqual(@as(usize, 0), own.fed.len);
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.rod, .per_minute = .int(5) }}, own.supply);
    // Standing elsewhere, the same goals are another factory: it takes
    // what the first freed, and says where from.
    const other = try F.plannedGoals(a, .{ .origin = elsewhere, .built = &.{at_here}, .freed = &.{freed} }, &rods);
    try testing.expectEqual(@as(usize, 1), other.fed.len);
    try testing.expectEqual(Rational.int(10), other.fed[0].per_minute);
    try testing.expect(std.meta.eql(other.fed[0].at, @as(?state.MapPoint, here)));
    // A free from one factory leaves the same goals' factory at another
    // place whole: a plan there makes all it did.
    const kept = try F.plannedGoals(a, .{ .origin = there, .built = &.{ at_here, at_there }, .freed = &.{freed} }, &rods);
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.rod, .per_minute = .int(15) }}, kept.supply);
    // Two factories could give it: the one where you stand, else none.
    const two: state.State = .{ .origin = there, .built = &.{ at_here, at_there } };
    const picked = try freeFrom(a, w.c, w.d, two, &.{.{ .item = F.rod, .per_minute = .int(5) }});
    try testing.expect(std.meta.eql(picked.from.?.at, @as(?state.MapPoint, there)));
    var away = two;
    away.origin = elsewhere;
    const unsure = try freeFrom(a, w.c, w.d, away, &.{.{ .item = F.rod, .per_minute = .int(5) }});
    try testing.expectEqual(@as(?state.Free, null), unsure.from);
    try testing.expectEqual(@as(usize, 2), unsure.choices.len);
    // A plan committed elsewhere that takes it holds it from other plans.
    var plates = at_here;
    plates.goals = &.{.{ .item = F.plate, .per_minute = .int(10) }};
    plates.origin = elsewhere;
    plates.takes = &.{.{ .items = &.{.{ .item = F.rod, .per_minute = .int(4) }}, .from = at_here.goals, .at = here }};
    const committed: state.State = .{ .origin = there, .built = &.{at_here}, .freed = &.{freed}, .committed = &.{.{ .line = plates, .since = &.{} }} };
    const seen = try committed.seenBy(a, &.{.{ .item = F.plate, .per_minute = .int(40) }});
    try testing.expectEqual(Rational.int(6), (try F.plannedGoals(a, seen, &.{.{ .item = F.plate, .per_minute = .int(40) }})).fed[0].per_minute);
}

/// The first item `recipe` makes, in the fixture.
fn firstOutput(c: Catalog, recipe: RecipeIndex) ItemIndex {
    return c.recipes[recipe].outputs[0].item;
}

test "property: a part and the rest planned after it are the whole plan, step by step" {
    var world_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer world_arena.deinit();
    const F = Fixture;
    const w = try F.world(world_arena.allocator());
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x9A27_0001);
    const random = prng.random();
    for (0..2000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var goals: std.ArrayList(ItemRate) = .empty;
        for ([_]ItemIndex{ F.plate, F.rod, F.ingot, F.ore }) |item| {
            if (random.boolean()) try goals.append(a, .{ .item = item, .per_minute = try Rational.init(random.intRangeAtMost(i64, 1, 300), random.intRangeAtMost(i64, 1, 12)) });
        }
        if (goals.items.len == 0) continue;
        const whole = try planGoals(a, w.c, w.d, F.map, .{}, goals.items);
        if (whole.steps.len == 0) continue;
        var roots: std.ArrayList(u32) = .empty;
        for (0..whole.steps.len) |index| if (random.boolean()) try roots.append(a, @intCast(index));
        if (roots.items.len == 0) try roots.append(a, 0);
        const part_goals = try partGoals(a, w.c, w.d, whole, roots.items);
        const part = try planWith(a, w.c, w.d, F.map, .{}, part_goals, .{});
        // Every root runs in the part as in the whole, one under another
        // too.
        for (roots.items) |root| {
            const found = for (part.steps) |step| {
                if (step.recipe == whole.steps[root].recipe) break step.exact.eql(whole.steps[root].exact);
            } else false;
            try testing.expect(found);
        }
        const goal_rows = try a.alloc(state.Goal, goals.items.len);
        for (goals.items, goal_rows) |goal, *row| row.* = .{ .item = goal.item, .per_minute = goal.per_minute };
        const makes = try a.alloc(state.Goal, part_goals.len);
        for (part_goals, makes) |goal, *row| row.* = .{ .item = goal.item, .per_minute = goal.per_minute };
        const line: state.Built = .{ .goals = goal_rows, .power = .zero, .nodes = &.{}, .parts = &.{"x"}, .makes = makes, .steps = try builtSteps(a, part) };
        const rest = try planGoals(a, w.c, w.d, F.map, .{ .built = &.{line} }, goals.items);
        // Each recipe's work: the part's and the rest's add up to the whole's.
        for (whole.steps) |step| {
            var sum = Rational.zero;
            for ([_]Plan{ part, rest }) |piece| for (piece.steps) |other| {
                if (other.recipe == step.recipe) sum = try sum.add(other.exact);
            };
            try testing.expect(sum.eql(step.exact));
        }
        for (rest.steps) |step| {
            const known = for (whole.steps) |other| {
                if (other.recipe == step.recipe) break true;
            } else false;
            try testing.expect(known);
        }
        // So does what is extracted, and nothing is left over.
        for (whole.extraction) |e| {
            var sum = Rational.zero;
            for ([_]Plan{ part, rest }) |piece| for (piece.extraction) |other| {
                if (other.resource == e.resource) sum = try sum.add(other.per_minute);
            };
            try testing.expect(sum.eql(e.per_minute));
        }
        try testing.expectEqual(@as(usize, 0), rest.resolution.surplus.len);
    }
}

test "property: the parts of a plan, logged one by one, draw exactly the plan's power in all" {
    var world_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer world_arena.deinit();
    const wa = world_arena.allocator();
    const F = Fixture;
    const w = try F.world(wa);
    // Forty normal ore nodes in reach: every extractor yields alike, so
    // extraction power is linear in the ore, as each step's is in its work.
    const nodes = try wa.alloc(catalog.Node, 40);
    for (nodes, 0..) |*n, index| n.* = .{ .id = try std.fmt.allocPrint(wa, "N{d:0>2}", .{index}), .resource = F.ore, .purity = .normal, .well = null, .position = .{ .x = @intCast(1000 + index * 100), .y = 0, .z = 0 } };
    const map: catalog.Map = .{ .nodes = nodes, .wells = &.{}, .version = "test" };
    const world: state.World = .{ .items = &F.items, .recipes = &F.recipes, .nodes = nodes };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x9A27_0002);
    const random = prng.random();
    for (0..500) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var goals: std.ArrayList(ItemRate) = .empty;
        for ([_]ItemIndex{ F.plate, F.rod, F.ingot, F.ore }) |item| {
            if (random.boolean()) try goals.append(a, .{ .item = item, .per_minute = try Rational.init(random.intRangeAtMost(i64, 1, 120), random.intRangeAtMost(i64, 1, 12)) });
        }
        if (goals.items.len == 0) continue;
        const goal_rows = try a.alloc(state.Goal, goals.items.len);
        for (goals.items, goal_rows) |goal, *row| row.* = .{ .item = goal.item, .per_minute = goal.per_minute };
        var events: std.ArrayList(state.Event) = .empty;
        try events.appendSlice(a, &.{ .{ .origin = .{ .x = 0, .y = 0 } }, .{ .radius = 1_000_000 } });
        var now = try state.replay(a, events.items);
        const whole = try planGoals(a, w.c, w.d, map, now, goals.items);
        var drawn = Rational.zero;
        // Parts one by one, each a step of what is left with what feeds it,
        // then the rest as one line, as `fac state built` logs them.
        for (0..20) |_| {
            const factory = try builtFor(a, w.c, w.d, map, now, goals.items);
            const left = try planWith(a, w.c, w.d, map, now, goals.items, factory);
            if (left.steps.len == 0 and left.extraction.len == 0) break;
            const whole_rest = left.steps.len == 0 or random.uintLessThan(u8, 4) == 0;
            const made = if (whole_rest) null else try partGoals(a, w.c, w.d, left, &.{random.uintLessThan(u32, @intCast(left.steps.len))});
            const p = if (made) |goals_made| try planWith(a, w.c, w.d, map, now, goals_made, factory) else left;
            var used: std.ArrayList(state.NodeIndex) = .empty;
            for (p.extraction) |e| for (e.nodes) |n| try used.append(a, n.node);
            var makes: ?[]state.Goal = null;
            if (made) |goals_made| {
                makes = try a.alloc(state.Goal, goals_made.len);
                for (goals_made, makes.?) |goal, *row| row.* = .{ .item = goal.item, .per_minute = goal.per_minute };
            }
            const line: state.Built = .{ .goals = goal_rows, .power = p.power, .nodes = used.items, .parts = if (made != null) &.{"x"} else &.{}, .makes = makes, .steps = try builtSteps(a, p) };
            // The line goes through the log, as the player's state does.
            var text: std.Io.Writer.Allocating = .init(a);
            try state.log.writeEvent(&text.writer, .{ .built = line }, world);
            var diagnostic: state.log.Diagnostic = .{};
            const read = try state.log.decode(a, text.written(), world, &diagnostic);
            try testing.expect(read[0].eql(.{ .built = line }));
            try events.append(a, read[0]);
            drawn = try drawn.add(p.power);
            now = try state.replay(a, events.items);
        } else return error.TestUnexpectedResult; // the plan is all built within 20 rounds
        try testing.expect(drawn.eql(whole.power));
        try testing.expect((try now.builtPower()).eql(whole.power));
    }
}
