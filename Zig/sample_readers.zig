//! Every step that reads or writes a camera frame gives the same light
//! whether its codes bend or not. One test per reader. A step that takes a
//! code for light is off by up to 24,576 here, far beyond a bent code's
//! half step of four.
const std = @import("std");
const t = std.testing;
const sample = @import("sample.zig");
const Camera = sample.Camera;
const Scale = sample.Scale;
const bare = sample.bare;
const raw = @import("raw_develop.zig");
const bayer = @import("bayer.zig");
const Mosaic = @import("mosaic.zig").Mosaic;
const Grid = @import("raw_shadows.zig").Grid;
const rebuilt = @import("rebuilt_area.zig");
const measured = @import("camera_profiles.zig");
const noise = @import("raw_noise.zig");
const sdr = @import("sdr_profile.zig");
const gpu = @import("preview.zig");
const allocator = std.heap.page_allocator;
const neutral = [3]f64{ 0.5, 1, 0.625 };
const metal = @import("builtin").os.tag == .macos;

/// The same light in plain and in bent codes, from black to sensor white.
const Pair = struct {
    plain: []Camera,
    bent: []Camera,
    width: usize,

    fn init(w: usize, h: usize) !Pair {
        const pair = try blank(w, h);
        var gen = std.Random.DefaultPrng.init(83);
        for (pair.plain, pair.bent, 0..) |*plain, *bent, i| {
            const x = i % w;
            const y = i / w;
            // A ramp, a dark half with some black sites and hard edges.
            const base: f64 = if (y < h / 4) 40 else @floatFromInt(1500 + 58000 * x / w);
            const edge: f64 = if ((x / 24 + y / 24) % 2 == 0) 1 else 0.7;
            for (plain, bent, [3]f64{ 0.8, 1, 0.9 }) |*a, *b, gain| {
                const light = std.math.clamp(base * edge * gain + 300 * (gen.random().float(f64) - 0.5), 0, 65535);
                a.* = (Scale{}).round(light);
                b.* = Scale.rebuilt.round(light);
            }
        }
        return pair;
    }

    fn blank(w: usize, h: usize) !Pair {
        return .{ .plain = try allocator.alloc(Camera, w * h), .bent = try allocator.alloc(Camera, w * h), .width = w };
    }

    fn deinit(self: Pair) void {
        allocator.free(self.plain);
        allocator.free(self.bent);
    }

    fn frame(self: Pair, bent: bool) raw.Prepared {
        return .{
            .model = .gr3,
            .camera_profile = measured.eos5d4,
            .colour = if (bent) .{ .storage = self.bent, .scale = .rebuilt } else .{ .storage = self.plain },
            .input = .{ .built_in = true },
            .width = self.width,
            .height = self.plain.len / self.width,
            .neutral = neutral,
            .baseline = 0,
            .iso = 6400,
            .noise = .{ .a = @splat(0.0004), .b = @splat(1e-6) },
        };
    }

    fn check(self: Pair, tolerance: u32) !void {
        try same(self.plain, self.bent, tolerance);
    }
};

fn same(plain: []const Camera, bent: []const Camera, tolerance: u32) !void {
    try t.expectEqual(plain.len, bent.len);
    var above: usize = 0;
    var worst: u32 = 0;
    for (plain, bent) |a, b| for (a, b) |x, y| {
        const light = Scale.rebuilt.open(y);
        worst = @max(worst, @max(x.stored, light) - @min(x.stored, light));
        above += @intFromBool(y.stored > Scale.rebuilt.knee);
    };
    if (worst > tolerance) std.debug.print("off by {d}, at most {d}\n", .{ worst, tolerance });
    try t.expect(worst <= tolerance);
    // Below the knee the two hold the same codes and prove nothing.
    try t.expect(above * 20 > plain.len);
}

/// The two mosaics behind one Bayer frame. Codes are 16-bit from the start,
/// so that sensor white lies above the knee.
const Sites = struct {
    plain: []u16,
    bent: []u16,
    width: usize,

    fn init(w: usize, h: usize, black: u16) !Sites {
        const source = try Pair.init(w, h);
        defer source.deinit();
        const sites = Sites{ .plain = try allocator.alloc(u16, w * h), .bent = try allocator.alloc(u16, w * h), .width = w };
        for (sites.plain, sites.bent, source.plain, 0..) |*a, *b, pixel, i| {
            const c = i % w % 2 + i / w % 2;
            const light = @max(1, black / 2 + pixel[c].stored / 2 + pixel[c].stored / 4);
            a.* = light;
            b.* = Scale.rebuilt.close(light).stored;
        }
        return sites;
    }

    fn deinit(self: Sites) void {
        allocator.free(self.plain);
        allocator.free(self.bent);
    }

    fn mosaics(self: Sites, black: u16) [2]Mosaic {
        const h = self.plain.len / self.width;
        const a = Mosaic.of(self.plain, self.width, h, black, 60000, neutral);
        var b = Mosaic.of(self.bent, self.width, h, black, 60000, neutral);
        b.scale = .rebuilt;
        return .{ a, b };
    }
};

