//! A photo with Noise has two camera frames, one from the untouched mosaic
//! and one from the cleaned. These are the checks on the second and on
//! everyone who reads both.
const std = @import("std");
const t = std.testing;
const raw = @import("raw_develop.zig");
const sample = @import("sample.zig");
const Noisy = @import("raw_fixtures.zig").Noisy;
const gpu = @import("preview.zig");
const d = @import("develop.zig");
const masks = @import("masks.zig");
const clean_mix = @import("clean_mix.zig");
const Mix = clean_mix.Mix;
const Camera = sample.Camera;
const w = Noisy.w;
const h = Noisy.h;

fn prepare(data: []const u8) !*raw.Prepared {
    return open(data, false);
}

fn open(data: []const u8, keeps_sensor: bool) !*raw.Prepared {
    var frame: ?*raw.Prepared = null;
    var size: [2]usize = undefined;
    try t.expectEqual(0, raw.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true, .keeps_sensor = keeps_sensor }, &frame, &size[0], &size[1]));
    return frame.?;
}

fn clean(frame: *raw.Prepared, data: []const u8) !*raw.Prepared {
    var pair: ?*raw.Prepared = null;
    try t.expectEqual(0, raw.sg_raw_clean(frame, data.ptr, data.len, null, &pair));
    return pair.?;
}

/// The mean error against the light of the scene, away from the lamp and
/// the edges. The sample's own colour is the one that was measured.
fn distance(photo: *const Noisy, frame: *const raw.Prepared, samples: []const sample.Camera) f64 {
    var sum: f64 = 0;
    var count: f64 = 0;
    for (8..Noisy.h - 8) |y| for (8..108) |x| {
        if (y > Noisy.h / 2 - 8 and y < Noisy.h / 2 + 8 or y < Noisy.h / 2 and x % 24 < 4 or y < Noisy.h / 2 and x % 24 > 19) continue;
        const i = y * Noisy.w + x;
        const c = x % 2 + y % 2;
        const light = @as(f64, @floatFromInt(frame.colour.scale.open(samples[i][c]))) / 65535;
        sum += (light - photo.truth[i]) * (light - photo.truth[i]);
        count += 1;
    };
    return @sqrt(sum / count);
}

test "the cleaned frame keeps its noise calibration when the original greens change" {
    const dng = @import("dng_warp.zig");
    for ([_][2]u32{ .{ 0, w | h << 16 }, .{ 2, 96 | 80 << 16 }, .{ 1, 96 | 80 << 16 }, .{ 0, 16 | 16 << 16 } }) |crop| {
        const photo = try Noisy.init(false);
        defer photo.deinit();
        const data = &photo.bytes;
        const at = 10 + 12 * @as(usize, data[8]);
        dng.field(data, at, .little, 50719, 3, 2, crop[0]);
        dng.field(data, at + 12, .little, 50720, 3, 2, crop[1]);
        data[8] += 2;
        const frame = try prepare(&photo.bytes);
        defer raw.sg_raw_release(frame);
        const pair = try clean(frame, &photo.bytes);
        defer raw.sg_raw_release(pair);
        // Without a NoiseProfile the camera estimate samples measured sites.
        // The reference decode keeps them all, including the noisy greens.
        const reference = try @import("dng_reader.zig").prepare(try dng.Ifd.root(&photo.bytes), null);
        defer std.heap.page_allocator.free(reference.colour.storage);
        try t.expectEqual(reference.noise, pair.noise);
    }
}

test "a second decode gives the cleaned frame, in the codes of the first" {
    for ([_]bool{ false, true }) |lamp| {
        const photo = try Noisy.init(lamp);
        defer photo.deinit();
        const frame = try prepare(&photo.bytes);
        defer raw.sg_raw_release(frame);
        try t.expectEqual(if (lamp) @as(u32, 4) else 1, frame.colour.scale.headroom());
        const before = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(frame.colour.storage));
        const pair = try clean(frame, &photo.bytes);
        defer raw.sg_raw_release(pair);
        try t.expectEqual(before, std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(frame.colour.storage)));
        try t.expectEqual(frame.colour.scale, pair.colour.scale);
        try t.expect(distance(photo, frame, pair.colour.storage) < 0.45 * distance(photo, frame, frame.colour.storage));
        if (!lamp) continue;
        // The middle of the lamp is rebuilt light in both, just as bright
        // and quieter in the cleaned one.
        for (0..3) |c| {
            var mean: [2]f64 = undefined;
            var unrest: [2]f64 = undefined;
            for ([_]*const raw.Prepared{ frame, pair }, &mean, &unrest) |one, *m, *u| {
                var sum: f64 = 0;
                var squares: f64 = 0;
                for (118..132) |y| for (128..152) |x| {
                    const light: f64 = @floatFromInt(one.colour.scale.open(one.colour.storage[y * Noisy.w + x][c]));
                    sum += light;
                    squares += light * light;
                };
                m.* = sum / (14 * 24);
                u.* = @sqrt(squares / (14 * 24) - m.* * m.*);
            }
            try t.expectApproxEqRel(mean[0], mean[1], 0.005);
            try t.expect(unrest[1] < 0.5 * unrest[0]);
        }
    }
}

