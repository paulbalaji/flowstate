//! Upright Nikon ZR reconstruction and lossless NEF decoding. Keep the whole RGGB sensor for lens correction.
const std = @import("std");
const bayer = @import("bayer.zig");
const Camera = [3]u16;

pub const DirectionMode = bayer.DirectionMode;
pub const width = 6064;
pub const height = 4040;
pub const crop = Area.fx.active();

// Medium and small change the JPEG, not the lossless sensor plane.
// The four measured grids have symmetric margins and the same CFA.
pub const Area = struct {
    w: usize,
    h: usize,
    top: usize,
    left: usize = 8,

    pub const fx = Area{ .w = width, .h = height, .top = 4 };
    pub fn checked(w: usize, h: usize, bounds: [4]usize) !Area {
        const left, const top, const width_active, const height_active = bounds;
        // The projection and RGGB reconstruction both require a centred,
        // even crop. Bound work before allocating from untrusted TIFF sizes.
        if (w > 12000 or h > 12000 or w * h > 64000000 or
            width_active < 64 or height_active < 64 or
            (left | top | width_active | height_active) & 1 != 0 or
            width_active + 2 * left != w or height_active + 2 * top != h)
            return error.UnsupportedNef;
        return .{ .w = w, .h = h, .top = top, .left = left };
    }

    pub fn active(self: Area) [4]usize {
        return .{ self.left, self.top, self.w - 2 * self.left, self.h - 2 * self.top };
    }
};

// Nikon F0, 14-bit lossless. Each row gives the signed difference
// categories for canonical prefixes of the same length, from 2 to 8 bits.
const jpeg = @import("lossless_jpeg.zig");
const codes = blk: {
    const groups = [_][]const u4{
        &.{7}, &.{ 6, 8, 5, 9 }, &.{ 4, 10 }, &.{ 3, 11 }, &.{ 12, 2, 0 }, &.{1}, &.{ 13, 14 },
    };
    var table: [256]jpeg.Code = undefined;
    var start: usize = 0;
    for (groups, 2..) |group, bits| {
        for (group) |category| {
            const end = start + (table.len >> bits);
            @memset(table[start..end], jpeg.Code.init(bits, category));
            start = end;
        }
    }
    std.debug.assert(start == table.len);
    break :blk table;
};

// NEFInfo record 14 carries the same F0 data as MakerNote 0x96.
// Accept four 2048 predictors and a 34-byte trailer on this layout.
pub fn supported(compression: []const u8) bool {
    return compression.len == 46 and std.mem.startsWith(u8, compression, "F0\x00\x08\x00\x08\x00\x08\x00\x08\x22\x00");
}

fn unpack(payload: []const u8, compression: []const u8, w: usize, raw: []u16) !void {
    if (!supported(compression)) return error.UnsupportedNef;
    try jpeg.decodeF0(&codes, payload, w, raw);
}

pub fn decode(area: Area, payload: []const u8, compression: []const u8, raw: []u16) !void {
    if (raw.len != area.w * area.h) return error.InvalidDimensions;
    try unpack(payload, compression, area.w, raw);
}

fn reconstruct(allocator: std.mem.Allocator, raw: []const u16, w: usize, pixels: []Camera, neutral: [3]f64, directions: DirectionMode) !void {
    try bayer.zr(raw, w, raw.len / w, pixels, neutral);
    const relative = try allocator.alloc(Camera, raw.len);
    defer allocator.free(relative);
    try bayer.zrRelativeWithDirections(raw, w, raw.len / w, relative, neutral, directions);
    bayer.restore(raw, pixels, w, @splat(1008), 16383, relative);
}

pub fn cameraFrame(allocator: std.mem.Allocator, area: Area, payload: []const u8, compression: []const u8, neutral: [3]f64, directions: DirectionMode, noise: ?*?@import("raw_noise.zig").Model, iso: u32) ![]Camera {
    const raw = try allocator.alloc(u16, area.w * area.h);
    defer allocator.free(raw);
    try decode(area, payload, compression, raw);
    const pixels = try fromMosaic(allocator, area, raw, neutral, directions);
    if (noise) |model| {
        const n = @import("raw_noise.zig");
        model.* = if (iso >= n.minimum_measured_iso) n.measure(raw, pixels, area.w, 1008, 16383) else n.estimate(raw, area.w, 1008, 16383);
    }
    return pixels;
}

pub fn fromMosaic(allocator: std.mem.Allocator, area: Area, raw: []const u16, neutral: [3]f64, directions: DirectionMode) ![]Camera {
    if (raw.len != area.w * area.h) return error.InvalidDimensions;
    const pixels = try allocator.alloc(Camera, raw.len);
    errdefer allocator.free(pixels);
    try reconstruct(allocator, raw, area.w, pixels, neutral, directions);
    return pixels;
}

const fixture = blk: {
    var record: [46]u8 = @splat(0);
    @memcpy(record[0..12], "F0\x00\x08\x00\x08\x00\x08\x00\x08\x22\x00");
    break :blk record;
};

