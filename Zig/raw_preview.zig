const std = @import("std");
const sdr = @import("sdr_profile.zig");
const Camera = @import("sample.zig").Camera;
const Scale = @import("sample.zig").Scale;
const bare = @import("sample.zig").bare;
const sensor_white = @import("sample.zig").white;
const wrap = @import("sample.zig").wrap;
const Linear = sdr.Linear;
const allocator = @import("pages.zig").heap;

// The preview samples the same point transform on a tetrahedral grid.
// Space knots more closely in shadows and evaluate only occupied vertices.
// A vertex is a uniform patch: no sensor-scale green or colour detail halo.
const steps = 128;
pub const side = steps + 1;
const Axis = struct { lo: usize, fraction: f32 };
const Vec = @Vector(3, f32);

pub fn knot(i: usize) u16 {
    return @intCast(i + (65535 - steps) * i * i * i / (steps * steps * steps));
}

// Publish each linear RGB triplet with its generation. Workers can
// calculate a shared vertex concurrently without observing a torn colour.
const Entry = [4]f32;
pub const Cube = struct {
    busy: bool,
    generation: u32,
    words: [side * side * side]u128,

    pub fn create() !*Cube {
        const cube = try allocator.create(Cube);
        cube.busy = false;
        cube.generation = 0;
        return cube;
    }
};

// Estimate the spread of native pixels about each area mean. Cap the
// observed energy at the camera prediction to limit scene detail in the
// model, retaining correlations introduced by interpolation and warping.
const Model = @import("raw_noise.zig").Model;
const tone = @import("develop_tone.zig");
const Six = @Vector(6, f64);
pub const Moments = struct {
    sum: Six = @splat(0),
    light: @Vector(3, f64) = @splat(0),

    /// Rebuilt light has no noise of its own to measure and counts as white.
    pub fn add(self: *Moments, scale: Scale, p: Camera, weight: f64) void {
        const v: @Vector(3, f64) = @floatFromInt(@min(@as(@Vector(3, u32), @splat(sensor_white)), scale.openRgb(p)));
        self.light += v * @as(@Vector(3, f64), @splat(weight));
        self.sum += outer(v) * @as(Six, @splat(weight));
    }
    fn outer(v: @Vector(3, f64)) Six {
        const r, const g, const b = v;
        return .{ r * r, g * g, b * b, r * g, r * b, g * b };
    }
    pub fn spread(self: Moments, area: f64, model: Model) [6]f32 {
        const mean = self.light / @as(@Vector(3, f64), @splat(area));
        var cov = self.sum / @as(Six, @splat(area)) - outer(mean);
        const expected = @reduce(.Add, @as(@Vector(3, f64), model.variance(mean)));
        const observed = cov[0] + cov[1] + cov[2];
        if (observed > expected) cov *= @as(Six, @splat(expected / observed));
        return @as(@Vector(6, f32), @floatCast(cov));
    }
};

// Pool native covariance by mean camera colour. One lookup per occupied
// cube vertex, so every slider move reuses the area measurements.
const bins = steps / 2 + 1;
const Bin = struct { sum: @Vector(6, f32) = @splat(0), count: f32 = 0 };
pub const Spread = struct {
    values: [bins * bins * bins]Bin,
    pub fn create(means: []const Linear, cov: []const [6]f32) !*Spread {
        const s = try allocator.create(Spread);
        @memset(&s.values, .{});
        for (means, cov) |m, c| {
            var base: usize = 0;
            inline for (m, [_]usize{ 1, bins, bins * bins }) |channel, stride| base += (axis[@intFromFloat(@round(channel))].lo / 2) * stride;
            inline for (0..8) |j| {
                const offset = (j & 1) + ((j >> 1) & 1) * bins + (j >> 2) * bins * bins;
                s.values[base + offset].sum += c;
                s.values[base + offset].count += 1;
            }
        }
        // Factor each covariance once, keeping the lower triangle.
        for (&s.values) |*bin| {
            if (bin.count == 0) continue;
            const rr, const gg, const bb, const rg, const rb, const gb = bin.sum / @as(@Vector(6, f32), @splat(bin.count));
            const r = @sqrt(@max(0, rr));
            const gr = rg / @max(1e-4, r);
            const br = rb / @max(1e-4, r);
            const g = @sqrt(@max(0, gg - gr * gr));
            const bg = (gb - gr * br) / @max(1e-4, g);
            const b = @sqrt(@max(0, bb - br * br - bg * bg));
            bin.sum = .{ r, gr, g, br, bg, b };
            if (rr + gg + bb < 16) bin.count = 0;
        }
        return s;
    }
    fn at(self: *const Spread, index: usize) Bin {
        const x = (index % side + 1) / 2;
        const y = (index / side % side + 1) / 2;
        const z = (index / (side * side) + 1) / 2;
        return self.values[x + bins * (y + bins * z)];
    }
};

