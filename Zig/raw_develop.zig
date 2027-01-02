//! Cache unbalanced linear camera codes for the supported interpolations
//! and photo metadata. Only reference renders borrow external profiles.
const std = @import("std");
const zr = @import("zr_correct.zig");
const profile = @import("profile_render.zig");
const Profile = @import("dcp.zig").Profile;
const sdr = @import("sdr_profile.zig");
const dng = @import("dng_warp.zig");
const Rotation = @import("raw_rotation.zig").Rotation;
const gr3 = @import("gr3_dng.zig");
const ricoh = @import("gr3_frame.zig");
const Transform = @import("profile_probe.zig").Transform;
const Camera = @import("sample.zig").Camera;
const Sample = @import("sample.zig").Sample;
const Scale = @import("sample.zig").Scale;
const bare = @import("sample.zig").bare;
const wrap = @import("sample.zig").wrap;
const r6 = @import("r6_render.zig");
const canon = @import("canon_frame.zig");
const cr2 = @import("cr2_ifd.zig");
const shading = @import("sony_shading.zig");
const Input = extern struct {
    imported: bool = false,
    detail: bool = false,
    lens: bool = false,
    signed_noise: bool = false,
    zoom: bool = false,
    srgb: bool = false,
    built_in: bool = false,
    keeps_sensor: bool = false,
    shading_rows: ?[*]const shading.Row = null,
    row_count: usize = 0,
};
const Pixel = [4]u16;
const Linear = sdr.Linear;
const allocator = @import("pages.zig").heap;

const wb = @import("dcp_neutral.zig");
const bayer = @import("bayer.zig");
const tone = @import("develop_tone.zig");
const stages = @import("develop.zig");
const preview = @import("raw_preview.zig");
const Shoulder = @import("profile_headroom.zig").PatchShoulder;
const Plane = struct {
    // Native decoder codes, or area averages of the light they stand for.
    // The reduced handle owns just one plane, including fractional samples.
    storage: []Camera = &.{},
    scale: Scale = .{},
    // Where the storage holds rebuilt light.
    area: *const rebuilt.Area = &rebuilt.none,
    // Set on a section, whose storage is only a part of what `area` covers.
    part: ?rebuilt.Part = null,
    // Owned with storage. Derived frames sharing the pages borrow both.
    buffer: ?*@import("preview.zig").CameraBuffer = null,
    averages: []Linear = &.{},
    floor: f64 = 0,
    pooled: f64 = 0,

    /// The same plane with other samples. All it knows about the light comes along.
    fn with(self: Plane, storage: []Camera) Plane {
        var out = self;
        out.storage = storage;
        out.buffer = null;
        return out;
    }

    // Gives back what this plane doesn't share with the one it came from.
    fn release(self: Plane, kept: Plane) void {
        if (self.buffer) |buffer| if (kept.buffer != buffer) buffer.release();
        if (self.storage.ptr != kept.storage.ptr) pages.release(Camera, self.storage);
        if (self.averages.ptr != kept.averages.ptr) pages.release(Linear, self.averages);
    }
};

const signed = @import("raw_shadows.zig");
const chroma = @import("raw_chroma.zig");
const raw_noise = @import("raw_noise.zig");
const pages = @import("pages.zig");
const rebuilt = @import("rebuilt_area.zig");
const measured = @import("camera_profiles.zig");
const Model = union(measured.Body) {
    r6: struct { cal: @import("r6_mosaic.zig").Calibration, geometry: @import("r6_geometry.zig").Geometry },
    canon5d4: struct { high_pedestal: bool, orientation: u16, shadows: canon.Shadows, highlight_curve: f64 = 0 },
    q3,
    gr3,
    iphone: @import("raw_iphone.zig").Calibration,
    a7iv: enum { compressed, lossless },
    zr,
    dng: enum { bayer, linear },
    arw: struct { red: [2]f64, standard_black: bool = true },
    nef: zr.Exposure,
    cr2,
    cr3: struct { headroom_ev: f64 },
    raf,
    bayer,
};

pub const Prepared = struct {
    model: Model,
    camera_profile: ?Profile = null,
    // File exposure may be explicitly zero. Only the reader knows.
    lens_warning: bool = false,
    iso_warning: ?enum { missing, conflicting, unreadable } = null,
    estimated_start: bool = false,
    estimated_white: bool = false,
    estimated_profile: bool = false,
    primary_only: bool = false,
    partial_damage: bool = false,
    input: Input = .{},
    colour: Plane = .{},
    // Only on a reduced frame that can follow the Noise slider.
    stages: ?*clean_mix.Stages = null,
    raw: []const u8 = &.{},
    mosaic: []u16 = &.{},
    // The unpacked file, until the cleaned frame has been made.
    sensor: []u16 = &.{},
    width: usize,
    height: usize,
    neutral: [3]f64,
    baseline: f64,
    iso: u32 = 0,
    black: u16 = 0,
    white: u16 = 0,
    rotation: Rotation = .none,
    reduced: bool = false,
    source: ?*const Prepared = null,
    /// ProPhoto codes of a finished picture instead of camera values. Only a double
    /// exposure takes them, as light.
    finished: bool = false,
    meter: tone.Meter = .{},
    he_iso: u16 = 0,
    reduced_raw: bool = false,
    sony_detail: bool = false,
    sony_mono: bool = true,
    full_long_edge: usize = 0,
    // Only for a panorama: stops that its values are held down to keep highlights.
    // The decoders finished its photos before they were joined.
    headroom: ?f64 = null,
    noise: ?raw_noise.Model = null,
    // A decoder can find no usable patches. Don't try again after
    // losing the positions of the sites it excluded.
    noise_sampled: bool = false,
    chroma_calibration: ?chroma.Calibration = null,
    spread: ?*preview.Spread = null,
    noise_curve: ?*preview.Curve = null,
    tables: ?*const preview.Tables = null,
    cube: ?*preview.Cube = null,
    cache: ?*PreviewCache = null,

    // Auto and the eyedropper take smaller pictures from the Develop
    // frame. Their response still describes the original reduction.
    pub fn copyNoiseCurve(self: *const Prepared) !?*preview.Curve {
        const curve = self.noise_curve orelse return null;
        const copy = try allocator.create(preview.Curve);
        copy.* = curve.*;
        return copy;
    }

    /// A section of the photo as a small photo of its own, in `samples` the caller
    /// keeps. Only the samples and the size are its own, everything else is this frame's.
    pub fn section(self: *const Prepared, samples: []Camera, part: rebuilt.Part) Prepared {
        var out = self.*;
        out.colour = self.colour.with(samples);
        out.colour.part = part;
        out.width, out.height = self.rotation.size(part.cols, part.rows);
        return out;
    }

    pub fn sensorWidth(self: *const Prepared) usize {
        return self.rotation.size(self.width, self.height)[0];
    }

    /// Whether the file holds a Bayer mosaic that can be cleaned.
    pub fn bayer(self: *const Prepared) bool {
        if (self.headroom != null) return false;
        return switch (self.model) {
            .raf => false,
            .iphone => |phone| phone.bayer,
            .dng => |layout| layout == .bayer,
            .arw, .a7iv, .canon5d4, .cr2, .nef => !self.reduced_raw,
            .zr, .r6, .cr3, .gr3, .q3, .bayer => true,
        };
    }

    pub fn sensorIndex(self: *const Prepared, x: usize, y: usize) usize {
        return self.rotation.inverse().index(x, y, self.width, self.height);
    }

    fn linearPhone(self: *const Prepared) bool {
        return self.model == .iphone and !self.model.iphone.bayer;
    }

    fn referenceWhite(self: *const Prepared) [3]f64 {
        var white = self.neutral;
        if (self.model == .r6) {
            for (&white, self.model.r6.cal.diagonal) |*v, scale| v.* /= scale;
        }
        return white;
    }

    // A landscape GR III crop occupies the prefix of the active allocation.
    pub fn pixels(self: *const Prepared, plane: Plane) []Camera {
        return plane.storage[0 .. self.width * self.height];
    }

    fn repair(self: *Prepared, set: *const @import("spot_record.zig").Set, change: ?*const RepairChange) !void {
        self.noise_curve = try self.source.?.copyNoiseCurve();
        var store = try Repairs.init(self);
        store.change = change;
        try @import("spots.zig").apply(store, self.width, self.height, @max(self.full_long_edge, self.width, self.height), set);
    }

    // Where the decoder leaves the noise it finds in the mosaic. A
    // profile in the file comes first. Below ISO 1600 we normally wait
    // for camera RGB, unless the decoder needs a repair mask.
    fn unmeasured(self: *Prepared) ?*?raw_noise.Model {
        return if (self.noise == null and self.iso >= raw_noise.minimum_measured_iso) &self.noise else null;
    }

    fn cameraNoise(self: *const Prepared) ?raw_noise.Model {
        if (self.noise_sampled) return null;
        return raw_noise.estimateCamera(self.pixels(self.colour), self.sensorWidth(), self.colour.scale);
    }
};

// Keep one plane for Develop. A full-size export borrows its own
// alternative interpolation for the duration of that render only.
fn alternate(frame: *const Prepared, mono: bool, standard: bool) !?Plane {
    if (frame.model == .canon5d4 or frame.model == .r6) return null;
    if (frame.model == .zr) {
        if (frame.raw.len == 0 or (!standard and !(mono and frame.iso != 100))) return null;
        return .{ .storage = try zr.cameraFrame(allocator, try zr.parse(frame.raw), if (mono) .shared else .local, null, 0, null) };
    }
    const high_iso_standard = standard and frame.model == .q3 and bayer.isoStrength(frame.iso) > 0;
    if (frame.raw.len == 0 or !(mono or high_iso_standard)) return null;
    const data = frame.raw;
    const camera = if (frame.model == .gr3)
        try ricoh.cameraFrame(allocator, try gr3.parse(data), .edge_green, null, null)
    else blk: {
        const geometry = try dng.q3SensorGeometry(data);
        const noise = sdr.q3Noise(if (mono) .monochrome else .prophoto, mono, frame.iso, true);
        break :blk try sdr.corrected(allocator, data, geometry.grid, frame.neutral, geometry.crop[2], geometry.crop[3], true, noise, null, null);
    };
    errdefer allocator.free(camera);
    return .{ .storage = camera, .floor = try sdr.estimateBlack(allocator, camera[0 .. frame.width * frame.height], .{}, frame.sensorWidth(), frame.neutral) };
}

// Keep only numbers. The caller may release the DNG immediately after prepare.
pub fn profileTransform(p: Profile, neutral: [3]f64, edits: Settings) !Transform {
    if (p.forward1 != null) {
        const white = if (edits.custom_white) try wb.custom(p, .{ edits.temperature, edits.tint }, @splat(1), neutral) else neutral;
        return Transform.init(p, p.model, if (edits.custom_white) edits.temperature else 0, white);
    }
    const kelvin, const forward, const white = if (edits.custom_white) blk: {
        const custom = try wb.customForward(p, neutral, .{ edits.temperature, edits.tint });
        break :blk .{ edits.temperature, custom.forward, custom.white };
    } else blk: {
        const shot = try wb.adaptedForward(p, neutral);
        break :blk .{ shot.kelvin, shot.forward, try @import("dcp_matrix.zig").cameraWhite(neutral) };
    };
    return .{
        .kelvin = kelvin,
        .forward = forward,
        .share = try wb.weight(p, kelvin),
        .neutral = white,
        .map1 = null,
        .map2 = null,
        .look = null,
    };
}

fn cameraTransform(frame: *const Prepared, edits: Settings) !Transform {
    if (frame.linearPhone()) {
        const phone = frame.model.iphone;
        const p, const capture = try @import("iphone_import.zig").embeddedWhite(phone.first, phone.second, phone.analog);
        var result = try profileTransform(p, capture, edits);
        // Linear DNG channels already include the capture gains.
        for (&result.neutral, capture) |*value, gain| value.* /= gain;
        return result;
    }
    return profileTransform(frame.camera_profile orelse return error.MissingProfile, frame.neutral, edits);
}

// A failed GPU command says nothing about the file or its compression.
fn cameraFailure(err: anyerror, status: c_int) c_int {
    return switch (err) {
        error.Metal => 14,
        error.InvalidStuffing, error.Truncated => 17,
        else => status,
    };
}

// Add already has the bytes. Follow the same camera readers as Develop,
// stopping before allocation and decompression when a preview is available.
pub export fn sg_raw_check(bytes: ?[*]const u8, len: usize) c_int {
    return decode((bytes orelse return 1)[0..len], null, .{ .built_in = true }, null);
}

test "Add rejects a CR2 whose primary strip has markers but no JPEG header" {
    const file = cr2.fixture();
    _ = try cr2.parse(&file);
    try std.testing.expectEqual(5, sg_raw_check(&file, file.len));
}

// Keep the reader's prefix table off the paths for unrelated cameras.
// The frame preparation borrows it for the duration of the decode.
noinline fn decodeBayer(comptime reader: type, comptime layout: c_int, data: []const u8, destination: ?*Prepared, options: Input, sensor: ?*signed.Grid) c_int {
    const camera = reader.parse(data) catch |err| return if (err == error.DamagedFile) 17 else layout;
    return prepareBayer(&camera, destination, options, sensor);
}

fn normalise(value: u16, black: u16, white: u16) u16 {
    const span: u32 = white - black;
    return @intCast((@as(u32, @min(value, white) -| black) * 65535 + span / 2) / span);
}

// The general pair still reads the light. The file's matrix gives the colour.
// On two measured charts the matrix alone falls 17 to 20% short of the real
// strength. A gain of 1.15 left the least error on both, and anything from 1.1
// to 1.2 is close. See docs/camera-profiles.md.
fn fileProfile(camera: anytype) ?Profile {
    if (!@hasField(@TypeOf(camera.*), "forward")) return null;
    var p = measured.all_sensors;
    p.forward1 = camera.forward orelse return null;
    strengthen(&p.forward1.?, 1.15);
    p.forward2 = p.forward1;
    return p;
}

fn prepareBayer(camera: anytype, destination: ?*Prepared, options: Input, sensor: ?*signed.Grid) c_int {
    if (!options.built_in or options.imported or options.detail) return 8;
    const frame = destination orelse return 0;
    const left, const top, const w, const h = camera.crop;
    const width, const height = camera.rotation.size(w, h);
    frame.* = .{
        .model = .bayer,
        .camera_profile = fileProfile(camera),
        .primary_only = if (@hasField(@TypeOf(camera.*), "primary_only")) camera.primary_only else false,
        .estimated_profile = true,
        .lens_warning = true,
        .iso = camera.iso,
        .rotation = camera.rotation,
        .width = width,
        .height = height,
        .neutral = camera.neutral,
        .baseline = 0,
    };
    const samples = allocator.alloc(u16, camera.width * camera.height) catch return 5;
    defer allocator.free(samples);
    camera.decode(allocator, samples) catch |err| return cameraFailure(err, 17);

    if (@TypeOf(camera.*) == @import("orf.zig").Input and camera.layout == .fields)
        frame.partial_damage = @import("orf.zig").erasedField(camera.stream, camera.width, camera.height);

    // Detect clipping in the original codes. Only rebuilding uses this
    // threshold. Keep the file's scale and all unclipped detail intact.
    const minimum_black = std.mem.min(u16, &camera.black);
    if (sensor) |grid| {
        const stop = @import("raw_clip.zig").sharedLevel(allocator, .{
            .raw = samples[top * camera.width + left ..],
            .stride = camera.width,
            .width = w,
            .height = h,
        }, minimum_black, camera.white) catch return 5;
        if (stop < camera.white) grid.stop = normalise(stop, minimum_black, camera.white);
    }

    const is_rw2_v4 = @TypeOf(camera.*) == @import("rw2.zig").Input and camera.layout == .packets;
    const defects = @import("rw2_defects.zig");
    const repairs: []const defects.Repair = if (is_rw2_v4)
        defects.find(allocator, samples, camera.width, camera.crop, camera.black, camera.white) catch return 5
    else
        &.{};
    defer allocator.free(repairs);
    const green = @import("bayer_green.zig");
    const green_shift = if (@TypeOf(camera.*) == @import("orf.zig").Input)
        green.measure(samples, camera.width, camera.crop, camera.black, camera.cfa, camera.white)
    else
        [4]i32{ 0, 0, 0, 0 };

    // Keep the original Bayer phase through the crop. Normalise each site
    // before reflection so unequal black levels follow the right colour.
    // With no pedestal, genuine shadows can reach zero. Require a longer gap.
    const gap: usize = if (minimum_black == 0) 256 else 64;
    // Healthy V4 predictions can reach 4097. V6 has a wider range.
    const ceiling: u16 = if (is_rw2_v4) 4098 else 65535;
    const active = samples[0 .. w * h];
    for (0..h) |y| {
        var low: usize = 0;
        const start = (top + y) * camera.width + left;
        for (samples[start..][0..w], 0..) |value, x| {
            const phase = 2 * ((y + top) & 1) + ((x + left) & 1);
            const black = camera.black[phase];
            const missing = if (minimum_black == 0) value == 0 else 2 * @as(u32, value) < black;
            low = if (missing) low + 1 else 0;
            if (low == gap or value > ceiling) frame.partial_damage = true;
            const code = normalise(value, black, camera.white);
            active[y * w + x] = if (green_shift[phase] == 0) code else green.apply(code, green_shift[phase]);
        }
    }
    for (repairs) |repair| active[repair.site] = normalise(repair.value, camera.black[repair.phase], camera.white);
    const red = (std.mem.indexOfScalar(u8, &camera.cfa, 0) orelse return 17) ^ (left & 1) ^ ((top & 1) << 1);
    bayer.reflect(u16, active, w, red);
    const pixels = allocator.alloc(Camera, active.len) catch return 5;
    frame.colour.storage = pixels;
    // The interpolator uses bounded red and blue weights. Keep the
    // original gains for As Shot, including under tungsten light.
    const weights = [3]f64{ @min(1, camera.neutral[0]), 1, @min(1, camera.neutral[2]) };
    const mosaic = @import("mosaic.zig").Mosaic.init(allocator, active, w, h, 0, 65535, weights, sensor) catch |err| return cameraFailure(err, 5);
    bayer.rggb(mosaic, pixels) catch |err| return cameraFailure(err, 5);
    frame.noise = if (camera.iso >= raw_noise.minimum_measured_iso) raw_noise.measure(mosaic, pixels) catch return 5 else raw_noise.estimate(mosaic);
    bayer.reflect(Camera, pixels, w, red);
    if (sensor) |grid| {
        const turned = grid.area.turned(allocator, ([_]Rotation{ .none, .mirror, .flip, .half })[red]) catch return 5;
        grid.setArea(allocator, turned);
    }
    return 0;
}

// Keep header validation and its temporary frame out of the sensor readers.
noinline fn decodeMerged(data: []const u8, json: []const u8, destination: ?*Prepared, options: Input) c_int {
    if (!options.built_in or options.imported or options.detail) return 8;
    const merged = @import("merged_file.zig");
    const status = @import("raw_support.zig").dngStatus;
    const frame = destination orelse {
        merged.check(data, json) catch |reason| return status(reason);
        return 0;
    };
    merged.read(data, json, frame, true) catch |reason| return status(reason);
    return 0;
}

fn decode(data: []const u8, destination: ?*Prepared, options: Input, sensor: ?*signed.Grid) c_int {
    // Before the cameras, whose name a panorama keeps.
    if (@import("merged_file.zig").record(data)) |record| return decodeMerged(data, record.json, destination, options);
    const support = @import("raw_support.zig");
    inline for (.{ @import("orf.zig"), @import("pef.zig"), @import("rw2.zig") }, .{ support.orf_layout, support.pef_layout, support.rw2_layout }) |reader, layout| {
        if (reader.recognises(data)) return decodeBayer(reader, layout, data, destination, options, sensor);
    }
    return decodeCamera(data, destination, options, sensor);
}

// Keep these readers' working space off the stack while parsing Bayer tables.
noinline fn decodeCamera(data: []const u8, destination: ?*Prepared, options: Input, sensor: ?*signed.Grid) c_int {
    if (std.mem.startsWith(u8, data, "FUJIFILMCCD-RAW ")) {
        if (!options.built_in or options.imported or options.detail) return 8;
        const raf = @import("raf.zig");
        const file = raf.Container.read(data) catch return 1;
        const camera = raf.Sensor.read(file) catch return 1;
        const frame = destination orelse return 0;
        const w, const h = camera.rotation.size(camera.width, camera.height);
        frame.* = .{
            .model = .raf,
            .estimated_white = camera.estimated_white,
            .lens_warning = camera.lens_warning,
            .camera_profile = measured.all_sensors,
            .estimated_profile = true,
            .iso = camera.iso,
            .rotation = camera.rotation,
            .width = w,
            .height = h,
            .neutral = camera.neutral,
            .baseline = camera.baseline,
        };
        frame.colour.storage = wrap(camera.cameraFrame(allocator, file) catch |err| return cameraFailure(err, 5));
        return 0;
    }
    if (cr2.inspect(data)) |photo| {
        switch (photo) {
            .five => |input| {
                if (input.multiple) return 11;
                const frame = destination orelse {
                    input.checkHeader() catch return 5;
                    return 0;
                };
                if (options.imported and (!input.uprightIso100() or options.detail)) return 8;
                if (options.detail and (input.iso < 2500 or input.iso > 8000)) return 9;
                const w, const h = input.dimensions();
                const pair = !options.built_in and input.uprightIso100();
                var shadows = canon.Shadows{};
                const source = canon.cameraFrame(allocator, input, options.imported, options.detail, if (pair) &shadows else null, sensor) catch |err| {
                    return if (err == error.ExpectedHighPedestal) 9 else cameraFailure(err, 5);
                };
                const curve = pair and !@import("canon_mono.zig").needsShoulder(bare(source.pixels), w, input.neutral);
                frame.* = .{
                    .lens_warning = input.lens_warning,
                    .model = .{ .canon5d4 = .{
                        .high_pedestal = source.high_pedestal,
                        .orientation = input.orientation,
                        .shadows = shadows,
                        .highlight_curve = if (curve) 1 - shadows.weight else 0,
                    } },
                    .width = w,
                    .height = h,
                    .neutral = input.neutral,
                    .reduced_raw = input.reduced != null,
                    .baseline = if (input.reduced != null) 0.20 else 0.35,
                    .rotation = (Rotation.fromTag(input.orientation) catch unreachable).afterPortrait(),
                    .iso = input.iso,
                    .noise = source.noise,
                    .colour = .{ .storage = source.pixels },
                };
                // Lifted high-pedestal Monochrome also reads the masked sensor.
                if (!source.high_pedestal or options.detail or options.imported) return 0;
            },
            .general => |input| {
                const frame = destination orelse return 0;
                if (options.imported or options.detail) return 8;
                const w, const h = input.rotation.size(input.w, input.h);
                frame.* = .{
                    .model = .cr2,
                    .reduced_raw = input.mosaic == null,
                    .lens_warning = input.lens_warning,
                    .estimated_white = input.neutral == null,
                    .estimated_profile = true,
                    .iso = input.iso,
                    .rotation = input.rotation,
                    .width = w,
                    .height = h,
                    .neutral = input.neutral orelse (canon.daylight(measured.all_sensors) catch return 4),
                    .baseline = input.baseline,
                };
                frame.colour.storage = allocator.alloc(Camera, w * h) catch return 5;
                frame.noise = canon.general(allocator, input, frame.neutral, frame.colour.storage, sensor) catch |err| {
                    if (err == error.UnsupportedJpeg and input.mosaic == null) return 16;
                    return cameraFailure(err, 5);
                };
                const valid = @import("canon_illumination.zig").correct(allocator, input.illumination, frame.colour.storage, input.w, sensor, .cr2) catch |err| return cameraFailure(err, 5);
                if (!valid) frame.lens_warning = true;
                return 0;
            },
        }
    } else |cr2_err| if (cr2_err == error.ReducedColour) {
        return 16;
    } else if (cr2_err == error.MultipleExposure) {
        return 11;
    } else if (@import("r6_mosaic.zig").Five.read(data)) |five| {
        const frame = destination orelse return 0;
        if (options.imported or options.detail) return 8;
        const w, const h = five.rotation.size(cr2.width, cr2.height);
        // The converted white and exposure are already in the DNG.
        // The second masked decode for native CR2 is unavailable here.
        var file = five;
        const pixels = file.cameraFrame(allocator, sensor) catch |err| return cameraFailure(err, 5);
        frame.* = .{
            .model = .{ .canon5d4 = .{ .orientation = file.rotation.tag(), .high_pedestal = false, .shadows = .{} } },
            .width = w,
            .height = h,
            .rotation = file.rotation.afterPortrait(),
            .neutral = file.neutral,
            .iso = file.iso,
            .noise = file.noise,
            .baseline = file.baseline,
            .colour = .{ .storage = pixels },
        };
        return 0;
    } else |_| if (r6.inspect(data)) |source| {
        const frame = destination orelse return 0;
        if (options.imported or options.detail) return 8;
        var file = source;
        const w, const h = file.dimensions();
        const cal = file.cal;
        const general = file.general != null;
        frame.* = .{
            .model = if (general)
                .{ .cr3 = .{ .headroom_ev = cal.levels.headroom_ev } }
            else
                .{ .r6 = .{ .cal = cal, .geometry = file.geometry } },
            .estimated_profile = general,
            .estimated_white = cal.estimated_white,
            .iso = cal.levels.iso,
            .rotation = cal.rotation,
            .width = w,
            .height = h,
            .neutral = cal.neutral,
            .baseline = cal.baseline,
        };
        frame.colour.storage = pages.buffer(allocator, Camera, w * h) catch return 5;
        frame.colour.floor = r6.prepare(data, &file, options.lens, frame.colour.storage, sensor) catch |err| {
            return if (err == error.UnsupportedLens) 1 else cameraFailure(err, 5);
        };
        frame.noise = file.cal.noise;
        frame.lens_warning = file.cal.lens_warning;
        return 0;
    } else |cr3_err| if (cr3_err == error.BurstRoll) {
        return 15;
    } else if (gr3.parse(data)) |input| {
        const frame = destination orelse return 0;
        const w, const h = input.dimensions();
        frame.* = .{
            .model = .gr3,
            .camera_profile = gr3.cameraProfile(data) catch null,
            .width = w,
            .height = h,
            .neutral = input.neutral,
            .baseline = input.baseline,
            .rotation = (Rotation.fromTag(input.orientation) catch unreachable).afterPortrait(),
            .iso = gr3.importIso(data) catch 0,
            .noise = input.noise,
            .black = input.black,
            .white = input.white,
        };
        if (options.detail and (!options.imported or !@import("gr3_detail.zig").supported(frame.iso, frame.black, frame.white))) return 9;
        const directional = options.imported and (sdr.gr3Shoulder(input.neutral, @exp2(input.baseline), .imported, frame.iso, false) catch return 4) == null;
        frame.colour.storage = ricoh.cameraFrame(allocator, input, if (directional) .directional else .profile, frame.unmeasured(), sensor) catch |err| return cameraFailure(err, 5);
        if (options.imported) return 0;
    } else |_| if (@import("iphone_dng.zig").parse(data)) |input| {
        const frame = destination orelse return 0;
        if (options.imported or options.detail) return 8;
        const phone = @import("iphone_frame.zig");
        const camera = phone.cameraFrame(allocator, &input) catch |err| return if (err == error.UnsupportedJxl) 1 else 5;
        const calibration = @import("raw_iphone.zig").Calibration.init(data, &input, camera) catch {
            allocator.free(camera);
            return 5;
        };
        frame.* = .{
            .model = .{ .iphone = calibration },
            .iso = input.iso,
            .noise = input.noise_profile,
            .width = input.rotation.size(input.tiles.height, input.tiles.width)[0],
            .height = input.rotation.size(input.tiles.height, input.tiles.width)[1],
            .rotation = input.rotation,
            .neutral = @splat(1),
            .baseline = input.baseline,
            .colour = .{ .storage = wrap(camera) },
        };
        return 0;
    } else |_| if (@import("iphone_mosaic.zig").parse(data)) |input| {
        const frame = destination orelse return 0;
        if (options.imported or options.detail) return 8;
        frame.* = .{
            .lens_warning = input.lens_warning,
            .model = .{ .iphone = .{ .model = input.model, .first = input.profile.matrix1.?, .second = input.profile.matrix2.?, .analog = @splat(1), .embedded = null, .sites = &.{}, .bayer = true } },
            .iso = input.iso,
            .noise = input.noise,
            .camera_profile = input.profile,
            .rotation = input.rotation,
            .width = input.rotation.size(input.width, input.height)[0],
            .height = input.rotation.size(input.width, input.height)[1],
            .neutral = input.neutral,
            .baseline = input.baseline,
        };
        frame.colour.storage = input.cameraFrame(allocator, &frame.lens_warning, sensor) catch |err| return cameraFailure(err, 5);
        return 0;
    } else |phone_err| if (phone_err == error.UnsupportedOpcode) {
        return 13;
    } else if (phone_err == error.InvalidOpcode) {
        return 5;
    } else if (@import("arw2_input.zig").parse(data)) |input| {
        const frame = destination orelse return 0;
        const mode: @import("arw2_render.zig").Mode = if (options.signed_noise) .signed else if (options.detail) .colour else .directional;
        if (!input.reference() and (mode != .directional or options.imported)) return 8;
        if (mode != .directional and (input.layout != .lossless or input.iso != 12800)) return 9;
        if (options.imported and mode == .colour) return 8;
        const lens = if (options.imported) blk: {
            const rows = options.shading_rows orelse return 10;
            if (options.row_count == 0 or options.row_count > 512 or options.zoom != (input.layout == .lossless)) return 10;
            const focal, const aperture = input.lensSettings() catch return 1;
            break :blk shading.interpolate(focal, aperture, options.zoom, rows[0..options.row_count]) catch return 10;
        } else null;
        const sony = @import("sony_frame.zig");
        frame.* = .{
            .estimated_start = input.estimated,
            .estimated_white = input.estimated_white,
            .estimated_profile = input.estimated_profile,
            .camera_profile = if (input.profile) |p| p.matrices else null,
            .model = if (input.profile) |p| .{ .arw = .{
                .red = p.red,
                .standard_black = input.pedestal == @import("arw2_input.zig").black[0],
            } } else .{ .a7iv = if (input.layout == .lossless) .lossless else .compressed },
            .rotation = input.rotation,
            .width = input.rotation.size(input.area[2], input.area[3])[0],
            .height = input.rotation.size(input.area[2], input.area[3])[1],
            .neutral = input.neutral,
            .baseline = if (input.profile) |p| p.baseline(input.iso) else sdr.sony_baseline,
            .reduced_raw = input.layout == .reduced,
            .sony_detail = input.supportsDetail(),
            .sony_mono = input.controlled() and mode == .directional,
            .iso = input.iso,
        };
        if (options.signed_noise and !options.imported) {
            const w, const h = input.rawSize();
            frame.mosaic = allocator.alloc(u16, w * h) catch return 5;
        }
        frame.colour.storage = sony.corrected(allocator, &input, mode, if (lens) |*values| values else null, if (frame.mosaic.len != 0) frame.mosaic else null, frame.unmeasured(), sensor, &frame.lens_warning) catch |err| return cameraFailure(err, 5);
        return 0;
    } else |_| if (zr.parse(data)) |input| {
        const frame = destination orelse {
            zr.checkHeader(input) catch return 1;
            return 0;
        };
        if (options.detail) return 8;
        const w, const h = input.rotation.size(input.size[0], input.size[1]);
        const iso = input.iso;
        const calibrated = input.codec == .info and !input.estimated and input.black == 1008 and dng.isZr(input.root);
        if (!calibrated and options.imported) return 8;
        frame.* = .{
            .model = if (calibrated) .zr else .{ .nef = input.exposure() },
            .lens_warning = input.lens_warning,
            .estimated_profile = !calibrated,
            .estimated_white = input.estimated_white,
            .reduced_raw = input.codec == .small,
            .rotation = input.rotation,
            .width = w,
            .height = h,
            .neutral = input.neutral,
            .baseline = if (calibrated) sdr.zr_baseline else 0,
            .iso = iso,
        };
        if (!calibrated) {
            frame.colour.storage = zr.generalFrame(allocator, input, &frame.noise, iso, sensor) catch |err| return cameraFailure(err, 5);
            return 0;
        }
        const directions = sdr.zrLosslessDirections(iso, true);
        frame.colour.storage = zr.cameraFrame(allocator, input, directions, &frame.noise, iso, sensor) catch |err| return cameraFailure(err, 5);
        if (options.imported) {
            frame.colour.floor = 0.5 * (sdr.estimateBlack(allocator, frame.pixels(frame.colour), .{}, frame.sensorWidth(), input.neutral) catch return 6);
            return 0;
        }
    } else |zr_err| {
        if (zr_err == error.HighEfficiency) return 12;
        const grid = dng.q3SensorGeometry(data) catch {
            const root = dng.Ifd.root(data) catch return 1;
            if (root.find(50706) == null) return 1;
            if (options.imported or options.detail or options.srgb or options.lens) return 8;
            const reader = @import("dng_reader.zig");
            const status = @import("raw_support.zig").dngStatus;
            if (reader.checkedCamera(root) catch return 5) return status(reader.checkedProblem(root));
            // Untuned DNGs need their developed dimensions even at Add.
            const frame = destination orelse return 1;
            frame.* = reader.prepare(root, sensor) catch |reason| return status(reason);
            return 0;
        };
        const cal = dng.q3Calibration(data) catch return 3;
        const frame = destination orelse {
            const strip = dng.q3Strip(data) catch return 1;
            return if (strip.len == 0) 5 else 0;
        };
        const rotation = Rotation.fromTag(grid.orientation) catch return 1;
        const w, const h = rotation.size(grid.crop[2], grid.crop[3]);
        const reading = dng.q3ImportIso(data);
        const iso = reading catch 0;
        if (options.detail and (!options.imported or (!(iso >= 100 and iso <= 500) and !@import("q3_import_noise.zig").supported(iso)))) return 9;
        frame.* = .{
            .model = .q3,
            .estimated_start = cal.estimated,
            .lens_warning = grid.lens_warning,
            .iso_warning = if (reading) |_| null else |err| switch (err) {
                error.MissingTag => .missing,
                error.ConflictingIso => .conflicting,
                error.InvalidHeader, error.InvalidDirectory, error.InvalidOffset, error.UnsupportedType, error.UnsupportedDng => .unreadable,
            },
            .camera_profile = cal.profile,
            .noise = cal.noise,
            .noise_sampled = cal.has_list,
            .rotation = rotation,
            .width = w,
            .height = h,
            .neutral = cal.neutral,
            .baseline = 0,
            .iso = if (iso == 0) raw_noise.q3Iso(cal.noise) else iso,
        };
        const infer = iso == 0 and cal.noise == null;
        const model = if (infer or (cal.has_list and cal.noise == null)) &frame.noise else frame.unmeasured();
        const colour = sdr.q3Noise(if (options.srgb) .srgb else if (options.imported) .imported else .prophoto, !options.srgb, if (options.srgb) 0 else frame.iso, true);
        frame.colour.storage = sdr.corrected(allocator, data, grid.grid, cal.neutral, grid.crop[2], grid.crop[3], !options.srgb, colour, model, sensor) catch |err| return cameraFailure(err, 5);
        if (infer) {
            frame.iso = raw_noise.q3Iso(frame.noise);
            // Use the same low-gain noise treatment as a tagged picture.
            if (frame.iso < raw_noise.minimum_measured_iso and !cal.has_list) frame.noise = null;
        }
        if (options.imported or options.srgb) return 0;
        if (!(frame.iso >= 100 and frame.iso <= 500) and bayer.isoStrength(frame.iso) == 0) return 0;
    }
    // Only reference profiles can request another interpolation.
    if (!options.built_in) destination.?.raw = allocator.dupe(u8, data) catch return 5;
    return 0;
}

