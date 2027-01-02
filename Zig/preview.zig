//! Synchronous, single-owner Develop previews. Zig builds the same tables
//! as the export path. The native boundary only dispatches Metal commands.
const std = @import("std");
const rebuilt = @import("rebuilt_area.zig");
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
const allocator = @import("pages.zig").heap;
const Camera = @import("sample.zig").Camera;
const Scale = @import("sample.zig").Scale;
const wrap = @import("sample.zig").wrap;
const Pixel = [4]u16;

const geometry = @import("geometry.zig");
const Mask = @import("vignette.zig").Mask;
const Span = @import("grain.zig").Span;
const FieldKey = @import("grain.zig").FieldKey;
const Falloff = extern struct { width: u32, height: u32, left: u32, top: u32, strength: f32, power: f32 };
const film_grain = @import("grain.zig");
const Effects = extern struct {
    width: u32,
    height: u32,
    x: Mask.Axis = .{ .offset = 0, .scale = 0, .weight = 0 },
    y: Mask.Axis = .{ .offset = 0, .scale = 0, .weight = 0 },
    protect: f32 = 0,
    style: u32 = 0,
    darken: u32 = 0,
    amplitude: [2][2]f32 = @splat(@splat(0)),
    taper: [2]f32 = @splat(0),
    slope: [2]f32 = @splat(0),
    dye: [2][2]f32 = @splat(@splat(0)),
    stride: u32,
    start: u32 = 0,
    left: u32 = 0,
    top: u32 = 0,
    pitch: u32 = 0,
};
const Grain = extern struct { width: u32, left: u32, top: u32, start: u32, spans: u32, whole: [2][2]f32, seeds: [2]u32 };
const Geometry = extern struct {
    width: u32,
    height: u32,
    cols: u32,
    rows: u32,
    source: [4]u32,
    place: [2]u32,
    step: [2]f32,
    size: [2]f32,
    distortion: f32,
    inverse_radius: f32,
    inverse: [3][3]f32,
};
fn pair(v: @Vector(2, f64)) [2]f32 {
    return .{ @floatCast(v[0]), @floatCast(v[1]) };
}

const Metal = opaque {};
pub extern fn sg_metal_available() bool;
pub const CameraBuffer = opaque {
    pub fn release(self: *CameraBuffer) void {
        if (comptime @import("builtin").os.tag == .macos) sg_metal_release(@ptrCast(self));
    }
};
extern fn sg_metal_camera(*Metal, bool) *CameraBuffer;
extern fn sg_metal_prepare(usize, usize, ?*anyopaque, usize, ?[*]sdr.Linear, *[*]f32, *[*]Pixel, **Tables, ?*CameraBuffer) ?*Metal;
extern fn sg_metal_render(*Metal, *const [23]usize, [*]const Pass, usize, [*]const u8, usize, [*]const *anyopaque, usize, *f64, ?*anyopaque, ?*const Film, usize) bool;
extern fn sg_metal_lend(*Metal, *const Metal) void;
extern fn sg_metal_pair(*Metal, *const CameraBuffer) void;
extern fn sg_metal_release(*Metal) void;
comptime {
    if (@import("builtin").os.tag != .macos) _ = @import("metal_absent.zig");
}

const Region = @import("brush.zig").Region;
const Pass = extern struct {
    name: [*:0]const u8,
    features: u32,
    width: u32,
    height: u32,
    slots: [4]u32,
    second_offset: u32 = 0,
    table_offset: u32 = 0,
    parameters: [64]u32 = @splat(0),
    origin: [2]u32 = .{ 0, 0 },
    extent: [2]u32,

    fn plainSide(self: *Pass) void {
        self.features |= 1 << 22;
        if (self.features & 2048 != 0) self.slots[1] = 19;
    }

    fn noiseGrid(self: *Pass) void {
        self.features |= 1 << 20;
        self.extent = .{ 64, 64 };
    }

    fn limit(self: *Pass, r: Region, dx: u32, dy: u32) void {
        self.origin = .{ r.x / dx, r.y / dy };
        self.extent[0] = @min(self.width, (r.right + dx - 1) / dx) - self.origin[0];
        self.extent[1] = @min(self.height, (r.bottom + dy - 1) / dy) - self.origin[1];
    }
};

const GlowShape = extern struct { width: u32, height: u32, step: u32, cols: u32, rows: u32 };
const Diffusion = extern struct { tint: [3]f32, amount: f32, lo: f32, width: f32, wide: f32 };
// A section reads the fields of the whole photo at another scale.
const GlowMix = extern struct { shape: GlowShape, pitch: [2]f32, origin: [2]u32 = .{ 0, 0 }, radial: f32, count: u32, added: u32 = 0, diffuse: [5]Diffusion };

const glow = @import("glow.zig");
const region = @import("region.zig");
const Section = struct {
    guides: *const @import("guides.zig").Guides,
    source: region.Rect,
    size: [2]usize,
    floor: f32,
};

const Film = @import("film.zig").Table;
const Plan = struct {
    film: ?*const Film = null,
    section: ?Section = null,
    detail_floor: ?f32 = null,
    // A native scene has one linear plane (slot 1). Slider previews
    // keep the colour result separate for the next edit.
    native: bool = false,
    banded: bool = false,
    plain: bool = false,

    masks: @import("mask_preview.zig").Commands = .{},
    // 0 is the shared input, 1 delivery and 2 the shared lookup tables.
    // 3 and 5 alternate, 4 saves colour, 6 holds horizontal means, 7 and
    // 8 the reduced guides, 9 the transformed frame and 10 the grain.
    // 11 is the light lent by the whole photo to a section.
    // 12..14 hold the measured surrounds across export submissions,
    // 15 the tone pyramid and 16 the unmasked scene key.
    // 17 retains scattered light, 18 the measured noise windows.
    // 19 holds one channel of Monochrome until the print is ready.
    // Banded exports retain its own pyramid, scene key and Glow in 20..22.
    sizes: [23]usize = @splat(0),
    overwrites_source: bool = false,
    // Five distinct glows can each add 24 passes.
    passes: [224]Pass = undefined,
    count: usize = 0,

    // Slot 6 can still hold the horizontal Texture means of slot 4.
    // The radius is fixed by the preview size. Amount only enters down.
    texture_rows: bool = false,
    dirty: ?Region = null,
    reuse: ?*Region = null,

    // Slot 0 wraps the fixed page allocation. All guide fields are
    // immutable for the duration of the command buffer.
    fn bind(self: *Plan, field: anytype) void {
        const pass = &self.passes[self.count - 1];
        pass.second_offset = @intCast(@intFromPtr(field.ptr) - @intFromPtr(self.section.?.guides.storage.buffer.ptr));
    }

    fn limit(self: *Plan) void {
        if (self.dirty) |r| self.passes[self.count - 1].limit(r, 1, 1);
    }

    // The brush session holds the source, sliders, mask stack and edge
    // fixed. Only coverage can change. Do not clip passes whose input
    // changes a global reduction or a running sum on a shared guide.
    fn brush(self: *Plan, s: d.Settings, first: restart.Stage, r: Region) void {
        const a = self.masks.active;
        if (r.right == 0 or film_grain.softens(s)) return;
        // The two sides reuse the same pyramid storage between strokes.
        if (s.film.partialPrint()) return;
        // Lens falloff can overwrite the input needed by a later stroke.
        if (s.lens_amount != 0 and (a.sharpness != 0 or s.sharpen != 0)) return;
        const pyramid = s.highlights != 0 or s.shadows != 0 or a.highlights != 0 or a.shadows != 0;
        const clarity = s.clarity != 0 or a.clarity != 0;
        const haze = s.dehaze != 0 or a.dehaze != 0;
        const noise = s.luminance != 0 or a.noise != 0 or s.chroma != 0;
        const floor = noise or s.sharpen != 0 or a.sharpness != 0;
        // These all reuse slots 7 and 8. Two signs of Clarity do too.
        if (@as(u32, @intFromBool(pyramid)) + @intFromBool(clarity) + @intFromBool(haze) + @intFromBool(noise) > 1) return;
        const stage = @backingInt(first);
        // Glow spreads a change in the stroke over the whole photo.
        if (s.glow.on() and stage < @backingInt(restart.Stage.texture)) return;
        if (pyramid and @import("masks.zig").changes(s.masks)[@backingInt(restart.Stage.contrast)] != 0) return;
        if (clarity) {
            const signs = if (a.clarity != 0) self.masks.list.items[0].clarity_signs else 0;
            if (stage < @backingInt(restart.Stage.clarity) or
                ((s.clarity < 0 or signs & 1 != 0) and (s.clarity > 0 or signs & 2 != 0))) return;
        }
        if (haze and stage < @backingInt(restart.Stage.dehaze)) return;
        if (floor and (s.chroma != 0 or s.texture != 0)) return;
        if (noise and stage < @backingInt(restart.Stage.luminance)) return;
        self.dirty = r;
    }

    fn light(self: *const Plan) u32 {
        return if (self.banded) 4 else if (self.native) 1 else 3;
    }

    fn sceneStep(w: usize, h: usize) usize {
        return @max(@max(w, h) / 256, 1);
    }

    fn sceneCount(length: usize, step: usize) usize {
        return (length - 1 - @min(step / 2, length - 1)) / step + 1;
    }

    // Keep the pyramid packed into one temporary allocation. Offset zero
    // belongs to the first half-resolution plane.
    fn sceneSlot(self: *const Plan) u32 {
        return if (!self.banded) 8 else if (self.plain) 21 else 16;
    }

    fn glowSlot(self: *const Plan) u32 {
        return if (!self.banded) 8 else if (self.plain) 22 else 17;
    }

    fn scene(self: *Plan, w: usize, h: usize, meter: ?tone.Meter, compact: bool) void {
        const step = if (compact) 1 else sceneStep(w, h);
        const rows = sceneCount(h, step);
        const samples = [4]u32{ @intCast(w), @intCast(h), @intCast(step), @intCast(rows) };
        const slot = self.sceneSlot();
        self.sizes[slot] = @max(self.sizes[slot], (rows + 1) * 16);
        self.add("sceneRows", 0, rows, 1, .{ if (compact) 7 else self.light(), slot, 0, 0 }, samples);
        const Reading = extern struct { rows: u32, reach: f32 };
        self.add("sceneKey", @intFromBool(meter != null), 1, 1, .{ slot, 0, 0, 0 }, Reading{
            .rows = @intCast(rows),
            .reach = if (meter) |m| local_tone.shadowReach(m) else 0,
        });
    }

    fn local(self: *Plan, w: usize, h: usize, s: d.Settings, meter: ?tone.Meter, strip: ?Strip) !void {
        const gain = try local_tone.strengths(s, meter);
        const Level = extern struct { width: u32, height: u32, offset: u32 };
        const Pair = extern struct {
            fine: Level,
            coarse: Level,
            highlights: f32,
            shadows: f32,
            x: u32 = 0,
            y: u32 = 0,
            key: local_tone.Scene = std.mem.zeroes(local_tone.Scene),
            factors: local_tone.Factors = .{},
        };
        var levels: [24]Level = undefined;
        levels[0] = .{ .width = @intCast(w), .height = @intCast(h), .offset = 0 };
        if (self.section) |tile| {
            const g = tile.guides;
            self.add("expandGuide", 2, w, h, .{ 3, 0, 0, 0 }, Pair{
                .fine = levels[0],
                .coarse = .{ .width = @intCast(g.tone.width), .height = @intCast(g.tone.height), .offset = 0 },
                .highlights = gain.highlights,
                .shadows = gain.shadows,
                .factors = local_tone.factors(meter),
                .x = @intCast(tile.source.x),
                .y = @intCast(tile.source.y),
                .key = g.scene,
            });
            self.bind(g.tone.values);
            return;
        }
        const pyramid: u32 = if (strip == null) 7 else if (self.plain) 20 else 15;
        if (strip) |band| {
            const cols = (band.size[0] + 1) / 2;
            const rows = (band.size[1] + 1) / 2;
            const coarse = Level{ .width = @intCast(cols), .height = @intCast(rows), .offset = 0 };
            if (band.measure == null) {
                self.add("expandGuide", 1, w, h, .{ self.light(), pyramid, self.sceneSlot(), 0 }, Pair{
                    .fine = levels[0],
                    .coarse = coarse,
                    .highlights = gain.highlights,
                    .shadows = gain.shadows,
                    .factors = local_tone.factors(meter),
                    .x = @intCast(band.source.x),
                    .y = @intCast(band.source.y),
                });
                return;
            }
            // Each strip covers complete pairs of rows except at the bottom.
            var base = coarse;
            base.offset = @intCast((band.source.y / 2) * cols);
            self.add("reduceGuide", 1, cols, (h + 1) / 2, .{ self.light(), pyramid, 0, 0 }, [2]Level{ levels[0], base });
            levels[0].height = @intCast(band.size[1]);
        }
        const complete = if (strip) |band| band.source.y + h == band.size[1] else true;
        var count: usize = 0;
        var offset: u32 = 0;
        while (true) {
            const l = levels[count];
            const c = Level{ .width = (l.width + 1) / 2, .height = (l.height + 1) / 2, .offset = offset };
            offset += c.width * c.height;
            count += 1;
            levels[count] = c;
            if (complete and self.dirty == null and (strip == null or count > 1)) self.add("reduceGuide", @intFromBool(count == 1), c.width, c.height, .{ self.light(), pyramid, 0, 0 }, [2]Level{ l, c });
            if (@max(c.width, c.height) <= 24) break;
        }
        self.sizes[pyramid] = @max(self.sizes[pyramid], offset * 4);
        if (!complete) return;
        while (count > 0) {
            count -= 1;
            // A warm stroke reuses the pyramid. Only the final level
            // reads the local amounts and writes to the picture.
            if (self.dirty != null and count != 0 or strip != null and count == 0) continue;
            const f = levels[count];
            self.add("expandGuide", @intFromBool(count == 0), f.width, f.height, .{ self.light(), pyramid, self.sceneSlot(), 0 }, Pair{
                .fine = f,
                .coarse = levels[count + 1],
                .highlights = gain.highlights,
                .shadows = gain.shadows,
                .factors = local_tone.factors(meter),
            });
        }
    }

    // The early pass leaves linear light in slot 3. Scratch slots 6–8
    // are free until spatial edits start. Slot 8 ends up holding the light
    // to add. Retain the source and one
    // pyramid, a sum of added light and a field for each diffusion.
    fn scatter(self: *Plan, width: usize, height: usize, entries: []const glow.Glow, camera: bool) GlowMix {
        const w, const h, const step, const scale = glow.dimensions(width, height);
        const area = w * h;
        const shape = GlowShape{ .width = @intCast(width), .height = @intCast(height), .step = @intCast(step), .cols = @intCast(w), .rows = @intCast(h) };
        const Level = extern struct { width: u32, height: u32, offset: u32 };
        const MaskData = extern struct { shape: GlowShape, band: glow.Glow.Band };
        const Expand = extern struct { level: Level, weight: f32, base: u32, last: u32 };
        const Trail = extern struct { width: u32, height: u32, field: u32, lines: u32, stride: u32, slope: f32, decay: f32 };
        const Layer = extern struct { width: u32, field: u32, target: u32, tint: [3]f32, crossing: f32 };
        var mix = GlowMix{ .shape = shape, .pitch = @splat(@floatFromInt(step)), .radial = glow.radialShare(entries, camera), .count = 0, .diffuse = undefined };
        self.sizes[6] = @max(self.sizes[6], area * 12);
        if (!self.banded) self.add("glowSource", 0, w, h, .{ 3, 6, 0, 0 }, shape);
        const fields = self.glowSlot();
        var levels: [16]Level = undefined;
        var length: u32 = 0;
        var cols = w;
        var rows = h;
        for (&levels) |*level| {
            level.* = .{ .width = @intCast(cols), .height = @intCast(rows), .offset = length };
            length += @intCast(cols * rows);
            cols = (cols + 1) / 2;
            rows = (rows + 1) / 2;
        }
        self.sizes[7] = @max(self.sizes[7], length * 24);
        var built: usize = 0;
        var added = false;
        for (entries, 0..) |g, i| {
            const band = g.band(camera);
            if (i == 0 or !g.sameSource(entries[i - 1])) {
                built = 0;
                self.add("glowGate", @backingInt(g.source()), w, h, .{ 6, 7, 0, 0 }, MaskData{
                    .shape = shape,
                    .band = band,
                });
            }
            const weights, const depth = g.weights(scale);
            while (built < depth) : (built += 1) {
                self.add("glowReduce", 0, levels[built + 1].width, levels[built + 1].height, .{ 7, 0, 0, 0 }, levels[built]);
            }
            for (0..depth + 1) |k| {
                const j = depth - k;
                const level = levels[j];
                self.add("glowExpand", 0, level.width, level.height, .{ 7, 0, 0, 0 }, Expand{
                    .level = level,
                    .weight = weights[j],
                    .base = length,
                    .last = @intFromBool(k == 0),
                });
            }
            if (g.directional()) {
                const path = g.path(w, h, scale);
                const trail = Trail{ .width = @intCast(w), .height = @intCast(h), .field = length, .lines = length * 2, .stride = @intCast(path.lines), .slope = path.slope, .decay = path.decay };
                const flags = @as(u32, @intFromBool(path.vertical)) | (if (g.style == .streak) @as(u32, 2) else if (path.backwards) @as(u32, 4) else 0);
                self.sizes[7] = @max(self.sizes[7], (trail.lines + path.width * path.lines) * 12);
                self.add("glowTrail", flags, path.lines, 1, .{ 7, 0, 0, 0 }, trail);
                self.add("glowRestore", flags & 1, w, h, .{ 7, 0, 0, 0 }, trail);
            }
            const diffuse = g.style == .diffusion;
            const amount = 0.01 * g.amount;
            const layer = Layer{
                .width = @intCast(w),
                .field = length,
                .target = @intCast(mix.count * area),
                .crossing = g.crossing(entries),
                .tint = if (diffuse) @splat(1) else g.tint() * @as(@Vector(3, f32), @splat(amount)),
            };
            self.add("glowAccumulate", @intFromBool(added), w, h, .{ 7, fields, 6, 0 }, layer);
            if (diffuse) {
                mix.diffuse[mix.count] = .{ .tint = g.tint(), .amount = amount * (1.07 - 0.07 * amount), .lo = band.lo, .width = band.width, .wide = band.wide };
                mix.count += 1;
            } else added = true;
        }
        self.sizes[fields] = @max(self.sizes[fields], (@as(usize, mix.count) + @intFromBool(added)) * area * 12);
        mix.added = @intFromBool(added);
        return mix;
    }

    fn glowFinish(self: *Plan, width: usize, height: usize, mix: GlowMix, fields: u32) void {
        var data = mix;
        data.shape.width = @intCast(width);
        data.shape.height = @intCast(height);
        self.add("glowFinish", mix.added, width, height, .{ self.light(), fields, 0, 0 }, data);
    }

    // The two spatial passes never read and write the same Metal
    // argument. Slot 3 is free once the pyramid is reconstructed.
    fn next(src: u32) u32 {
        if (src == 1) return src;
        return if (src == 5) 3 else 5;
    }

    const encode_window: u32 = 16;

    fn window(self: *Plan, src: u32, w: usize, h: usize, mode: u32, radius: f32, amount: f32, detail: f32, extra: f32) void {
        const kind = mode & ~encode_window;
        const output = mode & encode_window != 0;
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
        // Native Texture owns the working plane. Read each horizontal
        // window once, including the next band's top overlap before
        // changing any of its input. Vertical sums restart every 8 rows.
        if (kind == 0 and src == 1) {
            const rows: usize = 256;
            const band = (rows - 2 * @import("texture.zig").radius) / 8 * 8;
            // The tone pyramid is finished. Clarity can reuse this plane next.
            self.sizes[7] = @max(self.sizes[7], rows * w * 32);
            var first: usize = 0;
            var y: usize = 0;
            while (y < h) : (y += band) {
                const end = @min(y + band, h);
                const stop = @min(end + data.radius, h);
                if (stop > first) {
                    self.add("across", 8, (w + 7) / 8, stop - first, .{ src, 7, 0, 0 }, data);
                    self.passes[self.count - 1].origin[1] = @intCast(first);
                }
                self.add("down", 8, w, (end - y + 7) / 8, .{ src, 7, 0, 0 }, data);
                self.passes[self.count - 1].origin[1] = @intCast(y / 8);
                first = stop;
            }
            return;
        }
        const stride: usize = switch (kind) {
            0, 1 => 32,
            3 => 12,
            else => 8,
        };

        const noise: u32 = if (kind == 1 or kind == 4) noise_windows else 0;
        // Coarse grain follows framing. Reuse the local maps without
        // overwriting the cached spatial result or geometry.
        const dst: u32 = if (output) 1 else if (kind == 3) (if (src == 7) 8 else 7) else next(src);
        if (!output) self.sizes[dst] = @max(self.sizes[dst], w * h * 12);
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
        const reuse_rows = self.texture_rows and kind == 0 and self.dirty == null;
        self.texture_rows = false;
        if (kind == 3) {
            self.add("soften", 0, w, h, .{ src, 6, 0, 0 }, data);
            self.add("soften", 1, w, h, .{ 6, dst, 0, 0 }, data);
            return;
        }
        if (!reuse_rows) self.add("across", kind, (w + 7) / 8, h, .{ src, 6, 0, noise }, data);
        self.add("down", mode, w, (h + 7) / 8, .{ src, 6, dst, noise }, data);
        if (self.dirty) |rgn| {
            // Running sums restart every eight pixels. Include the rest
            // of the block and regenerate the vertical taps in slot 6.
            // noiseFloor bounds the luma radius by 1.75 + 65 * .04 + 1.
            const reach = (if (kind == 4) @as(u32, 6) else data.radius) + 7;
            self.dirty = rgn.grow(reach);
            self.passes[self.count - 2].limit(self.dirty.?.grow(reach), 8, 1);
            self.passes[self.count - 1].limit(self.dirty.?, 1, 8);
        }
    }

    const Surround = enum(u32) { soften, dehaze, enhance };

    const Strip = struct {
        size: [2]usize,
        source: region.Rect,
        measure: ?region.Rect = null,
    };
    fn surround(self: *Plan, src: u32, w: usize, h: usize, amount: f32, effect: Surround, strip: ?Strip) void {
        const size = if (strip) |b| b.size else if (self.section) |tile| tile.size else [2]usize{ w, h };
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
        const guide: u32 = if (strip != null) 12 + flag else if (effect == .enhance) 8 else 7;
        const temp: u32 = if (guide == 8) 7 else 8;
        const raw_map: u32 = if (effect == .enhance) temp else guide;
        self.sizes[guide] = @max(self.sizes[guide], rows * cols * 16);
        self.sizes[temp] = @max(self.sizes[temp], rows * cols * 16);
        if (strip) |band| {
            if (band.measure) |r| {
                map.width = @intCast(size[0]);
                map.height = @intCast(size[1]);
                map.x = @intCast(band.source.y);
                map.y = @intCast(r.y);
                self.add("measureMap", flag, cols, (r.height + step - 1) / step, .{ src, raw_map, 0, 0 }, map);
                if (r.y + r.height != size[1]) return;
            } else {
                map.x = @intCast(band.source.x);
                map.y = @intCast(band.source.y);
                self.add("adjustMap", flag | 8, w, h, .{ src, guide, 0, 0 }, map);
                return;
            }
        }
        if (self.dirty == null) {
            if (strip == null) self.add("measureMap", flag, cols, rows, .{ src, raw_map, 0, 0 }, map);
            if (effect == .dehaze) {
                self.add("erode", 0, cols, rows, .{ guide, temp, 0, 0 }, map);
                self.add("erode", 1, cols, rows, .{ temp, guide, 0, 0 }, map);
            }
            if (effect == .enhance) self.add("clarityDetail", 0, cols, rows, .{ temp, guide, 0, 0 }, map);
            map.radius = @intFromFloat(sigma * @as(f32, @floatFromInt(@max(rows, cols))));
            for (0..3) |_| {
                self.add("blurMap", 0, rows, 1, .{ guide, temp, 0, 0 }, map);
                self.add("blurMap", 1, cols, 1, .{ temp, guide, 0, 0 }, map);
            }
        }
        if (strip != null) return;
        self.add("adjustMap", if (self.native) flag | 8 else flag, w, h, .{ src, guide, next(src), 0 }, map);
        self.limit();
    }

    // Keep these across strokes. Slot 7 still holds the tone pyramid or
    // a Clarity or Dehaze guide, and Grain reuses it between export bands.
    const noise_windows = 18;

    fn noiseFloor(self: *Plan, src: u32, w: usize, h: usize, scale: f32, s: d.Settings) !void {
        if (!(s.smoothness >= 0 and s.smoothness <= 100 and s.chroma >= 0 and s.chroma <= 100 and s.luminance >= 0 and s.luminance <= 100)) return error.InvalidAmount;
        const Noise = extern struct { width: u32, height: u32, scale: f32, chroma: f32, detail: f32, smoothness: f32, luma: f32, luma_detail: f32, contrast: f32, floor: f32 };
        self.sizes[noise_windows] = 2 * 9 * 4;
        self.add("noiseFloor", @intFromBool(self.section != null or self.detail_floor != null), 32, 4, .{ src, noise_windows, 0, 0 }, Noise{
            .width = @intCast(w),
            .height = @intCast(h),
            .scale = scale,
            .chroma = s.chroma,
            .detail = s.chroma_detail,
            .smoothness = s.smoothness,
            .luma = s.luminance,
            .luma_detail = s.luma_detail,
            .contrast = s.luma_contrast,
            .floor = if (self.section) |tile| tile.floor else self.detail_floor orelse 0,
        });
    }

    fn surrounds(self: *Plan, input: u32, w: usize, h: usize, s: d.Settings, stages: Stages, strip: ?Strip, stop: Stages.Key) u32 {
        var src = input;
        inline for (.{ Stages.Key.soften, Stages.Key.enhance, Stages.Key.dehaze }) |key| {
            if (stages.has(key)) {
                const amount = switch (key) {
                    .soften => @import("clarity.zig").softening(@min(s.clarity, 0) / 100),
                    .enhance => @max(s.clarity, 0) / 100,
                    .dehaze => s.dehaze / 100,
                    else => unreachable,
                };
                var field = strip;
                if (field) |*band| if (key != stop) {
                    band.measure = null;
                };
                self.surround(src, w, h, amount, @field(Surround, @tagName(key)), field);
                if (key == stop) return src;
                if (!self.banded) {
                    src = next(src);
                    self.sizes[src] = @max(self.sizes[src], w * h * 12);
                }
            }
        }
        return src;
    }

    fn spatial(self: *Plan, w: usize, h: usize, edge: usize, s: d.Settings) !u32 {
        const full: f32 = @floatFromInt(edge);
        const scale = if (self.section != null) 1 else @as(f32, @floatFromInt(@max(w, h))) / full;
        var src: u32 = if (self.native) 1 else 4;
        const stages = Stages.init(s, &self.masks, false, 0);
        if (stages.has(.texture)) {
            self.window(src, w, h, 0, @import("texture.zig").radius * scale, @import("texture.zig").strength(s.texture), 0, 0);
            // Only the preview owns a stable colour plane. Export reuses
            // the same plan and slot numbers for different strips.
            self.texture_rows = src == 4 and self.section == null and self.dirty == null;
            src = next(src);
        }
        src = self.surrounds(src, w, h, s, stages, null, .output);
        if (self.native) return src;
        // A patch must use the same sharpening threshold as its neighbours.
        // The next full draw and export measure again.
        if (stages.noise() or (stages.has(.sharpen) and self.dirty == null)) try self.noiseFloor(src, w, h, scale, s);
        if (stages.has(.chroma)) {
            self.window(src, w, h, 1, 0, 0, 0, 0);
            src = next(src);
        }
        if (stages.has(.luminance)) {
            self.window(src, w, h, 4, 0, 0, 0, 0);
            src = next(src);
        }
        return self.sharpen(src, w, h, scale, s);
    }

    fn sharpen(self: *Plan, src: u32, w: usize, h: usize, scale: f32, s: d.Settings) !u32 {
        const active = self.masks.active;
        if (s.sharpen != 0 or active.sharpness != 0) {
            var base = s;
            if (active.sharpness != 0) base.sharpen = 50;
            const Parameters = @import("sharpen.zig").Parameters;
            const Sharpen = extern struct { width: u32, height: u32, parameters: Parameters };
            const data = Sharpen{ .width = @intCast(w), .height = @intCast(h), .parameters = try Parameters.init(base, scale) };
            const dst = if (self.native) src else next(src);
            self.sizes[dst] = @max(self.sizes[dst], w * h * 12);
            if (self.section) |tile| if (tile.guides.reuse.sharpen) {
                self.add("sharpenColumns", 1, w, h, .{ src, 0, dst, noise_windows }, data);
                self.bind(tile.guides.sharpen);
                return dst;
            };
            self.sizes[6] = @max(self.sizes[6], w * h * 16);
            const radius: u32 = @intFromFloat(@ceil(2 * data.parameters.spacing));
            if (self.dirty) |r| self.dirty = r.grow(radius);
            self.texture_rows = false;
            self.add("sharpenRows", 0, w, h, .{ src, 6, 0, 0 }, data);
            if (self.dirty) |r| self.passes[self.count - 1].limit(r.grow(radius), 1, 1);
            self.add("sharpenColumns", 0, w, h, .{ src, 6, dst, noise_windows }, data);
            self.limit();
            return dst;
        }
        return src;
    }

    fn add(self: *Plan, name: [*:0]const u8, features: u32, w: usize, h: usize, slots: [4]u32, parameters: anytype) void {
        const pass = &self.passes[self.count];
        self.count += 1;
        pass.* = .{ .name = name, .features = features, .width = @intCast(w), .height = @intCast(h), .slots = slots, .extent = .{ @intCast(w), @intCast(h) } };
        const bytes = std.mem.asBytes(&parameters);
        @memcpy(std.mem.asBytes(&pass.parameters)[0..bytes.len], bytes);
    }
};

