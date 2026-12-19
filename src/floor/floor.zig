//! A floor plan: blocks joined by belts, set out like a circuit board.
//!
//! The input is a directed graph that may loop: blocks (`Node`) with
//! input ports on one side and output ports on the other, terminals on
//! the floor's input and output sides, and belts (`Edge`) between them.
//! The output is a rectangle of cells with every block, terminal, and belt
//! in it, and the number of places belts cross.
//!
//! The method is the layered drawing of Sugiyama, Tagawa, and Toda (1981):
//!   1. Loops: a depth-first walk from the blocks the input side feeds
//!      finds the edges that go back (a byproduct fed upstream, a block
//!      that feeds itself); every other edge flows forward.
//!   2. Columns: each block one column past the furthest block feeding it
//!      forward, so the input side is west and the output side east.
//!   3. Passes: a belt that skips columns, or goes back, takes a slot in
//!      each column it passes through.
//!   4. Order: barycentre sweeps reorder each column to cut crossings, and
//!      the order with the fewest is kept.
//!   5. Channels: between two columns each belt takes its own vertical
//!      track; tracks are ordered to cut crossings.
//! Then the whole floor turns so its input side faces `Options.in`.
//!
//! Cells are whole units; the caller decides their size. Points are cells:
//! x east from the west edge, y south from the north edge, as a map reads.
//! Rows are chosen so no two belts ever share a cell except where one
//! splits or two merge (outputs leave on even rows, inputs arrive on odd
//! ones), so the only meeting of belts is a crossing, which `crossings`
//! counts. Nothing here divides, and every choice breaks ties by index, so
//! the same graph always lays out the same way.

const std = @import("std");
const Allocator = std.mem.Allocator;
const straighten = @import("straighten.zig");
const compact = @import("compact.zig");

/// A side of the floor, clockwise from north.
pub const Side = enum(u2) {
    north,
    east,
    south,
    west,

    /// Clockwise quarter turns from `from` to `to`.
    pub fn turnsTo(from: Side, to: Side) u2 {
        return @backingInt(to) -% @backingInt(from);
    }
};

/// A block: a rectangle at least `width` by `height` cells, west to east
/// and north to south, with `inputs` ports on its west side and `outputs`
/// on its east side. It grows to fit its ports: two rows each.
pub const Node = struct {
    width: u32,
    height: u32,
    inputs: u32,
    outputs: u32,
};

/// One end of a belt.
pub const End = union(enum) {
    /// A block's port: an output when the belt leaves it, an input when
    /// the belt reaches it.
    port: struct { node: u32, port: u32 },
    /// A terminal: on the input side when the belt leaves it, on the
    /// output side when the belt reaches it.
    terminal: u32,
};

pub const Edge = struct { from: End, to: End };

/// Ports and terminals named in `edges` must exist.
pub const Graph = struct {
    nodes: []const Node,
    inputs: u32,
    outputs: u32,
    edges: []const Edge,
};

pub const Options = struct {
    /// Where the input terminals stand.
    in: Side = .west,
    /// Where belts to the output terminals leave the floor.
    out: Side = .east,
    /// How blocks are placed: in columns (`lay`), or packed toward a fill
    /// (`pack.zig`). `lay` itself always places in columns.
    pack: Pack = .{},
};

/// How a floor's blocks are placed.
pub const Placer = enum {
    /// In columns by depth, the layered drawing of `lay`.
    columns,
    /// Packed by simulated annealing over a sequence pair, as chip
    /// floorplanners pack macros (`pack.zig`).
    anneal,
    /// Pulled together by springs along belts, then spread out and set
    /// down without overlaps, as analytic chip placers do (`pack.zig`).
    spring,
    /// On one grid either side of a bus spine, belts crossing on a second
    /// level over lifts (`spine.zig`).
    spine,
};

/// The packer's choices (`pack.zig`).
pub const Pack = struct {
    placer: Placer = .columns,
    /// The fill to aim at, in percent: block cells over the floor's cells.
    /// Null tries `pack.targets` and keeps the fittest floor.
    fill: ?u8 = null,
};

pub const Point = struct { x: i64, y: i64 };
pub const Rect = struct { x: i64, y: i64, width: i64, height: i64 };

pub const Floor = struct {
    width: i64,
    height: i64,
    /// By node: the cells it covers.
    nodes: []const Rect,
    /// By node: its column, counted from the input side.
    columns: []const u32,
    /// By terminal: the edge cell where its first belt starts or ends;
    /// null when no belt does.
    inputs: []const ?Point,
    outputs: []const ?Point,
    /// By edge: the cells where the belt turns, in the order it flows,
    /// from the cell next to its start to the cell next to its end.
    belts: []const []const Point,
    /// By edge: whether it goes back against the flow.
    loops: []const bool,
    /// Places where one belt crosses another.
    crossings: u64,
    /// Cells belts cover, each counted once.
    belt_cells: u64 = 0,
    /// Cells neither a block nor a belt covers.
    empty_cells: u64 = 0,
    /// Turns along belts, counting a belt that leaves its start or meets
    /// its end other than straight out of or into its side
    /// (`straighten.bends`).
    bends: u64 = 0,
    /// Which column rule laid it out (`Columns`).
    columns_by: Columns = .early,
    /// How its blocks were placed; `columns_by` counts only for `columns`.
    placed_by: Placer = .columns,
    /// The fill the packer aimed at, in percent; null for `columns`.
    fill_target: ?u8 = null,
    /// By edge, by run of its belt (between two of its turns): the level
    /// it runs on, 0 on the floor and 1 lifted over what it crosses.
    /// Empty when nothing was lifted (`lift`).
    levels: []const []const u8 = &.{},
    /// Lifts: one at each end of a lifted run.
    lifts: u64 = 0,

    /// Cells blocks cover.
    pub fn blockCells(f: Floor) u64 {
        var cells: u64 = 0;
        for (f.nodes) |rect| cells += @intCast(rect.width * rect.height);
        return cells;
    }

    /// What `lay` keeps the least of: fewer belts, less empty floor, and
    /// fewer turns, a turn counted as a cell. Ties go to fewer crossings.
    pub fn fitness(f: Floor) u64 {
        return f.belt_cells + f.empty_cells + f.bends;
    }
};

/// How blocks are put in columns. `lay` tries each and keeps the fittest.
pub const Columns = enum {
    /// Each block one column past the furthest block feeding it: as near
    /// the input side as it can be.
    early,
    /// Each block one column before the nearest block it feeds: as near
    /// what it feeds as it can be, a block that feeds only the output
    /// side in the last column.
    late,
};

/// How many times `arrange` passes over a channel swapping neighbouring
/// tracks before it keeps what it has.
const max_rounds = 8;

/// How many sweeps of barycentre reordering run before the best order
/// found is kept.
const sweeps = 8;

/// Lays `graph` out as a floor. Deterministic: the same graph and options
/// give the same floor.
pub fn lay(arena: Allocator, graph: Graph, options: Options) Allocator.Error!Floor {
    const n = graph.nodes.len;
    const edges = graph.edges;
    for (edges) |e| {
        switch (e.from) {
            .port => |p| std.debug.assert(p.node < n and p.port < graph.nodes[p.node].outputs),
            .terminal => |t| std.debug.assert(t < graph.inputs),
        }
        switch (e.to) {
            .port => |p| std.debug.assert(p.node < n and p.port < graph.nodes[p.node].inputs),
            .terminal => |t| std.debug.assert(t < graph.outputs),
        }
    }

    // 1. Loops, and an order that every forward edge follows.
    const loops = try arena.alloc(bool, edges.len);
    @memset(loops, false);
    const topo = try flowOrder(arena, graph, loops);

    // 2. Columns, each way `Columns` names; the fittest floor is kept.
    var best: ?Floor = null;
    for (std.enums.values(Columns)) |rule| {
        const column = try columnsBy(arena, graph, loops, topo, rule);
        var laid = try layColumns(arena, graph, options, loops, column, true);
        laid.columns_by = rule;
        if (best) |b| {
            const better = laid.fitness() < b.fitness() or (laid.fitness() == b.fitness() and laid.crossings < b.crossings);
            if (!better) continue;
        }
        best = laid;
    }
    return best.?;
}

