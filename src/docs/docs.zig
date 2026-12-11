//! Decodes the game's docs.json into a `Catalog`. This is the only code that
//! knows docs.json's format (ROADMAP.md Q4.1): a JSON array of
//! `{ "NativeClass": ..., "Classes": [ { field: string, ... } ] }` groups,
//! usually UTF-16 LE with a byte order mark, whose string values hold Unreal
//! property text (`ue_text.zig`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;
const catalog = @import("../catalog/catalog.zig");
const ue_text = @import("ue_text.zig");

const Catalog = catalog.Catalog;
const Item = catalog.Item;
const Recipe = catalog.Recipe;
const Machine = catalog.Machine;
const Amount = catalog.Amount;

pub const DecodeError = error{
    /// Not UTF-8 or UTF-16 LE, or invalid in its encoding.
    InvalidEncoding,
    InvalidJson,
    /// Valid JSON that is not shaped like docs.json.
    UnexpectedShape,
    MissingField,
    /// A field whose value cannot be read, such as a bad number.
    InvalidValue,
    /// A class that names an item or machine that does not exist.
    UnknownReference,
} || Allocator.Error;

/// Where decoding failed. Every field borrows the input or a literal.
pub const Diagnostic = struct {
    class: []const u8 = "",
    field: []const u8 = "",
    detail: []const u8 = "",

    pub fn format(d: Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (d.class.len > 0) {
            try writer.print(" in {s}", .{d.class});
            if (d.field.len > 0) try writer.print(".{s}", .{d.field});
        }
        if (d.detail.len > 0) try writer.print(": {s}", .{d.detail});
    }
};

/// Decodes docs.json `bytes` into a catalog. Everything the catalog holds is
/// allocated with `arena` or borrows `bytes`' transcoded copy, so the
/// catalog lives as long as the arena. On error, `diagnostic` says where.
pub fn decode(arena: Allocator, bytes: []const u8, diagnostic: *Diagnostic) DecodeError!Catalog {
    const text = try toUtf8(arena, bytes);
    const groups = try readGroups(arena, text, diagnostic);
    const items = try buildItems(arena, groups, diagnostic);
    const machines = try buildMachines(arena, groups, items, diagnostic);
    const recipes = try buildRecipes(arena, groups, items, machines, diagnostic);
    return Catalog.init(arena, items, recipes, machines);
}

/// docs.json ships as UTF-16 LE with a byte order mark. UTF-8, with or
/// without a mark, passes through, so a later processor step can emit it.
fn toUtf8(arena: Allocator, bytes: []const u8) DecodeError![]const u8 {
    if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) return bytes[3..];
    if (std.mem.startsWith(u8, bytes, "\xFE\xFF")) return error.InvalidEncoding; // UTF-16 BE
    if (!std.mem.startsWith(u8, bytes, "\xFF\xFE")) return bytes;
    const body = bytes[2..];
    if (body.len % 2 != 0) return error.InvalidEncoding;
    // The input may not be 2-byte aligned, so copy it into u16s first.
    const units = try arena.alloc(u16, body.len / 2);
    @memcpy(std.mem.sliceAsBytes(units), body);
    return std.unicode.utf16LeToUtf8Alloc(arena, units) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidEncoding,
    };
}

/// The docs.json groups fac reads, named by their NativeClass. A class in
/// any other group is skipped unread.
const Group = enum {
    item,
    resource,
    recipe,
    manufacturer,
    variable_manufacturer,
    extractor,

    fn of(native_class: []const u8) ?Group {
        const table = [_]struct { []const u8, Group }{
            .{ "FGItemDescriptor", .item },
            .{ "FGEquipmentDescriptor", .item },
            .{ "FGItemDescriptorBiomass", .item },
            .{ "FGConsumableDescriptor", .item },
            .{ "FGAmmoTypeProjectile", .item },
            .{ "FGAmmoTypeSpreadshot", .item },
            .{ "FGAmmoTypeInstantHit", .item },
            .{ "FGItemDescriptorNuclearFuel", .item },
            .{ "FGPowerShardDescriptor", .item },
            .{ "FGItemDescriptorPowerBoosterFuel", .item },
            .{ "FGResourceDescriptor", .resource },
            .{ "FGRecipe", .recipe },
            .{ "FGBuildableManufacturer", .manufacturer },
            .{ "FGBuildableManufacturerVariablePower", .variable_manufacturer },
            .{ "FGBuildableResourceExtractor", .extractor },
            .{ "FGBuildableWaterPump", .extractor },
            .{ "FGBuildableFrackingExtractor", .extractor },
        };
        for (table) |entry| if (std.mem.eql(u8, entry[0], native_class)) return entry[1];
        return null;
    }
};

