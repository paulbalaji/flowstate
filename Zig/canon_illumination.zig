//! Canon lens corrections (0x4015) and lighting settings (0x4018).
const std = @import("std");
const Set = @import("lens_corrections.zig").Set;
const Camera = @import("sample.zig").Camera;
const Scale = @import("sample.zig").Scale;
const wrap = @import("sample.zig").wrap;

// LightingOpt starts with its size in bytes. Early CR2 records end
// after Auto Lighting Optimizer. On and Enhanced Highlight Tone Priority
// both reserve one stop of sensor headroom. The mode is not an EV count.
pub fn exposure(lighting: []const u8, cr2_iso: ?u32) f64 {
    if (lighting.len < 12 or lighting.len % 4 != 0) return 0;
    const words = std.mem.bytesAsSlice(u32, lighting);
    if (words[0] != lighting.len) return 0;
    const iso = cr2_iso orelse 0;
    return switch (if (words.len == 3) 0 else words[3]) {
        // Low-ISO CR2 previews with Standard Auto Lighting Optimizer show
        // a median one-third stop lift in input exposure.
        0 => if (words[2] == 0 and iso > 0 and iso <= 800) 1.0 / 3.0 else 0,
        1, 2 => 1,
        else => 0,
    };
}

// The settings, pixel pitch and dimensions move together. The older
// six-point tables have no counts. Later ones reserve 23 or 115 slots.
const Layout = struct { header: usize = 0, pitch: usize, strength: usize, light: usize, gap: usize };

fn layout(words: []align(1) const u16) ?Layout {
    if (words.len < 58) return null;
    const split = words.len == 750 and words[0] == 0x5002 and words[1] == 1148;
    if (!split and words[1] != words.len * 2) return null;
    return switch (words[0]) {
        0x1000, 0x2000, 0x2100, 0x2110, 0x2120 => if (words[13] == 8191)
            .{ .pitch = 10, .strength = 6, .light = 13, .gap = 6 }
        else if (words.len == 228)
            .{ .pitch = 10, .strength = 6, .light = 61, .gap = 23 }
        else
            null,
        0x3000, 0x3010, 0x3020 => if (words[19] == 8191)
            .{ .pitch = 16, .strength = 8, .light = 19, .gap = 6 }
        else
            .{ .pitch = 16, .strength = 8, .light = 67, .gap = 23 },
        0x3030, 0x3040, 0x3050, 0x3051, 0x3060, 0x3061 => .{ .pitch = 16, .strength = 8, .light = 67, .gap = 115 },
        0x3100 => .{ .pitch = 18, .strength = 10, .light = 69, .gap = 115 },
        0x5002...0x5004 => .{ .header = 176, .pitch = 194, .strength = 186, .light = 246, .gap = 115 },
        else => null,
    };
}

// The switches precede the grids. Older bodies can leave the entire
// grid blank when a correction is off, including its size and counts.
fn enabled(table: []const u8) ?Set {
    if (table.len == 0) return .{};
    if (table.len < 10 or table.len % 2 != 0) return null;
    const words = std.mem.bytesAsSlice(u16, table);
    const start: usize = switch (words[0]) {
        0x1000...0x3fff => 2,
        0x5002...0x5004 => 178,
        // Compact records have no three-switch header. Only the 32-bit
        // distortion grid decoded by compact() has a known enable field.
        0x8004 => return .{ .distortion = words.len > 8 and words[8] == 1 },
        0x8000...0x8003, 0x8005...0x80ff => return .{},
        else => return null,
    };
    if (words.len < start + 3) return null;
    const flags = words[start..][0..3];
    return .{ .vignetting = flags[0] == 1, .distortion = flags[1] == 1, .chromatic = flags[2] == 1 };
}

pub fn geometryOff(words: []align(1) const u16) bool {
    if (words.len == 0 or words[0] >= 0x5000) return false;
    const switches = enabled(std.mem.sliceAsBytes(words)) orelse return false;
    return !switches.distortion and !switches.chromatic;
}

fn float(n: usize) f32 {
    return @floatFromInt(n);
}

const warp = @import("warp_probe.zig");