test "ZR F0 decodes all fifteen difference categories and predicts both row phases" {
    var bytes: [36]u8 = undefined;
    const data = try std.fmt.hexToBytes(&bytes, "fbf7d793223d403f7015ffb0075fff9001fd000ff8003fe7feff7ffffc001fdfcfbefbef");
    var raw: [24]u16 = undefined;
    try unpack(data, &fixture, 6, &raw);
    try std.testing.expectEqualSlices(u16, &.{
        2048, 2049, 2046,  2053,  2054, 2037,
        2080, 1984, 2208,  1728,  2720, 704,
        4096, 6145, 12288, 16383, 4096, 1,
        2081, 1983, 2081,  1983,  2081, 1983,
    }, &raw);
    for (0..data.len) |n| try std.testing.expectError(error.Truncated, unpack(data[0..n], &fixture, 6, &raw));
    bytes[bytes.len - 1] &= 0xfe;
    try std.testing.expectError(error.InvalidPadding, unpack(data, &fixture, 6, &raw));
}

test "ZR F0 requires the known record, complete strip and valid photosites" {
    var raw: [4]u16 = undefined;
    const flat = "\xfb\xef\xbe";
    try unpack(flat, &fixture, 2, &raw);
    try std.testing.expectEqual([4]u16{ 2048, 2048, 2048, 2048 }, raw);
    try std.testing.expectError(error.InvalidDimensions, decode(Area.fx, flat, &fixture, &raw));
    try std.testing.expectError(error.UnsupportedNef, unpack(flat, fixture[0..45], 2, &raw));
    for ([_]usize{ 0, 3, 5, 7, 9, 10 }) |i| {
        var bad = fixture;
        bad[i] ^= 1;
        try std.testing.expectError(error.UnsupportedNef, unpack(flat, &bad, 2, &raw));
    }
    try std.testing.expectError(error.InvalidPadding, unpack(flat ++ "\xff", &fixture, 2, &raw));
    try std.testing.expectError(error.InvalidSample, unpack("\xf1\xff\xfe\xfb\xef", &fixture, 2, &raw));
    try std.testing.expectError(error.InvalidSample, unpack("\xff\xe0\x03\xef\xbe", &fixture, 2, &raw));
}

test "ZR paired reconstruction truncates only measured sites and rounds missing channels half up" {
    const neutral = [3]f64{ 0.55, 1, 0.72 };
    var raw: [12 * 8]u16 = undefined;
    for (&raw, 0..) |*sample, i| sample.* = @intCast(1008 + (937 * i) % 15376);
    // 3279 scales to 9680 in single precision and 9679 after double truncation.
    raw[0..4].* = .{ 1007, 1008, 1010, 3279 };
    raw[12..14].* = .{ 1012, 16383 };
    var pixels: [raw.len]Camera = undefined;
    try reconstruct(std.testing.allocator, &raw, 12, &pixels, neutral, .local);
    try std.testing.expectEqual(0, pixels[0][0]);
    try std.testing.expectEqual(0, pixels[1][1]);
    try std.testing.expectEqual(8, pixels[2][0]);
    try std.testing.expectEqual(9680, pixels[3][1]);
    try std.testing.expectEqual(17, pixels[12][1]);
    try std.testing.expectEqual(65535, pixels[13][2]);
    var a: [raw.len]Camera = undefined;
    var b: [raw.len]Camera = undefined;
    try bayer.zr(&raw, 12, 8, &a, neutral);
    try bayer.zrRelative(&raw, 12, 8, &b, neutral);
    var odd = false;
    for (pixels, a, b, 0..) |pixel, first, second, i| {
        for (0..3) |c| {
            if (c == (i & 1) + ((i / 12) & 1)) continue;
            const sum = @as(u32, first[c]) + second[c];
            odd = odd or sum & 1 != 0;
            try std.testing.expectEqual((sum + 1) / 2, @as(u32, pixel[c]));
        }
    }
    try std.testing.expect(odd);
}

test "ZR shared directions preserve red curvature and measured sites" {
    const w = 10;
    const r = 4 * w + 4;
    const neutral = [3]f64{ 0.40, 1, 0.72 };
    var raw: [w * w]u16 = @splat(3000);
    var local: [raw.len]Camera = undefined;
    var shared: [raw.len]Camera = undefined;

    // Identical horizontal and vertical proposals isolate the curvature
    // term. Applying the Q3 red floor would change the shared result.
    raw[r] += 300;
    try reconstruct(std.testing.allocator, &raw, w, &local, neutral, .local);
    try reconstruct(std.testing.allocator, &raw, w, &shared, neutral, .shared);
    try std.testing.expectEqual(local[r][1], shared[r][1]);

    // A green impulse on one axis separates the two proposals.
    raw[r + 1] += 4000;
    try reconstruct(std.testing.allocator, &raw, w, &local, neutral, .local);
    try reconstruct(std.testing.allocator, &raw, w, &shared, neutral, .shared);
    try std.testing.expect(shared[r][1] > local[r][1]);
    for (local, shared, 0..) |a, b, i| {
        const channel = (i & 1) + ((i / w) & 1);
        try std.testing.expectEqual(a[channel], b[channel]);
    }
}
