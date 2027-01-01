//! Shared Develop stages. Pixels are tightly packed, linear ProPhoto RGB.
//! Preserve negative values and highlight headroom until final encoding.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Picture = struct {
    pixels: []f32,
    cache: ?*restart.Cache = null,
    local: @import("masks.zig").Frame = .{},
    // Set when masks changed the tones that Highlights and Shadows measure.
    scene: ?@import("develop_local.zig").Scene = null,
    // Asked between stages, on the calling thread.
    cancelled: ?*const fn () callconv(.c) bool = null,
    width: usize,
    height: usize,
    // Native dimensions before cropping. Grain uses the same strength at every zoom.
    full_long_edge: usize,
    // Native sections keep the image coordinates of their first sample.
    origin: [2]usize = .{ 0, 0 },
    canvas: ?[2]usize = null,
    noise_floor: ?f32 = null,
    guides: ?*@import("guides.zig").Guides = null,
    grain_edge: usize = 0,
    // A monochrome camera profile has already discarded the source hues.
    colour_guide: ?[]const [3]f32 = null,

    camera: ?@import("develop_tone.zig").Camera = null,

    pub fn rows(self: Picture, first: usize, end: usize) [][3]f32 {
        return std.mem.bytesAsSlice([3]f32, std.mem.sliceAsBytes(self.pixels[3 * first * self.width .. 3 * end * self.width]));
    }

    pub fn scale(self: Picture) f32 {
        if (self.canvas != null) return 1;
        return @as(f32, @floatFromInt(@max(self.width, self.height))) / @as(f32, @floatFromInt(self.full_long_edge));
    }
};

pub const Curve = extern struct {
    points: ?[*]const @import("curve.zig").Point = null,
    count: usize = 0,
};

pub const Control = @import("colour.zig").Control;
const zero = Control{ .hue = 0, .saturation = 0, .luminance = 0 };

// Keep in sync with include/develop.h. All amounts use slider units.
pub const Settings = extern struct {
    contrast: f32 = 0,
    whites: f32 = 0,
    blacks: f32 = 0,
    highlights: f32 = 0,
    shadows: f32 = 0,
    glow: @import("glow.zig").List = .{},

    regions: [4]f32 = @splat(0),
    splits: [3]f32 = .{ 25, 50, 75 },
    curves: [4]Curve = @splat(.{}),
    mixer: [8]Control = @splat(zero),
    grey_mix: [8]f32 = @splat(0),
    black_and_white: bool = false,
    vibrance: f32 = 0,
    saturation: f32 = 0,
    grading: [4]Control = @splat(zero),
    blending: f32 = 50,
    balance: f32 = 0,

    texture: f32 = 0,
    clarity: f32 = 0,
    dehaze: f32 = 0,
    luminance: f32 = 0,
    luma_detail: f32 = 50,
    luma_contrast: f32 = 0,
    chroma: f32 = 0,
    chroma_detail: f32 = 50,
    smoothness: f32 = 50,
    sharpen: f32 = 0,
    radius: f32 = 1,
    detail: f32 = 25,
    masking: f32 = 0,

    distortion: f32 = 0,
    lens_amount: f32 = 0,
    lens_midpoint: f32 = 50,
    vertical: f32 = 0,
    horizontal: f32 = 0,
    rotation: f32 = 0,
    aspect: f32 = 0,
    scale: f32 = 100,
    offset_x: f32 = 0,
    offset_y: f32 = 0,
    upright: [9]f64 = @import("perspective.zig").identity,
    crop: [4]f64 = .{ 0, 0, 1, 1 },
    straighten: f64 = 0,
    sensor_orientation: u32 = 0,
    turns: u32 = 0,
    crop_ratio: f64 = 0,
    centre_x: f64 = 0.5,
    centre_y: f64 = 0.5,
    edge: usize = 0,
    vignette: f32 = 0,
    midpoint: f32 = 50,
    roundness: f32 = 0,
    feather: f32 = 50,
    vignette_highlights: f32 = 0,
    vignette_style: u32 = 1,
    grain: f32 = 0,
    size: f32 = 25,
    roughness: f32 = 50,
    grain_type: u32 = 0,
    film_grain: @import("grain.zig").Film = .{},
    calibration: @import("develop_calibration.zig").Settings = .{},
    masks: ?*@import("masks.zig").Set = null,
    film: @import("film_profile.zig").Profile = .{},
    /// The camera frame already holds Noise, from the slider and the masks.
    noise_done: bool = false,
};

