//! The view's camera: an orbit about a target, eased toward goal values at
//! a fixed step so a script gives the same frames every run, and the two
//! ways between the screen and the world, `ray` (a pixel to a world point)
//! and `project` (a world point to a pixel).
//!
//! The frame is the one a renderer draws, right-handed and in meters: x
//! east, y north, z up. The game's own frame has y south (`toRender`).
//! Floats here only place pixels; fac's numbers stay exact (ROADMAP.md
//! Q1.1), and a picked point is rounded to the centimeter once, as a map
//! position is.

const std = @import("std");

pub const Vec3 = [3]f64;

/// How fast the camera eases toward its goal, per second: after 1/12 s it
/// has gone 63% of the way.
const ease_rate = 12.0;

/// Pitch stays inside these, in degrees: above the ground, and short of
/// straight down, where the up vector would vanish.
pub const min_pitch = 5.0;
pub const max_pitch = 89.5;

pub const Pose = struct {
    /// The point the camera looks at, in meters.
    target: Vec3,
    /// About the vertical, in degrees: 0 looks north, 90 looks east.
    yaw: f64,
    /// Above the horizon, in degrees.
    pitch: f64,
    /// From the target, in meters.
    distance: f64,
    /// Parallel lines stay parallel: an orthographic view, sized as the
    /// perspective one is at the target, so zoom and pan feel the same.
    ortho: bool = false,
};

/// The isometric view's angles: looking north-west, down the diagonal of
/// a cube, so east runs down and to the right and north up and to the right.
pub const iso_yaw = -45.0;
pub const iso_pitch = 35.264389682754654; // atan(1 / sqrt 2), in degrees

/// Degrees the camera turns for a drag of one point.
pub const drag_degrees = 0.25;

/// The yaw and pitch, in degrees, that a drag of `dx`, `dy` points turns
/// the camera by: right looks right (yaw up, toward east from north), down
/// looks further down (pitch up). Seen from above, the near ground goes
/// the way the mouse goes, as if it were grabbed and turned.
pub fn dragTurn(dx: f64, dy: f64) [2]f64 {
    return .{ dx * drag_degrees, dy * drag_degrees };
}