// Nothing to release yet, whatever a decoder does next.
fn blank() !*Prepared {
    const frame = try allocator.create(Prepared);
    frame.* = .{ .model = .q3, .width = 0, .height = 0, .neutral = @splat(1), .baseline = 0 };
    return frame;
}

pub export fn sg_raw_prepare(bytes: ?[*]const u8, len: usize, options: ?*const Input, out: ?*?*Prepared, w: ?*usize, h: ?*usize) c_int {
    if (bytes == null or out == null or w == null or h == null) return 1;
    const frame = blank() catch return 5;
    const input = if (options) |value| value.* else Input{};
    if ((input.shading_rows != null or input.row_count != 0 or input.zoom) and !input.imported) {
        allocator.destroy(frame);
        return 10;
    }
    var grid = signed.Grid{};
    defer grid.deinit(allocator);
    // Reference reconstructions read the mosaic their own way. They get
    // neither shadow corrections nor rebuilt highlights.
    const use_grid = input.built_in and !(input.imported or input.lens or input.srgb or input.detail or input.signed_noise);
    grid.keep = use_grid and input.keeps_sensor;
    var status = decode(bytes.?[0..len], frame, input, if (use_grid) &grid else null);
    // Only diagnose a refused layout. Successful DNG decodes have
    // already validated their strips or tiles before reading pixels.
    const support = @import("raw_support.zig");
    if ((status == 1 or support.sg_raw_problem(status) != null) and support.sg_raw_damaged(bytes, len)) status = 5;
    frame.input = input;
    frame.input.shading_rows = null;
    if (status == 0) frame.colour.scale = grid.scale;
    if (status == 0 and (input.signed_noise or input.row_count != 0 or input.shading_rows != null or input.zoom) and frame.model != .a7iv) {
        sg_raw_release(frame);
        return 8;
    }
    if (status == 0 and ((input.lens and frame.model != .r6) or (input.srgb and (frame.model != .q3 or input.imported)))) {
        sg_raw_release(frame);
        return 8;
    }
    if (status != 0) {
        sg_raw_release(frame);
        return status;
    }
    if (sg_raw_estimated_white(frame) and frame.headroom == null) {
        frame.neutral = canon.estimateWhite(bare(frame.pixels(frame.colour)), frame.sensorWidth(), frame.neutral);
    }
    const calibration = measured.cameras.get(frame.model);
    if (frame.noise == null and frame.headroom == null) {
        const calibrated = switch (frame.model) {
            .r6 => |v| v.cal.levels.black == 2048,
            .canon5d4 => |v| v.high_pedestal,
            else => true,
        };
        if (frame.iso == 0 and calibration.noise_curve) {
            frame.noise = frame.cameraNoise();
        } else if (calibrated) frame.noise = raw_noise.measured(frame.model, frame.iso);
    }
    if (calibration.matrices) |p| {
        // An ORF can bring its own matrix, and so can a panorama made from it.
        if (frame.model != .bayer or (frame.camera_profile orelse p).forward1 == null) frame.camera_profile = p;
    }
    // Lossless ZR uses sensor black. Linear DNG black needs its module profile.
    if (calibration.estimate_floor) {
        const paired = frame.model == .gr3 and input.imported and @import("gr3_detail.zig").supported(frame.iso, frame.black, frame.white);
        frame.colour.floor = sdr.estimateFloor(allocator, frame.pixels(frame.colour), frame.colour.scale, frame.sensorWidth(), frame.neutral, if (paired) .gr3_import else .standard) catch {
            sg_raw_release(frame);
            return 6;
        };
    }
    if (frame.model == .q3 and input.imported and bayer.isoStrength(frame.iso) > 0) {
        @import("camera_guide.zig").filter(allocator, bare(frame.pixels(frame.colour)), frame.sensorWidth(), frame.neutral, bayer.isoStrength(frame.iso)) catch {
            sg_raw_release(frame);
            return 6;
        };
    }
    if (frame.model == .a7iv and input.imported and input.signed_noise) {
        @import("camera_guide.zig").filter(allocator, bare(frame.pixels(frame.colour)), frame.sensorWidth(), frame.neutral, 1) catch {
            sg_raw_release(frame);
            return 6;
        };
    }
    if (calibration.pooled_black and !input.imported and !input.lens) {
        frame.colour.pooled = sdr.pooledBlack(allocator, frame.pixels(frame.colour), frame.colour.scale, frame.sensorWidth(), frame.neutral) catch {
            sg_raw_release(frame);
            return 6;
        };
    }
    return publish(frame, out.?, w.?, h.?, &grid);
}

pub fn colourCalibration(frame: *const Prepared) !?chroma.Calibration {
    const model = frame.noise orelse frame.cameraNoise() orelse return null;
    // Filtering comes before profile choice and is shared by virtual copies.
    const t = try cameraTransform(frame, .{});
    var weights: [3]f32 = undefined;
    for (&weights, 0..) |*v, i| v.* = @floatCast(t.forward[3 + i] / t.neutral[i]);
    var cal = chroma.Calibration.init(model, weights, t.neutral, frame.iso) orelse return null;
    // Sparse red and blue sites leave colour speckles even when the
    // interpolated frame measures below the Bayer shot-noise threshold.
    if (frame.model == .raf) cal.visible = 1;
    return cal;
}

fn finishColour(frame: *const Prepared, cal: *const chroma.Calibration, plane: Plane) !void {
    try @import("bayer_colour.zig").finish(frame.pixels(plane), frame.sensorWidth(), .{
        .weights = cal.weights,
        .shot = cal.shot[1],
        .read = cal.read[1],
        .red = @floatCast(frame.neutral[0]),
        .blue = @floatCast(frame.neutral[2]),
        .knee = frame.colour.scale.knee,
    });
}

fn publish(frame: *Prepared, out: *?*Prepared, w: *usize, h: *usize, grid: *signed.Grid) c_int {
    if (frame.input.built_in and !frame.input.imported) {
        frame.chroma_calibration = colourCalibration(frame) catch {
            sg_raw_release(frame);
            return 4;
        };
        if (frame.chroma_calibration) |*cal| {
            const width, const height = frame.rotation.size(frame.width, frame.height);
            // Finish the Bayer colour estimate once the lens has aligned
            // the channels. No profile, metering or colour edits yet.
            if (frame.bayer()) finishColour(frame, cal, frame.colour) catch |err| {
                sg_raw_release(frame);
                return cameraFailure(err, 5);
            };
            signed.finish(allocator, grid.*, cal, width, height) catch {
                sg_raw_release(frame);
                return 5;
            };
        }
    }
    frame.colour.area = grid.area;
    grid.area = &rebuilt.none;
    frame.sensor = grid.sensor;
    grid.sensor = &.{};
    const pixels = frame.pixels(frame.colour);
    const reading = if (comptime @import("builtin").os.tag == .macos and !@import("builtin").is_test)
        @import("preview.zig").meterCamera(&frame.colour.buffer, pixels, frame.colour.scale, frame.sensorWidth(), grid.most)
    else
        tone.estimate(allocator, pixels, frame.colour.scale, frame.sensorWidth(), grid.most);
    frame.meter = reading catch |err| {
        sg_raw_release(frame);
        return cameraFailure(err, 6);
    };
    if (frame.headroom) |ev| {
        frame.meter.bright = @min(1, frame.meter.bright * @exp2(ev));
        frame.meter.dark = @min(1, frame.meter.dark * @exp2(ev));
    }
    w.* = frame.width;
    h.* = frame.height;
    out.* = frame;
    return 0;
}

pub export fn sg_raw_partial_damage(frame: *const Prepared) bool {
    return frame.partial_damage;
}

pub export fn sg_raw_primary_only(frame: *const Prepared) bool {
    return frame.primary_only;
}

/// Decodes the file again and cleans its mosaic before the colours are
/// interpolated. Everything a decoder finds out comes from `src`, which has
/// to outlive the result. `out` stays null without a Bayer mosaic.
pub export fn sg_raw_clean(src: *Prepared, bytes: [*]const u8, len: usize, cancelled: ?*const fn () callconv(.c) bool, out: *?*Prepared) c_int {
    if (!sg_raw_cleans(src)) return 0;
    if (src.reduced or src.source != null) return 2;
    var request = @import("clean.zig").Request{ .body = src.model, .iso = src.iso, .noise = src.noise, .cancelled = cancelled };
    var grid = signed.Grid{ .cleaning = &request, .sensor = src.sensor };
    defer grid.deinit(allocator);
    src.sensor = &.{};
    const twin = blank() catch return 5;
    defer sg_raw_release(twin);
    const status = decode(bytes[0..len], twin, src.input, &grid);
    if (request.stopped) return 9;
    if (status != 0) return status;
    if (!request.done) return 0;
    if (twin.width != src.width or twin.height != src.height or !std.meta.eql(grid.scale, src.colour.scale)) return 5;
    return finishClean(src, twin, grid.most, out);
}

// Keep the colour calibration tables off the decoder's stack.
noinline fn finishClean(src: *const Prepared, twin: *Prepared, most: u32, out: *?*Prepared) c_int {
    if (src.chroma_calibration) |*cal| finishColour(src, cal, twin.colour) catch |err| return cameraFailure(err, 5);
    const dst = allocator.create(Prepared) catch return 5;
    dst.* = src.*;
    dst.source = src;
    if (src.chroma_calibration) |cal| dst.chroma_calibration = cal.cleaned(allocator) catch {
        allocator.destroy(dst);
        return 5;
    };
    dst.colour = src.colour.with(twin.colour.storage);
    twin.colour.storage = &.{};
    if (comptime @import("builtin").os.tag == .macos and !@import("builtin").is_test) {
        // Colour Noise starts from the means that come with the reading.
        _ = @import("preview.zig").meterCamera(&dst.colour.buffer, dst.pixels(dst.colour), dst.colour.scale, dst.sensorWidth(), most) catch |err| {
            sg_raw_release(dst);
            return cameraFailure(err, 6);
        };
    }
    out.* = dst;
    return 0;
}

/// Whether Noise can work on this photo's mosaic.
pub export fn sg_raw_cleans(frame: *const Prepared) bool {
    return frame.input.built_in and !frame.input.imported and frame.bayer();
}

const clean_mix = @import("clean_mix.zig");

/// Mixes the cleaned frame into one that nobody else holds yet, after Colour
/// Noise and before repairs. A failure can leave half of it mixed.
pub export fn sg_raw_mix(frame: *Prepared, mix: *const clean_mix.Mix) c_int {
    const clean = mix.clean orelse return 2;
    if (frame.reduced or clean.width != frame.width or clean.height != frame.height) return 2;
    if (!mix.valid()) return 8;
    if (frame.source) |src| if (src.colour.storage.ptr == frame.colour.storage.ptr) {
        frame.colour.storage = pages.duplicate(Camera, src.colour.storage) catch return 5;
        frame.colour.buffer = null;
    };
    mix.into(allocator, frame.*, frame.pixels(frame.colour), null) catch |err| return cameraFailure(err, 5);
    return 0;
}

/// Reduces three stages of Noise at once. Every setting between is then a
/// matter of the reduced frame, quick enough for a drag.
pub export fn sg_raw_reduce_stages(src: *const Prepared, w: usize, h: usize, mix: *const clean_mix.Mix, out: *?*Prepared) c_int {
    const clean = mix.clean orelse return 2;
    if (src.source != null) return 2;
    if (!mix.valid()) return 8;
    // A photo with an edge under 8 pixels is never metered, so it has no buffers.
    if (src.colour.buffer != null and clean.colour.buffer != null) return reduce(src, w, h, out, false, mix.filter(src), clean);
    var frames: [3]?*Prepared = @splat(null);
    defer for (frames) |frame| sg_raw_release(frame);
    var status = colourReduce(src, w, h, mix.settings(), &frames[0]);
    if (status == 0) status = colourReduce(clean, w, h, mix.settings(), &frames[2]);
    if (status == 0) {
        var full: ?*Prepared = null;
        defer sg_raw_release(full);
        status = sg_raw_colour(src, mix.colour, mix.detail, mix.smoothness, &full);
        var middle = mix.*;
        middle.amount = clean_mix.Stages.middle;
        middle.masks = null;
        if (status == 0) status = sg_raw_mix(full.?, &middle);
        if (status == 0) status = sg_raw_reduce(full, w, h, &frames[1]);
    }
    if (status != 0) return status;
    const dst = frames[0].?;
    const held = clean_mix.Stages.init(allocator, dst.colour.averages.len) catch return 5;
    dst.stages = held;
    for (frames, &held.curves, 0..) |frame, *curve, i| {
        @memcpy(held.averages[i * dst.colour.averages.len ..][0..dst.colour.averages.len], frame.?.colour.averages);
        if (frame.?.noise_curve) |found| curve.* = found.*;
    }
    frames[0] = null;
    out.* = dst;
    return 0;
}

/// The reduced frame at one setting of Noise and its masks.
pub export fn sg_raw_stage(src: *const Prepared, amount: f32, masks: ?*@import("masks.zig").Set, out: *?*Prepared) c_int {
    const held = src.stages orelse return 2;
    if (!(amount >= 0 and amount <= 100)) return 8;
    const dst = allocator.create(Prepared) catch return 5;
    dst.* = src.*;
    dst.source = src;
    dst.stages = null;
    dst.cube = null;
    dst.spread = null;
    dst.cache = null;
    dst.noise_curve = null;
    dst.colour.averages = pages.buffer(allocator, Linear, src.colour.averages.len) catch {
        allocator.destroy(dst);
        return 5;
    };
    held.mix(src.*, amount, masks, dst.colour.averages) catch |err| {
        sg_raw_release(dst);
        return cameraFailure(err, 5);
    };
    if (src.noise_curve != null) dst.noise_curve = held.curve(allocator, amount) catch {
        sg_raw_release(dst);
        return 5;
    };
    out.* = dst;
    return 0;
}

pub export fn sg_raw_lens_warning(frame: *const Prepared) bool {
    return frame.lens_warning;
}

pub export fn sg_raw_iso_warning(frame: *const Prepared) ?[*:0]const u8 {
    return switch (frame.iso_warning orelse return null) {
        .missing => "ISO is missing.",
        .conflicting => "The two ISO values don’t agree.",
        .unreadable => "ISO couldn’t be read.",
    };
}

pub export fn sg_raw_estimated(frame: *const Prepared) bool {
    return frame.estimated_white or frame.estimated_start or frame.estimated_profile;
}

pub export fn sg_raw_estimated_white(frame: *const Prepared) bool {
    return frame.estimated_white;
}

pub export fn sg_raw_camera(frame: *const Prepared) [*:0]const u8 {
    return @tagName(frame.model);
}

// Borrow the immutable native frame. The optional new plane is the only
// extra storage. Both profiles and the preview reduce from this same grid.
pub export fn sg_raw_colour(src: *const Prepared, amount: f32, detail: f32, smoothness: f32, out: *?*Prepared) c_int {
    if (src.reduced or src.source != null or src.input.imported) return 2;
    for ([_]f32{ amount, detail, smoothness }) |value| if (!(value >= 0 and value <= 100)) return 8;
    const dst = allocator.create(Prepared) catch return 5;
    dst.* = src.*;
    dst.source = src;
    if (amount > 0) {
        const pixels = src.pixels(src.colour);
        const w = src.sensorWidth();
        const calibration = if (src.input.built_in) src.chroma_calibration else colourCalibration(src) catch {
            allocator.destroy(dst);
            return 4;
        };
        if (calibration) |*cal| {
            const settings = stages.Settings{ .chroma = amount, .chroma_detail = detail, .smoothness = smoothness };
            const plane = chroma.apply(allocator, pixels, src.colour.scale, w, cal, &settings, &dst.colour.buffer) catch |err| {
                allocator.destroy(dst);
                return cameraFailure(err, 5);
            };
            if (plane) |data| dst.colour.storage = data;
        }
    }
    out.* = dst;
    return 0;
}

// A fresh export frame has no reader that can ask for a different amount.
// Transfer the filtered pixels before allocating the full-size render.
pub export fn sg_raw_export_colour(frame: *Prepared, amount: f32, detail: f32, smoothness: f32) c_int {
    var filtered: ?*Prepared = null;
    const status = sg_raw_colour(frame, amount, detail, smoothness, &filtered);
    if (status != 0) return status;
    const result = filtered.?;
    if (frame.colour.storage.ptr != result.colour.storage.ptr) {
        if (frame.colour.buffer) |buffer| buffer.release();
        frame.colour.buffer = result.colour.buffer;
        pages.discard(allocator, frame.colour.storage);
        frame.colour.storage = result.colour.storage;
    }
    allocator.destroy(result);
    return 0;
}

const RepairChange = extern struct {
    frame: *const Prepared,
    spots: *const @import("spot_record.zig").Set,
};

const Repairs = struct {
    frame: *Prepared,
    forward: [3]@Vector(3, f64),
    inverse: [3]@Vector(3, f64),

    change: ?*const RepairChange = null,

    const patch = @import("spot_patch.zig");

    pub fn reuse(self: Repairs, image: patch.Image, set: *const @import("spot_record.zig").Set, reach: []const [2]patch.Box) !?[]bool {
        const prior = self.change orelse return null;
        if (prior.frame.source != self.frame.source) return null;
        return try @import("spots.zig").affected(image, reach, prior.spots, set);
    }

    // Keep the exact codes. A round trip through linear RGB can change them.
    pub fn copy(self: Repairs, box: patch.Box) void {
        const prior = self.change.?.frame.colour;
        for (box.y..box.y + box.height) |y| for (box.x..box.x + box.width) |x| {
            const i = self.frame.sensorIndex(x, y);
            if (prior.averages.len != 0) {
                self.frame.colour.averages[i] = prior.averages[i];
            } else self.frame.colour.storage[i] = prior.storage[i];
        };
    }

    // Judge a repair in the photo's own light at 0 EV, whatever the sliders say.
    fn init(frame: *Prepared) !Repairs {
        const t = try cameraTransform(frame, .{});
        const gain = @exp2(frame.baseline) / 65535;
        var result = Repairs{ .frame = frame, .forward = undefined, .inverse = undefined };
        for (&result.forward, 0..) |*column, c| {
            var unit = [3]f64{ 0, 0, 0 };
            unit[c] = gain;
            column.* = try @import("dcp_matrix.zig").applyForward(t.forward, t.neutral, unit);
        }
        const a, const b, const c = result.forward;
        const det = @reduce(.Add, a * cross(b, c));
        if (!(@abs(det) > 0)) return error.InvalidMatrix;
        const rows = [3]@Vector(3, f64){ cross(b, c), cross(c, a), cross(a, b) };
        inline for (&result.inverse, 0..) |*column, i| column.* = @as(@Vector(3, f64), .{ rows[0][i], rows[1][i], rows[2][i] }) / @as(@Vector(3, f64), @splat(det));
        return result;
    }

    fn cross(a: @Vector(3, f64), b: @Vector(3, f64)) @Vector(3, f64) {
        return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
    }

    fn apply(columns: [3]@Vector(3, f64), v: [3]f64) @Vector(3, f64) {
        var sum: @Vector(3, f64) = @splat(0);
        for (columns, v) |column, x| sum += column * @as(@Vector(3, f64), @splat(x));
        return sum;
    }

    pub fn read(self: *const Repairs, x: usize, y: usize) [3]f32 {
        const i = self.frame.sensorIndex(x, y);
        const plane = self.frame.colour;
        const code: [3]f64 = if (plane.averages.len != 0) @as(@Vector(3, f32), plane.averages[i]) else blk: {
            break :blk @as(@Vector(3, f64), @floatFromInt(plane.scale.openRgb(plane.storage[i])));
        };
        return @as(@Vector(3, f32), @floatCast(apply(self.forward, code)));
    }

    pub fn write(self: *const Repairs, x: usize, y: usize, value: [3]f32) void {
        const i = self.frame.sensorIndex(x, y);
        const plane = self.frame.colour;
        const limit: f64 = @floatFromInt(plane.scale.limit());
        const code = @min(@as(@Vector(3, f64), @splat(limit)), @max(@as(@Vector(3, f64), @splat(0)), apply(self.inverse, @as(@Vector(3, f32), value))));
        if (plane.averages.len != 0) {
            plane.averages[i] = @as(@Vector(3, f32), @floatCast(code));
        } else for (&plane.storage[i], @as([3]f64, code)) |*v, c| v.* = plane.scale.round(c);
    }
};

