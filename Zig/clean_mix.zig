//! Noise on a photo with a Bayer mosaic mixes two frames. One is developed
//! from the mosaic as it is, the other from the cleaned mosaic. The mix is
//! made in square roots, where noise is about as strong in dark as in
//! bright areas. In plain light the grain above black turns into flecks.
const std = @import("std");

/// What is left of the untouched frame at Noise 0, 25, 50, 75 and 100.
/// The middle three won the blind vote.
pub const shares = [5]f32{ 1, 0.51, 0.35, 0.18, 0.08 };

/// Straight lines between the five. Noise from the slider and all masks
/// together comes in here, so it can lie outside 0 to 100.
pub fn share(noise: f32) f32 {
    const at = std.math.clamp(noise, 0, 100) / 25;
    const low: usize = @min(@as(usize, @intFromFloat(at)), shares.len - 2);
    return std.math.lerp(shares[low], shares[low + 1], at - @as(f32, @floatFromInt(low)));
}

/// One channel of one pixel, in light.
pub fn mix(untouched: f32, clean: f32, left: f32) f32 {
    const root = left * @sqrt(untouched) + (1 - left) * @sqrt(clean);
    return root * root;
}

const raw = @import("raw_develop.zig");
const sample = @import("sample.zig");
const chroma = @import("raw_chroma.zig");
const masks_ = @import("masks.zig");
const pages = @import("pages.zig");
const Curve = @import("raw_preview.zig").Curve;
const strips = @import("develop.zig").strips;
const stripCount = @import("develop.zig").stripCount;
const macos = @import("builtin").os.tag == .macos;
const tests = @import("builtin").is_test;
const Camera = sample.Camera;
const Linear = [3]f32;

/// Noise and its masks, and Colour Noise for the frame that comes in.
pub const Mix = extern struct {
    /// From sg_raw_clean, on the same photo. Null leaves only Colour Noise.
    clean: ?*const raw.Prepared = null,
    amount: f32 = 0,
    masks: ?*masks_.Set = null,
    colour: f32 = 0,
    detail: f32 = 50,
    smoothness: f32 = 50,

    /// Where a section lies on the sensor.
    pub const Area = struct { x: usize, y: usize, w: usize, h: usize };

    pub fn valid(self: Mix) bool {
        for ([_]f32{ self.amount, self.colour, self.detail, self.smoothness }) |value| if (!(value >= 0 and value <= 100)) return false;
        return true;
    }

    pub fn settings(self: Mix) @import("develop.zig").Settings {
        return .{ .chroma = self.colour, .chroma_detail = self.detail, .smoothness = self.smoothness };
    }

    /// Colour Noise as both frames get it. Only the cut at black differs.
    pub fn filter(self: Mix, frame: *const raw.Prepared) ?chroma.Filter {
        const cal = if (frame.chroma_calibration) |*v| v else return null;
        const w, const h = frame.rotation.size(frame.width, frame.height);
        return cal.parameters(w, h, &self.settings());
    }

    /// `pixels` hold the untouched frame, all of it or one area.
    pub fn into(self: Mix, gpa: std.mem.Allocator, frame: raw.Prepared, pixels: []Camera, area: ?Area) !void {
        const quiet = self.clean orelse return;
        const w, const h = frame.rotation.size(frame.width, frame.height);
        const all = area orelse Area{ .x = 0, .y = 0, .w = w, .h = h };
        if (comptime macos) {
            if (!tests or quiet.colour.buffer != null)
                return @import("preview.zig").mixCamera(self, quiet, frame, pixels, all);
        }
        if (self.masks) |set| try set.prepare(frame.width, frame.height);
        const plane = if (quiet.chroma_calibration) |*cal| try chroma.apply(gpa, quiet.colour.storage[0 .. w * h], frame.colour.scale, w, cal, &self.settings(), null) else null;
        defer if (plane) |own| pages.discard(gpa, own);
        strips(&Codes{ .mix = self, .frame = &frame, .area = all, .stride = w, .pixels = pixels, .clean = plane orelse quiet.colour.storage }, all.h, stripCount(all.w, all.h), Codes.rows);
    }
};

