//! A photo's edits as Lightroom writes them. Names, ranges and order come from
//! the reader's own tables, so the two directions cannot drift apart.
const std = @import("std");
const preset = @import("preset.zig");
const Raw = @import("raw_develop.zig").Settings;
const Settings = @import("develop.zig").Settings;
const Glow = @import("glow.zig").Glow;
const Rotation = @import("raw_rotation.zig").Rotation;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const invalid = error.InvalidEdit;

/// Lightroom writes most sliders as whole numbers.
fn digits(key: Str) f64 {
    if (std.mem.startsWith(u8, key, "Crop")) return 9;
    for ([_]struct { Str, f64 }{
        .{ "Exposure2012", 2 }, .{ "SharpenRadius", 1 },
    }) |entry| if (std.mem.eql(u8, entry[0], key)) return entry[1];
    return 0;
}

pub const Writer = struct {
    a: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    context: ?*anyopaque,
    report: *const fn (?*anyopaque, bool, [*:0]const u8) callconv(.c) void,

    pub fn print(self: *Writer, comptime format: Str, args: anytype) !void {
        try self.bytes.print(self.a, format, args);
    }

    pub fn number(self: *Writer, key: Str, value: f64, places: f64) !void {
        const scale = std.math.pow(f64, 10, places);
        // Adding zero turns -0 into 0.
        try self.print(" crs:{s}=\"{d}\"", .{ key, @round(value * scale) / scale + 0 });
    }

    pub fn text(self: *Writer, key: Str, value: Str) !void {
        try self.print(" crs:{s}=\"", .{key});
        for (value) |ch| switch (ch) {
            '&' => try self.print("&amp;", .{}),
            '<' => try self.print("&lt;", .{}),
            '>' => try self.print("&gt;", .{}),
            '"' => try self.print("&quot;", .{}),
            0...31 => try self.print(" ", .{}),
            else => try self.bytes.append(self.a, ch),
        };
        try self.print("\"", .{});
    }

    pub fn switched(self: *Writer, key: Str, value: bool) !void {
        try self.print(" crs:{s}=\"{s}\"", .{ key, if (value) "True" else "False" });
    }

    /// Something that has no place in Lightroom's settings.
    pub fn left(self: *Writer, comptime format: Str, args: anytype) !void {
        self.report(self.context, false, (try std.fmt.allocPrintSentinel(self.a, format, args, 0)).ptr);
    }

    /// Something that arrives, but not as it was.
    pub fn changed(self: *Writer, comptime format: Str, args: anytype) !void {
        self.report(self.context, true, (try std.fmt.allocPrintSentinel(self.a, format, args, 0)).ptr);
    }
};

// The reader stops at its key. This one is handed every slider in turn.
const Sliders = struct {
    out: *Writer,
    settings: *const Settings,
    crop: bool,

    fn unused(self: Sliders, key: Str) bool {
        // The crop already includes the manual adjustments we can represent.
        if (std.mem.startsWith(u8, key, "Perspective")) return true;
        if (std.mem.startsWith(u8, key, "Crop")) return !self.crop;
        if (std.mem.startsWith(u8, key, "Glow") and key.len > 4) return self.settings.glow.entries[0].amount == 0;
        return self.settings.vignette == 0 and std.mem.eql(u8, key, "PostCropVignetteStyle");
    }

    pub fn field(self: Sliders, key: Str, value: anytype, low: f64, high: f64) !bool {
        if (self.unused(key)) return false;
        const n: f64 = switch (@typeInfo(@TypeOf(value.*))) {
            .float => value.*,
            .int => @floatFromInt(value.*),
            else => @floatFromInt(@backingInt(value.*)),
        };
        if (!(n >= low and n <= high)) return invalid;
        // Classic still writes five grading controls under their older names.
        const name = for (preset.aliases) |alias| {
            if (std.mem.eql(u8, alias.current, key)) break alias.old;
        } else key;
        try self.out.number(name, n, digits(key));
        return false;
    }
};

