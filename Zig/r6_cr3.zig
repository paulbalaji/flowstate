//! Per-frame CR3 calibration from Canon ColorData and lens samples.
const std = @import("std");
const mosaic = @import("r6_mosaic.zig");
const geometry = @import("r6_geometry.zig");
const Geometry = geometry.Geometry;
const container = @import("r6_container.zig");
const identity = @import("r6_identity.zig");
const crx = @import("r6_crx.zig");

pub const Frame = struct {
    cal: mosaic.Calibration,
    general: ?container.Layout = null,
    illumination: []const u8 = &.{},
    geometry: Geometry,
    planes: crx.Planes,
    calibrated_lens: []align(1) const u16,
};

pub fn read(data: []const u8) !Frame {
    return fromContainer(try container.parse(data));
}

pub fn fromContainer(boxes: container.Container) !Frame {
    const camera = try identity.read(boxes);
    // CMP1 already established the coding and tile layout. A broken
    // component length inside that sample is damage to a known picture.
    const planes = crx.parse(boxes) catch |err| switch (err) {
        error.InvalidQuantiser => return err,
        else => return error.DamagedFile,
    };
    const neutral = camera.neutral orelse try @import("canon_frame.zig").daylight(@import("camera_profiles.zig").cr3);
    const measured = if (camera.calibrated) calibration(camera.levels, neutral, std.mem.bytesAsSlice(u16, boxes.color)) catch return error.DamagedFile else null;
    const lens = std.mem.bytesAsSlice(u16, boxes.lens);
    const map = if (measured == null) fileOptics(boxes) else optics(camera.prime, lens, std.mem.bytesAsSlice(u16, boxes.corrections));
    var cal = measured orelse return .{
        .general = boxes.layout,
        .illumination = boxes.lens,
        .cal = .{
            .neutral = neutral,
            .estimated_white = camera.neutral == null,
            .lens_warning = boxes.lens_warning,
            .levels = camera.levels,
            .rotation = camera.rotation,
            .baseline = try container.exposure(boxes.cmt3),
            .diagonal = @splat(1),
            .signature = "",
        },
        .geometry = map catch geometry.uncorrected,
        .planes = planes,
        .calibrated_lens = &.{},
    };
    cal.rotation = camera.rotation;
    cal.lens_warning = boxes.lens_warning or (std.meta.isError(map) and (lens.len != 0 or boxes.corrections.len != 0));
    return .{
        .cal = cal,
        .geometry = map catch geometry.uncorrected,
        .planes = planes,
        .calibrated_lens = if (camera.prime != null) lens else &.{},
    };
}

fn calibration(levels: identity.Levels, neutral: [3]f64, c: []align(1) const u16) !mosaic.Calibration {
    if (c[111] != 1024 or c[112] != 1024) return error.InvalidColor;
    for ([_]u16{ c[110], c[113] }) |gain| {
        if (gain < 1024 or gain > 16383) return error.InvalidColor;
    }
    // Model daylight reference inferred from the paired conversions.
    // The profile signature and baseline are assumptions of this recipe.
    return .{
        .neutral = neutral,
        .diagonal = .{ @round(1938e4 / float(c[110])) / 1e4, 1, @round(1736e4 / float(c[113])) / 1e4 },
        .signature = "com.adobe",
        .levels = levels,
        .baseline = levels.baseline(),
    };
}

fn float(n: u16) f64 {
    return @floatFromInt(n);
}

const Lateral = struct {
    count: u16,
    samples: *align(1) const [69]u16,

    fn read(count: u16, samples: *align(1) const [69]u16) !?Lateral {
        if (count == 0 and std.mem.allEqual(u8, std.mem.asBytes(samples), 0)) return null;
        // The zero-radius sample contributes nothing to the four fitted terms.
        if (count < 5 or count > 23 or samples[46] != 0) return error.InvalidTable;
        return .{ .count = count, .samples = samples };
    }
};

// Keep real sensor samples around the crop for bicubic colour correction.
// An even margin preserves the Bayer phase.
pub const correction_margin = 8;

