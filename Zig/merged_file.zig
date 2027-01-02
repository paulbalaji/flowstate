//! Several photos in one linear DNG: an uncompressed picture in tiles, the shot
//! data that all of them share and what Develop has to know about its colours.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const develop = @import("raw_develop.zig");
const measured = @import("camera_profiles.zig");
const phones = @import("dcp_neutral.zig").iphone_models;
const Allocator = std.mem.Allocator;
const Prepared = develop.Prepared;

pub const edge = 256;
pub const tile_bytes = edge * edge * 6;

pub fn withinSizeLimit(size: [2]usize) bool {
    const width, const height = size;
    return @max(width, height) <= 65535 and
        width * height <= @import("raw_support.zig").maximum_sites;
}

/// What a file was made as. It starts the private data under its name.
pub const Kind = enum(c_int) {
    panorama = 1,
    double = 2,

    fn name(self: Kind) [:0]const u8 {
        return switch (self) {
            .panorama => "flowstate panorama",
            .double => "flowstate double exposure",
        };
    }
};

/// How a double exposure was made, so that it can be opened and made again.
pub const Recipe = struct {
    pub const Photo = struct {
        /// The project's checksum of the photo and its name at the time.
        sha256: []const u8,
        name: []const u8,
        /// Quarter turns clockwise that the photographer gave it.
        turns: u2 = 0,
    };

    /// How much the first photo counts, 0 to 1. The second has the rest.
    amount: f64,
    /// The middle of the second photo from the middle of the frame, in frames.
    x: f64 = 0,
    y: f64 = 0,
    /// 1 just fills the frame.
    size: f64 = 1,
    /// Two negatives in one enlarger instead of two exposures on one frame, and the
    /// stops of light it got on top.
    sandwich: bool = false,
    lift: f64 = 0,
    /// The first photo gives the frame.
    photos: [2]Photo,
};

/// The camera whose profile develops the picture, in DNGPrivateData. Other
/// apps use the standard tags.
const Camera = struct {
    camera: []const u8,
    phone: []const u8 = "",
    baseline: f64,
    headroom: f64,
    /// Of the first photo. The file only names an ISO that all of them share.
    iso: u32,
    /// Exposure that the profile of a Canon or Nikon adds.
    ev: f64 = 0,
    lift: bool = false,
    red: [2]f64 = .{ 0, 0 },
    exposure_offset: f64 = 0,
    estimated_white: bool = false,
    estimated_start: bool = false,
    estimated_profile: bool = false,
    lens_warning: bool = false,
    recipe: ?Recipe = null,

    fn of(frame: *const Prepared, headroom: f64) Camera {
        var self = Camera{
            .camera = @tagName(frame.model),
            .baseline = frame.baseline,
            .headroom = headroom,
            .iso = frame.iso,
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
            .canon5d4, .q3, .gr3, .a7iv, .zr, .cr2, .raf, .bayer => {},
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
            .bayer => .bayer,
        };
        p.exposure_offset = self.exposure_offset;
        frame.baseline = self.baseline;
        frame.iso = self.iso;
        frame.headroom = self.headroom;
        inline for (.{ "estimated_white", "estimated_start", "estimated_profile", "lens_warning" }) |notice| {
            @field(frame, notice) = @field(self, notice);
        }
    }
};

/// What flowstate wrote into a file that it merged, or null for any other file.
pub fn record(data: []const u8) ?struct { kind: Kind, json: []const u8 } {
    const root = tiff.Ifd.root(data) catch return null;
    const bytes = root.values(50740, 1) catch return null;
    for (std.enums.values(Kind)) |kind| {
        const name = kind.name();
        if (bytes.len > name.len and std.mem.eql(u8, bytes[0 .. name.len + 1], name[0 .. name.len + 1])) return .{ .kind = kind, .json = bytes[name.len + 1 ..] };
    }
    return null;
}

/// Whether a file that flowstate merged says that nothing is left of its photos' noise.
pub fn noiseReduced(data: []const u8) bool {
    if (record(data) == null) return false;
    const root = tiff.Ifd.root(data) catch return false;
    const bytes = root.read(50935, 5, 1) catch return false;
    const word = @import("dng_warp.zig").word;
    return word(bytes, root.order) > 0 and word(bytes, root.order) == word(bytes[4..], root.order);
}

