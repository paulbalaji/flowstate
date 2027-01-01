//! Where a frame holds rebuilt light. Near white every photo fades to grey,
//! because full colours say nothing about their hue. Rebuilt ones do, so the
//! fade stops around them. Everywhere else light still ends at sensor white,
//! as interpolation and lens corrections can pass it by a little, and a photo
//! looks as it always did.
const std = @import("std");
const Rotation = @import("raw_rotation.zig").Rotation;

/// Cells along each edge, in the order of the stored pixels. Fit, a section
/// and an export read the same ones.
pub const side = 128;
/// The cells of a mosaic with sites that gained light.
pub const Sites = [side * side]bool;

/// A lens correction moves light by up to about this share of the way from
/// the centre. The sites are found before it.
const shift = 0.06;

/// What all photos without rebuilt light share. `free` leaves it alone.
pub const none: Area = .{};

/// Where the pixels of a section lie in the whole frame, in the order of the
/// stored pixels. A section reads the cells by its place in the photo.
pub const Part = struct {
    left: usize = 0,
    top: usize = 0,
    cols: usize,
    rows: usize,
    width: usize,
    height: usize,

    pub fn whole(width: usize, height: usize) Part {
        return .{ .cols = width, .rows = height, .width = width, .height = height };
    }

    /// The same pixel in the whole frame.
    pub fn index(self: Part, i: usize) usize {
        return (self.top + i / self.cols) * self.width + self.left + i % self.cols;
    }
};

/// 16 KB, so it lives on the heap and travels by pointer. Photos are read on
/// worker threads with a stack of 512 KB.
pub const Area = struct {
    /// 255 where light was rebuilt, 0 where nothing was.
    cells: [side * side]u8 = @splat(0),

    /// Full in every cell with such a site and the next one, and in as many
    /// more as the lens can move it. Gone three cells further.
    pub fn around(self: *Area, sites: *const Sites) void {
        // How many cells away the nearest one is, in two passes.
        const away = &self.cells;
        for (away, sites) |*n, hit| n.* = if (hit) 0 else side;
        for (0..side * side) |i| {
            const x = i % side;
            if (x > 0) away[i] = @min(away[i], away[i - 1] + 1);
            if (i >= side) for (away[i - side - @intFromBool(x > 0) ..][0 .. 1 + @as(usize, @intFromBool(x > 0)) + @intFromBool(x + 1 < side)]) |n| {
                away[i] = @min(away[i], n + 1);
            };
        }
        var i: usize = side * side;
        while (i > 0) {
            i -= 1;
            const x = i % side;
            if (x + 1 < side) away[i] = @min(away[i], away[i + 1] + 1);
            if (i + side < side * side) for (away[i + side - @intFromBool(x > 0) ..][0 .. 1 + @as(usize, @intFromBool(x > 0)) + @intFromBool(x + 1 < side)]) |n| {
                away[i] = @min(away[i], n + 1);
            };
        }
        for (away, 0..) |*v, k| {
            const x = @as(f32, @floatFromInt(k % side)) + 0.5 - side / 2;
            const y = @as(f32, @floatFromInt(k / side)) + 0.5 - side / 2;
            const reach = 1 + shift * @sqrt(x * x + y * y);
            v.* = @intFromFloat(@round(255 * std.math.clamp(1 - (@as(f32, @floatFromInt(v.*)) - reach) / 3, 0, 1)));
        }
    }

    pub fn free(self: *const Area, allocator: std.mem.Allocator) void {
        if (self != &none) allocator.destroy(self);
    }

    /// The same cells for a frame that has been turned.
    pub fn turned(self: *const Area, allocator: std.mem.Allocator, rotation: Rotation) !*const Area {
        if (self == &none) return self;
        const out = try allocator.create(Area);
        for (0..side) |y| for (0..side) |x| {
            out.cells[y * side + x] = self.cells[rotation.inverse().index(x, y, side, side)];
        };
        return out;
    }

    /// The cells of a part of the frame, which starts at `from`.
    pub fn part(self: *const Area, allocator: std.mem.Allocator, frame: [2]usize, from: [2]usize, size: [2]usize) !*const Area {
        if (self == &none or std.meta.eql(frame, size)) return self.turned(allocator, .none);
        const out = try allocator.create(Area);
        for (&out.cells, 0..) |*v, i| {
            const x = from[0] + (2 * (i % side) + 1) * size[0] / (2 * side);
            const y = from[1] + (2 * (i / side) + 1) * size[1] / (2 * side);
            v.* = @intFromFloat(@round(255 * self.at(y * frame[0] + x, frame[0], frame[1])));
        }
        return out;
    }

    /// How much of one stored pixel's light above white is real, from 0 to 1.
    pub fn at(self: *const Area, i: usize, width: usize, height: usize) f64 {
        const x = place(i % width, width);
        const y = place(i / width, height);
        const col: usize = @intFromFloat(x);
        const row: usize = @intFromFloat(y);
        const u = x - @as(f64, @floatFromInt(col));
        const v = y - @as(f64, @floatFromInt(row));
        const right = @min(side - 1, col + 1);
        const below = @min(side - 1, row + 1);
        const top = (1 - u) * self.cell(col, row) + u * self.cell(right, row);
        const bottom = (1 - u) * self.cell(col, below) + u * self.cell(right, below);
        return ((1 - v) * top + v * bottom) / 255;
    }

    fn cell(self: *const Area, col: usize, row: usize) f64 {
        return @floatFromInt(self.cells[row * side + col]);
    }

    fn place(i: usize, n: usize) f64 {
        return std.math.clamp((@as(f64, @floatFromInt(i)) + 0.5) * side / @as(f64, @floatFromInt(n)) - 0.5, 0, side - 1);
    }
};

