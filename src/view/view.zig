//! What a session shows, with no window or GPU: the scene, the camera, the
//! factory's origin and radius, a floor, and what each view `Command` does
//! to them. fac-view's window (`view/`) only draws what this holds, so
//! everything here runs in `zig build test`. A session (`src/session/`)
//! holds a View and adds the design and the REPL.
//!
//! What the view asks of fac follows one rule: facts from the dataset
//! (nodes, positions, purities, machine sizes), answers from the CLI
//! (`fac.cli.run` with `--json`, through `Fac`: the state, floors,
//! saving), so the view shows exactly what an agent reads, and goal
//! parsing, limits, and failures have one code path.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Rational = @import("../core/rational.zig").Rational;
pub const map_point = @import("../core/map_point.zig");
const catalog = @import("../catalog/catalog.zig");
const space = @import("../space/space.zig");

/// The CLI's exit codes, as `cli` names them.
pub const exit_ok: u8 = 0;

/// How the view runs a fac command: `fac.cli.inProcess` gives one that runs
/// fac in this process. The view never imports the CLI, so the CLI can
/// open sessions (Q4.1).
pub const Fac = struct {
    context: *const anyopaque,
    runFn: *const fn (context: *const anyopaque, arena: Allocator, args: []const [:0]const u8, stdout: *Writer, stderr: *Writer) Error!u8,

    pub const Error = Allocator.Error || Writer.Error || error{FacFailed};

    pub fn run(fac: Fac, arena: Allocator, args: []const [:0]const u8, stdout: *Writer, stderr: *Writer) Error!u8 {
        return fac.runFn(fac.context, arena, args, stdout, stderr);
    }
};

