// As-shot SDR exports, using a caller-supplied standalone DCP.
const std = @import("std");
const pages = @import("pages.zig");
const rebuilt = @import("rebuilt_area.zig");
const dng = @import("dng_warp.zig");
const cr2 = @import("cr2_ifd.zig");
const canon_shadow = @import("canon_shadow.zig");
const canon = @import("canon_frame.zig");
const mono_projection = @import("mono_projection.zig");
const canon_mono = @import("canon_mono.zig");
const zr = @import("zr_correct.zig");
const gr3 = @import("gr3_dng.zig");
const q3_detail = @import("q3_detail.zig");
const q3_noise = @import("q3_import_noise.zig");
const gr3_mono = @import("gr3_mono.zig");
const gr3_detail = @import("gr3_detail.zig");
const bayer = @import("bayer.zig");
const q3 = @import("q3_render.zig");
const matrix = @import("dcp_matrix.zig");
const profiles = @import("dcp.zig");
const profile = @import("profile_render.zig");
const maps = @import("dcp_map.zig");
const headroom = @import("profile_headroom.zig");
const curves = @import("dcp_curve.zig");
const Transform = @import("profile_probe.zig").Transform;
const Camera = [3]u16;
const Stored = @import("sample.zig").Camera;
const Scale = @import("sample.zig").Scale;
const bare = @import("sample.zig").bare;
const wrap = @import("sample.zig").wrap;
const RGB = [3]f64;
pub const workers = 8;
const enhanced = @import("enhanced_profile.zig");
const detail = @import("colour_detail.zig");
const gamut = @import("gamut.zig");
const scene = @import("import_scene.zig");
const import_texture = @import("import_texture.zig");
const sharpen = @import("import_sharpen.zig");
const Treatment = enum { srgb, prophoto, monochrome, sony_mono_noise, imported };

pub fn decodePixel(table: *const [65536]f64, rgb: Camera) RGB {
    return .{ table[rgb[0]], table[rgb[1]], table[rgb[2]] };
}

// Mirror the RGB16 boundary in the offline sharpen-lightness treatment.
// Protect original and newly clipped samples, including single-channel clips.
fn sharpenLightness(table: *const [65536]f64, rgb: Camera, sharp: Camera) Camera {
    if (std.mem.eql(u16, &rgb, &sharp)) return rgb;
    var lab = scene.toLab(decodePixel(table, rgb));
    lab[0] = scene.toLab(decodePixel(table, sharp))[0];
    return protectedCodes(rgb, lab);
}

pub fn protectedCodes(rgb: Camera, lab: RGB) Camera {
    const values = scene.fromLab(lab);
    var result: Camera = undefined;
    for (rgb, values, &result) |original, value, *code| {
        code.* = proPhoto(value);
        if (original == 0 or original == 65535 or code.* == 0 or code.* == 65535) return rgb;
    }
    return result;
}

pub const proPhoto = scene.proPhoto;
const proPhotoCodes = scene.proPhotoCodes;

pub fn decodeTable(table: *[65536]f64) void {
    for (table, 0..) |*v, i| v.* = std.math.pow(f64, @as(f64, @floatFromInt(i)) / 65535.0, 461.0 / 256.0);
}

const Tables = struct {
    encoding: Encoding,
    response: profile.Response,
    decode: [65536]f64,
};

// Publish immutable tables once, including when concurrent previews start.
pub fn tables() *const Tables {
    const Cache = struct {
        var data: Tables = undefined;
        var ready = std.atomic.Value(bool).init(false);
        var lock: std.atomic.Mutex = .unlocked;
    };
    if (!Cache.ready.load(.acquire)) {
        while (!Cache.lock.tryLock()) std.atomic.spinLoopHint();
        defer Cache.lock.unlock();
        if (!Cache.ready.load(.monotonic)) {
            profile.sg_fitted_response(&Cache.data.response);
            decodeTable(&Cache.data.decode);
            Cache.data.encoding.build();
            Cache.ready.store(true, .release);
        }
    }
    return &Cache.data;
}

// Keep the full active area until bicubic correction has sampled the margins.
// Only the upright crop and one strip of floating point codes are needed here.
pub fn corrected(allocator: std.mem.Allocator, data: []const u8, geometry: [17]f64, neutral: RGB, w: usize, h: usize, relative: bool, noise: bayer.Q3Noise, model: ?*?@import("raw_noise.zig").Model, shadows: ?*@import("raw_shadows.zig").Grid) ![]Stored {
    const frame = if (relative)
        try q3.relativeFrame(allocator, data, h > w, neutral, noise, model, shadows)
    else
        try q3.cameraFrame(allocator, data, h > w, neutral);
    defer pages.discard(allocator, frame);
    const camera = try pages.buffer(allocator, Stored, w * h);
    errdefer pages.discard(allocator, camera);
    const warp = @import("warp_probe.zig");
    const projection = q3.cameraProjection(geometry, h > w, if (shadows) |grid| grid.scale else .{});
    try warp.cameraCrop(allocator, frame, camera, w, projection);
    if (shadows) |grid| grid.map = projection;
    return camera;
}

// Require all channels in the top 1/16 of the encoded range. Limit
// the mix to a quarter, fading back out over the last 64 alternate
// codes to keep sensor white. The maximum drop is 16 codes.
const r6_start = 65535 - 4096;
fn r6Drop(low: u16, peak: u16, alternate: u16) u8 {
    const amount: u32 = @min(low -| r6_start, 64 * (65535 - @as(u32, alternate)));
    const delta = amount * @min(64, peak -| alternate);
    return @intCast((delta + 8192) / 16384);
}

// Mix at most a quarter of the hue projection into the late D50
// code. Fade from black and leave the separate highlight pass alone.
fn r6Hue(late: u16, early: u16, weight: u32) u16 {
    const fade: u32 = @min(late, 4096, r6_start -| late);
    const gain = (weight * fade + 2048) / 4096;
    const distance: u32 = @max(late, early) - @min(late, early);
    const offset: u16 = @intCast((gain * distance + 8192) / 16384);
    return if (late < early) late + offset else late - offset;
}

// D50 underweights saturated lights, especially blue, when applied
// after both tone curves. Preserve small differences and fade in the
// earlier hue estimate above the shadows. Never create a white clip.
pub fn monoLights(late: u16, early: u16) u16 {
    const lift: u32 = (early -| late) -| 256;
    const weight: u32 = @min(8192, late -| 8192);
    return late + @as(u16, @intCast((lift * weight + 4096) / 8192));
}

test "Monochrome lights preserve endpoints, shadows, small changes and code order" {
    try std.testing.expectEqual(8192, monoLights(8192, 65535));
    try std.testing.expectEqual(32768, monoLights(32768, 33024));
    try std.testing.expectEqual(40000, monoLights(32768, 40256));
    var previous: u16 = 0;
    for (0..65536) |i| {
        const base: u16 = @intCast(i);
        const code = monoLights(base, 65535);
        try std.testing.expect(code >= previous and code >= base);
        if (base < 65535) try std.testing.expect(code < 65535);
        previous = code;
    }
}

test "R6 hue blend is bounded, symmetric and preserves clipped sites" {
    try std.testing.expectEqual(21000, r6Hue(20000, 24000, 4096));
    try std.testing.expectEqual(19000, r6Hue(20000, 16000, 4096));
    try std.testing.expectEqual(20500, r6Hue(20000, 24000, 2048));
    try std.testing.expectEqual(20000, r6Hue(20000, 24000, 0));
    try std.testing.expectEqual(2304, r6Hue(2048, 4096, 4096));
    try std.testing.expectEqual(61439, r6Hue(61439, 0, 4096));
    for (0..65536) |i| {
        const code: u16 = @intCast(i);
        try std.testing.expectEqual(code, r6Hue(code, code, 4096));
        for ([_]u16{ 0, 65535 }) |end| {
            const result = r6Hue(code, end, 4096);
            try std.testing.expectEqual(code == 0, result == 0);
            try std.testing.expectEqual(code == 65535, result == 65535);
        }
    }
}

fn r6MonoHighlight(plain: u16, alternate: u16) u16 {
    return plain - r6Drop(plain, plain, alternate);
}

test "R6 Color requires all channels bright and a lower alternate peak" {
    try std.testing.expectEqual(0, r6Drop(61439, 65535, 65471));
    try std.testing.expectEqual(8, r6Drop(63487, 65535, 65471));
    try std.testing.expectEqual(0, r6Drop(65000, 65471, 65535));
    try std.testing.expectEqual(16, r6Drop(65535, 65535, 64000));
}

test "R6 Monochrome preserves midtones and tapers the correction at white" {
    try std.testing.expectEqual(61439, r6MonoHighlight(61439, 60000));
    try std.testing.expectEqual(65535, r6MonoHighlight(65535, 65527));
    try std.testing.expectEqual(65519, r6MonoHighlight(65535, 65471));
    try std.testing.expectEqual(64000, r6MonoHighlight(64000, 65000));
    try std.testing.expectEqual(63479, r6MonoHighlight(63487, 63231));
    for ([_]u16{ 0, 61000, 65000, 65510, 65535 }) |alternate| {
        var last: u16 = r6_start;
        for (r6_start + 1..65536) |i| {
            const plain: u16 = @intCast(i);
            const result = r6MonoHighlight(plain, alternate);
            try std.testing.expect(result >= last and result <= plain);
            last = result;
        }
    }
}

// On GR III +1 EV Monochrome, projecting the Look to D50 luminance
// leaves saturated blues too dark. Correct only strong blue excess.
// Capping the multiplier at 1/8 keeps both red and green monotone:
// the steepest negative slope is 1/4, less than either Y coefficient.
fn gr3MonoLuminance(rgb: RGB) f64 {
    const y = scene.luminance(rgb);
    const blue = @max(0, rgb[2] - @max(1.0 / 3.0, 2 * rgb[0], 2 * rgb[1]));
    return y + @min(y, 0.125) * blue;
}

test "GR III plus one Monochrome retains neutrals and lifts only strong blue" {
    for ([_]RGB{ .{ 0, 0, 0 }, .{ 1, 1, 1 }, .{ 0.04, 0.05, 0.3 }, .{ 0.3, 0.1, 0.6 }, .{ 0.1, 0.3, 0.6 } }) |rgb|
        try std.testing.expectEqual(scene.luminance(rgb), gr3MonoLuminance(rgb));
    const blue = RGB{ 0.125, 0.125, 0.5 };
    try std.testing.expectApproxEqAbs(scene.luminance(blue) + 1.0 / 48.0, gr3MonoLuminance(blue), 1e-12);
    for (0..3) |channel| {
        var previous: f64 = 0;
        for (0..257) |i| {
            var pixel = blue;
            pixel[channel] = @as(f64, @floatFromInt(i)) / 256;
            const y = gr3MonoLuminance(pixel);
            try std.testing.expect(y >= previous and y <= 1);
            previous = y;
        }
    }
}

pub const Linear = [3]f32;

pub fn narrow(rgb: RGB) Linear {
    return @as(@Vector(3, f32), @floatCast(@as(@Vector(3, f64), rgb)));
}

pub fn extendEndpoints(value: RGB, scene_rgb: RGB) Linear {
    var result = value;
    for (&result, scene_rgb) |*v, light| {
        if (v.* == 1) v.* = @max(1, light);
        if (v.* == 0) v.* = @min(0, light);
    }
    return narrow(result);
}

/// The exposure that Colour gives a camera. Its whole gain counts at black and
/// nothing at sensor white, as a plain multiplier would clip the brightest stop.
pub const Exposure = struct {
    gain: f64 = 1,
    /// Some captures need light in the shadows, but the sky is already at white.
    /// Fades a quarter stop out by quarter scale.
    lift: bool = false,

    pub fn at(self: Exposure, x: f64) f64 {
        // Straight on above white.
        if (x >= 1) return 1 + (x - 1) / self.gain;
        const shadow = @max(0, 1 - 4 * x);
        const scale = if (self.lift) self.gain * (1 + (@exp2(0.25) - 1) * shadow * shadow) else self.gain;
        return scale * x / (1 + (scale - 1) * x);
    }
};

