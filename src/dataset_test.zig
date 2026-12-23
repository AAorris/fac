//! Invariants of the real data fac ships: the IR in `src/data/fac.zon`,
//! compiled in (ROADMAP.md Q1.3). A game or map update that breaks one fails
//! here first, and the fix is a deliberate change to fac or to this file,
//! never a silent one.

const std = @import("std");
const fac = @import("fac");
const dataset = @import("dataset").dataset;
const Rational = fac.Rational;

const testing = std.testing;

fn decodeDataset(arena: std.mem.Allocator) !fac.catalog.Catalog {
    var c = try fac.catalog.Catalog.init(arena, dataset.items, dataset.recipes, dataset.machines);
    c.schematics = dataset.schematics;
    return c;
}

fn decodeMap(_: std.mem.Allocator, _: fac.catalog.Catalog) !fac.catalog.Map {
    return dataset.map;
}

test "the IR is sorted by key, as every catalog index assumes" {
    inline for (.{ dataset.items, dataset.recipes, dataset.machines }) |list| {
        for (list[1..], list[0 .. list.len - 1]) |current, previous| {
            try testing.expect(std.mem.lessThan(u8, previous.key, current.key));
        }
    }
    for (dataset.map.nodes[1..], dataset.map.nodes[0 .. dataset.map.nodes.len - 1]) |current, previous| {
        try testing.expect(std.mem.lessThan(u8, previous.id, current.id));
    }
}

fn schematicNamed(key: []const u8) !fac.catalog.Schematic {
    const index = fac.catalog.indexOfKey(fac.catalog.Schematic, dataset.schematics, key) orelse {
        std.debug.print("no schematic {s}\n", .{key});
        return error.TestUnexpectedResult;
    };
    return dataset.schematics[index];
}

test "unlocks: the IR's schematics are sorted, and every index points into them" {
    const schematics = dataset.schematics;
    try testing.expect(schematics.len > 0);
    for (schematics[1..], schematics[0 .. schematics.len - 1]) |current, previous| {
        try testing.expect(std.mem.lessThan(u8, previous.key, current.key));
    }
    for (schematics) |schematic| {
        try testing.expect(schematic.tier <= 9);
        for (schematic.granted_by) |index| try testing.expect(index < schematics.len);
        for (schematic.requires) |requirement| {
            try testing.expect(requirement.schematics.len > 0);
            for (requirement.schematics) |index| try testing.expect(index < schematics.len);
        }
    }
    // Every recipe fac plans and every machine it builds is unlocked by
    // something the game sells or grants.
    for (dataset.recipes) |recipe| try testing.expect(recipe.unlocked_by.len > 0);
    for (dataset.machines) |machine| try testing.expect(machine.unlocked_by.len > 0);
    inline for (.{ dataset.belts, dataset.pipes }) |transports| {
        for (transports) |transport| try testing.expect(transport.unlocked_by.len > 0);
    }
}

test "unlocks: each machine is unlocked where the game says, as fac's own table has it" {
    // `catalog.machine_unlocks`, read by hand from the official wiki, is what
    // the planner uses today. It must say what docs.json says: one HUB
    // upgrade or milestone per machine, its tier, and its name. A game update
    // that moves a machine fails here until the table follows.
    for (dataset.machines) |machine| {
        const owned = fac.catalog.unlockOf(machine.key) orelse {
            std.debug.print("no row in machine_unlocks for {s}\n", .{machine.key});
            return error.TestUnexpectedResult;
        };
        try testing.expectEqual(@as(usize, 1), machine.unlocked_by.len);
        const schematic = dataset.schematics[machine.unlocked_by[0]];
        try testing.expect(schematic.kind == .hub or schematic.kind == .milestone);
        try testing.expectEqual(owned.tier, schematic.tier);
        try testing.expectEqualStrings(owned.milestone, schematic.name);
    }
    // Spot checks, read from docs.json (game data of 2026-11-27).
    const assembler = dataset.schematics[dataset.machines[fac.catalog.indexOfKey(fac.catalog.Machine, dataset.machines, "Build_AssemblerMk1_C").?].unlocked_by[0]];
    try testing.expectEqualStrings("Schematic_2-1_C", assembler.key);
    try testing.expect(assembler.kind == .milestone and assembler.tier == 2);
    const smelter = dataset.schematics[dataset.machines[fac.catalog.indexOfKey(fac.catalog.Machine, dataset.machines, "Build_SmelterMk1_C").?].unlocked_by[0]];
    try testing.expect(smelter.kind == .hub and smelter.tier == 0);
    try testing.expectEqualStrings("HUB Upgrade 2", smelter.name);
}

test "unlocks: belts and pipes are the tiers fac owns, unlocked where the game says" {
    // The rates fac's planner uses (`catalog.belt_per_minute`, `pipe_per_
    // minute`) must be the game's: a game update that changes them fails
    // here until those tables follow.
    var buffer: [16]Rational = undefined;
    const belts = fac.catalog.progressionRates(dataset.belts, dataset.schematics, &buffer).?;
    try testing.expectEqual(fac.catalog.belt_per_minute.len, belts.len);
    for (fac.catalog.belt_per_minute, belts) |owned, rate| try testing.expectEqual(Rational.int(owned), rate);
    const pipes = fac.catalog.progressionRates(dataset.pipes, dataset.schematics, &buffer).?;
    try testing.expectEqual(fac.catalog.pipe_per_minute.len, pipes.len);
    for (fac.catalog.pipe_per_minute, pipes) |owned, rate| try testing.expectEqual(Rational.int(owned), rate);

    // The milestone tier that unlocks each Mk.
    const Row = struct { []const u8, u8 };
    for ([_]Row{
        .{ "Build_ConveyorBeltMk1_C", 0 }, .{ "Build_ConveyorBeltMk2_C", 2 }, .{ "Build_ConveyorBeltMk3_C", 4 },
        .{ "Build_ConveyorBeltMk4_C", 5 }, .{ "Build_ConveyorBeltMk5_C", 7 }, .{ "Build_ConveyorBeltMk6_C", 9 },
    }, dataset.belts) |row, belt| {
        try testing.expectEqualStrings(row[0], belt.key);
        try testing.expectEqual(row[1], dataset.schematics[belt.unlocked_by[0]].tier);
    }
    const pipe_mk1 = dataset.pipes[fac.catalog.indexOfKey(fac.catalog.Transport, dataset.pipes, "Build_Pipeline_C").?];
    try testing.expectEqual(@as(u8, 3), dataset.schematics[pipe_mk1.unlocked_by[0]].tier);
    const pipe_mk2 = dataset.pipes[fac.catalog.indexOfKey(fac.catalog.Transport, dataset.pipes, "Build_PipelineMK2_C").?];
    try testing.expectEqual(@as(u8, 6), dataset.schematics[pipe_mk2.unlocked_by[0]].tier);
}

test "unlocks: a recipe the game grants behind two purchases" {
    // Alternate: Compacted Coal is unlocked by the Compacted Coal research in
    // the MAM, and again by a schematic that research grants, which needs
    // both the Coal Power milestone and the Sulfur research bought.
    const recipe = dataset.recipes[fac.catalog.indexOfKey(fac.catalog.Recipe, dataset.recipes, "Recipe_Alternate_EnrichedCoal_C").?];
    try testing.expectEqual(@as(usize, 2), recipe.unlocked_by.len);
    const research = dataset.schematics[recipe.unlocked_by[0]];
    try testing.expectEqualStrings("Research_Sulfur_CompactedCoal_C", research.key);
    try testing.expect(research.kind == .mam);
    const schematic = dataset.schematics[recipe.unlocked_by[1]];
    try testing.expectEqualStrings("Schematic_Alternate_EnrichedCoal_C", schematic.key);
    try testing.expectEqual(fac.catalog.SchematicKind.custom, schematic.kind);
    try testing.expectEqual(@as(usize, 1), schematic.granted_by.len);
    try testing.expectEqualStrings("Research_Sulfur_CompactedCoal_C", dataset.schematics[schematic.granted_by[0]].key);
    try testing.expectEqual(@as(usize, 1), schematic.requires.len);
    try testing.expect(schematic.requires[0].all);
    try testing.expectEqual(@as(usize, 2), schematic.requires[0].schematics.len);
    // Members are in key order.
    try testing.expectEqualStrings("Research_Sulfur_0_C", dataset.schematics[schematic.requires[0].schematics[0]].key);
    try testing.expectEqualStrings("Schematic_3-1_C", dataset.schematics[schematic.requires[0].schematics[1]].key);
    const coal_power = try schematicNamed("Schematic_3-1_C");
    try testing.expectEqualStrings("Coal Power", coal_power.name);
    try testing.expect(coal_power.kind == .milestone and coal_power.tier == 3);
}

test "every machine has a size, and every size names a machine" {
    for (dataset.machines) |machine| {
        const size = fac.catalog.sizeOf(machine.key) orelse {
            std.debug.print("no size for {s}\n", .{machine.key});
            return error.TestUnexpectedResult;
        };
        // Positive, and in whole meters or halves, as the wiki gives them.
        inline for (.{ size.width_cm, size.length_cm, size.height_cm }) |cm| {
            try testing.expect(cm > 0);
            try testing.expectEqual(@as(u32, 0), cm % 50);
        }
    }
    for (fac.catalog.machine_sizes) |row| {
        try testing.expect(fac.catalog.indexOfKey(fac.catalog.Machine, dataset.machines, row.key) != null);
    }
    try testing.expectEqual(dataset.machines.len, fac.catalog.machine_sizes.len);
}

test "every machine has a box, centred exactly on its point" {
    const space = fac.space;
    var layout: [dataset.machines.len]space.Placement = undefined;
    for (&layout, 0..) |*p, i| p.* = .{ .machine = @intCast(i), .at = .zero, .yaw = @fromBackingInt(@intCast(i % 4)) };
    const boxes = try space.boxes(testing.allocator, dataset.machines, &layout);
    defer testing.allocator.free(boxes);
    for (boxes) |box| {
        try testing.expectEqual(-box.min.x, box.max.x);
        try testing.expectEqual(-box.min.y, box.max.y);
        try testing.expectEqual(@as(i64, 0), box.min.z);
    }
}

fn itemIndex(c: fac.catalog.Catalog, key: []const u8) !fac.catalog.ItemIndex {
    return fac.catalog.indexOfKey(fac.catalog.Item, c.items, key) orelse error.TestUnexpectedResult;
}

test "the map has every node of bootstrap/mapdata.json, by resource and purity" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeDataset(arena.allocator());
    const map = try decodeMap(arena.allocator(), c);
    // Counts for mapdata.json version 1796743281. Change them only together
    // with that file, after reading what changed on the map.
    try testing.expectEqualStrings("1796743281", map.version);
    try testing.expectEqual(@as(usize, 459 + 118), map.nodes.len);
    try testing.expectEqual(@as(usize, 17), map.wells.len);
    const Expected = struct { []const u8, fac.catalog.Site, fac.catalog.PurityCounts };
    const expected = [_]Expected{
        .{ "Desc_OreIron_C", .node, .{ .impure = 39, .normal = 42, .pure = 46 } },
        .{ "Desc_OreCopper_C", .node, .{ .impure = 13, .normal = 29, .pure = 13 } },
        .{ "Desc_Stone_C", .node, .{ .impure = 15, .normal = 50, .pure = 29 } },
        .{ "Desc_Coal_C", .node, .{ .impure = 15, .normal = 31, .pure = 16 } },
        .{ "Desc_OreGold_C", .node, .{ .impure = 0, .normal = 9, .pure = 8 } },
        .{ "Desc_LiquidOil_C", .node, .{ .impure = 10, .normal = 12, .pure = 8 } },
        .{ "Desc_Sulfur_C", .node, .{ .impure = 6, .normal = 5, .pure = 5 } },
        .{ "Desc_OreBauxite_C", .node, .{ .impure = 5, .normal = 6, .pure = 6 } },
        .{ "Desc_RawQuartz_C", .node, .{ .impure = 3, .normal = 7, .pure = 7 } },
        .{ "Desc_OreUranium_C", .node, .{ .impure = 3, .normal = 2, .pure = 0 } },
        .{ "Desc_SAM_C", .node, .{ .impure = 10, .normal = 6, .pure = 3 } },
        .{ "Desc_NitrogenGas_C", .well, .{ .impure = 2, .normal = 7, .pure = 36 } },
        .{ "Desc_LiquidOil_C", .well, .{ .impure = 8, .normal = 6, .pure = 4 } },
        .{ "Desc_Water_C", .well, .{ .impure = 7, .normal = 12, .pure = 36 } },
    };
    var total: usize = 0;
    for (expected) |entry| {
        try testing.expectEqual(entry[2], map.count(try itemIndex(c, entry[0]), entry[1]));
        total += entry[2].total();
    }
    // The table above covers every node.
    try testing.expectEqual(map.nodes.len, total);
}

test "every node lies on the map, and each well's satellites cluster" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeDataset(arena.allocator());
    const map = try decodeMap(arena.allocator(), c);
    // The playable map spans about -3 km to 4.1 km; 5 km bounds it.
    const bound_cm = 5000 * fac.catalog.Position.cm_per_meter;
    for (map.nodes, 0..) |node, index| {
        try testing.expect(@abs(node.position.x) < bound_cm and @abs(node.position.y) < bound_cm);
        // No two nodes share a spot.
        for (map.nodes[index + 1 ..]) |other| {
            try testing.expect(!std.meta.eql(node.position, other.position));
        }
        // A satellite sits within 150 m of every other satellite of its well
        // (64 to 115 m apart on this map).
        const well = node.well orelse continue;
        for (map.nodes) |other| {
            if (other.well != well) continue;
            try testing.expect(node.position.within(other.position, 150 * fac.catalog.Position.cm_per_meter));
        }
    }
}

test "positions match the map players read" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeDataset(arena.allocator());
    const map = try decodeMap(arena.allocator(), c);
    // The stakeholder read this nitrogen node off the map as
    // "-249,899 / -190,381": the map shows the game's own units, x then y.
    const shown: fac.catalog.Position = .{ .x = -249899, .y = -190381, .z = 0 };
    var found: ?fac.catalog.Node = null;
    for (map.nodes) |node| {
        if (node.position.x == shown.x and node.position.y == shown.y) found = node;
    }
    const node = found orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Desc_NitrogenGas_C", c.items[node.resource].key);
    try testing.expectEqual(fac.catalog.Site.well, node.site());
}

test "every node can be worked by an extractor that stands on it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeDataset(arena.allocator());
    const map = try decodeMap(arena.allocator(), c);
    for (map.nodes) |node| {
        try testing.expect(c.items[node.resource].raw);
        const workable = for (c.machines) |machine| {
            if (machine.kind != .extractor) continue;
            const extractor = machine.kind.extractor;
            if (extractor.site == node.site() and std.mem.findScalar(fac.catalog.ItemIndex, extractor.resources, node.resource) != null) break true;
        } else false;
        if (!workable) {
            std.debug.print("no extractor works {s}\n", .{node.id});
            return error.TestUnexpectedResult;
        }
    }
}

test "map capacities match the counts worked by hand" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const map = try decodeMap(a, c);
    const Case = struct { []const u8, []const u8, i64 };
    const cases = [_]Case{
        // 120 per impure, 240 per normal, 480 per pure node: 39, 42, 46.
        .{ "Build_MinerMk3_C", "Desc_OreIron_C", 39 * 120 + 42 * 240 + 46 * 480 },
        .{ "Build_MinerMk1_C", "Desc_OreUranium_C", 3 * 30 + 2 * 60 },
        // 60, 120, 240 m3 per oil node: 10, 12, 8.
        .{ "Build_OilPump_C", "Desc_LiquidOil_C", 10 * 60 + 12 * 120 + 8 * 240 },
        // Well satellites: 30, 60, 120 m3 each: 2, 7, 36 nitrogen.
        .{ "Build_FrackingExtractor_C", "Desc_NitrogenGas_C", 2 * 30 + 7 * 60 + 36 * 120 },
        // A miner cannot work a well, and an oil extractor cannot mine iron.
        .{ "Build_OilPump_C", "Desc_OreIron_C", 0 },
    };
    for (cases) |case| {
        const machine = c.machines[fac.catalog.indexOfKey(fac.catalog.Machine, c.machines, case[0]).?];
        const capacity = (try map.capacity(machine.kind.extractor, try itemIndex(c, case[1]))).?;
        try testing.expectEqual(Rational.int(case[2]), capacity);
    }
    // Water extractors stand on any deep water: no node limits them.
    const pump = c.machines[fac.catalog.indexOfKey(fac.catalog.Machine, c.machines, "Build_WaterPump_C").?];
    try testing.expectEqual(fac.catalog.Site.water, pump.kind.extractor.site);
    try testing.expectEqual(@as(?Rational, null), try map.capacity(pump.kind.extractor, try itemIndex(c, "Desc_Water_C")));
}

test "the dataset decodes to the expected size" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeDataset(arena.allocator());
    // Counts for bootstrap/docs.json (game data of 2026-11-27). Change
    // them only together with docs.json, after reading what changed.
    try testing.expectEqual(@as(usize, 195), c.items.len);
    try testing.expectEqual(@as(usize, 291), c.recipes.len);
    try testing.expectEqual(@as(usize, 17), c.machines.len);
    var raw: usize = 0;
    var alternates: usize = 0;
    for (c.items) |item| raw += @intFromBool(item.raw);
    for (c.recipes) |recipe| alternates += @intFromBool(recipe.alternate);
    try testing.expectEqual(@as(usize, 13), raw);
    try testing.expectEqual(@as(usize, 111), alternates);
}

test "every solid has a stack size, every fluid none, and the counts match the game's" {
    // Stack sizes as SatisfactoryTools' copy of the 1.0 FICSMAS docs.json
    // gives them (data/data1.0-ficsmas.json), the four FICSMAS Data
    // Cartridges as the wiki gives them (1). `zig build ir-check` with
    // bootstrap/ proves them against docs.json.
    var counts: [5]usize = @splat(0);
    const sizes = [_]u32{ 1, 50, 100, 200, 500 };
    var fluids: usize = 0;
    for (dataset.items) |item| {
        if (item.form.isFluid()) {
            try testing.expectEqual(@as(?u32, null), item.stack);
            fluids += 1;
            continue;
        }
        const k = std.mem.indexOfScalar(u32, &sizes, item.stack.?).?;
        counts[k] += 1;
    }
    try testing.expectEqualSlices(usize, &.{ 21, 49, 65, 30, 15 }, &counts);
    try testing.expectEqual(@as(usize, 15), fluids);
    const spot = [_]struct { []const u8, u32 }{
        .{ "Desc_OreIron_C", 100 },
        .{ "Desc_IronPlate_C", 200 },
        .{ "Desc_IronScrew_C", 500 },
        .{ "Desc_IronPlateReinforced_C", 100 },
        .{ "Desc_ModularFrameHeavy_C", 50 },
        .{ "Desc_Computer_C", 50 },
        .{ "Desc_Wire_C", 500 },
        .{ "Desc_XmasDataCartridge1_C", 1 },
    };
    for (spot) |want| {
        const item = for (dataset.items) |it| {
            if (std.mem.eql(u8, it.key, want[0])) break it;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(@as(?u32, want[1]), item.stack);
    }
}

test "every machine has the milestone that unlocks it, and every unlock a machine" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeDataset(arena.allocator());
    for (c.machines, c.unlocks) |machine, unlock| {
        const u = unlock orelse {
            std.debug.print("{s} has no row in catalog.machine_unlocks\n", .{machine.key});
            return error.TestUnexpectedResult;
        };
        try testing.expect(u.tier <= fac.state.max_tier);
    }
    for (fac.catalog.machine_unlocks) |row| {
        if (fac.catalog.indexOfKey(fac.catalog.Machine, c.machines, row.key) == null) {
            std.debug.print("catalog.machine_unlocks names {s}, which the IR does not have\n", .{row.key});
            return error.TestUnexpectedResult;
        }
    }
}

