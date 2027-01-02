//! Finished RGB pictures through the same Develop stages as RAW files.
const std = @import("std");
const stages = @import("develop.zig");
const tone = @import("develop_tone.zig");
const sdr = @import("sdr_profile.zig");
const wb = @import("dcp_neutral.zig");
const Pixel = [4]u16;
const allocator = std.heap.page_allocator;

// Keep in sync with include/grain.h.
pub const Settings = extern struct {
    exposure_ev: f64 = 0,
    temperature: f64 = 6500,
    tint: f64 = 0,
    profile: ?*const stages.Settings = null,
    develop: ?*const stages.Settings = null,
    cancelled: ?*const fn () callconv(.c) bool = null,
};

pub export fn sg_rgb_look(source: ?[*]const Pixel, w: usize, h: usize, full_long_edge: usize, options: ?*const Settings, out: ?[*]Pixel, out_w: usize, out_h: usize) c_int {
    if (source == null or options == null or out == null) return 1;
    const area = std.math.mul(usize, w, h) catch return 2;
    if (area == 0 or full_long_edge < @max(w, h)) return 2;
    const edits = options.?.*;
    const develop = if (edits.develop) |d| d.* else stages.Settings{};
    if (!(@abs(edits.exposure_ev) <= 5) or !(edits.temperature >= 2000)) return 8;
    var width: usize = 0;
    var height: usize = 0;
    if (stages.sg_develop_size(w, h, &develop, &width, &height) != 0) return 8;
    if (width != out_w or height != out_h) return 2;
    const input = source.?[0..area];
    const output = out.?[0 .. width * height];
    const light = lighting(edits) catch return 8;
    if (edits.exposure_ev == 0 and light == null and edits.profile == null and std.meta.eql(develop, stages.Settings{})) {
        if (output.ptr != input.ptr) @memcpy(output, input);
        return 0;
    }
    const pixels = allocator.alloc(f32, area * 3) catch return 5;
    defer allocator.free(pixels);
    var picture = stages.Picture{ .pixels = pixels, .width = w, .height = h, .full_long_edge = full_long_edge, .cancelled = edits.cancelled };
    render(&picture, input, output, edits, develop) catch |err| return switch (err) {
        error.Cancelled => 9,
        error.OutOfMemory => 5,
        else => 7,
    };
    return 0;
}

fn render(picture: *stages.Picture, input: []const Pixel, output: []Pixel, settings: Settings, develop: stages.Settings) !void {
    const original = @import("region.zig").Original{ .picture = .{ .pixels = input, .settings = settings } };
    const first = try original.startScene(picture, develop);
    for (input) |pixel| {
        if (pixel[3] != 65535) break;
    } else {
        try stages.applyFrom(picture, develop, allocator, null, first, .calibration);
        return stages.parallel(picture, output, encodeRows);
    }

    // Colour and detail work on unmultiplied pixels. Geometry blends
    // neighbours, so give it premultiplied ones and move the alpha the same
    // way. Vignette and grain follow the crop.
    var before = develop;
    inline for (geometry_fields ++ .{ "vignette", "grain", "film_grain" }) |name| @field(before, name) = @field(stages.Settings{}, name);
    try stages.applyFrom(picture, before, allocator, null, first, .calibration);
    const values = try allocator.alloc(f32, picture.pixels.len);
    defer allocator.free(values);
    var alpha = picture.*;
    alpha.pixels = values;
    associate(picture, &alpha, input, picture.width);
    const geometry = @import("geometry.zig");
    try geometry.apply(picture, develop, allocator);
    try geometry.apply(&alpha, develop, allocator);
    unassociate(picture, &alpha);
    try stages.applyFrom(picture, develop, allocator, null, .vignette, .calibration);
    try stages.parallel(picture, output, encodeRows);
    applyAlpha(output, alpha.rows(0, alpha.height));
}

fn associate(picture: *stages.Picture, alpha: *stages.Picture, input: []const Pixel, stride: usize) void {
    for (0..picture.height) |y| {
        const row = input[y * stride ..][0..picture.width];
        for (alpha.rows(y, y + 1), picture.rows(y, y + 1), row) |*a, *rgb, pixel| {
            a.* = @splat(@as(f32, @floatFromInt(pixel[3])) / 65535);
            for (rgb) |*v| v.* *= a[0];
        }
    }
}

