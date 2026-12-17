//! Straightening: belts laid with as few turns as the floor allows.
//!
//! `floor.lay` gives each belt its own track in each channel and a slot in
//! each column it passes, and steps every belt a row between a block's
//! output and the next block's input. That keeps belts apart, but it
//! leaves jogs: a one-cell step at most ports, and a staircase along a belt
//! that passes several columns. A Satisfactory player would lay the same
//! belts straight.
//!
//! This pass takes each belt up in turn and lays it again by the cheapest
//! way the other belts leave (rip-up and reroute, as chip routers clean up
//! after a first route), where a turn costs as much as several cells and a
//! crossing more than any number of turns. The new way is kept only when
//! it costs less than the old one, so no belt crosses more belts than it
//! did, the floor's crossings never rise, and no belt gains a turn. The
//! search is A* over a cell and the way the belt goes (Hart, Nilsson and
//! Raphael 1968), so a turn is a step of its own.
//!
//! A belt that is the only one at its end may move that end along the
//! side it stands on: an output anywhere down its block's east side, an
//! input anywhere down its block's west side, a terminal anywhere along
//! its edge. A port is a side, not a row (the block's manifold runs the
//! whole side), so that changes nothing a player builds but the belt. An
//! end other belts share (a split or a merge) stays where it is.
//!
//! Every floor rule holds (`floor.checkFloor`): belts stay inside the floor
//! and outside blocks, cross only where both run straight, and share cells
//! only with belts from the same port or to the same port. The floor faces
//! west, as `floor.lay` builds it before turning. Every tie breaks by
//! index, so the same floor straightens the same way.

const std = @import("std");
const Allocator = std.mem.Allocator;
const floor = @import("floor.zig");

const Graph = floor.Graph;
const Floor = floor.Floor;
const Point = floor.Point;
const Rect = floor.Rect;
const Side = floor.Side;

/// A belt's step: east, south, west, north.
const directions = [4]Point{ .{ .x = 1, .y = 0 }, .{ .x = 0, .y = 1 }, .{ .x = -1, .y = 0 }, .{ .x = 0, .y = -1 } };
const east: u2 = 0;

/// Costs: a fresh cell, a cell a related belt already takes (a split or a
/// merge runs along it), a turn, and a crossing. A turn is worth six cells
/// of belt; a crossing more than any route's turns and cells together.
const cost_cell: u64 = 2;
const cost_shared: u64 = 1;
const cost_turn: u64 = 12;
const cost_cross: u64 = 1 << 32;

/// Passes over every belt, at most; each stops early once no belt moves.
const max_rounds = 4;

/// What a cell holds for one belt, as `floor.checkFloor` reads it.
const Use = enum(u2) { across, along, bend };
const Occupant = struct { edge: u32, use: Use };

/// The way a belt meets the side or edge its end stands on: away from an
/// output port or an input terminal, toward an input port or an output
/// terminal. `out` is the side the output terminals stand on, the floor
/// facing west.
fn finalWay(graph: Graph, edge: u32, out: Side) u2 {
    return switch (graph.edges[edge].to) {
        .port => east,
        .terminal => switch (out) {
            .east => 0,
            .south => 1,
            .west => 2,
            .north => 3,
        },
    };
}

/// Turns along every belt of `f`, counting a belt that leaves its start,
/// or meets its end, other than straight out of or into the side it stands
/// on. `f` faces west, its output terminals on `out`.
pub fn bends(graph: Graph, f: Floor, out: Side) u64 {
    var count: u64 = 0;
    for (f.belts, 0..) |belt, edge| count += bendsOf(belt, east, finalWay(graph, @intCast(edge), out));
    return count;
}

fn wayOf(from: Point, to: Point) u2 {
    if (to.x > from.x) return 0;
    if (to.y > from.y) return 1;
    if (to.x < from.x) return 2;
    return 3;
}

