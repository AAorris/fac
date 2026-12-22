//! fac-view's drawing: the map, its factories and scout, and a floor, as
//! the calls a frame makes on a `gl`. The window (`view/src/main.zig`)
//! hands it sokol_gl; with no window a `Recorder` keeps the vertices those
//! calls would make, so the frame's drawing work can be timed and counted
//! where there is no GPU (`chaos.zig`, `zig build chaos`).
//!
//! Everything is in meters, x east, y north, z up (`camera.zig`); the
//! renderer does the matrices. Floats here only place pixels (ROADMAP.md
//! Q1.1).

const std = @import("std");
const Allocator = std.mem.Allocator;
const view = @import("view.zig");

/// The size of sokol_gl's buffers, as fac-view sets them up: a frame that
/// needs more vertices or draw commands than these loses some of its
/// drawing.
pub const max_vertices = 1 << 20;
pub const max_commands = 1 << 14;

/// fac-view's palette, from its mockup: a dark, flat ground, blocks in
/// greys lit from above (the top lightest, the south and east sides
/// darker), color kept for belts and resources, and one accent.
pub const palette = struct {
    pub const background = rgb(0x121519);
    /// Foundations under floors, stations, and lines, and their tops.
    pub const foundation = rgb(0x8a8c88);
    pub const foundation_top = rgb(0xa9aba6);
    /// A line's track: level, on a ramp, and on a leg whose heights the
    /// ground left no way to keep.
    pub const rail = rgb(0xece9dc);
    pub const ramp = rgb(0xf2c14e);
    pub const rail_broken = rgb(0xe0533d);
    pub const slab = rgb(0x15191E);
    pub const slab_edge = rgb(0x2A2F36);
    pub const grid = rgb(0x1F242B);
    pub const footprint = rgb(0x1A1E24);
    pub const footprint_edge = rgb(0x3A424D);
    pub const top = rgb(0x2A313A);
    pub const south = rgb(0x20262E);
    pub const east = rgb(0x181D23);
    pub const north = rgb(0x252B33);
    pub const west = rgb(0x1C2128);
    pub const top_edge = rgb(0x5A636F);
    pub const side_edge = rgb(0x4A525E);
    pub const accent = rgb(0xE5B567);
    /// Behind a button to press: the accent, dark.
    pub const accent_fill = rgb(0x2B2416);
    pub const text = rgb(0xE5E8EC);
    pub const body = rgb(0xC9CED6);
    pub const detail = rgb(0x9AA1AB);
    pub const muted = rgb(0x8A919C);
    pub const chip_edge = rgb(0x2A2F36);
    pub const accent_edge = rgb(0x5A4A2A);
    pub const map_major = rgb(0x2A2F36);
    pub const map_minor = rgb(0x1E232A);
    pub const dimmed = rgb(0x353B44);
    /// What Tab would fill in the command bar.
    pub const ghost = rgb(0x5A636F);
    /// The note's edge: an answer that went through, one that did not.
    pub const ok = rgb(0x7FBF8E);
    pub const fail = rgb(0xE0786B);
    /// Why a key does nothing now, in the `?` list.
    pub const why = rgb(0xB89A66);
    /// A belt's running surface, and a lift's top edge.
    pub const belt_top = rgb(0x6E7580);
    pub const belt_edge = rgb(0xB4BAC3);

    fn rgb(hex: u24) [3]f32 {
        return view.rgbOf(hex);
    }
};