/// Each node's column by `rule`, from 0 on the input side. A block a loop
/// feeds back to stays where its forward edges put it.
pub fn columnsBy(arena: Allocator, graph: Graph, loops: []const bool, topo: []const u32, rule: Columns) Allocator.Error![]u32 {
    const n = graph.nodes.len;
    const edges = graph.edges;
    const column = try arena.alloc(u32, n);
    @memset(column, 0);
    var columns: u32 = 0;
    for (topo) |v| {
        for (edges, loops) |e, back| {
            if (back) continue;
            const from = switch (e.from) {
                .port => |p| p.node,
                .terminal => continue,
            };
            const to = switch (e.to) {
                .port => |p| p.node,
                .terminal => continue,
            };
            if (from == v) column[to] = @max(column[to], column[v] + 1);
        }
        columns = @max(columns, column[v] + 1);
    }
    if (rule == .early) return column;
    // Late: how many forward steps each node is from the last column, by
    // the longest forward path to a node that feeds no other.
    const steps = try arena.alloc(u32, n);
    @memset(steps, 0);
    var k = topo.len;
    while (k > 0) {
        k -= 1;
        const v = topo[k];
        for (edges, loops) |e, back| {
            if (back or e.from != .port or e.to != .port or e.from.port.node != v) continue;
            steps[v] = @max(steps[v], steps[e.to.port.node] + 1);
        }
    }
    for (column, steps) |*c, step| c.* = columns - 1 - step;
    return column;
}

/// Steps 3 on of `lay`, with each node's column given; step 6 only when
/// `straight`.
fn layColumns(arena: Allocator, graph: Graph, options: Options, loops: []bool, column: []const u32, straight: bool) Allocator.Error!Floor {
    const n = graph.nodes.len;
    const edges = graph.edges;
    var columns: u32 = 0;
    for (column) |c| columns = @max(columns, c + 1);

    // 3. Items in columns: every node, and a pass for each column a belt
    // crosses without a block of its own there.
    var items: std.ArrayList(Item) = .empty;
    for (graph.nodes, 0..) |node, index| {
        const ports = @max(node.inputs, node.outputs, 1);
        const height = roundUpEven(@max(@as(i64, node.height), 2 * @as(i64, ports)));
        try items.append(arena, .{ .column = column[index], .node = @intCast(index), .height = height, .width = @max(node.width, 1) });
    }
    const chains = try arena.alloc([]const u32, edges.len);
    for (edges, loops, chains) |e, back, *chain| {
        var passes: std.ArrayList(u32) = .empty;
        if (back) {
            // Back from column a to column b <= a: a pass in each column
            // from a down to b, westward.
            const a = column[e.from.port.node];
            const b = column[e.to.port.node];
            var k = a + 1;
            while (k > b) {
                k -= 1;
                try passes.append(arena, @intCast(items.items.len));
                try items.append(arena, .{ .column = k, .node = null, .height = 2, .width = 1, .westward = true });
            }
        } else {
            const first: u32 = switch (e.from) {
                .port => |p| column[p.node] + 1,
                .terminal => 0,
            };
            const last: u32 = switch (e.to) {
                .port => |p| column[p.node],
                .terminal => columns,
            };
            var k = first;
            while (k < last) : (k += 1) {
                try passes.append(arena, @intCast(items.items.len));
                try items.append(arena, .{ .column = k, .node = null, .height = 2, .width = 1 });
            }
        }
        chain.* = passes.items;
    }
    const all = items.items;

    // Links between items in neighbouring columns, west item first.
    var links: std.ArrayList([2]u32) = .empty;
    for (edges, chains) |e, chain| {
        var previous: ?u32 = switch (e.from) {
            .port => |p| p.node,
            .terminal => null,
        };
        const after: ?u32 = switch (e.to) {
            .port => |p| p.node,
            .terminal => null,
        };
        for (chain) |pass| {
            if (previous) |p| try addLink(arena, &links, all, p, pass);
            previous = pass;
        }
        if (previous) |p| if (after) |q| try addLink(arena, &links, all, p, q);
    }

    // 4. Order within columns.
    const order = try arena.alloc(std.ArrayList(u32), columns);
    for (order) |*list| list.* = .empty;
    for (all, 0..) |item, index| try order[item.column].append(arena, @intCast(index));
    const position = try arena.alloc(u32, all.len);
    try reorder(arena, order, position, all, links.items);

    // Heights and rows: each column stacked from its north end with a gap
    // of two rows, centred in the tallest, every item on an even row.
    var inner: i64 = 2;
    const column_height = try arena.alloc(i64, columns);
    for (order, column_height) |list, *height| {
        height.* = 0;
        for (list.items, 0..) |id, k| height.* += all[id].height + @as(i64, if (k > 0) 2 else 0);
        inner = @max(inner, height.*);
    }
    var input_count: i64 = 0;
    var output_count: i64 = 0;
    const input_used = try arena.alloc(bool, graph.inputs);
    const output_used = try arena.alloc(bool, graph.outputs);
    @memset(input_used, false);
    @memset(output_used, false);
    for (edges) |e| {
        if (e.from == .terminal) input_used[e.from.terminal] = true;
        if (e.to == .terminal) output_used[e.to.terminal] = true;
    }
    for (input_used) |used| input_count += @intFromBool(used);
    for (output_used) |used| output_count += @intFromBool(used);
    const turns = Side.west.turnsTo(options.in);
    const out_inside: Side = @fromBackingInt(@backingInt(Side.west) +% options.in.turnsTo(options.out));
    inner = @max(inner, 2 * input_count);
    if (out_inside == .east) inner = @max(inner, 2 * output_count);
    for (order, column_height) |list, height| {
        var y = @divFloor(inner - height, 4) * 2;
        for (list.items) |id| {
            all[id].y = y;
            y += all[id].height + 2;
        }
    }

    // Terminal rows: each as near the row it feeds as the others allow.
    const input_row = try terminalRows(arena, graph, chains, all, inner, .input, &.{});
    const output_row = if (out_inside == .east) try terminalRows(arena, graph, chains, all, inner, .output, input_row) else null;

    // 5. Channels: the belt pieces between columns, as nets.
    const nets = try arena.alloc(std.ArrayList(Net), columns + 1);
    for (nets) |*list| list.* = .empty;
    for (edges, loops, chains, 0..) |e, back, chain, edge_index| {
        var stops: std.ArrayList(Stop) = .empty;
        switch (e.from) {
            .port => |p| try stops.append(arena, .{ .channel = column[p.node] + 1, .row = outputRow(all[p.node], graph.nodes[p.node], p.port), .side = .left }),
            .terminal => |t| try stops.append(arena, .{ .channel = 0, .row = input_row[t], .side = .left }),
        }
        for (chain) |pass| {
            const item = all[pass];
            if (back) {
                try stops.append(arena, .{ .channel = item.column + 1, .row = item.y, .side = .left });
                try stops.append(arena, .{ .channel = item.column, .row = item.y + 1, .side = .right });
            } else {
                try stops.append(arena, .{ .channel = item.column, .row = item.y + 1, .side = .right });
                try stops.append(arena, .{ .channel = item.column + 1, .row = item.y, .side = .left });
            }
        }
        switch (e.to) {
            .port => |p| try stops.append(arena, .{ .channel = column[p.node], .row = inputRow(all[p.node], graph.nodes[p.node], p.port), .side = .right }),
            .terminal => |t| try stops.append(arena, switch (out_inside) {
                .east => .{ .channel = columns, .row = output_row.?[t], .side = .right },
                .north => .{ .channel = columns, .row = -1, .side = .top },
                .south => .{ .channel = columns, .row = inner, .side = .bottom },
                .west => .{ .channel = columns, .row = inner, .side = .strip },
            }),
        }
        var k: usize = 0;
        while (k < stops.items.len) : (k += 2) {
            const a = stops.items[k];
            const b = stops.items[k + 1];
            std.debug.assert(a.channel == b.channel);
            try nets[a.channel].append(arena, .{ .edge = @intCast(edge_index), .a = a, .b = b });
        }
    }
    var crossings: u64 = 0;
    for (nets) |list| crossings += try arrange(arena, list.items, inner);

    // Widths and x positions.
    const channel_x = try arena.alloc(i64, columns + 1);
    const column_x = try arena.alloc(i64, columns);
    const column_width = try arena.alloc(i64, columns);
    // A spare cell each side of the widest block, where belts meet its
    // ports off the channels' tracks, and a cell each side of the floor,
    // where terminals stand.
    @memset(column_width, 3);
    for (all) |item| column_width[item.column] = @max(column_width[item.column], item.width + 2);
    var x: i64 = 1;
    for (0..columns + 1) |c| {
        channel_x[c] = x;
        x += @max(@as(i64, @intCast(nets[c].items.len)), 1);
        if (c < columns) {
            column_x[c] = x;
            x += column_width[c];
        }
    }
    const width = x + 1;
    var height = inner;
    var strips: i64 = 0;
    for (nets[columns].items) |net| {
        if (net.b.side == .strip) strips += 1;
    }
    switch (out_inside) {
        .north, .south => if (output_count > 0) {
            height += 1;
        },
        .west => height += strips,
        .east => {},
    }
    const shift: i64 = if (out_inside == .north and output_count > 0) 1 else 0;

    // Paths, in the order each belt flows.
    const track_of = try arena.alloc([]i64, columns + 1);
    for (nets, track_of) |list, *tracks| {
        tracks.* = try arena.alloc(i64, edges.len);
        for (list.items) |net| tracks.*[net.edge] = net.track;
    }
    const belts = try arena.alloc([]const Point, edges.len);
    for (edges, loops, chains, belts, 0..) |e, back, chain, *belt, edge_index| {
        var path: std.ArrayList(Point) = .empty;
        switch (e.from) {
            .port => |p| {
                const item = all[p.node];
                try path.append(arena, .{ .x = column_x[item.column] + 1 + item.width, .y = outputRow(item, graph.nodes[p.node], p.port) });
            },
            .terminal => |t| try path.append(arena, .{ .x = 0, .y = input_row[t] }),
        }
        var channel: u32 = switch (e.from) {
            .port => |p| column[p.node] + 1,
            .terminal => 0,
        };
        for (chain) |pass| {
            const item = all[pass];
            const track = channel_x[channel] + track_of[channel][edge_index];
            const west = column_x[item.column];
            const east = west + column_width[item.column] - 1;
            if (back) {
                try path.append(arena, .{ .x = track, .y = path.getLast().y });
                try path.append(arena, .{ .x = track, .y = item.y });
                try path.append(arena, .{ .x = east, .y = item.y });
                try path.append(arena, .{ .x = west, .y = item.y });
                try path.append(arena, .{ .x = west, .y = item.y + 1 });
                channel = item.column;
            } else {
                try path.append(arena, .{ .x = track, .y = path.getLast().y });
                try path.append(arena, .{ .x = track, .y = item.y + 1 });
                try path.append(arena, .{ .x = west, .y = item.y + 1 });
                try path.append(arena, .{ .x = west, .y = item.y });
                try path.append(arena, .{ .x = east, .y = item.y });
                channel = item.column + 1;
            }
        }
        const track = channel_x[channel] + track_of[channel][edge_index];
        try path.append(arena, .{ .x = track, .y = path.getLast().y });
        switch (e.to) {
            .port => |p| {
                const item = all[p.node];
                const row = inputRow(item, graph.nodes[p.node], p.port);
                try path.append(arena, .{ .x = track, .y = row });
                try path.append(arena, .{ .x = column_x[item.column], .y = row });
            },
            .terminal => |t| switch (out_inside) {
                .east => {
                    try path.append(arena, .{ .x = track, .y = output_row.?[t] });
                    try path.append(arena, .{ .x = width - 1, .y = output_row.?[t] });
                },
                .north => try path.append(arena, .{ .x = track, .y = -1 }),
                .south => try path.append(arena, .{ .x = track, .y = inner }),
                .west => {
                    const row = for (nets[columns].items) |net| {
                        if (net.edge == edge_index) break net.b.row;
                    } else unreachable;
                    try path.append(arena, .{ .x = track, .y = row });
                    try path.append(arena, .{ .x = 0, .y = row });
                },
            },
        }
        for (path.items) |*point| point.y += shift;
        belt.* = try simplify(arena, path.items);
    }

    // Blocks.
    const rects = try arena.alloc(Rect, n);
    for (rects, all[0..n]) |*rect, item| rect.* = .{ .x = column_x[item.column] + 1, .y = item.y + shift, .width = item.width, .height = item.height };

    var result: Floor = .{
        .width = width,
        .height = height,
        .nodes = rects,
        .columns = column,
        .inputs = &.{},
        .outputs = &.{},
        .belts = belts,
        .loops = loops,
        .crossings = crossings,
    };
    // 6. Straighten: each belt laid again with fewer turns.
    if (straight) {
        try straighten.straighten(arena, graph, &result, out_inside);
        // 7. Compact: rows and columns only belts cross go.
        try compact.compact(arena, &result);
        // 8. Nudge: blocks moved so their belts run level, then compacted
        // again.
        try straighten.nudge(arena, graph, &result, out_inside);
        try compact.compact(arena, &result);
    }
    try setTerminals(arena, graph, &result);
    try measure(arena, &result);
    result.bends = straighten.bends(graph, result, out_inside);
    var turned: u2 = 0;
    while (turned != turns) : (turned +%= 1) result = try turnClockwise(arena, result);
    return result;
}

