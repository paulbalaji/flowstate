//! A panorama as a linear DNG: one uncompressed picture in tiles, the shot data
//! of the first photo and what Develop has to know about its camera.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const develop = @import("raw_develop.zig");
const measured = @import("camera_profiles.zig");
const phones = @import("dcp_neutral.zig").iphone_models;
const Allocator = std.mem.Allocator;
const Prepared = develop.Prepared;

pub const edge = 256;
pub const tile_bytes = edge * edge * 6;
const name = "flowstate panorama";

/// The camera whose profile develops the panorama, in DNGPrivateData. Other
/// apps use the standard tags.
const Camera = struct {
    camera: []const u8,
    phone: []const u8 = "",
    baseline: f64,
    headroom: f64,
    /// Exposure that the profile of a Canon or Nikon adds.
    ev: f64 = 0,
    lift: bool = false,
    red: [2]f64 = .{ 0, 0 },
    exposure_offset: f64 = 0,
    estimated_white: bool = false,
    estimated_start: bool = false,
    estimated_profile: bool = false,
    lens_warning: bool = false,

    fn of(frame: *const Prepared, headroom: f64) Camera {
        var self = Camera{
            .camera = @tagName(frame.model),
            .baseline = frame.baseline,
            .headroom = headroom,
            .exposure_offset = frame.camera_profile.?.exposure_offset,
            .estimated_white = frame.estimated_white,
            .estimated_start = frame.estimated_start,
            .estimated_profile = frame.estimated_profile,
            .lens_warning = frame.lens_warning,
        };
        switch (frame.model) {
            .r6 => |m| self.ev = m.cal.levels.headroom_ev,
            .cr3 => |m| self.ev = m.headroom_ev,
            .nef => |m| {
                self.ev = m.ev;
                self.lift = m.lift_shadows;
            },
            .arw => |m| {
                self.red = m.red;
                self.lift = m.standard_black;
            },
            .iphone => |m| self.phone = m.model,
            .dng => |layout| self.lift = layout == .bayer,
            .canon5d4, .q3, .gr3, .a7iv, .zr, .cr2, .raf => {},
        }
        return self;
    }

    fn apply(self: Camera, frame: *Prepared) !void {
        const p = &(frame.camera_profile orelse return error.MissingProfile);
        frame.model = switch (std.meta.stringToEnum(measured.Body, self.camera) orelse return error.UnknownCamera) {
            .r6 => .{ .r6 = .{ .geometry = @import("r6_geometry.zig").uncorrected, .cal = .{
                .levels = .{ .iso = frame.iso, .black = 0, .white = 65535, .headroom_ev = self.ev },
                .signature = "",
                .neutral = frame.neutral,
                .baseline = self.baseline,
                .diagonal = @splat(1),
            } } },
            .canon5d4 => .{ .canon5d4 = .{ .high_pedestal = false, .orientation = 1, .shadows = .{} } },
            .q3 => .q3,
            .gr3 => .gr3,
            .iphone => .{ .iphone = .{
                .model = for (phones) |model| {
                    if (std.mem.eql(u8, model, self.phone)) break model;
                } else return error.UnknownCamera,
                .bayer = true,
                .first = p.matrix1.?,
                .second = p.matrix2 orelse return error.MissingProfile,
                .analog = @splat(1),
                .sites = &.{},
                .embedded = null,
            } },
            .a7iv => .{ .a7iv = .compressed },
            .zr => .zr,
            .dng => .{ .dng = if (self.lift) .bayer else .linear },
            .arw => .{ .arw = .{ .red = self.red, .standard_black = self.lift } },
            .nef => .{ .nef = .{ .ev = self.ev, .lift_shadows = self.lift } },
            .cr2 => .cr2,
            .cr3 => .{ .cr3 = .{ .headroom_ev = self.ev } },
            .raf => .raf,
        };
        p.exposure_offset = self.exposure_offset;
        frame.baseline = self.baseline;
        frame.headroom = self.headroom;
        inline for (.{ "estimated_white", "estimated_start", "estimated_profile", "lens_warning" }) |notice| {
            @field(frame, notice) = @field(self, notice);
        }
    }
};

/// The camera record of a panorama from flowstate, or null for any other file.
pub fn record(data: []const u8) ?[]const u8 {
    const root = tiff.Ifd.root(data) catch return null;
    const bytes = root.values(50740, 1) catch return null;
    if (bytes.len <= name.len or !std.mem.eql(u8, bytes[0 .. name.len + 1], name ++ "\x00")) return null;
    return bytes[name.len + 1 ..];
}

