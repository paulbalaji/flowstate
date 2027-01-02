//! Detect truncated RAW files before reporting an unsupported layout.
const r6 = @import("r6_render.zig");
const gr3 = @import("gr3_dng.zig");
const iphone = @import("iphone_dng.zig");

// Structural bound for even the largest supported panorama. The app
// budgets the original sensor area before allocating the working planes.
pub const maximum_sites: usize = 320_000_000;

pub export fn sg_raw_maximum_sites() usize {
    return maximum_sites;
}

fn sites(data: []const u8) !usize {
    const std = @import("std");
    const tiff = @import("dng_warp.zig");
    if (data.len < 8) return 0;
    if (std.mem.startsWith(u8, data, "FUJIFILMCCD-RAW ")) {
        return @import("raf.zig").Container.sensorSites(data);
    }
    const rw2 = @import("rw2.zig").recognises(data);
    const orf = @import("orf.zig");
    const root = if (rw2)
        try tiff.Ifd.init(data, .little, tiff.word(data[4..], .little))
    else if (orf.recognises(data))
        try orf.directory(data)
    else
        try tiff.Ifd.root(data);
    const dng = @import("dng_reader.zig");
    if (root.find(50706) != null) {
        const raw = try dng.rawDirectory(root);
        const w = try dng.value(raw, 256, null);
        const h = try dng.value(raw, 257, null);
        // A partial tile is unpacked at its full dimensions, including
        // padding outside the image, even for lossless JPEG.
        const tw = try dng.value(raw, 322, 0);
        const th = try dng.value(raw, 323, 0);
        return @max(w * h, tw * th);
    }
    const w: usize = try root.scalar(if (rw2) 2 else 256);
    const h: usize = try root.scalar(if (rw2) 3 else 257);
    return w * h;
}

// Zero means no dimensions in this buffer. Leave damage and unsupported
// layout reporting to the reader, just as for an incomplete header.
pub export fn sg_raw_sites(bytes: ?[*]const u8, len: usize) usize {
    const std = @import("std");
    const n = sites((bytes orelse return 0)[0..len]) catch return 0;
    return @min(n, std.math.maxInt(isize));
}

test "a compressed DNG budgets its sensor and any larger padded tile before unpacking" {
    const tiff = @import("dng_warp.zig");
    var header: [86]u8 = @splat(0);
    @memcpy(header[0..8], "II*\x00\x08\x00\x00\x00");
    header[8] = 6;
    tiff.field(&header, 10, .little, 256, 4, 1, 20000);
    tiff.field(&header, 22, .little, 257, 4, 1, 15500);
    tiff.field(&header, 34, .little, 259, 3, 1, 7);
    tiff.field(&header, 46, .little, 322, 4, 1, 512);
    tiff.field(&header, 58, .little, 323, 4, 1, 512);
    tiff.field(&header, 70, .little, 50706, 1, 4, 1);
    try @import("std").testing.expectEqual(310_000_000, sg_raw_sites(&header, header.len));
    tiff.field(&header, 46, .little, 322, 4, 1, 20000);
    tiff.field(&header, 58, .little, 323, 4, 1, 16000);
    try @import("std").testing.expectEqual(320_000_000, sg_raw_sites(&header, header.len));
}

test "RW2 budgets the whole mosaic before the sensor bytes arrive" {
    const tiff = @import("dng_warp.zig");
    var header: [54]u8 = @splat(0);
    @memcpy(header[0..8], "IIU\x00\x18\x00\x00\x00");
    header[24] = 2;
    tiff.field(&header, 26, .little, 2, 3, 1, 16296);
    tiff.field(&header, 38, .little, 3, 3, 1, 10856);
    try @import("std").testing.expectEqual(176_909_376, sg_raw_sites(&header, header.len));
    try @import("std").testing.expectEqual(0, sg_raw_sites(&header, 37));
}

