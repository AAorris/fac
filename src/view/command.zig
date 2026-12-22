//! What drives the view, one command a line: a script's lines, and what
//! the mouse and keyboard do, become the same `Command`, so a person and a
//! program run one path. `#` starts a comment line, as in the state log.

const std = @import("std");
const map_point = @import("../core/map_point.zig");

pub const Scene = enum { map, floor };

/// How a floor's blocks are placed, as `fac layout floor --pack` takes it.
pub const Placer = enum {
    columns,
    spine,
    anneal,
    spring,

    /// The one after, round again: the Floors button steps through them.
    pub fn next(p: Placer) Placer {
        return switch (p) {
            .columns => .spine,
            .spine => .anneal,
            .anneal => .spring,
            .spring => .columns,
        };
    }
};

/// A side of a floor, as `fac layout floor --in` takes it.
pub const Side = enum {
    north,
    east,
    south,
    west,

    /// The side fac lays a floor's inputs on when none is given (`--in`).
    pub const default_in: Side = .west;
    /// The side its outputs leave from when none is given (`--out`).
    pub const default_out: Side = .east;

    /// The next side going clockwise: what the window's I and O turn to.
    pub fn clockwise(s: Side) Side {
        return @fromBackingInt(@intCast(@backingInt(s) +% 1));
    }
};

