//! SDR rendering with the embedded Apple ProRaw profile.
//! Adobe Standard, Adobe Color and Monochrome use the separate SDR path.
const std = @import("std");
const phone = @import("iphone_dng.zig");
const frame = @import("iphone_frame.zig");
const Profile = @import("iphone_profile.zig").Profile;
const scene = @import("import_scene.zig");
const matrix = @import("dcp_matrix.zig");
const neutral = @import("dcp_neutral.zig");
const Pixel = [3]f64;
const Matrix = [9]f64;
const Camera = [3]u16;

fn transform(input: *const phone.Input) !Matrix {
    return embeddedMatrix(input.first, input.second, input.analog, null);
}

pub fn embeddedWhite(first: Matrix, second: Matrix, analog: Pixel) !struct { @import("dcp.zig").Profile, Pixel } {
    const calibration = @import("dcp.zig").Profile{
        .matrix1 = first,
        .matrix2 = second,
        .illuminant1 = 17,
        .illuminant2 = 21,
    };
    // The linear DNG is already balanced. Adapt to the requested white,
    // but always undo the original AnalogBalance exactly once.
    var reciprocal: Pixel = undefined;
    for (&reciprocal, analog) |*v, gain| v.* = 1 / gain;
    const white = try matrix.cameraWhite(reciprocal);
    return .{ calibration, white };
}

pub fn embeddedMatrix(first: Matrix, second: Matrix, analog: Pixel, custom: ?[2]f64) !Matrix {
    const calibration, const white = try embeddedWhite(first, second, analog);
    var m = if (custom) |selected|
        try neutral.customToProPhoto(calibration, white, selected)
    else
        try neutral.cameraToProPhoto(calibration, white);
    for (&m, 0..) |*v, i| v.* *= white[i % 3];
    return m;
}

fn linear(m: Matrix, camera: Camera, exposure: f64) Pixel {
    const r: f64 = @floatFromInt(camera[0]);
    const g: f64 = @floatFromInt(camera[1]);
    const b: f64 = @floatFromInt(camera[2]);
    var values: Pixel = undefined;
    for (&values, 0..) |*v, i| {
        const row = m[3 * i ..][0..3];
        v.* = @max(0, (r * row[0] + g * row[1] + b * row[2]) * (exposure / 65535));
    }
    return values;
}

const Sample = struct {
    rgb: Pixel,
    lab: Pixel,
};

// Horizontal partial sums for separable kernels. The 3 and 5 tap
// binomials isolate fine lightness detail. A 7 tap tent averages
// chroma over a larger area where there is little lightness detail.
const Vec = @Vector(3, f64);
const small = [7]f64{ 0, 0, 1, 2, 1, 0, 0 };
const medium = [7]f64{ 0, 1, 4, 6, 4, 1, 0 };
const large = [7]f64{ 1, 2, 3, 4, 3, 2, 1 };

const Sums = struct {
    low: f64 = std.math.inf(f64),
    high: f64 = -std.math.inf(f64),
    narrow: f64 = 0,
    square: f64 = 0,
    mid: Vec = @splat(0),
    wide: Vec = @splat(0),

    fn add(self: *Sums, other: Sums, comptime i: usize) void {
        if (medium[i] > 0) {
            self.low = @min(self.low, other.low);
            self.high = @max(self.high, other.high);
        }
        self.narrow += small[i] * other.narrow;
        self.square += medium[i] * other.square;
        self.mid += @as(Vec, @splat(medium[i])) * other.mid;
        self.wide += @as(Vec, @splat(large[i])) * other.wide;
    }
};

const Site = struct {
    sample: Sample,
    sums: Sums,
};

fn horizontal(row: []const Sample, x: usize) Site {
    var sums = Sums{};
    inline for (0..7) |i| {
        const lab = row[@min((x + i) -| 3, row.len - 1)].lab;
        sums.add(.{ .low = lab[0], .high = lab[0], .narrow = lab[0], .square = lab[0] * lab[0], .mid = lab, .wide = lab }, i);
    }
    return .{ .sample = row[x], .sums = sums };
}

