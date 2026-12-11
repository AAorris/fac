//! Exact rational numbers. Every amount, rate, duration, and power figure in
//! fac is one, so a production chain that should balance balances exactly
//! (ROADMAP.md Q1.1).

const std = @import("std");

pub const Rational = struct {
    /// Always in lowest terms with `den > 0`. Zero is `0/1`, so two equal
    /// values always have equal fields.
    num: i64,
    den: i64,

    pub const Error = error{ Overflow, DivisionByZero };
    pub const ParseError = Error || error{InvalidDecimal};

    pub const zero: Rational = .{ .num = 0, .den = 1 };
    pub const one: Rational = .{ .num = 1, .den = 1 };

    /// Digits after the point that `format` prints. Past this a value is
    /// rounded half away from zero.
    pub const max_fraction_digits = 6;
    const fraction_scale: i128 = 1_000_000;

    /// Decimal digits `parseDecimal` accepts. 10^36 stays inside i128.
    const max_decimal_digits = 36;

    pub fn int(n: i64) Rational {
        return .{ .num = n, .den = 1 };
    }

    pub fn init(num: i64, den: i64) Error!Rational {
        return reduce(num, den);
    }

    pub fn add(a: Rational, b: Rational) Error!Rational {
        return reduce(@as(i128, a.num) * b.den + @as(i128, b.num) * a.den, @as(i128, a.den) * b.den);
    }

    pub fn sub(a: Rational, b: Rational) Error!Rational {
        return reduce(@as(i128, a.num) * b.den - @as(i128, b.num) * a.den, @as(i128, a.den) * b.den);
    }

    pub fn mul(a: Rational, b: Rational) Error!Rational {
        return reduce(@as(i128, a.num) * b.num, @as(i128, a.den) * b.den);
    }

    pub fn div(a: Rational, b: Rational) Error!Rational {
        return reduce(@as(i128, a.num) * b.den, @as(i128, a.den) * b.num);
    }

    pub fn neg(a: Rational) Error!Rational {
        return reduce(-@as(i128, a.num), a.den);
    }

    pub fn order(a: Rational, b: Rational) std.math.Order {
        return std.math.order(@as(i128, a.num) * b.den, @as(i128, b.num) * a.den);
    }

    pub fn eql(a: Rational, b: Rational) bool {
        return a.num == b.num and a.den == b.den;
    }

    pub fn isZero(a: Rational) bool {
        return a.num == 0;
    }

    pub fn isPositive(a: Rational) bool {
        return a.num > 0;
    }

    /// Parses `[+-]digits[.digits]` exactly, such as the `"6.000000"` and
    /// `"1.321929"` that docs.json writes.
    pub fn parseDecimal(text: []const u8) ParseError!Rational {
        var index: usize = 0;
        var negative = false;
        if (text.len > 0 and (text[0] == '-' or text[0] == '+')) {
            negative = text[0] == '-';
            index = 1;
        }
        var num: i128 = 0;
        var den: i128 = 1;
        var digits: usize = 0;
        var seen_point = false;
        while (index < text.len) : (index += 1) {
            const char = text[index];
            if (char == '.') {
                if (seen_point) return error.InvalidDecimal;
                seen_point = true;
                continue;
            }
            if (char < '0' or char > '9') return error.InvalidDecimal;
            digits += 1;
            if (digits > max_decimal_digits) return error.Overflow;
            num = num * 10 + (char - '0');
            if (seen_point) den *= 10;
        }
        if (digits == 0) return error.InvalidDecimal;
        return reduce(if (negative) -num else num, den);
    }

    /// Prints the value as a decimal with at most `max_fraction_digits`
    /// digits after the point and no trailing zeros: `20`, `22.5`,
    /// `0.333333`. Exact when the decimal terminates within that many digits.
    pub fn format(self: Rational, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const magnitude: i128 = @abs(self.num); // a u64, at most 2^63
        const den: i128 = self.den;
        // Round half away from zero: floor((2 * m * scale + den) / (2 * den)).
        // |num| <= 2^63, so the product stays below 2^85.
        const scaled = @divTrunc(2 * magnitude * fraction_scale + den, 2 * den);
        if (self.num < 0 and scaled != 0) try writer.writeByte('-');
        try writer.print("{d}", .{@divTrunc(scaled, fraction_scale)});
        var fraction = @rem(scaled, fraction_scale);
        if (fraction == 0) return;
        var digits: [max_fraction_digits]u8 = undefined;
        var index: usize = max_fraction_digits;
        while (index > 0) {
            index -= 1;
            digits[index] = '0' + @as(u8, @intCast(@rem(fraction, 10)));
            fraction = @divTrunc(fraction, 10);
        }
        var len: usize = max_fraction_digits;
        while (digits[len - 1] == '0') len -= 1;
        try writer.writeByte('.');
        try writer.writeAll(digits[0..len]);
    }

    /// The nearest integer, halves rounded away from zero. Always fits: the
    /// magnitude cannot exceed |num|.
    pub fn round(self: Rational) i64 {
        const num: i128 = self.num;
        const twice = 2 * num + (if (num < 0) -@as(i128, self.den) else self.den);
        return @intCast(@divTrunc(twice, 2 * @as(i128, self.den)));
    }

    /// The least integer not below the value. Always fits: it is at most
    /// |num| in magnitude, or 1 for a value in (0, 1).
    pub fn ceil(self: Rational) i64 {
        return @intCast(-@divFloor(-@as(i128, self.num), self.den));
    }

    /// Writes the value as a JSON number, the same digits `format` prints.
    pub fn jsonStringify(self: Rational, jw: anytype) !void {
        try jw.print("{f}", .{self});
    }

    /// The value exactly, for `{f}`: `10/3`, `-3/2`, or `20` when whole,
    /// always in lowest terms. `parseExact` reads it back.
    pub fn exact(self: Rational) Exact {
        return .{ .value = self };
    }

    pub const Exact = struct {
        value: Rational,

        pub fn format(f: Exact, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.print("{d}", .{f.value.num});
            if (f.value.den != 1) try writer.print("/{d}", .{f.value.den});
        }
    };

    /// Parses `[-]digits[/digits]`, as `exact` prints it, exactly, and
    /// reduces it. Overflow when the value does not fit.
    pub fn parseExact(text: []const u8) ParseError!Rational {
        const slash = std.mem.findScalar(u8, text, '/');
        const top = text[0 .. slash orelse text.len];
        const negative = top.len > 0 and top[0] == '-';
        const num = try parseDigits(top[@intFromBool(negative)..]);
        const den = if (slash) |at| try parseDigits(text[at + 1 ..]) else 1;
        return reduce(if (negative) -num else num, den);
    }

    /// Unsigned decimal digits, at most 2^64 - 1, so a negated
    /// `minInt(i64)` reads back.
    fn parseDigits(text: []const u8) ParseError!i128 {
        if (text.len == 0) return error.InvalidDecimal;
        var value: u64 = 0;
        for (text) |char| {
            if (char < '0' or char > '9') return error.InvalidDecimal;
            value = try std.math.add(u64, try std.math.mul(u64, value, 10), char - '0');
        }
        return value;
    }

    fn reduce(num: i128, den: i128) Error!Rational {
        if (den == 0) return error.DivisionByZero;
        // Callers pass sums of two products of i64 values, each below 2^126
        // in magnitude, so negating cannot overflow i128.
        var n = num;
        var d = den;
        if (d < 0) {
            n = -n;
            d = -d;
        }
        // Most values fit in 64 bits, where the gcd and the divisions are
        // several times faster than in 128, and planning does many.
        const magnitude = @abs(n);
        if (magnitude <= std.math.maxInt(u64) and d <= std.math.maxInt(u64)) {
            const m: u64 = @intCast(magnitude);
            const e: u64 = @intCast(d);
            const divisor = std.math.gcd(m, e); // e > 0, so divisor >= 1
            const reduced: i128 = m / divisor;
            return .{
                .num = std.math.cast(i64, if (n < 0) -reduced else reduced) orelse return error.Overflow,
                .den = std.math.cast(i64, e / divisor) orelse return error.Overflow,
            };
        }
        return reduceWide(n, d);
    }

    /// `reduce` in 128 bits, for a positive `den`.
    fn reduceWide(num: i128, den: i128) Error!Rational {
        const divisor: i128 = @intCast(gcd(@abs(num), @abs(den)));
        return .{
            .num = std.math.cast(i64, @divExact(num, divisor)) orelse return error.Overflow,
            .den = std.math.cast(i64, @divExact(den, divisor)) orelse return error.Overflow,
        };
    }

    /// `b` is never zero here, so the result is at least 1.
    fn gcd(a: u128, b: u128) u128 {
        var x = a;
        var y = b;
        while (y != 0) {
            const t = x % y;
            x = y;
            y = t;
        }
        return x;
    }
};