fn bendsOf(belt: []const Point, first: u2, last: u2) u64 {
    if (belt.len < 2) return @intFromBool(first != last);
    var count: u64 = 0;
    var way = first;
    for (belt[0 .. belt.len - 1], belt[1..]) |a, b| {
        const next = wayOf(a, b);
        count += @intFromBool(next != way);
        way = next;
    }
    return count + @intFromBool(way != last);
}

const Grid = struct {
    graph: Graph,
    width: i64,
    height: i64,
    out: Side,
    blocked: []const bool,
    occupants: []std.ArrayList(Occupant),
    /// By edge: whether it shares a start or an end with the belt being
    /// laid (`relate` sets it), so the two may share cells.
    near: []bool,

    fn index(g: Grid, p: Point) usize {
        return @intCast(p.y * g.width + p.x);
    }
    fn point(g: Grid, cell: usize) Point {
        const w: usize = @intCast(g.width);
        return .{ .x = @intCast(cell % w), .y = @intCast(cell / w) };
    }
    /// Sets `near` for laying `edge`.
    fn relate(g: Grid, edge: u32) void {
        const e = g.graph.edges[edge];
        for (g.graph.edges, g.near) |other, *n| n.* = std.meta.eql(e.from, other.from) or std.meta.eql(e.to, other.to);
    }
    /// Whether the belt being laid may end, start, or turn in `cell`: no
    /// block, and no belt there but related ones.
    fn free(g: Grid, cell: usize) bool {
        if (g.blocked[cell]) return false;
        for (g.occupants[cell].items) |o| if (!g.near[o.edge]) return false;
        return true;
    }
    /// Whether the belt being laid may come into `cell` going `way`: no
    /// block, and every unrelated belt there runs straight across that
    /// way, so the two cross.
    fn enterable(g: Grid, cell: usize, way: u2) bool {
        if (g.blocked[cell]) return false;
        const across: Use = if (way % 2 == 0) .along else .across;
        for (g.occupants[cell].items) |o| {
            if (g.near[o.edge]) continue;
            if (o.use != across) return false;
        }
        return true;
    }
    /// Belts `edge` crosses running straight through `cell` going `way`.
    fn crossings(g: Grid, cell: usize, way: u2) u64 {
        const across: Use = if (way % 2 == 0) .along else .across;
        var count: u64 = 0;
        for (g.occupants[cell].items) |o| count += @intFromBool(o.use == across);
        return count;
    }
    fn cellCost(g: Grid, cell: usize) u64 {
        return if (g.occupants[cell].items.len > 0) cost_shared else cost_cell;
    }
    fn add(g: Grid, arena: Allocator, edge: u32, cells: []const Point) Allocator.Error!void {
        for (cells, 0..) |p, k| try g.occupants[g.index(p)].append(arena, .{ .edge = edge, .use = useAt(cells, k) });
    }
    fn remove(g: Grid, edge: u32, cells: []const Point) void {
        for (cells) |p| {
            const list = &g.occupants[g.index(p)];
            var k: usize = 0;
            while (k < list.items.len) {
                if (list.items[k].edge == edge) _ = list.orderedRemove(k) else k += 1;
            }
        }
    }
    /// What `cells` costs as a route for `edge`, by the same costs as the
    /// search, with `edge` itself off the floor.
    fn costOf(g: Grid, edge: u32, cells: []const Point) u64 {
        const last = finalWay(g.graph, edge, g.out);
        var total: u64 = 0;
        var way: u2 = east;
        for (cells, 0..) |p, k| {
            const cell = g.index(p);
            total += g.cellCost(cell);
            if (k + 1 == cells.len) {
                total += @as(u64, if (way != last) cost_turn else 0);
                break;
            }
            const next = wayOf(p, cells[k + 1]);
            if (next != way) {
                total += cost_turn;
            } else if (k > 0) {
                total += cost_cross * g.crossings(cell, way);
            }
            way = next;
        }
        return total;
    }
};

/// How `cells[k]` is used: its ends and turns are bends, the rest straight.
fn useAt(cells: []const Point, k: usize) Use {
    if (k == 0 or k + 1 == cells.len) return .bend;
    const a = cells[k - 1];
    const b = cells[k + 1];
    return if (a.y == b.y) .across else if (a.x == b.x) .along else .bend;
}

