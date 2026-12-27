//! Synchronous, single-owner Develop previews. Zig builds the same tables
//! as the export path. The native boundary only dispatches Metal commands.
const std = @import("std");
const d = @import("develop.zig");
const rgb_source = @import("rgb_develop.zig");
const raw = @import("raw_develop.zig");
const gamut = @import("gamut.zig");
const sdr = @import("sdr_profile.zig");
const tone = @import("develop_tone.zig");
const local_tone = @import("develop_local.zig");
const curves = @import("tone_curves.zig");
const mixer = @import("mixer.zig");
const grading = @import("colour_grading.zig");
const restart = @import("develop_cache.zig");
const allocator = std.heap.page_allocator;
const Pixel = [4]u16;

const geometry = @import("geometry.zig");
const Mask = @import("vignette.zig").Mask;
const Span = @import("grain.zig").Span;
const FieldKey = @import("grain.zig").FieldKey;
const Falloff = extern struct { width: u32, height: u32, left: u32, top: u32, strength: f32, power: f32 };
const Effects = extern struct {
    width: u32,
    height: u32,
    x: Mask.Axis = .{ .offset = 0, .scale = 0, .weight = 0 },
    y: Mask.Axis = .{ .offset = 0, .scale = 0, .weight = 0 },
    protect: f32 = 0,
    style: u32 = 0,
    darken: u32 = 0,
    amplitude: [2]f32 = @splat(0),
    taper: f32 = 0,
    slope: f32 = 0,
    dye: [2]f32 = @splat(0),
    stride: u32,
    start: u32 = 0,
    left: u32 = 0,
    top: u32 = 0,
};
const Grain = extern struct { width: u32, whole: [2][2]f32, seeds: [2]u32 };
const Geometry = extern struct {
    width: u32,
    height: u32,
    cols: u32,
    rows: u32,
    turns: u32,
    source: [4]u32,
    place: [2]u32,
    step: [2]f32,
    origin: [2]f32,
    size: [2]f32,
    centre: [2]f32,
    offset: [2]f32,
    scale: [2]f32,
    rotation: [2]f32,
    across: [2]f32,
    down: [2]f32,
    distortion: f32,
    inverse_radius: f32,
    inverse: [3][3]f32,
};
fn pair(v: @Vector(2, f64)) [2]f32 {
    return .{ @floatCast(v[0]), @floatCast(v[1]) };
}

const Metal = opaque {};
pub extern fn sg_metal_available() bool;
extern fn sg_metal_prepare(usize, usize, ?*anyopaque, usize, ?[*]sdr.Linear, *[*]f32, *[*]Pixel, **Tables) ?*Metal;
extern fn sg_metal_render(*Metal, *const [11]usize, [*]const Pass, usize, *f64, ?*anyopaque) bool;
extern fn sg_metal_release(*Metal) void;
comptime {
    if (@import("builtin").os.tag != .macos) _ = @import("metal_absent.zig");
}

const Pass = extern struct {
    name: [*:0]const u8,
    features: u32,
    width: u32,
    height: u32,
    slots: [4]u32,
    guide_offset: u32 = 0,
    parameters: [64]u32 = @splat(0),
};

const region = @import("region.zig");
const Section = struct {
    guides: *const @import("guides.zig").Guides,
    source: region.Rect,
    size: [2]usize,
    floor: f32,
};