test "every recipe is well formed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeDataset(arena.allocator());
    for (c.recipes) |recipe| {
        try testing.expect(std.mem.startsWith(u8, recipe.key, "Recipe_"));
        try testing.expect(recipe.name.len > 0);
        try testing.expect(recipe.duration.isPositive());
        try testing.expect(recipe.outputs.len > 0);
        const machine = c.machines[recipe.machine];
        try testing.expect(machine.kind == .manufacturer);
        try testing.expectEqual(machine.kind.manufacturer.variable_power, recipe.power != null);
        if (recipe.power) |power| try testing.expect(power.min.order(power.max) != .gt);
        for ([_][]const fac.catalog.Amount{ recipe.inputs, recipe.outputs }) |amounts| {
            for (amounts) |amount| {
                try testing.expect(amount.item < c.items.len);
                try testing.expect(amount.amount.isPositive());
            }
        }
    }
}

test "every raw resource can be extracted, and only raw resources" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeDataset(arena.allocator());
    var extractable = try std.bit_set.Dynamic.initEmpty(arena.allocator(), c.items.len);
    for (c.machines) |machine| switch (machine.kind) {
        .manufacturer => {},
        .extractor => |extractor| {
            try testing.expect((try extractor.perMinute()).isPositive());
            for (extractor.resources) |index| {
                try testing.expect(c.items[index].raw);
                extractable.set(index);
            }
        },
    };
    for (c.items, 0..) |item, index| {
        try testing.expectEqual(item.raw, extractable.isSet(index));
    }
}

test "the inputs no recipe makes are exactly the gathered ones" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeDataset(arena.allocator());
    // Gathered from the world, or made by power plants, which fac does not
    // model yet (ROADMAP.md step 9).
    const expected = [_][]const u8{
        "Desc_Crystal_C",      "Desc_Crystal_mk2_C",    "Desc_Crystal_mk3_C",  "Desc_Gift_C",
        "Desc_HatcherParts_C", "Desc_HogParts_C",       "Desc_Leaves_C",       "Desc_Mycelia_C",
        "Desc_NuclearWaste_C", "Desc_PlutoniumWaste_C", "Desc_SpitterParts_C", "Desc_StingerParts_C",
        "Desc_Wood_C",
    };
    var found: std.ArrayList([]const u8) = .empty;
    for (c.items, 0..) |item, index| {
        if (!item.raw and c.producers[index].len == 0 and c.consumers[index].len > 0) {
            try found.append(arena.allocator(), item.key);
        }
    }
    try testing.expectEqual(expected.len, found.items.len);
    for (expected, found.items) |want, got| try testing.expectEqualStrings(want, got);
}

test "known recipes have their in-game rates" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);

    const plate = c.recipes[(try c.findRecipe(a, "Recipe_IronPlate_C")).one];
    try testing.expectEqualStrings("Constructor", c.machines[plate.machine].name);
    try testing.expectEqual(Rational.int(30), try plate.perMinute(plate.inputs[0].amount));
    try testing.expectEqual(Rational.int(20), try plate.perMinute(plate.outputs[0].amount));

    // Fluids are counted in cubic meters: 6 m3 of fuel per 16 s cycle.
    const turbofuel = c.recipes[(try c.findRecipe(a, "Recipe_Alternate_Turbofuel_C")).one];
    try testing.expect(turbofuel.alternate);
    try testing.expectEqual(Rational.int(6), turbofuel.inputs[0].amount);
    try testing.expectEqual(try Rational.init(45, 2), try turbofuel.perMinute(turbofuel.inputs[0].amount));

    // Each alternate marking's exception counts (docs.zig `isAlternate`).
    try testing.expect(c.recipes[(try c.findRecipe(a, "Recipe_PureAluminumIngot_C")).one].alternate);
    try testing.expect(!c.recipes[(try c.findRecipe(a, "Recipe_PackagedTurboFuel_C")).one].alternate);

    const water = c.machines[(try c.findMachine(a, "Build_WaterPump_C")).one];
    try testing.expectEqual(Rational.int(120), try water.kind.extractor.perMinute());
    const miner = c.machines[(try c.findMachine(a, "miner mk3")).one];
    try testing.expectEqual(Rational.int(240), try miner.kind.extractor.perMinute());
}

const resolve = fac.resolve;

fn defaults(arena: std.mem.Allocator, c: fac.catalog.Catalog) !resolve.Defaults {
    var diagnostic: resolve.Defaults.Diagnostic = .{};
    return resolve.Defaults.init(arena, c, &diagnostic) catch |err| {
        std.debug.print("no default for {s}: {t}\n", .{ c.items[diagnostic.item].key, err });
        return err;
    };
}

fn recipeIndex(c: fac.catalog.Catalog, key: []const u8) !fac.catalog.RecipeIndex {
    return fac.catalog.indexOfKey(fac.catalog.Recipe, c.recipes, key) orelse error.TestUnexpectedResult;
}

test "recipe roles, counted and spot-checked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeDataset(arena.allocator());
    const roles = try resolve.roles(arena.allocator(), c);
    // Counts for the game data of 2026-11-27; change them only after
    // reading what changed.
    var counts: std.EnumArray(resolve.Role, usize) = .initFill(0);
    for (roles) |role| counts.getPtr(role).* += 1;
    try testing.expectEqual(@as(usize, 230), counts.get(.production));
    try testing.expectEqual(@as(usize, 12), counts.get(.packaging));
    try testing.expectEqual(@as(usize, 12), counts.get(.unpackaging));
    try testing.expectEqual(@as(usize, 19), counts.get(.conversion));
    try testing.expectEqual(@as(usize, 3), counts.get(.byproduct_recovery));
    try testing.expectEqual(@as(usize, 15), counts.get(.event));
    const Expected = struct { []const u8, resolve.Role };
    const expected = [_]Expected{
        .{ "Recipe_IronPlate_C", .production },
        .{ "Recipe_Fuel_C", .packaging },
        .{ "Recipe_UnpackageFuel_C", .unpackaging },
        .{ "Recipe_Coal_Iron_C", .conversion },
        // Converter recipes that make what is not raw are production.
        .{ "Recipe_FicsiteIngot_Iron_C", .production },
        .{ "Recipe_TimeCrystal_C", .production },
        .{ "Recipe_ResidualFuel_C", .byproduct_recovery },
        .{ "Recipe_CandyCane_C", .event },
        // Two steps from the gift.
        .{ "Recipe_XmasStar_C", .event },
    };
    for (expected) |entry| try testing.expectEqual(entry[1], roles[try recipeIndex(c, entry[0])]);
}

test "every item has a default source, and every preference is used" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    for (resolve.preferred) |preference| {
        const item = try itemIndex(c, preference.item);
        try testing.expectEqual(try recipeIndex(c, preference.recipe), d.sources[item].recipe);
    }
    // The cases ROADMAP.md step 3 names, settled.
    const Expected = struct { []const u8, []const u8 };
    const expected = [_]Expected{
        .{ "Desc_IronPlate_C", "Recipe_IronPlate_C" },
        // Not Residual Fuel and not Unpackage Fuel.
        .{ "Desc_LiquidFuel_C", "Recipe_LiquidFuel_C" },
        .{ "Desc_Plastic_C", "Recipe_Plastic_C" },
        .{ "Desc_Rubber_C", "Recipe_Rubber_C" },
        .{ "Desc_Fuel_C", "Recipe_Fuel_C" },
        // Byproduct sources.
        .{ "Desc_PolymerResin_C", "Recipe_LiquidFuel_C" },
        .{ "Desc_HeavyOilResidue_C", "Recipe_Rubber_C" },
        // Only an alternate makes it.
        .{ "BP_ItemDescriptorPortableMiner_C", "Recipe_Alternate_AutomatedMiner_C" },
    };
    for (expected) |entry| try testing.expectEqual(try recipeIndex(c, entry[1]), d.sources[try itemIndex(c, entry[0])].recipe);
    var raw: usize = 0;
    var unmade: usize = 0;
    for (d.sources) |source| switch (source) {
        .raw => raw += 1,
        .unmade => unmade += 1,
        .recipe => {},
    };
    try testing.expectEqual(@as(usize, 13), raw);
    try testing.expectEqual(@as(usize, 40), unmade);
    try testing.expectEqual(@as(usize, 140), d.order.len);
}

fn amountIn(amounts: []const fac.catalog.Amount, item: fac.catalog.ItemIndex) Rational {
    for (amounts) |amount| if (amount.item == item) return amount.amount;
    return Rational.zero;
}

/// Whether a schematic of `kind` unlocks the recipe, itself or through the
/// purchase that grants it.
fn unlockedBy(recipe: fac.catalog.Recipe, kind: fac.catalog.SchematicKind) bool {
    for (recipe.unlocked_by) |index| {
        const schematic = dataset.schematics[index];
        if (schematic.kind == kind) return true;
        for (schematic.granted_by) |by| if (dataset.schematics[by].kind == kind) return true;
    }
    return false;
}

test "the preference table's reasons hold in the game data" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);

    // Biomass: Wood and Leaves come with the same purchase; Wood takes a
    // tenth of the gathering and a fifth of the Constructors.
    const biomass = try itemIndex(c, "Desc_GenericBiomass_C");
    const wood = c.recipes[try recipeIndex(c, "Recipe_Biomass_Wood_C")];
    const leaves = c.recipes[try recipeIndex(c, "Recipe_Biomass_Leaves_C")];
    try testing.expectEqualSlices(fac.catalog.SchematicIndex, leaves.unlocked_by, wood.unlocked_by);
    const per_wood = try amountIn(wood.outputs, biomass).div(wood.inputs[0].amount);
    const per_leaf = try amountIn(leaves.outputs, biomass).div(leaves.inputs[0].amount);
    try testing.expect(per_wood.eql(try per_leaf.mul(.int(10))));
    const wood_rate = try wood.perMinute(amountIn(wood.outputs, biomass));
    const leaves_rate = try leaves.perMinute(amountIn(leaves.outputs, biomass));
    try testing.expect(wood_rate.eql(try leaves_rate.mul(.int(5))));

    // Ficsite Ingot: all three from Matter Conversion; Caterium takes less
    // SAM than Iron, leaves nothing over, and its plan has the fewest
    // machines and no fluids.
    const sam = try itemIndex(c, "Desc_SAMIngot_C");
    const by_iron = c.recipes[try recipeIndex(c, "Recipe_FicsiteIngot_Iron_C")];
    const by_caterium = c.recipes[try recipeIndex(c, "Recipe_FicsiteIngot_CAT_C")];
    const by_aluminum = c.recipes[try recipeIndex(c, "Recipe_FicsiteIngot_AL_C")];
    for ([_]fac.catalog.Recipe{ by_iron, by_caterium, by_aluminum }) |recipe| try testing.expect(unlockedBy(recipe, .milestone));
    try testing.expectEqual(std.math.Order.lt, amountIn(by_caterium.inputs, sam).order(amountIn(by_iron.inputs, sam)));
    try testing.expectEqual(@as(usize, 1), by_caterium.outputs.len);
    const ficsite = try itemIndex(c, "Desc_FicsiteIngot_C");
    const r = try resolve.resolve(a, c, d, ficsite, .int(10));
    var machines: i64 = 0;
    for (r.runs) |run| {
        machines += run.machines.ceil();
        for (c.recipes[run.recipe].inputs) |amount| try testing.expect(!c.items[amount.item].form.isFluid());
    }
    try testing.expect(r.surplus.len == 0);
    try testing.expect(machines <= 7);

    // Turbo Rifle Ammo: the Blender recipe is the research's own.
    const blender_ammo = c.recipes[try recipeIndex(c, "Recipe_CartridgeChaos_C")];
    try testing.expect(blender_ammo.unlocked_by.len == 1 and dataset.schematics[blender_ammo.unlocked_by[0]].kind == .mam);

    // Heavy Oil Residue: Rubber leaves twice what Plastic does.
    const residue = try itemIndex(c, "Desc_HeavyOilResidue_C");
    const rubber = c.recipes[try recipeIndex(c, "Recipe_Rubber_C")];
    const plastic = c.recipes[try recipeIndex(c, "Recipe_Plastic_C")];
    try testing.expect(amountIn(rubber.outputs, residue).eql(try amountIn(plastic.outputs, residue).mul(.int(2))));
    try testing.expectEqualSlices(fac.catalog.SchematicIndex, plastic.unlocked_by, rubber.unlocked_by);

    // Fabric: both recipes come from Mycelia research; the pick takes no
    // fluid, and Polyester Fabric takes Water and Polymer Resin, from oil.
    const fabric = c.recipes[try recipeIndex(c, "Recipe_Fabric_C")];
    const polyester = c.recipes[try recipeIndex(c, "Recipe_Alternate_PolyesterFabric_C")];
    try testing.expect(unlockedBy(fabric, .mam) and unlockedBy(polyester, .mam));
    for (fabric.inputs) |amount| try testing.expect(!c.items[amount.item].form.isFluid());
    try testing.expect(polyester.inputs.len > 0);
    var polyester_fluid = false;
    for (polyester.inputs) |amount| polyester_fluid = polyester_fluid or c.items[amount.item].form.isFluid();
    try testing.expect(polyester_fluid);
}

test "recipes MAM research unlocks count as standard" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    // Turbofuel and Compacted Coal: only recipes the data marks alternate
    // make them on purpose, and the rule picks the ones research unlocks,
    // with no hand-picked row; the other Turbofuel recipes take hard drives.
    const Expected = struct { []const u8, []const u8 };
    for ([_]Expected{
        .{ "Desc_LiquidTurboFuel_C", "Recipe_Alternate_Turbofuel_C" },
        .{ "Desc_CompactedCoal_C", "Recipe_Alternate_EnrichedCoal_C" },
    }) |entry| {
        for (resolve.preferred) |preference| try testing.expect(!std.mem.eql(u8, preference.item, entry[0]));
        const recipe = try recipeIndex(c, entry[1]);
        try testing.expect(c.recipes[recipe].alternate and resolve.standard(c, c.recipes[recipe]));
        try testing.expectEqual(recipe, d.sources[try itemIndex(c, entry[0])].recipe);
    }
    for ([_][]const u8{ "Recipe_Alternate_TurboHeavyFuel_C", "Recipe_Alternate_TurboBlendFuel_C" }) |key| {
        const recipe = c.recipes[try recipeIndex(c, key)];
        try testing.expect(!unlockedBy(recipe, .mam) and unlockedBy(recipe, .alternate));
        try testing.expect(!resolve.standard(c, recipe));
    }
    // Every alternate counted standard is one research unlocks.
    for (c.recipes) |recipe| {
        if (recipe.alternate and resolve.standard(c, recipe)) try testing.expect(unlockedBy(recipe, .mam));
    }
}

test "every item in the game resolves, without loops, and balances" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    for (0..c.items.len) |index| {
        const item: fac.catalog.ItemIndex = @intCast(index);
        // Rates a player asks for: one, and an awkward fraction.
        for ([_]Rational{ .one, try .init(7, 3) }) |rate| {
            const r = resolve.resolve(a, c, d, item, rate) catch |err| {
                std.debug.print("resolving {s}: {t}\n", .{ c.items[index].key, err });
                return err;
            };
            try resolve.expectBalanced(a, c, d, r, item, rate);
        }
    }
}

test "resolutions match chains worked by hand" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);

    // 5 Reinforced Iron Plate a minute: 30 plates and 60 screws; 15 rods
    // for the screws; 45 + 15 ingots; 60 ore.
    const plates = try resolve.resolve(a, c, d, try itemIndex(c, "Desc_IronPlateReinforced_C"), .int(5));
    try expectRuns(c, plates, &.{
        .{ "Recipe_IronPlateReinforced_C", .one },
        .{ "Recipe_IronPlate_C", try .init(3, 2) },
        .{ "Recipe_Screw_C", try .init(3, 2) },
        .{ "Recipe_IronRod_C", .one },
        .{ "Recipe_IngotIron_C", .int(2) },
    });
    try testing.expectEqual(@as(usize, 1), plates.imports.len);
    try testing.expectEqual(Rational.int(60), plates.imports[0].per_minute);
    try testing.expectEqual(@as(usize, 0), plates.surplus.len);

    // 10 Rocket Fuel a minute makes 1 Compacted Coal as a byproduct. The
    // 0.32 Turbofuel refineries it needs use 4.8, so Enriched Coal makes
    // only the other 3.8: 0.152 machines at 25 a minute, not 0.192.
    const rocket = try resolve.resolve(a, c, d, try itemIndex(c, "Desc_RocketFuel_C"), .int(10));
    try expectRun(c, rocket, "Recipe_RocketFuel_C", try .init(1, 10));
    try expectRun(c, rocket, "Recipe_Alternate_Turbofuel_C", try .init(8, 25));
    try expectRun(c, rocket, "Recipe_Alternate_EnrichedCoal_C", try .init(19, 125));
    const compacted = try itemIndex(c, "Desc_CompactedCoal_C");
    for (rocket.surplus) |extra| try testing.expect(extra.item != compacted);
}

fn expectRun(c: fac.catalog.Catalog, r: resolve.Resolution, key: []const u8, machines: Rational) !void {
    const recipe = try recipeIndex(c, key);
    for (r.runs) |run| {
        if (run.recipe == recipe) return testing.expectEqual(machines, run.machines);
    }
    std.debug.print("{s} does not run\n", .{key});
    return error.TestUnexpectedResult;
}

fn expectRuns(c: fac.catalog.Catalog, r: resolve.Resolution, expected: []const struct { []const u8, Rational }) !void {
    try testing.expectEqual(expected.len, r.runs.len);
    for (expected) |entry| try expectRun(c, r, entry[0], entry[1]);
}

test "every item in the game plans at 1 a minute with no state, and fits the map" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    for (0..c.items.len) |index| {
        const item: fac.catalog.ItemIndex = @intCast(index);
        const p = fac.plan.plan(a, c, d, dataset.map, .{}, item, .one) catch |err| {
            std.debug.print("planning {s}: {t}\n", .{ c.items[index].key, err });
            return err;
        };
        // One a minute of anything fits the whole map.
        if (!p.fits()) {
            std.debug.print("{s} does not fit the map\n", .{c.items[index].key});
            return error.TestUnexpectedResult;
        }
        for (p.steps) |step| {
            try testing.expectEqual(step.exact, try Rational.int(@intCast(step.whole.count)).mul(step.whole.clock));
            try testing.expect(step.whole.clock.isPositive() and step.whole.clock.order(.one) != .gt);
        }
        _ = try fac.plan.flow(a, c, d, p);
    }
}