// Borrow the original pages through the last pass. Only the camera plane
// stays bound for the next render.
fn bufferPasses(camera: ?*?*CameraBuffer, plan: *Plan, src: []const u8, destination: ?[]u8, table: []const u8) ![3]f32 {
    if (!nativeMetal()) return error.Metal;
    var input: [*]f32 = undefined;
    var output: [*]Pixel = undefined;
    var data: *Tables = undefined;
    const bytes = if (destination) |dst| dst.len else 24;
    const metal = sg_metal_prepare(bytes, @max(16, table.len), @constCast(src.ptr), src.len, if (destination) |dst| @ptrCast(@alignCast(dst.ptr)) else null, &input, &output, &data, if (camera) |c| c.* else null) orelse return error.Metal;
    defer sg_metal_release(metal);
    if (table.len != 0) @memcpy(@as([*]u8, @ptrCast(data))[0..table.len], table);
    var seconds: f64 = 0;
    // A failed command may already have replaced some strips.
    const attempts: usize = if (plan.overwrites_source) 1 else 2;
    for (0..attempts) |_| {
        const selection = plan.masks.bytes();
        if (sg_metal_render(metal, &plan.sizes, &plan.passes, plan.count, selection.ptr, selection.len, plan.masks.brushes.items.ptr, plan.masks.brushes.items.len, &seconds, null, plan.film, @sizeOf(Film))) {
            if (camera) |c| c.* = sg_metal_camera(metal, destination != null);
            if (destination != null or plan.overwrites_source) return @splat(0);
            return @as(*const [3]f32, @ptrCast(@alignCast(output))).*;
        }
    }
    return error.Metal;
}

pub export fn sg_export_rgb(source: [*]const u8, count: usize, tiff: bool, display_p3: bool) ?[*]u8 {
    if (count == 0 or count > std.math.maxInt(u32)) return null;
    // Data can store tiny crops inline instead of keeping the original pages.
    const src = source[0 .. count * 8];
    const copy = if (@intFromPtr(source) % std.heap.pageSize() != 0) allocator.dupe(u8, src) catch return null else null;
    defer if (copy) |bytes| allocator.free(bytes);
    const stride: usize = if (tiff) 8 else 4;
    const dst = @import("pages.zig").buffer(allocator, u8, count * stride) catch return null;
    var plan = Plan{};
    plan.add("exportRGB", 0, count, 1, .{ 0, 1, 0, 0 }, [2]u32{ @intFromBool(tiff), @intFromBool(display_p3) });
    _ = bufferPasses(null, &plan, copy orelse src, dst, &.{}) catch {
        @import("pages.zig").discard(allocator, dst);
        return null;
    };
    return dst.ptr;
}

// Keep two strips so that every neighbourhood still reads the original
// rows. Copy strip N only after N+1 has finished reading its last two rows.
pub fn bayerColour(pixels: []Camera, w: usize, sensor: @import("bayer_colour.zig").Sensor) !void {
    var plan = Plan{ .overwrites_source = true };
    const h = pixels.len / w;
    // Each thread writes four rows. Only the last of the 32 strips may end early.
    const rows = 4 * ((h + 127) / 128);
    plan.sizes[8] = w * rows * @sizeOf(Camera);
    plan.sizes[9] = plan.sizes[8];
    var y: usize = 0;
    var slot: u32 = 8;
    while (y < h + rows) : (y += rows) {
        if (y < h) {
            plan.add("bayerRatios", unbent(sensor.knee), w, (@min(rows, h - y) + 3) / 4, .{ 0, slot, 0, 0 }, sensor);
            plan.passes[plan.count - 1].origin = .{ @intCast(y), @intCast(h) };
        }
        slot = if (slot == 8) 9 else 8;
        if (y != 0) {
            const start = y - rows;
            plan.add("copyBayer", 0, w * @min(rows, h - start), 1, .{ slot, 0, 0, 0 }, @as(u32, @intCast(w * start)));
        }
    }
    _ = try bufferPasses(null, &plan, std.mem.sliceAsBytes(pixels), null, &.{});
}

/// Read the light of a frame, green up to `most`.
/// Keep this plan off the stack while the Bayer colour plan is in use.
pub noinline fn meterCamera(camera: *?*CameraBuffer, source: []const Camera, scale: Scale, width: usize, most: u32) !tone.Meter {
    const cols = width / 8;
    const rows = source.len / width / 8;
    if (cols * rows == 0) return .{};
    var plan = Plan{};
    const bins = 1 << 22;
    const blocks = bins / 256;
    const groups = blocks / 128;
    plan.sizes[3] = bins * 4;
    plan.sizes[4] = blocks * 8;
    plan.sizes[5] = groups * 8;
    const stride = (width + 7) / 8;
    const lines = (source.len / width + 7) / 8;
    plan.sizes[7] = stride * lines * 12;
    plan.add("clearMeter", 0, bins, 1, .{ 3, 0, 0, 0 }, @as(u32, 0));
    plan.add("cameraMeans", 1 | unbent(scale.knee), stride, lines, .{ 0, 7, 3, 0 }, CameraCells{ .width = @intCast(width), .height = @intCast(source.len / width), .stride = @intCast(width), .first = 0, .knee = scale.knee, .most = most });
    plan.add("sumMeter", 0, blocks, 1, .{ 3, 4, 0, 0 }, @as(u32, 0));
    plan.add("groupMeter", 0, groups, 1, .{ 4, 5, 0, 0 }, @as(u32, 0));
    plan.add("finishMeter", 0, 1, 1, .{ 3, 4, 5, 1 }, @as(u32, 0));
    const reading = try bufferPasses(camera, &plan, std.mem.sliceAsBytes(source), null, &.{});
    return .{ .pivot_ev = reading[0], .bright = reading[1], .dark = reading[2] };
}

/// The bit for `unbent` in preview.metal.
pub fn unbent(knee: u32) u32 {
    return if (knee == 65535) 1 << 16 else 0;
}

const chroma = @import("raw_chroma.zig");
pub fn colourCamera(camera: *?*CameraBuffer, source: []const Camera, scale: Scale, destination: []Camera, whole: chroma.Filter, cal: *const chroma.Calibration) !void {
    var plan = Plan{};
    var settings = whole;
    settings.knee = scale.knee;
    const cells = colourCells(&plan, camera.* != null, settings, cal.high, 3);
    plan.add("cameraRestore", @intFromBool(cal.high) | unbent(scale.knee), settings.width, settings.height, .{ 0, cells, 1, 0 }, settings);
    var table: chroma.Calibration.Table = undefined;
    _ = try bufferPasses(camera, &plan, std.mem.sliceAsBytes(source), std.mem.sliceAsBytes(destination), cal.table(&table));
}

const clean_mix = @import("clean_mix.zig");
const masks_ = @import("masks.zig");
/// How a site of the sensor, or of a turned plane, lies in the upright photo.
const Upright = extern struct {
    origin: [2]i32,
    dx: [2]i32,
    dy: [2]i32,
    amount: f32,
    shares: [5]f32 = clean_mix.shares,

    fn of(rotation: @import("raw_rotation.zig").Rotation, size: [2]usize, x: usize, y: usize, amount: f32) Upright {
        const at = struct {
            fn at(turn: @TypeOf(rotation), plane: [2]usize, col: usize, row: usize) [2]i32 {
                const u, const v = turn.point(col, row, plane[0], plane[1]);
                return .{ @intCast(u), @intCast(v) };
            }
        }.at;
        const first = at(rotation, size, 0, 0);
        const right = if (size[0] > 1) at(rotation, size, 1, 0) else first;
        const down = if (size[1] > 1) at(rotation, size, 0, 1) else first;
        const dx = [2]i32{ right[0] - first[0], right[1] - first[1] };
        const dy = [2]i32{ down[0] - first[0], down[1] - first[1] };
        const col: i32 = @intCast(x);
        const row: i32 = @intCast(y);
        return .{ .origin = .{ first[0] + col * dx[0] + row * dy[0], first[1] + col * dx[1] + row * dy[1] }, .dx = dx, .dy = dy, .amount = amount };
    }
};

/// Mixes the cleaned codes into `pixels`, which hold the untouched ones.
pub fn mixCamera(mix: clean_mix.Mix, clean: *const raw.Prepared, frame: raw.Prepared, pixels: []Camera, area: clean_mix.Mix.Area) !void {
    const size = frame.rotation.size(frame.width, frame.height);
    var plan = Plan{ .overwrites_source = true };
    defer plan.masks.deinit();
    if (mix.masks) |set| try plan.masks.encode(.{ .masks = set }, frame.width, frame.height, .{});
    var table: chroma.Calibration.Table = undefined;
    var clips: []const u8 = &.{};
    var cells: u32 = 0;
    var flags: u32 = if (plan.masks.active.noise != 0) 4 else 0;
    var filter = mix.filter(&frame) orelse std.mem.zeroes(chroma.Filter);
    const whole = area.w == size[0] and area.h == size[1];
    filter.width = @intCast(area.w);
    filter.height = @intCast(area.h);
    filter.left = @intCast(area.x);
    filter.top = @intCast(area.y);
    filter.stride = @intCast(size[0]);
    filter.knee = frame.colour.scale.knee;
    var camera = if (whole) clean.colour.buffer else null;
    if (filter.strength > 0) {
        const cal = &clean.chroma_calibration.?;
        cells = colourCells(&plan, camera != null, filter, cal.high, 3);
        clips = cal.table(&table);
        flags |= @as(u32, 2) | @intFromBool(cal.high);
    }
    const Parameters = extern struct { filter: chroma.Filter, upright: Upright };
    plan.add("mixCamera", flags, area.w, area.h, .{ 0, 1, cells, 0 }, Parameters{ .filter = filter, .upright = .of(frame.rotation, size, area.x, area.y, mix.amount) });
    _ = try bufferPasses(&camera, &plan, std.mem.sliceAsBytes(clean.pixels(clean.colour)), std.mem.sliceAsBytes(pixels), clips);
    camera.?.release();
}

pub fn mixStages(held: *const clean_mix.Stages, frame: raw.Prepared, amount: f32, masks: ?*masks_.Set, out: []sdr.Linear) !void {
    var plan = Plan{};
    defer plan.masks.deinit();
    if (masks) |set| try plan.masks.encode(.{ .masks = set }, frame.width, frame.height, .{});
    const size = frame.rotation.size(frame.width, frame.height);
    const Parameters = extern struct { width: u32, count: u32, middle: f32, upright: Upright };
    plan.add("mixStages", if (plan.masks.active.noise != 0) 4 else 0, size[0], size[1], .{ 0, 1, 0, 0 }, Parameters{
        .width = @intCast(size[0]),
        .count = @intCast(out.len),
        .middle = clean_mix.shares[1],
        .upright = .of(frame.rotation, size, 0, 0, amount),
    });
    _ = try bufferPasses(null, &plan, std.mem.sliceAsBytes(held.averages), std.mem.sliceAsBytes(out), &.{});
}

const CameraCells = extern struct { width: u32, height: u32, stride: u32, first: u32, knee: u32, most: u32 = 65535 };

/// Uses four slots from `first`. The cells are in the one it returns.
fn colourCells(plan: *Plan, metered: bool, settings: chroma.Filter, high: bool, first: u32) u32 {
    const w = settings.width;
    const h = settings.height;
    const cols = (w + 7) / 8;
    const rows = (h + 7) / 8;
    const count = @as(usize, cols) * rows;
    const detail = first;
    const ratios = first + 1;
    const rest = first + 2;
    const guide = first + 3;
    plan.sizes[detail] = count * 12;
    plan.sizes[ratios] = count * 12;
    // Slot 11 borrows the immutable cell means from the original, 13 from its cleaned frame.
    const means: u32 = if (!metered) 7 else if (first == 3) 11 else 13;
    if (means == 7) {
        plan.sizes[7] = count * 12;
        plan.add("cameraMeans", unbent(settings.knee), cols, rows, .{ 0, 7, 0, 0 }, CameraCells{ .width = w, .height = h, .stride = settings.stride, .first = settings.top * settings.stride + settings.left, .knee = settings.knee });
    }
    plan.add("cameraRatios", @intFromBool(high), cols, rows, .{ means, ratios, 0, 0 }, settings);
    if (high) {
        plan.sizes[rest] = count * 16;
        plan.sizes[guide] = count * 16;
        plan.add("cameraResidual", 0, cols, rows, .{ means, ratios, rest, guide }, settings);
        plan.add("cameraDetail", 0, cols, rows, .{ ratios, rest, guide, detail }, settings);
        if (settings.joint > 0) {
            // The residuals are no longer needed.
            plan.add("cameraJoint", 0, cols, rows, .{ ratios, detail, guide, rest }, settings);
            return rest;
        }
    } else {
        plan.add("cameraCoarse", 0, cols, rows, .{ means, ratios, detail, 0 }, settings);
    }
    return detail;
}

const Curve = @import("raw_preview.zig").Curve;
const CameraArea = extern struct { width: u32, height: u32, turn: u32, shot: [3]f32, read: [3]f32, rows: u32, knee: u32, band: u32, count: u32, steps: u32 };
const CameraSpread = extern struct { cov: [6]f32, count: f32 };