test "the area is full around rebuilt light, ends softly and leaves the rest alone" {
    const w = 512;
    const h = 384;
    var sites: Sites = @splat(false);
    var area: Area = undefined;
    area.around(&sites);
    try std.testing.expectEqual(none, area);
    sites[63 * side + 75] = true;
    area.around(&sites);
    var last: f64 = 1;
    for (300..w) |x| {
        const full = area.at(190 * w + x, w, h);
        try std.testing.expect(full <= last and last - full < 0.1);
        if (x < 306) try std.testing.expectEqual(1, full);
        if (x > 324) try std.testing.expectEqual(0, full);
        last = full;
    }
    // Every cell counts from its nearest site, in all directions alike.
    for (0..side) |y| for (0..side) |x| {
        const far = @max(@abs(@as(i32, @intCast(x)) - 75), @abs(@as(i32, @intCast(y)) - 63));
        if (far <= 1) try std.testing.expectEqual(255, area.cells[y * side + x]);
        if (far >= 10) try std.testing.expectEqual(0, area.cells[y * side + x]);
        if (far <= 3) try std.testing.expect(area.cells[y * side + x] > 0);
    };
    // Turned upright, the same pixel keeps its cell.
    const allocator = std.testing.allocator;
    const upright = try area.turned(allocator, .right);
    defer upright.free(allocator);
    const x = h - 1 - 190;
    try std.testing.expectEqual(area.at(190 * w + 300, w, h), upright.at(300 * h + x, h, w));
    // So it does in a crop.
    const crop = try area.part(allocator, .{ w, h }, .{ 200, 100 }, .{ 256, 192 });
    defer crop.free(allocator);
    try std.testing.expectApproxEqAbs(area.at(190 * w + 318, w, h), crop.at(90 * 256 + 118, 256, 192), 0.05);
    try std.testing.expectEqual(1, crop.at(90 * 256 + 100, 256, 192));
    const whole = try area.part(allocator, .{ w, h }, .{ 0, 0 }, .{ w, h });
    defer whole.free(allocator);
    try std.testing.expectEqual(area, whole.*);
}