/// Sets `inputs` and `outputs`: where each terminal's first belt starts
/// or ends.
pub fn setTerminals(arena: Allocator, graph: Graph, f: *Floor) Allocator.Error!void {
    const inputs = try arena.alloc(?Point, graph.inputs);
    const outputs = try arena.alloc(?Point, graph.outputs);
    @memset(inputs, null);
    @memset(outputs, null);
    for (graph.edges, f.belts) |e, belt| {
        if (e.from == .terminal and inputs[e.from.terminal] == null) inputs[e.from.terminal] = belt[0];
        if (e.to == .terminal and outputs[e.to.terminal] == null) outputs[e.to.terminal] = belt[belt.len - 1];
    }
    f.inputs = inputs;
    f.outputs = outputs;
}

/// Sets `belt_cells` and `empty_cells`.
pub fn measure(arena: Allocator, f: *Floor) Allocator.Error!void {
    const cells = try arena.alloc(u2, @intCast(f.width * f.height));
    @memset(cells, 0);
    for (f.nodes) |rect| {
        var y = rect.y;
        while (y < rect.y + rect.height) : (y += 1) @memset(cells[@intCast(y * f.width + rect.x)..][0..@intCast(rect.width)], 1);
    }
    var belt_cells: u64 = 0;
    for (f.belts) |belt| {
        for (belt[0 .. belt.len - 1], belt[1..]) |from, to| {
            const step: Point = .{ .x = std.math.sign(to.x - from.x), .y = std.math.sign(to.y - from.y) };
            var p = from;
            while (true) : (p = .{ .x = p.x + step.x, .y = p.y + step.y }) {
                const cell = &cells[@intCast(p.y * f.width + p.x)];
                if (cell.* == 0) {
                    cell.* = 2;
                    belt_cells += 1;
                }
                if (std.meta.eql(p, to)) break;
            }
        }
        if (belt.len == 1) {
            const cell = &cells[@intCast(belt[0].y * f.width + belt[0].x)];
            if (cell.* == 0) {
                cell.* = 2;
                belt_cells += 1;
            }
        }
    }
    var empty: u64 = 0;
    for (cells) |cell| empty += @intFromBool(cell == 0);
    f.belt_cells = belt_cells;
    f.empty_cells = empty;
}

/// A block, or a slot a belt passes through, in a column.
const Item = struct {
    column: u32,
    /// The node, or null for a pass.
    node: ?u32,
    height: i64,
    width: i64,
    /// A pass of a belt going back, east to west.
    westward: bool = false,
    y: i64 = 0,
};

