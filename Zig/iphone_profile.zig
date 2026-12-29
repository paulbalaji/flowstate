//! Apple Embedded Color Profile in linear iPhone DNGs.
//! The controlled Adobe Standard path ignores these two profile tags.
const std = @import("std");
const dng = @import("dng_warp.zig");
const iphone = @import("iphone_dng.zig");
const dcp = @import("dcp.zig");
const Curve = @import("dcp_curve.zig").Curve;

const rows = 12;
const cols = 16;
pub const points = 257;
const samples = rows * cols * points;
const map_bytes = 64 + 4 * samples;

// Sensor-order spacing and origin, in units of the full image extent.
// The embedded doubles have single-precision rounding.
const geometry = [4]f64{ 432.0 / 6048.0, 464.0 / 8064.0, 648.0 / 6048.0, 552.0 / 8064.0 };
const proportions = [5]f64{ 0.1063, 0.3576, 0.0361, 0, 0.5 };

const Axis = struct {
    first: usize,
    fraction: f64,

    fn at(value: f64, count: usize) Axis {
        const t = std.math.clamp(value, 0, @as(f64, @floatFromInt(count - 1)));
        const first = @min(@as(usize, @intFromFloat(t)), count - 2);
        return .{ .first = first, .fraction = t - @as(f64, @floatFromInt(first)) };
    }

    fn mix(self: Axis, a: f64, b: f64) f64 {
        return a + self.fraction * (b - a);
    }
};