pub const Command = union(enum) {
    /// The window's size in pixels.
    size: struct { width: u32, height: u32 },
    /// Show the map, or the floor of `fac layout floor <args>`; in a
    /// design session, `scene floor` alone is the design's floor.
    scene: struct { kind: Scene, args: []const []const u8 = &.{} },
    /// Look straight down, north up.
    camera_top,
    /// Frame the whole scene.
    camera_fit,
    /// An orthographic view from the isometric angles.
    camera_iso,
    /// Back to a perspective view, from where the camera is.
    camera_persp,
    /// Turn to these angles, in degrees.
    camera_orbit: struct { yaw: f64, pitch: f64 },
    /// Stand this far from the target, in meters.
    camera_dist: f64,
    /// Look at a point: a map position on the map, `x / y` meters from
    /// the floor's north-west corner on a floor.
    camera_look: struct { x: i32, y: i32 },
    /// What a mouse drag with the left button sends: orbit, by pixels.
    drag: struct { dx: f64, dy: f64 },
    /// A drag with the right button: pan, by pixels.
    pan: struct { dx: f64, dy: f64 },
    /// Wheel ticks: up zooms in.
    scroll: f64,
    /// A click at a pixel. A plain click only picks or selects what is
    /// there, and sets an origin or a place only where there is none yet:
    /// it never moves what stands on the map. `move` (a Ctrl-click in the
    /// window) moves it there: the origin, or in a design the factory's
    /// box; `place` (a Shift-click) moves the origin a design takes its
    /// nodes from.
    click: struct { x: f64, y: f64, place: bool = false, move: bool = false },
    /// The factory's radius, in whole centimeters.
    radius: u32,
    /// Append the origin and radius to the state log.
    save,
    /// Frames pass until the camera reaches its goal.
    settle,
    /// This many frames pass.
    wait: u32,
    /// Write the next frame to a PNG at this path.
    shot: []const u8,
    /// Print what the view shows as one JSON line.
    dump,
    quit,
    /// Set the factory's origin, as a click on the map does: saved with
    /// `save`.
    origin: map_point.MapPoint,

    // A design's decisions: the lines of a design file (`src/session/`).

    /// The goals, as `fac plan` takes them: `rip 5 rotor 4`.
    goal: []const []const u8,
    /// Pass this raw item through, as `--pass`.
    pass: []const u8,
    /// Take this item in, made elsewhere, as `--import`.
    import: []const u8,
    /// Let this item's byproducts leave, as `--export`.
    @"export": []const u8,
    /// Where a byproduct goes, as `--byproduct`: `water=recycle+sink`.
    byproduct: []const u8,
    /// The side the floor takes its inputs on, as `--in`.
    in: Side,
    /// The side it sends its outputs out of, as `--out`.
    out: Side,
    /// Where the factory stands on the map: its origin when committed.
    place: map_point.MapPoint,
    /// Where the factory's box stands on the map, apart from the place its
    /// nodes are picked around; the place when none is given.
    stand: map_point.MapPoint,
    /// How the factory faces on the map, in whole degrees clockwise from the
    /// floor as laid out, 0 to 359.
    turn: u16,
    /// Turn the factory so its input side faces this map point: it becomes
    /// the `turn` that does, which is what the design file keeps.
    turn_toward: map_point.MapPoint,
    /// Which way the factory's transport line runs from its place, as
    /// `--toward`: fac picks nodes along it and takes everything in at one
    /// ingress, and the box stands with that ingress at the place, facing
    /// along the line.
    toward: Toward,
    /// Cancel the latest decision still in effect.
    undo,

    // A design's search: places for its goals, as `fac scout` finds them.

    /// Scout places for the design's goals within this many meters of its
    /// place (`scout`, `scout <m>`), on the whole map, or take the scout
    /// off the map. The window plays fac's search back as it went.
    scout: ScoutArea,
    /// Take the last scout's candidate of this rank, from 1: its place and
    /// its line become the design's `place` and `toward`.
    pick: u16,

    // The world's planned factories: designs the session holds, each one
    // committed, saved to a file, or dropped.

    /// Start a planned factory with these goals, as `goal` takes them, at
    /// the map's origin, and select it.
    plan: []const []const u8,
    /// Select a planned factory: the decisions after go to it.
    select: Select,
    /// Take the selected planned factory out of the session; a design file
    /// it was saved to stays.
    drop,
    /// Write the selected planned factory's decisions to a design file,
    /// which keeps them from then on.
    save_design: []const u8,

    // A session's own.

    /// Log the design to the state: its place as the origin, then its goals
    /// and choices as `fac state commit`.
    commit,
    /// Say what the session holds: the design and its floor.
    show,
    /// List the commands.
    help,
    /// Pick a factory of the world by its number and fly to it, close
    /// enough that its floor shows.
    factory: u32,
    /// Go into a factory of the world: its floor as fac laid it out, in
    /// the floor scene. With no number, the one picked.
    enter: ?u32,
    /// Leave a factory's floor for the map, framed on the factory.
    leave,
    /// How fac lays out the world's floors: `fac world --pack <placer>`,
    /// for each factory that keeps no packing of its own.
    floors: Placer,
    /// How one factory's floor is laid out, kept with it: the selected
    /// planned factory's (a decision, which its commit keeps), else the
    /// picked factory of the world's, or the one gone into (`fac state
    /// pack`).
    pack: Placer,
    /// Draw the map's terrain, or not.
    terrain: bool,
    /// A train line through the stations of these factories, in this order,
    /// round and back to the first; with none, every line taken off.
    line: []const u32,
    /// What a car of a line does at a stop: `car <line> <car> at <n>
    /// load|unload <item>`, or `clear` to take its jobs there off.
    car: Car,
    /// Run every line with the factories at their planned rates, and say
    /// what fails.
    simulate,
    /// Take line n off: `line drop <n>`.
    line_drop: u32,
    /// Add a stop to the end of a line: `line extend <line> <factory>`.
    line_extend: struct { line: u32, at: u32 },
    /// Run a leg of a line through a map point, or (null) straight again:
    /// `via <line> <leg> <x> / <y>`, `via <line> <leg> clear`. Leg 1 runs
    /// from the line's first stop to its second.
    via: struct { line: u32, leg: u32, at: ?map_point.MapPoint },
    /// How many trains run on a line, evenly spaced round it: `trains
    /// <line> <n>`.
    trains: struct { line: u32, count: u8 },
    /// Whether a left drag on the map draws lines (`lines on`) rather than
    /// turning the camera: from a factory to another, a line between them
    /// (or the next stop of the line just drawn); from a line's track to
    /// a point, the leg through it.
    lines_tool: bool,
    /// What a left drag sends while the lines tool is on: from one pixel
    /// to another, `line drag <x0> <y0> <x1> <y1>`.
    line_drag: struct { x0: f64, y0: f64, x1: f64, y1: f64 },

    // The play loop: move, plan, commit, build, then what's next.

    /// Log a committed factory built, as `fac state built` at its place:
    /// factory n, or with none, the picked factory when it is committed,
    /// else the latest committed.
    built: ?u32,
    /// Write factory n's build sheet (`fac sheet`) to a Markdown file beside
    /// the state: with none, the picked factory, else the one fac picks,
    /// the latest not built in full.
    sheet: ?u32,
    /// A line of `fac state` for a setting a plan's fix names: `state tier
    /// 6`, `state power 95.5`, `state radius 600`, `state belt 2`, `state
    /// pipe 1`, `state unlock <recipe>`, or `state undo`.
    state: []const []const u8,
    /// Say where the play loop stands and the step to take next.
    next,
    /// Show the goal picker with items whose names hold these words (all
    /// of the picker's list with none), or with null take it off.
    goals: ?[]const u8,

    // The guided run: one question at a time, from a goal to a factory
    // built in game.

    /// `guide` opens it (or starts it over at the step that stands),
    /// `guide off` closes it, `guide here` takes the spot it found, and
    /// `guide spot` tries the next spot fac found on land.
    guide: Guide,

    /// `car <line> <car> at <factory> load|unload <item> | clear`.
    pub const Car = struct {
        line: u32,
        car: u8,
        at: u32,
        job: enum { load, unload, clear },
        /// The item, as typed: its name or key, words joined by spaces.
        item: []const u8,
    };

    /// Whether the line belongs in a design file.
    pub fn isDecision(command: Command) bool {
        return switch (command) {
            .goal, .pass, .import, .@"export", .byproduct, .in, .out, .pack, .place, .stand, .turn, .toward, .undo => true,
            else => false,
        };
    }

    /// Whether the command only moves the camera or lets frames pass: a
    /// recording keeps where the camera ended, not each step.
    pub fn movesCamera(command: Command) bool {
        return switch (command) {
            .camera_top, .camera_fit, .camera_iso, .camera_persp, .camera_orbit, .camera_dist, .camera_look, .drag, .pan, .scroll, .settle, .wait => true,
            else => false,
        };
    }
};

