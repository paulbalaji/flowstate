//! Camera noise before white balance. Signal is black-subtracted and
//! normalised to sensor white. Variance is in squared normalised units.
const std = @import("std");
const Body = @import("camera_profiles.zig").Body;
const RGB = [3]f64;
const Camera = @import("sample.zig").Camera;
const Scale = @import("sample.zig").Scale;
const wrap = @import("sample.zig").wrap;
const Repairs = @import("mosaic.zig").Repairs;
const Mosaic = @import("mosaic.zig").Mosaic;

pub const Model = struct {
    a: RGB,
    b: RGB,
    /// Share of the lift at black that interpolation leaves in the frame.
    lift: RGB = @splat(1),

    pub fn variance(self: Model, signal: RGB) RGB {
        var v: RGB = undefined;
        for (&v, self.a, self.b, signal) |*out, a, b, x| out.* = a * @max(0, x) + b;
        return v;
    }

    /// Express the model in the new signal units. For an area average,
    /// weight_power is the sum of the squared normalised sample weights.
    pub fn scaled(self: Model, gains: RGB, weight_power: f64) Model {
        var result = self;
        for (&result.a, &result.b, gains) |*a, *b, gain| {
            a.* *= gain * weight_power;
            b.* *= gain * gain * weight_power;
        }
        return result;
    }
};

pub const minimum_measured_iso = 1600;

// The first ISO is the lower limit. Later entries specify the top
// of a one-stop transition to another conversion gain.
pub const Gain = struct {
    iso: u32,
    a: RGB,
    b: RGB,

    fn model(self: Gain) Model {
        return .{ .a = self.a, .b = self.b };
    }
};

// Median fits to public mosaics, expressed at ISO 3200. Fit diagonal
// differences on each colour plane against the block mean. Exclude clips
// and use the lower 30th percentile within each signal band to limit
// texture. Shot noise scales with gain, read variance with gain squared.
// Do not extrapolate down into unmeasured conversion gain modes.
pub fn measured(body: Body, iso: u32) ?Model {
    const gains = @import("camera_profiles.zig").cameras.get(body).gains;
    if (gains.len == 0 or iso < gains[0].iso) return null;
    var current = gains[0];
    for (gains[1..]) |next| {
        if (iso <= next.iso) return between(iso, next.iso, current.model(), next.model());
        current = next;
    }
    return atGain(current.model(), iso);
}

// Invert the Q3 shot-noise curve for interpolation only. A textured
// channel can bias the fit, so use the median and require agreement.
pub fn q3Iso(model: ?Model) u32 {
    const fit = model orelse return 0;
    const transition = @import("camera_profiles.zig").cameras.get(.q3).gains[1].iso;
    const lower = measured(.q3, transition / 2).?.a;
    const upper = measured(.q3, transition).?.a;
    var estimates: [3]f64 = undefined;
    for (&estimates, fit.a, lower, upper) |*iso, a, lo, hi| {
        const scale: f64 = @floatFromInt(transition);
        iso.* = scale * if (a <= lo) 0.5 * a / lo else if (a >= hi) a / hi else 0.5 + 0.5 * (a - lo) / (hi - lo);
        if (!(iso.* > 0) or !std.math.isFinite(iso.*)) return 0;
    }
    std.mem.sortUnstable(f64, &estimates, {}, std.sort.asc(f64));
    if (estimates[2] > 2 * estimates[0]) return 0;
    return @intFromFloat(@round(std.math.clamp(estimates[1], 100, 100000)));
}

test "Q3 infers gain from the mosaic on both sides of the gain transition" {
    for ([_]u32{ 1600, 6400, 12500, 20000, 25000, 50000 }) |iso|
        try std.testing.expectEqual(iso, q3Iso(measured(.q3, iso)));
    var disputed = measured(.q3, 25000).?;
    disputed.a[0] = 0;
    try std.testing.expectEqual(0, q3Iso(disputed));
    try std.testing.expectEqual(0, q3Iso(null));
}

fn atGain(reference: Model, iso: u32) Model {
    return reference.scaled(@splat(@as(f64, @floatFromInt(iso)) / 3200), 1);
}

// The two measurements are one stop apart. Interpolate variance in
// sensor units so a change of gain cannot make the shadows quieter.
fn between(iso: u32, upper: u32, low: Model, high: Model) Model {
    const lower = upper / 2;
    if (iso <= lower) return atGain(low, iso);
    if (iso >= upper) return atGain(high, iso);
    const left = atGain(low, lower);
    const right = atGain(high, upper);
    const t = @as(f64, @floatFromInt(iso - lower)) / @as(f64, @floatFromInt(upper - lower));
    var result = Model{ .a = undefined, .b = undefined };
    for (0..3) |c| {
        result.a[c] = std.math.lerp(left.a[c], right.a[c], t);
        result.b[c] = std.math.lerp(left.b[c], right.b[c], t);
    }
    return result;
}

test "white balance and two-pixel reduction predict the variance of all independent sign pairs" {
    const model = measured(.q3, 6400).?;
    const signal = RGB{ 0.01, 0.04, 0.02 };
    const gains = RGB{ 2, 1, 1.5 };
    const v = model.variance(signal);
    const expected = model.scaled(gains, 0.5).variance(.{ 0.02, 0.04, 0.03 });
    for (gains, 0..) |gain, c| {
        const noise = @sqrt(v[c]);
        var sum: f64 = 0;
        for ([_]f64{ -noise, noise }) |x| {
            for ([_]f64{ -noise, noise }) |y| {
                const pixel = ((signal[c] + x) + (signal[c] + y)) * gain / 2;
                const diff = pixel - signal[c] * gain;
                sum += diff * diff;
            }
        }
        try std.testing.expectApproxEqRel(expected[c], sum / 4, 1e-10);
    }
}

