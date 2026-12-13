//! A PNG writer small enough to read: 8-bit RGB, no filter, the image data
//! in stored (uncompressed) deflate blocks. Files are larger than a
//! compressor's, and every byte is simple to check. fac-view's `shot`.

const std = @import("std");
const Writer = std.Io.Writer;

const signature = "\x89PNG\r\n\x1a\n";
/// The most a stored deflate block holds.
const max_stored = 65535;

/// Writes `rgb`, `width` x `height` pixels, top row first, three bytes a
/// pixel.
pub fn write(out: *Writer, width: u32, height: u32, rgb: []const u8) Writer.Error!void {
    std.debug.assert(width > 0 and height > 0 and rgb.len == @as(usize, width) * height * 3);
    try out.writeAll(signature);

    var header: [13]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], width, .big);
    std.mem.writeInt(u32, header[4..8], height, .big);
    header[8..13].* = .{ 8, 2, 0, 0, 0 }; // 8 bits, RGB, deflate, no filter choice, no interlace
    try chunk(out, "IHDR", &.{&header});

    // The raw stream: each row behind a filter byte, 0 (none).
    const row = @as(usize, width) * 3 + 1;
    const raw_len = row * height;
    const blocks = @max(1, (raw_len + max_stored - 1) / max_stored);
    const data_len = 2 + raw_len + blocks * 5 + 4;
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(data_len), .big);
    try out.writeAll(&length);
    var crc: std.hash.Crc32 = .init();
    var adler: Adler32 = .{};
    const zlib_header = [2]u8{ 0x78, 0x01 }; // deflate, 32K window, no dictionary
    try put(out, &crc, "IDAT");
    try put(out, &crc, &zlib_header);
    var written: usize = 0;
    var raw = RawRows{ .rgb = rgb, .row = row };
    while (written < raw_len) {
        const size: usize = @min(max_stored, raw_len - written);
        const last = written + size == raw_len;
        var block_header: [5]u8 = undefined;
        block_header[0] = @intFromBool(last);
        std.mem.writeInt(u16, block_header[1..3], @intCast(size), .little);
        std.mem.writeInt(u16, block_header[3..5], ~@as(u16, @intCast(size)), .little);
        try put(out, &crc, &block_header);
        var left = size;
        while (left > 0) {
            const piece = raw.next(left);
            adler.update(piece);
            try put(out, &crc, piece);
            left -= piece.len;
        }
        written += size;
    }
    var check: [4]u8 = undefined;
    std.mem.writeInt(u32, &check, adler.final(), .big);
    try put(out, &crc, &check);
    var crc_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_bytes, crc.final(), .big);
    try out.writeAll(&crc_bytes);

    try chunk(out, "IEND", &.{});
}

/// The filtered rows as one stream: a 0 byte, then the row's pixels.
const RawRows = struct {
    rgb: []const u8,
    row: usize,
    at: usize = 0,
    const zero = [1]u8{0};

    fn next(r: *RawRows, most: usize) []const u8 {
        const in_row = r.at % r.row;
        if (in_row == 0) {
            r.at += 1;
            return &zero;
        }
        const pixels_at = (r.at / r.row) * (r.row - 1) + in_row - 1;
        const n = @min(most, r.row - in_row);
        r.at += n;
        return r.rgb[pixels_at..][0..n];
    }
};

const Adler32 = struct {
    a: u32 = 1,
    b: u32 = 0,

    fn update(s: *Adler32, bytes: []const u8) void {
        for (bytes) |byte| {
            s.a = (s.a + byte) % 65521;
            s.b = (s.b + s.a) % 65521;
        }
    }

    fn final(s: Adler32) u32 {
        return (s.b << 16) | s.a;
    }
};

fn put(out: *Writer, crc: *std.hash.Crc32, bytes: []const u8) Writer.Error!void {
    crc.update(bytes);
    try out.writeAll(bytes);
}

fn chunk(out: *Writer, kind: *const [4]u8, parts: []const []const u8) Writer.Error!void {
    var len: usize = 0;
    for (parts) |p| len += p.len;
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(len), .big);
    try out.writeAll(&length);
    var crc: std.hash.Crc32 = .init();
    try put(out, &crc, kind);
    for (parts) |p| try put(out, &crc, p);
    var crc_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_bytes, crc.final(), .big);
    try out.writeAll(&crc_bytes);
}

const testing = std.testing;

test "a PNG's image data inflates back to its rows" {
    var prng: std.Random.DefaultPrng = .init(0x9e6);
    const random = prng.random();
    // Sizes that put block edges inside rows and on them.
    for ([_][2]u32{ .{ 1, 1 }, .{ 3, 2 }, .{ 300, 80 }, .{ 21845, 2 }, .{ 640, 400 } }) |size| {
        const w, const h = size;
        const rgb = try testing.allocator.alloc(u8, @as(usize, w) * h * 3);
        defer testing.allocator.free(rgb);
        random.bytes(rgb);
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try write(&out.writer, w, h, rgb);
        const png = out.written();
        try testing.expectEqualStrings(signature, png[0..8]);

        // Walk the chunks, checking each CRC; inflate IDAT.
        var at: usize = 8;
        var idat: []const u8 = &.{};
        var kinds: std.ArrayList([]const u8) = .empty;
        defer kinds.deinit(testing.allocator);
        while (at < png.len) {
            const len = std.mem.readInt(u32, png[at..][0..4], .big);
            const kind = png[at + 4 ..][0..4];
            const body = png[at + 8 ..][0..len];
            try testing.expectEqual(std.hash.Crc32.hash(png[at + 4 .. at + 8 + len]), std.mem.readInt(u32, png[at + 8 + len ..][0..4], .big));
            if (std.mem.eql(u8, kind, "IDAT")) idat = body;
            try kinds.append(testing.allocator, kind);
            at += 12 + len;
        }
        try testing.expectEqual(png.len, at);
        try testing.expectEqual(@as(usize, 3), kinds.items.len);

        var reader: std.Io.Reader = .fixed(idat);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var inflate: std.compress.flate.Decompress = .init(&reader, .zlib, &window);
        const raw = try inflate.reader.allocRemaining(testing.allocator, .unlimited);
        defer testing.allocator.free(raw);
        const row = @as(usize, w) * 3;
        try testing.expectEqual((row + 1) * h, raw.len);
        for (0..h) |y| {
            try testing.expectEqual(@as(u8, 0), raw[y * (row + 1)]);
            try testing.expectEqualSlices(u8, rgb[y * row ..][0..row], raw[y * (row + 1) + 1 ..][0..row]);
        }
    }
}