fn detail(rows: [7][]const Site, x: usize) Sample {
    const sample = rows[3][x].sample;
    if (scene.atEndpoint(sample.rgb)) return sample;
    var sums = Sums{};
    inline for (0..7) |i| sums.add(rows[i][x].sums, i);
    const mid = sums.mid / @as(Vec, @splat(256));
    const wide = sums.wide / @as(Vec, @splat(256));
    const l = sample.lab[0];
    const variance = @max(0, sums.square / 256 - mid[0] * mid[0]);
    // Half an L* unit of local standard deviation gives equal weights.
    const flat = 0.25 / (variance + 0.25);
    const fine = l - 2 * (sums.narrow / 16) + mid[0];
    // In textured areas damp the finest band in shadows and restore
    // more in midtones. Keep the original response near white and
    // where the 5-tap neighbourhood is uniform.
    const tone = std.math.clamp((l - 30) / 10, -1, 1) * std.math.clamp((95 - l) / 25, 0, 1);
    const suppression = 0.125 + 0.625 * flat - (1 - flat) * tone / 16;
    const band = l - mid[0] - suppression * fine;
    const limit = 6.25;
    const change = (2.25 - 1.125 * flat) * band / @sqrt(1 + band * band / (limit * limit));
    // Fade out overshoot on high-contrast steps. By 60 L* the result
    // must lie inside the range of the five-tap lightness kernel.
    const bound = std.math.clamp(l + change, sums.low, sums.high);
    const guard = std.math.clamp((sums.high - sums.low - 48) / 12, 0, 1);
    const boost = change + guard * (bound - l - change);
    const mean = mid + @as(Vec, @splat(flat)) * (wide - mid);
    const scale = @max(0, 1 + 1.375 * (0.5 * (l - mean[0]) + 0.25 * boost) / (mean[0] + 16));
    const lab = Pixel{ l + boost, mean[1] * scale, mean[2] * scale };
    const rgb = scene.fromLab(lab);
    return if (scene.atEndpoint(rgb)) sample else .{ .rgb = rgb, .lab = lab };
}

// Dampen colour noise after sharpening. Weight shadows most strongly,
// and restrict the highlight correction to modest colour differences.
// In midtones smooth hue more than saturation. The regularised
// projection fades to isotropic smoothing near neutral. Each of the four
// neighbours contributes at most 1/8. The weights are empirical.
fn smooth(rows: [3][]const Sample, x: usize) Pixel {
    const row = rows[1];
    const sample = row[x];
    if (scene.atEndpoint(sample.rgb)) return sample.rgb;
    const l, const a, const b = sample.lab;
    const q = l / 24;
    const dark = 1 / (1 + q * q * q * q);
    const light = l / 100;
    const square = light * light;
    const high = square * square * square * square;
    const hue = 0.5 * (1 - dark) * (1 - high);
    const neighbors = [_]Pixel{ row[x -| 1].lab, row[@min(x + 1, row.len - 1)].lab, rows[0][x].lab, rows[2][x].lab };
    var da: f64 = 0;
    var db: f64 = 0;
    for (neighbors) |p| {
        const u = p[1] - a;
        const v = p[2] - b;
        const g = u * u + v * v;
        const mid = 4 * g / ((1 + g) * (1 + g));
        const strength = g * g / (g * g + 0.125);
        const radial = (a * u + b * v) / (1 + a * a + b * b);
        const weight = dark + (1 - dark) * high * mid;
        da += strength * (weight * u + hue * (u - radial * a));
        db += strength * (weight * v + hue * (v - radial * b));
    }
    const rgb = scene.fromLab(.{ l, a + da / 8, b + db / 8 });
    return if (scene.atEndpoint(rgb)) sample.rgb else rgb;
}

const sdr = @import("sdr_profile.zig");
const Scratch = struct {
    detailed: [3][]Sample,
    row: []Sample,
    ring: [7][]Site,
};

// Both offsets are empirical. Compress the last 4% of the linear
// range slightly, keeping the mapping continuous into overexposure.
fn level(value: f64) f64 {
    const black = 0.005;
    // A fixed subtraction can erase the entire signal before the file's
    // tone curve. Join the straight line at twice the offset with a
    // quadratic that preserves both its value and its slope there.
    if (value <= 0) return 0;
    if (value < 2 * black) return value * value / (4 * black * (1 - black));
    const v = (value - black) / (1 - black);
    const shoulder = 0.002 * std.math.clamp((v - 0.96) / 0.04, 0, 1);
    return std.math.clamp(v - shoulder, 0, 1);
}

