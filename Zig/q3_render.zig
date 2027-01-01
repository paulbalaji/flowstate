// Experimental neutral Q3 renderer. The only colour inputs are the camera's
// DNG matrices and as-shot neutral. Output is upright linear ProPhoto RGB.
const std = @import("std");
const pages = @import("pages.zig");
const mosaic = @import("q3_mosaic.zig");
const bayer = @import("bayer.zig");
const Repairs = @import("mosaic.zig").Repairs;
const raw_noise = @import("raw_noise.zig");
const dng = @import("dng_warp.zig");
const reader = @import("dng_reader.zig");
const warp = @import("warp_probe.zig");
const wb = @import("dcp_neutral.zig");
const curve = @import("dcp_curve.zig");

const Camera = @import("sample.zig").Camera;
const RGB = [3]f32;
const Matrix = [9]f64;
const width = mosaic.sensor_width;
const height = mosaic.sensor_height;

// A half stop of midtone lift with the shoulder fixed at twice sensor white.
fn tone(_: void, x: f64) f64 {
    if (x <= 0) return 0;
    if (x >= 2) return 1;
    const v = x * @sqrt(2.0);
    const a = v * @sqrt(v);
    const b = 0.5 - 0.25 * x;
    return a / (a + b * b);
}

fn develop(src: RGB, matrix: *const Matrix) RGB {
    var rgb: [3]f64 = undefined;
    for (&rgb, 0..) |*c, i| {
        const row = matrix[3 * i ..][0..3];
        c.* = @max(0, (row[0] * src[0] + row[1] * src[1] + row[2] * src[2]) / 65535);
    }
    const mapped = curve.applyTone(rgb, {}, tone);
    // A conservative chroma reduction around ProPhoto luminance.
    const y = 0.28804 * mapped[0] + 0.71187 * mapped[1] + 0.00009 * mapped[2];
    var out: RGB = undefined;
    for (&out, mapped) |*c, v| c.* = @floatCast(0.875 * v + 0.125 * y);
    return out;
}

pub fn cameraFrame(allocator: std.mem.Allocator, data: []const u8, rotated: bool, neutral: [3]f64) ![]Camera {
    return decodeFrame(allocator, data, rotated, neutral, false, .{}, null, null);
}

pub fn relativeFrame(allocator: std.mem.Allocator, data: []const u8, rotated: bool, neutral: [3]f64, noise: bayer.Q3Noise, model: ?*?raw_noise.Model, shadows: ?*@import("raw_shadows.zig").Grid) ![]Camera {
    return decodeFrame(allocator, data, rotated, neutral, true, noise, model, shadows);
}

// Compute all replacements from the original sites before applying any.
// The closest same-colour sites lie diagonally for green and two steps
// along each axis for red and blue. Skip missing or marked neighbours.
pub fn repairDefects(allocator: std.mem.Allocator, raw: []u16, stride: usize) !void {
    const job = Repair{ .raw = raw, .stride = stride, .cols = stride, .rows = raw.len / stride, .red = 0 };
    try job.fillMarkers(allocator);
}

