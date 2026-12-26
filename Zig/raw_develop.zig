//! Cache unbalanced linear camera codes for the supported interpolations
//! and photo metadata. External profiles are borrowed per call.
const std = @import("std");
const sdr = @import("sdr_profile.zig");
const dng = @import("dng_warp.zig");
const gr3 = @import("gr3_dng.zig");
const profile = @import("profile_render.zig");
const Transform = @import("profile_probe.zig").Transform;
const measured = @import("camera_profiles.zig");
const wb = @import("dcp_neutral.zig");
const Camera = [3]u16;
const Pixel = [4]u16;
const allocator = std.heap.page_allocator;

const bayer = @import("bayer.zig");
const preview = @import("raw_preview.zig");
const Shoulder = @import("profile_headroom.zig").PatchShoulder;
const Plane = struct {
    storage: []Camera = &.{},
    floor: f64 = 0,
};

const Prepared = struct {
    model: union(enum) {
        q3,
        gr3,
        eos5d4,
        iphone: @import("raw_iphone.zig").Calibration,
        a7iv: enum { compressed, lossless },
    },
    color: Plane = .{},
    mono: Plane = .{},
    standard: Plane = .{},
    width: usize,
    height: usize,
    // An invalid embedded matrix leaves external profiles available.
    camera_profile: ?Transform = null,
    neutral: [3]f64,
    baseline: f64,
    iso: u16 = 0,
    black: u16 = 0,
    white: u16 = 0,
    reverse: bool = false,
    reduced: bool = false,

    // A landscape GR III crop occupies the prefix of the active allocation.
    fn pixels(self: *const Prepared, plane: Plane) []Camera {
        return plane.storage[0 .. self.width * self.height];
    }
};

// Keep only numbers. The caller may release the DNG immediately after prepare.
fn asShot(p: @import("dcp.zig").Profile, neutral: [3]f64) !Transform {
    const adapted = try wb.adaptedForward(p, neutral);
    return .{
        .kelvin = adapted.kelvin,
        .forward = adapted.forward,
        .share = try wb.weight(p, adapted.kelvin),
        .neutral = try @import("dcp_matrix.zig").cameraWhite(neutral),
        .map1 = null,
        .map2 = null,
        .look = null,
    };
}

fn phoneTransform(input: *const @import("iphone_dng.zig").Input) !Transform {
    // AnalogBalance already balanced the stored image. Infer the illuminant
    // from its reciprocal, then avoid a second division in applyForward.
    var white: [3]f64 = undefined;
    for (&white, input.analog) |*v, gain| v.* = 1 / gain;
    var result = try asShot(.{
        .matrix1 = input.first,
        .matrix2 = input.second,
        .illuminant1 = 17,
        .illuminant2 = 21,
    }, white);
    result.neutral = @splat(1);
    return result;
}

fn decode(data: []const u8, frame: *Prepared) c_int {
    if (gr3.parse(data)) |input| {
        const w, const h = gr3.dimensions(input.orientation);
        const ricoh = @import("gr3_frame.zig");
        frame.* = .{
            .model = .gr3,
            .camera_profile = if (gr3.cameraProfile(data)) |p| asShot(p, input.neutral) catch null else |_| null,
            .width = w,
            .height = h,
            .neutral = input.neutral,
            .baseline = input.baseline,
            .reverse = input.orientation == 6,
            .iso = gr3.importIso(data) catch 0,
            .black = input.black,
            .white = input.white,
        };
        frame.color.storage = ricoh.cameraFrame(allocator, input, .profile) catch return 5;
        frame.mono.storage = ricoh.cameraFrame(allocator, input, .edge_green) catch return 5;
    } else |_| if (@import("iphone_dng.zig").parse(data)) |input| {
        const phone = @import("iphone_frame.zig");
        const camera = phone.cameraFrame(allocator, &input) catch return 5;
        frame.* = .{
            .model = .{ .iphone = @import("raw_iphone.zig").Calibration.init(data, &input, camera) catch {
                allocator.free(camera);
                return 5;
            } },
            .width = phone.width,
            .height = phone.height,
            .camera_profile = phoneTransform(&input) catch null,
            .neutral = @splat(1),
            .baseline = input.baseline,
            .color = .{ .storage = camera },
        };
    } else |_| if (@import("cr2_ifd.zig").parse(data)) |input| {
        const canon = @import("canon_frame.zig");
        const w, const h = canon.dimensions(input.orientation);
        frame.* = .{
            .model = .eos5d4,
            .width = w,
            .height = h,
            .neutral = input.neutral,
            .baseline = 0,
            .camera_profile = asShot(measured.eos5d4, input.neutral) catch null,
        };
        frame.color.storage = canon.cameraFrame(allocator, input, false, false, null) catch return 5;
    } else |_| if (@import("arw2_input.zig").parse(data)) |input| {
        if (!input.supportsProfile()) return 1;
        const sony = @import("sony_frame.zig");
        frame.* = .{
            .model = .{ .a7iv = if (input.layout == .lossless) .lossless else .compressed },
            .width = sony.width,
            .height = sony.height,
            .neutral = input.neutral,
            .baseline = 0,
            .camera_profile = asShot(measured.a7iv, input.neutral) catch null,
        };
        frame.color.storage = sony.corrected(allocator, &input, .directional, null, null) catch |err|
            return if (err == error.OutOfMemory) 5 else 1;
    } else |_| {
        var geometry: [17]f64 = undefined;
        if (!dng.sg_q3_geometry(data.ptr, data.len, &geometry)) return 1;
        const w: usize = @intFromFloat(geometry[0]);
        const h: usize = @intFromFloat(geometry[1]);
        const cal = dng.q3Calibration(data) catch return 3;
        const iso = dng.q3ImportIso(data) catch 0;
        frame.* = .{
            .model = .q3,
            .width = w,
            .height = h,
            .camera_profile = asShot(cal.profile, cal.neutral) catch null,
            .neutral = cal.neutral,
            .baseline = 0,
            .iso = iso,
        };
        const color = sdr.q3Noise(.prophoto, true, iso, true);
        frame.color.storage = sdr.corrected(allocator, data, geometry, cal.neutral, w, h, true, color) catch return 5;
        // Monochrome uses local green directions. At higher sensitivities
        // Standard also omits the ISO-dependent interpolation.
        if (color.low_iso_colour or bayer.isoStrength(iso) > 0)
            frame.mono.storage = sdr.corrected(allocator, data, geometry, cal.neutral, w, h, true, sdr.q3Noise(.monochrome, true, iso, true)) catch return 5;
        if (bayer.isoStrength(iso) > 0)
            frame.standard.storage = sdr.corrected(allocator, data, geometry, cal.neutral, w, h, true, sdr.q3Noise(.prophoto, false, iso, true)) catch return 5;
    }
    return 0;
}

