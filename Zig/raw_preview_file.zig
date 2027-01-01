//! A reduced camera frame before repairs, white balance and profile.
//! Only the built-in profiles use these files. Never persist a pointer,
//! an external profile or the native decoder's intermediate buffers.
const std = @import("std");
const raw = @import("raw_develop.zig");
const measured = @import("camera_profiles.zig");
const Curve = @import("raw_preview.zig").Curve;
const Linear = @import("sdr_profile.zig").Linear;
const Scale = @import("sample.zig").Scale;
const rebuilt = @import("rebuilt_area.zig");
const phones = @import("dcp_neutral.zig").iphone_models;
const allocator = std.heap.page_allocator;

// Only linear ProRAW carries this suffix. Store values, never slice
// addresses. Rebuild the spline and local gains once when reopening.
const phone_profile = @import("iphone_profile.zig");
const Map = extern struct {
    rows: u32,
    columns: u32,
    width: u32,
    height: u32,
    position: [4]f64,
    weights: [5]f64,
    tone: [phone_profile.points]f32,
    turn: u32,

    fn store(bytes: []u8, field: phone_profile.Profile, turn: @import("raw_rotation.zig").Rotation) void {
        var m = Map{ .rows = @intCast(field.row_count), .columns = @intCast(field.column_count), .width = @intCast(field.width), .height = @intCast(field.height), .position = field.position, .weights = field.weights, .turn = @backingInt(turn), .tone = undefined };
        for (&m.tone, field.curve.knots) |*y, knot| y.* = @floatCast(knot.y);
        @memcpy(bytes[0..@sizeOf(Map)], std.mem.asBytes(&m));
        @memcpy(bytes[@sizeOf(Map)..], std.mem.sliceAsBytes(field.grid));
    }

    fn restore(bytes: []const u8, cal: *@import("raw_iphone.zig").Calibration) !void {
        if (bytes.len < @sizeOf(Map)) return error.InvalidMap;
        var m: Map = undefined;
        @memcpy(std.mem.asBytes(&m), bytes[0..@sizeOf(Map)]);
        const data = bytes[@sizeOf(Map)..];
        if (m.width == 0 or m.height == 0 or m.rows < 2 or m.columns < 2 or
            @as(usize, m.rows) * m.columns != data.len / (4 * phone_profile.points) or data.len % (4 * phone_profile.points) != 0 or
            (m.turn == 2 or m.turn > 7)) return error.InvalidMap;
        for (m.position, 0..) |v, i| if (!std.math.isFinite(v) or @abs(v) > 1 or (i < 2 and v <= 0)) return error.InvalidMap;
        for (m.weights) |v| if (!std.math.isFinite(v)) return error.InvalidMap;
        const grid = try allocator.alloc(f32, data.len / 4);
        errdefer allocator.free(grid);
        @memcpy(std.mem.sliceAsBytes(grid), data);
        for (grid) |v| if (!(v > 0 and v <= 16)) return error.InvalidMap;
        var points: [phone_profile.points]@import("curve.zig").Point = undefined;
        for (&points, m.tone, 0..) |*point, y, i| point.* = .{ .x = @as(f64, @floatFromInt(i)) / (points.len - 1), .y = y };
        const curve = try @import("dcp_curve.zig").Curve.fromPoints(allocator, &points);
        errdefer curve.deinit(allocator);
        cal.placement.turn = @fromBackingInt(@intCast(m.turn));
        cal.embedded = .{ .row_count = m.rows, .column_count = m.columns, .width = m.width, .height = m.height, .position = m.position, .weights = m.weights, .curve = curve, .grid = grid, .colour_grid = try phone_profile.Profile.halfLocal(allocator, grid) };
    }
};

const Header = extern struct {
    width: u32,
    height: u32,
    native_width: u32,
    native_height: u32,
    iso: u32,
    body: u8,
    half_turn: u8,
    phone: u8,
    mosaic: u8,
    knee: u64,
    area: [rebuilt.side * rebuilt.side]u8,
    neutral: [3]f64,
    baseline: f64,
    pivot: f64,
    bright: f64,
    dark: f64,
    first: [9]f64,
    second: [9]f64,
    analog: [3]f64, // iPhone AnalogBalance or the two ARW red coefficients.
    headroom: f64, // R6 headroom or the ARW profile’s exposure offset.
    // Projection into the profile response, including after a further reduction.
    counts: [256]f64,
    spread: [256][6]f64,
};

