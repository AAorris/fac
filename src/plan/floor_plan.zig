//! A plan's floor (`fac layout floor`): each step a block, its machines in one
//! row with a manifold down each side, laid out with `floor` so belts run
//! like the traces of a circuit from the input side to the output side.
//!
//! Rough by design, and honest about it:
//! - Ports are sides only: every input enters a block on its west side
//!   and every output leaves on its east side, one port an item. fac has
//!   no machine's real port positions (ROADMAP.md, step 9).
//! - A block is as deep as a machine plus one cell a belt for its input
//!   manifolds and its output manifolds, and as long as its row.
//! - Each item flows from the steps that make it to the steps that use it
//!   in plan order, byproducts first, as the plan counted them; what the
//!   floor makes and nothing uses leaves at the output side, and what it
//!   needs but does not make comes in at the input side.
//! - Byproducts the plan feeds to an earlier step loop back, so the graph
//!   is not a tree; `floor` finds those loops and routes them.
//! - With a transport line (`--toward`), everything the floor needs comes
//!   in on one line, at one ingress, to a station that sends each item on
//!   to the blocks that use it (`layIngress`). The station is only a
//!   block of ports: fac has no size for a real one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;
const catalog = @import("../catalog/catalog.zig");
const resolve = @import("../resolve/resolve.zig");
const space = @import("../space/space.zig");
const floor = @import("../floor/floor.zig");
const pack = @import("../floor/pack.zig");
const ramp = @import("../floor/ramp.zig");
const plan = @import("plan.zig");

const Catalog = catalog.Catalog;
const ItemIndex = catalog.ItemIndex;

/// A cell of the floor: one belt's lane, 2 m.
pub const cell_cm = 200;

/// The least platform a factory stands on: each side at least this many
/// foundations, so a small factory still has room to walk round and to
/// meet its line. A bigger floor keeps its size.
pub const min_platform_foundations = 2;
pub const min_platform_cells = min_platform_foundations * space.Grid.foundation_cm / cell_cm;

/// Every machine turns so its outputs face east, along the flow: a quarter
/// turn the other way takes its own +y side to +x.
pub const yaw: space.Yaw = .r270;

/// What one side of a block carries for one item: the whole row's rate,
/// on a manifold with one tap a machine.
pub const Port = struct {
    item: ItemIndex,
    per_minute: Rational,
    line: plan.Line,
};

pub const Block = struct {
    /// Into the plan's steps.
    step: u32,
    machine: catalog.MachineIndex,
    /// Machines in the row, each at `clock`.
    machines: u64,
    clock: Rational,
    /// Between machines' middles along the row.
    pitch_cm: i64,
    /// A machine's reach across the row, west to east.
    depth_cm: i64,
    /// West side, in the recipe's order.
    inputs: []const Port,
    /// East side, in the recipe's order.
    outputs: []const Port,
    /// The cells it covers.
    at: floor.Rect,
    /// Counted from the input side.
    column: u32,
    /// Rows the machines stand in, side by side west to east, each with
    /// its own manifolds (`Fold`); the last row may be shorter. 1 unless
    /// the floor was folded.
    rows: u32 = 1,
    /// Cells across one row's input manifolds and its output manifolds:
    /// one a belt or pipe, at the row's share of the rate.
    row_in_lanes: i64 = 0,
    row_out_lanes: i64 = 0,

    /// Machines in each row but maybe the last.
    pub fn perRow(block: Block) u64 {
        return (block.machines + block.rows - 1) / block.rows;
    }

    /// One row's reach west to east: its manifolds and a machine.
    pub fn rowWidthCm(block: Block) i64 {
        return (block.row_in_lanes + cells(block.depth_cm) + block.row_out_lanes) * cell_cm;
    }
};

/// How a block's machines stand: one row (`none`), or folded into rows
/// side by side, so a long thin block turns squarer and each row's
/// manifolds carry its share of the rate. A folded block's rows each get
/// their own manifolds, fed from its input side and collected to its
/// output side along a lane across its north end.
pub const Fold = union(enum) {
    none,
    /// At most this many machines a row.
    rows_of: u32,
    /// For each block, the rows that make it squarest: the fewest rows
    /// whose longer side is the shortest, up to `max_rows`.
    auto,
};

/// The most rows `Fold.auto` folds a block into.
pub const max_rows = 8;

/// Where a belt starts or ends: a terminal on the input or output side,
/// or a block, by index.
pub const End = union(enum) {
    input: u32,
    block: u32,
    output: u32,
};

