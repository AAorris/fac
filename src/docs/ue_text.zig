//! Parser for Unreal Engine's text export of property values, the format
//! docs.json writes inside its JSON strings, such as
//! `((ItemClass="/Script/Engine.BlueprintGeneratedClass'/Game/.../Desc_IronIngot.Desc_IronIngot_C'",Amount=3))`.
//!
//! Grammar:
//!   value  = tuple | quoted | bare
//!   tuple  = "(" [ entry { "," entry } ] ")"
//!   entry  = bare "=" value | value
//!   quoted = '"' { any byte but an unescaped '"' } '"'
//!   bare   = { any byte but ( ) , = " }

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Node = union(enum) {
    tuple: []const Entry,
    /// A quoted string without its quotes, or a bare token, as written.
    /// Escapes are kept as they appear in the source.
    text: []const u8,

    pub fn eql(a: Node, b: Node) bool {
        return switch (a) {
            .text => |text| b == .text and std.mem.eql(u8, text, b.text),
            .tuple => |entries| {
                if (b != .tuple or b.tuple.len != entries.len) return false;
                for (entries, b.tuple) |x, y| {
                    if ((x.key == null) != (y.key == null)) return false;
                    if (x.key) |key| if (!std.mem.eql(u8, key, y.key.?)) return false;
                    if (!x.value.eql(y.value)) return false;
                }
                return true;
            },
        };
    }

    /// Writes the node so that `parse` reads it back as an equal node.
    pub fn format(node: Node, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (node) {
            .text => |text| if (needsQuotes(text)) {
                try writer.print("\"{s}\"", .{text});
            } else {
                try writer.writeAll(text);
            },
            .tuple => |entries| {
                try writer.writeByte('(');
                for (entries, 0..) |entry, index| {
                    if (index > 0) try writer.writeByte(',');
                    if (entry.key) |key| try writer.print("{s}=", .{key});
                    try entry.value.format(writer);
                }
                try writer.writeByte(')');
            },
        }
    }
};

pub const Entry = struct {
    key: ?[]const u8,
    value: Node,
};

pub const ParseError = error{
    UnexpectedEnd,
    UnexpectedCharacter,
    TooDeep,
    TrailingCharacters,
} || Allocator.Error;

/// Deepest tuple nesting accepted. docs.json nests at most 5 deep.
pub const max_depth = 32;

/// Parses one value that spans all of `source`. Text in the result borrows
/// `source`; tuples are allocated with `arena` and freed with it.
pub fn parse(arena: Allocator, source: []const u8) ParseError!Node {
    var parser: Parser = .{ .arena = arena, .source = source };
    const node = try parser.value(0);
    if (parser.pos != source.len) return error.TrailingCharacters;
    return node;
}

/// The class name at the end of an object path, such as `Desc_IronIngot_C`
/// from `/Script/Engine.BlueprintGeneratedClass'/Game/.../Desc_IronIngot.Desc_IronIngot_C'`
/// or `FGBuildableAutomatedWorkBench` from `/Script/FactoryGame.FGBuildableAutomatedWorkBench`.
pub fn className(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "'\"");
    const start = if (std.mem.findScalarLast(u8, trimmed, '.')) |dot| dot + 1 else 0;
    return trimmed[start..];
}

fn isDelimiter(char: u8) bool {
    return switch (char) {
        '(', ')', ',', '=', '"' => true,
        else => false,
    };
}

/// Empty text is quoted because `(...)` holding one empty bare entry would
/// print as `()`, which reads back as an empty tuple.
fn needsQuotes(text: []const u8) bool {
    if (text.len == 0) return true;
    for (text) |char| if (isDelimiter(char)) return true;
    return false;
}

