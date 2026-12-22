//! What it takes to build a factory in the game, beyond what it makes:
//! each building's build cost, the rules power poles and lines follow,
//! and each machine's belt and pipe ports. fac owns these tables, like
//! `machine_sizes`, until the IR reads them from docs.json; each says
//! where it was read from, and `src/dataset_test.zig` checks them against
//! the IR (every machine has a row, every part is an item, every recipe
//! fits its machine's ports).

const std = @import("std");

/// How a building's cost counts.
pub const Per = enum {
    /// Once a building.
    one,
    /// Once every 2 m of length, rounded up a segment: belts and pipes.
    two_m,
    /// Once every 2 m of height, the height rounded up to an even meter,
    /// at least `lift_least_m`: conveyor lifts.
    two_m_up,
    /// Once every 25 m of line, rounded up a line: power lines.
    twenty_five_m,
};

/// One part a building costs, by the item's docs.json class name.
pub const Part = struct {
    item: []const u8,
    amount: u32,
};

pub const BuildCost = struct {
    /// The building's docs.json class name, as the IR names machines,
    /// belts, and pipes. Sorted.
    key: []const u8,
    name: []const u8,
    per: Per,
    parts: []const Part,
};

/// Every building a build sheet names, and what one costs to build:
/// the game's build gun recipes (`Recipe_*` produced in the build gun),
/// as Satisfactory Tools reads them from docs.json for 1.0
/// (github.com/greeny/SatisfactoryTools, data/data1.0.json, 2026-10-16).
/// How a belt's, pipe's, lift's, or line's cost grows with its length is
/// not in docs.json; satisfactory.wiki.gg gives it (wiki/Conveyor_Belts:
/// "roughly 0.5 materials per meter, rounded up"; wiki/Conveyor_Lifts:
/// 10 iron plates at 9 or 10 m, the height rounded up to an even meter;
/// wiki/Power_Line: "one Cable per 25 meters", rounded up). Pipes take
/// the belts' rule: wiki/Pipelines gives none.
pub const build_costs = [_]BuildCost{
    .{ .key = "Build_AssemblerMk1_C", .name = "Assembler", .per = .one, .parts = &.{ .{ .item = "Desc_IronPlateReinforced_C", .amount = 8 }, .{ .item = "Desc_Rotor_C", .amount = 4 }, .{ .item = "Desc_Cable_C", .amount = 10 } } },
    .{ .key = "Build_Blender_C", .name = "Blender", .per = .one, .parts = &.{ .{ .item = "Desc_Computer_C", .amount = 10 }, .{ .item = "Desc_ModularFrameHeavy_C", .amount = 10 }, .{ .item = "Desc_Motor_C", .amount = 20 }, .{ .item = "Desc_AluminumCasing_C", .amount = 50 } } },
    .{ .key = "Build_ConstructorMk1_C", .name = "Constructor", .per = .one, .parts = &.{ .{ .item = "Desc_IronPlateReinforced_C", .amount = 2 }, .{ .item = "Desc_Cable_C", .amount = 8 } } },
    .{ .key = "Build_Converter_C", .name = "Converter", .per = .one, .parts = &.{ .{ .item = "Desc_ModularFrameFused_C", .amount = 10 }, .{ .item = "Desc_CoolingSystem_C", .amount = 25 }, .{ .item = "Desc_ModularFrameLightweight_C", .amount = 50 }, .{ .item = "Desc_SAMFluctuator_C", .amount = 100 } } },
    .{ .key = "Build_ConveyorAttachmentMerger_C", .name = "Conveyor Merger", .per = .one, .parts = &.{ .{ .item = "Desc_IronPlate_C", .amount = 2 }, .{ .item = "Desc_IronRod_C", .amount = 2 } } },
    .{ .key = "Build_ConveyorAttachmentSplitter_C", .name = "Conveyor Splitter", .per = .one, .parts = &.{ .{ .item = "Desc_IronPlate_C", .amount = 2 }, .{ .item = "Desc_Cable_C", .amount = 2 } } },
    .{ .key = "Build_ConveyorBeltMk1_C", .name = "Conveyor Belt Mk.1", .per = .two_m, .parts = &.{.{ .item = "Desc_IronPlate_C", .amount = 1 }} },
    .{ .key = "Build_ConveyorBeltMk2_C", .name = "Conveyor Belt Mk.2", .per = .two_m, .parts = &.{.{ .item = "Desc_IronPlateReinforced_C", .amount = 1 }} },
    .{ .key = "Build_ConveyorBeltMk3_C", .name = "Conveyor Belt Mk.3", .per = .two_m, .parts = &.{.{ .item = "Desc_SteelPlate_C", .amount = 1 }} },
    .{ .key = "Build_ConveyorBeltMk4_C", .name = "Conveyor Belt Mk.4", .per = .two_m, .parts = &.{.{ .item = "Desc_SteelPlateReinforced_C", .amount = 1 }} },
    .{ .key = "Build_ConveyorBeltMk5_C", .name = "Conveyor Belt Mk.5", .per = .two_m, .parts = &.{.{ .item = "Desc_AluminumPlate_C", .amount = 1 }} },
    .{ .key = "Build_ConveyorBeltMk6_C", .name = "Conveyor Belt Mk.6", .per = .two_m, .parts = &.{ .{ .item = "Desc_FicsiteMesh_C", .amount = 1 }, .{ .item = "Desc_TimeCrystal_C", .amount = 1 } } },
    .{ .key = "Build_ConveyorLiftMk1_C", .name = "Conveyor Lift Mk.1", .per = .two_m_up, .parts = &.{.{ .item = "Desc_IronPlate_C", .amount = 2 }} },
    .{ .key = "Build_ConveyorLiftMk2_C", .name = "Conveyor Lift Mk.2", .per = .two_m_up, .parts = &.{.{ .item = "Desc_IronPlateReinforced_C", .amount = 2 }} },
    .{ .key = "Build_ConveyorLiftMk3_C", .name = "Conveyor Lift Mk.3", .per = .two_m_up, .parts = &.{.{ .item = "Desc_SteelPlate_C", .amount = 2 }} },
    .{ .key = "Build_ConveyorLiftMk4_C", .name = "Conveyor Lift Mk.4", .per = .two_m_up, .parts = &.{.{ .item = "Desc_SteelPlateReinforced_C", .amount = 2 }} },
    .{ .key = "Build_ConveyorLiftMk5_C", .name = "Conveyor Lift Mk.5", .per = .two_m_up, .parts = &.{.{ .item = "Desc_AluminumPlate_C", .amount = 2 }} },
    .{ .key = "Build_ConveyorLiftMk6_C", .name = "Conveyor Lift Mk.6", .per = .two_m_up, .parts = &.{ .{ .item = "Desc_FicsiteMesh_C", .amount = 2 }, .{ .item = "Desc_TimeCrystal_C", .amount = 2 } } },
    .{ .key = "Build_Foundation_8x1_01_C", .name = "Foundation (1 m)", .per = .one, .parts = &.{.{ .item = "Desc_Cement_C", .amount = 5 }} },
    .{ .key = "Build_Foundation_8x2_01_C", .name = "Foundation (2 m)", .per = .one, .parts = &.{.{ .item = "Desc_Cement_C", .amount = 5 }} },
    .{ .key = "Build_Foundation_8x4_01_C", .name = "Foundation (4 m)", .per = .one, .parts = &.{.{ .item = "Desc_Cement_C", .amount = 5 }} },
    .{ .key = "Build_FoundryMk1_C", .name = "Foundry", .per = .one, .parts = &.{ .{ .item = "Desc_ModularFrame_C", .amount = 10 }, .{ .item = "Desc_Rotor_C", .amount = 10 }, .{ .item = "Desc_Cement_C", .amount = 20 } } },
    .{ .key = "Build_FrackingExtractor_C", .name = "Resource Well Extractor", .per = .one, .parts = &.{ .{ .item = "Desc_SteelPlate_C", .amount = 10 }, .{ .item = "Desc_AluminumCasing_C", .amount = 10 } } },
    .{ .key = "Build_FrackingSmasher_C", .name = "Resource Well Pressurizer", .per = .one, .parts = &.{ .{ .item = "Desc_ModularFrameLightweight_C", .amount = 10 }, .{ .item = "Desc_ModularFrameHeavy_C", .amount = 25 }, .{ .item = "Desc_Motor_C", .amount = 50 }, .{ .item = "Desc_AluminumPlate_C", .amount = 50 }, .{ .item = "Desc_Rubber_C", .amount = 100 } } },
    .{ .key = "Build_HadronCollider_C", .name = "Particle Accelerator", .per = .one, .parts = &.{ .{ .item = "Desc_MotorLightweight_C", .amount = 10 }, .{ .item = "Desc_ComputerSuper_C", .amount = 10 }, .{ .item = "Desc_ModularFrameFused_C", .amount = 25 }, .{ .item = "Desc_CoolingSystem_C", .amount = 50 }, .{ .item = "Desc_HighSpeedWire_C", .amount = 500 } } },
    .{ .key = "Build_ManufacturerMk1_C", .name = "Manufacturer", .per = .one, .parts = &.{ .{ .item = "Desc_Motor_C", .amount = 10 }, .{ .item = "Desc_ModularFrame_C", .amount = 20 }, .{ .item = "Desc_Plastic_C", .amount = 50 }, .{ .item = "Desc_Cable_C", .amount = 50 } } },
    .{ .key = "Build_MinerMk1_C", .name = "Miner Mk.1", .per = .one, .parts = &.{ .{ .item = "BP_ItemDescriptorPortableMiner_C", .amount = 1 }, .{ .item = "Desc_IronPlate_C", .amount = 10 }, .{ .item = "Desc_Cement_C", .amount = 10 } } },
    .{ .key = "Build_MinerMk2_C", .name = "Miner Mk.2", .per = .one, .parts = &.{ .{ .item = "BP_ItemDescriptorPortableMiner_C", .amount = 2 }, .{ .item = "Desc_SteelPlateReinforced_C", .amount = 10 }, .{ .item = "Desc_SteelPipe_C", .amount = 20 }, .{ .item = "Desc_ModularFrame_C", .amount = 10 } } },
    .{ .key = "Build_MinerMk3_C", .name = "Miner Mk.3", .per = .one, .parts = &.{ .{ .item = "BP_ItemDescriptorPortableMiner_C", .amount = 3 }, .{ .item = "Desc_SteelPipe_C", .amount = 50 }, .{ .item = "Desc_ComputerSuper_C", .amount = 5 }, .{ .item = "Desc_ModularFrameFused_C", .amount = 10 }, .{ .item = "Desc_MotorLightweight_C", .amount = 3 } } },
    .{ .key = "Build_OilPump_C", .name = "Oil Extractor", .per = .one, .parts = &.{ .{ .item = "Desc_Motor_C", .amount = 15 }, .{ .item = "Desc_SteelPlateReinforced_C", .amount = 20 }, .{ .item = "Desc_Cable_C", .amount = 60 } } },
    .{ .key = "Build_OilRefinery_C", .name = "Refinery", .per = .one, .parts = &.{ .{ .item = "Desc_Motor_C", .amount = 10 }, .{ .item = "Desc_SteelPlateReinforced_C", .amount = 10 }, .{ .item = "Desc_SteelPipe_C", .amount = 30 }, .{ .item = "Desc_CopperSheet_C", .amount = 20 } } },
    .{ .key = "Build_Packager_C", .name = "Packager", .per = .one, .parts = &.{ .{ .item = "Desc_SteelPlate_C", .amount = 20 }, .{ .item = "Desc_Rubber_C", .amount = 10 }, .{ .item = "Desc_Plastic_C", .amount = 10 } } },
    .{ .key = "Build_PipelineJunction_Cross_C", .name = "Pipeline Junction", .per = .one, .parts = &.{.{ .item = "Desc_CopperSheet_C", .amount = 5 }} },
    .{ .key = "Build_PipelineMK2_C", .name = "Pipeline Mk.2", .per = .two_m, .parts = &.{ .{ .item = "Desc_CopperSheet_C", .amount = 2 }, .{ .item = "Desc_Plastic_C", .amount = 1 } } },
    .{ .key = "Build_PipelineMK2_NoIndicator_C", .name = "Clean Pipeline Mk.2", .per = .two_m, .parts = &.{ .{ .item = "Desc_CopperSheet_C", .amount = 2 }, .{ .item = "Desc_Plastic_C", .amount = 1 } } },
    .{ .key = "Build_Pipeline_C", .name = "Pipeline Mk.1", .per = .two_m, .parts = &.{.{ .item = "Desc_CopperSheet_C", .amount = 1 }} },
    .{ .key = "Build_Pipeline_NoIndicator_C", .name = "Clean Pipeline Mk.1", .per = .two_m, .parts = &.{.{ .item = "Desc_CopperSheet_C", .amount = 1 }} },
    .{ .key = "Build_PowerLine_C", .name = "Power Line", .per = .twenty_five_m, .parts = &.{.{ .item = "Desc_Cable_C", .amount = 1 }} },
    .{ .key = "Build_PowerPoleMk1_C", .name = "Power Pole Mk.1", .per = .one, .parts = &.{ .{ .item = "Desc_Wire_C", .amount = 3 }, .{ .item = "Desc_IronRod_C", .amount = 1 }, .{ .item = "Desc_Cement_C", .amount = 1 } } },
    .{ .key = "Build_PowerPoleMk2_C", .name = "Power Pole Mk.2", .per = .one, .parts = &.{ .{ .item = "Desc_HighSpeedWire_C", .amount = 6 }, .{ .item = "Desc_IronRod_C", .amount = 2 }, .{ .item = "Desc_Cement_C", .amount = 2 } } },
    .{ .key = "Build_PowerPoleMk3_C", .name = "Power Pole Mk.3", .per = .one, .parts = &.{ .{ .item = "Desc_HighSpeedConnector_C", .amount = 2 }, .{ .item = "Desc_SteelPipe_C", .amount = 2 }, .{ .item = "Desc_Rubber_C", .amount = 3 } } },
    .{ .key = "Build_QuantumEncoder_C", .name = "Quantum Encoder", .per = .one, .parts = &.{ .{ .item = "Desc_MotorLightweight_C", .amount = 20 }, .{ .item = "Desc_ComputerSuper_C", .amount = 20 }, .{ .item = "Desc_CoolingSystem_C", .amount = 50 }, .{ .item = "Desc_TimeCrystal_C", .amount = 50 }, .{ .item = "Desc_FicsiteMesh_C", .amount = 100 } } },
    .{ .key = "Build_SmelterMk1_C", .name = "Smelter", .per = .one, .parts = &.{ .{ .item = "Desc_IronRod_C", .amount = 5 }, .{ .item = "Desc_Wire_C", .amount = 8 } } },
    .{ .key = "Build_WaterPump_C", .name = "Water Extractor", .per = .one, .parts = &.{ .{ .item = "Desc_CopperSheet_C", .amount = 20 }, .{ .item = "Desc_IronPlateReinforced_C", .amount = 10 }, .{ .item = "Desc_Rotor_C", .amount = 10 } } },
};