pub const Profile = struct {
    row_count: usize,
    column_count: usize,
    width: usize,
    height: usize,
    curve: Curve,
    grid: []const f32,
    colour_grid: []const f32,
    tuning: @import("iphone_import.zig").Tuning = .new,
    position: [4]f64,
    weights: [5]f64,

    /// The camera, orientation and linear image layout are checked by
    /// iphone.parse. Only this treatment requires Apple's named profile.
    pub fn init(allocator: std.mem.Allocator, bytes: []const u8, input: *const iphone.Input) !Profile {
        const root = try dng.Ifd.root(bytes);
        if (!std.mem.eql(u8, try root.read(50936, 2, 29), "Apple Embedded Color Profile\x00"))
            return error.UnsupportedDng;
        return fromTags(allocator, root, try iphone.linearImage(root), input.tiles.height, input.tiles.width);
    }

    fn fromTags(allocator: std.mem.Allocator, root: dng.Ifd, raw: dng.Ifd, width: usize, height: usize) !Profile {
        if (dng.word(try raw.read(51110, 4, 1), raw.order) != 1) return error.UnsupportedDng;
        const tone = dcp.Curve{ .bytes = try root.read(50940, 11, 2 * points), .endian = root.order };
        // Curve.init also requires finite ordinates and the two SDR endpoints.
        var previous: f64 = -1;
        for (0..points) |i| {
            const x, const y = tone.at(i);
            if (x != @as(f64, @floatFromInt(i)) / (points - 1) or !(y >= previous)) return error.InvalidCurve;
            previous = y;
        }

        // ProfileGainTableMap is a big-endian stream with the gain index
        // varying fastest. It is independent of any lens shading opcode.
        const entry = raw.find(52525) orelse return error.MissingTag;
        const data = try raw.read(52525, 7, dng.word(entry[4..], raw.order));
        if (data.len < 64 or dng.word(data[40..], .big) != points) return error.UnsupportedDng;
        const ny: usize = dng.word(data, .big);
        const nx: usize = dng.word(data[4..], .big);
        if (ny < 2 or nx < 2 or ny * nx > (data.len - 64) / (4 * points) or data.len != 64 + ny * nx * points * 4) return error.UnsupportedDng;
        var position: [4]f64 = undefined;
        for (&position, 0..) |*value, i| {
            value.* = @bitCast(std.mem.readInt(u64, data[8 + 8 * i ..][0..8], .big));
            if (!std.math.isFinite(value.*) or @abs(value.*) > 1 or (i < 2 and value.* <= 0)) return error.UnsupportedDng;
        }

        // Apple splits the index equally between a luma estimate and
        // the maximum channel. Retain the file's absolute exposure scale.
        var weights: [5]f64 = undefined;
        var sum: f64 = 0;
        for (&weights, 0..) |*weight, i| {
            weight.* = @as(f32, @bitCast(dng.word(data[44 + 4 * i ..], .big)));
            sum += weight.*;
        }
        if (!(sum > 0 and std.math.isFinite(sum)) or weights[3] != 0) return error.UnsupportedDng;
        for (weights, proportions) |weight, expected| {
            if (@abs(weight / sum - expected) > 1e-7) return error.UnsupportedDng;
        }

        const grid = try allocator.alloc(f32, ny * nx * points);
        errdefer allocator.free(grid);
        for (grid, 0..) |*value, i| {
            value.* = @bitCast(dng.word(data[64 + 4 * i ..], .big));
            if (!(value.* > 0 and value.* <= 16)) return error.InvalidGain;
        }
        const curve = try Curve.init(allocator, tone);
        errdefer curve.deinit(allocator);
        return .{
            .width = width,
            .height = height,
            .curve = curve,
            .grid = grid,
            .colour_grid = try halfLocal(allocator, grid),
            .row_count = ny,
            .column_count = nx,
            .position = position,
            .weights = weights,
        };
    }

    // The file curve expects the full mean gain at each brightness.
    // Halve just the local differences, once per original.
    pub fn halfLocal(allocator: std.mem.Allocator, grid: []const f32) ![]f32 {
        const values = try allocator.alloc(f32, grid.len);
        var sums: [points]f64 = @splat(0);
        const cells = grid.len / points;
        for (0..cells) |i| {
            for (&sums, grid[i * points ..][0..points]) |*sum, v| sum.* += v;
        }
        for (&sums) |*sum| sum.* /= @floatFromInt(cells);
        for (values, grid, 0..) |*v, value, i| v.* = @floatCast((value + sums[i % points]) / 2);
        return values;
    }

    pub fn clone(self: Profile, allocator: std.mem.Allocator) !Profile {
        var copy = self;
        copy.grid = try allocator.dupe(f32, self.grid);
        errdefer allocator.free(copy.grid);
        copy.colour_grid = try allocator.dupe(f32, self.colour_grid);
        errdefer allocator.free(copy.colour_grid);
        copy.curve.knots = try allocator.dupe(@TypeOf(self.curve.knots[0]), self.curve.knots);
        return copy;
    }

    pub fn deinit(self: Profile, allocator: std.mem.Allocator) void {
        allocator.free(self.grid);
        allocator.free(self.colour_grid);
        self.curve.deinit(allocator);
    }

    fn sample(self: Profile, row: usize, col: usize, index: Axis) f64 {
        const i = (row * self.column_count + col) * points + index.first;
        return index.mix(self.grid[i], self.grid[i + 1]);
    }

    /// Upright coordinates, linear ProPhoto RGB after baseline exposure.
    /// Clamp the table index only. Multiplying the RGB by the returned gain
    /// before clipping lets the table compress highlights above one.
    pub fn gain(self: Profile, x: usize, y: usize, rgb: [3]f64) f64 {
        const sy, const sx, const oy, const ox = self.position;
        const full_width: f64 = @floatFromInt(self.width);
        const h: f64 = @floatFromInt(self.height);
        const row = Axis.at(((full_width - 0.5 - @as(f64, @floatFromInt(x))) / full_width - oy) / sy, self.row_count);
        const col = Axis.at(((@as(f64, @floatFromInt(y)) + 0.5) / h - ox) / sx, self.column_count);
        const w = self.weights;
        const t = w[0] * rgb[0] + w[1] * rgb[1] + w[2] * rgb[2] + w[4] * @max(rgb[0], rgb[1], rgb[2]);
        const index = Axis.at(t * (points - 1), points);
        const r = row.first;
        const c = col.first;
        const upper = col.mix(self.sample(r, c, index), self.sample(r, c + 1, index));
        const lower = col.mix(self.sample(r + 1, c, index), self.sample(r + 1, c + 1, index));
        return row.mix(upper, lower);
    }
};

const tone_offset = 56;
const map_offset = tone_offset + 8 * points;

fn putFloat(bytes: []u8, x: f32) void {
    std.mem.writeInt(u32, bytes[0..4], @bitCast(x), .big);
}