pub const Belt = struct {
    item: ItemIndex,
    per_minute: Rational,
    line: plan.Line,
    from: End,
    to: End,
    /// Whether it goes back against the flow, as a byproduct fed to an
    /// earlier step or a step feeding itself.
    loop: bool,
    /// Whether it carries a byproduct: made by a step that is not the
    /// item's default, recycled into the floor or leaving it.
    byproduct: bool,
    /// Whether it carries a recycled byproduct's overflow out, at up to
    /// `per_minute`: none while its users take it all.
    overflow: bool = false,
    /// The cells where it turns, in the order it flows.
    path: []const floor.Point,
    /// The belt as it climbs over what it crosses: every turn and every
    /// ramp's foot and top, at its level (`ramp.raise`). Empty when it
    /// stays on the floor.
    route: []const floor.Point3 = &.{},
};

pub const Terminal = struct {
    item: ItemIndex,
    per_minute: Rational,
    /// The edge cell its first belt starts or ends at; null with no belt.
    at: ?floor.Point,
    /// For an output: made beyond what the plan uses, not a goal.
    surplus: bool = false,
    /// For an output: where a recycled byproduct overflows to, at up to
    /// all of it, when its user takes less (`resolve.Handling`).
    overflow: bool = false,
    /// For an input, the part of `per_minute` that passes straight through
    /// (`--pass`); for an output, that it is such a through line.
    passed: Rational = .zero,
};

/// A block's input fed with a recycled byproduct. When that input takes
/// less than the byproduct's maker makes, the byproduct backs up, its maker
/// stops, and so does all it makes; with fresh input of the same item
/// mixed in, the fresh input can fill the line first. Loops lock outright:
/// the maker waits on the block that waits on the maker.
pub const Risk = struct {
    block: u32,
    item: ItemIndex,
    /// Recycled, from byproduct makers.
    recycled: Rational,
    /// Fresh, from the input side or the item's default maker.
    fresh: Rational,
    /// Whether a recycled belt into it runs back against the flow.
    loop: bool,
    /// Where the item overflows to, so the line never backs up: picked
    /// with recycle (`resolve.Handling`). Null when nothing takes it.
    overflow: ?resolve.Destination = null,
};

/// The one line everything comes in on, and the station that sends each
/// item on (`layIngress`).
pub const Ingress = struct {
    /// The edge cell the line comes in at; every input's `at` too.
    at: ?floor.Point,
    /// The station's cells, and its column (0: it is fed by the line only).
    station: floor.Rect,
    column: u32,
    /// The line's cells from the edge to the station, where it turns.
    path: []const floor.Point,
};

pub const Floor = struct {
    /// In cells of `cell_cm`.
    width: i64,
    height: i64,
    in: floor.Side,
    out: floor.Side,
    blocks: []const Block,
    inputs: []const Terminal,
    outputs: []const Terminal,
    /// A belt from the input side, `from` `.input`, starts at the
    /// station's port for its item when there is an ingress.
    belts: []const Belt,
    /// With a transport line: one line in, and its station. Null when each
    /// input comes in at its own place on the input side.
    ingress: ?Ingress = null,
    crossings: u64,
    /// Ramps, up or down, where belts go a level up to cross, and lifts
    /// where a ramp found no room (`ramp.raise`).
    ramps: u64 = 0,
    lifts: u64 = 0,
    level_crossings: u64 = 0,
    loops: u64,
    /// Cells belts cover, and cells nothing covers: `floor.Floor`.
    belt_cells: u64,
    empty_cells: u64,
    /// Turns along belts (`floor.Floor`).
    bends: u64,
    columns_by: floor.Columns,
    /// How blocks were placed, and the fill the packer aimed at
    /// (`floor.Floor`).
    placed_by: floor.Placer = .columns,
    fill_target: ?u8 = null,
    /// Cells blocks cover: over `width` times `height`, the floor's fill.
    block_cells: u64 = 0,
    /// Block inputs a recycled byproduct feeds, where the floor can back
    /// up and stop, in block order.
    risks: []const Risk,
    /// The floor drawn, a line a row of cells (`floor.draw`), each block by
    /// its letter in `labels`.
    map: []const []const u8,
};

/// Block letters, in block order; past these, `#`.
pub const labels = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

pub fn label(block: usize) u8 {
    return if (block < labels.len) labels[block] else '#';
}

pub const Error = plan.Error || error{
    /// A step's machine has no size in fac.
    NoSize,
};

