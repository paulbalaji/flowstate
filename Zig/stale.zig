//! Stale pixels. A preview keeps work from one edit to the next, and can miss something that an edit has changed.
//! After every edit the preview that has been open all along is compared with one that has seen no other.
//! First come fixed steps, for what random edits meet too rarely, then random edits.
//! A failure prints what differs, where, and for random edits a short list that still shows it.
//! FLOWSTATE_STALE=5000 makes that many edits in each part, on other seeds. Every release needs it.
//!
//! These guards can go without a pixel changing, so nothing here fails for them:
//! - Vibrance as the start of a change to monochrome, and Calibration as a reason to start again (develop_cache.zig, Preview.render).
//!   Any change before Texture redoes all of the colour.
//! - A section with Glow always redoes its colour (Preview.section). The light it borrows follows from the same controls.
//! - No maps for a photo with masks (Native.matches). The comparison with every other control refuses them, too.
//! - No live maps with grain (Native.drawLive). They come within 1 of 65,535 of the finished picture, whichever control moves.
//! - Rows of Texture only from slot 4 and never for the maps (Plan.spatial). Texture always starts there, and maps start a new plan.
//! - Set.prepare for the same width and another height (masks.zig). A selection belongs to one photo.
//! - The shapes of a mask (sameComponents, masks.zig). No picture compares them, only the red overlay, and mask_edit.zig tests that.
//! - A new revision in Set.invalidate (masks.zig). Only strokes need it, on a selection that the processor has prepared. Strokes on a RAW
//!   or a transparent picture are drawn without a preview (Brush.swift), and a preview on the graphics chip prepares no selection.
const std = @import("std");
const d = @import("develop.zig");
const raw = @import("raw_develop.zig");
const region = @import("region.zig");
const preview = @import("preview.zig");
const masks = @import("masks.zig");
const brush = @import("brush.zig");
const glow = @import("glow.zig");
const geometry = @import("geometry.zig");
const profiles = @import("camera_profiles.zig");
const sample = @import("sample.zig");
const area = @import("rebuilt_area.zig");
const Point = @import("curve.zig").Point;
const allocator = std.heap.page_allocator;
const Pixel = [4]u16;
const Preview = preview.Preview;

// Everything an edit can change, as plain values, so that a step can be repeated without the ones before it.
const State = struct {
    s: d.Settings = .{},
    knots: [4]f32 = @splat(0.5),
    ev: f64 = 0,
    white: ?[2]f64 = null,
    masks: [3]?Mask = @splat(null),
    strokes: u8 = 0,
    view: [2]usize = .{ 40, 30 },
    // The maps for the next drag are prepared while nothing moves. The number picks the drags to try.
    idle: u32 = 0,
    // The drag starts before the maps of the whole photo are finished.
    early: bool = false,
    // The picture at Fit, which lends its light to a section with Glow, is not there yet.
    unlit: bool = false,
};

const Mask = struct {
    at: [2]f32,
    size: [2]f32,
    linear: bool = false,
    painted: bool = false,
    // A second area, taken away from the first.
    cut: ?[2]f32 = null,
    invert: bool = false,
    amount: f32 = 100,
    edits: masks.Edits = .{},
};

// What a render is given beside develop.Settings, and what a preview and the maps keep from one picture to the next.
// A field that isn't listed stops the build here. Say what tries it, then add its name:
// an edit goes into State, Edits.apply and next, a kept result gets a step in one of the tables below.
comptime {
    @setEvalBranchQuota(20000);
    known(raw.Settings, "exposure_ev temperature tint monochrome custom_white develop cancelled");
    known(Preview, "metal input output tables width height edge frame rect source capacity " ++
        "previous rgb_profile grain_keys spatial_slot texture_rows lent edits fit noise");
    known(@typeInfo(@typeInfo(@TypeOf(region.sg_guides_prepare(undefined, undefined, undefined, undefined))).optional.child).pointer.child, "view original saved guides base floor live ready mixed");
    // What the photos below are made of.
    known(Plane, "storage scale area part buffer averages floor pooled");
    // The app tries colour noise of a section's own (StaleChecks.swift, "colour noise"). Anything more needs a step here.
    if (@FieldType(Preview, "noise") != ?@import("clean_mix.zig").Mix) @compileError("A section now draws other noise. Give State a field for it, and a step whose section uses it.");
}

fn known(comptime T: type, comptime names: []const u8) void {
    for (@typeInfo(T).@"struct".field_names) |name| {
        var list = std.mem.tokenizeScalar(u8, names, ' ');
        while (list.next()) |other| {
            if (std.mem.eql(u8, name, other)) break;
        } else @compileError(@typeName(T) ++ "." ++ name ++ " is new. What in stale.zig finds a stale picture when it changes?");
    }
}

const films = @import("film_profile.zig");
var soft = films.Profile{};

const settings = @typeInfo(d.Settings).@"struct".field_names;
const local = @typeInfo(masks.Edits).@"struct".field_names;

fn named(comptime name: []const u8, comptime list: anytype) bool {
    inline for (list) |other| if (std.mem.eql(u8, name, other)) return true;
    return false;
}

fn between(rng: std.Random, low: f32, high: f32) f32 {
    return low + (high - low) * rng.float(f32);
}

fn range(comptime name: []const u8) [2]f32 {
    if (named(name, .{"radius"})) return .{ 0.5, 3 };
    if (named(name, .{"scale"})) return .{ 80, 150 };
    if (named(name, .{"crop_ratio"})) return .{ 0.8, 1.6 };
    if (named(name, .{ "centre_x", "centre_y" })) return .{ 0.4, 0.6 };
    if (named(name, .{ "rotation", "straighten" })) return .{ -6, 6 };
    if (named(name, .{ "vertical", "horizontal", "aspect", "offset_x", "offset_y" })) return .{ -15, 15 };
    if (named(name, .{
        "sharpen", "detail", "masking",   "luminance", "luma_detail", "luma_contrast",       "chroma",        "chroma_detail", "smoothness",
        "grain",   "size",   "roughness", "midpoint",  "feather",     "vignette_highlights", "lens_midpoint", "blending",
    })) return .{ 0, 100 };
    return .{ -100, 100 };
}

// A new setting takes part by itself. One of a new kind does not compile until it says here how an edit changes it.
fn vary(rng: std.Random, s: *d.Settings, comptime name: []const u8) void {
    const value = &@field(s, name);
    value.* = @field(d.Settings{}, name);
    if (rng.uintLessThan(u8, 3) == 0) return;
    const low, const high = comptime range(name);
    switch (@TypeOf(value.*)) {
        bool => value.* = true,
        f32, f64 => value.* = between(rng, low, high),
        [4]f32, [8]f32 => value[rng.uintLessThan(usize, value.len)] = between(rng, low, high),
        [3]f32 => value.* = .{ 20, between(rng, 40, 60), 80 },
        [4]d.Control, [8]d.Control => value[rng.uintLessThan(usize, value.len)] = .{ .hue = between(rng, 0, 100), .saturation = between(rng, 0, 100), .luminance = between(rng, -60, 60) },
        [4]d.Curve => value[rng.uintLessThan(usize, value.len)].count = 3,
        // Crop and Upright.
        [4]f64 => value.* = .{ between(rng, 0, 0.25), between(rng, 0, 0.25), between(rng, 0.75, 1), between(rng, 0.75, 1) },
        [9]f64 => value.* = .{ 1, 0.03, 0, -0.02, 1, 0, 0.09, between(rng, 0, 0.14), 1 },
        usize => value.* = 40 + rng.uintLessThan(usize, 60),
        u32 => value.* = if (comptime named(name, .{"vignette_style"})) 1 + rng.uintLessThan(u32, 3) else rng.uintLessThan(u32, comptime if (named(name, .{"grain_type"}))
            @import("grain.zig").texture_count
        else if (named(name, .{"turns"}))
            4
        else if (named(name, .{"sensor_orientation"}))
            9
        else
            @compileError("Which values can " ++ name ++ " have?")),
        films.Profile => {
            value.* = soft;
            value.strength = between(rng, 0.01, 1);
        },
        @import("grain.zig").Film => value.* = @import("grain.zig").sg_film_grain("n1", between(rng, 1, 100)),
        glow.List => for (value.entries[0 .. 1 + rng.uintLessThan(usize, 3)], 0..) |*entry, style| {
            entry.* = .{ .style = @fromBackingInt(@as(u32, @intCast(style))), .amount = between(rng, 10, 90), .range = between(rng, 0, 100), .direction = 63 };
            value.count += 1;
        },
        @TypeOf(s.calibration) => {
            value.hue[rng.uintLessThan(usize, 3)] = between(rng, -90, 90);
            value.shadow_tint = between(rng, -50, 50);
        },
        ?*masks.Set => value.* = null, // State.masks.
        else => @compileError("How does an edit change " ++ name ++ "?"),
    }
    if (s.sensor_orientation != 0) s.straighten = 0;
}

