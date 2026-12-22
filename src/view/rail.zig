//! Train-ready lines between factories, as fac-view lays them over the
//! ground: belts today, laid so they can become rails without moving.
//!
//! Everything stands on the game's foundation grid, 8 m squares from the
//! map's origin, in whole cells and whole meters, so nothing here rounds:
//!
//! - A line runs along the middle of a row of foundations and turns only by
//!   90 degrees. A turn is a 28 m curve laid on a block of 4 x 4 foundations
//!   (32 m): the line comes in along the block's outer row and leaves along
//!   its outer column, 4 m in from the outside, as a train's curve would.
//! - Between turns the line runs straight in segments of 2 to 12 foundations
//!   (16 m to 96 m, inside the 13 m to 100 m a rail segment takes).
//! - It climbs only on straights, by foundation ramps: 1 m over a foundation
//!   (12.5%), which it prefers, or 2 m (25%), the most it takes. A turn is
//!   flat, and so is a station.
//! - It never cuts into the ground: a foundation's top stands at least on the
//!   highest ground under it and 1 m over the lowest (`top`). A station
//!   stands level with its factory's floor where the ground lets it.
//! - A factory's station stands beside its input side: a platform track of 6
//!   foundations (a station and two freight platforms, one in and one out)
//!   and, one row out, a bypass track 10 foundations long that the line runs
//!   on, switching into the platform before it and out after it. A line into
//!   the station stops there; a line to a later factory runs past on the
//!   bypass.
//!
//! `route` finds a leg's way across the grid around the factories, `profile`
//! lays its heights, and `check` says whether a leg keeps every rule above;
//! the tests hold every leg they lay to it.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// A foundation's side, in meters.
pub const cell_m = 8;
/// A turn's block, in foundations a side, and its curve's radius in meters.
pub const corner_cells = 4;
pub const curve_m = 28;
/// A straight segment's length, in foundations: 16 m to 96 m.
pub const min_segment = 2;
pub const max_segment = 12;
/// The most a foundation ramp climbs, in meters: 2 m over 8 m is 25%.
pub const max_rise = 2;
/// A station's tracks, in foundations: the platform, and the switches at
/// each end that the bypass runs past.
pub const platform_cells = 6;
pub const switch_cells = 2;
pub const station_cells = platform_cells + 2 * switch_cells;

/// A foundation on the grid: x east, y south, from the map's origin.
pub const Cell = struct {
    x: i32,
    y: i32,

    pub fn add(c: Cell, d: Dir, k: i32) Cell {
        const s = d.step();
        return .{ .x = c.x + s.x * k, .y = c.y + s.y * k };
    }

    pub fn eql(a: Cell, b: Cell) bool {
        return a.x == b.x and a.y == b.y;
    }

    /// Its middle, in meters on the map (x east, y south).
    pub fn middle(c: Cell) [2]f64 {
        return .{ @as(f64, @floatFromInt(c.x)) * cell_m + cell_m / 2, @as(f64, @floatFromInt(c.y)) * cell_m + cell_m / 2 };
    }

    /// The foundation a map point in meters stands on.
    pub fn of(x_m: f64, y_south_m: f64) Cell {
        return .{ .x = @intFromFloat(@floor(x_m / cell_m)), .y = @intFromFloat(@floor(y_south_m / cell_m)) };
    }
};

/// The four ways along the grid, clockwise from east (y points south).
pub const Dir = enum(u2) {
    east,
    south,
    west,
    north,

    pub fn step(d: Dir) Cell {
        return switch (d) {
            .east => .{ .x = 1, .y = 0 },
            .south => .{ .x = 0, .y = 1 },
            .west => .{ .x = -1, .y = 0 },
            .north => .{ .x = 0, .y = -1 },
        };
    }

    pub fn back(d: Dir) Dir {
        return @fromBackingInt(@intCast(@backingInt(d) +% 2));
    }

    pub fn left(d: Dir) Dir {
        return @fromBackingInt(@intCast(@backingInt(d) +% 3));
    }

    pub fn right(d: Dir) Dir {
        return @fromBackingInt(@intCast(@backingInt(d) +% 1));
    }
};

/// The ground under a foundation, in whole meters: its lowest point rounded
/// down and its highest rounded up.
pub const Ground = struct {
    lo: i32,
    hi: i32,
    /// Whether any land lies under it; false over open water, where `lo`
    /// and `hi` are the sea's surface.
    land: bool = true,
    /// Whether any of it lies over the sea.
    sea: bool = false,

    /// Under both: where either has land, the land's lowest and highest,
    /// so a floor or a block that reaches out over the water stands on
    /// the land, not down at the sea.
    pub fn merge(a: Ground, b: Ground) Ground {
        const both: Ground = .{ .lo = @min(a.lo, b.lo), .hi = @max(a.hi, b.hi), .land = a.land or b.land, .sea = a.sea or b.sea };
        if (a.land == b.land) return both;
        const dry = if (a.land) a else b;
        return .{ .lo = dry.lo, .hi = @max(a.hi, b.hi), .land = true, .sea = true };
    }
};

/// The least top a line's foundation stands at over ground `g`: on its
/// highest point, and at least 1 m over its lowest.
pub fn top(g: Ground) i32 {
    return @max(g.hi, g.lo + 1);
}

/// Foundations nothing may cross, min inclusive and max exclusive.
pub const Rect = struct {
    min: Cell,
    max: Cell,

    pub fn holds(r: Rect, c: Cell) bool {
        return c.x >= r.min.x and c.y >= r.min.y and c.x < r.max.x and c.y < r.max.y;
    }
};

