//! A session: `fac map` and `fac design`. One model, the view of the world
//! and the planned factories, that every input drives with the same command
//! lines: a line typed at the REPL, a script's line, and what the window's
//! mouse and keys do. Each line gets one answer, as text or a JSON line, so
//! the terminal shows what the window did, and a recording of the lines
//! replays the session.
//!
//! The world is the state: every factory built or committed, as `fac world`
//! lays it out. A planned factory is a design: `fac design <file>` opens
//! one kept in its file, and `plan <goals>` starts one kept only in the
//! session until it is committed, saved to a file, or dropped. Decisions
//! (`goal`, `pass`, `in`, ...) go to the selected planned factory, and to
//! its design file when it has one, an event log of command lines; the
//! state goes through `fac state` as always. A session watches the state
//! log and the design file and shows a change made from another shell or
//! by an agent.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const map_point = @import("../core/map_point.zig");
const catalog = @import("../catalog/catalog.zig");
const view_mod = @import("../view/view.zig");
const View = view_mod.View;
const command = view_mod.command;
const ground_mod = view_mod.ground;
const Command = command.Command;
const camera = view_mod.camera;
pub const design = @import("design.zig");
/// A session's work on a thread of its own, for a window (`background.zig`).
pub const Background = @import("background.zig").Background(Session);
const Design = design.Design;

pub const Kind = enum { map, design };

/// The state log when `--state` names none, as for `fac`.
pub const default_state_path = "fac.state";

pub const Options = struct {
    kind: Kind,
    /// The design file, for `fac design`.
    design_path: ?[]const u8 = null,
    /// Decisions from the command line, made after the file's.
    decisions: []const Command = &.{},
    state_path: ?[]const u8 = null,
    script_path: ?[]const u8 = null,
    record_path: ?[]const u8 = null,
    json: bool = false,
    ui: bool = false,
};

/// What a file looked like when last read: a change to either is a change.
const Stamp = struct { size: u64, mtime: std.Io.Timestamp };

/// A decision this session made; `logged` is false when it changed nothing.
const Undoable = struct { command: Command, logged: bool };

/// A planned factory while another is selected: its design, and its box as
/// the map shows it.
const Slot = struct {
    /// Its design file; null while it is kept only in the session.
    path: ?[]const u8,
    log: std.ArrayList(Command) = .empty,
    design: Design = .{},
    undoable: std.ArrayList(Undoable) = .empty,
    stamp: ?Stamp = null,
    file_bad: ?[]const u8 = null,
    /// Holds its box; reset each time it is laid out.
    arena: *std.heap.ArenaAllocator,
    ghost: ?view_mod.ghost.Ghost = null,
};