fn fileOptics(boxes: container.Container) !Geometry {
    const lens = std.mem.bytesAsSlice(u16, boxes.lens);
    const copy = std.mem.bytesAsSlice(u16, boxes.corrections);
    // Old records can reserve the entire grid with both corrections off.
    if (copy.len == 0 and @import("canon_illumination.zig").geometryOff(lens)) return geometry.uncorrected;
    const a = boxes.layout;
    if (a.left < correction_margin or a.top < correction_margin or
        a.left + a.width + correction_margin > a.sensor_width or
        a.top + a.height + correction_margin > a.sensor_height) return error.InvalidTable;
    if ((lens.len == 667 and lens[0] == 0x3040) or (lens.len == 750 and lens[0] == 0x3060)) {
        // Item 9 alone carries this table. The compact layout has a
        // different distortion grid and must only be resampled once.
        if (copy.len != 0 or lens[1] != 2 * lens.len or lens[3] != 0 or lens[4] != 1 or lens[10] != 100 or
            lens[16] == 0 or lens[17] != a.width or lens[18] != a.height or lens[64] > 23)
            return error.InvalidTable;
        const data = try Lateral.read(lens[65], lens[297..366]) orelse return geometry.uncorrected;
        const extent = float(data.samples[46 + data.count - 1]);
        const radius = extent * 5312.5 / float(lens[16]);
        const corner = std.math.hypot(float(a.width), float(a.height)) / 2;
        if (radius < corner or radius > 1.25 * corner) return error.InvalidTable;
        const planes = try fitLateral(data, if (lens[0] == 0x3060) .extended else .relative);
        // On the extended table, subpixel shifts at the corner can add
        // false colour to an already aligned edge.
        if (lens[0] == 0x3060) {
            const scale = @import("radial.zig").value;
            const t = (corner / radius) * (corner / radius);
            if (corner * @max(@abs(scale(planes[0], t) - 1), @abs(scale(planes[2], t) - 1)) < 0.5)
                return geometry.uncorrected;
        }
        return .{ .planes = planes, .wide = false, .radius = radius };
    }
    // The newer layout carries a second copy in item 14.
    if (lens.len != 750 or lens[0] != 0x5002 or lens[1] != 1148 or lens[2] != 352 or
        lens[195] != a.width or lens[196] != a.height or lens[598] != lens[680] or
        copy.len != 164 or lens[243] != copy[0] or
        !std.mem.eql(u8, std.mem.asBytes(lens[476..545]), std.mem.asBytes(copy[49..118]))) return error.InvalidTable;
    var g = try optics(null, &.{}, copy);
    g.radius = std.math.hypot(float(a.width / 2 + 12), float(a.height / 2 + 12));
    return g;
}

fn optics(prime: ?u16, lens: []align(1) const u16, corrections: []align(1) const u16) !Geometry {
    // CTMD items 9 and 14 both carry red, blue and radius arrays.
    // Require agreement when both are present. Never discard a partial table.
    var table: ?Lateral = null;
    if (lens.len != 0) {
        if (lens.len != 750 or lens[0] != 20484 or lens[1] != 1500 or lens[2] != 352 or
            lens[195] != 6960 or lens[196] != 4640 or lens[598] != lens[680]) return error.InvalidTable;
        table = try Lateral.read(lens[243], lens[476..545]);
    }
    if (corrections.len != 0) {
        if (corrections.len != 164) return error.InvalidTable;
        if (try Lateral.read(corrections[0], corrections[49..118])) |other| {
            if (table) |first| {
                if (first.count != other.count or !std.mem.eql(u8, std.mem.asBytes(first.samples), std.mem.asBytes(other.samples)))
                    return error.InvalidTable;
            }
            table = other;
        }
    }
    const data = table orelse return geometry.uncorrected;
    const planes = try fitLateral(data, .rf);
    return .{
        .planes = planes,
        .corrected = !std.meta.eql(planes, geometry.uncorrected.planes),
        .wide = prime == identity.rf20.id,
        .radius = std.math.hypot(@as(f64, 3492), 2332),
    };
}