pub const Render = struct {
    start: ?@import("iphone_import.zig").Start = null,
    pixels: []Linear = &.{},
    camera: []Stored,
    codes: Scale,
    area: ?*const rebuilt.Area = null,
    part: ?rebuilt.Part = null,
    averages: []const Linear = &.{},
    rgba: [][4]u16,
    width: usize,
    transform: Transform,
    ramp: f64,
    local: ?*const @import("masks.zig").Frame = null,
    rotation: @import("raw_rotation.zig").Rotation = .none,
    noise: ?*const @import("raw_preview.zig").Curve.Projection = null,
    sensor: union(enum) { matrix_only: union(enum) { colour, soften_white: f64, dng: struct { amount: f64, weight: f64 } }, iphone: ?profile.Phone, gr3_shoulder: headroom.PatchShoulder, r6: headroom.PatchShoulder, q3: headroom.PatchShoulder, a7iv: headroom.PatchShoulder, zr: headroom.PatchShoulder, gr3: enum { standard, iso500, detail }, canon5d4: ?headroom.PatchShoulder },
    black: f64 = 0,
    pooled_black: f64 = 0,
    red: [2]f64 = @splat(0),
    soften_green: bool = false,
    sony_hues: bool = false,
    nikon_blue: struct { green: f64 = 0, blue: f64 = 0, start: f64 = 0 } = .{},
    estimated_cr3: bool = false,
    response: *const profile.Response,
    film: @import("film_profile.zig").Profile = .{},
    film_response: ?*const profile.Response = null,
    exposure: Exposure = .{},

    treatment: Treatment = .srgb,
    look: ?enhanced.Look = null,
    decode: ?*const [65536]f64 = null,

    q3_detail_pass: bool = false,
    q3_weights: ?RGB = null,
    texture: ?import_texture.Mode = null,
    import_iso: u32 = 0,
    scale: f64 = 1,
    canon_bias: f64 = 0,
    // How much more light the sensor saw than the values say. More than 1
    // only for a panorama, which holds them down to keep highlights.
    capture: f64 = 1,
    canon_mono_pass: bool = false,
    canon_projection: ?bool = null,
    // How much of the +1 EV highlight curve a reduced frame needs.
    canon_plus: f64 = 0,
    hue_projection: bool = false,
    r6_hue_weight: ?u32 = null,
    mono_noise: f64 = 0,
    gr3_import_profile: bool = false,
    gr3_mono_pass: bool = false,
    gr3_hue: ?gr3_mono.Projection = null,
    gr3_whites: ?headroom.PatchShoulder = null,
    recovery_neutral: ?RGB = null,

    // The R6 strip still holds the original filtered samples here.
    // Measure the change in peak code with the longer shoulder.
    pub fn r6ColorDrop(self: *const Render, i: usize) !u8 {
        const codes = self.rgba[i];
        const low = @min(codes[0], codes[1], codes[2]);
        if (low <= r6_start) return 0;
        std.debug.assert(self.sensor.r6.extended);
        const alt = proPhotoCodes(try self.develop(i));
        return r6Drop(low, @max(codes[0], codes[1], codes[2]), @max(alt[0], alt[1], alt[2]));
    }

    fn cameraSample(self: *const Render, i: usize) RGB {
        var rgb: RGB = undefined;
        if (self.averages.len == 0)
            rgb = unpack(self.codes, self.camera[i])
        else inline for (&rgb, self.averages[i]) |*v, mean| v.* = @as(f64, mean) / 65535;
        // Elsewhere light ends at white, as in a photo without rebuilt light.
        if (@max(rgb[0], rgb[1], rgb[2]) > 1) {
            const most = 1 + 3 * self.rebuiltNear(i);
            for (&rgb) |*v| v.* = @min(v.*, most);
        }
        return rgb;
    }

    // How much of the light above white is real at one pixel, from 0 to 1.
    fn rebuiltNear(self: *const Render, i: usize) f64 {
        if (self.codes.headroom() == 1) return 0;
        const area = self.area orelse return 1;
        const part = self.part orelse return area.at(i, self.width, @max(self.camera.len, self.averages.len) / self.width);
        return area.at(part.index(i), part.width, part.height);
    }

    // Two saturated sites no longer determine a hue. When even the weakest
    // balanced channel is near white, fade their cast at constant luminance.
    // Use camera levels, independent of how far the exposure is pulled down.
    // Rebuilt highlights have the colour that clipping took.
    fn recoverWhite(src: RGB, white: RGB, light: *RGB, weight: f64, real: f64) void {
        const r, const g, const b = src;
        const middle = @max(@min(r, g), @min(@max(r, g), b));
        // A shared tone gain also preserves a false colour when just one
        // channel clips. Fade only highlights with light in all three.
        const level = middle + weight * (@max(r, g, b) - middle);
        if (level <= 15.0 / 16.0) return;
        const low = @min(r / white[0], g / white[1], b / white[2]);
        const mix = std.math.clamp(16 * level - 15, 0, 1) * std.math.clamp(2 * low - 1, 0, 1) * (1 - real);
        const y = scene.luminance(light.*);
        for (light) |*c| c.* += mix * (y - c.*);
    }

    fn localGain(self: *const Render, i: usize) f64 {
        const frame = self.local orelse return 1;
        const upright = self.rotation.index(i % self.width, i / self.width, self.width, self.rotation.size(frame.width, frame.height)[1]);
        return @exp2(@as(f64, frame.exposure(upright)));
    }

    pub fn linearPixel(self: *const Render, i: usize) !RGB {
        return self.lightAt(i, self.localGain(i));
    }

    fn filmLight(self: *const Render, sample: RGB) RGB {
        var src = sample;
        // A full channel only says "at least this much". Daylight and lamps
        // lie on a line where green is the middle of red and blue, so a full
        // channel is taken from the other two. With two full channels the
        // hue is a guess as well and all three go white together, over a
        // wide step, because a film turns a narrow one into a hard edge.
        const smooth = @import("colour.zig").smooth;
        const white = self.transform.neutral;
        var even: RGB = undefined;
        for (&even, src, white) |*v, c, w| v.* = @max(c / w, 1e-6);
        const r, const g, const b = even;
        const peak = @max(r, g, b);
        const line = RGB{ @min(peak, g * g / b), @sqrt(r * b), @min(peak, g * g / r) };
        const second = @max(@min(src[0], src[1]), @min(@max(src[0], src[1]), src[2]));
        const unknown = smooth((second - 0.5) / 0.49) * smooth((@max(src[0], src[1], src[2]) - 0.8) / 0.19);
        for (&src, white, line) |*v, w, l| {
            const full = smooth((v.* - 0.7) / 0.29);
            v.* += (1 - unknown) * full * @max(0, l * w - v.*) + unknown * @max(0, peak * w - v.*);
        }
        return src;
    }

    // Balanced linear ProPhoto from one camera sample, before the tone curve. `real`
    // is how much of its light above white was rebuilt.
    pub fn matrixLight(self: *const Render, src: RGB, gain: f64, real: f64) !RGB {
        var rgb = try matrix.applyForward(self.transform.forward, self.transform.neutral, src);
        for (&rgb) |*c| c.* *= self.ramp * gain;
        var seen = src;
        for (&seen) |*c| c.* *= self.capture;
        if (self.red[0] != 0 or self.red[1] != 0) calibrateRed(&rgb, self.red, if (self.sony_hues) seen[0] / self.transform.neutral[0] else 1);
        // Restore green in bright blues. Weight the matrix correction
        // by capture samples so Exposure cannot move the transition.
        const nikon = self.nikon_blue;
        if ((self.sony_hues or nikon.blue > 0) and rgb[2] > @max(rgb[0], rgb[1])) {
            const smooth = @import("colour.zig").smooth;
            const excess = rgb[2] - @max(rgb[0], rgb[1]);
            const blue = seen[2] * nikon.blue;
            const strength = if (self.sony_hues)
                smooth(2 * seen[2] / self.transform.neutral[2])
            else
                smooth(4 * (blue - nikon.start)) * smooth(8 * (blue - seen[1] * nikon.green));
            rgb[1] += (3.0 / 16.0) * excess * strength;
        }
        if (self.estimated_cr3) {
            // In pale skies the estimate leaves too much red. Weight
            // the shift by capture green and stop at the violet side.
            const r, const g, const b = rgb;
            const sky = @max(0, @min((b - g) / 8, g - r));
            rgb[0] -= sky * @import("colour.zig").smooth(2 * seen[1] / self.transform.neutral[1]);
            // Ease the opposite ends of the blue axis before the
            // gamut limit flattens lights or yellow texture.
            const blue = @max(0, b - 2 * @max(r, g)) / 8 * @import("colour.zig").smooth(4 * seen[2] / self.transform.neutral[2]);
            rgb[0] += 1.5 * blue;
            rgb[1] += blue;
            rgb[2] += @max(0, @min(r, g) - b - @abs(r - g)) / 8;
            // Saturated reds run pink as display green clips.
            // Deep shadows on skin can have the same ratios.
            // Require a red signal above twice the other channels
            // at capture, independent of the Exposure edit.
            const neutral = self.transform.neutral;
            const signal = seen[0] / neutral[0] - 2 * @max(seen[1] / neutral[1], seen[2] / neutral[2]);
            const red = @max(0, @min(r - 2.5 * @max(g, b), 1.5 * b)) / 4 * @import("colour.zig").smooth(64 * signal - 2);
            rgb[1] += red;
            rgb[2] -= red;
        }
        recoverWhite(src, self.transform.neutral, &rgb, switch (self.sensor.matrix_only) {
            .dng => |d| d.weight,
            else => 0,
        }, real);
        return gamut.sceneColour(rgb);
    }

    fn lightAt(self: *const Render, i: usize, gain: f64) !RGB {
        return self.fromSample(i, gain, self.cameraSample(i));
    }

    fn fromSample(self: *const Render, i: usize, gain: f64, sample: RGB) !RGB {
        var src = sample;
        if (self.pooled_black > 0) src = recoverShadows(self.camera, self.codes, self.width, i, src, self.pooled_black / self.ramp);
        if (self.canon_bias > 0) src = canon_shadow.adjust(src, self.transform.neutral, self.canon_bias);
        var linear = switch (self.sensor) {
            .gr3_shoulder, .r6, .q3, .a7iv, .zr => |patch| blk: {
                const recovered = headroom.recoverAt(bare(self.camera), self.width, i, src, self.recovery_neutral orelse self.transform.neutral);
                break :blk try headroom.develop(self.transform, recovered, self.ramp, self.transform.look, patch, true);
            },
            .iphone => try headroom.develop(self.transform, src, self.ramp, self.transform.look, null, false),
            // Only light near white needs to know whether it was rebuilt.
            .matrix_only => try self.matrixLight(src, gain, if (@max(src[0], src[1], src[2]) > 15.0 / 16.0) self.rebuiltNear(i) else 0),
            .gr3, .canon5d4 => blk: {
                if (self.sensor == .canon5d4) {
                    if (self.sensor.canon5d4) |patch| {
                        const recovered = headroom.recoverAt(bare(self.camera), self.width, i, src, self.recovery_neutral orelse self.transform.neutral);
                        break :blk try headroom.develop(self.transform, recovered, self.ramp, self.transform.look, patch, true);
                    }
                }
                // Clip in camera space, then defer the LookTable until
                // after exposure, as in sg_profile_render.
                var transform = self.transform;
                transform.look = null;
                break :blk profile.applyGain((try transform.stages(src)).mapped, self.ramp, self.transform.look);
            },
        };
        // A block estimate can exceed a single noisy sample. Preserve
        // its brightness ordering instead of crushing it to black.
        const peak = @max(linear[0], linear[1], linear[2]);
        const black = @max(self.black, @min(self.pooled_black, peak * 0.625));
        if (black > 0) linear = profile.adjustBlack(linear, black);
        return linear;
    }

    pub fn gr3HueCode(self: *const Render, i: usize, projection: gr3_mono.Projection) !u16 {
        const look = self.look.?;
        const src = try self.linearPixel(i);
        const mapped = look.map(src);
        const early = look.finish(@splat(profile.lookup(self.response, maps.chartGray(mapped))))[0];
        const late = look.finish(curves.applyTone(mapped, self.response, profile.lookup));
        const plus = self.sensor == .gr3_shoulder;
        const neutral = if (projection == .guarded) scene.luminance(curves.applyTone(src, self.response, profile.lookup)) else null;
        return gr3_mono.hueCode(if (plus) gr3MonoLuminance(late) else scene.luminance(late), early, plus, neutral);
    }

    /// `plain` is the same job without the extended shoulder.
    pub fn r6HueCode(self: *const Render, plain: *const Render, i: usize, weight: u32) !u16 {
        const pair = mono_projection.pack(self.look.?, self.response, try plain.linearPixel(i));
        if (self.sensor.r6.extended and pair[0] > r6_start)
            return r6MonoHighlight(pair[0], proPhoto(scene.luminance(try self.develop(i))));
        return monoLights(r6Hue(pair[0], pair[1], weight), pair[1]);
    }

    pub fn monoCode(self: *const Render, linear: RGB) u16 {
        const shoulder = self.sensor == .gr3_shoulder;
        return proPhoto(if (shoulder) gr3MonoLuminance(linear) else monoLuminance(scene.luminance(linear), self.mono_noise));
    }

    fn tone(self: *const Render, linear: RGB, gain: f64) RGB {
        if (gain != 1 and self.noise != null) return self.noise.?.tone(linear, gain);
        return curves.applyTone(linear, self.response, profile.lookup);
    }

    pub fn develop(self: *const Render, i: usize) !RGB {
        const gain = self.localGain(i);
        var base: RGB = @splat(0);
        if (self.start) |start| {
            var rgb = try matrix.applyForward(self.transform.forward, self.transform.neutral, self.cameraSample(i));
            for (&rgb) |*c| c.* *= start.baseline;
            base = start.apply(i, rgb, self.ramp / start.baseline * gain);
            if (self.film.table == null) return base;
        }
        if (self.sensor == .iphone) {
            if (self.sensor.iphone) |curve| {
                return curve.develop(self.transform, headroom.unpack(bare(self.camera[i])), self.ramp, self.black, self.response, self.look);
            }
        }
        if (self.film.table != null) {
            const sample = self.cameraSample(i);
            const recovered = if (self.codes.headroom() == 1) self.filmLight(sample) else sample;
            const light = try self.fromSample(i, gain, recovered);
            if (self.film_response != null) {
                const original = if (std.meta.eql(sample, recovered)) light else try self.fromSample(i, gain, sample);
                base = self.colour(original, gain);
                if (self.averages.len == 0) base = balanceRounding(self.codes.openRgb(self.camera[i]), self.transform.neutral, base);
            }
            const linear = self.held(light);
            // Undo the shoulder in the exposure table, retaining its shadow lift.
            const x = std.math.clamp(@max(linear[0], linear[1], linear[2]), 1.0 / 4096.0, 0.25);
            const y = profile.lookup(self.film_response orelse self.response, x);
            const exposed = @as(@Vector(3, f64), light) * @as(@Vector(3, f64), @splat(y * (1 - x) / (x * (1 - y))));
            return @as(@Vector(3, f64), @floatCast(@as(@Vector(3, f32), self.film.apply(narrow(exposed), narrow(base)))));
        }
        const light = try self.lightAt(i, gain);
        if (self.sensor != .matrix_only) {
            if (self.look) |look| {
                if (self.canon_mono_pass) return canon_mono.project(look, self.response, light);
                return profile.applyLook(look, self.response, light);
            }
            return self.tone(light, gain);
        }
        if (self.look) |look| return profile.applyLook(look, self.response, self.held(light));
        const balanced = self.colour(light, gain);
        return if (self.averages.len != 0) balanced else balanceRounding(self.codes.openRgb(self.camera[i]), self.transform.neutral, balanced);
    }

    // Use a single scale through both the shoulder and the tone
    // curve. Clipping or toning each channel loses bright colours.
    fn held(self: *const Render, light: RGB) RGB {
        var linear = light;
        if (self.sensor.matrix_only == .dng) {
            const peak = @max(0, light[0], light[1], light[2]);
            const root = 1 + @sqrt(self.sensor.matrix_only.dng.amount * peak);
            linear = @splat(peak / (root * root));
        }
        for (&linear) |*c| c.* = std.math.clamp(c.*, 0, 1);
        return linear;
    }

    /// Our own Colour from balanced light.
    pub fn colour(self: *const Render, light: RGB, gain: f64) RGB {
        const linear = self.held(light);
        const toned = self.tone(linear, gain);
        const own = skyBlue(balanceChroma(linear, toned));
        const result = switch (self.sensor.matrix_only) {
            .colour => own,
            .soften_white => |cast| softenWhite(linear, own, cast),
            .dng => |d| blk: {
                const peak = @max(light[0], light[1], light[2]);
                if (peak <= 0) break :blk toned;
                var rgb = light;
                for (&rgb) |*c| c.* *= toned[0] / peak;
                // Judge the cast before clipping. A blue sky can have
                // three channels above white and still be strongly blue.
                const shared = softenWhite(light, rgb, 0);
                if (d.weight == 1) break :blk shared;
                var clipped = light;
                for (&clipped) |*c| c.* = std.math.clamp(c.*, 0, 1);
                var normal = skyBlue(balanceChroma(clipped, self.tone(clipped, gain)));
                for (&normal, shared) |*c, target| c.* += d.weight * (target - c.*);
                break :blk normal;
            },
        };
        var balanced = gamut.working(holdHue(light, result));
        if (self.soften_green) softenGreen(&balanced);
        return balanced;
    }

    // The SDR curves are measured only between black and white. Carry
    // signed scene light at their endpoints through to the edit stack.
    // Spatial filters may recover an endpoint, in which case keep that
    // measured correction instead. Exposure is already in the scene gain.
    pub fn extended(self: *const Render, i: usize, value: RGB) !Linear {
        if (self.sensor == .matrix_only) {
            if (self.film.table != null) return narrow(value);
            // Develop starts from the same colour as the unedited view.
            // Reinstating one scene channel at the white endpoint can
            // turn a white highlight blue in the mixer. Carry only the
            // common excess once all three channels have reached white.
            if (@min(value[0], value[1], value[2]) == 1 or @max(value[0], value[1], value[2]) == 0) {
                const r, const g, const b = try self.linearPixel(i);
                if (@min(r, g, b) > 1) return @splat(@floatCast(@min(r, g, b)));
                if (@max(r, g, b) < 0) return @splat(@floatCast(@max(r, g, b)));
            }
            return narrow(value);
        }
        if (@min(value[0], value[1], value[2]) > 0 and @max(value[0], value[1], value[2]) < 1)
            return narrow(value);
        var scene_rgb = try matrix.applyForward(self.transform.forward, self.transform.neutral, self.cameraSample(i));
        for (&scene_rgb) |*v| v.* *= self.ramp;
        if (self.treatment == .monochrome) scene_rgb = @splat(scene.luminance(scene_rgb));
        return extendEndpoints(value, scene_rgb);
    }

    // Some spatial kernels measure code differences (including the
    // auxiliary hue channels). Resolve the guide only after their last pass.
    pub fn finishDetail(self: *const Render) !void {
        try parallel(self, detailRows);
    }

    fn detailRows(self: *const Render, index: usize, ok: *bool) void {
        const decode = &tables().decode;
        const first = index * self.camera.len / workers;
        const end = (index + 1) * self.camera.len / workers;
        for (self.pixels[first..end], self.rgba[first..end], first..) |*dst, guide, i| {
            dst.* = self.extended(i, decodePixel(decode, guide[0..3].*)) catch return;
        }
        ok.* = true;
    }

    const PlainStrip = struct { offset: usize, pixels: [][4]u16, guide: ?profile.SensorGuide };

    fn importCodes(self: *const Render, allocator: std.mem.Allocator, first: usize, last: usize, destination: ?[]Camera, output: ?PlainStrip) !void {
        const w = self.width;
        const low = first -| 7 * w;
        const high = @min(self.camera.len, last + 7 * w);
        const linear = try allocator.alloc(RGB, high - low);
        defer allocator.free(linear);
        for (linear, low..) |*pixel, i| pixel.* = try self.linearPixel(i);
        const plain = try profile.applyImportLook(allocator, linear, w, first - low, last - low, self.import_iso, self.look.?, self.response, if (output) |out| out.guide else null, self.scale);
        defer allocator.free(plain);
        const rgb = destination orelse {
            for (linear[first - low .. last - low], self.pixels[first..last], first..) |pixel, *dst, i| dst.* = try self.extended(i, pixel);
            return;
        };
        if (output) |out| {
            // Neighbouring strips share the sharpening halo. Only publish
            // the rows owned by this worker, in the same RGB16 encoding.
            for (plain[out.offset..][0..out.pixels.len], out.pixels) |pixel, *dst| {
                for (pixel, dst[0..3]) |v, *code| code.* = proPhoto(@as(f32, @floatCast(v)));
                dst[3] = 65535;
            }
        }
        for (linear[first - low .. last - low], rgb) |pixel, *codes| {
            for (pixel, codes) |v, *code| code.* = proPhoto(@as(f32, @floatCast(v)));
        }
    }

    fn zrImportCodes(self: *const Render, allocator: std.mem.Allocator, first: usize, rgb: []Camera) !void {
        const w = self.width;
        const last = first + rgb.len;
        // Each scene strip reads seven neighbours and green recovery
        // reads one more. Filter from the entire immutable camera plane.
        {
            const low = first -| 8 * w;
            const high = @min(self.camera.len, last + 8 * w);
            var filtered = self.*;
            filtered.camera = try allocator.alloc(Stored, high - low);
            defer allocator.free(filtered.camera);
            try @import("camera_chroma.zig").zrDetail(bare(self.camera), bare(filtered.camera), w, low / w, self.transform.neutral);
            try filtered.importCodes(allocator, first - low, first - low + rgb.len, rgb, null);
        }
        // Only the unfiltered render needs the shadow guard's outer rows.
        const low = first -| 3 * w;
        const high = @min(self.camera.len, last + 3 * w);
        const plain = try allocator.alloc(Camera, high - low);
        defer allocator.free(plain);
        try self.importCodes(allocator, low, low + plain.len, plain, null);
        const light = try allocator.alloc(f64, plain.len);
        defer allocator.free(light);
        for (plain, light) |pixel, *y| y.* = scene.luminance(decodePixel(self.decode.?, pixel));
        @import("zr_shadows.zig").protect(plain, light, rgb, w, (first - low) / w);
    }

    fn refineRicoh(self: *const Render) bool {
        return self.sensor == .gr3 and self.sensor.gr3 == .iso500;
    }

    fn sharpenStrip(self: *const Render, rgb: []const Camera, light: []f64, output: []Camera, top: usize, sharpness: f64) !void {
        for (rgb, light) |pixel, *y| y.* = scene.luminance(decodePixel(self.decode.?, pixel));
        const status = if (self.sensor == .zr)
            sharpen.sg_import_sharpen_zr(rgb.ptr, light.ptr, rgb.len, output.ptr, output.len, self.width, top)
        else
            sharpen.sg_import_sharpen(rgb.ptr, light.ptr, rgb.len, output.ptr, output.len, self.width, top, sharpness);
        if (status != 0) return error.InvalidSample;
    }

    // Preserve the original RGB16 triplet if any adjusted code clips.
    fn colorDetail(self: *const Render, input: []const RGB, output: []RGB, top: usize, mode: detail.Mode, dst_pixels: [][4]u16) !void {
        if (detail.render(input, output, self.width, top, mode) != 0) return error.ColorDetail;
        for (dst_pixels, output) |*dst, rgb| {
            const code = Camera{ proPhoto(rgb[0]), proPhoto(rgb[1]), proPhoto(rgb[2]) };
            if (@reduce(.Min, @as(@Vector(3, u16), code)) != 0 and @reduce(.Max, @as(@Vector(3, u16), code)) != 65535)
                dst.* = .{ code[0], code[1], code[2], 65535 };
        }
    }

    fn importStrip(self: *const Render, allocator: std.mem.Allocator, begin: usize, finish: usize) !void {
        const w = self.width;
        // Two response rows, one blur row and three for the wider colour comparison.
        // Low-ISO Q3 and Ricoh detail use two rows and the plain profile.
        const noise = self.q3_detail_pass and q3_noise.supported(self.import_iso);
        const paired_detail = switch (self.sensor) {
            .q3 => self.q3_detail_pass and !noise,
            .gr3_shoulder => true,
            .gr3 => |mode| mode != .standard,
            else => false,
        };
        // The default ISO 500 pass needs two more rows of corrected detail.
        const extra = if (noise) q3_noise.halo * w else if (self.refineRicoh()) 4 * w else if (paired_detail or self.texture != null) 2 * w else 0;
        const start = begin -| extra;
        const end = @min(self.camera.len, finish + extra);
        // Both Sony layouts measured 1.33 BaselineSharpness. Its wider
        // kernel needs four rows before the seven-row scene colour halo.
        // The converted 5D Mark IV reports 1.20. Use the wider kernel
        // only for the second import pass, restoring pre-sharpen chroma.
        const canon_detail = self.sensor == .canon5d4 and self.sensor.canon5d4 != null;
        const sharpness: f64 = switch (self.sensor) {
            .a7iv => 1.33,
            .r6 => 1.25, // BaselineSharpness on the paired ISO 100 conversions.
            .canon5d4 => if (canon_detail) 1.20 else 1,
            else => 1,
        };
        const halo = w * @as(usize, if (sharpness > 1) 4 else 2);
        const first = start -| halo;
        const last = @min(self.camera.len, end + halo);
        const table = self.decode.?;
        const rgb = try allocator.alloc(Camera, last - first);
        defer allocator.free(rgb);
        const detail_plain = if (paired_detail) try allocator.alloc([4]u16, end - start) else null;
        defer if (detail_plain) |ref| allocator.free(ref);
        const transfer = if (self.q3_weights != null) try allocator.alloc(f64, rgb.len) else null;
        defer if (transfer) |t| allocator.free(t);
        if (self.sensor == .zr)
            try self.zrImportCodes(allocator, first, rgb)
        else
            try self.importCodes(allocator, first, last, rgb, if (detail_plain) |out| .{
                .offset = start - first,
                .pixels = out,
                .guide = if (self.q3_weights) |weights| .{ .weights = weights, .transfer = transfer.? } else null,
            } else null);
        const light = try allocator.alloc(f64, rgb.len);
        defer allocator.free(light);
        const output = try allocator.alloc(Camera, end - start);
        defer allocator.free(output);
        const top = (start - first) / w;
        try self.sharpenStrip(rgb, light, output, top, sharpness);
        if (self.q3_detail_pass or self.texture != null) {
            for (output, rgb[start - first .. end - first]) |*sharp, original| {
                sharp.* = sharpenLightness(table, original, sharp.*);
            }
            if (self.texture) |mode| {
                const lab = try allocator.alloc(RGB, output.len);
                defer allocator.free(lab);
                for (lab, output) |*sample, pixel| sample.* = scene.toLab(decodePixel(table, pixel));
                for (self.rgba[begin..finish], begin - start..) |*dst, i| {
                    const adjusted = import_texture.adjust(lab, w, i, start / w, mode);
                    const code = if (std.mem.eql(f64, &lab[i], &adjusted)) output[i] else protectedCodes(output[i], adjusted);
                    dst.* = .{ code[0], code[1], code[2], 65535 };
                }
                return;
            }
            if (noise) return q3_noise.filter(allocator, table, output, w, begin - start, self.rgba[begin..finish], self.import_iso, self.transform.neutral);
        }
        if (detail_plain) |ref| {
            const blend = if (transfer) |t| t[start - first .. end - first] else null;
            return self.importDetail(allocator, output, ref, blend, start, begin, finish);
        }
        for (self.rgba[start..end], rgb[start - first .. end - first], output) |*dst, original, sharp| {
            const code = switch (self.sensor) {
                .q3, .a7iv, .zr, .r6 => sharpenLightness(table, original, sharp),
                .matrix_only, .iphone => unreachable,
                .canon5d4 => if (canon_detail) sharpenLightness(table, original, sharp) else sharp,
                .gr3, .gr3_shoulder => sharp,
            };
            dst.* = .{ code[0], code[1], code[2], 65535 };
        }
    }

    fn importDetail(self: *const Render, allocator: std.mem.Allocator, sharp: []Camera, unfiltered: []const [4]u16, transfer: ?[]const f64, first: usize, begin: usize, end: usize) !void {
        const mode: gr3_detail.Chroma = if (self.gr3_import_profile) .balanced else if (self.sensor == .gr3 and self.sensor.gr3 == .detail) .adaptive else .local;
        const table = self.decode.?;
        const samples = try allocator.alloc(scene.DetailSample, sharp.len);
        defer allocator.free(samples);
        for (sharp, samples, unfiltered, 0..) |pixel, *sample, code, i| {
            const plain = code[0..3].*;
            const linear = decodePixel(table, pixel);
            const lab = scene.toLab(linear);
            const reference = scene.toLab(decodePixel(table, plain));
            // Retain the share of (4Δb* − Δa*)/32 not already handled
            // by the sensor guide. Keep sharp minus plain L* intact.
            var delta: RGB = @as(@Vector(3, f64), lab) - @as(@Vector(3, f64), reference);
            if (transfer) |t| {
                delta[1] *= 1 - t[i];
                delta[2] *= 1 - t[i];
            }
            sample.* = .{ .lab = lab, .delta = delta, .y = scene.luminance(linear) };
        }
        const scratch = if (self.sensor == .q3) try allocator.alloc(q3_detail.Blur, 3 * self.width) else null;
        defer if (scratch) |buf| allocator.free(buf);
        const refine = self.refineRicoh();
        const from = if (refine) 0 else begin - first;
        const to = if (refine) sharp.len else end - first;
        for (from / self.width..to / self.width) |y| {
            const blurred = if (scratch) |buf| q3_detail.rows(samples, buf, self.width, y, y * self.width == from) else null;
            for (y * self.width..(y + 1) * self.width) |i| {
                const original = sharp[i];
                const channels: @Vector(3, u16) = original;
                if (@reduce(.Min, channels) == 0 or @reduce(.Max, channels) == 65535) continue;
                const lab = if (blurred) |buf|
                    q3_detail.adjust(samples, buf, self.width, i, first / self.width + y, self.camera.len / self.width)
                else
                    gr3_detail.adjust(samples, self.width, i, self.width < self.camera.len / self.width, mode);
                if (!std.mem.eql(f64, &lab, &samples[i].lab)) sharp[i] = protectedCodes(original, lab);
            }
        }
        if (refine) {
            // Reuse the strip only after all first-pass reads finish. Keep
            // the original luminance for the shadow and highlight guards.
            for (sharp, samples) |pixel, *sample| {
                const lab = scene.toLab(decodePixel(table, pixel));
                // Isolate the recovered lightness. Colour stays relative
                // to the unfiltered Look, including the first adjustment.
                sample.delta[0] = lab[0] - sample.lab[0];
                inline for (1..3) |c| sample.delta[c] += lab[c] - sample.lab[c];
                sample.lab = lab;
            }
        }
        const destination = self.rgba;
        for (destination[begin..end], begin - first..) |*dst, i| {
            var code = sharp[i];
            if (refine) {
                const lab = gr3_detail.refine(samples, self.width, i);
                if (!std.mem.eql(f64, &lab, &samples[i].lab)) code = protectedCodes(code, lab);
            }
            dst.* = .{ code[0], code[1], code[2], 65535 };
        }
    }

    // Workers never read one another's output.
    fn run(self: *const Render, strip: usize, begin: usize, stop: usize, ok: *bool) void {
        const allocator = std.heap.page_allocator;
        const workspace = allocator.alloc(RGB, if (self.treatment == .prophoto and self.decode != null) 2 * strip + 2 * self.width else 0) catch return;
        defer allocator.free(workspace);
        const r6_mono = self.treatment == .monochrome and self.sensor == .r6 and self.sensor.r6.extended;
        var plain = self.*;
        if (r6_mono) plain.sensor.r6.extended = false;
        const count = self.sampleCount();
        for (begin..stop) |index| {
            const start = index * strip;
            const end = @min(count, start + strip);
            if (self.treatment == .imported) {
                // Preview omits native-scale sharpening, but the colour
                // noise radius still spans several reduced pixels.
                if (self.scale < 1)
                    self.importCodes(allocator, start, end, null, null) catch return
                else
                    self.importStrip(allocator, start, end) catch return;
            } else if (self.sensor == .matrix_only and self.pixels.len == 0) {
                for (self.rgba[start..end], start..) |*out, i| {
                    const pixel = self.extended(i, self.develop(i) catch return) catch return;
                    out.* = deliveryCodes(pixel, true);
                }
            } else if (self.pixels.len != 0 and self.treatment == .prophoto and self.decode == null) {
                for (self.pixels[start..end], start..) |*out, i| {
                    out.* = self.extended(i, self.develop(i) catch return) catch return;
                }
            } else if (self.decode) |decode| {
                const first = start -| self.width;
                const last = @min(self.camera.len, end + self.width);
                const input = workspace[0 .. last - first];
                const output = workspace[input.len..][0 .. end - start];
                for (input, first..) |*pixel, i| {
                    const rgb = self.develop(i) catch return;
                    var codes: Camera = undefined;
                    // Match the float32 dump and RGB16 boundary before
                    // the independent colour detail pass.
                    for (&codes, rgb, pixel) |*code, value, *v| {
                        code.* = proPhoto(@as(f32, @floatCast(value)));
                        v.* = decode[code.*];
                    }
                    if (i >= start and i < end) {
                        if (self.pixels.len != 0) {
                            self.pixels[i] = self.extended(i, rgb) catch return;
                        } else self.rgba[i] = .{ codes[0], codes[1], codes[2], 65535 };
                    }
                }
                const mode: detail.Mode = if (self.sensor == .gr3_shoulder)
                    .gr3
                else if (self.look) |look|
                    switch (look.mode) {
                        .zr => .zr,
                        .zr_plus_one => .zr_plus_one,
                        else => .standard,
                    }
                else
                    .standard;
                if (self.pixels.len == 0) {
                    self.colorDetail(input, output, (start - first) / self.width, mode, self.rgba[start..end]) catch return;
                } else {
                    if (detail.render(input, output, self.width, (start - first) / self.width, mode) != 0) return;
                    for (self.pixels[start..end], output) |*dst, rgb| {
                        const code = Camera{ proPhoto(rgb[0]), proPhoto(rgb[1]), proPhoto(rgb[2]) };
                        if (@min(code[0], code[1], code[2]) == 0 or @max(code[0], code[1], code[2]) == 65535) continue;
                        dst.* = narrow(rgb);
                        // Match the f64 kernel at a half-code rounding boundary.
                        for (dst, code) |*v, c| if (proPhoto(v.*) != c) {
                            v.* = @floatCast(decode[c]);
                        };
                    }
                }
            } else {
                for (self.rgba[start..end], start..) |*out, i| {
                    if (self.r6_hue_weight) |weight| {
                        const code = self.r6HueCode(&plain, i, weight) catch return;
                        out.* = .{ code, code, code, 65535 };
                        continue;
                    }
                    if (self.gr3_hue) |projection| {
                        const code = plain.gr3HueCode(i, projection) catch return;
                        out.* = .{ code, code, code, 65535 };
                        continue;
                    }
                    if (self.hue_projection) {
                        out.* = mono_projection.pack(self.look.?, self.response, plain.linearPixel(i) catch return);
                        if (self.sensor == .a7iv) out[0] = monoLights(out[0], out[1]);
                        continue;
                    }
                    if (self.canon_projection) |plus| {
                        const source = plain.linearPixel(i) catch return;
                        out.* = canon_mono.pack(self.look.?, self.response, source, plus);
                        continue;
                    }
                    const linear = plain.develop(i) catch return;
                    const rgb: Camera = switch (self.treatment) {
                        .srgb => encode(linear),
                        .monochrome => blk: {
                            const shoulder = self.sensor == .gr3_shoulder;
                            const code = self.monoCode(linear);
                            if (self.gr3_mono_pass) {
                                out.* = if (shoulder) gr3_mono.packRed(linear, code) else gr3_mono.packBlue(linear, code);
                                continue;
                            }
                            if (!r6_mono or code <= r6_start) break :blk @splat(code);
                            const alternate = proPhoto(scene.luminance(self.develop(i) catch return));
                            break :blk @splat(r6MonoHighlight(code, alternate));
                        },
                        .sony_mono_noise => @splat(sonyContrast(proPhoto(scene.luminance(linear)))),
                        .prophoto => proPhotoCodes(linear),
                        .imported => unreachable,
                    };
                    out.* = .{ rgb[0], rgb[1], rgb[2], 65535 };
                }
            }
        }
        ok.* = true;
    }

    fn sampleCount(self: *const Render) usize {
        return if (self.sensor == .matrix_only) @max(self.pixels.len, self.rgba.len) else self.camera.len;
    }

    pub fn render(self: *const Render) !void {
        if (self.sampleCount() == 0) return;
        const Batch = struct {
            job: *const Render,
            strip: usize,
            count: usize,
            jobs: usize,
            success: [64]bool = @splat(false),

            fn rows(batch: *@This(), first: usize, end: usize) void {
                batch.job.run(batch.strip, first * batch.count / batch.jobs, end * batch.count / batch.jobs, &batch.success[first]);
            }
        };
        const strip = self.width * @as(usize, if (self.treatment == .imported) 64 else 32);
        const count = 1 + (self.sampleCount() - 1) / strip;
        // Keep the existing scratch bound for spatial filters. The point
        // transform can distribute many more independent ranges.
        const jobs = @min(count, if (self.decode == null) @as(usize, 64) else workers);
        var batch = Batch{ .job = self, .strip = strip, .count = count, .jobs = jobs };
        @import("develop.zig").strips(&batch, jobs, jobs, Batch.rows);
        for (batch.success[0..jobs]) |ok| if (!ok) return error.InvalidSample;
    }
};