/// Averages of this frame, or with `clean` those of three stages of Noise.
/// `averages` and `spreads` then hold one after the other.
pub fn reduceCamera(src: *const raw.Prepared, clean: ?*const raw.Prepared, dst: *const raw.Prepared, averages: []sdr.Linear, spreads: []const *Curve, model: ?@import("raw_noise.zig").Model, whole: ?chroma.Filter) !void {
    const width, const height = src.rotation.size(src.width, src.height);
    const cols, const rows = src.rotation.size(dst.width, dst.height);
    const count: u32 = if (clean != null) 3 else 1;
    const noisy = spreads.len != 0;
    const knee = src.colour.scale.knee;
    var area = CameraArea{
        .width = @intCast(width),
        .height = @intCast(height),
        .turn = @backingInt(src.rotation),
        .rows = @intCast(rows),
        .knee = knee,
        .shot = if (model) |m| @as(@Vector(3, f32), @floatCast(@as(@Vector(3, f64), m.a))) else @splat(0),
        .read = if (model) |m| @as(@Vector(3, f32), @floatCast(@as(@Vector(3, f64), m.b))) else @splat(0),
        .band = undefined,
        .count = undefined,
        .steps = @import("raw_preview_file.zig").steps(dst),
    };
    var plan = Plan{};
    var tables: [2]chroma.Calibration.Table = undefined;
    var clips: [2][]const u8 = .{ &.{}, &.{} };
    const bit = unbent(knee);
    var cells: [2]u32 = @splat(0);
    var filter = whole orelse std.mem.zeroes(chroma.Filter);
    filter.width = @intCast(width);
    filter.height = @intCast(height);
    filter.knee = knee;
    const high = @intFromBool(whole != null and src.chroma_calibration.?.high);
    if (whole != null) for ([_]?*const raw.Prepared{ src, clean }, 0..) |one, i| {
        const frame = one orelse continue;
        const start = plan.count;
        cells[i] = colourCells(&plan, frame.colour.buffer != null, filter, high == 1, if (i == 0) 3 else 7);
        clips[i] = frame.chroma_calibration.?.table(&tables[i]);
        if (i == 1) for (plan.passes[start..plan.count]) |*pass| {
            pass.table_offset = @intCast(clips[0].len);
        };
    };
    if (noisy) {
        // Six pairs of words and a count per shard, independent of Fit size.
        const words = 256 * 256 * 13 * count;
        plan.sizes[8] = @max(plan.sizes[8], words * @sizeOf(u32));
        plan.add("clearMeter", 0, words, 1, .{ 8, 0, 0, 0 }, @as(u32, 0));
    }
    // Each native site can feed four neighbouring Fit pixels. Restore a band
    // once, reusing the space that held the ratios. Only the boundary row
    // can be shared by consecutive bands. At most 64 bands of passes.
    const banded = whole != null or clean != null;
    const step = if (banded) (rows + 63) / 64 else rows;
    const span = ((step * height + rows - 1) / rows + 1) * width;
    if (banded) plan.sizes[4] = @max(plan.sizes[4], count * span * @sizeOf(Camera));
    area.count = @intCast(span);
    var y: usize = 0;
    while (y < rows) : (y += step) {
        const end = @min(y + step, rows);
        const top = y * height / rows;
        const lines = (end * height + rows - 1) / rows - top;
        if (whole != null) {
            plan.add("cameraRestore", high | bit, width, lines, .{ 0, cells[0], 4, 0 }, filter);
            plan.passes[plan.count - 1].origin[1] = @intCast(top);
        }
        if (clean != null) {
            const Parameters = extern struct { filter: chroma.Filter, middle: f32, count: u32 };
            plan.add("mixBand", bit | high | if (whole != null) @as(u32, 2) else 0, width, lines, .{ 12, cells[1], 4, 0 }, Parameters{ .filter = filter, .middle = clean_mix.shares[1], .count = area.count });
            plan.passes[plan.count - 1].origin[1] = @intCast(top);
            plan.passes[plan.count - 1].table_offset = @intCast(clips[0].len);
        }
        area.band = @intCast(end - y);
        plan.add("cameraReduce", @intFromBool(noisy) | bit, cols, count * (end - y), .{ if (banded) 4 else 0, 1, if (noisy) 8 else 0, 0 }, area);
        plan.passes[plan.count - 1].origin = .{ @intCast(top), @intCast(y) };
    }
    if (noisy) plan.add("cameraCurve", 0, 256 * count, 1, .{ 8, 0, 0, 0 }, @as(u32, 0));
    const samples = std.mem.sliceAsBytes(src.pixels(src.colour));
    var input: [*]f32 = undefined;
    var output: [*]Pixel = undefined;
    var data: *Tables = undefined;
    const metal = sg_metal_prepare(std.mem.sliceAsBytes(averages).len, @max(clips[0].len + clips[1].len, 256 * count * @sizeOf(CameraSpread)), @constCast(samples.ptr), samples.len, averages.ptr, &input, &output, &data, src.colour.buffer) orelse return error.Metal;
    defer sg_metal_release(metal);
    if (clean) |frame| sg_metal_pair(metal, frame.colour.buffer.?);
    var seconds: f64 = 0;
    for (0..2) |_| {
        const bytes: [*]u8 = @ptrCast(data);
        @memcpy(bytes[0..clips[0].len], clips[0]);
        @memcpy(bytes[clips[0].len..][0..clips[1].len], clips[1]);
        if (!sg_metal_render(metal, &plan.sizes, &plan.passes, plan.count, &.{}, 0, &.{}, 0, &seconds, null, null, @sizeOf(Film))) continue;
        const bins: [*]const CameraSpread = @ptrCast(@alignCast(data));
        for (spreads, 0..) |curve, stage| for (&curve.buckets, bins[256 * stage ..][0..256]) |*bucket, bin| {
            bucket.cov = @floatCast(@as(@Vector(6, f32), bin.cov));
            bucket.count = bin.count;
        };
        return;
    }
    return error.Metal;
}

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

// The variable-length gain map follows Tables, only on frames that own one.
fn tableBytes(frame: ?*const raw.Prepared) usize {
    if (frame) |f| {
        if (f.model == .iphone) {
            if (f.model.iphone.embedded) |field| return @sizeOf(Tables) + field.grid.len * 4;
        }
    }
    return @sizeOf(Tables);
}

const GainMap = extern struct {
    rows: u32,
    columns: u32,
    width: u32,
    height: u32,
    left: u32,
    top: u32,
    stride: u32,
    turn: u32,
    first: i32,
    dx: i32,
    dy: i32,
    exposure: f32,
    position: [4]f32,
    weights: [5]f32,
};

const Tables = extern struct {
    delivery: tone.Table,
    camera_matrix: [3]sdr.Linear,
    neutral: sdr.Linear,
    red: [2]f32,
    soften_green: u32,
    sony_hues: u32,
    estimated_cr3: u32,
    knee: u32,
    nikon_blue: sdr.Linear,
    capture: f32,
    warm_cast: f32,
    dng_shoulder: f32,
    dng_weight: f32,
    noise_scale: f32,
    sigma: [256]f32,
    unfiltered: tone.Table,
    source_tone: tone.Table,
    profile_tone: tone.Table,
    contrast: tone.Table,
    ends: tone.Table,
    point: [4]curves.Table,
    bands: mixer.Wheel,
    grey: mixer.Wheel,
    grade: grading.Table,
    density: [2049]f32,
    spans: [2][16384][2]Span,
    film_strength: f32,
    film_mono: u32,
    paper: @import("film.zig").Tint,
    rebuilt: [rebuilt.side * rebuilt.side]u8,
    map: GainMap,

    fn setFilm(t: *Tables, profile: @import("film_profile.zig").Profile) void {
        t.film_strength = profile.strength;
        t.film_mono = @intFromBool(profile.paper != null);
        if (profile.paper) |paper| {
            t.paper = paper.*;
            if (profile.table) |table| t.grey = table.wheel orelse std.mem.zeroes(mixer.Wheel);
        }
    }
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
    spacing: u32 = 0,
    sensor: [3]i32 = @splat(0),
};

// Where a section finds the light of the whole photo.
const lend = 11;

pub const Preview = struct {
    metal: *Metal,
    input: [*]f32 = undefined,
    output: [*]Pixel,
    tables: *Tables,
    width: usize,
    height: usize,
    edge: usize,
    frame: ?*const raw.Prepared,
    previous: ?raw.Settings = null,
    rgb_profile: ?[2]f32 = null,
    grain_keys: [2]?FieldKey = .{ null, null },
    spatial_slot: u32 = 4,
    texture_rows: bool = false,
    lent: ?GlowMix = null,
    edits: restart.Cache = .{},
    // Only for a section of the original: the part of the edited photo on
    // screen, the part of the photo in the input, and the whole photo at
    // Fit, which works out how light spreads.
    rect: ?region.Rect = null,
    fit: ?*Preview = null,
    noise: ?clean_mix.Mix = null,
    source: region.Rect = .{ .width = 0, .height = 0 },
    capacity: usize = 0,

    fn camera(t: *Tables, frame: *const raw.Prepared, options: raw.Settings) !void {
        if (!options.valid()) return error.InvalidSettings;
        var response: raw.ProfileTables = undefined;
        const job = try raw.profileJob(frame, options, &response, &.{}, &t.camera_matrix);
        t.setFilm(job.film);
        // RAW has no finished-picture profile. Reuse that space for the
        // first quarter of the exposure curve when Strength needs both.
        if (job.film.table != null and job.film.strength < 1) {
            const exposure = job.film_response orelse job.response;
            for (0..1026) |i| t.profile_tone[i] = @floatCast(exposure[i]);
        }
        const first, const dx, const dy = sensorSteps(frame);
        t.map.rows = 0;
        const part = frame.colour.part orelse rebuilt.Part.whole(job.width, frame.width * frame.height / job.width);
        t.map.stride = @intCast(job.width);
        t.map.left = @intCast(part.left);
        t.map.top = @intCast(part.top);
        t.map.width = @intCast(part.width);
        t.map.height = @intCast(part.height);
        t.map.first = first;
        t.map.dx = dx;
        t.map.dy = dy;
        if (job.codes.headroom() != 1) t.rebuilt = frame.colour.area.cells;
        if (job.start) |start| {
            const field = start.field;
            const p = start.placement;
            t.map = .{
                .rows = @intCast(field.row_count),
                .columns = @intCast(field.column_count),
                .width = @intCast(@max(start.width, p.width)),
                .height = @intCast(@max(start.height, p.height)),
                .left = @intCast(p.left),
                .top = @intCast(p.top),
                .stride = @intCast(start.width),
                .turn = @backingInt(p.turn),
                .first = first,
                .dx = dx,
                .dy = dy,
                .exposure = @floatCast(job.ramp / start.baseline),
                .position = undefined,
                .weights = undefined,
            };
            for (&t.map.position, field.position) |*v, x| v.* = @floatCast(x);
            for (&t.map.weights, field.weights) |*v, x| v.* = @floatCast(x);
            const grid: [*]f32 = @ptrFromInt(@intFromPtr(t) + @sizeOf(Tables));
            @memcpy(grid[0..field.grid.len], field.grid);
            // DNG curve knots are uniformly spaced at 1/256.
            for (field.curve.knots, 0..) |k, i| {
                t.source_tone[i] = @floatCast(k.y);
                t.source_tone[257 + i] = @floatCast(k.second / (6 * 256 * 256));
            }
        } else for (&t.source_tone, response.tone) |*v, x| v.* = @floatCast(x);
        t.noise_scale = 0;
        if (job.noise) |noise| {
            t.noise_scale = @floatCast(noise.scale);
            for (&t.sigma, noise.sigma) |*v, x| v.* = @floatCast(x);
            for (&t.unfiltered, noise.response) |*v, x| v.* = @floatCast(x);
        }
        t.dng_shoulder = 0;
        t.dng_weight = 0;
        if (job.sensor.matrix_only == .dng) {
            const shoulder = job.sensor.matrix_only.dng;
            t.dng_shoulder = @floatCast(shoulder.amount);
            t.dng_weight = @floatCast(shoulder.weight);
        }
        for (&t.red, job.red) |*v, c| v.* = @floatCast(c);
        t.soften_green = @intFromBool(job.soften_green);
        t.sony_hues = @intFromBool(job.sony_hues);
        t.estimated_cr3 = @intFromBool(job.estimated_cr3);
        t.knee = job.codes.knee;
        const nikon = job.nikon_blue;
        t.nikon_blue = .{ @floatCast(nikon.green), @floatCast(nikon.blue), @floatCast(nikon.start) };
        t.capture = @floatCast(job.capture);
        t.warm_cast = switch (job.sensor.matrix_only) {
            .soften_white => |cast| @floatCast(cast),
            else => -1,
        };
        for (0..3) |c| t.neutral[c] = @floatCast(job.transform.neutral[c]);
    }

    fn colour(self: *Preview, plan: *Plan, options: raw.Settings, s: d.Settings, dst: u32, encode: bool) !void {
        if (s.film.partialPrint() and !plan.banded) {
            plan.plain = true;
            plan.sizes[19] = self.width * self.height * @sizeOf(f32);
            try self.colourPass(plan, options, s, 19, false);
            // Five glows can fill the pass list on their own.
            if (s.glow.on()) {
                var seconds: f64 = 0;
                try self.submit(plan, &seconds, null);
                plan.count = 0;
            }
            plan.plain = false;
        }
        try self.colourPass(plan, options, s, dst, encode);
    }

    fn colourPass(self: *Preview, plan: *Plan, options: raw.Settings, s: d.Settings, dst: u32, encode: bool) !void {
        const t = self.tables;
        plan.film = s.film.table;
        t.setFilm(s.film);
        var flags: u32 = if (encode) 1 else 0;
        if (plan.plain) flags |= 1 << 22;
        const grey = !std.mem.allEqual(f32, &s.grey_mix, 0);
        var sensor: ?tone.Camera = null;
        const cached = plan.section != null;
        const print_picture = 1 << 21;
        // Native RGB sections have already gone through Source.rows.
        if (self.frame == null and !plan.native and !cached and s.film.table != null) flags |= print_picture;
        if (self.frame) |frame| {
            // A cached section starts after Contrast, Whites and Blacks.
            if (!cached) {
                flags |= 2;
                sensor = .{ .meter = frame.meter };
                if (frame.reduced and frame.rotation == .half) flags |= 1 << 26;
                try camera(t, frame, options);
                t.map.first = @intCast(frame.sensorIndex(self.source.x, self.source.y));
            }
        } else if (options.custom_white) {
            const light = try rgb_source.lighting(.{ .temperature = options.temperature, .tint = options.tint });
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
        const active = plan.masks.active;
        if (active.exposure != 0 or active.temperature != 0 or active.tint != 0 or active.contrast != 0 or active.whites != 0 or active.blacks != 0) flags |= 1 << 17;
        if (active.hue != 0 or active.saturation != 0) flags |= 1 << 18;
        if (!cached and s.contrast != 0) tone.build(&t.contrast, sensor, s, true);
        if (!cached and (s.whites != 0 or s.blacks != 0)) {
            tone.build(&t.ends, sensor, s, false);
            flags |= 16;
        }
        for (s.mixer) |band| {
            if (active.hue != 0 or band.hue != 0 or band.saturation != 0 or band.luminance != 0) {
                t.bands = try mixer.wheel(s.mixer);
                flags |= 32;
                break;
            }
        }
        const point = try curves.build(&t.point, s, allocator);
        inline for (point.tables, 0..) |table, i| {
            if (table != null) flags |= 64 << i;
        }
        if (s.film.paper != null) {
            flags |= 2048;
            if (s.film.partialPrint() and !plan.plain) flags |= 1 << 23;
        } else if (grey) {
            var controls: [8]d.Control = undefined;
            for (&controls, s.grey_mix) |*control, amount| control.* = .{ .hue = 0, .saturation = 0, .luminance = amount };
            t.grey = try mixer.wheel(controls);
            flags |= 1024;
        } else if (options.monochrome or s.black_and_white) {
            // Always after the camera step. Taking the luminance earlier rounds
            // differently, and a mask would then move pixels outside its area.
            flags |= 2048;
        }
        if (s.vibrance != 0 and !grey and !options.monochrome and !s.black_and_white) flags |= 4096;
        if (s.film.paper == null and (s.saturation != 0 or active.saturation != 0)) flags |= 8192;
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
        // Calibration. Exposure has used the source table.
        if (self.rgb_profile) |profile| {
            tone.build(&t.profile_tone, null, .{ .contrast = profile[0] }, true);
            data.profile_saturation = 1 + profile[1] / 100;
            flags |= 1 << 30;
        }
        var src: u32 = 0;
        const in_place = 1 << 24;
        const packed_sensor = 1 << 25;
        if (plan.native) {
            if (self.frame) |frame| {
                data.sensor = sensorSteps(frame);
                data.sensor[0] = @intCast(frame.sensorIndex(self.source.x, self.source.y));
                flags |= packed_sensor;
            } else {
                src = 1;
                flags |= in_place;
            }
        }
        if (cached) {
            data.exposure = 1;
            data.contrast = 0;
        }
        const local = Stages.init(s, &plan.masks, false, 0).has(.tone);
        if (local or s.glow.on()) {
            const meter = if (self.frame) |frame| frame.meter else null;
            // Camera, RGB lighting and profiles, masks, Calibration, Contrast and endpoints.
            const early = (1 << 22) | 2 | 4 | 8 | 16 | print_picture | in_place | packed_sensor | (1 << 26) | (1 << 17) | (3 << 29);
            if (!plan.native) plan.sizes[3] = self.width * self.height * 12;
            // Highlights and Shadows measure the scene as it is without masks.
            const masked: u32 = flags & (1 << 17);
            if (local and !plan.banded and masked != 0 and !cached and plan.dirty == null) {
                const step = Plan.sceneStep(self.width, self.height);
                data.spacing = @intCast(step);
                const cols = Plan.sceneCount(self.width, step);
                const rows = Plan.sceneCount(self.height, step);
                // In-place RGB cannot overwrite the input to the masked
                // pass. Pack the same samples into the future pyramid.
                const compact = flags & in_place != 0;
                if (compact) plan.sizes[7] = cols * rows * 12;
                plan.add("colour", (flags & early & ~masked) | (1 << 19), cols, rows, .{ src, if (compact) 7 else plan.light(), 0, 0 }, data);
                plan.scene(if (compact) cols else self.width, if (compact) rows else self.height, meter, compact);
            }
            plan.add("colour", flags & early, self.width, self.height, .{ src, plan.light(), 0, 0 }, data);
            plan.limit();
            if (local and !plan.banded and masked == 0 and !cached and plan.dirty == null) plan.scene(self.width, self.height, meter, false);
            if (local and !plan.banded) {
                try plan.local(self.width, self.height, s, meter, null);
                plan.limit();
            }
            if (s.glow.on() and !plan.banded) {
                var storage: [5]glow.Glow = undefined;
                const entries = try s.glow.active(&storage);
                const part = if (self.frame) |frame| !frame.reduced else false;
                const mix = if (part) self.lent orelse return error.Invalidated else plan.scatter(self.width, self.height, entries, self.frame != null);
                if (dst == lend) {
                    self.lent = mix;
                    return;
                }
                plan.glowFinish(self.width, self.height, mix, if (part) lend else 8);
            }
            flags &= ~@as(u32, early);
            if (plan.plain) flags |= 1 << 22;
            data.exposure = 1;
            data.contrast = 0;
            src = plan.light();
            if (plan.native) {
                if (flags == 0) return;
                flags |= in_place;
            }
        }
        const plain: u32 = if (s.film.partialPrint() and !plan.plain) 19 else 0;
        plan.add("colour", flags, self.width, self.height, .{ src, dst, plain, 0 }, data);
        plan.limit();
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
        var transform = Geometry{
            .width = @intCast(canvas[0]),
            .height = @intCast(canvas[1]),
            .cols = @intCast(rect.width),
            .rows = @intCast(g.height),
            .source = .{ @intCast(source.x), @intCast(source.y), @intCast(source.width), @intCast(source.height) },
            .place = .{ @intCast(rect.x), @intCast(rect.y) },
            .step = pair(g.step),
            .size = pair(g.size),
            .distortion = @floatCast(g.distortion),
            .inverse_radius = @floatCast(g.inv_radius),
            .inverse = undefined,
        };
        for (&transform.inverse, 0..) |*row, j| {
            for (row, 0..) |*v, i| v.* = @floatCast(g.inverse[3 * j + i]);
        }
        plan.sizes[9] = rect.width * rect.height * 12;
        const flags: u32 = @intFromBool(g.distortion != 0);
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
                if (plan.dirty) |r| {
                    // Scale the affected footprint plus the bilinear neighbours.
                    var native = s;
                    native.edge = 0;
                    if (geometry.unchanged(w, h, native)) {
                        const pad = r.grow(2);
                        plan.dirty = .{
                            .x = @intCast(pad.x * g.width / w),
                            .y = @intCast(pad.y * g.height / h),
                            .right = @intCast((pad.right * g.width + w - 1) / w),
                            .bottom = @intCast((pad.bottom * g.height + h - 1) / h),
                        };
                        plan.limit();
                    } else plan.dirty = null;
                }
            }
            input = 9;
        }
        const full = region.Rect{ .width = g.width, .height = g.height };
        try self.deliver(plan, s, input, g, full, full);
    }

    fn deliver(self: *Preview, plan: *Plan, s: d.Settings, src: u32, g: geometry.Plan, r: region.Rect, bounds: region.Rect) !void {
        var input = src;
        var data = Effects{
            .width = @intCast(r.width),
            .height = @intCast(r.height),
            .stride = @intCast(bounds.width),
            .pitch = if (plan.banded) @intCast(g.width) else 0,
            .start = @intCast((r.y - bounds.y) * bounds.width + r.x - bounds.x),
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
        const kinds = film_grain.Layers.init(s);
        if (kinds.count != 0) {
            if (@max(g.width, g.height) > self.tables.spans[0].len) return error.InvalidPicture;
            const native = if (self.rect != null) @max(self.frame.?.width, self.frame.?.height) else self.edge;
            const area = r.width * r.height;
            // A second layer can replace the buffer and lose the first
            // field even if none of the panel settings have changed.
            if ((kinds.count == 2) != (self.grain_keys[1] != null)) self.grain_keys = .{ null, null };
            plan.sizes[10] = kinds.count * area * 8;
            for (kinds.items[0..kinds.count], kinds.films[0..kinds.count], 0..) |one, own, j| {
                const grain = try film_grain.Plan.init(g.grain_edge, native, one, own);
                if (j == 0 and grain.radius > 0) {
                    if (grain.radius > 2048) return error.InvalidPicture;
                    if (s.vignette != 0) {
                        var shade = data;
                        shade.width = @intCast(bounds.width);
                        shade.left = @intCast(bounds.x);
                        shade.top = @intCast(bounds.y);
                        plan.sizes[8] = @max(plan.sizes[8], bounds.width * bounds.height * 12);
                        plan.add("shade", 0, bounds.width, bounds.height, .{ input, 8, 0, 0 }, shade);
                        input = 8;
                        flags = 0;
                    }
                    plan.window(input, bounds.width, bounds.height, 3, grain.radius, 0, 0, 0);
                    plan.window(7, bounds.width, bounds.height, 3, grain.radius, 0, 0, 0);
                    input = 8;
                }
                const fine, const coarse = grain.layers;
                const key = FieldKey.init(g.width, g.height, g.grain_edge, native, one, own);
                const fresh = self.grain_keys[j] == null or !std.meta.eql(self.grain_keys[j].?, key);
                if (fresh) {
                    for (0..@max(g.width, g.height)) |i| {
                        inline for (0..2) |k| self.tables.spans[j][i][k] = Span.init(i, grain.layers[k]);
                    }
                    self.grain_keys[j] = key;
                }
                // The film's field lies behind the panel's.
                if (fresh or plan.banded) {
                    plan.add("grainField", 0, r.width, r.height, .{ 10, 0, 0, 0 }, Grain{
                        .width = data.width,
                        .left = data.left,
                        .top = data.top,
                        .start = @intCast(j * area),
                        .spans = @intCast(j),
                        .whole = .{ fine.whole(), coarse.whole() },
                        .seeds = .{ fine.seed, coarse.seed },
                    });
                }
                data.amplitude[j] = .{ fine.amplitude, coarse.amplitude };
                data.taper[j] = grain.taper;
                data.slope[j] = grain.slope;
                data.dye[j] = .{ fine.dye, coarse.dye };
            }
            flags |= if (kinds.count == 2) 6 else 2;
        }
        plan.add("deliver", flags, r.width, r.height, .{ input, 1, if (film_grain.on(s)) 10 else 0, 0 }, data);
        plan.limit();
    }

    fn submit(self: *Preview, plan: *Plan, seconds: *f64, target: ?*anyopaque) !void {
        if (target != null) {
            const final = &plan.passes[plan.count - 1];
            final.features |= 1 << 28;
            // Finished-picture export encodes ProPhoto directly. Only the
            // camera pipeline compresses gamut.
            if (self.frame == null) final.features |= 1 << 31;
        }
        if (plan.reuse) |reuse| {
            const last = plan.passes[plan.count - 1];
            reuse.* = if (last.width == last.extent[0] and last.height == last.extent[1]) .{} else .{
                .x = last.origin[0],
                .y = last.origin[1],
                .right = last.origin[0] + last.extent[0],
                .bottom = last.origin[1] + last.extent[1],
            };
        }
        // Gradients follow the upright original, including any filter margin.
        if (self.rect != null and plan.masks.list.items.len != 0)
            plan.masks.list.items[0].origin = .{ @intCast(self.source.x), @intCast(self.source.y) };
        const bytes = plan.masks.bytes();
        if (!sg_metal_render(self.metal, &plan.sizes, &plan.passes, plan.count, bytes.ptr, bytes.len, plan.masks.brushes.items.ptr, plan.masks.brushes.items.len, seconds, target, plan.film, @sizeOf(Film))) return error.Metal;
        self.texture_rows = plan.texture_rows;
    }

    pub fn render(self: *Preview, options: raw.Settings, seconds: *f64, target: ?*anyopaque, reuse: ?*Region) !void {
        if (!(@abs(options.exposure_ev) <= 5)) return error.InvalidAmount;
        var s = if (options.develop) |settings| settings.* else d.Settings{};
        if (options.monochrome) s.black_and_white = true;
        var camera_settings = options;
        camera_settings.develop = null;
        const noise_changed = self.frame != null and self.frame.?.noise_curve != null and
            (s.luminance != self.edits.settings.luminance or s.chroma != self.edits.settings.chroma);
        const same = !noise_changed and self.previous != null and std.meta.eql(camera_settings, self.previous.?) and
            std.meta.eql(s.film, self.edits.settings.film) and
            std.meta.eql(s.calibration, self.edits.settings.calibration);
        var first = if (same) self.edits.changed(s) else restart.Stage.calibration;
        // Even a change after Sharpening must settle the previous brush patch.
        if (self.edits.stage == .sharpen and @backingInt(first) > @backingInt(restart.Stage.sharpen)) first = .sharpen;
        errdefer {
            self.previous = null;
            self.grain_keys = .{ null, null };
        }
        if (self.rect) |rect| return self.section(rect, options, s, first, seconds, target);
        var plan = Plan{};
        const w = self.width;
        const h = self.height;
        defer plan.masks.deinit();
        try plan.masks.encode(s, w, h, if (self.frame) |frame| frame.meter else .{});
        if (reuse) |out| out.* = .{};
        if (s.masks) |set| if (set.brushes.get(@import("brush_stroke.zig").pending)) |canvas| {
            if (canvas.dirty) |r| {
                if (reuse != null) plan.brush(s, first, r.*);
                plan.reuse = reuse;
                r.* = .{};
            }
        };
        // With no later controls, specialise away the intermediate.
        if (Stages.init(s, &plan.masks, !geometry.unchanged(w, h, s), 0).endsAtColour()) {
            self.previous = null;
            try self.colour(&plan, options, s, 1, true);
            try self.submit(&plan, seconds, target);
            return;
        }
        plan.sizes[4] = w * h * 12;
        if (@backingInt(first) < @backingInt(restart.Stage.texture)) {
            try self.colour(&plan, options, s, 4, false);
        } else plan.texture_rows = self.texture_rows;
        if (@backingInt(first) < @backingInt(restart.Stage.distortion)) self.spatial_slot = try plan.spatial(w, h, self.edge, s);
        // A stroke borrows the threshold measured before painting. Measure
        // again on the next full draw, even if the sliders have not moved.
        const borrowed = plan.dirty != null and (s.sharpen != 0 or plan.masks.active.sharpness != 0);
        try self.finish(&plan, s, self.spatial_slot, first);
        try self.submit(&plan, seconds, target);
        try self.remember(options, s, if (borrowed) .sharpen else .grain);
    }

    fn remember(self: *Preview, options: raw.Settings, s: d.Settings, stage: restart.Stage) !void {
        try self.edits.remember(s);
        self.edits.stage = stage;
        self.previous = options;
        self.previous.?.develop = null;
    }

    // Slot 4 holds the colour of the loaded sensor area, including the margin for neighbours.
    fn section(self: *Preview, rect: region.Rect, options: raw.Settings, s: d.Settings, first: restart.Stage, seconds: *f64, target: ?*anyopaque) !void {
        const frame = self.frame.?;
        const canvas = [2]usize{ frame.width, frame.height };
        if (!sg_preview_local(&s)) return error.Invalidated;
        const g = try geometry.Plan.init(canvas[0], canvas[1], s);
        if (s.edge != 0 or rect.x +| rect.width > g.width or rect.y +| rect.height > g.height) return error.InvalidPicture;
        const moved = !geometry.unchanged(canvas[0], canvas[1], s);
        var plan = Plan{};
        defer plan.masks.deinit();
        try plan.masks.encode(s, canvas[0], canvas[1], frame.meter);
        var filters = s;
        // Keep the colour cache valid as Radius grows during a drag.
        filters.radius = 3;
        const stages = Stages.init(filters, &plan.masks, moved, 0);
        if (stages.endsAtColour()) {
            self.previous = null;
            if (!std.meta.eql(self.source, rect)) try self.load(rect, rect);
            try self.borrow(options, s, canvas);
            try self.colour(&plan, options, s, 1, true);
            return self.submit(&plan, seconds, target);
        }
        const target_rect = try rect.withGrain(g, @max(frame.width, frame.height), s);
        const need = (if (moved) target_rect.source(g, canvas) else target_rect).expanded(canvas, stages.support());
        // Leave room for the next steps of a slider that moves the photo.
        const loaded = self.source.holds(need);
        if (!loaded) try self.load(if (moved) need.expanded(canvas, 64) else need, rect);
        plan.sizes[4] = self.width * self.height * 12;
        // Glow also depends on the light borrowed from the whole picture.
        if (!loaded or s.glow.on() or @backingInt(first) < @backingInt(restart.Stage.texture)) {
            try self.borrow(options, s, canvas);
            try self.colour(&plan, options, s, 4, false);
        } else plan.texture_rows = self.texture_rows;
        if (stages.has(.sharpen)) {
            // The mix has consumed local Noise. Local Sharpening comes
            // after the measurement, so neither belongs on the sample grid.
            var colour_edits = s;
            colour_edits.masks = null;
            var measured = options;
            measured.develop = &colour_edits;
            const original = region.Original{ .camera = .{ .frame = frame, .settings = measured } };
            plan.detail_floor = try original.liveFloor(canvas, colour_edits, if (self.noise) |*mix| mix else null, null);
        }
        var input = lens(&plan, s, try plan.spatial(self.width, self.height, self.edge, s), self.source, canvas, false);
        if (moved) {
            project(&plan, g, canvas, self.source, target_rect, input);
            input = 9;
        }
        try self.deliver(&plan, s, input, g, rect, if (moved) target_rect else self.source);
        try self.submit(&plan, seconds, target);
        try self.remember(options, s, .texture);
    }

    // Light spreads from outside the section, so the whole photo at Fit works
    // it out with the same edits. At rest the original's own light replaces it.
    fn borrow(self: *Preview, options: raw.Settings, s: d.Settings, canvas: [2]usize) !void {
        if (!s.glow.on()) return;
        const fit = self.fit orelse return error.Invalidated;
        if (fit.frame == null or !fit.frame.?.reduced) return error.Invalidated;
        var plan = Plan{};
        // This overwrites the intermediates of the last picture.
        fit.previous = null;
        try fit.colour(&plan, options, s, lend, false);
        var seconds: f64 = 0;
        try fit.submit(&plan, &seconds, null);
        sg_metal_lend(self.metal, fit.metal);
        var mix = fit.lent.?;
        for (&mix.pitch, canvas, [_]usize{ fit.width, fit.height }) |*v, native, small| v.* *= @as(f32, @floatFromInt(native)) / @as(f32, @floatFromInt(small));
        mix.origin = .{ @intCast(self.source.x), @intCast(self.source.y) };
        self.lent = mix;
    }

    fn load(self: *Preview, source: region.Rect, rect: region.Rect) !void {
        const count = @max(source.width * source.height, rect.width * rect.height);
        if (count > 16_000_000) return error.OutOfMemory;
        if (count > self.capacity) {
            // Grow once, not at every step of the same drag.
            const room = count + count / 4;
            const metal = sg_metal_prepare(room * 12, tableBytes(self.frame), null, 0, null, &self.input, &self.output, &self.tables, null) orelse return error.Metal;
            sg_metal_release(self.metal);
            self.metal = metal;
            self.capacity = room;
            self.grain_keys = .{ null, null };
            self.tables.delivery = delivery_codes;
        }
        self.source = source;
        self.width = source.width;
        self.height = source.height;
        self.edge = @max(source.width, source.height);
        const current = self.frame.?;
        const frame = if (self.noise != null) current.source orelse current else current;
        const size = frame.rotation.size(frame.width, frame.height);
        if (self.noise) |noise| {
            const filter = noise.filter(frame);
            if (filter != null or noise.clean != null) return self.loadColour(frame, source, filter, noise);
        }
        self.copyRows(frame, frame.colour.storage, size[0], 0, 0);
    }

    fn copyRows(self: *Preview, frame: *const raw.Prepared, samples: []const Camera, stride: usize, left: usize, top: usize) void {
        const Rows = struct {
            frame: *const raw.Prepared,
            source: region.Rect,
            samples: []const Camera,
            stride: usize,
            left: usize,
            top: usize,
            out: [*]f32,
            fn run(job: @This(), begin: usize, end: usize) void {
                const rotation = job.frame.rotation.inverse();
                for (begin..end) |y| {
                    for (0..job.source.width) |x| {
                        const col, const row = rotation.point(x + job.source.x, y + job.source.y, job.frame.width, job.frame.height);
                        const pixel: [3]u32 = job.frame.colour.scale.openRgb(job.samples[(row - job.top) * job.stride + col - job.left]);
                        const dest = job.out[3 * (y * job.source.width + x) ..][0..3];
                        inline for (pixel, dest) |v, *c| c.* = @floatFromInt(v);
                    }
                }
            }
        };
        d.strips(Rows{
            .frame = frame,
            .source = self.source,
            .samples = samples,
            .stride = stride,
            .left = left,
            .top = top,
            .out = self.input,
        }, self.height, @min(8, self.height), Rows.run);
    }

    fn loadColour(self: *Preview, frame: *const raw.Prepared, source: region.Rect, whole: ?chroma.Filter, noise: clean_mix.Mix) !void {
        const tile = try Tile.init(frame, source, whole, noise);
        defer tile.deinit();
        self.copyRows(frame, tile.pixels, tile.cols, tile.left, tile.top);
    }
};