const RGB = @Vector(3, f32);

fn dot(a: RGB, b: RGB) f32 {
    return @reduce(.Add, a * b);
}

fn splat(x: f32) RGB {
    return @splat(x);
}

fn rise(low: f32, high: f32, x: f32) f32 {
    return @import("raw_shadows.zig").smooth((x - low) / (high - low));
}

/// The colour of an 8 x 8 cell can spread over a sharp edge. Fit each
/// channel to light on the cleaned mosaic's two axes, half a cell and
/// nearly a cell away. Include the centre so thin lines have a vote.
/// Keep the mixed light, including its grain. See edgeColour in Metal.
fn edgeColour(clean: []const Camera, scale: sample.Scale, f: *const chroma.Filter, i: usize, colour: RGB, left: f32) RGB {
    const centre: RGB = @floatFromInt(scale.openRgb(clean[i]));
    const y = dot(centre, f.weights);
    var sum = centre;
    var product = centre * splat(y);
    var low = y;
    var high = y;
    for ([_]usize{ 4, 7, 4 * f.stride, 7 * f.stride }) |d| {
        const a: RGB = @floatFromInt(scale.openRgb(clean[i - d]));
        const b: RGB = @floatFromInt(scale.openRgb(clean[i + d]));
        const u = dot(a, f.weights);
        const v = dot(b, f.weights);
        low = @min(low, u, v);
        high = @max(high, u, v);
        sum += a + b;
        product += a * splat(u) + b * splat(v);
    }
    const span = high - low;
    const level = dot(colour, f.weights);
    if (low <= 0.08 * high or span <= 0.28 * high or level <= 0) return colour;

    const mean = sum / splat(9);
    // A blue light can have very little camera Y. The fit then pulls
    // individual pixels to grey. Fade in only on red edges, using the
    // whole neighbourhood so white lettering gets the same correction.
    const balanced = mean * @as(RGB, f.gain);
    const red = rise(0, 0.1, 1 - @max(balanced[1], balanced[2]) / @max(1, balanced[0]));
    if (red == 0) return colour;
    const m = dot(mean, f.weights);
    const cov = product - sum * splat(m);
    const slope = cov / splat(@max(1, dot(cov, f.weights)));
    const same = mean + splat(y - m) * slope;
    var target = same * splat(level / @max(1, dot(same, f.weights)));

    // The predicted colours at opposite ends must differ even after
    // dividing out the light. Ignore deep blacks and steps within noise.
    const edge = rise(0.28, 0.60, span / high);
    const support = rise(2, 5, span / @sqrt(1 + f.read[1] + f.shot[1] * high));
    const d = (mean - splat(m) * slope) * @as(RGB, f.gain) * splat(span / (high * low));
    const trust = rise(0.08, 0.23, low / high) * rise(0.15, 0.7, dot(d, d));
    // Zero untouched light occurs only at Fit's extrapolated endpoint.
    // Three samples of a saturating correction (0, 1, 1) give a parabola
    // peaking at 9/8. Scale down that endpoint to limit the overshoot.
    const weight = if (left == 0) @as(f32, 8.0 / 9.0) else @min(1, 2.1 * (1 - left));
    const amount = weight * f.strength * edge * support * trust * red;

    // Only grow along the existing hue. Otherwise dark reds turn purple.
    const axis = colour - splat(level) * @as(RGB, f.neutral);
    const gain = dot(target - colour, axis) / @max(1, dot(axis, axis));
    if (gain > 0) {
        // At a high signal to noise ratio the measured colour is reliable.
        // Boosting it here leaves coloured specks beside highlights.
        const signal = level / @sqrt(1 + f.read[1] + f.shot[1] * level);
        target = colour + axis * splat(@min(gain, 1) * (1 - rise(6, 8, signal)));
    } else if (y < m or gain < -1) {
        // Stop at neutral. Crossing grey leaves a green rim beside red.
        target = colour + axis * splat(@max(-1, gain));
    }
    if (@reduce(.Max, target) > @as(f32, @floatFromInt(scale.limit())) or @reduce(.Min, target) < 0) return colour;
    return colour + (target - colour) * splat(amount);
}

