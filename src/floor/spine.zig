//! A floor laid along a bus spine (`--pack spine`), the way a train line
//! runs through a yard: through lanes down the middle, and every block
//! standing on a grid to either side of it, tapping off it.
//!
//! - Columns, as `floor.lay` puts blocks in them: each by depth from the
//!   input side, loops found the same way (Sugiyama, Tagawa, and Toda).
//! - Order: barycentre sweeps reorder each column, as `floor.lay` does,
//!   then the first half of a column stands north of the spine and the
//!   rest south, nearest the spine first.
//! - Rhythm: each column is as wide as its own widest block, and each
//!   slot as tall as the tallest block in it across every column, so
//!   blocks stand on one grid, aligned both ways: a column's blocks share
//!   their west side all the way down, and a slot's share their top all
//!   the way across. Only the grid's lines are uneven, never a block off
//!   them.
//! - Channels: between two columns runs a channel of vertical tracks, as
//!   wide as its own belts need, a port column either side.
//!   A belt to the next column runs straight across its channel; any
//!   other drops from its block's output to the spine, runs along a lane,
//!   and rises to the block it feeds. Lanes are shared where belts do not
//!   overlap along them (the left-edge channel router).
//!
//! What comes in enters the spine on the input side; what leaves goes out
//! along it. Tracks in a channel are ordered so stubs cross none of them,
//! and lanes are grouped by the side their belts' ends stand on, so a
//! track crosses few lanes. Every crossing left is a track across a lane:
//! one runs along the flow and one across it, so ramping the one across
//! up a level over the other clears them all (`ramp.raise`). Nothing here
//! straightens or compacts, which would undo the grid.
//!
//! Deterministic: every order breaks ties by index.

const std = @import("std");
const Allocator = std.mem.Allocator;
const floor = @import("floor.zig");
const straighten = @import("straighten.zig");
const ramp = @import("ramp.zig");

const Graph = floor.Graph;
const Floor = floor.Floor;
const Options = floor.Options;
const Point = floor.Point;
const Rect = floor.Rect;
const Side = floor.Side;

/// Open rows under each block in its slot, so blocks stand apart.
const slot_gap = 2;

/// Sweeps of barycentre reordering.
const sweeps = 4;

/// Lays `graph` along a spine, turned so its input side faces
/// `options.in`. Tries each `floor.Columns` rule and keeps the fittest.
pub fn lay(arena: Allocator, graph: Graph, options: Options) Allocator.Error!Floor {
    const out: Side = @fromBackingInt(@backingInt(Side.west) +% options.in.turnsTo(options.out));
    const loops = try arena.alloc(bool, graph.edges.len);
    @memset(loops, false);
    const topo = try floor.flowOrder(arena, graph, loops);
    var best: ?Floor = null;
    for (std.enums.values(floor.Columns)) |rule| {
        const column = try floor.columnsBy(arena, graph, loops, topo, rule);
        var laid = try layWest(arena, graph, loops, topo, column, out);
        laid.columns_by = rule;
        try floor.setTerminals(arena, graph, &laid);
        try floor.measure(arena, &laid);
        laid.bends = straighten.bends(graph, laid, out);
        if (best) |b| {
            const better = laid.fitness() < b.fitness() or (laid.fitness() == b.fitness() and laid.crossings < b.crossings);
            if (!better) continue;
        }
        best = laid;
    }
    var laid = best.?;
    const turns = Side.west.turnsTo(options.in);
    var turned: u2 = 0;
    while (turned != turns) : (turned +%= 1) laid = try floor.turnClockwise(arena, laid);
    laid.placed_by = .spine;
    return laid;
}

/// How a belt uses a channel's track.
const Use = enum {
    /// From a block's output down to the spine.
    drop,
    /// From the spine up to a block's input.
    rise,
    /// From a block's output straight to the next column's input.
    across,
    /// From a block's output, or the spine's end, to the north or south
    /// side, where the floor's outputs leave.
    exit,
};

