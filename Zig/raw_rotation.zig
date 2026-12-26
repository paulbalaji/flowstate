//! Rotate only after sensor-space lens, gain-map and detail calculations.
const std = @import("std");
const dng = @import("dng_warp.zig");
const cr3 = @import("r6_container.zig");
const Pixel = [4]u16;

pub const Rotation = enum(u2) {
    none,
    right,
    half,
    left,

    pub fn fromTag(value: u16) !Rotation {
        return switch (value) {
            1 => .none,
            6 => .right,
            3 => .half,
            8 => .left,
            else => error.InvalidOrientation,
        };
    }

    pub fn tag(self: Rotation) u16 {
        return ([_]u16{ 1, 6, 3, 8 })[@backingInt(self)];
    }

    pub fn fromRoot(root: dng.Ifd) !Rotation {
        return fromTag(dng.short(try root.read(274, 3, 1), root.order));
    }

    // The embedded iPhone profile works on a clockwise grid.
    pub fn afterClockwise(self: Rotation) Rotation {
        return @fromBackingInt(@intCast(@backingInt(self) -% 1));
    }

    pub fn size(self: Rotation, width: usize, height: usize) [2]usize {
        return if (self == .left or self == .right) .{ height, width } else .{ width, height };
    }

    pub fn matches(self: Rotation, w: usize, h: usize, width: usize, height: usize) bool {
        const cols, const rows = self.size(width, height);
        return w == cols and h == rows;
    }

    pub fn finish(self: Rotation, pixels: []Pixel, width: usize) c_int {
        switch (self) {
            .none => {},
            .half => std.mem.reverse(Pixel, pixels),
            .right, .left => {
                const allocator = std.heap.page_allocator;
                const copy = allocator.alloc(Pixel, pixels.len) catch return 5;
                defer allocator.free(copy);
                self.turn(Pixel, pixels, copy, width);
                @memcpy(pixels, copy);
            },
        }
        return 0;
    }

    pub fn turn(self: Rotation, comptime T: type, src: []const T, dst: []T, width: usize) void {
        const height = src.len / width;
        std.debug.assert(src.len == dst.len and src.len % width == 0);
        for (0..height) |y| {
            for (src[y * width ..][0..width], 0..) |pixel, x| {
                const i = switch (self) {
                    .none => y * width + x,
                    .right => x * height + height - 1 - y,
                    .half => (height - 1 - y) * width + width - 1 - x,
                    .left => (width - 1 - x) * height + y,
                };
                dst[i] = pixel;
            }
        }
    }
};

// A dimension hint for fixed-size profile exports. Each decoder checks
// the orientation again against the actual output before writing.
pub export fn sg_raw_portrait(bytes: [*]const u8, len: usize) bool {
    const data = bytes[0..len];
    const rot = if (len >= 8 and std.mem.eql(u8, data[4..8], "ftyp")) blk: {
        const boxes = cr3.parse(data) catch return false;
        break :blk Rotation.fromTag(dng.short(cr3.field(boxes.cmt1, 274, 3, 1) catch return false, .little)) catch return false;
    } else blk: {
        const order = dng.byteOrder(data) catch return false;
        const root = dng.Ifd.init(data, order, dng.word(data[4..], order)) catch return false;
        break :blk Rotation.fromRoot(root) catch return false;
    };
    return rot == .right or rot == .left;
}

test "unmirrored EXIF tags preserve corners on the sensor and clockwise grids" {
    const sample = [_]u8{ 1, 2, 3, 4, 5, 6 };
    const expected = [_][6]u8{ sample, .{ 4, 1, 5, 2, 6, 3 }, .{ 6, 5, 4, 3, 2, 1 }, .{ 3, 6, 2, 5, 1, 4 } };
    for ([_]u16{ 1, 6, 3, 8 }, expected) |tag, correct| {
        const rotation = try Rotation.fromTag(tag);
        var result: [6]u8 = undefined;
        rotation.turn(u8, &sample, &result, 3);
        try std.testing.expectEqual(correct, result);
        rotation.afterClockwise().turn(u8, &expected[1], &result, 2);
        try std.testing.expectEqual(correct, result);
        var pixels: [6]Pixel = undefined;
        for (&pixels, sample) |*p, x| p.* = @splat(x);
        try std.testing.expectEqual(0, rotation.finish(&pixels, 3));
        for (pixels, correct) |p, x| try std.testing.expectEqual(x, p[0]);
    }
    for ([_]u16{ 0, 2, 4, 5, 7, 9 }) |tag| try std.testing.expectError(error.InvalidOrientation, Rotation.fromTag(tag));
}