// Compact 0x8004 records store 17 evenly spaced (radius, inward
// displacement) pairs. The divisors precede the first pair. Fit the
// shared radial warp to displacement, keeping the centre at unit scale.
fn compact(table: []const u8, width: usize, height: usize) ?[4]f64 {
    if (table.len != 1012) return null;
    const cx = @as(f64, @floatFromInt(width)) / 2;
    const cy = @as(f64, @floatFromInt(height)) / 2;
    const radius = std.math.hypot(cx, cy);
    var samples: [16][2]f64 = undefined;
    const t = std.mem.bytesAsSlice(u32, table);
    if (t[0] != 0x8004 or t[1] != table.len or t[3] != 2 or t[4] != 1 or
        t[11] != width or t[12] != height or t[19] != 17 or t[20] != 0 or
        t[21] != 16 or t[22] != 256 or t[23] != 0 or t[24] != 0 or t[56] == 0) return null;
    for (&samples, 1..) |*pair, i| {
        const r = @as(f64, @floatFromInt(t[23 + i * 2])) / 16;
        if (@abs(r * 16 - radius * @as(f64, @floatFromInt(i))) > 1) return null;
        pair.* = .{ r, @as(f64, @floatFromInt(t[24 + i * 2])) / 256 };
    }
    var matrix: [9]f64 = @splat(0);
    var rhs: [3]f64 = @splat(0);
    for (samples) |pair| {
        const r, const d = pair;
        if (d > r / 4) return null;
        const x = r / radius;
        const xx = x * x;
        const basis = [3]f64{ x * xx, x * xx * xx, x * xx * xx * xx };
        for (basis, 0..) |u, j| {
            for (basis, 0..) |v, k| matrix[j * 3 + k] += u * v;
            rhs[j] += u * d / radius;
        }
    }
    const a, const b, const c = @import("dcp_neutral.zig").solveLinear(matrix, rhs) catch return null;
    // Bound the inward shift and radial derivative over the whole image.
    if (a + @min(0, b) + @min(0, c) < 0 or
        3 * @max(0, a) + 5 * @max(0, b) + 7 * @max(0, c) >= 1) return null;
    // Reject any fit which misses a recorded displacement by a pixel.
    for (samples) |pair| {
        const r, const d = pair;
        const x = r * r / (radius * radius);
        if (@abs(r * x * (a + x * (b + x * c)) - d) >= 1) return null;
    }
    return .{ 1, -a, -b, -c };
}

// The distortion grid follows the light and lateral colour grids. Its
// nonuniform radii extend beyond the image corner. Fit in corner units.
fn distortion(table: []const u8, width: usize, height: usize, radius: f64) ?[4]f64 {
    if (table.len != 1500 and table.len != 1334) return null;
    const t = std.mem.bytesAsSlice(u16, table);
    const l = layout(t) orelse return null;
    if (l.header != 0 or l.gap != 115 or t[3] != 1 or t[l.strength + 1] != 100 or
        t[l.pitch + 1] != width or t[l.pitch + 2] != height or t[l.light - 3] > l.gap) return null;
    const n = t[l.light - 1];
    if (n < 5 or n > 23) return null;
    const start = l.light + 2 * l.gap + 3 * 23;
    const scales = t[start..][0..n];
    const radii = t[start + 23 ..][0..n];
    var corner = radius * float(t[l.pitch]) / 5312.5;
    const extent = float(radii[n - 1]);
    if (corner < 16 or scales[n - 1] >= 16384) return null;
    // On compact cameras the distortion grid stops exactly at the
    // corner. Pixel pitch is rounded, so use the measured endpoint.
    if (t[l.light - 3] > 23) {
        if (t[0] != 0x3040 or n != 17 or @abs(extent - corner) > extent / 100) return null;
        for (radii, 0..) |r, i| {
            if (@abs(float(r) - extent * float(i) / 16) > 1) return null;
        }
        corner = extent;
    } else if (extent < corner or extent > 1.25 * corner) return null;
    const centre, const b, const c, const d = @import("r6_lens.zig").displacement(radii, scales, corner) catch return null;
    // Require an inward map and positive radial derivative throughout.
    const a = @min(0, centre);
    if (b + @max(0, c, c + d) > 0 or
        1 + a + 3 * b + @min(0, 5 * c, 5 * c + 7 * d) <= 0) return null;
    for (radii, scales) |r, s| {
        const x = @as(f64, @floatFromInt(r)) / corner;
        const t2 = x * x;
        const shift = a + t2 * (b + t2 * (c + t2 * d));
        if (@abs(x * radius * (shift - (float(s) - 16384) / (16383 * 1.25))) >= 1) return null;
    }
    return .{ 1 + a, b, c, d };
}