fn unassociate(picture: *stages.Picture, alpha: *stages.Picture) void {
    for (alpha.rows(0, alpha.height), picture.rows(0, picture.height)) |*a, *rgb| {
        a.* = @splat(std.math.clamp(a[0], 0, 1));
        for (rgb) |*v| v.* = if (a[0] > 0) v.* / a[0] else 0;
    }
}

pub fn applyAlpha(output: []Pixel, alpha: []const [3]f32) void {
    for (output, alpha) |*pixel, a| {
        for (pixel[0..3]) |*c| c.* = @intFromFloat(@round(@as(f32, @floatFromInt(c.*)) * a[0]));
        pixel[3] = @intFromFloat(@round(65535 * a[0]));
    }
}

// Bands and native sections share the export alpha treatment. The caller
// owns the projected alpha plane until it has applied the final grain.
pub fn project(source: *stages.Picture, dest: *stages.Picture, input: []const Pixel, plan: @import("geometry.zig").Plan, scratch: std.mem.Allocator) !?stages.Picture {
    const geometry = @import("geometry.zig");
    const moved = dest.pixels.ptr != source.pixels.ptr;
    const transparent = for (input) |p| {
        if (p[3] != 65535) break true;
    } else false;
    if (!transparent) {
        if (moved) try geometry.project(source.*, dest, plan);
        return null;
    }
    var alpha = dest.*;
    alpha.pixels = try scratch.alloc(f32, dest.pixels.len);
    errdefer scratch.free(alpha.pixels);
    // A section borrows the original. The band reader starts at the first row.
    const stride = if (source.canvas) |size| size[0] else source.width;
    const offset = if (source.canvas != null) source.origin[1] * stride + source.origin[0] else 0;
    if (moved) {
        var mask = source.*;
        mask.pixels = try scratch.alloc(f32, source.pixels.len);
        defer scratch.free(mask.pixels);
        associate(source, &mask, input[offset..], stride);
        try geometry.project(mask, &alpha, plan);
        try geometry.project(source.*, dest, plan);
    } else associate(source, &alpha, input[offset..], stride);
    unassociate(dest, &alpha);
    return alpha;
}

// The native colour conversion supplies consecutive ProPhoto rows from
// the decoded original. Keep only a band and the neighbouring bilinear taps.
const Reader = *const fn (*const anyopaque, usize, usize, [*]Pixel) callconv(.c) bool;

pub export fn sg_rgb_reduce(context: ?*const anyopaque, read: ?Reader, w: usize, h: usize, out: ?[*]Pixel, out_w: usize, out_h: usize) c_int {
    if (context == null or read == null or out == null) return 1;
    const geometry = @import("geometry.zig");
    const edge = @max(out_w, out_h);
    if (edge == 0 or edge >= @max(w, h) or w > std.math.maxInt(u32) or h > std.math.maxInt(u32)) return 2;
    const plan = geometry.Plan.init(w, h, .{ .edge = edge }) catch return 2;
    if (plan.width != out_w or plan.height != out_h or w * h > std.math.maxInt(usize) / 16) return 2;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const rows = @max(1, (768 * 1024 / w) * out_h / h);
    var y: usize = 0;
    while (y < out_h) : (y += rows) {
        defer _ = arena.reset(.retain_capacity);
        const end = @min(y + rows, out_h);
        const first = (y * h / out_h) -| 1;
        const last = @min(h, end * h / out_h + 2);
        const pixels = scratch.alloc(Pixel, (last - first) * w) catch return 5;
        if (!read.?(context.?, first, last - first, pixels.ptr)) return 9;
        var source = stages.Picture{
            .width = w,
            .height = last - first,
            .origin = .{ 0, first },
            .full_long_edge = @max(w, h),
            .pixels = scratch.alloc(f32, pixels.len * 3) catch return 5,
        };
        const job = Source{ .pixels = pixels, .light = null, .response = null };
        stages.parallel(&source, &job, Source.rows) catch return 7;
        const output = out.?[y * out_w .. end * out_w];
        var dest = stages.Picture{
            .width = out_w,
            .height = end - y,
            .origin = .{ 0, y },
            .full_long_edge = edge,
            .pixels = scratch.alloc(f32, output.len * 3) catch return 5,
        };
        const alpha = project(&source, &dest, pixels, plan, scratch) catch return 5;
        stages.parallel(&dest, output, encodeRows) catch return 7;
        if (alpha) |a| applyAlpha(output, a.rows(0, a.height));
    }
    return 0;
}