/// A factory's station: the bypass track from `start`, `station_cells`
/// along `axis` (east or south), and the platform track one row toward
/// `side`, beside its middle `platform_cells`.
pub const Station = struct {
    start: Cell,
    axis: Dir,
    /// From the bypass toward the platform and the factory.
    side: Dir,
    /// Its tracks' top, in meters.
    height: i32,
    /// Whether the line comes in at `start` (and leaves at the far end);
    /// else the other way.
    in_at_start: bool = true,

    /// The bypass's `k`th foundation, 0 at `start`.
    pub fn bypass(s: Station, k: i32) Cell {
        return s.start.add(s.axis, k);
    }

    /// The platform's `k`th foundation, 0 nearest `start`.
    pub fn platform(s: Station, k: i32) Cell {
        return s.bypass(k + switch_cells).add(s.side, 1);
    }

    /// The foundations it stands on: both tracks' rows, end to end.
    pub fn rect(s: Station) Rect {
        const a = s.start;
        const b = s.bypass(station_cells - 1).add(s.side, 1);
        return .{ .min = .{ .x = @min(a.x, b.x), .y = @min(a.y, b.y) }, .max = .{ .x = @max(a.x, b.x) + 1, .y = @max(a.y, b.y) + 1 } };
    }

    /// Where a leg leaving it starts: the foundation past its out end,
    /// heading on.
    pub fn exit(s: Station) Head {
        return if (s.in_at_start)
            .{ .at = s.bypass(station_cells), .dir = s.axis }
        else
            .{ .at = s.bypass(-1), .dir = s.axis.back() };
    }

    /// Where a leg coming into it ends: its in end, heading in.
    pub fn entry(s: Station) Head {
        return if (s.in_at_start)
            .{ .at = s.bypass(0), .dir = s.axis }
        else
            .{ .at = s.bypass(station_cells - 1), .dir = s.axis.back() };
    }

    /// Its middle, in foundations doubled (so it stays whole).
    fn middle2(s: Station) Cell {
        const a = s.bypass(0);
        const b = s.bypass(station_cells - 1);
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
};

/// A place on a leg and the way it heads.
pub const Head = struct { at: Cell, dir: Dir };

/// One step of a leg, out from the station it leaves.
pub const Step = union(enum) {
    /// A foundation along `dir`, from height `from` at its back to `to` at
    /// its front: flat, or a ramp of 1 m or 2 m.
    straight: struct { at: Cell, dir: Dir, from: i32, to: i32 },
    /// A turn's block: from `at`, 4 foundations along `dir` and 4 toward
    /// `turn`, flat at `height`. The line comes in at `at`'s back edge and
    /// leaves heading `turn`, 4 foundations along `turn` from `at` plus 3
    /// along `dir`.
    corner: struct { at: Cell, dir: Dir, turn: Dir, height: i32 },

    /// Where the line goes on after it, and the way it heads.
    pub fn next(s: Step) Head {
        return switch (s) {
            .straight => |t| .{ .at = t.at.add(t.dir, 1), .dir = t.dir },
            .corner => |c| .{ .at = c.at.add(c.dir, corner_cells - 1).add(c.turn, corner_cells), .dir = c.turn },
        };
    }

    /// Its height where the line leaves it.
    pub fn out(s: Step) i32 {
        return switch (s) {
            .straight => |t| t.to,
            .corner => |c| c.height,
        };
    }
};

/// A run of straight foundations between turns or stations: `cells` of
/// them from step `first`. `between_turns` when a turn stands at each end;
/// a run that meets a station carries on along the station's own track.
pub const Segment = struct { first: u32, cells: u32, between_turns: bool };

/// A leg from one station to the next.
pub const Leg = struct {
    from: usize,
    to: usize,
    /// Which of the operator's lines it belongs to, from 0.
    line: usize = 0,
    /// Empty, with `routed` false, when no way was found.
    steps: []const Step,
    segments: []const Segment,
    routed: bool,
    /// Whether its heights keep the rules; false when the ground left none.
    level: bool,

    /// Its length in meters along the line, turns as curves.
    /// Its length in whole meters, a turn's curve as 44 m (a quarter of a
    /// 28 m circle, 43.98 m), for a train's time along it.
    pub fn meters(l: Leg) u64 {
        var m: u64 = 0;
        for (l.steps) |s| m += switch (s) {
            .straight => cell_m,
            .corner => 44,
        };
        return m;
    }

    pub fn lengthM(l: Leg) f64 {
        var m: f64 = 0;
        for (l.steps) |s| m += switch (s) {
            .straight => cell_m,
            .corner => std.math.pi / 2.0 * curve_m,
        };
        return m;
    }
};

/// The ground under foundations, as `terrain.ground(cell)` gives it.
pub fn blockGround(terrain: anytype, at: Cell, dir: Dir, turn: Dir) Ground {
    var g = terrain.ground(at);
    for (0..corner_cells) |a| for (0..corner_cells) |b| {
        g = g.merge(terrain.ground(at.add(dir, @intCast(a)).add(turn, @intCast(b))));
    };
    return g;
}

/// What a turn costs beyond its length, in meters: eight foundations, so a
/// leg takes a turn only to save more than that, and never stairsteps.
const turn_cost = 64;
/// What a meter of climb between foundations costs, so a leg goes round a
/// hill it can.
const climb_cost = 3;
/// What a foundation over open water costs beyond its length, in meters:
/// a leg goes round a lake or a bay over land where it can, and bridges
/// the water only where the way round is far longer.
pub const water_cost = 40;

/// What the foundations a turn's curve runs over cost for the water under
/// them: its outer row and outer column, 7 foundations.
fn cornerWater(terrain: anytype, at: Cell, dir: Dir, turn: Dir) u32 {
    var wet: u32 = 0;
    for (0..corner_cells) |a| wet += @intFromBool(!terrain.ground(at.add(dir, @intCast(a))).land);
    for (1..corner_cells) |b| wet += @intFromBool(!terrain.ground(at.add(dir, corner_cells - 1).add(turn, @intCast(b))).land);
    return wet * water_cost;
}
/// Foundations around the two ends a leg may wander into.
const margin = 30;
/// The most states a leg's search looks at before it gives up: far more
/// than a way across the map takes, so only a leg with no way stops here.
const max_expansions = 400_000;

const Search = struct {
    lo: Cell,
    w: i32,
    h: i32,

    fn index(s: Search, at: Cell, dir: Dir, run: u2) ?usize {
        const x = at.x - s.lo.x;
        const y = at.y - s.lo.y;
        if (x < 0 or y < 0 or x >= s.w or y >= s.h) return null;
        return ((@as(usize, @intCast(y)) * @as(usize, @intCast(s.w)) + @as(usize, @intCast(x))) * 4 + @backingInt(dir)) * 3 + run;
    }

    fn state(s: Search, i: usize) struct { at: Cell, dir: Dir, run: u2 } {
        const run: u2 = @intCast(i % 3);
        const dir: Dir = @fromBackingInt(@intCast(i / 3 % 4));
        const cell = i / 12;
        const w: usize = @intCast(s.w);
        return .{ .at = .{ .x = s.lo.x + @as(i32, @intCast(cell % w)), .y = s.lo.y + @as(i32, @intCast(cell / w)) }, .dir = dir, .run = run };
    }
};

fn free(blocked: []const Rect, c: Cell) bool {
    for (blocked) |r| if (r.holds(c)) return false;
    return true;
}

fn blockFree(blocked: []const Rect, at: Cell, dir: Dir, turn: Dir) bool {
    for (0..corner_cells) |a| for (0..corner_cells) |b| {
        if (!free(blocked, at.add(dir, @intCast(a)).add(turn, @intCast(b)))) return false;
    };
    return true;
}

/// The way from `from` to `to` across the grid, flat (heights 0): straights
/// and turns, around every foundation in `blocked`, with at least
/// `min_segment` straight foundations between two turns. Null when there is
/// none within `margin` foundations of the two ends.
pub fn route(arena: Allocator, gpa: Allocator, terrain: anytype, blocked: []const Rect, from: Head, to: Head) Allocator.Error!?[]Step {
    return routeFrom(arena, gpa, terrain, blocked, from, min_segment, to, false);
}

/// As `route`, through `via` on the way: to the foundation `via`, heading
/// any way, then on from there to `to`, the straight it ran before `via`
/// counted toward the next turn's. Null when either part has no way, or
/// `via` is taken.
pub fn routeVia(arena: Allocator, gpa: Allocator, terrain: anytype, blocked: []const Rect, from: Head, via: Cell, to: Head) Allocator.Error!?[]Step {
    if (!free(blocked, via)) return null;
    const first = try routeFrom(arena, gpa, terrain, blocked, from, min_segment, .{ .at = via, .dir = from.dir }, true) orelse return null;
    // The way on starts where the first part ends, heading its way, with
    // the straight since its last turn.
    var head = from;
    var run: u2 = min_segment;
    for (first) |st| {
        head = st.next();
        run = if (st == .corner) 0 else @min(run + 1, min_segment);
    }
    const second = try routeFrom(arena, gpa, terrain, blocked, head, run, to, false) orelse return null;
    return try std.mem.concat(arena, Step, &.{ first, second });
}

fn routeFrom(arena: Allocator, gpa: Allocator, terrain: anytype, blocked: []const Rect, from: Head, from_run: u2, to: Head, any_dir: bool) Allocator.Error!?[]Step {
    const s: Search = .{
        .lo = .{ .x = @min(from.at.x, to.at.x) - margin, .y = @min(from.at.y, to.at.y) - margin },
        .w = @intCast(@abs(from.at.x - to.at.x) + 2 * margin + 1),
        .h = @intCast(@abs(from.at.y - to.at.y) + 2 * margin + 1),
    };
    // The states reached, by index: a leg across the map reaches few of
    // the window's millions.
    const Reached = struct { cost: u32, parent: u32, how: u8 };
    var seen: std.AutoHashMapUnmanaged(u32, Reached) = .empty;
    defer seen.deinit(gpa);

    // Which foundations of the window are taken, looked up once: a leg
    // across the map asks millions of times.
    const taken = try gpa.alloc(bool, @as(usize, @intCast(s.w)) * @as(usize, @intCast(s.h)));
    defer gpa.free(taken);
    @memset(taken, false);
    for (blocked) |r| {
        const x0 = @max(r.min.x, s.lo.x) - s.lo.x;
        const y0 = @max(r.min.y, s.lo.y) - s.lo.y;
        const x1 = @min(r.max.x, s.lo.x + s.w) - s.lo.x;
        const y1 = @min(r.max.y, s.lo.y + s.h) - s.lo.y;
        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            while (x < x1) : (x += 1) taken[@as(usize, @intCast(y * s.w + x))] = true;
        }
    }
    const open = struct {
        fn at(win: Search, t: []const bool, c: Cell) bool {
            const x = c.x - win.lo.x;
            const y = c.y - win.lo.y;
            if (x < 0 or y < 0 or x >= win.w or y >= win.h) return false;
            return !t[@as(usize, @intCast(y * win.w + x))];
        }

        fn block(win: Search, t: []const bool, at_: Cell, dir: Dir, turn: Dir) bool {
            for (0..corner_cells) |a| for (0..corner_cells) |b| {
                if (!at(win, t, at_.add(dir, @intCast(a)).add(turn, @intCast(b)))) return false;
            };
            return true;
        }
    };

    // Among states as good, the one farthest along first: on open ground
    // every staircase of straights costs the same, and this follows one of
    // them rather than all.
    const Item = struct { f: u32, g: u32, i: u32 };
    const Q = std.PriorityQueue(Item, void, struct {
        fn order(_: void, a: Item, b: Item) std.math.Order {
            return switch (std.math.order(a.f, b.f)) {
                .eq => std.math.order(b.g, a.g),
                else => |o| o,
            };
        }
    }.order);
    var q: Q = .empty;
    defer q.deinit(gpa);

    // The foundations still to go, weighted a quarter again: a way at most
    // a quarter again as long as the shortest, found without searching
    // every one as good, which across the map are millions.
    const guess = struct {
        fn of(a: Cell, b: Cell) u32 {
            return @intCast((@abs(a.x - b.x) + @abs(a.y - b.y)) * cell_m * 5 / 4);
        }
    }.of;
    const start = s.index(from.at, from.dir, from_run) orelse return null;
    try seen.put(gpa, @intCast(start), .{ .cost = 0, .parent = @intCast(start), .how = 0 });
    try q.push(gpa, .{ .f = guess(from.at, to.at), .g = 0, .i = @intCast(start) });

    var budget: usize = max_expansions;
    const goal: ?usize = while (q.pop()) |item| {
        budget -= 1;
        if (budget == 0) break null;
        const st = s.state(item.i);
        const g = seen.get(item.i).?.cost;
        if (item.g > g) continue; // a stale entry
        if (st.at.eql(to.at) and (any_dir or st.dir == to.dir)) break item.i;
        if (!open.at(s, taken, st.at)) continue;
        const here = top(terrain.ground(st.at));
        // Straight on.
        {
            const next = st.at.add(st.dir, 1);
            const ng = terrain.ground(next);
            const climb: u32 = @abs(top(ng) - here);
            if (s.index(next, st.dir, @min(st.run + 1, 2))) |j| {
                const c = g + cell_m + climb_cost * climb + @as(u32, if (ng.land) 0 else water_cost);
                const r = try seen.getOrPut(gpa, @intCast(j));
                if (!r.found_existing or c < r.value_ptr.cost) {
                    r.value_ptr.* = .{ .cost = c, .parent = item.i, .how = 0 };
                    try q.push(gpa, .{ .f = c + guess(next, to.at), .g = c, .i = @intCast(j) });
                }
            }
        }
        // A turn, after enough straight.
        if (st.run >= min_segment) for ([_]Dir{ st.dir.left(), st.dir.right() }, 1..) |turn, kind| {
            const block: Step = .{ .corner = .{ .at = st.at, .dir = st.dir, .turn = turn, .height = 0 } };
            if (!open.block(s, taken, st.at, st.dir, turn)) continue;
            const after = block.next();
            const climb: u32 = @abs(top(terrain.ground(after.at)) - here);
            const j = s.index(after.at, after.dir, 0) orelse continue;
            const c = g + 44 + turn_cost + climb_cost * climb + cornerWater(terrain, st.at, st.dir, turn);
            const r = try seen.getOrPut(gpa, @intCast(j));
            if (!r.found_existing or c < r.value_ptr.cost) {
                r.value_ptr.* = .{ .cost = c, .parent = item.i, .how = @intCast(kind) };
                try q.push(gpa, .{ .f = c + guess(after.at, to.at), .g = c, .i = @intCast(j) });
            }
        };
    } else null;
    var i = goal orelse return null;

    var steps: std.ArrayList(Step) = .empty;
    while (i != start) {
        const at = seen.get(@intCast(i)).?;
        const p = s.state(at.parent);
        i = at.parent;
        try steps.append(arena, switch (at.how) {
            0 => .{ .straight = .{ .at = p.at, .dir = p.dir, .from = 0, .to = 0 } },
            1 => .{ .corner = .{ .at = p.at, .dir = p.dir, .turn = p.dir.left(), .height = 0 } },
            else => .{ .corner = .{ .at = p.at, .dir = p.dir, .turn = p.dir.right(), .height = 0 } },
        });
    }
    std.mem.reverse(Step, steps.items);
    return steps.items;
}

