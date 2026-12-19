//! Packing a floor toward a target fill, the way chip placers pack a die.
//!
//! `floor.lay` sets blocks in columns by depth, so each column is as wide
//! as its widest block and as tall as its tallest stack: a deep, narrow
//! plan leaves most of the floor open. Chip placement meets the same gap
//! and closes it in two ways, both here:
//!
//! - `anneal`: floorplanning by simulated annealing over a sequence pair
//!   (Murata et al. 1995). Two orders of the blocks say, for every pair,
//!   which is west of the other or north of it; any pair of orders packs
//!   without overlaps. Annealing swaps blocks in the orders and keeps what
//!   lowers the floor's area plus an estimate of its belt length.
//! - `spring`: analytic placement. Each belt is a spring pulling its
//!   output port to just west of its input port; solving the springs puts
//!   blocks where their belts are short, all piled up. Spreading then
//!   sets them out by cumulative area, west to east and north to south,
//!   sets each down at the nearest free place, and slides each north and
//!   west as far as it goes without passing what feeds it.
//!
//! Both aim at a fill: block cells over the floor's cells. As chip tools
//! leave room to route by inflating each cell, each block here is padded
//! with open cells all round, the padding chosen so blocks cover the fill
//! of their padded area; packing is then tight and the padding is where
//! belts run. Then a maze router (Lee 1961, as Dijkstra's search) lays
//! each belt, shortest first, in cells no block takes, crossing another
//! belt only where both run straight, and sharing cells only with belts
//! from the same port or to the same port (a split or a merge). A belt
//! that finds no way grows the floor's margins and routes all again.
//!
//! The floor keeps every rule `floor.lay`'s does (`floor.checkFloor`), and
//! is scored the same way. It is deterministic: the annealer draws from a
//! fixed seed, and every tie breaks by index. Floats are fine here: they
//! only choose where blocks go, and every count is whole.

const std = @import("std");
const Allocator = std.mem.Allocator;
const floor = @import("floor.zig");
const straighten = @import("straighten.zig");
const compact = @import("compact.zig");
const spine = @import("spine.zig");

const Graph = floor.Graph;
const Floor = floor.Floor;
const Options = floor.Options;
const Point = floor.Point;
const Rect = floor.Rect;
const Side = floor.Side;
const End = floor.End;

/// The fills tried, in percent, when `Pack.fill` is null.
pub const targets = [_]u8{ 80, 70, 60, 50, 40, 30 };

/// The seed every annealer starts from.
const seed = 0xF100_0FAC;

/// Lays `graph` out as `options.pack` says: in columns with `floor.lay`,
/// or packed. Packed, it tries each fill of `targets` (or the one asked
/// for) and keeps the fittest floor, then the fewest crossings, and
/// straightens the one it keeps. Where no packed floor routes, the floor
/// is laid in columns.
pub fn lay(arena: Allocator, graph: Graph, options: Options) Allocator.Error!Floor {
    const placer = options.pack.placer;
    if (placer == .columns or graph.nodes.len == 0) return floor.lay(arena, graph, options);
    if (placer == .spine) return spine.lay(arena, graph, options);
    var best: ?Floor = null;
    const list: []const u8 = if (options.pack.fill) |fill| &.{fill} else &targets;
    for (list) |target| {
        const laid = (try packAt(arena, graph, options, placer, target)) orelse continue;
        if (best) |b| {
            const better = laid.fitness() < b.fitness() or (laid.fitness() == b.fitness() and laid.crossings < b.crossings);
            if (!better) continue;
        }
        best = laid;
    }
    var laid = best orelse return floor.lay(arena, graph, options);
    // The floor kept, its belts laid again with fewer turns as `floor.lay`
    // lays its own (`straighten.zig`), then turned to face `options.in`.
    const out: Side = @fromBackingInt(@backingInt(Side.west) +% options.in.turnsTo(options.out));
    try straighten.straighten(arena, graph, &laid, out);
    try compact.compact(arena, &laid);
    try straighten.nudge(arena, graph, &laid, out);
    try compact.compact(arena, &laid);
    try floor.setTerminals(arena, graph, &laid);
    try floor.measure(arena, &laid);
    laid.bends = straighten.bends(graph, laid, out);
    const turns = Side.west.turnsTo(options.in);
    var turned: u2 = 0;
    while (turned != turns) : (turned +%= 1) laid = try floor.turnClockwise(arena, laid);
    return laid;
}

/// A block's size and its padded footprint, west to east and north to
/// south, with its port columns: one cell west of it for inputs and one
/// east for outputs.
const Shape = struct {
    width: i64,
    height: i64,
    /// Padded: width + 2 port columns + pad, height + pad.
    foot_w: i64,
    foot_h: i64,
    /// The block's corner inside its footprint.
    in_x: i64,
    in_y: i64,
};

/// Everything both placers and the router share.
const Setup = struct {
    graph: Graph,
    shapes: []const Shape,
    loops: []const bool,
    topo: []const u32,
    /// Where the output terminals stand, turned so the input side is west.
    out: Side,
};