/// Refuses the same files as `read`, without decoding a pixel. Its frame stays off the decoder's stack.
pub noinline fn check(data: []const u8, json: []const u8) !void {
    var frame: Prepared = undefined;
    try read(data, json, &frame, false);
}

pub inline fn read(data: []const u8, json: []const u8, frame: *Prepared, comptime decoded: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const camera = std.json.parseFromSliceLeaky(Camera, arena.allocator(), json, .{ .ignore_unknown_fields = true }) catch return error.InvalidDirectory;
    if (!(@abs(camera.baseline) <= 16 and camera.headroom >= 0 and camera.headroom <= 16 and @abs(camera.ev) <= 16 and @abs(camera.exposure_offset) <= 16)) return error.InvalidDirectory;
    for (camera.red) |v| if (!(@abs(v) <= 1)) return error.InvalidDirectory;
    const root = try tiff.Ifd.root(data);
    const noise = @import("raw_noise.zig").fromDng(root) catch return error.InvalidDirectory;
    const reader = @import("dng_reader.zig");
    frame.* = if (decoded) try reader.prepare(root, null) else try reader.inspect(root);
    frame.noise = noise;
    // The caller releases the frame even if the camera record is invalid.
    try camera.apply(frame);
}

/// The camera of a double exposure.
pub const neutral = blk: {
    var frame = @import("picture_light.zig").neutral;
    frame.camera_profile.?.model = "Double exposure";
    break :blk frame;
};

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

    fn find(self: *const Directory, tag: u16) ?Row {
        return for (self.rows.items) |row| {
            if (row.tag == tag) break row;
        } else null;
    }

    /// Keeps only those of `tags` that the other directory says the same about.
    fn keep(self: *Directory, other: *const Directory, tags: []const u16) void {
        var kept: usize = 0;
        for (self.rows.items) |row| {
            if (std.mem.findScalar(u16, tags, row.tag) != null) {
                const same = other.find(row.tag) orelse continue;
                if (same.kind != row.kind or !std.mem.eql(u8, same.bytes, row.bytes)) continue;
            }
            self.rows.items[kept] = row;
            kept += 1;
        }
        self.rows.items.len = kept;
    }

    fn ratio(self: *const Directory, tag: u16, index: usize) ?f64 {
        const row = self.find(tag) orelse return null;
        if (row.kind != 5 or row.bytes.len < 8 * index + 8) return null;
        const below = std.mem.readInt(u32, row.bytes[8 * index + 4 ..][0..4], .little);
        if (below == 0) return null;
        return @as(f64, @floatFromInt(std.mem.readInt(u32, row.bytes[8 * index ..][0..4], .little))) / @as(f64, @floatFromInt(below));
    }

    /// Latitude and longitude in degrees.
    fn at(self: *const Directory) ?[2]f64 {
        var out: [2]f64 = undefined;
        for (&out, [_]u16{ 1, 3 }, "SW") |*v, tag, back| {
            const side = self.find(tag) orelse return null;
            v.* = 0;
            for ([_]f64{ 1, 60, 3600 }, 0..) |part, i| v.* += (self.ratio(tag + 1, i) orelse return null) / part;
            if (side.bytes.len > 0 and side.bytes[0] == back) v.* = -v.*;
        }
        return out;
    }

    /// Metres above the sea.
    fn height(self: *const Directory) ?f64 {
        const metres = self.ratio(6, 0) orelse return null;
        const below = if (self.find(5)) |row| row.bytes.len > 0 and row.bytes[0] == 1 else false;
        return if (below) -metres else metres;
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

/// What the first photo says about itself, until another one says otherwise.
const Shots = struct {
    root: Directory,
    exif: Directory,
    place: Directory,

    // Everything about the exposure and the lens, but no maker notes: their
    // offsets and corrections belong to the original.
    const shared = [_]u16{
        33434, 33437, 34850, 34855, 34864, 34865, 34866, 34867, 37377, 37378, 37379, 37380, 37381, 37382, 37383, 37384, 37385, 37386,
        41986, 41987, 41989, 41990, 42032, 42033, 42034, 42035, 42036, 42037,
    };
    const time = [_]u16{ 36867, 36868, 36880, 36881, 36882, 37520, 37521, 37522 };
    const credit = [_]u16{ 271, 315, 33432 };
    // Version, position, height, time, datum and date. A direction or a speed
    // belongs to one photo.
    const position = [_]u16{ 0, 1, 2, 3, 4, 5, 6, 7, 18, 29 };
    /// How far apart GPS may put photos taken from one place, in metres.
    const near = 10;

    fn of(arena: Allocator, original: []const u8) !Shots {
        var self = Shots{ .root = .{ .arena = arena }, .exif = .{ .arena = arena }, .place = .{ .arena = arena } };
        const shot = shotData(original);
        if (shot.root.cameraName()) |camera| try self.root.text(272, camera) else |_| {}
        try self.root.copy(shot.root, &credit);
        try self.exif.copy(shot.exif, &(shared ++ time));
        const offset = shot.root.long(34853) catch return self;
        try self.place.copy(tiff.Ifd.init(shot.root.data, shot.root.order, offset) catch return self, &position);
        return self;
    }

    /// Leaves out what this photo says differently.
    pub fn agree(self: *Shots, original: []const u8) !void {
        const other = try of(self.root.arena, original);
        self.root.keep(&other.root, &(credit ++ .{272}));
        self.exif.keep(&other.exif, &shared);
        const here = self.place.at() orelse return self.place.rows.clearRetainingCapacity();
        const there = other.place.at() orelse return self.place.rows.clearRetainingCapacity();
        const metres = 111_320;
        const across = @rem(here[1] - there[1] + 540, 360) - 180;
        if (std.math.hypot(here[0] - there[0], across * @cos(std.math.degreesToRadians(here[0]))) * metres > near) return self.place.rows.clearRetainingCapacity();
        const same = if (self.place.height()) |up| if (other.place.height()) |high| @abs(up - high) <= near else false else false;
        if (!same) self.place.keep(&.{ .arena = self.place.arena }, &.{ 5, 6 });
    }
};

fn shotData(original: []const u8) @import("capture.zig").Camera {
    return @import("capture.zig").Camera.read(original) catch .{ .root = tiff.Ifd.root(original) catch .empty, .exif = .empty };
}

/// Everything before the first tile.
pub const Header = struct {
    root: Directory,
    shots: Shots,
    starts: []u32,
    links: []u32,
    /// Where the first tile begins.
    size: usize,

    /// `original` says what the first photo says and `frame` how to develop the
    /// picture. `gain` is what its values were multiplied by.
    pub fn init(arena: Allocator, original: []const u8, frame: *const Prepared, size: [2]usize, headroom: f64, gain: f64, recipe: ?Recipe) !Header {
        const kind: Kind = if (recipe == null) .panorama else .double;
        const p = frame.camera_profile orelse return error.InvalidProfile;
        const across, const down = tiles(size);
        const count = across * down;
        var shots = try Shots.of(arena, original);
        try shots.exif.add(36864, 7, 4, "0232");
        var root = Directory{ .arena = arena };
        // The name that belongs to the colour. Some converters only keep this one.
        const camera = if (kind == .panorama) shotData(original).root.cameraName() catch null else null;
        try root.text(50708, camera orelse kind.name());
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
        // Each photo of a double exposure brings its own noise, already reduced.
        if (kind == .double) try root.ratios(50935, false, &.{1});
        if (frame.noise) |noise| {
            const scaled = noise.scaled(@splat(gain), 1);
            var values: [6]f64 = undefined;
            for (0..3) |c| values[2 * c ..][0..2].* = .{ scaled.a[c], scaled.b[c] };
            try root.numbers(51041, f64, &values);
        }
        var entry = Camera.of(frame, headroom);
        entry.recipe = recipe;
        const json = try std.json.Stringify.valueAlloc(arena, entry, .{ .emit_null_optional_fields = false });
        try root.numbers(50740, u8, try std.mem.concat(arena, u8, &.{ kind.name(), "\x00", json }));

        var self = Header{ .root = root, .shots = shots, .starts = starts, .links = links, .size = 0 };
        self.size = std.mem.alignForward(usize, self.end(), 4096);
        for (starts, 0..) |*start, i| start.* = std.math.cast(u32, self.size + i * tile_bytes) orelse return error.TooLarge;
        return self;
    }

    // One more row for the link to a place.
    fn end(self: *const Header) usize {
        return 8 + self.root.size() + self.shots.root.size() + 12 + self.shots.exif.size() + self.shots.place.size();
    }

    pub fn write(self: *Header) ![]u8 {
        const arena = self.root.arena;
        var root = Directory{ .arena = arena };
        try root.rows.appendSlice(arena, self.root.rows.items);
        try root.rows.appendSlice(arena, self.shots.root.rows.items);
        const place = &self.shots.place;
        if (place.rows.items.len > 0) try root.add(34853, 4, 1, std.mem.sliceAsBytes(self.links[1..2]));
        const second = 8 + root.size();
        const third = second + self.shots.exif.size();
        self.links[0] = @intCast(second);
        self.links[1] = @intCast(third);
        const bytes = try arena.alloc(u8, self.size);
        @memset(bytes, 0);
        @memcpy(bytes[0..8], "II*\x00\x08\x00\x00\x00");
        root.write(bytes, 8);
        self.shots.exif.write(bytes, second);
        if (place.rows.items.len > 0) place.write(bytes, third);
        return bytes;
    }
};

/// The file while it is being made. Its tiles come first and its start last, so
/// it can't be opened before it's whole.
pub const Writer = struct {
    header: Header,
    fd: c_int,
    /// Where a check pretends that the drive is full.
    room: usize,
    /// What went to the drive, to compare with what it gives back.
    sums: []u64,
    start: []const u8 = &.{},

    pub fn init(header: Header, fd: c_int, room: usize) !Writer {
        const sums = try header.root.arena.alloc(u64, header.starts.len);
        try reserve(fd, header.size + header.starts.len * tile_bytes);
        return .{ .header = header, .fd = fd, .room = room, .sums = sums };
    }

    pub fn put(self: *const Writer, bytes: []const u8, tile: usize) !void {
        self.sums[tile] = std.hash.XxHash3.hash(0, bytes);
        try self.write(bytes, self.header.starts[tile]);
    }

    pub fn get(self: *const Writer, bytes: []u8, tile: usize) !void {
        try transfer(std.c.pread, self.fd, bytes, self.header.starts[tile]);
    }

    pub fn finish(self: *Writer) !void {
        self.start = try self.header.write();
        try self.write(self.start, 0);
    }

    /// Reads the finished file again, once it's flushed. True if nothing in it has changed.
    pub fn intact(self: *const Writer) !bool {
        const bytes = try std.heap.page_allocator.alloc(u8, @max(self.start.len, tile_bytes));
        defer std.heap.page_allocator.free(bytes);
        try transfer(std.c.pread, self.fd, bytes[0..self.start.len], 0);
        if (self.start.len == 0 or !std.mem.eql(u8, bytes[0..self.start.len], self.start)) return false;
        for (self.sums, 0..) |sum, tile| {
            try self.get(bytes[0..tile_bytes], tile);
            if (std.hash.XxHash3.hash(0, bytes[0..tile_bytes]) != sum) return false;
        }
        return true;
    }

    fn write(self: *const Writer, bytes: []const u8, at: usize) !void {
        if (at + bytes.len > self.room) {
            std.c._errno().* = @backingInt(std.c.E.NOSPC);
            return error.Disk;
        }
        try transfer(std.c.pwrite, self.fd, bytes, at);
    }
};

// fstore_t in sys/fcntl.h
const Space = extern struct {
    const preallocate = 42;
    flags: c_uint = 4, // F_ALLOCATEALL
    mode: c_int = 3, // F_PEOFPOSMODE
    offset: i64 = 0,
    length: i64,
    allocated: i64 = 0,
};

// Asks for the whole space at once. Some drives can't promise it.
pub fn reserve(fd: c_int, length: usize) !void {
    if (comptime @import("builtin").os.tag.isDarwin()) {
        var space = Space{ .length = @intCast(length) };
        if (std.c.fcntl(fd, Space.preallocate, &space) == -1 and std.c._errno().* == @backingInt(std.c.E.NOSPC)) return error.Disk;
    }
    if (std.c.ftruncate(fd, @intCast(length)) != 0) return error.Disk;
}

pub fn transfer(comptime call: anytype, fd: c_int, bytes: anytype, offset: usize) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = call(fd, bytes[done..].ptr, bytes.len - done, @intCast(offset + done));
        if (n < 0 and std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
        if (n <= 0) return error.Disk;
        done += @intCast(n);
    }
}