/// Lays out `p`'s steps as a floor whose inputs come in on `options.in`
/// and whose outputs leave by `options.out`.
pub fn lay(arena: Allocator, c: Catalog, d: resolve.Defaults, p: plan.Plan, options: floor.Options) Error!Floor {
    return layIngress(arena, c, d, p, options, false);
}

/// As `lay`; with `station`, every input comes in on one line at one
/// ingress, to a station whose port for each item feeds what the input
/// fed. The station is a node like a block, so the floor routes its belts
/// and counts their crossings as any other.
pub fn layIngress(arena: Allocator, c: Catalog, d: resolve.Defaults, p: plan.Plan, options: floor.Options, station: bool) Error!Floor {
    return layFolded(arena, c, d, p, options, station, .none);
}

/// As `layIngress`, each block's machines folded into rows by `fold`.
pub fn layFolded(arena: Allocator, c: Catalog, d: resolve.Defaults, p: plan.Plan, options: floor.Options, station: bool, fold: Fold) Error!Floor {
    // Blocks, raw side first: the steps run in resolution order, users
    // before what feeds them.
    var blocks: std.ArrayList(Block) = .empty;
    var nodes: std.ArrayList(floor.Node) = .empty;
    var step = p.steps.len;
    while (step > 0) {
        step -= 1;
        const s = p.steps[step];
        if (s.whole.count == 0) continue;
        const recipe = c.recipes[s.recipe];
        const footprint = space.Footprint.ofKey(c.machines[recipe.machine].key) orelse return error.NoSize;
        const pitch = space.minPitch(footprint, yaw, .y);
        const depth = footprint.extent(yaw).x;
        const inputs = try ports(arena, c, p, try plan.flows(arena, c, s, .inputs));
        const outputs = try ports(arena, c, p, try plan.flows(arena, c, s, .outputs));
        var block: Block = .{
            .step = @intCast(step),
            .machine = recipe.machine,
            .machines = s.whole.count,
            .clock = s.whole.clock,
            .pitch_cm = pitch,
            .depth_cm = depth,
            .inputs = inputs,
            .outputs = outputs,
            .at = undefined,
            .column = undefined,
            .row_in_lanes = lanes(inputs),
            .row_out_lanes = lanes(outputs),
        };
        try foldBlock(c, p, &block, fold);
        try blocks.append(arena, block);
        const size = blockCells(block);
        try nodes.append(arena, .{
            .width = @intCast(size.width),
            .height = @intCast(size.height),
            .inputs = @intCast(inputs.len),
            .outputs = @intCast(outputs.len),
        });
    }

    // Who makes and who uses each item, in block order: byproducts before
    // the step it defaults to, as the plan counted them, and goals last.
    // An exported supplier feeds no one: it leaves, and what its item is
    // used for comes in or from its default maker.
    const Supplier = struct { block: u32, port: u32, left: Rational, byproduct: bool, exported: bool };
    const Consumer = struct { to: union(enum) { block: struct { block: u32, port: u32 }, goal }, left: Rational };
    const made = try arena.alloc(std.ArrayList(Supplier), c.items.len);
    const used = try arena.alloc(std.ArrayList(Consumer), c.items.len);
    for (made, used) |*m, *u| {
        m.* = .empty;
        u.* = .empty;
    }
    // Byproducts first, as the plan counted them, then the default maker;
    // exported byproducts last, so they leave.
    for (0..3) |pass| {
        for (blocks.items, 0..) |block, index| {
            const recipe_index = p.steps[block.step].recipe;
            for (block.outputs, 0..) |port, k| {
                const source = d.sources[port.item];
                const byproduct = !(source == .recipe and source.recipe == recipe_index);
                const want: usize = if (!byproduct) 1 else if (d.leaves(port.item)) 2 else 0;
                if (want != pass) continue;
                try made[port.item].append(arena, .{ .block = @intCast(index), .port = @intCast(k), .left = port.per_minute, .byproduct = byproduct, .exported = want == 2 });
            }
        }
    }
    for (blocks.items, 0..) |block, index| {
        for (block.inputs, 0..) |port, k| try used[port.item].append(arena, .{ .to = .{ .block = .{ .block = @intCast(index), .port = @intCast(k) } }, .left = port.per_minute });
    }
    for (p.goals) |goal| try used[goal.item].append(arena, .{ .to = .goal, .left = goal.per_minute });

    // Each item's flow, maker by maker to user by user; then the rest of
    // what is made leaves, and the rest of what is used comes in.
    var inputs: std.ArrayList(Terminal) = .empty;
    var outputs: std.ArrayList(Terminal) = .empty;
    const Flow = struct { item: ItemIndex, per_minute: Rational, from: End, to: End, byproduct: bool, port_from: u32 = 0, port_to: u32 = 0, overflow: bool = false };
    var flows: std.ArrayList(Flow) = .empty;
    for (made, used, 0..) |suppliers, consumers, item_index| {
        const item: ItemIndex = @intCast(item_index);
        var i: usize = 0;
        for (consumers.items) |*consumer| {
            while (consumer.left.isPositive() and i < suppliers.items.len and !suppliers.items[i].exported) {
                const supplier = &suppliers.items[i];
                const amount = if (supplier.left.order(consumer.left) == .lt) supplier.left else consumer.left;
                supplier.left = try supplier.left.sub(amount);
                consumer.left = try consumer.left.sub(amount);
                if (amount.isPositive()) try flows.append(arena, .{
                    .item = item,
                    .per_minute = amount,
                    .from = .{ .block = supplier.block },
                    .port_from = supplier.port,
                    .to = try consumerEnd(arena, consumer.*, &outputs, item, amount),
                    .port_to = if (consumer.to == .block) consumer.to.block.port else 0,
                    .byproduct = supplier.byproduct,
                });
                if (!supplier.left.isPositive()) i += 1;
            }
        }
        for (suppliers.items) |supplier| {
            if (!supplier.left.isPositive()) continue;
            try outputs.append(arena, .{ .item = item, .per_minute = supplier.left, .at = null, .surplus = true });
            try flows.append(arena, .{ .item = item, .per_minute = supplier.left, .from = .{ .block = supplier.block }, .port_from = supplier.port, .to = .{ .output = @intCast(outputs.items.len - 1) }, .byproduct = supplier.byproduct });
        }
        var short = Rational.zero;
        for (consumers.items) |consumer| short = try short.add(consumer.left);
        if (!short.isPositive()) continue;
        try inputs.append(arena, .{ .item = item, .per_minute = short, .at = null });
        const terminal: u32 = @intCast(inputs.items.len - 1);
        for (consumers.items) |consumer| {
            if (!consumer.left.isPositive()) continue;
            try flows.append(arena, .{
                .item = item,
                .per_minute = consumer.left,
                .from = .{ .input = terminal },
                .to = try consumerEnd(arena, consumer, &outputs, item, consumer.left),
                .port_to = if (consumer.to == .block) consumer.to.block.port else 0,
                .byproduct = false,
            });
        }
    }

    // A raw item passed through (`--pass`) is a through line: it comes in
    // with what the blocks take, runs the whole floor, and leaves on the
    // output side, the blocks tapping it on the way.
    for (p.extraction) |e| {
        if (!e.passed.isPositive()) continue;
        const terminal: u32 = for (inputs.items, 0..) |t, index| {
            if (t.item == e.resource) break @intCast(index);
        } else terminal: {
            try inputs.append(arena, .{ .item = e.resource, .per_minute = .zero, .at = null });
            break :terminal @intCast(inputs.items.len - 1);
        };
        const input = &inputs.items[terminal];
        input.per_minute = try input.per_minute.add(e.passed);
        input.passed = e.passed;
        try outputs.append(arena, .{ .item = e.resource, .per_minute = e.passed, .at = null, .surplus = true, .passed = e.passed });
        try flows.append(arena, .{ .item = e.resource, .per_minute = e.passed, .from = .{ .input = terminal }, .to = .{ .output = @intCast(outputs.items.len - 1) }, .byproduct = false });
    }

    // A recycled byproduct with somewhere to overflow gets an output port
    // of its own: a splitter on its maker's line sends there what its
    // users do not take, up to all of it, so the line never backs up.
    for (0..c.items.len) |item_index| {
        const item: ItemIndex = @intCast(item_index);
        const h = d.handlingOf(item);
        if (!h.recycle or h.destination() == null) continue;
        // One overflow belt from each maker's port, at what that port
        // recycles, all to one output port.
        var recycled = Rational.zero;
        var makers: std.ArrayList(Flow) = .empty;
        for (flows.items) |flow| {
            if (flow.item != item or !flow.byproduct or flow.to != .block) continue;
            recycled = try recycled.add(flow.per_minute);
            for (makers.items) |*maker| {
                if (std.meta.eql(maker.from, flow.from) and maker.port_from == flow.port_from) {
                    maker.per_minute = try maker.per_minute.add(flow.per_minute);
                    break;
                }
            } else try makers.append(arena, flow);
        }
        if (makers.items.len == 0) continue;
        try outputs.append(arena, .{ .item = item, .per_minute = recycled, .at = null, .surplus = true, .overflow = true });
        const port: u32 = @intCast(outputs.items.len - 1);
        for (makers.items) |maker| {
            try flows.append(arena, .{ .item = item, .per_minute = maker.per_minute, .from = maker.from, .port_from = maker.port_from, .to = .{ .output = port }, .byproduct = true, .overflow = true });
        }
    }

    // Byproducts last, so the walk that finds loops follows each item's
    // own maker first.
    var ordered: std.ArrayList(Flow) = .empty;
    for (0..2) |pass| {
        for (flows.items) |flow| if (flow.byproduct == (pass == 1)) try ordered.append(arena, flow);
    }
    // With a station, it is the node after the blocks: the line comes in
    // at the one input terminal to its port, and each input's flows leave
    // from its port for that input instead of from the side.
    const with_station = station and inputs.items.len > 0;
    const station_node: u32 = @intCast(nodes.items.len);
    if (with_station) try nodes.append(arena, .{ .width = 2, .height = 1, .inputs = 1, .outputs = @intCast(inputs.items.len) });
    const edges = try arena.alloc(floor.Edge, ordered.items.len + @intFromBool(with_station));
    if (with_station) edges[ordered.items.len] = .{ .from = .{ .terminal = 0 }, .to = .{ .port = .{ .node = station_node, .port = 0 } } };
    for (edges[0..ordered.items.len], ordered.items) |*edge, flow| edge.* = .{
        .from = switch (flow.from) {
            .input => |t| if (with_station) .{ .port = .{ .node = station_node, .port = t } } else .{ .terminal = t },
            .block => |b| .{ .port = .{ .node = b, .port = flow.port_from } },
            .output => unreachable,
        },
        .to = switch (flow.to) {
            .output => |t| .{ .terminal = t },
            .block => |b| .{ .port = .{ .node = b, .port = flow.port_to } },
            .input => unreachable,
        },
    };
    const graph: floor.Graph = .{
        .nodes = nodes.items,
        .inputs = if (with_station) 1 else @intCast(inputs.items.len),
        .outputs = @intCast(outputs.items.len),
        .edges = edges,
    };
    var laid = try floor.grow(arena, graph, try pack.lay(arena, graph, options), options, min_platform_cells, min_platform_cells);
    // On a spine, what crosses goes up a level over it, on ramps.
    if (laid.placed_by == .spine) try ramp.raise(arena, graph, &laid, options.in == .west or options.in == .east);

    for (blocks.items, laid.nodes[0..blocks.items.len], laid.columns[0..blocks.items.len]) |*block, rect, column| {
        block.at = rect;
        block.column = column;
    }
    const ingress: ?Ingress = if (with_station) .{
        .at = laid.inputs[0],
        .station = laid.nodes[station_node],
        .column = laid.columns[station_node],
        .path = laid.belts[ordered.items.len],
    } else null;
    if (ingress) |in| {
        for (inputs.items) |*terminal| terminal.at = in.at;
    } else for (inputs.items, laid.inputs) |*terminal, at| terminal.at = at;
    for (outputs.items, laid.outputs) |*terminal, at| terminal.at = at;
    const belts = try arena.alloc(Belt, ordered.items.len);
    var loops: u64 = 0;
    for (belts, ordered.items, laid.belts[0..ordered.items.len], laid.loops[0..ordered.items.len], 0..) |*belt, flow, path, loop, edge| {
        belt.* = .{
            .item = flow.item,
            .per_minute = flow.per_minute,
            .line = try .of(c.items[flow.item].form, flow.per_minute, cap(c, p, flow.item)),
            .from = flow.from,
            .to = flow.to,
            .loop = loop,
            .byproduct = flow.byproduct,
            .overflow = flow.overflow,
            .path = path,
            .route = if (edge < laid.routes.len) laid.routes[edge] else &.{},
        };
        loops += @intFromBool(loop);
    }
    var risks: std.ArrayList(Risk) = .empty;
    for (blocks.items, 0..) |block, index| {
        for (block.inputs, 0..) |port, k| {
            // An item on two ports of a block is one input here.
            const again = for (block.inputs[0..k]) |earlier| {
                if (earlier.item == port.item) break true;
            } else false;
            if (again) continue;
            const h = d.handlingOf(port.item);
            var risk: Risk = .{ .block = @intCast(index), .item = port.item, .recycled = .zero, .fresh = .zero, .loop = false, .overflow = if (h.recycle) h.destination() else null };
            for (belts) |belt| {
                if (belt.item != port.item or belt.to != .block or belt.to.block != index) continue;
                if (belt.byproduct) {
                    risk.recycled = try risk.recycled.add(belt.per_minute);
                    risk.loop = risk.loop or belt.loop;
                } else {
                    risk.fresh = try risk.fresh.add(belt.per_minute);
                }
            }
            if (risk.recycled.isPositive()) try risks.append(arena, risk);
        }
    }
    // The station draws as `=`, the line coming in.
    const letters = try arena.alloc(u8, nodes.items.len);
    for (letters, 0..) |*letter, index| letter.* = if (index < blocks.items.len) label(index) else '=';
    return .{
        .width = laid.width,
        .height = laid.height,
        .in = options.in,
        .out = options.out,
        .blocks = blocks.items,
        .inputs = inputs.items,
        .outputs = outputs.items,
        .belts = belts,
        .ingress = ingress,
        .crossings = laid.crossings,
        .ramps = laid.ramps,
        .lifts = laid.lifts,
        .level_crossings = laid.level_crossings,
        .loops = loops,
        .belt_cells = laid.belt_cells,
        .empty_cells = laid.empty_cells,
        .bends = laid.bends,
        .columns_by = laid.columns_by,
        .placed_by = laid.placed_by,
        .fill_target = laid.fill_target,
        .block_cells = laid.blockCells(),
        .risks = risks.items,
        .map = try floor.draw(arena, laid, letters),
    };
}