fn varyMask(rng: std.Random, state: *State) void {
    const slot = &state.masks[rng.uintLessThan(usize, state.masks.len)];
    if (slot.*) |*mask| switch (rng.uintLessThan(u8, 8)) {
        0, 1 => {
            slot.* = null;
            return;
        },
        2 => mask.at = .{ rng.float(f32), rng.float(f32) },
        3 => mask.cut = if (mask.cut == null) .{ rng.float(f32), rng.float(f32) } else null,
        4 => mask.invert = !mask.invert,
        5 => mask.amount = @floatFromInt(rng.uintLessThan(u32, 3) * 60),
        else => {},
    } else slot.* = .{
        .at = .{ rng.float(f32), rng.float(f32) },
        .size = .{ between(rng, 0.1, 0.5), between(rng, 0.1, 0.5) },
        .linear = rng.boolean(),
        .painted = state.strokes != 0 and rng.boolean(),
    };
    const pick = rng.uintLessThan(usize, local.len);
    inline for (local, 0..) |name, i| if (i == pick) {
        const high: f32 = if (comptime named(name, .{"exposure"})) 2 else 90;
        @field(slot.*.?.edits, name) = between(rng, if (comptime named(name, .{"sharpness"})) 0 else -high, high);
    };
}

fn paint(rng: std.Random, state: *State) void {
    if (state.strokes == 20) return;
    state.strokes += 1;
    if (state.masks[0]) |*mask| {
        mask.painted = true;
    } else state.masks[0] = .{ .at = @splat(0.5), .size = @splat(0.3), .painted = true, .edits = if (rng.boolean()) .{ .exposure = between(rng, -2, 2) } else .{ .texture = between(rng, -90, 90) } };
}

fn next(rng: std.Random, history: []const State) State {
    var state = history[history.len - 1];
    state.idle = 0;
    state.early = false;
    // One stroke follows another.
    if (history.len > 1 and state.strokes > history[history.len - 2].strokes and rng.uintLessThan(u8, 3) != 0) {
        paint(rng, &state);
        return state;
    }
    // A drag that can use the maps.
    for (history[history.len -| 5..]) |old| if (old.idle != 0 and rng.boolean()) {
        const drags = .{ "highlights", "shadows", "texture", "clarity", "dehaze", "luminance", "chroma", "sharpen", "lens_amount" };
        const pick = rng.uintLessThan(usize, drags.len);
        inline for (drags, 0..) |name, i| if (i == pick) vary(rng, &state.s, name);
        return state;
    };
    const before = history[history.len - 1 - rng.uintLessThan(usize, @min(8, history.len))];
    // One control as a rule. A preset or Sync moves several.
    const count: usize = if (rng.uintLessThan(u8, 4) == 0) 2 else 1;
    for (0..count) |_| switch (rng.uintLessThan(u8, 32)) {
        0, 1 => state = before, // Undo.
        2 => { // Paste some of another edit.
            state.masks = before.masks;
            state.ev = before.ev;
            inline for (.{ "texture", "sharpen", "vibrance", "glow", "clarity", "curves" }) |name| @field(state.s, name) = @field(before.s, name);
        },
        3 => state = .{ .s = .{ .edge = state.s.edge }, .masks = state.masks, .strokes = state.strokes, .view = state.view },
        4 => state.ev = if (rng.boolean()) 0 else between(rng, -2, 2),
        5 => state.white = if (state.white == null) .{ between(rng, 3000, 9000), between(rng, -40, 40) } else null,
        // Move a point of the curve. It stays at the same address.
        6 => state.knots[rng.uintLessThan(usize, 4)] = between(rng, 0.3, 0.7),
        7...11 => varyMask(rng, &state),
        12, 13 => {
            // With many controls a stroke redraws the whole photo, and never only the part around it.
            if (rng.boolean()) state = .{ .s = .{ .edge = state.s.edge, .texture = state.s.texture, .sharpen = state.s.sharpen }, .strokes = state.strokes, .view = state.view };
            paint(rng, &state);
        },
        14 => state.view = .{ rng.uintLessThan(usize, 110), rng.uintLessThan(usize, 110) },
        15, 31 => {
            state.idle = rng.int(u32) | 1;
            state.early = rng.uintLessThan(u8, 4) == 0;
        },
        // These share their scratch memory.
        16...23 => {
            const shared = .{ "texture", "texture", "sharpen", "clarity", "luminance", "chroma", "grain", "dehaze", "crop", "glow" };
            const pick = rng.uintLessThan(usize, shared.len);
            inline for (shared, 0..) |name, i| if (i == pick) vary(rng, &state.s, name);
        },
        else => {
            const pick = rng.uintLessThan(usize, settings.len);
            inline for (settings, 0..) |name, i| if (i == pick) vary(rng, &state.s, name);
        },
    };
    return state;
}

// What the engine borrows for one render. As in the app, a selection keeps its revision until the masks change
// or a stroke grows, and curves come back at the same address with other points.
const Edits = struct {
    width: u32,
    height: u32,
    state: State = .{},
    s: d.Settings = .{},
    points: [4][3]Point = undefined,
    list: [3]masks.Mask = undefined,
    parts: [3][2]masks.Component = undefined,
    set: ?masks.Set = null,
    canvas: ?brush.Canvas = null,
    painted: u8 = 0,
    dirty: brush.Region = .{},

    fn deinit(self: *Edits) void {
        if (self.set) |*set| set.deinit();
        if (self.canvas) |canvas| canvas.deinit();
    }

    // Only another stroke of the brush since the last picture.
    fn strokeOnly(self: *const Edits, state: State) bool {
        var same = state;
        same.strokes -|= 1;
        same.idle = self.state.idle;
        return state.strokes != 0 and std.meta.eql(same, self.state);
    }

    fn apply(self: *Edits, state: State) !raw.Settings {
        const wiped = self.canvas == null or state.strokes < self.painted;
        if (wiped) {
            if (self.canvas) |canvas| canvas.deinit();
            self.canvas = try brush.Canvas.init(self.width, self.height, null);
            self.canvas.?.dirty = &self.dirty;
            self.painted = 0;
        }
        const canvas = &self.canvas.?;
        const painting = self.painted != state.strokes or self.state.strokes != state.strokes;
        while (self.painted < state.strokes) {
            self.painted += 1;
            const n: f32 = @floatFromInt(1 + self.painted % 6);
            const points = [_]brush.Point{ .{ .x = 0.13 * n, .y = 0.5 + 0.06 * n, .pressure = 1 }, .{ .x = 0.13 * n + 0.1, .y = 0.7 - 0.06 * n, .pressure = 0.6 } };
            try canvas.paint(self.painted, .{ .radius = 0.07, .feather = 0.5, .flow = if (self.painted % 3 == 0) -0.7 else 0.8 }, &points, true);
        }
        if (painting) try canvas.submit();
        if (self.set != null and !wiped and std.meta.eql(state.masks, self.state.masks)) {
            if (painting) @import("brush_stroke.zig").sg_brush_changed(&self.set.?);
        } else {
            if (self.set) |*set| set.deinit();
            var count: usize = 0;
            for (state.masks) |entry| if (entry) |mask| {
                const parts = &self.parts[count];
                parts[0] = .{ .shape = if (mask.painted)
                    .{ .brush = &@as([64]u8, @splat('0')) }
                else if (mask.linear)
                    .{ .linear = .{ .start = mask.at, .end = .{ mask.at[0] + mask.size[0], mask.at[1] + mask.size[1] } } }
                else
                    .{ .radial = .{ .centre = mask.at, .radii = mask.size, .angle = 26 } } };
                if (mask.cut) |at| parts[1] = .{ .combine = .subtract, .shape = .{ .radial = .{ .centre = at, .radii = .{ 0.2, 0.3 } } } };
                self.list[count] = .{ .components = parts[0..if (mask.cut == null) 1 else 2], .invert = mask.invert, .amount = mask.amount, .edits = mask.edits };
                count += 1;
            };
            self.set = try masks.Set.init(self.list[0..count]);
            const set = &self.set.?;
            try set.brushes.put(set.owner.allocator(), @import("brush_stroke.zig").pending, canvas);
        }
        self.state = state;
        self.s = state.s;
        self.s.masks = if (self.set.?.masks.len == 0) null else &self.set.?;
        for (&self.s.curves, &self.points, state.knots) |*curve, *points, y| {
            points.* = .{ .{ .x = 0, .y = 0 }, .{ .x = 0.5, .y = y }, .{ .x = 1, .y = 1 } };
            curve.points = points;
        }
        var options = raw.Settings{ .develop = &self.s, .exposure_ev = state.ev };
        if (state.white) |white| {
            options.custom_white = true;
            options.temperature, options.tint = white;
        }
        return options;
    }
};