pub fn parallel(context: anytype, comptime worker: anytype) !void {
    var ok: [workers]bool = @splat(false);
    var threads: [workers - 1]std.Thread = undefined;
    var started: usize = 0;
    {
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads, 0..) |*thread, i| {
            thread.* = try std.Thread.spawn(.{}, worker, .{ context, i, &ok[i] });
            started += 1;
        }
        worker(context, workers - 1, &ok[workers - 1]);
    }
    for (ok) |success| if (!success) return error.InvalidSample;
}

pub fn q3ProfileV2(p: profiles.Profile) bool {
    return std.mem.eql(u8, p.model, "LEICA Q3") and std.mem.eql(u8, p.name, "Adobe Standard v2");
}

pub export fn sg_q3_profile_v2(dcp: [*]const u8, len: usize) bool {
    return q3ProfileV2(profiles.parse(dcp[0..len]) catch return false);
}

pub fn supportsLook(name: []const u8) bool {
    return std.mem.eql(u8, name, "Adobe Standard") or std.mem.eql(u8, name, "Adobe Standard v2");
}

pub fn readLook(table: ?[*]const u8, table_len: usize, points: ?[*]const u8, points_len: usize, mono: bool) !?enhanced.Look {
    if (table_len == 0 and points_len == 0 and !mono) return null;
    if (table == null or points == null) return error.MissingLook;
    return try enhanced.init(table.?[0..table_len], points.?[0..points_len]);
}