// One tile of colours that stay below sensor white.
pub fn testFrame(pixels: *[edge * edge][3]u16, body: measured.Body) Prepared {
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
            inline .q3, .gr3, .zr, .cr2, .raf, .bayer => |plain| plain,
        },
        .camera_profile = blk: {
            var own = p;
            own.camera_calibration = .{ identity, identity };
            if (body == .arw) own.exposure_offset = 0.25;
            // An ORF brings its own matrix. The joined file has to keep it.
            if (body == .bayer) {
                own.forward1 = measured.arw.forward1;
                own.forward2 = own.forward1;
            }
            break :blk own;
        },
        .estimated_profile = body == .arw or body == .cr3 or body == .raf or body == .bayer or body == .nef,
        .input = .{ .built_in = true },
        .width = edge,
        .height = edge,
        .neutral = .{ 0.5, 1, 0.65 },
        .baseline = 0.2,
        .iso = 800,
        .noise = .{ .a = .{ 0.001, 0.002, 0.003 }, .b = @splat(1e-6) },
        .colour = .{ .storage = @import("sample.zig").wrap(pixels) },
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
        var head = try Header.init(arena.allocator(), "", &frame, .{ edge, edge }, 1, 0.5, null);
        const start = try head.write();
        for (pixels) |*pixel| for (pixel) |*code| {
            code.* /= 2;
        };
        const data = try std.mem.concat(arena.allocator(), u8, &.{ start, std.mem.sliceAsBytes(pixels) });
        var joined: ?*Prepared = null;
        var w: usize = 0;
        var h: usize = 0;
        if (body == .q3) {
            // Reject an unknown camera after allocating the DNG pixels.
            const at = (std.mem.indexOf(u8, data, "\"q3\"") orelse return error.MissingCamera) + 1;
            data[at] = 'x';
            try t.expect(develop.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &joined, &w, &h) != 0);
            data[at] = 'q';
        }
        try t.expectEqual(0, develop.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &joined, &w, &h));
        defer develop.sg_raw_release(joined);
        try t.expectEqual([2]usize{ edge, edge }, .{ w, h });
        try t.expectEqual(body, std.meta.activeTag(joined.?.model));
        try t.expect(!develop.sg_raw_cleans(joined.?));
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

