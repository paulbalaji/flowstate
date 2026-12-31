//! Develop tone controls on linear ProPhoto RGB.
const std = @import("std");
const maps = @import("dcp_map.zig");
const Curve = @import("dcp_curve.zig").Curve;
const develop = @import("develop.zig");
const Sample = @import("sample.zig").Sample;
const Scale = @import("sample.zig").Scale;
const wrap = @import("sample.zig").wrap;
const sensor_white = @import("sample.zig").white;

pub const middle = -@log2(@as(f64, 0.18));

pub const Meter = struct {
    pivot_ev: f64 = middle,
    bright: f64 = 1,
    dark: f64 = 0,

    pub fn room(m: Meter) f64 {
        return 0.5 / @max(0.15, m.bright);
    }

    pub fn toe(m: Meter) f64 {
        return @min(1.2, 0.6 + 5 * @sqrt(m.dark));
    }
};

fn meterEnds(m: Meter, white: *f64, black: *f64) void {
    const whites = white.*;
    const blacks = black.*;
    // Raising Whites uses the space above the bright tail. Cap
    // the gain on night photos where even the lights are dim.
    const room = m.room();
    const w2 = whites * whites;
    white.* *= if (whites > 0)
        room * (0.18 + 1.13 * whites + (0.5 + 2.2 * room) * w2 * w2)
    else
        1.27 + 1.15 * whites + 0.42 * w2;
    // A high black point has further to travel. Ease small lifts
    // near black, where the same gain would bring up noise.
    const toe = m.toe();
    const b2 = blacks * blacks;
    black.* *= if (blacks > 0)
        toe * (0.34 + 1.65 * blacks - 0.86 * b2)
    else
        0.85 - 0.3 * blacks + 0.63 * b2 * b2;
}

/// Shared with the linear DNG probe. Sorts the supplied tile exposures.
pub fn pivotEV(tiles: []f64) !f64 {
    if (tiles.len < 2) return error.NoContrast;
    var sum: f64 = 0;
    for (tiles) |ev| sum += ev;
    if (!std.math.isFinite(sum)) return error.InvalidSample;
    const last = tiles.len - 1;
    const mean = sum / @as(f64, @floatFromInt(tiles.len));
    std.mem.sortUnstable(f64, tiles, {}, std.sort.asc(f64));
    // Linear interpolation at the 0.01st and 99.99th percentiles in EV.
    const tail = 0.0001 * @as(f64, @floatFromInt(last));
    const i: usize = @intFromFloat(tail);
    const t = tail - @as(f64, @floatFromInt(i));
    const bright = tiles[i] + (tiles[i + 1] - tiles[i]) * t;
    const dark = tiles[last - i] + (tiles[last - i - 1] - tiles[last - i]) * t;
    if (dark <= bright) return error.NoContrast;
    return middle - 2 + 4 * (mean - bright) / (dark - bright);
}

// Estimate once from the full crop, before white balance or exposure.
// The prepared green plane has already had black subtracted and has
// roughly four 16-bit codes per 14-bit sensor code. Rebuilt light counts
// as sensor white, site by site, so it never moves the sliders.
pub fn estimate(allocator: std.mem.Allocator, camera: []const [3]Sample, scale: Scale, width: usize) !Meter {
    const cols = width / 8;
    const rows = camera.len / width / 8;
    const tiles = try allocator.alloc(f64, cols * rows);
    defer allocator.free(tiles);
    for (0..rows) |y| {
        for (0..cols) |x| {
            var green: u32 = 0;
            for (0..8) |dy| {
                const start = (8 * y + dy) * width + 8 * x;
                for (camera[start..][0..8]) |rgb| green += @min(sensor_white, scale.open(rgb[1]));
            }
            tiles[y * cols + x] = -@log2(@max(4, @as(f64, @floatFromInt(green)) / 64));
        }
    }
    // Flat scenes have no measurable span. A handful of outliers outside
    // the percentile window can also put the mean outside that window.
    if (tiles.len == 0) return .{};
    const ev = pivotEV(tiles) catch middle;
    // pivotEV leaves the tiles sorted from light to dark. Ignore the
    // outer one per cent at either end, including isolated hot pixels.
    const tail = tiles.len / 100;
    return .{
        .pivot_ev = std.math.clamp(ev, middle - 2, middle + 2),
        .bright = @exp2(-tiles[tail]) / 65535,
        .dark = @exp2(-tiles[tiles.len - 1 - tail]) / 65535,
    };
}

