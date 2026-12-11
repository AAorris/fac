//! fac's library front door. `src/main.zig`, the benchmarks, and the tests
//! reach fac's modules only through here.

const std = @import("std");

pub const Rational = @import("core/rational.zig").Rational;
pub const catalog = @import("catalog/catalog.zig");
pub const docs = @import("docs/docs.zig");
pub const mapdata = @import("mapdata/mapdata.zig");
pub const cli = @import("cli/cli.zig");

/// The dataset the docs processor made from docs.json at build time
/// (ROADMAP.md step 0). For now the processor passes docs.json through, so
/// this is docs.json's bytes.
pub const dataset: []const u8 = @embedFile("dataset");

/// bootstrap/mapdata.json's bytes, embedded at build time like the dataset.
pub const map_dataset: []const u8 = @embedFile("mapdata");

test {
    _ = @import("core/rational.zig");
    _ = @import("core/json_reader.zig");
    _ = @import("catalog/catalog.zig");
    _ = @import("catalog/map.zig");
    _ = @import("docs/ue_text.zig");
    _ = @import("docs/docs.zig");
    _ = @import("mapdata/mapdata.zig");
    _ = @import("cli/cli.zig");
    _ = @import("dataset_test.zig");
}