test "big-endian ORF budgets the whole mosaic before the sensor bytes arrive" {
    const tiff = @import("dng_warp.zig");
    var header: [38]u8 = @splat(0);
    @memcpy(header[0..8], "MMOR\x00\x00\x00\x08");
    header[9] = 2;
    tiff.field(&header, 10, .big, 256, 4, 1, 20000);
    tiff.field(&header, 22, .big, 257, 4, 1, 17000);
    try @import("std").testing.expectEqual(340_000_000, sg_raw_sites(&header, header.len));
}

/// A recognised container can fail before its reader even reaches the
/// camera calibration. Diagnose broken storage separately from support.
pub export fn sg_raw_damaged(bytes: ?[*]const u8, len: usize) bool {
    const data = (bytes orelse return false)[0..len];
    if (@import("std").mem.startsWith(u8, data, "FUJIFILMCCD-RAW ")) {
        const raf = @import("raf.zig");
        const file = raf.Container.read(data) catch |err| return err != error.UnsupportedRaf;
        _ = raf.Sensor.read(file) catch |err| return err != error.UnsupportedRaf;
        return false;
    }
    const orf = @import("orf.zig");
    if (orf.recognises(data)) {
        _ = orf.parse(data) catch |err| return err == error.DamagedFile;
        return false;
    }
    const pef = @import("pef.zig");
    if (pef.recognises(data)) {
        _ = pef.parse(data) catch |err| return err == error.DamagedFile;
        return false;
    }
    const rw2 = @import("rw2.zig");
    if (rw2.recognises(data)) {
        _ = rw2.parse(data) catch |err| return err == error.DamagedFile;
        return false;
    }
    const zr = @import("zr_correct.zig");
    if (zr.parse(data)) |input| {
        zr.checkHeader(input) catch |err| return err != error.UnsupportedNef;
        return false;
    } else |err| if (err == error.DamagedFile) return true;
    inline for (.{ @import("cr2_ifd.zig").inspect, r6.inspect, gr3.parse, iphone.parse, @import("iphone_mosaic.zig").parse, @import("arw2_input.zig").parse }) |parse| {
        if (parse(data)) |_| return false else |err| if (err == error.DamagedFile) return true;
    }
    return @import("dng_reader.zig").damagedStorage(data) catch |err| switch (err) {
        error.InvalidOffset, error.TruncatedBlock, error.InvalidDirectory => true,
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
    for ([_]usize{ 12, 3550, 3586, 3598 }) |offset| {
        var bad = file;
        @memset(bad[offset..][0..4], 0);
        try std.testing.expect(sg_raw_damaged(&bad, bad.len));
    }
    const empty_movie = "\x00\x00\x00\x0cftypcrx \x00\x00\x00\x00moov";
    try std.testing.expect(sg_raw_damaged(empty_movie, empty_movie.len));
}

// Keep the status and its explanation together. Only the status crosses
// the boundary at preparation time, so parallel imports need no shared state.
const dng_start = 18;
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

pub const orf_layout = 102;
pub const pef_layout = 103;
pub const rw2_layout = 100;

// The non-DNG reader results occupy 1...17. Keep a sentence for every one,
// including failures that normally occur only after preparation.
const reader_problems = [_][:0]const u8{
    "This camera or RAW format isn’t supported yet.",
    "The requested RAW image size is invalid.",
    "Could not read this camera’s RAW calibration.",
    "Could not apply this RAW’s colour profile.",
    "Could not develop this RAW.",
    "Could not analyse this RAW image.",
    "Could not finish processing this RAW image.",
    "This RAW processing mode isn’t supported for this photo.",
    "This RAW processing mode isn’t available for this photo.",
    "The requested RAW correction is invalid.",
    "Multiple exposures aren’t supported yet.",
    "High Efficiency RAW isn’t supported yet. Choose lossless compression on the camera.",
    "This photo needs a lens correction that flowstate doesn’t support yet.",
    "Metal could not finish RAW processing.",
    "Extract a single photo from this RAW burst on the camera first.",
    "This reduced Canon RAW can’t be opened in Develop yet.",
    "This RAW file is damaged or incomplete.",
};
comptime {
    if (reader_problems.len != 17 or dng_start != 18) @compileError("RAW reader status sentences must cover every status before DNG");
}

pub export fn sg_raw_problem(status: c_int) ?[*:0]const u8 {
    if (status == 0) return null;
    if (status > 0 and status <= reader_problems.len) return reader_problems[@intCast(status - 1)].ptr;
    if (status == orf_layout) return "This type of ORF file isn’t supported yet.";
    if (status == pef_layout) return "This type of PEF file isn’t supported yet.";
    if (status == rw2_layout) return "This type of RW2 file isn’t supported yet.";
    if (status == dng_start + dng_problems.len) return "flowstate can’t read the image data in this DNG.";
    if (status < dng_start or status >= dng_start + dng_problems.len) return "Could not open this RAW file.";
    return dng_problems[@intCast(status - dng_start)].message.ptr;
}

test "every RAW reader result has its own sentence" {
    const std = @import("std");
    try std.testing.expect(sg_raw_problem(0) == null);
    try std.testing.expectEqualStrings("Could not develop this RAW.", std.mem.span(sg_raw_problem(5).?));
    for (1..18) |status| try std.testing.expect(std.mem.len(sg_raw_problem(@intCast(status)).?) > 10);
    for ([_]c_int{ rw2_layout, orf_layout, pef_layout }) |status|
        try std.testing.expect(std.mem.len(sg_raw_problem(status).?) > 10);
    for (0..dng_problems.len + 1) |index|
        try std.testing.expect(std.mem.len(sg_raw_problem(@intCast(dng_start + index)).?) > 10);
    try std.testing.expect(std.mem.len(sg_raw_problem(101).?) > 10);
}

test "RAW damage distinguishes a broken directory from missing tags" {
    const expect = @import("std").testing.expect;
    inline for (.{ "IIU\x00", "IIRO", "II*\x00" }) |signature| {
        const broken = signature ++ "\x08\x00\x00\x00\xd0\x07";
        try expect(sg_raw_damaged(broken[0..].ptr, broken.len));
        const empty = signature ++ "\x08\x00\x00\x00" ++ @as([6]u8, @splat(0));
        try expect(!sg_raw_damaged(empty[0..].ptr, empty.len));
    }
}

test "RAW damage excludes unsupported 16-bit RAFs in all three modes" {
    const tiff = @import("dng_warp.zig");
    var bytes: [276]u8 = @splat(0);
    @memcpy(bytes[0..16], "FUJIFILMCCD-RAW ");
    bytes[95] = 112;
    bytes[103] = 112;
    bytes[107] = 164;
    const raw = bytes[112..];
    @memcpy(raw[0..10], "II*\x00\x08\x00\x00\x00\x01\x00");
    tiff.field(raw, 10, .little, 0xf000, 13, 1, 26);
    raw[26] = 5;
    for ([_]u16{ 1, 2, 3, 7, 8 }, [_]u32{ 6, 6, 16, 92, 72 }, 0..) |tag, value, i|
        tiff.field(raw, 28 + 12 * i, .little, 0xf000 + tag, 4, 1, value);
    // The same strip at 14 bits is admitted only when its full length is here.
    const Raf = @import("raf.zig").Container;
    raw[60] = 14;
    _ = try Raf.read(&bytes);
    for ([_]usize{ 30, 90 }) |percent| {
        if (Raf.read(bytes[0 .. bytes.len * percent / 100])) |_| return error.AcceptedCut else |_| {}
    }
    raw[60] = 16;
    for ([_]u8{ 0, 2, 3 }) |mode| {
        bytes[111] = mode;
        raw[72] = 92;
        try @import("std").testing.expect(!sg_raw_damaged(&bytes, bytes.len));
        raw[72] = 93;
        try @import("std").testing.expect(sg_raw_damaged(&bytes, bytes.len));
    }
}