const edge = 2048;
/// Of root light, up to sensor white.
const levels = 8191;

fn valid(h: *const Header) bool {
    if (h.width == 0 or h.height == 0 or @max(h.width, h.height) != edge or
        h.native_width <= h.width or h.native_height <= h.height or
        @max(h.native_width, h.native_height) > 65535 or h.phone >= phones.len) return false;
    if (h.knee != (Scale{}).knee and h.knee != Scale.rebuilt.knee) return false;
    const x = @as(usize, h.width) * h.native_height;
    const y = @as(usize, h.height) * h.native_width;
    return @max(x, y) - @min(x, y) <= @max(h.native_width, h.native_height) / 2;
}

const Codec = struct {
    width: usize,
    plane: []Linear,
    bytes: []u8 = &.{},

    const Triple = @Vector(3, f32);
    // Rebuilt highlights reach twice the code of sensor white.
    fn codes(pixel: Linear) @Vector(3, i16) {
        return @intFromFloat(@sqrt(@as(Triple, pixel) / @as(Triple, @splat(65535))) * @as(Triple, @splat(levels)) + @as(Triple, @splat(0.5)));
    }
    fn light(code: @Vector(3, i16)) Linear {
        const t = @as(Triple, @floatFromInt(@min(@max(code, @as(@Vector(3, i16), @splat(0))), @as(@Vector(3, i16), @splat(2 * levels))))) / @as(Triple, @splat(levels));
        return t * t * @as(Triple, @splat(65535));
    }
    fn round(s: *const Codec, start: usize, end: usize) void {
        for (s.plane[start * s.width .. end * s.width]) |*pixel| pixel.* = light(codes(pixel.*));
    }

    // Difference red and blue against green, then predict from the left.
    // Separating the high bytes gives the compressor long runs of zeros.
    fn encode(s: *const Codec, start: usize, end: usize) void {
        for (start..end) |y| {
            var last: [3]i16 = @splat(0);
            for (y * s.width..(y + 1) * s.width) |i| {
                var q: [3]i16 = codes(s.plane[i]);
                q[0] -= q[1];
                q[2] -= q[1];
                inline for (0..3) |c| {
                    const delta = q[c] - last[c];
                    last[c] = q[c];
                    const v: u16 = @bitCast((delta << 1) ^ (delta >> 15));
                    s.bytes[3 * i + c] = @truncate(v);
                    s.bytes[3 * (i + s.plane.len) + c] = @truncate(v >> 8);
                }
            }
        }
    }
    fn decode(s: *const Codec, start: usize, end: usize) void {
        for (start..end) |y| {
            var last: [3]i16 = @splat(0);
            for (y * s.width..(y + 1) * s.width) |i| {
                inline for (0..3) |c| {
                    const v = @as(u16, s.bytes[3 * i + c]) | (@as(u16, s.bytes[3 * (i + s.plane.len) + c]) << 8);
                    const delta: i16 = @bitCast((v >> 1) ^ (0 -% (v & 1)));
                    last[c] +%= delta;
                }
                s.plane[i] = light(.{ last[0] +% last[1], last[1], last[2] +% last[1] });
            }
        }
    }
};

fn storable(f: *const raw.Prepared) bool {
    // A restored frame must carry every notice shown under Profile.
    if (raw.sg_raw_estimated(f) or f.lens_warning or f.iso_warning != null) return false;
    // It has no room for the stops a panorama is held down by either.
    if (f.headroom != null) return false;
    // This header cannot represent arbitrary illuminants or camera calibration.
    if (f.model == .dng) return false;
    return f.reduced and f.input.built_in and f.source == null;
}

/// A new reduction takes the steps of its file, so that Fit looks the same after the next launch.
/// None if it can't have one. Whether the file is small enough to keep is only known later.
pub fn steps(f: *const raw.Prepared) u32 {
    return if (storable(f) and @max(f.width, f.height) == edge and f.full_long_edge > edge) levels else 0;
}

pub fn round(f: *raw.Prepared) void {
    if (steps(f) == 0) return;
    const job = Codec{ .width = f.width, .plane = f.colour.averages };
    @import("develop.zig").strips(&job, f.height, @min(32, f.height), Codec.round);
}

