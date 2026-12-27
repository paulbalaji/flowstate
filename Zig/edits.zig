// The native encoder supplies complete neutral groups. Use those same defaults
// when a source or recipient omits an optional section of its edit record.
const std = @import("std");
const Json = std.json.Value;
const Text = []const u8;
const Allocator = std.mem.Allocator;

const Group = struct {
    name: Text,
    section: Text = "",
    fields: Text,
};
const groups = [_]Group{
    .{ .name = "profile", .section = "basic", .fields = "profile" },
    .{ .name = "whiteBalance", .fields = "warmth tint white" },
    .{ .name = "exposure", .fields = "exposure" },
    .{ .name = "contrast", .fields = "contrast" },
    .{ .name = "highlights", .section = "basic", .fields = "highlights" },
    .{ .name = "shadows", .section = "basic", .fields = "shadows" },
    .{ .name = "whites", .section = "basic", .fields = "whites" },
    .{ .name = "blacks", .section = "basic", .fields = "blacks" },
    .{ .name = "texture", .section = "basic", .fields = "texture" },
    .{ .name = "clarity", .section = "basic", .fields = "clarity" },
    .{ .name = "dehaze", .section = "basic", .fields = "dehaze" },
    .{ .name = "vibrance", .fields = "vibrance" },
    .{ .name = "saturation", .fields = "saturation" },
    .{ .name = "parametricCurve", .section = "curves", .fields = "shadows darks lights highlights shadowSplit midtoneSplit highlightSplit" },
    .{ .name = "pointCurve", .section = "curves", .fields = "composite red green blue" },
    .{ .name = "mixer", .section = "colour", .fields = "mixer" },
    .{ .name = "grayMixer", .section = "colour", .fields = "grayMixer" },
    .{ .name = "grading", .section = "colour", .fields = "grading blending balance" },
    .{ .name = "calibration", .section = "colour", .fields = "primaries shadowTint" },
    .{ .name = "sharpening", .section = "finishing", .fields = "sharpen disableRawSharpening radius detail masking" },
    .{ .name = "luminanceNoise", .section = "finishing", .fields = "luminance disableRawLuminanceNoiseReduction lumaDetail lumaContrast" },
    .{ .name = "colorNoise", .section = "finishing", .fields = "chroma disableRawColorNoiseReduction chromaDetail smoothness" },
    .{ .name = "lensProfile", .fields = "lens" },
    .{ .name = "distortion", .section = "finishing", .fields = "distortion" },
    .{ .name = "lensVignette", .section = "finishing", .fields = "lensAmount lensMidpoint" },
    .{ .name = "transform", .section = "finishing", .fields = "vertical horizontal rotation aspect scale offsetX offsetY" },
    .{ .name = "vignette", .section = "finishing", .fields = "amount midpoint roundness feather highlights" },
    .{ .name = "grain", .section = "finishing", .fields = "grain size roughness" },
    .{ .name = "crop", .fields = "crop framing centerX centerY turns" },
};

fn eq(x: Text, y: Text) bool {
    return std.mem.eql(u8, x, y);
}

fn get(v: Json, key: Text) Json {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}

fn same(x: Json, y: Json) bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    switch (x) {
        .null => return true,
        .bool => return x.bool == y.bool,
        .integer => return x.integer == y.integer,
        .float => return x.float == y.float,
        .number_string => return eq(x.number_string, y.number_string),
        .string => return eq(x.string, y.string),
        .array => {
            if (x.array.items.len != y.array.items.len) return false;
            for (x.array.items, y.array.items) |a, b| if (!same(a, b)) return false;
        },
        .object => {
            if (x.object.count() != y.object.count()) return false;
            var it = x.object.iterator();
            while (it.next()) |e| if (!same(e.value_ptr.*, get(y, e.key_ptr.*))) return false;
        },
    }
    return true;
}

fn set(a: Allocator, v: *Json, key: Text, value: Json) !void {
    if (value == .null) {
        _ = v.object.swapRemove(key);
    } else try v.object.put(a, key, value);
}

fn mutable(a: Allocator, value: Json) !Json {
    return .{ .object = if (value == .object) try value.object.clone(a) else .empty };
}