const testing = std.testing;

fn expectFormat(expected: []const u8, value: Rational) !void {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(expected, try std.mem.print(&buffer, "{f}", .{value}));
}

test "init reduces to lowest terms with a positive denominator" {
    try testing.expectEqual(Rational{ .num = 3, .den = 2 }, try Rational.init(6, 4));
    try testing.expectEqual(Rational{ .num = -3, .den = 2 }, try Rational.init(6, -4));
    try testing.expectEqual(Rational{ .num = 3, .den = 2 }, try Rational.init(-6, -4));
    try testing.expectEqual(Rational.zero, try Rational.init(0, -7));
    try testing.expectError(error.DivisionByZero, Rational.init(1, 0));
}

test "arithmetic on recipe rates" {
    // Iron Plate: 3 ingots per 6 s cycle is 30 per minute.
    const per_minute = try (try Rational.int(3).mul(Rational.int(60))).div(Rational.int(6));
    try testing.expectEqual(Rational.int(30), per_minute);
    // A 2.4 s cycle: 1 item per cycle is 25 per minute.
    const cycle = try Rational.parseDecimal("2.400000");
    try testing.expectEqual(Rational.int(25), try Rational.int(60).div(cycle));
    try testing.expectError(error.DivisionByZero, Rational.one.div(Rational.zero));
}

