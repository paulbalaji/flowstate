//! Offline demosaic for unrotated RGGB active areas.
//! The additive green estimate follows Malvar, He and Cutler, "High-Quality Linear Interpolation for
//! Demosaicing of Bayer-Patterned Color Images" (ICASSP 2004).
const std = @import("std");
const Mosaic = @import("mosaic.zig").Mosaic;
const Camera = @import("sample.zig").Camera;
const Sample = @import("sample.zig").Sample;
const Scale = @import("sample.zig").Scale;

const Levels = struct {
    black: i32,
    white: i32 = 16383,
    relative: bool = false,
    allow_zero: bool = false,
    edge_green: bool = false,
    profile_green: bool = false,
    light: Scale = .{},

    /// The brightest sample as stored, white itself unless highlights
    /// were rebuilt.
    fn top(self: Levels) i32 {
        const light = self.black + @as(i32, @intCast(self.light.headroom())) * (self.white - self.black);
        return @intCast(self.light.open(self.light.close(@intCast(light))));
    }
};

// Reflect about the outermost sample to preserve Bayer phase.
fn neighbors(i: usize, size: usize) [5]usize {
    if (size == 2) return .{ i, 1 - i, i, 1 - i, i };
    const right = size - 1 - i;
    return .{
        if (i < 2) 2 - i else i - 2,
        if (i == 0) 1 else i - 1,
        i,
        if (right == 0) i - 1 else i + 1,
        if (right < 2) size - 3 + right else i + 2,
    };
}

// The filters sum to 16. Subtract black and round once, after interpolation.
fn scale(levels: Levels, value: i32) u32 {
    const span = 16 * (levels.white - levels.black);
    const signal: i64 = std.math.clamp(value - 16 * levels.black, 0, 16 * (levels.top() - levels.black));
    return @min(levels.light.limit(), @as(u32, @intCast(@divTrunc(signal * 65535 + @divTrunc(span, 2), span))));
}

/// Raw and camera RGB must be disjoint and hold exactly width × height pixels.
/// The decoder must resolve any defect markers before interpolation.
pub fn demosaic(m: Mosaic, output: []Camera) !void {
    return interpolate(.{ .black = m.black, .white = m.white, .light = m.scale }, m, output, .{});
}

/// Relative interpolation for the Q3.
pub fn q3(m: Mosaic, output: []Camera) !void {
    return q3Relative(m, output, .{});
}

// Leave low ISO and missing EXIF unchanged. Ramp over two stops to
// avoid a discontinuity at the first measured high ISO exposure.
pub fn isoStrength(iso: u32) f64 {
    return @min(1, @as(f64, @floatFromInt(iso -| 800)) / 2400);
}

pub const Q3Noise = struct {
    iso: u32 = 0,
    colour: bool = false,
    low_iso_colour: bool = false,

    fn colourStrength(self: Q3Noise) f64 {
        return if (self.colour) isoStrength(self.iso) else 0;
    }
};

pub const DirectionMode = enum { local, shared };

const Settings = struct {
    noise: Q3Noise = .{},
    directions: DirectionMode = .local,
};

pub fn q3Relative(m: Mosaic, output: []Camera, noise: Q3Noise) !void {
    // Without a zero marker the Q3 can still record shadows below black.
    return interpolate(.{ .black = m.black, .white = m.white, .light = m.scale, .relative = true, .allow_zero = true }, m, output, .{
        .noise = noise,
        .directions = if (noise.low_iso_colour) .shared else .local,
    });
}

/// Even a valid compressed packet can contain zero below the pedestal.
pub fn sony(m: Mosaic, output: []Camera, relative: bool) !void {
    return interpolate(.{ .black = m.black, .white = m.white, .light = m.scale, .relative = relative, .allow_zero = true }, m, output, .{});
}

pub fn relativeWithDirections(m: Mosaic, output: []Camera, directions: DirectionMode) !void {
    return interpolate(.{ .black = m.black, .white = m.white, .light = m.scale, .relative = true }, m, output, .{ .directions = directions });
}

// Reflect even dimensions to put red at the origin for the shared RGGB
// interpolator. Undo the reflection before lens corrections and cropping.
pub fn reflect(comptime T: type, pixels: []T, w: usize, red: usize) void {
    const h = pixels.len / w;
    if (red & 2 != 0) for (0..h / 2) |y| {
        for (0..w) |x| std.mem.swap(T, &pixels[y * w + x], &pixels[(h - 1 - y) * w + x]);
    };
    if (red & 1 != 0) for (0..h) |y| std.mem.reverse(T, pixels[y * w ..][0..w]);
}

pub fn rggb(m: Mosaic, output: []Camera) !void {
    // These uncorrected strips have no bad-pixel opcode. Preserve zero as
    // a below-black code in the same way as other shadow samples.
    return interpolate(.{ .black = m.black, .white = m.white, .light = m.scale, .allow_zero = true }, m, output, .{});
}

/// GR III edge interpolation retains additive chroma and blends only missing green.
pub fn gr3EdgeGreen(m: Mosaic, output: []Camera, comptime profile_green: bool) !void {
    return interpolate(.{ .black = m.black, .white = m.white, .light = m.scale, .allow_zero = true, .edge_green = true, .profile_green = profile_green }, m, output, .{});
}

/// The 5D IV probe subtracts plane differences before interpolation.
pub fn canon5d4(m: Mosaic, output: []Camera, relative: bool) !void {
    // A shadow can reach zero at high gain or during phase alignment.
    return interpolate(.{ .black = m.black, .white = m.white, .light = m.scale, .relative = relative, .allow_zero = true }, m, output, .{});
}

/// Controlled EOS R6 Mark III. The caller clips the mosaic at
/// the DNG white level and retains the extra DHT/DCB camera margins.
pub fn r6(m: Mosaic, output: []Camera) !void {
    try interpolate(.{ .black = m.black, .white = m.white, .light = m.scale, .relative = true, .allow_zero = true }, m, output, .{});
    restore(m, output, @splat(m.black), null);
}

// The measured RGGB sites use the probe's single-precision scale and
// truncation. Only missing colours keep their interpolated values.
// Compaction aligns each phase to the lowest black except at white,
// where the original RGGB pedestal still applies to the measured site.
pub fn restore(m: Mosaic, output: []Camera, black: [4]u16, alternate: ?[]const Camera) void {
    const Sites = struct {
        samples: []const u16,
        pixels: []Camera,
        pitch: usize,
        pedestal: u16,
        clipped: [4]u16,
        limit: u16,
        second: ?[]const Camera,
        keep_green: bool,
        scale: f32,
        light: Scale,

        fn rows(self: *const @This(), first: usize, end: usize) void {
            // Compiled for each scale, so other photos don't pay for the bend.
            if (self.light.headroom() == 1) self.fill(.{}, first, end) else self.fill(.rebuilt, first, end);
        }

        fn fill(self: *const @This(), comptime light: Scale, first: usize, end: usize) void {
            for (first..end) |y| {
                const i = y * self.pitch;
                const row = self.pixels[i..][0..self.pitch];
                if (self.second) |other| {
                    const all: []Sample = @ptrCast(row);
                    const others: []const Sample = @ptrCast(other[i..][0..self.pitch]);
                    var k: usize = 0;
                    while (k + 16 <= all.len) : (k += 16) mean(light, 16, all[k..][0..16], others[k..][0..16]);
                    while (k < all.len) : (k += 1) mean(light, 1, all[k..][0..1], others[k..][0..1]);
                }
                var x: usize = 0;
                while (x + 16 <= row.len) : (x += 16) self.sites(light, 16, x, y);
                while (x < row.len) : (x += 1) self.sites(light, 1, x, y);
            }
        }

        inline fn mean(comptime light: Scale, comptime n: usize, a: *[n]Sample, b: *const [n]Sample) void {
            const one: @Vector(n, u32) = @splat(1);
            a.* = @bitCast(light.closeMany(n, (light.many(n, @bitCast(a.*)) + light.many(n, @bitCast(b.*)) + one) >> @splat(1)));
        }

        inline fn sites(self: *const @This(), comptime light: Scale, comptime n: usize, x: usize, y: usize) void {
            const Light = @Vector(n, u32);
            const i = y * self.pitch + x;
            const code = light.many(n, self.samples[i..][0..n].*);
            const clipped = code == @as(Light, @splat(self.limit));
            const pedestal: Light = @splat(self.pedestal);
            var offsets: [n]u32 = undefined;
            inline for (&offsets, 0..) |*v, k| v.* = self.clipped[2 * (y & 1) + ((x + k) & 1)];
            const base = @select(u32, clipped, @as(Light, offsets), pedestal);
            const value = @as(@Vector(n, f32), @floatFromInt(code -| base)) * @as(@Vector(n, f32), @splat(self.scale));
            const limit: @Vector(n, f32) = @splat(@floatFromInt(light.limit()));
            const whole: Light = @intFromFloat(@min(value, limit));
            // A rounded f32 multiplier can leave exact sensor white
            // just below 65535. Retain the phase offset at other pedestals.
            const exact = @select(u32, clipped, @select(u32, base == pedestal, @as(Light, @splat(65535)), whole), whole);
            const own: [n]Sample = @bitCast(light.closeMany(n, exact));
            inline for (own, 0..) |v, k| {
                const channel = ((x + k) & 1) + (y & 1);
                const site = &self.pixels[i + k][channel];
                // Interpolation rounds, this step truncates. One code can
                // differ without a pull. Always restore clipped pedestals.
                if (!(self.keep_green and channel == 1 and !clipped[k] and apart(site.stored, v.stored) > 1)) site.* = v;
            }
        }
    };
    const common = std.mem.min(u16, &black);
    const sites = Sites{
        .samples = m.samples,
        .pixels = output,
        .pitch = m.width,
        .pedestal = common,
        .clipped = black,
        .limit = m.white,
        .second = alternate,
        .keep_green = pullsGreen(m),
        .scale = 65535.0 / @as(f32, @floatFromInt(m.white - common)),
        .light = m.scale,
    };
    @import("develop.zig").strips(&sites, m.height, 1 + (m.height - 1) / 64, Sites.rows);
}