/// The all-clean end of the three stages. The middle uses the ordinary mix.
pub fn cleanEdges(frame: *const raw.Prepared, pixels: []Camera, f: chroma.Filter) void {
    if (f.width <= 14 or f.height <= 14) return;
    const scale = frame.colour.scale;
    for (7..f.height - 7) |y| for (7..f.width - 7) |x| {
        const i = y * f.stride + x;
        const colour = edgeColour(frame.colour.storage, scale, &f, i, @floatFromInt(scale.openRgb(pixels[i])), 0);
        inline for (0..3) |c| pixels[i][c] = scale.round(colour[c]);
    };
}

const Codes = struct {
    mix: Mix,
    frame: *const raw.Prepared,
    area: Mix.Area,
    stride: usize,
    pixels: []Camera,
    clean: []const Camera,

    fn rows(self: *const Codes, first: usize, end: usize) void {
        const scale = self.frame.colour.scale;
        const quiet = self.mix.clean.?;
        const filter = if (quiet.chroma_calibration != null and quiet.chroma_calibration.?.high) self.mix.filter(self.frame) else null;
        const height = self.frame.width * self.frame.height / self.stride;
        for (first..end) |y| for (0..self.area.w) |x| {
            const col = x + self.area.x;
            const row = y + self.area.y;
            var noise = self.mix.amount;
            if (self.mix.masks) |set| {
                const at = self.frame.rotation.index(col, row, self.stride, self.frame.width * self.frame.height / self.stride);
                noise += set.frame.delta("noise", at);
            }
            const left = share(noise);
            if (left == 1) continue;
            const pixel = &self.pixels[y * self.area.w + x];
            const i = row * self.stride + col;
            var colour: RGB = undefined;
            inline for (pixel, self.clean[i], 0..) |v, q, c|
                colour[c] = mix(@floatFromInt(scale.open(v)), @floatFromInt(scale.open(q)), left);
            if (filter) |*f| {
                if (col >= 7 and row >= 7 and col + 7 < self.stride and row + 7 < height)
                    colour = edgeColour(quiet.colour.storage, scale, f, i, colour, left);
            }
            inline for (pixel, 0..) |*v, c| v.* = scale.round(colour[c]);
        };
    }
};

pub const Copy = struct {
    from: []const Camera,
    to: []Camera,
    pub fn run(self: Copy, first: usize, end: usize) void {
        @memcpy(self.to[first..end], self.from[first..end]);
    }
};

