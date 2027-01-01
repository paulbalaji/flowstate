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

fn glow(list: Json, style: usize) Json {
    const items = get(list, "entries");
    if (items == .array) for (items.array.items) |item| {
        if (same(get(item, "style"), .{ .integer = @intCast(style) })) return item;
    };
    return .null;
}

// A photo has one glow of each style at most, so the style says which one changed.
fn glows(a: Allocator, previous: Json, source: Json, target: Json) !Json {
    var list: std.ArrayList(Json) = .empty;
    for (0..5) |style| {
        const old = glow(previous, style);
        const new = glow(source, style);
        var value = glow(target, style);
        if (!same(old, new)) {
            if (old == .null or new == .null) value = new else for (new.object.keys(), new.object.values()) |key, next| {
                if (same(get(old, key), next)) continue;
                // A slider brings its glow along. Hiding one that is not there adds nothing.
                if (value != .null) {
                    value = try mutable(a, value);
                    try set(a, &value, key, next);
                } else if (!eq(key, "enabled")) value = new;
            }
        }
        if (value != .null) try list.append(a, value);
    }
    if (list.items.len == 0) return .null;
    var result = try mutable(a, if (target == .null) source else target);
    try result.object.put(a, "entries", .{ .array = .fromOwnedSlice(a, list.items) });
    return result;
}