test "R6 relative preserves measured codes with the Canon level span and truncation" {
    const samples = [_]u16{ 0, 513, 514, 13995 };
    var pixels: [4][3]u16 = undefined;
    try r6(.of(&samples, 2, 2, 512, 13995, .{ 0.5, 1, 0.6 }), wrap(&pixels));
    for (pixels, [4]usize{ 0, 1, 1, 2 }, [4]u16{ 0, 4, 9, 65535 }) |pixel, c, value|
        try std.testing.expectEqual(value, pixel[c]);
    try r6(.of(&.{ 2048, 2049, 2050, 14351 }, 2, 2, 2048, 14351, .{ 0.5, 1, 0.6 }), wrap(&pixels));
    for (pixels, [4]usize{ 0, 1, 1, 2 }, [4]u16{ 0, 5, 10, 65535 }) |pixel, c, value|
        try std.testing.expectEqual(value, pixel[c]);
}

fn interpolate(levels: Levels, m: Mosaic, output: []Camera, settings: Settings) !void {
    const raw = m.samples;
    const width = m.width;
    const height = m.height;
    const neutral = m.neutral;
    if (width < 2 or height < 2 or raw.len != output.len or
        raw.len % width != 0 or raw.len / width != height) return error.InvalidDimensions;
    // All supported layouts normalise camera neutral to green.
    if (neutral[1] != 1) return error.InvalidNeutral;
    for (neutral) |v| if (!(v >= 0.001 and v <= 1)) return error.InvalidNeutral;
    const src = @intFromPtr(raw.ptr);
    const dst = @intFromPtr(output.ptr);
    const overlaps = if (src <= dst)
        dst - src < std.mem.sliceAsBytes(raw).len
    else
        src - dst < std.mem.sliceAsBytes(output).len;
    if (overlaps) return error.OverlappingBuffers;
    // Check the whole range before writing any pixels. Keep independent
    // minima and maxima across a block so the scan can use vector loads.
    const brightest = levels.light.close(@intCast(levels.top())).stored;
    if (!levels.allow_zero or brightest < 65535) {
        const Block = @Vector(32, u16);
        var low: Block = @splat(65535);
        var high: Block = @splat(0);
        var rest = raw;
        while (rest.len >= 32) : (rest = rest[32..]) {
            const samples: Block = rest[0..32].*;
            low = @min(low, samples);
            high = @max(high, samples);
        }
        if ((!levels.allow_zero and @reduce(.Min, low) == 0) or @reduce(.Max, high) > brightest) return error.InvalidSample;
        for (rest) |code| if ((!levels.allow_zero and code == 0) or code > brightest) return error.InvalidSample;
    }

    const frame = Frame{
        .levels = levels,
        .raw = raw,
        .width = width,
        .height = height,
        .output = output,
        .neutral = neutral,
        .noise = settings.noise,
        .green = .of(m),
        .directions = settings.directions,
    };
    if (comptime @import("builtin").os.tag == .macos and !@import("builtin").is_test)
        return reconstructMetal(&frame);
    const parallel = raw.len >= 256 * 1024;
    runPass(.green, &frame, parallel);
    runPass(.colour, &frame, parallel);
}

pub fn pullsGreen(m: Mosaic) bool {
    return Green.of(m).weight != 0;
}

// Only original Bayer frames have a measured noise model. At middle grey
// fade in between one and two 8-bit steps of noise in linear light.
const Green = extern struct {
    shot: f32 = 0,
    read: f32 = 0,
    weight: f32 = 0,
    near: i32 = 0,

    fn of(m: Mosaic) Green {
        const original = m.original orelse return .{};
        const noise = original.noise orelse return .{};
        const variance = 0.18 * noise.a[1] + noise.b[1];
        const strength = std.math.clamp((variance * 255 * 255 - 1) / 3, 0, 1);
        if (strength == 0) return .{};
        const span: f64 = @floatFromInt(m.white - m.black);
        return .{
            .shot = @floatCast(@max(noise.a[1], 1e-7) * span),
            .read = @floatCast(noise.b[1] * span * span + 1.0 / 12.0),
            .weight = @floatCast(0.15 / 4.0 * strength * 65535 / span),
            .near = @import("raw_rebuild.zig").nearClip(m),
        };
    }

    // The four nearest greens are diagonal. Count the noise of both
    // samples. A difference of four to five standard deviations fades out.
    fn pull(self: Green, levels: Levels, c: i32, measured: u32, neighbours: [4]i32) u32 {
        if (c >= self.near or std.mem.max(i32, &neighbours) >= self.near) return measured;
        var sum: f32 = 0;
        for (neighbours) |v| {
            const d: f32 = @floatFromInt(v - c);
            const signal: f32 = @floatFromInt(@max(0, v + c - 2 * levels.black));
            const variance = 2 * self.read + self.shot * signal;
            sum += d * std.math.clamp((25 - d * d / variance) / 9, 0, 1);
        }
        // A site below black is still signed when we add a signed difference.
        const base: f32 = if (c < levels.black)
            @as(f32, @floatFromInt(c - levels.black)) * 65535 / @as(f32, @floatFromInt(levels.white - levels.black))
        else
            @floatFromInt(measured);
        const value = base + self.weight * sum;
        return @intFromFloat(@round(std.math.clamp(value, 0, 65535)));
    }
};

const Sensor = extern struct {
    width: u32,
    height: u32,
    black: i32,
    white: i32,
    red: f32,
    blue: f32,
    iso: f32,
    strength: f32,
    chroma: f32,
    shared: u32,
    low: u32,
    knee: u32,
    top: i32,
    green: Green,
};

extern fn sg_metal_bayer(raw: [*]const u16, rgb: [*]Camera, sensor: *const Sensor, mode: u32) bool;

fn reconstructMetal(frame: *const Frame) !void {
    if (frame.raw.len > std.math.maxInt(i32) / 3) return error.InvalidDimensions;
    const levels = frame.levels;
    const sensor = Sensor{
        .width = @intCast(frame.width),
        .height = @intCast(frame.height),
        .black = levels.black,
        .white = levels.white,
        .red = @floatCast(frame.neutral[0]),
        .blue = @floatCast(frame.neutral[2]),
        .iso = @floatFromInt(frame.noise.iso),
        .strength = @floatCast(isoStrength(frame.noise.iso)),
        .chroma = @floatCast(frame.noise.colourStrength()),
        .shared = @intFromBool(frame.directions == .shared and levels.relative),
        .low = @intFromBool(frame.noise.low_iso_colour),
        .knee = levels.light.knee,
        .top = levels.top(),
        .green = frame.green,
    };
    const mode: u32 = if (levels.relative) 1 else if (levels.profile_green) 3 else if (levels.edge_green) 2 else 0;
    if (!sg_metal_bayer(frame.raw.ptr, frame.output.ptr, &sensor, mode)) return error.Metal;
}

const Frame = struct {
    levels: Levels,
    raw: []const u16,
    width: usize,
    height: usize,
    output: []Camera,
    neutral: [3]f64,
    noise: Q3Noise,
    green: Green = .{},
    directions: DirectionMode = .local,

    fn directionRatio(self: *const Frame, y: usize) f64 {
        if (y & 1 != 0) return self.neutral[2];
        // Only low-ISO Q3 colour uses a quarter curvature floor on red.
        return if (self.noise.low_iso_colour) @max(self.neutral[0], 0.5) else self.neutral[0];
    }
};

inline fn opened(levels: Levels, stored: u16) i32 {
    return @intCast(levels.light.open(.{ .stored = stored }));
}

const Pass = enum { green, colour };

fn runPass(comptime pass: Pass, frame: *const Frame, parallel: bool) void {
    const strips = @import("develop.zig").strips;
    const serial = @import("builtin").single_threaded or !parallel;
    const count = if (serial) 1 else 1 + (frame.height - 1) / 64;
    if (pass == .green) return strips(frame, frame.height, count, greenRows);

    // Each colour row reads its neighbours. Finish one Bayer phase at
    // a time so all adjacent rows stay read-only, including strip seams.
    inline for (0..2) |phase| {
        const Worker = struct {
            fn rows(image: *const Frame, begin: usize, end: usize) void {
                colourRows(phase, image, begin, end);
            }
        };
        strips(frame, (frame.height + 1 - phase) / 2, count, Worker.rows);
    }
}

fn greenRows(frame: *const Frame, begin: usize, end: usize) void {
    const levels = frame.levels;
    if (levels.relative and frame.directions == .shared and frame.width >= 9 and frame.height >= 9) {
        var start: usize = 0;
        while (start < frame.width) : (start += Directions.span)
            greenStrip(levels, frame, begin, end, start, @min(start + Directions.span, frame.width), true);
    } else greenStrip(levels, frame, begin, end, 0, frame.width, false);
}