pub const camera = @import("camera.zig");
pub const command = @import("command.zig");
pub const floor_scene = @import("floor_scene.zig");
pub const ghost = @import("ghost.zig");
pub const draw = @import("draw.zig");
pub const chaos = @import("chaos.zig");
pub const png = @import("png.zig");
pub const ground = @import("ground.zig");
pub const scout_scene = @import("scout_scene.zig");
pub const world_scene = @import("world_scene.zig");
pub const rail = @import("rail.zig");
pub const network = @import("network.zig");
pub const traffic = @import("traffic.zig");
const Rational_ = @import("../core/rational.zig").Rational;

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
    data: *const catalog.Dataset,
    fac: Fac,
    /// `--state`, when given.
    state_path: ?[]const u8,
    width: u32 = 1280,
    height: u32 = 720,
    /// Pixels to a point of the window's overlay, where its buttons and
    /// text draw: 2 on a Retina display, more in a large window.
    ui: f64 = 1,
    /// Whether the window's HUD panel shows all its lines (H), or only
    /// the few `hudBrief` keeps, so it leaves the scene clear.
    hud_open: bool = false,
    scene: Scene = .map,
    camera: Camera,
    /// The factory's origin on the map, in whole centimeters.
    origin: ?map_point.MapPoint = null,
    /// The origin the state log sets, as last read: `origin` can hold one
    /// typed or clicked since, or a design's place.
    state_origin: ?map_point.MapPoint = null,
    radius_cm: u32 = default_radius_cm,
    /// By node in `data.map.nodes`: within the radius of the origin.
    in_reach: []bool,
    floor: ?Floor = null,
    /// On a floor: the block or terminal a click picked.
    selected: ?Selection = null,
    /// What the last command said, for the HUD and `dump`.
    message: []const u8 = "",
    /// Frames drawn since the start.
    frames: u64 = 0,
    /// Holds the floor and messages; reset with each scene.
    scene_arena: std.heap.ArenaAllocator,
    /// A design's factory as a black box on the map, when it has a goal and
    /// a place; a session lays it out (`layFactory`).
    factory: ?ghost.Ghost = null,
    /// Why there is no factory on the map, or what its plan could not say.
    factory_note: []const u8 = "",
    /// Holds the factory; reset each time it is laid out.
    factory_arena: std.heap.ArenaAllocator,
    /// The last scout, as fac searched, and how much of it has shown.
    scout: ?scout_scene.Scout = null,
    /// Holds the scout; reset with each one.
    scout_arena: std.heap.ArenaAllocator,
    /// Every factory in the state, built or committed, as `fac world` lays
    /// it out; null until read, or when fac could not.
    world: ?world_scene.World = null,
    /// The world's floors, stations, and lines laid over the ground, from
    /// `world` and the ground as the map stands now; null until `rails`
    /// lays them, and again when either changes.
    laid_rails: ?network.Network = null,
    /// Why there is no world, when fac could not give one.
    world_note: []const u8 = "",
    /// Holds the world; reset each time the state is read.
    world_arena: std.heap.ArenaAllocator,
    /// The operator's lines and what each car does at each stop, in the
    /// order drawn: kept across reads of the world, until `line clear`;
    /// in a session, read from the state with the world (`fac state rail`).
    chosen: std.ArrayList(Choice) = .empty,
    choice_arena: std.heap.ArenaAllocator,
    /// Whether the lines come from the state with each read of the world:
    /// a session logs every change to them.
    rails_from_state: bool = false,
    /// The numbers of the lines changed since a session last logged them.
    rails_changed: std.ArrayList(u32) = .empty,
    /// Whether a left drag on the map draws lines (`lines on`).
    lines_tool: bool = false,
    /// The line the last drag drew, extended, or bent: the next drag from
    /// its last stop extends it, and its buttons show.
    line_selected: ?u32 = null,
    /// The planned factories a session holds that are not the one selected
    /// (that one is `factory`): each laid out by the session, drawn faint.
    planned: []const Planned = &.{},
    /// The number of the planned factory `factory` shows, when a session
    /// has one selected.
    selected_planned: ?usize = null,
    /// The number of the world's factory picked on the map, by a click on
    /// its box, its chip, or `factory <n>`: `enter` goes into it.
    picked: ?u32 = null,
    /// The number of the world's factory whose floor the floor scene
    /// shows, after `enter`; null for a floor laid out by `scene floor`.
    inside: ?u32 = null,
    /// How fac lays the world's floors out (`fac world --pack`).
    floors: command.Placer = .columns,
    /// The map's ground, when the window has a terrain to draw: the map
    /// stands its factories, nodes, and origin on it.
    ground: ?ground.Ground = null,
    /// Whether the map draws the terrain (`terrain on|off`).
    terrain: bool = true,
    /// What the window's HUD panel covers, in pixels from the top left, as
    /// last drawn: framing keeps what it frames clear of it. None with no
    /// window.
    covered: [2]f64 = .{ 0, 0 },
    /// The radius the state log sets, as last read: with `state_origin`,
    /// what `save` would leave as it is.
    state_radius_cm: ?u32 = null,
    /// A session's play panel: the loop's steps as buttons on the map
    /// (`playButtons`). Off in a view with no session behind it.
    play: bool = false,
    /// The selected planned factory's goals, as its design holds them,
    /// for the play panel; empty with none selected. A session sets it.
    play_goal: []const []const u8 = &.{},
    /// The selected planned factory's packing, as its design holds it;
    /// null with none, or none selected. A session sets it.
    play_pack: ?command.Placer = null,
    /// The highest milestone tier and the fastest belt the state logs, as
    /// last read; null when it logs none, and nothing limits fac's plans.
    state_tier: ?u8 = null,
    state_belt: ?u8 = null,
    /// What the state frees of built factories for other factories' plans
    /// (`fac state free`), as last read: each freed item at its factory's
    /// place, as `freedKey` hashes it. Past `freed_max` rows a factory's
    /// share button may show again; fac then says all of it is freed.
    freed: [freed_max]u64 = undefined,
    freed_len: usize = 0,
    /// The goal picker shows, with the words typed to narrow it.
    picker_open: bool = false,
    picker_buf: [picker_max]u8 = undefined,
    picker_len: usize = 0,
    /// The guided run shows in the play panel's place: one question at a
    /// time, from a goal to a factory built in game (`guide`).
    guide: bool = false,
    /// The guide's spot is taken (`guide here`): it shows the plan.
    guide_here: bool = false,
    /// The scout's rank of the spot the guide shows, from 1; 0 for none.
    guide_rank: usize = 0,
    /// The factory the guide last saw marked built: it says so, and asks
    /// what to make next.
    guide_built: ?u32 = null,

    /// The most signs typed into the goal picker.
    pub const picker_max = 40;

    /// The most freed items the view keeps track of.
    pub const freed_max = 64;

    /// An item freed at a place, as `freed` keeps it.
    pub fn freedKey(at: ?map_point.MapPoint, item_key: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        if (at) |p| {
            h.update(std.mem.asBytes(&p.x));
            h.update(std.mem.asBytes(&p.y));
        }
        h.update(item_key);
        return h.final();
    }

    /// A planned factory as the play panel names it: the world numbers
    /// factories once they are committed, so a planned one is new, and
    /// its planned number tells it from the others planned.
    fn newName(v: *const View, arena: Allocator, n: usize) Allocator.Error![]const u8 {
        if (v.planned.len == 0) return "new factory";
        return std.fmt.allocPrint(arena, "new factory (planned {d})", .{n});
    }

    /// Whether everything a built factory makes is freed for others' plans.
    pub fn shared(v: *const View, f: world_scene.Factory) bool {
        if (f.goal_words.len == 0) return false;
        var k: usize = 0;
        while (k + 1 < f.goal_words.len) : (k += 2) {
            const key = freedKey(f.at, f.goal_words[k]);
            if (std.mem.findScalar(u64, v.freed[0..v.freed_len], key) == null) return false;
        }
        return true;
    }

    /// The built factory the play panel offers to share: the latest built
    /// one whose output nothing takes yet and that is not freed already.
    pub fn shareable(v: *const View) ?world_scene.Factory {
        const world = v.world orelse return null;
        var k = world.factories.len;
        while (k > 0) {
            k -= 1;
            const f = world.factories[k];
            if (f.status != .built or f.over.len == 0 or v.shared(f)) continue;
            return f;
        }
        return null;
    }

    /// A planned factory not selected, as the map shows it.
    pub const Planned = struct {
        /// Its number in the session, from 1: `select <number>`.
        number: usize,
        /// Its goals, as typed.
        goals: []const u8,
        ghost: ?ghost.Ghost,
    };

    /// Starts on the map, at the state's origin and radius when it sets
    /// them, else framing the whole map.
    pub fn init(gpa: Allocator, data: *const catalog.Dataset, fac: Fac, state_path: ?[]const u8) !View {
        var v: View = .{
            .gpa = gpa,
            .data = data,
            .fac = fac,
            .state_path = state_path,
            .camera = .init(.{ .target = .{ 0, 0, 0 }, .yaw = 0, .pitch = camera.max_pitch, .distance = 1000 }),
            .in_reach = try gpa.alloc(bool, data.map.nodes.len),
            .scene_arena = .init(gpa),
            .factory_arena = .init(gpa),
            .scout_arena = .init(gpa),
            .world_arena = .init(gpa),
            .choice_arena = .init(gpa),
        };
        errdefer v.deinit();
        @memset(v.in_reach, false);
        try v.loadState();
        v.fit();
        v.camera.snap();
        return v;
    }

    /// One frame passes: the camera eases by `dt` seconds, and the scout
    /// plays on.
    pub fn stepFrame(v: *View, dt: f64) void {
        v.camera.step(dt);
        if (v.scout) |*sc| sc.step(dt);
        v.frames += 1;
    }

    /// Runs `fac scout <words> --events` and plays it back from the
    /// start: null when it did, else what fac said.
    /// The last scout plays on until fac answers (`swap`).
    pub fn runScout(v: *View, words: []const []const u8, goals: []const u8) !?[]const u8 {
        var next: std.heap.ArenaAllocator = .init(v.gpa);
        errdefer next.deinit();
        const a = next.allocator();
        const result = try v.runFac(a, words);
        const why: ?[]const u8 = if (result.code != exit_ok) messageOf(a, result.stderr) else null;
        const played: ?scout_scene.Scout = if (why != null) null else scout_scene.decode(a, try a.dupe(u8, goals), result.stdout) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => null,
        };
        swap(&v.scout_arena, next);
        v.scout = played;
        if (why) |w| return w;
        if (played == null) return "fac scout gave events the view cannot read";
        return null;
    }

    /// Takes the scout off the map.
    pub fn clearScout(v: *View) void {
        _ = v.scout_arena.reset(.retain_capacity);
        v.scout = null;
    }

    pub fn deinit(v: *View) void {
        v.gpa.free(v.in_reach);
        v.scene_arena.deinit();
        v.factory_arena.deinit();
        v.scout_arena.deinit();
        v.world_arena.deinit();
        v.choice_arena.deinit();
        v.rails_changed.deinit(v.gpa);
    }

    /// Reads the origin and radius from `fac state show --json`, and the
    /// world from `fac world --json`.
    pub fn loadState(v: *View) !void {
        try v.loadWorld();
        var arena: std.heap.ArenaAllocator = .init(v.gpa);
        defer arena.deinit();
        const result = try v.runFac(arena.allocator(), &.{ "state", "show" });
        if (result.code != exit_ok) {
            v.message = try v.keep(firstLine(result.stderr));
            return;
        }
        const Shown = struct {
            origin: ?struct { x: i32, y: i32 } = null,
            radius_m_fraction: ?[]const u8 = null,
            tier: ?u8 = null,
            belt: ?u8 = null,
            freed: []const struct {
                from: []const struct { item: struct { key: []const u8 } } = &.{},
                origin: ?struct { x: i32, y: i32 } = null,
            } = &.{},
        };
        const shown = std.json.parseFromSliceLeaky(Shown, arena.allocator(), result.stdout, .{ .ignore_unknown_fields = true }) catch {
            v.message = "fac state show gave JSON the view cannot read";
            return;
        };
        v.state_origin = if (shown.origin) |o| .{ .x = o.x, .y = o.y } else null;
        if (v.state_origin) |o| v.origin = o;
        v.state_tier = shown.tier;
        v.state_belt = shown.belt;
        v.freed_len = 0;
        for (shown.freed) |row| {
            const at: ?map_point.MapPoint = if (row.origin) |o| .{ .x = o.x, .y = o.y } else null;
            for (row.from) |from| {
                if (v.freed_len == freed_max) break;
                v.freed[v.freed_len] = freedKey(at, from.item.key);
                v.freed_len += 1;
            }
        }
        // A radius the view cannot read keeps the default; the origin
        // still lights its nodes.
        if (shown.radius_m_fraction) |text| radius: {
            const meters = Rational.parseExact(text) catch break :radius;
            const cm = meters.mul(.int(map_point.cm_per_meter)) catch break :radius;
            v.radius_cm = std.math.cast(u32, cm.round()) orelse break :radius;
            v.state_radius_cm = v.radius_cm;
        }
        v.updateReach();
    }

    /// Reads every factory in the state from `fac world --json`.
    /// The world read last stays until fac answers (`swap`).
    pub fn loadWorld(v: *View) !void {
        var next: std.heap.ArenaAllocator = .init(v.gpa);
        errdefer next.deinit();
        const a = next.allocator();
        const result = try v.runFac(a, try std.mem.concat(a, []const u8, &.{ &.{"world"}, v.packWords() }));
        var world: ?world_scene.World = null;
        var note: []const u8 = "";
        if (world_scene.decode(a, v.data, result.code, result.stdout, result.stderr)) |answer| switch (answer) {
            .world => |w| world = w,
            .failure => |failure| note = failure.message,
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => note = "fac world gave JSON the view cannot read",
        }
        swap(&v.world_arena, next);
        v.world = world;
        v.laid_rails = null;
        v.world_note = note;
        try v.railsFromWorld();
        // The floor of a factory gone into lived in the world just read
        // anew: it points at the new one's, or, with the factory gone,
        // the map comes back.
        if (v.inside) |n| {
            if (v.worldFloor(n)) |laid| {
                if (v.floor) |*f| f.answer = .{ .floor = laid };
            } else {
                v.inside = null;
                v.floor = null;
                v.selected = null;
                v.scene = .map;
                v.message = "the factory gone into is no longer in the world: back on the map";
            }
        }
        if (v.picked) |n| if (v.worldFactory(n) == null) {
            v.picked = null;
        };
    }

    /// The words that lay a floor out the way the world's floors are laid
    /// (`floors <placer>`): none for columns, fac's default. Every floor
    /// the view lays, the world's and each planned factory's on the map,
    /// takes them, so a preview looks as the factory will once committed.
    /// `packWords`, unless `args` give their own `--pack`: a planned
    /// factory's packing, which its floor and commit keep.
    pub fn packWordsAfter(v: *const View, args: []const []const u8) []const []const u8 {
        for (args) |word| if (std.mem.eql(u8, word, "--pack")) return &.{};
        return v.packWords();
    }

    pub fn packWords(v: *const View) []const []const u8 {
        return switch (v.floors) {
            .columns => &.{},
            .spine => &.{ "--pack", "spine" },
            .anneal => &.{ "--pack", "anneal" },
            .spring => &.{ "--pack", "spring" },
        };
    }

    /// `factory`, `enter`, `leave` and `floors`: the world's factories,
    /// picked, gone into, left, and how fac lays their floors out.
    pub fn worldCommand(v: *View, c: Command) anyerror!void {
        switch (c) {
            .factory => |n| try v.pickFactory(n),
            .enter => |n| try v.enter(n),
            .leave => try v.leave(),
            .floors => |placer| {
                v.floors = placer;
                try v.loadWorld();
                v.message = if (v.world_note.len > 0) v.world_note else try v.keep(try std.fmt.allocPrint(v.scene_arena.allocator(), "the world's floors laid out {s}", .{switch (placer) {
                    .columns => "in columns",
                    .spine => "on a bus spine, crossing belts lifted",
                    .anneal => "packed by annealing",
                    .spring => "pulled together by springs",
                }}));
            },
            else => unreachable,
        }
    }

    /// The ground the map stands things on: none with no terrain, or with
    /// it off.
    pub fn onGround(v: View) ?ground.Ground {
        if (!v.terrain) return null;
        return v.ground;
    }

    /// The world's floors, stations, and lines over the ground the map
    /// stands on now, laid once and kept with the world; null with no world,
    /// or when memory runs out.
    pub fn rails(v: *View) ?network.Network {
        if (v.laid_rails) |n| return n;
        const w = v.world orelse return null;
        const terrain: network.Terrain = .{ .plates = v.onGround() };
        const a = v.world_arena.allocator();
        const stops = a.alloc([]const u32, v.chosen.items.len) catch return null;
        const vias = a.alloc([]const rail.Via, v.chosen.items.len) catch return null;
        for (stops, vias, v.chosen.items) |*st, *vs, c| {
            st.* = c.stops;
            const cells = a.alloc(rail.Via, c.via.items.len) catch return null;
            for (cells, c.via.items) |*cell, p| cell.* = .{ .leg = p.leg, .at = rail.Cell.of(@as(f64, @floatFromInt(p.at.x)) / 100, @as(f64, @floatFromInt(p.at.y)) / 100) };
            vs.* = cells;
        }
        v.laid_rails = network.build(a, v.gpa, terrain, w, stops, vias) catch return null;
        return v.laid_rails;
    }

    /// A line the operator drew: its number, the factories it stops at in
    /// order, the points its legs are dragged through, its trains, and
    /// what each of its cars does at each stop.
    pub const Choice = struct {
        number: u32,
        stops: []const u32,
        assigns: std.ArrayList(traffic.Assign) = .empty,
        via: std.ArrayList(Via) = .empty,
        trains: u8 = 1,

        /// Leg 1 runs from the first stop to the second; a line of two has
        /// the one leg, there and back.
        pub fn legs(c: Choice) usize {
            return if (c.stops.len == 2) 1 else c.stops.len;
        }
    };

    /// A leg of a line through a map point.
    pub const Via = struct { leg: u32, at: map_point.MapPoint };

    /// The line numbered `number`, when one is.
    pub fn choiceOf(v: *View, number: u32) ?*Choice {
        for (v.chosen.items) |*c| if (c.number == number) return c;
        return null;
    }

    /// The line a leg of the laid network belongs to, by its number.
    pub fn lineNumber(v: *const View, k: usize) u32 {
        return if (k < v.chosen.items.len) v.chosen.items[k].number else @intCast(k + 1);
    }

    /// Line `number` as `fac state rail` logs it: its stops by factory
    /// number, its trains, vias, and car jobs by stop; the number alone
    /// once it is taken off.
    pub fn railText(v: *View, a: Allocator, number: u32) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        try w.print("{d}", .{number});
        const c = v.choiceOf(number) orelse return out.written();
        for (c.stops) |n| try w.print("; stop {d}", .{n});
        if (c.trains != 1) try w.print("; trains {d}", .{c.trains});
        for (c.via.items) |p| try w.print("; via {d} {f}", .{ p.leg, p.at });
        for (c.assigns.items) |job| {
            const stop = for (c.stops, 1..) |n, k| {
                if (n == job.at) break k;
            } else continue;
            // Only an item of the data reads back; any other the factory
            // does not make or take, which 'simulate' says.
            const known = for (v.data.items) |it| {
                if (std.mem.eql(u8, it.key, job.item)) break true;
            } else false;
            if (!known) continue;
            try w.print("; car {d} at {d} {s} {s}", .{ job.car, stop, if (job.load) "load" else "unload", job.item });
        }
        return out.written();
    }

    /// The lines as the world just read keeps them (`fac state rail`), in
    /// a session; a stop whose factory is gone is left out.
    pub fn railsFromWorld(v: *View) !void {
        if (!v.rails_from_state) return;
        const w = v.world orelse return;
        v.chosen = .empty;
        _ = v.choice_arena.reset(.retain_capacity);
        const ca = v.choice_arena.allocator();
        for (w.rails) |r| {
            var stops: std.ArrayList(u32) = .empty;
            for (r.stops) |n| if (n) |number| try stops.append(ca, number);
            if (stops.items.len < 2) continue;
            var choice: Choice = .{ .number = r.number, .stops = stops.items, .trains = r.trains };
            for (r.via) |p| try choice.via.append(ca, .{ .leg = p.leg, .at = .{ .x = std.math.cast(i32, p.at.x) orelse continue, .y = std.math.cast(i32, p.at.y) orelse continue } });
            for (r.cars) |job| {
                if (job.stop == 0 or job.stop > r.stops.len) continue;
                const at = r.stops[job.stop - 1] orelse continue;
                try choice.assigns.append(ca, .{ .car = job.car, .at = at, .load = job.job == .load, .item = try ca.dupe(u8, job.item.key) });
            }
            try v.chosen.append(ca, choice);
        }
        if (v.line_selected) |n| if (v.choiceOf(n) == null) {
            v.line_selected = null;
        };
    }

    fn railChanged(v: *View, number: u32) !void {
        for (v.rails_changed.items) |n| if (n == number) return;
        try v.rails_changed.append(v.gpa, number);
    }

    /// What a factory of the world makes and takes, as its floor plans it.
    fn flowsOf(v: *const View, a: Allocator, f: world_scene.Factory) !traffic.Stop {
        const g = f.ghost orelse return .{ .factory = f.number, .makes = &.{}, .takes = &.{} };
        const conv = struct {
            fn of(data: *const catalog.Dataset, al: Allocator, ts: []const floor_scene.Terminal) ![]const traffic.Flow {
                const out = try al.alloc(traffic.Flow, ts.len);
                for (out, ts) |*o, t| {
                    const stack = for (data.items) |it| {
                        if (std.mem.eql(u8, it.key, t.item.key)) break it.stack;
                    } else null;
                    o.* = .{
                        .key = t.item.key,
                        .name = t.item.name,
                        .per_minute = Rational_.parseExact(t.per_minute_fraction) catch Rational_.int(0),
                        .fluid = !std.mem.eql(u8, t.unit, "items"),
                        .stack = stack orelse traffic.default_stack,
                    };
                }
                return out;
            }
        }.of;
        return .{ .factory = f.number, .makes = try conv(v.data, a, g.floor.outputs), .takes = try conv(v.data, a, g.floor.inputs) };
    }

    /// The fastest belt or pipe in the data, a minute: what a platform's
    /// ports carry at best.
    fn fastest(list: []const catalog.Transport, fallback: Rational_) Rational_ {
        var best: ?Rational_ = null;
        for (list) |t| {
            if (best == null or t.per_minute.order(best.?) == .gt) best = t.per_minute;
        }
        return best orelse fallback;
    }

    /// Line `k` (from 0) as the simulation runs it: its stops on the map,
    /// what their factories make and take, the time from each to the next,
    /// and the operator's car jobs. Null with no world or rails.
    pub fn trafficLine(v: *View, a: Allocator, k: usize) !?traffic.Line {
        const n = v.rails() orelse return null;
        const w = v.world orelse return null;
        const order = n.orders[k];
        if (order.len < 2) return null;
        const stops = try a.alloc(traffic.Stop, order.len);
        for (stops, order) |*st, at| {
            const number = n.floors[at].number;
            st.* = for (w.factories) |f| {
                if (f.number == number) break try v.flowsOf(a, f);
            } else .{ .factory = number, .makes = &.{}, .takes = &.{} };
        }
        const travel = try a.alloc(u32, order.len);
        for (travel, 0..) |*t, i| {
            const from = order[i];
            const to = order[(i + 1) % order.len];
            t.* = for (n.legs) |leg| {
                if (leg.line != k) continue;
                if ((leg.from == from and leg.to == to) or (order.len == 2 and leg.from == to and leg.to == from)) break traffic.travelS(leg.meters());
            } else 0;
        }
        return .{
            .stops = stops,
            .travel_s = travel,
            .assigns = v.chosen.items[k].assigns.items,
            .trains = v.chosen.items[k].trains,
            .belt_per_minute = fastest(v.data.belts, Rational_.int(1200)),
            .pipe_per_minute = fastest(v.data.pipes, Rational_.int(600)),
        };
    }

    /// The operator's lines and car jobs: `line`, `car`, `via`, `trains`,
    /// a drag with the lines tool, `simulate`.
    fn lineCommand(v: *View, c: Command) !void {
        const ca = v.choice_arena.allocator();
        const sa = v.scene_arena.allocator();
        switch (c) {
            .line => |stops| {
                v.laid_rails = null;
                if (stops.len == 0) {
                    for (v.chosen.items) |choice| try v.railChanged(choice.number);
                    v.chosen = .empty;
                    _ = v.choice_arena.reset(.retain_capacity);
                    v.line_selected = null;
                    v.message = "every line taken off: factories stand apart until you draw one";
                    return;
                }
                try v.newLine(stops);
            },
            .line_drop => |number| {
                v.laid_rails = null;
                for (v.chosen.items, 0..) |choice, k| {
                    if (choice.number != number) continue;
                    _ = v.chosen.orderedRemove(k);
                    try v.railChanged(number);
                    if (v.line_selected == number) v.line_selected = null;
                    v.message = try v.keep(try std.fmt.allocPrint(sa, "line {d} taken off", .{number}));
                    return;
                }
                v.message = "no such line: 'line <n> <n> ...' draws one";
            },
            .line_extend => |e| try v.extendLine(e.line, e.at),
            .via => |p| try v.setVia(p.line, p.leg, p.at),
            .trains => |t| {
                const choice = v.choiceOf(t.line) orelse {
                    v.message = "no such line: 'line <n> <n> ...' draws one";
                    return;
                };
                choice.trains = t.count;
                try v.railChanged(t.line);
                v.line_selected = t.line;
                const k = for (v.chosen.items, 0..) |x, i| {
                    if (x.number == t.line) break i;
                } else unreachable; // choiceOf found it
                const round = if (try v.trafficLine(sa, k)) |line| line.roundTripS() else 0;
                v.message = try v.keep(try std.fmt.allocPrint(sa, "line {d} runs {d} train{s}, one every {d} s of its {d} s round trip; 'simulate' runs them", .{ t.line, t.count, if (t.count == 1) "" else "s", round / t.count, round }));
            },
            .lines_tool => |on| {
                v.lines_tool = on;
                v.message = if (on) "drawing lines: drag from a factory to another to draw a line between them, from the end of the line just drawn to extend it, or from a line's track to a spot to run that leg through it" else "drawing lines off: a left drag turns the camera again";
            },
            .line_drag => |d| try v.lineDrag(d.x0, d.y0, d.x1, d.y1),
            .car => |job| {
                const choice = v.choiceOf(job.line) orelse {
                    v.message = "no such line: 'line <n> <n> ...' draws one";
                    return;
                };
                const on = for (choice.stops) |n| {
                    if (n == job.at) break true;
                } else false;
                if (!on) {
                    v.message = try v.keep(try std.fmt.allocPrint(sa, "line {d} does not stop at factory {d}", .{ job.line, job.at }));
                    return;
                }
                try v.railChanged(job.line);
                if (job.job == .clear) {
                    var k: usize = 0;
                    while (k < choice.assigns.items.len) {
                        const a = choice.assigns.items[k];
                        if (a.car == job.car and a.at == job.at) _ = choice.assigns.orderedRemove(k) else k += 1;
                    }
                    v.message = try v.keep(try std.fmt.allocPrint(sa, "car {d} of line {d} does nothing at factory {d}", .{ job.car, job.line, job.at }));
                    return;
                }
                // The item by its key or name, among what the factory makes
                // or takes; any other is kept as typed, and 'simulate' says
                // the factory does not make or take it.
                var key: []const u8 = try ca.dupe(u8, job.item);
                if (v.world) |w| for (w.factories) |f| {
                    if (f.number != job.at) continue;
                    const st = try v.flowsOf(sa, f);
                    for (if (job.job == .load) st.makes else st.takes) |fl| {
                        if (std.ascii.eqlIgnoreCase(fl.key, job.item) or std.ascii.eqlIgnoreCase(fl.name, job.item)) key = try ca.dupe(u8, fl.key);
                    }
                };
                try choice.assigns.append(ca, .{ .car = job.car, .at = job.at, .load = job.job == .load, .item = key });
                v.message = try v.keep(try std.fmt.allocPrint(sa, "car {d} of line {d} {s} {s} at factory {d}", .{ job.car, job.line, if (job.job == .load) "loads" else "unloads", job.item, job.at }));
            },
            .simulate => {
                if (v.chosen.items.len == 0) {
                    v.message = "no lines to run: 'line <n> <n> ...' draws one";
                    return;
                }
                var problems: usize = 0;
                var first: ?struct { line: usize, f: traffic.Finding } = null;
                for (0..v.chosen.items.len) |k| {
                    const line = (try v.trafficLine(sa, k)) orelse continue;
                    const found = try traffic.simulate(sa, line);
                    problems += found.len;
                    if (first == null and found.len > 0) first = .{ .line = v.chosen.items[k].number, .f = found[0] };
                }
                const head = try std.fmt.allocPrint(sa, "ran {d} line{s} {d} round trips with every factory at its planned rate: {d} problem{s}", .{ v.chosen.items.len, if (v.chosen.items.len == 1) "" else "s", traffic.trips, problems, if (problems == 1) "" else "s" });
                v.message = try v.keep(if (first) |p| if (p.f.item.len == 0)
                    try std.fmt.allocPrint(sa, "{s}; first, line {d} at factory {d}: {s}; 'dump' lists them all", .{ head, p.line, p.f.factory, p.f.kind.says() })
                else
                    try std.fmt.allocPrint(sa, "{s}; first, line {d}, car {d}, {s} at factory {d}: {s}; 'dump' lists them all", .{ head, p.line, p.f.car, v.itemName(p.f.item), p.f.factory, p.f.kind.says() }) else head);
            },
            else => unreachable,
        }
    }

    /// Leg `leg` of line `line` through `at`, or with null the way fac
    /// finds.
    fn setVia(v: *View, line: u32, leg: u32, at: ?map_point.MapPoint) !void {
        const ca = v.choice_arena.allocator();
        const sa = v.scene_arena.allocator();
        const choice = v.choiceOf(line) orelse {
            v.message = "no such line: 'line <n> <n> ...' draws one";
            return;
        };
        if (leg > choice.legs()) {
            v.message = try v.keep(try std.fmt.allocPrint(sa, "line {d} has {d} leg{s}: leg 1 runs from its first stop to its second", .{ line, choice.legs(), if (choice.legs() == 1) "" else "s" }));
            return;
        }
        v.laid_rails = null;
        var k: usize = 0;
        while (k < choice.via.items.len) {
            if (choice.via.items[k].leg == leg) _ = choice.via.orderedRemove(k) else k += 1;
        }
        if (at) |p| try choice.via.append(ca, .{ .leg = leg, .at = p });
        try v.railChanged(line);
        v.line_selected = line;
        v.message = try v.keep(if (at) |p| try std.fmt.allocPrint(sa, "leg {d} of line {d} runs through {f}{s}", .{ leg, line, p, try v.legNote(sa, line, leg) }) else try std.fmt.allocPrint(sa, "leg {d} of line {d} runs the way fac finds again", .{ leg, line }));
    }

    /// A new line through these factories, numbered after the last, with
    /// one item a car to start (`traffic.oneItemPerCar`).
    fn newLine(v: *View, stops: []const u32) !void {
        const ca = v.choice_arena.allocator();
        const sa = v.scene_arena.allocator();
        const w = v.world orelse {
            v.message = "no world to draw a line in: commit a factory first";
            return;
        };
        for (stops) |number| {
            const on = for (w.factories) |f| {
                if (f.number == number and f.ghost != null) break true;
            } else false;
            if (!on) {
                v.message = try v.keep(try std.fmt.allocPrint(sa, "factory {d} is not on the map: no line drawn", .{number}));
                return;
            }
        }
        v.laid_rails = null;
        var number: u32 = 1;
        for (v.chosen.items) |choice| number = @max(number, choice.number + 1);
        try v.chosen.append(ca, .{ .number = number, .stops = try ca.dupe(u32, stops) });
        try v.startJobs(v.chosen.items.len - 1);
        try v.railChanged(number);
        v.line_selected = number;
        const cars = v.chosen.items[v.chosen.items.len - 1].assigns.items;
        var n: u8 = 0;
        for (cars) |a| n = @max(n, a.car);
        v.message = try v.keep(try std.fmt.allocPrint(sa, "line {d} through {d} stations, {d} car{s}, one item each; 'car' changes what a car does where, 'simulate' runs it", .{ number, stops.len, n, if (n == 1) "" else "s" }));
    }

    /// The jobs a line starts with, or takes again when its stops change:
    /// one item a car.
    fn startJobs(v: *View, k: usize) !void {
        const ca = v.choice_arena.allocator();
        const line = (try v.trafficLine(ca, k)) orelse return;
        const auto = try traffic.oneItemPerCar(ca, line.stops);
        v.chosen.items[k].assigns = .empty;
        try v.chosen.items[k].assigns.appendSlice(ca, auto);
    }

    /// Line `number` on to factory `at`, its cars set again one item a car
    /// for its new stops; its dragged legs keep their points, the last one
    /// back to the first, which no longer runs there, dropped.
    fn extendLine(v: *View, number: u32, at: u32) !void {
        const ca = v.choice_arena.allocator();
        const sa = v.scene_arena.allocator();
        const k = for (v.chosen.items, 0..) |choice, i| {
            if (choice.number == number) break i;
        } else {
            v.message = "no such line: 'line <n> <n> ...' draws one";
            return;
        };
        const on = if (v.world) |w| for (w.factories) |f| {
            if (f.number == at and f.ghost != null) break true;
        } else false else false;
        if (!on) {
            v.message = try v.keep(try std.fmt.allocPrint(sa, "factory {d} is not on the map: line {d} stays as it was", .{ at, number }));
            return;
        }
        const choice = &v.chosen.items[k];
        if (choice.stops[choice.stops.len - 1] == at) {
            v.message = try v.keep(try std.fmt.allocPrint(sa, "line {d} already ends at factory {d}", .{ number, at }));
            return;
        }
        const old_legs = choice.legs();
        choice.stops = try std.mem.concat(ca, u32, &.{ choice.stops, &.{at} });
        var i: usize = 0;
        while (i < choice.via.items.len) {
            if (old_legs > 1 and choice.via.items[i].leg == old_legs) _ = choice.via.orderedRemove(i) else i += 1;
        }
        v.laid_rails = null;
        try v.startJobs(k);
        try v.railChanged(number);
        v.line_selected = number;
        v.message = try v.keep(try std.fmt.allocPrint(sa, "line {d} on to factory {d}: {d} stations, round and back; its cars carry one item each again", .{ number, at, choice.stops.len }));
    }

    /// Whether leg `leg` of line `number` found its way, in a few words.
    fn legNote(v: *View, a: Allocator, number: u32, leg: u32) ![]const u8 {
        const n = v.rails() orelse return "";
        const k = for (v.chosen.items, 0..) |choice, i| {
            if (choice.number == number) break i;
        } else return "";
        var seen: u32 = 0;
        for (n.legs) |l| {
            if (l.line != k) continue;
            seen += 1;
            if (seen != leg) continue;
            if (!l.routed) return "; no way through it keeps the rules, so the leg shows broken: drag it elsewhere, or 'via <line> <leg> clear'";
            return try std.fmt.allocPrint(a, ", {d:.0} m", .{l.lengthM()});
        }
        return "";
    }

    /// The world's factory at a map point: its box, or its station beside
    /// it.
    pub fn factoryOrStationAt(v: *View, point: map_point.MapPoint) ?u32 {
        if (v.factoryAt(point)) |n| return n;
        const n = v.rails() orelse return null;
        const cell = rail.Cell.of(@as(f64, @floatFromInt(point.x)) / 100, @as(f64, @floatFromInt(point.y)) / 100);
        for (n.floors) |f| if (n.stations[f.station].rect().holds(cell)) return f.number;
        return null;
    }

    /// The leg of a line whose track runs nearest a map point, within
    /// `reach_m`: its line's number and its number on the line, from 1.
    pub fn legAt(v: *View, point: map_point.MapPoint, reach_m: f64) ?struct { line: u32, leg: u32 } {
        const n = v.rails() orelse return null;
        const p: [2]f64 = .{ @as(f64, @floatFromInt(point.x)) / 100, @as(f64, @floatFromInt(point.y)) / 100 };
        var best: ?struct { line: u32, leg: u32, d2: f64 } = null;
        var counts: [64]u32 = @splat(0);
        for (n.legs) |l| {
            if (l.line < counts.len) counts[l.line] += 1;
            const leg_n = if (l.line < counts.len) counts[l.line] else 1;
            for (l.steps) |st| {
                const mid = switch (st) {
                    .straight => |t| t.at.middle(),
                    .corner => |c| c.at.add(c.dir, 1).add(c.turn, 1).middle(),
                };
                const reach: f64 = switch (st) {
                    .straight => 0,
                    .corner => 1.5 * rail.cell_m,
                };
                const dx = mid[0] - p[0];
                const dy = mid[1] - p[1];
                const d2 = @max(0, @sqrt(dx * dx + dy * dy) - reach);
                if (d2 > reach_m) continue;
                if (best == null or d2 < best.?.d2) best = .{ .line = v.lineNumber(l.line), .leg = leg_n, .d2 = d2 };
            }
        }
        const b = best orelse return null;
        return .{ .line = b.line, .leg = b.leg };
    }

    /// A drag with the lines tool, from pixel to pixel: from a factory to
    /// another, a line between them, or the next stop of the line selected
    /// when it starts at its last stop; from a line's track to a spot, that
    /// leg through the spot.
    fn lineDrag(v: *View, x0: f64, y0: f64, x1: f64, y1: f64) !void {
        const sa = v.scene_arena.allocator();
        if (v.scene != .map) {
            v.message = "lines are drawn on the map: Esc goes back to it";
            return;
        }
        const from = v.pickMap(x0, y0) orelse return;
        const to = v.pickMap(x1, y1) orelse return;
        if (v.factoryOrStationAt(from)) |a| {
            const b = v.factoryOrStationAt(to) orelse {
                v.message = try v.keep(try std.fmt.allocPrint(sa, "a line from factory {d} ends on another factory or its station: let go over one", .{a}));
                return;
            };
            if (a == b) {
                v.message = "a line runs between two factories: let go over another";
                return;
            }
            if (v.line_selected) |n| if (v.choiceOf(n)) |choice| if (choice.stops[choice.stops.len - 1] == a) return v.extendLine(n, b);
            return v.newLine(&.{ a, b });
        }
        // Wider out, a track is harder to hit: the reach grows with the
        // camera's distance.
        const reach = @max(16, v.camera.now.distance / 40);
        const hit = v.legAt(from, reach) orelse {
            v.message = "drag from a factory to draw a line, or from a line's track to move it";
            return;
        };
        if (v.factoryOrStationAt(to)) |b| {
            v.message = try v.keep(try std.fmt.allocPrint(sa, "a leg runs round factories: let go on open ground, not on factory {d}", .{b}));
            return;
        }
        return v.setVia(hit.line, hit.leg, to);
    }

    /// The number of the world's factory whose box holds a map point.
    pub fn factoryAt(v: View, point: map_point.MapPoint) ?u32 {
        const w = v.world orelse return null;
        const k = w.at(.{ @as(f64, @floatFromInt(point.x)) / 100, @as(f64, @floatFromInt(point.y)) / 100 }) orelse return null;
        return w.factories[k].number;
    }

    /// The world's factory numbered `n`, when the world has one.
    pub fn worldFactory(v: View, n: u32) ?world_scene.Factory {
        const w = v.world orelse return null;
        for (w.factories) |wf| if (wf.number == n) return wf;
        return null;
    }

    /// The floor fac laid out for the world's factory `n`, when it has one.
    pub fn worldFloor(v: View, n: u32) ?floor_scene.Floor {
        const wf = v.worldFactory(n) orelse return null;
        const g = wf.ghost orelse return null;
        return g.floor;
    }

    /// A factory of the world in words, as a click on it says.
    pub fn factoryText(arena: Allocator, f: world_scene.Factory) Allocator.Error![]const u8 {
        return arena.print("factory {d}, {s}: {s}{s}", .{
            f.number,
            statusWord(f.status),
            f.goals,
            if (f.place) |p| try arena.print(" at {f}", .{map_point.MapPoint{ .x = @intFromFloat(@round(p[0] * 100)), .y = @intFromFloat(@round(p[1] * 100)) }}) else " (no place)",
        });
    }

    /// The factory of the world after the picked one (before it with
    /// `back`), round the world in number order: what Tab picks with no
    /// planned factory.
    pub fn nextFactory(v: View, back: bool) ?u32 {
        const w = v.world orelse return null;
        if (w.factories.len == 0) return null;
        const now = v.picked orelse return if (back) w.factories[w.factories.len - 1].number else w.factories[0].number;
        const k = for (w.factories, 0..) |wf, k| {
            if (wf.number == now) break k;
        } else 0;
        const n = w.factories.len;
        return w.factories[if (back) (k + n - 1) % n else (k + 1) % n].number;
    }

    /// Why a factory of the world is not drawn on the map, or not as a
    /// box: null when it is.
    pub fn whyUndrawn(f: world_scene.Factory) ?[]const u8 {
        if (f.place == null) return "no place, so not on the map: it was committed with no origin";
        if (f.ghost == null) return "no floor, so a post marks its place: fac laid none out for it";
        return null;
    }

    /// `: it has 1, 2, 3`, or empty with no world.
    fn numbersText(v: View, arena: Allocator) Allocator.Error![]const u8 {
        const w = v.world orelse return "";
        if (w.factories.len == 0) return ": it has none yet";
        var parts: std.ArrayList([]const u8) = .empty;
        for (w.factories) |wf| try parts.append(arena, try arena.print("{d}", .{wf.number}));
        return arena.print(": it has {s}", .{try std.mem.join(arena, ", ", parts.items)});
    }

    /// Picks the world's factory `n` and flies to it, close enough that the
    /// map draws its floor. Says what it is, and how to go in.
    pub fn pickFactory(v: *View, n: u32) !void {
        const wf = v.worldFactory(n) orelse {
            v.message = try v.keep(try std.fmt.allocPrint(v.scene_arena.allocator(), "no factory {d} in the world{s}", .{ n, try v.numbersText(v.scene_arena.allocator()) }));
            return;
        };
        if (v.scene == .floor) try v.layOut(.map, &.{});
        v.picked = n;
        if (wf.ghost) |g| {
            const half = @max(g.widthM(), g.heightM()) * 0.9;
            v.frameArea(.{ .x = @intFromFloat(@round(g.center[0] * 100)), .y = @intFromFloat(@round(g.center[1] * 100)) }, @max(half, 40));
            if (v.onGround()) |ground_| v.camera.goal.target[2] = ground_.highest(g.corners());
            v.camera.goal.pitch = 55;
            v.camera.goal.yaw = 20;
        } else if (wf.place) |p| {
            v.frameBox(.{ .{ p[0] - 60, -p[1] - 60, 0 }, .{ p[0] + 60, -p[1] + 60, 0 } }, 1.3, 60);
        }
        const a = v.scene_arena.allocator();
        const text = try factoryText(a, wf);
        v.message = try v.keep(if (whyUndrawn(wf)) |why|
            try std.fmt.allocPrint(a, "picked {s}; {s}", .{ text, why })
        else
            try std.fmt.allocPrint(a, "picked {s}. Enter, M, or a click on it again (or a double-click) goes inside", .{text}));
    }

    /// Goes into the world's factory `number`, or the one picked: the
    /// floor scene shows the floor fac laid out for it, framed.
    pub fn enter(v: *View, number: ?u32) !void {
        const n = number orelse v.picked orelse {
            v.message = no_floor;
            return;
        };
        const wf = v.worldFactory(n) orelse {
            v.message = try v.keep(try std.fmt.allocPrint(v.scene_arena.allocator(), "no factory {d} in the world{s}", .{ n, try v.numbersText(v.scene_arena.allocator()) }));
            return;
        };
        const laid = v.worldFloor(n) orelse {
            v.picked = n;
            v.message = try v.keep(try std.fmt.allocPrint(v.scene_arena.allocator(), "factory {d} has no floor to go into: {s}", .{ n, whyUndrawn(wf) orelse "fac laid none out for it" }));
            return;
        };
        try v.layOut(.floor, &.{});
        const a = v.scene_arena.allocator();
        v.floor = .{ .args = try a.dupe([]const u8, &.{ "world", try std.fmt.allocPrint(a, "{d}", .{n}) }), .answer = .{ .floor = laid } };
        v.inside = n;
        v.picked = n;
        v.fit();
        v.message = "Back, Esc, or M leaves for the map";
    }

    /// Leaves a factory's floor for the map, framed on the factory, which
    /// stays picked.
    pub fn leave(v: *View) !void {
        if (v.scene == .map) {
            v.message = "already on the map";
            return;
        }
        const was = v.inside;
        try v.layOut(.map, &.{});
        if (was) |n| {
            try v.pickFactory(n);
        } else v.fit();
    }

    /// A button the window draws, in pixels from the top left: a click in
    /// it runs `command`, as typing it would.
    pub const Button = struct {
        x: f64,
        y: f64,
        w: f64,
        h: f64,
        label: []const u8,
        command: Command,
        /// The one to press: drawn in the accent.
        primary: bool = false,
        /// A line that says where things stand more than it asks a
        /// press: drawn dim, with no plate.
        quiet: bool = false,
    };

    pub const button_h = 24;
    const button_pad = 10;
    const button_gap = 8;
    /// Factory chips the map lists at most; the rest are a click away.
    const max_chips = 8;

    /// Room under the bottom row of buttons, for the window's line on `?`
    /// and `/`.
    const bottom_room = 34;

    /// The buttons the window shows now, in the overlay's points. On the
    /// map: a chip for each factory of the world along the bottom, which
    /// picks it, and with one picked, a button to go inside. On a factory's
    /// floor: back to the map.
    pub fn buttons(v: *const View, arena: Allocator) Allocator.Error![]const Button {
        var out: std.ArrayList(Button) = .empty;
        const w: f64 = @as(f64, @floatFromInt(v.width)) / v.ui;
        const h: f64 = @as(f64, @floatFromInt(v.height)) / v.ui;
        switch (v.scene) {
            .floor => if (v.inside == null and v.guide and v.selected_planned != null) {
                const label = "< Back to the map (Esc)";
                const bw = textW(label) + button_pad * 2;
                try out.append(arena, .{ .x = w - bw - 12, .y = 12, .w = bw, .h = button_h, .label = label, .command = .leave, .primary = true });
            } else if (v.inside) |n| {
                const label = try std.fmt.allocPrint(arena, "< Back to the map (factory {d})", .{n});
                const bw = textW(label) + button_pad * 2;
                try out.append(arena, .{ .x = w - bw - 12, .y = 12, .w = bw, .h = button_h, .label = label, .command = .leave, .primary = true });
                // Its packing, kept with it: a press lays it out the next way.
                if (v.play) if (v.worldFactory(n)) |wf| {
                    const pack = try v.packButton(arena, wf.pack);
                    try out.append(arena, .{ .x = w - pack.w - 12, .y = 12 + button_h + button_gap, .w = pack.w, .h = button_h, .label = pack.label, .command = pack.command });
                    // What to place in the game, as a checklist file.
                    const sheet = sheetButton(n);
                    try out.append(arena, .{ .x = w - sheet.w - 12, .y = 12 + 2 * (button_h + button_gap), .w = sheet.w, .h = button_h, .label = sheet.label, .command = sheet.command });
                };
            },
            .map => {
                const world = v.world orelse return out.items;
                var right = w - 12;
                if (world.factories.len > 0) {
                    const next = v.floors.next();
                    const label = try std.fmt.allocPrint(arena, "Floors: {t} (next {t})", .{ v.floors, next });
                    const bw = textW(label) + button_pad * 2;
                    try out.append(arena, .{ .x = w - bw - 12, .y = h - button_h - bottom_room, .w = bw, .h = button_h, .label = label, .command = .{ .floors = next } });
                    right = w - bw - 24;
                }
                // Train lines, the operator's to draw: with two factories on
                // the map, a button turns the drag into drawing them, and
                // with one drawn, its trains and a run stack above.
                var on_map: usize = 0;
                for (world.factories) |f| on_map += @intFromBool(f.ghost != null);
                if (on_map >= 2) {
                    const label = if (v.lines_tool) "Drawing lines (done)" else "Draw lines";
                    const bw = textW(label) + button_pad * 2;
                    var y = h - 2 * button_h - bottom_room - button_gap;
                    try out.append(arena, .{ .x = w - bw - 12, .y = y, .w = bw, .h = button_h, .label = label, .command = .{ .lines_tool = !v.lines_tool }, .primary = v.lines_tool });
                    const stack = struct {
                        fn add(a: Allocator, list: *std.ArrayList(Button), at_y: *f64, width: f64, text: []const u8, c: Command) Allocator.Error!void {
                            const tw = textW(text) + button_pad * 2;
                            at_y.* -= button_h + button_gap;
                            try list.append(a, .{ .x = width - tw - 12, .y = at_y.*, .w = tw, .h = button_h, .label = text, .command = c });
                        }
                    }.add;
                    if (v.chosen.items.len > 0) try stack(arena, &out, &y, w, try std.fmt.allocPrint(arena, "Run {d} line{s}", .{ v.chosen.items.len, if (v.chosen.items.len == 1) "" else "s" }), .simulate);
                    const selected: ?Choice = if (v.line_selected) |n| for (v.chosen.items) |c| {
                        if (c.number == n) break c;
                    } else null else null;
                    if (v.lines_tool) if (selected) |c| {
                        if (c.trains < command.max_trains) try stack(arena, &out, &y, w, try std.fmt.allocPrint(arena, "Line {d}: {d} train{s} (one more)", .{ c.number, c.trains, if (c.trains == 1) "" else "s" }), .{ .trains = .{ .line = c.number, .count = c.trains + 1 } });
                        if (c.trains > 1) try stack(arena, &out, &y, w, try std.fmt.allocPrint(arena, "Line {d}: one train fewer", .{c.number}), .{ .trains = .{ .line = c.number, .count = c.trains - 1 } });
                        try stack(arena, &out, &y, w, try std.fmt.allocPrint(arena, "Take line {d} off", .{c.number}), .{ .line_drop = c.number });
                    };
                }
                var x: f64 = 12;
                const y = h - button_h - bottom_room;
                // The chips that fit, the newest kept when not all do: the
                // factory just built is the one a player looks for.
                var chips: std.ArrayList(Button) = .empty;
                var room = right - x;
                var k = world.factories.len;
                while (k > 0) {
                    k -= 1;
                    const wf = world.factories[k];
                    if (wf.ghost == null) continue;
                    const goals = if (wf.goals.len > 26) try std.fmt.allocPrint(arena, "{s}...", .{wf.goals[0..24]}) else wf.goals;
                    const label = try std.fmt.allocPrint(arena, "{d} {s}", .{ wf.number, goals });
                    const bw = textW(label) + button_pad * 2;
                    if (bw > room or chips.items.len == max_chips) break;
                    room -= bw + button_gap;
                    try chips.append(arena, .{ .x = 0, .y = y, .w = bw, .h = button_h, .label = label, .command = .{ .factory = wf.number }, .primary = v.picked == wf.number });
                }
                std.mem.reverse(Button, chips.items);
                for (chips.items) |chip| {
                    var placed = chip;
                    placed.x = x;
                    try out.append(arena, placed);
                    x += chip.w + button_gap;
                }
                if (v.picked) |n| if (v.worldFactory(n)) |wf| if (wf.ghost != null) {
                    const label = try std.fmt.allocPrint(arena, "Enter factory {d} >", .{n});
                    const bw = textW(label) + button_pad * 2;
                    try out.append(arena, .{ .x = 12, .y = y - button_h - button_gap, .w = bw, .h = button_h, .label = label, .command = .{ .enter = n }, .primary = true });
                    // Its packing, kept with it, in a session that logs it.
                    if (v.play) {
                        const pack = try v.packButton(arena, wf.pack);
                        try out.append(arena, .{ .x = 12 + bw + button_gap, .y = y - button_h - button_gap, .w = pack.w, .h = button_h, .label = pack.label, .command = pack.command });
                        const sheet = sheetButton(n);
                        try out.append(arena, .{ .x = 12 + bw + pack.w + 2 * button_gap, .y = y - button_h - button_gap, .w = sheet.w, .h = button_h, .label = sheet.label, .command = sheet.command });
                    }
                };
            },
        }
        if (v.play and v.scene == .map) try v.playButtons(arena, &out, w);
        return out.items;
    }

    /// A button for a factory's packing: what lays it out now, its own or
    /// the world's (`floors`), and a press for the next.
    fn packButton(v: *const View, arena: Allocator, own: ?command.Placer) Allocator.Error!struct { label: []const u8, w: f64, command: Command } {
        const now = own orelse v.floors;
        const label = if (own != null)
            try std.fmt.allocPrint(arena, "Packing: {t} (next {t})", .{ now, now.next() })
        else
            try std.fmt.allocPrint(arena, "Packing: as Floors, {t} (set {t})", .{ now, now.next() });
        return .{ .label = label, .w = textW(label) + button_pad * 2, .command = .{ .pack = now.next() } };
    }

    /// The button that writes a factory's build sheet beside the state.
    fn sheetButton(n: u32) struct { label: []const u8, w: f64, command: Command } {
        const label = "Build sheet";
        return .{ .label = label, .w = textW(label) + button_pad * 2, .command = .{ .sheet = n } };
    }

    /// The step of the play loop the panel points at: the one button in
    /// the accent.
    pub const PlayStep = enum { move, pick, fix, commit, build, none };

    /// Where the play loop stands: a planned factory that does not fit
    /// wants a fix, one that fits a commit; else a committed factory wants
    /// building, a moved origin saving, and otherwise a goal.
    pub fn playStep(v: *const View) PlayStep {
        if (v.selected_planned != null and v.play_goal.len > 0) {
            if (v.factory) |g| if (g.fixes.len > 0) return .fix;
            if (v.factory) |g| if (g.misfit.len > 0 or !g.floor.fits) return .none;
            return .commit;
        }
        if (v.latestCommitted() != null) return .build;
        if (v.originUnsaved()) return .move;
        return .pick;
    }

    /// The guided run's steps: what to make, where, the plan, building it
    /// in game, and what's next once it stands.
    pub const GuideStep = enum { goal, spot, plan, build, done };

    /// Where the guide stands, from what the session holds: a planned
    /// factory wants a spot, then, with the spot taken, a look at its plan
    /// and a commit; a committed one wants building; else a goal, or
    /// after a build, a word on what's next.
    pub fn guideStep(v: *const View) GuideStep {
        if (v.selected_planned != null and v.play_goal.len > 0) return if (v.guide_here) .plan else .spot;
        if (v.latestCommitted() != null) return .build;
        if (v.guide_built != null) return .done;
        return .goal;
    }

    /// How wide the guide's panel stands at the most, in points.
    const guide_w: f64 = 480;

    /// The guide, as the play panel's rows, `pw` wide: a heading, a few
    /// lines in plain words, and the buttons for this step, the one to
    /// press in the accent. The goal picker shows inside its first step.
    fn guideRows(v: *const View, arena: Allocator, rows: *std.ArrayList(PlayRow), pw: f64) Allocator.Error!void {
        const chars: usize = @intFromFloat(@max(16, (pw - button_pad * 2) / 8));
        const step = v.guideStep();
        const heading = switch (step) {
            .goal => "Guide, 1 of 4: what do you want to make?",
            .spot => "Guide, 2 of 4: where to build it",
            .plan => "Guide, 3 of 4: the plan",
            .build => "Guide, 4 of 4: build it in Satisfactory",
            .done => "Guide: it's built",
        };
        try rows.append(arena, .{ .label = heading, .command = .show, .quiet = true });
        switch (step) {
            .goal => {
                try say(arena, rows, chars, "Pick a part. fac plans one a minute, finds a spot on land near the ore it needs, and lays out the machines.");
                const filter = v.pickerFilter();
                if (filter.len > 0) try rows.append(arena, .{ .label = try std.fmt.allocPrint(arena, "Parts with '{s}' (Backspace erases)", .{filter}), .command = .{ .goals = try arena.dupe(u8, filter) }, .quiet = true }) else try rows.append(arena, .{ .label = "Type to find any other part", .command = .{ .goals = "" }, .quiet = true });
                const items = try v.pickerItems(arena);
                for (items[0..@min(items.len, guide_goals)], 0..) |item, k| {
                    try rows.append(arena, .{ .label = item.name, .command = try v.pickerCommand(arena, item), .primary = k == 0 and filter.len > 0 });
                }
                if (items.len == 0) try rows.append(arena, .{ .label = "No part a recipe makes has that name", .command = .{ .goals = try arena.dupe(u8, filter) }, .quiet = true });
                // Where the game stands, so fac plans only what it has
                // unlocked: the play panel's Game rows, the line wrapped.
                var game: std.ArrayList(PlayRow) = .empty;
                try v.gameRows(arena, &game);
                const line = game.items[0].label;
                const rest = if (std.mem.startsWith(u8, line, "Game: ")) line["Game: ".len..] else line;
                try say(arena, rows, chars, try std.fmt.allocPrint(arena, "Your game: {s}.", .{rest}));
                try rows.appendSlice(arena, game.items[1..]);
            },
            .spot => {
                const goals = try v.guideGoal(arena);
                if (v.factory == null and v.scout == null) {
                    try say(arena, rows, chars, try std.fmt.allocPrint(arena, "{s}. Where is your base? Click the map near it, and fac looks for the best spot within 1 km.", .{goals}));
                    try rows.append(arena, .{ .label = "Search the whole map instead (slower)", .command = .{ .guide = .spot } });
                    try rows.append(arena, .{ .label = "Make something else", .command = .drop });
                    return rows.append(arena, .{ .label = "Close the guide (F1)", .command = .{ .guide = .off } });
                }
                if (v.guideCandidate()) |cand| {
                    try say(arena, rows, chars, try std.fmt.allocPrint(arena, "{s}. fac found a spot at {f}, {s}.", .{ goals, cand.place, try guideReach(arena, cand) }));
                    if (!cand.fits) try say(arena, rows, chars, try std.fmt.allocPrint(arena, "It needs more than your game has now: {s}.", .{try std.mem.join(arena, ", ", cand.binds)}));
                } else if (v.factory != null) {
                    try say(arena, rows, chars, try std.fmt.allocPrint(arena, "{s}, where you put it.", .{goals}));
                } else {
                    try say(arena, rows, chars, try std.fmt.allocPrint(arena, "{s}. fac found no spot for it nearby.", .{goals}));
                }
                if (v.factory != null and !v.guideOnLand()) try say(arena, rows, chars, "fac's map shows water under part of it: try another spot, or Ctrl-click the map to move it.");
                try say(arena, rows, chars, "Shift-click the map and fac looks near there instead.");
                try say(arena, rows, chars, "Change how many a minute:");
                if (try v.rateRow(arena)) |row| try rows.append(arena, row);
                if (v.factory != null) try rows.append(arena, .{ .label = "Build it here", .command = .{ .guide = .here }, .primary = true });
                if (v.scout) |sc| if (sc.ranked.len > 1) {
                    try rows.append(arena, .{ .label = try std.fmt.allocPrint(arena, "Show me another spot ({d} of {d})", .{ v.guide_rank, sc.ranked.len }), .command = .{ .guide = .spot } });
                };
                try rows.append(arena, .{ .label = "Make something else", .command = .drop });
            },
            .plan => {
                const g = v.factory;
                if (g) |gh| try say(arena, rows, chars, try std.fmt.allocPrint(arena, "{s}.", .{try guidePlanText(arena, gh)}));
                try rows.append(arena, .{ .label = "Look inside: its machines and belts (M)", .command = .{ .scene = .{ .kind = .floor } } });
                const fits = if (g) |gh| gh.misfit.len == 0 and gh.floor.fits else false;
                if (g) |gh| if (!fits) {
                    try say(arena, rows, chars, if (gh.misfit.len > 0) gh.misfit else "It does not fit your game yet.");
                    for (gh.fixes, 0..) |f, k| try rows.append(arena, .{ .label = try std.fmt.allocPrint(arena, "Fit: {s}", .{f.label}), .command = f.command, .primary = k == 0 });
                };
                if (fits) {
                    try say(arena, rows, chars, "Keep it: fac holds its power and ore for it, and plans the next part on top.");
                    try rows.append(arena, .{ .label = "Keep this plan (C)", .command = .commit, .primary = true });
                }
                try rows.append(arena, .{ .label = "Choose another spot", .command = .{ .guide = .spot } });
            },
            .build => {
                const n = v.latestCommitted().?; // the step says there is one
                const f = v.worldFactory(n);
                const at = if (f) |wf| (if (wf.at) |p| try std.fmt.allocPrint(arena, " at {f}", .{p}) else "") else "";
                try say(arena, rows, chars, try std.fmt.allocPrint(arena, "Factory {d}, {s}, is planned{s}. Build it in your game, then come back and press the button.", .{ n, if (f) |wf| wf.goals else "", at }));
                try rows.append(arena, .{ .label = "Build sheet: what to bring, and in what order", .command = .{ .sheet = n } });
                try rows.append(arena, .{ .label = try std.fmt.allocPrint(arena, "See its floor: factory {d}'s machines and belts", .{n}), .command = .{ .enter = n } });
                try rows.append(arena, .{ .label = "I built it", .command = .{ .built = n }, .primary = true });
            },
            .done => {
                const n = v.guide_built.?; // the step says there is one
                try say(arena, rows, chars, try std.fmt.allocPrint(arena, "Factory {d} is built. The next part you make plans on top of it.", .{n}));
                try rows.append(arena, .{ .label = "Make something next", .command = .{ .guide = .on }, .primary = true });
                // What it makes can feed the next plans, as the play
                // panel's Share does.
                if (v.shareable()) |f| if (f.number == n) {
                    var words: std.ArrayList([]const u8) = .empty;
                    try words.append(arena, "free");
                    for (f.goal_words, 0..) |word, k| try words.append(arena, if (k % 2 == 0) v.*.itemName(word) else word);
                    try rows.append(arena, .{ .label = "Let the next plans use what it makes", .command = .{ .state = words.items } });
                };
            },
        }
        try rows.append(arena, .{ .label = "Close the guide (F1)", .command = .{ .guide = .off } });
    }

    /// The selected planned factory's goal as the guide says it: `2 Rotor
    /// a minute`.
    pub fn guideGoal(v: *const View, arena: Allocator) Allocator.Error![]const u8 {
        if (v.playRate()) |r| return std.fmt.allocPrint(arena, "{d} {s} a minute", .{ r.rate, try std.mem.join(arena, " ", r.item) });
        return std.fmt.allocPrint(arena, "{s} a minute", .{try std.mem.join(arena, " ", v.play_goal)});
    }

    /// How a scouted spot reaches what it mines, in words: `by Iron Ore`,
    /// or `by Coal, Iron Ore, with 340 m of belt or rail to bring it in`.
    pub fn guideReach(arena: Allocator, cand: scout_scene.Candidate) Allocator.Error![]const u8 {
        const res = try std.mem.join(arena, ", ", cand.resources);
        const what = if (res.len > 0) res else "what it needs";
        if (cand.cost_m < 1) return std.fmt.allocPrint(arena, "right by its {s}", .{what});
        return std.fmt.allocPrint(arena, "by {s}, with {d:.0} m of belt or rail to bring it in", .{ what, cand.cost_m });
    }

    /// A planned factory in a line: its machines, its floor, its belts.
    pub fn guidePlanText(arena: Allocator, g: ghost.Ghost) Allocator.Error![]const u8 {
        var machines: u64 = 0;
        for (g.floor.blocks) |b| machines += b.machines;
        return std.fmt.allocPrint(arena, "{d} machine{s} in {d} group{s} on a floor of {d} x {d} m, with {d} belt{s}", .{
            machines,                       if (machines == 1) "" else "s",
            g.floor.blocks.len,             if (g.floor.blocks.len == 1) "" else "s",
            g.floor.width * g.floor.cell_m, g.floor.height * g.floor.cell_m,
            g.floor.belts.len,              if (g.floor.belts.len == 1) "" else "s",
        });
    }

    /// How many parts the guide's first step lists.
    const guide_goals = 12;

    /// The scout's candidate the guide shows, when it has one.
    pub fn guideCandidate(v: *const View) ?scout_scene.Candidate {
        const sc = v.scout orelse return null;
        if (v.guide_rank == 0 or v.guide_rank > sc.ranked.len) return null;
        return sc.candidates[sc.ranked[v.guide_rank - 1]];
    }

    /// Words as quiet rows of the panel, wrapped at `chars` signs.
    fn say(arena: Allocator, rows: *std.ArrayList(PlayRow), chars: usize, text: []const u8) Allocator.Error!void {
        var rest = text;
        while (rest.len > 0) {
            var cut = rest.len;
            if (cut > chars) {
                cut = chars;
                while (cut > 0 and rest[cut] != ' ') cut -= 1;
                if (cut == 0) cut = chars;
            }
            try rows.append(arena, .{ .label = rest[0..cut], .command = .show, .quiet = true });
            rest = std.mem.trimStart(u8, rest[cut..], " ");
        }
    }

    /// Whether the guide's spot stands on land: the factory's box, its
    /// corners and middle, all above the sea. With no ground to ask, it
    /// counts as land.
    pub fn guideOnLand(v: *const View) bool {
        const gr = v.ground orelse return true;
        const g = v.factory orelse return true;
        for (g.corners()) |p| if (!(gr.at(p[0], p[1]) > ground.sea_m)) return false;
        return gr.at(g.center[0], g.center[1]) > ground.sea_m;
    }

    /// Whether the origin or radius differ from the state's: `save` logs them.
    pub fn originUnsaved(v: *const View) bool {
        const o = v.origin orelse return false;
        if (v.selected_planned != null) return false;
        const same_origin = if (v.state_origin) |so| so.x == o.x and so.y == o.y else false;
        return !same_origin or v.state_radius_cm != v.radius_cm;
    }

    /// The committed factory `built` with no number marks: the picked one
    /// when it is committed, else the latest committed.
    pub fn latestCommitted(v: *const View) ?u32 {
        const world = v.world orelse return null;
        if (v.picked) |n| for (world.factories) |f| {
            if (f.number == n and f.status != .built) return n;
        };
        var latest: ?u32 = null;
        for (world.factories) |f| {
            if (f.status != .built) latest = f.number;
        }
        return latest;
    }

    /// The picker's typed words.
    pub fn pickerFilter(v: *const View) []const u8 {
        return v.picker_buf[0..v.picker_len];
    }

    /// Sets the picker's words, cut to what it holds.
    pub fn setPicker(v: *View, open: bool, filter: []const u8) void {
        v.picker_open = open;
        v.picker_len = @min(filter.len, picker_max);
        @memcpy(v.picker_buf[0..v.picker_len], filter[0..v.picker_len]);
    }

    /// The goals the picker offers before anything is typed: the parts
    /// the Space Elevator and the milestones ask for, roughly in the order
    /// a playthrough meets them, up to Heavy Modular Frames, Computers,
    /// and Adaptive Control Units.
    pub const picker_starters = [_][]const u8{
        "Iron Plate",              "Iron Rod",            "Wire",                  "Cable",
        "Concrete",                "Screws",              "Reinforced Iron Plate", "Rotor",
        "Modular Frame",           "Smart Plating",       "Steel Beam",            "Steel Pipe",
        "Encased Industrial Beam", "Versatile Framework", "Motor",                 "Automated Wiring",
        "Heavy Modular Frame",     "Computer",            "Adaptive Control Unit", "Stator",
        "Plastic",                 "Rubber",              "Circuit Board",
    };

    /// How many goals the picker lists at once.
    pub const picker_rows = 19;

    /// The items the picker lists: with nothing typed, the world's short
    /// items first, then `picker_starters`; else every item a recipe makes
    /// whose name holds the typed words, the ones that start with them
    /// first. At most `picker_rows`.
    pub fn pickerItems(v: *const View, arena: Allocator) Allocator.Error![]const *const catalog.Item {
        var list: std.ArrayList(*const catalog.Item) = .empty;
        const filter = std.mem.trim(u8, v.pickerFilter(), " ");
        if (filter.len == 0) {
            if (v.world) |w| for (w.factories) |f| {
                if (f.short.len == 0) continue;
                var names = std.mem.splitSequence(u8, f.short, ", ");
                while (names.next()) |name| try v.offerItem(arena, &list, name);
            };
            for (picker_starters) |name| try v.offerItem(arena, &list, name);
            return list.items[0..@min(list.items.len, picker_rows)];
        }
        // Two passes: names that start with the words, then the rest that
        // hold them.
        for ([_]bool{ true, false }) |starts| {
            for (v.data.items) |*item| {
                if (item.raw or !v.made(item)) continue;
                const at = std.ascii.findIgnoreCase(item.name, filter) orelse continue;
                if ((at == 0) != starts) continue;
                try list.append(arena, item);
                if (list.items.len == picker_rows) return list.items;
            }
        }
        return list.items;
    }

    /// Adds the item of this name, when a recipe makes it and the list
    /// lacks it.
    fn offerItem(v: *const View, arena: Allocator, list: *std.ArrayList(*const catalog.Item), name: []const u8) Allocator.Error!void {
        for (v.data.items) |*item| {
            if (!std.mem.eql(u8, item.name, name) or item.raw or !v.made(item)) continue;
            for (list.items) |had| if (had == item) return;
            return list.append(arena, item);
        }
    }

    /// Whether a recipe makes the item, so fac can plan it.
    fn made(v: *const View, item: *const catalog.Item) bool {
        const index = (@intFromPtr(item) - @intFromPtr(v.data.items.ptr)) / @sizeOf(catalog.Item);
        for (v.data.recipes) |r| for (r.outputs) |o| {
            if (o.item == index) return true;
        };
        return false;
    }

    /// What a goal picked in the picker runs: with a planned factory
    /// selected, its new goal; else a new planned factory. One a minute,
    /// for the rate buttons to change.
    pub fn pickerCommand(v: *const View, arena: Allocator, item: *const catalog.Item) Allocator.Error!Command {
        const words = try arena.dupe([]const u8, &.{ item.name, "1" });
        return if (v.selected_planned != null) .{ .goal = words } else .{ .plan = words };
    }

    /// The selected planned factory's one goal, as its item's words and
    /// its rate, when it has one goal at a rate written as a number.
    pub fn playRate(v: *const View) ?struct { item: []const []const u8, rate: f64 } {
        const words = v.play_goal;
        if (words.len < 2) return null;
        for (words[0 .. words.len - 1]) |w| if (std.fmt.parseFloat(f64, w)) |_| return null else |_| {};
        const rate = std.fmt.parseFloat(f64, words[words.len - 1]) catch return null;
        if (!(rate > 0)) return null;
        return .{ .item = words[0 .. words.len - 1], .rate = rate };
    }

    /// The play panel's least width, in points; it widens to its longest
    /// line, up to half the window.
    const play_min_w: f64 = 320;

    /// The play panel, down the right of the map: where the loop of move,
    /// plan, commit, and build stands, and a button for each step that can
    /// be taken now, the next one in the accent. Its title asks what's
    /// next. With the goal picker open, the picker takes the panel's place
    /// under the title.
    fn playButtons(v: *const View, arena: Allocator, out: *std.ArrayList(Button), w: f64) Allocator.Error!void {
        // Rows first, then one width for all: the widest label's.
        var rows: std.ArrayList(PlayRow) = .empty;
        if (v.guide) {
            // The guide keeps one width, so its words wrap the same way
            // each step.
            const pw = @min(@max(play_min_w, w / 2 - 24), guide_w);
            try v.guideRows(arena, &rows, pw);
            return layRows(arena, out, rows.items, w, pw);
        }
        const step = v.playStep();
        try rows.append(arena, .{ .label = "Play: move, plan, commit, build. Next?", .command = .next, .quiet = true });

        if (v.picker_open) {
            const filter = v.pickerFilter();
            const title = if (filter.len == 0) "Pick a goal (type to narrow, Esc closes)" else try std.fmt.allocPrint(arena, "Goals with '{s}' (Backspace, Esc closes)", .{filter});
            try rows.append(arena, .{ .label = title, .command = .{ .goals = try arena.dupe(u8, filter) }, .quiet = true });
            const items = try v.pickerItems(arena);
            for (items, 0..) |item, k| {
                try rows.append(arena, .{ .label = try std.fmt.allocPrint(arena, "{s}, 1 a minute", .{item.name}), .command = try v.pickerCommand(arena, item), .primary = k == 0 });
            }
            if (items.len == 0) try rows.append(arena, .{ .label = "No item a recipe makes has that name", .command = .{ .goals = try arena.dupe(u8, filter) }, .quiet = true });
            try rows.append(arena, .{ .label = "Close the list", .command = .{ .goals = null } });
        } else {
            // Move.
            if (v.originUnsaved()) {
                try rows.append(arena, .{ .label = try std.fmt.allocPrint(arena, "Move: log {f}, {d} m (S)", .{ v.origin.?, v.radius_cm / 100 }), .command = .save, .primary = step == .move });
            } else if (v.selected_planned == null) {
                const where = if (v.origin) |o| try std.fmt.allocPrint(arena, "Move: at {f}; ctrl-click the map to move", .{o}) else "Move: click the map where you build";
                try rows.append(arena, .{ .label = where, .command = .next, .quiet = true });
            }

            // Plan, and its rate.
            if (v.selected_planned) |n| {
                const goals = try std.mem.join(arena, " ", v.play_goal);
                try rows.append(arena, .{ .label = try std.fmt.allocPrint(arena, "Plan: {s}, {s} a minute", .{ try v.newName(arena, n), if (goals.len > 0) goals else "no goal yet" }), .command = .show, .quiet = true });
                if (try v.rateRow(arena)) |row| try rows.append(arena, row);
                try rows.append(arena, .{ .label = "Plan: change its goal...", .command = .{ .goals = "" } });
                // Its packing, which its commit keeps.
                const pack = try v.packButton(arena, v.play_pack);
                try rows.append(arena, .{ .label = pack.label, .command = pack.command });
            } else {
                try rows.append(arena, .{ .label = "Plan: pick a goal...", .command = .{ .goals = "" }, .primary = step == .pick });
            }

            // Fit: fac's ways, as buttons.
            var fits = true;
            if (v.selected_planned != null) if (v.factory) |g| {
                fits = g.misfit.len == 0 and g.floor.fits;
                if (!fits) try rows.append(arena, .{ .label = if (g.fixes.len > 0) "It does not fit your state yet. Ways to fit it:" else "It does not fit your state yet: change its goal or its place", .command = .next, .quiet = true });
                for (g.fixes, 0..) |f, k| try rows.append(arena, .{ .label = try std.fmt.allocPrint(arena, "Fit: {s}", .{f.label}), .command = f.command, .primary = step == .fix and k == 0 });
            };

            // Commit, once it fits.
            if (v.selected_planned) |n| if (v.play_goal.len > 0 and fits) {
                try rows.append(arena, .{ .label = try std.fmt.allocPrint(arena, "Commit: {s} to your state (C)", .{try v.newName(arena, n)}), .command = .commit, .primary = step == .commit });
            };

            // Build.
            if (v.latestCommitted()) |n| {
                const goals = if (v.worldFactory(n)) |f| f.goals else "";
                try rows.append(arena, .{ .label = try std.fmt.allocPrint(arena, "Build: mark factory {d} built, {s}", .{ n, goals }), .command = .{ .built = n }, .primary = step == .build });
                try rows.append(arena, .{ .label = try std.fmt.allocPrint(arena, "Build sheet: what to place for factory {d}", .{n}), .command = .{ .sheet = n } });
            }

            // Between plans: share what a built factory makes, so the next
            // plans take it before they plan their own, and say where the
            // game stands, so fac plans only what it has unlocked.
            if (v.selected_planned == null) {
                if (v.shareable()) |f| {
                    var words: std.ArrayList([]const u8) = .empty;
                    try words.append(arena, "free");
                    // Its items by name, as a player reads them in the hint.
                    for (f.goal_words, 0..) |word, k| try words.append(arena, if (k % 2 == 0) v.*.itemName(word) else word);
                    try rows.append(arena, .{ .label = try std.fmt.allocPrint(arena, "Share: factory {d}'s {s} feeds your next plans", .{ f.number, f.goals }), .command = .{ .state = words.items } });
                }
                try v.gameRows(arena, &rows);
            }
            // Last, so the steps above stand where they always have.
            try rows.append(arena, .{ .label = "New here? Guide me (F1)", .command = .{ .guide = .on } });
        }

        var pw = play_min_w;
        for (rows.items) |r| pw = @max(pw, textW(r.label) + button_pad * 2);
        pw = @min(pw, @max(play_min_w, w / 2 - 24));
        return layRows(arena, out, rows.items, w, pw);
    }

    /// A row of the play panel: a button, a quiet line, or the four rate
    /// buttons side by side.
    const PlayRow = struct { label: []const u8, command: Command, primary: bool = false, quiet: bool = false, rates: ?[4]?Button = null };

    /// The rate buttons for the selected planned factory's one goal:
    /// half, one less, one more, double.
    fn rateRow(v: *const View, arena: Allocator) Allocator.Error!?PlayRow {
        const r = v.playRate() orelse return null;
        const changes = [_]struct { label: []const u8, rate: f64 }{
            .{ .label = "/2", .rate = r.rate / 2 },
            .{ .label = "-1", .rate = r.rate - 1 },
            .{ .label = "+1", .rate = r.rate + 1 },
            .{ .label = "x2", .rate = r.rate * 2 },
        };
        var rates: [4]?Button = @splat(null);
        for (changes, &rates) |change, *b| {
            if (!(change.rate >= 0.01)) continue;
            const shown = @round(change.rate * 100) / 100;
            var words: std.ArrayList([]const u8) = .empty;
            try words.appendSlice(arena, r.item);
            try words.append(arena, try std.fmt.allocPrint(arena, "{d}", .{shown}));
            b.* = .{ .x = 0, .y = 0, .w = 0, .h = button_h, .label = try std.fmt.allocPrint(arena, "{s} ({d})", .{ change.label, shown }), .command = .{ .goal = words.items } };
        }
        return .{ .label = "", .command = .show, .rates = rates };
    }

    /// The play panel's rows as buttons, `pw` wide down the window's right.
    fn layRows(arena: Allocator, out: *std.ArrayList(Button), rows: []const PlayRow, w: f64, pw: f64) Allocator.Error!void {
        const x = w - pw - 12;
        var y: f64 = 12;
        for (rows) |r| {
            if (r.rates) |rates| {
                const bw = (pw - 3 * 6) / 4;
                for (rates, 0..) |maybe, k| if (maybe) |b| {
                    var placed = b;
                    placed.x = x + @as(f64, @floatFromInt(k)) * (bw + 6);
                    placed.y = y;
                    placed.w = bw;
                    try out.append(arena, placed);
                };
            } else {
                try out.append(arena, .{ .x = x, .y = y, .w = pw, .h = button_h, .label = r.label, .command = r.command, .primary = r.primary, .quiet = r.quiet });
            }
            y += button_h + 4;
        }
    }

    /// The play panel's rows on where the game stands: the tier and belt
    /// the state logs, and buttons that log one step up or down. A fresh
    /// game is tier 0 with Mk 1 belts; with nothing logged, fac plans as
    /// if everything were unlocked, and the row says so.
    fn gameRows(v: *const View, arena: Allocator, rows: anytype) Allocator.Error!void {
        const PanelRow = @typeInfo(@TypeOf(rows.items)).pointer.child;
        const tier_text = if (v.state_tier) |t| try std.fmt.allocPrint(arena, "tier {d}", .{t}) else "tier not set";
        const belt_text = if (v.state_belt) |b| try std.fmt.allocPrint(arena, "belt Mk {d}", .{b}) else "belt not set";
        const label = if (v.state_tier == null)
            try std.fmt.allocPrint(arena, "Game: {s}, {s}; fac plans as if all were unlocked", .{ tier_text, belt_text })
        else
            try std.fmt.allocPrint(arena, "Game: {s}, {s}", .{ tier_text, belt_text });
        try rows.append(arena, PanelRow{ .label = label, .command = .next, .quiet = true });
        var steps: [4]?Button = @splat(null);
        const Step = struct { label: []const u8, setting: []const u8, value: ?u8 };
        const tier = v.state_tier;
        const belt = v.state_belt;
        const all = [4]Step{
            .{ .label = "Tier -", .setting = "tier", .value = if (tier) |t| (if (t > 0) t - 1 else null) else null },
            .{ .label = "Tier +", .setting = "tier", .value = if (tier) |t| (if (t < max_tier) t + 1 else null) else 0 },
            .{ .label = "Belt -", .setting = "belt", .value = if (belt) |b| (if (b > 1) b - 1 else null) else null },
            .{ .label = "Belt +", .setting = "belt", .value = if (belt) |b| (if (b < max_belt) b + 1 else null) else 1 },
        };
        for (all, &steps) |step, *b| {
            const value = step.value orelse continue;
            const words = try arena.dupe([]const u8, &.{ step.setting, try std.fmt.allocPrint(arena, "{d}", .{value}) });
            b.* = .{ .x = 0, .y = 0, .w = 0, .h = button_h, .label = try std.fmt.allocPrint(arena, "{s} ({d})", .{ step.label, value }), .command = .{ .state = words } };
        }
        try rows.append(arena, PanelRow{ .label = "", .command = .show, .rates = steps });
    }

    /// The highest milestone tier and the fastest belt the game has.
    const max_tier = 9;
    const max_belt = 6;

    /// The button under a pixel, when one is there.
    pub fn buttonAt(v: *const View, arena: Allocator, px: f64, py: f64) Allocator.Error!?Button {
        const x = px / v.ui;
        const y = py / v.ui;
        for (try v.buttons(arena)) |b| {
            if (x >= b.x and y >= b.y and x < b.x + b.w and y < b.y + b.h) return b;
        }
        return null;
    }

    /// How wide a button's label draws: the font is 8 points a sign.
    fn textW(text: []const u8) f64 {
        const n = std.unicode.utf8CountCodepoints(text) catch text.len;
        return @as(f64, @floatFromInt(n)) * 8;
    }

    /// Puts `next` in `arena`'s place and frees what `arena` held. What the
    /// view draws is laid into new memory and swapped in only once fac has
    /// answered, so a window that draws while fac runs on another thread
    /// (`session.Background`) draws the last answer whole, never one half
    /// gone; whatever pointed into the old memory is set again at once.
    pub fn swap(arena: *std.heap.ArenaAllocator, next: std.heap.ArenaAllocator) void {
        arena.deinit();
        arena.* = next;
    }

    pub const Result = struct { code: u8, stdout: []const u8, stderr: []const u8 };

    /// Runs one fac command, with `--json` and `--state`.
    pub fn runFac(v: *View, arena: Allocator, words: []const []const u8) !Result {
        var args: std.ArrayList([:0]const u8) = .empty;
        for (words) |word| try args.append(arena, try arena.dupeSentinel(u8, word, 0));
        try args.append(arena, "--json");
        if (v.state_path) |path| {
            try args.append(arena, "--state");
            try args.append(arena, try arena.dupeSentinel(u8, path, 0));
        }
        var stdout: Writer.Allocating = .init(arena);
        var stderr: Writer.Allocating = .init(arena);
        const code = try v.fac.run(arena, args.items, &stdout.writer, &stderr.writer);
        return .{ .code = code, .stdout = stdout.written(), .stderr = stderr.written() };
    }

    /// Keeps a message until the scene changes.
    pub fn keep(v: *View, text: []const u8) Allocator.Error![]const u8 {
        return v.scene_arena.allocator().dupe(u8, text);
    }

    /// Sets the factory's origin and works out the nodes in reach.
    pub fn setOrigin(v: *View, origin: ?map_point.MapPoint) void {
        v.origin = origin;
        v.updateReach();
    }

    /// How many nodes are in reach.
    pub fn reachCount(v: View) usize {
        var count: usize = 0;
        for (v.in_reach) |in| count += @intFromBool(in);
        return count;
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
            // `scene floor` alone goes inside the picked factory of the
            // world; with none picked the map stays, and says how to get a
            // floor.
            .scene => |s| if (s.kind == .floor and s.args.len == 0) try v.enter(null) else try v.setScene(s.kind, s.args),
            .camera_top => {
                v.camera.goal.yaw = 0;
                v.camera.goal.pitch = camera.max_pitch;
            },
            .camera_fit => v.fit(),
            .camera_iso => {
                v.camera.goal.ortho = true;
                v.camera.goal.yaw = camera.iso_yaw;
                v.camera.goal.pitch = camera.iso_pitch;
            },
            .camera_persp => v.camera.goal.ortho = false,
            .camera_orbit => |o| {
                v.camera.goal.yaw = o.yaw;
                v.camera.goal.pitch = std.math.clamp(o.pitch, camera.min_pitch, camera.max_pitch);
            },
            .camera_dist => |d| {
                const range = v.zoomRange();
                v.camera.goal.distance = std.math.clamp(d, range[0], range[1]);
            },
            .camera_look => |p| v.camera.goal.target = switch (v.scene) {
                // On the terrain, the camera looks at the ground there.
                .map => if (v.onGround()) |g| camera.toRender(p.x, p.y, @intFromFloat(@round(g.at(@as(f64, @floatFromInt(p.x)) / 100, @as(f64, @floatFromInt(p.y)) / 100) * 100))) else camera.toRender(p.x, p.y, 0),
                .floor => .{ @floatFromInt(p.x), -@as(f64, @floatFromInt(p.y)), 0 },
            },
            // The mouse turns the view the way it goes, as a game's does: a
            // drag right turns to look right (yaw up, `camera.dragTurn`),
            // a drag down tips the view to look further down.
            .drag => |d| {
                const turn = camera.dragTurn(d.dx, d.dy);
                v.camera.orbit(turn[0], turn[1]);
            },
            .pan => |d| v.camera.pan(d.dx, d.dy, @floatFromInt(v.height)),
            .scroll => |ticks| {
                const range = v.zoomRange();
                v.camera.zoom(std.math.pow(f64, 0.85, ticks), range[0], range[1]);
            },
            .click => |p| try v.click(p.x, p.y, p.move or p.place),
            .origin => |p| v.setOrigin(p),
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
            .factory, .enter, .leave, .floors => try v.worldCommand(c),
            .line, .car, .simulate, .line_drop, .line_extend, .via, .trains, .lines_tool, .line_drag => try v.lineCommand(c),
            .terrain => |on| {
                v.terrain = on;
                v.laid_rails = null;
                v.message = if (v.ground == null) "this window has no terrain to draw" else if (on) "terrain on: factories and nodes stand on the ground" else "terrain off: the flat map";
            },
            .goal, .pass, .import, .@"export", .byproduct, .in, .out, .pack, .place, .stand, .turn, .turn_toward, .toward, .undo, .scout, .pick, .plan, .select, .drop, .save_design, .commit, .show, .help, .built, .sheet, .state, .next, .goals, .guide => v.message = "only a session takes this: fac map or fac design",
        }
        return .none;
    }

    /// Parses and does one line, as a script's.
    pub fn applyLine(v: *View, arena: Allocator, line: []const u8, out: *Writer) !Effect {
        return v.apply(try command.parse(arena, line), out);
    }

    /// Shows the map, or the floor of `fac layout floor <args>`, framed.
    pub fn setScene(v: *View, kind: Scene, args: []const []const u8) !void {
        try v.layOut(kind, args);
        v.fit();
    }

    /// As `setScene`, but the camera stays: a design's floor laid out
    /// again after a decision.
    /// The scene drawn last stays until fac answers (`swap`).
    pub fn layOut(v: *View, kind: Scene, args: []const []const u8) !void {
        var next: std.heap.ArenaAllocator = .init(v.gpa);
        errdefer next.deinit();
        const a = next.allocator();
        var floor: ?Floor = null;
        var message: []const u8 = "";
        if (kind == .floor and args.len == 0) {
            message = "scene floor needs goals, such as 'scene floor rip 5'";
        } else if (kind == .floor) {
            var words: std.ArrayList([]const u8) = .empty;
            try words.appendSlice(a, &.{ "layout", "floor" });
            for (args) |arg| try words.append(a, try a.dupe(u8, arg));
            const result = try v.runFac(a, words.items);
            if (floor_scene.decode(a, result.code, result.stdout, result.stderr)) |answer| {
                floor = .{ .args = words.items, .answer = answer };
                if (answer == .failure) message = answer.failure.message;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Malformed => message = "fac layout floor gave JSON the view cannot read",
            }
        }
        swap(&v.scene_arena, next);
        v.message = message;
        v.floor = floor;
        v.selected = null;
        v.inside = null;
        v.scene = kind;
    }

    /// Takes the factory off the map.
    pub fn clearFactory(v: *View, note: []const u8) void {
        _ = v.factory_arena.reset(.retain_capacity);
        v.factory = null;
        v.factory_note = note;
    }

    /// Lays the factory out on the map, turned `degrees`: fac lays the
    /// floor out (`layout floor <floor_args>`) and picks the plan's nodes
    /// (`plan <plan_args>`), both as if the player stood at the origin, which
    /// logs nothing. The box stands at `stand`, or at the origin; where it
    /// stands does not change which nodes are picked. The box and its lines
    /// are drawn from what fac answers; a failure of either says why in
    /// `factory_note`.
    /// With a transport line in the args (`--toward`), the box stands on
    /// it instead (`ghost.Ghost.standOnLine`): `stand` and `degrees` give way.
    /// The factory laid out last stays until fac answers (`swap`).
    pub fn layFactory(v: *View, floor_args: []const []const u8, plan_args: []const []const u8, stand: ?map_point.MapPoint, degrees: u16) !void {
        const origin = v.origin orelse return v.clearFactory("no place yet: click the map to place the factory");
        var next: std.heap.ArenaAllocator = .init(v.gpa);
        errdefer next.deinit();
        const laid = try v.layGhost(next.allocator(), origin, floor_args, plan_args, stand, degrees);
        swap(&v.factory_arena, next);
        v.factory = laid.ghost;
        v.factory_note = laid.note;
    }

    /// A factory laid out at `origin` as `layFactory` lays one, in `a`:
    /// its box, or null with why in `note`.
    pub fn layGhost(v: *View, a: Allocator, origin: map_point.MapPoint, floor_args: []const []const u8, plan_args: []const []const u8, stand: ?map_point.MapPoint, degrees: u16) !struct { ghost: ?ghost.Ghost, note: []const u8 } {
        var note: []const u8 = "";
        const at = try a.print("{f}", .{origin});
        var words: std.ArrayList([]const u8) = .empty;
        try words.appendSlice(a, &.{ "layout", "floor" });
        try words.appendSlice(a, floor_args);
        try words.appendSlice(a, &.{ "--origin", at });
        try words.appendSlice(a, v.packWordsAfter(floor_args));
        const laid = try v.runFac(a, words.items);
        const answer = floor_scene.decode(a, laid.code, laid.stdout, laid.stderr) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => return .{ .ghost = null, .note = "fac layout floor gave JSON the view cannot read" },
        };
        const floor = switch (answer) {
            .floor => |floor| floor,
            .failure => |failure| return .{ .ghost = null, .note = failure.message },
        };
        words.clearRetainingCapacity();
        try words.append(a, "plan");
        try words.appendSlice(a, plan_args);
        try words.appendSlice(a, &.{ "--origin", at });
        const planned = try v.runFac(a, words.items);
        const answer_plan = ghost.decodePlan(a, planned.code, planned.stdout, planned.stderr) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => blk: {
                note = "fac plan gave JSON the view cannot read";
                break :blk ghost.Planned{ .sites = &.{}, .line = null };
            },
        };
        const sites = answer_plan.sites;
        // With no radius logged fac assumes nodes, so there is nothing to
        // project: say what to do rather than show buses with no lines.
        if (sites.len == 0 and floor.inputs.len > 0 and note.len == 0) {
            note = "the plan picks no nodes here: set a radius ('radius <m>', then 'save') so fac picks nodes in reach";
        }
        const laid_out: ghost.Ghost = .{
            .floor = floor,
            .sites = sites,
            .misfit = if (floor.fits) "" else answer_plan.misfit,
            .fixes = if (floor.fits) &.{} else answer_plan.fixes,
            .center = .{ @as(f64, @floatFromInt((stand orelse origin).x)) / 100, @as(f64, @floatFromInt((stand orelse origin).y)) / 100 },
            .degrees = degrees % 360,
            .line = answer_plan.line,
        };
        return .{ .ghost = if (answer_plan.line) |l| laid_out.standOnLine(l.from, l.toward) else laid_out, .note = note };
    }

    /// Frames the whole scene from above, north up: on the map, every
    /// factory and the origin's reach, else the whole map.
    pub fn fit(v: *View) void {
        if (v.scene == .map) return v.frameBox(v.mapBounds() orelse v.sceneBounds(), 1.3, 200);
        const box = v.sceneBounds();
        const center: Vec3 = .{ (box[0][0] + box[1][0]) / 2, (box[0][1] + box[1][1]) / 2, 0 };
        const w = box[1][0] - box[0][0];
        const h = box[1][1] - box[0][1];
        const aspect = @as(f64, @floatFromInt(v.width)) / @as(f64, @floatFromInt(v.height));
        // Clear of the HUD's panel: the floor's middle at the middle of
        // what the panel leaves. With no panel, the meters a pixel are
        // 1.3 times what the floor needs of the window.
        const free = v.freeRect();
        const per_pixel = 1.3 * @max(w / free.w, h / free.h);
        const half = per_pixel * @as(f64, @floatFromInt(v.height)) / 2;
        const ortho = v.camera.goal.ortho;
        v.camera.goal = .{
            .target = if (ortho) center else .{ center[0] - free.dx * per_pixel, center[1] + free.dy * per_pixel / @sin(camera.radians(55)), 0 },
            .yaw = 0,
            .pitch = 55,
            .distance = @max(half / @tan(camera.radians(v.camera.fov_y) / 2), 10),
            .ortho = ortho,
        };
        if (ortho) {
            // Isometric: frame the floor's corners as the view will turn
            // them, with room above it for the machines.
            v.camera.goal.yaw = camera.iso_yaw;
            v.camera.goal.pitch = camera.iso_pitch;
            var probe: camera.Camera = .init(v.camera.goal);
            probe.now.distance = 1;
            // On a 2 by 2 screen at distance 1, a pixel is a unit of the
            // view's own coordinates, so how far a corner lands from the
            // middle (1/2, 1/2) is the distance it needs, before the aspect.
            // (An orthographic view sees behind its eye, so none is lost.)
            var ex: f64 = 0;
            var ey: f64 = 0;
            for ([_]f64{ box[0][0], box[1][0] }) |x| for ([_]f64{ box[0][1], box[1][1] }) |y| for ([_]f64{ 0, 12 }) |z| {
                const p = probe.project(.{ x, y, z }, 2, 2) orelse continue;
                ex = @max(ex, @abs(p[0] - 0.5));
                ey = @max(ey, @abs(p[1] - 0.5));
            };
            v.camera.goal.distance = @max(@max(ex / aspect, ey) * 1.1, 10);
        }
    }

    /// What the HUD's panel leaves of the window, in pixels: the wider of
    /// the strip right of it and the band below it, as its size and how far
    /// its middle is right of and below the window's.
    pub fn freeRect(v: View) struct { w: f64, h: f64, dx: f64, dy: f64 } {
        const w: f64 = @floatFromInt(v.width);
        const h: f64 = @floatFromInt(v.height);
        const cw = std.math.clamp(v.covered[0], 0, w * 0.8);
        const ch = std.math.clamp(v.covered[1], 0, h * 0.8);
        if (cw == 0 or ch == 0) return .{ .w = w, .h = h, .dx = 0, .dy = 0 };
        if ((w - cw) * h >= w * (h - ch)) return .{ .w = w - cw, .h = h, .dx = cw / 2, .dy = 0 };
        return .{ .w = w, .h = h - ch, .dx = 0, .dy = ch / 2 };
    }

    /// Frames a box of the drawing frame from above, north up, `margin`
    /// times its size and at least `least` meters across, in what the HUD's
    /// panel leaves of the window. On the terrain, the camera looks at the
    /// ground under the box's middle.
    pub fn frameBox(v: *View, box: [2]Vec3, margin: f64, least: f64) void {
        const free = v.freeRect();
        const bw = @max(box[1][0] - box[0][0], least);
        const bh = @max(box[1][1] - box[0][1], least);
        const per_pixel = margin * @max(bw / free.w, bh / free.h);
        const half = per_pixel * @as(f64, @floatFromInt(v.height)) / 2;
        const center: Vec3 = .{ (box[0][0] + box[1][0]) / 2, (box[0][1] + box[1][1]) / 2, 0 };
        const z = if (v.onGround()) |g| g.at(center[0], -center[1]) else 0;
        v.camera.goal = .{
            // The box's middle at the free rect's: the target is as far
            // the other way.
            .target = .{ center[0] - free.dx * per_pixel, center[1] + free.dy * per_pixel, z },
            .yaw = 0,
            .pitch = camera.max_pitch,
            .distance = @max(half / @tan(camera.radians(v.camera.fov_y) / 2), 10),
            .ortho = v.camera.goal.ortho,
        };
    }

    /// The map's things in the drawing frame: every factory, built,
    /// committed or planned, and the origin's reach; null with none.
    fn mapBounds(v: *View) ?[2]Vec3 {
        var lo: Vec3 = .{ std.math.inf(f64), std.math.inf(f64), 0 };
        var hi: Vec3 = .{ -std.math.inf(f64), -std.math.inf(f64), 0 };
        if (v.origin) |o| {
            const r = @as(f64, @floatFromInt(v.radius_cm)) / 100;
            const p = camera.toRender(o.x, o.y, 0);
            grow(&lo, &hi, .{ p[0] - r, p[1] - r, 0 });
            grow(&lo, &hi, .{ p[0] + r, p[1] + r, 0 });
        }
        if (v.world) |w| for (w.factories) |wf| {
            if (wf.ghost) |g| {
                for (g.corners()) |corner| grow(&lo, &hi, .{ corner[0], -corner[1], 0 });
            } else if (wf.place) |p| grow(&lo, &hi, .{ p[0], -p[1], 0 });
        };
        for (v.planned) |p| if (p.ghost) |g| for (g.corners()) |corner| grow(&lo, &hi, .{ corner[0], -corner[1], 0 });
        if (v.factory) |g| for (g.corners()) |corner| grow(&lo, &hi, .{ corner[0], -corner[1], 0 });
        if (lo[0] > hi[0]) return null;
        return .{ lo, hi };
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

    /// On the map, a click picks the factory there, or sets the origin
    /// where the pixel meets the ground when there is none yet; moving an
    /// origin that stands takes `move` (a Ctrl-click). On a floor, it
    /// selects what is there.
    fn click(v: *View, px: f64, py: f64, move: bool) !void {
        var scratch: std.heap.ArenaAllocator = .init(v.gpa);
        defer scratch.deinit();
        if (try v.buttonAt(scratch.allocator(), px, py)) |b| switch (b.command) {
            .factory, .enter, .leave, .floors => return v.worldCommand(b.command),
            else => {},
        };
        switch (v.scene) {
            .map => {
                const point = v.pickMap(px, py) orelse return;
                // A factory of the world under the click is picked.
                if (v.factoryAt(point)) |n| return v.pickFactory(n);
                if (v.origin != null and !move) {
                    v.picked = null;
                    v.message = "nothing moves; ctrl-click moves the origin here";
                    return;
                }
                v.setOrigin(point);
                v.message = "";
            },
            .floor => v.select(px, py),
        }
    }

    /// The map point under a pixel, in whole centimeters; null with
    /// `message` saying why when there is none.
    pub fn pickMap(v: *View, px: f64, py: f64) ?map_point.MapPoint {
        return switch (v.mapAt(px, py)) {
            .point => |p| p,
            .no_ground => {
                v.message = "that pixel does not meet the ground";
                return null;
            },
            .off_map => {
                v.message = "that point is off the map";
                return null;
            },
        };
    }

    /// The pixel a map point shows at, on the ground where there is one:
    /// what a script's `mouse` aims at.
    pub fn pixelOf(v: *const View, p: map_point.MapPoint) ?[2]f64 {
        const x_m = @as(f64, @floatFromInt(p.x)) / 100;
        const y_m = @as(f64, @floatFromInt(p.y)) / 100;
        const z = if (v.onGround()) |g| g.at(x_m, y_m) else 0;
        return v.camera.project(camera.toRender(p.x, p.y, @intFromFloat(@round(z * 100))), @floatFromInt(v.width), @floatFromInt(v.height));
    }

    /// The middle of a factory's box on the map.
    pub fn factoryPoint(v: *const View, number: u32) ?map_point.MapPoint {
        const f = v.worldFactory(number) orelse return null;
        const g = f.ghost orelse return null;
        return .{ .x = @intFromFloat(@round(g.center[0] * 100)), .y = @intFromFloat(@round(g.center[1] * 100)) };
    }

    /// A point on the track of leg `leg` of line `line`, the middle of its
    /// way: where a script's `mouse` takes hold of it.
    pub fn legPoint(v: *View, line: u32, leg: u32) ?map_point.MapPoint {
        const n = v.rails() orelse return null;
        const k = for (v.chosen.items, 0..) |c, i| {
            if (c.number == line) break i;
        } else return null;
        var seen: u32 = 0;
        for (n.legs) |l| {
            if (l.line != k) continue;
            seen += 1;
            if (seen != leg or l.steps.len == 0) continue;
            const m = for (l.steps[l.steps.len / 2 ..]) |st| switch (st) {
                .straight => |t| break t.at.middle(),
                .corner => {},
            } else return null;
            return .{ .x = @intFromFloat(@round(m[0] * 100)), .y = @intFromFloat(@round(m[1] * 100)) };
        }
        return null;
    }

    /// What is under a pixel on the map: a point, or why there is none.
    pub const MapAt = union(enum) { point: map_point.MapPoint, no_ground, off_map };

    /// The map point under a pixel, changing nothing: the window's hint of
    /// what a click will do asks it every frame.
    pub fn mapAt(v: *const View, px: f64, py: f64) MapAt {
        var hit = v.camera.pick(px, py, @floatFromInt(v.width), @floatFromInt(v.height), v.camera.goal.target[2]) orelse return .no_ground;
        // On the terrain, the ray meets the ground where it stands: a few
        // steps from the plane at the camera's target to the plate there.
        if (v.onGround()) |g| for (0..4) |_| {
            const z = g.at(hit[0], -hit[1]);
            hit = v.camera.pick(px, py, @floatFromInt(v.width), @floatFromInt(v.height), z) orelse break;
        };
        const cm = camera.fromRender(hit) orelse return .off_map;
        return .{ .point = .{ .x = cm[0], .y = cm[1] } };
    }

    /// What a click on a floor picked: a block, or an input or output where
    /// a belt meets the floor's side.
    pub const Selection = union(enum) {
        block: usize,
        input: usize,
        output: usize,
    };

    /// Selects the block under a pixel, or the input or output nearest it
    /// within two cells, and says what it is in `message`.
    pub fn select(v: *View, px: f64, py: f64) void {
        v.selected = null;
        if (v.laidFloor() == null) return;
        if (v.camera.pick(px, py, @floatFromInt(v.width), @floatFromInt(v.height), 0) == null) {
            v.message = "that pixel does not meet the floor";
            return;
        }
        v.selected = v.floorAt(px, py);
        v.message = v.selectionText() catch "";
    }

    /// What a click at a pixel on the floor would select, changing
    /// nothing: the block under it, or the input or output nearest it
    /// within two cells.
    pub fn floorAt(v: *const View, px: f64, py: f64) ?Selection {
        const f = v.laidFloor() orelse return null;
        const hit = v.camera.pick(px, py, @floatFromInt(v.width), @floatFromInt(v.height), 0) orelse return null;
        const cell: f64 = @floatFromInt(f.cell_m);
        // The floor's frame: cells, x east and y south.
        const cx = hit[0] / cell;
        const cy = -hit[1] / cell;
        var best: ?Selection = null;
        var best_d: f64 = 2.0 * 2.0;
        for ([_][]const floor_scene.Terminal{ f.inputs, f.outputs }, 0..) |list, side| {
            for (list, 0..) |t, index| {
                const at = t.at orelse continue;
                const dx = cx - (@as(f64, @floatFromInt(at.x)) + 0.5);
                const dy = cy - (@as(f64, @floatFromInt(at.y)) + 0.5);
                if (dx * dx + dy * dy < best_d) {
                    best_d = dx * dx + dy * dy;
                    best = if (side == 0) .{ .input = index } else .{ .output = index };
                }
            }
        }
        if (best == null) for (f.blocks, 0..) |b, index| {
            const x0: f64 = @floatFromInt(b.at.x);
            const y0: f64 = @floatFromInt(b.at.y);
            if (cx >= x0 and cy >= y0 and cx < x0 + @as(f64, @floatFromInt(b.at.width)) and cy < y0 + @as(f64, @floatFromInt(b.at.height))) best = .{ .block = index };
        };
        return best;
    }

    /// The selection in words, kept with the scene.
    pub fn selectionText(v: *View) Allocator.Error![]const u8 {
        const f = v.laidFloor() orelse return "";
        const a = v.scene_arena.allocator();
        const s = v.selected orelse return "nothing there: click a block, or an input or output on the floor's edge";
        return switch (s) {
            .block => |i| blk: {
                const b = f.blocks[i];
                break :blk try a.print("block {s}: {d} x {s} at {s}%", .{ b.label, b.machines, b.machine.name, exact(a, b.clock_percent_fraction) });
            },
            .input => |i| blk: {
                const t = f.inputs[i];
                break :blk try a.print("input: {s} {s} per minute on the {s} side{s}", .{ exact(a, t.per_minute_fraction), t.item.name, f.in, if (t.passed_per_minute > 0) ", passing what the plan does not use" else "; P passes what the plan does not use, when it is raw" });
            },
            .output => |i| blk: {
                const t = f.outputs[i];
                break :blk try a.print("output: {s} {s} per minute on the {s} side{s}", .{ exact(a, t.per_minute_fraction), t.item.name, f.out, if (t.passed_per_minute > 0) " (passed)" else if (t.surplus) " (surplus)" else "" });
            },
        };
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
            if (result.code == exit_ok and std.mem.eql(u8, event[0], "origin")) v.state_origin = o;
            const text = if (result.code == exit_ok) try loggedOf(a, result.stdout) else messageOf(a, result.stderr);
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
            /// How fac placed its blocks (`--pack`).
            placed_by: []const u8 = "",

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
                    d.placed_by = laid.placed_by;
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
                .ortho = v.camera.now.ortho,
                .settled = v.camera.settled(),
            },
            .origin = if (v.origin) |o| try a.print("{f}", .{o}) else null,
            .radius_m = @as(f64, @floatFromInt(v.radius_cm)) / 100,
            .in_reach = reach.items,
            .floor = floor_dump,
            .picked = v.picked,
            .inside = v.inside,
            .factory = try v.factoryDump(a),
            .selected = v.selected_planned,
            .planned = try v.plannedDump(a),
            .world = try v.worldDump(a),
            .scout = try v.scoutDump(a),
            .message = v.message,
        }, .{}, out);
    }

    /// A box on the map as `dump` shows it: its middle, its size, and its
    /// turn, in meters in the game's frame (x east, y south).
    const MapBoxDump = struct { center_m: [2]f64, width_m: f64, height_m: f64, degrees: u16, line_m: ?f64, stations: usize };

    fn boxDump(g: ghost.Ghost) MapBoxDump {
        return .{
            .center_m = .{ @round(g.center[0] * 100) / 100, @round(g.center[1] * 100) / 100 },
            .width_m = g.widthM(),
            .height_m = g.heightM(),
            .degrees = g.degrees,
            .line_m = if (g.line) |l| l.length_m else null,
            .stations = if (g.line) |l| l.stations.len else 0,
        };
    }

    const WorldDump = struct { note: []const u8, factories: []const Row = &.{}, balance: world_scene.Balance = .{}, lines: []const RailLegDump = &.{}, trains: []const TrainDump = &.{} };
    /// A line the operator drew, as the simulation ran it: its stops, its
    /// round trip, what each car does where, and what failed.
    const TrainDump = struct {
        line: u32,
        stops: []const u32,
        trains: u8,
        via: []const Via,
        round_trip_s: u64,
        cars: []const traffic.Assign,
        problems: []const ProblemDump,
    };
    const ProblemDump = struct { kind: traffic.Kind, says: []const u8, factory: u32, car: u8, item: []const u8, item_name: []const u8, first_trip: u32, trips: u32, fills_in_trips: u32, waited_s: u64 };

    /// An item's name, by its key; the key itself for one not in the data.
    fn itemName(v: View, key: []const u8) []const u8 {
        for (v.data.items) |it| if (std.mem.eql(u8, it.key, key)) return it.name;
        return key;
    }

    fn trainsDump(v: *View, a: Allocator) ![]const TrainDump {
        const rows = try a.alloc(TrainDump, v.chosen.items.len);
        var n: usize = 0;
        for (v.chosen.items, 0..) |choice, k| {
            const line = (try v.trafficLine(a, k)) orelse continue;
            const found = try traffic.simulate(a, line);
            const problems = try a.alloc(ProblemDump, found.len);
            for (problems, found) |*p, f| p.* = .{ .kind = f.kind, .says = f.kind.says(), .factory = f.factory, .car = f.car, .item = f.item, .item_name = v.itemName(f.item), .first_trip = f.first_trip, .trips = f.trips, .fills_in_trips = f.fills_in_trips, .waited_s = f.waited_s };
            rows[n] = .{ .line = choice.number, .stops = choice.stops, .trains = choice.trains, .via = choice.via.items, .round_trip_s = line.roundTripS(), .cars = choice.assigns.items, .problems = problems };
            n += 1;
        }
        return rows[0..n];
    }
    const Row = struct { number: u32, status: world_scene.Status, goals: []const u8, box: ?MapBoxDump, short: []const u8 = "", over: []const u8 = "", floor_top_m: ?i32 = null, ground_low_m: ?i32 = null, pack: ?command.Placer = null, placed_by: []const u8 = "" };
    /// A leg of the world's line, from one factory's station to the next:
    /// how long, its turns, segments, and ramps, and the first rule it
    /// breaks, if any (`rail.check`).
    const RailLegDump = struct {
        line: usize,
        from: u32,
        to: u32,
        routed: bool,
        level: bool,
        length_m: f64,
        turns: usize,
        segments: usize,
        ramps_12_5: usize,
        ramps_25: usize,
        broken: ?[]const u8,
    };

    fn railLegsDump(v: *View, a: Allocator) ![]const RailLegDump {
        const n = v.rails() orelse return &.{};
        const terrain: network.Terrain = .{ .plates = v.onGround() };
        const blocked = try a.alloc(rail.Rect, n.floors.len + n.stations.len);
        for (n.floors, blocked[0..n.floors.len]) |f, *r| r.* = f.box;
        for (n.stations, blocked[n.floors.len..]) |s, *r| r.* = s.rect();
        const rows = try a.alloc(RailLegDump, n.legs.len);
        for (rows, n.legs) |*row, leg| {
            var turns: usize = 0;
            var r1: usize = 0;
            var r2: usize = 0;
            for (leg.steps) |s| switch (s) {
                .corner => turns += 1,
                .straight => |t| switch (@abs(t.to - t.from)) {
                    0 => {},
                    1 => r1 += 1,
                    else => r2 += 1,
                },
            };
            const why = rail.check(terrain, blocked, n.stations[leg.from], n.stations[leg.to], leg);
            row.* = .{
                .line = v.lineNumber(leg.line),
                .from = n.floors[leg.from].number,
                .to = n.floors[leg.to].number,
                .routed = leg.routed,
                .level = leg.level,
                .length_m = leg.lengthM(),
                .turns = turns,
                .segments = leg.segments.len,
                .ramps_12_5 = r1,
                .ramps_25 = r2,
                .broken = if (why) |b| @tagName(b.rule) else null,
            };
        }
        return rows;
    }
    const PlannedDump = struct { number: usize, goals: []const u8, box: ?MapBoxDump, placed_by: []const u8 = "" };

    /// The world as `dump` shows it: each factory, its status, goals, and
    /// box; none until read, with `note` saying why.
    fn worldDump(v: *View, a: Allocator) !WorldDump {
        const w = v.world orelse return .{ .note = v.world_note };
        const rows = try a.alloc(Row, w.factories.len);
        const laid = v.rails();
        for (rows, w.factories) |*row, f| {
            const fl = if (laid) |n| n.floorOf(f.number) else null;
            row.* = .{ .number = f.number, .status = f.status, .goals = f.goals, .box = if (f.ghost) |g| boxDump(g) else null, .short = f.short, .over = f.over, .floor_top_m = if (fl) |x| x.top else null, .ground_low_m = if (fl) |x| x.low else null, .pack = f.pack, .placed_by = if (f.ghost) |g| g.floor.placed_by else "" };
        }
        return .{ .note = v.world_note, .factories = rows, .balance = w.balance, .lines = try v.railLegsDump(a), .trains = try v.trainsDump(a) };
    }

    /// The planned factories not selected, as `dump` shows them.
    fn plannedDump(v: *View, a: Allocator) ![]const PlannedDump {
        const rows = try a.alloc(PlannedDump, v.planned.len);
        for (rows, v.planned) |*row, p| row.* = .{ .number = p.number, .goals = p.goals, .box = if (p.ghost) |g| boxDump(g) else null, .placed_by = if (p.ghost) |g| g.floor.placed_by else "" };
        return rows;
    }

    /// The scout as `dump` shows it: what fac searched, how far the
    /// playback has come, and each candidate shown with how it stands.
    const ScoutDump = struct {
        goals: []const u8,
        near: ?[]const u8,
        within_m: ?f64,
        radius_m: f64,
        places: usize,
        places_shown: usize,
        done: bool,
        /// What the window shows now, every candidate found so far: its
        /// number in the order found, its rank once done, and whether it
        /// stands or what beat it.
        candidates: []const struct {
            number: usize,
            rank: ?usize,
            status: scout_scene.Status,
            beaten_by: ?usize,
            picked: bool,
            place: []const u8,
            toward: []const u8,
            cost_m: f64,
            length_m: f64,
            spur_m: f64,
            longest_spur_m: f64,
            stations: usize,
            nearest_factory_m: ?f64,
            fits: bool,
            binds: []const []const u8,
        },
    };

    fn scoutDump(v: *View, a: Allocator) !?ScoutDump {
        const sc = v.scout orelse return null;
        var rows: std.ArrayList(@typeInfo(@FieldType(ScoutDump, "candidates")).pointer.child) = .empty;
        for (sc.candidates, sc.status, sc.beaten_by) |cand, status, by| {
            if (status == .unseen) continue;
            try rows.append(a, .{
                .number = cand.number,
                .rank = sc.rankOf(cand.number),
                .status = status,
                .beaten_by = by,
                .picked = sc.picked == cand.number,
                .place = try a.print("{f}", .{cand.place}),
                .toward = try a.print("{f}", .{cand.toward}),
                .cost_m = cand.cost_m,
                .length_m = cand.line.length_m,
                .spur_m = cand.line.spur_m,
                .longest_spur_m = cand.longest_spur_m,
                .stations = cand.stations,
                .nearest_factory_m = cand.nearest_factory_m,
                .fits = cand.fits,
                .binds = cand.binds,
            });
        }
        return .{
            .goals = sc.goals,
            .near = if (sc.near) |n| try a.print("{f}", .{n}) else null,
            .within_m = sc.within_m,
            .radius_m = sc.radius_m,
            .places = sc.places,
            .places_shown = sc.places_shown,
            .done = sc.done(),
            .candidates = rows.items,
        };
    }

    /// What the scout says about itself, for the HUD, a line each.
    pub fn scoutLines(v: *View, arena: Allocator) ![]const []const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        const sc = v.scout orelse return lines.items;
        const where = if (sc.near) |n| try arena.print("within {d:.0} m of {f}", .{ sc.within_m orelse 0, n }) else "on the whole map";
        if (!sc.done()) {
            var standing: usize = 0;
            var beaten: usize = 0;
            for (sc.status) |st| switch (st) {
                .standing => standing += 1,
                .beaten => beaten += 1,
                .unseen => {},
            };
            try lines.append(arena, try arena.print("Scouting {s} {s}: place {d} of {d}; {d} standing, {d} beaten.", .{ sc.goals, where, sc.places_shown, sc.places, standing, beaten }));
            return lines.items;
        }
        try lines.append(arena, try arena.print("Scout {s} {s}: {d} places, {d} candidate{s} no other beats. 'pick <n>' takes one.", .{ sc.goals, where, sc.places, sc.ranked.len, if (sc.ranked.len == 1) "" else "s" }));
        // The best few: the rest are in 'dump' and the scout's answer, so
        // the list stays on the screen.
        const shown = @min(sc.ranked.len, max_hud_candidates);
        defer if (shown < sc.ranked.len) lines.append(arena, arena.print("  and {d} more: 'dump' lists them all", .{sc.ranked.len - shown}) catch "") catch {}; // the HUD only loses a line
        for (sc.ranked[0..shown], 1..) |k, rank| {
            const cand = sc.candidates[k];
            try lines.append(arena, try arena.print("  {d}{s} {f}: {d:.0} m line + {d:.0} m spurs, {d} station{s}, longest spur {d:.0} m{s}{s}", .{
                rank,
                if (sc.picked == k) " (picked)" else "",
                cand.place,
                cand.line.length_m,
                cand.line.spur_m,
                cand.stations,
                if (cand.stations == 1) "" else "s",
                cand.longest_spur_m,
                if (cand.nearest_factory_m) |d| try arena.print(", {d:.0} m from a factory", .{d}) else "",
                if (cand.fits) "" else try arena.print("; needs {s}", .{try std.mem.join(arena, ", ", cand.binds)}),
            }));
        }
        return lines.items;
    }

    /// The scout's candidates the HUD lists; the rest it counts.
    pub const max_hud_candidates = 6;

    /// The world in a few lines: how many factories, the power built, and
    /// each factory, latest last.
    pub fn worldLines(v: *View, arena: Allocator) ![]const []const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        const w = v.world orelse {
            if (v.world_note.len > 0) try lines.append(arena, try arena.print("World: {s}", .{v.world_note}));
            return lines.items;
        };
        if (w.factories.len == 0) return lines.items;
        var counts = [_]usize{ 0, 0, 0 };
        for (w.factories) |f| counts[@backingInt(f.status)] += 1;
        try lines.append(arena, try arena.print("World: {d} {s} ({d} built, {d} part built, {d} committed), {d:.2} MW built{s}.", .{
            w.factories.len,
            if (w.factories.len == 1) "factory" else "factories",
            counts[@backingInt(world_scene.Status.built)],
            counts[@backingInt(world_scene.Status.part_built)],
            counts[@backingInt(world_scene.Status.committed)],
            w.built_power_mw,
            if (w.power_mw) |mw| try arena.print(" of {d:.2} MW", .{mw}) else "",
        }));
        for (try balanceLines(arena, w.balance)) |line| try lines.append(arena, line);
        const shown = @min(w.factories.len, max_hud_factories);
        for (w.factories[w.factories.len - shown ..]) |f| try lines.append(arena, try arena.print("  {s}{d} {s}: {s}{s}{s}", .{
            if (v.picked == f.number) "> " else "",                             f.number,                  statusWord(f.status), f.goals,
            if (whyUndrawn(f)) |why| try arena.print(" ({s})", .{why}) else "", try balanceMark(arena, f),
        }));
        // A factory the map can't draw is named even when older than the six.
        for (w.factories[0 .. w.factories.len - shown]) |f| if (whyUndrawn(f)) |why| try lines.append(arena, try arena.print("  {d} {s}: {s} ({s})", .{ f.number, statusWord(f.status), f.goals, why }));
        if (shown < w.factories.len) try lines.append(arena, try arena.print("  and {d} more before them: 'show' lists them all", .{w.factories.len - shown}));
        return lines.items;
    }

    /// The world's factories the HUD lists, the latest; the rest it counts.
    pub const max_hud_factories = 6;

    /// The items a balance line names; the rest it counts.
    pub const max_balance_items = 5;

    /// The world's balance in a few lines: power against the budget, then
    /// what is short (make it elsewhere), what nothing processes, and the
    /// outputs no other factory takes.
    pub fn balanceLines(arena: Allocator, b: world_scene.Balance) ![]const []const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        const p = b.power;
        if (p.spare_mw) |spare| {
            try lines.append(arena, try arena.print("Power: {d:.2} MW {s} of {d:.2} MW ({d:.2} built, {d:.2} committed).", .{
                @abs(spare), if (spare < 0) "short" else "spare", p.budget_mw.?, p.built_mw, p.committed_mw,
            }));
        } else if (p.built_mw > 0 or p.committed_mw > 0) {
            try lines.append(arena, try arena.print("Power: {d:.2} MW built, {d:.2} committed; no budget set.", .{ p.built_mw, p.committed_mw }));
        }
        const Kind = struct { status: world_scene.Balance.Mark, label: []const u8 };
        for ([_]Kind{
            .{ .status = .short, .label = "Short, make it elsewhere" },
            .{ .status = .unprocessed, .label = "Over, nothing processes it" },
            .{ .status = .unused, .label = "Outputs no other factory takes" },
        }) |kind| {
            var parts: std.ArrayList([]const u8) = .empty;
            var more: usize = 0;
            for (b.items) |row| {
                if (row.status != kind.status) continue;
                if (parts.items.len == max_balance_items) {
                    more += 1;
                    continue;
                }
                const fluid = std.mem.eql(u8, row.unit, "m3");
                try parts.append(arena, try arena.print("{d} {s}{s}", .{ @abs(row.net_per_minute), if (fluid) "m3 of " else "", row.item.name }));
            }
            if (parts.items.len == 0) continue;
            if (more > 0) try parts.append(arena, try arena.print("and {d} more", .{more}));
            try lines.append(arena, try arena.print("{s}: {s} per minute.", .{ kind.label, try std.mem.join(arena, ", ", parts.items) }));
        }
        return lines.items;
    }

    /// ` · short Iron Plate · over Water`, or empty: a factory's part in
    /// the world's balance, for its line and its label on the map.
    pub fn balanceMark(arena: Allocator, f: world_scene.Factory) ![]const u8 {
        var mark: std.ArrayList(u8) = .empty;
        if (f.short.len > 0) try mark.print(arena, " \u{b7} short {s}", .{f.short});
        if (f.over.len > 0) try mark.print(arena, " \u{b7} over {s}", .{f.over});
        return mark.items;
    }

    /// Frames a circle of the map, `half_m` meters around `center`, from
    /// above, north up.
    pub fn frameArea(v: *View, center: map_point.MapPoint, half_m: f64) void {
        const ortho = v.camera.goal.ortho;
        v.camera.goal = .{
            .target = camera.toRender(center.x, center.y, 0),
            .yaw = 0,
            .pitch = camera.max_pitch,
            .distance = @max(half_m * 1.15 / @tan(camera.radians(v.camera.fov_y) / 2), 10),
            .ortho = ortho,
        };
    }

    /// The factory on the map as `dump` shows it: where its box stands, its
    /// sides as they stand now, and each bus with its nodes' spurs. Meters
    /// in the game's frame (x east, y south), to the centimeter.
    const FactoryDump = struct {
        turn_degrees: u16,
        center_m: [2]f64,
        width_m: f64,
        height_m: f64,
        fits: bool,
        in: []const u8,
        out: []const u8,
        /// Which way each side faces, in degrees clockwise from north.
        in_bearing_degrees: u16,
        out_bearing_degrees: u16,
        corners_m: [4][2]f64,
        outputs: []const struct { item: []const u8, at_m: [2]f64 },
        buses: []const struct {
            item: []const u8,
            per_minute: f64,
            from_m: [2]f64,
            to_m: [2]f64,
            nodes: usize,
            behind: usize,
            spur_total_m: f64,
            spurs: []const struct { id: []const u8, along_m: f64, across_m: f64, length_m: f64 },
        },
        /// Where the transport line comes in, the place with a line; null
        /// with none.
        ingress_m: ?[2]f64 = null,
        /// The transport line as fac's plan gave it (`transport`), in map
        /// meters; null with none. The trunk's `buses` are empty then.
        line: ?LineDump = null,
        /// How fac placed its blocks (`--pack`).
        placed_by: []const u8 = "",
        note: []const u8,
    };

    const LineDump = struct {
        from_m: [2]f64,
        toward_m: [2]f64,
        chosen: bool,
        length_m: f64,
        spur_m: f64,
        cost_m: f64,
        stations: []const struct {
            along_m: f64,
            at_m: [2]f64,
            joins: []const struct { id: []const u8, resource: []const u8, per_minute: f64, spur_m: f64 },
        },
        segments: []const struct {
            from_m: f64,
            to_m: f64,
            load: []const struct { item: []const u8, per_minute: f64 },
        },
    };

    fn lineDump(a: Allocator, l: ghost.Line) Allocator.Error!LineDump {
        const Station = @typeInfo(@FieldType(LineDump, "stations")).pointer.child;
        const Join = @typeInfo(@FieldType(Station, "joins")).pointer.child;
        const Segment = @typeInfo(@FieldType(LineDump, "segments")).pointer.child;
        const Load = @typeInfo(@FieldType(Segment, "load")).pointer.child;
        const stations = try a.alloc(Station, l.stations.len);
        for (stations, l.stations) |*row, station| {
            const joins = try a.alloc(Join, station.joins.len);
            for (joins, station.joins) |*j, join| j.* = .{ .id = join.id, .resource = join.resource.name, .per_minute = join.per_minute, .spur_m = join.spur_m };
            row.* = .{ .along_m = station.along_m, .at_m = round2(station.at), .joins = joins };
        }
        const segments = try a.alloc(Segment, l.segments.len);
        for (segments, l.segments) |*row, segment| {
            const load = try a.alloc(Load, segment.load.len);
            for (load, segment.load) |*x, y| x.* = .{ .item = y.item.name, .per_minute = y.per_minute };
            row.* = .{ .from_m = segment.from_m, .to_m = segment.to_m, .load = load };
        }
        return .{ .from_m = round2(l.from), .toward_m = round2(l.toward), .chosen = l.chosen, .length_m = l.length_m, .spur_m = l.spur_m, .cost_m = l.cost_m, .stations = stations, .segments = segments };
    }

    fn factoryDump(v: *View, a: Allocator) !?FactoryDump {
        const g = v.factory orelse {
            if (v.factory_note.len == 0) return null;
            return .{ .turn_degrees = 0, .center_m = .{ 0, 0 }, .width_m = 0, .height_m = 0, .fits = false, .in = "", .out = "", .in_bearing_degrees = 0, .out_bearing_degrees = 0, .corners_m = @splat(.{ 0, 0 }), .outputs = &.{}, .buses = &.{}, .note = v.factory_note };
        };
        const Out = @typeInfo(@FieldType(FactoryDump, "outputs")).pointer.child;
        const in_side = command.parseSide(g.floor.in) orelse .west;
        const out_side = command.parseSide(g.floor.out) orelse .east;
        var outputs: std.ArrayList(Out) = .empty;
        for (g.floor.outputs) |t| {
            const edge = g.port(out_side, t) orelse continue;
            try outputs.append(a, .{ .item = t.item.name, .at_m = round2(edge.at) });
        }
        const Bus = @typeInfo(@FieldType(FactoryDump, "buses")).pointer.child;
        const Spur = @typeInfo(@FieldType(Bus, "spurs")).pointer.child;
        var buses: std.ArrayList(Bus) = .empty;
        for (try g.buses(a)) |bus| {
            const spurs = try a.alloc(Spur, bus.spurs.len);
            for (spurs, bus.spurs) |*row, spur| row.* = .{ .id = spur.id, .along_m = round1(spur.along_m), .across_m = round1(spur.across_m), .length_m = round1(spur.length_m) };
            try buses.append(a, .{
                .item = bus.item.name,
                .per_minute = bus.per_minute,
                .from_m = round2(bus.from),
                .to_m = round2(bus.to),
                .nodes = bus.spurs.len,
                .behind = bus.behind,
                .spur_total_m = round1(bus.spur_total_m),
                .spurs = spurs,
            });
        }
        var corners: [4][2]f64 = undefined;
        for (&corners, g.corners()) |*out, corner| out.* = round2(corner);
        return .{
            .turn_degrees = g.degrees,
            .center_m = round2(g.center),
            .width_m = g.widthM(),
            .height_m = g.heightM(),
            .fits = g.floor.fits,
            .in = @tagName(g.sideNow(in_side)),
            .out = @tagName(g.sideNow(out_side)),
            .in_bearing_degrees = g.bearing(in_side),
            .out_bearing_degrees = g.bearing(out_side),
            .corners_m = corners,
            .outputs = outputs.items,
            .buses = buses.items,
            .ingress_m = if (g.line != null) if (g.ingressAt()) |at| round2(at) else null else null,
            .line = if (g.line) |l| try lineDump(a, l) else null,
            .placed_by = g.floor.placed_by,
            .note = v.factory_note,
        };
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
        return machineBoxesOf(f, arena);
    }

    /// Each machine on a floor as fac placed it, as `machineBoxes` gives
    /// them: the map draws every factory's floor this way.
    pub fn machineBoxesOf(f: floor_scene.Floor, arena: Allocator) Allocator.Error![]const MachineBox {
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
                for (try v.worldLines(arena)) |line| try lines.append(arena, line);
                for (try v.factoryLines(arena)) |line| try lines.append(arena, line);
                for (try v.scoutLines(arena)) |line| try lines.append(arena, line);
                const has_world = if (v.world) |w| w.factories.len > 0 else false;
                if (has_world) try lines.append(arena, if (v.planned.len == 0 and v.selected_planned == null)
                    "Click a factory to pick it, again (or Enter, M) to go inside; Tab the next factory."
                else
                    "Click a factory to pick it, again (or Enter, M) to go inside.");
                try lines.append(arena, "Left drag orbit, right drag pan, wheel zoom, [ ] radius, S log to state. ? lists every key, / types a command.");
            },
            .floor => {
                if (v.inside) |n| {
                    if (v.worldFactory(n)) |wf| try lines.append(arena, try arena.print("Inside {s}", .{try factoryText(arena, wf)}));
                } else if (v.floor) |f| try lines.append(arena, try arena.print("fac {s}", .{try std.mem.join(arena, " ", f.args)}));
                if (v.laidFloor()) |laid| {
                    const lifted = if (laid.ramps + laid.lifts > 0) try arena.print(", over {d} ramps and {d} lifts", .{ laid.ramps, laid.lifts }) else "";
                    try lines.append(arena, try arena.print("{d} x {d} m, {d} foundations, {d} blocks, {d} belts, {d} crossing{s}{s}{s}.", .{
                        laid.width * laid.cell_m, laid.height * laid.cell_m, laid.foundations, laid.blocks.len, laid.belts.len, laid.crossings, if (laid.crossings == 1) "" else "s", lifted, if (laid.fits) "" else ", does not fit",
                    }));
                    // The design's factory on the map says why, when it is this floor's.
                    if (!laid.fits) if (v.factory) |g| if (g.misfit.len > 0) try lines.append(arena, try arena.print("It {s}.", .{g.misfit}));
                    try lines.append(arena, try arena.print("In ({s}): {s}", .{ laid.in, try flowText(arena, laid.inputs) }));
                    try lines.append(arena, try arena.print("Out ({s}): {s}", .{ laid.out, try flowText(arena, laid.outputs) }));
                }
                try lines.append(arena, "Left drag orbit, right drag pan, wheel zoom, F fit, Esc or M map. ? lists every key, / types a command.");
            },
        }
        if (v.message.len > 0) try lines.append(arena, v.message);
        return lines.items;
    }

    /// The HUD's lines in brief, as the window shows them until H opens
    /// the rest, so the panel leaves the scene clear: its title; on a
    /// floor, the floor's size; the picked factory's line and the planned
    /// ones'; and a last line that says how to see the rest. `scene` is
    /// the scene the lines are of.
    pub fn hudBrief(arena: Allocator, scene: Scene, lines: []const []const u8) ![]const []const u8 {
        if (lines.len <= 1) return lines;
        var kept: std.ArrayList([]const u8) = .empty;
        var left: usize = 0;
        for (lines, 0..) |line, k| {
            const trimmed = std.mem.trimStart(u8, line, " ");
            const brief = k == 0 or (scene == .floor and k == 1) or
                std.mem.startsWith(u8, trimmed, "> ") or
                std.mem.startsWith(u8, trimmed, "Planned");
            if (brief) try kept.append(arena, line) else left += 1;
        }
        if (left > 0) try kept.append(arena, try arena.print("H shows {d} more line{s}: the reach, the world, the keys.", .{ left, if (left == 1) "" else "s" }));
        return kept.items;
    }

    /// What the factory on the map says about itself, a line each.
    fn factoryLines(v: *View, arena: Allocator) ![]const []const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        const g = v.factory orelse {
            if (v.factory_note.len > 0) try lines.append(arena, v.factory_note);
            return lines.items;
        };
        const in_side = command.parseSide(g.floor.in) orelse .west;
        const out_side = command.parseSide(g.floor.out) orelse .east;
        try lines.append(arena, try arena.print("Factory {d:.0} x {d:.0} m, turned {d} degrees: the input faces {d}, the output {d} (degrees clockwise from north){s}.", .{
            g.widthM(), g.heightM(), g.degrees, g.bearing(in_side), g.bearing(out_side), if (g.floor.fits or g.misfit.len > 0) "" else "; does not fit your state",
        }));
        // Why it does not fit, and fac's ways to make it fit.
        if (g.misfit.len > 0) try lines.append(arena, try arena.print("  It {s}.", .{g.misfit}));
        if (g.line) |l| {
            const toward: map_point.MapPoint = .{ .x = @intFromFloat(@round(l.toward[0] * 100)), .y = @intFromFloat(@round(l.toward[1] * 100)) };
            try lines.append(arena, try arena.print("  Line toward {f}{s}: {d:.2} m of line, {d:.2} m of spurs, {d} station{s}; the box stands on it, its input at the place.", .{
                toward, if (l.chosen) " (fac chose it)" else "", l.length_m, l.spur_m, l.stations.len, if (l.stations.len == 1) "" else "s",
            }));
            for (l.stations) |station| {
                if (station.joins.len == 0) continue;
                var parts: std.ArrayList([]const u8) = .empty;
                for (station.joins) |join| try parts.append(arena, try arena.print("{d} {s} ({d:.0} m spur)", .{ join.per_minute, join.resource.name, join.spur_m }));
                try lines.append(arena, try arena.print("  At {d:.0} m: on {s}", .{ station.along_m, try std.mem.join(arena, ", ", parts.items) }));
            }
        } else if (v.origin) |o| {
            const away = std.math.hypot(g.center[0] - @as(f64, @floatFromInt(o.x)) / 100, g.center[1] - @as(f64, @floatFromInt(o.y)) / 100);
            try lines.append(arena, try arena.print("  Stands {d:.0} m from the origin, which stays: its radius and nodes do not move with it.", .{away}));
        }
        for (try g.buses(arena)) |bus| {
            try lines.append(arena, try arena.print("  {s} lane: {d} node{s}, spurs {d:.0} m in all{s}", .{
                bus.item.name,                                         bus.spurs.len,
                if (bus.spurs.len == 1) "" else "s",                   bus.spur_total_m,
                if (bus.behind > 0) ", some behind the input" else "",
            }));
        }
        if (v.factory_note.len > 0) try lines.append(arena, v.factory_note);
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
    /// A label: `text` beside `at`, with `lead` before it in the accent (a
    /// block's letter), `heading` a dimmer line above it and `detail` one
    /// below. `anchor` says which end of the text sits at `at`.
    pub const Label = struct {
        at: Vec3,
        text: []const u8,
        lead: []const u8 = "",
        heading: []const u8 = "",
        detail: []const u8 = "",
        anchor: Anchor = .start,
        /// The item a port carries, by key, for its swatch.
        item: []const u8 = "",
        /// How far, in meters, what it names spreads from `at`; 0 for a
        /// point. A label steps aside once that is big on the screen, so
        /// a factory's floor up close is not written over.
        span_m: f64 = 0,

        pub const Anchor = enum { start, center, end };
    };

    /// How big a label's thing stands on the screen, in pixels: the most
    /// its span reaches from its middle, any way along the ground. 0 for a
    /// point, or when it cannot be seen.
    pub fn labelSpanPx(v: *const View, label: Label) f64 {
        if (label.span_m <= 0) return 0;
        const w: f64 = @floatFromInt(v.width);
        const h: f64 = @floatFromInt(v.height);
        const mid = v.camera.project(label.at, w, h) orelse return 0;
        var most: f64 = 0;
        for ([_][2]f64{ .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 }, .{ 0, -1 } }) |d| {
            const p = v.camera.project(.{ label.at[0] + d[0] * label.span_m, label.at[1] + d[1] * label.span_m, label.at[2] }, w, h) orelse continue;
            most = @max(most, std.math.hypot(p[0] - mid[0], p[1] - mid[1]));
        }
        return most;
    }

    /// A label steps aside once what it names reaches this far from its
    /// middle on the screen, in pixels: its floor is up close, and the
    /// chips and the HUD say which it is.
    pub const label_step_aside_px = 180.0;

    /// Whether a label is written over the scene: not once what it names
    /// is big on the screen (`label_step_aside_px`).
    pub fn labelShows(v: *const View, label: Label) bool {
        return v.labelSpanPx(label) < label_step_aside_px * v.ui;
    }

    /// What to write beside things in the scene.
    pub fn labels(v: *View, arena: Allocator) ![]const Label {
        var out: std.ArrayList(Label) = .empty;
        switch (v.scene) {
            .map => {
                if (v.origin) |o| try out.append(arena, .{ .at = camera.toRender(o.x, o.y, 0), .text = try arena.print("origin {f}", .{o}) });
                if (v.factory) |g| {
                    const in_side = command.parseSide(g.floor.in) orelse .west;
                    const out_side = command.parseSide(g.floor.out) orelse .east;
                    for (try g.buses(arena)) |bus| try out.append(arena, .{ .at = .{ bus.from[0], -bus.from[1], 10 }, .text = try arena.print("in {s}", .{bus.item.name}) });
                    if (g.line) |l| for (l.stations[@min(1, l.stations.len)..]) |station| {
                        try out.append(arena, .{ .at = .{ station.at[0], -station.at[1], 10 }, .text = try arena.print("station {d:.0} m", .{station.along_m}) });
                    };
                    for (g.floor.outputs) |t| {
                        const edge = g.port(out_side, t) orelse continue;
                        try out.append(arena, .{ .at = .{ edge.at[0], -edge.at[1], 10 }, .text = try arena.print("out {s}", .{t.item.name}) });
                    }
                    _ = in_side;
                }
                if (v.world) |w| for (w.factories) |f| {
                    // A box's label at its middle; with no floor, at the
                    // post on its place, saying why.
                    const at: [2]f64 = if (f.ghost) |g| g.center else f.place orelse continue;
                    // Short, its number and goals: the HUD (H) and the
                    // picked one's own label say the rest.
                    const picked = v.picked == f.number;
                    try out.append(arena, .{
                        .at = .{ at[0], -at[1], 14 },
                        .lead = if (picked) "> " else "",
                        .text = if (picked)
                            try arena.print("{d} {s}: {s}{s}{s}", .{ f.number, statusWord(f.status), f.goals, try balanceMark(arena, f), if (f.ghost == null) " (no floor)" else "" })
                        else
                            try arena.print("{d} {s}{s}", .{ f.number, f.goals, if (f.ghost == null) " (no floor)" else "" }),
                        .span_m = if (f.ghost) |g| std.math.hypot(g.widthM(), g.heightM()) / 2 else 0,
                    });
                };
                if (v.world) |w| for (try feedLinks(arena, w)) |l| {
                    const mid: [2]f64 = .{ (l.from[0] + l.to[0]) / 2, (l.from[1] + l.to[1]) / 2 };
                    try out.append(arena, .{ .at = .{ mid[0], -mid[1], 8 }, .text = try arena.print("{s}: {d} to {d}", .{ l.items, l.maker, l.taker }) });
                };
                for (v.planned) |p| {
                    const g = p.ghost orelse continue;
                    try out.append(arena, .{ .at = .{ g.center[0], -g.center[1], 14 }, .text = try arena.print("planned {d}: {s}", .{ p.number, p.goals }), .span_m = std.math.hypot(g.widthM(), g.heightM()) / 2 });
                }
                if (v.scout) |sc| for (sc.candidates, sc.status) |cand, status| {
                    if (status != .standing and sc.picked != cand.number) continue;
                    const at = camera.toRender(cand.place.x, cand.place.y, 0);
                    try out.append(arena, .{ .at = .{ at[0], at[1], 25 }, .text = if (sc.rankOf(cand.number)) |rank|
                        try arena.print("{d}: {d:.0} m{s}", .{ rank, cand.cost_m, if (sc.picked == cand.number) ", picked" else "" })
                    else
                        try arena.print("{d:.0} m", .{cand.cost_m}) });
                };
            },
            .floor => if (v.laidFloor()) |f| {
                const cell: f64 = @floatFromInt(f.cell_m);
                // On top of a block, at the middle of its machines: what it
                // makes after its letter, and what makes it below.
                const machines = try v.machineBoxes(arena);
                for (f.blocks, 0..) |b, index| {
                    var x = (@as(f64, @floatFromInt(b.at.x)) + @as(f64, @floatFromInt(b.at.width)) / 2) * cell;
                    var y = (@as(f64, @floatFromInt(b.at.y)) + @as(f64, @floatFromInt(b.at.height)) / 2) * cell;
                    var top: f64 = 0;
                    var lo: [2]f64 = .{ std.math.inf(f64), std.math.inf(f64) };
                    var hi: [2]f64 = .{ -std.math.inf(f64), -std.math.inf(f64) };
                    for (machines) |m| {
                        if (m.block != index) continue;
                        const min = cmToMeters3(m.box.min);
                        const max = cmToMeters3(m.box.max);
                        lo = .{ @min(lo[0], min[0]), @min(lo[1], min[1]) };
                        hi = .{ @max(hi[0], max[0]), @max(hi[1], max[1]) };
                        top = @max(top, max[2]);
                    }
                    if (top > 0) {
                        x = (lo[0] + hi[0]) / 2;
                        y = (lo[1] + hi[1]) / 2;
                    }
                    try out.append(arena, .{
                        .at = .{ x, -y, if (top > 0) top else 12 },
                        .lead = b.label,
                        .text = if (b.outputs.len > 0) b.outputs[0].item.name else b.recipe.name,
                        // The clock to a tenth, as a label has room for; the HUD
                        // gives it exactly when the block is picked.
                        .detail = try arena.print("{s} \u{d7}{d} \u{b7} {d}%", .{ b.machine.name, b.machines, @round(b.clock_percent * 10) / 10 }),
                        .anchor = .center,
                    });
                }
                // Beside each port, away from the floor: which way it goes,
                // then what crosses it.
                for ([_][]const floor_scene.Terminal{ f.inputs, f.outputs }, [_][]const u8{ f.in, f.out }, 0..) |list, side_name, side| {
                    const side_of = command.parseSide(side_name);
                    const anchor: Label.Anchor = if (side_of) |s| switch (s) {
                        .west => .end,
                        .east => .start,
                        .north, .south => .center,
                    } else .start;
                    for (list) |t| {
                        const at = t.at orelse continue;
                        try out.append(arena, .{
                            .at = .{ (@as(f64, @floatFromInt(at.x)) + 0.5) * cell, -(@as(f64, @floatFromInt(at.y)) + 0.5) * cell, 0 },
                            .heading = try arena.print("{s} \u{b7} {c}", .{ if (side == 0) "in" else "out", if (side_name.len > 0) std.ascii.toUpper(side_name[0]) else '?' }),
                            .text = try arena.print("{s} {s}{s}", .{ exact(arena, t.per_minute_fraction), t.item.name, if (t.passed_per_minute > 0) " \u{b7} pass" else if (t.surplus) " \u{b7} surplus" else "" }),
                            .anchor = anchor,
                            .item = t.item.key,
                        });
                    }
                }
            },
        }
        // On the terrain, the map's labels stand on the ground under them.
        if (v.scene == .map) if (v.onGround()) |g| for (out.items) |*label| {
            label.at[2] += g.at(label.at[0], -label.at[1]);
        };
        return out.items;
    }
};

