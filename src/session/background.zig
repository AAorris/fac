//! A session's work on a thread of its own, so a window keeps drawing and
//! turning its camera while fac lays a floor out or reads the world.
//!
//! The window and the worker share the session under one lock (`lock`).
//! The worker holds it while it changes the session and lets it go for
//! each fac run (`fac`), so the window takes it to step the camera and
//! draw what the session holds then. The view lays each answer into new
//! memory and swaps it in once fac has answered (`View.swap`), so what it
//! draws mid-run is the last answer, whole.
//!
//! The window hands the worker one job at a time (`post`): a line, typed
//! or made from input, or a look at the files (`poll`). It takes the job's
//! effect once done (`take`) before it posts the next, so lines keep their
//! order, and `wait`, `settle`, and `shot` pace them as before. A script
//! runs on the window's own thread, as it did, so its frames are the same
//! every run: a fac run there keeps the lock.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const view = @import("../view/view.zig");

const Effect = view.View.Effect;

/// `Target` is what the work changes: a `Session`, or a test's stand-in,
/// with `applyTyped(arena, line, out) !Effect` and `poll(out) !void`.
pub fn Background(comptime Target: type) type {
    return struct {
        const B = @This();

        pub const Job = union(enum) {
            /// A line, as a person types it.
            line: []const u8,
            /// A look at the state log and design file for changes.
            poll,
        };

        /// A job's effect, or the error it ended with.
        pub const Done = anyerror!Effect;

        /// True on the worker's thread only.
        threadlocal var on_worker: bool = false;

        gpa: Allocator,
        io: std.Io,
        /// The runner that does fac's work.
        inner: view.Fac,
        target: *Target = undefined,
        out: *Writer = undefined,
        /// Guards the target. The window holds it to draw and to turn input
        /// into commands; the worker holds it for a job, but for its fac runs.
        lock: std.Io.Mutex = .init,
        /// Guards the fields below it.
        jobs: std.Io.Mutex = .init,
        changed: std.Io.Condition = .init,
        pending: ?Job = null,
        running: bool = false,
        done: ?Done = null,
        stopping: bool = false,
        thread: ?std.Thread = null,
        /// The job's line and what it allocates, kept until its effect is
        /// taken: a `shot`'s path points into it.
        arena: std.heap.ArenaAllocator,

        pub fn init(gpa: Allocator, io: std.Io, inner: view.Fac) B {
            return .{ .gpa = gpa, .io = io, .inner = inner, .arena = .init(gpa) };
        }

        /// The runner to give the target: `inner`, letting the lock go
        /// while it runs on the worker's thread. `b` must not move.
        pub fn fac(b: *B) view.Fac {
            return .{ .context = b, .runFn = runIn };
        }

        fn runIn(context: *const anyopaque, arena: Allocator, args: []const [:0]const u8, stdout: *Writer, stderr: *Writer) view.Fac.Error!u8 {
            const b: *B = @ptrCast(@alignCast(@constCast(context)));
            if (!on_worker) return b.inner.run(arena, args, stdout, stderr);
            b.lock.unlock(b.io);
            defer b.lock.lockUncancelable(b.io);
            return b.inner.run(arena, args, stdout, stderr);
        }

        /// Starts the worker on `target`, answering on `out`. Call with the
        /// lock not held; `target` and `out` are used under the lock only.
        pub fn start(b: *B, target: *Target, out: *Writer) std.Thread.SpawnError!void {
            b.target = target;
            b.out = out;
            b.thread = try std.Thread.spawn(.{}, work, .{b});
        }

        /// Stops the worker once its job, if any, is done. Call with the
        /// lock not held.
        pub fn stop(b: *B) void {
            const thread = b.thread orelse return;
            b.jobs.lockUncancelable(b.io);
            b.stopping = true;
            b.changed.signal(b.io);
            b.jobs.unlock(b.io);
            thread.join();
            b.thread = null;
        }

        pub fn deinit(b: *B) void {
            b.stop();
            b.arena.deinit();
        }

        /// No job waits or runs, and no effect waits to be taken.
        pub fn idle(b: *B) bool {
            b.jobs.lockUncancelable(b.io);
            defer b.jobs.unlock(b.io);
            return b.pending == null and !b.running and b.done == null;
        }

        /// Hands the worker `job` when `idle`; its line is copied.
        pub fn post(b: *B, job: Job) Allocator.Error!void {
            std.debug.assert(b.thread != null and b.idle());
            _ = b.arena.reset(.retain_capacity);
            const kept: Job = switch (job) {
                .line => |text| .{ .line = try b.arena.allocator().dupe(u8, text) },
                .poll => .poll,
            };
            b.jobs.lockUncancelable(b.io);
            defer b.jobs.unlock(b.io);
            b.pending = kept;
            b.changed.signal(b.io);
        }

        /// The last job's effect, once it is done; it stays valid until the
        /// next `post`.
        pub fn take(b: *B) ?Done {
            b.jobs.lockUncancelable(b.io);
            defer b.jobs.unlock(b.io);
            const done = b.done orelse return null;
            b.done = null;
            return done;
        }

        fn work(b: *B) void {
            on_worker = true;
            while (true) {
                b.jobs.lockUncancelable(b.io);
                while (b.pending == null and !b.stopping) b.changed.waitUncancelable(b.io, &b.jobs);
                if (b.stopping) {
                    b.jobs.unlock(b.io);
                    return;
                }
                const job = b.pending.?;
                b.pending = null;
                b.running = true;
                b.jobs.unlock(b.io);

                b.lock.lockUncancelable(b.io);
                const done: Done = switch (job) {
                    .line => |text| b.target.applyTyped(b.arena.allocator(), text, b.out),
                    .poll => if (b.target.poll(b.out)) .none else |err| err,
                };
                b.lock.unlock(b.io);

                b.jobs.lockUncancelable(b.io);
                b.running = false;
                b.done = done;
                b.jobs.unlock(b.io);
            }
        }
    };
}

