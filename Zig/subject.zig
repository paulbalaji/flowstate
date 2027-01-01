//! One upright 8-bit alpha plane. The project hashes its kind, dimensions
//! and zlib stream. Only a render expands the plane to the source grid.
const std = @import("std");
const stroke = @import("brush_stroke.zig");
const alloc = std.heap.c_allocator;
const invalid = error.DamagedBrush;
pub const limit = 5 << 20;
const edge = 2048;
extern fn compress2([*]u8, *c_ulong, [*]const u8, c_ulong, c_int) c_int;
extern fn uncompress2([*]u8, *c_ulong, [*]const u8, *c_ulong) c_int;

const Image = struct {
    w: usize,
    h: usize,
    pixels: []u8,

    fn init(w: usize, h: usize) !Image {
        if (w == 0 or h == 0 or @max(w, h) > edge) return invalid;
        return .{ .w = w, .h = h, .pixels = try alloc.alloc(u8, w * h) };
    }

    fn encode(self: Image) !*stroke.Node {
        const data = try alloc.alloc(u8, self.pixels.len + 4096);
        defer alloc.free(data);
        std.mem.writeInt(u32, data[0..4], @intCast(self.w), .little);
        std.mem.writeInt(u32, data[4..8], @intCast(self.h), .little);
        var n = data.len - 8;
        if (compress2(data[8..].ptr, &n, self.pixels.ptr, self.pixels.len, 6) != 0) return invalid;
        return stroke.Node.subject(data[0 .. n + 8]);
    }

    fn decode(data: []const u8) !Image {
        if (data.len <= 8 or data.len > limit) return invalid;
        const image = try init(std.mem.readInt(u32, data[0..4], .little), std.mem.readInt(u32, data[4..8], .little));
        errdefer alloc.free(image.pixels);
        var n = image.pixels.len;
        var used = data.len - 8;
        if (uncompress2(image.pixels.ptr, &n, data[8..].ptr, &used) != 0 or n != image.pixels.len or used != data.len - 8) return invalid;
        return image;
    }
};

pub export fn sg_subject_create(w: usize, h: usize, pixels: [*]const f32, stride: usize) ?*stroke.Node {
    if (stride < w or stride > 65536) return null;
    const image = Image.init(w, h) catch return null;
    defer alloc.free(image.pixels);
    for (0..h) |y| for (0..w) |x| {
        const a = pixels[y * stride + x];
        if (!std.math.isFinite(a)) return null;
        image.pixels[y * w + x] = @intFromFloat(@round(std.math.clamp(a, 0, 1) * 255));
    };
    return image.encode() catch null;
}

pub fn validate(data: []const u8) !void {
    alloc.free((try Image.decode(data)).pixels);
}

const Axis = struct {
    a: usize,
    b: usize,
    t: f32,

    fn at(i: usize, count: usize, source: usize) Axis {
        const scale = @as(f32, @floatFromInt(source)) / @as(f32, @floatFromInt(count));
        const x = @max(0, (@as(f32, @floatFromInt(i)) + 0.5) * scale - 0.5);
        const a: usize = @intFromFloat(x);
        return .{ .a = a, .b = @min(a + 1, source - 1), .t = x - @floor(x) };
    }

    fn sample(self: Axis, row: anytype) f32 {
        return std.math.lerp(@as(f32, @floatFromInt(row[self.a])), @as(f32, @floatFromInt(row[self.b])), self.t);
    }
};

pub fn draw(data: []const u8, canvas: @import("brush.zig").Canvas) !void {
    const image = try Image.decode(data);
    defer alloc.free(image.pixels);
    try resize(u8, image.pixels, image.w, image.h, canvas);
}

pub fn resize(comptime T: type, source: []const T, width: usize, height: usize, canvas: @import("brush.zig").Canvas) !void {
    const columns = try alloc.alloc(Axis, canvas.width);
    defer alloc.free(columns);
    for (columns, 0..) |*column, i| column.* = .at(i, canvas.width, width);
    // The newly allocated shared buffer has no readers until bind returns.
    const pixels = @constCast(canvas.pixels);
    for (0..canvas.height) |j| {
        const y = Axis.at(j, canvas.height, height);
        const top = source[y.a * width ..];
        const bottom = source[y.b * width ..];
        for (columns, pixels[j * canvas.width ..][0..canvas.width]) |x, *p| {
            const scale = 65535 / std.math.maxInt(T);
            p.* = @intFromFloat(@round(scale * std.math.lerp(x.sample(top), x.sample(bottom), y.t)));
        }
    }
}

test "Subject preserves soft alpha and rejects oversized, truncated and trailing data" {
    const node = sg_subject_create(3, 2, &.{ 0, 0.25, 1, 0, 0.5, 0.75, 0, 0 }, 4).?;
    defer node.release();
    const image = try Image.decode(node.data);
    defer alloc.free(image.pixels);
    try std.testing.expectEqualSlices(u8, &.{ 0, 64, 255, 128, 191, 0 }, image.pixels);
    const bad = try std.testing.allocator.alloc(u8, node.data.len + 1);
    defer std.testing.allocator.free(bad);
    @memcpy(bad[0..node.data.len], node.data);
    bad[node.data.len] = 0;
    try std.testing.expectError(invalid, Image.decode(bad));
    try std.testing.expectError(invalid, Image.decode(bad[0 .. node.data.len - 1]));
    std.mem.writeInt(u32, bad[0..4], 0xffffffff, .little);
    try std.testing.expectError(invalid, Image.decode(bad[0..node.data.len]));
}