/// Three reduced frames, one after the other: Noise 0, the first of the
/// voted settings, and nothing left of the untouched frame. A mean of mixes
/// is a parabola in the share before the small correction at colour edges.
pub const Stages = struct {
    /// The setting in the middle.
    pub const middle = 25;
    const half = shares[1];
    averages: []Linear,
    curves: [3]?Curve,

    pub fn init(gpa: std.mem.Allocator, frames: [3]raw.Prepared) !*Stages {
        const count = frames[0].colour.averages.len;
        const self = try gpa.create(Stages);
        errdefer gpa.destroy(self);
        self.averages = try pages.buffer(gpa, Linear, 3 * count);
        for (frames, &self.curves, 0..) |frame, *curve_, i| {
            @memcpy(self.averages[i * count ..][0..count], frame.colour.averages);
            curve_.* = if (frame.noise_curve) |found| found.* else null;
        }
        return self;
    }

    pub fn deinit(self: *Stages, gpa: std.mem.Allocator) void {
        pages.discard(gpa, self.averages);
        gpa.destroy(self);
    }

    pub fn weights(left: f32) [3]f32 {
        return .{ left * (left - half) / (1 - half), left * (1 - left) / (half * (1 - half)), (1 - left) * (half - left) / half };
    }

    pub fn mix(self: *const Stages, frame: raw.Prepared, amount: f32, masks: ?*masks_.Set, out: []Linear) !void {
        if (comptime macos) {
            if (!tests) return @import("preview.zig").mixStages(self, frame, amount, masks, out);
        }
        return self.onProcessor(frame, amount, masks, out);
    }

    pub fn onProcessor(self: *const Stages, frame: raw.Prepared, amount: f32, masks: ?*masks_.Set, out: []Linear) !void {
        if (masks) |set| try set.prepare(frame.width, frame.height);
        const Rows = struct {
            stages: *const Stages,
            frame: raw.Prepared,
            amount: f32,
            masks: ?*masks_.Set,
            out: []Linear,
            fn run(job: *const @This(), first: usize, end: usize) void {
                const count = job.out.len;
                const w = job.frame.width;
                for (first..end) |y| for (0..w) |x| {
                    const noise = job.amount + if (job.masks) |set| set.frame.delta("noise", y * w + x) else 0;
                    const i = job.frame.sensorIndex(x, y);
                    const left = share(noise);
                    const part = weights(left);
                    for (0..3) |c| job.out[i][c] = if (left == 1) job.stages.averages[i][c] else @max(0, part[0] * job.stages.averages[i][c] + part[1] * job.stages.averages[count + i][c] + part[2] * job.stages.averages[2 * count + i][c]);
                };
            }
        };
        strips(&Rows{ .stages = self, .frame = frame, .amount = amount, .masks = masks, .out = out }, frame.height, stripCount(frame.width, frame.height), Rows.run);
    }

    /// The spread left at this setting follows the same parabola closely.
    pub fn curve(self: *const Stages, gpa: std.mem.Allocator, amount: f32) !?*Curve {
        const part = weights(share(amount));
        for (self.curves) |found| if (found == null) return null;
        const result = try gpa.create(Curve);
        result.* = self.curves[0].?;
        for (&result.buckets, self.curves[1].?.buckets, self.curves[2].?.buckets) |*a, b, c| {
            const count = a.count;
            var sum: @TypeOf(a.cov) = @splat(0);
            for ([3]@TypeOf(b){ a.*, b, c }, part) |bucket, weight| {
                if (bucket.count > 0) sum += bucket.cov * @as(@TypeOf(sum), @splat(weight / bucket.count));
            }
            inline for (0..3) |k| sum[k] = @max(0, sum[k]);
            a.cov = sum * @as(@TypeOf(sum), @splat(count));
        }
        return result;
    }
};

const testing = std.testing;

test "Noise leaves the voted share of the untouched frame" {
    for ([_][2]f32{ .{ 0, 1 }, .{ 1, 0.9804 }, .{ 12.5, 0.755 }, .{ 25, 0.51 }, .{ 50, 0.35 }, .{ 60, 0.282 }, .{ 75, 0.18 }, .{ 100, 0.08 }, .{ -40, 1 }, .{ 180, 0.08 } }) |row|
        try testing.expectApproxEqAbs(row[1], share(row[0]), 1e-6);
}

const difference = @import("colour_difference.zig");
const Mosaic = @import("mosaic.zig").Mosaic;
const wrap = @import("sample.zig").wrap;