/// Which planned factory to select: by its number from 1, the one after
/// the selected, or none.
pub const Select = union(enum) {
    number: u16,
    next,
    none,
};

/// Where a scout looks.
pub const ScoutArea = union(enum) {
    /// Within this many meters of the design's place.
    around: u32,
    map,
    off,
};

/// What `guide` does: open the guided run, close it, take the spot it
/// shows, or show the next spot.
pub const Guide = enum { on, off, here, spot };

/// How far a plain `scout` looks from the design's place, in meters.
pub const default_scout_m = 1000;

/// A transport line's way: toward a map point, the one fac picks
/// (`--toward best`), or no line, the box placed by hand.
pub const Toward = union(enum) {
    point: map_point.MapPoint,
    best,
    none,

    pub fn format(t: Toward, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (t) {
            .point => |p| try writer.print("{f}", .{p}),
            .best, .none => try writer.writeAll(@tagName(t)),
        }
    }
};

/// The most trains a line takes, as `fac state rail` does.
pub const max_trains = 16;

/// The widest radius the state takes, in meters, as `fac state radius`.
pub const max_radius_m = 20_000;

pub const ParseError = error{ Empty, Unknown, Invalid } || std.mem.Allocator.Error;

/// Reads one line. Words split on spaces; a word in single or double quotes
/// keeps its spaces, as a shell's would. `Empty` for a blank or comment line.
pub fn parse(arena: std.mem.Allocator, line: []const u8) ParseError!Command {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] == '#') return error.Empty;
    const words = try split(arena, trimmed);
    const verb = words[0];
    const rest = words[1..];
    if (eql(verb, "size")) {
        if (rest.len != 2) return error.Invalid;
        const w = try uint(rest[0]);
        const h = try uint(rest[1]);
        if (w < 64 or h < 64 or w > 8192 or h > 8192) return error.Invalid;
        return .{ .size = .{ .width = w, .height = h } };
    }
    if (eql(verb, "scene")) {
        if (rest.len == 0) return error.Invalid;
        if (eql(rest[0], "map") and rest.len == 1) return .{ .scene = .{ .kind = .map } };
        if (eql(rest[0], "floor")) return .{ .scene = .{ .kind = .floor, .args = rest[1..] } };
        return error.Invalid;
    }
    if (eql(verb, "camera")) {
        if (rest.len == 0) return error.Invalid;
        const how = rest[0];
        const args = rest[1..];
        if (eql(how, "top") and args.len == 0) return .camera_top;
        if (eql(how, "fit") and args.len == 0) return .camera_fit;
        if (eql(how, "iso") and args.len == 0) return .camera_iso;
        if (eql(how, "persp") and args.len == 0) return .camera_persp;
        if (eql(how, "orbit") and args.len == 2) return .{ .camera_orbit = .{ .yaw = try float(args[0]), .pitch = try float(args[1]) } };
        if (eql(how, "dist") and args.len == 1) {
            const d = try float(args[0]);
            if (d <= 0) return error.Invalid;
            return .{ .camera_dist = d };
        }
        if (eql(how, "look") and args.len >= 1) {
            const text = try std.mem.join(arena, " ", args);
            const p = map_point.MapPoint.parse(text) orelse return error.Invalid;
            return .{ .camera_look = .{ .x = p.x, .y = p.y } };
        }
        return error.Invalid;
    }
    if (eql(verb, "drag") or eql(verb, "pan")) {
        if (rest.len != 2) return error.Invalid;
        const dx = try float(rest[0]);
        const dy = try float(rest[1]);
        return if (eql(verb, "drag")) .{ .drag = .{ .dx = dx, .dy = dy } } else .{ .pan = .{ .dx = dx, .dy = dy } };
    }
    if (eql(verb, "scroll")) {
        if (rest.len != 1) return error.Invalid;
        return .{ .scroll = try float(rest[0]) };
    }
    if (eql(verb, "click")) {
        if (rest.len != 2 and !(rest.len == 3 and (eql(rest[2], "place") or eql(rest[2], "move")))) return error.Invalid;
        return .{ .click = .{ .x = try float(rest[0]), .y = try float(rest[1]), .place = rest.len == 3 and eql(rest[2], "place"), .move = rest.len == 3 and eql(rest[2], "move") } };
    }
    if (eql(verb, "radius")) {
        if (rest.len != 1) return error.Invalid;
        return .{ .radius = map_point.parseMeters(rest[0], max_radius_m) orelse return error.Invalid };
    }
    if (eql(verb, "wait")) {
        if (rest.len != 1) return error.Invalid;
        const n = try uint(rest[0]);
        if (n > 100_000) return error.Invalid;
        return .{ .wait = n };
    }
    if (eql(verb, "shot")) {
        if (rest.len != 1) return error.Invalid;
        return .{ .shot = rest[0] };
    }
    if (eql(verb, "origin") or eql(verb, "place") or eql(verb, "stand")) {
        if (rest.len == 0) return error.Invalid;
        const p = map_point.MapPoint.parse(try std.mem.join(arena, " ", rest)) orelse return error.Invalid;
        if (eql(verb, "stand")) return .{ .stand = p };
        return if (eql(verb, "origin")) .{ .origin = p } else .{ .place = p };
    }
    if (eql(verb, "toward")) {
        if (rest.len == 1 and eql(rest[0], "best")) return .{ .toward = .best };
        if (rest.len == 1 and eql(rest[0], "none")) return .{ .toward = .none };
        if (rest.len == 0) return error.Invalid;
        const p = map_point.MapPoint.parse(try std.mem.join(arena, " ", rest)) orelse return error.Invalid;
        return .{ .toward = .{ .point = p } };
    }
    if (eql(verb, "turn")) {
        if (rest.len >= 2 and eql(rest[0], "toward")) {
            const p = map_point.MapPoint.parse(try std.mem.join(arena, " ", rest[1..])) orelse return error.Invalid;
            return .{ .turn_toward = p };
        }
        if (rest.len != 1) return error.Invalid;
        const degrees = try uint(rest[0]);
        if (degrees >= 360) return error.Invalid;
        return .{ .turn = @intCast(degrees) };
    }
    if (eql(verb, "goal")) {
        if (rest.len < 2) return error.Invalid;
        return .{ .goal = rest };
    }
    if (eql(verb, "pass") or eql(verb, "import") or eql(verb, "export") or eql(verb, "byproduct")) {
        if (rest.len == 0) return error.Invalid;
        const item = try std.mem.join(arena, " ", rest);
        if (eql(verb, "pass")) return .{ .pass = item };
        if (eql(verb, "import")) return .{ .import = item };
        if (eql(verb, "export")) return .{ .@"export" = item };
        const equals = std.mem.findScalar(u8, item, '=') orelse return error.Invalid;
        if (equals == 0 or equals == item.len - 1) return error.Invalid;
        return .{ .byproduct = item };
    }
    if (eql(verb, "scout")) {
        if (rest.len == 0) return .{ .scout = .{ .around = default_scout_m } };
        if (rest.len != 1) return error.Invalid;
        if (eql(rest[0], "map")) return .{ .scout = .map };
        if (eql(rest[0], "off")) return .{ .scout = .off };
        const m = try uint(rest[0]);
        if (m == 0 or m > max_radius_m) return error.Invalid;
        return .{ .scout = .{ .around = m } };
    }
    if (eql(verb, "plan")) {
        if (rest.len < 2) return error.Invalid;
        return .{ .plan = rest };
    }
    if (eql(verb, "select")) {
        if (rest.len != 1) return error.Invalid;
        if (eql(rest[0], "next")) return .{ .select = .next };
        if (eql(rest[0], "none")) return .{ .select = .none };
        const n = try uint(rest[0]);
        if (n == 0 or n > 999) return error.Invalid;
        return .{ .select = .{ .number = @intCast(n) } };
    }
    if (eql(verb, "save") and rest.len == 1) return .{ .save_design = rest[0] };
    if (eql(verb, "pick")) {
        if (rest.len != 1) return error.Invalid;
        const rank = try uint(rest[0]);
        if (rank == 0 or rank > 999) return error.Invalid;
        return .{ .pick = @intCast(rank) };
    }
    if (eql(verb, "factory")) {
        if (rest.len != 1) return error.Invalid;
        const n = try uint(rest[0]);
        if (n == 0) return error.Invalid;
        return .{ .factory = n };
    }
    if (eql(verb, "floors") or eql(verb, "pack")) {
        if (rest.len != 1) return error.Invalid;
        const placer = std.meta.stringToEnum(Placer, rest[0]) orelse return error.Invalid;
        return if (eql(verb, "pack")) .{ .pack = placer } else .{ .floors = placer };
    }
    if (eql(verb, "lines")) {
        if (rest.len != 1) return error.Invalid;
        if (eql(rest[0], "on")) return .{ .lines_tool = true };
        if (eql(rest[0], "off")) return .{ .lines_tool = false };
        return error.Invalid;
    }
    if (eql(verb, "via")) {
        if (rest.len < 3) return error.Invalid;
        const line_n = try uint(rest[0]);
        const leg = try uint(rest[1]);
        if (line_n == 0 or leg == 0) return error.Invalid;
        if (rest.len == 3 and eql(rest[2], "clear")) return .{ .via = .{ .line = line_n, .leg = leg, .at = null } };
        const point = map_point.MapPoint.parse(try std.mem.join(arena, " ", rest[2..])) orelse return error.Invalid;
        return .{ .via = .{ .line = line_n, .leg = leg, .at = point } };
    }
    if (eql(verb, "trains")) {
        if (rest.len != 2) return error.Invalid;
        const line_n = try uint(rest[0]);
        const n = try uint(rest[1]);
        if (line_n == 0 or n == 0 or n > max_trains) return error.Invalid;
        return .{ .trains = .{ .line = line_n, .count = @intCast(n) } };
    }
    if (eql(verb, "line")) {
        if (rest.len == 1 and eql(rest[0], "clear")) return .{ .line = &.{} };
        if (rest.len == 2 and eql(rest[0], "drop")) {
            const n = try uint(rest[1]);
            if (n == 0) return error.Invalid;
            return .{ .line_drop = n };
        }
        if (rest.len == 3 and eql(rest[0], "extend")) {
            const n = try uint(rest[1]);
            const at = try uint(rest[2]);
            if (n == 0 or at == 0) return error.Invalid;
            return .{ .line_extend = .{ .line = n, .at = at } };
        }
        if (rest.len == 5 and eql(rest[0], "drag")) return .{ .line_drag = .{ .x0 = try float(rest[1]), .y0 = try float(rest[2]), .x1 = try float(rest[3]), .y1 = try float(rest[4]) } };
        if (rest.len < 2) return error.Invalid;
        const stops = try arena.alloc(u32, rest.len);
        for (stops, rest) |*n, w| {
            n.* = try uint(w);
            if (n.* == 0) return error.Invalid;
        }
        return .{ .line = stops };
    }
    if (eql(verb, "car")) {
        if (rest.len < 5 or !eql(rest[2], "at")) return error.Invalid;
        const line_n = try uint(rest[0]);
        const car_n = try uint(rest[1]);
        const at = try uint(rest[3]);
        if (line_n == 0 or car_n == 0 or car_n > 64 or at == 0) return error.Invalid;
        const job = std.meta.stringToEnum(@FieldType(Command.Car, "job"), rest[4]) orelse return error.Invalid;
        if ((job == .clear) != (rest.len == 5)) return error.Invalid;
        return .{ .car = .{ .line = line_n, .car = @intCast(car_n), .at = at, .job = job, .item = try std.mem.join(arena, " ", rest[5..]) } };
    }
    if (eql(verb, "simulate")) {
        if (rest.len != 0) return error.Invalid;
        return .simulate;
    }
    if (eql(verb, "built")) {
        if (rest.len == 0) return .{ .built = null };
        if (rest.len != 1) return error.Invalid;
        const n = try uint(rest[0]);
        if (n == 0) return error.Invalid;
        return .{ .built = n };
    }
    if (eql(verb, "sheet")) {
        if (rest.len == 0) return .{ .sheet = null };
        if (rest.len != 1) return error.Invalid;
        const n = try uint(rest[0]);
        if (n == 0) return error.Invalid;
        return .{ .sheet = n };
    }
    if (eql(verb, "state")) {
        if (rest.len == 0) return error.Invalid;
        if (eql(rest[0], "undo")) return if (rest.len == 1) .{ .state = rest } else error.Invalid;
        // What a built factory makes, freed for others' plans: its items
        // and rates, as `fac state free` takes them.
        if (eql(rest[0], "free")) return if (rest.len >= 3) .{ .state = rest } else error.Invalid;
        for (state_settings) |setting| {
            if (eql(rest[0], setting)) return if (rest.len >= 2) .{ .state = rest } else error.Invalid;
        }
        return error.Invalid;
    }
    if (eql(verb, "next")) {
        if (rest.len != 0) return error.Invalid;
        return .next;
    }
    if (eql(verb, "guide")) {
        if (rest.len == 0) return .{ .guide = .on };
        if (rest.len != 1) return error.Invalid;
        const g = std.meta.stringToEnum(Guide, rest[0]) orelse return error.Invalid;
        return if (g == .on) error.Invalid else .{ .guide = g };
    }
    if (eql(verb, "goals")) {
        if (rest.len == 1 and eql(rest[0], "off")) return .{ .goals = null };
        return .{ .goals = try std.mem.join(arena, " ", rest) };
    }
    if (eql(verb, "terrain")) {
        if (rest.len != 1) return error.Invalid;
        if (eql(rest[0], "on")) return .{ .terrain = true };
        if (eql(rest[0], "off")) return .{ .terrain = false };
        return error.Invalid;
    }
    if (eql(verb, "enter")) {
        if (rest.len == 0) return .{ .enter = null };
        if (rest.len != 1) return error.Invalid;
        const n = try uint(rest[0]);
        if (n == 0) return error.Invalid;
        return .{ .enter = n };
    }
    if (eql(verb, "in") or eql(verb, "out")) {
        if (rest.len != 1) return error.Invalid;
        const side = parseSide(rest[0]) orelse return error.Invalid;
        return if (eql(verb, "in")) .{ .in = side } else .{ .out = side };
    }
    if (rest.len == 0) {
        if (eql(verb, "save")) return .save;
        if (eql(verb, "settle")) return .settle;
        if (eql(verb, "dump")) return .dump;
        if (eql(verb, "quit")) return .quit;
        if (eql(verb, "undo")) return .undo;
        if (eql(verb, "commit")) return .commit;
        if (eql(verb, "drop")) return .drop;
        if (eql(verb, "show")) return .show;
        if (eql(verb, "help")) return .help;
        if (eql(verb, "leave")) return .leave;
    }
    return error.Unknown;
}