/// What one building of `key` costs, or null when fac has no row.
pub fn costOf(key: []const u8) ?BuildCost {
    const index = indexOf(BuildCost, &build_costs, key) orelse return null;
    return build_costs[index];
}

/// The parts `per` asks for, once: a building, or a run of `length_m`
/// (`two_m`, `twenty_five_m`) or a lift `length_m` tall (`two_m_up`).
pub fn units(per: Per, length_m: u64) u64 {
    return switch (per) {
        .one => 1,
        .two_m => (length_m + 1) / 2,
        .two_m_up => (@max(length_m, lift_least_m) + 1) / 2,
        .twenty_five_m => @max((length_m + 24) / 25, 1),
    };
}

/// The shortest lift the game builds, in meters (wiki/Conveyor_Lifts:
/// "The minimum vertical distance is four meters").
pub const lift_least_m = 4;

/// A power pole: how many lines it takes (wiki/Power_Pole: "up to 4",
/// "7", "10 Power Line connections").
pub const Pole = struct {
    key: []const u8,
    mk: u8,
    connections: u8,
};

/// Power poles, Mk.1 first.
pub const poles = [_]Pole{
    .{ .key = "Build_PowerPoleMk1_C", .mk = 1, .connections = 4 },
    .{ .key = "Build_PowerPoleMk2_C", .mk = 2, .connections = 7 },
    .{ .key = "Build_PowerPoleMk3_C", .mk = 3, .connections = 10 },
};