/// `graph` packed at fill `target` (percent), routed and scored but not
/// straightened, facing west as `lay` works on it; null when it does not
/// pack.
fn packAt(arena: Allocator, graph: Graph, options: Options, placer: floor.Placer, target: u8) Allocator.Error!?Floor {
    const n = graph.nodes.len;
    const loops = try arena.alloc(bool, graph.edges.len);
    @memset(loops, false);
    const topo = try floor.flowOrder(arena, graph, loops);
    const pad = padFor(graph, target);
    const shapes = try arena.alloc(Shape, n);
    for (graph.nodes, shapes) |node, *shape| {
        const ports = @max(node.inputs, node.outputs, 1);
        const width: i64 = @max(node.width, 1);
        const height = floor.roundUpEven(@max(@as(i64, node.height), 2 * @as(i64, ports)));
        shape.* = .{
            .width = width,
            .height = height,
            .foot_w = width + 2 + pad,
            .foot_h = height + pad,
            .in_x = 1 + @divFloor(pad, 2),
            .in_y = @divFloor(pad, 2),
        };
    }
    const setup: Setup = .{
        .graph = graph,
        .shapes = shapes,
        .loops = loops,
        .topo = topo,
        .out = @fromBackingInt(@backingInt(Side.west) +% options.in.turnsTo(options.out)),
    };
    const at = switch (placer) {
        .columns, .spine => unreachable,
        .anneal => try anneal(arena, setup),
        .spring => try spring(arena, setup),
    };
    for ([_]i64{ 2, 4, 8 }) |margin| {
        var laid = (try route(arena, setup, at, margin)) orelse continue;
        laid.placed_by = placer;
        laid.fill_target = target;
        return laid;
    }
    return null;
}

/// The least padding, in cells all round a block's footprint, at which
/// the blocks cover at most `target` percent of their padded footprints.
fn padFor(graph: Graph, target: u8) i64 {
    var pad: i64 = 0;
    while (pad < 32) : (pad += 1) {
        var blocks: i64 = 0;
        var padded: i64 = 0;
        for (graph.nodes) |node| {
            const ports = @max(node.inputs, node.outputs, 1);
            const width: i64 = @max(node.width, 1);
            const height = floor.roundUpEven(@max(@as(i64, node.height), 2 * @as(i64, ports)));
            blocks += width * height;
            padded += (width + 2 + pad) * (height + pad);
        }
        if (blocks * 100 <= padded * target) return pad;
    }
    return pad;
}

/// Where a port's cell stands from its block's footprint corner.
fn portAt(setup: Setup, node: u32, port: u32, output: bool) Point {
    const shape = setup.shapes[node];
    const spec = setup.graph.nodes[node];
    return if (output)
        .{ .x = shape.in_x + shape.width, .y = shape.in_y + 2 * floor.spread(shape.height, spec.outputs, port) }
    else
        .{ .x = shape.in_x - 1, .y = shape.in_y + 2 * floor.spread(shape.height, spec.inputs, port) + 1 };
}

// ------------------------------------------------------------ annealing

/// Footprint corners from a sequence pair: `j` west of `i` when it comes
/// before `i` in both orders, north of `i` when before in `first` and
/// after in `second`.
fn packPair(setup: Setup, first: []const u32, second_at: []const u32, at: []Point) Point {
    var size: Point = .{ .x = 0, .y = 0 };
    for (first, 0..) |i, k| {
        var x: i64 = 0;
        var y: i64 = 0;
        for (first[0..k]) |j| {
            if (second_at[j] < second_at[i]) {
                x = @max(x, at[j].x + setup.shapes[j].foot_w);
            } else {
                y = @max(y, at[j].y + setup.shapes[j].foot_h);
            }
        }
        at[i] = .{ .x = x, .y = y };
        size.x = @max(size.x, x + setup.shapes[i].foot_w);
        size.y = @max(size.y, y + setup.shapes[i].foot_h);
    }
    return size;
}

/// The cost a placer lowers: the packed area plus an estimate of the
/// cells belts take, each from its output port to its input port. A belt
/// that runs back against the flow must go round, so it counts thrice.
fn cost(setup: Setup, at: []const Point, size: Point) f64 {
    var wire: i64 = 0;
    for (setup.graph.edges) |e| {
        const from: ?Point = switch (e.from) {
            .port => |p| add(at[p.node], portAt(setup, p.node, p.port, true)),
            .terminal => null,
        };
        const to: ?Point = switch (e.to) {
            .port => |p| add(at[p.node], portAt(setup, p.node, p.port, false)),
            .terminal => null,
        };
        if (from) |a| {
            if (to) |b| {
                const dx = b.x - a.x;
                wire += absi(b.y - a.y) + if (dx >= 1) dx else 3 * (1 - dx) + 4;
            } else wire += switch (setup.out) {
                .east => size.x - a.x,
                .north => a.y,
                .south => size.y - a.y,
                .west => a.x + 4,
            };
        } else if (to) |b| {
            wire += b.x;
        } else wire += size.x;
    }
    return @as(f64, @floatFromInt(size.x * size.y)) + 2 * @as(f64, @floatFromInt(wire));
}

fn add(a: Point, b: Point) Point {
    return .{ .x = a.x + b.x, .y = a.y + b.y };
}