pub const Session = struct {
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    kind: Kind,
    view: View,
    json: bool,
    /// Echo each line before its answer: for a script and the window, not
    /// for lines a person types.
    echo: bool = false,
    design_path: ?[]const u8,
    state_path: []const u8,
    /// Holds the design's decisions for the whole session.
    arena: std.heap.ArenaAllocator,
    /// The design file's decisions, undos included, as replayed.
    log: std.ArrayList(Command) = .empty,
    design: Design = .{},
    /// Where `--record` writes each line done.
    record: ?*Writer = null,
    /// The camera as the recording last left it.
    recorded: ?camera.Pose = null,
    /// The state log's and the design file's, as last read.
    stamps: [2]?Stamp = .{ null, null },
    /// This session's decisions, latest last, each with whether it was
    /// logged: `undo` takes back only these, so a recording replays alike
    /// on the file it changed. Emptied when the file changes outside.
    undoable: std.ArrayList(Undoable) = .empty,
    /// The design file's line that does not read, when it changed outside
    /// to one: the session keeps the design as it was and logs nothing.
    file_bad: ?[]const u8 = null,
    /// The script line that stopped `runScript`, as a sentence.
    script_failure: ?[]const u8 = null,
    /// The planned factories, in the order they came. The selected one's
    /// design is the one in `log`, `design`, `undoable`, `design_path`,
    /// `stamps[1]`, and `file_bad`; its slot here is out of date until
    /// another is selected.
    planned: std.ArrayList(Slot) = .empty,
    /// The planned factory decisions go to, from 0.
    selected: ?usize = null,
    /// Holds the list of planned factories the view draws.
    planned_arena: std.heap.ArenaAllocator,
    /// How many answers with words the session has given (`view.message`
    /// holds the latest), and whether the latest was ok: the window shows
    /// a new one as a note, colored by it.
    said: u64 = 0,
    said_ok: bool = true,

    pub const Error = error{Refused};

    /// Opens a session: for a design, replays its file (an empty one when
    /// there is none yet), then makes `options.decisions`, each answered on
    /// `out`. `Refused` with `why` set, in `scratch`, when the design file
    /// does not read.
    pub fn init(gpa: Allocator, io: std.Io, dir: std.Io.Dir, data: *const catalog.Dataset, fac: view_mod.Fac, options: Options, out: *Writer, scratch: Allocator, why: *[]const u8) !Session {
        var s: Session = .{
            .gpa = gpa,
            .io = io,
            .dir = dir,
            .kind = options.kind,
            .view = try View.init(gpa, data, fac, options.state_path),
            .json = options.json,
            .design_path = options.design_path,
            .state_path = options.state_path orelse default_state_path,
            .arena = .init(gpa),
            .planned_arena = .init(gpa),
        };
        errdefer s.deinit();
        // The lines come from the state, and each change to them is logged.
        s.view.rails_from_state = true;
        try s.view.railsFromWorld();
        if (s.kind == .design) {
            const path = options.design_path.?; // `fac design` needs one
            const a = s.arena.allocator();
            // The stamp first: a change made from here on is news.
            s.stamps[1] = s.stampOf(path);
            const text = try s.readDesign(a);
            var bad: usize = 0;
            const log = design.parseFile(a, text, &bad) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadLine, error.NothingToUndo => |e| {
                    why.* = try scratch.print("{s}. Fix or remove the line; 'help' in a session lists the decisions", .{try design.problem(scratch, path, text, e, bad)});
                    return error.Refused;
                },
            };
            try s.log.appendSlice(a, log);
            s.design = try design.replay(a, log);
            try s.planned.append(a, try s.newSlot(path));
            s.selected = 0;
            try s.syncPlanned();
            s.showOrigin();
            try s.refreshFactory();
            try s.view.setScene(.floor, try s.floorArgs(a));
            if (s.design.goal.len == 0) s.view.message = no_goal;
            try s.note(out, "opened", if (text.len == 0)
                try scratch.print("new design {s}: each decision is a line in it", .{path})
            else if (s.design.goal.len == 0)
                try scratch.print("design {s}: {s}", .{ path, no_goal })
            else
                try scratch.print("design {s}: {s}; {s}", .{ path, try s.design.summary(scratch), try s.floorText(scratch) }));
            for (options.decisions) |c| try s.decide(c, out);
            s.view.fit();
            s.view.camera.snap();
        } else {
            try s.note(out, "opened", try scratch.print("map: {d} nodes and well satellites; {s}; {s}; 'help' lists the commands", .{ s.view.data.map.nodes.len, try s.stateText(scratch), try s.worldText(scratch) }));
        }
        s.stamps[0] = s.stampOf(s.state_path);
        s.syncPlay();
        return s;
    }

    pub fn deinit(s: *Session) void {
        for (s.planned.items) |slot| {
            slot.arena.deinit();
            s.gpa.destroy(slot.arena);
        }
        s.view.deinit();
        s.planned_arena.deinit();
        s.arena.deinit();
    }

    /// Starts writing each line done to `writer`, from the camera as it is.
    pub fn startRecording(s: *Session, writer: *Writer) void {
        s.record = writer;
        s.recorded = s.view.camera.goal;
    }

    /// Parses and does one line. A line that does not read is an error
    /// (`Unknown`, `Invalid`), and blank lines and comments are `Empty`.
    pub fn applyLine(s: *Session, arena: Allocator, line: []const u8, out: *Writer) !View.Effect {
        return s.apply(arena, try command.parse(arena, line), out);
    }

    /// Does one command and answers it on `out`.
    pub fn apply(s: *Session, arena: Allocator, given: Command, out: *Writer) !View.Effect {
        // The window's commands can name what lives in the scene's memory,
        // such as an input's item, which laying the floor out again frees:
        // the answer and the recording read this line's own copy.
        const c = try dupeCommand(arena, given);
        const recorded = !(c.movesCamera() or c == .click or c == .help or c == .show);
        if (recorded) try s.recordCamera();
        const place_before = s.design.place;
        const stand_before = s.design.stand;
        // A button's own moves, such as the guide's next spot, are not a
        // move by hand.
        const by_hand = switch (c) {
            .click => |p| try s.view.buttonAt(arena, p.x, p.y) == null,
            .guide, .pick, .scout => false,
            else => true,
        };
        const effect = try s.applyNow(arena, c, out);
        if (recorded) try s.recordLine(c);
        s.syncPlay();
        if (s.view.guide and !c.movesCamera() and s.view.guideStep() == .spot) try s.guideAfter(arena, c, by_hand, place_before, stand_before, out);
        return effect;
    }

    /// What the window's play panel reads of the session: it shows in a
    /// session, with the selected planned factory's goals.
    fn syncPlay(s: *Session) void {
        s.view.play = true;
        s.view.play_goal = if (s.selected != null) s.design.goal else &.{};
        s.view.play_pack = if (s.selected != null) s.design.pack else null;
    }

    /// `pack <placer>`: the selected planned factory's packing, a decision
    /// its commit keeps; else that of the factory of the world gone into,
    /// or picked, logged as `fac state pack` at its place, so it lasts
    /// past this session. Its floor, on the map and inside, is laid out so
    /// at once.
    fn setPacking(s: *Session, arena: Allocator, c: Command, placer: command.Placer, out: *Writer) !void {
        if (s.selected != null) return s.decide(c, out);
        const n = s.view.inside orelse s.view.picked orelse
            return s.say(out, c, false, "no factory to pack: pick one on the map (a click on it, or its chip), or select a planned one; 'floors' lays out every factory that keeps no packing");
        const f = s.view.worldFactory(n) orelse
            return s.say(out, c, false, try arena.print("no factory {d} in your state", .{n}));
        var words: std.ArrayList([]const u8) = .empty;
        try words.appendSlice(arena, &.{ "state", "pack", @tagName(placer) });
        for (f.goal_words) |word| try words.append(arena, try arena.dupe(u8, word)); // reading the world again frees them
        if (f.at) |p| try words.appendSlice(arena, &.{ "--origin", try arena.print("{f}", .{p}) });
        const result = try s.view.runFac(arena, words.items);
        const ok = result.code == view_mod.exit_ok;
        const said = if (ok) try view_mod.loggedOf(arena, result.stdout) else view_mod.messageOf(arena, result.stderr);
        try s.loadState();
        s.stamps[0] = s.stampOf(s.state_path);
        if (!ok) return s.say(out, c, false, said);
        const laid = if (s.view.worldFactory(n)) |now| (if (now.ghost) |g| g.floor.placed_by else "") else "";
        const how = if (laid.len == 0)
            try arena.print("keeps {t}, with no floor on the map", .{placer})
        else if (std.mem.eql(u8, laid, @tagName(placer)))
            try arena.print("is laid out {s}, as it keeps it", .{placedText(placer)})
        else
            try arena.print("keeps {t}, but no such floor routed, so it stands in columns", .{placer});
        try s.say(out, c, true, try arena.print("factory {d} {s}: {s}", .{ n, how, said }));
    }

    /// Logs each line changed since the last log as `fac state rail`, so
    /// the state keeps the lines past this session; null when every one
    /// was logged, else what fac said of the first it refused.
    fn logRails(s: *Session, arena: Allocator) !?[]const u8 {
        defer s.view.rails_changed.clearRetainingCapacity();
        var why: ?[]const u8 = null;
        for (s.view.rails_changed.items) |number| {
            const text = try s.view.railText(arena, number);
            const result = try s.view.runFac(arena, &.{ "state", "rail", text });
            if (result.code != view_mod.exit_ok and why == null) why = view_mod.messageOf(arena, result.stderr);
        }
        if (s.view.rails_changed.items.len > 0) s.stamps[0] = s.stampOf(s.state_path);
        return why;
    }

    /// How a placer lays a floor out, in words.
    fn placedText(placer: command.Placer) []const u8 {
        return switch (placer) {
            .columns => "in columns",
            .spine => "on a bus spine",
            .anneal => "packed by annealing",
            .spring => "pulled together by springs",
        };
    }

    fn applyNow(s: *Session, arena: Allocator, c: Command, out: *Writer) !View.Effect {
        switch (c) {
            // With none selected, goals start a planned factory.
            .goal => |words| {
                if (s.selected == null) try s.startPlan(arena, c, words, out) else try s.decide(c, out);
                // A goal taken closes the picker it may have come from.
                if (s.said_ok) s.view.picker_open = false;
            },
            .pass, .import, .@"export", .byproduct, .in, .out, .place, .stand, .turn, .toward, .undo => try s.decide(c, out),
            .pack => |placer| try s.setPacking(arena, c, placer, out),
            .plan => |words| {
                try s.startPlan(arena, c, words, out);
                if (s.said_ok) s.view.picker_open = false;
                // With no place yet, the guide asks where the base is.
                if (s.said_ok and s.view.guide and s.design.place == null) try s.guideAnswer(arena, out, .note);
            },
            .built => |n| {
                const number = n orelse s.view.latestCommitted();
                try s.markBuilt(arena, c, n, out);
                if (s.said_ok and s.view.guide) {
                    s.view.guide_built = number;
                    try s.note(out, "guide", try s.guideText(arena));
                }
            },
            .guide => |g| try s.guide(arena, c, g, out),
            .sheet => |n| try s.writeSheet(arena, c, n, out),
            .state => |words| try s.logState(arena, c, words, out),
            .next => try s.say(out, c, true, try s.nextText(arena)),
            .goals => |filter| try s.showGoals(arena, c, filter, out),
            .select => |which| try s.select(arena, c, which, out),
            .drop => {
                try s.drop(arena, c, out);
                if (s.said_ok and s.view.guide) try s.guideFresh(arena, out);
            },
            .save_design => |path| try s.saveDesign(arena, c, path, out),
            // A click on one of the window's buttons runs its command,
            // which the recording keeps.
            .click => |p| if (try s.view.buttonAt(arena, p.x, p.y)) |b| {
                // A button's line can name what lives in the view's memory,
                // such as a fix fac gave with the plan, which the line's
                // own work frees: it runs from its own copy.
                const line = try dupeCommand(arena, b.command);
                const effect = try s.applyNow(arena, line, out);
                try s.recordLine(line);
                return effect;
            } else switch (s.view.scene) {
                .map => {
                    const point = s.view.pickMap(p.x, p.y) orelse {
                        try s.say(out, c, false, s.view.message);
                        return .none;
                    };
                    // What a click means, as a line: the recording keeps it.
                    const meant: Command = switch (s.mapClick(point, .of(p))) {
                        .select => |k| {
                            const meant: Command = .{ .select = .{ .number = @intCast(k + 1) } };
                            try s.recordCamera();
                            try s.select(arena, meant, meant.select, out);
                            try s.recordLine(meant);
                            return .none;
                        },
                        // A factory of the world: picked, or with it picked
                        // already, gone into. The recording keeps which.
                        .pick, .enter => |k| {
                            const n = s.view.world.?.factories[k].number;
                            const meant: Command = if (s.view.picked == n) .{ .enter = n } else .{ .factory = n };
                            try s.recordCamera();
                            const effect = try s.applyNow(arena, meant, out);
                            try s.recordLine(meant);
                            return effect;
                        },
                        .origin => .{ .origin = point },
                        .place => .{ .place = point },
                        .stand => .{ .stand = point },
                        // A plain click on open ground moves nothing; with
                        // none selected it lets go of the picked factory.
                        .keep => {
                            if (s.selected == null) s.view.picked = null;
                            try s.say(out, c, true, (try s.keepText(arena))["click: ".len..]);
                            return .none;
                        },
                    };
                    s.view.picked = null;
                    try s.recordCamera();
                    try s.setOrigin(arena, meant, point, out);
                    try s.recordLine(meant);
                },
                .floor => {
                    s.view.select(p.x, p.y);
                    try s.say(out, c, s.view.selected != null, s.view.message);
                },
            },
            .origin => |p| try s.setOrigin(arena, c, p, out),
            .turn_toward => |p| {
                // Facing a point is the turn that does it: that is what the
                // design file keeps.
                const point: [2]f64 = .{ @as(f64, @floatFromInt(p.x)) / 100, @as(f64, @floatFromInt(p.y)) / 100 };
                const degrees = if (s.view.factory) |g| g.turnToward(point) else null;
                if (degrees) |d| {
                    try s.decide(.{ .turn = d }, out);
                } else {
                    try s.say(out, c, false, if (s.view.factory == null)
                        "no factory on the map to turn: it needs a goal and an origin"
                    else
                        "that point is the factory's middle: its input has no way to face it");
                }
            },
            .radius => |cm| {
                _ = try s.view.apply(c, out);
                try s.say(out, c, true, try arena.print("radius {f} m: {s}", .{ try map_point.cmToMeters(cm), try s.reachText(arena) }));
            },
            .save => {
                _ = try s.view.apply(c, out);
                s.stamps[0] = s.stampOf(s.state_path);
                // A saved radius changes which nodes fac picks for the ghost.
                try s.refreshFactory();
                try s.say(out, c, std.mem.startsWith(u8, s.view.message, "logged") or std.mem.startsWith(u8, s.view.message, "unchanged"), s.view.message);
            },
            .scene => |scene| {
                if (s.selected != null and scene.kind == .floor and scene.args.len == 0) {
                    try s.view.setScene(.floor, try s.floorArgs(arena));
                    if (s.design.goal.len == 0) s.view.message = no_goal;
                } else {
                    _ = try s.view.apply(c, out);
                }
                // A floor asked for and none to show: the map stays, and
                // says how to get one.
                if (scene.kind == .floor and s.view.scene == .map) {
                    try s.say(out, c, false, s.view.message);
                    return .none;
                }
                try s.say(out, c, s.view.scene == .map or s.view.laidFloor() != null, if (s.view.inside != null) try s.insideText(arena) else try s.sceneText(arena));
            },
            .commit => {
                try s.commit(arena, c, out);
                if (s.said_ok and s.view.guide) try s.guideFresh(arena, out);
            },
            .factory => |n| {
                _ = try s.view.apply(c, out);
                try s.say(out, c, s.view.picked == n, s.view.message);
            },
            .enter => {
                _ = try s.view.apply(c, out);
                try s.say(out, c, s.view.inside != null, if (s.view.inside != null) try s.insideText(arena) else s.view.message);
            },
            .leave => {
                const was = s.view.scene;
                _ = try s.view.apply(c, out);
                try s.say(out, c, was == .floor, s.view.message);
            },
            .terrain => {
                _ = try s.view.apply(c, out);
                try s.say(out, c, s.view.ground != null, s.view.message);
            },
            .floors => {
                _ = try s.view.apply(c, out);
                const said = try arena.dupe(u8, s.view.message); // laying the floor again frees the scene's memory
                // The planned factories on the map, and the design's floor
                // when it shows, are laid out the new way too.
                if (s.view.inside == null) try s.refreshScene();
                for (s.planned.items, 0..) |*slot, k| {
                    if (s.selected != k) try s.layParked(slot);
                }
                try s.syncPlanned();
                try s.say(out, c, s.view.world_note.len == 0, said);
            },
            .line, .car, .simulate, .line_drop, .line_extend, .via, .trains, .lines_tool, .line_drag => {
                _ = try s.view.apply(c, out);
                var said = s.view.message;
                var ok = !std.mem.startsWith(u8, said, "no ") and std.mem.find(u8, said, "not") == null;
                if (try s.logRails(arena)) |why| {
                    said = try arena.print("{s}; but the state did not keep it: {s}", .{ said, why });
                    ok = false;
                }
                try s.say(out, c, ok, said);
            },
            .scout => |area| try s.scout(arena, c, area, out),
            .pick => |rank| try s.pick(arena, c, rank, out),
            .show => try s.say(out, c, true, try s.showText(arena)),
            .help => try s.say(out, c, true, help_text),
            .dump => _ = try s.view.apply(c, out),
            .shot, .quit, .wait, .settle => {
                if (c == .shot or c == .quit) try s.say(out, c, true, "");
                return s.view.apply(c, out);
            },
            else => {
                const effect = try s.view.apply(c, out);
                if (!c.movesCamera()) try s.say(out, c, true, "");
                return effect;
            },
        }
        return .none;
    }

    /// What a left click on the map at `point` does: the window's hint says
    /// it before the click, and `click` does it, so the two never differ.
    pub const MapClick = union(enum) {
        /// Select this planned factory, by its index: a click on its box,
        /// when it is not the selected one.
        select: usize,
        /// Pick this factory of the world, by its index, with no planned
        /// factory selected: it says what it is.
        pick: usize,
        /// Go inside this factory of the world, by its index: it is the
        /// one picked.
        enter: usize,
        /// Set the map's origin (`fac map`, none selected).
        origin,
        /// Move the selected factory's place: the origin its nodes are
        /// picked around.
        place,
        /// Move the selected factory's box, leaving its place.
        stand,
        /// Nothing: a plain click on open ground, where moving what stands
        /// there takes a Ctrl-click (or a Shift-click for a design's
        /// place). With none selected it lets go of the picked factory.
        keep,
    };

    /// Which click: a plain one, a Shift-click (`place`), or a Ctrl-click
    /// (`move`). Only the last two move what already stands on the map.
    pub const ClickHow = enum {
        plain,
        place,
        move,

        pub fn of(click: anytype) ClickHow {
            return if (click.place) .place else if (click.move) .move else .plain;
        }
    };

    /// What a click on the map at `point` does. A plain click picks or
    /// selects, and sets an origin or a place where there is none yet; it
    /// never moves one that stands: that takes a Ctrl-click (`move`), or
    /// for a design's place a Shift-click (`place`).
    pub fn mapClick(s: *const Session, point: map_point.MapPoint, how: ClickHow) MapClick {
        const meters: view_mod.ghost.Point = .{ @as(f64, @floatFromInt(point.x)) / 100, @as(f64, @floatFromInt(point.y)) / 100 };
        // A planned factory's box, not the selected one's, selects it.
        for (s.planned.items, 0..) |slot, k| {
            if (s.selected == k) continue;
            const g = slot.ghost orelse continue;
            if (view_mod.world_scene.holds(g, meters)) return .{ .select = k };
        }
        // With none selected, a factory of the world is picked.
        if (s.selected == null) {
            if (s.view.world) |w| if (w.at(meters)) |k| return if (s.view.picked == w.factories[k].number) .{ .enter = k } else .{ .pick = k };
            return if (s.view.origin == null or how != .plain) .origin else .keep;
        }
        // A design with no place yet takes the first click as its place.
        if (s.view.origin == null) return .place;
        // In a design a Ctrl-click moves the factory's box and leaves the
        // origin its nodes are picked around; a Shift-click moves that
        // origin. With a line the box stands on it, so either moves the
        // place.
        return switch (how) {
            .plain => .keep,
            .place => .place,
            .move => if (s.design.toward != null) .place else .stand,
        };
    }

    /// What a plain click on open ground says: nothing moved, and the
    /// click that moves it.
    fn keepText(s: *const Session, arena: Allocator) Allocator.Error![]const u8 {
        const k = s.selected orelse return "click: nothing moves; ctrl-click moves the origin here";
        return arena.print("click: nothing moves; ctrl-click moves planned factory {d}'s box here, shift-click its place", .{k + 1});
    }

    /// What a left click at pixel `px`, `py` will do, in a line for the
    /// window to show by the mouse; null where a click does nothing. Changes
    /// nothing, so the window asks it every frame.
    pub fn clickHint(s: *const Session, arena: Allocator, px: f64, py: f64, how: ClickHow) Allocator.Error!?[]const u8 {
        // A button takes the click before the scene under it: the hint
        // names the line it runs, as typed.
        if (try s.view.buttonAt(arena, px, py)) |b| {
            var line: Writer.Allocating = .init(arena);
            command.format(b.command, &line.writer) catch return null;
            return try arena.print("click: {s}", .{line.written()});
        }
        switch (s.view.scene) {
            .map => {
                const point = switch (s.view.mapAt(px, py)) {
                    .point => |p| p,
                    .no_ground, .off_map => return null,
                };
                const n = if (s.selected) |k| k + 1 else 0;
                return switch (s.mapClick(point, how)) {
                    .select => |k| try arena.print("click: select planned factory {d}, {s}", .{ k + 1, try std.mem.join(arena, " ", s.planned.items[k].design.goal) }),
                    .pick => |k| try arena.print("click: pick factory {d}, {s}; Enter goes inside", .{ s.view.world.?.factories[k].number, s.view.world.?.factories[k].goals }),
                    .enter => |k| try arena.print("click: go inside factory {d}", .{s.view.world.?.factories[k].number}),
                    .origin => if (s.view.origin == null) "click: set the origin here" else "ctrl-click: move the origin here",
                    .place => if (s.view.origin == null)
                        try arena.print("click: place planned factory {d} here; fac picks its nodes around it", .{n})
                    else
                        try arena.print("shift-click: move planned factory {d}'s place here; fac picks its nodes around it", .{n}),
                    .stand => try arena.print("ctrl-click: move planned factory {d}'s box here; shift-click: its place", .{n}),
                    .keep => try s.keepText(arena),
                };
            },
            .floor => {
                const f = s.view.laidFloor() orelse return null;
                const at = s.view.floorAt(px, py) orelse
                    return if (s.view.selected != null) "click: clear the selection" else null;
                if (s.view.selected) |now| if (std.meta.eql(at, now)) return null;
                return switch (at) {
                    .block => |i| try arena.print("click: select block {s}, {s}", .{ f.blocks[i].label, f.blocks[i].machine.name }),
                    .input => |i| try arena.print("click: select input {s}", .{f.inputs[i].item.name}),
                    .output => |i| try arena.print("click: select output {s}", .{f.outputs[i].item.name}),
                };
            },
        }
    }

    /// A key's question before it does what cannot be taken back: the
    /// window asks for the same key again. Null when the command can go at
    /// once: it changes nothing that would be lost, or it fails and says why.
    pub const Ask = struct {
        /// What the key will do, and how to go on or stop.
        prompt: []const u8,
        /// What another key leaves as it was, in a line.
        kept: []const u8,
    };

    /// A key of the window, as its `?` list shows it.
    pub const Key = struct {
        /// The key as a person presses it: "S", "Shift-S", "[ ]", "Left drag".
        key: []const u8,
        /// What it does, in a few words.
        does: []const u8,
        /// Why it does nothing now, when it does nothing; null when it acts.
        why: ?[]const u8 = null,
    };

    /// Keys that go together, under a title; `why` when none of them act
    /// now, said once for the group.
    pub const KeyGroup = struct {
        title: []const u8,
        why: ?[]const u8 = null,
        keys: []const Key,
    };

    /// Every key of the window, grouped, each saying what it does now or
    /// why it does nothing: the window's `?` list, and the answer to a key
    /// pressed when it has nothing to do (`keyWhy`), so the two agree.
    pub fn keyGroups(s: *const Session, arena: Allocator) Allocator.Error![]const KeyGroup {
        const v = &s.view;
        const on_map = v.scene == .map;
        const picked = s.selected != null;
        const goals = picked and s.design.goal.len > 0;
        const not_picked = s.notPickedText();
        const on_floor_only: []const u8 = "on the floor: M shows it";
        const on_map_only: []const u8 = "on the map: M shows it";
        const world_n = if (v.world) |w| w.factories.len else 0;
        const no_world_pick: []const u8 = if (world_n > 0) "no factory picked: click one on the map, its chip, or Tab to the next" else "no factories in your state yet: 'commit' a planned one";

        var groups: std.ArrayList(KeyGroup) = .empty;
        try groups.append(arena, .{ .title = "Look around", .keys = try arena.dupe(Key, &.{
            .{ .key = "Left drag", .does = "orbit the camera: right looks right, down looks down" },
            .{ .key = "H", .does = if (v.hud_open) "fold the panel back to what matters now" else "show the panel's every line" },
            .{ .key = "Right drag", .does = "pan" },
            .{ .key = "Wheel", .does = "zoom" },
            .{ .key = "F", .does = "frame the whole scene" },
            .{ .key = "T", .does = "look straight down" },
            .{ .key = "V", .does = if (v.camera.goal.ortho) "back to perspective" else "isometric view" },
            .{
                .key = "M",
                .does = if (!on_map) "back to the map" else if (picked) "show the planned factory's floor" else if (v.picked) |n| try arena.print("go inside factory {d}", .{n}) else "go inside the picked factory",
                .why = if (on_map and !picked and v.picked == null) no_world_pick else null,
            },
        }) });

        const n_scout = if (v.scout) |sc| sc.candidates.len else 0;
        try groups.append(arena, .{ .title = "The map", .why = if (on_map) null else on_map_only, .keys = try arena.dupe(Key, &.{
            .{ .key = "Click", .does = if (picked)
                (if (v.origin == null) "place the planned factory; a click on another's box selects it" else "select another planned factory by its box; moves nothing")
            else if (v.origin == null)
                (if (world_n > 0) "pick a factory; elsewhere, set the origin" else "set the origin")
            else if (world_n > 0) "pick a factory; moves nothing" else "moves nothing: Ctrl-click moves the origin" },
            .{ .key = "Ctrl-click", .does = if (picked) "move the planned factory's box there (U undoes it)" else "move the origin there", .why = if (picked or v.origin != null) null else "no origin yet: a click sets it" },
            .{ .key = "Shift-click", .does = "move the planned factory's place: fac picks its nodes around it (U undoes it)", .why = if (picked) null else needs_plan },
            .{ .key = "[ ]", .does = try arena.print("radius smaller, larger (now {d} m)", .{@divTrunc(v.radius_cm, 100)}) },
            .{ .key = "S", .does = "log the origin and radius to your state", .why = if (v.origin == null) "no origin yet: click the map first" else null },
            .{ .key = "Shift-S", .does = "scout places for the goals", .why = if (goals) null else if (picked) no_goal else needs_plan },
            .{
                .key = "1-9",
                .does = "take that place of the scout",
                .why = if (n_scout > 0) null else if (goals) "no scout yet: Shift-S scouts first" else if (picked) no_goal else needs_plan,
            },
            .{ .key = "G", .does = if (v.terrain) "show the flat map" else "show the ground" },
        }) });

        try groups.append(arena, .{ .title = "The world's factories", .why = if (!on_map) on_map_only else if (world_n == 0) no_world_pick else null, .keys = try arena.dupe(Key, &.{
            .{ .key = "Click", .does = "pick a factory; click it again (or double-click) to go inside", .why = if (picked) "a planned factory is selected: Shift-Tab selects none" else null },
            .{ .key = "Enter", .does = if (v.picked) |n| try arena.print("go inside factory {d}", .{n}) else "go inside the picked factory", .why = if (v.picked == null) no_world_pick else null },
        }) });

        try groups.append(arena, .{ .title = "The floor", .why = if (on_map) on_floor_only else null, .keys = try arena.dupe(Key, &.{
            .{ .key = "Click", .does = "select a block, an input, or an output" },
        }) });

        const tab_world = s.planned.items.len == 0 and world_n > 0;
        try groups.append(arena, .{ .title = "Planned factories", .keys = try arena.dupe(Key, &.{
            .{ .key = "Tab", .does = if (tab_world) "pick the world's next factory" else "select the next", .why = if (s.planned.items.len > 0 or tab_world) null else needs_plan },
            .{ .key = "Shift-Tab", .does = if (tab_world) "pick the world's factory before" else "select none", .why = if (picked or tab_world) null else "none selected" },
            .{ .key = "Del", .does = "drop the selected one (asks first when only this session keeps it)", .why = if (picked) null else "none selected" },
        }) });

        const in = s.design.in orelse command.Side.default_in;
        const out_side = s.design.out orelse command.Side.default_out;
        const selected_input = if (v.selected) |sel| sel != .block else false;
        try groups.append(arena, .{
            .title = if (s.selected) |k| try arena.print("Planned factory {d}", .{k + 1}) else "The selected factory",
            .why = if (picked) null else not_picked,
            .keys = try arena.dupe(Key, &.{
                .{
                    .key = "P",
                    .does = "pass the selected input or output: its extractors run at full clock",
                    .why = if (on_map) on_floor_only else if (!selected_input) "nothing to pass: click an input or an output on the floor first" else null,
                },
                .{ .key = "I", .does = try arena.print("turn the input side: {t} now, {t} next", .{ in, in.clockwise() }) },
                .{ .key = "O", .does = try arena.print("turn the output side: {t} now, {t} next", .{ out_side, out_side.clockwise() }) },
                .{ .key = "R", .does = "face its input toward the mouse", .why = if (on_map) null else on_map_only },
                .{ .key = "Shift-R", .does = try arena.print("turn 15 degrees clockwise (now {d})", .{s.design.turn}) },
                .{ .key = "L", .does = "run its transport line toward the mouse", .why = if (on_map) null else on_map_only },
                .{ .key = "Shift-L", .does = "let fac pick its line" },
                .{ .key = "U", .does = "undo this session's last decision", .why = if (s.undoable.items.len > 0) null else "nothing of this session's to undo yet" },
                .{ .key = "C", .does = "commit it to your state log (asks first)", .why = if (goals) null else no_goal },
            }),
        });

        try groups.append(arena, .{ .title = "The play loop: the panel on the map's right", .why = if (on_map) null else on_map_only, .keys = try arena.dupe(Key, &.{
            .{ .key = "N", .does = "what's next: where the loop stands" },
            .{ .key = "F1", .does = if (v.guide) "close the guide" else "the guide: a step at a time, from what to make to built" },
            .{ .key = "Click", .does = "a panel button: pick a goal, its rate, a fit, commit, mark built" },
            .{ .key = "Type", .does = "with the goal picker open: narrow it; Enter takes the first, Esc closes" },
        }) });

        try groups.append(arena, .{ .title = "The window", .keys = try arena.dupe(Key, &.{
            .{ .key = "/", .does = "type a command, as in the terminal" },
            .{ .key = "?", .does = "this list; ? or Esc closes it" },
            .{ .key = "F12", .does = "save a shot of the window" },
            .{ .key = "Esc", .does = if (!on_map) "back to the map" else "quit (asks first when a plan would be lost)" },
            .{ .key = "Backspace", .does = "back to the map", .why = if (!on_map) null else "on the map already: Enter goes inside a picked factory" },
        }) });
        return groups.items;
    }

    /// What to do when a key needs a planned factory and none is selected.
    fn notPickedText(s: *const Session) []const u8 {
        return if (s.planned.items.len > 0)
            "no planned factory selected: Tab selects one, or type 'plan <item> <rate>' to start another"
        else
            "no planned factory yet: type 'plan <item> <rate>' to start one, such as 'plan rip 5'";
    }

    /// Why `key` (as `Key.key` names it) does nothing now, which the window
    /// shows when it is pressed: its own reason, else its group's.
    /// Null when the key acts now, or the list has no such key.
    pub fn keyWhy(s: *const Session, arena: Allocator, key: []const u8) Allocator.Error!?[]const u8 {
        for (try s.keyGroups(arena)) |group| for (group.keys) |k| {
            if (!std.mem.eql(u8, k.key, key)) continue;
            // The group's reason comes first: it is why the key's own
            // would not even come up.
            const why = group.why orelse k.why orelse continue;
            // The list says it short under each key; pressed, it says how.
            return if (why.ptr == needs_plan.ptr) s.notPickedText() else why;
        };
        return null;
    }

    /// The question to ask before `c`, when a key sent it: commit logs to
    /// the state, drop loses a planned factory kept only in the session, and
    /// quit loses every one kept only in the session.
    pub fn askFirst(s: *const Session, arena: Allocator, c: Command) Allocator.Error!?Ask {
        switch (c) {
            .commit => {
                const k = s.selected orelse return null;
                if (s.design.goal.len == 0) return null;
                return .{
                    .prompt = try arena.print("Commit planned factory {d}, {s}, to your state log? Press C again to commit; any other key keeps it planned.", .{ k + 1, try std.mem.join(arena, " ", s.design.goal) }),
                    .kept = try arena.print("not committed: planned factory {d} stays planned", .{k + 1}),
                };
            },
            .drop => {
                const k = s.selected orelse return null;
                if (s.design_path != null) return null;
                return .{
                    .prompt = try arena.print("Drop planned factory {d}, {s}? Only this session keeps it, so its decisions go. Press Del again to drop it; any other key keeps it.", .{ k + 1, try std.mem.join(arena, " ", s.design.goal) }),
                    .kept = try arena.print("not dropped: planned factory {d} stays", .{k + 1}),
                };
            },
            .quit => {
                var unsaved: std.ArrayList([]const u8) = .empty;
                for (s.planned.items, 0..) |slot, k| {
                    const path = if (s.selected == k) s.design_path else slot.path;
                    if (path == null) try unsaved.append(arena, try arena.print("{d}", .{k + 1}));
                }
                if (unsaved.items.len == 0) return null;
                const many = unsaved.items.len > 1;
                return .{
                    .prompt = try arena.print("Quit and lose planned factor{s} {s}? Only this session keeps {s}: C commits, 'save <file>' keeps one in a file. Press Esc again to quit; any other key stays.", .{
                        if (many) "ies" else "y",
                        try std.mem.join(arena, ", ", unsaved.items),
                        if (many) "them" else "it",
                    }),
                    .kept = "still open: nothing lost",
                };
            },
            else => return null,
        }
    }

    /// `origin`, a map click in `fac map`: the origin to save; in a design,
    /// `place`, a decision.
    fn setOrigin(s: *Session, arena: Allocator, c: Command, p: map_point.MapPoint, out: *Writer) !void {
        if (s.selected != null or c == .place) return s.decide(if (c == .stand) .{ .stand = p } else .{ .place = p }, out);
        s.view.setOrigin(p);
        try s.say(out, c, true, try arena.print("origin {f}: {s}; 'save' logs it to your state", .{ p, try s.reachText(arena) }));
    }

    /// Makes a decision: logged to the design file only when it changes the
    /// design and fac lays the design out, as fac logs a state event only
    /// when it changes the state and reads.
    fn decide(s: *Session, c: Command, out: *Writer) !void {
        if (s.selected == null) return s.say(out, c, false, no_planned);
        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch.deinit();
        const t = scratch.allocator();
        const a = s.arena.allocator();
        // An edit made outside since the last look comes in first, so the
        // line appended keeps it and the session shows it.
        try s.reloadDesign(out);
        if (s.file_bad) |problem| return s.say(out, c, false, try t.print("not logged: {s}; fix it first", .{problem}));
        if (c == .undo) return s.undo(t, out);
        if ((c == .stand or c == .turn) and s.design.toward != null)
            return s.say(out, c, false, "not logged: the transport line stands and turns the box, its ingress at the place and its input along the line; move the place or the line, or 'toward none' to place the box by hand");
        const kept = try dupeCommand(a, c);
        var trial: std.ArrayList(Command) = .empty;
        try trial.appendSlice(a, s.log.items);
        try trial.append(a, kept);
        const next = try design.replay(a, trial.items); // the log read, and this is no undo
        if (next.eql(s.design)) {
            // Not logged, but still this session's: an undo after it takes
            // it back, and changes nothing.
            try s.undoable.append(a, .{ .command = kept, .logged = false });
            return s.say(out, kept, true, "unchanged: the design already says so");
        }
        if (try s.refusal(t, next)) |why| return s.say(out, kept, false, why);
        s.log = trial;
        s.design = next;
        try s.appendDesign(kept);
        try s.undoable.append(a, .{ .command = kept, .logged = true });
        try s.refreshScene();
        var line: Writer.Allocating = .init(t);
        try command.format(kept, &line.writer);
        try s.say(out, kept, true, try t.print("logged {s}: {s}", .{ line.written(), try s.nowText(t) }));
    }

    /// Takes back this session's latest decision: logs `undo` when that
    /// decision was logged. A decision made before the session stays: its
    /// line comes out of the file, so a recording replays alike on the file
    /// it changed.
    fn undo(s: *Session, t: Allocator, out: *Writer) !void {
        const c: Command = .undo;
        const last = s.undoable.pop() orelse return s.say(out, c, false, if (s.design_path) |path|
            try t.print("nothing of this session's to undo: an earlier decision comes out of {s} when you remove its line", .{path})
        else
            "nothing of this session's to undo for this planned factory");
        var line: Writer.Allocating = .init(t);
        try command.format(last.command, &line.writer);
        if (!last.logged) return s.say(out, c, true, try t.print("undid {s}: it had changed nothing", .{line.written()}));
        const a = s.arena.allocator();
        var trial: std.ArrayList(Command) = .empty;
        try trial.appendSlice(a, s.log.items);
        try trial.append(a, .undo);
        // The session's logged decisions are still in effect: an edit made
        // outside empties `undoable`.
        const next = try design.replay(a, trial.items);
        if (try s.refusal(t, next)) |why| {
            try s.undoable.append(a, last);
            return s.say(out, c, false, why);
        }
        s.log = trial;
        s.design = next;
        try s.appendDesign(.undo);
        try s.refreshScene();
        try s.say(out, c, true, try t.print("undid {s}: {s}", .{ line.written(), try s.nowText(t) }));
    }

    /// Why fac does not lay `next` out, as the answer to a decision; null
    /// when it does, or has no goal yet to lay out.
    fn refusal(s: *Session, t: Allocator, next: Design) !?[]const u8 {
        if (next.goal.len == 0) return null;
        var words: std.ArrayList([]const u8) = .empty;
        try words.appendSlice(t, &.{ "layout", "floor" });
        try words.appendSlice(t, try next.args(t));
        // The line runs from the design's place, not the state's origin.
        if (next.place) |p| try words.appendSlice(t, &.{ "--origin", try t.print("{f}", .{p}) });
        try words.appendSlice(t, s.view.packWordsAfter(words.items));
        const result = try s.view.runFac(t, words.items);
        if (result.code == view_mod.exit_ok) return null;
        return try t.print("not logged: {s}", .{view_mod.messageOf(t, result.stderr)});
    }

    /// What a decision leaves: the floor, or on the map what is in reach.
    fn nowText(s: *Session, t: Allocator) ![]const u8 {
        const now = if (s.view.scene == .floor) try s.floorText(t) else try s.reachText(t);
        // A decision that leaves the plan too big for the state says so,
        // with fac's ways to make it fit.
        if (s.view.factory) |g| if (g.misfit.len > 0) {
            const bare = "; does not fit your state";
            const head = if (std.mem.endsWith(u8, now, bare)) now[0 .. now.len - bare.len] else now;
            return t.print("{s}; it {s}", .{ head, g.misfit });
        };
        return now;
    }

    /// Reads the state's origin, radius, and world again; a design's place
    /// stays on the map, and each planned factory is laid out on the state
    /// as it is now.
    fn loadState(s: *Session) !void {
        try s.view.loadState();
        s.showOrigin();
        try s.refreshFactory();
        for (s.planned.items, 0..) |*slot, k| {
            if (s.selected != k) try s.layParked(slot);
        }
        try s.syncPlanned();
    }

    /// Lays the design's factory out on the map, at its place turned as it
    /// says, or takes it off when there is no goal.
    fn refreshFactory(s: *Session) !void {
        if (s.selected == null) return s.view.clearFactory("");
        if (s.design.goal.len == 0) return s.view.clearFactory("");
        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch.deinit();
        const t = scratch.allocator();
        try s.view.layFactory(try s.design.args(t), try s.design.planArgs(t), s.design.stand, s.design.turn);
    }

    /// In a design, the map shows its place, or the state's origin when it
    /// has none: an undone place does not linger to be saved.
    fn showOrigin(s: *Session) void {
        if (s.selected != null) s.view.setOrigin(s.design.place orelse s.view.state_origin);
    }

    /// Lays the design's floor out again, the camera where it is, and puts
    /// its place on the map.
    fn refreshScene(s: *Session) !void {
        s.showOrigin();
        try s.refreshFactory();
        // Inside a factory of the world, reading the world again lays it.
        if (s.view.scene != .floor or s.view.inside != null) return;
        // The view's own floor words are in the scene's memory, which laying
        // out again resets: copy them first.
        const a = s.arena.allocator();
        const args = if (s.selected != null) try s.floorArgs(a) else if (s.view.floor) |f| try dupeWords(a, f.args[2..]) else return;
        try s.view.layOut(.floor, args);
        if (s.selected != null and s.design.goal.len == 0) s.view.message = no_goal;
    }

    /// The design's floor, as fac lays it out at the design's place.
    fn floorArgs(s: *Session, arena: Allocator) Allocator.Error![]const []const u8 {
        var words: std.ArrayList([]const u8) = .fromOwnedSlice(@constCast(try s.design.args(arena)));
        if (s.design.place) |p| try words.appendSlice(arena, &.{ "--origin", try arena.print("{f}", .{p}) });
        // Laid as its own packing says, else as the world's floors are:
        // as it will be once committed.
        try words.appendSlice(arena, s.view.packWordsAfter(words.items));
        return words.items;
    }

    /// Logs the design to the state: its place as the origin and the
    /// radius, as `save` does, then the plan as `fac state commit` with its
    /// choices. fac logs only what changes.
    fn commit(s: *Session, arena: Allocator, c: Command, out: *Writer) !void {
        if (s.selected == null) return s.say(out, c, false, no_planned);
        if (s.design.goal.len == 0) return s.say(out, c, false, "nothing to commit: the design has no goal yet");
        var said: std.ArrayList([]const u8) = .empty;
        var ok = true;
        const radius = try arena.print("{f}", .{try map_point.cmToMeters(s.view.radius_cm)});
        if (s.design.place) |p| {
            for ([_][]const []const u8{
                &.{ "state", "origin", try arena.print("{f}", .{p}) },
                &.{ "state", "radius", radius },
            }) |words| {
                const result = try s.view.runFac(arena, words);
                ok = result.code == view_mod.exit_ok;
                try said.append(arena, if (ok) try view_mod.loggedOf(arena, result.stdout) else view_mod.messageOf(arena, result.stderr));
                if (!ok) break;
            }
        }
        if (ok) {
            var words: std.ArrayList([]const u8) = .empty;
            try words.appendSlice(arena, &.{ "state", "commit" });
            try words.appendSlice(arena, try s.design.args(arena));
            const result = try s.view.runFac(arena, words.items);
            ok = result.code == view_mod.exit_ok;
            try said.append(arena, if (ok) try view_mod.loggedOf(arena, result.stdout) else view_mod.messageOf(arena, result.stderr));
        }
        // Committed, a planned factory kept only in the session is in the
        // world now: it leaves the planned ones.
        if (ok and s.design_path == null) {
            try said.append(arena, try arena.print("planned factory {d} is in the world now, committed", .{s.selected.? + 1}));
            try s.removeSelected();
        }
        try s.loadState();
        s.stamps[0] = s.stampOf(s.state_path);
        try s.say(out, c, ok, try std.mem.join(arena, "; ", said.items));
    }

    /// Shows the goal picker, narrowed by `filter`, or with null takes it
    /// off, and lists what it offers.
    fn showGoals(s: *Session, arena: Allocator, c: Command, filter: ?[]const u8, out: *Writer) !void {
        s.view.setPicker(filter != null, filter orelse "");
        if (filter == null) return s.say(out, c, true, "the goal picker is closed");
        if (s.view.scene != .map) {
            s.view.picker_open = false;
            return s.say(out, c, false, "the goal picker is on the map: M or 'scene map' first");
        }
        const items = try s.view.pickerItems(arena);
        if (items.len == 0) return s.say(out, c, false, try arena.print("no item a recipe makes has '{s}' in its name", .{s.view.pickerFilter()}));
        var names: std.ArrayList([]const u8) = .empty;
        for (items) |item| try names.append(arena, item.name);
        try s.say(out, c, true, try arena.print("pick a goal{s}: {s}; a click on one {s} it at 1 a minute", .{
            if (s.view.picker_len > 0) try arena.print(" with '{s}'", .{s.view.pickerFilter()}) else "",
            try std.mem.join(arena, ", ", names.items),
            if (s.selected != null) "makes it the selected factory's goal," else "plans",
        }));
    }

    /// Logs a committed factory of the world built, as `fac state built`
    /// at its place: factory `n`, or the one the play panel names (the
    /// picked one when it is committed, else the latest). Its place becomes
    /// your origin first, as moving back to a factory to log it does.
    fn markBuilt(s: *Session, arena: Allocator, c: Command, n: ?u32, out: *Writer) !void {
        const number = n orelse s.view.latestCommitted() orelse
            return s.say(out, c, false, "nothing committed to mark built: commit a planned factory first (C)");
        const f = s.view.worldFactory(number) orelse
            return s.say(out, c, false, try arena.print("no factory {d} in your state", .{number}));
        if (f.status == .built) return s.say(out, c, false, try arena.print("factory {d} is built already: plan the next one on top of it", .{number}));
        var said: std.ArrayList([]const u8) = .empty;
        var ok = true;
        if (f.place) |m| {
            const p: map_point.MapPoint = .{ .x = @intFromFloat(@round(m[0] * 100)), .y = @intFromFloat(@round(m[1] * 100)) };
            const here = if (s.view.state_origin) |o| o.x == p.x and o.y == p.y else false;
            if (!here) {
                const result = try s.view.runFac(arena, &.{ "state", "origin", try arena.print("{f}", .{p}) });
                ok = result.code == view_mod.exit_ok;
                try said.append(arena, if (ok) try arena.print("moved to factory {d} at {f}", .{ number, p }) else view_mod.messageOf(arena, result.stderr));
            }
        }
        if (ok) {
            const result = try s.view.runFac(arena, &.{ "state", "built" });
            ok = result.code == view_mod.exit_ok;
            try said.append(arena, if (ok) try arena.print("factory {d} built, {s}: {s}", .{ number, f.goals, noteOf(arena, result.stdout) orelse "logged" }) else view_mod.messageOf(arena, result.stderr));
        }
        try s.loadState();
        s.stamps[0] = s.stampOf(s.state_path);
        try s.say(out, c, ok, try std.mem.join(arena, "; ", said.items));
    }

    /// Writes factory n's build sheet, as `fac sheet` gives it, to a
    /// Markdown file beside the state: with no n, the picked factory, else
    /// the one fac picks.
    fn writeSheet(s: *Session, arena: Allocator, c: Command, n: ?u32, out: *Writer) !void {
        var args: std.ArrayList([:0]const u8) = .empty;
        try args.append(arena, "sheet");
        if (n orelse s.view.picked) |number| try args.append(arena, try arena.dupeSentinel(u8, try arena.print("{d}", .{number}), 0));
        try args.appendSlice(arena, &.{ "--state", try arena.dupeSentinel(u8, s.state_path, 0) });
        // Floors laid out as the window lays them.
        for (s.view.packWords()) |word| try args.append(arena, try arena.dupeSentinel(u8, word, 0));
        var stdout: Writer.Allocating = .init(arena);
        var stderr: Writer.Allocating = .init(arena);
        const code = try s.view.fac.run(arena, args.items, &stdout.writer, &stderr.writer);
        if (code != view_mod.exit_ok) {
            const said = view_mod.firstLine(stderr.written());
            return s.say(out, c, false, if (std.mem.startsWith(u8, said, "fac: ")) said["fac: ".len..] else said);
        }
        const text = stdout.written();
        const number = sheetNumber(text) orelse return s.say(out, c, false, "fac gave no build sheet");
        const name = try arena.print("fac-sheet-{d}.md", .{number});
        const path = if (std.fs.path.dirname(s.state_path)) |dir| try std.fs.path.join(arena, &.{ dir, name }) else name;
        s.dir.writeFile(s.io, .{ .sub_path = path, .data = text }) catch |err|
            return s.say(out, c, false, try arena.print("cannot write {s}: {t}", .{ path, err }));
        try s.say(out, c, true, try arena.print("wrote factory {d}'s build sheet to {s}: what to bring and place in the game, in order, a box to tick on each line", .{ number, path }));
    }

    /// Logs a setting to the state, as `fac state <words>`: a plan's fix
    /// (tier, power, radius) or an unlock. The map and the planned
    /// factories take it at once.
    fn logState(s: *Session, arena: Allocator, c: Command, words: []const []const u8, out: *Writer) !void {
        var args: std.ArrayList([]const u8) = .empty;
        try args.append(arena, "state");
        try args.appendSlice(arena, words);
        const result = try s.view.runFac(arena, args.items);
        const ok = result.code == view_mod.exit_ok;
        const said = if (ok) try view_mod.loggedOf(arena, result.stdout) else view_mod.messageOf(arena, result.stderr);
        try s.loadState();
        s.stamps[0] = s.stampOf(s.state_path);
        // The selected factory is laid out again under the new state: say
        // whether it fits now.
        const now = if (s.selected != null and s.design.goal.len > 0) try arena.print("; planned factory {d} {s}", .{
            s.selected.? + 1,
            if (s.view.factory) |g| (if (g.misfit.len > 0) g.misfit else "fits now") else "has no box on the map",
        }) else "";
        try s.say(out, c, ok, try arena.print("{s}{s}", .{ said, now }));
    }

    /// Where the play loop stands and what to do next, as the play panel's
    /// title says when clicked (`next`).
    fn nextText(s: *Session, arena: Allocator) Allocator.Error![]const u8 {
        const v = &s.view;
        const k = if (s.selected) |sel| sel + 1 else 0;
        return switch (v.playStep()) {
            .fix => try arena.print("next: planned factory {d} {s}. A Fit button takes one of fac's ways", .{ k, if (v.factory) |g| g.misfit else "does not fit" }),
            .none => try arena.print("next: planned factory {d} {s}; change its goal or its place", .{ k, if (v.factory) |g| (if (g.misfit.len > 0) g.misfit else "does not fit your state") else "does not fit your state" }),
            .commit => try arena.print("next: planned factory {d} fits. Commit it (C, or the Commit button) to hold its power and nodes, then build it in game", .{k}),
            .build => blk: {
                const n = v.latestCommitted().?;
                const goals = if (v.worldFactory(n)) |f| f.goals else "";
                break :blk try arena.print("next: factory {d}, {s}, is committed. Build it in game, then mark it built (the Build button, or 'built {d}'); then plan the next goal on top", .{ n, goals, n });
            },
            .move => "next: your origin moved. Log it (S, or the Move button) so plans pick nodes around it",
            .pick => blk: {
                var short: std.ArrayList([]const u8) = .empty;
                if (v.world) |w| for (w.factories) |f| {
                    if (f.short.len > 0) try short.append(arena, try arena.print("factory {d} is short of {s}", .{ f.number, f.short }));
                };
                const lead = if (v.origin == null) "click the map where you build, then pick" else "pick";
                if (short.items.len > 0) break :blk try arena.print("next: {s} a goal (the Plan button, or 'plan <item> <rate>'); {s}", .{ lead, try std.mem.join(arena, "; ", short.items) });
                break :blk try arena.print("next: {s} a goal (the Plan button, or 'plan <item> <rate>'): fac plans it on top of what stands", .{lead});
            },
        };
    }

    // ------------------------------------------------------------ guide

    /// `guide`: the guided run, one question at a time in the play panel's
    /// place. It opens at the step that stands (and with a factory just
    /// built, at what to make next), closes, takes the spot it shows, or
    /// shows the next spot fac found on land.
    fn guide(s: *Session, arena: Allocator, c: Command, g: command.Guide, out: *Writer) !void {
        const v = &s.view;
        switch (g) {
            .on => {
                v.guide = true;
                v.guide_built = null;
                if (v.scene != .map) try v.leave();
                if (v.guideStep() == .goal) v.setPicker(true, "");
                try s.guideAnswer(arena, out, .{ .say = c });
            },
            .off => {
                v.guide = false;
                v.picker_open = false;
                try s.say(out, c, true, "the guide is closed: the play panel shows every step; F1 or 'guide' opens it again");
            },
            .here => {
                if (!v.guide) return s.say(out, c, false, "the guide is not open: 'guide' (F1) opens it");
                if (v.guideStep() != .spot or v.factory == null) return s.say(out, c, false, "no spot to take: the guide takes one once a planned factory stands on the map");
                v.guide_here = true;
                try s.guideAnswer(arena, out, .{ .say = c });
            },
            .spot => {
                if (!v.guide) return s.say(out, c, false, "the guide is not open: 'guide' (F1) opens it");
                if (s.selected == null or s.design.goal.len == 0) return s.say(out, c, false, "no planned factory to find a spot for: pick what to make first");
                v.guide_here = false;
                try s.guideSpot(arena, v.guide_rank + 1, out, .{ .say = c });
            },
        }
    }

    /// After a commit or a drop: the next question is the goal, or the
    /// build, and the scout is done with.
    fn guideFresh(s: *Session, arena: Allocator, out: *Writer) !void {
        const v = &s.view;
        v.guide_here = false;
        v.guide_rank = 0;
        v.clearScout();
        s.syncPlay();
        if (v.guideStep() == .goal) v.setPicker(true, "");
        try s.note(out, "guide", try s.guideText(arena));
    }

    /// The guide's spot after a command: it looks for one as soon as the
    /// plan stands somewhere (the base's origin, or a first click on the
    /// map), and again near a place moved by hand (a Shift-click, or
    /// `place`); a box moved by hand (a Ctrl-click) is the person's spot.
    fn guideAfter(s: *Session, arena: Allocator, c: Command, by_hand: bool, place_before: ?map_point.MapPoint, stand_before: ?map_point.MapPoint, out: *Writer) !void {
        const v = &s.view;
        const place = s.design.place orelse return;
        if (!by_hand and v.scout != null) return;
        const moved = if (place_before) |b| !std.meta.eql(b, place) else true;
        const looked = c == .place or (c == .click and c.click.place);
        if (v.scout == null or (moved and looked)) {
            v.clearScout();
            try s.guideSpot(arena, 1, out, .note);
        } else if (moved or !std.meta.eql(stand_before, s.design.stand)) {
            v.guide_rank = 0;
            try s.guideAnswer(arena, out, .note);
        } else return;
        s.syncPlay();
    }

    /// How the guide answers: as the command's own answer, or as a note
    /// after another command's.
    const GuideAnswer = union(enum) { say: Command, note };

    fn guideAnswer(s: *Session, arena: Allocator, out: *Writer, how: GuideAnswer) !void {
        s.syncPlay();
        const text = try s.guideText(arena);
        switch (how) {
            .say => |c| try s.say(out, c, true, text),
            .note => try s.note(out, "guide", text),
        }
    }

    /// Finds the planned factory a spot: scouts once for its goals within
    /// 1 km of its place (the whole map when it has none, or none is found
    /// near it), then takes the first candidate from rank `from` on, round
    /// again, that fits and whose box stands on land; then one on land;
    /// else the first it tried. The scout's and the picks' own answers stay
    /// quiet: the guide's line says what came of them.
    fn guideSpot(s: *Session, arena: Allocator, from: usize, out: *Writer, how: GuideAnswer) !void {
        const v = &s.view;
        var quiet_buffer: [256]u8 = undefined;
        var quiet: Writer.Discarding = .init(&quiet_buffer);
        const q = &quiet.writer;
        const goals = try std.mem.join(arena, " ", s.design.goal);
        const fresh = if (v.scout) |sc| !std.mem.eql(u8, sc.goals, goals) else true;
        if (fresh) {
            v.guide_rank = 0;
            const near = s.design.place != null or v.state_origin != null;
            const area: command.ScoutArea = if (near) .{ .around = command.default_scout_m } else .map;
            try s.scout(arena, .{ .scout = area }, area, q);
            if (near and (v.scout == null or v.scout.?.ranked.len == 0)) try s.scout(arena, .{ .scout = .map }, .map, q);
        }
        const sc = v.scout orelse return s.guideAnswer(arena, out, how);
        const n = sc.ranked.len;
        if (n == 0) {
            v.guide_rank = 0;
            return s.guideAnswer(arena, out, how);
        }
        var first: ?usize = null;
        var landed: ?usize = null;
        for ([_]bool{ true, false }) |want_fit| {
            var k: usize = 0;
            while (k < n) : (k += 1) {
                const rank = (from - 1 + k) % n + 1;
                const cand = sc.candidates[sc.ranked[rank - 1]];
                if (cand.fits != want_fit) continue;
                if (first == null) first = rank;
                // The place itself first: a spot in the sea needs no layout.
                if (v.ground) |gr| {
                    if (!(gr.at(@as(f64, @floatFromInt(cand.place.x)) / 100, @as(f64, @floatFromInt(cand.place.y)) / 100) > ground_mod.sea_m)) continue;
                }
                try s.pick(arena, .{ .pick = @intCast(rank) }, @intCast(rank), q);
                if (v.guideOnLand()) {
                    landed = rank;
                    break;
                }
            }
            if (landed != null) break;
        }
        const rank = landed orelse first.?; // n > 0, so one was tried
        if (landed == null) try s.pick(arena, .{ .pick = @intCast(rank) }, @intCast(rank), q);
        v.guide_rank = rank;
        v.frameArea(sc.candidates[sc.ranked[rank - 1]].place, 600);
        try s.guideAnswer(arena, out, how);
    }

    /// The guide's step in a line, for the terminal and the window's note.
    fn guideText(s: *Session, arena: Allocator) ![]const u8 {
        const v = &s.view;
        const goals = try v.guideGoal(arena);
        return switch (v.guideStep()) {
            .goal => "guide: what do you want to make? Pick a part in the panel (type to find others); fac plans 1 a minute and finds it a spot",
            .spot => if (s.design.place == null and v.scout == null)
                try arena.print("guide: {s}. Where is your base? Click the map near it, and fac looks for the best spot within 1 km; or 'guide spot' searches the whole map", .{goals})
            else if (v.guideCandidate()) |cand|
                try arena.print("guide: {s}, at {f}, {s}{s}; 'Build it here' takes it{s}", .{
                    goals,
                    cand.place,
                    try view_mod.View.guideReach(arena, cand),
                    if (v.guideOnLand()) "" else "; fac's map shows water under part of it",
                    if (v.scout.?.ranked.len > 1) try arena.print(", 'Show me another spot' tries the next of {d}", .{v.scout.?.ranked.len}) else "",
                })
            else if (v.factory != null)
                try arena.print("guide: {s}, where you put it; Shift-click the map and fac looks near there", .{goals})
            else
                try arena.print("guide: {s}; fac found no spot for it: Shift-click the map near where you play, or 'guide spot' searches the whole map", .{goals}),
            .plan => if (v.factory) |g| (if (g.misfit.len == 0 and g.floor.fits)
                try arena.print("guide: the plan for {s} fits: {s}. 'Keep this plan' (C) logs it to your state", .{ goals, try view_mod.View.guidePlanText(arena, g) })
            else
                try arena.print("guide: the plan for {s} {s}; a Fit button takes one of fac's ways", .{ goals, if (g.misfit.len > 0) g.misfit else "does not fit your state" })) else try arena.print("guide: {s} has no plan on the map yet", .{goals}),
            .build => blk: {
                const n = v.latestCommitted().?;
                const f = v.worldFactory(n);
                break :blk try arena.print("guide: factory {d}, {s}, is kept in your state{s}. Build it in your game, then 'I built it' ('built {d}')", .{
                    n,
                    if (f) |wf| wf.goals else "",
                    if (f) |wf| (if (wf.at) |p| try arena.print(" at {f}", .{p}) else "") else "",
                    n,
                });
            },
            .done => try arena.print("guide: factory {d} is built; 'Make something next' plans the next part on top of it", .{v.guide_built.?}),
        };
    }

    // ------------------------------------------------------------ planned

    fn newSlot(s: *Session, path: ?[]const u8) !Slot {
        const arena = try s.gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(s.gpa);
        return .{ .path = path, .arena = arena };
    }

    /// Starts a planned factory with `words` as its goals, at the map's
    /// origin when there is one, and selects it: fac lays it out first,
    /// and goals it does not take start nothing.
    fn startPlan(s: *Session, arena: Allocator, c: Command, words: []const []const u8, out: *Writer) !void {
        const a = s.arena.allocator();
        var log: std.ArrayList(Command) = .empty;
        try log.append(a, .{ .goal = try dupeWords(a, words) });
        // The map's origin: the state's, or one clicked since.
        if (s.view.origin) |o| try log.append(a, .{ .place = o });
        const next = try design.replay(a, log.items);
        if (try s.refusal(arena, next)) |why| return s.say(out, c, false, why);
        try s.park();
        var slot = try s.newSlot(null);
        slot.log = log;
        slot.design = next;
        try s.planned.append(a, slot);
        try s.unpark(s.planned.items.len - 1);
        try s.say(out, c, true, try arena.print("planned factory {d}: {s}; {s}. Its decisions go to it: 'commit' logs it to your state, 'save <file>' keeps it in a design file, 'drop' takes it out", .{ s.selected.? + 1, try s.design.summary(arena), try s.nowText(arena) }));
    }

    /// Selects a planned factory, or none: the one selected before is laid
    /// out where it stands and waits.
    fn select(s: *Session, arena: Allocator, c: Command, which: command.Select, out: *Writer) !void {
        const n = s.planned.items.len;
        const target: ?usize = switch (which) {
            .none => null,
            .next => if (n == 0) return s.say(out, c, false, no_planned) else if (s.selected) |k| (k + 1) % n else 0,
            .number => |m| if (m > n) return s.say(out, c, false, if (n == 0) no_planned else try arena.print("there {s} {d} planned factor{s}: select 1 to {d}", .{ if (n == 1) "is" else "are", n, if (n == 1) "y" else "ies", n })) else m - 1,
        };
        if (std.meta.eql(target, s.selected)) return s.say(out, c, true, if (target) |k| try arena.print("planned factory {d} is selected already", .{k + 1}) else "none is selected already");
        try s.reloadDesign(out);
        try s.park();
        if (target) |k| try s.unpark(k);
        try s.say(out, c, true, if (target) |k|
            try arena.print("selected planned factory {d}: {s}; {s}", .{ k + 1, try s.design.summary(arena), try s.nowText(arena) })
        else
            "none selected: a map click sets the origin; 'plan <item> <rate>' starts a planned factory");
    }

    /// Takes the selected planned factory out of the session.
    fn drop(s: *Session, arena: Allocator, c: Command, out: *Writer) !void {
        const k = s.selected orelse return s.say(out, c, false, "nothing selected to drop: 'select <n>' first");
        const summary = try s.design.summary(arena);
        const path = s.design_path;
        try s.removeSelected();
        try s.say(out, c, true, try arena.print("dropped planned factory {d}: {s}{s}", .{ k + 1, summary, if (path) |p| try arena.print("; {s} stays as it is", .{p}) else "" }));
    }

    /// Writes the selected planned factory's decisions to a new design
    /// file, which keeps them from then on: `fac design <file>` opens it.
    fn saveDesign(s: *Session, arena: Allocator, c: Command, path: []const u8, out: *Writer) !void {
        const k = s.selected orelse return s.say(out, c, false, no_planned);
        if (s.design_path) |was| {
            if (std.mem.eql(u8, was, path)) return s.say(out, c, true, try arena.print("planned factory {d} is kept in {s} already", .{ k + 1, path }));
        }
        if (s.stampOf(path) != null) return s.say(out, c, false, try arena.print("not saved: {s} is there already; name a new file", .{path}));
        var text: Writer.Allocating = .init(arena);
        try text.writer.writeAll(design.header);
        for (s.log.items) |line| {
            try command.format(line, &text.writer);
            try text.writer.writeByte('\n');
        }
        try s.dir.writeFile(s.io, .{ .sub_path = path, .data = text.written() });
        s.design_path = try s.arena.allocator().dupe(u8, path);
        s.stamps[1] = s.stampOf(path);
        s.file_bad = null;
        try s.say(out, c, true, try arena.print("saved planned factory {d} to {s}: {d} decision{s}; its decisions go there from now on, and 'fac design {s}' opens it", .{ k + 1, path, s.log.items.len, plural(s.log.items.len), path }));
    }

    /// Takes the selected planned factory out, and selects none.
    fn removeSelected(s: *Session) !void {
        const k = s.selected orelse return;
        const slot = s.planned.orderedRemove(k);
        slot.arena.deinit();
        s.gpa.destroy(slot.arena);
        s.selected = null;
        s.clearWorking();
        s.view.setOrigin(s.view.state_origin);
        try s.syncPlanned();
        try s.refreshScene();
    }

    fn clearWorking(s: *Session) void {
        s.design_path = null;
        s.log = .empty;
        s.design = .{};
        s.undoable = .empty;
        s.stamps[1] = null;
        s.file_bad = null;
        s.view.clearFactory("");
    }

    /// Puts the selected planned factory aside, laid out where it stands,
    /// and selects none.
    fn park(s: *Session) !void {
        const k = s.selected orelse return;
        const slot = &s.planned.items[k];
        slot.path = s.design_path;
        slot.log = s.log;
        slot.design = s.design;
        slot.undoable = s.undoable;
        slot.stamp = s.stamps[1];
        slot.file_bad = s.file_bad;
        try s.layParked(slot);
        s.selected = null;
        s.clearWorking();
        s.view.setOrigin(s.view.state_origin);
        try s.syncPlanned();
    }

    /// Selects planned factory `k`, from 0, with none selected.
    fn unpark(s: *Session, k: usize) !void {
        std.debug.assert(s.selected == null);
        const slot = &s.planned.items[k];
        s.design_path = slot.path;
        s.log = slot.log;
        s.design = slot.design;
        s.undoable = slot.undoable;
        s.stamps[1] = slot.stamp;
        s.file_bad = slot.file_bad;
        _ = slot.arena.reset(.retain_capacity);
        slot.ghost = null;
        s.selected = k;
        try s.syncPlanned();
        try s.refreshScene();
    }

    /// Lays a planned factory not selected out on the map, at its place
    /// or the state's origin.
    /// The view draws the box laid out last until fac answers: it goes
    /// into new memory, and the view is told before the old is freed
    /// (`View.swap`).
    fn layParked(s: *Session, slot: *Slot) !void {
        const origin = if (slot.design.goal.len == 0) null else slot.design.place orelse s.view.state_origin;
        var next: std.heap.ArenaAllocator = .init(s.gpa);
        const ghost = laid: {
            errdefer next.deinit();
            const a = next.allocator();
            const o = origin orelse break :laid null;
            break :laid (try s.view.layGhost(a, o, try slot.design.args(a), try slot.design.planArgs(a), slot.design.stand, slot.design.turn)).ghost;
        };
        var old = slot.arena.*;
        defer old.deinit();
        slot.arena.* = next;
        slot.ghost = ghost;
        // The view's list points into the old memory until it is made again.
        try s.syncPlanned();
    }

    /// Tells the view which planned factories to draw, and which is
    /// selected.
    fn syncPlanned(s: *Session) !void {
        _ = s.planned_arena.reset(.retain_capacity);
        const a = s.planned_arena.allocator();
        var list: std.ArrayList(View.Planned) = .empty;
        for (s.planned.items, 0..) |slot, k| {
            if (s.selected == k) continue;
            try list.append(a, .{ .number = k + 1, .goals = try std.mem.join(a, " ", slot.design.goal), .ghost = slot.ghost });
        }
        s.view.planned = list.items;
        s.view.selected_planned = if (s.selected) |k| k + 1 else null;
    }

    /// Scouts places for the design's goals with `fac scout --events`,
    /// around its place (or the state's origin), and plays the search back
    /// on the map. The answer is fac's front, ranked, so a script or an
    /// agent reads what the window shows once it has played.
    fn scout(s: *Session, arena: Allocator, c: Command, area: command.ScoutArea, out: *Writer) !void {
        if (area == .off) {
            s.view.clearScout();
            return s.say(out, c, true, "the scout is off the map");
        }
        if (s.selected == null) return s.say(out, c, false, "scout needs a planned factory, for its goals: 'plan <item> <rate>' starts one");
        if (s.design.goal.len == 0) return s.say(out, c, false, "nothing to scout for: the design has no goal yet");
        var words: std.ArrayList([]const u8) = .empty;
        try words.append(arena, "scout");
        try words.appendSlice(arena, s.design.goal);
        try words.append(arena, "--events");
        const center = s.design.place orelse s.view.state_origin;
        var where: []const u8 = "on the whole map";
        switch (area) {
            .around => |m| if (center) |p| {
                try words.appendSlice(arena, &.{ "--near", try arena.print("{f}", .{p}), "--within", try arena.print("{d}", .{m}) });
                where = try arena.print("within {d} m of {f}", .{ m, p });
            } else {
                where = "on the whole map (no place yet to look around)";
            },
            .map, .off => {},
        }
        const goals = try std.mem.join(arena, " ", s.design.goal);
        if (try s.view.runScout(words.items, goals)) |why| return s.say(out, c, false, try arena.print("fac scout: {s}", .{why}));
        // The camera frames the area searched, so the playback is seen.
        switch (area) {
            .around => |m| if (center) |p| s.view.frameArea(p, @floatFromInt(m)) else s.view.fit(),
            .map, .off => s.view.fit(),
        }
        const sc = s.view.scout.?; // set by a scout that ran
        if (sc.ranked.len == 0) return s.say(out, c, true, try arena.print("scouted {d} places {s}: no candidate; a wider radius ('radius <m>', then 'save') or a wider area reaches more", .{ sc.places, where }));
        var parts: std.ArrayList([]const u8) = .empty;
        for (sc.ranked, 1..) |k, rank| {
            const cand = sc.candidates[k];
            try parts.append(arena, try arena.print("{d}: place {f}, toward {f}, {d:.2} m of line and spurs, {d} station{s}, longest spur {d:.2} m{s}{s}", .{
                rank,
                cand.place,
                cand.toward,
                cand.cost_m,
                cand.stations,
                plural(cand.stations),
                cand.longest_spur_m,
                if (cand.nearest_factory_m) |d| try arena.print(", {d:.2} m from a factory", .{d}) else "",
                if (cand.fits) "" else try arena.print(", needs {s}", .{try std.mem.join(arena, ", ", cand.binds)}),
            }));
        }
        try s.say(out, c, true, try arena.print("scouted {d} places {s}: {d} candidate{s} no other beats; {s}. 'pick <n>' takes one", .{
            sc.places, where, sc.ranked.len, if (sc.ranked.len == 1) "" else "s", try std.mem.join(arena, "; ", parts.items),
        }));
    }

    /// Takes the last scout's candidate of `rank`: its place and its line
    /// become the design's `place` and `toward`, two decisions, each
    /// logged as any other. The design file notes where they came from.
    fn pick(s: *Session, arena: Allocator, c: Command, rank: u16, out: *Writer) !void {
        if (s.selected == null) return s.say(out, c, false, no_planned);
        const sc = if (s.view.scout) |*sc| sc else return s.say(out, c, false, "nothing to pick from: 'scout' first");
        if (rank > sc.ranked.len) return s.say(out, c, false, try arena.print("the scout has {d} candidate{s}: pick 1 to {d}", .{ sc.ranked.len, if (sc.ranked.len == 1) "" else "s", sc.ranked.len }));
        sc.finish();
        const k = sc.ranked[rank - 1];
        const cand = sc.candidates[k];
        sc.picked = k;
        try s.appendNote(try arena.print("# pick {d} of {d}, scouted for {s}: {d:.2} m of line and spurs, {d} station{s}, longest spur {d:.2} m", .{ rank, sc.ranked.len, sc.goals, cand.cost_m, cand.stations, plural(cand.stations), cand.longest_spur_m }), out);
        try s.decide(.{ .place = cand.place }, out);
        if (s.design.place == null or !std.meta.eql(s.design.place.?, cand.place)) return;
        try s.decide(.{ .toward = .{ .point = cand.toward } }, out);
    }

    /// Adds a comment line to the design file: a note for whoever reads
    /// it; replay skips it.
    fn appendNote(s: *Session, line: []const u8, out: *Writer) !void {
        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch.deinit();
        const t = scratch.allocator();
        // An edit made outside comes in first, as for a decision.
        try s.reloadDesign(out);
        const path = s.design_path orelse return; // kept only in the session: nowhere to note it
        const before = try s.readDesign(t);
        var text: Writer.Allocating = .init(t);
        try text.writer.writeAll(if (before.len == 0) design.header else before);
        if (text.written().len > 0 and text.written()[text.written().len - 1] != '\n') try text.writer.writeByte('\n');
        try text.writer.writeAll(line);
        try text.writer.writeByte('\n');
        try s.dir.writeFile(s.io, .{ .sub_path = path, .data = text.written() });
        s.stamps[1] = s.stampOf(path);
    }

    /// Notices a change to the state log or the design file made by
    /// anything else, shows it, and says so on `out`.
    pub fn poll(s: *Session, out: *Writer) !void {
        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch.deinit();
        const t = scratch.allocator();
        const state_now = s.stampOf(s.state_path);
        if (!std.meta.eql(state_now, s.stamps[0])) {
            s.stamps[0] = state_now;
            try s.loadState();
            try s.refreshScene();
            try s.note(out, "state_changed", try t.print("the state log changed: {s}", .{try s.stateText(t)}));
        }
        try s.reloadDesign(out);
        s.syncPlay();
    }

    /// Reads the design file again when it changed since the session last
    /// read or wrote it, shows it, and says so on `out`. A file that no
    /// longer reads keeps the design as it was, with `file_bad` set.
    fn reloadDesign(s: *Session, out: *Writer) !void {
        const path = s.design_path orelse return;
        const design_now = s.stampOf(path);
        if (std.meta.eql(design_now, s.stamps[1])) return;
        s.stamps[1] = design_now;
        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch.deinit();
        const t = scratch.allocator();
        const a = s.arena.allocator();
        const text = try s.readDesign(a);
        var bad: usize = 0;
        const log = design.parseFile(a, text, &bad) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadLine, error.NothingToUndo => |e| {
                s.file_bad = try design.problem(a, path, text, e, bad);
                return s.note(out, "design_changed", try t.print("the design file changed, but {s}: kept the design as it was", .{s.file_bad.?}));
            },
        };
        s.file_bad = null;
        s.log = .empty;
        try s.log.appendSlice(a, log);
        s.design = try design.replay(a, log);
        // What this session decided may be gone or moved: undo takes back
        // only what it can still name.
        s.undoable.clearRetainingCapacity();
        try s.refreshScene();
        try s.note(out, "design_changed", try t.print("the design file changed: {s}; {s}", .{ try s.design.summary(t), try s.floorText(t) }));
    }

    /// Reads lines from `reader` until it ends or a line says `quit`,
    /// answering each on `out`. With `prompt`, asks for each line.
    pub fn repl(s: *Session, reader: *std.Io.Reader, out: *Writer, prompt: bool) !void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        while (true) {
            _ = arena.reset(.retain_capacity);
            try s.poll(out);
            if (prompt) {
                try out.writeAll("fac> ");
                try out.flush();
            }
            const line = reader.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    try s.sayLine(out, "", false, "that line is too long");
                    return;
                },
                error.ReadFailed => return,
            } orelse return;
            switch (try s.applyTyped(arena.allocator(), line, out)) {
                .quit => return,
                .settle => s.view.camera.snap(),
                .shot => try s.sayLine(out, "", false, no_window),
                .none, .wait => {},
            }
        }
    }

    /// As `applyLine`, but a line that does not read is answered, not an
    /// error: what a person types.
    pub fn applyTyped(s: *Session, arena: Allocator, line: []const u8, out: *Writer) !View.Effect {
        return s.applyLine(arena, line, out) catch |err| switch (err) {
            error.Empty => .none,
            error.Unknown => {
                try s.sayLine(out, line, false, "not a command: 'help' lists them");
                return .none;
            },
            error.Invalid => {
                try s.sayLine(out, line, false, "that does not read: 'help' shows how each command reads");
                return .none;
            },
            else => |e| return e,
        };
    }

    /// Runs a script with no window: frames pass as fast as they go, and
    /// a shot says it needs the window. Exit 2 when a line does not read,
    /// with `script_failure` naming it, and on `err` as text unless `json`.
    pub fn runScript(s: *Session, lines: []const []const u8, name: []const u8, out: *Writer, err: *Writer) !u8 {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        var runner: view_mod.Runner = .{ .lines = lines };
        while (true) {
            s.view.stepFrame(view_mod.frame_dt);
            const step = runner.tick(s, arena.allocator(), out) catch |e| switch (e) {
                error.Unknown, error.Invalid, error.SizeNotFirst => {
                    const why = switch (e) {
                        error.Unknown => "not a command",
                        error.Invalid => "that does not read",
                        else => "size opens the window, so it is the first command or not there",
                    };
                    const problem = try std.fmt.allocPrint(s.arena.allocator(), "{s} line {d}: {s}: '{s}'", .{ name, runner.failed_line, why, std.mem.trim(u8, lines[runner.failed_line - 1], " \t\r") });
                    // With --json the caller writes it as fac's failure object.
                    s.script_failure = problem;
                    if (!s.json) try err.print("{s}\n", .{problem});
                    return 2;
                },
                else => |other| return other,
            };
            switch (step) {
                .draw => {},
                .shot => try s.sayLine(out, "", false, no_window),
                .done, .quit => return 0,
            }
        }
    }

    // ------------------------------------------------------------ answers

    fn say(s: *Session, out: *Writer, c: Command, ok: bool, message: []const u8) !void {
        var line: [512]u8 = undefined;
        var w: Writer = .fixed(&line);
        command.format(c, &w) catch {}; // a longer line is cut short; the answer still reads
        try s.sayLine(out, w.buffered(), ok, message);
    }

    fn sayLine(s: *Session, out: *Writer, line: []const u8, ok: bool, message: []const u8) !void {
        if (message.len > 0) {
            s.view.message = try s.view.keep(message);
            s.said += 1;
            s.said_ok = ok;
        }
        if (s.json) {
            try std.json.Stringify.value(.{ .command = line, .ok = ok, .message = message }, .{}, out);
            try out.writeByte('\n');
        } else {
            if (s.echo and line.len > 0) try out.print("> {s}\n", .{line});
            if (message.len > 0) try out.print("{s}\n", .{message});
        }
        try out.flush();
    }

    /// What changed outside the session.
    fn note(s: *Session, out: *Writer, event: []const u8, message: []const u8) !void {
        s.view.message = try s.view.keep(message);
        s.said += 1;
        s.said_ok = true;
        if (s.json) {
            try std.json.Stringify.value(.{ .event = event, .message = message }, .{}, out);
            try out.writeByte('\n');
        } else try out.print("{s}\n", .{message});
        try out.flush();
    }

    fn reachText(s: *Session, arena: Allocator) ![]const u8 {
        if (s.view.origin == null) return arena.print("no origin yet, so no nodes in reach within {f} m: click the map or type 'origin <x> / <y>'", .{try map_point.cmToMeters(s.view.radius_cm)});
        const n = s.view.reachCount();
        return arena.print("{d} node{s} in reach within {f} m", .{ n, plural(n), try map_point.cmToMeters(s.view.radius_cm) });
    }

    /// Where the selected planned factory is kept: ` (in <file>)`, or
    /// nothing when only the session holds it.
    fn keptText(s: *Session, arena: Allocator) ![]const u8 {
        return if (s.design_path) |p| arena.print(" (in {s})", .{p}) else "";
    }

    /// The world in a line.
    fn worldText(s: *Session, arena: Allocator) ![]const u8 {
        const w = s.view.world orelse return if (s.view.world_note.len > 0) s.view.world_note else "no world";
        if (w.factories.len == 0) return "no factories yet";
        var built: usize = 0;
        for (w.factories) |f| built += @intFromBool(f.status == .built);
        return arena.print("{d} {s}, {d} built in full, up to {d:.2} MW built", .{ w.factories.len, if (w.factories.len == 1) "factory" else "factories", built, w.built_power_mw });
    }

    /// A factory of the world in a line.
    fn factoryText(s: *Session, arena: Allocator, f: view_mod.world_scene.Factory) ![]const u8 {
        _ = s;
        return View.factoryText(arena, f);
    }

    /// Inside a factory of the world: which, and its floor in a line.
    fn insideText(s: *Session, arena: Allocator) ![]const u8 {
        const n = s.view.inside orelse return s.sceneText(arena);
        const wf = s.view.worldFactory(n) orelse return s.sceneText(arena);
        return arena.print("inside factory {d}, {s}: {s}. Esc, M, or the Back button goes back to the map", .{ wf.number, view_mod.statusWord(wf.status), try s.floorText(arena) });
    }

    fn stateText(s: *Session, arena: Allocator) ![]const u8 {
        const origin = if (s.view.state_origin) |o| try arena.print("{f}", .{o}) else "none";
        return arena.print("origin {s}, radius {f} m", .{ origin, try map_point.cmToMeters(s.view.radius_cm) });
    }

    /// The floor in a line, or why there is none.
    fn floorText(s: *Session, arena: Allocator) ![]const u8 {
        const f = s.view.laidFloor() orelse return if (s.selected != null and s.design.goal.len == 0) no_goal else s.view.message;
        return arena.print("{d} x {d} m, {d} block{s}, {d} belt{s}, {d} crossing{s}; {s}", .{
            f.width * f.cell_m,                                           f.height * f.cell_m,
            f.blocks.len,                                                 plural(f.blocks.len),
            f.belts.len,                                                  plural(f.belts.len),
            f.crossings,                                                  plural(f.crossings),
            if (f.fits) "fits your state" else "does not fit your state",
        });
    }

    fn sceneText(s: *Session, arena: Allocator) ![]const u8 {
        return switch (s.view.scene) {
            .map => if (s.view.origin != null) arena.print("map: {s}", .{try s.reachText(arena)}) else arena.print("map: {d} nodes and well satellites; click to set the origin", .{s.view.data.map.nodes.len}),
            .floor => s.floorText(arena),
        };
    }

    fn showText(s: *Session, arena: Allocator) ![]const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        if (s.selected) |k| {
            try lines.append(arena, try arena.print("planned factory {d}{s}: {s}", .{ k + 1, try s.keptText(arena), try s.design.summary(arena) }));
            try lines.append(arena, try arena.print("{d} decisions in effect, {d} in the {s}", .{ (try design.effective(arena, s.log.items)).len, s.log.items.len, if (s.design_path == null) "session" else "file" }));
            try lines.append(arena, if (s.view.scene == .floor)
                try arena.print("floor: {s}", .{try s.floorText(arena)})
            else
                "floor: 'scene floor' lays it out");
        }
        for (s.planned.items, 0..) |slot, k| {
            if (s.selected == k) continue;
            try lines.append(arena, try arena.print("planned factory {d}{s}: {s}", .{ k + 1, if (slot.path) |p| try arena.print(" (in {s})", .{p}) else "", try slot.design.summary(arena) }));
        }
        if (s.view.inside != null) try lines.append(arena, try s.insideText(arena));
        try lines.append(arena, try arena.print("state: {s}", .{try s.stateText(arena)}));
        try lines.append(arena, try arena.print("world: {s}", .{try s.worldText(arena)}));
        if (s.view.world) |w| for (w.factories) |f| try lines.append(arena, try arena.print("  {s}", .{try s.factoryText(arena, f)}));
        if (s.view.origin != null) try lines.append(arena, try arena.print("map: {s}", .{try s.reachText(arena)}));
        return std.mem.join(arena, "\n", lines.items);
    }

    /// The HUD: the design first, then what the view shows.
    pub fn hud(s: *Session, arena: Allocator) ![]const []const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        if (s.planned.items.len > 1 or (s.planned.items.len == 1 and s.selected == null)) {
            var parts: std.ArrayList([]const u8) = .empty;
            for (s.planned.items, 0..) |slot, k| {
                const goals = if (s.selected == k) s.design.goal else slot.design.goal;
                try parts.append(arena, try arena.print("{d}{s} {s}", .{ k + 1, if (s.selected == k) "*" else "", try std.mem.join(arena, " ", goals) }));
            }
            try lines.append(arena, try arena.print("Planned: {s}. Tab selects the next, Shift-Tab none, Del drops it.", .{try std.mem.join(arena, "; ", parts.items)}));
        }
        if (s.selected) |k| {
            try lines.append(arena, try arena.print("Planned {d}{s}: {s}", .{ k + 1, try s.keptText(arena), try s.design.summary(arena) }));
            const in = s.design.in orelse command.Side.default_in;
            const out_side = s.design.out orelse command.Side.default_out;
            try lines.append(arena, try arena.print("Keys: P pass, I in {t}>{t}, O out {t}>{t}, R L face and line, U undo, M map/floor, C commit.", .{ in, in.clockwise(), out_side, out_side.clockwise() }));
        }
        try lines.appendSlice(arena, try s.view.hud(arena));
        return lines.items;
    }

    // ------------------------------------------------------------ files

    fn readDesign(s: *Session, arena: Allocator) ![]const u8 {
        const path = s.design_path orelse return "";
        return s.dir.readFileAlloc(s.io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => |e| return e,
        };
    }

    /// Appends a decision's line to the design file, keeping what is there
    /// (comments included); a new file starts with a header.
    fn appendDesign(s: *Session, c: Command) !void {
        const path = s.design_path orelse return; // kept only in the session
        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch.deinit();
        const t = scratch.allocator();
        const before = try s.readDesign(t);
        var text: Writer.Allocating = .init(t);
        try text.writer.writeAll(if (before.len == 0) design.header else before);
        if (text.written().len > 0 and text.written()[text.written().len - 1] != '\n') try text.writer.writeByte('\n');
        try command.format(c, &text.writer);
        try text.writer.writeByte('\n');
        try s.dir.writeFile(s.io, .{ .sub_path = path, .data = text.written() });
        s.stamps[1] = s.stampOf(path);
    }

    fn stampOf(s: *Session, path: []const u8) ?Stamp {
        const st = s.dir.statFile(s.io, path, .{}) catch return null; // no file is a stamp too
        return .{ .size = st.size, .mtime = st.mtime };
    }

    // ------------------------------------------------------------ recording

    /// Before a line is recorded: where the camera went since, as the lines
    /// that put it there.
    fn recordCamera(s: *Session) !void {
        const w = s.record orelse return;
        const pose = s.view.camera.goal;
        if (s.recorded) |was| {
            if (std.meta.eql(was, pose)) return;
        }
        const look: map_point.MapPoint = switch (s.view.scene) {
            .map => blk: {
                const cm = camera.fromRender(pose.target) orelse break :blk .{ .x = 0, .y = 0 };
                break :blk .{ .x = cm[0], .y = cm[1] };
            },
            .floor => .{ .x = @intFromFloat(@round(std.math.clamp(pose.target[0], -1e6, 1e6))), .y = @intFromFloat(@round(std.math.clamp(-pose.target[1], -1e6, 1e6))) },
        };
        // The projection first: `camera iso` also turns the camera, and
        // the lines after it put the camera where it is.
        const was_ortho = if (s.recorded) |was| was.ortho else false;
        if (pose.ortho != was_ortho) {
            try command.format(if (pose.ortho) .camera_iso else .camera_persp, w);
            try w.writeByte('\n');
        }
        for ([_]Command{
            .{ .camera_look = .{ .x = look.x, .y = look.y } },
            .{ .camera_orbit = .{ .yaw = pose.yaw, .pitch = pose.pitch } },
            .{ .camera_dist = pose.distance },
            .settle,
        }) |c| {
            try command.format(c, w);
            try w.writeByte('\n');
        }
        s.recorded = pose;
    }

    fn recordLine(s: *Session, c: Command) !void {
        const w = s.record orelse return;
        try command.format(c, w);
        try w.writeByte('\n');
        try w.flush();
        // Replaying the line moves the camera as it did here.
        s.recorded = s.view.camera.goal;
    }
};