/// What a foundation of ramp costs against a meter of foundation stood up
/// over the ground: a 12.5% ramp a little, a 25% one much more, so a leg
/// climbs at 12.5% unless 25% saves a tall run of pillars.
const ramp_cost = [_]u32{ 0, 2, 12 };

/// Lays heights on a leg's steps, from `from_h` to `to_h`: the lowest line
/// over the ground, by whole meters, that climbs only on straights, at
/// most `max_rise` a foundation, preferring 1 m. False, and the steps left
/// as they were, when the ground leaves no such line.
pub fn profile(gpa: Allocator, terrain: anytype, steps: []Step, from_h: i32, to_h: i32) Allocator.Error!bool {
    const n = steps.len;
    if (n == 0) return from_h == to_h;
    const need = try gpa.alloc(i32, n);
    defer gpa.free(need);
    const low = try gpa.alloc(i32, n);
    defer gpa.free(low);
    var lo = @min(from_h, to_h);
    var hi = @max(from_h, to_h);
    for (steps, need, low) |s, *nd, *lw| {
        const g = switch (s) {
            .straight => |t| terrain.ground(t.at),
            .corner => |c| blockGround(terrain, c.at, c.dir, c.turn),
        };
        nd.* = top(g);
        lw.* = g.lo;
        lo = @min(lo, nd.*);
        hi = @max(hi, nd.*);
    }
    const levels: usize = @intCast(hi - lo + 1);
    const inf = std.math.maxInt(u64);
    const best = try gpa.alloc(u64, (n + 1) * levels);
    defer gpa.free(best);
    @memset(best, inf);
    const back = try gpa.alloc(u16, n * levels);
    defer gpa.free(back);
    best[@intCast(from_h - lo)] = 0;
    for (steps, 0..) |s, e| {
        const area: u64 = switch (s) {
            .straight => 1,
            .corner => corner_cells * corner_cells,
        };
        for (0..levels) |h| {
            const hm = lo + @as(i32, @intCast(h));
            if (hm < need[e]) continue;
            const stood: u64 = @intCast(hm - low[e]);
            const rises: []const i32 = switch (s) {
                .straight => &.{ 0, -1, 1, -2, 2 },
                .corner => &.{0},
            };
            for (rises) |r| {
                const p = hm - r;
                if (p < lo or p > hi) continue;
                // A ramp's low end stands on the ground too.
                if (p < need[e]) continue;
                const was = best[e * levels + @as(usize, @intCast(p - lo))];
                if (was == inf) continue;
                const c = was + stood * area + ramp_cost[@abs(r)];
                const at = (e + 1) * levels + h;
                if (c < best[at]) {
                    best[at] = c;
                    back[e * levels + h] = @intCast(p - lo);
                }
            }
        }
    }
    if (to_h < lo or to_h > hi or best[n * levels + @as(usize, @intCast(to_h - lo))] == inf) return false;
    var h: usize = @intCast(to_h - lo);
    var e = n;
    while (e > 0) {
        e -= 1;
        const p = back[e * levels + h];
        const hm = lo + @as(i32, @intCast(h));
        switch (steps[e]) {
            .straight => |*t| {
                t.from = lo + @as(i32, @intCast(p));
                t.to = hm;
            },
            .corner => |*c| c.height = hm,
        }
        h = p;
    }
    return true;
}