/// The box around `cells`, `margin` cells more all round.
fn boxOf(cells: []const Point, margin: i64) Rect {
    var lo = cells[0];
    var hi = cells[0];
    for (cells) |p| {
        lo = .{ .x = @min(lo.x, p.x), .y = @min(lo.y, p.y) };
        hi = .{ .x = @max(hi.x, p.x), .y = @max(hi.y, p.y) };
    }
    return .{ .x = lo.x - margin, .y = lo.y - margin, .width = hi.x - lo.x + 1 + 2 * margin, .height = hi.y - lo.y + 1 + 2 * margin };
}

/// How far round a belt's old way and its ends a new way may wander.
/// Most better ways run close to the old one, and a search kept to this
/// box looks at a small part of a big floor.
const reach = 4;

/// The box round `cells` and the spans `ends`, `reach` cells more all
/// round, where a new way for that belt is looked for.
fn regionOf(cells: []const Point, span: [2]Span) Rect {
    var box = boxOf(cells, 0);
    var lo: Point = .{ .x = box.x, .y = box.y };
    var hi: Point = .{ .x = box.x + box.width - 1, .y = box.y + box.height - 1 };
    for (span) |e| {
        lo = .{ .x = @min(lo.x, e.from.x), .y = @min(lo.y, e.from.y) };
        hi = .{ .x = @max(hi.x, e.to.x), .y = @max(hi.y, e.to.y) };
    }
    box = .{ .x = lo.x - reach, .y = lo.y - reach, .width = hi.x - lo.x + 1 + 2 * reach, .height = hi.y - lo.y + 1 + 2 * reach };
    return box;
}

fn inside(box: Rect, p: Point) bool {
    return p.x >= box.x and p.x < box.x + box.width and p.y >= box.y and p.y < box.y + box.height;
}

/// Whether any of `cells` lies in `box`.
fn touches(box: Rect, cells: []const Point) bool {
    for (cells) |p| {
        if (p.x >= box.x and p.x < box.x + box.width and p.y >= box.y and p.y < box.y + box.height) return true;
    }
    return false;
}

/// Every cell of `belt`, start to end.
fn cellsOf(arena: Allocator, belt: []const Point) Allocator.Error![]Point {
    var out: std.ArrayList(Point) = .empty;
    try out.append(arena, belt[0]);
    for (belt[0 .. belt.len - 1], belt[1..]) |from, to| {
        const step: Point = .{ .x = std.math.sign(to.x - from.x), .y = std.math.sign(to.y - from.y) };
        var p = from;
        while (!std.meta.eql(p, to)) {
            p = .{ .x = p.x + step.x, .y = p.y + step.y };
            try out.append(arena, p);
        }
    }
    return out.items;
}

/// Where an end may stand: one cell, or a run of cells down a side or
/// along an edge, from `from` to `to` inclusive.
const Span = struct { from: Point, to: Point };

fn spanOf(p: Point) Span {
    return .{ .from = p, .to = p };
}

/// Where `edge` may start and end on `f`: where it does now, unless it is
/// the only belt at that end.
fn ends(graph: Graph, f: Floor, edge: u32, out: Side) [2]Span {
    const e = graph.edges[edge];
    const belt = f.belts[edge];
    var share_from: u32 = 0;
    var share_to: u32 = 0;
    for (graph.edges) |other| {
        share_from += @intFromBool(std.meta.eql(other.from, e.from));
        share_to += @intFromBool(std.meta.eql(other.to, e.to));
    }
    const start: Span = if (share_from > 1) spanOf(belt[0]) else switch (e.from) {
        .port => |p| side(f.nodes[p.node], f.nodes[p.node].x + f.nodes[p.node].width),
        .terminal => .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 0, .y = f.height - 1 } },
    };
    const last = belt[belt.len - 1];
    const finish: Span = if (share_to > 1) spanOf(last) else switch (e.to) {
        .port => |p| side(f.nodes[p.node], f.nodes[p.node].x - 1),
        .terminal => switch (out) {
            .east => .{ .from = .{ .x = f.width - 1, .y = 0 }, .to = .{ .x = f.width - 1, .y = f.height - 1 } },
            .north => .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = f.width - 1, .y = 0 } },
            .south => .{ .from = .{ .x = 0, .y = f.height - 1 }, .to = .{ .x = f.width - 1, .y = f.height - 1 } },
            // Strips below the floor keep their rows.
            .west => spanOf(last),
        },
    };
    return .{ start, finish };
}

