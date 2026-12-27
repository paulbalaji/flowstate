//! One interpretation for catalogue strings and preset metadata. A preset
//! title is not a profile name. The camera profile is often just the base.
const std = @import("std");
const Str = []const u8;
pub const Selection = enum(c_int) { colour = 1, monochrome = 2 };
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

fn monochrome(s: Str) bool {
    // Camera Matching chart, Nikon ZR. Blue and Sepia retain a single
    // tint. Pink and Red retain differences between source hues.
    if (oneOf(s, &.{
        "Camera Binary",
        "Camera Blue",
        "Camera Carbon",
        "Camera Charcoal",
        "Camera Graphite",
        "Camera Sepia",
    })) return true;
    if (oneOf(s, &.{ "adobeMonochrome", "Black and White", "Black & White" })) return true;
    var words = std.mem.tokenizeAny(u8, s, " -_()/\t");
    while (words.next()) |word| {
        if (oneOf(word, &.{ "mono", "monochrome", "monotone", "B&W", "BW", "grayscale", "greyscale" })) return true;
    }
    return false;
}

pub fn map(r: Request) Mapping {
    const original = r.original();
    const mono = r.grayscale or r.table_monochrome or monochrome(r.group) or monochrome(r.name) or
        monochrome(r.profile) or monochrome(r.camera);
    const selection: Selection = if (mono) .monochrome else .colour;
    return .{ .selection = selection, .replaced = original.len != 0 and !std.ascii.eqlIgnoreCase(original, @tagName(selection)) };
}

fn text(s: ?[*:0]const u8) Str {
    return if (s) |value| std.mem.span(value) else "";
}

pub export fn sg_map_profile(profile: ?[*:0]const u8, name: ?[*:0]const u8, group: ?[*:0]const u8, camera: ?[*:0]const u8, grayscale: bool, table_monochrome: bool) Mapping {
    return map(.{ .profile = text(profile), .name = text(name), .group = text(group), .camera = text(camera), .grayscale = grayscale, .table_monochrome = table_monochrome });
}

test "Lightroom Classic 16.1 profile names and saved catalogue values select the intended rendering" {
    const cases = [_]struct { Selection, []const Str }{
        .{ .monochrome, &.{
            "mono",                   "adobeMonochrome",      "Adobe Monochrome",           "Adaptive B&W",  "B&W 01",      "B&W Red Filter v2", "Camera BW",
            "Camera Flat Monochrome", "Camera Soft Monotone", "Apple ProRAW Monochrome v2", "Camera Binary", "Camera Blue", "Camera Carbon",     "Camera Charcoal",
            "Camera Graphite",        "Camera Sepia",
        } },
        .{ .colour, &.{
            "standard",   "vivid",       "soft",        "adobeColor", "Unknown",    "Adobe Color", "Adobe Neutral", "Camera Flat",
            "Camera Red", "Camera Pink", "Artistic 02", "Modern 10",  "Vintage 03",
        } },
    };
    for (cases) |case| for (case[1]) |name| try std.testing.expectEqual(Mapping{ .selection = case[0], .replaced = true }, map(.{ .profile = name }));
    for (std.enums.values(Selection)) |choice| try std.testing.expectEqual(Mapping{ .selection = choice, .replaced = false }, map(.{ .profile = @tagName(choice) }));
    try std.testing.expectEqual(.monochrome, map(.{ .group = "B&W", .name = "Punch" }).selection);
    try std.testing.expectEqual(.monochrome, map(.{ .name = "Modern 01", .camera = "Camera BW" }).selection);
    try std.testing.expectEqual(.monochrome, map(.{ .table_monochrome = true }).selection);
}
