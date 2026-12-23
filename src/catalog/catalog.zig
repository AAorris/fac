//! The typed model fac reasons about: items, recipes, and machines, with
//! every quantity exact. The catalog never parses bytes (ROADMAP.md Q4.1);
//! `src/docs/` builds it.

const std = @import("std");
pub const build = @import("build.zig");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;

pub const ItemIndex = u16;
pub const RecipeIndex = u16;
pub const MachineIndex = u16;
pub const SchematicIndex = u16;

/// The map's resource nodes and wells: what the world holds, where the
/// catalog holds what the game defines.
pub const Map = @import("map.zig").Map;
pub const Node = @import("map.zig").Node;
pub const PurityCounts = @import("map.zig").PurityCounts;
pub const WellIndex = @import("map.zig").WellIndex;
pub const Position = @import("map.zig").Position;

pub const Form = enum {
    solid,
    liquid,
    gas,

    pub fn isFluid(form: Form) bool {
        return form != .solid;
    }

    /// The unit amounts of this form are counted in. Fluids are in cubic
    /// meters, which docs.json stores as thousandths.
    pub fn unit(form: Form) []const u8 {
        return if (form.isFluid()) "m3" else "items";
    }
};

pub const Item = struct {
    /// The docs.json class name, such as `Desc_IronPlate_C`. Unique.
    key: []const u8,
    name: []const u8,
    description: []const u8,
    form: Form,
    /// Extracted from the world rather than made by a recipe.
    raw: bool,
    /// Points the AWESOME Sink gives for one, or null when docs.json lists
    /// none.
    sink_points: ?u32,
    /// Items to a stack (docs.json's `mStackSize`): a freight car holds 32
    /// stacks and a freight platform 48, of one item each. Null for
    /// fluids and gases, which fill a car by volume.
    stack: ?u32 = null,
};

/// An amount of one item per machine cycle, in the item's unit.
pub const Amount = struct {
    item: ItemIndex,
    amount: Rational,
};

/// The power a variable-power machine draws while running a recipe, in MW.
/// It sweeps from `min` to `max` over each cycle.
pub const PowerRange = struct {
    min: Rational,
    max: Rational,

    pub fn average(range: PowerRange) Rational.Error!Rational {
        return (try range.min.add(range.max)).div(Rational.int(2));
    }
};

pub const Recipe = struct {
    /// The docs.json class name, such as `Recipe_IronPlate_C`. Unique.
    key: []const u8,
    name: []const u8,
    machine: MachineIndex,
    /// Seconds per cycle at 100% clock speed. Always positive.
    duration: Rational,
    inputs: []const Amount,
    /// Never empty.
    outputs: []const Amount,
    alternate: bool,
    /// Set when the machine's power depends on the recipe.
    power: ?PowerRange,
    /// The schematics whose purchase unlocks this recipe, any one of them,
    /// in key order (ROADMAP.md step 4).
    unlocked_by: []const SchematicIndex = &.{},

    /// The rate of an amount from this recipe, per minute at 100% clock.
    pub fn perMinute(recipe: Recipe, amount: Rational) Rational.Error!Rational {
        return (try amount.mul(Rational.int(60))).div(recipe.duration);
    }
};

/// Where an extractor stands, which decides what limits it.
pub const Site = enum {
    /// On a resource node (miners, oil extractors).
    node,
    /// On a resource well satellite (resource well extractors).
    well,
    /// On any deep water, so no node limits it.
    water,
};

/// How rich a resource node is. Every extractor on a node runs at its
/// purity's multiple of its base rate.
pub const Purity = enum {
    impure,
    normal,
    pure,

    /// The game's fixed multipliers. docs.json does not hold them, so fac
    /// owns them here, in one place.
    pub fn multiplier(purity: Purity) Rational {
        return switch (purity) {
            .impure => .{ .num = 1, .den = 2 },
            .normal => .one,
            .pure => .int(2),
        };
    }
};

/// What one line of conveyor belt or pipeline carries per minute, by Mk,
/// Mk 1 first: belts in items (Mk 1 to 6), pipes in cubic meters (Mk 1
/// and 2), as in Satisfactory 1.0. The IR holds the game's own rates
/// (`Dataset.belts`, `Dataset.pipes`, ROADMAP.md step 4), and
/// `src/dataset_test.zig` fails when these differ from them. The planner
/// reads these constants until it takes the dataset's.
pub const belt_per_minute = [_]i64{ 60, 120, 270, 480, 780, 1200 };
pub const pipe_per_minute = [_]i64{ 300, 600 };

/// The box a building takes, in whole centimeters: the official wiki's
/// size (or satisfactory-calculator.com's, where the wiki shows none), used
/// as its clearance box. Width and length lie across the floor, in the
/// order the wiki gives them, which says nothing of which is longer or
/// which side holds the ports; height is up, along Unreal's z.
pub const Size = struct {
    width_cm: u32,
    length_cm: u32,
    height_cm: u32,
};

/// The size of the machine whose docs.json class name is `key`.
pub const MachineSize = struct {
    key: []const u8,
    size: Size,
};