test "a panorama without a camera matrix keeps the exact general estimate" {
    const t = std.testing;
    const pixels = try t.allocator.create([edge * edge][3]u16);
    defer t.allocator.destroy(pixels);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var frame = testFrame(pixels, .bayer);
    frame.camera_profile = measured.all_sensors;
    var head = try Header.init(arena.allocator(), "", &frame, .{ edge, edge }, 1, 0.5, null);
    const data = try std.mem.concat(arena.allocator(), u8, &.{ try head.write(), std.mem.sliceAsBytes(pixels) });
    var joined: ?*Prepared = null;
    var size: [2]usize = undefined;
    try t.expectEqual(0, develop.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &joined, &size[0], &size[1]));
    defer develop.sg_raw_release(joined);
    try t.expectEqual(measured.all_sensors.matrix1, joined.?.camera_profile.?.matrix1);
    try t.expectEqual(measured.all_sensors.matrix2, joined.?.camera_profile.?.matrix2);
}

// What a camera writes about a photo, without the photo.
fn testShot(order: std.lang.Endian, shutter: u32, second: u8, north: u32, up: u32) [600]u8 {
    var out: [600]u8 = @splat(0);
    @memcpy(out[0..2], if (order == .little) "II" else "MM");
    std.mem.writeInt(u16, out[2..4], 42, order);
    std.mem.writeInt(u32, out[4..8], 8, order);
    std.mem.writeInt(u16, out[8..10], 3, order);
    tiff.field(&out, 10, order, 272, 2, 9, 200);
    tiff.field(&out, 22, order, 34665, 4, 1, 60);
    tiff.field(&out, 34, order, 34853, 4, 1, 120);
    @memcpy(out[200..209], "ILCE-7M4\x00");
    std.mem.writeInt(u16, out[60..62], 3, order);
    tiff.field(&out, 62, order, 33434, 5, 1, 220);
    tiff.field(&out, 74, order, 34855, 3, 1, @as(u32, 640) << (if (order == .little) 0 else 16));
    tiff.field(&out, 86, order, 36867, 2, 20, 240);
    @memcpy(out[240..260], "2026:12:31 08:09:10\x00");
    out[258] = '0' + second;
    std.mem.writeInt(u16, out[120..122], 6, order);
    tiff.field(&out, 122, order, 1, 2, 2, @as(u32, 'N') << (if (order == .little) 0 else 24));
    tiff.field(&out, 134, order, 2, 5, 3, 300);
    tiff.field(&out, 146, order, 3, 2, 2, @as(u32, 'W') << (if (order == .little) 0 else 24));
    tiff.field(&out, 158, order, 4, 5, 3, 324);
    tiff.field(&out, 170, order, 6, 5, 1, 348);
    tiff.field(&out, 182, order, 17, 5, 1, 348);
    for ([_][2]u32{ .{ 1, shutter }, .{ 51, 1 }, .{ 30, 1 }, .{ north, 100 }, .{ 0, 1 }, .{ 7, 1 }, .{ 0, 1 }, .{ up, 1 } }, [_]usize{ 220, 300, 308, 316, 324, 332, 340, 348 }) |ratio, at| {
        for (ratio, 0..) |v, i| std.mem.writeInt(u32, out[at + 4 * i ..][0..4], v, order);
    }
    return out;
}

