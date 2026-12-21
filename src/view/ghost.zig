//! The ghost: a floor as a black box on the map, turned any whole number of
//! degrees, with one narrow trunk out of its input side and the nodes the
//! plan picked joined onto it by straight spurs. It is geometry only: fac
//! lays the floor out and picks the nodes (`layout floor` and `plan` with
//! `--origin`), and the view only reads where the box stands and how the
//! lines run.
//!
//! The frame is the map's: meters here, x east and y south, the floor's own
//! (its north-west corner is its origin). A floor turns about its middle,
//! clockwise from above: a quarter turn takes its west side to the north.
//!
//! The trunk. All the inputs come in at one ingress, the middle of the input
//! side, and run out together as lanes a few meters apart, one lane for each
//! resource the plan mines. A node's spur runs straight across to its
//! resource's lane and joins it at a junction, so the lanes only run as far
//! as their farthest junction and the whole bus stays narrow. A spur that has
//! to cross another lane to get to its own is counted, and the lanes' order
//! is the one that crosses least.
//!
//! The line. With a transport line (`--toward`), fac owns the geometry:
//! the plan's `transport` gives the stations, each node's spur, and what
//! each stretch carries, and the floor's `ingress` the one cell everything
//! comes in at. The view draws them as fac gives them, stands the box with
//! its ingress at the place, and turns its input side along the line
//! (`Ghost.standOnLine`); there is no trunk of its own then.

const std = @import("std");
const Allocator = std.mem.Allocator;
const command = @import("command.zig");
const floor_scene = @import("floor_scene.zig");

pub const Side = command.Side;
pub const Point = [2]f64;

/// Meters between one lane's middle and the next: belts side by side with
/// room to reach each.
pub const lane_pitch_m: f64 = 4;
/// Lanes past this many keep the floor's order: trying every order of more
/// is slow, and a bus of more resources is not a bus to share.
const max_ordered_lanes = 7;

/// A node the plan picked: where it stands on the map, in meters.
pub const Site = struct {
    id: []const u8,
    /// The resource's item key, as `layout floor` names an input's item.
    resource: []const u8,
    at: Point,
};

/// One node's straight spur onto its lane.
pub const Spur = struct {
    id: []const u8,
    node: Point,
    /// The junction on the lane: the node's projection on the trunk, or the
    /// lane's start when the node lies behind the ingress.
    foot: Point,
    /// Along the trunk from the ingress, in meters: negative behind it.
    along_m: f64,
    /// Across the trunk from its middle, in meters: positive to its right as
    /// it runs out.
    across_m: f64,
    /// The spur's length: the node to `foot`.
    length_m: f64,
};

/// One resource's lane in the trunk, with the nodes joined onto it.
pub const Bus = struct {
    item: floor_scene.Ref,
    per_minute: f64,
    /// Across the trunk from its middle, in meters: positive to the right.
    offset_m: f64,
    /// The lane's start, at the ingress, and its far end: as far as its
    /// farthest junction.
    from: Point,
    to: Point,
    spurs: []const Spur,
    /// The spurs' lengths added up.
    spur_total_m: f64,
    /// How many spurs start behind the ingress.
    behind: usize,
    /// How many other lanes this lane's spurs cross.
    crossings: usize,
};

pub const Trunk = struct {
    /// Where the lanes leave the box: the middle of its input side.
    ingress: Point,
    /// The way out: a unit vector, turned with the box.
    dir: Point,
    /// The longest lane.
    length_m: f64,
    buses: []const Bus,
    /// Spurs crossing a lane that is not their own, all lanes together.
    crossings: usize,
};

/// Where a terminal meets the box's edge, and the way out there.
pub const Edge = struct { at: Point, out: Point };

/// A factory's transport line as fac's plan gives it, in meters on the map.
pub const Line = struct {
    from: Point,
    toward: Point,
    /// Whether fac picked it (`--toward best`).
    chosen: bool,
    length_m: f64,
    spur_m: f64,
    cost_m: f64,
    /// Out from the factory, whose own station is first.
    stations: []const Station,
    /// One between each station and the next out.
    segments: []const Segment,

    pub const Station = struct { along_m: f64, at: Point, joins: []const Join };
    pub const Join = struct { id: []const u8, resource: floor_scene.Ref, per_minute: f64, spur_m: f64 };
    pub const Segment = struct { from_m: f64, to_m: f64, load: []const Load };
    pub const Load = struct { item: floor_scene.Ref, per_minute: f64 };

    /// The farthest station, where the line ends.
    pub fn end(l: Line) Point {
        return if (l.stations.len > 0) l.stations[l.stations.len - 1].at else l.from;
    }
};