/// Each machine's size, sorted by key. docs.json holds no building sizes,
/// so fac owns them here, in one place, as it owns `belt_per_minute`. Each
/// row is the infobox of the building's page on the official wiki
/// (satisfactory.wiki.gg, read 2026-12-11): width x length x height as
/// the wiki gives them. Where the wiki's page shows no size, the row names
/// the source it took instead. Its ports are in `build.machine_ports`: in
/// at one end of its length, out at the other.
pub const machine_sizes = [_]MachineSize{
    // https://satisfactory.wiki.gg/wiki/Assembler
    .{ .key = "Build_AssemblerMk1_C", .size = .{ .width_cm = 900, .length_cm = 1600, .height_cm = 1100 } },
    // https://satisfactory.wiki.gg/wiki/Blender
    .{ .key = "Build_Blender_C", .size = .{ .width_cm = 1800, .length_cm = 1600, .height_cm = 1500 } },
    // https://satisfactory.wiki.gg/wiki/Constructor (satisfactory-calculator.com says 8 m tall)
    .{ .key = "Build_ConstructorMk1_C", .size = .{ .width_cm = 800, .length_cm = 1000, .height_cm = 850 } },
    // The wiki's page shows no size: satisfactory-calculator.com, Build_Converter_C
    .{ .key = "Build_Converter_C", .size = .{ .width_cm = 1600, .length_cm = 1600, .height_cm = 1600 } },
    // https://satisfactory.wiki.gg/wiki/Foundry
    .{ .key = "Build_FoundryMk1_C", .size = .{ .width_cm = 1000, .length_cm = 1000, .height_cm = 900 } },
    // https://satisfactory.wiki.gg/wiki/Resource_Well_Extractor, the extractor
    // alone; its pressurizer is another building (satisfactory-calculator.com
    // says 5 x 5 m)
    .{ .key = "Build_FrackingExtractor_C", .size = .{ .width_cm = 400, .length_cm = 400, .height_cm = 500 } },
    // https://satisfactory.wiki.gg/wiki/Particle_Accelerator
    .{ .key = "Build_HadronCollider_C", .size = .{ .width_cm = 2400, .length_cm = 3800, .height_cm = 3200 } },
    // https://satisfactory.wiki.gg/wiki/Manufacturer
    .{ .key = "Build_ManufacturerMk1_C", .size = .{ .width_cm = 1800, .length_cm = 2000, .height_cm = 1200 } },
    // https://satisfactory.wiki.gg/wiki/Miner, the same for every Mk
    .{ .key = "Build_MinerMk1_C", .size = .{ .width_cm = 600, .length_cm = 1400, .height_cm = 1800 } },
    .{ .key = "Build_MinerMk2_C", .size = .{ .width_cm = 600, .length_cm = 1400, .height_cm = 1800 } },
    .{ .key = "Build_MinerMk3_C", .size = .{ .width_cm = 600, .length_cm = 1400, .height_cm = 1800 } },
    // https://satisfactory.wiki.gg/wiki/Oil_Extractor
    .{ .key = "Build_OilPump_C", .size = .{ .width_cm = 800, .length_cm = 1400, .height_cm = 2000 } },
    // https://satisfactory.wiki.gg/wiki/Refinery
    .{ .key = "Build_OilRefinery_C", .size = .{ .width_cm = 1000, .length_cm = 2200, .height_cm = 3000 } },
    // The wiki's page shows no size: satisfactory-calculator.com, Build_Packager_C
    .{ .key = "Build_Packager_C", .size = .{ .width_cm = 800, .length_cm = 800, .height_cm = 1200 } },
    // The wiki's page shows no size: satisfactory-calculator.com, Build_QuantumEncoder_C
    .{ .key = "Build_QuantumEncoder_C", .size = .{ .width_cm = 2200, .length_cm = 4800, .height_cm = 800 } },
    // https://satisfactory.wiki.gg/wiki/Smelter
    .{ .key = "Build_SmelterMk1_C", .size = .{ .width_cm = 500, .length_cm = 1000, .height_cm = 850 } },
    // https://satisfactory.wiki.gg/wiki/Water_Extractor (satisfactory-calculator.com says 20 m long)
    .{ .key = "Build_WaterPump_C", .size = .{ .width_cm = 2000, .length_cm = 1950, .height_cm = 2600 } },
};

/// The size of the machine whose docs.json class name is `key`, or null
/// when fac has none.
pub fn sizeOf(key: []const u8) ?Size {
    const index = indexOfKey(MachineSize, &machine_sizes, key) orelse return null;
    return machine_sizes[index].size;
}

/// Where the game unlocks a machine: a milestone in a tier of the HUB.
pub const Unlock = struct {
    /// The milestone tier, 0 to 9.
    tier: u8,
    /// The milestone in that tier, as the game names it.
    milestone: []const u8,
};

/// The milestone that unlocks each machine, by key, as in Satisfactory
/// 1.0. Every machine fac knows is unlocked by a milestone, none by MAM
/// research or anything else, so a row holds only the tier and its
/// milestone. fac owns this table, read from the official wiki
/// (satisfactory.wiki.gg, 2026-12-11); each row cites the wiki page it was
/// read from. The IR now holds the game's own unlocks (`Machine.unlocked_by`,
/// ROADMAP.md step 4), and `src/dataset_test.zig` fails when a row differs
/// from them, or when a machine in the IR has no row, or a row no machine.
/// The planner reads this table until it takes the IR's.
pub const machine_unlocks = [_]struct { key: []const u8, unlock: Unlock }{
    // wiki/Assembler: "Tier 2 - Part Assembly".
    .{ .key = "Build_AssemblerMk1_C", .unlock = .{ .tier = 2, .milestone = "Part Assembly" } },
    // wiki/Blender: "Tier 7 - Control System Development".
    .{ .key = "Build_Blender_C", .unlock = .{ .tier = 7, .milestone = "Control System Development" } },
    // wiki/Constructor: "Tier 0 - HUB Upgrade 3".
    .{ .key = "Build_ConstructorMk1_C", .unlock = .{ .tier = 0, .milestone = "HUB Upgrade 3" } },
    // wiki/Patch_1.0 lists the Converter under Tier 9; wiki/Converter
    // gives its recipes "Tier 9 - Matter Conversion".
    .{ .key = "Build_Converter_C", .unlock = .{ .tier = 9, .milestone = "Matter Conversion" } },
    // wiki/Foundry: "Tier 3 - Basic Steel Production".
    .{ .key = "Build_FoundryMk1_C", .unlock = .{ .tier = 3, .milestone = "Basic Steel Production" } },
    // wiki/Resource_Well_Extractor: "Tier 8 - Advanced Aluminum Production".
    .{ .key = "Build_FrackingExtractor_C", .unlock = .{ .tier = 8, .milestone = "Advanced Aluminum Production" } },
    // wiki/Particle_Accelerator: "Tier 8 - Particle Enrichment".
    .{ .key = "Build_HadronCollider_C", .unlock = .{ .tier = 8, .milestone = "Particle Enrichment" } },
    // wiki/Manufacturer: "Tier 6 - Industrial Manufacturing".
    .{ .key = "Build_ManufacturerMk1_C", .unlock = .{ .tier = 6, .milestone = "Industrial Manufacturing" } },
    // wiki/Miner: Mk.1 "Tier 0 - HUB Upgrade 5".
    .{ .key = "Build_MinerMk1_C", .unlock = .{ .tier = 0, .milestone = "HUB Upgrade 5" } },
    // wiki/Miner: Mk.2 "Tier 4 - Advanced Steel Production".
    .{ .key = "Build_MinerMk2_C", .unlock = .{ .tier = 4, .milestone = "Advanced Steel Production" } },
    // wiki/Miner: Mk.3 "Tier 8 - Leading-Edge Production".
    .{ .key = "Build_MinerMk3_C", .unlock = .{ .tier = 8, .milestone = "Leading-Edge Production" } },
    // wiki/Oil_Extractor: "Tier 5 - Oil Processing".
    .{ .key = "Build_OilPump_C", .unlock = .{ .tier = 5, .milestone = "Oil Processing" } },
    // wiki/Refinery: "Tier 5 - Oil Processing".
    .{ .key = "Build_OilRefinery_C", .unlock = .{ .tier = 5, .milestone = "Oil Processing" } },
    // wiki/Milestones, Tier 5: "Fluid Packaging" unlocks the Packager.
    .{ .key = "Build_Packager_C", .unlock = .{ .tier = 5, .milestone = "Fluid Packaging" } },
    // wiki/Patch_1.0 lists the Quantum Encoder under Tier 9;
    // wiki/Quantum_Encoder gives its recipes "Tier 9 - Quantum Encoding".
    .{ .key = "Build_QuantumEncoder_C", .unlock = .{ .tier = 9, .milestone = "Quantum Encoding" } },
    // wiki/Smelter: "Tier 0 - HUB Upgrade 2".
    .{ .key = "Build_SmelterMk1_C", .unlock = .{ .tier = 0, .milestone = "HUB Upgrade 2" } },
    // wiki/Water_Extractor: "Tier 3 - Coal Power".
    .{ .key = "Build_WaterPump_C", .unlock = .{ .tier = 3, .milestone = "Coal Power" } },
};

