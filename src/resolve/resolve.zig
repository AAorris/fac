//! Default recipe resolution (ROADMAP.md step 3): what role each recipe
//! plays, which recipe makes each item by default, and an unconstrained
//! resolver that turns a target rate into machines, imports, and surplus,
//! exactly. docs.json says none of this; the rule is fac's, and it is written
//! here, in one place (`Defaults.init` and `preferred`).
//!
//! The rule, for each item:
//! 1. A raw resource is extracted, never made, even where a Converter can
//!    make it. An item no recipe makes is unmade: gathered from the world,
//!    made by power plants, or made in buildings fac does not model.
//! 2. Where `preferred` names a recipe for the item, that recipe.
//! 3. Otherwise the one candidate in the first of these tiers that has any,
//!    never counting unpackaging (it returns a container, so it loops
//!    through the Packager) or byproduct recovery (it only uses what other
//!    recipes leave over):
//!    a. standard recipes whose first output is the item;
//!    b. standard recipes that make the item as a later output (its
//!       byproduct sources);
//!    c. alternates whose first output is the item;
//!    d. alternates that make the item as a later output.
//!    A recipe is standard when the data does not mark it alternate, or
//!    when MAM research unlocks it: research needs no hard drive, so the
//!    player can have it as surely as a milestone's recipes (`standard`).
//!    Two or more candidates in that tier, with no preference, is an error:
//!    a game update that adds a choice fails a test instead of being decided
//!    silently.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rational = @import("../core/rational.zig").Rational;
const catalog = @import("../catalog/catalog.zig");
const handling_module = @import("../core/handling.zig");

const Catalog = catalog.Catalog;
const ItemIndex = catalog.ItemIndex;
const RecipeIndex = catalog.RecipeIndex;

/// What a recipe is for, derived from its machine, its shape, and its name,
/// since docs.json does not say.
pub const Role = enum {
    /// Makes a part from other parts: every recipe not named below.
    production,
    /// On the Packager, puts a fluid in a container.
    packaging,
    /// On the Packager, takes a fluid out and gives the container back, so
    /// it has more than one output.
    unpackaging,
    /// Makes a raw resource, which is otherwise extracted: the Converter's
    /// ore recipes, and the alternates that make Coal from Wood or Biomass.
    conversion,
    /// Makes from what other recipes leave over something that has its own
    /// production recipe: the Residual recipes.
    byproduct_recovery,
    /// Uses an item of a seasonal event (FICSMAS): the gift, or an item
    /// that only event recipes make.
    event,
};

/// The item every event recipe traces back to.
pub const event_seed = "Desc_Gift_C";
const packager = "Build_Packager_C";
const recovery_prefix = "Recipe_Residual";

/// The role of every recipe, by recipe index, allocated with `arena`.
pub fn roles(arena: Allocator, c: Catalog) Allocator.Error![]const Role {
    const result = try arena.alloc(Role, c.recipes.len);
    // Event items are the seed and items only event recipes make; event
    // recipes use an event item. Both sets only grow, so this reaches a
    // fixpoint. An ordinary part an event recipe also makes stays ordinary,
    // so its users stay ordinary too.
    var event_items = try std.bit_set.Dynamic.initEmpty(arena, c.items.len);
    var event_recipes = try std.bit_set.Dynamic.initEmpty(arena, c.recipes.len);
    if (catalog.indexOfKey(catalog.Item, c.items, event_seed)) |seed| event_items.set(seed);
    var changed = true;
    while (changed) {
        changed = false;
        for (c.recipes, 0..) |recipe, index| {
            if (event_recipes.isSet(index)) continue;
            const uses_event = for (recipe.inputs) |amount| {
                if (event_items.isSet(amount.item)) break true;
            } else false;
            if (!uses_event) continue;
            event_recipes.set(index);
            changed = true;
        }
        for (c.producers, 0..) |producers, item| {
            if (event_items.isSet(item) or producers.len == 0) continue;
            const only_event = for (producers) |recipe| {
                if (!event_recipes.isSet(recipe)) break false;
            } else true;
            if (!only_event) continue;
            event_items.set(item);
            changed = true;
        }
    }
    for (c.recipes, result, 0..) |recipe, *role, index| {
        role.* = if (event_recipes.isSet(index))
            .event
        else if (std.mem.eql(u8, c.machines[recipe.machine].key, packager))
            if (recipe.outputs.len > 1) .unpackaging else .packaging
        else if (c.items[recipe.outputs[0].item].raw)
            .conversion
        else if (std.mem.startsWith(u8, recipe.key, recovery_prefix))
            .byproduct_recovery
        else
            .production;
    }
    return result;
}

/// Choices the tiers leave open, settled by hand. Each names an item and the
/// recipe that makes it by default, by key, with the reason. A row that no
/// longer names a real item and a recipe that makes it fails a test.
pub const preferred = [_]Preference{
    // Four remains make it, one for one, from MAM research of one tier;
    // hogs are the most common creature.
    .{ .item = "Desc_AlienProtein_C", .recipe = "Recipe_Protein_Hog_C" },
    // Four make it from gathered items. Wood and Leaves come with the same
    // HUB upgrade and are both gathered by hand, but 4 Wood make 20 Biomass
    // and 10 Leaves make 5: a tenth of the gathering, a fifth of the
    // Constructors.
    .{ .item = "Desc_GenericBiomass_C", .recipe = "Recipe_Biomass_Wood_C" },
    // Three Converter recipes from the one milestone. Caterium takes the
    // fewest machines and solids only (no fluids, no byproducts), and less
    // SAM than Iron, which takes 4 SAM and 24 Iron Ingots an ingot.
    .{ .item = "Desc_FicsiteIngot_C", .recipe = "Recipe_FicsiteIngot_CAT_C" },
    // Slugs or the Quantum Encoder; blue slugs are the most common.
    .{ .item = "Desc_CrystalShard_C", .recipe = "Recipe_PowerCrystalShard_1_C" },
    // The Blender version takes Turbofuel straight, and is the one its MAM
    // research unlocks; the other packages it and comes with it.
    .{ .item = "Desc_CartridgeChaos_C", .recipe = "Recipe_CartridgeChaos_C" },
    // A byproduct of Plastic and of Rubber; Rubber leaves twice as much.
    .{ .item = "Desc_HeavyOilResidue_C", .recipe = "Recipe_Rubber_C" },
    // Both come from Mycelia research. Fabric takes Mycelia and Biomass in
    // an Assembler, no fluid; Polyester Fabric takes Polymer Resin, from
    // oil, and Water in a Refinery.
    .{ .item = "Desc_Fabric_C", .recipe = "Recipe_Fabric_C" },
};