fn grid() Grid {
    return .{ .scale = .rebuilt };
}

test "every demosaic opens its mosaic and closes its frame" {
    const black = 2048;
    const sites = try Sites.init(96, 72, black);
    defer sites.deinit();
    const a, const b = sites.mosaics(black);
    const pair = try Pair.blank(96, 72);
    defer pair.deinit();
    inline for (.{ bayer.demosaic, bayer.q3, bayer.rggb, bayer.r6 }) |step| {
        try step(a, pair.plain);
        try step(b, pair.bent);
        try pair.check(48);
    }
    inline for (.{ bayer.sony, bayer.canon5d4 }) |step| for ([_]bool{ false, true }) |relative| {
        try step(a, pair.plain, relative);
        try step(b, pair.bent, relative);
        try pair.check(48);
    };
    inline for (.{ false, true }) |profile| {
        try bayer.gr3EdgeGreen(a, pair.plain, profile);
        try bayer.gr3EdgeGreen(b, pair.bent, profile);
        try pair.check(48);
    }
    try bayer.q3Relative(a, pair.plain, .{ .iso = 6400, .colour = true });
    try bayer.q3Relative(b, pair.bent, .{ .iso = 6400, .colour = true });
    try pair.check(48);
}

test "restore opens the measured sites and both frames it averages" {
    const black = 2048;
    // Sixteen sites at a time, and what is left of a row one by one.
    for ([_]usize{ 96, 90 }) |width| {
        const sites = try Sites.init(width, 72, black);
        defer sites.deinit();
        const a, const b = sites.mosaics(black);
        const pair = try Pair.blank(width, 72);
        defer pair.deinit();
        const other = try Pair.init(width, 72);
        defer other.deinit();
        try bayer.demosaic(a, pair.plain);
        try bayer.demosaic(b, pair.bent);
        bayer.restore(a, pair.plain, @splat(black), other.plain);
        bayer.restore(b, pair.bent, @splat(black), other.bent);
        try pair.check(48);
    }
}

test "ZR averages the light of its two demosaics" {
    const sites = try Sites.init(96, 72, 1008);
    defer sites.deinit();
    const a, const b = sites.mosaics(1008);
    const plain = try @import("zr_frame.zig").fromMosaic(allocator, a, .shared);
    defer allocator.free(plain);
    const bent = try @import("zr_frame.zig").fromMosaic(allocator, b, .shared);
    defer allocator.free(bent);
    try same(plain, bent, 48);
}

test "the cleanup of Bayer colour compares light" {
    const pair = try Pair.init(96, 72);
    defer pair.deinit();
    const Sensor = @import("bayer_colour.zig").Sensor;
    var sensor = Sensor{ .weights = .{ 0.25, 0.5, 0.25 }, .shot = 1, .read = 1, .red = 0.5, .blue = 0.6, .knee = 65535 };
    const device = metal and gpu.sg_metal_available();
    const second = try Pair.init(96, 72);
    defer second.deinit();
    if (device) try gpu.bayerColour(second.plain, 96, sensor);
    try @import("bayer_colour.zig").finish(pair.plain, 96, sensor);
    sensor.knee = Scale.rebuilt.knee;
    if (device) try gpu.bayerColour(second.bent, 96, sensor);
    try @import("bayer_colour.zig").finish(pair.bent, 96, sensor);
    try pair.check(48);
    if (device) {
        try second.check(48);
        try same(pair.plain, second.bent, 48);
    }
}

