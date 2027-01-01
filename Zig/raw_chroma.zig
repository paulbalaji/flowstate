//! Estimate chromaticity on the native camera grid, once before reduction.
//! A Bayer cell has one red and one blue measurement. Average 4×4 such
//! cells before comparing their colours, then restore each site's own Y.
const std = @import("std");
const noise = @import("raw_noise.zig");
const lamp = @import("gamut.zig").light;
const strips = @import("develop.zig").strips;
const Pixel = @import("sample.zig").Camera;
const Scale = @import("sample.zig").Scale;
const bare = @import("sample.zig").bare;
const wrap = @import("sample.zig").wrap;
const RGB = @Vector(3, f32);
const side = 8;
const shadow = @import("raw_shadows.zig");

fn all(x: f32) RGB {
    return @splat(x);
}
fn sum(x: RGB) f32 {
    return @reduce(.Add, x);
}

const Signal = struct {
    gain: f32,
    light: f32,
    variance: f32,
    spread: f32,
    amount: f32,
};

const Guide = struct {
    shadows: shadow.Grid,
    source: []const Pixel,
    pixels: []Pixel,
    scale: Scale,
    strength: f32,
    tolerance: f32,
    radius: f32,
    /// The rest is only used from ISO 1600 up. What black did to each channel.
    high: bool,
    clips: [3]noise.Clip,
    /// What a cell's own colour leaves over, and the noise in that.
    rest: []@Vector(4, f32),
    guides: []Signal,
    read_strength: f32,
    /// Standard errors that a colour must stand out by.
    margin: f32,
    w: usize,
    cols: usize,
    cells: []RGB,
    ratios: []RGB,
    weights: RGB,
    neutral: RGB,
    gain: RGB,
    shot: RGB,
    read: RGB,
    /// Photons per code.
    rate: RGB,

    // Deep blue lamps have next to no luminance in some camera matrices.
    // Dividing by it, or scaling with it, would turn them black.
    fn lightOf(self: *const Guide, colour: RGB) f32 {
        return lamp(sum(colour * self.weights), @reduce(.Max, colour * self.gain));
    }

    fn means(self: *const Guide, first: usize, end: usize) void {
        for (first..end) |y| {
            const bottom = @min((y + 1) * side, self.pixels.len / self.w);
            for (0..self.cols) |x| {
                const right = @min((x + 1) * side, self.w);
                var s: @Vector(3, u32) = @splat(0);
                for (y * side..bottom) |j| {
                    for (self.source[j * self.w + x * side .. j * self.w + right]) |p| s += self.scale.openRgb(p);
                }
                self.cells[y * self.cols + x] = @as(RGB, @floatFromInt(s)) / all(@floatFromInt((bottom - y * side) * (right - x * side)));
            }
        }
    }

    fn pool(self: *const Guide, first: usize, end: usize) void {
        const rows = self.cells.len / self.cols;
        for (first..end) |y| {
            for (0..self.cols) |x| {
                const pos = y * self.cols + x;
                const centre = self.cells[pos];
                const variance = sum(self.shot * centre + self.read);
                // Two means each have sixteen independent observations
                // per colour. Keep neighbours within three standard errors.
                const limit = 1 + (2.0 * 9 / 16.0) * variance;
                var pooled: RGB = @splat(0);
                var total: f32 = 0;
                const r: usize = @intFromFloat(@ceil(self.radius));
                const edge = self.radius + 1 - @as(f32, @floatFromInt(r));
                for (y -| r..@min(rows, y + r + 1)) |j| {
                    for (x -| r..@min(self.cols, x + r + 1)) |i| {
                        const p = self.cells[j * self.cols + i];
                        const d = p - centre;
                        const distance = sum(d * d) / limit;
                        const outer = i + r == x or i == x + r or j + r == y or j == y + r;
                        const weight = (if (outer) edge else 1) / (1 + distance * distance);
                        pooled += p * all(weight);
                        total += weight;
                    }
                }
                // Invert the black clip on the neighbourhood mean. A
                // zero-mean Gaussian clipped at zero averages 0.399σ.
                // Approximate the falling bias up to two standard deviations.
                const mean = pooled / all(total);
                // Only read noise is present at black. Counting the
                // signal-dependent term here clips real shadow colours.
                const sigma = @sqrt(self.read + all(1));
                const tail = @max(all(0), all(2) - mean / sigma);
                const colour = @max(all(0), mean - all(0.15625) * sigma * tail * tail);
                const light = self.lightOf(colour);
                // Bound division by a noisy estimate of light. The uncertainty
                // falls as the surrounding signal rises. A black surround
                // with no recoverable colour has only the As Shot white.
                const uncertainty = sum(self.read) / @max(1, sum(mean));
                self.ratios[pos] = if (light > 0)
                    (colour + self.neutral * all(uncertainty)) / all(light + uncertainty)
                else
                    self.neutral;
            }
        }
    }

    // From ISO 1600 up, average the cells that noise alone could make
    // differ. Each channel counts by its own noise, so the clean ones tell
    // a lip or a fold from skin where the noisy ones cannot.
    fn gather(self: *const Guide, first: usize, end: usize) void {
        const rows = self.cells.len / self.cols;
        const r: usize = @intFromFloat(@ceil(self.radius));
        const edge = self.radius + 1 - @as(f32, @floatFromInt(r));
        // Mean and spread of three squared standard errors.
        const limit = 3 * (1 + self.margin * @sqrt(2.0 / 3.0));
        for (first..end) |y| {
            for (0..self.cols) |x| {
                const pos = y * self.cols + x;
                const centre = self.cells[pos];
                const precision = all(0.5 / limit) / self.noiseOf(centre);
                var pooled: RGB = @splat(0);
                var total: f32 = 0;
                for (y -| r..@min(rows, y + r + 1)) |j| {
                    for (x -| r..@min(self.cols, x + r + 1)) |i| {
                        const p = self.cells[j * self.cols + i];
                        const d = p - centre;
                        const distance = sum(d * d * precision);
                        const outer = i + r == x or i == x + r or j + r == y or j == y + r;
                        const weight = (if (outer) edge else 1) / (1 + distance * distance);
                        pooled += p * all(weight);
                        total += weight;
                    }
                }
                // The mean is made of many samples. Only their joint
                // noise may pull it towards the As Shot white.
                const colour = self.undo(pooled / all(total));
                const light = self.lightOf(colour);
                const spread = sum(self.noiseOf(colour) * self.weights * self.weights) / total;
                const doubt = spread / @max(light, @sqrt(spread));
                self.ratios[pos] = (colour + self.neutral * all(doubt)) / all(@max(0, light) + doubt);
            }
        }
    }

    // Of the mean of a cell. One red or blue site in four and one green
    // in two are independent.
    fn noiseOf(self: *const Guide, mean: RGB) RGB {
        return (self.shot * mean + self.read + all(1)) / (RGB{ 0.25, 0.5, 0.25 } * all(side * side));
    }

    // Take back what black added to a mean.
    fn undo(self: *const Guide, mean: RGB) RGB {
        var colour: [3]f32 = mean;
        for (&colour, &self.clips) |*v, *clip| {
            if (clip.at(v.*)) |dark| v.* = @floatCast(@max(0, dark.mean));
        }
        return colour;
    }

    // Each near estimate covers five cells across. Sample it on a
    // coarser grid to suppress broad colour fluctuations in the shadows.
    // Only combine ratios that agree within the uncertainty of the near
    // estimate. Compare at the centre's light so grain does not form edges.
    fn coarse(self: *const Guide, first: usize, end: usize) void {
        const rows = self.cells.len / self.cols;
        const step = 3;
        for (first..end) |y| {
            for (0..self.cols) |x| {
                const pos = y * self.cols + x;
                const centre = self.cells[pos];
                const variance = sum(self.shot * centre + self.read);
                const near = self.ratios[pos];
                const light = self.lightOf(centre);
                const scale = light * light / (1 + (9.0 / 64.0) * variance);
                var total: f32 = 0;
                var pooled: RGB = @splat(0);
                var j = y % step + (y / step -| 2) * step;
                while (j < @min(rows, y + 2 * step + 1)) : (j += step) {
                    var i = x % step + (x / step -| 2) * step;
                    while (i < @min(self.cols, x + 2 * step + 1)) : (i += step) {
                        const p = self.ratios[j * self.cols + i];
                        const d = p - near;
                        const distance = sum(d * d) * scale;
                        const weight = 1 / (1 + distance * distance);
                        pooled += p * all(weight);
                        total += weight;
                    }
                }
                const mix = variance / @max(1, variance + 0.5 * sum(centre * centre));
                self.cells[pos] = near + all(mix) * (pooled / all(total) - near);
            }
        }
    }

    // Set each cell against its pooled colour in the cell's own light.
    fn compare(self: *const Guide, first: usize, end: usize) void {
        for (first * self.cols..end * self.cols) |pos| {
            const colour = self.ratios[pos];
            const noisy = self.noiseOf(self.cells[pos]);
            const mean = self.undo(self.cells[pos]);
            const light = self.lightOf(mean);
            const left: [3]f32 = mean - colour * all(light);
            const own = self.weights * self.weights * all(sum(colour * colour));
            const spread = sum(noisy * (all(1) - all(2) * colour * self.weights + own));
            self.rest[pos] = .{ left[0], left[1], left[2], spread };
            // Dividing by the light fades out as it sinks into its noise.
            const doubt = sum(noisy * self.weights * self.weights);
            const inverse = @max(0, light) / (light * light + doubt);
            // Signal power relative to one sensor site's noise. Leave the
            // black correction and well exposed detail alone at either end.
            const cell = self.cells[pos];
            const peak = @reduce(.Max, cell * cell / (noisy * RGB{ 16, 32, 16 }));
            const amount = shadow.smooth((peak - 0.8) / 1.45) * shadow.smooth((36 - peak) / 20);
            self.guides[pos] = .{
                .gain = inverse,
                .light = sum(cell * self.weights),
                .variance = doubt,
                .spread = @max(1e-9, spread * inverse * inverse),
                .amount = self.read_strength * amount,
            };
        }
    }

    // Smoothing costs freckles, lips and blush more than it saves in good
    // light. Give back what the cells around leave over in common, and
    // what sets this one apart, each by the share noise cannot explain.
    fn detail(self: *const Guide, first: usize, end: usize) void {
        const rows = self.cells.len / self.cols;
        const taps = [3]f32{ 0.25, 0.5, 0.25 };
        // Sum of the squared weights. A mean of noise varies by all of
        // itself, a mean square over the cells by its root.
        const share = 0.375 * 0.375;
        const common = (1 + self.margin) * share;
        const single = (1 + self.margin * 0.375) * (1 - share);
        for (first..end) |y| {
            for (0..self.cols) |x| {
                var mean: @Vector(4, f32) = @splat(0);
                var power: f32 = 0;
                for (taps, 0..) |wy, j| {
                    const from = self.rest[@min(rows - 1, y + j -| 1) * self.cols ..][0..self.cols];
                    for (taps, 0..) |wx, i| {
                        const p = from[@min(self.cols - 1, x + i -| 1)];
                        mean += p * @as(@Vector(4, f32), @splat(wy * wx));
                        power += wy * wx * (p[0] * p[0] + p[1] * p[1] + p[2] * p[2]);
                    }
                }
                const pos = y * self.cols + x;
                const own = self.rest[pos];
                const middle = RGB{ mean[0], mean[1], mean[2] };
                const shared = sum(middle * middle);
                const a = @max(0, 1 - common * mean[3] / @max(1e-9, shared));
                const b = @max(0, 1 - single * mean[3] / @max(1e-9, power - shared));
                const back = middle * all(a) + (RGB{ own[0], own[1], own[2] } - middle) * all(b);
                self.cells[pos] = @max(all(0), self.ratios[pos] + back * all(self.guides[pos].gain));
            }
        }
    }

    // Near estimates can share a colour error across several cells. Compare
    // them every other cell out to 48 sites, but average the detailed ratios.
    // The residuals are dead now, so reuse their storage for the result.
    fn joint(self: *const Guide, first: usize, end: usize) void {
        const rows = self.cells.len / self.cols;
        const out: []RGB = @ptrCast(self.rest);
        for (first..end) |y| {
            for (0..self.cols) |x| {
                const pos = y * self.cols + x;
                const a = self.guides[pos];
                const original = self.cells[pos];
                if (a.amount == 0) {
                    out[pos] = original;
                    continue;
                }
                var pooled: RGB = @splat(0);
                var total: f32 = 0;
                var j = @max(y -| 6, y % 2);
                while (j < rows and j <= y + 6) : (j += 2) {
                    var i = @max(x -| 6, x % 2);
                    while (i < self.cols and i <= x + 6) : (i += 2) {
                        const k = j * self.cols + i;
                        const b = self.guides[k];
                        const diff = self.ratios[pos] - self.ratios[k];
                        const light = a.light - b.light;
                        // Dark cells beside thin bright strokes carry little
                        // evidence about the colour of the stroke.
                        const scale: f32 = if (light > 0) 1 else 9;
                        const distance = light * light / (scale * (a.variance + b.variance)) +
                            sum(diff * diff) / (1e-8 + a.spread + b.spread);
                        const dx = @max(x, i) - @min(x, i);
                        const dy = @max(y, j) - @min(y, j);
                        const spatial: f32 = @floatFromInt(36 + dx * dx + dy * dy);
                        const weight = 36 / (spatial * (1 + distance * distance));
                        pooled += self.cells[k] * all(weight);
                        total += weight;
                    }
                }
                out[pos] = original + (pooled / all(total) - original) * all(a.amount);
            }
        }
    }

    fn row(self: *const Guide, y: usize) []const RGB {
        // The coarse pass replaces the cell means with final ratios.
        const offset = @min(y * self.cols, self.cells.len - self.cols);
        return self.cells[offset..][0..self.cols];
    }

    fn restore(self: *const Guide, first: usize, end: usize) void {
        for (first..end) |y| {
            const j = (y + side / 2) / side;
            const a = self.row(j -| 1);
            const b = self.row(j);
            const fy = all((@as(f32, @floatFromInt((y + side / 2) % side)) + 0.5) / side);
            var left = a[0] + fy * (b[0] - a[0]);
            var start: usize = 0;
            for (0..self.cols + 1) |i| {
                const k = @min(i, self.cols - 1);
                const right = a[k] + fy * (b[k] - a[k]);
                const stop = @min(self.w, i * side + side / 2);
                const step = (right - left) / all(side);
                var x = start;
                while (x < stop) {
                    const pos = y * self.w + x;
                    if (stop - x >= 4) {
                        self.restoreSites(4, pos, x - start, left, step);
                        x += 4;
                    } else {
                        self.restoreSites(1, pos, x - start, left, step);
                        x += 1;
                    }
                }
                start = stop;
                left = right;
            }
        }
    }

    // Interpolate across a cell in groups of adjacent sites. Sum each
    // site's channels in RGB order, including at a partial right edge.
    fn restoreSites(self: *const Guide, comptime n: usize, pos: usize, offset: usize, left: RGB, step: RGB) void {
        const V = @Vector(n, f32);
        const top: f32 = @floatFromInt(self.scale.limit());
        const zero: V = @splat(0);
        const one: V = @splat(1);
        const src = self.source[pos..][0..n];
        var x: V = undefined;
        inline for (0..n) |i| x[i] = @as(f32, @floatFromInt(offset + i)) + 0.5;
        var values: [3]V = undefined;
        var light = zero;
        var peak = zero;
        var variance = zero;
        inline for (0..3) |c| {
            var channel: @Vector(n, u16) = undefined;
            inline for (0..n) |i| channel[i] = src[i][c].stored;
            values[c] = @floatFromInt(self.scale.many(n, channel));
            light += values[c] * @as(V, @splat(self.weights[c]));
            peak = @max(peak, values[c] * @as(V, @splat(self.gain[c])));
            variance += @as(V, @splat(self.shot[c])) * values[c] + @as(V, @splat(self.read[c]));
        }
        light = @max(zero, lamp(light, peak));
        // Under deep blue or red light the weights nearly cancel. The
        // light is then noisier than the colours it would scale. Lean on
        // the photon count instead, which every channel adds to.
        if (self.high) {
            var spread = zero;
            var ratios = zero;
            var count = zero;
            var expected = zero;
            inline for (0..3) |c| {
                const ratio = @as(V, @splat(left[c])) + @as(V, @splat(step[c])) * x;
                const rate: V = @splat(self.rate[c]);
                spread += @as(V, @splat(self.weights[c] * self.weights[c])) * (@as(V, @splat(self.shot[c])) * values[c] + @as(V, @splat(self.read[c])));
                ratios += ratio * ratio;
                count += values[c] * rate;
                expected += ratio * rate;
            }
            // Full trust while scaling by the light adds no noise overall,
            // none once it would double the variance.
            const trust = @min(one, @max(zero, @as(V, @splat(2)) * variance / @max(one, ratios * spread) - one));
            light += (one - trust) * (count / @max(@as(V, @splat(1e-9)), expected) - light);
        }
        var delta: [3]V = undefined;
        var power = zero;
        inline for (0..3) |c| {
            const ratio = @as(V, @splat(left[c])) + @as(V, @splat(step[c])) * x;
            delta[c] = ratio * light - values[c];
            power += delta[c] * delta[c];
        }
        // Keep isolated saturated lines and lamps narrower than a cell.
        const limit = one + @as(V, @splat(self.tolerance)) * variance;
        const amount = @min(one, limit / @max(one, power));
        const weight = @as(V, @splat(self.strength)) * amount * amount;
        const dst = self.pixels[pos..][0..n];
        inline for (0..3) |c| values[c] += delta[c] * weight;
        if (self.shadows.cells.len != 0) {
            inline for (0..n) |i| {
                const v = @min(all(top), @max(all(0), RGB{ values[0][i], values[1][i], values[2][i] }));
                // A negative blue weight can otherwise switch off the shadow
                // correction as a noisy cell crosses zero luminance.
                const y = self.lightOf(v);
                if (y > 0) {
                    const patch = self.shadows.at(@floatFromInt((pos + i) % self.w), @floatFromInt((pos + i) / self.w));
                    const pixel: RGB = @floatFromInt(self.scale.openRgb(src[i]));
                    const peak_power = @reduce(.Max, pixel * pixel / (self.shot * pixel + self.read + all(1)));
                    const t = std.math.clamp((peak_power - 9) / 16, 0, 1);
                    const fade = 1 - t * t * (3 - 2 * t);
                    const target = RGB{ patch[0], patch[1], patch[2] };
                    const corrected = v + all(weight[i] * fade) * (all(y) * target - all(patch[3]) * v);
                    if (@reduce(.Max, corrected) <= top) {
                        inline for (0..3) |c| values[c][i] = corrected[c];
                    }
                }
            }
        }
        inline for (0..3) |c| {
            const out = values[c];
            const light_codes: @Vector(n, u32) = @intFromFloat(@min(@as(V, @splat(top)), @max(zero, out + @as(V, @splat(0.5)))));
            inline for (0..n) |i| dst[i][c] = self.scale.close(light_codes[i]);
        }
    }
};