/// A leg's straight runs, each cut into as few segments of 2 to 12
/// foundations as it takes, as even as they come.
pub fn segments(arena: Allocator, steps: []const Step) Allocator.Error![]const Segment {
    var out: std.ArrayList(Segment) = .empty;
    var k: usize = 0;
    while (k < steps.len) {
        if (steps[k] == .corner) {
            k += 1;
            continue;
        }
        const first = k;
        while (k < steps.len and steps[k] == .straight) k += 1;
        const run: u32 = @intCast(k - first);
        const between = first > 0 and k < steps.len;
        const pieces = std.math.divCeil(u32, run, max_segment) catch unreachable;
        var at: u32 = @intCast(first);
        for (0..pieces) |p| {
            const len = run / pieces + @intFromBool(p < run % pieces);
            try out.append(arena, .{ .first = at, .cells = len, .between_turns = between });
            at += len;
        }
    }
    return out.items;
}

/// A station's top over the ground it stands on, and at least `floor_top`:
/// level with the factory's floor where it can be.
pub fn stationTop(terrain: anytype, s: Station, floor_top: i32) i32 {
    var g = terrain.ground(s.bypass(0));
    for (0..station_cells) |k| {
        g = g.merge(terrain.ground(s.bypass(@intCast(k))));
        g = g.merge(terrain.ground(s.bypass(@intCast(k)).add(s.side, 1)));
    }
    return @max(floor_top, top(g));
}