pub export fn sg_raw_prepare(bytes: [*]const u8, len: usize, out: *?*Prepared, w: *usize, h: *usize) c_int {
    const frame = allocator.create(Prepared) catch return 5;
    frame.model = .q3;
    frame.color = .{};
    frame.mono = .{};
    frame.standard = .{};
    const status = decode(bytes[0..len], frame);
    if (status != 0) {
        sg_raw_release(frame);
        return status;
    }
    for ([_]*Plane{ &frame.color, &frame.mono, &frame.standard }) |plane| {
        if (frame.model == .iphone or plane.storage.len == 0) continue;
        plane.floor = sdr.estimateBlack(allocator, frame.pixels(plane.*), frame.width, frame.neutral) catch {
            sg_raw_release(frame);
            return 6;
        };
    }
    w.* = frame.width;
    h.* = frame.height;
    out.* = frame;
    return 0;
}

pub export fn sg_raw_release(frame: ?*Prepared) void {
    const f = frame orelse return;
    if (f.model == .iphone) f.model.iphone.deinit();
    for ([_]Plane{ f.color, f.mono, f.standard }) |p| allocator.free(p.storage);
    allocator.destroy(f);
}

// Measure footprint overlap in integer units. Each source pixel spans
// dst.width by dst.height units, each output spans src.width by src.height.
const Reduction = struct {
    src: *const Prepared,
    dst: *Prepared,
    decode_table: ?*const [65536]f64 = null,

    fn run(self: *const Reduction, index: usize, ok: *bool) void {
        const src = self.src;
        const dst = self.dst;
        const area = src.width * src.height;
        var y = index;
        while (y < dst.height) : (y += sdr.workers) {
            const top = y * src.height;
            const bottom = top + src.height;
            for (0..dst.width) |x| {
                const left = x * src.width;
                const right = left + src.width;
                var linear: [3]f64 = @splat(0);
                var sum = [3]u64{ 0, 0, 0 };
                for (top / dst.height..(bottom - 1) / dst.height + 1) |sy| {
                    const dy = @min(bottom, (sy + 1) * dst.height) - @max(top, sy * dst.height);
                    for (left / dst.width..(right - 1) / dst.width + 1) |sx| {
                        const dx = @min(right, (sx + 1) * dst.width) - @max(left, sx * dst.width);
                        const pos = sy * src.width + sx;
                        const pixel = src.color.storage[pos];
                        if (self.decode_table) |table| {
                            const base = src.model.iphone.embedded[pos];
                            inline for (0..3) |c| linear[c] += table[base[c]] * @as(f64, @floatFromInt(dx * dy));
                        }
                        inline for (0..3) |c| sum[c] += pixel[c] * dx * dy;
                    }
                }
                if (self.decode_table != null) {
                    const base = &dst.model.iphone.embedded[y * dst.width + x];
                    inline for (0..3) |c| base[c] = @import("import_scene.zig").proPhoto(linear[c] / @as(f64, @floatFromInt(area)));
                    base[3] = 65535;
                }
                const out = &dst.color.storage[y * dst.width + x];
                inline for (0..3) |c| out[c] = @intCast((sum[c] + area / 2) / area);
            }
        }
        ok.* = true;
    }
};