// Full and reduced frames both start from linear camera samples. Only
// native resolution runs the spatial detail filters after the profile.
pub const Tone = struct {
    profile: Profile,
    m: Matrix,
    exposure: f64,
    shadow_tint: f32 = 0,

    pub fn apply(self: *const Tone, camera: Camera, x: usize, y: usize) Pixel {
        var rgb = @import("develop_calibration.zig").shadows(linear(self.m, camera, self.exposure), self.shadow_tint);
        const gain = self.profile.gain(x, y, rgb);
        // Preserve over-range values until after gain and compression.
        for (&rgb) |*v| v.* = level(v.* * gain);
        const toned = self.profile.curve.apply(rgb);
        if (!scene.atEndpoint(toned)) return toned;
        const original = linear(self.m, camera, self.exposure);
        var result = toned;
        for (&result, original) |*v, light| {
            if (v.* == 1) v.* = @max(1, (light * gain - 0.005) / 0.995 - 0.002);
        }
        return result;
    }

    pub fn finish(self: Tone, camera: []const Camera, output: []sdr.Linear) !void {
        const job = Render{ .tone = self, .camera = camera, .output = output };
        try job.run(std.heap.page_allocator);
    }
};

const Render = struct {
    tone: Tone,
    camera: []const Camera,
    output: []sdr.Linear,

    fn row(self: *const Render, y: usize, dst: []Sample) void {
        const width = self.tone.profile.width;
        for (dst, self.camera[y * width ..][0..width], 0..) |*out, c, x| {
            const toned = self.tone.apply(c, x, y);
            var guide = toned;
            for (&guide) |*v| v.* = std.math.clamp(v.*, 0, 1);
            out.* = .{ .rgb = toned, .lab = scene.toLab(guide) };
        }
    }

    fn strip(self: *const Render, start: usize, stop: usize, scratch: *Scratch) void {
        const height = self.tone.profile.height;
        // One extra row on each side for chroma, three for detail.
        const first = start -| 1;
        const last = @min(stop + 1, height);
        for (first..last + 6) |i| {
            // Read four rows ahead. At the bottom, finish all clamped reads before writing the last row.
            const y = @min(i -| 3, height - 1);
            self.row(y, scratch.row);
            for (scratch.ring[i % 7], 0..) |*site, x| site.* = horizontal(scratch.row, x);
            if (i < first + 6) continue;
            const center = i - 6;
            var rows: [7][]const Site = undefined;
            for (&rows, 0..) |*r, j| r.* = scratch.ring[(center + j) % 7];
            for (scratch.detailed[center % 3], 0..) |*pixel, x| pixel.* = detail(rows, x);
            if (center <= start) continue;
            self.write(scratch, center - 1);
        }
        if (stop == height) self.write(scratch, height - 1);
    }

    fn write(self: *const Render, scratch: *const Scratch, y: usize) void {
        const width = self.tone.profile.width;
        const height = self.tone.profile.height;
        var neighbors: [3][]const Sample = undefined;
        for (&neighbors, 0..) |*line, i| line.* = scratch.detailed[@min((y + i) -| 1, height - 1) % 3];
        for (self.output[y * width ..][0..width], 0..) |*out, x| out.* = sdr.narrow(smooth(neighbors, x));
    }

    fn run(self: *const Render, allocator: std.mem.Allocator) !void {
        const count = 5;
        const height = self.tone.profile.height;
        const width = self.tone.profile.width;
        var scratch: [count]Scratch = undefined;
        const samples = try allocator.alloc(Sample, count * 4 * width);
        defer allocator.free(samples);
        const sites = try allocator.alloc(Site, count * 7 * width);
        defer allocator.free(sites);
        for (&scratch, 0..) |*work, i| {
            work.row = samples[4 * i * width ..][0..width];
            for (&work.detailed, 0..) |*line, j| line.* = samples[(4 * i + 1 + j) * width ..][0..width];
            for (&work.ring, 0..) |*line, j| line.* = sites[(7 * i + j) * width ..][0..width];
        }
        var threads: [count - 1]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads, 0..) |*thread, i| {
            thread.* = try std.Thread.spawn(.{}, strip, .{ self, i * height / count, (i + 1) * height / count, &scratch[i] });
            started += 1;
        }
        self.strip((count - 1) * height / count, height, &scratch[count - 1]);
    }
};