const dng = @import("dng_warp.zig");

/// NoiseProfile lists (shot, read) once or in DNG colour plane order.
pub fn fromDng(raw: dng.Ifd) !?Model {
    const tag = raw.find(51041) orelse return null;
    const n = dng.word(tag[4..], raw.order);
    if (n != 2 and n != 6) return error.UnsupportedDng;
    const bytes = try raw.read(51041, 12, n);
    var model = Model{ .a = undefined, .b = undefined };
    for (&model.a, &model.b, 0..) |*a, *b, c| {
        const pair = bytes[if (n == 2) 0 else 16 * c..];
        a.* = @bitCast(std.mem.readInt(u64, pair[0..8], raw.order));
        b.* = @bitCast(std.mem.readInt(u64, pair[8..16], raw.order));
        if (!(a.* >= 0 and b.* >= 0 and std.math.isFinite(a.* + b.*))) return error.UnsupportedDng;
    }
    return model;
}

test "NoiseProfile distinguishes three planes, a shared pair and malformed metadata" {
    inline for (.{ std.lang.Endian.little, std.lang.Endian.big }) |order| {
        var data: [74]u8 = @splat(0);
        std.mem.writeInt(u16, data[8..10], 1, order);
        dng.field(&data, 10, order, 51041, 12, 6, 26);
        for ([_]f64{ 0.125, 0.0, 0.25, 0.0625, 0.5, 0.03125 }, 0..) |x, i|
            std.mem.writeInt(u64, data[26 + i * 8 ..][0..8], @bitCast(x), order);
        const raw = try dng.Ifd.init(&data, order, 8);
        try std.testing.expectEqual(RGB{ 0.0625, 0.1875, 0.28125 }, (try fromDng(raw)).?.variance(@splat(0.5)));
        dng.field(&data, 10, order, 51041, 12, 4, 26);
        try std.testing.expectError(error.UnsupportedDng, fromDng(raw));
        dng.field(&data, 10, order, 51041, 12, 2, 26);
        try std.testing.expectEqual(RGB{ 0.0625, 0.0625, 0.0625 }, (try fromDng(raw)).?.variance(@splat(0.5)));
        std.mem.writeInt(u64, data[34..42], @bitCast(std.math.nan(f64)), order);
        try std.testing.expectError(error.UnsupportedDng, fromDng(raw));
    }
}

/// What black does to a mean and a variance. Nothing is stored below it,
/// so noise there only counts upwards and dark colours drift towards the
/// channel with the most noise. Light arrives in whole electrons of size
/// `a`, which cannot go negative. Only the read noise on top is cut off.
pub const Clip = struct {
    const nodes = 64;
    /// True mean, stored mean and stored variance.
    truth: [nodes]f64,
    mean: [nodes]f64,
    variance: [nodes]f64,

    /// `lift` scales how far the stored mean rises above the true one.
    pub fn init(a: f64, b: f64, lift: f64) Clip {
        var self: Clip = undefined;
        const read = @sqrt(@max(b, 1e-12));
        const top = 8 * read + 12 * a;
        // Up to 6 read sigmas per electron, count them. Beyond that the
        // steps blur into a Gaussian.
        const counted = 6 * a >= read;
        var first: [144]f64 = undefined;
        var second: [144]f64 = undefined;
        const counts: usize = if (counted) @intFromFloat(top / a + 8 * @sqrt(top / a + 1) + 10) else 0;
        for (first[0..counts], second[0..counts], 0..) |*m, *s, k| m.*, s.* = moments(@as(f64, @floatFromInt(k)) * a, read);
        for (&self.truth, &self.mean, &self.variance, 0..) |*truth, *mean, *variance, i| {
            const t = @as(f64, @floatFromInt(i)) / (nodes - 1);
            truth.* = top * t * t;
            var square: f64 = 0;
            if (counted) {
                const rate = truth.* / a;
                var chance = @exp(-rate);
                mean.* = 0;
                for (first[0..counts], second[0..counts], 1..) |m, s, k| {
                    mean.* += chance * m;
                    square += chance * s;
                    chance *= rate / @as(f64, @floatFromInt(k));
                }
            } else mean.*, square = moments(truth.*, @sqrt(a * truth.* + read * read));
            variance.* = square - mean.* * mean.*;
            mean.* = std.math.lerp(truth.*, mean.*, lift);
        }
        return self;
    }

    // First and second moment of a Gaussian cut off below zero.
    fn moments(mean: f64, sigma: f64) [2]f64 {
        const x = mean / sigma;
        const density = @exp(-0.5 * x * x) / @sqrt(2 * std.math.pi);
        // Abramowitz and Stegun 26.2.17, within 7.5e-8.
        const t = 1 / (1 + 0.2316419 * x);
        const share = 1 - density * t * (0.319381530 + t * (-0.356563782 + t * (1.781477937 + t * (-1.821255978 + t * 1.330274429))));
        return .{ mean * share + sigma * density, (mean * mean + sigma * sigma) * share + mean * sigma * density };
    }

    /// The true mean behind a stored one, and the variance stored with it.
    /// Null above the reach of black. Below the mean of pure read noise
    /// the first slope goes on, so averages of noisy cells stay unbiased.
    pub fn at(self: *const Clip, stored: f64) ?struct { mean: f64, variance: f64 } {
        if (!(stored < self.mean[nodes - 1])) return null;
        var low: usize = 0;
        var high: usize = nodes - 1;
        while (high - low > 1) {
            const middle = (low + high) / 2;
            if (self.mean[middle] <= stored) low = middle else high = middle;
        }
        // The first two nodes nearly coincide.
        if (low == 0) high = 4;
        const t = (stored - self.mean[low]) / (self.mean[high] - self.mean[low]);
        return .{
            .mean = std.math.lerp(self.truth[low], self.truth[high], t),
            .variance = std.math.lerp(self.variance[low], self.variance[high], @max(0, t)),
        };
    }
};