test "lens warps and light falloff work on light" {
    const w = 256;
    const h = 192;
    const source = try Pair.init(w, h);
    defer source.deinit();
    const warp = @import("warp_probe.zig");
    const out = try Pair.blank(w - 40, h - 40);
    defer out.deinit();
    var map = warp.Projection{ .scale = .{}, .width = w, .height = h, .stride = w, .left = 20, .top = 20, .cx = w / 2, .cy = h / 2, .radius = 160, .planes = .{ .{ 1.01, -0.02, 0, 0 }, .{ 1, 0, 0, 0 }, .{ 0.99, 0.008, 0, 0 } } };
    try warp.cameraCrop(allocator, source.plain, out.plain, w - 40, map);
    map.scale = .rebuilt;
    try warp.cameraCrop(allocator, source.bent, out.bent, w - 40, map);
    try out.check(16);

    const lens = @import("zr_lens.zig").Lens{ .shift = .{ 0, 0 }, .radial = .{ 1, 0.05, 0, 0 }, .red = .{ 0.001, 0, 0 }, .blue = .{ -0.001, 0, 0 } };
    const falloff = [5]f64{ 0.3, 0, 0, 0, 1 };
    const rows = try allocator.alloc([3]f32, 2 * (w - 40) * (h - 40));
    defer allocator.free(rows);
    for ([_][]const Camera{ source.plain, source.bent }, [_]Scale{ .{}, .rebuilt }, 0..) |pixels, scale, i|
        try t.expectEqual(0, @import("nikon_warp.zig").warpRows(scale, pixels.ptr, w, h, 20, 20, rows[i * (w - 40) * (h - 40) ..].ptr, 0, h - 40, &lens, &falloff, .lossless));
    for (rows[0 .. (w - 40) * (h - 40)], rows[(w - 40) * (h - 40) ..]) |a, b| for (a, b) |x, y| {
        // Only the bent frame has room for light lifted past sensor white.
        try t.expect(@abs(x - @min(65535, y)) <= 16);
    };
}

test "gain maps and vignetting multiply light" {
    const w = 64;
    var bytes: [84]u8 = @splat(0);
    for ([_]u32{ 0, 0, w, w, 0, 3, 1, 1, 1, 1 }, 0..) |v, i| std.mem.writeInt(u32, bytes[4 * i ..][0..4], v, .big);
    std.mem.writeInt(u64, bytes[40..48], @bitCast(@as(f64, 1)), .big);
    std.mem.writeInt(u64, bytes[48..56], @bitCast(@as(f64, 1)), .big);
    std.mem.writeInt(u32, bytes[72..76], 1, .big);
    std.mem.writeInt(u32, bytes[76..80], @bitCast(@as(f32, 1.05)), .big);
    const map = try @import("dng_gain_map.zig").Map.read(bytes[0..80], w, w, 3);
    const pair = try Pair.init(w, w);
    defer pair.deinit();
    map.apply(.{}, @ptrCast(pair.plain.ptr), w, w, 3);
    map.apply(.rebuilt, @ptrCast(pair.bent.ptr), w, w, 3);
    try pair.check(16);

    var falloff: [56]u8 = @splat(0);
    for ([_]f64{ 0.05, 0, 0, 0, 0, 0.5, 0.5 }, 0..) |v, i| std.mem.writeInt(u64, falloff[8 * i ..][0..8], @bitCast(v), .big);
    const radial = @import("iphone_mosaic.zig").radial;
    try radial(3, &falloff, w, w, .{ .pixels = pair.plain, .scale = .{}, .allocator = allocator });
    try radial(3, &falloff, w, w, .{ .pixels = pair.bent, .scale = .rebuilt, .allocator = allocator });
    for (pair.plain, pair.bent) |a, b| for (a, b) |x, y| {
        const light = @min(65535, Scale.rebuilt.open(y));
        try t.expect(@max(x.stored, light) - @min(x.stored, light) <= 24);
    };
}

test "the meter counts rebuilt light as sensor white, green by green" {
    const tone = @import("develop_tone.zig");
    const w = 264;
    const h = 192;
    const pair = try Pair.init(w, h);
    defer pair.deinit();
    // One green in four stands above white. A cell capped as a whole
    // would read brighter than sensor white allows.
    for (pair.plain, pair.bent, 0..) |*a, *b, i| if (i % 2 == 0 and i / w % 2 == 0 and i % w > w / 2) {
        a[1] = .{ .stored = 65535 };
        b[1] = Scale.rebuilt.close(240000);
    };
    const a = try tone.estimate(allocator, pair.plain, .{}, w, 65535);
    const b = try tone.estimate(allocator, pair.bent, .rebuilt, w, 65535);
    try t.expectApproxEqAbs(a.pivot_ev, b.pivot_ev, 1e-3);
    try t.expectApproxEqAbs(a.bright, b.bright, 1e-4);
    try t.expectApproxEqAbs(a.dark, b.dark, 1e-4);
    if (metal and gpu.sg_metal_available()) for ([_][]const Camera{ pair.plain, pair.bent }, [_]Scale{ .{}, .rebuilt }) |pixels, scale| {
        var buffer: ?*gpu.CameraBuffer = null;
        const c = try gpu.meterCamera(&buffer, pixels, scale, w, 65535);
        defer buffer.?.release();
        try t.expectApproxEqAbs(a.pivot_ev, c.pivot_ev, 1e-3);
        try t.expectApproxEqAbs(a.bright, c.bright, 1e-4);
        try t.expectApproxEqAbs(a.dark, c.dark, 1e-4);
    };
}