pub fn read(data: []const u8, json: []const u8) !Prepared {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const camera = std.json.parseFromSliceLeaky(Camera, arena.allocator(), json, .{ .ignore_unknown_fields = true }) catch return error.InvalidDirectory;
    if (!(@abs(camera.baseline) <= 16 and camera.headroom >= 0 and camera.headroom <= 16 and @abs(camera.ev) <= 16 and @abs(camera.exposure_offset) <= 16)) return error.InvalidDirectory;
    for (camera.red) |v| if (!(@abs(v) <= 1)) return error.InvalidDirectory;
    const root = try tiff.Ifd.root(data);
    const noise = @import("raw_noise.zig").fromDng(root) catch return error.InvalidDirectory;
    var frame = try @import("dng_reader.zig").prepare(root);
    frame.noise = noise;
    camera.apply(&frame) catch |err| {
        @import("pages.zig").discard(std.heap.page_allocator, frame.colour.storage);
        return err;
    };
    return frame;
}

const Row = struct {
    tag: u16,
    kind: u16,
    count: u32,
    bytes: []const u8,

    fn earlier(_: void, a: Row, b: Row) bool {
        return a.tag < b.tag;
    }
};

const Directory = struct {
    arena: Allocator,
    rows: std.ArrayList(Row) = .empty,

    fn add(self: *Directory, tag: u16, kind: u16, count: usize, bytes: []const u8) !void {
        try self.rows.append(self.arena, .{ .tag = tag, .kind = kind, .count = @intCast(count), .bytes = bytes });
    }

    fn numbers(self: *Directory, tag: u16, comptime T: type, values: []const T) !void {
        const kind = switch (T) {
            u8 => 1,
            u16 => 3,
            u32 => 4,
            f64 => 12,
            else => comptime unreachable,
        };
        try self.add(tag, kind, values.len, std.mem.sliceAsBytes(try self.arena.dupe(T, values)));
    }

    fn text(self: *Directory, tag: u16, value: []const u8) !void {
        try self.add(tag, 2, value.len + 1, try std.mem.concat(self.arena, u8, &.{ value, "\x00" }));
    }

    fn ratios(self: *Directory, tag: u16, comptime signed: bool, values: []const f64) !void {
        const scale = 10_000_000;
        const bytes = try self.arena.alloc(i32, 2 * values.len);
        for (values, 0..) |v, i| {
            if (!(@abs(v) < 200)) return error.InvalidProfile;
            bytes[2 * i] = @intFromFloat(@round(v * scale));
            bytes[2 * i + 1] = scale;
        }
        try self.add(tag, if (signed) 10 else 5, values.len, std.mem.sliceAsBytes(bytes));
    }

    /// The same fields of another file. Leaves out what is damaged.
    fn copy(self: *Directory, source: tiff.Ifd, tags: []const u16) !void {
        for (tags) |tag| {
            const row = source.find(tag) orelse continue;
            const bytes = source.payload(row) catch continue;
            const kind = tiff.short(row[2..], source.order);
            const width: usize = switch (kind) {
                1, 2, 6, 7 => 1,
                3, 8 => 2,
                4, 9, 5, 10 => 4,
                12 => 8,
                else => continue,
            };
            if (bytes.len == 0 or bytes.len > 4096) continue;
            const own = try self.arena.dupe(u8, bytes);
            if (source.order == .big and width > 1) {
                var i: usize = 0;
                while (i < own.len) : (i += width) std.mem.reverse(u8, own[i..][0..width]);
            }
            try self.add(tag, kind, tiff.word(row[4..], source.order), own);
        }
    }

    fn size(self: *const Directory) usize {
        var total = 6 + 12 * self.rows.items.len;
        for (self.rows.items) |row| if (row.bytes.len > 4) {
            total += (row.bytes.len + 1) & ~@as(usize, 1);
        };
        return total;
    }

    fn write(self: *Directory, out: []u8, start: usize) void {
        std.mem.sortUnstable(Row, self.rows.items, {}, Row.earlier);
        std.mem.writeInt(u16, out[start..][0..2], @intCast(self.rows.items.len), .little);
        var next = start + 6 + 12 * self.rows.items.len;
        for (self.rows.items, 0..) |row, i| {
            const field = out[start + 2 + 12 * i ..][0..12];
            std.mem.writeInt(u16, field[0..2], row.tag, .little);
            std.mem.writeInt(u16, field[2..4], row.kind, .little);
            std.mem.writeInt(u32, field[4..8], row.count, .little);
            if (row.bytes.len <= 4) {
                @memcpy(field[8..][0..row.bytes.len], row.bytes);
                continue;
            }
            std.mem.writeInt(u32, field[8..12], @intCast(next), .little);
            @memcpy(out[next..][0..row.bytes.len], row.bytes);
            next += (row.bytes.len + 1) & ~@as(usize, 1);
        }
    }
};

