//! Decodes satisfactory-calculator.com's mapdata.json into a `Map`. This is
//! the only code that knows that format (ROADMAP.md Q4.1):
//!
//!   { "options": [tab, ...], "version": n, "lastBuild": n }
//!   tab    = { "tabId": "resource_nodes" | "resource_wells" | ..., "options": [group] }
//!   group  = { "name", "type", "options": [layer] }
//!   layer  = { "layerId", "purity", "markers": [marker] }
//!   marker = { "pathName", "type", "purity", "core" (wells only), "x", "y", "z", ... }
//!
//! fac reads only markers: each names its own resource and purity, so the
//! group and layer labels around it are not trusted. Other tabs are skipped
//! unread.

const std = @import("std");
const Allocator = std.mem.Allocator;
const JsonReader = @import("../core/json_reader.zig").JsonReader;
const Rational = @import("../core/rational.zig").Rational;
const catalog = @import("../catalog/catalog.zig");

pub const DecodeError = error{
    /// Not UTF-8.
    InvalidEncoding,
    InvalidJson,
    /// Valid JSON that is not shaped like mapdata.json.
    UnexpectedShape,
    MissingField,
    /// A field whose value cannot be read, such as an unknown purity.
    InvalidValue,
    /// A marker that names an item the catalog does not have.
    UnknownReference,
} || Allocator.Error;

/// Where decoding failed. Every field borrows the input or a literal.
pub const Diagnostic = struct {
    /// The marker's pathName, or the tab, when known.
    where: []const u8 = "",
    field: []const u8 = "",
    detail: []const u8 = "",

    pub fn format(d: Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (d.where.len > 0) {
            try writer.print(" in {s}", .{d.where});
            if (d.field.len > 0) try writer.print(".{s}", .{d.field});
        }
        if (d.detail.len > 0) try writer.print(": {s}", .{d.detail});
    }
};

/// The tabs fac reads. A marker's tab decides its site.
const Tab = enum {
    resource_nodes,
    resource_wells,
};

/// Decodes mapdata.json `bytes`, resolving each marker's resource against
/// `items`, which must be sorted by key (a catalog's items are). The map
/// borrows `bytes` and is otherwise allocated with `arena`. On error,
/// `diagnostic` says where.
pub fn decode(arena: Allocator, bytes: []const u8, items: []const catalog.Item, diagnostic: *Diagnostic) DecodeError!catalog.Map {
    diagnostic.* = .{};
    const text = if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) bytes[3..] else bytes;
    if (std.mem.startsWith(u8, text, "\xFF\xFE") or std.mem.startsWith(u8, text, "\xFE\xFF")) return error.InvalidEncoding;

    var state: State = .{ .arena = arena, .items = items, .diagnostic = diagnostic };
    var reader: JsonReader = .init(arena, text);
    try reader.expect(.object_begin);
    var version: []const u8 = "";
    while (try reader.objectKey()) |key| {
        if (std.mem.eql(u8, key, "options")) {
            try reader.expect(.array_begin);
            while (try reader.nextObject()) try state.readTab(&reader);
        } else if (std.mem.eql(u8, key, "version")) {
            version = try scalarText(&reader);
        } else {
            try reader.skip();
        }
    }
    try reader.expect(.end_of_document);

    for (std.enums.values(Tab)) |tab| {
        if (!state.seen.contains(tab)) {
            diagnostic.* = .{ .where = @tagName(tab), .detail = "the tab is missing" };
            return error.MissingField;
        }
    }
    return state.finish(version);
}

/// A marker as read, before nodes are sorted and wells numbered.
const RawNode = struct {
    id: []const u8,
    resource: catalog.ItemIndex,
    purity: catalog.Purity,
    core: ?[]const u8,
    position: catalog.Position,
};