fn fitLateral(data: Lateral, units: enum { rf, relative, extended }) ![3][4]f64 {
    const n = data.count;
    const radii = data.samples[46..];

    const extent = radii[n - 1];
    if (extent == 0 or (units == .rf and extent < 4000)) return error.InvalidTable;
    const normal: f64 = if (units == .rf) 4103.070466567 else float(extent);

    // Fit radial *displacement* in both channels with the same four
    // odd powers of radius. The table scale, one-sided limit and radius
    // normalisation are empirical, independent of focus and aperture.
    var rows: [4][6]f64 = @splat(@splat(0));
    for (0..n) |i| {
        const radius = radii[i];
        if (radius > 4600 or (i > 0 and radius <= radii[i - 1])) return error.InvalidTable;
        const x = float(radius) / normal;
        var basis: [6]f64 = undefined;
        basis[0] = x;
        for (1..4) |j| basis[j] = basis[j - 1] * x * x;
        for ([_]usize{ 0, 23 }, 4..) |offset, j| {
            const delta = float(data.samples[offset + i]) - 16384;
            // The RF85mm F1.4 reaches -2697 in the outer blue knots.
            const lower: f64 = if (offset == 23) -3072 else -2048;
            if (delta < lower or delta > 2048 or (i == 0 and delta != 0)) return error.InvalidTable;
            basis[j] = switch (units) {
                .rf => x * @min(delta, 450) / (16383 * 500),
                .relative => x * delta / (16384 * 100),
                // In the longer item 9 the blue knots overcorrect at
                // the red scale. Use the smaller observed blue shift.
                .extended => x * delta / (16384 * @as(f64, if (offset == 0) 100 else 200)),
            };
        }
        for (&rows, basis[0..4]) |*row, weight| {
            for (row, basis) |*v, b| v.* += b * weight;
        }
    }
    // Solve the two normal equations together. Reject degenerate tables.
    for (0..4) |i| {
        const pivot = rows[i][i];
        if (pivot < 1e-8) return error.InvalidTable;
        for (rows[i][i..]) |*v| v.* /= pivot;
        for (&rows, 0..) |*row, j| {
            if (i == j) continue;
            const scale = row[i];
            for (row[i..], rows[i][i..]) |*v, b| v.* -= scale * b;
        }
    }
    var planes: [3][4]f64 = @splat(.{ 1, 0, 0, 0 });
    for (rows, 0..) |row, i| {
        if (@abs(row[4]) > 0.01 or @abs(row[5]) > 0.01) return error.InvalidTable;
        planes[0][i] += row[4];
        planes[2][i] += row[5];
    }
    return planes;
}

test "R6 calibrates from the daylight gains independently of As Shot" {
    var color: [114]u16 = @splat(1024);
    const neutral = [3]f64{ 0.5, 1, 2.0 / 3.0 };
    color[110] = 2000;
    color[113] = 1800;
    const cal = try calibration(try identity.Levels.parse(100, 512, 13995), neutral, &color);
    try std.testing.expectEqual([3]f64{ 0.5, 1, 2.0 / 3.0 }, cal.neutral);
    try std.testing.expectEqual([3]f64{ 0.969, 1, 0.9644 }, cal.diagonal);
    color[113] = 0;
    try std.testing.expectError(error.InvalidColor, calibration(try identity.Levels.parse(100, 512, 13995), neutral, &color));
}