pub export fn sg_raw_reduce(src: *const Prepared, w: usize, h: usize, out: *?*Prepared) c_int {
    if (w == 0 or h == 0 or w >= src.width or h >= src.height) return 2;
    const dst = allocator.create(Prepared) catch return 5;
    dst.* = src.*;
    dst.width = w;
    dst.height = h;
    dst.reduced = true;
    // Adobe treatments share one area-averaged plane.
    dst.mono = .{};
    dst.standard = .{};
    dst.color.storage = allocator.alloc(Camera, w * h) catch {
        allocator.destroy(dst);
        return 5;
    };
    if (src.model == .iphone) dst.model.iphone = src.model.iphone.reduced(w * h) catch {
        allocator.free(dst.color.storage);
        allocator.destroy(dst);
        return 5;
    };
    var reduction = Reduction{ .src = src, .dst = dst };
    if (src.model == .iphone and src.model.iphone.embedded.len != 0) {
        const table = allocator.create([65536]f64) catch {
            sg_raw_release(dst);
            return 5;
        };
        sdr.decodeTable(table);
        reduction.decode_table = table;
    }
    defer if (reduction.decode_table) |table| allocator.destroy(table);
    sdr.parallel(&reduction, Reduction.run) catch {
        sg_raw_release(dst);
        return 5;
    };
    out.* = dst;
    return 0;
}

const Profile = enum(c_int) { neutral, colour, monochrome };

fn tone(choice: Profile, samples: *profile.Response) void {
    // A steeper power deepens shadows. Compress the upper range and
    // normalise at white. Only the profile changes these two parameters.
    const power: f64 = if (choice == .monochrome) 1.815 else 1.75;
    const knee: f64 = if (choice == .monochrome) 0.0646 else 0.074;
    for (samples, 0..) |*value, i| {
        const x = @as(f64, @floatFromInt(i)) / (samples.len - 1);
        if (choice == .neutral) {
            value.* = x;
            continue;
        }
        const y = std.math.pow(f64, x, power);
        value.* = (1 + knee) * y / (knee + y);
    }
}

pub export fn sg_raw_profile(frame: *const Prepared, selection: c_int, rgba: [*]Pixel, w: usize, h: usize) c_int {
    if (w != frame.width or h != frame.height) return 2;
    const choice = std.enums.fromInt(Profile, selection) orelse return 8;
    var response: profile.Response = undefined;
    tone(choice, &response);
    const job = sdr.Render{
        .camera = frame.pixels(frame.color),
        .rgba = rgba[0 .. w * h],
        .width = w,
        .sensor = .{ .matrix_only = if (choice == .colour and (frame.model == .q3 or frame.model == .eos5d4)) .compress else .direct },
        .transform = frame.camera_profile orelse return 4,
        .ramp = @exp2(frame.baseline),
        .treatment = if (choice == .monochrome) .monochrome else .prophoto,
        .response = &response,
    };
    const status = finish(frame, &job);
    if (status != 0) return status;
    if (frame.reverse) std.mem.reverse(Pixel, job.rgba);
    return 0;
}

fn finish(frame: *const Prepared, job: *const sdr.Render) c_int {
    if (!frame.reduced) return sdr.finishProfile(job.*);
    preview.render(job) catch return 7;
    return 0;
}

const Settings = extern struct {
    exposure_ev: f64 = 0,
    temperature: f64 = 0,
    tint: f64 = 0,
    monochrome: bool = false,
};

// Both calibrations see the actual slider exposure. Only the projection
// and local contrast recipe differ between the two measured endpoints.
fn render(frame: *const Prepared, settings: sdr.Render, plus: bool) c_int {
    var job = settings;
    const mono = job.treatment == .monochrome;
    if (frame.model == .iphone and !mono) {
        if (job.look) |*look| look.mode = if (plus) .iphone_plus_one else .iphone;
    }
    if (frame.model == .gr3) {
        if (!plus) job.sensor = .{ .gr3 = .standard };
        if (mono) {
            job.gr3_mono_pass = frame.iso == 100;
            job.gr3_hue = @import("gr3_mono.zig").projection(frame.iso, frame.black, frame.white, plus);
            if (!plus and frame.iso == 200 and job.ramp > 1 and frame.black == 64 and frame.white == 16312)
                job.gr3_whites = sdr.gr3Shoulder(job.transform.neutral, job.ramp, .prophoto, 0, false) catch return 4;
        }
    }
    const status = finish(frame, &job);
    if (frame.reduced or !mono or status != 0) return status;
    if (frame.model == .a7iv)
        return sdr.finishSonyMono(job.rgba, job.width, frame.model.a7iv == .lossless, plus);
    if (frame.model == .iphone) {
        @import("mono_projection.zig").finish(allocator, job.rgba, job.width, .iphone) catch return 7;
        return 0;
    }
    if (frame.model == .gr3) return sdr.finishGr3Mono(job.rgba, job.width, frame.iso, plus);
    if (frame.iso >= 100 and frame.iso <= 500)
        @import("mono_contrast.zig").finish(allocator, job.rgba, job.width, if (plus) .q3_plus else .q3) catch return 7;
    return 0;
}