const Plan = struct {
    section: ?Section = null,

    // 0 is the shared input, 1 delivery and 2 the shared lookup tables.
    // 3 and 5 alternate, 4 saves colour, 6 holds horizontal means, 7 and
    // 8 the reduced guides, 9 the transformed frame and 10 the grain.
    sizes: [11]usize = @splat(0),
    passes: [96]Pass = undefined,
    count: usize = 0,

    // Slot 0 wraps the fixed page allocation. All guide fields are
    // immutable for the duration of the command buffer.
    fn bind(self: *Plan, field: anytype) void {
        const pass = &self.passes[self.count - 1];
        pass.guide_offset = @intCast(@intFromPtr(field.ptr) - @intFromPtr(self.section.?.guides.storage.buffer.ptr));
    }

    // Keep the pyramid packed into one temporary allocation. Offset zero
    // belongs to the first half-resolution plane.
    fn local(self: *Plan, w: usize, h: usize, s: d.Settings, meter: ?tone.Meter) !void {
        const gain = try local_tone.strengths(s, meter);
        const Level = extern struct { width: u32, height: u32, offset: u32 };
        const Pair = extern struct { fine: Level, coarse: Level, highlights: f32, shadows: f32, x: u32 = 0, y: u32 = 0, mean: f32 = 0, shadow: f32 = 0, floor: f32 = 0 };
        var levels: [10]Level = undefined;
        levels[0] = .{ .width = @intCast(w), .height = @intCast(h), .offset = 0 };
        if (self.section) |tile| {
            const g = tile.guides;
            self.add("expandGuide", 2, w, h, .{ 3, 0, 0, 0 }, Pair{
                .fine = levels[0],
                .coarse = .{ .width = @intCast(g.tone.width), .height = @intCast(g.tone.height), .offset = 0 },
                .highlights = gain.highlights,
                .shadows = gain.shadows,
                .x = @intCast(tile.source.x),
                .y = @intCast(tile.source.y),
                .mean = g.scene.mean,
                .shadow = g.scene.shadow,
                .floor = g.scene.floor,
            });
            self.bind(g.tone.values);
            return;
        }
        const step = @max(@max(w, h) / 256, 1);
        const rows = (h - 1 - @min(step / 2, h - 1)) / step + 1;
        const scene = [4]u32{ @intCast(w), @intCast(h), @intCast(step), @intCast(rows) };
        self.sizes[8] = (rows + 1) * 16;
        self.add("sceneRows", 0, rows, 1, .{ 3, 8, 0, 0 }, scene);
        self.add("sceneKey", @intFromBool(meter != null), 1, 1, .{ 8, 0, 0, 0 }, scene);
        var count: usize = 0;
        var offset: u32 = 0;
        while (true) {
            const l = levels[count];
            const c = Level{ .width = (l.width + 1) / 2, .height = (l.height + 1) / 2, .offset = offset };
            offset += c.width * c.height;
            count += 1;
            levels[count] = c;
            self.add("reduceGuide", @intFromBool(count == 1), c.width, c.height, .{ 3, 7, 0, 0 }, [2]Level{ l, c });
            if (@max(c.width, c.height) <= 24) break;
        }
        self.sizes[7] = offset * 4;
        while (count > 0) {
            count -= 1;
            const f = levels[count];
            self.add("expandGuide", @intFromBool(count == 0), f.width, f.height, .{ 3, 7, 8, 0 }, Pair{
                .fine = f,
                .coarse = levels[count + 1],
                .highlights = gain.highlights,
                .shadows = gain.shadows,
            });
        }
    }

    // The two spatial passes never read and write the same Metal
    // argument. Slot 3 is free once the pyramid is reconstructed.
    fn next(src: u32) u32 {
        return if (src == 5) 3 else 5;
    }

    fn window(self: *Plan, src: u32, w: usize, h: usize, kind: u32, radius: f32, amount: f32, detail: f32, extra: f32) void {
        const r: f64 = radius;
        const inverse = 1 / (2 * r + 1);
        const factor: f32 = @floatCast(inverse);
        const Window = extern struct {
            width: u32,
            height: u32,
            radius: u32,
            trim: f32,
            factor: f32,
            remainder: f32,
            amount: f32,
            detail: f32,
            extra: f32,
        };
        const data = Window{
            .width = @intCast(w),
            .height = @intCast(h),
            .radius = @intFromFloat(@ceil(r)),
            .trim = @floatCast(@ceil(r) - r),
            .factor = factor,
            .remainder = @floatCast(inverse - factor),
            .amount = amount,
            .detail = detail,
            .extra = extra,
        };
        const stride: usize = switch (kind) {
            0, 1 => 32,
            3 => 12,
            else => 8,
        };

        const noise: u32 = if (kind == 1 or kind == 4) 7 else 0;
        // Coarse grain follows framing. Reuse the local maps without
        // overwriting the cached spatial result or geometry.
        const dst: u32 = if (kind == 3) (if (src == 7) 8 else 7) else next(src);
        self.sizes[dst] = @max(self.sizes[dst], w * h * 12);
        if (self.section) |tile| {
            const g = tile.guides;
            const reuse = switch (kind) {
                0 => g.reuse.texture,
                1 => g.reuse.colour,
                4 => g.reuse.light,
                else => false,
            };
            if (reuse) {
                self.add("applyWindow", kind, w, h, .{ src, 0, dst, noise }, data);
                switch (kind) {
                    0 => self.bind(g.texture),
                    1 => self.bind(g.colour),
                    else => self.bind(g.light),
                }
                return;
            }
        }
        self.sizes[6] = @max(self.sizes[6], w * h * stride);
        if (kind == 3) {
            self.add("soften", 0, w, h, .{ src, 6, 0, 0 }, data);
            self.add("soften", 1, w, h, .{ 6, dst, 0, 0 }, data);
            return;
        }
        self.add("across", kind, (w + 7) / 8, h, .{ src, 6, 0, noise }, data);
        self.add("down", kind, w, (h + 7) / 8, .{ src, 6, dst, noise }, data);
    }

    const Surround = enum(u32) { soften, dehaze, enhance };

    fn surround(self: *Plan, src: u32, w: usize, h: usize, amount: f32, effect: Surround) void {
        const size = if (self.section) |tile| tile.size else [2]usize{ w, h };
        const step = @max(1, (@max(size[0], size[1]) + 128) / 256);
        const cols = (size[0] + step - 1) / step;
        const rows = (size[1] + step - 1) / step;
        const sigma: f32 = switch (effect) {
            .soften => 0.014,
            .dehaze => 0.08,
            .enhance => 0.16,
        };
        const Map = extern struct { width: u32, height: u32, step: u32, cols: u32, rows: u32, radius: u32, amount: f32, x: u32 = 0, y: u32 = 0 };
        var map = Map{
            .width = @intCast(w),
            .height = @intCast(h),
            .step = @intCast(step),
            .cols = @intCast(cols),
            .rows = @intCast(rows),
            .radius = @intCast((@max(rows, cols) * 3 + 128) / 256),
            .amount = amount,
        };
        const flag: u32 = @backingInt(effect);
        if (self.section) |tile| {
            map.x = @intCast(tile.source.x);
            map.y = @intCast(tile.source.y);
            self.add("adjustMap", flag | 4, w, h, .{ src, 0, next(src), 0 }, map);
            switch (effect) {
                .enhance => self.bind(tile.guides.enhance),
                .soften => self.bind(tile.guides.soften),
                .dehaze => self.bind(tile.guides.haze),
            }
            return;
        }
        self.sizes[7] = @max(self.sizes[7], rows * cols * 16);
        self.sizes[8] = @max(self.sizes[8], rows * cols * 16);
        self.add("measureMap", flag, cols, rows, .{ src, 7, 0, 0 }, map);
        if (effect == .dehaze) {
            self.add("erode", 0, cols, rows, .{ 7, 8, 0, 0 }, map);
            self.add("erode", 1, cols, rows, .{ 8, 7, 0, 0 }, map);
        }
        if (effect == .enhance) {
            self.add("clarityDetail", 0, cols, rows, .{ 7, 8, 0, 0 }, map);
        }
        const guide: u32 = if (effect == .enhance) 8 else 7;
        const temp: u32 = if (effect == .enhance) 7 else 8;
        map.radius = @intFromFloat(sigma * @as(f32, @floatFromInt(@max(rows, cols))));
        for (0..3) |_| {
            self.add("blurMap", 0, rows, 1, .{ guide, temp, 0, 0 }, map);
            self.add("blurMap", 1, cols, 1, .{ temp, guide, 0, 0 }, map);
        }
        self.add("adjustMap", flag, w, h, .{ src, guide, next(src), 0 }, map);
    }

    fn spatial(self: *Plan, w: usize, h: usize, edge: usize, s: d.Settings) !u32 {
        const full: f32 = @floatFromInt(edge);
        const scale = if (self.section != null) 1 else @as(f32, @floatFromInt(@max(w, h))) / full;
        var src: u32 = 4;
        if (s.texture != 0) {
            self.window(src, w, h, 0, 21 * scale, @import("texture.zig").strength(s.texture), 0, 0);
            src = next(src);
            self.sizes[src] = w * h * 12;
        }
        if (s.clarity != 0) {
            const a = s.clarity / 100;
            if (a < 0) self.surround(src, w, h, @import("clarity.zig").softening(a), .soften) else self.surround(src, w, h, a, .enhance);
            src = next(src);
            self.sizes[src] = w * h * 12;
        }
        if (s.dehaze != 0) {
            self.surround(src, w, h, s.dehaze / 100, .dehaze);
            src = next(src);
            self.sizes[src] = w * h * 12;
        }
        if (s.chroma != 0 or s.luminance != 0) {
            if (!(s.smoothness >= 0 and s.smoothness <= 100 and s.chroma >= 0 and s.chroma <= 100 and s.luminance >= 0 and s.luminance <= 100)) return error.InvalidAmount;
            const Noise = extern struct { width: u32, height: u32, scale: f32, chroma: f32, detail: f32, smoothness: f32, luma: f32, luma_detail: f32, contrast: f32, floor: f32 };
            self.sizes[7] = @max(self.sizes[7], 2 * 9 * 4);
            self.add("noiseFloor", @intFromBool(self.section != null), 32, 4, .{ src, 7, 0, 0 }, Noise{
                .width = @intCast(w),
                .height = @intCast(h),
                .scale = scale,
                .chroma = s.chroma,
                .detail = s.chroma_detail,
                .smoothness = s.smoothness,
                .luma = s.luminance,
                .luma_detail = s.luma_detail,
                .contrast = s.luma_contrast,
                .floor = if (self.section) |tile| tile.floor else 0,
            });
            if (s.chroma != 0) {
                self.window(src, w, h, 1, 0, 0, 0, 0);
                src = next(src);
            }
            if (s.luminance != 0) {
                self.window(src, w, h, 4, 0, 0, 0, 0);
                src = next(src);
            }
        }
        if (s.sharpen != 0) {
            const Parameters = @import("sharpen.zig").Parameters;
            const Sharpen = extern struct { width: u32, height: u32, parameters: Parameters };
            const data = Sharpen{ .width = @intCast(w), .height = @intCast(h), .parameters = try Parameters.init(s, scale) };
            self.sizes[next(src)] = w * h * 12;
            if (self.section) |tile| if (tile.guides.reuse.sharpen) {
                self.add("sharpenColumns", 1, w, h, .{ src, 0, next(src), 0 }, data);
                self.bind(tile.guides.sharpen);
                return next(src);
            };
            self.sizes[6] = @max(self.sizes[6], w * h * 12);
            self.add("sharpenRows", 0, w, h, .{ src, 6, 0, 0 }, data);
            self.add("sharpenColumns", 0, w, h, .{ src, 6, next(src), 0 }, data);
            src = next(src);
        }
        return src;
    }

    fn add(self: *Plan, name: [*:0]const u8, features: u32, w: usize, h: usize, slots: [4]u32, parameters: anytype) void {
        const pass = &self.passes[self.count];
        self.count += 1;
        pass.* = .{ .name = name, .features = features, .width = @intCast(w), .height = @intCast(h), .slots = slots };
        const bytes = std.mem.asBytes(&parameters);
        @memcpy(std.mem.asBytes(&pass.parameters)[0..bytes.len], bytes);
    }
};

// Quadratic spacing resolves the ProPhoto toe to less than half a code.
// Round-trip every possible camera output, including near-black samples.
const delivery_codes = blk: {
    @setEvalBranchQuota(10000);
    var table: [4097]f32 = undefined;
    table[0] = 0;
    for (1..table.len) |i| {
        const t = @as(f64, @floatFromInt(i)) / (table.len - 1);
        table[i] = @floatCast(65535 * @exp2(@log2(t) * (512.0 / 461.0)));
    }
    break :blk table;
};

