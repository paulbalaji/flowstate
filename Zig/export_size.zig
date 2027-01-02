//! How large an export will be, before a file is written. RAW copies are as
//! large as their originals and a TIFF follows from its pixels. A JPEG depends
//! on the picture. A photo already drawn for Export gives its own size, and for
//! the rest a saved tile of 640 px and the ISO say how busy it is.
const std = @import("std");

/// Qualities worth measuring, where the encoder's tables change course.
/// 100% has an encoder of its own.
const knots = [_]f64{ 10, 30, 50, 60, 70, 80, 90, 92, 99, 100 };
const at80 = 5;

const Kind = enum(c_int) { copy, tiff, jpeg };
const File = extern struct {
    kind: Kind,
    raw: bool,
    /// The original's length. Only a copy needs it.
    bytes: i64,
    pixels: f64,
    long_edge: f64,
    iso: f64,
    grain: f64,
    /// Bytes per pixel of the tile, zero without one. Grid keeps only what it
    /// has shown, so one from before the edits or the camera's own picture,
    /// saved by Add, can stand in.
    tile: f64,
    camera: bool,
    edited: bool,
    /// Bytes per pixel at each knot, zeros for a photo that hasn't been drawn.
    drawn: [knots.len]f64,
};

/// The true size lies within the margin about nine times in ten.
const Size = extern struct { bytes: i64 = 0, margin: i64 = 0 };

/// Least squares over public photos. Others came out about 17% off in the
/// median at 80% and 7% at 100%, with edits since the tile 28% and 14%, and a
/// photo drawn for Export 1%.
const Model = struct {
    /// ln of the bytes per pixel at 80%, from ln tile, ISO and scale in stops, and both times scale.
    level: [6]f64,
    /// Each quality as a line through that level.
    lines: [knots.len][2]f64,

    fn rate(self: Model, file: File, tile: f64, position: f64) f64 {
        const t = @log(tile);
        const iso = @log2(std.math.clamp(file.iso, 100, 51200) / 100);
        const scale = @log2(@max(1, file.long_edge) / 640);
        var level: f64 = 0;
        for (self.level, [_]f64{ 1, t, iso, scale, iso * scale, t * scale }) |a, x| level += a * x;
        // Grain hardly shows in a tile. It adds the same at every size.
        const busy = @log(@exp(level) + 0.0017 * @max(0, file.grain));
        const i: usize = @intFromFloat(position);
        const line = self.lines[i];
        const next = self.lines[@min(i + 1, knots.len - 1)];
        const part = position - @floor(position);
        return @exp(std.math.lerp(line[0], next[0], part) + std.math.lerp(line[1], next[1], part) * busy);
    }
};
const finished = Model{
    .level = .{ 0.109, 1.733, 0.048, -0.573, -0.030, -0.358 },
    .lines = .{ .{ -1.95, 0.69 }, .{ -1.42, 0.79 }, .{ -0.64, 0.93 }, .{ -0.32, 0.96 }, .{ -0.18, 0.99 }, .{ 0, 1 }, .{ 0.24, 0.98 }, .{ 0.32, 0.98 }, .{ 0.40, 0.92 }, .{ 0.86, 0.67 } },
};
const camera = Model{
    .level = .{ 0.001, 1.558, -0.020, -0.408, 0.043, -0.239 },
    .lines = .{ .{ -2.13, 0.71 }, .{ -1.45, 0.91 }, .{ -0.49, 1.10 }, .{ -0.19, 1.10 }, .{ -0.10, 1.08 }, .{ 0, 1 }, .{ 0.14, 0.83 }, .{ 0.18, 0.76 }, .{ 0.25, 0.65 }, .{ 0.65, 0.32 } },
};
/// A middling tile, for when no photo has one.
const typical = 0.47;

/// A camera's picture is a little smoother than ours of the same photo.
fn detail(file: File) f64 {
    return if (file.camera) file.tile * 1.14 else file.tile;
}