test "every item in the game lays out as a floor that carries its plan" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    const sides = std.enums.values(fac.floor.Side);
    for (0..c.items.len) |index| {
        const item: fac.catalog.ItemIndex = @intCast(index);
        const p = try fac.plan.plan(a, c, d, dataset.map, .{}, item, .one);
        // Turn the sides item by item, so every pair is tried.
        const options: fac.floor.Options = .{ .in = sides[index % 4], .out = sides[(index / 4) % 4] };
        const f = fac.floor_plan.lay(a, c, d, p, options) catch |err| {
            std.debug.print("laying out {s}: {t}\n", .{ c.items[index].key, err });
            return err;
        };
        var with_machines: usize = 0;
        for (p.steps) |step| with_machines += @intFromBool(step.whole.count > 0);
        try testing.expectEqual(with_machines, f.blocks.len);
        // Every port's belts carry its rate, and the goal leaves whole.
        for (f.blocks, 0..) |block, b| {
            for (block.inputs) |port| {
                var sum = Rational.zero;
                for (f.belts) |belt| {
                    if (belt.to == .block and belt.to.block == b and belt.item == port.item) sum = try sum.add(belt.per_minute);
                }
                try testing.expectEqual(port.per_minute, sum);
            }
            for (block.outputs) |port| {
                var sum = Rational.zero;
                for (f.belts) |belt| {
                    if (belt.from == .block and belt.from.block == b and belt.item == port.item) sum = try sum.add(belt.per_minute);
                }
                try testing.expectEqual(port.per_minute, sum);
            }
        }
        var goal = Rational.zero;
        for (f.outputs) |terminal| {
            if (!terminal.surplus) {
                try testing.expectEqual(item, terminal.item);
                goal = try goal.add(terminal.per_minute);
            }
        }
        try testing.expectEqual(Rational.one, goal);
        try testing.expectEqual(@as(usize, @intCast(f.height)), f.map.len);
        // Every machine stands inside its block, and no two overlap.
        var all: std.ArrayList(fac.space.Placement) = .empty;
        for (f.blocks) |block| {
            const placed = try fac.floor_plan.placements(a, f, block);
            try testing.expectEqual(block.machines, placed.len);
            const cell = fac.floor_plan.cell_cm;
            const area: fac.space.Box = .{
                .min = .{ .x = block.at.x * cell, .y = block.at.y * cell, .z = 0 },
                .max = .{ .x = (block.at.x + block.at.width) * cell, .y = (block.at.y + block.at.height) * cell, .z = std.math.maxInt(i32) },
            };
            const bs = try fac.space.boxes(a, c.machines, placed);
            for (bs) |box| {
                if (!area.contains(box)) {
                    std.debug.print("{s}: a {s} stands outside its block, in from {t}\n", .{ c.items[index].key, c.machines[block.machine].name, f.in });
                    return error.TestUnexpectedResult;
                }
            }
            try all.appendSlice(a, placed);
        }
        const every = try fac.space.boxes(a, c.machines, all.items);
        try testing.expectEqual(@as(usize, 0), (try fac.space.overlaps(a, every)).len);
    }
}

test "every item in the game lays out folded, each row inside its block, no two machines overlapping" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    const folds = [_]fac.floor_plan.Fold{ .auto, .{ .rows_of = 1 }, .{ .rows_of = 2 } };
    for (0..c.items.len) |index| {
        const item: fac.catalog.ItemIndex = @intCast(index);
        // Ten a minute, so most steps take more than one machine.
        const p = try fac.plan.plan(a, c, d, dataset.map, .{}, item, .int(10));
        var machines: u64 = 0;
        for (p.steps) |step| machines += step.whole.count;
        if (machines > 400) continue;
        const one = try fac.floor_plan.lay(a, c, d, p, .{});
        const fold = folds[index % folds.len];
        const f = fac.floor_plan.layFolded(a, c, d, p, .{}, false, fold) catch |err| {
            std.debug.print("folding {s}: {t}\n", .{ c.items[index].key, err });
            return err;
        };
        // The same blocks and belts as one row a block.
        try testing.expectEqual(one.blocks.len, f.blocks.len);
        try testing.expectEqual(one.belts.len, f.belts.len);
        var all: std.ArrayList(fac.space.Placement) = .empty;
        for (f.blocks, one.blocks) |block, unfolded| {
            try testing.expectEqual(unfolded.machines, block.machines);
            switch (fold) {
                .rows_of => |n| try testing.expect(block.perRow() <= n),
                .auto => try testing.expect(@max(block.at.width, block.at.height) <= @max(unfolded.at.width, unfolded.at.height)),
                .none => unreachable,
            }
            // No row stands empty.
            try testing.expect((block.rows - 1) * block.perRow() < block.machines);
            const placed = try fac.floor_plan.placements(a, f, block);
            const cell = fac.floor_plan.cell_cm;
            const area: fac.space.Box = .{
                .min = .{ .x = block.at.x * cell, .y = block.at.y * cell, .z = 0 },
                .max = .{ .x = (block.at.x + block.at.width) * cell, .y = (block.at.y + block.at.height) * cell, .z = std.math.maxInt(i32) },
            };
            for (try fac.space.boxes(a, c.machines, placed)) |box| {
                if (!area.contains(box)) {
                    std.debug.print("{s}: a folded {s} stands outside its block\n", .{ c.items[index].key, c.machines[block.machine].name });
                    return error.TestUnexpectedResult;
                }
            }
            try all.appendSlice(a, placed);
        }
        const every = try fac.space.boxes(a, c.machines, all.items);
        try testing.expectEqual(@as(usize, 0), (try fac.space.overlaps(a, every)).len);
    }
}

test "every item in the game splits into floors that carry its plan, and decompressing on site never sends more" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    var split_some: usize = 0;
    for (0..c.items.len) |index| {
        const item: fac.catalog.ItemIndex = @intCast(index);
        const p = try fac.plan.plan(a, c, d, dataset.map, .{}, item, .one);
        const done = fac.floor_split.split(a, c, d, p, .{}, .none, true) catch |err| {
            std.debug.print("splitting {s}: {t}\n", .{ c.items[index].key, err });
            return err;
        };
        const kept = try fac.floor_split.split(a, c, d, p, .{}, .none, false);
        // The same floors either way, and the main floor first.
        try testing.expectEqual(kept.parts.len, done.parts.len);
        try testing.expectEqual(fac.floor_split.Kind.main, done.parts[0].kind);
        if (done.parts.len > 1) split_some += 1;
        // Every step's work, shared out, adds up to the plan's.
        for (p.steps, 0..) |step, i| {
            var sum = Rational.zero;
            for (done.parts) |part| sum = try sum.add(part.plan.steps[i].exact);
            try testing.expectEqual(step.exact, sum);
        }
        // The goal leaves whole, from one floor or another.
        var goal = Rational.zero;
        for (done.parts) |part| {
            for (part.floor.outputs) |terminal| {
                if (!terminal.surplus and terminal.item == item) goal = try goal.add(terminal.per_minute);
            }
        }
        try testing.expectEqual(Rational.one, goal);
        // A decompressing step by its user sends what it takes, never more
        // than what it makes.
        if (done.items.order(kept.items) == .gt) {
            std.debug.print("{s}: {f} items travel decompressed on site, {f} kept on the main floor\n", .{ c.items[index].key, done.items, kept.items });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(split_some > 0);
}

test "screws stand by the plates they go into, so rods travel, not screws" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    const rip = try itemIndex(c, "Desc_IronPlateReinforced_C");
    const p = try fac.plan.plan(a, c, d, dataset.map, .{}, rip, .int(5));
    const done = try fac.floor_split.split(a, c, d, p, .{}, .none, true);
    const kept = try fac.floor_split.split(a, c, d, p, .{}, .none, false);
    // 30 plates and 15 rods, where the screws' floor would take 60 screws.
    try testing.expectEqual(Rational.int(45), done.items);
    try testing.expectEqual(Rational.int(90), kept.items);
    try testing.expectEqual(@as(usize, 2), done.parts.len);
    try testing.expectEqual(@as(usize, 1), done.decompressing.len);
    const screws = try itemIndex(c, "Desc_IronScrew_C");
    try testing.expect(fac.floor_split.makes(done.parts[1].plan, screws));
    try testing.expect(!fac.floor_split.makes(done.parts[0].plan, screws));
}

test "every item in the game lays out with one transport line in, to a station that feeds what the side fed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    const sides = std.enums.values(fac.floor.Side);
    for (0..c.items.len) |index| {
        const item: fac.catalog.ItemIndex = @intCast(index);
        const p = try fac.plan.plan(a, c, d, dataset.map, .{}, item, .one);
        const options: fac.floor.Options = .{ .in = sides[(index / 4) % 4], .out = sides[index % 4] };
        const side = try fac.floor_plan.lay(a, c, d, p, options);
        try testing.expect(side.ingress == null);
        const f = fac.floor_plan.layIngress(a, c, d, p, options, true) catch |err| {
            std.debug.print("laying out {s} with a station: {t}\n", .{ c.items[index].key, err });
            return err;
        };
        // The same blocks and belts, in the same order and at the same rates.
        try testing.expectEqual(side.blocks.len, f.blocks.len);
        try testing.expectEqual(side.belts.len, f.belts.len);
        for (side.belts, f.belts) |x, y| {
            try testing.expectEqual(x.item, y.item);
            try testing.expectEqual(x.per_minute, y.per_minute);
            try testing.expectEqualDeep(x.from, y.from);
            try testing.expectEqualDeep(x.to, y.to);
        }
        try testing.expectEqual(side.inputs.len, f.inputs.len);
        const in = f.ingress orelse {
            // Nothing to bring: nothing comes in, so there is no line.
            try testing.expectEqual(@as(usize, 0), f.inputs.len);
            continue;
        };
        // Every input comes in at the line's one cell, where its path starts.
        for (f.inputs) |terminal| try testing.expectEqualDeep(in.at, terminal.at);
        try testing.expect(in.path.len > 0);
        try testing.expectEqualDeep(in.at.?, in.path[0]);
        try testing.expectEqual(@as(u32, 0), in.column);
        // The station stands clear of every block.
        for (f.blocks) |block| {
            const r = block.at;
            const t = in.station;
            const apart = r.x + r.width <= t.x or t.x + t.width <= r.x or r.y + r.height <= t.y or t.y + t.height <= r.y;
            if (!apart) {
                std.debug.print("{s}: the station overlaps a block\n", .{c.items[index].key});
                return error.TestUnexpectedResult;
            }
        }
        // And machines inside their blocks still do not overlap.
        var all: std.ArrayList(fac.space.Placement) = .empty;
        for (f.blocks) |block| try all.appendSlice(a, try fac.floor_plan.placements(a, f, block));
        const every = try fac.space.boxes(a, c.machines, all.items);
        try testing.expectEqual(@as(usize, 0), (try fac.space.overlaps(a, every)).len);
    }
}

test "a surplus sinks as is, after one recipe, or not at all, as the game's sink takes it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    // A solid with points sinks as is; a fluid's points are never paid,
    // since the sink takes only what a belt carries, so a fluid is
    // packaged or refined first; spent fuel has no points at all.
    try testing.expectEqual(fac.plan.Sink{ .points = 6 }, fac.plan.sinkOf(c, d, try itemIndex(c, "Desc_IronPlate_C")));
    try testing.expectEqual(fac.plan.Sink{ .process = try recipeIndex(c, "Recipe_PetroleumCoke_C") }, fac.plan.sinkOf(c, d, try itemIndex(c, "Desc_HeavyOilResidue_C")));
    try testing.expectEqual(fac.plan.Sink{ .process = try recipeIndex(c, "Recipe_PackagedWater_C") }, fac.plan.sinkOf(c, d, try itemIndex(c, "Desc_Water_C")));
    try testing.expectEqual(fac.plan.Sink.cannot, fac.plan.sinkOf(c, d, try itemIndex(c, "Desc_NuclearWaste_C")));
    // Every item: a process uses the item and makes only what sinks as
    // is; `cannot` means no ordinary recipe does.
    for (c.items, 0..) |item, index| {
        const sinks = struct {
            fn asIs(i: fac.catalog.Item) bool {
                return !i.form.isFluid() and (i.sink_points orelse 0) > 0;
            }
        };
        switch (fac.plan.sinkOf(c, d, @intCast(index))) {
            .points => |points| {
                try testing.expect(sinks.asIs(item));
                try testing.expectEqual(item.sink_points.?, points);
            },
            .process => |r| {
                try testing.expect(!sinks.asIs(item));
                const recipe = c.recipes[r];
                const uses = for (recipe.inputs) |input| {
                    if (input.item == index) break true;
                } else false;
                try testing.expect(uses);
                for (recipe.outputs) |output| try testing.expect(sinks.asIs(c.items[output.item]));
            },
            .cannot => {
                try testing.expect(!sinks.asIs(item));
                for (c.consumers[index]) |r| {
                    if (d.roles[r] == .event) continue;
                    const all = for (c.recipes[r].outputs) |output| {
                        if (!sinks.asIs(c.items[output.item])) break false;
                    } else c.recipes[r].outputs.len > 0;
                    try testing.expect(!all);
                }
            },
        }
    }
}

test "a recycled byproduct that meets fresh input is a risk; exported, it leaves and the floor takes all it uses fresh" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    const scrap = try itemIndex(c, "Desc_AluminumScrap_C");
    const water = try itemIndex(c, "Desc_Water_C");
    const options: fac.floor.Options = .{ .in = .west, .out = .east };

    // 120 scrap: the scrap refinery's 40 m3 of water loops back to the
    // solution refinery, which takes 80 m3 more from outside on the same
    // input. If that input takes less, the fresh water fills it and the
    // scrap line stops.
    const p = try fac.plan.plan(a, c, d, dataset.map, .{}, scrap, .int(120));
    const f = try fac.floor_plan.lay(a, c, d, p, options);
    try testing.expectEqual(@as(usize, 1), f.risks.len);
    const risk = f.risks[0];
    try testing.expectEqual(water, risk.item);
    try testing.expectEqual(Rational.int(40), risk.recycled);
    try testing.expectEqual(Rational.int(80), risk.fresh);
    try testing.expect(risk.loop);
    try testing.expectEqual(Rational.int(80), try takenIn(f, water));

    // Exported, the 40 m3 leaves as surplus, and all 120 m3 comes in.
    var with = d;
    const handling = try a.alloc(fac.resolve.Handling, c.items.len);
    @memset(handling, .{});
    handling[water] = .{ .recycle = false, .@"export" = true };
    with.handling = handling;
    const q = try fac.plan.plan(a, c, with, dataset.map, .{}, scrap, .int(120));
    try testing.expectEqualSlices(fac.resolve.ItemRate, &.{.{ .item = water, .per_minute = .int(40) }}, surplusOf(q, water));
    const g = try fac.floor_plan.lay(a, c, with, q, options);
    try testing.expectEqual(@as(usize, 0), g.risks.len);
    try testing.expectEqual(Rational.int(120), try takenIn(g, water));
    var out = Rational.zero;
    for (g.outputs) |t| {
        if (t.item == water) out = try out.add(t.per_minute);
    }
    try testing.expectEqual(Rational.int(40), out);
}

test "recycle with sink keeps water's loop and gives it an overflow port; store alone has none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    var d = try defaults(a, c);
    const scrap = try itemIndex(c, "Desc_AluminumScrap_C");
    const water = try itemIndex(c, "Desc_Water_C");
    const options: fac.floor.Options = .{ .in = .west, .out = .east };
    const handling = try a.alloc(fac.resolve.Handling, c.items.len);
    @memset(handling, .{});
    handling[water] = .{ .recycle = true, .sink = true };
    d.handling = handling;

    // Still recycled: the plan takes the same 80 m3 fresh, and the floor
    // still has the risk, but the risk now overflows to the sink through an
    // output port that takes up to all 40 m3 the scrap refinery makes.
    const p = try fac.plan.plan(a, c, d, dataset.map, .{}, scrap, .int(120));
    const f = try fac.floor_plan.lay(a, c, d, p, options);
    try testing.expectEqual(Rational.int(80), try takenIn(f, water));
    try testing.expectEqual(@as(usize, 1), f.risks.len);
    try testing.expectEqual(@as(?fac.resolve.Destination, .sink), f.risks[0].overflow);
    var ports: usize = 0;
    for (f.outputs) |t| {
        if (t.item != water) continue;
        try testing.expect(t.overflow and t.surplus);
        try testing.expectEqual(Rational.int(40), t.per_minute);
        ports += 1;
    }
    try testing.expectEqual(@as(usize, 1), ports);
    var belts: usize = 0;
    for (f.belts) |belt| {
        if (belt.overflow) belts += 1;
    }
    try testing.expect(belts > 0);

    // Recycle alone: no port, and nothing for the risk to overflow to.
    handling[water] = .{};
    const g = try fac.floor_plan.lay(a, c, d, p, options);
    try testing.expectEqual(@as(?fac.resolve.Destination, null), g.risks[0].overflow);
    for (g.outputs) |t| try testing.expect(!t.overflow);
}

test "passing iron ore runs Heavy Modular Frame's and Reinforced Iron Plate's miners at full clock, and the rest is a through line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    var d = try defaults(a, c);
    const ore = try itemIndex(c, "Desc_OreIron_C");
    const goals: []const fac.resolve.ItemRate = &.{
        .{ .item = try itemIndex(c, "Desc_ModularFrameHeavy_C"), .per_minute = .one },
        .{ .item = try itemIndex(c, "Desc_IronPlateReinforced_C"), .per_minute = .int(5) },
    };
    const passed = try a.alloc(bool, c.items.len);
    @memset(passed, false);
    passed[ore] = true;
    d.passed = passed;

    const p = try fac.plan.planGoals(a, c, d, dataset.map, .{}, goals);
    const e = for (p.extraction) |e| {
        if (e.resource == ore) break e;
    } else return error.TestUnexpectedResult;
    // 300 ore a minute takes three pure nodes' 120 at 100%, so the
    // miners leave 60 to pass through rather than clock down.
    try testing.expectEqual(Rational.int(300), e.per_minute);
    try testing.expectEqual(Rational.int(60), e.passed);
    const full = Rational.int(360);

    // The floor takes it all in and lets the passed part straight out.
    const f = try fac.floor_plan.lay(a, c, d, p, .{ .in = .west, .out = .east });
    try testing.expectEqual(full, try takenIn(f, ore));
    var out = Rational.zero;
    for (f.outputs) |t| {
        if (t.item == ore) {
            try testing.expectEqual(e.passed, t.passed);
            out = try out.add(t.per_minute);
        }
    }
    try testing.expectEqual(e.passed, out);
    const through = for (f.belts) |belt| {
        if (belt.item == ore and belt.from == .input and belt.to == .output) break true;
    } else false;
    try testing.expect(through);
}

test "property: with every byproduct exported, no item's floor feeds a block a recycled byproduct" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    var d = try defaults(a, c);
    const handling = try a.alloc(fac.resolve.Handling, c.items.len);
    @memset(handling, .{ .recycle = false, .@"export" = true });
    d.handling = handling;
    for (0..c.items.len) |index| {
        const item: fac.catalog.ItemIndex = @intCast(index);
        const p = try fac.plan.plan(a, c, d, dataset.map, .{}, item, .one);
        const f = fac.floor_plan.lay(a, c, d, p, .{ .in = .west, .out = .east }) catch |err| {
            std.debug.print("laying out {s}: {t}\n", .{ c.items[index].key, err });
            return err;
        };
        try testing.expectEqual(@as(usize, 0), f.risks.len);
        for (f.belts) |belt| try testing.expect(!(belt.byproduct and belt.to == .block));
        var goal = Rational.zero;
        for (f.outputs) |terminal| {
            if (!terminal.surplus) goal = try goal.add(terminal.per_minute);
        }
        try testing.expectEqual(Rational.one, goal);
    }
}

test "property: with every byproduct recycled with overflow, each overflow port takes what its makers recycle, one belt a maker" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    var d = try defaults(a, c);
    const handling = try a.alloc(fac.resolve.Handling, c.items.len);
    @memset(handling, .{ .recycle = true, .@"export" = true });
    d.handling = handling;
    for (0..c.items.len) |index| {
        const item: fac.catalog.ItemIndex = @intCast(index);
        const p = try fac.plan.plan(a, c, d, dataset.map, .{}, item, .one);
        const f = fac.floor_plan.lay(a, c, d, p, .{ .in = .west, .out = .east }) catch |err| {
            std.debug.print("laying out {s}: {t}\n", .{ c.items[index].key, err });
            return err;
        };
        for (f.risks) |risk| try testing.expectEqual(@as(?fac.resolve.Destination, .@"export"), risk.overflow);
        for (f.outputs, 0..) |port, at| {
            if (!port.overflow) continue;
            var sum = Rational.zero;
            var recycled = Rational.zero;
            for (f.belts, 0..) |belt, i| {
                if (belt.item != port.item) continue;
                if (belt.overflow) {
                    try testing.expect(belt.to == .output and belt.to.output == at);
                    try testing.expect(belt.from == .block);
                    sum = try sum.add(belt.per_minute);
                    // One overflow belt a maker.
                    for (f.belts[0..i]) |other| {
                        if (other.overflow and other.item == belt.item) try testing.expect(!std.meta.eql(other.from, belt.from));
                    }
                } else if (belt.byproduct and belt.to == .block) recycled = try recycled.add(belt.per_minute);
            }
            try testing.expectEqual(port.per_minute, sum);
            try testing.expectEqual(recycled, sum);
        }
    }
}