/// Whether the default rule counts `recipe` as standard: the data does not
/// mark it alternate, or MAM research unlocks it, itself or through the
/// purchase that grants it, which needs no hard drive (Turbofuel and
/// Compacted Coal, say, which only such recipes make).
pub fn standard(c: Catalog, recipe: catalog.Recipe) bool {
    if (!recipe.alternate) return true;
    for (recipe.unlocked_by) |index| {
        const schematic = c.schematics[index];
        if (schematic.kind == .mam) return true;
        for (schematic.granted_by) |by| if (c.schematics[by].kind == .mam) return true;
    }
    return false;
}

pub const Preference = struct { item: []const u8, recipe: []const u8 };

/// Where an item comes from by default.
pub const Source = union(enum) {
    /// Extracted from the world.
    raw,
    /// Made by no recipe fac knows: gathered, from power plants, or from
    /// buildings fac does not model.
    unmade,
    recipe: RecipeIndex,
};

/// What a factory does with an item's byproducts and surplus
/// (`core/handling.zig`).
pub const Handling = handling_module.Handling;
pub const Destination = handling_module.Destination;

pub const Defaults = struct {
    roles: []const Role,
    /// By item index.
    sources: []const Source,
    /// Every recipe some item defaults to, once, in resolution order: a
    /// recipe comes before the default recipe of anything it uses or also
    /// makes, so when the resolver reaches a recipe, all demand for and all
    /// byproduct supply of what it makes is already known.
    order: []const RecipeIndex,
    /// By item index, or empty: what a factory does with each item's
    /// byproducts and surplus (`--byproduct`). Empty, or an item past its
    /// end, recycles.
    handling: []const Handling = &.{},
    /// By item index, or empty: raw items whose extractors run at 100%
    /// clock, the extra passing through the factory (`--pass`).
    passed: []const bool = &.{},
    /// By item index, or empty: items the factory takes in rather than
    /// makes (`--import`): its default recipe does not run for them, so
    /// what the plan uses of them is imported, made elsewhere.
    imported: []const bool = &.{},

    /// What the factory does with `item`'s byproducts and surplus.
    pub fn handlingOf(d: Defaults, item: ItemIndex) Handling {
        return if (item < d.handling.len) d.handling[item] else .{};
    }

    /// Whether `item`'s byproducts leave the factory instead of feeding
    /// what uses them, which its own default recipe then makes.
    pub fn leaves(d: Defaults, item: ItemIndex) bool {
        return !d.handlingOf(item).recycle;
    }

    /// Whether `item`'s extractors run at 100% clock, the extra passing
    /// through.
    pub fn passes(d: Defaults, item: ItemIndex) bool {
        return item < d.passed.len and d.passed[item];
    }

    /// Whether the factory takes `item` in, made elsewhere, rather than
    /// making it.
    pub fn imports(d: Defaults, item: ItemIndex) bool {
        return item < d.imported.len and d.imported[item];
    }

    pub const Error = Allocator.Error || Rational.Error || error{
        /// Two or more candidates in one tier, and no preference.
        Ambiguous,
        /// Recipes make the item, but the rule excludes every one.
        NoDefault,
        /// Default recipes depend on each other in a loop.
        Loop,
        /// A `preferred` row names the item, but its recipe no longer makes
        /// more of it than it uses.
        StalePreference,
    };

    /// The item the error is about, when `init` fails with one.
    pub const Diagnostic = struct { item: ItemIndex = 0 };

    /// Applies the rule in this file's header to every item. Everything is
    /// allocated with `arena`.
    pub fn init(arena: Allocator, c: Catalog, diagnostic: *Diagnostic) Error!Defaults {
        const recipe_roles = try roles(arena, c);
        const sources = try arena.alloc(Source, c.items.len);
        for (c.items, sources, 0..) |item, *source, index| {
            const item_index: ItemIndex = @intCast(index);
            source.* = if (item.raw)
                .raw
            else if (c.producers[index].len == 0)
                .unmade
            else
                .{ .recipe = defaultRecipe(c, recipe_roles, item_index) catch |err| {
                    diagnostic.item = item_index;
                    return err;
                } };
        }
        return .{
            .roles = recipe_roles,
            .sources = sources,
            .order = try resolutionOrder(arena, c, sources, diagnostic),
        };
    }

    fn defaultRecipe(c: Catalog, recipe_roles: []const Role, item: ItemIndex) (Rational.Error || error{ Ambiguous, NoDefault, StalePreference })!RecipeIndex {
        for (preferred) |preference| {
            if (!std.mem.eql(u8, c.items[item].key, preference.item)) continue;
            const recipe = catalog.indexOfKey(catalog.Recipe, c.recipes, preference.recipe) orelse return error.StalePreference;
            if (!(try netPerCycle(c.recipes[recipe], item)).isPositive()) return error.StalePreference;
            return recipe;
        }
        const Tier = struct { alternate: bool, first_output: bool };
        const tiers = [_]Tier{
            .{ .alternate = false, .first_output = true },
            .{ .alternate = false, .first_output = false },
            .{ .alternate = true, .first_output = true },
            .{ .alternate = true, .first_output = false },
        };
        for (tiers) |tier| {
            var found: ?RecipeIndex = null;
            for (c.producers[item]) |recipe_index| {
                const recipe = c.recipes[recipe_index];
                if (standard(c, recipe) == tier.alternate) continue;
                if ((recipe.outputs[0].item == item) != tier.first_output) continue;
                switch (recipe_roles[recipe_index]) {
                    .unpackaging, .byproduct_recovery => continue,
                    else => {},
                }
                // A recipe that uses as much of the item as it makes cannot
                // supply it.
                if (!(try netPerCycle(recipe, item)).isPositive()) continue;
                if (found != null) return error.Ambiguous;
                found = recipe_index;
            }
            if (found) |recipe| return recipe;
        }
        return error.NoDefault;
    }

    /// Orders the default recipes so each comes before the default recipe of
    /// every item it touches. Ties go to the lower recipe index, so the order
    /// is deterministic (Q1.4).
    fn resolutionOrder(arena: Allocator, c: Catalog, sources: []const Source, diagnostic: *Diagnostic) Error![]const RecipeIndex {
        var is_default = try std.bit_set.Dynamic.initEmpty(arena, c.recipes.len);
        for (sources) |source| if (source == .recipe) is_default.set(source.recipe);
        // waiting[b]: how many default recipes must come before recipe b.
        const waiting = try arena.alloc(u32, c.recipes.len);
        @memset(waiting, 0);
        for (0..c.recipes.len) |a| {
            if (!is_default.isSet(a)) continue;
            var iterator = after(c, sources, @intCast(a));
            while (iterator.next()) |b| waiting[b] += 1;
        }
        var order: std.ArrayList(RecipeIndex) = .empty;
        var done = try std.bit_set.Dynamic.initEmpty(arena, c.recipes.len);
        const total = is_default.count();
        while (order.items.len < total) {
            const next = for (0..c.recipes.len) |index| {
                if (is_default.isSet(index) and !done.isSet(index) and waiting[index] == 0) break index;
            } else {
                diagnostic.item = loopItem(c, sources, is_default, done);
                return error.Loop;
            };
            done.set(next);
            try order.append(arena, @intCast(next));
            var iterator = after(c, sources, @intCast(next));
            while (iterator.next()) |b| waiting[b] -= 1;
        }
        return order.toOwnedSlice(arena);
    }

    /// An item whose default recipe lies on a loop, once every recipe not
    /// done waits on another not done. Stepping back from a waiting recipe
    /// to one it waits on, as many times as there are recipes, must end on
    /// the loop itself.
    fn loopItem(c: Catalog, sources: []const Source, is_default: std.bit_set.Dynamic, done: std.bit_set.Dynamic) ItemIndex {
        const left = struct {
            fn isLeft(d: std.bit_set.Dynamic, n: std.bit_set.Dynamic, index: usize) bool {
                return d.isSet(index) and !n.isSet(index);
            }
        }.isLeft;
        var current: RecipeIndex = for (0..c.recipes.len) |index| {
            if (left(is_default, done, index)) break @intCast(index);
        } else unreachable; // called only while a recipe is left
        for (0..c.recipes.len) |_| {
            current = for (0..c.recipes.len) |index| {
                if (left(is_default, done, index) and waitsOn(c, sources, @intCast(index), current)) break @intCast(index);
            } else unreachable; // a recipe left always waits on one left
        }
        for (sources, 0..) |source, item| {
            if (source == .recipe and source.recipe == current) return @intCast(item);
        }
        unreachable; // every default recipe is some item's default
    }

    /// Whether default recipe `a` must come before default recipe `b`.
    fn waitsOn(c: Catalog, sources: []const Source, a: RecipeIndex, b: RecipeIndex) bool {
        var iterator = after(c, sources, a);
        while (iterator.next()) |next| if (next == b) return true;
        return false;
    }

    /// The default recipes that must come after `recipe`: those of every
    /// item it uses or makes, other than itself. Each is yielded once per
    /// amount, which `resolutionOrder` counts symmetrically.
    fn after(c: Catalog, sources: []const Source, recipe: RecipeIndex) AfterIterator {
        return .{ .c = c, .sources = sources, .recipe = recipe };
    }

    const AfterIterator = struct {
        c: Catalog,
        sources: []const Source,
        recipe: RecipeIndex,
        position: usize = 0,

        fn next(it: *AfterIterator) ?RecipeIndex {
            const recipe = it.c.recipes[it.recipe];
            while (it.position < recipe.inputs.len + recipe.outputs.len) {
                const amount = if (it.position < recipe.inputs.len)
                    recipe.inputs[it.position]
                else
                    recipe.outputs[it.position - recipe.inputs.len];
                it.position += 1;
                switch (it.sources[amount.item]) {
                    .recipe => |other| if (other != it.recipe) return other,
                    else => {},
                }
            }
            return null;
        }
    };

    /// These defaults with `recipe` making its first output, in place of
    /// that item's default, and the resolution order worked out again.
    /// Fails with `Loop` when the defaults then depend on each other in a
    /// loop, naming the item in `diagnostic`.
    pub fn using(d: Defaults, arena: Allocator, c: Catalog, recipe: RecipeIndex, diagnostic: *Diagnostic) Error!Defaults {
        const sources = try arena.dupe(Source, d.sources);
        sources[c.recipes[recipe].outputs[0].item] = .{ .recipe = recipe };
        var with = d;
        with.sources = sources;
        with.order = try resolutionOrder(arena, c, sources, diagnostic);
        return with;
    }

    /// The items `recipe` is the default for, in item order.
    pub fn defaultFor(d: Defaults, arena: Allocator, recipe: RecipeIndex) Allocator.Error![]const ItemIndex {
        var items: std.ArrayList(ItemIndex) = .empty;
        for (d.sources, 0..) |source, item| {
            if (source == .recipe and source.recipe == recipe) try items.append(arena, @intCast(item));
        }
        return items.toOwnedSlice(arena);
    }
};