test "overflow is an error, not a wrap" {
    const max = Rational.int(std.math.maxInt(i64));
    try testing.expectError(error.Overflow, max.add(Rational.one));
    try testing.expectError(error.Overflow, max.mul(Rational.int(2)));
    try testing.expectError(error.Overflow, Rational.int(std.math.minInt(i64)).neg());
    try testing.expectEqual(Rational.int(std.math.minInt(i64)), try Rational.int(std.math.minInt(i64)).add(Rational.zero));
}

test "parseDecimal accepts docs.json numbers and rejects the rest" {
    try testing.expectEqual(Rational.int(6), try Rational.parseDecimal("6.000000"));
    try testing.expectEqual(try Rational.init(1321929, 1000000), try Rational.parseDecimal("1.321929"));
    try testing.expectEqual(try Rational.init(-1, 4), try Rational.parseDecimal("-0.25"));
    try testing.expectEqual(Rational.int(7), try Rational.parseDecimal("+7"));
    try testing.expectEqual(try Rational.init(1, 2), try Rational.parseDecimal(".5"));
    for ([_][]const u8{ "", "-", ".", "1.2.3", "1e3", " 1", "1 ", "0x10", "--1" }) |bad| {
        try testing.expectError(error.InvalidDecimal, Rational.parseDecimal(bad));
    }
    try testing.expectError(error.Overflow, Rational.parseDecimal("10000000000000000000000000000000000000000"));
}

test "format prints short exact decimals and rounds the rest" {
    try expectFormat("20", Rational.int(20));
    try expectFormat("0", Rational.zero);
    try expectFormat("22.5", try Rational.init(45, 2));
    try expectFormat("-0.125", try Rational.init(-1, 8));
    try expectFormat("0.333333", try Rational.init(1, 3));
    try expectFormat("0.666667", try Rational.init(2, 3));
    try expectFormat("1", try Rational.init(9999999, 10000000));
    try expectFormat("0", try Rational.init(-1, 10000000));
    try expectFormat("-9223372036854775808", Rational.int(std.math.minInt(i64)));
}

test "round takes the nearest integer, halves away from zero" {
    const cases = [_]struct { Rational, i64 }{
        .{ try Rational.init(5, 2), 3 },
        .{ try Rational.init(-5, 2), -3 },
        .{ try Rational.init(7, 3), 2 },
        .{ try Rational.init(-7, 3), -2 },
        .{ try Rational.init(-1, 3), 0 },
        .{ try Rational.parseDecimal("-62536.7734375"), -62537 },
        .{ Rational.int(std.math.maxInt(i64)), std.math.maxInt(i64) },
        .{ Rational.int(std.math.minInt(i64)), std.math.minInt(i64) },
    };
    for (cases) |case| try testing.expectEqual(case[1], case[0].round());
}

test "ceil takes the least integer not below the value" {
    const cases = [_]struct { Rational, i64 }{
        .{ try Rational.init(12, 5), 3 },
        .{ Rational.int(3), 3 },
        .{ try Rational.init(1, 1000), 1 },
        .{ Rational.zero, 0 },
        .{ try Rational.init(-12, 5), -2 },
        .{ Rational.int(std.math.maxInt(i64)), std.math.maxInt(i64) },
        .{ Rational.int(std.math.minInt(i64)), std.math.minInt(i64) },
        .{ try Rational.init(std.math.maxInt(i64), 2), @divFloor(std.math.maxInt(i64), 2) + 1 },
    };
    for (cases) |case| try testing.expectEqual(case[1], case[0].ceil());
}