/// The longest power line between poles, in meters (wiki/Power_Pole:
/// "up to 100 meters apart").
pub const line_most_m = 100;

/// A machine's belt and pipe ports: how many of each come in and go out.
/// A machine takes everything in on one end and gives everything out at
/// the other, across its length (its `machine_sizes` length), as fac's
/// floors lay them out; an extractor has outputs only. Counts are
/// satisfactory.wiki.gg's infoboxes (Conveyor inputs, Conveyor outputs,
/// Pipeline inputs, Pipeline outputs), read 2026-12-22. Where along its
/// end each port sits is not in docs.json or the wiki, so fac takes the
/// middle of the end for all of them.
pub const Ports = struct {
    belts_in: u8 = 0,
    pipes_in: u8 = 0,
    belts_out: u8 = 0,
    pipes_out: u8 = 0,
};

pub const MachinePorts = struct {
    key: []const u8,
    ports: Ports,
};

pub const machine_ports = [_]MachinePorts{
    .{ .key = "Build_AssemblerMk1_C", .ports = .{ .belts_in = 2, .belts_out = 1 } },
    .{ .key = "Build_Blender_C", .ports = .{ .belts_in = 2, .pipes_in = 2, .belts_out = 1, .pipes_out = 1 } },
    .{ .key = "Build_ConstructorMk1_C", .ports = .{ .belts_in = 1, .belts_out = 1 } },
    .{ .key = "Build_Converter_C", .ports = .{ .belts_in = 2, .belts_out = 1, .pipes_out = 1 } },
    .{ .key = "Build_FoundryMk1_C", .ports = .{ .belts_in = 2, .belts_out = 1 } },
    .{ .key = "Build_FrackingExtractor_C", .ports = .{ .pipes_out = 1 } },
    .{ .key = "Build_HadronCollider_C", .ports = .{ .belts_in = 2, .pipes_in = 1, .belts_out = 1 } },
    .{ .key = "Build_ManufacturerMk1_C", .ports = .{ .belts_in = 4, .belts_out = 1 } },
    .{ .key = "Build_MinerMk1_C", .ports = .{ .belts_out = 1 } },
    .{ .key = "Build_MinerMk2_C", .ports = .{ .belts_out = 1 } },
    .{ .key = "Build_MinerMk3_C", .ports = .{ .belts_out = 1 } },
    .{ .key = "Build_OilPump_C", .ports = .{ .pipes_out = 1 } },
    .{ .key = "Build_OilRefinery_C", .ports = .{ .belts_in = 1, .pipes_in = 1, .belts_out = 1, .pipes_out = 1 } },
    .{ .key = "Build_Packager_C", .ports = .{ .belts_in = 1, .pipes_in = 1, .belts_out = 1, .pipes_out = 1 } },
    .{ .key = "Build_QuantumEncoder_C", .ports = .{ .belts_in = 3, .pipes_in = 1, .belts_out = 1, .pipes_out = 1 } },
    .{ .key = "Build_SmelterMk1_C", .ports = .{ .belts_in = 1, .belts_out = 1 } },
    .{ .key = "Build_WaterPump_C", .ports = .{ .pipes_out = 1 } },
};

