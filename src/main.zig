//! The composition root: wires the process's arguments, streams, and the
//! embedded dataset into the CLI. No feature logic lives here (ROADMAP.md Q4.2).

const std = @import("std");
const fac = @import("fac");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    var stdout_buffer: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    var stderr_buffer: [4 * 1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &stderr_buffer);

    const args = try init.minimal.args.toSlice(arena);
    const code = fac.cli.run(.{
        .arena = arena,
        .stdout = &stdout.interface,
        .stderr = &stderr.interface,
        .dataset = fac.dataset,
        .map_dataset = fac.map_dataset,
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