// The noise model, capture white and loss at black belong to the original.
// Only strength, tolerance, radius and margin change during a drag.
pub const Calibration = struct {
    shadows: []shadow.Cell = &.{},
    weights: RGB,
    neutral: RGB,
    gain: RGB,
    shot: RGB,
    read: RGB,
    rate: RGB,
    high: bool,
    read_strength: f32,
    visible: f32,
    clips: [3]noise.Clip,

    pub fn init(model: noise.Model, weights: [3]f32, neutral: [3]f64, iso: u32) ?Calibration {
        const scaled = model.scaled(@splat(65535), 1);
        // Ignore a profile that claims more than full-scale noise at white.
        for (model.variance(@splat(1))) |v| if (!(v > 0 and v <= 1)) return null;
        const white: RGB = @floatCast(@as(@Vector(3, f64), neutral));
        const light = sum(white * weights);
        if (!(light > 0 and std.math.isFinite(light))) return null;
        // Shot noise at middle grey in 8-bit linear codes. Fade in above
        // the quantisation floor. Higher manual amounts reach quieter files.
        // The fade spans less than half a stop, so from ISO 1600 it would
        // leave a clean sensor noisier than the next higher ISO.
        const shot: RGB = @floatCast(@as(@Vector(3, f64), scaled.a));
        const grey = 255 * @sqrt(0.18 * sum(shot) / (3 * 65535));
        const high = iso >= noise.minimum_measured_iso;
        var clips: [3]noise.Clip = undefined;
        if (high) for (&clips, scaled.a, scaled.b, scaled.lift) |*clip, a, b, lift| {
            clip.* = .init(a, b, lift);
        };
        const read: RGB = @floatCast(@as(@Vector(3, f64), scaled.b));
        return .{
            .visible = if (high) 1 else std.math.clamp((grey - 1.5) * 4, 0, 1),
            .high = high,
            // Fade both colour corrections in over half to one 8-bit
            // linear code of read noise, independent of the ISO tag.
            .read_strength = shadow.smooth(2 * @sqrt(@reduce(.Max, read)) / 257 - 1),
            .clips = clips,
            .weights = weights,
            .neutral = white / all(light),
            .gain = all(light) / white,
            .shot = shot,
            .read = read,
            // Where the fit finds no shot noise, a sixteenth of white with
            // read noise alone still says how far to trust the channel.
            .rate = all(1) / @max(all(1e-9), @max(shot, read / all(4096))),
        };
    }
    /// For the frame from the cleaned mosaic. Next to nothing of it is cut off
    /// at black, so its table leaves every mean as it is. The shadow cells
    /// stay: at the highest ISOs a cast in the blacks is left even there.
    pub fn cleaned(cal: Calibration, allocator: std.mem.Allocator) !Calibration {
        var own = cal;
        if (!cal.high) return own;
        inline for (&own.clips, 0..) |*clip, c| clip.* = .init(cal.shot[c], cal.read[c], 0);
        if (cal.shadows.len == 0) return own;
        own.shadows = &.{};
        var entries: Table = undefined;
        const head = own.table(&entries);
        // The cells carry the table in front of them.
        own.shadows = try allocator.dupe(shadow.Cell, cal.shadows);
        @memcpy(std.mem.sliceAsBytes(own.shadows[0..shadow.header]), head);
        return own;
    }

    // The wider pass needs the detail estimates from the residual stage.
    pub fn jointStrength(cal: *const Calibration) f32 {
        return if (cal.high) cal.read_strength else 0;
    }

    pub fn parameters(cal: *const Calibration, w: usize, h: usize, settings: *const @import("develop.zig").Settings) ?Filter {
        const extra = @max(0, (settings.chroma - 25) / 75);
        const strength = std.math.lerp(cal.visible * 0.97, 1, extra) * @min(1, settings.chroma / 25);
        if (strength == 0) return null;

        return .{
            .width = @intCast(w),
            .height = @intCast(h),
            .strength = strength,
            .stride = @intCast(w),
            .shadow_cols = if (cal.shadows.len != 0) @intCast(shadow.extent(w)) else 0,
            .shadow_rows = @intCast(shadow.extent(h)),
            .joint = cal.jointStrength(),
            .tolerance = 16 * (1.5 - settings.chroma_detail / 100) * (0.75 + settings.chroma / 100),
            .radius = 1 + settings.smoothness / 50 + extra + @as(f32, if (cal.high) 1 else 0),
            // Two at the default Smoothness. One would leave single cells of
            // noise standing as coloured spots.
            .margin = settings.smoothness / 25 + extra,
            .weights = cal.weights,
            .neutral = cal.neutral,
            .gain = cal.gain,
            .shot = cal.shot,
            .read = cal.read,
            .rate = cal.rate,
        };
    }

    pub const Table = [3][64][2]f32;
    pub fn table(cal: *const Calibration, dest: *Table) []const u8 {
        if (cal.shadows.len != 0) return std.mem.sliceAsBytes(cal.shadows);
        if (!cal.high) return &.{};
        for (dest, &cal.clips) |*channel, *clip| {
            for (channel, clip.mean, clip.truth) |*entry, mean, truth| entry.* = .{ @floatCast(mean), @floatCast(truth) };
        }
        return std.mem.asBytes(dest);
    }
};