/// What M, Enter, and `scene floor` alone say with no factory to go into.
pub const no_floor = "no factory picked to go inside: click one on the map, its chip, or Tab to the next, then M or Enter; or start one with 'plan <item> <rate>'";

/// Widens the box `lo`, `hi` to hold `p`.
fn grow(lo: *Vec3, hi: *Vec3, p: Vec3) void {
    for (0..2) |i| {
        lo[i] = @min(lo[i], p[i]);
        hi[i] = @max(hi[i], p[i]);
    }
}

fn round1(x: f64) f64 {
    return @round(x * 10) / 10;
}

fn round2(p: [2]f64) [2]f64 {
    return .{ @round(p[0] * 100) / 100, @round(p[1] * 100) / 100 };
}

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

/// A status as the HUD writes it.
pub fn statusWord(status: world_scene.Status) []const u8 {
    return switch (status) {
        .built => "built",
        .part_built => "part built",
        .committed => "committed",
    };
}

/// A line on the map from a factory to one that takes in what it makes
/// or leaves, as the world's balance pairs them: the items between the
/// two, by name. The map draws it between their places, so a factory
/// fed by another's output shows where that output comes from.
pub const FeedLink = struct {
    maker: u32,
    taker: u32,
    from: [2]f64,
    to: [2]f64,
    /// Every item between the two, by name: `Iron Plate, Screws`.
    items: []const u8,
};