/// The floor facing west: input side west, outputs on `out`.
fn layWest(arena: Allocator, graph: Graph, loops: []const bool, topo: []const u32, column: []const u32, out: Side) Allocator.Error!Floor {
    const n = graph.nodes.len;
    const edges = graph.edges;
    var columns: u32 = 0;
    for (column) |c| columns = @max(columns, c + 1);

    // Sizes: a block grows to two rows a port, as in `floor.lay`.
    const widths = try arena.alloc(i64, n);
    const heights = try arena.alloc(i64, n);
    for (graph.nodes, widths, heights) |node, *w, *h| {
        const ports = @max(node.inputs, node.outputs, 1);
        w.* = @max(@as(i64, node.width), 1);
        h.* = floor.roundUpEven(@max(@as(i64, node.height), 2 * @as(i64, ports)));
    }

    // Order within columns, then slots: north of the spine counted from
    // the north edge, south of it from the spine.
    const order = try arena.alloc(std.ArrayList(u32), columns);
    for (order) |*list| list.* = .empty;
    for (topo) |v| try order[column[v]].append(arena, v);
    try reorder(arena, graph, loops, column, order);
    var north_rows: i64 = 0;
    var south_rows: i64 = 0;
    for (order) |list| {
        const k: i64 = @intCast(list.items.len);
        north_rows = @max(north_rows, @divFloor(k + 1, 2));
        south_rows = @max(south_rows, @divFloor(k, 2));
    }
    // By node: north (true) or south, and its slot from the north edge or
    // from the spine.
    const north = try arena.alloc(bool, n);
    const slot = try arena.alloc(i64, n);
    for (order) |list| {
        const k: i64 = @intCast(list.items.len);
        const half = @divFloor(k + 1, 2);
        for (list.items, 0..) |v, i_usize| {
            const i: i64 = @intCast(i_usize);
            north[v] = i < half;
            slot[v] = if (i < half) north_rows - half + i else i - half;
        }
    }

    // Each column as wide as its widest block, each slot as tall as the
    // tallest block in it across every column: blocks in a column share
    // their west side, and blocks in a slot their top.
    const column_w = try arena.alloc(i64, columns);
    @memset(column_w, 1);
    const north_h = try arena.alloc(i64, @intCast(north_rows));
    const south_h = try arena.alloc(i64, @intCast(south_rows));
    @memset(north_h, 0);
    @memset(south_h, 0);
    for (0..n) |v| {
        column_w[column[v]] = @max(column_w[column[v]], widths[v]);
        const list = if (north[v]) north_h else south_h;
        const k: usize = @intCast(slot[v]);
        list[k] = @max(list[k], heights[v] + slot_gap);
    }

    // Tracks: a channel west of each column and one east of the last, by
    // index 0 to `columns`. Each use of a channel takes a track of its own.
    const ChannelUse = struct {
        edge: u32,
        use: Use,
        /// How far from the spine the port it serves stands, in rows:
        /// nearer is smaller.
        key: i64,

        fn less(_: void, x: @This(), y: @This()) bool {
            const rx = x.use == .rise;
            const ry = y.use == .rise;
            if (rx != ry) return ry;
            if (x.key != y.key) return if (rx) x.key > y.key else x.key < y.key;
            return x.edge < y.edge;
        }
    };
    const uses = try arena.alloc(std.ArrayList(ChannelUse), columns + 1);
    for (uses) |*list| list.* = .empty;
    // How far a block's port stands from the spine, in rows, counting
    // slots first: the row's offset from the block's top, `row`.
    const far = struct {
        fn of(is_north: bool, slot_index: i64, rows_north: i64, height: i64, row: i64) i64 {
            const big: i64 = 1 << 20;
            return if (is_north) (rows_north - 1 - slot_index) * big + (height - 1 - row) else slot_index * big + row;
        }
    }.of;
    // By edge: its track in the channel it leaves by, and in the one it
    // arrives by, as indices into that channel's uses; and whether it runs
    // along the spine.
    const leave_track = try arena.alloc(?u32, edges.len);
    const arrive_track = try arena.alloc(?u32, edges.len);
    const on_spine = try arena.alloc(bool, edges.len);
    @memset(leave_track, null);
    @memset(arrive_track, null);
    for (edges, loops, 0..) |e, back, index_usize| {
        const index: u32 = @intCast(index_usize);
        const to_next = !back and e.from == .port and e.to == .port and column[e.to.port.node] == column[e.from.port.node] + 1;
        const exits = e.to == .terminal and (out == .north or out == .south);
        on_spine[index] = !to_next and !(exits and e.from == .port);
        switch (e.from) {
            .port => |p| {
                const use: Use = if (to_next) .across else if (exits) .exit else .drop;
                const row = 2 * floor.spread(heights[p.node], graph.nodes[p.node].outputs, p.port);
                try uses[column[p.node] + 1].append(arena, .{ .edge = index, .use = use, .key = far(north[p.node], slot[p.node], north_rows, heights[p.node], row) });
            },
            .terminal => if (exits) try uses[columns].append(arena, .{ .edge = index, .use = .exit, .key = std.math.maxInt(i32) }),
        }
        if (!to_next and e.to == .port) {
            const p = e.to.port;
            const row = 2 * floor.spread(heights[p.node], graph.nodes[p.node].inputs, p.port) + 1;
            try uses[column[p.node]].append(arena, .{ .edge = index, .use = .rise, .key = far(north[p.node], slot[p.node], north_rows, heights[p.node], row) });
        }
    }
    // In each channel, the tracks of belts leaving blocks west, those
    // nearest the spine furthest west, so a block's stub stops short of
    // every track that drops past it; then rises east, those nearest the
    // spine furthest east, so a stub into a block starts past every track
    // that rises beyond it. Stubs then cross no track in their channel.
    for (uses) |list| {
        std.mem.sort(ChannelUse, list.items, {}, ChannelUse.less);
        for (list.items, 0..) |u, track| {
            if (u.use == .rise) arrive_track[u.edge] = @intCast(track) else leave_track[u.edge] = @intCast(track);
        }
    }

    // Across: an edge column on each side of the floor; each channel a
    // port column, as many tracks as it uses (one at least), and a port
    // column; each column of blocks as wide as `column_w` says. Down: an
    // edge row on each side; north slots, the spine's lanes, south slots.
    const channel_x = try arena.alloc(i64, columns + 1);
    const block_x = try arena.alloc(i64, columns);
    var x_at: i64 = 1;
    for (channel_x, uses, 0..) |*cx, list, ch| {
        cx.* = x_at;
        x_at += @max(@as(i64, @intCast(list.items.len)), 1) + 2;
        if (ch < columns) {
            block_x[ch] = x_at;
            x_at += column_w[ch];
        }
    }
    const width = x_at + 1;
    const track_x = struct {
        fn of(cxs: []const i64, ch: u32, track: u32) i64 {
            return cxs[ch] + 1 + @as(i64, track);
        }
    }.of;

    // Lanes: each belt on the spine takes the span from where it joins it
    // to where it leaves, and shares a lane with belts whose spans it does
    // not overlap, first lane first, spans from the west first.
    const joins = try arena.alloc(i64, edges.len);
    const leaves = try arena.alloc(i64, edges.len);
    for (edges, 0..) |e, index| {
        if (!on_spine[index]) continue;
        joins[index] = switch (e.from) {
            .port => |p| track_x(channel_x, column[p.node] + 1, leave_track[index].?),
            .terminal => 0,
        };
        leaves[index] = switch (e.to) {
            .port => |p| track_x(channel_x, column[p.node], arrive_track[index].?),
            .terminal => switch (out) {
                .east => width - 1,
                .west => 0,
                .north, .south => track_x(channel_x, columns, leave_track[index].?),
            },
        };
    }
    const by_span = try arena.alloc(u32, edges.len);
    var spined: usize = 0;
    for (0..edges.len) |index| {
        if (!on_spine[index]) continue;
        by_span[spined] = @intCast(index);
        spined += 1;
    }
    const Span = struct {
        joins: []const i64,
        leaves: []const i64,
        fn lo(s: @This(), e: u32) i64 {
            return @min(s.joins[e], s.leaves[e]);
        }
        fn hi(s: @This(), e: u32) i64 {
            return @max(s.joins[e], s.leaves[e]);
        }
        fn less(s: @This(), a: u32, b: u32) bool {
            if (s.lo(a) != s.lo(b)) return s.lo(a) < s.lo(b);
            return a < b;
        }
    };
    const span: Span = .{ .joins = joins, .leaves = leaves };
    std.mem.sort(u32, by_span[0..spined], span, Span.less);
    // Lanes by which side a belt's ends stand: belts between blocks north
    // of the spine on its north lanes, between blocks south of it on its
    // south lanes, the rest between, so a track crosses few lanes on its
    // way to its own. Each side's lanes are packed apart, west first.
    const side_of = struct {
        fn of(end: floor.End, is_north: []const bool) u32 {
            return switch (end) {
                .port => |p| if (is_north[p.node]) 0 else 2,
                .terminal => 1,
            };
        }
    }.of;
    const lane_of = try arena.alloc(i64, edges.len);
    var lanes_so_far: i64 = 0;
    for (0..5) |class| {
        var lane_end: std.ArrayList(i64) = .empty;
        for (by_span[0..spined]) |e| {
            if (side_of(edges[e].from, north) + side_of(edges[e].to, north) != class) continue;
            const lane = for (lane_end.items, 0..) |end, k| {
                if (end < span.lo(e)) break k;
            } else blk: {
                try lane_end.append(arena, 0);
                break :blk lane_end.items.len - 1;
            };
            lane_end.items[lane] = span.hi(e);
            lane_of[e] = lanes_so_far + @as(i64, @intCast(lane));
        }
        lanes_so_far += @intCast(lane_end.items.len);
    }
    const lanes = lanes_so_far;
    const north_y = try arena.alloc(i64, north_h.len);
    var y_at: i64 = 1;
    for (north_y, north_h) |*y, h| {
        y.* = y_at;
        y_at += h;
    }
    const spine_y = y_at;
    y_at += lanes;
    const south_y = try arena.alloc(i64, south_h.len);
    for (south_y, south_h) |*y, h| {
        y.* = y_at;
        y_at += h;
    }
    const height = y_at + 1;

    // Blocks.
    const rects = try arena.alloc(Rect, n);
    for (rects, 0..) |*rect, v| {
        const k: usize = @intCast(slot[v]);
        rect.* = .{ .x = block_x[column[v]], .y = if (north[v]) north_y[k] else south_y[k], .width = widths[v], .height = heights[v] };
    }

    // Belts.
    const belts = try arena.alloc([]const Point, edges.len);
    for (edges, belts, 0..) |e, *belt, index| {
        var path: std.ArrayList(Point) = .empty;
        const lane_y: ?i64 = if (on_spine[index]) spine_y + lane_of[index] else null;
        switch (e.from) {
            .port => |p| {
                const r = rects[p.node];
                const row = r.y + 2 * floor.spread(r.height, graph.nodes[p.node].outputs, p.port);
                const x = track_x(channel_x, column[p.node] + 1, leave_track[index].?);
                try path.append(arena, .{ .x = r.x + r.width, .y = row });
                try path.append(arena, .{ .x = x, .y = row });
                if (lane_y) |y| try path.append(arena, .{ .x = x, .y = y });
            },
            .terminal => try path.append(arena, .{ .x = 0, .y = lane_y.? }),
        }
        switch (e.to) {
            .port => |p| {
                const r = rects[p.node];
                const row = r.y + 2 * floor.spread(r.height, graph.nodes[p.node].inputs, p.port) + 1;
                const x = if (arrive_track[index]) |t| track_x(channel_x, column[p.node], t) else path.getLast().x;
                try path.append(arena, .{ .x = x, .y = path.getLast().y });
                try path.append(arena, .{ .x = x, .y = row });
                try path.append(arena, .{ .x = r.x - 1, .y = row });
            },
            .terminal => switch (out) {
                .east => try path.append(arena, .{ .x = width - 1, .y = path.getLast().y }),
                .west => try path.append(arena, .{ .x = 0, .y = path.getLast().y }),
                .north, .south => {
                    const x = if (lane_y != null)
                        track_x(channel_x, columns, leave_track[index].?)
                    else
                        path.getLast().x;
                    try path.append(arena, .{ .x = x, .y = path.getLast().y });
                    try path.append(arena, .{ .x = x, .y = if (out == .north) 0 else height - 1 });
                },
            },
        }
        // Drop repeated points; `simplify` drops the straight ones.
        var kept: std.ArrayList(Point) = .empty;
        for (path.items) |p| {
            if (kept.items.len > 0 and std.meta.eql(kept.items[kept.items.len - 1], p)) continue;
            try kept.append(arena, p);
        }
        belt.* = try floor.simplify(arena, kept.items);
    }

    return .{
        .width = width,
        .height = height,
        .nodes = rects,
        .columns = column,
        .inputs = &.{},
        .outputs = &.{},
        .belts = belts,
        .loops = loops,
        .crossings = floor.crossingsOf(belts),
    };
}

