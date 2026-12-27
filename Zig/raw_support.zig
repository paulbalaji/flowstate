//! Detect truncated RAW files before reporting an unsupported layout.
const r6 = @import("r6_render.zig");
const gr3 = @import("gr3_dng.zig");
const iphone = @import("iphone_dng.zig");

/// Whether a reader knows this camera and layout but the picture is cut short.
/// Q3, ZR and converted R6 Mark III files report this once they are developed.
pub export fn sg_raw_damaged(bytes: ?[*]const u8, len: usize) bool {
    const data = (bytes orelse return false)[0..len];
    inline for (.{ @import("cr2_ifd.zig").parse, r6.inspect, gr3.parse, iphone.parse, @import("iphone_mosaic.zig").parse, @import("arw2_input.zig").parse }) |parse| {
        if (parse(data)) |_| {} else |err| if (err == error.DamagedFile) return true;
    }
    return false;
}