/// The sensor rows around a section, with Colour Noise and Noise.
const Tile = struct {
    pixels: []Camera,
    left: usize,
    top: usize,
    cols: usize,
    rows: usize,

    fn deinit(self: Tile) void {
        @import("pages.zig").discard(allocator, self.pixels);
    }

    // Preserve the sensor's 8 x 8 grid even for rotated photos. Ratios
    // read up to five cells, detail one, wider filtering six, interpolation one.
    fn init(frame: *const raw.Prepared, source: region.Rect, whole: ?chroma.Filter, noise: ?clean_mix.Mix) !Tile {
        const size = frame.rotation.size(frame.width, frame.height);
        const inverse = frame.rotation.inverse();
        const ax, const ay = inverse.point(source.x, source.y, frame.width, frame.height);
        const bx, const by = inverse.point(source.x + source.width - 1, source.y + source.height - 1, frame.width, frame.height);
        const x = @min(ax, bx);
        const y = @min(ay, by);
        const w, const h = frame.rotation.size(source.width, source.height);
        const margin = (5 + 1 + 6 + 1) * 8;
        const left = (x -| margin) / 8 * 8;
        const top = (y -| margin) / 8 * 8;
        const cols = @min(size[0], x + w + margin) - left;
        const rows = @min(size[1], y + h + margin) - top;
        const pages = @import("pages.zig");
        // Read the original at its own stride. Only the result needs a tile.
        const pixels = try pages.buffer(allocator, Camera, cols * rows);
        errdefer pages.discard(allocator, pixels);
        if (whole) |parameters| {
            var filter = parameters;
            filter.width = @intCast(cols);
            filter.height = @intCast(rows);
            filter.left = @intCast(left);
            filter.top = @intCast(top);
            var buffer: ?*CameraBuffer = null;
            try colourCamera(&buffer, frame.colour.storage, frame.colour.scale, pixels, filter, &frame.chroma_calibration.?);
            buffer.?.release();
        } else for (0..rows) |row| @memcpy(pixels[row * cols ..][0..cols], frame.colour.storage[(top + row) * size[0] + left ..][0..cols]);
        if (noise) |mix| try mix.into(allocator, frame.*, pixels, .{ .x = left, .y = top, .w = cols, .h = rows });
        return .{ .pixels = pixels, .left = left, .top = top, .cols = cols, .rows = rows };
    }
};

/// Part of a photo as a small one of its own, at any setting of Noise.
const Piece = struct {
    frame: raw.Prepared,
    /// Where the section starts in it.
    origin: [2]usize,

    pub fn deinit(self: *Piece) void {
        @import("pages.zig").discard(allocator, self.frame.colour.storage);
    }
};

pub fn piece(shown: *const raw.Prepared, noise: ?*const clean_mix.Mix, source: region.Rect) !Piece {
    const frame = if (noise != null) shown.source orelse shown else shown;
    // A map over the sensor only fits the whole photo.
    if (frame.spread != null or tableBytes(frame) != @sizeOf(Tables)) return error.Invalidated;
    const mix = if (noise) |value| value.* else null;
    const tile = try Tile.init(frame, source, if (mix) |value| value.filter(frame) else null, mix);
    const size = frame.rotation.size(frame.width, frame.height);
    var result = Piece{ .frame = frame.section(tile.pixels, .{ .left = tile.left, .top = tile.top, .cols = tile.cols, .rows = tile.rows, .width = size[0], .height = size[1] }), .origin = undefined };
    // The tile's own corner in the upright photo.
    const a = frame.rotation.point(tile.left, tile.top, size[0], size[1]);
    const b = frame.rotation.point(tile.left + tile.cols - 1, tile.top + tile.rows - 1, size[0], size[1]);
    result.origin = .{ source.x - @min(a[0], b[0]), source.y - @min(a[1], b[1]) };
    return result;
}

// A section can start from the camera's samples when no control needs the
// whole photo. A scene key, pyramid, noise floor or surround must never be
// measured on a section.
pub export fn sg_preview_local(s: *const d.Settings) bool {
    const stages = Stages.init(s.*, &.{}, false, 0);
    if (stages.wide() or stages.noise()) return false;
    // A section can borrow only one Glow field. Sharpening needs
    // the original's colour grid before Glow.
    if (s.glow.on() and (s.sharpen != 0 or s.masks != null or s.film.partialPrint())) return false;
    if (s.masks) |masks| {
        const sharp = s.sharpen != 0 or masks.changes[@backingInt(restart.Stage.sharpen)] != 0;
        for (masks.changes, std.enums.values(restart.Stage)) |change, stage| {
            if (change == 0 or (stage == .luminance and s.noise_done)) continue;
            if (stage == .luminance or stage == .highlights or stage == .clarity or stage == .dehaze) return false;
            if (sharp and stage != .sharpen) return false;
        }
    }
    return true;
}

fn nativePicture(frame: ?*const raw.Prepared, rect: region.Rect, edge: usize, destination: []u8) !Preview {
    const samples = if (frame) |f| std.mem.sliceAsBytes(f.colour.storage[0 .. f.width * f.height]) else null;
    var input: [*]f32 = undefined;
    var pixels: [*]Pixel = undefined;
    var tables: *Tables = undefined;
    const metal = sg_metal_prepare(destination.len, tableBytes(frame), if (samples) |v| v.ptr else null, if (samples) |v| v.len else 0, @ptrCast(@alignCast(destination.ptr)), &input, &pixels, &tables, if (frame) |f| f.colour.buffer else null) orelse return error.Metal;
    return .{ .metal = metal, .tables = tables, .output = pixels, .width = rect.width, .height = rect.height, .edge = edge, .frame = frame, .source = rect };
}

// A colour-only command can write directly to its destination. Keep the
// original coordinates even when the destination belongs to a viewport.
fn colourBands(picture: *Preview, plan: *Plan, cancelled: @FieldType(raw.Settings, "cancelled")) !void {
    if (plan.count != 1) return error.InvalidPicture;
    const pass = &plan.passes[0];
    var y: usize = 0;
    while (y < picture.height) : (y += 256) {
        if (cancelled) |ask| if (ask()) return error.Cancelled;
        pass.origin[1] = @intCast(y);
        pass.extent[1] = @intCast(@min(picture.height - y, 256));
        var seconds: f64 = 0;
        try picture.submit(plan, &seconds, null);
    }
}

// Each measurement sees the results of the stages before it, never
// a crop or a different scale. Its field survives to the last output band.
// A row reads the previous active row at the same scale. A measurement
// reads that input across the scene once. Its key is the prefix ending
// just before the row, within this immutable frame and settings snapshot.
// Finite windows restart their sums on eight-pixel boundaries.
pub const Stages = struct {
    const Key = enum { tone, glow, texture, soften, enhance, dehaze, chroma, luminance, sharpen, lens, geometry, vignette, grain, output };
    const Row = struct {
        enabled: bool,
        radius: usize = 0,
        measure: bool = false,
        blocked: bool = false,
    };
    rows: std.EnumArray(Key, Row),

    pub fn init(s: d.Settings, masks: *const @import("mask_preview.zig").Commands, moved: bool, grain: usize) Stages {
        const active = masks.active;
        const signs = if (active.clarity != 0) masks.list.items[0].clarity_signs else 0;
        const luma = s.luminance != 0 or active.noise != 0;
        return .{ .rows = .init(.{
            .tone = .{ .enabled = s.highlights != 0 or s.shadows != 0 or active.highlights != 0 or active.shadows != 0, .measure = true },
            .glow = .{ .enabled = s.glow.on(), .measure = true },
            .texture = .{ .enabled = s.texture != 0 or active.texture != 0, .radius = @import("texture.zig").radius, .blocked = true },
            .soften = .{ .enabled = s.clarity < 0 or signs & 1 != 0, .measure = true },
            .enhance = .{ .enabled = s.clarity > 0 or signs & 2 != 0, .measure = true },
            .dehaze = .{ .enabled = s.dehaze != 0 or active.dehaze != 0, .measure = true },
            .chroma = .{ .enabled = s.chroma != 0, .radius = 43, .blocked = true, .measure = true },
            .luminance = .{ .enabled = luma, .radius = 6, .blocked = true, .measure = s.chroma == 0 },
            .sharpen = .{ .enabled = s.sharpen != 0 or active.sharpness != 0, .radius = @import("sharpen.zig").support(s.radius), .measure = !luma and s.chroma == 0 },
            .lens = .{ .enabled = s.lens_amount != 0 },
            .geometry = .{ .enabled = moved },
            .vignette = .{ .enabled = s.vignette != 0 },
            .grain = .{ .enabled = film_grain.on(s), .radius = grain },
            .output = .{ .enabled = true },
        }) };
    }

    pub fn wide(self: *const Stages) bool {
        return self.has(.tone) or self.surrounds();
    }

    pub fn surrounds(self: *const Stages) bool {
        return self.has(.soften) or self.has(.enhance) or self.has(.dehaze);
    }

    pub fn needsFloor(self: *const Stages) bool {
        return self.noise() or self.has(.sharpen);
    }

    pub fn noise(self: *const Stages) bool {
        return self.has(.chroma) or self.has(.luminance);
    }

    pub fn has(self: *const Stages, key: Key) bool {
        return self.rows.get(key).enabled;
    }

    // The preview colour command includes the tone and Glow passes.
    fn endsAtColour(self: *const Stages) bool {
        return @backingInt(self.last() orelse return true) <= @backingInt(Key.glow);
    }

    pub fn support(self: *const Stages) usize {
        var margin: usize = 0;
        for (self.rows.values[0..@backingInt(Key.geometry)]) |row| {
            if (row.enabled) margin += row.radius;
        }
        return margin;
    }

    fn last(self: *const Stages) ?Key {
        var last_key: ?Key = null;
        for (std.enums.values(Key), self.rows.values) |key, row| {
            if (key == .output) break;
            if (row.enabled) last_key = key;
        }
        return last_key;
    }

    fn source(self: *const Stages, size: [2]usize, target: region.Rect, stop: Key) region.Rect {
        var r = target;
        var i: usize = @min(@backingInt(stop), @backingInt(Key.geometry));
        while (i > 0) {
            i -= 1;
            const row = self.rows.values[i];
            if (!row.enabled or row.radius == 0) continue;
            r = r.expanded(size, row.radius);
            if (row.blocked) {
                r.width += r.x % 8;
                r.x -= r.x % 8;
                r.height += r.y % 8;
                r.y -= r.y % 8;
            }
        }
        return r;
    }
};