pub export fn sg_raw_store(f: *const raw.Prepared, native_width: usize, native_height: usize, buffer: ?[*]u8, size: usize) usize {
    if (!storable(f) or native_width > 65535 or native_height > 65535) return 0;
    const map = if (f.model == .iphone) f.model.iphone.embedded else null;
    const end = @sizeOf(Header) + 6 * f.colour.averages.len;
    const len = end + if (map) |field| @sizeOf(Map) + field.grid.len * 4 else 0;
    const ptr = buffer orelse return len;
    if (size != len) return 0;
    var h = std.mem.zeroes(Header);
    h.width = @intCast(f.width);
    h.height = @intCast(f.height);
    h.native_width = @intCast(native_width);
    h.native_height = @intCast(native_height);
    h.knee = f.colour.scale.knee;
    h.area = f.colour.area.cells;
    if (!valid(&h)) return 0;
    h.body = @backingInt(std.meta.activeTag(f.model));
    h.half_turn = @intFromBool(f.rotation == .half);
    h.iso = f.iso;
    h.mosaic = @intFromBool(f.bayer());
    h.neutral = f.neutral;
    h.baseline = f.baseline;
    h.pivot = f.meter.pivot_ev;
    h.bright = f.meter.bright;
    h.dark = f.meter.dark;
    if (f.model == .iphone) {
        const v = f.model.iphone;
        h.first = v.first;
        h.second = v.second;
        h.analog = v.analog;
        for (phones, 0..) |name, i| {
            if (std.mem.eql(u8, v.model, name)) {
                h.phone = @intCast(i);
                break;
            }
        } else return 0;
    } else if (f.model == .r6) {
        h.headroom = f.model.r6.cal.levels.headroom_ev;
    } else if (measured.cameras.get(f.model).matrices == null) {
        const p = f.camera_profile orelse return 0;
        if (f.model == .arw) {
            h.headroom = p.exposure_offset;
            h.analog[0..2].* = f.model.arw.red;
        }
        h.first = p.matrix1 orelse return 0;
        h.second = p.matrix2 orelse return 0;
    }
    if (f.noise_curve) |curve| {
        for (&h.counts, &h.spread, curve.buckets) |*count, *cov, bucket| {
            count.* = bucket.count;
            cov.* = bucket.cov;
        }
    }
    @memcpy(ptr[0..@sizeOf(Header)], std.mem.asBytes(&h));
    if (map) |field| Map.store(ptr[end..len], field, f.model.iphone.placement.turn);
    const job = Codec{ .width = f.width, .plane = f.colour.averages, .bytes = ptr[@sizeOf(Header)..end] };
    @import("develop.zig").strips(&job, f.height, @min(32, f.height), Codec.encode);
    return len;
}