const Fault = struct { what: []const u8, worst: ?u16 = null };

// Every kind of comparison, how often it ran and how far apart it came. The long run prints all of it.
const Arm = enum { fit, patch, section, other_section, lender, strips, pan, maps, live, declined };
var tally: std.EnumArray(Arm, struct { times: usize = 0, furthest: u16 = 0 }) = .initFill(.{});

fn compare(comptime arm: Arm, a: []const Pixel, b: []const Pixel, limit: u16) ?Fault {
    const count = tally.getPtr(arm);
    count.times += 1;
    if (std.mem.eql(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b))) return null;
    const worst = furthest(a, b);
    if (worst > limit) return .{ .what = @tagName(arm), .worst = worst };
    count.furthest = @max(count.furthest, worst);
    return null;
}

// Every third photo has rebuilt highlights. Its samples hold more light than the sensor's white (sample.zig).
fn rebuilt(seed: u64) bool {
    return seed % 3 == 2;
}

// Noise on slopes, with a clipped corner and an edge, so that a filter that reads the wrong rows always shows.
fn light(rng: std.Random, x: f32, y: f32, above: bool) [3]f32 {
    if (x > 0.8 and y > 0.7) {
        if (!above) return @splat(1);
        // A red lamp with a white core.
        return if (y < 0.85) .{ 2 + rng.float(f32), 0.2 + 0.2 * rng.float(f32), 0.1 + 0.1 * rng.float(f32) } else .{ 2.4 + 0.8 * rng.float(f32), 1.1 + 0.4 * rng.float(f32), 1.7 + 0.6 * rng.float(f32) };
    }
    const edge: f32 = if (x + 0.3 * y > 0.6) 0.25 else 0;
    return .{ 0.05 + edge + 0.35 * x * y + 0.1 * rng.float(f32), 0.04 + edge + 0.4 * x + 0.1 * rng.float(f32), 0.03 + edge + 0.4 * y + 0.1 * rng.float(f32) };
}

const Plane = @FieldType(raw.Prepared, "colour");
const lampThreshold = @import("raw_rebuild.zig").gainThreshold(0, sample.white);

// Where a photo with rebuilt highlights holds them, found from its stored pixels as in raw_rebuild.zig.
fn lamps(plane: *const Plane, width: usize) !*const area.Area {
    var sites: area.Sites = @splat(false);
    const n = @max(plane.storage.len, plane.averages.len);
    for (0..n) |i| {
        const high = if (plane.storage.len != 0) for (plane.storage[i]) |v| {
            if (v.stored > lampThreshold) break true;
        } else false else plane.scale.round(@reduce(.Max, @as(@Vector(3, f32), plane.averages[i]))).stored > lampThreshold;
        if (high) sites[i / width * area.side / (n / width) * area.side + i % width * area.side / width] = true;
    }
    const found = try allocator.create(area.Area);
    found.around(&sites);
    return found;
}

test "the lamp map ignores the first thirty-second above white" {
    var averages = [_][3]f32{ @splat(sample.white + sample.white / 32), @splat(sample.white + sample.white / 32 + 8) };
    const found = try lamps(&.{ .scale = .rebuilt, .averages = &averages }, 2);
    defer found.free(allocator);
    try std.testing.expect(found.cells[0] == 0 and found.cells[area.side / 2] == 255);
}

const camera = raw.Prepared{ .meter = .{ .bright = 0.5, .dark = 0.03 }, .iso = 3200, .model = .{ .a7iv = .compressed }, .camera_profile = profiles.a7iv, .width = 0, .height = 0, .neutral = .{ 0.5, 1, 0.625 }, .baseline = 0 };

// The reduced RAW or the finished picture on screen at Fit.
const Fit = struct {
    const arms = [_]Arm{ .fit, .patch };
    const rows = fit_rows;
    const seeds = [_]u64{ 1, 2, 3 }; // A finished picture, a RAW with rebuilt highlights and one without.
    const w = 93;
    const h = 65;
    const walk = 250;
    const quick = 750;
    edits: Edits = .{ .width = w, .height = h },
    samples: []([3]f32),
    curve: @import("raw_preview.zig").Curve = .{},
    frame: raw.Prepared = camera,
    is_raw: bool,
    kept: *Preview,
    shown: bool = false,
    start: State = .{},

    fn init(self: *Fit, seed: u64) !void {
        var prng = std.Random.DefaultPrng.init(seed);
        self.* = .{ .samples = try allocator.alloc([3]f32, w * h), .is_raw = seed % 3 != 1, .kept = undefined };
        for (self.samples, 0..) |*pixel, i| {
            const rgb = light(prng.random(), @as(f32, @floatFromInt(i % w)) / w, @as(f32, @floatFromInt(i / w)) / h, rebuilt(seed));
            for (pixel, rgb, self.frame.neutral) |*v, x, grey| v.* = if (self.is_raw) @floatCast(@round(60000 * x * grey)) else x;
            self.curve.add(pixel.*, .{ 120000, 140000, 180000, 40000, 50000, 60000 });
        }
        // sg_raw_reduce leaves the scale of the original with averages of its light.
        if (rebuilt(seed)) self.frame.colour.scale = .rebuilt;
        self.frame.colour.averages = self.samples;
        if (rebuilt(seed)) self.frame.colour.area = try lamps(&self.frame.colour, w);
        errdefer self.frame.colour.area.free(allocator);
        self.frame.width = w;
        self.frame.height = h;
        self.frame.reduced = true;
        self.frame.noise_curve = &self.curve;
        self.kept = try self.open();
    }

    fn deinit(self: *Fit) void {
        preview.sg_preview_release(self.kept);
        self.frame.colour.area.free(allocator);
        self.edits.deinit();
        allocator.free(self.samples);
    }

    fn open(self: *Fit) !*Preview {
        var input: [*]f32 = undefined;
        const p = preview.sg_preview_prepare(w, h, 415, if (self.is_raw) &self.frame else null, &input) orelse return error.Metal;
        if (!self.is_raw) @memcpy(input[0 .. w * h * 3], std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(self.samples)));
        return p;
    }

    fn check(self: *Fit, state: State) !?Fault {
        // As in the app, a stroke asks for a patch if the last picture of the same size is there to receive it.
        const stroke = self.edits.strokeOnly(state) and self.shown;
        self.shown = false;
        const options = try self.edits.apply(state);
        const size = geometry.dimensions(w, h, self.edits.s) catch return error.Refused;
        const n = size[0] * size[1];
        var patch: brush.Region = .{};
        var seconds: f64 = 0;
        const drawn = self.kept.render(options, &seconds, null, if (stroke) &patch else null);
        const fresh = try self.open();
        defer preview.sg_preview_release(fresh);
        if (patch.right > patch.x and self.edits.s.sharpen != 0) {
            // Give the independent preview the same light before the stroke,
            // then repaint every pixel instead of just the dirty rectangle.
            var replayed = Edits{ .width = w, .height = h };
            defer replayed.deinit();
            try fresh.render(try replayed.apply(self.start), &seconds, null, null);
            const current = try replayed.apply(state);
            replayed.dirty = .{ .right = w, .bottom = h };
            var all: brush.Region = .{};
            try fresh.render(current, &seconds, null, &all);
        } else {
            self.start = state;
            fresh.render(options, &seconds, null, null) catch return if (drawn) |_| .{ .what = "only a fresh preview refuses these edits" } else |_| error.Refused;
        }
        drawn catch return .{ .what = "only the open preview refuses these edits" };
        self.shown = true;
        // A stroke that redrew only the part around it.
        if (patch.right > patch.x) if (compare(.patch, self.kept.output[0..n], fresh.output[0..n], 0)) |fault| return fault;
        return compare(.fit, self.kept.output[0..n], fresh.output[0..n], 0);
    }
};