const arw = @import("arw2_input.zig");
const sony_shading = @import("sony_shading.zig");

// Select the desktop LCP without decoding the mosaic. The renderer checks
// calibration coverage once the caller supplies the selected profile's rows.
pub export fn sg_a7iv_import_lens(bytes: ?[*]const u8, len: usize) c_int {
    const input = arw.parse((bytes orelse return 0)[0..len]) catch return 0;
    return sonyImportLens(&input);
}

fn sonyImportLens(input: *const arw.Input) c_int {
    if (!input.supportsDetail()) return 0;
    // Projection checks the exact lens name for this layout and the signed
    // distortion packet, including whether the corrected crop is possible.
    _ = @import("sony_distortion.zig").polynomial(input) catch return 0;
    const focal, const aperture = input.lensSettings() catch return 0;
    const zoom = input.layout == .lossless;
    if (!sony_shading.inRange(focal, aperture, zoom)) return 0;
    return if (zoom) 2 else 1;
}

pub const sony_baseline = 0.35;

test "Sony desktop import selects only the measured lens, layout and ISO combinations" {
    try std.testing.expectEqual(0, sg_a7iv_import_lens(null, 0));
    try std.testing.expectEqual(0, sg_a7iv_import_lens("II", 2));

    // Synthetic EXIF, lateral CA and common-plane correction at 50 mm f/4.
    var data: [272]u8 = @splat(0);
    data[8] = 1;
    dng.field(&data, 10, .little, 34665, 4, 1, 26);
    data[26] = 4;
    dng.field(&data, 28, .little, 33437, 5, 1, 234);
    dng.field(&data, 40, .little, 37386, 5, 1, 242);
    dng.field(&data, 52, .little, 41989, 3, 1, 50);
    dng.field(&data, 64, .little, 42036, 2, 15, 250);
    data[80] = 4;
    dng.field(&data, 82, .little, 0x7034, 3, 1, 1);
    dng.field(&data, 94, .little, 0x7035, 8, 33, 134);
    dng.field(&data, 106, .little, 0x7036, 3, 1, 17);
    dng.field(&data, 118, .little, 0x7037, 8, 17, 200);
    data[134] = 32;
    data[200] = 16;
    for ([_]u8{ 0, 1, 3, 7, 13, 20, 28, 36, 45, 54, 62, 69, 75, 78, 78, 75 }, 0..) |knot, i|
        data[202 + 2 * i] = knot;
    data[234] = 4;
    data[238] = 1;
    data[242] = 50;
    data[246] = 1;
    @memcpy(data[250..265], "FE 50mm F2.5 G\x00");
    var input = arw.Input{
        .root = try dng.Ifd.init(&data, .little, 8),
        .raw = try dng.Ifd.init(&data, .little, 80),
        .payload = &.{},
        .layout = .{ .compressed = @splat(0) },
        .neutral = .{ 1, 1, 1 },
        .iso = 250,
    };
    try std.testing.expectEqual(1, sonyImportLens(&input));
    data[60] = 35;
    data[242] = 35;
    try std.testing.expectEqual(0, sonyImportLens(&input));
    data[60] = 50;
    data[242] = 50;
    input.iso = 100;
    try std.testing.expectEqual(0, sonyImportLens(&input));
    input.layout = .{ .lossless = @splat(0) };
    try std.testing.expectEqual(0, sonyImportLens(&input));
    dng.field(&data, 64, .little, 42036, 2, 21, 250);
    @memcpy(data[250..271], "FE 24-105mm F4 G OSS\x00");
    try std.testing.expectEqual(2, sonyImportLens(&input));
    // Equivalent focal length, CA, distortion, aperture and lens identity.
    for ([_]usize{ 60, 134, 200, 238, 250 }) |offset| {
        data[offset] ^= 1;
        try std.testing.expectEqual(0, sonyImportLens(&input));
        data[offset] ^= 1;
    }
    for ([_]u8{ 3, 23 }) |aperture| {
        data[234] = aperture;
        try std.testing.expectEqual(0, sonyImportLens(&input));
    }
    data[234] = 4;
    input.iso = 12800;
    try std.testing.expectEqual(0, sonyImportLens(&input));
    input.iso = 100;
    @memset(data[202..234], 0);
    try std.testing.expect(input.supportsDetail());
    try std.testing.expectEqual(0, sonyImportLens(&input));
}

pub fn finishSonyMono(rgba: [][4]u16, width: usize, lossless: bool, plus: bool) c_int {
    const allocator = std.heap.page_allocator;
    if (lossless) {
        mono_projection.finish(allocator, rgba, width, .a7iv) catch return 7;
    } else {
        @import("mono_texture.zig").finish(allocator, rgba, width, if (plus) .a7iv_plus else .a7iv) catch return 7;
    }
    return 0;
}

fn sonyContrast(gray: u16) u16 {
    const z = @as(f64, @floatFromInt(gray)) / 65535;
    return quantize(65535 * (z + 0.08 * z * (1 - z) * (2 * z - 1)));
}

test "Sony noise contrast preserves endpoints, symmetry and grey order" {
    try std.testing.expectEqual(0, sonyContrast(0));
    try std.testing.expectEqual(1, sonyContrast(1));
    try std.testing.expectEqual(15892, sonyContrast(16384));
    for (1..65536) |i| {
        const code: u16 = @intCast(i);
        try std.testing.expect(sonyContrast(code) >= sonyContrast(code - 1));
        try std.testing.expectEqual(65535 - sonyContrast(code), sonyContrast(65535 - code));
    }
}

pub fn finishHe(frame: [][4]u16, w: usize, iso: u16, imported: bool) c_int {
    if (iso == 100) return 0;
    const allocator = std.heap.page_allocator;
    // Low ISO imports retain fine chroma detail without the noise passes.
    if (imported and iso >= 400) {
        const edges = @import("zr_import_edges.zig").Guide.capture(allocator, frame, w) catch return 7;
        defer edges.deinit(allocator);
        @import("zr_import_noise.zig").finish(allocator, frame, w, iso) catch return 7;
        heShadows(allocator, frame, w, iso) catch return 7;
        edges.restore(allocator, frame) catch return 7;
    } else {
        heShadows(allocator, frame, w, if (imported) iso else null) catch return 7;
    }
    return 0;
}

// Match the measured lift without scaling away the difference between
// channels. Subtract a common offset until the boost relative to grey
// reaches 15% or the darkest channel would lose over half its value.
fn heShadowPixel(rgb: RGB, lab: RGB, stops: f64, noise: f64) RGB {
    const y = scene.luminance(rgb);
    if (y <= 0) return rgb;
    const gain = @exp2(-stops * @exp2((20 - lab[0]) / 10));
    const low = @min(rgb[0], rgb[1], rgb[2]);
    var scale = @min(1, gain * (1 + @min(0.15, 0.5 * low / y)));
    // In nearly black imports, the remaining colour noise can exceed
    // the signal. Fade weak chroma towards grey without changing Y.
    if (lab[0] < noise and noise > 0) {
        const t = 1 - lab[0] / noise;
        const power = lab[1] * lab[1] + lab[2] * lab[2];
        scale *= 1 - t * t / (1 + power / 4);
    }
    var out: RGB = undefined;
    for (&out, rgb) |*v, channel| v.* = gain * y + scale * (channel - y);
    return out;
}

// Measure the lower tail on the same grid as estimateFloor, in rendered
// L* rather than raw codes. Controlled Color has no import noise pass.
fn heShadows(allocator: std.mem.Allocator, frame: [][4]u16, width: usize, import_iso: ?u32) !void {
    const height = frame.len / width;
    if (width <= 8 or height <= 8) return;
    const cols = 1 + (width - 9) / 17;
    const rows = 1 + (height - 9) / 17;
    if (cols * rows < 2) return;
    const table = try allocator.create([65536]f64);
    defer allocator.destroy(table);
    decodeTable(table);
    const samples = try allocator.alloc(f64, cols * rows);
    defer allocator.free(samples);
    for (0..rows) |y| {
        for (0..cols) |x| {
            const pixel = frame[(8 + 17 * y) * width + 8 + 17 * x];
            samples[y * cols + x] = scene.toLab(decodePixel(table, pixel[0..3].*))[0];
        }
    }
    std.mem.sortUnstable(f64, samples, {}, std.sort.asc(f64));
    const strength = @min(1, percentile(samples, 0.0005) / 2);
    if (strength <= 0 and import_iso == null) return;
    const stops = strength * @as(f64, if (import_iso == null) 0.24 else 0.08);
    const noise = if (import_iso) |iso| @as(f64, @floatFromInt(iso)) / 2000 else 0;
    pixels: for (frame) |*pixel| {
        for (pixel[0..3]) |v| if (v == 0 or v == 65535) continue :pixels;
        const rgb = decodePixel(table, pixel[0..3].*);
        const lab = scene.toLab(rgb);
        if (stops == 0 and lab[0] >= noise) continue;
        var out = heShadowPixel(rgb, lab, stops, noise);
        // At low ISO keep the original chroma and apply only the change
        // in lightness. Skip corrections outside the gamut.
        if (import_iso != null and import_iso.? <= 160) {
            out = scene.fromLab(.{ scene.toLab(out)[0], lab[1], lab[2] });
            if (scene.atEndpoint(out)) continue;
        }
        // One channel rounding down to zero must not undo the shadow
        // correction in the other two. Preserve the interior code range.
        for (&out) |*v| v.* = @max(table[1], v.*);
        pixel[0..3].* = scene.proPhotoCodes(out);
    }
}

test "HE star a one-code blue step does not switch off the shadow correction" {
    const w = 30;
    var frame: [w * w][4]u16 = @splat(.{ 12000, 12000, 12000, 65535 });
    frame[0] = .{ 1600, 1600, 1, 65535 };
    frame[1] = .{ 1600, 1600, 2, 65535 };
    try heShadows(std.testing.allocator, &frame, w, null);
    try std.testing.expectEqual(1, frame[0][2]);
    try std.testing.expect(frame[0][0] < 1600);
    try std.testing.expectEqualSlices(u16, frame[0][0..2], frame[1][0..2]);
}

test "HE star shadow pedestal keeps channel differences and bounds saturated colours" {
    const rgb = RGB{ 0.055, 0.05, 0.04 };
    const out = heShadowPixel(rgb, scene.toLab(rgb), 0.24, 0);
    try std.testing.expectApproxEqAbs(rgb[0] - rgb[2], out[0] - out[2], 1e-12);
    try std.testing.expect(out[2] < rgb[2]);
    const red = RGB{ 0.03, 0.0001, 0.0001 };
    const dark = heShadowPixel(red, scene.toLab(red), 0.24, 0);
    try std.testing.expect(dark[1] > 0 and dark[0] > dark[1] and dark[1] == dark[2]);
}

test "HE star near-black import noise fades without darkening" {
    const rgb = RGB{ 0.0004, 0.0002, 0.0006 };
    const lab = scene.toLab(rgb);
    const out = heShadowPixel(rgb, lab, 0, 2.8);
    try std.testing.expectApproxEqAbs(scene.luminance(rgb), scene.luminance(out), 1e-12);
    try std.testing.expect(out[2] - out[1] < rgb[2] - rgb[1]);
    try std.testing.expectApproxEqAbs(rgb[2], heShadowPixel(rgb, lab, 0, 0.2)[2], 1e-12);
}