/// One default recipe running in a resolution.
pub const Run = struct {
    recipe: RecipeIndex,
    /// Machines at 100% clock speed, exactly; a plan rounds them up later.
    machines: Rational,
};

/// An item and a rate per minute, in the item's unit.
pub const ItemRate = struct {
    item: ItemIndex,
    per_minute: Rational,
};

/// What it takes to make one item at a rate with default recipes and no
/// limits. It balances: for every item, what the runs make plus what is
/// imported equals what the runs use plus the target plus the surplus.
pub const Resolution = struct {
    /// In resolution order; recipes that do not run are left out.
    runs: []const Run,
    /// Raw and unmade items taken in, by item index.
    imports: []const ItemRate,
    /// Items made beyond what is used, such as byproducts, by item index.
    surplus: []const ItemRate,
    /// The byproducts that leave (`Defaults.leaves`) in `surplus`, each at
    /// what left as a byproduct, by item index: part of the item's surplus
    /// or all of it.
    exported: []const ItemRate = &.{},
};

/// Resolves `per_minute` of `target` with the default recipes: `goals`
/// with one goal.
pub fn resolve(
    arena: Allocator,
    c: Catalog,
    d: Defaults,
    target: ItemIndex,
    per_minute: Rational,
) (Rational.Error || Allocator.Error || error{NotPositive})!Resolution {
    return goals(arena, c, d, &.{.{ .item = target, .per_minute = per_minute }});
}