const geometry_fields = .{
    "distortion", "vertical", "horizontal", "rotation",           "aspect", "scale",      "offset_x", "offset_y",
    "upright",    "crop",     "straighten", "sensor_orientation", "turns",  "crop_ratio", "centre_x", "centre_y",
    "edge",
};

pub const to_xyz = [9]f64{
    0.797666111, 0.135192313, 0.031341576,
    0.288037048, 0.711877319, 0.000085633,
    0,           0,           0.8249,
};

// A finished picture already has a white point. Increase the ratio of
// light to remaining headroom, keeping both endpoints fixed. The toe,
// midtone gain and breadth of the shoulder follow the grey wedge.
fn brighten(x: f64, ev: f64) f64 {
    // Start at the nominal gain near black, then lift the shadows
    // smoothly towards the measured strength at middle grey.
    const toe = x * (165 + 55 * ev);
    const shadows = 1 + 0.48 * toe * toe / (1 + toe * toe);
    const t = @min(1, x * (4 + 2 * ev * ev));
    const middle = ev * (shadows + (0.19 - 0.032 * ev) * t * t * (3 - 2 * t));
    const shoulder = ev / (ev + 0.1) * std.math.pow(f64, x, 5.5 / (1 + 0.25 * ev * ev));
    return x / (x + (1 - x) * @exp2(-middle - shoulder));
}

pub fn buildExposure(table: *tone.Table, ev: f64) void {
    for (table, 0..) |*value, i| {
        const root = @as(f64, @floatFromInt(i)) / (table.len - 1);
        value.* = @floatCast(brighten(root * root, ev));
    }
}

// With gain g, scale the lost light (1-g) by the headroom in a
// finished picture. Keep the toe near straight gain and steepen the
// middle. A sixth power lets white follow only on deeper cuts.
// Clamp the weight, not the channel: white balance may exceed either end.
fn darken(x: f32, gain: f32) f32 {
    const t = std.math.clamp(x, 0, 1);
    const room = 1 - t;
    const loss = 1 - gain;
    const cube = loss * loss * loss;
    const middle = room * (1 + t / (t + 1.0 / 32.0));
    const highlights = t * (1 + 6 * room);
    return x * (gain / (gain + loss * middle + cube * cube * highlights));
}

fn brightened(x: f32, ev: f32) f32 {
    return if (x > 0 and x < 1) @floatCast(brighten(x, @min(ev, 5))) else x;
}

// Keep the middle channel in the same position between the two extremes.
pub fn expose(rgb: *[3]f32, ev: f32) void {
    if (ev == 0) return;
    const lo = @min(rgb[0], rgb[1], rgb[2]);
    const hi = @max(rgb[0], rgb[1], rgb[2]);
    const gain = @exp2(ev);
    const dark = if (ev < 0) darken(lo, gain) else brightened(lo, ev);
    const light = if (ev < 0) darken(hi, gain) else brightened(hi, ev);
    const scale = if (hi > lo) (light - dark) / (hi - lo) else 0;
    for (rgb) |*c| c.* = dark + (c.* - lo) * scale;
}

// The picture is already balanced. Scaling the Bradford cones moves
// its white to the chosen point. Exposure follows this transform.
pub fn lighting(edits: Settings) !?[3]@Vector(3, f32) {
    if (edits.temperature == 6500 and edits.tint == 0) return null;
    const from = try wb.sliderCones(edits.temperature, edits.tint);
    const to = try wb.sliderCones(6500, 0);
    var columns: [3]@Vector(3, f32) = undefined;
    for (&columns, 0..) |*column, i| {
        var unit = [3]f64{ 0, 0, 0 };
        unit[i] = 1;
        var cone = wb.multiply(wb.bradford_matrix, wb.multiply(to_xyz, unit));
        for (&cone, from, to) |*c, a, b| c.* *= b / a;
        const rgb = try wb.solveLinear(to_xyz, try wb.solveLinear(wb.bradford_matrix, cone));
        column.* = .{ @floatCast(rgb[0]), @floatCast(rgb[1]), @floatCast(rgb[2]) };
    }
    return columns;
}