pub fn tiles(size: [2]usize) [2]usize {
    return .{ (size[0] + edge - 1) / edge, (size[1] + edge - 1) / edge };
}

/// Everything before the first tile. `gain` is what the first photo's values
/// were multiplied by.
pub fn header(arena: Allocator, original: []const u8, frame: *const Prepared, size: [2]usize, headroom: f64, gain: f64) ![]u8 {
    const p = frame.camera_profile orelse return error.InvalidProfile;
    const across, const down = tiles(size);
    const count = across * down;
    var root = Directory{ .arena = arena };
    var exif = Directory{ .arena = arena };
    var place = Directory{ .arena = arena };
    const Shot = @import("capture.zig").Camera;
    const shot = Shot.read(original) catch Shot{ .root = tiff.Ifd.root(original) catch .empty, .exif = .empty };
    try root.copy(shot.root, &.{ 271, 315, 33432 });
    // Some converters only keep the name that belongs to the colour.
    if (shot.root.cameraName()) |camera| {
        try root.text(272, camera);
        try root.text(50708, camera);
    } else |_| try root.text(50708, name);
    // Everything about the exposure and the lens, but no maker notes: their
    // offsets and corrections belong to the original.
    try exif.copy(shot.exif, &.{
        33434, 33437, 34850, 34855, 34864, 34865, 34866, 34867, 36867, 36868, 36880, 36881, 36882, 37377, 37378, 37379, 37380, 37381,
        37382, 37383, 37384, 37385, 37386, 37520, 37521, 37522, 41986, 41987, 41989, 41990, 42032, 42033, 42034, 42035, 42036, 42037,
    });
    if (shot.root.long(34853)) |offset| {
        if (tiff.Ifd.init(shot.root.data, shot.root.order, offset)) |gps| {
            var tags: [32]u16 = undefined;
            for (&tags, 0..) |*tag, i| tag.* = @intCast(i);
            try place.copy(gps, &tags);
        } else |_| {}
    } else |_| {}
    try exif.add(36864, 7, 4, "0232");

    try root.numbers(254, u32, &.{0});
    try root.numbers(256, u32, &.{@intCast(size[0])});
    try root.numbers(257, u32, &.{@intCast(size[1])});
    try root.numbers(258, u16, &.{ 16, 16, 16 });
    try root.numbers(259, u16, &.{1});
    try root.numbers(262, u16, &.{34892});
    try root.numbers(274, u16, &.{1});
    try root.numbers(277, u16, &.{3});
    try root.numbers(284, u16, &.{1});
    try root.text(305, "flowstate");
    try root.numbers(322, u32, &.{edge});
    try root.numbers(323, u32, &.{edge});
    const starts = try arena.alloc(u32, count);
    const lengths = try arena.alloc(u32, count);
    @memset(lengths, tile_bytes);
    try root.add(324, 4, count, std.mem.sliceAsBytes(starts));
    try root.add(325, 4, count, std.mem.sliceAsBytes(lengths));
    const links = try arena.alloc(u32, 2);
    try root.add(34665, 4, 1, std.mem.sliceAsBytes(links[0..1]));
    if (place.rows.items.len > 0) try root.add(34853, 4, 1, std.mem.sliceAsBytes(links[1..2]));

    try root.numbers(50706, u8, &.{ 1, 4, 0, 0 });
    try root.numbers(50707, u8, &.{ 1, 1, 0, 0 });
    try root.numbers(50717, u32, &.{ 65535, 65535, 65535 });
    try root.ratios(50721, true, &p.matrix1.?);
    if (p.matrix2) |m| {
        try root.ratios(50722, true, &m);
        try root.numbers(50778, u16, &.{p.illuminant1.?});
        try root.numbers(50779, u16, &.{p.illuminant2.?});
    }
    if (p.camera_calibration) |pair| {
        try root.ratios(50723, true, &pair[0]);
        if (p.matrix2 != null) try root.ratios(50724, true, &pair[1]);
    }
    if (p.forward1) |m| try root.ratios(50964, true, &m);
    if (p.forward2) |m| try root.ratios(50965, true, &m);
    try root.ratios(50728, false, &frame.neutral);
    const file_exposure = measured.cameras.get(frame.model).matrices == null or frame.model == .cr2 or frame.model == .cr3;
    try root.ratios(50730, true, &.{headroom + if (file_exposure) frame.baseline else 0});
    if (frame.noise) |noise| {
        const scaled = noise.scaled(@splat(gain), 1);
        var pairs: [6]f64 = undefined;
        for (0..3) |c| {
            pairs[2 * c] = scaled.a[c];
            pairs[2 * c + 1] = scaled.b[c];
        }
        try root.numbers(51041, f64, &pairs);
    }
    const json = try std.json.Stringify.valueAlloc(arena, Camera.of(frame, headroom), .{});
    try root.numbers(50740, u8, try std.mem.concat(arena, u8, &.{ name ++ "\x00", json }));

    const second = 8 + root.size();
    const third = second + exif.size();
    const end = std.mem.alignForward(usize, if (place.rows.items.len > 0) third + place.size() else third, 4096);
    links[0] = @intCast(second);
    links[1] = @intCast(third);
    for (starts, 0..) |*start, i| start.* = std.math.cast(u32, end + i * tile_bytes) orelse return error.TooLarge;
    const bytes = try arena.alloc(u8, end);
    @memset(bytes, 0);
    @memcpy(bytes[0..8], "II*\x00\x08\x00\x00\x00");
    root.write(bytes, 8);
    exif.write(bytes, second);
    if (place.rows.items.len > 0) place.write(bytes, third);
    return bytes;
}