// One RAW at full size, on its side in the camera.
const Original = struct {
    const w = 223;
    const h = 351;
    const view = region.Size{ 64, 48 };
    frame: raw.Prepared,

    fn init(seed: u64) !Original {
        var prng = std.Random.DefaultPrng.init(seed);
        var frame = camera;
        frame.width = w;
        frame.height = h;
        frame.rotation = .right;
        if (rebuilt(seed)) frame.colour.scale = .rebuilt;
        const samples = try allocator.alloc(sample.Camera, w * h);
        var highest: u16 = 0;
        for (0..h) |y| for (0..w) |x| {
            const rgb = light(prng.random(), @as(f32, @floatFromInt(x)) / w, @as(f32, @floatFromInt(y)) / h, rebuilt(seed));
            for (&samples[frame.sensorIndex(x, y)], rgb, frame.neutral) |*v, value, grey| {
                v.* = frame.colour.scale.round(sample.white * value * grey);
                highest = @max(highest, v.stored);
            }
        };
        if (rebuilt(seed) and highest <= lampThreshold) return error.NothingRebuilt;
        frame.colour.storage = samples;
        if (rebuilt(seed)) frame.colour.area = try lamps(&frame.colour, frame.rotation.size(w, h)[0]);
        return .{ .frame = frame };
    }

    fn deinit(self: Original) void {
        self.frame.colour.area.free(allocator);
        allocator.free(self.frame.colour.storage);
    }

    // The part on screen, inside whatever crop and Transform leave of the photo.
    fn rect(state: State) !region.Rect {
        const size = geometry.dimensions(w, h, state.s) catch return error.Refused;
        if (size[0] < view[0] or size[1] < view[1]) return error.Refused;
        return .{ .x = @min(state.view[0], size[0] - view[0]), .y = @min(state.view[1], size[1] - view[1]), .width = view[0], .height = view[1] };
    }
};

// The part on screen at 100% while a slider moves, straight from the RAW.
const Detail = struct {
    const arms = [_]Arm{ .section, .other_section, .lender };
    const rows = detail_rows;
    const seeds = [_]u64{ 1, 2 }; // The second one with rebuilt highlights.
    const walk = 250;
    const quick = 750;
    // A new section can hold less of the photo. Running sums restart every eight pixels
    // from its corner, so the same pixel adds in another order. Measured, see docs/zig.md.
    const phase: u16 = 1;
    original: Original,
    edits: Edits = .{ .width = Original.w, .height = Original.h },
    small: *raw.Prepared,
    view: region.Rect,
    kept: [2]*Preview, // The second one keeps its place in the photo and forgets every result.
    light: *Preview,

    fn init(self: *Detail, seed: u64) !void {
        self.* = .{ .original = try .init(seed), .small = undefined, .view = try Original.rect(.{}), .kept = undefined, .light = undefined };
        var small: ?*raw.Prepared = null;
        if (raw.sg_raw_reduce(&self.original.frame, 74, 117, &small) != 0) return error.Reduce;
        self.small = small.?;
        self.light = try self.whole();
        for (&self.kept) |*p| p.* = try self.open();
    }

    fn deinit(self: *Detail) void {
        for (self.kept) |p| preview.sg_preview_release(p);
        preview.sg_preview_release(self.light);
        raw.sg_raw_release(self.small);
        self.edits.deinit();
        self.original.deinit();
    }

    fn whole(self: *Detail) !*Preview {
        var input: [*]f32 = undefined;
        return preview.sg_preview_prepare(74, 117, Original.h, self.small, &input) orelse error.Metal;
    }

    fn open(self: *Detail) !*Preview {
        return preview.sg_preview_region(&self.original.frame, self.view) orelse error.Metal;
    }

    fn check(self: *Detail, full: State) !?Fault {
        var state = full;
        state.s.edge = 0;
        // Most controls that need the whole photo leave the section to other code. Try them now and then.
        if (state.idle == 0) {
            inline for (.{ "highlights", "shadows", "clarity", "dehaze", "luminance", "chroma" }) |name| @field(state.s, name) = 0;
            for (&state.masks) |*slot| if (slot.*) |*mask| {
                inline for (.{ "highlights", "shadows", "clarity", "dehaze", "noise" }) |name| @field(mask.edits, name) = 0;
                // The light for Glow knows nothing of masks.
                state.s.glow = .{};
            };
        }
        // A pan opens another section.
        const view = try Original.rect(state);
        if (!std.meta.eql(self.view, view)) {
            self.view = view;
            for (&self.kept) |*p| {
                preview.sg_preview_release(p.*);
                p.* = try self.open();
            }
        }
        const options = try self.edits.apply(state);
        const n = self.view.width * self.view.height;
        var seconds: f64 = 0;
        const fresh = try self.open();
        defer preview.sg_preview_release(fresh);
        const glowing = state.s.glow.on();
        const other = if (glowing) try self.whole() else self.light;
        defer if (glowing) preview.sg_preview_release(other);
        self.kept[1].previous = null;
        self.kept[1].grain_keys = @splat(null);
        if (glowing and !state.unlit) self.light.render(options, &seconds, null, null) catch return error.Refused;
        const pictures = [3]*Preview{ self.kept[0], self.kept[1], fresh };
        var drawn: usize = 0;
        for (pictures, 0..) |p, i| {
            p.fit = if (state.unlit) null else if (i == 0) self.light else other;
            defer p.fit = null;
            p.render(options, &seconds, null, null) catch continue;
            drawn += 1;
        }
        if (drawn == 0) return error.Refused;
        if (drawn != pictures.len) return .{ .what = "only some previews of the section refuse these edits" };
        if (glowing and !state.unlit) {
            // Lending its light leaves nothing of the section's edits in the picture at Fit.
            other.previous = null;
            self.light.render(options, &seconds, null, null) catch return error.Refused;
            other.render(options, &seconds, null, null) catch return error.Refused;
            const size = geometry.dimensions(74, 117, self.edits.s) catch return error.Refused;
            if (compare(.lender, self.light.output[0 .. size[0] * size[1]], other.output[0 .. size[0] * size[1]], 0)) |fault| return fault;
        }
        if (compare(.section, self.kept[0].output[0..n], self.kept[1].output[0..n], 0)) |fault| return fault;
        return compare(.other_section, self.kept[0].output[0..n], fresh.output[0..n], if (std.meta.eql(self.kept[0].source, fresh.source)) 0 else phase);
    }
};