/// A target whose `applyTyped` runs fac once through the runner it holds,
/// which waits in the middle of the run until the test lets it go.
const Fake = struct {
    fac: view.Fac = undefined,
    lines: std.ArrayList(u8) = .empty,
    gpa: Allocator,
    polls: usize = 0,

    pub fn applyTyped(t: *Fake, arena: Allocator, line: []const u8, out: *Writer) !Effect {
        try t.lines.appendSlice(t.gpa, line);
        try t.lines.append(t.gpa, ';');
        var stdout: Writer.Allocating = .init(arena);
        var stderr: Writer.Allocating = .init(arena);
        const code = try t.fac.run(arena, &.{"layout"}, &stdout.writer, &stderr.writer);
        try out.print("{s} {d}\n", .{ line, code });
        if (std.mem.startsWith(u8, line, "shot ")) return .{ .shot = line["shot ".len..] };
        return .none;
    }

    pub fn poll(t: *Fake, out: *Writer) !void {
        t.polls += 1;
        try out.writeAll("polled\n");
    }
};

/// A runner that says it started, then waits to be let go.
const Gate = struct {
    io: std.Io,
    started: std.Io.Event = .unset,
    go: std.Io.Event = .unset,
    /// Whether the lock was free while the run waited.
    lock: ?*std.Io.Mutex = null,
    lock_free: ?bool = null,

    fn runner(g: *Gate) view.Fac {
        return .{ .context = g, .runFn = run };
    }

    fn run(context: *const anyopaque, arena: Allocator, args: []const [:0]const u8, stdout: *Writer, stderr: *Writer) view.Fac.Error!u8 {
        _ = .{ arena, args, stdout, stderr };
        const g: *Gate = @ptrCast(@alignCast(@constCast(context)));
        if (g.lock) |m| {
            const free = m.tryLock();
            if (free) m.unlock(g.io);
            g.lock_free = free;
        }
        g.started.set(g.io);
        g.go.waitUncancelable(g.io);
        g.go.reset();
        return 0;
    }
};

fn waitDone(b: anytype) !Effect {
    while (true) {
        if (b.take()) |done| return done;
        try std.Io.sleep(b.io, .fromMilliseconds(1), .awake);
    }
}

test "while fac runs on the worker the lock is free, so a window draws; jobs answer in order" {
    const testing = std.testing;
    const io = testing.io;
    var gate: Gate = .{ .io = io };
    var b: Background(Fake) = .init(testing.allocator, io, gate.runner());
    defer b.deinit();
    var target: Fake = .{ .gpa = testing.allocator };
    defer target.lines.deinit(testing.allocator);
    target.fac = b.fac();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try b.start(&target, &out.writer);

    try b.post(.{ .line = "scene floor hmf 1" });
    gate.started.waitUncancelable(io);
    gate.started.reset();
    // Mid-run: a frame takes the lock, draws, and lets it go.
    try testing.expect(b.lock.tryLock());
    try testing.expect(!b.idle());
    try testing.expectEqual(@as(?Background(Fake).Done, null), b.take());
    b.lock.unlock(io);
    gate.go.set(io);
    try testing.expectEqual(Effect.none, try waitDone(&b));
    try testing.expect(b.idle());

    // The next job, and its effect valid until the one after.
    try b.post(.{ .line = "shot a.png" });
    gate.started.waitUncancelable(io);
    gate.started.reset();
    gate.go.set(io);
    const shot = try waitDone(&b);
    try testing.expectEqualStrings("a.png", shot.shot);

    try b.post(.poll);
    try testing.expectEqual(Effect.none, try waitDone(&b));
    try testing.expectEqual(@as(usize, 1), target.polls);
    try testing.expectEqualStrings("scene floor hmf 1;shot a.png;", target.lines.items);
    try testing.expectEqualStrings("scene floor hmf 1 0\nshot a.png 0\npolled\n", out.written());
}

test "a fac run off the worker's thread keeps the lock: a script's frames run as before" {
    const testing = std.testing;
    const io = testing.io;
    var gate: Gate = .{ .io = io };
    var b: Background(Fake) = .init(testing.allocator, io, gate.runner());
    defer b.deinit();
    gate.lock = &b.lock;
    var target: Fake = .{ .gpa = testing.allocator, .fac = b.fac() };
    defer target.lines.deinit(testing.allocator);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    // This thread holds the lock, as a window running a script does.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    b.lock.lockUncancelable(io);
    gate.go.set(io);
    _ = try target.applyTyped(arena.allocator(), "scene floor rip 5", &out.writer);
    try testing.expectEqual(@as(?bool, false), gate.lock_free);
    b.lock.unlock(io);

    // On the worker, the run lets it go.
    try b.start(&target, &out.writer);
    try b.post(.{ .line = "scene floor rip 5" });
    gate.started.waitUncancelable(io);
    gate.go.set(io);
    _ = try waitDone(&b);
    try testing.expectEqual(@as(?bool, true), gate.lock_free);
}
