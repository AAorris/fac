//! A floor as the view draws it: the answer of `fac layout floor <args>
//! --json`, read back. fac lays the floor out; the view only reads the
//! fields it draws, so the JSON contract (ROADMAP.md Q2.2) is all it
//! depends on. Rates here are for labels; the exact ones stay in the JSON.

const std = @import("std");

pub const Ref = struct { key: []const u8, name: []const u8 };
pub const Cell = struct { x: i64, y: i64 };
pub const Rect = struct { x: i64, y: i64, width: i64, height: i64 };

pub const Placement = struct { x_m: f64, y_m: f64, yaw_degrees: u16 };

pub const Port = struct {
    item: Ref,
    unit: []const u8,
    per_minute: f64,
    per_minute_fraction: []const u8,
};

pub const Block = struct {
    label: []const u8,
    recipe: Ref,
    machine: Ref,
    machines: u64,
    clock_percent: f64,
    clock_percent_fraction: []const u8,
    at: Rect,
    inputs: []const Port,
    outputs: []const Port,
    placements: []const Placement = &.{},
};

pub const Terminal = struct {
    item: Ref,
    unit: []const u8,
    per_minute: f64,
    per_minute_fraction: []const u8,
    at: ?Cell,
    surplus: bool,
    overflow: bool = false,
    passed_per_minute: f64 = 0,
    to: ?[]const u8 = null,
};

pub const Line = struct { carrier: []const u8, mk: u8, count: u64 };

pub const Belt = struct {
    item: Ref,
    per_minute: f64,
    line: Line,
    loop: bool,
    byproduct: bool,
    overflow: bool = false,
    path: []const Cell,
};

/// The one cell a transport line comes in at, and its station
/// (`layout floor --toward`).
pub const Ingress = struct { at: ?Cell, station: Rect };

/// A cell, and a belt's level there: 0 on the floor, 1 a level up.
pub const Cell3 = struct { x: i64, y: i64, level: u8 };

/// A belt that leaves the floor to cross another: its cells in order,
/// each turn and each ramp's foot and top at its level.
pub const Route = struct { belt: u32, points: []const Cell3 };

pub const Floor = struct {
    goals: []const Port,
    fits: bool,
    in: []const u8,
    out: []const u8,
    cell_m: i64,
    width: i64,
    height: i64,
    foundations: u64,
    blocks: []const Block,
    inputs: []const Terminal,
    outputs: []const Terminal,
    belts: []const Belt,
    crossings: u64,
    ramps: u64 = 0,
    lifts: u64 = 0,
    level_crossings: u64 = 0,
    ramp_rise_m: f64 = 1,
    routes: []const Route = &.{},
    loops: u64,
    ingress: ?Ingress = null,
    /// How fac placed its blocks (`placed_by`): `columns`, `spine`,
    /// `anneal`, or `spring`; empty from an answer without it.
    placed_by: []const u8 = "",

    /// `belt`'s route, or null when it stays on the floor.
    pub fn routeOf(f: Floor, belt: usize) ?[]const Cell3 {
        for (f.routes) |r| {
            if (r.belt == belt) return r.points;
        }
        return null;
    }

    /// `belt`'s level at `at`, one of its cells: along a ramp, between.
    pub fn levelAt(f: Floor, belt: usize, at: Cell) f64 {
        const route = f.routeOf(belt) orelse return 0;
        if (route.len < 2) return 0;
        for (route[0 .. route.len - 1], route[1..]) |a, b| {
            const on_x = a.y == b.y and at.y == a.y and at.x >= @min(a.x, b.x) and at.x <= @max(a.x, b.x);
            const on_y = a.x == b.x and at.x == a.x and at.y >= @min(a.y, b.y) and at.y <= @max(a.y, b.y);
            if (!on_x and !on_y) continue;
            const span: f64 = @floatFromInt(@max(@abs(b.x - a.x), @abs(b.y - a.y)));
            if (span == 0) return @floatFromInt(@max(a.level, b.level));
            const t = @as(f64, @floatFromInt(@max(@abs(at.x - a.x), @abs(at.y - a.y)))) / span;
            return @as(f64, @floatFromInt(a.level)) * (1 - t) + @as(f64, @floatFromInt(b.level)) * t;
        }
        return 0;
    }
};

/// A failure fac gave in place of a floor.
pub const Failure = struct {
    @"error": []const u8,
    message: []const u8,
};