/// The milestone that unlocks the machine with `key`, or null when
/// `machine_unlocks` has no row for it.
pub fn unlockOf(key: []const u8) ?Unlock {
    for (machine_unlocks) |row| if (std.mem.eql(u8, row.key, key)) return row.unlock;
    return null;
}

pub const Extractor = struct {
    site: Site,
    /// Seconds per cycle at 100% clock speed. Always positive.
    cycle: Rational,
    /// The amount extracted per cycle from a normal-purity node, in the
    /// resource's unit.
    per_cycle: Rational,
    /// The raw items this extractor can extract, by index.
    resources: []const ItemIndex,

    pub fn perMinute(extractor: Extractor) Rational.Error!Rational {
        return (try extractor.per_cycle.mul(Rational.int(60))).div(extractor.cycle);
    }
};

pub const Machine = struct {
    /// The docs.json class name, such as `Build_ConstructorMk1_C`. Unique.
    key: []const u8,
    name: []const u8,
    description: []const u8,
    /// MW drawn at 100% clock speed. Zero for variable-power machines,
    /// whose recipes carry their power.
    power: Rational,
    kind: Kind,
    /// The schematics whose purchase unlocks building this machine, any one
    /// of them, in key order: those that unlock its build recipe.
    unlocked_by: []const SchematicIndex = &.{},

    pub const Kind = union(enum) {
        manufacturer: struct { variable_power: bool },
        extractor: Extractor,
    };
};

/// What kind of purchase a schematic is, as docs.json's `mType` says.
pub const SchematicKind = enum {
    /// A HUB upgrade, the tutorial: tier 0.
    hub,
    /// A milestone in the HUB, at its tier.
    milestone,
    /// MAM research. Its tier says where it sits in the tree, not a
    /// milestone tier the player needs.
    mam,
    /// An alternate recipe, from a hard drive.
    alternate,
    /// A purchase in the AWESOME Shop.
    shop,
    /// Granted by another purchase or by the game itself, never bought:
    /// "Starting Blueprints", or "Oil Processing 2", which the game grants
    /// with the Oil Processing milestone. docs.json does not say which
    /// purchase grants most of these (ROADMAP.md, Known gaps).
    custom,
    customization,
    hard_drive,
};

/// One way to unlock recipes and buildings: a milestone, a research, a
/// hard drive, a shop item.
pub const Schematic = struct {
    /// The docs.json class name, such as `Schematic_2-1_C`. Unique.
    key: []const u8,
    name: []const u8,
    kind: SchematicKind,
    /// docs.json's tech tier, 0 to 9. For a hub upgrade or milestone it is
    /// the tier the player reaches to buy it.
    tier: u8,
    /// Schematics bought before this one can be: every group must hold.
    requires: []const Requirement = &.{},
    /// The schematics whose purchase grants this one, any one of them.
    granted_by: []const SchematicIndex = &.{},

    pub const Requirement = struct {
        /// All of `schematics` must be bought, or else any one of them.
        all: bool,
        schematics: []const SchematicIndex,
    };
};

/// One tier of conveyor belt or pipeline: what one line carries.
pub const Transport = struct {
    /// The docs.json class name, such as `Build_ConveyorBeltMk1_C`. Unique.
    key: []const u8,
    name: []const u8,
    /// Items per minute for a belt, cubic meters for a pipe.
    per_minute: Rational,
    /// The schematics whose purchase unlocks building it, any one of them.
    unlocked_by: []const SchematicIndex = &.{},
};

/// Everything fac knows from outside data: what the game defines and what
/// the map holds. `fac-ir` writes it as ZON (`src/data/fac.zon`), and fac
/// imports that file at compile time, so no outside bytes are read at run
/// time. Lists are sorted by key, and indexes point into them.
pub const Dataset = struct {
    items: []const Item,
    recipes: []const Recipe,
    machines: []const Machine,
    map: Map,
    /// The schematics that unlock something fac knows, and those they
    /// depend on.
    schematics: []const Schematic = &.{},
    /// Conveyor belts and pipelines, each sorted by key.
    belts: []const Transport = &.{},
    pipes: []const Transport = &.{},
};