pub const Tables = struct {
    contrast: tone.Table = undefined,
    ends: tone.Table = undefined,
    has_contrast: bool = false,
    has_ends: bool = false,

    pub fn init(self: *Tables, settings: *@import("develop.zig").Settings, camera: tone.Camera) !void {
        if (!(@abs(settings.contrast) <= 100 and @abs(settings.whites) <= 100 and @abs(settings.blacks) <= 100)) return error.InvalidAmount;
        self.has_contrast = settings.contrast != 0;
        self.has_ends = settings.whites != 0 or settings.blacks != 0;
        if (self.has_contrast) tone.build(&self.contrast, camera, settings.*, true);
        if (self.has_ends) tone.build(&self.ends, camera, settings.*, false);
        settings.contrast = 0;
        settings.whites = 0;
        settings.blacks = 0;
    }

    fn map(self: *const Tables, rgb: *Linear) void {
        if (self.has_contrast) {
            for (rgb) |*c| c.* = tone.sample(&self.contrast, c.*);
        }
        if (self.has_ends) tone.mapEndpoints(&self.ends, rgb);
    }
};

const Preview = struct {
    job: *const sdr.Render,
    cube: *Cube,
    failed: bool = false,
    spread: ?*const Spread,
    tables: ?*const Tables,

    fn evaluate(self: *const Preview, point: *const sdr.Render) !Vec {
        const rgb = if (point.treatment == .monochrome) blk: {
            const code = if (point.gr3_hue) |projection|
                try point.gr3HueCode(0, projection)
            else if (point.r6_hue_weight) |weight| val: {
                var plain = point.*;
                plain.sensor.r6.extended = false;
                break :val try point.r6HueCode(&plain, 0, weight);
            } else if (point.hue_projection) val: {
                const mono = @import("mono_projection.zig");
                var pair = mono.pack(point.look.?, point.response, try point.linearPixel(0));
                if (point.sensor == .iphone) break :val mono.uniform(pair, .iphone);
                pair[0] = sdr.monoLights(pair[0], pair[1]);
                break :val mono.uniform(pair, .a7iv);
            } else @import("canon_mono.zig").previewCode(point.monoCode(try point.develop(0)), point.canon_plus);
            break :blk @as([3]f64, @splat(sdr.tables().decode[code]));
        } else try point.develop(0);

        var linear = try point.extended(0, rgb);
        if (self.tables) |tables| tables.map(&linear);
        return linear;
    }

    fn average(self: *const Preview, point: *const sdr.Render, index: usize) !Vec {
        const spread = self.spread orelse return self.evaluate(point);
        const bin = spread.at(index);
        if (bin.count == 0) return self.evaluate(point);
        const r, const gr, const g, const br, const bg, const b = bin.sum;
        const centre: Vec = @floatFromInt(@as(@Vector(3, u16), bare(point.camera[0])));
        var sum: Vec = @splat(0);
        // The four sign patterns of a tetrahedron have zero mean and
        // unit covariance. The triangular factor restores the measured
        // correlations before clipping, profiling and averaging.
        for (0..4) |i| {
            const u: f32 = if (i & 1 == 0) 1 else -1;
            const v: f32 = if (i & 2 == 0) 1 else -1;
            const w = u * v;
            const delta: Vec = .{ r * u, gr * u + g * v, br * u + bg * v + b * w };
            const colour = @min(@as(Vec, @splat(65535)), @max(@as(Vec, @splat(0)), centre + delta));
            point.camera[0] = wrap(@as([3]u16, @as(@Vector(3, u16), @intFromFloat(@round(colour)))));
            sum += try self.evaluate(point);
        }
        return sum * @as(Vec, @splat(0.25));
    }

    fn vertex(self: *const Preview, point: *const sdr.Render, index: usize) !Vec {
        // Workers may compute the same vertex. Publish RGB and generation together.
        const slot = &self.cube.words[index];
        var word = @atomicLoad(u128, slot, .monotonic);
        if (@as([4]u32, @bitCast(word))[3] != self.cube.generation) {
            point.camera[0] = wrap([3]u16{ knot(index % side), knot(index / side % side), knot(index / (side * side)) });
            const rgb = try self.average(point, index);
            word = @bitCast(@as(Linear, rgb) ++ [1]f32{@bitCast(self.cube.generation)});
            @atomicStore(u128, slot, word, .monotonic);
        }
        return @as(Entry, @bitCast(word))[0..3].*;
    }

    fn sample(self: *const Preview, point: *const sdr.Render, rgb: [3]u16) !Linear {
        var value: Vec = @splat(0);
        for (corners(rgb)) |corner| value += try self.vertex(point, corner.index) * @as(Vec, @splat(corner.weight));
        return value;
    }

    fn run(self: *Preview, start: usize, end: usize) void {
        var pixel: [1]Camera = undefined;
        const job = self.job;
        var point = job.*;
        point.camera = &pixel;
        point.width = 1;
        for (job.camera[start..end], job.pixels[start..end]) |rgb, *dst| {
            dst.* = self.sample(&point, bare(rgb)) catch {
                @atomicStore(bool, &self.failed, true, .monotonic);
                return;
            };
        }
    }
};