const Tables = extern struct {
    delivery: tone.Table,
    destination: [3]sdr.Linear,
    camera_matrix: [3]sdr.Linear,
    neutral: sdr.Linear,
    warm_cast: f32,
    source_tone: tone.Table,
    profile_tone: tone.Table,
    contrast: tone.Table,
    ends: tone.Table,
    point: [4]curves.Table,
    bands: mixer.Wheel,
    grey: mixer.Wheel,
    grade: grading.Table,
    density: [2049]f32,
    spans: [4096][2]Span,
};

const Colour = extern struct {
    width: u32,
    exposure: f32,
    vibrance: f32,
    saturation: f32,
    tint: f32,
    hues: [3]f32,
    sat: [3]f32,
    count: u32,
    profile_saturation: f32 = 1,
    contrast: u32,
};

const Source = extern struct {
    frame: ?*const raw.Prepared = null,
    matrix: ?*const gamut.Matrix = null,
};

pub const Preview = struct {
    metal: *Metal,
    input: [*]f32 = undefined,
    output: [*]Pixel,
    tables: *Tables,
    width: usize,
    height: usize,
    edge: usize,
    frame: ?*const raw.Prepared,
    linear: bool,
    previous: ?raw.Settings = null,
    rgb_profile: ?[2]f32 = null,
    grain_key: ?FieldKey = null,
    spatial_slot: u32 = 4,
    edits: restart.Cache = .{},
    // Only for a section of the original: the part of the edited photo on
    // screen, and the part of the photo in the input.
    rect: ?region.Rect = null,
    source: region.Rect = .{ .width = 0, .height = 0 },
    capacity: usize = 0,

    fn camera(t: *Tables, frame: *const raw.Prepared, options: raw.Settings) !void {
        if (!options.valid()) return error.InvalidSettings;
        var response: @import("profile_render.zig").Response = undefined;
        const job = try raw.profileJob(frame, options, &response, &.{}, &t.camera_matrix);
        for (&t.source_tone, response) |*v, x| v.* = @floatCast(x);
        t.warm_cast = switch (job.sensor.matrix_only) {
            .soften_white => |cast| @floatCast(cast),
            else => -1,
        };
        for (0..3) |c| t.neutral[c] = @floatCast(job.transform.neutral[c]);
    }

    fn colour(self: *Preview, plan: *Plan, options: raw.Settings, s: d.Settings, dst: u32, encode: bool) !void {
        const t = self.tables;
        var flags: u32 = if (encode) 1 else 0;
        const grey = !std.mem.allEqual(f32, &s.grey_mix, 0);
        if (encode and self.linear) flags |= 1 << 27;
        var sensor: ?tone.Camera = null;
        const cached = plan.section != null;
        if (self.frame) |frame| {
            // A cached section starts after Contrast, Whites and Blacks.
            if (!cached) {
                flags |= 2;
                sensor = .{ .meter = frame.meter };
                if (frame.reduced and frame.rotation == .half) flags |= 1 << 26;
                try camera(t, frame, options);
            }
        } else if (options.custom_white) {
            const light = try rgb_source.lighting(.{ .exposure_ev = options.exposure_ev, .temperature = options.temperature, .tint = options.tint });
            if (light) |columns| {
                for (columns, 0..) |column, c| {
                    inline for (0..3) |r| t.camera_matrix[r][c] = column[r];
                }
                flags |= 1 << 29;
            }
        }
        if (self.frame == null and options.exposure_ev > 0) {
            rgb_source.buildExposure(&t.source_tone, options.exposure_ev);
        }
        if (!cached and !std.meta.eql(s.calibration, @TypeOf(s.calibration){})) {
            try s.calibration.validate();
            flags |= 4;
        }

        if (!(@abs(s.contrast) <= 100 and @abs(s.whites) <= 100 and @abs(s.blacks) <= 100 and
            @abs(s.vibrance) <= 100 and @abs(s.saturation) <= 100)) return error.InvalidAmount;
        // Exposure and Contrast share the pipeline already on screen.
        if (!cached and s.contrast != 0) tone.build(&t.contrast, sensor, s, true);
        if (!cached and (s.whites != 0 or s.blacks != 0)) {
            tone.build(&t.ends, sensor, s, false);
            flags |= 16;
        }
        for (s.mixer) |band| {
            if (band.hue != 0 or band.saturation != 0 or band.luminance != 0) {
                t.bands = try mixer.wheel(s.mixer);
                flags |= 32;
                break;
            }
        }
        const point = try curves.build(&t.point, s, allocator);
        inline for (point.tables, 0..) |table, i| {
            if (table != null) flags |= 64 << i;
        }
        if (grey) {
            var controls: [8]d.Control = undefined;
            for (&controls, s.grey_mix) |*control, amount| control.* = .{ .hue = 0, .saturation = 0, .luminance = amount };
            t.grey = try mixer.wheel(controls);
            flags |= 1024;
        } else if (options.monochrome or s.black_and_white) {
            // Hue and gamut adjustments in the camera step preserve Y.
            // Keep RGB only when another control still needs the channels.
            const needs_colour = s.contrast != 0 or flags & (4 | 16 | 32 | 64 | 128 | 256 | 512) != 0 or s.highlights != 0 or s.shadows != 0;
            flags |= if (!cached and self.frame != null and !needs_colour) @as(u32, 1 << 15) else 2048;
        }
        if (s.vibrance != 0 and !grey and !options.monochrome and !s.black_and_white) flags |= 4096;
        if (s.saturation != 0) flags |= 8192;
        for (s.grading) |zone| {
            if (zone.saturation != 0 or zone.luminance != 0) {
                t.grade = try grading.gains(s);
                flags |= 16384;
                break;
            }
        }
        var data = Colour{
            .width = @intCast(self.width),
            .exposure = @floatCast(@exp2(options.exposure_ev)),
            .count = @intCast(self.width * self.height),
            .vibrance = s.vibrance / 100,
            .contrast = @intFromBool(s.contrast != 0),
            .saturation = 1 + s.saturation / 100,
            .tint = s.calibration.shadow_tint,
            .hues = s.calibration.hue,
            .sat = s.calibration.saturation,
        };
        // Finished-picture profiles apply contrast and saturation ahead of
        // Calibration. Reuse the RAW tone table since these are exclusive.
        if (self.rgb_profile) |profile| {
            tone.build(&t.profile_tone, null, .{ .contrast = profile[0] }, true);
            data.profile_saturation = 1 + profile[1] / 100;
            flags |= 1 << 30;
        }
        var src: u32 = 0;
        if (cached) {
            data.exposure = 1;
            data.contrast = 0;
        }
        if (s.highlights != 0 or s.shadows != 0) {
            // Camera, RGB lighting and profiles, Calibration, Contrast and endpoints.
            const early = 2 | 4 | 16 | (1 << 26) | (3 << 29);
            plan.sizes[3] = self.width * self.height * 12;
            plan.add("colour", flags & early, self.width, self.height, .{ src, 3, 0, 0 }, data);
            try plan.local(self.width, self.height, s, if (self.frame) |frame| frame.meter else null);
            flags &= ~@as(u32, early);
            data.exposure = 1;
            data.contrast = 0;
            src = 3;
        }
        plan.add("colour", flags, self.width, self.height, .{ src, dst, 0, 0 }, data);
    }

    fn lens(plan: *Plan, s: d.Settings, input: u32, source: region.Rect, canvas: [2]usize, reuse: bool) u32 {
        if (s.lens_amount == 0) return input;
        const dst = Plan.next(input);
        plan.sizes[dst] = source.width * source.height * 12;
        if (!reuse) plan.add("falloff", @intFromBool(s.lens_amount < 0), source.width, source.height, .{ input, dst, 0, 0 }, Falloff{
            .width = @intCast(canvas[0]),
            .height = @intCast(canvas[1]),
            .left = @intCast(source.x),
            .top = @intCast(source.y),
            .strength = @exp2(@abs(s.lens_amount) / 50) - 1,
            .power = 1 + s.lens_midpoint / 25,
        });
        return dst;
    }

    // source is the part of the photo in the input, rect the part of the edited photo to draw.
    fn project(plan: *Plan, g: geometry.Plan, canvas: [2]usize, source: region.Rect, rect: region.Rect, input: u32) void {
        const p = g.projection;
        var transform = Geometry{
            .width = @intCast(canvas[0]),
            .height = @intCast(canvas[1]),
            .cols = @intCast(rect.width),
            .rows = @intCast(g.height),
            .turns = g.turns % 4,
            .source = .{ @intCast(source.x), @intCast(source.y), @intCast(source.width), @intCast(source.height) },
            .place = .{ @intCast(rect.x), @intCast(rect.y) },
            .step = pair(g.step),
            .origin = pair(g.origin),
            .size = pair(g.size),
            .centre = pair(p.centre),
            .offset = pair(p.offset),
            .scale = pair(p.scale),
            .rotation = .{ @floatCast(p.cosine), @floatCast(p.sine) },
            .across = pair(g.across),
            .down = pair(g.down),
            .distortion = @floatCast(g.distortion),
            .inverse_radius = @floatCast(g.inv_radius),
            .inverse = undefined,
        };
        for (&transform.inverse, p.inverse) |*row, r| {
            for (row, r) |*v, value| v.* = @floatCast(value);
        }
        plan.sizes[9] = rect.width * rect.height * 12;
        const flags: u32 = @as(u32, @intFromBool(!p.identity)) | (@as(u32, @intFromBool(g.distortion != 0)) << 1);
        plan.add("geometry", flags, rect.width, rect.height, .{ input, 9, 0, 0 }, transform);
    }

    fn finish(self: *Preview, plan: *Plan, s: d.Settings, src: u32, first: restart.Stage) !void {
        const w = self.width;
        const h = self.height;
        const g = try geometry.Plan.init(w, h, s);
        const area = g.width * g.height;
        if (area > w * h) return error.InvalidPicture;
        const moved = !geometry.unchanged(w, h, s);
        const reuse = @backingInt(first) >= @backingInt(restart.Stage.vignette);
        var input = lens(plan, s, src, .{ .width = w, .height = h }, .{ w, h }, reuse);
        if (moved) {
            plan.sizes[9] = area * 12;
            if (!reuse) {
                project(plan, g, .{ w, h }, .{ .width = w, .height = h }, .{ .width = g.width, .height = g.height }, input);
            }
            input = 9;
        }
        try self.deliver(plan, s, input, g, null, 0);
    }

    fn deliver(self: *Preview, plan: *Plan, s: d.Settings, src: u32, g: geometry.Plan, rect: ?region.Rect, start: usize) !void {
        const area = g.width * g.height;
        var input = src;
        const r = rect orelse region.Rect{ .width = g.width, .height = g.height };
        var data = Effects{
            .width = @intCast(r.width),
            .height = @intCast(r.height),
            .stride = @intCast(if (rect == null or src == 9) r.width else self.width),
            .start = @intCast(start),
            .left = @intCast(r.x),
            .top = @intCast(r.y),
        };
        var flags: u32 = @intFromBool(s.vignette != 0);
        if (s.vignette != 0) {
            const mask = try Mask.init(g.width, g.height, s);
            self.tables.density = mask.density;
            data.x = mask.x;
            data.y = mask.y;
            data.protect = mask.protect;
            data.style = @backingInt(mask.style);
            data.darken = @intFromBool(mask.darken);
        }
        if (s.grain != 0) {
            const grain = try @import("grain.zig").Plan.init(g.grain_edge, self.edge, s);
            if (grain.radius > 0) {
                if (grain.radius > 2048) return error.InvalidPicture;
                if (s.vignette != 0) {
                    plan.sizes[8] = @max(plan.sizes[8], area * 12);
                    plan.add("shade", 0, g.width, g.height, .{ input, 8, 0, 0 }, data);
                    input = 8;
                    flags = 0;
                }
                plan.window(input, g.width, g.height, 3, grain.radius, 0, 0, 0);
                plan.window(7, g.width, g.height, 3, grain.radius, 0, 0, 0);
                input = 8;
            }
            const fine, const coarse = grain.layers;
            const key = FieldKey.init(g.width, g.height, g.grain_edge, self.edge, s);
            plan.sizes[10] = area * 8;
            if (self.grain_key == null or !std.meta.eql(self.grain_key.?, key)) {
                for (0..@max(g.width, g.height)) |i| {
                    inline for (0..2) |k| self.tables.spans[i][k] = Span.init(i, grain.layers[k]);
                }
                plan.add("grainField", 0, g.width, g.height, .{ 10, 0, 0, 0 }, Grain{
                    .width = @intCast(g.width),
                    .whole = .{ fine.whole(), coarse.whole() },
                    .seeds = .{ fine.seed, coarse.seed },
                });
                self.grain_key = key;
            }
            data.amplitude = .{ fine.amplitude, coarse.amplitude };
            data.taper = grain.taper;
            data.slope = grain.slope;
            data.dye = .{ fine.dye, coarse.dye };
            flags |= 2;
        }
        if (self.linear) flags |= 1 << 27;
        plan.add("deliver", flags, r.width, r.height, .{ input, 1, if (s.grain != 0) 10 else 0, 0 }, data);
    }

    fn submit(self: *Preview, plan: *Plan, seconds: *f64, target: ?*anyopaque) !void {
        if (target != null) {
            const final = &plan.passes[plan.count - 1];
            final.features |= 1 << 28;
            // Finished-picture export encodes ProPhoto directly. Only the
            // camera pipeline and explicit destinations compress gamut.
            if (self.frame == null and !self.linear) final.features |= 1 << 31;
        }
        if (!sg_metal_render(self.metal, &plan.sizes, &plan.passes, plan.count, seconds, target)) return error.Metal;
    }

    fn render(self: *Preview, options: raw.Settings, seconds: *f64, target: ?*anyopaque) !void {
        if (!(@abs(options.exposure_ev) <= 5)) return error.InvalidAmount;
        var s = if (options.develop) |settings| settings.* else d.Settings{};
        if (options.monochrome) s.black_and_white = true;
        if (self.rect) |rect| return self.section(rect, options, s, seconds, target);
        var plan = Plan{};
        const w = self.width;
        const h = self.height;
        var camera_settings = options;
        camera_settings.develop = null;
        const noise_changed = self.frame != null and self.frame.?.noise_curve != null and
            (s.luminance != self.edits.settings.luminance or s.chroma != self.edits.settings.chroma);
        const same = !noise_changed and self.previous != null and std.meta.eql(camera_settings, self.previous.?) and
            std.meta.eql(s.calibration, self.edits.settings.calibration);
        const first = if (same) self.edits.changed(s) else restart.Stage.calibration;
        errdefer {
            self.previous = null;
            self.grain_key = null;
        }
        // With no later controls, specialise away the intermediate.
        if (colourOnly(w, h, s)) {
            self.previous = null;
            try self.colour(&plan, options, s, 1, true);
            try self.submit(&plan, seconds, target);
            return;
        }
        plan.sizes[4] = w * h * 12;
        if (@backingInt(first) < @backingInt(restart.Stage.texture)) try self.colour(&plan, options, s, 4, false);
        if (@backingInt(first) < @backingInt(restart.Stage.distortion)) self.spatial_slot = try plan.spatial(w, h, self.edge, s);
        try self.finish(&plan, s, self.spatial_slot, first);
        try self.submit(&plan, seconds, target);
        try self.edits.remember(s);
        self.edits.stage = .grain;
        self.previous = camera_settings;
    }

    // Nothing here is kept between two frames. Every stage left on works on a neighbourhood at most.
    fn section(self: *Preview, rect: region.Rect, options: raw.Settings, s: d.Settings, seconds: *f64, target: ?*anyopaque) !void {
        const frame = self.frame.?;
        const canvas = [2]usize{ frame.width, frame.height };
        if (!sg_preview_local(&s)) return error.Invalidated;
        const g = try geometry.Plan.init(canvas[0], canvas[1], s);
        if (s.edge != 0 or rect.x +| rect.width > g.width or rect.y +| rect.height > g.height) return error.InvalidPicture;
        const moved = !geometry.unchanged(canvas[0], canvas[1], s);
        var plan = Plan{};
        if (colourOnly(canvas[0], canvas[1], s)) {
            if (!std.meta.eql(self.source, rect)) try self.load(rect, rect);
            try self.colour(&plan, options, s, 1, true);
            return self.submit(&plan, seconds, target);
        }
        const need = (if (moved) rect.reach(g, canvas) else rect).expanded(canvas, region.support(s));
        // Leave room for the next steps of a slider that moves the photo.
        if (!self.source.holds(need)) try self.load(if (moved) need.expanded(canvas, 64) else need, rect);
        plan.sizes[4] = self.width * self.height * 12;
        try self.colour(&plan, options, s, 4, false);
        var input = lens(&plan, s, try plan.spatial(self.width, self.height, self.edge, s), self.source, canvas, false);
        if (moved) {
            project(&plan, g, canvas, self.source, rect, input);
            input = 9;
        }
        try self.deliver(&plan, s, input, g, rect, if (moved) 0 else (rect.y - self.source.y) * self.width + rect.x - self.source.x);
        return self.submit(&plan, seconds, target);
    }

    fn load(self: *Preview, source: region.Rect, rect: region.Rect) !void {
        const count = @max(source.width * source.height, rect.width * rect.height);
        if (count > 16_000_000) return error.OutOfMemory;
        if (count > self.capacity) {
            // Grow once, not at every step of the same drag.
            const room = count + count / 4;
            const metal = sg_metal_prepare(room * 12, @sizeOf(Tables), null, 0, null, &self.input, &self.output, &self.tables) orelse return error.Metal;
            sg_metal_release(self.metal);
            self.metal = metal;
            self.capacity = room;
            self.tables.delivery = delivery_codes;
        }
        self.source = source;
        self.width = source.width;
        self.height = source.height;
        self.edge = @max(source.width, source.height);
        const Rows = struct {
            frame: *const raw.Prepared,
            source: region.Rect,
            out: [*]f32,
            fn run(job: @This(), begin: usize, end: usize) void {
                for (begin..end) |y| {
                    for (0..job.source.width) |x| {
                        const pixel = job.frame.colour.storage[job.frame.sensorIndex(x + job.source.x, y + job.source.y)];
                        const dest = job.out[3 * (y * job.source.width + x) ..][0..3];
                        inline for (pixel, dest) |v, *c| c.* = @floatFromInt(v);
                    }
                }
            }
        };
        d.strips(Rows{ .frame = self.frame.?, .source = source, .out = self.input }, source.height, @min(8, source.height), Rows.run);
    }
};