test "HE star low ISO import lowers lightness without changing chroma" {
    const w = 30;
    const sample = [4]u16{ 14000, 11000, 9000, 65535 };
    var frame: [w * w][4]u16 = @splat(sample);
    frame[0] = .{ 0, 8000, 12000, 65535 };
    const clipped = frame[0];
    // Lowering L* at fixed a* and b* would drive blue below zero.
    const near_gamut = [4]u16{ 14000, 11000, 1, 65535 };
    frame[2] = near_gamut;
    try heShadows(std.testing.allocator, &frame, w, 140);
    try std.testing.expectEqual(clipped, frame[0]);
    try std.testing.expectEqual(near_gamut, frame[2]);
    try std.testing.expectEqual(sample[3], frame[1][3]);
    const table = try std.testing.allocator.create([65536]f64);
    defer std.testing.allocator.destroy(table);
    decodeTable(table);
    const before = scene.toLab(decodePixel(table, sample[0..3].*));
    const after = scene.toLab(decodePixel(table, frame[1][0..3].*));
    try std.testing.expect(after[0] < before[0]);
    try std.testing.expectApproxEqAbs(before[1], after[1], 0.01);
    try std.testing.expectApproxEqAbs(before[2], after[2], 0.01);
}

test "HE star controlled Color shadows taper with a black floor and retain endpoints" {
    const w = 30;
    const grey = [4]u16{ 12000, 12000, 12000, 65535 };
    var frame: [w * w][4]u16 = @splat(grey);
    frame[0] = .{ 0, 1000, 12000, 65535 };
    frame[1] = .{ 12000, 65535, 12000, 65535 };
    const original = frame;
    try heShadows(std.testing.allocator, &frame, w, null);
    try std.testing.expectEqualSlices([4]u16, original[0..2], frame[0..2]);
    try std.testing.expect(frame[2][0] < grey[0] and frame[2][0] == frame[2][1]);
    frame = original;
    for ([_]usize{ 8, 25 }) |y| {
        for ([_]usize{ 8, 25 }) |x| frame[y * w + x] = .{ 0, 0, 0, 65535 };
    }
    try heShadows(std.testing.allocator, &frame, w, null);
    try std.testing.expectEqual(grey, frame[2]);
}

pub const zr_baseline = 0.25;

pub fn zrLosslessDirections(iso: u32, has_look: bool) bayer.DirectionMode {
    return if (iso == 100 and has_look) .shared else .local;
}

test "ZR lossless shares green directions only for ISO 100 with a Look" {
    try std.testing.expectEqual(.shared, zrLosslessDirections(100, true));
    try std.testing.expectEqual(.local, zrLosslessDirections(100, false));
    for ([_]u16{ 0, 99, 101, 200 }) |iso|
        try std.testing.expectEqual(.local, zrLosslessDirections(iso, true));
}

pub fn zrLookMode(iso: u32, plus: bool) @import("dcp_map.zig").LookMode {
    if (iso != 100) return .standard;
    return if (plus) .zr_plus_one else .zr;
}

pub fn finishZrMono(rgba: [][4]u16, width: usize, iso: u32) c_int {
    if (zr.supportsProfile(iso, false, false))
        @import("mono_texture.zig").finish(std.heap.page_allocator, rgba, width, .zr) catch return 7;
    return 0;
}

// Both camera buffers are scratch space owned by the caller. Use the first
// import as a fallback when the second pass runs out of headroom.
fn runCanonImport(settings: Render, storage: []Stored, floor: f64, pair: canon.Shadows) c_int {
    const allocator = std.heap.page_allocator;
    const camera = settings.camera;
    const cross = @import("camera_chroma.zig").cross;
    const w = settings.width;
    const neutral = settings.transform.neutral;
    const filtered = allocator.alloc(Camera, camera.len) catch return 5;
    defer allocator.free(filtered);
    cross(bare(camera), filtered, w, 0, neutral, true) catch return 5;
    var job = settings;
    job.camera = wrap(filtered);
    const original = runCanon(job);
    if (original != 0) return original;
    const patch = headroom.PatchShoulder.init(neutral, job.ramp) catch return 0;

    // On a textured frame the retained buffer contains the relative
    // blend. Otherwise reuse the directional input and leave green detail
    // to the wider lightness filter. Keep the input for highlight recovery.
    const weight = pair.weight;
    const blend = if (weight > 0) storage else camera;
    job.camera = if (weight > 0) camera else storage;
    cross(bare(blend), bare(job.camera), w, 0, neutral, false) catch return 5;
    for (filtered, job.rgba) |*base, pixel| base.* = pixel[0..3].*;
    job.sensor = .{ .canon5d4 = patch };
    job.canon_bias = @min(128.0 / 65535.0, 0.625 * floor);
    const adjusted = runCanon(job);
    if (adjusted != 0) return adjusted;
    const imports = @import("canon_import.zig");
    if (!pair.highlights) {
        imports.finish(allocator, job.rgba, filtered, bare(blend), w, weight) catch return 7;
    } else {
        imports.finishHighlights(allocator, job.rgba, filtered, bare(blend), bare(job.camera), w, weight) catch return 7;
    }
    return 0;
}

fn finishCanonMono(pixels: [][4]u16, width: usize, shoulder: bool, plus: bool) void {
    if (shoulder) {
        canon_mono.finish(pixels, width, .sensor_shoulder);
    } else if (plus) {
        canon_mono.finish(pixels, width, .plus_one);
    }
}

// The directional and relative reconstructions are independent of the
// profile. Choose the shadow blend only once the treatment is known.
pub fn finishCanon(settings: Render, input: cr2.Input, high_pedestal: bool, shadows: canon.Shadows, perturbed: bool, colour_detail: bool, gain: f64) c_int {
    const allocator = std.heap.page_allocator;
    var job = settings;
    const camera = bare(job.camera);
    const w = job.width;
    const h = camera.len / w;
    const transform = job.transform;
    const mono = job.treatment == .monochrome;
    const broad = job.canon_mono_pass and canon_mono.needsShoulder(camera, w, input.neutral);
    if (job.canon_mono_pass and !broad and shadows.storage == null) job.canon_projection = perturbed;
    if (shadows.storage) |storage| pair: {
        const floor = estimateBlack(allocator, job.camera, job.codes, w, input.neutral) catch return 6;
        if (shadows.weight > 0) {
            for (camera, bare(storage[0..camera.len])) |base, *relative| relative.* = canon_shadow.combine(base, relative.*, input.neutral, mono, shadows.weight);
        }
        if (job.treatment == .imported) return runCanonImport(job, storage[0..camera.len], floor, shadows);
        // Reuse the directional buffer for fallback codes, including
        // the ordinary Monochrome finish before any endpoint checks.
        const original = runCanon(job);
        if (original != 0) return original;
        if (mono) finishCanonMono(job.rgba, w, broad, perturbed and !broad);
        for (camera, job.rgba) |*base, pixel| base.* = pixel[0..3].*;
        job.camera = storage[0..camera.len];
        job.canon_bias = canon_shadow.offset(floor, job.ramp, shadows.weight);
        if (perturbed and job.sensor.canon5d4 == null) {
            // Neutral +1 EV also uses the curve for the second estimate.
            job.sensor = .{ .canon5d4 = headroom.PatchShoulder.init(input.neutral, gain) catch break :pair };
        }
        const adjusted = runCanon(job);
        if (adjusted != 0) return adjusted;
        if (mono) finishCanonMono(job.rgba, w, broad or perturbed, false);
        for (camera, job.rgba, bare(job.camera)) |base, *pixel, sensor| {
            pixel[0..3].* = canon_shadow.finish(base, pixel[0..3].*, sensor, perturbed and job.look == null, if (perturbed) shadows.weight else 1);
        }
        if (perturbed) @import("canon_plus_detail.zig").finish(job.rgba, camera[0..w], shadows.weight);
    } else {
        const result = runCanon(job);
        if (result != 0) return result;
        if (job.canon_mono_pass) finishCanonMono(job.rgba, w, broad, perturbed and !broad);
    }
    // Apply local contrast once to the final RGB16 codes, after both
    // camera buffers have been released. Replays supply their own pass.
    if (job.canon_mono_pass) {
        @import("mono_contrast.zig").finish(allocator, job.rgba, w, .canon5d4) catch return 7;
        if (job.canon_projection) |plus| canon_mono.finishProjection(job.rgba, w, plus);
        return 0;
    }
    if (colour_detail) {
        @import("canon_color_detail.zig").finish(allocator, job.rgba, w, input.orientation, perturbed, input.iso) catch return 7;
        return 0;
    }
    if (!mono or !high_pedestal) return 0;

    // Keep the directional result for near-black and near-white detail.
    // The first decode already measured the pedestal in the masked columns.
    const lifted = perturbed and input.iso >= 6400;
    var mosaic: ?@import("canon_sensor_detail.zig").Sensor = if (lifted) .{
        .raw = allocator.alloc(u16, (w + 8) * (h + 8)) catch return 6,
        .neutral = input.neutral,
        .black = undefined, // Filled from the masked columns during the detail decode.
    } else null;
    defer if (mosaic) |buf| allocator.free(buf.raw);
    job.camera = canon.monoFrame(allocator, input, if (mosaic) |*buf| buf else null) catch return 5;
    defer allocator.free(job.camera);
    const unlifted = allocator.alloc(u16, job.rgba.len) catch return 6;
    defer allocator.free(unlifted);
    for (unlifted, job.rgba) |*code, pixel| code.* = pixel[0];
    const black = estimateFloor(allocator, job.camera, job.codes, w, transform.neutral, .noise) catch return 6;
    job.black = @min(1.0 / 256.0, job.ramp * black);
    const status = runCanon(job);
    if (status != 0) return status;
    @import("canon_mono_detail.zig").finish(allocator, job.rgba, w, input.grid(), unlifted, lifted, mosaic) catch return 7;
    return 0;
}

pub fn canonShoulder(neutral: RGB, gain: f64, mono: bool) headroom.PatchShoulder {
    // Only the curve selection is limited by the measured gain knots.
    const low = @min(neutral[0], neutral[1], neutral[2]);
    var patch = headroom.PatchShoulder.atPeak(std.math.clamp(gain / low, 1.5, 4));
    patch.extended = mono;
    return patch;
}

test "5D IV highlight recovery keeps the limiting curve outside the measured gains" {
    const neutral = RGB{ 0.5, 1, 0.625 };
    try std.testing.expectEqual(try headroom.PatchShoulder.init(neutral, 2), canonShoulder(neutral, 3, false));
    try std.testing.expectEqual(try headroom.PatchShoulder.init(neutral, 0.75), canonShoulder(neutral, 0.5, false));
    try std.testing.expect(canonShoulder(neutral, 1, true).extended);
}

// Desktop preflight. Import also needs the EXIF ISO.
pub export fn sg_gr3_profile_supported(bytes: [*]const u8, len: usize, imported: bool) bool {
    _ = gr3.parse(bytes[0..len]) catch return false;
    if (imported) _ = gr3.importIso(bytes[0..len]) catch return false;
    return true;
}

test "GR III preflight only requires a valid ISO for import" {
    const data = gr3.fixture();
    try std.testing.expect(sg_gr3_profile_supported(&data, data.len, false));
    try std.testing.expect(!sg_gr3_profile_supported(&data, data.len, true));
    try std.testing.expect(!sg_gr3_profile_supported(&data, data.len - 1, false));
}

pub fn gr3Shoulder(neutral: RGB, ramp: f64, treatment: Treatment, iso: u32, perturbed: bool) !?headroom.PatchShoulder {
    if (treatment == .imported) {
        // Keep higher sensitivities on the directional path, including
        // both ISO 500 modes with their paired black estimate.
        if (iso < 100 or iso > 400) return null;
    } else if (!perturbed and treatment != .prophoto) return null;
    // Cap only the lookup. At 0 EV retain the original rendering below
    // the first measured knot. The +1 EV probe still requires a shoulder.
    const limit = 4 * @min(neutral[0], neutral[1], neutral[2]);
    return headroom.PatchShoulder.init(neutral, @min(ramp, limit)) catch |err| {
        if (perturbed) return err;
        return null;
    };
}

test "GR III shares the calibrated shoulder across colour exposures and preserves the 0 EV fallback" {
    const wb = RGB{ 0.5, 1, 0.625 };
    const first = try headroom.PatchShoulder.init(wb, 0.75);
    const last = try headroom.PatchShoulder.init(wb, 2);
    try std.testing.expectEqual(first, (try gr3Shoulder(wb, 0.75, .prophoto, 0, false)).?);
    try std.testing.expectEqual(last, (try gr3Shoulder(wb, 3, .prophoto, 0, true)).?);
    try std.testing.expectEqual(last, (try gr3Shoulder(wb, 2, .monochrome, 0, true)).?);
    try std.testing.expect(try gr3Shoulder(wb, 1, .monochrome, 0, false) == null);
    for ([_]u16{ 100, 200, 320, 400 }) |iso|
        try std.testing.expectEqual(first, (try gr3Shoulder(wb, 0.75, .imported, iso, false)).?);
    for ([_]u16{ 99, 401, 500, 3200 }) |iso|
        try std.testing.expect(try gr3Shoulder(wb, 1, .imported, iso, false) == null);
    try std.testing.expect(try gr3Shoulder(wb, 0.74, .imported, 100, false) == null);
    try std.testing.expect(try gr3Shoulder(wb, 0.74, .prophoto, 0, false) == null);
    try std.testing.expectError(error.UnsupportedGain, gr3Shoulder(wb, 0.74, .prophoto, 0, true));
}

pub fn gr3Whites(iso: u32, black: u16, white: u16, neutral: RGB, ramp: f64) !?headroom.PatchShoulder {
    if (iso != 200 or ramp <= 1 or black != 64 or white != 16312) return null;
    return gr3Shoulder(neutral, ramp, .prophoto, 0, false);
}

pub fn finishGr3Mono(rgba: [][4]u16, w: usize, mono_iso: u32, perturbed: bool) c_int {
    const allocator = std.heap.page_allocator;
    if (mono_iso == 100) {
        const table = &tables().decode;
        if (perturbed) gr3_mono.finish(true, rgba, w, table) else gr3_mono.finish(false, rgba, w, table);
    } else if (mono_iso >= 320 and mono_iso <= 500) {
        @import("mono_contrast.zig").finish(allocator, rgba, w, if (perturbed) .gr3_plus else .gr3) catch return 7;
    }
    return 0;
}

fn monoLuminance(y: f64, noise: f64) f64 {
    // Reduce the near-black lift smoothly without discarding dim
    // transitions. The correction is bounded by 1/1024 in linear Y.
    if (noise == 0 or y <= 0 or y >= 1) return y;
    return y * (1 - 0.1875 * noise * (1 - y) / (1 + 256 * y));
}

test "Q3 Monochrome sensor response fades in and leaves white fixed" {
    try std.testing.expectEqual(0, bayer.isoStrength(0));
    try std.testing.expectEqual(0, bayer.isoStrength(800));
    try std.testing.expectEqual(1.0 / 3.0, bayer.isoStrength(1600));
    try std.testing.expectEqual(1, bayer.isoStrength(3200));
    try std.testing.expectEqual(1, bayer.isoStrength(12500));
    try std.testing.expectEqual(0.125, monoLuminance(0.125, 0));
    try std.testing.expectEqual(0, monoLuminance(0, 1));
    var previous: f64 = 0;
    for (1..65536) |level| {
        const y = @as(f64, @floatFromInt(level)) / 65535;
        const mapped_y = monoLuminance(y, 1);
        try std.testing.expect(mapped_y > previous and mapped_y <= y);
        try std.testing.expect(y - mapped_y < 1.0 / 1024.0);
        previous = mapped_y;
    }
    try std.testing.expect(monoLuminance(4.0 / 65535.0, 1) > 0);
    try std.testing.expectEqual(1, monoLuminance(1, 1));
}