fn filter(allocator: std.mem.Allocator, source: []const [3]u16, w: usize, model: noise.Model, weights: [3]f32, neutral: [3]f64, iso: u32, settings: *const @import("develop.zig").Settings, camera: ?*?*@import("preview.zig").CameraBuffer) !?[][3]u16 {
    const cal = Calibration.init(model, weights, neutral, iso) orelse return null;
    return bare(try apply(allocator, wrap(source), .{}, w, &cal, settings, camera) orelse return null);
}

pub fn apply(allocator: std.mem.Allocator, source: []const Pixel, scale: Scale, w: usize, cal: *const Calibration, settings: *const @import("develop.zig").Settings, camera: ?*?*@import("preview.zig").CameraBuffer) !?[]Pixel {
    const h = source.len / w;
    const parameters = cal.parameters(w, h, settings) orelse return null;
    const metal = @import("builtin").os.tag == .macos and (!@import("builtin").is_test or (camera != null and camera.?.* != null));
    const pixels = try @import("pages.zig").buffer(allocator, Pixel, source.len);
    errdefer allocator.free(pixels);
    if (metal) {
        try @import("preview.zig").colourCamera(camera.?, source, scale, pixels, parameters, cal);
        return pixels;
    }
    const cols = (w + side - 1) / side;
    const rows = (h + side - 1) / side;
    const count = rows * cols;
    const cells = try allocator.alloc(RGB, 2 * count);
    defer allocator.free(cells);
    const high = cal.high;
    const rest = try allocator.alloc(@Vector(4, f32), if (high) count else 0);
    defer allocator.free(rest);
    const guides = try allocator.alloc(Signal, rest.len);
    defer allocator.free(guides);
    var guide = Guide{
        .source = source,
        .pixels = pixels,
        .scale = scale,
        .shadows = if (cal.shadows.len == 0) .{} else .{ .cells = cal.shadows[shadow.header..], .cols = shadow.extent(w) },
        .strength = parameters.strength,
        .tolerance = parameters.tolerance,
        .radius = parameters.radius,
        .high = high,
        .clips = cal.clips,
        .rest = rest,
        .guides = guides,
        .read_strength = parameters.joint,
        .margin = parameters.margin,
        .w = w,
        .cols = cols,
        .cells = cells[0..count],
        .ratios = cells[count..],
        .weights = cal.weights,
        .neutral = cal.neutral,
        .gain = cal.gain,
        .shot = cal.shot,
        .read = cal.read,
        .rate = cal.rate,
    };
    const n = @min(48, rows);
    strips(&guide, rows, n, Guide.means);
    if (high) {
        strips(&guide, rows, n, Guide.gather);
        strips(&guide, rows, n, Guide.compare);
        strips(&guide, rows, n, Guide.detail);
        if (parameters.joint > 0) {
            strips(&guide, rows, n, Guide.joint);
            guide.cells = @ptrCast(rest);
        }
    } else {
        strips(&guide, rows, n, Guide.pool);
        strips(&guide, rows, n, Guide.coarse);
    }
    strips(&guide, h, n, Guide.restore);
    return pixels;
}