/// Footprint corners by simulated annealing over a sequence pair, from a
/// start of every block in one row in flow order.
fn anneal(arena: Allocator, setup: Setup) Allocator.Error![]Point {
    const n = setup.shapes.len;
    const first = try arena.dupe(u32, setup.topo);
    const second = try arena.dupe(u32, setup.topo);
    const second_at = try arena.alloc(u32, n);
    for (second, 0..) |v, k| second_at[v] = @intCast(k);
    const at = try arena.alloc(Point, n);
    const best_at = try arena.alloc(Point, n);
    var current = cost(setup, at, packPair(setup, first, second_at, at));
    @memcpy(best_at, at);
    var best = current;
    if (n < 2) return best_at;

    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const Move = struct { kind: u2, a: u32, b: u32 };
    const apply = struct {
        fn run(m: Move, f1: []u32, s1: []u32, s_at: []u32) void {
            if (m.kind != 1) std.mem.swap(u32, &f1[m.a], &f1[m.b]);
            if (m.kind != 0) {
                std.mem.swap(u32, &s1[m.a], &s1[m.b]);
                s_at[s1[m.a]] = m.a;
                s_at[s1[m.b]] = m.b;
            }
        }
    }.run;
    const pick = struct {
        fn run(r: std.Random, count: usize) Move {
            const a = r.uintLessThan(u32, @intCast(count));
            var b = r.uintLessThan(u32, @intCast(count - 1));
            if (b >= a) b += 1;
            return .{ .kind = @intCast(r.uintLessThan(u32, 3)), .a = a, .b = b };
        }
    }.run;

    // The first temperature: the mean rise of a few random moves.
    var rise: f64 = 0;
    var rises: f64 = 0;
    for (0..32) |_| {
        const m = pick(random, n);
        apply(m, first, second, second_at);
        const c = cost(setup, at, packPair(setup, first, second_at, at));
        if (c > current) {
            rise += c - current;
            rises += 1;
        }
        apply(m, first, second, second_at);
    }
    _ = packPair(setup, first, second_at, at);
    var temperature = if (rises > 0) rise / rises else 1;
    const coldest = temperature * 0.002;
    const steps = 40 * n;
    while (temperature > coldest) : (temperature *= 0.9) {
        for (0..steps) |_| {
            const m = pick(random, n);
            apply(m, first, second, second_at);
            const c = cost(setup, at, packPair(setup, first, second_at, at));
            const keep = c <= current or random.float(f64) < std.math.exp((current - c) / temperature);
            if (keep) {
                current = c;
                if (c < best) {
                    best = c;
                    @memcpy(best_at, at);
                }
            } else apply(m, first, second, second_at);
        }
    }
    return best_at;
}

// ----------------------------------------------------------- springs