fn adjust(linear: f64, ev: f64, s: f64) f64 {
    const t = std.math.pow(f64, linear, 1 / ev);
    const w = 1 - @abs(2 * t - 1);
    const g = if (s >= 0) 1 + 0.76 * s * w else 1 / (1 + (@exp2(-s) - 1) * w);
    return std.math.pow(f64, std.math.clamp(0.5 + (t - 0.5) * g, 0, 1), ev);
}

// Whites and Blacks move the ends of a broad curve. Taper each move
// into the remaining space near an endpoint, without a hard clip.
fn limit(delta: f64, space: f64) f64 {
    if (space == 0) return 0;
    const a = delta * delta;
    const b = space * space;
    return delta * space / @sqrt(@sqrt(a * a + b * b));
}

// Fitted to a finished grey wedge. Lowering Whites widens the last
// few levels. Raising it approaches the white point without clipping.
fn finishedWhites(x: f64, whites: f64) f64 {
    if (whites < 0) {
        const s = -whites;
        const middle_gain = 1.29 * std.math.pow(f64, x, 0.6) / (1 + s * s);
        const shoulder = 1.52 * std.math.pow(f64, s, 2.0 / 3.0) * x * x * x;
        return x / (x + (1 - x) * @exp2(s * (middle_gain + shoulder)));
    }
    const gain = whites * (0.92 + 4.35 * whites * whites);
    const delta = gain * x * @sqrt(x * @sqrt(x)) / (1 + 6 * x);
    return x + limit(delta, 0.96 * (1 - x));
}

fn endpoints(linear: f64, whites: f64, blacks: f64, finished: bool) f64 {
    var x = linear;
    if (finished and whites != 0) {
        x = finishedWhites(x, whites);
    } else if (whites != 0) {
        const gain = whites * (if (whites > 0) @as(f64, 0.86) else 0.56);
        const delta = gain * x * @sqrt(x / (1 + 2 * x * x));
        x += limit(delta, 0.98 * (1 - x));
    }
    if (blacks != 0) {
        const toe = if (blacks > 0) @as(f64, 0.001) else 0;
        const delta = 0.20 * blacks * @sqrt(x + toe) * std.math.pow(f64, 1 - x, 1.7);
        x += if (blacks > 0) delta else limit(delta, 0.99 * x);
    }
    return x;
}

// In a mask, raising Whites brightens every tone alike, on RAW and finished
// pictures. It rolls off at white, where Lightroom clips.
fn lift(x: f32, whites: f32) f32 {
    return if (x > 0 and x < 1) @floatCast(x + limit(0.74 * whites * x, 0.98 * (1 - @as(f64, x)))) else x;
}

const steps = 4096;
pub const Table = [steps + 1]f32;

// A RAW still has a camera pivot when there is no profile point curve.
pub const Camera = struct {
    meter: Meter,
    curve: ?Curve = null,
    source: ?@import("raw_develop.zig").Source = null,
};

// Compose the edits before the profile point curve. Sample its inverse
// once per table, never per pixel. Without a profile the input is linear.
pub fn build(table: *Table, camera: ?Camera, settings: develop.Settings, comptime contrast: bool) void {
    fill(table, camera, settings, contrast, false);
}

