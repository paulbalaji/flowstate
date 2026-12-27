//! One interpretation for catalogue strings and preset metadata. A preset
//! title is not a profile name. The camera profile is often just the base.
const std = @import("std");
const Str = []const u8;
pub const Selection = enum(c_int) { neutral, colour, monochrome };
pub const Request = struct {
    profile: Str = "",
    name: Str = "",
    group: Str = "",
    camera: Str = "",
    grayscale: bool = false,
    table_monochrome: bool = false,

    pub fn original(self: Request) Str {
        for ([_]Str{ self.name, self.profile, self.camera, self.group }) |s| if (s.len != 0) return s;
        return "";
    }
};

pub const Mapping = extern struct { selection: Selection, replaced: bool };

fn oneOf(s: Str, choices: []const Str) bool {
    for (choices) |t| if (std.ascii.eqlIgnoreCase(s, t)) return true;
    return false;
}

fn classify(s: Str) Selection {
    // Camera Matching chart, Nikon ZR. Blue and Sepia retain a single
    // tint. Pink and Red retain differences between source hues.
    if (oneOf(s, &.{
        "Camera Binary",
        "Camera Blue",
        "Camera Carbon",
        "Camera Charcoal",
        "Camera Graphite",
        "Camera Sepia",
    })) return .monochrome;
    if (oneOf(s, &.{ "adobeMonochrome", "Black and White", "Black & White" })) return .monochrome;
    var words = std.mem.tokenizeAny(u8, s, " -_()/\t");
    var neutral = false;
    while (words.next()) |word| {
        if (oneOf(word, &.{ "mono", "monochrome", "monotone", "B&W", "BW", "grayscale", "greyscale" })) return .monochrome;
        if (oneOf(word, &.{ "neutral", "faithful", "flat", "linear" })) neutral = true;
    }
    return if (neutral or oneOf(s, &.{ "Soft", "Camera NT", "Low Contrast" })) .neutral else .colour;
}

pub fn map(r: Request) Mapping {
    const original = r.original();
    const group = classify(r.group);
    var selection = classify(original);
    if (group == .neutral or oneOf(r.group, &.{ "Artistic", "Modern", "Vintage", "Colour", "Color" })) selection = group;
    if (r.grayscale or r.table_monochrome or group == .monochrome or classify(r.name) == .monochrome or
        classify(r.profile) == .monochrome or classify(r.camera) == .monochrome) selection = .monochrome;
    return .{ .selection = selection, .replaced = original.len != 0 and !std.ascii.eqlIgnoreCase(original, @tagName(selection)) };
}

fn text(s: ?[*:0]const u8) Str {
    return if (s) |value| std.mem.span(value) else "";
}

pub export fn sg_map_profile(profile: ?[*:0]const u8, name: ?[*:0]const u8, group: ?[*:0]const u8, camera: ?[*:0]const u8, grayscale: bool, table_monochrome: bool) Mapping {
    return map(.{ .profile = text(profile), .name = text(name), .group = text(group), .camera = text(camera), .grayscale = grayscale, .table_monochrome = table_monochrome });
}

test "Lightroom Classic 16.1 profile names and saved catalogue values select the intended rendering" {
    // English names from Settings/Adobe/Profiles and Camera Matching for
    // the seven cameras. Numbered families include both ends.
    const Family = struct { Str, usize, Selection };
    for ([_]Family{ .{ "B&W", 12, .monochrome }, .{ "Vintage", 10, .colour }, .{ "Modern", 10, .colour }, .{ "Artistic", 8, .colour } }) |family| {
        var buf: [32]u8 = undefined;
        for (1..family[1] + 1) |i| {
            const name = try std.fmt.bufPrint(&buf, "{s} {d:0>2}", .{ family[0], i });
            try std.testing.expectEqual(Mapping{ .selection = family[2], .replaced = true }, map(.{ .name = name }));
        }
    }
    const cases = [_]struct { Selection, []const Str }{
        .{ .monochrome, &.{
            "mono",                             "adobeMonochrome",                   "Adobe Monochrome",               "Adaptive B&W",                      "B&W",                    "Apple ProRAW Monochrome", "Apple ProRAW Monochrome v2",
            "B&W Blue Filter",                  "B&W Green Filter",                  "B&W Red Filter",                 "B&W Orange Filter",                 "B&W Yellow Filter",      "B&W Blue Filter v2",      "B&W Green Filter v2",
            "B&W Red Filter v2",                "B&W Orange Filter v2",              "B&W Yellow Filter v2",           "Camera Binary",                     "Camera Blue",            "Camera Carbon",           "Camera Charcoal",
            "Camera Graphite",                  "Camera Sepia",                      "Camera BW",                      "Camera Deep Tone Monochrome",       "Camera Flat Monochrome", "Camera Hard Monotone",    "Camera Monochrome",
            "Camera Monochrome (Green Filter)", "Camera Monochrome (Orange Filter)", "Camera Monochrome (Red Filter)", "Camera Monochrome (Yellow Filter)", "Camera Monochrome HDR",  "Camera Monotone",         "Camera Soft Monotone",
        } },
        .{ .neutral, &.{ "soft", "Adobe Neutral", "Camera Neutral", "Camera NT", "Camera Faithful", "Camera Flat", "Camera Flat HDR", "Linear" } },
        .{ .colour, &.{
            "standard",    "vivid",           "adobeColor",           "Unknown",                   "Color",           "Adobe Color",           "Adobe Landscape",    "Adobe Portrait",      "Adobe Standard",
            "Adobe Vivid", "Adaptive Color",  "Apple ProRAW",         "Apple ProRAW v2",           "Camera FL",       "Camera Flexible Color", "Camera IN",          "Camera Landscape",    "Camera Negative Film",
            "Camera PT",   "Camera Portrait", "Camera Positive Film", "Camera Rich Tone Portrait", "Camera SH",       "Camera ST",             "Camera Standard",    "Camera Standard HDR", "Camera VV",
            "Camera VV2",  "Camera Vivid",    "Camera Bleach",        "Camera Denim",              "Camera Dramatic", "Camera Dream",          "Camera Melancholic", "Camera Morning",      "Camera Pink",
            "Camera Pop",  "Camera Pure",     "Camera Red",           "Camera Silence",            "Camera Somber",   "Camera Sunday",         "Camera Toy",
        } },
    };
    for (cases) |case| for (case[1]) |name| try std.testing.expectEqual(Mapping{ .selection = case[0], .replaced = true }, map(.{ .profile = name }));
    for (std.enums.values(Selection)) |choice| try std.testing.expectEqual(Mapping{ .selection = choice, .replaced = false }, map(.{ .profile = @tagName(choice) }));
    try std.testing.expectEqual(.colour, map(.{ .group = "Vintage", .name = "Flat" }).selection);
    try std.testing.expectEqual(.neutral, map(.{ .group = "Neutral", .name = "Vintage 03" }).selection);
    try std.testing.expectEqual(.monochrome, map(.{ .group = "Modern", .name = "Flat", .camera = "Camera BW" }).selection);
    try std.testing.expectEqual(.monochrome, map(.{ .group = "Neutral", .table_monochrome = true }).selection);
}
