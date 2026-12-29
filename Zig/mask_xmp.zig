//! One unsupported selection or adjustment locks its entire correction.
//! Other corrections and global settings remain independent.
const std = @import("std");
const file = @import("preset_file.zig");
const m = @import("masks.zig");
const Node = file.Node;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const unsupported = error.UnsupportedMask;

/// Lightroom's name, ours and what one stands for. Reader and writer share it.
const sliders = [_]struct { Str, Str, f32 }{
    .{ "LocalExposure2012", "exposure", 4 },       .{ "LocalTemperature", "temperature", 100 }, .{ "LocalTint", "tint", 100 },
    .{ "LocalContrast2012", "contrast", 100 },     .{ "LocalWhites2012", "whites", 100 },       .{ "LocalBlacks2012", "blacks", 100 },
    .{ "LocalHighlights2012", "highlights", 100 }, .{ "LocalShadows2012", "shadows", 100 },     .{ "LocalSaturation", "saturation", 100 },
    .{ "LocalTexture", "texture", 100 },           .{ "LocalClarity2012", "clarity", 100 },     .{ "LocalDehaze", "dehaze", 100 },
    .{ "LocalLuminanceNoise", "noise", 100 },      .{ "LocalSharpness", "sharpness", 100 },
};

fn is(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

fn number(node: *const Node, key: Str, default: ?f32) !f32 {
    const n = node.child(key) orelse return default orelse unsupported;
    if (n.first != null) return unsupported;
    return @floatCast(try file.number(n.text));
}

fn flag(node: *const Node, key: Str, default: bool) !bool {
    const n = node.child(key) orelse return default;
    if (std.ascii.eqlIgnoreCase(n.text, "true") or is(n.text, "1")) return true;
    if (std.ascii.eqlIgnoreCase(n.text, "false") or is(n.text, "0")) return false;
    return unsupported;
}

// Older imports numbered each preset from zero. A position alone cannot
// identify the same correction or part on two different photos.
pub fn positional(value: Str) bool {
    return std.mem.startsWith(u8, value, "import-");
}

fn id(a: Allocator, node: *const Node, key: Str, siblings: anytype) !Str {
    const value = node.value(key);
    if (value.len != 0 and value.len <= 128 and !positional(value)) {
        for (siblings) |item| {
            if (is(item.id, value)) break;
        } else return a.dupe(u8, value);
    }
    // The same correction gets the same ID wherever it appears in the list.
    // Even identical copies within one list must still be separately editable.
    var digest = syncID(try std.json.Stringify.valueAlloc(a, Saved{ .node = node }, .{}));
    while (true) : (digest = syncID(&digest)) {
        for (siblings) |item| {
            if (is(item.id, &digest)) break;
        } else return a.dupe(u8, &digest);
    }
}

// A compact ordered tree preserves repeated keys and nested list items
// from the preset reader without borrowing its short-lived nodes.
const Saved = struct {
    node: *const Node,
    pub fn jsonStringify(self: Saved, w: *std.json.Stringify) !void {
        try w.beginArray();
        try w.write(self.node.key);
        try w.write(self.node.text);
        var item = self.node.first;
        while (item) |n| : (item = n.next) try w.write(Saved{ .node = n });
        try w.endArray();
    }
};

fn component(a: Allocator, node: *const Node, siblings: []const m.Component, reason: *Str) !m.Component {
    const kind = node.value("What");
    if (kind.len != 0) reason.* = kind;
    const linear = is(kind, "Mask/Gradient");
    if (!linear and !is(kind, "Mask/CircularGradient")) return unsupported;
    if (!try flag(node, "MaskActive", true)) return unsupported;
    var c = m.Component{
        .id = try id(a, node, "MaskSyncID", siblings),
        .name = try a.dupe(u8, node.value("MaskName")),
        .invert = try flag(node, "MaskInverted", false),
        .shape = undefined,
    };
    const mode = try number(node, "MaskBlendMode", 0);
    const value = try number(node, "MaskValue", 1);
    if (value != 0 and value != 1) return unsupported;
    if (mode == 1) c.combine = .subtract else if (mode != 0) return unsupported;
    var field = node.first;
    while (field) |p| : (field = p.next) {
        const known = [_]Str{ "What", "MaskActive", "MaskName", "MaskBlendMode", "MaskInverted", "MaskSyncID", "MaskValue", "ZeroX", "ZeroY", "FullX", "FullY", "Top", "Left", "Bottom", "Right", "Angle", "Midpoint", "Roundness", "Feather", "Flipped", "Version" };
        for (known) |name| {
            if (is(name, p.key) and p.first == null) break;
        } else {
            reason.* = p.key;
            return unsupported;
        }
    }
    if (linear) {
        c.shape = .{ .linear = .{
            .start = .{ try number(node, "FullX", null), try number(node, "FullY", null) },
            .end = .{ try number(node, "ZeroX", null), try number(node, "ZeroY", null) },
        } };
    } else {
        const l = try number(node, "Left", null);
        const r = try number(node, "Right", null);
        const t = try number(node, "Top", null);
        const b = try number(node, "Bottom", null);
        // A narrow oval can lean so far that its corners change sides.
        if (r == l or b == t) return unsupported;
        if (try number(node, "Version", 2) != 2 or try number(node, "Roundness", 0) != 0 or try number(node, "Midpoint", 50) != 50) return unsupported;
        // Both values of Flipped exported identically with version 2.
        c.shape = .{ .radial = .{
            .centre = .{ (l + r) / 2, (t + b) / 2 },
            .radii = .{ (r - l) / 2, (b - t) / 2 },
            .diagonal = true,
            .angle = try number(node, "Angle", 0),
            .feather = (try number(node, "Feather", 50)) / 100,
        } };
    }
    try c.validate();
    return c;
}

fn correction(a: Allocator, n: *const Node, mask: *m.Mask, reason: *Str) !void {
    if (!is(n.value("What"), "Correction")) return unsupported;
    mask.amount = 100 * try number(n, "CorrectionAmount", 1);
    mask.enabled = try flag(n, "CorrectionActive", true);
    const shapes = n.child("CorrectionMasks") orelse return unsupported;
    const list = shapes.child("rdf:Seq") orelse return unsupported;
    var parts: std.ArrayList(m.Component) = .empty;
    var item = list.first;
    while (item) |p| : (item = p.next) {
        if (!is(p.key, "rdf:li")) return unsupported;
        const c = try component(a, p.child("rdf:Description") orelse p, parts.items, reason);
        try parts.append(a, c);
    }
    if (parts.items.len == 0) return unsupported;
    mask.components = parts.items;
    item = n.first;
    while (item) |p| : (item = p.next) {
        if (is(p.key, "What") or is(p.key, "CorrectionMasks") or is(p.key, "CorrectionAmount") or is(p.key, "CorrectionActive") or is(p.key, "CorrectionName") or is(p.key, "CorrectionSyncID")) continue;
        reason.* = p.key;
        if (is(p.key, "LocalCurveRefineSaturation") and is(p.text, "100")) continue;
        if (p.first != null) return unsupported;
        const value: f32 = @floatCast(try file.number(p.text));
        if (value == 0) continue;
        if (is(p.key, "LocalSharpness") and value < 0) return unsupported;
        var matched = false;
        inline for (sliders) |slider| {
            if (is(p.key, slider[0])) {
                @field(mask.edits, slider[1]) = value * slider[2];
                matched = true;
            }
        }
        if (!matched) return unsupported;
    }
    try mask.validate();
}

pub fn read(a: Allocator, root: *const Node, n: *const Node) !*m.Set {
    const list = n.child("rdf:Seq") orelse n;
    var masks: std.ArrayList(m.Mask) = .empty;
    var item = list.first;
    while (item) |p| : (item = p.next) {
        const node = p.child("rdf:Description") orelse p;
        const key = try id(a, node, "CorrectionSyncID", masks.items);
        const label = node.value("CorrectionName");
        const name = if (label.len > 0) try a.dupe(u8, label) else try std.fmt.allocPrint(a, "Mask {d}", .{masks.items.len + 1});
        const empty = m.Mask{ .id = key, .name = name, .components = &.{} };
        var mask = empty;
        var reason: Str = "Correction";
        correction(a, node, &mask, &reason) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            mask = empty;
            mask.unsupported = .{ .kind = try a.dupe(u8, reason), .data = try std.json.Stringify.valueAlloc(a, Saved{ .node = node }, .{}) };
        };
        if (!try flag(root, "EnableMaskGroupBasedCorrections", true)) mask.enabled = false;
        try masks.append(a, mask);
    }
    const orientation = try number(root, "tiff:Orientation", 1);
    if (!(orientation >= 1 and orientation <= 8 and @trunc(orientation) == orientation)) return unsupported;
    const set = try a.create(m.Set);
    set.* = try m.Set.init(masks.items);
    set.orientation = @intFromFloat(orientation);
    return set;
}