/// The settings `state` passes to `fac state`: those a plan's fixes name
/// and the player's unlocks. The origin, commits, and built lines have
/// their own commands (`origin`, `save`, `commit`, `built`).
pub const state_settings = [_][]const u8{ "tier", "power", "radius", "belt", "pipe", "unlock" };

/// A side in any case: `North`, `east`.
pub fn parseSide(text: []const u8) ?Side {
    inline for (@typeInfo(Side).@"enum".field_names) |name| {
        if (std.ascii.eqlIgnoreCase(text, name)) return @field(Side, name);
    }
    return null;
}

/// The command as a line `parse` reads back: what `--record` writes.
pub fn format(command: Command, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (command) {
        .size => |s| try writer.print("size {d} {d}", .{ s.width, s.height }),
        .scene => |s| {
            try writer.print("scene {t}", .{s.kind});
            try writeWords(writer, s.args);
        },
        .camera_top => try writer.writeAll("camera top"),
        .camera_fit => try writer.writeAll("camera fit"),
        .camera_iso => try writer.writeAll("camera iso"),
        .camera_persp => try writer.writeAll("camera persp"),
        .camera_orbit => |o| try writer.print("camera orbit {d} {d}", .{ o.yaw, o.pitch }),
        .camera_dist => |d| try writer.print("camera dist {d}", .{d}),
        .camera_look => |p| try writer.print("camera look {f}", .{map_point.MapPoint{ .x = p.x, .y = p.y }}),
        .drag => |d| try writer.print("drag {d} {d}", .{ d.dx, d.dy }),
        .pan => |d| try writer.print("pan {d} {d}", .{ d.dx, d.dy }),
        .scroll => |s| try writer.print("scroll {d}", .{s}),
        .click => |c| try writer.print("click {d} {d}{s}", .{ c.x, c.y, if (c.place) " place" else if (c.move) " move" else "" }),
        .radius => |cm| try writer.print("radius {f}", .{map_point.cmToMeters(cm) catch unreachable}), // a u32 of cm over 100 always reduces
        .save => try writer.writeAll("save"),
        .settle => try writer.writeAll("settle"),
        .wait => |n| try writer.print("wait {d}", .{n}),
        .shot => |path| {
            try writer.writeAll("shot ");
            try word(writer, path);
        },
        .dump => try writer.writeAll("dump"),
        .quit => try writer.writeAll("quit"),
        .origin => |p| try writer.print("origin {f}", .{p}),
        .goal => |words| {
            try writer.writeAll("goal");
            try writeWords(writer, words);
        },
        .pass => |item| try writer.print("pass {s}", .{item}),
        .import => |item| try writer.print("import {s}", .{item}),
        .@"export" => |item| try writer.print("export {s}", .{item}),
        .byproduct => |pick| try writer.print("byproduct {s}", .{pick}),
        .in => |side| try writer.print("in {t}", .{side}),
        .out => |side| try writer.print("out {t}", .{side}),
        .place => |p| try writer.print("place {f}", .{p}),
        .stand => |p| try writer.print("stand {f}", .{p}),
        .turn => |degrees| try writer.print("turn {d}", .{degrees}),
        .turn_toward => |p| try writer.print("turn toward {f}", .{p}),
        .toward => |t| try writer.print("toward {f}", .{t}),
        .undo => try writer.writeAll("undo"),
        .scout => |area| switch (area) {
            .around => |m| try writer.print("scout {d}", .{m}),
            .map, .off => try writer.print("scout {t}", .{area}),
        },
        .pick => |rank| try writer.print("pick {d}", .{rank}),
        .plan => |words| {
            try writer.writeAll("plan");
            try writeWords(writer, words);
        },
        .select => |which| switch (which) {
            .number => |n| try writer.print("select {d}", .{n}),
            .next, .none => try writer.print("select {t}", .{which}),
        },
        .drop => try writer.writeAll("drop"),
        .save_design => |path| {
            try writer.writeAll("save ");
            try word(writer, path);
        },
        .commit => try writer.writeAll("commit"),
        .show => try writer.writeAll("show"),
        .help => try writer.writeAll("help"),
        .factory => |n| try writer.print("factory {d}", .{n}),
        .enter => |n| if (n) |number| try writer.print("enter {d}", .{number}) else try writer.writeAll("enter"),
        .leave => try writer.writeAll("leave"),
        .floors => |placer| try writer.print("floors {t}", .{placer}),
        .pack => |placer| try writer.print("pack {t}", .{placer}),
        .terrain => |on| try writer.writeAll(if (on) "terrain on" else "terrain off"),
        .line => |stops| {
            try writer.writeAll("line");
            if (stops.len == 0) try writer.writeAll(" clear");
            for (stops) |n| try writer.print(" {d}", .{n});
        },
        .car => |c| {
            try writer.print("car {d} {d} at {d} {t}", .{ c.line, c.car, c.at, c.job });
            if (c.item.len > 0) try writer.print(" {s}", .{c.item});
        },
        .simulate => try writer.writeAll("simulate"),
        .line_drop => |n| try writer.print("line drop {d}", .{n}),
        .line_extend => |e| try writer.print("line extend {d} {d}", .{ e.line, e.at }),
        .via => |v| if (v.at) |p| try writer.print("via {d} {d} {f}", .{ v.line, v.leg, p }) else try writer.print("via {d} {d} clear", .{ v.line, v.leg }),
        .trains => |t| try writer.print("trains {d} {d}", .{ t.line, t.count }),
        .lines_tool => |on| try writer.writeAll(if (on) "lines on" else "lines off"),
        .line_drag => |d| try writer.print("line drag {d} {d} {d} {d}", .{ d.x0, d.y0, d.x1, d.y1 }),
        .built => |n| if (n) |number| try writer.print("built {d}", .{number}) else try writer.writeAll("built"),
        .sheet => |n| if (n) |number| try writer.print("sheet {d}", .{number}) else try writer.writeAll("sheet"),
        .state => |words| {
            try writer.writeAll("state");
            try writeWords(writer, words);
        },
        .next => try writer.writeAll("next"),
        .goals => |filter| if (filter) |f| {
            try writer.writeAll("goals");
            if (f.len > 0) try writer.print(" {s}", .{f});
        } else try writer.writeAll("goals off"),
        .guide => |g| if (g == .on) try writer.writeAll("guide") else try writer.print("guide {t}", .{g}),
    }
}