/// One class from docs.json: its string fields in file order.
const Record = struct {
    fields: []const Field,

    const Field = struct { key: []const u8, value: []const u8 };

    fn get(record: Record, name: []const u8) ?[]const u8 {
        for (record.fields) |field| if (std.mem.eql(u8, field.key, name)) return field.value;
        return null;
    }

    fn key(record: Record) []const u8 {
        return record.get("ClassName") orelse "";
    }

    /// The field's value, or `error.MissingField` with `diagnostic` set.
    fn require(record: Record, field: []const u8, diagnostic: *Diagnostic) DecodeError![]const u8 {
        diagnostic.* = .{ .class = record.key(), .field = field };
        return record.get(field) orelse error.MissingField;
    }
};

const Groups = std.EnumArray(Group, []const Record);

fn readGroups(arena: Allocator, text: []const u8, diagnostic: *Diagnostic) DecodeError!Groups {
    var lists: std.EnumArray(Group, std.ArrayList(Record)) = .initFill(.empty);
    var reader: JsonReader = .{ .scanner = .initCompleteInput(arena, text), .arena = arena };
    try reader.expect(.array_begin);
    while (true) {
        switch (try reader.token()) {
            .array_end => break,
            .object_begin => {},
            else => return error.UnexpectedShape,
        }
        var group: ?Group = null;
        var native_seen = false;
        while (try reader.objectKey()) |key| {
            if (std.mem.eql(u8, key, "NativeClass")) {
                group = Group.of(ue_text.className(try reader.string()));
                native_seen = true;
            } else if (std.mem.eql(u8, key, "Classes")) {
                if (!native_seen) {
                    diagnostic.* = .{ .detail = "a group lists Classes before its NativeClass" };
                    return error.UnexpectedShape;
                }
                if (group) |known| {
                    try reader.readClasses(lists.getPtr(known));
                } else {
                    try reader.skip();
                }
            } else {
                try reader.skip();
            }
        }
    }
    try reader.expect(.end_of_document);
    var groups: Groups = undefined;
    for (std.enums.values(Group)) |group| groups.set(group, lists.getPtr(group).items);
    return groups;
}

const JsonReader = struct {
    scanner: std.json.Scanner,
    arena: Allocator,

    fn token(r: *JsonReader) DecodeError!std.json.Token {
        return r.scanner.nextAlloc(r.arena, .alloc_if_needed) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidJson,
        };
    }

    fn expect(r: *JsonReader, comptime tag: std.meta.Tag(std.json.Token)) DecodeError!void {
        const next = try r.token();
        if (next != tag) return error.UnexpectedShape;
    }

    fn string(r: *JsonReader) DecodeError![]const u8 {
        return switch (try r.token()) {
            .string => |s| s,
            .allocated_string => |s| s,
            else => error.UnexpectedShape,
        };
    }

    /// The next key of the current object, or null at its end.
    fn objectKey(r: *JsonReader) DecodeError!?[]const u8 {
        return switch (try r.token()) {
            .object_end => null,
            .string => |s| s,
            .allocated_string => |s| s,
            else => error.UnexpectedShape,
        };
    }

    fn skip(r: *JsonReader) DecodeError!void {
        r.scanner.skipValue() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
    }

    /// Reads an array of class objects. Fields whose values are not strings
    /// are skipped: docs.json writes every property as a string.
    fn readClasses(r: *JsonReader, out: *std.ArrayList(Record)) DecodeError!void {
        try r.expect(.array_begin);
        while (true) {
            switch (try r.token()) {
                .array_end => return,
                .object_begin => {},
                else => return error.UnexpectedShape,
            }
            var fields: std.ArrayList(Record.Field) = .empty;
            while (try r.objectKey()) |key| {
                const kind = r.scanner.peekNextTokenType() catch return error.InvalidJson;
                if (kind != .string) {
                    try r.skip();
                    continue;
                }
                try fields.append(r.arena, .{ .key = key, .value = try r.string() });
            }
            try out.append(r.arena, .{ .fields = try fields.toOwnedSlice(r.arena) });
        }
    }
};