test "native colour noise reduction keeps luminance grain and a one-pixel coloured line" {
    const w = 73;
    var original: [w * 39][3]u16 = undefined;
    var gen = std.Random.DefaultPrng.init(121);
    for (&original, 0..) |*p, i| {
        const grey: u16 = gen.random().intRangeAtMost(u16, 12000, 14000);
        const red: u16 = gen.random().intRangeAtMost(u16, 0, 1600);
        p.* = if (i % w == 34) .{ 38000, 5500, 3000 } else .{ grey + red - 800, grey, grey + 800 - red };
    }
    const pixels = (try filter(std.testing.allocator, &original, w, .{ .a = @splat(0.0003), .b = @splat(0) }, .{ 0.25, 0.5, 0.25 }, @splat(1), 0, &.{ .chroma = 25 }, null)).?;
    defer std.testing.allocator.free(pixels);
    for (pixels, original, 0..) |p, before, i| {
        const y = @as(u32, p[0]) + 2 * @as(u32, p[1]) + p[2];
        const old = @as(u32, before[0]) + 2 * @as(u32, before[1]) + before[2];
        try std.testing.expect(@max(y, old) - @min(y, old) <= 2);
        if (i % w == 34) {
            try std.testing.expect(p[0] > 37000 and p[2] < 4000);
        } else if (i % w < 20 or i % w > 50) {
            try std.testing.expect(@max(p[0], p[2]) - @min(p[0], p[2]) < 500);
        }
    }
}

