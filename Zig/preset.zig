//! Preset import. The short-lived syntax tree and input can be dropped
//! before the caller renders or copies the recipe into the catalogue.
const std = @import("std");
const d = @import("develop.zig");
const Raw = @import("raw_develop.zig").Settings;
const file = @import("preset_file.zig");
const creative = @import("creative_profile.zig");
const Point = @import("curve.zig").Point;
const Node = file.Node;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const invalid = error.InvalidPreset;

fn is(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

fn scalar(node: *const Node, low: f64, high: f64) !f64 {
    if (node.first != null) return invalid;
    const v = try file.number(node.text);
    if (v < low or v > high) return invalid;
    return v;
}

fn boolean(node: *const Node) !bool {
    if (node.first != null) return invalid;
    if (std.ascii.eqlIgnoreCase(node.text, "true") or is(node.text, "1")) return true;
    if (std.ascii.eqlIgnoreCase(node.text, "false") or is(node.text, "0")) return false;
    return invalid;
}

fn code(s: Str) !f64 {
    const digits = std.mem.trim(u8, s, " \t\r\n");
    if (digits.len == 0 or digits.len > 3 or std.mem.indexOfNone(u8, digits, "0123456789") != null) return invalid;
    const value = std.fmt.parseInt(u8, digits, 10) catch return invalid;
    return @as(f64, @floatFromInt(value)) / 255;
}

fn curve(a: Allocator, node: *const Node, amount: f64) !d.Curve {
    var points: [256]Point = undefined;
    var count: usize = 0;
    const seq = node.child("rdf:Seq");
    if (node.text.len != 0) return invalid;
    if (seq) |list| if (list != node.first or list.next != null or list.text.len != 0) return invalid;
    var item = (seq orelse node).first;
    while (item) |entry| {
        if (entry.first != null or count == points.len) return invalid;
        var x: f64 = undefined;
        var y: f64 = undefined;
        if (seq != null) {
            if (!is(entry.key, "rdf:li")) return invalid;
            const split = std.mem.indexOfScalar(u8, entry.text, ',') orelse return invalid;
            x = try code(entry.text[0..split]);
            y = try code(entry.text[split + 1 ..]);
            item = entry.next;
        } else {
            const output = entry.next orelse return invalid;
            if (entry.key.len != 0 or output.key.len != 0 or output.first != null) return invalid;
            x = try code(entry.text);
            y = try code(output.text);
            item = output.next;
        }
        if (count != 0 and points[count - 1].x >= x) return invalid;
        points[count] = .{ .x = x, .y = y };
        count += 1;
    }
    if (count < 2) return invalid;
    // Keep inset endpoints. Adding flat knots would also change the
    // curvature of the interior intervals in the natural spline.
    for (points[0..count]) |*p| p.y = std.math.clamp(p.x + amount * (p.y - p.x), 0, 1);
    if (amount == 0 or (count == 2 and points[0].x == 0 and points[0].y == 0 and points[1].x == 1 and points[1].y == 1)) return .{};
    return .{ .points = (try a.dupe(Point, points[0..count])).ptr, .count = count };
}

fn slider(s: *d.Settings, node: *const Node) !bool {
    const key = node.key;
    const Field = struct { Str, *f32, f64, f64 };
    const cal = &s.calibration;
    const fields = [_]Field{
        .{ "Contrast2012", &s.contrast, -100, 100 },                      .{ "Whites2012", &s.whites, -100, 100 },                                  .{ "Blacks2012", &s.blacks, -100, 100 },
        .{ "Highlights2012", &s.highlights, -100, 100 },                  .{ "Shadows2012", &s.shadows, -100, 100 },                                .{ "ParametricShadows", &s.regions[0], -100, 100 },
        .{ "ParametricDarks", &s.regions[1], -100, 100 },                 .{ "ParametricLights", &s.regions[2], -100, 100 },                        .{ "ParametricHighlights", &s.regions[3], -100, 100 },
        .{ "ParametricShadowSplit", &s.splits[0], 1, 99 },                .{ "ParametricMidtoneSplit", &s.splits[1], 1, 99 },                       .{ "ParametricHighlightSplit", &s.splits[2], 1, 99 },
        .{ "Vibrance", &s.vibrance, -100, 100 },                          .{ "Saturation", &s.saturation, -100, 100 },                              .{ "ColorGradeBlending", &s.blending, 0, 100 },
        .{ "SplitToningBalance", &s.balance, -100, 100 },                 .{ "Texture", &s.texture, -100, 100 },                                    .{ "Clarity2012", &s.clarity, -100, 100 },
        .{ "Dehaze", &s.dehaze, -100, 100 },                              .{ "LuminanceSmoothing", &s.luminance, 0, 100 },                          .{ "LuminanceNoiseReductionDetail", &s.luma_detail, 0, 100 },
        .{ "LuminanceNoiseReductionContrast", &s.luma_contrast, 0, 100 }, .{ "ColorNoiseReduction", &s.chroma, 0, 100 },                            .{ "ColorNoiseReductionDetail", &s.chroma_detail, 0, 100 },
        .{ "ColorNoiseReductionSmoothness", &s.smoothness, 0, 100 },      .{ "Sharpness", &s.sharpen, 0, 150 },                                     .{ "SharpenRadius", &s.radius, 0.5, 3 },
        .{ "SharpenDetail", &s.detail, 0, 100 },                          .{ "SharpenEdgeMasking", &s.masking, 0, 100 },                            .{ "LensManualDistortionAmount", &s.distortion, -100, 100 },
        .{ "VignetteAmount", &s.lens_amount, -100, 100 },                 .{ "VignetteMidpoint", &s.lens_midpoint, 0, 100 },                        .{ "PerspectiveVertical", &s.vertical, -100, 100 },
        .{ "PerspectiveHorizontal", &s.horizontal, -100, 100 },           .{ "PerspectiveRotate", &s.rotation, -10, 10 },                           .{ "PerspectiveAspect", &s.aspect, -100, 100 },
        .{ "PerspectiveScale", &s.scale, 50, 150 },                       .{ "PerspectiveX", &s.offset_x, -100, 100 },                              .{ "PerspectiveY", &s.offset_y, -100, 100 },
        .{ "PostCropVignetteAmount", &s.vignette, -100, 100 },            .{ "PostCropVignetteMidpoint", &s.midpoint, 0, 100 },                     .{ "PostCropVignetteRoundness", &s.roundness, -100, 100 },
        .{ "PostCropVignetteFeather", &s.feather, 0, 100 },               .{ "PostCropVignetteHighlightContrast", &s.vignette_highlights, 0, 100 }, .{ "GrainAmount", &s.grain, 0, 100 },
        .{ "GrainSize", &s.size, 0, 100 },                                .{ "GrainFrequency", &s.roughness, 0, 100 },                              .{ "ShadowTint", &cal.shadow_tint, -100, 100 },
        .{ "RedHue", &cal.hue[0], -100, 100 },                            .{ "RedSaturation", &cal.saturation[0], -100, 100 },                      .{ "GreenHue", &cal.hue[1], -100, 100 },
        .{ "GreenSaturation", &cal.saturation[1], -100, 100 },            .{ "BlueHue", &cal.hue[2], -100, 100 },                                   .{ "BlueSaturation", &cal.saturation[2], -100, 100 },
    };
    for (fields) |f| if (is(key, f[0])) {
        f[1].* = @floatCast(try scalar(node, f[2], f[3]));
        return true;
    };
    inline for (.{ "Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta" }, 0..) |band, i| {
        if (is(key, "HueAdjustment" ++ band)) {
            s.mixer[i].hue = try scalar(node, -100, 100);
            return true;
        } else if (is(key, "SaturationAdjustment" ++ band)) {
            s.mixer[i].saturation = try scalar(node, -100, 100);
            return true;
        } else if (is(key, "LuminanceAdjustment" ++ band)) {
            s.mixer[i].luminance = try scalar(node, -100, 100);
            return true;
        } else if (is(key, "GrayMixer" ++ band)) {
            s.grey_mix[i] = @floatCast(try scalar(node, -100, 100));
            return true;
        }
    }
    inline for (.{ "Shadow", "Midtone", "Highlight", "Global" }, 0..) |zone, i| {
        const split = i == 0 or i == 2;
        const prefix = if (split) "SplitToning" else "ColorGrade";
        if (is(key, prefix ++ zone ++ "Hue")) {
            s.grading[i].hue = try scalar(node, 0, 360);
            return true;
        } else if (is(key, prefix ++ zone ++ (if (split) "Saturation" else "Sat"))) {
            s.grading[i].saturation = try scalar(node, 0, 100);
            return true;
        } else if (is(key, "ColorGrade" ++ zone ++ "Lum")) {
            s.grading[i].luminance = try scalar(node, -100, 100);
            return true;
        }
    }
    inline for (.{ "Left", "Top", "Right", "Bottom" }, 0..) |edge, i| {
        if (is(key, "Crop" ++ edge)) {
            s.crop[i] = try scalar(node, 0, 1);
            return true;
        }
    }
    if (is(key, "PostCropVignetteStyle")) {
        const style = try scalar(node, 1, 3);
        if (style != @trunc(style)) return invalid;
        s.vignette_style = @intFromFloat(style);
        return true;
    }
    if (is(key, "CropAngle")) {
        s.straighten = try scalar(node, -45, 45);
        return true;
    }
    return false;
}

fn channel(key: Str) ?usize {
    for ([_]Str{ "ToneCurvePV2012", "ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue" }, 0..) |name, i| if (is(key, name)) return i;
    return null;
}

fn metadata(key: Str) bool {
    for ([_]Str{ "Name", "ShortName", "SortName", "Description", "Group", "Copyright", "UUID", "Version", "CompatibleVersion", "ProcessVersion", "PresetType", "HasSettings", "Cluster", "ContactInfo", "Stubbed" }) |name| if (is(key, name)) return true;
    return std.mem.startsWith(u8, key, "Supports") or std.mem.startsWith(u8, key, "ShowIn") or std.mem.startsWith(u8, key, "rdf:");
}

fn body(n: *const Node) *const Node {
    return n.child("rdf:Description") orelse n;
}

const Preset = struct {
    arena: std.heap.ArenaAllocator,
    raw: Raw = .{},
    edits: d.Settings = .{},
    profile: creative.Profile = .{},
    unavailable: ?[*:0]const u8 = null,
    keys: [2]std.ArrayList([*:0]const u8) = .{ .empty, .empty },

    fn record(self: *Preset, key: Str, applied: bool) !void {
        const a = self.arena.allocator();
        try self.keys[@intFromBool(applied)].append(a, try a.dupeSentinel(u8, key, 0));
    }

    fn table(self: *Preset, root: *const Node, params: *const Node, node: *const Node, amount: f64, scratch: Allocator) !bool {
        const id = node.text;
        if (id.len != 32 or std.mem.indexOfNone(u8, id, "0123456789abcdefABCDEF") != null) return error.InvalidTable;
        const key = try std.mem.concat(scratch, u8, &.{ "Table_", id });
        const encoded = params.child(key) orelse root.child(key) orelse return false;
        const rgb = is(node.key, "RGBTable");
        const a = self.arena.allocator();
        const bytes = try creative.unpack(if (rgb) scratch else a, encoded.text, id);

        if (rgb) {
            const scale = if (params.child("RGBTableAmount")) |v| try scalar(v, 0, 2) else 1;
            const grid = try creative.Table.init(a, bytes, amount * scale);
            if (amount * scale != 0) self.profile.rgb = grid;
        } else {
            const grid = try creative.hsv(bytes, amount);
            if (amount != 0) self.profile.colour = grid;
        }
        return true;
    }

    fn map(self: *Preset, node: *const Node, parent: *const Node) !bool {
        const key = node.key;
        if (is(key, "Exposure2012")) {
            self.raw.exposure_ev = try scalar(node, -5, 5);
        } else if (is(key, "ConvertToGrayscale")) {
            // RAW monochrome selects an external camera treatment. Presets
            // instead use the shared mix on the colour image, also for JPEG.
            self.edits.black_and_white = try boolean(node);
        } else if (std.mem.startsWith(u8, key, "GrayMixer") and parent.child("ConvertToGrayscale") != null and
            !try boolean(parent.child("ConvertToGrayscale").?))
        {
            return false;
        } else if (is(key, "WhiteBalance") or is(key, "Temperature") or is(key, "Tint")) {
            const mode = parent.value("WhiteBalance");
            if (is(mode, "As Shot")) return is(key, "WhiteBalance");
            // Resolve Auto per destination photo through the shared white balance
            // service. Until then leave the current white intact and report Auto
            // and any accompanying Temperature and Tint as unapplied.
            if (mode.len != 0 and !is(mode, "Custom")) return false;
            const temp = parent.child("Temperature") orelse return false;
            const tint = parent.child("Tint") orelse return false;
            self.raw.temperature = try scalar(temp, 2000, 50000);
            self.raw.tint = try scalar(tint, -150, 150);
            self.raw.custom_white = true;
        } else return slider(&self.edits, node);
        return true;
    }

    fn fields(self: *Preset, root: *const Node, parent: *const Node, profile: bool, amount: f64, scratch: Allocator) !void {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var item = parent.first;
        while (item) |node| : (item = node.next) {
            const key = node.key;
            if (key.len == 0) return invalid;
            if (metadata(key)) continue;
            if (seen.count() >= 1024 or (try seen.getOrPut(scratch, key)).found_existing) return invalid;
            if (is(key, "CameraModelRestriction") and node.text.len == 0) continue;
            if (std.mem.startsWith(u8, key, "Table_") or is(key, "Look")) continue;
            if (profile and is(key, "Amount")) continue;
            if (is(key, "ToneCurveName2012") and parent.child("ToneCurvePV2012") != null) continue;
            if (is(key, "RGBTableAmount") and parent.child("RGBTable") != null) continue;
            if (is(key, "LookTable") or is(key, "RGBTable")) {
                const applied = self.table(root, parent, node, amount, scratch) catch |err| switch (err) {
                    error.UnsupportedTable => false,
                    else => return err,
                };
                try self.record(key, applied);
                continue;
            }
            if (channel(key)) |i| {
                const knots = try curve(self.arena.allocator(), node, amount);
                if (profile) self.profile.curves[i] = knots else self.edits.curves[i] = knots;
                try self.record(key, true);
            } else {
                // Profile parameters must not overwrite the user's own sliders.
                const applied = if (parent != root and !is(key, "ConvertToGrayscale")) false else try self.map(node, parent);
                try self.record(key, applied);
            }
        }
    }

    fn parse(self: *Preset, input: Str) !void {
        var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer temp.deinit();
        const scratch = temp.allocator();
        const root = try file.read(scratch, input);
        const standalone = is(root.value("PresetType"), "Look") or root.child("RGBTable") != null or root.child("LookTable") != null;
        const nested = root.child("Look");
        if (nested != null and standalone) return invalid;
        const wrapper = if (nested) |n| body(n) else root;
        const amount = if (wrapper.child("Amount")) |n| try scalar(n, 0, 2) else 1;
        try self.fields(root, root, standalone, if (standalone) amount else 1, scratch);
        const params = if (wrapper.child("Parameters")) |p| body(p) else wrapper;
        if (nested != null) {
            try self.fields(root, params, true, amount, scratch);
            try self.record("Look", self.profile.colour != null or self.profile.rgb != null);
        }
        if (self.profile.colour != null or self.profile.rgb != null or !std.meta.eql(self.profile.curves, (creative.Profile{}).curves)) self.edits.profile = &self.profile;
        // A profile name alone carries no rendering data. Prefer an explicit
        // treatment, including a colour reset, over a hint in the name.
        const named = if (nested == null) "" else wrapper.value("Name");
        const camera = root.value("CameraProfile");
        const missing = if (self.edits.profile == null and named.len != 0) named else camera;
        if (missing.len != 0) {
            self.unavailable = try self.arena.allocator().dupeSentinel(u8, missing, 0);
            if (root.child("ConvertToGrayscale")) |mode| {
                self.edits.black_and_white = try boolean(mode);
            } else if (params.child("ConvertToGrayscale") == null) {
                self.edits.black_and_white = std.ascii.endsWithIgnoreCase(missing, "Monochrome") or
                    std.ascii.startsWithIgnoreCase(missing, "B&W ") or is(missing, "B&W");
            }
        }
        if (self.keys[0].items.len + self.keys[1].items.len == 0) return invalid;
        const a, const b, const c = self.edits.splits;
        const l, const t, const r, const bottom = self.edits.crop;
        if (a >= b or b >= c or l >= r or t >= bottom) return invalid;
        self.raw.develop = &self.edits;
    }
};

pub export fn sg_preset_read(bytes: ?[*]const u8, len: usize, out: ?*?*Preset) c_int {
    const slot = out orelse return 1;
    slot.* = null;
    const data = bytes orelse return 1;
    if (len > 8 << 20 or len > std.math.maxInt(usize) - @intFromPtr(data)) return 2;
    const page = std.heap.page_allocator;
    const preset = page.create(Preset) catch return 4;
    preset.* = .{ .arena = std.heap.ArenaAllocator.init(page) };
    preset.parse(data[0..len]) catch |err| {
        sg_preset_release(preset);
        return switch (err) {
            error.OutOfMemory => 4,
            error.InvalidTable => 3,
            else => 2,
        };
    };
    slot.* = preset;
    return 0;
}

pub export fn sg_preset_settings(preset: *const Preset) *const Raw {
    return &preset.raw;
}

pub export fn sg_preset_unavailable_profile(preset: *const Preset) ?[*:0]const u8 {
    return preset.unavailable;
}

pub export fn sg_preset_key(preset: *const Preset, applied: bool, index: usize) ?[*:0]const u8 {
    const keys = preset.keys[@intFromBool(applied)].items;
    return if (index >= keys.len) null else keys[index];
}

pub export fn sg_preset_release(preset: ?*Preset) void {
    const p = preset orelse return;
    p.arena.deinit();
    std.heap.page_allocator.destroy(p);
}

const start = "<r:RDF xmlns:r=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\" xmlns:c=\"http://ns.adobe.com/camera-raw-settings/1.0/\"><r:Description ";
const end = "</r:Description></r:RDF>";
const point_curve = "<c:ToneCurvePV2012><r:Seq><r:li>0, 0</r:li><r:li>255, 128</r:li></r:Seq></c:ToneCurvePV2012>";
// Synthetic 2x2x2 linear ProPhoto cube exchanges red and blue. The HSV
// fixture rotates one hue sector pair with no saturation or value change.
const cube = "c:RGBTable=\"ea2fc7fd0fc2d459b8ba750646399f46\" c:Table_ea2fc7fd0fc2d459b8ba750646399f46=\"71000OcImwBRLy1{X$/w/i]evL+thqoK^IkJyIpwX{N$0(|$4`I5F4S?81\"";
const rotation = "c:LookTable=\"d29ec95fff650e0da6afff4ba8393c03\" c:Table_d29ec95fff650e0da6afff4ba8393c03=\"M0000KZk$u}gwKGF]T{+%XwnI3Lj(9{+3b4kZ+x1mQ3\"";

fn fixture(bytes: Str) !*Preset {
    const input = try std.testing.allocator.dupe(u8, bytes);
    defer std.testing.allocator.free(input);
    var handle: ?*Preset = null;
    try std.testing.expectEqual(0, sg_preset_read(input.ptr, input.len, &handle));
    @memset(input, 0);
    return handle.?;
}

test "whole legacy and XMP presets produce the same pixels without applying a mask globally" {
    const xmp = start ++ "c:ShadowTint=\"-8\" c:RedHue=\"-16\" c:GreenHue=\"12\" c:BlueHue=\"14\" " ++
        "c:RedSaturation=\"7\" c:GreenSaturation=\"-5\" c:BlueSaturation=\"-21\" " ++
        "c:Highlights2012=\"-45\" c:Shadows2012=\"32\" c:Exposure2012=\"+1\" c:Vibrance=\"+22\" c:HueAdjustmentBlue=\"-18\" c:Sharpness=\"0\" c:CameraProfile=\"Unavailable\">" ++
        point_curve ++ "<c:Masks><r:Description c:Saturation=\"-100\"/></c:Masks>" ++ end;
    const template =
        \\s = { type = "Develop", value = { settings = {
        \\  ShadowTint = -8, RedHue = -16, GreenHue = 12, BlueHue = 14,
        \\  RedSaturation = 7, GreenSaturation = -5, BlueSaturation = -21,
        \\  Highlights2012 = -45, Shadows2012 = 32, Exposure2012 = 1, Vibrance = 22, ["HueAdjustmentBlue"] = -18,
        \\  ToneCurvePV2012 = {0, 0, 255, 128}, Sharpness = 0,
        \\  Masks = { {Saturation = -100} }, CameraProfile = "Unavailable",
        \\} } }
    ;
    const points = [_]Point{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 128.0 / 255.0 } };
    var expected = d.Settings{ .vibrance = 22, .highlights = -45, .shadows = 32 };
    expected.calibration = .{ .shadow_tint = -8, .hue = .{ -16, 12, 14 }, .saturation = .{ 7, -5, -21 } };
    expected.mixer[5].hue = -18;
    expected.curves[0] = .{ .points = &points, .count = 2 };
    const input = [_]f32{ 0.1, 0.25, 0.7, 0.7, 0.3, 0.1 };
    var reference = input;
    try std.testing.expectEqual(0, d.sg_develop(&reference, 6, 2, 1, 2, &expected));
    for ([_]Str{ xmp, template }) |bytes| {
        const handle = try fixture(bytes);
        defer sg_preset_release(handle);
        const settings = sg_preset_settings(handle);
        try std.testing.expectEqual(1, settings.exposure_ev);
        try std.testing.expectEqual(14, handle.keys[1].items.len);
        try std.testing.expectEqual(2, handle.keys[0].items.len);
        try std.testing.expectEqualStrings("CameraProfile", std.mem.span(sg_preset_key(handle, false, @intFromBool(is(bytes, template))).?));
        var pixels = input;
        try std.testing.expectEqual(0, d.sg_develop(&pixels, 6, 2, 1, 2, settings.develop));
        try std.testing.expectEqualSlices(f32, &reference, &pixels);
    }
}