test "R6 CR3 fits signed lateral displacement and rejects inconsistent tables" {
    var lens: [750]u16 = @splat(0);
    lens[0] = 20484;
    lens[1] = 1500;
    lens[2] = 352;
    lens[195] = 6960;
    lens[196] = 4640;
    lens[243] = 12;
    lens[598] = 20;
    lens[680] = 20;
    for (0..12) |i| {
        lens[522 + i] = @intCast(370 * i);
        lens[476 + i] = @intCast(16384 + 55 * i);
        lens[499 + i] = @intCast(16384 - 65 * i);
    }
    const g = try optics(identity.rf20.id, &lens, &.{});
    try std.testing.expect(g.wide);
    // Independent least squares on the synthetic ramps above.
    const expected = [3][4]f64{
        .{ 1.00000838879659, 0.00015737077045, -0.00017148790540, 0.00006043201973 },
        .{ 1, 0, 0, 0 },
        .{ 0.99998628909828, -0.00014687660695, 0.00012363473585, -0.00005130674963 },
    };
    for (g.planes, expected) |a, b| {
        for (a, b) |actual, want| try std.testing.expectApproxEqAbs(want, actual, 1e-13);
    }
    lens[598] = 37;
    try std.testing.expectError(error.InvalidTable, optics(null, &lens, &.{}));
    lens[680] = 37;
    const zoom = try optics(null, &lens, &.{});
    try std.testing.expect(zoom.corrected and !zoom.wide);
    try std.testing.expectEqual(g.planes, zoom.planes);
    var copy: [164]u16 = @splat(0);
    copy[0] = lens[243];
    copy[49..118].* = lens[476..545].*;
    try std.testing.expectEqual(zoom, try optics(null, &.{}, &copy));
    try std.testing.expectEqual(zoom, try optics(null, &lens, &copy));
    copy[50] += 1;
    try std.testing.expectError(error.InvalidTable, optics(null, &lens, &copy));
    copy[0] = 0;
    try std.testing.expectError(error.InvalidTable, optics(null, &lens, &copy));
    lens[243] = 0;
    try std.testing.expectError(error.InvalidTable, optics(null, &lens, &.{}));
    lens[243] = 12;
    lens[523] = 0;
    try std.testing.expectError(error.InvalidTable, optics(identity.rf20.id, &lens, &.{}));
    lens[523] = 370;
    lens[243] = 24;
    try std.testing.expectError(error.InvalidTable, optics(identity.rf20.id, &lens, &.{}));

    // Only the RF85mm F1.4 blue channel needs the larger displacement.
    lens[598] = 85;
    lens[680] = 85;
    lens[243] = 13;
    for (0..13) |i| {
        lens[522 + i] = @intCast(340 * i);
        lens[476 + i] = 16384;
        lens[499 + i] = @intCast(16384 - 225 * i);
    }
    _ = try optics(null, &lens, &.{});
    lens[476 + 12] = 16384 - 2700;
    try std.testing.expectError(error.InvalidTable, optics(null, &lens, &.{}));
    lens[476 + 12] = 16384;
    lens[499 + 12] = 16384 - 3073;
    try std.testing.expectError(error.InvalidTable, optics(null, &lens, &.{}));
}

test "R6 missing lateral data uses an identity map but a partial table is invalid" {
    try std.testing.expectEqual(geometry.uncorrected, try optics(null, &.{}, &.{}));
    var lens: [750]u16 = @splat(0);
    lens[0] = 20484;
    lens[1] = 1500;
    lens[2] = 352;
    lens[195] = 6960;
    lens[196] = 4640;
    try std.testing.expectEqual(geometry.uncorrected, try optics(null, &lens, &.{}));
    lens[243] = 2;
    try std.testing.expectError(error.InvalidTable, optics(null, &lens, &.{}));
    try std.testing.expectError(error.InvalidTable, optics(null, lens[0..700], &.{}));
}

test "CR3 lens aligns the colour planes from a full 0x3040 lateral table" {
    var box = std.mem.zeroes(container.Container);
    box.layout = .{ .sensor_width = 3232, .sensor_height = 2432, .left = 16, .top = 16, .width = 3200, .height = 2400, .masked = 0 };
    var off: [550]u16 = @splat(0);
    off[0..2].* = .{ 0x3030, 1100 };
    box.lens = std.mem.asBytes(&off);
    try std.testing.expect(!(try fileOptics(box)).corrected);
    off[4] = 1;
    try std.testing.expectError(error.InvalidTable, fileOptics(box));
    var lens: [667]u16 = @splat(0);
    lens[0..5].* = .{ 0x3040, 1334, 1, 0, 1 };
    lens[10] = 100;
    lens[16..19].* = .{ 5312, 3200, 2400 };
    lens[64..67].* = .{ 15, 15, 15 };
    for (0..15) |i| {
        lens[297 + i] = @intCast(16384 + 32 * i);
        lens[320 + i] = @intCast(16384 - 24 * i);
        lens[343 + i] = @intCast(150 * i);
    }
    box.lens = std.mem.asBytes(&lens);
    const g = try fileOptics(box);
    try std.testing.expect(g.corrected);
    try std.testing.expect(@reduce(.Add, @as(@Vector(4, f64), g.planes[0])) > 1.0002);
    try std.testing.expect(@reduce(.Add, @as(@Vector(4, f64), g.planes[2])) < 0.9999);
    var extended: [750]u16 = @splat(0);
    @memcpy(extended[0..lens.len], &lens);
    extended[0..2].* = .{ 0x3060, 1500 };
    box.lens = std.mem.asBytes(&extended);
    try std.testing.expect((try fileOptics(box)).corrected);
    extended[1] -= 2;
    try std.testing.expectError(error.InvalidTable, fileOptics(box));
    box.lens = std.mem.asBytes(&lens);
    lens[357] = 1900;
    try std.testing.expectError(error.InvalidTable, fileOptics(box));
}
