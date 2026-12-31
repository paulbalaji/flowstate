//! Sony Bayer reconstruction and offline probe. Keep the full visible area for both lens paths.
const std = @import("std");
const arw = @import("arw2_input.zig");
const compressed = @import("arw2_decode.zig");
const bayer = @import("bayer.zig");
const Mosaic = @import("mosaic.zig").Mosaic;
const output = @import("camera_export.zig");

const Camera = [3]u16;
const lossless = @import("sony_lossless.zig");

// Compact rows before interpolation. Both layouts share the visible area.
fn compact(raw: []u16, pitch: usize, w: usize, white: u16) ![]u16 {
    if (pitch < w or w < 2 or raw.len % pitch != 0) return error.InvalidDimensions;
    const h = raw.len / pitch;
    const active = raw[0 .. w * h];
    for (0..h) |y| {
        for (raw[y * pitch ..][0..w], active[y * w ..][0..w]) |code, *dest| {
            dest.* = @min(code, white);
        }
    }
    return active;
}

fn reconstruct(raw: []u16, pitch: usize, w: usize, pixels: []Camera, neutral: [3]f64, black: u16, white: u16, relative: bool) !void {
    const active = try compact(raw, pitch, w, white);
    const mosaic = Mosaic.of(active, w, active.len / w, black, white, neutral);
    try bayer.sony(mosaic, pixels, relative);
    bayer.restore(mosaic, pixels, @splat(black), null);
}

pub const Mode = enum { directional, relative, signed, colour };

pub fn decode(input: *const arw.Input, raw: []u16) !void {
    const pitch, const rows = input.rawSize();
    if (raw.len != pitch * rows) return error.InvalidDimensions;
    switch (input.layout) {
        .reduced => return error.ExpectedMosaic,
        .wavelet => try @import("arw6.zig").decode(input.payload, pitch, raw),
        .columns => try compressed.columns(input.payload, pitch, raw),
        .pairs => try compressed.pairs(input.payload, raw),
        .uncompressed => try compressed.uncompressed(input.payload, raw),
        .compressed => |curve| try compressed.decode(input.payload, curve, raw),
        .lossless => |*tiles| try lossless.decode(input.payload, tiles, pitch, raw),
    }
}