/// Every maker and taker of an item, two factories apart, each pair once
/// with all its items, in the balance's item order. A factory with no
/// place has no line.
pub fn feedLinks(arena: Allocator, w: world_scene.World) Allocator.Error![]const FeedLink {
    const placeOf = struct {
        fn of(world: world_scene.World, number: u32) ?[2]f64 {
            for (world.factories) |f| if (f.number == number) {
                if (f.ghost) |g| return g.center;
                return f.place;
            };
            return null;
        }
    }.of;
    var links: std.ArrayList(FeedLink) = .empty;
    var names: std.ArrayList(std.ArrayList(u8)) = .empty;
    for (w.balance.items) |item| {
        if (item.status == .kept) continue;
        for (item.makers) |maker| for (item.takers) |taker| {
            if (maker == taker) continue;
            const k = for (links.items, 0..) |l, k| {
                if (l.maker == maker and l.taker == taker) break k;
            } else new: {
                const from = placeOf(w, maker) orelse continue;
                const to = placeOf(w, taker) orelse continue;
                try links.append(arena, .{ .maker = maker, .taker = taker, .from = from, .to = to, .items = "" });
                try names.append(arena, .empty);
                break :new links.items.len - 1;
            };
            if (names.items[k].items.len > 0) try names.items[k].appendSlice(arena, ", ");
            try names.items[k].appendSlice(arena, item.item.name);
        };
    }
    for (links.items, names.items) |*l, n| l.items = n.items;
    return links.items;
}