const State = struct {
    arena: Allocator,
    items: []const catalog.Item,
    diagnostic: *Diagnostic,
    nodes: std.ArrayList(RawNode) = .empty,
    seen: std.EnumSet(Tab) = .empty,

    fn readTab(state: *State, r: *JsonReader) DecodeError!void {
        var tab: ?Tab = null;
        var skipped_options = false;
        while (try r.objectKey()) |key| {
            if (std.mem.eql(u8, key, "tabId")) {
                tab = std.meta.stringToEnum(Tab, try r.string());
                if (tab) |known| {
                    // Markers already skipped would be lost without a word.
                    if (skipped_options) {
                        state.diagnostic.* = .{ .where = @tagName(known), .detail = "the tab lists options before its tabId" };
                        return error.UnexpectedShape;
                    }
                    if (state.seen.contains(known)) {
                        state.diagnostic.* = .{ .where = @tagName(known), .detail = "the tab appears twice" };
                        return error.UnexpectedShape;
                    }
                    state.seen.insert(known);
                }
            } else if (std.mem.eql(u8, key, "options") and tab != null) {
                try state.readGroups(r, tab.?);
            } else {
                if (std.mem.eql(u8, key, "options")) skipped_options = true;
                try r.skip();
            }
        }
    }

    /// Walks groups, then layers, down to markers, skipping everything else.
    fn readGroups(state: *State, r: *JsonReader, tab: Tab) DecodeError!void {
        try r.expect(.array_begin);
        while (try r.nextObject()) {
            while (try r.objectKey()) |group_key| {
                if (!std.mem.eql(u8, group_key, "options")) {
                    try r.skip();
                    continue;
                }
                try r.expect(.array_begin);
                while (try r.nextObject()) {
                    while (try r.objectKey()) |layer_key| {
                        if (!std.mem.eql(u8, layer_key, "markers")) {
                            try r.skip();
                            continue;
                        }
                        try r.expect(.array_begin);
                        while (try r.nextObject()) try state.readMarker(r, tab);
                    }
                }
            }
        }
    }

    fn readMarker(state: *State, r: *JsonReader, tab: Tab) DecodeError!void {
        var id: ?[]const u8 = null;
        var item_key: ?[]const u8 = null;
        var purity_text: ?[]const u8 = null;
        var core: ?[]const u8 = null;
        var coordinates: [3]?[]const u8 = @splat(null);
        while (try r.objectKey()) |key| {
            if (key.len == 1 and key[0] >= 'x' and key[0] <= 'z') {
                coordinates[key[0] - 'x'] = try scalarText(r);
                continue;
            }
            const slot: *?[]const u8 = if (std.mem.eql(u8, key, "pathName"))
                &id
            else if (std.mem.eql(u8, key, "type"))
                &item_key
            else if (std.mem.eql(u8, key, "purity"))
                &purity_text
            else if (std.mem.eql(u8, key, "core"))
                &core
            else {
                try r.skip();
                continue;
            };
            slot.* = try r.string();
        }
        const diagnostic = state.diagnostic;
        diagnostic.* = .{ .where = id orelse @tagName(tab) };
        const path = shortName(id orelse return state.missing("pathName"));
        // Geysers sit among the wells with no resource: they belong to power,
        // not extraction (ROADMAP.md, known gaps).
        if (item_key == null and tab == .resource_wells and core == null) return;
        const key = item_key orelse return state.missing("type");
        const resource = catalog.indexOfKey(catalog.Item, state.items, key) orelse {
            diagnostic.* = .{ .where = path, .field = "type", .detail = key };
            return error.UnknownReference;
        };
        if (!state.items[resource].raw) {
            diagnostic.* = .{ .where = path, .field = "type", .detail = "not a raw resource" };
            return error.InvalidValue;
        }
        const purity = parsePurity(purity_text orelse return state.missing("purity")) orelse {
            diagnostic.* = .{ .where = path, .field = "purity", .detail = purity_text.? };
            return error.InvalidValue;
        };
        if (tab == .resource_wells and core == null) return state.missing("core");
        var position: [3]i32 = undefined;
        for (coordinates, &position, [_][]const u8{ "x", "y", "z" }) |text, *out, name| {
            out.* = parseCoordinate(text orelse return state.missing(name)) orelse {
                diagnostic.* = .{ .where = path, .field = name, .detail = text.? };
                return error.InvalidValue;
            };
        }
        try state.nodes.append(state.arena, .{
            .id = path,
            .resource = resource,
            .purity = purity,
            .core = if (tab == .resource_wells) shortName(core.?) else null,
            .position = .{ .x = position[0], .y = position[1], .z = position[2] },
        });
    }

    fn missing(state: *State, field: []const u8) DecodeError {
        state.diagnostic.field = field;
        return error.MissingField;
    }

    /// Sorts nodes by id, refuses duplicates, and numbers the wells.
    fn finish(state: *State, version: []const u8) DecodeError!catalog.Map {
        const raw = state.nodes.items;
        std.mem.sort(RawNode, raw, {}, struct {
            fn less(_: void, a: RawNode, b: RawNode) bool {
                return std.mem.lessThan(u8, a.id, b.id);
            }
        }.less);
        var cores: std.ArrayList([]const u8) = .empty;
        for (raw, 0..) |node, index| {
            if (index > 0 and std.mem.eql(u8, raw[index - 1].id, node.id)) {
                state.diagnostic.* = .{ .where = node.id, .detail = "the node is listed twice" };
                return error.UnexpectedShape;
            }
            if (node.core) |core| try cores.append(state.arena, core);
        }
        std.mem.sort([]const u8, cores.items, {}, lessString);
        var wells: std.ArrayList([]const u8) = .empty;
        for (cores.items) |core| {
            if (wells.last()) |last| if (std.mem.eql(u8, last, core)) continue;
            try wells.append(state.arena, core);
        }
        if (wells.items.len > std.math.maxInt(catalog.WellIndex)) return error.UnexpectedShape;

        const nodes = try state.arena.alloc(catalog.Node, raw.len);
        for (raw, nodes) |node, *out| {
            out.* = .{
                .id = node.id,
                .resource = node.resource,
                .purity = node.purity,
                .well = if (node.core) |core| wellIndex(wells.items, core) else null,
                .position = node.position,
            };
        }
        return .{ .nodes = nodes, .wells = wells.items, .version = version };
    }
};