const Parser = struct {
    arena: Allocator,
    source: []const u8,
    pos: usize = 0,

    fn peek(p: *const Parser) ?u8 {
        return if (p.pos < p.source.len) p.source[p.pos] else null;
    }

    fn value(p: *Parser, depth: usize) ParseError!Node {
        return switch (p.peek() orelse return .{ .text = "" }) {
            '(' => p.tuple(depth + 1),
            '"' => .{ .text = try p.quoted() },
            else => .{ .text = try p.bare() },
        };
    }

    fn tuple(p: *Parser, depth: usize) ParseError!Node {
        if (depth > max_depth) return error.TooDeep;
        p.pos += 1; // '('
        var entries: std.ArrayList(Entry) = .empty;
        if (p.peek() == ')') {
            p.pos += 1;
            return .{ .tuple = &.{} };
        }
        while (true) {
            try entries.append(p.arena, try p.entry(depth));
            const next = p.peek() orelse return error.UnexpectedEnd;
            p.pos += 1;
            switch (next) {
                ',' => continue,
                ')' => break,
                else => return error.UnexpectedCharacter,
            }
        }
        return .{ .tuple = try entries.toOwnedSlice(p.arena) };
    }

    fn entry(p: *Parser, depth: usize) ParseError!Entry {
        const next = p.peek() orelse return error.UnexpectedEnd;
        if (next == '(' or next == '"') return .{ .key = null, .value = try p.value(depth) };
        const token = try p.bare();
        if (p.peek() != '=') return .{ .key = null, .value = .{ .text = token } };
        p.pos += 1;
        return .{ .key = token, .value = try p.value(depth) };
    }

    fn quoted(p: *Parser) ParseError![]const u8 {
        p.pos += 1; // '"'
        const start = p.pos;
        while (p.pos < p.source.len) : (p.pos += 1) {
            switch (p.source[p.pos]) {
                '\\' => p.pos += 1,
                '"' => {
                    const text = p.source[start..p.pos];
                    p.pos += 1;
                    return text;
                },
                else => {},
            }
        }
        return error.UnexpectedEnd;
    }

    /// A bare token is followed by a delimiter or the end. Reaching `(` or a
    /// quote mid-token means the source is not this format.
    fn bare(p: *Parser) ParseError![]const u8 {
        const start = p.pos;
        while (p.pos < p.source.len and !isDelimiter(p.source[p.pos])) p.pos += 1;
        if (p.peek()) |next| if (next == '(' or next == '"') return error.UnexpectedCharacter;
        return p.source[start..p.pos];
    }
};

const testing = std.testing;

test "parses a docs.json ingredient list" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source =
        \\((ItemClass="/Script/Engine.BlueprintGeneratedClass'/Game/FactoryGame/Resource/Parts/Fuel/Desc_LiquidFuel.Desc_LiquidFuel_C'",Amount=6000),(ItemClass="/Script/Engine.BlueprintGeneratedClass'/Game/FactoryGame/Resource/Parts/CompactedCoal/Desc_CompactedCoal.Desc_CompactedCoal_C'",Amount=4))
    ;
    const node = try parse(arena.allocator(), source);
    try testing.expectEqual(@as(usize, 2), node.tuple.len);
    const first = node.tuple[0].value.tuple;
    try testing.expectEqualStrings("ItemClass", first[0].key.?);
    try testing.expectEqualStrings("Desc_LiquidFuel_C", className(first[0].value.text));
    try testing.expectEqualStrings("Amount", first[1].key.?);
    try testing.expectEqualStrings("6000", first[1].value.text);
}

test "parses unnamed lists, empty values, and nested keys" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const produced_in = try parse(a, "(\"/Game/A/Build_Smelter.Build_SmelterMk1_C\",\"/Script/FactoryGame.FGBuildGun\")");
    try testing.expectEqualStrings("Build_SmelterMk1_C", className(produced_in.tuple[0].value.text));
    try testing.expectEqualStrings("FGBuildGun", className(produced_in.tuple[1].value.text));
    try testing.expect((try parse(a, "")).eql(.{ .text = "" }));
    try testing.expectEqual(@as(usize, 0), (try parse(a, "()")).tuple.len);
    const tags = try parse(a, "(GameplayTags=((TagName=\"Recipe.Part\")))");
    try testing.expectEqualStrings("Recipe.Part", tags.tuple[0].value.tuple[0].value.tuple[0].value.text);
    try testing.expectEqualStrings("Texture2D /Game/X.X", (try parse(a, "Texture2D /Game/X.X")).text);
}