const Patch = struct {
    signal: f64,
    variance: f64,

    fn bySignal(_: void, a: Patch, b: Patch) bool {
        return a.signal < b.signal;
    }

    fn byVariance(_: void, a: Patch, b: Patch) bool {
        return a.variance < b.variance;
    }

    fn flat(group: []Patch) Patch {
        const middle = group[group.len / 2].signal;
        std.mem.sortUnstable(Patch, group, {}, byVariance);
        // 64 independent diagonal coefficients per block. Correct for
        // picking the 30th percentile of chi-squared(64) / 64.
        return .{ .signal = middle, .variance = group[3 * group.len / 10].variance / 0.901 };
    }

    /// The quieter patches of a band say how noisy it is, this many percent
    /// from the bottom. Chi-squared(64) / 64 has `least` there.
    const Part = struct { percent: usize, least: f64 };
    const plain = Part{ .percent = 30, .least = 0.901 };
    const quietest = Part{ .percent = 1, .least = 0.635 };

    // Shot and read coefficients. Neither can be negative.
    fn line(patches: []Patch, clipped: bool, part: Part) ?[2]f64 {
        const bands = 12;
        if (patches.len < 8 * bands) return null;
        std.debug.assert(patches.len <= Patches.most);
        std.mem.sortUnstable(Patch, patches, {}, bySignal);
        var a: f64 = 0;
        // Room for a whole band, even with all colours of a photo together.
        var ratios: [std.math.divCeil(usize, Patches.most, bands) catch unreachable]f64 = undefined;
        // Start from read noise alone. Starting from a straight line
        // could settle on none, which no clip can contradict.
        const sample = ratios[0..@min(512, patches.len)];
        for (sample, 0..) |*v, i| v.* = patches[i * patches.len / sample.len].variance;
        std.mem.sortUnstable(f64, sample, {}, std.sort.asc(f64));
        var b = @max(1e-12, sample[3 * sample.len / 10]);
        for (0..8) |_| {
            // A clipped file hides part of its noise near black. Compare
            // with what the current line would have left there.
            const clip = if (clipped) Clip.init(a, b, 1) else null;
            var xx: f64 = 0;
            var x1: f64 = 0;
            var ww: f64 = 0;
            var xy: f64 = 0;
            var y1: f64 = 0;
            for (0..bands) |i| {
                const band = patches[i * patches.len / bands .. (i + 1) * patches.len / bands];
                for (band, ratios[0..band.len]) |p, *ratio| {
                    const dark = if (clip) |*c| c.at(p.signal) else null;
                    ratio.* = p.variance / (if (dark) |d| d.variance else a * p.signal + b);
                }
                std.mem.sortUnstable(f64, ratios[0..band.len], {}, std.sort.asc(f64));
                const stored = band[band.len / 2].signal;
                const dark = if (clip) |*c| c.at(stored) else null;
                const x = if (dark) |d| @max(0, d.mean) else stored;
                const y = ratios[part.percent * band.len / 100] / part.least * (a * x + b);
                if (y <= 0) continue;
                // Bands carry equal relative errors.
                const weight = 1 / (y * y);
                xx += weight * x * x;
                x1 += weight * x;
                ww += weight;
                xy += weight * x * y;
                y1 += weight * y;
            }
            if (ww == 0) return null;
            const area = xx * ww - x1 * x1;
            a = if (area > 1e-9 * xx * ww) (xy * ww - x1 * y1) / area else 0;
            b = (y1 - a * x1) / ww;
            if (a < 0) {
                a = 0;
                b = y1 / ww;
            } else if (b < 0) {
                a = xy / xx;
                b = 0;
            }
            // Keep a black patch from dividing by zero.
            b = @max(b, 1e-12);
        }
        return .{ a, b };
    }
};

/// The noise of this very file, and how much of the lift at black its own
/// interpolation passes on. The mosaic still holds the samples below black
/// that the frame has lost, so the two means tell.
pub fn measure(m: Mosaic, frame: []const Camera) !?Model {
    var model = try estimateMosaic(m) orelse return null;
    try measureLift(&model, m, frame);
    return model;
}

