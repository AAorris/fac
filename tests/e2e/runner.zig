//! End-to-end runner:
//! `e2e-runner <fac> <cases.zon> <golden dir> [--update] [--features=<map.md>] [quoting.md ...]`
//!
//! Runs the built fac once per case in cases.zon and compares a transcript
//! of the run (arguments, exit code, stdout, stderr) with
//! `<golden dir>/<case name>.txt`. With `--update` it writes the transcripts
//! instead; read the diff before committing (ROADMAP.md Q5.3). A golden
//! file with no case is stale and fails the run, so none outlives its case.
//!
//! Each case runs in a fresh, empty directory, so cases cannot see each
//! other's files. A case may first write `files` there and run `setup`
//! commands; its transcript then starts with them, and ends with every file
//! the directory holds after the run, such as a state log fac appended to.
//!
//! Each markdown file named after the golden dir quotes fac's output in
//! fenced blocks that follow a line `<!-- golden: <case> -->`. Every line
//! of such a block must be a line of that case's golden file, ignoring
//! indentation and a trailing comma, so an excerpt of JSON reads as a
//! line of the whole; a line `...` is skipped, and a command line, `$ fac
//! ...`, may use double quotes where the transcript has single ones. The
//! block's last command must be the case's own; commands before it may
//! be the case's setup lines, `# setup: fac ...`, so a quote can show
//! every command it takes to get there, in order. So docs that quote fac cannot
//! drift from what it prints.
//!
//! `--features=<map.md>` names the feature map (docs/features.md). Each
//! line that starts `Cases:` lists, in backticks, the cases that test one
//! feature. Every case must be listed exactly once, and every listed name
//! must be a case, so a new case lands with its feature on the map. The
//! map is also checked for quotes, like the quoting files.

const std = @import("std");

const Case = struct {
    name: []const u8,
    args: []const []const u8,
    files: []const File = &.{},
    /// fac commands run before `args`, each as its arguments.
    setup: []const []const []const u8 = &.{},
};

const File = struct {
    name: []const u8,
    data: []const u8,
};

/// Largest output a case may print; larger means a runaway command.
const max_output_bytes = 4 * 1024 * 1024;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {}; // The exit code still reports the result.

    const args = try init.minimal.args.toSlice(arena);
    const usage = "usage: e2e-runner <fac> <cases.zon> <golden dir> [--update] [--features=<map.md>] [quoting.md ...]\n";
    if (args.len < 4) {
        try out.writeAll(usage);
        return 2;
    }
    var update = false;
    var quoting: std.ArrayList([]const u8) = .empty;
    var feature_map: ?[]const u8 = null;
    for (args[4..]) |arg| {
        if (std.mem.eql(u8, arg, "--update")) {
            update = true;
        } else if (std.mem.startsWith(u8, arg, "--features=")) {
            if (arg.len == "--features=".len) {
                try out.writeAll(usage);
                return 2;
            }
            feature_map = arg["--features=".len..];
            try quoting.append(arena, feature_map.?);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try out.writeAll(usage);
            return 2;
        } else try quoting.append(arena, arg);
    }
    const cwd = std.Io.Dir.cwd();
    // Cases run in their own directories, so fac is named absolutely.
    const fac_path = try cwd.realPathFileAlloc(io, args[1], arena);
    var work = try cwd.createDirPathOpen(io, ".zig-cache/e2e", .{});
    defer work.close(io);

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
        const transcript = try runCase(arena, io, work, fac_path, case);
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
        // Said now, so a new case finds its place on the map before the
        // next run fails on it.
        if (feature_map) |path| _ = try checkFeatureMap(arena, io, out, cases, path);
        return 0;
    }
    const stream_failures = try checkSharedStreams(arena, io, out, work, fac_path);
    var quote_failures: usize = 0;
    for (quoting.items) |path| quote_failures += try checkQuotes(arena, io, out, golden_dir, cases, path);
    const map_failures = if (feature_map) |path| try checkFeatureMap(arena, io, out, cases, path) else 0;
    if (failures > 0) try out.print("e2e: {d} of {d} cases failed\n", .{ failures, cases.len });
    if (stream_failures > 0) try out.print("e2e: {d} shared stream checks failed\n", .{stream_failures});
    if (quote_failures > 0) try out.print("e2e: {d} quoted lines are not in their golden files\n", .{quote_failures});
    if (map_failures > 0) try out.print("e2e: the feature map has {d} problems\n", .{map_failures});
    if (failures + stream_failures + quote_failures + map_failures > 0) return 1;
    return 0;
}