/// Resolves every goal at once with the default recipes, so an item two
/// goals need is made by one run: the targets add up before any recipe
/// runs. Each default recipe runs, in resolution order, just enough to
/// cover the largest shortfall among the items it is the default for,
/// after the byproducts of recipes that ran before it. `targets` is not
/// empty, and every rate in it is positive; an item named twice counts
/// both rates. Results are allocated with `arena`.
pub fn goals(
    arena: Allocator,
    c: Catalog,
    d: Defaults,
    targets: []const ItemRate,
) (Rational.Error || Allocator.Error || error{NotPositive})!Resolution {
    return goalsWith(arena, c, d, targets, &.{});
}

/// `goals`, with `supply` already made before any recipe runs, such as
/// what parts of the factory already built make: each recipe runs only
/// for the shortfall left after it, and supply nothing uses is surplus.
/// Every rate in `supply` is positive.
pub fn goalsWith(
    arena: Allocator,
    c: Catalog,
    d: Defaults,
    targets: []const ItemRate,
    supply: []const ItemRate,
) (Rational.Error || Allocator.Error || error{NotPositive})!Resolution {
    std.debug.assert(targets.len > 0);
    // Per item, per minute: what the runs and the supply make, and what
    // the runs use plus the targets.
    const made = try arena.alloc(Rational, c.items.len);
    const used = try arena.alloc(Rational, c.items.len);
    // Exported byproducts, which leave as surplus whatever is used.
    const left = try arena.alloc(Rational, c.items.len);
    @memset(made, .zero);
    @memset(used, .zero);
    @memset(left, .zero);
    for (supply) |given| {
        if (!given.per_minute.isPositive()) return error.NotPositive;
        made[given.item] = try made[given.item].add(given.per_minute);
    }
    for (targets) |target| {
        if (!target.per_minute.isPositive()) return error.NotPositive;
        used[target.item] = try used[target.item].add(target.per_minute);
    }

    var runs: std.ArrayList(Run) = .empty;
    for (d.order) |recipe_index| {
        const recipe = c.recipes[recipe_index];
        // Machines needed for each item this recipe is the default for; the
        // largest wins, and the rest of what it makes is surplus.
        var machines = Rational.zero;
        for (recipe.outputs, 0..) |output, position| {
            const source = d.sources[output.item];
            if (source != .recipe or source.recipe != recipe_index) continue;
            // An imported item is taken in, never made here.
            if (d.imports(output.item)) continue;
            // An item listed twice counts once, with both amounts.
            if (listedBefore(recipe.outputs, position, output.item)) continue;
            // What runs make is never negative, so with nothing used
            // nothing is short. Most recipes stop here, cheaply.
            if (used[output.item].isZero()) continue;
            const shortfall = try used[output.item].sub(made[output.item]);
            if (!shortfall.isPositive()) continue;
            // Net of what the recipe uses of the same item; the rule only
            // picks recipes where that is positive.
            const each = try recipe.perMinute(try netPerCycle(recipe, output.item));
            const needed = try shortfall.div(each);
            if (needed.order(machines) == .gt) machines = needed;
        }
        if (!machines.isPositive()) continue;
        for (recipe.inputs) |input| used[input.item] = try used[input.item].add(try machines.mul(try recipe.perMinute(input.amount)));
        for (recipe.outputs) |output| {
            const amount = try machines.mul(try recipe.perMinute(output.amount));
            // An exported byproduct leaves: nothing here uses it.
            const source = d.sources[output.item];
            const byproduct = !(source == .recipe and source.recipe == recipe_index);
            if (byproduct and d.leaves(output.item)) {
                left[output.item] = try left[output.item].add(amount);
            } else {
                made[output.item] = try made[output.item].add(amount);
            }
        }
        try runs.append(arena, .{ .recipe = recipe_index, .machines = machines });
    }

    var imports: std.ArrayList(ItemRate) = .empty;
    var surplus: std.ArrayList(ItemRate) = .empty;
    var exported: std.ArrayList(ItemRate) = .empty;
    for (made, used, left, 0..) |made_rate, used_rate, left_rate, item| {
        if (left_rate.isPositive()) try exported.append(arena, .{ .item = @intCast(item), .per_minute = left_rate });
        // An exported byproduct is surplus even when the item is short:
        // the shortfall is taken in.
        if (left_rate.isPositive() and made_rate.order(used_rate) == .lt) {
            try imports.append(arena, .{ .item = @intCast(item), .per_minute = try used_rate.sub(made_rate) });
            try surplus.append(arena, .{ .item = @intCast(item), .per_minute = left_rate });
            continue;
        }
        const net = try (try made_rate.add(left_rate)).sub(used_rate);
        switch (net.order(.zero)) {
            .eq => {},
            .gt => try surplus.append(arena, .{ .item = @intCast(item), .per_minute = net }),
            // A shortfall left after every recipe ran is only ever a raw,
            // unmade, or imported item: every other item's default recipe
            // covered it.
            .lt => try imports.append(arena, .{ .item = @intCast(item), .per_minute = try net.neg() }),
        }
    }
    return .{
        .runs = try runs.toOwnedSlice(arena),
        .imports = try imports.toOwnedSlice(arena),
        .surplus = try surplus.toOwnedSlice(arena),
        .exported = try exported.toOwnedSlice(arena),
    };
}