pub const Camera = struct {
    now: Pose,
    goal: Pose,
    /// The vertical field of view, in degrees.
    fov_y: f64 = 45,

    pub fn init(pose: Pose) Camera {
        return .{ .now = pose, .goal = pose };
    }

    /// Moves `now` toward `goal` by `dt` seconds of easing.
    pub fn step(c: *Camera, dt: f64) void {
        const k = 1 - @exp(-dt * ease_rate);
        for (&c.now.target, c.goal.target) |*v, g| v.* += (g - v.*) * k;
        c.now.yaw += (c.goal.yaw - c.now.yaw) * k;
        c.now.pitch += (c.goal.pitch - c.now.pitch) * k;
        // Distance eases on a log scale, so a zoom feels the same near or far.
        c.now.distance = @exp(@log(c.now.distance) + (@log(c.goal.distance) - @log(c.now.distance)) * k);
        c.now.ortho = c.goal.ortho;
    }

    /// Half the view's height at the target, in meters: what an
    /// orthographic view shows above and below the middle.
    pub fn halfHeight(c: Camera) f64 {
        return c.now.distance * @tan(radians(c.fov_y) / 2);
    }

    /// Whether `now` is within a hair of `goal`: a centimeter, a hundredth
    /// of a degree, a thousandth of the distance.
    pub fn settled(c: Camera) bool {
        for (c.now.target, c.goal.target) |v, g| {
            if (@abs(g - v) > 0.01) return false;
        }
        return @abs(c.goal.yaw - c.now.yaw) <= 0.01 and
            @abs(c.goal.pitch - c.now.pitch) <= 0.01 and
            @abs(c.goal.distance - c.now.distance) <= c.goal.distance * 0.001;
    }

    /// Jumps to the goal.
    pub fn snap(c: *Camera) void {
        c.now = c.goal;
    }

    /// Turns the goal: `yaw` and `pitch` in degrees, pitch kept in range.
    pub fn orbit(c: *Camera, yaw: f64, pitch: f64) void {
        c.goal.yaw += yaw;
        c.goal.pitch = std.math.clamp(c.goal.pitch + pitch, min_pitch, max_pitch);
    }

    /// Moves the goal's target across the ground by a screen offset in
    /// pixels, so the ground under the cursor follows it.
    pub fn pan(c: *Camera, dx: f64, dy: f64, height: f64) void {
        const per_pixel = 2 * c.goal.distance * @tan(radians(c.fov_y) / 2) / height;
        const yaw = radians(c.goal.yaw);
        // East and north on the ground, as the screen's right and up.
        const right: Vec3 = .{ @cos(yaw), -@sin(yaw), 0 };
        const up: Vec3 = .{ @sin(yaw), @cos(yaw), 0 };
        for (&c.goal.target, right, up) |*v, r, u| v.* += (-dx * r + dy * u) * per_pixel;
    }

    /// Multiplies the goal's distance by `factor`, within `[lo, hi]`.
    pub fn zoom(c: *Camera, factor: f64, lo: f64, hi: f64) void {
        c.goal.distance = std.math.clamp(c.goal.distance * factor, lo, hi);
    }

    pub fn eye(c: Camera) Vec3 {
        const p = c.now;
        const yaw = radians(p.yaw);
        const pitch = radians(p.pitch);
        return .{
            p.target[0] - @sin(yaw) * @cos(pitch) * p.distance,
            p.target[1] - @cos(yaw) * @cos(pitch) * p.distance,
            p.target[2] + @sin(pitch) * p.distance,
        };
    }

    /// The near and far planes for drawing, in meters from the eye.
    pub fn depthRange(c: Camera) [2]f64 {
        const far = c.now.distance * 20 + 10_000;
        // Orthographic: the eye's distance only sizes the view, so what is
        // behind the eye is drawn too.
        if (c.now.ortho) return .{ -far, far };
        return .{ @max(0.1, c.now.distance / 200), far };
    }

    /// The camera's right, up, and forward unit vectors, as
    /// `gluLookAt(eye, target, +z)` sets them.
    fn basis(c: Camera) [3]Vec3 {
        const f = normalize(sub(c.now.target, c.eye()));
        const r = normalize(cross(f, .{ 0, 0, 1 }));
        return .{ r, cross(r, f), f };
    }

    /// The ray through pixel `(px, py)` of a `width` by `height` screen, top
    /// left at 0,0: where it starts and which way it goes, unit length.
    pub fn ray(c: Camera, px: f64, py: f64, width: f64, height: f64) struct { from: Vec3, dir: Vec3 } {
        const b = c.basis();
        const t = @tan(radians(c.fov_y) / 2);
        const x = (2 * (px + 0.5) / width - 1) * t * width / height;
        const y = (1 - 2 * (py + 0.5) / height) * t;
        if (c.now.ortho) {
            // Every pixel looks the same way, from its own point on a plane
            // through the eye.
            var from = c.eye();
            for (&from, b[0], b[1]) |*o, r, u| o.* += (r * x + u * y) * c.now.distance;
            return .{ .from = from, .dir = b[2] };
        }
        var dir: Vec3 = undefined;
        for (&dir, b[0], b[1], b[2]) |*d, r, u, f| d.* = f + r * x + u * y;
        return .{ .from = c.eye(), .dir = normalize(dir) };
    }

    /// Where the ray through a pixel meets the horizontal plane at height
    /// `z`; null when it runs parallel or away from it.
    pub fn pick(c: Camera, px: f64, py: f64, width: f64, height: f64, z: f64) ?Vec3 {
        const r = c.ray(px, py, width, height);
        if (@abs(r.dir[2]) < 1e-9) return null;
        const t = (z - r.from[2]) / r.dir[2];
        if (t <= 0 and !c.now.ortho) return null;
        return .{ r.from[0] + r.dir[0] * t, r.from[1] + r.dir[1] * t, z };
    }

    /// The pixel a world point shows at, top left at 0,0; null when it is
    /// behind the camera.
    pub fn project(c: Camera, p: Vec3, width: f64, height: f64) ?[2]f64 {
        const b = c.basis();
        const d = sub(p, c.eye());
        const depth = dot(d, b[2]);
        if (depth <= 1e-6 and !c.now.ortho) return null;
        const t = @tan(radians(c.fov_y) / 2);
        // Orthographic: the depth that scales an offset is the target's.
        const scale = if (c.now.ortho) c.now.distance else depth;
        const x = dot(d, b[0]) / scale / (t * width / height);
        const y = dot(d, b[1]) / scale / t;
        return .{ (x + 1) * width / 2 - 0.5, (1 - y) * height / 2 - 0.5 };
    }
};