// Lightroom has one glow, and flowstate one of each style.
fn oneGlow(out: *Writer, s: *Settings) !void {
    var chosen: ?Glow = null;
    for (s.glow.entries[0..@min(s.glow.count, s.glow.entries.len)]) |glow| {
        if (!glow.enabled or glow.amount == 0) continue;
        if (chosen == null) chosen = glow else try out.left("{s} glow", .{switch (glow.style) {
            .diffusion => "Diffusion",
            .bloom => "Bloom",
            .halation => "Halation",
            .motion => "Motion",
            .streak => "Streak",
            _ => return invalid,
        }});
    }
    s.glow.entries[0] = chosen orelse .{};
}

fn curve(out: *Writer, key: Str, line: @import("develop.zig").Curve) !void {
    try out.print("<crs:{s}><rdf:Seq>", .{key});
    const straight = [_]@import("curve.zig").Point{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 1 } };
    var previous: f64 = -1;
    for (if (line.points) |points| points[0..line.count] else &straight) |point| {
        const x = @round(point.x * 255);
        // Two points closer than Lightroom can tell apart are one.
        if (x == previous) continue;
        if (!(x > previous and x <= 255 and point.y >= 0 and point.y <= 1)) return invalid;
        try out.print("<rdf:li>{d}, {d}</rdf:li>", .{ x, @round(point.y * 255) });
        previous = x;
    }
    try out.print("</rdf:Seq></crs:{s}>", .{key});
}

// Rotate, Scale and offsets take a rectangle to another rectangle. Ask
// Develop for that rectangle after it has filled the empty corners. Lens
// correction goes across separately and must not be applied to the crop.
fn transformCrop(s: *Settings, width: usize, height: usize, file: Rotation) !void {
    const w, const h = file.size(width, height);
    var frame = s.*;
    frame.distortion = 0;
    frame.upright = @import("perspective.zig").identity;
    frame.vertical = 0;
    frame.horizontal = 0;
    frame.aspect = 0;
    const plan = try @import("geometry.zig").Plan.init(w, h, frame);
    const centre = @import("perspective.zig").map(&plan.inverse, plan.size / @as(@Vector(2, f64), @splat(2)));
    const m = plan.inverse;
    const half = plan.size * @Vector(2, f64){ @sqrt(m[0] * m[0] + m[3] * m[3]) / 2, @sqrt(m[1] * m[1] + m[4] * m[4]) / 2 };
    const upright = if (s.turns % 2 == 0) half else @Vector(2, f64){ half[1], half[0] };
    const size = @Vector(2, f64){ @floatFromInt(w), @floatFromInt(h) };
    const lo = (centre - upright) / size;
    const hi = (centre + upright) / size;
    frame.crop = .{ lo[0], lo[1], hi[0], hi[1] };
    frame.straighten -= s.rotation;
    frame.crop_ratio = 0;
    frame.sensor_orientation = 0;
    try @import("crop_frame.zig").toSensor(&frame, width, height, file);
    s.crop = frame.crop;
    s.straighten = frame.straighten;
}

