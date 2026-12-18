//! A plan split into floors (`fac layout floor --split`): compress early,
//! decompress late. A step is decompressing when it makes more items than
//! it takes, counting the items belts carry (Screws from Iron Rod: four
//! out for one in). Such a step stands by what uses its output, on a local
//! floor of its own user, so only the compact item it takes travels; a
//! user of a decompressing step's output anchors a local floor, and the
//! rest of the plan is the main floor.
//!
//! The spike's rough edges, said plainly:
//! - A decompressing step that feeds two users splits between their
//!   floors by what each takes, each share in whole machines, so the split
//!   can stand a machine more than one floor would.
//! - Floors are laid out apart, each by `floor_plan`, as if each stood on
//!   its own; where they stand on the map, and the line between them, are
//!   not fac's yet. What one floor sends another leaves by its output side
//!   and comes in by the other's input side.
//! - Raw resources come in on the floor that takes them, as on one floor;
//!   only items some step makes count as traffic between floors.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;
const catalog = @import("../catalog/catalog.zig");
const resolve = @import("../resolve/resolve.zig");
const floor = @import("../floor/floor.zig");
const plan = @import("plan.zig");
const floor_plan = @import("floor_plan.zig");

const Catalog = catalog.Catalog;
const ItemIndex = catalog.ItemIndex;

/// What a step does to the count of items on belts: items out over items
/// in, per minute, belts only (pipes carry fluids, not counted). Null when
/// it takes no items by belt, as a Refinery on Crude Oil.
pub fn ratio(arena: Allocator, c: Catalog, step: plan.Step) plan.Error!?Rational {
    const in = try solids(c, try plan.flows(arena, c, step, .inputs));
    if (!in.isPositive()) return null;
    const out = try solids(c, try plan.flows(arena, c, step, .outputs));
    return try out.div(in);
}

fn solids(c: Catalog, list: []const resolve.ItemRate) plan.Error!Rational {
    var total = Rational.zero;
    for (list) |rate| {
        if (!c.items[rate.item].form.isFluid()) total = try total.add(rate.per_minute);
    }
    return total;
}

pub const Kind = enum { main, local };

pub const Part = struct {
    kind: Kind,
    /// For a local floor: the step it stands by, into the plan's steps.
    anchor: ?u32,
    /// The plan's steps with this floor's share each: a step not on this
    /// floor has no machines.
    plan: plan.Plan,
    floor: floor_plan.Floor,
};

/// An item one floor sends another, per minute.
pub const Link = struct {
    item: ItemIndex,
    per_minute: Rational,
    from: u32,
    to: u32,
};

pub const Split = struct {
    /// Main first, then each local floor in step order.
    parts: []const Part,
    /// Into the plan's steps: each decompressing step, in step order.
    decompressing: []const u32,
    /// What travels between floors, by item, in item order.
    links: []const Link,
    /// Of `links`: items on belts and m3 in pipes, per minute.
    items: Rational,
    fluid: Rational,
    /// Machines on all floors.
    machines: u64,
    /// Belt cells plus empty cells, every floor.
    score: u64,
};

pub const Error = floor_plan.Error;

