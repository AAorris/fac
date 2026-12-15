//! A scout played back: what `fac scout --events` said, in the order fac
//! searched, and how much of it the window has shown so far. Every frame
//! shows only events fac gave: places tried, the line from each, and the
//! candidates that join the front and the ones beaten. It plays at a pace
//! a person can follow, not fac's (a fraction of a second), and a script
//! steps it frame by frame, so a shot is the same every run.

const std = @import("std");
const Allocator = std.mem.Allocator;
const map_point = @import("../core/map_point.zig");
const ghost = @import("ghost.zig");

const Point = ghost.Point;
const MapPoint = map_point.MapPoint;

pub const Candidate = struct {
    /// Its number in the order fac found it, from 0.
    number: usize,
    place_node: []const u8,
    place: MapPoint,
    toward: MapPoint,
    line: ghost.Line,
    fits: bool,
    binds: []const []const u8,
    cost_m: f64,
    stations: usize,
    longest_spur_m: f64,
    nearest_factory_m: ?f64,
    resources: []const []const u8,
};

pub const Event = union(enum) {
    place: struct { node: []const u8, at: Point, bound_m: f64 },
    none: []const u8,
    /// A candidate's number.
    line: usize,
    joins: usize,
    beaten: struct { candidate: usize, by: usize },
    done,
};

pub const Status = enum { unseen, standing, beaten };

pub const Scout = struct {
    /// What was asked: the goals as typed, the area, and the radius.
    goals: []const u8,
    near: ?MapPoint,
    within_m: ?f64,
    radius_m: f64,
    /// How many places fac tries.
    places: usize,
    events: []const Event,
    candidates: []const Candidate,
    /// The front by rank, as candidate numbers: fac's answer.
    ranked: []const usize,
    /// How many of `events` the window has shown.
    shown: usize = 0,
    places_shown: usize = 0,
    /// How many places are due by now: the pace times the time passed.
    due: f64 = 0,
    /// By candidate number, as of `shown`.
    status: []Status,
    /// What beat each beaten candidate.
    beaten_by: []?usize,
    /// The candidate `pick` took.
    picked: ?usize = null,

    /// Places a second at the least; a long search goes faster, so the
    /// whole plays in about `whole_s` seconds.
    const least_places_per_second = 8.0;
    const whole_s = 6.0;

    pub fn done(sc: Scout) bool {
        return sc.shown == sc.events.len;
    }

    /// The rest shows at once.
    pub fn finish(sc: *Scout) void {
        while (!sc.done()) sc.showNext();
    }

    /// `dt` seconds pass: what falls due shows.
    pub fn step(sc: *Scout, dt: f64) void {
        if (sc.done()) return;
        const per_second = @max(least_places_per_second, @as(f64, @floatFromInt(sc.places)) / whole_s);
        sc.due += per_second * dt;
        // Each place with what it brings (its line, what joins and leaves).
        while (!sc.done()) {
            // Place k shows once k places a frame's pace are due.
            if (sc.events[sc.shown] == .place and @as(f64, @floatFromInt(sc.places_shown)) > sc.due) break;
            sc.showNext();
        }
    }

    fn showNext(sc: *Scout) void {
        switch (sc.events[sc.shown]) {
            .place => sc.places_shown += 1,
            .joins => |k| sc.status[k] = .standing,
            .line => |k| sc.status[k] = .standing,
            .beaten => |b| {
                sc.status[b.candidate] = .beaten;
                sc.beaten_by[b.candidate] = b.by;
            },
            .none, .done => {},
        }
        sc.shown += 1;
    }

    /// Candidates standing now, by number.
    pub fn standing(sc: Scout, arena: Allocator) Allocator.Error![]const usize {
        var list: std.ArrayList(usize) = .empty;
        for (sc.status, 0..) |st, k| if (st == .standing) try list.append(arena, k);
        return list.items;
    }

    /// Its rank from 1 in fac's answer, once the search has shown it all.
    pub fn rankOf(sc: Scout, number: usize) ?usize {
        if (!sc.done()) return null;
        for (sc.ranked, 1..) |k, rank| if (k == number) return rank;
        return null;
    }

    /// The last place shown, where fac is looking now.
    pub fn looking(sc: Scout) ?Point {
        var i = sc.shown;
        while (i > 0) {
            i -= 1;
            switch (sc.events[i]) {
                .place => |p| return p.at,
                else => {},
            }
        }
        return null;
    }
};