fn lessByKey(comptime T: type) fn (void, T, T) bool {
    return struct {
        fn less(_: void, a: T, b: T) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.less;
}

/// Sorts by key and refuses duplicates, so a key names one thing.
fn sortUnique(comptime T: type, list: []T, diagnostic: *Diagnostic) DecodeError!void {
    std.mem.sort(T, list, {}, lessByKey(T));
    if (list.len < 2) return;
    for (list[1..], list[0 .. list.len - 1]) |current, previous| {
        if (std.mem.eql(u8, current.key, previous.key)) {
            diagnostic.* = .{ .class = current.key, .detail = "the class is defined twice" };
            return error.UnexpectedShape;
        }
    }
}

/// The index of `key` in a list sorted by key.
fn indexOf(comptime T: type, list: []const T, key: []const u8) ?u16 {
    const Compare = struct {
        fn compare(wanted: []const u8, entry: T) std.math.Order {
            return std.mem.order(u8, wanted, entry.key);
        }
    };
    const index = std.sort.binarySearch(T, list, key, Compare.compare) orelse return null;
    return @intCast(index);
}

fn buildItems(arena: Allocator, groups: Groups, diagnostic: *Diagnostic) DecodeError![]const Item {
    var items: std.ArrayList(Item) = .empty;
    for ([_]Group{ .item, .resource }) |group| {
        for (groups.get(group)) |record| {
            try items.append(arena, .{
                .key = try record.require("ClassName", diagnostic),
                .name = try record.require("mDisplayName", diagnostic),
                .description = try normalizeNewlines(arena, try record.require("mDescription", diagnostic)),
                .form = try parseForm(try record.require("mForm", diagnostic)),
                .raw = group == .resource,
                .sink_points = if (record.get("mResourceSinkPoints")) |points|
                    std.fmt.parseInt(u32, points, 10) catch return error.InvalidValue
                else
                    null,
            });
        }
    }
    if (items.items.len > std.math.maxInt(catalog.ItemIndex)) return error.UnexpectedShape;
    try sortUnique(Item, items.items, diagnostic);
    return items.items;
}

fn parseForm(text: []const u8) DecodeError!catalog.Form {
    if (std.mem.eql(u8, text, "RF_SOLID")) return .solid;
    if (std.mem.eql(u8, text, "RF_LIQUID")) return .liquid;
    if (std.mem.eql(u8, text, "RF_GAS")) return .gas;
    return error.InvalidValue;
}

fn parseBool(text: []const u8) DecodeError!bool {
    if (std.mem.eql(u8, text, "True")) return true;
    if (std.mem.eql(u8, text, "False")) return false;
    return error.InvalidValue;
}

fn parseRational(text: []const u8) DecodeError!Rational {
    return Rational.parseDecimal(text) catch error.InvalidValue;
}

/// Arithmetic on numbers from the file can overflow; that is bad data.
fn checked(result: Rational.Error!Rational) DecodeError!Rational {
    return result catch error.InvalidValue;
}

/// docs.json writes Windows line endings inside its text. The catalog holds
/// `\n` only, so no consumer sees the file's platform.
fn normalizeNewlines(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, text, '\r') == null) return text;
    const out = try arena.alloc(u8, text.len);
    var len: usize = 0;
    for (text, 0..) |char, index| {
        if (char != '\r') {
            out[len] = char;
        } else if (index + 1 < text.len and text[index + 1] == '\n') {
            continue;
        } else {
            out[len] = '\n';
        }
        len += 1;
    }
    return out[0..len];
}

/// The texts of a tuple's entries, such as each path in
/// `("/Game/A.A_C","/Game/B.B_C")`. Empty text means an empty list.
fn parseTexts(arena: Allocator, text: []const u8) DecodeError![]const []const u8 {
    const node = ue_text.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidValue,
    };
    const entries = switch (node) {
        .text => |empty| return if (empty.len == 0) &.{} else error.InvalidValue,
        .tuple => |entries| entries,
    };
    const texts = try arena.alloc([]const u8, entries.len);
    for (entries, texts) |entry, *out| {
        if (entry.key != null or entry.value != .text) return error.InvalidValue;
        out.* = entry.value.text;
    }
    return texts;
}