pub export fn sg_raw_look(frame: *const Prepared, dcp: ?[*]const u8, dcp_len: usize, rgba: [*]Pixel, w: usize, h: usize, table: ?[*]const u8, table_len: usize, points: ?[*]const u8, points_len: usize, options: *const Settings) c_int {
    if (w != frame.width or h != frame.height) return 2;
    const edits = options.*;
    if (!(@abs(edits.exposure_ev) <= 5) or (edits.temperature == 0 and edits.tint != 0)) return 8;
    const phone = frame.model == .iphone;
    if (phone and dcp == null and dcp_len == 0) {
        if (edits.monochrome or table_len != 0 or points_len != 0) return 8;
        return frame.model.iphone.import(rgba[0 .. w * h], edits);
    }
    const p = @import("dcp.zig").parse((dcp orelse return 4)[0..dcp_len]) catch return 4;
    const q3 = frame.model == .q3;
    if (p.curve != null or p.disable_black) return 4;
    switch (frame.model) {
        .eos5d4 => return 4,
        .a7iv => if (table_len != 0 and !sdr.supportsLook(p.name)) return 8,
        .q3 => if (!std.mem.eql(u8, p.name, "Adobe Standard v2")) return 4,
        .gr3, .iphone => if (!std.mem.eql(u8, p.name, "Adobe Standard")) return 4,
    }
    const baseline = switch (frame.model) {
        .a7iv => sdr.sony_baseline,
        .iphone => if (edits.monochrome) frame.baseline else wb.iphoneBaseline(frame.baseline),
        else => frame.baseline,
    };
    const base = baseline + p.exposure_offset;
    if (!std.math.isFinite(base) or @abs(base) > 32 or ((q3 or frame.model == .a7iv) and base < 0)) return 4;
    const transform = if (phone) frame.model.iphone.transform(p, edits) catch return 4 else blk: {
        const white = if (edits.temperature == 0) frame.neutral else @import("dcp_neutral.zig").custom(p, edits.temperature, edits.tint) catch return 8;
        const model: []const u8 = switch (frame.model) {
            .q3 => "LEICA Q3",
            .gr3 => "RICOH GR III",
            .a7iv => "Sony ILCE-7M4",
            .iphone, .eos5d4 => unreachable,
        };
        break :blk Transform.init(p, model, edits.temperature, white) catch return 4;
    };
    const look = sdr.readLook(table, table_len, points, points_len, edits.monochrome) catch return 8;
    defer if (look) |l| l.deinit();
    const requested = if (edits.monochrome) frame.mono else if (look == null) frame.standard else frame.color;
    const plane = if (requested.storage.len == 0) frame.color else requested;
    var response: profile.Response = undefined;
    profile.sg_fitted_response(&response);
    const ramp = switch (frame.model) {
        .iphone => @exp2(baseline + edits.exposure_ev + p.exposure_offset),
        .a7iv => @exp2(base) * @exp2(edits.exposure_ev),
        else => @exp2(base + edits.exposure_ev),
    };
    var storage: @import("dcp_map.zig").PhoneLook = undefined;
    const floor = if (phone) sdr.siteBlack(allocator, frame.model.iphone.sites, transform.neutral) catch return 6 else plane.floor;
    const n = transform.neutral;
    const minimum = @min(n[0], n[1], n[2]);
    const patch = Shoulder.atPeak(ramp / minimum);
    const job = sdr.Render{
        .hue_projection = edits.monochrome and (phone or (frame.model == .a7iv and frame.model.a7iv == .lossless)),
        .sensor = switch (frame.model) {
            .iphone => .{ .iphone = if (edits.monochrome) null else profile.Phone.init(transform, ramp, transform.look, look, &storage) },
            .eos5d4 => unreachable,
            .q3 => .{ .q3 = patch },
            .gr3 => .{ .gr3_shoulder = patch },
            // Match sonyExposure: the shoulder stays at base gain as the slider moves.
            .a7iv => .{ .a7iv = Shoulder.atPeak(@exp2(base) / minimum) },
        },
        .treatment = if (edits.monochrome) .monochrome else .prophoto,
        .mono_noise = if (q3) bayer.isoStrength(frame.iso) else 0,
        .camera = frame.pixels(plane),
        .rgba = rgba[0 .. w * h],
        .width = w,
        .transform = transform,
        .ramp = ramp,
        .black = @min(1.0 / 256.0, ramp * floor),
        .look = look,
        .response = &response,
    };
    // Preserve the reset projection below zero. Interpolate continuously
    // towards the +1 calibration only where the two paths differ.
    const changes = switch (frame.model) {
        .eos5d4 => unreachable,
        .iphone => look != null and !edits.monochrome,
        .q3 => edits.monochrome and !frame.reduced and frame.iso >= 100 and frame.iso <= 500,
        .gr3 => edits.monochrome or @exp2(base) / minimum < 1.5,
        .a7iv => |layout| edits.monochrome and !frame.reduced and layout == .compressed,
    };
    const t = if (changes) std.math.clamp(edits.exposure_ev, 0, 1) else 1;
    const status = render(frame, job, t == 1);
    if (status != 0) return status;
    if (t > 0 and t < 1) {
        const end = allocator.alloc(Pixel, w * h) catch return 5;
        defer allocator.free(end);
        var alternate = job;
        alternate.rgba = end;
        const result = render(frame, alternate, true);
        if (result != 0) return result;
        const weight: u32 = @intFromFloat(@round(t * 65535));
        for (job.rgba, end) |*dst, other| {
            inline for (0..3) |i| dst[i] = @intCast((dst[i] * (65535 - weight) + other[i] * weight + 32767) / 65535);
        }
    }
    if (frame.reverse) std.mem.reverse(Pixel, job.rgba);
    return 0;
}

