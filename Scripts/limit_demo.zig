//! The Limit to demo on the website. It compiles Zig/mask_range.zig, which
//! limits masks in the app, to WebAssembly. website/demo/limit-to.js has the
//! controls and docs/screenshots.md the command.
const std = @import("std");
const r = @import("mask_range");

const w = 1200;
const h = 800;
var src: [w * h]r.Pixel = undefined;
var dst: [w * h]r.Pixel = undefined;
var guide: [w * h]r.Pixel = undefined;
var weights: [w * h]u16 = undefined;
var fits: [r.columns(w) * r.columns(h)]r.Fit = undefined;
var linear: [256]f32 = undefined;
var srgb: [65536]u8 = undefined;
var sample_rgb: [3]f32 = undefined;
var range: r.Range = .{};
var last: ?r.Range = null;

const Row = @Vector(3, f32);
// Linear sRGB to linear ProPhoto RGB, the space Exposure works in, and back.
const to_wide = [3]Row{
    .{ 0.52931246, 0.33013620, 0.14055134 },
    .{ 0.09836175, 0.87347009, 0.02816816 },
    .{ 0.01687500, 0.11767152, 0.86545348 },
};
const to_srgb = [3]Row{
    .{ 2.03421815, -0.72753647, -0.30668168 },
    .{ -0.22879806, 1.23173028, -0.00293223 },
    .{ -0.00855553, -0.15328657, 1.16184211 },
};

fn convert(m: [3]Row, rgb: [3]f32) [3]f32 {
    var result: [3]f32 = undefined;
    for (&result, m) |*v, row| v.* = @reduce(.Add, row * @as(Row, rgb));
    return result;
}

// A copy of darken and expose in Zig/rgb_develop.zig, which needs libc. The
// demo only lowers Exposure.
fn darken(x: f32, gain: f32) f32 {
    const t = std.math.clamp(x, 0, 1);
    const room = 1 - t;
    const loss = 1 - gain;
    const cube = loss * loss * loss;
    const middle = room * (1 + t / (t + 1.0 / 32.0));
    const highlights = t * (1 + 6 * room);
    return x * (gain / (gain + loss * middle + cube * cube * highlights));
}

fn lower(rgb: *[3]f32, ev: f32) void {
    const lo = @min(rgb[0], rgb[1], rgb[2]);
    const hi = @max(rgb[0], rgb[1], rgb[2]);
    const gain = @exp2(ev);
    const dark = darken(lo, gain);
    const scale = if (hi > lo) (darken(hi, gain) - dark) / (hi - lo) else 0;
    for (rgb) |*c| c.* = dark + (c.* - lo) * scale;
}

fn photo() r.Guide {
    return .{ .width = w, .height = h, .rgba = &src };
}

export fn input() usize {
    return @intFromPtr(&src);
}

export fn prepare() void {
    const g = photo();
    const t = g.threshold();
    for (&guide, 0..) |*v, i| v.* = g.filtered(i % w, i / w, t);
    for (&linear, 0..) |*v, i| {
        const x = @as(f32, @floatFromInt(i)) / 255;
        v.* = if (x <= 0.04045) x / 12.92 else std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
    }
    for (&srgb, 0..) |*v, i| {
        const x = @as(f32, @floatFromInt(i)) / 65535;
        const y = if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
        v.* = @intFromFloat(@round(255 * y));
    }
}

export fn sample(x: f32, y: f32, u: f32, v: f32) usize {
    sample_rgb = photo().pick(.{ x, y }, .{ u, v }) catch return 0;
    return @intFromPtr(&sample_rgb);
}

export fn clear() void {
    range = .{};
}

export fn add(red: f32, green: f32, blue: f32) void {
    range.add(.{ red, green, blue }) catch return;
}

/// mode is Off, Brightness or Colour. The linear gradient runs from
/// `from` to `to`, as a share of the height.
export fn draw(mode: u32, low: f32, high: f32, width: f32, from: f32, to: f32, ev: f32, overlay: u32) usize {
    range.low = low;
    range.high = high;
    range.width = width;
    if (mode != 2) range.count = 0;
    const active = mode == 1 or range.count != 0;
    if (active and (last == null or !std.meta.eql(range, last.?))) {
        for (&weights, &guide) |*out, pixel| out.* = @intFromFloat(@round(65535 * range.weight(pixel)));
        r.refine(.{ .rgba = &guide, .width = w, .height = h }, &weights, &fits) catch return 0;
        last = range;
    }
    const red = [3]f32{ 0.93, 0.16, 0.14 };
    for (0..h) |y| {
        const t = std.math.clamp(1 - ((@as(f32, @floatFromInt(y)) + 0.5) / h - from) / (to - from), 0, 1);
        const gradient = @round(65535 * t * t * (2 - t * t)) / 65535;
        for (dst[y * w ..][0..w], src[y * w ..][0..w], weights[y * w ..][0..w]) |*out, in, weight| {
            const coverage = gradient * (if (active) @as(f32, @floatFromInt(weight)) / 65535 else 1);
            out.* = in;
            if (coverage == 0) continue;
            var rgb = convert(to_wide, .{ linear[in[0]], linear[in[1]], linear[in[2]] });
            lower(&rgb, ev * coverage);
            for (out[0..3], convert(to_srgb, rgb), red) |*c, value, tint| {
                c.* = srgb[@intFromFloat(@round(65535 * std.math.clamp(value, 0, 1)))];
                const channel: f32 = @floatFromInt(c.*);
                if (overlay != 0) c.* = @intFromFloat(@round(channel + (tint * 255 - channel) * 0.5 * coverage));
            }
        }
    }
    return @intFromPtr(&dst);
}
