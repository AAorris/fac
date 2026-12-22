//! The world's balance (`fac world`): across every factory in the state,
//! what each item comes to once each factory's outputs meet the others'
//! inputs, and power against the budget.
//!
//! A factory offers the world its goals, the byproducts and surplus that
//! leave it (exported, or recycled with nowhere left to go), and what it
//! passes through (`--pass`). It takes from the world what it imports
//! (`--import`), what no recipe makes, and what it takes of other
//! factories' freed output (`fac state free`). What it stores or sinks
//! leaves the world's belts: it is counted, never offered.
//!
//! Per item, the net is what is offered less what is taken. Short means
//! some factory takes in more than the others make: make it elsewhere.
//! Over means it is made and nothing takes it: a byproduct nobody
//! processes, or an output no other factory uses. Every number is exact
//! (Q1.1).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;
const catalog = @import("../catalog/catalog.zig");
const resolve = @import("../resolve/resolve.zig");
const plan = @import("plan.zig");

const ItemIndex = catalog.ItemIndex;
const ItemRate = resolve.ItemRate;

pub const Error = Allocator.Error || Rational.Error;

/// Where a factory's leftover goes.
pub const To = enum {
    /// Out of the factory onto the world's belts: exported, passed
    /// through, or recycled with nowhere to overflow to.
    world,
    /// Into storage, which fills.
    store,
    /// Into the AWESOME Sink.
    sink,
};

pub const Leaving = struct {
    item: ItemIndex,
    per_minute: Rational,
    to: To,
    /// Whether it passes through (`--pass`): raw, extracted beyond use.
    passed: bool = false,
};

/// One factory's part in the world.
pub const Factory = struct {
    /// What it makes for the world: its goals.
    makes: []const ItemRate,
    /// What it takes from the world: imports, items no recipe makes, and
    /// what it takes of other factories' freed output.
    takes: []const ItemRate,
    /// What it makes beyond use, by where it goes.
    leaves: []const Leaving,
    /// What it draws at most, in MW.
    power: Rational,
};

/// A factory's part, from its plan under the choices it was planned with.
pub fn of(arena: Allocator, d: resolve.Defaults, p: plan.Plan) Error!Factory {
    var takes: std.ArrayList(ItemRate) = .empty;
    for (p.taken_in) |t| try addTo(arena, &takes, t.item, t.per_minute);
    // What it takes of another factory's nodes is mined, as its own
    // extraction is: not taken from the world's belts.
    for (p.fed) |feed| if (!feed.mined) try addTo(arena, &takes, feed.item, feed.per_minute);

    var leaves: std.ArrayList(Leaving) = .empty;
    for (p.resolution.surplus) |s| {
        const h = d.handlingOf(s.item);
        // What is not recycled goes to its first destination; a recycled
        // surplus overflows there. With none picked it leaves as it is.
        const to: To = if (h.destination()) |dest| switch (dest) {
            .@"export" => .world,
            .store => .store,
            .sink => .sink,
        } else .world;
        try leaves.append(arena, .{ .item = s.item, .per_minute = s.per_minute, .to = to });
    }
    for (p.extraction) |e| {
        if (e.passed.isPositive()) try leaves.append(arena, .{ .item = e.resource, .per_minute = e.passed, .to = .world, .passed = true });
    }
    return .{ .makes = p.goals, .takes = takes.items, .leaves = leaves.items, .power = p.power };
}

fn addTo(arena: Allocator, list: *std.ArrayList(ItemRate), item: ItemIndex, per_minute: Rational) Error!void {
    for (list.items) |*have| if (have.item == item) {
        have.per_minute = try have.per_minute.add(per_minute);
        return;
    };
    try list.append(arena, .{ .item = item, .per_minute = per_minute });
}

pub const Status = enum {
    /// Taken in beyond what the world makes: make it elsewhere.
    short,
    /// Made beyond what the world takes, some of it a byproduct or a
    /// pass-through: nothing processes it.
    unprocessed,
    /// Made beyond what the world takes, all of it a factory's goal: no
    /// other factory uses it.
    unused,
    /// What is made is all taken.
    balanced,
    /// Only stored or sunk: off the world's belts, nothing to match.
    kept,
};