fn encodeRows(output: []Pixel, picture: *stages.Picture, first: usize, end: usize) void {
    for (picture.rows(first, end), output[first * picture.width .. end * picture.width]) |rgb, *pixel|
        pixel.* = sdr.deliveryCodes(rgb, false);
}

pub const Source = struct {
    pixels: []const Pixel,
    light: ?[3]@Vector(3, f32),
    response: ?*const tone.Table,
    film: @import("film_profile.zig").Profile = .{},
    exposure: f32 = 0,

    pub fn rows(self: *const Source, picture: *stages.Picture, first: usize, end: usize) void {
        const table = &sdr.tables().decode;
        for (picture.rows(first, end), self.pixels[first * picture.width .. end * picture.width]) |*rgb, pixel| {
            for (rgb, pixel[0..3]) |*v, code| v.* = @floatCast(table[code]);
        }
        for (picture.rows(first, end), self.pixels[first * picture.width .. end * picture.width]) |*rgb, pixel| {
            // Codes are premultiplied after encoding, and the encoding is a power.
            if (pixel[3] == 65535 or pixel[3] == 0) continue;
            const gain = std.math.pow(f32, 65535 / @as(f32, @floatFromInt(pixel[3])), 461.0 / 256.0);
            for (rgb) |*v| v.* = @min(1, v.* * gain);
        }
        if (self.light) |light| {
            for (picture.rows(first, end)) |*rgb| {
                var sum: @Vector(3, f32) = @splat(0);
                for (light, rgb.*) |column, v| sum += column * @as(@Vector(3, f32), @splat(v));
                rgb.* = sum;
            }
        }
        if (self.response) |response| {
            tone.endpointRows(response, picture, first, end);
        } else if (self.exposure < 0) {
            for (picture.rows(first, end)) |*rgb| expose(rgb, self.exposure);
        }
        if (self.film.table != null) {
            for (picture.rows(first, end)) |*rgb| rgb.* = self.film.picture(rgb.*);
        }
    }
};

/// Repairs the finished picture itself, in place, before anything reads it.
pub export fn sg_rgb_repair(pixels: [*]Pixel, w: usize, h: usize, full_edge: usize, set: *const @import("spot_record.zig").Set) c_int {
    const Codes = struct {
        pixels: [*]Pixel,
        width: usize,
        pub fn read(self: @This(), x: usize, y: usize) [3]f32 {
            var rgb: [3]f32 = undefined;
            for (&rgb, self.pixels[y * self.width + x][0..3]) |*v, code| v.* = @floatCast(sdr.tables().decode[code]);
            return rgb;
        }
        pub fn write(self: @This(), x: usize, y: usize, value: [3]f32) void {
            const pixel = &self.pixels[y * self.width + x];
            for (pixel[0..3], value) |*code, v| code.* = @min(pixel[3], sdr.proPhoto(v));
        }
    };
    @import("spots.zig").apply(Codes{ .pixels = pixels, .width = w }, w, h, full_edge, set) catch |err| return @import("spots.zig").repairStatus(err);
    return 0;
}

test "RGB pictures keep every code without edits and brighten middle grey before cropping" {
    const grey = sdr.proPhoto(0.18);
    const source = [_]Pixel{ .{ 1, 20000, 65535, 65535 }, .{ grey, grey, grey, 65535 } };
    var out: [2]Pixel = undefined;
    try std.testing.expectEqual(0, sg_rgb_look(&source, 2, 1, 2, &.{}, &out, 2, 1));
    try std.testing.expectEqual(source, out);
    // The first stop down takes middle grey to about two fifths of
    // its original light. Positive targets use the Classic 16.1 grey wedge.
    var settings = stages.Settings{ .crop = .{ 0.5, 0, 1, 1 } };
    var one: [1]Pixel = undefined;
    try std.testing.expectEqual(2, sg_rgb_look(&source, 2, 1, 2, &.{ .develop = &settings }, &out, 2, 1));
    for ([_]f64{ -1, 0.33, 0.68, 1, 2 }, [_]f64{ 0.18 * 0.4, 0.243, 0.323, 0.406, 0.673 }) |ev, target| {
        try std.testing.expectEqual(0, sg_rgb_look(&source, 2, 1, 2, &.{ .exposure_ev = ev, .develop = &settings }, &one, 1, 1));
        for (one[0][0..3]) |v| try std.testing.expectApproxEqAbs(target, sdr.tables().decode[v], 0.003);
    }
    try std.testing.expectEqual(8, sg_rgb_look(&source, 2, 1, 2, &.{ .exposure_ev = 5.1 }, &out, 2, 1));
}