test feedLinks {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const factories: []const world_scene.Factory = &.{
        .{ .number = 1, .status = .built, .goals = "30 Iron Plate", .place = .{ 0, 0 }, .ghost = null },
        .{ .number = 2, .status = .built, .goals = "10 Screws", .place = .{ 100, 0 }, .ghost = null },
        .{ .number = 3, .status = .committed, .goals = "5 Reinforced Iron Plate", .place = .{ 100, 200 }, .ghost = null },
        .{ .number = 4, .status = .committed, .goals = "1 Wire", .place = null, .ghost = null },
    };
    const w: world_scene.World = .{ .factories = factories, .power_mw = null, .built_power_mw = 0, .balance = .{ .items = &.{
        .{ .item = .{ .key = "plate", .name = "Iron Plate" }, .status = .balanced, .makers = &.{1}, .takers = &.{ 2, 3, 4 } },
        .{ .item = .{ .key = "screw", .name = "Screws" }, .status = .balanced, .makers = &.{2}, .takers = &.{3} },
        .{ .item = .{ .key = "rod", .name = "Iron Rod" }, .status = .balanced, .makers = &.{2}, .takers = &.{ 2, 3 } },
        .{ .item = .{ .key = "water", .name = "Water" }, .status = .kept, .makers = &.{1}, .takers = &.{3} },
    } } };
    const links = try feedLinks(a, w);
    // Factory 4 has no place; a factory feeding itself is no line; a
    // kept item is off the belts.
    try std.testing.expectEqual(@as(usize, 3), links.len);
    try std.testing.expectEqual(@as(u32, 1), links[0].maker);
    try std.testing.expectEqual(@as(u32, 2), links[0].taker);
    try std.testing.expectEqualStrings("Iron Plate", links[1].items);
    try std.testing.expectEqual(@as(u32, 3), links[2].taker);
    try std.testing.expectEqualStrings("Screws, Iron Rod", links[2].items);
    try std.testing.expectEqual([2]f64{ 100, 200 }, links[2].to);
}