/// Where each machine of `block` stands on `f`, in row order: whole
/// centimeters from the floor's north-west corner, x east and y south as
/// its cells, on the floor (z 0). Laid out facing west to east, the row
/// runs north to south past the input manifolds, a machine's middle every
/// `pitch_cm`; the floor's turn toward `f.in` turns the row and every yaw
/// with it. The caller owns the slice.
pub fn placements(arena: Allocator, f: Floor, block: Block) Allocator.Error![]const space.Placement {
    const turns = floor.Side.west.turnsTo(f.in);
    // The block's size before the floor turned.
    var width = block.at.width * cell_cm;
    var height = block.at.height * cell_cm;
    if (turns % 2 == 1) std.mem.swap(i64, &width, &height);
    const result = try arena.alloc(space.Placement, block.machines);
    const per_row = block.perRow();
    // A folded block's lane across its north end comes first.
    const top: i64 = if (block.rows > 1) cell_cm else 0;
    for (result, 0..) |*p, k| {
        const row: i64 = @intCast(k / per_row);
        const in_row: i64 = @intCast(k % per_row);
        var at: space.Vec3 = .{
            .x = row * block.rowWidthCm() + block.row_in_lanes * cell_cm + @divExact(block.depth_cm, 2),
            .y = top + in_row * block.pitch_cm + @divExact(block.pitch_cm, 2),
            .z = 0,
        };
        // A quarter turn clockwise, as `floor` turns the whole floor: the
        // block's west side becomes its north side.
        var w = width;
        var h = height;
        for (0..turns) |_| {
            // A new value, not `at = .{ ... }`, which would write `x`
            // before it reads it for `y`.
            const turned: space.Vec3 = .{ .x = h - at.y, .y = at.x, .z = 0 };
            at = turned;
            std.mem.swap(i64, &w, &h);
        }
        p.* = .{
            .machine = block.machine,
            .at = at.add(.{ .x = block.at.x * cell_cm, .y = block.at.y * cell_cm, .z = 0 }),
            .yaw = yaw.turned(turns),
        };
    }
    return result;
}