// Validate the layout and colour processing without decoding tiles or
// allocating either full-resolution frame. Tile decoding can still fail.
pub export fn sg_iphone_import_check(raw: [*]const u8, len: usize) c_int {
    const bytes = raw[0..len];
    const allocator = std.heap.page_allocator;
    const input = phone.parse(bytes) catch return 1;
    // The file identifies a supported ProRAW layout. Missing or invalid
    // profile data must fail this export instead of changing decoders.
    const profile = Profile.init(allocator, bytes, &input) catch return 3;
    defer profile.deinit(allocator);
    _ = transform(&input) catch return 3;
    return 0;
}

test "embedded import rejects invalid DNGs before decoding" {
    try std.testing.expectEqual(@as(c_int, 1), sg_iphone_import_check("", 0));
    const truncated = "MM\x00*\x00\x00\x00\x08";
    try std.testing.expectEqual(@as(c_int, 1), sg_iphone_import_check(truncated, truncated.len));
}

test "embedded matrix undoes analog balance once and keeps headroom for gain" {
    var input: phone.Input = undefined;
    input.first = .{ 0.8, 0.1, 0, 0, 1, 0, 0, -0.1, 0.9 };
    input.second = .{ 0.76, 0.1, 0.01, -0.1, 1.05, 0.06, 0.02, -0.07, 0.9 };
    input.analog = .{ 1.0 / 0.8961515711721773, 1, 1.0 / 0.5087875681266146 };
    const m = try transform(&input);
    for (linear(m, @splat(65535), 2)) |v| try std.testing.expectApproxEqAbs(@as(f64, 2), v, 1e-10);
    input.first = @splat(0);
    try std.testing.expectError(error.InvalidMatrix, transform(&input));
}

test "import detail holds constant colour at the border and protects clipped samples" {
    const rgb = Pixel{ 0.1, 0.2, 0.3 };
    var pixels = [1]Sample{.{ .rgb = rgb, .lab = scene.toLab(rgb) }};
    var sites = [1]Site{horizontal(&pixels, 0)};
    const rows: [7][]const Site = @splat(&sites);
    for (detail(rows, 0).rgb, rgb) |a, b| try std.testing.expectApproxEqAbs(b, a, 1e-12);
    sites[0].sample.rgb = .{ 0.1, 0.1, 1 };
    try std.testing.expectEqual(sites[0].sample.rgb, detail(rows, 0).rgb);
    pixels[0].rgb = .{ 0.95, 0.95, 0.95 };
    pixels[0].lab = scene.toLab(pixels[0].rgb);
    sites[0].sample = pixels[0];
    try std.testing.expectEqual(pixels[0].rgb, detail(rows, 0).rgb);
}

test "high contrast steps retain both plateaus without a lightness halo" {
    var pixels: [12]Sample = undefined;
    var sites: [12]Site = undefined;
    for (&pixels, 0..) |*sample, x| {
        const lab = Pixel{ if (x < 6) 10 else 90, 0, 0 };
        sample.* = .{ .rgb = scene.fromLab(lab), .lab = lab };
    }
    for (&sites, 0..) |*site, x| site.* = horizontal(&pixels, x);
    for (pixels, 0..) |pixel, x| {
        const result = detail(@splat(&sites), x).rgb;
        try std.testing.expectApproxEqAbs(pixel.lab[0], scene.toLab(result)[0], 1e-10);
    }
}

test "embedded import preserves faint signal and rolls off near white" {
    try std.testing.expectEqual(@as(f64, 0), level(0));
    try std.testing.expect(level(0.001) > 0 and level(0.001) < level(0.004));
    try std.testing.expectApproxEqAbs(@as(f64, 0.96), level(0.005 + 0.995 * 0.96), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.998), level(1), 1e-12);
    try std.testing.expectEqual(@as(f64, 1), level(1.01));
    for (0..4096) |i| {
        const x = @as(f64, @floatFromInt(i)) / 4000;
        try std.testing.expect(level(x) <= level(x + 0.00025));
    }
}

fn testSample(lab: Pixel) Sample {
    return .{ .rgb = scene.fromLab(lab), .lab = lab };
}