/// The rates of the belts or pipes a player unlocks through the HUB (hub
/// upgrades and milestones), slowest first, each rate once: the Mk tiers
/// fac counts. A variant bought only in the AWESOME Shop, such as Clean
/// Pipeline Mk.1, carries a rate a HUB tier already has, so it adds no
/// tier. Writes into `out` and returns the part used, or null when `out`
/// has no room for every rate.
pub fn progressionRates(transports: []const Transport, schematics: []const Schematic, out: []Rational) ?[]const Rational {
    var len: usize = 0;
    for (transports) |transport| {
        const progression = for (transport.unlocked_by) |index| {
            switch (schematics[index].kind) {
                .hub, .milestone => break true,
                else => {},
            }
        } else false;
        if (!progression) continue;
        const known = for (out[0..len]) |rate| {
            if (rate.eql(transport.per_minute)) break true;
        } else false;
        if (known) continue;
        if (len == out.len) return null;
        out[len] = transport.per_minute;
        len += 1;
    }
    std.mem.sort(Rational, out[0..len], {}, struct {
        fn less(_: void, a: Rational, b: Rational) bool {
            return a.order(b) == .lt;
        }
    }.less);
    return out[0..len];
}

pub const Catalog = struct {
    /// Each list is sorted by key, and every index in the catalog points into
    /// these lists.
    items: []const Item,
    recipes: []const Recipe,
    machines: []const Machine,
    /// For each item, the recipes that output it, in key order.
    producers: []const []const RecipeIndex,
    /// For each item, the recipes that take it as input, in key order.
    consumers: []const []const RecipeIndex,
    /// For each machine, the milestone that unlocks it (`unlockOf`), or
    /// null when fac does not know it.
    unlocks: []const ?Unlock,
    /// Unlocks and logistics (ROADMAP.md step 4), as in `Dataset`. Every
    /// index in a recipe's `unlocked_by` points into `schematics`, so a
    /// catalog that resolves defaults sets it (`resolve.standard`).
    schematics: []const Schematic = &.{},
    belts: []const Transport = &.{},
    pipes: []const Transport = &.{},

    /// Builds the producer and consumer indexes. The lists must already be
    /// sorted by key and their indexes valid. Everything is allocated with
    /// `arena`; the catalog borrows the lists.
    pub fn init(
        arena: Allocator,
        items: []const Item,
        recipes: []const Recipe,
        machines: []const Machine,
    ) Allocator.Error!Catalog {
        return .{
            .items = items,
            .recipes = recipes,
            .machines = machines,
            .producers = try indexBy(arena, items.len, recipes, .outputs),
            .consumers = try indexBy(arena, items.len, recipes, .inputs),
            .unlocks = unlocks: {
                const unlocks = try arena.alloc(?Unlock, machines.len);
                for (machines, unlocks) |machine, *unlock| unlock.* = unlockOf(machine.key);
                break :unlocks unlocks;
            },
        };
    }

    fn indexBy(
        arena: Allocator,
        item_count: usize,
        recipes: []const Recipe,
        comptime side: enum { inputs, outputs },
    ) Allocator.Error![]const []const RecipeIndex {
        const lists = try arena.alloc(std.ArrayList(RecipeIndex), item_count);
        for (lists) |*list| list.* = .empty;
        for (recipes, 0..) |recipe, recipe_index| {
            const amounts = if (side == .inputs) recipe.inputs else recipe.outputs;
            for (amounts) |amount| {
                const list = &lists[amount.item];
                // A recipe that lists one item twice is indexed once.
                if (list.last()) |last| if (last == recipe_index) continue;
                try list.append(arena, @intCast(recipe_index));
            }
        }
        const result = try arena.alloc([]const RecipeIndex, item_count);
        for (lists, result) |*list, *slot| slot.* = try list.toOwnedSlice(arena);
        return result;
    }

    pub fn findItem(catalog: Catalog, arena: Allocator, query: []const u8) Allocator.Error!Match {
        return find(Item, catalog.items, arena, query);
    }

    pub fn findRecipe(catalog: Catalog, arena: Allocator, query: []const u8) Allocator.Error!Match {
        return find(Recipe, catalog.recipes, arena, query);
    }

    pub fn findMachine(catalog: Catalog, arena: Allocator, query: []const u8) Allocator.Error!Match {
        return find(Machine, catalog.machines, arena, query);
    }
};

/// The index of exactly `key` in `list`, which must be sorted by key, as
/// every catalog list is. For loose lookup by name, use `find`.
pub fn indexOfKey(comptime T: type, list: []const T, key: []const u8) ?u16 {
    const Compare = struct {
        fn compare(wanted: []const u8, entry: T) std.math.Order {
            return std.mem.order(u8, wanted, entry.key);
        }
    };
    const index = std.sort.binarySearch(T, list, key, Compare.compare) orelse return null;
    return @intCast(index);
}

/// The result of looking something up by key or name.
pub const Match = union(enum) {
    one: u16,
    /// More than one matched equally well; indexes in list order.
    many: []const u16,
    /// Nothing matched. Holds up to `max_suggestions` near misses, closest
    /// first (see `find`).
    none: []const u16,
};

pub const max_suggestions = 5;
/// Longest query that `find` compares; a longer one matches nothing.
const max_query_bytes = 128;