test "adjacent Auto ISO values preserve the colour of a dark patch across gain changes" {
    const original: [32 * 32][3]u16 = @splat(.{ 256, 480, 192 });
    inline for (.{ .{ .q3, 25000 }, .{ .gr3, 25600 }, .{ .gr3, 51200 } }) |pair| {
        var previous: ?[3]u16 = null;
        for (pair[1] - 1..pair[1] + 1) |iso| {
            const model = noise.measured(pair[0], @intCast(iso)).?;
            const pixels = (try filter(std.testing.allocator, &original, 32, model, .{ 0.25, 0.5, 0.25 }, .{ 0.5, 1, 0.75 }, @intCast(iso), &.{ .chroma = 25 }, null)).?;
            defer std.testing.allocator.free(pixels);
            if (previous) |before| {
                for (before, pixels[0]) |a, b| try std.testing.expect(@max(a, b) - @min(a, b) <= 2);
            }
            previous = pixels[0];
        }
    }
}

test "a clean sensor gets the same colour noise reduction from ISO 1600 up as a noisier one" {
    var original: [64 * 64][3]u16 = undefined;
    var gen = std.Random.DefaultPrng.init(1600);
    for (&original) |*p| for (p) |*v| {
        v.* = @intFromFloat(12000 + 110 * gen.random().floatNorm(f64));
    };
    const model = noise.Model{ .a = @splat(1.4e-5), .b = @splat(1e-8) };
    const weights = [3]f32{ 0.25, 0.5, 0.25 };
    try std.testing.expect(try filter(std.testing.allocator, &original, 64, model, weights, @splat(1), 1250, &.{ .chroma = 25 }, null) == null);
    const pixels = (try filter(std.testing.allocator, &original, 64, model, weights, @splat(1), 1600, &.{ .chroma = 25 }, null)).?;
    defer std.testing.allocator.free(pixels);
    var before: f64 = 0;
    var after: f64 = 0;
    for (original, pixels) |a, b| {
        before += @abs(@as(f64, @floatFromInt(a[0])) - @as(f64, @floatFromInt(a[2])));
        after += @abs(@as(f64, @floatFromInt(b[0])) - @as(f64, @floatFromInt(b[2])));
    }
    try std.testing.expect(after < 0.3 * before);
}