fn colourOnly(w: usize, h: usize, s: d.Settings) bool {
    return s.texture == 0 and s.clarity == 0 and s.dehaze == 0 and s.luminance == 0 and s.chroma == 0 and
        s.sharpen == 0 and s.lens_amount == 0 and s.vignette == 0 and s.grain == 0 and geometry.unchanged(w, h, s);
}

// A section can start from the camera's samples when no control needs the
// whole photo. A scene key, pyramid, noise floor or surround must never be
// measured on a section, and grain reaches past it.
pub export fn sg_preview_local(s: *const d.Settings) bool {
    return s.highlights == 0 and s.shadows == 0 and s.clarity == 0 and s.dehaze == 0 and s.luminance == 0 and s.chroma == 0 and s.grain == 0;
}

// Metal borrows full pages from the decoder. Reduced frames contain
// floating-point averages and use the preview's colour pass instead.
pub fn nativeAvailable(frame: *const raw.Prepared) bool {
    if (comptime !@import("builtin").os.tag.isDarwin()) return false;
    return !frame.reduced and frame.colour.storage.len >= frame.width * frame.height and
        @intFromPtr(frame.colour.storage.ptr) % std.heap.pageSize() == 0 and sg_metal_available();
}

pub fn profileNative(frame: *const raw.Prepared, options: raw.Settings, output: []sdr.Linear) !void {
    return profileRect(frame, options, output, .{ .width = frame.width, .height = frame.height }, false);
}