/// Words after a space each, as `word` writes them.
fn writeWords(writer: *std.Io.Writer, words: []const []const u8) std.Io.Writer.Error!void {
    for (words) |text| {
        try writer.writeByte(' ');
        try word(writer, text);
    }
}

/// One word as `split` reads it back: bare when it can be, else in the
/// quote it does not hold. A word with both quotes cannot be written.
fn word(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const bare = text.len > 0 and text[0] != '\'' and text[0] != '"' and std.mem.findScalar(u8, text, ' ') == null;
    if (bare) return writer.writeAll(text);
    const quote: u8 = if (std.mem.findScalar(u8, text, '\'') == null) '\'' else '"';
    try writer.print("{c}{s}{c}", .{ quote, text, quote });
}

fn split(arena: std.mem.Allocator, line: []const u8) ParseError![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        while (i < line.len and line[i] == ' ') i += 1;
        if (i == line.len) break;
        const quote = line[i];
        if (quote == '\'' or quote == '"') {
            const end = std.mem.findScalarPos(u8, line, i + 1, quote) orelse return error.Invalid;
            try words.append(arena, line[i + 1 .. end]);
            i = end + 1;
        } else {
            const start = i;
            while (i < line.len and line[i] != ' ') i += 1;
            try words.append(arena, line[start..i]);
        }
    }
    return words.items;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn uint(text: []const u8) error{Invalid}!u32 {
    return std.fmt.parseInt(u32, text, 10) catch error.Invalid;
}

