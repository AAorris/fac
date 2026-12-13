//! What a factory does with an item's byproducts and surplus, as the
//! player picks it (`fac plan --byproduct`), kept in the state log with
//! a committed plan. Depends on nothing of fac's.

const std = @import("std");
const testing = std.testing;

/// What a factory does with an item's byproducts and surplus, as the
/// player picks it: one or more at once. Recycled byproducts feed the
/// steps that use the item, before its own recipe runs; what is not
/// recycled, or is left over, goes to the first of export, store, and
/// sink that is picked, and overflows to the next.
pub const Handling = packed struct(u4) {
    recycle: bool = true,
    /// Out of the factory by its output side.
    @"export": bool = false,
    /// Into storage, which fills.
    store: bool = false,
    /// Into the AWESOME Sink, after whatever recipe makes it sinkable.
    sink: bool = false,

    /// The words `--byproduct` takes, in this order.
    pub const words = [_][]const u8{ "recycle", "export", "store", "sink" };

    /// `recycle+sink` and the like: the picked words joined by `+`, in
    /// `words` order. Null when a word is unknown, repeated, or none.
    pub fn parse(spec: []const u8) ?Handling {
        var h: Handling = .{ .recycle = false };
        var any = false;
        var parts = std.mem.splitScalar(u8, spec, '+');
        while (parts.next()) |raw| {
            const word = std.mem.trim(u8, raw, " ");
            const bit: u2 = for (words, 0..) |w, i| {
                if (std.ascii.eqlIgnoreCase(w, word)) break @intCast(i);
            } else return null;
            const mask = @as(u4, 1) << bit;
            const bits: u4 = @bitCast(h);
            if (bits & mask != 0) return null;
            h = @bitCast(bits | mask);
            any = true;
        }
        return if (any) h else null;
    }

    /// The picked words joined by `+`, in `words` order.
    pub fn text(h: Handling, buffer: *[32]u8) []const u8 {
        var len: usize = 0;
        const bits: u4 = @bitCast(h);
        for (words, 0..) |w, i| {
            if (bits & (@as(u4, 1) << @intCast(i)) == 0) continue;
            if (len > 0) {
                buffer[len] = '+';
                len += 1;
            }
            @memcpy(buffer[len..][0..w.len], w);
            len += w.len;
        }
        return buffer[0..len];
    }

    /// Where what is not recycled goes first, if anywhere.
    pub fn destination(h: Handling) ?Destination {
        if (h.@"export") return .@"export";
        if (h.store) return .store;
        if (h.sink) return .sink;
        return null;
    }

    /// Where it overflows to after `first`, if anywhere.
    pub fn after(h: Handling, first: Destination) ?Destination {
        return switch (first) {
            .@"export" => if (h.store) .store else if (h.sink) .sink else null,
            .store => if (h.sink) .sink else null,
            .sink => null,
        };
    }
};

pub const Destination = enum { @"export", store, sink };

test "handling reads and writes as words joined by +, and says where things go" {
    var buffer: [32]u8 = undefined;
    const h = Handling.parse("Sink+recycle+store").?;
    try testing.expectEqual(Handling{ .recycle = true, .store = true, .sink = true }, h);
    try testing.expectEqualStrings("recycle+store+sink", h.text(&buffer));
    try testing.expectEqual(Destination.store, h.destination().?);
    try testing.expectEqual(Destination.sink, h.after(.store).?);
    try testing.expectEqual(@as(?Destination, null), Handling.parse("recycle").?.destination());
    for ([_][]const u8{ "", "recycle+recycle", "burn", "export+", "+" }) |bad| try testing.expectEqual(@as(?Handling, null), Handling.parse(bad));
    try testing.expectEqualStrings("recycle", (Handling{}).text(&buffer));
}
