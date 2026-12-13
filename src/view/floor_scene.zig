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
    loops: u64,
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
        if (f.cell_m <= 0 or f.width < 0 or f.height < 0) return error.Malformed;
        return .{ .floor = f };
    }
    if (stderr.len > max_bytes) return error.Malformed;
    const failure = std.json.parseFromSliceLeaky(Failure, arena, stderr, options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Malformed,
    };
    return .{ .failure = failure };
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

test "a failure reads as its message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const answer = try decode(arena.allocator(), 1, "", "{\"error\":\"not_found\",\"message\":\"no item matches 'zzz'\",\"exit_code\":1}");
    try testing.expectEqualStrings("no item matches 'zzz'", answer.failure.message);
}