test "noise is measured on light" {
    const w = 512;
    const black = 1008;
    var gen = std.Random.DefaultPrng.init(12);
    const sites = Sites{ .plain = try allocator.alloc(u16, w * w), .bent = try allocator.alloc(u16, w * w), .width = w };
    defer sites.deinit();
    for (sites.plain, sites.bent, 0..) |*a, *b, i| {
        // Flat steps, most of them above the knee.
        const level: f64 = @floatFromInt(6000 * (1 + i / w / 32 % 9));
        const light: u16 = @intFromFloat(@round(level + @sqrt(level) * 3 * gen.random().floatNorm(f64)));
        a.* = light;
        b.* = Scale.rebuilt.close(light).stored;
    }
    const a, const b = sites.mosaics(black);
    const pair = try Pair.blank(w, w);
    defer pair.deinit();
    try bayer.demosaic(a, pair.plain);
    try bayer.demosaic(b, pair.bent);
    for ([_][2]?noise.Model{
        .{ noise.estimate(a), noise.estimate(b) },
        .{ try noise.estimateMosaic(a), try noise.estimateMosaic(b) },
        .{ try noise.measure(a, pair.plain), try noise.measure(b, pair.bent) },
        .{ noise.estimateCamera(pair.plain, w, .{}), noise.estimateCamera(pair.bent, w, .rebuilt) },
    }) |models| {
        const plain = models[0].?.variance(@splat(0.7));
        const bent = models[1].?.variance(@splat(0.7));
        // A bent code adds a step of eight to noise of some 700 codes.
        for (plain, bent) |x, y| try t.expectApproxEqRel(x, y, 0.02);
    }
}

test "Colour Noise reads and writes light, on the processor and in Metal" {
    const w = 264;
    const pair = try Pair.init(w, 192);
    defer pair.deinit();
    var results: [4]?*raw.Prepared = @splat(null);
    defer for (results) |result| raw.sg_raw_release(result);
    for (0..4) |i| {
        var frame = pair.frame(i % 2 == 1);
        frame.chroma_calibration = try raw.colourCalibration(&frame);
        if (i >= 2) {
            if (!metal or !gpu.sg_metal_available()) break;
            frame.meter = try gpu.meterCamera(&frame.colour.buffer, frame.colour.storage, frame.colour.scale, w, 65535);
        }
        defer if (frame.colour.buffer) |buffer| buffer.release();
        try t.expectEqual(0, raw.sg_raw_colour(&frame, 60, 50, 50, &results[i]));
    }
    try same(results[0].?.colour.storage, results[1].?.colour.storage, 24);
    if (results[3] != null) {
        try same(results[2].?.colour.storage, results[3].?.colour.storage, 24);
        try same(results[0].?.colour.storage, results[3].?.colour.storage, 24);
    }
}

test "Fit averages light and leaves the noise of rebuilt sites out" {
    const w = 264;
    const h = 192;
    const pair = try Pair.init(w, h);
    defer pair.deinit();
    for (0..2) |device| {
        if (device == 1 and (!metal or !gpu.sg_metal_available())) break;
        // Second round: one site in nine far above white, at white before.
        for (0..2) |round| {
            if (round == 1) for (pair.plain, pair.bent, 0..) |*a, *b, i| if (i % 3 == 0 and i / w % 3 == 0) {
                a.* = @splat(.{ .stored = 65535 });
                b.* = @splat(Scale.rebuilt.close(4 * 65535));
            };
            var small: [2]?*raw.Prepared = @splat(null);
            defer for (small) |result| raw.sg_raw_release(result);
            for (&small, 0..) |*out, i| {
                var frame = pair.frame(i == 1);
                if (device == 1) frame.meter = try gpu.meterCamera(&frame.colour.buffer, frame.colour.storage, frame.colour.scale, w, 65535);
                defer if (frame.colour.buffer) |buffer| buffer.release();
                try t.expectEqual(0, raw.sg_raw_reduce(&frame, w / 3, h / 3, out));
                try t.expectEqual(i == 1, out.*.?.colour.scale.headroom() == 4);
            }
            const above: f32 = if (round == 1) 3 * 65535.0 / 9.0 else 0;
            for (small[0].?.colour.averages, small[1].?.colour.averages) |a, b| for (a, b) |x, y|
                try t.expectApproxEqAbs(x + above, y, 4);
            // The covariance sees rebuilt sites as white, as before.
            for (small[0].?.noise_curve.?.buckets, small[1].?.noise_curve.?.buckets) |a, b| if (round == 0) {
                try t.expectApproxEqAbs(a.count, b.count, 16);
            };
            var sums: [2]f64 = @splat(0);
            for (&sums, small) |*sum, frame| for (frame.?.noise_curve.?.buckets) |bucket| {
                for (@as([6]f64, bucket.cov)[0..3]) |v| sum.* += v;
            };
            try t.expectApproxEqRel(sums[0], sums[1], 0.02);
        }
        if (device == 0) {
            const fresh = try Pair.init(w, h);
            defer fresh.deinit();
            @memcpy(pair.plain, fresh.plain);
            @memcpy(pair.bent, fresh.bent);
        }
    }
}