test "a frame that kept its sensor is cleaned without unpacking the file again" {
    const photo = try Noisy.init(true);
    defer photo.deinit();
    const plain = try prepare(&photo.bytes);
    defer raw.sg_raw_release(plain);
    const expected = try clean(plain, &photo.bytes);
    defer raw.sg_raw_release(expected);
    const frame = try open(&photo.bytes, true);
    defer raw.sg_raw_release(frame);
    try t.expectEqualSlices(Camera, plain.colour.storage, frame.colour.storage);
    var small: ?*raw.Prepared = null;
    try t.expectEqual(0, raw.sg_raw_reduce(frame, w / 2, h / 2, &small));
    defer raw.sg_raw_release(small);
    const wide = try raw.joined(small.?, w / 2, h / 2, w, 1);
    defer raw.sg_raw_release(wide);
    // Only the frame itself may free them.
    for ([_]*raw.Prepared{ small.?, wide }) |copy| try t.expectEqual(0, copy.sensor.len);
    // Nobody reads the samples in the file any more.
    @memset(photo.bytes[photo.bytes.len - 2 * w * h ..], 0);
    const pair = try clean(frame, &photo.bytes);
    defer raw.sg_raw_release(pair);
    try t.expectEqualSlices(Camera, expected.colour.storage, pair.colour.storage);
    try t.expectEqual(0, frame.sensor.len);
}

test "hot pixels alone give both frames the same plain scale" {
    const photo = try Noisy.init(false);
    defer photo.deinit();
    // Lone sites at white, far enough apart to be defects and no lamp.
    for ([_][2]usize{ .{ 30, 100 }, .{ 77, 121 }, .{ 141, 94 }, .{ 160, 131 } }) |at|
        std.mem.writeInt(u16, photo.bytes[photo.bytes.len - 2 * w * h + 2 * (at[1] * w + at[0]) ..][0..2], Noisy.white, .little);
    const frame = try prepare(&photo.bytes);
    defer raw.sg_raw_release(frame);
    try t.expectEqual(@as(u32, 1), frame.colour.scale.headroom());
    const pair = try clean(frame, &photo.bytes);
    defer raw.sg_raw_release(pair);
    try t.expectEqual(frame.colour.scale, pair.colour.scale);
    try t.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(frame.colour.storage), std.mem.sliceAsBytes(pair.colour.storage)));
}

test "a photo with a guessed white is cleaned too, and its lamp stays white" {
    const photo = try Noisy.init(true);
    defer photo.deinit();
    const stored = std.mem.bytesAsSlice(u16, photo.bytes[photo.bytes.len - 2 * w * h ..]);
    const samples = try t.allocator.dupe(u16, @alignCast(stored));
    defer t.allocator.free(samples);
    var request = @import("clean.zig").Request{ .body = .dng, .iso = 800, .noise = Noisy.model };
    var grid = @import("raw_shadows.zig").Grid{ .guessed_white = true, .cleaning = &request };
    const mosaic = try @import("mosaic.zig").Mosaic.init(t.allocator, samples, w, h, Noisy.black, Noisy.white, .{ 0.5, 1, 0.67 }, &grid);
    try t.expect(request.done);
    try t.expectEqual(sample.Scale{}, mosaic.scale);
    try t.expectEqual(Noisy.white, stored[125 * w + 140]);
    try t.expect(samples[125 * w + 140] > Noisy.white - 8);
    try t.expect(!std.mem.eql(u16, @alignCast(stored), samples));
}

test "a photo without a Bayer mosaic has no second frame" {
    var frame = raw.Prepared{ .model = .raf, .width = 8, .height = 8, .neutral = @splat(1), .baseline = 0, .input = .{ .built_in = true } };
    var pair: ?*raw.Prepared = null;
    try t.expectEqual(0, raw.sg_raw_clean(&frame, "", 0, null, &pair));
    try t.expectEqual(null, pair);
}