test "property: ceil is the least integer at or above the value" {
    var prng: std.Random.DefaultPrng = .init(0xCE_11);
    const random = prng.random();
    for (0..5000) |_| {
        const value = randomRational(random, 1 << 30);
        const c = Rational.int(value.ceil());
        try testing.expect(c.order(value) != .lt);
        try testing.expect((try c.sub(Rational.one)).order(value) == .lt);
    }
}

test "property: round is within half of the value" {
    var prng: std.Random.DefaultPrng = .init(0x20_0D);
    const random = prng.random();
    for (0..5000) |_| {
        const value = randomRational(random, 1 << 30);
        const error_ = try (try Rational.int(value.round()).sub(value)).mul(Rational.int(2));
        try testing.expect(error_.order(Rational.one) != .gt and error_.order(Rational.int(-1)) != .lt);
    }
}

/// A random value with numerator and denominator below `bound`, so the laws
/// below never overflow: three-term expressions stay under 2^63.
fn randomRational(random: std.Random, bound: i64) Rational {
    const num = random.intRangeAtMost(i64, -bound, bound);
    const den = random.intRangeAtMost(i64, 1, bound);
    return Rational.init(num, den) catch unreachable; // den >= 1 and both fit.
}

test "property: field laws hold exactly" {
    var prng: std.Random.DefaultPrng = .init(0x5A71_5FAC);
    const random = prng.random();
    for (0..5000) |_| {
        const a = randomRational(random, 1 << 12);
        const b = randomRational(random, 1 << 12);
        const c = randomRational(random, 1 << 12);
        try testing.expect((try a.add(b)).eql(try b.add(a)));
        try testing.expect((try a.mul(b)).eql(try b.mul(a)));
        try testing.expect((try (try a.add(b)).add(c)).eql(try a.add(try b.add(c))));
        try testing.expect((try (try a.mul(b)).mul(c)).eql(try a.mul(try b.mul(c))));
        try testing.expect((try a.mul(try b.add(c))).eql(try (try a.mul(b)).add(try a.mul(c))));
        try testing.expect((try a.sub(a)).eql(Rational.zero));
        try testing.expect((try a.add(try a.neg())).eql(Rational.zero));
        try testing.expect((try a.mul(Rational.one)).eql(a));
        if (!a.isZero()) try testing.expect((try a.div(a)).eql(Rational.one));
    }
}

test "property: every result is normalized and order agrees with subtraction" {
    var prng: std.Random.DefaultPrng = .init(0x0BDE_0001);
    const random = prng.random();
    for (0..5000) |_| {
        const a = randomRational(random, 1 << 20);
        const b = randomRational(random, 1 << 20);
        for ([_]Rational{ try a.add(b), try a.sub(b), try a.mul(b) }) |r| {
            try testing.expect(r.den > 0);
            try testing.expectEqual(@as(u128, 1), Rational.gcd(@abs(r.num), @abs(r.den)));
        }
        const difference = try a.sub(b);
        const expected: std.math.Order = if (difference.num > 0) .gt else if (difference.num < 0) .lt else .eq;
        try testing.expectEqual(expected, a.order(b));
    }
}

test "property: reducing in 64 bits gives what 128 bits give" {
    var prng: std.Random.DefaultPrng = .init(0x64_128);
    const random = prng.random();
    for (0..20000) |index| {
        // Magnitudes of every width up to 2^126, as products and sums of
        // i64 values reach, with a shared factor so most values reduce.
        const bits = random.uintAtMost(u7, 126);
        const factor: i128 = random.intRangeAtMost(i64, 1, 1 << 20);
        var num: i128 = @divTrunc(random.int(i128) >> @intCast(127 - bits), factor) * factor;
        var den: i128 = @max(1, @divTrunc(@as(i128, @intCast(@abs(random.int(i128)) >> @intCast(127 - bits))), factor)) * factor;
        // Edges: zero, one, and the ends of i64 and u64.
        switch (index % 50) {
            0 => num = 0,
            1 => den = 1,
            2 => num = std.math.minInt(i64),
            3 => num = -@as(i128, std.math.maxInt(u64)),
            4 => den = std.math.maxInt(u64),
            else => {},
        }
        if (random.boolean()) den = -den;
        const want = if (den < 0) Rational.reduceWide(-num, -den) else Rational.reduceWide(num, den);
        const got = Rational.reduce(num, den);
        if (want) |w| try testing.expectEqual(w, try got) else |err| try testing.expectError(err, got);
    }
    try testing.expectEqual(Rational.int(std.math.minInt(i64)), try Rational.reduce(std.math.minInt(i64), 1));
    try testing.expectEqual(Rational.int(std.math.minInt(i64)), try Rational.reduce(std.math.maxInt(i64) + 1, -1));
    try testing.expectError(error.Overflow, Rational.reduce(std.math.maxInt(i64) + 1, 1));
    try testing.expectError(error.Overflow, Rational.reduce(1, std.math.maxInt(u64)));
}