/// Footprint corners by springs along belts, then spreading.
fn spring(arena: Allocator, setup: Setup) Allocator.Error![]Point {
    const n = setup.shapes.len;
    const graph = setup.graph;
    // Start from the columns: x by depth, y by place in the column.
    const column = try floor.columnsBy(arena, graph, setup.loops, setup.topo, .early);
    var columns: u32 = 0;
    for (column) |c| columns = @max(columns, c + 1);
    const column_w = try arena.alloc(i64, columns);
    @memset(column_w, 0);
    for (column, setup.shapes) |c, s| column_w[c] = @max(column_w[c], s.foot_w);
    const column_x = try arena.alloc(i64, columns);
    var east: i64 = 0;
    for (column_w, column_x) |w, *x| {
        x.* = east;
        east += w;
    }
    const x = try arena.alloc(f64, n);
    const y = try arena.alloc(f64, n);
    const start_x = try arena.alloc(f64, n);
    const start_y = try arena.alloc(f64, n);
    const stacked = try arena.alloc(i64, columns);
    @memset(stacked, 0);
    var south: i64 = 0;
    for (0..n) |i| {
        x[i] = @floatFromInt(column_x[column[i]]);
        y[i] = @floatFromInt(stacked[column[i]]);
        stacked[column[i]] += setup.shapes[i].foot_h;
        south = @max(south, stacked[column[i]]);
        start_x[i] = x[i];
        start_y[i] = y[i];
    }
    const east_f: f64 = @floatFromInt(east);
    const south_f: f64 = @floatFromInt(south);

    // Gauss-Seidel: each block moves to where its springs balance. A
    // spring pulls a belt's input port two cells east of its output port
    // and level with it; a belt that loops back pulls only rows, weakly.
    const anchor = 0.05;
    for (0..200) |_| {
        for (0..n) |i| {
            var sx: f64 = anchor * start_x[i];
            var wx: f64 = anchor;
            var sy: f64 = anchor * start_y[i];
            var wy: f64 = anchor;
            for (graph.edges, setup.loops) |e, back| {
                const weight: f64 = if (back) 0.25 else 1;
                switch (e.from) {
                    .port => |p| if (p.node == i) {
                        const mine = portAt(setup, p.node, p.port, true);
                        switch (e.to) {
                            .port => |q| {
                                if (q.node == i) continue;
                                const theirs = portAt(setup, q.node, q.port, false);
                                if (!back) {
                                    sx += weight * (x[q.node] + flt(theirs.x) - 2 - flt(mine.x));
                                    wx += weight;
                                }
                                sy += weight * (y[q.node] + flt(theirs.y) - flt(mine.y));
                                wy += weight;
                            },
                            .terminal => switch (setup.out) {
                                .east => {
                                    sx += east_f - flt(mine.x);
                                    wx += 1;
                                },
                                .north => {
                                    sy += -flt(mine.y);
                                    wy += 1;
                                },
                                .south => {
                                    sy += south_f - flt(mine.y);
                                    wy += 1;
                                },
                                .west => {
                                    sx += -flt(mine.x);
                                    wx += 0.25;
                                },
                            },
                        }
                    },
                    .terminal => {},
                }
                switch (e.to) {
                    .port => |q| if (q.node == i) {
                        const mine = portAt(setup, q.node, q.port, false);
                        switch (e.from) {
                            .port => |p| {
                                if (p.node == i) continue;
                                const theirs = portAt(setup, p.node, p.port, true);
                                if (!back) {
                                    sx += weight * (x[p.node] + flt(theirs.x) + 2 - flt(mine.x));
                                    wx += weight;
                                }
                                sy += weight * (y[p.node] + flt(theirs.y) - flt(mine.y));
                                wy += weight;
                            },
                            .terminal => {
                                sx += -flt(mine.x);
                                wx += 1;
                            },
                        }
                    },
                    .terminal => {},
                }
            }
            x[i] = sx / wx;
            y[i] = sy / wy;
        }
    }

    // Spreading: by cumulative area in each direction, so the blocks keep
    // their order and fill a region about as wide as the springs left them.
    var area: f64 = 0;
    for (setup.shapes) |s| area += flt(s.foot_w * s.foot_h);
    var min_x: f64 = std.math.inf(f64);
    var max_x: f64 = -std.math.inf(f64);
    var min_y: f64 = std.math.inf(f64);
    var max_y: f64 = -std.math.inf(f64);
    for (x, y) |px, py| {
        min_x = @min(min_x, px);
        max_x = @max(max_x, px);
        min_y = @min(min_y, py);
        max_y = @max(max_y, py);
    }
    var mean_w: f64 = 0;
    var mean_h: f64 = 0;
    for (setup.shapes) |s| {
        mean_w += flt(s.foot_w) / flt(@intCast(n));
        mean_h += flt(s.foot_h) / flt(@intCast(n));
    }
    const aspect = std.math.clamp((max_x - min_x + mean_w) / (max_y - min_y + mean_h), 0.5, 4.0);
    const region = area / 0.8;
    const region_w = @sqrt(region * aspect);
    const region_h = region / region_w;
    const target_x = try spreadAxis(arena, setup, x, region_w, .x);
    const target_y = try spreadAxis(arena, setup, y, region_h, .y);

    // Setting down: west first, each at the nearest corner that overlaps
    // nothing set down so far.
    const order = try arena.alloc(u32, n);
    for (order, 0..) |*o, k| o.* = @intCast(k);
    std.mem.sort(u32, order, SortBy{ .key = target_x, .tie = target_y }, SortBy.less);
    const at = try arena.alloc(Point, n);
    const placed = try arena.alloc(bool, n);
    @memset(placed, false);
    var xs: std.ArrayList(i64) = .empty;
    var ys: std.ArrayList(i64) = .empty;
    for (order) |i| {
        const s = setup.shapes[i];
        const want: Point = .{ .x = @intFromFloat(@round(@max(target_x[i], 0))), .y = @intFromFloat(@round(@max(target_y[i], 0))) };
        xs.clearRetainingCapacity();
        ys.clearRetainingCapacity();
        try xs.append(arena, want.x);
        try ys.append(arena, want.y);
        try xs.append(arena, 0);
        try ys.append(arena, 0);
        for (0..n) |j| {
            if (!placed[j]) continue;
            const o = setup.shapes[j];
            try xs.append(arena, at[j].x + o.foot_w);
            try xs.append(arena, @max(at[j].x - s.foot_w, 0));
            try ys.append(arena, at[j].y + o.foot_h);
            try ys.append(arena, @max(at[j].y - s.foot_h, 0));
        }
        var best: ?Point = null;
        var best_d: i64 = 0;
        for (ys.items) |cy| for (xs.items) |cx| {
            const p: Point = .{ .x = cx, .y = cy };
            if (overlapsAny(setup, at, placed, i, p)) continue;
            const d = absi(cx - want.x) + absi(cy - want.y);
            if (best == null or d < best_d or (d == best_d and (cy < best.?.y or (cy == best.?.y and cx < best.?.x)))) {
                best = p;
                best_d = d;
            }
        };
        at[i] = best.?;
        placed[i] = true;
    }

    // Sliding: north as far as it goes, then west as far as it goes
    // without passing the east side of what feeds it.
    for (0..3) |_| {
        std.mem.sort(u32, order, SortBy{ .key = try toF(arena, at, .y), .tie = try toF(arena, at, .x) }, SortBy.less);
        for (order) |i| {
            while (at[i].y > 0 and !overlapsAny(setup, at, placed, i, .{ .x = at[i].x, .y = at[i].y - 1 })) at[i].y -= 1;
        }
        std.mem.sort(u32, order, SortBy{ .key = try toF(arena, at, .x), .tie = try toF(arena, at, .y) }, SortBy.less);
        for (order) |i| {
            var least: i64 = 0;
            for (graph.edges, setup.loops) |e, back| {
                if (back or e.from != .port or e.to != .port or e.to.port.node != i or e.from.port.node == i) continue;
                const p = e.from.port.node;
                least = @max(least, at[p].x + setup.shapes[p].foot_w);
            }
            while (at[i].x > least and !overlapsAny(setup, at, placed, i, .{ .x = at[i].x - 1, .y = at[i].y })) at[i].x -= 1;
        }
    }
    return at;
}

fn absi(v: i64) i64 {
    return if (v < 0) -v else v;
}

fn flt(v: i64) f64 {
    return @floatFromInt(v);
}

const SortBy = struct {
    key: []const f64,
    tie: []const f64,
    fn less(s: SortBy, a: u32, b: u32) bool {
        if (s.key[a] != s.key[b]) return s.key[a] < s.key[b];
        if (s.tie[a] != s.tie[b]) return s.tie[a] < s.tie[b];
        return a < b;
    }
};

fn toF(arena: Allocator, at: []const Point, comptime axis: enum { x, y }) Allocator.Error![]f64 {
    const out = try arena.alloc(f64, at.len);
    for (out, at) |*o, p| o.* = flt(if (axis == .x) p.x else p.y);
    return out;
}