pub const Repair = struct {
    raw: []u16,
    stride: usize,
    cols: usize,
    rows: usize,
    red: usize,
    marker: ?u16 = 0,
    black: u16 = 0,
    sites: []reader.Site = &.{},
    values: []u16 = &.{},

    // An entirely marked frame needs one scan, no ring searches or scratch pages.
    pub fn hasOriginal(self: *const Repair) bool {
        for (0..self.rows) |y| for (0..self.cols) |x| {
            if (self.original(y * self.stride + x) != null) return true;
        };
        return false;
    }

    /// At high ISO the Q3 clips noise at zero. Keep these sites at the
    /// lowest usable code. With no black level every marker is a defect.
    pub fn fillMarkers(self: Repair, allocator: std.mem.Allocator) !void {
        const marker = self.marker orelse return;
        if (std.mem.indexOfScalar(u16, self.raw, marker) == null) return;

        const stages = @import("develop.zig");
        var job = self;
        job.values = try pages.buffer(allocator, u16, self.cols * self.rows);
        defer pages.discard(allocator, job.values);
        const bands = (self.rows + side - 1) / side;
        stages.strips(&job, bands, bands, Repair.collect);
        stages.strips(&job, bands, bands, Repair.apply);
    }

    fn collect(self: *Repair, band: usize, _: usize) void {
        self.visit(band, false);
    }

    fn apply(self: *Repair, band: usize, _: usize) void {
        self.visit(band, true);
    }

    // Each strip spans one row of cells. Pack only replacements at its start.
    // Both passes visit markers in cell order so one noise count covers all 16 rows.
    fn visit(self: *Repair, band: usize, comptime writing: bool) void {
        const marker = self.marker.?;
        const top = band * side;
        const bottom = @min(top + side, self.rows);
        var p = top * self.cols;
        var left: usize = 0;
        while (left < self.cols) : (left += side) {
            const right = @min(left + side, self.cols);
            var noise: ?bool = null;
            for (top..bottom) |y| {
                const row = self.raw[y * self.stride ..][left..right];
                for (row, left..) |*sample, x| {
                    if (sample.* != marker or self.listed(y * self.stride + x)) continue;
                    defer p += 1;
                    if (writing) {
                        sample.* = self.values[p];
                        continue;
                    }
                    const value = self.replacement(x, y) orelse {
                        // Keep unrepairable markers in sequence for the second pass.
                        self.values[p] = sample.*;
                        continue;
                    };
                    if (noise == null) noise = self.black != 0 and self.cutOff(left, top);
                    self.values[p] = if (noise.? and value < 3 * @as(u32, self.black)) 1 else value;
                }
            }
        }
    }

    fn listed(self: *const Repair, i: usize) bool {
        return self.sites.len != 0 and self.sites[i] != .original;
    }

    pub fn original(self: *const Repair, i: usize) ?u16 {
        const value = self.raw[i];
        return if (value == self.marker or self.listed(i)) null else value;
    }

    const side = 16;
    var cell_visits = std.atomic.Value(usize).init(0);

    /// Light only adds to black, so codes under half of it are noise. With one in 32
    /// of them around, zero is within its reach as well.
    fn cutOff(self: *const Repair, left: usize, top: usize) bool {
        if (@import("builtin").is_test) _ = cell_visits.fetchAdd(1, .monotonic);
        const end = @min(self.rows, top + side);
        const cols = @min(self.cols - left, side);
        var count: usize = 0;
        for (top..end) |y| for (left..left + cols) |x| {
            const v = self.original(y * self.stride + x) orelse continue;
            count += @intFromBool(v < self.black / 2);
            if (32 * count >= (end - top) * cols) return true;
        };
        return false;
    }

    pub fn replacement(self: *const Repair, x: usize, y: usize) ?u16 {
        const stride = self.stride;
        const rows = self.rows;
        const red = self.red;
        const green = (x ^ y ^ red ^ (red >> 1)) & 1 != 0;
        const offsets: [4][2]isize = if (green)
            .{ .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 }, .{ 1, 1 } }
        else
            .{ .{ -2, 0 }, .{ 2, 0 }, .{ 0, -2 }, .{ 0, 2 } };
        var sum: u32 = 0;
        var count: u32 = 0;
        for (offsets) |offset| {
            const col = @as(isize, @intCast(x)) + offset[0];
            const row = @as(isize, @intCast(y)) + offset[1];
            if (col < 0 or col >= self.cols or row < 0 or row >= rows) continue;
            const value = self.original(@as(usize, @intCast(row)) * stride + @as(usize, @intCast(col))) orelse continue;
            sum += value;
            count += 1;
        }
        // Dense zero strips in the Q3's last eight columns (outside the
        // default crop) can leave no neighbours. Stay on this Bayer phase
        // and prefer the same row.
        const strip = self.cols == width and x >= width - 8;
        if (count == 0 and strip) {
            for (1..5) |step| {
                const value = self.original(y * stride + x - 2 * step) orelse continue;
                sum = value;
                count = 1;
                break;
            }
        }
        if (count == 0) {
            // A cluster can cover all of these. Use the nearest ring with
            // original same-phase samples, on whichever sides are in the
            // frame. Leave the interior of a wider gap alone.
            const rings = [_]usize{ 2, 4, 6, 8 };
            for (rings[0..if (strip) 4 else 2]) |radius| {
                var row = @max(y, radius + y % 2) - radius;
                while (row <= y + radius and row < rows) : (row += 2) {
                    var col = @max(x, radius + x % 2) - radius;
                    while (col <= x + radius and col < self.cols) : (col += 2) {
                        if (@max(row, y) - @min(row, y) != radius and @max(col, x) - @min(col, x) != radius) continue;
                        const value = self.original(row * stride + col) orelse continue;
                        sum += value;
                        count += 1;
                    }
                }
                if (count != 0) break;
            }
        }
        if (count == 0) return null;
        return @intCast((sum + count / 2) / count);
    }
};