test "import suppresses shadow colour noise without shifting lightness or endpoints" {
    const gray = testSample(.{ 12, 0, 0 });
    const tint = testSample(.{ 12, 1, -1 });
    var row = [_]Sample{ gray, tint, gray };
    const blank: [3]Sample = @splat(gray);
    const rows = [3][]const Sample{ &blank, &row, &blank };
    const lab = scene.toLab(smooth(rows, 1));
    try std.testing.expectApproxEqAbs(@as(f64, 12), lab[0], 1e-10);
    try std.testing.expect(lab[1] >= 0.5 and lab[1] < 0.6);
    try std.testing.expectApproxEqAbs(-lab[1], lab[2], 1e-10);
    row[1] = gray;
    for (smooth(rows, 0), gray.rgb) |a, b| try std.testing.expectApproxEqAbs(b, a, 1e-12);
    for ([_]Pixel{ .{ 0, 0.1, 0.2 }, .{ 1, 0.9, 0.8 } }) |rgb| {
        row[1] = .{ .rgb = rgb, .lab = scene.toLab(rgb) };
        try std.testing.expectEqual(rgb, smooth(rows, 1));
    }
}

test "colour smoothing preserves bright steps on both axes" {
    const bright = testSample(.{ 96, 0, 0 });
    const low = testSample(.{ 10, 0, 0 });
    const flat: [3]Sample = @splat(bright);
    const dark: [3]Sample = @splat(low);
    const step = [_]Sample{ low, bright, bright };
    for ([_][3][]const Sample{ @splat(&step), .{ &dark, &flat, &flat } }) |rows| {
        const lab = scene.toLab(smooth(rows, 1));
        try std.testing.expectApproxEqAbs(@as(f64, 96), lab[0], 1e-10);
    }
}

test "midtone hue noise is damped more than variation along a hue" {
    const center = testSample(.{ 50, 10, 0 });
    const shifted = testSample(.{ 50, 11, 1 });
    const row = [_]Sample{ shifted, center, shifted };
    const sides: [3]Sample = @splat(shifted);
    const lab = scene.toLab(smooth(.{ &sides, &row, &sides }, 1));
    try std.testing.expectApproxEqAbs(@as(f64, 50), lab[0], 1e-10);
    try std.testing.expect(lab[1] > 10 and lab[1] - 10 < lab[2]);
    try std.testing.expect(lab[2] <= 0.5);
}

test "import restores more fine texture in midtones than in shadows and highlights" {
    var gains: [3]f64 = undefined;
    for ([_]f64{ 15, 50, 96 }, &gains) |l, *gain| {
        var pixels: [7]Sample = @splat(testSample(.{ l, 0, 0 }));
        pixels[3] = testSample(.{ l + 1, 0, 0 });
        var sites: [7]Site = undefined;
        for (&sites, 0..) |*site, x| site.* = horizontal(&pixels, x);
        gain.* = detail(@splat(&sites), 3).lab[0] - l;
    }
    try std.testing.expect(gains[0] > 1);
    try std.testing.expect(gains[0] < gains[2] and gains[2] < gains[1]);
}

pub const Tuning = enum(u32) { new, depth, fuller };

// Map coordinates refer to the clockwise sensor plane. A reduction can
// already include a quarter turn, and a meter sample only part of it.
pub const Start = struct {
    field: Profile,
    baseline: f64,
    iso: u32,
    width: usize,
    height: usize,
    placement: Placement,

    pub const Placement = struct {
        turn: @import("raw_rotation.zig").Rotation = .none,
        left: usize = 0,
        top: usize = 0,
        width: usize = 0,
        height: usize = 0,
    };

    pub fn apply(self: Start, i: usize, capture: Pixel, gain: f64) Pixel {
        const p = self.placement;
        const col = i % self.width + p.left;
        const row = i / self.width + p.top;
        const w = @max(self.width, p.width);
        const h = @max(self.height, p.height);
        const x, const y = switch (p.turn) {
            .left => .{ h - 1 - row, col },
            .right => .{ row, w - 1 - col },
            else => .{ col, row },
        };
        // The map uses fractions of the image. Evaluate the centre of
        // this sample, without snapping to a native pixel on reductions.
        var field = self.field;
        field.width, field.height = p.turn.size(w, h);
        return colourStart(field, capture, x, y, gain, self.iso, field.tuning);
    }
};