test "RAW prepare rejects incomplete input without publishing a partial frame" {
    var frame: ?*Prepared = null;
    var w: usize = 1;
    var h: usize = 2;
    try std.testing.expectEqual(1, sg_raw_prepare("", 0, &frame, &w, &h));
    const data = gr3.fixture();
    try std.testing.expectEqual(5, sg_raw_prepare(&data, data.len, &frame, &w, &h));
    try std.testing.expect(frame == null and w == 1 and h == 2);
    sg_raw_release(frame);
}

test "RAW prepare decodes a constant GR III strip and keeps the active crop after input release" {
    // Category zero takes a single zero bit. All predictions remain 8192.
    const payload = 72 + gr3.sensor_width * gr3.sensor_height / 8 + 2;
    var frame: ?*Prepared = null;
    defer sg_raw_release(frame);
    var w: usize = 0;
    var h: usize = 0;
    {
        const data = try std.testing.allocator.alloc(u8, 656 + payload);
        defer std.testing.allocator.free(data);
        data[0..660].* = gr3.fixture();
        dng.field(data, 286, .little, 279, 4, 1, payload);
        const jpeg = data[656..];
        @memset(jpeg, 0);
        _ = try std.fmt.hexToBytes(jpeg, "ffd8ffc3000e0e0fe00bf002001100011100ffc4002200");
        jpeg[23] = 1;
        jpeg[27] = 14;
        for (jpeg[39..54], 0..) |*code, i| code.* = @intCast(i);
        _ = try std.fmt.hexToBytes(jpeg[54..], "ffe000040000ffda000a0200000100010000");
        @memcpy(jpeg[payload - 2 ..], "\xff\xd9");
        try std.testing.expectEqual(0, sg_raw_prepare(data.ptr, data.len, &frame, &w, &h));
    }
    const f = frame.?;
    try std.testing.expect(w == gr3.width and h == gr3.height and f.pixels(f.color).len == w * h);
    try std.testing.expect(f.model == .gr3 and !f.reverse and !f.reduced);
    try std.testing.expectEqual(@as(f64, 0), f.color.floor);
    const code = @as(u16, @intFromFloat(@as(f32, 8192 - 64) * (65535.0 / (16314.0 - 64.0))));
    try std.testing.expectEqual(code, f.pixels(f.color)[0][0]);
    try std.testing.expectEqual(code, f.pixels(f.color)[w * h - 1][2]);
}

test "RAW reduction shares fractional footprints and preserves full-size calibration" {
    const row = [_]Camera{ @splat(0), @splat(12), @splat(60) };
    var pixels = row ++ row;
    const src = Prepared{
        .model = .q3,
        .color = .{ .storage = &pixels, .floor = 0.001 },
        .width = 3,
        .height = 2,
        .neutral = .{ 0.5, 1, 0.75 },

        .baseline = 0,
    };
    var out: ?*Prepared = null;
    defer sg_raw_release(out);
    try std.testing.expectEqual(2, sg_raw_reduce(&src, 0, 1, &out));
    try std.testing.expectEqual(2, sg_raw_reduce(&src, 4, 1, &out));
    try std.testing.expectEqual(0, sg_raw_reduce(&src, 2, 1, &out));
    @memset(&pixels, @splat(0));
    try std.testing.expectEqualSlices(Camera, &.{ @splat(4), @splat(44) }, out.?.pixels(out.?.color));
    try std.testing.expectEqual(src.color.floor, out.?.color.floor);
    try std.testing.expectEqual(src.neutral, out.?.neutral);
    try std.testing.expect(out.?.reduced);
}

fn testProfile(model: []const u8, name: []const u8) [192]u8 {
    var bytes: [192]u8 = @splat(0);
    @memcpy(bytes[0..10], "IIRC\x08\x00\x00\x00\x05\x00");
    dng.field(&bytes, 10, .little, 50708, 2, @intCast(model.len + 1), 80);
    dng.field(&bytes, 22, .little, 50721, 10, 9, 112);
    dng.field(&bytes, 34, .little, 50936, 2, @intCast(name.len + 1), 94);
    dng.field(&bytes, 46, .little, 50964, 10, 9, 112);
    dng.field(&bytes, 58, .little, 51109, 10, 1, 184);
    @memcpy(bytes[80..][0..model.len], model);
    @memcpy(bytes[94..][0..name.len], name);
    for (0..10) |i| {
        bytes[112 + 8 * i] = @intFromBool(i % 4 == 0 or i == 9);
        bytes[116 + 8 * i] = 1;
    }
    return bytes;
}