fn decodeFrame(allocator: std.mem.Allocator, data: []const u8, rotated: bool, neutral: [3]f64, comptime relative: bool, noise: bayer.Q3Noise, model: ?*?raw_noise.Model, shadows: ?*@import("raw_shadows.zig").Grid) ![]Camera {
    const frame = try pages.buffer(allocator, Camera, width * height);
    errdefer pages.discard(allocator, frame);
    {
        const raw = try @import("raw_shadows.zig").unpack(shadows, mosaic.decode, .{ allocator, data });
        defer pages.discard(allocator, raw);
        var repaired = Repairs{};
        defer repaired.deinit();
        const measuring = model != null or shadows != null;
        _ = try reader.q3Defects(try dng.q3Raw(data), width, height, raw, if (measuring) &repaired else null);
        const repairs = if (repaired.marked.len != 0) &repaired else null;
        if (shadows) |grid| try grid.capture(allocator, raw, width, width, height, 512, 16383, false);
        const original = if (shadows) |grid| grid.cleaning == null else false;
        if (!original) {
            if (model) |m| {
                var input = @import("mosaic.zig").Mosaic.of(raw, width, height, 512, 16383, neutral);
                input.repairs = repairs;
                m.* = try raw_noise.estimateMosaic(input);
            }
        }
        const sensor = try @import("mosaic.zig").Mosaic.prepare(allocator, raw, width, height, 512, 16383, neutral, shadows, repairs);
        var settings = noise;
        if (model) |m| {
            if (sensor.original) |first| m.* = first.noise;
            if (noise.iso == 0 and noise.colour) {
                settings.iso = raw_noise.q3Iso(m.*);
                settings.low_iso_colour = settings.iso >= 100 and settings.iso <= 500;
            }
        }
        if (relative)
            try bayer.q3Relative(sensor, frame, settings)
        else
            try bayer.rggb(sensor, frame);
        if (model) |m| if (m.*) |*sample| try raw_noise.measureLift(sample, sensor, frame);
    }
    if (!rotated) return frame;

    // Orientation 8. Rotate after interpolation to retain the Bayer phase.
    if (shadows) |grid| grid.setArea(allocator, try grid.area.turned(allocator, .left));
    const upright = try pages.buffer(allocator, Camera, frame.len);
    @import("raw_blocks.zig").rotateLeft(frame, upright, width, width, height);
    pages.discard(allocator, frame);
    return upright;
}

pub fn cameraProjection(geometry: [17]f64, rotated: bool, scale: @import("sample.zig").Scale) warp.Projection {
    // The warp centre stays fixed in full sensor coordinates, even
    // when an odd crop leaves unequal margins after the quarter turn.
    const left: usize = @intFromFloat((if (rotated) @as(f64, 3172) else 4768) - geometry[2]);
    const top: usize = @intFromFloat((if (rotated) @as(f64, 4767) else 3172) - geometry[3]);
    const k = [3][4]f64{ geometry[5..9].*, geometry[9..13].*, geometry[13..17].* };
    return .{
        .scale = scale,
        .width = if (rotated) height else width,
        .stride = if (rotated) height else width,
        .height = if (rotated) width else height,
        .left = left,
        .top = top,
        .cx = geometry[2] + @as(f64, @floatFromInt(left)),
        .cy = geometry[3] + @as(f64, @floatFromInt(top)),
        .radius = geometry[4],
        .planes = k,
        .rotated = rotated,
    };
}