fn float(text: []const u8) error{Invalid}!f64 {
    const v = std.fmt.parseFloat(f64, text) catch return error.Invalid;
    if (!std.math.isFinite(v)) return error.Invalid;
    return v;
}

const testing = std.testing;

test "every command reads back as it writes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = [_][]const u8{
        "size 1280 720",
        "scene map",
        "scene floor rip 5 --pass 'iron ore'",
        "camera top",
        "camera fit",
        "camera iso",
        "camera persp",
        "camera orbit 30 45.5",
        "camera dist 1200",
        "camera look -249,899 / -190,381",
        "drag 10 -4",
        "pan -3 2.5",
        "scroll -2",
        "click 640 360",
        "radius 512.25",
        "save",
        "settle",
        "wait 30",
        "shot zig-out/shots/map.png",
        "dump",
        "quit",
        "scene floor",
        "origin -60,000 / -212,000",
        "goal rip 5 rotor 4",
        "goal 'iron plate' 30",
        "pass iron ore",
        "import iron plate",
        "export water",
        "byproduct water=recycle+sink",
        "in north",
        "out east",
        "place 1,000 / -2,000",
        "stand 1,500 / -2,500",
        "click 10 20 place",
        "click 10 20 move",
        "turn 0",
        "turn 15",
        "turn 359",
        "turn toward -60,000 / -222,000",
        "toward -40,000 / -140,000",
        "toward best",
        "toward none",
        "undo",
        "scout 1000",
        "scout 250",
        "scout map",
        "scout off",
        "pick 3",
        "plan 'iron ingot' 30",
        "select 2",
        "select next",
        "select none",
        "drop",
        "save iron.design",
        "commit",
        "show",
        "help",
        "factory 2",
        "enter",
        "enter 3",
        "leave",
        "floors spine",
        "floors columns",
        "pack anneal",
        "pack columns",
        "terrain on",
        "terrain off",
        "line 1 3 2",
        "line clear",
        "car 1 2 at 3 load iron plate",
        "car 1 1 at 2 unload Wire",
        "car 2 1 at 3 clear",
        "simulate",
        "line drop 2",
        "line extend 1 4",
        "via 1 2 -30,000 / -140,000",
        "via 1 2 clear",
        "trains 1 3",
        "lines on",
        "lines off",
        "line drag 100 200 300.5 400",
        "built",
        "built 2",
        "sheet",
        "sheet 3",
        "state tier 6",
        "state power 95.5375",
        "state radius 686",
        "state unlock pure iron ingot",
        "state undo",
        "next",
        "goals",
        "goals iron",
        "goals off",
        "guide",
        "guide off",
        "guide here",
        "guide spot",
    };
    for (lines) |line| {
        const command = try parse(a, line);
        var out: std.Io.Writer.Allocating = .init(a);
        try format(command, &out.writer);
        try testing.expectEqualStrings(line, out.written());
    }
}