/// The drawing calls a frame makes, on `gl`: sokol_gl in the window
/// (`view/src/main.zig`), a `Recorder` with no window. `gl` has
/// `beginQuads`, `beginLines`, `beginLineStrip`, `end`, `c3f`, `c4f`, and
/// `v3f`, as sokol_gl's `sgl_*` calls of those names.
pub fn Pen(comptime Gl: type) type {
    return struct {
        const Self = @This();
        gl: Gl,

        /// The view's scene: the map, with its nodes, the factory, and the
        /// scout, or the floor.
        pub fn scene(pen: Self, v: *view.View, arena: std.mem.Allocator) void {
            switch (v.scene) {
                .map => pen.drawMap(v, arena),
                .floor => pen.drawFloor(v, arena),
            }
        }

        /// Draws what follows `z` meters up, until `drop`, where the gl
        /// can (sokol_gl's matrix stack); a recorder draws it flat.
        fn lift(pen: Self, z: f64) void {
            if (@hasDecl(GlType, "pushZ")) pen.gl.pushZ(f(z));
        }

        fn drop(pen: Self) void {
            if (@hasDecl(GlType, "popZ")) pen.gl.popZ();
        }

        /// The gl's own type, through a pointer to it (a recorder is passed
        /// by pointer).
        const GlType = switch (@typeInfo(Gl)) {
            .pointer => |p| p.child,
            else => Gl,
        };

        /// Lifts a factory onto the terrain: its floor on the highest
        /// ground under its box.
        fn liftOver(pen: Self, v: *view.View, g: view.ghost.Ghost) void {
            pen.lift(floorHeight(v, g));
        }

        /// A factory's floor projected onto the ground: a block of
        /// foundations from the lowest ground under its box up to its top.
        fn foundation(pen: Self, v: *view.View, g: view.ghost.Ghost) void {
            const plates = v.onGround() orelse return;
            const t = view.network.floorTop(.{ .plates = plates }, g.corners());
            const cs = g.corners();
            const z0: f64 = @floatFromInt(t.low);
            const z1: f64 = @floatFromInt(t.top);
            pen.gl.beginQuads();
            for (0..4) |k| {
                const a = cs[k];
                const b = cs[(k + 1) % 4];
                pen.color(palette.foundation, sideShade(.{ b[1] - a[1], a[0] - b[0] }));
                pen.quad(flat3(a, z0), flat3(b, z0), flat3(b, z1), flat3(a, z1));
            }
            pen.gl.end();
            // A line each 4 m up its sides, as foundations stack.
            pen.gl.beginLines();
            pen.color(palette.foundation, 0.6);
            var z = z1;
            while (z > z0) : (z -= 4) for (0..4) |k| pen.line(flat(cs[k], z), flat(cs[(k + 1) % 4], z));
            pen.gl.end();
        }

        /// The world's lines over the ground: each station's platform and
        /// bypass, and each leg's foundations, ramps, and turns. Up close,
        /// near where the camera looks, every foundation; farther, the track
        /// alone, a quad for each run at one grade. All in one batch of
        /// quads, so a world of many lines stays a few draw commands.
        fn drawRails(pen: Self, v: *view.View) void {
            const n = v.rails() orelse return;
            const terrain: view.network.Terrain = .{ .plates = v.onGround() };
            const unit = @max(1, v.camera.now.distance / 600);
            const half = @max(1.6, unit * 1.6);
            const near_view = v.camera.now.distance < 900;
            const focus: [2]f64 = .{ v.camera.now.target[0], -v.camera.now.target[1] };
            const detail = struct {
                fn at(on: bool, fo: [2]f64, p: [2]f64) bool {
                    if (!on) return false;
                    const dx = p[0] - fo[0];
                    const dy = p[1] - fo[1];
                    return dx * dx + dy * dy < 900 * 900;
                }
            }.at;
            const plates = v.onGround() != null;
            pen.gl.beginQuads();
            defer pen.gl.end();
            for (n.stations) |s| pen.stationQuads(terrain, s, half, detail(near_view, focus, s.bypass(rail.station_cells / 2).middle()), plates);
            for (n.legs) |leg| {
                if (!leg.routed) continue;
                const rgb = if (leg.level) palette.rail else palette.rail_broken;
                // A run of straights at one grade: its track one strip, and
                // on the ground, the foundations under it one block down to
                // the lowest ground under it (a ramp's, a block a foundation).
                const Run = struct { a: [2]f64, za: f64, b: [2]f64, zb: f64, rise: i32, lo: [2]f64, hi: [2]f64, ground: i32 };
                var run: ?Run = null;
                const flush = struct {
                    fn of(p: Self, r: Run, h: f64, c: [3]f32, columns: bool) void {
                        if (columns and r.rise == 0) p.boxQuads(.{ r.lo[0], -r.hi[1], @floatFromInt(r.ground) }, .{ r.hi[0], -r.lo[1], r.za }, palette.foundation);
                        if (columns) p.slopeQuad(r.a, r.za, r.b, r.zb, 4, palette.foundation_top);
                        p.slopeQuad(r.a, r.za + 0.1, r.b, r.zb + 0.1, h, if (r.rise == 0) c else palette.ramp);
                    }
                }.of;
                for (leg.steps) |step| {
                    switch (step) {
                        .straight => |t| {
                            const mid = t.at.middle();
                            const d = t.dir.step();
                            const back: [2]f64 = .{ mid[0] - 4 * @as(f64, @floatFromInt(d.x)), mid[1] - 4 * @as(f64, @floatFromInt(d.y)) };
                            const front: [2]f64 = .{ mid[0] + 4 * @as(f64, @floatFromInt(d.x)), mid[1] + 4 * @as(f64, @floatFromInt(d.y)) };
                            const za: f64 = @floatFromInt(t.from);
                            const zb: f64 = @floatFromInt(t.to);
                            const lo = cellLo(t.at);
                            const hi = cellHi(t.at);
                            const ground = if (plates) terrain.ground(t.at).lo else 0;
                            const rise = t.to - t.from;
                            // A ramp's foundation, stepped: a block each.
                            if (plates and rise != 0) pen.boxQuads(.{ lo[0], -hi[1], @floatFromInt(ground) }, .{ hi[0], -lo[1], @min(za, zb) }, palette.foundation);
                            if (run) |*r| {
                                if (r.rise == rise) {
                                    r.b = front;
                                    r.zb = zb;
                                    r.lo = .{ @min(r.lo[0], lo[0]), @min(r.lo[1], lo[1]) };
                                    r.hi = .{ @max(r.hi[0], hi[0]), @max(r.hi[1], hi[1]) };
                                    r.ground = @min(r.ground, ground);
                                    continue;
                                }
                                flush(pen, r.*, half, rgb, plates);
                            }
                            run = .{ .a = back, .za = za, .b = front, .zb = zb, .rise = rise, .lo = lo, .hi = hi, .ground = ground };
                        },
                        .corner => |c| {
                            if (run) |r| flush(pen, r, half, rgb, plates);
                            run = null;
                            const z: f64 = @floatFromInt(c.height);
                            const close = detail(near_view, focus, c.at.middle());
                            if (plates) {
                                var lo = cellLo(c.at);
                                var hi = cellHi(c.at);
                                var g = terrain.ground(c.at);
                                for (0..rail.corner_cells) |a| for (0..rail.corner_cells) |b| {
                                    const cell = c.at.add(c.dir, @intCast(a)).add(c.turn, @intCast(b));
                                    g = g.merge(terrain.ground(cell));
                                    const l = cellLo(cell);
                                    const h = cellHi(cell);
                                    lo = .{ @min(lo[0], l[0]), @min(lo[1], l[1]) };
                                    hi = .{ @max(hi[0], h[0]), @max(hi[1], h[1]) };
                                };
                                pen.boxQuads(.{ lo[0], -hi[1], @floatFromInt(g.lo) }, .{ hi[0], -lo[1], z }, palette.foundation);
                            }
                            // The 28 m curve, from the back of the block's
                            // first foundation round to the far edge of its
                            // last.
                            const d = c.dir.step();
                            const t = c.turn.step();
                            const mid = c.at.middle();
                            const p0: [2]f64 = .{ mid[0] - 4 * @as(f64, @floatFromInt(d.x)), mid[1] - 4 * @as(f64, @floatFromInt(d.y)) };
                            const r: f64 = rail.curve_m;
                            const center: [2]f64 = .{ p0[0] + r * @as(f64, @floatFromInt(t.x)), p0[1] + r * @as(f64, @floatFromInt(t.y)) };
                            const pieces: usize = if (close) 8 else 3;
                            var prev = p0;
                            for (1..pieces + 1) |k| {
                                const th = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(pieces)) * std.math.pi / 2;
                                const p: [2]f64 = .{
                                    center[0] + r * (-@as(f64, @floatFromInt(t.x)) * @cos(th) + @as(f64, @floatFromInt(d.x)) * @sin(th)),
                                    center[1] + r * (-@as(f64, @floatFromInt(t.y)) * @cos(th) + @as(f64, @floatFromInt(d.y)) * @sin(th)),
                                };
                                pen.slopeQuad(prev, z + 0.1, p, z + 0.1, half, rgb);
                                prev = p;
                            }
                        },
                    }
                }
                if (run) |r| flush(pen, r, half, rgb, plates);
                // Up close, a post where one segment meets the next.
                for (leg.segments) |seg| {
                    const step = leg.steps[seg.first].straight;
                    const mid = step.at.middle();
                    if (!detail(near_view, focus, mid)) continue;
                    const d = step.dir.step();
                    const p: [2]f64 = .{ mid[0] - 4 * @as(f64, @floatFromInt(d.x)), mid[1] - 4 * @as(f64, @floatFromInt(d.y)) };
                    const z: f64 = @floatFromInt(step.from);
                    pen.boxQuads(.{ p[0] - unit, -p[1] - unit, z }, .{ p[0] + unit, -p[1] + unit, z + 3 * unit }, palette.rail);
                }
            }
            // Where the operator dragged a leg through: a post in the
            // accent, so the spot to drag again shows.
            for (v.chosen.items) |choice| for (choice.via.items) |via| {
                const x: f64 = @as(f64, @floatFromInt(via.at.x)) / 100;
                const y: f64 = @as(f64, @floatFromInt(via.at.y)) / 100;
                const z: f64 = @floatFromInt(rail.top(terrain.ground(rail.Cell.of(x, y))));
                pen.boxQuads(.{ x - 2 * unit, -y - 2 * unit, z }, .{ x + 2 * unit, -y + 2 * unit, z + 8 * unit }, palette.accent);
            };
        }

        /// A station, inside a `beginQuads`: foundations under both its rows,
        /// its platform as the station and its two freight platforms (in,
        /// then out), the bypass track beside it, and the switches at its
        /// ends. From afar, the platform as one block and the bypass.
        fn stationQuads(pen: Self, terrain: view.network.Terrain, s: rail.Station, half: f64, close: bool, plates: bool) void {
            const z: f64 = @floatFromInt(s.height);
            const a = s.bypass(0).middle();
            const b = s.bypass(rail.station_cells - 1).middle();
            pen.slopeQuad(a, z + 0.1, b, z + 0.1, half, palette.rail);
            if (!close) {
                const p0 = s.platform(0);
                const p1 = s.platform(rail.platform_cells - 1);
                const l = cellLo(.{ .x = @min(p0.x, p1.x), .y = @min(p0.y, p1.y) });
                const h = cellHi(.{ .x = @max(p0.x, p1.x), .y = @max(p0.y, p1.y) });
                pen.boxQuads(.{ l[0], -h[1], z }, .{ h[0], -l[1], z + 4 }, palette.accent);
                return;
            }
            if (plates) {
                const r = s.rect();
                var g = terrain.ground(r.min);
                var y = r.min.y;
                while (y < r.max.y) : (y += 1) {
                    var x = r.min.x;
                    while (x < r.max.x) : (x += 1) g = g.merge(terrain.ground(.{ .x = x, .y = y }));
                }
                const lo = cellLo(r.min);
                const hi = cellHi(.{ .x = r.max.x - 1, .y = r.max.y - 1 });
                pen.boxQuads(.{ lo[0], -hi[1], @floatFromInt(g.lo) }, .{ hi[0], -lo[1], z }, palette.foundation);
            }
            // In at the end the line comes in, out at the other.
            const parts = [_][3]f32{ palette.accent, palette.accent, .{ 0.35, 0.95, 0.45 }, .{ 0.35, 0.95, 0.45 }, .{ 1, 0.6, 0.2 }, .{ 1, 0.6, 0.2 } };
            for (0..rail.platform_cells) |k| {
                const at: i32 = if (s.in_at_start) @intCast(k) else @intCast(rail.platform_cells - 1 - k);
                const cell = s.platform(at);
                const l = cellLo(cell);
                const h = cellHi(cell);
                pen.boxQuads(.{ l[0] + 0.5, -h[1] + 0.5, z }, .{ h[0] - 0.5, -l[1] - 0.5, z + 4 }, parts[k]);
            }
            pen.slopeQuad(a, z + 0.12, s.platform(0).middle(), z + 0.12, half, palette.rail);
            pen.slopeQuad(s.platform(rail.platform_cells - 1).middle(), z + 0.12, b, z + 0.12, half, palette.rail);
        }

        /// A box's top and four sides, inside a `beginQuads`, lit as `box`.
        fn boxQuads(pen: Self, lo: view.Vec3, hi: view.Vec3, rgb: [3]f32) void {
            if (hi[2] <= lo[2]) return;
            const x0 = f(lo[0]);
            const y0 = f(lo[1]);
            const z0 = f(lo[2]);
            const x1 = f(hi[0]);
            const y1 = f(hi[1]);
            const z1 = f(hi[2]);
            pen.color(rgb, 1);
            pen.quad(.{ x0, y0, z1 }, .{ x1, y0, z1 }, .{ x1, y1, z1 }, .{ x0, y1, z1 });
            pen.color(rgb, 0.77);
            pen.quad(.{ x0, y0, z0 }, .{ x1, y0, z0 }, .{ x1, y0, z1 }, .{ x0, y0, z1 });
            pen.color(rgb, 0.85);
            pen.quad(.{ x0, y1, z0 }, .{ x1, y1, z0 }, .{ x1, y1, z1 }, .{ x0, y1, z1 });
            pen.color(rgb, 0.58);
            pen.quad(.{ x1, y0, z0 }, .{ x1, y1, z0 }, .{ x1, y1, z1 }, .{ x1, y0, z1 });
            pen.color(rgb, 0.66);
            pen.quad(.{ x0, y0, z0 }, .{ x0, y1, z0 }, .{ x0, y1, z1 }, .{ x0, y0, z1 });
        }

        /// A flat or sloped strip from `a` at `za` to `b` at `zb`, `half`
        /// meters to each side (map meters, y south), inside a `beginQuads`.
        fn slopeQuad(pen: Self, a: [2]f64, za: f64, b: [2]f64, zb: f64, half: f64, rgb: [3]f32) void {
            const dx = b[0] - a[0];
            const dy = b[1] - a[1];
            const len = @sqrt(dx * dx + dy * dy);
            if (len < 1e-6) return;
            const nx = -dy / len * half;
            const ny = dx / len * half;
            pen.color(rgb, 1);
            pen.quad(flat3(.{ a[0] + nx, a[1] + ny }, za), flat3(.{ b[0] + nx, b[1] + ny }, zb), flat3(.{ b[0] - nx, b[1] - ny }, zb), flat3(.{ a[0] - nx, a[1] - ny }, za));
        }

        fn color(pen: Self, rgb: [3]f32, scale: f32) void {
            pen.gl.c3f(rgb[0] * scale, rgb[1] * scale, rgb[2] * scale);
        }

        /// A box from `lo` to `hi`, its six faces shaded by which way they face.
        fn box(pen: Self, lo: view.Vec3, hi: view.Vec3, rgb: [3]f32) void {
            pen.prism(lo, hi, .{
                .top = rgb,
                .south = scaled(rgb, 0.77),
                .north = scaled(rgb, 0.85),
                .east = scaled(rgb, 0.58),
                .west = scaled(rgb, 0.66),
            });
        }

        /// A run of belt from `lo` to `hi`: the top grey, as a belt's surface
        /// reads in the game, and the sides the item's color, lit as a box is.
        fn beltSlab(pen: Self, lo: view.Vec3, hi: view.Vec3, side: [3]f32) void {
            pen.prism(lo, hi, .{
                .top = palette.belt_top,
                .south = scaled(side, 0.85),
                .north = scaled(side, 0.95),
                .east = scaled(side, 0.7),
                .west = scaled(side, 0.78),
            });
            // The item's color along the top's edges too, so a belt seen from
            // above still says what it carries.
            pen.edges(lo, hi, side, scaled(side, 0.85));
        }

        /// A run of belt from `a` at height `za` to `b` at `zb`, along x or y:
        /// flat, or a straight ramp. Its top grey and its sides the item's
        /// color, a little past each end so runs meet at turns.
        fn beam(pen: Self, a: [2]f64, za: f64, b: [2]f64, zb: f64, side: [3]f32) void {
            const len = @sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]));
            if (len == 0) return;
            const d: [2]f64 = .{ (b[0] - a[0]) / len * belt_half, (b[1] - a[1]) / len * belt_half };
            const n: [2]f64 = .{ -d[1], d[0] };
            const a0: [2]f64 = .{ a[0] - d[0], a[1] - d[1] };
            const b0: [2]f64 = .{ b[0] + d[0], b[1] + d[1] };
            const corner = struct {
                fn of(p: [2]f64, off: [2]f64, k: f64, z: f64) [3]f32 {
                    return .{ f(p[0] + off[0] * k), f(p[1] + off[1] * k), f(z) };
                }
            }.of;
            const top_a = za + belt_depth;
            const top_b = zb + belt_depth;
            pen.gl.beginQuads();
            pen.color(palette.belt_top, 1);
            pen.quad(corner(a0, n, 1, top_a), corner(b0, n, 1, top_b), corner(b0, n, -1, top_b), corner(a0, n, -1, top_a));
            pen.color(side, 0.95);
            pen.quad(corner(a0, n, 1, za), corner(b0, n, 1, zb), corner(b0, n, 1, top_b), corner(a0, n, 1, top_a));
            pen.color(side, 0.75);
            pen.quad(corner(a0, n, -1, za), corner(b0, n, -1, zb), corner(b0, n, -1, top_b), corner(a0, n, -1, top_a));
            pen.color(side, 0.85);
            pen.quad(corner(a0, n, 1, za), corner(a0, n, -1, za), corner(a0, n, -1, top_a), corner(a0, n, 1, top_a));
            pen.quad(corner(b0, n, 1, zb), corner(b0, n, -1, zb), corner(b0, n, -1, top_b), corner(b0, n, 1, top_b));
            pen.gl.end();
            // The item's color along the top's two long edges.
            pen.gl.beginLines();
            pen.color(side, 1);
            for ([_]f64{ 1, -1 }) |k| {
                const p = corner(a0, n, k * 1.02, top_a + 0.03);
                const q = corner(b0, n, k * 1.02, top_b + 0.03);
                pen.gl.v3f(p[0], p[1], p[2]);
                pen.gl.v3f(q[0], q[1], q[2]);
            }
            pen.gl.end();
        }

        /// A thin grey pole from the floor up to a belt a level up.
        fn pole(pen: Self, at: [2]f64, z: f64) void {
            pen.box(.{ at[0] - 0.15, at[1] - 0.15, 0 }, .{ at[0] + 0.15, at[1] + 0.15, z }, palette.belt_top);
        }

        /// A lift at `at`: a post from the floor belt's level up to the lifted
        /// run's, a little wider than the belt, grey on top and the item's color
        /// down its sides.
        fn liftPost(pen: Self, at: [2]f64, z0: f64, z1: f64, side: [3]f32) void {
            const r = belt_half + 0.2;
            pen.beltSlab(.{ at[0] - r, at[1] - r, z0 }, .{ at[0] + r, at[1] + r, z1 + 0.05 }, scaled(side, 0.8));
            pen.edges(.{ at[0] - r, at[1] - r, z0 }, .{ at[0] + r, at[1] + r, z1 + 0.05 }, palette.belt_edge, scaled(side, 0.6));
        }

        /// A box from `lo` to `hi`, each face its own flat color.
        fn prism(pen: Self, lo: view.Vec3, hi: view.Vec3, faces: Faces) void {
            const x0 = f(lo[0]);
            const y0 = f(lo[1]);
            const z0 = f(lo[2]);
            const x1 = f(hi[0]);
            const y1 = f(hi[1]);
            const z1 = f(hi[2]);
            pen.gl.beginQuads();
            pen.color(faces.top, 1);
            pen.quad(.{ x0, y0, z1 }, .{ x1, y0, z1 }, .{ x1, y1, z1 }, .{ x0, y1, z1 });
            pen.color(faces.south, 1);
            pen.quad(.{ x0, y0, z0 }, .{ x1, y0, z0 }, .{ x1, y0, z1 }, .{ x0, y0, z1 });
            pen.color(faces.north, 1);
            pen.quad(.{ x0, y1, z0 }, .{ x1, y1, z0 }, .{ x1, y1, z1 }, .{ x0, y1, z1 });
            pen.color(faces.west, 1);
            pen.quad(.{ x0, y0, z0 }, .{ x0, y1, z0 }, .{ x0, y1, z1 }, .{ x0, y0, z1 });
            pen.color(faces.east, 1);
            pen.quad(.{ x1, y0, z0 }, .{ x1, y1, z0 }, .{ x1, y1, z1 }, .{ x1, y0, z1 });
            pen.gl.end();
        }

        /// The edges of a box from `lo` to `hi`, a hair outside its faces so the
        /// depth test keeps them: the top's in `top`, the rest in `sides`.
        fn edges(pen: Self, lo: view.Vec3, hi: view.Vec3, top: [3]f32, sides: [3]f32) void {
            const e = 0.03;
            const x0 = lo[0] - e;
            const y0 = lo[1] - e;
            const z0 = lo[2];
            const x1 = hi[0] + e;
            const y1 = hi[1] + e;
            const z1 = hi[2] + e;
            pen.gl.beginLines();
            pen.color(sides, 1);
            for ([_][2]f64{ .{ x0, y0 }, .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 } }) |p| pen.line(.{ p[0], p[1], z0 }, .{ p[0], p[1], z1 });
            pen.rect(x0, y0, x1, y1, z0);
            pen.color(top, 1);
            pen.rect(x0, y0, x1, y1, z1);
            pen.gl.end();
        }

        /// A rectangle's outline at height `z`, inside a `sgl_begin_lines`.
        pub fn rect(pen: Self, x0: f64, y0: f64, x1: f64, y1: f64, z: f64) void {
            pen.line(.{ x0, y0, z }, .{ x1, y0, z });
            pen.line(.{ x1, y0, z }, .{ x1, y1, z });
            pen.line(.{ x1, y1, z }, .{ x0, y1, z });
            pen.line(.{ x0, y1, z }, .{ x0, y0, z });
        }

        pub fn quad(pen: Self, a: [3]f32, b: [3]f32, d: [3]f32, e: [3]f32) void {
            for ([_][3]f32{ a, b, d, e }) |p| pen.gl.v3f(p[0], p[1], p[2]);
        }

        pub fn line(pen: Self, a: view.Vec3, b: view.Vec3) void {
            pen.gl.v3f(f(a[0]), f(a[1]), f(a[2]));
            pen.gl.v3f(f(b[0]), f(b[1]), f(b[2]));
        }

        /// Lines every `step` meters across the rectangle, at height `z`.
        fn grid(pen: Self, lo: [2]f64, hi: [2]f64, step: f64, z: f64, rgb: [3]f32) void {
            pen.gl.beginLines();
            pen.color(rgb, 1);
            var x = @ceil(lo[0] / step) * step;
            while (x <= hi[0]) : (x += step) pen.line(.{ x, lo[1], z }, .{ x, hi[1], z });
            var y = @ceil(lo[1] / step) * step;
            while (y <= hi[1]) : (y += step) pen.line(.{ lo[0], y, z }, .{ hi[0], y, z });
            pen.gl.end();
        }

        pub fn drawMap(pen: Self, v: *view.View, arena: std.mem.Allocator) void {
            const nodes = v.data.map.nodes;
            // The map's extent, with a margin.
            var lo: [2]f64 = .{ std.math.inf(f64), std.math.inf(f64) };
            var hi: [2]f64 = .{ -std.math.inf(f64), -std.math.inf(f64) };
            for (nodes) |node| {
                const p = view.camera.toRender(node.position.x, node.position.y, 0);
                for (0..2) |k| {
                    lo[k] = @min(lo[k], p[k] - 500);
                    hi[k] = @max(hi[k], p[k] + 500);
                }
            }
            // On the terrain, the ground is the window's to draw; with none,
            // a flat slab with a grid.
            const ground = v.onGround();
            if (ground == null) {
                pen.gl.beginQuads();
                pen.color(palette.slab, 1);
                pen.quad(.{ f(lo[0]), f(lo[1]), -0.5 }, .{ f(hi[0]), f(lo[1]), -0.5 }, .{ f(hi[0]), f(hi[1]), -0.5 }, .{ f(lo[0]), f(hi[1]), -0.5 });
                pen.gl.end();
                if (v.camera.now.distance < 2500) pen.grid(lo, hi, 100, 0, palette.map_minor);
                pen.grid(lo, hi, 1000, 0.1, palette.map_major);
            }

            // Each node a column, its height by purity, its color by resource;
            // with an origin set, those out of reach darker, still in their
            // resource's hue, so a player still sees where the iron is.
            const any_origin = v.origin != null;
            const half: f64 = @max(6, v.camera.now.distance / 250);
            for (nodes, v.in_reach) |node, in| {
                const p = view.camera.toRender(node.position.x, node.position.y, 0);
                const tall = @as(f64, switch (node.purity) {
                    .impure => 25,
                    .normal => 50,
                    .pure => 100,
                }) * @max(1, v.camera.now.distance / 2500);
                const hue = view.colorOf(v.data.items[node.resource].key);
                const rgb = if (!any_origin or in) hue else outOfReach(hue);
                const z0 = if (ground) |g| g.at(p[0], -p[1]) else 0;
                pen.box(.{ p[0] - half, p[1] - half, z0 }, .{ p[0] + half, p[1] + half, z0 + tall }, rgb);
            }

            if (v.origin) |o| {
                const center0 = view.camera.toRender(o.x, o.y, 0);
                const center: view.Vec3 = .{ center0[0], center0[1], if (ground) |g| g.at(center0[0], -center0[1]) else 0 };
                pen.lift(center[2]);
                defer pen.drop();
                const r = @as(f64, @floatFromInt(v.radius_cm)) / 100;
                // The reach, dashed as the mockup draws it.
                pen.gl.beginLines();
                pen.color(palette.accent, 1);
                const dashes = 96;
                for (0..dashes) |k| {
                    const a0 = @as(f64, @floatFromInt(k)) / dashes * std.math.tau;
                    const a1 = (@as(f64, @floatFromInt(k)) + 0.55) / dashes * std.math.tau;
                    pen.line(.{ center[0] + @cos(a0) * r, center[1] + @sin(a0) * r, 1 }, .{ center[0] + @cos(a1) * r, center[1] + @sin(a1) * r, 1 });
                }
                pen.gl.end();
                const pin = @max(4, v.camera.now.distance / 400);
                pen.box(.{ center[0] - pin, center[1] - pin, 0 }, .{ center[0] + pin, center[1] + pin, pin * 12 }, palette.accent);
            }
            pen.drawWorld(v, arena);
            if (v.factory) |g| {
                pen.liftOver(v, g);
                defer pen.drop();
                pen.drawFactory(v, g, arena, .selected);
            }
            if (v.scout) |sc| pen.drawScout(v, sc);
        }

        /// fac's scout as it plays back: a short post at each place tried (red
        /// where no line covers the supply), each candidate's line from its place
        /// to its last station, bright while it stands and faint once beaten, and
        /// the picked one green. A ring marks where fac looks now.
        fn drawScout(pen: Self, v: *view.View, sc: view.scout_scene.Scout) void {
            const unit = @max(1, v.camera.now.distance / 600);
            var last_place: ?[2]f64 = null;
            for (sc.events[0..sc.shown]) |event| switch (event) {
                .place => |p| {
                    last_place = p.at;
                    pen.box(.{ p.at[0] - unit * 2, -p.at[1] - unit * 2, 0 }, .{ p.at[0] + unit * 2, -p.at[1] + unit * 2, unit * 6 }, .{ 0.55, 0.55, 0.6 });
                },
                .none => if (last_place) |at| pen.box(.{ at[0] - unit * 2.5, -at[1] - unit * 2.5, 0 }, .{ at[0] + unit * 2.5, -at[1] + unit * 2.5, unit * 8 }, .{ 0.8, 0.25, 0.2 }),
                else => {},
            };
            const gold = palette.accent;
            const green = [3]f32{ 0.4, 1, 0.5 };
            // Beaten first, so standing lines draw over them.
            for (sc.candidates, sc.status) |cand, status| {
                if (status != .beaten or sc.picked == cand.number) continue;
                pen.gl.beginLines();
                pen.color(.{ 0.6, 0.5, 0.35 }, 0.6);
                pen.line(flat(cand.line.from, 2.2), flat(cand.line.end(), 2.2));
                pen.gl.end();
            }
            for (sc.candidates, sc.status) |cand, status| {
                const picked = sc.picked == cand.number;
                if (status != .standing and !picked) continue;
                const rgb = if (picked) green else gold;
                const width: f64 = if (picked) 2.2 else 1.4;
                pen.ribbon(cand.line.from, cand.line.end(), width * unit, 2.4, rgb);
                for (cand.line.stations) |station| pen.box(.{ station.at[0] - unit * 1.5, -station.at[1] - unit * 1.5, 0 }, .{ station.at[0] + unit * 1.5, -station.at[1] + unit * 1.5, unit * 8 }, rgb);
                const at = cand.line.from;
                pen.box(.{ at[0] - unit * 3, -at[1] - unit * 3, 0 }, .{ at[0] + unit * 3, -at[1] + unit * 3, unit * 24 }, rgb);
            }
            if (!sc.done()) if (sc.looking()) |at| {
                const r = 12 * unit;
                pen.gl.beginLineStrip();
                pen.gl.c3f(1, 1, 1);
                for (0..49) |k| {
                    const a = @as(f64, @floatFromInt(k)) / 48 * std.math.tau;
                    pen.gl.v3f(f(at[0] + @cos(a) * r), f(-at[1] + @sin(a) * r), 3);
                }
                pen.gl.end();
            };
        }

        /// A flat ribbon from `a` to `b`, `half` meters to each side, at height `z`.
        fn ribbon(pen: Self, a: [2]f64, b: [2]f64, half: f64, z: f64, rgb: [3]f32) void {
            const dx = b[0] - a[0];
            const dy = b[1] - a[1];
            const len = @sqrt(dx * dx + dy * dy);
            if (len < 1e-6) return;
            const nx = -dy / len * half;
            const ny = dx / len * half;
            pen.gl.beginQuads();
            pen.color(rgb, 1);
            pen.quad(flat3(.{ a[0] + nx, a[1] + ny }, z), flat3(.{ b[0] + nx, b[1] + ny }, z), flat3(.{ b[0] - nx, b[1] - ny }, z), flat3(.{ a[0] - nx, a[1] - ny }, z));
            pen.gl.end();
        }

        /// The world: each factory in the state as fac laid it out, built ones
        /// solid, part-built ones lower and tan, committed ones an outline; and the
        /// planned factories not selected, a violet outline.
        pub fn drawWorld(pen: Self, v: *view.View, arena: std.mem.Allocator) void {
            if (v.world) |w| for (w.factories) |wf| {
                const g = wf.ghost orelse {
                    // No floor to draw: a post marks its place, so it is still seen.
                    const p = wf.place orelse continue;
                    const unit = @max(1, v.camera.now.distance / 600);
                    const r = 3 * unit;
                    const z = if (v.onGround()) |ground| ground.at(p[0], p[1]) else 0;
                    const look: Look = switch (wf.status) {
                        .built => .built,
                        .part_built => .part_built,
                        .committed => .committed,
                    };
                    pen.box(.{ p[0] - r, -p[1] - r, z }, .{ p[0] + r, -p[1] + r, z + 40 * unit }, if (v.picked == wf.number) palette.accent else look.edge());
                    continue;
                };
                pen.foundation(v, g);
                pen.liftOver(v, g);
                defer pen.drop();
                pen.drawFactory(v, g, arena, switch (wf.status) {
                    .built => .built,
                    .part_built => .part_built,
                    .committed => .committed,
                });
                if (v.picked == wf.number) pen.pickedRing(v, g);
            };
            pen.drawRails(v);
            pen.drawFeeds(v, arena);
            for (v.planned) |p| if (p.ghost) |g| {
                pen.liftOver(v, g);
                defer pen.drop();
                pen.drawFactory(v, g, arena, .planned);
            };
        }

        /// From each factory to each one that takes in what it makes, a
        /// dashed line over the ground (`view.feedLinks`): where a factory's
        /// inputs come from, before any transport line is drawn for them.
        fn drawFeeds(pen: Self, v: *view.View, arena: std.mem.Allocator) void {
            const w = v.world orelse return;
            const links = view.feedLinks(arena, w) catch return;
            const unit = @max(1, v.camera.now.distance / 600);
            const ground = v.onGround();
            for (links) |l| {
                const dx = l.to[0] - l.from[0];
                const dy = l.to[1] - l.from[1];
                const len = @sqrt(dx * dx + dy * dy);
                if (len < 1e-6) continue;
                // Dashes and gaps that keep their size on the screen.
                const dash = 12 * unit;
                const gap = 8 * unit;
                var t: f64 = 0;
                while (t < len) : (t += dash + gap) {
                    const t1 = @min(len, t + dash);
                    const a: [2]f64 = .{ l.from[0] + dx * t / len, l.from[1] + dy * t / len };
                    const b: [2]f64 = .{ l.from[0] + dx * t1 / len, l.from[1] + dy * t1 / len };
                    pen.draped(ground, a, b, 0, 2.2, 0.8 * unit, palette.ok, 0.85);
                }
                // An arrowhead at the taker's end, so the way it flows reads.
                const ux = dx / len;
                const uy = dy / len;
                const tip: [2]f64 = .{ l.to[0] - ux * 14 * unit, l.to[1] - uy * 14 * unit };
                const back: [2]f64 = .{ tip[0] - ux * 10 * unit, tip[1] - uy * 10 * unit };
                pen.draped(ground, .{ back[0] - uy * 5 * unit, back[1] + ux * 5 * unit }, tip, 0, 2.3, 0.8 * unit, palette.ok, 0.85);
                pen.draped(ground, .{ back[0] + uy * 5 * unit, back[1] - ux * 5 * unit }, tip, 0, 2.3, 0.8 * unit, palette.ok, 0.85);
            }
        }

        /// The picked factory: a band in the accent around its box, a little
        /// out from it, and corner posts, so it reads from near or far.
        fn pickedRing(pen: Self, v: *view.View, g: view.ghost.Ghost) void {
            const unit = @max(1, v.camera.now.distance / 600);
            const out = 3 * unit;
            const cs = g.corners();
            var mid: [2]f64 = .{ 0, 0 };
            for (cs) |p| {
                mid[0] += p[0] / 4;
                mid[1] += p[1] / 4;
            }
            var grown: [4][2]f64 = undefined;
            for (cs, 0..) |p, k| {
                const dx = p[0] - mid[0];
                const dy = p[1] - mid[1];
                const len = @max(@sqrt(dx * dx + dy * dy), 1e-6);
                grown[k] = .{ p[0] + dx / len * out, p[1] + dy / len * out };
            }
            for (0..4) |k| pen.ribbon(grown[k], grown[(k + 1) % 4], 1.4 * unit, 1.0, palette.accent);
            for (grown) |p| pen.box(.{ p[0] - unit * 1.5, -p[1] - unit * 1.5, 0 }, .{ p[0] + unit * 1.5, -p[1] + unit * 1.5, unit * 12 }, palette.accent);
        }

        /// A slab over a turned box: its top at `height`, and its four sides.
        fn slab(pen: Self, corners: [4][2]f64, height: f64, rgb: [3]f32) void {
            pen.gl.beginQuads();
            pen.color(rgb, 1);
            pen.quad(flat3(corners[0], height), flat3(corners[1], height), flat3(corners[2], height), flat3(corners[3], height));
            pen.color(rgb, 0.75);
            for (0..4) |k| {
                const a = corners[k];
                const b = corners[(k + 1) % 4];
                pen.quad(flat3(a, 0), flat3(b, 0), flat3(b, height), flat3(a, height));
            }
            pen.gl.end();
        }

        /// The factory as a black box on the map: its edges, the side its inputs
        /// come in (green) and the side its outputs leave (orange), a post at each
        /// input and output, and the trunk out of the input side, a lane per mined resource,
        /// with a straight spur from every node the plan picked. With a transport
        /// line, fac's line instead: a station where each spur joins it.
        pub fn drawFactory(pen: Self, v: *view.View, g: view.ghost.Ghost, arena: std.mem.Allocator, look: Look) void {
            // Meters a pixel or so across, so lines stay seen from far away.
            const unit = @max(1, v.camera.now.distance / 600);
            const corners = g.corners();
            // Up close, the floor fac laid out stands in the box; from afar,
            // a slab does.
            const near = detailed(v.camera, v.width, v.height, g);
            const top: f64 = if (near) 0 else if (look.fill()) |fill| fill.height else 0;
            if (near) {
                pen.floorOnMap(g, arena, look);
            } else if (look.fill()) |fill| pen.slab(corners, fill.height, fill.rgb);
            // An outline a little wider than a line, so a committed factory reads
            // from afar.
            for (0..4) |k| pen.ribbon(corners[k], corners[(k + 1) % 4], if (look == .selected) 0.3 * unit else 0.8 * unit, top + 0.4, look.edge());

            // A floor's side is a pair of its corners, whatever the turn: west is
            // the south-west corner to the north-west one.
            const in_side = view.command.parseSide(g.floor.in) orelse .west;
            const out_side = view.command.parseSide(g.floor.out) orelse .east;
            for ([_]struct { view.command.Side, [3]f32 }{ .{ in_side, .{ 0.35, 0.95, 0.45 } }, .{ out_side, .{ 1, 0.6, 0.2 } } }) |edge| {
                const ends: [2]usize = switch (edge[0]) {
                    .north => .{ 0, 1 },
                    .east => .{ 1, 2 },
                    .south => .{ 2, 3 },
                    .west => .{ 3, 0 },
                };
                pen.ribbon(corners[ends[0]], corners[ends[1]], 1.2 * unit, top + 0.8, edge[1]);
            }

            // A node the plan picked stands taller than the columns around it.
            const half: f64 = @max(6, v.camera.now.distance / 250);
            const tall = 160 * @max(1, v.camera.now.distance / 2500);
            for ((g.buses(arena) catch &.{})) |bus| {
                // The item's color lifted toward white, so a dark ore still reads
                // against the dark map.
                const base = view.colorOf(bus.item.key);
                const rgb = [3]f32{ 0.45 + base[0] * 0.55, 0.45 + base[1] * 0.55, 0.45 + base[2] * 0.55 };
                pen.ribbon(bus.from, bus.to, 1.2 * unit, 1.6, rgb);
                pen.box(.{ bus.from[0] - unit * 1.5, -bus.from[1] - unit * 1.5, 0 }, .{ bus.from[0] + unit * 1.5, -bus.from[1] + unit * 1.5, unit * 8 }, rgb);
                // A node behind the input has no straight line onto the bus: its
                // line runs to the bus's start, dimmer, as a thing to fix.
                pen.gl.beginLines();
                for (bus.spurs) |spur| {
                    pen.color(rgb, if (spur.along_m < 0) 0.4 else 1);
                    pen.line(flat(spur.node, 2), flat(spur.foot, 2));
                }
                pen.gl.end();
                for (bus.spurs) |spur| pen.box(.{ spur.node[0] - half * 0.45, -spur.node[1] - half * 0.45, 0 }, .{ spur.node[0] + half * 0.45, -spur.node[1] + half * 0.45, tall }, .{ 1, 1, 0.7 });
            }
            if (g.line) |l| pen.drawLine(v, g, l, unit, half, tall);
            for (g.floor.outputs) |t| {
                const edge = g.port(out_side, t) orelse continue;
                pen.box(.{ edge.at[0] - unit * 1.5, -edge.at[1] - unit * 1.5, 0 }, .{ edge.at[0] + unit * 1.5, -edge.at[1] + unit * 1.5, unit * 10 }, .{ 1, 0.6, 0.2 });
            }
        }

        /// A factory's floor where it stands on the map, as fac laid it out:
        /// a plate, each block's footprint, the belts in their items' colors,
        /// and each machine a box its size. Built ones (and the selected
        /// design) solid, part-built ones tan, committed and planned ones
        /// the machines' outlines only. Turned with the box, any degree.
        pub fn floorOnMap(pen: Self, g: view.ghost.Ghost, arena: std.mem.Allocator, look: Look) void {
            const laid = g.floor;
            const cell: f64 = @floatFromInt(laid.cell_m);
            const shade = look.detail();
            pen.gl.beginQuads();
            pen.color(shade.plate, 1);
            pen.turnedQuad(g, .{ 0, 0 }, .{ g.widthM(), g.heightM() }, 0.05);
            pen.color(palette.footprint, 1.4);
            for (laid.blocks) |b| {
                const x0 = @as(f64, @floatFromInt(b.at.x)) * cell;
                const y0 = @as(f64, @floatFromInt(b.at.y)) * cell;
                const x1 = x0 + @as(f64, @floatFromInt(b.at.width)) * cell;
                const y1 = y0 + @as(f64, @floatFromInt(b.at.height)) * cell;
                pen.turnedQuad(g, .{ x0, y0 }, .{ x1, y1 }, 0.1);
            }
            // As the floor scene draws them: a ribbon 0.8 m wide through the
            // cells where each turns, loops and byproducts a little higher.
            for (laid.belts) |belt| {
                if (belt.path.len < 2) continue;
                const z: f64 = if (belt.loop) 1.2 else if (belt.byproduct) 0.8 else 0.2;
                pen.color(view.colorOf(belt.item.key), if (belt.overflow) shade.belt * 0.55 else shade.belt);
                for (belt.path[0 .. belt.path.len - 1], belt.path[1..]) |a, b| {
                    const pa = cellCenter(a, cell);
                    const pb = cellCenter(b, cell);
                    pen.turnedQuad(g, .{ @min(pa[0], pb[0]) - 0.4, @min(pa[1], pb[1]) - 0.4 }, .{ @max(pa[0], pb[0]) + 0.4, @max(pa[1], pb[1]) + 0.4 }, z);
                }
            }
            pen.gl.end();

            const machines = view.View.machineBoxesOf(laid, arena) catch &.{};
            if (shade.machine) |rgb| {
                pen.gl.beginQuads();
                for (machines) |m| pen.turnedBox(g, .{ cm(m.box.min.x), cm(m.box.min.y) }, .{ cm(m.box.max.x), cm(m.box.max.y) }, cm(m.box.max.z), rgb);
                pen.gl.end();
            }
            // Each machine's top edge: on a solid one it parts it from its
            // neighbours; on a committed or planned floor it is the machine.
            pen.gl.beginLines();
            pen.color(shade.edge, 1);
            for (machines) |m| {
                const c = turned(g, .{ cm(m.box.min.x), cm(m.box.min.y) }, .{ cm(m.box.max.x), cm(m.box.max.y) });
                const z = cm(m.box.max.z) + 0.03;
                for (0..4) |k| pen.line(flat(c[k], z), flat(c[(k + 1) % 4], z));
            }
            pen.gl.end();
        }

        /// A floor's rectangle, `lo` to `hi` in meters from its north-west
        /// corner (y south), flat at height `z` where the box stands on the
        /// map, inside a `beginQuads`.
        fn turnedQuad(pen: Self, g: view.ghost.Ghost, lo: [2]f64, hi: [2]f64, z: f64) void {
            const c = turned(g, lo, hi);
            pen.quad(flat3(c[0], z), flat3(c[1], z), flat3(c[2], z), flat3(c[3], z));
        }

        /// A box on a floor, `lo` to `hi` in meters from its north-west
        /// corner and `height` tall, where the box stands on the map: its
        /// top lit, its sides shaded by the way each faces now, inside a
        /// `beginQuads`.
        fn turnedBox(pen: Self, g: view.ghost.Ghost, lo: [2]f64, hi: [2]f64, height: f64, rgb: [3]f32) void {
            const c = turned(g, lo, hi);
            pen.color(rgb, 1);
            pen.quad(flat3(c[0], height), flat3(c[1], height), flat3(c[2], height), flat3(c[3], height));
            for (0..4) |k| {
                const a = c[k];
                const b = c[(k + 1) % 4];
                pen.color(rgb, sideShade(.{ b[1] - a[1], a[0] - b[0] }));
                pen.quad(flat3(a, 0), flat3(b, 0), flat3(b, height), flat3(a, height));
            }
        }

        /// fac's transport line: the line from the place to its farthest station,
        /// a post at each station, and each node's spur to the station it joins,
        /// in its resource's color.
        fn drawLine(pen: Self, v: *view.View, g: view.ghost.Ghost, l: view.ghost.Line, unit: f64, half: f64, tall: f64) void {
            const white = [3]f32{ 0.92, 0.92, 0.85 };
            // Drawn lifted with the factory's floor: so each height is the
            // ground's, less the floor's.
            const base = floorHeight(v, g);
            const ground = v.onGround();
            const at = struct {
                fn z(gr: ?view.ground.Ground, p: [2]f64, b: f64) f64 {
                    return if (gr) |x| x.at(p[0], p[1]) - b else 0;
                }
            }.z;
            pen.draped(ground, l.from, l.end(), base, 1.8, 1.6 * unit, white, 1);
            // Where it would run on, past the last station, dim.
            pen.draped(ground, l.end(), l.toward, base, 1.8, 0.4 * unit, white, 0.35);
            for (l.stations) |station| {
                const z0 = at(ground, station.at, base);
                pen.box(.{ station.at[0] - unit * 2.5, -station.at[1] - unit * 2.5, z0 }, .{ station.at[0] + unit * 2.5, -station.at[1] + unit * 2.5, z0 + unit * 12 }, white);
                for (station.joins) |join| {
                    const node = g.siteOf(join.id) orelse continue;
                    const color_ = view.colorOf(join.resource.key);
                    const rgb = [3]f32{ 0.45 + color_[0] * 0.55, 0.45 + color_[1] * 0.55, 0.45 + color_[2] * 0.55 };
                    pen.draped(ground, node, station.at, base, 2, 0.4 * unit, rgb, 1);
                    const zn = at(ground, node, base);
                    pen.box(.{ node[0] - half * 0.45, -node[1] - half * 0.45, zn }, .{ node[0] + half * 0.45, -node[1] + half * 0.45, zn + tall }, .{ 1, 1, 0.7 });
                }
            }
        }

        /// A ribbon from `a` to `b` laid over the ground, `z` up from it, in
        /// pieces about a foundation long, each height less `base`.
        fn draped(pen: Self, ground: ?view.ground.Ground, a: [2]f64, b: [2]f64, base: f64, z: f64, half: f64, rgb: [3]f32, scale: f32) void {
            const len = @sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]));
            const pieces: usize = @intFromFloat(@min(400, @max(1, @ceil(len / 8))));
            const tint = scaled(rgb, scale);
            var prev = a;
            var prev_z = if (ground) |gr| gr.at(a[0], a[1]) - base else 0;
            pen.gl.beginQuads();
            defer pen.gl.end();
            for (1..pieces + 1) |k| {
                const t = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(pieces));
                const p: [2]f64 = .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t };
                const pz = if (ground) |gr| gr.at(p[0], p[1]) - base else 0;
                pen.slopeQuad(prev, prev_z + z, p, pz + z, half, tint);
                prev = p;
                prev_z = pz;
            }
        }

        pub fn drawFloor(pen: Self, v: *view.View, arena: std.mem.Allocator) void {
            const laid = v.laidFloor() orelse return;
            const cell: f64 = @floatFromInt(laid.cell_m);
            const fw = @as(f64, @floatFromInt(laid.width)) * cell;
            const fh = @as(f64, @floatFromInt(laid.height)) * cell;
            // The floor, its edge, and an 8 m grid: y south in fac's floor, y
            // north here.
            pen.gl.beginQuads();
            pen.color(palette.slab, 1);
            pen.quad(.{ 0, 0, 0 }, .{ f(fw), 0, 0 }, .{ f(fw), f(-fh), 0 }, .{ 0, f(-fh), 0 });
            pen.gl.end();
            pen.grid(.{ 0, -fh }, .{ fw, 0 }, 8, 0.01, palette.grid);
            pen.gl.beginLines();
            pen.color(palette.slab_edge, 1);
            pen.rect(0, -fh, fw, 0, 0.02);
            pen.gl.end();

            // Belts as solids, the way they stand in the game: a slab across the
            // cells where each turns, its top grey and its sides the item's color.
            // Loops and byproducts ride a little higher so they read apart. A belt
            // that crosses over another (`--pack spine`) climbs a ramp to a level
            // up, rides it on poles, and comes down on another ramp.
            const rise = laid.ramp_rise_m;
            for (laid.belts, 0..) |belt, index| {
                const shade: f32 = if (belt.overflow) 0.55 else 1;
                const side = scaled(view.colorOf(belt.item.key), shade);
                const base: f64 = if (belt.loop) belt_base + 0.2 else if (belt.byproduct) belt_base + 0.1 else belt_base;
                if (belt.path.len == 1) {
                    const p = cellMiddle(belt.path[0], cell);
                    pen.beltSlab(.{ p[0] - belt_half, p[1] - belt_half, base }, .{ p[0] + belt_half, p[1] + belt_half, base + belt_depth }, side);
                }
                if (laid.routeOf(index)) |route| {
                    if (route.len >= 2) for (route[0 .. route.len - 1], route[1..]) |a, b| {
                        const pa = cellMiddle(.{ .x = a.x, .y = a.y }, cell);
                        const pb = cellMiddle(.{ .x = b.x, .y = b.y }, cell);
                        const za = base + @as(f64, @floatFromInt(a.level)) * rise;
                        const zb = base + @as(f64, @floatFromInt(b.level)) * rise;
                        if (a.x == b.x and a.y == b.y) {
                            pen.liftPost(pa, base, @max(za, zb) + belt_depth, side);
                            continue;
                        }
                        pen.beam(pa, za, pb, zb, side);
                        // Poles under a run a level up, a cell or so apart.
                        if (a.level == 1 and b.level == 1) {
                            const n: usize = @intFromFloat(@max(@abs(pb[0] - pa[0]), @abs(pb[1] - pa[1])) / (2 * cell));
                            for (0..n + 1) |k| {
                                const t = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(@max(n, 1)));
                                pen.pole(.{ pa[0] + (pb[0] - pa[0]) * t, pa[1] + (pb[1] - pa[1]) * t }, za);
                            }
                        }
                    };
                } else if (belt.path.len >= 2) for (belt.path[0 .. belt.path.len - 1], belt.path[1..]) |a, b| {
                    pen.beam(cellMiddle(a, cell), base, cellMiddle(b, cell), base, side);
                };
            }
            for (crossings(arena, laid) catch &.{}) |at| pen.ring(cellMiddle(at, cell), 2.4, 0.3, 1.5, palette.accent);

            // Each block: its footprint, a dark plate with a lit edge, then its
            // machines as one prism inset on it, the top lit and the south and
            // east sides darker, with a line on top between machines.
            for (laid.blocks) |b| {
                const x0 = @as(f64, @floatFromInt(b.at.x)) * cell;
                const y0 = @as(f64, @floatFromInt(b.at.y)) * cell;
                const x1 = x0 + @as(f64, @floatFromInt(b.at.width)) * cell;
                const y1 = y0 + @as(f64, @floatFromInt(b.at.height)) * cell;
                pen.gl.beginQuads();
                pen.color(palette.footprint, 1);
                pen.quad(.{ f(x0), f(-y1), 0.05 }, .{ f(x1), f(-y1), 0.05 }, .{ f(x1), f(-y0), 0.05 }, .{ f(x0), f(-y0), 0.05 });
                pen.gl.end();
                pen.gl.beginLines();
                pen.color(palette.footprint_edge, 1);
                pen.rect(x0, -y1, x1, -y0, 0.06);
                pen.gl.end();
            }
            const machines = v.machineBoxes(arena) catch &.{};
            const flow: Frame = .of(laid.in);
            for (laid.blocks, 0..) |b, index| {
                const rows = blockRows(arena, machines, index, flow) catch continue;
                pen.drawManifolds(laid, b, index, rows, flow, cell);
                // One prism a row, so a folded block's manifolds between its rows
                // stay in sight.
                for (rows) |row| {
                    var lo: view.Vec3 = .{ std.math.inf(f64), std.math.inf(f64), 0.15 };
                    var hi: view.Vec3 = .{ -std.math.inf(f64), -std.math.inf(f64), 0 };
                    for (row.machines) |m| {
                        lo = .{ @min(lo[0], cm(m.box.min.x)), @min(lo[1], -cm(m.box.max.y)), lo[2] };
                        hi = .{ @max(hi[0], cm(m.box.max.x)), @max(hi[1], -cm(m.box.min.y)), @max(hi[2], cm(m.box.max.z)) };
                    }
                    if (hi[2] <= lo[2]) continue;
                    pen.prism(lo, hi, .{ .top = palette.top, .south = palette.south, .north = palette.north, .east = palette.east, .west = palette.west });
                    pen.edges(lo, hi, palette.top_edge, palette.side_edge);
                    pen.gl.beginLines();
                    pen.color(palette.top_edge, 1);
                    for (row.machines) |m| {
                        const x = [2]f64{ cm(m.box.min.x), cm(m.box.max.x) };
                        const y = [2]f64{ -cm(m.box.max.y), -cm(m.box.min.y) };
                        // Only the sides inside the prism: its own edges are drawn.
                        const z = hi[2] + 0.03;
                        for (x) |at| if (at > lo[0] + 0.05 and at < hi[0] - 0.05) pen.line(.{ at, y[0], z }, .{ at, y[1], z });
                        for (y) |at| if (at > lo[1] + 0.05 and at < hi[1] - 0.05) pen.line(.{ x[0], at, z }, .{ x[1], at, z });
                    }
                    pen.gl.end();
                }
            }
        }

        /// A block's manifolds, flat on its plate: in each row a line for each
        /// item in, beside its machines on the input side, and a line for each
        /// item out on the output side, with a tap to every machine. A belt from
        /// outside joins its item's line at the block's side; a folded block's
        /// rows share a lane across one end, where fac feeds and collects them.
        fn drawManifolds(pen: Self, laid: view.floor_scene.Floor, b: view.floor_scene.Block, index: usize, rows: []const Row, flow: Frame, cell: f64) void {
            if (rows.len == 0) return;
            _ = index;
            const x0 = @as(f64, @floatFromInt(b.at.x)) * cell;
            const y0 = @as(f64, @floatFromInt(b.at.y)) * cell;
            const x1 = x0 + @as(f64, @floatFromInt(b.at.width)) * cell;
            const y1 = y0 + @as(f64, @floatFromInt(b.at.height)) * cell;
            const block = flow.spans(.{ x0, -y1 }, .{ x1, -y0 });
            const row_w = (block.u[1] - block.u[0]) / @as(f64, @floatFromInt(rows.len));
            // Along the row: where the machines stand, and the shared lane at the
            // end with more room, for a folded block.
            var mv: [2]f64 = .{ std.math.inf(f64), -std.math.inf(f64) };
            for (rows) |row| for (row.machines) |m| {
                const span = flow.spans(.{ cm(m.box.min.x), -cm(m.box.max.y) }, .{ cm(m.box.max.x), -cm(m.box.min.y) });
                mv = .{ @min(mv[0], span.v[0]), @max(mv[1], span.v[1]) };
            };
            const shared: ?f64 = if (rows.len < 2) null else if (mv[0] - block.v[0] >= block.v[1] - mv[1])
                (block.v[0] + mv[0]) / 2
            else
                (mv[1] + block.v[1]) / 2;
            const z = 0.2;
            const half = 0.3;
            for ([_][]const view.floor_scene.Port{ b.inputs, b.outputs }, 0..) |ports, side| {
                const into = side == 0;
                for (ports, 0..) |port, k| {
                    const rgb = view.colorOf(port.item.key);
                    const n: f64 = @floatFromInt(ports.len);
                    const lane = struct {
                        fn at(row: Row, r: usize, into_: bool, k_: usize, n_: f64, start: f64, w: f64) f64 {
                            const rs = start + @as(f64, @floatFromInt(r)) * w;
                            const lo = if (into_) rs else row.u[1];
                            const hi = if (into_) row.u[0] else rs + w;
                            return lo + (@as(f64, @floatFromInt(k_)) + 0.5) * (hi - lo) / n_;
                        }
                    }.at;
                    // Where the belt meets this side, along the row: its end beside
                    // the block, or the side's middle.
                    const port_v = portV(laid, port.item.key, block, flow, cell, into) orelse (block.v[0] + block.v[1]) / 2;
                    const port_row = if (into) 0 else rows.len - 1;
                    for (rows, 0..) |row, r| {
                        const lu = lane(row, r, into, k, n, block.u[0], row_w);
                        var reach: [2]f64 = .{ std.math.inf(f64), -std.math.inf(f64) };
                        for (row.machines) |m| {
                            const span = flow.spans(.{ cm(m.box.min.x), -cm(m.box.max.y) }, .{ cm(m.box.max.x), -cm(m.box.min.y) });
                            const mid = (span.v[0] + span.v[1]) / 2;
                            reach = .{ @min(reach[0], mid), @max(reach[1], mid) };
                            // The tap, from the line to the machine's face.
                            pen.segment(flow.point(lu, mid), flow.point(if (into) row.u[0] else row.u[1], mid), half, z, rgb);
                        }
                        if (r == port_row) reach = .{ @min(reach[0], port_v), @max(reach[1], port_v) };
                        if (shared) |sv| reach = .{ @min(reach[0], sv), @max(reach[1], sv) };
                        pen.segment(flow.point(lu, reach[0]), flow.point(lu, reach[1]), half, z, rgb);
                        if (r == port_row) {
                            // From the block's side, where the belt ends, to the line.
                            const edge = if (into) block.u[0] - cell / 2 else block.u[1] + cell / 2;
                            pen.segment(flow.point(edge, port_v), flow.point(lu, port_v), half, z, rgb);
                        }
                    }
                    if (shared) |sv| {
                        const first = lane(rows[0], 0, into, k, n, block.u[0], row_w);
                        const last = lane(rows[rows.len - 1], rows.len - 1, into, k, n, block.u[0], row_w);
                        pen.segment(flow.point(first, sv), flow.point(last, sv), half, z, rgb);
                    }
                }
            }
        }

        /// A flat belt from `a` to `b`, along x or y, `half` meters to each side.
        fn segment(pen: Self, a: [2]f64, b: [2]f64, half: f64, z: f64, rgb: [3]f32) void {
            pen.gl.beginQuads();
            pen.color(rgb, 1);
            const lx = @min(a[0], b[0]) - half;
            const hx = @max(a[0], b[0]) + half;
            const ly = @min(a[1], b[1]) - half;
            const hy = @max(a[1], b[1]) + half;
            pen.quad(.{ f(lx), f(ly), f(z) }, .{ f(hx), f(ly), f(z) }, .{ f(hx), f(hy), f(z) }, .{ f(lx), f(hy), f(z) });
            pen.gl.end();
        }

        /// A flat ring around `at`, `r` meters out and `width` wide, at height `z`.
        fn ring(pen: Self, at: [2]f64, r: f64, width: f64, z: f64, rgb: [3]f32) void {
            pen.gl.beginQuads();
            pen.color(rgb, 1);
            const n = 32;
            for (0..n) |k| {
                const a0 = @as(f64, @floatFromInt(k)) / n * std.math.tau;
                const a1 = @as(f64, @floatFromInt(k + 1)) / n * std.math.tau;
                const r0 = r - width / 2;
                const r1 = r + width / 2;
                pen.quad(
                    .{ f(at[0] + @cos(a0) * r0), f(at[1] + @sin(a0) * r0), f(z) },
                    .{ f(at[0] + @cos(a0) * r1), f(at[1] + @sin(a0) * r1), f(z) },
                    .{ f(at[0] + @cos(a1) * r1), f(at[1] + @sin(a1) * r1), f(z) },
                    .{ f(at[0] + @cos(a1) * r0), f(at[1] + @sin(a1) * r0), f(z) },
                );
            }
            pen.gl.end();
        }
    };
}