pub fn warpRows(frame: []const Camera, output: [*]RGB, w: usize, h: usize, geometry: [17]f64, y: usize, rows: usize, bicubic: bool) !void {
    const rotated = h > w;
    const p = cameraProjection(geometry, rotated, .{});
    if (warp.sg_warp_camera(@import("sample.zig").bare(frame.ptr), p.width, p.height, output, p.left, p.top + y, w, rows, p.cx, p.cy, p.radius, &p.planes, bicubic, rotated) != 0) return error.InvalidWarp;
}

// The caller supplies a disjoint, tightly packed RGB float output. Width
// and height must match the upright crop. Discard output on failure.
pub export fn sg_q3_render(bytes: [*]const u8, len: usize, output: [*]RGB, w: usize, h: usize) c_int {
    const projection = dng.q3Geometry(bytes[0..len]) catch return 1;
    const geometry = projection.grid;
    if (w != @as(usize, @intFromFloat(geometry[0])) or h != @as(usize, @intFromFloat(geometry[1]))) return 2;
    const data = bytes[0..len];
    const calibration = dng.q3Calibration(data) catch return 3;
    const matrix = wb.cameraToProPhoto(calibration.profile, calibration.neutral) catch return 4;
    const rotated = h > w;
    const allocator = std.heap.page_allocator;
    const frame = cameraFrame(allocator, data, rotated, calibration.neutral) catch return 5;
    defer allocator.free(frame);

    warpRows(frame, output, w, h, geometry, 0, h, false) catch return 6;
    for (output[0 .. w * h]) |*pixel| pixel.* = develop(pixel.*, &matrix);
    projection.remaining().apply(RGB, output[0 .. w * h], w) catch return 5;
    return 0;
}

test "neutral tone is monotone with black and highlight endpoints" {
    const identity: Matrix = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    var last: f32 = 0;
    for (0..1025) |i| {
        const v: f32 = @floatFromInt(i * 128);
        const rgb = develop(@splat(v), &identity);
        try std.testing.expect(rgb[0] >= last and rgb[0] <= 1);
        try std.testing.expectEqual(@as(RGB, @splat(rgb[0])), rgb);
        if (i == 0) try std.testing.expectEqual(0, rgb[0]);
        last = rgb[0];
    }
    try std.testing.expectEqual(1, last);
}

// Export the same sensor-order camera RGB as the profile probe, before
// orientation, cropping or lens correction. Never copy a profile or preview.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const relative = args.len == 4 and std.mem.eql(u8, args[3], "--relative");
    if (args.len != 3 and !relative) return error.ExpectedDngAndNewOutputDirectory;
    const io = init.io;
    const dir = std.Io.Dir.cwd();
    const data = try dir.readFileAlloc(io, args[1], arena, .limited(256 << 20));
    const geometry = try dng.q3Geometry(data);
    const calibration = try dng.q3Calibration(data);
    const pixels = if (relative)
        try relativeFrame(std.heap.page_allocator, data, false, calibration.neutral, .{}, null, null)
    else
        try cameraFrame(std.heap.page_allocator, data, false, calibration.neutral);
    defer std.heap.page_allocator.free(pixels);
    const meta = try std.json.Stringify.valueAlloc(arena, .{
        .model = "LEICA Q3",
        .orientation = geometry.orientation,
        .width = width,
        .height = height,
        .rawWidth = width,
        .rawHeight = height,
        .left = 0,
        .top = 0,
        .crop = [4]usize{ 4 + geometry.crop[0], 4 + geometry.crop[1], geometry.crop[2], geometry.crop[3] },
        .black = @as([4]u16, @splat(512)),
        .white = 16383,
        .neutral = calibration.neutral,
        .decoder = if (relative) @as([]const u8, "flowstate-q3-relative") else "flowstate-q3",
    }, .{});
    try @import("camera_export.zig").write(io, dir, args[2], pixels, meta);
}

test "Q3 zero markers use original same-colour sites before demosaic" {
    var raw = [_]u16{
        0,   100, 0,   300, 10,
        200, 12,  0,   0,   300,
        20,  400, 30,  600, 50,
        500, 24,  700, 49,  600,
    };
    try repairDefects(std.testing.allocator, &raw, 5);
    try std.testing.expectEqualSlices(u16, &.{
        20,  100, 20,  300, 10,
        200, 12,  350, 31,  300,
        20,  400, 30,  600, 50,
        500, 24,  700, 49,  600,
    }, &raw);
}