test "lowering exposure darkens mid-tones and releases white on deep cuts" {
    try std.testing.expect(darken(1, 0.5) > 0.75);
    try std.testing.expect(darken(0.25, 0.5) < 0.125);
    // At five stops white should retain less than half a stop of protection.
    try std.testing.expect(darken(1, 1.0 / 32.0) < @sqrt(2.0) / 32.0);
}

test "lowering exposure stays ordered in tone and stops through white balance headroom" {
    var previous: [1025]f32 = undefined;
    for (0..1001) |step| {
        const gain = @exp2(-@as(f32, @floatFromInt(step)) / 100);
        var last: f32 = -1;
        for (&previous, 0..) |*prev, i| {
            const x = @as(f32, @floatFromInt(i)) / 512 - 0.25;
            const y = darken(x, gain);
            try std.testing.expect(y >= last and y >= @min(x, 0) and y <= @max(x, 0));
            if (step == 0) {
                try std.testing.expectEqual(x, y);
            } else {
                try std.testing.expect(if (x < 0) y >= prev.* else y <= prev.*);
            }
            last = y;
            prev.* = y;
        }
    }
}

test "lowering exposure preserves separation in a bright blue sky and protects white" {
    const sky = [3]f64{ 0.4, 0.6, 0.8 };
    const source = [_]Pixel{
        .{ sdr.proPhoto(sky[0]), sdr.proPhoto(sky[1]), sdr.proPhoto(sky[2]), 65535 },
        @splat(65535),
    };
    var out: [2]Pixel = undefined;
    try std.testing.expectEqual(0, sg_rgb_look(&source, 2, 1, 2, &.{ .exposure_ev = -1 }, &out, 2, 1));
    const linear = &sdr.tables().decode;
    try std.testing.expect(linear[out[1][0]] > 0.7);
    try std.testing.expect(linear[out[0][2]] / linear[out[0][0]] > sky[2] / sky[0] + 0.1);
}

test "RGB white balance warms with Temp, turns magenta with Tint and holds at the ends" {
    const grey = [_]Pixel{.{ 20000, 20000, 20000, 65535 }};
    var out: [1]Pixel = undefined;
    try std.testing.expectEqual(0, sg_rgb_look(&grey, 1, 1, 1, &.{ .temperature = 9000 }, &out, 1, 1));
    try std.testing.expect(out[0][0] > out[0][1] and out[0][1] > out[0][2]);
    try std.testing.expectEqual(0, sg_rgb_look(&grey, 1, 1, 1, &.{ .tint = 60 }, &out, 1, 1));
    try std.testing.expect(out[0][0] > out[0][1] and out[0][2] > out[0][1]);
    for ([_]f64{ 2000, 50000 }) |kelvin| for ([_]f64{ -150, 150 }) |tint| {
        try std.testing.expectEqual(0, sg_rgb_look(&grey, 1, 1, 1, &.{ .temperature = kelvin, .tint = tint }, &out, 1, 1));
    };
    try std.testing.expectEqual(8, sg_rgb_look(&grey, 1, 1, 1, &.{ .temperature = 1900 }, &out, 1, 1));
}