/// Lays the legs of the operator's lines: each line's stations in order,
/// a leg from each to the next and, with three or more, from the last back
/// to the first (with two, the train goes back along the one leg). Each
/// station is set the way its first line passes it: a line's first station
/// leaves by the end nearer its second; each after comes in by the end
/// nearer where the leg before it leaves. Every leg is routed around
/// `blocked`, its heights laid, its straights cut into segments.
/// `stations` is changed in place.
pub fn lines(arena: Allocator, gpa: Allocator, terrain: anytype, blocked: []const Rect, stations: []Station, orders: []const []const usize) Allocator.Error![]const Leg {
    return linesVia(arena, gpa, terrain, blocked, stations, orders, &.{});
}

/// A foundation a line's leg is dragged through: leg 1 from its first
/// stop to its second, and with three stops or more, the last from the
/// last stop back to the first.
pub const Via = struct { leg: usize, at: Cell };

/// As `lines`, each line's legs through the foundations the operator
/// dragged them through (`vias`, by line; a line past its end has none).
pub fn linesVia(arena: Allocator, gpa: Allocator, terrain: anytype, blocked: []const Rect, stations: []Station, orders: []const []const usize, vias: []const []const Via) Allocator.Error![]const Leg {
    const set = try gpa.alloc(bool, stations.len);
    defer gpa.free(set);
    @memset(set, false);
    var pairs: std.ArrayList([4]usize) = .empty;
    for (orders, 0..) |order, line| {
        if (order.len < 2) continue;
        for (order, 0..) |at, k| {
            if (set[at]) continue;
            set[at] = true;
            const s = &stations[at];
            if (k == 0) {
                const toward = stations[order[1]].middle2();
                s.in_at_start = true;
                s.in_at_start = nearer(s.exit().at, s.bypass(-1), toward);
            } else {
                const from = stations[order[k - 1]].exit().at;
                const from2: Cell = .{ .x = from.x * 2, .y = from.y * 2 };
                s.in_at_start = dist2(s.bypass(0), from2, true) <= dist2(s.bypass(station_cells - 1), from2, true);
            }
        }
        for (order[0 .. order.len - 1], order[1..], 1..) |x, y, leg| try pairs.append(arena, .{ x, y, line, leg });
        if (order.len > 2) try pairs.append(arena, .{ order[order.len - 1], order[0], line, order.len });
    }
    const legs = try arena.alloc(Leg, pairs.items.len);
    const ways = try arena.alloc([]Step, legs.len);
    for (legs, ways, pairs.items) |*leg, *way, p| {
        leg.* = .{ .from = p[0], .to = p[1], .line = p[2], .steps = &.{}, .segments = &.{}, .routed = false, .level = false };
        const via: ?Cell = if (p[2] < vias.len) for (vias[p[2]]) |v| {
            if (v.leg == p[3]) break v.at;
        } else null else null;
        way.* = if (via) |at|
            try routeVia(arena, gpa, terrain, blocked, stations[p[0]].exit(), at, stations[p[1]].entry()) orelse &.{}
        else
            try route(arena, gpa, terrain, blocked, stations[p[0]].exit(), stations[p[1]].entry()) orelse &.{};
        leg.routed = way.len > 0 or stations[p[0]].exit().at.eql(stations[p[1]].entry().at);
    }
    // A station stands high enough that each leg can reach the ground it
    // crosses near it, climbing at most 2 m a foundation, and reach the
    // station at its other end: raised until every bound holds. Only ever
    // raised, so it settles.
    var changed = true;
    while (changed) {
        changed = false;
        for (legs, ways) |leg, way| {
            if (!leg.routed) continue;
            const bd = bounds(terrain, way);
            const a = &stations[leg.from];
            const z = &stations[leg.to];
            const want_a = @max(bd.from, z.height - bd.reach);
            const want_z = @max(bd.to, a.height - bd.reach);
            if (want_a > a.height) {
                a.height = want_a;
                changed = true;
            }
            if (want_z > z.height) {
                z.height = want_z;
                changed = true;
            }
        }
    }
    for (legs, ways) |*leg, way| {
        if (!leg.routed) continue;
        leg.level = try profile(gpa, terrain, way, stations[leg.from].height, stations[leg.to].height);
        leg.steps = way;
        leg.segments = try segments(arena, way);
    }
    return legs;
}

/// One line through `stations` in their order: `lines` with that one.
pub fn chain(arena: Allocator, gpa: Allocator, terrain: anytype, blocked: []const Rect, stations: []Station) Allocator.Error![]const Leg {
    const order = try arena.alloc(usize, stations.len);
    for (order, 0..) |*o, k| o.* = k;
    return lines(arena, gpa, terrain, blocked, stations, &.{order});
}