// Export in strips, pans of the finished picture and the maps for a drag, each against the photo developed as a whole.
const Whole = struct {
    const arms = [_]Arm{ .strips, .pan, .maps, .live, .declined };
    const rows = whole_rows;
    const seeds = [_]u64{ 1, 2, 4 }; // With maps, with maps and rebuilt highlights, and with masks.
    const walk = 24;
    const quick = 96;
    // The processor develops the whole photo, the pans and the maps. The graphics chip draws the strips and
    // a drag, and rounds differently. Half a step of 8 bits, measured in docs/zig.md.
    const rounding: u16 = 128;
    // Live maps would draw grain that close (see Native.drawLive above). A field of other grain must not pass.
    const grain_rounding: u16 = 8;
    original: Original,
    edits: Edits = .{ .width = Original.w, .height = Original.h },
    full: []Pixel,
    strips: []Pixel,
    offset: usize,
    mapped: bool,
    guides: @TypeOf(region.sg_guides_prepare(undefined, undefined, undefined, undefined)) = null,
    prepared: ?State = null,
    place: region.Rect = undefined,

    fn init(self: *Whole, seed: u64) !void {
        // A strip can go straight to its place only if that starts on a page.
        self.* = .{ .original = try .init(seed), .full = undefined, .strips = undefined, .offset = seed % 2, .mapped = seed % 4 != 0 };
        self.full = try allocator.alloc(Pixel, 2 * Original.w * Original.h);
        self.strips = try allocator.alloc(Pixel, 2 * Original.w * Original.h);
    }

    fn deinit(self: *Whole) void {
        if (self.guides) |guides| region.sg_guides_release(guides);
        allocator.free(self.full);
        allocator.free(self.strips);
        self.edits.deinit();
        self.original.deinit();
    }

    fn crop(self: *const Whole, r: region.Rect, width: usize, out: *[Original.view[0] * Original.view[1]]Pixel) void {
        for (0..r.height) |y| @memcpy(out[y * r.width ..][0..r.width], self.full[(r.y + y) * width + r.x ..][0..r.width]);
    }

    // The app keeps the maps for one place in the photo, and asks before each use.
    fn maps(self: *Whole, state: State, developed: bool) !?Fault {
        const guides = self.guides orelse return null;
        const r = Original.rect(state) catch return null;
        if (!std.meta.eql(self.place, r)) return null;
        const options = try self.edits.apply(state);
        const s = &self.edits.s;
        var expected: [Original.view[0] * Original.view[1]]Pixel = undefined;
        var actual = expected;
        const drawn = region.sg_guides_render(guides, &options, &actual);
        const picture = if (s.glow.on()) null else guides.drawLive(options, null, null, null) catch null;
        if (!drawn and picture == null) {
            tally.getPtr(.declined).times += 1;
            return null;
        }
        const size = geometry.dimensions(Original.w, Original.h, s.*) catch return .{ .what = "maps of no crop" };
        if (r.x + r.width > size[0] or r.y + r.height > size[1] or size[0] * size[1] > self.full.len) return .{ .what = "maps of another crop" };
        if (!developed and region.sg_native_region(&self.original.frame, &options, null, null, Original.w, Original.h, .{ .width = size[0], .height = size[1] }, self.full.ptr, null, null) != 0) return error.Refused;
        self.crop(r, size[0], &expected);
        if (drawn) if (compare(.maps, &expected, &actual, 0)) |fault| return fault;
        if (picture) |pixels| if (compare(.live, &expected, pixels[0..actual.len], if (@import("grain.zig").on(s.*)) grain_rounding else rounding)) |fault| return fault;
        return null;
    }

    fn check(self: *Whole, full: State) !?Fault {
        var state = full;
        state.s.edge = 0;
        // No maps for a photo with masks. A curve is there to be moved.
        if (self.mapped) {
            state.masks = @splat(null);
            state.s.curves[0].count = 3;
            // Each map depends on the controls before it.
            inline for (.{ "highlights", "texture", "clarity", "dehaze", "luminance", "chroma", "sharpen" }, 1..) |name, bit| {
                if (state.idle >> bit & 1 != 0 and @field(state.s, name) == 0) @field(state.s, name) = 35;
            }
        }
        const options = try self.edits.apply(state);
        const s = &self.edits.s;
        const frame = &self.original.frame;
        const w = Original.w;
        const h = Original.h;
        const size = geometry.dimensions(w, h, s.*) catch return error.Refused;
        const n = size[0] * size[1];
        if (n > self.full.len - 1) return error.Refused;
        if (region.sg_native_region(frame, &options, null, null, w, h, .{ .width = size[0], .height = size[1] }, self.full.ptr, null, null) != 0) return error.Refused;
        const strips = self.strips[self.offset..][0..n];
        const selection: c_int = @backingInt(if (s.black_and_white) @import("profile_choice.zig").Selection.monochrome else .colour);
        if (raw.sg_raw_profile(frame, selection, strips.ptr, size[0], size[1], &options) != 0) return .{ .what = "the export refuses these edits" };
        if (compare(.strips, self.full[0..n], strips, rounding)) |fault| return fault;

        const r = Original.rect(state) catch return null;
        var expected: [Original.view[0] * Original.view[1]]Pixel = undefined;
        var actual = expected;
        if (state.idle != 0) {
            if (self.guides) |guides| region.sg_guides_release(guides);
            self.guides = region.sg_guides_prepare(frame, &options, r, true);
            if (self.guides) |guides| if (!state.early) {
                _ = region.sg_guides_complete(guides, &options);
            };
            self.prepared = state;
            self.place = r;
        }
        if (try self.maps(state, true)) |fault| return fault;
        var scene = region.Scene{ .whole = self.offset == 0 };
        defer region.sg_scene_release(&scene);
        const ready = if (self.prepared != null and std.meta.eql(self.prepared.?.s, state.s) and self.prepared.?.ev == state.ev and
            std.meta.eql(self.prepared.?.white, state.white) and std.meta.eql(self.prepared.?.knots, state.knots) and self.edits.s.masks == null) self.guides else null;
        for ([_]region.Rect{ r, .{ .x = size[0] - r.width, .y = r.y / 2, .width = r.width, .height = r.height }, r }) |part| {
            if (region.sg_native_region(frame, &options, null, null, w, h, part, &actual, &scene, ready) != 0) return .{ .what = "a pan refuses these edits" };
            self.crop(part, size[0], &expected);
            if (compare(.pan, &expected, &actual, 0)) |fault| return fault;
        }
        // Drag every control once. The maps answer or decline, but never with an old picture.
        if (state.idle >> 8 != 0 and self.mapped) {
            var prng = std.Random.DefaultPrng.init(state.idle);
            const rng = prng.random();
            inline for (settings) |name| {
                var moved = state;
                now.trying = name;
                for (0..4) |_| if (std.meta.eql(moved, state)) vary(rng, &moved.s, name);
                if (!std.meta.eql(moved, state)) if (try self.maps(moved, false)) |fault| return .{ .what = "maps, then " ++ name, .worst = fault.worst };
            }
            now.trying = "";
            inline for (.{ "ev", "white", "knots", "masks" }, 0..) |name, other| {
                var moved = state;
                switch (other) {
                    0 => moved.ev += 0.7,
                    1 => moved.white = .{ 4100, 12 },
                    2 => moved.knots = @splat(0.62),
                    else => moved.masks[0] = .{ .at = @splat(0.5), .size = @splat(0.5), .edits = .{ .exposure = 1 } },
                }
                if (try self.maps(moved, false)) |fault| return .{ .what = "maps, then " ++ name, .worst = fault.worst };
            }
        }
        return null;
    }
};

// A photo whose light is cut off at white passes every comparison above. The rebuilt ones have to show more than that.
test "the photos with rebuilt highlights show their light above white" {
    if (!preview.sg_metal_available()) return error.SkipZigTest;
    var edits = Edits{ .width = Original.w, .height = Original.h };
    defer edits.deinit();
    const options = try edits.apply(.{ .ev = -2 });
    var seconds: f64 = 0;

    var fit: Fit = undefined;
    try fit.init(2);
    defer fit.deinit();
    try fit.kept.render(options, &seconds, null, null);
    for (fit.samples) |*pixel| for (pixel) |*v| {
        v.* = @min(v.*, sample.white);
    };
    const plain = try fit.open();
    defer preview.sg_preview_release(plain);
    try plain.render(options, &seconds, null, null);
    try std.testing.expect(furthest(fit.kept.output[0 .. Fit.w * Fit.h], plain.output[0 .. Fit.w * Fit.h]) > 5000);

    const original = try Original.init(2);
    defer original.deinit();
    const lamp = region.Rect{ .x = Original.w - Original.view[0], .y = Original.h - Original.view[1], .width = Original.view[0], .height = Original.view[1] };
    const n = Original.view[0] * Original.view[1];
    var pictures: [2][2][n]Pixel = undefined;
    for (&pictures) |*pair| {
        const section = preview.sg_preview_region(&original.frame, lamp) orelse return error.Metal;
        defer preview.sg_preview_release(section);
        try section.render(options, &seconds, null, null);
        @memcpy(&pair[0], section.output[0..n]);
        try std.testing.expectEqual(0, region.sg_native_region(&original.frame, &options, null, null, Original.w, Original.h, lamp, &pair[1], null, null));
        for (@constCast(original.frame.colour.storage)) |*pixel| for (pixel) |*v| {
            v.* = original.frame.colour.scale.round(@floatFromInt(@min(original.frame.colour.scale.open(v.*), sample.white)));
        };
    }
    for (&pictures[0], &pictures[1]) |*light_above, *cut| try std.testing.expect(furthest(light_above, cut) > 5000);
}