test "Clone and Heal carry light between bright and dark sites" {
    const record = @import("spot_record.zig");
    const pair = try Pair.init(400, 240);
    defer pair.deinit();
    const json =
        \\{"version":1,"orientation":1,"original":[400,240],"spots":[
        \\{"id":"a","mode":"clone","target":[0.25,0.7],"source":[0.85,0.7],"size":0.06},
        \\{"id":"b","mode":"heal","target":[0.8,0.6],"source":[0.4,0.6],"size":0.05}]}
    ;
    var set: ?*record.Set = null;
    try t.expectEqual(0, record.sg_spots_read(json, json.len, null, 0, &set));
    defer record.sg_spots_release(set);
    var fixed: [2]?*raw.Prepared = @splat(null);
    defer for (fixed) |result| raw.sg_raw_release(result);
    for (&fixed, 0..) |*out, i| try t.expectEqual(0, raw.sg_raw_repair(&pair.frame(i == 1), set.?, null, out));
    try same(fixed[0].?.colour.storage, fixed[1].?.colour.storage, 24);
    const cloned = 168 * 400 + 100;
    try t.expect(!std.meta.eql(fixed[1].?.colour.storage[cloned], pair.bent[cloned]));
}

test "floors and black points come from light" {
    const w = 400;
    const pair = try Pair.init(w, 400);
    defer pair.deinit();
    // Nothing dark, so a floor read from codes stands out.
    var gen = std.Random.DefaultPrng.init(5);
    for (pair.plain, pair.bent) |*a, *b| for (a, b) |*x, *y| {
        const light: u16 = @intFromFloat(38000 + 27000 * @sqrt(gen.random().float(f64)));
        x.* = .{ .stored = light };
        y.* = Scale.rebuilt.close(light);
    };
    for ([_][2]f64{
        .{ try sdr.estimateBlack(allocator, pair.plain, .{}, w, neutral), try sdr.estimateBlack(allocator, pair.bent, .rebuilt, w, neutral) },
        .{ try sdr.estimateFloor(allocator, pair.plain, .{}, w, neutral, .noise), try sdr.estimateFloor(allocator, pair.bent, .rebuilt, w, neutral, .noise) },
        .{ try sdr.estimateFloor(allocator, pair.plain, .{}, w, neutral, .gr3_import), try sdr.estimateFloor(allocator, pair.bent, .rebuilt, w, neutral, .gr3_import) },
        .{ try sdr.pooledBlack(allocator, pair.plain, .{}, w, neutral), try sdr.pooledBlack(allocator, pair.bent, .rebuilt, w, neutral) },
    }) |floors| {
        try t.expect(floors[0] > 0.01);
        try t.expectApproxEqRel(floors[0], floors[1], 0.01);
    }
}