// One photo and its cleaned frame, turned or not, on the processor or in Metal.
const Pair = struct {
    photo: *Noisy,
    frame: *raw.Prepared,
    quiet: *raw.Prepared,

    fn init(metal: bool, rotation: @import("raw_rotation.zig").Rotation) !Pair {
        const photo = try Noisy.init(true);
        errdefer photo.deinit();
        const frame = try prepare(&photo.bytes);
        errdefer raw.sg_raw_release(frame);
        frame.chroma_calibration = try raw.colourCalibration(frame);
        const quiet = try clean(frame, &photo.bytes);
        for ([_]*raw.Prepared{ frame, quiet }) |one| {
            one.rotation = rotation;
            one.width, one.height = rotation.size(w, h);
            if (metal) _ = try gpu.meterCamera(&one.colour.buffer, one.colour.storage, one.colour.scale, w, 65535);
        }
        return .{ .photo = photo, .frame = frame, .quiet = quiet };
    }

    fn deinit(self: Pair) void {
        raw.sg_raw_release(self.quiet);
        raw.sg_raw_release(self.frame);
        self.photo.deinit();
    }

    /// As the app does it at rest.
    fn whole(self: Pair, mix: Mix) !*raw.Prepared {
        var out: ?*raw.Prepared = null;
        try t.expectEqual(0, raw.sg_raw_colour(self.frame, mix.colour, mix.detail, mix.smoothness, &out));
        errdefer raw.sg_raw_release(out);
        try t.expectEqual(0, raw.sg_raw_mix(out.?, &mix));
        return out.?;
    }
};

test "Colour Noise keeps dark colours of the cleaned frame at a very high ISO" {
    // Black, and a strong red whose blue is as dark as the noise.
    for (metals()) |metal| for ([_]bool{ false, true }) |cells| for ([_][3]f64{ @splat(600), .{ 6000, 1700, 1200 } }) |light| {
        var pair = try Pair.init(metal, .none);
        defer pair.deinit();
        // Read noise of 1,300 codes cuts far more off red than off green.
        const cal = pair.frame.chroma_calibration.?;
        const shadow = @import("raw_shadows.zig");
        var noisy = @import("raw_chroma.zig").Calibration.init(.{ .a = @splat(1e-3), .b = @splat(4e-4) }, cal.weights, pair.frame.neutral, 102400).?;
        if (cells) {
            // Most cameras bring shadow cells. None of these corrects anything.
            var table: @TypeOf(noisy).Table = undefined;
            const grid = try std.heap.page_allocator.alloc(shadow.Cell, shadow.header + shadow.extent(w) * shadow.extent(h));
            @memset(grid, @splat(0));
            @memcpy(std.mem.sliceAsBytes(grid[0..shadow.header]), noisy.table(&table));
            noisy.shadows = grid;
        }
        std.heap.page_allocator.free(cal.shadows);
        pair.frame.chroma_calibration = noisy;
        raw.sg_raw_release(pair.quiet);
        pair.quiet = try clean(pair.frame, &pair.photo.bytes);
        // The cleaned mosaic knows its mean, whatever the untouched one lost.
        const scale = pair.frame.colour.scale;
        var dark: Camera = undefined;
        for (0..3) |c| dark[c] = scale.round(@floatCast(light[c] * pair.frame.neutral[c]));
        @memset(pair.quiet.colour.storage, dark);
        @memset(pair.frame.colour.storage, @splat(.{ .stored = 0 }));
        if (metal) for ([_]*raw.Prepared{ pair.frame, pair.quiet }) |one| {
            _ = try gpu.meterCamera(&one.colour.buffer, one.colour.storage, one.colour.scale, w, 65535);
        };
        const mixed = try pair.whole(.{ .clean = pair.quiet, .amount = 100, .colour = 25 });
        defer raw.sg_raw_release(mixed);
        const left = 1 - clean_mix.shares[4];
        for (mixed.colour.storage[h / 2 * w + w / 2], dark) |v, truth|
            try t.expectApproxEqRel(left * left * @as(f64, @floatFromInt(scale.open(truth))), @as(f64, @floatFromInt(scale.open(v))), 0.02);
    };
}

fn metals() []const bool {
    return if (@import("builtin").os.tag == .macos and gpu.sg_metal_available()) &.{ false, true } else &.{false};
}

fn half(start: f32, end: f32) masks.Component {
    return .{ .shape = .{ .linear = .{ .start = .{ start, 0 }, .end = .{ end, 0 } } } };
}