fn furthest(a: []const Pixel, b: []const Pixel) u16 {
    var most: u16 = 0;
    for (a, b) |p, q| for (p, q) |x, y| {
        most = @max(most, @max(x, y) - @min(x, y));
    };
    return most;
}

// A fixed step: a few edits, and the comparison that the last of them has to make.
// The app has its own in StaleChecks.swift, under the same names where both can meet the same change.
const Row = struct { name: []const u8, makes: Arm, states: []const State };

const gradient = Mask{ .at = .{ 0.1, 0.2 }, .size = .{ 0.8, 0.6 }, .linear = true, .edits = .{ .exposure = 1 } };
const elsewhere = Mask{ .at = .{ 0.9, 0.8 }, .size = .{ -0.5, -0.6 }, .linear = true, .edits = .{ .exposure = 1 } };
const some_glow = glow.List{ .entries = @splat(.{ .amount = 60 }), .count = 1 };

const cropped = d.Settings{ .texture = 40, .edge = 80, .crop = .{ 0.25, 0.25, 0.75, 0.75 } };
const grainy = d.Settings{ .texture = 40, .edge = 80, .crop = .{ 0.25, 0.25, 0.75, 0.75 }, .grain = 60 };

fn under(mask: Mask, s: d.Settings) State {
    return .{ .s = s, .masks = .{ mask, null, null } };
}

fn painted(number: u8, edits: masks.Edits, s: d.Settings) State {
    var state = under(.{ .at = @splat(0.5), .size = @splat(0.3), .painted = true, .edits = edits }, s);
    state.strokes = number;
    return state;
}

// Repaint the same corner without changing coverage. A fresh draw measures
// the same sharpening threshold, so even a one-step change is stale data.
test "brush pairs keep the corner identical to a fresh draw" {
    if (!preview.sg_metal_available()) return error.SkipZigTest;
    const rgb = @import("rgb_develop.zig");
    const w = 151;
    const h = 103;
    const side = 64;
    const source = try allocator.alloc(Pixel, w * h);
    defer allocator.free(source);
    const whole = try allocator.alloc(Pixel, w * h);
    defer allocator.free(whole);
    var corner: [side * side]Pixel = undefined;
    var random = std.Random.DefaultPrng.init(93478);
    for (source) |*pixel| {
        for (pixel[0..3]) |*v| v.* = random.random().int(u16);
        pixel[3] = 65535;
    }
    var input: [*]f32 = undefined;
    const live = preview.sg_preview_prepare(w, h, w, null, &input) orelse return error.Metal;
    defer preview.sg_preview_release(live);
    try std.testing.expect(preview.sg_preview_decode(input, source.ptr, w, h));

    // Paint the first adjustment under the second. Glow is global only,
    // and the last column adds a separate gradient to the brush.
    var film = films.Profile{};
    try std.testing.expect(films.sg_film_build("n1", 0, &@splat(0), true, &film));
    defer films.sg_film_release(film.table.?);
    var classic = films.Profile{};
    try std.testing.expect(films.sg_film_build("b1", 0, &@splat(0), true, &classic));
    defer films.sg_film_release(classic.table.?);
    classic.strength = 0.5;
    try std.testing.expect(classic.partialPrint());
    const Effect = enum { shadows, highlights, clarity, dehaze, texture, noise, sharpening, glow, local, film, print };
    const effects = std.enums.values(Effect);
    var failed = false;
    for (effects, 0..) |first, i| for (effects, 0..) |second, j| {
        // Also paint Sharpness over an existing surround map at the corner.
        const sharp_mask = first == .sharpening and (second == .clarity or second == .dehaze);
        if (j <= i and !sharp_mask) continue;
        const film_pair = second == .film or second == .print;
        if (film_pair and first != .sharpening and first != .shadows and first != .clarity and first != .dehaze) continue;
        errdefer std.debug.print("brush {s} + {s}\n", .{ @tagName(first), @tagName(second) });
        const stroke: masks.Edits = switch (first) {
            .shadows => .{ .shadows = 95 },
            .highlights => .{ .highlights = -95 },
            .clarity => .{ .clarity = -90 },
            .dehaze => .{ .dehaze = 80 },
            .texture => .{ .texture = 70 },
            .noise => .{ .noise = 80 },
            .sharpening => .{ .sharpness = if (sharp_mask) 50 else 90 },
            .glow => .{ .exposure = 1 },
            .local, .film, .print => unreachable,
        };
        var state = painted(0, stroke, .{ .radius = 3 });
        switch (second) {
            .shadows => unreachable,
            .highlights => state.s.highlights = -95,
            .clarity => state.s.clarity = -90,
            .dehaze => state.s.dehaze = 80,
            .texture => state.s.texture = 70,
            .noise => state.s.luminance = 80,
            .sharpening => state.s.sharpen = 100,
            .glow => state.s.glow = some_glow,
            .local => state.masks[1] = gradient,
            .film => state.s.film = film,
            .print => state.s.film = classic,
        }
        if (first == .glow) state.s.glow = some_glow;
        if (sharp_mask) state.s.sharpen = 50;
        var edits = Edits{ .width = w, .height = h };
        defer edits.deinit();
        const options = try edits.apply(state);
        try edits.canvas.?.paint(1, .{ .radius = 0.12, .flow = 1, .feather = 0.2 }, &.{.{ .x = 0.03, .y = 0.01, .pressure = 1 }}, true);
        try edits.canvas.?.submit();
        edits.set.?.invalidate();
        var seconds: f64 = undefined;
        live.previous = null;
        try live.render(options, &seconds, null, null);
        @memcpy(whole, live.output[0 .. w * h]);
        if (second == .print) {
            try edits.canvas.?.paint(1, .{ .radius = 0.12, .flow = 1, .feather = 0.2 }, &.{.{ .x = 0.19, .y = 0.19, .pressure = 1 }}, true);
            try edits.canvas.?.submit();
        }
        edits.dirty = .{ .right = side, .bottom = side };
        edits.set.?.invalidate();
        var patch: brush.Region = .{};
        try live.render(options, &seconds, null, &patch);
        // The print and its plain side share the tone pyramid.
        // Change a stroke and check that its full redraw is fresh.
        if (second == .print) {
            try std.testing.expect(furthest(whole, live.output[0 .. w * h]) != 0);
            @memcpy(whole, live.output[0 .. w * h]);
            live.previous = null;
            try live.render(options, &seconds, null, null);
        }
        // For Soft and Sharpening, a full redraw would hide an overwritten guide.
        const partial = second == .sharpening or sharp_mask or second == .film;
        const worst = furthest(whole, live.output[0 .. w * h]);
        if (worst != 0 or (partial and (patch.right == 0 or patch.right >= w))) {
            std.debug.print("brush {s} + {s} patch {any} max16 {d}\n", .{ @tagName(first), @tagName(second), patch, worst });
            failed = true;
        }

        // The Zig renderer develops masked detail before extracting a region.
        const picture_settings = rgb.Settings{ .develop = &edits.s };
        const rect = region.Rect{ .width = side, .height = side };
        try std.testing.expectEqual(0, region.sg_native_region(null, null, source.ptr, &picture_settings, w, h, rect, &corner, null, null));
        try std.testing.expectEqual(0, rgb.sg_rgb_look(source.ptr, w, h, w, &picture_settings, whole.ptr, w, h));
        for (0..side) |y| try std.testing.expectEqualSlices(Pixel, whole[y * w ..][0..side], corner[y * side ..][0..side]);
    };
    try std.testing.expect(!failed);
}