pub fn cameraFrame(allocator: std.mem.Allocator, input: *const arw.Input, mode: Mode, retained: ?[]u16, measured: ?*?@import("raw_noise.zig").Model, shadows: ?*@import("raw_shadows.zig").Grid) ![]Camera {
    const tiled = input.layout == .lossless;
    if ((mode == .signed or mode == .colour) and (!tiled or input.iso != 12800)) return error.ExpectedLosslessIso12800;
    const stride, const rows = input.rawSize();
    const width, const height = input.visibleSize();
    const pixels = try allocator.alloc(Camera, width * height);
    errdefer allocator.free(pixels);
    if (input.layout == .reduced) {
        try @import("sony_reduced.zig").decode(input, pixels);
        if (measured) |m| m.* = @import("raw_noise.zig").estimateCamera(pixels, width);
        return pixels;
    }
    const raw = retained orelse try allocator.alloc(u16, stride * rows);
    defer if (retained == null) allocator.free(raw);
    if (raw.len != stride * rows) return error.InvalidDimensions;
    try decode(input, raw);
    const visible = raw[0 .. stride * height];
    const noise = @import("cr2_noise.zig");
    if (mode == .signed) {
        const active = try compact(visible, stride, width, input.white_level);
        try noise.reconstructSony(allocator, active, width, height, input.neutral, pixels, .signed);
    } else {
        const relative = mode == .relative;
        try reconstruct(visible, stride, width, pixels, input.neutral, input.pedestal, input.white_level, relative);
        if (shadows) |grid| try grid.capture(allocator, visible, width, width, height, input.pedestal, input.white_level, false);
        // The rows are compact and capped at white now.
        if (measured) |m| m.* = @import("raw_noise.zig").measure(visible[0..pixels.len], pixels, width, input.pedestal, input.white_level);
        if (mode == .colour) {
            // reconstruct compacted the mosaic and restored the directional
            // measured sites. Consume that RGB frame in place, before CA.
            try noise.reconstructSony(allocator, visible[0..pixels.len], width, height, input.neutral, pixels, .colour);
        }
    }
    return pixels;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const relative = args.len == 4 and std.mem.eql(u8, args[3], "--relative");
    const mono = args.len == 4 and std.mem.eql(u8, args[3], "--mono-noise");
    if (args.len != 3 and !relative and !mono) return error.ExpectedArwAndNewOutputDirectory;
    const io = init.io;
    const dir = std.Io.Dir.cwd();
    const allocator = std.heap.page_allocator;
    const bytes = try dir.readFileAlloc(io, args[1], allocator, .limited(256 << 20));
    defer allocator.free(bytes);
    const input = try arw.parse(bytes);
    const stride, const rows = input.rawSize();
    const width, const height = input.visibleSize();
    const pixels = try cameraFrame(allocator, &input, if (mono) .signed else if (relative) .relative else .directional, null, null, null);
    defer allocator.free(pixels);
    const meta = try std.json.Stringify.valueAlloc(arena, .{
        .model = try std.fmt.allocPrint(arena, "Sony {s}", .{input.model}),
        .orientation = input.rotation.tag(),
        .width = width,
        .height = height,
        .rawWidth = stride,
        .rawHeight = rows,
        .left = 0,
        .top = 0,
        .crop = input.defaultCrop(),
        .black = @as([4]u16, @splat(input.pedestal)),
        .white = input.white_level,
        .neutral = input.neutral,
        .iso = input.iso,
        .decoder = @as([]const u8, switch (input.layout) {
            .lossless, .reduced => "flowstate-sony-ljpeg",
            .columns => "flowstate-arw1",
            .pairs => "flowstate-sony-packed",
            .uncompressed => "flowstate-sony-uncompressed",
            .compressed => "flowstate-arw2",
            .wavelet => "flowstate-arw6",
        }),
        .demosaic = if (input.layout == .reduced) @as([]const u8, "none") else if (mono) @as([]const u8, "a7iv-mono-noise") else if (relative) "a7iv-relative" else "a7iv-directional",
    }, .{});
    try output.write(io, dir, args[2], pixels, meta);
}

test "12-bit ARW2 clips at expanded white on measured and interpolated channels" {
    var raw = [_]u16{ 16380, 16382, 16380, 16380 };
    var pixels: [4]Camera = undefined;
    try reconstruct(&raw, 2, 2, &pixels, @splat(1), 512, arw.white12, false);
    for (pixels) |pixel| try std.testing.expectEqual(@as(Camera, @splat(65535)), pixel);
}

test "ARW2 preserves measured RGGB codes, clips neighbours and skips padding" {
    const neutral = [3]f64{ 0.4, 1, 0.6 };
    // 516 distinguishes rounding from truncation. For 8196 the f32
    // product is 31729, while f64 truncates to 31728.
    var raw = [_]u16{ 496, 512, 516, 16628, 0, 16383, 1024, 2000, 8196, 0 };
    var pixels: [8]Camera = undefined;
    try reconstruct(&raw, 5, 4, &pixels, neutral, 512, arw.white, false);
    var expected: [8]Camera = undefined;
    const active = [_]u16{ 496, 512, 516, 16383, 16383, 1024, 2000, 8196 };
    try bayer.demosaic(.of(&active, 4, 2, 512, 16383, neutral), &expected);
    for (&expected, [_]usize{ 0, 1, 0, 1, 1, 2, 1, 2 }, [_]u16{ 0, 0, 16, 65535, 65535, 2114, 6144, 31729 }) |*pixel, c, v| pixel[c] = v;
    try std.testing.expectEqual(expected, pixels);
}