/// Each block's place along an axis, spread so each takes its share of
/// `length` by its footprint's area, in the order `pos` puts them.
fn spreadAxis(arena: Allocator, setup: Setup, pos: []const f64, length: f64, comptime axis: enum { x, y }) Allocator.Error![]f64 {
    const n = pos.len;
    const order = try arena.alloc(u32, n);
    for (order, 0..) |*o, k| o.* = @intCast(k);
    const zeros = try arena.alloc(f64, n);
    for (zeros, 0..) |*z, k| z.* = flt(@intCast(k));
    std.mem.sort(u32, order, SortBy{ .key = pos, .tie = zeros }, SortBy.less);
    var total: f64 = 0;
    for (setup.shapes) |s| total += flt(s.foot_w * s.foot_h);
    const out = try arena.alloc(f64, n);
    var before: f64 = 0;
    for (order) |i| {
        const s = setup.shapes[i];
        const own = flt(s.foot_w * s.foot_h);
        const size = flt(if (axis == .x) s.foot_w else s.foot_h);
        out[i] = length * (before + own / 2) / total - size / 2;
        before += own;
    }
    return out;
}

fn overlapsAny(setup: Setup, at: []const Point, placed: []const bool, i: usize, p: Point) bool {
    const s = setup.shapes[i];
    for (0..at.len) |j| {
        if (j == i or !placed[j]) continue;
        const o = setup.shapes[j];
        if (p.x < at[j].x + o.foot_w and at[j].x < p.x + s.foot_w and p.y < at[j].y + o.foot_h and at[j].y < p.y + s.foot_h) return true;
    }
    return false;
}

// ------------------------------------------------------------- routing

/// What a cell holds for one belt (as `floor.checkFloor` reads it): a
/// straight run west to east (`across`) or north to south (`along`), or a
/// turn or an end.
const Use = enum(u2) { across, along, bend };

const Occupant = struct { edge: u32, use: Use };

/// A belt's step: east, south, west, north.
const directions = [4]Point{ .{ .x = 1, .y = 0 }, .{ .x = 0, .y = 1 }, .{ .x = -1, .y = 0 }, .{ .x = 0, .y = -1 } };

/// Costs, in tenths of a cell: a fresh cell, a cell a related belt already
/// takes (a split or a merge), a turn, and a crossing.
const cost_cell = 10;
const cost_shared = 1;
const cost_turn = 3;
const cost_cross = 80;

const State = struct { cost: u64, state: u32 };

fn stateOrder(_: void, a: State, b: State) std.math.Order {
    return switch (std.math.order(a.cost, b.cost)) {
        .eq => std.math.order(a.state, b.state),
        else => |o| o,
    };
}