fn fill(table: *Table, camera: ?Camera, settings: develop.Settings, comptime contrast: bool, comptime inverse: bool) void {
    const curve = if (camera) |c| c.curve else null;
    const ev = if (camera) |c| c.meter.pivot_ev else middle;
    var whites = @as(f64, settings.whites) / 100;
    var blacks = @as(f64, settings.blacks) / 100;
    if (!contrast) {
        if (camera) |c| meterEnds(c.meter, &whites, &blacks);
    }
    var lo: f64 = 0;
    var hi: f64 = 0;
    var step: usize = 0;
    for (table, 0..) |*value, i| {
        // A quadratic grid gives the toe more resolution.
        const root = @as(f64, @floatFromInt(i)) / steps;
        var x = root * root;
        if (curve) |c| {
            const target = maps.encode(x);
            while (hi < target and step < steps) {
                step += 1;
                lo = hi;
                hi = c.eval(@as(f64, @floatFromInt(step)) / steps);
            }
            const fraction = if (hi > lo) (hi - target) / (hi - lo) else 0;
            x = maps.decode((@as(f64, @floatFromInt(step)) - fraction) / steps);
        }
        if (inverse) {
            value.* = @floatCast(x);
            continue;
        }
        const y = if (contrast)
            adjust(x, ev, @as(f64, settings.contrast) / 100)
        else
            endpoints(x, whites, blacks, camera == null);
        value.* = @floatCast(if (curve) |c| maps.decode(c.eval(maps.encode(y))) else y);
    }
}

pub fn sample(table: *const Table, x: f32) f32 {
    if (x <= 0) return x + table[0];
    if (!(x < 1)) return x;
    const pos = @sqrt(x) * steps;
    const i: usize = @intFromFloat(pos);
    return table[i] + (table[i + 1] - table[i]) * (pos - @as(f32, @floatFromInt(i)));
}

fn contrastRows(table: *const Table, picture: *develop.Picture, first: usize, end: usize) void {
    const stride = 3 * picture.width;
    for (picture.pixels[first * stride .. end * stride]) |*channel| channel.* = sample(table, channel.*);
}

// Preserve hue by mapping only the extrema and interpolating the
// middle channel. The scale is shared even when two channels coincide.
pub fn endpointRows(table: *const Table, picture: *develop.Picture, first: usize, end: usize) void {
    for (first * picture.width..end * picture.width) |i| {
        mapEndpoints(table, picture.pixels[3 * i ..][0..3]);
    }
}

pub fn mapEndpoints(table: *const Table, rgb: *[3]f32) void {
    const lo = @min(rgb[0], rgb[1], rgb[2]);
    const hi = @max(rgb[0], rgb[1], rgb[2]);
    const dark = sample(table, lo);
    const light = sample(table, hi);
    const scale = if (hi > lo) (light - dark) / (hi - lo) else 0;
    inline for (rgb) |*c| c.* = dark + (c.* - lo) * scale;
}

// Apply the same transfer with spatially varying slider positions. Only
// the inverse camera curve is invariant across a masked row.
const Variable = struct {
    inverse: ?*const Table,
    whole: *const [2]Table,
    contrast: f32,
    whites: f32,
    blacks: f32,
    change_contrast: bool,
    change_points: bool,

    fn map(self: Variable, pic: *develop.Picture, x: f32, a: f32, b: f32, comptime contrast: bool) f32 {
        if (x >= 1) return x;
        const linear = if (self.inverse) |table| sample(table, @max(x, 0)) else @max(x, 0);
        const ev = if (pic.camera) |c| c.meter.pivot_ev else middle;
        var whites = @as(f64, a) / 100;
        var blacks = @as(f64, b) / 100;
        if (!contrast) {
            if (pic.camera) |c| meterEnds(c.meter, &whites, &blacks);
        }
        const y = if (contrast) adjust(linear, ev, @as(f64, a) / 100) else endpoints(linear, whites, blacks, pic.camera == null);
        const result = if (if (pic.camera) |c| c.curve else null) |c| maps.decode(c.eval(maps.encode(y))) else y;
        return @as(f32, @floatCast(result)) + @min(0, x);
    }

    fn rows(self: Variable, pic: *develop.Picture, first: usize, end: usize) void {
        for (pic.rows(first, end), first * pic.width..) |*rgb, i| {
            if (self.change_contrast) {
                const amount = pic.local.amount("contrast", i, self.contrast);
                if (amount != 0) for (rgb) |*c| {
                    c.* = if (amount == self.contrast) sample(&self.whole[0], c.*) else self.map(pic, c.*, amount, 0, true);
                };
            }
            if (self.change_points) {
                const change = pic.local.delta("whites", i);
                const raised = std.math.clamp(change, 0, 100) / 100;
                const whites = std.math.clamp(self.whites + @min(0, change), -100, 100);
                const blacks = pic.local.amount("blacks", i, self.blacks);
                if (whites == 0 and blacks == 0 and raised == 0) continue;
                const lo = @min(rgb[0], rgb[1], rgb[2]);
                const hi = @max(rgb[0], rgb[1], rgb[2]);
                const same = whites == self.whites and blacks == self.blacks;
                const dark = lift(if (same) sample(&self.whole[1], lo) else self.map(pic, lo, whites, blacks, false), raised);
                const light = lift(if (same) sample(&self.whole[1], hi) else self.map(pic, hi, whites, blacks, false), raised);
                const scale = if (hi > lo) (light - dark) / (hi - lo) else 0;
                for (rgb) |*c| c.* = dark + (c.* - lo) * scale;
            }
        }
    }
};