test "RAW Look validates the profile and EV, preserves camera samples and reverses a GR III portrait" {
    const original = [_]Camera{ @splat(0), @splat(preview.knot(48)), @splat(preview.knot(80)), @splat(65535) };
    var pixels = original;
    var frame = Prepared{
        .model = .gr3,
        .color = .{ .storage = &pixels },
        .width = 2,
        .height = 2,
        .neutral = @splat(1),
        .baseline = 0,
        .reverse = true,
    };
    const gr = testProfile("RICOH GR III", "Adobe Standard");
    const q = testProfile("LEICA Q3", "Adobe Standard v2");
    var table: [24 + 36 * 16 * 16 * 12]u8 = undefined;
    @import("enhanced_profile.zig").fixture(&table);
    const points = std.mem.asBytes(&[_]f32{ 0, 0, 1, 1 });
    var out: [4]Pixel = @splat(@splat(1));
    try std.testing.expectEqual(2, sg_raw_look(&frame, &gr, gr.len, &out, 1, 4, &table, table.len, points, points.len, &.{}));
    try std.testing.expectEqual(8, sg_raw_look(&frame, &gr, gr.len, &out, 2, 2, &table, table.len, points, points.len, &.{ .exposure_ev = 5.01 }));
    try std.testing.expectEqual(4, sg_raw_look(&frame, &q, q.len, &out, 2, 2, &table, table.len, points, points.len, &.{}));
    try std.testing.expectEqual(8, sg_raw_look(&frame, &gr, gr.len, &out, 2, 2, "", 0, points, points.len, &.{}));
    try std.testing.expectEqual(@as(Pixel, @splat(1)), out[0]);
    try std.testing.expectEqual(0, sg_raw_look(&frame, &gr, gr.len, &out, 2, 2, &table, table.len, points, points.len, &.{}));
    try std.testing.expect(out[0][0] > out[1][0] and out[1][0] > out[2][0] and out[2][0] > out[3][0]);
    for (out) |pixel| try std.testing.expectEqual(65535, pixel[3]);
    frame.model = .q3;
    frame.reverse = false;
    frame.reduced = true;
    var reduced: [4]Pixel = undefined;
    try std.testing.expectEqual(0, sg_raw_look(&frame, &q, q.len, &reduced, 2, 2, &table, table.len, points, points.len, &.{}));
    std.mem.reverse(Pixel, &out);
    try std.testing.expectEqual(out, reduced);
    try std.testing.expectEqual(original, pixels);
}

test "RAW exposure spans five stops each way with continuous reset and optional Look" {
    var pixels: [4]Camera = @splat(@splat(1800));
    var frame = Prepared{
        .model = .gr3,
        .color = .{ .storage = &pixels },
        .width = 2,
        .height = 2,
        .neutral = @splat(1),
        .baseline = -1,
    };
    const p = testProfile("RICOH GR III", "Adobe Standard");
    var out: [4]Pixel = undefined;
    for ([_]bool{ false, true }) |reduced| {
        frame.reduced = reduced;
        var prior: u16 = 0;
        for ([_]f64{ -5, -4, -3, -2, -1, -0.01, 0, 0.01, 0.5, 1, 2, 3, 4, 5 }) |ev| {
            try std.testing.expectEqual(0, sg_raw_look(&frame, &p, p.len, &out, 2, 2, null, 0, null, 0, &.{ .exposure_ev = ev }));
            try std.testing.expect(out[0][0] > prior);
            if (ev == 0 or ev == 0.01) try std.testing.expect(out[0][0] - prior < 100);
            prior = out[0][0];
        }
    }
    const original = out;
    for ([_]Settings{ .{ .temperature = 0, .tint = 10 }, .{ .temperature = 5000, .tint = 151 }, .{ .exposure_ev = std.math.nan(f64) }, .{ .exposure_ev = -5.1 }, .{ .monochrome = true } }) |bad| {
        try std.testing.expectEqual(8, sg_raw_look(&frame, &p, p.len, &out, 2, 2, null, 0, null, 0, &bad));
    }
    try std.testing.expectEqual(original, out);
}

test "RAW custom white changes colour without affecting As Shot and Monochrome stays grey" {
    var pixels: [4]Camera = @splat(.{ 9000, 12000, 7000 });
    var frame = Prepared{
        .model = .q3,
        .color = .{ .storage = &pixels },
        .width = 2,
        .height = 2,
        .neutral = @splat(1),
        .baseline = 0,
    };
    const p = testProfile("LEICA Q3", "Adobe Standard v2");
    var table: [24 + 36 * 16 * 16 * 12]u8 = undefined;
    @import("enhanced_profile.zig").fixture(&table);
    const points = std.mem.asBytes(&[_]f32{ 0, 0, 1, 1 });
    var out: [4]Pixel = undefined;
    for ([_]bool{ false, true }) |reduced| {
        frame.reduced = reduced;
        try std.testing.expectEqual(0, sg_raw_look(&frame, &p, p.len, &out, 2, 2, &table, table.len, points, points.len, &.{}));
        const original = out;
        try std.testing.expectEqual(0, sg_raw_look(&frame, &p, p.len, &out, 2, 2, &table, table.len, points, points.len, &.{ .temperature = 4500, .tint = 10 }));
        try std.testing.expect(!std.mem.eql(u16, &out[0], &original[0]));
        try std.testing.expectEqual(0, sg_raw_look(&frame, &p, p.len, &out, 2, 2, &table, table.len, points, points.len, &.{ .monochrome = true }));
        for (out) |px| try std.testing.expect(px[0] == px[1] and px[1] == px[2] and px[3] == 65535);
        try std.testing.expectEqual(0, sg_raw_look(&frame, &p, p.len, &out, 2, 2, &table, table.len, points, points.len, &.{}));
        try std.testing.expectEqual(original, out);
    }
}