const Bands = struct {
    picture: *Preview,
    plan: *Plan,
    profile: Pass,
    cancelled: @FieldType(raw.Settings, "cancelled"),
    settings: d.Settings,
    size: [2]usize,
    stages: Stages,
    copy_to: ?[*]Pixel,
    geometry_plan: geometry.Plan,
    late: ?Pass,
    cache: ?TextureCache = null,
    const Measure = Stages.Key;
    const texture_rows = 128;

    // The output is idle until delivery. Keep the first part of the
    // textured RGB there and the rest in the unused projection slot.
    // Leave the first delivery band and its halo untouched. Every
    // subsequent band consumes 12 bytes per pixel before replacing 8,
    // so the gap to the next unread row can only grow.
    const TextureCache = struct {
        offset: u32,
        split: u32,
        spill: usize,
        ready: bool = false,

        fn init(b: *Bands) ?TextureCache {
            if (b.copy_to != null or b.stages.has(.geometry) or !b.stages.surrounds()) return null;
            const w, const h = b.size;
            const pad = texture_rows + b.stages.support() + b.stages.rows.get(.grain).radius;
            if (pad >= h) return null;
            const offset = pad * w * @sizeOf(Pixel);
            const split = (h - pad) * w * @sizeOf(Pixel) / 12;
            const spill = (w * h - split) * 12;
            if (spill > 256 * 1024 * 1024) return null;
            // Bind one RGB pixel until the first band that needs the tail.
            b.plan.sizes[9] = 12;
            return .{ .offset = @intCast(offset), .split = @intCast(split), .spill = spill };
        }

        fn transfer(c: TextureCache, plan: *Plan, src: u32, r: region.Rect, first: usize) void {
            // The first map band already creates all the window buffers.
            // Allocate the tail only when a band crosses into it.
            if ((r.y + r.height) * r.width > c.split) plan.sizes[9] = c.spill;
            plan.add("textureCache", @intFromBool(c.ready), r.width, r.height, .{ src, 1, 9, 0 }, [4]u32{
                @intCast(r.width), @intCast(r.y), @intCast(first), c.split,
            });
            plan.passes[plan.count - 1].second_offset = c.offset;
        }
    };

    fn measuresNoise(stage: Measure) bool {
        return stage == .chroma or stage == .luminance or stage == .sharpen;
    }

    fn run(b: *Bands) !void {
        const plan = b.plan;
        var spatial = false;
        for (std.enums.values(Measure), b.stages.rows.values) |key, row| {
            if (!row.enabled) continue;
            if (key == .texture) b.cache = TextureCache.init(b);
            if (key == .tone or key == .glow) {
                if (b.settings.film.partialPrint()) {
                    plan.plain = true;
                    try b.measureLight(key);
                    plan.plain = false;
                }
                try b.measureLight(key);
            } else if (row.measure and measuresNoise(key) and !spatial) {
                plan.sizes[4] = 64 * 64 * 12;
                if (b.settings.film.partialPrint()) {
                    plan.sizes[19] = 64 * 64 * 4;
                    plan.passes[0] = b.profile;
                    plan.passes[0].plainSide();
                    plan.passes[0].noiseGrid();
                    plan.count = 1;
                }
                plan.passes[plan.count] = b.profile;
                plan.passes[plan.count].noiseGrid();
                plan.count += 1;
                try plan.noiseFloor(4, 64, 64, 1, b.settings);
            } else if (row.measure or key == .output) try b.sweep(key);
            if (key == .soften or key == .enhance or key == .dehaze) {
                if (b.cache) |*c| c.ready = true;
            }
            spatial = true;
        }
    }

    fn measureLight(b: *Bands, key: Measure) !void {
        const plan = b.plan;
        const w, const h = b.size;
        if (key == .tone) {
            // The scene key ignores local adjustments. Pack only
            // sceneRows' samples ahead of the masked half-size level.
            const step = Plan.sceneStep(w, h);
            const cols = Plan.sceneCount(w, step);
            const rows = Plan.sceneCount(h, step);
            var sample = b.profile;
            if (plan.plain) sample.plainSide();
            sample.features = (sample.features & ~@as(u32, 1 << 17)) | (1 << 19) | (1 << 24);
            sample.slots[1] = 7;
            sample.extent = .{ @intCast(cols), @intCast(rows) };
            const colour: *Colour = @ptrCast(&sample.parameters);
            colour.spacing = @intCast(step);
            plan.passes[0] = sample;
            plan.count = 1;
            plan.sizes[7] = cols * rows * 12;
            plan.scene(cols, rows, b.picture.frame.?.meter, true);
        }
        try b.sweep(key);
    }

    fn sweep(b: *Bands, stage: Measure) !void {
        const g = b.geometry_plan;
        const w = if (stage == .output) g.width else b.size[0];
        const h = if (stage == .output) g.height else b.size[1];
        const step = if (stage == .glow) glow.dimensions(w, h)[2] else @max(1, (@max(w, h) + 128) / 256);
        const reduction = @max(1, @as(usize, @intFromFloat(@ceil(@max(g.step[0], g.step[1])))));
        const rows = switch (stage) {
            .output => @max(1, @as(usize, if (b.stages.has(.texture) or b.stages.has(.chroma)) texture_rows else if (b.stages.has(.luminance)) 64 else 256) / reduction),
            .chroma, .luminance, .sharpen, .tone => 256,
            else => @max(1, 256 / step) * step,
        };
        const plan = b.plan;
        // The noise floor only reads two rows per diagonal pair.
        // On a short image those windows overlap, so traverse it once.
        const sparse = measuresNoise(stage) and h >= 2048;
        // Start the Texture map with one cell. Its first submission
        // also sets up the picture and should yield promptly for Stop.
        const first = if (b.cache != null and !b.cache.?.ready) @min(h, step) else @min(h, rows);
        const count = if (sparse) 32 else 1 + (h - first + rows - 1) / rows;
        for (0..count) |i| {
            const y = if (sparse) (2 * i + 1) * (h - 1) / 64 else if (i == 0) 0 else first + (i - 1) * rows;
            const height = if (sparse) 2 else if (i == 0) first else @min(h - y, rows);
            // A rotated row can span most of the sensor. Bound the
            // width too, so its circumscribed rectangle stays small.
            const moved = stage == .output and b.stages.has(.geometry);
            const columns = if (moved) @min(w, @max(1, 1024 / reduction)) else w;
            var x: usize = 0;
            while (x < w) : (x += columns) {
                if (b.cancelled) |ask| if (ask()) return error.Cancelled;
                const r = region.Rect{ .width = @min(w - x, columns), .x = x, .y = y, .height = height };
                const target = if (stage == .output) r.expanded(.{ g.width, g.height }, b.stages.rows.get(.grain).radius) else r;
                const projected = if (moved) target.source(g, b.size).expanded(b.size, 1) else target;
                // Start the first Texture window at the same eight-row
                // boundary as the delivery band, even when map cells
                // are not a multiple of eight rows tall.
                var need = projected;
                if (b.cache) |c| if (!c.ready) {
                    need.height += need.y % 8;
                    need.y -= need.y % 8;
                };
                const source = b.stages.source(b.size, need, stage);
                try b.encode(stage, r, target, source, i + 1 == count);
                var seconds: f64 = 0;
                try b.picture.submit(plan, &seconds, null);
                plan.count = 0;
            }
            if (stage == .output) {
                if (b.copy_to) |dest| {
                    @memcpy(dest[y * w ..][0 .. w * height], b.picture.output[0 .. w * height]);
                }
            }
        }
    }

    fn colourBand(b: *Bands, stage: Measure, r: region.Rect, source: region.Rect, row: usize) !void {
        const plan = b.plan;
        const s = b.settings;
        const w = source.width;
        const h = source.height;
        const pass = &plan.passes[plan.count];
        pass.* = b.profile;
        if (plan.plain) pass.plainSide();
        plan.count += 1;
        const colour: *Colour = @ptrCast(&pass.parameters);
        colour.sensor[0] = @intCast(b.picture.frame.?.sensorIndex(source.x, source.y));
        b.picture.tables.map.first = colour.sensor[0];
        colour.width = @intCast(w);
        colour.count = @intCast(w * h);
        pass.extent = .{ @intCast(w), @intCast(h) };
        const src: u32 = 4;
        if (b.stages.last() == null) {
            if (!plan.plain) pass.second_offset = @intCast(row * w * @sizeOf(Pixel));
            return;
        }
        plan.sizes[4] = @max(plan.sizes[4], w * h * 12);
        if (b.stages.has(.tone)) {
            try plan.local(w, h, s, b.picture.frame.?.meter, .{ .size = b.size, .source = source, .measure = if (stage == .tone) r else null });
            if (stage == .tone) return;
        }
        if (stage == .glow) {
            const cols, const rows, const step, _ = glow.dimensions(b.size[0], b.size[1]);
            plan.sizes[6] = @max(plan.sizes[6], cols * rows * 12);
            plan.add("glowSource", 0, cols, (h + step - 1) / step, .{ src, 6, 0, 0 }, GlowShape{
                .width = @intCast(w),
                .height = @intCast(h),
                .step = @intCast(step),
                .cols = @intCast(cols),
                .rows = @intCast(rows),
            });
            plan.passes[plan.count - 1].second_offset = @intCast((r.y / step) * cols * 12);
            if (r.y + h == b.size[1]) {
                var storage: [5]glow.Glow = undefined;
                b.picture.lent = plan.scatter(w, b.size[1], try s.glow.active(&storage), true);
            }
            return;
        }
        if (b.picture.lent) |mix| {
            var field = mix;
            field.origin = .{ @intCast(source.x), @intCast(source.y) };
            plan.glowFinish(w, h, field, plan.glowSlot());
        }
        if (b.late) |late| {
            const adjust = &plan.passes[plan.count];
            adjust.* = late;
            if (plan.plain) adjust.plainSide();
            adjust.extent = .{ @intCast(w), @intCast(h) };
            const params: *Colour = @ptrCast(&adjust.parameters);
            params.width = @intCast(w);
            plan.count += 1;
        }
    }

    fn prepare(b: *Bands, stage: Measure, r: region.Rect, source: region.Rect, row: usize) !?u32 {
        const plan = b.plan;
        const s = b.settings;
        const w = source.width;
        const h = source.height;
        if (b.cache) |c| {
            if (c.ready) {
                plan.sizes[4] = @max(plan.sizes[4], w * h * 12);
                c.transfer(plan, 4, source, 0);
                return 4;
            }
        }
        // During measurement each side has its own sweep. Thereafter
        // both use this band, reusing the same RGB and filter scratch.
        const measure = stage == .tone or stage == .glow;
        if (!measure and s.film.partialPrint()) {
            plan.sizes[19] = @max(plan.sizes[19], w * h * @sizeOf(f32));
            plan.plain = true;
            try b.colourBand(stage, r, source, row);
            plan.plain = false;
        }
        try b.colourBand(stage, r, source, row);
        if (measure or b.stages.last() == null) return null;
        var src: u32 = 4;
        const last = b.stages.last();
        if (b.stages.has(.texture)) {
            const fused = stage == .output and last == .texture and b.copy_to == null;
            plan.window(src, w, h, if (fused) Plan.encode_window else 0, @import("texture.zig").radius, @import("texture.zig").strength(s.texture), 0, 0);
            if (fused) {
                b.centre(r, source);
                return null;
            }
            src = Plan.next(src);
        }
        if (b.cache) |c| c.transfer(plan, src, r, r.y - source.y);
        return src;
    }

    fn encode(b: *Bands, stage: Measure, r: region.Rect, target: region.Rect, source: region.Rect, final: bool) !void {
        const plan = b.plan;
        const s = b.settings;
        const w = source.width;
        const h = source.height;
        if (plan.masks.list.items.len != 0) plan.masks.list.items[0].origin = .{ @intCast(source.x), @intCast(source.y) };
        const row = if (b.copy_to == null) r.y else 0;
        const last = b.stages.last();
        var src = try b.prepare(stage, r, source, row) orelse return;
        src = plan.surrounds(src, w, h, s, b.stages, .{ .size = b.size, .source = source, .measure = r }, stage);
        if (stage == .soften or stage == .enhance or stage == .dehaze) return;
        if (measuresNoise(stage)) {
            plan.sizes[10] = 64 * 64 * 12;
            plan.add("collectNoise", 0, 64, 64, .{ src, 10, 0, 0 }, [5]u32{ @intCast(w), @intCast(b.size[1]), @intCast(source.y), @intCast(r.y), @intCast(r.y + r.height) });
            if (final) try plan.noiseFloor(10, 64, 64, 1, s);
            return;
        }
        if (b.stages.has(.chroma)) {
            plan.window(src, w, h, 1, 0, 0, 0, 0);
            src = Plan.next(src);
        }
        if (b.stages.has(.luminance)) {
            const direct = last == .luminance and b.copy_to == null;
            plan.window(src, w, h, if (direct) 4 | Plan.encode_window else 4, 0, 0, 0, 0);
            if (direct) return b.centre(r, source);
            src = Plan.next(src);
        }
        src = try plan.sharpen(src, w, h, 1, s);
        const g = b.geometry_plan;
        src = Preview.lens(plan, s, src, source, b.size, false);
        var bounds = source;
        if (b.stages.has(.geometry)) {
            Preview.project(plan, g, b.size, source, target, src);
            bounds = target;
            src = 9;
        }
        try b.picture.deliver(plan, s, src, g, r, bounds);
        plan.passes[plan.count - 1].second_offset = @intCast((row * g.width + r.x) * @sizeOf(Pixel));
    }

    fn centre(b: *Bands, r: region.Rect, source: region.Rect) void {
        const down = &b.plan.passes[b.plan.count - 1];
        down.origin = .{ @intCast(source.y), @intCast((r.y - source.y) / 8) };
        down.extent[1] = @intCast((r.height + 7) / 8);
    }
};

pub fn exportBands(source: raw.Source, s: d.Settings, output: [*]Pixel) !void {
    const frame = source.frame;
    const w = frame.width;
    const h = frame.height;
    const g = try geometry.Plan.init(w, h, s);
    // Metal can borrow only whole pages. For a caller with an offset
    // destination, copy the completed band before the next submission.
    const aligned = @intFromPtr(output) % std.heap.pageSize() == 0;
    const destination = if (aligned) output[0 .. g.width * g.height] else try allocator.alloc(Pixel, g.width * @min(256, g.height));
    defer if (!aligned) allocator.free(destination);
    var picture = try nativePicture(frame, .{ .width = w, .height = h }, @max(w, h), std.mem.sliceAsBytes(destination));
    defer sg_metal_release(picture.metal);
    picture.tables.delivery = delivery_codes;
    var plan = Plan{ .native = true, .banded = true };
    defer plan.masks.deinit();
    try plan.masks.encode(s, w, h, frame.meter);
    const grain = if (s.grain != 0) try film_grain.Plan.init(g.grain_edge, @max(w, h), s, false) else null;
    const radius = if (grain) |v| 2 * @as(usize, @intFromFloat(@ceil(v.radius))) else 0;
    const stages = Stages.init(s, &plan.masks, !geometry.unchanged(w, h, s), radius);
    const direct = stages.last() == null;
    try picture.colour(&plan, source.settings, s, if (direct) 1 else 4, direct);
    var bands = Bands{
        .picture = &picture,
        .plan = &plan,
        .profile = plan.passes[0],
        .late = if (plan.count > 1) plan.passes[1] else null,
        .stages = stages,
        .geometry_plan = g,
        .copy_to = if (aligned) null else output,
        .cancelled = source.settings.cancelled,
        .settings = s,
        .size = .{ w, h },
    };
    plan.count = 0;
    try bands.run();
}

// The caller owns the upright output pages. A RAW section still reads
// the original sensor plane. RGB starts in decoded working light.
// Keep the original intact for a second submission if the first fails.
pub fn nativeScene(pic: *d.Picture, s: d.Settings, source: ?raw.Source) !restart.Stage {
    const w = pic.width;
    const h = pic.height;
    const frame = if (source) |src| src.frame else null;
    const rect = region.Rect{ .x = pic.origin[0], .y = pic.origin[1], .width = w, .height = h };
    var picture = try nativePicture(frame, rect, pic.full_long_edge, std.mem.sliceAsBytes(pic.pixels));
    defer sg_metal_release(picture.metal);

    var plan = Plan{ .native = true };
    defer plan.masks.deinit();
    try plan.masks.encode(s, w, h, if (frame) |f| f.meter else .{});
    try picture.colour(&plan, if (source) |src| src.settings else .{}, s, 1, false);
    var seconds: f64 = 0;
    if (frame != null and plan.count == 1) {
        try colourBands(&picture, &plan, pic.cancelled);
        plan.count = 0;
    }
    const src = try plan.spatial(w, h, @max(w, h), s);
    // Only a local section already has its final margin. Whole scenes
    // can still be cropped, cached or denoised before sharpening.
    const sharpen = pic.canvas != null and s.sharpen != 0 and s.texture == 0 and s.masks == null and sg_preview_local(&s);
    if (sharpen) {
        const original = region.Original{ .camera = source orelse return error.Invalidated };
        plan.detail_floor = try original.floor(pic.canvas.?, s);
        try plan.noiseFloor(src, w, h, 1, s);
        _ = try plan.sharpen(src, w, h, 1, s);
    }
    if (plan.count != 0) {
        if (pic.cancelled) |ask| if (ask()) return error.Cancelled;
        try picture.submit(&plan, &seconds, null);
    }
    return if (sharpen) .distortion else .luminance;
}

pub fn nativeMetal() bool {
    const builtin = @import("builtin");
    return builtin.os.tag == .macos and (!builtin.is_test or sg_metal_available());
}