pub fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, text, '\n') orelse text.len;
    return text[0..end];
}

/// What a state command did, from its JSON: `logged origin 1 / 2`, or
/// `unchanged` when the state already said so and fac logged nothing.
pub fn loggedOf(arena: Allocator, json: []const u8) Allocator.Error![]const u8 {
    const Logged = struct { logged: bool = false, event: ?[]const u8 = null };
    const said = std.json.parseFromSliceLeaky(Logged, arena, json, .{ .ignore_unknown_fields = true }) catch return firstLine(json);
    const event = said.event orelse return if (said.logged) "logged" else "unchanged";
    return arena.print("{s} {s}", .{ if (said.logged) "logged" else "unchanged:", event });
}

/// What fac said in a failure.
pub fn messageOf(arena: Allocator, json: []const u8) []const u8 {
    const Said = struct { message: ?[]const u8 = null };
    const said = std.json.parseFromSliceLeaky(Said, arena, json, .{ .ignore_unknown_fields = true }) catch return firstLine(json);
    return said.message orelse firstLine(json);
}

/// A steady color for a key, such as an item's: the same every run.
pub fn colorOf(key: []const u8) [3]f32 {
    // Muted, so a belt reads against the dark floor without shouting, and
    // the iron line keeps the colors fac-view's mockup gives it.
    const named = [_]struct { []const u8, u24 }{
        .{ "Desc_OreIron_C", 0xD58F6E },
        .{ "Desc_IronIngot_C", 0xAEB7C4 },
        .{ "Desc_IronRod_C", 0xCDB57C },
        .{ "Desc_IronPlate_C", 0x7FA9DE },
        .{ "Desc_IronScrew_C", 0xA79BDB },
        .{ "Desc_IronPlateReinforced_C", 0x5FC8B0 },
        .{ "Desc_OreCopper_C", 0xE0A15A },
        .{ "Desc_Stone_C", 0xC4BBA2 },
        .{ "Desc_Coal_C", 0x6E727A },
        .{ "Desc_OreGold_C", 0xE3C45C },
        .{ "Desc_RawQuartz_C", 0xD99BCB },
        .{ "Desc_Sulfur_C", 0xD8D66A },
        .{ "Desc_OreBauxite_C", 0xB8705A },
        .{ "Desc_OreUranium_C", 0x8CD67A },
        .{ "Desc_SAM_C", 0xB58AE0 },
        .{ "Desc_LiquidOil_C", 0xA79BDB },
        .{ "Desc_Water_C", 0x6FA6E0 },
        .{ "Desc_NitrogenGas_C", 0xA9C8DA },
    };
    for (named) |entry| {
        if (std.mem.eql(u8, entry[0], key)) return rgbOf(entry[1]);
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
    return .{ 0.45 + rgb[0] * 0.4, 0.45 + rgb[1] * 0.4, 0.45 + rgb[2] * 0.4 };
}

/// A color written as hex, 0xRRGGBB, as three channels from 0 to 1.
pub fn rgbOf(hex: u24) [3]f32 {
    return .{
        @as(f32, @floatFromInt(hex >> 16 & 0xff)) / 255,
        @as(f32, @floatFromInt(hex >> 8 & 0xff)) / 255,
        @as(f32, @floatFromInt(hex & 0xff)) / 255,
    };
}

test rgbOf {
    try std.testing.expectEqual([3]f32{ 1, 0, 0 }, rgbOf(0xff0000));
    try std.testing.expectEqual([3]f32{ 0, 0, 1 }, rgbOf(0x0000ff));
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

    /// Call once a frame, after the camera stepped. `target` is a `View`
    /// or a session: anything with `applyLine(arena, line, out)` and a
    /// `view` field or `camera`. `arena` holds the commands parsed this
    /// frame and must live until the frame is drawn.
    pub fn tick(r: *Runner, target: anytype, arena: Allocator, out: *Writer) !Step {
        const cam = cameraOf(target);
        if (r.wait > 0) {
            r.wait -= 1;
            return .draw;
        }
        if (r.settle_left > 0) {
            r.settle_left -= 1;
            if (!cam.settled() and r.settle_left > 0) return .draw;
            // Settled is within a hair; settling ends exactly on the goal.
            cam.snap();
            r.settle_left = 0;
        }
        while (r.next < r.lines.len) {
            const line = r.lines[r.next];
            r.next += 1;
            // Checked before the line runs, so a late size changes nothing.
            var words = std.mem.tokenizeAny(u8, line, " \t\r");
            if (r.ran and std.mem.eql(u8, words.next() orelse "", "size")) {
                r.failed_line = r.next;
                return error.SizeNotFirst;
            }
            const effect = target.applyLine(arena, line, out) catch |err| switch (err) {
                error.Empty => continue,
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    r.failed_line = r.next;
                    return err;
                },
            };
            r.ran = true;
            switch (effect) {
                .none => {},
                .wait => |n| if (n > 0) {
                    r.wait = n - 1;
                    return .draw;
                },
                .settle => if (!cam.settled()) {
                    r.settle_left = max_settle_frames;
                    return .draw;
                } else cam.snap(),
                .shot => |path| return .{ .shot = path },
                .quit => return .quit,
            }
        }
        return .done;
    }

    fn cameraOf(target: anytype) *Camera {
        const T = @typeInfo(@TypeOf(target)).pointer.child;
        return if (@hasField(T, "view")) &target.view.camera else &target.camera;
    }
};