fn listedBefore(amounts: []const catalog.Amount, position: usize, item: ItemIndex) bool {
    for (amounts[0..position]) |amount| if (amount.item == item) return true;
    return false;
}

/// How much of `item` a recipe makes per cycle, less what it uses.
fn netPerCycle(recipe: catalog.Recipe, item: ItemIndex) Rational.Error!Rational {
    return (try totalOf(recipe.outputs, item)).sub(try totalOf(recipe.inputs, item));
}

fn totalOf(amounts: []const catalog.Amount, item: ItemIndex) Rational.Error!Rational {
    var total = Rational.zero;
    for (amounts) |amount| {
        if (amount.item == item) total = try total.add(amount.amount);
    }
    return total;
}

const testing = std.testing;

/// A small world with every role and every tier: items and recipes sorted
/// by key, every cycle 60 s, so per cycle is per minute.
const Fixture = struct {
    fn item(key: []const u8, raw: bool) catalog.Item {
        return .{ .key = key, .name = key, .description = "", .form = .solid, .raw = raw, .sink_points = null };
    }

    fn amount(item_index: ItemIndex, n: i64) catalog.Amount {
        return .{ .item = item_index, .amount = .int(n) };
    }

    fn recipe(key: []const u8, machine: catalog.MachineIndex, inputs: []const catalog.Amount, outputs: []const catalog.Amount) catalog.Recipe {
        return .{
            .key = key,
            .name = key,
            .machine = machine,
            .duration = .int(60),
            .inputs = inputs,
            .outputs = outputs,
            .alternate = std.mem.startsWith(u8, key, "Recipe_Alternate_"),
            .power = null,
        };
    }

    const canister = 0;
    const fuel = 1;
    const gift = 2;
    const ingot = 3;
    const oil = 4;
    const ore = 5;
    const ornament = 6;
    const packaged = 7;
    const plastic = 8;
    const plate = 9;
    const residue = 10;

    const items = [_]catalog.Item{
        item("Desc_Canister_C", false), item("Desc_Fuel_C", false),     item("Desc_Gift_C", false),
        item("Desc_Ingot_C", false),    item("Desc_Oil_C", true),       item("Desc_Ore_C", true),
        item("Desc_Ornament_C", false), item("Desc_Packaged_C", false), item("Desc_Plastic_C", false),
        item("Desc_Plate_C", false),    item("Desc_Residue_C", false),
    };

    const machines = [_]catalog.Machine{
        .{ .key = "Build_Constructor_C", .name = "Constructor", .description = "", .power = .int(4), .kind = .{ .manufacturer = .{ .variable_power = false } } },
        .{ .key = packager, .name = "Packager", .description = "", .power = .int(10), .kind = .{ .manufacturer = .{ .variable_power = false } } },
    };

    const recipes = [_]catalog.Recipe{
        recipe("Recipe_Alternate_Plate_C", 0, &.{amount(ore, 2)}, &.{amount(plate, 1)}),
        recipe("Recipe_Canister_C", 0, &.{amount(plastic, 1)}, &.{amount(canister, 2)}),
        recipe("Recipe_Fuel_C", 1, &.{ amount(fuel, 2), amount(canister, 2) }, &.{amount(packaged, 2)}),
        recipe("Recipe_Ingot_C", 0, &.{amount(ore, 1)}, &.{amount(ingot, 1)}),
        recipe("Recipe_LiquidFuel_C", 0, &.{amount(oil, 3)}, &.{amount(fuel, 2)}),
        recipe("Recipe_Ore_Oil_C", 0, &.{amount(oil, 1)}, &.{amount(ore, 1)}),
        recipe("Recipe_Ornament_C", 0, &.{amount(gift, 1)}, &.{amount(ornament, 1)}),
        recipe("Recipe_Plastic_C", 0, &.{amount(oil, 3)}, &.{ amount(plastic, 2), amount(residue, 1) }),
        recipe("Recipe_Plate_C", 0, &.{amount(ingot, 3)}, &.{amount(plate, 2)}),
        recipe("Recipe_ResidualFuel_C", 0, &.{amount(residue, 6)}, &.{amount(fuel, 4)}),
        recipe("Recipe_UnpackageFuel_C", 1, &.{amount(packaged, 2)}, &.{ amount(fuel, 2), amount(canister, 2) }),
    };

    fn catalogWith(arena: Allocator, recipe_list: []const catalog.Recipe) !Catalog {
        return Catalog.init(arena, &items, recipe_list, &machines);
    }
};

fn recipeKey(c: Catalog, index: RecipeIndex) []const u8 {
    return c.recipes[index].key;
}

test "roles come from machine, shape, name, and the event seed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try Fixture.catalogWith(arena.allocator(), &Fixture.recipes);
    try testing.expectEqualSlices(Role, &.{
        .production, .production, .packaging,  .production,         .production,  .conversion,
        .event,      .production, .production, .byproduct_recovery, .unpackaging,
    }, try roles(arena.allocator(), c));
}

test "every item gets a source by the stated rule" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try Fixture.catalogWith(arena.allocator(), &Fixture.recipes);
    var diagnostic: Defaults.Diagnostic = .{};
    const d = try Defaults.init(arena.allocator(), c, &diagnostic);
    const F = Fixture;
    const Expected = struct { ItemIndex, []const u8 };
    const expected = [_]Expected{
        .{ F.canister, "Recipe_Canister_C" },
        // Not byproduct recovery, not unpackaging.
        .{ F.fuel, "Recipe_LiquidFuel_C" },
        .{ F.ingot, "Recipe_Ingot_C" },
        .{ F.ornament, "Recipe_Ornament_C" },
        // Packaging is the only way to make a packaged item.
        .{ F.packaged, "Recipe_Fuel_C" },
        .{ F.plastic, "Recipe_Plastic_C" },
        // The standard recipe, not the alternate.
        .{ F.plate, "Recipe_Plate_C" },
        // Tier b: its byproduct source.
        .{ F.residue, "Recipe_Plastic_C" },
    };
    for (expected) |entry| try testing.expectEqualStrings(entry[1], recipeKey(c, d.sources[entry[0]].recipe));
    // A converter can make ore, but ore is extracted.
    try testing.expectEqual(Source.raw, d.sources[F.ore]);
    try testing.expectEqual(Source.raw, d.sources[F.oil]);
    try testing.expectEqual(Source.unmade, d.sources[F.gift]);
    // Plastic makes two items by default and is listed once.
    try testing.expectEqual(@as(usize, 7), d.order.len);
    try testing.expectEqualSlices(ItemIndex, &.{ F.plastic, F.residue }, try d.defaultFor(arena.allocator(), 7));
}