pub fn apply(picture: *develop.Picture, global: develop.Settings, scratch: std.mem.Allocator) !void {
    const local = picture.local;
    // Keep it for a restart after this stage too, whatever Highlights is now.
    const measure = picture.cache != null or global.highlights != 0 or global.shadows != 0 or local.has("highlights") or local.has("shadows");
    if (measure and (local.has("exposure") or local.has("temperature") or local.has("tint") or local.has("contrast") or local.has("whites") or local.has("blacks")))
        picture.scene = try @import("develop_local.zig").unmasked(picture, global, scratch);
    if ((picture.camera == null and local.has("exposure")) or local.has("temperature") or local.has("tint"))
        try develop.parallel(picture, local, @import("masks.zig").Frame.gains);
    try controls(picture, global, scratch);
}

pub fn controls(picture: *develop.Picture, global: develop.Settings, scratch: std.mem.Allocator) !void {
    const local = picture.local;
    if (!(@abs(global.contrast) <= 100 and @abs(global.whites) <= 100 and @abs(global.blacks) <= 100)) return error.InvalidAmount;
    // For constant coverage use the identical table and rounding as a
    // global adjustment. Only a varying amount needs per-sample maths.
    const variable_contrast = local.varies("contrast");
    const variable_points = local.varies("whites") or local.varies("blacks") or (local.has("whites") and local.delta("whites", 0) > 0);
    var settings = global;
    if (!variable_contrast) settings.contrast = local.amount("contrast", 0, global.contrast);
    if (!variable_points) {
        settings.whites = local.amount("whites", 0, global.whites);
        settings.blacks = local.amount("blacks", 0, global.blacks);
    }
    const points = settings.whites != 0 or settings.blacks != 0;
    if (settings.contrast == 0 and !points and !variable_contrast and !variable_points) return;
    const table = try scratch.create(Table);
    defer scratch.destroy(table);
    if (!variable_contrast and settings.contrast != 0) {
        build(table, picture.camera, settings, true);
        try develop.parallel(picture, table, contrastRows);
    }
    if (variable_contrast or variable_points) {
        // Where a mask changes nothing, use the table of the whole picture.
        const whole = try scratch.create([2]Table);
        defer scratch.destroy(whole);
        if (variable_contrast) build(&whole[0], picture.camera, settings, true);
        if (variable_points) build(&whole[1], picture.camera, settings, false);
        const profiled = picture.camera != null and picture.camera.?.curve != null;
        if (profiled) fill(table, picture.camera, settings, false, true);
        try develop.parallel(picture, Variable{
            .inverse = if (profiled) table else null,
            .whole = whole,
            .contrast = settings.contrast,
            .whites = settings.whites,
            .blacks = settings.blacks,
            .change_contrast = variable_contrast,
            .change_points = variable_points,
        }, Variable.rows);
    }
    if (!variable_points and points) {
        build(table, picture.camera, settings, false);
        try develop.parallel(picture, table, endpointRows);
    }
}