fn greenStrip(levels: Levels, frame: *const Frame, begin: usize, end: usize, start: usize, stop: usize, comptime diffuse: bool) void {
    var cache: Directions = undefined;
    var next = @max(begin, 4) - 2;
    const raw = frame.raw;
    const width = frame.width;
    const height = frame.height;
    const output = frame.output;
    const neutral = frame.neutral;
    const noise = frame.noise;
    for (begin..end) |y| {
        var rows: [5][]const u16 = undefined;
        for (neighbors(y, height), &rows) |j, *row| row.* = raw[j * width ..][0..width];
        const pooled = diffuse and y >= 4 and y + 4 < height;
        if (pooled) {
            while (next <= y + 2) : (next += 1)
                cache.fill(levels, frame, start, stop, next);
        }
        var pending_x: usize = 0;
        var pending: u32 = undefined;
        for (start..stop) |x| {
            const left2, const left, _, const right, const right2 = neighbors(x, width);
            const c = opened(levels, rows[2][x]);
            const measured = scale(levels, 16 * c);
            const pixel = &output[y * width + x];
            if ((x ^ y) & 1 == 0) {
                const h = Axis.init(opened(levels, rows[2][left]), opened(levels, rows[2][right]), opened(levels, rows[2][left2]) + opened(levels, rows[2][right2]));
                const v = Axis.init(opened(levels, rows[1][x]), opened(levels, rows[3][x]), opened(levels, rows[0][x]) + opened(levels, rows[4][x]));
                const interior = x >= 2 and y >= 2 and x + 2 < width and y + 2 < height;
                const n = if (y & 1 == 0) neutral[0] else neutral[2];
                // Colour curvature cannot recover detail in four clipped greens.
                const green = if (h.greens + v.greens == 4 * levels.top()) levels.light.limit() else if ((levels.relative or levels.edge_green) and interior and c != levels.top()) green: {
                    const code = if (pooled and x >= 4 and x + 4 < width)
                        cache.twice(levels, noise, x - start, y)
                    else if (x == pending_x)
                        pending
                    else direct: {
                        // A clipped or pooled second site ignores its cached estimate.
                        const step: usize = if (x + 4 < width) 2 else 0;
                        const d = direction(levels, frame.directionRatio(y), noise, rows, x, step);
                        const values = d.direct(levels, noise);
                        pending_x = x + step;
                        pending = values[1];
                        break :direct values[0];
                    };
                    // Both fades can apply on a saturated coloured edge.
                    const shadow = if (code < 1024) blend(levels, greenEstimate(levels, c, n, h, v, true), code, code) else code;
                    const headroom = levels.light.limit() - measured;
                    const relative = if (headroom >= 1024) shadow else blend(levels, greenEstimate(levels, c, n, h, v, false), shadow, headroom);
                    if (!levels.edge_green) break :green relative;

                    // In smooth GR III regions the relative estimate amplifies
                    // noise. Compare the larger green difference squared with
                    // a shot noise proxy from the same four samples.
                    const gradient: f64 = @floatFromInt(@max(h.gradient, v.gradient));
                    const signal: f64 = @floatFromInt(@max(1, h.greens + v.greens - 4 * levels.black));
                    const energy = gradient * gradient;
                    const weight = 1024 * energy / (energy + 16 * signal);
                    const gain = if (levels.profile_green and y & 1 == 0)
                        redCurvature(levels, c, n, signal, measured, code)
                    else
                        0;
                    const additive = greenEstimateAdjusted(levels, c, n, h, v, true, gain);
                    break :green blend(levels, additive, relative, @intFromFloat(@round(weight)));
                } else greenEstimate(levels, c, n, h, v, interior);
                pixel.* = levels.light.closeRgb(if (y & 1 == 0) .{ measured, green, 0 } else .{ 0, green, measured });
            } else {
                const green = if (frame.green.weight == 0 or x == 0 or y == 0 or x + 1 == width or y + 1 == height) measured else frame.green.pull(levels, c, measured, .{
                    opened(levels, rows[1][left]),  opened(levels, rows[3][left]),
                    opened(levels, rows[1][right]), opened(levels, rows[3][right]),
                });
                pixel.* = levels.light.closeRgb(.{ 0, green, 0 });
            }
        }
    }
}

fn colourRows(comptime phase: usize, frame: *const Frame, begin: usize, end: usize) void {
    const levels = frame.levels;
    const width = frame.width;
    const height = frame.height;
    const output = frame.output;
    const neutral = frame.neutral;
    const chroma = Chroma{ .raw = frame.raw, .strength = frame.noise.colourStrength() };

    // Fill only missing red and blue. Keep the additive estimate at
    // the border and at clipped centres.
    for (begin..end) |pair| {
        const y = 2 * pair + phase;
        const ys = neighbors(y, height);
        const above = ys[1] * width;
        const below = ys[3] * width;
        const mid = y * width;
        const row = 2 * phase;
        for (0..width) |x| {
            const xs = neighbors(x, width);
            const l = xs[1];
            const r = xs[3];
            var pixel: [3]u32 = levels.light.openRgb(output[mid + x]);
            defer output[mid + x] = levels.light.closeRgb(pixel);
            if (levels.relative and x >= 2 and y >= 2 and x + 2 < width and y + 2 < height) {
                if ((x ^ y) & 1 == 0) {
                    const indices = [4]usize{ above + l, above + r, below + l, below + r };
                    const headroom = levels.light.limit() - pixel[row];
                    const relative = relativeDiagonal(levels, chroma, output, neutral, pixel[1], 2 - row, indices);
                    pixel[2 - row] = if (headroom < 1024)
                        blend(levels, quantize(levels, average(levels, output, neutral, pixel[1], 2 - row, indices)), relative, headroom)
                    else
                        relative;
                } else {
                    pixel[row] = relativePair(levels, chroma, output, neutral, pixel[1], row, mid + l, mid + r);
                    pixel[2 - row] = relativePair(levels, chroma, output, neutral, pixel[1], 2 - row, above + x, below + x);
                }
            } else if ((x ^ y) & 1 == 0) {
                pixel[2 - row] = diagonal(levels, output, neutral, pixel, 2 - row, .{
                    above + l, above + r, below + l, below + r,
                });
            } else {
                pixel[row] = quantize(levels, average(levels, output, neutral, pixel[1], row, .{ mid + l, mid + r }));
                pixel[2 - row] = quantize(levels, average(levels, output, neutral, pixel[1], 2 - row, .{ above + x, below + x }));
            }
        }
    }
}

// Two sites of the same colour, two columns apart. Repeat the last
// site for an unpaired tail so both lanes always have a valid halo.
const Pair = @Vector(2, f64);

inline fn both(value: f64) Pair {
    return @splat(value);
}

inline fn lifted(levels: Levels, row: []const u16, x: usize, step: usize) Pair {
    const codes: @Vector(2, i32) = .{ opened(levels, row[x]), opened(levels, row[x + step]) };
    const black: @Vector(2, i32) = @splat(levels.black);
    return @as(Pair, @floatFromInt(@max(codes, black) - black)) + both(192);
}

const Estimate = struct {
    value: Pair,
    cost: Pair,

    inline fn along(centre: Pair, n: f64, noise: Q3Noise, gl: Pair, gr: Pair, cl: Pair, cr: Pair) Estimate {
        const green = @sqrt(gl * gr);
        const colour = @sqrt(cl * cr);
        const delta = centre - colour;
        // Trust the colour ratio more where green rises above the
        // estimated noise floor. Keep a third of the shift in shadows.
        const signal = green - both(192);
        const floor = @as(f64, @floatFromInt(noise.iso)) / 4;
        const w = if (noise.iso != 0) signal * signal / (signal * signal + both(floor * floor)) else both(0);
        // A smaller curvature correction limits chroma errors where
        // the same green estimate feeds the missing red or blue.
        const exponent = (both(n) + both(isoStrength(noise.iso)) * ((both(1) + both(2) * w) / both(3)) * both(1 - n)) / both(2);
        const q = exponent * both(1 - noise.colourStrength() / 8);
        // First-order rational approximation of (centre/colour)^q
        // about unity, matching its linear and quadratic terms.
        const gain = both(1) + q * delta / (colour + both(0.5) * (both(1) - q) * delta);
        const slope = both(2) * (gl - gr) / (gl + gr);
        const mismatch = slope - both(2) * (cl - cr) / (cl + cr);
        const bend = both(4) * delta / (centre + colour);
        const change = @abs(slope) + @max(@abs(mismatch), @abs(bend));
        return .{ .value = green * gain, .cost = change };
    }
};

const Direction = struct {
    h: Pair,
    v: Pair,
    wh: Pair,
    wv: Pair,

    inline fn direct(d: Direction, levels: Levels, noise: Q3Noise) [2]u32 {
        const mean = (d.h * d.wh + d.v * d.wv) / (d.wh + d.wv);
        var values: [2]u32 = undefined;
        inline for (0..2) |i| values[i] = relativeGreen(levels, noise, d.h[i], d.v[i], mean[i]);
        return values;
    }
};

inline fn direction(levels: Levels, n: f64, noise: Q3Noise, rows: [5][]const u16, x: usize, step: usize) Direction {
    // In noisy Q3 frames, match the colour pedestal to the
    // as-shot neutral and move the curvature exponent towards 1/2.
    const offset = both(192 * (n - 1) * isoStrength(noise.iso));
    const centre = lifted(levels, rows[2], x, step) + offset;
    const h = Estimate.along(
        centre,
        n,
        noise,
        lifted(levels, rows[2], x - 1, step),
        lifted(levels, rows[2], x + 1, step),
        lifted(levels, rows[2], x - 2, step) + offset,
        lifted(levels, rows[2], x + 2, step) + offset,
    );
    const v = Estimate.along(
        centre,
        n,
        noise,
        lifted(levels, rows[1], x, step),
        lifted(levels, rows[3], x, step),
        lifted(levels, rows[0], x, step) + offset,
        lifted(levels, rows[4], x, step) + offset,
    );
    // Use a common floor when neither axis is resolved. On a sharp
    // stripe a flat axis should win without contamination from across it.
    const floor = @max(both(0), both(0.375) - @max(h.cost, v.cost));
    const wh = @max(floor, v.cost) * @max(floor, v.cost);
    const wv = @max(floor, h.cost) * @max(floor, h.cost);
    return .{ .h = h.value, .v = v.value, .wh = wh, .wv = wv };
}