/// Lays every belt between blocks whose footprints stand at `at`, inside
/// `margin` cells of open floor all round: a floor facing west, or null
/// when a belt finds no way.
fn route(arena: Allocator, setup: Setup, at: []const Point, margin: i64) Allocator.Error!?Floor {
    const graph = setup.graph;
    const n = graph.nodes.len;
    var size: Point = .{ .x = 0, .y = 0 };
    for (at, setup.shapes) |p, s| {
        size.x = @max(size.x, p.x + s.foot_w);
        size.y = @max(size.y, p.y + s.foot_h);
    }
    const width = size.x + 2 * margin;
    const height = size.y + 2 * margin;
    const cells: usize = @intCast(width * height);
    const rects = try arena.alloc(Rect, n);
    for (rects, at, setup.shapes) |*r, p, s| r.* = .{ .x = p.x + s.in_x + margin, .y = p.y + s.in_y + margin, .width = s.width, .height = s.height };

    // Blocks, and each port's cell, kept for its own belts.
    const blocked = try arena.alloc(bool, cells);
    @memset(blocked, false);
    for (rects) |r| {
        var y = r.y;
        while (y < r.y + r.height) : (y += 1) @memset(blocked[@intCast(y * width + r.x)..][0..@intCast(r.width)], true);
    }
    const PortKey = struct { node: u32, port: u32, output: bool };
    const port_of = try arena.alloc(?PortKey, cells);
    @memset(port_of, null);
    for (graph.nodes, 0..) |node, i| {
        for (0..node.inputs) |k| {
            const p = add(.{ .x = rects[i].x - setup.shapes[i].in_x, .y = rects[i].y - setup.shapes[i].in_y }, portAt(setup, @intCast(i), @intCast(k), false));
            port_of[@intCast(p.y * width + p.x)] = .{ .node = @intCast(i), .port = @intCast(k), .output = false };
        }
        for (0..node.outputs) |k| {
            const p = add(.{ .x = rects[i].x - setup.shapes[i].in_x, .y = rects[i].y - setup.shapes[i].in_y }, portAt(setup, @intCast(i), @intCast(k), true));
            port_of[@intCast(p.y * width + p.x)] = .{ .node = @intCast(i), .port = @intCast(k), .output = true };
        }
    }
    const occupants = try arena.alloc(std.ArrayList(Occupant), cells);
    for (occupants) |*o| o.* = .empty;

    // Shortest belts first, by their estimate; ties by index.
    const order = try arena.alloc(u32, graph.edges.len);
    const estimate = try arena.alloc(f64, graph.edges.len);
    const index_f = try arena.alloc(f64, graph.edges.len);
    for (order, estimate, index_f, graph.edges, 0..) |*o, *est, *idx, e, k| {
        o.* = @intCast(k);
        idx.* = flt(@intCast(k));
        const a: Point = switch (e.from) {
            .port => |p| portCell(setup, rects, p.node, p.port, true),
            .terminal => .{ .x = 0, .y = -1 },
        };
        const b: Point = switch (e.to) {
            .port => |p| portCell(setup, rects, p.node, p.port, false),
            .terminal => .{ .x = width - 1, .y = -1 },
        };
        est.* = flt(absi(b.x - a.x)) + if (a.y >= 0 and b.y >= 0) flt(absi(b.y - a.y)) else 0;
    }
    std.mem.sort(u32, order, SortBy{ .key = estimate, .tie = index_f }, SortBy.less);

    const terminal_in = try arena.alloc(?Point, graph.inputs);
    const terminal_out = try arena.alloc(?Point, graph.outputs);
    @memset(terminal_in, null);
    @memset(terminal_out, null);
    const belts = try arena.alloc([]const Point, graph.edges.len);
    const states: usize = cells * 8;
    const dist = try arena.alloc(u64, states);
    const prev = try arena.alloc(u32, states);
    const none = std.math.maxInt(u32);
    var queue: std.PriorityQueue(State, void, stateOrder) = .empty;
    var sources: std.ArrayList(u32) = .empty;
    var path: std.ArrayList(Point) = .empty;

    const Router = struct {
        setup: Setup,
        width: i64,
        height: i64,
        blocked: []const bool,
        port_of: []const ?PortKey,
        occupants: []const std.ArrayList(Occupant),

        fn related(r: @This(), a: u32, b: u32) bool {
            const ea = r.setup.graph.edges[a];
            const eb = r.setup.graph.edges[b];
            return std.meta.eql(ea.from, eb.from) or std.meta.eql(ea.to, eb.to);
        }
        fn ownPort(r: @This(), edge: u32, key: PortKey) bool {
            const e = r.setup.graph.edges[edge];
            if (key.output) return e.from == .port and e.from.port.node == key.node and e.from.port.port == key.port;
            return e.to == .port and e.to.port.node == key.node and e.to.port.port == key.port;
        }
        /// Whether a belt may end, start, or turn in a cell: no block, no
        /// other port, and no belt but related ones.
        fn free(r: @This(), edge: u32, cell: usize) bool {
            if (r.blocked[cell]) return false;
            if (r.port_of[cell]) |key| if (!r.ownPort(edge, key)) return false;
            for (r.occupants[cell].items) |o| if (!r.related(edge, o.edge)) return false;
            return true;
        }
        /// For a belt running straight through a cell in direction `d`:
        /// null when it cannot, else whether it crosses a belt there.
        fn through(r: @This(), edge: u32, cell: usize, d: u2) ?bool {
            if (r.blocked[cell]) return null;
            if (r.port_of[cell]) |key| if (!r.ownPort(edge, key)) return null;
            var crosses = false;
            for (r.occupants[cell].items) |o| {
                if (r.related(edge, o.edge)) continue;
                const want: Use = if (d % 2 == 0) .along else .across;
                if (o.use != want) return null;
                crosses = true;
            }
            return crosses;
        }
        fn shared(r: @This(), cell: usize) bool {
            return r.occupants[cell].items.len > 0;
        }
    };
    const router: Router = .{ .setup = setup, .width = width, .height = height, .blocked = blocked, .port_of = port_of, .occupants = occupants };

    for (order) |edge_index| {
        const edge: u32 = edge_index;
        const e = graph.edges[edge];
        // Where it may start.
        sources.clearRetainingCapacity();
        switch (e.from) {
            .port => |p| {
                const c = portCell(setup, rects, p.node, p.port, true);
                try sources.append(arena, @intCast(c.y * width + c.x));
            },
            .terminal => |t| if (terminal_in[t]) |c| {
                try sources.append(arena, @intCast(c.y * width + c.x));
            } else {
                var y: i64 = 0;
                while (y < height) : (y += 1) {
                    const cell: usize = @intCast(y * width);
                    if (router.free(edge, cell)) try sources.append(arena, @intCast(cell));
                }
            },
        }
        // Where it may end.
        const Goal = union(enum) { cell: usize, side };
        const goal: Goal = switch (e.to) {
            .port => |p| blk: {
                const c = portCell(setup, rects, p.node, p.port, false);
                break :blk .{ .cell = @intCast(c.y * width + c.x) };
            },
            .terminal => |t| if (terminal_out[t]) |c| .{ .cell = @intCast(c.y * width + c.x) } else .side,
        };
        const isGoal = struct {
            fn f2(g: Goal, r: Router, ed: u32, cell: usize) bool {
                return switch (g) {
                    .cell => |c| c == cell,
                    .side => blk: {
                        const x: i64 = @intCast(cell % @as(usize, @intCast(r.width)));
                        const y: i64 = @intCast(cell / @as(usize, @intCast(r.width)));
                        const on = switch (r.setup.out) {
                            .east => x == r.width - 1,
                            .west => x == 0,
                            .north => y == 0,
                            .south => y == r.height - 1,
                        };
                        break :blk on and r.free(ed, cell);
                    },
                };
            }
        }.f2;

        @memset(dist, std.math.maxInt(u64));
        @memset(prev, none);
        queue.items.len = 0;
        // A state is a cell, the way the belt came in (0 to 3), and
        // whether it must go on straight (it crosses a belt there).
        for (sources.items) |cell| {
            if (!router.free(edge, cell)) continue;
            for (0..4) |d| {
                const s: u32 = @intCast((cell * 4 + d) * 2);
                if (dist[s] == 0) continue;
                dist[s] = 0;
                // A start state: no turn is paid leaving it.
                prev[s] = none - 1;
                try queue.push(arena, .{ .cost = 0, .state = s });
            }
        }
        var found: ?u32 = null;
        while (queue.pop()) |top| {
            if (top.cost != dist[top.state]) continue;
            const s = top.state;
            const forced = s % 2 == 1;
            const d_in: u2 = @intCast((s / 2) % 4);
            const cell: usize = s / 8;
            if (!forced and isGoal(goal, router, edge, cell)) {
                found = s;
                break;
            }
            const cx: i64 = @intCast(cell % @as(usize, @intCast(width)));
            const cy: i64 = @intCast(cell / @as(usize, @intCast(width)));
            const start = prev[s] == none - 1;
            for (0..4) |dd| {
                const d: u2 = @intCast(dd);
                if (!start and d == d_in +% 2) continue;
                if (forced and d != d_in) continue;
                const turn = !start and d != d_in;
                // A turn here makes this cell a bend: only where no other
                // belt crosses.
                if (turn and !router.free(edge, cell)) continue;
                const nx = cx + directions[d].x;
                const ny = cy + directions[d].y;
                if (nx < 0 or ny < 0 or nx >= width or ny >= height) continue;
                const next: usize = @intCast(ny * width + nx);
                var step_cost: u64 = if (router.shared(next)) cost_shared else cost_cell;
                if (turn) step_cost += cost_turn;
                var must_go_on = false;
                if (!router.free(edge, next)) {
                    const crosses = router.through(edge, next, d) orelse continue;
                    if (crosses) {
                        step_cost += cost_cross;
                        must_go_on = true;
                    }
                }
                const ns: u32 = @intCast((next * 4 + d) * 2 + @intFromBool(must_go_on));
                const nc = top.cost + step_cost;
                if (nc < dist[ns]) {
                    dist[ns] = nc;
                    prev[ns] = s;
                    try queue.push(arena, .{ .cost = nc, .state = ns });
                }
            }
        }
        const end = found orelse return null;

        // The cells, start to end.
        path.clearRetainingCapacity();
        var s = end;
        while (true) {
            const cell = s / 8;
            try path.append(arena, .{ .x = @intCast(cell % @as(usize, @intCast(width))), .y = @intCast(cell / @as(usize, @intCast(width))) });
            if (prev[s] == none - 1) break;
            s = prev[s];
        }
        std.mem.reverse(Point, path.items);
        // A belt that comes back to a cell it took is not laid.
        for (path.items, 0..) |p, k| for (path.items[k + 1 ..]) |q| {
            if (std.meta.eql(p, q)) return null;
        };
        for (path.items, 0..) |p, k| {
            const use: Use = if (k == 0 or k + 1 == path.items.len)
                .bend
            else blk: {
                const a = path.items[k - 1];
                const b = path.items[k + 1];
                break :blk if (a.y == b.y) .across else if (a.x == b.x) .along else .bend;
            };
            try occupants[@intCast(p.y * width + p.x)].append(arena, .{ .edge = edge, .use = use });
        }
        switch (e.from) {
            .terminal => |t| if (terminal_in[t] == null) {
                terminal_in[t] = path.items[0];
            },
            .port => {},
        }
        switch (e.to) {
            .terminal => |t| if (terminal_out[t] == null) {
                terminal_out[t] = path.getLast();
            },
            .port => {},
        }
        belts[edge] = try floor.simplify(arena, path.items);
    }

    // Crossings, as `floor.checkFloor` counts them.
    var crossings: u64 = 0;
    for (occupants) |list| {
        for (list.items, 0..) |a, i| for (list.items[i + 1 ..]) |b| {
            if ((a.use == .across and b.use == .along) or (a.use == .along and b.use == .across)) crossings += 1;
        };
    }
    var result: Floor = .{
        .width = width,
        .height = height,
        .nodes = rects,
        .columns = try columnsOf(arena, rects),
        .inputs = try arena.dupe(?Point, terminal_in),
        .outputs = try arena.dupe(?Point, terminal_out),
        .belts = belts,
        .loops = setup.loops,
        .crossings = crossings,
    };
    try crop(arena, &result, setup.out);
    try floor.measure(arena, &result);
    result.bends = straighten.bends(graph, result, setup.out);
    return result;
}