// libdispatch lends the calling thread its current queue's workers. Split
// into more strips than cores so busy or slower cores do not hold up a pass.
extern fn dispatch_apply_f(usize, ?*anyopaque, *const anyopaque, *const fn (*const anyopaque, usize) callconv(.c) void) void;

pub fn strips(context: anytype, length: usize, count: usize, comptime run: anytype) void {
    if (count == 1) return run(context, 0, length);
    const Job = struct {
        ctx: @TypeOf(context),
        len: usize,
        n: usize,

        fn invoke(ptr: *const anyopaque, i: usize) callconv(.c) void {
            const job: *const @This() = @ptrCast(@alignCast(ptr));
            run(job.ctx, i * job.len / job.n, (i + 1) * job.len / job.n);
        }
    };
    const job = Job{ .ctx = context, .len = length, .n = count };
    // The portable tests and comparison kernels also run on Linux, without libdispatch.
    if (comptime !@import("builtin").os.tag.isDarwin()) {
        for (0..count) |i| Job.invoke(&job, i);
        return;
    }
    dispatch_apply_f(count, null, &job, Job.invoke);
}

pub fn stripCount(width: usize, height: usize) usize {
    return @min(48, height, 1 + width * height / 32768);
}

pub fn parallel(picture: *Picture, context: anytype, comptime rows: anytype) !void {
    const Pass = struct {
        picture: *Picture,
        ctx: @TypeOf(context),

        fn run(self: @This(), first: usize, end: usize) void {
            rows(self.ctx, self.picture, first, end);
        }
    };
    const count = stripCount(picture.width, picture.height);
    strips(Pass{ .ctx = context, .picture = picture }, picture.height, count, Pass.run);
}

const restart = @import("develop_cache.zig");

pub fn apply(picture: *Picture, settings: Settings, scratch: Allocator) !void {
    try applyFrom(picture, settings, scratch, null, .calibration, .calibration);
}

pub fn applyFrom(picture: *Picture, settings: Settings, scratch: Allocator, cache: ?*restart.Cache, first: restart.Stage, save: restart.Stage) !void {
    try applyRange(picture, settings, scratch, cache, first, save, .grain);
}

pub fn applyRange(picture: *Picture, settings: Settings, scratch: Allocator, cache: ?*restart.Cache, first: restart.Stage, save: restart.Stage, last: restart.Stage) !void {
    const area = std.math.mul(usize, picture.width, picture.height) catch return error.InvalidPicture;
    if (picture.width == 0 or picture.height == 0 or picture.full_long_edge < @max(picture.width, picture.height) or
        picture.pixels.len % 3 != 0 or picture.pixels.len / 3 != area) return error.InvalidPicture;

    if (settings.masks) |set| {
        if (@backingInt(first) <= @backingInt(restart.Stage.vertical)) {
            try set.prepare(picture.width, picture.height);
            picture.local = set.frame;
        }
    }
    defer {
        picture.local = .{};
        picture.scene = null;
    }

    // The window passes release their single horizontal plane before
    // the next pass. Reuse its storage, keeping each stage's own input.
    var work = std.heap.ArenaAllocator.init(scratch);
    defer work.deinit();
    inline for (.{
        @import("develop_calibration.zig"),
        @import("develop_tone.zig"),
        @import("develop_local.zig"),
        @import("glow.zig"),
        // Judge vibrance before the Mixer mutes colours or curves tint greys.
        @import("vibrance.zig"),
        @import("mixer.zig"),
        @import("tone_curves.zig"),
        @import("grey_mix.zig"),
        @import("saturation.zig"),
        @import("colour_grading.zig"),
        @import("texture.zig"),
        @import("clarity.zig"),
        @import("dehaze.zig"),
        @import("noise.zig"),
        @import("sharpen.zig"),
        @import("vignette.zig").Lens,
        @import("geometry.zig"),
        @import("vignette.zig"),
        @import("grain.zig"),
    }, std.enums.values(restart.Stage)) |stage, key| {
        if (@backingInt(key) >= @backingInt(first) and @backingInt(key) <= @backingInt(last)) {
            if (picture.cancelled) |ask| if (ask()) return error.Cancelled;
            if (cache) |c| if (key == save and c.stage != save) try c.save(picture, key);
            picture.cache = cache;
            const reuse = @backingInt(key) >= @backingInt(restart.Stage.texture);
            try stage.apply(picture, settings, if (reuse) work.allocator() else scratch);
        }
    }
}

