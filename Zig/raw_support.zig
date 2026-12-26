//! Which RAW files Develop can render with Adobe profiles. Swift asks here and
//! never branches on a camera. Add a camera to both functions together.
const std = @import("std");
const dng = @import("dng_warp.zig");
const gr3 = @import("gr3_dng.zig");

/// Catalogue hint for the profile picker. The file itself decides below.
pub export fn sg_raw_offered(model: ?[*:0]const u8, iso: i64) bool {
    const name = std.mem.trim(u8, std.mem.span(model orelse return false), " \t\r\n");
    if (std.mem.eql(u8, name, "RICOH GR III")) return true;
    return std.mem.eql(u8, name, "LEICA Q3") and iso >= 100 and iso <= 500;
}

/// Adobe Standard profile for a supported original, without ".dcp". Null
/// means the file is unsupported. Any later failure is an engine error.
pub export fn sg_raw_profile_name(bytes: ?[*]const u8, len: usize) ?[*:0]const u8 {
    const data = (bytes orelse return null)[0..len];
    if (gr3.parse(data)) |_| return "RICOH GR III Adobe Standard" else |_| {}
    if (dng.sg_q3_profile_supported(data.ptr, len)) return "LEICA Q3 Adobe Standard v2";
    return null;
}

// Edits store warmth, a distance from 6500 K where zero means As Shot. Treat
// it as a shift in mireds and apply that shift to the photo's own white. One
// setting then has the same strength in every light, for Sync and presets.
// Mireds flatten out at high values, so past 10000 K keep the slope at 10000 K.
// Every Kelvin value then stays in reach of a photo shot in tungsten light.
const bend = 10000.0;

pub export fn sg_white_kelvin(as_shot: f64, warmth: f64) f64 {
    if (warmth == 0) return as_shot;
    const setting = @max(1, 6500 + warmth);
    const mired = if (setting <= bend) 1e6 / setting else 1e6 / bend - (setting - bend) * 1e6 / (bend * bend);
    return 1e6 / std.math.clamp(1e6 / as_shot + mired - 1e6 / 6500.0, 1e6 / 50000.0, 1e6 / 2000.0);
}

/// The inverse, for a Kelvin slider. As Shot returns exactly zero.
pub export fn sg_white_warmth(as_shot: f64, kelvin: f64) f64 {
    // The slider shows whole numbers, so As Shot can be typed.
    if (@abs(kelvin - as_shot) < 0.5) return 0;
    const mired = 1e6 / kelvin - 1e6 / as_shot + 1e6 / 6500.0;
    const setting = if (mired >= 1e6 / bend) 1e6 / mired else bend + (1e6 / bend - mired) * bend * bend / 1e6;
    return setting - 6500;
}

test "Temp shifts the photo's own white and converts back" {
    const expect = std.testing.expectApproxEqAbs;
    try std.testing.expectEqual(5469.3, sg_white_kelvin(5469.3, 0));
    try std.testing.expectEqual(0, sg_white_warmth(5469.3, 5469));
    try expect(@as(f64, 2928.2), sg_white_kelvin(5469, -3300), 0.5);
    // A frame shot at 6500 K reads the stored value directly.
    try expect(@as(f64, 5500), sg_white_kelvin(6500, -1000), 1e-6);
    for ([_]f64{ 2600, 5469, 9000 }) |as_shot| {
        for ([_]f64{ 2000, 3200, 5500, 10000 }) |kelvin|
            try expect(kelvin, sg_white_kelvin(as_shot, sg_white_warmth(as_shot, kelvin)), 1e-6);
    }
    try expect(@as(f64, 2000), sg_white_kelvin(3000, -4500), 1e-6);
}

test "RAW support reads the camera and ISO from the catalogue, then the file" {
    try std.testing.expect(sg_raw_offered("RICOH GR III ", 0) and sg_raw_offered("LEICA Q3", 100) and sg_raw_offered("LEICA Q3", 500));
    for ([_]?[*:0]const u8{ null, "", "LEICA Q3 43", "RICOH GR IIIx" }) |model|
        try std.testing.expect(!sg_raw_offered(model, 200));
    try std.testing.expect(!sg_raw_offered("LEICA Q3", 99) and !sg_raw_offered("LEICA Q3", 501));
    const data = gr3.fixture();
    try std.testing.expectEqualStrings("RICOH GR III Adobe Standard", std.mem.span(sg_raw_profile_name(&data, data.len).?));
    try std.testing.expect(sg_raw_profile_name(&data, 8) == null and sg_raw_profile_name(null, 0) == null);
}