/// How far off a photo is that hasn't been drawn, nine times in ten. The first
/// part is the same across a shoot, and the second evens out over many photos.
fn doubt(file: File, quality: f64) [2]f64 {
    const part: [2]f64 = if (file.tile <= 0) .{ 0.5, 0.5 } else if (file.edited) .{ 0.35, 0.5 } else if (!file.raw or file.camera) .{ 0.3, 0.36 } else .{ 0.25, 0.33 };
    // At 100% detail matters less.
    const scale: f64 = if (file.raw and quality >= 1) 0.55 else 1;
    return .{ part[0] * scale, part[1] * scale };
}

/// Where a quality lies among the knots. Nothing lies between 99% and 100%.
fn place(quality: f64) f64 {
    const percent = std.math.clamp(quality * 100, knots[0], 100);
    if (percent == 100) return knots.len - 1;
    var i: usize = 0;
    while (i + 3 < knots.len and percent > knots[i + 1]) i += 1;
    return @as(f64, @floatFromInt(i)) + @min(1, (percent - knots[i]) / (knots[i + 1] - knots[i]));
}

fn curve(drawn: [knots.len]f64, position: f64) f64 {
    const i: usize = @intFromFloat(position);
    const a = @log(drawn[i]);
    return @exp(std.math.lerp(a, @log(drawn[@min(i + 1, knots.len - 1)]), position - @floor(position)));
}

pub export fn sg_export_quality(index: usize) f64 {
    return if (index < knots.len) knots[index] / 100 else 0;
}

/// Metadata and the colour profile, more than a bare sample has.
const header = 600;

pub export fn sg_export_size(files: [*]const File, count: usize, quality: f64, limit: i64) Size {
    const position = place(quality);
    var tiles: f64 = 0;
    var seen: f64 = 0;
    for (files[0..count]) |file| if (file.kind == .jpeg and file.tile > 0) {
        tiles += @log(detail(file));
        seen += 1;
    };
    const usual = if (seen > 0) @exp(tiles / seen) else typical;
    // Photos of a shoot tend to miss the same way. One drawn photo counts for
    // a third of what it says about the others, three for more than half.
    var missed = [_]f64{ 0, 0 };
    var drawn = [_]f64{ 0, 0 };
    for (files[0..count]) |file| if (file.kind == .jpeg and file.drawn[at80] > 0) {
        const model = if (file.raw) camera else finished;
        missed[@intFromBool(file.raw)] += @log(curve(file.drawn, position) / model.rate(file, if (file.tile > 0) detail(file) else usual, position));
        drawn[@intFromBool(file.raw)] += 1;
    };
    var total: f64 = 0;
    var margin: f64 = 0;
    var shared: f64 = 0;
    var own: f64 = 0;
    for (files[0..count]) |file| switch (file.kind) {
        .copy => total += @floatFromInt(@max(0, file.bytes)),
        .tiff => {
            // Pictures that aren't RAW keep their transparency, used or not.
            total += file.pixels * @as(f64, if (file.raw) 6 else 8);
            margin += 30_000;
        },
        .jpeg => {
            const known = file.drawn[at80] > 0;
            const group = @intFromBool(file.raw);
            const rate = if (known) curve(file.drawn, position) else (if (file.raw) camera else finished)
                .rate(file, if (file.tile > 0) detail(file) else usual, position) * @exp(missed[group] / (drawn[group] + 2));
            const bytes = @min(file.pixels * rate + header, if (limit > 0) @as(f64, @floatFromInt(limit)) else std.math.inf(f64));
            total += bytes;
            if (known) {
                margin += 0.06 * bytes;
            } else {
                const part = doubt(file, quality);
                shared += part[0] * bytes * @sqrt(2 / (drawn[group] + 2));
                own += part[1] * bytes * part[1] * bytes;
            }
        },
    };
    margin += @sqrt(shared * shared + own);
    const most: f64 = 1 << 62;
    return .{ .bytes = @intFromFloat(@round(@min(total, most))), .margin = @intFromFloat(@ceil(@min(margin, most))) };
}