pub fn measureLift(model: *Model, m: Mosaic, frame: []const Camera) !void {
    const lift = try std.heap.c_allocator.create(Lift);
    defer std.heap.c_allocator.destroy(lift);
    lift.m = m;
    lift.frame = frame;
    for ([_]*[Lift.grid][Lift.grid]RGB{ &lift.cut, &lift.left }) |sums| @memset(sums, @splat(@splat(0)));
    @import("develop.zig").strips(lift, Lift.grid, Lift.grid, Lift.rows);
    var cut: RGB = @splat(0);
    var left: RGB = @splat(0);
    // In a fixed order, so the number of cores never shows.
    for (&lift.cut, &lift.left) |*cuts, *lefts| for (cuts, lefts) |*patch, *rest| for (&cut, &left, patch, rest) |*c, *l, a, b| {
        c.* += a;
        l.* += b;
    };
    for (&model.lift, cut, left) |*v, c, l| {
        if (c > 0) v.* = std.math.clamp(l / c, 0, 1.5);
    }
}

const Lift = struct {
    const grid = 32;
    const side = 32;

    m: Mosaic,
    frame: []const Camera,
    cut: [grid][grid]RGB,
    left: [grid][grid]RGB,

    fn rows(self: *Lift, first: usize, end: usize) void {
        const m = self.m;
        const w = m.width;
        const scale = 65535 / @as(f64, @floatFromInt(m.white - m.black));
        for (first..end) |row| {
            const top = 2 * ((2 * row + 1) * (m.height - side) / (4 * grid));
            for (0..grid) |column| {
                const start = 2 * ((2 * column + 1) * (w - side) / (4 * grid));
                if (m.repairs) |r| if (r.overlaps(start, top, side)) continue;
                var signed: [3]i64 = @splat(0);
                var stored: [3]i64 = @splat(0);
                var kept: @Vector(3, u32) = @splat(0);
                for (top..top + side) |y| {
                    for (m.samples[y * w + start ..][0..side], self.frame[y * w + start ..][0..side], start..) |v, p, x| {
                        const d = @as(i64, m.scale.open(.{ .stored = v })) - m.black;
                        signed[x % 2 + y % 2] += d;
                        stored[x % 2 + y % 2] += @max(0, d);
                        kept += m.scale.openRgb(p);
                    }
                }
                for (&self.cut[row][column], &self.left[row][column], signed, stored, @as([3]u32, kept), 0..) |*c, *l, s, t, k, i| {
                    // Only shadows where black lifts the mean by a twentieth.
                    if (20 * (t - s) <= t) continue;
                    const sites: f64 = if (i == 1) side * side / 2 else side * side / 4;
                    const truth = @as(f64, @floatFromInt(s)) * scale / sites;
                    c.* = @as(f64, @floatFromInt(t)) * scale / sites - truth;
                    l.* = @as(f64, @floatFromInt(k)) / (side * side) - truth;
                }
            }
        }
    }
};

/// Measure an RGGB mosaic before anything interpolates it. Flat patches
/// on native sites give the variance at their own brightness. Fit one line
/// through twelve brightness bands. Rank each band against the previous
/// line, so a band that spans several stops does not favour its darkest
/// patches, and take the quieter ones to leave out texture.
pub fn estimateMosaic(m: Mosaic) !?Model {
    const found = try Patches.of(m);
    defer found.deinit();
    return found.model();
}

/// Cleaning can't do without a model. Where the mosaic has too few plain
/// parts, take what the file or the camera's table says, then all colours of
/// this photo together, then what is common. The table is scaled down to
/// ISO settings where it was never measured, which only cleaning may do.
pub fn forCleaning(m: Mosaic, body: Body, iso: u32, known: ?Model) !Model {
    const found = try Patches.of(m);
    defer found.deinit();
    const gains = @import("camera_profiles.zig").cameras.get(body).gains;
    const table = if (iso > 0 and gains.len > 0) measured(body, iso) orelse atGain(gains[0].model(), iso) else null;
    if (found.model()) |own| {
        // Below ISO 100 and above the last measurement a camera may write
        // an ISO its sensor doesn't have.
        if (iso < 100 or gains.len == 0 or iso > gains[gains.len - 1].iso) return own;
        return found.limited(own, table.?);
    }
    if (known orelse table) |model| return model;
    if (Patch.line(found.all[0..found.ends[3]], found.clipped, Patch.plain)) |line|
        return .{ .a = @splat(line[0]), .b = @splat(line[1]) };
    return atGain(.{ .a = @splat(5e-4), .b = @splat(8e-7) }, @max(100, iso));
}