test "RAW contrast meters prepared green in complete blocks, with a flat scene fallback" {
    var camera: [8 * 25][3]u16 = @splat(.{ 0, 128, 65535 });
    try std.testing.expectEqual(middle, (try estimate(std.testing.allocator, wrap(&camera), .{}, 25)).pivot_ev);
    for (0..8) |row| {
        for (0..8) |x| camera[row * 25 + x][1] = 512;
        camera[row * 25 + 24][1] = 65535;
    }
    // Three tiles at -9, -7, -7 EV. The bright tail cuts 0.0004 EV
    // from the span at the bright end.
    try std.testing.expectApproxEqAbs(middle - 2 + 4 * (9.0 - 23.0 / 3.0 - 0.0004) / 1.9996, (try estimate(std.testing.allocator, wrap(&camera), .{}, 25)).pivot_ev, 1e-10);
}

test "RAW contrast holds endpoints and pivot and moves both sides in opposite directions" {
    const ev = 2;
    for ([_]f64{ -1, -0.5, 0.5, 1 }) |s| {
        try std.testing.expectEqual(0, adjust(0, ev, s));
        try std.testing.expectEqual(0.25, adjust(0.25, ev, s));
        try std.testing.expectEqual(1, adjust(1, ev, s));
        try std.testing.expect((adjust(0.0625, ev, s) - 0.0625) * s < 0);
        try std.testing.expect((adjust(0.5625, ev, s) - 0.5625) * s > 0);
    }
}

test "Contrast holds the profiled pivot and extended values at both sizes" {
    const allocator = std.testing.allocator;
    const curve = try Curve.init(allocator, .{
        .bytes = std.mem.asBytes(&[_]f32{ 0, 0, 0.5, 0.6, 1, 1 }),
        .endian = @import("builtin").cpu.arch.endian(),
    });
    defer curve.deinit(allocator);
    const pivot: f32 = @floatCast(maps.decode(0.6));
    const original = [_]f32{ -0.1, 0, 0.02, pivot, 0.75, 1.5 };
    for ([_]f32{ -100, 100 }) |amount| {
        var small = original;
        var large = original ++ original;
        var picture = develop.Picture{ .pixels = &small, .width = 2, .height = 1, .full_long_edge = 4, .camera = .{ .curve = curve, .meter = .{ .pivot_ev = -@log2(maps.decode(0.5)) } } };
        try develop.apply(&picture, .{ .contrast = amount }, allocator);
        picture.width = 4;
        picture.pixels = &large;
        try develop.apply(&picture, .{ .contrast = amount }, allocator);
        try std.testing.expectEqualSlices(f32, &small, large[0..small.len]);
        try std.testing.expectEqualSlices(f32, original[0..2], small[0..2]);
        try std.testing.expectEqual(original[5], small[5]);
        try std.testing.expectApproxEqAbs(pivot, small[3], 1e-5);
        try std.testing.expect((small[2] - original[2]) * amount < 0 and (small[4] - original[4]) * amount > 0);
    }
}