test "deep blue stage light loses its colour noise without black specks" {
    var original: [64 * 64][3]u16 = undefined;
    var gen = std.Random.DefaultPrng.init(6400);
    // Camera values of a blue lamp. The weights leave it almost no light.
    const blue = [3]f64{ 1100, 3500, 11600 };
    const model = noise.Model{ .a = @splat(0.0012), .b = @splat(3e-6) };
    for (&original) |*p| for (p, blue) |*v, x| {
        v.* = @intFromFloat(@max(0, x + 65535 * @sqrt(0.0012 * x / 65535 + 3e-6) * gen.random().floatNorm(f64)));
    };
    const weights = [3]f32{ 0.45, 0.75, -0.21 };
    const pixels = (try filter(std.testing.allocator, &original, 64, model, weights, .{ 0.5, 1, 0.6 }, 6400, &.{ .chroma = 25 }, null)).?;
    defer std.testing.allocator.free(pixels);
    var before: f64 = 0;
    var after: f64 = 0;
    var dark: usize = 0;
    for (original, pixels) |a, b| {
        for (a, b, blue) |x, y, truth| {
            before += (@as(f64, @floatFromInt(x)) - truth) * (@as(f64, @floatFromInt(x)) - truth);
            after += (@as(f64, @floatFromInt(y)) - truth) * (@as(f64, @floatFromInt(y)) - truth);
        }
        dark += @intFromBool(sum(@as(RGB, @floatFromInt(@as(@Vector(3, u16), b))) * weights) <= 0);
    }
    try std.testing.expect(after < 0.7 * before);
    try std.testing.expect(dark < pixels.len / 200);
}

test "dark skin cut off at black keeps its colour under warm light" {
    const w = 256;
    const original = try std.testing.allocator.alloc([3]u16, w * w);
    defer std.testing.allocator.free(original);
    var gen = std.Random.DefaultPrng.init(2560);
    const skin = [3]f64{ 3600, 3600, 1000 };
    const model = noise.Model{ .a = @splat(0.006), .b = @splat(1.8e-4) };
    for (original) |*p| for (p, skin) |*v, x| {
        v.* = @intFromFloat(@max(0, x + 65535 * @sqrt(0.006 * x / 65535 + 1.8e-4) * gen.random().floatNorm(f64)));
    };
    const pixels = (try filter(std.testing.allocator, original, w, model, .{ 0.3, 0.6, 0.1 }, .{ 0.8, 1, 0.4 }, 25600, &.{ .chroma = 25 }, null)).?;
    defer std.testing.allocator.free(pixels);
    var before: @Vector(3, f64) = @splat(0);
    var after: @Vector(3, f64) = @splat(0);
    for (original, pixels) |a, b| {
        before += @floatFromInt(@as(@Vector(3, u16), a));
        after += @floatFromInt(@as(@Vector(3, u16), b));
    }
    // Black alone makes blue a tenth too strong.
    try std.testing.expect(before[2] / before[1] > 1.08 * skin[2] / skin[1]);
    try std.testing.expectApproxEqRel(skin[2] / skin[1], after[2] / after[1], 0.03);
    try std.testing.expectApproxEqRel(skin[0] / skin[1], after[0] / after[1], 0.03);
}

test "a freckle stands out from noise that leaves no spots on the skin around it" {
    const w = 512;
    const original = try std.testing.allocator.alloc([3]u16, w * w);
    defer std.testing.allocator.free(original);
    var gen = std.Random.DefaultPrng.init(8);
    const skin = [3]f64{ 9000, 8000, 4500 };
    const freckle = [3]f64{ 8000, 5600, 2700 };
    const model = noise.Model{ .a = @splat(0.0012), .b = @splat(3e-6) };
    for (original, 0..) |*p, i| {
        const inside = i % w % 128 >= 56 and i % w % 128 < 72 and i / w % 128 >= 56 and i / w % 128 < 72;
        for (p, if (inside) freckle else skin) |*v, x|
            v.* = @intFromFloat(@max(0, x + 65535 * @sqrt(0.0012 * x / 65535 + 3e-6) * gen.random().floatNorm(f64)));
    }
    const pixels = (try filter(std.testing.allocator, original, w, model, .{ 0.25, 0.5, 0.25 }, .{ 0.6, 1, 0.7 }, 6400, &.{ .chroma = 25 }, null)).?;
    defer std.testing.allocator.free(pixels);
    var spots: usize = 0;
    var kept: f64 = 0;
    for (0..w / side) |y| {
        for (0..w / side) |x| {
            var s: @Vector(3, f64) = @splat(0);
            for (0..side) |j| for (pixels[(y * side + j) * w + x * side ..][0..side]) |p| {
                s += @floatFromInt(@as(@Vector(3, u16), p));
            };
            const change = (s[0] / s[1]) / (skin[0] / skin[1]) - 1;
            const u = x % 16;
            const v = y % 16;
            if (u >= 7 and u < 9 and v >= 7 and v < 9) {
                kept += change / ((freckle[0] / freckle[1]) / (skin[0] / skin[1]) - 1) / 64;
            } else if (@max(u, 15 - u) > 10 or @max(v, 15 - v) > 10) spots += @intFromBool(@abs(change) > 0.03);
        }
    }
    try std.testing.expect(kept > 0.75);
    try std.testing.expect(spots < 20);
}

test "a blue noise spike with negative luminance still gets the shadow colour" {
    const t = std.testing;
    const w = 16;
    const original: [w * w][3]u16 = @splat(.{ 0, 0, 2000 });
    const model = noise.Model{ .a = @splat(0.01), .b = @splat(0.00045) };
    var cal = Calibration.init(model, .{ 0.62, 0.9, -0.38 }, .{ 0.5, 1, 0.625 }, 102400).?;
    // The signed measurements before black subtraction say this cell is grey.
    var cells: [shadow.header + 1]shadow.Cell = undefined;
    var table: Calibration.Table = undefined;
    @memcpy(std.mem.sliceAsBytes(cells[0..shadow.header]), cal.table(&table));
    cells[shadow.header] = .{ cal.neutral[0], cal.neutral[1], cal.neutral[2], 1 };
    cal.shadows = &cells;
    const pixels = (try apply(t.allocator, wrap(&original), .{}, w, &cal, &.{ .chroma = 25 }, null)).?;
    defer t.allocator.free(pixels);
    for (bare(pixels)) |p| {
        try t.expect(p[1] > 0);
        try t.expect(p[2] < 400);
    }
}