pub export fn sg_develop_size(width: usize, height: usize, settings: ?*const Settings, out_width: ?*usize, out_height: ?*usize) c_int {
    const edits = settings orelse return 1;
    if (out_width == null or out_height == null) return 1;
    const size = @import("geometry.zig").dimensions(width, height, edits.*) catch return 2;
    out_width.?.* = size[0];
    out_height.?.* = size[1];
    return 0;
}

pub export fn sg_develop_moved(width: usize, height: usize, settings: *const Settings, version: u32) bool {
    // A photo that can't be drawn is worth a look.
    return @import("geometry.zig").moved(width, height, settings.*, version) catch true;
}

pub export fn sg_develop_defaults(out: *Settings) void {
    out.* = .{};
}

pub export fn sg_develop(pixels: ?[*]f32, count: usize, width: usize, height: usize, full_long_edge: usize, settings: ?*const Settings) c_int {
    const data = pixels orelse return 1;
    const edits = settings orelse return 1;
    if (count > (std.math.maxInt(usize) - @intFromPtr(data)) / @sizeOf(f32)) return 2;
    var picture = Picture{ .pixels = data[0..count], .width = width, .height = height, .full_long_edge = full_long_edge };
    apply(&picture, edits.*, std.heap.page_allocator) catch |err| return if (err == error.InvalidPicture) 2 else 7;
    return 0;
}

test "default Develop preserves extended RGB and rejects truncated rows" {
    const original = [_]f32{ -0.125, 0, 1.5, 1, 0.125, -0.0 };
    var values = original;
    try std.testing.expectEqual(0, sg_develop(&values, values.len, 1, 2, 4, &.{}));
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&original), std.mem.asBytes(&values));
    try std.testing.expectEqual(2, sg_develop(&values, values.len - 1, 1, 2, 4, &.{}));
    try std.testing.expectEqual(2, sg_develop(&values, values.len, std.math.maxInt(usize), 2, std.math.maxInt(usize), &.{}));
}

test "Develop curves preserve endpoints, extended channels and ordering at extreme splits" {
    const knots = [_]@import("curve.zig").Point{ .{ .x = 0, .y = 0.25 }, .{ .x = 1, .y = 0.75 } };
    var settings = Settings{};
    settings.curves[1] = .{ .points = &knots, .count = knots.len };
    var strip = [_]f32{ 0, 1.4, -0.2, 1, 0.1, 0.6 };
    var pic = Picture{ .pixels = &strip, .width = 2, .height = 1, .full_long_edge = 2 };
    try apply(&pic, settings, std.testing.allocator);
    try std.testing.expectApproxEqAbs(@as(f32, 0.050876), strip[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.522522), strip[3], 1e-5);
    try std.testing.expectEqualSlices(f32, &.{ 1.4, -0.2 }, strip[1..3]);
    settings.curves[1].count = 1;
    try std.testing.expectError(error.InvalidCurve, apply(&pic, settings, std.testing.allocator));

    var ramp: [1025][3]f32 = undefined;
    pic = .{ .pixels = @ptrCast(&ramp), .width = ramp.len, .height = 1, .full_long_edge = ramp.len };
    for ([_][3]f32{ .{ 1, 2, 99 }, .{ 25, 50, 75 }, .{ 1, 98, 99 } }) |splits| {
        for ([_][4]f32{ .{ -100, -100, 100, 100 }, .{ 100, 100, -100, -100 } }) |regions| {
            for (&ramp, 0..) |*rgb, i| rgb.* = @splat(@as(f32, @floatFromInt(i)) / 1024);
            try apply(&pic, .{ .regions = regions, .splits = splits }, std.testing.allocator);
            for (ramp[1..], ramp[0 .. ramp.len - 1]) |next, prev| try std.testing.expect(next[0] + 1e-6 >= prev[0]);
            try std.testing.expectEqual(@as(f32, 0), ramp[0][0]);
            try std.testing.expectEqual(@as(f32, 1), ramp[ramp.len - 1][0]);
        }
    }
}