pub const Ghost = struct {
    floor: floor_scene.Floor,
    sites: []const Site,
    /// The box's middle on the map, in meters.
    center: Point,
    /// Degrees clockwise from the floor as laid out, 0 to 359: any whole
    /// degree, since the box is only a box; the floor inside stays as fac
    /// laid it out.
    degrees: u16,
    /// The transport line fac planned, when the design runs one.
    line: ?Line = null,
    /// Why the plan does not fit the state, and fac's ways to make it fit,
    /// as a sentence (`Planned.misfit`); empty when it fits.
    misfit: []const u8 = "",
    /// fac's ways to make it fit, each a line the window's button runs
    /// (`Planned.fixes`); empty when it fits.
    fixes: []const Fix = &.{},

    pub fn widthM(g: Ghost) f64 {
        return @floatFromInt(g.floor.width * g.floor.cell_m);
    }

    pub fn heightM(g: Ghost) f64 {
        return @floatFromInt(g.floor.height * g.floor.cell_m);
    }

    /// A point of the floor, in meters from its north-west corner, on the map.
    pub fn toMap(g: Ghost, p: Point) Point {
        const local: Point = .{ p[0] - g.widthM() / 2, p[1] - g.heightM() / 2 };
        const t = rotate(local, g.degrees);
        return .{ g.center[0] + t[0], g.center[1] + t[1] };
    }

    /// A point of the map, in meters, as the floor sees it: from its
    /// north-west corner, in the floor's own turn.
    pub fn toFloor(g: Ghost, p: Point) Point {
        const t = rotate(.{ p[0] - g.center[0], p[1] - g.center[1] }, (360 - g.degrees % 360) % 360);
        return .{ t[0] + g.widthM() / 2, t[1] + g.heightM() / 2 };
    }

    /// The box's four corners on the map, from the north-west one clockwise.
    pub fn corners(g: Ghost) [4]Point {
        const w = g.widthM();
        const h = g.heightM();
        return .{ g.toMap(.{ 0, 0 }), g.toMap(.{ w, 0 }), g.toMap(.{ w, h }), g.toMap(.{ 0, h }) };
    }

    /// The side of the box that was the floor's `side`, as it stands now,
    /// to the nearest side when the box is turned between them.
    pub fn sideNow(g: Ghost, side: Side) Side {
        const quarters: u3 = @intCast((g.degrees + 45) / 90 % 4);
        return @fromBackingInt(@intCast(@as(u2, @intCast((@backingInt(side) + quarters) % 4))));
    }

    /// Which way the floor's `side` faces now, in degrees clockwise from
    /// north, 0 to 359.
    pub fn bearing(g: Ghost, side: Side) u16 {
        const was: u16 = switch (side) {
            .north => 0,
            .east => 90,
            .south => 180,
            .west => 270,
        };
        return (was + g.degrees) % 360;
    }

    /// The turn, in whole degrees, that points the input side at `to` (a map
    /// point in meters) from the box's middle; null when `to` is the middle.
    pub fn turnToward(g: Ghost, to: Point) ?u16 {
        const dx = to[0] - g.center[0];
        const dy = to[1] - g.center[1];
        if (dx == 0 and dy == 0) return null;
        const in_side = command.parseSide(g.floor.in) orelse .west;
        // The way the target lies, and the way the input side faces at
        // no turn, both in degrees clockwise from north (y points south).
        const target = std.math.atan2(dx, -dy) * 180 / std.math.pi;
        const bare: Ghost = .{ .floor = g.floor, .sites = g.sites, .center = g.center, .degrees = 0 };
        const was: f64 = @floatFromInt(bare.bearing(in_side));
        const wanted = @mod(@round(target - was), 360);
        return @intFromFloat(wanted);
    }

    /// A terminal's place on the box's edge, on the map, and the unit
    /// vector out of the box there. Null for one fac gave no place.
    pub fn port(g: Ghost, side: Side, t: floor_scene.Terminal) ?Edge {
        const cell: f64 = @floatFromInt(g.floor.cell_m);
        const cell_at = t.at orelse return null;
        const x = (@as(f64, @floatFromInt(cell_at.x)) + 0.5) * cell;
        const y = (@as(f64, @floatFromInt(cell_at.y)) + 0.5) * cell;
        const edge: Edge = switch (side) {
            .west => .{ .at = .{ 0, y }, .out = .{ -1, 0 } },
            .east => .{ .at = .{ g.widthM(), y }, .out = .{ 1, 0 } },
            .north => .{ .at = .{ x, 0 }, .out = .{ 0, -1 } },
            .south => .{ .at = .{ x, g.heightM() }, .out = .{ 0, 1 } },
        };
        return .{ .at = g.toMap(edge.at), .out = rotate(edge.out, g.degrees) };
    }

    /// Where the line comes in, on the map: the edge of the floor's
    /// ingress cell on its input side. Null with no ingress.
    pub fn ingressAt(g: Ghost) ?Point {
        const in = g.floor.ingress orelse return null;
        const at = in.at orelse return null;
        const t: floor_scene.Terminal = .{ .item = .{ .key = "", .name = "" }, .unit = "", .per_minute = 0, .per_minute_fraction = "", .at = at, .surplus = false };
        const in_side = command.parseSide(g.floor.in) orelse .west;
        return (g.port(in_side, t) orelse return null).at;
    }

    /// The box stood on its line: turned so its input side faces along the
    /// line, from `place` toward `toward`, and moved so the ingress is at
    /// `place`. Unchanged when the floor has no ingress or the line no way.
    pub fn standOnLine(g: Ghost, place: Point, toward: Point) Ghost {
        var stood = g;
        const dx = toward[0] - place[0];
        const dy = toward[1] - place[1];
        if (dx == 0 and dy == 0) return g;
        // The input side faces away from the floor, along the line.
        stood.center = place;
        stood.degrees = 0;
        stood.degrees = stood.turnToward(.{ place[0] + dx, place[1] + dy }) orelse return g;
        const at = stood.ingressAt() orelse return g;
        stood.center = .{ place[0] + (place[0] - at[0]), place[1] + (place[1] - at[1]) };
        return stood;
    }

    /// The trunk out of the input side, with a lane for each resource the
    /// plan mines and the nodes joined onto them; none when fac's line
    /// stands in for it.
    pub fn trunk(g: Ghost, arena: Allocator) Allocator.Error!Trunk {
        const in_side = command.parseSide(g.floor.in) orelse .west;
        const w = g.widthM();
        const h = g.heightM();
        const middle: Edge = switch (in_side) {
            .west => .{ .at = .{ 0, h / 2 }, .out = .{ -1, 0 } },
            .east => .{ .at = .{ w, h / 2 }, .out = .{ 1, 0 } },
            .north => .{ .at = .{ w / 2, 0 }, .out = .{ 0, -1 } },
            .south => .{ .at = .{ w / 2, h }, .out = .{ 0, 1 } },
        };
        const ingress = g.toMap(middle.at);
        const dir = rotate(middle.out, g.degrees);
        // To its right as it runs out, y south: the way out turned a quarter
        // clockwise.
        const right: Point = .{ -dir[1], dir[0] };

        // One lane for each input that has nodes, in the floor's order, each
        // node placed along and across the trunk.
        var raw: std.ArrayList(RawLane) = .empty;
        for (g.floor.inputs) |input| {
            var spurs: std.ArrayList(RawSpur) = .empty;
            var far: f64 = 0;
            for (g.sites) |site| {
                if (!std.mem.eql(u8, site.resource, input.item.key)) continue;
                const rel: Point = .{ site.at[0] - ingress[0], site.at[1] - ingress[1] };
                const along = rel[0] * dir[0] + rel[1] * dir[1];
                far = @max(far, along);
                try spurs.append(arena, .{ .site = site, .along = along, .across = rel[0] * right[0] + rel[1] * right[1] });
            }
            if (spurs.items.len == 0) continue;
            try raw.append(arena, .{ .input = input, .spurs = spurs.items, .far = far });
        }
        const order = try bestOrder(arena, raw.items);

        var lane_list: std.ArrayList(Bus) = .empty;
        var crossings: usize = 0;
        var length: f64 = 0;
        for (order, 0..) |lane_index, place| {
            const lane = raw.items[lane_index];
            const offset = laneOffset(place, order.len);
            const from: Point = .{ ingress[0] + right[0] * offset, ingress[1] + right[1] * offset };
            const to: Point = .{ from[0] + dir[0] * lane.far, from[1] + dir[1] * lane.far };
            const spurs = try arena.alloc(Spur, lane.spurs.len);
            var total: f64 = 0;
            var behind: usize = 0;
            for (spurs, lane.spurs) |*spur, raw_spur| {
                const reach = @max(raw_spur.along, 0);
                const foot: Point = .{ from[0] + dir[0] * reach, from[1] + dir[1] * reach };
                spur.* = .{
                    .id = raw_spur.site.id,
                    .node = raw_spur.site.at,
                    .foot = foot,
                    .along_m = raw_spur.along,
                    .across_m = raw_spur.across,
                    .length_m = std.math.hypot(raw_spur.site.at[0] - foot[0], raw_spur.site.at[1] - foot[1]),
                };
                total += spur.length_m;
                behind += @intFromBool(raw_spur.along < 0);
            }
            const crossed = crossingsOfLane(raw.items, order, place);
            crossings += crossed;
            length = @max(length, lane.far);
            try lane_list.append(arena, .{
                .item = lane.input.item,
                .per_minute = lane.input.per_minute,
                .offset_m = offset,
                .from = from,
                .to = to,
                .spurs = spurs,
                .spur_total_m = total,
                .behind = behind,
                .crossings = crossed,
            });
        }
        return .{
            .ingress = ingress,
            .dir = dir,
            .length_m = length,
            .buses = lane_list.items,
            .crossings = crossings,
        };
    }

    /// The lanes of the trunk, for callers that only draw them.
    pub fn buses(g: Ghost, arena: Allocator) Allocator.Error![]const Bus {
        if (g.line != null) return &.{};
        return (try g.trunk(arena)).buses;
    }

    /// Where a node the line takes stands on the map, by its id.
    pub fn siteOf(g: Ghost, id: []const u8) ?Point {
        for (g.sites) |site| {
            if (std.mem.eql(u8, site.id, id)) return site.at;
        }
        return null;
    }
};