/// Checks every block of `path` quoted under `<!-- golden: <case> -->`
/// against that case's golden file, and returns how many lines fail.
fn checkQuotes(arena: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, golden_dir: std.Io.Dir, cases: []const Case, path: []const u8) !usize {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_output_bytes));
    var failures: usize = 0;
    var lines: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, text, '\n');
    while (split.next()) |line| try lines.append(arena, std.mem.trim(u8, line, " \r"));
    const prefix = "<!-- golden: ";
    var index: usize = 0;
    while (index < lines.items.len) : (index += 1) {
        const line = lines.items[index];
        if (!std.mem.startsWith(u8, line, prefix) or !std.mem.endsWith(u8, line, " -->")) continue;
        const marker = index + 1; // as editors number lines
        const name = line[prefix.len .. line.len - " -->".len];
        const known = for (cases) |case| {
            if (std.mem.eql(u8, case.name, name)) break true;
        } else false;
        const golden: ?[]const u8 = if (!known) null else golden_dir.readFileAlloc(io, try arena.print("{s}.txt", .{name}), arena, .limited(max_output_bytes)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (golden == null) {
            try out.print("FAIL {s}:{d}: {s} has no golden file\n", .{ path, marker, name });
            failures += 1;
        }
        // The fence must follow; a line that is not one is looked at again.
        if (index + 1 >= lines.items.len or !std.mem.startsWith(u8, lines.items[index + 1], "```")) {
            try out.print("FAIL {s}:{d}: a golden quote must open a ``` block on the next line\n", .{ path, marker });
            failures += 1;
            continue;
        }
        index += 2;
        // The block's last command is the case's own; a command before it
        // may be one of the case's setup commands.
        var last_command: usize = index;
        var scan = index;
        while (scan < lines.items.len and !std.mem.startsWith(u8, lines.items[scan], "```")) : (scan += 1) {
            if (std.mem.startsWith(u8, lines.items[scan], "$ ")) last_command = scan;
        }
        while (index < lines.items.len and !std.mem.startsWith(u8, lines.items[index], "```")) : (index += 1) {
            const quoted = lines.items[index];
            if (quoted.len == 0 or std.mem.eql(u8, quoted, "...")) continue;
            const found = if (golden) |g| hasLine(g, quoted, index < last_command) else true;
            if (!found) {
                try out.print("FAIL {s}:{d}: not in golden/{s}.txt: {s}\n", .{ path, index + 1, name, quoted });
                failures += 1;
            }
        }
        if (index >= lines.items.len) {
            try out.print("FAIL {s}:{d}: the golden quote's ``` block is never closed\n", .{ path, marker });
            failures += 1;
        }
    }
    return failures;
}

/// Checks the feature map at `path`: every case is listed on a `Cases:`
/// line exactly once, and every name listed is a case. Returns how many
/// problems it found.
fn checkFeatureMap(arena: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, cases: []const Case, path: []const u8) !usize {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_output_bytes));
    var failures: usize = 0;
    const listed = try arena.alloc(usize, cases.len);
    @memset(listed, 0);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trim(u8, raw, " \r");
        if (!std.mem.startsWith(u8, line, "Cases:")) continue;
        var parts = std.mem.splitScalar(u8, line["Cases:".len..], '`');
        _ = parts.next(); // before the first backtick
        while (parts.next()) |name| {
            const known = for (cases, 0..) |case, index| {
                if (std.mem.eql(u8, case.name, name)) break index;
            } else null;
            if (known) |index| {
                listed[index] += 1;
            } else {
                try out.print("FAIL {s}:{d}: `{s}` is not a case in cases.zon\n", .{ path, number, name });
                failures += 1;
            }
            _ = parts.next(); // the text between this name and the next
        }
    }
    for (cases, listed, 0..) |case, count, index| {
        // A repeated name is reported as such; its first case counts for it.
        const repeated = for (cases[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.name, case.name)) break true;
        } else false;
        if (repeated or count == 1) continue;
        if (count == 0) {
            try out.print("FAIL {s}: not on the feature map; list it under the feature it tests in {s}\n", .{ case.name, path });
        } else {
            try out.print("FAIL {s}: listed {d} times in {s}; list it once\n", .{ case.name, count, path });
        }
        failures += 1;
    }
    return failures;
}