// A changed mixer slider must not overwrite the other axes of that band.
fn channels(a: Allocator, previous: Json, source: Json, target: Json, grey: bool, neutral: Json) !Json {
    var result = try mutable(a, target);
    for ([_]Json{ previous, source }, 0..) |map, i| {
        if (map != .object) continue;
        for (map.object.keys()) |key| {
            if (i == 1 and get(previous, key) != .null) continue;
            const before = get(previous, key);
            const after = get(source, key);
            if (same(before, after)) continue;
            if (grey) {
                const zero = Json{ .integer = 0 };
                if (!same(if (before == .null) zero else before, if (after == .null) zero else after))
                    try set(a, &result, key, if (same(after, zero)) .null else after);
            } else {
                const old = if (before == .null) neutral else before;
                const new = if (after == .null) neutral else after;
                if (same(old, new)) continue;
                var value = try mutable(a, result.object.get(key) orelse neutral);
                for (neutral.object.keys()) |axis| {
                    if (!same(get(old, axis), get(new, axis))) try set(a, &value, axis, get(new, axis));
                }
                try set(a, &result, key, if (same(value, neutral)) .null else value);
            }
        }
    }
    return if (grey and result.object.count() == 0) .null else result;
}

const Request = struct {
    defaults: Json,
    channel: Json,
    targets: []Json,
    source: Json,
    previous: ?Json = null,
    selected: []const Json,
    engine: bool,
    modified: bool,

    fn enabled(r: Request, name: Text) bool {
        for (r.selected) |key| if (key == .string and eq(name, key.string)) return true;
        return false;
    }

    fn section(r: Request, value: Json, key: Text) Json {
        if (key.len == 0) return value;
        return value.object.get(key) orelse get(r.defaults, key);
    }

    fn fields(r: Request, group: Group) Text {
        if (r.previous == null and eq(group.name, "whiteBalance"))
            return if (r.engine) "white" else "warmth tint";
        return group.fields;
    }

    fn changed(r: Request, g: Group) bool {
        const source = r.section(r.source, g.section);
        const neutral = r.section(r.defaults, g.section);
        var keys = std.mem.tokenizeScalar(u8, r.fields(g), ' ');
        while (keys.next()) |key| if (!same(get(source, key), get(neutral, key))) return true;
        return false;
    }

    fn apply(r: Request, a: Allocator, target: *Json) !void {
        if (r.previous == null and r.selected.len == groups.len) {
            target.* = r.source;
            return;
        }
        for (groups) |g| {
            if (r.previous == null and !r.enabled(g.name)) continue;
            const source = r.section(r.source, g.section);
            const original = r.section(target.*, g.section);
            var result = try mutable(a, original);
            var keys = std.mem.tokenizeScalar(u8, r.fields(g), ' ');
            while (keys.next()) |key| {
                const next = get(source, key);
                if (r.previous) |prior| {
                    const old = r.section(prior, g.section);
                    if (eq(key, "centerX") or eq(key, "centerY")) {
                        if (get(result, "framing") != .null) continue;
                    }
                    var paired = false;
                    for ([_][2]Text{ .{ "crop", "framing" }, .{ "sharpen", "disableRawSharpening" }, .{ "luminance", "disableRawLuminanceNoiseReduction" }, .{ "chroma", "disableRawColorNoiseReduction" } }) |pair| {
                        if (eq(key, pair[0]) or eq(key, pair[1])) {
                            paired = !same(get(old, pair[0]), get(source, pair[0])) or !same(get(old, pair[1]), get(source, pair[1]));
                            break;
                        }
                    }
                    if (!paired and same(get(old, key), next)) continue;
                    if (eq(key, "mixer") or eq(key, "grading") or eq(key, "primaries") or eq(key, "grayMixer")) {
                        try set(a, &result, key, try channels(a, get(old, key), next, get(result, key), eq(key, "grayMixer"), r.channel));
                        continue;
                    }
                }
                try set(a, &result, key, next);
            }
            if (same(original, result)) continue;
            if (g.section.len == 0) target.* = result else try set(a, target, g.section, if (same(result, get(r.defaults, g.section))) .null else result);
        }
    }
};

fn run(bytes: Text) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try std.json.parseFromSliceLeaky(Request, a, bytes, .{});
    if (r.modified) {
        var names: std.ArrayList(Text) = .empty;
        for (groups) |group| if (r.changed(group)) {
            try names.append(a, group.name);
        };
        return std.json.Stringify.valueAlloc(std.heap.c_allocator, names.items, .{});
    }
    for (r.targets) |*target| try r.apply(a, target);
    return std.json.Stringify.valueAlloc(std.heap.c_allocator, r.targets, .{});
}

export fn sg_edits(data: [*]const u8, count: usize, size: *usize) ?[*]u8 {
    const output = run(data[0..count]) catch return null;
    size.* = output.len;
    return output.ptr;
}