test {
    _ = camera;
    _ = command;
    _ = floor_scene;
    _ = ghost;
    _ = world_scene;
}

test "the HUD in brief keeps its title, the picked and planned lines, and says how to see the rest" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines: []const []const u8 = &.{
        "Map: 577 nodes and well satellites.",
        "Origin -64,963 / -201,169, radius 150 m: 2 in reach.",
        "  Iron Ore: 2 impure, 0 normal, 0 pure",
        "World: 3 factories (0 built, 0 part built, 3 committed), 0.00 MW built.",
        "  1 committed: 15 Concrete",
        "  > 2 committed: 5 Reinforced Iron Plate",
        "Planned 1: rip 5",
        "Left drag orbit, right drag pan, wheel zoom. ? lists every key, / types a command.",
    };
    const brief = try View.hudBrief(a, .map, lines);
    try std.testing.expectEqual(@as(usize, 4), brief.len);
    try std.testing.expectEqualStrings(lines[0], brief[0]);
    try std.testing.expectEqualStrings(lines[5], brief[1]);
    try std.testing.expectEqualStrings(lines[6], brief[2]);
    try std.testing.expectEqualStrings("H shows 5 more lines: the reach, the world, the keys.", brief[3]);
    // On a floor, its size stays too; a title alone is left as it is.
    try std.testing.expectEqual(@as(usize, 3), (try View.hudBrief(a, .floor, lines[0..3])).len);
    try std.testing.expectEqual(@as(usize, 1), (try View.hudBrief(a, .map, lines[0..1])).len);
}
