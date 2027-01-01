//! Upright camera RGB for EOS 5D Mark IV SDR comparisons.
const std = @import("std");
const pages = @import("pages.zig");
const cr2 = @import("cr2_ifd.zig");
const render = @import("cr2_render.zig");
const frame = @import("cr2_frame.zig");
const raw_noise = @import("raw_noise.zig");
const chroma = @import("camera_chroma.zig");
const detail = @import("canon_sensor_detail.zig");
const shadow = @import("canon_shadow.zig");
const clip = @import("raw_clip.zig");
const Camera = @import("sample.zig").Camera;
const Mosaic = @import("mosaic.zig").Mosaic;
const bare = @import("sample.zig").bare;
const wrap = @import("sample.zig").wrap;

pub fn crop(active: []const Camera, stride: usize, out: []Camera, width: usize, height: usize, orientation: u16) void {
    const source = active[cr2.crop_y * stride + cr2.crop_x ..];
    if (orientation == 8) return @import("raw_blocks.zig").rotateLeft(source, out, stride, width, height);
    for (0..height) |y| {
        @memmove(out[y * width ..][0..width], source[y * stride ..][0..width]);
    }
}

pub const Frame = struct {
    pixels: []Camera,
    high_pedestal: bool,
    noise: ?raw_noise.Model = null,
};

const Reconstruction = enum { directional, imported, mono_detail, color_detail };

/// Optional second camera estimate for upright ISO 100 imports and controls.
/// The caller owns the active-area allocation when present.
pub const Shadows = struct {
    highlights: bool = false,
    weight: f64 = 0,
    storage: ?[]Camera = null,
};

fn uprightFrame(allocator: std.mem.Allocator, input: cr2.Input, mode: Reconstruction, mosaic: ?*detail.Sensor, shadows: ?*Shadows, guide: ?*@import("raw_shadows.zig").Grid) !Frame {
    if (input.reduced) |r| {
        if (mode == .mono_detail or mode == .color_detail) return error.ExpectedHighPedestal;
        const pixels = @import("sample.zig").wrap(try r.cameraFrame(allocator, input.payload));
        if (input.grid() == 1) return .{ .pixels = pixels, .high_pedestal = false };
        defer allocator.free(pixels);
        const out = try allocator.alloc(Camera, pixels.len);
        const w: usize = r.size.width();
        const h: usize = r.size.height();
        for (pixels, 0..) |pixel, i| out[(w - 1 - i % w) * h + i / w] = pixel;
        return .{ .pixels = out, .high_pedestal = false };
    }
    const active = try pages.buffer(allocator, Camera, cr2.active_width * cr2.active_height);
    var retain = false;
    var high_pedestal = false;
    var noise: ?raw_noise.Model = null;
    defer if (!retain) pages.discard(allocator, active);
    {
        const sensor = try @import("raw_shadows.zig").unpack(guide, render.decode, .{ allocator, input });
        defer pages.discard(allocator, sensor);
        // Keep the masked columns for optical black and the active margins
        // for reconstruction. The final crop is active-relative.
        const rows = sensor[cr2.top * cr2.sensor_width ..];
        const black = if (mode == .mono_detail)
            try frame.developMono(true, allocator, rows, cr2.sensor_width, cr2.left, active, input.neutral)
        else
            try frame.compact(rows, cr2.sensor_width, cr2.left);
        // developMono compacts the primary samples into active rows.
        // Copy the final crop in sensor order before freeing the decode.
        if (mosaic) |dst| {
            const start = cr2.crop_y * cr2.active_width + cr2.crop_x;
            dst.black = black;
            detail.capture(dst.raw, rows[start..], cr2.active_width, cr2.width, cr2.height);
        }
        // The directional decoder already checked the four optical black levels.
        const pedestal = std.mem.min(u16, &black);
        if (guide) |grid| try grid.capture(allocator, rows[cr2.crop_y * cr2.active_width + cr2.crop_x ..], cr2.active_width, cr2.width, cr2.height, pedestal, cr2.white, input.grid() == 8);
        high_pedestal = pedestal >= 2047;
        const samples = rows[0..active.len];
        const primary_mosaic = if (mode == .mono_detail)
            Mosaic.of(samples, cr2.active_width, cr2.active_height, pedestal, cr2.white, input.neutral)
        else
            try frame.interpolate(allocator, samples, cr2.active_width, cr2.active_height, active, input.neutral, black, false, guide);
        if (input.iso >= raw_noise.minimum_measured_iso) noise = try raw_noise.measure(primary_mosaic, active);
        if (mode == .color_detail and !high_pedestal) return error.ExpectedHighPedestal;
        if (shadows) |pair| {
            // The second frame below reads the samples as the decoder left them.
            std.debug.assert(guide == null);
            const upright = try pages.buffer(allocator, Camera, cr2.width * cr2.height);
            errdefer pages.discard(allocator, upright);
            crop(active, cr2.active_width, upright, cr2.width, cr2.height, input.grid());
            pair.weight = shadow.strength(bare(upright), cr2.width, input.neutral);
            if (pair.weight > 0) {
                _ = try frame.interpolate(allocator, samples, cr2.active_width, cr2.active_height, active, input.neutral, black, true, null);
                // Compact the upright crop forward. Each source lies after its
                // destination, so the active buffer can hold the second frame.
                for (0..cr2.height) |y| {
                    const first = (cr2.crop_y + y) * cr2.active_width + cr2.crop_x;
                    @memmove(active[y * cr2.width ..][0..cr2.width], active[first..][0..cr2.width]);
                }
            }
            // A bright import without resolved shadows reuses the directional
            // crop. Retain the active buffer as scratch for its second filter.
            pair.highlights = mode == .imported and pair.weight < 1 and
                @import("canon_mono.zig").needsShoulder(bare(upright), cr2.width, input.neutral);
            if (pair.weight > 0 or pair.highlights) {
                pair.storage = active;
                retain = true;
            }
            return .{ .pixels = upright, .high_pedestal = high_pedestal, .noise = noise };
        }
    }
    if (input.grid() != 8) {
        crop(active, cr2.active_width, active, cr2.width, cr2.height, input.grid());
        const pixels = try allocator.realloc(active, cr2.width * cr2.height);
        retain = true;
        return .{ .pixels = pixels, .high_pedestal = high_pedestal, .noise = noise };
    }
    if (guide) |grid| {
        grid.setArea(allocator, try grid.area.turned(allocator, .left));
    }
    const upright = try pages.buffer(allocator, Camera, cr2.width * cr2.height);
    errdefer pages.discard(allocator, upright);
    try @import("warp_probe.zig").turnCrop(allocator, active, upright, cr2.active_width, cr2.crop_x, cr2.crop_y, cr2.width, cr2.height);
    return .{ .pixels = upright, .high_pedestal = high_pedestal, .noise = noise };
}