pub fn roundUpEven(v: i64) i64 {
    return v + @mod(v, 2);
}

fn addLink(arena: Allocator, links: *std.ArrayList([2]u32), all: []const Item, a: u32, b: u32) Allocator.Error!void {
    if (all[a].column + 1 == all[b].column) return links.append(arena, .{ a, b });
    if (all[b].column + 1 == all[a].column) return links.append(arena, .{ b, a });
    // Two items in one column: a belt turning back, which the order
    // between columns does not see.
}

/// A node's input port row: odd, spread down its west side.
fn inputRow(item: Item, node: Node, port: u32) i64 {
    return item.y + 2 * spread(item.height, node.inputs, port) + 1;
}

/// A node's output port row: even, spread down its east side.
fn outputRow(item: Item, node: Node, port: u32) i64 {
    return item.y + 2 * spread(item.height, node.outputs, port);
}

/// Which of `height / 2` row pairs the `port`th of `ports` takes: evenly
/// spread, each distinct, since the height holds two rows a port.
pub fn spread(height: i64, ports: u32, port: u32) i64 {
    return @divFloor((@as(i64, port) + 1) * @divExact(height, 2), @as(i64, ports) + 1);
}

/// Every node in an order that the forward edges follow, and in `loops`
/// the edges that go back: a depth-first walk from the nodes the input
/// side feeds, then from the rest, each in index order, edges in index
/// order. An edge to a node still on the walk's path goes back.
pub fn flowOrder(arena: Allocator, graph: Graph, loops: []bool) Allocator.Error![]const u32 {
    const n = graph.nodes.len;
    const out = try arena.alloc(std.ArrayList(u32), n);
    for (out) |*list| list.* = .empty;
    var fed = try std.bit_set.Dynamic.initEmpty(arena, n);
    for (graph.edges, 0..) |e, index| {
        const to = switch (e.to) {
            .port => |p| p.node,
            .terminal => continue,
        };
        switch (e.from) {
            .port => |p| try out[p.node].append(arena, @intCast(index)),
            .terminal => fed.set(to),
        }
    }
    const state = try arena.alloc(enum { new, open, done }, n);
    @memset(state, .new);
    var finished: std.ArrayList(u32) = .empty;
    var stack: std.ArrayList(struct { node: u32, next: usize }) = .empty;
    for (0..2) |pass| {
        for (0..n) |root| {
            if (state[root] != .new) continue;
            if (pass == 0 and !fed.isSet(root)) continue;
            state[root] = .open;
            try stack.append(arena, .{ .node = @intCast(root), .next = 0 });
            while (stack.items.len > 0) {
                const top = &stack.items[stack.items.len - 1];
                if (top.next == out[top.node].items.len) {
                    state[top.node] = .done;
                    try finished.append(arena, top.node);
                    _ = stack.pop();
                    continue;
                }
                const edge = out[top.node].items[top.next];
                top.next += 1;
                const to = graph.edges[edge].to.port.node;
                switch (state[to]) {
                    .open => loops[edge] = true,
                    .done => {},
                    .new => {
                        state[to] = .open;
                        try stack.append(arena, .{ .node = to, .next = 0 });
                    },
                }
            }
        }
    }
    std.mem.reverse(u32, finished.items);
    return finished.items;
}

/// Reorders each column by barycentres, sweeping east and then west,
/// and keeps the order with the fewest crossings between columns.
fn reorder(arena: Allocator, order: []std.ArrayList(u32), position: []u32, all: []const Item, links: []const [2]u32) Allocator.Error!void {
    const west = try arena.alloc(std.ArrayList(u32), all.len);
    const east = try arena.alloc(std.ArrayList(u32), all.len);
    for (west, east) |*w, *e| {
        w.* = .empty;
        e.* = .empty;
    }
    for (links) |link| {
        try east[link[0]].append(arena, link[1]);
        try west[link[1]].append(arena, link[0]);
    }
    const setPositions = struct {
        fn f(o: []const std.ArrayList(u32), pos: []u32) void {
            for (o) |list| for (list.items, 0..) |id, k| {
                pos[id] = @intCast(k);
            };
        }
    }.f;
    setPositions(order, position);
    var best = crossingsBetween(all, position, links);
    const kept = try arena.alloc([]u32, order.len);
    for (kept, order) |*copy, list| copy.* = try arena.dupe(u32, list.items);

    const Key = struct { id: u32, sum: u64, count: u64, at: u32 };
    var keys: std.ArrayList(Key) = .empty;
    for (0..sweeps) |_| {
        for (0..2) |direction| {
            var step: usize = 0;
            while (step + 1 < order.len) : (step += 1) {
                const k = if (direction == 0) step + 1 else order.len - 2 - step;
                const neighbours = if (direction == 0) west else east;
                keys.clearRetainingCapacity();
                for (order[k].items) |id| {
                    var sum: u64 = 0;
                    for (neighbours[id].items) |other| sum += position[other];
                    const count: u64 = neighbours[id].items.len;
                    // With no neighbours on that side, an item keeps its
                    // place.
                    try keys.append(arena, if (count == 0)
                        .{ .id = id, .sum = position[id], .count = 1, .at = position[id] }
                    else
                        .{ .id = id, .sum = sum, .count = count, .at = position[id] });
                }
                std.mem.sort(Key, keys.items, {}, struct {
                    fn lessThan(_: void, a: Key, b: Key) bool {
                        const left = a.sum * b.count;
                        const right = b.sum * a.count;
                        return if (left != right) left < right else a.at < b.at;
                    }
                }.lessThan);
                for (keys.items, order[k].items, 0..) |key, *slot, at| {
                    slot.* = key.id;
                    position[key.id] = @intCast(at);
                }
            }
            const now = crossingsBetween(all, position, links);
            if (now < best) {
                best = now;
                for (kept, order) |copy, list| @memcpy(copy, list.items);
            }
        }
    }
    for (kept, order) |copy, *list| @memcpy(list.items, copy);
    setPositions(order, position);
}

/// Crossings between neighbouring columns, counting each item by its
/// place in its column.
fn crossingsBetween(all: []const Item, position: []const u32, links: []const [2]u32) u64 {
    var count: u64 = 0;
    for (links, 0..) |a, i| for (links[i + 1 ..]) |b| {
        if (all[a[0]].column != all[b[0]].column) continue;
        const pa = position[a[0]];
        const pb = position[b[0]];
        const qa = position[a[1]];
        const qb = position[b[1]];
        if ((pa < pb and qa > qb) or (pa > pb and qa < qb)) count += 1;
    };
    return count;
}

const Stop = struct {
    channel: u32,
    row: i64,
    side: enum {
        /// On the channel's west side.
        left,
        /// On the channel's east side.
        right,
        /// Off the floor's north edge.
        top,
        /// Off the floor's south edge.
        bottom,
        /// Along a row below the floor, west to the floor's west edge.
        strip,
    },
};

/// A belt's piece within one channel: in at `a`, out at `b`, on its own
/// vertical track.
const Net = struct {
    edge: u32,
    a: Stop,
    b: Stop,
    track: i64 = 0,
};

