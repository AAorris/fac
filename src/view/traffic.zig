//! What a train line does when the factories it serves run as planned: a
//! simulation of its trains going round its stops, car by car, and the
//! ways a line fails that a person finds hard to see ahead of time. A
//! line runs one train or several, the same cars on each, spaced evenly
//! round it: each visits every stop once a round trip, so each carries
//! its share.
//!
//! The operator chooses the line (which stations, in what order) and, per
//! station, what each car number loads and unloads. Nothing here picks
//! for them; `oneItemPerCar` only offers the default the principles in
//! `docs/lines.md` recommend. The simulation then assumes every factory
//! makes and takes exactly its planned rate, and watches:
//!
//! - a car that fills, so a maker leaves items on its platform (excess);
//! - a car that holds two items, where one crowds the other out;
//! - a car that reaches a taker with none of its item left (drained
//!   early, often by a taker before it on the line);
//! - a maker whose platform fills between visits, so it stops;
//! - a taker whose platform runs dry between visits, so it stops;
//! - one car unloading its item at two stops: unloading has no rate, so
//!   the first takes all it can (a manifold, which only works saturated);
//! - an item loaded and never unloaded, or unloaded and never loaded.
//!
//! Exact: rates and amounts are rationals, time whole seconds (ROADMAP.md
//! Q1.1). Assumed, until fac's data has them: 100 items a stack, so a
//! freight car holds 3,200 items (32 stacks) and a platform 4,800 (48); a
//! fluid car 1,600 m3 and a platform 2,400 m3; a train at 25 m/s on
//! average, and 30 s at each stop.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;

pub const car_items = 32 * 100;
pub const car_fluid = 1600;
pub const platform_items = 48 * 100;
pub const platform_fluid = 2400;
pub const speed_m_per_s = 25;
pub const dwell_s = 30;
/// Round trips simulated, and how many of them are the start, when
/// platforms are still empty and a starved taker is expected.
pub const trips = 12;
pub const warmup = 2;

/// What a factory makes or takes, at its planned rate.
pub const Flow = struct {
    /// The item's key and name.
    key: []const u8,
    name: []const u8,
    per_minute: Rational,
    fluid: bool,
};

/// A station on the line: its factory, and what that factory makes and
/// takes.
pub const Stop = struct {
    factory: u32,
    makes: []const Flow,
    takes: []const Flow,

    fn flow(s: Stop, key: []const u8, load: bool) ?Flow {
        for (if (load) s.makes else s.takes) |f| if (std.mem.eql(u8, f.key, key)) return f;
        return null;
    }
};

/// What car number `car` (from 1) does at the stop of factory `at`: loads
/// `item`, or unloads it.
pub const Assign = struct { car: u8, at: u32, load: bool, item: []const u8 };

/// A line as the operator chose it: its stops in order (the train goes
/// round and comes back to the first), the seconds of travel from each to
/// the next (the last back to the first), and what each car does where.
pub const Line = struct {
    stops: []const Stop,
    travel_s: []const u32,
    assigns: []const Assign,
    /// Trains on the line, evenly spaced round it: train `j` leaves the
    /// first stop `j` round trips over `trains` after the first.
    trains: u8 = 1,

    pub fn roundTripS(l: Line) u64 {
        var s: u64 = 0;
        for (l.travel_s) |t| s += t;
        return s + dwell_s * l.stops.len;
    }

    pub fn cars(l: Line) u8 {
        var n: u8 = 0;
        for (l.assigns) |a| n = @max(n, a.car);
        return n;
    }

    fn stopOf(l: Line, factory: u32) ?Stop {
        for (l.stops) |s| if (s.factory == factory) return s;
        return null;
    }
};

pub const Kind = enum {
    excess,
    short,
    car_full,
    crowded,
    drained_early,
    maker_backs_up,
    taker_starves,
    split_unrated,
    no_taker,
    no_maker,
    not_made_here,
    not_taken_here,

    /// What it means, in a few words, for a report.
    pub fn says(k: Kind) []const u8 {
        return switch (k) {
            .excess => "more is loaded than unloaded each round trip: the train fills, then the maker stops",
            .short => "the takers need more each round trip than the makers on the line load",
            .car_full => "the car fills, so the maker leaves items on its platform",
            .crowded => "the car fills with another item, which crowds this one out",
            .drained_early => "the car reaches this taker with none left",
            .maker_backs_up => "the maker's platform fills between visits, so it stops",
            .taker_starves => "the taker's platform runs dry between visits, so it stops",
            .split_unrated => "two stops unload this car's item; the first takes all it can",
            .no_taker => "loaded, but no stop unloads it from this car",
            .no_maker => "unloaded, but no stop loads it onto this car",
            .not_made_here => "this factory does not make it",
            .not_taken_here => "this factory does not take it",
        };
    }
};

