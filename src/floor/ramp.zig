//! Belts that cross go over one another on ramps, the way a player builds
//! them, so no two belts cross on one level and no lift is needed.
//!
//! At every crossing one belt runs along the flow and one across it; the
//! one across goes over, a level up. A belt rises to that level on a ramp
//! and comes down on another, each `ramp_cells` long and straight: the
//! game lets a belt climb at up to 35 degrees but not climb and turn at
//! once (satisfactory.wiki.gg, Conveyor Belts), so every turn is level
//! and every ramp a straight run. A level is `level_cm` up: a belt is 1 m
//! tall (satisfactory.wiki.gg), so one a level up just clears one under
//! it. Over `ramp_cells` of 2 m that is 1 m up over 8 m, a 12.5% slope
//! (about 7 degrees): one 1 m foundation ramp, well inside the game's limit.
//! A ramp also keeps `corner_cells` of level belt from any turn, so no
//! belt climbs straight out of a corner; where a crossing leaves no room
//! but at a corner, the belt rises there on a lift that turns with it.
//!
//! A belt stays on the floor at its ends, where another belt shares its
//! cell (a split or a merge), and where it goes under; it is up where it
//! goes over. Between, a ramp needs a straight run of `ramp_cells` with
//! nothing on it. Where there is none, the floor gets room: rows or
//! columns no block stands across are put in, lengthening that run, and
//! the belts are routed again. Room only grows, so a ramp that fits keeps
//! fitting, and each round fits one more. Only where no row or column can
//! go in, the crossing turns round, the belt along the flow going over;
//! only where that finds no room either does a belt rise on a lift.
//!
//! Deterministic: belts, cells, and candidates go in index order.

const std = @import("std");
const Allocator = std.mem.Allocator;
const floor = @import("floor.zig");

const Graph = floor.Graph;
const Floor = floor.Floor;
const Point = floor.Point;
const Point3 = floor.Point3;

/// Cells a ramp runs to climb one level.
pub const ramp_cells = 4;
/// Cells a belt runs level after a turn before a ramp, and after a ramp
/// before a turn: 4 m, so no belt climbs straight out of a corner.
pub const corner_cells = 2;
/// How high a level is.
pub const level_cm = 100;
/// A cell, as `floor_plan.cell_cm` sets it.
pub const cell_cm = 200;

/// The most rounds of adding room before what is left rises on lifts.
const max_rounds = 4096;

fn crossing(a: anytype, b: @TypeOf(a)) bool {
    return (a == .x and b == .y) or (a == .y and b == .x);
}

/// What a belt's cell asks of its level.
const Need = enum { free, floor_, up };

/// Raises the belts of `f` over one another where they cross, the run
/// across the flow over the one along it unless only the other way has
/// room; `along_x` says the flow runs
/// along x. Sets `routes`, `ramps`, and `lifts`, and grows `f` where a
/// ramp needs room.
pub fn raise(arena: Allocator, graph: Graph, f: *Floor, along_x: bool) Allocator.Error!void {
    // Crossings where the belt along the flow goes over instead, where
    // the one across had no room: each turned once at most.
    var turned: std.ArrayList(Point) = .empty;
    var rounds: u32 = 0;
    while (true) : (rounds += 1) {
        const planned = try plan(arena, f.*, along_x, turned.items);
        if (planned.wants.len > 0 and rounds < max_rounds) {
            const grown = for (planned.wants) |want| {
                if (try makeRoom(arena, f, want)) break true;
            } else false;
            if (grown) continue;
            // No room anywhere: the first crossing still without a ramp
            // goes the other way, if it has not yet.
            const flipped = for (planned.wants) |want| {
                const at = (try cellsOf(arena, f.belts[want.belt])).cells[want.up];
                const seen = for (turned.items) |p| {
                    if (std.meta.eql(p, at)) break true;
                } else false;
                if (seen) continue;
                try turned.append(arena, at);
                break true;
            } else false;
            if (flipped) continue;
        }
        try floor.setTerminals(arena, graph, f);
        try floor.measure(arena, f);
        f.routes = planned.routes;
        f.ramps = planned.ramps;
        f.lifts = planned.lifts;
        f.level_crossings = planned.left;
        return;
    }
}