// A worker owns five rows of red/blue sites, including a two-pixel
// halo on each side. Keep both proposals so the centre is evaluated once.
const Directions = struct {
    const span = 512;
    const Site = struct { h: f64, v: f64, share: f64 };
    ring: [5][span / 2 + 2]Site,

    fn fill(self: *Directions, levels: Levels, frame: *const Frame, start: usize, stop: usize, y: usize) void {
        const w = frame.width;
        var rows: [5][]const u16 = undefined;
        for (&rows, 0..) |*row, i| row.* = frame.raw[(y - 2 + i) * w ..][0..w];
        const ratio = frame.directionRatio(y);
        // Clipped sites still vote, even though their own output uses the fallback.
        var x = @max(start -| 2, 2) + (y & 1);
        const end = @min(stop + 2, w - 2);
        while (x < end) : (x += 4) {
            const step: usize = if (x + 2 < end) 2 else 0;
            const d = direction(levels, ratio, frame.noise, rows, x, step);
            const share = d.wh / (d.wh + d.wv);
            const i = (x + 2 - start) / 2;
            self.ring[y % 5][i] = .{ .h = d.h[0], .v = d.v[0], .share = share[0] };
            if (step != 0) self.ring[y % 5][i + 1] = .{ .h = d.h[1], .v = d.v[1], .share = share[1] };
        }
    }

    fn twice(self: *const Directions, levels: Levels, noise: Q3Noise, x: usize, y: usize) u32 {
        const a = &self.ring[(y - 2) % 5];
        const b = &self.ring[(y - 1) % 5];
        const m = &self.ring[y % 5];
        const d = &self.ring[(y + 1) % 5];
        const e = &self.ring[(y + 2) % 5];
        const i = x / 2 + 1;
        const j = (x + 1) / 2; // left diagonal in the opposite Bayer phase
        // Average the centre with the four diagonal directions, twice.
        // Only the horizontal weight travels between sites. Both green
        // estimates still come from the centre's own axes.
        const diagonal_votes = b[j].share + b[j + 1].share + d[j].share + d[j + 1].share;
        const axial = a[i].share + e[i].share + m[i - 1].share + m[i + 1].share;
        const corners = a[i - 1].share + a[i + 1].share + e[i - 1].share + e[i + 1].share;
        const share = (20 * m[i].share + 8 * diagonal_votes + 2 * axial + corners) / 64;
        return relativeGreen(levels, noise, m[i].h, m[i].v, m[i].h * share + m[i].v * (1 - share));
    }
};

fn relativeGreen(levels: Levels, noise: Q3Noise, h: f64, v: f64, directional: f64) u32 {
    // Noise can make one direction look much stronger by chance.
    const value = directional + (0.875 * isoStrength(noise.iso)) * (0.5 * (h + v) - directional);
    return scale(levels, @intFromFloat(@round(std.math.clamp(16 * (value + @as(f64, @floatFromInt(levels.black)) - 192), 0, @as(f64, @floatFromInt(16 * levels.top()))))));
}

fn blend(levels: Levels, base: u32, value: u32, distance: u32) u32 {
    const w: f64 = @as(f64, @floatFromInt(distance)) / 1024;
    return quantize(levels, w * @as(f64, @floatFromInt(value)) + (1 - w) * @as(f64, @floatFromInt(base)));
}

const Chroma = struct {
    raw: []const u16,
    strength: f64,
};

fn relativePair(levels: Levels, chroma: Chroma, rgb: []const Camera, n: [3]f64, g: u32, comptime c: usize, i: usize, j: usize) u32 {
    const a = levels.light.openRgb(rgb[i]);
    const b = levels.light.openRgb(rgb[j]);
    const s: f64 = @floatFromInt(a[1] + b[1]);
    const m: f64 = @floatFromInt(a[c] + b[c]);
    const d = @as(f64, @floatFromInt(g)) - s / 2;
    const base = average(levels, rgb, n, g, c, .{ i, j });
    // Measured sites have already been clipped to unsigned RGB. Keep
    // the negative contribution of a below-black neighbour in the
    // additive estimate. Such a pair has no support for a ratio.
    if (chroma.strength > 0 and (a[c] == 0 or b[c] == 0)) {
        const deficit = @max(0, levels.black - chroma.raw[i]) + @max(0, levels.black - chroma.raw[j]);
        const scale_pair = 65535.0 / (2.0 * @as(f64, @floatFromInt(levels.white - levels.black)));
        return quantize(levels, base - chroma.strength * @as(f64, @floatFromInt(deficit)) * scale_pair);
    }
    // Fade back to the additive estimate across clipped or poorly supported edges.
    const floor: f64 = @floatFromInt(@min(a[1], b[1], a[c], b[c], g));
    if (floor == 0 or @abs(d) * 4 >= s) return quantize(levels, base);
    const ceiling: f64 = @floatFromInt(levels.light.limit() - @max(a[1], b[1], a[c], b[c], g));
    const support = @min(1, @min(floor, ceiling) / 1024) * @min(1, 4 - 16 * @abs(d) / s);
    const ratio = m / 2 + d * ((m + 2048 * n[c]) / (s + 2048));
    return quantize(levels, base + support * (ratio - base));
}

fn relativeDiagonal(levels: Levels, chroma: Chroma, rgb: []const Camera, n: [3]f64, g: u32, comptime c: usize, indices: [4]usize) u32 {
    const nw, const ne, const sw, const se = indices;
    const ac = relativePair(levels, chroma, rgb, n, g, c, nw, se);
    const bc = relativePair(levels, chroma, rgb, n, g, c, ne, sw);
    const mean = @as(f64, @floatFromInt(ac + bc)) / 2;
    if (chroma.strength == 1) return quantize(levels, mean);
    const ga: f64 = @floatFromInt(apart(levels.light.open(rgb[nw][1]), levels.light.open(rgb[se][1])));
    const gb: f64 = @floatFromInt(apart(levels.light.open(rgb[ne][1]), levels.light.open(rgb[sw][1])));
    const t = @as(f64, @floatFromInt(g)) / 8 + 256;
    // In noise, a large green jump can give the wrong diagonal
    // nearly all the weight. Average the two directions instead.
    const weighted = (@as(f64, @floatFromInt(ac)) * (gb + t) + @as(f64, @floatFromInt(bc)) * (ga + t)) / (ga + gb + 2 * t);
    return quantize(levels, weighted + chroma.strength * (mean - weighted));
}

// Use the symmetric Malvar estimate near borders, at saturation and when
// the directional difference is consistent with sensor noise. Otherwise
// favour the smoother axis, comparing gradients in the measured channel.
const Axis = struct {
    greens: i32,
    far: i32,
    gradient: u32,

    fn init(a: i32, b: i32, far: i32) Axis {
        return .{ .greens = a + b, .far = far, .gradient = @abs(a - b) };
    }
};

// At red sites, express the symmetric estimate's second difference
// in green units. Red samples are twice as far from the centre as
// green, so a smooth signal needs one quarter of the red curvature.
// Fade back to the ordinary estimate near clipping and where the
// local red and green signals disagree after white balance.
fn redCurvature(levels: Levels, c: i32, n: f64, green_sum: f64, red: u32, green: u32) f64 {
    const limit = levels.light.limit();
    const distance = @min(red, limit - red, green, limit - green, 1024);
    const signal = 4 * @as(f64, @floatFromInt(@max(0, c - levels.black)));
    const expected = green_sum * n;
    const agreement = @min(signal, expected) / @max(signal, expected);
    return (1 / n - 2) * agreement * @as(f64, @floatFromInt(distance)) / 1024;
}

fn greenEstimate(levels: Levels, c: i32, n: f64, h: Axis, v: Axis, interior: bool) u32 {
    return greenEstimateAdjusted(levels, c, n, h, v, interior, 0);
}

fn greenEstimateAdjusted(levels: Levels, c: i32, n: f64, h: Axis, v: Axis, interior: bool, gain: f64) u32 {
    const curvature = 4 * c - h.far - v.far;
    const extra: i32 = @intFromFloat(@round(gain * @as(f64, @floatFromInt(curvature))));
    const base = 4 * (h.greens + v.greens) + 2 * curvature + extra;
    if (!interior or c == levels.top()) return scale(levels, base);
    const h2: f64 = @floatFromInt(2 * c - h.far);
    const v2: f64 = @floatFromInt(2 * c - v.far);
    const dh = @as(f64, @floatFromInt(h.gradient)) * n + @abs(h2);
    const dv = @as(f64, @floatFromInt(v.gradient)) * n + @abs(v2);
    const green_sum: f64 = @floatFromInt(@max(0, h.greens + v.greens - 4 * levels.black));
    const colour_sum: f64 = @floatFromInt(@max(0, 4 * c + h.far + v.far - 8 * levels.black));
    const noise = @sqrt(4 + green_sum * n * n + colour_sum);
    const excess = @abs(dh - dv) - 3 * noise;
    if (excess <= 0) return scale(levels, base);

    const weight = excess / (dh + dv);
    const pair: f64 = @floatFromInt(if (dh < dv) h.greens else v.greens);
    const correction = if (dh < dv) h2 else v2;
    // The colour samples sit twice as far away as the green pair.
    // A smooth quadratic therefore needs one quarter of their curvature.
    // At a sharp step, blend back to the half-curvature edge estimate
    // using the Michelson contrast on the perpendicular axis.
    const across = if (dh < dv) v else h;
    const signal = @as(f64, @floatFromInt(@max(1, across.greens - 2 * levels.black)));
    const contrast = @min(1, @as(f64, @floatFromInt(across.gradient)) / signal);
    const directional = 8 * pair + 2 * (1 + contrast) * correction / n;
    const blended = (1 - weight) * @as(f64, @floatFromInt(base)) + weight * directional;
    return scale(levels, @intFromFloat(@round(std.math.clamp(blended, 0, @as(f64, @floatFromInt(16 * levels.top()))))));
}

fn jump(a: [3]u32, b: [3]u32, c: usize, scale_g: f64) f64 {
    const colour = difference(a[c], b[c]);
    const green = difference(a[1], b[1]);
    return @abs(colour - scale_g * green);
}