/// Plain parts of a mosaic, one colour after the other.
const Patches = struct {
    const grid = 48;
    /// Red and blue, and green twice.
    const most = 4 * grid * grid;
    const allocator = std.heap.c_allocator;
    // 150 KB, too much for the stack of a worker.
    all: []Patch = &.{},
    ends: [4]usize = @splat(0),
    clipped: bool = false,

    fn deinit(self: Patches) void {
        allocator.free(self.all);
    }

    fn model(self: Patches) ?Model {
        var result = Model{ .a = undefined, .b = undefined };
        for (0..3) |c| {
            const line = Patch.line(self.all[self.ends[c]..self.ends[c + 1]], self.clipped, Patch.plain) orelse return null;
            result.a[c] = line[0];
            result.b[c] = line[1];
        }
        return result;
    }

    /// Sand or leaves all over a photo leave no plain patch, and the line
    /// takes their texture for noise. Green is then held at 1.5 times what
    /// the table says, and red and blue by the same factor. Even the
    /// quietest patches hold all of the noise, so that a photo noisier than
    /// its ISO keeps what it has.
    fn limited(self: Patches, own: Model, table: Model) Model {
        const green = self.all[self.ends[1]..self.ends[2]];
        // Sorted by now.
        const middle = green[green.len / 2].signal;
        const quiet = Patch.line(green, self.clipped, Patch.quietest) orelse return own;
        var share: f64 = 0;
        // A dark photo says little about a tenth of white, and a table
        // little about deep shadows, so that both places have to agree.
        for ([_]f64{ 0.1, @min(0.1, middle) }) |signal| {
            const found = own.variance(@splat(signal))[1];
            const limit = 1.5 * 1.5 * table.variance(@splat(signal))[1];
            const least = quiet[0] * signal + quiet[1];
            // Real noise is much the same in all patches.
            share = @max(share, if (least > 0.8 * found) 1 else @max(limit, least) / found);
        }
        if (share >= 1) return own;
        var result = own;
        for (&result.a, &result.b) |*one, *other| {
            one.* *= share;
            other.* *= share;
        }
        return result;
    }

    fn of(m: Mosaic) !Patches {
        var self = Patches{};
        const raw = m.samples;
        const w = m.width;
        const h = m.height;
        const black = m.black;
        const white = m.white;
        if (w < 64 or h < 64 or white <= black) return self;
        self.all = try allocator.alloc(Patch, most);
        const scale = 1 / @as(f64, @floatFromInt(white - black));
        var below: usize = 0;
        var level: usize = 0;
        for (0..3) |c| {
            var n = self.ends[c];
            for (0..if (c == 1) 2 else 1) |site| {
                const y0 = if (c == 1) site else c / 2;
                const x0 = if (c == 1) 1 - site else c / 2;
                for (0..grid) |row| {
                    const top = 2 * ((2 * row + 1) * (h - 34) / (4 * grid)) + y0;
                    next: for (0..grid) |column| {
                        const left = 2 * ((2 * column + 1) * (w - 34) / (4 * grid)) + x0;
                        if (m.repairs) |r| if (r.overlaps(left, top, 31)) continue;
                        var total: u64 = 0;
                        var squares: u64 = 0;
                        var under: usize = 0;
                        var at: usize = 0;
                        for (0..8) |j| {
                            const upper = raw[(top + 4 * j) * w + left ..][0..31];
                            const lower = raw[(top + 4 * j + 2) * w + left ..][0..31];
                            for (0..8) |i| {
                                const k = 4 * i;
                                const values: [4]i64 = m.scale.many(4, .{ upper[k], upper[k + 2], lower[k], lower[k + 2] });
                                if (std.mem.max(i64, &values) >= white) continue :next;
                                for (values) |v| {
                                    under += @intFromBool(v < black);
                                    at += @intFromBool(v == black);
                                }
                                total += @intCast(values[0] + values[1] + values[2] + values[3]);
                                const detail = values[0] - values[1] - values[2] + values[3];
                                squares += @intCast(detail * detail);
                            }
                        }
                        const signal = (@as(f64, @floatFromInt(total)) / 256 - @as(f64, @floatFromInt(black))) * scale;
                        if (signal >= 0.7) continue;
                        below += under;
                        level += at;
                        self.all[n] = .{ .signal = @max(0, signal), .variance = @as(f64, @floatFromInt(squares)) * scale * scale / 256 };
                        n += 1;
                    }
                }
            }
            self.ends[c + 1] = n;
        }
        // A black level of zero, or a camera that cuts off at black itself.
        // Every sample it cut then sits at black. A dead one may lie below.
        self.clipped = below <= level;
        return self;
    }
};

/// For an uncalibrated RGGB sensor, estimate once before interpolation.
/// Sample same-colour 2x2 squares in a grid of 32x32 patches. Diagonal
/// differences cancel constant colour and linear gradients. Compare the
/// quieter patches in two brightness bands, rejecting black and clipping.
pub fn estimate(m: Mosaic) ?Model {
    return estimateCrop(m, 0, 0, m.width, m.height);
}

/// The same RGGB squares as the cropped camera frame, before its measured
/// greens change. The rectangle starts on red and lies inside the mosaic.
pub fn estimateCrop(m: Mosaic, x: usize, y: usize, w: usize, h: usize) ?Model {
    return estimatePatches(u16, m.samples, m.width, .{ x, y }, w, h, m.black, m.white, m.scale, m.repairs);
}

// With no calibrated gain or noise profile, measure the camera RGB that
// the preview will actually average. Keep the same two-pixel spacing to
// reduce correlation between interpolated neighbours.
pub fn estimateCamera(pixels: []const Camera, w: usize, codes: Scale) ?Model {
    if (w == 0) return null;
    return estimatePatches(Camera, pixels, w, .{ 0, 0 }, w, pixels.len / w, 0, 65535, codes, null);
}