/// Splits `p` into a main floor and a local floor for each user of a
/// decompressing step's output. With `decompress`, each decompressing step
/// stands on the floors of what uses its output, at their shares; without,
/// it stays on the main floor, and its output travels: the same floors, to
/// measure against.
pub fn split(arena: Allocator, c: Catalog, d: resolve.Defaults, p: plan.Plan, options: floor.Options, fold: floor_plan.Fold, decompress: bool) Error!Split {
    const n = p.steps.len;
    // Which steps decompress, and the step that is each item's default.
    const expands = try arena.alloc(bool, n);
    var decompressing: std.ArrayList(u32) = .empty;
    for (p.steps, expands, 0..) |s, *e, i| {
        e.* = false;
        if (s.whole.count == 0) continue;
        const r = try ratio(arena, c, s) orelse continue;
        if (r.order(.one) == .gt) {
            e.* = true;
            try decompressing.append(arena, @intCast(i));
        }
    }
    const maker = try arena.alloc(?u32, c.items.len);
    @memset(maker, null);
    for (p.steps, 0..) |s, i| {
        for (s.makes) |item| maker[item] = @intCast(i);
    }

    // Floors: main is 0; a step that is not decompressing and takes a
    // decompressing step's output anchors a floor of its own.
    var anchors: std.ArrayList(u32) = .empty;
    const anchor_of = try arena.alloc(?u32, n);
    @memset(anchor_of, null);
    for (p.steps, 0..) |s, i| {
        if (s.whole.count == 0 or expands[i]) continue;
        for (try plan.flows(arena, c, s, .inputs)) |input| {
            const m = maker[input.item] orelse continue;
            if (!expands[m]) continue;
            try anchors.append(arena, @intCast(i));
            anchor_of[i] = @intCast(anchors.items.len);
            break;
        }
    }
    const floors = anchors.items.len + 1;

    // Each step's share of each floor. Steps run users before what feeds
    // them, so a step's users have their shares when it gets its own.
    const share = try arena.alloc([]Rational, n);
    for (share) |*row| {
        row.* = try arena.alloc(Rational, floors);
        @memset(row.*, .zero);
    }
    for (p.steps, 0..) |s, i| {
        if (s.whole.count == 0) continue;
        if (anchor_of[i]) |f| {
            share[i][f] = .one;
            continue;
        }
        if (!(decompress and expands[i])) {
            share[i][0] = .one;
            continue;
        }
        // What each floor takes of the items this step makes, by its
        // users' shares; a goal takes on the main floor.
        const demand = try arena.alloc(Rational, floors);
        @memset(demand, .zero);
        for (s.makes) |item| {
            for (p.goals) |goal| {
                if (goal.item == item) demand[0] = try demand[0].add(goal.per_minute);
            }
            for (p.steps[0..i], 0..) |user, j| {
                if (user.whole.count == 0) continue;
                for (try plan.flows(arena, c, user, .inputs)) |input| {
                    if (input.item != item) continue;
                    for (demand, share[j]) |*dm, sh| dm.* = try dm.add(try input.per_minute.mul(sh));
                }
            }
        }
        var total = Rational.zero;
        for (demand) |dm| total = try total.add(dm);
        if (!total.isPositive()) {
            share[i][0] = .one;
            continue;
        }
        for (share[i], demand) |*sh, dm| sh.* = try dm.div(total);
    }

    // Each floor's plan: every step at its share, whole machines for it;
    // goals on the floor whose step makes them, main first.
    const parts = try arena.alloc(Part, floors);
    var machines: u64 = 0;
    var score: u64 = 0;
    for (parts, 0..) |*part, f| {
        const steps = try arena.alloc(plan.Step, n);
        for (steps, p.steps, 0..) |*s, original, i| {
            s.* = original;
            const sh = share[i][f];
            s.exact = try original.exact.mul(sh);
            s.whole = try plan.Whole.of(s.exact);
            machines += s.whole.count;
        }
        var goals: std.ArrayList(resolve.ItemRate) = .empty;
        for (p.goals) |goal| {
            const home: usize = if (maker[goal.item]) |m| home: {
                if (share[m][0].isPositive()) break :home 0;
                for (share[m], 0..) |sh, g| {
                    if (sh.isPositive()) break :home g;
                }
                break :home 0;
            } else 0;
            if (home == f) try goals.append(arena, goal);
        }
        var sub = p;
        sub.steps = steps;
        sub.goals = goals.items;
        if (f != 0) sub.extraction = &.{};
        const laid = try floor_plan.layFolded(arena, c, d, sub, options, false, fold);
        score += laid.belt_cells + laid.empty_cells;
        part.* = .{
            .kind = if (f == 0) .main else .local,
            .anchor = if (f == 0) null else anchors.items[f - 1],
            .plan = sub,
            .floor = laid,
        };
    }

    // What travels: what a floor takes in that another floor's steps make.
    var links: std.ArrayList(Link) = .empty;
    var items = Rational.zero;
    var fluid = Rational.zero;
    for (parts, 0..) |part, f| {
        for (part.floor.inputs) |input| {
            const from = for (parts, 0..) |other, g| {
                if (g == f) continue;
                if (makes(other.plan, input.item)) break g;
            } else continue;
            const amount = try input.per_minute.sub(input.passed);
            if (!amount.isPositive()) continue;
            try links.append(arena, .{ .item = input.item, .per_minute = amount, .from = @intCast(from), .to = @intCast(f) });
            if (c.items[input.item].form.isFluid()) fluid = try fluid.add(amount) else items = try items.add(amount);
        }
    }
    return .{
        .parts = parts,
        .decompressing = decompressing.items,
        .links = links.items,
        .items = items,
        .fluid = fluid,
        .machines = machines,
        .score = score,
    };
}

/// Whether a step with machines in `p` makes `item`.
pub fn makes(p: plan.Plan, item: ItemIndex) bool {
    for (p.steps) |s| {
        if (s.whole.count == 0) continue;
        for (s.makes) |made| if (made == item) return true;
    }
    return false;
}