/// A game position (whole centimeters, y south) in the drawing frame.
pub fn toRender(x_cm: i64, y_cm: i64, z_cm: i64) Vec3 {
    return .{ @as(f64, @floatFromInt(x_cm)) / 100, -@as(f64, @floatFromInt(y_cm)) / 100, @as(f64, @floatFromInt(z_cm)) / 100 };
}

/// A drawing-frame point as a game position in whole centimeters, rounded
/// once; null past what an i32 holds, as no map position is.
pub fn fromRender(p: Vec3) ?[3]i32 {
    var out: [3]i32 = undefined;
    const game: Vec3 = .{ p[0] * 100, -p[1] * 100, p[2] * 100 };
    for (&out, game) |*o, v| {
        if (!std.math.isFinite(v) or @abs(v) > std.math.maxInt(i32)) return null;
        o.* = @intFromFloat(@round(v));
    }
    return out;
}

pub fn radians(degrees: f64) f64 {
    return degrees * std.math.pi / 180;
}

fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn dot(a: Vec3, b: Vec3) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn normalize(a: Vec3) Vec3 {
    const l = @sqrt(dot(a, a));
    return .{ a[0] / l, a[1] / l, a[2] / l };
}

const testing = std.testing;

test "the middle of the screen picks the point the camera looks at" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    for (0..500) |_| {
        const target: Vec3 = .{ random.float(f64) * 8000 - 4000, random.float(f64) * 8000 - 4000, random.float(f64) * 400 - 200 };
        const cam: Camera = .init(.{
            .target = target,
            .yaw = random.float(f64) * 720 - 360,
            .pitch = min_pitch + random.float(f64) * (max_pitch - min_pitch),
            .distance = 10 + random.float(f64) * 5000,
        });
        // An even screen has no middle pixel; the middle is between four.
        const hit = cam.pick(639.5, 359.5, 1280, 720, target[2]).?;
        const want = fromRender(target).?;
        const got = fromRender(hit).?;
        try testing.expectEqual(want[0], got[0]);
        try testing.expectEqual(want[1], got[1]);
    }
}

test "right of the middle picks east of the target when looking north" {
    const cam: Camera = .init(.{ .target = .{ 100, 200, 0 }, .yaw = 0, .pitch = 60, .distance = 500 });
    const hit = cam.pick(900, 359.5, 1280, 720, 0).?;
    try testing.expect(hit[0] > 100);
    try testing.expectApproxEqAbs(@as(f64, 200), hit[1], 1e-6);
}

test "project undoes pick" {
    var prng: std.Random.DefaultPrng = .init(0xface);
    const random = prng.random();
    for (0..500) |_| {
        const cam: Camera = .init(.{
            .target = .{ random.float(f64) * 100, random.float(f64) * 100, 0 },
            .yaw = random.float(f64) * 360,
            .pitch = 20 + random.float(f64) * 60,
            .distance = 50 + random.float(f64) * 500,
        });
        const px = random.float(f64) * 1280;
        const py = 200 + random.float(f64) * 520;
        const hit = cam.pick(px, py, 1280, 720, 0) orelse continue;
        const back = cam.project(hit, 1280, 720).?;
        try testing.expectApproxEqAbs(px, back[0], 1e-6);
        try testing.expectApproxEqAbs(py, back[1], 1e-6);
    }
}