/// The least heights a leg's two stations need: each high enough to reach,
/// at 2 m a straight foundation, every step's ground before it, and `reach`,
/// the most the leg can climb end to end.
fn bounds(terrain: anytype, way: []const Step) struct { from: i32, to: i32, reach: i32 } {
    var straights: i32 = 0;
    for (way) |s| straights += @intFromBool(s == .straight);
    var from: i32 = std.math.minInt(i32);
    var to: i32 = std.math.minInt(i32);
    var before: i32 = 0;
    for (way) |s| {
        const need = switch (s) {
            .straight => |t| top(terrain.ground(t.at)),
            .corner => |c| top(blockGround(terrain, c.at, c.dir, c.turn)),
        };
        const is: i32 = @intFromBool(s == .straight);
        // A ramp's two ends both stand on its ground: its back is `before`
        // straights from the start, its front `straights - before - 1`
        // from the end.
        from = @max(from, need - max_rise * before);
        to = @max(to, need - max_rise * (straights - before - is));
        before += is;
    }
    return .{ .from = from, .to = to, .reach = max_rise * straights };
}

/// Whether `a` is no farther from `goal2` (doubled) than `b`: true keeps
/// the far end as the exit.
fn nearer(a: Cell, b: Cell, goal2: Cell) bool {
    return dist2(a, goal2, true) <= dist2(b, goal2, true);
}

fn dist2(a: Cell, goal2: Cell, doubled: bool) u64 {
    const k: i64 = if (doubled) 2 else 1;
    const dx: i64 = @as(i64, a.x) * k - goal2.x;
    const dy: i64 = @as(i64, a.y) * k - goal2.y;
    return @intCast(dx * dx + dy * dy);
}

/// A rule a leg breaks, and the step where.
pub const Broken = struct {
    step: usize,
    rule: enum {
        unrouted,
        not_joined,
        short_straight,
        cuts_ground,
        too_steep,
        turn_not_flat,
        off_station,
        blocked,
        segment_length,
    },
};

/// The first rule `leg` breaks, from `from` to `to` over `terrain`, around
/// `blocked`; null when it keeps them all.
pub fn check(terrain: anytype, blocked: []const Rect, from: Station, to: Station, leg: Leg) ?Broken {
    if (!leg.routed) return .{ .step = 0, .rule = .unrouted };
    var head = from.exit();
    var h = from.height;
    var run: u32 = min_segment;
    for (leg.steps, 0..) |s, k| {
        switch (s) {
            .straight => |t| {
                if (!t.at.eql(head.at) or t.dir != head.dir) return .{ .step = k, .rule = .not_joined };
                if (t.from != h) return .{ .step = k, .rule = .not_joined };
                if (@abs(t.to - t.from) > max_rise) return .{ .step = k, .rule = .too_steep };
                if (@min(t.from, t.to) < top(terrain.ground(t.at))) return .{ .step = k, .rule = .cuts_ground };
                if (!free(blocked, t.at)) return .{ .step = k, .rule = .blocked };
                run += 1;
            },
            .corner => |c| {
                if (!c.at.eql(head.at) or c.dir != head.dir) return .{ .step = k, .rule = .not_joined };
                if (c.turn != c.dir.left() and c.turn != c.dir.right()) return .{ .step = k, .rule = .not_joined };
                if (run < min_segment) return .{ .step = k, .rule = .short_straight };
                if (c.height != h) return .{ .step = k, .rule = .turn_not_flat };
                if (c.height < top(blockGround(terrain, c.at, c.dir, c.turn))) return .{ .step = k, .rule = .cuts_ground };
                if (!blockFree(blocked, c.at, c.dir, c.turn)) return .{ .step = k, .rule = .blocked };
                run = 0;
            },
        }
        head = s.next();
        h = s.out();
    }
    const in = to.entry();
    if (!head.at.eql(in.at) or head.dir != in.dir) return .{ .step = leg.steps.len, .rule = .not_joined };
    if (h != to.height) return .{ .step = leg.steps.len, .rule = .off_station };
    var covered: usize = 0;
    for (leg.segments) |seg| {
        if (seg.first != covered) {
            // Turns between runs.
            while (covered < seg.first) : (covered += 1) if (leg.steps[covered] != .corner) return .{ .step = covered, .rule = .segment_length };
        }
        if (seg.cells > max_segment) return .{ .step = seg.first, .rule = .segment_length };
        if (seg.between_turns and seg.cells < min_segment) return .{ .step = seg.first, .rule = .segment_length };
        covered += seg.cells;
    }
    while (covered < leg.steps.len) : (covered += 1) if (leg.steps[covered] != .corner) return .{ .step = covered, .rule = .segment_length };
    return null;
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

/// Ground made of plates: `plates[j][i]` meters over 8 x 8 foundation
/// tiles from (-32, -32), the sea (0 m) beyond.
const Plates = struct {
    tiles: [8][8]i32,
    tile: i32 = 8,

    pub fn ground(p: Plates, c: Cell) Ground {
        const i = @divFloor(c.x + 32, p.tile);
        const j = @divFloor(c.y + 32, p.tile);
        if (i < 0 or j < 0 or i >= 8 or j >= 8) return .{ .lo = 0, .hi = 0 };
        const z = p.tiles[@intCast(j)][@intCast(i)];
        return .{ .lo = z, .hi = z };
    }
};

const Flat = struct {
    z: i32 = 0,
    pub fn ground(f: Flat, c: Cell) Ground {
        _ = c;
        return .{ .lo = f.z, .hi = f.z };
    }
};

fn station(at: Cell, axis: Dir, side: Dir, height: i32) Station {
    return .{ .start = at, .axis = axis, .side = side, .height = height };
}

test "a station's ends, its platform beside the middle of its bypass" {
    const s = station(.{ .x = 0, .y = 0 }, .east, .south, 3);
    try testing.expectEqual(Cell{ .x = 2, .y = 1 }, s.platform(0));
    try testing.expectEqual(Cell{ .x = 7, .y = 1 }, s.platform(platform_cells - 1));
    try testing.expectEqual(Head{ .at = .{ .x = 10, .y = 0 }, .dir = .east }, s.exit());
    try testing.expectEqual(Head{ .at = .{ .x = 0, .y = 0 }, .dir = .east }, s.entry());
    try testing.expectEqual(Rect{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 10, .y = 2 } }, s.rect());
    var t = s;
    t.in_at_start = false;
    try testing.expectEqual(Head{ .at = .{ .x = -1, .y = 0 }, .dir = .west }, t.exit());
}