test "state takes a setting a fix names, never the origin or a commit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "state", "state tier", "state undo now", "state origin 1 / 2", "state commit rip 5", "state built", "built 0", "built 1 2", "sheet 0", "sheet 1 2", "sheet one", "next now", "guide on", "guide me now" }) |line| {
        try testing.expectError(error.Invalid, parse(a, line));
    }
}

test "I and O turn a side clockwise, from fac's default when none is set" {
    try std.testing.expectEqual(Side.north, Side.default_in.clockwise());
    try std.testing.expectEqual(Side.south, Side.default_out.clockwise());
    try std.testing.expectEqual(Side.north, Side.west.clockwise());
}

test "a turn is a whole number of degrees below 360" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(u16, 180), (try parse(a, "turn 180")).turn);
    try testing.expectEqual(@as(u16, 45), (try parse(a, "turn 45")).turn);
    for ([_][]const u8{ "turn", "turn 360", "turn -90", "turn 1.5", "turn 90 90", "turn left", "turn toward", "turn toward up" }) |line| {
        try testing.expectError(error.Invalid, parse(a, line));
    }
    try testing.expect((try parse(a, "turn 90")).isDecision());
    // Facing a point becomes a turn; the design file keeps only the turn.
    try testing.expect(!(try parse(a, "turn toward 1,000 / 2,000")).isDecision());
}