// One tile of colours that stay below sensor white.
fn testFrame(pixels: *[edge * edge][3]u16, body: measured.Body) Prepared {
    for (pixels, 0..) |*pixel, i| {
        const level = 400 + @as(f64, @floatFromInt(i / edge)) * 150;
        const hue = @as(f64, @floatFromInt(i % edge)) / 40.0;
        for (pixel, [3]f64{ 0.5, 1, 0.65 }, 0..) |*code, n, c| code.* = @intFromFloat(level * n * (1 + 0.45 * @sin(hue + @as(f64, @floatFromInt(c)) * 2.1)));
    }
    const p = measured.cameras.get(body).matrices orelse measured.arw;
    const identity = @import("perspective.zig").identity;
    return .{
        .model = switch (body) {
            .r6 => .{ .r6 = .{ .geometry = @import("r6_geometry.zig").uncorrected, .cal = .{
                .levels = .{ .iso = 800, .black = 0, .white = 65535, .headroom_ev = 0.15 },
                .signature = "",
                .neutral = .{ 0.5, 1, 0.65 },
                .baseline = 0.2,
                .diagonal = @splat(1),
            } } },
            .canon5d4 => .{ .canon5d4 = .{ .high_pedestal = false, .orientation = 1, .shadows = .{} } },
            .iphone => .{ .iphone = .{ .model = phones[2], .bayer = true, .first = p.matrix1.?, .second = p.matrix2.?, .analog = @splat(1), .sites = &.{}, .embedded = null } },
            .a7iv => .{ .a7iv = .compressed },
            .dng => .{ .dng = .bayer },
            .arw => .{ .arw = .{ .red = .{ 0.05, -0.15 } } },
            .nef => .{ .nef = .{ .ev = 0.3, .lift_shadows = true } },
            .cr3 => .{ .cr3 = .{ .headroom_ev = 0.1 } },
            inline .q3, .gr3, .zr, .cr2, .raf => |plain| plain,
        },
        .camera_profile = blk: {
            var own = p;
            own.camera_calibration = .{ identity, identity };
            if (body == .arw) own.exposure_offset = 0.25;
            break :blk own;
        },
        .estimated_profile = body == .arw or body == .cr3 or body == .raf or body == .nef,
        .input = .{ .built_in = true },
        .width = edge,
        .height = edge,
        .neutral = .{ 0.5, 1, 0.65 },
        .baseline = 0.2,
        .iso = 800,
        .noise = .{ .a = .{ 0.001, 0.002, 0.003 }, .b = @splat(1e-6) },
        .colour = .{ .storage = pixels },
    };
}

