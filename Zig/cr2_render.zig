// Offline 5D Mark IV probe. Reconstruct only the primary sensor image.
const std = @import("std");
const pages = @import("pages.zig");
const cr2 = @import("cr2_ifd.zig");
const jpeg = @import("cr2_jpeg.zig");
const frame = @import("cr2_frame.zig");
const wrap = @import("sample.zig").wrap;
const output = @import("camera_export.zig");

pub fn unslice(scan: []const u16, sensor: []u16, stride: usize, regular: usize, count: usize) void {
    const height = scan.len / stride;
    for (0..count + 1) |i| {
        const left = i * regular;
        const span = if (i == count) stride - left else regular;
        for (0..height) |y| {
            @memcpy(sensor[y * stride + left ..][0..span], scan[left * height + y * span ..][0..span]);
        }
    }
}

pub fn decode(allocator: std.mem.Allocator, input: cr2.Input) ![]u16 {
    if (input.reduced != null) return error.ExpectedMosaic;
    const size = cr2.sensor_width * cr2.sensor_height;
    const scan = try pages.buffer(allocator, u16, size);
    defer pages.discard(allocator, scan);
    try jpeg.decode(input.payload, scan);
    const sensor = try pages.buffer(allocator, u16, size);
    unslice(scan, sensor, cr2.sensor_width, cr2.slice_width, 1);
    return sensor;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const relative = args.len == 4 and std.mem.eql(u8, args[3], "--relative");
    const detail = args.len == 4 and std.mem.eql(u8, args[3], "--mono-detail");
    const mono = detail or args.len == 4 and std.mem.eql(u8, args[3], "--mono-noise");
    if (args.len != 3 and !relative and !mono) return error.ExpectedCr2AndNewOutputDirectory;
    const io = init.io;
    const dir = std.Io.Dir.cwd();
    const allocator = std.heap.page_allocator;
    const bytes = try dir.readFileAlloc(io, args[1], allocator, .limited(256 << 20));
    defer allocator.free(bytes);
    const input = try cr2.parse(bytes);
    if (input.reduced) |r| {
        if (mono or relative) return error.ExpectedMosaic;
        const pixels = try r.cameraFrame(allocator, input.payload);
        defer allocator.free(pixels);
        const w = r.size.width();
        const h = r.size.height();
        const meta = try std.json.Stringify.valueAlloc(arena, .{
            .model = "Canon EOS 5D Mark IV",
            .orientation = input.orientation,
            .width = w,
            .height = h,
            .rawWidth = w,
            .rawHeight = h,
            .left = 0,
            .top = 0,
            .crop = [4]usize{ 0, 0, w, h },
            .black = [4]u16{ 0, 0, 0, 0 },
            .white = cr2.white,
            .neutral = input.neutral,
            .iso = input.iso,
            .rawCount = 1,
            .shotSelect = 0,
            .decoder = "flowstate-cr2",
            .demosaic = @as([]const u8, if (r.size == .medium) "mRAW" else "sRAW"),
        }, .{});
        return output.write(io, dir, args[2], pixels, meta);
    }
    const sensor = try decode(allocator, input);
    defer pages.discard(allocator, sensor);
    const pixels = try allocator.alloc([3]u16, cr2.active_width * cr2.active_height);
    defer allocator.free(pixels);
    const rows = sensor[cr2.top * cr2.sensor_width ..];
    const black = if (mono)
        try frame.developMono(detail, allocator, rows, cr2.sensor_width, cr2.left, wrap(pixels), input.neutral)
    else
        try frame.develop(rows, cr2.sensor_width, cr2.left, wrap(pixels), input.neutral, relative);
    const meta = try std.json.Stringify.valueAlloc(arena, .{
        .model = "Canon EOS 5D Mark IV",
        .orientation = input.orientation,
        .width = cr2.active_width,
        .height = cr2.active_height,
        .rawWidth = cr2.sensor_width,
        .rawHeight = cr2.sensor_height,
        .left = cr2.left,
        .top = cr2.top,
        .crop = [4]usize{ cr2.crop_x, cr2.crop_y, cr2.width, cr2.height },
        .black = black,
        .white = cr2.white,
        .neutral = input.neutral,
        .iso = input.iso,
        .rawCount = @as(u8, if (input.dual) 2 else 1),
        .shotSelect = 0,
        .decoder = "flowstate-cr2",
        .demosaic = @as([]const u8, if (detail) "5d4-mono-detail" else if (mono) "5d4-mono-noise" else if (relative) "5d4-relative" else "5d4-directional"),
    }, .{});
    try output.write(io, dir, args[2], pixels, meta);
}

test "Canon joins full-height slices after prediction, including the last row" {
    const scan = [_]u16{ 1, 2, 5, 6, 9, 10, 3, 4, 7, 8, 11, 12 };
    var sensor: [scan.len]u16 = undefined;
    unslice(&scan, &sensor, 4, 2, 1);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }, &sensor);
    unslice(&.{ 1, 2, 7, 8, 3, 4, 5, 6, 9, 10, 11, 12 }, &sensor, 6, 2, 1);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }, &sensor);
}

test {
    _ = cr2;
    _ = jpeg;
    _ = frame;
    _ = output;
}