test "Q3 keeps noise that is cut off at zero dark, and still repairs dead sites in quiet darks and beside light" {
    const w = 64;
    var random = std.Random.DefaultPrng.init(7);
    for ([_]f32{ 470, 90 }) |sigma| {
        var raw: [w * w]u16 = undefined;
        for (&raw, 0..) |*v, i| {
            const light: f32 = if (i % w < 40) 512 else 6000;
            v.* = @intFromFloat(@max(0, @round(light + sigma * random.random().floatNorm(f32))));
        }
        // One dead site in the dark and one in the light of a cell with both.
        const dead = [_]usize{ 20 * w + 9, 37 * w + 44 };
        for (dead) |i| raw[i] = 0;
        var mended = raw;
        const job = Repair{ .raw = &mended, .stride = w, .cols = w, .rows = w, .red = 0, .black = 512 };
        try job.fillMarkers(std.testing.allocator);
        try std.testing.expect(mended[dead[1]] > 5000);
        if (sigma < 100) {
            try std.testing.expect(mended[dead[0]] > 300 and mended[dead[0]] < 750);
        } else for (raw, mended, 0..) |a, b, i| {
            if (i % w < 32) try std.testing.expectEqual(@max(1, a), b);
        }
    }
}

test "Q3 counts clipped noise once per cell even with zeros in every row" {
    const w = 35;
    const h = 21;
    var raw: [w * h]u16 = @splat(0);
    // Leave one original of each phase per 4 x 4 so the zeros can be repaired.
    for (&raw, 0..) |*v, i| {
        if (i % w % 4 < 2 and i / w % 4 < 2) v.* = 512;
    }
    const job = Repair{ .raw = &raw, .stride = w, .cols = w, .rows = h, .red = 0, .black = 512 };
    Repair.cell_visits.store(0, .monotonic);
    try job.fillMarkers(std.testing.allocator);
    try std.testing.expectEqual(6, Repair.cell_visits.load(.monotonic));
    try std.testing.expect(std.mem.allEqual(u16, &raw, 512));
}

test "Q3 clips noise at eight originals under half black, excluding listed sites" {
    const w = 16;
    for ([_]usize{ 7, 8 }) |count| {
        var raw: [w * w]u16 = @splat(512);
        var sites: [w * w]reader.Site = @splat(.original);
        @memset(raw[0..9], 255);
        sites[0] = .filled;
        raw[8] = if (count == 8) 255 else 256;
        raw[8 * w + 8] = 0;
        const job = Repair{ .raw = &raw, .stride = w, .cols = w, .rows = w, .red = 0, .black = 512, .sites = &sites };
        try job.fillMarkers(std.testing.allocator);
        try std.testing.expectEqual(@as(u16, if (count == 8) 1 else 512), raw[8 * w + 8]);
    }
}

test "Q3 keeps a zero marker with no usable same-colour neighbour" {
    var raw = [_]u16{ 0, 1, 2, 3 };
    try repairDefects(std.testing.allocator, &raw, 2);
    try std.testing.expectEqual(0, raw[0]);
}

test "Q3 repairs clustered markers from the nearest usable original Bayer ring" {
    var raw: [9 * 9]u16 = @splat(900);
    for (1..4) |row| {
        for (1..4) |col| raw[row * 18 + col * 2] = 0;
    }
    raw[0] = 916;
    var inner = raw;
    inner[2 * 9 + 2] = 100;
    inner[6 * 9 + 6] = 201;
    try repairDefects(std.testing.allocator, &inner, 9);
    try std.testing.expectEqual(151, inner[40]);
    try repairDefects(std.testing.allocator, &raw, 9);
    try std.testing.expectEqual(901, raw[40]);

    raw = @splat(900);
    raw[0] = 0;
    raw[2] = 0;
    raw[18] = 0;
    raw[20] = 916;
    try repairDefects(std.testing.allocator, &raw, 9);
    try std.testing.expectEqual(916, raw[0]);
}

