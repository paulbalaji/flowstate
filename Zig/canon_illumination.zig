//! Canon lens corrections (0x4015) and lighting settings (0x4018).
const std = @import("std");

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

fn float(n: usize) f32 {
    return @floatFromInt(n);
}

const warp = @import("warp_probe.zig");

// Compact 0x8004 records store 17 evenly spaced (radius, inward
// displacement) pairs. The divisors precede the first pair. Fit the
// shared radial warp to displacement, keeping the centre at unit scale.
fn compact(table: []const u8, width: usize, height: usize) ?warp.Projection {
    const cx = @as(f64, @floatFromInt(width)) / 2;
    const cy = @as(f64, @floatFromInt(height)) / 2;
    const radius = std.math.hypot(cx, cy);
    var samples: [16][2]f64 = undefined;
    if (table.len == 1012) {
        const t = std.mem.bytesAsSlice(u32, table);
        if (t[0] != 0x8004 or t[1] != table.len or t[3] != 2 or t[4] != 1 or
            t[11] != width or t[12] != height or t[19] != 17 or t[20] != 0 or
            t[21] != 16 or t[22] != 256 or t[23] != 0 or t[24] != 0 or t[56] == 0) return null;
        for (&samples, 1..) |*pair, i| {
            const r = @as(f64, @floatFromInt(t[23 + i * 2])) / 16;
            if (@abs(r * 16 - radius * @as(f64, @floatFromInt(i))) > 1) return null;
            pair.* = .{ r, @as(f64, @floatFromInt(t[24 + i * 2])) / 256 };
        }
    } else if (table.len == 1334) {
        // The dense 0x3040 record stores a relative change in radius,
        // in the same units as the R6 distortion table. Only the compact
        // layout spans the picture diagonal in 16 equal steps.
        const t = std.mem.bytesAsSlice(u16, table);
        if (t[0] != 0x3040 or t[1] != table.len or t[3] != 1 or t[9] != 100 or
            t[17] != width or t[18] != height or t[64] != 61 or t[66] != 17 or
            t[366] != 16384 or t[382] >= 16384 or t[389] != 0) return null;
        const corner: f64 = @floatFromInt(t[405]);
        if (corner < 16 or corner > 4600 or @abs(corner - radius * float(t[16]) / 5312.5) > corner / 100) return null;
        for (&samples, 1..) |*pair, i| {
            const fraction = @as(f64, @floatFromInt(i)) / 16;
            if (@abs(float(t[389 + i]) - corner * fraction) > 1 or t[366 + i] > t[365 + i]) return null;
            const r = radius * fraction;
            pair.* = .{ r, r * (16384 - float(t[366 + i])) / 20480 };
        }
    } else return null;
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
    return .{
        .width = width,
        .height = height,
        .stride = width,
        .left = 0,
        .top = 0,
        .cx = cx,
        .cy = cy,
        .radius = radius,
        .planes = @splat(.{ 1, -a, -b, -c }),
    };
}

pub fn correct(allocator: std.mem.Allocator, table: []const u8, pixels: [][3]u16, width: usize, shadows: ?*@import("raw_shadows.zig").Grid) !void {
    const projection = compact(table, width, pixels.len / width) orelse return apply(table, pixels, width);
    apply(table, pixels, width);
    const source = try allocator.dupe([3]u16, pixels);
    defer allocator.free(source);
    try warp.cameraCrop(allocator, source, pixels, width, projection);
    if (shadows) |grid| grid.map = projection;
}

fn apply(table: []const u8, pixels: [][3]u16, width: usize) void {
    if (table.len % 2 != 0) return;
    const words = std.mem.bytesAsSlice(u16, table);
    const l = layout(words) orelse return;
    if (words.len < l.light + 2 * l.gap) return;
    if (words[l.header + 2] != 1) return;
    const strength = words[l.strength];
    // 70 is the normal in-camera amount. High ISO reduces the correction.
    if (strength == 0 or strength > 100 or words[l.pitch] == 0) return;
    // Compact cameras can use a denser grid than the adjacent colour
    // and distortion tables. Their first count spans the full light grid.
    const dense = l.gap == 115 and words[l.light - 3] > 23;
    const n: usize = if (l.gap == 6) 6 else if (dense) words[l.light - 3] else words[l.light - 2];
    if (!dense and n > 23) return;
    if (n < 2 or n > l.gap) return;
    const values = words[l.light..][0..n];
    const radii = words[l.light + l.gap ..][0..n];
    if (values[0] != 8191 or radii[0] != 0) return;
    for (1..n) |i| {
        if (radii[i] <= radii[i - 1] or radii[i] > 4600 or values[i] == 0 or values[i] > 8300) return;
    }

    // Pixel pitch in nm. One radial unit is about 5.31 micrometres.
    const w = float(words[l.pitch + 1]);
    const h = float(words[l.pitch + 2]);
    const corner = std.math.hypot(w, h) * float(words[l.pitch]) / 10625;
    if (w == 0 or h == 0 or corner > float(radii[n - 1])) return;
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
    const scale = 4096 / float(width * width + height * height);
    for (0..height) |y| {
        const dy = float(2 * y + 1) - float(height);
        for (pixels[y * width ..][0..width], 0..) |*pixel, x| {
            const dx = float(2 * x + 1) - float(width);
            const g = gain[@intFromFloat((dx * dx + dy * dy) * scale)];
            for (pixel) |*v| v.* = @intCast(@min(65535, (@as(u32, v.*) * g + 2048) >> 12));
        }
    }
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
    apply(table, &pixels, 15);
    try std.testing.expect(pixels[0][0] > 1500);
    try std.testing.expect(pixels[67][0] < 1020);
    try std.testing.expectEqual(pixels[0], pixels[149]);
    pixels = flat;
    data[2] = 0;
    apply(table, &pixels, 15);
    try std.testing.expectEqual(flat, pixels);
    data[2] = 1;
    data[186] = 1900;
    apply(table, &pixels, 15);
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
    try correct(std.testing.allocator, bytes, pixels, 256, null);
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
    try correct(std.testing.allocator, bytes, pixels, 256, null);
    try std.testing.expectEqual(16, pixels[0][1]);
    try std.testing.expectEqual(128, pixels[96 * 256 + 128][1]);
    table[392] = 45;
    try std.testing.expect(compact(bytes, 256, 192) == null);
    table[392] = 30;
    table[3] = 0;
    try std.testing.expect(compact(bytes, 256, 192) == null);
}