fn buildMachines(arena: Allocator, groups: Groups, items: []const Item, diagnostic: *Diagnostic) DecodeError![]const Machine {
    var machines: std.ArrayList(Machine) = .empty;
    for ([_]Group{ .manufacturer, .variable_manufacturer }) |group| {
        for (groups.get(group)) |record| {
            try machines.append(arena, .{
                .key = try record.require("ClassName", diagnostic),
                .name = try record.require("mDisplayName", diagnostic),
                .description = try normalizeNewlines(arena, try record.require("mDescription", diagnostic)),
                .power = try parseRational(try record.require("mPowerConsumption", diagnostic)),
                .kind = .{ .manufacturer = .{ .variable_power = group == .variable_manufacturer } },
            });
        }
    }
    for (groups.get(.extractor)) |record| {
        try machines.append(arena, .{
            .key = try record.require("ClassName", diagnostic),
            .name = try record.require("mDisplayName", diagnostic),
            .description = try normalizeNewlines(arena, try record.require("mDescription", diagnostic)),
            .power = try parseRational(try record.require("mPowerConsumption", diagnostic)),
            .kind = .{ .extractor = try buildExtractor(arena, record, items, diagnostic) },
        });
    }
    if (machines.items.len > std.math.maxInt(catalog.MachineIndex)) return error.UnexpectedShape;
    try sortUnique(Machine, machines.items, diagnostic);
    return machines.items;
}

fn buildExtractor(arena: Allocator, record: Record, items: []const Item, diagnostic: *Diagnostic) DecodeError!catalog.Extractor {
    const cycle = try parseRational(try record.require("mExtractCycleTime", diagnostic));
    if (!cycle.isPositive()) return error.InvalidValue;
    const per_cycle = try parseRational(try record.require("mItemsPerCycle", diagnostic));

    var forms: std.EnumSet(catalog.Form) = .empty;
    for (try parseTexts(arena, try record.require("mAllowedResourceForms", diagnostic))) |text| {
        forms.insert(try parseForm(text));
    }
    // Fluid amounts are thousandths of a cubic meter, so an extractor that
    // mixed solids and fluids would have no single unit.
    const fluid = forms.contains(.liquid) or forms.contains(.gas);
    if (forms.count() == 0 or (fluid and forms.contains(.solid))) return error.InvalidValue;

    var resources: std.ArrayList(catalog.ItemIndex) = .empty;
    if (try parseBool(try record.require("mOnlyAllowCertainResources", diagnostic))) {
        for (try parseTexts(arena, try record.require("mAllowedResources", diagnostic))) |path| {
            const name = ue_text.className(path);
            const index = indexOf(Item, items, name) orelse {
                diagnostic.detail = name;
                return error.UnknownReference;
            };
            try resources.append(arena, index);
        }
        std.mem.sort(catalog.ItemIndex, resources.items, {}, std.sort.asc(catalog.ItemIndex));
    } else {
        for (items, 0..) |item, index| {
            if (item.raw and forms.contains(item.form)) try resources.append(arena, @intCast(index));
        }
    }
    return .{
        .cycle = cycle,
        .per_cycle = if (fluid) try checked(per_cycle.div(Rational.int(1000))) else per_cycle,
        .resources = resources.items,
    };
}