fn estimatePatches(comptime Pixel: type, raw: []const Pixel, stride: usize, origin: [2]usize, w: usize, h: usize, black: u16, white: u16, codes: Scale, repairs: ?*const Repairs) ?Model {
    const side = 32;
    if (w < side or h < side or white <= black) return null;
    const scale = 1 / @as(f64, @floatFromInt(white - black));
    var model = Model{ .a = undefined, .b = undefined };
    for (0..3) |c| {
        var samples: [side * side]Patch = undefined;
        var n: usize = 0;
        for (0..side) |row| {
            const top = origin[1] + 2 * ((2 * row + 1) * (h - side) / (4 * side)) + c / 2;
            next: for (0..side) |column| {
                const left = origin[0] + 2 * ((2 * column + 1) * (w - side) / (4 * side)) + @min(1, c);
                if (repairs) |r| if (r.overlaps(left, top, 31)) continue;
                var sum: f64 = 0;
                var ss: f64 = 0;
                for (0..8) |j| {
                    for (0..8) |i| {
                        const k = (top + 4 * j) * stride + left + 4 * i;
                        var square: [4]u16 = undefined;
                        for (&square, [_]usize{ k, k + 2, k + 2 * stride, k + 2 * stride + 2 }) |*v, at| v.* = if (Pixel == u16) raw[at] else raw[at][c].stored;
                        const a, const b, const d, const e = @as([4]f64, @as(@Vector(4, f64), @floatFromInt(codes.many(4, square))));
                        if (@max(a, b, d, e) >= @as(f64, @floatFromInt(white))) continue :next;
                        sum += a + b + d + e;
                        const detail = a - b - d + e;
                        ss += detail * detail;
                    }
                }
                const signal = (sum / 256 - @as(f64, @floatFromInt(black))) * scale;
                if (signal <= 0 or signal >= 0.7) continue;
                samples[n] = .{ .signal = signal, .variance = ss * scale * scale / 256 };
                n += 1;
            }
        }
        if (n < 32) return null;
        std.mem.sortUnstable(Patch, samples[0..n], {}, Patch.bySignal);
        const dark = Patch.flat(samples[0 .. n / 2]);
        const bright = Patch.flat(samples[n / 2 .. n]);
        const range = bright.signal - dark.signal;
        const slope = if (range > 0.005) (bright.variance - dark.variance) / range else 0;
        model.a[c] = std.math.clamp(slope, 0, bright.variance / bright.signal);
        model.b[c] = @max(0, dark.variance - dark.signal * model.a[c]);
    }
    return model;
}

test "flat sensor patches recover three noise levels across a clipped border and strong edges" {
    const w = 1024;
    const raw = try std.testing.allocator.alloc(u16, w * w);
    defer std.testing.allocator.free(raw);
    var gen = std.Random.DefaultPrng.init(3417);
    const random = gen.random();
    for (raw, 0..) |*v, i| {
        const x = i % w;
        const y = i / w;
        const signal: f64 = if (x < w / 2) 1024 else 4096;
        const c: f64 = @floatFromInt(1 + x % 2 + y % 2);
        const edge: f64 = if (y < 128 and (x / 2 + y / 2) % 2 == 0) 3000 else 0;
        const noise = random.floatNorm(f64) * @sqrt(signal) * c;
        v.* = if (x < 64) 16383 else @intFromFloat(@round(1008 + signal + edge + noise));
    }
    const m = estimate(.of(raw, w, raw.len / w, 1008, 16383, @splat(1))).?;
    const span = 16383.0 - 1008.0;
    for ([_]f64{ 1024, 4096 }) |signal| {
        const variance = m.variance(@splat(signal / span));
        for (variance, [_]f64{ 1, 4, 9 }) |v, k|
            try std.testing.expectApproxEqRel(signal * k, v * span * span, 0.17);
    }
    // The same noise in camera RGB must survive the change of scale
    // and retain the three different channel gains with no ISO tag.
    const rgb = try std.testing.allocator.alloc([3]u16, w * w);
    defer std.testing.allocator.free(rgb);
    for (rgb, raw) |*pixel, value| {
        const signal = value -| 1008;
        pixel.* = .{ signal, 2 * signal, 3 * signal };
    }
    const camera = estimateCamera(wrap(rgb), w, .{}).?;
    for ([_]f64{ 1024, 4096 }) |signal| {
        const variance = camera.variance(.{ signal / 65535, 2 * signal / 65535, 3 * signal / 65535 });
        for (variance, [_]f64{ 1, 4, 9 }) |v, gain_squared|
            try std.testing.expectApproxEqRel(signal * gain_squared * gain_squared, v * 65535 * 65535, 0.17);
    }
    @memset(raw, 16383);
    try std.testing.expect(estimate(.of(raw, w, raw.len / w, 1008, 16383, @splat(1))) == null);
}

