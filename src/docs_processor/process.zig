//! The docs processor's transform: docs.json's bytes in, the dataset fac
//! embeds out (ROADMAP.md step 0). It imports only `std` (Q4.3).
//!
//! For now it is the identity, so the pipeline, its build wiring, and its
//! tests exist before any real transform does. Compaction will decode once
//! here and emit a compact dataset, so fac's startup stops parsing 10 MB of
//! JSON.

const std = @import("std");

/// Largest input the processor reads. docs.json is about 10 MB.
pub const max_input_bytes = 64 * 1024 * 1024;

/// Returns the dataset for `input`, allocated with `gpa` and owned by the
/// caller.
pub fn process(gpa: std.mem.Allocator, input: []const u8) std.mem.Allocator.Error![]u8 {
    return gpa.dupe(u8, input);
}

const testing = std.testing;

test "property: step 1 returns its input unchanged" {
    var prng: std.Random.DefaultPrng = .init(0x0D0C_0001);
    const random = prng.random();
    var buffer: [4096]u8 = undefined;
    for (0..500) |_| {
        const input = buffer[0..random.uintAtMost(usize, buffer.len)];
        random.bytes(input);
        const output = try process(testing.allocator, input);
        defer testing.allocator.free(output);
        try testing.expectEqualSlices(u8, input, output);
    }
}

test "process frees everything it allocates when allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            gpa.free(try process(gpa, "docs"));
        }
    }.run, .{});
}