fn takenIn(f: fac.floor_plan.Floor, item: fac.catalog.ItemIndex) !Rational {
    var sum = Rational.zero;
    for (f.inputs) |t| {
        if (t.item == item) sum = try sum.add(t.per_minute);
    }
    return sum;
}

fn surplusOf(p: fac.plan.Plan, item: fac.catalog.ItemIndex) []const fac.resolve.ItemRate {
    for (p.resolution.surplus, 0..) |s, i| {
        if (s.item == item) return p.resolution.surplus[i .. i + 1];
    }
    return &.{};
}

test "machines bind above the state's tier: Reinforced Iron Plate needs the tier 2 Assembler, and at tier 9 every item fits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    const plate = try itemIndex(c, "Desc_IronPlateReinforced_C");
    const low = try fac.plan.plan(a, c, d, dataset.map, .{ .tier = 0 }, plate, .int(5));
    try testing.expect(!low.fits());
    var binding: usize = 0;
    for (low.limits) |limit| {
        if (!limit.binding()) continue;
        binding += 1;
        try testing.expectEqual(limit.kind, .tier);
        try testing.expectEqualStrings("Build_AssemblerMk1_C", c.machines[limit.machine.?].key);
        try testing.expectEqual(Rational.int(2), limit.needed);
    }
    try testing.expectEqual(@as(usize, 1), binding);
    const lift = try fac.plan.suggest(a, c, d, dataset.map, .{ .tier = 0 }, low);
    try testing.expectEqual(@as(?u8, 2), lift.tier);
    try testing.expect((try fac.plan.plan(a, c, d, dataset.map, .{ .tier = 2 }, plate, .int(5))).fits());

    for (0..c.items.len) |index| {
        const item: fac.catalog.ItemIndex = @intCast(index);
        const p = try fac.plan.plan(a, c, d, dataset.map, .{ .tier = fac.state.max_tier }, item, .one);
        for (p.limits) |limit| if (limit.kind == .tier) try testing.expect(!limit.binding());
    }
}

test "suggestions for every item under budgets of 6 decimals, whose walk can pass i64" {
    var data: std.heap.ArenaAllocator = .init(testing.allocator);
    defer data.deinit();
    const c = try decodeDataset(data.allocator());
    const d = try defaults(data.allocator(), c);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tick = try Rational.init(1, 1_000_000);
    // Plutonium Fuel Rods under 333.333333 MW passed i64 and failed the
    // plan before the walk learned big integers.
    for ([_][]const u8{ "333.333333", "7.123457", "0.000001" }) |budget| {
        const s: fac.state.State = .{ .power = try Rational.parseDecimal(budget) };
        for (0..c.items.len) |index| {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            const target: fac.catalog.ItemIndex = @intCast(index);
            const p = try fac.plan.plan(a, c, d, dataset.map, s, target, .one);
            const lift = try fac.plan.suggest(a, c, d, dataset.map, s, p);
            const most = (lift.max_rates orelse continue)[0];
            try testing.expect((try fac.plan.plan(a, c, d, dataset.map, s, target, most)).fits());
            if (most.order(.int(fac.plan.max_rate)) == .lt) {
                try testing.expect(!(try fac.plan.plan(a, c, d, dataset.map, s, target, try most.add(tick))).fits());
            }
        }
    }
}

test "suggestions on the real map: the most fits, a tick more binds, and lifting every limit fits" {
    var data: std.heap.ArenaAllocator = .init(testing.allocator);
    defer data.deinit();
    const c = try decodeDataset(data.allocator());
    const d = try defaults(data.allocator(), c);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tick = try Rational.init(1, 1_000_000);
    var lifted: usize = 0;
    for ([_][]const u8{ "Desc_ModularFrameHeavy_C", "Desc_Computer_C", "Desc_SpaceElevatorPart_5_C", "Desc_Plastic_C" }) |key| {
        const target = try itemIndex(c, key);
        for ([_]u32{ 30000, 80000, 150000 }) |radius| for ([_]i64{ 100, 300, 600 }) |mw| for ([_]i64{ 1, 2, 5 }) |rate| {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            const s: fac.state.State = .{ .power = .int(mw), .origin = .{ .x = -104000, .y = -203000 }, .radius = radius };
            const p = try fac.plan.plan(a, c, d, dataset.map, s, target, .int(rate));
            const lift = try fac.plan.suggest(a, c, d, dataset.map, s, p);
            if (lift.max_rates) |rates| {
                const most = rates[0];
                try testing.expect((try fac.plan.plan(a, c, d, dataset.map, s, target, most)).fits());
                try testing.expect(!(try fac.plan.plan(a, c, d, dataset.map, s, target, try most.add(tick))).fits());
            }
            const coverable = for (lift.supply) |supply| {
                if (supply.radius == null) break false;
            } else true;
            if (!coverable or p.fits()) continue;
            var all = s;
            if (lift.radius) |r| all.radius = r;
            if (lift.power) |power| all.power = power;
            try testing.expect((try fac.plan.plan(a, c, d, dataset.map, all, target, .int(rate))).fits());
            lifted += 1;
        };
    }
    try testing.expect(lifted > 20);
}

test "player shorthand finds the items players mean" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "hmf", "Desc_ModularFrameHeavy_C" },
        .{ "acu", "Desc_SpaceElevatorPart_5_C" },
        .{ "rip", "Desc_IronPlateReinforced_C" },
        .{ "eib", "Desc_SteelPlateReinforced_C" },
        .{ "al", "Desc_CircuitBoardHighSpeed_C" },
        .{ "fmf", "Desc_ModularFrameFused_C" },
        .{ "mfg", "Desc_SpaceElevatorPart_6_C" }, // Magnetic Field Generator
    }) |case| {
        const match = try c.findItem(a, case[0]);
        if (match != .one) {
            std.debug.print("'{s}' finds {t}\n", .{ case[0], match });
            return error.TestUnexpectedResult;
        }
        try testing.expectEqualStrings(case[1], c.items[match.one].key);
    }
}

test "a milestone's parts plan as one: 5 Reinforced Iron Plate and 4 Rotor" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    const rip = try itemIndex(c, "Desc_IronPlateReinforced_C");
    const rotor = try itemIndex(c, "Desc_Rotor_C");
    // Plates: 30 Iron Plate, 60 Screws. Rotors: 20 Iron Rod, 100 Screws.
    // Screws 160 from 40 more rods: 60 rods; ingots 45 + 60; ore 105.
    const p = try fac.plan.planGoals(a, c, d, dataset.map, .{}, &.{ .{ .item = rip, .per_minute = .int(5) }, .{ .item = rotor, .per_minute = .int(4) } });
    const expected = [_]struct { []const u8, Rational }{
        .{ "Recipe_IronPlateReinforced_C", .one },
        .{ "Recipe_Rotor_C", .one },
        .{ "Recipe_IronPlate_C", try .init(3, 2) },
        .{ "Recipe_Screw_C", .int(4) },
        .{ "Recipe_IronRod_C", .int(4) },
        .{ "Recipe_IngotIron_C", try .init(7, 2) },
    };
    try testing.expectEqual(expected.len, p.steps.len);
    for (expected) |entry| {
        const recipe = try recipeIndex(c, entry[0]);
        const step = for (p.steps) |step| {
            if (step.recipe == recipe) break step;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(entry[1], step.exact);
    }
    // One extraction for both, and one power total: what each goal's own
    // plan needs, added, since the shared steps' work adds and the ore
    // fits one pure node either way.
    try testing.expectEqual(@as(usize, 1), p.extraction.len);
    try testing.expectEqual(Rational.int(105), p.extraction[0].per_minute);
    const alone = try (try fac.plan.plan(a, c, d, dataset.map, .{}, rip, .int(5))).power.add((try fac.plan.plan(a, c, d, dataset.map, .{}, rotor, .int(4))).power);
    try testing.expect(p.power.order(alone) != .gt);
    // Under 50 MW the pair binds; the most of both together keeps 5 to 4
    // and fits.
    const s: fac.state.State = .{ .power = .int(50) };
    const tight = try fac.plan.planGoals(a, c, d, dataset.map, s, p.goals);
    try testing.expect(!tight.fits());
    const most = (try fac.plan.maxRates(a, c, tight)).?;
    try testing.expectEqual(try most[0].mul(.int(4)), try most[1].mul(.int(5)));
    try testing.expect((try fac.plan.planGoals(a, c, d, dataset.map, s, &.{ .{ .item = rip, .per_minute = most[0] }, .{ .item = rotor, .per_minute = most[1] } })).fits());
}

test "the plan for a Heavy Modular Frame matches the chain worked by hand" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    // 1 a minute: a Manufacturer makes 2 at 100%; 5 Modular Frames at 2 a
    // minute each; 150 Iron Ingots at 30 each; 240 Iron Ore on Miner Mk.1s,
    // with no position on the map's richest nodes: 2 pure ones at 120.
    const p = try fac.plan.plan(a, c, d, dataset.map, .{}, try itemIndex(c, "Desc_ModularFrameHeavy_C"), .one);
    const expected = [_]struct { []const u8, u64, Rational }{
        .{ "Recipe_ModularFrameHeavy_C", 1, try .init(1, 2) },
        .{ "Recipe_ModularFrame_C", 3, try .init(5, 6) },
        .{ "Recipe_IronPlateReinforced_C", 2, try .init(3, 4) },
        .{ "Recipe_IronPlate_C", 3, try .init(3, 4) },
        .{ "Recipe_IngotIron_C", 5, .one },
        .{ "Recipe_Screw_C", 6, try .init(7, 8) },
        .{ "Recipe_IronRod_C", 6, try .init(11, 12) },
        .{ "Recipe_SteelPipe_C", 1, .one },
        .{ "Recipe_IngotSteel_C", 2, .one },
        .{ "Recipe_EncasedIndustrialBeam_C", 1, try .init(5, 6) },
        .{ "Recipe_SteelBeam_C", 1, .one },
        .{ "Recipe_Concrete_C", 2, .one },
    };
    try testing.expectEqual(expected.len, p.steps.len);
    for (expected) |entry| {
        const recipe = try recipeIndex(c, entry[0]);
        const step = for (p.steps) |step| {
            if (step.recipe == recipe) break step;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(entry[1], step.whole.count);
        try testing.expectEqual(entry[2], step.whole.clock);
    }
    const ore = for (p.extraction) |e| {
        if (std.mem.eql(u8, c.items[e.resource].key, "Desc_OreIron_C")) break e;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(Rational.int(240), ore.per_minute);
    try testing.expectEqual(fac.catalog.PurityCounts{ .pure = 2 }, ore.assumed);
    try testing.expectEqual(@as(u64, 2), ore.whole.count);
    // Every step and extractor at full draw for its exact work, summed:
    // 220 MW of production, 10 + 3.75 + 3.75 MW of Miner Mk.1s.
    try testing.expectEqual(try Rational.init(475, 2), p.power);
}

test "a plan lists unlocked alternates, but not the one its default rule picked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    // Only alternates make Compacted Coal on purpose, so its default is one.
    const compacted = try recipeIndex(c, "Recipe_Alternate_EnrichedCoal_C");
    const pure_iron = try recipeIndex(c, "Recipe_Alternate_PureIronIngot_C");
    var unlocked = [_]fac.catalog.RecipeIndex{ compacted, pure_iron };
    std.mem.sort(fac.catalog.RecipeIndex, &unlocked, {}, std.sort.asc(fac.catalog.RecipeIndex));
    const p = try fac.plan.plan(a, c, d, dataset.map, .{ .unlocked = &unlocked }, try itemIndex(c, "Desc_CompactedCoal_C"), .int(5));
    for (p.steps) |step| {
        if (step.recipe == compacted) try testing.expectEqual(@as(usize, 0), step.alternates.len);
    }
    const iron = try fac.plan.plan(a, c, d, dataset.map, .{ .unlocked = &unlocked }, try itemIndex(c, "Desc_IronIngot_C"), .int(30));
    try testing.expectEqualSlices(fac.catalog.RecipeIndex, &.{pure_iron}, iron.steps[0].alternates);
}

test "every example in 'fac help --json' runs on the real data" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // State examples log to example.state here, in order, so undo has an event to cancel.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const help = try runFac(a, &.{ "help", "--json" });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, help.stdout, .{});
    for (parsed.object.get("commands").?.array.items) |command| {
        const example = command.object.get("example").?.string;
        // Split as a shell would: on spaces, with double quotes grouping.
        var words: std.ArrayList([:0]const u8) = .empty;
        var word: std.ArrayList(u8) = .empty;
        var quoted = false;
        for (example) |char| {
            if (char == '"') {
                quoted = !quoted;
            } else if (char == ' ' and !quoted) {
                try words.append(a, try a.dupeSentinel(u8, word.items, 0));
                word.clearRetainingCapacity();
            } else try word.append(a, char);
        }
        try words.append(a, try a.dupeSentinel(u8, word.items, 0));
        try testing.expectEqualStrings("fac", words.items[0]);
        const name = command.object.get("name").?.string;
        try testing.expectEqualStrings(name, try std.mem.join(a, " ", words.items[1 .. 2 + std.mem.countScalar(u8, name, ' ')]));
        const result = try runFacIn(a, tmp.dir, words.items[1..]);
        try testing.expectEqual(fac.cli.exit_ok, result.code);
        try testing.expectEqualStrings("", result.stderr);
        try testing.expect(result.stdout.len > 0);
    }
}

const RunResult = struct { code: u8, stdout: []const u8, stderr: []const u8 };

/// Runs fac's CLI on the real data, as the binary does.
fn runFac(arena: std.mem.Allocator, args: []const [:0]const u8) !RunResult {
    return runFacIn(arena, std.Io.Dir.cwd(), args);
}

/// `runFac` with `dir` as the current directory, where state logs go.
fn runFacIn(arena: std.mem.Allocator, dir: std.Io.Dir, args: []const [:0]const u8) !RunResult {
    var stdout: std.Io.Writer.Allocating = .init(arena);
    var stderr: std.Io.Writer.Allocating = .init(arena);
    const code = try fac.cli.run(.{ .arena = arena, .stdout = &stdout.writer, .stderr = &stderr.writer, .data = &dataset, .io = testing.io, .dir = dir }, args);
    return .{ .code = code, .stdout = stdout.written(), .stderr = stderr.written() };
}

/// Checks one JSON document from fac against the exact-number rule
/// (`src/cli/json.zig`): every `x_fraction` reads back exactly with
/// `Rational.parseExact`, `x` is that value as the 6-place decimal fac
/// prints, and no decimal with a fraction part lacks its `x_fraction`. (A
/// whole number cannot lack one either: `json.zig` refuses to compile a
/// Rational written any way but as a field with its fraction.)
/// Returns how many fractions it checked.
fn checkFractions(arena: std.mem.Allocator, value: std.json.Value) !usize {
    var checked: usize = 0;
    switch (value) {
        .array => |array| for (array.items) |element| {
            checked += try checkFractions(arena, element);
        },
        .object => |object| {
            var fields = object.iterator();
            while (fields.next()) |entry| {
                const name = entry.key_ptr.*;
                checked += try checkFractions(arena, entry.value_ptr.*);
                if (std.mem.endsWith(u8, name, fac.cli.fraction_suffix)) {
                    const decimal = object.get(name[0 .. name.len - fac.cli.fraction_suffix.len]) orelse {
                        std.debug.print("{s} has no number beside it\n", .{name});
                        return error.TestUnexpectedResult;
                    };
                    switch (entry.value_ptr.*) {
                        .null => try testing.expectEqual(std.json.Value.null, decimal),
                        .string => |text| {
                            if (decimal != .number_string) {
                                std.debug.print("{s} is not beside a number\n", .{name});
                                return error.TestUnexpectedResult;
                            }
                            const exact = try Rational.parseExact(text);
                            try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{f}", .{exact.exact()}), text);
                            try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{f}", .{exact}), decimal.number_string);
                            checked += 1;
                        },
                        else => return error.TestUnexpectedResult,
                    }
                } else if (entry.value_ptr.* == .number_string and std.mem.findScalar(u8, entry.value_ptr.number_string, '.') != null) {
                    const sibling = try std.mem.concat(arena, u8, &.{ name, fac.cli.fraction_suffix });
                    if (object.get(sibling) == null) {
                        std.debug.print("{s} = {s} has no {s}\n", .{ name, entry.value_ptr.number_string, sibling });
                        return error.TestUnexpectedResult;
                    }
                }
            }
        },
        else => {},
    }
    return checked;
}

/// Runs fac with `--json` and checks the document it prints, on stdout or,
/// for a failure, on stderr.
fn checkCommand(arena: std.mem.Allocator, dir: std.Io.Dir, args: []const [:0]const u8) !usize {
    const result = try runFacIn(arena, dir, args);
    const document = if (result.code == fac.cli.exit_ok) result.stdout else result.stderr;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, document, .{ .parse_numbers = false });
    return checkFractions(arena, parsed);
}

test "every number in every command's JSON reads back exactly from its fraction" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var checked: usize = 0;
    for ([_][]const [:0]const u8{
        &.{ "items", "--json" },
        &.{ "recipes", "--json" },
        &.{ "machines", "--json" },
        &.{ "resources", "--json" },
        &.{ "nodes", "--json" },
        &.{ "nodes", "--near", "-104,000 / -203,000", "--within", "1000", "--json" },
        &.{ "help", "--json" },
    }) |args| checked += try checkCommand(a, tmp.dir, args);
    for (dataset.items) |item| checked += try checkCommand(a, tmp.dir, &.{ "item", try a.dupeSentinel(u8, item.key, 0), "--json" });
    for (dataset.recipes) |recipe| checked += try checkCommand(a, tmp.dir, &.{ "recipe", try a.dupeSentinel(u8, recipe.key, 0), "--json" });
    for (dataset.machines) |machine| checked += try checkCommand(a, tmp.dir, &.{ "machine", try a.dupeSentinel(u8, machine.key, 0), "--json" });
    // Every item planned under a state whose limits bind for most of
    // them, so the failure objects on stderr are checked too, and at
    // `max`. Items no plan takes fail as plain failures, also checked.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fac.state", .data = "power 300\norigin -104,000 / -203,000\nradius 800\nclaim BP_ResourceNode122\n" });
    for (dataset.items) |item| {
        checked += try checkCommand(a, tmp.dir, &.{ "plan", try a.dupeSentinel(u8, item.key, 0), "10/3", "--json" });
        checked += try checkCommand(a, tmp.dir, &.{ "plan", try a.dupeSentinel(u8, item.key, 0), "max", "--json" });
    }
    for ([_][]const [:0]const u8{ &.{ "state", "show", "--json" }, &.{ "state", "log", "--json" }, &.{ "state", "power", "333.333333", "--json" } }) |args| {
        checked += try checkCommand(a, tmp.dir, args);
    }
    // Pinned loosely: tens of thousands of numbers (49,860 when written),
    // not a handful.
    try testing.expect(checked > 40_000);
}