/// Gives each net in a channel its own track, in the order with the
/// fewest crossings found, and returns how many there are. `floor` is the
/// first row below the floor, where strips start.
fn arrange(arena: Allocator, nets: []Net, floor: i64) Allocator.Error!u64 {
    if (nets.len == 0) return 0;
    const order = try arena.alloc(u32, nets.len);
    const best_order = try arena.alloc(u32, nets.len);
    const scratch: Scratch = .{ .track = try arena.alloc(u32, nets.len), .strip_row = try arena.alloc(i64, nets.len) };
    var best: u64 = std.math.maxInt(u64);
    // Starting orders: by each end's row, each way.
    const Start = enum { a_up, a_down, b_up, b_down, low_up, high_down };
    for (std.enums.values(Start)) |start| {
        for (order, 0..) |*o, k| o.* = @intCast(k);
        const Context = struct {
            nets: []const Net,
            start: Start,
            fn key(c: @This(), id: u32) i64 {
                const net = c.nets[id];
                return switch (c.start) {
                    .a_up => net.a.row,
                    .a_down => -net.a.row,
                    .b_up => net.b.row,
                    .b_down => -net.b.row,
                    .low_up => @min(net.a.row, net.b.row),
                    .high_down => -@max(net.a.row, net.b.row),
                };
            }
            fn lessThan(c: @This(), x: u32, y: u32) bool {
                const kx = c.key(x);
                const ky = c.key(y);
                return if (kx != ky) kx < ky else x < y;
            }
        };
        std.mem.sort(u32, order, Context{ .nets = nets, .start = start }, Context.lessThan);
        var count = channelCrossings(nets, order, floor, scratch);
        // Then swap neighbours while that cuts crossings.
        var improved = true;
        var rounds: usize = 0;
        while (improved and rounds < max_rounds) : (rounds += 1) {
            improved = false;
            for (0..nets.len - 1) |k| {
                std.mem.swap(u32, &order[k], &order[k + 1]);
                const swapped = channelCrossings(nets, order, floor, scratch);
                if (swapped < count) {
                    count = swapped;
                    improved = true;
                } else std.mem.swap(u32, &order[k], &order[k + 1]);
            }
        }
        if (count < best) {
            best = count;
            @memcpy(best_order, order);
        }
    }
    for (best_order, 0..) |id, track| nets[id].track = @intCast(track);
    placeStrips(nets, best_order, floor);
    return best;
}

/// Strip rows below the floor, one a net, deeper for tracks further
/// east, so strips never cross each other.
fn placeStrips(nets: []Net, order: []const u32, floor: i64) void {
    var row = floor;
    for (order) |id| {
        if (nets[id].b.side != .strip) continue;
        nets[id].b.row = row;
        row += 1;
    }
}

/// Crossings in a channel with tracks in `order`, west to east: a belt's
/// row crosses another's track where the track runs past that row and the
/// row reaches the track.
fn channelCrossings(nets: []const Net, order: []const u32, floor: i64, scratch: Scratch) u64 {
    const track = scratch.track;
    const strip_row = scratch.strip_row;
    var row = floor;
    for (order, 0..) |id, t| {
        track[id] = @intCast(t);
        strip_row[id] = if (nets[id].b.side == .strip) blk: {
            defer row += 1;
            break :blk row;
        } else nets[id].b.row;
    }
    var count: u64 = 0;
    for (nets, 0..) |crossing, i| {
        const ends = [2]Stop{ crossing.a, .{ .channel = crossing.b.channel, .row = strip_row[i], .side = crossing.b.side } };
        for (ends) |end| {
            // Which way along the row this end's horizontal reaches from
            // its track: west to the channel's west side, or east.
            const westward = switch (end.side) {
                .left, .strip => true,
                .right => false,
                .top, .bottom => continue,
            };
            for (nets, 0..) |other, j| {
                if (i == j) continue;
                const low = @min(other.a.row, strip_row[j]);
                const high = @max(other.a.row, strip_row[j]);
                if (end.row <= low or end.row >= high) continue;
                const reaches = if (westward) track[j] < track[i] else track[j] > track[i];
                if (reaches) count += 1;
            }
        }
    }
    return count;
}

/// Room for `channelCrossings` to work in, one entry a net.
const Scratch = struct { track: []u32, strip_row: []i64 };

/// Terminal rows on one side: each at the row next to the first thing its
/// first belt meets, then pushed apart two rows at a time in that order and
/// kept inside `inner` rows. Input terminals take even rows, output
/// terminals odd ones. Output rows need `input_rows`, for a belt that runs
/// from one terminal straight to the other.
fn terminalRows(arena: Allocator, graph: Graph, chains: []const []const u32, all: []const Item, inner: i64, comptime kind: enum { input, output }, input_rows: []const i64) Allocator.Error![]i64 {
    const count = if (kind == .input) graph.inputs else graph.outputs;
    const rows = try arena.alloc(i64, count);
    @memset(rows, 0);
    const want = try arena.alloc(?i64, count);
    @memset(want, null);
    for (graph.edges, chains) |e, chain| {
        const terminal = switch (kind) {
            .input => switch (e.from) {
                .terminal => |t| t,
                .port => continue,
            },
            .output => switch (e.to) {
                .terminal => |t| t,
                .port => continue,
            },
        };
        if (want[terminal] != null) continue;
        want[terminal] = switch (kind) {
            .input => if (chain.len > 0)
                all[chain[0]].y
            else switch (e.to) {
                .port => |p| inputRow(all[p.node], graph.nodes[p.node], p.port) - 1,
                // Straight to an output terminal, on a floor of no blocks.
                .terminal => 0,
            },
            .output => if (chain.len > 0)
                all[chain[chain.len - 1]].y + 1
            else switch (e.from) {
                .port => |p| outputRow(all[p.node], graph.nodes[p.node], p.port) + 1,
                .terminal => |t| input_rows[t] + 1,
            },
        };
    }
    const ids = try arena.alloc(u32, count);
    for (ids, 0..) |*id, k| id.* = @intCast(k);
    const Context = struct {
        want: []const ?i64,
        fn lessThan(c: @This(), a: u32, b: u32) bool {
            const wa = c.want[a] orelse std.math.maxInt(i64);
            const wb = c.want[b] orelse std.math.maxInt(i64);
            return if (wa != wb) wa < wb else a < b;
        }
    };
    std.mem.sort(u32, ids, Context{ .want = want }, Context.lessThan);
    const parity: i64 = if (kind == .input) 0 else 1;
    var next: i64 = parity;
    var placed: usize = 0;
    for (ids) |id| {
        const wanted = want[id] orelse break;
        rows[id] = @max(wanted, next);
        next = rows[id] + 2;
        placed += 1;
    }
    // Back inside the floor from its south end.
    var limit = inner - 2 + parity;
    var k = placed;
    while (k > 0) {
        k -= 1;
        rows[ids[k]] = @min(rows[ids[k]], limit);
        limit = rows[ids[k]] - 2;
    }
    return rows;
}

/// `path` without repeated points or points in the middle of a straight
/// run.
pub fn simplify(arena: Allocator, path: []const Point) Allocator.Error![]const Point {
    var out: std.ArrayList(Point) = .empty;
    for (path) |p| {
        if (out.items.len > 0 and std.meta.eql(out.getLast(), p)) continue;
        if (out.items.len >= 2) {
            const a = out.items[out.items.len - 2];
            const b = out.items[out.items.len - 1];
            if ((a.x == b.x and b.x == p.x) or (a.y == b.y and b.y == p.y)) {
                // Straight on, or doubling back along the same line.
                out.items[out.items.len - 1] = p;
                if (std.meta.eql(a, p)) _ = out.pop();
                continue;
            }
        }
        try out.append(arena, p);
    }
    return out.items;
}