/// A way the line fails: where, which car and item, the first round trip
/// it showed (from 1; 0 for one seen without running), and in how many.
pub const Finding = struct {
    kind: Kind,
    factory: u32,
    car: u8,
    item: []const u8,
    first_trip: u32,
    trips: u32,
    /// For `excess`, the round trips until the extra fills one car.
    fills_in_trips: u32 = 0,
};

/// The default the principles recommend: one car for each item that one
/// stop makes and another takes, loaded at every stop that makes it and
/// unloaded at every stop that takes it, in the order the line first
/// meets them. A starting point for the operator, never forced.
pub fn oneItemPerCar(arena: Allocator, stops: []const Stop) Allocator.Error![]const Assign {
    var out: std.ArrayList(Assign) = .empty;
    var car: u8 = 0;
    for (stops) |s| for (s.makes) |m| {
        const taken = for (stops) |o| {
            if (o.factory != s.factory and o.flow(m.key, false) != null) break true;
        } else false;
        if (!taken) continue;
        const seen = for (out.items) |a| {
            if (std.mem.eql(u8, a.item, m.key)) break true;
        } else false;
        if (seen or car == 255) continue;
        car += 1;
        for (stops) |o| {
            if (o.flow(m.key, true) != null) try out.append(arena, .{ .car = car, .at = o.factory, .load = true, .item = m.key });
            if (o.flow(m.key, false) != null and o.factory != s.factory) try out.append(arena, .{ .car = car, .at = o.factory, .load = false, .item = m.key });
        }
    };
    return out.items;
}

pub const Error = Allocator.Error || Rational.Error;

const Buffer = struct { at: u32, key: []const u8, load: bool, per_s: Rational, cap: Rational, have: Rational };
const Hold = struct { train: u8, car: u8, key: []const u8, have: Rational };

fn minR(a: Rational, b: Rational) Rational {
    return if (a.order(b) == .gt) b else a;
}