const RawSpur = struct { site: Site, along: f64, across: f64 };
const RawLane = struct { input: floor_scene.Terminal, spurs: []const RawSpur, far: f64 };

/// Across the trunk from its middle, for the lane in `place` of `count`.
fn laneOffset(place: usize, count: usize) f64 {
    return (@as(f64, @floatFromInt(place)) - (@as(f64, @floatFromInt(count)) - 1) / 2) * lane_pitch_m;
}

/// How many other lanes the spurs of the lane in `place` cross: a lane is
/// crossed where it stands between the spur's lane and the node, and it
/// reaches as far along the trunk as the spur's junction.
fn crossingsOfLane(lanes: []const RawLane, order: []const usize, place: usize) usize {
    const own = lanes[order[place]];
    const offset = laneOffset(place, order.len);
    var crossed: usize = 0;
    for (own.spurs) |spur| {
        const lo = @min(offset, spur.across);
        const hi = @max(offset, spur.across);
        for (order, 0..) |other_index, other_place| {
            if (other_place == place) continue;
            const other_offset = laneOffset(other_place, order.len);
            if (other_offset > lo and other_offset < hi and @max(spur.along, 0) <= lanes[other_index].far) crossed += 1;
        }
    }
    return crossed;
}

/// The order of the lanes, across the trunk from left to right, with the
/// fewest crossings; the first of those tying, so it is the same each time.
fn bestOrder(arena: Allocator, lanes: []const RawLane) Allocator.Error![]const usize {
    const order = try arena.alloc(usize, lanes.len);
    for (order, 0..) |*slot, i| slot.* = i;
    if (lanes.len < 2 or lanes.len > max_ordered_lanes) return order;
    const trial = try arena.dupe(usize, order);
    var least: usize = std.math.maxInt(usize);
    while (true) {
        var crossed: usize = 0;
        for (0..trial.len) |place| crossed += crossingsOfLane(lanes, trial, place);
        if (crossed < least) {
            least = crossed;
            @memcpy(order, trial);
        }
        if (!nextPermutation(trial)) break;
    }
    return order;
}

