//! Decodes the game's docs.json into a `Catalog`. This is the only code that
//! knows docs.json's format (ROADMAP.md Q4.1): a JSON array of
//! `{ "NativeClass": ..., "Classes": [ { field: string, ... } ] }` groups,
//! usually UTF-16 LE with a byte order mark, whose string values hold Unreal
//! property text (`ue_text.zig`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;
const JsonReader = @import("../core/json_reader.zig").JsonReader;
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
    const belts = try buildTransports(arena, groups.get(.belt), .belt, diagnostic);
    const pipes = try buildTransports(arena, groups.get(.pipe), .pipe, diagnostic);
    const unlocks = try linkUnlocks(arena, groups, recipes, machines, belts, pipes, diagnostic);
    var catalog_ = try Catalog.init(arena, items, unlocks.recipes, unlocks.machines);
    catalog_.schematics = unlocks.schematics;
    catalog_.belts = unlocks.belts;
    catalog_.pipes = unlocks.pipes;
    return catalog_;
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
    /// Extractors, by where they stand: their docs.json class says it.
    node_extractor,
    well_extractor,
    water_extractor,
    /// Unlocks and logistics (ROADMAP.md step 4).
    schematic,
    belt,
    pipe,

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
            .{ "FGBuildableResourceExtractor", .node_extractor },
            .{ "FGBuildableFrackingExtractor", .well_extractor },
            .{ "FGBuildableWaterPump", .water_extractor },
            .{ "FGSchematic", .schematic },
            .{ "FGBuildableConveyorBelt", .belt },
            .{ "FGBuildablePipeline", .pipe },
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

    /// The objects of a flattened array field (`readNested`), each as the
    /// run of fields it holds, in file order.
    fn objects(record: Record, field: []const u8) Objects {
        return .{ .fields = record.fields, .field = field };
    }

    const Objects = struct {
        fields: []const Field,
        field: []const u8,
        index: usize = 0,

        /// The next object's fields, named without the `field.` prefix.
        fn next(it: *Objects) ?Object {
            while (it.index < it.fields.len) : (it.index += 1) {
                if (isOpen(it.fields[it.index].key, it.field)) break;
            } else return null;
            const start = it.index + 1;
            it.index = start;
            while (it.index < it.fields.len and !isOpen(it.fields[it.index].key, it.field)) it.index += 1;
            return .{ .fields = it.fields[start..it.index], .field = it.field };
        }

        fn isOpen(name: []const u8, field: []const u8) bool {
            return name.len == field.len + 1 and std.mem.startsWith(u8, name, field) and name[field.len] == '[';
        }
    };

    const Object = struct {
        fields: []const Field,
        field: []const u8,

        fn get(object: Object, name: []const u8) ?[]const u8 {
            for (object.fields) |f| {
                if (f.key.len == object.field.len + 1 + name.len and
                    std.mem.startsWith(u8, f.key, object.field) and
                    f.key[object.field.len] == '.' and
                    std.mem.endsWith(u8, f.key, name)) return f.value;
            }
            return null;
        }
    };

    /// The field's value, or `error.MissingField` with `diagnostic` set.
    fn require(record: Record, field: []const u8, diagnostic: *Diagnostic) DecodeError![]const u8 {
        diagnostic.* = .{ .class = record.key(), .field = field };
        return record.get(field) orelse error.MissingField;
    }
};

const Groups = std.EnumArray(Group, []const Record);