/// Runs the line `trips` round trips with every factory at its planned
/// rate, and gives what failed, each once, in the order first seen.
pub fn simulate(arena: Allocator, line: Line) Error![]const Finding {
    var found: std.ArrayList(Finding) = .empty;
    const note = struct {
        fn add(a: Allocator, list: *std.ArrayList(Finding), kind: Kind, at: u32, car: u8, item: []const u8, trip: u32) Allocator.Error!void {
            for (list.items) |*f| {
                if (f.kind == kind and f.factory == at and f.car == car and std.mem.eql(u8, f.item, item)) {
                    f.trips += 1;
                    return;
                }
            }
            try list.append(a, .{ .kind = kind, .factory = at, .car = car, .item = item, .first_trip = trip, .trips = @intFromBool(trip > 0) });
        }
    }.add;

    // What the operator chose, checked before running.
    for (line.assigns) |a| {
        const stop = line.stopOf(a.at) orelse continue;
        if (stop.flow(a.item, a.load) == null) try note(arena, &found, if (a.load) .not_made_here else .not_taken_here, a.at, a.car, a.item, 0);
        var loaded = false;
        var unloaded: usize = 0;
        for (line.assigns) |b| {
            if (b.car != a.car or !std.mem.eql(u8, b.item, a.item)) continue;
            loaded = loaded or b.load;
            unloaded += @intFromBool(!b.load);
        }
        if (a.load and unloaded == 0) try note(arena, &found, .no_taker, a.at, a.car, a.item, 0);
        if (!a.load and !loaded) try note(arena, &found, .no_maker, a.at, a.car, a.item, 0);
        if (!a.load and unloaded > 1) {
            // Once per car and item, at its first taker on the line.
            const first = for (line.stops) |s| {
                const here = for (line.assigns) |b| {
                    if (b.car == a.car and !b.load and b.at == s.factory and std.mem.eql(u8, b.item, a.item)) break true;
                } else false;
                if (here) break s.factory;
            } else a.at;
            if (first == a.at) try note(arena, &found, .split_unrated, a.at, a.car, a.item, 0);
        }
    }

    // Each item over a whole round trip: what the line's makers load
    // against what its takers unload, at their planned rates. A slow
    // difference shows long after the trips simulated below.
    {
        const round = Rational.int(@intCast(line.roundTripS()));
        var done: std.ArrayList([]const u8) = .empty;
        for (line.assigns) |a| {
            const seen = for (done.items) |d| {
                if (std.mem.eql(u8, d, a.item)) break true;
            } else false;
            if (seen) continue;
            try done.append(arena, a.item);
            var made = Rational.int(0);
            var taken = Rational.int(0);
            var maker: ?Assign = null;
            var taker: ?Assign = null;
            var fluid_item = false;
            for (line.stops) |stop| {
                var loads: ?Assign = null;
                var unloads: ?Assign = null;
                for (line.assigns) |b| {
                    if (b.at != stop.factory or !std.mem.eql(u8, b.item, a.item)) continue;
                    if (b.load and loads == null) loads = b;
                    if (!b.load and unloads == null) unloads = b;
                }
                if (loads) |b| if (stop.flow(a.item, true)) |fl| {
                    made = try made.add(fl.per_minute);
                    fluid_item = fl.fluid;
                    if (maker == null) maker = b;
                };
                if (unloads) |b| if (stop.flow(a.item, false)) |fl| {
                    taken = try taken.add(fl.per_minute);
                    if (taker == null) taker = b;
                };
            }
            const m = maker orelse continue;
            const t = taker orelse continue;
            switch (made.order(taken)) {
                .gt => {
                    const extra = try (try (try made.sub(taken)).mul(round)).div(Rational.int(60));
                    // Every train's car of the item fills before the maker
                    // stops.
                    const cap = Rational.int(@as(i64, if (fluid_item) car_fluid else car_items) * @max(1, line.trains));
                    const n = (try cap.div(extra)).ceil();
                    try found.append(arena, .{ .kind = .excess, .factory = m.at, .car = m.car, .item = a.item, .first_trip = 0, .trips = 0, .fills_in_trips = @intCast(@max(1, @min(n, std.math.maxInt(u32)))) });
                },
                .lt => try found.append(arena, .{ .kind = .short, .factory = t.at, .car = t.car, .item = a.item, .first_trip = 0, .trips = 0 }),
                .eq => {},
            }
        }
    }

    // A platform buffer for each item a stop loads or unloads, and each
    // car's hold by item.
    var buffers: std.ArrayList(Buffer) = .empty;
    var holds: std.ArrayList(Hold) = .empty;
    for (line.assigns) |a| {
        const stop = line.stopOf(a.at) orelse continue;
        const fl = stop.flow(a.item, a.load) orelse continue;
        const exists = for (buffers.items) |b| {
            if (b.at == a.at and b.load == a.load and std.mem.eql(u8, b.key, a.item)) break true;
        } else false;
        if (!exists) try buffers.append(arena, .{
            .at = a.at,
            .key = a.item,
            .load = a.load,
            .per_s = try fl.per_minute.div(Rational.int(60)),
            .cap = Rational.int(if (fl.fluid) platform_fluid else platform_items),
            .have = Rational.int(0),
        });
        const held = for (holds.items) |h| {
            if (h.car == a.car and std.mem.eql(u8, h.key, a.item)) break true;
        } else false;
        if (!held) for (0..@max(1, line.trains)) |j| try holds.append(arena, .{ .train = @intCast(j), .car = a.car, .key = a.item, .have = Rational.int(0) });
    }
    if (line.stops.len == 0) return found.items;
    const fluid = struct {
        fn of(l: Line, car: u8) bool {
            for (l.assigns) |a| {
                if (a.car != car) continue;
                const s = l.stopOf(a.at) orelse continue;
                const fl = s.flow(a.item, a.load) orelse continue;
                return fl.fluid;
            }
            return false;
        }
    }.of;

    // Every visit of every train, in time order: train `j` reaches stop
    // `k` on round trip `t` at `j * round / trains + t * round` plus the
    // time from the first stop to `k`.
    const Visit = struct { at_s: u64, train: u8, trip: u32, stop: usize };
    const n_trains: u64 = @max(1, line.trains);
    const round = line.roundTripS();
    var visits: std.ArrayList(Visit) = .empty;
    for (0..n_trains) |j| {
        const start = j * round / n_trains;
        for (0..trips) |t| {
            var at = start + t * round;
            for (0..line.stops.len) |k| {
                if (k > 0) at += dwell_s + line.travel_s[k - 1];
                try visits.append(arena, .{ .at_s = at, .train = @intCast(j), .trip = @intCast(t + 1), .stop = k });
            }
        }
    }
    std.mem.sort(Visit, visits.items, {}, struct {
        fn less(_: void, a: Visit, b: Visit) bool {
            return a.at_s < b.at_s or (a.at_s == b.at_s and a.train < b.train);
        }
    }.less);

    var last: u64 = 0;
    for (visits.items) |visit| {
        const trip = visit.trip;
        const steady = trip > warmup;
        const stop = line.stops[visit.stop];
        const now = visit.at_s;
        const train = visit.train;
        {
            // Every platform, from the last visit to now, at its rate.
            const dt = Rational.int(@intCast(now - last));
            last = now;
            for (buffers.items) |*b| {
                const change = try b.per_s.mul(dt);
                if (b.load) {
                    const want = try b.have.add(change);
                    if (want.order(b.cap) == .gt) {
                        b.have = b.cap;
                        if (steady) try note(arena, &found, .maker_backs_up, b.at, 0, b.key, trip);
                    } else b.have = want;
                } else {
                    const left = try b.have.sub(change);
                    if (!left.isPositive()) {
                        b.have = Rational.int(0);
                        if (steady and !left.isZero()) try note(arena, &found, .taker_starves, b.at, 0, b.key, trip);
                    } else b.have = left;
                }
            }
            // At the stop: each car unloads, then loads.
            for (1..@as(usize, line.cars()) + 1) |c| {
                const car: u8 = @intCast(c);
                for (line.assigns) |a| {
                    if (a.car != car or a.at != stop.factory or a.load) continue;
                    const h = holdOf(holds.items, train, car, a.item) orelse continue;
                    const b = bufferOf(buffers.items, a.at, a.item, false) orelse continue;
                    const loaded_somewhere = for (line.assigns) |o| {
                        if (o.car == car and o.load and std.mem.eql(u8, o.item, a.item)) break true;
                    } else false;
                    if (h.have.isZero()) {
                        if (steady and loaded_somewhere and b.have.order(b.cap) == .lt) try note(arena, &found, .drained_early, a.at, car, a.item, trip);
                        continue;
                    }
                    const move = minR(h.have, try b.cap.sub(b.have));
                    h.have = try h.have.sub(move);
                    b.have = try b.have.add(move);
                }
                const cap = Rational.int(if (fluid(line, car)) car_fluid else car_items);
                for (line.assigns) |a| {
                    if (a.car != car or a.at != stop.factory or !a.load) continue;
                    const h = holdOf(holds.items, train, car, a.item) orelse continue;
                    const b = bufferOf(buffers.items, a.at, a.item, true) orelse continue;
                    var in_car = Rational.int(0);
                    var others = false;
                    for (holds.items) |o| if (o.train == train and o.car == car) {
                        in_car = try in_car.add(o.have);
                        if (!std.mem.eql(u8, o.key, a.item) and o.have.isPositive()) others = true;
                    };
                    const free = try cap.sub(in_car);
                    const move = minR(b.have, free);
                    h.have = try h.have.add(move);
                    b.have = try b.have.sub(move);
                    if (steady and b.have.isPositive()) try note(arena, &found, if (others) .crowded else .car_full, a.at, car, a.item, trip);
                }
            }
        }
    }
    return found.items;
}