test "standalone and nested profiles own the table and curve and honour Amount" {
    const cases = [_]struct { Str, [3]f32 }{
        .{ start ++ "c:PresetType=\"Look\" c:Amount=\"0\" " ++ cube ++ ">" ++ point_curve ++ end, .{ 1, 0, 0 } },
        .{ start ++ "c:PresetType=\"Look\" c:Amount=\"1\" " ++ cube ++ ">" ++ point_curve ++ end, .{ 0, 0, 0.215861 } },
        .{ start ++ "><c:Look><r:Description c:Amount=\"0.5\"><c:Parameters><r:Description " ++ cube ++ "/></c:Parameters></r:Description></c:Look>" ++ end, .{ 0.5, 0, 0.5 } },
        .{ start ++ "c:Amount=\"0.5\" " ++ rotation ++ ">" ++ end, .{ 1, 1, 0 } },
        .{ start ++ rotation ++ ">" ++ point_curve ++ end, .{ 0, 0.215861, 0 } },
    };
    for (cases) |case| {
        const handle = try fixture(case[0]);
        defer sg_preset_release(handle);
        var pixels = [_]f32{ 1, 0, 0, -0.1, 0.5, 1.2 };
        try std.testing.expectEqual(0, d.sg_develop(&pixels, 6, 2, 1, 4, sg_preset_settings(handle).develop));
        for (pixels[0..3], case[1]) |actual, expected| try std.testing.expectApproxEqAbs(expected, actual, 1e-5);
        for (pixels) |x| try std.testing.expect(std.math.isFinite(x));
    }
}