/// Looks up `query` in `list` (items, recipes, or machines):
/// 1. an exact key, such as `Desc_IronPlate_C`, wins outright;
/// 2. otherwise everything whose name or short key matches when both are
///    lowercased with punctuation and spaces removed, so `iron-plate`,
///    `Iron Plate`, and `IronPlate` all find Iron Plate;
/// 3. otherwise everything whose name's initials are the query, as players
///    shorten names: `hmf` finds Heavy Modular Frame, `acu` Adaptive
///    Control Unit (`initialsEql`). A loose match in step 2 always wins
///    over initials, so no name that matched before means anything else;
/// 4. otherwise nothing, with near misses as suggestions: entries whose
///    name or short key holds the query, normalized, within a few typos
///    (`typoAllowance`). The closest come first: fewer typos, then a hit in
///    the name before one only in the key, then a length nearer the
///    query's, then by name ignoring case, then by key.
/// Result slices are allocated with `arena`.
pub fn find(comptime T: type, list: []const T, arena: Allocator, query: []const u8) Allocator.Error!Match {
    for (list, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.key, query)) return .{ .one = @intCast(index) };
    }
    var query_buffer: [max_query_bytes]u8 = undefined;
    const wanted = normalize(query, &query_buffer) orelse return .{ .none = &.{} };
    if (wanted.len == 0) return .{ .none = &.{} };

    var matches: std.ArrayList(u16) = .empty;
    for (list, 0..) |entry, index| {
        if (normalizedEql(entry.name, wanted) or normalizedEql(shortKey(entry.key), wanted)) {
            try matches.append(arena, @intCast(index));
        }
    }
    if (matches.items.len == 0) {
        for (list, 0..) |entry, index| {
            if (initialsEql(entry.name, wanted)) try matches.append(arena, @intCast(index));
        }
    }
    switch (matches.items.len) {
        0 => {},
        1 => return .{ .one = matches.items[0] },
        else => return .{ .many = matches.items },
    }
    const allowance = typoAllowance(wanted.len);
    var near: std.ArrayList(NearMiss) = .empty;
    for (list, 0..) |entry, index| {
        var best: ?NearMiss = null;
        for ([_][]const u8{ entry.name, shortKey(entry.key) }, [_]bool{ true, false }) |text, in_name| {
            var buffer: [256]u8 = undefined;
            const normal = normalize(text, &buffer) orelse continue;
            const typos = substringDistance(wanted, normal);
            if (typos > allowance) continue;
            const miss: NearMiss = .{
                .index = @intCast(index),
                .typos = typos,
                .in_name = in_name,
                .length_gap = @max(normal.len, wanted.len) - @min(normal.len, wanted.len),
            };
            if (best == null or miss.closer(best.?)) best = miss;
        }
        if (best) |miss| try near.append(arena, miss);
    }
    std.mem.sort(NearMiss, near.items, list, struct {
        fn less(context: []const T, a: NearMiss, b: NearMiss) bool {
            if (a.closer(b) or b.closer(a)) return a.closer(b);
            const by_name = std.ascii.orderIgnoreCase(context[a.index].name, context[b.index].name);
            if (by_name != .eq) return by_name == .lt;
            return std.mem.lessThan(u8, context[a.index].key, context[b.index].key);
        }
    }.less);
    const shown = near.items[0..@min(near.items.len, max_suggestions)];
    const suggestions = try arena.alloc(u16, shown.len);
    for (shown, suggestions) |miss, *slot| slot.* = miss.index;
    return .{ .none = suggestions };
}

/// Whether `name` equals `query` as `find` compares names, with case,
/// spaces, and punctuation ignored. Unlike `find`, it never looks at keys
/// or initials.
pub fn looselyNamed(name: []const u8, query: []const u8) bool {
    var buffer: [max_query_bytes]u8 = undefined;
    const wanted = normalize(query, &buffer) orelse return false;
    return wanted.len > 0 and normalizedEql(name, wanted);
}

const NearMiss = struct {
    index: u16,
    typos: usize,
    /// Whether the name matched, rather than only the short key.
    in_name: bool,
    /// How far the matched text's length is from the query's.
    length_gap: usize,

    fn closer(a: NearMiss, b: NearMiss) bool {
        if (a.typos != b.typos) return a.typos < b.typos;
        if (a.in_name != b.in_name) return a.in_name;
        return a.length_gap < b.length_gap;
    }
};

/// How many typos a suggestion may need: none below 4 bytes, so short
/// queries suggest only names that hold them, then one per 4 bytes, at
/// most 3.
fn typoAllowance(query_len: usize) usize {
    return @min(query_len / 4, 3);
}

/// The fewest single-byte insertions, deletions, and substitutions that
/// turn `query` into some substring of `text`: 0 when `text` holds `query`.
/// `query` is at most `max_query_bytes` long.
fn substringDistance(query: []const u8, text: []const u8) usize {
    std.debug.assert(query.len <= max_query_bytes);
    // row[i]: the fewest edits matching query[0..i] to a substring that
    // ends at the current byte of `text`.
    var row: [max_query_bytes + 1]usize = undefined;
    for (row[0 .. query.len + 1], 0..) |*cell, i| cell.* = i;
    var best = query.len;
    for (text) |char| {
        var diagonal = row[0];
        row[0] = 0; // a substring may start anywhere
        for (query, 1..) |wanted, i| {
            const above = row[i];
            row[i] = @min(above + 1, row[i - 1] + 1, diagonal + @intFromBool(wanted != char));
            diagonal = above;
        }
        best = @min(best, row[query.len]);
    }
    return best;
}

/// The key without its class prefix and `_C` suffix: `IronPlate` for
/// `Desc_IronPlate_C`, `ConstructorMk1` for `Build_ConstructorMk1_C`.
pub fn shortKey(key: []const u8) []const u8 {
    var short = key;
    for ([_][]const u8{ "Desc_", "Recipe_", "Build_", "BP_" }) |prefix| {
        if (std.mem.startsWith(u8, short, prefix)) {
            short = short[prefix.len..];
            break;
        }
    }
    if (std.mem.endsWith(u8, short, "_C")) short = short[0 .. short.len - 2];
    return short;
}

/// Lowercases ASCII letters and drops ASCII bytes that are not letters or
/// digits; bytes above ASCII are kept. Null when `out` is too small.
fn normalize(text: []const u8, out: []u8) ?[]const u8 {
    var len: usize = 0;
    for (text) |char| {
        if (char < 0x80 and !std.ascii.isAlphanumeric(char)) continue;
        if (len == out.len) return null;
        out[len] = std.ascii.toLower(char);
        len += 1;
    }
    return out[0..len];
}

/// Whether `wanted`, normalized, is the initials of `name`: the first
/// letter of each word, where a word is a run of ASCII letters, and every
/// digit of a run of digits, so `Heavy Modular Frame` is `hmf`, `Heat-Fused
/// Frame` is `hff`, and `Miner Mk.2` is `mm2`. A name of one word has no
/// initials: they would only repeat its first letter. A recipe named
/// `Alternate: Pure Iron Ingot` also answers to the initials after its
/// colon, `pii`, beside `apii`.
fn initialsEql(name: []const u8, wanted: []const u8) bool {
    if (initialsOf(name, wanted)) return true;
    const colon = std.mem.findScalar(u8, name, ':') orelse return false;
    return initialsOf(name[colon + 1 ..], wanted);
}