test "property: format then parseDecimal returns a terminating value exactly" {
    var prng: std.Random.DefaultPrng = .init(0xF0_2A47);
    const random = prng.random();
    const dens = [_]i64{ 1, 2, 4, 5, 8, 10, 16, 20, 25, 40, 50, 64, 125, 1000, 1000000 };
    for (0..5000) |_| {
        const value = try Rational.init(
            random.intRangeAtMost(i64, -1 << 40, 1 << 40),
            dens[random.uintLessThan(usize, dens.len)],
        );
        var buffer: [64]u8 = undefined;
        const text = try std.mem.print(&buffer, "{f}", .{value});
        try testing.expect((try Rational.parseDecimal(text)).eql(value));
    }
}

test "property: parseDecimal never crashes on random text" {
    var prng: std.Random.DefaultPrng = .init(0xBAD_DEC);
    const random = prng.random();
    const alphabet = "0123456789.-+e ";
    var buffer: [48]u8 = undefined;
    for (0..20000) |_| {
        const len = random.uintAtMost(usize, buffer.len);
        for (buffer[0..len]) |*char| char.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        if (Rational.parseDecimal(buffer[0..len])) |value| {
            try testing.expect(value.den > 0);
        } else |err| switch (err) {
            error.InvalidDecimal, error.Overflow => {},
            error.DivisionByZero => return error.TestUnexpectedResult,
        }
    }
}

test "exact prints the value exactly, in lowest terms" {
    var buffer: [64]u8 = undefined;
    const cases = [_]struct { []const u8, Rational }{
        .{ "10/3", try Rational.init(20, 6) },
        .{ "-3/2", try Rational.init(3, -2) },
        .{ "20", Rational.int(20) },
        .{ "0", Rational.zero },
        .{ "432000/497309", try Rational.init(432000, 497309) },
        .{ "-9223372036854775808", Rational.int(std.math.minInt(i64)) },
    };
    for (cases) |case| try testing.expectEqualStrings(case[0], try std.mem.print(&buffer, "{f}", .{case[1].exact()}));
}

test "parseExact reads fractions and rejects the rest" {
    try testing.expectEqual(try Rational.init(10, 3), try Rational.parseExact("10/3"));
    try testing.expectEqual(try Rational.init(-3, 2), try Rational.parseExact("-6/4"));
    try testing.expectEqual(Rational.int(20), try Rational.parseExact("20"));
    try testing.expectEqual(Rational.int(std.math.minInt(i64)), try Rational.parseExact("-9223372036854775808"));
    for ([_][]const u8{ "", "-", "/", "1/", "/2", "+1", "1.5", "1/-2", "1/2/3", " 1", "1 ", "--1" }) |bad| {
        try testing.expectError(error.InvalidDecimal, Rational.parseExact(bad));
    }
    try testing.expectError(error.DivisionByZero, Rational.parseExact("1/0"));
    try testing.expectError(error.Overflow, Rational.parseExact("9223372036854775808"));
    try testing.expectError(error.Overflow, Rational.parseExact("99999999999999999999/3"));
}

test "property: exact then parseExact returns every value exactly" {
    var prng: std.Random.DefaultPrng = .init(0xF4AC_7104);
    const random = prng.random();
    var buffer: [64]u8 = undefined;
    for (0..5000) |_| {
        const value = try Rational.init(random.int(i64), random.intRangeAtMost(i64, 1, std.math.maxInt(i64)));
        const text = try std.mem.print(&buffer, "{f}", .{value.exact()});
        try testing.expect((try Rational.parseExact(text)).eql(value));
    }
}

test "property: parseExact never crashes on random text" {
    var prng: std.Random.DefaultPrng = .init(0xBAD_F4AC);
    const random = prng.random();
    const alphabet = "0123456789/-+. ";
    var buffer: [48]u8 = undefined;
    for (0..20000) |_| {
        const len = random.uintAtMost(usize, buffer.len);
        for (buffer[0..len]) |*char| char.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        if (Rational.parseExact(buffer[0..len])) |value| {
            try testing.expect(value.den > 0);
        } else |err| switch (err) {
            error.InvalidDecimal, error.Overflow, error.DivisionByZero => {},
        }
    }
}