test "a violet lamp keeps its light through colour noise reduction at low and high ISO" {
    // Row of luminance from a camera matrix that puts this lamp below zero.
    const weights = [3]f32{ 0.62, 0.9, -0.38 };
    const white = [3]f64{ 0.5, 1, 0.625 };
    var original: [64 * 64][3]u16 = undefined;
    for ([_]noise.Model{ .{ .a = @splat(0.0003), .b = @splat(0) }, .{ .a = @splat(0.004), .b = @splat(0.000001) } }, [_]u32{ 400, 6400 }) |model, iso| {
        var gen = std.Random.DefaultPrng.init(7);
        const lamp_colour = [3]f64{ 3000, 1000, 24000 };
        var clean: [3]f64 = @splat(0);
        for (&original) |*p| for (p, lamp_colour, model.a, 0..) |*v, c, a, k| {
            const sample = std.math.clamp(c + gen.random().floatNorm(f64) * @sqrt(c * 65535 * a), 0, 65535);
            v.* = @intFromFloat(sample);
            clean[k] += sample / @as(f64, original.len);
        };
        const pixels = (try filter(std.testing.allocator, &original, 64, model, weights, white, iso, &.{ .chroma = 25 }, null)).?;
        defer std.testing.allocator.free(pixels);
        var mean: [3]f64 = @splat(0);
        for (pixels) |p| for (&mean, p) |*m, v| {
            m.* += @as(f64, @floatFromInt(v)) / @as(f64, original.len);
        };
        // It used to end at zero in every channel.
        for (mean, clean) |m, c| try std.testing.expect(m > 0.98 * c and m < 1.02 * c);
    }
}

test "a channel without shot noise does not pull a steady blue lamp along" {
    const w = 128;
    var original: [w * w][3]u16 = undefined;
    for (&original, 0..) |*p, i| p.* = .{ if ((i % w / side + i / w / side) % 2 == 0) 3300 else 2700, 2000, 24000 };
    const model = noise.Model{ .a = .{ 0, 0.0012, 0.0012 }, .b = .{ 300.0 * 300.0 / (65535.0 * 65535.0), 80.0 * 80.0 / (65535.0 * 65535.0), 80.0 * 80.0 / (65535.0 * 65535.0) } };
    for ([_]f32{ 25, 100 }) |amount| {
        const pixels = (try filter(std.testing.allocator, &original, w, model, .{ 0.62, 0.9, -0.38 }, .{ 0.5, 1, 0.625 }, 6400, &.{ .chroma = amount }, null)).?;
        defer std.testing.allocator.free(pixels);
        // It used to follow red, from 21600 to 26400.
        for (pixels) |p| try std.testing.expectApproxEqRel(24000, @as(f64, @floatFromInt(p[2])), 0.035);
    }
}

pub const Filter = extern struct {
    width: u32,
    height: u32,
    strength: f32,
    tolerance: f32,
    radius: f32,
    margin: f32,
    weights: [3]f32,
    neutral: [3]f32,
    gain: [3]f32,
    shot: [3]f32,
    read: [3]f32,
    rate: [3]f32,
    // The signed table covers the original sensor even for a section.
    shadow_cols: u32,
    shadow_rows: u32,
    joint: f32,
    stride: u32,
    left: u32 = 0,
    top: u32 = 0,
    knee: u32 = 65535,
};

test "Metal meters the input before colour noise and lends the filtered plane" {
    if (comptime @import("builtin").os.tag != .macos) return error.SkipZigTest;
    const gpu = @import("preview.zig");
    if (!gpu.sg_metal_available()) return error.SkipZigTest;
    const allocator = std.heap.page_allocator;
    const width = 131;
    const source = try allocator.alloc([3]u16, width * 79);
    defer allocator.free(source);
    var gen = std.Random.DefaultPrng.init(39);
    for (source, 0..) |*p, i| {
        const y: u16 = @intCast((i / width) * 757);
        for (p) |*v| v.* = y + gen.random().uintLessThan(u16, 512);
        // Exercise the luminance floor on a saturated blue lamp as well as grey.
        if (i % width < 32) p.* = .{ p[0] / 20, p[1] / 6, p[2] };
    }
    const reference = try @import("develop_tone.zig").estimate(allocator, wrap(source), .{}, width, 65535);
    var original: ?*gpu.CameraBuffer = null;
    const meter = try gpu.meterCamera(&original, wrap(source), .{}, width, 65535);
    defer if (original) |buffer| buffer.release();
    try std.testing.expect(original != null);
    try std.testing.expectApproxEqAbs(reference.pivot_ev, meter.pivot_ev, 0.0001);
    try std.testing.expectApproxEqAbs(reference.bright, meter.bright, 0.000001);
    try std.testing.expectApproxEqAbs(reference.dark, meter.dark, 0.000001);
    const model = noise.Model{ .a = @splat(0.0007), .b = @splat(0.00001) };
    const settings = @import("develop.zig").Settings{ .chroma = 55, .chroma_detail = 63, .smoothness = 37 };
    const noisy = noise.Model{ .a = @splat(0.005), .b = @splat(0.00016) };
    for ([_]u32{ 400, 3200, 3200 }, [_]noise.Model{ model, model, noisy }) |iso, measured| {
        const weights = [3]f32{ 0.45, 0.75, -0.055 };
        const white = [3]f64{ 0.45, 1, 0.63 };
        const expected = (try filter(allocator, source, width, measured, weights, white, iso, &settings, null)) orelse return error.NoFilter;
        defer allocator.free(expected);
        var filtered = original;
        const actual = (try filter(allocator, source, width, measured, weights, white, iso, &settings, &filtered)) orelse return error.NoFilter;
        defer allocator.free(actual);
        try std.testing.expect(filtered != null and filtered != original);
        defer filtered.?.release();
        for (expected, actual) |a, b| {
            for (a, b) |u, v| try std.testing.expect(@abs(@as(i32, u) - v) <= 2);
        }
    }
}