test "the picker, the profile and the preview open the frame" {
    const w = 264;
    const h = 192;
    const pair = try Pair.init(w, h);
    defer pair.deinit();
    var picked: [2]raw.Settings = @splat(.{});
    const plain = try allocator.alloc(sdr.Linear, w * h);
    defer allocator.free(plain);
    const bent = try allocator.alloc(sdr.Linear, w * h);
    defer allocator.free(bent);
    const both = [2][]sdr.Linear{ plain, bent };
    for (&picked, 0..) |*settings, i| {
        const frame = pair.frame(i == 1);
        try t.expectEqual(0, raw.sg_raw_pick_white(&frame, w - 90, h - 60, settings));
        try t.expectEqual(0, raw.sg_raw_profile_linear(&frame, 1, both[i].ptr, 3 * w * h, &.{ .exposure_ev = -1 }));
    }
    try t.expectApproxEqRel(picked[0].temperature, picked[1].temperature, 0.002);
    for (plain, bent) |a, b| for (a, b) |x, y| try t.expectApproxEqAbs(x, y, 5e-4);
    if (!metal or !gpu.sg_metal_available()) return;
    // At 100% and, with Colour Noise, through the same frame's section.
    for ([_]?@import("clean_mix.zig").Mix{ null, .{ .colour = 50 } }) |filter| {
        var shown: [2][64 * 48][4]u16 = undefined;
        for (&shown, 0..) |*out, i| {
            var frame = pair.frame(i == 1);
            if (filter != null) frame.chroma_calibration = try raw.colourCalibration(&frame);
            const live = gpu.sg_preview_region(&frame, .{ .x = w - 80, .y = h - 60, .width = 64, .height = 48 }) orelse return error.Metal;
            defer gpu.sg_preview_release(live);
            live.noise = filter;
            var seconds: f64 = undefined;
            const picture = gpu.sg_preview_render(live, &.{ .exposure_ev = -1 }, &seconds) orelse return error.Metal;
            @memcpy(out, picture[0..out.len]);
        }
        for (&shown[0], &shown[1]) |a, b| for (a, b) |x, y| try t.expect(@max(x, y) - @min(x, y) <= 48);
    }
    for (0..2) |i| {
        const frame = pair.frame(i == 1);
        try gpu.profileNative(&frame, .{ .exposure_ev = -1 }, both[i]);
    }
    for (plain, bent) |a, b| for (a, b) |x, y| try t.expectApproxEqAbs(x, y, 5e-4);
}

test "rebuilt highlights keep their colour where cut off ones fade to grey" {
    const w = 64;
    const h = 48;
    // A warm lamp at twice sensor white and white paper beside it.
    const lamp = @Vector(3, u32){ 78642, 131070, 57344 };
    const paper = @Vector(3, u32){ 52428, 104856, 65535 };
    // Clipped warm light far from both, which interpolation lifted a little.
    const warm = @Vector(3, u32){ 65535, 69000, 40960 };
    var sites: rebuilt.Sites = undefined;
    for (&sites, 0..) |*site, i| site.* = i % rebuilt.side < rebuilt.side / 2;
    var area: rebuilt.Area = undefined;
    area.around(&sites);
    var faded: [2][3]f32 = undefined;
    for ([_]Scale{ .{}, .rebuilt }) |scale| {
        const samples = try allocator.alloc(Camera, w * h);
        defer allocator.free(samples);
        for (samples, 0..) |*p, i| p.* = scale.closeRgb(@min(if (i / w < 4 and i % w >= w - 4) warm else if (i % w < w / 2) lamp else paper, @as(@Vector(3, u32), @splat(scale.limit()))));
        const frame = raw.Prepared{
            .model = .{ .a7iv = .compressed },
            .camera_profile = measured.a7iv,
            .colour = .{ .storage = samples, .scale = scale, .area = &area },
            .width = w,
            .height = h,
            .neutral = neutral,
            .baseline = 0,
            .input = .{ .built_in = true },
        };
        const picture = try allocator.alloc(sdr.Linear, w * h);
        defer allocator.free(picture);
        const settings = raw.Settings{ .exposure_ev = -1.5 };
        for (0..if (metal and gpu.sg_metal_available()) 2 else 1) |i| {
            if (i == 0) {
                try t.expectEqual(0, raw.sg_raw_profile_linear(&frame, 1, picture.ptr, 3 * w * h, &settings));
            } else try gpu.profileNative(&frame, settings, picture);
            const a = picture[h / 2 * w + 8];
            const b = picture[h / 2 * w + w - 8];
            const colour = 1 - @min(a[0], a[1], a[2]) / @max(a[0], a[1], a[2]);
            if (scale.headroom() == 1) try t.expect(colour < 0.01) else try t.expect(colour > 0.1);
            // It looks as it does in a photo without the lamp.
            const c = picture[2 * w + w - 2];
            if (scale.headroom() == 1) faded[i] = c else for (c, faded[i]) |v, before| try t.expectApproxEqAbs(before, v, 1e-4);
            try t.expectApproxEqAbs(1, @min(b[0], b[1], b[2]) / @max(b[0], b[1], b[2]), 0.01);
        }
    }
}