test "cleaning always finds a noise model, from the mosaic first and then from the camera" {
    const w = 640;
    const raw = try std.testing.allocator.alloc(u16, w * w);
    defer std.testing.allocator.free(raw);
    const truth = Model{ .a = @splat(0.002), .b = @splat(4e-6) };
    const known = Model{ .a = @splat(0.5), .b = @splat(0.5) };
    var gen = std.Random.DefaultPrng.init(27);
    for (raw, 0..) |*v, i| {
        const signal = 0.02 + 0.6 * @as(f64, @floatFromInt(i % w)) / w;
        v.* = @intFromFloat(@round(512 + 14488 * (signal + gen.random().floatNorm(f64) * @sqrt(truth.variance(@splat(signal))[0]))));
    }
    const plain = Mosaic.of(raw, w, w, 512, 15000, @splat(1));
    try std.testing.expectEqual((try estimateMosaic(plain)).?, try forCleaning(plain, .q3, 200, known));
    // Only the first row of patches is left. That is enough for green, but
    // not for red and blue.
    @memset(raw[44 * w ..], 15000);
    try std.testing.expectEqual(null, try estimateMosaic(plain));
    try std.testing.expectEqual(known, try forCleaning(plain, .q3, 200, known));
    // Shot noise follows the gain and read noise its square.
    const table = measured(.q3, 1600).?;
    const low = try forCleaning(plain, .q3, 200, null);
    for (0..3) |c| {
        try std.testing.expectApproxEqRel(table.a[c] / 8, low.a[c], 1e-9);
        try std.testing.expectApproxEqRel(table.b[c] / 64, low.b[c], 1e-9);
    }
    try std.testing.expect(measured(.q3, 200) == null);
    // A camera without a table. Its colours share what they have.
    const pooled = try forCleaning(plain, .raf, 200, null);
    try std.testing.expectApproxEqRel(truth.variance(@splat(0.3))[0], pooled.variance(@splat(0.3))[0], 0.15);
    @memset(raw, 15000);
    const common = try forCleaning(plain, .raf, 6400, null);
    try std.testing.expectApproxEqRel(1e-3, common.a[0], 1e-9);
    // One colour at black, far up or blown all over the photo, and every
    // patch of the other two plain. At any size the grid is the same.
    for (0..3) |colour| for ([_]u16{ 512, 14000, 15000 }) |code| {
        for (raw, 0..) |*v, i| {
            const signal = 0.02 + 0.6 * @as(f64, @floatFromInt(i % w)) / w;
            const noise = gen.random().floatNorm(f64) * @sqrt(truth.variance(@splat(signal))[0]);
            v.* = if (i % w % 2 + i / w % 2 == colour) code else @intFromFloat(@round(512 + 14488 * (signal + noise)));
        }
        try std.testing.expectEqual(null, try estimateMosaic(plain));
        const rest = try forCleaning(plain, .raf, 200, null);
        try std.testing.expectApproxEqRel(truth.variance(@splat(0.3))[0], rest.variance(@splat(0.3))[0], 0.05);
    };
}

test "texture all over a photo counts for noise up to the camera's table, and real noise always" {
    const w = 1024;
    const raw = try std.testing.allocator.alloc(u16, w * w);
    defer std.testing.allocator.free(raw);
    const plain = Mosaic.of(raw, w, w, 512, 15000, @splat(1));
    const table = atGain(measured(.r6, 3200).?, 200);
    const signal: RGB = @splat(0.1);
    // Noise of the table times this, without and with sand of changing
    // strength on top. One tile in sixteen has none.
    for ([_]f64{ 1, 1, 2.5, 2.5 }, [_]bool{ false, true, false, true }) |noise, sand| {
        var gen = std.Random.DefaultPrng.init(74);
        for (raw, 0..) |*v, i| {
            const x = i % w;
            const y = i / w;
            const light = 0.02 + 0.3 * @as(f64, @floatFromInt(x)) / w;
            const sigma = @sqrt(table.variance(@splat(light))[0]);
            const strength: f64 = @floatFromInt((x / 64 * 7 + y / 64 * 5) % 16);
            const grain = if (sand and strength > 0) (1 + strength / 5) * gen.random().floatNorm(f64) else 0;
            v.* = @intFromFloat(@round(512 + 14488 * (light + sigma * (grain + noise * gen.random().floatNorm(f64)))));
        }
        const own = (try estimateMosaic(plain)).?;
        const used = try forCleaning(plain, .r6, 200, null);
        const times = @sqrt(used.variance(signal)[1] / table.variance(signal)[1]);
        if (!sand) try std.testing.expectEqual(own, used) else if (noise == 1) {
            try std.testing.expect(own.variance(signal)[1] > 4 * table.variance(signal)[1]);
            try std.testing.expectApproxEqRel(1.5, times, 1e-3);
            // The colours keep their proportions.
            for (0..3) |c| try std.testing.expectApproxEqRel(used.a[1] / own.a[1], used.a[c] / own.a[c], 1e-9);
        } else try std.testing.expect(times > 0.95 * noise and used.a[1] < own.a[1]);
        // Settings the sensor doesn't have, and a camera without a table.
        for ([_]u32{ 0, 50, 6400 }) |iso| try std.testing.expectEqual(own, try forCleaning(plain, .r6, iso, null));
        try std.testing.expectEqual(own, try forCleaning(plain, .raf, 200, null));
    }
}

test "a mosaic gives back its shot and read noise across eight stops, beside texture and clipped lamps" {
    const w = 1536;
    const raw = try std.testing.allocator.alloc(u16, w * w);
    defer std.testing.allocator.free(raw);
    var gen = std.Random.DefaultPrng.init(2712);
    const random = gen.random();
    const truth = Model{ .a = .{ 0.0003, 0.0002, 0.0004 }, .b = .{ 4e-7, 2e-7, 6e-7 } };
    for (raw, 0..) |*v, i| {
        const x = i % w;
        const y = i / w;
        const c = x % 2 + y % 2;
        const texture: f64 = if (y % 512 < 128 and (x / 2 + y / 2) % 2 == 0) 1.5 else 1;
        const signal = 0.5 * std.math.exp2(-8 * @as(f64, @floatFromInt(x)) / w) * texture;
        const lamp = x < 256 and y < 256;
        const noise = random.floatNorm(f64) * @sqrt(truth.a[c] * signal + truth.b[c]);
        v.* = if (lamp) 15000 else @intFromFloat(@round(512 + 14488 * std.math.clamp(signal + noise, -0.03, 1)));
    }
    const model = (try estimateMosaic(.of(raw, w, raw.len / w, 512, 15000, @splat(1)))).?;
    for ([_]f64{ 0.002, 0.02, 0.2 }) |signal| {
        for (model.variance(@splat(signal)), truth.variance(@splat(signal))) |v, expected|
            try std.testing.expectApproxEqRel(expected, v, 0.12);
    }
    @memset(raw, 15000);
    try std.testing.expect(try estimateMosaic(.of(raw, w, raw.len / w, 512, 15000, @splat(1))) == null);
}

