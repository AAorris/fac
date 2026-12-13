//! fac-view's state and behaviour, with no window or GPU: the scene, the
//! camera, the factory's origin and radius, a floor, and what each
//! `Command` does to them. The sokol window (`view/`) only draws
//! what this holds and turns input into commands, so everything here runs
//! in `zig build test`.
//!
//! What the view asks of fac follows one rule: facts from the dataset
//! (nodes, positions, purities, machine sizes), answers from the CLI
//! (`cli.run` with `--json`: the state, floors, saving), so the view shows
//! exactly what an agent reads, and goal parsing, limits, and failures have
//! one code path.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Rational = @import("../core/rational.zig").Rational;
const map_point = @import("../core/map_point.zig");
const catalog = @import("../catalog/catalog.zig");
const space = @import("../space/space.zig");
const cli = @import("../cli/cli.zig");

pub const camera = @import("camera.zig");
pub const command = @import("command.zig");
pub const floor_scene = @import("floor_scene.zig");
pub const png = @import("png.zig");

pub const Camera = camera.Camera;
pub const Command = command.Command;
pub const Scene = command.Scene;
pub const Vec3 = camera.Vec3;

/// Script frames step the camera by this, so a script's frames are the
/// same every run.
pub const frame_dt = 1.0 / 60.0;

/// The radius before the player sets one, as `fac nodes --near` uses.
pub const default_radius_cm = 300 * map_point.cm_per_meter;

/// `settle` gives up after this many frames.
const max_settle_frames = 600;

pub const Floor = struct {
    /// `layout floor` and the words after it, as run.
    args: []const []const u8,
    answer: floor_scene.Answer,
};