/// Match the high-pedestal --mono-detail probe before the profile and Look.
pub fn monoFrame(allocator: std.mem.Allocator, input: cr2.Input, mosaic: ?*detail.Sensor) ![]Camera {
    return (try uprightFrame(allocator, input, .mono_detail, mosaic, null, null)).pixels;
}

pub fn cameraFrame(allocator: std.mem.Allocator, input: cr2.Input, imported: bool, color_detail: bool, shadows: ?*Shadows, guide: ?*@import("raw_shadows.zig").Grid) !Frame {
    const mode: Reconstruction = if (color_detail) .color_detail else if (imported) .imported else .directional;
    const upright = try uprightFrame(allocator, input, mode, null, shadows, guide);
    if (!imported) return upright;
    // Paired imports need the unfiltered crop for the scene floor.
    // Their caller cross-filters the two estimates separately.
    if (shadows) |pair| {
        if (pair.storage != null) return upright;
    }
    defer allocator.free(upright.pixels);

    // The camera filter replicates the edges of the upright crop. The
    // parsed As Shot neutral already has a maximum of one at green.
    const filtered = try allocator.alloc(Camera, upright.pixels.len);
    errdefer allocator.free(filtered);
    try chroma.cross(bare(upright.pixels), bare(filtered), input.dimensions()[0], 0, input.neutral, true);
    return .{ .pixels = filtered, .high_pedestal = upright.high_pedestal, .noise = upright.noise };
}

fn checkCrop(orientation: u16, expected: [6]u16) !void {
    var active: [16 * 14][3]u16 = undefined;
    for (&active, 0..) |*pixel, i| pixel.* = .{ @intCast(i), 1, 2 };
    var out: [6][3]u16 = undefined;
    crop(wrap(&active), 16, wrap(&out), 3, 2, orientation);
    for (out, expected) |pixel, value|
        try std.testing.expectEqual([3]u16{ value, 1, 2 }, pixel);
    if (orientation == 1) {
        crop(wrap(&active), 16, wrap(&active), 3, 2, orientation);
        try std.testing.expectEqualSlices([3]u16, &out, active[0..out.len]);
    }
}

test "5D Mark IV crop starts at sensor (148, 54) and excludes the active margins" {
    try std.testing.expectEqual(148, cr2.left + cr2.crop_x);
    try std.testing.expectEqual(54, cr2.top + cr2.crop_y);
    try checkCrop(1, .{ 204, 205, 206, 220, 221, 222 });
}

test "5D Mark IV orientation 8 turns the cropped image anticlockwise" {
    try checkCrop(8, .{ 206, 222, 205, 221, 204, 220 });
}

pub fn primary(allocator: std.mem.Allocator, input: cr2.General) ![]u16 {
    const scan = try allocator.alloc(u16, input.stride * input.rows);
    errdefer allocator.free(scan);
    try input.mosaic.?.decodeScan(scan);
    if (input.count == 0) return scan;
    const raw = try allocator.alloc(u16, scan.len);
    render.unslice(scan, raw, input.stride, input.regular, input.count);
    allocator.free(scan);
    return raw;
}

