//! Preset import. The short-lived syntax tree and input can be dropped
//! before the caller renders or copies the recipe into the catalogue.
const std = @import("std");
const d = @import("develop.zig");
const Raw = @import("raw_develop.zig").Settings;
const file = @import("preset_file.zig");
const profiles = @import("profile_choice.zig");
const creative = @import("creative_profile.zig");
const Point = @import("curve.zig").Point;
const Node = file.Node;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const invalid = error.InvalidPreset;
pub const process = "15.4";

fn is(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

// Auto and As Shot include readings from the source photo. Only a
// manual preset can carry those numbers across to another photo.
const WhiteMode = enum(c_int) { manual, as_shot, auto, unsupported };

fn whiteMode(mode: Str) WhiteMode {
    if (mode.len == 0 or is(mode, "Custom")) return .manual;
    if (is(mode, "As Shot")) return .as_shot;
    if (is(mode, "Auto")) return .auto;
    return .unsupported;
}

pub export fn sg_preset_white_mode(mode: [*:0]const u8) WhiteMode {
    return whiteMode(std.mem.span(mode));
}

fn scalar(node: *const Node, low: f64, high: f64) !f64 {
    if (node.first != null or node.table) return invalid;
    const v = try file.number(node.text);
    if (v < low or v > high) return invalid;
    return v;
}

fn boolean(node: *const Node) !bool {
    if (node.first != null or node.table) return invalid;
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

fn curve(a: Allocator, node: *const Node) !d.Curve {
    var points: [256]Point = undefined;
    var count: usize = 0;
    const seq = node.child("rdf:Seq");
    if (node.text.len != 0 or node.attributes or (seq == null and !node.table)) return invalid;
    if (seq) |list| if (list.attributes or list != node.first or list.next != null or list.text.len != 0) return invalid;
    var item = (seq orelse node).first;
    while (item) |entry| {
        if (entry.attributes or entry.first != null or count == points.len) return invalid;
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
    // The spline holds the first and last outputs outside the knots.
    // Adding endpoints would change the slope between the source points.
    if (count == 2 and points[0].x == 0 and points[0].y == 0 and points[1].x == 1 and points[1].y == 1) return .{};
    return .{ .points = (try a.dupe(Point, points[0..count])).ptr, .count = count };
}

fn slider(s: *d.Settings, node: *const Node) !bool {
    const found = try visitSliders(s, Read{ .key = canonical(node.key), .node = node });
    if (found and std.mem.startsWith(u8, node.key, "Glow")) s.glow.count = 1;
    return found;
}

const Read = struct {
    key: Str,
    node: *const Node,

    fn field(self: Read, key: Str, value: anytype, low: f64, high: f64) !bool {
        if (!is(key, self.key)) return false;
        const n = try scalar(self.node, low, high);
        switch (@typeInfo(@TypeOf(value.*))) {
            .float => value.* = @floatCast(n),
            else => {
                if (n != @trunc(n)) return invalid;
                const choice: u32 = @intFromFloat(n);
                value.* = if (@TypeOf(value.*) == u32) choice else @fromBackingInt(choice);
            },
        }
        return true;
    }
};

// A reader stops at its key. The writer visits the same controls in order.
pub fn visitSliders(s: *d.Settings, visitor: anytype) !bool {
    const Field = struct { Str, *f32, f64, f64 };
    const cal = &s.calibration;
    const g = &s.glow.entries[0];
    const fields = [_]Field{
        .{ "Contrast2012", &s.contrast, -100, 100 },                      .{ "Whites2012", &s.whites, -100, 100 },                                  .{ "Blacks2012", &s.blacks, -100, 100 },
        .{ "Highlights2012", &s.highlights, -100, 100 },                  .{ "Shadows2012", &s.shadows, -100, 100 },                                .{ "ParametricShadows", &s.regions[0], -100, 100 },
        .{ "ParametricDarks", &s.regions[1], -100, 100 },                 .{ "ParametricLights", &s.regions[2], -100, 100 },                        .{ "ParametricHighlights", &s.regions[3], -100, 100 },
        .{ "ParametricShadowSplit", &s.splits[0], 1, 99 },                .{ "ParametricMidtoneSplit", &s.splits[1], 1, 99 },                       .{ "ParametricHighlightSplit", &s.splits[2], 1, 99 },
        .{ "Vibrance", &s.vibrance, -100, 100 },                          .{ "Saturation", &s.saturation, -100, 100 },                              .{ "ColorGradeBlending", &s.blending, 0, 100 },
        .{ "ColorGradeBalance", &s.balance, -100, 100 },                  .{ "Texture", &s.texture, -100, 100 },                                    .{ "Clarity2012", &s.clarity, -100, 100 },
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
        .{ "Glow", &g.amount, 0, 100 },                                   .{ "GlowRange", &g.range, 0, 100 },                                       .{ "GlowSpread", &g.spread, 0, 100 },
        .{ "GlowWarmth", &g.warmth, -100, 100 },                          .{ "GlowDirection", &g.direction, -180, 180 },                            .{ "GlowDirectionalSoftness", &g.softness, 0, 100 },
    };
    for (fields) |f| if (try visitor.field(f[0], f[1], f[2], f[3])) return true;
    inline for (.{ "Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta" }, 0..) |band, i| {
        if (try visitor.field("HueAdjustment" ++ band, &s.mixer[i].hue, -100, 100) or
            try visitor.field("SaturationAdjustment" ++ band, &s.mixer[i].saturation, -100, 100) or
            try visitor.field("LuminanceAdjustment" ++ band, &s.mixer[i].luminance, -100, 100) or
            try visitor.field("GrayMixer" ++ band, &s.grey_mix[i], -100, 100)) return true;
    }
    inline for (.{ "Shadow", "Midtone", "Highlight", "Global" }, 0..) |zone, i| {
        if (try visitor.field("ColorGrade" ++ zone ++ "Hue", &s.grading[i].hue, 0, 360) or
            try visitor.field("ColorGrade" ++ zone ++ "Sat", &s.grading[i].saturation, 0, 100) or
            try visitor.field("ColorGrade" ++ zone ++ "Lum", &s.grading[i].luminance, -100, 100)) return true;
    }
    inline for (.{ "Left", "Top", "Right", "Bottom" }, 0..) |edge, i| {
        if (try visitor.field("Crop" ++ edge, &s.crop[i], 0, 1)) return true;
    }
    return try visitor.field("GlowStyle", &g.style, 0, 4) or
        try visitor.field("PostCropVignetteStyle", &s.vignette_style, 1, 3) or
        try visitor.field("CropAngle", &s.straighten, -45, 45);
}

pub const channels = [_]Str{ "ToneCurvePV2012", "ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue" };
fn channel(key: Str) ?usize {
    for (channels, 0..) |name, i| if (is(key, name)) return i;
    return null;
}

const Alias = struct { old: Str, current: Str };
pub const aliases = [_]Alias{
    .{ .old = "SplitToningShadowHue", .current = "ColorGradeShadowHue" },
    .{ .old = "SplitToningShadowSaturation", .current = "ColorGradeShadowSat" },
    .{ .old = "SplitToningHighlightHue", .current = "ColorGradeHighlightHue" },
    .{ .old = "SplitToningHighlightSaturation", .current = "ColorGradeHighlightSat" },
    .{ .old = "SplitToningBalance", .current = "ColorGradeBalance" },
};

fn canonical(key: Str) Str {
    for (aliases) |alias| if (is(key, alias.old)) return alias.current;
    return key;
}

fn oneOf(key: Str, keys: []const Str) bool {
    for (keys) |k| if (is(key, k)) return true;
    return false;
}

fn metadata(key: Str) bool {
    return oneOf(key, &.{ "Name", "ShortName", "SortName", "Description", "Group", "Copyright", "UUID", "Version", "PresetType", "HasSettings", "Cluster", "ContactInfo" }) or
        std.mem.startsWith(u8, key, "AsShot") or std.mem.startsWith(u8, key, "Supports") or std.mem.startsWith(u8, key, "ShowIn") or std.mem.startsWith(u8, key, "rdf:");
}

// A catalogue stores the complete current state, including inactive groups,
// cached legacy controls and metadata. Only report actual omissions.
fn inactive(node: *const Node) bool {
    const k = node.key;
    if (oneOf(k, &.{
        "ProcessVersion",       "CompatibleVersion",          "ToneCurveName2012",
        "Brightness",           "Contrast",                   "Exposure",
        "Shadows",              "CustomTemperature",          "CustomTint",
        "OverrideLookVignette", "EnableDistractionRemoval",   "DepthMapInfo",
        "HDRMaxValue",          "MissingCameraProfileDigest", "orientation",
    })) return true;
    if (std.mem.startsWith(u8, k, "LensProfile") and !is(k, "LensProfileEnable")) return true;
    if (std.mem.startsWith(u8, k, "Defringe") and !std.mem.endsWith(u8, k, "Amount")) return true;
    if (is(k, "CurveRefineSaturation")) return is(node.text, "100");
    if (is(k, "LensBlur")) return is(node.value("Active"), "false");
    return node.first == null and (is(node.text, "0") or std.ascii.eqlIgnoreCase(node.text, "false") or node.text.len == 0);
}

// Classic can retain all six candidate matrices even on untouched photos.
// Only the selected mode is an edit. Never infer it from guides or a digest.
fn upright(root: *const Node, seen: std.StringHashMapUnmanaged(bool)) !?@import("perspective.zig").Matrix {
    const mode = root.child("PerspectiveUpright") orelse root.child("UprightMode") orelse return null;
    if (seen.get(mode.key).? or (root.child("PerspectiveUpright") != null and root.child("UprightMode") != null)) return invalid;
    const value = try scalar(mode, 0, 5);
    if (@floor(value) != value) return invalid;
    if (value == 0) return @import("perspective.zig").identity;
    var key = "UprightTransform_0".*;
    key[key.len - 1] += @intFromFloat(value);
    const matrix = root.child(&key) orelse return invalid;
    if (seen.get(&key).? or matrix.table or matrix.first != null) return invalid;
    var entries = std.mem.splitScalar(u8, matrix.text, ',');
    var result: [9]f64 = undefined;
    for (&result) |*v| v.* = try file.number(std.mem.trim(u8, entries.next() orelse return invalid, " \t\r\n"));
    if (entries.next() != null or !@import("perspective.zig").valid(result)) return invalid;
    return result;
}

const Control = extern struct {
    key: [*:0]const u8,
    value: f64,
    adapted: bool,
};

const Info = extern struct {
    title: ?[*:0]const u8 = null,
    group: ?[*:0]const u8 = null,
    mode: WhiteMode = .manual,
    treatment: bool = false,
    crop: bool = false,
};

const profile_keys = [_]Str{ "CameraProfile", "CameraProfileDigest", "ProfileName", "Look", "RGBTable", "LookTable" };

fn optionalScalar(parent: *const Node, key: Str, low: f64, high: f64) ?f64 {
    return scalar(parent.child(key) orelse return null, low, high) catch null;
}

// Nested profile hints must have one unambiguous source.
fn body(n: *const Node) !*const Node {
    const description = n.child("rdf:Description") orelse return n;
    if (n.resource or n.first != description or description.next != null) return invalid;
    return description;
}

fn label(parent: *const Node, key: Str) Str {
    const n = parent.child(key) orelse return "";
    if (n.child("rdf:Alt")) |alt| return alt.value("rdf:li");
    if (n.table) return n.value("en-US");
    return n.text;
}

const Preset = struct {
    arena: std.heap.ArenaAllocator,
    source: file.Source,
    info: Info = .{},
    controls: std.ArrayList(Control) = .empty,
    requested: std.ArrayList([*:0]const u8) = .empty,
    raw: Raw = .{},
    edits: d.Settings = .{},
    unavailable: ?[*:0]const u8 = null,
    adapted: bool = false,
    keys: [2]std.ArrayList([*:0]const u8) = .{ .empty, .empty },

    fn record(self: *Preset, key: Str, applied: bool) !void {
        const a = self.arena.allocator();
        try self.keys[@intFromBool(applied)].append(a, try a.dupeSentinel(u8, key, 0));
    }

    fn monochromeTable(root: *const Node, params: *const Node, node: *const Node, scratch: Allocator) !bool {
        const id = node.text;
        if (id.len != 32 or std.mem.indexOfNone(u8, id, "0123456789abcdefABCDEF") != null) return error.InvalidTable;
        const key = try std.mem.concat(scratch, u8, &.{ "Table_", id });
        const encoded = params.child(key) orelse root.child(key) orelse return false;
        return creative.monochrome(scratch, encoded.text, id, is(node.key, "RGBTable"));
    }

    fn set(self: *Preset, key: Str, number: f64, adapted: bool) !void {
        const value = if (is(key, "Contrast2012"))
            1 + number / 200
        else if (is(key, "Saturation"))
            1 + number / 100
        else if (is(key, "Vibrance"))
            number / 100
        else if (is(key, "Temperature"))
            number - 6500
        else
            number;
        const a = self.arena.allocator();
        if (adapted or is(key, "ConvertToGrayscale")) {
            for (self.controls.items) |*entry| if (is(key, std.mem.span(entry.key))) {
                entry.value = value;
                entry.adapted = adapted;
                return;
            };
        }
        try self.controls.append(a, .{ .key = try a.dupeSentinel(u8, canonical(key), 0), .value = value, .adapted = adapted });
        try self.record(key, true);
    }

    fn fields(self: *Preset, root: *const Node, scratch: Allocator) !void {
        const catalogue = self.source == .catalogue;
        const strict = self.source == .strict;
        const standalone = is(root.value("PresetType"), "Look") or root.child("RGBTable") != null or root.child("LookTable") != null;
        var seen: std.StringHashMapUnmanaged(bool) = .empty;
        var item = root.first;
        var valid_profile = true;
        while (item) |node| : (item = node.next) {
            if (node.key.len == 0 or seen.count() >= 1024) return invalid;
            if (metadata(node.key)) continue;
            const field = try seen.getOrPut(scratch, node.key);
            field.value_ptr.* = field.found_existing;
            if (field.found_existing) {
                if (strict or catalogue) return invalid;
                valid_profile = false;
            }
        }

        const a = self.arena.allocator();
        const title = if (root.table) root.title else label(root, "Name");
        if (title.len != 0) self.info.title = try a.dupeSentinel(u8, title, 0);
        if (!root.table and label(root, "Group").len != 0) self.info.group = try a.dupeSentinel(u8, label(root, "Group"), 0);
        self.info.mode = if (seen.get("WhiteBalance") orelse false) .unsupported else whiteMode(root.value("WhiteBalance"));
        const manual = self.info.mode == .manual;
        const temp = if (manual and !(seen.get("Temperature") orelse false)) optionalScalar(root, "Temperature", 2000, 50000) else null;
        const tint = if (manual and !(seen.get("Tint") orelse false)) optionalScalar(root, "Tint", -150, 150) else null;
        const paired = temp != null and tint != null;
        if (paired) {
            self.raw.temperature = temp.?;
            self.raw.tint = tint.?;
            self.raw.custom_white = true;
        }

        const transform = upright(root, seen) catch |err| blk: {
            if (strict) return err;
            try self.record("PerspectiveUpright", false);
            break :blk null;
        };
        if (transform) |matrix| {
            self.edits.upright = matrix;
            if (!catalogue or !std.mem.eql(f64, &matrix, &@import("perspective.zig").identity))
                try self.record("PerspectiveUpright", true);
        }

        var crop_fields: usize = 0;
        var bad_crop = false;
        item = root.first;
        while (item) |node| : (item = node.next) {
            const key = node.key;
            if (metadata(key)) continue;
            if (oneOf(key, &profile_keys)) continue;
            if (is(key, "PerspectiveUpright") or std.mem.startsWith(u8, key, "Upright")) continue;
            if (seen.get(key).?) {
                if (root.child(key) == node) try self.record(key, false);
                continue;
            }
            if (is(key, "CameraModelRestriction") and node.text.len == 0) continue;
            if (oneOf(key, &.{ "AutoGrayscaleMix", "RequiresRGBTables" }) and !(boolean(node) catch true)) continue;
            if (strict and (standalone or oneOf(key, &.{ "ProcessVersion", "CompatibleVersion", "Stubbed" }))) continue;
            if (is(key, "WhiteBalance")) {
                if (self.info.mode == .as_shot) try self.record(key, true) else if (!paired) try self.record(key, false);
                continue;
            }
            if (is(key, "Temperature") or is(key, "Tint")) {
                if (self.info.mode == .as_shot) continue;
                const value = if (is(key, "Temperature")) temp else tint;
                if (value != null and (!catalogue or paired)) try self.set(key, value.?, false) else try self.record(key, false);
                continue;
            }
            if (is(key, "ConvertToGrayscale")) {
                const mono = boolean(node) catch {
                    if (strict) return invalid;
                    valid_profile = false;
                    try self.record(key, false);
                    continue;
                };
                self.edits.black_and_white = mono;
                try self.set(key, @floatFromInt(@intFromBool(mono)), false);
                continue;
            }
            if (!root.table and (is(key, "tiff:Orientation") or is(key, "EnableMaskGroupBasedCorrections"))) continue;
            if (!root.table and is(key, "MaskGroupBasedCorrections")) {
                // A bare description is not a list of named corrections.
                if (!strict and node.child("rdf:Seq") == null) {
                    if (node.first != null) try self.record(key, false);
                    continue;
                }
                const corrections = try @import("mask_xmp.zig").read(a, root, node);
                self.edits.masks = corrections;
                if (strict) {
                    for (corrections.masks) |mask| try self.record(mask.name, mask.unsupported == null);
                    if (corrections.masks.len == 0) try self.record(key, true);
                } else {
                    var applied = false;
                    var locked = false;
                    for (corrections.masks) |mask| {
                        if (mask.unsupported == null) applied = true else locked = true;
                    }
                    if (applied) try self.record(key, true);
                    if (locked) try self.record(key, false);
                }
                continue;
            }
            if (channel(key)) |i| {
                self.edits.curves[i] = curve(a, node) catch |err| {
                    if (strict or err == error.OutOfMemory) return err;
                    valid_profile = false;
                    try self.record(key, false);
                    continue;
                };
                try self.record(key, true);
                continue;
            }
            if (is(key, "HasCrop") and catalogue) continue;
            // The first style is the one that flowstate draws.
            if (is(key, "PostCropVignetteStyle") and !strict and is(node.text, "1")) continue;
            const crop = oneOf(key, &.{ "CropLeft", "CropRight", "CropTop", "CropBottom", "CropAngle" });
            if ((crop or is(key, "PostCropVignetteStyle")) and !strict) {
                if (!catalogue or !crop) {
                    try self.record(key, false);
                    continue;
                }
                if (!is(key, "CropAngle")) crop_fields += 1;
                _ = slider(&self.edits, node) catch {
                    bad_crop = true;
                    continue;
                };
                continue;
            }
            const value = self.map(node) catch |err| {
                if (strict) return err;
                valid_profile = false;
                try self.record(key, false);
                continue;
            };
            if (value) |v| {
                // A valid modern grading field takes precedence in either order.
                const current = canonical(key);
                if (!is(key, current) and !(seen.get(current) orelse false)) {
                    if (root.child(current)) |other| {
                        var sample = d.Settings{};
                        if (slider(&sample, other) catch false) {
                            if (v != try file.number(other.text)) {
                                try self.record(key, false);
                                continue;
                            }
                        }
                    }
                }
                try self.set(key, v, false);
            } else if ((!node.table or node.first != null) and (!catalogue or !inactive(node))) {
                try self.record(key, false);
            }
        }
        // Every setting of an untouched photo names a style. Zero is no glow.
        if (self.edits.glow.entries[0].amount == 0) self.edits.glow = .{};
        if (catalogue) {
            // Classic leaves out edges at the full frame defaults in Settings.
            const marked = is(root.value("HasCrop"), "true");
            const left, const top, const right, const bottom = self.edits.crop;
            if (!bad_crop and (crop_fields == 4 or (marked and crop_fields > 0)) and left < right and top < bottom) {
                self.info.crop = true;
            } else if (bad_crop or crop_fields != 0 or self.edits.straighten != 0 or marked) {
                try self.record("Crop", false);
            }
        }
        const low, const mid, const high = self.edits.splits;
        if (low >= mid or mid >= high) {
            if (strict) return invalid;
            valid_profile = false;
        }
        for (profile_keys) |key| {
            if (root.child(key) != null or (is(key, "Look") and is(root.value("PresetType"), "Look")))
                try self.requested.append(a, try a.dupeSentinel(u8, key, 0));
        }
        if (self.requested.items.len != 0) {
            if (valid_profile or catalogue) self.profile(root, standalone, scratch) catch |err| {
                if (strict or err == error.OutOfMemory) return err;
            };
            if (strict or !self.info.treatment) for (self.requested.items) |key| {
                try self.record(std.mem.span(key), strict);
            };
        }
    }

    fn map(self: *Preset, node: *const Node) !?f64 {
        if (is(node.key, "Exposure2012")) {
            self.raw.exposure_ev = try scalar(node, -5, 5);
            return self.raw.exposure_ev;
        }
        // Classic fixes the centre. Our perspective controls anchor an
        // edge, so the same values move the corners in opposite directions.
        if (oneOf(node.key, &.{ "PerspectiveVertical", "PerspectiveHorizontal", "PerspectiveAspect" }) and
            try scalar(node, -100, 100) != 0) return null;
        // The standalone reader has no destination dimensions to resolve
        // offsets or to check for white corners.
        if (self.source == .strict and oneOf(node.key, &.{ "PerspectiveRotate", "PerspectiveX", "PerspectiveY" }) and
            try file.number(node.text) != 0) return null;
        if (!try slider(&self.edits, node)) return null;
        return try file.number(node.text);
    }

    // Strength estimated from paired exports of public photos. Fold it into
    // the ordinary sliders once, so a later edit can replace it completely.
    fn adapt(self: *Preset, name: Str, amount: f32) void {
        if (amount == 0) return;
        const edits = &self.edits;
        if (edits.black_and_white and std.ascii.eqlIgnoreCase(name, "B&W 03")) {
            edits.contrast = @min(100, edits.contrast + 40 * amount);
            edits.grey_mix[4] = @max(-100, edits.grey_mix[4] - 50 * amount);
            edits.grey_mix[5] = @max(-100, edits.grey_mix[5] - 15 * amount);
        } else if (!edits.black_and_white and std.ascii.eqlIgnoreCase(name, "Modern 01")) {
            edits.saturation = @min(100, edits.saturation + 16 * amount);
        } else return;
        self.adapted = true;
    }

    fn profile(self: *Preset, root: *const Node, standalone: bool, scratch: Allocator) !void {
        const nested = root.child("Look");
        if (nested != null and standalone) return invalid;
        const wrapper = if (nested) |n| try body(n) else root;
        if (wrapper.child("Parameters")) |first| {
            var sibling = first.next;
            while (sibling) |item| : (sibling = item.next) if (is(item.key, "Parameters")) return invalid;
        }
        const params = if (wrapper.child("Parameters")) |p| try body(p) else wrapper;
        const has_profile = standalone or nested != null;
        var request = profiles.Request{
            .profile = label(root, "ProfileName"),
            .name = if (has_profile) label(wrapper, "Name") else "",
            .group = if (has_profile) label(wrapper, "Group") else "",
            .camera = root.value("CameraProfile"),
        };
        if (request.camera.len == 0) request.camera = params.value("CameraProfile");
        for ([_]*const Node{ root, wrapper, params }) |n| {
            if (n.child("ConvertToGrayscale")) |mode| request.grayscale = try boolean(mode) or request.grayscale;
        }
        for ([_]Str{ "RGBTable", "LookTable" }) |key| {
            const table = params.child(key) orelse continue;
            const mono = monochromeTable(root, params, table, scratch) catch |err| switch (err) {
                error.UnsupportedTable => false,
                else => return err,
            };
            request.table_monochrome = request.table_monochrome or mono;
        }
        const mapped = profiles.map(request);
        if (!mapped.replaced and mapped.selection == .colour and root.child("CameraProfile") == null and root.child("ProfileName") == null and self.source != .strict) return;
        self.info.treatment = true;
        self.edits.black_and_white = mapped.selection == .monochrome;
        if (mapped.replaced) self.unavailable = try self.arena.allocator().dupeSentinel(u8, request.original(), 0);
        if (self.source != .strict) {
            const mono: f64 = if (self.edits.black_and_white) 1 else 0;
            try self.set("ConvertToGrayscale", mono, false);
        }
        const name = if (request.name.len != 0) request.name else request.profile;
        if (name.len != 0) {
            const strength = if (has_profile) wrapper.child("Amount") else null;
            const amount = if (strength) |n| scalar(n, 0, 2) catch 0 else 1;
            self.adapt(name, @floatCast(amount));
        }
        if (self.adapted) {
            if (self.edits.black_and_white) {
                try self.set("Contrast2012", self.edits.contrast, true);
                try self.set("GrayMixerAqua", self.edits.grey_mix[4], true);
                try self.set("GrayMixerBlue", self.edits.grey_mix[5], true);
            } else try self.set("Saturation", self.edits.saturation, true);
        }
    }

    fn parse(self: *Preset, input: Str) !void {
        var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer temp.deinit();
        const scratch = temp.allocator();
        const root = try file.read(scratch, input, self.source);
        if (self.source == .catalogue and !is(root.value("ProcessVersion"), process)) return error.UnknownProcess;
        try self.fields(root, scratch);
        if (!self.info.crop and self.keys[0].items.len + self.keys[1].items.len == 0) return invalid;
        const l, const t, const r, const bottom = self.edits.crop;
        if (self.source == .strict and (l >= r or t >= bottom)) return invalid;
        self.raw.develop = &self.edits;
    }
};

// Classic measures offsets against 45% of the diagonal on the short
// side. Positive Y moves up. The offset follows rotation and scaling.
// Only translate axes here. A partial preset may rely on Scale already
// present on the recipient, or fail with an offset that is already there.
pub export fn sg_preset_axes(width: f64, height: f64, orientation: i64, degrees: *f64, scale: *f64, x: *f64, y: *f64) bool {
    degrees.* = @round(degrees.* * 10) / 10;
    scale.* = @round(scale.*);
    if (degrees.* == 0 and x.* == 0 and y.* == 0) return true;
    if (!(width > 0 and height > 0)) return false;
    const factor = 0.45 * @sqrt(width * width + height * height) / @min(width, height);
    x.* *= factor;
    y.* *= -factor;
    const axes = @import("render.zig").Axes.fromTag(orientation) orelse return false;
    if (axes.swap) std.mem.swap(f64, x, y);
    if (axes.reverse_x) x.* = -x.*;
    if (axes.reverse_y) y.* = -y.*;
    if (axes.mirrored()) degrees.* = -degrees.*;
    return @abs(x.*) <= 100 and @abs(y.*) <= 100;
}

pub export fn sg_preset_inset(preset: *const Preset, width: f64, height: f64, orientation: i64, frame: *@import("crop_frame.zig").Frame) bool {
    if (@import("render.zig").Axes.fromTag(orientation) == null or !(width > 0 and height > 0)) return false;
    const s = &preset.edits;
    var angle: f64 = s.rotation;
    var scale: f64 = s.scale;
    var x: f64 = s.offset_x;
    var y: f64 = s.offset_y;
    // Keep the sliders editable whenever the whole frame fits.
    if (sg_preset_axes(width, height, orientation, &angle, &scale, &x, &y) and
        @import("geometry.zig").sg_manual_fits(width, height, &.{
            .rotation = @floatCast(angle),
            .scale = @floatCast(scale),
            .offset_x = @floatCast(x),
            .offset_y = @floatCast(y),
        })) return false;
    frame.* = @import("crop_frame.zig").transformed(frame.*, width, height, angle, scale, x, y) orelse return false;
    return true;
}

pub export fn sg_preset_read(bytes: ?[*]const u8, len: usize, out: ?*?*Preset) c_int {
    return sg_preset_translate(.strict, bytes, len, out);
}

pub export fn sg_preset_translate(source: file.Source, bytes: ?[*]const u8, len: usize, out: ?*?*Preset) c_int {
    const slot = out orelse return 1;
    slot.* = null;
    const data = bytes orelse return 1;
    if (len > 8 << 20 or len > std.math.maxInt(usize) - @intFromPtr(data)) return 2;
    const page = std.heap.page_allocator;
    const preset = page.create(Preset) catch return 4;
    preset.* = .{ .source = source, .arena = std.heap.ArenaAllocator.init(page) };
    preset.parse(data[0..len]) catch |err| {
        sg_preset_release(preset);
        return switch (err) {
            error.OutOfMemory => 4,
            error.InvalidTable => 3,
            error.UnknownProcess => 5,
            else => 2,
        };
    };
    slot.* = preset;
    return 0;
}

pub export fn sg_preset_info(preset: *const Preset) Info {
    return preset.info;
}

pub export fn sg_preset_control(preset: *const Preset, index: usize) ?*const Control {
    if (index >= preset.controls.items.len) return null;
    return &preset.controls.items[index];
}

pub export fn sg_preset_requested(preset: *const Preset, index: usize) ?[*:0]const u8 {
    if (index >= preset.requested.items.len) return null;
    return preset.requested.items[index];
}

pub export fn sg_preset_settings(preset: *const Preset) *const Raw {
    return &preset.raw;
}

pub export fn sg_preset_adapted(preset: *const Preset) ?*const d.Settings {
    return if (preset.adapted) &preset.edits else null;
}

pub export fn sg_preset_profile(preset: *const Preset) profiles.Selection {
    return if (preset.edits.black_and_white) .monochrome else .colour;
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
    if (p.edits.masks) |set| set.deinit();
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

test "only the selected Upright solution moves pixels and malformed matrices cannot blank the photo" {
    const cached = "c:Exposure2012=\"1\" c:UprightTransform_5=\"1,0.1,-0.05,0,1,0,0,0,1\" ";
    const cases = [_]Str{ start ++ cached ++ ">" ++ end, start ++ cached ++ "c:PerspectiveUpright=\"0\">" ++ end, start ++ cached ++ "c:PerspectiveUpright=\"5\">" ++ end };
    for (cases, 0..) |bytes, i| {
        const p = try fixture(bytes);
        defer sg_preset_release(p);
        const plan = try @import("geometry.zig").Plan.init(1000, 1000, p.edits);
        const top = plan.sourcePoint(500, 100, true).?;
        const bottom = plan.sourcePoint(500, 900, true).?;
        try std.testing.expectApproxEqAbs(@as(f64, if (i == 2) 80.0 / 1.1 else 0), top[0] - bottom[0], 0.0001);
    }
    const broken = start ++ "c:PerspectiveUpright=\"5\" c:UprightTransform_5=\"1,0,0,0,0,0,0,0,1\">" ++ end;
    var handle: ?*Preset = null;
    try std.testing.expectEqual(2, sg_preset_read(broken.ptr, broken.len, &handle));
    try std.testing.expectEqual(0, sg_preset_translate(.xmp, broken.ptr, broken.len, &handle));
    defer sg_preset_release(handle);
    try std.testing.expectEqualStrings("PerspectiveUpright", std.mem.span(sg_preset_key(handle.?, false, 0).?));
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
        try std.testing.expectEqual(15, handle.keys[1].items.len);
        try std.testing.expectEqual(1, handle.keys[0].items.len);
        try std.testing.expectEqualStrings("Unavailable", std.mem.span(sg_preset_unavailable_profile(handle).?));
        var pixels = input;
        try std.testing.expectEqual(0, d.sg_develop(&pixels, 6, 2, 1, 2, settings.develop));
        try std.testing.expectEqualSlices(f32, &reference, &pixels);
    }
}

test "profile amount, tables and nested curves never overwrite the picture edits" {
    for ([_]Str{
        start ++ "c:PresetType=\"Look\" c:Amount=\"0\" " ++ cube ++ ">" ++ point_curve ++ end,
        start ++ "c:PresetType=\"Look\" c:Amount=\"1\" " ++ cube ++ ">" ++ point_curve ++ end,
        start ++ "><c:Look><r:Description c:Amount=\"0.5\"><c:Parameters><r:Description " ++ cube ++ "/></c:Parameters></r:Description></c:Look>" ++ end,
        start ++ rotation ++ ">" ++ point_curve ++ end,
    }) |bytes| {
        const handle = try fixture(bytes);
        defer sg_preset_release(handle);
        var pixels = [_]f32{ 1, 0, 0, -0.1, 0.5, 1.2 };
        const before = pixels;
        try std.testing.expectEqual(0, d.sg_develop(&pixels, 6, 2, 1, 4, sg_preset_settings(handle).develop));
        try std.testing.expectEqualSlices(f32, &before, &pixels);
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
        .{ start ++ "c:Saturation=\"-50\" c:ConvertToGrayscale=\"False\">" ++ mono ++ end, "Adobe Monochrome", true },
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

test "Auto Sync deletion keeps an unrelated gradient from another preset without sync IDs" {
    const prefix = start ++ "c:Exposure2012=\"1\"><c:MaskGroupBasedCorrections><r:Seq>" ++
        "<r:li c:What=\"Correction\" c:LocalExposure2012=\"0.5\" c:CorrectionName=\"";
    const suffix = "</r:Seq></c:CorrectionMasks></r:li></r:Seq></c:MaskGroupBasedCorrections>" ++ end;
    const xml = prefix ++ "Sky\"><c:CorrectionMasks><r:Seq>" ++
        "<r:li c:What=\"Mask/Gradient\" c:FullX=\"0\" c:FullY=\"0\" c:ZeroX=\"0\" c:ZeroY=\"1\"/>" ++ suffix;
    const sky = try fixture(xml);
    defer sg_preset_release(sky);
    const again = try fixture(xml);
    defer sg_preset_release(again);
    try std.testing.expectEqualStrings(sky.edits.masks.?.masks[0].id, again.edits.masks.?.masks[0].id);
    const side = try fixture(prefix ++ "Side\"><c:CorrectionMasks><r:Seq>" ++
        "<r:li c:What=\"Mask/Gradient\" c:FullX=\"0\" c:FullY=\"0\" c:ZeroX=\"1\" c:ZeroY=\"0\"/>" ++ suffix);
    defer sg_preset_release(side);
    const edit = @import("mask_edit.zig");
    try std.testing.expect(edit.sg_masks_active(sky.edits.masks));
    try std.testing.expect(edit.sg_masks_active(side.edits.masks));
    var result: ?*@import("masks.zig").Set = null;
    try std.testing.expectEqual(0, edit.sg_masks_sync(side.edits.masks, sky.edits.masks, null, &result));
    defer @import("mask_record.zig").sg_masks_release(result);
    try std.testing.expectEqual(1, edit.sg_masks_count(result));
    try std.testing.expectEqualStrings("Side", result.?.masks[0].name);
}

test "preset keeps a mixed mask intact without applying its supported half" {
    const ramp = "<r:li c:What=\"Mask/Gradient\" c:FullX=\"0\" c:FullY=\"0\" c:ZeroX=\"1\" c:ZeroY=\"0\"/>";
    const input = start ++ "c:Exposure2012=\"1\"><c:MaskGroupBasedCorrections><r:Seq>" ++
        "<r:li><r:Description c:What=\"Correction\" c:CorrectionName=\"Sky\" c:LocalExposure2012=\"0.5\"><c:CorrectionMasks><r:Seq>" ++
        ramp ++ "<r:li c:What=\"Mask/Subject\" c:MaskName=\"Person\"/></r:Seq></c:CorrectionMasks></r:Description></r:li>" ++
        "<r:li c:What=\"Correction\" c:CorrectionName=\"Face\" c:CorrectionAmount=\"0.5\" c:LocalExposure2012=\"-0.5\"><c:CorrectionMasks><r:Seq>" ++
        "<r:li c:What=\"Mask/CircularGradient\" c:Left=\"0.25\" c:Right=\"0.75\" c:Top=\"0\" c:Bottom=\"1\" c:Feather=\"0\" c:Flipped=\"true\"/>" ++
        "</r:Seq></c:CorrectionMasks></r:li>" ++
        "<r:li c:What=\"Correction\" c:CorrectionName=\"Blur\" c:LocalSharpness=\"-0.75\" c:LocalExposure2012=\"0.1\"><c:CorrectionMasks><r:Seq>" ++
        ramp ++ "</r:Seq></c:CorrectionMasks></r:li>" ++
        "<r:li c:What=\"Correction\" c:CorrectionName=\"Beyond\" c:LocalExposure2012=\"1.25\"><c:CorrectionMasks><r:Seq>" ++
        ramp ++ "</r:Seq></c:CorrectionMasks></r:li>" ++
        "<r:li c:What=\"Correction\" c:CorrectionName=\"Leaves\" c:LocalExposure2012=\"0.5\"><c:CorrectionMasks><r:Seq>" ++
        "<r:li c:What=\"Mask/RangeMask\"><c:CorrectionRangeMask c:Type=\"1\" c:Version=\"3\"/></r:li>" ++
        "</r:Seq></c:CorrectionMasks></r:li></r:Seq></c:MaskGroupBasedCorrections>" ++ end;
    var bytes = input.*;
    var h: ?*Preset = null;
    try std.testing.expectEqual(0, sg_preset_read(&bytes, bytes.len, &h));
    defer sg_preset_release(h);
    @memset(&bytes, 0);
    const preset = h.?;
    try std.testing.expectEqual(1, preset.raw.exposure_ev);
    try std.testing.expectEqualStrings("Sky", std.mem.span(sg_preset_key(preset, false, 0).?));
    const record = @import("mask_record.zig");
    var len: usize = 0;
    const json = record.sg_masks_json(preset.edits.masks, &len).?;
    var copy: ?*@import("masks.zig").Set = null;
    try std.testing.expectEqual(0, record.sg_masks_read(json, len, &copy));
    defer record.sg_masks_release(copy);
    try std.testing.expectEqualStrings("Blur", std.mem.span(sg_preset_key(preset, false, 1).?));
    try std.testing.expectEqualStrings("LocalSharpness", copy.?.masks[2].unsupported.?.kind);
    try std.testing.expect(copy.?.masks[3].unsupported != null);
    try std.testing.expectEqualStrings("Beyond", std.mem.span(sg_preset_key(preset, false, 2).?));
    try std.testing.expectEqualStrings("LocalExposure2012", copy.?.masks[3].unsupported.?.kind);
    try std.testing.expectEqualStrings("Leaves", std.mem.span(sg_preset_key(preset, false, 3).?));
    const leaves = copy.?.masks[4].unsupported.?;
    try std.testing.expectEqualStrings("Mask/RangeMask", leaves.kind);
    try std.testing.expect(std.mem.indexOf(u8, leaves.data, "CorrectionRangeMask") != null);
    const saved = copy.?.masks[0].unsupported.?;
    try std.testing.expectEqualStrings("Mask/Subject", saved.kind);
    try std.testing.expect(std.mem.indexOf(u8, saved.data, "Person") != null and std.mem.indexOf(u8, saved.data, "FullX") != null);
    var pixels: [20 * 10 * 3]f32 = @splat(0.25);
    var pic = d.Picture{ .width = 20, .height = 10, .pixels = &pixels, .full_long_edge = 20 };
    try d.apply(&pic, .{ .masks = copy }, std.testing.allocator);
    for (0..10) |y| for (0..20) |x| {
        const u = @as(f64, @floatFromInt(x)) - 9.5;
        const v = @as(f64, @floatFromInt(y)) - 4.5;
        try std.testing.expectEqual(@as(f32, if (u * u + v * v < 25) 0.125 else 0.25), pixels[(y * 20 + x) * 3]);
    };
}

test "creative strengths combine with explicit sliders and leave unrelated treatments alone" {
    const colour = try fixture(start ++ "c:Saturation=\"95\"><c:Look><r:Description c:Name=\"Modern 01\" c:Amount=\"0.5\"/></c:Look>" ++ end);
    defer sg_preset_release(colour);
    try std.testing.expectEqual(100, sg_preset_adapted(colour).?.saturation);

    const mono = try fixture(start ++ "c:GrayMixerBlue=\"15\" c:GrayMixerAqua=\"-16\"><c:Look><r:Description c:Name=\"B&amp;W 03\"/></c:Look>" ++ end);
    defer sg_preset_release(mono);
    const sliders = sg_preset_adapted(mono).?;
    try std.testing.expect(sliders.black_and_white and sliders.contrast == 40 and sliders.grey_mix[4] == -66 and sliders.grey_mix[5] == 0);

    for ([_]Str{ "c:Name=\"Modern 01\" c:Amount=\"0\"", "c:Name=\"Modern 08\"", "c:Name=\"Modern 09\"" }) |attrs| {
        const bytes = try std.mem.concat(std.testing.allocator, u8, &.{ start, "c:Saturation=\"-5\"><c:Look><r:Description ", attrs, "/></c:Look>", end });
        defer std.testing.allocator.free(bytes);
        const other = try fixture(bytes);
        defer sg_preset_release(other);
        try std.testing.expect(sg_preset_adapted(other) == null and other.edits.saturation == -5);
    }
}

test "a Glow preset projects a warm motion trail upwards" {
    const preset = try fixture(start ++
        \\c:Glow="70" c:GlowStyle="3" c:GlowRange="40" c:GlowSpread="55" c:GlowWarmth="90" c:GlowDirection="-90" c:GlowDirectionalSoftness="10">
    ++ end);
    defer sg_preset_release(preset);
    const w = 129;
    var picture: [w * w][3]f32 = @splat(@splat(0));
    for (61..68) |y| @memset(picture[y * w + 61 .. y * w + 68], @splat(0.8));
    try std.testing.expectEqual(0, d.sg_develop(@ptrCast(&picture), 3 * w * w, w, w, w, sg_preset_settings(preset).develop));
    const trail = picture[50 * w + 64];
    try std.testing.expect(trail[0] > trail[2] and trail[2] > 0.01);
    try std.testing.expectEqual(@as(f32, 0), picture[78 * w + 64][0]);
}

test "Lightroom keeps the four corners after Rotate, Scale, offsets and a tilted crop" {
    const Plan = @import("geometry.zig").Plan;
    const render = @import("render.zig");
    const Report = struct {
        fn note(_: ?*anyopaque, _: bool, _: [*:0]const u8) callconv(.c) void {}
    };
    for ([_]u16{ 1, 3, 6, 8 }) |orientation| {
        const oriented = try @import("raw_rotation.zig").Rotation.fromTag(orientation);
        const w, const h = oriented.size(6000, 4000);
        for (0..4) |turns| {
            const original = d.Settings{
                .rotation = 4.7,
                .scale = 113,
                .offset_x = -12,
                .offset_y = 6,
                .crop = .{ 0.12, 0.26, 0.73, 0.85 },
                .straighten = -2,
                .turns = @intCast(turns),
                .distortion = 15,
            };
            var len: usize = 0;
            const bytes = @import("lightroom_xmp.zig").sg_lightroom_xmp(&.{ .develop = &original }, "", 6000, 4000, orientation, null, Report.note, &len) orelse return error.NoExport;
            defer std.heap.c_allocator.free(bytes[0..len]);
            var handle: ?*Preset = null;
            try std.testing.expectEqual(0, sg_preset_translate(.catalogue, bytes, len, &handle));
            defer sg_preset_release(handle);
            var back = handle.?.edits;
            back.turns = original.turns;
            const l, const t, const r, const b = back.crop;
            var box: render.Bounds = undefined;
            try std.testing.expectEqual(0, render.sg_render_framing(&.{ .left = l, .top = t, .right = r, .bottom = b }, back.straighten, 6000, 4000, orientation, &box));
            back.crop = .{ box.left, box.top, box.right, box.bottom };
            const before = try Plan.init(w, h, original);
            const after = try Plan.init(w, h, back);
            for ([_]f64{ 0, 1 }) |x| {
                for ([_]f64{ 0, 1 }) |y| {
                    const a = before.place(x * before.size[0], y * before.size[1]).?;
                    const z = after.place(x * after.size[0], y * after.size[1]).?;
                    try std.testing.expect(@reduce(.Add, (z - a) * (z - a)) <= 4);
                }
            }
        }
    }
}

test "Classic default edges require HasCrop and a valid edge" {
    const start_crop = "s={{ProcessVersion=\"15.4\", Exposure2012=1, ";
    const Case = struct { fields: Str, crop: ?[4]f64 };
    for ([_]Case{
        .{ .fields = "HasCrop=true, CropLeft=0.2, CropRight=0.8, CropBottom=0.9", .crop = .{ 0.2, 0, 0.8, 0.9 } },
        .{ .fields = "HasCrop=true, CropTop=0.1", .crop = .{ 0, 0.1, 1, 1 } },
        .{ .fields = "HasCrop=true", .crop = null },
        .{ .fields = "CropLeft=0.2", .crop = null },
        .{ .fields = "HasCrop=true, CropLeft=0.2, CropRight=2", .crop = null },
        .{ .fields = "HasCrop=true, CropLeft=0.8, CropRight=0.2", .crop = null },
    }) |case| {
        var buf: [256]u8 = undefined;
        const input = try std.fmt.bufPrint(&buf, start_crop ++ "{s}}}", .{case.fields});
        var handle: ?*Preset = null;
        try std.testing.expectEqual(0, sg_preset_translate(.catalogue, input.ptr, input.len, &handle));
        defer sg_preset_release(handle);
        try std.testing.expectEqual(case.crop != null, handle.?.info.crop);
        if (case.crop) |expected| try std.testing.expectEqual(expected, handle.?.edits.crop);
    }
}

test "Lightroom manual perspective that would move the wrong edge stays out of presets" {
    const input = start ++ "c:PerspectiveVertical=\"24\" c:PerspectiveHorizontal=\"-10\" c:PerspectiveScale=\"125\" c:PerspectiveRotate=\"0\">" ++ end;
    var handle: ?*Preset = null;
    try std.testing.expectEqual(0, sg_preset_translate(.xmp, input.ptr, input.len, &handle));
    defer sg_preset_release(handle);
    const s = sg_preset_settings(handle.?).develop.?;
    try std.testing.expectEqual(0, s.vertical);
    try std.testing.expectEqual(0, s.horizontal);
    try std.testing.expectEqual(125, s.scale);
    try std.testing.expectEqualStrings("PerspectiveVertical", std.mem.span(sg_preset_key(handle.?, false, 0).?));
    try std.testing.expectEqualStrings("PerspectiveHorizontal", std.mem.span(sg_preset_key(handle.?, false, 1).?));
}