/// The cells at column `x` beside `rect`, its full height.
fn side(rect: Rect, x: i64) Span {
    return .{ .from = .{ .x = x, .y = rect.y }, .to = .{ .x = x, .y = rect.y + rect.height - 1 } };
}

fn inSpan(s: Span, p: Point) bool {
    return p.x >= s.from.x and p.x <= s.to.x and p.y >= s.from.y and p.y <= s.to.y;
}

/// A least cost from `p`, going `way`, to a cell of `s` met going `last`:
/// `step` for every cell to the span, and the turns no way avoids. Going
/// `last` already, a belt that is not in line with the span, or is past
/// it, turns off and back on: two turns. Going another way, it turns at
/// least once.
fn estimate(s: Span, p: Point, way: u2, last: u2, step: u64) u64 {
    const dx = @max(s.from.x - p.x, 0, p.x - s.to.x);
    const dy = @max(s.from.y - p.y, 0, p.y - s.to.y);
    const cells = @as(u64, @intCast(dx + dy)) * step;
    if (way != last) return cells + cost_turn;
    const in_line = switch (last) {
        0 => dy == 0 and p.x <= s.to.x,
        1 => dx == 0 and p.y <= s.to.y,
        2 => dy == 0 and p.x >= s.from.x,
        3 => dx == 0 and p.y >= s.from.y,
    };
    return cells + if (in_line) 0 else 2 * cost_turn;
}

/// A state waiting in the search: `cost` so far plus `guess`, the
/// estimate of what is left. Among equal costs the one nearer the end
/// goes first, which keeps the search off the many ways that cost the
/// same; then by state, so ties always break the same way.
const Entry = struct { cost: u64, guess: u64, state: u32 };

fn entryOrder(_: void, a: Entry, b: Entry) std.math.Order {
    return switch (std.math.order(a.cost, b.cost)) {
        .eq => switch (std.math.order(a.guess, b.guess)) {
            .eq => std.math.order(a.state, b.state),
            else => |o| o,
        },
        else => |o| o,
    };
}

/// Room for the search, reused from belt to belt: a state is a cell and
/// the way the belt came into it. `seen` holds the search that last set a
/// state's `dist`, so nothing is cleared between searches.
const Search = struct {
    dist: []u64,
    prev: []u32,
    seen: []u32,
    stamp: u32 = 0,
    /// States whose cost so far and guess, crossings aside, reach this
    /// are left out.
    limit: u64 = std.math.maxInt(u64),
    queue: std.PriorityQueue(Entry, void, entryOrder) = .empty,

    const none = std.math.maxInt(u32);
    const start_mark = none - 1;

    fn get(s: *const Search, state: u32) u64 {
        return if (s.seen[state] == s.stamp) s.dist[state] else std.math.maxInt(u64);
    }
    fn set(s: *Search, arena: Allocator, state: u32, cost: u64, from: u32, guess: u64) Allocator.Error!void {
        if (cost % cost_cross + guess >= s.limit) return;
        s.seen[state] = s.stamp;
        s.dist[state] = cost;
        s.prev[state] = from;
        try s.queue.push(arena, .{ .cost = cost + guess, .guess = guess, .state = state });
    }
};

/// How far past the old way's cost, crossings aside, a new way may run
/// when it crosses fewer belts: four turns. The search goes no further,
/// so a belt that must cross another does not search the whole floor for
/// a way round first. A way that crosses as many belts must cost less
/// than the old one, so the search stops at the old cost.
const slack = 4 * cost_turn;