test "invalid documents, executable Lua, malformed tables and invalid sliders never yield a partial recipe" {
    const cases = [_]struct { Str, c_int }{
        .{ "<!DOCTYPE x [<!ENTITY x '100'>]>" ++ start ++ "c:Vibrance=\"&x;\">" ++ end, 2 },
        .{ start ++ "c:Exposure2012=\"1\">", 2 },
        .{ start ++ "c:Sharpness=\"NaN\">" ++ end, 2 },
        .{ start ++ "c:ParametricShadowSplit=\"52\">" ++ end, 2 },
        .{ start ++ "c:Vibrance=\"10\"><c:Vibrance>20</c:Vibrance>" ++ end, 2 },
        .{ start ++ "c:Vibrance=\"10\">" ++ "<c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M><c:M>" ++ end, 2 },
        .{ "s={type='Develop',value={settings={Exposure2012=eval()}}}", 2 },
        .{ "s={type='Develop',value={settings={ToneCurvePV2012={0,0,0,255}}}}", 2 },
        .{ "s={type='Develop',value={settings={Saturation=1,Saturation=2}}}", 2 },
        .{ start ++ cube[0 .. cube.len - 3] ++ "\">" ++ end, 3 },
        .{ start ++ "c:LookTable=\"00000000000000000000000000000000\" c:Table_00000000000000000000000000000000=\"#####\">" ++ end, 3 },
    };
    for (cases) |case| {
        var handle: ?*Preset = null;
        try std.testing.expectEqual(case[1], sg_preset_read(case[0].ptr, case[0].len, &handle));
        try std.testing.expect(handle == null);
    }
}