/// The floor grown to at least `min_width` by `min_height` cells, as a
/// platform has a least size: what was laid sits in the middle, the extra
/// split to either side (the odd cell east or south). A belt to or from a
/// terminal keeps the cells it has on that terminal's edge there, on the
/// new edge, so it still runs to the terminal, even where it runs along
/// the edge; a belt end at a block steps in from the edge with the block.
/// Nothing else moves apart, so the floor keeps its crossings; `measure`
/// counts it again.
pub fn grow(arena: Allocator, graph: Graph, f: Floor, options: Options, min_width: i64, min_height: i64) Allocator.Error!Floor {
    if (f.width >= min_width and f.height >= min_height) return f;
    const width = @max(f.width, min_width);
    const height = @max(f.height, min_height);
    const dx = @divFloor(width - f.width, 2);
    const dy = @divFloor(height - f.height, 2);
    const grown = struct {
        f: Floor,
        width: i64,
        height: i64,
        dx: i64,
        dy: i64,

        /// `p`, moved with the blocks.
        fn shifted(g: @This(), p: Point) Point {
            return .{ .x = p.x + g.dx, .y = p.y + g.dy };
        }

        fn onEdge(g: @This(), p: Point, side: Side) bool {
            return switch (side) {
                .west => p.x == 0,
                .east => p.x == g.f.width - 1,
                .north => p.y == 0,
                .south => p.y == g.f.height - 1,
            };
        }

        /// `q`, a cell moved with the blocks, put on `side`'s edge of the
        /// new floor.
        fn pinned(g: @This(), q: Point, side: Side) Point {
            return switch (side) {
                .west => .{ .x = 0, .y = q.y },
                .east => .{ .x = g.width - 1, .y = q.y },
                .north => .{ .x = q.x, .y = 0 },
                .south => .{ .x = q.x, .y = g.height - 1 },
            };
        }

        /// How many of `belt`'s cells from its start (or from its end, when
        /// `from_end`) lie on `side`'s edge.
        fn run(g: @This(), belt: []const Point, side: Side, from_end: bool) usize {
            var n: usize = 0;
            while (n < belt.len) : (n += 1) {
                const p = if (from_end) belt[belt.len - 1 - n] else belt[n];
                if (!g.onEdge(p, side)) break;
            }
            return n;
        }
    }{ .f = f, .width = width, .height = height, .dx = dx, .dy = dy };
    const rects = try arena.alloc(Rect, f.nodes.len);
    for (rects, f.nodes) |*r, old| r.* = .{ .x = old.x + dx, .y = old.y + dy, .width = old.width, .height = old.height };
    const belts = try arena.alloc([]const Point, f.belts.len);
    for (belts, f.belts, graph.edges) |*belt, old, e| {
        const head = if (e.from == .terminal) grown.run(old, options.in, false) else 0;
        const tail = if (e.to == .terminal) grown.run(old, options.out, true) else 0;
        var path: std.ArrayList(Point) = .empty;
        // A belt wholly on the edge but for a block it meets there steps in
        // with the block: its cell at the block is moved, and a bend leads
        // to it.
        const all_pinned = head >= old.len or tail >= old.len;
        for (old, 0..) |p, i| {
            var q = grown.shifted(p);
            if (i < head) q = grown.pinned(q, options.in);
            if (i >= old.len - tail) q = grown.pinned(q, options.out);
            try path.append(arena, q);
        }
        if (all_pinned) {
            if (e.to == .port) {
                const last = path.items[path.items.len - 1];
                const into = grown.shifted(old[old.len - 1]);
                if (last.x != into.x and last.y != into.y) try path.append(arena, .{ .x = into.x, .y = last.y });
                try path.append(arena, into);
            }
            if (e.from == .port) {
                const first = path.items[0];
                const into = grown.shifted(old[0]);
                var lead: std.ArrayList(Point) = .empty;
                try lead.append(arena, into);
                if (first.x != into.x and first.y != into.y) try lead.append(arena, .{ .x = into.x, .y = first.y });
                try lead.appendSlice(arena, path.items);
                path = lead;
            }
        }
        // Drop a repeated point; `simplify` drops the straight ones.
        var kept: std.ArrayList(Point) = .empty;
        for (path.items) |p| {
            if (kept.items.len > 0 and std.meta.eql(kept.items[kept.items.len - 1], p)) continue;
            try kept.append(arena, p);
        }
        belt.* = try simplify(arena, kept.items);
    }
    var result = f;
    result.width = width;
    result.height = height;
    result.nodes = rects;
    result.belts = belts;
    try setTerminals(arena, graph, &result);
    try measure(arena, &result);
    return result;
}

/// The floor turned a quarter clockwise: west becomes north.
pub fn turnClockwise(arena: Allocator, f: Floor) Allocator.Error!Floor {
    const turn = struct {
        fn point(p: Point, height: i64) Point {
            return .{ .x = height - 1 - p.y, .y = p.x };
        }
    }.point;
    const rects = try arena.alloc(Rect, f.nodes.len);
    for (rects, f.nodes) |*r, old| r.* = .{
        .x = f.height - old.y - old.height,
        .y = old.x,
        .width = old.height,
        .height = old.width,
    };
    const belts = try arena.alloc([]const Point, f.belts.len);
    for (belts, f.belts) |*belt, old| {
        const points = try arena.alloc(Point, old.len);
        for (points, old) |*p, q| p.* = turn(q, f.height);
        belt.* = points;
    }
    const inputs = try arena.alloc(?Point, f.inputs.len);
    for (inputs, f.inputs) |*p, q| p.* = if (q) |v| turn(v, f.height) else null;
    const outputs = try arena.alloc(?Point, f.outputs.len);
    for (outputs, f.outputs) |*p, q| p.* = if (q) |v| turn(v, f.height) else null;
    return .{
        .width = f.height,
        .height = f.width,
        .nodes = rects,
        .columns = f.columns,
        .inputs = inputs,
        .outputs = outputs,
        .belts = belts,
        .loops = f.loops,
        .crossings = f.crossings,
        .belt_cells = f.belt_cells,
        .empty_cells = f.empty_cells,
        .bends = f.bends,
        .columns_by = f.columns_by,
        .placed_by = f.placed_by,
        .fill_target = f.fill_target,
        .levels = f.levels,
        .lifts = f.lifts,
    };
}

/// Where a run across the flow, `across`, crosses a run along it, `along`:
/// inside both, at neither's end, as `checkFloor` counts a crossing. Runs
/// are two points of a belt; `along_x` says the flow runs along x.
fn runsCross(across: [2]Point, along: [2]Point, along_x: bool) bool {
    const v = if (along_x) across else along;
    const h = if (along_x) along else across;
    if (v[0].x != v[1].x or v[0].y == v[1].y) return false;
    if (h[0].y != h[1].y or h[0].x == h[1].x) return false;
    const x = v[0].x;
    const y = h[0].y;
    return x > @min(h[0].x, h[1].x) and x < @max(h[0].x, h[1].x) and
        y > @min(v[0].y, v[1].y) and y < @max(v[0].y, v[1].y);
}

/// The places where one belt crosses another, run by run: the count
/// `checkFloor` finds, for a floor whose belts meet only at crossings,
/// splits, and merges.
pub fn crossingsOf(belts: []const []const Point) u64 {
    var count: u64 = 0;
    for (belts, 0..) |a, i| for (belts, 0..) |b, j| {
        if (i == j or a.len < 2 or b.len < 2) continue;
        for (a[0 .. a.len - 1], a[1..]) |a0, a1| for (b[0 .. b.len - 1], b[1..]) |b0, b1| {
            // Each crossing once: `a`'s run along y, `b`'s along x.
            count += @intFromBool(runsCross(.{ a0, a1 }, .{ b0, b1 }, true));
        };
    };
    return count;
}

/// Lifts belts over one another: every run across the flow that crosses
/// another belt goes up a level, over a lift at each end, so no two belts
/// cross on one level. Two runs across the flow never cross each other,
/// and a belt's runs alternate, so one level is enough. `along_x` says
/// the flow runs along x (the input side west or east). Sets `levels` and
/// `lifts`.
pub fn lift(arena: Allocator, f: *Floor, along_x: bool) Allocator.Error!void {
    const levels = try arena.alloc([]u8, f.belts.len);
    for (levels, f.belts) |*l, belt| {
        l.* = try arena.alloc(u8, belt.len -| 1);
        @memset(l.*, 0);
    }
    for (f.belts, levels, 0..) |a, l, i| for (f.belts, 0..) |b, j| {
        if (i == j or a.len < 2 or b.len < 2) continue;
        for (a[0 .. a.len - 1], a[1..], l) |a0, a1, *level| for (b[0 .. b.len - 1], b[1..]) |b0, b1| {
            if (runsCross(.{ a0, a1 }, .{ b0, b1 }, along_x)) level.* = 1;
        };
    };
    var lifts: u64 = 0;
    for (levels) |l| for (l) |level| {
        lifts += 2 * @as(u64, level);
    };
    f.levels = levels;
    f.lifts = lifts;
}