test "rejects malformed input with a specific error" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.UnexpectedEnd, parse(a, "("));
    try testing.expectError(error.UnexpectedEnd, parse(a, "(a=1"));
    try testing.expectError(error.UnexpectedEnd, parse(a, "\"open"));
    try testing.expectError(error.TrailingCharacters, parse(a, "(a)b"));
    try testing.expectError(error.TrailingCharacters, parse(a, "a,b"));
    try testing.expectError(error.UnexpectedCharacter, parse(a, "(a\"b\")"));
    try testing.expectError(error.UnexpectedCharacter, parse(a, "(\"a\"b)"));
    var deep: [2 * (max_depth + 1)]u8 = undefined;
    @memset(deep[0 .. max_depth + 1], '(');
    @memset(deep[max_depth + 1 ..], ')');
    try testing.expectError(error.TooDeep, parse(a, &deep));
    try testing.expect((try parse(a, deep[1 .. deep.len - 1])) == .tuple);
}

test "className strips the path and quotes" {
    try testing.expectEqualStrings("Desc_Coal_C", className("/Game/X/Desc_Coal.Desc_Coal_C"));
    try testing.expectEqualStrings("Desc_Coal_C", className("Class'/Game/X/Desc_Coal.Desc_Coal_C'\""));
    try testing.expectEqualStrings("NoDots", className("NoDots"));
    try testing.expectEqualStrings("", className(""));
}

fn randomText(random: std.Random, arena: Allocator) Allocator.Error![]const u8 {
    // No quote or backslash: quoted text keeps escapes raw, so a generated
    // escape would not stand for itself.
    const alphabet = "abcXYZ019_./' (),=";
    const text = try arena.alloc(u8, random.uintAtMost(usize, 8));
    for (text) |*char| char.* = alphabet[random.uintLessThan(usize, alphabet.len)];
    return text;
}

fn randomNode(random: std.Random, arena: Allocator, depth: usize) Allocator.Error!Node {
    if (depth >= 4 or random.boolean()) return .{ .text = try randomText(random, arena) };
    const entries = try arena.alloc(Entry, random.uintAtMost(usize, 4));
    for (entries) |*entry| {
        const keyed = random.boolean();
        entry.* = .{
            .key = if (keyed) try arena.print("k{d}", .{random.uintAtMost(u8, 9)}) else null,
            .value = try randomNode(random, arena, depth + 1),
        };
    }
    return .{ .tuple = entries };
}

test "property: format then parse returns an equal tree" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x0E_7E47);
    const random = prng.random();
    for (0..3000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const tree = try randomNode(random, a, 0);
        var out: std.Io.Writer.Allocating = .init(a);
        try tree.format(&out.writer);
        const reparsed = try parse(a, out.written());
        if (!tree.eql(reparsed)) {
            std.debug.print("round trip changed: {s}\n", .{out.written()});
            return error.TestUnexpectedResult;
        }
    }
}

test "property: random bytes never crash, and what parses reprints stably" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0xF422_0001);
    const random = prng.random();
    const alphabet = "()=,\"\\ab1'. ";
    var buffer: [64]u8 = undefined;
    for (0..50000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const len = random.uintAtMost(usize, buffer.len);
        // Mix structural characters with fully random bytes.
        for (buffer[0..len]) |*char| char.* = if (random.uintLessThan(u8, 4) == 0)
            random.int(u8)
        else
            alphabet[random.uintLessThan(usize, alphabet.len)];
        const node = parse(a, buffer[0..len]) catch |err| switch (err) {
            error.UnexpectedEnd, error.UnexpectedCharacter, error.TooDeep, error.TrailingCharacters => continue,
            error.OutOfMemory => return err,
        };
        var out: std.Io.Writer.Allocating = .init(a);
        try node.format(&out.writer);
        try testing.expect(node.eql(try parse(a, out.written())));
    }
}