test "shot and read noise use the rebuilt mosaic beside a clipped lamp" {
    const t = std.testing;
    const w = 384;
    const raw = try t.allocator.alloc(u16, w * w);
    defer t.allocator.free(raw);
    const frame = try t.allocator.alloc(Camera, raw.len);
    defer t.allocator.free(frame);
    // A noisy ISO 6400 exposure. The lamp clips just below sensor white.
    var gen = std.Random.DefaultPrng.init(6400);
    for (raw, 0..) |*v, i| {
        const x = i % w;
        const y = i / w;
        const signal = 0.4 * std.math.exp2(-6 * @as(f64, @floatFromInt(x)) / w);
        const noise = gen.random().floatNorm(f64) * @sqrt(0.001 * signal + 3e-6);
        v.* = if (x < 96 and y < 96) 14950 else @intFromFloat(@round(512 + 14488 * (signal + noise)));
    }
    var grid = @import("raw_shadows.zig").Grid{};
    defer grid.deinit(t.allocator);
    const m = try Mosaic.init(t.allocator, raw, w, w, 512, 15000, .{ 0.5, 1, 0.65 }, &grid);
    try t.expectEqual(Scale.rebuilt, m.scale);
    try @import("bayer.zig").rggb(m, frame);
    const rebuilt = (try estimateMosaic(m)).?;
    try t.expect(!std.meta.eql(m.original.?.noise.?.a, rebuilt.a));
    const actual = (try measure(m, frame)).?;
    try t.expectEqual(rebuilt.a, actual.a);
    try t.expectEqual(rebuilt.b, actual.b);
}

test "the cut at black is undone for counted and for blurred light" {
    var gen = std.Random.DefaultPrng.init(1927);
    const random = gen.random();
    // Shot and read noise: electrons stand apart, half blurred, invisible.
    for ([_][2]f64{ .{ 0.007, 6e-7 }, .{ 0.006, 2e-4 }, .{ 0.0002, 2e-5 } }) |pair| {
        const a, const b = pair;
        const clip = Clip.init(a, b, 1);
        for ([_]f64{ 0.5, 1, 2 }) |level| {
            const truth = level * @sqrt(b + a * a);
            var stored: f64 = 0;
            const n = 200_000;
            for (0..n) |_| {
                var electrons: f64 = -1;
                var chance: f64 = 1;
                while (chance > @exp(-truth / a)) : (electrons += 1) chance *= random.float(f64);
                stored += @max(0, electrons * a + @sqrt(b) * random.floatNorm(f64)) / n;
            }
            try std.testing.expectApproxEqRel(truth, clip.at(stored).?.mean, 0.03);
        }
    }
}

test "a mosaic cut off at black still gives its read noise" {
    const w = 1536;
    const raw = try std.testing.allocator.alloc(u16, w * w);
    defer std.testing.allocator.free(raw);
    var gen = std.Random.DefaultPrng.init(2512);
    const truth = Model{ .a = .{ 0.0036, 0.0037, 0.0042 }, .b = .{ 4.6e-5, 4.9e-5, 6.6e-5 } };
    for (raw, 0..) |*v, i| {
        const c = i % w % 2 + i / w % 2;
        const signal = 0.5 * std.math.exp2(-8 * @as(f64, @floatFromInt(i % w)) / w);
        const noise = gen.random().floatNorm(f64) * @sqrt(truth.a[c] * signal + truth.b[c]);
        v.* = @intFromFloat(@round(512 + 14488 * std.math.clamp(signal + noise, 0, 1)));
    }
    const model = (try estimateMosaic(.of(raw, w, raw.len / w, 512, 15000, @splat(1)))).?;
    for ([_]f64{ 0.002, 0.02, 0.2 }) |signal| {
        for (model.variance(@splat(signal)), truth.variance(@splat(signal))) |v, expected|
            try std.testing.expectApproxEqRel(expected, v, 0.2);
    }
}

test "one dead green pixel does not hide that blue was cut off at black" {
    const w = 1536;
    const raw = try std.testing.allocator.alloc(u16, w * w);
    defer std.testing.allocator.free(raw);
    var gen = std.Random.DefaultPrng.init(371);
    const read = 0.002;
    for (raw, 0..) |*v, i| {
        const c = i % w % 2 + i / w % 2;
        const signal: f64 = if (c == 2) 0 else 0.1;
        v.* = @intFromFloat(@round(512 + 14488 * @max(0, signal + read * gen.random().floatNorm(f64))));
    }
    const whole = (try estimateMosaic(.of(raw, w, raw.len / w, 512, 15000, @splat(1)))).?;
    for (0..w / 2) |y| raw[2 * y * w + 2 * (y % 64) + 1] = 0;
    const model = (try estimateMosaic(.of(raw, w, raw.len / w, 512, 15000, @splat(1)))).?;
    // It used to come out at 0.00117.
    for ([_]Model{ whole, model }) |m| try std.testing.expectApproxEqRel(read, @sqrt(m.b[2]), 0.05);
}