test "a plan's fractions are the plan's own numbers, and chain exactly" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rate = try Rational.init(10, 3);
    for (dataset.items, 0..) |item, index| {
        const p = fac.plan.plan(a, c, d, dataset.map, .{}, @intCast(index), rate) catch continue;
        const result = try runFacIn(a, tmp.dir, &.{ "plan", try a.dupeSentinel(u8, item.key, 0), "10/3", "--json" });
        // A plan that does not fit the map is the failure's `plan`.
        try testing.expectEqual(@as(u8, if (p.fits()) fac.cli.exit_ok else fac.cli.exit_failed), result.code);
        const document = (try std.json.parseFromSliceLeaky(std.json.Value, a, if (p.fits()) result.stdout else result.stderr, .{})).object;
        const json = if (p.fits()) document else document.get("plan").?.object;
        try testing.expectEqualStrings("10/3", json.get("per_minute_fraction").?.string);
        const steps = json.get("steps").?.array.items;
        try testing.expectEqual(p.steps.len, steps.len);
        var power = Rational.zero;
        for (p.steps, steps) |step, row| {
            const machines_exact = try Rational.parseExact(row.object.get("machines_exact_fraction").?.string);
            try testing.expect(machines_exact.eql(step.exact));
            try testing.expect((try Rational.parseExact(row.object.get("power_mw_fraction").?.string)).eql(step.power));
            // An agent can check whole machines at one clock exactly.
            const clock = try Rational.parseExact(row.object.get("clock_percent_fraction").?.string);
            const machines = Rational.int(row.object.get("machines").?.integer);
            try testing.expect((try (try machines.mul(clock)).div(.int(100))).eql(machines_exact));
            power = try power.add(step.power);
        }
        for (json.get("extraction").?.array.items) |row| {
            power = try power.add(try Rational.parseExact(row.object.get("power_mw_fraction").?.string));
        }
        // And add up the total power from the parts, with nothing lost.
        const total = try Rational.parseExact(json.get("totals").?.object.get("power_mw_fraction").?.string);
        try testing.expect(total.eql(p.power));
        try testing.expect(total.eql(power));
    }
}

// fac-view's core on the real data (`src/view/`): the map, saving, and floors.

const View = fac.view.View;

/// A view whose state log is in `in.dir`, at a fixed size.
fn testView(in: *const fac.cli.InProcess) !View {
    var v = try View.init(testing.allocator, &dataset, in.fac(), null);
    v.width = 1280;
    v.height = 720;
    return v;
}

/// Runs script lines to the end the way the window does, a frame a tick.
fn runScript(v: *View, arena: std.mem.Allocator, out: *std.Io.Writer, lines: []const []const u8) !usize {
    var runner: fac.view.Runner = .{ .lines = lines };
    var frames: usize = 0;
    while (true) : (frames += 1) {
        try testing.expect(frames < 10_000);
        v.stepFrame(fac.view.frame_dt);
        switch (try runner.tick(v, arena, out)) {
            .draw, .shot => {},
            .done, .quit => return frames,
        }
    }
}

test "a click in the middle of the map sets the origin the camera looks at, and its reach is fac nodes'" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in_v: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var v = try testView(&in_v);
    defer v.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    const frames = try runScript(&v, a, &out.writer, &.{
        "camera look -249,899 / -190,381",
        "camera dist 900",
        "settle",
        "click 639.5 359.5",
        "radius 300",
        "dump",
    });
    try testing.expect(frames > 10); // the camera eased there
    try testing.expectEqual(fac.view.command.Scene.map, v.scene);
    try testing.expectEqual(@as(i32, -249899), v.origin.?.x);
    try testing.expectEqual(@as(i32, -190381), v.origin.?.y);

    const nodes = try runFac(a, &.{ "nodes", "--near", "-249,899 / -190,381", "--within", "300", "--json" });
    const Near = struct { nodes: []const struct { id: []const u8 } };
    const near = try std.json.parseFromSliceLeaky(Near, a, nodes.stdout, .{ .ignore_unknown_fields = true });
    var in_reach: usize = 0;
    for (v.in_reach, dataset.map.nodes) |in, node| {
        if (!in) continue;
        in_reach += 1;
        for (near.nodes) |n| {
            if (std.mem.eql(u8, n.id, node.id)) break;
        } else {
            std.debug.print("{s} is in the view's reach but not fac nodes'\n", .{node.id});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(in_reach > 0);
    try testing.expectEqual(near.nodes.len, in_reach);

    // The dump is one JSON line that says the same.
    const Dump = struct { scene: []const u8, origin: ?[]const u8, radius_m: f64, in_reach: []const struct { id: []const u8 } };
    const line = std.mem.trimEnd(u8, out.written(), "\n");
    try testing.expect(std.mem.findScalar(u8, line, '\n') == null);
    const dump = try std.json.parseFromSliceLeaky(Dump, a, line, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings("map", dump.scene);
    try testing.expectEqualStrings("-249,899 / -190,381", dump.origin.?);
    try testing.expectEqual(@as(f64, 300), dump.radius_m);
    try testing.expectEqual(in_reach, dump.in_reach.len);
}

test "save appends the origin and radius through fac state, once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in_v: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var v = try testView(&in_v);
    defer v.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    _ = try runScript(&v, a, &out.writer, &.{"save"});
    try testing.expect(std.mem.startsWith(u8, v.message, "nothing to save"));
    _ = try runScript(&v, a, &out.writer, &.{ "camera look 1,000 / 2,000", "settle", "click 639.5 359.5", "radius 512.25", "save" });
    const log = try tmp.dir.readFileAlloc(testing.io, "fac.state", a, .limited(4096));
    try testing.expectEqualStrings("origin 1,000 / 2,000\nradius 512.25\n", log);
    try testing.expectEqualStrings("logged origin 1,000 / 2,000; logged radius 512.25", v.message);
    // Saving the same again logs nothing, as fac state does.
    _ = try runScript(&v, a, &out.writer, &.{"save"});
    try testing.expect(std.mem.startsWith(u8, v.message, "unchanged:"));
    try testing.expectEqualStrings(log, try tmp.dir.readFileAlloc(testing.io, "fac.state", a, .limited(4096)));
    // A new view starts where the state says.
    const in_again: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var again = try testView(&in_again);
    defer again.deinit();
    try testing.expectEqual(@as(i32, 1000), again.origin.?.x);
    try testing.expectEqual(@as(u32, 51225), again.radius_cm);
}

/// A runner that looks at the view each time fac runs, as a window drawing
/// on another thread would (`session.Background`).
const Watch = struct {
    in: *const fac.cli.InProcess,
    v: ?*View = null,
    /// Per run: the floor's block count, or null with none drawn; and
    /// whether a factory stood on the map.
    floors: [8]?usize = undefined,
    factories: [8]bool = undefined,
    runs: usize = 0,

    fn runner(w: *Watch) fac.view.Fac {
        return .{ .context = w, .runFn = run };
    }

    fn run(context: *const anyopaque, arena: std.mem.Allocator, args: []const [:0]const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) fac.view.Fac.Error!u8 {
        const w: *Watch = @ptrCast(@alignCast(@constCast(context)));
        if (w.v) |v| {
            // Read all of it, as drawing does: a block's label and machine.
            const floor = v.laidFloor();
            if (floor) |f| for (f.blocks) |b| std.debug.assert(b.label.len > 0 and b.machine.name.len > 0);
            w.floors[w.runs] = if (floor) |f| f.blocks.len else null;
            w.factories[w.runs] = v.factory != null;
            w.runs += 1;
        }
        return w.in.fac().run(arena, args, stdout, stderr);
    }
};

test "while fac lays a floor or a factory out again, the view still holds the last one whole" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in_v: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var watch: Watch = .{ .in = &in_v };
    var v = try View.init(testing.allocator, &dataset, watch.runner(), null);
    defer v.deinit();
    v.width = 1280;
    v.height = 720;
    try v.setScene(.floor, &.{ "rip", "5" });
    const rip = v.laidFloor().?.blocks.len;
    v.setOrigin(.{ .x = -249899, .y = -190381 });
    try v.layFactory(&.{ "rip", "5" }, &.{ "rip", "5" }, null, 0);
    try testing.expect(v.factory != null);

    watch.v = &v;
    try v.setScene(.floor, &.{ "computer", "1" });
    try v.layFactory(&.{ "computer", "1" }, &.{ "computer", "1" }, null, 0);
    // The floor run saw rip 5's floor; the factory's two runs (its floor,
    // then its plan) saw computer 1's floor and the factory as it stood.
    try testing.expectEqual(@as(usize, 3), watch.runs);
    try testing.expectEqual(@as(?usize, rip), watch.floors[0]);
    const computer = v.laidFloor().?.blocks.len;
    try testing.expect(computer != rip);
    try testing.expectEqual(@as(?usize, computer), watch.floors[1]);
    try testing.expectEqual(@as(?usize, computer), watch.floors[2]);
    try testing.expect(watch.factories[0] and watch.factories[1] and watch.factories[2]);
    try testing.expect(v.factory != null);
}

test "a floor scene draws what fac layout floor answers, machines inside their blocks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in_v: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var v = try testView(&in_v);
    defer v.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    _ = try runScript(&v, a, &out.writer, &.{ "scene floor rip 5 --pass 'iron ore'", "settle", "dump" });
    const laid = v.laidFloor() orelse {
        std.debug.print("no floor: {s}\n", .{v.message});
        return error.TestUnexpectedResult;
    };
    const answer = try runFacIn(a, tmp.dir, &.{ "layout", "floor", "rip", "5", "--pass", "iron ore", "--json" });
    try testing.expectEqual(@as(u8, 0), answer.code);
    const Counts = struct { blocks: []const struct { machines: u64 }, belts: []const std.json.Value, inputs: []const std.json.Value, outputs: []const std.json.Value };
    const counts = try std.json.parseFromSliceLeaky(Counts, a, answer.stdout, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(counts.blocks.len, laid.blocks.len);
    try testing.expectEqual(counts.belts.len, laid.belts.len);
    try testing.expectEqual(counts.inputs.len, laid.inputs.len);
    try testing.expectEqual(counts.outputs.len, laid.outputs.len);
    // The excess ore passes through to the output side.
    var passed = false;
    for (laid.outputs) |t| passed = passed or (std.mem.eql(u8, t.item.key, "Desc_OreIron_C") and t.passed_per_minute > 0);
    try testing.expect(passed);
    // Every machine is a box inside its block's cells; none overlap.
    const boxes = try v.machineBoxes(a);
    var machines: usize = 0;
    for (laid.blocks) |b| machines += b.machines;
    try testing.expectEqual(machines, boxes.len);
    const cell = laid.cell_m * 100;
    var plain = try a.alloc(fac.space.Box, boxes.len);
    for (boxes, 0..) |box, i| {
        const b = laid.blocks[box.block];
        const area: fac.space.Box = .{
            .min = .{ .x = b.at.x * cell, .y = b.at.y * cell, .z = 0 },
            .max = .{ .x = (b.at.x + b.at.width) * cell, .y = (b.at.y + b.at.height) * cell, .z = std.math.maxInt(i32) },
        };
        try testing.expect(area.contains(box.box));
        plain[i] = box.box;
    }
    try testing.expectEqual(@as(usize, 0), (try fac.space.overlaps(a, plain)).len);
    // The HUD and labels say it in words.
    const lines = try v.hud(a);
    try testing.expectEqualStrings("fac layout floor rip 5 --pass iron ore", lines[0]);
    try testing.expect((try v.labels(a)).len >= laid.blocks.len);
}

test "a floor fac cannot lay out shows fac's own failure" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in_v: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var v = try testView(&in_v);
    defer v.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    _ = try runScript(&v, a, &out.writer, &.{ "scene floor zzzz 1", "dump" });
    try testing.expect(v.laidFloor() == null);
    const answer = try runFacIn(a, tmp.dir, &.{ "layout", "floor", "zzzz", "1", "--json" });
    const Failure = struct { message: []const u8 };
    const failure = try std.json.parseFromSliceLeaky(Failure, a, answer.stderr, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(failure.message, v.message);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"error\":") != null);
}

test "a script stops at a bad line and names it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in_v: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var v = try testView(&in_v);
    defer v.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    var runner: fac.view.Runner = .{ .lines = &.{ "# a comment", "", "camera top", "fly 3" } };
    try testing.expectError(error.Unknown, runner.tick(&v, a, &out.writer));
    try testing.expectEqual(@as(usize, 4), runner.failed_line);
    // shot and quit come back to the window.
    runner = .{ .lines = &.{ "shot a.png", "quit" } };
    try testing.expectEqualStrings("a.png", (try runner.tick(&v, a, &out.writer)).shot);
    try testing.expectEqual(fac.view.Runner.Step.quit, try runner.tick(&v, a, &out.writer));
}

test "a script sets its size first or not at all, since the window opens at it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in_v: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var v = try testView(&in_v);
    defer v.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    var runner: fac.view.Runner = .{ .lines = &.{ "# size comes first", "size 640 480", "camera top", "quit" } };
    try testing.expectEqual(fac.view.Runner.Step.quit, try runner.tick(&v, a, &out.writer));
    try testing.expectEqual(@as(u32, 640), v.width);
    runner = .{ .lines = &.{ "camera top", "size 1920 1080" } };
    try testing.expectError(error.SizeNotFirst, runner.tick(&v, a, &out.writer));
    try testing.expectEqual(@as(usize, 2), runner.failed_line);
    try testing.expectEqual(@as(u32, 640), v.width);
}

fn testSession(in: *const fac.cli.InProcess, design_path: []const u8, out: *std.Io.Writer, scratch: std.mem.Allocator) !fac.session.Session {
    var why: []const u8 = "";
    var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{
        .kind = .design,
        .design_path = design_path,
        .decisions = &.{.{ .goal = &.{ "rip", "5" } }},
    }, out, scratch, &why);
    s.view.width = 1280;
    s.view.height = 720;
    return s;
}

test "a session sees the state log and its design file change from outside" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var out: std.Io.Writer.Allocating = .init(a);
    var s = try testSession(&in, "rip.design", &out.writer, a);
    defer s.deinit();

    // Another shell, or an agent, logs a radius.
    var fac_out: std.Io.Writer.Allocating = .init(a);
    try testing.expectEqual(@as(u8, 0), try in.fac().run(a, &.{ "state", "radius", "500" }, &fac_out.writer, &fac_out.writer));
    out.clearRetainingCapacity();
    try s.poll(&out.writer);
    try testing.expectEqualStrings("the state log changed: origin none, radius 500 m\n", out.written());
    try testing.expectEqual(@as(u32, 500 * 100), s.view.radius_cm);

    // And edits the design file by hand.
    const before = try tmp.dir.readFileAlloc(testing.io, "rip.design", a, .limited(1 << 16));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "rip.design", .data = try std.mem.concat(a, u8, &.{ before, "pass iron ore\n" }) });
    out.clearRetainingCapacity();
    try s.poll(&out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "the design file changed: rip 5; pass iron ore; 84 x 30 m"));
    try testing.expectEqual(@as(usize, 1), s.design.passes.len);

    // Nothing more changed: nothing more is said.
    out.clearRetainingCapacity();
    try s.poll(&out.writer);
    try testing.expectEqualStrings("", out.written());

    // A file that no longer reads keeps the design as it was.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "rip.design", .data = "goal rip 5\nfly away\n" });
    out.clearRetainingCapacity();
    try s.poll(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), "line 2 is not a decision") != null);
    try testing.expectEqual(@as(usize, 1), s.design.passes.len);
}

test "a session's recording replays to the same design, place, and camera" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var out: std.Io.Writer.Allocating = .init(a);
    var err: std.Io.Writer.Allocating = .init(a);

    var first = try testSession(&in, "one.design", &out.writer, a);
    defer first.deinit();
    var recording: std.Io.Writer.Allocating = .init(a);
    first.startRecording(&recording.writer);
    try testing.expectEqual(@as(u8, 0), try first.runScript(&.{
        "camera orbit 30 40",
        "camera dist 120",
        "settle",
        "click 640 360", // selects; not a decision
        "pass iron ore",
        "drag 40 10",
        "drag 40 10",
        "in north",
        "scene map",
        "camera look -60,000 / -212,000",
        "camera dist 1600",
        "settle",
        "click 639.5 359.5",
        "radius 400",
        "show",
    }, "s.txt", &out.writer, &err.writer));
    const recorded = recording.written();
    // Clicks are kept as what they meant; drags as where they ended.
    try testing.expect(std.mem.find(u8, recorded, "click") == null);
    try testing.expect(std.mem.find(u8, recorded, "drag") == null);
    try testing.expect(std.mem.find(u8, recorded, "place -60,000 / -212,000") != null);
    try testing.expect(std.mem.find(u8, recorded, "show") == null);

    var second = try testSession(&in, "two.design", &out.writer, a);
    defer second.deinit();
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, recorded, '\n');
    while (it.next()) |line| try lines.append(a, line);
    try testing.expectEqual(@as(u8, 0), try second.runScript(lines.items, "r.txt", &out.writer, &err.writer));

    try testing.expect(first.design.eql(second.design));
    try testing.expectEqual(first.view.origin, second.view.origin);
    try testing.expectEqual(first.view.radius_cm, second.view.radius_cm);
    try testing.expectEqual(first.view.scene, second.view.scene);
    const p = first.view.camera.goal;
    const q = second.view.camera.goal;
    for (0..3) |k| try testing.expectApproxEqAbs(p.target[k], q.target[k], 0.01);
    try testing.expectApproxEqAbs(p.yaw, q.yaw, 0.01);
    try testing.expectApproxEqAbs(p.pitch, q.pitch, 0.01);
    try testing.expectApproxEqAbs(p.distance, q.distance, 0.01);
    try testing.expectEqualStrings(
        try tmp.dir.readFileAlloc(testing.io, "one.design", a, .limited(1 << 16)),
        try tmp.dir.readFileAlloc(testing.io, "two.design", a, .limited(1 << 16)),
    );
}

test "a pass made from the floor's own input reads whole after the floor is laid out again" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var out: std.Io.Writer.Allocating = .init(a);
    var s = try testSession(&in, "rip.design", &out.writer, a);
    defer s.deinit();
    var recording: std.Io.Writer.Allocating = .init(a);
    s.startRecording(&recording.writer);
    // As the window's P key makes it: the item's name in the scene's memory,
    // which the decision lays out again.
    const laid = s.view.laidFloor().?;
    var k: usize = 0;
    while (!std.ascii.eqlIgnoreCase(laid.inputs[k].item.name, "iron ore")) k += 1;
    out.clearRetainingCapacity();
    _ = try s.apply(a, .{ .pass = laid.inputs[k].item.name }, &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "logged pass Iron Ore: "));
    try testing.expect(std.mem.endsWith(u8, recording.written(), "pass Iron Ore\n"));
    try testing.expectEqualStrings("Iron Ore", s.design.passes[0]);
}

test "undo takes back this session's decisions only, unchanged ones included" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "rip.design", .data = "goal rip 5\npass iron ore\n" });
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var out: std.Io.Writer.Allocating = .init(a);
    var why: []const u8 = "";
    var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .design, .design_path = "rip.design" }, &out.writer, a, &why);
    defer s.deinit();
    const said = struct {
        fn line(session: *fac.session.Session, al: std.mem.Allocator, o: *std.Io.Writer.Allocating, text: []const u8) ![]const u8 {
            o.clearRetainingCapacity();
            _ = try session.applyLine(al, text, &o.writer);
            return o.written();
        }
    };
    try testing.expectEqualStrings("nothing of this session's to undo: an earlier decision comes out of rip.design when you remove its line\n", try said.line(&s, a, &out, "undo"));
    try testing.expect(std.mem.startsWith(u8, try said.line(&s, a, &out, "in north"), "logged in north"));
    try testing.expectEqualStrings("unchanged: the design already says so\n", try said.line(&s, a, &out, "pass iron ore"));
    try testing.expectEqualStrings("undid pass iron ore: it had changed nothing\n", try said.line(&s, a, &out, "undo"));
    try testing.expect(std.mem.startsWith(u8, try said.line(&s, a, &out, "undo"), "undid in north"));
    try testing.expect(std.mem.startsWith(u8, try said.line(&s, a, &out, "undo"), "nothing of this session's to undo"));
    try testing.expectEqualStrings("rip 5; pass iron ore", try s.design.summary(a));
    try testing.expectEqualStrings("goal rip 5\npass iron ore\nin north\nundo\n", try tmp.dir.readFileAlloc(testing.io, "rip.design", a, .limited(1 << 16)));
}