fn holdOf(holds: []Hold, train: u8, car: u8, key: []const u8) ?*Hold {
    for (holds) |*h| if (h.train == train and h.car == car and std.mem.eql(u8, h.key, key)) return h;
    return null;
}

fn bufferOf(buffers: []Buffer, at: u32, key: []const u8, load: bool) ?*Buffer {
    for (buffers) |*b| if (b.at == at and b.load == load and std.mem.eql(u8, b.key, key)) return b;
    return null;
}

/// Seconds of travel for a leg `meters` long, at the assumed average
/// speed, rounded up.
pub fn travelS(meters: u64) u32 {
    return @intCast((meters + speed_m_per_s - 1) / speed_m_per_s);
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

fn flow(key: []const u8, per_minute: i64) Flow {
    return .{ .key = key, .name = key, .per_minute = Rational.int(per_minute), .fluid = false };
}

fn has(found: []const Finding, kind: Kind, at: u32) bool {
    for (found) |f| if (f.kind == kind and f.factory == at) return true;
    return false;
}

test "a maker and a taker at the same rate, one item a car: nothing fails" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stops = [_]Stop{
        .{ .factory = 1, .makes = &.{flow("Wire", 60)}, .takes = &.{} },
        .{ .factory = 2, .makes = &.{}, .takes = &.{flow("Wire", 60)} },
    };
    const assigns = try oneItemPerCar(arena.allocator(), &stops);
    try testing.expectEqual(@as(usize, 2), assigns.len);
    const line: Line = .{ .stops = &stops, .travel_s = &.{ 60, 60 }, .assigns = assigns };
    const found = try simulate(arena.allocator(), line);
    try testing.expectEqual(@as(usize, 0), found.len);
}

