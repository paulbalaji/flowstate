// Preview probe. The front end supplies estimates, RGBX pixels and a spherical canvas.
const std = @import("std");
const Pipeline = opaque {};
const Canvas = extern struct { count: u32, width: u32, height: u32, left: i32, top: i32, focal: f32 };
const Camera = extern struct { width: u32, height: u32, offset: u32, gain: f32, projection: [9]f32 };
const band = 128;
extern fn prepare(source: [*:0]const u8, pixels: [*]const u8, length: usize, capacity: usize) ?*Pipeline;
extern fn render(*Pipeline, *const Canvas, [*]const Camera, u32, u32) ?[*]const u8;
extern fn release(*Pipeline) void;

fn receive(dest: []u8) !void {
    var pos: usize = 0;
    while (pos < dest.len) {
        const n = std.c.read(0, dest[pos..].ptr, dest.len - pos);
        if (n <= 0) return error.IncompleteInput;
        pos += @intCast(n);
    }
}

fn run() !void {
    var canvas: Canvas = undefined;
    try receive(std.mem.asBytes(&canvas));
    if (canvas.count < 2 or canvas.count > 32 or canvas.width == 0 or canvas.height == 0 or
        @as(usize, canvas.width) * canvas.height > 14_000_000 or canvas.width > 32768 or
        !std.math.isFinite(canvas.focal) or canvas.focal <= 0) return error.InvalidCanvas;
    var views: [32]Camera = undefined;
    const cameras = views[0..canvas.count];
    try receive(std.mem.sliceAsBytes(cameras));
    var count: u32 = 0;
    for (cameras) |*view| {
        if (view.width < 2 or view.height < 2 or view.width > 1024 or view.height > 1024 or
            !(view.gain > 0 and view.gain <= 4)) return error.InvalidView;
        for (view.projection) |v| if (!std.math.isFinite(v)) return error.InvalidView;
        view.offset = count;
        count += view.width * view.height;
    }
    const pixels = try std.heap.page_allocator.alloc(u8, count * 4 + canvas.width * canvas.height);
    defer std.heap.page_allocator.free(pixels);
    try receive(pixels);
    const pipeline = prepare(@embedFile("stitch.metal"), pixels.ptr, pixels.len, canvas.width * band * 4) orelse return error.MetalUnavailable;
    defer release(pipeline);
    var y: u32 = 0;
    while (y < canvas.height) : (y += band) {
        const rows = @min(canvas.height - y, band);
        const result = render(pipeline, &canvas, cameras.ptr, y, rows) orelse return error.MetalDispatchFailed;
        var bytes = result[0 .. canvas.width * rows * 4];
        while (bytes.len > 0) {
            const n = std.c.write(1, bytes.ptr, bytes.len);
            if (n <= 0) return error.OutputFailed;
            bytes = bytes[@intCast(n)..];
        }
    }
}

pub fn main() void {
    run() catch |err| {
        std.debug.print("Panorama preview failed ({s})\n", .{@errorName(err)});
        std.process.exit(1);
    };
}