pub const View = struct {
    gpa: Allocator,
    io: std.Io,
    data: *const catalog.Dataset,
    /// Where the state log is found, as for `fac`.
    dir: std.Io.Dir,
    /// `--state`, when given.
    state_path: ?[]const u8,
    width: u32 = 1280,
    height: u32 = 720,
    scene: Scene = .map,
    camera: Camera,
    /// The factory's origin on the map, in whole centimeters.
    origin: ?map_point.MapPoint = null,
    radius_cm: u32 = default_radius_cm,
    /// By node in `data.map.nodes`: within the radius of the origin.
    in_reach: []bool,
    floor: ?Floor = null,
    /// What the last command said, for the HUD and `dump`.
    message: []const u8 = "",
    /// Frames drawn since the start.
    frames: u64 = 0,
    /// Holds the floor and messages; reset with each scene.
    scene_arena: std.heap.ArenaAllocator,

    /// Starts on the map, at the state's origin and radius when it sets
    /// them, else framing the whole map.
    pub fn init(gpa: Allocator, io: std.Io, data: *const catalog.Dataset, dir: std.Io.Dir, state_path: ?[]const u8) !View {
        var v: View = .{
            .gpa = gpa,
            .io = io,
            .data = data,
            .dir = dir,
            .state_path = state_path,
            .camera = .init(.{ .target = .{ 0, 0, 0 }, .yaw = 0, .pitch = camera.max_pitch, .distance = 1000 }),
            .in_reach = try gpa.alloc(bool, data.map.nodes.len),
            .scene_arena = .init(gpa),
        };
        errdefer v.deinit();
        @memset(v.in_reach, false);
        try v.loadState();
        v.fit();
        v.camera.snap();
        return v;
    }

    /// One frame passes: the camera eases by `dt` seconds.
    pub fn stepFrame(v: *View, dt: f64) void {
        v.camera.step(dt);
        v.frames += 1;
    }

    pub fn deinit(v: *View) void {
        v.gpa.free(v.in_reach);
        v.scene_arena.deinit();
    }

    /// Reads the origin and radius from `fac state show --json`.
    fn loadState(v: *View) !void {
        var arena: std.heap.ArenaAllocator = .init(v.gpa);
        defer arena.deinit();
        const result = try v.runFac(arena.allocator(), &.{ "state", "show" });
        if (result.code != cli.exit_ok) {
            v.message = try v.keep(firstLine(result.stderr));
            return;
        }
        const Shown = struct {
            origin: ?struct { x: i32, y: i32 } = null,
            radius_m_fraction: ?[]const u8 = null,
        };
        const shown = std.json.parseFromSliceLeaky(Shown, arena.allocator(), result.stdout, .{ .ignore_unknown_fields = true }) catch {
            v.message = "fac state show gave JSON the view cannot read";
            return;
        };
        if (shown.origin) |o| v.origin = .{ .x = o.x, .y = o.y };
        // A radius the view cannot read keeps the default; the origin
        // still lights its nodes.
        if (shown.radius_m_fraction) |text| radius: {
            const meters = Rational.parseExact(text) catch break :radius;
            const cm = meters.mul(.int(map_point.cm_per_meter)) catch break :radius;
            v.radius_cm = std.math.cast(u32, cm.round()) orelse break :radius;
        }
        v.updateReach();
    }

    const Result = struct { code: u8, stdout: []const u8, stderr: []const u8 };

    /// Runs one fac command in process, with `--json` and `--state`.
    fn runFac(v: *View, arena: Allocator, words: []const []const u8) !Result {
        var args: std.ArrayList([:0]const u8) = .empty;
        for (words) |word| try args.append(arena, try arena.dupeSentinel(u8, word, 0));
        try args.append(arena, "--json");
        if (v.state_path) |path| {
            try args.append(arena, "--state");
            try args.append(arena, try arena.dupeSentinel(u8, path, 0));
        }
        var stdout: Writer.Allocating = .init(arena);
        var stderr: Writer.Allocating = .init(arena);
        const code = try cli.run(.{
            .arena = arena,
            .stdout = &stdout.writer,
            .stderr = &stderr.writer,
            .data = v.data,
            .io = v.io,
            .dir = v.dir,
        }, args.items);
        return .{ .code = code, .stdout = stdout.written(), .stderr = stderr.written() };
    }

    fn keep(v: *View, text: []const u8) Allocator.Error![]const u8 {
        return v.scene_arena.allocator().dupe(u8, text);
    }

    fn updateReach(v: *View) void {
        const o = v.origin orelse {
            @memset(v.in_reach, false);
            return;
        };
        const center: catalog.Position = .{ .x = o.x, .y = o.y, .z = 0 };
        for (v.in_reach, v.data.map.nodes) |*reach, node| reach.* = node.position.within(center, v.radius_cm);
    }

    /// What a command asks of the frames around it.
    pub const Effect = union(enum) {
        none,
        wait: u32,
        settle,
        /// Write the next frame here.
        shot: []const u8,
        quit,
    };

    /// Does one command. `dump` writes to `out`. A command that fails, such
    /// as `save` with no origin, says why in `message` and changes nothing.
    pub fn apply(v: *View, c: Command, out: *Writer) !Effect {
        switch (c) {
            .size => |s| {
                v.width = s.width;
                v.height = s.height;
            },
            .scene => |s| try v.setScene(s.kind, s.args),
            .camera_top => {
                v.camera.goal.yaw = 0;
                v.camera.goal.pitch = camera.max_pitch;
            },
            .camera_fit => v.fit(),
            .camera_orbit => |o| {
                v.camera.goal.yaw = o.yaw;
                v.camera.goal.pitch = std.math.clamp(o.pitch, camera.min_pitch, camera.max_pitch);
            },
            .camera_dist => |d| {
                const range = v.zoomRange();
                v.camera.goal.distance = std.math.clamp(d, range[0], range[1]);
            },
            .camera_look => |p| v.camera.goal.target = switch (v.scene) {
                .map => camera.toRender(p.x, p.y, 0),
                .floor => .{ @floatFromInt(p.x), -@as(f64, @floatFromInt(p.y)), 0 },
            },
            .drag => |d| v.camera.orbit(-d.dx * 0.25, d.dy * 0.25),
            .pan => |d| v.camera.pan(d.dx, d.dy, @floatFromInt(v.height)),
            .scroll => |ticks| {
                const range = v.zoomRange();
                v.camera.zoom(std.math.pow(f64, 0.85, ticks), range[0], range[1]);
            },
            .click => |p| try v.click(p.x, p.y),
            .radius => |cm| {
                v.radius_cm = cm;
                v.updateReach();
            },
            .save => try v.save(),
            .settle => return .settle,
            .wait => |n| return .{ .wait = n },
            .shot => |path| return .{ .shot = path },
            .dump => {
                try v.dump(out);
                try out.writeByte('\n');
                try out.flush();
            },
            .quit => return .quit,
        }
        return .none;
    }

    fn setScene(v: *View, kind: Scene, args: []const []const u8) !void {
        _ = v.scene_arena.reset(.retain_capacity);
        v.message = "";
        v.floor = null;
        v.scene = kind;
        if (kind == .floor) {
            const a = v.scene_arena.allocator();
            var words: std.ArrayList([]const u8) = .empty;
            try words.appendSlice(a, &.{ "layout", "floor" });
            for (args) |arg| try words.append(a, try a.dupe(u8, arg));
            const result = try v.runFac(a, words.items);
            const answer = floor_scene.decode(a, result.code, result.stdout, result.stderr) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Malformed => {
                    v.message = "fac layout floor gave JSON the view cannot read";
                    return;
                },
            };
            v.floor = .{ .args = words.items, .answer = answer };
            if (answer == .failure) v.message = answer.failure.message;
        }
        v.fit();
    }

    /// Frames the whole scene from above, north up.
    fn fit(v: *View) void {
        const box = v.sceneBounds();
        const center: Vec3 = .{ (box[0][0] + box[1][0]) / 2, (box[0][1] + box[1][1]) / 2, 0 };
        const w = box[1][0] - box[0][0];
        const h = box[1][1] - box[0][1];
        const aspect = @as(f64, @floatFromInt(v.width)) / @as(f64, @floatFromInt(v.height));
        const half = @max(h / 2, w / 2 / aspect) * 1.3;
        v.camera.goal = .{
            .target = center,
            .yaw = 0,
            .pitch = if (v.scene == .floor) 55 else camera.max_pitch,
            .distance = @max(half / @tan(camera.radians(v.camera.fov_y) / 2), 10),
        };
        if (v.scene == .map) {
            if (v.origin) |o| {
                v.camera.goal.target = camera.toRender(o.x, o.y, 0);
                v.camera.goal.distance = @max(@as(f64, @floatFromInt(v.radius_cm)) / 100 * 3, 200);
            }
        }
    }

    /// The scene's corners in the drawing frame: lowest, then highest.
    fn sceneBounds(v: *View) [2]Vec3 {
        switch (v.scene) {
            .map => {
                var lo: Vec3 = .{ std.math.inf(f64), std.math.inf(f64), 0 };
                var hi: Vec3 = .{ -std.math.inf(f64), -std.math.inf(f64), 0 };
                for (v.data.map.nodes) |node| {
                    const p = camera.toRender(node.position.x, node.position.y, 0);
                    for (0..2) |i| {
                        lo[i] = @min(lo[i], p[i]);
                        hi[i] = @max(hi[i], p[i]);
                    }
                }
                if (lo[0] > hi[0]) return .{ .{ -100, -100, 0 }, .{ 100, 100, 0 } };
                return .{ lo, hi };
            },
            .floor => {
                const f = v.laidFloor() orelse return .{ .{ 0, -50, 0 }, .{ 50, 0, 0 } };
                const w: f64 = @floatFromInt(f.width * f.cell_m);
                const h: f64 = @floatFromInt(f.height * f.cell_m);
                return .{ .{ 0, -h, 0 }, .{ w, 0, 0 } };
            },
        }
    }

    fn zoomRange(v: View) [2]f64 {
        return switch (v.scene) {
            .map => .{ 20, 15_000 },
            .floor => .{ 5, 3_000 },
        };
    }

    /// The floor fac laid out, when it laid one out.
    pub fn laidFloor(v: View) ?floor_scene.Floor {
        const f = v.floor orelse return null;
        return switch (f.answer) {
            .floor => |laid| laid,
            .failure => null,
        };
    }

    /// On the map, a click sets the factory's origin where the pixel meets
    /// the ground at the camera's height.
    fn click(v: *View, px: f64, py: f64) !void {
        if (v.scene != .map) return;
        const hit = v.camera.pick(px, py, @floatFromInt(v.width), @floatFromInt(v.height), v.camera.goal.target[2]) orelse {
            v.message = "that pixel does not meet the ground";
            return;
        };
        const cm = camera.fromRender(hit) orelse {
            v.message = "that point is off the map";
            return;
        };
        v.origin = .{ .x = cm[0], .y = cm[1] };
        v.updateReach();
        v.message = "";
    }

    /// Appends the origin and radius to the state log, through
    /// `fac state origin` and `fac state radius`.
    fn save(v: *View) !void {
        const o = v.origin orelse {
            v.message = "nothing to save: click the map to set an origin first";
            return;
        };
        var arena: std.heap.ArenaAllocator = .init(v.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var said: std.ArrayList(u8) = .empty;
        const point = try a.print("{f}", .{o});
        const meters = try a.print("{f}", .{try map_point.cmToMeters(v.radius_cm)});
        for ([_][2][]const u8{ .{ "origin", point }, .{ "radius", meters } }) |event| {
            const result = try v.runFac(a, &.{ "state", event[0], event[1] });
            const text = if (result.code == cli.exit_ok) try loggedOf(a, result.stdout) else messageOf(a, result.stderr);
            if (said.items.len > 0) try said.appendSlice(a, "; ");
            try said.appendSlice(a, text);
        }
        v.message = try v.keep(said.items);
    }

    /// Writes what the view shows as one JSON object.
    pub fn dump(v: *View, out: *Writer) !void {
        var arena: std.heap.ArenaAllocator = .init(v.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const target = v.camera.now.target;
        const Reach = struct { id: []const u8, resource: []const u8, purity: catalog.Purity, distance_m: f64 };
        var reach: std.ArrayList(Reach) = .empty;
        if (v.origin) |o| {
            const center: catalog.Position = .{ .x = o.x, .y = o.y, .z = 0 };
            for (v.data.map.nodes, v.in_reach) |node, in| {
                if (!in) continue;
                const d2: f64 = @floatFromInt(node.position.horizontalDistanceSquared(center));
                try reach.append(a, .{ .id = node.id, .resource = v.data.items[node.resource].name, .purity = node.purity, .distance_m = @round(@sqrt(d2)) / 100 });
            }
        }
        const FloorDump = struct {
            command: []const u8,
            @"error": ?[]const u8 = null,
            fits: ?bool = null,
            width_m: ?i64 = null,
            height_m: ?i64 = null,
            blocks: []const struct { label: []const u8, machine: []const u8, machines: u64, placed: usize } = &.{},
            inputs: []const Flow = &.{},
            outputs: []const Flow = &.{},
            belts: usize = 0,
            boxes: []const BoxDump = &.{},

            const Flow = struct { item: []const u8, per_minute: f64, surplus: bool = false, passed_per_minute: f64 = 0 };
            const BoxDump = struct { block: []const u8, min_m: [3]f64, max_m: [3]f64 };
        };
        var floor_dump: ?FloorDump = null;
        if (v.floor) |f| {
            var d: FloorDump = .{ .command = try std.mem.join(a, " ", f.args) };
            switch (f.answer) {
                .failure => |failure| d.@"error" = failure.message,
                .floor => |laid| {
                    d.fits = laid.fits;
                    d.width_m = laid.width * laid.cell_m;
                    d.height_m = laid.height * laid.cell_m;
                    d.belts = laid.belts.len;
                    const blocks = try a.alloc(@typeInfo(@TypeOf(d.blocks)).pointer.child, laid.blocks.len);
                    for (blocks, laid.blocks) |*row, b| row.* = .{ .label = b.label, .machine = b.machine.name, .machines = b.machines, .placed = b.placements.len };
                    d.blocks = blocks;
                    d.inputs = try flows(FloorDump.Flow, a, laid.inputs);
                    d.outputs = try flows(FloorDump.Flow, a, laid.outputs);
                    var boxes: std.ArrayList(FloorDump.BoxDump) = .empty;
                    for (try v.machineBoxes(a)) |box| try boxes.append(a, .{
                        .block = laid.blocks[box.block].label,
                        .min_m = cmToMeters3(box.box.min),
                        .max_m = cmToMeters3(box.box.max),
                    });
                    d.boxes = boxes.items;
                },
            }
            floor_dump = d;
        }
        try std.json.Stringify.value(.{
            .scene = v.scene,
            .frame = v.frames,
            .width = v.width,
            .height = v.height,
            .camera = .{
                // In the game's frame: meters, x east, y south.
                .target_m = [3]f64{ target[0], -target[1], target[2] },
                .yaw = v.camera.now.yaw,
                .pitch = v.camera.now.pitch,
                .distance_m = v.camera.now.distance,
                .settled = v.camera.settled(),
            },
            .origin = if (v.origin) |o| try a.print("{f}", .{o}) else null,
            .radius_m = @as(f64, @floatFromInt(v.radius_cm)) / 100,
            .in_reach = reach.items,
            .floor = floor_dump,
            .message = v.message,
        }, .{}, out);
    }

    pub const MachineBox = struct {
        /// Into the floor's blocks.
        block: usize,
        machine: []const u8,
        /// In whole centimeters, the floor's frame: x east and y south of
        /// its north-west corner, z up.
        box: space.Box,
    };

    /// Each machine on the floor as fac placed it, as a box from its size;
    /// a machine fac has no size for is left out.
    pub fn machineBoxes(v: View, arena: Allocator) Allocator.Error![]const MachineBox {
        const f = v.laidFloor() orelse return &.{};
        var boxes: std.ArrayList(MachineBox) = .empty;
        for (f.blocks, 0..) |block, index| {
            const footprint = space.Footprint.ofKey(block.machine.key) orelse continue;
            for (block.placements) |p| {
                const placement: space.Placement = .{
                    .machine = 0, // the box needs only the footprint
                    .at = .{ .x = @intFromFloat(@round(p.x_m * 100)), .y = @intFromFloat(@round(p.y_m * 100)), .z = 0 },
                    .yaw = @fromBackingInt(@intCast(@as(u2, @truncate(p.yaw_degrees / 90)))),
                };
                try boxes.append(arena, .{ .block = index, .machine = block.machine.name, .box = .of(footprint, placement) });
            }
        }
        return boxes.items;
    }

    /// The lines the HUD shows, top to bottom.
    pub fn hud(v: *View, arena: Allocator) ![]const []const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        switch (v.scene) {
            .map => {
                var count: usize = 0;
                for (v.in_reach) |in| count += @intFromBool(in);
                try lines.append(arena, try arena.print("Map: {d} nodes and well satellites.", .{v.data.map.nodes.len}));
                if (v.origin) |o| {
                    try lines.append(arena, try arena.print("Origin {f}, radius {f} m: {d} in reach.", .{ o, try map_point.cmToMeters(v.radius_cm), count }));
                    for (try v.reachByResource(arena)) |line| try lines.append(arena, line);
                } else {
                    try lines.append(arena, try arena.print("No origin yet: click the map. Radius {f} m.", .{try map_point.cmToMeters(v.radius_cm)}));
                }
                try lines.append(arena, "Left drag orbit, right drag pan, wheel zoom, click origin, [ ] radius, S save, F fit, T top, F12 shot.");
            },
            .floor => {
                if (v.floor) |f| try lines.append(arena, try arena.print("fac {s}", .{try std.mem.join(arena, " ", f.args)}));
                if (v.laidFloor()) |laid| {
                    try lines.append(arena, try arena.print("{d} x {d} m, {d} foundations, {d} blocks, {d} belts, {d} crossings{s}.", .{
                        laid.width * laid.cell_m, laid.height * laid.cell_m, laid.foundations, laid.blocks.len, laid.belts.len, laid.crossings, if (laid.fits) "" else ", does not fit",
                    }));
                    try lines.append(arena, try arena.print("In ({s}): {s}", .{ laid.in, try flowText(arena, laid.inputs) }));
                    try lines.append(arena, try arena.print("Out ({s}): {s}", .{ laid.out, try flowText(arena, laid.outputs) }));
                }
                try lines.append(arena, "Left drag orbit, right drag pan, wheel zoom, F fit, T top, F12 shot.");
            },
        }
        if (v.message.len > 0) try lines.append(arena, v.message);
        return lines.items;
    }

    fn reachByResource(v: *View, arena: Allocator) ![]const []const u8 {
        const counts = try arena.alloc([3]u32, v.data.items.len);
        @memset(counts, .{ 0, 0, 0 });
        for (v.data.map.nodes, v.in_reach) |node, in| {
            if (in) counts[node.resource][@backingInt(node.purity)] += 1;
        }
        var lines: std.ArrayList([]const u8) = .empty;
        for (counts, 0..) |c, item| {
            if (c[0] + c[1] + c[2] == 0) continue;
            try lines.append(arena, try arena.print("  {s}: {d} impure, {d} normal, {d} pure", .{ v.data.items[item].name, c[0], c[1], c[2] }));
        }
        return lines.items;
    }

    /// A label to draw at a point in the drawing frame.
    pub const Label = struct { at: Vec3, text: []const u8 };

    /// What to write beside things in the scene.
    pub fn labels(v: *View, arena: Allocator) ![]const Label {
        var out: std.ArrayList(Label) = .empty;
        switch (v.scene) {
            .map => if (v.origin) |o| try out.append(arena, .{ .at = camera.toRender(o.x, o.y, 0), .text = try arena.print("origin {f}", .{o}) }),
            .floor => if (v.laidFloor()) |f| {
                const cell: f64 = @floatFromInt(f.cell_m);
                for (f.blocks) |b| {
                    const x = (@as(f64, @floatFromInt(b.at.x)) + @as(f64, @floatFromInt(b.at.width)) / 2) * cell;
                    const y = (@as(f64, @floatFromInt(b.at.y)) + @as(f64, @floatFromInt(b.at.height)) / 2) * cell;
                    try out.append(arena, .{ .at = .{ x, -y, 12 }, .text = try arena.print("{s} {d} x {s} {s}%", .{ b.label, b.machines, b.machine.name, exact(arena, b.clock_percent_fraction) }) });
                }
                for ([_][]const floor_scene.Terminal{ f.inputs, f.outputs }, 0..) |list, side| {
                    for (list) |t| {
                        const at = t.at orelse continue;
                        try out.append(arena, .{
                            .at = .{ (@as(f64, @floatFromInt(at.x)) + 0.5) * cell, -(@as(f64, @floatFromInt(at.y)) + 0.5) * cell, 2 },
                            .text = try arena.print("{s} {s} {s}{s}", .{ if (side == 0) "in" else "out", exact(arena, t.per_minute_fraction), t.item.name, if (t.passed_per_minute > 0) " (pass)" else if (t.surplus) " (surplus)" else "" }),
                        });
                    }
                }
            },
        }
        return out.items;
    }
};