// At a red or blue site, prefer the diagonal with the smaller change in
// white-balanced chroma. Leave clipped centres and low-contrast pairs alone.
fn diagonal(levels: Levels, rgb: []const Camera, neutral: [3]f64, centre: [3]u32, comptime c: usize, indices: [4]usize) u32 {
    const nw, const ne, const sw, const se = indices;
    const light = levels.light;
    const corners = [4][3]u32{ light.openRgb(rgb[nw]), light.openRgb(rgb[ne]), light.openRgb(rgb[sw]), light.openRgb(rgb[se]) };
    const a = jump(corners[0], corners[3], c, neutral[c]);
    const b = jump(corners[1], corners[2], c, neutral[c]);
    const clipped = centre[2 - c] >= light.limit();
    if (a != b and !clipped) {
        // Approximate shot noise in scaled camera codes. Use a four-code
        // floor and steer only on jumps beyond three estimated deviations.
        const signal: f64 = @floatFromInt(corners[0][c] + corners[1][c] + corners[2][c] + corners[3][c]);
        const noise = @sqrt(16 + signal * (65535.0 / @as(f64, @floatFromInt(levels.white - levels.black))) * (1 + neutral[c]) / 2);
        const wa = noise + @max(0, b - 3 * noise);
        const wb = noise + @max(0, a - 3 * noise);
        if (wa != wb) {
            const first = average(levels, rgb, neutral, centre[1], c, .{ nw, se });
            const second = average(levels, rgb, neutral, centre[1], c, .{ ne, sw });
            return quantize(levels, (wa * first + wb * second) / (wa + wb));
        }
    }
    const base = average(levels, rgb, neutral, centre[1], c, indices);
    if (clipped) return quantize(levels, base);
    const first = slopeCorrection(levels, corners[0], corners[3], centre[1], c, neutral[c]);
    const second = slopeCorrection(levels, corners[1], corners[2], centre[1], c, neutral[c]);
    return quantize(levels, base + (first + second) / 2);
}

inline fn difference(a: u32, b: u32) f64 {
    return @floatFromInt(@as(i64, a) - b);
}

inline fn apart(a: u32, b: u32) u32 {
    return @max(a, b) - @min(a, b);
}

// In scaled camera codes the three-sigma test is a comparison of
// integer products. The largest product is 16 × 65535³.
inline fn excessEnergy(levels: Levels, a: u32, b: u32) i64 {
    const delta: i64 = apart(a, b);
    const sum: i64 = a + b;
    return delta * delta * (levels.white - levels.black) - 9 * (16 * (levels.white - levels.black) + 65535 * sum);
}

// The usual colour-difference estimate fixes the colour versus green slope
// at the camera neutral. On a resolved edge, blend towards the observed
// slope only when the channels move together and green is bracketed.
// The target lies between the two measured colours.
inline fn slopeCorrection(levels: Levels, a: [3]u32, b: [3]u32, green: u32, c: usize, n: f64) f64 {
    if (@min(excessEnergy(levels, a[1], b[1]), excessEnergy(levels, a[c], b[c])) <= 0) return 0;
    if ((a[1] < b[1]) != (a[c] < b[c]) or @min(a[c], b[c], a[1], b[1]) == 0 or @max(a[c], b[c], a[1], b[1]) >= levels.light.limit() or
        green < @min(a[1], b[1]) or green > @max(a[1], b[1])) return 0;
    const scale16 = 65535.0 / @as(f64, @floatFromInt(levels.white - levels.black));
    const dg = difference(b[1], a[1]);
    const dc = difference(b[c], a[c]);
    const sum: f64 = @floatFromInt(a[1] + b[1]);
    const variance = 16 + sum * scale16;
    const colour_sum: f64 = @floatFromInt(a[c] + b[c]);
    const colour_variance = 16 + colour_sum * scale16;
    // Use the weaker channel for the blend.
    const strength = @min(@abs(dg) / @sqrt(variance), @abs(dc) / @sqrt(colour_variance));
    const offset = @as(f64, @floatFromInt(green)) - sum / 2;
    return (1 - 3 / strength) * (dc / dg - n) * offset;
}

fn quantize(levels: Levels, value: f64) u32 {
    return @intFromFloat(@round(std.math.clamp(value, 0, @as(f64, @floatFromInt(levels.light.limit())))));
}

inline fn average(levels: Levels, rgb: []const Camera, neutral: [3]f64, green: u32, channel: usize, indices: anytype) f64 {
    var sum: f64 = 0;
    inline for (indices) |i| {
        const pixel = levels.light.openRgb(rgb[i]);
        sum += @as(f64, @floatFromInt(pixel[channel])) + neutral[channel] * difference(green, pixel[1]);
    }
    if (indices.len == 2) return sum / 2 + slopeCorrection(levels, levels.light.openRgb(rgb[indices[0]]), levels.light.openRgb(rgb[indices[1]]), green, channel, neutral[channel]);
    return sum / indices.len;
}

const testing = std.testing;
const wrap = @import("sample.zig").wrap;
const test_neutral = [3]f64{ 0.5, 1, 0.625 };
const q3_levels = Levels{ .black = 512 };
const zr_levels = Levels{ .black = 1008 };

test "Bayer row workers match serial interpolation across odd seams and an uneven tail" {
    const w = 31;
    const h = 249;
    var raw: [w * h]u16 = undefined;
    for (&raw, 0..) |*code, i| code.* = if (i % 29 == 0) 16383 else @intCast(1 + (i * 3571) % 16383);
    var expected: [w * h][3]u16 = undefined;
    var actual: [w * h][3]u16 = undefined;
    var frame = Frame{
        .levels = q3_levels,
        .raw = &raw,
        .width = w,
        .height = h,
        .output = wrap(&expected),
        .neutral = test_neutral,
        .noise = .{ .iso = 3200, .colour = true },
    };
    inline for (.{ q3_levels, Levels{ .black = 512, .relative = true }, Levels{ .black = 512, .edge_green = true }, Levels{ .black = 64, .edge_green = true, .profile_green = true } }) |levels| {
        for ([_]DirectionMode{ .local, .shared }) |directions| {
            frame.levels = levels;
            frame.directions = directions;
            frame.output = wrap(&expected);
            runPass(.green, &frame, false);
            runPass(.colour, &frame, false);
            frame.output = wrap(&actual);
            runPass(.green, &frame, true);
            runPass(.colour, &frame, true);
            try testing.expectEqualSlices([3]u16, &expected, &actual);
        }
    }
}

test "flat RGGB colour extends through mirrored borders and the smallest tile" {
    const tile = [_]u16{ 1024, 8192, 8192, 15000 };
    var raw: [6 * 5]u16 = undefined;
    for (&raw, 0..) |*sample, i| sample.* = tile[(i / 6 % 2) * 2 + i % 2];
    var rgb: [raw.len][3]u16 = undefined;
    try demosaic(.of(&raw, 6, 5, 512, 16383, test_neutral), wrap(&rgb));
    const expected = [3]u16{ 2114, 31712, 59824 };
    for (rgb) |pixel| try testing.expectEqual(expected, pixel);
    try demosaic(.of(&tile, 2, 2, 512, 16383, test_neutral), wrap(rgb[0..4]));
    for (rgb[0..4]) |pixel| try testing.expectEqual(expected, pixel);
}

test "measured sites, directional green-site estimates and clipped corners" {
    const raw = [_]u16{ 1, 513, 1012, 2400, 16383, 700, 540, 8192, 1234 };
    var rgb: [9][3]u16 = undefined;
    try demosaic(.of(&raw, 3, 3, 512, 16383, test_neutral), wrap(&rgb));
    const expected = [_][3]u16{
        .{ 0, 2300, 60678 },    .{ 158, 4, 59243 },      .{ 2065, 1205, 59993 },
        .{ 0, 7796, 64113 },    .{ 1290, 10072, 65535 }, .{ 0, 776, 59725 },
        .{ 116, 19594, 65535 }, .{ 8209, 31712, 65535 }, .{ 2981, 17190, 65535 },
    };
    try testing.expectEqual(expected, rgb);
}

test "invalid dimensions, overlapping storage and invalid samples leave output intact" {
    var raw = [_]u16{ 512, 512, 512, 512 };
    var rgb: [4][3]u16 = @splat(@splat(1000));
    const original = rgb;
    try testing.expectError(error.InvalidDimensions, demosaic(.of(&raw, 1, 4, 512, 16383, test_neutral), wrap(&rgb)));
    try testing.expectError(error.InvalidDimensions, demosaic(.of(&raw, 0, 0, 512, 16383, test_neutral), wrap(&rgb)));
    try testing.expectError(error.InvalidDimensions, demosaic(.of(&raw, std.math.maxInt(usize), 2, 512, 16383, test_neutral), wrap(&rgb)));
    try testing.expectError(error.InvalidDimensions, demosaic(.of(&raw, 2, 2, 512, 16383, test_neutral), wrap(rgb[0..3])));
    try testing.expectError(error.OverlappingBuffers, demosaic(.of(std.mem.bytesAsSlice(u16, std.mem.asBytes(&rgb))[1..5], 2, 2, 512, 16383, test_neutral), wrap(&rgb)));
    try testing.expectError(error.InvalidNeutral, demosaic(.of(&raw, 2, 2, 512, 16383, .{ 0.5, 0.5, 1 }), wrap(&rgb)));
    try testing.expectError(error.InvalidNeutral, demosaic(.of(&raw, 2, 2, 512, 16383, .{ 0, 1, 1 }), wrap(&rgb)));
    try testing.expectError(error.InvalidNeutral, demosaic(.of(&raw, 2, 2, 512, 16383, .{ 0.0001, 1, 1 }), wrap(&rgb)));
    for ([_]u16{ 0, 16384 }) |bad| {
        raw[3] = bad;
        try testing.expectError(error.InvalidSample, demosaic(.of(&raw, 2, 2, 512, 16383, test_neutral), wrap(&rgb)));
    }
    try testing.expectEqual(original, rgb);
}

test "out-of-range samples anywhere in an odd mosaic fail before interpolation" {
    var raw: [9 * 9]u16 = @splat(512);
    var rgb: [raw.len][3]u16 = @splat(@splat(123));
    const original = rgb;
    for (&raw) |*sample| {
        sample.* = 0;
        try testing.expectError(error.InvalidSample, demosaic(.of(&raw, 9, 9, 512, 16383, test_neutral), wrap(&rgb)));
        sample.* = 16384;
        try testing.expectError(error.InvalidSample, rggb(.of(&raw, 9, 9, 512, 16383, test_neutral), wrap(&rgb)));
        sample.* = 512;
    }
    try testing.expectEqual(original, rgb);
}

