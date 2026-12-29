//! Detect truncated RAW files before reporting an unsupported layout.
const r6 = @import("r6_render.zig");
const gr3 = @import("gr3_dng.zig");
const iphone = @import("iphone_dng.zig");

// Restrict new imports only. Existing projects and relinking always use
// every available reader, including ones still awaiting colour checks.
pub export fn sg_raw_import(format: [*:0]const u8, bytes: ?[*]const u8, len: usize) bool {
    const std = @import("std");
    const ext = std.mem.span(format);
    const formats = [_]struct { extension: []const u8, general: bool }{
        .{ .extension = "DNG", .general = true },
        .{ .extension = "ARW", .general = false },
    };
    for (formats) |entry| {
        if (std.ascii.eqlIgnoreCase(ext, entry.extension) and !entry.general) {
            const root = @import("dng_warp.zig").Ifd.root((bytes orelse return false)[0..len]) catch return false;
            const model = root.cameraName() catch return false;
            return @import("camera_profiles.zig").find(model, ext) != null;
        }
    }
    return true;
}

/// A recognised container can fail before its reader even reaches the
/// camera calibration. Diagnose broken storage separately from support.
pub export fn sg_raw_damaged(bytes: ?[*]const u8, len: usize) bool {
    const data = (bytes orelse return false)[0..len];
    if (@import("cr2_ifd.zig").parse(data)) |_| {} else |err| switch (err) {
        error.InvalidOffset, error.DamagedFile => return true,
        else => {},
    }
    inline for (.{ @import("cr2_ifd.zig").general, r6.inspect, gr3.parse, iphone.parse, @import("iphone_mosaic.zig").parse, @import("arw2_input.zig").parse }) |parse| {
        if (parse(data)) |_| {} else |err| if (err == error.DamagedFile) return true;
    }
    return @import("dng_reader.zig").damagedStorage(data) catch |err| switch (err) {
        error.InvalidOffset, error.TruncatedBlock => true,
        else => false,
    };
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

// Keep the status and its explanation together. Only the status crosses
// the boundary at preparation time, so parallel imports need no shared state.
const dng_start = 17;
const dng_problems = [_]struct { reason: anyerror, message: [:0]const u8 }{
    .{ .reason = error.CheckedCamera, .message = "This camera’s DNG was saved in a format flowstate can’t read yet." },
    .{ .reason = error.MissingRawImage, .message = "This DNG has no full-size image." },
    .{ .reason = error.MultipleRawImages, .message = "This DNG has more than one full-size image." },
    .{ .reason = error.MissingWidth, .message = "This DNG has no image width." },
    .{ .reason = error.MissingHeight, .message = "This DNG has no image height." },
    .{ .reason = error.InvalidDimensions, .message = "flowstate can’t open the image size recorded in this DNG." },
    .{ .reason = error.MissingBitsPerSample, .message = "This DNG doesn’t say how many bits each pixel uses." },
    .{ .reason = error.MissingPhotometricInterpretation, .message = "This DNG doesn’t say how its colours are stored." },
    .{ .reason = error.MissingTileWidth, .message = "This DNG doesn’t say how wide each part of the image is." },
    .{ .reason = error.MissingTileLength, .message = "This DNG doesn’t say how tall each part of the image is." },
    .{ .reason = error.MissingTileByteCounts, .message = "This DNG doesn’t say how much data each part of the image contains." },
    .{ .reason = error.MissingImageOffsets, .message = "This DNG doesn’t say where the image data starts." },
    .{ .reason = error.MissingStripByteCounts, .message = "This DNG doesn’t say how much data each strip of the image contains." },
    .{ .reason = error.MissingCfaDimensions, .message = "This DNG doesn’t give the size of its sensor’s colour pattern." },
    .{ .reason = error.MissingCfaPattern, .message = "This DNG has no colour filter pattern." },
    .{ .reason = error.UnsupportedCompression, .message = "This DNG uses unsupported compression." },
    .{ .reason = error.UnsupportedJpeg, .message = "flowstate can’t read the JPEG compression in this DNG." },
    .{ .reason = error.ExpectedBayer2x2, .message = "flowstate can’t rebuild colour from this DNG’s sensor pattern." },
    .{ .reason = error.MonochromeCamera, .message = "flowstate can’t open this monochrome RAW yet." },
    .{ .reason = error.TruncatedBlock, .message = "The image data in this DNG is damaged or incomplete." },
    .{ .reason = error.NonIntegralValue, .message = "This DNG doesn’t give whole numbers for the size or location of its pixels." },
    .{ .reason = error.InvalidSample, .message = "The brightness values in this DNG are out of range." },
    .{ .reason = error.InvalidDirectory, .message = "flowstate can’t read the image information in this DNG." },
    .{ .reason = error.UnsupportedJxl, .message = "flowstate can’t read this type of JPEG XL compression in a DNG." },
    .{ .reason = error.UnsupportedDngVersion, .message = "This DNG needs a newer version of the format." },
    .{ .reason = error.UnsupportedBitDepth, .message = "flowstate can’t read the bit depth of this DNG." },
    .{ .reason = error.UnsupportedSampleFormat, .message = "flowstate can’t read how this DNG stores pixel values." },
    .{ .reason = error.UnsupportedGeometry, .message = "flowstate can’t apply the shape correction recorded in this DNG." },
    .{ .reason = error.UnsupportedScale, .message = "flowstate can’t open this DNG at the pixel scale it specifies." },
    .{ .reason = error.UnsupportedCrop, .message = "flowstate can’t apply the crop recorded in this DNG." },
    .{ .reason = error.UnsupportedColumns, .message = "flowstate can’t read the order of the columns in this DNG." },
    .{ .reason = error.UnsupportedColourReference, .message = "flowstate can’t read a DNG whose colours are already adjusted for display." },
    .{ .reason = error.UnsupportedInterleave, .message = "flowstate can’t read the order of the rows in this DNG." },
    .{ .reason = error.UnsupportedPlanarLayout, .message = "flowstate can’t read separate colour layers in this DNG." },
    .{ .reason = error.InvalidTable, .message = "The compressed image data in this DNG is invalid." },
    .{ .reason = error.OutOfMemory, .message = "There isn’t enough memory to open this DNG." },
    .{ .reason = error.AmbiguousPacking, .message = "flowstate can’t tell how the pixels in this DNG are arranged." },
    .{ .reason = error.InvalidStrip, .message = "Part of the image in this DNG has the wrong size." },
};

pub fn dngStatus(reason: anyerror) c_int {
    const cause = switch (reason) {
        error.UnsupportedFillOrder, error.UnsupportedPredictor, error.UnsupportedTileLayout => error.UnsupportedCompression,
        error.InvalidOffset, error.Truncated => error.TruncatedBlock,
        error.UnsupportedOddPhase => error.ExpectedBayer2x2,
        error.UnsupportedTable => error.UnsupportedJpeg,
        error.InvalidCode, error.InvalidPadding, error.InvalidStuffing => error.InvalidTable,
        error.InvalidBlockSize, error.TooManyBlocks => error.InvalidDimensions,
        error.TooManyImages, error.ConflictingStorage, error.MissingTag => error.InvalidDirectory,
        else => reason,
    };
    for (dng_problems, 0..) |problem, i| if (cause == problem.reason) return @intCast(i + dng_start);
    return dng_start + dng_problems.len;
}

pub export fn sg_raw_problem(status: c_int) ?[*:0]const u8 {
    if (status == dng_start + dng_problems.len) return "flowstate can’t read the image data in this DNG.";
    if (status < dng_start or status >= dng_start + dng_problems.len) return null;
    return dng_problems[@intCast(status - dng_start)].message.ptr;
}