fn flows(comptime Flow: type, arena: Allocator, terminals: []const floor_scene.Terminal) Allocator.Error![]const Flow {
    const rows = try arena.alloc(Flow, terminals.len);
    for (rows, terminals) |*row, t| row.* = .{ .item = t.item.name, .per_minute = t.per_minute, .surplus = t.surplus, .passed_per_minute = t.passed_per_minute };
    return rows;
}

fn flowText(arena: Allocator, terminals: []const floor_scene.Terminal) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (terminals, 0..) |t, i| {
        if (i > 0) try text.appendSlice(arena, ", ");
        try text.appendSlice(arena, try arena.print("{s} {s}", .{ exact(arena, t.per_minute_fraction), t.item.name }));
        if (t.passed_per_minute > 0) try text.appendSlice(arena, " (pass)") else if (t.surplus) try text.appendSlice(arena, " (surplus)");
    }
    return text.items;
}

/// An exact fraction from fac's JSON as fac prints it: 6 decimals at most.
fn exact(arena: Allocator, fraction: []const u8) []const u8 {
    const r = Rational.parseExact(fraction) catch return fraction;
    return arena.print("{f}", .{r}) catch fraction;
}

fn cmToMeters3(v: space.Vec3) [3]f64 {
    return .{ @as(f64, @floatFromInt(v.x)) / 100, @as(f64, @floatFromInt(v.y)) / 100, @as(f64, @floatFromInt(v.z)) / 100 };
}

fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, text, '\n') orelse text.len;
    return text[0..end];
}

/// What a state command did, from its JSON: `logged origin 1 / 2`, or
/// `unchanged` when the state already said so and fac logged nothing.
fn loggedOf(arena: Allocator, json: []const u8) Allocator.Error![]const u8 {
    const Logged = struct { logged: bool = false, event: ?[]const u8 = null };
    const said = std.json.parseFromSliceLeaky(Logged, arena, json, .{ .ignore_unknown_fields = true }) catch return firstLine(json);
    const event = said.event orelse return if (said.logged) "logged" else "unchanged";
    return arena.print("{s} {s}", .{ if (said.logged) "logged" else "unchanged:", event });
}

/// What fac said in a failure.
fn messageOf(arena: Allocator, json: []const u8) []const u8 {
    const Said = struct { message: ?[]const u8 = null };
    const said = std.json.parseFromSliceLeaky(Said, arena, json, .{ .ignore_unknown_fields = true }) catch return firstLine(json);
    return said.message orelse firstLine(json);
}

/// A steady color for a key, such as an item's: the same every run.
pub fn colorOf(key: []const u8) [3]f32 {
    const named = [_]struct { []const u8, [3]f32 }{
        .{ "Desc_OreIron_C", .{ 0.80, 0.42, 0.32 } },
        .{ "Desc_OreCopper_C", .{ 0.95, 0.55, 0.20 } },
        .{ "Desc_Stone_C", .{ 0.78, 0.74, 0.62 } },
        .{ "Desc_Coal_C", .{ 0.35, 0.35, 0.38 } },
        .{ "Desc_OreGold_C", .{ 0.95, 0.82, 0.25 } },
        .{ "Desc_RawQuartz_C", .{ 0.90, 0.55, 0.85 } },
        .{ "Desc_Sulfur_C", .{ 0.90, 0.92, 0.30 } },
        .{ "Desc_OreBauxite_C", .{ 0.70, 0.30, 0.20 } },
        .{ "Desc_OreUranium_C", .{ 0.40, 0.95, 0.35 } },
        .{ "Desc_SAM_C", .{ 0.60, 0.30, 0.95 } },
        .{ "Desc_LiquidOil_C", .{ 0.25, 0.20, 0.30 } },
        .{ "Desc_Water_C", .{ 0.30, 0.60, 0.95 } },
        .{ "Desc_NitrogenGas_C", .{ 0.70, 0.85, 0.95 } },
    };
    for (named) |entry| {
        if (std.mem.eql(u8, entry[0], key)) return entry[1];
    }
    const h = std.hash.Fnv1a_32.hash(key);
    const hue: f32 = @as(f32, @floatFromInt(h % 360)) / 60;
    const x = 1 - @abs(@mod(hue, 2) - 1);
    const rgb: [3]f32 = switch (@as(u32, @intFromFloat(hue))) {
        0 => .{ 1, x, 0 },
        1 => .{ x, 1, 0 },
        2 => .{ 0, 1, x },
        3 => .{ 0, x, 1 },
        4 => .{ x, 0, 1 },
        else => .{ 1, 0, x },
    };
    return .{ 0.35 + rgb[0] * 0.55, 0.35 + rgb[1] * 0.55, 0.35 + rgb[2] * 0.55 };
}