// Metal borrows full pages from the decoder. Reduced frames contain
// floating-point averages and use the preview's colour pass instead.
pub fn nativeAvailable(frame: *const raw.Prepared) bool {
    return nativeMetal() and !frame.reduced and frame.colour.storage.len >= frame.width * frame.height and
        @intFromPtr(frame.colour.storage.ptr) % std.heap.pageSize() == 0;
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

fn sensorSteps(frame: *const raw.Prepared) [3]i32 {
    const first: i32 = @intCast(frame.sensorIndex(0, 0));
    const dx = if (frame.width > 1) @as(i32, @intCast(frame.sensorIndex(1, 0))) - first else 0;
    const dy = if (frame.height > 1) @as(i32, @intCast(frame.sensorIndex(0, 1))) - first else 0;
    return .{ first, dx, dy };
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
    const metal = sg_metal_prepare(output.len * @sizeOf(sdr.Linear), tableBytes(frame), samples.ptr, std.mem.sliceAsBytes(samples).len, output.ptr, &input, &pixels, &tables, frame.colour.buffer) orelse return error.Metal;
    defer sg_metal_release(metal);
    try Preview.camera(tables, frame, options);
    const film = if (options.develop) |dvl| dvl.film.table else null;
    _, const dx, const dy = sensorSteps(frame);
    var plan = Plan{};
    defer plan.masks.deinit();
    if (options.develop) |settings| try plan.masks.encode(settings.*, frame.width, frame.height, frame.meter);
    if (plan.masks.list.items.len != 0) plan.masks.list.items[0].origin = .{ @intCast(rect.x), @intCast(rect.y) };
    const bytes = plan.masks.bytes();
    var y: usize = 0;
    while (y < h) : (y += 256) {
        if (options.cancelled) |ask| if (ask()) return error.Cancelled;
        plan.count = 0;
        plan.add("nativeProfile", @intFromBool(plan.masks.active.exposure != 0), w, @min(h - y, 256), .{ 0, 1, 0, 0 }, [6]i32{
            @intCast(frame.sensorIndex(rect.x, rect.y + y)), dx,                                          dy, @intCast(y * w),
            if (grid) @intCast(frame.width - 1) else 0,      if (grid) @intCast(frame.height - 1) else 0,
        });
        var seconds: f64 = 0;
        for (0..2) |_| {
            if (sg_metal_render(metal, &plan.sizes, &plan.passes, plan.count, bytes.ptr, bytes.len, plan.masks.brushes.items.ptr, plan.masks.brushes.items.len, &seconds, null, film, @sizeOf(Film))) break;
        } else return error.Metal;
    }
}

// Share the preview's ProPhoto delivery shader with both the native
// release and export. The output may belong to an unaligned CG provider.
pub fn deliverNative(pic: *d.Picture, rect: region.Rect, output: [*]Pixel) !void {
    var input: [*]f32 = undefined;
    var pixels: [*]Pixel = undefined;
    var tables: *Tables = undefined;
    const bytes = std.mem.sliceAsBytes(pic.pixels);
    // Lend the destination pages until the last command finishes. Only
    // unaligned callers need a separate strip and a copy after each wait.
    const direct = @intFromPtr(output) % std.heap.pageSize() == 0;
    const strip: usize = 512;
    const size = if (direct) rect.width * rect.height * @sizeOf(Pixel) else rect.width * @min(rect.height, strip) * 12;
    const destination: ?[*]sdr.Linear = if (direct) @ptrCast(@alignCast(output)) else null;
    const metal = sg_metal_prepare(size, @sizeOf(Tables), bytes.ptr, bytes.len, destination, &input, &pixels, &tables, null) orelse return error.Metal;
    defer sg_metal_release(metal);
    tables.delivery = delivery_codes;
    var plan = Plan{};
    const start = (rect.y - pic.origin[1]) * pic.width + rect.x - pic.origin[0];
    var row: usize = 0;
    while (row < rect.height) : (row += strip) {
        if (pic.cancelled) |ask| if (ask()) return error.Cancelled;
        const rows = @min(rect.height - row, strip);
        plan.count = 0;
        plan.add("deliver", 0, rect.width, rows, .{ 0, 1, 0, 0 }, Effects{
            .width = @intCast(rect.width),
            .height = @intCast(rows),
            .start = @intCast(if (direct) start else start + row * pic.width),
            .stride = @intCast(pic.width),
        });
        if (direct) plan.passes[0].origin[1] = @intCast(row);
        var seconds: f64 = 0;
        for (0..2) |_| {
            if (sg_metal_render(metal, &plan.sizes, &plan.passes, plan.count, &.{}, 0, &.{}, 0, &seconds, null, null, @sizeOf(Film))) break;
        } else return error.Metal;
        if (!direct) @memcpy(output[row * rect.width ..][0 .. rows * rect.width], pixels[0 .. rows * rect.width]);
    }
}

pub export fn sg_preview_region(frame: *const raw.Prepared, rect: region.Rect) ?*Preview {
    if (frame.reduced or frame.colour.storage.len < frame.width * frame.height or rect.width == 0 or rect.height == 0) return null;
    var input: [*]f32 = undefined;
    const p = sg_preview_prepare(1, 1, 1, null, &input) orelse return null;
    p.frame = frame;
    p.rect = rect;
    p.capacity = 0;
    p.input = input;
    return p;
}

pub fn guided(frame: *const raw.Prepared, source: region.Rect, memory: []u8) ?*Preview {
    var pixels: [*]f32 = undefined;
    const p = prepare(source.width, source.height, @max(source.width, source.height), frame, &pixels, memory) orelse return null;
    p.frame = frame;
    p.source = source;
    return p;
}

pub fn renderGuides(p: *Preview, guides: *const @import("guides.zig").Guides, view: region.Section, floor: f32, options: raw.Settings, target: ?*anyopaque) ![*]const Pixel {
    const s = options.develop.?.*;
    try p.borrow(options, s, view.size);
    var plan = Plan{ .section = .{ .guides = guides, .source = view.source, .size = view.size, .floor = floor } };
    plan.sizes[4] = p.width * p.height * 12;
    try p.colour(&plan, options, s, 4, false);
    const src = try plan.spatial(p.width, p.height, p.edge, s);
    var input = Preview.lens(&plan, s, src, view.source, view.size, false);
    const r = view.rect;
    if (view.moved) {
        if (guides.taps.len != r.width * r.height or (target == null and guides.taps.len > p.width * p.height)) return error.Invalidated;
        plan.sizes[9] = guides.taps.len * 12;
        plan.add("resample", 0, r.width, r.height, .{ input, 0, 9, 0 }, [2]u32{ @intCast(p.width), @intCast(p.height) });
        plan.bind(guides.taps);
        input = 9;
    }
    try p.deliver(&plan, s, input, view.plan, r, if (view.moved) r else view.source);
    var seconds: f64 = 0;
    try p.submit(&plan, &seconds, target);
    return p.output;
}

pub export fn sg_preview_prepare(w: usize, h: usize, edge: usize, frame: ?*const raw.Prepared, input: *[*]f32) ?*Preview {
    return prepare(w, h, edge, frame, input, null);
}

fn prepare(w: usize, h: usize, edge: usize, source: ?*const raw.Prepared, input: *[*]f32, memory: ?[]u8) ?*Preview {
    if (w == 0 or h == 0 or edge > std.math.maxInt(u32) or @max(w, h) > @min(edge, 16384)) return null;
    if (source) |frame| {
        if (memory == null and (!frame.reduced or frame.width != w or frame.height != h or frame.colour.averages.len != w * h)) return null;
    }
    const p = allocator.create(Preview) catch return null;
    var output: [*]Pixel = undefined;
    var tables: *Tables = undefined;
    const samples: ?[*]sdr.Linear = if (memory) |bytes| @ptrCast(@alignCast(bytes.ptr)) else if (source) |frame| frame.colour.averages.ptr else null;
    const shared = if (memory) |bytes| bytes.len else w * h * 12;
    const metal = sg_metal_prepare(w * h * 12, tableBytes(source), samples, shared, null, input, &output, &tables, null) orelse {
        allocator.destroy(p);
        return null;
    };
    tables.delivery = delivery_codes;
    p.* = .{ .metal = metal, .output = output, .tables = tables, .width = w, .height = h, .edge = edge, .frame = source };
    return p;
}

pub export fn sg_preview_render(p: *Preview, options: *const raw.Settings, seconds: *f64) ?[*]const Pixel {
    p.render(options.*, seconds, null, null) catch return null;
    return p.output;
}

// Decode once into the shared input with the same table as export. Alpha
// needs a separate geometry plane and stays with the RGBA export stages.
pub export fn sg_preview_decode(input: [*]f32, source: [*]const Pixel, w: usize, h: usize) bool {
    if (w == 0 or h == 0 or @max(w, h) > 16384) return false;
    const pixels = source[0 .. w * h];
    for (pixels) |pixel| if (pixel[3] != 65535) return false;
    var picture = d.Picture{ .pixels = input[0 .. w * h * 3], .width = w, .height = h, .full_long_edge = @max(w, h) };
    const job = rgb_source.Source{ .pixels = pixels, .light = null, .response = null };
    d.parallel(&picture, &job, rgb_source.Source.rows) catch return false;
    return true;
}

pub export fn sg_preview_section(p: *Preview, settings: *const raw.Settings, fit: ?*Preview, noise: ?*const clean_mix.Mix, target: *anyopaque) bool {
    p.fit = fit;
    defer p.fit = null;
    return drawSection(p, settings, noise, target);
}

fn drawSection(p: *Preview, settings: *const raw.Settings, noise: ?*const clean_mix.Mix, target: ?*anyopaque) bool {
    // A changed sensor plane cannot reuse or replace cached colour.
    if (noise) |mix| {
        if (!mix.valid()) return false;
        p.noise = mix.*;
        p.source.width = 0;
    }
    defer if (noise != null) {
        p.noise = null;
        p.source.width = 0;
    };
    var seconds: f64 = undefined;
    p.render(settings.*, &seconds, target, null) catch return false;
    return true;
}

/// The same without a texture, for the tests.
pub fn sectionWith(p: *Preview, settings: *const raw.Settings, noise: ?*const clean_mix.Mix) ?[*]const Pixel {
    return if (drawSection(p, settings, noise, null)) p.output else null;
}

pub export fn sg_preview_texture(p: *Preview, settings: *const raw.Settings, target: *anyopaque) bool {
    var seconds: f64 = undefined;
    p.render(settings.*, &seconds, target, null) catch return false;
    return true;
}

pub export fn sg_rgb_texture(p: *Preview, settings: *const rgb_source.Settings, target: *anyopaque, reuse: ?*Region) bool {
    if (p.frame != null) return false;
    const profile: ?[2]f32 = if (settings.profile) |s| .{ s.contrast, s.saturation } else null;
    if (!std.meta.eql(profile, p.rgb_profile)) p.previous = null;
    p.rgb_profile = profile;
    var seconds: f64 = undefined;
    p.render(.{
        .exposure_ev = settings.exposure_ev,
        .temperature = settings.temperature,
        .tint = settings.tint,
        .custom_white = settings.temperature != 6500 or settings.tint != 0,
        .develop = settings.develop,
    }, &seconds, target, reuse) catch return false;
    return true;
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
    var masks = try @import("masks.zig").Set.init(&.{
        .{ .components = &.{.{ .shape = .{ .linear = .{ .start = .{ 0.25, 0.1 }, .end = .{ 0.7, 0.9 } } } }}, .edits = .{ .exposure = -0.65, .temperature = 10, .tint = -25, .contrast = 19, .highlights = 20, .shadows = -70, .whites = -35, .blacks = 15, .hue = -22, .saturation = 15 } },
        .{ .components = &.{.{ .shape = .{ .radial = .{ .centre = .{ 0.66, 0.45 }, .radii = .{ 0.22, 0.33 }, .angle = 26 } } }}, .edits = .{ .exposure = 0.4, .clarity = 54, .texture = -85, .noise = 35, .sharpness = 27, .dehaze = 41 } },
    });
    defer masks.deinit();
    masks.orientation = 6;
    for (0..18) |step| {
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
            9 => s.upright = .{ 1, 0.1, 0, 0, 1, 0, 0.12, 0.16, 1 },
            10 => s.grain_type = 0,
            11 => s.masks = &masks,
            12 => s = .{ .masks = &masks },
            13 => s.masks = null,
            14 => s.glow = .{ .count = 5, .entries = .{
                .{ .style = .diffusion, .amount = 33, .range = 100 },
                .{ .style = .streak, .amount = 26, .direction = 63 },
                .{ .style = .halation, .amount = 31 },
                .{ .style = .motion, .amount = 35, .direction = -151 },
                .{ .style = .bloom, .amount = 28, .warmth = -90 },
            } },
            // Glow alone leaves the light before local tone in place.
            15 => {
                s.highlights = 0;
                s.shadows = 0;
            },
            16 => s.masks = &masks,
            else => s.glow = .{},
        }
        @memcpy(&scratch, pixels[0..scratch.len]);
        var picture = d.Picture{ .width = w, .height = h, .full_long_edge = 415, .pixels = &scratch };
        try d.apply(&picture, s, std.testing.allocator);
        var seconds: f64 = undefined;
        const out = sg_preview_render(preview, &.{ .develop = &s }, &seconds) orelse return error.Metal;
        for (picture.rows(0, picture.height), 0..) |rgb, i| {
            for (gamut.deliver(rgb), 0..) |v, c| {
                const result = sdr.tables().decode[out[i][c]];
                try std.testing.expectApproxEqAbs(@as(f64, std.math.clamp(v, 0, 1)), result, 0.00015);
            }
        }
    }
}

// A flat patch isolates the field integral from image resampling. A
// moderate Amount keeps all channels below the sample limiter.
// Compare the fields before compression. Above 70% of the room to
// black or white the response is k*x/(k+x), k = 30% of that room.
// Invert just those samples. At 0.4 a strong pair can cross that knee.
fn grainSignal(value: f64) f64 {
    const delta = value - 0.4;
    const room: f64 = if (delta < 0) 0.4 else 0.6;
    const excess = @abs(delta) - 0.7 * room;
    if (excess <= 0) return value;
    return value + std.math.copysign(excess * excess / (0.3 * room - excess), delta);
}

fn checkGrainReduction(metal: ?*Preview) !void {
    const w = 4096;
    const h = 32;
    const full = try std.testing.allocator.alloc(f32, w * h * 3);
    defer std.testing.allocator.free(full);
    const small = try std.testing.allocator.alloc(f32, full.len);
    defer std.testing.allocator.free(small);
    const kinds = film_grain.texture_count;
    for (0..kinds + 3) |kind| {
        var s = d.Settings{ .grain = if (kind == kinds + 1) 0 else 25, .grain_type = @intCast(@min(kind, kinds - 1)) };
        if (kind >= kinds) s.film_grain = film_grain.sg_film_grain("b3", if (kind == kinds + 2) 100 else 25);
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
                                for (&mean, pixel) |*sum, v| sum.* += grainSignal(v);
                            }
                        }
                        const i = y * s.edge + x;
                        for (mean, 0..) |sum, c| {
                            const expected = sum / @as(f64, @floatFromInt(factor * factor));
                            const actual: f64 = if (out) |data| sdr.tables().decode[data[i][c]] else small[i * 3 + c];
                            try std.testing.expectApproxEqAbs(expected, grainSignal(actual), @as(f64, if (out == null) 1e-6 else 0.00002));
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
    const preview = sg_preview_prepare(2048, 16, 4096, null, &pixels) orelse return unavailable();
    defer sg_preview_release(preview);
    @memset(pixels[0 .. 2048 * 16 * 3], 0.4);
    try checkGrainReduction(preview);
}

test "reduced RAW keeps fractional camera colours and reverses the crop across profile and exposure changes" {
    const profiles = @import("camera_profiles.zig");
    const sony = profiles.cameras.get(.arw).sony.?;
    try checkReducedColour(.{ .nef = .{ .ev = profiles.nef_exposure, .lift_shadows = true } }, profiles.cameras.get(.nef).matrices.?);
    try checkReducedColour(.zr, profiles.cameras.get(.zr).matrices.?);
    try checkReducedColour(.{ .arw = .{ .red = profiles.arw_red } }, profiles.arw);
    try checkReducedColour(.raf, profiles.all_sensors);
    try checkReducedColour(.{ .a7iv = .compressed }, profiles.a7iv);
    try checkReducedColour(.{ .cr3 = .{ .headroom_ev = 0 } }, profiles.cr3);
    try checkReducedColour(.{ .arw = .{ .red = sony.red } }, sony.matrices);
}

fn checkReducedColour(model: @FieldType(raw.Prepared, "model"), profile: @import("dcp.zig").Profile) !void {
    const pixels = [_][3]f32{
        .{ 6500, 22000, 6400 },
        .{ 7000, 4063, 1638 },
        .{ 3000, 1200, 600 },
        .{ 4000, 1500, 850 },
        @splat(0),
        .{ 335, 690, 432 },
        .{ 5111.5, 12456.25, 16789.75 },
        .{ 8192, 20480, 28672 },
        .{ 1000, 2600, 6500 },
        .{ 7000, 10000, 2000 },
        .{ 27391, 34012, 26098 },
        .{ 65535, 33012, 21005 },
        @splat(65535),
    };
    const w = pixels.len;
    const samples = try allocator.dupe(sdr.Linear, &pixels);
    defer allocator.free(samples);
    const frame = raw.Prepared{
        .model = model,
        .estimated_profile = model == .raf or ((model == .arw or model == .cr3) and profile.forward1 != null),
        .camera_profile = profile,
        .colour = .{ .averages = samples },
        .width = w,
        .height = 1,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
        .reduced = true,
        .rotation = .half,
    };
    var input: [*]f32 = undefined;
    const preview = sg_preview_prepare(w, 1, w, &frame, &input) orelse return unavailable();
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

// Colour matrices of the seven supported cameras. Leica, Ricoh and Apple
// write theirs into every DNG. Leica's and Ricoh's are rounded, since only the
// lamps matter here. A public iPhone 15 Pro file stands in for the 18 Pro,
// formats/raw/Apple/iPhone_15_Pro/Apple_iPhone15_pro_jpegxl_linear_no_opcodes.dng
// in github.com/immich-app/test-assets at ee92ed3e.
const lamp_cameras = blk: {
    const Profile = @import("dcp.zig").Profile;
    const p = @import("camera_profiles.zig");
    const q3 = Profile{ .illuminant1 = 17, .illuminant2 = 21, .matrix1 = .{ 1.54, -0.69, -0.02, -0.39, 1.38, 0.23, -0.05, 0.14, 0.65 }, .matrix2 = .{ 1.04, -0.36, -0.10, -0.35, 1.14, 0.17, -0.09, 0.18, 0.44 } };
    const gr3 = Profile{ .illuminant1 = 17, .illuminant2 = 21, .matrix1 = .{ 0.65, -0.27, -0.03, -0.38, 1.00, 0.45, -0.01, 0.04, 0.72 }, .matrix2 = .{ 0.60, -0.14, -0.08, -0.46, 1.27, 0.21, -0.07, 0.15, 0.58 } };
    const phone = Profile{ .illuminant1 = 17, .illuminant2 = 21, .matrix1 = .{ 1.3125, -0.6664, -0.2369, -0.4401, 1.4986, -0.0341, -0.0448, 0.1467, 0.6391 }, .matrix2 = .{ 0.9663, -0.3877, -0.1342, -0.4061, 1.2983, 0.0852, -0.1001, 0.2105, 0.4738 } };
    break :blk [7]Profile{ p.eos5d4, p.a7iv, p.cameras.get(.r6).matrices.?, p.cameras.get(.zr).matrices.?, q3, gr3, phone };
};

test "blue and violet lamps keep their light on all seven cameras, in Metal as on the CPU" {
    const luminance = @import("import_scene.zig").luminance;
    const w = 256;
    const reds = [_]f32{ 0, 0.05, 0.2, 0.45 };
    const levels = [_]f32{ 1, 0.2, 0.03 };
    const h = reds.len * levels.len;
    const neutral = [3]f64{ 0.5, 1, 0.625 };
    // Each row fades the green of a lamp out, so it starts as an ordinary
    // blue and ends beyond every real colour.
    const samples = try allocator.alloc(sdr.Linear, w * h);
    defer allocator.free(samples);
    for (samples, 0..) |*sample, i| {
        const row = i / w;
        const green = 0.7 * (1 - @as(f32, @floatFromInt(i % w)) / (w - 1));
        for (sample, [3]f32{ reds[row % reds.len], green, 1 }, neutral) |*v, c, n| v.* = 65535 * 0.6 * levels[row / reds.len] * c * @as(f32, @floatCast(n));
    }
    for (lamp_cameras) |profile| {
        const frame = raw.Prepared{
            .model = .{ .a7iv = .compressed },
            .camera_profile = profile,
            .colour = .{ .averages = samples },
            .width = w,
            .height = h,
            .neutral = neutral,
            .baseline = 0,
            .reduced = true,
        };
        var input: [*]f32 = undefined;
        const canvas = sg_preview_prepare(w, h, w, &frame, &input) orelse return unavailable();
        defer sg_preview_release(canvas);
        var strong = d.Settings{ .shadows = -60, .highlights = -60, .contrast = 40, .vibrance = 40, .saturation = 40 };
        strong.glow.count = 1;
        strong.glow.entries[0].amount = 60;
        var local = d.Settings{ .clarity = 60, .dehaze = 40, .texture = 40, .luminance = 40, .chroma = 40, .sharpen = 60 };
        local.mixer[5].luminance = -60;
        for ([_]d.Settings{ .{}, strong, local }, 0..) |edits, k| for ([_]bool{ false, true }) |mono| {
            const options = raw.Settings{ .monochrome = mono, .develop = &edits };
            const expected = try allocator.alloc(Pixel, w * h);
            defer allocator.free(expected);
            try std.testing.expectEqual(0, raw.sg_raw_profile(&frame, if (mono) 2 else 1, expected.ptr, w, h, &options));
            var seconds: f64 = undefined;
            const actual = sg_preview_render(canvas, &options, &seconds) orelse return error.Metal;
            var least: [levels.len]u16 = @splat(65535);
            var before: f64 = 0;
            for (expected, actual[0 .. w * h], 0..) |a, b, i| {
                for (a, b) |x, y| try std.testing.expect(@max(x, y) - @min(x, y) <= @as(u16, if (k == 0) 1 else 8));
                const level = &least[i / w / reds.len];
                // Dehaze may clear the darkest blue that has no red at all.
                if (k != 2 or i / w % reds.len > 1) level.* = @min(level.*, @max(a[0], a[1], a[2]));
                // Fading a lamp's green out must not show an edge.
                const now = luminance(.{ @floatFromInt(a[0]), @floatFromInt(a[1]), @floatFromInt(a[2]) });
                if (k == 0 and i % w != 0) try std.testing.expect(now < 1.06 * before + 4 and now > 0.85 * before - 4);
                before = now;
            }
            // No lamp may go out.
            try std.testing.expect(least[0] > 5000 and least[1] > 1500 and least[2] > 200);
        };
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
        .colour = .{ .storage = wrap(&samples) },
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
    // Texture expands the source beyond the visible rectangle. Changing
    // colour or returning from a fused colour pass must also discard it.
    for ([_]d.Settings{
        .{ .vignette = -20 },
        .{ .texture = 30 },
        .{ .texture = -20 },
        .{ .texture = -20, .contrast = 40 },
        .{},
        .{ .sharpen = 50 },
    }) |edits| {
        const fresh = sg_preview_region(&frame, rect) orelse return error.Metal;
        defer sg_preview_release(fresh);
        const options = raw.Settings{ .develop = &edits };
        var seconds: f64 = undefined;
        const expected = sg_preview_render(fresh, &options, &seconds) orelse return error.Metal;
        const actual = sg_preview_render(section, &options, &seconds) orelse return error.Metal;
        try std.testing.expectEqualSlices(Pixel, expected[0..4], actual[0..4]);
    }
}

test "preview maps signed, above-white and bright yellow colours once into ProPhoto" {
    var samples = [_]sdr.Linear{
        .{ -0.04, 0.04, 0.82 }, .{ 1.3, 0.8, 0 },  .{ 0.04, 0.9, 0.06 },
        .{ 0.02, 0.10, 0.91 },  .{ 1.02, 1, 0.2 }, @splat(0.33),
        @splat(1.15),
    } ++ @as([4096]sdr.Linear, undefined);
    // Yellow at L* 98 to 101, where red runs along its limit.
    for (samples[7..], 0..) |*rgb, i| {
        const hue = std.math.degreesToRadians(88 + 8 * @as(f64, @floatFromInt(i % 256)) / 256);
        const lightness = 98 + 0.2 * @as(f64, @floatFromInt(i / 256));
        const wide = @import("import_scene.zig").fromLab(.{ lightness, 150 * @cos(hue), 150 * @sin(hue) });
        for (rgb, wide) |*v, x| v.* = @floatCast(x);
    }
    var pixels: [*]f32 = undefined;
    const preview = sg_preview_prepare(samples.len, 1, samples.len, null, &pixels) orelse return unavailable();
    defer sg_preview_release(preview);
    @memcpy(@as([*]sdr.Linear, @ptrCast(pixels))[0..samples.len], &samples);
    var seconds: f64 = undefined;
    const output = sg_preview_render(preview, &.{}, &seconds) orelse return error.Metal;
    for (samples, output[0..samples.len]) |rgb, pixel| {
        for (gamut.deliver(rgb), pixel[0..3]) |value, code| {
            try std.testing.expectApproxEqAbs(value, sdr.tables().decode[code], 0.00015);
        }
    }
}

// RELEASE GUARD for masks. Do not skip or loosen either test.
// Luminance noise reduction is left out on purpose. It measures the noise of the
// whole picture, masks included, and moves pixels outside by up to 12 in 65,535.
const Guard = struct {
    const m = @import("masks.zig");
    const Route = enum { rgb, colour, monochrome, canvas_rgb, canvas_colour, canvas_monochrome };

    frame: raw.Prepared,
    finished: []Pixel,
    canvas: *Preview,
    finished_canvas: *Preview,

    // Same pixel positions as a RAW frame and as a finished picture.
    fn init(w: usize, h: usize) !Guard {
        // The GPU reads these in place, so they start on a page.
        const samples = try allocator.alloc(sdr.Linear, w * h);
        errdefer allocator.free(samples);
        const finished = try allocator.alloc(Pixel, w * h);
        errdefer allocator.free(finished);
        for (samples, finished, 0..) |*sample, *pixel, i| {
            const x = i % w;
            const y = i / w;
            const rgb = [3]u16{ @intCast(300 + x * 56000 / w + y * 2300 / h), @intCast(200 + (x * 131 + y * 811) % 60000), @intCast(500 + (y * 907 + x * 53) % 50000) };
            pixel.* = rgb ++ [1]u16{65535};
            for (sample, rgb) |*v, c| v.* = @floatFromInt(c);
        }
        return .{ .finished = finished, .canvas = undefined, .finished_canvas = undefined, .frame = .{
            .model = .{ .a7iv = .compressed },
            .camera_profile = @import("camera_profiles.zig").a7iv,
            .colour = .{ .averages = samples },
            .width = w,
            .height = h,
            .neutral = .{ 0.5, 1, 0.625 },
            .baseline = 0,
            .reduced = true,
        } };
    }

    // Separate from init, since the canvas keeps a pointer to the frame.
    fn prepare(self: *Guard) !void {
        var input: [*]f32 = undefined;
        const f = &self.frame;
        self.canvas = sg_preview_prepare(f.width, f.height, f.width, f, &input) orelse return unavailable();
        errdefer sg_preview_release(self.canvas);
        self.finished_canvas = sg_preview_prepare(f.width, f.height, f.width, null, &input) orelse return error.Metal;
        for (self.finished, 0..) |pixel, i| {
            for (pixel[0..3], input[3 * i ..][0..3]) |code, *v| v.* = @floatCast(sdr.tables().decode[code]);
        }
    }

    fn release(self: *Guard) void {
        sg_preview_release(self.canvas);
        sg_preview_release(self.finished_canvas);
    }

    fn deinit(self: *Guard) void {
        allocator.free(self.frame.colour.averages);
        allocator.free(self.finished);
    }

    fn draw(self: *Guard, route: Route, ev: f64, edits: d.Settings, masks: ?*m.Set, out: []Pixel) !void {
        const w = self.frame.width;
        const h = self.frame.height;
        var settings = edits;
        settings.masks = masks;
        const plain = std.meta.eql(settings, d.Settings{});
        const options = raw.Settings{ .monochrome = route == .canvas_monochrome, .exposure_ev = ev, .develop = if (plain) null else &settings };
        switch (route) {
            .rgb => try std.testing.expectEqual(0, @import("rgb_develop.zig").sg_rgb_look(self.finished.ptr, w, h, w, &.{ .exposure_ev = ev, .develop = &settings }, out.ptr, w, h)),
            .colour, .monochrome => try std.testing.expectEqual(0, raw.sg_raw_profile(&self.frame, if (route == .colour) 1 else 2, out.ptr, w, h, &options)),
            .canvas_rgb, .canvas_colour, .canvas_monochrome => {
                var seconds: f64 = undefined;
                @memcpy(out, (sg_preview_render(if (route == .canvas_rgb) self.finished_canvas else self.canvas, &options, &seconds) orelse return error.Metal)[0 .. w * h]);
            },
        }
    }
};

test "a mask that changes nothing leaves every pixel, and any other leaves all pixels outside its area" {
    const w = 96;
    const h = 64;
    const m = Guard.m;
    var guard = try Guard.init(w, h);
    defer guard.deinit();
    try guard.prepare();
    defer guard.release();
    // The left third stays outside. A mask without edits covers the whole picture.
    const part = m.Component{ .shape = .{ .linear = .{ .start = .{ 1, 0 }, .end = .{ 0.4, 0 } } } };
    const whole = m.Component{ .shape = .{ .linear = .{ .start = .{ 1, 0 }, .end = .{ 0, 0 } } } };
    var idle = try m.Set.init(&.{ .{ .components = &.{whole} }, .{ .components = &.{}, .invert = true, .edits = .{ .exposure = 2 } } });
    defer idle.deinit();
    try std.testing.expect(!@import("mask_edit.zig").sg_masks_active(&idle));
    var set = try m.Set.init(&.{ .{ .components = &.{whole} }, .{ .components = &.{part}, .edits = .{ .exposure = 1.5, .temperature = 40, .contrast = 30, .highlights = -60, .shadows = 40, .whites = 20, .texture = 40, .clarity = 40, .dehaze = 30, .saturation = 40, .sharpness = 50 } } });
    defer set.deinit();
    try std.testing.expect(@import("mask_edit.zig").sg_masks_active(&set));

    const sharp = d.Settings{ .contrast = 25, .whites = 20, .blacks = -15, .vibrance = 30, .saturation = 10, .vignette = -20, .grain = 20 };
    var nearby = sharp;
    nearby.highlights = -40;
    nearby.shadows = 30;
    nearby.texture = 20;
    nearby.clarity = 20;
    nearby.dehaze = 15;
    nearby.luminance = 20;
    nearby.sharpen = 40;
    for ([_]d.Settings{ .{}, sharp, nearby }, 0..) |edits, n| for (std.enums.values(Guard.Route)) |route| {
        var pictures: [3][w * h]Pixel = undefined;
        for (&pictures, [_]?*m.Set{ null, &idle, &set }) |*picture, masks| try guard.draw(route, 0, edits, masks, picture);
        try std.testing.expectEqualSlices(Pixel, &pictures[0], &pictures[1]);
        for (0..h) |y| {
            const row = y * w;
            // The other filters reach across the edge of a mask. The next test has room for them.
            if (n < 2) try std.testing.expectEqualSlices(Pixel, pictures[0][row..][0 .. w / 3], pictures[2][row..][0 .. w / 3]);
            try std.testing.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(pictures[0][row + w / 2 ..][0 .. w / 2]), std.mem.sliceAsBytes(pictures[2][row + w / 2 ..][0 .. w / 2])));
        }
    };
}