fn write(out: *Writer, raw: *const Raw, camera: Str, width: usize, height: usize, orientation: u16) !void {
    if (!raw.valid()) return invalid;
    var s = (raw.develop orelse return invalid).*;
    const file = try Rotation.fromTag(orientation);
    const upright = !std.mem.eql(f64, &s.upright, &@import("perspective.zig").identity);
    const manual = s.rotation != 0 or s.scale != 100 or s.offset_x != 0 or s.offset_y != 0;
    var omitted = upright or s.vertical != 0 or s.horizontal != 0 or s.aspect != 0;
    const transformed = if (manual) blk: {
        transformCrop(&s, width, height, file) catch {
            omitted = true;
            if (s.rotation != 0) try out.left("Rotate", .{});
            if (s.scale != 100) try out.left("Scale", .{});
            if (s.offset_x != 0) try out.left("X", .{});
            if (s.offset_y != 0) try out.left("Y", .{});
            break :blk false;
        };
        break :blk true;
    } else false;
    if (!transformed) {
        @import("crop_frame.zig").toSensor(&s, width, height, file) catch {
            s.crop = .{ 0, 0, 1, 1 };
            s.straighten = 0;
            try out.left("Crop", .{});
        };
    }
    const shown: Rotation = @fromBackingInt(@intCast((@backingInt(file) + s.turns) % 4));
    const crop = s.straighten != 0 or !std.mem.eql(f64, &s.crop, &.{ 0, 0, 1, 1 });
    try oneGlow(out, &s);
    if (s.grain > 0 and s.grain_type != 0) try out.changed("Grain uses the Standard type", .{});

    try out.print(
        \\<x:xmpmeta xmlns:x="adobe:ns:meta/">
        \\<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        \\<rdf:Description rdf:about="" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
        \\ xmlns:tiff="http://ns.adobe.com/tiff/1.0/" tiff:Orientation="{d}"
    , .{shown.tag()});
    try out.print(" crs:Version=\"{s}\" crs:ProcessVersion=\"{s}\"", .{ preset.process, preset.process });
    try out.text("WhiteBalance", if (raw.custom_white) "Custom" else "As Shot");
    if (raw.custom_white) {
        try out.number("Temperature", raw.temperature, 0);
        try out.number("Tint", raw.tint, 0);
    }
    try out.number("Exposure2012", raw.exposure_ev, digits("Exposure2012"));
    _ = try preset.visitSliders(&s, Sliders{ .out = out, .settings = &s, .crop = crop });
    if (s.vertical != 0) try out.left("Vertical", .{});
    if (s.horizontal != 0) try out.left("Horizontal", .{});
    if (s.aspect != 0) try out.left("Aspect", .{});
    if (crop and omitted) try out.changed("Check the crop, which was made with Transform on", .{});
    try out.switched("ConvertToGrayscale", s.black_and_white);
    try out.text("ToneCurveName2012", if (s.curves[0].points == null) "Linear" else "Custom");
    // The base that Lightroom Classic 16.1 lists for each required camera.
    try out.text("CameraProfile", if (std.ascii.eqlIgnoreCase(camera, "LEICA Q3")) "Adobe Standard v2" else "Adobe Standard");
    try out.switched("HasSettings", true);
    try out.switched("HasCrop", crop);
    try out.switched("AlreadyApplied", false);
    try out.print(">\n", .{});
    // For a look known by name alone, Classic 16.1 takes the treatment from in here and nothing else.
    if (s.black_and_white) try out.print("<crs:Look><rdf:Description crs:Name=\"Adobe Monochrome\" crs:Amount=\"1\"><crs:Parameters crs:ConvertToGrayscale=\"True\"/></rdf:Description></crs:Look>", .{});
    for (preset.channels, s.curves) |key, line| try curve(out, key, line);
    if (s.masks) |set| try @import("mask_xmp.zig").write(out, set, file.size(width, height), @intCast(orientation));
    try out.print("</rdf:Description></rdf:RDF></x:xmpmeta>", .{});
}

/// `width` and `height` are the sensor's, `orientation` the original's EXIF
/// tag. The result belongs to the caller, the reported texts do not.
pub export fn sg_lightroom_xmp(raw: *const Raw, camera: [*:0]const u8, width: usize, height: usize, orientation: u16, context: ?*anyopaque, report: *const fn (?*anyopaque, bool, [*:0]const u8) callconv(.c) void, length: *usize) ?[*]u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var out = Writer{ .a = arena.allocator(), .context = context, .report = report };
    write(&out, raw, std.mem.span(camera), width, height, orientation) catch return null;
    const xml = std.heap.c_allocator.dupe(u8, out.bytes.items) catch return null;
    length.* = xml.len;
    return xml.ptr;
}