const Writer = @import("lightroom_xmp.zig").Writer;

fn exportedID(a: Allocator, item: anytype) ![32]u8 {
    if (positional(item.id)) return syncID(try std.json.Stringify.valueAlloc(a, item, .{}));
    if (item.id.len == 32 and std.mem.indexOfNone(u8, item.id, "0123456789ABCDEFabcdef") == null)
        return item.id[0..32].*;
    return syncID(item.id);
}

fn syncID(value: Str) [32]u8 {
    var hash: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(value, &hash, .{});
    return std.fmt.bytesToHex(hash, .upper);
}

// Lightroom keeps two opposite corners of the turned oval. Of its two
// diagonals, take one that runs down to the right.
fn corners(r: m.Radial, aspect: @Vector(2, f32)) m.Radial {
    const V = @Vector(2, f32);
    const angle = std.math.degreesToRadians(r.angle);
    const x = V{ @cos(angle), @sin(angle) };
    const y = V{ -x[1], x[0] };
    var a = @as(V, r.radii);
    if (r.diagonal) {
        const delta = aspect * a;
        a = @abs(V{ @reduce(.Add, delta * x), @reduce(.Add, delta * y) });
    }
    var out = r;
    out.diagonal = true;
    // Turned halfway, a circle has both diagonals along the sides of the photo, and two
    // corners can't store that. Its angle means nothing, so it goes in upright.
    if (@abs(a[0] - a[1]) <= 1e-4 * @max(a[0], a[1])) {
        out.radii = a / aspect;
        out.angle = 0;
        return out;
    }
    const along = x * @as(V, @splat(a[0]));
    const across = y * @as(V, @splat(a[1]));
    var ends = [_]V{ (along + across) / aspect, (along - across) / aspect };
    for (&ends) |*tip| if (tip[0] < 0) {
        tip.* = -tip.*;
    };
    // The other diagonal is the first one of the same oval, measured from its other axis.
    const flat = @reduce(.Min, @abs(ends[0])) < 2e-6;
    const other = flat or (ends[0][1] <= 0 and ends[1][1] > 0);
    out.radii = ends[@intFromBool(other)];
    if (other) out.angle -= if (r.angle > -90) 90 else -90;
    return out;
}