/// How wide, in pixels, a factory's box must look before the map draws the
/// floor inside it rather than a slab: about where its blocks and belts
/// start to read apart.
pub const detail_px = 96;

/// Whether the map draws a factory's floor: its box is at least
/// `detail_px` across on screen and some of it is in the window. A box
/// partly behind the eye is close, so it is drawn whole.
pub fn detailed(cam: view.camera.Camera, width: u32, height: u32, g: view.ghost.Ghost) bool {
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    var lo: [2]f64 = .{ std.math.inf(f64), std.math.inf(f64) };
    var hi: [2]f64 = .{ -std.math.inf(f64), -std.math.inf(f64) };
    var behind: usize = 0;
    for (g.corners()) |c| {
        const p = cam.project(flat(c, 0), w, h) orelse {
            behind += 1;
            continue;
        };
        for (0..2) |k| {
            lo[k] = @min(lo[k], p[k]);
            hi[k] = @max(hi[k], p[k]);
        }
    }
    if (behind == 4) return false;
    if (behind > 0) return true;
    if (hi[0] < 0 or hi[1] < 0 or lo[0] > w or lo[1] > h) return false;
    return @max(hi[0] - lo[0], hi[1] - lo[1]) >= detail_px;
}

/// A floor's rectangle, `lo` to `hi` in meters from its north-west corner,
/// as its four corners on the map, clockwise from the north-west one.
fn turned(g: view.ghost.Ghost, lo: [2]f64, hi: [2]f64) [4][2]f64 {
    return .{ g.toMap(lo), g.toMap(.{ hi[0], lo[1] }), g.toMap(hi), g.toMap(.{ lo[0], hi[1] }) };
}