/// One item across the world. `net` is `made` plus `left` less `taken`.
pub const Row = struct {
    item: ItemIndex,
    /// Made as factories' goals.
    made: Rational = .zero,
    /// Byproducts, surplus, and pass-through left on the world's belts.
    left: Rational = .zero,
    /// Taken in by factories.
    taken: Rational = .zero,
    /// Off the belts: into storage, and into the sink.
    stored: Rational = .zero,
    sunk: Rational = .zero,
    net: Rational = .zero,
    status: Status = .balanced,
    /// The factories that offer it (make or leave it), and those that
    /// take it, by index into the factories given, each once, in order.
    makers: []const u32 = &.{},
    takers: []const u32 = &.{},
};

/// Every item some factory makes, leaves, or takes, in item order.
pub fn world(arena: Allocator, factories: []const Factory) Error![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    var makers: std.ArrayList(std.ArrayList(u32)) = .empty;
    var takers: std.ArrayList(std.ArrayList(u32)) = .empty;
    for (factories, 0..) |f, index| {
        const at: u32 = @intCast(index);
        for (f.makes) |m| {
            const k = try rowOf(arena, &rows, &makers, &takers, m.item);
            rows.items[k].made = try rows.items[k].made.add(m.per_minute);
            try once(arena, &makers.items[k], at);
        }
        for (f.leaves) |l| {
            const k = try rowOf(arena, &rows, &makers, &takers, l.item);
            const row = &rows.items[k];
            switch (l.to) {
                .world => {
                    row.left = try row.left.add(l.per_minute);
                    try once(arena, &makers.items[k], at);
                },
                .store => row.stored = try row.stored.add(l.per_minute),
                .sink => row.sunk = try row.sunk.add(l.per_minute),
            }
        }
        for (f.takes) |t| {
            const k = try rowOf(arena, &rows, &makers, &takers, t.item);
            rows.items[k].taken = try rows.items[k].taken.add(t.per_minute);
            try once(arena, &takers.items[k], at);
        }
    }
    for (rows.items, makers.items, takers.items) |*row, m, t| {
        row.makers = m.items;
        row.takers = t.items;
        row.net = try (try row.made.add(row.left)).sub(row.taken);
        row.status = switch (row.net.order(.zero)) {
            .lt => .short,
            .gt => if (row.left.isPositive()) .unprocessed else .unused,
            .eq => if (row.made.isPositive() or row.left.isPositive() or row.taken.isPositive()) .balanced else .kept,
        };
    }
    // Item order, so the answer is the same however factories list.
    const order = try arena.alloc(Row, rows.items.len);
    @memcpy(order, rows.items);
    std.mem.sort(Row, order, {}, struct {
        fn less(_: void, a: Row, b: Row) bool {
            return a.item < b.item;
        }
    }.less);
    return order;
}

fn rowOf(arena: Allocator, rows: *std.ArrayList(Row), makers: *std.ArrayList(std.ArrayList(u32)), takers: *std.ArrayList(std.ArrayList(u32)), item: ItemIndex) Allocator.Error!usize {
    for (rows.items, 0..) |row, k| if (row.item == item) return k;
    try rows.append(arena, .{ .item = item });
    try makers.append(arena, .empty);
    try takers.append(arena, .empty);
    return rows.items.len - 1;
}

fn once(arena: Allocator, list: *std.ArrayList(u32), at: u32) Allocator.Error!void {
    if (std.mem.findScalar(u32, list.items, at) == null) try list.append(arena, at);
}

/// Power across the world: what built lines and committed plans draw at
/// most, against the budget.
pub const Power = struct {
    budget: ?Rational,
    built: Rational,
    committed: Rational,
    /// The budget less both draws: negative when they draw more. Null
    /// with no budget.
    spare: ?Rational,

    pub fn of(budget: ?Rational, built: Rational, committed: Rational) Rational.Error!Power {
        const spare = if (budget) |b| try (try b.sub(built)).sub(committed) else null;
        return .{ .budget = budget, .built = built, .committed = committed, .spare = spare };
    }
};

const testing = std.testing;