// Every section, reduction and export reads this frame, so none of them can
// disagree about a repair and no slider has to wait for one.
pub export fn sg_raw_repair(src: *const Prepared, set: *const @import("spot_record.zig").Set, change: ?*const RepairChange, out: *?*Prepared) c_int {
    if (src.input.imported) return 2;
    const dst = allocator.create(Prepared) catch return 4;
    dst.* = src.*;
    dst.source = src;
    dst.stages = null;
    dst.colour.buffer = null;
    dst.cube = null;
    dst.spread = null;
    dst.noise_curve = null;
    dst.cache = null;
    const reduced = src.colour.averages.len != 0;
    if (reduced) dst.colour.averages = pages.copy(Linear, src.colour.averages) catch {
        allocator.destroy(dst);
        return 4;
    } else dst.colour.storage = pages.copy(Camera, src.colour.storage) catch {
        allocator.destroy(dst);
        return 4;
    };
    dst.repair(set, change) catch |err| {
        sg_raw_release(dst);
        return @import("spots.zig").repairStatus(err);
    };
    out.* = dst;
    return 0;
}

pub export fn sg_raw_release(frame: ?*Prepared) void {
    const f = frame orelse return;
    if (f.source) |src| {
        f.colour.release(src.colour);
        if (f.noise_curve != src.noise_curve) if (f.noise_curve) |curve| allocator.destroy(curve);
        // Only the cleaned frame has shadow cells of its own.
        if (f.chroma_calibration) |cal| if (cal.shadows.ptr != src.chroma_calibration.?.shadows.ptr) allocator.free(cal.shadows);
        allocator.destroy(f);
        return;
    }
    f.colour.release(.{});
    pages.discard(allocator, f.sensor);
    if (f.stages) |held| held.deinit(allocator);
    if (f.model == .canon5d4) {
        if (f.model.canon5d4.shadows.storage) |storage| allocator.free(storage);
    }
    if (f.model == .iphone) f.model.iphone.deinit();
    if (f.noise_curve) |curve| allocator.destroy(curve);
    if (f.spread) |spread| allocator.destroy(spread);
    if (f.cube) |cube| allocator.destroy(cube);
    if (f.cache) |cache| {
        cache.edits.deinit();
        for (&cache.profiles) |*blob| blob.deinit(allocator);
        allocator.destroy(cache);
    }
    if (f.chroma_calibration) |cal| allocator.free(cal.shadows);
    f.colour.area.free(allocator);
    allocator.free(f.raw);
    allocator.free(f.mosaic);
    allocator.destroy(f);
}

// Measure footprint overlap in integer units. Each source pixel spans
// dst.width by dst.height units, each output spans src.width by src.height.
fn Reduction(comptime Element: type) type {
    return struct {
        const Self = @This();
        input: []const Element,
        output: []Linear,
        covariance: [][6]f32,
        model: ?raw_noise.Model,
        src: *const Prepared,
        dst: *const Prepared,

        fn apply(src: *const Prepared, dst: *Prepared, input: []const Element, output: []Linear, filter: ?chroma.Filter, clean: ?*const Prepared) !void {
            const native = if (src.noise) |m| m.scaled(@splat(65535), 1) else null;
            const calibration = measured.cameras.get(src.model);
            const noisy = Element == Camera and native != null and !src.input.imported;
            const adjust = calibration.noise_curve and (src.iso == 0 or src.iso >= raw_noise.minimum_measured_iso);
            if (comptime Element == Camera and @import("builtin").os.tag == .macos) {
                if (dst.cube == null and (!@import("builtin").is_test or src.colour.buffer != null))
                    return onMetal(src, dst, output, if (noisy and adjust) native else null, filter, clean);
            }
            const covariance: [][6]f32 = if (noisy and (adjust or (calibration.sample_noise and dst.cube != null))) try allocator.alloc([6]f32, output.len) else &.{};
            defer allocator.free(covariance);
            const reduction = Self{ .covariance = covariance, .model = native, .src = src, .dst = dst, .input = input, .output = output };
            stages.strips(&reduction, dst.height, @min(64, dst.height), Self.rows);
            // Metal does this as it writes.
            defer if (dst.cube == null) @import("raw_preview_file.zig").round(dst);
            if (covariance.len == 0) return;
            if (calibration.sample_noise and dst.cube != null) dst.spread = try preview.Spread.create(output, covariance);
            if (adjust) {
                const curve = try allocator.create(preview.Curve);
                curve.* = .{};
                for (output, covariance) |pixel, cov| curve.add(pixel, cov);
                dst.noise_curve = curve;
            }
        }

        fn onMetal(src: *const Prepared, dst: *Prepared, output: []Linear, noise: ?raw_noise.Model, filter: ?chroma.Filter, clean: ?*const Prepared) !void {
            if (noise != null) {
                dst.noise_curve = try allocator.create(preview.Curve);
                dst.noise_curve.?.* = .{};
            }
            const gpu = @import("preview.zig");
            if (clean == null) return gpu.reduceCamera(src, null, dst, output, if (dst.noise_curve) |curve| &.{curve} else &.{}, noise, filter);
            const held = try clean_mix.Stages.init(allocator, output.len);
            dst.stages = held;
            const curves = [3]*preview.Curve{ &held.curves[0], &held.curves[1], &held.curves[2] };
            try gpu.reduceCamera(src, clean, dst, held.averages, if (noise != null) &curves else &.{}, noise, filter);
            @memcpy(output, held.averages[0..output.len]);
            if (dst.noise_curve) |curve| curve.* = held.curves[0];
        }

        fn rows(self: *const Self, first: usize, end: usize) void {
            const src = self.src;
            const dst = self.dst;
            const area = src.width * src.height;
            const codes = src.colour.scale;
            for (first..end) |y| {
                const top = y * src.height;
                const bottom = top + src.height;
                for (0..dst.width) |x| {
                    const left = x * src.width;
                    const right = left + src.width;
                    var moments = preview.Moments{};
                    var sum: [3]f64 = @splat(0);
                    for (top / dst.height..(bottom - 1) / dst.height + 1) |sy| {
                        const dy = @min(bottom, (sy + 1) * dst.height) - @max(top, sy * dst.height);
                        for (left / dst.width..(right - 1) / dst.width + 1) |sx| {
                            const dx = @min(right, (sx + 1) * dst.width) - @max(left, sx * dst.width);
                            const pos = if (src.rotation == .half) sy * src.width + sx else src.sensorIndex(sx, sy);
                            const pixel = self.input[pos];
                            const weight: f64 = @floatFromInt(dx * dy);
                            if (Element == Camera and self.covariance.len != 0) moments.add(codes, pixel, weight);
                            inline for (0..3) |c| {
                                const value: f64 = if (Element == Camera) @floatFromInt(codes.open(pixel[c])) else pixel[c];
                                sum[c] += value * weight;
                            }
                        }
                    }
                    if (self.covariance.len != 0) {
                        const norm: f64 = @floatFromInt(area);
                        self.covariance[y * dst.width + x] = moments.spread(norm, self.model.?);
                    }
                    const out = &self.output[y * dst.width + x];
                    inline for (0..3) |c| out[c] = @floatCast(sum[c] / @as(f64, @floatFromInt(area)));
                }
            }
        }
    };
}

pub export fn sg_raw_reduce(source: ?*const Prepared, w: usize, h: usize, out: ?*?*Prepared) c_int {
    return reduce(source, w, h, out, false, null, null);
}

// At Fit, restore and reduce in bands so neighbouring pixels share rounded samples.
pub export fn sg_raw_colour_reduce(src: *const Prepared, w: usize, h: usize, amount: f32, detail: f32, smoothness: f32, out: *?*Prepared) c_int {
    if (!src.input.built_in or src.input.imported or src.source != null or src.reduced) return 2;
    for ([_]f32{ amount, detail, smoothness }) |value| if (!(value >= 0 and value <= 100)) return 8;
    return colourReduce(src, w, h, .{ .chroma = amount, .chroma_detail = detail, .smoothness = smoothness }, out);
}

pub fn colourReduce(src: *const Prepared, w: usize, h: usize, settings: stages.Settings, out: *?*Prepared) c_int {
    const width, const height = src.rotation.size(src.width, src.height);
    if (@import("builtin").os.tag != .macos or (@import("builtin").is_test and src.colour.buffer == null)) {
        var filtered = src.*;
        const plane = if (src.chroma_calibration) |*cal| chroma.apply(allocator, src.pixels(src.colour), src.colour.scale, width, cal, &settings, null) catch |err| return cameraFailure(err, 5) else null;
        defer if (plane) |own| pages.discard(allocator, own);
        if (plane) |own| filtered.colour.storage = own;
        return sg_raw_reduce(&filtered, w, h, out);
    }
    return reduce(src, w, h, out, false, if (src.chroma_calibration) |*cal| cal.parameters(width, height, &settings) else null, null);
}

// Cache the external profile transform for repeated preview and metering requests.
pub export fn sg_raw_reference_reduce(source: ?*const Prepared, w: usize, h: usize, out: ?*?*Prepared) c_int {
    if (source) |frame| if (frame.colour.scale.headroom() != 1) return 8;
    return reduce(source, w, h, out, true, null, null);
}

fn reduce(source: ?*const Prepared, w: usize, h: usize, out: ?*?*Prepared, reference: bool, filter: ?chroma.Filter, clean: ?*const Prepared) c_int {
    const src = source orelse return 1;
    if (out == null) return 1;
    // Small originals still need the Fit plane at their native size.
    if (w == 0 or h == 0 or w > src.width or h > src.height) return 2;
    // Round the short edge to the nearest pixel at the requested long edge.
    const x = w * src.height;
    const y = h * src.width;
    if (@max(x, y) - @min(x, y) > @max(src.width, src.height) / 2) return 2;
    const dst = allocator.create(Prepared) catch return 5;
    dst.* = src.*;
    dst.width = w;
    dst.height = h;
    dst.chroma_calibration = null;
    dst.reduced = true;
    dst.source = null;
    dst.stages = null;
    if (src.rotation != .half) dst.rotation = .none;
    dst.spread = null;
    dst.noise_curve = null;
    dst.full_long_edge = @max(src.full_long_edge, src.width, src.height);
    // The preview shares one area-averaged plane across treatments.
    dst.raw = &.{};
    dst.mosaic = &.{};
    dst.sensor = &.{};
    if (dst.model == .canon5d4) dst.model.canon5d4.shadows.storage = null;
    dst.colour.storage = &.{};
    dst.colour.buffer = null;
    dst.colour.area = &rebuilt.none;
    dst.colour.averages = pages.buffer(allocator, Linear, w * h) catch {
        allocator.destroy(dst);
        return 5;
    };
    if (src.model == .iphone) dst.model.iphone = src.model.iphone.reduced() catch {
        allocator.free(dst.colour.averages);
        allocator.destroy(dst);
        return 5;
    };
    if (src.linearPhone() and src.rotation != .none and src.rotation != .half) dst.model.iphone.placement.turn = src.rotation;
    dst.cache = null;
    dst.cube = if (reference) preview.Cube.create() catch {
        dst.cube = null;
        sg_raw_release(dst);
        return 5;
    } else null;
    if (reference and @max(w, h) <= 2048) {
        dst.cache = allocator.create(PreviewCache) catch null;
        if (dst.cache) |cache| cache.* = .{};
    }
    dst.colour.area = src.colour.area.turned(allocator, if (src.rotation == .half) .none else src.rotation) catch {
        sg_raw_release(dst);
        return 5;
    };
    if (src.colour.averages.len != 0) {
        dst.noise_curve = src.copyNoiseCurve() catch {
            sg_raw_release(dst);
            return 5;
        };
    }
    const result = if (src.colour.averages.len != 0)
        Reduction(Linear).apply(src, dst, src.colour.averages, dst.colour.averages, null, null)
    else
        Reduction(Camera).apply(src, dst, src.pixels(src.colour), dst.colour.averages, filter, clean);
    result catch |err| {
        sg_raw_release(dst);
        return cameraFailure(err, 5);
    };
    out.?.* = dst;
    return 0;
}

/// An empty reduced frame of another size that develops like `src`.
pub fn joined(src: *const Prepared, w: usize, h: usize, full: usize, headroom: f64) !*Prepared {
    const dst = try allocator.create(Prepared);
    errdefer allocator.destroy(dst);
    dst.* = src.*;
    dst.sensor = &.{};
    dst.width = w;
    dst.height = h;
    dst.rotation = .none;
    dst.full_long_edge = full;
    dst.headroom = headroom;
    // The joined plane already holds linear light at the scale of the DNG.
    dst.colour.scale = .{};
    dst.colour.area = &rebuilt.none;
    dst.spread = null;
    dst.cache = null;
    dst.cube = null;
    dst.noise_curve = try src.copyNoiseCurve();
    errdefer if (dst.noise_curve) |curve| allocator.destroy(curve);
    dst.colour.averages = try pages.buffer(allocator, Linear, w * h);
    return dst;
}

const Selection = @import("profile_choice.zig").Selection;

fn profileTone(exposure: sdr.Exposure, light: bool, samples: *profile.Response) void {
    const power = 1.75;
    const knee = 0.074;
    for (samples, 0..) |*value, i| {
        const exposed = exposure.at(@as(f64, @floatFromInt(i)) / (samples.len - 1));
        if (light) {
            value.* = exposed;
            continue;
        }
        const y = std.math.pow(f64, exposed, power);
        value.* = (1 + knee) * y / (knee + y);
    }
}

// First measured high ISO where averaging before the profile shifts
// either treatment by over one sRGB code on average. Use project ISO only to shortlist
// grid candidates. The decoders read the original sensitivity.
pub export fn sg_raw_needs_fit(frame: ?*const Prepared, iso: f64) bool {
    const f = frame orelse return iso >= 800;
    return f.iso >= measured.cameras.get(f.model).fit_iso;
}

pub export fn sg_raw_profile(frame: *const Prepared, selection: c_int, rgba: [*]Pixel, w: usize, h: usize, settings: ?*const Settings) c_int {
    const edits = settings orelse return 1;
    var width = frame.width;
    var height = frame.height;
    if (edits.develop) |d| {
        if (stages.sg_develop_size(frame.width, frame.height, d, &width, &height) != 0) return 8;
    }
    if (w != width or h != height) return 2;
    // Reduced frames and the portable renderer use the CPU profile.
    // A straight CPU profile can deliver each strip immediately.
    const direct = selection == @backingInt(Selection.colour) and edits.develop == null;
    const target = Destination{ .data = @ptrCast(rgba), .stride = 4 * w, .width = w, .height = h, .built_in = true, .cancelled = edits.cancelled };
    return renderProfile(frame, selection, if (direct) &.{} else null, target, edits.*);
}

pub export fn sg_raw_profile_linear(frame: *const Prepared, selection: c_int, pixels: ?[*]Linear, count: usize, settings: ?*const Settings) c_int {
    const data = pixels orelse return 1;
    const n = frame.width * frame.height;
    if (count != 3 * n) return 2;
    const edits = settings orelse return 1;
    const target = Destination{ .width = frame.width, .height = frame.height, .cancelled = edits.cancelled };
    return renderProfile(frame, selection, data[0..n], target, edits.*);
}

fn renderProfile(frame: *const Prepared, selection: c_int, supplied: ?[]Linear, target: Destination, edits: Settings) c_int {
    if (!edits.valid()) return 8;
    const choice = std.enums.fromInt(Selection, selection) orelse return 8;
    var develop_settings = if (edits.develop) |d| d.* else stages.Settings{};
    develop_settings.black_and_white = choice == .monochrome;
    const source = Source{ .frame = frame, .settings = edits };
    if (target.data) |pixels| if (@import("preview.zig").nativeAvailable(frame)) {
        // An interrupted Metal command may have written part of the
        // destination. Retry from the immutable sensor, never from it.
        for (0..2) |_| {
            @import("preview.zig").exportBands(source, develop_settings, @ptrCast(pixels)) catch |err| {
                if (err == error.Metal) continue;
                return Destination.failure(err);
            };
            return 0;
        }
        return Destination.failure(error.Metal);
    };
    // The profile writes every pixel before Develop reads it. Avoid filling
    // the whole working plane on allocation and again on release.
    const output = supplied orelse pages.buffer(allocator, Linear, frame.width * frame.height) catch return 5;
    defer if (supplied == null) pages.discard(allocator, output);
    if (develop_settings.film.partialPrint()) {
        var pic = stages.Picture{ .pixels = std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(output)), .width = frame.width, .height = frame.height, .full_long_edge = @max(frame.full_long_edge, frame.width, frame.height) };
        const original = @import("region.zig").Original{ .camera = source };
        original.partialPrint(&pic, develop_settings, false, null) catch |err| return Destination.failure(err);
        stages.applyFrom(&pic, develop_settings, allocator, null, .saturation, .calibration) catch |err| return Destination.failure(err);
        return target.encode(&pic);
    }
    // Keep these tables off the native export worker's stack.
    const response = allocator.create(ProfileTables) catch return 5;
    defer allocator.destroy(response);
    var job = profileJob(frame, edits, response, output, null) catch |err| return if (err == error.InvalidAmount) 8 else 4;
    if (output.len == 0) {
        job.rgba = @as([*]Pixel, @ptrCast(target.data.?))[0 .. frame.width * frame.height];
    }
    const status = render(frame, job, false, job.ramp);
    if (status != 0) return status;
    if (output.len == 0) return frame.rotation.finish(job.rgba, frame.sensorWidth());
    return target.finish(frame, output, null, .{ .meter = frame.meter, .source = source }, develop_settings, null, .texture);
}

pub const Source = struct {
    frame: *const Prepared,
    settings: Settings,

    pub fn sample(self: Source, pic: *stages.Picture, left: usize, top: usize, step: usize) !void {
        var options = self.settings;
        var edits = if (options.develop) |d| d.* else stages.Settings{};
        edits.masks = null;
        options.develop = &edits;
        var response: ProfileTables = undefined;
        const job = try profileJob(self.frame, options, &response, &.{}, null);
        for (0..pic.height) |y| {
            for (pic.rows(y, y + 1), 0..) |*pixel, x| {
                const i = self.frame.sensorIndex(left + x * step, top + y * step);
                pixel.* = try job.extended(i, try job.develop(i));
            }
        }
    }
};

pub const ProfileTables = struct {
    tone: profile.Response,
    exposure: profile.Response,
    noise: preview.Curve.Projection,
};

// A weak matrix can shrink the colour differences in a Bayer mosaic
// even in our wide working space. With white fixed, the determinant
// measures the area gain away from grey. Bring it up to unity at most
// one stop, without changing Y or the direction from D50.
fn bayerColour(forward: *[9]f64) void {
    const m = @import("perspective.zig").product(@import("dcp_matrix.zig").prophoto, forward.*);
    const area = wb.determinant(m[0..3].*, m[3..6].*, m[6..9].*);
    if (area <= 0 or area >= 1) return;
    strengthen(forward, 1 / @sqrt(@max(0.25, area)));
}

// Move colours away from grey at the same Y and in the same direction.
fn strengthen(forward: *[9]f64, gain: f64) void {
    for ([_]usize{ 0, 6 }) |row| {
        const white = forward[row] + forward[row + 1] + forward[row + 2];
        for (0..3) |i| {
            const grey = white * forward[3 + i];
            forward[row + i] = grey + gain * (forward[row + i] - grey);
        }
    }
}

pub fn profileJob(frame: *const Prepared, edits: Settings, tables: *ProfileTables, output: []Linear, matrix: ?*[3]Linear) !sdr.Render {
    const response = &tables.tone;
    const calibration = if (frame.model == .iphone and std.mem.eql(u8, frame.model.iphone.model, wb.iphone_models[2]))
        measured.telephoto
    else
        measured.cameras.get(frame.model);
    const offset = switch (frame.model) {
        .r6 => |r| r.cal.levels.headroom_ev,
        .nef => |exposure| exposure.ev,
        .cr3 => |r| r.headroom_ev,
        .arw => (frame.camera_profile orelse return error.MissingProfile).exposure_offset,
        else => 0,
    };
    const estimated = frame.estimated_profile and
        frame.camera_profile != null and (frame.model != .arw or frame.camera_profile.?.forward1 != null);
    // Only the standard black level showed a shadow deficit. Keep
    // the existing response for other sensor ranges.
    const estimated_arw = estimated and frame.model == .arw and frame.model.arw.standard_black;
    const lift_shadows = estimated_arw or (frame.model == .nef and frame.model.nef.lift_shadows);
    const settings = edits.develop orelse &stages.Settings{};
    const own = sdr.Exposure{ .gain = @exp2(calibration.exposure_ev + offset), .lift = lift_shadows };
    profileTone(own, settings.film.table != null, response);
    // Keep comparison profiles' exposure assumptions out of our calibration.
    // Highlight Tone Priority is a capture adjustment, like an exposure edit.
    const baseline = if (calibration.matrices == null) frame.baseline else 0;
    const exposure = if (frame.model == .cr2 or frame.model == .cr3) frame.baseline else baseline;
    var job = sdr.Render{
        .camera = frame.colour.storage,
        .codes = frame.colour.scale,
        .area = frame.colour.area,
        .part = frame.colour.part,
        .averages = frame.colour.averages,
        .rgba = &.{},
        .pixels = output,
        .width = frame.sensorWidth(),
        .sensor = .{
            .matrix_only = if (baseline <= 0)
                .colour
            else if (frame.model == .dng) blk: {
                // Ease the shoulder for small exposure offsets while keeping
                // the same limit when most of the light comes from the gain.
                const added = 1 - @exp2(-baseline);
                // Fade in the shared channel gain and white recovery together
                // over the first third of a stop. A tiny offset is still neutral.
                break :blk .{ .dng = .{ .amount = added * @sqrt(added), .weight = @min(1, baseline * 3) } };
            } else .{ .soften_white = calibration.warm_cast },
        },
        .transform = try cameraTransform(frame, edits),
        .ramp = @exp2(exposure + (frame.headroom orelse 0) + edits.exposure_ev),
        .capture = @exp2(frame.headroom orelse 0),
        .treatment = .prophoto,
        .response = response,
        .exposure = own,
        // The file's own matrix needs no help with foliage.
        .soften_green = estimated and (frame.model != .bayer or frame.camera_profile.?.forward1 == null),
        .sony_hues = estimated_arw or frame.model == .a7iv,
        .estimated_cr3 = estimated and frame.model == .cr3,
    };
    if (frame.model == .nef or frame.model == .zr) {
        // Use capture white even when a preset supplies another white balance.
        // The adapted ZR matrix holds blue further into the highlights.
        const white = try @import("dcp_matrix.zig").cameraWhite(frame.neutral);
        job.nikon_blue = .{
            // Keep pale blues with the estimated matrix unchanged until
            // blue exceeds green by an eighth.
            .green = (if (frame.model == .nef) @as(f64, 1.125) else 1) / white[1],
            .blue = 1 / white[2],
            .start = if (frame.model == .zr) 7.0 / 16.0 else 5.0 / 16.0,
        };
    } else if (estimated and frame.model == .raf) {
        job.red = measured.raf_red;
    }
    if (frame.model == .arw) {
        // Only the original α7 needs a weaker correction in daylight.
        const strength = if (frame.estimated_profile) 1 else 0.5 + 0.5 * job.transform.share;
        for (&job.red, frame.model.arw.red) |*v, c| v.* = strength * c;
    }
    if (frame.model == .dng and frame.model.dng == .bayer) bayerColour(&job.transform.forward);
    job.film = settings.film;
    const blend = job.film.table != null and job.film.strength < 1;
    // The embedded map is spatial. Only the plain side of Strength uses it.
    if ((job.film.table == null or blend) and frame.linearPhone()) {
        const phone = frame.model.iphone;
        if (phone.embedded) |field| {
            job.start = .{ .field = field, .baseline = @exp2(baseline), .width = job.width, .height = frame.width * frame.height / job.width, .placement = phone.placement };
            job.start.?.field.grid = field.colour_grid;
        }
    }
    if (blend and job.start == null) {
        // Keep the negative's exposure separate from the ordinary tone curve.
        tables.exposure = response.*;
        job.film_response = &tables.exposure;
        profileTone(own, false, response);
    }
    if (matrix == null) {
        if (settings.masks) |set| {
            try set.prepare(frame.width, frame.height);
            if (set.frame.has("exposure")) {
                job.local = &set.frame;
                job.rotation = frame.rotation;
            }
        }
    }
    // Metal also needs the matrix for each pixel. Develop needs it here
    // only to project the reduced frame's noise through the same response.
    if (matrix != null or (job.start == null and frame.noise_curve != null)) {
        var columns: [3]Linear = undefined;
        for (0..3) |c| {
            var unit = [3]f64{ 0, 0, 0 };
            unit[c] = (if (job.start) |start| start.baseline else job.ramp) / 65535;
            const column = try @import("dcp_matrix.zig").applyForward(job.transform.forward, job.transform.neutral, unit);
            for (0..3) |r| columns[r][c] = @floatCast(column[r]);
        }
        if (matrix) |out| out.* = columns;
        if (job.start != null) return job;
        if (frame.noise_curve) |curve| {
            if (!(settings.luminance >= 0 and settings.luminance <= 100 and settings.chroma >= 0 and settings.chroma <= 100))
                return error.InvalidAmount;
            if (job.film_response != null) curve.apply(&tables.exposure, columns, job.transform.neutral, job.ramp, settings, &tables.noise);
            curve.apply(response, columns, job.transform.neutral, job.ramp, settings, &tables.noise);
            if (settings.masks != null) job.noise = &tables.noise;
        }
    }
    return job;
}

pub const Settings = extern struct {
    exposure_ev: f64 = 0,
    temperature: f64 = 0,
    tint: f64 = 0,
    monochrome: bool = false,
    custom_white: bool = false,
    develop: ?*const stages.Settings = null,
    cancelled: ?*const fn () callconv(.c) bool = null,

    pub fn valid(self: Settings) bool {
        return @abs(self.exposure_ev) <= 5 and (!self.custom_white or
            (self.temperature >= 2000 and self.temperature <= 50000 and @abs(self.tint) <= 150));
    }
};

const restart = @import("develop_cache.zig");
const PreviewCache = struct {
    busy: bool = false,
    camera: Settings = .{},
    calibration: @import("develop_calibration.zig").Settings = .{},
    tone_key: [3]f32 = @splat(0),
    profiles: [3]std.ArrayList(u8) = @splat(.empty),
    edits: restart.Cache = .{},

    fn matches(self: *const PreviewCache, camera: Settings, blobs: [3][]const u8) bool {
        if (self.edits.stage == null or !std.meta.eql(self.camera, camera)) return false;
        for (self.profiles, blobs) |saved, blob| if (!std.mem.eql(u8, saved.items, blob)) return false;
        return true;
    }

    fn remember(self: *PreviewCache, camera: Settings, blobs: [3][]const u8) !void {
        self.camera = camera;
        for (&self.profiles, blobs) |*saved, blob| {
            saved.clearRetainingCapacity();
            try saved.appendSlice(allocator, blob);
        }
    }
};

fn readProfile(frame: *const Prepared, data: []const u8) !Profile {
    const p = try @import("dcp.zig").parse(data);
    const model = measured.cameras.get(frame.model).model;
    const supported = switch (frame.model) {
        .cr2, .cr3, .dng, .raf, .bayer => false,
        .r6 => |meta| std.ascii.eqlIgnoreCase(p.model, model) and sdr.supportsLook(p.name) and std.mem.eql(u8, p.calibration_signature, meta.cal.signature),
        .nef => false,
        .canon5d4, .zr => std.ascii.eqlIgnoreCase(p.model, model) and sdr.supportsLook(p.name),
        .q3 => sdr.q3ProfileV2(p),
        .arw => false,
        .a7iv => std.ascii.eqlIgnoreCase(p.model, "Sony ILCE-7M4") and sdr.supportsLook(p.name),
        .iphone => |phone| std.mem.eql(u8, p.model, phone.model) and std.mem.eql(u8, p.name, "Adobe Standard"),
        .gr3 => std.ascii.eqlIgnoreCase(p.model, model) and std.mem.eql(u8, p.name, "Adobe Standard"),
    };
    const base = frame.baseline + p.exposure_offset;
    if (!supported or p.curve != null or p.disable_black or !std.math.isFinite(base) or @abs(base) > 32 or (base < 0 and frame.model != .gr3 and frame.model != .iphone)) return error.UnsupportedProfile;
    return p;
}

fn asShot(frame: *const Prepared, p: ?Profile) ![2]f64 {
    if (frame.linearPhone()) return frame.model.iphone.asShot();
    return wb.asShot(p.?, frame.referenceWhite());
}