fn lessString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// `core` is always in `wells`: `finish` built the list from the cores.
fn wellIndex(wells: []const []const u8, core: []const u8) catalog.WellIndex {
    const index = std.sort.binarySearch([]const u8, wells, core, struct {
        fn compare(wanted: []const u8, entry: []const u8) std.math.Order {
            return std.mem.order(u8, wanted, entry);
        }
    }.compare) orelse unreachable;
    return @intCast(index);
}

/// Every actor in the map's one level shares this prefix; without it a
/// name is still unique and reads as players see it: `BP_ResourceNode555`.
const level_prefix = "Persistent_Level:PersistentLevel.";

fn shortName(path: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, path, level_prefix)) path[level_prefix.len..] else path;
}

/// The game spells impure `RP_Inpure`; the corrected spelling is accepted
/// too, so a fix upstream does not break fac.
fn parsePurity(text: []const u8) ?catalog.Purity {
    const table = [_]struct { []const u8, catalog.Purity }{
        .{ "RP_Inpure", .impure },
        .{ "RP_Impure", .impure },
        .{ "RP_Normal", .normal },
        .{ "RP_Pure", .pure },
    };
    for (table) |entry| if (std.mem.eql(u8, entry[0], text)) return entry[1];
    return null;
}

/// A coordinate in centimeters, written as a decimal, rounded to the whole
/// centimeter (`catalog.Position`). Null when it is not a decimal or does not
/// fit an i32.
fn parseCoordinate(text: []const u8) ?i32 {
    const value = Rational.parseDecimal(text) catch return null;
    return std.math.cast(i32, value.round());
}

/// A string or a number, as written.
fn scalarText(r: *JsonReader) DecodeError![]const u8 {
    return switch (try r.token()) {
        .string, .number => |s| s,
        .allocated_string, .allocated_number => |s| s,
        else => error.UnexpectedShape,
    };
}

const testing = std.testing;