test "Develop colour changes protect neutrals and retain the source hue for B&W" {
    const original = [_]f32{ 0.6, 0.2, 0.2, 0.3, 0.3, 0.3, 0.2, 0.2, 0.6 };
    var values = original;
    var pic = Picture{ .pixels = &values, .width = 3, .height = 1, .full_long_edge = 3 };
    var settings = Settings{};
    settings.mixer[0] = .{ .hue = 50, .saturation = 0, .luminance = 0 };
    try apply(&pic, settings, std.testing.allocator);
    try std.testing.expect(values[1] > values[2]);
    try std.testing.expectEqualSlices(f32, original[3..], values[3..]);
    values = original;
    try apply(&pic, .{ .vibrance = 50 }, std.testing.allocator);
    try std.testing.expect(values[8] - values[7] > values[0] - values[1]);
    try std.testing.expectEqualSlices(f32, original[3..6], values[3..6]);
    try apply(&pic, .{ .saturation = -100 }, std.testing.allocator);
    for (pic.rows(0, 1)) |rgb| try std.testing.expect(rgb[0] == rgb[1] and rgb[0] == rgb[2]);

    const source = [_][3]f32{ .{ 0.7, 0.1, 0.1 }, @splat(0.25), .{ 0.1, 0.1, 0.7 } };
    pic.colour_guide = &source;
    @memset(&values, 0.25);
    try apply(&pic, .{ .grey_mix = .{ 50, 0, 0, 0, 0, -50, 0, 0 } }, std.testing.allocator);
    try std.testing.expect(values[0] > values[3] and values[3] == 0.25 and values[6] < values[3]);
}

test "Develop preview and export agree on uniform patches including graded monochrome" {
    var full: [512 * 256][3]f32 = undefined;
    var small = [_][3]f32{ @splat(0.04), @splat(0.8) };
    for (&full, 0..) |*pixel, i| pixel.* = small[i % 512 / 256];
    var settings = Settings{};
    settings.regions = .{ 20, -10, 10, -10 };
    settings.grading[0] = .{ .hue = 240, .saturation = 25, .luminance = 0 };
    settings.grading[2] = .{ .hue = 0, .saturation = 25, .luminance = 0 };
    try std.testing.expectEqual(0, sg_develop(@ptrCast(&full), full.len * 3, 512, 256, 512, &settings));
    try std.testing.expectEqual(0, sg_develop(@ptrCast(&small), 6, 2, 1, 512, &settings));
    try std.testing.expect(small[0][2] > small[0][0] and small[1][0] > small[1][2]);
    for (full, 0..) |pixel, i| try std.testing.expectEqual(small[i % 512 / 256], pixel);
}

// Compare each sample with the highest preceding value. A reversal
// spread over several small steps must stay inside the same tolerance.
fn expectOrderedRamp(ramp: []const [3]f32) !void {
    const local = @import("neighbourhood.zig");
    var peak: f32 = 0;
    for (ramp) |rgb| {
        const clipped = @min(@as(local.RGB, @splat(1)), @max(@as(local.RGB, @splat(0)), @as(local.RGB, rgb)));
        const y = local.luminance(clipped);
        try std.testing.expect(@sqrt(y) + 1.0 / 1024.0 >= @sqrt(peak));
        try std.testing.expect(std.math.pow(f32, y, 256.0 / 461.0) + 1.0 / 1024.0 >= std.math.pow(f32, peak, 256.0 / 461.0));
        peak = @max(peak, y);
    }
}