/// The ports of the machine `key`, or null when fac has none.
pub fn portsOf(key: []const u8) ?Ports {
    const index = indexOf(MachinePorts, &machine_ports, key) orelse return null;
    return machine_ports[index].ports;
}

fn indexOf(comptime T: type, list: []const T, key: []const u8) ?usize {
    const Compare = struct {
        fn compare(wanted: []const u8, entry: T) std.math.Order {
            return std.mem.order(u8, wanted, entry.key);
        }
    };
    return std.sort.binarySearch(T, list, key, Compare.compare);
}

const testing = std.testing;

test "the tables are sorted by key, so lookups find every row" {
    inline for (.{ &build_costs, &machine_ports }) |list| {
        for (list[1..], list[0 .. list.len - 1]) |current, previous| {
            try testing.expect(std.mem.lessThan(u8, previous.key, current.key));
        }
    }
    for (build_costs) |row| try testing.expectEqualStrings(row.key, costOf(row.key).?.key);
    for (machine_ports) |row| try testing.expectEqual(row.ports, portsOf(row.key).?);
    for (poles) |pole| try testing.expect(costOf(pole.key) != null);
    try testing.expectEqual(@as(?BuildCost, null), costOf("Build_Nothing_C"));
}

test "a cost counts once a building, a run, a lift, or a line" {
    try testing.expectEqual(@as(u64, 1), units(.one, 99));
    // About half a part a meter, rounded up.
    try testing.expectEqual(@as(u64, 1), units(.two_m, 1));
    try testing.expectEqual(@as(u64, 5), units(.two_m, 9));
    try testing.expectEqual(@as(u64, 28), units(.two_m, 56));
    // wiki/Conveyor_Lifts: a Mk.1 lift (2 plates) costs 10 at 9 or 10 m.
    try testing.expectEqual(@as(u64, 5), units(.two_m_up, 9));
    try testing.expectEqual(@as(u64, 5), units(.two_m_up, 10));
    try testing.expectEqual(@as(u64, 24), units(.two_m_up, 47));
    try testing.expectEqual(@as(u64, 2), units(.two_m_up, 1));
    // A cable every 25 m, rounded up, and one for the shortest line.
    try testing.expectEqual(@as(u64, 1), units(.twenty_five_m, 3));
    try testing.expectEqual(@as(u64, 1), units(.twenty_five_m, 25));
    try testing.expectEqual(@as(u64, 4), units(.twenty_five_m, 100));
}