pub fn profileSection(frame: *const raw.Prepared, options: raw.Settings, picture: *d.Picture, grid: bool) !void {
    return profileRect(frame, options, picture.rows(0, picture.height), .{
        .x = picture.origin[0],
        .y = picture.origin[1],
        .width = picture.width,
        .height = picture.height,
    }, grid);
}

// A native section and the noise-floor grid must use the exact transform
// of the exported pixels, including orientation and neutral-axis rounding.
fn profileRect(frame: *const raw.Prepared, options: raw.Settings, output: []sdr.Linear, rect: region.Rect, grid: bool) !void {
    const w = rect.width;
    const h = rect.height;
    if (frame.reduced or w == 0 or h == 0 or frame.width > std.math.maxInt(i32) / frame.height or
        frame.colour.storage.len < frame.width * frame.height or output.len != w * h) return error.InvalidPicture;
    var input: [*]f32 = undefined;
    var pixels: [*]Pixel = undefined;
    var tables: *Tables = undefined;
    const samples = frame.colour.storage[0 .. frame.width * frame.height];
    const metal = sg_metal_prepare(output.len * @sizeOf(sdr.Linear), @sizeOf(Tables), samples.ptr, std.mem.sliceAsBytes(samples).len, output.ptr, &input, &pixels, &tables) orelse return error.Metal;
    defer sg_metal_release(metal);
    try Preview.camera(tables, frame, options);
    const first: i32 = @intCast(frame.sensorIndex(0, 0));
    const dx = if (frame.width > 1) @as(i32, @intCast(frame.sensorIndex(1, 0))) - first else 0;
    const dy = if (frame.height > 1) @as(i32, @intCast(frame.sensorIndex(0, 1))) - first else 0;
    var plan = Plan{};
    var y: usize = 0;
    while (y < h) : (y += 256) {
        if (options.cancelled) |ask| if (ask()) return error.Cancelled;
        plan.count = 0;
        plan.add("nativeProfile", 0, w, @min(h - y, 256), .{ 0, 1, 0, 0 }, [6]i32{
            @intCast(frame.sensorIndex(rect.x, rect.y + y)), dx,                                          dy, @intCast(y * w),
            if (grid) @intCast(frame.width - 1) else 0,      if (grid) @intCast(frame.height - 1) else 0,
        });
        var seconds: f64 = 0;
        if (!sg_metal_render(metal, &plan.sizes, &plan.passes, plan.count, &seconds, null)) return error.Metal;
    }
}

// Share the preview's ProPhoto delivery shader with both the native
// release and export. The output may belong to an unaligned CG provider.
pub fn deliverNative(pic: *d.Picture, rect: region.Rect, output: [*]Pixel) !void {
    var input: [*]f32 = undefined;
    var pixels: [*]Pixel = undefined;
    var tables: *Tables = undefined;
    const bytes = std.mem.sliceAsBytes(pic.pixels);
    const metal = sg_metal_prepare(rect.width * @min(rect.height, 512) * 12, @sizeOf(Tables), bytes.ptr, bytes.len, null, &input, &pixels, &tables) orelse return error.Metal;
    defer sg_metal_release(metal);
    tables.delivery = delivery_codes;
    var plan = Plan{};
    const start = (rect.y - pic.origin[1]) * pic.width + rect.x - pic.origin[0];
    var row: usize = 0;
    while (row < rect.height) : (row += 512) {
        if (pic.cancelled) |ask| if (ask()) return error.Cancelled;
        const rows = @min(rect.height - row, 512);
        plan.count = 0;
        plan.add("deliver", 0, rect.width, rows, .{ 0, 1, 0, 0 }, Effects{
            .width = @intCast(rect.width),
            .height = @intCast(rows),
            .start = @intCast(start + row * pic.width),
            .stride = @intCast(pic.width),
        });
        var seconds: f64 = 0;
        if (!sg_metal_render(metal, &plan.sizes, &plan.passes, plan.count, &seconds, null)) return error.Metal;
        @memcpy(output[row * rect.width ..][0 .. rows * rect.width], pixels[0 .. rows * rect.width]);
    }
}