fn initialsOf(name: []const u8, wanted: []const u8) bool {
    var index: usize = 0;
    var words: usize = 0;
    var previous: enum { other, letter, digit } = .other;
    for (name) |char| {
        const now: @TypeOf(previous) = if (std.ascii.isAlphabetic(char)) .letter else if (std.ascii.isDigit(char)) .digit else .other;
        defer previous = now;
        const counts = switch (now) {
            .other => false,
            .letter => previous != .letter,
            .digit => true,
        };
        if (now != .other and now != previous) words += 1;
        if (!counts) continue;
        if (index == wanted.len or wanted[index] != std.ascii.toLower(char)) return false;
        index += 1;
    }
    return words >= 2 and index == wanted.len;
}

/// Whether `text` normalizes to `wanted`, without a buffer.
fn normalizedEql(text: []const u8, wanted: []const u8) bool {
    var index: usize = 0;
    for (text) |char| {
        if (char < 0x80 and !std.ascii.isAlphanumeric(char)) continue;
        if (index == wanted.len or wanted[index] != std.ascii.toLower(char)) return false;
        index += 1;
    }
    return index == wanted.len;
}

const testing = std.testing;

const Named = struct { key: []const u8, name: []const u8 };

const sample = [_]Named{
    .{ .key = "Desc_IronPlate_C", .name = "Iron Plate" },
    .{ .key = "Desc_IronPlateReinforced_C", .name = "Reinforced Iron Plate" },
    .{ .key = "Recipe_CartridgeChaos_C", .name = "Turbo Rifle Ammo" },
    .{ .key = "Recipe_CartridgeChaos_Packaged_C", .name = "Turbo Rifle Ammo" },
    .{ .key = "Build_ConstructorMk1_C", .name = "Constructor" },
};

test "find matches keys exactly, then names and short keys loosely" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(Match{ .one = 0 }, try find(Named, &sample, a, "Desc_IronPlate_C"));
    try testing.expectEqual(Match{ .one = 0 }, try find(Named, &sample, a, "iron-plate"));
    try testing.expectEqual(Match{ .one = 0 }, try find(Named, &sample, a, "IRON PLATE"));
    try testing.expectEqual(Match{ .one = 1 }, try find(Named, &sample, a, "ironplatereinforced"));
    try testing.expectEqual(Match{ .one = 4 }, try find(Named, &sample, a, "constructor-mk1"));
    try testing.expectEqual(Match{ .one = 4 }, try find(Named, &sample, a, "constructor"));
    try testing.expectEqual(Match{ .one = 2 }, try find(Named, &sample, a, "Recipe_CartridgeChaos_C"));
}

test "looselyNamed compares names only" {
    try testing.expect(looselyNamed("Alternate: Pure Iron Ingot", "alternate pure-iron ingot"));
    try testing.expect(looselyNamed("Iron Plate", "IRON PLATE"));
    // Neither a short key nor initials name it.
    try testing.expect(!looselyNamed("Alternate: Steel Rotor", "alternate rotor"));
    try testing.expect(!looselyNamed("Heavy Modular Frame", "hmf"));
    try testing.expect(!looselyNamed("Iron Plate", " - "));
}

test "find reports ambiguity and suggests near misses" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ambiguous = try find(Named, &sample, a, "turbo rifle ammo");
    try testing.expectEqualSlices(u16, &.{ 2, 3 }, ambiguous.many);
    // Closest first: Iron Plate is nearer "plate" in length.
    const missing = try find(Named, &sample, a, "plate");
    try testing.expectEqualSlices(u16, &.{ 0, 1 }, missing.none);
    // A hit in the name beats one only in the key, though the key is
    // nearer the query's length.
    const keyed = [_]Named{
        .{ .key = "Desc_SteelPlate_C", .name = "Steel Beam" },
        .{ .key = "Desc_IronPlateReinforced_C", .name = "Reinforced Iron Plate" },
    };
    try testing.expectEqualSlices(u16, &.{ 1, 0 }, (try find(Named, &keyed, a, "plate")).none);
    const typo = try find(Named, &sample, a, "reinforced iron plat");
    try testing.expectEqualSlices(u16, &.{1}, typo.none);
    // A typo in a whole name, and one in a short key.
    try testing.expectEqualSlices(u16, &.{4}, (try find(Named, &sample, a, "construktor")).none);
    try testing.expectEqualSlices(u16, &.{4}, (try find(Named, &sample, a, "constructormk2")).none);
    // Short queries allow no typos.
    try testing.expectEqual(@as(usize, 0), (try find(Named, &sample, a, "irn")).none.len);
    try testing.expectEqual(@as(usize, 0), (try find(Named, &sample, a, "zzz")).none.len);
    try testing.expectEqual(@as(usize, 0), (try find(Named, &sample, a, "---")).none.len);
    try testing.expectEqual(@as(usize, 0), (try find(Named, &sample, a, "")).none.len);
    const long: [max_query_bytes + 1]u8 = @splat('a');
    try testing.expectEqual(@as(usize, 0), (try find(Named, &sample, a, &long)).none.len);
}