fn limitOf(old: u64) u64 {
    return if (old >= cost_cross) old % cost_cross + slack else old;
}

/// The cheapest way for `edge` from `start` to `finish` on `grid`, its
/// cells start to end, or null when none is free inside `box` whose cost,
/// crossings aside, comes under `limit`.
fn search(arena: Allocator, grid: Grid, s: *Search, edge: u32, start: Span, finish: Span, box: Rect, limit: u64) Allocator.Error!?[]Point {
    s.stamp += 1;
    s.limit = limit;
    s.queue.items.len = 0;
    const last = finalWay(grid.graph, edge, grid.out);
    // A cell costs less only where a related belt runs.
    var alone = true;
    for (grid.near, 0..) |n, other| alone = alone and (!n or other == edge);
    const step_least = if (alone) cost_cell else cost_shared;
    var y = start.from.y;
    while (y <= start.to.y) : (y += 1) {
        var x = start.from.x;
        while (x <= start.to.x) : (x += 1) {
            const p: Point = .{ .x = x, .y = y };
            const cell = grid.index(p);
            if (!grid.free(cell)) continue;
            const state: u32 = @intCast(cell * 4 + east);
            try s.set(arena, state, grid.cellCost(cell), Search.start_mark, estimate(finish, p, east, last, step_least));
        }
    }
    var best: ?u32 = null;
    var best_cost: u64 = std.math.maxInt(u64);
    while (s.queue.pop()) |top| {
        if (top.cost >= best_cost) break;
        const state = top.state;
        const cost = s.get(state);
        const cell: usize = state / 4;
        const p = grid.point(cell);
        const way: u2 = @intCast(state % 4);
        if (top.cost != cost + estimate(finish, p, way, last, step_least)) continue;
        if (inSpan(finish, p) and grid.free(cell) and way != last +% 2) {
            const total = cost + @as(u64, if (way != last) cost_turn else 0);
            if (total < best_cost) {
                best_cost = total;
                best = state;
            }
        }
        const at_start = s.prev[state] == Search.start_mark;
        for (0..4) |dd| {
            const d: u2 = @intCast(dd);
            if (d == way +% 2) continue;
            const turn = d != way;
            var step: u64 = 0;
            if (turn) {
                if (!grid.free(cell)) continue;
                step += cost_turn;
            } else if (!at_start) {
                step += cost_cross * grid.crossings(cell, way);
            }
            const q: Point = .{ .x = p.x + directions[d].x, .y = p.y + directions[d].y };
            if (q.x < 0 or q.y < 0 or q.x >= grid.width or q.y >= grid.height or !inside(box, q)) continue;
            const next = grid.index(q);
            if (!grid.enterable(next, d)) continue;
            step += grid.cellCost(next);
            const ns: u32 = @intCast(next * 4 + d);
            if (cost + step < s.get(ns)) try s.set(arena, ns, cost + step, state, estimate(finish, q, d, last, step_least));
        }
    }
    const end = best orelse return null;
    var cells: std.ArrayList(Point) = .empty;
    var state = end;
    while (true) {
        try cells.append(arena, grid.point(state / 4));
        if (s.prev[state] == Search.start_mark) break;
        state = s.prev[state];
    }
    std.mem.reverse(Point, cells.items);
    // A way that comes back to a cell it took is not a belt.
    for (cells.items, 0..) |a, k| for (cells.items[k + 1 ..]) |b| {
        if (std.meta.eql(a, b)) return null;
    };
    return cells.items;
}