test "a mask leaves the far side of the picture alone under every filter that reads its surroundings" {
    const w = 1024;
    const h = 64;
    const m = Guard.m;
    var guard = try Guard.init(w, h);
    defer guard.deinit();
    try guard.prepare();
    defer guard.release();
    const edge = m.Component{ .shape = .{ .linear = .{ .start = .{ 1, 0 }, .end = .{ 0.95, 0 } } } };
    var set = try m.Set.init(&.{.{ .components = &.{edge}, .edits = .{ .exposure = 1.5, .temperature = 40, .contrast = 30, .whites = 20, .blacks = 20, .saturation = 40 } }});
    defer set.deinit();
    const pictures = try allocator.alloc(Pixel, 2 * w * h);
    defer allocator.free(pictures);
    inline for (.{ "highlights", "shadows", "texture", "clarity", "dehaze", "sharpen" }) |name| for (std.enums.values(Guard.Route)) |route| {
        var edits = d.Settings{ .contrast = 20 };
        @field(edits, name) = 50;
        try guard.draw(route, 0, edits, null, pictures[0 .. w * h]);
        try guard.draw(route, 0, edits, &set, pictures[w * h ..]);
        for (0..h) |y| {
            const row = y * w;
            // Clarity reaches furthest, 0.46 of the frame: three passes of a 0.16 surround.
            try std.testing.expectEqualSlices(Pixel, pictures[row..][0 .. w / 3], pictures[w * h + row ..][0 .. w / 3]);
        }
    };
}

test "Saturation in a gradient and on the photo agrees with the Zig reference within one code" {
    const m = @import("masks.zig");
    const source = [_]Pixel{
        .{ 46544, 32956, 26059, 65535 }, .{ 51000, 38000, 16670, 65535 },
        .{ 40700, 35800, 27000, 65535 }, .{ 24000, 24000, 24000, 65535 },
    };
    const w = source.len;
    var input: [*]f32 = undefined;
    const preview = sg_preview_prepare(w, 1, w, null, &input) orelse return unavailable();
    defer sg_preview_release(preview);
    try std.testing.expect(sg_preview_decode(input, &source, w, 1));
    const fade = m.Component{ .shape = .{ .linear = .{ .start = .{ 0, 0 }, .end = .{ 1, 0 } } } };
    var set = try m.Set.init(&.{.{ .components = &.{fade}, .edits = .{ .saturation = 40 } }});
    defer set.deinit();
    for ([_]f32{ -100, -30, 0, 40, 100 }) |amount| for ([_]?*m.Set{ null, &set }) |mask| {
        const edits = d.Settings{ .saturation = amount, .masks = mask };
        var copy: [w * 3]f32 = undefined;
        @memcpy(&copy, input[0 .. w * 3]);
        var picture = d.Picture{ .width = w, .height = 1, .full_long_edge = w, .pixels = &copy };
        try d.apply(&picture, edits, std.testing.allocator);
        var seconds: f64 = undefined;
        const output = sg_preview_render(preview, &.{ .develop = &edits }, &seconds) orelse return error.Metal;
        // The readback uses ProPhoto gamut mapping, including when blue goes negative.
        for (picture.rows(0, 1), output[0..w]) |rgb, actual| {
            for (sdr.deliveryCodes(rgb, true), actual) |x, y| try std.testing.expect(@max(x, y) - @min(x, y) <= 1);
        }
    };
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

test "raised Whites and an inverted gradient match between preview and export" {
    const w = 300;
    const h = 40;
    const m = @import("masks.zig");
    var input: [*]f32 = undefined;
    const preview = sg_preview_prepare(w, h, w, null, &input) orelse return unavailable();
    defer sg_preview_release(preview);
    const pixels = input[0 .. w * h * 3];
    for (0..w * h) |i| {
        const x = @as(f32, @floatFromInt(i % w)) / w;
        pixels[i * 3 ..][0..3].* = .{ x, 1.1 * x * x, 0.02 + 0.03 * @as(f32, @floatFromInt(i / w)) };
    }
    const across = m.Component{ .invert = true, .shape = .{ .linear = .{ .start = .{ 0.2, 0 }, .end = .{ 0.8, 0.02 } } } };
    var set = try m.Set.init(&.{ .{ .components = &.{across}, .edits = .{ .whites = 80 } }, .{ .components = &.{.{ .shape = across.shape }}, .edits = .{ .whites = -50, .blacks = 20 } } });
    defer set.deinit();
    for ([_]f32{ 0, 30 }) |whites| {
        const edits = d.Settings{ .whites = whites, .masks = &set };
        var copy: [w * h * 3]f32 = undefined;
        @memcpy(&copy, pixels);
        var picture = d.Picture{ .width = w, .height = h, .full_long_edge = w, .pixels = &copy };
        try d.apply(&picture, edits, std.testing.allocator);
        var seconds: f64 = undefined;
        const out = sg_preview_render(preview, &.{ .develop = &edits }, &seconds) orelse return error.Metal;
        for (picture.rows(0, h), 0..) |rgb, i| for (gamut.deliver(rgb), 0..) |v, c|
            try std.testing.expectApproxEqAbs(@as(f64, std.math.clamp(v, 0, 1)), sdr.tables().decode[out[i][c]], 0.00015);
    }
}

test "a mask at full strength does what the slider for the whole photo does" {
    const w = 96;
    const h = 64;
    const m = Guard.m;
    var guard = try Guard.init(w, h);
    defer guard.deinit();
    try guard.prepare();
    defer guard.release();
    const linear = &sdr.tables().decode;
    // One even mask, and one that fades out beyond the left half. Only the second
    // needs the curve for each pixel instead of a table for the whole photo.
    const even = m.Component{ .shape = .{ .linear = .{ .start = .{ 1, 0 }, .end = .{ 2, 0 } } } };
    const fading = m.Component{ .shape = .{ .linear = .{ .start = .{ 0.5, 0 }, .end = .{ 0.9, 0 } } } };
    inline for (.{ "exposure", "contrast", "whites", "blacks", "highlights", "shadows", "saturation" }) |name| {
        const exposure = comptime std.mem.eql(u8, name, "exposure");
        // These read their surroundings, so a mask that fades gives them others.
        const nearby = comptime std.mem.eql(u8, name, "highlights") or std.mem.eql(u8, name, "shadows");
        for ([_]f32{ -40, 40 }) |change| for ([_]m.Component{ even, fading }) |shape| for (std.enums.values(Guard.Route)) |route| {
            if (nearby and shape.shape.linear.start[0] != 1) continue;
            // Raising Whites follows its own curve in a mask. See develop_tone.zig.
            if (change > 0 and comptime std.mem.eql(u8, name, "whites")) continue;
            var edits = m.Edits{};
            @field(edits, name) = if (exposure) change / 20 else change;
            var set = try m.Set.init(&.{.{ .components = &.{shape}, .edits = edits }});
            defer set.deinit();
            var base = d.Settings{};
            var whole = base;
            if (!exposure) {
                @field(base, name) = 10;
                @field(whole, name) = 10 + change;
            }
            var pictures: [2][w * h]Pixel = undefined;
            try guard.draw(route, if (exposure) change / 20 else 0, whole, null, &pictures[0]);
            try guard.draw(route, 0, base, &set, &pictures[1]);
            for (0..h) |y| for (pictures[0][y * w ..][0 .. w / 2 - 1], pictures[1][y * w ..][0 .. w / 2 - 1]) |slider, mask| {
                for (slider[0..3], mask[0..3]) |a, b| {
                    if (exposure and route != .rgb and route != .canvas_rgb) {
                        // On the canvas the slider's gain is part of the camera matrix, worked out on the CPU, and the mask's is exp2 on
                        // the GPU. Metal lets that differ in its last bits from one GPU to the next. Export works out both on the CPU.
                        const apart = @max(a, b) - @min(a, b);
                        try std.testing.expect(apart <= @as(u16, if (route == .canvas_colour or route == .canvas_monochrome) 2 else 0));
                        continue;
                    }
                    std.testing.expectApproxEqAbs(linear[a], linear[b], 0.00025) catch |err| {
                        std.debug.print("{s} {d} on {t}, even {}\n", .{ name, change, route, shape.shape.linear.start[0] == 1 });
                        return err;
                    };
                }
            };
        };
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
    const cached = sg_preview_prepare(w, w, 2048, &frame, &input) orelse return unavailable();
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
        const fresh = sg_preview_prepare(w, w, 2048, &frame, &input) orelse return error.Metal;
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
        .colour = .{ .storage = wrap(samples) },
        .width = w,
        .height = h,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
    };
    const output = try allocator.alloc(sdr.Linear, w * h);
    defer allocator.free(output);
    var expected: [w * h]sdr.Linear = undefined;
    // The feather crosses the 256-row boundary of the native Metal pass.
    const m = @import("masks.zig");
    var mask = try m.Set.init(&.{.{ .components = &.{.{ .shape = .{ .linear = .{ .start = .{ 0, 0.9 }, .end = .{ 0, 1 } } } }}, .edits = .{ .exposure = -1 } }});
    defer mask.deinit();
    for ([_]?*m.Set{ null, &mask }) |set| for (std.enums.values(@TypeOf(frame.rotation))) |rotation| {
        const options = raw.Settings{ .exposure_ev = 0.75, .develop = &.{ .masks = set } };
        frame.rotation = rotation;
        try std.testing.expectEqual(0, raw.sg_raw_profile_linear(&frame, 1, &expected, expected.len * 3, &options));
        try profileNative(&frame, options, output);
        for (expected, output) |a, b| {
            for (a, b) |x, y| try std.testing.expectApproxEqAbs(x, y, 0.00002);
        }
        // A crop still samples the gradient at its full-photo coordinates.
        const crop = region.Rect{ .x = 1, .y = 238, .width = 5, .height = 19 };
        try profileRect(&frame, options, output[0 .. crop.width * crop.height], crop, false);
        for (0..crop.height) |y| for (0..crop.width) |x| {
            const pixel = expected[(y + crop.y) * w + x + crop.x];
            for (pixel, output[y * crop.width + x]) |a, b| try std.testing.expectApproxEqAbs(a, b, 0.00002);
        };
    };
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

test "live pressure and erase cross partial tiles and replay through the same Fit and native selection" {
    if (!sg_metal_available()) return error.SkipZigTest;
    const b = @import("brush.zig");
    const m = @import("masks.zig");
    const w = 289;
    const h = 141;
    const guide = try allocator.alloc([4]u8, w * h);
    defer allocator.free(guide);
    for (guide, 0..) |*v, i| v.* = if (i % w < 128) .{ 220, 60, 50, 255 } else .{ 50, 60, 220, 255 };
    const live = try b.Canvas.init(w, h, guide.ptr);
    defer live.deinit();
    const replay = try b.Canvas.init(w, h, guide.ptr);
    defer replay.deinit();
    var points: [35]b.Point = undefined;
    for (&points, 0..) |*p, i| p.* = .{ .x = @as(f32, @floatFromInt(8 + i * 8)) / w, .y = 0.5, .pressure = if (i % 3 == 0) 1 else 0.6 };
    const erase = [_]b.Point{ .{ .x = 120.5 / 289.0, .y = 0.5, .pressure = 0.5 }, .{ .x = 132.5 / 289.0, .y = 0.5, .pressure = 0.3 } };
    const paint = b.Settings{ .radius = 48.0 / 289.0, .feather = 0.5, .flow = 0.8 };
    const rubber = b.Settings{ .radius = 22.0 / 289.0, .feather = 0.3, .flow = -0.4, .follow = 1 };
    try live.paint(1, paint, points[0..1], true);
    for (1..points.len) |i| {
        try live.paint(1, paint, points[i - 1 .. i + 1], false);
        try live.submit();
    }
    try live.paint(2, rubber, erase[0..1], true);
    try live.submit();
    try live.paint(2, rubber, &erase, false);
    try live.submit();
    try replay.paint(1, paint, &points, true);
    try replay.paint(2, rubber, &erase, true);
    try replay.submit();
    try std.testing.expectEqualSlices(u16, live.pixels, replay.pixels);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), @as(f32, @floatFromInt(live.pixels[70 * w + 120])) / 65535, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), @as(f32, @floatFromInt(live.pixels[70 * w + 136])) / 65535, 0.0001);

    var input: [*]f32 = undefined;
    const preview = sg_preview_prepare(w, h, w, null, &input) orelse return error.Metal;
    defer sg_preview_release(preview);
    const source = try allocator.alloc(Pixel, w * h);
    defer allocator.free(source);
    @memset(source, .{ 36000, 36000, 36000, 65535 });
    try std.testing.expect(sg_preview_decode(input, source.ptr, w, h));
    const out = try allocator.alloc(Pixel, w * h);
    defer allocator.free(out);
    const key = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const part = m.Component{ .shape = .{ .brush = key } };
    const cut = m.Component{ .shape = .{ .brush = key }, .combine = .subtract, .invert = true };
    const gradient = m.Component{ .shape = .{ .linear = .{ .start = .{ 1, 0 }, .end = .{ 2, 0 } } } };
    for ([_][]const m.Component{ &.{part}, &.{ gradient, cut } }) |parts| {
        var set = try m.Set.init(&.{.{ .components = parts, .edits = .{ .exposure = -1.5 } }});
        defer set.deinit();
        set.orientation = 6;
        try set.brushes.put(set.owner.allocator(), try b.head(key), &live);
        for ([_]d.Settings{ .{}, .{ .edge = 103, .turns = 1, .crop = .{ 0.08, 0.1, 0.94, 0.91 }, .vertical = 5 } }) |initial| {
            var s = initial;
            s.masks = &set;
            const plan = try geometry.Plan.init(w, h, s);
            var seconds: f64 = undefined;
            const actual = sg_preview_render(preview, &.{ .develop = &s }, &seconds) orelse return error.Metal;
            try std.testing.expectEqual(0, rgb_source.sg_rgb_look(source.ptr, w, h, w, &.{ .develop = &s }, out.ptr, plan.width, plan.height));
            for (out[0 .. plan.width * plan.height], actual[0 .. plan.width * plan.height]) |a, c| {
                for (a[0..3], c[0..3]) |x, y| try std.testing.expect(@abs(greyCode(x) - greyCode(y)) <= 1);
            }
            try std.testing.expectApproxEqAbs(@as(f32, 0.6), set.frame.layers[0].coverage(70 * w + 120), 0.0001);
        }
    }
}

fn greyCode(code: u16) i32 {
    const x = sdr.tables().decode[code];
    return @intFromFloat(@round(255 * (if (x < 0.0031308) 12.92 * x else 1.055 * std.math.pow(f64, x, 1.0 / 2.4) - 0.055)));
}