// Measure the unbalanced camera values, even when the screen is showing
// Monochrome. Use the same illuminant solve and limits as As Shot.
pub export fn sg_raw_pick_white(source: ?*const Prepared, x: usize, y: usize, settings: ?*Settings) c_int {
    const frame = source orelse return 1;
    const edits = settings orelse return 1;
    if (x >= frame.width or y >= frame.height) return 2;
    var sum: RGB = @splat(0);
    var count: usize = 0;
    for (y -| 3..@min(y + 4, frame.height)) |row| {
        for (x -| 3..@min(x + 4, frame.width)) |col| {
            const i = frame.sensorIndex(col, row);
            var sample: RGB = undefined;
            if (frame.colour.averages.len != 0) {
                for (&sample, frame.colour.averages[i]) |*v, c| v.* = c;
            } else {
                for (&sample, @as([3]u32, frame.colour.scale.openRgb(frame.pixels(frame.colour)[i]))) |*v, light| v.* = @floatFromInt(light);
            }
            if (@min(sample[0], sample[1], sample[2]) <= 0 or @max(sample[0], sample[1], sample[2]) >= 65535) continue;
            for (&sum, sample) |*v, c| v.* += c;
            count += 1;
        }
    }
    if (count == 0 or @max(sum[0], sum[1], sum[2]) < 65.535 * @as(f64, @floatFromInt(count))) return 8;
    const p = if (frame.linearPhone()) blk: {
        const phone = frame.model.iphone;
        const p, const capture = @import("iphone_import.zig").embeddedWhite(phone.first, phone.second, phone.analog) catch return 4;
        for (&sum, capture) |*v, gain| v.* *= gain;
        break :blk p;
    } else frame.camera_profile orelse return 4;
    const k, const tint = wb.asShot(p, sum) catch return 8;
    const position = wb.sliderPosition(k, tint);
    edits.temperature = position[0];
    edits.tint = position[1];
    edits.custom_white = true;
    return 0;
}

pub export fn sg_raw_as_shot(source: ?*const Prepared, dcp: ?[*]const u8, len: usize, out: ?*Settings) c_int {
    const frame = source orelse return 1;
    if (out == null) return 1;
    // Colour needs the camera matrices, even when the phone's spatial
    // gain map is unavailable. Only the Apple treatment needs that map.
    if (dcp == null and len != 0) return 1;
    const k, const tint = if (dcp) |bytes| blk: {
        const p = readProfile(frame, bytes[0..len]) catch return 4;
        if (frame.linearPhone()) _ = frame.model.iphone.captureWhite(p) catch return 4;
        break :blk asShot(frame, p) catch return 4;
    } else if (frame.linearPhone())
        frame.model.iphone.asShot() catch return 4
    else
        wb.asShot(frame.camera_profile orelse return 4, frame.neutral) catch return 4;
    const position = wb.sliderPosition(k, tint);
    out.?.* = .{ .temperature = position[0], .tint = position[1] };
    return 0;
}

fn render(frame: *const Prepared, job: sdr.Render, plus: bool, gain: f64) c_int {
    // A matrix and a global curve need no interpolated preview cube.
    if (job.sensor == .matrix_only) return sdr.finishProfile(job);
    if (frame.reduced) {
        if (job.treatment == .imported) return sdr.finishProfile(job);
        preview.render(&job, frame.cube, frame.spread, frame.tables) catch return 7;
        return 0;
    }
    if (frame.model == .r6 and !frame.input.lens) return r6.finishPrepared(job, frame.model.r6.geometry, plus);
    if (frame.model == .canon5d4) {
        const meta = frame.model.canon5d4;
        // The two-pass filters reuse their inputs. Never modify a shared handle.
        var work = job;
        work.camera = allocator.dupe(Camera, job.camera) catch return 5;
        defer allocator.free(work.camera);
        work.pixels = &.{};
        var shadows = meta.shadows;
        if (shadows.storage) |storage| shadows.storage = allocator.dupe(Camera, storage[0..job.camera.len]) catch return 5;
        defer if (shadows.storage) |storage| allocator.free(storage);
        const input = if (frame.raw.len != 0) cr2.parse(frame.raw) catch return 1 else cr2.Input{
            .payload = &.{},
            .iso = frame.iso,
            .neutral = frame.neutral,
            .orientation = meta.orientation,
            .dual = false,
        };
        return sdr.finishCanon(work, input, meta.high_pedestal, shadows, plus, frame.input.detail, gain);
    }
    if (frame.model == .a7iv and (frame.input.signed_noise or frame.input.detail)) {
        var work = job;
        work.pixels = &.{};
        if (frame.input.signed_noise and !frame.input.imported) work.treatment = .sony_mono_noise;
        const status = sdr.finishProfile(work);
        if (status != 0) return status;
        if (frame.input.detail) @import("sony_color_detail.zig").finish(allocator, job.rgba, job.width) catch return 7;
        if (frame.mosaic.len != 0) {
            const arw = @import("arw2_input.zig");
            const start = arw.crop[1] * arw.active_width + arw.crop[0];
            @import("sony_mono_detail.zig").finish(job.rgba, job.width, frame.mosaic[start..], arw.active_width, plus);
        }
        return 0;
    }
    const status = sdr.finishProfile(job);
    if (status == 0 and frame.he_iso != 0 and job.treatment != .monochrome)
        return sdr.finishHe(job.rgba, job.width, frame.he_iso, frame.input.imported);
    if (job.treatment != .monochrome or status != 0) return status;
    switch (frame.model) {
        .raf, .bayer => {},
        .r6, .canon5d4, .cr2, .cr3, .dng, .arw => unreachable,
        .gr3 => return sdr.finishGr3Mono(job.rgba, job.width, frame.iso, plus),
        .nef => unreachable,
        .zr => return sdr.finishZrMono(job.rgba, job.width, frame.iso),
        .a7iv => |layout| if (frame.sony_mono) return sdr.finishSonyMono(job.rgba, job.width, layout == .lossless, plus),
        .iphone => @import("mono_projection.zig").finish(allocator, job.rgba, job.width, .iphone) catch return 7,
        .q3 => if (frame.iso >= 100 and frame.iso <= 500) {
            @import("mono_contrast.zig").finish(allocator, job.rgba, job.width, if (plus) .q3_plus else .q3) catch return 7;
        },
    }
    return 0;
}

pub export fn sg_raw_render(source: ?*const Prepared, dcp: ?[*]const u8, dcp_len: usize, rgba: ?[*]Pixel, w: usize, h: usize, rgba_len: usize, row_bytes: usize, table: ?[*]const u8, table_len: usize, points: ?[*]const u8, points_len: usize, options: ?*const Settings) c_int {
    var copy = (source orelse return 1).*;
    const frame = &copy;
    const embedded = frame.model == .iphone and dcp == null and dcp_len == 0;
    if ((!embedded and dcp == null) or rgba == null or options == null) return 1;
    if (w != frame.width or h != frame.height or w == 0 or h == 0) return 2;
    const edits = options.?.*;
    var remaining = if (edits.develop) |s| s.* else stages.Settings{};
    const calibration = remaining.calibration;
    calibration.validate() catch return 8;
    // The camera transform consumes Calibration before the profile.
    remaining.calibration = .{};
    var width = w;
    var height = h;
    if (edits.develop) |settings| {
        if (stages.sg_develop_size(w, h, settings, &width, &height) != 0) return 8;
    }
    const packed_bytes = width * @sizeOf(Pixel);
    if (row_bytes < packed_bytes or row_bytes % @alignOf(Pixel) != 0 or
        rgba_len < packed_bytes or height - 1 > (rgba_len - packed_bytes) / row_bytes) return 2;
    if (!edits.valid()) return 8;
    // The reference profiles know no light above white.
    if (frame.colour.scale.headroom() != 1) return 8;
    if (frame.input.srgb and (edits.develop != null or edits.custom_white or edits.exposure_ev != 0 or edits.monochrome or table_len != 0 or points_len != 0 or frame.reduced)) return 8;
    if (embedded and (edits.monochrome or table_len != 0 or points_len != 0)) return 8;
    const p = if (embedded) frame.camera_profile else readProfile(frame, dcp.?[0..dcp_len]) catch return 4;
    // The reference profiles use integer sensor guides and cube indices.
    // Quantise only for that request, never on the shared handle.
    if (frame.colour.averages.len != 0) {
        frame.colour.storage = allocator.alloc(Camera, w * h) catch return 5;
        for (frame.colour.storage, frame.colour.averages) |*pixel, mean| {
            inline for (0..3) |c| pixel[c] = frame.colour.scale.round(mean[c]);
        }
    }
    defer if (frame.colour.averages.len != 0) allocator.free(frame.colour.storage);
    // The unedited sRGB calibration probe already writes final display codes.
    if (frame.input.srgb) {
        const tight = row_bytes == packed_bytes;
        const codes = if (tight) rgba.?[0 .. w * h] else allocator.alloc(Pixel, w * h) catch return 5;
        defer if (!tight) allocator.free(codes);
        const status = applyProfile(frame, &.{}, p.?, null, edits, codes);
        if (status != 0) return status;
        const rotated = frame.rotation.finish(codes, frame.sensorWidth());
        if (rotated != 0) return rotated;
        if (!tight) for (0..h) |y| {
            const row = @as([*]u16, @ptrCast(rgba.?)) + y * (row_bytes / 2);
            @memcpy(row[0 .. 4 * w], std.mem.bytesAsSlice(u16, std.mem.sliceAsBytes(codes[y * w ..][0..w])));
        };
        return 0;
    }
    const guide = if (edits.monochrome and edits.develop != null and !std.mem.allEqual(f32, &edits.develop.?.grey_mix, 0))
        allocator.alloc(Linear, w * h) catch return 5
    else
        null;
    defer if (guide) |buf| allocator.free(buf);
    const selected = if (embedded) null else sdr.readLook(table, table_len, points, points_len, edits.monochrome) catch return 8;
    defer if (selected) |l| l.deinit();
    const sensor = tone.Camera{ .meter = frame.meter, .curve = if (selected) |l| l.curve else null };
    var tables = preview.Tables{};
    var tone_key: [3]f32 = @splat(0);
    if (frame.spread != null) {
        // These point controls now run inside the sampled camera transform.
        // Changing one invalidates its cached output, just like exposure.
        tone_key = .{ remaining.contrast, remaining.whites, remaining.blacks };
        tables.init(&remaining, sensor) catch return 8;
        frame.tables = &tables;
    }
    const active = !std.meta.eql(remaining, stages.Settings{});
    // A simultaneous request renders independently. Full-size exports
    // never retain checkpoint buffers.
    const cache = if (active and frame.cache != null and
        @cmpxchgStrong(bool, &frame.cache.?.busy, false, true, .acquire, .monotonic) == null) frame.cache else null;
    defer if (cache) |c| @atomicStore(bool, &c.busy, false, .release);
    var camera = edits;
    camera.develop = null;
    camera.cancelled = null;
    const blobs = [3][]const u8{
        if (dcp) |b| b[0..dcp_len] else &.{},
        if (table) |b| b[0..table_len] else &.{},
        if (points) |b| b[0..points_len] else &.{},
    };
    var save: restart.Stage = .texture;
    if (cache) |c| {
        if (c.matches(camera, blobs) and std.meta.eql(c.calibration, calibration) and std.meta.eql(c.tone_key, tone_key)) {
            save = c.edits.changed(remaining);
            if (@backingInt(save) < @backingInt(c.edits.stage.?)) c.edits.stage = null;
        } else {
            c.edits.stage = null;
            c.calibration = calibration;
            c.tone_key = tone_key;
            c.remember(camera, blobs) catch return 5;
        }
    }
    const reuse = cache != null and cache.?.edits.stage != null;

    const output = if (cache) |c| std.mem.bytesAsSlice(Linear, std.mem.sliceAsBytes(c.edits.pixels(w * h * 3) catch return 5)) else allocator.alloc(Linear, w * h) catch return 5;
    defer if (cache == null) allocator.free(output);
    if (!reuse or (guide != null and @backingInt(cache.?.edits.stage.?) <= @backingInt(restart.Stage.grey_mix))) {
        if (guide) |buf| {
            var colour = edits;
            colour.monochrome = false;
            const result = develop(frame, buf, p.?, null, colour);
            if (result != 0) return result;
            orient(frame, buf) catch return 5;
        }
    }
    if (!reuse) {
        const status = if (p) |camera_profile|
            develop(frame, output, camera_profile, selected, edits)
        else
            frame.model.iphone.import(bare(frame.pixels(frame.colour)), output, frame.sensorWidth(), frame.baseline, edits);
        if (status != 0) return status;
    }
    const target = Destination{ .data = @ptrCast(rgba.?), .stride = row_bytes / 2, .width = width, .height = height, .cancelled = edits.cancelled };
    return target.finish(frame, output, guide, sensor, remaining, if (cache) |c| &c.edits else null, save);
}

fn orient(frame: *const Prepared, output: []Linear) !void {
    try frame.rotation.apply(Linear, output, frame.sensorWidth());
}

const Destination = struct {
    built_in: bool = false,
    data: ?[*]u16 = null,
    stride: usize = 0,
    width: usize,
    height: usize,
    cancelled: ?*const fn () callconv(.c) bool = null,

    fn failure(err: anyerror) c_int {
        return if (err == error.Cancelled) 9 else 7;
    }

    fn finish(self: Destination, frame: *const Prepared, output: []Linear, guide: ?[]Linear, sensor: tone.Camera, remaining: stages.Settings, cache: ?*restart.Cache, save: restart.Stage) c_int {
        const w = frame.width;
        const h = frame.height;
        if (cache == null or cache.?.stage == null) orient(frame, output) catch return 5;
        var picture = stages.Picture{
            .colour_guide = guide,
            .camera = sensor,
            .pixels = @as([*]f32, @ptrCast(output.ptr))[0 .. w * h * 3],
            .width = w,
            .height = h,
            .full_long_edge = @max(frame.full_long_edge, w, h),
            .cancelled = self.cancelled,
        };
        if (cache) |c| {
            if (c.stage != null) c.restore(&picture);
            stages.applyFrom(&picture, remaining, allocator, c, c.stage orelse .contrast, save) catch |err| {
                c.stage = null;
                return failure(err);
            };
            c.remember(remaining) catch {
                c.stage = null;
                return 7;
            };
        } else if (!std.meta.eql(remaining, stages.Settings{})) stages.apply(&picture, remaining, allocator) catch |err| return failure(err);
        return self.encode(&picture);
    }

    fn encode(self: Destination, picture: *stages.Picture) c_int {
        if (picture.width != self.width or picture.height != self.height) return 7;
        if (self.data == null) return 0;
        stages.parallel(picture, self, Destination.encodeRows) catch |err| return failure(err);
        return 0;
    }

    fn encodeRows(self: Destination, picture: *stages.Picture, first: usize, end: usize) void {
        for (first..end) |y| {
            const row = self.data.? + y * self.stride;
            for (0..picture.width) |x| {
                const i = 3 * (y * picture.width + x);
                const pixel = picture.pixels[i..][0..3].*;
                row[4 * x ..][0..4].* = sdr.deliveryCodes(pixel, self.built_in);
            }
        }
    }
};

fn develop(frame: *const Prepared, output: []Linear, p: Profile, selected: ?@import("enhanced_profile.zig").Look, edits: Settings) c_int {
    // The measured monochrome projections and some colour profiles
    // change at +1 EV. Interpolate the two calibrated results in linear
    // light so a slider move never changes projection in a single step.
    if (edits.exposure_ev > 0 and edits.exposure_ev < 1 and selected != null and
        (edits.monochrome or frame.model == .iphone or frame.model == .zr or frame.model == .r6))
    {
        var setting = edits;
        setting.exposure_ev = 0;
        const status = applyProfile(frame, output, p, selected, setting, null);
        if (status != 0) return status;
        const upper = allocator.alloc(Linear, output.len) catch return 5;
        defer allocator.free(upper);
        setting.exposure_ev = 1;
        const other = applyProfile(frame, upper, p, selected, setting, null);
        if (other != 0) return other;
        const fraction: f32 = @floatCast(@exp2(edits.exposure_ev) - 1);
        for (output, upper) |*low, high| {
            inline for (0..3) |c| low[c] += (high[c] - low[c]) * fraction;
        }
        return 0;
    }
    return applyProfile(frame, output, p, selected, edits, null);
}

fn applyProfile(frame: *const Prepared, output: []Linear, p: Profile, selected: ?@import("enhanced_profile.zig").Look, edits: Settings, display: ?[]Pixel) c_int {
    var treatment = selected;
    const phone = frame.linearPhone();
    const ricoh_mono = frame.model == .gr3 and edits.monochrome;
    const base = (if (phone and !edits.monochrome) wb.iphoneBaseline(frame.baseline) else frame.baseline) + p.exposure_offset;
    const shot = if (phone) frame.model.iphone.captureWhite(p) catch return 4 else [1]f64{0} ++ frame.neutral;
    const capture = shot[1..4].*;
    var transform = if (frame.model == .iphone and !phone and p.forward1 == null)
        profileTransform(p, capture, edits) catch return 4
    else if (frame.model == .r6 and !edits.custom_white)
        r6.cameraTransform(p, capture, frame.model.r6.cal.diagonal, frame.model.r6.cal.signature) catch return 4
    else
        Transform.init(p, p.model, if (edits.custom_white) edits.temperature else shot[0], capture) catch return 4;
    if (edits.custom_white) {
        const analog: [3]f64 = if (phone) frame.model.iphone.analog else if (frame.model == .r6) frame.model.r6.cal.diagonal else @splat(1);
        transform.neutral = wb.custom(p, .{ edits.temperature, edits.tint }, analog, transform.neutral) catch |err| switch (err) {
            error.InvalidTemperature, error.InvalidNeutral => return 8,
            else => return 4,
        };
    }
    if (edits.develop) |s| {
        transform.forward = s.calibration.fold(transform.forward, .xyz) catch return 4;
        transform.shadow_tint = s.calibration.shadow_tint;
    }
    if (treatment) |*l| {
        if (!edits.monochrome) switch (frame.model) {
            .iphone => if (phone) {
                l.mode = if (edits.exposure_ev >= 1) .iphone_plus_one else .iphone;
            },
            .zr => if (!frame.input.imported) {
                l.mode = sdr.zrLookMode(frame.iso, edits.exposure_ev >= 1);
            },
            else => {},
        };
    }
    const imported = frame.input.imported or (frame.input.lens and selected != null);
    if ((imported or (frame.input.detail and frame.model != .a7iv)) and (edits.monochrome or selected == null)) return 8;
    if (frame.input.signed_noise and !imported and !edits.monochrome) return 8;
    if (frame.model == .a7iv and frame.input.detail and edits.monochrome) return 8;
    const extra = alternate(frame, edits.monochrome, selected == null) catch return 5;
    defer if (extra) |plane| allocator.free(plane.storage);
    const plane = extra orelse frame.colour;
    // Calibrate recovery from the capture, independently of slider white.
    const ramp = @exp2(base + edits.exposure_ev);
    const peak = @min(capture[0], capture[1], capture[2]);
    const plus = edits.exposure_ev >= 1;
    var patch = switch (frame.model) {
        .r6, .zr, .q3, .gr3 => Shoulder.atExposure(@exp2(base) / peak, edits.exposure_ev),
        .canon5d4 => sdr.canonShoulder(capture, @exp2(base), edits.monochrome),
        else => Shoulder.atPeak(@exp2(base) / peak),
    };
    if ((frame.model == .r6 or frame.model == .canon5d4) and selected != null and plus and ramp > 4 * peak) patch.extended = true;
    var storage: @import("dcp_map.zig").PhoneLook = undefined;
    const floor = if (phone) sdr.siteBlack(allocator, frame.model.iphone.sites, capture) catch return 6 else plane.floor;
    const guide: []Pixel = if ((frame.he_iso != 0 or edits.monochrome or imported or frame.input.detail or frame.model == .canon5d4 or (frame.model == .r6 and !frame.input.lens)) and !frame.reduced) allocator.alloc(Pixel, output.len) catch return 5 else &.{};
    defer allocator.free(guide);
    const ricoh_import = frame.model == .gr3 and imported;
    const ricoh_iso500 = ricoh_import and @import("gr3_detail.zig").supported(frame.iso, frame.black, frame.white);
    const ricoh_patch = if (ricoh_import) sdr.gr3Shoulder(capture, @exp2(base), .imported, frame.iso, false) catch return 4 else null;
    const q3_import = frame.model == .q3 and imported and frame.iso >= 100 and frame.iso <= 500;
    var job = sdr.Render{
        .q3_detail_pass = q3_import or (frame.model == .q3 and frame.input.detail),
        .q3_weights = if (q3_import) @import("q3_detail.zig").sensorWeights(transform.forward, transform.neutral) catch null else null,
        .sensor = switch (frame.model) {
            .cr2, .cr3, .dng => return 4,
            .r6 => .{ .r6 = patch },
            .canon5d4 => .{ .canon5d4 = if (!imported and selected != null) patch else null },
            .q3 => .{ .q3 = patch },
            .gr3 => if (ricoh_import) blk: {
                if (ricoh_patch) |curve| break :blk .{ .gr3_shoulder = curve };
                break :blk .{ .gr3 = if (frame.input.detail) .detail else if (ricoh_iso500) .iso500 else .standard };
            } else if (ricoh_mono and !plus) .{ .gr3 = .standard } else .{ .gr3_shoulder = patch },
            .nef => unreachable,
            .zr => .{ .zr = patch },
            .arw, .raf, .bayer => return 4,
            .a7iv => .{ .a7iv = patch },
            .iphone => .{ .iphone = if (!phone or edits.monochrome) null else profile.Phone.init(capture, @exp2(base + std.math.clamp(edits.exposure_ev, 0, 1)), p.look, treatment, &storage) },
        },
        .hue_projection = edits.monochrome and (phone or (frame.model == .a7iv and frame.sony_mono and frame.model.a7iv == .lossless)),
        .gr3_import_profile = ricoh_patch != null,
        .gr3_mono_pass = ricoh_mono and frame.iso == 100,
        .gr3_hue = if (ricoh_mono) @import("gr3_mono.zig").projection(frame.iso, frame.black, frame.white, plus) else null,
        .gr3_whites = if (ricoh_mono and !plus) sdr.gr3Whites(frame.iso, frame.black, frame.white, capture, @exp2(base)) catch return 4 else null,
        .r6_hue_weight = if (frame.model == .r6 and edits.monochrome) r6.hueWeight(capture) else null,
        .texture = if (!imported) null else switch (frame.model) {
            .r6 => .r6,
            .a7iv => if (!frame.input.signed_noise and frame.sony_detail) .a7iv else null,
            .zr => .zr,
            else => null,
        },
        .canon_plus = if (frame.model == .canon5d4 and frame.reduced and edits.monochrome and plus) frame.model.canon5d4.highlight_curve else 0,
        .canon_mono_pass = frame.model == .canon5d4 and frame.iso == 100 and frame.model.canon5d4.orientation == 1 and edits.monochrome,
        .scale = if (frame.reduced and frame.full_long_edge != 0) @as(f64, @floatFromInt(@max(frame.width, frame.height))) / @as(f64, @floatFromInt(frame.full_long_edge)) else 1,
        .import_iso = if (frame.input.lens) 100 else if (imported) frame.iso else 0,
        .treatment = if (frame.input.srgb) .srgb else if (imported) .imported else if (edits.monochrome) .monochrome else .prophoto,
        .mono_noise = if (frame.model == .q3) bayer.isoStrength(frame.iso) else 0,
        .camera = frame.pixels(plane),
        .codes = plane.scale,
        .rgba = display orelse guide,
        .pixels = output,
        .width = frame.sensorWidth(),
        .transform = transform,
        .recovery_neutral = capture,
        .ramp = ramp,
        .black = @min(1.0 / 256.0, ramp * floor),
        .pooled_black = if (selected != null and frame.reduced) @min(1.0 / 256.0, ramp * plane.pooled) else 0,
        .look = treatment,
        .response = &sdr.tables().response,
    };
    // Colour smoothing may modify the camera codes. Other profiles and
    // concurrent renders must still see the unfiltered preparation.
    const sony_shadows = frame.model == .a7iv and !frame.reduced and selected != null and !imported and !frame.input.signed_noise;
    const copy = if (sony_shadows and !edits.monochrome and plane.pooled > 0) allocator.dupe(Camera, job.camera) catch return 5 else null;
    defer if (copy) |pixels| allocator.free(pixels);
    if (copy) |pixels| job.camera = pixels;
    if (sony_shadows) job.pooled_black = sdr.applyShadows(allocator, job.camera, job.width, capture, ramp, job.black, !edits.monochrome, plane.pooled) catch return 6;
    const status = render(frame, job, plus, @exp2(base));
    if (status != 0) return status;
    if (guide.len != 0) job.finishDetail() catch return 7;
    return 0;
}

// Metadata for the offline conversion comparison. Use exactly the
// camera transform and floor selected for the prepared original.
pub export fn sg_raw_r6_info(frame: *const Prepared, dcp: [*]const u8, len: usize, plus: bool, info: *[8]f64) c_int {
    if (frame.model != .r6) return 1;
    const p = readProfile(frame, dcp[0..len]) catch return 4;
    const cal = frame.model.r6.cal;
    const transform = r6.cameraTransform(p, frame.neutral, cal.diagonal, cal.signature) catch return 4;
    const ramp = @exp2(frame.baseline + p.exposure_offset + @as(f64, if (plus) 1 else 0));
    info.* = .{ transform.kelvin, transform.share, p.exposure_offset, if (p.map1 != null) 1 else 0, if (p.look != null) 1 else 0, 0, 1, @min(1.0 / 256.0, frame.colour.floor * ramp) };
    return 0;
}

const nef = @import("zr_frame.zig");
const RGB = [3]f64;
const ZrLens = @import("zr_lens.zig").Lens;
// Offline only. The caller checks HE★ sensitivity, lens and treatment,
// supplies its NEFInfo corrections and unprocessed full RGGB sensor plane.
pub export fn sg_raw_prepare_zr_he(raw: [*]const u16, count: usize, neutral: *const RGB, lens: *const ZrLens, vignette: *const [5]f64, iso: u16, imported: bool, out: *?*Prepared, w: *usize, h: *usize) c_int {
    if (count != nef.width * nef.height) return 2;
    if (iso < 100 or (iso > 2800 and iso != 5600) or (imported and iso > 160 and iso < 400)) return 9;
    const frame = allocator.create(Prepared) catch return 5;
    const pixels = zr.heCameraFrame(allocator, raw[0..count], neutral.*, lens.*, vignette.*) catch |err| {
        allocator.destroy(frame);
        return if (err == error.OutOfMemory) 5 else 1;
    };
    // HE★ uses the ISO 100 profile calibration. Capture ISO still drives noise reduction.
    frame.* = .{
        .model = .zr,
        .width = nef.crop[2],
        .height = nef.crop[3],
        .neutral = neutral.*,
        .baseline = sdr.zr_baseline,
        .iso = 100,
        .he_iso = iso,
        .input = .{ .imported = imported },
        .colour = .{ .storage = pixels },
    };
    if (imported) frame.colour.floor = 0.5 * (sdr.estimateBlack(allocator, pixels, .{}, frame.width, neutral.*) catch {
        sg_raw_release(frame);
        return 6;
    });
    var grid = signed.Grid{};
    return publish(frame, out, w, h, &grid);
}

test "ZR HE star refuses a partial plane and unsupported sensitivity before reading pixels" {
    const neutral = RGB{ 0.5, 1, 0.75 };
    const lens = ZrLens{ .shift = @splat(0), .radial = .{ 1, 0, 0, 0 }, .red = @splat(0), .blue = @splat(0) };
    const v = [5]f64{ 0, 0, 0, 0, 1 };
    var frame: ?*Prepared = null;
    var w: usize = 9;
    var h: usize = 7;
    try std.testing.expectEqual(2, sg_raw_prepare_zr_he(&.{1008}, 1, &neutral, &lens, &v, 100, false, &frame, &w, &h));
    for ([_]u16{ 99, 161, 399, 2801, 5601 }) |iso| {
        try std.testing.expectEqual(9, sg_raw_prepare_zr_he(&.{1008}, nef.width * nef.height, &neutral, &lens, &v, iso, true, &frame, &w, &h));
    }
    try std.testing.expect(frame == null and w == 9 and h == 7);
}

const PatternBody = enum { gr3, q3, sony, zr, iphone };