/// The belt or pipe inside a block for each of its ports, in centimeters,
/// inputs then outputs in the block's order: each row's manifold from the
/// block's north edge to the last machine it feeds, and from the
/// manifold across to each machine's port, which stands in the middle of
/// the machine's end (`catalog.build.machine_ports`); a folded block's
/// lane across its north end too. A port carried on more lines than one
/// splits each row's machines among them, the first lines taking one more
/// where they do not split evenly. The caller owns the slice.
pub fn portRuns(arena: Allocator, c: Catalog, p: plan.Plan, block: Block) Error![]const i64 {
    const row_lines = try arena.alloc(u64, block.inputs.len + block.outputs.len);
    for (block.inputs, row_lines[0..block.inputs.len]) |port, *n| n.* = try rowLines(c, p, port, block.rows);
    for (block.outputs, row_lines[block.inputs.len..]) |port, *n| n.* = try rowLines(c, p, port, block.rows);
    const runs = try arena.alloc(i64, row_lines.len);
    sideRuns(block, block.inputs, row_lines[0..block.inputs.len], .input, runs[0..block.inputs.len]);
    sideRuns(block, block.outputs, row_lines[block.inputs.len..], .output, runs[block.inputs.len..]);
    return runs;
}

/// Lines one row's share of `port` takes, as `rowLanes` counts them.
fn rowLines(c: Catalog, p: plan.Plan, port: Port, rows: u32) Error!u64 {
    const share = try port.per_minute.div(.int(rows));
    return (try plan.Line.of(c.items[port.item].form, share, cap(c, p, port.item))).count;
}