test "Q3 right strip prefers neighbours then original same-phase row samples" {
    var raw: [2 * width]u16 = @splat(1);
    raw[width - 10] = 100;
    raw[width - 9] = 200;
    raw[2 * width - 10] = 300;
    raw[2 * width - 9] = 400;
    @memset(raw[width - 8 .. width], 0);
    @memset(raw[2 * width - 8 ..], 0);

    try repairDefects(std.testing.allocator, &raw, width);
    try std.testing.expectEqualSlices(u16, &.{ 100, 200, 100, 200, 100, 200, 100, 200 }, raw[width - 8 .. width]);
    // The first green has a diagonal neighbour. Later greens must skip its patch.
    try std.testing.expectEqualSlices(u16, &.{ 200, 400, 300, 400, 300, 400, 300, 400 }, raw[2 * width - 8 ..]);
}

/// Red 1000, green 2000 and blue 3000, so a repair shows its source colour.
fn bayerCode(x: usize, y: usize) u16 {
    return @intCast(1000 * (1 + x % 2 + y % 2));
}

fn expectRepaired(raw: []u16, stride: usize, left: usize, top: usize, w: usize, h: usize) !void {
    const rows = raw.len / stride;
    for (top..@min(rows, top + h)) |y| @memset(raw[y * stride ..][left..@min(stride, left + w)], 0);
    try repairDefects(std.testing.allocator, raw, stride);
    // The dead sites must take their own colour. The next hole then starts
    // from an intact frame again.
    for (0..rows) |y| for (raw[y * stride ..][0..stride], 0..) |value, x| {
        if (value != bayerCode(x, y)) {
            std.debug.print("hole {}x{} at column {}, row {}: site {}, {} is {}\n", .{ w, h, left, top, x, y, value });
            return error.TestUnexpectedResult;
        }
    };
}

test "Q3 repairs dead sites in every column and row along all four edges and corners" {
    const rows = 32;
    // The sensor width has the strip on the right. The small frame does not.
    for ([_]usize{ 40, width }) |stride| {
        const raw = try std.testing.allocator.alloc(u16, stride * rows);
        defer std.testing.allocator.free(raw);
        for (raw, 0..) |*v, i| v.* = bayerCode(i % stride, i / stride);
        for ([_]usize{ 1, 2, 3, 4 }) |size| {
            for (0..rows) |y| {
                for (0..12) |x| {
                    if (x >= 6 and y >= 6 and y < rows - 6) continue;
                    try expectRepaired(raw, stride, x, y, size, size);
                    try expectRepaired(raw, stride, stride - 1 - x, y, size, size);
                }
            }
        }
    }
}

test "Q3 repairs dead rows across the right strip from the rows above or below" {
    const rows = 32;
    const raw = try std.testing.allocator.alloc(u16, width * rows);
    defer std.testing.allocator.free(raw);
    for (raw, 0..) |*v, i| v.* = bayerCode(i % width, i / width);
    // Each hole also covers the row samples to the left of the last column.
    for (1..9) |h| for (0..rows) |y| try expectRepaired(raw, width, width - 10, y, 10, h);
}

fn expectPartialRepair(left: usize, top: usize, w: usize, h: usize) !void {
    const file = dng.q3CalibrationFixture();
    const ifd = try dng.q3Raw(&file);
    const n = 64;
    var raw: [n * n]u16 = @splat(2000);
    for (top..top + h) |y| @memset(raw[y * n + left ..][0..w], 0);
    raw[32 * n + 32] = 0;
    const header = try reader.q3Defects(ifd, n, n, null, null);
    const opened = try reader.q3Defects(ifd, n, n, &raw, null);
    try std.testing.expectEqual(2000, raw[32 * n + 32]);
    try std.testing.expectEqual(2000, raw[(top + h - 1) * n + left]);
    const centre = if (top == 0) 0 else (top + h / 2) * n + left + w / 2;
    try std.testing.expectEqual(0, raw[centre]);
    try std.testing.expectEqual(header, opened);
}

test "Q3 partial repair with a 5 by 5 dead corner" {
    try expectPartialRepair(0, 0, 5, 5);
}

test "Q3 partial repair with eight black rows" {
    try expectPartialRepair(0, 0, 64, 8);
}