fn expectSameExport(body: PatternBody) !void {
    const fixtures = @import("raw_fixtures.zig");
    var frame: ?*Prepared = null;
    defer sg_raw_release(frame);
    var w: usize = 0;
    var h: usize = 0;
    var p = switch (body) {
        .q3 => testProfile("LEICA Q3", "Adobe Standard v2"),
        .gr3 => testProfile("RICOH GR III", "Adobe Standard"),
        .sony => testProfile("Sony ILCE-7M4", "Adobe Standard"),
        .zr => testProfile("Nikon ZR", "Adobe Standard"),
        .iphone => testProfile(wb.iphone_models[0], "Adobe Standard"),
    };
    if (body == .sony or body == .zr) p[256] = 0;
    {
        const data = try switch (body) {
            .gr3, .q3 => fixtures.mosaicDng(body == .q3),
            .sony => fixtures.arw(),
            .zr => fixtures.nef(),
            .iphone => fixtures.linearDng(),
        };
        defer std.testing.allocator.free(data);
        try std.testing.expectEqual(0, sg_raw_check(data.ptr, data.len));
        try std.testing.expectEqual(0, sg_raw_prepare(data.ptr, data.len, null, &frame, &w, &h));
    }
    const split = try allocator.alloc(Pixel, w * h);
    defer allocator.free(split);
    try std.testing.expectEqual(0, sg_raw_render(frame, &p, p.len, split.ptr, w, h, w * h * 8, w * 8, null, 0, null, 0, &.{}));
    // Full-frame digests from the pre-cutover exports on the same fixtures.
    const expected = [_]u64{ 0x7cb8b640d54f6ed5, 0xbe5916b07b35b486, 0x91c5b0a5ab2a1f17, 0xc8a8cc2ebf85807b, 0x5f4cd73dc2bde809 };
    try std.testing.expectEqual(expected[@backingInt(body)], std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(split)));
    // A flat or symmetric fixture would conceal a reversed crop.
    for (split, 0..) |rgb, i| {
        if (rgb[0] != rgb[2] and !std.meta.eql(rgb, split[split.len - 1 - i])) break;
    } else return error.MissingPattern;
}

test "RAW patterned captures match the original upright SDR exports after input release" {
    const Run = struct {
        next: std.atomic.Value(usize) = .init(0),
        results: [5]anyerror!void = @splat(error.NotRun),

        fn work(self: *@This()) void {
            while (true) {
                const i = self.next.fetchAdd(1, .monotonic);
                if (i >= self.results.len) return;
                self.results[i] = expectSameExport(@fromBackingInt(@intCast(i)));
            }
        }
    };
    // Limit the number of full-resolution frames in memory at once.
    var run = Run{};
    var threads: [3]std.Thread = undefined;
    {
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads) |*thread| {
            thread.* = try std.Thread.spawn(.{}, Run.work, .{&run});
            started += 1;
        }
    }
    for (run.results, 0..) |result, i| result catch |err| {
        std.debug.print("{t}: {t}\n", .{ @as(PatternBody, @fromBackingInt(@intCast(i))), err });
        return err;
    };
}

test "RAW reduction shares fractional footprints and preserves full-size calibration" {
    var pixels: [15][3]u16 = undefined;
    for (&pixels, 0..) |*pixel, i| {
        const x: u16 = @intCast(3 * (i % 3));
        const y: u16 = @intCast(5 * (i / 3));
        pixel.* = .{ x, y, x + y };
    }
    // Reduce portrait frames in display coordinates. Rotating the
    // fractional footprints must give the same corners as a full export.
    for ([_]Rotation{ .right, .left }, [_][2]Linear{
        .{ .{ 1, 18, 19 }, .{ 5, 2, 7 } },
        .{ .{ 5, 2, 7 }, .{ 1, 18, 19 } },
    }) |rotation, corners| {
        var portrait = testFrame(.gr3, &pixels, 5);
        portrait.rotation = rotation;
        var reduced: ?*Prepared = null;
        defer sg_raw_release(reduced);
        try std.testing.expectEqual(0, sg_raw_reduce(&portrait, 3, 2, &reduced));
        try std.testing.expectEqual(corners[0], reduced.?.colour.averages[0]);
        try std.testing.expectEqual(corners[1], reduced.?.colour.averages[5]);
    }
    var src = testFrame(.gr3, &pixels, 3);
    src.rotation = .half;
    src.neutral = .{ 0.5, 1, 0.75 };
    src.colour.floor = 0.001;
    src.meter = .{ .pivot_ev = 2.1, .bright = 0.65, .dark = 0.01 };
    var out: ?*Prepared = null;
    defer sg_raw_release(out);
    try std.testing.expectEqual(2, sg_raw_reduce(&src, 0, 1, &out));
    try std.testing.expectEqual(2, sg_raw_reduce(&src, 4, 1, &out));
    try std.testing.expectEqual(2, sg_raw_reduce(&src, 2, 2, &out));
    try std.testing.expectEqual(2, sg_raw_reduce(&src, 1, 4, &out));
    try std.testing.expectEqual(0, sg_raw_reduce(&src, 2, 3, &out));
    @memset(&pixels, @splat(0));
    try std.testing.expectEqualSlices(Linear, &.{ .{ 1, 2, 3 }, .{ 5, 2, 7 }, .{ 1, 10, 11 }, .{ 5, 10, 15 }, .{ 1, 18, 19 }, .{ 5, 18, 23 } }, out.?.colour.averages);
    try std.testing.expectEqual(src.colour.floor, out.?.colour.floor);
    try std.testing.expectEqual(src.neutral, out.?.neutral);
    try std.testing.expectEqual(src.meter, out.?.meter);
    try std.testing.expect(out.?.reduced and out.?.rotation == .half);
}

fn testFrame(model: Model, storage: [][3]u16, width: usize) Prepared {
    return .{ .model = model, .width = width, .height = storage.len / width, .neutral = @splat(1), .baseline = 0, .colour = .{ .storage = wrap(storage) } };
}

fn testProfile(model: []const u8, name: []const u8) [264]u8 {
    var bytes: [264]u8 = @splat(0);
    @memcpy(bytes[0..10], "IIRC\x08\x00\x00\x00\x09\x00");
    dng.field(&bytes, 10, .little, 50708, 2, @intCast(model.len + 1), 124);
    dng.field(&bytes, 22, .little, 50721, 10, 9, 184);
    dng.field(&bytes, 34, .little, 50722, 10, 9, 184);
    dng.field(&bytes, 46, .little, 50778, 3, 1, 17);
    dng.field(&bytes, 58, .little, 50779, 3, 1, 21);
    dng.field(&bytes, 70, .little, 50936, 2, @intCast(name.len + 1), 160);
    dng.field(&bytes, 82, .little, 50964, 10, 9, 184);
    dng.field(&bytes, 94, .little, 50965, 10, 9, 184);
    dng.field(&bytes, 106, .little, 51109, 10, 1, 256);
    @memcpy(bytes[124..][0..model.len], model);
    @memcpy(bytes[160..][0..name.len], name);
    for (0..10) |i| {
        bytes[184 + 8 * i] = @intFromBool(i % 4 == 0 or i == 9);
        bytes[188 + 8 * i] = 1;
    }
    return bytes;
}

test "RAW render validates the profile and EV, preserves camera samples and reverses a GR III portrait" {
    const original = [_][3]u16{ @splat(0), @splat(preview.knot(48)), @splat(preview.knot(80)), @splat(65535) };
    var pixels = original;
    var frame = testFrame(.gr3, &pixels, 2);
    frame.rotation = .half;
    const gr = testProfile("RICOH GR III", "Adobe Standard");
    const q = testProfile("LEICA Q3", "Adobe Standard v2");
    var table: TestTable = undefined;
    @import("enhanced_profile.zig").fixture(&table);
    const points = std.mem.asBytes(&[_]f32{ 0, 0, 1, 1 });
    var out: [4]Pixel = @splat(@splat(1));
    try std.testing.expectEqual(2, sg_raw_render(&frame, &gr, gr.len, &out, 1, 4, 32, 8, &table, table.len, points, points.len, &.{}));
    for ([_]Settings{ .{ .custom_white = true, .temperature = 1900, .tint = 10 }, .{ .custom_white = true, .temperature = 5000, .tint = 151 }, .{ .exposure_ev = std.math.nan(f64) }, .{ .exposure_ev = -5.1 }, .{ .exposure_ev = 5.01 }, .{ .monochrome = true } }) |bad| {
        try std.testing.expectEqual(8, sg_raw_render(&frame, &gr, gr.len, &out, 2, 2, 32, 16, null, 0, null, 0, &bad));
    }
    try std.testing.expectEqual(4, sg_raw_render(&frame, &q, q.len, &out, 2, 2, 32, 16, &table, table.len, points, points.len, &.{}));
    try std.testing.expectEqual(8, sg_raw_render(&frame, &gr, gr.len, &out, 2, 2, 32, 16, "", 0, points, points.len, &.{}));
    try std.testing.expectEqual(@as(Pixel, @splat(1)), out[0]);
    try std.testing.expectEqual(0, sg_raw_render(&frame, &gr, gr.len, &out, 2, 2, 32, 16, &table, table.len, points, points.len, &.{}));
    try std.testing.expect(out[0][0] > out[1][0] and out[1][0] > out[2][0] and out[2][0] > out[3][0]);
    for (out) |pixel| try std.testing.expectEqual(65535, pixel[3]);
    frame.model = .q3;
    frame.rotation = .none;
    frame.reduced = true;
    var reduced: [4]Pixel = undefined;
    try std.testing.expectEqual(0, sg_raw_render(&frame, &q, q.len, &reduced, 2, 2, 32, 16, &table, table.len, points, points.len, &.{}));
    std.mem.reverse(Pixel, &out);
    try std.testing.expectEqual(out, reduced);
    try std.testing.expectEqual(original, pixels);
}

test "Develop RAW delivery retains source hues for the B&W mix at both sizes" {
    var pixels = [_][3]u16{.{ preview.knot(48), preview.knot(70), preview.knot(35) }};
    var frame = testFrame(.q3, &pixels, 1);
    frame.iso = 800;
    const p = testProfile("LEICA Q3", "Adobe Standard v2");
    var table: TestTable = undefined;
    testTable(&table);
    const points = std.mem.asBytes(&[_]f32{ 0, 0, 1, 1 });
    for ([_]bool{ false, true }) |reduced| {
        frame.reduced = reduced;
        var codes: [3]Pixel = undefined;
        for ([_]f32{ -50, 0, 50 }, &codes) |amount, *out| {
            const settings = stages.Settings{ .grey_mix = @splat(amount) };
            try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, @ptrCast(out), 1, 1, 8, 8, &table, table.len, points, points.len, &.{ .monochrome = true, .develop = &settings }));
            try std.testing.expectEqual(Pixel{ out[0], out[0], out[0], 65535 }, out.*);
        }
        try std.testing.expect(codes[0][0] < codes[1][0] and codes[1][0] < codes[2][0]);
    }
}

test "RAW As Shot starts either slider independently and rejects a broken matrix in both modes" {
    var pixels = [_][3]u16{@splat(4096)};
    const frame = testFrame(.q3, &pixels, 1);
    var p = testProfile("LEICA Q3", "Adobe Standard v2");
    var shot: Settings = undefined;
    try std.testing.expectEqual(1, sg_raw_as_shot(&frame, &p, p.len, null));
    try std.testing.expectEqual(0, sg_raw_as_shot(&frame, &p, p.len, &shot));
    try std.testing.expect(!shot.custom_white and shot.temperature > 5400 and shot.temperature < 5500 and shot.tint < 0);
    var codes: [4]Pixel = undefined;
    for (&codes, 0..) |*code, i| {
        var edits = shot;
        edits.custom_white = i != 0;
        if (i == 2) edits.tint += 15;
        if (i == 3) edits.temperature += 500;
        try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, @ptrCast(code), 1, 1, 8, 8, null, 0, null, 0, &edits));
    }
    for (codes[0], codes[1]) |a, b| try std.testing.expect(@max(a, b) - @min(a, b) <= 3);
    try std.testing.expect(codes[2][0] > codes[2][1] and codes[2][2] > codes[2][1]);
    try std.testing.expect(codes[3][0] > codes[3][2]);
    p[184] = 0;
    try std.testing.expectEqual(4, sg_raw_as_shot(&frame, &p, p.len, &shot));
    for ([_]bool{ false, true }) |custom| {
        shot.custom_white = custom;
        try std.testing.expectEqual(4, sg_raw_render(&frame, &p, p.len, &codes, 1, 1, 8, 8, null, 0, null, 0, &shot));
    }
}

test "RAW Q3 Monochrome uses the ISO blend and requests only its native interpolation" {
    var pixels = [_][3]u16{.{ 150, 300, 85 }};
    var frame = testFrame(.q3, &pixels, 1);
    const p = testProfile("LEICA Q3", "Adobe Standard v2");
    var table: TestTable = undefined;
    testTable(&table);
    const points = std.mem.asBytes(&[_]f32{ 0, 0, 1, 1 });
    var grey: [3]u16 = undefined;
    for ([_]u16{ 800, 2000, 3200 }, &grey) |iso, *value| {
        frame.iso = iso;
        var out: [1]Pixel = undefined;
        try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, &out, 1, 1, 8, 8, &table, table.len, points, points.len, &.{ .monochrome = true }));
        value.* = out[0][0];
        try std.testing.expectEqual(Pixel{ value.*, value.*, value.*, 65535 }, out[0]);
    }
    try std.testing.expect(grey[0] > grey[1] and grey[1] > grey[2] and grey[2] > 0);
    // An invalid retained strip makes any unintended decode observable.
    frame.raw = "invalid";
    try std.testing.expect(try alternate(&frame, false, false) == null);
    try std.testing.expectError(error.InvalidHeader, alternate(&frame, false, true));
    frame.iso = 100;
    try std.testing.expect(try alternate(&frame, false, true) == null);
    try std.testing.expectError(error.InvalidHeader, alternate(&frame, true, false));
}

const TestTable = [24 + 36 * 16 * 16 * 12]u8;

fn testTable(table: *TestTable) void {
    @import("enhanced_profile.zig").fixture(table);
    // Desaturate in HSV independently of the composite point curve.
    for (0..36 * 16 * 16) |i| std.mem.writeInt(u32, table[24 + i * 12 ..][0..4], @bitCast(@as(f32, 0.625)), .little);
}

test "RAW dense exposure and white sweeps preserve lightness and neutral ramps across profiles" {
    var pixels = [_][3]u16{
        @splat(0),        @splat(1),        @splat(100),      @splat(1800),         @splat(8192),         @splat(20000),        @splat(32768),         @splat(50000),        @splat(60000),         @splat(65535),
        .{ 65535, 0, 0 }, .{ 0, 65535, 0 }, .{ 0, 0, 65535 }, .{ 0, 65535, 65535 }, .{ 65535, 0, 65535 }, .{ 65535, 65535, 0 }, .{ 42517, 2189, 831 }, .{ 41, 2987, 32142 }, .{ 1512, 10960, 179 }, .{ 8527, 16349, 8163 },
    };
    var out: [pixels.len]Pixel = undefined;
    var prior: @TypeOf(out) = undefined;
    const len = @sizeOf(@TypeOf(out));
    var table: TestTable = undefined;
    testTable(&table);
    const points = std.mem.asBytes(&[_]f32{ 0, 0, 0.5, 0.625, 1, 1 });
    const identity = [9]f64{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    const sites: [16][3]u16 = @splat(@splat(0));
    const embedded = try @import("iphone_profile.zig").testProfile(false);
    defer embedded.deinit(std.testing.allocator);
    const phone: Model = .{ .iphone = .{
        .model = wb.iphone_models[0],
        .analog = @splat(1),
        .first = identity,
        .second = identity,
        .sites = &sites,
        .embedded = embedded,
    } };
    const Treatment = enum { standard, colour, monochrome, embedded };
    const cube = try preview.Cube.create();
    defer allocator.destroy(cube);
    const profiles = [_]Treatment{ .standard, .colour, .monochrome, .embedded };
    for ([_]Model{ .q3, .gr3, .{ .a7iv = .compressed }, .{ .a7iv = .lossless }, .zr, phone }) |model| {
        const name: []const u8 = switch (model) {
            .cr2, .cr3, .dng, .raf, .bayer => unreachable,
            .r6 => "Canon EOS R6 Mark III",
            .canon5d4 => "Canon EOS 5D Mark IV",
            .q3 => "LEICA Q3",
            .gr3 => "RICOH GR III",
            .arw => unreachable,
            .a7iv => "Sony ILCE-7M4",
            .nef => unreachable,
            .zr => "Nikon ZR",
            .iphone => |calibration| calibration.model,
        };
        const p = testProfile(name, if (model == .q3) "Adobe Standard v2" else "Adobe Standard");
        var frame = testFrame(model, &pixels, pixels.len);
        frame.cube = cube;
        frame.baseline = switch (model) {
            .gr3 => -1,
            .a7iv => sdr.sony_baseline,
            .zr => sdr.zr_baseline,
            else => 0,
        };
        for ([_]bool{ false, true }) |reduced| {
            frame.reduced = reduced;
            const available: []const Treatment = if (model == .iphone) &profiles else profiles[0..3];
            for (available) |treatment| for ([_]bool{ true, false }) |exposure| {
                // Native Monochrome detail on Sony and ProRAW needs a
                // neighbourhood. Its uniform patch projection runs in preview.
                if (!reduced and treatment == .monochrome and (model == .a7iv or model == .iphone)) continue;
                const enhanced = treatment == .colour or treatment == .monochrome;
                const linear = &sdr.tables().decode;
                // The embedded Bradford transform is steep near 2000 K.
                const kelvin_step: usize = if (treatment == .embedded) 10 else 25;
                const count: usize = if (exposure) 201 else 10000 / kelvin_step + 1;
                for (0..count) |step| {
                    const edits = Settings{
                        .exposure_ev = if (exposure) @as(f64, @floatFromInt(step)) / 20 - 5 else 0,
                        .custom_white = !exposure,
                        .temperature = if (exposure) 0 else @floatFromInt(2000 + kelvin_step * step),
                        .monochrome = treatment == .monochrome,
                    };
                    const status = if (treatment == .embedded)
                        sg_raw_render(&frame, null, 0, &out, pixels.len, 1, len, len, null, 0, null, 0, &edits)
                    else
                        sg_raw_render(&frame, &p, p.len, &out, pixels.len, 1, len, len, if (enhanced) &table else null, if (enhanced) table.len else 0, if (enhanced) points else null, if (enhanced) points.len else 0, &edits);
                    try std.testing.expectEqual(0, status);
                    if (exposure and !enhanced) {
                        try std.testing.expectEqual(0, out[0][0]);
                        if (step > 0 and treatment != .embedded) try std.testing.expect(out[3][0] > prior[3][0]);
                        if (step == 200) try std.testing.expectEqual(@as(Pixel, @splat(65535)), out[9]);
                    }
                    if (step != 0) for (out, prior, pixels) |a, b, sample| {
                        const current = sdr.decodePixel(linear, a[0..3].*);
                        const last = sdr.decodePixel(linear, b[0..3].*);
                        if (exposure) {
                            const lab = @import("import_scene.zig").toLab;
                            try std.testing.expect(lab(current)[0] + 0.1 >= lab(last)[0]);
                            if (sample[0] == sample[1] and sample[1] == sample[2])
                                for (0..3) |c| try std.testing.expect(a[c] >= b[c]);
                        } else for (current, last) |x, y| try std.testing.expect(@abs(x - y) < 0.05);
                    };
                    prior = out;
                }
            };
        }
    }
}

test "Monochrome gives an even patch the same grey in the preview and at full size on all cameras" {
    const identity = [9]f64{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    const sites: [16][3]u16 = @splat(@splat(0));
    const embedded = try @import("iphone_profile.zig").testProfile(false);
    defer embedded.deinit(std.testing.allocator);
    const phone: Model = .{ .iphone = .{ .model = wb.iphone_models[0], .analog = @splat(1), .first = identity, .second = identity, .sites = &sites, .embedded = embedded } };
    const canon_5d: Model = .{ .canon5d4 = .{ .high_pedestal = false, .orientation = 1, .shadows = .{}, .highlight_curve = 1 } };
    var table: TestTable = undefined;
    testTable(&table);
    const points = std.mem.asBytes(&[_]f32{ 0, 0, 0.5, 0.625, 1, 1 });
    const size = 64;
    const cube = try preview.Cube.create();
    defer allocator.destroy(cube);
    const storage = try allocator.alloc([3]u16, size * size);
    defer allocator.free(storage);
    const out = try allocator.alloc(Pixel, size * size);
    defer allocator.free(out);
    for ([_]Model{ canon_5d, .q3, .gr3, .{ .a7iv = .compressed }, .{ .a7iv = .lossless }, .zr, phone }) |model| {
        const p = testProfile(switch (model) {
            .cr2, .cr3, .dng, .raf, .bayer => unreachable,
            .r6 => unreachable, // The next test, because its full size is fixed.
            .canon5d4 => "Canon EOS 5D Mark IV",
            .q3 => "LEICA Q3",
            .gr3 => "RICOH GR III",
            .arw => unreachable,
            .a7iv => "Sony ILCE-7M4",
            .nef => unreachable,
            .zr => "Nikon ZR",
            .iphone => |calibration| calibration.model,
        }, if (model == .q3) "Adobe Standard v2" else "Adobe Standard");
        // Grid points of the preview, so nothing is interpolated.
        for ([_][3]usize{ .{ 60, 60, 60 }, .{ 90, 60, 40 }, .{ 40, 90, 60 }, .{ 40, 60, 100 }, .{ 100, 100, 40 } }) |grid| {
            const code = [3]u16{ preview.knot(grid[0]), preview.knot(grid[1]), preview.knot(grid[2]) };
            @memset(storage, code);
            for ([_]f64{ 0, 1 }) |ev| {
                var grey: [2]u16 = undefined;
                for (&grey, [_]bool{ false, true }) |*value, reduced| {
                    var frame = testFrame(model, storage, size);
                    frame.iso = 100;
                    frame.cube = cube;
                    frame.reduced = reduced;
                    try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, out.ptr, size, size, size * size * 8, size * 8, &table, table.len, points, points.len, &.{ .monochrome = true, .exposure_ev = ev }));
                    value.* = out[size * size / 2 + size / 2][1];
                }
                const apart = @max(grey[0], grey[1]) - @min(grey[0], grey[1]);
                if (apart > 64) {
                    std.debug.print("{t} {any} at {d} EV: full {d}, preview {d}\n", .{ model, grid, ev, grey[0], grey[1] });
                    return error.DifferentGrey;
                }
            }
        }
    }
}

test "R6 Mark III Monochrome keeps its hue and highlight steps in the preview" {
    var table: TestTable = undefined;
    testTable(&table);
    const bytes = testProfile("Canon EOS R6 Mark III", "Adobe Standard");
    const cube = try preview.Cube.create();
    defer allocator.destroy(cube);
    var worst: u16 = 0;
    for ([_][3]usize{ .{ 60, 60, 60 }, .{ 90, 60, 40 }, .{ 40, 90, 60 }, .{ 40, 60, 100 }, .{ 100, 100, 40 }, .{ 126, 127, 127 } }) |grid| {
        for ([_]u32{ 0, 4096 }) |weight| for ([_]f64{ 1, 2 }) |ramp| {
            var camera = [1][3]u16{.{ preview.knot(grid[0]), preview.knot(grid[1]), preview.knot(grid[2]) }};
            var full: [1]Pixel = undefined;
            var small: [1]Linear = undefined;
            var job = sdr.Render{
                .codes = .{},
                .sensor = .{ .r6 = Shoulder.atExposure(1, @log2(ramp)) },
                .treatment = .monochrome,
                .r6_hue_weight = weight,
                .camera = wrap(&camera),
                .rgba = &full,
                .width = 1,
                .transform = try r6.cameraTransform(try @import("dcp.zig").parse(&bytes), @splat(1), @splat(1), ""),
                .ramp = ramp,
                .black = 0,
                .look = try sdr.readLook(&table, table.len, std.mem.asBytes(&[_]f32{ 0, 0, 0.5, 0.625, 1, 1 }), 24, true),
                .response = &sdr.tables().response,
            };
            try job.render();
            job.pixels = &small;
            try preview.render(&job, cube, null, null);
            const code = sdr.proPhoto(small[0][1]);
            worst = @max(worst, @max(code, full[0][1]) - @min(code, full[0][1]));
        };
    }
    try std.testing.expectEqual(0, worst);
}

fn expectDamage(data: []const u8) !void {
    var frame: ?*Prepared = null;
    var w: usize = 0;
    var h: usize = 0;
    const status = sg_raw_prepare(data.ptr, data.len, null, &frame, &w, &h);
    defer if (frame) |f| sg_raw_release(f);
    try std.testing.expectEqual(5, status);
    try std.testing.expect(@import("raw_support.zig").sg_raw_damaged(data.ptr, data.len));
}

test "a damaged original from any camera is not mistaken for another layout" {
    const fixtures = @import("raw_fixtures.zig");
    const allocated = [_][]u8{ try fixtures.mosaicDng(false), try fixtures.mosaicDng(true), try fixtures.arw(), try fixtures.nef(), try fixtures.linearDng() };
    defer for (allocated) |data| std.testing.allocator.free(data);
    const cr2_file = cr2.fixture()[0..4311].*;
    // The movie box of this CR3 claims 64 KB.
    const cr3_file = "\x00\x00\x00\x18ftypcrx \x00\x00\x00\x01crx isom" ++ "\x00\x01\x00\x00moov" ++ "\x00\x00\x00\x08free..";
    // Complete top-level boxes up to, but not including, the picture data.
    const before_picture = "\x00\x00\x00\x18ftypcrx \x00\x00\x00\x01crx isom" ++
        "\x00\x00\x00\x08moov\x00\x00\x00\x08uuid\x00\x00\x00\x08uuid\x00\x00\x00\x08free..";
    for ([_][]const u8{ allocated[0], allocated[1], allocated[2], allocated[3], allocated[4], &cr2_file, cr3_file, before_picture }) |data| {
        var slot: ?*Prepared = null;
        var w: usize = 0;
        var h: usize = 0;
        const cut = data[0 .. data.len - 2];
        try std.testing.expect(sg_raw_check(cut.ptr, cut.len) != 0);
        try std.testing.expectEqual(5, sg_raw_prepare(cut.ptr, cut.len, null, &slot, &w, &h));
    }
    // Keep a known layout with a broken location, dimension or length
    // distinct from a layout we have never supported.
    var canon_file = cr2_file;
    for ([_]struct { file: []u8, fields: [3]usize }{
        .{ .file = allocated[0], .fields = .{ 250, 190, 286 } }, // GR III DNG
        .{ .file = allocated[2], .fields = .{ 550, 430, 574 } }, // ARW
        .{ .file = allocated[3], .fields = .{ 1306, 1246, 1342 } }, // NEF
        .{ .file = &canon_file, .fields = .{ 3578, 3542, 3590 } }, // CR2
    }) |case| {
        const data = case.file;
        try expectDamage(data[0..1024]);
        for (case.fields) |at| {
            const field = data[at + 8 ..][0..4];
            const original = field.*;
            defer field.* = original;
            field.* = @splat(0);
            try expectDamage(data);
        }
    }
    // A single Sony strip cannot begin inside either directory.
    for ([_]u32{ 8, 416 + 6 + 22 * 12 - 1 }) |start| {
        std.mem.writeInt(u32, allocated[2][558..562], start, .little);
        try expectDamage(allocated[2]);
    }
    // A CR3 movie must fit between the file type and the picture.
    var movie: [1024]u8 = @splat(0);
    @memcpy(movie[0..cr3_file.len], cr3_file);
    for ([_]u32{ 0, 4, 65536, 0xffffffff }) |length| {
        std.mem.writeInt(u32, movie[24..28], length, .big);
        try expectDamage(&movie);
    }
    // All bytes are there, but the picture has no end.
    for ([_][]const u8{ allocated[0], &cr2_file }) |data| {
        const copy = try std.testing.allocator.dupe(u8, data);
        defer std.testing.allocator.free(copy);
        copy[copy.len - 1] = 0;
        var slot: ?*Prepared = null;
        var w: usize = 0;
        var h: usize = 0;
        try std.testing.expectEqual(5, sg_raw_prepare(copy.ptr, copy.len, null, &slot, &w, &h));
    }
}