/// Barycentre sweeps, east then west, as `floor.lay` orders its columns:
/// each block moves toward the mean place of the blocks it is joined to
/// in the column before (or after), places counted from 0 to 1 down a
/// column so columns of any length compare. Ties keep the order.
fn reorder(arena: Allocator, graph: Graph, loops: []const bool, column: []const u32, order: []std.ArrayList(u32)) Allocator.Error!void {
    const n = graph.nodes.len;
    const place = try arena.alloc(f64, n);
    const key = try arena.alloc(f64, n);
    const setPlaces = struct {
        fn of(o: []std.ArrayList(u32), p: []f64) void {
            for (o) |list| {
                const k: f64 = @floatFromInt(@max(list.items.len, 1));
                for (list.items, 0..) |v, i| p[v] = (@as(f64, @floatFromInt(i)) + 0.5) / k;
            }
        }
    }.of;
    setPlaces(order, place);
    for (0..sweeps) |sweep| {
        const east = sweep % 2 == 0;
        var c: usize = 0;
        while (c < order.len) : (c += 1) {
            const at = if (east) c else order.len - 1 - c;
            const list = order[at].items;
            for (list) |v| {
                var sum: f64 = 0;
                var count: f64 = 0;
                for (graph.edges, loops) |e, back| {
                    if (back or e.from != .port or e.to != .port) continue;
                    const a = e.from.port.node;
                    const b = e.to.port.node;
                    const other = if (east and b == v and column[a] < column[v])
                        a
                    else if (!east and a == v and column[b] > column[v])
                        b
                    else
                        continue;
                    sum += place[other];
                    count += 1;
                }
                key[v] = if (count > 0) sum / count else place[v];
            }
            std.mem.sort(u32, list, key, struct {
                fn less(k: []f64, a: u32, b: u32) bool {
                    if (k[a] != k[b]) return k[a] < k[b];
                    return a < b;
                }
            }.less);
            setPlaces(order[at .. at + 1], place);
        }
    }
}