test "Noise 0 keeps every code, and a mask leaves those outside it alone" {
    for (metals()) |metal| for ([_]@import("raw_rotation.zig").Rotation{ .none, .right, .half }) |rotation| {
        const pair = try Pair.init(metal, rotation);
        defer pair.deinit();
        const plain = try pair.whole(.{ .clean = pair.quiet });
        defer raw.sg_raw_release(plain);
        try t.expectEqualSlices(Camera, pair.frame.colour.storage, plain.colour.storage);
        // Full Noise up to 40% of the way across the upright photo, none from 60% on.
        var set = try masks.Set.init(&.{.{ .components = &.{half(0.4, 0.6)}, .edits = .{ .noise = 50 } }});
        defer set.deinit();
        const local = try pair.whole(.{ .clean = pair.quiet, .masks = &set });
        defer raw.sg_raw_release(local);
        const all = try pair.whole(.{ .clean = pair.quiet, .amount = 50 });
        defer raw.sg_raw_release(all);
        try t.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(all.colour.storage), std.mem.sliceAsBytes(plain.colour.storage)));
        for (0..local.height) |y| for (0..local.width) |x| {
            const i = local.sensorIndex(x, y);
            if (5 * x + 5 < 2 * local.width) try t.expectEqual(all.colour.storage[i], local.colour.storage[i]);
            if (5 * x > 3 * local.width) try t.expectEqual(plain.colour.storage[i], local.colour.storage[i]);
        };
        // A negative mask takes it back exactly where the two overlap fully.
        var both = try masks.Set.init(&.{.{ .components = &.{half(0.4, 0.6)}, .edits = .{ .noise = -50 } }});
        defer both.deinit();
        const back = try pair.whole(.{ .clean = pair.quiet, .amount = 50, .masks = &both });
        defer raw.sg_raw_release(back);
        for (0..back.height) |y| for (0..back.width) |x| {
            const i = back.sensorIndex(x, y);
            if (5 * x + 5 < 2 * back.width) try t.expectEqual(plain.colour.storage[i], back.colour.storage[i]);
            if (5 * x > 3 * back.width) try t.expectEqual(all.colour.storage[i], back.colour.storage[i]);
        };
    };
}

test "Metal mixes like the processor, with Colour Noise and on a section" {
    if (metals().len < 2) return error.SkipZigTest;
    var results: [2]*raw.Prepared = undefined;
    var pairs: [2]Pair = undefined;
    var set = try masks.Set.init(&.{.{ .components = &.{half(0.2, 0.7)}, .edits = .{ .noise = 60 } }});
    defer set.deinit();
    for (&pairs, &results, [_]bool{ false, true }) |*pair, *result, metal| {
        pair.* = try Pair.init(metal, .right);
        result.* = try pair.whole(.{ .clean = pair.quiet, .amount = 20, .masks = &set, .colour = 25 });
    }
    defer for (pairs, results) |pair, result| {
        raw.sg_raw_release(result);
        pair.deinit();
    };
    const scale = results[0].colour.scale;
    for (results[0].colour.storage, results[1].colour.storage) |a, b| {
        for ([3]u32{ 0, 1, 2 }) |c| {
            const x: f32 = @floatFromInt(scale.open(a[c]));
            try t.expectApproxEqAbs(x, @as(f32, @floatFromInt(scale.open(b[c]))), if (x > 37000) @as(f32, 24) else 3);
        }
    }
    // One corner alone, from the same sensor rows, gives the same codes.
    const pair = pairs[1];
    const area = Mix.Area{ .x = 104, .y = 88, .w = 80, .h = 64 };
    var full: ?*raw.Prepared = null;
    try t.expectEqual(0, raw.sg_raw_colour(pair.frame, 0, 50, 50, &full));
    defer raw.sg_raw_release(full);
    const part = try std.heap.page_allocator.alloc(Camera, area.w * area.h);
    defer std.heap.page_allocator.free(part);
    for (0..area.h) |y| @memcpy(part[y * area.w ..][0..area.w], pair.frame.colour.storage[(y + area.y) * w + area.x ..][0..area.w]);
    const mix = Mix{ .clean = pair.quiet, .amount = 20, .masks = &set };
    try mix.into(std.heap.page_allocator, pair.frame.*, part, area);
    try t.expectEqual(0, raw.sg_raw_mix(full.?, &mix));
    for (0..area.h) |y| try t.expectEqualSlices(Camera, full.?.colour.storage[(y + area.y) * w + area.x ..][0..area.w], part[y * area.w ..][0..area.w]);
}