pub export fn sg_preview_region(frame: *const raw.Prepared, rect: region.Rect) ?*Preview {
    if (frame.reduced or frame.colour.storage.len < frame.width * frame.height or rect.width == 0 or rect.height == 0) return null;
    var input: [*]f32 = undefined;
    const p = sg_preview_prepare(1, 1, 1, null, &input) orelse return null;
    p.frame = frame;
    p.rect = rect;
    p.capacity = 1;
    p.input = input;
    return p;
}

pub fn guided(frame: *const raw.Prepared, source: region.Rect, memory: []u8) ?*Preview {
    var pixels: [*]f32 = undefined;
    const p = prepare(source.width, source.height, @max(source.width, source.height), .{}, &pixels, memory) orelse return null;
    p.frame = frame;
    return p;
}

pub fn renderGuides(p: *Preview, guides: *const @import("guides.zig").Guides, view: region.Section, floor: f32, options: raw.Settings, target: ?*anyopaque) ![*]const Pixel {
    const s = options.develop.?.*;
    var plan = Plan{ .section = .{ .guides = guides, .source = view.source, .size = view.size, .floor = floor } };
    plan.sizes[4] = p.width * p.height * 12;
    try p.colour(&plan, options, s, 4, false);
    const src = try plan.spatial(p.width, p.height, p.edge, s);
    var input = Preview.lens(&plan, s, src, view.source, view.size, false);
    const r = view.rect;
    var start: usize = 0;
    if (view.moved) {
        if (guides.taps.len != r.width * r.height or (target == null and guides.taps.len > p.width * p.height)) return error.Invalidated;
        plan.sizes[9] = guides.taps.len * 12;
        plan.add("resample", 0, r.width, r.height, .{ input, 0, 9, 0 }, [2]u32{ @intCast(p.width), @intCast(p.height) });
        plan.bind(guides.taps);
        input = 9;
    } else start = (r.y - view.source.y) * p.width + r.x - view.source.x;
    try p.deliver(&plan, s, input, view.plan, r, start);
    var seconds: f64 = 0;
    try p.submit(&plan, &seconds, target);
    return p.output;
}

pub export fn sg_preview_prepare(w: usize, h: usize, edge: usize, source: ?*const Source, input: *[*]f32) ?*Preview {
    return prepare(w, h, edge, if (source) |value| value.* else .{}, input, null);
}

fn prepare(w: usize, h: usize, edge: usize, src: Source, input: *[*]f32, memory: ?[]u8) ?*Preview {
    if (w == 0 or h == 0 or edge > std.math.maxInt(u32) or @max(w, h) > @min(edge, 4096)) return null;
    if (src.frame) |frame| {
        if (!frame.reduced or frame.width != w or frame.height != h or frame.colour.averages.len != w * h) return null;
    }
    if (src.matrix) |matrix| {
        for (matrix) |row| if (!(@abs(row[0] + row[1] + row[2] - 1) < 1e-6)) return null;
    }
    const p = allocator.create(Preview) catch return null;
    var output: [*]Pixel = undefined;
    var tables: *Tables = undefined;
    const samples: ?[*]sdr.Linear = if (memory) |bytes| @ptrCast(@alignCast(bytes.ptr)) else if (src.frame) |frame| frame.colour.averages.ptr else null;
    const shared = if (memory) |bytes| bytes.len else w * h * 12;
    const metal = sg_metal_prepare(w * h * 12, @sizeOf(Tables), samples, shared, null, input, &output, &tables) orelse {
        allocator.destroy(p);
        return null;
    };
    tables.delivery = delivery_codes;
    if (src.matrix) |matrix| {
        for (&tables.destination, matrix) |*row, line| {
            for (row, line) |*v, x| v.* = @floatCast(x);
        }
    }
    p.* = .{ .metal = metal, .output = output, .tables = tables, .width = w, .height = h, .edge = edge, .frame = src.frame, .linear = src.matrix != null };
    return p;
}

pub export fn sg_preview_render(p: *Preview, options: *const raw.Settings, seconds: *f64) ?[*]const Pixel {
    p.render(options.*, seconds, null) catch return null;
    return p.output;
}

// Decode once into the shared input with the same table as export. Alpha
// needs a separate geometry plane and stays with the RGBA export stages.
pub export fn sg_preview_decode(input: [*]f32, source: [*]const Pixel, w: usize, h: usize) bool {
    if (w == 0 or h == 0 or @max(w, h) > 4096) return false;
    const pixels = source[0 .. w * h];
    for (pixels) |pixel| if (pixel[3] != 65535) return false;
    var picture = d.Picture{ .pixels = input[0 .. w * h * 3], .width = w, .height = h, .full_long_edge = @max(w, h) };
    const job = rgb_source.Source{ .pixels = pixels, .light = null, .response = null };
    d.parallel(&picture, &job, rgb_source.Source.rows) catch return false;
    return true;
}

pub export fn sg_preview_texture(p: *Preview, settings: *const raw.Settings, target: *anyopaque) bool {
    var seconds: f64 = undefined;
    p.render(settings.*, &seconds, target) catch return false;
    return true;
}

pub export fn sg_rgb_texture(p: *Preview, settings: *const rgb_source.Settings, target: *anyopaque) bool {
    if (p.frame != null) return false;
    const profile: ?[2]f32 = if (settings.profile) |s| .{ s.contrast, s.saturation } else null;
    if (!std.meta.eql(profile, p.rgb_profile)) p.previous = null;
    p.rgb_profile = profile;
    return sg_preview_texture(p, &.{
        .exposure_ev = settings.exposure_ev,
        .temperature = settings.temperature,
        .tint = settings.tint,
        .custom_white = settings.temperature != 6500 or settings.tint != 0,
        .develop = settings.develop,
    }, target);
}

pub export fn sg_preview_release(p: ?*Preview) void {
    const preview = p orelse return;
    preview.edits.deinit();
    sg_metal_release(preview.metal);
    allocator.destroy(preview);
}

// Only a machine without Metal may skip. Anywhere else a shader or pipeline
// that does not build is a failure, and the log has the compiler's message.
fn unavailable() anyerror {
    return if (sg_metal_available()) error.Metal else error.SkipZigTest;
}

test "preview restarts keep signed shadows, local tone, transformed edges and grain registered" {
    const w = 93;
    const h = 65;
    var pixels: [*]f32 = undefined;
    const preview = sg_preview_prepare(w, h, 415, null, &pixels) orelse return unavailable();
    defer sg_preview_release(preview);
    for (0..w * h) |i| {
        const x = @as(f32, @floatFromInt(i % w)) / w;
        const y = @as(f32, @floatFromInt(i / w)) / h;
        pixels[i * 3 ..][0..3].* = .{ x * y - 0.02, x * x, 1.15 * y };
    }
    var s = d.Settings{
        .contrast = 32,
        .highlights = -45,
        .shadows = 55,
        .vibrance = 18,
        .texture = 65,
        .clarity = 27,
        .dehaze = 40,
        .chroma = 48,
        .luminance = 30,
        .sharpen = 55,
        .distortion = 14,
        .lens_amount = 30,
        .turns = 1,
        .grain = 24,
    };
    var scratch: [w * h * 3]f32 = undefined;
    for (0..10) |step| {
        switch (step) {
            0 => {},
            1 => s.grain = 43,
            2 => s.vignette = 45,
            3 => {
                s.turns = 3;
                s.crop = .{ 0.2, 0.17, 0.81, 0.78 };
                s.straighten = 5;
                s.vertical = 20;
                s.rotation = -2;
                s.scale = 112;
            },
            4 => s.clarity = -35,
            5 => s.dehaze = -25,
            6 => s.calibration.shadow_tint = 15,
            7 => {
                s.grain_type = 3;
                s.size = 60;
            },
            8 => s.grain_type = 2,
            else => s.grain_type = 0,
        }
        @memcpy(&scratch, pixels[0..scratch.len]);
        var picture = d.Picture{ .width = w, .height = h, .full_long_edge = 415, .pixels = &scratch };
        try d.apply(&picture, s, std.testing.allocator);
        var seconds: f64 = undefined;
        const out = sg_preview_render(preview, &.{ .develop = &s }, &seconds) orelse return error.Metal;
        for (picture.rows(0, picture.height), 0..) |rgb, i| {
            for (gamut.deliver(gamut.prophoto, rgb), 0..) |v, c| {
                const result = sdr.tables().decode[out[i][c]];
                try std.testing.expectApproxEqAbs(@as(f64, std.math.clamp(v, 0, 1)), result, 0.00015);
            }
        }
    }
}