test "the eyedropper cuts and fades light where the whole photo does" {
    const w = 128;
    const h = 96;
    const size = 16;
    // A rebuilt lamp in one corner, clipped warm light nobody rebuilt in the
    // opposite one and grey light below white between them.
    const lamp = sdr.Linear{ 78642, 131070, 57344 };
    const grey = sdr.Linear{ 12000, 24000, 15000 };
    const warm = sdr.Linear{ 65535, 69000, 40960 };
    var sites: rebuilt.Sites = undefined;
    for (&sites, 0..) |*site, i| site.* = i % rebuilt.side < rebuilt.side / 4 and i / rebuilt.side < rebuilt.side / 4;
    var corner: rebuilt.Area = undefined;
    corner.around(&sites);
    const everywhere = rebuilt.Area{ .cells = @splat(255) };
    var light: [w * h]sdr.Linear = undefined;
    for (&light, 0..) |*p, i| p.* = if (i % w < w / 4 and i / w < h / 4) lamp else if (i % w >= 3 * w / 4 and i / w >= 3 * h / 4) warm else grey;
    const settings = raw.Settings{ .exposure_ev = -1.5 };
    // Where the same is true of the whole photo, its part needs no map.
    for ([_]*const rebuilt.Area{ &rebuilt.none, &everywhere, &corner }, 0..) |area, map| for ([_]@import("raw_rotation.zig").Rotation{ .none, .half }) |rotation| {
        const src = raw.Prepared{ .model = .{ .a7iv = .compressed }, .camera_profile = measured.a7iv, .input = .{ .built_in = true }, .reduced = true, .rotation = rotation, .width = w, .height = h, .neutral = neutral, .baseline = 0, .colour = .{ .averages = &light, .scale = .rebuilt, .area = area } };
        var whole: [w * h]sdr.Linear = undefined;
        try t.expectEqual(0, raw.sg_raw_profile_linear(&src, 1, &whole, 3 * w * h, &settings));
        for ([_][2]usize{ .{ 4, 4 }, .{ 50, 30 }, .{ 108, 76 } }) |place| {
            const x, const y = place;
            const sides = [4]f64{ @as(f64, @floatFromInt(x)) / w, @as(f64, @floatFromInt(y)) / h, @as(f64, @floatFromInt(x + size)) / w, @as(f64, @floatFromInt(y + size)) / h };
            var spot: ?*raw.Prepared = null;
            var got: [2]usize = undefined;
            try t.expectEqual(0, @import("raw_meter.zig").sg_raw_meter_area(&src, &.{}, &sides, &spot, &got));
            defer raw.sg_raw_release(spot);
            try t.expectEqual([2]usize{ size, size }, got);
            var picture: [size * size]sdr.Linear = undefined;
            try t.expectEqual(0, raw.sg_raw_profile_linear(spot.?, 1, &picture, 3 * picture.len, &settings));
            for (picture, 0..) |p, i| for (whole[(y + i / size) * w + x + i % size], p) |a, b| {
                errdefer std.debug.print("map {d}, {t}, at {d},{d}: {any} in the photo, {any} under the eyedropper\n", .{ map, rotation, x, y, whole[(y + i / size) * w + x + i % size], p });
                try t.expectApproxEqAbs(a, b, 1e-4);
            };
        }
    };
}

