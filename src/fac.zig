//! fac's library front door. `src/main.zig`, `fac-ir`, the benchmarks, and
//! the tests reach fac's modules only through here. The data itself lives
//! in the `dataset` module (`src/data/`), compiled from the IR.

const std = @import("std");

pub const Rational = @import("core/rational.zig").Rational;
pub const catalog = @import("catalog/catalog.zig");
pub const docs = @import("docs/docs.zig");
pub const mapdata = @import("mapdata/mapdata.zig");
pub const resolve = @import("resolve/resolve.zig");
pub const state = @import("state/state.zig");
pub const space = @import("space/space.zig");
pub const floor = @import("floor/floor.zig");
pub const floor_pack = @import("floor/pack.zig");
pub const plan = @import("plan/plan.zig");
pub const floor_plan = @import("plan/floor_plan.zig");
pub const floor_split = @import("plan/floor_split.zig");
pub const balance = @import("plan/balance.zig");
pub const cli = @import("cli/cli.zig");
pub const view = @import("view/view.zig");
pub const session = @import("session/session.zig");

test {
    _ = @import("core/rational.zig");
    _ = @import("core/json_reader.zig");
    _ = @import("core/map_point.zig");
    _ = @import("core/handling.zig");
    _ = @import("catalog/catalog.zig");
    _ = @import("catalog/map.zig");
    _ = @import("catalog/build.zig");
    _ = @import("docs/ue_text.zig");
    _ = @import("docs/docs.zig");
    _ = @import("mapdata/mapdata.zig");
    _ = @import("resolve/resolve.zig");
    _ = @import("state/state.zig");
    _ = @import("state/log.zig");
    _ = @import("space/space.zig");
    _ = @import("floor/floor.zig");
    _ = @import("floor/pack.zig");
    _ = @import("floor/spine.zig");
    _ = @import("floor/ramp.zig");
    _ = @import("floor/compact.zig");
    _ = @import("plan/plan.zig");
    _ = @import("plan/suggest.zig");
    _ = @import("plan/transport.zig");
    _ = @import("plan/scout.zig");
    _ = @import("plan/floor_plan.zig");
    _ = @import("plan/floor_split.zig");
    _ = @import("plan/balance.zig");
    _ = @import("cli/cli.zig");
    _ = @import("cli/json.zig");
    _ = @import("view/view.zig");
    _ = @import("view/camera.zig");
    _ = @import("view/chaos.zig");
    _ = @import("view/draw.zig");
    _ = @import("view/command.zig");
    _ = @import("view/floor_scene.zig");
    _ = @import("view/png.zig");
    _ = @import("view/scout_scene.zig");
    _ = @import("view/world_scene.zig");
    _ = @import("view/rail.zig");
    _ = @import("view/network.zig");
    _ = @import("view/traffic.zig");
    _ = @import("session/session.zig");
    _ = @import("session/design.zig");
    _ = @import("session/background.zig");
}
