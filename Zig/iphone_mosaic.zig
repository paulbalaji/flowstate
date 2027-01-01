//! Apple tiled Bayer DNG. Keep the entire stored mosaic until the active
//! rectangle and the phase of its first site have been established.
const std = @import("std");
const dng = @import("dng_warp.zig");
const phone = @import("iphone_dng.zig");
const jpeg = @import("lossless_jpeg.zig");
const Rotation = @import("raw_rotation.zig").Rotation;
const Set = @import("lens_corrections.zig").Set;
const Camera = @import("sample.zig").Camera;
const Sample = @import("sample.zig").Sample;
const Scale = @import("sample.zig").Scale;
const wrap = @import("sample.zig").wrap;
const Allocator = std.mem.Allocator;

pub const Input = struct {
    iso: u32 = 0,
    rotation: Rotation,
    model: [:0]const u8,
    profile: @import("dcp.zig").Profile,
    neutral: [3]f64,
    baseline: f64,
    noise: ?@import("raw_noise.zig").Model,
    black: u16,
    white: u16,
    bggr: bool,
    left: usize,
    top: usize,
    width: usize,
    height: usize,
    tiles: phone.Tiles,
    lens_warning: bool = false,
    corrections: []const u8,
    applied: Set,

    pub fn samples(self: *const Input, allocator: Allocator, raw: []u16) !void {
        try unpack(self.tiles, allocator, raw);
    }

    pub fn cameraFrame(self: *const Input, allocator: Allocator, warning: *bool, found: ?*@import("raw_shadows.zig").Grid) ![]Camera {
        const sensor = @import("raw_shadows.zig");
        const raw = try sensor.unpack(found, sensor.filled, .{ allocator, self.tiles.width * self.tiles.height, samples, .{ self, allocator } });
        defer @import("pages.zig").discard(allocator, raw);
        const camera = try allocator.alloc(Camera, self.width * self.height);
        errdefer allocator.free(camera);
        const span: u32 = self.white - self.black;
        for (0..self.height) |y| {
            const row = raw[(self.top + y) * self.tiles.width + self.left ..][0..self.width];
            for (row, 0..) |v, x| raw[y * self.width + x] = @intCast((@as(u32, @min(v, self.white) -| self.black) * 65535 + span / 2) / span);
        }
        var white = self.neutral;
        if (self.bggr) std.mem.swap(f64, &white[0], &white[2]);
        const mosaic = try @import("mosaic.zig").Mosaic.init(allocator, raw[0..camera.len], self.width, self.height, 0, 65535, white, found);
        try @import("bayer.zig").rggb(mosaic, camera);
        if (self.bggr) for (camera) |*pixel| {
            std.mem.swap(Sample, &pixel[0], &pixel[2]);
        };
        _ = try opcodes(self.corrections, self.width, self.height, .{ .pixels = camera, .scale = mosaic.scale, .allocator = allocator }, warning);
        return camera;
    }
};

pub fn unpack(t: phone.Tiles, allocator: Allocator, raw: []u16) !void {
    if (raw.len != t.width * t.height) return error.InvalidDimensions;
    const tile = try allocator.alloc(u16, t.tw * t.th);
    defer allocator.free(tile);
    for (0..t.count) |i| {
        const data = t.get(i);
        const header = try jpeg.Header.read(data);
        try header.check(12, 0x11, &.{ 0, 1 }, 1);
        try header.dimensions(t.tw / 2, t.th);
        try jpeg.decodeScan(13, 12, 2, 2, .ones, header.dc[0..2].*, header.entropy, t.tw, t.th, tile);
        const start = i / (t.width / t.tw) * t.th * t.width + i % (t.width / t.tw) * t.tw;
        for (0..t.th) |y| @memcpy(raw[start + y * t.width ..][0..t.tw], tile[y * t.tw ..][0..t.tw]);
    }
}