test "Q3 partial repair with an interior cluster" {
    try expectPartialRepair(10, 10, 9, 9);
}

test "Q3 partial repair leaves a frame of zeros alone" {
    const file = dng.q3CalibrationFixture();
    const ifd = try dng.q3Raw(&file);
    var raw: [64 * 64]u16 = @splat(0);
    try std.testing.expectEqual(try reader.q3Defects(ifd, 64, 64, null, null), try reader.q3Defects(ifd, 64, 64, &raw, null));
    try std.testing.expect(std.mem.allEqual(u16, &raw, 0));
}

test "Q3 partial repair of the right strip never borrows a filled site" {
    var raw: [width]u16 = @splat(1);
    for (1..6) |step| raw[width - 2 * step] = 0;
    try repairDefects(std.testing.allocator, &raw, width);
    try std.testing.expectEqual(1, raw[width - 4]);
    try std.testing.expectEqual(0, raw[width - 2]);
}

test "Q3 partial repair of listed points and rectangles with no measured red" {
    var file: [1172]u8 = undefined;
    file[0..1092].* = dng.q3CalibrationFixture();
    dng.field(&file, 850, .little, 51008, 7, 80, 1092);
    const words = [_]u32{ 2, 4, 0x01030000, 0, 8, 0, 0, 5, 0x01030000, 0, 36, 0, 1, 1, 3, 3, 6, 6, 8, 8 };
    for (words, 0..) |v, i| std.mem.writeInt(u32, file[1092 + 4 * i ..][0..4], v, .big);
    const ifd = try dng.q3Raw(&file);
    const w = 16;
    var raw: [w * w]u16 = @splat(2000);
    for (0..w / 2) |y| for (0..w / 2) |x| {
        raw[2 * y * w + 2 * x] = 0;
    };
    raw[3 * w + 3] = 16000;
    for (6..8) |y| @memset(raw[y * w + 6 ..][0..2], 16000);
    var repairs = Repairs{};
    defer repairs.deinit();
    const header = try reader.q3Defects(ifd, w, w, null, null);
    const opened = try reader.q3Defects(ifd, w, w, &raw, &repairs);
    try std.testing.expectEqual(2000, raw[3 * w + 3]);
    try std.testing.expectEqualSlices(u16, &.{ 16000, 2000 }, raw[6 * w + 6 ..][0..2]);
    try std.testing.expectEqualSlices(u16, &.{ 2000, 2000 }, raw[7 * w + 6 ..][0..2]);
    try std.testing.expect(repairs.overlaps(3, 3, 1) and repairs.overlaps(7, 6, 1));
    try std.testing.expect(repairs.overlaps(6, 6, 1));
    try std.testing.expect(!repairs.overlaps(4, 4, 1));
    try std.testing.expectEqual(header, opened);
}

test "Q3 listed points and rectangles override zeros clipped by noise" {
    var file: [1172]u8 = undefined;
    file[0..1092].* = dng.q3CalibrationFixture();
    dng.field(&file, 850, .little, 51008, 7, 80, 1092);
    // A zero marker, then a point and a rectangle in the same dark cell.
    const words = [_]u32{ 2, 4, 0x01030000, 0, 8, 0, 0, 5, 0x01030000, 0, 36, 0, 1, 1, 6, 6, 6, 8, 7, 10 };
    for (words, 0..) |v, i| std.mem.writeInt(u32, file[1092 + 4 * i ..][0..4], v, .big);
    _ = try dng.q3Calibration(&file);
    const w = 16;
    var raw: [w * w]u16 = @splat(512);
    @memset(raw[0..w], 100);
    raw[6 * w + 6] = 0;
    raw[6 * w + 8] = 16000;
    raw[6 * w + 9] = 0;
    raw[8 * w + 10] = 0;
    var repairs = Repairs{};
    defer repairs.deinit();
    _ = try reader.q3Defects(try dng.q3Raw(&file), w, w, &raw, &repairs);
    try std.testing.expect(repairs.overlaps(6, 6, 1) and repairs.overlaps(8, 6, 1));
    try std.testing.expect(!repairs.overlaps(7, 6, 1));
    try std.testing.expect(!repairs.overlaps(10, 8, 1));
    try std.testing.expectEqualSlices(u16, &.{ 512, 512, 512, 512 }, raw[6 * w + 6 ..][0..4]);
    try std.testing.expectEqual(1, raw[8 * w + 10]);
}

