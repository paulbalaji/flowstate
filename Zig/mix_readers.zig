//! A photo with Noise has two camera frames, one from the untouched mosaic
//! and one from the cleaned. These are the checks on the second and on
//! everyone who reads both.
const std = @import("std");
const t = std.testing;
const raw = @import("raw_develop.zig");
const sample = @import("sample.zig");
const Noisy = @import("raw_fixtures.zig").Noisy;

fn prepare(data: []const u8) !*raw.Prepared {
    var frame: ?*raw.Prepared = null;
    var w: usize = 0;
    var h: usize = 0;
    try t.expectEqual(0, raw.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &frame, &w, &h));
    return frame.?;
}

fn clean(frame: *const raw.Prepared, data: []const u8) !*raw.Prepared {
    var pair: ?*raw.Prepared = null;
    try t.expectEqual(0, raw.sg_raw_clean(frame, data.ptr, data.len, &pair));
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
        try t.expectEqual(frame.colour.storage.ptr, pair.colour.storage.ptr);
        try t.expectEqual(frame.colour.scale, pair.clean.scale);
        try t.expect(distance(photo, frame, pair.clean.storage) < 0.45 * distance(photo, frame, frame.colour.storage));
        if (!lamp) continue;
        // The middle of the lamp is rebuilt light in both, from the same sites.
        for (118..132) |y| for (128..152) |x| {
            const i = y * Noisy.w + x;
            try t.expectEqual(frame.colour.storage[i], pair.clean.storage[i]);
        };
    }
}

test "a photo without a Bayer mosaic has no second frame" {
    const frame = raw.Prepared{ .model = .raf, .width = 8, .height = 8, .neutral = @splat(1), .baseline = 0, .input = .{ .built_in = true } };
    var pair: ?*raw.Prepared = null;
    try t.expectEqual(0, raw.sg_raw_clean(&frame, "", 0, &pair));
    try t.expectEqual(null, pair);
}
