//! Checks the build's pipeline on the real file: the dataset fac embeds is
//! exactly what the docs processor makes of bootstrap/docs.json.

const std = @import("std");
const process = @import("process.zig");

test "the embedded dataset is the processor's output for docs.json" {
    const input = @embedFile("input");
    const output = @embedFile("output");
    const expected = try process.process(std.testing.allocator, input);
    defer std.testing.allocator.free(expected);
    try std.testing.expect(std.mem.eql(u8, expected, output));
}