test "cut RAW files never publish a partial frame or retain decoder pages" {
    const fixtures = @import("raw_fixtures.zig");
    const bayer_file = try fixtures.Noisy.init(false);
    defer std.testing.allocator.destroy(bayer_file);
    const gr3_file = try fixtures.mosaicDng(false);
    defer std.testing.allocator.free(gr3_file);
    const q3_file = try fixtures.mosaicDng(true);
    defer std.testing.allocator.free(q3_file);
    const sony = try fixtures.arw();
    defer std.testing.allocator.free(sony);
    const nikon = try fixtures.nef();
    defer std.testing.allocator.free(nikon);
    const phone = try fixtures.linearDng();
    defer std.testing.allocator.free(phone);
    const cr2_file = cr2.fixture();

    for ([_][]const u8{ &bayer_file.bytes, gr3_file, q3_file, sony, nikon, phone, &cr2_file }) |file| {
        for ([_]usize{ 30, 90 }) |percent| {
            const before = pages.used.load(.monotonic);
            const cut = file[0 .. file.len * percent / 100];
            var frame: ?*Prepared = null;
            var w: usize = 0;
            var h: usize = 0;
            const status = sg_raw_prepare(cut.ptr, cut.len, &.{ .built_in = true, .keeps_sensor = true }, &frame, &w, &h);
            defer sg_raw_release(frame);
            try std.testing.expect(status != 0 and frame == null);
            try std.testing.expectEqual(before, pages.used.load(.monotonic));
        }
    }
}

test "Sony missing gains are reported as estimated white balance" {
    const data = try @import("raw_fixtures.zig").arw();
    defer std.testing.allocator.free(data);
    dng.field(data, 598, .little, 60000, 3, 1, 0);
    var frame: ?*Prepared = null;
    var w: usize = 0;
    var h: usize = 0;
    try std.testing.expectEqual(0, sg_raw_check(data.ptr, data.len));
    try std.testing.expectEqual(0, sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &frame, &w, &h));
    defer sg_raw_release(frame);
    try std.testing.expect(sg_raw_estimated_white(frame.?));
}

test "photos open on a worker thread with half the stack macOS gives it" {
    // This checks macOS's 512 KiB worker stack. Linux uses another stack
    // contract, and pthread_join cannot diagnose a macOS guard overflow.
    if (comptime !@import("builtin").os.tag.isDarwin()) return;
    const fixtures = @import("raw_fixtures.zig");
    const Open = struct {
        fn run(data: []const u8, status: *c_int) void {
            var frame: ?*Prepared = null;
            var w: usize = 0;
            var h: usize = 0;
            status.* = sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &frame, &w, &h);
            sg_raw_release(frame);
        }
    };
    const files = [_][]u8{ try fixtures.mosaicDng(false), try fixtures.mosaicDng(true), try fixtures.arw(), try fixtures.nef(), try fixtures.linearDng() };
    defer for (files) |data| std.testing.allocator.free(data);
    for (files) |data| {
        var status: c_int = -1;
        const thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, Open.run, .{ data, &status });
        thread.join();
        // The made-up GR III file has no colour matrices. Nobody asks for
        // them before its pixels are ready.
        try std.testing.expect(status == 0 or status == 4);
    }
}

test "GR III reports damage when the JPEG scan breaks inside a complete strip" {
    const data = try @import("raw_fixtures.zig").mosaicDng(false);
    defer std.testing.allocator.free(data);
    @memset(data[data.len / 2 ..][0..16], 0xff);
    var frame: ?*Prepared = null;
    var w: usize = 0;
    var h: usize = 0;
    try std.testing.expectEqual(17, sg_raw_prepare(data.ptr, data.len, null, &frame, &w, &h));
}

test "Q3 with conflicting ISO values does not report a missing ISO" {
    const data = try @import("raw_fixtures.zig").mosaicDng(true);
    defer std.testing.allocator.free(data);
    // Use the space left by the relocated raw directory for a larger EXIF directory.
    dng.field(data, 570, .little, 34665, 4, 1, 682);
    data[682] = 3;
    dng.field(data, 684, .little, 34855, 3, 1, 20000);
    dng.field(data, 696, .little, 34864, 3, 1, 1);
    dng.field(data, 708, .little, 34865, 4, 1, 25000);
    @memset(data[720..724], 0);
    for ([_][]const u8{ "The two ISO values don’t agree.", "ISO is missing." }, 0..) |expected, i| {
        if (i == 1) @memset(data[682..688], 0); // Empty EXIF directory.
        var slot: ?*Prepared = null;
        var w: usize = 0;
        var h: usize = 0;
        try std.testing.expectEqual(0, sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &slot, &w, &h));
        defer sg_raw_release(slot);
        try std.testing.expectEqualStrings(expected, std.mem.span(sg_raw_iso_warning(slot.?) orelse return error.MissingWarning));
    }
}

test "GR III and Q3 with unknown sensitivity still decode the sensor pattern" {
    const fixtures = @import("raw_fixtures.zig");
    for ([_]bool{ false, true }, [_]u16{ 0, 65535 }) |q3, iso| {
        const data = try fixtures.mosaicDng(q3);
        defer std.testing.allocator.free(data);
        dng.field(data, if (q3) 1094 else 662, .little, 34855, 3, 1, iso);
        var slot: ?*Prepared = null;
        var w: usize = 0;
        var h: usize = 0;
        try std.testing.expectEqual(0, sg_raw_prepare(data.ptr, data.len, null, &slot, &w, &h));
        defer sg_raw_release(slot);
        if (q3) {
            try std.testing.expectEqualStrings("ISO couldn’t be read.", std.mem.span(sg_raw_iso_warning(slot.?) orelse return error.MissingWarning));
        } else try std.testing.expect(sg_raw_iso_warning(slot.?) == null);
        try std.testing.expectEqual(0, slot.?.iso);
        const pixels = slot.?.pixels(slot.?.colour);
        for (pixels) |pixel| {
            if (!std.meta.eql(pixel, pixels[0])) break;
        } else return error.MissingPattern;
    }
}

test "RAW boundary rejects nulls, mismatched Q3 calibration and short or overflowing rows before writing" {
    var slot: ?*Prepared = null;
    var w: usize = 1;
    var h: usize = 2;
    const data = gr3.fixture();
    try std.testing.expectEqual(1, sg_raw_prepare("", 0, null, &slot, &w, &h));
    try std.testing.expectEqual(5, sg_raw_prepare(&data, data.len, null, &slot, &w, &h));
    try std.testing.expectEqual(1, sg_raw_prepare(null, 1, null, &slot, &w, &h));
    try std.testing.expectEqual(1, sg_raw_prepare("", 0, null, null, &w, &h));
    try std.testing.expectEqual(1, sg_raw_prepare("", 0, null, &slot, null, &h));
    try std.testing.expectEqual(1, sg_raw_prepare("", 0, null, &slot, &w, null));
    try std.testing.expect(slot == null and w == 1 and h == 2);

    var pixels = [_][3]u16{ @splat(0), @splat(2048), @splat(65535) };
    var frame = testFrame(.q3, &pixels, 1);
    frame.iso = 200;
    const p = testProfile("LEICA Q3", "Adobe Standard v2");
    const lower = testProfile("leica q3", "Adobe Standard v2");
    var out: [14]u16 = @splat(123);
    const dst: [*]Pixel = @ptrCast(&out);
    try std.testing.expectEqual(1, sg_raw_reduce(null, 1, 1, &slot));
    try std.testing.expectEqual(1, sg_raw_reduce(&frame, 1, 1, null));
    try std.testing.expectEqual(1, sg_raw_render(null, &p, p.len, dst, 1, 3, 28, 10, null, 0, null, 0, &.{}));
    try std.testing.expectEqual(1, sg_raw_render(&frame, null, p.len, dst, 1, 3, 28, 10, null, 0, null, 0, &.{}));
    try std.testing.expectEqual(1, sg_raw_render(&frame, &p, p.len, null, 1, 3, 28, 10, null, 0, null, 0, &.{}));
    try std.testing.expectEqual(1, sg_raw_render(&frame, &p, p.len, dst, 1, 3, 28, 10, null, 0, null, 0, null));
    try std.testing.expectEqual(4, sg_raw_render(&frame, &lower, lower.len, dst, 1, 3, 28, 10, null, 0, null, 0, &.{}));
    for ([_][2]usize{ .{ 23, 8 }, .{ 27, 10 }, .{ 28, 6 }, .{ 28, 9 }, .{ std.math.maxInt(usize), std.math.maxInt(usize) - 1 } }) |layout| {
        try std.testing.expectEqual(2, sg_raw_render(&frame, &p, p.len, dst, 1, 3, layout[0], layout[1], null, 0, null, 0, &.{}));
    }
    try std.testing.expectEqual(@as([14]u16, @splat(123)), out);
    try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, dst, 1, 3, 28, 10, null, 0, null, 0, &.{}));
    try std.testing.expect(out[0] == 0 and out[5] > 0 and out[5] < out[10] and out[13] == 65535);
    try std.testing.expect(out[4] == 123 and out[9] == 123);
}

test "RAW off-grid profile uses all four tetrahedron vertices in RGB order" {
    // R, B, G fractions 3/4, 1/2, 1/4 give each vertex weight 1/4.
    const r = preview.knot(79);
    const g = preview.knot(68);
    const b = preview.knot(59);
    const rr = preview.knot(80);
    const gg = preview.knot(69);
    const bb = preview.knot(60);
    var corners = [_][3]u16{ .{ r, g, b }, .{ rr, g, b }, .{ rr, g, bb }, .{ rr, gg, bb } };
    var frame = testFrame(.gr3, &corners, 4);
    frame.baseline = -1;
    const p = testProfile("RICOH GR III", "Adobe Standard");
    var table: TestTable = undefined;
    testTable(&table);
    const points = std.mem.asBytes(&[_]f32{ 0, 0, 1, 1 });
    var direct: [4]Pixel = undefined;
    try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, &direct, 4, 1, 32, 32, &table, table.len, points, points.len, &.{}));
    corners[0] = .{ r + 3 * (rr - r) / 4, g + (gg - g) / 4, b + (bb - b) / 2 };
    frame.width = 1;
    frame.reduced = true;
    var actual: [1]Pixel = undefined;
    try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, &actual, 1, 1, 8, 8, &table, table.len, points, points.len, &.{}));
    for (0..3) |i| {
        var sum: f64 = 0;
        for (direct) |vertex| sum += sdr.tables().decode[vertex[i]];
        try std.testing.expectApproxEqAbs(sum / 4, sdr.tables().decode[actual[0][i]], 0.00004);
    }
    const colour = actual[0];
    try std.testing.expect(colour[0] > colour[2]);
    try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, &actual, 1, 1, 8, 8, null, 0, null, 0, &.{}));
    try std.testing.expect(colour[2] > actual[0][2]);
}

test "RAW GR III white has no jump across the 1.5 shoulder threshold" {
    var white: [1][3]u16 = @splat(@splat(65535));
    var frame = testFrame(.gr3, &white, 1);
    frame.baseline = -1;
    const p = testProfile("RICOH GR III", "Adobe Standard");
    var codes: [2]Pixel = undefined;
    for ([_]f64{ 4106, 4107 }, &codes) |k, *code| {
        try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, @ptrCast(code), 1, 1, 8, 8, null, 0, null, 0, &.{ .custom_white = true, .temperature = k }));
    }
    for (codes[0], codes[1]) |a, b| {
        try std.testing.expect(a > 63000 and @max(a, b) - @min(a, b) <= 4);
    }
}

test "RAW ProRAW reduces sensor light before the embedded curve and owns its calibration" {
    var camera = [_][3]u16{ @splat(0), @splat(65535), @splat(0), @splat(65535) };
    const embedded = try @import("iphone_profile.zig").testProfile(true);
    defer embedded.deinit(std.testing.allocator);
    var sites = [_][3]u16{ @splat(123), @splat(456) };
    const identity = [9]f64{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    const full = Prepared{
        .model = .{ .iphone = .{
            .model = @import("dcp_neutral.zig").iphone_models[0],
            .analog = @splat(1),
            .first = identity,
            .second = identity,
            .sites = &sites,
            .embedded = embedded,
        } },
        .width = 2,
        .height = 2,
        .neutral = @splat(1),
        .baseline = 1,
        .colour = .{ .storage = wrap(&camera) },
    };
    var reduced: ?*Prepared = null;
    try std.testing.expectEqual(0, sg_raw_reduce(&full, 1, 1, &reduced));
    defer sg_raw_release(reduced);
    var native: [4]Pixel = undefined;
    try std.testing.expectEqual(0, sg_raw_render(&full, null, 0, &native, 2, 2, 32, 16, null, 0, null, 0, &.{ .exposure_ev = -5 }));
    const scene = @import("import_scene.zig");
    try std.testing.expectEqual(scene.proPhoto(embedded.curve.eval((1.0 / 16.0 - 0.005) / 0.995)), native[1][0]);
    try std.testing.expectEqual(0, native[0][0]);
    camera[1] = .{ 65535, 32768, 4096 };
    try std.testing.expectEqual(0, sg_raw_render(&full, null, 0, &native, 2, 2, 32, 16, null, 0, null, 0, &.{ .exposure_ev = -5 }));
    try std.testing.expect(native[1][0] < 20000 and native[1][0] > native[1][1]);
    @memset(@constCast(embedded.grid), 0);
    @memset(&camera, @splat(0));
    @memset(&sites, @splat(0));
    const f = reduced.?;
    try std.testing.expectEqual(@as(Linear, @splat(32767.5)), f.colour.averages[0]);
    try std.testing.expectEqual(@as([3]u16, @splat(123)), f.model.iphone.sites[0]);
    var out: [1]Pixel = undefined;
    var last: u16 = 0;
    for ([_]f64{ -5, -1.01, -1, -0.99, 5 }) |ev| {
        try std.testing.expectEqual(0, sg_raw_render(f, null, 0, &out, 1, 1, 8, 8, null, 0, null, 0, &.{ .exposure_ev = ev }));
        try std.testing.expect(out[0][0] > last and out[0][3] == 65535);
        last = out[0][0];
        if (ev == -5) try std.testing.expectEqual(scene.proPhoto(embedded.curve.eval((32768.0 / 65535.0 / 16.0 - 0.005) / 0.995)), last);
    }
    var shot: Settings = undefined;
    try std.testing.expectEqual(0, sg_raw_as_shot(f, null, 0, &shot));
    try std.testing.expect(!shot.custom_white and shot.temperature > 5400 and shot.temperature < 5500);
    shot.exposure_ev = -1;
    shot.tint += 15;
    try std.testing.expectEqual(0, sg_raw_render(f, null, 0, &out, 1, 1, 8, 8, null, 0, null, 0, &shot));
    try std.testing.expectEqual(out[0][0], out[0][1]);
    shot.custom_white = true;
    try std.testing.expectEqual(0, sg_raw_render(f, null, 0, &out, 1, 1, 8, 8, null, 0, null, 0, &shot));
    try std.testing.expect(out[0][0] > out[0][1] and out[0][2] > out[0][1]);
    shot.temperature = 0;
    try std.testing.expectEqual(8, sg_raw_render(f, null, 0, &out, 1, 1, 8, 8, null, 0, null, 0, &shot));
    try std.testing.expectEqual(8, sg_raw_render(f, null, 0, &out, 1, 1, 8, 8, null, 0, null, 0, &.{ .monochrome = true }));
    try std.testing.expectEqual(8, sg_raw_render(f, null, 0, &out, 1, 1, 8, 8, "x", 1, null, 0, &.{}));
    try std.testing.expectEqual(1, sg_raw_render(f, null, 1, &out, 1, 1, 8, 8, null, 0, null, 0, &.{}));
}

test "RAW sampled black matches the original two-dimensional grid for different whites" {
    var pixels: [93 * 79][3]u16 = undefined;
    for (&pixels, 0..) |*pixel, i| {
        for (pixel, 0..) |*channel, c| channel.* = @truncate((3 * i + c) * 7919 + 2345);
    }
    const sites = try sdr.blackSites(std.testing.allocator, &pixels, 93);
    defer std.testing.allocator.free(sites);
    for ([_][3]f64{ .{ 1, 1, 1 }, .{ 1.1, 1, 0.84 } }) |white| {
        try std.testing.expectEqual(try sdr.estimateBlack(std.testing.allocator, wrap(&pixels), .{}, 93, white), try sdr.siteBlack(std.testing.allocator, sites, white));
    }
}

test "RAW Sony uses the base shoulder at every EV for both layouts" {
    var pixels: [4][3]u16 = @splat(.{ 22000, 29000, 18000 });
    const p = testProfile("Sony ILCE-7M4", "Adobe Standard");
    var frame = Prepared{
        .model = .{ .a7iv = .lossless },
        .width = 2,
        .height = 2,
        .neutral = .{ 0.75, 1, 0.9 },
        .baseline = sdr.sony_baseline,
        .colour = .{ .storage = wrap(&pixels) },
    };
    const transform = try Transform.init(try @import("dcp.zig").parse(&p), "Sony ILCE-7M4", 0, frame.neutral);
    const base = @exp2(frame.baseline + 1);
    const patch = try Shoulder.init(transform.neutral, base);

    var out: [4]Pixel = undefined;
    for ([_]f64{ -2, 0, 0.5, 1, 2 }) |ev| {
        const job = sdr.Render{
            .codes = .{},
            .camera = wrap(&pixels),
            .rgba = &out,
            .width = 2,
            .transform = transform,
            .ramp = base * @exp2(ev),
            .sensor = .{ .a7iv = patch },
            .response = &sdr.tables().response,
        };
        const expected = @import("import_scene.zig").proPhotoCodes(try job.develop(0));
        inline for (.{ .compressed, .lossless }) |layout| {
            frame.model = .{ .a7iv = layout };
            try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, &out, 2, 2, 32, 16, null, 0, null, 0, &.{ .exposure_ev = ev }));
            try std.testing.expectEqual(expected, out[0][0..3].*);
        }
    }
}

test "RAW lossless ZR defers Standard and renders the same fractional exposure in preview" {
    var shared: [16 * 16][3]u16 = @splat(@splat(0));

    const p = testProfile("Nikon ZR", "Adobe Standard");
    var frame = Prepared{
        .model = .zr,
        .width = 16,
        .height = 16,
        .neutral = .{ 0.75, 1, 0.9 },
        .baseline = sdr.zr_baseline,
        .iso = 100,
        .colour = .{ .storage = wrap(&shared) },
        .raw = "invalid",
    };
    var table: TestTable = undefined;
    @import("enhanced_profile.zig").fixture(&table);
    const points = std.mem.asBytes(&[_]f32{ 0, 0, 1, 1 });
    var output: [16 * 16]Pixel = undefined;
    // Only native Standard needs the second green interpolation.
    try std.testing.expectEqual(5, sg_raw_render(&frame, &p, p.len, &output, 16, 16, 2048, 128, null, 0, null, 0, &.{}));
    try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, &output, 16, 16, 2048, 128, &table, table.len, points, points.len, &.{}));
    try std.testing.expectEqual(Pixel{ 0, 0, 0, 65535 }, output[0]);
    // At a grid vertex, the fractional exposure must match the full patch.
    @memset(&shared, .{ preview.knot(26), preview.knot(25), preview.knot(24) });
    const edits = Settings{ .exposure_ev = 0.5 };
    try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, &output, 16, 16, 2048, 128, &table, table.len, points, points.len, &edits));
    const expected = output[0];
    frame.reduced = true;
    frame.raw = &.{};
    try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, &output, 16, 16, 2048, 128, &table, table.len, points, points.len, &edits));
    // The native detail kernel rounds each calibrated exposure to a
    // code before interpolation. The preview interpolates float vertices.
    for (expected[0..3], output[0][0..3]) |native, small|
        try std.testing.expect(@max(native, small) - @min(native, small) <= 1);
    try std.testing.expectEqual(expected[3], output[0][3]);
}

test "RAW slider edges render at both sizes and keep a warm ProRAW capture independent of the sliders" {
    const identity = [9]f64{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    const u = 0.3368;
    const v = 0.3605;
    const sites: [16][3]u16 = @splat(@splat(0));
    const embedded = try @import("iphone_profile.zig").testProfile(false);
    defer embedded.deinit(std.testing.allocator);
    const phone: Model = .{ .iphone = .{
        .model = wb.iphone_models[0],
        .first = identity,
        .second = identity,
        .analog = .{ v / (1.5 * u), 1, v / (2 - 0.5 * u - 5 * v) },
        .sites = &sites,
        .embedded = embedded,
    } };
    const cube = try preview.Cube.create();
    defer allocator.destroy(cube);
    var samples = [_][3]u16{ @splat(0), @splat(4096), .{ 65535, 15000, 700 } };
    var out: [samples.len]Pixel = undefined;
    const size = @sizeOf(@TypeOf(out));
    for ([_]Model{ .q3, .gr3, .{ .a7iv = .lossless }, .zr, phone, phone }, 0..) |model, i| {
        const name: []const u8 = switch (model) {
            .cr2, .cr3, .dng, .raf, .bayer => unreachable,
            .r6 => "Canon EOS R6 Mark III",
            .canon5d4 => "Canon EOS 5D Mark IV",
            .q3 => "LEICA Q3",
            .gr3 => "RICOH GR III",
            .arw => unreachable,
            .a7iv => "Sony ILCE-7M4",
            .nef => unreachable,
            .zr => "Nikon ZR",
            .iphone => wb.iphone_models[0],
        };
        const p = testProfile(name, if (model == .q3) "Adobe Standard v2" else "Adobe Standard");
        const data: ?[*]const u8 = if (i == 5) null else &p;
        const len: usize = if (data != null) p.len else 0;
        var frame = testFrame(model, &samples, samples.len);
        frame.cube = cube;
        for ([_]bool{ false, true }) |reduced| {
            frame.reduced = reduced;
            if (model == .iphone) {
                var shot: Settings = undefined;
                try std.testing.expectEqual(0, sg_raw_as_shot(&frame, data, len, &shot));
                try std.testing.expectEqual(2000, shot.temperature);
                try std.testing.expectEqual(0, sg_raw_render(&frame, data, len, &out, samples.len, 1, size, size, null, 0, null, 0, &shot));
                // The capture is below 2000 K. Reset keeps the embedded
                // grey neutral, while a manual 2000 K white warms it.
                if (data == null) {
                    try std.testing.expect(out[1][0] == out[1][1] and out[1][1] == out[1][2]);
                    shot.custom_white = true;
                    try std.testing.expectEqual(0, sg_raw_render(&frame, data, len, &out, samples.len, 1, size, size, null, 0, null, 0, &shot));
                    try std.testing.expect(out[1][0] > out[1][2]);
                }
            }
            for ([_]f64{ 2000, 2025, 2500, 2856, 4000, 6504, 12000, 25000, 49975, 50000 }) |k| {
                for ([_]f64{ -150, -149, 40, 149, 150 }) |tint| {
                    const edits = Settings{ .temperature = k, .tint = tint, .custom_white = true };
                    try std.testing.expectEqual(0, sg_raw_render(&frame, data, len, &out, samples.len, 1, size, size, null, 0, null, 0, &edits));
                    try std.testing.expectEqual(Pixel{ 0, 0, 0, 65535 }, out[0]);
                    try std.testing.expect(!std.meta.eql(out[0], out[1]));
                }
            }
        }
    }
}

test "Develop packs a snapped portrait crop into padded RAW rows" {
    var pixels = [_][3]u16{ @splat(0), @splat(2048), @splat(65535) };
    var frame = testFrame(.q3, &pixels, 3);
    frame.iso = 200;
    const p = testProfile("LEICA Q3", "Adobe Standard v2");
    var out: [10]u16 = @splat(123);
    const dst: [*]Pixel = @ptrCast(&out);
    // EXIF 3 snaps the far margin from 0.5 to 1. The crop starts at black.
    const settings = Settings{ .develop = &.{ .crop = .{ 1.0 / 6.0, 0, 5.0 / 6.0, 1 }, .sensor_orientation = 3, .turns = 1 } };
    try std.testing.expectEqual(2, sg_raw_render(&frame, &p, p.len, dst, 3, 1, 17, 10, null, 0, null, 0, &settings));
    try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, dst, 3, 1, 18, 10, null, 0, null, 0, &settings));
    try std.testing.expect(out[0] == 0 and out[5] > 0 and out[5] < 65535);
    try std.testing.expect(out[3] == 65535 and out[8] == 65535 and out[4] == 123 and out[9] == 123);
}

test "dragging between controls matches a fresh preview after curve, crop and exposure changes" {
    var camera: [32 * 20][3]u16 = undefined;
    for (&camera, 0..) |*rgb, i| rgb.* = .{ @intCast(i * 43), @intCast(i * 71), 7500 };
    const frame = testFrame(.q3, &camera, 32);
    const profile_data = testProfile("LEICA Q3", "Adobe Standard v2");
    var small: ?*Prepared = null;
    try std.testing.expectEqual(0, sg_raw_reference_reduce(&frame, 16, 10, &small));
    defer sg_raw_release(small);
    var fresh = small.?.*;
    fresh.cache = null;
    var points = [_]@import("curve.zig").Point{ .{ .x = 0, .y = 0 }, .{ .x = 0.5, .y = 0.6 }, .{ .x = 1, .y = 1 } };
    var edits = stages.Settings{ .texture = 60, .dehaze = 35, .grain = 40 };
    edits.curves[0] = .{ .points = &points, .count = points.len };
    var options = Settings{ .develop = &edits };
    for (0..15) |i| {
        switch (i) {
            0 => {},
            1, 2 => edits.grain += 5,
            3 => edits.turns = 1,
            4 => edits.vignette = 35,
            5 => points[1].y = 0.35,
            6 => options.exposure_ev = -1,
            7 => edits.contrast = -40,
            8 => edits.clarity = 80,
            9 => edits.grain = 70,
            10 => edits.calibration.hue[0] = 55,
            11 => edits.mixer[0].hue = 50,
            12 => {
                points[1].y = 0.45;
                edits.mixer[0].hue = -60;
            },
            13 => edits.grain = 55,
            14 => edits.black_and_white = true,
            else => unreachable,
        }
        var actual: [160]Pixel = @splat(@splat(0));
        var expected: [160]Pixel = undefined;
        const stride: usize = if (edits.turns == 0) 128 else 80;
        for ([_]*Prepared{ small.?, &fresh }, [_]*[160]Pixel{ &actual, &expected }) |source, output| {
            try std.testing.expectEqual(0, sg_raw_render(source, &profile_data, profile_data.len, output, 16, 10, @sizeOf(@TypeOf(actual)), stride, null, 0, null, 0, &options));
        }
        try std.testing.expectEqualSlices(Pixel, &expected, &actual);
    }
}

test "RAW white retains distinct highlight levels in the linear Develop picture" {
    var samples = [_][3]u16{ @splat(32768), @splat(65535) };
    var frame = testFrame(.q3, &samples, 2);
    frame.neutral = .{ 0.75, 1, 0.9 };
    const p = testProfile("LEICA Q3", "Adobe Standard v2");
    var rgb: [2]Linear = undefined;
    const settings = Settings{ .exposure_ev = 4 };
    try std.testing.expectEqual(0, develop(&frame, &rgb, try readProfile(&frame, &p), null, settings));
    try std.testing.expect(rgb[0][1] > 1 and rgb[1][1] > rgb[0][1]);
    var pixels: [2]Pixel = undefined;
    try std.testing.expectEqual(0, sg_raw_render(&frame, &p, p.len, &pixels, 2, 1, 16, 16, null, 0, null, 0, &settings));
    for (pixels) |pixel| try std.testing.expectEqual(65535, pixel[1]);
}

test "profile tone deepens shadows and lifts midtones without clipping" {
    for ([_]f64{ 0, measured.cameras.get(.a7iv).exposure_ev }) |ev| {
        var curve: profile.Response = undefined;
        profileTone(.{ .gain = @exp2(ev) }, false, &curve);
        try std.testing.expectEqual(0, curve[0]);
        try std.testing.expectEqual(1, curve[4096]);
        for (curve[0..4096], curve[1..]) |x, y| try std.testing.expect(x < y);
        try std.testing.expect(curve[64] < 0.015625);
        try std.testing.expect(curve[1024] > 0.25);
    }
}