test "live brush matches a full redraw after every random stroke across tile seams and mask sliders" {
    if (!sg_metal_available()) return error.SkipZigTest;
    const b = @import("brush.zig");
    const m = @import("masks.zig");
    const w = 391;
    const h = 259;
    var random = std.Random.DefaultPrng.init(93478);
    const rng = random.random();
    var input: [*]f32 = undefined;
    const live = sg_preview_prepare(w, h, w, null, &input) orelse return error.Metal;
    defer sg_preview_release(live);
    var reference: [*]f32 = undefined;
    const full = sg_preview_prepare(w, h, w, null, &reference) orelse return error.Metal;
    defer sg_preview_release(full);
    for (input[0 .. w * h * 3]) |*v| v.* = rng.float(f32);
    @memcpy(reference[0 .. w * h * 3], input[0 .. w * h * 3]);
    const fields = @typeInfo(m.Edits).@"struct".field_names;
    var amounts: [fields.len]m.Edits = @splat(.{});
    inline for (fields, &amounts) |field, *edits| @field(edits, field) = if (comptime std.mem.eql(u8, field, "exposure")) -2 else 78;
    const mixed = [_]m.Edits{
        .{ .clarity = -72 },
        .{ .exposure = -1, .texture = 56, .sharpness = 87 },
        .{ .exposure = 1, .highlights = -50 },
        .{ .temperature = -42, .dehaze = 40, .clarity = -60 },
        .{ .exposure = 2, .noise = 80 },
    };
    const cases = amounts ++ mixed;
    const part = m.Component{ .shape = .{ .brush = "0000000000000000000000000000000000000000000000000000000000000000" } };
    for (cases, 0..) |edits, case| {
        var brush = try b.Canvas.init(w, h, null);
        defer brush.deinit();
        var dirty: Region = .{};
        brush.dirty = &dirty;
        var set = try m.Set.init(&.{.{ .components = &.{part}, .edits = edits }});
        defer set.deinit();
        try set.brushes.put(set.owner.allocator(), @import("brush_stroke.zig").pending, &brush);
        for ([_]usize{ 0, 173, 0, 0 }, 0..) |edge, zoom| {
            var settings = d.Settings{ .masks = &set, .edge = edge, .radius = 3 };
            if (zoom == 3) {
                settings.grain, settings.grain_type = .{ 40, 3 };
                settings.film_grain = film_grain.sg_film_grain("b3", 100);
            }
            if (zoom == 2) settings.glow = .{ .count = 2, .entries = .{ .{ .amount = 60 }, .{ .style = .diffusion, .amount = 40 }, .{}, .{}, .{} } };
            if (case >= fields.len and zoom == 1) settings.upright = .{ 1, 0.03, 0, -0.02, 1, 0, 0.09, 0.14, 1 };
            const size = try geometry.dimensions(w, h, settings);
            const options = raw.Settings{ .develop = &settings };
            var seconds: f64 = undefined;
            for (0..5) |stroke| {
                const x = if (stroke == 0) 128.0 / 391.0 else rng.float(f32);
                const y = if (stroke == 0) 128.0 / 259.0 else rng.float(f32);
                const points = [_]b.Point{
                    .{ .x = x, .y = y, .pressure = 1 },
                    .{ .x = @min(1, x + rng.float(f32) / 8), .y = @min(1, y + 0.03), .pressure = rng.float(f32) },
                };
                try brush.paint(@intCast(1 + stroke + zoom * 5), .{ .radius = 0.065, .flow = if (stroke == 3) -0.7 else 0.8, .feather = 0.55 }, &points, true);
                try brush.submit();
                set.invalidate();
                var patch: Region = .{};
                try live.render(options, &seconds, null, if (stroke == 0) null else &patch);
                full.previous = null;
                try full.render(options, &seconds, null, null);
                const n = size[0] * size[1];
                if (!std.mem.eql(Pixel, full.output[0..n], live.output[0..n])) {
                    std.debug.print("brush case {d} edge {d} stroke {d} patch {any}\n", .{ case, edge, stroke, patch });
                    return error.PixelMismatch;
                }
                if (case < fields.len and stroke != 0 and zoom != 2) try std.testing.expect(patch.right > patch.x and patch.right - patch.x < size[0]);
            }
        }
    }
}

test "native sharpening matches the full RAW across a section boundary" {
    if (!sg_metal_available()) return error.SkipZigTest;
    const w = 173;
    const h = 89;
    const samples = try allocator.alloc([3]u16, w * h);
    defer allocator.free(samples);
    for (samples, 0..) |*pixel, i| {
        const v: u16 = @intCast(3000 + i * 59 % 22000);
        pixel.* = .{ v / 2, v, v / 2 };
    }
    const frame = raw.Prepared{ .meter = .{ .bright = 0.5, .dark = 0.03 }, .model = .{ .a7iv = .compressed }, .camera_profile = @import("camera_profiles.zig").a7iv, .colour = .{ .storage = wrap(samples) }, .width = w, .height = h, .rotation = .right, .neutral = .{ 0.5, 1, 0.625 }, .baseline = 0 };
    var full = d.Picture{ .width = w, .height = h, .full_long_edge = w, .pixels = try allocator.alloc(f32, w * h * 3) };
    defer allocator.free(full.pixels);
    for ([_]f32{ 0.5, 3 }) |radius| {
        const s = d.Settings{ .sharpen = 85, .radius = radius };
        const options = raw.Settings{ .develop = &s };
        try profileNative(&frame, options, full.rows(0, h));
        try d.apply(&full, s, allocator);
        for ([_]usize{ 0, 43, w - 43 }) |x| {
            const rect = region.Rect{ .x = x, .y = 17, .width = 43, .height = 53 };
            const r = rect.expanded(.{ w, h }, region.support(s));
            var pic = d.Picture{ .width = r.width, .height = r.height, .full_long_edge = w, .canvas = .{ w, h }, .origin = .{ r.x, r.y }, .pixels = try allocator.alloc(f32, r.width * r.height * 3) };
            defer allocator.free(pic.pixels);
            _ = try nativeScene(&pic, s, .{ .frame = &frame, .settings = options });
            for (rect.y..rect.y + rect.height) |y| {
                const actual = pic.rows(y - r.y, y - r.y + 1)[x - r.x ..][0..rect.width];
                for (actual, full.rows(y, y + 1)[x..][0..rect.width]) |a, b|
                    for (a, b) |u, v| try std.testing.expectApproxEqAbs(v, u, 0.0001);
            }
        }
    }
}

test "native Texture preserves the overlap through a wrap and a short last band" {
    if (!sg_metal_available()) return error.SkipZigTest;
    const w = 73;
    const h = 845;
    const plane = try allocator.alloc(f32, w * h * 3);
    defer allocator.free(plane);
    var pic = d.Picture{ .width = w, .height = h, .full_long_edge = h, .pixels = plane };
    const expected = try allocator.alloc(f32, plane.len);
    defer allocator.free(expected);
    var reference = pic;
    reference.pixels = expected;
    const m = @import("masks.zig");
    const across = m.Component{ .shape = .{ .linear = .{ .start = .{ 0.2, 0 }, .end = .{ 0.8, 0.02 } } } };
    var set = try m.Set.init(&.{.{ .components = &.{across}, .edits = .{ .whites = 35, .shadows = 40 } }});
    defer set.deinit();
    for ([_]d.Settings{
        .{ .texture = 60 },
        .{ .texture = 60, .contrast = 30, .highlights = -40, .masks = &set, .clarity = 25 },
    }) |s| {
        for (pic.rows(0, h), 0..) |*pixel, i| {
            const v = @as(f32, @floatFromInt(i * 59 % 283)) / 283;
            pixel.* = .{ v, 1 - v, v * v };
        }
        @memcpy(expected, plane);
        try d.apply(&reference, s, allocator);
        _ = try nativeScene(&pic, s, null);
        const tolerance: f32 = if (s.masks == null) 0.00001 else 0.00015;
        for (plane, expected) |x, y| try std.testing.expectApproxEqAbs(y, x, tolerance);
    }
}

test "ProRAW gain follows sensor coordinates through Metal, masks and saved rotations" {
    if (!sg_metal_available()) return error.SkipZigTest;
    const t = std.testing;
    const w = 12;
    const h = 8;
    const samples = try allocator.alloc([3]u16, w * h);
    defer allocator.free(samples);
    const output = try allocator.alloc(sdr.Linear, w * h);
    defer allocator.free(output);
    for (samples, 0..) |*rgb, i| rgb.* = .{ @intCast(12000 + i * 200), @intCast(i * 500), 33000 };
    const field = try @import("iphone_profile.zig").testProfile(true);
    defer field.deinit(t.allocator);
    for (@constCast(field.colour_grid), 0..) |*v, i| v.* = 0.5 + @as(f32, @floatFromInt(i / 257)) / 192;
    const identity = [9]f64{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    var frame = raw.Prepared{
        .model = .{ .iphone = .{ .model = @import("dcp_neutral.zig").iphone_models[0], .analog = @splat(1), .first = identity, .second = identity, .sites = &.{}, .embedded = field } },
        .colour = .{ .storage = wrap(samples) },
        .width = w,
        .height = h,
        .neutral = @splat(1),
        .baseline = 0.25,
    };
    const m = @import("masks.zig");
    var mask = try m.Set.init(&.{.{ .components = &.{.{ .shape = .{ .linear = .{ .start = .{ 0, 0 }, .end = .{ 0, 1 } } } }}, .edits = .{ .exposure = -1 } }});
    defer mask.deinit();
    for (std.enums.values(@TypeOf(frame.rotation))) |rotation| {
        frame.rotation = rotation;
        var small: ?*raw.Prepared = null;
        try t.expectEqual(0, raw.sg_raw_reduce(&frame, w / 2, h / 2, &small));
        defer raw.sg_raw_release(small);
        var input: [*]f32 = undefined;
        const canvas = sg_preview_prepare(w / 2, h / 2, w, small, &input) orelse return error.Metal;
        defer sg_preview_release(canvas);
        for ([_]raw.Settings{ .{}, .{ .exposure_ev = 1.5, .develop = &.{ .masks = &mask } } }) |options| {
            var expected: [w * h]sdr.Linear = undefined;
            try t.expectEqual(0, raw.sg_raw_profile_linear(&frame, 1, &expected, expected.len * 3, &options));
            try profileNative(&frame, options, output);
            for (expected, output) |a, b| for (a, b) |x, y| try t.expectApproxEqAbs(x, y, 0.00003);
            var pixels: [w * h / 4]Pixel = undefined;
            try t.expectEqual(0, raw.sg_raw_profile(small.?, 1, &pixels, w / 2, h / 2, &options));
            var seconds: f64 = 0;
            const drawn = sg_preview_render(canvas, &options, &seconds) orelse return error.Metal;
            for (pixels, drawn[0..pixels.len]) |a, b| for (a, b) |x, y| try t.expect(@max(x, y) - @min(x, y) <= 2);
        }
    }
}

test "live colour noise uses the same sensor neighbourhood and guide as the whole photo" {
    const w = 387;
    const h = 309;
    const samples = try allocator.alloc([3]u16, w * h);
    defer allocator.free(samples);
    for (samples, 0..) |*pixel, i| {
        const green: u16 = @intCast(500 + i * 37 % 2800);
        pixel.* = .{ green, green, green / 2 };
    }
    const white = [3]f64{ 0.5, 1, 0.625 };
    const model = @import("raw_noise.zig").Model{ .a = @splat(0.01), .b = @splat(0.0004) };
    const shadow = @import("raw_shadows.zig");
    const cols = comptime shadow.extent(w);
    var cells: [cols * shadow.extent(h)]shadow.Cell = undefined;
    for (&cells, 0..) |*cell, i| {
        cell.* = if (i % cols < 11 or i / cols < 8) .{ 300, 600, 375, 0.4 } else .{ 900, 400, 100, 0.4 };
    }
    for ([_]u32{ 800, 51200 }) |iso| {
        var cal = chroma.Calibration.init(model, .{ 0.42, 0.84, -0.08 }, white, iso).?;
        if (iso == 51200) try shadow.finish(allocator, .{ .cells = &cells, .cols = cols }, &cal, w, h);
        defer allocator.free(cal.shadows);
        const frame = raw.Prepared{
            .model = .{ .a7iv = .compressed },
            .camera_profile = @import("camera_profiles.zig").a7iv,
            .colour = .{ .storage = wrap(samples) },
            .chroma_calibration = cal,
            .width = h,
            .height = w,
            .rotation = .right,
            .neutral = white,
            .iso = iso,
            .baseline = 0,
        };
        const full = sg_preview_region(&frame, .{ .width = h, .height = w }) orelse return unavailable();
        defer sg_preview_release(full);
        full.noise = .{ .colour = 100, .detail = 50, .smoothness = 100 };
        var seconds: f64 = undefined;
        const expected = sg_preview_render(full, &.{}, &seconds) orelse return error.Metal;
        // The halo starts halfway through a signed cell. Include the
        // partial cells at the sensor edge in the corner views.
        for ([_]region.Rect{
            .{ .x = 82, .y = 211, .width = 54, .height = 41 },
            .{ .x = 0, .y = w - 53, .width = 47, .height = 53 },
            .{ .x = h - 47, .y = 0, .width = 47, .height = 53 },
        }) |rect| {
            const tile = sg_preview_region(&frame, rect) orelse return error.Metal;
            defer sg_preview_release(tile);
            tile.noise = full.noise;
            const actual = sg_preview_render(tile, &.{}, &seconds) orelse return error.Metal;
            for (actual[0 .. rect.width * rect.height], 0..) |pixel, i| {
                const ref = expected[(rect.y + i / rect.width) * h + rect.x + i % rect.width];
                for (pixel, ref) |a, b| try std.testing.expect(@max(a, b) - @min(a, b) <= 1);
            }
        }
    }
}

test "native noise sample keeps all diagonal pairs after grading and rotation" {
    if (!sg_metal_available()) return error.SkipZigTest;
    const w = 391;
    const h = 573;
    const samples = try allocator.alloc([3]u16, w * h);
    defer allocator.free(samples);
    for (samples, 0..) |*pixel, i| pixel.* = .{ @truncate(i * 181), @truncate(i * 373), @truncate(i * 233) };
    const frame = raw.Prepared{
        .model = .{ .a7iv = .compressed },
        .camera_profile = @import("camera_profiles.zig").a7iv,
        .colour = .{ .storage = wrap(samples) },
        .width = w,
        .height = h,
        .rotation = .left,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
    };
    const settings = d.Settings{ .contrast = 45, .whites = 25, .vibrance = 50 };
    const options = raw.Settings{ .develop = &settings, .exposure_ev = 0.75 };
    const rect = region.Rect{ .width = w, .height = h };
    const full = try allocator.alloc(sdr.Linear, w * h);
    defer allocator.free(full);
    const grid = try allocator.alloc(sdr.Linear, 64 * 64);
    defer allocator.free(grid);
    for ([_][]sdr.Linear{ full, grid }, 0..) |pixels, i| {
        var picture = try nativePicture(&frame, rect, h, std.mem.sliceAsBytes(pixels));
        defer sg_metal_release(picture.metal);
        var plan = Plan{ .native = true };
        try picture.colour(&plan, options, settings, 1, false);
        if (i == 0) {
            try colourBands(&picture, &plan, null);
        } else {
            plan.passes[0].noiseGrid();
            var seconds: f64 = 0;
            try picture.submit(&plan, &seconds, null);
        }
    }
    for (0..64) |j| for (0..64) |i| {
        const x = (i | 1) * (w - 1) / 64 + i % 2;
        const y = (j | 1) * (h - 1) / 64 + j % 2;
        try std.testing.expectEqual(full[y * w + x], grid[j * 64 + i]);
    };
}

test "film Soft and Frost match on CPU, Metal and native export, including a return to Colour" {
    if (!sg_metal_available()) return error.SkipZigTest;
    const w = 37;
    const h = 13;
    const samples = try allocator.alloc([3]u16, w * h);
    defer allocator.free(samples);
    for (samples, 0..) |*rgb, i| rgb.* = .{ @truncate(i * 181), @truncate(i * 373), @truncate(i * 233) };
    samples[1] = .{ 65535, 33012, 21005 };
    const frame = raw.Prepared{
        .model = .{ .a7iv = .compressed },
        .camera_profile = @import("camera_profiles.zig").a7iv,
        .colour = .{ .storage = wrap(samples) },
        .width = w,
        .height = h,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
    };
    const output = try allocator.alloc(sdr.Linear, w * h);
    defer allocator.free(output);
    const rgba = try allocator.alloc(Pixel, w * h);
    defer allocator.free(rgba);
    var expected: [w * h]sdr.Linear = undefined;
    const profiles = @import("film_profile.zig");
    var settings = d.Settings{};
    const options = raw.Settings{ .develop = &settings };
    var input: [*]f32 = undefined;
    const averages = try allocator.alloc(sdr.Linear, w * h);
    defer allocator.free(averages);
    for (averages, samples) |*a, b| for (a, b) |*x, y| {
        x.* = @floatFromInt(y);
    };
    var reduced = frame;
    reduced.reduced = true;
    reduced.colour = .{ .averages = averages };
    const live = sg_preview_prepare(w, h, w, &reduced, &input) orelse return unavailable();
    defer sg_preview_release(live);
    var original: [w * h]Pixel = undefined;
    for ([_]?[*:0]const u8{ null, "n1", "b4", "b4", "b4", "b4", null }, 0..) |name, pass| {
        settings = .{};
        if (name) |key| try std.testing.expect(profiles.sg_film_build(key, 0.5, &@splat(15), false, &settings.film));
        defer if (settings.film.table) |t| profiles.sg_film_release(t);
        if (pass >= 2 and pass <= 4) {
            settings.film.strength = 0.5;
            if (pass >= 3) {
                settings.highlights = -80;
                settings.contrast = 35;
            }
            if (pass == 4) {
                settings.glow.count = 1;
                settings.glow.entries[0].amount = 60;
            }
        }
        try std.testing.expectEqual(0, raw.sg_raw_profile_linear(&frame, 1, &expected, expected.len * 3, &options));
        try std.testing.expectEqual(0, raw.sg_raw_profile(&frame, 1, rgba.ptr, w, h, &options));
        if (!settings.film.partialPrint()) {
            try profileNative(&frame, options, output);
            for (expected, output) |a, b| {
                for (a, settings.film.paperColour(b)) |x, y| try std.testing.expectApproxEqAbs(x, y, 5.0 / 65535.0);
            }
        }
        // A partial print cannot be compared before the mix. Compare
        // the complete CPU and banded Metal results through delivery.
        for (expected, rgba) |a, b| {
            for (sdr.deliveryCodes(a, true), b) |x, y| {
                errdefer std.debug.print("export pass {d}: {d} versus {d}\n", .{ pass, x, y });
                try std.testing.expect(@max(x, y) - @min(x, y) <= 5);
            }
        }
        var seconds: f64 = 0;
        const actual = sg_preview_render(live, &options, &seconds) orelse return error.Metal;
        for (rgba, actual[0..rgba.len]) |a, b| {
            for (a, b) |x, y| try std.testing.expect(@max(x, y) - @min(x, y) <= 5);
        }
        if (pass == 0) @memcpy(&original, rgba) else if (name != null) {
            try std.testing.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(&original), std.mem.sliceAsBytes(rgba)));
        } else try std.testing.expectEqualSlices(Pixel, &original, rgba);
    }
}

test "film finished pictures match in a Metal preview and a CPU export" {
    const profiles = @import("film_profile.zig");
    const w = 31;
    const h = 17;
    var pixels: [*]f32 = undefined;
    const preview = sg_preview_prepare(w, h, w, null, &pixels) orelse return unavailable();
    defer sg_preview_release(preview);
    var src: [w * h]Pixel = undefined;
    for (&src, 0..) |*pixel, i| {
        pixel.* = .{ @truncate(337 * i), @truncate(571 * i), @truncate(263 * i), 65535 };
        for (pixel[0..3], 0..) |x, c| pixels[i * 3 + c] = @floatCast(sdr.tables().decode[x]);
    }
    var s = d.Settings{};
    var export_pixels: [w * h]Pixel = undefined;
    const m = @import("masks.zig");
    var mask = try m.Set.init(&.{.{ .components = &.{.{ .shape = .{ .linear = .{ .start = .{ 0, 0 }, .end = .{ 1, 0 } } } }}, .edits = .{ .temperature = 50, .tint = 40, .saturation = 60 } }});
    defer mask.deinit();
    for ([_]?[*:0]const u8{ "n1", "b4", "b1", "b2", null }, 0..) |name, j| {
        s = .{};
        if (j == 2 or j == 3) {
            s.masks = &mask;
            s.grading[0] = .{ .hue = 40, .saturation = 40, .luminance = 0 };
        }
        if (name) |key| try std.testing.expect(profiles.sg_film_build(key, 0, &@splat(if (j == 1) 60 else 0), true, &s.film));
        if (j == 1) {
            s.film.strength = 0.01;
            s.highlights = -80;
        }
        if (j == 2) s.film.strength = 0.5;
        defer if (s.film.table) |t| profiles.sg_film_release(t);
        try std.testing.expectEqual(0, rgb_source.sg_rgb_look(&src, w, h, w, &.{ .develop = &s }, &export_pixels, w, h));
        var seconds: f64 = 0;
        // Use the same direct ProPhoto encoding as the canvas. The
        // generic buffer target applies the camera gamut compression.
        var plan = Plan{};
        defer plan.masks.deinit();
        try plan.masks.encode(s, w, h, .{});
        try preview.colour(&plan, .{ .develop = &s }, s, 1, true);
        plan.passes[plan.count - 1].features |= 1 << 31;
        try preview.submit(&plan, &seconds, null);
        for (export_pixels, preview.output[0 .. w * h], 0..) |a, b, i| {
            for (a, b) |x, y| {
                errdefer std.debug.print("pixel {d}: expected {any}, got {any}\n", .{ i, a, b });
                try std.testing.expect(@max(x, y) - @min(x, y) <= 5);
            }
        }
        const equal = std.mem.eql(u8, std.mem.sliceAsBytes(&src), std.mem.sliceAsBytes(&export_pixels));
        try std.testing.expectEqual(name == null, equal);
    }
}