test "a line runs toward a map point, or the one fac picks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(Toward{ .point = .{ .x = -40000, .y = -140000 } }, (try parse(a, "toward -40,000 / -140,000")).toward);
    try testing.expectEqual(Toward.best, (try parse(a, "toward best")).toward);
    for ([_][]const u8{ "toward", "toward up", "toward best best", "toward 12" }) |line| {
        try testing.expectError(error.Invalid, parse(a, line));
    }
    try testing.expect((try parse(a, "toward best")).isDecision());
}

test "words with spaces, quotes, or nothing read back as they were" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = [_][]const u8{
        "shot 'my shots/a.png'",
        "scene floor x \"it's a b\"",
        "scene floor rip ''",
        "scene floor rip '\"5'",
    };
    for (lines) |line| {
        const command = try parse(a, line);
        var out: std.Io.Writer.Allocating = .init(a);
        try format(command, &out.writer);
        const again = try parse(a, out.written());
        switch (command) {
            .shot => |path| try testing.expectEqualStrings(path, again.shot),
            .scene => |scene| {
                try testing.expectEqual(scene.args.len, again.scene.args.len);
                for (scene.args, again.scene.args) |x, y| try testing.expectEqualStrings(x, y);
            },
            else => unreachable,
        }
    }
}

test "blank lines and comments are empty; bad lines name why" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.Empty, parse(a, "   "));
    try testing.expectError(error.Empty, parse(a, "# a comment"));
    try testing.expectError(error.Unknown, parse(a, "fly 3"));
    try testing.expectError(error.Invalid, parse(a, "radius 20001"));
    try testing.expectError(error.Invalid, parse(a, "radius -1"));
    try testing.expectError(error.Invalid, parse(a, "camera look 12"));
    try testing.expectError(error.Invalid, parse(a, "goal rip"));
    try testing.expectError(error.Invalid, parse(a, "in up"));
    try testing.expectError(error.Invalid, parse(a, "byproduct water"));
    try testing.expectError(error.Invalid, parse(a, "place here"));
    try testing.expectError(error.Unknown, parse(a, "undo 2"));
    try testing.expectError(error.Invalid, parse(a, "drag nan 3"));
    try testing.expectError(error.Invalid, parse(a, "scene floor 'unclosed"));
}

test "random bytes never crash the reader" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0xc0ffee);
    const random = prng.random();
    const alphabet = " #'\"-.,/0123456789abcdefghijklmnopqrstuvwxyz";
    var line: [48]u8 = undefined;
    for (0..20_000) |_| {
        const len = random.uintLessThan(usize, line.len);
        for (line[0..len]) |*ch| ch.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        _ = parse(arena.allocator(), line[0..len]) catch {}; // any error is an answer; only a crash would fail
    }
}
