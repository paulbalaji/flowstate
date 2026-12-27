//! Validate a preset table and classify its full-strength output. No table survives import.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const invalid = error.InvalidTable;
const limit = 4 << 20;

extern fn uncompress2([*]u8, *c_ulong, [*]const u8, *c_ulong) c_int;

fn word(bytes: Str, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn real(bytes: Str, offset: usize) f64 {
    return @bitCast(std.mem.readInt(u64, bytes[offset..][0..8], .little));
}

fn unpack(a: Allocator, encoded: Str, digest: Str) ![]u8 {
    const digits = comptime blk: {
        var map: [256]u8 = @splat(255);
        for ("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-:+=^!/*?`'|()[]{}@%$#", 0..) |ch, i| map[ch] = i;
        break :blk map;
    };
    const buf = try a.alloc(u8, encoded.len + 4);
    defer a.free(buf);
    var n: usize = 0;
    var place: u64 = 1;
    var value: u64 = 0;
    var count: usize = 0;
    for (encoded) |ch| {
        if (std.ascii.isWhitespace(ch)) continue;
        if (digits[ch] == 255) return invalid;
        value += place * digits[ch];
        place *= 85;
        count += 1;
        if (count == 5) {
            if (value > std.math.maxInt(u32)) return invalid;
            std.mem.writeInt(u32, buf[n..][0..4], @intCast(value), .little);
            n += 4;
            place = 1;
            value = 0;
            count = 0;
        }
    }
    if (count != 0) {
        if (count == 1 or value >= @as(u64, 1) << @intCast(8 * (count - 1))) return invalid;
        std.mem.writeInt(u32, buf[n..][0..4], @intCast(value), .little);
        n += count - 1;
    }
    if (n <= 4) return invalid;
    var length: c_ulong = word(buf, 0);
    if (length < 24 or length > limit) return invalid;
    const raw = try a.alloc(u8, length);
    errdefer a.free(raw);
    var consumed: c_ulong = n - 4;
    if (uncompress2(raw.ptr, &length, buf[4..].ptr, &consumed) != 0 or length != raw.len or consumed != n - 4) return invalid;
    // The XMP identifier is the fingerprint of the uncompressed table.
    var fingerprint: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(raw, &fingerprint, .{});
    if (!std.ascii.eqlIgnoreCase(digest, &std.fmt.bytesToHex(fingerprint, .lower))) return invalid;
    return raw;
}

fn range(bytes: Str, offset: usize) !void {
    if (bytes.len != offset + 16 and bytes.len != offset + 20) return invalid;
    if (bytes.len == offset + 20 and word(bytes, offset + 16) != 0) return error.UnsupportedTable;
    const low = real(bytes, offset);
    const high = real(bytes, offset + 8);
    if (!(low >= 0 and low <= 1 and high >= 1 and high <= 2)) return invalid;
}

pub fn monochrome(a: Allocator, encoded: Str, digest: Str, rgb: bool) !bool {
    const bytes = try unpack(a, encoded, digest);
    return if (rgb) rgbTable(bytes) else hsv(bytes);
}

fn hsv(bytes: Str) !bool {
    if (bytes.len < 24 or word(bytes, 0) != 0) return invalid;
    const h: usize = word(bytes, 8);
    const s: usize = word(bytes, 12);
    const v: usize = word(bytes, 16);
    if (h < 1 or h > 360 or s < 2 or s > 256 or v < 1 or v > 256) return invalid;
    const end = 20 + h * s * v * 12;
    if (bytes.len < end + 4 or word(bytes, end) > 1) return invalid;
    switch (word(bytes, 4)) {
        1 => if (bytes.len != end + 4) return invalid,
        2 => try range(bytes, end + 4),
        else => return error.UnsupportedTable,
    }
    var mono = true;
    for (0..h * s * v) |i| {
        const entry = bytes[20 + i * 12 ..][0..12];
        for (0..3) |c| {
            const x: f32 = @bitCast(word(entry, c * 4));
            if (c == 0) {
                if (!(@abs(x) <= 180)) return invalid;
            } else if (!(x >= 0 and x <= 1000) or (c == 2 and i % s == 0 and x != 1)) return invalid;
            if (c == 1 and i % s != 0 and x != 0) mono = false;
        }
    }
    return mono;
}

fn rgbTable(bytes: Str) !bool {
    if (bytes.len < 16 or word(bytes, 0) != 1) return invalid;
    if (word(bytes, 4) != 1) return error.UnsupportedTable;
    const dims = word(bytes, 8);
    const n: usize = word(bytes, 12);
    if (n < 2 or !((dims == 1 and n <= 4096) or (dims == 3 and n <= 32))) return invalid;
    const count = if (dims == 1) n else n * n * n;
    const end = 16 + count * 6;
    try range(bytes, end + 12);
    const space = word(bytes, end);
    const gamma = word(bytes, end + 4);
    const gamut = word(bytes, end + 8);
    if (space > 2 or gamma > 3 or gamut > 1) return error.UnsupportedTable;
    // A 1D table acts independently on the three channels.
    if (dims == 1) return false;
    for (0..count) |i| {
        var pixel: [3]u16 = undefined;
        const indices = [3]usize{ i / (n * n), i / n % n, i % n };
        for (&pixel, indices, 0..) |*channel, axis, c| {
            const delta = std.mem.readInt(u16, bytes[16 + i * 6 + c * 2 ..][0..2], .little);
            const code: u16 = @intCast((axis * 65535 + (n - 1) / 2) / (n - 1));
            channel.* = code +% delta;
        }
        if (pixel[0] != pixel[1] or pixel[1] != pixel[2]) return false;
    }
    return true;
}
