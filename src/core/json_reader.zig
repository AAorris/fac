//! A streaming reader over a complete JSON document, for decoders that read
//! a few fields out of a large file and skip the rest without allocating it.
//! Every decoder of outside JSON in fac uses it.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const JsonReader = struct {
    scanner: std.json.Scanner,
    /// Holds strings that needed unescaping, and the scanner's nesting stack.
    arena: Allocator,

    pub const Error = error{
        /// Not valid JSON.
        InvalidJson,
        /// Valid JSON that is not shaped as the decoder expects.
        UnexpectedShape,
    } || Allocator.Error;

    /// Reads `text`, which must outlive every string the reader returns:
    /// strings without escapes borrow it.
    pub fn init(arena: Allocator, text: []const u8) JsonReader {
        return .{ .scanner = .initCompleteInput(arena, text), .arena = arena };
    }

    pub fn token(r: *JsonReader) Error!std.json.Token {
        return r.scanner.nextAlloc(r.arena, .alloc_if_needed) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidJson,
        };
    }

    pub fn peek(r: *JsonReader) Error!std.json.TokenType {
        return r.scanner.peekNextTokenType() catch error.InvalidJson;
    }

    pub fn expect(r: *JsonReader, comptime tag: std.meta.Tag(std.json.Token)) Error!void {
        const next = try r.token();
        if (next != tag) return error.UnexpectedShape;
    }

    pub fn string(r: *JsonReader) Error![]const u8 {
        return switch (try r.token()) {
            .string => |s| s,
            .allocated_string => |s| s,
            else => error.UnexpectedShape,
        };
    }

    /// The next key of the current object, or null at its end.
    pub fn objectKey(r: *JsonReader) Error!?[]const u8 {
        return switch (try r.token()) {
            .object_end => null,
            .string => |s| s,
            .allocated_string => |s| s,
            else => error.UnexpectedShape,
        };
    }

    /// Inside an array of objects: true when the next object has begun,
    /// false at the end of the array.
    pub fn nextObject(r: *JsonReader) Error!bool {
        return switch (try r.token()) {
            .object_begin => true,
            .array_end => false,
            else => error.UnexpectedShape,
        };
    }

    /// Skips the next value, however deep.
    pub fn skip(r: *JsonReader) Error!void {
        r.scanner.skipValue() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
    }
};

const testing = std.testing;

test "reads keys and strings, skips the rest, and reports shape errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var r: JsonReader = .init(arena.allocator(), "[{\"a\":\"x\\ty\",\"skip\":{\"deep\":[1,2,{}]},\"b\":\"z\"},{}]");
    try r.expect(.array_begin);
    try testing.expect(try r.nextObject());
    try testing.expectEqualStrings("a", (try r.objectKey()).?);
    try testing.expectEqualStrings("x\ty", try r.string());
    try testing.expectEqualStrings("skip", (try r.objectKey()).?);
    try testing.expectEqual(std.json.TokenType.object_begin, try r.peek());
    try r.skip();
    try testing.expectEqualStrings("b", (try r.objectKey()).?);
    try testing.expectEqualStrings("z", try r.string());
    try testing.expectEqual(@as(?[]const u8, null), try r.objectKey());
    try testing.expect(try r.nextObject());
    try testing.expectEqual(@as(?[]const u8, null), try r.objectKey());
    try testing.expect(!try r.nextObject());
    try r.expect(.end_of_document);

    var wrong: JsonReader = .init(arena.allocator(), "[1]");
    try wrong.expect(.array_begin);
    try testing.expectError(error.UnexpectedShape, wrong.nextObject());
    var broken: JsonReader = .init(arena.allocator(), "[{\"a\":");
    try broken.expect(.array_begin);
    try testing.expect(try broken.nextObject());
    _ = try broken.objectKey();
    try testing.expectError(error.InvalidJson, broken.string());
}