const max_bytes = 64 * 1024 * 1024;

const EventJson = struct {
    event: []const u8,
    goals: ?[]const struct { item: struct { name: []const u8 }, per_minute: f64 } = null,
    radius_m: ?f64 = null,
    near: ?ghost.Cm = null,
    within_m: ?f64 = null,
    places: ?usize = null,
    place_node: ?[]const u8 = null,
    place: ?ghost.Cm = null,
    bound_m: ?f64 = null,
    candidate: ?usize = null,
    by: ?usize = null,
    toward: ?ghost.Cm = null,
    fits: ?bool = null,
    binds: ?[]const []const u8 = null,
    cost_m: ?f64 = null,
    stations: ?usize = null,
    longest_spur_m: ?f64 = null,
    nearest_factory_m: ?f64 = null,
    resources: ?[]const []const u8 = null,
    transport: ?ghost.TransportJson = null,
    candidates: ?[]const usize = null,
};

/// Reads `fac scout --events` output: one JSON object a line.
pub fn decode(arena: Allocator, goals: []const u8, stdout: []const u8) error{ Malformed, OutOfMemory }!Scout {
    if (stdout.len > max_bytes) return error.Malformed;
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .max_value_len = max_bytes };
    var events: std.ArrayList(Event) = .empty;
    var candidates: std.ArrayList(Candidate) = .empty;
    var sc: Scout = .{ .goals = goals, .near = null, .within_m = null, .radius_m = 0, .places = 0, .events = &.{}, .candidates = &.{}, .ranked = &.{}, .status = &.{}, .beaten_by = &.{} };
    var started = false;
    var ended = false;
    var lines = std.mem.tokenizeScalar(u8, stdout, '\n');
    while (lines.next()) |line| {
        const e = std.json.parseFromSliceLeaky(EventJson, arena, line, options) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Malformed,
        };
        if (ended) return error.Malformed;
        if (std.mem.eql(u8, e.event, "start")) {
            if (started) return error.Malformed;
            started = true;
            sc.radius_m = e.radius_m orelse return error.Malformed;
            sc.places = e.places orelse return error.Malformed;
            sc.within_m = e.within_m;
            if (e.near) |n| sc.near = .{ .x = std.math.cast(i32, n.x) orelse return error.Malformed, .y = std.math.cast(i32, n.y) orelse return error.Malformed };
            continue;
        }
        if (!started) return error.Malformed;
        if (std.mem.eql(u8, e.event, "place")) {
            try events.append(arena, .{ .place = .{ .node = e.place_node orelse return error.Malformed, .at = try ghost.meters(e.place orelse return error.Malformed), .bound_m = e.bound_m orelse return error.Malformed } });
        } else if (std.mem.eql(u8, e.event, "none")) {
            try events.append(arena, .{ .none = e.place_node orelse return error.Malformed });
        } else if (std.mem.eql(u8, e.event, "line")) {
            const k = e.candidate orelse return error.Malformed;
            if (k != candidates.items.len) return error.Malformed;
            const place = e.place orelse return error.Malformed;
            const toward = e.toward orelse return error.Malformed;
            try candidates.append(arena, .{
                .number = k,
                .place_node = e.place_node orelse return error.Malformed,
                .place = try mapPoint(place),
                .toward = try mapPoint(toward),
                .line = try ghost.lineOf(arena, e.transport orelse return error.Malformed),
                .fits = e.fits orelse return error.Malformed,
                .binds = e.binds orelse &.{},
                .cost_m = e.cost_m orelse return error.Malformed,
                .stations = e.stations orelse return error.Malformed,
                .longest_spur_m = e.longest_spur_m orelse return error.Malformed,
                .nearest_factory_m = e.nearest_factory_m,
                .resources = e.resources orelse &.{},
            });
            try events.append(arena, .{ .line = k });
        } else if (std.mem.eql(u8, e.event, "joins")) {
            const k = e.candidate orelse return error.Malformed;
            if (k >= candidates.items.len) return error.Malformed;
            try events.append(arena, .{ .joins = k });
        } else if (std.mem.eql(u8, e.event, "beaten")) {
            const k = e.candidate orelse return error.Malformed;
            const by = e.by orelse return error.Malformed;
            if (k >= candidates.items.len or by >= candidates.items.len) return error.Malformed;
            try events.append(arena, .{ .beaten = .{ .candidate = k, .by = by } });
        } else if (std.mem.eql(u8, e.event, "done")) {
            const ranked = e.candidates orelse return error.Malformed;
            for (ranked) |k| if (k >= candidates.items.len) return error.Malformed;
            sc.ranked = ranked;
            try events.append(arena, .done);
            ended = true;
        } else return error.Malformed;
    }
    if (!ended) return error.Malformed;
    sc.events = events.items;
    sc.candidates = candidates.items;
    sc.status = try arena.alloc(Status, candidates.items.len);
    @memset(sc.status, .unseen);
    sc.beaten_by = try arena.alloc(?usize, candidates.items.len);
    @memset(sc.beaten_by, null);
    return sc;
}