test "orthographic: the middle picks the target, and project undoes pick" {
    var prng: std.Random.DefaultPrng = .init(0x150);
    const random = prng.random();
    for (0..500) |_| {
        const target: Vec3 = .{ random.float(f64) * 400, random.float(f64) * 400, 0 };
        const cam: Camera = .init(.{
            .target = target,
            .yaw = random.float(f64) * 360 - 180,
            .pitch = min_pitch + random.float(f64) * (max_pitch - min_pitch),
            .distance = 20 + random.float(f64) * 800,
            .ortho = true,
        });
        const mid = cam.pick(639.5, 359.5, 1280, 720, 0).?;
        try testing.expectApproxEqAbs(target[0], mid[0], 1e-6);
        try testing.expectApproxEqAbs(target[1], mid[1], 1e-6);
        const px = random.float(f64) * 1280;
        const py = random.float(f64) * 720;
        const hit = cam.pick(px, py, 1280, 720, 0) orelse continue;
        const back = cam.project(hit, 1280, 720).?;
        try testing.expectApproxEqAbs(px, back[0], 1e-6);
        try testing.expectApproxEqAbs(py, back[1], 1e-6);
    }
}

test "orthographic: a thing's size on screen does not change with its depth" {
    const cam: Camera = .init(.{ .target = .{ 0, 0, 0 }, .yaw = iso_yaw, .pitch = iso_pitch, .distance = 100, .ortho = true });
    // Two meter-long east-west sticks, one near the camera, one far.
    const near_a = cam.project(.{ 30, -30, 0 }, 1280, 720).?;
    const near_b = cam.project(.{ 31, -30, 0 }, 1280, 720).?;
    const far_a = cam.project(.{ -30, 30, 0 }, 1280, 720).?;
    const far_b = cam.project(.{ -29, 30, 0 }, 1280, 720).?;
    try testing.expectApproxEqAbs(near_b[0] - near_a[0], far_b[0] - far_a[0], 1e-9);
    try testing.expectApproxEqAbs(near_b[1] - near_a[1], far_b[1] - far_a[1], 1e-9);
    // East runs right and down, north right and up.
    try testing.expect(near_b[0] > near_a[0] and near_b[1] > near_a[1]);
    const north = cam.project(.{ 30, -29, 0 }, 1280, 720).?;
    try testing.expect(north[0] > near_a[0] and north[1] < near_a[1]);
}

test "the camera settles on its goal at a fixed step" {
    var cam: Camera = .init(.{ .target = .{ 0, 0, 0 }, .yaw = 0, .pitch = 45, .distance = 100 });
    cam.goal.target = .{ 500, -300, 0 };
    cam.orbit(90, 30);
    cam.zoom(4, 1, 10_000);
    var frames: usize = 0;
    while (!cam.settled()) : (frames += 1) {
        try testing.expect(frames < 600);
        cam.step(1.0 / 60.0);
    }
    try testing.expect(frames > 10);
    try testing.expectEqual(@as(f64, 75), cam.goal.pitch);
}

test "a drag right turns the view right, as a game's mouse does" {
    var cam: Camera = .init(.{ .target = .{ 0, 0, 0 }, .yaw = 0, .pitch = 30, .distance = 100 });
    // North of the target: straight ahead of a camera looking north.
    const ahead: Vec3 = .{ 0, 60, 0 };
    const before = cam.project(ahead, 1280, 720).?;
    const right = dragTurn(40, 0);
    try testing.expect(right[0] > 0); // yaw up: from north toward east
    cam.orbit(right[0], right[1]);
    cam.snap();
    const after = cam.project(ahead, 1280, 720).?;
    // What lay ahead slides left as the view turns right; the camera
    // walks round to the west of the target to look north-east.
    try testing.expect(after[0] < before[0] - 50);
    try testing.expect(cam.eye()[0] < 0);
    // A drag down looks further down.
    const down = dragTurn(0, 40);
    try testing.expect(down[0] == 0 and down[1] > 0);
}

test "a pitch past straight down stops short of it" {
    var cam: Camera = .init(.{ .target = .{ 0, 0, 0 }, .yaw = 0, .pitch = 45, .distance = 100 });
    cam.orbit(0, 400);
    try testing.expectEqual(max_pitch, cam.goal.pitch);
    cam.orbit(0, -400);
    try testing.expectEqual(min_pitch, cam.goal.pitch);
}

test "game positions round-trip through the drawing frame" {
    const p = toRender(-249899, -190381, -1740);
    try testing.expectEqual([3]i32{ -249899, -190381, -1740 }, fromRender(p).?);
    try testing.expect(p[1] > 0); // south is negative y in the drawing frame
}