fn portCell(setup: Setup, rects: []const Rect, node: u32, port: u32, output: bool) Point {
    const s = setup.shapes[node];
    return add(.{ .x = rects[node].x - s.in_x, .y = rects[node].y - s.in_y }, portAt(setup, node, port, output));
}

/// Each block's column: its place among the blocks' distinct west edges,
/// from the input side.
fn columnsOf(arena: Allocator, rects: []const Rect) Allocator.Error![]const u32 {
    const xs = try arena.alloc(i64, rects.len);
    for (xs, rects) |*x, r| x.* = r.x;
    std.mem.sort(i64, xs, {}, std.sort.asc(i64));
    const out = try arena.alloc(u32, rects.len);
    for (out, rects) |*c, r| {
        var distinct: u32 = 0;
        for (xs, 0..) |x, k| {
            if (x >= r.x) break;
            if (k == 0 or xs[k - 1] != x) distinct += 1;
        }
        c.* = distinct;
    }
    return out;
}

/// Cuts open rows and columns off the floor's edges, but never off the
/// input side (west) or the side the output terminals stand on.
fn crop(arena: Allocator, fl: *Floor, out: Side) Allocator.Error!void {
    var min: Point = .{ .x = fl.width, .y = fl.height };
    var max: Point = .{ .x = -1, .y = -1 };
    const grow = struct {
        fn g(lo: *Point, hi: *Point, p: Point) void {
            lo.x = @min(lo.x, p.x);
            lo.y = @min(lo.y, p.y);
            hi.x = @max(hi.x, p.x);
            hi.y = @max(hi.y, p.y);
        }
    }.g;
    for (fl.nodes) |r| {
        grow(&min, &max, .{ .x = r.x, .y = r.y });
        grow(&min, &max, .{ .x = r.x + r.width - 1, .y = r.y + r.height - 1 });
    }
    for (fl.belts) |belt| for (belt) |p| grow(&min, &max, p);
    if (max.x < 0) return;
    var outputs = false;
    for (fl.outputs) |o| outputs = outputs or o != null;
    const x0: i64 = 0;
    const x1 = if (out == .east and outputs) fl.width - 1 else max.x;
    const y0 = if (out == .north and outputs) 0 else min.y;
    const y1 = if (out == .south and outputs) fl.height - 1 else max.y;
    const shift: Point = .{ .x = -x0, .y = -y0 };
    const rects = try arena.alloc(Rect, fl.nodes.len);
    for (rects, fl.nodes) |*r, old| r.* = .{ .x = old.x + shift.x, .y = old.y + shift.y, .width = old.width, .height = old.height };
    const belts = try arena.alloc([]const Point, fl.belts.len);
    for (belts, fl.belts) |*b, old| {
        const points = try arena.alloc(Point, old.len);
        for (points, old) |*p, q| p.* = add(q, shift);
        b.* = points;
    }
    const inputs = try arena.alloc(?Point, fl.inputs.len);
    for (inputs, fl.inputs) |*p, q| p.* = if (q) |v| add(v, shift) else null;
    const outputs_at = try arena.alloc(?Point, fl.outputs.len);
    for (outputs_at, fl.outputs) |*p, q| p.* = if (q) |v| add(v, shift) else null;
    fl.nodes = rects;
    fl.belts = belts;
    fl.inputs = inputs;
    fl.outputs = outputs_at;
    fl.width = x1 - x0 + 1;
    fl.height = y1 - y0 + 1;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "a packed chain keeps every floor rule, either placer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const graph: Graph = .{
        .nodes = &.{
            .{ .width = 3, .height = 4, .inputs = 1, .outputs = 1 },
            .{ .width = 2, .height = 2, .inputs = 1, .outputs = 1 },
        },
        .inputs = 1,
        .outputs = 1,
        .edges = &.{
            .{ .from = .{ .terminal = 0 }, .to = .{ .port = .{ .node = 0, .port = 0 } } },
            .{ .from = .{ .port = .{ .node = 0, .port = 0 } }, .to = .{ .port = .{ .node = 1, .port = 0 } } },
            .{ .from = .{ .port = .{ .node = 1, .port = 0 } }, .to = .{ .terminal = 0 } },
        },
    };
    for ([_]floor.Placer{ .anneal, .spring }) |placer| {
        const options: Options = .{ .pack = .{ .placer = placer } };
        const fl = try lay(arena, graph, options);
        try testing.expectEqual(placer, fl.placed_by);
        try testing.expectEqual(fl.crossings, try floor.checkFloor(graph, fl, options));
        try testing.expectEqual(@as(u64, @intCast(fl.width * fl.height)), fl.blockCells() + fl.belt_cells + fl.empty_cells);
    }
}

