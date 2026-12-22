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
const command = @import("command.zig");
const map_point = @import("../core/map_point.zig");

pub const Status = enum { built, part_built, committed };

pub const Factory = struct {
    number: u32,
    status: Status,
    /// What it makes, in a line: `10 Reinforced Iron Plate, 4 Rotor`.
    goals: []const u8,
    /// Its place on the map, in meters (x east, y south); null for a
    /// factory logged with none.
    place: ?ghost.Point,
    /// Its place exactly, as the log keeps it: what names it to fac, with
    /// `goal_words` (`fac state pack ... --origin`).
    at: ?map_point.MapPoint = null,
    /// Its goals as fac takes them back exactly: each item's key, then its
    /// rate as a fraction (`Desc_IronPlate_C 10/3`).
    goal_words: []const []const u8 = &.{},
    /// How its floor is laid out, as the factory keeps it (`fac state
    /// pack`); null when it keeps none, and the world's packing lays it.
    pack: ?command.Placer = null,
    /// Its box on the map, its floor, and its line; null when it has no
    /// place, or fac laid no floor out for it.
    ghost: ?ghost.Ghost,
    /// What it takes in that the world is short of, by name: `Iron Plate,
    /// Screws`; empty when none.
    short: []const u8 = "",
    /// What it makes or leaves that nothing takes: `Water`; empty when none.
    over: []const u8 = "",
};

/// Across the world, as `fac world` balances it (`balance`).
pub const Balance = struct {
    power: Power = .{},
    /// Every item a factory makes, leaves, or takes in, in key order.
    items: []const Item = &.{},

    pub const Power = struct {
        budget_mw: ?f64 = null,
        built_mw: f64 = 0,
        committed_mw: f64 = 0,
        /// Negative when the factories draw more than the budget; null with
        /// no budget.
        spare_mw: ?f64 = null,
    };

    pub const Mark = enum { short, unprocessed, unused, balanced, kept };

    pub const Item = struct {
        item: floor_scene.Ref,
        unit: []const u8 = "",
        status: Mark,
        net_per_minute: f64 = 0,
        makers: []const u32 = &.{},
        takers: []const u32 = &.{},
    };
};

pub const World = struct {
    factories: []const Factory,
    /// The state's power budget, when it sets one, and what is built draws.
    power_mw: ?f64,
    built_power_mw: f64,
    balance: Balance = .{},
    /// The train lines the state keeps (`fac state rail`), by number.
    rails: []const Rail = &.{},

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

/// A train line as the state keeps it: its stops by factory number (null
/// for one no longer in the world), its trains, the map points its legs
/// are dragged through (leg 1 from the first stop), and what each car
/// does at each stop of it (from 1).
pub const Rail = struct {
    number: u32,
    stops: []const ?u32 = &.{},
    trains: u8 = 1,
    via: []const struct { leg: u32, at: ghost.Cm } = &.{},
    cars: []const struct { car: u8, stop: u32, job: enum { load, unload }, item: floor_scene.Ref } = &.{},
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
        goals: []const struct { item: floor_scene.Ref, per_minute: f64, per_minute_fraction: []const u8 = "" } = &.{},
        status: Status,
        choices: struct { pack: ?command.Placer = null } = .{},
        nodes: []const []const u8 = &.{},
        committed_nodes: []const []const u8 = &.{},
        transport: ?ghost.TransportJson = null,
        floor: ?floor_scene.Floor = null,
    } = &.{},
    balance: Balance = .{},
    rails: []const Rail = &.{},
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
        var words: std.ArrayList([]const u8) = .empty;
        for (row.goals) |goal| {
            try goals.append(arena, try std.fmt.allocPrint(arena, "{d} {s}", .{ goal.per_minute, goal.item.name }));
            try words.appendSlice(arena, &.{ goal.item.key, if (goal.per_minute_fraction.len > 0) goal.per_minute_fraction else try std.fmt.allocPrint(arena, "{d}", .{goal.per_minute}) });
        }
        const place = if (row.place) |p| try ghost.meters(p) else null;
        f.* = .{
            .number = row.number,
            .status = row.status,
            .goals = try std.mem.join(arena, ", ", goals.items),
            .place = place,
            // `meters` checked it is in range.
            .at = if (row.place) |p| .{ .x = @intCast(p.x), .y = @intCast(p.y) } else null,
            .goal_words = words.items,
            .pack = row.choices.pack,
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
    for (factories) |*f| {
        var short: std.ArrayList([]const u8) = .empty;
        var over: std.ArrayList([]const u8) = .empty;
        for (json.balance.items) |row| switch (row.status) {
            .short => if (std.mem.findScalar(u32, row.takers, f.number) != null) try short.append(arena, row.item.name),
            .unprocessed, .unused => if (std.mem.findScalar(u32, row.makers, f.number) != null) try over.append(arena, row.item.name),
            .balanced, .kept => {},
        };
        f.short = try std.mem.join(arena, ", ", short.items);
        f.over = try std.mem.join(arena, ", ", over.items);
    }
    return .{ .world = .{ .factories = factories, .power_mw = json.power_mw, .built_power_mw = json.built_power_mw, .balance = json.balance, .rails = json.rails } };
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

test "the balance marks each factory with what it is short of and what nobody takes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const data = empty_data;
    const text =
        \\{"power_mw":400,"built_power_mw":27.75,"factories":[
        \\{"number":1,"status":"built","goals":[{"item":{"key":"P","name":"Iron Plate"},"per_minute":60}]},
        \\{"number":2,"status":"committed","goals":[{"item":{"key":"H","name":"Heavy Modular Frame"},"per_minute":2}]}],
        \\"balance":{"power":{"budget_mw":400,"built_mw":27.75,"committed_mw":352.5,"spare_mw":19.75},"items":[
        \\{"item":{"key":"H","name":"Heavy Modular Frame"},"unit":"items","status":"unused","net_per_minute":2,"makers":[2],"takers":[]},
        \\{"item":{"key":"P","name":"Iron Plate"},"unit":"items","status":"short","net_per_minute":-30,"makers":[1],"takers":[2]},
        \\{"item":{"key":"S","name":"Screws"},"unit":"items","status":"short","net_per_minute":-420,"makers":[],"takers":[2]}]}}
    ;
    const w = (try decode(arena.allocator(), &data, 0, text, "")).world;
    try testing.expectEqualStrings("", w.factories[0].short);
    try testing.expectEqualStrings("Iron Plate, Screws", w.factories[1].short);
    try testing.expectEqualStrings("Heavy Modular Frame", w.factories[1].over);
    try testing.expectEqual(@as(?f64, 19.75), w.balance.power.spare_mw);
    try testing.expectEqual(@as(usize, 3), w.balance.items.len);
}