/// Crossings left on one level once `lift` has run: none, by its rule.
pub fn crossingsLeft(f: Floor) u64 {
    var count: u64 = 0;
    for (f.belts, 0..) |a, i| for (f.belts, 0..) |b, j| {
        if (i == j or a.len < 2 or b.len < 2) continue;
        for (a[0 .. a.len - 1], a[1..], 0..) |a0, a1, k| for (b[0 .. b.len - 1], b[1..], 0..) |b0, b1, m| {
            if (!runsCross(.{ a0, a1 }, .{ b0, b1 }, true)) continue;
            const la = if (i < f.levels.len) f.levels[i][k] else 0;
            const lb = if (j < f.levels.len) f.levels[j][m] else 0;
            count += @intFromBool(la == lb);
        };
    };
    return count;
}

/// The floor as text, one line a row of cells: each block filled with its
/// letter from `labels`, belts as arrows the way they flow, `+` where belts
/// cross or one splits, `.` for open floor.
pub fn draw(arena: Allocator, f: Floor, labels: []const u8) Allocator.Error![]const []const u8 {
    std.debug.assert(labels.len == f.nodes.len);
    const rows = try arena.alloc([]u8, @intCast(f.height));
    for (rows) |*row| {
        row.* = try arena.alloc(u8, @intCast(f.width));
        @memset(row.*, '.');
    }
    for (f.nodes, labels) |rect, label| {
        var y = rect.y;
        while (y < rect.y + rect.height) : (y += 1) @memset(rows[@intCast(y)][@intCast(rect.x)..][0..@intCast(rect.width)], label);
    }
    for (f.belts) |belt| {
        // Each run marks its cells but its last, so a turn shows the way
        // the belt goes on; the belt's last cell shows its last run's way.
        var arrow: u8 = '>';
        for (belt[0 .. belt.len - 1], belt[1..]) |from, to| {
            arrow = if (to.x > from.x) '>' else if (to.x < from.x) '<' else if (to.y > from.y) 'v' else '^';
            const step: Point = .{ .x = std.math.sign(to.x - from.x), .y = std.math.sign(to.y - from.y) };
            var p = from;
            while (!std.meta.eql(p, to)) : (p = .{ .x = p.x + step.x, .y = p.y + step.y }) mark(rows, p, arrow);
        }
        mark(rows, belt[belt.len - 1], arrow);
    }
    return rows;
}

fn mark(rows: [][]u8, p: Point, arrow: u8) void {
    if (p.y < 0 or p.x < 0 or p.y >= rows.len or p.x >= rows[0].len) return;
    const cell = &rows[@intCast(p.y)][@intCast(p.x)];
    switch (cell.*) {
        '.' => cell.* = arrow,
        '>', '<' => cell.* = if (arrow == '^' or arrow == 'v') '+' else cell.*,
        '^', 'v' => cell.* = if (arrow == '>' or arrow == '<') '+' else cell.*,
        else => {},
    }
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

/// What a cell holds for one belt: a straight run either way, or a turn
/// or an end.
const Use = enum { across, along, bend };

const inside = struct {
    fn in(r: Rect, p: Point) bool {
        return p.x >= r.x and p.x < r.x + r.width and p.y >= r.y and p.y < r.y + r.height;
    }
    fn next(r: Rect, p: Point) bool {
        if (inside.in(r, p)) return false;
        return inside.in(r, .{ .x = p.x + 1, .y = p.y }) or inside.in(r, .{ .x = p.x - 1, .y = p.y }) or
            inside.in(r, .{ .x = p.x, .y = p.y + 1 }) or inside.in(r, .{ .x = p.x, .y = p.y - 1 });
    }
    fn onEdge(floor_: Floor, side: Side, p: Point) bool {
        return switch (side) {
            .north => p.y == 0,
            .south => p.y == floor_.height - 1,
            .west => p.x == 0,
            .east => p.x == floor_.width - 1,
        };
    }
};

/// Checks every rule a floor keeps and returns the crossings it shows:
/// belts run in straight lines from next to their start to next to their
/// end, inside the floor and outside every block; terminals stand on their
/// sides; and where two belts share a cell, either one runs straight across
/// the other's straight run (a crossing) or they share a port, where one
/// splits or two merge.
pub fn checkFloor(graph: Graph, fl: Floor, options: Options) !u64 {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(fl.width > 0 and fl.height > 0);
    const cells: usize = @intCast(fl.width * fl.height);
    const users = try arena.alloc(std.ArrayList(struct { edge: u32, use: Use }), cells);
    for (users) |*u| u.* = .empty;
    for (graph.edges, fl.belts, 0..) |e, belt, index| {
        try testing.expect(belt.len >= 1);
        switch (e.from) {
            .port => |p| try testing.expect(inside.next(fl.nodes[p.node], belt[0])),
            .terminal => try testing.expect(inside.onEdge(fl, options.in, belt[0])),
        }
        switch (e.to) {
            .port => |p| try testing.expect(inside.next(fl.nodes[p.node], belt[belt.len - 1])),
            .terminal => try testing.expect(inside.onEdge(fl, options.out, belt[belt.len - 1])),
        }
        for (belt[0..belt.len -| 1], belt[@min(1, belt.len)..]) |a, b| try testing.expect((a.x == b.x) != (a.y == b.y));
        var cell_list: std.ArrayList(struct { p: Point, use: Use }) = .empty;
        if (belt.len == 1) try cell_list.append(arena, .{ .p = belt[0], .use = .bend });
        for (belt[0..belt.len -| 1], belt[@min(1, belt.len)..], 0..) |a, b, run| {
            const step: Point = .{ .x = std.math.sign(b.x - a.x), .y = std.math.sign(b.y - a.y) };
            var p = a;
            while (true) : (p = .{ .x = p.x + step.x, .y = p.y + step.y }) {
                const end = std.meta.eql(p, a) or std.meta.eql(p, b);
                const use: Use = if (end) .bend else if (step.x != 0) .across else .along;
                // A run's first cell is the last run's last.
                if (!(run > 0 and std.meta.eql(p, a))) try cell_list.append(arena, .{ .p = p, .use = use });
                if (std.meta.eql(p, b)) break;
            }
        }
        for (cell_list.items) |cell| {
            try testing.expect(cell.p.x >= 0 and cell.p.x < fl.width and cell.p.y >= 0 and cell.p.y < fl.height);
            for (fl.nodes) |r| try testing.expect(!inside.in(r, cell.p));
            try users[@intCast(cell.p.y * fl.width + cell.p.x)].append(arena, .{ .edge = @intCast(index), .use = cell.use });
        }
    }
    const related = struct {
        fn of(g: Graph, a: u32, b: u32) bool {
            const ea = g.edges[a];
            const eb = g.edges[b];
            return std.meta.eql(ea.from, eb.from) or std.meta.eql(ea.to, eb.to);
        }
    }.of;
    var crossings: u64 = 0;
    for (users) |list| {
        for (list.items, 0..) |a, i| for (list.items[i + 1 ..]) |b| {
            try testing.expect(a.edge != b.edge);
            const crossing = (a.use == .across and b.use == .along) or (a.use == .along and b.use == .across);
            if (crossing) {
                crossings += 1;
            } else if (!related(graph, a.edge, b.edge)) {
                return error.TestUnexpectedResult;
            }
        };
    }
    return crossings;
}

test "a chain lays out west to east with no crossings" {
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
    const f = try lay(arena, graph, .{});
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, f.columns);
    try testing.expectEqual(@as(u64, 0), f.crossings);
    try testing.expect(f.nodes[0].x + f.nodes[0].width <= f.nodes[1].x);
    try testing.expectEqualSlices(bool, &.{ false, false, false }, f.loops);
    try testing.expectEqual(@as(u64, 0), try checkFloor(graph, f, .{}));
    // Laid in columns, every belt steps a row between a block's output and
    // the next block's input (outputs leave on even rows and inputs arrive
    // on odd); straightened, each runs on one row. Compacted, a column
    // each belt only crosses goes: 14 cells wide down to 11.
    try testing.expectEqual(@as(i64, 11), f.width);
    const map = try draw(arena, f, "AB");
    const expected = [_][]const u8{
        ">>AAA>>BB>>",
        "..AAA..BB..",
        "..AAA......",
        "..AAA......",
    };
    try testing.expectEqual(@as(u64, 0), f.bends);
    try testing.expectEqual(expected.len, map.len);
    for (expected, map) |want, got| try testing.expectEqualStrings(want, got);
}