const testing = std.testing;

test "a spine floor keeps every floor rule, any sides, and ramps clear every crossing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng: std.Random.DefaultPrng = .init(0x5B1E);
    const random = prng.random();
    for (0..200) |_| {
        const graph = try floor.randomGraph(arena, random);
        if (graph.nodes.len == 0) continue;
        for (std.enums.values(Side)) |in| for (std.enums.values(Side)) |out| {
            const options: Options = .{ .in = in, .out = out, .pack = .{ .placer = .spine } };
            var f = try lay(arena, graph, options);
            try testing.expectEqual(f.crossings, try floor.checkFloor(graph, f, options));
            try ramp.raise(arena, graph, &f, in == .west or in == .east);
            try testing.expectEqual(f.crossings, try floor.checkFloor(graph, f, options));
            try testing.expectEqual(f.level_crossings, try ramp.checkRaised(arena, f));
        };
    }
}

test "blocks stand on one grid: a column's blocks share an x, a slot's a y" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 0 feeds 1, 2, and 3 in the next column; 1 and 3 feed 4.
    const graph: Graph = .{
        .nodes = &.{
            .{ .width = 3, .height = 4, .inputs = 1, .outputs = 3 },
            .{ .width = 5, .height = 2, .inputs = 1, .outputs = 1 },
            .{ .width = 2, .height = 6, .inputs = 1, .outputs = 1 },
            .{ .width = 4, .height = 2, .inputs = 1, .outputs = 1 },
            .{ .width = 2, .height = 2, .inputs = 2, .outputs = 1 },
        },
        .inputs = 1,
        .outputs = 2,
        .edges = &.{
            .{ .from = .{ .terminal = 0 }, .to = .{ .port = .{ .node = 0, .port = 0 } } },
            .{ .from = .{ .port = .{ .node = 0, .port = 0 } }, .to = .{ .port = .{ .node = 1, .port = 0 } } },
            .{ .from = .{ .port = .{ .node = 0, .port = 1 } }, .to = .{ .port = .{ .node = 2, .port = 0 } } },
            .{ .from = .{ .port = .{ .node = 0, .port = 2 } }, .to = .{ .port = .{ .node = 3, .port = 0 } } },
            .{ .from = .{ .port = .{ .node = 1, .port = 0 } }, .to = .{ .port = .{ .node = 4, .port = 0 } } },
            .{ .from = .{ .port = .{ .node = 3, .port = 0 } }, .to = .{ .port = .{ .node = 4, .port = 1 } } },
            .{ .from = .{ .port = .{ .node = 2, .port = 0 } }, .to = .{ .terminal = 0 } },
            .{ .from = .{ .port = .{ .node = 4, .port = 0 } }, .to = .{ .terminal = 1 } },
        },
    };
    const options: Options = .{ .pack = .{ .placer = .spine } };
    const f = try lay(arena, graph, options);
    _ = try floor.checkFloor(graph, f, options);
    try testing.expectEqual(floor.Placer.spine, f.placed_by);
    // Same column, same west side; columns west to east in order.
    for (f.nodes, f.columns) |r, c| for (f.nodes, f.columns) |s, d| {
        if (c == d) try testing.expectEqual(r.x, s.x);
        if (c < d) try testing.expect(r.x + r.width < s.x);
    };
    // Every top on a slot line: no column holds more than three blocks,
    // so there are at most three slots, and every other block shares a
    // top with one.
    var tops: [5]i64 = undefined;
    var distinct: usize = 0;
    for (f.nodes) |r| {
        for (tops[0..distinct]) |t| {
            if (t == r.y) break;
        } else {
            tops[distinct] = r.y;
            distinct += 1;
        }
    }
    try testing.expect(distinct <= 3);
    // Columns as wide as their own blocks: the narrow first column's
    // blocks stand nearer the input side than the widest block would set.
    try testing.expect(f.nodes[1].x - f.nodes[0].x < 5 + f.nodes[0].x);
}