/// `portRuns` for one side's `list`, each port on `row_lines` lines a row.
fn sideRuns(block: Block, list: []const Port, row_lines: []const u64, side: enum { input, output }, runs: []i64) void {
    const top: i64 = if (block.rows > 1) cell_cm else 0;
    const row_width = block.rowWidthCm();
    const in_face = block.row_in_lanes * cell_cm;
    const out_face = in_face + block.depth_cm;
    const out_lanes = (block.row_in_lanes + cells(block.depth_cm)) * cell_cm;
    const per_row = block.perRow();
    var lane: i64 = 0;
    for (list, row_lines, runs) |port, lines, *run| {
        run.* = 0;
        var left = block.machines;
        for (0..block.rows) |_| {
            const n = @min(per_row, left);
            left -= n;
            var first: u64 = 0;
            for (0..lines) |k| {
                const taps = n / lines + @intFromBool(k < n % lines);
                if (taps == 0) continue;
                const last: i64 = @intCast(first + taps - 1);
                first += taps;
                const mid = (lane + @as(i64, @intCast(k))) * cell_cm + @divExact(cell_cm, 2);
                const across = switch (side) {
                    .input => in_face - mid,
                    .output => out_lanes + mid - out_face,
                };
                run.* += top + last * block.pitch_cm + @divExact(block.pitch_cm, 2) + @as(i64, @intCast(taps)) * across;
            }
        }
        if (block.rows > 1) {
            // Along the north lane, from the input side to the last row's
            // manifold, or from the first row's to the output side.
            const mid = lane * cell_cm + @divExact(cell_cm, 2);
            const along = switch (side) {
                .input => (block.rows - 1) * row_width + mid,
                .output => @as(i64, block.rows) * row_width - (out_lanes + mid),
            };
            run.* += @as(i64, @intCast(port.line.count)) * along;
        }
        lane += @intCast(lines);
    }
}