test "a byproduct fed back upstream loops, and the floor still holds" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 0 makes what 1 uses; 1 makes the goal and a byproduct 0 uses; 1 also
    // feeds itself.
    const graph: Graph = .{
        .nodes = &.{
            .{ .width = 2, .height = 2, .inputs = 2, .outputs = 1 },
            .{ .width = 2, .height = 2, .inputs = 2, .outputs = 2 },
        },
        .inputs = 1,
        .outputs = 1,
        .edges = &.{
            .{ .from = .{ .terminal = 0 }, .to = .{ .port = .{ .node = 0, .port = 0 } } },
            .{ .from = .{ .port = .{ .node = 0, .port = 0 } }, .to = .{ .port = .{ .node = 1, .port = 0 } } },
            .{ .from = .{ .port = .{ .node = 1, .port = 0 } }, .to = .{ .terminal = 0 } },
            .{ .from = .{ .port = .{ .node = 1, .port = 1 } }, .to = .{ .port = .{ .node = 0, .port = 1 } } },
            .{ .from = .{ .port = .{ .node = 1, .port = 1 } }, .to = .{ .port = .{ .node = 1, .port = 1 } } },
        },
    };
    for (std.enums.values(Side)) |in| for (std.enums.values(Side)) |out| {
        const options: Options = .{ .in = in, .out = out };
        const f = try lay(arena, graph, options);
        try testing.expectEqualSlices(u32, &.{ 0, 1 }, f.columns);
        try testing.expectEqualSlices(bool, &.{ false, false, false, true, true }, f.loops);
        try testing.expectEqual(f.crossings, try checkFloor(graph, f, options));
    };
}

test "turning the input side turns the whole floor" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const graph: Graph = .{
        .nodes = &.{.{ .width = 3, .height = 6, .inputs = 2, .outputs = 1 }},
        .inputs = 2,
        .outputs = 1,
        .edges = &.{
            .{ .from = .{ .terminal = 0 }, .to = .{ .port = .{ .node = 0, .port = 0 } } },
            .{ .from = .{ .terminal = 1 }, .to = .{ .port = .{ .node = 0, .port = 1 } } },
            .{ .from = .{ .port = .{ .node = 0, .port = 0 } }, .to = .{ .terminal = 0 } },
        },
    };
    const west = try lay(arena, graph, .{});
    const north = try lay(arena, graph, .{ .in = .north, .out = .south });
    try testing.expectEqual(west.width, north.height);
    try testing.expectEqual(west.height, north.width);
    try testing.expectEqual(west.crossings, north.crossings);
    try testing.expectEqual(Rect{ .x = west.height - west.nodes[0].y - west.nodes[0].height, .y = west.nodes[0].x, .width = west.nodes[0].height, .height = west.nodes[0].width }, north.nodes[0]);
}

pub fn randomGraph(arena: Allocator, random: std.Random) Allocator.Error!Graph {
    const n = random.intRangeAtMost(usize, 0, 7);
    const nodes = try arena.alloc(Node, n);
    for (nodes) |*node| node.* = .{
        .width = random.intRangeAtMost(u32, 0, 5),
        .height = random.intRangeAtMost(u32, 0, 9),
        .inputs = random.intRangeAtMost(u32, 0, 3),
        .outputs = random.intRangeAtMost(u32, 0, 3),
    };
    const inputs = random.intRangeAtMost(u32, 0, 3);
    const outputs = random.intRangeAtMost(u32, 0, 3);
    var edges: std.ArrayList(Edge) = .empty;
    const tries = random.intRangeAtMost(usize, 0, 14);
    for (0..tries) |_| {
        const from: End = if (random.uintLessThan(u32, 4) == 0 or n == 0) blk: {
            if (inputs == 0) continue;
            break :blk .{ .terminal = random.uintLessThan(u32, inputs) };
        } else blk: {
            const node = random.uintLessThan(u32, @intCast(n));
            if (nodes[node].outputs == 0) continue;
            break :blk .{ .port = .{ .node = node, .port = random.uintLessThan(u32, nodes[node].outputs) } };
        };
        const to: End = if (random.uintLessThan(u32, 4) == 0 or n == 0) blk: {
            if (outputs == 0) continue;
            break :blk .{ .terminal = random.uintLessThan(u32, outputs) };
        } else blk: {
            const node = random.uintLessThan(u32, @intCast(n));
            if (nodes[node].inputs == 0) continue;
            break :blk .{ .port = .{ .node = node, .port = random.uintLessThan(u32, nodes[node].inputs) } };
        };
        try edges.append(arena, .{ .from = from, .to = to });
    }
    return .{ .nodes = nodes, .inputs = inputs, .outputs = outputs, .edges = edges.items };
}

test "property: every floor keeps its belts apart, and counts its crossings (seed 0xF100_0001)" {
    var prng = std.Random.DefaultPrng.init(0xF100_0001);
    const random = prng.random();
    for (0..1000) |_| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const graph = try randomGraph(arena, random);
        const options: Options = .{ .in = random.enumValue(Side), .out = random.enumValue(Side) };
        const f = try lay(arena, graph, options);
        const checked = try checkFloor(graph, f, options);
        try testing.expectEqual(f.crossings, checked);
        // Each column rule's floor holds too, and the one kept scores no
        // worse than any.
        {
            const loops = try arena.alloc(bool, graph.edges.len);
            @memset(loops, false);
            const topo = try flowOrder(arena, graph, loops);
            for (std.enums.values(Columns)) |rule| {
                const column = try columnsBy(arena, graph, loops, topo, rule);
                const one = try layColumns(arena, graph, options, loops, column, true);
                try testing.expectEqual(one.crossings, try checkFloor(graph, one, options));
                try testing.expect(f.fitness() <= one.fitness());
                try testing.expectEqual(@as(u64, @intCast(one.width * one.height)) - one.empty_cells - one.belt_cells, one.blockCells());
                // Straightening never adds a crossing or a turn, and
                // compacting never grows the floor.
                const rough = try layColumns(arena, graph, options, loops, column, false);
                try testing.expectEqual(rough.crossings, try checkFloor(graph, rough, options));
                try testing.expect(one.crossings <= rough.crossings);
                try testing.expect(one.bends <= rough.bends);
                try testing.expect(one.width <= rough.width);
                try testing.expect(one.height <= rough.height);
                try testing.expect(one.fitness() - one.bends <= rough.fitness() - rough.bends);
            }
        }
        // Forward edges run west to east, column by column.
        for (graph.edges, f.loops) |e, back| {
            if (e.from != .port or e.to != .port) continue;
            const a = f.columns[e.from.port.node];
            const b = f.columns[e.to.port.node];
            try testing.expect(if (back) b <= a else a < b);
        }
        // Grown to a least size, it keeps every rule and its crossings,
        // and stands in the middle of the new floor.
        {
            const min_w = random.intRangeAtMost(i64, 1, f.width + 9);
            const min_h = random.intRangeAtMost(i64, 1, f.height + 9);
            const big = try grow(arena, graph, f, options, min_w, min_h);
            try testing.expectEqual(@max(f.width, min_w), big.width);
            try testing.expectEqual(@max(f.height, min_h), big.height);
            const got = try checkFloor(graph, big, options);
            try testing.expectEqual(f.crossings, got);
            try testing.expectEqual(f.blockCells(), big.blockCells());
            for (f.nodes, big.nodes) |a, b| try testing.expectEqual(a.x + @divFloor(big.width - f.width, 2), b.x);
        }
        // The same graph lays out the same way.
        const again = try lay(arena, graph, options);
        try testing.expectEqual(f.width, again.width);
        try testing.expectEqual(f.crossings, again.crossings);
        for (f.belts, again.belts) |a, b| try testing.expectEqualSlices(Point, a, b);
        _ = try draw(arena, f, try arena.alloc(u8, graph.nodes.len));
    }
}
