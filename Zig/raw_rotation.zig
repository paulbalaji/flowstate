//! Rotate only after sensor-space lens, gain-map and detail calculations.
const std = @import("std");
const dng = @import("dng_warp.zig");
const Pixel = [4]u16;

// Low bits are quarter turns clockwise. Bit 2 reflects the result
// horizontally. Metal uses the same order for reductions and gain maps.
pub const Rotation = enum(u3) {
    none,
    right,
    half,
    left,
    mirror,
    transpose,
    flip,
    transverse,

    const tags = [_]u16{ 1, 6, 3, 8, 2, 5, 4, 7 };

    pub fn fromTag(value: u16) !Rotation {
        for (tags, 0..) |v, i| if (v == value) return @fromBackingInt(@intCast(i));
        return error.InvalidOrientation;
    }

    pub fn tag(self: Rotation) u16 {
        return tags[@backingInt(self)];
    }

    fn preview(root: dng.Ifd) !Rotation {
        const field: u16 = if (root.find(513) != null) 513 else 273;
        const jpeg = try dng.region(root.data, try root.scalar(field), try root.scalar(if (field == 513) 514 else 279));
        const exif = try dng.jpegExif(jpeg) orelse return .none;
        return fromRoot(exif);
    }

    pub fn fromRoot(root: dng.Ifd) !Rotation {
        return fromTag(std.math.cast(u16, try root.scalar(274)) orelse return error.InvalidOrientation);
    }

    pub fn fromImage(root: dng.Ifd, raw: dng.Ifd) !Rotation {
        if (root.find(274) != null) return fromRoot(root);
        if (raw.find(274) != null) return fromRoot(raw);
        return preview(root) catch .none;
    }

    pub fn canon(root: dng.Ifd, image: dng.Ifd, maker: dng.Ifd) !Rotation {
        if (root.find(274) != null or image.find(274) != null) return fromImage(root, image);
        // Canon ShotInfo.AutoRotate, measured in clockwise quarter turns.
        const shot = maker.values(4, 3) catch &.{};
        if (shot.len >= 56) {
            const quarters = dng.short(shot[54..], maker.order);
            if (quarters <= 3) return @fromBackingInt(@intCast(quarters));
        }
        return preview(root) catch .none;
    }

    // The embedded iPhone profile works on a clockwise grid.
    pub fn afterClockwise(self: Rotation) Rotation {
        return @fromBackingInt((@backingInt(self) & 4) | ((@backingInt(self) -% 1) & 3));
    }

    // Canon and Ricoh filter portrait frames on an anticlockwise grid.
    pub fn afterPortrait(self: Rotation) Rotation {
        return switch (self) {
            .left => .none,
            .right => .half,
            .transpose => .flip,
            .transverse => .mirror,
            else => self,
        };
    }

    pub fn sideways(self: Rotation) bool {
        return @backingInt(self) & 1 != 0;
    }

    pub fn size(self: Rotation, width: usize, height: usize) [2]usize {
        return if (self.sideways()) .{ height, width } else .{ width, height };
    }

    pub fn inverse(self: Rotation) Rotation {
        return switch (self) {
            .right => .left,
            .left => .right,
            else => self,
        };
    }

    // Map a point on a w by h input grid to the turned grid.
    pub fn point(self: Rotation, x: usize, y: usize, w: usize, h: usize) [2]usize {
        return switch (self) {
            .none => .{ x, y },
            .right => .{ h - 1 - y, x },
            .half => .{ w - 1 - x, h - 1 - y },
            .left => .{ y, w - 1 - x },
            .mirror => .{ w - 1 - x, y },
            .transpose => .{ y, x },
            .flip => .{ x, h - 1 - y },
            .transverse => .{ h - 1 - y, w - 1 - x },
        };
    }

    pub fn index(self: Rotation, x: usize, y: usize, w: usize, h: usize) usize {
        const col, const row = self.point(x, y, w, h);
        return row * self.size(w, h)[0] + col;
    }

    pub fn matches(self: Rotation, w: usize, h: usize, width: usize, height: usize) bool {
        const cols, const rows = self.size(width, height);
        return w == cols and h == rows;
    }

    pub fn finish(self: Rotation, pixels: []Pixel, width: usize) c_int {
        self.apply(Pixel, pixels, width) catch return 5;
        return 0;
    }

    pub fn apply(self: Rotation, comptime T: type, pixels: []T, width: usize) !void {
        switch (self) {
            .none => {},
            .half => std.mem.reverse(T, pixels),
            .mirror, .flip => {
                if (self == .flip) std.mem.reverse(T, pixels);
                for (0..pixels.len / width) |y| std.mem.reverse(T, pixels[y * width ..][0..width]);
            },
            else => {
                const allocator = std.heap.page_allocator;
                const copy = try allocator.alloc(T, pixels.len);
                defer allocator.free(copy);
                self.turn(T, pixels, copy, width);
                @memcpy(pixels, copy);
            },
        }
    }

    pub fn turn(self: Rotation, comptime T: type, src: []const T, dst: []T, width: usize) void {
        const height = src.len / width;
        if (self == .left) return @import("raw_blocks.zig").rotateLeft(src, dst, width, width, height);
        std.debug.assert(src.len == dst.len and src.len % width == 0);
        for (0..height) |y| {
            for (src[y * width ..][0..width], 0..) |pixel, x|
                dst[self.index(x, y, width, height)] = pixel;
        }
    }
};

test "EXIF tags preserve corners on the sensor and clockwise grids" {
    const sample = [_]u8{ 1, 2, 3, 4, 5, 6 };
    const expected = [_][6]u8{
        sample,                .{ 4, 1, 5, 2, 6, 3 }, .{ 6, 5, 4, 3, 2, 1 }, .{ 3, 6, 2, 5, 1, 4 },
        .{ 3, 2, 1, 6, 5, 4 }, .{ 1, 4, 2, 5, 3, 6 }, .{ 4, 5, 6, 1, 2, 3 }, .{ 6, 3, 5, 2, 4, 1 },
    };
    for ([_]u16{ 1, 6, 3, 8, 2, 5, 4, 7 }, expected) |tag, correct| {
        const rotation = try Rotation.fromTag(tag);
        var result: [6]u8 = undefined;
        rotation.turn(u8, &sample, &result, 3);
        try std.testing.expectEqual(correct, result);
        rotation.afterClockwise().turn(u8, &expected[1], &result, 2);
        try std.testing.expectEqual(correct, result);
        for (correct, 0..) |v, i| {
            const w, const h = rotation.size(3, 2);
            try std.testing.expectEqual(v, sample[rotation.inverse().index(i % w, i / w, w, h)]);
        }
        if (rotation.sideways()) {
            rotation.afterPortrait().turn(u8, &expected[3], &result, 2);
            try std.testing.expectEqual(correct, result);
        }
        var pixels: [6]Pixel = undefined;
        for (&pixels, sample) |*p, x| p.* = @splat(x);
        try std.testing.expectEqual(0, rotation.finish(&pixels, 3));
        for (pixels, correct) |p, x| try std.testing.expectEqual(x, p[0]);
    }
    for ([_]u16{ 0, 9 }) |tag| try std.testing.expectError(error.InvalidOrientation, Rotation.fromTag(tag));
}