pub const Answer = union(enum) {
    floor: Floor,
    failure: Failure,
};

/// Bounds on what is read: far past any floor fac lays out.
const max_bytes = 64 * 1024 * 1024;
const max_cell_m = 1000;
const max_cells = 1 << 24;
/// A placement's coordinate, in meters: its centimeters fit an i32.
const max_meters = 2e7;

/// Reads fac's answer: the floor on stdout when it exits 0, else the one
/// failure object on stderr. Memory comes from `arena`.
pub fn decode(arena: std.mem.Allocator, code: u8, stdout: []const u8, stderr: []const u8) error{ Malformed, OutOfMemory }!Answer {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .max_value_len = max_bytes };
    if (code == 0) {
        if (stdout.len > max_bytes) return error.Malformed;
        const f = std.json.parseFromSliceLeaky(Floor, arena, stdout, options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        };
        try check(f);
        return .{ .floor = f };
    }
    if (stderr.len > max_bytes) return error.Malformed;
    const failure = std.json.parseFromSliceLeaky(Failure, arena, stderr, options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Malformed,
    };
    return .{ .failure = failure };
}

/// Outside bytes: bounds every number the view turns into an integer or
/// multiplies, so a bad answer is an error, not a panic.
pub fn check(f: Floor) error{Malformed}!void {
    if (f.cell_m <= 0 or f.cell_m > max_cell_m) return error.Malformed;
    if (f.width < 0 or f.height < 0 or f.width > max_cells or f.height > max_cells) return error.Malformed;
    if (!(f.ramp_rise_m >= 0 and f.ramp_rise_m <= 100)) return error.Malformed;
    for (f.routes) |r| {
        if (r.belt >= f.belts.len) return error.Malformed;
        for (r.points) |p| {
            if (p.x < 0 or p.y < 0 or p.x > f.width or p.y > f.height or p.level > 1) return error.Malformed;
        }
    }
    for (f.blocks) |block| {
        for (block.placements) |p| {
            if (!(@abs(p.x_m) <= max_meters) or !(@abs(p.y_m) <= max_meters)) return error.Malformed;
        }
    }
}

const testing = std.testing;

test "random bytes decode to an error, never a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0xf100);
    const random = prng.random();
    const alphabet = "{}[]\":,0123456789.-truefalsnl abcxyz_";
    var bytes: [256]u8 = undefined;
    for (0..5_000) |_| {
        const len = random.uintLessThan(usize, bytes.len);
        for (bytes[0..len]) |*b| b.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        _ = decode(arena.allocator(), random.uintLessThan(u8, 2), bytes[0..len], bytes[0..len]) catch {}; // any error is an answer; only a crash would fail
    }
}

test "numbers past what the view can place are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const head = "{\"goals\":[],\"fits\":true,\"in\":\"west\",\"out\":\"east\",\"cell_m\":2,";
    const tail = "\"foundations\":0,\"inputs\":[],\"outputs\":[],\"belts\":[],\"crossings\":0,\"loops\":0}";
    try testing.expect((try decode(arena.allocator(), 0, head ++ "\"width\":4,\"height\":4,\"blocks\":[]," ++ tail, "")) == .floor);
    try testing.expectError(error.Malformed, decode(arena.allocator(), 0, head ++ "\"width\":9000000000000000000,\"height\":4,\"blocks\":[]," ++ tail, ""));
    const block = "{\"label\":\"A\",\"recipe\":{\"key\":\"r\",\"name\":\"r\"},\"machine\":{\"key\":\"m\",\"name\":\"m\"},\"machines\":1,\"clock_percent\":100,\"clock_percent_fraction\":\"100\",\"at\":{\"x\":0,\"y\":0,\"width\":1,\"height\":1},\"inputs\":[],\"outputs\":[],\"placements\":[{\"x_m\":1e300,\"y_m\":1,\"yaw_degrees\":0}]}";
    try testing.expectError(error.Malformed, decode(arena.allocator(), 0, head ++ "\"width\":4,\"height\":4,\"blocks\":[" ++ block ++ "]," ++ tail, ""));
}

test "a failure reads as its message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const answer = try decode(arena.allocator(), 1, "", "{\"error\":\"not_found\",\"message\":\"no item matches 'zzz'\",\"exit_code\":1}");
    try testing.expectEqualStrings("no item matches 'zzz'", answer.failure.message);
}