const fit_rows = [_]Row{
    .{ .name = "a gradient moves", .makes = .fit, .states = &.{ under(gradient, .{ .texture = 40 }), under(elsewhere, .{ .texture = 40 }) } },
    .{ .name = "a mask is removed", .makes = .fit, .states = &.{ under(gradient, .{ .texture = 40 }), .{ .s = .{ .texture = 40 } } } },
    .{ .name = "a point of the curve moves", .makes = .fit, .states = &.{ curved(0.4), curved(0.6) } },
    .{ .name = "Exposure", .makes = .fit, .states = &.{ .{ .s = .{ .texture = 40 } }, .{ .s = .{ .texture = 40 }, .ev = 0.7 } } },
    .{ .name = "White Balance", .makes = .fit, .states = &.{ .{ .s = .{ .texture = 40 } }, .{ .s = .{ .texture = 40 }, .white = .{ 4100, 12 } } } },
    .{ .name = "noise reduction", .makes = .fit, .states = &.{ .{ .s = .{ .luminance = 20 } }, .{ .s = .{ .luminance = 80 } } } },
    // A crop with grain is drawn at the requested size, without grain at its own.
    .{ .name = "grain on a cropped photo", .makes = .fit, .states = &.{ .{ .s = cropped }, .{ .s = grainy } } },
    .{ .name = "grain in a small picture", .makes = .fit, .states = &.{ .{ .s = .{ .texture = 40, .edge = 80 } }, .{ .s = .{ .texture = 40, .edge = 80, .grain = 60 } }, .{ .s = .{ .texture = 40, .edge = 80, .grain = 60, .size = 90 } }, .{ .s = .{ .texture = 40, .edge = 80 } } } },
    // The light for Glow takes the memory that held the sharpened picture.
    .{ .name = "back to Texture and Sharpening after Glow alone", .makes = .fit, .states = &.{ .{ .s = .{ .texture = 40, .sharpen = 60 } }, .{ .s = .{ .glow = some_glow } }, .{ .s = .{ .texture = 40, .sharpen = 60, .vignette = -40 } } } },
    // Coarse grain takes the memory that held the rows of Texture, and a stroke makes only some of them again.
    .{ .name = "Texture after grain and a stroke", .makes = .fit, .states = &.{ painted(1, .{ .exposure = 1 }, .{ .texture = 40, .grain = 90, .size = 100 }), painted(1, .{ .exposure = 1 }, .{ .texture = 40 }), painted(2, .{ .exposure = 1 }, .{ .texture = 40 }), painted(2, .{ .exposure = 1 }, .{ .texture = 90 }) } },
    .{ .name = "a stroke with Texture", .makes = .patch, .states = &strokes(.{ .texture = 60 }, .{}) },
    .{ .name = "a stroke under Texture", .makes = .patch, .states = &strokes(.{ .exposure = 1 }, .{ .texture = 40 }) },
    .{ .name = "a stroke of Sharpening", .makes = .patch, .states = &strokes(.{ .sharpness = 50 }, .{ .sharpen = 90, .radius = 3 }) },
    .{ .name = "a stroke that removes noise", .makes = .patch, .states = &strokes(.{ .noise = 90 }, .{}) },
    .{ .name = "a stroke in a small picture", .makes = .patch, .states = &strokes(.{ .texture = 60 }, .{ .edge = 80 }) },
    .{ .name = "a stroke under Sharpening", .makes = .patch, .states = &strokes(.{ .exposure = 1 }, .{ .sharpen = 90, .radius = 3 }) },
    .{ .name = "Fit remeasures Sharpening after painting Exposure", .makes = .fit, .states = &.{
        painted(6, .{ .exposure = -1.6 }, .{ .sharpen = 93 }),
        painted(7, .{ .exposure = -1.6 }, .{ .sharpen = 93 }),
        painted(7, .{ .exposure = -1.6 }, .{ .sharpen = 93 }),
    } },
    // These redraw the whole picture.
    .{ .name = "a stroke on a cropped photo", .makes = .fit, .states = &strokes(.{ .texture = 60 }, .{ .crop = .{ 0.4, 0.3, 1, 1 } }) },
    .{ .name = "a stroke under Glow", .makes = .fit, .states = &strokes(.{ .exposure = 1 }, .{ .glow = some_glow }) },
    .{ .name = "a stroke with several wide controls", .makes = .fit, .states = &strokes(.{ .dehaze = 50 }, .{ .clarity = 40 }) },
} ++ mask_rows;

// Each control of a mask, on its own.
const mask_rows = blk: {
    var rows: [local.len]Row = undefined;
    for (&rows, local) |*row, name| {
        var high = gradient;
        high.edits = .{};
        var low = high;
        @field(high.edits, name) = if (named(name, .{"exposure"})) 2 else 80;
        @field(low.edits, name) = if (named(name, .{"exposure"})) -2 else if (named(name, .{"sharpness"})) 20 else -80;
        const states = [2]State{ under(high, .{ .texture = 40 }), under(low, .{ .texture = 40 }) };
        row.* = .{ .name = "mask " ++ name, .makes = .fit, .states = &states };
    }
    break :blk rows;
};

const detail_rows = [_]Row{
    .{ .name = "a gradient moves", .makes = .section, .states = &.{ under(gradient, .{ .texture = 40 }), under(elsewhere, .{ .texture = 40 }) } },
    .{ .name = "a mask is removed", .makes = .section, .states = &.{ under(gradient, .{ .texture = 40 }), .{ .s = .{ .texture = 40 } } } },
    .{ .name = "a crop moves the section", .makes = .other_section, .states = &.{ .{ .s = .{ .texture = 40, .straighten = 1 } }, .{ .s = .{ .texture = 40, .crop = .{ 0.45, 0.4, 1, 1 } } } } },
    // Room for the neighbours that Texture reads. The grain has to be drawn again, although nothing about it changed.
    .{ .name = "Texture under grain", .makes = .section, .states = &.{ .{ .s = .{ .grain = 60 } }, .{ .s = .{ .grain = 60, .texture = 40 } } } },
    .{ .name = "Glow without its light, then without Glow", .makes = .section, .states = &.{ .{ .s = .{ .texture = 40, .straighten = 1 } }, .{ .s = .{ .texture = 40, .crop = .{ 0.45, 0.4, 1, 1 }, .glow = some_glow }, .unlit = true }, .{ .s = .{ .texture = 40, .crop = .{ 0.45, 0.4, 1, 1 } } } } },
    .{ .name = "Fit after lending its light", .makes = .lender, .states = &.{.{ .s = .{ .texture = 40, .glow = some_glow } }} },
};

const whole_rows = [_]Row{
    .{ .name = "a drag before the maps are finished", .makes = .declined, .states = &.{ .{ .s = .{ .sharpen = 40 }, .idle = 1, .early = true }, .{ .s = .{ .sharpen = 40, .highlights = -60 } } } },
    .{ .name = "Highlights under Glow", .makes = .declined, .states = &.{ .{ .s = .{ .highlights = 35, .glow = some_glow }, .idle = 1 }, .{ .s = .{ .highlights = -60, .glow = some_glow } } } },
    .{ .name = "a drag under grain", .makes = .maps, .states = &.{ .{ .s = .{ .texture = 20, .grain = 90, .size = 60 }, .idle = 1 }, .{ .s = .{ .texture = 80, .grain = 90, .size = 60 } } } },
    // The processor works out the weights of two areas once, and again after a stroke.
    .{ .name = "a stroke beside a second area", .makes = .strips, .states = &.{ beside(1), beside(2) } },
    .{ .name = "a pan after Texture", .makes = .pan, .states = &.{ .{ .s = .{ .texture = 20, .highlights = 35 }, .idle = 1 }, .{ .s = .{ .texture = 80, .highlights = 35 } } } },
};

fn beside(number: u8) State {
    var state = painted(number, .{ .exposure = 1 }, .{});
    state.masks[0].?.cut = .{ 0.8, 0.5 };
    return state;
}

fn curved(y: f32) State {
    var state = State{ .s = .{ .texture = 40 }, .knots = @splat(y) };
    state.s.curves[0].count = 3;
    return state;
}

fn strokes(edits: masks.Edits, s: d.Settings) [3]State {
    return .{ painted(1, edits, s), painted(2, edits, s), painted(3, edits, s) };
}