/// A ramp that found no room: on `belt`, a straight run of `ramp_cells`
/// was wanted between its cells `from` and `to` (indices along it).
const Want = struct {
    belt: u32,
    from: usize,
    to: usize,
    /// The cell it goes over there, by index.
    up: usize,
};

const Plan = struct {
    routes: []const []const Point3,
    ramps: u64,
    lifts: u64,
    left: u64,
    wants: []const Want,
};

/// Each belt's cells in the order it flows.
fn cellsOf(arena: Allocator, belt: []const Point) Allocator.Error!struct { cells: []const Point, turns: []const bool } {
    var cells: std.ArrayList(Point) = .empty;
    var turns: std.ArrayList(bool) = .empty;
    try cells.append(arena, belt[0]);
    try turns.append(arena, false);
    for (belt[0..belt.len -| 1], belt[@min(1, belt.len)..], 0..) |a, b, run| {
        const step: Point = .{ .x = std.math.sign(b.x - a.x), .y = std.math.sign(b.y - a.y) };
        if (run > 0) turns.items[turns.items.len - 1] = true;
        var p = a;
        while (!std.meta.eql(p, b)) {
            p = .{ .x = p.x + step.x, .y = p.y + step.y };
            try cells.append(arena, p);
            try turns.append(arena, false);
        }
    }
    return .{ .cells = cells.items, .turns = turns.items };
}

