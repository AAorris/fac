//! fac's JSON output. Every command's JSON, failures included, goes through
//! `write`, so one rule holds everywhere: a field `x` that holds an exact
//! `Rational` prints as a number rounded to 6 places (ROADMAP.md Q1.1), and
//! beside it `x_fraction`, the same value exactly as a string, `"10/3"`,
//! `"-3/2"`, or `"20"`, in lowest terms; `null` when `x` is. The sibling is
//! always there, whether or not the decimal is exact, so an agent reads one
//! shape and chains fac's numbers without losing exactness. Fields are only
//! added (Q2.2): the numbers stay numbers. The suffix is `_fraction`, not
//! `_exact`, because `machines_exact` is already a field.

const std = @import("std");
const Writer = std.Io.Writer;
const Rational = @import("../core/rational.zig").Rational;

/// What follows a field's name to name its exact sibling.
pub const fraction_suffix = "_fraction";

/// Writes `value` to `w` as JSON indented by two spaces, with one trailing
/// newline.
pub fn write(w: *Writer, value: anytype) Writer.Error!void {
    var inner: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    const jw: Stringify = .{ .inner = &inner };
    try jw.write(value);
    try w.writeByte('\n');
}

/// Writes `value` to `w` as JSON on one line, with one trailing newline:
/// a JSON line, for output that streams one value at a time.
pub fn writeLine(w: *Writer, value: anytype) Writer.Error!void {
    var inner: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .minified } };
    const jw: Stringify = .{ .inner = &inner };
    try jw.write(value);
    try w.writeByte('\n');
}

/// `std.json.Stringify`, except that it walks structs itself, so that each
/// field goes through `field`. A type's own `jsonStringify` gets this
/// writer, and writes its members with `field` too: there is no
/// `objectField`, and a `Rational` reached any way but as a field fails to
/// compile, so no number can lose its fraction.
pub const Stringify = struct {
    inner: *std.json.Stringify,

    pub const Error = std.json.Stringify.Error;

    pub fn beginObject(s: Stringify) Error!void {
        return s.inner.beginObject();
    }

    pub fn endObject(s: Stringify) Error!void {
        return s.inner.endObject();
    }

    pub fn beginArray(s: Stringify) Error!void {
        return s.inner.beginArray();
    }

    pub fn endArray(s: Stringify) Error!void {
        return s.inner.endArray();
    }

    /// One member of an object: `name` and its value, and for a `Rational`
    /// or `?Rational`, `name_fraction` after it.
    pub fn field(s: Stringify, comptime name: []const u8, value: anytype) Error!void {
        const T = @TypeOf(value);
        try s.inner.objectField(name);
        if (T != Rational and T != ?Rational) return s.write(value);
        try s.inner.write(value);
        try s.inner.objectField(name ++ fraction_suffix);
        const exact: ?Rational = value;
        if (exact) |x| try s.inner.print("\"{f}\"", .{x.exact()}) else try s.inner.write(null);
    }

    pub fn write(s: Stringify, value: anytype) Error!void {
        const T = @TypeOf(value);
        if (T == Rational) @compileError("a Rational in JSON must be a struct field, written with `field`, which adds its fraction");
        switch (@typeInfo(T)) {
            .@"struct" => |info| {
                if (comptime std.meta.hasFn(T, "jsonStringify")) return value.jsonStringify(s);
                if (info.is_tuple) @compileError("fac writes no tuples as JSON: " ++ @typeName(T));
                try s.inner.beginObject();
                inline for (info.field_names, info.field_types) |name, FieldType| {
                    if (FieldType != void) try s.field(name, @field(value, name));
                }
                try s.inner.endObject();
            },
            .optional => if (value) |payload| try s.write(payload) else try s.inner.write(null),
            .pointer => |info| switch (info.size) {
                .one => switch (@typeInfo(info.child)) {
                    .array => |array| try s.write(@as([]const array.child, value)),
                    else => try s.write(value.*),
                },
                .slice => if (info.child == u8) try s.inner.write(value) else {
                    try s.inner.beginArray();
                    for (value) |element| try s.write(element);
                    try s.inner.endArray();
                },
                else => @compileError("fac writes no many-pointers as JSON: " ++ @typeName(T)),
            },
            .array => try s.write(&value),
            .@"union" => if (comptime std.meta.hasFn(T, "jsonStringify"))
                try value.jsonStringify(s)
            else
                @compileError("fac writes no unions as JSON: " ++ @typeName(T)),
            else => try s.inner.write(value),
        }
    }
};

const testing = std.testing;

fn expectJson(expected: []const u8, value: anytype) !void {
    var buffer: [1024]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try write(&w, value);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "a Rational field gets an exact sibling, nested, in slices, and null" {
    const Row = struct { per_minute: Rational, label: []const u8 };
    try expectJson(
        \\{
        \\  "rate": 3.333333,
        \\  "rate_fraction": "10/3",
        \\  "whole": 20,
        \\  "whole_fraction": "20",
        \\  "none": null,
        \\  "none_fraction": null,
        \\  "count": 4,
        \\  "rows": [
        \\    {
        \\      "per_minute": -1.5,
        \\      "per_minute_fraction": "-3/2",
        \\      "label": "a"
        \\    }
        \\  ],
        \\  "row": {
        \\    "per_minute": 0.5,
        \\    "per_minute_fraction": "1/2",
        \\    "label": "b"
        \\  }
        \\}
        \\
    , .{
        .rate = try Rational.init(10, 3),
        .whole = Rational.int(20),
        .none = @as(?Rational, null),
        .count = @as(u32, 4),
        .rows = @as([]const Row, &.{.{ .per_minute = try Rational.init(-3, 2), .label = "a" }}),
        .row = &Row{ .per_minute = try Rational.init(1, 2), .label = "b" },
    });
}

test "a type's own jsonStringify writes its fields with their siblings" {
    const Custom = struct {
        hidden: u8,
        shown: Rational,

        pub fn jsonStringify(c: @This(), jw: anytype) !void {
            try jw.beginObject();
            try jw.field("shown", c.shown);
            try jw.endObject();
        }
    };
    try expectJson(
        \\{
        \\  "shown": 0.666667,
        \\  "shown_fraction": "2/3"
        \\}
        \\
    , Custom{ .hidden = 1, .shown = try Rational.init(2, 3) });
}
