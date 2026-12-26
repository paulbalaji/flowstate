//! Which RAW files Develop can render with Adobe profiles. Swift asks here and
//! never branches on a camera. Add a camera to both functions together.
const std = @import("std");
const dng = @import("dng_warp.zig");
const gr3 = @import("gr3_dng.zig");
const iphone = @import("iphone_dng.zig");
const iphone_models = @import("dcp_neutral.zig").iphone_models;

/// Catalogue hint for the profile picker. The file itself decides below.
pub export fn sg_raw_offered(model: ?[*:0]const u8, iso: i64) bool {
    const name = std.mem.trim(u8, std.mem.span(model orelse return false), " \t\r\n");
    if (std.mem.eql(u8, name, "RICOH GR III") or std.mem.eql(u8, name, "iPhone 18 Pro")) return true;
    if (std.mem.eql(u8, name, "ILCE-7M4")) return iso == 100 or iso == 250;
    if (std.mem.eql(u8, name, "NIKON ZR")) return iso == 100;
    return std.mem.eql(u8, name, "LEICA Q3") and iso >= 100 and iso <= 500;
}

/// Adobe Standard profile for a supported original, without ".dcp". Null
/// means the file is unsupported. Any later failure is an engine error.
pub export fn sg_raw_profile_name(bytes: ?[*]const u8, len: usize) ?[*:0]const u8 {
    const data = (bytes orelse return null)[0..len];
    if (gr3.parse(data)) |_| return "RICOH GR III Adobe Standard" else |_| {}
    if (dng.sg_q3_profile_supported(data.ptr, len)) return "LEICA Q3 Adobe Standard v2";
    if (@import("arw2_input.zig").sg_a7iv_profile_supported(data.ptr, len)) return "Sony ILCE-7M4 Adobe Standard";
    if (@import("zr_correct.zig").sg_zr_profile_supported(data.ptr, len)) return "Nikon ZR Adobe Standard";
    const phone = iphone.parse(data) catch return null;
    inline for (iphone_models) |model| {
        if (std.mem.eql(u8, phone.model, model)) return "Apple " ++ model ++ " Adobe Standard";
    }
    return null;
}

test "RAW support reads the camera and ISO from the catalogue, then the file" {
    try std.testing.expect(sg_raw_offered("RICOH GR III ", 0) and sg_raw_offered("LEICA Q3", 100) and sg_raw_offered("LEICA Q3", 500));
    for ([_]?[*:0]const u8{ null, "", "LEICA Q3 43", "RICOH GR IIIx" }) |model|
        try std.testing.expect(!sg_raw_offered(model, 200));
    try std.testing.expect(!sg_raw_offered("LEICA Q3", 99) and !sg_raw_offered("LEICA Q3", 501));
    try std.testing.expect(sg_raw_offered("ILCE-7M4", 250) and !sg_raw_offered("ILCE-7M4", 200) and !sg_raw_offered("NIKON ZR", 200));
    const data = gr3.fixture();
    try std.testing.expectEqualStrings("RICOH GR III Adobe Standard", std.mem.span(sg_raw_profile_name(&data, data.len).?));
    try std.testing.expect(sg_raw_profile_name(&data, 8) == null and sg_raw_profile_name(null, 0) == null);
}