/// Routes every belt, and says where a ramp found no room.
fn plan(arena: Allocator, f: Floor, along_x: bool, turned: []const Point) Allocator.Error!Plan {
    const Use = struct { belt: u32, index: u32, way: enum { x, y, end } };
    const grid = try arena.alloc(std.ArrayList(Use), @intCast(f.width * f.height));
    for (grid) |*list| list.* = .empty;
    const cells = try arena.alloc([]const Point, f.belts.len);
    const turns = try arena.alloc([]const bool, f.belts.len);
    for (f.belts, cells, turns, 0..) |belt, *c, *t, b| {
        const of = try cellsOf(arena, belt);
        c.* = of.cells;
        t.* = of.turns;
        for (of.cells, of.turns, 0..) |p, turn, i| {
            const end = i == 0 or i == of.cells.len - 1 or turn;
            const way: @TypeOf(@as(Use, undefined).way) = if (end) .end else if (of.cells[i - 1].y == p.y) .x else .y;
            try grid[@intCast(p.y * f.width + p.x)].append(arena, .{ .belt = @intCast(b), .index = @intCast(i), .way = way });
        }
    }
    // What each cell asks: up where the belt crosses over another, on the
    // floor at its ends, where it goes under, and where it shares a cell.
    const needs = try arena.alloc([]Need, f.belts.len);
    for (needs, cells) |*n, c| {
        n.* = try arena.alloc(Need, c.len);
        @memset(n.*, .free);
        n.*[0] = .floor_;
        n.*[c.len - 1] = .floor_;
    }
    const over: @TypeOf(@as(Use, undefined).way) = if (along_x) .y else .x;
    // Shared cells first: a split or a merge stays on the floor.
    for (grid) |list| {
        for (list.items, 0..) |a, i| for (list.items[i + 1 ..]) |b| {
            if (crossing(a.way, b.way)) continue;
            needs[a.belt][a.index] = .floor_;
            needs[b.belt][b.index] = .floor_;
        };
    }
    // Then crossings: the belt across the flow over, unless only the
    // other one can leave the floor there, or the crossing was turned.
    for (grid, 0..) |list, cell| {
        const here: Point = .{ .x = @intCast(cell % @as(usize, @intCast(f.width))), .y = @intCast(cell / @as(usize, @intCast(f.width))) };
        const flip = for (turned) |p| {
            if (std.meta.eql(p, here)) break true;
        } else false;
        for (list.items, 0..) |a, i| for (list.items[i + 1 ..]) |b| {
            if (!crossing(a.way, b.way)) continue;
            var up = if ((a.way == over) != flip) a else b;
            var down = if ((a.way == over) != flip) b else a;
            if (needs[up.belt][up.index] == .floor_ and needs[down.belt][down.index] != .floor_) std.mem.swap(Use, &up, &down);
            if (needs[up.belt][up.index] == .floor_) continue;
            needs[up.belt][up.index] = .up;
            needs[down.belt][down.index] = .floor_;
        };
    }
    // Crossings neither way could clear: both belts stay on the floor.
    var left: u64 = 0;
    for (grid) |list| {
        for (list.items, 0..) |a, i| for (list.items[i + 1 ..]) |b| {
            if (!crossing(a.way, b.way)) continue;
            left += @intFromBool(needs[a.belt][a.index] == needs[b.belt][b.index]);
        };
    }

    var wants: std.ArrayList(Want) = .empty;
    const routes = try arena.alloc([]const Point3, f.belts.len);
    var ramps: u64 = 0;
    var lifts: u64 = 0;
    for (needs, cells, turns, routes, 0..) |n, c, t, *route, b| {
        // Where the level changes: (index, level), in order.
        var marks: std.ArrayList(struct { index: usize, level: u8 }) = .empty;
        var i: usize = 0;
        while (i < n.len) {
            if (n[i] != .up) {
                i += 1;
                continue;
            }
            // The run of cells between two on the floor that holds this
            // one up: rise after the first, come down before the second.
            var zero_before = i;
            while (n[zero_before] != .floor_) zero_before -= 1;
            var zero_after = i;
            while (n[zero_after] != .floor_) zero_after += 1;
            var last_up = i;
            for (i..zero_after) |k| {
                if (n[k] == .up) last_up = k;
            }
            const rise = rampIn(t, zero_before, i, .latest);
            const fall = rampIn(t, last_up, zero_after, .earliest);
            if (rise) |foot| {
                try marks.append(arena, .{ .index = foot, .level = 0 });
                try marks.append(arena, .{ .index = foot + ramp_cells, .level = 1 });
                ramps += 1;
            } else {
                try wants.append(arena, .{ .belt = @intCast(b), .from = zero_before, .to = i, .up = i });
                const at = cornerIn(t, zero_before, i, i) orelse @max(zero_before, i - 1);
                try marks.append(arena, .{ .index = at, .level = 0 });
                try marks.append(arena, .{ .index = at, .level = 1 });
                lifts += 1;
            }
            if (fall) |top| {
                try marks.append(arena, .{ .index = top, .level = 1 });
                try marks.append(arena, .{ .index = top + ramp_cells, .level = 0 });
                ramps += 1;
            } else {
                try wants.append(arena, .{ .belt = @intCast(b), .from = last_up, .to = zero_after, .up = last_up });
                const at = cornerIn(t, last_up, zero_after, last_up) orelse @min(zero_after, last_up + 1);
                try marks.append(arena, .{ .index = at, .level = 1 });
                try marks.append(arena, .{ .index = at, .level = 0 });
                lifts += 1;
            }
            i = zero_after;
        }
        if (marks.items.len == 0) {
            route.* = &.{};
            continue;
        }
        // The route: every turn and every mark, each at its level.
        var points: std.ArrayList(Point3) = .empty;
        var level: u8 = 0;
        var m: usize = 0;
        for (c, t, 0..) |p, turn, k| {
            const end = k == 0 or k == c.len - 1;
            var marked = false;
            while (m < marks.items.len and marks.items[m].index == k) : (m += 1) {
                level = marks.items[m].level;
                const point: Point3 = .{ .x = p.x, .y = p.y, .level = level };
                // One ramp's foot can be the next one's.
                if (points.items.len == 0 or !std.meta.eql(points.getLast(), point)) try points.append(arena, point);
                marked = true;
            }
            if ((end or turn) and !marked) try points.append(arena, .{ .x = p.x, .y = p.y, .level = level });
        }
        route.* = points.items;
    }
    return .{ .routes = routes, .ramps = ramps, .lifts = lifts, .left = left, .wants = wants.items };
}

/// Where a ramp `ramp_cells` long fits between cells `from` and `to` of
/// a belt, turning nowhere between its foot and its top: its foot, the
/// latest or the earliest that fits; null when none does.
fn rampIn(turns: []const bool, from: usize, to: usize, which: enum { latest, earliest }) ?usize {
    if (to < from + ramp_cells) return null;
    const last = to - ramp_cells;
    var k: usize = 0;
    while (k <= last - from) : (k += 1) {
        const foot = if (which == .latest) last - k else from + k;
        if (clearOfCorners(turns, foot)) return foot;
    }
    return null;
}