test "three reduced stages give every setting of Noise that the whole frame gives" {
    for (metals()) |metal| {
        const pair = try Pair.init(metal, .right);
        defer pair.deinit();
        const cols = pair.frame.width / 4;
        const rows = pair.frame.height / 4;
        var held: ?*raw.Prepared = null;
        try t.expectEqual(0, raw.sg_raw_reduce_stages(pair.frame, cols, rows, &.{ .clean = pair.quiet, .colour = 25 }, &held));
        defer raw.sg_raw_release(held);
        for ([_]f32{ 0, 1, 15, 25, 40, 75, 100 }) |amount| {
            const full = try pair.whole(.{ .clean = pair.quiet, .amount = amount, .colour = 25 });
            defer raw.sg_raw_release(full);
            var small: ?*raw.Prepared = null;
            try t.expectEqual(0, raw.sg_raw_reduce(full, cols, rows, &small));
            defer raw.sg_raw_release(small);
            var stage: ?*raw.Prepared = null;
            try t.expectEqual(0, raw.sg_raw_stage(held.?, amount, null, &stage));
            defer raw.sg_raw_release(stage);
            const other = try t.allocator.alloc([3]f32, cols * rows);
            defer t.allocator.free(other);
            if (metal) try gpu.mixStages(held.?.stages.?, held.?.*, amount, null, other) else @memcpy(other, stage.?.colour.averages);
            for (small.?.colour.averages, stage.?.colour.averages, other) |a, b, c| for (a, b, c) |x, y, z| {
                // Each site was rounded, in steps of eight where codes bend.
                // A brighter mean can hold such sites.
                try t.expectApproxEqAbs(x, y, if (x > 16000) @as(f32, 8) else 1.5);
                try t.expectApproxEqAbs(y, z, 0.05 + y * 1e-6);
            };
        }
    }
}

test "Metal makes the three stages in one go, with the bytes of three frames" {
    if (metals().len < 2) return error.SkipZigTest;
    for ([_]@import("raw_rotation.zig").Rotation{ .none, .right, .half }) |rotation| for ([_]f32{ 0, 25, 70 }) |colour| {
        const pair = try Pair.init(true, rotation);
        defer pair.deinit();
        // A third, to the nearest pixel, so that outputs share sites.
        const cols = (pair.frame.width + 1) / 3;
        const rows = (pair.frame.height + 1) / 3;
        var held: ?*raw.Prepared = null;
        try t.expectEqual(0, raw.sg_raw_reduce_stages(pair.frame, cols, rows, &.{ .clean = pair.quiet, .amount = 40, .colour = colour }, &held));
        defer raw.sg_raw_release(held);
        const middle = try pair.whole(.{ .clean = pair.quiet, .amount = clean_mix.Stages.middle, .colour = colour });
        defer raw.sg_raw_release(middle);
        // Without Colour Noise it has lost the buffer that keeps it in Metal.
        if (middle.colour.buffer == null) _ = try gpu.meterCamera(&middle.colour.buffer, middle.colour.storage, middle.colour.scale, w, 65535);
        for ([_]*const raw.Prepared{ pair.frame, middle, pair.quiet }, 0..) |frame, stage| {
            var one: ?*raw.Prepared = null;
            try t.expectEqual(0, if (stage == 1) raw.sg_raw_reduce(frame, cols, rows, &one) else raw.colourReduce(frame, cols, rows, .{ .chroma = colour }, &one));
            defer raw.sg_raw_release(one);
            const expected = std.mem.sliceAsBytes(one.?.colour.averages);
            errdefer std.debug.print("{t}, Colour Noise {d}, stage {d}\n", .{ rotation, colour, stage });
            try t.expectEqualSlices(u8, expected, std.mem.sliceAsBytes(held.?.stages.?.averages[stage * cols * rows ..][0 .. cols * rows]));
            if (stage == 0) try t.expectEqualSlices(u8, expected, std.mem.sliceAsBytes(held.?.colour.averages));
            if (one.?.noise_curve) |curve| try t.expectEqual(curve.*, held.?.stages.?.curves[stage]);
        }
    };
}