test "a rebuilt lamp keeps its light at Exposure -2 in Fit, a section and export" {
    if (!metal or !gpu.sg_metal_available()) return error.SkipZigTest;
    const region = @import("region.zig");
    const w = 128;
    const h = 384;
    const samples = try allocator.alloc(Camera, w * h + 1);
    defer allocator.free(samples);
    // The same codes on both sides. Only the map says where light above
    // white is real. Turn the lamp into the second export band.
    @memset(samples, Scale.rebuilt.closeRgb(.{ 78642, 131070, 57344 }));
    var area = rebuilt.Area{};
    for (&area.cells, 0..) |*cell, i| {
        if (i % rebuilt.side >= 96 and i / rebuilt.side >= 64) cell.* = 255;
    }
    const frame = raw.Prepared{
        .model = .{ .a7iv = .compressed },
        .camera_profile = measured.a7iv,
        .colour = .{ .storage = samples[0 .. w * h], .scale = .rebuilt, .area = &area },
        .width = w,
        .height = h,
        .rotation = .right,
        .neutral = neutral,
        .baseline = 0,
        .input = .{ .built_in = true },
    };
    const settings = raw.Settings{ .exposure_ev = -2 };
    const cpu = try allocator.alloc(sdr.Linear, w * h);
    defer allocator.free(cpu);
    try t.expectEqual(0, raw.sg_raw_profile_linear(&frame, 1, cpu.ptr, cpu.len * 3, &settings));
    var reduced: ?*raw.Prepared = null;
    try t.expectEqual(0, raw.sg_raw_reduce(&frame, w, h, &reduced));
    defer raw.sg_raw_release(reduced);
    var input: [*]f32 = undefined;
    const fit = gpu.sg_preview_prepare(w, h, h, &.{ .frame = reduced }, &input) orelse return error.Metal;
    defer gpu.sg_preview_release(fit);
    var seconds: f64 = undefined;
    const whole = gpu.sg_preview_render(fit, &settings, &seconds) orelse return error.Metal;
    const output = try allocator.alloc([4]u16, w * h);
    defer allocator.free(output);
    try t.expect(gpu.nativeAvailable(&frame));
    try t.expectEqual(0, raw.sg_raw_profile(&frame, 1, output.ptr, w, h, &settings));
    const rect = region.Rect{ .x = 24, .y = 272, .width = 64, .height = 48 };
    var patch: [rect.width * rect.height][4]u16 = undefined;
    // Shift by one identical sample to exercise the CPU section on a Mac.
    var offset = frame;
    offset.colour.storage = samples[1..];
    var portable: @TypeOf(patch) = undefined;
    try t.expect(!gpu.nativeAvailable(&offset));
    try t.expectEqual(0, region.sg_native_region(&offset, &settings, null, null, w, h, rect, &portable, null, null));
    try t.expectEqual(0, region.sg_native_region(&frame, &settings, null, null, w, h, rect, &patch, null, null));
    const live = gpu.sg_preview_region(&frame, rect) orelse return error.Metal;
    defer gpu.sg_preview_release(live);
    const drag = gpu.sg_preview_render(live, &settings, &seconds) orelse return error.Metal;
    const full = region.Rect{ .width = w, .height = h };
    const views = [_][]const [4]u16{ whole[0 .. w * h], output, &patch, drag[0..patch.len], &portable };
    var most: [views.len]u16 = @splat(0);
    for (views, [_]region.Rect{ full, full, rect, rect, rect }, &most) |view, r, *diff| {
        for (view, 0..) |pixel, i| {
            const expected = cpu[(r.y + i / r.width) * w + r.x + i % r.width];
            for (pixel, sdr.deliveryCodes(expected, true)) |a, b| diff.* = @max(diff.*, @max(a, b) - @min(a, b));
        }
    }
    std.debug.print("maximum 16-bit error (Fit, export, section, drag, CPU section) {any} ", .{most});
    for (most) |diff| try t.expect(diff <= 1);
}

test "a saved preview keeps light above white, its scale and where it was rebuilt" {
    const file = @import("raw_preview_file.zig");
    const averages = try allocator.alloc(sdr.Linear, 2048 * 2);
    defer allocator.free(averages);
    for (averages, 0..) |*pixel, i| pixel.* = .{ @floatFromInt(64 * i), @floatFromInt(4 * 65535 - 64 * i), 0 };
    var area = rebuilt.Area{};
    for (&area.cells, 0..) |*v, i| v.* = @truncate(7 * i);
    var frame = raw.Prepared{ .model = .zr, .input = .{ .built_in = true }, .reduced = true, .width = 2048, .height = 2, .neutral = neutral, .baseline = 0, .colour = .{ .averages = averages, .scale = .rebuilt, .area = &area } };
    const bytes = try allocator.alloc(u8, file.sg_raw_store(&frame, 4096, 4, null, 0));
    defer allocator.free(bytes);
    try t.expectEqual(bytes.len, file.sg_raw_store(&frame, 4096, 4, bytes.ptr, bytes.len));
    var dims: [4]usize = undefined;
    const stored = file.sg_raw_restore(bytes.ptr, bytes.len, &dims) orelse return error.InvalidFrame;
    defer raw.sg_raw_release(stored);
    try t.expectEqual(Scale.rebuilt, stored.colour.scale);
    try t.expectEqual(area, stored.colour.area.*);
    for (averages, stored.colour.averages) |a, b| for (a, b) |x, y| try t.expectApproxEqAbs(x, y, 16);
}

test "reference profiles refuse a frame with rebuilt highlights" {
    const pair = try Pair.init(16, 16);
    defer pair.deinit();
    var out: [256][4]u16 = undefined;
    const profile: [8]u8 = @splat(0);
    try t.expectEqual(4, raw.sg_raw_render(&pair.frame(false), &profile, 8, &out, 16, 16, 2048, 128, null, 0, null, 0, &.{}));
    try t.expectEqual(8, raw.sg_raw_render(&pair.frame(true), &profile, 8, &out, 16, 16, 2048, 128, null, 0, null, 0, &.{}));
}
