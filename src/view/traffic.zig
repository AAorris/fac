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
//! - one car unloading its item at two stops: the first takes all its
//!   platform has room for (a manifold, which only works saturated);
//! - a platform whose two belts can't carry what its factory makes or
//!   takes, or can't once they stop while trains dock;
//! - a train that waits for another to leave a platform;
//! - an item loaded and never unloaded, or unloaded and never loaded.
//!
//! Cargo is counted as the game counts it. A freight car holds 32 stacks
//! and a freight platform 48, each stack one item, as many to a stack as
//! the item's stack size (`Flow.stack`, from docs.json's `mStackSize`);
//! a fluid car holds 1,600 m3 and a fluid platform 2,400 m3. A platform
//! takes 27.08 s to load or unload a train, full or not, and its belts
//! stop meanwhile; counted here as 28 whole seconds. Its two belts in
//! and two out carry at most twice the line's fastest belt (pipes for a
//! fluid platform). One train docks at a station at a time: one that
//! arrives while another is there waits for it to leave.
//!
//! Exact: rates and amounts are rationals, time whole seconds (ROADMAP.md
//! Q1.1). Assumed: a train at 25 m/s on average, 30 s at each stop, and
//! platforms that hold one item each where the game lets any mix in.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;

/// Slots in a freight car and a freight platform, a stack each.
pub const car_slots = 32;
pub const platform_slots = 48;
/// Cubic meters in a fluid car and a fluid freight platform.
pub const car_fluid = 1600;
pub const platform_fluid = 2400;
/// Items to a stack for an item whose stack size isn't known.
pub const default_stack = 100;
/// Belts (or pipes) into a platform, and out of one.
pub const ports = 2;
pub const speed_m_per_s = 25;
pub const dwell_s = 30;
/// Seconds a platform's belts stop while it loads or unloads a train:
/// 27.08 s in the game, rounded up to whole seconds.
pub const dock_s = 28;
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
    /// Items to a stack; not read for a fluid.
    stack: u32 = default_stack,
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
    /// The fastest belt and pipe at the platforms, a minute; each platform
    /// has `ports` of them in and as many out. Conveyor Belt Mk.6 and
    /// Pipeline Mk.2 unless the line says otherwise.
    belt_per_minute: Rational = .{ .num = 1200, .den = 1 },
    pipe_per_minute: Rational = .{ .num = 600, .den = 1 },

    /// The round trip with no train waiting for another.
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

    /// What one platform's belts (or pipes) carry a second, one way.
    fn portPerS(l: Line, fluid: bool) Rational.Error!Rational {
        return (try (if (fluid) l.pipe_per_minute else l.belt_per_minute).mul(Rational.int(ports))).div(Rational.int(60));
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
    ports_too_slow,
    docking_stalls,
    queued,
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
            .split_unrated => "two stops unload this car's item; the first takes all its platform has room for",
            .ports_too_slow => "the platform's two belts (or pipes) carry less than the factory makes or takes",
            .docking_stalls => "the platform's belts stop while trains dock, and the rest of the time they can't carry the factory's rate",
            .queued => "a train waits here for another to leave the platform",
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
    /// For `queued`, the seconds trains waited there over the round trips
    /// after the start, all told.
    waited_s: u64 = 0,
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

/// A platform's store of one item: `load` for the maker's platform the
/// train loads from, else the taker's it unloads to. `per_s` is what the
/// factory makes or takes a second.
const Buffer = struct { at: u32, key: []const u8, load: bool, fluid: bool, stack: u32, per_s: Rational, have: Rational };
const Hold = struct { train: u8, car: u8, key: []const u8, fluid: bool, stack: u32, have: Rational };
/// When a platform's belts last stopped for a train: by factory, way,
/// and whether it is the fluid platform.
const Lock = struct { at: u32, load: bool, fluid: bool, from: u64, to: u64 };

fn minR(a: Rational, b: Rational) Rational {
    return if (a.order(b) == .gt) b else a;
}

fn maxZero(a: Rational) Rational {
    return if (a.isPositive()) a else Rational.int(0);
}

/// Slots `have` items take, a stack each.
fn slots(have: Rational, stack: u32) Rational.Error!i64 {
    if (!have.isPositive()) return 0;
    return (try have.div(Rational.int(stack))).ceil();
}

/// What buffer `b` can hold: a fluid platform to itself, or the slots of
/// its platform the other items on it leave free.
fn capOf(buffers: []const Buffer, b: *const Buffer) Rational.Error!Rational {
    if (b.fluid) return Rational.int(platform_fluid);
    var used: i64 = 0;
    for (buffers) |*o| {
        if (o == b or o.fluid or o.at != b.at or o.load != b.load) continue;
        used += try slots(o.have, o.stack);
    }
    return Rational.int(@max(0, platform_slots - used) * @as(i64, b.stack));
}

/// What hold `h` can take on: a fluid car holds one fluid, and a freight
/// car's slots are shared with the other items in it.
fn roomOf(holds: []const Hold, h: *const Hold) Rational.Error!Rational {
    if (h.fluid) {
        // A fluid car holds one fluid and nothing else.
        for (holds) |*o| {
            if (o != h and o.train == h.train and o.car == h.car and o.have.isPositive()) return Rational.int(0);
        }
        return maxZero(try Rational.int(car_fluid).sub(h.have));
    }
    var used: i64 = 0;
    for (holds) |*o| {
        if (o == h or o.train != h.train or o.car != h.car) continue;
        used += if (o.fluid) (if (o.have.isPositive()) car_slots else 0) else try slots(o.have, o.stack);
    }
    const cap = Rational.int(@max(0, car_slots - used) * @as(i64, h.stack));
    return maxZero(try cap.sub(h.have));
}

/// Runs the line `trips` round trips with every factory at its planned
/// rate, and gives what failed, each once, in the order first seen.
pub fn simulate(arena: Allocator, line: Line) Error![]const Finding {
    var found: std.ArrayList(Finding) = .empty;
    const note = struct {
        fn add(a: Allocator, list: *std.ArrayList(Finding), kind: Kind, at: u32, car: u8, item: []const u8, trip: u32) Allocator.Error!*Finding {
            for (list.items) |*f| {
                if (f.kind == kind and f.factory == at and f.car == car and std.mem.eql(u8, f.item, item)) {
                    f.trips += 1;
                    return f;
                }
            }
            try list.append(a, .{ .kind = kind, .factory = at, .car = car, .item = item, .first_trip = trip, .trips = @intFromBool(trip > 0) });
            return &list.items[list.items.len - 1];
        }
    }.add;

    // What the operator chose, checked before running.
    for (line.assigns) |a| {
        const stop = line.stopOf(a.at) orelse continue;
        if (stop.flow(a.item, a.load) == null) _ = try note(arena, &found, if (a.load) .not_made_here else .not_taken_here, a.at, a.car, a.item, 0);
        var loaded = false;
        var unloaded: usize = 0;
        for (line.assigns) |b| {
            if (b.car != a.car or !std.mem.eql(u8, b.item, a.item)) continue;
            loaded = loaded or b.load;
            unloaded += @intFromBool(!b.load);
        }
        if (a.load and unloaded == 0) _ = try note(arena, &found, .no_taker, a.at, a.car, a.item, 0);
        if (!a.load and !loaded) _ = try note(arena, &found, .no_maker, a.at, a.car, a.item, 0);
        if (!a.load and unloaded > 1) {
            // Once per car and item, at its first taker on the line.
            const first = for (line.stops) |s| {
                const here = for (line.assigns) |b| {
                    if (b.car == a.car and !b.load and b.at == s.factory and std.mem.eql(u8, b.item, a.item)) break true;
                } else false;
                if (here) break s.factory;
            } else a.at;
            if (first == a.at) _ = try note(arena, &found, .split_unrated, a.at, a.car, a.item, 0);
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
            var maker_flow: ?Flow = null;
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
                    if (maker == null) {
                        maker = b;
                        maker_flow = fl;
                    }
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
                    const fl = maker_flow.?;
                    const one: i64 = if (fl.fluid) car_fluid else car_slots * @as(i64, fl.stack);
                    const cap = Rational.int(one * @max(1, line.trains));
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
            .fluid = fl.fluid,
            .stack = @max(1, fl.stack),
            .per_s = try fl.per_minute.div(Rational.int(60)),
            .have = Rational.int(0),
        });
        const held = for (holds.items) |h| {
            if (h.car == a.car and std.mem.eql(u8, h.key, a.item)) break true;
        } else false;
        if (!held) for (0..@max(1, line.trains)) |j| try holds.append(arena, .{ .train = @intCast(j), .car = a.car, .key = a.item, .fluid = fl.fluid, .stack = @max(1, fl.stack), .have = Rational.int(0) });
    }
    if (line.stops.len == 0) return found.items;

    // A platform's belts against what its factory makes or takes there,
    // with no train docking: too slow already, whatever the trains do.
    var too_slow: std.ArrayList(Lock) = .empty;
    for (buffers.items) |b| {
        const counted = for (too_slow.items) |g| {
            if (g.at == b.at and g.load == b.load and g.fluid == b.fluid) break true;
        } else false;
        if (counted) continue;
        var sum = Rational.int(0);
        for (buffers.items) |o| if (o.at == b.at and o.load == b.load and o.fluid == b.fluid) {
            sum = try sum.add(o.per_s);
        };
        if (sum.order(try line.portPerS(b.fluid)) != .gt) continue;
        try too_slow.append(arena, .{ .at = b.at, .load = b.load, .fluid = b.fluid, .from = 0, .to = 0 });
        for (buffers.items) |o| if (o.at == b.at and o.load == b.load and o.fluid == b.fluid) {
            _ = try note(arena, &found, .ports_too_slow, o.at, 0, o.key, 0);
        };
    }
    var locks: std.ArrayList(Lock) = .empty;
    // What a factory has made, or wants, that its platform's belts
    // haven't carried yet.
    const Backlog = struct { at: u32, load: bool, fluid: bool, have: Rational };
    var backlogs: std.ArrayList(Backlog) = .empty;

    // The trains, each going round on its own: one docks at a station at
    // a time, and one that arrives while another is there waits for it.
    // Visits run in time order, so the platforms fill and drain between
    // them in order.
    const Train = struct { stop: usize, at_s: u64, trip: u32, waited_s: u64 };
    const n_trains: u64 = @max(1, line.trains);
    const round = line.roundTripS();
    const trains = try arena.alloc(Train, n_trains);
    for (trains, 0..) |*t, j| t.* = .{ .stop = 0, .at_s = j * round / n_trains, .trip = 1, .waited_s = 0 };
    const free_at = try arena.alloc(u64, line.stops.len);
    @memset(free_at, 0);

    var last: u64 = 0;
    while (true) {
        var next: ?usize = null;
        for (trains, 0..) |t, j| {
            if (t.trip > trips) continue;
            if (next == null or t.at_s < trains[next.?].at_s) next = j;
        }
        const j = next orelse break;
        const t = &trains[j];
        if (free_at[t.stop] > t.at_s) {
            // Another train is at the platform: wait for it to leave.
            t.waited_s += free_at[t.stop] - t.at_s;
            t.at_s = free_at[t.stop];
            continue;
        }
        const trip = t.trip;
        const steady = trip > warmup;
        const stop = line.stops[t.stop];
        const now = t.at_s;
        const train: u8 = @intCast(j);
        if (t.waited_s > 0) {
            if (steady) {
                const f = try note(arena, &found, .queued, stop.factory, 0, "", trip);
                f.waited_s += t.waited_s;
            }
            t.waited_s = 0;
        }

        // Every platform, from the last visit to now: its factory's rate,
        // as far as its belts carry while no train docks there. What they
        // can't carry waits on the factory's own belts, up to `dock_s`
        // of its rate, and goes when they run again; past that the
        // factory stops.
        {
            const dt = now - last;
            for (buffers.items, 0..) |b0, bi| {
                // Once per platform, at its first buffer.
                const first = for (buffers.items[0..bi]) |o| {
                    if (o.at == b0.at and o.load == b0.load and o.fluid == b0.fluid) break false;
                } else true;
                if (!first) continue;
                const locked: u64 = for (locks.items) |l| {
                    if (l.at == b0.at and l.load == b0.load and l.fluid == b0.fluid) {
                        const from = @max(l.from, last);
                        const to = @min(l.to, now);
                        break if (to > from) to - from else 0;
                    }
                } else 0;
                const port = for (backlogs.items) |*g| {
                    if (g.at == b0.at and g.load == b0.load and g.fluid == b0.fluid) break g;
                } else blk: {
                    try backlogs.append(arena, .{ .at = b0.at, .load = b0.load, .fluid = b0.fluid, .have = Rational.int(0) });
                    break :blk &backlogs.items[backlogs.items.len - 1];
                };
                var rate = Rational.int(0);
                for (buffers.items) |o| if (o.at == b0.at and o.load == b0.load and o.fluid == b0.fluid) {
                    rate = try rate.add(o.per_s);
                };
                if (!rate.isPositive()) continue;
                const want = try port.have.add(try rate.mul(Rational.int(@intCast(dt))));
                const can = try (try line.portPerS(b0.fluid)).mul(Rational.int(@intCast(dt - locked)));
                const carried = minR(want, can);
                port.have = try want.sub(carried);
                const held = try rate.mul(Rational.int(dock_s));
                if (port.have.order(held) == .gt) {
                    port.have = held;
                    const slow = for (too_slow.items) |g| {
                        if (g.at == b0.at and g.load == b0.load and g.fluid == b0.fluid) break true;
                    } else false;
                    if (steady and !slow) for (buffers.items) |o| if (o.at == b0.at and o.load == b0.load and o.fluid == b0.fluid) {
                        _ = try note(arena, &found, .docking_stalls, o.at, 0, o.key, trip);
                    };
                }
                // What the belts carried, shared by rate.
                const share = try carried.div(rate);
                for (buffers.items) |*b| {
                    if (b.at != b0.at or b.load != b0.load or b.fluid != b0.fluid) continue;
                    const change = try b.per_s.mul(share);
                    if (b.load) {
                        const want_have = try b.have.add(change);
                        const cap = try capOf(buffers.items, b);
                        if (want_have.order(cap) == .gt) {
                            b.have = maxZero(cap);
                            if (steady) _ = try note(arena, &found, .maker_backs_up, b.at, 0, b.key, trip);
                        } else b.have = want_have;
                    } else {
                        const left = try b.have.sub(change);
                        if (!left.isPositive()) {
                            b.have = Rational.int(0);
                            if (steady and !left.isZero()) _ = try note(arena, &found, .taker_starves, b.at, 0, b.key, trip);
                        } else b.have = left;
                    }
                }
            }
            last = now;
        }

        // At the stop: each car unloads, then loads. A platform that
        // moves anything stops its belts while the train docks.
        var moved_in = [2]bool{ false, false };
        var moved_out = [2]bool{ false, false };
        for (1..@as(usize, line.cars()) + 1) |c| {
            const car: u8 = @intCast(c);
            for (line.assigns) |a| {
                if (a.car != car or a.at != stop.factory or a.load) continue;
                const h = holdOf(holds.items, train, car, a.item) orelse continue;
                const b = bufferOf(buffers.items, a.at, a.item, false) orelse continue;
                const loaded_somewhere = for (line.assigns) |o| {
                    if (o.car == car and o.load and std.mem.eql(u8, o.item, a.item)) break true;
                } else false;
                const room = maxZero(try (try capOf(buffers.items, b)).sub(b.have));
                if (h.have.isZero()) {
                    if (steady and loaded_somewhere and room.isPositive()) _ = try note(arena, &found, .drained_early, a.at, car, a.item, trip);
                    continue;
                }
                const move = minR(h.have, room);
                if (move.isPositive()) moved_in[@intFromBool(b.fluid)] = true;
                h.have = try h.have.sub(move);
                b.have = try b.have.add(move);
            }
            for (line.assigns) |a| {
                if (a.car != car or a.at != stop.factory or !a.load) continue;
                const h = holdOf(holds.items, train, car, a.item) orelse continue;
                const b = bufferOf(buffers.items, a.at, a.item, true) orelse continue;
                var others = false;
                for (holds.items) |o| if (o.train == train and o.car == car) {
                    if (!std.mem.eql(u8, o.key, a.item) and o.have.isPositive()) others = true;
                };
                const move = minR(b.have, try roomOf(holds.items, h));
                if (move.isPositive()) moved_out[@intFromBool(b.fluid)] = true;
                h.have = try h.have.add(move);
                b.have = try b.have.sub(move);
                if (steady and b.have.isPositive()) _ = try note(arena, &found, if (others) .crowded else .car_full, a.at, car, a.item, trip);
            }
        }
        for ([_]bool{ false, true }) |load| for ([_]bool{ false, true }) |fl| {
            const moved = if (load) moved_out[@intFromBool(fl)] else moved_in[@intFromBool(fl)];
            if (!moved) continue;
            const lock: Lock = .{ .at = stop.factory, .load = load, .fluid = fl, .from = now, .to = now + dock_s };
            for (locks.items) |*l| {
                if (l.at == lock.at and l.load == lock.load and l.fluid == lock.fluid) {
                    l.* = lock;
                    break;
                }
            } else try locks.append(arena, lock);
        };

        free_at[t.stop] = now + dwell_s;
        t.at_s = now + dwell_s + line.travel_s[t.stop];
        t.stop = (t.stop + 1) % line.stops.len;
        if (t.stop == 0) t.trip += 1;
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

fn flowStack(key: []const u8, per_minute: i64, stack: u32) Flow {
    return .{ .key = key, .name = key, .per_minute = Rational.int(per_minute), .fluid = false, .stack = stack };
}

test "a car holds 32 stacks of the item's own size: plates at 200 a stack fit where 100 a stack would not" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // 1,200 a minute over a 300 s round trip: 6,000 a trip. 32 stacks of
    // 100 hold 3,200, and 48 on the platform 4,800; of 200, 6,400 and
    // 9,600.
    const run = struct {
        fn of(a: Allocator, stack: u32) ![]const Finding {
            const stops = try a.dupe(Stop, &.{
                .{ .factory = 1, .makes = try a.dupe(Flow, &.{flowStack("Plate", 1200, stack)}), .takes = &.{} },
                .{ .factory = 2, .makes = &.{}, .takes = try a.dupe(Flow, &.{flowStack("Plate", 1200, stack)}) },
            });
            return simulate(a, .{ .stops = stops, .travel_s = &.{ 120, 120 }, .assigns = try oneItemPerCar(a, stops) });
        }
    }.of;
    const small = try run(arena.allocator(), 100);
    try testing.expect(has(small, .car_full, 1));
    try testing.expect(has(small, .maker_backs_up, 1));
    const big = try run(arena.allocator(), 200);
    try testing.expectEqual(@as(usize, 0), big.len);
}

test "two items in one car share its 32 slots, each by its own stack size" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Frames at 50 a stack fill 30 slots a trip (1,500); screws at 500 a
    // stack need 2 more (1,000) and get them. Twice the frames leave the
    // screws no slot.
    const run = struct {
        fn of(a: Allocator, frames: i64) ![]const Finding {
            const stops = try a.dupe(Stop, &.{
                .{ .factory = 1, .makes = try a.dupe(Flow, &.{ flowStack("Frame", frames, 50), flowStack("Screw", 200, 500) }), .takes = &.{} },
                .{ .factory = 2, .makes = &.{}, .takes = try a.dupe(Flow, &.{ flowStack("Frame", frames, 50), flowStack("Screw", 200, 500) }) },
            });
            const assigns = try a.dupe(Assign, &.{
                .{ .car = 1, .at = 1, .load = true, .item = "Frame" },
                .{ .car = 1, .at = 1, .load = true, .item = "Screw" },
                .{ .car = 1, .at = 2, .load = false, .item = "Frame" },
                .{ .car = 1, .at = 2, .load = false, .item = "Screw" },
            });
            return simulate(a, .{ .stops = stops, .travel_s = &.{ 120, 120 }, .assigns = assigns });
        }
    }.of;
    try testing.expectEqual(@as(usize, 0), (try run(arena.allocator(), 300)).len);
    const crowded = try run(arena.allocator(), 600);
    try testing.expect(has(crowded, .crowded, 1) or has(crowded, .car_full, 1));
    try testing.expect(has(crowded, .taker_starves, 2));
}