test "a maker faster than its taker: the car comes back full and the maker backs up" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stops = [_]Stop{
        .{ .factory = 1, .makes = &.{flow("Wire", 600)}, .takes = &.{} },
        .{ .factory = 2, .makes = &.{}, .takes = &.{flow("Wire", 60)} },
    };
    const line: Line = .{ .stops = &stops, .travel_s = &.{ 120, 120 }, .assigns = try oneItemPerCar(arena.allocator(), &stops) };
    const found = try simulate(arena.allocator(), line);
    try testing.expect(has(found, .car_full, 1));
    try testing.expect(has(found, .maker_backs_up, 1));
    try testing.expect(!has(found, .taker_starves, 2));
}

test "two items in one car: the faster crowds the slower out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Wire and coal both in car 1; the taker uses little wire, so wire
    // piles up in the car and leaves no room for coal.
    const stops = [_]Stop{
        .{ .factory = 1, .makes = &.{flow("Wire", 900)}, .takes = &.{} },
        .{ .factory = 2, .makes = &.{flow("Coal", 300)}, .takes = &.{} },
        .{ .factory = 3, .makes = &.{}, .takes = &.{ flow("Wire", 30), flow("Coal", 300) } },
    };
    const assigns = [_]Assign{
        .{ .car = 1, .at = 1, .load = true, .item = "Wire" },
        .{ .car = 1, .at = 2, .load = true, .item = "Coal" },
        .{ .car = 1, .at = 3, .load = false, .item = "Wire" },
        .{ .car = 1, .at = 3, .load = false, .item = "Coal" },
    };
    const line: Line = .{ .stops = &stops, .travel_s = &.{ 90, 90, 90 }, .assigns = &assigns };
    const found = try simulate(arena.allocator(), line);
    try testing.expect(has(found, .crowded, 2));
    try testing.expect(has(found, .taker_starves, 3));
}

test "two takers of one car with too little for both: the first takes all, the second is drained early" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stops = [_]Stop{
        .{ .factory = 1, .makes = &.{flow("Plate", 60)}, .takes = &.{} },
        .{ .factory = 2, .makes = &.{}, .takes = &.{flow("Plate", 60)} },
        .{ .factory = 3, .makes = &.{}, .takes = &.{flow("Plate", 30)} },
    };
    const line: Line = .{ .stops = &stops, .travel_s = &.{ 60, 60, 60 }, .assigns = try oneItemPerCar(arena.allocator(), &stops) };
    const found = try simulate(arena.allocator(), line);
    try testing.expect(has(found, .split_unrated, 2));
    try testing.expect(has(found, .drained_early, 3));
    try testing.expect(has(found, .taker_starves, 3));
}