test "vibrance leaves curve-tinted greys and monochrome brightness alone" {
    const points = [_]@import("curve.zig").Point{ .{ .x = 0, .y = 0 }, .{ .x = 0.5, .y = 0.7 }, .{ .x = 1, .y = 1 } };
    var tint = Settings{};
    tint.curves[1] = .{ .points = &points, .count = points.len };
    for ([_]Settings{ tint, .{ .black_and_white = true }, .{ .grey_mix = @splat(20) } }, 0..) |edits, i| {
        const input: [3]f32 = if (i == 0) @splat(0.2) else .{ 0.2, 0.3, 0.9 };
        var expected = input;
        var actual = input;
        var pic = Picture{ .pixels = &expected, .width = 1, .height = 1, .full_long_edge = 1 };
        try apply(&pic, edits, std.testing.allocator);
        pic.pixels = &actual;
        var combined = edits;
        combined.vibrance = -80;
        try apply(&pic, combined, std.testing.allocator);
        try std.testing.expectEqual(expected, actual);
    }
}

test "detail and colour controls keep rising grey ramps ordered near black and white" {
    const Case = struct { channel: usize, middle: f64, edits: Settings };
    const cases = [_]Case{
        .{ .channel = 2, .middle = 0, .edits = .{ .luminance = 100 } },
        .{ .channel = 2, .middle = 1, .edits = .{ .dehaze = -100 } },
        .{ .channel = 2, .middle = 0, .edits = .{ .dehaze = -100 } },
        .{ .channel = 3, .middle = 1, .edits = .{ .vibrance = 100 } },
        .{ .channel = 0, .middle = 0.5, .edits = .{ .clarity = 100 } },
    };
    inline for (.{ 2048, 4096 }) |width| {
        var ramp: [width][3]f32 = undefined;
        var pic = Picture{ .pixels = @ptrCast(&ramp), .width = width, .height = 1, .full_long_edge = width };
        for (cases) |case| {
            for (&ramp, 0..) |*rgb, i| rgb.* = @splat(std.math.pow(f32, @as(f32, @floatFromInt(i)) / (width - 1), 461.0 / 256.0));
            const points = [_]@import("curve.zig").Point{ .{ .x = 0, .y = 0 }, .{ .x = 0.5, .y = case.middle }, .{ .x = 1, .y = 1 } };
            var settings = case.edits;
            if (case.channel != 0) settings.curves[case.channel] = .{ .points = &points, .count = points.len };
            try apply(&pic, settings, std.testing.allocator);
            try expectOrderedRamp(&ramp);
        }
    }
}

test "negative Clarity avoids a gradual reversal on a narrow ramp against white" {
    var pixels: [4096][3]f32 = @splat(@splat(0.95));
    const ramp = pixels[2040..2056];
    for (ramp, 0..) |*rgb, i| {
        const y = 0.54 + 0.004 * @as(f32, @floatFromInt(i));
        rgb.* = @splat(y * y);
    }
    var pic = Picture{ .pixels = @ptrCast(&pixels), .width = pixels.len, .height = 1, .full_long_edge = pixels.len };
    try apply(&pic, .{ .clarity = -100 }, std.testing.allocator);
    try expectOrderedRamp(ramp);
}

test "strong Clarity and Dehaze keep fine fluctuations in a smooth sky subdued" {
    var pixels: [256 * 3]f32 = undefined;
    var pic = Picture{ .pixels = &pixels, .width = 256, .height = 1, .full_long_edge = 256 };
    for ([_]Settings{ .{ .clarity = 100 }, .{ .dehaze = 100 } }) |settings| {
        for ([_]f32{ 0.5, 0.93 }) |grey| {
            for (pic.rows(0, 1), 0..) |*rgb, i| rgb.* = @splat(if (i % 2 == 0) grey - 0.004 else grey + 0.004);
            try apply(&pic, settings, std.testing.allocator);
            const step = pixels[129 * 3] - pixels[128 * 3];
            try std.testing.expect(step > 0 and step < 0.01);
        }
    }
}

comptime {
    _ = @import("mask_record.zig");
}