/// No finer than the margin allows: 1, 2 or 5 of a power of ten.
pub export fn sg_export_rounded(size: Size) i64 {
    if (size.margin <= 0 or size.bytes <= 0) return size.bytes;
    const reach = 1.5 * @as(f64, @floatFromInt(size.margin));
    const power = std.math.pow(f64, 10, @floor(@log10(reach)));
    const step = power * @as(f64, if (reach >= 5 * power) 5 else if (reach >= 2 * power) 2 else 1);
    return @intFromFloat(@round(@max(1, @round(@as(f64, @floatFromInt(size.bytes)) / step)) * step));
}

/// Free space is never shown larger than it is.
pub export fn sg_export_free(bytes: i64) i64 {
    if (bytes < 1000) return @max(0, bytes);
    var unit: i64 = 1000;
    while (@divTrunc(bytes, unit) >= 1000) unit *= 1000;
    const step = if (@divTrunc(bytes, unit) < 10) @divTrunc(unit, 10) else unit;
    return @divTrunc(bytes, step) * step;
}

pub export fn sg_export_fits(size: Size, free: i64) c_int {
    if (size.bytes > free) return 2;
    return if (size.margin > free - size.bytes) 1 else 0;
}

/// Squares from all over the picture, on the encoder's own 8 × 8 grid, so a
/// sample takes a millisecond to encode whatever the photo's size. `out` holds
/// side × side pixels. Returns false if the whole picture is no larger.
pub export fn sg_export_sample(pixels: [*]const u8, width: usize, height: usize, stride: usize, out: [*]u8, side: usize) bool {
    const square = 64;
    const across = side / square;
    if (across < 2 or side % square != 0 or width < side or height < side) return false;
    for (0..across) |row| {
        const y = (height - square) * row / (across - 1) / 8 * 8;
        for (0..across) |col| {
            const x = (width - square) * col / (across - 1) / 8 * 8;
            for (0..square) |line| {
                @memcpy(out[((row * square + line) * side + col * square) * 4 ..][0 .. square * 4], pixels[(y + line) * stride + x * 4 ..][0 .. square * 4]);
            }
        }
    }
    return true;
}

fn photo(tile: f64) File {
    return .{ .kind = .jpeg, .raw = true, .bytes = 0, .pixels = 24e6, .long_edge = 6000, .iso = 400, .grain = 0, .tile = tile, .camera = false, .edited = false, .drawn = @splat(0) };
}

test "copies are exact and a TIFF follows from its pixels" {
    var copy = photo(0);
    copy.kind = .copy;
    copy.bytes = 31_415_926;
    const size = sg_export_size(&.{ copy, copy }, 2, 0.8, 0);
    try std.testing.expectEqual(Size{ .bytes = 62_831_852 }, size);
    try std.testing.expectEqual(62_831_852, sg_export_rounded(size));
    var tiff = photo(0);
    tiff.kind = .tiff;
    try std.testing.expectEqual(144_000_000, sg_export_size(&.{tiff}, 1, 0.8, 0).bytes);
    tiff.raw = false;
    try std.testing.expectEqual(192_000_000, sg_export_size(&.{tiff}, 1, 0.8, 0).bytes);
}

test "a JPEG grows with quality, detail and grain, and never past its limit" {
    var last: i64 = 0;
    for (10..101) |percent| {
        const bytes = sg_export_size(&.{photo(0.5)}, 1, @as(f64, @floatFromInt(percent)) / 100, 0).bytes;
        try std.testing.expect(bytes > last);
        last = bytes;
    }
    const plain = sg_export_size(&.{photo(0.5)}, 1, 0.8, 0).bytes;
    try std.testing.expect(sg_export_size(&.{photo(0.8)}, 1, 0.8, 0).bytes > plain);
    var grainy = photo(0.5);
    grainy.grain = 40;
    try std.testing.expect(sg_export_size(&.{grainy}, 1, 0.8, 0).bytes > plain);
    try std.testing.expectEqual(1_000_000, sg_export_size(&.{photo(0.5)}, 1, 0.8, 1_000_000).bytes);
}