fn buildRecipes(
    arena: Allocator,
    groups: Groups,
    items: []const Item,
    machines: []const Machine,
    diagnostic: *Diagnostic,
) DecodeError![]const Recipe {
    var recipes: std.ArrayList(Recipe) = .empty;
    for (groups.get(.recipe)) |record| {
        // A recipe is a production recipe when a manufacturer makes it.
        // The others are built by the build gun or crafted by hand.
        var machine: ?catalog.MachineIndex = null;
        for (try parseTexts(arena, try record.require("mProducedIn", diagnostic))) |path| {
            const index = indexOf(Machine, machines, ue_text.className(path)) orelse continue;
            if (machines[index].kind != .manufacturer) continue;
            if (machine != null) {
                diagnostic.detail = "the recipe is made in more than one machine";
                return error.UnexpectedShape;
            }
            machine = index;
        }
        const machine_index = machine orelse continue;

        const key = try record.require("ClassName", diagnostic);
        const name = try record.require("mDisplayName", diagnostic);
        const duration = try parseRational(try record.require("mManufactoringDuration", diagnostic));
        if (!duration.isPositive()) return error.InvalidValue;
        const outputs = try parseAmounts(arena, record, "mProduct", items, diagnostic);
        if (outputs.len == 0) {
            diagnostic.detail = "the recipe has no products";
            return error.InvalidValue;
        }
        const power: ?catalog.PowerRange = switch (machines[machine_index].kind) {
            .manufacturer => |m| if (m.variable_power) blk: {
                const constant = try parseRational(try record.require("mVariablePowerConsumptionConstant", diagnostic));
                const factor = try parseRational(try record.require("mVariablePowerConsumptionFactor", diagnostic));
                break :blk .{ .min = constant, .max = try checked(constant.add(factor)) };
            } else null,
            .extractor => unreachable, // filtered above
        };
        try recipes.append(arena, .{
            .key = key,
            .name = name,
            .machine = machine_index,
            .duration = duration,
            .inputs = try parseAmounts(arena, record, "mIngredients", items, diagnostic),
            .outputs = outputs,
            .alternate = isAlternate(key, name),
            .power = power,
        });
    }
    if (recipes.items.len > std.math.maxInt(catalog.RecipeIndex)) return error.UnexpectedShape;
    try sortUnique(Recipe, recipes.items, diagnostic);
    return recipes.items;
}

/// docs.json marks alternates two ways, each with an exception: the key
/// `Recipe_Alternate_Turbofuel_C` is named plain "Turbofuel", and "Alternate:
/// Pure Aluminum Ingot" has the key `Recipe_PureAluminumIngot_C`. The
/// schematics that unlock alternates are no better: they also unlock standard
/// recipes, such as Packaged Turbofuel. So either mark counts.
fn isAlternate(key: []const u8, name: []const u8) bool {
    return std.mem.startsWith(u8, key, "Recipe_Alternate_") or std.mem.startsWith(u8, name, "Alternate:");
}

/// Reads `((ItemClass="...Desc_X_C'",Amount=3),...)` into amounts in each
/// item's unit.
fn parseAmounts(
    arena: Allocator,
    record: Record,
    field: []const u8,
    items: []const Item,
    diagnostic: *Diagnostic,
) DecodeError![]const Amount {
    const text = try record.require(field, diagnostic);
    const node = ue_text.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidValue,
    };
    const entries = switch (node) {
        .text => |empty| return if (empty.len == 0) &.{} else error.InvalidValue,
        .tuple => |entries| entries,
    };
    const amounts = try arena.alloc(Amount, entries.len);
    for (entries, amounts) |entry, *out| {
        if (entry.value != .tuple) return error.InvalidValue;
        var item_path: ?[]const u8 = null;
        var amount_text: ?[]const u8 = null;
        for (entry.value.tuple) |part| {
            const name = part.key orelse return error.InvalidValue;
            if (part.value != .text) return error.InvalidValue;
            if (std.mem.eql(u8, name, "ItemClass")) item_path = part.value.text;
            if (std.mem.eql(u8, name, "Amount")) amount_text = part.value.text;
        }
        const item_key = ue_text.className(item_path orelse return error.InvalidValue);
        const item = indexOf(Item, items, item_key) orelse {
            diagnostic.detail = item_key;
            return error.UnknownReference;
        };
        const amount = try parseRational(amount_text orelse return error.InvalidValue);
        if (!amount.isPositive()) return error.InvalidValue;
        out.* = .{
            .item = item,
            .amount = if (items[item].form.isFluid()) try checked(amount.div(Rational.int(1000))) else amount,
        };
    }
    return amounts;
}

const testing = std.testing;