/// A block's cells, west to east and north to south: its rows side by
/// side, as long as its longest row, and a lane across its north end when
/// it has more than one row.
pub fn blockCells(block: Block) struct { width: i64, height: i64 } {
    const rows: i64 = block.rows;
    const long: i64 = @intCast(block.perRow());
    return .{
        .width = rows * @divExact(block.rowWidthCm(), cell_cm),
        .height = cells(long * block.pitch_cm) + @intFromBool(block.rows > 1),
    };
}

/// Sets `block.rows` and its rows' lanes as `fold` asks.
fn foldBlock(c: Catalog, p: plan.Plan, block: *Block, fold: Fold) Error!void {
    const most: u64 = switch (fold) {
        .none => return,
        .rows_of => |n| (block.machines + n - 1) / n,
        .auto => @min(block.machines, max_rows),
    };
    if (most <= 1) return;
    var best = block.*;
    var best_long: i64 = std.math.maxInt(i64);
    var rows: u32 = 1;
    while (rows <= most) : (rows += 1) {
        var trial = block.*;
        try setRows(c, p, &trial, rows);
        // Rows of this length need fewer rows: skip an empty last row.
        if ((rows - 1) * trial.perRow() >= block.machines) continue;
        const size = blockCells(trial);
        const long = @max(size.width, size.height);
        // `rows_of` takes the rows it needs; `auto` the squarest.
        if (fold == .rows_of) {
            best = trial;
            continue;
        }
        if (long < best_long) {
            best = trial;
            best_long = long;
        }
    }
    block.* = best;
}

fn setRows(c: Catalog, p: plan.Plan, block: *Block, rows: u32) Error!void {
    block.rows = rows;
    block.row_in_lanes = try rowLanes(c, p, block.inputs, rows);
    block.row_out_lanes = try rowLanes(c, p, block.outputs, rows);
}