/// The grid's four vertices around a colour.
pub inline fn corners(rgb: [3]u16) [4]struct { index: usize, weight: f32 } {
    const r = axis[rgb[0]];
    const g = axis[rgb[1]];
    const b = axis[rgb[2]];
    const base = r.lo + g.lo * side + b.lo * side * side;
    // Descending fractions select the four corners of one tetrahedron.
    const Step = struct { stride: usize, t: f32 };
    var order = [3]Step{
        .{ .stride = 1, .t = r.fraction },
        .{ .stride = side, .t = g.fraction },
        .{ .stride = side * side, .t = b.fraction },
    };
    inline for (.{ 0, 1, 0 }) |k| {
        if (order[k].t < order[k + 1].t) std.mem.swap(Step, &order[k], &order[k + 1]);
    }
    // Nonnegative barycentric weights preserve channel order even
    // at rounding boundaries when only one vertex changes.
    const second = base + order[0].stride;
    const third = second + order[1].stride;
    return .{
        .{ .index = base, .weight = 1 - order[0].t },
        .{ .index = second, .weight = order[0].t - order[1].t },
        .{ .index = third, .weight = order[1].t - order[2].t },
        .{ .index = third + order[2].stride, .weight = order[2].t },
    };
}

const axis = blk: {
    @setEvalBranchQuota(100000);
    var entries: [65536]Axis = undefined;
    for (0..steps) |i| {
        const lo = knot(i);
        const hi = knot(i + 1);
        const span: f32 = @floatFromInt(hi - lo);
        for (lo..hi) |code| entries[code] = .{ .lo = i, .fraction = @as(f32, @floatFromInt(code - lo)) / span };
    }
    entries[65535] = .{ .lo = steps - 1, .fraction = 1 };
    break :blk entries;
};

pub fn render(job: *const sdr.Render, cache: ?*Cube, spread: ?*const Spread, tables: ?*const Tables) !void {
    // Concurrent readers never wait on or invalidate another render.
    const borrowed = cache != null and @cmpxchgStrong(bool, &cache.?.busy, false, true, .acquire, .monotonic) == null;
    const cube = if (borrowed) cache.? else try Cube.create();
    defer if (borrowed) @atomicStore(bool, &cube.busy, false, .release) else allocator.destroy(cube);
    cube.generation +%= 1;
    if (cube.generation <= 1) {
        @memset(&cube.words, 0);
        cube.generation = 1;
    }
    var preview = Preview{ .job = job, .cube = cube, .spread = spread, .tables = tables };
    const n = job.camera.len;
    @import("develop.zig").strips(&preview, n, @min(96, 1 + n / 16384), Preview.run);
    if (preview.failed) return error.InvalidSample;
}