/// The next order in lexicographic order, in place; false after the last.
fn nextPermutation(items: []usize) bool {
    if (items.len < 2) return false;
    var i = items.len - 1;
    while (i > 0 and items[i - 1] >= items[i]) i -= 1;
    if (i == 0) return false;
    var j = items.len - 1;
    while (items[j] <= items[i - 1]) j -= 1;
    std.mem.swap(usize, &items[i - 1], &items[j]);
    std.mem.reverse(usize, items[i..]);
    return true;
}

/// A vector turned `quarters` quarter turns clockwise, y south.
pub fn turnBy(p: Point, quarters: u2) Point {
    var x = p[0];
    var y = p[1];
    // Both read before either is written: a quarter turn clockwise, with y
    // south, takes (x, y) to (-y, x).
    for (0..quarters) |_| {
        const next_x = -y;
        y = x;
        x = next_x;
    }
    return .{ x, y };
}

/// A vector turned `degrees` clockwise, y south: exact for quarter turns.
pub fn rotate(p: Point, degrees: u16) Point {
    const d = degrees % 360;
    if (d % 90 == 0) return turnBy(p, @intCast(d / 90));
    const a = @as(f64, @floatFromInt(d)) * std.math.pi / 180;
    const c = @cos(a);
    const s = @sin(a);
    return .{ p[0] * c - p[1] * s, p[0] * s + p[1] * c };
}

// ------------------------------------------------------------ the plan's nodes

/// What the view reads of `fac plan --json`: the nodes it picked, and
/// its transport line.
const PlanJson = struct {
    extraction: []const struct {
        resource: floor_scene.Ref,
        nodes: []const struct {
            id: []const u8,
            position: struct { x: i64, y: i64 },
        } = &.{},
    } = &.{},
    transport: ?TransportJson = null,
};

/// A transport line as fac's JSON gives it (`transport` in `fac plan` and
/// `fac scout`).
pub const TransportJson = struct {
    from: Cm,
    toward: Cm,
    chosen: bool = false,
    length_m: f64,
    spur_m: f64,
    cost_m: f64,
    stations: []const struct {
        along_m: f64,
        at: Cm,
        joins: []const struct { id: []const u8, resource: floor_scene.Ref, per_minute: f64, spur_m: f64 } = &.{},
    } = &.{},
    segments: []const struct {
        from_m: f64,
        to_m: f64,
        load: []const struct { item: floor_scene.Ref, per_minute: f64 } = &.{},
    } = &.{},
};

pub const Cm = struct { x: i64, y: i64 };

/// What the view takes of a plan: the nodes it picked, its line, and,
/// when it does not fit, why and how it would (`misfitText`).
pub const Planned = struct { sites: []const Site, line: ?Line, misfit: []const u8 = "", fixes: []const Fix = &.{} };

/// One of fac's ways to make a plan fit, as the window's button offers it:
/// what it does in a few words, and the line it runs.
pub const Fix = struct { label: []const u8, command: command.Command };

const PlanFailure = struct {
    @"error": []const u8 = "",
    message: []const u8 = "",
    suggestions: ?Suggestions = null,
    plan: ?PlanJson = null,
};

/// What `fac plan` suggests when a plan does not fit (`infeasible`): the
/// most of each goal, a radius, a power budget, a tier.
pub const Suggestions = struct {
    radius_m: ?f64 = null,
    power_mw: ?f64 = null,
    tier: ?u32 = null,
    goals: []const struct { item: floor_scene.Ref, max_per_minute: ?f64 = null } = &.{},
};

/// Why a plan does not fit and fac's ways to make it fit, in a sentence
/// a person reads in the window: what binds, from fac's message, then the
/// goals that fit together (rounded down, so they still fit), the radius
/// (rounded up), the power budget, and the tier. The session's own
/// commands are quoted as typed; the state's power and tier are fac's.
pub fn misfitText(arena: Allocator, message: []const u8, suggestions: ?Suggestions) Allocator.Error![]const u8 {
    const prefix = "the plan does not fit: ";
    const why = if (std.mem.startsWith(u8, message, prefix)) message[prefix.len..] else message;
    var ways: std.ArrayList([]const u8) = .empty;
    if (suggestions) |s| {
        var goal: std.ArrayList(u8) = .empty;
        var every = s.goals.len > 0;
        for (s.goals) |g| {
            const most = g.max_per_minute orelse 0;
            // Two places, rounded down: a rate past the most does not fit.
            const shown = @floor(most * 100) / 100;
            if (!(shown > 0)) {
                every = false;
                break;
            }
            try goal.print(arena, " {s} {d}", .{ g.item.name, shown });
        }
        if (every) try ways.append(arena, try arena.print("lower the goals to 'goal{s}'", .{goal.items}));
        if (s.radius_m) |r| if (r > 0) try ways.append(arena, try arena.print("reach further: 'radius {d}', then 'save'", .{@ceil(r)}));
        if (s.power_mw) |mw| if (mw > 0) try ways.append(arena, try arena.print("raise your power budget to {d} MW ('fac state power {d}')", .{ mw, mw }));
        if (s.tier) |t| try ways.append(arena, try arena.print("reach tier {d} ('fac state tier {d}')", .{ t, t }));
    }
    if (ways.items.len == 0) return arena.print("does not fit: {s}", .{why});
    return arena.print("does not fit: {s}. To fit, {s}", .{ why, try std.mem.join(arena, "; or ", ways.items) });
}