test "effects preserve the order of adjacent tones on ramps, steps, checks and fine texture" {
    const w = 1024;
    const h = 16;
    const data = try std.testing.allocator.alloc([3]f32, w * h);
    defer std.testing.allocator.free(data);
    var pic = Picture{ .pixels = @ptrCast(data), .width = w, .height = h, .full_long_edge = w };
    const Chart = enum { ramp, step, checks, texture, dark, bright };
    for ([_]f32{ 0, 100 }) |end| {
        const signed = 2 * end - 100;
        for ([_]Settings{
            .{},
            .{ .clarity = signed },
            .{ .texture = signed },
            .{ .dehaze = signed },
            .{ .luminance = 100, .luma_detail = end },
            .{ .luminance = 100, .luma_contrast = end },
            .{ .chroma = 100, .chroma_detail = end },
            .{ .chroma = 100, .smoothness = end },
            .{ .sharpen = 150, .radius = if (end == 0) 0.5 else 3 },
            .{ .sharpen = 150, .detail = end },
            .{ .sharpen = 150, .masking = end },
            .{ .grain = 100, .size = end },
            .{ .grain = 100, .roughness = end },
            .{ .lens_amount = signed, .lens_midpoint = end },
            .{ .vignette = signed, .midpoint = end },
            .{ .vignette = signed, .roundness = signed, .vignette_style = 2 },
            .{ .vignette = signed, .feather = end, .vignette_style = 3 },
            .{ .vignette = -100, .vignette_highlights = end },
        }) |settings| {
            for (std.enums.values(Chart)) |chart| {
                var grain: [h]f32 = undefined;
                for ([_]bool{ false, true }) |mirror| {
                    if (mirror and settings.grain == 0) break;
                    for (data, 0..) |*rgb, i| {
                        const x = if (mirror) w - 1 - i % w else i % w;
                        const y = i / w;
                        rgb.* = @splat(switch (chart) {
                            .ramp => @as(f32, @floatFromInt(x)) / (w - 1),
                            .step => if (x < w / 2) 0.16 else 0.49,
                            .checks => if ((x / 4 + y / 4) % 2 == 0) 0.16 else 0.49,
                            .texture => if (x % 2 == 0) 0.246 else 0.254,
                            .dark, .bright => switch (x) {
                                511 => 0.2916,
                                512 => 0.36,
                                else => if (chart == .dark) 0.01 else 0.95,
                            },
                        });
                    }
                    try apply(&pic, settings, std.testing.allocator);
                    // Grain changes between sites. Subtract the same pair with
                    // the chart mirrored under the identical grain field.
                    for (0..h) |y| {
                        const row = pic.rows(y, y + 1);
                        const sign: f32 = if ((chart == .checks and y / 4 % 2 == 0) or chart == .texture) -1 else 1;
                        const delta = sign * (row[512][0] - row[511][0]);
                        if (settings.grain == 0) {
                            try std.testing.expect(delta >= -1e-6);
                        } else if (!mirror) {
                            grain[y] = delta;
                        } else {
                            try std.testing.expect(grain[y] - delta >= -1e-6);
                        }
                    }
                }
            }
        }
    }
}

test "isolated detail, broad colour noise and night lights survive spatial edits" {
    const Case = struct { edits: Settings, background: f32, spot: [3]f32, radius: usize = 0, channel: usize = 0, min: f32, max: f32 };
    // Small luminance fluctuations should soften even on a clean frame.
    // Maximum Masking should leave them alone. A broad blue blotch should
    // lose at least a third of its excess, including at its centre.
    const cases = [_]Case{
        .{ .edits = .{ .luminance = 25 }, .background = 0.25, .spot = @splat(0.28), .min = 0.25, .max = 0.279 },
        .{ .edits = .{ .sharpen = 50, .masking = 100 }, .background = 0.25, .spot = @splat(0.28), .min = 0.28, .max = 0.2801 },
        .{ .edits = .{ .chroma = 25, .smoothness = 100 }, .background = 0.25, .spot = .{ 0.25, 0.25, 0.27 }, .radius = 4, .channel = 2, .min = 0.25, .max = 0.26333 },
        .{ .edits = .{ .dehaze = 100 }, .background = 0, .spot = @splat(0.25), .min = 0.1, .max = 0.25 },
    };
    var pixels: [1024][3]f32 = undefined;
    var pic = Picture{ .pixels = @ptrCast(&pixels), .width = pixels.len, .height = 1, .full_long_edge = pixels.len };
    for (cases) |case| {
        @memset(&pixels, @splat(case.background));
        @memset(pixels[512 - case.radius .. 513 + case.radius], case.spot);
        try apply(&pic, case.edits, std.testing.allocator);
        const value = pixels[512][case.channel];
        try std.testing.expect(value >= case.min and value <= case.max);
    }
}