test {
    _ = arw;
    _ = compressed;
    _ = lossless;
    _ = output;
}

test "ARW2 relative interpolation keeps measured channels fixed" {
    var raw: [12 * 8]u16 = undefined;
    for (&raw, 0..) |*v, i| v.* = @intCast(600 + (i * 281) % 5600);
    var copy = raw;
    var reference: [8 * 8]Camera = undefined;
    var relative: [8 * 8]Camera = undefined;
    const neutral = [3]f64{ 0.4, 1, 0.6 };
    try reconstruct(&raw, 12, 8, &reference, neutral, 512, arw.white, false);
    try reconstruct(&copy, 12, 8, &relative, neutral, 512, arw.white, true);
    for (reference, relative, 0..) |a, b, i| {
        const channel = (i % 2) + ((i / 8) % 2);
        try std.testing.expectEqual(a[channel], b[channel]);
    }
    try std.testing.expect(!std.meta.eql(reference, relative));
}

test "Sony retains below-black zeros in strips and tiles" {
    var raw = [_]u16{ 0, 512, 720, 640 };
    var pixels: [4]Camera = undefined;
    const neutral = [3]f64{ 0.4, 1, 0.6 };
    inline for (.{ false, true }) |relative| {
        try reconstruct(&raw, 2, 2, &pixels, neutral, 512, arw.white, relative);
        try std.testing.expectEqual(0, pixels[0][0]);
    }
}

test "Sony signed reconstruction halves the white balance in stops and subtracts black before interpolation" {
    const sony = @import("cr2_noise.zig").reconstructSony;
    const raw = [_]u16{ 768, 1024, 768, 1024, 1024, 896, 1024, 896, 768, 1024, 768, 1024, 1024, 896, 1024, 896 };
    var out: [16]Camera = undefined;
    try sony(std.testing.allocator, &raw, 4, 4, .{ 0.25, 1, 0.5625 }, &out, .signed);
    for (out) |pixel| try std.testing.expectEqual(Camera{ 1057, 2114, 1586 }, pixel);
    try std.testing.expectError(error.InvalidNeutral, sony(std.testing.allocator, &raw, 4, 4, .{ 0.0001, 1, 1 }, &out, .signed));

    // Alternate directional colours over the same signed, flat estimate.
    // Each site must read its own original RGB before overwriting it.
    for (&out, 0..) |*p, i| p.* = if (i % 2 == 0) .{ 500, 1000, 1500 } else .{ 1500, 1000, 500 };
    try sony(std.testing.allocator, &raw, 4, 4, .{ 0.25, 1, 0.5625 }, &out, .colour);
    for (out, 0..) |pixel, i| {
        const expected: Camera = if (i % 2 == 0) .{ 820, 2281, 2221 } else .{ 1640, 1559, 815 };
        try std.testing.expectEqual(expected, pixel);
    }
}

test "Sony signed reconstruction requires lossless ISO 12800 before allocation" {
    var input = arw.Input{
        .root = .{ .data = &.{}, .order = .little, .rows = &.{} },
        .raw = .{ .data = &.{}, .order = .little, .rows = &.{} },
        .payload = &.{},
        .layout = .{ .compressed = @splat(0) },
        .neutral = .{ 1, 1, 1 },
        .iso = 12800,
    };
    for ([_]Mode{ .signed, .colour }) |mode|
        try std.testing.expectError(error.ExpectedLosslessIso12800, cameraFrame(std.testing.allocator, &input, mode, null, null, null));
    input.layout = .{ .lossless = @splat(0) };
    input.iso = 100;
    for ([_]Mode{ .signed, .colour }) |mode|
        try std.testing.expectError(error.ExpectedLosslessIso12800, cameraFrame(std.testing.allocator, &input, mode, null, null, null));
}