test "raising Whites in a mask brightens evenly, like Lightroom" {
    const m = @import("masks.zig");
    // Lightroom Classic 16.1, the same on a RAW and a JPEG. Near white ours rolls off instead of clipping.
    const input = [_]f32{ 0.05, 0.2, 0.5, 0.6 };
    const fading = m.Component{ .shape = .{ .linear = .{ .start = .{ 0.9, 0 }, .end = .{ 1, 0 } } } };
    const even = m.Component{ .shape = .{ .linear = .{ .start = .{ 1, 0 }, .end = .{ 2, 0 } } } };
    inline for (.{ 25, 50 }, .{ .{ 0.0565, 0.233, 0.5885, 0.7085 }, .{ 0.0645, 0.27, 0.6835, 0.824 } }) |whites, output| {
        for ([_]?Camera{ null, .{ .meter = .{ .pivot_ev = 2.5 } } }) |camera| for ([_]m.Component{ even, fading }) |shape| {
            var set = try m.Set.init(&.{.{ .components = &.{shape}, .edits = .{ .whites = whites } }});
            defer set.deinit();
            var pixels: [3 * 1024]f32 = undefined;
            for (0..1024) |i| @memset(pixels[3 * i ..][0..3], if (i < 4) input[i] else @as(f32, @floatFromInt(i)) / 1000);
            var picture = develop.Picture{ .pixels = &pixels, .width = 1024, .height = 1, .full_long_edge = 1024, .camera = camera };
            try develop.apply(&picture, .{ .masks = &set }, std.testing.allocator);
            inline for (output, 0..) |target, i| try std.testing.expectApproxEqRel(target, pixels[3 * i], 0.07);
            for (5..900) |i| try std.testing.expect(pixels[3 * i] > pixels[3 * i - 3]);
        };
    }
}

test "Whites and Blacks keep neutral ramps ordered and preserve hue through white" {
    var pixels: [3 * 1024]f32 = undefined;
    var picture = develop.Picture{ .pixels = &pixels, .width = 1024, .height = 1, .full_long_edge = 2048 };
    for ([_]?Meter{ null, .{ .bright = 0.1, .dark = 0.001 }, .{ .bright = 0.95, .dark = 0.025 } }) |meter| {
        picture.camera = if (meter) |m| .{ .meter = m } else null;
        for ([_]f32{ -100, 0, 100 }) |whites| {
            for ([_]f32{ -100, 0, 100 }) |blacks| {
                for (0..1023) |i| @memset(pixels[3 * i ..][0..3], @as(f32, @floatFromInt(i)) / 1000);
                pixels[3069..].* = .{ 0.25, 1.5, 0.5 };
                try develop.apply(&picture, .{ .whites = whites, .blacks = blacks }, std.testing.allocator);
                for (1..1023) |i| {
                    const p = pixels[3 * i ..][0..3].*;
                    try std.testing.expect(p[0] > pixels[3 * i - 3]);
                    try std.testing.expect(p[0] == p[1] and p[1] == p[2]);
                }
                const colour = pixels[3069..].*;
                try std.testing.expectApproxEqAbs(1.5, colour[1], 1e-6);
                try std.testing.expectApproxEqAbs(0.2, (colour[2] - colour[0]) / (colour[1] - colour[0]), 1e-6);
                if (blacks == 0 and whites != 0) try std.testing.expect((pixels[2100] - 0.7) * whites > 0);
                if (whites == 0 and blacks != 0) try std.testing.expect((pixels[60] - 0.02) * blacks > 0);
            }
        }
    }
}

test "isolated black and saturated tiles do not change the RAW endpoint response" {
    const width = 8 * 100;
    var camera: [8 * width][3]u16 = undefined;
    for (&camera, 0..) |*rgb, i| rgb.* = @splat(if (i % width < width / 2) 200 else 24000);
    const clean = try estimate(std.testing.allocator, wrap(&camera), .{}, width);
    for (0..8) |row| {
        @memset(camera[row * width ..][0..8], @splat(0));
        @memset(camera[(row + 1) * width - 8 ..][0..8], @splat(65535));
    }
    const outliers = try estimate(std.testing.allocator, wrap(&camera), .{}, width);
    var a: Table = undefined;
    var b: Table = undefined;
    const settings = develop.Settings{ .whites = 75, .blacks = 60 };
    build(&a, .{ .meter = clean }, settings, false);
    build(&b, .{ .meter = outliers }, settings, false);
    try std.testing.expectEqualSlices(f32, &a, &b);
    build(&b, .{ .meter = .{ .bright = 1, .dark = 0.02 } }, settings, false);
    try std.testing.expect(sample(&a, 0.4) > sample(&b, 0.4));
    try std.testing.expect(sample(&a, 0.001) < sample(&b, 0.001));
}