/// A key's reason in the `?` list when it needs a planned factory.
const needs_plan = "needs a planned factory";
const no_goal = "no goal yet: type 'goal <item> <rate>', such as 'goal rip 5'";
const no_planned = "no planned factory selected: 'plan <item> <rate>' starts one, 'select <n>' picks one";
const no_window = "no window here, so no shot: open the session with --ui to write one";

/// fac's `note` on a logged event, when it gives one.
fn noteOf(arena: Allocator, json: []const u8) ?[]const u8 {
    const Noted = struct { note: ?[]const u8 = null };
    const said = std.json.parseFromSliceLeaky(Noted, arena, json, .{ .ignore_unknown_fields = true }) catch return null;
    return said.note;
}

pub const help_text =
    \\A session takes one command a line; the window's mouse and keys send the same.
    \\The world: every factory in your state, built (solid) or committed (outlined), as 'fac world' lays it out.
    \\  factory <n>               pick factory n and fly to it; a click on its box or its chip; Tab the next, with no planned factory
    \\  enter [<n>]               go inside the picked factory, or n: its floor; Enter, M, a click on it again, a double-click, or the Enter button
    \\  leave                     back to the map, framed on the factory; Esc, Backspace, M, or the Back button
    \\  floors columns|spine|anneal|spring   how floors are laid out that keep no packing of their own, the world's
    \\                            ('fac world --pack') and each planned factory's on the map; the Floors button steps through them
    \\  pack columns|spine|anneal|spring     one factory's packing, kept with it: the selected planned factory's, which its
    \\                            commit keeps, else the picked or entered one's ('fac state pack'); its Packing button
    \\  terrain on|off            the map's ground under the factories, or the flat map; G
    \\Train lines, yours to draw: factories are an unordered set (docs/lines.md):
    \\  lines on|off              a left drag on the map draws lines: from a factory to another, a line; from the end of
    \\                            the line just drawn, the next stop; from a line's track to a spot, that leg through it;
    \\                            the Draw lines button
    \\  line <n> <n> ...          a line through those factories' stations, round and back; one item a car to start
    \\  line extend <line> <n>    the line on to factory n, its cars set one item each again
    \\  line drop <line>          take that line off; 'line clear' takes every line off
    \\  via <line> <leg> <x> / <y> | clear   run a leg through a spot, or the way fac finds; leg 1 from stop 1 to 2
    \\  trains <line> <n>         n trains on the line, evenly spaced; the Line buttons add and take one
    \\  car <line> <car> at <n> load|unload <item> | clear   what a car does at a stop
    \\  simulate                  run the lines with every factory at its planned rate; 'dump' lists what fails; Run
    \\                            Each change to a line is logged to your state ('fac state rail'), so it is there next time.
    \\Planned factories, each a design; decisions go to the selected one:
    \\  plan <item> <rate> ...    start one at the map's origin, and select it; 'goal' with none selected does too
    \\  select <n> | next | none  pick one, by its number; a click on its box; Tab next, Shift-Tab none
    \\  drop                      take the selected one out of the session (Del); its design file stays
    \\  save <file>               keep the selected one in a new design file: 'fac design <file>' opens it
    \\Decisions, kept in its design file when it has one:
    \\  goal <item> <rate> ...    what the factory makes, as 'fac plan' takes it
    \\  pass <raw item>           run its extractors at full clock; pass the rest out
    \\  import <item>             take it in, made elsewhere: the world shows it short until a factory makes it
    \\  export <item>             let its byproducts leave the factory
    \\  byproduct <item>=<picks>  recycle, export, store, sink, joined by +
    \\  in <side> / out <side>    north, east, south, or west
    \\  place <x> / <y>           the origin its nodes are picked around; a shift-click on the map
    \\  stand <x> / <y>           where the factory's box stands on the map, apart from the place; a ctrl-click
    \\  turn <degrees>            how it faces on the map, clockwise, 0 to 359; Shift-R turns it 15 more
    \\  turn toward <x> / <y>    turn it so its input faces that point; R faces it at the mouse
    \\  toward <x> / <y>          run its transport line that way from the place: fac picks nodes along it, and the box
    \\                            stands on it, its one ingress at the place; L at the mouse
    \\  toward best|none          let fac pick the line (Shift-L), or none: the box placed by hand
    \\  undo                      take back this session's latest decision
    \\Places, as 'fac scout' finds them (the window plays the search back):
    \\  scout [<m>] | scout map   places for the goals within m of the place (1000), or the whole map; S
    \\  scout off                 take the scout off the map
    \\  pick <n>                  take candidate n: its place and line become place and toward; 1 to 9
    \\Your state, through 'fac state':
    \\  origin <x> / <y>          set the origin, as a click on the map does (fac map)
    \\  radius <m>                how far nodes may be
    \\  save                      log the origin and radius
    \\  commit                    log the selected one: its place as your origin, then 'state commit'; it joins the world
    \\  built [<n>]               log factory n built (the picked one, else the latest committed), from its place
    \\  sheet [<n>]               write factory n's build sheet (the picked one, else the latest committed) to fac-sheet-<n>.md beside your state
    \\  state tier|power|radius|belt|pipe|unlock <value>, state undo   log a setting, as a plan's Fit buttons do
    \\The play loop (the panel on the map's right: move, plan, commit, build):
    \\  next                      where the loop stands and the step to take; N, or the panel's title
    \\  goals [<words>] | goals off   the goal picker: items to plan, narrowed by the words; the Plan button
    \\  guide | guide off        the guided run in the panel's place: what to make, a spot on land, the plan, build; F1
    \\  guide here | guide spot  take the spot the guide shows, or try the next one fac found
    \\The view:
    \\  scene map | scene floor [<goals>]   show the map, or a floor: alone, the selected design's or the picked factory's
    \\  camera top | fit | iso | persp | orbit <yaw> <pitch> | dist <m> | look <x> / <y>
    \\  click <px> <py> [move]    the map: pick, or set an origin where none is yet; move (Ctrl-click)
    \\                            moves the origin or the factory's box, place (Shift-click) its place;
    \\                            a floor: select
    \\  settle | wait <n> | shot <file.png> | dump | size <w> <h>
    \\  show, help, quit
;

/// The factory a build sheet is for, from its first line: `# Build sheet:
/// factory 2, ...`.
fn sheetNumber(text: []const u8) ?u32 {
    const head = "# Build sheet: factory ";
    if (!std.mem.startsWith(u8, text, head)) return null;
    const rest = text[head.len..];
    const end = std.mem.findScalar(u8, rest, ',') orelse return null;
    return std.fmt.parseInt(u32, rest[0..end], 10) catch null;
}

test "a build sheet's factory comes from its first line" {
    try std.testing.expectEqual(@as(?u32, 12), sheetNumber("# Build sheet: factory 12, 5 Rotor per minute\n"));
    try std.testing.expectEqual(@as(?u32, null), sheetNumber("fac: no factory"));
    try std.testing.expectEqual(@as(?u32, null), sheetNumber("# Build sheet: factory x, 5 Rotor"));
}

/// Writes a space, then `word` as a shell reads it back: in single quotes
/// when it holds a space, a quote, or another character a shell treats
/// specially, each `'` inside as `'\''`.
pub fn writeShellWord(w: *Writer, word: []const u8) Writer.Error!void {
    const plain = word.len > 0 and for (word) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "-_./,:=+@%", ch) != null)) break false;
    } else true;
    if (plain) return w.print(" {s}", .{word});
    try w.writeAll(" '");
    for (word) |ch| {
        if (ch == '\'') try w.writeAll("'\\''") else try w.writeByte(ch);
    }
    try w.writeByte('\'');
}