pub export fn sg_raw_restore(ptr: [*]u8, len: usize, dims: *[4]usize) ?*raw.Prepared {
    if (len < @sizeOf(Header)) return null;
    var h: Header = undefined;
    @memcpy(std.mem.asBytes(&h), ptr[0..@sizeOf(Header)]);
    if (!valid(&h)) return null;
    const end = @sizeOf(Header) + 6 * h.width * h.height;
    if (len < end) return null;
    const body = std.enums.fromInt(measured.Body, h.body) orelse return null;
    if (body == .dng or body == .nef or body == .cr2 or body == .cr3 or body == .raf or body == .bayer) return null;
    const f = allocator.create(raw.Prepared) catch return null;
    f.* = .{
        .model = switch (body) {
            .dng, .cr2, .cr3, .raf, .bayer => unreachable,
            .q3 => .q3,
            .gr3 => .gr3,
            .nef => unreachable,
            .zr => .zr,
            .arw => .{ .arw = .{ .red = h.analog[0..2].* } },
            .a7iv => .{ .a7iv = .compressed },
            .canon5d4 => .{ .canon5d4 = .{ .high_pedestal = false, .orientation = 1, .shadows = .{} } },
            .r6 => .{ .r6 = .{ .geometry = @import("r6_geometry.zig").uncorrected, .cal = .{
                .levels = .{ .iso = h.iso, .black = 0, .white = 65535, .headroom_ev = h.headroom },
                .signature = "",
                .neutral = h.neutral,
                .baseline = h.baseline,
                .diagonal = @splat(1),
            } } },
            .iphone => .{ .iphone = .{ .model = phones[h.phone], .bayer = h.mosaic != 0, .first = h.first, .second = h.second, .analog = h.analog, .sites = &.{}, .embedded = null } },
        },
        .camera_profile = measured.cameras.get(body).matrices orelse .{
            .matrix1 = h.first,
            .matrix2 = h.second,
            .illuminant1 = 17,
            .illuminant2 = 21,
            .exposure_offset = if (body == .arw) h.headroom else 0,
        },
        .input = .{ .built_in = true },
        .reduced_raw = body != .iphone and h.mosaic == 0,
        .width = h.width,
        .height = h.height,
        .neutral = h.neutral,
        .baseline = h.baseline,
        .iso = h.iso,
        .rotation = if (h.half_turn != 0) .half else .none,
        .reduced = true,
        .meter = .{ .pivot_ev = h.pivot, .bright = h.bright, .dark = h.dark },
        .full_long_edge = @max(h.native_width, h.native_height),
        .colour = .{ .scale = .{ .knee = @intCast(h.knee) } },
    };
    if (len > end) {
        if (body != .iphone or h.mosaic != 0) {
            allocator.destroy(f);
            return null;
        }
        Map.restore(ptr[end..len], &f.model.iphone) catch {
            allocator.destroy(f);
            return null;
        };
    }
    if (f.colour.scale.headroom() != 1) {
        const area = allocator.create(rebuilt.Area) catch {
            raw.sg_raw_release(f);
            return null;
        };
        area.cells = h.area;
        f.colour.area = area;
    }
    if (!std.mem.allEqual(f64, &h.counts, 0)) {
        const curve = allocator.create(Curve) catch {
            raw.sg_raw_release(f);
            return null;
        };
        for (&curve.buckets, h.counts, h.spread) |*bucket, count, cov| bucket.* = .{ .count = count, .cov = cov };
        f.noise_curve = curve;
    }
    f.colour.averages = allocator.alloc(Linear, f.width * f.height) catch {
        raw.sg_raw_release(f);
        return null;
    };
    const job = Codec{ .width = f.width, .plane = f.colour.averages, .bytes = ptr[@sizeOf(Header)..end] };
    @import("develop.zig").strips(&job, f.height, @min(32, f.height), Codec.decode);
    dims.* = .{ f.width, f.height, h.native_width, h.native_height };
    return f;
}

test "a stored reduction preserves alternating saturated colours and half-turn orientation" {
    const t = std.testing;
    // Strong opposite colour differences expose lost sign or carry between rows.
    const strip = [_]Linear{ .{ 0, 65535, 0 }, .{ 65535, 0, 65535 }, .{ 125, 790, 380 }, .{ 49152, 260, 65535 } };
    var pixels: [4096]Linear = undefined;
    for (&pixels, 0..) |*p, i| p.* = strip[i % strip.len];
    const frame = raw.Prepared{
        .model = .zr,
        .input = .{ .built_in = true },
        .reduced = true,
        .rotation = .half,
        .width = 2048,
        .height = 2,
        .neutral = .{ 0.52, 1, 0.61 },
        .baseline = 0,
        .colour = .{ .averages = &pixels },
    };
    inline for (.{ "estimated_white", "estimated_start", "estimated_profile", "lens_warning" }) |notice| {
        var flagged = frame;
        @field(flagged, notice) = true;
        try t.expectEqual(0, sg_raw_store(&flagged, 4096, 4, null, 0));
    }
    var conflict = frame;
    conflict.iso_warning = .conflicting;
    try t.expectEqual(0, sg_raw_store(&conflict, 4096, 4, null, 0));
    var panorama = frame;
    panorama.headroom = 0;
    try t.expectEqual(0, sg_raw_store(&panorama, 4096, 4, null, 0));
    const bytes = try t.allocator.alloc(u8, sg_raw_store(&frame, 4096, 4, null, 0));
    defer t.allocator.free(bytes);
    try t.expectEqual(bytes.len, sg_raw_store(&frame, 4096, 4, bytes.ptr, bytes.len));
    var dims: [4]usize = undefined;
    try t.expectEqual(null, sg_raw_restore(bytes.ptr, bytes.len - 1, &dims));
    const stored = sg_raw_restore(bytes.ptr, bytes.len, &dims) orelse return error.InvalidFrame;
    defer raw.sg_raw_release(stored);
    try t.expectEqual([4]usize{ 2048, 2, 4096, 4 }, dims);
    try t.expectEqual(pixels.len - 1, stored.sensorIndex(0, 0));
    for (pixels, stored.colour.averages) |before, after| {
        for (before, after) |want, got| try t.expectApproxEqAbs(want, got, 8);
    }
}

