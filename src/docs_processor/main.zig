//! `fac-docs <input> <output>`: runs the docs processor on a docs.json file.
//! The build runs it on bootstrap/docs.json to make the dataset fac embeds.
//! Exit codes: 0 done, 1 an I/O error, 2 a usage error.

const std = @import("std");
const process = @import("process.zig");

const usage = "usage: fac-docs <input docs.json> <output dataset>\n";

pub fn main(init: std.process.Init) !u8 {
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    defer stderr.interface.flush() catch {}; // Nothing useful is left to do if stderr is gone.

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) {
        try stderr.interface.writeAll(usage);
        return 2;
    }
    const input_path = args[1];
    const output_path = args[2];

    const cwd = std.Io.Dir.cwd();
    const input = cwd.readFileAlloc(init.io, input_path, init.gpa, .limited(process.max_input_bytes)) catch |err| {
        try stderr.interface.print("fac-docs: cannot read {s}: {t}\n", .{ input_path, err });
        return 1;
    };
    defer init.gpa.free(input);
    const output = try process.process(init.gpa, input);
    defer init.gpa.free(output);
    cwd.writeFile(init.io, .{ .sub_path = output_path, .data = output }) catch |err| {
        try stderr.interface.print("fac-docs: cannot write {s}: {t}\n", .{ output_path, err });
        return 1;
    };
    return 0;
}

test {
    _ = process;
}