test "a factory faster than its platform's two belts is too slow before any train comes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stops = [_]Stop{
        .{ .factory = 1, .makes = &.{flowStack("Wire", 3000, 500)}, .takes = &.{} },
        .{ .factory = 2, .makes = &.{}, .takes = &.{flowStack("Wire", 3000, 500)} },
    };
    const line: Line = .{ .stops = &stops, .travel_s = &.{ 60, 60 }, .assigns = try oneItemPerCar(arena.allocator(), &stops), .trains = 4 };
    const found = try simulate(arena.allocator(), line);
    try testing.expect(has(found, .ports_too_slow, 1));
    try testing.expect(has(found, .ports_too_slow, 2));
    try testing.expect(!has(found, .docking_stalls, 1));
}

test "belts that stop while a train docks can't keep up with a factory near their rate" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // 2,200 a minute against two Mk.6 belts' 2,400: fine while they run,
    // but a 200 s round trip loses 28 s at each platform, and 172 s at
    // 40 a second carry 6,880 of the 7,333 a trip.
    const stops = [_]Stop{
        .{ .factory = 1, .makes = &.{flowStack("Wire", 2200, 500)}, .takes = &.{} },
        .{ .factory = 2, .makes = &.{}, .takes = &.{flowStack("Wire", 2200, 500)} },
    };
    var line: Line = .{ .stops = &stops, .travel_s = &.{ 70, 70 }, .assigns = try oneItemPerCar(arena.allocator(), &stops) };
    const found = try simulate(arena.allocator(), line);
    try testing.expect(has(found, .docking_stalls, 1));
    try testing.expect(has(found, .docking_stalls, 2));
    try testing.expect(!has(found, .ports_too_slow, 1));
    // Slower belts make it too slow outright.
    line.belt_per_minute = Rational.int(780);
    try testing.expect(has(try simulate(arena.allocator(), line), .ports_too_slow, 1));
}

test "trains closer together than a stop takes wait for one another at the platform" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // An 80 s round trip: two trains 40 s apart clear a 30 s stop; four,
    // 20 s apart, queue.
    const stops = [_]Stop{
        .{ .factory = 1, .makes = &.{flow("Wire", 60)}, .takes = &.{} },
        .{ .factory = 2, .makes = &.{}, .takes = &.{flow("Wire", 60)} },
    };
    var line: Line = .{ .stops = &stops, .travel_s = &.{ 10, 10 }, .assigns = try oneItemPerCar(arena.allocator(), &stops), .trains = 2 };
    try testing.expect(!has(try simulate(arena.allocator(), line), .queued, 1));
    line.trains = 4;
    const found = try simulate(arena.allocator(), line);
    const q = for (found) |f| {
        if (f.kind == .queued and f.factory == 1) break f;
    } else return error.TestExpectedEqual;
    try testing.expect(q.waited_s > 0);
    try testing.expectEqualStrings("", q.item);
}