test "the resolution order puts users and byproduct makers first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try Fixture.catalogWith(arena.allocator(), &Fixture.recipes);
    var diagnostic: Defaults.Diagnostic = .{};
    const d = try Defaults.init(arena.allocator(), c, &diagnostic);
    const position = try arena.allocator().alloc(usize, c.recipes.len);
    for (d.order, 0..) |recipe, index| position[recipe] = index;
    for (d.order) |a| {
        var iterator = Defaults.after(c, d.sources, a);
        while (iterator.next()) |b| try testing.expect(position[a] < position[b]);
    }
}

test "a resolution balances and nets byproducts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try Fixture.catalogWith(a, &Fixture.recipes);
    var diagnostic: Defaults.Diagnostic = .{};
    const d = try Defaults.init(a, c, &diagnostic);
    const F = Fixture;

    // 2 packaged fuel: 1 Packager, 1 canister maker (1 plastic), half a
    // plastic refinery (1.5 oil, half a residue over), 1 fuel refinery
    // (3 oil).
    const packaged = try resolve(a, c, d, F.packaged, .int(2));
    const Expected = struct { []const u8, Rational };
    const runs = [_]Expected{
        .{ "Recipe_Fuel_C", .one },
        .{ "Recipe_Canister_C", .one },
        .{ "Recipe_LiquidFuel_C", .one },
        .{ "Recipe_Plastic_C", try .init(1, 2) },
    };
    try testing.expectEqual(runs.len, packaged.runs.len);
    for (runs) |want| {
        const run = for (packaged.runs) |run| {
            if (std.mem.eql(u8, recipeKey(c, run.recipe), want[0])) break run;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(want[1], run.machines);
    }
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.oil, .per_minute = try .init(9, 2) }}, packaged.imports);
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.residue, .per_minute = try .init(1, 2) }}, packaged.surplus);

    // Residue and plastic together: the plastic's residue covers the
    // residue, so one recipe runs for both, at the larger need.
    const residue = try resolve(a, c, d, F.residue, .int(1));
    try testing.expectEqual(@as(usize, 1), residue.runs.len);
    try testing.expectEqual(Rational.one, residue.runs[0].machines);
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.plastic, .per_minute = .int(2) }}, residue.surplus);

    // A raw or unmade target is imported as is.
    const gift = try resolve(a, c, d, F.gift, .int(3));
    try testing.expectEqual(@as(usize, 0), gift.runs.len);
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.gift, .per_minute = .int(3) }}, gift.imports);
}

test "an exported byproduct leaves, and its default recipe makes what is used" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    // An ornament makes an ingot on the side; plates use ingots.
    const c = try F.catalogWith(a, &.{
        F.recipe("Recipe_Ingot_C", 0, &.{F.amount(F.ore, 1)}, &.{F.amount(F.ingot, 1)}),
        F.recipe("Recipe_Ornament_C", 0, &.{F.amount(F.gift, 1)}, &.{ F.amount(F.ornament, 1), F.amount(F.ingot, 1) }),
        F.recipe("Recipe_Plate_C", 0, &.{F.amount(F.ingot, 3)}, &.{F.amount(F.plate, 2)}),
    });
    var diagnostic: Defaults.Diagnostic = .{};
    var d = try Defaults.init(a, c, &diagnostic);
    const targets: []const ItemRate = &.{ .{ .item = F.ornament, .per_minute = .int(3) }, .{ .item = F.plate, .per_minute = .int(2) } };

    // Recycled: the ornaments' 3 ingots cover the plates, and no ore comes in.
    const recycled = try goals(a, c, d, targets);
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.gift, .per_minute = .int(3) }}, recycled.imports);
    try testing.expectEqualSlices(ItemRate, &.{}, recycled.surplus);

    // Exported: the 3 ingots leave, and 3 more are smelted from ore.
    const handling = try a.alloc(Handling, c.items.len);
    @memset(handling, .{});
    handling[F.ingot] = .{ .recycle = false, .@"export" = true };
    d.handling = handling;
    const out = try goals(a, c, d, targets);
    try testing.expectEqualSlices(ItemRate, &.{ .{ .item = F.gift, .per_minute = .int(3) }, .{ .item = F.ore, .per_minute = .int(3) } }, out.imports);
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.ingot, .per_minute = .int(3) }}, out.surplus);
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.ingot, .per_minute = .int(3) }}, out.exported);
    try testing.expectEqualSlices(ItemRate, &.{}, recycled.exported);
}

test "an imported item is taken in, not made, and its byproducts elsewhere still count" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    const c = try F.catalogWith(a, &.{
        F.recipe("Recipe_Ingot_C", 0, &.{F.amount(F.ore, 1)}, &.{F.amount(F.ingot, 1)}),
        F.recipe("Recipe_Ornament_C", 0, &.{F.amount(F.gift, 1)}, &.{ F.amount(F.ornament, 1), F.amount(F.ingot, 1) }),
        F.recipe("Recipe_Plate_C", 0, &.{F.amount(F.ingot, 3)}, &.{F.amount(F.plate, 2)}),
    });
    var diagnostic: Defaults.Diagnostic = .{};
    var d = try Defaults.init(a, c, &diagnostic);
    const imported = try a.alloc(bool, c.items.len);
    @memset(imported, false);
    imported[F.ingot] = true;
    d.imported = imported;

    // 2 plates take 3 ingots, all imported: no smelter runs, no ore.
    const plates = try resolve(a, c, d, F.plate, .int(2));
    try testing.expectEqual(@as(usize, 1), plates.runs.len);
    try testing.expectEqualSlices(ItemRate, &.{.{ .item = F.ingot, .per_minute = .int(3) }}, plates.imports);

    // With ornaments, their ingots on the side still feed the plates, and
    // only the rest is imported.
    const both = try goals(a, c, d, &.{ .{ .item = F.ornament, .per_minute = .int(1) }, .{ .item = F.plate, .per_minute = .int(2) } });
    try testing.expectEqualSlices(ItemRate, &.{ .{ .item = F.gift, .per_minute = .int(1) }, .{ .item = F.ingot, .per_minute = .int(2) } }, both.imports);
    for (both.runs) |run| try testing.expect(!std.mem.eql(u8, recipeKey(c, run.recipe), "Recipe_Ingot_C"));
}