test "R6 specular headroom lifts grey and keeps bright steps distinct" {
    var pixels = [_][3]u16{ @splat(12000), @splat(62000), @splat(65535) };
    var frame = testFrame(.{ .r6 = .{
        .cal = .{ .levels = .{ .iso = 6400, .black = 2048, .white = 14351 }, .neutral = @splat(1), .diagonal = @splat(1), .baseline = 0, .signature = "" },
        .geometry = @import("r6_geometry.zig").uncorrected,
    } }, &pixels, pixels.len);
    frame.camera_profile = measured.cameras.get(.r6).matrices;
    var image: [pixels.len]Linear = undefined;
    try std.testing.expectEqual(0, sg_raw_profile_linear(&frame, 1, &image, 9, &.{}));
    const original = image;
    frame.model.r6.cal.levels.headroom_ev = 0.1;
    try std.testing.expectEqual(0, sg_raw_profile_linear(&frame, 1, &image, 9, &.{}));
    try std.testing.expect(image[0][1] > original[0][1]);
    try std.testing.expect(image[1][1] < image[2][1]);
    try std.testing.expectEqual(original[2], image[2]);

    // Equal headroom must give both CR3 paths the same response.
    var measured_tables: ProfileTables = undefined;
    var general_tables: ProfileTables = undefined;
    _ = try profileJob(&frame, .{}, &measured_tables, &.{}, null);
    frame.model = .{ .cr3 = .{ .headroom_ev = 0.1 } };
    frame.camera_profile = measured.cr3;
    _ = try profileJob(&frame, .{}, &general_tables, &.{}, null);
    try std.testing.expectEqualSlices(f64, &measured_tables.tone, &general_tables.tone);
}

test "estimated RAF keeps Colour Noise active on low ISO speckles" {
    var samples: [64 * 64][3]u16 = @splat(@splat(12000));
    const spot = 32 * 64 + 32;
    samples[spot][2] += 200;
    var frame = testFrame(.raf, &samples, 64);
    frame.camera_profile = measured.all_sensors;
    frame.estimated_profile = true;
    frame.iso = 160;
    frame.noise = .{ .a = @splat(1.4e-5), .b = @splat(1e-8) };
    const cal = (try colourCalibration(&frame)).?;
    const filtered = try chroma.apply(std.testing.allocator, wrap(&samples), .{}, 64, &cal, &.{ .chroma = 25 }, null);
    try std.testing.expect(filtered != null);
    defer std.testing.allocator.free(filtered.?);
    const pixel = bare(filtered.?[spot]);
    try std.testing.expect(pixel[2] < pixel[1] + 50);
}

test "estimated RAF red moves away from pink and grey stays neutral" {
    var samples = [_][3]u16{ .{ 9000, 4000, 1600 }, .{ 3000, 6000, 3750 } };
    var frame = testFrame(.raf, &samples, samples.len);
    frame.camera_profile = measured.all_sensors;
    frame.neutral = .{ 0.5, 1, 0.625 };
    var tables: ProfileTables = undefined;
    const plain = try profileJob(&frame, .{}, &tables, &.{}, null);
    const original = try plain.linearPixel(0);
    const grey = try plain.linearPixel(1);
    frame.estimated_profile = true;
    const estimated = try profileJob(&frame, .{}, &tables, &.{}, null);
    const red = try estimated.linearPixel(0);
    try std.testing.expect(red[1] > original[1] and red[2] < original[2]);
    try std.testing.expectEqual(grey, try estimated.linearPixel(1));
}

test "estimated colour softens bright green without changing warm highlights" {
    var samples = [_][3]u16{ .{ 6500, 22000, 6400 }, .{ 16000, 22000, 6400 } };
    var frame = testFrame(.{ .arw = .{ .red = measured.arw_red } }, &samples, samples.len);
    frame.camera_profile = measured.arw;
    frame.neutral = .{ 0.5, 1, 0.625 };
    var tables: ProfileTables = undefined;
    frame.estimated_profile = true;
    const estimated = try profileJob(&frame, .{}, &tables, &.{}, null);
    var plain = estimated;
    plain.soften_green = false;
    const leaf = try plain.develop(0);
    const gold = try plain.develop(1);
    const green = try estimated.develop(0);
    try std.testing.expect(green[1] == leaf[1] and green[0] > leaf[0] and green[2] > leaf[2]);
    try std.testing.expectEqual(gold, try estimated.develop(1));
}

test "estimated ARW preserves orange, neutral grey and the cyan side of blue" {
    var samples = [_][3]u16{ .{ 5000, 2000, 1000 }, .{ 3000, 6000, 3750 }, .{ 10240, 26624, 25600 } };
    var frame = testFrame(.{ .arw = .{ .red = measured.arw_red } }, &samples, samples.len);
    frame.camera_profile = measured.arw;
    frame.estimated_profile = true;
    frame.neutral = .{ 0.5, 1, 0.625 };
    var tables: ProfileTables = undefined;
    const job = try profileJob(&frame, .{}, &tables, &.{}, null);
    const orange = wb.multiply(@bitCast(@import("gamut.zig").srgb), try job.linearPixel(0));
    try std.testing.expect(orange[0] > orange[1] and orange[1] > orange[2]);
    const grey = try job.linearPixel(1);
    for (grey[1..]) |channel| try std.testing.expectApproxEqAbs(grey[0], channel, 1e-8);
    const blue = @import("import_scene.zig").toLab(try job.develop(2));
    try std.testing.expect(blue[1] < 0 and blue[2] < 0);
    var darker = job;
    darker.ramp *= 0.5;
    for (try job.linearPixel(2), try darker.linearPixel(2)) |a, b| try std.testing.expectApproxEqAbs(a, 2 * b, 1e-10);
}

test "Sony sky stays on the cyan side of blue with either α7 IV layout" {
    var samples = [_][3]u16{.{ 10240, 26624, 25600 }};
    for ([_]Model{ .{ .a7iv = .compressed }, .{ .a7iv = .lossless } }) |model| {
        var frame = testFrame(model, &samples, 1);
        frame.camera_profile = measured.a7iv;
        frame.neutral = .{ 0.5, 1, 0.625 };
        var tables: ProfileTables = undefined;
        const job = try profileJob(&frame, .{}, &tables, &.{}, null);
        const blue = @import("import_scene.zig").toLab(try job.develop(0));
        try std.testing.expect(blue[1] < 0 and blue[2] < 0);
    }
}

test "measured profiles preserve As Shot grey without a file or an external profile" {
    const neutral = [3]f64{ 0.5, 1, 0.625 };
    for (measured.cameras.values) |entry| {
        const p = entry.matrices orelse continue;
        const t = try profileTransform(p, neutral, .{});
        const grey = try t.stages(.{ 0.125, 0.25, 0.15625 });
        for (grey.linear) |v| try std.testing.expectApproxEqAbs(0.25, v, 1e-10);
        try std.testing.expectEqual(grey.linear, grey.looked);
    }
}

test "Monochrome retains the colour guide for B&W Mix before grading and grain" {
    var pixels: [16][3]u16 = @splat(.{ 18000, 12000, 6000 });
    var frame = testFrame(.gr3, &pixels, pixels.len);
    frame.camera_profile = measured.eos5d4;
    var image: [16]Linear = undefined;
    var d = stages.Settings{};
    const settings = Settings{ .develop = &d };
    try std.testing.expectEqual(0, sg_raw_profile_linear(&frame, 1, &image, 48, &settings));
    const y = @import("import_scene.zig").luminance(.{ image[0][0], image[0][1], image[0][2] });
    try std.testing.expectEqual(0, sg_raw_profile_linear(&frame, 2, &image, 48, &settings));
    for (image[0]) |channel| try std.testing.expectApproxEqAbs(y, channel, 1e-6);
    d.grey_mix = @splat(25);
    try std.testing.expectEqual(0, sg_raw_profile_linear(&frame, 2, &image, 48, &settings));
    try std.testing.expect(image[0][0] > y);
    d.grading[3] = .{ .hue = 45, .saturation = 50, .luminance = 0 };
    d.grain = 60;
    try std.testing.expectEqual(0, sg_raw_profile_linear(&frame, 2, &image, 48, &settings));
    try std.testing.expect(image[0][0] != image[0][2]);
    try std.testing.expect(!std.meta.eql(image, @as([16]Linear, @splat(image[0]))));
}

test "matrix profile checks requests, shares preparation and reverses the reduced crop" {
    const original = [_][3]u16{ @splat(0), .{ preview.knot(68), preview.knot(52), preview.knot(60) }, @splat(65535) };
    var pixels = original;
    var frame = Prepared{
        .model = .gr3,
        .colour = .{ .storage = wrap(&pixels) },
        .width = 3,
        .height = 1,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
    };
    var out: [3]Pixel = undefined;
    try std.testing.expectEqual(4, sg_raw_profile(&frame, 1, &out, 3, 1, &.{}));
    frame.camera_profile = measured.eos5d4;
    try std.testing.expectEqual(2, sg_raw_profile(&frame, 1, &out, 1, 3, &.{}));
    try std.testing.expectEqual(8, sg_raw_profile(&frame, -1, &out, 3, 1, &.{}));
    try std.testing.expectEqual(0, sg_raw_profile(&frame, 1, &out, 3, 1, &.{}));
    try std.testing.expectEqual(Pixel{ 0, 0, 0, 65535 }, out[0]);
    try std.testing.expect(out[1][0] != out[1][1]);
    try std.testing.expectEqual(Pixel{ 65535, 65535, 65535, 65535 }, out[2]);
    var mono: [3]Pixel = undefined;
    try std.testing.expectEqual(0, sg_raw_profile(&frame, 2, &mono, 3, 1, &.{}));
    for (mono) |v| try std.testing.expect(v[0] == v[1] and v[1] == v[2] and v[3] == 65535);
    frame.reduced = true;
    frame.rotation = .half;
    var small: [3]Pixel = undefined;
    try std.testing.expectEqual(0, sg_raw_profile(&frame, 1, &small, 3, 1, &.{}));
    std.mem.reverse(Pixel, &out);
    try std.testing.expectEqual(out, small);
    try std.testing.expectEqual(0, sg_raw_profile(&frame, 2, &small, 3, 1, &.{}));
    std.mem.reverse(Pixel, &mono);
    try std.testing.expectEqual(mono, small);
    try std.testing.expectEqual(original, pixels);
}

test "linear iPhone camera profile applies AnalogBalance only once" {
    var input: @import("iphone_dng.zig").Input = undefined;
    input.first = .{ 0.6, 0, 0, 0, 1, 0, 0, 0, 0.7 };
    input.second = .{ 0.5, 0, 0, 0, 1, 0, 0, 0, 0.6 };
    input.analog = .{ 2, 1, 1.6 };
    const frame = Prepared{
        .model = .{ .iphone = .{ .first = input.first, .second = input.second, .analog = input.analog, .sites = &.{}, .model = "", .embedded = null } },
        .neutral = @splat(1),
        .width = 1,
        .height = 1,
        .baseline = 0,
    };
    var shot: Settings = undefined;
    try std.testing.expectEqual(0, sg_raw_as_shot(&frame, null, 0, &shot));
    try std.testing.expect(shot.valid());
    for ([_]?f64{ null, 2000, 4100, 50000 }) |kelvin| {
        const t = try cameraTransform(&frame, .{ .custom_white = kelvin != null, .temperature = kelvin orelse 0 });
        const m = try @import("iphone_import.zig").embeddedMatrix(input.first, input.second, input.analog, if (kelvin) |k| .{ k, 0 } else null);
        const sample = [3]f64{ 0.02, 0.025, 0.035 };
        const rgb = (try t.stages(sample)).linear;
        for (rgb, 0..) |v, i| {
            const row = m[3 * i ..][0..3];
            try std.testing.expectApproxEqAbs(std.math.clamp(row[0] * sample[0] + row[1] * sample[1] + row[2] * sample[2], 0, 1), v, 1e-10);
        }
    }
}

test "All profiles keep balanced ramps neutral through exposure and both spectral illuminants" {
    var ramp: [129][3]u16 = undefined;
    var out: [ramp.len]Pixel = undefined;
    var frame = testFrame(.gr3, &ramp, ramp.len);
    const p = measured.cameras.get(.r6).matrices.?;
    frame.camera_profile = p;
    for ([_]f64{ 2856, 6504 }) |k| {
        const white = try wb.custom(p, .{ k, 0 }, @splat(1), @splat(1));
        for (&ramp, 0..) |*pixel, i| {
            for (pixel, white) |*v, gain| v.* = @intFromFloat(@round(gain * 65535 * @as(f64, @floatFromInt(i)) / (ramp.len - 1)));
        }
        for ([_]c_int{ 1, 2 }) |choice| {
            var mid: u16 = 0;
            for ([_]f64{ -5, 0, 5 }) |ev| {
                const edits = Settings{ .custom_white = true, .temperature = k, .exposure_ev = ev };
                try std.testing.expectEqual(0, sg_raw_profile(&frame, choice, &out, ramp.len, 1, &edits));
                var previous: u16 = 0;
                for (out) |rgb| {
                    const high = @max(rgb[0], rgb[1], rgb[2]);
                    const low = @min(rgb[0], rgb[1], rgb[2]);
                    try std.testing.expect(high - low <= (if (choice == 2) @as(u16, 0) else 1));
                    try std.testing.expect(low >= previous);
                    previous = low;
                }
                try std.testing.expect(out[16][0] > mid);
                mid = out[16][0];
            }
        }
    }
}

test "Colour retains sub-code shadow detail and neutral averages at high gain" {
    // Each block covers one lit site. Rounding the red or blue average
    // before white balance tints both blocks and collapses nearby levels.
    var camera: [32][3]u16 = @splat(@splat(0));
    camera[0] = .{ 8, 16, 10 };
    camera[4] = .{ 12, 24, 15 };
    var full = testFrame(.gr3, &camera, 8);
    full.neutral = .{ 0.5, 1, 0.625 };
    full.baseline = 4;
    full.camera_profile = measured.eos5d4;
    var small: ?*Prepared = null;
    try std.testing.expectEqual(0, sg_raw_reduce(&full, 2, 1, &small));
    defer sg_raw_release(small);
    var pixels: [2]Pixel = undefined;
    try std.testing.expectEqual(0, sg_raw_profile(small.?, 1, &pixels, 2, 1, &.{ .exposure_ev = 5 }));
    try std.testing.expect(pixels[0][0] > 0 and pixels[1][0] > pixels[0][0]);
    for (pixels) |rgb| try std.testing.expect(rgb[0] == rgb[1] and rgb[1] == rgb[2]);
}

test "Colour recovers bright light before the curve when exposure is pulled" {
    // The first two samples differ above balanced white. At -2 EV those
    // levels are visible again. The saturated lamp must not turn magenta.
    var camera = [_][3]u16{ .{ 40000, 60000, 40000 }, .{ 48000, 60000, 48000 }, @splat(65535) };
    var frame = testFrame(.gr3, &camera, camera.len);
    frame.neutral = .{ 0.5, 1, 0.5 };
    frame.camera_profile = measured.eos5d4;
    var pixels: [camera.len]Pixel = undefined;
    try std.testing.expectEqual(0, sg_raw_profile(&frame, 1, &pixels, camera.len, 1, &.{ .exposure_ev = -2 }));
    try std.testing.expect(pixels[1][0] > pixels[0][0] and pixels[1][2] > pixels[0][2]);
    const lamp = pixels[2];
    try std.testing.expect(lamp[0] == lamp[1] and lamp[1] == lamp[2] and lamp[1] < 65535);

    // Past the white endpoint, a mixer adjustment must not bring
    // back the single strongest channel from the unbounded scene.
    camera[0] = .{ 19000, 39000, 47000 };
    var develop_settings = stages.Settings{};
    develop_settings.mixer[4].luminance = -40;
    develop_settings.mixer[5].luminance = -40;
    const raised = Settings{ .exposure_ev = 3, .develop = &develop_settings };
    try std.testing.expectEqual(0, sg_raw_profile(&frame, 1, &pixels, camera.len, 1, &raised));
    try std.testing.expectEqual(Pixel{ 65535, 65535, 65535, 65535 }, pixels[0]);
}

test "all seven cameras pick a neutral before the profile and deliver edited ProPhoto TIFF pixels" {
    const models = [_]Model{
        .q3,                                                                                                .gr3,                                                                           .zr, .{ .a7iv = .lossless },
        .{ .r6 = .{ .cal = std.mem.zeroes(@import("r6_mosaic.zig").Calibration), .geometry = undefined } }, .{ .canon5d4 = .{ .high_pedestal = false, .orientation = 1, .shadows = .{} } },
        .{ .iphone = .{
            .first = measured.eos5d4.matrix1.?,
            .second = measured.eos5d4.matrix2.?,
            .analog = .{ 2, 1, 1.6 },
            .sites = &.{},
            .model = wb.iphone_models[0],
            .embedded = null,
        } },
    };
    for (models) |model| {
        var pixels: [12 * 8][3]u16 = @splat(@splat(0));
        var frame = testFrame(model, &pixels, 12);
        // The DNG fixtures lend a dual-illuminant calibration, as a DNG does.
        if (model != .iphone) frame.camera_profile = measured.cameras.get(model).matrices orelse measured.eos5d4;
        frame.neutral = .{ 0.5, 1, 0.625 };
        var settings: Settings = undefined;
        try std.testing.expectEqual(0, sg_raw_as_shot(&frame, null, 0, &settings));
        try std.testing.expectEqual(8, sg_raw_pick_white(&frame, 4, 4, &settings));
        const target = try cameraTransform(&frame, .{ .temperature = 5300, .tint = 8, .custom_white = true });
        for (pixels[0..], 0..) |*pixel, i| {
            if (i % 12 < 8) {
                for (pixel, target.neutral) |*v, k| {
                    v.* = @intFromFloat(@round(12000 * k));
                }
            } else pixel.* = .{ 13000, 8000, 4500 };
        }
        try std.testing.expectEqual(0, sg_raw_pick_white(&frame, 3, 4, &settings));
        try std.testing.expect(settings.custom_white and settings.valid());
        var develop_settings = stages.Settings{ .turns = 1 };
        settings.develop = &develop_settings;
        for ([_]c_int{ 1, 2 }) |choice| {
            var out: [pixels.len]Pixel = undefined;
            try std.testing.expectEqual(0, sg_raw_profile(&frame, choice, &out, 8, 12, &settings));
            var greys: usize = 0;
            for (out) |pixel| {
                try std.testing.expectEqual(65535, pixel[3]);
                if (@max(pixel[0], pixel[1], pixel[2]) - @min(pixel[0], pixel[1], pixel[2]) < 100) greys += 1;
            }
            try std.testing.expectEqual(@as(usize, if (choice == 2) 96 else 64), greys);
            var warmed = settings;
            warmed.temperature += 500;
            warmed.tint += 20;
            var changed: [pixels.len]Pixel = undefined;
            try std.testing.expectEqual(0, sg_raw_profile(&frame, choice, &changed, 8, 12, &warmed));
            try std.testing.expect(!std.mem.eql(Pixel, &out, &changed));
        }
    }
}