pub fn q3Noise(treatment: Treatment, has_look: bool, iso: u32, v2: bool) bayer.Q3Noise {
    // Share the green estimate between Standard and Color before applying
    // the profile. Native Monochrome keeps its calibrated green plane.
    return .{
        .iso = if (treatment == .prophoto and !has_look) 0 else iso,
        .low_iso_colour = (treatment == .prophoto or treatment == .imported) and v2 and iso >= 100 and iso <= 500,
        .colour = treatment == .imported or (treatment == .prophoto and has_look),
    };
}

test "Q3 Standard shares low ISO directions with Color without enabling noise reduction" {
    const expect = std.testing.expectEqual;
    for ([_]u16{ 100, 500 }) |iso| {
        try expect(bayer.Q3Noise{ .low_iso_colour = true }, q3Noise(.prophoto, false, iso, true));
        const color = bayer.Q3Noise{ .iso = iso, .colour = true, .low_iso_colour = true };
        try expect(color, q3Noise(.prophoto, true, iso, true));
        try expect(color, q3Noise(.imported, true, iso, true));
        try expect(bayer.Q3Noise{ .iso = iso }, q3Noise(.monochrome, true, iso, true));
        try expect(bayer.Q3Noise{}, q3Noise(.prophoto, false, iso, false));
    }
    for ([_]u16{ 0, 99, 501, 3200 }) |iso| {
        try expect(bayer.Q3Noise{}, q3Noise(.prophoto, false, iso, true));
        try expect(bayer.Q3Noise{ .iso = iso, .colour = true }, q3Noise(.prophoto, true, iso, true));
    }
}

fn runCanon(settings: Render) c_int {
    const allocator = std.heap.page_allocator;
    var job = settings;
    if (job.look != null and
        (job.treatment == .prophoto or job.treatment == .monochrome))
    {
        job.pooled_black = prepareShadows(allocator, job.camera, job.codes, job.width, job.transform.neutral, job.ramp, job.black, job.treatment == .prophoto) catch return 6;
    }
    return finishProfile(job);
}

// The prepared Develop path has already measured black at sensor resolution.
// Bound the gamut test for ordinary ProPhoto colours. The Lab transfer
// is concave, with a linear toe. For RGB between 0.55 M and M, expanding
// chroma by 1.25 leaves X and Z between (1.25*0.55 - 0.25) M and
// (1 + 0.25*0.45)^3 M. Y is unchanged below the white knee. Substitution
// in fromLab puts all three channels inside (0.10 M, 1.64 M).
fn interior(pixel: Linear) bool {
    const m = @max(pixel[0], pixel[1], pixel[2]);
    return m > 0.00001 and m < 0.6 and @min(pixel[0], pixel[1], pixel[2]) > 0.55 * m;
}

// The square root only indexes the search. The actual 16-bit decisions
// use the first float32 input for each code, including ties to even.
const Encoding = struct {
    start: [65536]u16,
    threshold: [65536]f32,

    fn build(self: *Encoding) void {
        self.threshold[0] = 0;
        for (1..65536) |i| {
            const edge = std.math.pow(f64, (@as(f64, @floatFromInt(i)) - 0.5) / 65535, 461.0 / 256.0);
            var bits: u32 = @bitCast(@as(f32, @floatCast(edge)));
            while (proPhoto(@as(f32, @bitCast(bits))) < i) bits += 1;
            while (proPhoto(@as(f32, @bitCast(bits - 1))) >= i) bits -= 1;
            self.threshold[i] = @bitCast(bits);
        }
        var code: u16 = 0;
        for (&self.start, 0..) |*v, i| {
            const root = @as(f32, @floatFromInt(i)) / 65535;
            while (code < 65535 and self.threshold[code + 1] <= root * root) code += 1;
            v.* = code;
        }
    }

    fn encode(self: *const Encoding, x: f32) u16 {
        if (!(x > 0)) return 0;
        if (x >= 1) return 65535;
        var i = self.start[@intFromFloat(@sqrt(x) * 65535)];
        while (x < self.threshold[i]) i -= 1;
        while (i < 65535 and x >= self.threshold[i + 1]) i += 1;
        return i;
    }
};

pub fn deliveryCodes(pixel: Linear, built_in: bool) [4]u16 {
    const rgb = if (built_in and !interior(pixel)) gamut.deliver(pixel) else pixel;
    const transfer = &tables().encoding;
    return .{ transfer.encode(rgb[0]), transfer.encode(rgb[1]), transfer.encode(rgb[2]), 65535 };
}

test "native delivery agrees with the profile at every half code and inside the gamut" {
    const transfer = &tables().encoding;
    for (transfer.threshold[1..]) |edge| {
        const bits: u32 = @bitCast(edge);
        for ([_]f32{ @bitCast(bits - 1), edge }) |x| try std.testing.expectEqual(proPhoto(x), transfer.encode(x));
    }
    for (0..16) |i| for (0..16) |j| for (0..16) |k| {
        const pixel = Linear{ @as(f32, @floatFromInt(i)) / 25, @as(f32, @floatFromInt(j)) / 25, @as(f32, @floatFromInt(k)) / 25 };
        const rgb = gamut.deliver(pixel);
        const codes = deliveryCodes(pixel, true);
        for (rgb, codes[0..3]) |x, v| try std.testing.expectEqual(proPhoto(x), v);
    };
}

pub fn finishProfile(settings: Render) c_int {
    var job = settings;
    if (job.treatment == .imported or ((job.sensor == .q3 or job.sensor == .zr or job.sensor == .gr3_shoulder) and job.treatment == .prophoto)) {
        job.decode = &tables().decode;
    }
    job.render() catch return 7;
    if (job.gr3_whites) |curve| {
        const strength = gr3_mono.whiteStrength(job.rgba);
        if (strength == 0) return 0;
        const table = &tables().decode;
        // Reuse the same camera samples, black estimate and profile. Keep
        // the original grey in alpha until the rolling pass has finished.
        job.sensor = .{ .gr3_shoulder = curve };
        for (job.rgba, bare(job.camera), 0..) |*p, rgb, i| {
            const grey = p[0];
            const alternate = if (table[grey] > 0.75) proPhoto(scene.luminance(job.develop(i) catch return 7)) else grey;
            p.* = .{ alternate, grey, @min(rgb[0], rgb[1], rgb[2]), grey };
        }
        gr3_mono.finishWhites(job.rgba, job.width, table, strength);
    }
    return 0;
}

// Match NumPy's linear percentile, interpolating from the closer endpoint.
fn percentile(sorted: []const f64, fraction: f64) f64 {
    const position = @as(f64, @floatFromInt(sorted.len - 1)) * fraction;
    const i: usize = @intFromFloat(position);
    const t = position - @as(f64, @floatFromInt(i));
    const a = sorted[i];
    const b = sorted[i + 1];
    return if (t < 0.5) a + (b - a) * t else b - (b - a) * (1 - t);
}

// Below the measured floor, borrow up to a quarter of the axial mean.
// Cap each neighbour at the floor so a bright edge cannot bleed into black.
fn unpack(codes: Scale, pixel: Stored) RGB {
    var camera: RGB = undefined;
    for (&camera, @as([3]u32, codes.openRgb(pixel))) |*v, light| v.* = @as(f64, @floatFromInt(light)) / 65535;
    return camera;
}

fn recoverShadows(pixels: []const Stored, codes: Scale, width: usize, i: usize, src: RGB, floor: f64) RGB {
    const peak = @max(src[0], src[1], src[2]);
    if (peak >= floor) return src;
    const x = i % width;
    const neighbours = [_]usize{
        if (x > 0) i - 1 else i,
        if (x + 1 < width) i + 1 else i,
        if (i >= width) i - width else i,
        if (i + width < pixels.len) i + width else i,
    };
    var result = src;
    const weight = (1 - peak / floor) / 16;
    for (neighbours) |j| {
        for (&result, src, unpack(codes, pixels[j])) |*out, v, other| out.* += weight * (@min(floor, other) - v);
    }
    return result;
}

test "noisy shadows use bounded neighbours and preserve flat black" {
    var pixels: [9]Camera = @splat(@splat(0));
    const black: RGB = @splat(0);
    const floor: f64 = 32.0 / 65535.0;
    try std.testing.expectEqual(black, recoverShadows(wrap(&pixels), .{}, 3, 4, black, floor));
    pixels[1] = @splat(65535);
    try std.testing.expectEqual(@as(RGB, @splat(floor / 16)), recoverShadows(wrap(&pixels), .{}, 3, 4, black, floor));
    try std.testing.expectEqual(black, recoverShadows(wrap(&pixels), .{}, 3, 3, black, floor));
    const grey: RGB = @splat(floor);
    try std.testing.expectEqual(grey, recoverShadows(wrap(&pixels), .{}, 3, 4, grey, floor));
}

pub fn prepareShadows(allocator: std.mem.Allocator, pixels: []Stored, codes: Scale, width: usize, neutral: RGB, ramp: f64, black: f64, colour: bool) !f64 {
    return applyShadows(allocator, pixels, width, neutral, ramp, black, colour, try pooledBlack(allocator, pixels, codes, width, neutral));
}

pub fn applyShadows(allocator: std.mem.Allocator, pixels: []Stored, width: usize, neutral: RGB, ramp: f64, black: f64, colour: bool, floor: f64) !f64 {
    if (floor == 0) return 0;
    // Fine texture can mimic noise. Fade out colour smoothing when
    // individual sites still measure at least half the pooled floor.
    const excess = @max(0, floor - 2 * black / ramp);
    if (colour) try @import("camera_guide.zig").filter(allocator, bare(pixels), width, neutral, @min(0.375, excess * 512));
    return @min(1.0 / 256.0, ramp * floor);
}

/// Estimate a floor from neighbourhoods when the darkest single sites
/// measure read noise. Use the quieter tenth of the green blocks to
/// reduce the influence of edges. Variance divided by mean accounts for
/// shot noise increasing with signal. Both are in camera RGB16 codes.
pub fn pooledBlack(allocator: std.mem.Allocator, pixels: []const Stored, codes: Scale, width: usize, neutral: RGB) !f64 {
    const height = pixels.len / width;
    if (width < 12 or height < 12) return 0;
    const cols = 1 + (width - 12) / 17;
    const rows = 1 + (height - 12) / 17;
    const count = rows * cols;
    if (count < 2) return 0;
    const samples = try allocator.alloc(f64, count * 2);
    defer allocator.free(samples);
    const floors = samples[0..count];
    const noise = samples[count..];
    const Blocks = struct {
        pixels: []const Stored,
        codes: Scale,
        width: usize,
        cols: usize,
        neutral: RGB,
        noise: []f64,
        floors: []f64,

        fn measure(self: *const @This(), start: usize, end: usize) void {
            for (start..end) |y| for (0..self.cols) |x| {
                const first = (4 + 17 * y) * self.width + 4 + 17 * x;
                var sum: [3]u32 = @splat(0);
                var squares: u64 = 0;
                for (0..8) |dy| {
                    for (self.pixels[first + dy * self.width ..][0..8]) |pixel| {
                        const rgb: [3]u32 = self.codes.openRgb(pixel);
                        inline for (&sum, rgb) |*v, light| v.* += light;
                        squares += @as(u64, rgb[1]) * rgb[1];
                    }
                }
                const i = y * self.cols + x;
                const green: f64 = @floatFromInt(sum[1]);
                self.noise[i] = (@as(f64, @floatFromInt(squares)) - green * green / 64) / (green + 64);
                self.floors[i] = @min(@as(f64, @floatFromInt(sum[0])) / self.neutral[0], green, @as(f64, @floatFromInt(sum[2])) / self.neutral[2]);
            };
        }
    };
    const blocks = Blocks{ .pixels = pixels, .codes = codes, .width = width, .cols = cols, .neutral = neutral, .noise = noise, .floors = floors };
    @import("develop.zig").strips(&blocks, rows, @min(48, rows), Blocks.measure);
    std.mem.sortUnstable(f64, noise, {}, std.sort.asc(f64));
    // Fade in from three to four codes of normalised standard deviation.
    const weight = std.math.clamp((percentile(noise, 0.10) - 9) / 7, 0, 1);
    if (weight == 0) return 0;
    std.mem.sortUnstable(f64, floors, {}, std.sort.asc(f64));
    // Keep a quarter of the measured signal in the darkest blocks.
    return weight * 0.75 * percentile(floors, 0.0005) / (64 * 65535.0);
}

test "pooled black rejects quiet and isolated samples but measures a noisy pedestal" {
    const w = 64;
    const alloc = std.testing.allocator;
    const neutral = RGB{ 0.5, 1, 0.5 };
    var pixels: [w * w]Camera = @splat(.{ 50, 100, 50 });
    pixels[8 * w + 8] = @splat(0);
    try std.testing.expectEqual(0, try pooledBlack(alloc, wrap(&pixels), .{}, w, neutral));
    for (&pixels, 0..) |*p, i| p.* = .{ 50, if (i % 2 == 0) 0 else 200, 50 };
    try std.testing.expectEqual(0, try estimateBlack(alloc, wrap(&pixels), .{}, w, neutral));
    try std.testing.expectApproxEqAbs(75.0 / 65535.0, try pooledBlack(alloc, wrap(&pixels), .{}, w, neutral), 1e-12);

    for (&pixels, 0..) |*p, i| p.* = .{ 50, if (i % 2 == 0) 50 else 150, 50 };
    const original = pixels;
    _ = try prepareShadows(alloc, wrap(&pixels), .{}, w, neutral, 2, 100.0 / 65535.0, true);
    try std.testing.expectEqualSlices(Camera, &original, &pixels);
}

/// Sample the upright, warped RGB16 crop before chroma filtering.
/// The offset is in linear camera units, before exposure and the 1/256 cap.
pub fn estimateBlack(allocator: std.mem.Allocator, pixels: []const Stored, codes: Scale, width: usize, neutral: RGB) !f64 {
    return estimateFloor(allocator, pixels, codes, width, neutral, .standard);
}

pub fn estimateFloor(allocator: std.mem.Allocator, pixels: []const Stored, codes: Scale, width: usize, neutral: RGB, mode: enum { standard, noise, gr3_import }) !f64 {
    if (width == 0 or pixels.len % width != 0) return error.InvalidDimensions;
    const height = pixels.len / width;
    if (width <= 8 or height <= 8) return 0;
    var white = try matrix.cameraWhite(neutral);
    for (&white) |*v| v.* *= 65535;

    // Sample every 17th pixel starting at (8, 8) on both axes.
    const cols = 1 + (width - 9) / 17;
    const rows = 1 + (height - 9) / 17;
    if (cols * rows == 1) return 0;
    const samples = try allocator.alloc(f64, cols * rows);
    defer allocator.free(samples);
    const first = sampleFloor(pixels, codes, width, white, samples, cols, 8, 8, mode == .noise);
    if (mode != .gr3_import) return first;

    // A GR III quarter turn reverses the long axis. Reflect the grid
    // along that axis so both orientations use the same two sets of
    // sites. Take the smaller subtraction to protect shadow detail.
    const x = if (width > height) (width - 9) % 17 else 8;
    const y = if (width > height) 8 else (height - 9) % 17;
    return @min(first, sampleFloor(pixels, codes, width, white, samples, cols, x, y, false));
}