test "an unsettled choice and a loop are errors that name the item" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    var diagnostic: Defaults.Diagnostic = .{};

    // A second standard plate recipe, and no preference.
    var two_plates = Fixture.recipes;
    two_plates[0].alternate = false;
    try testing.expectError(error.Ambiguous, Defaults.init(a, try Fixture.catalogWith(a, &two_plates), &diagnostic));
    try testing.expectEqual(@as(ItemIndex, F.plate), diagnostic.item);

    // Ingot from plate and plate from ingot. Canisters, which the ingot
    // also uses, wait on the loop without being in it: the error names an
    // item on the loop, not them.
    var loop = Fixture.recipes;
    loop[3] = Fixture.recipe("Recipe_Ingot_C", 0, &.{ Fixture.amount(F.plate, 1), Fixture.amount(F.canister, 1) }, &.{Fixture.amount(F.ingot, 1)});
    diagnostic = .{};
    try testing.expectError(error.Loop, Defaults.init(a, try Fixture.catalogWith(a, &loop), &diagnostic));
    try testing.expect(diagnostic.item == F.ingot or diagnostic.item == F.plate);

    // A recipe that gives back what it uses cannot be a default.
    var no_net = Fixture.recipes;
    no_net[1] = Fixture.recipe("Recipe_Canister_C", 0, &.{Fixture.amount(F.canister, 2)}, &.{Fixture.amount(F.canister, 2)});
    diagnostic = .{};
    try testing.expectError(error.NoDefault, Defaults.init(a, try Fixture.catalogWith(a, &no_net), &diagnostic));
    try testing.expectEqual(@as(ItemIndex, F.canister), diagnostic.item);

    // Fuel only from unpackaging and recovery: made, but no default.
    var no_default = Fixture.recipes;
    no_default[4] = Fixture.recipe("Recipe_LiquidFuel_C", 0, &.{Fixture.amount(F.oil, 3)}, &.{Fixture.amount(F.plastic, 2)});
    diagnostic = .{};
    try testing.expectError(error.NoDefault, Defaults.init(a, try Fixture.catalogWith(a, &no_default), &diagnostic));
    try testing.expectEqual(@as(ItemIndex, F.fuel), diagnostic.item);
}

test "a preference whose recipe is gone is an error, not a silent pick" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Heavy Oil Residue is preferred from Recipe_Rubber_C, which this world
    // does not have.
    const items = [_]catalog.Item{ Fixture.item("Desc_HeavyOilResidue_C", false), Fixture.item("Desc_Oil_C", true) };
    const recipes = [_]catalog.Recipe{Fixture.recipe("Recipe_Plastic_C", 0, &.{Fixture.amount(1, 3)}, &.{Fixture.amount(0, 1)})};
    const c: Catalog = try .init(a, &items, &recipes, &Fixture.machines);
    var diagnostic: Defaults.Diagnostic = .{};
    try testing.expectError(error.StalePreference, Defaults.init(a, c, &diagnostic));
    try testing.expectEqual(@as(ItemIndex, 0), diagnostic.item);
}

test "a recipe that uses some of what it makes runs on its net output" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    // Canisters: 1 canister and 1 plastic make 3 canisters, 2 net.
    var reuse = Fixture.recipes;
    reuse[1] = Fixture.recipe("Recipe_Canister_C", 0, &.{ Fixture.amount(F.canister, 1), Fixture.amount(F.plastic, 1) }, &.{Fixture.amount(F.canister, 3)});
    const c = try Fixture.catalogWith(a, &reuse);
    var diagnostic: Defaults.Diagnostic = .{};
    const d = try Defaults.init(a, c, &diagnostic);
    const r = try resolve(a, c, d, F.canister, .int(4));
    try testing.expectEqual(Rational.int(2), r.runs[0].machines);
    try expectBalanced(a, c, d, r, F.canister, .int(4));
    try testing.expectError(error.NotPositive, resolve(a, c, d, F.canister, .zero));
}

test "an event recipe's ordinary byproduct does not spread the event" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = Fixture;
    // The ornament recipe also gives an ingot, which a standard recipe
    // makes too: plates stay production.
    var spread = Fixture.recipes;
    spread[6] = Fixture.recipe("Recipe_Ornament_C", 0, &.{Fixture.amount(F.gift, 1)}, &.{ Fixture.amount(F.ornament, 1), Fixture.amount(F.ingot, 1) });
    const r = try roles(a, try Fixture.catalogWith(a, &spread));
    try testing.expectEqual(Role.event, r[6]);
    try testing.expectEqual(Role.production, r[8]);
}

test "random targets and rates always balance" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try Fixture.catalogWith(a, &Fixture.recipes);
    var diagnostic: Defaults.Diagnostic = .{};
    const d = try Defaults.init(a, c, &diagnostic);
    var prng: std.Random.DefaultPrng = .init(0x5eed_0003);
    const random = prng.random();
    for (0..2000) |_| {
        const target = random.uintLessThan(ItemIndex, @intCast(c.items.len));
        const rate = try Rational.init(random.intRangeAtMost(i64, 1, 1000), random.intRangeAtMost(i64, 1, 60));
        try expectBalanced(a, c, d, try resolve(a, c, d, target, rate), target, rate);
    }
}