fn readGroups(arena: Allocator, text: []const u8, diagnostic: *Diagnostic) DecodeError!Groups {
    var lists: std.EnumArray(Group, std.ArrayList(Record)) = .initFill(.empty);
    var reader: JsonReader = .init(arena, text);
    try reader.expect(.array_begin);
    while (try reader.nextObject()) {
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
                    try readClasses(&reader, lists.getPtr(known));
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

/// Reads an array of class objects. docs.json writes nearly every property
/// as a string; the few written as arrays of objects, such as a schematic's
/// `mUnlocks`, are flattened (`readNested`). Other values are skipped.
fn readClasses(r: *JsonReader, out: *std.ArrayList(Record)) DecodeError!void {
    try r.expect(.array_begin);
    while (try r.nextObject()) {
        var fields: std.ArrayList(Record.Field) = .empty;
        while (try r.objectKey()) |key| {
            switch (try r.peek()) {
                .string => try fields.append(r.arena, .{ .key = key, .value = try r.string() }),
                .array_begin => try readNested(r, key, &fields),
                else => try r.skip(),
            }
        }
        try out.append(r.arena, .{ .fields = try fields.toOwnedSlice(r.arena) });
    }
}

/// Flattens an array of objects such as
/// `"mUnlocks": [{"Class": "BP_UnlockRecipe_C", "mRecipes": "(...)"}]`:
/// each object opens with a field named `mUnlocks[`, then its string fields
/// follow as `mUnlocks.Class`, `mUnlocks.mRecipes`, so a reader can tell the
/// objects apart (`Record.objects`). Elements that are not objects, and
/// values in them that are not strings, are skipped.
fn readNested(r: *JsonReader, field: []const u8, fields: *std.ArrayList(Record.Field)) DecodeError!void {
    try r.expect(.array_begin);
    const open = try r.arena.print("{s}[", .{field});
    while (true) {
        switch (try r.peek()) {
            .array_end => {
                _ = try r.token();
                return;
            },
            .object_begin => {
                _ = try r.token();
                try fields.append(r.arena, .{ .key = open, .value = "" });
                while (try r.objectKey()) |inner| {
                    if (try r.peek() != .string) {
                        try r.skip();
                        continue;
                    }
                    try fields.append(r.arena, .{ .key = try r.arena.print("{s}.{s}", .{ field, inner }), .value = try r.string() });
                }
            },
            else => try r.skip(),
        }
    }
}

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

const indexOf = catalog.indexOfKey;

fn buildItems(arena: Allocator, groups: Groups, diagnostic: *Diagnostic) DecodeError![]const Item {
    var items: std.ArrayList(Item) = .empty;
    for ([_]Group{ .item, .resource }) |group| {
        for (groups.get(group)) |record| {
            const form = try parseForm(try record.require("mForm", diagnostic));
            try items.append(arena, .{
                .key = try record.require("ClassName", diagnostic),
                .name = try record.require("mDisplayName", diagnostic),
                .description = try normalizeNewlines(arena, try record.require("mDescription", diagnostic)),
                .form = form,
                .raw = group == .resource,
                .sink_points = if (record.get("mResourceSinkPoints")) |points|
                    std.fmt.parseInt(u32, points, 10) catch return error.InvalidValue
                else
                    null,
                .stack = try parseStack(form, record, diagnostic),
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

/// A solid's items to a stack, from `mStackSize`; null for a fluid or gas,
/// whose `SS_FLUID` counts no items.
fn parseStack(form: catalog.Form, record: Record, diagnostic: *Diagnostic) DecodeError!?u32 {
    if (form.isFluid()) return null;
    const text = try record.require("mStackSize", diagnostic);
    const sizes = [_]struct { []const u8, u32 }{ .{ "SS_ONE", 1 }, .{ "SS_SMALL", 50 }, .{ "SS_MEDIUM", 100 }, .{ "SS_BIG", 200 }, .{ "SS_HUGE", 500 } };
    for (sizes) |s| if (std.mem.eql(u8, text, s[0])) return s[1];
    diagnostic.* = .{ .class = record.key(), .field = "mStackSize", .detail = "not one of SS_ONE, SS_SMALL, SS_MEDIUM, SS_BIG, SS_HUGE" };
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
    const extractor_groups = [_]struct { Group, catalog.Site }{
        .{ .node_extractor, .node },
        .{ .well_extractor, .well },
        .{ .water_extractor, .water },
    };
    for (extractor_groups) |entry| {
        for (groups.get(entry[0])) |record| {
            try machines.append(arena, .{
                .key = try record.require("ClassName", diagnostic),
                .name = try record.require("mDisplayName", diagnostic),
                .description = try normalizeNewlines(arena, try record.require("mDescription", diagnostic)),
                .power = try parseRational(try record.require("mPowerConsumption", diagnostic)),
                .kind = .{ .extractor = try buildExtractor(arena, record, entry[1], items, diagnostic) },
            });
        }
    }
    if (machines.items.len > std.math.maxInt(catalog.MachineIndex)) return error.UnexpectedShape;
    try sortUnique(Machine, machines.items, diagnostic);
    return machines.items;
}

fn buildExtractor(
    arena: Allocator,
    record: Record,
    site: catalog.Site,
    items: []const Item,
    diagnostic: *Diagnostic,
) DecodeError!catalog.Extractor {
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
        .site = site,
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

/// Reads conveyor belts or pipelines. docs.json gives a belt's `mSpeed` as
/// twice the items it carries per minute (Mk.1's 120 is the game's 60, Mk.6's
/// 2400 its 1200), and a pipeline's `mFlowLimit` in cubic meters per second.
fn buildTransports(
    arena: Allocator,
    records: []const Record,
    comptime kind: enum { belt, pipe },
    diagnostic: *Diagnostic,
) DecodeError![]const catalog.Transport {
    var list: std.ArrayList(catalog.Transport) = .empty;
    for (records) |record| {
        const per_minute = switch (kind) {
            .belt => try checked((try parseRational(try record.require("mSpeed", diagnostic))).div(Rational.int(2))),
            .pipe => try checked((try parseRational(try record.require("mFlowLimit", diagnostic))).mul(Rational.int(60))),
        };
        if (!per_minute.isPositive()) return error.InvalidValue;
        try list.append(arena, .{
            .key = try record.require("ClassName", diagnostic),
            .name = try record.require("mDisplayName", diagnostic),
            .per_minute = per_minute,
        });
    }
    if (list.items.len > std.math.maxInt(u16)) return error.UnexpectedShape;
    try sortUnique(catalog.Transport, list.items, diagnostic);
    return list.items;
}

const Unlocks = struct {
    recipes: []const Recipe,
    machines: []const Machine,
    belts: []const catalog.Transport,
    pipes: []const catalog.Transport,
    schematics: []const catalog.Schematic,
};

/// A record with its key as a field, so the sorted-list helpers apply.
const Keyed = struct { key: []const u8, record: Record };

fn keyedSorted(arena: Allocator, records: []const Record, diagnostic: *Diagnostic) DecodeError![]Keyed {
    const keyed = try arena.alloc(Keyed, records.len);
    for (records, keyed) |record, *out| out.* = .{ .key = try record.require("ClassName", diagnostic), .record = record };
    try sortUnique(Keyed, keyed, diagnostic);
    return keyed;
}

/// Reads what each schematic unlocks (ROADMAP.md step 4). A schematic's
/// `mUnlocks` lists recipes: a production recipe is unlocked directly, and
/// a building (machine, belt, pipe) through its build recipe, the recipe
/// whose product is the building's descriptor (`Desc_X_C` for `Build_X_C`).
/// Kept are the schematics that unlock something fac knows, and, so every
/// reference resolves, those they depend on or are granted by.
fn linkUnlocks(
    arena: Allocator,
    groups: Groups,
    recipes: []const Recipe,
    machines: []const Machine,
    belts: []const catalog.Transport,
    pipes: []const catalog.Transport,
    diagnostic: *Diagnostic,
) DecodeError!Unlocks {
    const schematics = try keyedSorted(arena, groups.get(.schematic), diagnostic);
    const recipe_records = try keyedSorted(arena, groups.get(.recipe), diagnostic);
    if (schematics.len > std.math.maxInt(catalog.SchematicIndex)) return error.UnexpectedShape;

    // Unlocked-by lists, by the index of each schematic in `schematics`.
    const ListOf = std.ArrayList(catalog.SchematicIndex);
    const recipe_unlocks = try arena.alloc(ListOf, recipes.len);
    const machine_unlocks = try arena.alloc(ListOf, machines.len);
    const belt_unlocks = try arena.alloc(ListOf, belts.len);
    const pipe_unlocks = try arena.alloc(ListOf, pipes.len);
    const granted_by = try arena.alloc(ListOf, schematics.len);
    inline for (.{ recipe_unlocks, machine_unlocks, belt_unlocks, pipe_unlocks, granted_by }) |lists| {
        for (lists) |*list| list.* = .empty;
    }
    const keep = try arena.alloc(bool, schematics.len);
    @memset(keep, false);

    for (schematics, 0..) |schematic, index| {
        const self: catalog.SchematicIndex = @intCast(index);
        var objects = schematic.record.objects("mUnlocks");
        while (objects.next()) |object| {
            if (object.get("mRecipes")) |text| {
                for (try parseTexts(arena, text)) |path| {
                    const recipe_key = ue_text.className(path);
                    if (indexOf(Recipe, recipes, recipe_key)) |recipe| {
                        try recipe_unlocks[recipe].append(arena, self);
                        keep[index] = true;
                    }
                    const record = recipe_records[indexOf(Keyed, recipe_records, recipe_key) orelse continue].record;
                    const product = record.get("mProduct") orelse continue;
                    for (try productKeys(arena, product)) |descriptor| {
                        if (!std.mem.startsWith(u8, descriptor, "Desc_")) continue;
                        const building = try arena.print("Build_{s}", .{descriptor["Desc_".len..]});
                        inline for (.{ .{ Machine, machines, machine_unlocks }, .{ catalog.Transport, belts, belt_unlocks }, .{ catalog.Transport, pipes, pipe_unlocks } }) |set| {
                            if (indexOf(set[0], set[1], building)) |found| {
                                try set[2][found].append(arena, self);
                                keep[index] = true;
                            }
                        }
                    }
                }
            }
            if (object.get("mSchematics")) |text| {
                for (try parseTexts(arena, text)) |path| {
                    const child = indexOf(Keyed, schematics, ue_text.className(path)) orelse {
                        diagnostic.* = .{ .class = schematic.key, .field = "mUnlocks", .detail = ue_text.className(path) };
                        return error.UnknownReference;
                    };
                    try granted_by[child].append(arena, self);
                }
            }
        }
    }

    // Keep what the kept schematics depend on or are granted by, to a fixed
    // point, so every index the IR holds points at a schematic it holds.
    // Requirements are read only for kept schematics: docs.json has shop
    // items whose requirements name schematics it does not define (Gas
    // Filters needs a Schematic_6-4_C), and those never reach the IR.
    const requires = try arena.alloc(?[]const catalog.Schematic.Requirement, schematics.len);
    @memset(requires, null);
    var changed = true;
    while (changed) {
        changed = false;
        for (schematics, 0..) |schematic, index| {
            if (!keep[index]) continue;
            if (requires[index] == null) requires[index] = try readRequirements(arena, schematic, schematics, diagnostic);
            for (requires[index].?) |requirement| {
                for (requirement.schematics) |other| {
                    if (keep[other]) continue;
                    keep[other] = true;
                    changed = true;
                }
            }
            for (granted_by[index].items) |other| {
                if (keep[other]) continue;
                keep[other] = true;
                changed = true;
            }
        }
    }

    // Renumber: the kept schematics, still in key order.
    const new_index = try arena.alloc(catalog.SchematicIndex, schematics.len);
    var kept: std.ArrayList(catalog.Schematic) = .empty;
    for (schematics, 0..) |schematic, index| {
        if (!keep[index]) continue;
        new_index[index] = @intCast(kept.items.len);
        try kept.append(arena, .{
            .key = schematic.key,
            .name = try schematic.record.require("mDisplayName", diagnostic),
            .kind = try parseSchematicKind(try schematic.record.require("mType", diagnostic)),
            .tier = std.fmt.parseInt(u8, try schematic.record.require("mTechTier", diagnostic), 10) catch return error.InvalidValue,
        });
    }
    for (kept.items) |*out| {
        if (out.tier > 9) {
            diagnostic.* = .{ .class = out.key, .field = "mTechTier", .detail = "the tier is not 0 to 9" };
            return error.InvalidValue;
        }
    }
    for (schematics, 0..) |_, index| {
        if (!keep[index]) continue;
        const out = &kept.items[new_index[index]];
        out.granted_by = try renumber(arena, granted_by[index].items, new_index);
        const groups_out = try arena.alloc(catalog.Schematic.Requirement, requires[index].?.len);
        for (requires[index].?, groups_out) |requirement, *group| {
            group.* = .{ .all = requirement.all, .schematics = try renumber(arena, requirement.schematics, new_index) };
        }
        out.requires = groups_out;
    }

    const recipes_out = try arena.dupe(Recipe, recipes);
    for (recipes_out, recipe_unlocks) |*recipe, list| recipe.unlocked_by = try renumber(arena, list.items, new_index);
    const machines_out = try arena.dupe(Machine, machines);
    for (machines_out, machine_unlocks) |*machine, list| machine.unlocked_by = try renumber(arena, list.items, new_index);
    const belts_out = try arena.dupe(catalog.Transport, belts);
    for (belts_out, belt_unlocks) |*belt, list| belt.unlocked_by = try renumber(arena, list.items, new_index);
    const pipes_out = try arena.dupe(catalog.Transport, pipes);
    for (pipes_out, pipe_unlocks) |*pipe, list| pipe.unlocked_by = try renumber(arena, list.items, new_index);
    return .{ .recipes = recipes_out, .machines = machines_out, .belts = belts_out, .pipes = pipes_out, .schematics = kept.items };
}

/// The purchase dependencies of a schematic, by index in `schematics`.
/// Another kind of dependency, such as reaching a game phase, names no
/// schematic and is not kept.
fn readRequirements(
    arena: Allocator,
    schematic: Keyed,
    schematics: []const Keyed,
    diagnostic: *Diagnostic,
) DecodeError![]const catalog.Schematic.Requirement {
    var list: std.ArrayList(catalog.Schematic.Requirement) = .empty;
    var objects = schematic.record.objects("mSchematicDependencies");
    while (objects.next()) |object| {
        const text = object.get("mSchematics") orelse continue;
        diagnostic.* = .{ .class = schematic.key, .field = "mSchematicDependencies" };
        const all = try parseBool(object.get("mRequireAllSchematicsToBePurchased") orelse return error.MissingField);
        var members: std.ArrayList(catalog.SchematicIndex) = .empty;
        for (try parseTexts(arena, text)) |path| {
            const other = indexOf(Keyed, schematics, ue_text.className(path)) orelse {
                diagnostic.detail = ue_text.className(path);
                return error.UnknownReference;
            };
            try members.append(arena, other);
        }
        try list.append(arena, .{ .all = all, .schematics = members.items });
    }
    return list.items;
}

/// `old` mapped through `new_index`, sorted, each once.
fn renumber(arena: Allocator, old: []const catalog.SchematicIndex, new_index: []const catalog.SchematicIndex) Allocator.Error![]const catalog.SchematicIndex {
    var out: std.ArrayList(catalog.SchematicIndex) = .empty;
    for (old) |index| try out.append(arena, new_index[index]);
    std.mem.sort(catalog.SchematicIndex, out.items, {}, std.sort.asc(catalog.SchematicIndex));
    var len: usize = 0;
    for (out.items) |index| {
        if (len > 0 and out.items[len - 1] == index) continue;
        out.items[len] = index;
        len += 1;
    }
    return out.items[0..len];
}

/// The item class names a recipe's `mProduct` lists, whatever they are.
fn productKeys(arena: Allocator, text: []const u8) DecodeError![]const []const u8 {
    const node = ue_text.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidValue,
    };
    const entries = switch (node) {
        .text => return &.{},
        .tuple => |entries| entries,
    };
    var keys: std.ArrayList([]const u8) = .empty;
    for (entries) |entry| {
        if (entry.value != .tuple) continue;
        for (entry.value.tuple) |part| {
            const name = part.key orelse continue;
            if (part.value == .text and std.mem.eql(u8, name, "ItemClass")) try keys.append(arena, ue_text.className(part.value.text));
        }
    }
    return keys.items;
}

fn parseSchematicKind(text: []const u8) DecodeError!catalog.SchematicKind {
    const table = [_]struct { []const u8, catalog.SchematicKind }{
        .{ "EST_Tutorial", .hub },
        .{ "EST_Milestone", .milestone },
        .{ "EST_MAM", .mam },
        .{ "EST_Alternate", .alternate },
        .{ "EST_ResourceSink", .shop },
        .{ "EST_Custom", .custom },
        .{ "EST_Customization", .customization },
        .{ "EST_HardDrive", .hard_drive },
    };
    for (table) |entry| if (std.mem.eql(u8, entry[0], text)) return entry[1];
    return error.InvalidValue;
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
    \\  {"ClassName":"Desc_OreIron_C","mDisplayName":"Iron Ore","mDescription":"Ore.","mForm":"RF_SOLID","mStackSize":"SS_MEDIUM","mResourceSinkPoints":"1"},
    \\  {"ClassName":"Desc_Water_C","mDisplayName":"Water","mDescription":"Wet.","mForm":"RF_LIQUID","mStackSize":"SS_FLUID","mResourceSinkPoints":"0"}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGBuildableWall'","Classes":[{"ClassName":"Skipped","mSomething":["not","read"]}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGItemDescriptor'","Classes":[
    \\  {"ClassName":"Desc_IronIngot_C","mDisplayName":"Iron Ingot","mDescription":"Line one.\r\nLine \"two\".","mForm":"RF_SOLID","mStackSize":"SS_BIG","mResourceSinkPoints":"2","mExtra":7}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGBuildableManufacturer'","Classes":[
    \\  {"ClassName":"Build_SmelterMk1_C","mDisplayName":"Smelter","mDescription":"Hot.","mPowerConsumption":"4.000000"}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGBuildableResourceExtractor'","Classes":[
    \\  {"ClassName":"Build_MinerMk1_C","mDisplayName":"Miner Mk.1","mDescription":"Digs.","mPowerConsumption":"5.000000","mExtractCycleTime":"1.000000","mItemsPerCycle":"1","mAllowedResourceForms":"(RF_SOLID)","mOnlyAllowCertainResources":"False","mAllowedResources":""}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGBuildableWaterPump'","Classes":[
    \\  {"ClassName":"Build_WaterPump_C","mDisplayName":"Water Extractor","mDescription":"Pumps.","mPowerConsumption":"20.000000","mExtractCycleTime":"1.000000","mItemsPerCycle":"2000","mAllowedResourceForms":"(RF_LIQUID)","mOnlyAllowCertainResources":"True","mAllowedResources":"(\"/Script/Engine.BlueprintGeneratedClass'/Game/W/Desc_Water.Desc_Water_C'\")"}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGRecipe'","Classes":[
    \\  {"ClassName":"Recipe_IngotIron_C","mDisplayName":"Iron Ingot","mIngredients":"((ItemClass=\"/Script/Engine.BlueprintGeneratedClass'/Game/O/Desc_OreIron.Desc_OreIron_C'\",Amount=1))","mProduct":"((ItemClass=\"/Script/Engine.BlueprintGeneratedClass'/Game/I/Desc_IronIngot.Desc_IronIngot_C'\",Amount=1))","mManufactoringDuration":"2.000000","mProducedIn":"(\"/Game/S/Build_SmelterMk1.Build_SmelterMk1_C\",\"/Game/W/BP_WorkBenchComponent.BP_WorkBenchComponent_C\")","mVariablePowerConsumptionConstant":"0.000000","mVariablePowerConsumptionFactor":"1.000000"},
    \\  {"ClassName":"Recipe_Wall_C","mDisplayName":"Wall","mIngredients":"","mProduct":"((ItemClass=\"/Game/Desc_Nope.Desc_Nope_C'\",Amount=1))","mManufactoringDuration":"1.000000","mProducedIn":"(\"/Game/BuildGun/BP_BuildGun.BP_BuildGun_C\")"},
    \\  {"ClassName":"Recipe_SmelterBasicMk1_C","mDisplayName":"Smelter","mIngredients":"","mProduct":"((ItemClass=\"/Game/B/Desc_SmelterMk1.Desc_SmelterMk1_C'\",Amount=1))","mManufactoringDuration":"1.000000","mProducedIn":"(\"/Game/BuildGun/BP_BuildGun.BP_BuildGun_C\")"},
    \\  {"ClassName":"Recipe_ConveyorBeltMk1_C","mDisplayName":"Conveyor Belt Mk.1","mIngredients":"","mProduct":"((ItemClass=\"/Game/B/Desc_ConveyorBeltMk1.Desc_ConveyorBeltMk1_C'\",Amount=1))","mManufactoringDuration":"1.000000","mProducedIn":"(\"/Game/BuildGun/BP_BuildGun.BP_BuildGun_C\")"}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGBuildableConveyorBelt'","Classes":[
    \\  {"ClassName":"Build_ConveyorBeltMk1_C","mDisplayName":"Conveyor Belt Mk.1","mSpeed":"120.000000"}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGBuildablePipeline'","Classes":[
    \\  {"ClassName":"Build_Pipeline_C","mDisplayName":"Pipeline Mk.1","mFlowLimit":"5.000000"}]},
    \\{"NativeClass":"/Script/CoreUObject.Class'/Script/FactoryGame.FGSchematic'","Classes":[
    \\  {"ClassName":"Schematic_1-1_C","mDisplayName":"Base Building","mType":"EST_Milestone","mTechTier":"1","mUnlocks":[{"Class":"BP_UnlockRecipe_C","mRecipes":"(\"/Game/R/Recipe_IngotIron.Recipe_IngotIron_C'\",\"/Game/R/Recipe_SmelterMk1.Recipe_SmelterBasicMk1_C'\")"},{"Class":"BP_UnlockSchematic_C","mSchematics":"(\"/Game/S/Schematic_1-1-1.Schematic_1-1-1_C'\")"},{"Class":"BP_UnlockInfoOnly_C","mDeep":{"not":"read"}}],"mSchematicDependencies":[]},
    \\  {"ClassName":"Schematic_1-1-1_C","mDisplayName":"Base Building 2","mType":"EST_Custom","mTechTier":"1","mUnlocks":[{"Class":"BP_UnlockRecipe_C","mRecipes":"(\"/Game/R/Recipe_ConveyorBeltMk1.Recipe_ConveyorBeltMk1_C'\")"}],"mSchematicDependencies":[{"Class":"BP_SchematicPurchasedDependency_C","mSchematics":"(\"/Game/S/Research_X.Research_X_C'\")","mRequireAllSchematicsToBePurchased":"False"},{"Class":"BP_GamePhaseReachedDependency_C","mGamePhase":"EGP_EarlyGame"}]},
    \\  {"ClassName":"Research_X_C","mDisplayName":"Some Research","mType":"EST_MAM","mTechTier":"3","mUnlocks":[],"mSchematicDependencies":[]},
    \\  {"ClassName":"ResourceSink_Gone_C","mDisplayName":"Shop Item","mType":"EST_ResourceSink","mTechTier":"1","mUnlocks":[{"Class":"BP_UnlockGiveItem_C"}],"mSchematicDependencies":[{"Class":"BP_SchematicPurchasedDependency_C","mSchematics":"(\"/Game/S/Schematic_Gone.Schematic_Gone_C'\")","mRequireAllSchematicsToBePurchased":"True"}]},
    \\  {"ClassName":"Schematic_Cosmetic_C","mDisplayName":"Cosmetic","mType":"EST_Customization","mTechTier":"0","mUnlocks":[],"mSchematicDependencies":[]}]}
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
    try testing.expectEqual(@as(?u32, 200), c.items[0].stack);
    try testing.expectEqual(@as(?u32, 100), c.items[1].stack);
    try testing.expectEqual(@as(?u32, null), c.items[2].stack);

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

    // A kept schematic must resolve every schematic it names.
    const dangling = try std.mem.replaceOwned(u8, a, minimal_docs, "Research_X.Research_X_C'", "Research_Y.Research_Y_C'");
    try testing.expectError(error.UnknownReference, decode(a, dangling, &diagnostic));
    try testing.expectEqualStrings("Schematic_1-1-1_C", diagnostic.class);
    try testing.expectEqualStrings("Research_Y_C", diagnostic.detail);
    const bad_kind = try std.mem.replaceOwned(u8, a, minimal_docs, "\"EST_Milestone\"", "\"EST_Bogus\"");
    try testing.expectError(error.InvalidValue, decode(a, bad_kind, &diagnostic));
    try testing.expectEqualStrings("mType", diagnostic.field);
    const bad_tier = try std.mem.replaceOwned(u8, a, minimal_docs, "\"mTechTier\":\"3\"", "\"mTechTier\":\"12\"");
    try testing.expectError(error.InvalidValue, decode(a, bad_tier, &diagnostic));
    try testing.expectEqualStrings("Research_X_C", diagnostic.class);
    const bad_stack = try std.mem.replaceOwned(u8, a, minimal_docs, "\"SS_BIG\"", "\"SS_GIANT\"");
    try testing.expectError(error.InvalidValue, decode(a, bad_stack, &diagnostic));
    try testing.expectEqualStrings("Desc_IronIngot_C", diagnostic.class);
    try testing.expectEqualStrings("mStackSize", diagnostic.field);
    const no_stack = try std.mem.replaceOwned(u8, a, minimal_docs, "\"mStackSize\":\"SS_BIG\",", "");
    try testing.expectError(error.MissingField, decode(a, no_stack, &diagnostic));
}

test "links schematics to the recipes, machines, and belts they unlock" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeForTest(arena.allocator(), minimal_docs);

    // Kept: what unlocks something fac knows, and what those depend on or
    // are granted by. Not kept: the cosmetic, and the shop item, whose
    // requirement names a schematic docs.json lacks.
    try testing.expectEqual(@as(usize, 3), c.schematics.len);
    const research = c.schematics[0];
    const background = c.schematics[1];
    const milestone = c.schematics[2];
    try testing.expectEqualStrings("Research_X_C", research.key);
    try testing.expectEqualStrings("Schematic_1-1-1_C", background.key);
    try testing.expectEqualStrings("Schematic_1-1_C", milestone.key);
    try testing.expect(milestone.kind == .milestone and milestone.tier == 1);
    try testing.expect(research.kind == .mam and research.tier == 3);

    // The background schematic is granted by the milestone and needs any
    // one of its group; the game-phase dependency names no schematic.
    try testing.expect(background.kind == .custom);
    try testing.expectEqualSlices(catalog.SchematicIndex, &.{2}, background.granted_by);
    try testing.expectEqual(@as(usize, 1), background.requires.len);
    try testing.expect(!background.requires[0].all);
    try testing.expectEqualSlices(catalog.SchematicIndex, &.{0}, background.requires[0].schematics);
    try testing.expectEqual(@as(usize, 0), milestone.requires.len);

    // The milestone unlocks the ingot recipe and, through its build recipe,
    // the smelter; the background schematic unlocks the belt. Nothing
    // unlocks the miner or the pipe here.
    try testing.expectEqualSlices(catalog.SchematicIndex, &.{2}, c.recipes[0].unlocked_by);
    try testing.expectEqualStrings("Build_SmelterMk1_C", c.machines[1].key);
    try testing.expectEqualSlices(catalog.SchematicIndex, &.{2}, c.machines[1].unlocked_by);
    try testing.expectEqual(@as(usize, 0), c.machines[0].unlocked_by.len);
    try testing.expectEqual(@as(usize, 1), c.belts.len);
    try testing.expectEqual(Rational.int(60), c.belts[0].per_minute);
    try testing.expectEqualSlices(catalog.SchematicIndex, &.{1}, c.belts[0].unlocked_by);
    try testing.expectEqual(Rational.int(300), c.pipes[0].per_minute);
    try testing.expectEqual(@as(usize, 0), c.pipes[0].unlocked_by.len);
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