test "transparent RGB keeps its alpha, its edge colour and the picture that an opaque one has" {
    // Half of a row is transparent. Black hides under it, as after premultiplying.
    var source: [64]Pixel = undefined;
    var solid: [64]Pixel = undefined;
    for (&source, &solid, 0..) |*pixel, *full, i| {
        const alpha: u32 = if (i % 8 < 3) 0 else if (i % 8 == 3) 32768 else 65535;
        full.* = .{ 40000, 20000, 10000, 65535 };
        for (pixel[0..3], full[0..3]) |*c, v| c.* = @intCast((@as(u32, v) * alpha + 32767) / 65535);
        pixel[3] = @intCast(alpha);
    }
    var clear: [64]Pixel = undefined;
    var opaque_out: [64]Pixel = undefined;
    const colour = stages.Settings{ .contrast = 40, .saturation = 30, .vignette = -40 };
    try std.testing.expectEqual(0, sg_rgb_look(&source, 8, 8, 8, &.{ .exposure_ev = 0.5, .develop = &colour }, &clear, 8, 8));
    try std.testing.expectEqual(0, sg_rgb_look(&solid, 8, 8, 8, &.{ .exposure_ev = 0.5, .develop = &colour }, &opaque_out, 8, 8));
    for (clear, opaque_out, source) |a, b, original| {
        try std.testing.expectEqual(original[3], a[3]);
        for (a[0..3], b[0..3]) |c, v| {
            const expected = @as(f32, @floatFromInt(v)) * @as(f32, @floatFromInt(original[3])) / 65535;
            try std.testing.expectApproxEqAbs(expected, @as(f32, @floatFromInt(c)), 3);
        }
    }
    // Half size mixes a clear and a half clear column. Its colour must not turn dark.
    const small = stages.Settings{ .edge = 4 };
    var reduced: [16]Pixel = undefined;
    try std.testing.expectEqual(0, sg_rgb_look(&source, 8, 8, 8, &.{ .develop = &small }, &reduced, 4, 4));
    for (reduced) |pixel| {
        if (pixel[3] < 2000) continue;
        const red = @as(f32, @floatFromInt(pixel[0])) / @as(f32, @floatFromInt(pixel[3]));
        try std.testing.expectApproxEqAbs(@as(f32, 40000.0 / 65535.0), red, 0.01);
    }
}

test "a profile acts before the sliders and leaves them their whole range" {
    const source = [_]Pixel{.{ 40000, 20000, 10000, 65535 }};
    const vivid = stages.Settings{ .saturation = 16, .contrast = 16 };
    var last: ?u16 = null;
    var out: [1]Pixel = undefined;
    for ([_]f32{ -100, -90, 0, 90, 100 }) |amount| {
        const develop = stages.Settings{ .saturation = amount };
        try std.testing.expectEqual(0, sg_rgb_look(&source, 1, 1, 1, &.{ .profile = &vivid, .develop = &develop }, &out, 1, 1));
        const spread = out[0][0] - out[0][2];
        if (last) |previous| try std.testing.expect(spread > previous) else try std.testing.expectEqual(0, spread);
        last = spread;
    }
}

test "a cancelled render stops between stages" {
    const S = struct {
        fn yes() callconv(.c) bool {
            return true;
        }
    };
    const source = [_]Pixel{.{ 40000, 20000, 10000, 65535 }};
    var out: [1]Pixel = undefined;
    const develop = stages.Settings{ .contrast = 10 };
    try std.testing.expectEqual(9, sg_rgb_look(&source, 1, 1, 1, &.{ .develop = &develop, .cancelled = S.yes }, &out, 1, 1));
}

test "film Strength moves smoothly from the edited Monochrome mix to each print" {
    const profiles = @import("film_profile.zig");
    const w = 24;
    const h = 16;
    var source: [w * h]Pixel = undefined;
    for (&source, 0..) |*p, i| p.* = .{ @truncate(337 * i), @truncate(571 * i), @truncate(263 * i), 65535 };
    const mix = [8]f32{ 0, 0, 0, 0, 0, -100, 0, 0 };
    for ([_][*:0]const u8{ "b1", "b2", "b3", "b4" }) |key| {
        var s = stages.Settings{ .highlights = -92, .contrast = 45, .black_and_white = true, .grey_mix = mix };
        const options = Settings{ .develop = &s };
        var a: [w * h]Pixel = undefined;
        var b: [w * h]Pixel = undefined;
        try std.testing.expectEqual(0, sg_rgb_look(&source, w, h, w, &options, &a, w, h));
        s.black_and_white = false;
        s.grey_mix = @splat(0);
        try std.testing.expect(profiles.sg_film_build(key, 0, &mix, true, &s.film));
        defer profiles.sg_film_release(s.film.table.?);
        var peak: u64 = 0;
        var total: u64 = 0;
        for (1..101) |step| {
            s.film.strength = @as(f32, @floatFromInt(step)) / 100;
            try std.testing.expectEqual(0, sg_rgb_look(&source, w, h, w, &options, &b, w, h));
            var change: u64 = 0;
            for (a, b) |prev, next| {
                for (prev, next) |x, y| change += @max(x, y) - @min(x, y);
            }
            peak = @max(peak, change);
            total += change;
            a = b;
        }
        try std.testing.expect(peak * 100 <= 2 * total);
    }
}