test "a turn's curve is 28 m and leaves 4 m in from its block's outside" {
    // In along y = 0 heading east, out heading north: the block is 4 x 4,
    // and the line leaves up its east column.
    const c: Step = .{ .corner = .{ .at = .{ .x = 0, .y = 0 }, .dir = .east, .turn = .north, .height = 0 } };
    try testing.expectEqual(Head{ .at = .{ .x = 3, .y = -4 }, .dir = .north }, c.next());
    // Its ends, from the back edge of the first foundation to the top
    // edge of the block's last: 28 m along each way, the curve's radius.
    const in = Cell.middle(.{ .x = 0, .y = 0 });
    const out = Cell.middle(.{ .x = 3, .y = -3 });
    try testing.expectEqual(@as(f64, curve_m), (out[0]) - (in[0] - cell_m / 2));
    try testing.expectEqual(@as(f64, curve_m), (in[1]) - (out[1] - cell_m / 2));
}

test "a straight run is cut into segments of 16 m to 96 m" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (1..60) |run| {
        const steps = try arena.allocator().alloc(Step, run + 2);
        steps[0] = .{ .corner = .{ .at = .{ .x = 0, .y = 0 }, .dir = .east, .turn = .north, .height = 0 } };
        for (steps[1 .. run + 1]) |*s| s.* = .{ .straight = .{ .at = .{ .x = 0, .y = 0 }, .dir = .east, .from = 0, .to = 0 } };
        steps[run + 1] = steps[0];
        const segs = try segments(arena.allocator(), steps);
        var total: u32 = 0;
        for (segs) |seg| {
            try testing.expect(seg.cells <= max_segment);
            if (run >= min_segment) try testing.expect(seg.cells >= min_segment);
            try testing.expect(seg.between_turns);
            total += seg.cells;
        }
        try testing.expectEqual(@as(u32, @intCast(run)), total);
        try testing.expectEqual(std.math.divCeil(usize, run, max_segment) catch unreachable, segs.len);
    }
}

test "on flat ground a leg runs level, turns only after two foundations, and keeps every rule" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ground: Flat = .{};
    var stations = [_]Station{
        station(.{ .x = 0, .y = 0 }, .east, .south, 1),
        station(.{ .x = 40, .y = 30 }, .south, .west, 1),
    };
    const legs = try chain(arena.allocator(), testing.allocator, ground, &.{}, &stations);
    try testing.expectEqual(@as(usize, 1), legs.len);
    try testing.expect(legs[0].routed and legs[0].level);
    try testing.expectEqual(@as(?Broken, null), check(ground, &.{}, stations[0], stations[1], legs[0]));
    for (legs[0].steps) |s| try testing.expectEqual(@as(i32, 1), s.out());
}

test "a leg climbs a cliff at 25% and a low step at 12.5%" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // A straight east: a 2 m step, then a 20 m cliff.
    var steps: [60]Step = undefined;
    for (&steps, 0..) |*s, k| s.* = .{ .straight = .{ .at = .{ .x = @intCast(k), .y = 0 }, .dir = .east, .from = 0, .to = 0 } };
    const G = struct {
        pub fn ground(_: @This(), c: Cell) Ground {
            const z: i32 = if (c.x >= 40) 22 else if (c.x >= 15) 2 else 0;
            return .{ .lo = z, .hi = z };
        }
    };
    try testing.expect(try profile(testing.allocator, G{}, &steps, 1, 23));
    var rises = [_]u32{ 0, 0, 0 };
    for (steps) |s| rises[@abs(s.straight.to - s.straight.from)] += 1;
    // The 2 m step at 12.5%: 2 foundations of 1 m; the cliff mostly at 25%.
    try testing.expect(rises[2] >= 6);
    try testing.expect(rises[1] >= 2);
    for (steps[0..13]) |s| try testing.expectEqual(@as(i32, 1), s.straight.to);
    for (steps) |s| try testing.expect(@min(s.straight.from, s.straight.to) >= top(G.ground(.{}, s.straight.at)));
}

test "a leg goes round a factory in its way" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ground: Flat = .{};
    var stations = [_]Station{
        station(.{ .x = 0, .y = 0 }, .east, .south, 1),
        station(.{ .x = 40, .y = 0 }, .east, .south, 1),
    };
    const blocked = [_]Rect{ .{ .min = .{ .x = 15, .y = -6 }, .max = .{ .x = 25, .y = 6 } }, stations[0].rect(), stations[1].rect() };
    const legs = try chain(arena.allocator(), testing.allocator, ground, &blocked, &stations);
    try testing.expect(legs[0].routed);
    try testing.expectEqual(@as(?Broken, null), check(ground, &blocked, stations[0], stations[1], legs[0]));
    var turns: usize = 0;
    for (legs[0].steps) |s| turns += @intFromBool(s == .corner);
    try testing.expectEqual(@as(usize, 4), turns);
}

test "a leg dragged through a foundation runs through it, and keeps every rule" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ground: Flat = .{};
    var stations = [_]Station{
        station(.{ .x = 0, .y = 0 }, .east, .south, 1),
        station(.{ .x = 40, .y = 0 }, .east, .south, 1),
    };
    const blocked = [_]Rect{ stations[0].rect(), stations[1].rect() };
    const order = [_]usize{ 0, 1 };
    // Straight across, with no via; through a foundation 30 rows north
    // with one.
    const plain = try lines(arena.allocator(), testing.allocator, ground, &blocked, &stations, &.{&order});
    const far: Cell = .{ .x = 20, .y = -30 };
    const dragged = try linesVia(arena.allocator(), testing.allocator, ground, &blocked, &stations, &.{&order}, &.{&.{.{ .leg = 1, .at = far }}});
    try testing.expect(dragged[0].routed and dragged[0].level);
    try testing.expectEqual(@as(?Broken, null), check(ground, &blocked, stations[0], stations[1], dragged[0]));
    const covers = struct {
        fn of(st: Step, cell: Cell) bool {
            switch (st) {
                .straight => |t| return t.at.eql(cell),
                .corner => |c| {
                    for (0..corner_cells) |a| for (0..corner_cells) |b| {
                        if (c.at.add(c.dir, @intCast(a)).add(c.turn, @intCast(b)).eql(cell)) return true;
                    };
                    return false;
                },
            }
        }
    }.of;
    const through = for (dragged[0].steps) |st| {
        if (covers(st, far)) break true;
    } else false;
    try testing.expect(through);
    try testing.expect(dragged[0].meters() > plain[0].meters());
    // A via on a taken foundation leaves the leg unrouted.
    const into = try linesVia(arena.allocator(), testing.allocator, ground, &blocked, &stations, &.{&order}, &.{&.{.{ .leg = 1, .at = stations[1].bypass(3) }}});
    try testing.expect(!into[0].routed);
}