test "a panorama says what all its photos say, and when the first was taken" {
    const t = std.testing;
    const pixels = try t.allocator.create([edge * edge][3]u16);
    defer t.allocator.destroy(pixels);
    var frame = testFrame(pixels, .a7iv);
    frame.iso = 640;
    inline for (.{ std.lang.Endian.little, std.lang.Endian.big }) |order| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const first = testShot(order, 250, 0, 1000, 20);
        // 3 m further north, then 60 m. A height that is off, then a shutter speed.
        for ([_][600]u8{ testShot(order, 250, 4, 1010, 25), testShot(order, 250, 4, 1200, 20), testShot(order, 250, 4, 1000, 90), testShot(order, 125, 4, 1000, 20) }, 0..) |second, case| {
            var head = try Header.init(arena.allocator(), &first, &frame, .{ 600, 300 }, 0, 1, null);
            for ([_][]const u8{ &first, &second }) |photo| try head.shots.agree(photo);
            const start = try head.write();
            const root = try tiff.Ifd.root(start);
            // A checked camera's name must not send the file to that camera's reader.
            try t.expectEqualStrings("ILCE-7M4", try root.cameraName());
            const exif = try root.exif();
            try t.expectEqualStrings("2026:12:31 08:09:10", (try exif.values(36867, 2))[0..19]);
            try t.expectEqual(640, try tiff.sensitivity(root));
            if (case == 3) try t.expect(exif.find(33434) == null) else {
                const time = try exif.values(33434, 5);
                try t.expectEqual([2]u32{ 1, 250 }, [2]u32{ tiff.word(time, .little), tiff.word(time[4..], .little) });
            }
            if (case == 1) try t.expect(root.find(34853) == null) else {
                const gps = try tiff.Ifd.init(start, .little, try root.long(34853));
                try t.expectEqual(1000, tiff.word((try gps.values(2, 5))[16..], .little));
                try t.expectEqual(case == 2, gps.find(6) == null);
                try t.expect(gps.find(17) == null);
            }
            const places = try root.values(324, 4);
            try t.expectEqual(6, places.len / 4);
            for (0..6) |i| try t.expectEqual(start.len + i * tile_bytes, tiff.word(places[4 * i ..], .little));
        }
        // Photos of different sensitivities still develop like the first.
        var other = testShot(order, 250, 4, 1000, 20);
        tiff.field(&other, 74, order, 34855, 3, 1, @as(u32, 100) << (if (order == .little) 0 else 16));
        var head = try Header.init(arena.allocator(), &first, &frame, .{ edge, edge }, 0, 1, null);
        try head.shots.agree(&other);
        const data = try std.mem.concat(arena.allocator(), u8, &.{ try head.write(), std.mem.sliceAsBytes(pixels) });
        try t.expectError(error.MissingTag, tiff.sensitivity(try tiff.Ifd.root(data)));
        var joined: ?*Prepared = null;
        var size: [2]usize = undefined;
        try t.expectEqual(0, develop.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &joined, &size[0], &size[1]));
        defer develop.sg_raw_release(joined);
        try t.expectEqual(640, joined.?.iso);
    }
}
