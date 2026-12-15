//! The composition root: wires the process's arguments, streams, and the
//! compiled-in dataset into the CLI. No feature logic lives here (ROADMAP.md
//! Q4.2).

const std = @import("std");
const fac = @import("fac");
const dataset = @import("dataset").dataset;
const console = @import("console/console.zig");

pub fn main(init: std.process.Init) !u8 {
    // A Windows console shows fac's UTF-8 garbled unless set to UTF-8.
    console.useUtf8();
    defer console.restore();
    const arena = init.arena.allocator();
    // Streaming, not positional: a positional writer starts at offset 0
    // and writes over what a shell put before fac in a shared file, as
    // `{ echo a; fac version; } > log` does; and a positional reader reads
    // stdin from its start, not where the shell left it. The e2e runner's
    // shared stream check holds this.
    var stdout_buffer: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &stdout_buffer);
    var stderr_buffer: [4 * 1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &stderr_buffer);

    // `fac map` and `fac design` read lines from stdin.
    var stdin_buffer: [4 * 1024]u8 = undefined;
    const stdin_file = std.Io.File.stdin();
    var stdin = stdin_file.readerStreaming(init.io, &stdin_buffer);

    const args = try init.minimal.args.toSlice(arena);
    const code = fac.cli.run(.{
        .arena = arena,
        .stdout = &stdout.interface,
        .stderr = &stderr.interface,
        .data = &dataset,
        .io = init.io,
        .dir = std.Io.Dir.cwd(),
        .stdin = &stdin.interface,
        .interactive = stdin_file.isTty(init.io) catch false,
        .gpa = init.gpa,
    }, args[1..]) catch |err| switch (err) {
        // stdout closed early, such as by `fac items | head`: stop quietly.
        error.WriteFailed => return fac.cli.exit_failed,
        else => {
            stderr.interface.print("fac: internal error: {t}\n", .{err}) catch {}; // stderr is the last resort
            stderr.interface.flush() catch {};
            return fac.cli.exit_failed;
        },
    };
    stdout.interface.flush() catch return fac.cli.exit_failed;
    stderr.interface.flush() catch {}; // Nothing is left to report to.
    return code;
}