test "Fit has the same light before its file is written and after it's read" {
    const t = std.testing;
    const gpu = @import("preview.zig");
    const tolerance = 8 * std.math.floatEps(f32);
    const samples = try t.allocator.alignedAlloc(@import("sample.zig").Camera, .fromByteUnits(std.heap.page_size_max), 4096 * 8);
    defer t.allocator.free(samples);
    for (samples, 0..) |*p, i| p.* = @bitCast([3]u16{ @intCast(i * 4 % 65536), @intCast(i * 7 % 65536), @intCast(i % 997) });
    for ([_]Scale{ .{}, .rebuilt }) |scale| for ([_]bool{ false, true }) |metal| {
        if (metal and @import("builtin").os.tag != .macos) continue;
        var original = raw.Prepared{ .model = .zr, .input = .{ .built_in = true }, .width = 4096, .height = 8, .neutral = .{ 0.52, 1, 0.61 }, .baseline = 0, .colour = .{ .storage = samples, .scale = scale } };
        if (metal) _ = try gpu.meterCamera(&original.colour.buffer, samples, scale, 4096, 65535);
        defer if (original.colour.buffer) |buffer| buffer.release();
        var slot: ?*raw.Prepared = null;
        try t.expectEqual(0, raw.sg_raw_reduce(&original, 2048, 4, &slot));
        const fresh = slot.?;
        defer raw.sg_raw_release(fresh);
        const bytes = try t.allocator.alloc(u8, sg_raw_store(fresh, 4096, 8, null, 0));
        defer t.allocator.free(bytes);
        try t.expectEqual(bytes.len, sg_raw_store(fresh, 4096, 8, bytes.ptr, bytes.len));
        var dims: [4]usize = undefined;
        const stored = sg_raw_restore(bytes.ptr, bytes.len, &dims) orelse return error.InvalidFrame;
        defer raw.sg_raw_release(stored);
        // The same steps, and light that differs by less than a hundredth of one.
        // Metal's Relaxed maths divides less exactly, up to three float steps off.
        for (fresh.colour.averages, stored.colour.averages) |pixel, read| {
            try t.expectEqual(Codec.codes(read), Codec.codes(pixel));
            inline for (0..3) |c| try t.expectApproxEqRel(read[c], pixel[c], tolerance);
        }

        // A photo of this size never gets a file, so it keeps its light.
        original.width = 2048;
        original.height = 16;
        var whole: ?*raw.Prepared = null;
        try t.expectEqual(0, raw.sg_raw_reduce(&original, 2048, 16, &whole));
        defer raw.sg_raw_release(whole);
        for (samples, whole.?.colour.averages) |sample, pixel| {
            const light = scale.openRgb(sample);
            inline for (0..3) |c| try t.expectApproxEqRel(@as(f32, @floatFromInt(light[c])), pixel[c], tolerance);
        }
    };
}

test "stored ProRAW reductions retain the map, curve and baked quarter turn" {
    const t = std.testing;
    const profile = try phone_profile.testProfile(true);
    defer profile.deinit(t.allocator);
    var pixels: [4096]Linear = @splat(@splat(16384));
    const identity = [9]f64{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    const frame = raw.Prepared{
        .model = .{ .iphone = .{ .model = phones[0], .first = identity, .second = identity, .analog = @splat(1), .sites = &.{}, .embedded = profile, .placement = .{ .turn = .left } } },
        .input = .{ .built_in = true },
        .reduced = true,
        .width = 2048,
        .height = 2,
        .neutral = @splat(1),
        .baseline = 0,
        .colour = .{ .averages = &pixels },
    };
    const bytes = try t.allocator.alloc(u8, sg_raw_store(&frame, 4096, 4, null, 0));
    defer t.allocator.free(bytes);
    try t.expectEqual(bytes.len, sg_raw_store(&frame, 4096, 4, bytes.ptr, bytes.len));
    var dims: [4]usize = undefined;
    try t.expectEqual(null, sg_raw_restore(bytes.ptr, bytes.len - 1, &dims));
    const stored = sg_raw_restore(bytes.ptr, bytes.len, &dims) orelse return error.InvalidFrame;
    defer raw.sg_raw_release(stored);
    try t.expectEqual(.left, stored.model.iphone.placement.turn);
    const field = stored.model.iphone.embedded orelse return error.InvalidFrame;
    try t.expectEqual(profile.curve.eval(0.321), field.curve.eval(0.321));
    try t.expectEqualSlices(f32, profile.colour_grid, field.colour_grid);
}