/// A side's shade by the way it faces (`out`, on the map, y south), as
/// `box` shades a box's sides: south and north lighter, east darkest.
fn sideShade(out: [2]f64) f32 {
    if (@abs(out[0]) > @abs(out[1])) return if (out[0] > 0) 0.58 else 0.66;
    return if (out[1] > 0) 0.77 else 0.85;
}

/// A floor cell's middle in meters from the floor's north-west corner, y
/// south: the floor's own frame.
fn cellCenter(at: view.floor_scene.Cell, cell: f64) [2]f64 {
    return .{ (@as(f64, @floatFromInt(at.x)) + 0.5) * cell, (@as(f64, @floatFromInt(at.y)) + 0.5) * cell };
}

/// The height a factory's floor stands at on the map: projected onto the
/// ground as a block of foundations (`network.floorTop`), or 0 with none.
fn floorHeight(v: *view.View, g: view.ghost.Ghost) f64 {
    const plates = v.onGround() orelse return 0;
    return @floatFromInt(view.network.floorTop(.{ .plates = plates }, g.corners()).top);
}

const rail = view.rail;

/// A foundation's corners in map meters (y south): its north-west one,
/// and its south-east one.
fn cellLo(c: rail.Cell) [2]f64 {
    return .{ @as(f64, @floatFromInt(c.x)) * rail.cell_m, @as(f64, @floatFromInt(c.y)) * rail.cell_m };
}