test "missing profiles retain the requested treatment and other preset edits" {
    const mono = "<c:Look><r:Description c:Name=\"Adobe Monochrome\"/></c:Look>";
    const cases = [_]struct { Str, Str, bool }{
        .{ start ++ "c:Saturation=\"-50\">" ++ mono ++ end, "Adobe Monochrome", true },
        .{ start ++ "c:Saturation=\"-50\" c:ConvertToGrayscale=\"False\">" ++ mono ++ end, "Adobe Monochrome", false },
        .{ start ++ "c:Saturation=\"-50\" c:CameraProfile=\"Unavailable\" c:ConvertToGrayscale=\"True\">" ++ end, "Unavailable", true },
        .{ start ++ "c:Saturation=\"-50\" c:CameraProfile=\"Adobe Color\">" ++ end, "Adobe Color", false },
        .{ start ++ "c:Saturation=\"-50\"><c:Look><r:Description c:Name=\"B&amp;W example\"/></c:Look>" ++ end, "B&W example", true },
    };
    for (cases) |case| {
        const preset = try fixture(case[0]);
        defer sg_preset_release(preset);
        try std.testing.expectEqualStrings(case[1], std.mem.span(sg_preset_unavailable_profile(preset).?));
        var rgb = [_]f32{ 0.6, 0.1, 0.3 };
        try std.testing.expectEqual(0, d.sg_develop(&rgb, 3, 1, 1, 1, sg_preset_settings(preset).develop));
        try std.testing.expectEqual(case[2], rgb[0] == rgb[1] and rgb[1] == rgb[2]);
        try std.testing.expect(rgb[0] < 0.6 and rgb[1] > 0.1);
    }
}

test "inset channel knots hold the ends without bending the straight segment" {
    const preset = try fixture("s={type='Develop',value={settings={ToneCurvePV2012Blue={51,0,204,255}}}}");
    defer sg_preset_release(preset);
    const transfer = @import("dcp_map.zig");
    var rgb = [_]f32{ 0, 0, 0, 0, 0, @floatCast(transfer.decode(0.35)), 0, 0, 1 };
    try std.testing.expectEqual(0, d.sg_develop(&rgb, rgb.len, 3, 1, 3, sg_preset_settings(preset).develop));
    try std.testing.expectEqual(@as(f32, 0), rgb[2]);
    try std.testing.expectApproxEqAbs(@as(f32, @floatCast(transfer.decode(0.25))), rgb[5], 1e-5);
    try std.testing.expectEqual(@as(f32, 1), rgb[8]);
}
