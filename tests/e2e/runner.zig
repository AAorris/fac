//! End-to-end runner: `e2e-runner <fac> <cases.zon> <golden dir> [--update]`.
//!
//! Runs the built fac once per case in cases.zon and compares a transcript
//! of the run (arguments, exit code, stdout, stderr) with
//! `<golden dir>/<case name>.txt`. With `--update` it writes the transcripts
//! instead; read the diff before committing (ROADMAP.md Q5.3). A golden
//! file with no case is stale and fails the run, so none outlives its case.

const std = @import("std");

const Case = struct {
    name: []const u8,
    args: []const []const u8,
};

/// Largest output a case may print; larger means a runaway command.
const max_output_bytes = 4 * 1024 * 1024;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {}; // The exit code still reports the result.

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4 or args.len > 5 or (args.len == 5 and !std.mem.eql(u8, args[4], "--update"))) {
        try out.writeAll("usage: e2e-runner <fac> <cases.zon> <golden dir> [--update]\n");
        return 2;
    }
    const fac_path = args[1];
    const update = args.len == 5;
    const cwd = std.Io.Dir.cwd();

    const source = try cwd.readFileAllocOptions(io, args[2], arena, .limited(1024 * 1024), .of(u8), 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const cases = std.zon.parse.fromSlice([]const Case, .{
        .gpa = init.gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| {
        if (err == error.ParseZon) diagnostics.log(args[2]);
        try out.print("{s}: cannot read cases: {t}\n", .{ args[2], err });
        return 1;
    };

    var golden_dir = try cwd.openDir(io, args[3], .{ .iterate = true });
    defer golden_dir.close(io);

    var failures: usize = 0;
    for (cases, 0..) |case, index| {
        for (cases[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.name, case.name)) {
                try out.print("FAIL {s}: the case name is used twice\n", .{case.name});
                failures += 1;
            }
        }
        const transcript = try runCase(arena, io, fac_path, case);
        const file_name = try arena.print("{s}.txt", .{case.name});
        if (update) {
            try golden_dir.writeFile(io, .{ .sub_path = file_name, .data = transcript });
            continue;
        }
        const expected = golden_dir.readFileAlloc(io, file_name, arena, .limited(max_output_bytes)) catch |err| switch (err) {
            error.FileNotFound => {
                try out.print("FAIL {s}: no golden file; run `zig build e2e -Dupdate-golden` and read it\n", .{case.name});
                failures += 1;
                continue;
            },
            else => return err,
        };
        if (!std.mem.eql(u8, expected, transcript)) {
            failures += 1;
            try reportDifference(out, case.name, expected, transcript);
        }
    }

    // Stale golden files: no case writes them any more.
    var entries = golden_dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".txt")) continue;
        const name = entry.name[0 .. entry.name.len - ".txt".len];
        const known = for (cases) |case| {
            if (std.mem.eql(u8, case.name, name)) break true;
        } else false;
        if (known) continue;
        if (update) {
            try golden_dir.deleteFile(io, entry.name);
        } else {
            try out.print("FAIL {s}: golden file has no case in cases.zon\n", .{entry.name});
            failures += 1;
        }
    }

    if (update) {
        try out.print("e2e: wrote {d} golden files\n", .{cases.len});
        return 0;
    }
    if (failures > 0) {
        try out.print("e2e: {d} of {d} cases failed\n", .{ failures, cases.len });
        return 1;
    }
    return 0;
}

/// Runs fac with the case's arguments and returns the transcript.
fn runCase(arena: std.mem.Allocator, io: std.Io, fac_path: []const u8, case: Case) ![]const u8 {
    const argv = try arena.alloc([]const u8, case.args.len + 1);
    argv[0] = fac_path;
    @memcpy(argv[1..], case.args);
    const result = try std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(max_output_bytes),
        .stderr_limit = .limited(max_output_bytes),
    });
    var transcript: std.Io.Writer.Allocating = .init(arena);
    const w = &transcript.writer;
    try w.writeAll("$ fac");
    for (case.args) |arg| {
        if (arg.len == 0 or std.mem.findAny(u8, arg, " \"'") != null) {
            try w.print(" '{s}'", .{arg});
        } else {
            try w.print(" {s}", .{arg});
        }
    }
    switch (result.term) {
        .exited => |code| try w.print("\nexit: {d}\n", .{code}),
        .signal, .stopped, .unknown => try w.print("\nexit: crashed ({any})\n", .{result.term}),
    }
    try w.print("--- stdout\n{s}--- stderr\n{s}", .{ result.stdout, result.stderr });
    return transcript.written();
}

/// Prints the first line that differs, with its line number.
fn reportDifference(out: *std.Io.Writer, name: []const u8, expected: []const u8, actual: []const u8) !void {
    var want = std.mem.splitScalar(u8, expected, '\n');
    var got = std.mem.splitScalar(u8, actual, '\n');
    var line: usize = 1;
    while (true) : (line += 1) {
        const a = want.next();
        const b = got.next();
        if (a == null and b == null) break;
        if (a != null and b != null and std.mem.eql(u8, a.?, b.?)) continue;
        try out.print("FAIL {s}: line {d} differs\n  expected: {s}\n  actual:   {s}\n", .{
            name,
            line,
            a orelse "(end of file)",
            b orelse "(end of file)",
        });
        return;
    }
    try out.print("FAIL {s}: differs\n", .{name});
}