/// Whether a ramp with its foot at `foot` runs straight and stays
/// `corner_cells` clear of every turn, so no belt climbs out of a corner.
fn clearOfCorners(turns: []const bool, foot: usize) bool {
    const lo = foot -| (corner_cells - 1);
    const hi = @min(turns.len, foot + ramp_cells + corner_cells);
    for (turns[lo..hi]) |turn| {
        if (turn) return false;
    }
    return true;
}

/// The turn between cells `from` and `to` nearest `near`, where a belt
/// can rise on a lift that turns with it; null when there is none.
fn cornerIn(turns: []const bool, from: usize, to: usize, near: usize) ?usize {
    var best: ?usize = null;
    for (from..to + 1) |k| {
        if (!turns[k]) continue;
        const d = if (k > near) k - near else near - k;
        if (best == null or d < (if (best.? > near) best.? - near else near - best.?)) best = k;
    }
    return best;
}

/// Puts rows or columns into `f` so `want` holds a straight run of
/// `ramp_cells`: in the longest straight piece between its cells, across
/// a line no block stands on or next to. False when there is no such line.
fn makeRoom(arena: Allocator, f: *Floor, want: Want) Allocator.Error!bool {
    const of = try cellsOf(arena, f.belts[want.belt]);
    // Straight pieces between `from` and `to`, broken at turns.
    var pieces: std.ArrayList([2]usize) = .empty;
    var start = want.from;
    for (want.from + 1..want.to + 1) |k| {
        if (k == want.to or of.turns[k]) {
            try pieces.append(arena, .{ start, k });
            start = k;
        }
    }
    std.mem.sort([2]usize, pieces.items, {}, struct {
        fn less(_: void, a: [2]usize, b: [2]usize) bool {
            if (a[1] - a[0] != b[1] - b[0]) return a[1] - a[0] > b[1] - b[0];
            return a[0] < b[0];
        }
    }.less);
    for (pieces.items) |piece| {
        const a = of.cells[piece[0]];
        const b = of.cells[piece[1]];
        // A ramp in this piece stays clear of turns at or near its ends.
        const before = nearTurn(of.turns, piece[0], .back);
        const after = nearTurn(of.turns, piece[1], .on);
        const need = ramp_cells + before + after;
        if (piece[1] - piece[0] >= need) continue;
        const add: i64 = @intCast(need - (piece[1] - piece[0]));
        const rows = a.x == b.x;
        const lo = if (rows) @min(a.y, b.y) else @min(a.x, b.x);
        const hi = if (rows) @max(a.y, b.y) else @max(a.x, b.x);
        var at = hi;
        while (at > lo) : (at -= 1) {
            const clear = for (f.nodes) |r| {
                const r0 = if (rows) r.y else r.x;
                const r1 = r0 + (if (rows) r.height else r.width);
                if (at >= r0 and at <= r1) break false;
            } else true;
            if (!clear) continue;
            try insert(arena, f, rows, at, add);
            return true;
        }
    }
    return false;
}

/// How many cells short of `corner_cells` the nearest turn at or beyond
/// cell `at` (going `way`) stands.
fn nearTurn(turns: []const bool, at: usize, way: enum { back, on }) usize {
    for (0..corner_cells) |d| {
        const k = if (way == .back) (if (at >= d) at - d else return 0) else at + d;
        if (k >= turns.len) return 0;
        if (turns[k]) return corner_cells - d;
    }
    return 0;
}

/// Puts `count` rows (or columns) in at `at`: everything at or past it
/// moves on, and belts across it grow.
fn insert(arena: Allocator, f: *Floor, rows: bool, at: i64, count: i64) Allocator.Error!void {
    const move = struct {
        fn point(p: Point, r: bool, a: i64, n: i64) Point {
            var q = p;
            if (r and q.y >= a) q.y += n;
            if (!r and q.x >= a) q.x += n;
            return q;
        }
    }.point;
    const rects = try arena.alloc(floor.Rect, f.nodes.len);
    for (rects, f.nodes) |*r, old| {
        r.* = old;
        if (rows and old.y >= at) r.y += count;
        if (!rows and old.x >= at) r.x += count;
    }
    const belts = try arena.alloc([]const Point, f.belts.len);
    for (belts, f.belts) |*belt, old| {
        const points = try arena.alloc(Point, old.len);
        for (points, old) |*p, q| p.* = move(q, rows, at, count);
        belt.* = points;
    }
    f.nodes = rects;
    f.belts = belts;
    if (rows) f.height += count else f.width += count;
}

const testing = std.testing;