/// A command with its words copied into `arena`, to keep past the line.
fn dupeCommand(arena: Allocator, c: Command) Allocator.Error!Command {
    return switch (c) {
        .goal => |words| .{ .goal = try dupeWords(arena, words) },
        .pass => |item| .{ .pass = try arena.dupe(u8, item) },
        .import => |item| .{ .import = try arena.dupe(u8, item) },
        .@"export" => |item| .{ .@"export" = try arena.dupe(u8, item) },
        .byproduct => |text| .{ .byproduct = try arena.dupe(u8, text) },
        .plan => |words| .{ .plan = try dupeWords(arena, words) },
        .save_design => |path| .{ .save_design = try arena.dupe(u8, path) },
        .state => |words| .{ .state = try dupeWords(arena, words) },
        .goals => |filter| .{ .goals = if (filter) |f| try arena.dupe(u8, f) else null },
        else => c,
    };
}

fn plural(n: anytype) []const u8 {
    return if (n == 1) "" else "s";
}

fn dupeWords(arena: Allocator, words: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try arena.alloc([]const u8, words.len);
    for (copy, words) |*to, from| to.* = try arena.dupe(u8, from);
    return copy;
}

test "a recorded header's words read back in a shell" {
    var buffer: [128]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    for ([_][]const u8{ "design", "x.design", "rip", "5", "--pass", "iron ore", "it's", "" }) |word| try writeShellWord(&w, word);
    try std.testing.expectEqualStrings(" design x.design rip 5 --pass 'iron ore' 'it'\\''s' ''", w.buffered());
}

test {
    _ = design;
}