/// Lays each belt of `f` again with fewer turns where the other belts
/// leave room, keeping every floor rule, and sets `f.crossings` to what
/// the floor now shows. `f` faces west, its output terminals on `out`;
/// `f.inputs` and `f.outputs` are set from the belts after.
pub fn straighten(arena: Allocator, graph: Graph, f: *Floor, out: Side) Allocator.Error!void {
    if (graph.edges.len == 0) return;
    // The floor as laid, straightened belt by belt.
    var best = try State.init(arena, graph, f.*, out);
    try best.loadAll();
    try best.improve();
    var best_score = best.score();
    // Then every belt laid again from an empty floor, in a few orders,
    // and straightened the same way; the best floor wins.
    for (0..orders) |which| {
        const order = try orderOf(arena, graph, f.*, which);
        var state = try State.init(arena, graph, f.*, out);
        if (!try state.routeAll(order)) continue;
        try state.improve();
        const sc = state.score();
        if (sc.better(best_score)) {
            best = state;
            best_score = sc;
        }
    }
    f.belts = best.belts;
    f.crossings = best_score.crossings;
}

/// How many orders belts are laid in from an empty floor.
const orders = 4;

/// The order `which` lays belts in: longest first, shortest first, last
/// edge first, and every other belt first.
fn orderOf(arena: Allocator, graph: Graph, f: Floor, which: usize) Allocator.Error![]u32 {
    const n = graph.edges.len;
    const order = try arena.alloc(u32, n);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    const Ctx = struct {
        f: Floor,
        fn span(c: @This(), e: u32) i64 {
            const b = c.f.belts[e];
            const a = b[0];
            const z = b[b.len - 1];
            return @as(i64, @intCast(@abs(a.x - z.x) + @abs(a.y - z.y)));
        }
        fn longer(c: @This(), a: u32, b: u32) bool {
            const sa = c.span(a);
            const sb = c.span(b);
            return if (sa != sb) sa > sb else a < b;
        }
        fn shorter(c: @This(), a: u32, b: u32) bool {
            const sa = c.span(a);
            const sb = c.span(b);
            return if (sa != sb) sa < sb else a < b;
        }
    };
    const ctx: Ctx = .{ .f = f };
    switch (which) {
        0 => std.mem.sort(u32, order, ctx, Ctx.longer),
        1 => std.mem.sort(u32, order, ctx, Ctx.shorter),
        2 => std.mem.reverse(u32, order),
        else => {
            var k: usize = 0;
            var i: u32 = 0;
            while (i < n) : (i += 2) {
                order[k] = i;
                k += 1;
            }
            i = 1;
            while (i < n) : (i += 2) {
                order[k] = i;
                k += 1;
            }
        },
    }
    return order;
}

/// A floor's belts by what straightening weighs: crossings, then turns,
/// then cells.
const Score = struct {
    crossings: u64,
    bends: u64,
    cells: u64,

    fn better(a: Score, b: Score) bool {
        if (a.crossings != b.crossings) return a.crossings < b.crossings;
        if (a.bends != b.bends) return a.bends < b.bends;
        return a.cells < b.cells;
    }
};