test "an item loaded with no taker, and one assigned where the factory does not make it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stops = [_]Stop{
        .{ .factory = 1, .makes = &.{flow("Wire", 600)}, .takes = &.{} },
        .{ .factory = 2, .makes = &.{}, .takes = &.{} },
    };
    const assigns = [_]Assign{
        .{ .car = 1, .at = 1, .load = true, .item = "Wire" },
        .{ .car = 2, .at = 2, .load = true, .item = "Rotor" },
    };
    const line: Line = .{ .stops = &stops, .travel_s = &.{ 60, 60 }, .assigns = &assigns };
    const found = try simulate(arena.allocator(), line);
    try testing.expect(has(found, .no_taker, 1));
    try testing.expect(has(found, .not_made_here, 2));
    try testing.expect(has(found, .car_full, 1) or has(found, .maker_backs_up, 1));
}

test "a slow surplus fills a car long after the trips run, and a deficit shows as short" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stops = [_]Stop{
        .{ .factory = 1, .makes = &.{ flow("Rip", 5), flow("Plate", 20) }, .takes = &.{} },
        .{ .factory = 2, .makes = &.{}, .takes = &.{ flow("Rip", 3), flow("Plate", 30) } },
    };
    const line: Line = .{ .stops = &stops, .travel_s = &.{ 60, 60 }, .assigns = try oneItemPerCar(arena.allocator(), &stops) };
    const found = try simulate(arena.allocator(), line);
    // 2 a minute more Rip than taken, over a 180 s round trip: 6 a trip,
    // so 3,200 fill a car in 534 trips.
    const excess = for (found) |f| {
        if (f.kind == .excess) break f;
    } else return error.TestExpectedEqual;
    try testing.expectEqualStrings("Rip", excess.item);
    try testing.expectEqual(@as(u32, 534), excess.fills_in_trips);
    try testing.expect(has(found, .short, 2));
}

test "a maker too fast for one train's car runs clear with a second train, spaced half a round trip behind" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // 1,200 wire a minute over a 360 s round trip: 7,200 a trip, more than
    // one car's 3,200 and the platform's 4,800 between visits. Three
    // trains visit every 120 s: 2,400 each, which a car holds.
    const stops = [_]Stop{
        .{ .factory = 1, .makes = &.{flow("Wire", 1200)}, .takes = &.{} },
        .{ .factory = 2, .makes = &.{}, .takes = &.{flow("Wire", 1200)} },
    };
    const assigns = try oneItemPerCar(arena.allocator(), &stops);
    var line: Line = .{ .stops = &stops, .travel_s = &.{ 150, 150 }, .assigns = assigns };
    try testing.expectEqual(@as(u64, 360), line.roundTripS());
    const one = try simulate(arena.allocator(), line);
    try testing.expect(has(one, .car_full, 1));
    try testing.expect(has(one, .maker_backs_up, 1));
    try testing.expect(has(one, .taker_starves, 2));
    line.trains = 3;
    const three = try simulate(arena.allocator(), line);
    try testing.expectEqual(@as(usize, 0), three.len);
}

test "one train runs as it did before trains could be more than one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stops = [_]Stop{
        .{ .factory = 1, .makes = &.{flow("Wire", 600)}, .takes = &.{} },
        .{ .factory = 2, .makes = &.{}, .takes = &.{flow("Wire", 60)} },
    };
    var line: Line = .{ .stops = &stops, .travel_s = &.{ 120, 120 }, .assigns = try oneItemPerCar(arena.allocator(), &stops), .trains = 1 };
    const found = try simulate(arena.allocator(), line);
    var car_full: ?Finding = null;
    for (found) |f| if (f.kind == .car_full) {
        car_full = f;
    };
    // Full from the fourth round trip, as a single train always found it.
    try testing.expectEqual(@as(u32, 4), car_full.?.first_trip);
    // Two trains hold twice as much extra before the maker stops: 540 a
    // minute over a 300 s round trip is 2,700 a trip, so one car fills in
    // 2 trips and two in 3.
    const excess_one = for (found) |f| {
        if (f.kind == .excess) break f.fills_in_trips;
    } else 0;
    line.trains = 2;
    const excess_two = for (try simulate(arena.allocator(), line)) |f| {
        if (f.kind == .excess) break f.fills_in_trips;
    } else 0;
    try testing.expectEqual(@as(u32, 2), excess_one);
    try testing.expectEqual(@as(u32, 3), excess_two);
}

test "travel time rounds up at 25 m/s" {
    try testing.expectEqual(@as(u32, 4), travelS(100));
    try testing.expectEqual(@as(u32, 5), travelS(101));
}