pub fn parse(data: []const u8) !Input {
    const root = try dng.Ifd.root(data);
    if ((try root.read(50706, 1, 4))[0] != 1 or !try root.matches(50778, &.{17}) or !try root.matches(50779, &.{21})) return error.UnsupportedDng;
    const nested = root.find(330) != null;
    try phone.checkRoot(root);
    const raw = if (nested) try dng.Ifd.init(data, root.order, dng.word(try root.subIfds(), root.order)) else root;
    try @import("dng_reader.zig").cameraLayout(root, raw, .bayer);
    try raw.reject(&.{ 273, 279, 51008 });
    if (try raw.scalar(254) != 0 or !try raw.matches(258, &.{16}) or !try raw.matches(259, &.{7}) or
        !try raw.matches(262, &.{32803}) or !try raw.matches(277, &.{1}) or !try raw.matches(284, &.{1}) or
        !try raw.matches(33421, &.{ 2, 2 }) or !std.mem.eql(u8, try raw.read(50710, 1, 3), "\x00\x01\x02") or
        !try raw.matches(50713, &.{ 1, 1 }) or
        !try raw.unit(51125, &.{ 0, 0, 1, 1 }) or !try raw.unit(50718, &.{ 1, 1 })) return error.UnsupportedDng;
    const tiles = try phone.Tiles.init(raw);
    const rect = try raw.read(50829, 4, 4);
    const top: usize = dng.word(rect, raw.order);
    const left: usize = dng.word(rect[4..], raw.order);
    const bottom: usize = dng.word(rect[8..], raw.order);
    const right: usize = dng.word(rect[12..], raw.order);
    const size = try raw.read(50720, 4, 2);
    const width: usize = dng.word(size, raw.order);
    const height: usize = dng.word(size[4..], raw.order);
    if (width < 8 or height < 8 or left + width != right or top + height != bottom or right > tiles.width or bottom > tiles.height or
        !std.mem.allEqual(u8, try raw.read(50719, 4, 2), 0)) return error.UnsupportedCrop;
    const cfa = try raw.read(33422, 1, 4);
    const bggr = std.mem.eql(u8, cfa, "\x02\x01\x01\x00");
    if (!bggr and !std.mem.eql(u8, cfa, "\x00\x01\x01\x02")) return error.UnsupportedCfa;
    const black = dng.short(try raw.read(50714, 3, 1), raw.order);
    const white = dng.short(try raw.read(50717, 3, 1), raw.order);
    if (black >= white or white > 4095) return error.InvalidLevels;
    const neutral = try phone.rationals(root, 50728, u32, 3);
    const baseline = (try phone.rationals(root, 50730, i32, 1))[0];
    if (@abs(baseline) > 32 or neutral[1] != 1) return error.InvalidNeutral;
    for (neutral) |v| if (v < 0.001 or v > 1) return error.InvalidNeutral;
    const profile = @import("dcp.zig").Profile{ .matrix1 = try phone.rationals(root, 50721, i32, 9), .matrix2 = try phone.rationals(root, 50722, i32, 9), .illuminant1 = 17, .illuminant2 = 21 };
    _ = try @import("dcp_neutral.zig").adaptedForward(profile, neutral);
    var applied = Set{};
    const corrections = opticalCorrections(raw, width, height, &applied) catch |err| switch (err) {
        error.UnsupportedOpcode => return err,
        else => null,
    };
    return .{ .iso = dng.sensitivity(root) catch 0, .model = try phone.module(root), .profile = profile, .rotation = try Rotation.fromImage(root, raw), .neutral = neutral, .baseline = baseline, .black = black, .white = white, .bggr = bggr, .noise = @import("raw_noise.zig").fromDng(raw) catch null, .left = left, .top = top, .width = width, .height = height, .tiles = tiles, .lens_warning = corrections == null, .corrections = corrections orelse &.{}, .applied = applied };
}

fn opticalCorrections(raw: dng.Ifd, width: usize, height: usize, applied: *Set) ![]const u8 {
    const entry = raw.find(51022) orelse return &.{};
    const list = raw.read(51022, 7, dng.word(entry[4..], raw.order)) catch return error.InvalidOpcode;
    if (list.len == 0) return error.InvalidOpcode;
    var warning = false;
    applied.* = try opcodes(list, width, height, null, &warning);
    return list;
}

pub const Job = struct { pixels: []Camera, scale: Scale, allocator: Allocator };
fn real(data: []const u8) !f64 {
    const v: f64 = @bitCast(std.mem.readInt(u64, data[0..8], .big));
    if (!std.math.isFinite(v)) return error.InvalidOpcode;
    return v;
}

// DNG 1.6, OpcodeList3 (p. 56) runs immediately after demosaicing,
// in list order, before orientation or the camera colour transform.
fn opcodes(bytes: []const u8, w: usize, h: usize, job: ?Job, warning: *bool) !Set {
    var applied = Set{};
    if (bytes.len == 0) return applied;
    if (bytes.len < 4) return error.InvalidOpcode;
    var rest = bytes[4..];
    for (0..dng.word(bytes, .big)) |_| {
        if (rest.len < 16) return error.InvalidOpcode;
        const flags = dng.word(rest[8..], .big);
        const optional = flags & 1 != 0;
        const supported = dng.word(rest[4..], .big) <= 0x01060000 and flags & ~@as(u32, 3) == 0;
        const id = dng.word(rest, .big);
        const data = dng.region(rest, 16, dng.word(rest[12..], .big)) catch return error.InvalidOpcode;
        rest = rest[16 + data.len ..];
        const result = switch (if (supported) id else 0) {
            9 => gainMap(data, w, h, job),
            3, 14 => radial(id, data, w, h, job),
            else => error.UnsupportedOpcode,
        };
        result catch |err| {
            if (err == error.OutOfMemory) return err;
            if (@import("dng_reader.zig").isLens(id)) {
                warning.* = true;
                continue;
            }
            if (!optional) return err;
            continue;
        };
        if (id == 14) applied.distortion = true else applied.vignetting = true;
    }
    if (rest.len != 0) return error.InvalidOpcode;
    return applied;
}

