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
    .{ .name = "sharpening", .section = "finishing", .fields = "sharpen radius detail masking" },
    .{ .name = "luminanceNoise", .section = "finishing", .fields = "luminance lumaDetail lumaContrast" },
    .{ .name = "colorNoise", .section = "finishing", .fields = "chroma chromaDetail smoothness" },
    .{ .name = "distortion", .section = "finishing", .fields = "distortion" },
    .{ .name = "lensVignette", .section = "finishing", .fields = "lensAmount lensMidpoint" },
    .{ .name = "transform", .section = "finishing", .fields = "vertical horizontal aspect scale offsetX offsetY perspective" },
    .{ .name = "rotation", .section = "finishing", .fields = "rotation" },
    .{ .name = "glow", .fields = "glow" },
    .{ .name = "vignette", .section = "finishing", .fields = "amount midpoint roundness feather highlights" },
    .{ .name = "grain", .section = "finishing", .fields = "grain size roughness grainType" },
    .{ .name = "crop", .fields = "crop framing centerX centerY turns" },
    .{ .name = "masks", .fields = "masks" },
    .{ .name = "heal", .fields = "repairs" },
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
    modified: bool,

    fn enabled(r: Request, name: Text) bool {
        for (r.selected) |key| if (key == .string and eq(name, key.string)) return true;
        return false;
    }

    fn section(r: Request, value: Json, key: Text) Json {
        if (key.len == 0) return value;
        return value.object.get(key) orelse get(r.defaults, key);
    }

    fn changed(r: Request, g: Group) bool {
        const source = r.section(r.source, g.section);
        const neutral = r.section(r.defaults, g.section);
        var keys = std.mem.tokenizeScalar(u8, g.fields, ' ');
        while (keys.next()) |key| if (!same(get(source, key), get(neutral, key))) return true;
        return false;
    }

    fn apply(r: Request, a: Allocator, target: *Json) !void {
        if (r.previous == null and r.selected.len == groups.len) {
            target.* = r.source;
            return;
        }
        for (groups) |g| {
            if (r.previous != null and eq(g.name, "heal")) continue;
            if (r.previous == null and !r.enabled(g.name)) continue;
            const source = r.section(r.source, g.section);
            const original = r.section(target.*, g.section);
            var result = try mutable(a, original);
            var keys = std.mem.tokenizeScalar(u8, g.fields, ' ');
            while (keys.next()) |key| {
                const next = get(source, key);
                if (r.previous) |prior| {
                    const old = r.section(prior, g.section);
                    if (eq(key, "centerX") or eq(key, "centerY")) {
                        if (get(result, "framing") != .null) continue;
                    }
                    const paired = (eq(key, "crop") or eq(key, "framing")) and
                        (!same(get(old, "crop"), get(source, "crop")) or !same(get(old, "framing"), get(source, "framing")));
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

// Each checked group owns just its fields, including explicit nulls for resets.
// Share the Copy map in both directions. Keep numbers as written by Edits and
// carry unknown groups and fields through renames and updates.
const SavedPreset = struct {
    version: Json,
    name: Json,
    folder: Json,
    raw: bool,
    settings: Json,
    brushes: ?Json = null,
    size: ?Json = null, // of the photo a crop was made for
};

const PresetRequest = struct {
    defaults: Json,
    name: ?Json = null,
    folder: ?Json = null,
    raw: bool = false,
    source: ?Json = null,
    selected: []const Json = &.{},
    brushes: ?Json = null,
    size: ?Json = null,
};

fn preset(a: Allocator, request: Text, file: Text) ![]u8 {
    const options: std.json.ParseOptions = .{ .parse_numbers = false };
    const r = try std.json.parseFromSliceLeaky(PresetRequest, a, request, options);
    var saved = if (file.len != 0) try std.json.parseFromSliceLeaky(SavedPreset, a, file, options) else SavedPreset{
        .version = .{ .number_string = "1" },
        .name = r.name orelse return error.Missing,
        .folder = r.folder orelse return error.Missing,
        .raw = r.raw,
        .settings = .{ .object = .empty },
    };
    if (saved.version != .number_string or try std.fmt.parseInt(u32, saved.version.number_string, 10) == 0 or
        saved.settings != .object) return error.InvalidPreset;
    if (r.name) |name| {
        saved.name = name;
        saved.folder = r.folder orelse return error.Missing;
        if (r.source) |source| {
            saved.raw = r.raw;
            saved.size = r.size;
            saved.brushes = r.brushes;
            for (groups) |g| {
                var fields = try mutable(a, get(saved.settings, g.name));
                const selected = for (r.selected) |choice| {
                    if (choice == .string and eq(choice.string, g.name)) break true;
                } else false;
                const section = if (g.section.len == 0) source else source.object.get(g.section) orelse get(r.defaults, g.section);
                var keys = std.mem.tokenizeScalar(u8, g.fields, ' ');
                while (keys.next()) |key| {
                    if (selected) try fields.object.put(a, key, get(section, key)) else _ = fields.object.swapRemove(key);
                }
                try set(a, &saved.settings, g.name, if (fields.object.count() == 0) .null else fields);
            }
        }
        return std.json.Stringify.valueAlloc(std.heap.c_allocator, saved, .{ .emit_null_optional_fields = false });
    }

    if (saved.name != .string or saved.name.string.len == 0 or saved.folder != .string or saved.folder.string.len == 0 or saved.settings.object.count() == 0) return error.Missing;
    var selected: std.ArrayList(Text) = .empty;
    var skipped: std.ArrayList(Text) = .empty;
    var edits = try mutable(a, r.defaults);
    for (edits.object.values()) |*value| {
        if (value.* == .object) value.* = try mutable(a, value.*);
    }
    var it = saved.settings.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const group = for (groups) |g| {
            if (eq(name, g.name)) break g;
        } else {
            try skipped.append(a, name);
            continue;
        };
        const fields = entry.value_ptr.*;
        if (fields != .object or fields.object.count() == 0) return error.InvalidPreset;
        const section = if (group.section.len == 0) &edits else edits.object.getPtr(group.section) orelse return error.Missing;
        var count: usize = 0;
        for (fields.object.keys(), fields.object.values()) |key, value| {
            var keys = std.mem.tokenizeScalar(u8, group.fields, ' ');
            while (keys.next()) |known| {
                if (!eq(key, known)) continue;
                try set(a, section, key, value);
                count += 1;
                break;
            } else try skipped.append(a, key);
        }
        if (count != 0) {
            if (count != std.mem.countScalar(u8, group.fields, ' ') + 1) return error.Missing;
            try selected.append(a, name);
        }
    }
    for (groups) |g| {
        if (g.section.len != 0 and same(get(edits, g.section), get(r.defaults, g.section))) try set(a, &edits, g.section, .null);
    }
    return std.json.Stringify.valueAlloc(std.heap.c_allocator, .{
        .name = saved.name,
        .folder = saved.folder,
        .raw = saved.raw,
        .edits = edits,
        .selected = selected.items,
        .skipped = skipped.items,
        .size = saved.size,
        .brushes = saved.brushes,
    }, .{});
}

export fn sg_edit_preset(request: [*]const u8, len: usize, file: [*]const u8, count: usize, size: *usize) ?[*]u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const output = preset(arena.allocator(), request[0..len], file[0..count]) catch return null;
    size.* = output.len;
    return output.ptr;
}