// A flat patch isolates the field integral from image resampling. A
// moderate Amount keeps all channels below the sample limiter.
fn checkGrainReduction(metal: ?*Preview) !void {
    const w = 4096;
    const h = 32;
    const full = try std.testing.allocator.alloc(f32, w * h * 3);
    defer std.testing.allocator.free(full);
    const small = try std.testing.allocator.alloc(f32, full.len);
    defer std.testing.allocator.free(small);
    for (0..@import("grain.zig").texture_count) |kind| {
        var s = d.Settings{ .grain = 25, .grain_type = @intCast(kind) };
        @memset(full, 0.4);
        var pic = d.Picture{ .width = w, .height = h, .full_long_edge = w, .pixels = full };
        try d.apply(&pic, s, std.testing.allocator);
        for ([_]usize{ 2, 16 }) |factor| {
            s.edge = w / factor;
            for ([_]f64{ 0, 0.375 }) |margin| {
                s.crop = .{ margin, margin, 1 - margin, 1 - margin };
                var seconds: f64 = undefined;
                const out = if (metal) |preview| sg_preview_render(preview, &.{ .develop = &s }, &seconds) orelse return error.Metal else null;
                if (out == null) {
                    @memset(small, 0.4);
                    var export_pic = d.Picture{ .width = w, .height = h, .full_long_edge = w, .pixels = small };
                    try d.apply(&export_pic, s, std.testing.allocator);
                    try std.testing.expectEqual(s.edge, export_pic.width);
                    try std.testing.expectEqual(h / factor, export_pic.height);
                }
                for (0..h / factor) |y| {
                    const rows = pic.rows(y * factor, (y + 1) * factor);
                    for (0..s.edge) |x| {
                        var mean: [3]f64 = @splat(0);
                        for (0..factor) |j| {
                            for (rows[j * w + x * factor ..][0..factor]) |pixel| {
                                for (&mean, pixel) |*sum, v| sum.* += v;
                            }
                        }
                        const i = y * s.edge + x;
                        for (mean, 0..) |sum, c| {
                            const expected = sum / @as(f64, @floatFromInt(factor * factor));
                            const actual: f64 = if (out) |data| @as(f64, @floatFromInt(data[i][c])) / 65535 else small[i * 3 + c];
                            try std.testing.expectApproxEqAbs(expected, actual, @as(f64, if (out == null) 1e-6 else 0.00002));
                        }
                    }
                }
            }
        }
    }
}

test "small exports integrate the same grain for the whole photo and a quarter crop" {
    try checkGrainReduction(null);
}

test "Metal previews and thumbnails integrate the same grain for the whole photo and a quarter crop" {
    var pixels: [*]f32 = undefined;
    const preview = sg_preview_prepare(2048, 16, 4096, &.{ .matrix = &gamut.prophoto }, &pixels) orelse return unavailable();
    defer sg_preview_release(preview);
    @memset(pixels[0 .. 2048 * 16 * 3], 0.4);
    try checkGrainReduction(preview);
}

test "reduced RAW keeps fractional camera colours and reverses the crop across profile and exposure changes" {
    const pixels = [_][3]f32{
        @splat(0),                .{ 335, 690, 432 },       .{ 5111.5, 12456.25, 16789.75 },
        .{ 27391, 34012, 26098 }, .{ 65535, 33012, 21005 }, @splat(65535),
    };
    const w = pixels.len;
    const samples = try allocator.dupe(sdr.Linear, &pixels);
    defer allocator.free(samples);
    const frame = raw.Prepared{
        .model = .{ .a7iv = .compressed },
        .camera_profile = @import("camera_profiles.zig").a7iv,
        .colour = .{ .averages = samples },
        .width = w,
        .height = 1,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
        .reduced = true,
        .rotation = .half,
    };
    var input: [*]f32 = undefined;
    const source = Source{ .frame = &frame };
    const preview = sg_preview_prepare(w, 1, w, &source, &input) orelse return unavailable();
    defer sg_preview_release(preview);
    try std.testing.expectEqual(@intFromPtr(samples.ptr), @intFromPtr(input));
    for ([_]f64{ 0, -1.25, -1.25, 1.5, 0, 0 }, 0..) |ev, i| {
        const edits = d.Settings{ .grey_mix = @splat(if (i == 2) 25 else 0) };
        const options = raw.Settings{ .monochrome = i == 2 or i == 4, .exposure_ev = ev, .develop = &edits };
        var expected: [w]Pixel = undefined;
        try std.testing.expectEqual(0, raw.sg_raw_profile(&frame, if (options.monochrome) 2 else 1, &expected, w, 1, &options));
        var seconds: f64 = undefined;
        const actual = sg_preview_render(preview, &options, &seconds) orelse return error.Metal;
        for (expected, actual[0..w]) |reference, result| {
            for (reference, result) |a, b| try std.testing.expect(@max(a, b) - @min(a, b) <= 1);
        }
    }
}

test "live RAW sections rotate the sensor once and keep the same pixels across exposure changes" {
    var samples: [8][3]u16 = .{
        @splat(0),                .{ 335, 690, 432 },       .{ 5111, 12456, 16789 }, @splat(1256),
        .{ 27391, 34012, 26098 }, .{ 65535, 33012, 21005 }, @splat(65535),           @splat(7521),
    };
    const frame = raw.Prepared{
        .model = .{ .a7iv = .compressed },
        .camera_profile = @import("camera_profiles.zig").a7iv,
        .colour = .{ .storage = &samples },
        .width = 4,
        .height = 2,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
        .rotation = .half,
    };
    const rect = @import("region.zig").Rect{ .x = 1, .width = 2, .height = 2 };
    const section = sg_preview_region(&frame, rect) orelse return unavailable();
    defer sg_preview_release(section);
    for ([_]f64{ 0, -1.25, 1.5 }) |ev| {
        const edits = d.Settings{};
        const options = raw.Settings{ .exposure_ev = ev, .develop = &edits };
        var full: [8]Pixel = undefined;
        try std.testing.expectEqual(0, raw.sg_raw_profile(&frame, 1, &full, 4, 2, &options));
        var seconds: f64 = undefined;
        const actual = sg_preview_render(section, &options, &seconds) orelse return error.Metal;
        for (actual[0..4], [_]usize{ 1, 2, 5, 6 }) |pixel, i| {
            for (full[i], pixel) |a, b| try std.testing.expect(@max(a, b) - @min(a, b) <= 1);
        }
    }
}

test "preview maps signed and above-white primaries once into the selected linear destination" {
    const samples = [_]sdr.Linear{
        .{ -0.04, 0.04, 0.82 }, .{ 1.3, 0.8, 0 },  .{ 0.04, 0.9, 0.06 },
        .{ 0.02, 0.10, 0.91 },  .{ 1.02, 1, 0.2 }, @splat(0.33),
        @splat(1.15),
    };
    for ([_]gamut.Matrix{ gamut.srgb, gamut.display_p3, gamut.adobe_rgb, gamut.prophoto }) |matrix| {
        var pixels: [*]f32 = undefined;
        const source = Source{ .matrix = &matrix };
        const preview = sg_preview_prepare(samples.len, 1, samples.len, &source, &pixels) orelse return unavailable();
        defer sg_preview_release(preview);
        @memcpy(@as([*]sdr.Linear, @ptrCast(pixels))[0..samples.len], &samples);
        var seconds: f64 = undefined;
        const output = sg_preview_render(preview, &.{}, &seconds) orelse return error.Metal;
        for (samples, output[0..samples.len]) |rgb, pixel| {
            for (gamut.deliver(matrix, rgb), pixel[0..3]) |value, code| {
                try std.testing.expectApproxEqAbs(value, @as(f32, @floatFromInt(code)) / 65535, 0.0001);
            }
        }
    }
}