fn cellHi(c: rail.Cell) [2]f64 {
    return .{ @as(f64, @floatFromInt(c.x + 1)) * rail.cell_m, @as(f64, @floatFromInt(c.y + 1)) * rail.cell_m };
}

pub fn f(x: f64) f32 {
    return @floatCast(x);
}

/// A belt's slab: 1.2 m wide in a 2 m cell, 0.4 m deep, its underside
/// a little off the floor.
const belt_half = 0.6;
const belt_depth = 0.4;
const belt_base = 0.1;

/// A node out of reach: halfway to the dimmed grey, so it recedes and
/// keeps its resource's hue.
fn outOfReach(hue: [3]f32) [3]f32 {
    const grey = palette.dimmed;
    return .{ (hue[0] + grey[0]) / 2, (hue[1] + grey[1]) / 2, (hue[2] + grey[2]) / 2 };
}

fn scaled(rgb: [3]f32, k: f32) [3]f32 {
    return .{ rgb[0] * k, rgb[1] * k, rgb[2] * k };
}

const Faces = struct { top: [3]f32, south: [3]f32, north: [3]f32, east: [3]f32, west: [3]f32 };

/// A map point in meters, y south, in the drawing frame, y north.
fn flat(p: [2]f64, z: f64) view.Vec3 {
    return .{ p[0], -p[1], z };
}