// The dense colour grid uses sensor radii. Sample it at the radius
// reached by distortion, then fit a single projection for each plane.
fn compactPlanes(table: []const u8, green: [4]f64) ?[3][4]f64 {
    if (table.len != 1334) return null;
    const t = std.mem.bytesAsSlice(u16, table);
    if (t[0] != 0x3040 or t[1] != table.len or t[4] != 1 or t[10] != 100 or
        t[64] != 61 or t[65] != 17 or !std.mem.eql(u8, std.mem.asBytes(t[343..360]), std.mem.asBytes(t[389..406]))) return null;
    const radial = @import("radial.zig");
    const rows = comptime radial.weights(16);
    var planes: [3][4]f64 = @splat(green);
    // In this layout the knots track displacement, not a percentage
    // of radius. Empirical scales in nm from colour edges on the sensor.
    const extent = float(t[359]) * 5312.5;
    for ([_]usize{ 0, 2 }, [_]usize{ 297, 320 }, [_]f64{ 125000, 25000 }) |plane, offset, unit| {
        const samples = t[offset..][0..17];
        if (samples[0] != 16384) return null;
        for (samples) |v| if (v < 15360 or v > 17408) return null;
        for (rows, 1..) |row, i| {
            const r = float(i) / 16;
            const g = radial.value(green, r * r);
            const x = float(i) * g;
            if (x < 0 or x >= 16) return null;
            const j: usize = @intFromFloat(x);
            const a: f64 = float(samples[j]);
            const b: f64 = float(samples[j + 1]);
            const displacement = (std.math.lerp(a, b, x - @floor(x)) - 16384) * unit / 16384;
            for (&planes[plane], row) |*term, weight| term.* += weight * displacement / (extent * r);
        }
        if (!radial.increasing(planes[plane]) or radial.maximum(planes[plane], 0, 1) > 1.01 or
            radial.value(planes[plane], 1) > 1) return null;
    }
    return planes;
}

// Without usable lens data, look for a common image circle in the
// unamplified green plane. Require a fivefold rise in three dark
// corners at the same radius. Leave another 1/16 radius for falloff
// inside the rim, never cropping more than a quarter of the radius.
fn imageCircle(pixels: []const Camera, scale: Scale, width: usize, height: usize) ?[4]f64 {
    if (width < 128 or height < 128) return null;
    var edge: [4]u32 = @splat(0);
    for (0..25) |step| {
        const x = step * width / 256;
        const y = step * height / 256;
        var count: usize = 0;
        for ([_]usize{ y, height - 4 - y }, 0..) |top, j| {
            for ([_]usize{ x, width - 4 - x }, 0..) |left, i| {
                var green: u32 = 0;
                for (top..top + 4) |row| {
                    for (pixels[row * width + left ..][0..4]) |p| green += scale.open(p[1]);
                }
                const outer = &edge[j * 2 + i];
                if (step == 0) outer.* = green;
                if (outer.* < 16 * 2048 and green > 5 * @max(outer.*, 16 * 16)) count += 1;
            }
        }
        if (count >= 3) return .{ 1 - float(step + 8) / 128.0, 0, 0, 0 };
    }
    return null;
}

pub fn correct(allocator: std.mem.Allocator, table: []const u8, pixels: []Camera, width: usize, shadows: ?*@import("raw_shadows.zig").Grid, format: union(enum) { cr2, cr3: bool }) !bool {
    const height = pixels.len / width;
    const scale: Scale = if (shadows) |grid| grid.scale else .{};
    const cx = @as(f64, @floatFromInt(width)) / 2;
    const cy = @as(f64, @floatFromInt(height)) / 2;
    const radius = std.math.hypot(cx, cy);
    const common = if (format == .cr3) distortion(table, width, height, radius) else null;
    const small = compact(table, width, height);
    const curve = common orelse small orelse if (format == .cr3) imageCircle(pixels, scale, width, height) else null;
    const colour = if (common) |g| compactPlanes(table, g) else null;
    const applied = Set{
        .vignetting = small != null or apply(table, pixels, scale, width),
        .chromatic = colour != null or (format == .cr3 and format.cr3),
        .distortion = common != null or small != null,
    };
    if (curve) |green| {
        const projection = warp.Projection{
            .scale = scale,
            .width = width,
            .height = height,
            .stride = width,
            .left = 0,
            .top = 0,
            .cx = cx,
            .cy = cy,
            .radius = radius,
            .planes = colour orelse @splat(green),
        };
        const source = try allocator.dupe(Camera, pixels);
        defer allocator.free(source);
        try warp.cameraCrop(allocator, source, pixels, width, projection);
        if (shadows) |grid| grid.map = projection;
    }
    const requested = enabled(table) orelse return false;
    return !requested.missingFrom(applied);
}