test "initials find a name of two or more words; a loose match wins over them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const named = [_]Named{
        .{ .key = "Desc_ModularFrameHeavy_C", .name = "Heavy Modular Frame" },
        .{ .key = "Desc_SpaceElevatorPart_5_C", .name = "Adaptive Control Unit" },
        .{ .key = "Desc_SteelPipe_C", .name = "Steel Pipe" },
        .{ .key = "Desc_SpaceElevatorPart_1_C", .name = "Smart Plating" },
        .{ .key = "Recipe_Alternate_PureIronIngot_C", .name = "Alternate: Pure Iron Ingot" },
        .{ .key = "Recipe_Alternate_HeatFusedFrame_C", .name = "Alternate: Heat-Fused Frame" },
        .{ .key = "Build_MinerMk2_C", .name = "Miner Mk.2" },
        .{ .key = "Desc_Data14_C", .name = "Data Day 14" },
        .{ .key = "Desc_Spanner_C", .name = "Spanner" },
        .{ .key = "Desc_Hub_C", .name = "HUB" },
        .{ .key = "Desc_Ab_C", .name = "Abacus Builder" },
    };
    try testing.expectEqual(Match{ .one = 0 }, try find(Named, &named, a, "hmf"));
    try testing.expectEqual(Match{ .one = 0 }, try find(Named, &named, a, "H.M.F."));
    try testing.expectEqual(Match{ .one = 1 }, try find(Named, &named, a, "ACU"));
    try testing.expectEqual(Match{ .one = 4 }, try find(Named, &named, a, "pii"));
    try testing.expectEqual(Match{ .one = 4 }, try find(Named, &named, a, "apii"));
    try testing.expectEqual(Match{ .one = 5 }, try find(Named, &named, a, "hff"));
    try testing.expectEqual(Match{ .one = 6 }, try find(Named, &named, a, "mm2"));
    try testing.expectEqual(Match{ .one = 7 }, try find(Named, &named, a, "dd14"));
    // Several names share initials: ambiguous, every one listed.
    try testing.expectEqualSlices(u16, &.{ 2, 3 }, (try find(Named, &named, a, "sp")).many);
    // A short key that is a loose match wins over initials ("ab" is also
    // Abacus Builder's initials).
    const keyed = [_]Named{
        .{ .key = "Desc_Ab_C", .name = "Abacus" },
        .{ .key = "Desc_Other_C", .name = "Abacus Builder" },
    };
    try testing.expectEqual(Match{ .one = 0 }, try find(Named, &keyed, a, "ab"));
    // A one-word name has no initials; partial initials match nothing.
    try testing.expect(try find(Named, &named, a, "h") == .none);
    try testing.expect(try find(Named, &named, a, "hm") == .none);
    try testing.expect(try find(Named, &named, a, "dd1") == .none);
    try testing.expect(try find(Named, &named, a, "mm") == .none);
}

test "property: initials never change a loose match or an exact key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(0x1A17_1A15);
    const random = prng.random();
    const words = [_][]const u8{ "Iron", "Plate", "Heavy", "Modular", "Frame", "Mk.1", "of", "Rod", "HUB", "Heat-Fused", "2", "Ab" };
    for (0..2000) |_| {
        var list: [6]Named = undefined;
        var keys: [6][16]u8 = undefined;
        for (&list, &keys, 0..) |*entry, *key, index| {
            var name: std.ArrayList(u8) = .empty;
            for (0..random.intRangeAtMost(usize, 1, 3)) |n| {
                if (n > 0) try name.append(a, ' ');
                try name.appendSlice(a, words[random.uintLessThan(usize, words.len)]);
            }
            entry.* = .{ .key = try std.fmt.bufPrint(key, "Desc_K{d}_C", .{index}), .name = name.items };
        }
        // Every name and key still finds what it found by name alone.
        for (list, 0..) |entry, index| {
            switch (try find(Named, &list, a, entry.key)) {
                .one => |found| try testing.expectEqual(index, found),
                else => return error.TestUnexpectedResult,
            }
            switch (try find(Named, &list, a, entry.name)) {
                .one => |found| try testing.expectEqualStrings(entry.name, list[found].name),
                .many => |found| for (found) |f| try testing.expect(normalizedEqlNames(list[f].name, entry.name)),
                .none => return error.TestUnexpectedResult,
            }
        }
    }
}

fn normalizedEqlNames(a: []const u8, b: []const u8) bool {
    var buffer: [256]u8 = undefined;
    return normalizedEql(a, normalize(b, &buffer).?);
}

test "substringDistance counts typos to the closest substring" {
    try testing.expectEqual(@as(usize, 0), substringDistance("plate", "reinforcedironplate"));
    try testing.expectEqual(@as(usize, 0), substringDistance("", "anything"));
    try testing.expectEqual(@as(usize, 3), substringDistance("abc", ""));
    try testing.expectEqual(@as(usize, 1), substringDistance("heavymodlarframe", "heavymodularframe"));
    try testing.expectEqual(@as(usize, 1), substringDistance("computr", "supercomputer"));
    try testing.expectEqual(@as(usize, 1), substringDistance("assembly", "assembler"));
}

test "property: substringDistance is 0 exactly on a substring, and one edit moves it by at most 1" {
    var prng: std.Random.DefaultPrng = .init(0x5B_D157);
    const random = prng.random();
    const alphabet = "abcde";
    for (0..5000) |_| {
        var text_buffer: [24]u8 = undefined;
        const text = text_buffer[0..random.uintAtMost(usize, text_buffer.len)];
        for (text) |*char| char.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        var query_buffer: [12]u8 = undefined;
        const query = query_buffer[0..random.uintAtMost(usize, query_buffer.len - 1)];
        for (query) |*char| char.* = alphabet[random.uintLessThan(usize, alphabet.len)];

        const d = substringDistance(query, text);
        try testing.expect(d <= query.len);
        try testing.expectEqual(std.mem.find(u8, text, query) != null, d == 0);
        // Any substring of `text` is at distance 0.
        const start = random.uintAtMost(usize, text.len);
        const end = start + random.uintAtMost(usize, text.len - start);
        try testing.expectEqual(@as(usize, 0), substringDistance(text[start..end], text));

        // One insertion, deletion, or substitution in the query.
        var edited_buffer: [12]u8 = undefined;
        const at = random.uintAtMost(usize, query.len);
        const char = alphabet[random.uintLessThan(usize, alphabet.len)];
        const edited: []const u8 = switch (random.uintLessThan(u8, 3)) {
            0 => blk: {
                @memcpy(edited_buffer[0..at], query[0..at]);
                edited_buffer[at] = char;
                @memcpy(edited_buffer[at + 1 .. query.len + 1], query[at..]);
                break :blk edited_buffer[0 .. query.len + 1];
            },
            1 => if (at == query.len) query else blk: {
                @memcpy(edited_buffer[0..at], query[0..at]);
                @memcpy(edited_buffer[at .. query.len - 1], query[at + 1 ..]);
                break :blk edited_buffer[0 .. query.len - 1];
            },
            else => if (at == query.len) query else blk: {
                @memcpy(edited_buffer[0..query.len], query);
                edited_buffer[at] = char;
                break :blk edited_buffer[0..query.len];
            },
        };
        const e = substringDistance(edited, text);
        try testing.expect(e <= d + 1 and d <= e + 1);
    }
}