test "an import another factory makes balances; one nobody makes is short" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plate: ItemIndex = 3;
    const screw: ItemIndex = 5;
    const frame: ItemIndex = 9;
    const water: ItemIndex = 1;
    // Factory 0 makes 90 plates; factory 1 makes frames from 90 plates
    // and 120 screws it imports, and exports 30 water.
    const rows = try world(a, &.{
        .{ .makes = &.{.{ .item = plate, .per_minute = .int(90) }}, .takes = &.{}, .leaves = &.{}, .power = .int(10) },
        .{
            .makes = &.{.{ .item = frame, .per_minute = .int(2) }},
            .takes = &.{ .{ .item = screw, .per_minute = .int(120) }, .{ .item = plate, .per_minute = .int(90) } },
            .leaves = &.{.{ .item = water, .per_minute = .int(30), .to = .world }},
            .power = .int(20),
        },
    });
    try testing.expectEqual(@as(usize, 4), rows.len);
    // Item order: water, plate, screw, frame.
    try testing.expectEqual(water, rows[0].item);
    try testing.expectEqual(Status.unprocessed, rows[0].status);
    try testing.expectEqual(Rational.int(30), rows[0].net);
    try testing.expectEqual(Status.balanced, rows[1].status);
    try testing.expectEqualSlices(u32, &.{0}, rows[1].makers);
    try testing.expectEqualSlices(u32, &.{1}, rows[1].takers);
    try testing.expectEqual(Status.short, rows[2].status);
    try testing.expectEqual(Rational.int(-120), rows[2].net);
    try testing.expectEqual(Status.unused, rows[3].status);
}

test "stored and sunk leftovers are counted, never offered" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try world(a, &.{
        .{ .makes = &.{}, .takes = &.{.{ .item = 2, .per_minute = .int(5) }}, .leaves = &.{
            .{ .item = 2, .per_minute = .int(5), .to = .store },
            .{ .item = 4, .per_minute = .int(7), .to = .sink },
        }, .power = .zero },
    });
    try testing.expectEqual(Status.short, rows[0].status);
    try testing.expectEqual(Rational.int(5), rows[0].stored);
    try testing.expectEqual(Status.kept, rows[1].status);
    try testing.expectEqual(Rational.int(7), rows[1].sunk);
}

test "property: every row's net is what is offered less what is taken, whatever the order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(0xba1a_0ce5);
    const random = prng.random();
    for (0..200) |_| {
        _ = arena.reset(.retain_capacity);
        const n = random.uintLessThan(usize, 6) + 1;
        const factories = try a.alloc(Factory, n);
        var offered: [8]Rational = @splat(.zero);
        var taken: [8]Rational = @splat(.zero);
        for (factories) |*f| {
            const makes = try a.alloc(ItemRate, random.uintLessThan(usize, 3));
            for (makes) |*m| {
                m.* = .{ .item = random.uintLessThan(ItemIndex, 8), .per_minute = .int(random.intRangeAtMost(i64, 1, 50)) };
                offered[m.item] = try offered[m.item].add(m.per_minute);
            }
            const takes = try a.alloc(ItemRate, random.uintLessThan(usize, 3));
            for (takes) |*t| {
                t.* = .{ .item = random.uintLessThan(ItemIndex, 8), .per_minute = .int(random.intRangeAtMost(i64, 1, 50)) };
                taken[t.item] = try taken[t.item].add(t.per_minute);
            }
            const leaves = try a.alloc(Leaving, random.uintLessThan(usize, 3));
            for (leaves) |*l| {
                l.* = .{ .item = random.uintLessThan(ItemIndex, 8), .per_minute = .int(random.intRangeAtMost(i64, 1, 50)), .to = random.enumValue(To) };
                if (l.to == .world) offered[l.item] = try offered[l.item].add(l.per_minute);
            }
            f.* = .{ .makes = makes, .takes = takes, .leaves = leaves, .power = .zero };
        }
        const rows = try world(a, factories);
        const reversed = try a.alloc(Factory, n);
        for (factories, 0..) |f, k| reversed[n - 1 - k] = f;
        const again = try world(a, reversed);
        try testing.expectEqual(rows.len, again.len);
        for (rows, again) |row, other| {
            try testing.expectEqual(row.item, other.item);
            try testing.expectEqual(row.net, other.net);
            try testing.expectEqual(row.status, other.status);
            try testing.expectEqual(try offered[row.item].sub(taken[row.item]), row.net);
            if (row.status == .short) try testing.expect(row.takers.len > 0);
        }
        // Items in order, each once.
        if (rows.len > 1) for (rows[1..], rows[0 .. rows.len - 1]) |row, before| try testing.expect(before.item < row.item);
    }
}

test "power: spare is the budget less what is built and committed" {
    const p = try Power.of(.int(100), try .init(83, 2), .int(60));
    try testing.expectEqual(try Rational.init(-3, 2), p.spare.?);
    try testing.expectEqual(@as(?Rational, null), (try Power.of(null, .int(5), .zero)).spare);
}