fn apply(table: []const u8, pixels: []Camera, scale: Scale, width: usize) bool {
    if (table.len == 0) return true;
    if (table.len % 2 != 0) return false;
    const words = std.mem.bytesAsSlice(u16, table);
    const l = layout(words) orelse return false;
    if (words.len < l.light + 2 * l.gap) return false;
    if (words[l.header + 2] != 1) return true;
    const strength = words[l.strength];
    // 70 is the normal in-camera amount. High ISO reduces the correction.
    if (strength == 0) return true;
    if (strength > 100 or words[l.pitch] == 0) return false;
    // Compact cameras can use a denser grid than the adjacent colour
    // and distortion tables. Their first count spans the full light grid.
    const dense = l.gap == 115 and words[l.light - 3] > 23;
    const n: usize = if (l.gap == 6) 6 else if (dense) words[l.light - 3] else words[l.light - 2];
    if (!dense and n > 23) return false;
    if (n < 2 or n > l.gap) return false;
    const values = words[l.light..][0..n];
    const radii = words[l.light + l.gap ..][0..n];
    if (values[0] != 8191 or radii[0] != 0) return false;
    for (1..n) |i| {
        if (radii[i] <= radii[i - 1] or radii[i] > 4600 or values[i] == 0 or values[i] > 8300) return false;
    }

    // Pixel pitch in nm. One radial unit is about 5.31 micrometres.
    const w = float(words[l.pitch + 1]);
    const h = float(words[l.pitch + 2]);
    const corner = std.math.hypot(w, h) * float(words[l.pitch]) / 10625;
    if (w == 0 or h == 0 or corner > float(radii[n - 1])) return false;
    // Interpolate light, then invert. Tabulate by squared radius once
    // per picture. Limit the lift to two stops and never darken a ring.
    var gain: [4097]u32 = undefined;
    var j: usize = 1;
    var previous: f32 = 1;
    const amount = @min(1, float(strength) / 70);
    for (&gain, 0..) |*g, i| {
        const r = corner * @sqrt(float(i) / 4096);
        while (j + 1 < n and r > float(radii[j])) j += 1;
        const t = (r - float(radii[j - 1])) / float(radii[j] - radii[j - 1]);
        const light = (1 - t) * float(values[j - 1]) + t * float(values[j]);
        previous = @max(previous, @min(4, 1 + amount * (8191 / light - 1)));
        g.* = @intFromFloat(@round(previous * 4096));
    }
    const height = pixels.len / width;
    const step = 4096 / float(width * width + height * height);
    const develop = @import("develop.zig");
    develop.strips(&Lift{ .pixels = pixels, .width = width, .height = height, .gain = &gain, .step = step, .scale = scale }, height, develop.stripCount(width, height), Lift.rows);
    return true;
}

const Lift = struct {
    pixels: []Camera,
    width: usize,
    height: usize,
    gain: *const [4097]u32,
    step: f32,
    scale: Scale,

    fn rows(self: *const Lift, first: usize, end: usize) void {
        const scale = self.scale;
        for (first..end) |y| {
            const dy = float(2 * y + 1) - float(self.height);
            for (self.pixels[y * self.width ..][0..self.width], 0..) |*pixel, x| {
                const dx = float(2 * x + 1) - float(self.width);
                const g = self.gain[@intFromFloat((dx * dx + dy * dy) * self.step)];
                for (pixel) |*v| v.* = scale.close(@intCast(@min(scale.limit(), (@as(u64, scale.open(v.*)) * g + 2048) >> 12)));
            }
        }
    }
};