test "only Q3 previews average noisy colours in linear light after the point curve" {
    const t = std.testing;
    const identity = [9]f64{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    const phone: Model = .{ .iphone = .{ .model = wb.iphone_models[0], .analog = @splat(1), .first = identity, .second = identity, .sites = &@as([16][3]u16, @splat(@splat(0))), .embedded = null } };
    const five: Model = .{ .canon5d4 = .{ .high_pedestal = true, .orientation = 1, .shadows = .{}, .highlight_curve = 1 } };
    const six: Model = .{ .r6 = .{
        .cal = .{ .levels = .{ .iso = 6400, .black = 2048, .white = 14351 }, .neutral = @splat(1), .diagonal = @splat(1), .baseline = 0, .signature = "" },
        .geometry = .{ .planes = @splat(.{ 1, 0, 0, 0 }), .radius = 1, .wide = false },
    } };
    const centre = preview.knot(25);
    const hi = centre + 200;
    const lo = centre - 200;
    var pixels = [_][3]u16{ .{ hi, hi, hi }, .{ hi, lo, lo }, .{ lo, hi, lo }, .{ lo, lo, hi } };
    var table: TestTable = undefined;
    testTable(&table);
    const points = std.mem.asBytes(&[_]f32{ 0, 0, 0.5, 0.625, 1, 1 });
    const settings = Settings{ .exposure_ev = 1, .develop = &.{ .contrast = 20 } };
    for ([_]Model{ .q3, .gr3, .{ .a7iv = .lossless }, .zr, phone, five, six }) |model| {
        const p = testProfile(switch (model) {
            .cr2, .cr3, .dng, .raf, .bayer => unreachable,
            .r6 => "Canon EOS R6 Mark III",
            .canon5d4 => "Canon EOS 5D Mark IV",
            .q3 => "LEICA Q3",
            .gr3 => "RICOH GR III",
            .arw => unreachable,
            .a7iv => "Sony ILCE-7M4",
            .nef => unreachable,
            .zr => "Nikon ZR",
            .iphone => |cal| cal.model,
        }, if (model == .q3) "Adobe Standard v2" else "Adobe Standard");
        var full = testFrame(model, &pixels, 2);
        var pair: [2]Pixel = undefined;
        for (&pair, 0..) |*result, i| {
            // Give even uncalibrated cameras a model to catch accidental use.
            full.noise = if (i == 0) null else raw_noise.measured(.q3, 12500);
            var reduced: ?*Prepared = null;
            try t.expectEqual(0, sg_raw_reference_reduce(&full, 1, 1, &reduced));
            defer sg_raw_release(reduced);
            try t.expectEqual(0, sg_raw_render(reduced, &p, p.len, @ptrCast(result), 1, 1, 8, 8, &table, table.len, points, points.len, &settings));
        }
        if (model != .q3) {
            try t.expectEqual(pair[0], pair[1]);
            continue;
        }
        var native: [4]Pixel = undefined;
        try t.expectEqual(0, sg_raw_render(&full, &p, p.len, &native, 2, 2, 32, 16, &table, table.len, points, points.len, &settings));
        try t.expect(!std.meta.eql(pair[0], pair[1]));
        const linear = &sdr.tables().decode;
        for (0..3) |c| {
            var mean: f64 = 0;
            for (native) |pixel| mean += linear[pixel[c]] / 4;
            const expected = sdr.proPhoto(mean);
            try t.expect(@max(expected, pair[1][c]) - @min(expected, pair[1][c]) < 257);
        }
    }
}

test "Metal colour reduction preserves native area means and calibrated noise across turns" {
    if (comptime @import("builtin").os.tag != .macos) return error.SkipZigTest;
    const gpu = @import("preview.zig");
    if (!gpu.sg_metal_available()) return error.SkipZigTest;
    const t = std.testing;
    var gen = std.Random.DefaultPrng.init(337);
    for (std.enums.values(Rotation), 0..) |rotation, i_turn| {
        const w = ([_]usize{ 19, 73, 131, 264 })[i_turn % 4];
        const iso = ([_]u32{ 400, 1600, 0, 25600 })[i_turn % 4];
        const h = w * 2;
        const pixels = try allocator.alloc([3]u16, w * h);
        defer allocator.free(pixels);
        for (pixels, 0..) |*pixel, i| {
            const level: u16 = @intCast(60000 * (i / w) / h);
            for (pixel) |*v| v.* = level + gen.random().uintLessThan(u16, 4096);
        }
        var src = testFrame(.q3, pixels, w);
        src.camera_profile = measured.eos5d4;
        src.rotation = rotation;
        src.iso = iso;
        src.noise = raw_noise.measured(.q3, iso) orelse .{ .a = @splat(0.0004), .b = @splat(1e-7) };
        src.input.built_in = true;
        src.chroma_calibration = try colourCalibration(&src);
        src.meter = try gpu.meterCamera(&src.colour.buffer, wrap(pixels), .{}, src.sensorWidth(), 65535);
        defer src.colour.buffer.?.release();
        for ([_]f32{ 0, 1, 12, 25, 50, 100 }) |amount| {
            var filtered: ?*Prepared = null;
            try t.expectEqual(0, sg_raw_colour(&src, amount, 62, 37, &filtered));
            defer sg_raw_release(filtered);
            // A dragged colour setting must keep the sensor grid and its
            // neighbours even when the visible rectangle starts mid-cell.
            if (amount == 100) {
                const rect = @import("region.zig").Rect{ .x = w / 2, .y = w, .width = 9, .height = 11 };
                const live = gpu.sg_preview_region(&src, rect) orelse return error.Metal;
                defer gpu.sg_preview_release(live);
                const settled = gpu.sg_preview_region(filtered.?, rect) orelse return error.Metal;
                defer gpu.sg_preview_release(settled);
                live.noise = .{ .colour = amount, .detail = 62, .smoothness = 37 };
                var seconds: f64 = undefined;
                const a = gpu.sg_preview_render(live, &.{}, &seconds) orelse return error.Metal;
                const b = gpu.sg_preview_render(settled, &.{}, &seconds) orelse return error.Metal;
                try t.expectEqualSlices(Pixel, a[0 .. rect.width * rect.height], b[0 .. rect.width * rect.height]);
            }
            var unmetered = src;
            unmetered.colour.buffer = null;
            var expected: ?*Prepared = null;
            try t.expectEqual(0, sg_raw_colour(&unmetered, amount, 62, 37, &expected));
            defer sg_raw_release(expected);
            for (bare(expected.?.colour.storage), bare(filtered.?.colour.storage)) |a, b| {
                for (a, b) |x, y| try t.expect(@abs(@as(i32, x) - y) <= 2);
            }
            // Compare the area and bucket arithmetic on exactly the same
            // rounded samples, independent of the filter's rounding above.
            var reference = filtered.?.*;
            reference.colour.buffer = null;
            var cpu: ?*Prepared = null;
            var metal: ?*Prepared = null;
            const cols = w / 4;
            try t.expectEqual(0, sg_raw_reduce(&reference, cols, cols * 2, &cpu));
            defer sg_raw_release(cpu);
            try t.expectEqual(0, sg_raw_colour_reduce(&src, cols, cols * 2, amount, 62, 37, &metal));
            defer sg_raw_release(metal);
            // A prepared frame filters first. A cold Grid tile filters
            // while reducing. Reopening the project must give the same tile.
            var prepared: ?*Prepared = null;
            try t.expectEqual(0, sg_raw_reduce(filtered.?, cols, cols * 2, &prepared));
            defer sg_raw_release(prepared);
            try t.expectEqualSlices(Linear, prepared.?.colour.averages, metal.?.colour.averages);
            for (cpu.?.colour.averages, metal.?.colour.averages) |a, b| {
                for (a, b) |x, y| try t.expectApproxEqAbs(x, y, 0.01);
            }
            try t.expectEqual(cpu.?.noise_curve == null, metal.?.noise_curve == null);
            if (cpu.?.noise_curve) |curve| {
                // This noise pattern stays clear of bucket boundaries.
                // With clipped edges, f32 rounding can move a site to a neighbour.
                for (curve.buckets, metal.?.noise_curve.?.buckets) |a, b| {
                    try t.expectEqual(a.count, b.count);
                    // Metal subtracts the centred moments in f32. Bound
                    // rounding by the variance, even for cancelling pairs.
                    const tolerance = @max(2 * a.count, 1e-5 * @max(a.cov[0], a.cov[1], a.cov[2]));
                    for (@as([6]f64, a.cov), @as([6]f64, b.cov)) |x, y|
                        try t.expectApproxEqAbs(x, y, tolerance);
                }
            }
        }
    }
}

test "changing RAW colour noise never accumulates and a reduced frame owns its result" {
    const w = 48;
    var pixels: [w * w][3]u16 = undefined;
    for (&pixels, 0..) |*p, i| {
        p.* = if (i % 2 == 0) .{ 7200, 12000, 6800 } else .{ 4800, 12000, 9200 };
    }
    const original = pixels;
    const src = Prepared{
        .model = .gr3,
        .camera_profile = measured.eos5d4,
        .colour = .{ .storage = wrap(&pixels) },
        .width = w,
        .height = w,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
        .noise = .{ .a = @splat(0.001), .b = @splat(1e-6) },
    };
    var previous: u16 = 65535;
    var first: [w * w][3]u16 = undefined;
    for ([_]f32{ 0, 10, 25, 50, 100, 25, 0 }, 0..) |amount, i| {
        var result: ?*Prepared = null;
        try std.testing.expectEqual(0, sg_raw_colour(&src, amount, 50, 50, &result));
        const data = bare(result.?.colour.storage);
        const spread = data[0][0] - data[1][0];
        if (i <= 4) try std.testing.expect(spread < previous);
        previous = spread;
        if (amount == 0) try std.testing.expectEqualSlices([3]u16, &original, data);
        if (i == 2) first = data[0..first.len].*;
        if (i == 5) try std.testing.expectEqualSlices([3]u16, &first, data);
        var small: ?*Prepared = null;
        try std.testing.expectEqual(0, sg_raw_reduce(result, w / 2, w / 2, &small));
        const expected = (@as(f32, @floatFromInt(data[0][0])) + @as(f32, @floatFromInt(data[1][0]))) / 2;
        sg_raw_release(result);
        defer sg_raw_release(small);
        try std.testing.expectEqual(expected, small.?.colour.averages[0][0]);
        try std.testing.expectEqualSlices([3]u16, &original, &pixels);
    }

    // A one-shot export can drop the old pixels. It must give the same
    // result as a Develop frame that keeps them for a later adjustment.
    var owned = src;
    owned.colour.storage = wrap(try allocator.dupe([3]u16, &original));
    defer pages.discard(allocator, owned.colour.storage);
    const gpu = @import("preview.zig");
    if (comptime @import("builtin").os.tag == .macos) {
        if (gpu.sg_metal_available()) {
            owned.meter = try gpu.meterCamera(&owned.colour.buffer, owned.colour.storage, .{}, w, 65535);
        }
    }
    defer if (owned.colour.buffer) |buffer| buffer.release();
    const before = owned.colour.buffer;
    try std.testing.expectEqual(0, sg_raw_export_colour(&owned, 25, 50, 50));
    if (before != null) try std.testing.expect(owned.colour.buffer != null and owned.colour.buffer != before);
    try std.testing.expectEqualSlices([3]u16, &first, bare(owned.colour.storage));
}

test "a moved clone samples earlier repairs before a later overlapping clone" {
    const w = 400;
    const h = 240;
    const record = @import("spot_record.zig");
    const codes = try std.testing.allocator.alloc([3]u16, w * h);
    defer std.testing.allocator.free(codes);
    for (codes, 0..) |*code, i| {
        const level: u16 = if (i % w < w / 2) 900 else 9000;
        code.* = .{ level / 2, level, level / 2 + 700 };
    }
    const src = Prepared{
        .model = .gr3,
        .camera_profile = measured.eos5d4,
        .colour = .{ .storage = wrap(codes) },
        .width = w,
        .height = h,
        .rotation = .none,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
    };
    const start =
        \\{"version":1,"orientation":1,"original":[400,240],"spots":[
        \\{"id":"a","mode":"clone","target":[0.25,0.25],"source":[0.75,0.25],"size":0.06},
        \\{"id":"b","mode":"clone","target":[
    ;
    const end =
        \\,0.75],"source":[0.25,0.25],"size":0.06},
        \\{"id":"c","mode":"clone","target":[0.26,0.25],"source":[0.10,0.25],"size":0.06}]}
    ;
    const before = start ++ "0.60" ++ end;
    const after = start ++ "0.75" ++ end;
    var old: ?*record.Set = null;
    var new: ?*record.Set = null;
    try std.testing.expectEqual(0, record.sg_spots_read(before, before.len, null, 0, &old));
    defer record.sg_spots_release(old);
    try std.testing.expectEqual(0, record.sg_spots_read(after, after.len, null, 0, &new));
    defer record.sg_spots_release(new);
    var prior: ?*Prepared = null;
    var moved: ?*Prepared = null;
    var replay: ?*Prepared = null;
    try std.testing.expectEqual(0, sg_raw_repair(&src, old.?, null, &prior));
    defer sg_raw_release(prior);
    const change = RepairChange{ .frame = prior.?, .spots = old.? };
    try std.testing.expectEqual(0, sg_raw_repair(&src, new.?, &change, &moved));
    defer sg_raw_release(moved);
    try std.testing.expectEqual(0, sg_raw_repair(&src, new.?, null, &replay));
    defer sg_raw_release(replay);
    const centre = src.sensorIndex(3 * w / 4, 3 * h / 4);
    try std.testing.expectEqual(replay.?.colour.storage[centre][1], moved.?.colour.storage[centre][1]);
    try std.testing.expectEqualSlices(Camera, replay.?.colour.storage, moved.?.colour.storage);
}

test "random repair chains after moves, deletions and reordering match full replay" {
    const r = @import("spot_record.zig");
    const w = 64;
    var gen = std.Random.DefaultPrng.init(3371);
    const rng = gen.random();
    var codes: [w * w][3]u16 = undefined;
    for (&codes) |*pixel| for (pixel) |*v| {
        v.* = rng.intRangeAtMost(u16, 900, 12000);
    };
    const src = Prepared{
        .model = .gr3,
        .camera_profile = measured.eos5d4,
        .colour = .{ .storage = wrap(&codes) },
        .width = w,
        .height = w,
        .rotation = .none,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
    };
    const ids = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" };
    const paths: [ids.len][]const r.Path = @splat(&.{});
    for (0..64) |trial| {
        // Small clusters give partial overlap as well as separate targets.
        var centres: [6]r.Point = undefined;
        for (&centres) |*point| for (point) |*v| {
            v.* = 0.1 + rng.float(f64) * 0.8;
        };
        var pins: [ids.len]r.Spot = undefined;
        for (&pins, ids, 0..) |*pin, id, i| {
            pin.* = .{
                .id = id,
                .mode = if (i % 2 == 0) .clone else .heal,
                .target = centres[rng.uintLessThan(usize, centres.len)],
                .source = centres[rng.uintLessThan(usize, centres.len)],
                .size = 0.04 + rng.float(f64) * 0.055,
                .opacity = 0.5 + rng.float(f32) * 0.5,
            };
            pin.target[0] += rng.float(f64) * 0.04;
        }
        // A cycle of sources and a later target over the first donor.
        pins[0].source = pins[1].target;
        pins[1].source = pins[0].target;
        pins[2].target = pins[0].target;
        const old = r.Set{
            .owner = std.heap.ArenaAllocator.init(allocator),
            .record = .{ .orientation = 1, .spots = &pins },
            .paths = &paths,
            .snapshot = .{},
        };
        var edited = pins;
        var new = old;
        new.record.spots = &edited;
        const index = rng.uintLessThan(usize, pins.len);
        switch (trial % 8) {
            0 => {
                std.mem.copyForwards(r.Spot, edited[index .. pins.len - 1], pins[index + 1 ..]);
                new.record.spots = edited[0 .. pins.len - 1];
                new.paths = paths[0 .. pins.len - 1];
            },
            1 => std.mem.swap(r.Spot, &edited[index], &edited[(index + 1) % pins.len]),
            2 => edited[index].source = centres[0],
            else => edited[index].target = centres[1],
        }
        var prior: ?*Prepared = null;
        var changed: ?*Prepared = null;
        var replay: ?*Prepared = null;
        try std.testing.expectEqual(0, sg_raw_repair(&src, &old, null, &prior));
        defer sg_raw_release(prior);
        const change = RepairChange{ .frame = prior.?, .spots = &old };
        try std.testing.expectEqual(0, sg_raw_repair(&src, &new, &change, &changed));
        defer sg_raw_release(changed);
        try std.testing.expectEqual(0, sg_raw_repair(&src, &new, null, &replay));
        defer sg_raw_release(replay);
        try std.testing.expectEqualSlices(Camera, replay.?.colour.storage, changed.?.colour.storage);
    }
}

test "a repair fixes the same upright spot on every camera rotation, in the original and in its reduction" {
    const w = 400;
    const h = 240;
    const record = @import("spot_record.zig");
    const json =
        \\{"version":1,"orientation":1,"original":[400,240],"spots":[
        \\{"id":"dust","mode":"clone","target":[0.25,0.25],"source":[0.75,0.25],"size":0.06}]}
    ;
    var set: ?*record.Set = null;
    try std.testing.expectEqual(0, record.sg_spots_read(json, json.len, null, 0, &set));
    defer record.sg_spots_release(set);
    const codes = try std.testing.allocator.alloc([3]u16, w * h);
    defer std.testing.allocator.free(codes);
    const saved = try std.testing.allocator.alloc([3]u16, w * h);
    defer std.testing.allocator.free(saved);
    for (std.enums.values(Rotation)) |rotation| {
        const src = Prepared{
            .model = .gr3,
            .camera_profile = measured.eos5d4,
            .colour = .{ .storage = wrap(codes) },
            .width = w,
            .height = h,
            .rotation = rotation,
            .neutral = .{ 0.5, 1, 0.625 },
            .baseline = 0,
        };
        for (0..h) |y| for (0..w) |x| {
            const dx = @max(x, w / 4) - @min(x, w / 4);
            const dy = @max(y, h / 4) - @min(y, h / 4);
            const level: u16 = if (dx * dx + dy * dy < 25) 900 else 9000;
            codes[src.sensorIndex(x, y)] = .{ level / 2, level, level / 2 + 700 };
        };
        @memcpy(saved, codes);
        var fixed: ?*Prepared = null;
        try std.testing.expectEqual(0, sg_raw_repair(&src, set.?, null, &fixed));
        defer sg_raw_release(fixed);
        // The frame it borrows from stays as decoded, for Before and other copies.
        try std.testing.expectEqualSlices([3]u16, saved, codes);
        const dust = src.sensorIndex(w / 4, h / 4);
        const clean = src.sensorIndex(3 * w / 4, h / 4);
        for (bare(fixed.?.colour.storage[dust]), codes[clean]) |a, b| try std.testing.expect(@max(a, b) - @min(a, b) <= 1);
        var touched: usize = 0;
        for (bare(fixed.?.colour.storage), codes, 0..) |a, b, i| if (!std.mem.eql(u16, &a, &b)) {
            const near = for (0..41) |j| {
                const y = h / 4 + j - 20;
                const row = for (0..41) |k| {
                    if (src.sensorIndex(w / 4 + k - 20, y) == i) break true;
                } else false;
                if (row) break true;
            } else false;
            try std.testing.expect(near);
            touched += 1;
        };
        try std.testing.expect(touched >= 60);
        // Fit repairs its own reduced frame. It must match the repaired original.
        var before: ?*Prepared = null;
        var small: ?*Prepared = null;
        var after: ?*Prepared = null;
        try std.testing.expectEqual(0, sg_raw_reduce(&src, w / 4, h / 4, &before));
        defer sg_raw_release(before);
        try std.testing.expectEqual(0, sg_raw_repair(before.?, set.?, null, &small));
        defer sg_raw_release(small);
        try std.testing.expectEqual(0, sg_raw_reduce(fixed.?, w / 4, h / 4, &after));
        defer sg_raw_release(after);
        for (small.?.colour.averages, after.?.colour.averages) |a, b| for (a, b) |u, v| try std.testing.expectApproxEqAbs(v, u, 90);
    }
}

test "repairs, reductions, colour and readings give back all memory in every order" {
    const t = std.testing;
    const record = @import("spot_record.zig");
    const w = 128;
    const h = 96;
    const json =
        \\{"version":1,"orientation":1,"original":[128,96],"spots":[
        \\{"id":"a","mode":"clone","target":[0.3,0.4],"source":[0.7,0.6],"size":0.06}]}
    ;
    const Walk = struct {
        set: *const record.Set,
        mix: *const clean_mix.Mix,

        fn run(self: @This(), frame: *const Prepared, steps: usize) anyerror!void {
            if (steps == 0) return;
            for ([_]enum { repair, reduce, colour, noise, stages, stage, meter }{ .repair, .reduce, .colour, .noise, .stages, .stage, .meter }) |step| {
                errdefer std.debug.print("{t} with {d} steps to go\n", .{ step, steps - 1 });
                const before = pages.used.load(.monotonic);
                var next: ?*Prepared = null;
                var size: [2]usize = undefined;
                const status = switch (step) {
                    .repair => sg_raw_repair(frame, self.set, null, &next),
                    .reduce => sg_raw_reduce(frame, frame.width / 2, frame.height / 2, &next),
                    .colour => sg_raw_colour(frame, 60, 50, 50, &next),
                    .noise => noise: {
                        const status = sg_raw_colour(frame, 60, 50, 50, &next);
                        break :noise if (status == 0) sg_raw_mix(next.?, self.mix) else status;
                    },
                    .stages => sg_raw_reduce_stages(frame, frame.width / 2, frame.height / 2, self.mix, &next),
                    .stage => sg_raw_stage(frame, 30, null, &next),
                    .meter => @import("raw_meter.zig").sg_raw_meter_area(frame, &.{}, &.{ 0.25, 0.25, 0.75, 0.75 }, &next, &size),
                };
                const allowed = switch (step) {
                    .repair, .reduce => true,
                    .colour, .noise, .stages => !frame.reduced and frame.source == null,
                    .stage => frame.stages != null,
                    .meter => frame.reduced,
                };
                try t.expectEqual(@as(c_int, if (allowed) 0 else 2), status);
                const source = if (next) |f| f.source else null;
                if (next) |f| try self.run(f, steps - 1);
                sg_raw_release(next);
                try t.expectEqual(before, pages.used.load(.monotonic));
                // The app lets go of the larger picture first.
                try t.expectEqual(@as(?*const Prepared, if (allowed and (step == .repair or step == .colour or step == .noise or step == .stage)) frame else null), source);
            }
        }
    };
    var set: ?*record.Set = null;
    try t.expectEqual(0, record.sg_spots_read(json, json.len, null, 0, &set));
    defer record.sg_spots_release(set);
    const codes = try t.allocator.alloc([3]u16, w * h);
    defer t.allocator.free(codes);
    for (codes, 0..) |*p, i| p.* = .{ @intCast(9000 + i % 97), @intCast(18000 + i % 89), @intCast(11000 + i % 83) };
    var area = rebuilt.Area{};
    area.cells[0] = 255;
    const site = [_][3]u16{@splat(1)};
    const identity = [9]f64{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    for ([_]Model{ .gr3, .{ .iphone = .{ .model = wb.iphone_models[0], .analog = @splat(1), .first = identity, .second = identity, .sites = &site, .embedded = null } } }) |model| {
        var src = testFrame(model, codes, w);
        src.camera_profile = measured.eos5d4;
        src.neutral = .{ 0.5, 1, 0.625 };
        src.iso = 3200;
        src.noise = .{ .a = @splat(0.001), .b = @splat(1e-6) };
        src.input.built_in = true;
        src.chroma_calibration = try colourCalibration(&src);
        src.colour.area = &area;
        var quiet = src;
        try (Walk{ .set = set.?, .mix = &.{ .clean = &quiet, .amount = 50, .colour = 60, .detail = 50, .smoothness = 50 } }).run(&src, 4);
    }
}

test "film Strength blends from the embedded ProRAW curve on the sensor and on a rotated reduction" {
    const t = std.testing;
    const field = try @import("iphone_profile.zig").testProfile(true);
    defer field.deinit(t.allocator);
    var camera: [64][3]u16 = @splat(@splat(16384));
    const identity = [9]f64{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    var full = Prepared{
        .model = .{ .iphone = .{
            .model = wb.iphone_models[0],
            .analog = @splat(1),
            .first = identity,
            .second = identity,
            .sites = &.{},
            .embedded = field,
        } },
        .width = 8,
        .height = 8,
        .rotation = .right,
        .neutral = @splat(1),
        .baseline = 0,
        .colour = .{ .storage = wrap(&camera) },
    };
    var pixels: [64]Linear = undefined;
    try t.expectEqual(0, sg_raw_profile_linear(&full, 1, &pixels, pixels.len * 3, &.{}));
    try t.expect(pixels[0][1] > 0.04 and pixels[0][1] < 0.08);
    var reduced: ?*Prepared = null;
    try t.expectEqual(0, sg_raw_reduce(&full, 4, 4, &reduced));
    defer sg_raw_release(reduced);
    var small: [16]Linear = undefined;
    try t.expectEqual(0, sg_raw_profile_linear(reduced.?, 1, &small, small.len * 3, &.{}));
    try t.expectEqual(pixels[0], small[0]);

    const fp = @import("film_profile.zig");
    var dev = stages.Settings{};
    try t.expect(fp.sg_film_build("n1", 0, &@splat(0), false, &dev.film));
    defer fp.sg_film_release(dev.film.table.?);
    const options = Settings{ .develop = &dev };
    var rgba: [64]Pixel = undefined;
    const original = pixels[0];
    try t.expectEqual(0, sg_raw_profile_linear(reduced.?, 1, &small, small.len * 3, &options));
    try t.expectEqual(0, sg_raw_profile_linear(&full, 1, &pixels, pixels.len * 3, &options));
    try t.expectEqual(pixels[0], small[0]);
    try t.expect(!std.meta.eql(original, pixels[0]));
    try t.expectEqual(0, sg_raw_profile(&full, 1, &rgba, 8, 8, &options));
    const print = pixels[0];
    // Even if the table stays attached, the low endpoint is Colour.
    var colour: [64]Pixel = undefined;
    try t.expectEqual(0, sg_raw_profile(&full, 1, &colour, 8, 8, &.{ .develop = &.{} }));
    dev.film.strength = 0;
    try t.expectEqual(0, sg_raw_profile(&full, 1, &rgba, 8, 8, &options));
    try t.expectEqualSlices(Pixel, &colour, &rgba);
    dev.film.strength = 0.5;
    try t.expectEqual(0, sg_raw_profile_linear(reduced.?, 1, &small, small.len * 3, &options));
    try t.expectEqual(0, sg_raw_profile(&full, 1, &rgba, 8, 8, &options));
    for (original, print, small[0], rgba[0][0..3]) |base, ink, mid, code| {
        const pow = std.math.pow;
        const expected = pow(f32, (pow(f32, base, 1.0 / 2.2) + pow(f32, ink, 1.0 / 2.2)) / 2, 2.2);
        try t.expectApproxEqAbs(expected, mid, 1e-6);
        try t.expectApproxEqAbs(expected, @as(f32, @floatCast(sdr.tables().decode[code])), 0.0001);
    }
    dev.film.strength = 1;
    try t.expectEqual(0, sg_raw_profile(&full, 1, &rgba, 8, 8, &options));
    full.model.iphone.embedded = null;
    var plain: [64]Pixel = undefined;
    try t.expectEqual(0, sg_raw_profile(&full, 1, &plain, 8, 8, &options));
    try t.expectEqualSlices(Pixel, &plain, &rgba);
}

test "estimated Sony shadows keep red away from orange without changing bright reds or sky" {
    var samples = [_][3]u16{ .{ 1250, 500, 250 }, .{ 10000, 4000, 2000 } };
    var frame = testFrame(.{ .arw = .{ .red = measured.arw_red } }, &samples, samples.len);
    frame.camera_profile = measured.arw;
    frame.neutral = .{ 0.5, 1, 0.625 };
    var base: ProfileTables = undefined;
    var plain = try profileJob(&frame, .{}, &base, &.{}, null);
    frame.estimated_profile = true;
    var lifted: ProfileTables = undefined;
    const estimated = try profileJob(&frame, .{}, &lifted, &.{}, null);
    // Isolate the fade from the original camera’s illuminant weighting.
    plain.red = estimated.red;
    const red = try estimated.linearPixel(0);
    const old = try plain.linearPixel(0);
    try std.testing.expect(red[1] < old[1] and red[2] > old[2]);
    try std.testing.expectEqual(try plain.linearPixel(1), try estimated.linearPixel(1));
    try std.testing.expect(lifted.tone[128] > base.tone[128]);
    try std.testing.expectEqualSlices(f64, base.tone[1024..], lifted.tone[1024..]);
    for (lifted.tone[0..4096], lifted.tone[1..]) |x, y| try std.testing.expect(x < y);

    frame.model.arw.standard_black = false;
    const other = try profileJob(&frame, .{}, &lifted, &.{}, null);
    try std.testing.expectEqual(try plain.linearPixel(0), try other.linearPixel(0));
    try std.testing.expectEqualSlices(f64, &base.tone, &lifted.tone);
}

test "Nikon bright blue keeps its capture correction when Exposure changes" {
    var samples = [_][3]u16{
        .{ 8192, 20480, 28672 },  .{ 2048, 5120, 7168 },
        .{ 13312, 32768, 22528 }, .{ 3328, 8192, 5632 },
    };
    for ([_]Model{ .{ .nef = .{ .ev = 0 } }, .zr }) |model| {
        var frame = testFrame(model, &samples, samples.len);
        frame.camera_profile = measured.cameras.get(model).matrices;
        frame.neutral = .{ 0.5, 1, 0.625 };
        var tables: ProfileTables = undefined;
        const job = try profileJob(&frame, .{}, &tables, &.{}, null);
        const sky = try job.linearPixel(0);
        const dim = try job.linearPixel(1);
        try std.testing.expect(sky[1] > 4 * dim[1] + 0.03);
        // The estimated matrix already places pale blues correctly.
        if (model == .nef) {
            const pale = try job.linearPixel(2);
            const shade = try job.linearPixel(3);
            try std.testing.expectApproxEqAbs(pale[1], 4 * shade[1], 1e-12);
        }
        const lifted = try profileJob(&frame, .{ .exposure_ev = 2 }, &tables, &.{}, null);
        const lowered = try profileJob(&frame, .{ .exposure_ev = -2 }, &tables, &.{}, null);
        for (try lifted.linearPixel(1), dim) |a, b| try std.testing.expectApproxEqAbs(a, 4 * b, 1e-12);
        for (try lowered.linearPixel(0), sky) |a, b| try std.testing.expectApproxEqAbs(a, b / 4, 1e-12);
    }
}

test "Nikon Active D-Lighting preserves sky brightness while recovering river shadows" {
    var data: [32]u8 = @splat(0);
    data[8] = 1;
    var input: zr.Metadata = undefined;
    input.codec = .packed12;
    input.black = 1008;
    var samples = [_][3]u16{ @splat(1024), @splat(32768) };
    var values: [5][2]f64 = undefined;
    for ([_]u16{ 0, 3, 65535, 5, 7 }, &values) |adl, *pair| {
        dng.field(&data, 10, .little, 0x22, 3, 1, adl);
        input.records = try dng.Ifd.init(&data, .little, 8);
        var frame = testFrame(.{ .nef = input.exposure() }, &samples, samples.len);
        frame.camera_profile = measured.cameras.get(.nef).matrices;
        frame.neutral = .{ 0.5, 1, 0.625 };
        var tables: ProfileTables = undefined;
        _ = try profileJob(&frame, .{}, &tables, &.{}, null);
        pair.* = .{ tables.tone[64], tables.tone[2048] };
    }
    for (values[1..3]) |pair| {
        try std.testing.expect(pair[0] > values[0][0]);
        try std.testing.expectEqual(values[0][1], pair[1]);
    }
    try std.testing.expect(values[3][1] > values[0][1]);
    try std.testing.expectEqual(values[3], values[4]);
}

test "Canon Highlight Tone Priority restores one stop before the exposure edit" {
    var samples = [_][3]u16{.{ 3000, 6000, 3750 }};
    for ([_]Model{ .cr2, .{ .cr3 = .{ .headroom_ev = 0 } } }) |model| {
        var frame = testFrame(model, &samples, samples.len);
        frame.neutral = .{ 0.5, 1, 0.625 };
        frame.camera_profile = measured.cameras.get(model).matrices;
        var tables: ProfileTables = undefined;
        const original = try (try profileJob(&frame, .{}, &tables, &.{}, null)).linearPixel(0);
        frame.baseline = 1;
        const lifted = try (try profileJob(&frame, .{}, &tables, &.{}, null)).linearPixel(0);
        for (original, lifted) |a, b| try std.testing.expectApproxEqAbs(2 * a, b, 1e-10);
        const undone = try (try profileJob(&frame, .{ .exposure_ev = -1 }, &tables, &.{}, null)).linearPixel(0);
        try std.testing.expectEqual(original, undone);
    }
}

test "CR3 estimated colour protects saturated colours without shifting skin at capture exposure" {
    var samples = [_][3]u16{
        .{ 7000, 10000, 2000 }, .{ 1000, 2600, 6500 }, .{ 3000, 6000, 3750 },
        .{ 4000, 1500, 850 },   .{ 4500, 5600, 3200 }, .{ 500, 188, 106 },
    };
    var frame = testFrame(.{ .cr3 = .{ .headroom_ev = 0 } }, &samples, samples.len);
    frame.camera_profile = measured.cr3;
    frame.neutral = .{ 0.5, 1, 0.625 };
    var tables: ProfileTables = undefined;
    const plain = try profileJob(&frame, .{}, &tables, &.{}, null);
    frame.estimated_profile = true;
    const job = try profileJob(&frame, .{}, &tables, &.{}, null);
    const yellow = try job.linearPixel(0);
    const violet = try job.linearPixel(1);
    try std.testing.expect(yellow[2] > (try plain.linearPixel(0))[2]);
    try std.testing.expect(violet[0] > (try plain.linearPixel(1))[0]);
    try std.testing.expect(violet[2] > violet[0] and violet[0] > violet[1]);
    try std.testing.expectEqual(try plain.linearPixel(2), try job.linearPixel(2));
    const red = try job.linearPixel(3);
    const pink = try plain.linearPixel(3);
    try std.testing.expect(red[1] > pink[1] and red[2] < pink[2]);
    try std.testing.expectEqual(try plain.linearPixel(4), try job.linearPixel(4));
    try std.testing.expectEqual(try plain.linearPixel(5), try job.linearPixel(5));
    var darker = job;
    darker.ramp *= 0.5;
    for (0..samples.len) |i| {
        for (try job.linearPixel(i), try darker.linearPixel(i)) |a, b| try std.testing.expectApproxEqAbs(a, 2 * b, 1e-10);
    }
}

test "an ORF keeps its own matrix at 1.15 times the strength and grey stays grey" {
    const t = std.testing;
    var data: [16 * 16 * 2]u8 = @splat(8);
    var camera = @import("orf.zig").Input{
        .width = 16,
        .height = 16,
        .crop = .{ 0, 0, 16, 16 },
        .rotation = .none,
        .cfa = .{ 0, 1, 1, 2 },
        .black = @splat(0),
        .white = 4095,
        .neutral = .{ 0.5, 1, 0.625 },
        .forward = measured.arw.forward2,
        .iso = 0,
        .stream = &data,
        .layout = .words,
        .order = .little,
    };
    var frame: Prepared = undefined;
    try t.expectEqual(0, prepareBayer(&camera, &frame, .{ .built_in = true }, null));
    defer allocator.free(frame.colour.storage);
    const shot = try cameraTransform(&frame, .{});
    const grey = try @import("dcp_matrix.zig").applyForward(shot.forward, shot.neutral, .{ 0.25, 0.5, 0.3125 });
    for (grey) |v| try t.expectApproxEqAbs(0.5, v, 1e-4);
    // X of the red column less its grey share, before and after.
    const file = measured.arw.forward2.?;
    const own = frame.camera_profile.?.forward1.?;
    const white = file[0] + file[1] + file[2];
    try t.expectApproxEqAbs(1.15 * (file[0] - white * file[3]), own[0] - white * own[3], 1e-9);
    camera.forward = null;
    var plain: Prepared = undefined;
    try t.expectEqual(0, prepareBayer(&camera, &plain, .{ .built_in = true }, null));
    defer allocator.free(plain.colour.storage);
    try t.expect(plain.camera_profile == null);
}

test "RAW damage warns only for a gap within one row and keeps the photo" {
    const width = 512;
    for ([_]u16{ 256, 0 }, [_]usize{ 64, 256 }) |black, gap| {
        var data: [width * 16 * 2]u8 = @splat(0);
        const camera = @import("orf.zig").Input{
            .width = width,
            .height = 16,
            .crop = .{ 0, 0, width, 16 },
            .rotation = .none,
            .cfa = .{ 0, 1, 1, 2 },
            .black = @splat(black),
            .white = 4095,
            .neutral = @splat(1),
            .iso = 0,
            .stream = &data,
            .layout = .words,
            .order = .little,
        };
        for (0..data.len / 2) |i| data[2 * i + 1] = 8; // 128, exactly half the positive pedestal.
        // One short on each side of the row boundary.
        @memset(data[2 * (width - gap + 1) .. 2 * (width + gap - 1)], 0);
        for ([_]bool{ false, true }) |warn| {
            if (warn) data[2 * (width - gap) + 1] = 0;
            var frame: Prepared = undefined;
            try std.testing.expectEqual(0, prepareBayer(&camera, &frame, .{ .built_in = true }, null));
            defer allocator.free(frame.colour.storage);
            try std.testing.expectEqual(warn, frame.partial_damage);
        }
    }
}