test "as-shot gains affect interpolation only at missing sites" {
    var raw: [11 * 8]u16 = undefined;
    for (&raw, 0..) |*v, i| v.* = @intCast(1 + ((i * 1237) % 16383));
    var rgb: [raw.len][3]u16 = undefined;
    try demosaic(.of(&raw, 11, 8, 512, 16383, test_neutral), wrap(&rgb));
    for (rgb, 0..) |pixel, i| {
        const c = (i / 11) % 2 + (i % 11) % 2;
        try testing.expectEqual(scale(q3_levels, @as(i32, raw[i]) * 16), pixel[c]);
    }
}

test "opposite colour follows the smooth diagonal only on a resolved edge" {
    var rgb = [_][3]u16{
        .{ 0, 10000, 1000 },  .{ 0, 10000, 1000 },
        .{ 0, 10000, 61000 }, .{ 0, 10000, 1000 },
    };
    const centre = [3]u32{ 20000, 10000, 0 };
    const edge = diagonal(q3_levels, wrap(&rgb), test_neutral, centre, 2, .{ 0, 1, 2, 3 });
    try testing.expect(edge > 1000 and edge < 2000);
    try testing.expectEqual(edge, diagonal(q3_levels, wrap(&rgb), test_neutral, centre, 2, .{ 1, 0, 3, 2 }));
    try testing.expectEqual(16000, diagonal(q3_levels, wrap(&rgb), test_neutral, .{ 65535, 10000, 0 }, 2, .{ 0, 1, 2, 3 }));
    rgb[2][2] = 1100;
    try testing.expectEqual(1025, diagonal(q3_levels, wrap(&rgb), test_neutral, centre, 2, .{ 0, 1, 2, 3 }));
}

test "green follows a resolved edge, retaining the symmetric estimate at borders and saturation" {
    const smooth = Axis.init(3000, 3000, 6000);
    const edge = Axis.init(3000, 15000, 6000);
    const along = greenEstimate(q3_levels, 3000, 0.5, smooth, edge, true);
    try testing.expectEqual(along, greenEstimate(q3_levels, 3000, 0.5, edge, smooth, true));
    try testing.expect(along >= scale(q3_levels, 16 * 3000) and along < scale(q3_levels, 16 * 3500));
    try testing.expectEqual(scale(q3_levels, 16 * 6000), greenEstimate(q3_levels, 3000, 0.5, smooth, edge, false));
    try testing.expectEqual(greenEstimate(q3_levels, q3_levels.white, 0.5, smooth, edge, false), greenEstimate(q3_levels, q3_levels.white, 0.5, smooth, edge, true));
    try testing.expectEqual(scale(q3_levels, 16 * 3000), greenEstimate(q3_levels, 3000, 0.5, smooth, smooth, true));
}

test "directional green scales curvature by the neutral and bounds large corrections" {
    const edge = Axis.init(3000, 3000, 30000);
    const peak = Axis.init(3000, 3000, 5900);
    const dip = Axis.init(3000, 3000, 6100);
    try testing.expect(greenEstimate(q3_levels, 3000, 0.001, peak, edge, true) < 65535);
    try testing.expectEqual(65535, greenEstimate(q3_levels, 3000, 0.001, Axis.init(3000, 3000, 5800), edge, true));
    try testing.expectEqual(0, greenEstimate(q3_levels, 3000, 0.001, dip, edge, true));
    const half = greenEstimate(q3_levels, 3000, 0.5, peak, edge, true);
    try testing.expect(half > greenEstimate(q3_levels, 3000, 1, peak, edge, true));
}

test "a resolved edge steers missing colour along either axis or diagonal" {
    const a = [3]u16{ 1000, 1000, 41000 };
    const b = [3]u16{ 41000, 41000, 1000 };
    const pair = [_][3]u16{ a, b };
    const v = average(q3_levels, wrap(&pair), test_neutral, 11000, 0, .{ 0, 1 });
    // A fixed slope gives 16000, direct interpolation gives 11000.
    try testing.expect(v > 11000 and v < 12000);
    try testing.expectEqual(v, average(q3_levels, wrap(&pair), test_neutral, 11000, 0, .{ 1, 0 }));
    const corners = [_][3]u16{ a, b, a, b };
    try testing.expectEqual(quantize(q3_levels, v), diagonal(q3_levels, wrap(&corners), test_neutral, .{ 0, 11000, 20000 }, 0, .{ 0, 1, 2, 3 }));
    try testing.expectEqual(16000, diagonal(q3_levels, wrap(&corners), test_neutral, .{ 0, 11000, 65535 }, 0, .{ 0, 1, 2, 3 }));
}

test "colour reversals, small jumps, clipping and extrapolation keep the neutral slope" {
    const a = [3]u32{ 1000, 1000, 41000 };
    const b = [3]u32{ 41000, 41000, 1000 };
    try testing.expectEqual(0, slopeCorrection(q3_levels, a, b, 11000, 2, test_neutral[2]));
    try testing.expectEqual(0, slopeCorrection(q3_levels, a, .{ 41000, 1100, 0 }, 1050, 0, 0.5));
    try testing.expectEqual(0, slopeCorrection(q3_levels, a, .{ 1100, 41000, 0 }, 11000, 0, 0.5));
    try testing.expectEqual(0, slopeCorrection(q3_levels, a, .{ 65535, 41000, 0 }, 11000, 0, 0.5));
    try testing.expectEqual(0, slopeCorrection(q3_levels, a, b, 42000, 0, 0.5));
    try testing.expectEqual(0, slopeCorrection(q3_levels, a, b, 500, 0, 0.5));
    try testing.expectEqual(0, slopeCorrection(q3_levels, a, b, 21000, 0, 0.5));
}

test "integer noise gate matches the original threshold for every RGB16 pair sum" {
    // At a fixed sum both tests are monotone in the absolute difference.
    // Check the nearest attainable differences on either side of the boundary.
    inline for (.{ q3_levels, zr_levels, Levels{ .black = 64, .white = 16314 } }) |levels| {
        for (0..2 * 65535 + 1) |sum| {
            const variance = 16 + @as(f64, @floatFromInt(sum)) * (65535.0 / @as(f64, @floatFromInt(levels.white - levels.black)));
            const threshold = 9 * variance;
            const edge = @min(sum, 2 * 65535 - sum, @as(usize, @intFromFloat(@sqrt(threshold))));
            for (edge -| 1..edge + 3) |delta| {
                if (sum < delta or sum + delta > 2 * 65535 or (sum + delta) % 2 != 0) continue;
                const a: u16 = @intCast((sum - delta) / 2);
                const b: u16 = @intCast((sum + delta) / 2);
                try testing.expectEqual(@as(f64, @floatFromInt(delta * delta)) > threshold, excessEnergy(levels, a, b) > 0);
            }
        }
    }
}

test "ZR 14-bit sites subtract 1008 and clamp under-black" {
    const raw = [_]u16{ 1007, 1008, 1009, 16383 };
    var rgb: [4][3]u16 = undefined;
    try demosaic(.of(&raw, 2, 2, 1008, 16383, test_neutral), wrap(&rgb));
    try testing.expectEqual(0, rgb[0][0]);
    try testing.expectEqual(0, rgb[1][1]);
    try testing.expectEqual(4, rgb[2][1]);
    try testing.expectEqual(65535, rgb[3][2]);
}

test "green follows a smooth quadratic until a high-contrast step crosses it" {
    // G(t) = 3000 + 100*t², with measured colour half of green.
    // Keep the perpendicular pair sum constant while changing its contrast.
    const smooth = Axis.init(3100, 3100, 3400);
    const flat = Axis.init(8000, 8000, 23000);
    const across = Axis.init(1000, 15000, 23000);
    const quadratic = greenEstimate(q3_levels, 1500, 0.5, smooth, flat, true);
    try testing.expectEqual(scale(q3_levels, 3000 * 16), quadratic);
    const green = greenEstimate(q3_levels, 1500, 0.5, smooth, across, true);
    try testing.expectEqual(green, greenEstimate(q3_levels, 1500, 0.5, across, smooth, true));
    try testing.expect(green > scale(q3_levels, 2900 * 16) and green < quadratic);
}

test "GR III uses the Ricoh black pedestal and DNG white" {
    const raw = [_]u16{ 64, 65, 8189, 16314 };
    var rgb: [4][3]u16 = undefined;
    try rggb(.of(&raw, 2, 2, 64, 16314, test_neutral), wrap(&rgb));
    try testing.expectEqual(0, rgb[0][0]);
    try testing.expectEqual(4, rgb[1][1]);
    try testing.expectEqual(32768, rgb[2][1]);
    try testing.expectEqual(65535, rgb[3][2]);
    try testing.expectError(error.InvalidSample, rggb(.of(&.{ 64, 65, 8189, 16315 }, 2, 2, 64, 16314, test_neutral), wrap(&rgb)));
}

test "GR III scales missing colours against the same DNG levels as measured sites" {
    const raw = [_]u16{ 511, 1512, 1512, 15355 };
    var rgb: [4][3]u16 = undefined;
    try rggb(.of(&raw, 2, 2, 512, 15355, test_neutral), wrap(&rgb));
    for (rgb) |pixel| try testing.expectEqual([3]u16{ 0, 4415, 65535 }, pixel);
    try testing.expectError(error.InvalidSample, rggb(.of(&.{ 511, 1512, 1512, 15356 }, 2, 2, 512, 15355, test_neutral), wrap(&rgb)));
}

test "a narrow stripe with constant colour differences has no alternating tint along its length" {
    try checkStripe(demosaic);
    try checkStripe(q3);
}