fn gainMap(data: []const u8, w: usize, h: usize, job: ?Job) !void {
    const map = try @import("dng_gain_map.zig").Map.read(data, w, h, 3);
    // Retain the checked iPhone layout, including optional opcode skips.
    if (map.top != 0 or map.left != 0 or map.bottom != h or map.right != w or map.planes != 3 or
        map.dx != 1 or map.dy != 1 or map.channels != 3) return error.UnsupportedOpcode;
    if (job) |j| map.apply(j.scale, @ptrCast(j.pixels.ptr), w, h, 3);
}

pub fn radial(id: u32, data: []const u8, w: usize, h: usize, job: ?Job) !void {
    const warp = @import("warp_probe.zig");
    const geometry = id == 14;
    // WarpRectilinear2 with one shared even polynomial, no tangential
    // distortion and unit valid radius. FixVignetteRadial uses r²..r¹⁰.
    var coefficients: [8]f64 = @splat(0);
    var supported = true;
    if (geometry) {
        if (data.len < 4) return error.InvalidOpcode;
        const sets: usize = dng.word(data, .big);
        if ((sets != 1 and sets != 3) or data.len != 40 + 136 * sets) return error.InvalidOpcode;
        supported = sets == 1;
        for (0..sets) |n| {
            const values = data[4 + 136 * n ..];
            for (0..17) |i| {
                const value = try real(values[8 * i ..]);
                if (i < 15 and i % 2 == 0) coefficients[i / 2] = value else if (value != 0) {
                    supported = false;
                }
            }
        }
        const low = try real(data[data.len - 36 ..]);
        const high = try real(data[data.len - 28 ..]);
        if (low < 0 or low >= high or high > 1) return error.InvalidOpcode;
        if (low != 0 or high != 1) supported = false;
    } else {
        if (data.len != 56) return error.InvalidOpcode;
        coefficients[0] = 1;
        for (coefficients[1..6], 0..) |*k, i| k.* = try real(data[8 * i ..]);
    }
    const offset = data.len - @as(usize, if (geometry) 20 else 16);
    const fw: f64 = @floatFromInt(w);
    const fh: f64 = @floatFromInt(h);
    const cx = fw * try real(data[offset..]);
    const cy = fh * try real(data[offset + 8 ..]);
    if (!(cx >= 0 and cx <= fw and cy >= 0 and cy <= fh)) return error.InvalidOpcode;
    if (!supported) return error.UnsupportedOpcode;
    const dx = @max(cx, fw - cx);
    const dy = @max(cy, fh - cy);
    const j = job orelse return;
    // If the final corner is invalid discard this correction in full.
    const source = try j.allocator.dupe(Camera, j.pixels);
    defer j.allocator.free(source);
    errdefer @memcpy(j.pixels, source);
    for (j.pixels, 0..) |*pixel, i| {
        const x = @as(f64, @floatFromInt(i % w)) - cx;
        const y = @as(f64, @floatFromInt(i / w)) - cy;
        const t = (x * x + y * y) / (dx * dx + dy * dy);
        var gain = coefficients[7];
        inline for (0..7) |n| gain = gain * t + coefficients[6 - n];
        if (geometry and dng.word(data[172..], .big) != 0) gain = 1 / gain;
        if (!(gain > 0 and gain <= 32)) return error.InvalidOpcode;
        if (!geometry) {
            for (pixel) |*v| v.* = warp.store(j.scale, gain * @as(f64, @floatFromInt(j.scale.open(v.*))));
            continue;
        }
        const sx = std.math.clamp(cx + x * gain, 0, fw - 1);
        const sy = std.math.clamp(cy + y * gain, 0, fh - 1);
        const col: usize = @intFromFloat(sx);
        const row: usize = @intFromFloat(sy);
        for (pixel, 0..) |*v, c| {
            const sample = warp.sampleCubic(j.scale, source.ptr, w, h, c, col, row, sx - @floor(sx), sy - @floor(sy)) orelse @as(f64, @floatFromInt(j.scale.open(source[row * w + col][c])));
            v.* = warp.store(j.scale, sample);
        }
    }
}