/// Belts on a floor being straightened, with the grid they stand on.
const State = struct {
    arena: Allocator,
    graph: Graph,
    out: Side,
    grid: Grid,
    /// By edge: the cells it takes, start to end; empty until laid.
    laid: [][]Point,
    /// By edge: the cells it turns in, as `Floor.belts`.
    belts: [][]const Point,
    search: Search,
    /// The floor as laid, for where each belt may start and end.
    temp: Floor,

    fn init(arena: Allocator, graph: Graph, f: Floor, out: Side) Allocator.Error!State {
        const cells: usize = @intCast(f.width * f.height);
        const blocked = try arena.alloc(bool, cells);
        @memset(blocked, false);
        for (f.nodes) |r| {
            var y = r.y;
            while (y < r.y + r.height) : (y += 1) @memset(blocked[@intCast(y * f.width + r.x)..][0..@intCast(r.width)], true);
        }
        const occupants = try arena.alloc(std.ArrayList(Occupant), cells);
        for (occupants) |*o| o.* = .empty;
        const s: Search = .{
            .dist = try arena.alloc(u64, cells * 4),
            .prev = try arena.alloc(u32, cells * 4),
            .seen = try arena.alloc(u32, cells * 4),
        };
        @memset(s.seen, 0);
        const laid = try arena.alloc([]Point, f.belts.len);
        for (laid) |*c| c.* = &.{};
        return .{
            .arena = arena,
            .graph = graph,
            .out = out,
            .grid = .{ .graph = graph, .width = f.width, .height = f.height, .out = out, .blocked = blocked, .occupants = occupants, .near = try arena.alloc(bool, graph.edges.len) },
            .laid = laid,
            .belts = try arena.dupe([]const Point, f.belts),
            .search = s,
            .temp = f,
        };
    }

    /// Puts every belt down where the floor has it.
    fn loadAll(st: *State) Allocator.Error!void {
        for (st.belts, st.laid, 0..) |belt, *c, edge| {
            c.* = try cellsOf(st.arena, belt);
            try st.grid.add(st.arena, @intCast(edge), c.*);
        }
    }

    /// Lays every belt in `order` by the cheapest way left on the whole
    /// floor; false when one finds no way.
    fn routeAll(st: *State, order: []const u32) Allocator.Error!bool {
        const whole: Rect = .{ .x = 0, .y = 0, .width = st.grid.width, .height = st.grid.height };
        for (order) |edge| {
            st.grid.relate(edge);
            const span = ends(st.graph, st.temp, edge, st.out);
            const found = (try search(st.arena, st.grid, &st.search, edge, span[0], span[1], whole, std.math.maxInt(u64))) orelse return false;
            st.laid[edge] = found;
            st.belts[edge] = try floor.simplify(st.arena, found);
            try st.grid.add(st.arena, edge, found);
        }
        return true;
    }

    fn score(st: State) Score {
        var crossings: u64 = 0;
        for (st.grid.occupants) |list| {
            for (list.items, 0..) |a, i| for (list.items[i + 1 ..]) |b| {
                if ((a.use == .across and b.use == .along) or (a.use == .along and b.use == .across)) crossings += 1;
            };
        }
        var turns: u64 = 0;
        var cells: u64 = 0;
        for (st.laid, 0..) |c, edge| {
            turns += bendsOf(c, east, finalWay(st.graph, @intCast(edge), st.out));
            cells += c.len;
        }
        return .{ .crossings = crossings, .bends = turns, .cells = cells };
    }

    /// Lays each belt again where that costs less, round after round.
    /// A belt is laid again in a round only when it has a turn or a
    /// crossing, and, after the first round, when a belt that moved since
    /// it was last laid ran near it, before or after: within the box round
    /// its cells, two cells more all round.
    fn improve(st: *State) Allocator.Error!void {
        const arena = st.arena;
        const grid = st.grid;
        const graph = st.graph;
        const out = st.out;
        const laid = st.laid;
        const belts = st.belts;
        const boxes = try arena.alloc(Rect, laid.len);
        const stale = try arena.alloc(bool, laid.len);
        @memset(stale, true);
        for (0..max_rounds) |_| {
            var moved = false;
            for (laid, 0..) |*c, index| {
                const edge: u32 = @intCast(index);
                if (!stale[index]) continue;
                stale[index] = false;
                const last = finalWay(graph, edge, out);
                grid.remove(edge, c.*);
                if (bendsOf(c.*, east, last) == 0 and grid.costOf(edge, c.*) < cost_cross) {
                    try grid.add(arena, edge, c.*);
                    continue;
                }
                grid.relate(edge);
                const old = grid.costOf(edge, c.*);
                const span = ends(graph, st.temp, edge, out);
                if (try search(arena, grid, &st.search, edge, span[0], span[1], regionOf(c.*, span), limitOf(old))) |found| {
                    if (grid.costOf(edge, found) < old and bendsOf(found, east, last) <= bendsOf(c.*, east, last)) {
                        // Every belt near either way goes stale.
                        for (laid, boxes, stale) |other, *box, *flag| {
                            box.* = boxOf(other, 2);
                            flag.* = flag.* or touches(box.*, c.*) or touches(box.*, found);
                        }
                        stale[index] = false;
                        c.* = found;
                        belts[index] = try floor.simplify(arena, found);
                        moved = true;
                    }
                }
                try grid.add(arena, edge, c.*);
            }
            if (!moved) break;
        }
    }
};