fn shape(out: *Writer, part: m.Component, aspect: @Vector(2, f32)) !void {
    switch (part.shape) {
        .linear => |l| for ([_]struct { Str, f32 }{
            .{ "ZeroX", l.end[0] }, .{ "ZeroY", l.end[1] }, .{ "FullX", l.start[0] }, .{ "FullY", l.start[1] },
        }) |entry| try out.number(entry[0], entry[1], 6),
        .radial => |found| {
            const r = corners(found, aspect);
            for ([_]struct { Str, f32 }{
                .{ "Top", r.centre[1] - r.radii[1] },    .{ "Left", r.centre[0] - r.radii[0] },
                .{ "Bottom", r.centre[1] + r.radii[1] }, .{ "Right", r.centre[0] + r.radii[0] },
                .{ "Angle", r.angle },                   .{ "Midpoint", 50 },
                .{ "Roundness", 0 },                     .{ "Feather", r.feather * 100 },
            }) |entry| try out.number(entry[0], entry[1], 6);
            try out.switched("Flipped", true);
            try out.number("Version", 2, 0);
        },
        else => unreachable,
    }
}

fn drawn(parts: []const m.Component) bool {
    for (parts) |part| if (part.shape != .linear and part.shape != .radial) return false;
    return parts.len != 0;
}