test "Apple lossless Bayer tile predicts each component independently and refuses damaged padding" {
    var tile: [101]u8 = @splat(0);
    @memcpy(tile[0..23], "\xff\xd8\xff\xc3\x00\x0e\x0c\x00\x02\x00\x01\x02\x00\x11\x00\x01\x11\x00\xff\xc4\x00\x20\x00");
    @memcpy(tile[52..57], "\xff\xc4\x00\x20\x01");
    for ([_]usize{ 23, 57 }) |start| {
        tile[start] = 1;
        tile[start + 4] = 12;
        for (0..13) |i| tile[start + 16 + i] = @intCast(i);
    }
    std.mem.swap(u8, &tile[73], &tile[74]);
    // 0, 01, 0, 01 then two one bits. The second table maps 0 to category one.
    @memcpy(tile[86..], "\xff\xda\x00\x0a\x02\x00\x00\x01\x10\x01\x00\x00\x27\xff\xd9");
    const tiles = phone.Tiles{ .order = .big, .width = 2, .height = 2, .tw = 2, .th = 2, .count = 1, .bytes = &tile, .offsets = "\x00\x00\x00\x00", .sizes = "\x00\x00\x00\x65" };
    var raw: [4]u16 = undefined;
    try unpack(tiles, std.testing.allocator, &raw);
    try std.testing.expectEqual([4]u16{ 2048, 2049, 2048, 2050 }, raw);
    for ([_]usize{ 30, 90 }) |percent| {
        const end = tile.len * percent / 100;
        var size: [4]u8 = undefined;
        std.mem.writeInt(u32, &size, @intCast(end), tiles.order);
        var cut = tiles;
        cut.bytes = tile[0..end];
        cut.sizes = &size;
        if (unpack(cut, std.testing.allocator, &raw)) |_| return error.AcceptedCut else |_| {}
    }
    tile[98] &= 0xfe;
    try std.testing.expectError(error.InvalidPadding, unpack(tiles, std.testing.allocator, &raw));
}

test "iPhone warns for unreadable lens records and preserves both neighbouring gain maps" {
    var map: [104]u8 = @splat(0);
    for ([_]u32{ 9, 0x01030000, 0, 88, 0, 0, 1, 1, 0, 3, 1, 1, 1, 1 }, 0..) |v, i|
        std.mem.writeInt(u32, map[i * 4 ..][0..4], v, .big);
    for ([_]usize{ 56, 64 }) |offset| std.mem.writeInt(u64, map[offset..][0..8], @bitCast(@as(f64, 1)), .big);
    std.mem.writeInt(u32, map[88..92], 3, .big);
    for ([_]usize{ 92, 96, 100 }) |offset| std.mem.writeInt(u32, map[offset..][0..4], @bitCast(@as(f32, 2)), .big);
    const unknown = [_]u8{ 0, 0, 1, 1, 1, 7, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0 };
    var warp: [16 + 176]u8 = @splat(0);
    for ([_]u32{ 14, 0x01060000, 1, 176, 1 }, 0..) |v, i|
        std.mem.writeInt(u32, warp[i * 4 ..][0..4], v, .big);
    for ([_]usize{ 4, 148 }) |offset| std.mem.writeInt(u64, warp[16 + offset ..][0..8], @bitCast(@as(f64, 1)), .big);
    std.mem.writeInt(u64, warp[16 + 132 ..][0..8], @bitCast(@as(f64, 0.01)), .big);
    var partial = map;
    partial[11] = 1;
    partial[47] = 2; // Every other column.
    inline for (.{ warp, partial, unknown }) |op| {
        var list = [_]u8{ 0, 0, 0, 3 } ++ map ++ op ++ map;
        var pixels = [_][3]u16{@splat(100)};
        var warning = false;
        const applied = try opcodes(&list, 1, 1, null, &warning);
        try std.testing.expectEqual(op.len != unknown.len, warning);
        try std.testing.expect(applied.vignetting and !applied.distortion);
        _ = try opcodes(&list, 1, 1, .{ .pixels = wrap(&pixels), .scale = .{}, .allocator = std.testing.allocator }, &warning);
        try std.testing.expectEqual([3]u16{ 400, 400, 400 }, pixels[0]);
        list[4 + map.len + 11] = 0;
        if (op.len == unknown.len) try std.testing.expectError(error.UnsupportedOpcode, opcodes(&list, 1, 1, null, &warning)) else {
            warning = false;
            _ = try opcodes(&list, 1, 1, null, &warning);
            try std.testing.expect(warning);
        }
    }
    // An unsupported coefficient must not hide a malformed centre.
    std.mem.writeInt(u64, warp[16 + 156 ..][0..8], @bitCast(std.math.nan(f64)), .big);
    var warning = false;
    _ = try opcodes(&([_]u8{ 0, 0, 0, 1 } ++ warp), 1, 1, null, &warning);
    try std.testing.expect(warning);
}