fn sampleFloor(pixels: []const Stored, codes: Scale, width: usize, white: RGB, samples: []f64, cols: usize, x0: usize, y0: usize, noise: bool) f64 {
    const Sites = struct {
        pixels: []const Stored,
        codes: Scale,
        width: usize,
        white: RGB,
        samples: []f64,
        cols: usize,
        x0: usize,
        y0: usize,

        fn measure(self: *const @This(), start: usize, end: usize) void {
            for (start..end) |y| {
                const first = (self.y0 + 17 * y) * self.width + self.x0;
                for (self.samples[y * self.cols ..][0..self.cols], 0..) |*v, x| v.* = minimumChannel(self.codes.openRgb(self.pixels[first + 17 * x]), self.white);
            }
        }
    };
    const sites = Sites{ .pixels = pixels, .codes = codes, .width = width, .white = white, .samples = samples, .cols = cols, .x0 = x0, .y0 = y0 };
    const rows = samples.len / cols;
    @import("develop.zig").strips(&sites, rows, @min(48, rows), Sites.measure);
    return floorPercentiles(samples, noise);
}

fn minimumChannel(rgb: [3]u32, white: RGB) f64 {
    return @min(
        @as(f64, @floatFromInt(rgb[0])) / white[0],
        @as(f64, @floatFromInt(rgb[1])) / white[1],
        @as(f64, @floatFromInt(rgb[2])) / white[2],
    );
}

// Linear DNGs need the external DCP to resolve white. Keep only the
// original black sampling sites so reduced frames can resolve it too.
pub fn blackSites(allocator: std.mem.Allocator, pixels: []const Camera, width: usize) ![]Camera {
    const cols = 1 + (width - 9) / 17;
    const rows = 1 + (pixels.len / width - 9) / 17;
    const sites = try allocator.alloc(Camera, cols * rows);
    for (0..rows) |y| {
        for (0..cols) |x| sites[y * cols + x] = pixels[(8 + 17 * y) * width + 8 + 17 * x];
    }
    return sites;
}

pub fn siteBlack(allocator: std.mem.Allocator, sites: []const Camera, neutral: RGB) !f64 {
    var white = try matrix.cameraWhite(neutral);
    for (&white) |*v| v.* *= 65535;
    const samples = try allocator.alloc(f64, sites.len);
    defer allocator.free(samples);
    for (sites, samples) |rgb, *v| v.* = minimumChannel(@as(@Vector(3, u16), rgb), white);
    return floorPercentiles(samples, false);
}

fn floorPercentiles(samples: []f64, noise: bool) f64 {
    std.mem.sortUnstable(f64, samples, {}, std.sort.asc(f64));
    if (noise) {
        const median = percentile(samples, 0.005);
        return @min(median / 2, percentile(samples, 0.01) - median);
    }
    const low = percentile(samples, 0.0005);
    return @min(low, percentile(samples, 0.01) - low);
}

test "black estimate matches NumPy on synthetic upright RGB16 crops" {
    const Case = struct { usize, usize, f64 };
    for ([_]Case{
        .{ 944, 1099, 0.0004439993896391241 },
        .{ 177, 351, 0.0009921034561684596 },
        .{ 170, 170, 0.000019134813458457356 },
        .{ 100, 91, 0.0016791599908445869 },
        .{ 29, 94, 0.003659533073929966 },
    }) |case| {
        const h, const w, const expected = case;
        const pixels = try std.testing.allocator.alloc([3]u16, h * w);
        defer std.testing.allocator.free(pixels);
        for (pixels, 0..) |*rgb, i| {
            for (rgb, 0..) |*v, c| v.* = @truncate((3 * i + c) * 7919 + 2345);
        }
        try std.testing.expectEqual(expected, try estimateBlack(std.testing.allocator, wrap(pixels), .{}, w, .{ 2, 5, 3 }));
    }
}

test "GR III ISO 500 imports use the smaller black estimate in either orientation" {
    const allocator = std.testing.allocator;
    const neutral = RGB{ 2, 5, 3 };
    const height = 45;
    inline for (.{ 66, 67, 68 }) |width| {
        var pixels: [width * height]Camera = undefined;
        var rotated: [pixels.len]Camera = undefined;
        for (&pixels, 0..) |*rgb, i| {
            for (rgb, 0..) |*v, c| v.* = @truncate((3 * i + c) * 7919 + 2345);
            rotated[(width - 1 - i % width) * height + i / width] = rgb.*;
        }
        const a = try estimateBlack(allocator, wrap(&pixels), .{}, width, neutral);
        const b = try estimateBlack(allocator, wrap(&rotated), .{}, height, neutral);
        // One grid wins at width 66, the other at 67. At 68 they coincide.
        if (width == 66) try std.testing.expect(a < b);
        if (width == 67) try std.testing.expect(b < a);
        if (width == 68) try std.testing.expectEqual(a, b);
        try std.testing.expectEqual(@min(a, b), try estimateFloor(allocator, wrap(&pixels), .{}, width, neutral, .gr3_import));
        try std.testing.expectEqual(@min(a, b), try estimateFloor(allocator, wrap(&rotated), .{}, height, neutral, .gr3_import));
    }
}

test "black estimate preserves flat, small and already black frames" {
    var pixels: [170 * 170][3]u16 = undefined;
    @memset(&pixels, .{ 120, 400, 300 });
    const n = [3]f64{ 1, 2, 2 };
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(0, try estimateBlack(alloc, wrap(pixels[0..72]), .{}, 9, n));
    try std.testing.expectEqual(0, try estimateBlack(alloc, wrap(pixels[0..81]), .{}, 9, n));
    try std.testing.expectEqual(0, try estimateBlack(alloc, wrap(&pixels), .{}, 170, n));
    pixels[8 * 170 + 8][0] = 100;
    try std.testing.expectApproxEqAbs(40 * (0.01 - 0.0005) * 99 / 65535.0, try estimateBlack(alloc, wrap(&pixels), .{}, 170, n), 1e-16);
    // With 100 samples, the darkest interval spans both percentiles.
    // First the gap limits subtraction, then half the lower percentile.
    try std.testing.expectApproxEqAbs(40 * 0.005 * 99 / 65535.0, try estimateFloor(alloc, wrap(&pixels), .{}, 170, n, .noise), 1e-16);
    pixels[8 * 170 + 8][0] = 0;
    try std.testing.expectApproxEqAbs(240 * 0.005 * 99 / 2.0 / 65535.0, try estimateFloor(alloc, wrap(&pixels), .{}, 170, n, .noise), 1e-16);
    pixels[8 * 170 + 25][0] = 0;
    try std.testing.expectEqual(0, try estimateBlack(alloc, wrap(&pixels), .{}, 170, n));
    try std.testing.expectError(error.InvalidDimensions, estimateBlack(alloc, wrap(&pixels), .{}, 0, n));
    try std.testing.expectError(error.InvalidNeutral, estimateBlack(alloc, wrap(&pixels), .{}, 170, .{ 1, 0, 1 }));
}

// Scripts/profile_render.py _TO_SRGB, computed from row-normalised D50 primaries.
const to_srgb = [3][3]f64{
    .{ 2.034289455890549, -0.7273081486884507, -0.3069813072020986 },
    .{ -0.22892475329199696, 1.2317165835073636, -0.002791830215366483 },
    .{ -0.008469443904531202, -0.1533260005486564, 1.1617954444531875 },
};

const quantize = @import("warp_probe.zig").quantize;

// Bright leaves can look fluorescent even inside the display gamut.
// Ease the excess green towards yellow after tone, leaving gold alone.
fn softenGreen(rgb: *RGB) void {
    const r, const g, const b = rgb.*;
    const excess = g - @max(r, b);
    if (excess <= 0 or g <= 0.25) return;
    const smooth = @import("colour.zig").smooth;
    const amount = excess * smooth(8 * excess / g) * smooth(2 * g - 0.5);
    rgb[0] += 0.5 * amount;
    rgb[2] += 0.25 * amount;
}

// The second matrix adds a multiple of R-G to green and blue. Fade
// smoothly into the base matrix towards magenta and yellow. Using a
// fraction of the channel spread keeps the angle independent of exposure.
fn calibrateRed(rgb: *RGB, red: [2]f64, capture_red: f64) void {
    const r, const g, const b = rgb.*;
    if (r <= @max(g, b)) return;
    const angle = (g - b) / (r - @min(g, b));
    const w = std.math.clamp(@min(1 + 3 * angle, 2 - 5 * angle), 0, 1);
    // Full strength turns darker reds orange. Use the balanced
    // capture level so an Exposure edit cannot change the correction.
    const strength = 0.5 + 0.5 * @import("colour.zig").smooth(16 * capture_red - 1);
    const amount = (r - g) * w * w * (3 - 2 * w) * strength;
    rgb[1] += red[0] * amount;
    rgb[2] += red[1] * amount;
}

// At high saturation, clipping just one channel rotates the hue before
// the other two reach the shoulder. Near black, the linear toe in Lab
// affects the three components at different levels. Hold the hue of a
// midtone on the same ray and keep the curve's lightness and chroma.
fn holdHue(light: RGB, colour: RGB) RGB {
    const high = @max(light[0], light[1], light[2]);
    const low = @max(0, @min(light[0], light[1], light[2]));
    if (high <= 0 or low >= high / 3) return colour;
    var ray: RGB = undefined;
    for (&ray, light) |*v, c| v.* = @max(0, c / high);
    const weight = @min(1, 2 - 6 * low / high);
    // A blue emitter often excites the red sites more than the green
    // sites. Compress only that excess, fading back out towards purple.
    const r, const g, const b = ray;
    if (b == 1 and r > g) {
        const span = b - g;
        const violet = (r - g) / span;
        const lift = @min(violet / 2, (0.5 - violet) / 3);
        if (lift > 0) ray[1] += lift * span;
    }
    const aim = scene.toLab(ray);
    const lab = scene.toLab(colour);
    const length = aim[1] * aim[1] + aim[2] * aim[2];
    if (length == 0) return colour;
    const scale = @sqrt((lab[1] * lab[1] + lab[2] * lab[2]) / length);
    const a = lab[1] + weight * (scale * aim[1] - lab[1]);
    const b_star = lab[2] + weight * (scale * aim[2] - lab[2]);
    return scene.fromLab(.{ lab[0], a, b_star });
}

// Rounding an unbalanced grey and its strongest channel separately
// can leave up to one camera code of disagreement. High exposure gains
// magnify that error. Preserve the rendered Y even when the first few
// codes of a coloured ramp are indistinguishable from grey.
fn balanceRounding(src: [3]u32, white: RGB, rgb: RGB) RGB {
    if (@max(white[0], white[1], white[2]) != 1 or @min(white[0], white[1], white[2]) == 1) return rgb;
    const peak: f64 = @floatFromInt(@max(src[0], src[1], src[2]));
    var error_codes: f64 = 0;
    inline for (src, white) |c, w| {
        error_codes = @max(error_codes, @abs(peak * w - @as(f64, @floatFromInt(c))));
        if (error_codes >= 2) return rgb;
    }
    const y = scene.luminance(rgb);
    if (error_codes <= 1) return @splat(y);
    var result: RGB = undefined;
    inline for (&result, rgb) |*out, c| out.* = y + (error_codes - 1) * (c - y);
    return result;
}

// A small move towards cyan at constant Y. In linear ProPhoto, the sky
// samples have green just above red. Taper to zero either side of that
// hue and exclude weak tints and saturated lights.
fn skyBlue(rgb: RGB) RGB {
    const r, const g, const b = rgb;
    const span = b - r;
    if (span <= b / 8 or span >= 7 * b / 8) return rgb;
    const distance = 12 * (g - r) / span - 0.5;
    if (@abs(distance) >= 1) return rgb;
    const weight = 1 - distance * distance;
    const saturation = span / b;
    const shift = span / 96 * weight * weight * @min(1, 4 * saturation - 0.5, 7 - 8 * saturation);
    const green = shift * scene.luminance(.{ 1, 0, 1 }) / scene.luminance(.{ 0, 1, 0 });
    return .{ r - shift, g + green, b - shift };
}

test "Colour keeps sky gradients ordered and leaves neighbouring colours alone" {
    for ([_]RGB{ @splat(0.2), .{ 0.5, 0.3, 0.2 }, .{ 0.1, 0.4, 0.2 }, .{ 0.3, 0.1, 0.5 }, .{ 0.01, 0.01, 1 } }) |src|
        try std.testing.expectEqual(src, skyBlue(src));
    var previous: f64 = 100;
    for (0..101) |i| {
        const src = RGB{ 0.2, 0.18 + @as(f64, @floatFromInt(i)) / 2000, 0.4 };
        const before = scene.toLab(src);
        const after = scene.toLab(skyBlue(src));
        try std.testing.expectApproxEqAbs(before[0], after[0], 1e-10);
        try std.testing.expect(after[1] < previous);
        try std.testing.expect(after[1] <= before[1]);
        try std.testing.expect(std.math.hypot(after[1], after[2]) <= std.math.hypot(before[1], before[2]) + 0.001);
        previous = after[1];
    }
}

// When the curve increases saturation in the shadows, blend
// equally with a luminance-only gain at the same output Y. Both colours
// are in gamut there. Keep the shoulder's own roll-off as white approaches.
fn balanceChroma(linear: RGB, toned: RGB) RGB {
    const y = scene.luminance(linear);
    if (y == 0) return toned;
    const gain = scene.luminance(toned) / y;
    const span = @max(linear[0], linear[1], linear[2]) - @min(linear[0], linear[1], linear[2]);
    const rise = @max(toned[0], toned[1], toned[2]) - @min(toned[0], toned[1], toned[2]);
    if (rise <= gain * span) return toned;
    var result: RGB = undefined;
    for (&result, linear, toned) |*v, src, dst| v.* = (gain * src + dst) / 2;
    return result;
}

test "Colour holds luminance and limits excess shadow saturation without flattening highlights" {
    for ([_]RGB{ .{ 0.02, 0.05, 0.15 }, .{ 0.05, 0.15, 0.02 } }) |src| {
        var shadow: RGB = undefined;
        for (&shadow, src) |*v, x| v.* = x * x;
        const dst = balanceChroma(src, shadow);
        try std.testing.expectApproxEqAbs(scene.luminance(shadow), scene.luminance(dst), 1e-12);
        const low: usize = if (src[0] < src[2]) 0 else 2;
        const high: usize = if (low == 0) 2 else 1;
        const ratio = dst[low] / dst[high];
        try std.testing.expect(ratio > shadow[low] / shadow[high]);
        try std.testing.expect(ratio < src[low] / src[high]);
    }
    const shoulder = RGB{ 0.9, 0.98, 1 };
    try std.testing.expectEqual(shoulder, balanceChroma(.{ 0.65, 0.9, 1 }, shoulder));
}

// Fade weak casts as all three channels approach white. Use the input
// spread to protect saturated highlights and preserve the toned luminance.
fn softenWhite(linear: RGB, toned: RGB, warm_cast: f64) RGB {
    const low = @min(linear[0], linear[1], linear[2]);
    if (low <= 0.5) {
        if (warm_cast == 0) return toned;
        const y = scene.luminance(toned);
        if (toned[2] >= y) return toned;
        // Reduce a weak blue deficit without shifting the grey axis.
        // Fade out at the shoulder and on strongly coloured surfaces.
        const range = @max(toned[0], toned[1], toned[2]) - @min(toned[0], toned[1], toned[2]);
        const blue = (y - toned[2]) * warm_cast * (1 - 2 * low) * @max(0, 1 - 2 * range / y);
        const offset = blue * scene.luminance(.{ 0, 0, 1 }) / scene.luminance(.{ 1, 1, 0 });
        return .{ toned[0] - offset, toned[1] - offset, toned[2] + blue };
    }
    const peak = @max(linear[0], linear[1], linear[2]);
    const spread = peak - low;
    var fraction = @min(1, (2 * low - 1) * @max(0, 1 - 3 * spread));
    // The DNG shoulder can bring several stops back into view. Above
    // white, absolute differences grow with exposure even for noise.
    // Fade towards relative saturation squared over the next stop.
    if (peak > 1) {
        const saturation = spread / peak;
        const fade = @min(1, peak - 1, 2 * low - 1);
        fraction = @max(fraction, fade * (1 - saturation * saturation));
    }
    const y = scene.luminance(toned);
    var result: RGB = undefined;
    for (&result, toned) |*value, c| value.* = c + fraction * (y - c);
    return result;
}