/// The smallest docs.json-shaped input with one of everything, as UTF-8.
/// Other modules' tests use it so they do not depend on the real dataset.
pub const minimal_docs =
    \\[
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGResourceDescriptor'","Classes":[
    \\  {"ClassName":"Desc_OreIron_C","mDisplayName":"Iron Ore","mDescription":"Ore.","mForm":"RF_SOLID","mResourceSinkPoints":"1"},
    \\  {"ClassName":"Desc_Water_C","mDisplayName":"Water","mDescription":"Wet.","mForm":"RF_LIQUID","mResourceSinkPoints":"0"}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGBuildableWall'","Classes":[{"ClassName":"Skipped","mSomething":["not","read"]}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGItemDescriptor'","Classes":[
    \\  {"ClassName":"Desc_IronIngot_C","mDisplayName":"Iron Ingot","mDescription":"Line one.\r\nLine \"two\".","mForm":"RF_SOLID","mResourceSinkPoints":"2","mExtra":7}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGBuildableManufacturer'","Classes":[
    \\  {"ClassName":"Build_SmelterMk1_C","mDisplayName":"Smelter","mDescription":"Hot.","mPowerConsumption":"4.000000"}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGBuildableResourceExtractor'","Classes":[
    \\  {"ClassName":"Build_MinerMk1_C","mDisplayName":"Miner Mk.1","mDescription":"Digs.","mPowerConsumption":"5.000000","mExtractCycleTime":"1.000000","mItemsPerCycle":"1","mAllowedResourceForms":"(RF_SOLID)","mOnlyAllowCertainResources":"False","mAllowedResources":""}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGBuildableWaterPump'","Classes":[
    \\  {"ClassName":"Build_WaterPump_C","mDisplayName":"Water Extractor","mDescription":"Pumps.","mPowerConsumption":"20.000000","mExtractCycleTime":"1.000000","mItemsPerCycle":"2000","mAllowedResourceForms":"(RF_LIQUID)","mOnlyAllowCertainResources":"True","mAllowedResources":"(\"/Script/Engine.BlueprintGeneratedClass'/Game/W/Desc_Water.Desc_Water_C'\")"}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGRecipe'","Classes":[
    \\  {"ClassName":"Recipe_IngotIron_C","mDisplayName":"Iron Ingot","mIngredients":"((ItemClass=\"/Script/Engine.BlueprintGeneratedClass'/Game/O/Desc_OreIron.Desc_OreIron_C'\",Amount=1))","mProduct":"((ItemClass=\"/Script/Engine.BlueprintGeneratedClass'/Game/I/Desc_IronIngot.Desc_IronIngot_C'\",Amount=1))","mManufactoringDuration":"2.000000","mProducedIn":"(\"/Game/S/Build_SmelterMk1.Build_SmelterMk1_C\",\"/Game/W/BP_WorkBenchComponent.BP_WorkBenchComponent_C\")","mVariablePowerConsumptionConstant":"0.000000","mVariablePowerConsumptionFactor":"1.000000"},
    \\  {"ClassName":"Recipe_Wall_C","mDisplayName":"Wall","mIngredients":"","mProduct":"((ItemClass=\"/Game/Desc_Nope.Desc_Nope_C'\",Amount=1))","mManufactoringDuration":"1.000000","mProducedIn":"(\"/Game/BuildGun/BP_BuildGun.BP_BuildGun_C\")"}]}
    \\]
;

fn decodeForTest(arena: Allocator, bytes: []const u8) DecodeError!Catalog {
    var diagnostic: Diagnostic = .{};
    return decode(arena, bytes, &diagnostic);
}

test "decodes a minimal docs.json in UTF-8" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeForTest(arena.allocator(), minimal_docs);

    try testing.expectEqual(@as(usize, 3), c.items.len);
    try testing.expectEqualStrings("Desc_IronIngot_C", c.items[0].key);
    try testing.expectEqualStrings("Line one.\nLine \"two\".", c.items[0].description);
    try testing.expect(c.items[1].raw and c.items[1].form == .solid);
    try testing.expect(c.items[2].form == .liquid);

    try testing.expectEqual(@as(usize, 3), c.machines.len);
    const miner = c.machines[0].kind.extractor;
    try testing.expectEqualStrings("Build_MinerMk1_C", c.machines[0].key);
    try testing.expectEqual(Rational.int(60), try miner.perMinute());
    try testing.expectEqualSlices(u16, &.{1}, miner.resources);
    const pump = c.machines[2].kind.extractor;
    try testing.expectEqual(Rational.int(120), try pump.perMinute());
    try testing.expectEqualSlices(u16, &.{2}, pump.resources);

    // The build gun recipe is not a production recipe, so its unknown
    // product is never resolved.
    try testing.expectEqual(@as(usize, 1), c.recipes.len);
    const ingot = c.recipes[0];
    try testing.expectEqualStrings("Smelter", c.machines[ingot.machine].name);
    try testing.expectEqual(Rational.int(30), try ingot.perMinute(ingot.outputs[0].amount));
    try testing.expect(ingot.power == null and !ingot.alternate);
    try testing.expectEqualSlices(u16, &.{0}, c.producers[0]);
    try testing.expectEqualSlices(u16, &.{0}, c.consumers[1]);
}