fn flat3(p: [2]f64, z: f64) [3]f32 {
    return .{ f(p[0]), f(-p[1]), f(z) };
}

/// How a factory's box is drawn: the selected planned one as a dark tile,
/// a built one as a slab, a committed or other planned one as an outline.
pub const Look = enum {
    selected,
    built,
    part_built,
    committed,
    planned,

    /// The slab's fill and height in meters, or none.
    fn fill(look: Look) ?struct { rgb: [3]f32, height: f64 } {
        return switch (look) {
            .selected => .{ .rgb = .{ 0.10, 0.30, 0.36 }, .height = 0.6 },
            .built => .{ .rgb = .{ 0.30, 0.36, 0.44 }, .height = 4 },
            .part_built => .{ .rgb = .{ 0.44, 0.38, 0.26 }, .height = 2 },
            .committed, .planned => null,
        };
    }

    /// How the map draws a factory's floor up close: the plate under it,
    /// its machines' fill (none: outlines only), their top edges, and how
    /// bright its belts are.
    fn detail(look: Look) struct { plate: [3]f32, machine: ?[3]f32, edge: [3]f32, belt: f32 } {
        return switch (look) {
            .selected => .{ .plate = .{ 0.08, 0.20, 0.24 }, .machine = .{ 0.30, 0.62, 0.70 }, .edge = .{ 0.55, 0.95, 1 }, .belt = 1 },
            .built => .{ .plate = .{ 0.11, 0.13, 0.16 }, .machine = .{ 0.58, 0.63, 0.70 }, .edge = .{ 0.82, 0.87, 0.93 }, .belt = 1 },
            .part_built => .{ .plate = .{ 0.14, 0.12, 0.09 }, .machine = .{ 0.62, 0.54, 0.38 }, .edge = .{ 0.95, 0.8, 0.5 }, .belt = 0.8 },
            .committed => .{ .plate = .{ 0.09, 0.10, 0.12 }, .machine = null, .edge = .{ 0.95, 0.95, 0.95 }, .belt = 0.55 },
            .planned => .{ .plate = .{ 0.10, 0.08, 0.14 }, .machine = null, .edge = .{ 0.75, 0.55, 1 }, .belt = 0.55 },
        };
    }

    fn edge(look: Look) [3]f32 {
        return switch (look) {
            .selected => .{ 0.55, 0.95, 1 },
            .built => .{ 0.82, 0.87, 0.93 },
            .part_built => .{ 0.95, 0.8, 0.5 },
            .committed => .{ 0.95, 0.95, 0.95 },
            .planned => .{ 0.75, 0.55, 1 },
        };
    }
};