test "random sets of goals balance, and a goal split in two resolves as one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try Fixture.catalogWith(a, &Fixture.recipes);
    var diagnostic: Defaults.Diagnostic = .{};
    const d = try Defaults.init(a, c, &diagnostic);
    var prng: std.Random.DefaultPrng = .init(0x5eed_0004);
    const random = prng.random();
    for (0..2000) |_| {
        var targets: [3]ItemRate = undefined;
        const n = random.intRangeAtMost(usize, 1, targets.len);
        for (targets[0..n]) |*target| target.* = .{
            .item = random.uintLessThan(ItemIndex, @intCast(c.items.len)),
            .per_minute = try Rational.init(random.intRangeAtMost(i64, 1, 1000), random.intRangeAtMost(i64, 1, 60)),
        };
        const r = try goals(a, c, d, targets[0..n]);
        try expectGoalsBalanced(a, c, d, r, targets[0..n]);
        // Twice the goals, twice every run: the set scales as one.
        var doubled: [3]ItemRate = undefined;
        for (targets[0..n], doubled[0..n]) |target, *twice| twice.* = .{ .item = target.item, .per_minute = try target.per_minute.mul(.int(2)) };
        const r2 = try goals(a, c, d, doubled[0..n]);
        try testing.expectEqual(r.runs.len, r2.runs.len);
        for (r.runs, r2.runs) |run, run2| {
            try testing.expectEqual(run.recipe, run2.recipe);
            try testing.expectEqual(try run.machines.mul(.int(2)), run2.machines);
        }
        // One goal split into two rates of the same item is that goal.
        const half = try targets[0].per_minute.div(.int(2));
        const split = try goals(a, c, d, &.{ .{ .item = targets[0].item, .per_minute = half }, .{ .item = targets[0].item, .per_minute = half } });
        const whole = try resolve(a, c, d, targets[0].item, targets[0].per_minute);
        try testing.expectEqualDeep(whole, split);
    }
}

test "property: supply already made covers its share, and what each run made is the rest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try Fixture.catalogWith(a, &Fixture.recipes);
    var diagnostic: Defaults.Diagnostic = .{};
    const d = try Defaults.init(a, c, &diagnostic);
    var prng: std.Random.DefaultPrng = .init(0x5eed_0005);
    const random = prng.random();
    for (0..2000) |_| {
        const target: ItemRate = .{
            .item = random.uintLessThan(ItemIndex, @intCast(c.items.len)),
            .per_minute = try Rational.init(random.intRangeAtMost(i64, 1, 1000), random.intRangeAtMost(i64, 1, 60)),
        };
        // The goal itself as supply: nothing runs, nothing comes in.
        const done = try goalsWith(a, c, d, &.{target}, &.{target});
        try testing.expectEqual(@as(usize, 0), done.runs.len + done.imports.len + done.surplus.len);
        // Some of one run's outputs as supply: it balances with the supply
        // counted as made, and no run grows.
        const r = try goals(a, c, d, &.{target});
        if (r.runs.len == 0) continue;
        const run = r.runs[random.uintLessThan(usize, r.runs.len)];
        const share = try Rational.init(random.intRangeAtMost(i64, 1, 4), 4);
        var supply: std.ArrayList(ItemRate) = .empty;
        const recipe = c.recipes[run.recipe];
        for (recipe.outputs) |output| {
            if (listedBefore(recipe.outputs, 0, output.item)) continue;
            try supply.append(a, .{ .item = output.item, .per_minute = try (try run.machines.mul(share)).mul(try recipe.perMinute(output.amount)) });
        }
        const rest = try goalsWith(a, c, d, &.{target}, supply.items);
        // Balance with the supply as an import of any item.
        const net = try a.alloc(Rational, c.items.len);
        @memset(net, .zero);
        net[target.item] = try net[target.item].sub(target.per_minute);
        for (supply.items) |given| net[given.item] = try net[given.item].add(given.per_minute);
        for (rest.runs) |other| {
            const used = c.recipes[other.recipe];
            for (used.inputs) |input| net[input.item] = try net[input.item].sub(try other.machines.mul(try used.perMinute(input.amount)));
            for (used.outputs) |output| net[output.item] = try net[output.item].add(try other.machines.mul(try used.perMinute(output.amount)));
            for (r.runs) |before| {
                if (before.recipe == other.recipe) try testing.expect(other.machines.order(before.machines) != .gt);
            }
        }
        for (rest.imports) |import| net[import.item] = try net[import.item].add(import.per_minute);
        for (rest.surplus) |extra| net[extra.item] = try net[extra.item].sub(extra.per_minute);
        for (net) |value| try testing.expect(value.isZero());
    }
}

/// Checks a resolution against its contract from the outside: every item
/// balances, every rate is positive, and only raw or unmade items are
/// imported. Public so the real-data tests use the same check.
pub fn expectBalanced(arena: Allocator, c: Catalog, d: Defaults, r: Resolution, target: ItemIndex, per_minute: Rational) !void {
    return expectGoalsBalanced(arena, c, d, r, &.{.{ .item = target, .per_minute = per_minute }});
}

/// `expectBalanced` for a resolution of several goals.
pub fn expectGoalsBalanced(arena: Allocator, c: Catalog, d: Defaults, r: Resolution, targets: []const ItemRate) !void {
    const net = try arena.alloc(Rational, c.items.len);
    @memset(net, .zero);
    for (targets) |target| net[target.item] = try net[target.item].sub(target.per_minute);
    for (r.runs) |run| {
        try testing.expect(run.machines.isPositive());
        const recipe = c.recipes[run.recipe];
        for (recipe.inputs) |input| net[input.item] = try net[input.item].sub(try run.machines.mul(try recipe.perMinute(input.amount)));
        for (recipe.outputs) |output| net[output.item] = try net[output.item].add(try run.machines.mul(try recipe.perMinute(output.amount)));
    }
    for (r.imports) |import| {
        try testing.expect(import.per_minute.isPositive());
        try testing.expect(d.sources[import.item] != .recipe);
        net[import.item] = try net[import.item].add(import.per_minute);
    }
    for (r.surplus) |extra| {
        try testing.expect(extra.per_minute.isPositive());
        net[extra.item] = try net[extra.item].sub(extra.per_minute);
    }
    for (net) |value| try testing.expect(value.isZero());
}