test "a drawn photo gives its own size and moves the others part of the way" {
    const before = sg_export_size(&.{photo(0.5)}, 1, 0.8, 0).bytes;
    var drawn = photo(0.5);
    drawn.drawn = @splat(0.6);
    const own = sg_export_size(&.{drawn}, 1, 0.8, 0).bytes;
    try std.testing.expectEqual(24 * 600_000 + header, own);
    const other = sg_export_size(&.{ drawn, photo(0.5) }, 2, 0.8, 0).bytes - own;
    try std.testing.expect(other > before and other < own);
}

test "the margin of many photos is narrower than one photo’s" {
    const many: [100]File = @splat(photo(0.5));
    const one = sg_export_size(&many, 1, 0.8, 0);
    const all = sg_export_size(&many, many.len, 0.8, 0);
    try std.testing.expect(one.margin > @divTrunc(one.bytes, 3) and one.margin < @divTrunc(one.bytes, 2));
    try std.testing.expect(all.margin < @divTrunc(all.bytes, 3) and all.margin > @divTrunc(all.bytes, 5));
    // The less is known about a photo, the wider.
    var camera_tile = photo(0.5);
    camera_tile.camera = true;
    const less = sg_export_size(&.{camera_tile}, 1, 0.8, 0);
    const least = sg_export_size(&.{photo(0)}, 1, 0.8, 0);
    try std.testing.expect(less.bytes > one.bytes and less.margin * one.bytes > one.margin * less.bytes);
    try std.testing.expect(least.margin * less.bytes > less.margin * least.bytes);
}

test "sizes show no more digits than they deserve" {
    try std.testing.expectEqual(250_000_000, sg_export_rounded(.{ .bytes = 243_100_000, .margin = 48_000_000 }));
    try std.testing.expectEqual(12_000_000_000, sg_export_rounded(.{ .bytes = 12_340_000_000, .margin = 2_460_000_000 }));
    try std.testing.expectEqual(181_000_000, @divTrunc(sg_export_rounded(.{ .bytes = 180_649_032, .margin = 300_000 }) + 500_000, 1_000_000) * 1_000_000);
    // A wide margin never rounds a file away.
    try std.testing.expect(sg_export_rounded(.{ .bytes = 300, .margin = 900 }) > 0);
    try std.testing.expectEqual(639_000_000_000, sg_export_free(639_870_000_000));
    try std.testing.expectEqual(1_200_000_000_000, sg_export_free(1_290_000_000_000));
    try std.testing.expectEqual(0, sg_export_free(-1));
}

test "an export that only might fit is told apart from one that won’t" {
    const size = Size{ .bytes = 3_600_000_000, .margin = 720_000_000 };
    try std.testing.expectEqual(0, sg_export_fits(size, 5_000_000_000));
    try std.testing.expectEqual(1, sg_export_fits(size, 4_000_000_000));
    try std.testing.expectEqual(2, sg_export_fits(size, 3_500_000_000));
}

test "a sample takes squares from corner to corner" {
    const w = 300;
    const h = 200;
    var pixels: [w * h * 4]u8 = undefined;
    for (0..h) |y| for (0..w) |x| {
        pixels[(y * w + x) * 4 ..][0..4].* = .{ @intCast(x % 251), @intCast(y), 0, 255 };
    };
    var out: [128 * 128 * 4]u8 = undefined;
    try std.testing.expect(sg_export_sample(&pixels, w, h, w * 4, &out, 128));
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 255 }, out[0..4].*);
    // The last square starts at 232 × 136.
    try std.testing.expectEqual([4]u8{ 232, 136, 0, 255 }, out[(64 * 128 + 64) * 4 ..][0..4].*);
    try std.testing.expect(!sg_export_sample(&pixels, w, h, w * 4, &out, 256));
}