/// fac's ways to make a plan fit, the same as `misfitText` names, each as
/// the line that takes it: the goals that fit together, the radius, the
/// power budget, the tier, in that order.
pub fn misfitFixes(arena: Allocator, suggestions: ?Suggestions) Allocator.Error![]const Fix {
    const s = suggestions orelse return &.{};
    var fixes: std.ArrayList(Fix) = .empty;
    var goal: std.ArrayList([]const u8) = .empty;
    var shown_goals: std.ArrayList(u8) = .empty;
    var every = s.goals.len > 0;
    for (s.goals) |g| {
        const shown = @floor((g.max_per_minute orelse 0) * 100) / 100;
        if (!(shown > 0)) {
            every = false;
            break;
        }
        try goal.appendSlice(arena, &.{ g.item.name, try arena.print("{d}", .{shown}) });
        try shown_goals.print(arena, "{s}{d} {s}", .{ if (shown_goals.items.len > 0) ", " else "", shown, g.item.name });
    }
    if (every) try fixes.append(arena, .{ .label = try arena.print("Lower to {s} a minute", .{shown_goals.items}), .command = .{ .goal = goal.items } });
    if (s.radius_m) |r| if (r > 0) try fixes.append(arena, .{
        .label = try arena.print("Reach {d} m for its nodes", .{@ceil(r)}),
        .command = .{ .state = try arena.dupe([]const u8, &.{ "radius", try arena.print("{d}", .{@ceil(r)}) }) },
    });
    if (s.power_mw) |mw| if (mw > 0) try fixes.append(arena, .{
        .label = try arena.print("Log a {d} MW power budget", .{mw}),
        .command = .{ .state = try arena.dupe([]const u8, &.{ "power", try arena.print("{d}", .{mw}) }) },
    });
    if (s.tier) |t| try fixes.append(arena, .{
        .label = try arena.print("Log tier {d}, once you have it", .{t}),
        .command = .{ .state = try arena.dupe([]const u8, &.{ "tier", try arena.print("{d}", .{t}) }) },
    });
    return fixes.items;
}

const max_bytes = 64 * 1024 * 1024;
/// A position's centimeters fit an i32, as every map position does.
const max_cm = std.math.maxInt(i32);

/// The nodes a plan picked, from its answer (`decodePlan`).
pub fn decodeSites(arena: Allocator, code: u8, stdout: []const u8, stderr: []const u8) error{ Malformed, OutOfMemory }![]const Site {
    return (try decodePlan(arena, code, stdout, stderr)).sites;
}

pub fn meters(p: Cm) error{Malformed}!Point {
    if (@abs(p.x) > max_cm or @abs(p.y) > max_cm) return error.Malformed;
    return .{ @as(f64, @floatFromInt(p.x)) / 100, @as(f64, @floatFromInt(p.y)) / 100 };
}

/// The nodes a plan picked and its line, from its answer: stdout when it
/// exits 0, else the failure's `plan` on stderr, when it carries one. A
/// failure with none gives no nodes. `Malformed` for bytes that are not
/// an answer.
pub fn decodePlan(arena: Allocator, code: u8, stdout: []const u8, stderr: []const u8) error{ Malformed, OutOfMemory }!Planned {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .max_value_len = max_bytes };
    const text = if (code == 0) stdout else stderr;
    if (text.len > max_bytes) return error.Malformed;
    var misfit: []const u8 = "";
    var fixes: []const Fix = &.{};
    const plan: PlanJson = if (code == 0)
        std.json.parseFromSliceLeaky(PlanJson, arena, text, options) catch |err| return mapError(err)
    else blk: {
        const failure = std.json.parseFromSliceLeaky(PlanFailure, arena, text, options) catch |err| return mapError(err);
        if (std.mem.eql(u8, failure.@"error", "infeasible")) {
            misfit = try misfitText(arena, failure.message, failure.suggestions);
            fixes = try misfitFixes(arena, failure.suggestions);
        }
        break :blk failure.plan orelse return .{ .sites = &.{}, .line = null, .misfit = misfit, .fixes = fixes };
    };
    var sites: std.ArrayList(Site) = .empty;
    for (plan.extraction) |row| {
        for (row.nodes) |node| {
            if (@abs(node.position.x) > max_cm or @abs(node.position.y) > max_cm) return error.Malformed;
            try sites.append(arena, .{
                .id = node.id,
                .resource = row.resource.key,
                .at = .{ @as(f64, @floatFromInt(node.position.x)) / 100, @as(f64, @floatFromInt(node.position.y)) / 100 },
            });
        }
    }
    const t = plan.transport orelse return .{ .sites = sites.items, .line = null, .misfit = misfit, .fixes = fixes };
    return .{ .sites = sites.items, .line = try lineOf(arena, t), .misfit = misfit, .fixes = fixes };
}

/// The view's line from fac's JSON of it.
pub fn lineOf(arena: Allocator, t: TransportJson) error{ Malformed, OutOfMemory }!Line {
    const stations = try arena.alloc(Line.Station, t.stations.len);
    for (stations, t.stations) |*station, row| {
        const joins = try arena.alloc(Line.Join, row.joins.len);
        for (joins, row.joins) |*join, j| join.* = .{ .id = j.id, .resource = j.resource, .per_minute = j.per_minute, .spur_m = j.spur_m };
        station.* = .{ .along_m = row.along_m, .at = try meters(row.at), .joins = joins };
    }
    const segments = try arena.alloc(Line.Segment, t.segments.len);
    for (segments, t.segments) |*segment, row| {
        const load = try arena.alloc(Line.Load, row.load.len);
        for (load, row.load) |*l, r| l.* = .{ .item = r.item, .per_minute = r.per_minute };
        segment.* = .{ .from_m = row.from_m, .to_m = row.to_m, .load = load };
    }
    return .{
        .from = try meters(t.from),
        .toward = try meters(t.toward),
        .chosen = t.chosen,
        .length_m = t.length_m,
        .spur_m = t.spur_m,
        .cost_m = t.cost_m,
        .stations = stations,
        .segments = segments,
    };
}

fn mapError(err: anyerror) error{ Malformed, OutOfMemory } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