test "a leg goes round a lake over land, and bridges water only with no way round" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Flat land with a lake 12 foundations across between the stations,
    // 20 north to south; with `bay`, the water runs on north and south
    // past where a leg may wander, so there is no way round.
    const Lake = struct {
        bay: bool,
        pub fn ground(l: @This(), c: Cell) Ground {
            const wet = c.x >= 14 and c.x < 26 and (l.bay or (c.y >= -10 and c.y < 10));
            return if (wet) .{ .lo = -5, .hi = -5, .land = false, .sea = true } else .{ .lo = 0, .hi = 0 };
        }
    };
    for ([_]bool{ false, true }) |bay| {
        const ground: Lake = .{ .bay = bay };
        var stations = [_]Station{
            station(.{ .x = 0, .y = 0 }, .east, .south, 1),
            station(.{ .x = 40, .y = 0 }, .east, .south, 1),
        };
        const blocked = [_]Rect{ stations[0].rect(), stations[1].rect() };
        const legs = try chain(arena.allocator(), testing.allocator, ground, &blocked, &stations);
        try testing.expect(legs[0].routed);
        try testing.expectEqual(@as(?Broken, null), check(ground, &blocked, stations[0], stations[1], legs[0]));
        var wet: usize = 0;
        for (legs[0].steps) |st| switch (st) {
            .straight => |t| wet += @intFromBool(!ground.ground(t.at).land),
            .corner => |c| wet += @intFromBool(!blockGround(ground, c.at, c.dir, c.turn).land),
        };
        if (bay) {
            // Straight across: the 12 foundations of water, no more.
            try testing.expectEqual(@as(usize, 12), wet);
        } else {
            try testing.expectEqual(@as(usize, 0), wet);
        }
    }
}

test "check finds a steep ramp, a cut into the ground, and a short straight" {
    const ground: Flat = .{};
    const a = station(.{ .x = 0, .y = 0 }, .east, .south, 1);
    var b = station(.{ .x = 3, .y = 0 }, .east, .south, 1);
    var steps = [_]Step{
        .{ .straight = .{ .at = .{ .x = 10, .y = 0 }, .dir = .east, .from = 1, .to = 4 } },
    };
    b.start = .{ .x = 11, .y = 0 };
    const leg: Leg = .{ .from = 0, .to = 1, .steps = &steps, .segments = &.{.{ .first = 0, .cells = 1, .between_turns = false }}, .routed = true, .level = true };
    try testing.expectEqual(Broken{ .step = 0, .rule = .too_steep }, check(ground, &.{}, a, b, leg).?);
    steps[0].straight.to = 0;
    try testing.expectEqual(Broken{ .step = 0, .rule = .cuts_ground }, check(ground, &.{}, a, b, leg).?);
    var turns = [_]Step{
        .{ .corner = .{ .at = .{ .x = 10, .y = 0 }, .dir = .east, .turn = .south, .height = 1 } },
        .{ .straight = .{ .at = .{ .x = 13, .y = 4 }, .dir = .south, .from = 1, .to = 1 } },
        .{ .corner = .{ .at = .{ .x = 13, .y = 5 }, .dir = .south, .turn = .east, .height = 1 } },
    };
    const short: Leg = .{ .from = 0, .to = 1, .steps = &turns, .segments = &.{.{ .first = 1, .cells = 1, .between_turns = true }}, .routed = true, .level = true };
    try testing.expectEqual(Broken{ .step = 2, .rule = .short_straight }, check(ground, &.{}, a, b, short).?);
}

test "random stations on random plates: every leg routed keeps every rule" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x7a11_0001);
    const random = prng.random();
    var routed: usize = 0;
    var level: usize = 0;
    const cases = 60;
    for (0..cases) |_| {
        _ = arena.reset(.retain_capacity);
        var plates: Plates = .{ .tiles = undefined };
        for (&plates.tiles) |*row| for (row) |*z| {
            z.* = @as(i32, random.uintLessThan(u8, 4)) * 6;
        };
        var stations: [3]Station = undefined;
        var blocked: std.ArrayList(Rect) = .empty;
        for (&stations) |*s| {
            const axis: Dir = if (random.boolean()) .east else .south;
            const side: Dir = if (random.boolean()) axis.right() else axis.left();
            s.* = station(.{ .x = random.intRangeAtMost(i32, -30, 20), .y = random.intRangeAtMost(i32, -30, 20) }, axis, side, 0);
            s.height = stationTop(plates, s.*, 0);
            try blocked.append(arena.allocator(), s.rect());
        }
        // Stations that overlap are not a world fac lays out.
        const overlap = blk: {
            for (blocked.items, 0..) |r, i| for (blocked.items[i + 1 ..]) |o| {
                if (r.min.x < o.max.x + 2 and o.min.x < r.max.x + 2 and r.min.y < o.max.y + 2 and o.min.y < r.max.y + 2) break :blk true;
            };
            break :blk false;
        };
        if (overlap) continue;
        const legs = try chain(arena.allocator(), testing.allocator, plates, blocked.items, &stations);
        for (legs) |leg| {
            if (!leg.routed) continue;
            routed += 1;
            if (!leg.level) continue;
            level += 1;
            try testing.expectEqual(@as(?Broken, null), check(plates, blocked.items, stations[leg.from], stations[leg.to], leg));
        }
    }
    // Most legs find a way and a level line.
    try testing.expect(routed > cases / 2);
    try testing.expectEqual(routed, level);
}