test "a panorama develops like the photos of every camera it was made from" {
    const t = std.testing;
    const pixels = try t.allocator.create([edge * edge][3]u16);
    defer t.allocator.destroy(pixels);
    const pictures = try t.allocator.alloc([3]f32, 2 * edge * edge);
    defer t.allocator.free(pictures);
    const settings = develop.Settings{};
    for (std.enums.values(measured.Body)) |body| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var frame = testFrame(pixels, body);
        try t.expectEqual(0, develop.sg_raw_profile_linear(&frame, 1, pictures.ptr, 3 * edge * edge, &settings));
        const start = try header(arena.allocator(), "", &frame, .{ edge, edge }, 1, 0.5);
        for (pixels) |*pixel| for (pixel) |*code| {
            code.* /= 2;
        };
        const data = try std.mem.concat(arena.allocator(), u8, &.{ start, std.mem.sliceAsBytes(pixels) });
        var joined: ?*Prepared = null;
        var w: usize = 0;
        var h: usize = 0;
        try t.expectEqual(0, develop.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &joined, &w, &h));
        defer develop.sg_raw_release(joined);
        try t.expectEqual([2]usize{ edge, edge }, .{ w, h });
        try t.expectEqual(body, std.meta.activeTag(joined.?.model));
        try t.expectEqual(frame.estimated_profile, joined.?.estimated_profile);
        for (joined.?.noise.?.a, [3]f64{ 0.0005, 0.001, 0.0015 }) |a, half| try t.expectApproxEqAbs(half, a, 1e-9);
        // Black is measured in the picture. It has its own checks.
        joined.?.colour.floor = 0;
        joined.?.colour.pooled = 0;
        try t.expectEqual(0, develop.sg_raw_profile_linear(joined.?, 1, pictures.ptr + edge * edge, 3 * edge * edge, &settings));
        for (pictures[0 .. edge * edge], pictures[edge * edge ..]) |a, b| {
            for (a, b) |x, y| try t.expectApproxEqAbs(x, y, 0.001);
        }
    }
}

test "a panorama keeps the shot data of its first photo in either byte order" {
    const t = std.testing;
    inline for (.{ std.lang.Endian.little, std.lang.Endian.big }) |order| {
        var original: [512]u8 = @splat(0);
        @memcpy(original[0..2], if (order == .little) "II" else "MM");
        std.mem.writeInt(u16, original[2..4], 42, order);
        std.mem.writeInt(u32, original[4..8], 8, order);
        std.mem.writeInt(u16, original[8..10], 3, order);
        tiff.field(&original, 10, order, 272, 2, 9, 200);
        tiff.field(&original, 22, order, 34665, 4, 1, 60);
        tiff.field(&original, 34, order, 34853, 4, 1, 120);
        @memcpy(original[200..209], "ILCE-7M4\x00");
        std.mem.writeInt(u16, original[60..62], 3, order);
        tiff.field(&original, 62, order, 33434, 5, 1, 220);
        tiff.field(&original, 74, order, 34855, 3, 1, if (order == .little) 640 else 640 << 16);
        tiff.field(&original, 86, order, 36867, 2, 20, 240);
        std.mem.writeInt(u32, original[220..224], 1, order);
        std.mem.writeInt(u32, original[224..228], 250, order);
        @memcpy(original[240..260], "2026:12:31 08:09:10\x00");
        std.mem.writeInt(u16, original[120..122], 1, order);
        tiff.field(&original, 122, order, 2, 5, 3, 300);
        for (0..6) |i| std.mem.writeInt(u32, original[300 + 4 * i ..][0..4], @intCast(i + 1), order);

        const pixels = try t.allocator.create([edge * edge][3]u16);
        defer t.allocator.destroy(pixels);
        const frame = testFrame(pixels, .a7iv);
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const start = try header(arena.allocator(), &original, &frame, .{ 600, 300 }, 0, 1);
        const root = try tiff.Ifd.root(start);
        // A checked camera's name must not send the file to that camera's reader.
        try t.expectEqualStrings("ILCE-7M4", try root.cameraName());
        const exif = try root.exif();
        try t.expectEqualStrings("2026:12:31 08:09:10", (try exif.values(36867, 2))[0..19]);
        try t.expectEqual(640, try tiff.sensitivity(root));
        const time = try exif.values(33434, 5);
        try t.expectEqual([2]u32{ 1, 250 }, [2]u32{ tiff.word(time, .little), tiff.word(time[4..], .little) });
        const gps = try tiff.Ifd.init(start, .little, try root.long(34853));
        const latitude = try gps.values(2, 5);
        for (0..6) |i| try t.expectEqual(i + 1, tiff.word(latitude[4 * i ..], .little));
        const places = try root.values(324, 4);
        try t.expectEqual(6, places.len / 4);
        for (0..6) |i| try t.expectEqual(start.len + i * tile_bytes, tiff.word(places[4 * i ..], .little));
    }
}