/// A small mapdata.json in the real file's shape. Its resources are the
/// raw items of `docs.minimal_docs`, so other modules' tests can pair them.
pub const minimal_mapdata =
    \\{
    \\  "options": [
    \\    {"tabId": "resource_nodes", "name": "Resource nodes", "options": [
    \\      {"name": "Iron Ore", "type": "Desc_OreIron_C", "options": [
    \\        {"layerId": "ironImpure", "purity": "RP_Inpure", "markers": [
    \\          {"pathName": "Level.BP_ResourceNode1", "x": -62536.7734375, "y": 228042.59375, "z": -3279.111328125, "type": "Desc_OreIron_C", "purity": "RP_Inpure", "obstructed": false, "lastCheck": "1"}]},
    \\        {"layerId": "ironPure", "purity": "RP_Pure", "markers": [
    \\          {"pathName": "Level.BP_ResourceNode2", "x": 1000, "y": 2000, "z": 0, "type": "Desc_OreIron_C", "purity": "RP_Pure"},
    \\          {"pathName": "Level.BP_ResourceNode3", "x": 51000, "y": 2000, "z": 0, "type": "Desc_OreIron_C", "purity": "RP_Pure"}]}]},
    \\      {"name": "Unknown nodes", "options": [{"layerId": "unknown", "markers": []}]}]},
    \\    {"tabId": "resource_wells", "name": "Resource wells", "options": [
    \\      {"name": "Water", "type": "Desc_Water_C", "options": [
    \\        {"layerId": "waterWellNormal", "purity": "RP_Normal", "markers": [
    \\          {"pathName": "Persistent_Level:PersistentLevel.BP_FrackingSatellite1", "type": "Desc_Water_C", "purity": "RP_Normal", "x": 100000, "y": 0, "z": 0, "core": "Level.BP_FrackingCore1"},
    \\          {"pathName": "Level.BP_FrackingSatellite2", "type": "Desc_Water_C", "purity": "RP_Pure", "x": 106000, "y": 0, "z": 0, "core": "Level.BP_FrackingCore1"}]}]},
    \\      {"name": "Geysers", "type": "Desc_Geyser_C", "options": [
    \\        {"layerId": "geyserNormal", "purity": "RP_Normal", "markers": [
    \\          {"pathName": "Level.BP_Geyser1", "purity": "RP_Normal", "x": 1, "y": 2, "z": 3}]}]}]},
    \\    {"tabId": "artifacts", "name": "Artifacts", "options": [{"markers": [{"pathName": "x", "deep": {"a": [1, 2]}}]}]},
    \\    {"button": true, "options": [{"name": null, "options": [1, "two", {"three": 3}]}]}
    \\  ],
    \\  "version": 1796743281,
    \\  "lastBuild": 523335
    \\}
;

/// The raw items of `docs.minimal_docs`, sorted by key.
const test_items = [_]catalog.Item{
    .{ .key = "Desc_IronIngot_C", .name = "Iron Ingot", .description = "", .form = .solid, .raw = false, .sink_points = 2 },
    .{ .key = "Desc_OreIron_C", .name = "Iron Ore", .description = "", .form = .solid, .raw = true, .sink_points = 1 },
    .{ .key = "Desc_Water_C", .name = "Water", .description = "", .form = .liquid, .raw = true, .sink_points = 0 },
};

fn decodeForTest(arena: Allocator, bytes: []const u8) DecodeError!catalog.Map {
    var diagnostic: Diagnostic = .{};
    return decode(arena, bytes, &test_items, &diagnostic);
}

test "decodes nodes and well satellites, and skips geysers and other tabs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const map = try decodeForTest(arena.allocator(), minimal_mapdata);
    try testing.expectEqualStrings("1796743281", map.version);
    try testing.expectEqual(@as(usize, 5), map.nodes.len);
    try testing.expectEqualStrings("BP_FrackingSatellite1", map.nodes[0].id); // the level prefix is dropped
    try testing.expectEqual(catalog.PurityCounts{ .impure = 1, .pure = 2 }, map.count(1, .node));
    try testing.expectEqual(catalog.PurityCounts{ .normal = 1, .pure = 1 }, map.count(2, .well));
    try testing.expectEqual(catalog.PurityCounts{}, map.count(2, .node));
    try testing.expectEqual(@as(usize, 1), map.wells.len);
    try testing.expectEqual(@as(usize, 1), map.wellCount(2));
    try testing.expectEqual(@as(?catalog.WellIndex, 0), map.nodes[0].well);
    // Coordinates round to the whole centimeter.
    const first_iron = map.nodes[2];
    try testing.expectEqualStrings("Level.BP_ResourceNode1", first_iron.id);
    try testing.expectEqual(catalog.Position{ .x = -62537, .y = 228043, .z = -3279 }, first_iron.position);
}

test "accepts a UTF-8 byte order mark and refuses UTF-16" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 5), (try decodeForTest(a, "\xEF\xBB\xBF" ++ minimal_mapdata)).nodes.len);
    try testing.expectError(error.InvalidEncoding, decodeForTest(a, "\xFF\xFE{\x00}\x00"));
}

