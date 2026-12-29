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

// Keep the status and its explanation together. Only the status crosses
// the boundary at preparation time, so parallel imports need no shared state.
const dng_problems = [_]struct { reason: anyerror, message: [:0]const u8 }{
    .{ .reason = error.CheckedCamera, .message = "This DNG doesn’t match a supported layout for its camera." },
    .{ .reason = error.InvalidOpcode, .message = "This DNG contains an invalid image correction." },
    .{ .reason = error.UnsupportedDefectPattern, .message = "This DNG needs an unsupported correction for faulty pixels." },
    .{ .reason = error.UnsupportedBlackPattern, .message = "This DNG uses an unsupported pattern of black levels." },
    .{ .reason = error.MissingRawImage, .message = "This DNG has no full-size image." },
    .{ .reason = error.MultipleRawImages, .message = "This DNG has more than one full-size image." },
    .{ .reason = error.MissingOrientation, .message = "This DNG has no orientation." },
    .{ .reason = error.InvalidOrientation, .message = "This DNG has an unsupported orientation." },
    .{ .reason = error.ConflictingOrientation, .message = "This DNG records conflicting orientations." },
    .{ .reason = error.MissingWidth, .message = "This DNG has no image width." },
    .{ .reason = error.MissingHeight, .message = "This DNG has no image height." },
    .{ .reason = error.InvalidDimensions, .message = "This DNG has invalid or unsupported dimensions." },
    .{ .reason = error.MissingBitsPerSample, .message = "This DNG has no bit depth." },
    .{ .reason = error.MissingPhotometricInterpretation, .message = "This DNG has no colour layout." },
    .{ .reason = error.MissingTileWidth, .message = "This DNG has no tile width." },
    .{ .reason = error.MissingTileLength, .message = "This DNG has no tile height." },
    .{ .reason = error.MissingTileByteCounts, .message = "This DNG has no tile sizes." },
    .{ .reason = error.MissingImageOffsets, .message = "This DNG has no image locations." },
    .{ .reason = error.MissingStripByteCounts, .message = "This DNG has no image strip sizes." },
    .{ .reason = error.MissingCfaDimensions, .message = "This DNG has no colour filter dimensions." },
    .{ .reason = error.MissingCfaPattern, .message = "This DNG has no colour filter pattern." },
    .{ .reason = error.MissingColourMatrix, .message = "This DNG is missing the camera’s colour information." },
    .{ .reason = error.MissingSecondColourMatrix, .message = "This DNG has incomplete colour information." },
    .{ .reason = error.MissingFirstIlluminant, .message = "This DNG is missing the lighting information for its colours." },
    .{ .reason = error.MissingSecondIlluminant, .message = "This DNG has incomplete lighting information for its colours." },
    .{ .reason = error.IncompleteForwardMatrix, .message = "This DNG has incomplete colour calibration." },
    .{ .reason = error.MissingAsShotNeutral, .message = "This DNG has no As Shot white balance." },
    .{ .reason = error.InvalidNeutral, .message = "This DNG has an invalid or conflicting white balance." },
    .{ .reason = error.UnsupportedThirdIlluminant, .message = "flowstate can’t use this DNG’s colour profile. Try a conversion with a simpler profile." },
    .{ .reason = error.InvalidMatrix, .message = "This DNG has invalid colour calibration." },
    .{ .reason = error.UnsupportedCompression, .message = "This DNG uses unsupported compression." },
    .{ .reason = error.UnsupportedJpeg, .message = "This DNG uses an unsupported JPEG layout." },
    .{ .reason = error.ExpectedBayer2x2, .message = "This DNG uses an unsupported colour filter pattern." },
    .{ .reason = error.MonochromeCamera, .message = "Monochrome camera DNGs aren’t supported yet." },
    .{ .reason = error.UnsupportedCrop, .message = "This DNG uses an unsupported crop or scale." },
    .{ .reason = error.TruncatedBlock, .message = "The image data in this DNG is incomplete." },
    .{ .reason = error.InvalidExposure, .message = "This DNG records an invalid exposure adjustment." },
    .{ .reason = error.InvalidLinearisationTable, .message = "This DNG has invalid brightness information." },
    .{ .reason = error.InvalidBlackLevel, .message = "This DNG records an invalid black level." },
    .{ .reason = error.InvalidWhiteLevel, .message = "This DNG records an invalid white level." },
    .{ .reason = error.InvalidNoiseProfile, .message = "This DNG records invalid noise information." },
    .{ .reason = error.NonIntegralValue, .message = "flowstate can’t apply the exact crop or scale in this DNG." },
    .{ .reason = error.InvalidSample, .message = "Some pixel values are outside the range recorded in this DNG." },
    .{ .reason = error.InvalidDirectory, .message = "flowstate can’t read the image information in this DNG." },
    .{ .reason = error.UnsupportedJxl, .message = "flowstate can’t read this type of JPEG XL compression in a DNG." },
    .{ .reason = error.UnsupportedDngVersion, .message = "This DNG needs a newer version of the format." },
    .{ .reason = error.UnsupportedBitDepth, .message = "flowstate can’t read the bit depth of this DNG." },
    .{ .reason = error.UnsupportedSampleFormat, .message = "flowstate can’t read how this DNG stores pixel values." },
    .{ .reason = error.UnsupportedCalibration, .message = "flowstate can’t use this DNG’s colour information." },
    .{ .reason = error.UnsupportedInterleave, .message = "flowstate can’t read the order of the rows in this DNG." },
    .{ .reason = error.UnsupportedPlanarLayout, .message = "flowstate can’t read separate colour layers in this DNG." },
    .{ .reason = error.InvalidStrip, .message = "Part of the image in this DNG has the wrong size." },
};

pub fn dngStatus(reason: anyerror) c_int {
    const cause = switch (reason) {
        error.UnsupportedOpcode, error.UnsupportedOpcodeList1, error.UnsupportedOpcodeList2, error.UnsupportedOpcodeList3, error.UnsupportedOpcodeOrder, error.UnsupportedTangentialWarp => return 13,
        error.UnsupportedLight, error.InvalidRatio, error.UnsupportedProfile => error.UnsupportedCalibration,
        error.UnsupportedFillOrder, error.UnsupportedPredictor, error.UnsupportedTileLayout => error.UnsupportedCompression,
        error.InvalidOffset, error.Truncated => error.TruncatedBlock,
        else => reason,
    };
    for (dng_problems, 0..) |problem, i| if (cause == problem.reason) return @intCast(i + 15);
    return 5;
}

pub export fn sg_raw_problem(status: c_int) ?[*:0]const u8 {
    if (status < 15 or status >= 15 + dng_problems.len) return null;
    return dng_problems[@intCast(status - 15)].message.ptr;
}