fn mapPoint(p: ghost.Cm) error{Malformed}!MapPoint {
    return .{ .x = std.math.cast(i32, p.x) orelse return error.Malformed, .y = std.math.cast(i32, p.y) orelse return error.Malformed };
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

const two =
    \\{"event":"start","goals":[],"radius_m":350,"radius_set":true,"near":null,"within_m":null,"places":3}
    \\{"event":"place","place_node":"A","place":{"x":0,"y":0},"bound_m":10}
    \\{"event":"line","candidate":0,"place_node":"A","place":{"x":0,"y":0},"toward":{"x":1000,"y":0},"fits":true,"binds":[],"cost_m":10,"stations":2,"longest_spur_m":0,"nearest_factory_m":null,"resources":["Iron Ore"],"transport":{"from":{"x":0,"y":0},"toward":{"x":1000,"y":0},"length_m":10,"spur_m":0,"cost_m":10}}
    \\{"event":"joins","candidate":0}
    \\{"event":"place","place_node":"B","place":{"x":500,"y":0},"bound_m":12}
    \\{"event":"none","place_node":"B"}
    \\{"event":"place","place_node":"C","place":{"x":900,"y":0},"bound_m":12}
    \\{"event":"line","candidate":1,"place_node":"C","place":{"x":900,"y":0},"toward":{"x":0,"y":0},"fits":true,"binds":[],"cost_m":9,"stations":2,"longest_spur_m":0,"nearest_factory_m":null,"resources":["Iron Ore"],"transport":{"from":{"x":900,"y":0},"toward":{"x":0,"y":0},"length_m":9,"spur_m":0,"cost_m":9}}
    \\{"event":"beaten","candidate":0,"by":1}
    \\{"event":"joins","candidate":1}
    \\{"event":"done","places":3,"covered":2,"candidates":[1]}
;

test "a scout plays back a place at a time, and its front is fac's answer at the end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sc = try decode(a, "rip 5", two);
    try testing.expectEqual(@as(usize, 3), sc.places);
    try testing.expectEqual(@as(usize, 2), sc.candidates.len);
    try testing.expect(!sc.done());
    // Nothing yet: the first place is due at once.
    sc.step(0);
    try testing.expectEqual(@as(usize, 1), sc.places_shown);
    try testing.expectEqual(Status.standing, sc.status[0]);
    try testing.expectEqual(@as(?usize, null), sc.rankOf(0));
    // An eighth of a second at 8 places a second: one more place.
    sc.step(1.0 / 8.0);
    try testing.expectEqual(@as(usize, 2), sc.places_shown);
    sc.step(1.0 / 8.0);
    try testing.expectEqual(Status.beaten, sc.status[0]);
    try testing.expectEqual(@as(?usize, 1), sc.beaten_by[0]);
    try testing.expectEqual(Point{ 9, 0 }, sc.looking().?);
    sc.step(1);
    try testing.expect(sc.done());
    try testing.expectEqual(@as(?usize, 1), sc.rankOf(1));
    try testing.expectEqual(@as(usize, 1), (try sc.standing(a)).len);
}

test "a scout that does not read is malformed, never a panic" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.Malformed, decode(a, "", "{\"event\":\"place\"}"));
    try testing.expectError(error.Malformed, decode(a, "", "{\"event\":\"start\",\"radius_m\":1,\"places\":0}"));
    try testing.expectError(error.Malformed, decode(a, "", "not json"));
    // Every cut of a good stream is malformed or reads whole.
    var cut: usize = 0;
    while (cut < two.len) : (cut += 7) {
        _ = decode(a, "", two[0..cut]) catch |err| try testing.expectEqual(error.Malformed, err);
    }
}