fn checkStripe(comptime reconstruct: anytype) !void {
    // A 1.5-pixel stripe covers one column fully and the next by half.
    // Moving it by one pixel exchanges red and blue sampling phases.
    const size = 16;
    var raw: [size * size]u16 = undefined;
    var rgb: [raw.len][3]u16 = undefined;
    for ([_]usize{ 1, size }) |along| {
        for (7..9) |start| {
            for (&raw, 0..) |*sample, i| {
                const x = i % size;
                const y = i / size;
                const across = if (along == 1) y else x;
                const green: u16 = if (across == start) 9600 else if (across == start + 1) 5600 else 1600;
                const channels = [3]u16{ green / 2 + 1200, green, green / 2 - 600 };
                sample.* = @intCast(q3_levels.black + channels[(x & 1) + (y & 1)]);
            }
            try reconstruct(.of(&raw, size, size, 512, 16383, .{ 0.5, 1, 0.5 }), wrap(&rgb));
            for (4..size - 4) |y| {
                for (4..size - 4) |x| {
                    const i = y * size + x;
                    const a = rgb[i];
                    const b = rgb[i - along];
                    for ([_]usize{ 0, 2 }) |c| {
                        const colour = @as(i32, a[c]) - b[c];
                        const green = @as(i32, a[1]) - b[1];
                        // Allow one sensor code of rounding at 2x gain.
                        try testing.expect(@abs(2 * colour - green) <= 8);
                    }
                }
            }
        }
    }
}

test "Q3 relative interpolation preserves RGGB measurements and transposes exactly" {
    const side = 13;
    var raw: [side * side]u16 = undefined;
    var transposed: [raw.len]u16 = undefined;
    var rgb: [raw.len][3]u16 = undefined;
    var rotated: [raw.len][3]u16 = undefined;
    for (&raw, 0..) |*v, i| {
        v.* = switch (i % 17) {
            0 => 1,
            1 => 512,
            2 => 16383,
            else => @intCast(1 + (i * 1237) % 16383),
        };
        transposed[(i % side) * side + i / side] = v.*;
    }
    try q3(.of(&raw, side, side, 512, 16383, test_neutral), wrap(&rgb));
    const original = rgb;
    for ([_]bool{ false, true }) |colour| {
        for ([_]u16{ 0, 800, 1600, 3200, 8000 }) |iso| {
            const settings = Q3Noise{ .iso = iso, .colour = colour };
            try q3Relative(.of(&raw, side, side, 512, 16383, test_neutral), wrap(&rgb), settings);
            try q3Relative(.of(&transposed, side, side, 512, 16383, test_neutral), wrap(&rotated), settings);
            var changed = false;
            for (rgb, 0..) |pixel, i| {
                const c = (i / side) % 2 + (i % side) % 2;
                try testing.expectEqual(scale(q3_levels, @as(i32, raw[i]) * 16), pixel[c]);
                try testing.expectEqual(pixel, rotated[(i % side) * side + i / side]);
                changed = changed or pixel[1] != original[i][1];
            }
            try testing.expectEqual(iso > 800, changed);
        }
    }
}

test "Q3 Colour retains negative red contributions only at missing sites" {
    const raw = [_]u16{ 384, 768 };
    const rgb = [_][3]u16{ .{ 0, 512, 0 }, .{ 1057, 512, 0 } };
    const levels = Levels{ .black = q3_levels.black, .relative = true };
    // Both green neighbours equal the centre. ISO therefore changes
    // only the contribution of the red sample 128 codes below black.
    for ([_]f64{ 0, 0.5, 1 }, [_]u16{ 529, 396, 264 }) |strength, expected| {
        const pair = Chroma{ .raw = &raw, .strength = strength };
        try testing.expectEqual(expected, relativePair(levels, pair, wrap(&rgb), test_neutral, 512, 0, 0, 1));
    }
}

test "Q3 flat competing axes and extrapolation tolerate a one-code change" {
    var raw: [81]u16 = @splat(1512);
    var rgb: [raw.len][3]u16 = undefined;
    raw[31] = 10512;
    raw[49] = 10512;
    try q3(.of(&raw, 9, 9, 512, 16383, test_neutral), wrap(&rgb));
    const original = rgb[40][1];
    try testing.expectEqual(scale(q3_levels, 16 * (5500 + 512)), original);
    raw[41] += 1;
    try q3(.of(&raw, 9, 9, 512, 16383, test_neutral), wrap(&rgb));
    try testing.expect(@abs(@as(i32, rgb[40][1]) - original) <= 5);
    raw[39] = 512;
    raw[41] = 514;
    try q3(.of(&raw, 9, 9, 512, 16383, test_neutral), wrap(&rgb));
    const shadow = rgb[40][1];
    raw[41] += 1;
    try q3(.of(&raw, 9, 9, 512, 16383, test_neutral), wrap(&rgb));
    try testing.expect(@abs(@as(i32, rgb[40][1]) - shadow) <= 5);

    for (&raw, 0..) |*code, i| {
        const x = i % 9;
        const y = i / 9;
        code.* = if ((x ^ y) & 1 == 0) 8512 else if (x == 5) 6512 else 4512;
    }
    try q3(.of(&raw, 9, 9, 512, 16383, test_neutral), wrap(&rgb));
    const red = rgb[41][0];
    raw[41] += 1;
    try q3(.of(&raw, 9, 9, 512, 16383, test_neutral), wrap(&rgb));
    try testing.expect(@abs(@as(i32, rgb[41][0]) - red) <= 16);
}

test "Q3 avoids a green discontinuity at sensor white" {
    var raw: [81]u16 = @splat(1512);
    var rgb: [raw.len][3]u16 = undefined;
    for ([_]usize{ 22, 38, 42, 58 }) |i| raw[i] = 2512;
    raw[40] = 16382;
    try q3(.of(&raw, 9, 9, 512, 16383, test_neutral), wrap(&rgb));
    const previous = rgb[40];
    raw[40] += 1;
    try q3(.of(&raw, 9, 9, 512, 16383, test_neutral), wrap(&rgb));
    try testing.expectEqual(65535, rgb[40][0]);
    for (1..3) |c| try testing.expect(@abs(@as(i32, rgb[40][c]) - previous[c]) < 160);
}

test "Q3 shadow fallback stays continuous as the measured colour approaches white" {
    var raw: [81]u16 = @splat(512);
    var rgb: [raw.len][3]u16 = undefined;
    for ([_]usize{ 22, 38, 42, 58 }) |i| raw[i] = 2512;
    raw[40] = 16135;
    try q3(.of(&raw, 9, 9, 512, 16383, test_neutral), wrap(&rgb));
    const green = rgb[40][1];
    raw[40] += 1;
    try q3(.of(&raw, 9, 9, 512, 16383, test_neutral), wrap(&rgb));
    try testing.expect(@abs(@as(i32, rgb[40][1]) - green) < 160);
}

test "Q3 red curvature floor preserves measured samples, blue sites and stronger corrections" {
    // Isolate the curvature floor on a tile without a diffusion interior.
    const side = 8;
    var raw: [side * side]u16 = @splat(3000);
    const r = 4 * side + 4;
    const b = 5 * side + 5;
    raw[r] += 150;
    raw[b] += 150;
    var original: [raw.len][3]u16 = undefined;
    var changed: [raw.len][3]u16 = undefined;
    for ([_]f64{ 0.43, 0.50, 0.55 }) |red| {
        const neutral = [3]f64{ red, 1, 0.43 };
        try q3Relative(.of(&raw, side, side, 512, 16383, neutral), wrap(&original), .{ .iso = 200 });
        try q3Relative(.of(&raw, side, side, 512, 16383, neutral), wrap(&changed), .{ .iso = 200, .low_iso_colour = true });
        if (red >= 0.5) {
            try std.testing.expectEqual(original, changed);
        } else {
            try std.testing.expect(changed[r][1] > original[r][1]);
            try std.testing.expectEqual(original[b][1], changed[b][1]);
            for (0..raw.len) |i| {
                const channel = (i % side & 1) + (i / side & 1);
                try std.testing.expectEqual(original[i][channel], changed[i][channel]);
            }
        }
    }
}

test "Q3 direction diffusion agrees across strip and worker seams" {
    const w = Directions.span + 11;
    const h = 249;
    var raw: [w * h]u16 = undefined;
    for (&raw, 0..) |*code, i| code.* = if (i % 29 == 0) 16383 else @intCast(1 + (i * 3571) % 16383);
    var expected: [raw.len][3]u16 = undefined;
    var actual: [raw.len][3]u16 = undefined;
    var frame = Frame{
        .levels = q3_levels,
        .raw = &raw,
        .width = w,
        .height = h,
        .output = wrap(&expected),
        .neutral = test_neutral,
        .noise = .{ .iso = 200, .low_iso_colour = true },
        .directions = .shared,
    };
    const levels = Levels{ .black = 512, .relative = true };
    greenStrip(levels, &frame, 0, h, 0, 16, true);
    greenStrip(levels, &frame, 0, h, 16, w, true);
    frame.output = wrap(&actual);
    frame.levels = levels;
    runPass(.green, &frame, true);
    try testing.expectEqualSlices([3]u16, &expected, &actual);
    greenStrip(levels, &frame, 0, h, 0, w, false);
    var changed = false;
    for (actual, expected, 0..) |base, pixel, i| {
        const x = i % w;
        const y = i / w;
        if (x < 4 or x + 4 >= w or y < 4 or y + 4 >= h or raw[i] == 16383)
            try testing.expectEqual(base, pixel);
        changed = changed or base[1] != pixel[1];
    }
    try testing.expect(changed);
}

test "Q3 direction weights preserve the centre estimates on both Bayer phases" {
    const levels = Levels{ .black = 512, .relative = true };
    const settings = Q3Noise{ .iso = 200, .low_iso_colour = true };
    var cache = std.mem.zeroes(Directions);
    for (4..6) |c| {
        // Separate the local estimates by 64 codes per unit of weight.
        // A neighbouring impulse can move the blend but cannot replace them.
        cache.ring[c % 5][c / 2 + 1] = .{ .h = 192 + 4096, .v = 192, .share = 0 };
        for (c - 2..c + 3) |y| {
            for (c - 2..c + 3) |x| {
                if ((x ^ y) & 1 != 0) continue;
                const weight: i32 = if (x == c and y == c) 20 else if ((x ^ c) & 1 == 1) 8 else if (x == c or y == c) 2 else 1;
                const site = &cache.ring[y % 5][x / 2 + 1];
                site.share = 1;
                try std.testing.expectEqual(scale(levels, 16 * (levels.black + 64 * weight)), cache.twice(levels, settings, c, c));
                site.share = 0;
            }
        }
    }
}