/// A floor cell's middle, in meters, in the drawing frame (y north).
fn cellMiddle(at: view.floor_scene.Cell, cell: f64) [2]f64 {
    return .{ (@as(f64, @floatFromInt(at.x)) + 0.5) * cell, -(@as(f64, @floatFromInt(at.y)) + 0.5) * cell };
}

/// The floor seen along its flow: `u` from the input side to the output
/// side, `v` along a block's row of machines. In the view's meters, y north.
const Frame = struct {
    /// Whether the flow runs along x (in west or east) or along y.
    along_x: bool,
    /// +1 when the flow runs toward +x or +y.
    sign: f64,

    fn of(in: []const u8) Frame {
        if (std.mem.eql(u8, in, "east")) return .{ .along_x = true, .sign = -1 };
        if (std.mem.eql(u8, in, "north")) return .{ .along_x = false, .sign = -1 };
        if (std.mem.eql(u8, in, "south")) return .{ .along_x = false, .sign = 1 };
        return .{ .along_x = true, .sign = 1 };
    }

    /// A view point as `u`, `v`.
    fn uv(fr: Frame, p: [2]f64) [2]f64 {
        return if (fr.along_x) .{ fr.sign * p[0], p[1] } else .{ fr.sign * p[1], p[0] };
    }

    /// `u`, `v` back as a view point.
    fn point(fr: Frame, u: f64, v: f64) [2]f64 {
        return if (fr.along_x) .{ fr.sign * u, v } else .{ v, fr.sign * u };
    }

    /// A box's reach along the flow and along the row.
    fn spans(fr: Frame, lo: [2]f64, hi: [2]f64) struct { u: [2]f64, v: [2]f64 } {
        const a = fr.uv(lo);
        const b = fr.uv(hi);
        return .{ .u = .{ @min(a[0], b[0]), @max(a[0], b[0]) }, .v = .{ @min(a[1], b[1]), @max(a[1], b[1]) } };
    }
};

/// One row of a block's machines, across the flow.
const Row = struct {
    machines: []const view.View.MachineBox,
    /// Where its machines start and end along the flow.
    u: [2]f64,
};

/// A block's machines by row, from the input side: machines that start
/// at the same place along the flow stand in one row.
fn blockRows(arena: std.mem.Allocator, machines: []const view.View.MachineBox, index: usize, flow: Frame) ![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    var members: std.ArrayList(std.ArrayList(view.View.MachineBox)) = .empty;
    for (machines) |m| {
        if (m.block != index) continue;
        const span = flow.spans(.{ cm(m.box.min.x), -cm(m.box.max.y) }, .{ cm(m.box.max.x), -cm(m.box.min.y) });
        const k = for (rows.items, 0..) |row, k| {
            if (@abs(row.u[0] - span.u[0]) < 0.5) break k;
        } else blk: {
            try rows.append(arena, .{ .machines = &.{}, .u = span.u });
            try members.append(arena, .empty);
            break :blk rows.items.len - 1;
        };
        rows.items[k].u = .{ @min(rows.items[k].u[0], span.u[0]), @max(rows.items[k].u[1], span.u[1]) };
        try members.items[k].append(arena, m);
    }
    for (rows.items, members.items) |*row, list| row.machines = list.items;
    std.mem.sort(Row, rows.items, {}, struct {
        fn less(_: void, a: Row, b: Row) bool {
            return a.u[0] < b.u[0];
        }
    }.less);
    return rows.items;
}

/// Along the row, where a belt carrying `key` ends beside the block's
/// input side (`into`) or starts beside its output side, if one does.
fn portV(laid: view.floor_scene.Floor, key: []const u8, block: anytype, flow: Frame, cell: f64, into: bool) ?f64 {
    for (laid.belts) |belt| {
        if (belt.path.len == 0 or !std.mem.eql(u8, belt.item.key, key)) continue;
        const end = flow.uv(cellMiddle(if (into) belt.path[belt.path.len - 1] else belt.path[0], cell));
        const beside = if (into) block.u[0] - cell else block.u[1] + cell;
        if (@abs(end[0] - beside) < 0.5 * cell + 0.01 and end[1] > block.v[0] and end[1] < block.v[1]) return end[1];
    }
    return null;
}

/// Where two belts cross at right angles, away from either one's ends,
/// on one level: a run lifted over another is no crossing. The cells the
/// floor's crossings are in, to mark.
pub fn crossings(arena: std.mem.Allocator, laid: view.floor_scene.Floor) ![]const view.floor_scene.Cell {
    const belts = laid.belts;
    var out: std.ArrayList(view.floor_scene.Cell) = .empty;
    for (belts, 0..) |a, i| {
        for (belts[i + 1 ..], i + 1..) |b, j| {
            if (a.path.len < 2 or b.path.len < 2) continue;
            for (a.path[0 .. a.path.len - 1], a.path[1..]) |a0, a1| {
                for (b.path[0 .. b.path.len - 1], b.path[1..]) |b0, b1| {
                    const at = (crossing(a0, a1, b0, b1) orelse crossing(b0, b1, a0, a1)) orelse continue;
                    if (@abs(laid.levelAt(i, at) - laid.levelAt(j, at)) >= 0.5) continue;
                    for (out.items) |seen| {
                        if (seen.x == at.x and seen.y == at.y) break;
                    } else try out.append(arena, at);
                }
            }
        }
    }
    return out.items;
}