test "a recording with undos replays to the same design on the file it changed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var out: std.Io.Writer.Allocating = .init(a);
    var err: std.Io.Writer.Allocating = .init(a);
    var recording: std.Io.Writer.Allocating = .init(a);
    var first = try testSession(&in, "rip.design", &out.writer, a);
    first.startRecording(&recording.writer);
    try testing.expectEqual(@as(u8, 0), try first.runScript(&.{ "goal rip 5", "in north", "pass iron ore", "in north", "undo", "undo", "goal rip 10", "goal rip 5", "undo" }, "s.txt", &out.writer, &err.writer));
    const want = try first.design.summary(a);
    first.deinit();
    try testing.expectEqualStrings("rip 10; in north", want);

    var second = try testSession(&in, "rip.design", &out.writer, a);
    defer second.deinit();
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, recording.written(), '\n');
    while (it.next()) |line| try lines.append(a, line);
    try testing.expectEqual(@as(u8, 0), try second.runScript(lines.items, "r.txt", &out.writer, &err.writer));
    try testing.expectEqualStrings(want, try second.design.summary(a));
}

test "a decision keeps an edit made outside since the last look, and shows it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var out: std.Io.Writer.Allocating = .init(a);
    var s = try testSession(&in, "rip.design", &out.writer, a);
    defer s.deinit();
    // The file grows by a line no poll has seen, then the session decides.
    const before = try tmp.dir.readFileAlloc(testing.io, "rip.design", a, .limited(1 << 16));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "rip.design", .data = try std.mem.concat(a, u8, &.{ before, "pass iron ore\n" }) });
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "in north", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "the design file changed: rip 5; pass iron ore;"));
    try testing.expect(std.mem.find(u8, out.written(), "\nlogged in north") != null);
    try testing.expectEqualStrings("rip 5; pass iron ore; in north", try s.design.summary(a));
    const after = try tmp.dir.readFileAlloc(testing.io, "rip.design", a, .limited(1 << 16));
    try testing.expect(std.mem.endsWith(u8, after, "goal rip 5\npass iron ore\nin north\n"));
    // The session's undo takes back its own line, and not the one written
    // outside.
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "undo", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "undid in north"));
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "undo", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "nothing of this session's to undo"));
    try testing.expectEqualStrings("rip 5; pass iron ore", try s.design.summary(a));

    // A file that no longer reads is not appended to.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "rip.design", .data = "goal rip 5\nfly away\n" });
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "out south", &out.writer);
    try testing.expect(std.mem.endsWith(u8, out.written(), "not logged: rip.design line 2 is not a decision: 'fly away'; fix it first\n"));
    try testing.expectEqualStrings("goal rip 5\nfly away\n", try tmp.dir.readFileAlloc(testing.io, "rip.design", a, .limited(1 << 16)));
}

fn expectOrigin(origin: anytype, x: i32, y: i32) !void {
    const o = origin orelse return error.TestExpectedOrigin;
    try testing.expectEqual(x, o.x);
    try testing.expectEqual(y, o.y);
}

test "a design shows its place on the map, else the state's origin, which save and show keep apart" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var fac_out: std.Io.Writer.Allocating = .init(a);
    try testing.expectEqual(@as(u8, 0), try in.fac().run(a, &.{ "state", "origin", "-60,000 / -212,000" }, &fac_out.writer, &fac_out.writer));
    var out: std.Io.Writer.Allocating = .init(a);
    var s = try testSession(&in, "rip.design", &out.writer, a);
    defer s.deinit();
    try expectOrigin(s.view.origin, -60_000, -212_000);

    _ = try s.applyLine(a, "place 0 / 0", &out.writer);
    try expectOrigin(s.view.origin, 0, 0);
    // A radius from another shell: the state's origin is still its own.
    try testing.expectEqual(@as(u8, 0), try in.fac().run(a, &.{ "state", "radius", "500" }, &fac_out.writer, &fac_out.writer));
    out.clearRetainingCapacity();
    try s.poll(&out.writer);
    try testing.expectEqualStrings("the state log changed: origin -60,000 / -212,000, radius 500 m\n", out.written());
    try expectOrigin(s.view.origin, 0, 0);

    // Undoing the place puts the state's origin back, so save changes nothing.
    _ = try s.applyLine(a, "undo", &out.writer);
    try expectOrigin(s.view.origin, -60_000, -212_000);
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "save", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "unchanged"));
}

test "a design's factory stands on the map at its place, turns with turn, and takes its nodes onto a bus" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var fac_out: std.Io.Writer.Allocating = .init(a);
    // A radius, so fac picks nodes in reach of the place; no origin.
    try testing.expectEqual(@as(u8, 0), try in.fac().run(a, &.{ "state", "radius", "500" }, &fac_out.writer, &fac_out.writer));
    var out: std.Io.Writer.Allocating = .init(a);
    var s = try testSession(&in, "rip.design", &out.writer, a);
    defer s.deinit();
    // No place and no origin yet: nothing stands on the map, and it says why.
    try testing.expect(s.view.factory == null);
    try testing.expect(std.mem.indexOf(u8, s.view.factory_note, "click the map") != null);

    // BP_ResourceNode207, a pure iron node, stands at 273,730 / -148,173.
    _ = try s.applyLine(a, "place 273,730 / -148,173", &out.writer);
    const g = s.view.factory orelse return error.TestExpectedFactory;
    try testing.expectEqual(@as(u16, 0), g.degrees);
    try testing.expectEqual(@as(f64, 2737.30), g.center[0]);
    try testing.expectEqual(@as(f64, -1481.73), g.center[1]);
    const buses = try g.buses(a);
    try testing.expect(buses.len >= 1);
    var found = false;
    for (buses) |bus| {
        try testing.expectEqualStrings("Iron Ore", bus.item.name);
        for (bus.spurs) |spur| found = found or std.mem.eql(u8, spur.id, "BP_ResourceNode207");
    }
    try testing.expect(found);
    // The box's middle is the place, the box as big as fac's floor.
    const corners = g.corners();
    try testing.expectApproxEqAbs(g.center[0], (corners[0][0] + corners[2][0]) / 2, 1e-9);
    try testing.expectApproxEqAbs(g.center[1], (corners[0][1] + corners[2][1]) / 2, 1e-9);

    // A turn is a decision: the box turns about its middle, and the floor
    // fac laid out is the same one.
    const width = g.widthM();
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "turn 90", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "logged turn 90"));
    const turned = s.view.factory orelse return error.TestExpectedFactory;
    try testing.expectEqual(@as(u16, 90), turned.degrees);
    try testing.expectEqual(width, turned.widthM());
    try testing.expectEqual(fac.view.command.Side.north, turned.sideNow(.west));
    try testing.expectEqual(@as(f64, 2737.30), turned.center[0]);
    // Turning where it already faces logs nothing; turning back and undo too.
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "turn 90", &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "unchanged") != null);
    _ = try s.applyLine(a, "undo", &out.writer);
    _ = try s.applyLine(a, "undo", &out.writer);
    try testing.expectEqual(@as(u16, 0), s.view.factory.?.degrees);

    // Any whole degree turns the box about its middle, and facing a point
    // is the turn that does it: the design file keeps the degrees.
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "turn 15", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "logged turn 15"));
    const slight = s.view.factory orelse return error.TestExpectedFactory;
    try testing.expectEqual(@as(u16, 15), slight.degrees);
    try testing.expectEqual(@as(u16, 285), slight.bearing(.west));
    for (slight.corners()) |corner| {
        const away = std.math.hypot(corner[0] - slight.center[0], corner[1] - slight.center[1]);
        try testing.expectApproxEqAbs(std.math.hypot(width / 2, slight.heightM() / 2), away, 1e-9);
    }
    out.clearRetainingCapacity();
    // North of the middle: the input side (west at no turn) faces north at 90.
    _ = try s.applyLine(a, "turn toward 273,730 / -158,173", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "logged turn 90"));
    try testing.expectEqual(@as(u16, 90), s.view.factory.?.degrees);
    const design_text = try tmp.dir.readFileAlloc(testing.io, "rip.design", a, .limited(1 << 16));
    try testing.expect(std.mem.indexOf(u8, design_text, "toward") == null);
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "turn toward 273,730 / -148,173", &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "middle") != null);

    // The dump says where the box stands, which sides, and each bus.
    _ = try s.applyLine(a, "undo", &out.writer);
    _ = try s.applyLine(a, "undo", &out.writer);
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "turn 180", &out.writer);
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "dump", &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"turn_degrees\":180") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"in\":\"east\",\"out\":\"west\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "BP_ResourceNode207") != null);

    // Laying the factory out asks fac as if the player stood at the place,
    // and logs nothing: the player's log still holds only its radius.
    const log = try tmp.dir.readFileAlloc(testing.io, "fac.state", a, .limited(4096));
    try testing.expectEqualStrings("radius 500\n", log);
}

test "the factory's box moves apart from the origin its nodes are picked around" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var fac_out: std.Io.Writer.Allocating = .init(a);
    try testing.expectEqual(@as(u8, 0), try in.fac().run(a, &.{ "state", "radius", "500" }, &fac_out.writer, &fac_out.writer));
    var out: std.Io.Writer.Allocating = .init(a);
    var s = try testSession(&in, "rip.design", &out.writer, a);
    defer s.deinit();
    _ = try s.applyLine(a, "place 273,730 / -148,173", &out.writer);
    // Copies: laying the factory out again resets the memory it stands in.
    const before = s.view.factory orelse return error.TestExpectedFactory;
    const before_ids = try spurIds(a, before);
    try testing.expect(before_ids.len > 0);
    const before_bus = (try before.buses(a))[0];
    const was_along = before_bus.spurs[0].along_m;
    const was_across = before_bus.spurs[0].across_m;
    const was_buses = (try before.buses(a)).len;

    // Standing elsewhere: the box moves, the origin, the radius, and the
    // nodes fac picked do not; the spurs are measured from the new spot.
    _ = try s.applyLine(a, "stand 273,730 / -146,173", &out.writer);
    const moved = s.view.factory orelse return error.TestExpectedFactory;
    try expectOrigin(s.view.origin, 273_730, -148_173);
    try testing.expectEqual(@as(f64, 2737.30), moved.center[0]);
    try testing.expectEqual(@as(f64, -1461.73), moved.center[1]);
    const moved_ids = try spurIds(a, moved);
    try testing.expectEqualStrings(before_ids, moved_ids);
    try testing.expectEqual(was_buses, (try moved.buses(a)).len);
    const now = (try moved.buses(a))[0].spurs[0];
    try testing.expect(was_along != now.along_m or was_across != now.across_m);

    // A Ctrl-click moves the box; a click that asks to place moves the
    // origin. A plain click moves neither. The middle of the screen is the
    // point the camera looks at.
    _ = try s.applyLine(a, "scene map", &out.writer);
    _ = try s.applyLine(a, "camera look 270,000 / -150,000", &out.writer);
    _ = try s.applyLine(a, "camera top", &out.writer);
    s.view.camera.snap();
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "click 639.5 359.5", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "nothing moves"));
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "click 639.5 359.5 move", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "logged stand 270,000 / -150,000"));
    try expectOrigin(s.view.origin, 273_730, -148_173);
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "click 639.5 359.5 place", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "logged place 270,000 / -150,000"));
    try expectOrigin(s.view.origin, 270_000, -150_000);

    // Undo takes the stand back first, in order.
    _ = try s.applyLine(a, "undo", &out.writer);
    try expectOrigin(s.view.origin, 273_730, -148_173);
}

fn spurIds(arena: std.mem.Allocator, g: fac.view.ghost.Ghost) ![]const u8 {
    var ids: std.ArrayList(u8) = .empty;
    for (try g.buses(arena)) |bus| for (bus.spurs) |spur| try ids.appendSlice(arena, try arena.dupe(u8, spur.id));
    return ids.items;
}

test "a factory with no radius to pick nodes in says so" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var out: std.Io.Writer.Allocating = .init(a);
    var s = try testSession(&in, "rip.design", &out.writer, a);
    defer s.deinit();
    _ = try s.applyLine(a, "place 273,730 / -148,173", &out.writer);
    try testing.expect(s.view.factory != null);
    try testing.expect(std.mem.indexOf(u8, s.view.factory_note, "set a radius") != null);
    for (try s.view.factory.?.buses(a)) |bus| try testing.expectEqual(@as(usize, 0), bus.spurs.len);

    // Saving a radius lets fac pick nodes: the ghost's buses fill in.
    _ = try s.applyLine(a, "radius 500", &out.writer);
    _ = try s.applyLine(a, "save", &out.writer);
    try testing.expectEqualStrings("", s.view.factory_note);
    var spurs: usize = 0;
    for (try s.view.factory.?.buses(a)) |bus| spurs += bus.spurs.len;
    try testing.expect(spurs > 0);
}

test "a design's transport line stands the box on it: its ingress at the place, its input along the line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var out: std.Io.Writer.Allocating = .init(a);
    var s = try testSession(&in, "rip.design", &out.writer, a);
    defer s.deinit();
    _ = try s.applyLine(a, "place -104,000 / -203,000", &out.writer);
    _ = try s.applyLine(a, "radius 100", &out.writer);
    _ = try s.applyLine(a, "save", &out.writer);
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "toward -40,000 / -140,000", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "logged toward -40,000 / -140,000"));
    const g = s.view.factory.?;
    const l = g.line.?;
    // The line as fac planned it: from the place, the iron 900 m out.
    try testing.expectEqual(fac.view.ghost.Point{ -1040, -2030 }, l.from);
    try testing.expectEqual(@as(usize, 2), l.stations.len);
    try testing.expectEqual(@as(usize, 1), l.stations[1].joins.len);
    try testing.expect(g.siteOf(l.stations[1].joins[0].id) != null);
    // No trunk of the view's own, and the box stands on the line.
    try testing.expectEqual(@as(usize, 0), (try g.buses(a)).len);
    const at = g.ingressAt().?;
    try testing.expect(@abs(at[0] - -1040) < 1e-6 and @abs(at[1] - -2030) < 1e-6);
    // The input faces along the line: south-east (y runs south), about
    // 135 degrees clockwise from north.
    const in_side = fac.view.command.parseSide(g.floor.in).?;
    const want = std.math.atan2(@as(f64, 640), @as(f64, -630)) * 180 / std.math.pi;
    try testing.expect(@abs(@as(f64, @floatFromInt(g.bearing(in_side))) - want) <= 0.5);
    // The floor took one ingress.
    try testing.expect(g.floor.ingress != null);

    // With a line, the box is not placed by hand; a click moves the place.
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "turn 90", &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "toward none") != null);
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "stand -100,000 / -200,000", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "not logged"));

    // fac's own line, then none: the box as placed by hand, with its trunk.
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "toward best", &out.writer);
    try testing.expect(s.view.factory.?.line.?.chosen);
    _ = try s.applyLine(a, "toward none", &out.writer);
    try testing.expect(s.view.factory.?.line == null);
    try testing.expectEqualStrings("rip 5; place -104,000 / -203,000", try s.design.summary(a));
    const file = try tmp.dir.readFileAlloc(testing.io, "rip.design", a, .limited(1 << 16));
    try testing.expect(std.mem.endsWith(u8, file, "toward -40,000 / -140,000\ntoward best\ntoward none\n"));
}

test "the window's hint says what a click will do, and keys that would lose work ask first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var out: std.Io.Writer.Allocating = .init(a);
    var why: []const u8 = "";
    var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .map }, &out.writer, a, &why);
    defer s.deinit();
    s.view.width = 1280;
    s.view.height = 720;
    for ([_][]const u8{ "camera look -60,000 / -212,000", "camera dist 1600", "radius 400" }) |line| _ = try s.applyLine(a, line, &out.writer);
    s.view.camera.snap();
    const x = 639.5;
    const y = 359.5;

    // Nothing planned: a click sets the origin, and no key asks first.
    try testing.expectEqualStrings("click: set the origin here", (try s.clickHint(a, x, y, .plain)).?);
    for ([_]fac.view.Command{ .commit, .drop, .quit }) |c| try testing.expect(try s.askFirst(a, c) == null);
    _ = try s.applyLine(a, "origin -60,000 / -212,000", &out.writer);
    // With an origin, a plain click moves nothing; a Ctrl-click moves it.
    try testing.expectEqualStrings("click: nothing moves; ctrl-click moves the origin here", (try s.clickHint(a, x + 200, y, .plain)).?);
    try testing.expectEqualStrings("ctrl-click: move the origin here", (try s.clickHint(a, x + 200, y, .move)).?);
    const origin_before = s.view.origin.?;
    _ = try s.applyLine(a, "click 839.5 359.5", &out.writer);
    try testing.expectEqual(origin_before, s.view.origin.?);
    _ = try s.applyLine(a, "click 839.5 359.5 move", &out.writer);
    try testing.expect(s.view.origin.?.x != origin_before.x);
    _ = try s.applyLine(a, "origin -60,000 / -212,000", &out.writer);

    // A planned factory only the session keeps: a plain click moves
    // nothing, a Ctrl-click moves its box, a Shift-click its place, and
    // commit, drop, and quit each ask first.
    _ = try s.applyLine(a, "plan rip 5", &out.writer);
    try testing.expectEqualStrings("click: nothing moves; ctrl-click moves planned factory 1's box here, shift-click its place", (try s.clickHint(a, x, y, .plain)).?);
    try testing.expectEqualStrings("ctrl-click: move planned factory 1's box here; shift-click: its place", (try s.clickHint(a, x, y, .move)).?);
    try testing.expectEqualStrings("shift-click: move planned factory 1's place here; fac picks its nodes around it", (try s.clickHint(a, x, y, .place)).?);
    try testing.expect(std.mem.indexOf(u8, (try s.askFirst(a, .commit)).?.prompt, "Press C again") != null);
    try testing.expect(std.mem.indexOf(u8, (try s.askFirst(a, .drop)).?.prompt, "Press Del again") != null);
    try testing.expect(std.mem.startsWith(u8, (try s.askFirst(a, .quit)).?.prompt, "Quit and lose planned factory 1?"));
    try testing.expect(try s.askFirst(a, .camera_fit) == null);

    // A plain click, the slip a person makes, leaves the factory as it was.
    try testing.expectEqual(fac.session.Session.MapClick.keep, s.mapClick(s.view.pickMap(x + 200, y).?, .plain));
    const summary_before = try a.dupe(u8, try s.design.summary(a));
    _ = try s.applyLine(a, "click 839.5 359.5", &out.writer);
    try testing.expectEqualStrings(summary_before, try s.design.summary(a));
    try testing.expect(s.design.stand == null);

    // The Ctrl-click does what its hint said: the box moves, the place
    // stays, and U takes it back.
    const hinted = s.mapClick(s.view.pickMap(x + 200, y).?, .move);
    try testing.expectEqual(fac.session.Session.MapClick.stand, hinted);
    _ = try s.applyLine(a, "click 839.5 359.5 move", &out.writer);
    try testing.expect(s.design.stand != null);
    try testing.expectEqual(@as(i32, -60000), s.design.place.?.x);
    _ = try s.applyLine(a, "undo", &out.writer);
    try testing.expect(s.design.stand == null);
    _ = try s.applyLine(a, "click 839.5 359.5 move", &out.writer);
    try testing.expect(s.design.stand != null);

    // Kept in a file, a planned factory drops and quits at once; a commit
    // still asks, since it logs to the state.
    _ = try s.applyLine(a, "save keep.design", &out.writer);
    try testing.expect(try s.askFirst(a, .drop) == null);
    try testing.expect(try s.askFirst(a, .quit) == null);
    try testing.expect(try s.askFirst(a, .commit) != null);
}