test "shortKey strips one prefix and the class suffix" {
    try testing.expectEqualStrings("IronPlate", shortKey("Desc_IronPlate_C"));
    try testing.expectEqualStrings("Alternate_Turbofuel", shortKey("Recipe_Alternate_Turbofuel_C"));
    try testing.expectEqualStrings("EquipmentDescriptorRifle", shortKey("BP_EquipmentDescriptorRifle_C"));
    try testing.expectEqualStrings("Plain", shortKey("Plain"));
}

test "belt and pipe speeds are the game's, fastest last" {
    try testing.expectEqualSlices(i64, &.{ 60, 120, 270, 480, 780, 1200 }, &belt_per_minute);
    try testing.expectEqualSlices(i64, &.{ 300, 600 }, &pipe_per_minute);
}

test "machine sizes are sorted by key, and sizeOf finds each row and no other" {
    for (machine_sizes[1..], machine_sizes[0 .. machine_sizes.len - 1]) |current, previous| {
        try testing.expect(std.mem.lessThan(u8, previous.key, current.key));
    }
    for (machine_sizes) |row| try testing.expectEqual(row.size, sizeOf(row.key).?);
    try testing.expectEqual(Size{ .width_cm = 800, .length_cm = 1000, .height_cm = 850 }, sizeOf("Build_ConstructorMk1_C").?);
    try testing.expectEqual(@as(?Size, null), sizeOf("Build_ConstructorMk2_C"));
    try testing.expectEqual(@as(?Size, null), sizeOf(""));
    try testing.expectEqual(@as(?Size, null), sizeOf("Build_ZZZ_C"));
}

test "progression rates count HUB unlocks once each, slowest first" {
    const schematics = [_]Schematic{
        .{ .key = "Schematic_0_C", .name = "HUB", .kind = .hub, .tier = 0 },
        .{ .key = "Schematic_2_C", .name = "Logistics", .kind = .milestone, .tier = 2 },
        .{ .key = "Shop_C", .name = "Shop", .kind = .shop, .tier = 1 },
    };
    const transports = [_]Transport{
        .{ .key = "Fast_C", .name = "Fast", .per_minute = .int(600), .unlocked_by = &.{1} },
        .{ .key = "FastClean_C", .name = "Fast, clean", .per_minute = .int(600), .unlocked_by = &.{2} },
        .{ .key = "ShopOnly_C", .name = "Shop only", .per_minute = .int(900), .unlocked_by = &.{2} },
        .{ .key = "Slow_C", .name = "Slow", .per_minute = .int(300), .unlocked_by = &.{ 0, 2 } },
        .{ .key = "Never_C", .name = "Never", .per_minute = .int(50) },
    };
    var buffer: [8]Rational = undefined;
    const rates = progressionRates(&transports, &schematics, &buffer).?;
    try testing.expectEqualSlices(Rational, &.{ .int(300), .int(600) }, rates);
    var small: [1]Rational = undefined;
    try testing.expectEqual(@as(?[]const Rational, null), progressionRates(&transports, &schematics, &small));
}

test "rates and indexes on a two-recipe catalog" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const items = [_]Item{
        .{ .key = "Desc_IronIngot_C", .name = "Iron Ingot", .description = "", .form = .solid, .raw = false, .sink_points = 2 },
        .{ .key = "Desc_IronPlate_C", .name = "Iron Plate", .description = "", .form = .solid, .raw = false, .sink_points = 6 },
    };
    const machines = [_]Machine{.{
        .key = "Build_ConstructorMk1_C",
        .name = "Constructor",
        .description = "",
        .power = Rational.int(4),
        .kind = .{ .manufacturer = .{ .variable_power = false } },
    }};
    const recipes = [_]Recipe{
        .{
            .key = "Recipe_IronPlate_C",
            .name = "Iron Plate",
            .machine = 0,
            .duration = Rational.int(6),
            .inputs = &.{.{ .item = 0, .amount = Rational.int(3) }},
            .outputs = &.{.{ .item = 1, .amount = Rational.int(2) }},
            .alternate = false,
            .power = null,
        },
        .{
            .key = "Recipe_Twice_C",
            .name = "Twice",
            .machine = 0,
            .duration = try Rational.parseDecimal("2.4"),
            .inputs = &.{ .{ .item = 0, .amount = Rational.one }, .{ .item = 0, .amount = Rational.one } },
            .outputs = &.{.{ .item = 1, .amount = Rational.one }},
            .alternate = false,
            .power = null,
        },
    };
    const catalog: Catalog = try .init(arena.allocator(), &items, &recipes, &machines);
    try testing.expectEqual(Rational.int(30), try recipes[0].perMinute(recipes[0].inputs[0].amount));
    try testing.expectEqual(Rational.int(25), try recipes[1].perMinute(Rational.one));
    try testing.expectEqualSlices(RecipeIndex, &.{ 0, 1 }, catalog.producers[1]);
    try testing.expectEqualSlices(RecipeIndex, &.{ 0, 1 }, catalog.consumers[0]);
    try testing.expectEqual(@as(usize, 0), catalog.producers[0].len);
    const power: PowerRange = .{ .min = Rational.int(250), .max = Rational.int(750) };
    try testing.expectEqual(Rational.int(500), try power.average());
}

test "machine unlocks: one row per key, in key order, each a milestone tier" {
    for (machine_unlocks[1..], machine_unlocks[0 .. machine_unlocks.len - 1]) |current, previous| {
        try testing.expect(std.mem.lessThan(u8, previous.key, current.key));
    }
    for (machine_unlocks) |row| {
        try testing.expect(row.unlock.tier <= 9);
        try testing.expect(row.unlock.milestone.len > 0);
    }
    const assembler = unlockOf("Build_AssemblerMk1_C").?;
    try testing.expectEqual(@as(u8, 2), assembler.tier);
    try testing.expectEqualStrings("Part Assembly", assembler.milestone);
    try testing.expectEqual(@as(?Unlock, null), unlockOf("Build_Nothing_C"));
}
