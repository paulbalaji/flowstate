//! Detect truncated RAW files before reporting an unsupported layout.
const r6 = @import("r6_render.zig");
const gr3 = @import("gr3_dng.zig");
const iphone = @import("iphone_dng.zig");

/// Whether a reader knows this camera and layout but the picture is cut short.
/// Q3, ZR and converted R6 Mark III files report this once they are developed.
pub export fn sg_raw_damaged(bytes: ?[*]const u8, len: usize) bool {
    const data = (bytes orelse return false)[0..len];
    inline for (.{ @import("cr2_ifd.zig").parse, @import("cr2_ifd.zig").general, r6.inspect, gr3.parse, iphone.parse, @import("iphone_mosaic.zig").parse, @import("arw2_input.zig").parse }) |parse| {
        if (parse(data)) |_| {} else |err| if (err == error.DamagedFile) return true;
    }
    return false;
}

/// Byte range of a full-size camera JPEG that ImageIO would miss or resize.
pub export fn sg_camera_preview(bytes: [*]const u8, len: usize, start: *usize) isize {
    const data = bytes[0..len];
    const jpeg = @import("dng_warp.zig").q3Preview(data) catch |err| switch (err) {
        error.CroppedPreview => return -1,
        else => @import("arw2_input.zig").fullPreview(data) catch return 0,
    };
    if (!@import("std").mem.startsWith(u8, jpeg, "\xff\xd8\xff")) return 0;
    start.* = @intFromPtr(jpeg.ptr) - @intFromPtr(bytes);
    return @intCast(jpeg.len);
}

test "Canon damage includes zero offsets, dimensions and byte counts before decoding" {
    const std = @import("std");
    const file = @import("cr2_ifd.zig").fixture();
    try std.testing.expect(sg_raw_damaged(&file, 1024));
    for ([_]usize{ 12, 158, 3586, 3598 }) |offset| {
        var bad = file;
        @memset(bad[offset..][0..4], 0);
        try std.testing.expect(sg_raw_damaged(&bad, bad.len));
    }
    const empty_movie = "\x00\x00\x00\x0cftypcrx \x00\x00\x00\x00moov";
    try std.testing.expect(sg_raw_damaged(empty_movie, empty_movie.len));
}