/// Whether `text` has a line equal to `quoted`, both without indentation
/// or a trailing comma. A command, `$ fac ...`, may quote its words with
/// double quotes where the transcript has single ones, and, when `setup`
/// is true, matches a setup line, `# setup: fac ...`, instead.
fn hasLine(text: []const u8, quoted: []const u8, setup: bool) bool {
    const want = std.mem.trimEnd(u8, quoted, ",");
    const command = std.mem.startsWith(u8, want, "$ ");
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const have = std.mem.trimEnd(u8, std.mem.trim(u8, line, " "), ",");
        if (std.mem.eql(u8, have, want)) return true;
        if (!command) continue;
        if (sameCommand(have, want)) return true;
        const setup_prefix = "# setup: ";
        if (setup and std.mem.startsWith(u8, have, setup_prefix) and sameCommand(have[setup_prefix.len..], want["$ ".len..])) return true;
    }
    return false;
}

/// Whether two command lines are the same where `want` may have double
/// quotes in place of `have`'s single ones.
fn sameCommand(have: []const u8, want: []const u8) bool {
    if (have.len != want.len) return false;
    for (have, want) |h, w| {
        if (h != w and !(h == '\'' and w == '"')) return false;
    }
    return true;
}

/// Runs the case in a fresh directory under `work` and returns the
/// transcript.
fn runCase(arena: std.mem.Allocator, io: std.Io, work: std.Io.Dir, fac_path: []const u8, case: Case) ![]const u8 {
    try work.deleteTree(io, case.name);
    var dir = try work.createDirPathOpen(io, case.name, .{ .open_options = .{ .iterate = true } });
    // Deferred in this order, the directory is closed before it is deleted.
    defer work.deleteTree(io, case.name) catch {}; // a leftover is cleared by the next run
    defer dir.close(io);

    var transcript: std.Io.Writer.Allocating = .init(arena);
    const w = &transcript.writer;
    for (case.files) |file| {
        try dir.writeFile(io, .{ .sub_path = file.name, .data = file.data });
        try w.print("--- file {s}\n", .{file.name});
        try writeFileText(w, file.data);
    }
    for (case.setup) |setup| {
        const result = try runFac(arena, io, dir, fac_path, setup);
        try w.writeAll("# setup: fac");
        try writeArgs(w, setup);
        if (result.term != .exited or result.term.exited != 0) try w.print(" -> {any}", .{result.term});
        try w.writeByte('\n');
    }

    const result = try runFac(arena, io, dir, fac_path, case.args);
    try w.writeAll("$ fac");
    try writeArgs(w, case.args);
    switch (result.term) {
        .exited => |code| try w.print("\nexit: {d}\n", .{code}),
        .signal, .stopped, .unknown => try w.print("\nexit: crashed ({any})\n", .{result.term}),
    }
    try w.print("--- stdout\n{s}--- stderr\n{s}", .{ result.stdout, result.stderr });

    // Every file the case's directory holds now, in name order.
    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| try names.append(arena, try arena.dupe(u8, entry.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (names.items) |name| {
        try w.print("--- file {s}\n", .{name});
        try writeFileText(w, try dir.readFileAlloc(io, name, arena, .limited(max_output_bytes)));
    }
    return transcript.written();
}

/// fac's streams as a shell hands them over when one file takes several
/// commands' output (`{ echo a; fac version; } > log`) and stdin is a file
/// the shell has read part of. The cases run fac on pipes, which cannot
/// seek, so they never see this. fac writes where the file has got to,
/// never over it from the start, and reads stdin from where it stands.
/// A shell runs it, cmd on Windows and sh elsewhere: Zig's spawn on
/// Windows opens a passed file anew, at offset 0, so it cannot stand in.
/// Returns the number of failures, each written to `out`.
fn checkSharedStreams(arena: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, work: std.Io.Dir, fac_path: []const u8) !usize {
    var dir = try work.createDirPathOpen(io, "shared-streams", .{});
    defer dir.close(io);

    // What each command writes, read through pipes.
    const version = try runFac(arena, io, dir, fac_path, &.{"version"});
    const missing = try runFac(arena, io, dir, fac_path, &.{ "item", "zzz-no-such-item" });

    const windows = @import("builtin").os.tag == .windows;
    // cmd's `set /p` reads one line only when it ends in CRLF.
    try dir.writeFile(io, .{ .sub_path = "in.txt", .data = if (windows) "radius 999\r\nradius 400\r\n" else "radius 999\nradius 400\n" });
    const script = if (windows) try arena.print(
        "@echo off\r\n" ++
            "(echo before& \"{0s}\" version& \"{0s}\" item zzz-no-such-item) > log.txt 2>&1\r\n" ++
            "(set /p first=& \"{0s}\" map) < in.txt > map.txt 2>&1\r\n",
        .{fac_path},
    ) else try arena.print(
        "{{ echo before; '{0s}' version; '{0s}' item zzz-no-such-item; }} > log.txt 2>&1\n" ++
            "{{ read -r first; '{0s}' map; }} < in.txt > map.txt 2>&1\n",
        .{fac_path},
    );
    const script_name = if (windows) "streams.cmd" else "streams.sh";
    try dir.writeFile(io, .{ .sub_path = script_name, .data = script });
    // `.\`: cmd may not look in the current directory for a bare name.
    const shell: []const []const u8 = if (windows) &.{ "cmd.exe", "/d", "/c", ".\\" ++ script_name } else &.{ "sh", script_name };
    // Earlier runs' files would pass for this run's.
    for ([_][]const u8{ "log.txt", "map.txt" }) |name| dir.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const ran = try std.process.run(arena, io, .{
        .argv = shell,
        .cwd = .{ .dir = dir },
        .stdout_limit = .limited(max_output_bytes),
        .stderr_limit = .limited(max_output_bytes),
    });

    var failures: usize = 0;
    const log = readOrEmpty(arena, io, dir, "log.txt");
    const fac_part = try std.mem.concat(arena, u8, &.{ version.stdout, missing.stderr });
    if (!std.mem.startsWith(u8, log, "before") or !std.mem.endsWith(u8, log, fac_part)) {
        try out.print("FAIL shared streams: fac wrote over a log it shares; want 'before', then:\n{s}--- the log:\n{s}--- the shell said:\n{s}{s}---\n", .{ fac_part, log, ran.stdout, ran.stderr });
        failures += 1;
    }
    const map = readOrEmpty(arena, io, dir, "map.txt");
    if (std.mem.indexOf(u8, map, "radius 999") != null or std.mem.indexOf(u8, map, "radius 400 m") == null) {
        try out.print("FAIL shared streams: fac map read stdin from its start, not where the shell left it; it wrote:\n{s}--- the shell said:\n{s}{s}---\n", .{ map, ran.stdout, ran.stderr });
        failures += 1;
    }
    return failures;
}

/// A file the shell should have written, or "" when it did not: the check
/// then fails and says what the shell said.
fn readOrEmpty(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) []const u8 {
    return dir.readFileAlloc(io, name, arena, .limited(max_output_bytes)) catch "";
}

fn runFac(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, fac_path: []const u8, args: []const []const u8) !std.process.RunResult {
    const argv = try arena.alloc([]const u8, args.len + 1);
    argv[0] = fac_path;
    @memcpy(argv[1..], args);
    return std.process.run(arena, io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .stdout_limit = .limited(max_output_bytes),
        .stderr_limit = .limited(max_output_bytes),
    });
}

fn writeArgs(w: *std.Io.Writer, args: []const []const u8) !void {
    for (args) |arg| {
        if (arg.len == 0 or std.mem.findAny(u8, arg, " \"'") != null) {
            try w.print(" '{s}'", .{arg});
        } else {
            try w.print(" {s}", .{arg});
        }
    }
}

/// A file's bytes, ending in a newline even when the file does not, as a
/// diff marks it. A carriage return shows as `\r`, since golden files are
/// kept with LF line ends.
fn writeFileText(w: *std.Io.Writer, data: []const u8) !void {
    for (data) |byte| {
        if (byte == '\r') try w.writeAll("\\r") else try w.writeByte(byte);
    }
    if (data.len > 0 and data[data.len - 1] != '\n') try w.writeAll("\n\\ no newline at end of file\n");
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