test "the window's ? list says what each key does now, or why it does nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var out: std.Io.Writer.Allocating = .init(a);
    var why: []const u8 = "";
    var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .map }, &out.writer, a, &why);
    defer s.deinit();
    s.view.width = 1280;
    s.view.height = 720;

    // Nothing planned: the factory's keys say how to start one; the
    // camera's always act; a key with no reason to give gives none.
    try testing.expectEqualStrings("no planned factory yet: type 'plan <item> <rate>' to start one, such as 'plan rip 5'", (try s.keyWhy(a, "P")).?);
    try testing.expect(std.mem.indexOf(u8, (try s.keyWhy(a, "C")).?, "type 'plan <item> <rate>'") != null);
    try testing.expectEqualStrings("no origin yet: click the map first", (try s.keyWhy(a, "S")).?);
    try testing.expect(try s.keyWhy(a, "F") == null);
    try testing.expect(try s.keyWhy(a, "Q") == null);
    // Every key is listed once, and each that does nothing says why.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (try s.keyGroups(a)) |group| for (group.keys) |k| {
        if (!std.mem.eql(u8, k.key, "Click")) try testing.expect(!(try seen.fetchPut(a, k.key, {}) != null));
        try testing.expect(k.does.len > 0);
    };

    // A planned factory: its keys act, 1-9 waits on a scout, and the
    // sides name the next.
    _ = try s.applyLine(a, "origin -60,000 / -212,000", &out.writer);
    _ = try s.applyLine(a, "plan rip 5", &out.writer);
    try testing.expect(try s.keyWhy(a, "C") == null);
    try testing.expect(try s.keyWhy(a, "S") == null);
    try testing.expectEqualStrings("on the floor: M shows it", (try s.keyWhy(a, "P")).?);
    try testing.expectEqualStrings("no scout yet: Shift-S scouts first", (try s.keyWhy(a, "1-9")).?);
    var sides = false;
    for (try s.keyGroups(a)) |group| for (group.keys) |k| {
        if (std.mem.eql(u8, k.key, "I")) sides = std.mem.eql(u8, k.does, "turn the input side: west now, north next");
    };
    try testing.expect(sides);

    // On the floor, P waits on a selected input, and R and L are the map's.
    _ = try s.applyLine(a, "scene floor", &out.writer);
    try testing.expectEqualStrings("nothing to pass: click an input or an output on the floor first", (try s.keyWhy(a, "P")).?);
    try testing.expectEqualStrings("on the map: M shows it", (try s.keyWhy(a, "R")).?);
    try testing.expectEqualStrings("on the map: M shows it", (try s.keyWhy(a, "[ ]")).?);

    // The HUD's key lines fit a 1280-pixel window at 8 pixels a letter,
    // with its margins.
    for (try s.hud(a)) |line| {
        if (std.mem.indexOf(u8, line, "?") == null and !std.mem.startsWith(u8, line, "Keys:")) continue;
        try testing.expect(line.len * 8 + 24 <= 1280);
    }
}

test "a decision that makes the plan too big for the state says why, and how it would fit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    _ = try runFacIn(a, tmp.dir, &.{ "state", "power", "50" });
    var out: std.Io.Writer.Allocating = .init(a);
    var why: []const u8 = "";
    var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .map }, &out.writer, a, &why);
    defer s.deinit();
    _ = try s.applyLine(a, "origin -60,000 / -212,000", &out.writer);
    _ = try s.applyLine(a, "plan rip 5 rotor 4", &out.writer);
    _ = try s.applyLine(a, "turn 15", &out.writer);
    try testing.expect(std.mem.indexOf(u8, s.view.message, "does not fit: power: needs up to 86.375 MW, budget 50 MW. To fit, lower the goals to 'goal Reinforced Iron Plate 2.89 Rotor 2.31'") != null);
    var said = false;
    for (try s.hud(a)) |line| said = said or std.mem.startsWith(u8, line, "  It does not fit: power");
    try testing.expect(said);
}

test "a click picks a factory of the world, a second goes inside, and the map frames them all" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var fac_out: std.Io.Writer.Allocating = .init(a);
    for ([_][]const [:0]const u8{
        &.{ "state", "origin", "-104,000 / -203,000" },
        &.{ "state", "radius", "100" },
        &.{ "state", "commit", "rip", "5", "--toward", "-40,000 / -140,000" },
        &.{ "state", "origin", "-58,996 / -224,575" },
        &.{ "state", "commit", "iron ingot", "30" },
    }) |args| try testing.expectEqual(@as(u8, 0), try in.fac().run(a, args, &fac_out.writer, &fac_out.writer));
    var out: std.Io.Writer.Allocating = .init(a);
    var why: []const u8 = "";
    var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .map }, &out.writer, a, &why);
    defer s.deinit();
    s.view.width = 1280;
    s.view.height = 720;

    // Framed, every factory's middle is on the screen, and none is under
    // a panel that covers the window's top left.
    s.view.covered = .{ 640, 250 };
    _ = try s.applyLine(a, "camera fit", &out.writer);
    s.view.camera.snap();
    for (s.view.world.?.factories) |wf| {
        const g = wf.ghost.?;
        const p = s.view.camera.project(.{ g.center[0], -g.center[1], 0 }, 1280, 720).?;
        try testing.expect(p[0] > 0 and p[0] < 1280 and p[1] > 0 and p[1] < 720);
        try testing.expect(!(p[0] < 640 and p[1] < 250));
    }

    // M with nothing picked: the map stays, and says how to pick one.
    _ = try s.applyLine(a, "scene floor", &out.writer);
    try testing.expectEqual(fac.view.Scene.map, s.view.scene);
    try testing.expectEqualStrings(fac.view.no_floor, s.view.message);

    // A click on factory 2 picks it; the next goes inside its floor.
    _ = try s.applyLine(a, "factory 2", &out.writer);
    s.view.camera.snap();
    const g = s.view.world.?.factories[1].ghost.?;
    const p = s.view.camera.project(.{ g.center[0], -g.center[1], 0 }, 1280, 720).?;
    _ = try s.applyLine(a, "factory 1", &out.writer);
    try testing.expectEqual(@as(?u32, 1), s.view.picked);
    s.view.camera.goal = s.view.camera.now;
    try testing.expectEqualStrings("click: pick factory 2, 30 Iron Ingot; Enter goes inside", (try s.clickHint(a, p[0], p[1], .plain)).?);
    _ = try s.applyLine(a, try std.fmt.allocPrint(a, "click {d} {d}", .{ p[0], p[1] }), &out.writer);
    try testing.expectEqual(@as(?u32, 2), s.view.picked);
    s.view.camera.snap();
    const q = s.view.camera.project(.{ g.center[0], -g.center[1], 0 }, 1280, 720).?;
    try testing.expectEqualStrings("click: go inside factory 2", (try s.clickHint(a, q[0], q[1], .plain)).?);
    _ = try s.applyLine(a, try std.fmt.allocPrint(a, "click {d} {d}", .{ q[0], q[1] }), &out.writer);
    try testing.expectEqual(fac.view.Scene.floor, s.view.scene);
    try testing.expectEqual(@as(?u32, 2), s.view.inside);
    try testing.expect(s.view.laidFloor() != null);

    // Leaving comes back to the map, the factory still picked; Tab's
    // order goes round the world.
    _ = try s.applyLine(a, "leave", &out.writer);
    try testing.expectEqual(fac.view.Scene.map, s.view.scene);
    try testing.expectEqual(@as(?u32, 2), s.view.picked);
    try testing.expectEqual(@as(?u32, 1), s.view.nextFactory(false));
    try testing.expectEqual(@as(?u32, 1), s.view.nextFactory(true));
}

test "a plain click on the map moves nothing that stands: it picks, or lets go" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var fac_out: std.Io.Writer.Allocating = .init(a);
    for ([_][]const [:0]const u8{
        &.{ "state", "origin", "-58,996 / -224,575" },
        &.{ "state", "radius", "100" },
        &.{ "state", "commit", "iron ingot", "30" },
    }) |args| try testing.expectEqual(@as(u8, 0), try in.fac().run(a, args, &fac_out.writer, &fac_out.writer));
    var out: std.Io.Writer.Allocating = .init(a);
    var why: []const u8 = "";
    var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .map }, &out.writer, a, &why);
    defer s.deinit();
    s.view.width = 1280;
    s.view.height = 720;
    _ = try s.applyLine(a, "factory 1", &out.writer);
    s.view.camera.snap();
    const origin = s.view.origin.?;
    // Open ground, off to the side of the factory: a click there lets go
    // of the pick and leaves the origin where it is.
    var open: ?[2]f64 = null;
    for ([_][2]f64{ .{ 200, 300 }, .{ 1100, 300 }, .{ 640, 100 }, .{ 640, 500 } }) |px| {
        if (try s.view.buttonAt(a, px[0], px[1]) != null) continue;
        const point = s.view.pickMap(px[0], px[1]) orelse continue;
        if (s.view.factoryAt(point) == null) {
            open = px;
            break;
        }
    }
    const px = open.?;
    _ = try s.applyLine(a, try std.fmt.allocPrint(a, "click {d} {d}", .{ px[0], px[1] }), &out.writer);
    try testing.expectEqual(origin, s.view.origin.?);
    try testing.expectEqual(@as(?u32, null), s.view.picked);
    // A Ctrl-click does move it.
    _ = try s.applyLine(a, try std.fmt.allocPrint(a, "click {d} {d} move", .{ px[0], px[1] }), &out.writer);
    try testing.expect(!std.meta.eql(origin, s.view.origin.?));
}

test "a drag of the mouse turns the view the way it goes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var v = try testView(&in);
    defer v.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    _ = try runScript(&v, a, &out.writer, &.{ "camera orbit 0 45", "settle" });
    const yaw = v.camera.goal.yaw;
    const pitch = v.camera.goal.pitch;
    _ = try runScript(&v, a, &out.writer, &.{"drag 40 0"});
    try testing.expect(v.camera.goal.yaw > yaw); // right looks right
    _ = try runScript(&v, a, &out.writer, &.{"drag 0 40"});
    try testing.expect(v.camera.goal.pitch > pitch); // down looks down
}

test "the map's labels stay short and step aside when a factory's floor is up close" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var fac_out: std.Io.Writer.Allocating = .init(a);
    for ([_][]const [:0]const u8{
        &.{ "state", "origin", "-104,000 / -203,000" },
        &.{ "state", "radius", "100" },
        &.{ "state", "commit", "rip", "5", "--toward", "-40,000 / -140,000" },
        &.{ "state", "origin", "-58,996 / -224,575" },
        &.{ "state", "commit", "iron ingot", "30" },
    }) |args| try testing.expectEqual(@as(u8, 0), try in.fac().run(a, args, &fac_out.writer, &fac_out.writer));
    var out: std.Io.Writer.Allocating = .init(a);
    var why: []const u8 = "";
    var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .map }, &out.writer, a, &why);
    defer s.deinit();
    s.view.width = 1280;
    s.view.height = 720;
    _ = try s.applyLine(a, "camera fit", &out.writer);
    s.view.camera.snap();
    _ = try s.applyLine(a, "factory 2", &out.writer);
    s.view.camera.goal = s.view.camera.now;
    var seen: usize = 0;
    for (try s.view.labels(a)) |label| {
        if (std.mem.find(u8, label.text, "Reinforced Iron Plate") != null) {
            // Not picked: its number and goals, no more.
            try testing.expectEqualStrings("1 5 Reinforced Iron Plate", label.text);
            try testing.expect(s.view.labelShows(label));
            seen += 1;
        }
        if (std.mem.find(u8, label.text, "Iron Ingot") != null) {
            // Picked: it says the rest.
            try testing.expect(std.mem.startsWith(u8, label.text, "2 committed: 30 Iron Ingot"));
            seen += 1;
        }
    }
    try testing.expectEqual(@as(usize, 2), seen);
    // Up close, its floor fills the screen and its label steps aside.
    s.view.camera.snap();
    s.view.camera.goal.distance = 40;
    s.view.camera.snap();
    for (try s.view.labels(a)) |label| {
        if (std.mem.find(u8, label.text, "Iron Ingot") == null) continue;
        try testing.expect(!s.view.labelShows(label));
    }
}

test "a planned factory on the map is laid out the way the world's floors are" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var fac_out: std.Io.Writer.Allocating = .init(a);
    for ([_][]const [:0]const u8{
        &.{ "state", "origin", "-104,000 / -203,000" },
        &.{ "state", "radius", "100" },
    }) |args| try testing.expectEqual(@as(u8, 0), try in.fac().run(a, args, &fac_out.writer, &fac_out.writer));
    var out: std.Io.Writer.Allocating = .init(a);
    var why: []const u8 = "";
    var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .map }, &out.writer, a, &why);
    defer s.deinit();
    _ = try s.applyLine(a, "plan rip 5", &out.writer);
    for ([_]struct { line: []const u8, pack: []const [:0]const u8 }{
        .{ .line = "floors anneal", .pack = &.{ "--pack", "anneal" } },
        .{ .line = "floors spring", .pack = &.{ "--pack", "spring" } },
        .{ .line = "floors columns", .pack = &.{} },
    }) |case| {
        _ = try s.applyLine(a, case.line, &out.writer);
        const shown = s.view.factory.?.floor;
        const args = try std.mem.concat(a, [:0]const u8, &.{ &.{ "layout", "floor", "rip", "5", "--origin", "-104,000 / -203,000", "--json" }, case.pack });
        const laid = try runFacIn(a, tmp.dir, args);
        const want = (try fac.view.floor_scene.decode(a, laid.code, laid.stdout, laid.stderr)).floor;
        try testing.expectEqual(want.width, shown.width);
        try testing.expectEqual(want.height, shown.height);
        for (want.blocks, shown.blocks) |w, g| try testing.expectEqual(w.at, g.at);
    }
    // The selected design's floor, shown, is laid out that way too.
    _ = try s.applyLine(a, "floors anneal", &out.writer);
    _ = try s.applyLine(a, "scene floor", &out.writer);
    const laid = try runFacIn(a, tmp.dir, &.{ "layout", "floor", "rip", "5", "--origin", "-104,000 / -203,000", "--json", "--pack", "anneal" });
    const want = (try fac.view.floor_scene.decode(a, laid.code, laid.stdout, laid.stderr)).floor;
    try testing.expectEqual(want.width, s.view.laidFloor().?.width);
    try testing.expectEqual(want.height, s.view.laidFloor().?.height);
    // The Floors button steps through every placer, anneal included.
    try testing.expectEqual(fac.view.command.Placer.spring, fac.view.command.Placer.anneal.next());
    try testing.expectEqual(fac.view.command.Placer.columns, fac.view.command.Placer.spring.next());
}

test "a factory keeps its packing past fac-view: packed when picked, carried into commit, laid out so when opened again" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var fac_out: std.Io.Writer.Allocating = .init(a);
    for ([_][]const [:0]const u8{
        &.{ "state", "power", "100" },
        &.{ "state", "origin", "-104,000 / -203,000" },
        &.{ "state", "radius", "100" },
        &.{ "state", "commit", "rip", "5", "--toward", "-40,000 / -140,000" },
        &.{ "state", "built" },
    }) |args| try testing.expectEqual(@as(u8, 0), try in.fac().run(a, args, &fac_out.writer, &fac_out.writer));
    var out: std.Io.Writer.Allocating = .init(a);
    var why: []const u8 = "";
    {
        var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .map }, &out.writer, a, &why);
        defer s.deinit();
        // With nothing picked, there is no factory to pack.
        _ = try s.applyLine(a, "pack anneal", &out.writer);
        try testing.expect(std.mem.endsWith(u8, out.written(), "no factory to pack: pick one on the map (a click on it, or its chip), or select a planned one; 'floors' lays out every factory that keeps no packing\n"));
        // Picked, the built factory takes the packing, and fac logs it.
        _ = try s.applyLine(a, "factory 1", &out.writer);
        _ = try s.applyLine(a, "pack anneal", &out.writer);
        try testing.expect(std.mem.find(u8, out.written(), "factory 1 is laid out packed by annealing, as it keeps it: logged pack anneal; of Desc_IronPlateReinforced_C 5; origin -104,000 / -203,000") != null);
        try testing.expectEqual(fac.view.command.Placer.anneal, s.view.worldFactory(1).?.pack.?);
        // A planned factory's packing is a decision its commit keeps.
        _ = try s.applyLine(a, "origin -58,996 / -224,575", &out.writer);
        _ = try s.applyLine(a, "save", &out.writer);
        _ = try s.applyLine(a, "plan iron ingot 30", &out.writer);
        _ = try s.applyLine(a, "pack spring", &out.writer);
        try testing.expectEqualStrings("spring", s.view.factory.?.floor.placed_by);
        _ = try s.applyLine(a, "commit", &out.writer);
        try testing.expect(std.mem.find(u8, out.written(), "; pack spring; planned factory 1 is in the world now, committed") != null);
    }
    // The log keeps both, so a run of fac knows them.
    const log = try tmp.dir.readFileAlloc(testing.io, "fac.state", a, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, log, "\npack anneal; of Desc_IronPlateReinforced_C 5; origin -104,000 / -203,000\n") != null);
    // fac-view opened again, the world's floors set to columns: each
    // factory is laid out as it keeps it, on the map and inside.
    var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .map }, &out.writer, a, &why);
    defer s.deinit();
    try testing.expectEqual(fac.view.command.Placer.columns, s.view.floors);
    // fac world, asked for every floor in columns, lays them the same.
    const world = try runFacIn(a, tmp.dir, &.{ "world", "--json", "--pack", "columns" });
    const wanted = (try fac.view.world_scene.decode(a, &dataset, world.code, world.stdout, world.stderr)).world;
    for ([_]fac.view.command.Placer{ .anneal, .spring }, wanted.factories, 1..) |pack, want_f, number| {
        const f = s.view.worldFactory(@intCast(number)).?;
        try testing.expectEqual(pack, f.pack.?);
        try testing.expectEqual(pack, want_f.pack.?);
        const shown = f.ghost.?.floor;
        try testing.expectEqualStrings(@tagName(pack), shown.placed_by);
        const want = want_f.ghost.?.floor;
        try testing.expectEqualStrings(@tagName(pack), want.placed_by);
        try testing.expectEqual(want.width, shown.width);
        try testing.expectEqual(want.height, shown.height);
        for (want.blocks, shown.blocks) |w, g| try testing.expectEqual(w.at, g.at);
    }
    // Without its packing, factory 2 would stand in columns.
    const plain = try runFacIn(a, tmp.dir, &.{ "layout", "floor", "iron ingot", "30", "--origin", "-58,996 / -224,575", "--json", "--pack", "columns" });
    try testing.expectEqualStrings("columns", (try fac.view.floor_scene.decode(a, plain.code, plain.stdout, plain.stderr)).floor.placed_by);
    // The Floors button lays out only factories that keep none.
    _ = try s.applyLine(a, "floors spine", &out.writer);
    try testing.expectEqualStrings("anneal", s.view.worldFactory(1).?.ghost.?.floor.placed_by);
    _ = try s.applyLine(a, "enter 1", &out.writer);
    try testing.expectEqual(s.view.worldFactory(1).?.ghost.?.floor.width, s.view.laidFloor().?.width);
    // Inside, the Packing button lays it out the next way.
    const buttons = try s.view.buttons(a);
    const pack = for (buttons) |b| {
        if (std.mem.startsWith(u8, b.label, "Packing: ")) break b;
    } else return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Packing: anneal (next spring)", pack.label);
    _ = try s.apply(a, pack.command, &out.writer);
    try testing.expectEqualStrings("spring", s.view.worldFactory(1).?.ghost.?.floor.placed_by);
    try testing.expectEqual(s.view.worldFactory(1).?.ghost.?.floor.width, s.view.laidFloor().?.width);
}

test "a map session opens on the state's origin" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var fac_out: std.Io.Writer.Allocating = .init(a);
    try testing.expectEqual(@as(u8, 0), try in.fac().run(a, &.{ "state", "origin", "-60,000 / -212,000" }, &fac_out.writer, &fac_out.writer));
    var out: std.Io.Writer.Allocating = .init(a);
    var why: []const u8 = "";
    var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .map }, &out.writer, a, &why);
    defer s.deinit();
    try testing.expect(std.mem.endsWith(u8, out.written(), "origin -60,000 / -212,000, radius 300 m; no factories yet; 'help' lists the commands\n"));
}