const Request = struct {
    profileAction: enum { change, toggle, tile } = .change,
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

    // Identical before/after pairs can come from V or a tile. Only V
    // changes visibility without choosing a new film for each recipient.
    fn profile(r: Request, a: Allocator, old: Json, next: Json, own: Json) !Json {
        switch (r.profileAction) {
            .tile => return next,
            .toggle => {
                const off = if (next == .object) get(next, "suspended") else Json{ .bool = same(next, .{ .string = "Monochrome" }) };
                if (own != .object) return .{ .string = if (same(off, .{ .bool = true })) "Monochrome" else "Colour" };
                var value = try mutable(a, own);
                try set(a, &value, "suspended", off);
                return value;
            },
            .change => {},
        }
        if (old != .object or next != .object or !same(get(old, "key"), get(next, "key")) or
            !same(get(old, "suspended"), get(next, "suspended"))) return next;
        if (own != .object or !same(get(own, "suspended"), get(next, "suspended"))) return own;
        var value = try mutable(a, own);
        for ([_]Text{ "strength", "push", "grain" }) |field| {
            if (eq(field, "push") and same(get(own, "key"), .{ .string = "b3" })) continue;
            if (!same(get(old, field), get(next, field))) try set(a, &value, field, get(next, field));
        }
        return value;
    }

    fn apply(r: Request, a: Allocator, target: *Json) !void {
        if (r.previous == null and r.selected.len == groups.len) {
            // Keep explicit neutral sections and the recipient’s lens correction.
            const lens = get(target.*, "lens");
            target.* = try mutable(a, r.source);
            try set(a, target, "lens", lens);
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
                    const prior_value = get(old, key);
                    if (!paired and same(prior_value, next) and !(r.profileAction == .tile and eq(key, "profile"))) continue;
                    const own = get(result, key);
                    if (eq(key, "profile")) {
                        try set(a, &result, key, try r.profile(a, prior_value, next, own));
                        continue;
                    }
                    // A quarter turn is relative to each photo. An explicit
                    // copy of Crop & Rotation still uses the source's turn.
                    if (eq(key, "turns") and prior_value == .integer and next == .integer and own == .integer) {
                        const turns = @as(i128, own.integer) + next.integer - prior_value.integer;
                        try set(a, &result, key, .{ .integer = @intCast(@mod(turns, 4)) });
                        continue;
                    }
                    if ((eq(key, "white") or eq(key, "framing")) and prior_value == .object and next == .object and own == .object) {
                        var value = try mutable(a, own);
                        for (next.object.keys(), next.object.values()) |field, v| {
                            if (!same(get(prior_value, field), v)) try set(a, &value, field, v);
                        }
                        // Only level crops use the sensor axes for rounding.
                        if (eq(key, "framing") and !same(get(value, "angle"), .{ .integer = 0 }))
                            try set(a, &value, "sensorOrientation", .null);
                        try set(a, &result, key, value);
                        continue;
                    }
                    if (eq(key, "mixer") or eq(key, "grading") or eq(key, "primaries") or eq(key, "grayMixer")) {
                        try set(a, &result, key, try channels(a, get(old, key), next, get(result, key), eq(key, "grayMixer"), r.channel));
                        continue;
                    }
                    if (eq(key, "glow")) {
                        try set(a, &result, key, try glows(a, get(old, key), next, get(result, key)));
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

const Light = struct { amount: u8, range: u8, enabled: bool = true };
const Lights = [5]?Light; // by style

fn testGlows(a: Allocator, lights: Lights) !Json {
    var list: std.ArrayList(Json) = .empty;
    for (lights, 0..) |light, style| {
        const text = try std.json.Stringify.valueAlloc(a, light orelse continue, .{});
        var value = try std.json.parseFromSliceLeaky(Json, a, text, .{});
        try value.object.put(a, "style", .{ .integer = @intCast(style) });
        try list.append(a, value);
    }
    var edits = try mutable(a, .null);
    if (list.items.len == 0) return edits;
    var record = try mutable(a, .null);
    try record.object.put(a, "version", .{ .integer = 1 });
    try record.object.put(a, "entries", .{ .array = .fromOwnedSlice(a, list.items) });
    try edits.object.put(a, "glow", record);
    return edits;
}

test "Auto Sync sets what changed on the glow of the same style, for every pair of lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Change = enum { add, delete, hide, slide };
    const none = Json{ .object = .empty };
    var count: usize = 0;
    for (0..32) |here| for (0..32) |there| for (0..5) |style| for (std.enums.values(Change)) |change| {
        var before: Lights = @splat(null);
        var target: Lights = @splat(null);
        for (0..5) |i| {
            const n: u8 = @intCast(i);
            if (here >> @intCast(i) & 1 != 0) before[i] = .{ .amount = 10 + n, .range = 20 + n };
            if (there >> @intCast(i) & 1 != 0) target[i] = .{ .amount = 30 + n, .range = 40 + n };
        }
        if ((before[style] == null) != (change == .add)) continue;
        var after = before;
        var expected = target;
        switch (change) {
            .add => {
                after[style] = .{ .amount = 50, .range = 60 };
                expected[style] = after[style];
            },
            .delete => {
                after[style] = null;
                expected[style] = null;
            },
            .hide => {
                after[style].?.enabled = false;
                if (expected[style] != null) expected[style].?.enabled = false;
            },
            .slide => {
                after[style].?.amount = 50;
                if (expected[style] != null) expected[style].?.amount = 50 else expected[style] = after[style];
            },
        }
        errdefer std.debug.print("{t} style {d}, {b:0>5} on {b:0>5}\n", .{ change, style, here, there });
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var request = Request{ .defaults = none, .channel = none, .targets = &.{}, .source = try testGlows(a, after), .previous = try testGlows(a, before), .selected = &.{.{ .string = "glow" }}, .modified = false };
        var result = try testGlows(a, target);
        try request.apply(a, &result);
        try std.testing.expect(same(get(result, "glow"), get(try testGlows(a, expected), "glow")));
        // Paste, Sync and presets still replace the list.
        request.previous = null;
        try request.apply(a, &result);
        try std.testing.expect(same(get(result, "glow"), get(request.source, "glow")));
        count += 1;
    };
    try std.testing.expectEqual(32 * (80 + 80 * 3), count);
}

test "Auto Sync of RAW temperature preserves a recipient's custom tint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const request = try std.json.parseFromSliceLeaky(Request, a,
        \\{"defaults":{},"channel":{},"selected":[],"modified":false,
        \\ "previous":{"white":{"temperature":5000,"tint":5}},
        \\ "source":{"white":{"temperature":5100,"tint":5}},
        \\ "targets":[{"white":{"temperature":4700,"tint":-20}}]}
    , .{});
    var target = request.targets[0];
    try request.apply(a, &target);
    const white = get(target, "white");
    try std.testing.expectEqual(@as(i64, 5100), get(white, "temperature").integer);
    try std.testing.expectEqual(@as(i64, -20), get(white, "tint").integer);
}