test "padding leaves the fill asked for, or less" {
    const graph: Graph = .{
        .nodes = &.{
            .{ .width = 7, .height = 12, .inputs = 1, .outputs = 1 },
            .{ .width = 11, .height = 6, .inputs = 2, .outputs = 1 },
        },
        .inputs = 0,
        .outputs = 0,
        .edges = &.{},
    };
    try testing.expectEqual(@as(i64, 0), padFor(graph, 90));
    const pad = padFor(graph, 50);
    try testing.expect(pad > 0);
    // 7 x 12 and 11 x 6, footprints 9 + pad by 12 + pad and 13 + pad by 6 + pad.
    const blocks: i64 = 7 * 12 + 11 * 6;
    try testing.expect(blocks * 100 <= ((9 + pad) * (12 + pad) + (13 + pad) * (6 + pad)) * 50);
    try testing.expect(blocks * 100 > ((9 + pad - 1) * (12 + pad - 1) + (13 + pad - 1) * (6 + pad - 1)) * 50);
}

test "property: every packed floor keeps its belts apart, and counts its crossings (seed 0xF100_0002)" {
    var prng = std.Random.DefaultPrng.init(0xF100_0002);
    const random = prng.random();
    for (0..300) |_| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const graph = try floor.randomGraph(arena, random);
        const placer = if (random.boolean()) floor.Placer.anneal else floor.Placer.spring;
        const options: Options = .{ .in = random.enumValue(Side), .out = random.enumValue(Side), .pack = .{ .placer = placer, .fill = targets[random.uintLessThan(usize, targets.len)] } };
        const fl = try lay(arena, graph, options);
        try testing.expectEqual(fl.crossings, try floor.checkFloor(graph, fl, options));
        try testing.expectEqual(@as(u64, @intCast(fl.width * fl.height)), fl.blockCells() + fl.belt_cells + fl.empty_cells);
        // The same graph packs the same way.
        const again = try lay(arena, graph, options);
        try testing.expectEqual(fl.width, again.width);
        try testing.expectEqual(fl.height, again.height);
        try testing.expectEqual(fl.crossings, again.crossings);
        for (fl.belts, again.belts) |a, b| try testing.expectEqualSlices(Point, a, b);
    }
}