test "the first step of Noise can't be seen at ISO 102,400" {
    const side = 256;
    const black = 512;
    const white = 16383;
    const neutral = [3]f64{ 0.5, 1, 0.6 };
    // The 5D Mark IV at its highest ISO, and greens that sit apart by 2%.
    const noise = @import("raw_noise.zig").measured(.canon5d4, 102400).?;
    const codes = try testing.allocator.alloc(u16, 2 * side * side);
    defer testing.allocator.free(codes);
    const frames = try testing.allocator.alloc([3]u16, 2 * side * side);
    defer testing.allocator.free(frames);
    var random = std.Random.DefaultPrng.init(4);
    for (0..side) |y| for (0..side) |x| {
        // Eight tones from near black up, in grey, skin, leaf and sky, with an edge between any two.
        const tone = std.math.pow(f64, 0.62, @floatFromInt(x / 32));
        const colour = ([4][3]f64{ .{ 1, 1, 1 }, .{ 1, 0.62, 0.45 }, .{ 0.4, 0.7, 0.2 }, .{ 0.35, 0.6, 1 } })[y / 64];
        const channel = (x & 1) + (y & 1);
        const light = 0.8 * tone * colour[channel] * neutral[channel];
        const level = if (channel == 1) light * (if (y & 1 == 0) @as(f64, 0.99) else 1.01) else light;
        const sigma = @sqrt(noise.a[channel] * level + noise.b[channel]);
        for ([_]f64{ level + sigma * random.random().floatNorm(f64), light }, 0..) |value, frame|
            codes[(frame * side + y) * side + x] = @intFromFloat(std.math.clamp(@round(black + value * (white - black)), 0, white));
    };
    for (0..2) |frame| {
        const area = side * side;
        const mosaic = Mosaic.of(codes[frame * area ..][0..area], side, side, black, white, neutral);
        try @import("bayer.zig").rggb(mosaic, wrap(frames[frame * area ..][0..area]));
    }
    var seen: [side * side]f64 = undefined;
    for (&seen, frames[0 .. side * side], frames[side * side ..]) |*out, untouched, clean| {
        var before: [3]f64 = undefined;
        var after: [3]f64 = undefined;
        for (0..3) |c| {
            const n = @as(f32, @floatFromInt(untouched[c])) / 65535;
            const d = @as(f32, @floatFromInt(clean[c])) / 65535;
            before[c] = n;
            after[c] = mix(n, d, share(1));
        }
        out.* = difference.between(difference.lab(before), difference.lab(after));
    }
    std.mem.sort(f64, &seen, {}, std.sort.asc(f64));
    try testing.expect(seen[seen.len * 999 / 1000] < 1);
}

test "removing a red fringe from a dark pixel stops at grey" {
    const cal = chroma.Calibration.init(.{ .a = @splat(0.001), .b = @splat(0.00001) }, @splat(1.0 / 3.0), @splat(1), 6400).?;
    const filter = cal.parameters(15, 15, &.{ .chroma = 25 }).?;
    const scale = sample.Scale{};
    var clean: [15 * 15]Camera = undefined;
    for (&clean, 0..) |*pixel, i|
        pixel.* = scale.closeRgb(if (i % 15 < 8) .{ 3000, 7500, 7500 } else .{ 36000, 12000, 12000 });
    const colour = edgeColour(&clean, scale, &filter, 7 * 15 + 7, .{ 8000, 5000, 5000 }, share(50));
    try std.testing.expect(colour[0] >= colour[1] and colour[0] - colour[1] < 100);
}

test "the red edge correction leaves a blue light alone" {
    const cal = chroma.Calibration.init(.{ .a = @splat(0.001), .b = @splat(0.00001) }, @splat(1.0 / 3.0), @splat(1), 6400).?;
    const filter = cal.parameters(15, 15, &.{ .chroma = 25 }).?;
    const scale = sample.Scale{};
    var clean: [15 * 15]Camera = undefined;
    for (&clean, 0..) |*pixel, i|
        pixel.* = scale.closeRgb(if (i % 15 < 8) .{ 6000, 6000, 6000 } else .{ 12000, 12000, 36000 });
    const blue = RGB{ 5000, 5000, 8000 };
    try std.testing.expectEqual(blue, edgeColour(&clean, scale, &filter, 7 * 15 + 7, blue, share(50)));
}