/// Checks a raised floor: belts that cross stand a level apart there,
/// every ramp is straight and `ramp_cells` long and `corner_cells` clear
/// of any turn, every turn is level, and
/// a route runs through its belt's cells. Returns the crossings left on
/// one level.
pub fn checkRaised(arena: Allocator, f: Floor) !u64 {
    // Each belt's level at each of its cells, in eighths of a level.
    const levels = try arena.alloc([]i64, f.belts.len);
    for (levels, f.belts, 0..) |*l, belt, b| {
        const of = try cellsOf(arena, belt);
        l.* = try arena.alloc(i64, of.cells.len);
        @memset(l.*, 0);
        const route = if (b < f.routes.len) f.routes[b] else &.{};
        if (route.len == 0) continue;
        // Walk the route along the cells.
        var k: usize = 0;
        for (route[0 .. route.len - 1], route[1..]) |p, q| {
            while (!(of.cells[k].x == p.x and of.cells[k].y == p.y)) k += 1;
            const from = k;
            var to = k;
            while (!(of.cells[to].x == q.x and of.cells[to].y == q.y)) to += 1;
            if (from == to) continue; // a lift
            const steps: i64 = @intCast(to - from);
            if (p.level != q.level) {
                try testing.expectEqual(@as(i64, ramp_cells), steps);
                try testing.expect(clearOfCorners(of.turns, from));
            }
            for (from..to + 1) |c| {
                const s: i64 = @intCast(c - from);
                l.*[c] = @divTrunc(8 * @as(i64, p.level) * (steps - s) + 8 * @as(i64, q.level) * s, steps);
            }
            k = to;
        }
        for (of.turns, l.*) |turn, level| if (turn) try testing.expect(level == 0 or level == 8);
    }
    // Where two belts share a cell: a level apart, or both on the floor;
    // and the crossings left on one level, counted.
    var left: u64 = 0;
    for (f.belts, 0..) |a, i| for (f.belts, 0..) |b, j| {
        if (i >= j or a.len < 2 or b.len < 2) continue;
        const ca = try cellsOf(arena, a);
        const cb = try cellsOf(arena, b);
        for (ca.cells, 0..) |p, x| for (cb.cells, 0..) |q, y| {
            if (!std.meta.eql(p, q)) continue;
            const la = levels[i][x];
            const lb = levels[j][y];
            const apart = @abs(la - lb) >= 8;
            try testing.expect(apart or (la == 0 and lb == 0));
            const straight_a = x > 0 and x < ca.cells.len - 1 and !ca.turns[x];
            const straight_b = y > 0 and y < cb.cells.len - 1 and !cb.turns[y];
            const across = straight_a and straight_b and (ca.cells[x - 1].x == p.x) != (cb.cells[y - 1].x == q.x);
            if (across and !apart) left += 1;
        };
    };
    return left;
}

test "a crossing goes over on ramps, with room made for them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A belt down x = 3 from y = 0 to y = 6, crossed at y = 3 by one along
    // y = 3: too close to either end for a ramp.
    const graph: Graph = .{
        .nodes = &.{},
        .inputs = 2,
        .outputs = 2,
        .edges = &.{
            .{ .from = .{ .terminal = 0 }, .to = .{ .terminal = 0 } },
            .{ .from = .{ .terminal = 1 }, .to = .{ .terminal = 1 } },
        },
    };
    var f: Floor = .{
        .width = 7,
        .height = 7,
        .nodes = &.{},
        .columns = &.{},
        .inputs = &.{},
        .outputs = &.{},
        .belts = &.{ &.{ .{ .x = 0, .y = 3 }, .{ .x = 6, .y = 3 } }, &.{ .{ .x = 3, .y = 0 }, .{ .x = 3, .y = 6 } } },
        .loops = &.{ false, false },
        .crossings = 1,
    };
    try raise(arena, graph, &f, true);
    try testing.expectEqual(@as(u64, 2), f.ramps);
    try testing.expectEqual(@as(u64, 0), f.lifts);
    try testing.expectEqual(@as(usize, 0), f.routes[0].len);
    // Room made: the belt across the flow runs 5 cells up, 5 down, around
    // the crossing.
    try testing.expect(f.height >= 1 + 2 * ramp_cells);
    try testing.expectEqual(@as(u64, 0), try checkRaised(arena, f));
}
