const std = @import("std");
const dng = @import("dng.zig");
const edge = dng.edge;
const bytes = dng.tile_bytes;
const batch = 16;
const allocator = std.heap.page_allocator;

const Canvas = extern struct {
    count: u32,
    width: u32,
    height: u32,
    cols: u32,
    rows: u32,
    left: i32,
    top: i32,
    focal: f32,
    shade: f32,
    ev: f32,
    profile: u32,
    neutral: [3]f32,
};
const Camera = extern struct { width: u32, height: u32, index: u32, gain: f32, projection: [9]f32 };
const Tile = extern struct { x: u32, y: u32 };
const Pipeline = opaque {};
extern fn prepare([*:0]const u8, usize, usize, usize) ?*Pipeline;
extern fn buffer(*Pipeline, u32) [*]u8;
extern fn render(*Pipeline, *const Canvas, *const Camera, [*]const Tile, u32) bool;
extern fn release(*Pipeline) void;

fn receive(dest: []u8) !void {
    var pos: usize = 0;
    while (pos < dest.len) {
        const n = std.c.read(0, dest[pos..].ptr, dest.len - pos);
        if (n <= 0) return error.IncompleteInput;
        pos += @intCast(n);
    }
}

fn transfer(comptime writing: bool, data: []u8, offset: usize) !void {
    var pos: usize = 0;
    while (pos < data.len) {
        const op = if (writing) std.c.pwrite else std.c.pread;
        const n = op(1, data[pos..].ptr, data.len - pos, @intCast(offset + pos));
        if (n <= 0) return error.OutputFailed;
        pos += @intCast(n);
    }
}

fn run() !void {
    var p: Canvas = undefined;
    try receive(std.mem.asBytes(&p));
    if (p.count < 2 or p.count > 32 or @min(p.cols, p.rows) < 2 or @max(p.cols, p.rows) > 65535 or
        p.cols * p.rows > 14_000_000 or @min(p.width, p.height) < 2 or @max(p.width, p.height) > 65535 or
        p.width * p.height > 320_000_000 or !(p.focal >= 25 and p.focal <= 8000) or !(p.ev >= 0 and p.ev <= 8) or
        !(p.shade >= 0 and p.shade <= 1.2) or p.profile > 3) return error.InvalidCanvas;
    for (p.neutral) |v| if (!(v >= 0.001 and v <= 1)) return error.InvalidNeutral;
    var views: [32]Camera = undefined;
    const cameras = views[0..p.count];
    try receive(std.mem.sliceAsBytes(cameras));
    var capacity: usize = 0;
    for (cameras, 0..) |c, i| {
        if (@min(c.width, c.height) < 2 or @max(c.width, c.height) > 32768 or c.width * c.height > 50_000_000 or
            c.index != i or !(c.gain > 0 and c.gain <= 32)) return error.InvalidView;
        for (c.projection) |v| if (!std.math.isFinite(v) or @abs(v) > 1e7) return error.InvalidView;
        capacity = @max(capacity, c.width * c.height * 6);
    }
    const pipeline = prepare(@embedFile("stitch.metal"), capacity, batch * bytes, p.cols * p.rows) orelse return error.MetalUnavailable;
    defer release(pipeline);
    const labels = buffer(pipeline, 2)[0 .. p.cols * p.rows];
    try receive(labels);
    const across = (p.width + edge - 1) / edge;
    const count = across * ((p.height + edge - 1) / edge);
    const directory = if (p.profile == 0) try allocator.alloc(u8, 0) else try dng.header(allocator, p.width, p.height, count, p.profile, p.neutral, p.ev);
    defer allocator.free(directory);
    try transfer(true, directory, 0);
    // A bit per source in each output tile. Only tiles crossing a seam
    // need to read any pixels back. No full warped source or canvas.
    const masks = try allocator.alloc(u32, count);
    defer allocator.free(masks);
    for (masks, 0..) |*mask, i| {
        const x = @as(u32, @intCast(i % across)) * edge;
        const y = @as(u32, @intCast(i / across)) * edge;
        mask.* = 0;
        const right = (@min(x + edge, p.width) - 1) * p.cols / p.width;
        const bottom = (@min(y + edge, p.height) - 1) * p.rows / p.height;
        for (y * p.rows / p.height..bottom + 1) |row| {
            for (labels[row * p.cols + x * p.cols / p.width .. row * p.cols + right + 1]) |id| {
                if (id < p.count) mask.* |= @as(u32, 1) << @intCast(id) else if (p.profile != 0 or id != 255) return error.MissingCoverage;
            }
        }
        if (mask.* == 0) mask.* = 1; // Uncovered preview tile, still write the padding.
    }
    const output = buffer(pipeline, 1);
    for (cameras) |*c| {
        try receive(buffer(pipeline, 0)[0 .. c.width * c.height * 6]);
        const bit = @as(u32, 1) << @intCast(c.index);
        var tiles: [batch]Tile = undefined;
        var offsets: [batch]usize = undefined;
        var used: u32 = 0;
        for (masks, 0..) |mask, i| {
            if (mask & bit != 0) {
                tiles[used] = .{ .x = @intCast(i % across * edge), .y = @intCast(i / across * edge) };
                offsets[used] = directory.len + i * bytes;
                const dst = output[used * bytes ..][0..bytes];
                if (mask & (bit - 1) != 0) try transfer(false, dst, offsets[used]) else @memset(dst, 0);
                used += 1;
            }
            if (used == batch or (used > 0 and i + 1 == count)) {
                if (!render(pipeline, &p, c, &tiles, used)) return error.MetalDispatchFailed;
                for (0..used) |j| try transfer(true, output[j * bytes ..][0..bytes], offsets[j]);
                used = 0;
            }
        }
    }
}
pub fn main() void {
    run() catch |err| {
        std.debug.print("Panorama failed ({s})\n", .{@errorName(err)});
        std.process.exit(1);
    };
}