/// Cells across one row's manifolds, each at its share of the row's rate.
fn rowLanes(c: Catalog, p: plan.Plan, list: []const Port, rows: u32) Error!i64 {
    var total: i64 = 0;
    for (list) |port| {
        const share = try port.per_minute.div(.int(rows));
        const line = try plan.Line.of(c.items[port.item].form, share, cap(c, p, port.item));
        total += @intCast(line.count);
    }
    return total;
}

/// Where a flow to `consumer` ends: its block, or, for a goal, the output
/// terminal of that goal's item, made the first time.
fn consumerEnd(arena: Allocator, consumer: anytype, outputs: *std.ArrayList(Terminal), item: ItemIndex, amount: Rational) Error!End {
    switch (consumer.to) {
        .block => |b| return .{ .block = b.block },
        .goal => {
            for (outputs.items, 0..) |*terminal, index| {
                if (terminal.item == item and !terminal.surplus) {
                    terminal.per_minute = try terminal.per_minute.add(amount);
                    return .{ .output = @intCast(index) };
                }
            }
            try outputs.append(arena, .{ .item = item, .per_minute = amount, .at = null });
            return .{ .output = @intCast(outputs.items.len - 1) };
        },
    }
}

fn ports(arena: Allocator, c: Catalog, p: plan.Plan, flows: []const resolve.ItemRate) Error![]const Port {
    const result = try arena.alloc(Port, flows.len);
    for (result, flows) |*port, f| port.* = .{
        .item = f.item,
        .per_minute = f.per_minute,
        .line = try .of(c.items[f.item].form, f.per_minute, cap(c, p, f.item)),
    };
    return result;
}

/// The player's fastest belt or pipe for the item, as `fac plan` uses.
fn cap(c: Catalog, p: plan.Plan, item: ItemIndex) ?u8 {
    return if (c.items[item].form.isFluid()) p.pipe else p.belt;
}

/// Cells across a block's side for its manifolds: one a belt or pipe.
fn lanes(list: []const Port) i64 {
    var total: i64 = 0;
    for (list) |port| total += @intCast(port.line.count);
    return total;
}

/// Whole cells that hold `cm`.
fn cells(cm: i64) i64 {
    return @divFloor(cm + cell_cm - 1, cell_cm);
}

const testing = std.testing;

test "a port's run goes down each row's manifold and across to each machine" {
    const line: plan.Line = .{ .carrier = .belt, .mk = 1, .count = 1 };
    const both = [_]Port{
        .{ .item = 0, .per_minute = .int(30), .line = line },
        .{ .item = 1, .per_minute = .int(30), .line = line },
    };
    // Three constructor-like machines 10 m deep at a 10 m pitch, two
    // input lanes and one output lane.
    var block: Block = .{
        .step = 0,
        .machine = 0,
        .machines = 3,
        .clock = .int(1),
        .pitch_cm = 1000,
        .depth_cm = 1000,
        .inputs = &both,
        .outputs = both[0..1],
        .at = .{ .x = 0, .y = 0, .width = 8, .height = 15 },
        .column = 0,
        .row_in_lanes = 2,
        .row_out_lanes = 1,
    };
    var runs: [3]i64 = undefined;
    sideRuns(block, block.inputs, &.{ 1, 1 }, .input, runs[0..2]);
    sideRuns(block, block.outputs, &.{1}, .output, runs[2..]);
    // Down to the last machine's middle (25 m), then 3 m and 1 m across
    // from each lane's middle to the machines' west ends.
    try testing.expectEqual(@as(i64, 2500 + 3 * 300), runs[0]);
    try testing.expectEqual(@as(i64, 2500 + 3 * 100), runs[1]);
    try testing.expectEqual(@as(i64, 2500 + 3 * 100), runs[2]);

    // Two lines for the first input: the first two machines on one, the
    // third on the other.
    sideRuns(block, block.inputs[0..1], &.{2}, .input, runs[0..1]);
    try testing.expectEqual(@as(i64, (1500 + 2 * 300) + (2500 + 1 * 100)), runs[0]);

    // Folded into two rows: two machines, then one, below a 2 m lane, and
    // along that lane to the second row's manifold (a row 16 m wide).
    block.rows = 2;
    sideRuns(block, block.inputs[0..1], &.{1}, .input, runs[0..1]);
    try testing.expectEqual(@as(i64, (200 + 1500 + 2 * 300) + (200 + 500 + 300) + (1600 + 100)), runs[0]);
    sideRuns(block, block.outputs, &.{1}, .output, runs[2..]);
    try testing.expectEqual(@as(i64, (200 + 1500 + 2 * 100) + (200 + 500 + 100) + (3200 - 1500)), runs[2]);
}