fn fixture() ![]u8 {
    const data = try std.testing.allocator.alloc(u8, map_offset + map_bytes);
    @memset(data, 0);
    data[9] = 1;
    dng.field(data, 10, .big, 50940, 11, 2 * points, tone_offset);
    data[27] = 2;
    dng.field(data, 28, .big, 51110, 4, 1, 1);
    dng.field(data, 40, .big, 52525, 7, map_bytes, map_offset);
    for (0..points) |i| {
        const x = @as(f32, @floatFromInt(i)) / (points - 1);
        putFloat(data[tone_offset + 8 * i ..], x);
        putFloat(data[tone_offset + 8 * i + 4 ..], x);
    }
    const map = data[map_offset..];
    std.mem.writeInt(u32, map[0..4], rows, .big);
    std.mem.writeInt(u32, map[4..8], cols, .big);
    std.mem.writeInt(u32, map[40..44], points, .big);
    for (geometry, 0..) |value, i| std.mem.writeInt(u64, map[8 + 8 * i ..][0..8], @bitCast(value), .big);
    for (proportions, 0..) |value, i| putFloat(map[44 + 4 * i ..], @floatCast(value / 2));
    for (0..samples) |i| putFloat(map[64 + 4 * i ..], 1 + @as(f32, @floatFromInt(i)) / 65536);
    return data;
}

fn readFixture(data: []const u8) !Profile {
    const root = try dng.Ifd.init(data, .big, 8);
    const raw = try dng.Ifd.init(data, .big, 26);
    return Profile.fromTags(std.testing.allocator, root, raw, 6048, 8064);
}

pub fn testProfile(comptime quadratic: bool) !Profile {
    const data = try fixture();
    defer std.testing.allocator.free(data);
    if (quadratic) {
        for (0..points) |i| {
            const x = @as(f32, @floatFromInt(i)) / (points - 1);
            putFloat(data[tone_offset + 8 * i + 4 ..], x * x);
        }
    }
    for (0..samples) |i| putFloat(data[map_offset + 64 + 4 * i ..], 1);
    return readFixture(data);
}

test "Apple profile rotates the grid, interpolates all axes and preserves unbounded RGB" {
    const data = try fixture();
    defer std.testing.allocator.free(data);
    const profile = try readFixture(data);
    defer profile.deinit(std.testing.allocator);
    const a = profile.grid[0];
    const b = profile.grid[samples - points];
    try std.testing.expectApproxEqAbs((b - a) / 2, profile.colour_grid[samples - points] - profile.colour_grid[0], 1e-6);
    try std.testing.expectApproxEqAbs(a + b, profile.colour_grid[samples - points] + profile.colour_grid[0], 1e-6);
    try std.testing.expectEqual(@as(f64, 0.5), profile.curve.eval(0.5));
    try std.testing.expectEqual(@as(f64, 1), profile.gain(6047, 0, @splat(0)));
    const last = 1.0 + @as(f64, samples - 1) / 65536.0;
    try std.testing.expectEqual(@as(f64, last), profile.gain(0, 8063, @splat(3)));
    // A linear ramp in the flat sample index makes all three axes observable.
    const row = (6047.5 - 3000 - 648) / 432.0;
    const col = (4000.5 - 552) / 464.0;
    const index = 256 * 0.5 * (0.1063 + 0.5) * 1.5;
    const expected = 1 + ((row * cols + col) * points + index) / 65536.0;
    try std.testing.expectApproxEqAbs(@as(f64, expected), profile.gain(3000, 4000, .{ 1.5, 0, 0 }), 1e-9);
}

test "Apple profile rejects a malformed curve, map, weights and black mode" {
    const data = try fixture();
    defer std.testing.allocator.free(data);
    try std.testing.expectError(error.InvalidOffset, readFixture(data[0 .. data.len - 1]));
    data[39] = 0;
    try std.testing.expectError(error.UnsupportedDng, readFixture(data));
    data[39] = 1;
    const tone = data[tone_offset..];
    putFloat(tone[12..], -1);
    try std.testing.expectError(error.InvalidCurve, readFixture(data));
    putFloat(tone[12..], 1.0 / 256.0);
    const map = data[map_offset..];
    for ([_]usize{ 3, 7, 43, 56 }) |i| {
        const saved = map[i];
        map[i] ^= 1;
        try std.testing.expectError(error.UnsupportedDng, readFixture(data));
        map[i] = saved;
    }
    putFloat(map[64..], 0);
    try std.testing.expectError(error.InvalidGain, readFixture(data));
    putFloat(map[64..], 1);
    putFloat(map[map_bytes - 4 ..], std.math.nan(f32));
    try std.testing.expectError(error.InvalidGain, readFixture(data));
}