fn testFloor(arena: Allocator) !floor_scene.Floor {
    return testFloorWith(arena, "{\"item\":{\"key\":\"Iron\",\"name\":\"Iron Ore\"},\"unit\":\"items\",\"per_minute\":60,\"per_minute_fraction\":\"60\",\"at\":{\"x\":0,\"y\":5},\"surplus\":false}");
}

/// A floor 20 m wide and 40 m tall, input on the west, with these inputs.
fn testFloorWith(arena: Allocator, inputs: []const u8) !floor_scene.Floor {
    const text = try std.fmt.allocPrint(arena,
        \\{{"goals":[],"fits":true,"in":"west","out":"east","cell_m":2,"width":10,"height":20,
        \\"foundations":0,"blocks":[],"belts":[],"crossings":0,"loops":0,"outputs":[],
        \\"inputs":[{s}]}}
    , .{inputs});
    const answer = try floor_scene.decode(arena, 0, text, "");
    return answer.floor;
}

fn terminal(key: []const u8) []const u8 {
    return switch (key[0]) {
        'I' => "{\"item\":{\"key\":\"Iron\",\"name\":\"Iron Ore\"},\"unit\":\"items\",\"per_minute\":60,\"per_minute_fraction\":\"60\",\"at\":{\"x\":0,\"y\":5},\"surplus\":false}",
        'C' => "{\"item\":{\"key\":\"Coal\",\"name\":\"Coal\"},\"unit\":\"items\",\"per_minute\":30,\"per_minute_fraction\":\"30\",\"at\":{\"x\":0,\"y\":9},\"surplus\":false}",
        else => "{\"item\":{\"key\":\"Stone\",\"name\":\"Limestone\"},\"unit\":\"items\",\"per_minute\":15,\"per_minute_fraction\":\"15\",\"at\":{\"x\":0,\"y\":14},\"surplus\":false}",
    };
}

test "four quarter turns are the identity, and one takes west to north" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var g: Ghost = .{ .floor = try testFloor(arena.allocator()), .sites = &.{}, .center = .{ 1000, -500 }, .degrees = 0 };
    const p: Point = .{ 3, 7 };
    const at0 = g.toMap(p);
    g.degrees = 90;
    const at1 = g.toMap(p);
    try testing.expect(at0[0] != at1[0] or at0[1] != at1[1]);
    var q = p;
    for (0..4) |_| q = turnBy(q, 1);
    try testing.expectEqual(p, q);
    g.degrees = 0;
    try testing.expectEqual(Side.west, g.sideNow(.west));
    g.degrees = 90;
    try testing.expectEqual(Side.north, g.sideNow(.west));
    g.degrees = 180;
    try testing.expectEqual(Side.east, g.sideNow(.west));
    g.degrees = 270;
    try testing.expectEqual(Side.south, g.sideNow(.west));
}

test "the box turns about its middle and keeps its size" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var g: Ghost = .{ .floor = try testFloor(arena.allocator()), .sites = &.{}, .center = .{ 100, 200 }, .degrees = 0 };
    // 20 m wide, 40 m tall.
    const flat = g.corners();
    try testing.expectEqual(Point{ 90, 180 }, flat[0]);
    try testing.expectEqual(Point{ 110, 220 }, flat[2]);
    g.degrees = 90;
    const turned = g.corners();
    // A quarter turn clockwise: the north-west corner lands north-east,
    // and the box is now 40 wide and 20 tall.
    try testing.expectEqual(Point{ 120, 190 }, turned[0]);
    try testing.expectEqual(Point{ 80, 210 }, turned[2]);
}

test "the map and the floor see a point alike, whatever the turn" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x7f10);
    const random = prng.random();
    var g: Ghost = .{ .floor = try testFloor(arena.allocator()), .sites = &.{}, .center = .{ 100, 200 }, .degrees = 0 };
    for (0..2000) |_| {
        g.degrees = random.uintLessThan(u16, 360);
        const p: Point = .{ @floatFromInt(random.intRangeAtMost(i32, -50, 70)), @floatFromInt(random.intRangeAtMost(i32, -50, 90)) };
        const back = g.toFloor(g.toMap(p));
        try testing.expectApproxEqAbs(p[0], back[0], 1e-9);
        try testing.expectApproxEqAbs(p[1], back[1], 1e-9);
    }
}

test "one trunk runs out of the middle of the input side, and the nodes join it by straight spurs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The ingress is the middle of the west edge, 20 m down: (90, 200) on
    // the map; the trunk runs west.
    const sites = [_]Site{
        .{ .id = "ahead", .resource = "Iron", .at = .{ 40, 181 } },
        .{ .id = "behind", .resource = "Iron", .at = .{ 120, 200 } },
        .{ .id = "other", .resource = "Coal", .at = .{ 0, 0 } },
    };
    var g: Ghost = .{ .floor = try testFloor(a), .sites = &sites, .center = .{ 100, 200 }, .degrees = 0 };
    const t = try g.trunk(a);
    try testing.expectEqual(Point{ 90, 200 }, t.ingress);
    try testing.expectEqual(Point{ -1, 0 }, t.dir);
    // Coal is no input of this floor: only the iron lane.
    try testing.expectEqual(@as(usize, 1), t.buses.len);
    const bus = t.buses[0];
    try testing.expectEqual(@as(f64, 0), bus.offset_m);
    try testing.expectEqual(@as(usize, 2), bus.spurs.len);
    try testing.expectEqual(@as(usize, 1), bus.behind);
    // 50 m out along the trunk, 19 m north of it; north is to the right as
    // it runs west.
    try testing.expectEqual(@as(f64, 50), bus.spurs[0].along_m);
    try testing.expectEqual(@as(f64, 19), bus.spurs[0].across_m);
    try testing.expectEqual(@as(f64, 19), bus.spurs[0].length_m);
    try testing.expectEqual(Point{ 40, 200 }, bus.spurs[0].foot);
    // Behind the ingress the spur runs to the lane's start.
    try testing.expectEqual(@as(f64, -30), bus.spurs[1].along_m);
    try testing.expectEqual(Point{ 90, 200 }, bus.spurs[1].foot);
    try testing.expectEqual(@as(f64, 30), bus.spurs[1].length_m);
    try testing.expectEqual(Point{ 40, 200 }, bus.to);
    try testing.expectEqual(@as(f64, 49), bus.spur_total_m);
    try testing.expectEqual(@as(f64, 50), t.length_m);
    // Turned a quarter, the trunk runs north out of the box's north side.
    g.degrees = 90;
    try testing.expectEqual(Point{ 0, -1 }, (try g.trunk(a)).dir);
}