test "a mask's Noise has its own key" {
    const base = masks.Mask{ .name = "Sky", .components = &.{half(0.2, 0.7)}, .edits = .{ .noise = 40, .exposure = 1 } };
    var other = base;
    other.edits.exposure = -1;
    other.name = "Ground";
    var moved = base;
    moved.components = &.{half(0.2, 0.71)};
    var weaker = base;
    weaker.amount = 50;
    var none = base;
    none.edits.noise = 0;
    var less = base;
    less.edits.noise = -40;
    var keys: [6]u64 = undefined;
    for (&keys, [_]masks.Mask{ base, other, moved, weaker, none, less }) |*key, mask| {
        var set = try masks.Set.init(&.{ mask, none });
        defer set.deinit();
        key.* = @import("mask_record.zig").sg_masks_noise(&set, 0);
        if (mask.edits.noise < 0) try t.expect(@import("mask_record.zig").sg_masks_noise(&set, 10) != 0);
    }
    try t.expectEqual(keys[0], keys[1]);
    try t.expect(keys[0] != keys[2] and keys[0] != keys[3] and keys[0] != 0);
    try t.expectEqualSlices(u64, &.{ 0, 0 }, keys[4..]);
}

test "a section follows every step of Noise and its masks like a fresh draw" {
    if (metals().len < 2) return error.SkipZigTest;
    const pair = try Pair.init(true, .right);
    defer pair.deinit();
    const rest = try pair.whole(.{ .clean = pair.quiet, .amount = 30, .colour = 25 });
    defer raw.sg_raw_release(rest);
    const rect = @import("region.zig").Rect{ .x = 40, .y = 52, .width = 72, .height = 60 };
    const live = gpu.sg_preview_region(rest, rect) orelse return error.Metal;
    defer gpu.sg_preview_release(live);
    const Step = struct { noise: f32 = 30, mask: f32 = 40, at: f32 = 0.5, less: f32 = 0, rest: bool = false };
    const steps = [_]Step{
        .{ .mask = 0, .rest = true }, .{ .noise = 0, .mask = 0 },  .{ .mask = 0, .rest = true }, .{},
        .{ .at = 0.6 },               .{ .at = 0.6, .less = -70 }, .{ .at = 0.4, .less = -70 },  .{ .at = 0.6 },
        .{ .mask = 0, .rest = true }, .{ .noise = 80, .mask = 0 }, .{ .noise = 0, .mask = 0 },
    };
    var before: ?[72 * 60][4]u16 = null;
    for (steps) |step| {
        const list = [_]masks.Mask{
            .{ .components = &.{half(step.at - 0.1, step.at + 0.1)}, .edits = .{ .noise = step.mask } },
            .{ .components = &.{half(step.at, step.at + 0.2)}, .edits = .{ .noise = step.less } },
        };
        var set = try masks.Set.init(&list);
        defer set.deinit();
        const mix = Mix{ .clean = pair.quiet, .amount = step.noise, .masks = &set, .colour = 25 };
        const settled = try pair.whole(mix);
        defer raw.sg_raw_release(settled);
        const fresh = gpu.sg_preview_region(settled, rect) orelse return error.Metal;
        defer gpu.sg_preview_release(fresh);
        var seconds: f64 = undefined;
        // Sharpening keeps the colour of the section for the next draw. The
        // fresh one knows no masks, so none may filter a second time.
        const plain = d.Settings{ .sharpen = 60 };
        const expected = gpu.sg_preview_render(fresh, &.{ .develop = &plain }, &seconds) orelse return error.Metal;
        const edits = d.Settings{ .sharpen = 60, .masks = &set, .noise_done = true };
        try t.expect(gpu.sg_preview_local(&edits));
        const actual = gpu.sectionWith(live, &.{ .develop = &edits }, if (step.rest) null else &mix) orelse return error.Metal;
        try t.expectEqualSlices([4]u16, expected[0 .. 72 * 60], actual[0 .. 72 * 60]);
        if (before) |last| try t.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(&last), std.mem.sliceAsBytes(actual[0 .. 72 * 60])));
        before = actual[0 .. 72 * 60].*;
    }
}