/// Where a run along x from `h0` to `h1` crosses a run along y from `v0`
/// to `v1`, inside both and not at either's end.
fn crossing(h0: view.floor_scene.Cell, h1: view.floor_scene.Cell, v0: view.floor_scene.Cell, v1: view.floor_scene.Cell) ?view.floor_scene.Cell {
    if (h0.y != h1.y or v0.x != v1.x or h0.x == h1.x or v0.y == v1.y) return null;
    const x = v0.x;
    const y = h0.y;
    if (x <= @min(h0.x, h1.x) or x >= @max(h0.x, h1.x)) return null;
    if (y <= @min(v0.y, v1.y) or y >= @max(v0.y, v1.y)) return null;
    return .{ .x = x, .y = y };
}

fn cm(x: i64) f64 {
    return @as(f64, @floatFromInt(x)) / 100;
}

/// A `gl` that keeps what sokol_gl would keep of a frame: each vertex, a
/// quad's four as two triangles (six vertices), and the draw commands,
/// where a primitive like the last one joins its command, as sokol_gl
/// merges them (a strip never does). No window and no GPU: what it costs
/// is the CPU side of drawing a frame.
pub const Recorder = struct {
    gpa: Allocator,
    vertices: std.ArrayList(Vertex) = .empty,
    commands: usize = 0,
    /// Set when a vertex could not be kept for lack of memory.
    out_of_memory: bool = false,
    /// The primitive between `begin...` and `end`, and that of the last
    /// command, which a like one joins.
    open: Primitive = .none,
    last: Primitive = .none,
    /// Vertices given since the `begin...`, for quads.
    given: usize = 0,
    rgba: u32 = 0xffff_ffff,

    pub const Primitive = enum { none, quads, lines, line_strip };

    /// As sokol_gl keeps a vertex: position, texture coordinates, color,
    /// point size.
    pub const Vertex = extern struct { pos: [3]f32, uv: [2]f32, rgba: u32, psize: f32 };

    pub fn init(gpa: Allocator) Recorder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(r: *Recorder) void {
        r.vertices.deinit(r.gpa);
    }

    /// A new frame: the buffers empty, their memory kept, as sokol_gl's are.
    pub fn reset(r: *Recorder) void {
        r.vertices.clearRetainingCapacity();
        r.commands = 0;
        r.last = .none;
        r.open = .none;
        r.out_of_memory = false;
    }

    /// Whether the frame fits sokol_gl's buffers as fac-view sets them up.
    pub fn fits(r: Recorder) bool {
        return r.vertices.items.len <= max_vertices and r.commands <= max_commands and !r.out_of_memory;
    }

    pub fn beginQuads(r: *Recorder) void {
        r.begin(.quads);
    }
    pub fn beginLines(r: *Recorder) void {
        r.begin(.lines);
    }
    pub fn beginLineStrip(r: *Recorder) void {
        r.begin(.line_strip);
    }
    fn begin(r: *Recorder, primitive: Primitive) void {
        r.open = primitive;
        r.given = 0;
    }

    pub fn end(r: *Recorder) void {
        const joins = r.open == r.last and r.open != .line_strip;
        if (!joins) r.commands += 1;
        r.last = r.open;
        r.open = .none;
    }

    pub fn c3f(r: *Recorder, red: f32, green: f32, blue: f32) void {
        r.c4f(red, green, blue, 1);
    }

    pub fn c4f(r: *Recorder, red: f32, green: f32, blue: f32, alpha: f32) void {
        r.rgba = @as(u32, byte(red)) | @as(u32, byte(green)) << 8 | @as(u32, byte(blue)) << 16 | @as(u32, byte(alpha)) << 24;
    }

    fn byte(x: f32) u8 {
        return @intFromFloat(std.math.clamp(x, 0, 1) * 255);
    }

    pub fn v3f(r: *Recorder, x: f32, y: f32, z: f32) void {
        const vertex: Vertex = .{ .pos = .{ x, y, z }, .uv = .{ 0, 0 }, .rgba = r.rgba, .psize = 1 };
        // A quad's fourth vertex starts its second triangle with its first
        // and third.
        if (r.open == .quads and r.given % 4 == 3) {
            const n = r.vertices.items.len;
            if (n >= 3) {
                const first = r.vertices.items[n - 3];
                const third = r.vertices.items[n - 1];
                r.push(first);
                r.push(third);
            }
        }
        r.push(vertex);
        r.given += 1;
    }

    fn push(r: *Recorder, vertex: Vertex) void {
        r.vertices.append(r.gpa, vertex) catch {
            r.out_of_memory = true;
        };
    }
};

test "a box is five quads: thirty vertices in one command" {
    var r: Recorder = .init(std.testing.allocator);
    defer r.deinit();
    const pen: Pen(*Recorder) = .{ .gl = &r };
    pen.box(.{ 0, 0, 0 }, .{ 1, 1, 1 }, .{ 1, 0, 0 });
    try std.testing.expectEqual(30, r.vertices.items.len);
    try std.testing.expectEqual(1, r.commands);
    // A box's edges are lines: a second command; another box joins
    // neither.
    pen.edges(.{ 0, 0, 0 }, .{ 1, 1, 1 }, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    pen.box(.{ 2, 0, 0 }, .{ 3, 1, 1 }, .{ 1, 0, 0 });
    try std.testing.expectEqual(3, r.commands);
    try std.testing.expect(r.fits());
    r.reset();
    try std.testing.expectEqual(0, r.vertices.items.len);
    try std.testing.expectEqual(0, r.commands);
}

test "a quad's second triangle reuses its first and third vertices" {
    var r: Recorder = .init(std.testing.allocator);
    defer r.deinit();
    r.beginQuads();
    r.c3f(1, 1, 1);
    for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }) |p| r.v3f(p[0], p[1], 0);
    r.end();
    const v = r.vertices.items;
    try std.testing.expectEqual(6, v.len);
    try std.testing.expectEqual(v[0].pos, v[3].pos);
    try std.testing.expectEqual(v[2].pos, v[4].pos);
    try std.testing.expectEqual([3]f32{ 0, 1, 0 }, v[5].pos);
    // A strip is never merged.
    r.beginLineStrip();
    r.v3f(0, 0, 0);
    r.v3f(1, 1, 1);
    r.end();
    r.beginLineStrip();
    r.v3f(0, 0, 0);
    r.end();
    try std.testing.expectEqual(3, r.commands);
}

/// A floor 40 m by 30 m, input on the west: one block of two constructors
/// and a belt with a turn.
fn testGhost(arena: Allocator, degrees: u16) !view.ghost.Ghost {
    const text =
        \\{"goals":[],"fits":true,"in":"west","out":"east","cell_m":2,"width":20,"height":15,
        \\"foundations":0,"crossings":0,"loops":0,"inputs":[],"outputs":[],
        \\"blocks":[{"label":"A","recipe":{"key":"R","name":"Iron Plate"},"machine":{"key":"Build_ConstructorMk1_C","name":"Constructor"},
        \\ "machines":2,"clock_percent":100,"clock_percent_fraction":"100","at":{"x":4,"y":2,"width":8,"height":10},
        \\ "inputs":[],"outputs":[],"placements":[{"x_m":14,"y_m":10,"yaw_degrees":0},{"x_m":14,"y_m":20,"yaw_degrees":90}]}],
        \\"belts":[{"item":{"key":"Desc_IronPlate_C","name":"Iron Plate"},"per_minute":20,"line":{"carrier":"belt","mk":1,"count":1},
        \\ "loop":false,"byproduct":false,"path":[{"x":0,"y":7},{"x":3,"y":7},{"x":3,"y":12},{"x":19,"y":12}]}]}
    ;
    const floor = (try view.floor_scene.decode(arena, 0, text, "")).floor;
    return .{ .floor = floor, .sites = &.{}, .center = .{ 1000, -2000 }, .degrees = degrees };
}

fn testCamera(at: [2]f64, distance: f64) view.camera.Camera {
    return .init(.{ .target = flat(at, 0), .yaw = 30, .pitch = 50, .distance = distance });
}

test "a factory shows its floor up close and on screen, a slab far away or out of sight" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const g = try testGhost(arena.allocator(), 0);
    // 40 m across at 100 m fills much of a 1280 x 720 window.
    try std.testing.expect(detailed(testCamera(g.center, 100), 1280, 720, g));
    // At 10 km it is a few pixels.
    try std.testing.expect(!detailed(testCamera(g.center, 10_000), 1280, 720, g));
    // Close, but looking at a place 3 km off.
    try std.testing.expect(!detailed(testCamera(.{ g.center[0] + 3000, g.center[1] }, 100), 1280, 720, g));
    // The eye inside the box: some corners behind it, so it is close.
    var inside = testCamera(g.center, 5);
    inside.now.pitch = 10;
    try std.testing.expect(detailed(inside, 1280, 720, g));
}

test "a floor on the map stays inside its box at any turn, and keeps its count of vertices" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var r: Recorder = .init(std.testing.allocator);
    defer r.deinit();
    const pen: Pen(*Recorder) = .{ .gl = &r };
    var count: ?usize = null;
    for ([_]u16{ 0, 37, 90, 181, 359 }) |degrees| {
        const g = try testGhost(arena.allocator(), degrees);
        r.reset();
        pen.floorOnMap(g, arena.allocator(), .built);
        if (count) |n| try std.testing.expectEqual(n, r.vertices.items.len) else count = r.vertices.items.len;
        // A plate, a block, three belt runs, and two machines of five quads,
        // six vertices a quad; and two machines' top edges, eight a machine.
        try std.testing.expectEqual(@as(usize, (1 + 1 + 3 + 2 * 5) * 6 + 2 * 8), r.vertices.items.len);
        for (r.vertices.items) |vertex| {
            const local = g.toFloor(.{ vertex.pos[0], -vertex.pos[1] });
            try std.testing.expect(local[0] > -0.05 and local[0] < g.widthM() + 0.05);
            try std.testing.expect(local[1] > -0.05 and local[1] < g.heightM() + 0.05);
        }
        // Quads, then lines: two commands, whatever the floor holds.
        try std.testing.expectEqual(@as(usize, 2), r.commands);
    }
    // A committed floor draws its machines as outlines only.
    r.reset();
    pen.floorOnMap(try testGhost(arena.allocator(), 0), arena.allocator(), .committed);
    try std.testing.expectEqual(@as(usize, (1 + 1 + 3) * 6 + 2 * 8), r.vertices.items.len);
}