test "finished exposure keeps sky and skin hues in preview and export through zero" {
    const rgb = @import("rgb_develop.zig");
    const source = [_]Pixel{ .{ 50704, 57089, 61044, 65535 }, .{ 46544, 32956, 26059, 65535 } };
    var input: [*]f32 = undefined;
    const preview = sg_preview_prepare(2, 1, 2, null, &input) orelse return unavailable();
    defer sg_preview_release(preview);
    const linear = &sdr.tables().decode;
    for (source, 0..) |pixel, i| {
        for (pixel[0..3], 0..) |v, j| input[i * 3 + j] = @floatCast(linear[v]);
    }
    var previous: [2]Pixel = @splat(@splat(0));
    for ([_]f64{ -0.01, -0.000001, 0, 0.000001, 0.01, 0.68, 1, 2 }) |ev| {
        var expected: [2]Pixel = undefined;
        try std.testing.expectEqual(0, rgb.sg_rgb_look(&source, 2, 1, 2, &.{ .exposure_ev = ev }, &expected, 2, 1));
        var seconds: f64 = undefined;
        const output = sg_preview_render(preview, &.{ .exposure_ev = ev }, &seconds) orelse return error.Metal;
        for (source, expected, output[0..2], previous) |original, pixel, actual, last| {
            for (original[0..3], pixel[0..3], actual[0..3], last[0..3]) |start, a, b, prior| {
                try std.testing.expect(a >= prior and @max(a, b) - @min(a, b) <= 2);
                if (@abs(ev) <= 0.000001) try std.testing.expect(@max(a, start) - @min(a, start) <= 1);
            }
            const position = (linear[original[1]] - linear[original[0]]) / (linear[original[2]] - linear[original[0]]);
            const result = (linear[pixel[1]] - linear[pixel[0]]) / (linear[pixel[2]] - linear[pixel[0]]);
            try std.testing.expectApproxEqAbs(position, result, 0.003);
        }
        previous = expected;
    }
}

test "finished Whites follow the bright end of the grey wedge before and after exposure" {
    const rgb = @import("rgb_develop.zig");
    const code = sdr.proPhoto(0.9);
    const pixel = [_]Pixel{.{ code, code, code, 65535 }};
    const linear = &sdr.tables().decode;
    var input: [*]f32 = undefined;
    const preview = sg_preview_prepare(1, 1, 1, null, &input) orelse return unavailable();
    defer sg_preview_release(preview);
    @memset(input[0..3], @as(f32, @floatCast(linear[code])));
    // Classic 16.1, 90% linear patch, measured before delivery.
    for ([_]f32{ -30, 30, -30 }, [_]f64{ 0, 0, 0.68 }, [_]f64{ 0.866, 0.949, 0.951 }) |whites, ev, target| {
        const edits = d.Settings{ .whites = whites };
        var exported: [1]Pixel = undefined;
        try std.testing.expectEqual(0, rgb.sg_rgb_look(&pixel, 1, 1, 1, &.{ .exposure_ev = ev, .develop = &edits }, &exported, 1, 1));
        try std.testing.expectApproxEqAbs(target, linear[exported[0][0]], 0.003);
        var seconds: f64 = undefined;
        const view = sg_preview_render(preview, &.{ .exposure_ev = ev, .develop = &edits }, &seconds) orelse return error.Metal;
        for (view[0][0..3]) |v| try std.testing.expectApproxEqAbs(linear[exported[0][0]], linear[v], 0.00015);
    }
}

test "changing noise reduction on a noisy RAW refreshes the camera response before spatial edits" {
    const w = 32;
    const samples = try allocator.alloc(sdr.Linear, w * w);
    defer allocator.free(samples);
    var curve = @import("raw_preview.zig").Curve{};
    for (samples, 0..) |*pixel, i| {
        const green: f32 = @floatFromInt(800 + i);
        pixel.* = .{ green / 2, green, green * 0.625 };
        curve.add(pixel.*, .{ 120000, 140000, 180000, 40000, 50000, 60000 });
    }
    const frame = raw.Prepared{
        .model = .{ .a7iv = .compressed },
        .camera_profile = @import("camera_profiles.zig").a7iv,
        .colour = .{ .averages = samples },
        .width = w,
        .height = w,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
        .reduced = true,
        .noise_curve = &curve,
    };
    var input: [*]f32 = undefined;
    const source = Source{ .frame = &frame };
    const cached = sg_preview_prepare(w, w, 2048, &source, &input) orelse return unavailable();
    defer sg_preview_release(cached);
    var seconds: f64 = undefined;
    // Develop uses the CPU path. Compare before any spatial edits.
    var cpu: [w * w]Pixel = undefined;
    try std.testing.expectEqual(0, raw.sg_raw_profile(&frame, 1, &cpu, w, w, &.{}));
    const gpu = sg_preview_render(cached, &.{}, &seconds) orelse return error.Metal;
    for (cpu, gpu[0..cpu.len]) |reference, result| {
        for (reference, result) |a, b| try std.testing.expect(@max(a, b) - @min(a, b) <= 1);
    }
    var edits = d.Settings{ .sharpen = 40 };
    const options = raw.Settings{ .develop = &edits };
    _ = sg_preview_render(cached, &options, &seconds) orelse return error.Metal;
    for ([_][2]f32{ .{ 50, 0 }, .{ 50, 75 }, .{ 100, 100 }, .{ 0, 75 }, .{ 0, 0 } }) |amounts| {
        edits.luminance = amounts[0];
        edits.chroma = amounts[1];
        const fresh = sg_preview_prepare(w, w, 2048, &source, &input) orelse return error.Metal;
        defer sg_preview_release(fresh);
        const expected = sg_preview_render(fresh, &options, &seconds) orelse return error.Metal;
        const actual = sg_preview_render(cached, &options, &seconds) orelse return error.Metal;
        try std.testing.expectEqualSlices(Pixel, expected[0..samples.len], actual[0..samples.len]);
    }
}

test "native profile keeps sensor order through the final short tile and stops before writing a cancelled tile" {
    if (!sg_metal_available()) return error.SkipZigTest;
    const w = 7;
    const h = 259;
    const samples = try allocator.alloc([3]u16, w * h + 5);
    defer allocator.free(samples);
    for (samples, 0..) |*rgb, i| rgb.* = .{ @truncate(i * 181), @truncate(i * 373), @truncate(i * 233) };
    samples[0] = .{ 1, 1, 0 };
    var frame = raw.Prepared{
        .model = .{ .a7iv = .compressed },
        .camera_profile = @import("camera_profiles.zig").a7iv,
        .colour = .{ .storage = samples },
        .width = w,
        .height = h,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
    };
    const output = try allocator.alloc(sdr.Linear, w * h);
    defer allocator.free(output);
    var expected: [w * h]sdr.Linear = undefined;
    const options = raw.Settings{ .exposure_ev = 0.75 };
    for (std.enums.values(@TypeOf(frame.rotation))) |rotation| {
        frame.rotation = rotation;
        try std.testing.expectEqual(0, raw.sg_raw_profile_linear(&frame, 1, &expected, expected.len * 3, &options));
        try profileNative(&frame, options, output);
        for (expected, output) |a, b| {
            for (a, b) |x, y| try std.testing.expectApproxEqAbs(x, y, 0.00002);
        }
    }
    const Stop = struct {
        var polls: usize = 0;
        fn ask() callconv(.c) bool {
            polls += 1;
            return polls == 2;
        }
    };
    @memset(output, @splat(-100));
    try std.testing.expectError(error.Cancelled, profileNative(&frame, .{ .cancelled = Stop.ask }, output));
    try std.testing.expect(output[0][0] != -100);
    try std.testing.expectEqual(-100, output[output.len - 1][0]);
}