test "Noise moves under Texture, Highlights and Clarity at 100%, and comes back" {
    if (metals().len < 2) return error.SkipZigTest;
    const region = @import("region.zig");
    const pair = try Pair.init(true, .right);
    defer pair.deinit();
    const rest = try pair.whole(.{ .clean = pair.quiet, .amount = 30, .colour = 25 });
    defer raw.sg_raw_release(rest);
    const rect = region.Rect{ .x = 40, .y = 52, .width = 72, .height = 60 };
    // Texture reads near pixels only, so nothing but rounding is left. Highlights and
    // Clarity also read fields of the whole photo, which wait for the end of the drag.
    for ([_]struct { edits: d.Settings, most: u16 }{
        .{ .edits = .{ .texture = 50, .sharpen = 40, .noise_done = true }, .most = 1 },
        .{ .edits = .{ .highlights = -60, .clarity = 40, .noise_done = true }, .most = 1600 },
    }) |case| {
        const options = raw.Settings{ .develop = &case.edits };
        const guides = region.sg_guides_prepare(rest, &options, rect, true) orelse return error.NoGuides;
        defer region.sg_guides_release(guides);
        var start: [72 * 60][4]u16 = undefined;
        @memcpy(&start, try guides.drawLive(options, null, null, null));
        for ([_]f32{ 80, 0, 30 }) |amount| {
            const mix = Mix{ .clean = pair.quiet, .amount = amount, .colour = 25 };
            const settled = try pair.whole(mix);
            defer raw.sg_raw_release(settled);
            const fresh = region.sg_guides_prepare(settled, &options, rect, true) orelse return error.NoGuides;
            defer region.sg_guides_release(fresh);
            const expected = try fresh.drawLive(options, null, null, null);
            const actual = try guides.drawLive(options, null, &mix, null);
            var most: u16 = 0;
            var moved: u16 = 0;
            for (expected, actual, start) |a, b, c| for (0..3) |i| {
                most = @max(most, @max(a[i], b[i]) - @min(a[i], b[i]));
                moved = @max(moved, @max(c[i], b[i]) - @min(c[i], b[i]));
            };
            if (most > case.most) std.debug.print("Noise {d}: off by {d}, moved by {d}\n", .{ amount, most, moved });
            try t.expect(most <= case.most);
            if (amount != 30) try t.expect(moved > 3 * most and moved > 3000);
        }
        // At rest the guides belong to their own frame again.
        const actual = try guides.drawLive(options, null, null, null);
        for (start, actual) |a, b| for (0..3) |i| try t.expect(@max(a[i], b[i]) - @min(a[i], b[i]) <= 1);
    }
}

test "Noise in the camera frame isn't filtered a second time on the processor" {
    var pixels: [64 * 48 * 3]f32 = undefined;
    for (&pixels, 0..) |*v, i| v.* = 0.3 + 0.1 * @as(f32, @floatFromInt(i * 37 % 29)) / 29;
    var other = pixels;
    var set = try masks.Set.init(&.{.{ .components = &.{half(0.4, 0.6)}, .edits = .{ .noise = 50 } }});
    defer set.deinit();
    var picture = d.Picture{ .pixels = &other, .width = 64, .height = 48, .full_long_edge = 64 };
    try d.apply(&picture, .{ .masks = &set, .noise_done = true }, t.allocator);
    try t.expectEqualSlices(f32, &pixels, &other);
    try d.apply(&picture, .{ .masks = &set }, t.allocator);
    try t.expect(!std.mem.eql(f32, &pixels, &other));
}

test "unmasked sharpening follows a change of Noise from 30 to 60 at 100%" {
    if (metals().len < 2) return error.SkipZigTest;
    const pair = try Pair.init(true, .right);
    defer pair.deinit();
    const rest = try pair.whole(.{ .clean = pair.quiet, .amount = 30, .colour = 25 });
    defer raw.sg_raw_release(rest);
    const rect = @import("region.zig").Rect{ .x = 40, .y = 52, .width = 72, .height = 60 };
    const live = gpu.sg_preview_region(rest, rect) orelse return error.Metal;
    defer gpu.sg_preview_release(live);
    const mix = Mix{ .clean = pair.quiet, .amount = 60, .colour = 25 };
    const settled = try pair.whole(mix);
    defer raw.sg_raw_release(settled);
    const fresh = gpu.sg_preview_region(settled, rect) orelse return error.Metal;
    defer gpu.sg_preview_release(fresh);
    var seconds: f64 = undefined;
    const edits = d.Settings{ .sharpen = 60, .noise_done = true };
    const options = raw.Settings{ .develop = &edits };
    const expected = gpu.sg_preview_render(fresh, &options, &seconds) orelse return error.Metal;
    const actual = gpu.sectionWith(live, &options, &mix) orelse return error.Metal;
    try t.expectEqualSlices([4]u16, expected[0 .. 72 * 60], actual[0 .. 72 * 60]);
}

