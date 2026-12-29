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
extern const kCGImagePropertyDepth: Ref;
extern fn CGImageSourceCopyPropertiesAtIndex(source: Ref, index: usize, options: ?Ref) ?Ref;
extern fn CFDictionaryGetValue(dictionary: Ref, key: Ref) ?Ref;
extern fn CFNumberGetValue(number: Ref, kind: isize, value: *i32) bool;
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
    // A 16-bit provider may contain expanded samples. Check the encoded depth too.
    const properties = CGImageSourceCopyPropertiesAtIndex(source, 0, null) orelse return error.InvalidJxl;
    defer CFRelease(properties);
    const depth = CFDictionaryGetValue(properties, kCGImagePropertyDepth) orelse return error.UnsupportedJxl;
    var bits: i32 = 0;
    if (!CFNumberGetValue(depth, 3, &bits) or bits != 16) return error.UnsupportedJxl; // kCFNumberSInt32Type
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
    // The 16-bit tile stores the DNG's ten-bit indices as integers.
    // DNG 1.7.1 p. 99 maps an overshoot to the last table entry.
    for (out, 0..) |*pixel, i| {
        const p = raw + (i / side) * stride + (i % side) * 8;
        for (pixel, 0..) |*v, c| v.* = @min(std.mem.readInt(u16, p[2 * c ..][0..2], .little), 1023);
    }
}

test "JPEG XL ProRAW linearises stored codes and saturates past the last entry" {
    if (!macos) return error.SkipZigTest;
    const phone = @import("iphone_dng.zig");
    const field = @import("dng_warp.zig").field;
    var data = phone.fixture(@import("dcp_neutral.zig").iphone_models[0]);
    // One 8x8 tile, each row the same RGB ramp. libjxl 0.11.1, lossless
    // unsigned 16-bit container, including values beyond ten bits.
    const hex =
        "0000000c4a584c200d0a870a00000014667479706a786c20000000006a786c2000000009" ++
        "6a786c6c0a000000586a786c63ff0a41f00350b4080804010008014b18938e8383192816" ++
        "5a9d08df36111d4e1dcf615223286845bf39ea0281005c0039d15e07c86719699a7eebf8" ++
        "ad7efffdfbf7b258bb7a00bbaa0200000000000000";
    field(&data, 70, .big, 50706, 1, 4, 0x01070000);
    field(&data, 214, .big, 256, 4, 1, 8);
    field(&data, 226, .big, 257, 4, 1, 8);
    field(&data, 250, .big, 259, 3, 1, 52546 << 16);
    field(&data, 298, .big, 322, 4, 1, 8);
    field(&data, 310, .big, 323, 4, 1, 8);
    field(&data, 322, .big, 324, 4, 1, 2780);
    field(&data, 334, .big, 325, 4, 1, hex.len / 2);
    _ = try std.fmt.hexToBytes(data[2780..], hex);
    const input = try phone.parse(&data);
    const pixels = try @import("iphone_frame.zig").cameraFrame(std.testing.allocator, &input);
    defer std.testing.allocator.free(pixels);
    // Clockwise rotation turns each original column into a row.
    const codes = [_][3]u16{
        .{ 0, 1, 2 },       .{ 3, 15, 16 },     .{ 63, 64, 65 },       .{ 127, 175, 255 },
        .{ 256, 511, 512 }, .{ 600, 744, 800 }, .{ 1019, 1022, 1023 }, .{ 1023, 1023, 1023 },
    };
    for (pixels, 0..) |pixel, i| {
        for (pixel, codes[i / 8]) |value, code| try std.testing.expectEqual(input.lut[code], value);
    }
}

test "JPEG XL refuses expanded twelve-bit codes before linearisation" {
    if (!macos) return error.SkipZigTest;
    // Lossless 8x8 RGB12, libjxl 0.11.1. ImageIO expands 64 to 1024 in RGB16.
    const hex =
        "0000000c4a584c200d0a870a00000014667479706a786c20000000006a786c2000000032" ++
        "6a786c63ff0a416040d1220804010074004b188b154299b1cd82fe0221001c58bf77f695" ++
        "69a58000000000000000";
    var bytes: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, hex);
    var pixels: [64][3]u16 = undefined;
    try std.testing.expectError(error.UnsupportedJxl, decode(&bytes, 8, &pixels));
}