// What is being drawn, for every message and for a crash, which knows nothing of the edits.
var now: struct {
    part: []const u8 = "",
    row: []const u8 = "",
    seed: u64 = 0,
    step: usize = 0,
    trying: []const u8 = "",

    fn write(self: @This(), buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}, {s}, seed {d}, step {d}{s}{s}", .{
            self.part,                                     if (self.row.len == 0) "random edits" else self.row,
            self.seed,                                     self.step,
            if (self.trying.len == 0) "" else ", trying ", self.trying,
        }) catch "?";
    }
} = .{};

fn crashed(_: std.posix.SIG) callconv(.c) void {
    var buffer: [400]u8 = undefined;
    var line: [440]u8 = undefined;
    const text = std.fmt.bufPrint(&line, "\nCrashed while looking for stale pixels: {s}.\n", .{now.write(&buffer)}) catch return;
    _ = std.c.write(2, text.ptr, text.len);
    // The stack is printed. Going on would only have macOS open a window about it.
    std.c._exit(134);
}

fn report(fault: Fault) error{StalePixels} {
    var buffer: [400]u8 = undefined;
    std.debug.print("\nStale pixels: {s}", .{fault.what});
    if (fault.worst) |worst| std.debug.print(", up to {d} of 65535 apart", .{worst});
    std.debug.print(". {s}.\n", .{now.write(&buffer)});
    return error.StalePixels;
}

// The first fault, and how many steps it took.
fn replay(comptime Part: type, seed: u64, states: []const State, makes: ?Arm, refused: *usize) !?struct { fault: Fault, steps: usize } {
    now.seed = seed;
    now.step = 0;
    now.trying = "";
    const part = try allocator.create(Part);
    defer allocator.destroy(part);
    try part.init(seed);
    defer part.deinit();
    var before: usize = 0;
    for (states, 1..) |state, steps| {
        now.step = steps;
        if (makes) |arm| before = tally.get(arm).times;
        const fault = part.check(state) catch |err| {
            if (err != error.Refused) return err;
            refused.* += 1;
            continue;
        };
        if (fault) |found| return .{ .fault = found, .steps = steps };
    }
    if (makes) |arm| if (tally.get(arm).times == before) return .{ .fault = .{ .what = "not looked for, the last step never made its comparison" }, .steps = states.len };
    return null;
}

// Leave out every step that the fault does not need, for ten seconds at most.
fn shorten(comptime Part: type, seed: u64, states: *std.ArrayList(State)) !void {
    const end = time(null) + 10;
    var refused: usize = 0;
    var chunk = states.items.len / 2;
    while (chunk > 0) : (chunk /= 2) {
        var start: usize = 0;
        while (start + chunk < states.items.len) {
            if (time(null) >= end) return;
            var fewer = try states.clone(allocator);
            fewer.replaceRangeAssumeCapacity(start, chunk, &.{});
            if (try replay(Part, seed, fewer.items, null, &refused)) |found| {
                fewer.shrinkRetainingCapacity(found.steps);
                states.deinit(allocator);
                states.* = fewer;
            } else {
                fewer.deinit(allocator);
                start += chunk;
            }
        }
    }
}

extern fn time(?*c_long) c_long;

fn show(states: []const State) void {
    var old = State{};
    for (states, 1..) |state, step| {
        std.debug.print("  {d}.", .{step});
        inline for (settings) |name| if (!std.meta.eql(@field(old.s, name), @field(state.s, name))) std.debug.print(" {s}={any}", .{ name, @field(state.s, name) });
        inline for (@typeInfo(State).@"struct".field_names) |name| if (comptime !std.mem.eql(u8, name, "s")) if (!std.meta.eql(@field(old, name), @field(state, name))) std.debug.print(" {s}={any}", .{ name, @field(state, name) });
        std.debug.print("\n", .{});
        old = state;
    }
}

fn walk(comptime Part: type) !void {
    if (!preview.sg_metal_available()) {
        if (@import("builtin").os.tag != .macos or std.c.getenv("CI") == null) return error.SkipZigTest;
        std.debug.print("\nNOT RUN: stale pixels. Metal does not start on this Mac.\n", .{});
        return error.NoMetal;
    }
    const wanted: usize = if (std.c.getenv("FLOWSTATE_STALE")) |text| try std.fmt.parseInt(usize, std.mem.span(text), 10) else 0;
    now = .{ .part = @typeName(Part) };
    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(.ABRT, &.{ .handler = .{ .handler = crashed }, .mask = std.posix.sigemptyset(), .flags = 0 }, &before);
    defer std.posix.sigaction(.ABRT, &before, null);
    run(Part, wanted) catch |err| {
        var buffer: [400]u8 = undefined;
        if (err != error.StalePixels) std.debug.print("\nThe check for stale pixels stopped with {t}: {s}.\n", .{ err, now.write(&buffer) });
        return err;
    };
}

fn run(comptime Part: type, wanted: usize) !void {
    if (!films.sg_film_build("n1", 0, &@splat(0), false, &soft)) return error.OutOfMemory;
    defer films.sg_film_release(soft.table.?);
    comptime for (Part.seeds) |seed| {
        if (rebuilt(seed)) break;
    } else @compileError("No fixed step draws rebuilt highlights in " ++ @typeName(Part));
    var refused: usize = 0;
    for (Part.seeds) |seed| for (&Part.rows) |*row| {
        now.row = row.name;
        if (try replay(Part, seed, row.states, row.makes, &refused)) |found| return report(found.fault);
    };
    now.row = "";
    // The random edits have to reach every comparison without the help of the fixed steps.
    tally = .initFill(.{});
    refused = 0;
    // Developing the whole photo takes far longer than a preview.
    const total = if (wanted == 0) Part.quick else if (Part == Whole) @max(20, wanted / 5) else wanted;
    var seed: u64 = if (wanted == 0) 1 else 1000;
    var made: usize = 0;
    var states: std.ArrayList(State) = .empty;
    defer states.deinit(allocator);
    while (made < total) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        states.clearRetainingCapacity();
        // Start with maps for Texture, for Highlights and Clarity, or for noise, all with sharpening. Dehaze needs
        // maps of its own, it would keep the others from answering.
        const starts = [_]u32{ 0b11100001, 0b10000101, 0b10001011 };
        const number: u32 = @intCast(seed << 8);
        // A small picture reads its crop again when grain comes on.
        const small = d.Settings{ .edge = if (seed % 4 > 1) 80 else 0 };
        try states.append(allocator, .{ .s = small, .idle = number | starts[@intCast(seed % 3)] });
        if (seed % 3 == 2) try states.append(allocator, .{ .s = small, .idle = number | 0b00010001 });
        for (states.items.len..@max(states.items.len, @min(Part.walk, total - made))) |_| try states.append(allocator, next(prng.random(), states.items));
        if (try replay(Part, seed, states.items, null, &refused)) |found| {
            const fault = report(found.fault);
            states.shrinkRetainingCapacity(found.steps);
            try shorten(Part, seed, &states);
            std.debug.print("These edits show it too:\n", .{});
            show(states.items);
            return fault;
        }
        made += states.items.len;
    }
    if (wanted != 0) std.debug.print("\n{s}: {d} random edits, {d} of them refused everywhere, no stale pixel.", .{ now.part, made, refused });
    for (Part.arms) |arm| {
        const count = tally.get(arm);
        if (wanted != 0) std.debug.print(" {t} {d} times, at most {d} of 65535 apart.", .{ arm, count.times, count.furthest });
        // A comparison that every edit skips proves nothing.
        if (count.times == 0) {
            std.debug.print("\nNo random edit made the comparison {t} in {s}.\n", .{ arm, now.part });
            return error.NothingCompared;
        }
    }
    if (wanted != 0) std.debug.print("\n", .{});
    // A setting outside its limits would leave nothing to compare.
    if (refused * 2 >= made) {
        std.debug.print("\n{d} of {d} random edits were refused everywhere in {s}.\n", .{ refused, made, now.part });
        return error.MostlyRefused;
    }
}

test "Fit shows no stale pixel after random edits" {
    try walk(Fit);
}

test "100% shows no stale pixel after random edits" {
    // Borrowed light cannot describe the noise across the whole photo.
    try std.testing.expect(!preview.sg_preview_local(&.{ .texture = 40, .sharpen = 60, .glow = some_glow }));
    try walk(Detail);
}

test "export in strips, pans and the maps for a drag match the photo developed as a whole after random edits" {
    try walk(Whole);
}