test "RAW ProRAW reduction owns both bases and the DCP black sample grid" {
    var camera = [_]Camera{ @splat(0), @splat(100), @splat(0), @splat(100) };
    var base = [_]Pixel{ @splat(0), @splat(65535), @splat(0), @splat(65535) };
    var sites = [_]Camera{ @splat(123), @splat(456) };
    const full = Prepared{
        .model = .{ .iphone = .{
            .model = @import("dcp_neutral.zig").iphone_models[0],
            .analog = @splat(1),
            .first = @splat(0),
            .second = @splat(0),
            .sites = &sites,
            .embedded = &base,
        } },
        .width = 2,
        .height = 2,
        .neutral = @splat(1),
        .baseline = 1,
        .color = .{ .storage = &camera },
    };
    var reduced: ?*Prepared = null;
    try std.testing.expectEqual(0, sg_raw_reduce(&full, 1, 1, &reduced));
    defer sg_raw_release(reduced);
    @memset(&base, @splat(0));
    @memset(&camera, @splat(0));
    @memset(&sites, @splat(0));
    const f = reduced.?;
    try std.testing.expectEqual(@as(Camera, @splat(50)), f.color.storage[0]);
    try std.testing.expectEqual(@as(Camera, @splat(123)), f.model.iphone.sites[0]);
    var out: [1]Pixel = undefined;
    var last: u16 = 0;
    for ([_]f64{ -5, -0.01, 0, 0.01, 5 }) |ev| {
        try std.testing.expectEqual(0, sg_raw_look(f, null, 0, &out, 1, 1, null, 0, null, 0, &.{ .exposure_ev = ev }));
        try std.testing.expect(out[0][0] > last and out[0][3] == 65535);
        last = out[0][0];
        if (ev == 0) try std.testing.expectEqual(@import("import_scene.zig").proPhoto(0.5), last);
    }
    try std.testing.expectEqual(8, sg_raw_look(f, null, 0, &out, 1, 1, null, 0, null, 0, &.{ .monochrome = true }));
    try std.testing.expectEqual(8, sg_raw_look(f, null, 0, &out, 1, 1, "x", 1, null, 0, &.{}));
    try std.testing.expectEqual(4, sg_raw_look(f, null, 1, &out, 1, 1, null, 0, null, 0, &.{}));
}

test "RAW sampled black matches the original two-dimensional grid for different whites" {
    var pixels: [93 * 79]Camera = undefined;
    for (&pixels, 0..) |*pixel, i| {
        for (pixel, 0..) |*channel, c| channel.* = @truncate((3 * i + c) * 7919 + 2345);
    }
    const sites = try sdr.blackSites(std.testing.allocator, &pixels, 93);
    defer std.testing.allocator.free(sites);
    for ([_][3]f64{ .{ 1, 1, 1 }, .{ 1.1, 1, 0.84 } }) |white| {
        try std.testing.expectEqual(try sdr.estimateBlack(std.testing.allocator, &pixels, 93, white), try sdr.siteBlack(std.testing.allocator, sites, white));
    }
}

test "RAW Sony uses the base shoulder at every EV for both layouts" {
    var pixels: [4]Camera = @splat(.{ 22000, 29000, 18000 });
    const p = testProfile("Sony ILCE-7M4", "Adobe Standard");
    var frame = Prepared{
        .model = .{ .a7iv = .lossless },
        .width = 2,
        .height = 2,
        .neutral = .{ 0.75, 1, 0.9 },
        .baseline = 0,
        .color = .{ .storage = &pixels },
    };
    const transform = try Transform.init(try @import("dcp.zig").parse(&p), "Sony ILCE-7M4", 0, frame.neutral);
    const base = @exp2(sdr.sony_baseline + 1);
    const patch = try Shoulder.init(transform.neutral, base);
    var response: profile.Response = undefined;
    profile.sg_fitted_response(&response);
    var out: [4]Pixel = undefined;
    for ([_]f64{ -2, 0, 0.5, 1, 2 }) |ev| {
        const job = sdr.Render{
            .camera = &pixels,
            .rgba = &out,
            .width = 2,
            .transform = transform,
            .ramp = base * @exp2(ev),
            .sensor = .{ .a7iv = patch },
            .response = &response,
        };
        const expected = @import("import_scene.zig").proPhotoCodes(try job.develop(0));
        inline for (.{ .compressed, .lossless }) |layout| {
            frame.model = .{ .a7iv = layout };
            try std.testing.expectEqual(0, sg_raw_look(&frame, &p, p.len, &out, 2, 2, null, 0, null, 0, &.{ .exposure_ev = ev }));
            try std.testing.expectEqual(expected, out[0][0..3].*);
        }
    }
}

