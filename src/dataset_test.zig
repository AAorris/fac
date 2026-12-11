//! Invariants of the real dataset fac embeds (ROADMAP.md Q1.3). A game update
//! that breaks one fails here first, and the fix is a deliberate change to
//! fac or to this file, never a silent one.

const std = @import("std");
const fac = @import("fac.zig");
const Rational = fac.Rational;

const testing = std.testing;

fn decodeDataset(arena: std.mem.Allocator) !fac.catalog.Catalog {
    var diagnostic: fac.docs.Diagnostic = .{};
    return fac.docs.decode(arena, fac.dataset, &diagnostic) catch |err| {
        std.debug.print("dataset failed to decode: {t}{f}\n", .{ err, diagnostic });
        return err;
    };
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
    // model yet (ROADMAP.md L5).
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