/// Gradients follow the sides of the file, as read above. A mask with any other
/// part stays behind whole, because what is left would select something else.
pub fn write(out: *Writer, set: *const m.Set, upright: [2]usize, orientation: u8) !void {
    const aspect = m.Grid.init(upright[0], upright[1], orientation).aspect;
    var open = false;
    for (set.masks) |mask| {
        if (mask.limit != null or mask.unsupported != null or mask.edits.hue != 0 or !drawn(mask.components)) {
            try out.left("Mask “{s}”", .{mask.name});
            continue;
        }
        if (!open) try out.print("<crs:MaskGroupBasedCorrections><rdf:Seq>", .{});
        open = true;
        try out.print("<rdf:li><rdf:Description", .{});
        try out.text("What", "Correction");
        try out.number("CorrectionAmount", mask.amount / 100, 6);
        try out.switched("CorrectionActive", mask.enabled);
        try out.text("CorrectionName", mask.name);
        try out.text("CorrectionSyncID", &try exportedID(out.a, mask));
        inline for (sliders) |slider| try out.number(slider[0], @field(mask.edits, slider[1]) / slider[2], 6);
        try out.print("><crs:CorrectionMasks><rdf:Seq>", .{});
        // Turn radii into corners before the sides change places.
        const parts = try out.a.dupe(m.Component, mask.components);
        const own = m.Grid.init(upright[0], upright[1], set.orientation).aspect;
        for (parts) |*part| if (part.shape == .radial) {
            part.shape = .{ .radial = corners(part.shape.radial, own) };
        };
        var softer = false;
        for (try @import("mask_edit.zig").turned(out.a, parts, set.orientation, orientation), 0..) |part, i| {
            // Lightroom only adds and subtracts. Keeping what two parts share
            // is taking away the rest, and inverting a sum subtracts its parts.
            const shared = i > 0 and part.combine == .intersect;
            const takes = i > 0 and (part.combine != .add) != mask.invert;
            const flip = shared or (i == 0 and mask.invert);
            const linear = part.shape == .linear;
            // The two ends of a linear gradient fall off differently.
            softer = softer or (linear and flip);
            try out.print("<rdf:li", .{});
            try out.text("What", if (linear) "Mask/Gradient" else "Mask/CircularGradient");
            try out.switched("MaskActive", true);
            try out.text("MaskName", if (part.name.len != 0) part.name else if (linear) "Linear Gradient" else "Radial Gradient");
            try out.number("MaskBlendMode", if (takes) 1 else 0, 0);
            try out.switched("MaskInverted", part.invert != flip);
            try out.text("MaskSyncID", &try exportedID(out.a, part));
            try out.number("MaskValue", 1, 0);
            try shape(out, part, aspect);
            try out.print("/>", .{});
        }
        try out.print("</rdf:Seq></crs:CorrectionMasks></rdf:Description></rdf:li>", .{});
        if (softer) try out.changed("The edge of mask “{s}” is a little different", .{mask.name});
    }
    if (open) try out.print("</rdf:Seq></crs:MaskGroupBasedCorrections>", .{});
}