pub fn general(allocator: std.mem.Allocator, input: cr2.General, neutral: [3]f64, pixels: []Camera, found: ?*@import("raw_shadows.zig").Grid) !?raw_noise.Model {
    const mosaic = input.mosaic orelse {
        const full = if (pixels.len == input.stride * input.rows) pixels else try allocator.alloc(Camera, input.stride * input.rows);
        defer if (full.ptr != pixels.ptr) allocator.free(full);
        try @import("cr2_reduced.zig").cameraPixels(input, bare(full));
        if (full.ptr != pixels.ptr) {
            for (0..input.h) |y| @memcpy(pixels[y * input.w ..][0..input.w], full[(input.y + y) * input.stride + input.x ..][0..input.w]);
        }
        return null;
    };
    const raw = try @import("raw_shadows.zig").unpack(found, primary, .{ allocator, input });
    defer allocator.free(raw);
    const white: u16 = if (mosaic.bits == 12) 4095 else 16383;
    const black = input.black orelse @import("r6_mosaic.zig").estimateBlack(raw, input.stride, input.y, input.x);
    if (black >= white) return error.InvalidBlack;
    // SensorInfo may begin on the second row of an RGGB pair. Keep an
    // even origin for interpolation and remove the margin afterwards.
    const dx = input.x & 1;
    const dy = input.row_margin;
    const w = input.w + 2 * dx;
    const h = input.h + 2 * dy;
    const active = raw[0 .. w * h];
    for (0..h) |y| {
        @memmove(active[y * w ..][0..w], raw[(input.y - dy + y) * input.stride + input.x - dx ..][0..w]);
    }
    const rgb = if (pixels.len == active.len) pixels else try allocator.alloc(Camera, active.len);
    defer if (rgb.ptr != pixels.ptr) allocator.free(rgb);
    if (found) |grid| {
        grid.stop = try clip.level(allocator, .{ .raw = active, .stride = w, .width = w, .height = h }, black, white);
        grid.guessed_white = input.neutral == null;
    }
    const sensor = try Mosaic.init(allocator, active, w, h, black, white, neutral, found);
    try @import("bayer.zig").rggb(sensor, rgb);
    if (rgb.ptr != pixels.ptr) {
        for (0..input.h) |y| @memcpy(pixels[y * input.w ..][0..input.w], rgb[(dy + y) * w + dx ..][0..input.w]);
    }
    return if (input.iso >= raw_noise.minimum_measured_iso) try raw_noise.measure(sensor, rgb) else null;
}

// Interpolate with the profile's daylight neutral until the whole image
// is available. A black or clipped frame has no better information.
pub fn daylight(p: @import("dcp.zig").Profile) ![3]f64 {
    const white = try @import("dcp_neutral.zig").neutralFromXY(p, .{ 0.3127, 0.3290 });
    return @import("dcp_matrix.zig").cameraWhite(white);
}

pub fn estimateWhite(pixels: []const [3]u16, width: usize, seed: [3]f64) [3]f64 {
    const height = pixels.len / width;
    const step = @max(1, @max(width, height) / 256);
    var red: f64 = 0;
    var blue: f64 = 0;
    var count: usize = 0;
    var y: usize = step / 2;
    while (y < height) : (y += step) {
        var x: usize = step / 2;
        while (x < width) : (x += step) {
            const r, const g, const b = pixels[y * width + x];
            if (@min(r, g, b) < 256 or @max(r, g, b) >= 64000) continue;
            // Give each usable patch the same vote. Exclude strong colours
            // outside the range of plausible sensor responses to grey.
            const green: f64 = @floatFromInt(g);
            const rr = @as(f64, @floatFromInt(r)) / green;
            const bb = @as(f64, @floatFromInt(b)) / green;
            if (rr < 0.25 or rr > 1 or bb < 0.25 or bb > 1) continue;
            red += rr;
            blue += bb;
            count += 1;
        }
    }
    if (count == 0) return seed;
    const n: f64 = @floatFromInt(count);
    return .{ red / n, 1, blue / n };
}

test "Canon missing As Shot estimates grey from the picture and skips clipped and dark sites" {
    const profiles = @import("camera_profiles.zig");
    const samples = [_][3]u16{ .{ 100, 100, 100 }, .{ 4000, 8000, 6000 }, .{ 65535, 65535, 65535 }, .{ 5000, 1000, 500 } };
    for ([_]@import("dcp.zig").Profile{ profiles.cr3, profiles.all_sensors }) |p| {
        const seed = try daylight(p);
        try std.testing.expect(seed[0] < 1 and seed[1] == 1 and seed[2] < 1);
        try std.testing.expectEqual([3]f64{ 0.5, 1, 0.75 }, estimateWhite(&samples, 2, seed));
        try std.testing.expectEqual(seed, estimateWhite(samples[2..], 2, seed));
    }
}
