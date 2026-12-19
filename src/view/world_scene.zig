//! The world as the view draws it: the answer of `fac world --json`, read
//! back. Every factory in the state, built or committed, stands on the map
//! as fac laid it out: its box, its floor, and its transport line. fac
//! plans and lays each out; the view only reads the fields it draws, so the
//! JSON contract (ROADMAP.md Q2.2) is all it depends on.

const std = @import("std");
const Allocator = std.mem.Allocator;
const catalog = @import("../catalog/catalog.zig");
const floor_scene = @import("floor_scene.zig");
const ghost = @import("ghost.zig");

pub const Status = enum { built, part_built, committed };

pub const Factory = struct {
    number: u32,
    status: Status,
    /// What it makes, in a line: `10 Reinforced Iron Plate, 4 Rotor`.
    goals: []const u8,
    /// Its place on the map, in meters (x east, y south); null for a
    /// factory logged with none.
    place: ?ghost.Point,
    /// Its box on the map, its floor, and its line; null when it has no
    /// place, or fac laid no floor out for it.
    ghost: ?ghost.Ghost,
};

pub const World = struct {
    factories: []const Factory,
    /// The state's power budget, when it sets one, and what is built draws.
    power_mw: ?f64,
    built_power_mw: f64,

    /// The factory whose box holds a map point, in meters; the latest of
    /// those that overlap there.
    pub fn at(w: World, p: ghost.Point) ?usize {
        var k = w.factories.len;
        while (k > 0) {
            k -= 1;
            const g = w.factories[k].ghost orelse continue;
            if (holds(g, p)) return k;
        }
        return null;
    }
};

/// Whether a map point, in meters, is inside the box.
pub fn holds(g: ghost.Ghost, p: ghost.Point) bool {
    const local = g.toFloor(p);
    return local[0] >= 0 and local[1] >= 0 and local[0] <= g.widthM() and local[1] <= g.heightM();
}

/// A failure fac gave in place of the world.
pub const Failure = floor_scene.Failure;

pub const Answer = union(enum) {
    world: World,
    failure: Failure,
};

const Json = struct {
    power_mw: ?f64 = null,
    built_power_mw: f64 = 0,
    factories: []const struct {
        number: u32,
        place: ?ghost.Cm = null,
        goals: []const struct { item: floor_scene.Ref, per_minute: f64 } = &.{},
        status: Status,
        nodes: []const []const u8 = &.{},
        committed_nodes: []const []const u8 = &.{},
        transport: ?ghost.TransportJson = null,
        floor: ?floor_scene.Floor = null,
    } = &.{},
};

/// Bounds on what is read: far past any world fac lays out.
const max_bytes = 256 * 1024 * 1024;

/// Reads fac's answer: the world on stdout when it exits 0, else the one
/// failure object on stderr. Each factory's nodes are found on `map` by
/// id, for the spurs its line draws. Memory comes from `arena`.
pub fn decode(arena: Allocator, data: *const catalog.Dataset, code: u8, stdout: []const u8, stderr: []const u8) error{ Malformed, OutOfMemory }!Answer {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .max_value_len = max_bytes };
    if (code != 0) {
        if (stderr.len > max_bytes) return error.Malformed;
        return .{ .failure = std.json.parseFromSliceLeaky(Failure, arena, stderr, options) catch |err| return mapError(err) };
    }
    if (stdout.len > max_bytes) return error.Malformed;
    const json = std.json.parseFromSliceLeaky(Json, arena, stdout, options) catch |err| return mapError(err);
    const factories = try arena.alloc(Factory, json.factories.len);
    for (factories, json.factories) |*f, row| {
        var goals: std.ArrayList([]const u8) = .empty;
        for (row.goals) |goal| try goals.append(arena, try std.fmt.allocPrint(arena, "{d} {s}", .{ goal.per_minute, goal.item.name }));
        const place = if (row.place) |p| try ghost.meters(p) else null;
        f.* = .{
            .number = row.number,
            .status = row.status,
            .goals = try std.mem.join(arena, ", ", goals.items),
            .place = place,
            .ghost = null,
        };
        const center = place orelse continue;
        const floor = row.floor orelse continue;
        try floor_scene.check(floor);
        var sites: std.ArrayList(ghost.Site) = .empty;
        for ([_][]const []const u8{ row.nodes, row.committed_nodes }) |ids| {
            for (ids) |id| {
                const node = for (data.map.nodes) |n| {
                    if (std.mem.eql(u8, n.id, id)) break n;
                } else continue;
                try sites.append(arena, .{
                    .id = id,
                    .resource = data.items[node.resource].key,
                    .at = .{ @as(f64, @floatFromInt(node.position.x)) / 100, @as(f64, @floatFromInt(node.position.y)) / 100 },
                });
            }
        }
        const line = if (row.transport) |t| try ghost.lineOf(arena, t) else null;
        const laid: ghost.Ghost = .{ .floor = floor, .sites = sites.items, .center = center, .degrees = 0, .line = line };
        f.ghost = if (line) |l| laid.standOnLine(l.from, l.toward) else laid;
    }
    return .{ .world = .{ .factories = factories, .power_mw = json.power_mw, .built_power_mw = json.built_power_mw } };
}

fn mapError(err: anyerror) error{ Malformed, OutOfMemory } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
}

const testing = std.testing;

const empty_data: catalog.Dataset = .{ .items = &.{}, .recipes = &.{}, .machines = &.{}, .map = .{ .nodes = &.{}, .wells = &.{}, .version = "" } };

test "random bytes decode to an error, never a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const data = empty_data;
    var prng: std.Random.DefaultPrng = .init(0x3071_d001);
    const random = prng.random();
    const alphabet = "{}[]\":,0123456789.-truefalsnl abcxyz_";
    var bytes: [256]u8 = undefined;
    for (0..5_000) |_| {
        _ = arena.reset(.retain_capacity);
        const len = random.uintLessThan(usize, bytes.len);
        for (bytes[0..len]) |*b| b.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        _ = decode(arena.allocator(), &data, random.uintLessThan(u8, 2), bytes[0..len], bytes[0..len]) catch |err| switch (err) {
            error.Malformed => continue,
            error.OutOfMemory => return err,
        };
    }
}

test "a factory with a place and a floor stands on the map; one with neither is listed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const data = empty_data;
    const text =
        \\{"power_mw":100,"built_power_mw":41.5,"factories":[
        \\{"number":1,"place":{"x":-10000,"y":20000},"status":"built","goals":[{"item":{"key":"K","name":"Rotor"},"per_minute":4}],
        \\ "floor":{"goals":[],"fits":true,"in":"west","out":"east","cell_m":2,"width":10,"height":20,
        \\  "foundations":0,"blocks":[],"belts":[],"crossings":0,"loops":0,"inputs":[],"outputs":[]}},
        \\{"number":2,"status":"part_built","goals":[]}]}
    ;
    const w = (try decode(arena.allocator(), &data, 0, text, "")).world;
    try testing.expectEqual(@as(usize, 2), w.factories.len);
    try testing.expectEqualStrings("4 Rotor", w.factories[0].goals);
    const g = w.factories[0].ghost.?;
    try testing.expectEqual(ghost.Point{ -100, 200 }, g.center);
    // The box is 20 m wide and 40 m tall, about its center.
    try testing.expectEqual(@as(?usize, 0), w.at(.{ -91, 219 }));
    try testing.expectEqual(@as(?usize, null), w.at(.{ -89, 200 }));
    try testing.expectEqual(Status.part_built, w.factories[1].status);
}