test "lanes sit a pitch apart, only as long as their farthest junction, in the order that crosses least" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try std.mem.join(a, ",", &.{ terminal("Iron"), terminal("Coal") });
    // Trunk runs west from (90, 200); north is to its right. Iron's node is
    // 100 m out and 60 m north; coal's is 40 m out and 60 m south.
    const sites = [_]Site{
        .{ .id = "iron", .resource = "Iron", .at = .{ -10, 140 } },
        .{ .id = "coal", .resource = "Coal", .at = .{ 50, 260 } },
    };
    const g: Ghost = .{ .floor = try testFloorWith(a, inputs), .sites = &sites, .center = .{ 100, 200 }, .degrees = 0 };
    const t = try g.trunk(a);
    try testing.expectEqual(@as(usize, 2), t.buses.len);
    // With each node on its own side, the order that puts iron to the north
    // (its right) and coal to the south crosses nothing; the floor's order
    // (iron first, so on the left, the south) would cross twice.
    try testing.expectEqual(@as(usize, 0), t.crossings);
    try testing.expectEqualStrings("Coal", t.buses[0].item.name);
    try testing.expectEqual(@as(f64, -2), t.buses[0].offset_m);
    try testing.expectEqual(@as(f64, 2), t.buses[1].offset_m);
    // Each lane runs only as far as its own junction, along the trunk
    // (west, so x falls): coal's is 40 m out and iron's 100.
    try testing.expectEqual(@as(f64, -40), t.buses[0].to[0] - t.buses[0].from[0]);
    try testing.expectEqual(@as(f64, -100), t.buses[1].to[0] - t.buses[1].from[0]);
    try testing.expectEqual(@as(f64, 100), t.length_m);
}

test "a spur that must cross another lane is counted" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try std.mem.join(a, ",", &.{ terminal("Iron"), terminal("Coal") });
    // Both nodes lie to the north, iron nearer out: one lane is crossed
    // whichever lane goes next to the north.
    const sites = [_]Site{
        .{ .id = "iron", .resource = "Iron", .at = .{ 30, 100 } },
        .{ .id = "coal", .resource = "Coal", .at = .{ 30, 120 } },
    };
    const g: Ghost = .{ .floor = try testFloorWith(a, inputs), .sites = &sites, .center = .{ 100, 200 }, .degrees = 0 };
    const t = try g.trunk(a);
    try testing.expectEqual(@as(usize, 1), t.crossings);
}

test "orders of lanes come in turn, each once" {
    var items = [_]usize{ 0, 1, 2 };
    var seen: usize = 1;
    while (nextPermutation(&items)) seen += 1;
    try testing.expectEqual(@as(usize, 6), seen);
    try testing.expectEqualSlices(usize, &.{ 2, 1, 0 }, &items);
}

test "any whole degree turns the box about its middle, and the input faces where it is turned toward" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(0x7007);
    const random = prng.random();
    // Quarter turns are exact; others agree with them at multiples of 90.
    try testing.expectEqual(turnBy(.{ 3, 7 }, 3), rotate(.{ 3, 7 }, 270));
    const slant = rotate(.{ 1, 0 }, 45);
    try testing.expectApproxEqAbs(@sqrt(0.5), slant[0], 1e-12);
    try testing.expectApproxEqAbs(@sqrt(0.5), slant[1], 1e-12);
    for ([_][]const u8{ "north", "east", "south", "west" }) |side| {
        var floor = try testFloor(a);
        floor.in = side;
        const in_side = command.parseSide(side).?;
        for (0..500) |_| {
            var g: Ghost = .{ .floor = floor, .sites = &.{}, .center = .{ 0, 0 }, .degrees = 0 };
            const target: Point = .{ @floatFromInt(random.intRangeAtMost(i32, -3000, 3000)), @floatFromInt(random.intRangeAtMost(i32, -3000, 3000)) };
            if (target[0] == 0 and target[1] == 0) continue;
            g.degrees = g.turnToward(target).?;
            try testing.expect(g.degrees < 360);
            // The way out of the input side, once turned, points at the
            // target to within the half degree the whole-degree turn rounds to.
            const out = rotate(switch (in_side) {
                .north => .{ 0, -1 },
                .east => .{ 1, 0 },
                .south => .{ 0, 1 },
                .west => .{ -1, 0 },
            }, g.degrees);
            const wanted = std.math.atan2(target[1], target[0]);
            const got = std.math.atan2(out[1], out[0]);
            var apart = @abs(wanted - got);
            if (apart > std.math.pi) apart = 2 * std.math.pi - apart;
            try testing.expect(apart <= 0.5 * std.math.pi / 180.0 + 1e-9);
        }
    }
    // At the middle there is nothing to face.
    const here: Ghost = .{ .floor = try testFloor(a), .sites = &.{}, .center = .{ 5, 5 }, .degrees = 0 };
    try testing.expect(here.turnToward(.{ 5, 5 }) == null);
    try testing.expectEqual(@as(?u16, 90), here.turnToward(.{ 5, -100 }));
    try testing.expectEqual(@as(?u16, 180), here.turnToward(.{ 100, 5 }));
    try testing.expectEqual(@as(?u16, 270), here.turnToward(.{ 5, 100 }));
    try testing.expectEqual(@as(?u16, 0), here.turnToward(.{ -100, 5 }));
}