test "a scout's candidates are each their place's best line, none beats another, and the place found by hand is one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    const goals = [_]fac.resolve.ItemRate{.{ .item = try itemIndex(c, "Desc_ModularFrameHeavy_C"), .per_minute = .one }};
    const s: fac.state.State = .{ .radius = 35000 };
    // Within 1 km of the coal node the demo stood on, found by hand with
    // a loop of `fac plan --toward best` over every coal node.
    const by_hand: @FieldType(fac.plan.scout.Area, "near") = .{ .x = -113216, .y = -44145 };
    const found = try fac.plan.scout.scout(a, c, d, dataset.map, s, &goals, .{ .near = by_hand, .within_cm = 100000 });
    try testing.expect(found.places > 0);
    try testing.expect(found.candidates.len > 0);
    try testing.expect(found.candidates.len <= found.covered and found.covered <= found.places);
    var hand = false;
    for (found.candidates, 0..) |x, i| {
        for (found.candidates) |y| try testing.expect(!fac.plan.scout.dominates(y.features, x.features));
        if (i > 0) try testing.expect(found.candidates[i - 1].features.cost_cm <= x.features.cost_cm);
        // What `fac plan --origin <place> --toward best` gives there.
        var at = s;
        at.origin = x.place;
        const b = (try fac.plan.transport.best(a, c, d, dataset.map, at, &goals)).?;
        try testing.expectEqual(b.toward, x.best.toward);
        try testing.expectEqual(b.transport.cost(), x.features.cost_cm);
        try testing.expectEqual(b.transport.stations.len, x.features.stations);
        // The line collects every resource the plan mines.
        try testing.expectEqual(b.plan.extraction.len, x.features.resources);
        if (x.place.x == by_hand.x and x.place.y == by_hand.y) hand = true;
    }
    try testing.expect(hand);
}

test "a plan planned again along a line is the plan of its goals along that line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try decodeDataset(a);
    const d = try defaults(a, c);
    const goals = [_]fac.resolve.ItemRate{.{ .item = try itemIndex(c, "Desc_ModularFrameHeavy_C"), .per_minute = .one }};
    // At the coal node the scout's demo stood on, with and without a power
    // budget and a tier, so every kind of limit is planned again.
    const states = [_]fac.state.State{
        .{ .origin = .{ .x = -113216, .y = -44145 }, .radius = 35000 },
        .{ .origin = .{ .x = -113216, .y = -44145 }, .radius = 35000, .power = .int(300), .tier = 4 },
    };
    for (states) |s| {
        const round = try fac.plan.planGoals(a, c, d, dataset.map, s, &goals);
        var lines: usize = 0;
        // Toward a node of each kind the plan mines, a few of each: what
        // `transport.best` tries.
        for (dataset.map.nodes, 0..) |node, index| {
            const mined = for (round.extraction) |e| {
                if (e.resource == node.resource and e.site == node.site()) break true;
            } else false;
            if (!mined or index % 5 != 0) continue;
            var trial = s;
            trial.toward = .{ .x = node.position.x, .y = node.position.y };
            const again = try fac.plan.alongLine(a, c, d, dataset.map, trial, round);
            const planned = try fac.plan.planGoals(a, c, d, dataset.map, trial, &goals);
            try testing.expectEqualDeep(planned, again);
            lines += 1;
        }
        try testing.expect(lines > 10);
    }
}

test "a design's scout plays fac's search back, and a pick makes its place and line the design's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var out: std.Io.Writer.Allocating = .init(a);
    var s = try testSession(&in, "rip.design", &out.writer, a);
    defer s.deinit();
    // Nothing to pick from before a scout.
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "pick 1", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "nothing to pick from"));
    _ = try s.applyLine(a, "place -104,000 / -203,000", &out.writer);
    _ = try s.applyLine(a, "radius 100", &out.writer);
    _ = try s.applyLine(a, "save", &out.writer);
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "scout 600", &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "scouted "));
    const sc = &s.view.scout.?;
    // The playback starts empty, and shows the search a place at a time.
    try testing.expectEqual(@as(usize, 0), sc.shown);
    try testing.expect(sc.ranked.len > 0);
    s.view.stepFrame(fac.view.frame_dt);
    try testing.expect(sc.places_shown >= 1 and (sc.places_shown < sc.places or sc.done()));
    // Played out, what stands is fac's answer, the same as `fac scout`.
    for (0..10_000) |_| {
        if (sc.done()) break;
        s.view.stepFrame(fac.view.frame_dt);
    }
    try testing.expect(sc.done());
    const standing = try sc.standing(a);
    try testing.expectEqual(sc.ranked.len, standing.len);
    const cli = try runFacIn(a, tmp.dir, &.{ "scout", "rip", "5", "--near", "-104,000 / -203,000", "--within", "600", "--json" });
    try testing.expectEqual(fac.cli.exit_ok, cli.code);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, cli.stdout, .{});
    const rows = parsed.object.get("candidates").?.array.items;
    try testing.expectEqual(rows.len, sc.ranked.len);
    for (rows, sc.ranked) |row, k| try testing.expectEqualStrings(row.object.get("place_node").?.string, sc.candidates[k].place_node);
    // A rank past the front is refused; a pick takes place and line.
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, try a.print("pick {d}", .{sc.ranked.len + 1}), &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "the scout has "));
    const first = sc.candidates[sc.ranked[0]];
    _ = try s.applyLine(a, "pick 1", &out.writer);
    try testing.expectEqual(first.place, s.design.place.?);
    try testing.expectEqual(first.toward, s.design.toward.?.point);
    try testing.expectEqual(@as(?usize, sc.ranked[0]), sc.picked);
    // The design file says where they came from.
    const file = try tmp.dir.readFileAlloc(testing.io, "rip.design", a, .unlimited);
    try testing.expect(std.mem.indexOf(u8, file, "# pick 1 of ") != null);
    // Off the map.
    _ = try s.applyLine(a, "scout off", &out.writer);
    try testing.expect(s.view.scout == null);
}

test "fac world lays a built factory out whole, as it was planned, whatever was unlocked since" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const run = struct {
        fn ok(al: std.mem.Allocator, dir: std.Io.Dir, args: []const [:0]const u8) ![]const u8 {
            const r = try runFacIn(al, dir, args);
            if (r.code != fac.cli.exit_ok) std.debug.print("{s}\n", .{r.stderr});
            try testing.expectEqual(fac.cli.exit_ok, r.code);
            return r.stdout;
        }
    }.ok;
    _ = try run(a, tmp.dir, &.{ "state", "power", "200" });
    _ = try run(a, tmp.dir, &.{ "state", "belt", "1" });
    _ = try run(a, tmp.dir, &.{ "state", "radius", "150" });
    _ = try run(a, tmp.dir, &.{ "state", "origin", "-47,085 / -141,055" });
    const toward = "-52,877 / -201,762";
    const planned = try run(a, tmp.dir, &.{ "layout", "floor", "reinforced iron plate", "10", "rotor", "4", "--toward", toward, "--json" });
    _ = try run(a, tmp.dir, &.{ "state", "commit", "reinforced iron plate", "10", "rotor", "4", "--toward", toward });
    _ = try run(a, tmp.dir, &.{ "state", "built" });
    // Faster belts since: fewer lanes, a narrower floor, were it planned now.
    _ = try run(a, tmp.dir, &.{ "state", "belt", "5" });
    const world = try run(a, tmp.dir, &.{ "world", "--json" });
    _ = try checkFractions(a, try std.json.parseFromSliceLeaky(std.json.Value, a, world, .{ .parse_numbers = false }));
    const before = try std.json.parseFromSliceLeaky(std.json.Value, a, planned, .{});
    const after = try std.json.parseFromSliceLeaky(std.json.Value, a, world, .{});
    const factories = after.object.get("factories").?.array.items;
    try testing.expectEqual(@as(usize, 1), factories.len);
    const f = factories[0].object;
    try testing.expectEqualStrings("built", f.get("status").?.string);
    const fl = f.get("floor").?.object;
    for ([_][]const u8{ "width", "height", "foundations", "crossings" }) |key| try testing.expectEqual(before.object.get(key).?.integer, fl.get(key).?.integer);
    try testing.expectEqual(before.object.get("blocks").?.array.items.len, fl.get("blocks").?.array.items.len);
    try testing.expect(fl.get("fits").?.bool);
    // Its line is the one logged with it.
    const t = f.get("transport").?.object.get("toward").?.object;
    try testing.expectEqual(@as(i64, -52877), t.get("x").?.integer);
}

test "a map session shows the world from the state, and its planned factories in dump; a commit joins the world" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var fac_out: std.Io.Writer.Allocating = .init(a);
    for ([_][]const [:0]const u8{
        &.{ "state", "power", "100" },
        &.{ "state", "origin", "-104,000 / -203,000" },
        &.{ "state", "radius", "100" },
        &.{ "state", "commit", "rip", "5", "--toward", "-40,000 / -140,000" },
        &.{ "state", "built" },
    }) |words| try testing.expectEqual(@as(u8, 0), try in.fac().run(a, words, &fac_out.writer, &fac_out.writer));
    var out: std.Io.Writer.Allocating = .init(a);
    var why: []const u8 = "";
    var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .map }, &out.writer, a, &why);
    defer s.deinit();
    // The built factory stands on its line, as `fac world` laid it out.
    const w = s.view.world.?;
    try testing.expectEqual(@as(usize, 1), w.factories.len);
    try testing.expectEqual(fac.view.world_scene.Status.built, w.factories[0].status);
    const g = w.factories[0].ghost.?;
    try testing.expect(g.line != null);
    try testing.expect(g.sites.len > 0);

    for ([_][]const u8{ "plan rotor 4", "select none", "origin -58,996 / -224,575", "plan 'iron ingot' 30" }) |line| _ = try s.applyLine(a, line, &out.writer);
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "dump", &out.writer);
    const Dump = struct {
        selected: ?usize,
        planned: []const struct { number: usize, goals: []const u8, box: ?struct { width_m: f64 } },
        world: struct { factories: []const struct { number: u32, status: []const u8, box: ?struct { width_m: f64, line_m: ?f64 } } },
        factory: ?std.json.Value,
    };
    const d = try std.json.parseFromSliceLeaky(Dump, a, out.written(), .{ .ignore_unknown_fields = true });
    try testing.expectEqual(@as(?usize, 2), d.selected);
    try testing.expectEqual(@as(usize, 1), d.planned.len);
    try testing.expectEqualStrings("rotor 4", d.planned[0].goals);
    try testing.expect(d.planned[0].box != null);
    try testing.expect(d.factory != null);
    try testing.expectEqual(@as(usize, 1), d.world.factories.len);
    try testing.expectEqualStrings("built", d.world.factories[0].status);
    try testing.expect(d.world.factories[0].box.?.line_m != null);

    // Committed, the planned factory leaves the planned ones and joins the
    // world; the other stays planned.
    out.clearRetainingCapacity();
    _ = try s.applyLine(a, "commit", &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "is in the world now, committed") != null);
    try testing.expectEqual(@as(usize, 2), s.view.world.?.factories.len);
    try testing.expectEqual(fac.view.world_scene.Status.committed, s.view.world.?.factories[1].status);
    try testing.expectEqual(@as(usize, 1), s.planned.items.len);
    try testing.expectEqual(@as(?usize, null), s.selected);
    try testing.expectEqual(@as(usize, 1), s.view.planned.len);
}

test "every machine and transport has a build cost, and every part is an item" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeDataset(arena.allocator());
    const build = fac.catalog.build;
    for (c.machines) |machine| {
        const cost = build.costOf(machine.key) orelse {
            std.debug.print("{s} has no row in catalog.build.build_costs\n", .{machine.key});
            return error.TestUnexpectedResult;
        };
        try testing.expectEqual(build.Per.one, cost.per);
    }
    inline for (.{ dataset.belts, dataset.pipes }) |list| {
        for (list) |transport| {
            const cost = build.costOf(transport.key) orelse {
                std.debug.print("{s} has no row in catalog.build.build_costs\n", .{transport.key});
                return error.TestUnexpectedResult;
            };
            try testing.expectEqual(build.Per.two_m, cost.per);
        }
    }
    for (build.build_costs) |row| {
        try testing.expect(row.parts.len > 0);
        for (row.parts) |part| {
            try testing.expect(part.amount > 0);
            if (fac.catalog.indexOfKey(fac.catalog.Item, c.items, part.item) == null) {
                std.debug.print("{s} costs {s}, which the IR has no item for\n", .{ row.key, part.item });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "every machine has ports, and every recipe fits its machine's ports" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try decodeDataset(arena.allocator());
    const build = fac.catalog.build;
    for (c.machines) |machine| {
        if (build.portsOf(machine.key) == null) {
            std.debug.print("{s} has no row in catalog.build.machine_ports\n", .{machine.key});
            return error.TestUnexpectedResult;
        }
    }
    for (build.machine_ports) |row| {
        if (fac.catalog.indexOfKey(fac.catalog.Machine, c.machines, row.key) == null) {
            std.debug.print("catalog.build.machine_ports names {s}, which the IR does not have\n", .{row.key});
            return error.TestUnexpectedResult;
        }
    }
    // Each port count is what some recipe needs: no more, no less.
    var most: [dataset.machines.len]build.Ports = @splat(.{});
    for (c.recipes) |recipe| {
        const ports = build.portsOf(c.machines[recipe.machine].key).?;
        var need: build.Ports = .{};
        for (recipe.inputs) |amount| {
            if (c.items[amount.item].form.isFluid()) need.pipes_in += 1 else need.belts_in += 1;
        }
        for (recipe.outputs) |amount| {
            if (c.items[amount.item].form.isFluid()) need.pipes_out += 1 else need.belts_out += 1;
        }
        if (need.belts_in > ports.belts_in or need.pipes_in > ports.pipes_in or need.belts_out > ports.belts_out or need.pipes_out > ports.pipes_out) {
            std.debug.print("{s} needs more ports than {s} has\n", .{ recipe.key, c.machines[recipe.machine].key });
            return error.TestUnexpectedResult;
        }
        const m = &most[recipe.machine];
        m.belts_in = @max(m.belts_in, need.belts_in);
        m.pipes_in = @max(m.pipes_in, need.pipes_in);
        m.belts_out = @max(m.belts_out, need.belts_out);
        m.pipes_out = @max(m.pipes_out, need.pipes_out);
    }
    for (c.machines, most) |machine, used| {
        if (machine.kind != .manufacturer) continue;
        if (!std.meta.eql(used, build.portsOf(machine.key).?)) {
            std.debug.print("{s}: recipes use {any}, the table says {any}\n", .{ machine.key, used, build.portsOf(machine.key).? });
            return error.TestUnexpectedResult;
        }
    }
}

test "train lines drawn in fac-view by dragging are logged to the state and there when it opens again" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const in: fac.cli.InProcess = .{ .data = &dataset, .io = testing.io, .dir = tmp.dir };
    var fac_out: std.Io.Writer.Allocating = .init(a);
    for ([_][]const [:0]const u8{
        &.{ "state", "origin", "-47,000 / -128,000" },
        &.{ "state", "radius", "150" },
        &.{ "state", "commit", "iron plate", "30" },
        &.{ "state", "origin", "-28,000 / -146,000" },
        &.{ "state", "commit", "rip", "5", "--import", "iron plate" },
        &.{ "state", "origin", "-15,000 / -175,000" },
        &.{ "state", "commit", "modular frame", "2", "--import", "reinforced iron plate", "--import", "iron rod" },
    }) |args| try testing.expectEqual(@as(u8, 0), try in.fac().run(a, args, &fac_out.writer, &fac_out.writer));
    var out: std.Io.Writer.Allocating = .init(a);
    var why: []const u8 = "";
    {
        var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .map }, &out.writer, a, &why);
        defer s.deinit();
        try testing.expectEqual(@as(usize, 0), s.view.chosen.items.len);
        _ = try s.applyLine(a, "size 1280 720", &out.writer);
        _ = try s.applyLine(a, "camera top", &out.writer);
        _ = try s.applyLine(a, "camera look -30,000 / -155,000", &out.writer);
        _ = try s.applyLine(a, "camera dist 1500", &out.writer);
        s.view.camera.snap();
        const p1 = s.view.pixelOf(s.view.factoryPoint(1).?).?;
        const p2 = s.view.pixelOf(s.view.factoryPoint(2).?).?;
        const p3 = s.view.pixelOf(s.view.factoryPoint(3).?).?;
        _ = try s.applyLine(a, "lines on", &out.writer);
        // From factory 1 to 2: line 1; on from 2 to 3: it goes on to 3.
        _ = try s.applyLine(a, try a.print("line drag {d} {d} {d} {d}", .{ p1[0], p1[1], p2[0], p2[1] }), &out.writer);
        try testing.expectEqual(@as(usize, 1), s.view.chosen.items.len);
        _ = try s.applyLine(a, try a.print("line drag {d} {d} {d} {d}", .{ p2[0], p2[1], p3[0], p3[1] }), &out.writer);
        try testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, s.view.chosen.items[0].stops);
        _ = try s.applyLine(a, "trains 1 2", &out.writer);
        // From the second leg's track to a spot east: the leg runs there.
        const on_track = s.view.pixelOf(s.view.legPoint(1, 2).?).?;
        const spot = s.view.pixelOf(.{ .x = 0, .y = -150_000 }).?;
        _ = try s.applyLine(a, try a.print("line drag {d} {d} {d} {d}", .{ on_track[0], on_track[1], spot[0], spot[1] }), &out.writer);
        try testing.expect(std.mem.find(u8, out.written(), "leg 2 of line 1 runs through ") != null);
        const via = s.view.chosen.items[0].via.items;
        try testing.expectEqual(@as(usize, 1), via.len);
        try testing.expectEqual(@as(u32, 2), via[0].leg);
        // The drag picks the ground near the spot, a pixel's worth off.
        try testing.expect(@abs(via[0].at.x) < 300 and @abs(via[0].at.y + 150_000) < 300);
        try testing.expect((try s.view.rails().?.broken(.{ .plates = s.view.onGround() }, testing.allocator)) == null);
        _ = try s.applyLine(a, "simulate", &out.writer);
        try testing.expect(std.mem.find(u8, out.written(), "ran 1 line 12 round trips") != null);
    }
    // The log keeps the line as it ended: by goals and place.
    const log = try tmp.dir.readFileAlloc(testing.io, "fac.state", a, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, log, "\nrail 1; trains 2; stop Desc_IronPlate_C 30 at -47,000 / -128,000; stop Desc_IronPlateReinforced_C 5 at -28,000 / -146,000; stop Desc_ModularFrame_C 2 at -15,000 / -175,000; via 2 ") != null);
    // Opened again, it is there; undo takes back the last change, and a
    // drop takes the line off.
    var s = try fac.session.Session.init(testing.allocator, testing.io, in.dir, &dataset, in.fac(), .{ .kind = .map }, &out.writer, a, &why);
    defer s.deinit();
    try testing.expectEqual(@as(usize, 1), s.view.chosen.items.len);
    try testing.expectEqual(@as(u8, 2), s.view.chosen.items[0].trains);
    try testing.expectEqual(@as(usize, 1), s.view.chosen.items[0].via.items.len);
    try testing.expectEqual(@as(usize, 3), s.view.rails().?.legs.len);
    _ = try s.applyLine(a, "state undo", &out.writer);
    try testing.expectEqual(@as(usize, 0), s.view.chosen.items[0].via.items.len);
    try testing.expectEqual(@as(u8, 2), s.view.chosen.items[0].trains);
    _ = try s.applyLine(a, "line drop 1", &out.writer);
    try testing.expectEqual(@as(usize, 0), s.view.chosen.items.len);
    const world = try runFacIn(a, tmp.dir, &.{ "world", "--json" });
    try testing.expectEqual(@as(usize, 0), (try fac.view.world_scene.decode(a, &dataset, world.code, world.stdout, world.stderr)).world.rails.len);
}