test "a black surface stays neutral next to dark red cloth after white balance" {
    const w = 192;
    const h = 96;
    const black = 2048;
    const white = 14048;
    const neutral = [3]f64{ 0.5, 1, 0.625 };
    const model = noise.Model{ .a = @splat(0.01), .b = @splat(0.0004) };
    var gen = std.Random.DefaultPrng.init(17);
    var raw: [w * h]u16 = undefined;
    for (&raw, 0..) |*v, i| {
        const c = i % 2 + i / w % 2;
        const signal = if (i % w < w / 2) 32 * neutral[c] else ([_]f64{ 290, 130, 70 })[c];
        v.* = @intFromFloat(black + signal + 240 * gen.random().floatNorm(f64));
    }
    const bayer = @import("bayer.zig");
    var rgb: [raw.len][3]u16 = undefined;
    try bayer.rggb(.of(&raw, w, h, black, white, neutral), wrap(&rgb));
    bayer.restore(.of(&raw, w, h, black, white, neutral), wrap(&rgb), @splat(black), null);
    var cal = Calibration.init(model, .{ 0.42, 0.84, -0.08 }, neutral, 51200).?;
    const original = (try apply(std.testing.allocator, wrap(&rgb), .{}, w, &cal, &.{ .chroma = 25 }, null)).?;
    defer std.testing.allocator.free(original);
    var grid = shadow.Grid{};
    try grid.capture(std.testing.allocator, &raw, w, w, h, black, white, false);
    defer grid.deinit(std.testing.allocator);
    // A lens can move red and blue across the cloth boundary by different amounts.
    grid.map = .{
        .scale = .{},
        .width = w,
        .height = h,
        .stride = w,
        .left = 0,
        .top = 0,
        .cx = 0,
        .cy = 0,
        .radius = w,
        .planes = .{ .{ 0.98, 0, 0, 0 }, .{ 1, 0, 0, 0 }, .{ 0.95, 0, 0, 0 } },
    };
    try shadow.finish(std.testing.allocator, grid, &cal, w, h);
    defer std.testing.allocator.free(cal.shadows);
    const pixels = (try apply(std.testing.allocator, wrap(&rgb), .{}, w, &cal, &.{ .chroma = 25 }, null)).?;
    defer std.testing.allocator.free(pixels);
    var dark: RGB = @splat(0);
    var cloth: RGB = @splat(0);
    for (pixels, 0..) |pixel, i| {
        const before: RGB = @floatFromInt(@as(@Vector(3, u16), bare(original[i])));
        const after: RGB = @floatFromInt(@as(@Vector(3, u16), bare(pixel)));
        try std.testing.expect(@abs(sum((after - before) * cal.weights)) <= 2);
        const balanced = after * cal.gain;
        if (i % w < 64) dark += balanced;
        if (i % w >= w - 64) cloth += balanced;
    }
    try std.testing.expect(@reduce(.Max, dark) < 1.2 * @reduce(.Min, dark));
    try std.testing.expect(cloth[0] > 2 * cloth[1]);
}

test "signed colour follows read noise and keeps faint blue across adjacent ISO values" {
    const w = 128;
    const black = 2048;
    const white = 14048;
    const neutral = [3]f64{ 0.5, 1, 0.625 };
    const allocator = std.testing.allocator;
    const bayer = @import("bayer.zig");
    var previous: ?RGB = null;
    for ([_]u32{ 1600, 1601 }) |iso| {
        const model = noise.measured(.q3, iso).?;
        var gen = std.Random.DefaultPrng.init(17);
        var raw: [w * w]u16 = undefined;
        for (&raw, 0..) |*v, i| {
            const c = i % 2 + i / w % 2;
            const signal = @sqrt(model.b[c]) * 0.25 * ([_]f64{ 0.16, 0.32, 1 })[c] * neutral[c];
            const sigma = @sqrt(model.b[c] + model.a[c] * signal);
            v.* = @intFromFloat(@round(black + (white - black) * (signal + sigma * gen.random().floatNorm(f64))));
        }
        var samples: [raw.len][3]u16 = undefined;
        try bayer.rggb(.of(&raw, w, w, black, white, neutral), wrap(&samples));
        bayer.restore(.of(&raw, w, w, black, white, neutral), wrap(&samples), @splat(black), null);
        var cal = Calibration.init(model, .{ 0.42, 0.84, -0.08 }, neutral, iso).?;
        var grid = shadow.Grid{};
        try grid.capture(allocator, &raw, w, w, w, black, white, false);
        defer grid.deinit(allocator);
        try shadow.finish(allocator, grid, &cal, w, w);
        defer allocator.free(cal.shadows);
        const pixels = (try apply(allocator, wrap(&samples), .{}, w, &cal, &.{ .chroma = 25 }, null)).?;
        defer allocator.free(pixels);
        var mean: RGB = @splat(0);
        for (pixels) |pixel| mean += @floatFromInt(@as(@Vector(3, u16), bare(pixel)));
        mean *= cal.gain / all(w * w);
        try std.testing.expect(mean[2] > 2 * mean[1]);
        if (previous) |before| try std.testing.expect(@reduce(.Max, @abs(mean - before)) <= 1);
        previous = mean;
    }
}

test "colour noise evens out faint patches larger than the near neighbourhood" {
    const w = 280;
    var original: [w * w][3]u16 = undefined;
    for (&original, 0..) |*p, i| {
        p.* = if ((i % w / 56 + i / w / 56) % 2 == 0) .{ 2270, 2100, 1930 } else .{ 1930, 2100, 2270 };
    }
    const model = noise.Model{ .a = @splat(0.005), .b = @splat(0.00016) };
    const pixels = (try filter(std.testing.allocator, &original, w, model, .{ 0.25, 0.5, 0.25 }, @splat(1), 3200, &.{ .chroma = 25 }, null)).?;
    defer std.testing.allocator.free(pixels);
    // Leave less than a tenth of the original 340-code colour difference.
    var difference: f64 = 0;
    for (112..168) |y| for (112..168) |x| {
        const p = pixels[y * w + x];
        difference += @abs(@as(i32, p[0]) - p[2]);
    };
    try std.testing.expect(difference / (56 * 56) < 32);
}