test "local sharpening on a cleaned mosaic follows Noise under Texture and matches export" {
    if (metals().len < 2) return error.SkipZigTest;
    const pair = try Pair.init(true, .right);
    defer pair.deinit();
    const rest = try pair.whole(.{ .clean = pair.quiet, .amount = 30, .colour = 25 });
    defer raw.sg_raw_release(rest);
    const rect = @import("region.zig").Rect{ .x = 40, .y = 52, .width = 72, .height = 60 };
    const live = gpu.sg_preview_region(rest, rect) orelse return error.Metal;
    defer gpu.sg_preview_release(live);
    var set = try masks.Set.init(&.{.{ .components = &.{half(0.4, 0.6)}, .edits = .{ .noise = 30, .sharpness = 75 } }});
    defer set.deinit();
    const mix = Mix{ .clean = pair.quiet, .amount = 80, .masks = &set, .colour = 25 };
    const settled = try pair.whole(mix);
    defer raw.sg_raw_release(settled);
    const full = try t.allocator.alloc([4]u16, w * h);
    defer t.allocator.free(full);
    const edits = d.Settings{ .texture = 50, .masks = &set, .noise_done = true };
    const options = raw.Settings{ .develop = &edits };
    try t.expectEqual(0, raw.sg_raw_profile(settled, 1, full.ptr, settled.width, settled.height, &options));
    const actual = gpu.sectionWith(live, &options, &mix) orelse return error.Metal;
    for (0..rect.height) |y| for (0..rect.width) |x| {
        const expected = full[(rect.y + y) * settled.width + rect.x + x];
        for (expected, actual[y * rect.width + x]) |a, b| try t.expect(@max(a, b) - @min(a, b) <= 257);
    };
}

test "a listed green is filled before Noise zero and excluded from calibration" {
    const dng = @import("dng_warp.zig");
    const photo = try Noisy.init(false);
    defer photo.deinit();
    const data = &photo.bytes;
    const at = 10 + 12 * @as(usize, data[8]);
    dng.field(data, at, .little, 51008, 7, 40, 400);
    data[8] += 1;
    const words = [_]u32{ 1, 5, 0x01030000, 0, 20, 0, 1, 0, 64, 65 };
    for (words, 0..) |word, k| std.mem.writeInt(u32, data[400 + 4 * k ..][0..4], word, .big);
    const i = 64 * w + 65;
    const pixels = data[data.len - 2 * w * h ..];
    std.mem.writeInt(u16, pixels[2 * i ..][0..2], 0, .little);
    for ([_]usize{ i - 2, i + 2 }) |k| std.mem.writeInt(u16, pixels[2 * k ..][0..2], 3512, .little);
    const other = i + 8;
    std.mem.writeInt(u16, pixels[2 * other ..][0..2], 3512, .little);
    for ([_]usize{ i, other }) |j| {
        for ([_]usize{ j - w - 1, j - w + 1, j + w - 1, j + w + 1 }) |k|
            std.mem.writeInt(u16, pixels[2 * k ..][0..2], 3712, .little);
    }

    // Compare before the final colour pass, which also changes green.
    const reader = @import("dng_reader.zig");
    const root = try dng.Ifd.root(data);
    const reference = try reader.prepare(root, null);
    defer std.heap.page_allocator.free(reference.colour.storage);
    var grid = @import("raw_shadows.zig").Grid{};
    defer grid.deinit(std.heap.page_allocator);
    const frame = try reader.prepare(root, &grid);
    defer std.heap.page_allocator.free(frame.colour.storage);
    // The list fills from the row. The pull then uses the four diagonals.
    try t.expectEqual(13107, reference.colour.storage[i][1].stored);
    try t.expect(frame.colour.storage[i][1].stored > reference.colour.storage[i][1].stored);
    try t.expectEqual(frame.colour.storage[other][1], frame.colour.storage[i][1]);
    try t.expectEqual(reference.noise, frame.noise);
    const unmasked = @import("raw_noise.zig").estimateCamera(reference.colour.storage, w, .{});
    try t.expect(!std.meta.eql(unmasked, frame.noise));
}

test "a listed green in every patch leaves no camera noise estimate" {
    const dng = @import("dng_warp.zig");
    const photo = try Noisy.init(false);
    defer photo.deinit();
    const data = &photo.bytes;
    dng.field(data, 10 + 12 * @as(usize, data[8]), .little, 51008, 7, 112, 400);
    data[8] += 1;
    const words = [_]u32{ 1, 5, 0x01030000, 0, 92, 0, 0, 5 };
    for (words, 0..) |word, k| std.mem.writeInt(u32, data[400 + 4 * k ..][0..4], word, .big);
    for ([_]u32{ 28, 60, 92, 124, 156 }, 0..) |x, j| {
        for ([_]u32{ 0, x, h, x + 8 }, 0..) |word, k|
            std.mem.writeInt(u32, data[432 + 16 * j + 4 * k ..][0..4], word, .big);
    }
    const frame = try prepare(data);
    defer raw.sg_raw_release(frame);
    try t.expect(frame.noise == null);
    try t.expect(frame.chroma_calibration == null);
}