test "Canon disabled corrections do not require readable samples" {
    var pixels: [4][3]u16 = @splat(@splat(1000));
    var words: [58]u16 = @splat(0);
    words[0..2].* = .{ 0x1000, 116 };
    const table = std.mem.asBytes(&words);
    try std.testing.expect(try correct(std.testing.allocator, table, wrap(&pixels), 2, null, .cr2));
    words[2] = 1;
    words[6] = 70;
    try std.testing.expect(!try correct(std.testing.allocator, table, wrap(&pixels), 2, null, .cr2));
}

test "Canon corrects the corners only with enabled, complete light samples" {
    var data: [750]u16 = @splat(0);
    data[0] = 0x3100;
    data[1] = 1500;
    data[2] = 1;
    data[10] = 70;
    data[18] = 4400;
    data[19] = 8192;
    data[20] = 5464;
    data[67] = 3;
    @memcpy(data[69..72], &[_]u16{ 8191, 7000, 4096 });
    @memcpy(data[184..187], &[_]u16{ 0, 2000, 4200 });
    const table = std.mem.asBytes(&data);
    const flat: [150][3]u16 = @splat(.{ 1000, 2000, 3000 });
    var pixels = flat;
    try std.testing.expect(apply(table, wrap(&pixels), .{}, 15));
    try std.testing.expect(pixels[0][0] > 1500);
    try std.testing.expect(pixels[67][0] < 1020);
    try std.testing.expectEqual(pixels[0], pixels[149]);
    // Bent codes gain the same light, here from below the knee to above it.
    const scale = Scale.rebuilt;
    var bent: [150]Camera = @splat(scale.closeRgb(.{ 20000, 30000, 36000 }));
    var plain: [150][3]u16 = @splat(.{ 20000, 30000, 36000 });
    try std.testing.expect(apply(table, wrap(&plain), .{}, 15));
    try std.testing.expect(apply(table, &bent, scale, 15));
    try std.testing.expect(bent[0][2].stored > scale.knee);
    for (plain, bent) |a, b| for (a, b) |x, y| try std.testing.expect(@abs(@as(i64, @min(65535, scale.open(y))) - x) <= 4);
    pixels = flat;
    data[2] = 0;
    try std.testing.expect(apply(table, wrap(&pixels), .{}, 15));
    try std.testing.expectEqual(flat, pixels);
    data[2] = 1;
    data[186] = 1900;
    try std.testing.expect(!apply(table, wrap(&pixels), .{}, 15));
    try std.testing.expectEqual(flat, pixels);
}

test "Canon compact lens pulls the corners inside the image circle" {
    var table: [253]u32 = @splat(0);
    table[0..5].* = .{ 0x8004, 1012, 0, 2, 1 };
    table[11..13].* = .{ 256, 192 };
    table[19..23].* = .{ 17, 0, 16, 256 };
    for (0..17) |index| {
        const i: u32 = @intCast(index);
        table[23 + index * 2] = i * 160;
        table[24 + index * 2] = i * i * i * 2;
    }
    const pixels = try std.testing.allocator.alloc([3]u16, 256 * 192);
    defer std.testing.allocator.free(pixels);
    for (pixels, 0..) |*p, i| p.* = @splat(@intCast(i % 256));
    const bytes = std.mem.asBytes(&table);
    _ = try correct(std.testing.allocator, bytes, wrap(pixels), 256, null, .cr2);
    try std.testing.expectEqual(26, pixels[0][1]);
    try std.testing.expectEqual(128, pixels[96 * 256 + 128][1]);
    try std.testing.expect(compact(bytes, 192, 256) == null);
    table[3] = 0;
    try std.testing.expect(compact(bytes, 256, 192) == null);
    table[3] = 2;
    table[48] = 0;
    try std.testing.expect(compact(bytes, 256, 192) == null);
}

