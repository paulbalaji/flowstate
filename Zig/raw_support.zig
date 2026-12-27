//! Which RAW files Develop can render with Adobe profiles. Swift asks here and
//! never branches on a camera. Add a camera to both functions together.
const std = @import("std");
const dng = @import("dng_warp.zig");
const r6 = @import("r6_render.zig");
const gr3 = @import("gr3_dng.zig");
const iphone = @import("iphone_dng.zig");
const iphone_models = @import("dcp_neutral.zig").iphone_models;

/// Catalogue hint for the profile picker. The file itself decides below.
pub export fn sg_raw_offered(model: ?[*:0]const u8, iso: i64) bool {
    const name = std.mem.trim(u8, std.mem.span(model orelse return false), " \t\r\n");
    const limits = .{
        .{ "RICOH GR III", 0, std.math.maxInt(i64) }, .{ "iPhone 18 Pro", 0, std.math.maxInt(i64) },
        .{ "LEICA Q3", 100, 50000 },                  .{ "Canon EOS R6 Mark III", 100, 12800 },
        .{ "Canon EOS 5D Mark IV", 100, 6400 },       .{ "ILCE-7M4", 100, 6400 },
        .{ "NIKON ZR", 100, 400 },
    };
    inline for (limits) |limit| {
        if (std.mem.eql(u8, name, limit[0])) return iso >= limit[1] and iso <= limit[2];
    }
    return false;
}

/// Adobe Standard profile for a supported original, without ".dcp". Null
/// means the file is unsupported. Any later failure is an engine error.
pub export fn sg_raw_profile_name(bytes: ?[*]const u8, len: usize) ?[*:0]const u8 {
    const data = (bytes orelse return null)[0..len];
    var size: [2]usize = undefined;
    if (@import("sdr_profile.zig").sg_gr3_profile_supported(data.ptr, len, false)) return "RICOH GR III Adobe Standard";
    if (dng.sg_q3_profile_supported(data.ptr, len, false)) return "LEICA Q3 Adobe Standard v2";
    if (@import("arw2_input.zig").sg_a7iv_profile_supported(data.ptr, len, false)) return "Sony ILCE-7M4 Adobe Standard";
    if (@import("zr_correct.zig").sg_zr_profile_supported(data.ptr, len, false)) return "Nikon ZR Adobe Standard";
    if (@import("cr2_ifd.zig").sg_5d4_profile_supported(data.ptr, len, false)) return "Canon EOS 5D Mark IV Adobe Standard";
    if (r6.sg_r6_dimensions(data.ptr, len, &size[0], &size[1])) return "Canon EOS R6 Mark III Adobe Standard";
    const module = std.mem.span(iphone.sg_iphone_profile_model(data.ptr, data.len) orelse return null);
    inline for (iphone_models) |model| {
        if (std.mem.eql(u8, module, model)) return "Apple " ++ model ++ " Adobe Standard";
    }
    return null;
}

/// Whether a reader knows this camera and layout but the picture is cut short.
/// Q3, ZR and converted R6 Mark III files report this once they are developed.
pub export fn sg_raw_damaged(bytes: ?[*]const u8, len: usize) bool {
    const data = (bytes orelse return false)[0..len];
    inline for (.{ @import("cr2_ifd.zig").parse, r6.inspect, gr3.parse, iphone.parse, @import("iphone_mosaic.zig").parse, @import("arw2_input.zig").parse }) |parse| {
        if (parse(data)) |_| {} else |err| if (err == error.DamagedFile) return true;
    }
    return false;
}

test "RAW support reads the camera and ISO from the catalogue, then the file" {
    try std.testing.expect(sg_raw_offered("RICOH GR III ", 0) and sg_raw_offered("LEICA Q3", 100) and sg_raw_offered("LEICA Q3", 50000));
    for ([_]?[*:0]const u8{ null, "", "LEICA Q3 43", "RICOH GR IIIx" }) |model|
        try std.testing.expect(!sg_raw_offered(model, 200));
    try std.testing.expect(!sg_raw_offered("LEICA Q3", 99) and !sg_raw_offered("LEICA Q3", 50001));
    try std.testing.expect(sg_raw_offered("ILCE-7M4", 6400) and sg_raw_offered("Canon EOS 5D Mark IV", 100) and !sg_raw_offered("NIKON ZR", 401));
    const data = gr3.fixture();
    try std.testing.expectEqualStrings("RICOH GR III Adobe Standard", std.mem.span(sg_raw_profile_name(&data, data.len).?));
    try std.testing.expect(sg_raw_profile_name(&data, 8) == null and sg_raw_profile_name(null, 0) == null);
}