test "Colour reduces highlight casts without shifting luminance or bleaching saturated colour" {
    const warm = RGB{ 0.98, 0.97, 0.92 };
    const white = softenWhite(.{ 0.91, 0.88, 0.8 }, warm, 0);
    try std.testing.expect(white[0] > white[1] and white[1] > white[2]);
    try std.testing.expect(white[0] - white[2] < warm[0] - warm[2]);
    try std.testing.expectApproxEqAbs(scene.luminance(warm), scene.luminance(white), 1e-12);
    try std.testing.expectEqual(warm, softenWhite(.{ 1, 0.8, 0.6 }, warm, 0));
}

fn encode(rgb: RGB) [3]u16 {
    var out: [3]u16 = undefined;
    inline for (to_srgb, 0..) |row, i| {
        const linear = row[0] * rgb[0] + row[1] * rgb[1] + row[2] * rgb[2];
        const x = std.math.clamp(linear, 0.0, 1.0);
        const encoded = maps.encode(x);
        out[i] = quantize(encoded * 65535.0);
    }
    return out;
}

test "synthetic profile_render._srgb controls" {
    const check = std.testing.expectEqual;
    try check([3]u16{ 0, 0, 0 }, encode(.{ 0, 0, 0 }));
    try check([3]u16{ 65535, 65535, 65535 }, encode(.{ 1, 1, 1 }));
    try check([3]u16{ 30235, 30235, 30235 }, encode(.{ 0.18, 0.18, 0.18 }));
    try check([3]u16{ 2540, 2540, 2540 }, encode(.{ 0.003, 0.003, 0.003 }));
    try check([3]u16{ 2708, 2708, 2708 }, encode(.{ 0.0032, 0.0032, 0.0032 }));
    try check([3]u16{ 0, 33367, 39236 }, encode(.{ 0.1, 0.2, 0.3 }));
    try check([3]u16{ 65535, 18315, 0 }, encode(.{ 0.8, 0.2, -0.1 }));
    try check([3]u16{ 58871, 46109, 64458 }, encode(.{ 0.7, 0.5, 0.9 }));
}

test "round to nearest even" {
    try std.testing.expectEqual(@as(u16, 0), quantize(0.5));
    try std.testing.expectEqual(@as(u16, 2), quantize(1.5));
    try std.testing.expectEqual(@as(u16, 65534), quantize(65534.5));
}

test "Q3 desktop profiles require the matching Adobe Standard v2 DCP" {
    try std.testing.expect(!sg_q3_profile_v2("", 0));
    try std.testing.expect(q3ProfileV2(.{ .model = "LEICA Q3", .name = "Adobe Standard v2" }));
    try std.testing.expect(!q3ProfileV2(.{ .model = "LEICA Q3", .name = "Adobe Standard" }));
    try std.testing.expect(!q3ProfileV2(.{ .model = "Other", .name = "Adobe Standard v2" }));
}

test "green recovery sees adjacent rows across strips and writes the last partial strip" {
    const forward = [9]f64{ 0.7977, 0.1352, 0.0313, 0.2880, 0.7119, 0.0001, 0, 0, 0.8249 };
    const p = profiles.Profile{ .model = "Test", .matrix1 = forward, .forward1 = forward };
    const transform = try Transform.init(p, "Test", 5000, .{ 0.5, 1, 0.5 });
    // Alternating rows have different lift. Only the outer two rows
    // should use a repeated neighbour instead of the opposite colour.
    const w = 3;
    const h = 259;
    var camera: [w * h]Camera = undefined;
    for (&camera, 0..) |*v, i| v.* = if ((i / w) % 2 == 0) .{ 40000, 56000, 40000 } else .{ 28000, 56000, 28000 };
    var response: profile.Response = undefined;
    profile.sg_fitted_response(&response);
    var rgba: [camera.len][4]u16 = @splat(@splat(0));
    const job = Render{
        .codes = .{},
        .camera = wrap(&camera),
        .rgba = &rgba,
        .width = w,
        .transform = transform,
        .ramp = 1,
        .sensor = .{ .q3 = try headroom.PatchShoulder.init(transform.neutral, 1) },
        .black = 0,
        .response = &response,
    };
    try job.render();
    try std.testing.expect(rgba[0][1] != rgba[2 * w][1]);
    for (rgba, 0..) |pixel, i| {
        const row = i / w;
        const reference = if (row == 0 or row == h - 1) 0 else 2 - row % 2;
        try std.testing.expectEqual(rgba[w * reference], pixel);
        try std.testing.expectEqual(65535, pixel[3]);
    }

    // Compare worker strips with one continuous ProPhoto pass. Include
    // an edge at each worker boundary and a partial final strip.
    const table = try std.testing.allocator.create([65536]f64);
    defer std.testing.allocator.destroy(table);
    decodeTable(table);
    const a = Camera{ 14000, 21000, 6000 };
    const b = Camera{ 13000, 13000, 7000 };
    const c = Camera{ 18000, 24000, 5000 };
    const patch = [_]Camera{ a, a, b, a, c, b, a, b, b };
    for (&camera, 0..) |*pixel, i| pixel.* = patch[i % patch.len];
    var input: [camera.len]RGB = undefined;
    var output: [camera.len]RGB = undefined;
    for (&input, 0..) |*pixel, i| {
        const rgb = try job.develop(i);
        for (pixel, rgb) |*v, x| v.* = table[proPhoto(@as(f32, @floatCast(x)))];
    }
    try std.testing.expectEqual(0, detail.sg_colour_detail(&input, input.len, &output, output.len, w, 0));
    var filtered = job;
    filtered.treatment = .prophoto;
    filtered.decode = table;
    try filtered.render();
    for (rgba, output) |actual, expected| {
        const code = Camera{ proPhoto(expected[0]), proPhoto(expected[1]), proPhoto(expected[2]) };
        try std.testing.expectEqual([4]u16{ code[0], code[1], code[2], 65535 }, actual);
    }
    try std.testing.expectEqual([4]u16{ 58218, 48290, 34946, 65535 }, rgba[31 * w + 1]);
    try std.testing.expectEqual([4]u16{ 53202, 40612, 41500, 65535 }, rgba[32 * w + 1]);

    // Hold the gain and shoulder fixed to isolate Ricoh colour detail.
    const standard = rgba;
    try std.testing.expectEqual(0, detail.render(&input, &output, w, 0, .gr3));
    filtered.sensor = .{ .gr3_shoulder = job.sensor.q3 };
    try filtered.render();
    try std.testing.expect(!std.mem.eql([4]u16, &standard, &rgba));
    for (rgba, output) |actual, expected| {
        try std.testing.expectEqual([4]u16{ proPhoto(expected[0]), proPhoto(expected[1]), proPhoto(expected[2]), 65535 }, actual);
    }
}

test "imports at both sharpening radii match one continuous pass across every worker boundary" {
    const alloc = std.testing.allocator;
    const forward = [9]f64{ 0.7977, 0.1352, 0.0313, 0.2880, 0.7119, 0.0001, 0, 0, 0.8249 };
    const p = profiles.Profile{ .model = "Test", .matrix1 = forward, .forward1 = forward };
    const transform = try Transform.init(p, "Test", 5000, .{ 0.5, 1, 0.5 });
    const table = try alloc.create([65536]f64);
    defer alloc.destroy(table);
    decodeTable(table);
    // Independent RGB16 vectors from Scripts/prophoto.py. Preserve both
    // existing endpoints and pixels pushed out of gamut by Lab recombination.
    try std.testing.expectEqual(Camera{ 20103, 33313, 54920 }, sharpenLightness(table, .{ 18350, 31250, 52410 }, .{ 19634, 33438, 56079 }));
    for ([_]Camera{ .{ 65530, 30000, 50444 }, .{ 0, 43000, 50676 } }) |pixel| {
        try std.testing.expectEqual(pixel, sharpenLightness(table, pixel, .{ 65534, 30300, 50700 }));
    }
    const endian = @import("builtin").cpu.arch.endian();
    const entries = [_]f32{ 0, 1, 1, 0, 0.9, 1 };
    const points = [_]f32{ 0, 0, 0.5, 0.6, 1, 1 };
    const curve = try curves.Curve.init(alloc, .{ .bytes = std.mem.asBytes(&points), .endian = endian });
    defer curve.deinit(alloc);
    var response: profile.Response = undefined;
    profile.sg_fitted_response(&response);

    const width = 9;
    const count = width * (64 * workers + 3);
    var camera: [count]Camera = undefined;
    for (&camera, 0..) |*rgb, i| {
        const base: u16 = if (i / width % 17 < 8) 11000 else 15800;
        const offset: u16 = @intCast(i * 3271 % 831);
        rgb.* = .{ base + offset, 2 * base, base - offset };
    }
    var expected: [count][4]u16 = undefined;
    var actual: [count][4]u16 = undefined;
    var job = Render{
        .codes = .{},
        .camera = wrap(&camera),
        .rgba = &expected,
        .width = width,
        .transform = transform,
        .ramp = 1,
        .sensor = .{ .q3 = try headroom.PatchShoulder.init(transform.neutral, 1) },
        .black = 0,
        .response = &response,
        .treatment = .imported,
        .look = .{
            .table = .{ .hues = 1, .sats = 2, .vals = 1, .srgb = false, .bytes = std.mem.asBytes(&entries), .endian = endian },
            .curve = curve,
        },
        .decode = table,
        .import_iso = 100,
    };
    // Constant rows cancel the spatial terms. Scripts/prophoto.py gives
    // sharp minus plain Lab of (1.36567, -18.28984, 12.33295). Retain
    // all, three quarters or none of the chroma term and the same ΔL*.
    {
        var probe = job;
        probe.width = 3;
        probe.camera = wrap(camera[0..3]);
        var sharp: [3]Camera = @splat(@splat(32768));
        const reference: [3][4]u16 = @splat(.{ 35500, 30200, 37000, 65535 });
        try probe.importDetail(alloc, &sharp, &reference, &.{ 0, 0.25, 1 }, 0, 0, 3);
        for (probe.rgba[0..3], [_]u16{ 33902, 33639, 32586 }) |pixel, gray| {
            try std.testing.expectEqual([4]u16{ gray, gray, gray, 65535 }, pixel);
        }
    }
    var plain: [count][4]u16 = @splat(@splat(0));
    try job.render();
    job.rgba = &actual;
    try job.importStrip(alloc, 0, count);
    try std.testing.expectEqualSlices([4]u16, &expected, &actual);
    var temp: [count]Camera = undefined;
    try job.importCodes(alloc, 0, count, &temp, .{ .offset = 0, .pixels = &plain, .guide = null });
    for (plain, 0..) |pixel, i| {
        const direct = try job.develop(i);
        for (pixel[0..3], direct) |code, v| try std.testing.expectEqual(proPhoto(@as(f32, @floatCast(v))), code);
        try std.testing.expectEqual(65535, pixel[3]);
    }
    try std.testing.expect(!std.mem.eql(u8, std.mem.asBytes(&plain), std.mem.asBytes(&expected)));
    job.q3_detail_pass = true;
    job.rgba = &actual;
    try job.render();
    try std.testing.expect(!std.mem.eql([4]u16, &expected, &actual));
    // Filter the original pair in one pass, independently of the
    // sharpening and plain-image halos used by the worker strips.
    var native: [count]Camera = undefined;
    for (&native, expected) |*pixel, rgba| pixel.* = rgba[0..3].*;
    job.rgba = &expected;
    try job.importDetail(alloc, &native, &plain, null, 0, 0, count);
    try std.testing.expectEqualSlices([4]u16, &expected, &actual);
    job.q3_weights = try q3_detail.sensorWeights(transform.forward, transform.neutral);
    try job.importStrip(alloc, 0, count);
    try std.testing.expect(!std.mem.eql([4]u16, &expected, &actual));
    job.rgba = &actual;
    try job.render();
    try std.testing.expectEqualSlices([4]u16, &expected, &actual);
    job.rgba = &expected;
    job.q3_weights = null;
    // Preserve the source triplet when the Color pass returns an endpoint.
    {
        const src: [width]RGB = @splat(.{ 0, 0.5, 1 });
        var out: [width]RGB = undefined;
        var dst: [width][4]u16 = @splat(.{ 0, 42000, 65535, 65535 });
        const before = dst;
        try job.colorDetail(&src, &out, 0, .standard, &dst);
        try std.testing.expectEqualSlices([4]u16, &before, &dst);
    }
    // Feed the high-ISO filter a complete, independently sharpened
    // render. Compare every worker seam and the final short strip.
    job.q3_detail_pass = false;
    job.import_iso = 8000;
    try job.importStrip(alloc, 0, count);
    for (&native, expected) |*pixel, rgba| pixel.* = rgba[0..3].*;
    job.rgba = &actual;
    job.q3_detail_pass = true;
    try job.render();
    try std.testing.expect(!std.mem.eql([4]u16, &expected, &actual));
    try q3_noise.filter(alloc, table, &native, width, 0, &expected, job.import_iso, transform.neutral);
    try std.testing.expectEqualSlices([4]u16, &expected, &actual);
    job.q3_detail_pass = false;
    const patch = job.sensor.q3;
    for ([_]@TypeOf(job.sensor){ .{ .q3 = patch }, .{ .r6 = patch }, .{ .a7iv = patch }, .{ .zr = patch }, .{ .gr3_shoulder = patch }, .{ .gr3 = .standard }, .{ .gr3 = .iso500 }, .{ .gr3 = .detail }, .{ .canon5d4 = null }, .{ .canon5d4 = patch } }) |sensor| {
        job.sensor = sensor;
        job.texture = switch (sensor) {
            .a7iv => .a7iv,
            .zr => .zr,
            .r6 => .r6,
            else => null,
        };
        job.ramp = if (sensor == .gr3) @exp2(-0.5) else 1;
        job.import_iso = 100;
        job.rgba = &expected;
        try job.importStrip(alloc, 0, count);
        job.rgba = &actual;
        try job.render();
        try std.testing.expectEqualSlices([4]u16, &expected, &actual);
        if (job.texture != null) {
            @memset(&actual, @splat(0));
            try job.importStrip(alloc, 0, 3 * width);
            try job.importStrip(alloc, 3 * width, count);
            try std.testing.expectEqualSlices([4]u16, &expected, &actual);
            job.texture = null;
            try job.importStrip(alloc, 0, count);
            try std.testing.expect(!std.mem.eql([4]u16, &expected, &actual));
        }
        job.import_iso = 500;
        try job.render();
        try std.testing.expect(!std.mem.eql(u8, std.mem.asBytes(&actual), std.mem.asBytes(&expected)));
    }
}

test "ProPhoto codes round trip across the entire transfer and clamp at both ends" {
    const table = try std.testing.allocator.create([65536]f64);
    defer std.testing.allocator.destroy(table);
    decodeTable(table);
    for (table, 0..) |value, i| try std.testing.expectEqual(@as(u16, @intCast(i)), proPhoto(value));
    // Verify the float32 intermediate independently of the filtered pass.
    const near = 0.03386486017143596;
    try std.testing.expectEqual(@as(u16, 10001), proPhoto(near));
    try std.testing.expectEqual(@as(u16, 10000), proPhoto(@as(f32, near)));
    try std.testing.expectEqual(@as(u16, 0), proPhoto(-0.001));
    try std.testing.expectEqual(@as(u16, 65535), proPhoto(4));
}