test "profile tone deepens shadows and lifts midtones without clipping" {
    var neutral: profile.Response = undefined;
    tone(.neutral, &neutral);
    for (neutral, 0..) |x, i| try std.testing.expectEqual(@as(f64, @floatFromInt(i)) / 4096, x);
    for ([_]Profile{ .colour, .monochrome }) |choice| {
        var curve: profile.Response = undefined;
        tone(choice, &curve);
        try std.testing.expectEqual(0, curve[0]);
        try std.testing.expectEqual(1, curve[4096]);
        for (curve[0..4096], curve[1..]) |x, y| try std.testing.expect(x < y);
        try std.testing.expect(curve[64] < neutral[64]);
        try std.testing.expect(curve[1024] > neutral[1024]);
    }
}

test "measured profiles preserve As Shot grey without a file or an external profile" {
    const neutral = [3]f64{ 0.5, 1, 0.625 };
    for ([_]@import("dcp.zig").Profile{ measured.eos5d4, measured.a7iv }) |p| {
        const t = try asShot(p, neutral);
        const grey = try t.stages(.{ 0.125, 0.25, 0.15625 });
        for (grey.linear) |v| try std.testing.expectApproxEqAbs(0.25, v, 1e-10);
        try std.testing.expectEqual(grey.linear, grey.looked);
    }
}

test "Monochrome applies file exposure before tone and mixes after tone" {
    var pixels = [_]Camera{.{ 15000, 18000, 9000 }};
    const neutral = [3]f64{ 0.5, 1, 0.625 };
    const transform = try asShot(measured.eos5d4, neutral);
    const frame = Prepared{
        .model = .eos5d4,
        .color = .{ .storage = &pixels },
        .width = 1,
        .height = 1,
        .neutral = neutral,
        .baseline = -1,
        .camera_profile = transform,
    };
    var pixel: [1]Pixel = undefined;
    try std.testing.expectEqual(0, sg_raw_profile(&frame, 2, &pixel, 1, 1));
    const src = @import("profile_headroom.zig").unpack(pixels[0]);
    const rgb = profile.applyGain((try transform.stages(src)).mapped, 0.5, null);
    var curve: profile.Response = undefined;
    tone(.monochrome, &curve);
    const toned = @import("dcp_curve.zig").applyTone(rgb, @as(*const profile.Response, &curve), profile.lookup);
    const grey = sdr.proPhoto(0.46 * toned[0] + 0.44 * toned[1] + 0.10 * toned[2]);
    try std.testing.expectEqual(Pixel{ grey, grey, grey, 65535 }, pixel[0]);
}

test "matrix profile checks requests, shares preparation and reverses the reduced crop" {
    const original = [_]Camera{ @splat(0), .{ preview.knot(68), preview.knot(52), preview.knot(60) }, @splat(65535) };
    var pixels = original;
    var frame = Prepared{
        .model = .gr3,
        .color = .{ .storage = &pixels },
        .width = 3,
        .height = 1,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
    };
    var out: [3]Pixel = undefined;
    try std.testing.expectEqual(4, sg_raw_profile(&frame, 0, &out, 3, 1));
    frame.camera_profile = try asShot(measured.eos5d4, frame.neutral);
    try std.testing.expectEqual(2, sg_raw_profile(&frame, 1, &out, 1, 3));
    try std.testing.expectEqual(8, sg_raw_profile(&frame, -1, &out, 3, 1));
    try std.testing.expectEqual(0, sg_raw_profile(&frame, 1, &out, 3, 1));
    try std.testing.expectEqual(Pixel{ 0, 0, 0, 65535 }, out[0]);
    try std.testing.expect(out[1][0] != out[1][1]);
    try std.testing.expectEqual(Pixel{ 65535, 65535, 65535, 65535 }, out[2]);
    var mono: [3]Pixel = undefined;
    try std.testing.expectEqual(0, sg_raw_profile(&frame, 2, &mono, 3, 1));
    for (mono) |v| try std.testing.expect(v[0] == v[1] and v[1] == v[2] and v[3] == 65535);
    frame.reduced = true;
    frame.reverse = true;
    var small: [3]Pixel = undefined;
    try std.testing.expectEqual(0, sg_raw_profile(&frame, 1, &small, 3, 1));
    std.mem.reverse(Pixel, &out);
    try std.testing.expectEqual(out, small);
    try std.testing.expectEqual(0, sg_raw_profile(&frame, 2, &small, 3, 1));
    std.mem.reverse(Pixel, &mono);
    try std.testing.expectEqual(mono, small);
    try std.testing.expectEqual(original, pixels);
}

test "linear iPhone camera profile applies AnalogBalance only once" {
    var input: @import("iphone_dng.zig").Input = undefined;
    input.first = .{ 0.6, 0, 0, 0, 1, 0, 0, 0, 0.7 };
    input.second = .{ 0.5, 0, 0, 0, 1, 0, 0, 0, 0.6 };
    input.analog = .{ 2, 1, 1.6 };
    const t = try phoneTransform(&input);
    const m = try @import("iphone_import.zig").embeddedMatrix(input.first, input.second, input.analog, 0, 0);
    const sample = [3]f64{ 0.2, 0.25, 0.35 };
    const rgb = (try t.stages(sample)).linear;
    for (rgb, 0..) |v, i| {
        const row = m[3 * i ..][0..3];
        try std.testing.expectApproxEqAbs(row[0] * sample[0] + row[1] * sample[1] + row[2] * sample[2], v, 1e-10);
    }
}