// Read gain at capture brightness, before Basic or mask Exposure.
fn colourStart(field: Profile, capture: Pixel, x: usize, y: usize, exposure: f64, iso: u32, version: Tuning) Pixel {
    const gain = field.gain(x, y, capture);
    // For positive edits this has slope exposure at zero and fixes one.
    // For darkening, keep over-range light available until after the edit.
    const shoulder = @max(0, exposure * exposure - 1);
    var rgb: Pixel = undefined;
    for (&rgb, capture) |*out, v| {
        const light = v * gain;
        const t = std.math.clamp(light, 0, 1);
        out.* = level(light * exposure / @sqrt(1 + shoulder * t * t));
    }
    const base = field.curve.apply(rgb);
    if (version == .new or iso >= 800) return base;

    // Keep shadow noise and high sensitivity captures on the original
    // curve. Ease into the change over the stop below ISO 800.
    const l, const a, const b = scene.toLab(base);
    const weight = ramp(@as(f64, @floatFromInt(800 - iso)) / 400) * ramp((l - 15) / 25);
    if (weight == 0) return base;

    // Anchor the curve at the brightest channel. Bend the lower channels
    // down, retaining their order and evaluating the middle one directly
    // to reduce the hue drift from interpolation. Leave greys alone.
    const peak = @max(base[0], base[1], base[2]);
    const chroma = @sqrt(a * a + b * b);
    const colour = weight * ramp((chroma - 12) / 30);
    const extra = if (version == .fuller) weight * ramp((chroma - 8) / 16) *
        (0.065 + 0.7 * ramp((chroma - 35) / 33)) else 0;
    var result: Pixel = undefined;
    var denser: Pixel = undefined;
    for (&result, &denser, rgb, base) |*out, *strong, c, v| {
        const curved = v + 0.375 * colour * (field.curve.eval(c) - v);
        const gap = 1 - curved / peak;
        out.* = curved / (1 + 0.125 * colour * gap);
        strong.* = curved / (1 + (0.125 * colour + extra) * gap);
    }
    // Share the same lightness. Scaling linear RGB here would take
    // colour back out of bright midtones, especially pale blues.
    if (l <= 35 and extra == 0) return result;
    var lab = scene.toLab(if (extra > 0) denser else result);
    if (extra > 0) lab[0] = scene.toLab(result)[0];
    lab[0] -= 1.5 * weight * ramp((l - 35) / 25) * ramp((100 - l) / 15);
    const deeper = scene.fromLab(lab);
    if (result[0] == result[1] and result[1] == result[2]) return @splat(deeper[2]);
    for (&result, deeper) |*out, c| out.* = std.math.clamp(c, 0, 1);
    return result;
}

fn ramp(value: f64) f64 {
    const t = std.math.clamp(value, 0, 1);
    return t * t * (3 - 2 * t);
}

test "ProRAW at plus two stops still separates sunlit surfaces" {
    const field = try @import("iphone_profile.zig").testProfile(false);
    defer field.deinit(std.testing.allocator);
    const dark = colourStart(field, @splat(0.375), 0, 0, 4, 100, field.tuning);
    const light = colourStart(field, @splat(0.5), 0, 0, 4, 100, field.tuning);
    try std.testing.expect(dark[0] < light[0] and light[0] < 1);
}

test "ProRAW Exposure still lifts a blue sky with one channel at white" {
    const field = try @import("iphone_profile.zig").testProfile(false);
    defer field.deinit(std.testing.allocator);
    const sky = Pixel{ 0.125, 0.25, 1 };
    const base = colourStart(field, sky, 0, 0, 1, 100, field.tuning);
    const brighter = colourStart(field, sky, 0, 0, 4, 100, field.tuning);
    try std.testing.expect(brighter[0] > base[0] and brighter[1] > base[1]);
    try std.testing.expect(brighter[0] < brighter[1] and brighter[1] < brighter[2]);
}

test "ProRAW tunings preserve greys and agree at high ISO" {
    const field = try @import("iphone_profile.zig").testProfile(true);
    defer field.deinit(std.testing.allocator);
    const rgb = Pixel{ 0.69, 0.46, 0.28 };
    const depth = scene.toLab(colourStart(field, rgb, 0, 0, 1, 100, .depth));
    const fuller = scene.toLab(colourStart(field, rgb, 0, 0, 1, 100, .fuller));
    try std.testing.expectApproxEqAbs(depth[0], fuller[0], 1e-6);
    try std.testing.expect(fuller[1] > depth[1]);
    for ([_]Tuning{ .new, .depth, .fuller }) |choice| {
        try std.testing.expectEqual(colourStart(field, rgb, 0, 0, 4, 800, .new), colourStart(field, rgb, 0, 0, 4, 800, choice));
        const grey = colourStart(field, @splat(0.5), 0, 0, 1, 100, choice);
        try std.testing.expectEqual(grey[0], grey[1]);
        try std.testing.expectEqual(grey[0], grey[2]);
    }
}