test "reports where a bad map fails" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: Diagnostic = .{};
    const Case = struct { from: []const u8, to: []const u8, err: DecodeError, where: []const u8, field: []const u8 };
    const cases = [_]Case{
        .{ .from = "\"type\": \"Desc_OreIron_C\", \"purity\": \"RP_Pure\"}]", .to = "\"type\": \"Desc_Gold_C\", \"purity\": \"RP_Pure\"}]", .err = error.UnknownReference, .where = "Level.BP_ResourceNode3", .field = "type" },
        .{ .from = "\"type\": \"Desc_OreIron_C\", \"purity\": \"RP_Pure\"}]", .to = "\"type\": \"Desc_IronIngot_C\", \"purity\": \"RP_Pure\"}]", .err = error.InvalidValue, .where = "Level.BP_ResourceNode3", .field = "type" },
        .{ .from = "\"purity\": \"RP_Inpure\", \"obstructed\"", .to = "\"purity\": \"RP_Rich\", \"obstructed\"", .err = error.InvalidValue, .where = "Level.BP_ResourceNode1", .field = "purity" },
        .{ .from = "\"core\": \"Level.BP_FrackingCore1\"}]", .to = "\"x\": 1}]", .err = error.MissingField, .where = "Level.BP_FrackingSatellite2", .field = "core" },
        .{ .from = "\"y\": 2000, \"z\": 0, \"type\": \"Desc_OreIron_C\", \"purity\": \"RP_Pure\"}]", .to = "\"y\": 2000, \"type\": \"Desc_OreIron_C\", \"purity\": \"RP_Pure\"}]", .err = error.MissingField, .where = "Level.BP_ResourceNode3", .field = "z" },
        .{ .from = "\"x\": 51000,", .to = "\"x\": \"far\",", .err = error.InvalidValue, .where = "Level.BP_ResourceNode3", .field = "x" },
        .{ .from = "\"x\": 51000,", .to = "\"x\": 2147483648,", .err = error.InvalidValue, .where = "Level.BP_ResourceNode3", .field = "x" },
        .{ .from = "Level.BP_ResourceNode3", .to = "Level.BP_ResourceNode2", .err = error.UnexpectedShape, .where = "Level.BP_ResourceNode2", .field = "" },
        .{ .from = "\"tabId\": \"resource_wells\"", .to = "\"tabId\": \"wells\"", .err = error.MissingField, .where = "resource_wells", .field = "" },
        .{ .from = "\"tabId\": \"artifacts\"", .to = "\"tabId\": \"resource_nodes\"", .err = error.UnexpectedShape, .where = "resource_nodes", .field = "" },
    };
    for (cases) |case| {
        const bytes = try std.mem.replaceOwned(u8, a, minimal_mapdata, case.from, case.to);
        try testing.expect(!std.mem.eql(u8, bytes, minimal_mapdata));
        try testing.expectError(case.err, decode(a, bytes, &test_items, &diagnostic));
        try testing.expectEqualStrings(case.where, diagnostic.where);
        try testing.expectEqualStrings(case.field, diagnostic.field);
    }
    // A resource tab whose markers come before its tabId would be skipped.
    try testing.expectError(error.UnexpectedShape, decodeForTest(a,
        \\{"options": [{"options": [], "tabId": "resource_nodes"}, {"tabId": "resource_wells", "options": []}]}
    ));
    try testing.expectError(error.InvalidJson, decodeForTest(a, "{\"options\": ["));
    try testing.expectError(error.UnexpectedShape, decodeForTest(a, "[]"));
}

test "property: random bytes and mutated maps never crash the decoder" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x3A9_D47A);
    const random = prng.random();
    var buffer: [minimal_mapdata.len]u8 = undefined;
    for (0..3000) |round| {
        _ = arena.reset(.retain_capacity);
        @memcpy(&buffer, minimal_mapdata);
        var len: usize = buffer.len;
        if (round % 3 == 0) {
            len = random.uintAtMost(usize, 256);
            random.bytes(buffer[0..len]);
        } else {
            for (0..random.uintAtMost(usize, 4)) |_| {
                buffer[random.uintLessThan(usize, len)] = "\"{}[],:0aZ_ "[random.uintLessThan(usize, 12)];
            }
            if (random.uintLessThan(u8, 4) == 0) len = random.uintAtMost(usize, len);
        }
        if (decodeForTest(arena.allocator(), buffer[0..len])) |map| {
            for (map.nodes) |node| {
                try testing.expect(test_items[node.resource].raw);
                if (node.well) |well| try testing.expect(well < map.wells.len);
            }
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        }
    }
}