// Pool the variance within each preview footprint by sensor brightness.
// A square-root axis keeps narrow bins near black.
pub const Curve = struct {
    const Bucket = struct { cov: Six = @splat(0), count: f64 = 0 };
    buckets: [256]Bucket = @splat(.{}),

    pub fn add(self: *Curve, pixel: Linear, covariance: [6]f32) void {
        const level = (pixel[0] + pixel[1] + pixel[2]) / 3;
        const b = &self.buckets[@min(255, @as(usize, @intFromFloat(@sqrt(level))))];
        b.cov += @as(Six, @floatCast(@as(@Vector(6, f32), covariance)));
        b.count += 1;
    }

    fn sample(response: *const @import("profile_render.zig").Response, x: f64) f64 {
        const pos = std.math.clamp(x, 0, 1) * (response.len - 1);
        const lo: usize = @intFromFloat(pos);
        return std.math.lerp(response[lo], response[@min(lo + 1, response.len - 1)], pos - @as(f64, @floatFromInt(lo)));
    }

    // Residual SD on four flat fields (linear ProPhoto 0.01, 0.04, 0.10,
    // 0.25) after each noise control at 0, 25, 50, 75 and 100. The spatial
    // pass follows the camera curve, so predict only the visible spread.
    fn remaining(amount: f32, levels: [5]f64) f64 {
        const x = @as(f64, amount) / 25;
        const i: usize = @min(3, @as(usize, @intFromFloat(x)));
        return std.math.lerp(levels[i], levels[i + 1], x - @as(f64, @floatFromInt(i)));
    }

    pub fn apply(self: *const Curve, table: *@import("profile_render.zig").Response, matrix: [3]Linear, neutral: [3]f64, ramp: f64, edits: *const @import("develop.zig").Settings, projection: *Projection) void {
        // Project native RGB covariance through the current white balance,
        // exposure and colour matrix. Share the mean channel variance across
        // the response to preserve neutral colours.
        var projected: Six = @splat(0);
        const luma = remaining(edits.luminance, .{ 1, 0.55638, 0.44918, 0.34068, 0.27836 });
        const colour = remaining(edits.chroma, .{ 1, 0.09653, 0.08244, 0.08180, 0.08154 });
        var y: [3]f64 = undefined;
        for (&y, 0..) |*v, c| v.* = @import("import_scene.zig").luminance(.{ matrix[0][c], matrix[1][c], matrix[2][c] });
        for (matrix) |row| {
            var scaled: [3]f64 = undefined;
            for (&scaled, y, row) |*v, grey, channel| v.* = grey * luma + (channel - grey) * colour;
            projected += Moments.outer(scaled);
        }
        projected *= Six{ 1, 1, 1, 2, 2, 2 };
        var sigma: [256]f64 = undefined;
        for (&sigma, 0..) |*sd, i| {
            var sum: Six = @splat(0);
            var n: f64 = 0;
            for (self.buckets[i -| 1..@min(i + 2, 256)]) |b| {
                sum += b.cov;
                n += b.count;
            }
            sd.* = @sqrt(@max(0, @reduce(.Add, sum * projected)) / (3 * @max(n, 1)));
        }
        // Convert neutral scene light back to sensor codes. Integrate the
        // two sides of the response before drawing the picture.
        projection.* = .{
            .response = table.*,
            .scale = 65535 * (neutral[0] + neutral[1] + neutral[2]) / (3 * ramp),
            .sigma = sigma,
        };
        for (table, 0..) |*value, i| value.* = projection.node(i, 1);
    }

    // A mask scales the spread as well as the light. Keep the sensor
    // bucket fixed and interpolate the same two nodes as Basic.
    pub const Projection = struct {
        response: @import("profile_render.zig").Response,
        scale: f64,
        sigma: [256]f64,

        fn node(self: *const Projection, i: usize, gain: f64) f64 {
            const x = @as(f64, @floatFromInt(i)) / (self.response.len - 1);
            const pos = std.math.clamp(@sqrt(self.scale / gain * x) - 0.5, 0, 255);
            const lo: usize = @intFromFloat(pos);
            const sd = gain * std.math.lerp(self.sigma[lo], self.sigma[@min(255, lo + 1)], pos - @as(f64, @floatFromInt(lo)));
            return (sample(&self.response, x - sd) + sample(&self.response, x + sd)) / 2;
        }

        const Local = struct {
            projection: *const Projection,
            gain: f64,

            fn at(self: Local, x: f64) f64 {
                const pos = x * 4096;
                const i: usize = @intFromFloat(pos);
                const a = self.projection.node(i, self.gain);
                if (i == 4096) return a;
                return a + (self.projection.node(i + 1, self.gain) - a) * (pos - @as(f64, @floatFromInt(i)));
            }
        };

        pub fn tone(self: *const Projection, rgb: [3]f64, gain: f64) [3]f64 {
            return @import("dcp_curve.zig").applyTone(rgb, Local{ .projection = self, .gain = gain }, Local.at);
        }
    };
};