test "four saturated green neighbours keep green at white over a darker red site" {
    var raw: [64]u16 = @splat(65535);
    const centre = 4 * 8 + 4;
    raw[centre] = 58000;
    var out: [64][3]u16 = undefined;
    try rggb(.of(&raw, 8, 8, 0, 65535, @splat(1)), wrap(&out));
    try std.testing.expectEqual(65535, out[centre][1]);
    raw[centre + 1] -= 1;
    try rggb(.of(&raw, 8, 8, 0, 65535, @splat(1)), wrap(&out));
    try std.testing.expect(out[centre][1] < 65535);
}

test "full-scale Bayer neighbours preserve a white patch including the mirrored border" {
    const white: [64]u16 = @splat(65535);
    var out: [64][3]u16 = undefined;
    try rggb(.of(&white, 8, 8, 0, 65535, @splat(1)), wrap(&out));
    for (out) |rgb| try std.testing.expectEqual([3]u16{ 65535, 65535, 65535 }, rgb);
}

test "Bayer reconstruction preserves RGB16 across camera modes, phases and strip boundaries" {
    const Case = struct {
        levels: Levels,
        directions: DirectionMode = .local,
        noise: Q3Noise = .{},
        hash: u64,
    };
    const cases = [_]Case{
        // Q3, ZR (both passes), R6 III, α7 IV, 5D IV, GR III and iPhone mosaic.
        .{ .hash = 0x15ec416a114a3dc1, .levels = .{ .black = 512, .relative = true }, .directions = .shared, .noise = .{ .iso = 1600, .colour = true, .low_iso_colour = true } },
        .{ .hash = 0xd7d783af3e044117, .levels = zr_levels },
        .{ .hash = 0x5d0c987c1b47ca79, .levels = .{ .black = 1008, .relative = true }, .directions = .shared },
        .{ .hash = 0x6af14ee107fa2251, .levels = .{ .black = 512, .white = 13995, .relative = true, .allow_zero = true } },
        .{ .hash = 0xbe9c35a120519aff, .levels = .{ .black = 512, .white = 16380, .allow_zero = true } },
        .{ .hash = 0xf31b6f0c01642022, .levels = .{ .black = 2048, .relative = true } },
        .{ .hash = 0xd035530e5b370fb, .levels = .{ .black = 64, .white = 16314, .allow_zero = true, .edge_green = true, .profile_green = true } },
        .{ .hash = 0x667949692a52ec63, .levels = .{ .black = 0, .white = 65535, .allow_zero = true } },
    };
    const w = 523;
    const h = 257;
    const raw = try testing.allocator.alloc(u16, w * (h + 1) + 1);
    defer testing.allocator.free(raw);
    const rgb = try testing.allocator.alloc([3]u16, raw.len);
    defer testing.allocator.free(rgb);
    for (cases) |case| {
        const levels = case.levels;
        const white: u16 = @intCast(levels.white);
        const black: u16 = @intCast(levels.black);
        for (raw, 0..) |*sample, i| sample.* = switch (i % 23) {
            0 => if (levels.allow_zero) 0 else 1,
            1 => black,
            2 => white,
            3 => white - 1,
            else => @intCast(1 + (i * 3571) % white),
        };
        for ([_]bool{ false, true }) |parallel| {
            var digest = std.hash.Wyhash.init(0);
            // The two heights request three and five jobs, or one in serial.
            for ([_]usize{ 129, h }) |height| {
                for (0..4) |phase| {
                    // Move the scene by one row and/or column under the fixed RGGB grid.
                    const start = (phase / 2) * w + phase % 2;
                    const size = w * height;
                    const frame = Frame{
                        .levels = levels,
                        .raw = raw[start..][0..size],
                        .width = w,
                        .height = height,
                        .output = wrap(rgb[0..size]),
                        .neutral = .{ 0.431, 1, 0.617 },
                        .noise = case.noise,
                        .directions = case.directions,
                    };
                    runPass(.green, &frame, parallel);
                    runPass(.colour, &frame, parallel);
                    digest.update(std.mem.sliceAsBytes(frame.output));
                }
            }
            try testing.expectEqual(case.hash, digest.final());
        }
    }
}

test "Metal reconstruction matches Zig across sensor levels and interpolation modes" {
    if (comptime @import("builtin").os.tag != .macos) return error.SkipZigTest;
    try std.testing.expect(@import("preview.zig").sg_metal_available());
    try compareMetal(67, 265);
    try compareMetal(2, 2);
    try compareMetal(8193, 5);
}

fn compareMetal(width: usize, height: usize) !void {
    const allocator = std.heap.page_allocator;
    // A decoder may skip optical black rows before the active mosaic.
    const storage = try allocator.alloc(u16, width * height + 2);
    defer allocator.free(storage);
    const raw = storage[2..];
    const reference = try allocator.alloc([3]u16, raw.len);
    defer allocator.free(reference);
    const output = try allocator.alloc([3]u16, raw.len);
    defer allocator.free(output);

    const layouts = [_]Levels{
        q3_levels,                                                                   zr_levels,
        .{ .black = 512, .relative = true },                                         .{ .black = 1008, .relative = true },
        .{ .black = 2048, .white = 14351, .relative = true },                        .{ .black = 64, .white = 16314, .edge_green = true },
        .{ .black = 64, .white = 16314, .edge_green = true, .profile_green = true }, .{ .black = 0, .white = 65535 },
    };
    for (layouts) |plain| for ([_]Scale{ .{}, .rebuilt }, [_]u32{ 8, 256 }) |light, tolerance| {
        // Bent, the processor reads its neighbours back in steps of eight,
        // and a steep ratio of colour to green magnifies half a step.
        var levels = plain;
        levels.light = light;
        const white: usize = @intCast(levels.top());
        for (raw, 0..) |*sample, i| {
            sample.* = light.close(@intCast(switch (i % 53) {
                0 => white,
                1 => 0,
                else => (i * 1543 + i / width * 75) % white,
            })).stored;
        }
        if (width >= 5 and height >= 5) {
            const i = 2 * width + 2;
            for ([_]usize{ i - width, i + width, i - 1, i + 1 }) |j| raw[j] = light.close(@intCast(white)).stored;
        }
        for ([_]DirectionMode{ .local, .shared }) |mode| {
            const frame = Frame{
                .levels = levels,
                .raw = raw,
                .width = width,
                .height = height,
                .output = wrap(reference),
                .neutral = .{ 0.42, 1, 0.63 },
                .noise = if (mode == .shared) .{ .low_iso_colour = levels.black == 512 } else .{ .iso = 3200, .colour = true },
                .directions = mode,
            };
            runPass(.green, &frame, false);
            runPass(.colour, &frame, false);
            var gpu = frame;
            gpu.output = wrap(output);
            try reconstructMetal(&gpu);
            if (width >= 5 and height >= 5) {
                const most = light.close(light.limit()).stored;
                try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(most)), @as(f32, @floatFromInt(reference[2 * width + 2][1])), 1);
                try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(most)), @as(f32, @floatFromInt(output[2 * width + 2][1])), 1);
            }
            for (reference, output, 0..) |expected, actual, i| {
                const measured = (i % width & 1) + (i / width & 1);
                try std.testing.expectEqual(expected[measured], actual[measured]);
                for (wrap(expected), wrap(actual)) |a, b| try std.testing.expect(apart(light.open(a), light.open(b)) <= tolerance);
            }
        }
    };
}

test "noisy measured green follows nearby greens at Noise zero, except beside clipped light" {
    const t = std.testing;
    const w = 128;
    const allocator = std.heap.page_allocator;
    const raw = try allocator.alloc(u16, w * w);
    defer allocator.free(raw);
    const rgb = try allocator.alloc(Camera, raw.len);
    defer allocator.free(rgb);
    const i = 64 * w + 65;
    var random = std.Random.DefaultPrng.init(12);
    for (raw, 0..) |*v, k| v.* = @intCast(2400 + 12 * (k % w) + random.random().uintLessThan(u16, 900));
    const dark = 33 * w + 32;
    raw[dark] = 400;
    for ([_]usize{ dark - w - 1, dark - w + 1, dark + w - 1, dark + w + 1 }) |j| raw[j] = 500;
    raw[i] = 3512;
    for ([_]usize{ i - w - 1, i - w + 1, i + w - 1, i + w + 1 }) |j| raw[j] = 3712;
    for ([_]bool{ false, true }) |clipped| {
        if (clipped) raw[i + w + 1] = 16896;
        var grid = @import("raw_shadows.zig").Grid{};
        defer grid.deinit(t.allocator);
        const m = try Mosaic.init(t.allocator, raw, w, w, 512, 16896, @splat(1), &grid);
        for ([_]bool{ false, true }) |metal| {
            if (metal) {
                if (comptime @import("builtin").os.tag != .macos) continue;
                try reconstructMetal(&.{
                    .levels = .{ .black = m.black, .white = m.white, .light = m.scale },
                    .raw = raw,
                    .width = w,
                    .height = w,
                    .output = rgb,
                    .neutral = m.neutral,
                    .noise = .{},
                    .green = .of(m),
                });
            } else try rggb(m, rgb);
            restore(m, rgb, @splat(m.black), null);
            try t.expectEqual(@as(u16, if (clipped) 11999 else 12120), rgb[i][1].stored);
            try t.expectEqual(@as(u16, 0), rgb[dark][1].stored);
        }
        try t.expectEqual(@as(u16, 3512), raw[i]);
        var quiet = m;
        quiet.original.?.noise = .{ .a = @splat(1e-5), .b = @splat(1e-8) };
        try rggb(quiet, rgb);
        restore(quiet, rgb, @splat(m.black), null);
        try t.expectEqual(@as(u16, 11999), rgb[i][1].stored);
    }
}