test "the plan's nodes read from its answer, and a failure's plan too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const extraction = "\"extraction\":[{\"resource\":{\"key\":\"Iron\",\"name\":\"Iron Ore\"},\"nodes\":[{\"id\":\"N1\",\"position\":{\"x\":12345,\"y\":-600,\"z\":5}}]}]";
    const ok = try decodeSites(a, 0, "{" ++ extraction ++ "}", "");
    try testing.expectEqual(@as(usize, 1), ok.len);
    try testing.expectEqual(Point{ 123.45, -6 }, ok[0].at);
    const failed = try decodeSites(a, 1, "", "{\"error\":\"infeasible\",\"plan\":{" ++ extraction ++ "}}");
    try testing.expectEqual(@as(usize, 1), failed.len);
    const bare = try decodeSites(a, 1, "", "{\"error\":\"not_found\",\"message\":\"no\"}");
    try testing.expectEqual(@as(usize, 0), bare.len);
    try testing.expectError(error.Malformed, decodeSites(a, 0, "{" ++ "\"extraction\":[{\"resource\":{\"key\":\"I\",\"name\":\"I\"},\"nodes\":[{\"id\":\"N\",\"position\":{\"x\":9000000000000,\"y\":0}}]}]}", ""));
}

test "a plan that does not fit says why, and fac's ways to make it fit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Power binds: the goals that fit together, rounded down, or the budget.
    const power = try decodePlan(a, 1, "",
        \\{"error":"infeasible","message":"the plan does not fit: power: needs up to 86.375 MW, budget 50 MW",
        \\"suggestions":{"radius_m":null,"power_mw":86.375,"tier":null,"supply":[],
        \\"goals":[{"item":{"key":"R","name":"Reinforced Iron Plate"},"max_per_minute":2.894356},{"item":{"key":"T","name":"Rotor"},"max_per_minute":2.315485}]},
        \\"plan":{"extraction":[]}}
    );
    try testing.expectEqualStrings("does not fit: power: needs up to 86.375 MW, budget 50 MW. To fit, lower the goals to 'goal Reinforced Iron Plate 2.89 Rotor 2.31'; or raise your power budget to 86.375 MW ('fac state power 86.375')", power.misfit);
    // Supply binds with no rate that fits: only the radius, rounded up.
    const supply = try decodePlan(a, 1, "",
        \\{"error":"infeasible","message":"the plan does not fit: Iron Ore: needs 105 items per minute, 0 in reach with Miner Mk.1",
        \\"suggestions":{"radius_m":511.38,"power_mw":null,"tier":null,"goals":[{"item":{"key":"R","name":"Rotor"},"max_per_minute":null}]}}
    );
    try testing.expectEqualStrings("does not fit: Iron Ore: needs 105 items per minute, 0 in reach with Miner Mk.1. To fit, reach further: 'radius 512', then 'save'", supply.misfit);
    try testing.expectEqual(@as(usize, 0), supply.sites.len);
    // A tier binds; and a plan that fits, or another failure, says nothing.
    const tier = try decodePlan(a, 1, "", "{\"error\":\"infeasible\",\"message\":\"the plan does not fit: Assembler: needs tier 2\",\"suggestions\":{\"tier\":2}}");
    try testing.expectEqualStrings("does not fit: Assembler: needs tier 2. To fit, reach tier 2 ('fac state tier 2')", tier.misfit);
    try testing.expectEqualStrings("", (try decodePlan(a, 0, "{\"extraction\":[]}", "")).misfit);
    try testing.expectEqualStrings("", (try decodePlan(a, 1, "", "{\"error\":\"not_found\",\"message\":\"no\"}")).misfit);
    // The same ways as buttons: each a line the session runs.
    const lines = struct {
        fn of(gpa: Allocator, fixes: []const Fix) ![]const []const u8 {
            var out: std.ArrayList([]const u8) = .empty;
            for (fixes) |f| {
                var w: std.Io.Writer.Allocating = .init(gpa);
                try command.format(f.command, &w.writer);
                try out.append(gpa, try gpa.print("{s}: {s}", .{ f.label, w.written() }));
            }
            return out.items;
        }
    };
    const power_fixes = try lines.of(a, power.fixes);
    try testing.expectEqual(@as(usize, 2), power_fixes.len);
    try testing.expectEqualStrings("Lower to 2.89 Reinforced Iron Plate, 2.31 Rotor a minute: goal 'Reinforced Iron Plate' 2.89 Rotor 2.31", power_fixes[0]);
    try testing.expectEqualStrings("Log a 86.375 MW power budget: state power 86.375", power_fixes[1]);
    try testing.expectEqualStrings("Reach 512 m for its nodes: state radius 512", (try lines.of(a, supply.fixes))[0]);
    try testing.expectEqualStrings("Log tier 2, once you have it: state tier 2", (try lines.of(a, tier.fixes))[0]);
    try testing.expectEqual(@as(usize, 0), (try decodePlan(a, 0, "{\"extraction\":[]}", "")).fixes.len);
}

test "random bytes decode to an error, never a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x9057);
    const random = prng.random();
    const alphabet = "{}[]\":,0123456789.-truefalsnl abcxyz_";
    var bytes: [256]u8 = undefined;
    for (0..5_000) |_| {
        const len = random.uintLessThan(usize, bytes.len);
        for (bytes[0..len]) |*b| b.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        _ = decodeSites(arena.allocator(), random.uintLessThan(u8, 2), bytes[0..len], bytes[0..len]) catch {}; // any error is an answer; only a crash would fail
    }
}
