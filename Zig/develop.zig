//! Shared Develop stages. Pixels are tightly packed, linear ProPhoto RGB.
//! Preserve negative values and highlight headroom until final encoding.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Picture = struct {
    pixels: []f32,
    width: usize,
    height: usize,
    full_long_edge: usize,

    pub fn scale(self: Picture) f32 {
        return @as(f32, @floatFromInt(@max(self.width, self.height))) / @as(f32, @floatFromInt(self.full_long_edge));
    }
};

pub const Curve = extern struct {
    points: ?[*]const @import("curve.zig").Point = null,
    count: usize = 0,
};

pub const Control = @import("colour.zig").Control;
const zero = Control{ .hue = 0, .saturation = 0, .luminance = 0 };

// Keep in sync with include/develop.h. All amounts use slider units.
pub const Settings = extern struct {
    contrast: f32 = 0,
    whites: f32 = 0,
    blacks: f32 = 0,
    highlights: f32 = 0,
    shadows: f32 = 0,

    regions: [4]f32 = @splat(0),
    splits: [3]f32 = .{ 25, 50, 75 },
    curves: [4]Curve = @splat(.{}),
    mixer: [8]Control = @splat(zero),
    grey_mix: [8]f32 = @splat(0),
    vibrance: f32 = 0,
    saturation: f32 = 0,
    grading: [4]Control = @splat(zero),
    blending: f32 = 50,
    balance: f32 = 0,

    texture: f32 = 0,
    clarity: f32 = 0,
    dehaze: f32 = 0,
    luminance: f32 = 0,
    luma_detail: f32 = 50,
    luma_contrast: f32 = 0,
    chroma: f32 = 0,
    chroma_detail: f32 = 50,
    smoothness: f32 = 50,
    sharpen: f32 = 0,
    radius: f32 = 1,
    detail: f32 = 25,
    masking: f32 = 0,

    distortion: f32 = 0,
    lens_amount: f32 = 0,
    lens_midpoint: f32 = 50,
    vertical: f32 = 0,
    horizontal: f32 = 0,
    rotation: f32 = 0,
    aspect: f32 = 0,
    scale: f32 = 100,
    offset_x: f32 = 0,
    offset_y: f32 = 0,
    crop: [4]f64 = .{ 0, 0, 1, 1 },
    straighten: f64 = 0,
    sensor_orientation: u32 = 0,
    turns: u32 = 0,
    crop_ratio: f64 = 0,
    centre_x: f64 = 0.5,
    centre_y: f64 = 0.5,
    edge: usize = 0,
    vignette: f32 = 0,
    midpoint: f32 = 50,
    roundness: f32 = 0,
    feather: f32 = 50,
    vignette_highlights: f32 = 0,
    grain: f32 = 0,
    size: f32 = 25,
    roughness: f32 = 50,
};

// The calling thread owns the last strip. Workers write disjoint rows.
pub fn parallel(picture: *Picture, context: anytype, comptime rows: anytype) !void {
    const limit = 5;
    const n = @min(limit, picture.height, 1 + picture.pixels.len / (3 * 32768));
    var threads: [limit - 1]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    while (started + 1 < n) : (started += 1) {
        threads[started] = try std.Thread.spawn(.{}, rows, .{ context, picture, started * picture.height / n, (started + 1) * picture.height / n });
    }
    rows(context, picture, started * picture.height / n, picture.height);
}

pub fn apply(picture: *Picture, settings: Settings, scratch: Allocator) !void {
    const area = std.math.mul(usize, picture.width, picture.height) catch return error.InvalidPicture;
    if (picture.width == 0 or picture.height == 0 or picture.full_long_edge < @max(picture.width, picture.height) or
        picture.pixels.len % 3 != 0 or picture.pixels.len / 3 != area) return error.InvalidPicture;

    inline for (.{
        // Contrast, whites, blacks, highlights, shadows.
        // Curves, mixer, B&W mix, vibrance, saturation, colour grading.
        @import("texture.zig"),
        @import("clarity.zig"),
        @import("dehaze.zig"),
        @import("noise.zig"),
        @import("sharpen.zig"),
        @import("vignette.zig").Lens,
        @import("geometry.zig"),
        @import("vignette.zig"),
        @import("grain.zig"),
    }) |stage| try stage.apply(picture, settings, scratch);
}

pub export fn sg_develop_size(width: usize, height: usize, settings: ?*const Settings, out_width: ?*usize, out_height: ?*usize) c_int {
    const edits = settings orelse return 1;
    if (out_width == null or out_height == null) return 1;
    const size = @import("geometry.zig").dimensions(width, height, edits.*) catch return 2;
    out_width.?.* = size[0];
    out_height.?.* = size[1];
    return 0;
}

pub export fn sg_develop_defaults(out: *Settings) void {
    out.* = .{};
}

pub export fn sg_develop(pixels: ?[*]f32, count: usize, width: usize, height: usize, full_long_edge: usize, settings: ?*const Settings) c_int {
    const data = pixels orelse return 1;
    const edits = settings orelse return 1;
    if (count > (std.math.maxInt(usize) - @intFromPtr(data)) / @sizeOf(f32)) return 2;
    var picture = Picture{ .pixels = data[0..count], .width = width, .height = height, .full_long_edge = full_long_edge };
    apply(&picture, edits.*, std.heap.page_allocator) catch |err| return if (err == error.InvalidPicture) 2 else 7;
    return 0;
}

test "default Develop preserves extended RGB and rejects truncated rows" {
    const original = [_]f32{ -0.125, 0, 1.5, 1, 0.125, -0.0 };
    var values = original;
    try std.testing.expectEqual(0, sg_develop(&values, values.len, 1, 2, 4, &.{}));
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&original), std.mem.asBytes(&values));
    try std.testing.expectEqual(2, sg_develop(&values, values.len - 1, 1, 2, 4, &.{}));
    try std.testing.expectEqual(2, sg_develop(&values, values.len, std.math.maxInt(usize), 2, std.math.maxInt(usize), &.{}));
}