/// Runs a script's lines, a few at a time, frame by frame: each `tick`
/// runs lines until one needs frames to pass (`wait`, `settle`, `shot`), so
/// a window and a test drive a script the same way.
pub const Runner = struct {
    lines: []const []const u8,
    next: usize = 0,
    wait: u32 = 0,
    settle_left: u32 = 0,
    /// The line that failed, counted from 1, when `tick` returns an error.
    failed_line: usize = 0,
    /// Whether a command ran: `size` opens the window, so it comes first
    /// or not at all.
    ran: bool = false,

    pub const Step = union(enum) {
        /// Draw the frame; nothing else.
        draw,
        /// Draw the frame, then write it here.
        shot: []const u8,
        /// The script is done; the view stays open for a person.
        done,
        quit,
    };

    pub fn done(r: Runner) bool {
        return r.next >= r.lines.len and r.wait == 0 and r.settle_left == 0;
    }

    /// Call once a frame, after the camera stepped. `arena` holds the
    /// commands parsed this frame and must live until the frame is drawn.
    pub fn tick(r: *Runner, v: *View, arena: Allocator, out: *Writer) !Step {
        if (r.wait > 0) {
            r.wait -= 1;
            return .draw;
        }
        if (r.settle_left > 0) {
            r.settle_left -= 1;
            if (!v.camera.settled() and r.settle_left > 0) return .draw;
            // Settled is within a hair; settling ends exactly on the goal.
            v.camera.snap();
            r.settle_left = 0;
        }
        while (r.next < r.lines.len) {
            const line = r.lines[r.next];
            r.next += 1;
            const c = command.parse(arena, line) catch |err| switch (err) {
                error.Empty => continue,
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    r.failed_line = r.next;
                    return err;
                },
            };
            if (c == .size and r.ran) {
                r.failed_line = r.next;
                return error.SizeNotFirst;
            }
            r.ran = true;
            switch (try v.apply(c, out)) {
                .none => {},
                .wait => |n| if (n > 0) {
                    r.wait = n - 1;
                    return .draw;
                },
                .settle => if (!v.camera.settled()) {
                    r.settle_left = max_settle_frames;
                    return .draw;
                } else v.camera.snap(),
                .shot => |path| return .{ .shot = path },
                .quit => return .quit,
            }
        }
        return .done;
    }
};

test {
    _ = camera;
    _ = command;
    _ = floor_scene;
}