test "Q3 constant alone leaves the noise measurement unchanged" {
    var raw: [64 * 64]u16 = @splat(2048);
    raw[16 * 64 + 16] = 0;
    var repairs = Repairs{};
    defer repairs.deinit();
    const file = dng.q3CalibrationFixture();
    _ = try reader.q3Defects(try dng.q3Raw(&file), 64, 64, &raw, &repairs);
    try std.testing.expectEqual(2048, raw[16 * 64 + 16]);
    try std.testing.expectEqual(0, repairs.marked.len);
}

test "Q3 constant repair and an empty list do not need a listed noise measurement" {
    var file: [1148]u8 = undefined;
    file[0..1092].* = dng.q3CalibrationFixture();
    try std.testing.expect(!(try dng.q3Calibration(file[0..1092])).has_list);
    dng.field(&file, 850, .little, 51008, 7, 56, 1092);
    const words = [_]u32{ 2, 4, 0x01030000, 0, 8, 0, 0, 5, 0x01030000, 1, 12, 0, 0, 0 };
    for (words, 0..) |v, i| std.mem.writeInt(u32, file[1092 + 4 * i ..][0..4], v, .big);
    const cal = try dng.q3Calibration(&file);
    try std.testing.expect(!cal.estimated and !cal.has_list);
}

test "Q3 accepts a listed rectangle larger than a zero cluster and skips damaged lists" {
    var file: [1164]u8 = undefined;
    file[0..1092].* = dng.q3CalibrationFixture();
    dng.field(&file, 850, .little, 51008, 7, 72, 1092);
    const words = [_]u32{ 2, 4, 0x01030000, 0, 8, 0, 0, 5, 0x01030000, 1, 28, 0, 0, 1, 100, 100, 116, 116 };
    const w = 128;
    // Mutate phase, counts, bounds and length. Only a damaged mandatory
    // record should produce a warning, at both Add and Develop.
    for ([_]u8{ 0, 1 }) |optional| for ([_]usize{ 0, 11, 12, 13, 17, 10 }) |change| {
        for (words, 0..) |v, i| std.mem.writeInt(u32, file[1092 + 4 * i ..][0..4], if (change != 0 and i == change) 9999 else v, .big);
        file[1092 + 9 * 4 + 3] = optional;
        const warning = change != 0 and optional == 0;
        const cal = try dng.q3Calibration(&file);
        try std.testing.expectEqual(warning, cal.estimated);
        try std.testing.expectEqual(change == 0, cal.has_list);
        var raw: [w * w]u16 = @splat(2000);
        raw[108 * w + 108] = 16000;
        const opened = try reader.q3Defects(try dng.q3Raw(&file), w, w, &raw, null);
        try std.testing.expectEqual(warning, opened.estimated);
        try std.testing.expectEqual(cal.has_list, opened.has_list);
        try std.testing.expectEqual(@as(u16, if (change == 0) 2000 else 16000), raw[108 * w + 108]);
    };
}

test "Q3 zeros without a zero instruction are below black and still develop" {
    var file = dng.q3CalibrationFixture();
    const w = 16;
    for ([_]bool{ false, true }) |missing| {
        if (missing) {
            dng.field(&file, 850, .little, 51007, 7, 28, 888);
        } else file[911] = 17;
        _ = try dng.q3Calibration(&file);
        var raw: [w * w]u16 = @splat(2000);
        raw[8 * w + 8] = 0;
        _ = try reader.q3Defects(try dng.q3Raw(&file), w, w, &raw, null);
        try std.testing.expectEqual(0, raw[8 * w + 8]);
        const sensor = @import("mosaic.zig").Mosaic.of(&raw, w, w, 512, 16383, .{ 0.5, 1, 0.625 });
        var frame: [w * w]Camera = undefined;
        try bayer.q3Relative(sensor, &frame, .{});
        try std.testing.expectEqual(0, frame[8 * w + 8][0].stored);
    }
}