test "decodes UTF-16 LE with a byte order mark, as the game ships it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const units = try std.unicode.utf8ToUtf16LeAlloc(a, minimal_docs);
    const bytes = try a.alloc(u8, 2 + units.len * 2);
    bytes[0] = 0xFF;
    bytes[1] = 0xFE;
    @memcpy(bytes[2..], std.mem.sliceAsBytes(units));
    try testing.expectEqual(@as(usize, 1), (try decodeForTest(a, bytes)).recipes.len);
    // Odd length and unpaired surrogates are encoding errors.
    try testing.expectError(error.InvalidEncoding, decodeForTest(a, bytes[0 .. bytes.len - 1]));
    try testing.expectError(error.InvalidEncoding, decodeForTest(a, "\xFF\xFE\x00\xD8"));
    try testing.expectError(error.InvalidEncoding, decodeForTest(a, "\xFE\xFF\x00["));
}

test "reports where a bad document fails" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: Diagnostic = .{};

    const bad_reference = try std.mem.replaceOwned(u8, a, minimal_docs, "Desc_OreIron.Desc_OreIron_C'\\\",Amount=1", "Desc_Gone.Desc_Gone_C'\\\",Amount=1");
    try testing.expectError(error.UnknownReference, decode(a, bad_reference, &diagnostic));
    try testing.expectEqualStrings("Recipe_IngotIron_C", diagnostic.class);
    try testing.expectEqualStrings("Desc_Gone_C", diagnostic.detail);
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings(" in Recipe_IngotIron_C.mIngredients: Desc_Gone_C", try std.mem.print(&buffer, "{f}", .{diagnostic}));

    const missing = try std.mem.replaceOwned(u8, a, minimal_docs, "\"mPowerConsumption\":\"4.000000\"", "\"mPower\":\"4\"");
    try testing.expectError(error.MissingField, decode(a, missing, &diagnostic));
    try testing.expectEqualStrings("mPowerConsumption", diagnostic.field);

    const zero_cycle = try std.mem.replaceOwned(u8, a, minimal_docs, "\"mManufactoringDuration\":\"2.000000\"", "\"mManufactoringDuration\":\"0\"");
    try testing.expectError(error.InvalidValue, decode(a, zero_cycle, &diagnostic));

    const duplicate = try std.mem.replaceOwned(u8, a, minimal_docs, "Desc_Water_C\",\"mDisplayName\"", "Desc_OreIron_C\",\"mDisplayName\"");
    try testing.expectError(error.UnexpectedShape, decode(a, duplicate, &diagnostic));
    try testing.expectEqualStrings("Desc_OreIron_C", diagnostic.class);

    try testing.expectError(error.InvalidJson, decodeForTest(a, "[{\"NativeClass\":"));
    try testing.expectError(error.UnexpectedShape, decodeForTest(a, "{}"));
    try testing.expectError(error.UnexpectedShape, decodeForTest(a, "[{\"Classes\":[]}]"));
    try testing.expectEqual(@as(usize, 0), (try decodeForTest(a, "[]")).items.len);
}

test "property: random bytes and mutated documents never crash the decoder" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0xD0C5_0001);
    const random = prng.random();
    var buffer: [minimal_docs.len]u8 = undefined;
    for (0..3000) |round| {
        _ = arena.reset(.retain_capacity);
        @memcpy(&buffer, minimal_docs);
        var len: usize = buffer.len;
        if (round % 3 == 0) {
            // Pure noise, sometimes behind a UTF-16 byte order mark.
            len = random.uintAtMost(usize, 256);
            random.bytes(buffer[0..len]);
            if (len >= 2 and random.boolean()) @memcpy(buffer[0..2], "\xFF\xFE");
        } else {
            // A real document with a few bytes changed or cut short.
            for (0..random.uintAtMost(usize, 4)) |_| {
                buffer[random.uintLessThan(usize, len)] = "\"{}[],:()=\\'0aZ"[random.uintLessThan(usize, 15)];
            }
            if (random.uintLessThan(u8, 4) == 0) len = random.uintAtMost(usize, len);
        }
        if (decodeForTest(arena.allocator(), buffer[0..len])) |c| {
            for (c.recipes) |recipe| try testing.expect(recipe.duration.isPositive() and recipe.outputs.len > 0);
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        }
    }
}