test "Canon compact CR3 lens scales keep the image circle outside the corners" {
    var table: [667]u16 = @splat(0);
    table[0..4].* = .{ 0x3040, 1334, 1, 1 };
    table[9] = 100;
    table[16..19].* = .{ 5312, 256, 192 };
    table[64..67].* = .{ 61, 17, 17 };
    for (0..17) |i| {
        table[366 + i] = @intCast(16384 - 10 * i * i);
        table[389 + i] = @intCast(10 * i);
    }
    const pixels = try std.testing.allocator.alloc([3]u16, 256 * 192);
    defer std.testing.allocator.free(pixels);
    for (pixels, 0..) |*p, i| p.* = @splat(@intCast(i % 256));
    const bytes = std.mem.asBytes(&table);
    _ = try correct(std.testing.allocator, bytes, wrap(pixels), 256, null, .{ .cr3 = false });
    try std.testing.expectEqual(16, pixels[0][1]);
    try std.testing.expectEqual(128, pixels[96 * 256 + 128][1]);
    table[4] = 1;
    table[10] = 100;
    table[65] = 17;
    for (0..17) |i| {
        const delta: u16 = if (i == 16) 0 else @intCast(60 * i);
        table[297 + i] = 16384 + delta;
        table[320 + i] = 16384 - delta;
        table[343 + i] = table[389 + i];
    }
    for (pixels, 0..) |*p, i| p.* = @splat(@intCast((i % 256) * 128));
    table[2] = 0;
    try std.testing.expect(try correct(std.testing.allocator, bytes, wrap(pixels), 256, null, .{ .cr3 = false }));
    const edge = pixels[96 * 256 + 12];
    try std.testing.expect(edge[0] < edge[1] and edge[1] < edge[2]);
    table[64] = 81;
    try std.testing.expect(compactPlanes(bytes, distortion(bytes, 256, 192, 160).?) == null);
    try std.testing.expect(!try correct(std.testing.allocator, bytes, wrap(pixels), 256, null, .{ .cr3 = false }));
    table[64] = 61;
    table[392] = 45;
    try std.testing.expect(distortion(bytes, 256, 192, 160) == null);
    table[392] = 30;
    table[3] = 0;
    try std.testing.expect(distortion(bytes, 256, 192, 160) == null);
}

test "CR3 lens maps nonuniform distortion knots to the sensor corner" {
    var table: [750]u16 = @splat(0);
    table[0..4].* = .{ 0x3060, 1500, 1, 1 };
    table[9] = 100;
    table[16..19].* = .{ 5312, 256, 192 };
    table[66] = 8;
    for ([_]u16{ 0, 20, 60, 90, 120, 150, 160, 170 }, 0..) |r, i| {
        table[366 + i] = @intCast(16384 - @as(u32, r) * r / 10);
        table[389 + i] = r;
    }
    const pixels = try std.testing.allocator.alloc([3]u16, 256 * 192);
    defer std.testing.allocator.free(pixels);
    for (pixels, 0..) |*p, i| p.* = @splat(@intCast(i % 256));
    _ = try correct(std.testing.allocator, std.mem.asBytes(&table), wrap(pixels), 256, null, .{ .cr3 = false });
    try std.testing.expectEqual(16, pixels[0][1]);
    try std.testing.expectEqual(128, pixels[96 * 256 + 128][1]);
    table[3] = 0;
    try std.testing.expect(distortion(std.mem.asBytes(&table), 256, 192, 160) == null);
    table[3] = 1;
    table[396] = 155;
    try std.testing.expect(distortion(std.mem.asBytes(&table), 256, 192, 160) == null);
}

test "CR3 lens without a recognised record keeps the corners inside the image circle" {
    var table: [750]u16 = @splat(0);
    table[0] = 0xffff;
    const pixels = try std.testing.allocator.alloc([3]u16, 256 * 192);
    defer std.testing.allocator.free(pixels);
    for (pixels, 0..) |*p, i| {
        const x = @as(i32, @intCast(i % 256)) - 128;
        const y = @as(i32, @intCast(i / 256)) - 96;
        p.* = @splat(if (x * x + y * y > 148 * 148) 10 else 2048);
    }
    _ = try correct(std.testing.allocator, std.mem.asBytes(&table), wrap(pixels), 256, null, .{ .cr3 = false });
    try std.testing.expectEqual(2048, pixels[0][1]);
    try std.testing.expectEqual(2048, pixels[pixels.len - 1][1]);
    // Two dark corners on one edge can just be the foreground.
    @memset(pixels[0 .. 256 * 8], @splat(0));
    try std.testing.expect(imageCircle(wrap(pixels), .{}, 256, 192) == null);
}
