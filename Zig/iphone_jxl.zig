//! ImageIO supplies the RGB16 data provider. Drawing into a graphics
//! context would convert the tile into the destination colour space.
const std = @import("std");
const macos = @import("builtin").os.tag == .macos;
const Ref = *const anyopaque;
extern fn CFDataCreate(allocator: ?Ref, data: [*]const u8, length: isize) ?Ref;
extern fn CFDataGetLength(data: Ref) isize;
extern fn CFDataGetBytePtr(data: Ref) ?[*]const u8;
extern fn CFRelease(value: Ref) void;
extern fn CGImageSourceCreateWithData(data: Ref, options: ?Ref) ?Ref;
extern fn CGImageSourceGetCount(source: Ref) usize;
extern fn CGImageSourceCreateImageAtIndex(source: Ref, index: usize, options: ?Ref) ?Ref;
extern fn CGImageGetWidth(image: Ref) usize;
extern fn CGImageGetHeight(image: Ref) usize;
extern fn CGImageGetBitsPerComponent(image: Ref) usize;
extern fn CGImageGetBitsPerPixel(image: Ref) usize;
extern fn CGImageGetBitmapInfo(image: Ref) u32;
extern fn CGImageGetBytesPerRow(image: Ref) usize;
extern fn CGImageGetDataProvider(image: Ref) ?Ref;
extern fn CGDataProviderCopyData(provider: Ref) ?Ref;

pub fn decode(bytes: []const u8, side: usize, out: [][3]u16) !void {
    if (!macos) return error.UnsupportedJxl;
    if (side == 0 or side > 65535 or !std.mem.startsWith(u8, bytes, "\x00\x00\x00\x0cJXL \x0d\x0a\x87\x0a") or out.len != side * side)
        return error.UnsupportedJxl;
    const data = CFDataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse return error.OutOfMemory;
    defer CFRelease(data);
    const source = CGImageSourceCreateWithData(data, null) orelse return error.InvalidJxl;
    defer CFRelease(source);
    if (CGImageSourceGetCount(source) != 1) return error.UnsupportedJxl;
    const image = CGImageSourceCreateImageAtIndex(source, 0, null) orelse return error.InvalidJxl;
    defer CFRelease(image);
    // kCGBitmapByteOrder16Little | kCGImageAlphaNoneSkipLast
    if (CGImageGetWidth(image) != side or CGImageGetHeight(image) != side or
        CGImageGetBitsPerComponent(image) != 16 or CGImageGetBitsPerPixel(image) != 64 or
        CGImageGetBitmapInfo(image) != 0x1005) return error.UnsupportedJxl;
    const stride = CGImageGetBytesPerRow(image);
    const pixels = CGDataProviderCopyData(CGImageGetDataProvider(image) orelse return error.InvalidJxl) orelse return error.InvalidJxl;
    defer CFRelease(pixels);
    if (stride < side * 8 or stride > @as(usize, @intCast(CFDataGetLength(pixels))) / side) return error.InvalidJxl;
    const raw = CFDataGetBytePtr(pixels) orelse return error.InvalidJxl;
    // Undo the full-range expansion before applying the DNG linearisation table.
    for (out, 0..) |*pixel, i| {
        const p = raw + (i / side) * stride + (i % side) * 8;
        for (pixel, 0..) |*v, c| v.* = std.mem.readInt(u16, p[2 * c ..][0..2], .little) >> 6;
    }
}

test "ImageIO preserves RGB order and low bits of ten-bit ProRAW codes" {
    if (!macos) return error.SkipZigTest;
    // Synthetic RGB codes shifted six places, losslessly encoded with
    // libjxl 0.11.1 as a 16-bit RGB container. No camera data.
    const hex =
        "0000000c4a584c200d0a870a00000014667479706a786c20000000006a786c2000000009" ++
        "6a786c6c0a000000436a786c63ff0a0810fc00142d0208040100b0004b188b15420a709e" ++
        "0ae0efdf05820018c0148002a0c0df511bc65de32ba200fea3a9012e0bff52df1d8f2e01";
    var bytes: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, hex);
    var pixels: [4][3]u16 = undefined;
    try decode(&bytes, 2, &pixels);
    try std.testing.expectEqual([4][3]u16{ .{ 0, 1023, 512 }, .{ 123, 64, 1018 }, .{ 655, 222, 345 }, .{ 19, 1, 509 } }, pixels);
}
