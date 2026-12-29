//! Generated edits on two photos, checked against rules instead of expected values.
//! A failing run is cut down to the steps it needs. SEQUENCES and SEED in the environment run more than CI does.
const std = @import("std");
const record = @import("mask_record.zig");
const masks = @import("mask_edit.zig");
const spots = @import("spot_record.zig");
const spot = @import("spot_edit.zig");
const Json = std.json.Value;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Map = std.StringArrayHashMapUnmanaged(Text);

comptime {
    _ = @import("edits.zig");
}
extern fn sg_edits(data: [*]const u8, count: usize, size: *usize) ?[*]u8;
extern fn sg_edit_preset(request: [*]const u8, len: usize, file: [*]const u8, count: usize, size: *usize) ?[*]u8;

const neutral =
    \\{"exposure":0,"contrast":1,"saturation":1,"warmth":0,"crop":"Original","centerX":0.5,"centerY":0.5,"turns":0,"lens":true,
    \\"basic":{"highlights":0,"shadows":0,"whites":0,"blacks":0,"texture":0,"clarity":0,"dehaze":0,"profile":"Colour"},
    \\"curves":{"shadows":0,"darks":0,"lights":0,"highlights":0,"shadowSplit":25,"midtoneSplit":50,"highlightSplit":75,
    \\"composite":{"points":[{"x":0,"y":0},{"x":1,"y":1}]},"red":{"points":[{"x":0,"y":0},{"x":1,"y":1}]},
    \\"green":{"points":[{"x":0,"y":0},{"x":1,"y":1}]},"blue":{"points":[{"x":0,"y":0},{"x":1,"y":1}]}},
    \\"colour":{"mixer":{},"grading":{},"primaries":{},"blending":50,"balance":0,"shadowTint":0},
    \\"finishing":{"sharpen":0,"radius":1,"detail":25,"masking":0,"luminance":0,"lumaDetail":50,"lumaContrast":0,"chroma":0,"chromaDetail":50,
    \\"smoothness":50,"distortion":0,"lensAmount":0,"lensMidpoint":50,"vertical":0,"horizontal":0,"rotation":0,"aspect":0,"scale":100,
    \\"offsetX":0,"offsetY":0,"amount":0,"midpoint":50,"roundness":0,"feather":50,"highlights":0,"grainType":"Standard","grain":0,"size":25,"roughness":50}}
;
const channel = "{\"hue\":0,\"saturation\":0,\"luminance\":0}";
const names = [_]Text{ "profile", "whiteBalance", "exposure", "contrast", "highlights", "shadows", "whites", "blacks", "texture", "clarity", "dehaze", "vibrance", "saturation", "parametricCurve", "pointCurve", "mixer", "grayMixer", "grading", "calibration", "sharpening", "luminanceNoise", "colorNoise", "distortion", "lensVignette", "transform", "rotation", "vignette", "glow", "grain", "crop" };

const controls = [_]Text{
    "exposure",                        "contrast",                   "saturation",                 "warmth",                            "tint",                            "vibrance",
    "white",                           "turns",                      "crop",                       "framing",                           "basic/highlights",                "basic/shadows",
    "basic/whites",                    "basic/blacks",               "basic/texture",              "basic/clarity",                     "basic/dehaze",                    "basic/profile",
    "curves/shadows",                  "curves/darks",               "curves/lights",              "curves/highlights",                 "curves/shadowSplit",              "curves/midtoneSplit",
    "curves/highlightSplit",           "curves/composite",           "curves/red",                 "curves/green",                      "curves/blue",                     "colour/blending",
    "colour/balance",                  "colour/shadowTint",          "colour/mixer/Red/hue",       "colour/mixer/Red/saturation",       "colour/mixer/Blue/luminance",     "colour/mixer/Blue/hue",
    "colour/grayMixer/Red",            "colour/grayMixer/Aqua",      "colour/grading/Shadows/hue", "colour/grading/Shadows/saturation", "colour/grading/Global/luminance", "colour/primaries/Red/hue",
    "colour/primaries/Red/saturation", "colour/primaries/Green/hue", "finishing/sharpen",          "finishing/radius",                  "finishing/detail",                "finishing/masking",
    "finishing/luminance",             "finishing/lumaDetail",       "finishing/lumaContrast",     "finishing/chroma",                  "finishing/chromaDetail",          "finishing/smoothness",
    "finishing/distortion",            "finishing/lensAmount",       "finishing/lensMidpoint",     "finishing/vertical",                "finishing/horizontal",            "finishing/rotation",
    "finishing/aspect",                "finishing/scale",            "finishing/offsetX",          "finishing/offsetY",                 "finishing/perspective",           "finishing/amount",
    "finishing/midpoint",              "finishing/roundness",        "finishing/feather",          "finishing/highlights",              "finishing/grainType",             "finishing/grain",
    "finishing/size",                  "finishing/roughness",
};

const Kind = enum { control, sync_control, paste, preset, glow, sync_glow, mask, sync_mask, add_masks, copy, heal };
const Step = struct { kind: Kind, n: [4]u32 };

const Photo = struct {
    edits: Text = neutral,
    masks: ?Text = null,
    spots: Text = "{\"version\":1,\"orientation\":1,\"original\":[96,64],\"spots\":[]}",
    strokes: []const Text = &.{},
};

var why: [600]u8 = undefined;
var reason: Text = "";
fn broken(rule: Text, detail: Text) error{Broken} {
    reason = std.fmt.bufPrint(&why, "{s}: {s}", .{ rule, detail[0..@min(detail.len, 480)] }) catch rule;
    return error.Broken;
}

fn eql(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}

fn parse(a: Allocator, bytes: Text) !Json {
    return std.json.parseFromSliceLeaky(Json, a, bytes, .{ .allocate = .alloc_always });
}

fn text(a: Allocator, value: anytype) !Text {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}

/// One line per control that is not neutral, however the record spells neutral.
fn flatten(a: Allocator, bytes: Text) !Map {
    var plain: Map = .empty;
    try walk(a, &plain, "", try parse(a, neutral));
    var all: Map = .empty;
    try walk(a, &all, "", try parse(a, bytes));
    var out: Map = .empty;
    for (all.keys(), all.values()) |key, value| {
        if (plain.get(key)) |usual| if (eql(usual, value)) continue;
        const optional = eql(key, "tint") or eql(key, "vibrance") or std.mem.startsWith(u8, key, "colour/");
        if (optional and eql(value, "0") and !plain.contains(key)) continue;
        try out.put(a, key, value);
    }
    return out;
}

fn walk(a: Allocator, out: *Map, path: Text, value: Json) !void {
    if (value == .null) return;
    const whole = eql(path, "framing") or eql(path, "finishing/perspective");
    if (value == .object and !whole) {
        for (value.object.keys(), value.object.values()) |key, child| {
            if (eql(path, "glow") and eql(key, "version")) continue;
            try walk(a, out, if (path.len == 0) key else try std.fmt.allocPrint(a, "{s}/{s}", .{ path, key }), child);
        }
    } else if (eql(path, "glow/entries")) {
        for (value.array.items) |entry| try walk(a, out, try std.fmt.allocPrint(a, "glow/{d}", .{entry.object.get("style").?.integer}), entry);
    } else try out.put(a, path, try text(a, value));
}

fn changed(a: Allocator, x: Map, y: Map) !Map {
    var out: Map = .empty;
    for (x.keys(), x.values()) |key, value| if (y.get(key)) |other| {
        if (!eql(value, other)) try out.put(a, key, other);
    } else try out.put(a, key, "gone");
    for (y.keys(), y.values()) |key, value| if (!x.contains(key)) try out.put(a, key, value);
    return out;
}

fn number(n: u32, lo: f64, hi: f64) Json {
    const steps = 1000;
    const x = lo + (hi - lo) * @as(f64, @floatFromInt(n / 7 % (steps + 1))) / steps;
    const whole = @round(x);
    // Sliders give whole numbers or two decimals, imports and drags can give any.
    return switch (n % 7) {
        0...2 => .{ .integer = @intFromFloat(whole) },
        3, 4 => simple(@round(x * 100) / 100),
        else => simple(x),
    };
}

/// The app writes a whole number without a point.
fn simple(x: f64) Json {
    return if (x == @round(x)) .{ .integer = @intFromFloat(x) } else .{ .float = x };
}

fn turnControl(a: Allocator, bytes: Text, path: Text, n: u32) !Text {
    var edits = try parse(a, bytes);
    const usual = try parse(a, neutral);
    const reset = n % 5 == 0;
    var parts = std.mem.splitScalar(u8, path, '/');
    const first = parts.next().?;
    var at = &edits;
    var key = first;
    var plain: Json = usual.object.get(first) orelse .null;
    if (parts.next()) |field| {
        const old = edits.object.get(first) orelse .null;
        if (old == .null) try edits.object.put(a, first, (try parse(a, neutral)).object.get(first).?);
        at = edits.object.getPtr(first).?;
        plain = plain.object.get(field) orelse .null;
        key = field;
        if (parts.next()) |name| {
            if ((at.object.get(field) orelse .null) == .null) try at.object.put(a, field, .{ .object = .empty });
            at = at.object.getPtr(field).?;
            key = name;
            plain = .{ .integer = 0 };
            if (parts.next()) |axis| {
                if (!at.object.contains(name)) try at.object.put(a, name, try parse(a, channel));
                at = at.object.getPtr(name).?;
                key = axis;
            }
        }
    }
    const v = n / 5;
    const ratios = [_]Text{ "1:1", "3:2", "4:5", "9:16" };
    const next: Json = if (reset) plain else if (eql(path, "white"))
        try parse(a, try std.fmt.allocPrint(a, "{{\"temperature\":{d},\"tint\":{d}}}", .{
            2000 + v % 9000,
            if (v % 2 == 0 and (at.object.get(key) orelse .null) == .object) at.object.get(key).?.object.get("tint").?.integer else @as(i64, v % 41) - 20,
        }))
    else if (eql(path, "crop")) .{ .string = ratios[v % 4] } else if (eql(path, "turns")) .{ .integer = v % 4 } else if (eql(path, "framing"))
        try parse(a, try std.fmt.allocPrint(a, "{{\"rect\":[0.{d},0.1,0.8,0.9],\"angle\":{d}}}", .{ 1 + v % 6, @as(i64, v % 21) - 10 }))
    else if (eql(path, "basic/profile")) .{ .string = "Monochrome" } else if (eql(path, "finishing/grainType")) .{ .string = "Coarse" } else if (eql(path, "finishing/perspective"))
        try parse(a, try std.fmt.allocPrint(a, "{{\"source\":\"auto\",\"guides\":[],\"matrix\":[1,0.00{d},0,0,1,0,0,0,1]}}", .{1 + v % 90}))
    else if (plain == .object)
        try parse(a, try std.fmt.allocPrint(a, "{{\"points\":[{{\"x\":0,\"y\":0}},{{\"x\":0.5,\"y\":0.{d}}},{{\"x\":1,\"y\":1}}]}}", .{1 + v % 90}))
    else if (eql(path, "exposure")) number(v, -5, 5) else if (eql(path, "contrast") or eql(path, "saturation")) number(v, 0, 2) else if (eql(path, "vibrance")) number(v, 0, 1) else number(v, 0, 100);
    // The app leaves these two out at 0.
    const plainly = (eql(path, "tint") or eql(path, "vibrance")) and next == .integer and next.integer == 0;
    if (next == .null or plainly) _ = at.object.swapRemove(key) else try at.object.put(a, key, next);
    if (eql(path, "crop")) _ = edits.object.swapRemove("framing");
    if (edits.object.get(first)) |section| if (section == .object and usual.object.contains(first)) {
        if (eql(try text(a, section), try text(a, usual.object.get(first).?)) and v % 3 != 0) _ = edits.object.swapRemove(first);
    };
    return text(a, edits);
}

fn glowEdit(a: Allocator, bytes: Text, n: [4]u32) !Text {
    var edits = try parse(a, bytes);
    var found: [5]?Json = @splat(null);
    if (edits.object.get("glow")) |list| if (list == .object) for (list.object.get("entries").?.array.items) |item| {
        found[@intCast(item.object.get("style").?.integer)] = item;
    };
    const style = n[1] % 5;
    if (found[style]) |*item| switch (n[2] % 4) {
        0 => found[style] = null,
        1 => try item.object.put(a, "enabled", .{ .bool = !item.object.get("enabled").?.bool }),
        else => {
            const keys = [_]Text{ "amount", "range", "spread", "warmth", "direction", "softness" };
            try item.object.put(a, keys[n[2] / 4 % keys.len], .{ .integer = n[3] % 101 });
        },
    } else found[style] = try parse(a, try std.fmt.allocPrint(a, "{{\"style\":{d},\"amount\":{d},\"range\":50,\"spread\":50,\"warmth\":0,\"direction\":0,\"softness\":50,\"enabled\":true}}", .{ style, n[3] % 101 }));
    var list = std.json.Array.init(a);
    for (found) |item| if (item) |glow| try list.append(glow);
    if (list.items.len == 0) _ = edits.object.swapRemove("glow") else {
        var value = try parse(a, "{\"version\":1}");
        try value.object.put(a, "entries", .{ .array = list });
        try edits.object.put(a, "glow", value);
    }
    return text(a, edits);
}

fn transfer(a: Allocator, source: Text, previous: ?Text, target: Text, groups: []const Text) !Text {
    const request = try std.fmt.allocPrint(a, "{{\"defaults\":{s},\"channel\":{s},\"targets\":[{s}],\"source\":{s},{s}{s}{s}\"selected\":{s},\"modified\":false}}", .{
        neutral, channel, target, source, if (previous != null) "\"previous\":" else "", previous orelse "", if (previous != null) "," else "", try text(a, groups),
    });
    var size: usize = 0;
    const out = sg_edits(request.ptr, request.len, &size) orelse return broken("a transfer is refused", request[request.len - @min(300, request.len) ..]);
    defer std.c.free(out);
    const list = try parse(a, out[0..size]);
    return text(a, list.array.items[0]);
}

fn expectSame(a: Allocator, rule: Text, x: Text, y: Text) !void {
    const found = try changed(a, try flatten(a, x), try flatten(a, y));
    if (found.count() != 0) return broken(rule, try std.fmt.allocPrint(a, "{s} became {s}", .{ found.keys()[0], found.values()[0] }));
}

fn syncEdits(a: Allocator, world: *[2]Photo, from: usize, next: Text) !void {
    const source = &world[from];
    const target = &world[1 - from];
    const before = try flatten(a, source.edits);
    const mine = try flatten(a, target.edits);
    const result = try transfer(a, next, source.edits, target.edits, &.{});
    const wanted = try flatten(a, next);
    const moved = try changed(a, before, wanted);
    const got = try flatten(a, result);
    for ((try changed(a, mine, got)).keys()) |key| {
        const framed = (eql(key, "crop") or eql(key, "framing")) and (moved.contains("crop") or moved.contains("framing"));
        const arrives = std.mem.startsWith(u8, key, "glow/") and !mine.contains(try std.fmt.allocPrint(a, "{s}/style", .{key[0..6]}));
        // As Shot has no numbers, so a first balance arrives whole.
        const balance = std.mem.startsWith(u8, key, "white/") and (!before.contains(key) or !mine.contains(key));
        if (balance and (moved.contains("white/temperature") or moved.contains("white/tint"))) continue;
        if (!moved.contains(key) and !framed and !arrives) return broken("Auto Sync changed another control", key);
    }
    for (moved.keys()) |key| {
        if (std.mem.startsWith(u8, key, "glow/") and !got.contains(try std.fmt.allocPrint(a, "{s}/style", .{key[0..6]}))) continue;
        if (!eql(wanted.get(key) orelse "", got.get(key) orelse "")) return broken("Auto Sync missed the control", key);
    }
    if ((try changed(a, before, mine)).count() == 0) try expectSame(a, "equal photos differ after Auto Sync", next, result);
    source.edits = next;
    target.edits = result;
}

fn choose(a: Allocator, n: u32) ![]const Text {
    var list: std.ArrayList(Text) = .empty;
    var bits = n;
    for (names, 0..) |name, i| {
        bits = bits *% 1664525 +% 1013904223;
        if (bits >> 30 == 0 or i == n % names.len) try list.append(a, name);
    }
    return list.items;
}

fn paste(a: Allocator, world: *[2]Photo, n: [4]u32) !void {
    const from = n[0] % 2;
    const source = world[from].edits;
    const target = world[1 - from].edits;
    const groups = try choose(a, n[1]);
    const result = try transfer(a, source, null, target, groups);
    try expectSame(a, "pasting twice differs from once", result, try transfer(a, source, null, result, groups));
    var single = target;
    for (groups, 0..) |_, i| single = try transfer(a, source, null, single, groups[(i + n[2]) % groups.len ..][0..1]);
    try expectSame(a, "one paste differs from its groups in turn", result, single);
    var rest: std.ArrayList(Text) = .empty;
    for (names) |name| {
        for (groups) |group| {
            if (eql(group, name)) break;
        } else try rest.append(a, name);
    }
    try expectSame(a, "groups overlap or leave a control out", source, try transfer(a, source, null, result, rest.items));
    try expectSame(a, "a pasted group changed another", target, try transfer(a, target, null, result, groups));
    world[1 - from].edits = result;
}

fn preset(a: Allocator, world: *[2]Photo, n: [4]u32) !void {
    const from = n[0] % 2;
    const groups = try choose(a, n[1]);
    var size: usize = 0;
    var file: Text = "";
    // Save, update with other groups, rename.
    for ([_]Text{ "One", "One", "Two" }, 0..) |name, i| {
        const chosen = if (i == 0) try choose(a, n[2]) else groups;
        const request = if (i == 2)
            try std.fmt.allocPrint(a, "{{\"defaults\":{s},\"name\":\"{s}\",\"folder\":\"Mine\",\"selected\":[]}}", .{ neutral, name })
        else
            try std.fmt.allocPrint(a, "{{\"defaults\":{s},\"name\":\"{s}\",\"folder\":\"Mine\",\"source\":{s},\"selected\":{s}}}", .{ neutral, name, world[if (i == 0) 1 - from else from].edits, try text(a, chosen) });
        const out = sg_edit_preset(request.ptr, request.len, file.ptr, file.len, &size) orelse return broken("a preset is not saved", name);
        defer std.c.free(out);
        file = try a.dupe(u8, out[0..size]);
    }
    const request = "{\"defaults\":" ++ neutral ++ ",\"selected\":[]}";
    const out = sg_edit_preset(request.ptr, request.len, file.ptr, file.len, &size) orelse return broken("a saved preset does not open", file);
    defer std.c.free(out);
    const read = try parse(a, out[0..size]);
    if (!eql(read.object.get("name").?.string, "Two") or read.object.get("skipped").?.array.items.len != 0) return broken("a preset lost its name or a control", file);
    if (read.object.get("selected").?.array.items.len != groups.len) return broken("a preset lost a group", file);
    const target = world[1 - from].edits;
    const direct = try transfer(a, world[from].edits, null, target, groups);
    const result = try transfer(a, try text(a, read.object.get("edits").?), null, target, groups);
    try expectSame(a, "a preset differs from pasting its groups", direct, result);
    world[1 - from].edits = result;
}

const Handle = ?*@import("masks.zig").Set;

fn open(bytes: ?Text) !Handle {
    var set: Handle = null;
    if (bytes) |b| if (record.sg_masks_read(b.ptr, b.len, &set) != 0) return broken("saved masks do not open", b);
    return set;
}

fn closed(a: Allocator, set: Handle) !?Text {
    defer record.sg_masks_release(set);
    if (masks.sg_masks_count(set) == 0) return null;
    var len: usize = 0;
    const bytes = try a.dupe(u8, (record.sg_masks_json(set, &len) orelse return error.OutOfMemory)[0..len]);
    // What is saved reads back as the same bytes.
    const again = try open(bytes);
    defer record.sg_masks_release(again);
    const same = record.sg_masks_json(again, &len).?[0..len];
    if (!eql(bytes, same)) return broken("masks change when they are saved", bytes);
    return bytes;
}

/// Each mask by its ID, a line for each field and one for its parts.
fn listed(a: Allocator, bytes: ?Text) !Map {
    var out: Map = .empty;
    const value = try parse(a, bytes orelse return out);
    for (value.object.get("masks").?.array.items) |mask| {
        const id = mask.object.get("id").?.string;
        for (mask.object.keys(), mask.object.values()) |key, field| {
            if (eql(key, "edits")) {
                for (field.object.keys(), field.object.values()) |name, amount| {
                    try out.put(a, try std.fmt.allocPrint(a, "{s}/edits/{s}", .{ id, name }), try text(a, amount));
                }
            } else try out.put(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ id, key }), try text(a, field));
        }
    }
    return out;
}

fn has(map: Map, key: Text) !bool {
    var buf: [140]u8 = undefined;
    return map.contains(try std.fmt.bufPrint(&buf, "{s}/id", .{key[0..std.mem.indexOfScalar(u8, key, '/').?]}));
}

const drawn = [_][]const u8{ "new", "append", "reshape", "combine", "invert", "delete part", "duplicate", "delete", "reorder", "rename", "enable", "invert", "amount", "slide", "reset" };

fn maskEdit(a: Allocator, world: *[2]Photo, n: [4]u32, sync: bool) !void {
    const from = n[0] % 2;
    const source = &world[from];
    const set = try open(source.masks);
    defer record.sg_masks_release(set);
    const count = masks.sg_masks_count(set);
    // Half of all steps draw, or the list stays empty.
    const action: u32 = if (count == 0 or n[1] % 8 == 0) 0 else if (n[1] % 8 == 1) 1 else 2 + n[1] / 8 % 13;
    const at = if (count == 0) 0 else n[2] % count;
    var item: @typeInfo(@typeInfo(@TypeOf(&masks.sg_masks_item)).pointer.child).@"fn".param_types[2].? = undefined;
    _ = &item;
    const x = @as(f64, @floatFromInt(n[3] % 97)) / 100;
    const y = @as(f64, @floatFromInt(n[3] / 97 % 89)) / 100;
    const part = n[2] / 16 % 4;
    var next: Handle = null;
    var mask: usize = 0;
    var piece: usize = 0;
    const label = "Sky";
    const status = masks.sg_masks_change(set, &.{
        .action = @fromBackingInt(action),
        .combine = n[3] % 3,
        .mask = at,
        .part = part,
        .to = if (count == 0) 0 else n[3] % count,
        .slider = n[3] / 7 % 14,
        .value = if (action == 12) @floatFromInt(n[3] % 201) else @as(f64, @floatFromInt(n[3] % 401)) / 100,
        .text = if (action == 9) .{ .bytes = label, .count = label.len } else .{},
        .gradient = if (action <= 2) &.{ .kind = n[3] % 2, .a = .{ .x = x, .y = y }, .b = .{ .x = x + 0.13, .y = y + 0.27 }, .angle = x * 90, .feather = y } else null,
    }, &next, &mask, &piece);
    if (status != 0) return; // For example a part that is not there.
    const after = try closed(a, next);
    const was = try listed(a, source.masks);
    const now = try listed(a, after);
    const moved = try changed(a, was, now);
    const order = if (source.masks) |bytes| (try parse(a, bytes)).object.get("masks").?.array.items else &.{};
    const own = if (count == 0) "" else order[at].object.get("id").?.string;
    for (moved.keys()) |key| {
        const mine = count != 0 and std.mem.startsWith(u8, key, own);
        const field = key[std.mem.indexOfScalar(u8, key, '/').? + 1 ..];
        const right = switch (action) {
            0, 6 => !try has(was, key),
            1...5 => mine and (eql(field, "components") or action == 5 and !try has(now, key)),
            7 => mine,
            8 => false,
            9 => mine and eql(field, "name"),
            10 => mine and eql(field, "enabled"),
            11 => mine and eql(field, "invert"),
            12 => mine and eql(field, "amount"),
            13 => mine and std.mem.startsWith(u8, field, "edits/"),
            14 => mine and (eql(field, "amount") or std.mem.startsWith(u8, field, "edits/")),
            else => unreachable,
        };
        if (!right) return broken("a mask step changed something else", try std.fmt.allocPrint(a, "{s} {s}", .{ drawn[action], key }));
    }
    if (sync) try syncMasks(a, world, from, after, was, now, moved);
    source.masks = after;
}

fn syncMasks(a: Allocator, world: *[2]Photo, from: usize, after: ?Text, was: Map, now: Map, moved: Map) !void {
    const target = &world[1 - from];
    const mine = try listed(a, target.masks);
    const result = blk: {
        const old = try open(world[from].masks);
        defer record.sg_masks_release(old);
        const new = try open(after);
        defer record.sg_masks_release(new);
        const to = try open(target.masks);
        defer record.sg_masks_release(to);
        var out: Handle = null;
        if (masks.sg_masks_sync(to, old, new, &out) != 0) return broken("Auto Sync leaves the masks out", target.masks orelse "");
        break :blk try closed(a, out);
    };
    const got = try listed(a, result);
    for ((try changed(a, mine, got)).keys()) |key| {
        if (moved.contains(key)) continue;
        if (try has(was, key) and !try has(now, key)) continue; // deleted here, so there too
        return broken("Auto Sync changed another mask or control", key);
    }
    for (moved.keys(), moved.values()) |key, value| {
        const gone = eql(value, "gone");
        // A new mask travels. Changing an existing one must not recreate it on another photo.
        if (try has(was, key) and !try has(mine, key)) {
            if (try has(got, key)) return broken("Auto Sync restored a missing mask", key);
            continue;
        }
        // Components merge by ID and can be stored another way up.
        if (!gone and std.mem.endsWith(u8, key, "/components")) continue;
        if (gone != !got.contains(key) or !gone and !eql(value, got.get(key).?)) return broken("Auto Sync missed the mask", key);
    }
    target.masks = result;
}

fn addMasks(a: Allocator, world: *[2]Photo, n: [4]u32) !void {
    const from = n[0] % 2;
    const target = &world[1 - from];
    const added = world[from].masks orelse return;
    var result = target.masks;
    for (0..2) |time| {
        const to = try open(result);
        defer record.sg_masks_release(to);
        const new = try open(added);
        defer record.sg_masks_release(new);
        var out: Handle = null;
        if (masks.sg_masks_add(to, new, &out) != 0) return broken("a preset's masks do not fit", added);
        const next = try closed(a, out);
        if (time == 1 and !eql(next.?, result.?)) return broken("adding masks twice adds them again", next.?);
        result = next;
    }
    const mine = try listed(a, target.masks);
    for ((try changed(a, mine, try listed(a, result))).keys()) |key| if (try has(mine, key)) return broken("adding masks changed one that was there", key);
    target.masks = result;
}

/// The same photo the other way up, so its masks are stored turned.
fn stored(a: Allocator, photo: *Photo, orientation: u32) !void {
    const set = try open(photo.masks orelse return);
    defer record.sg_masks_release(set);
    var out: Handle = null;
    if (masks.sg_masks_stored(set, orientation, &out) != 0) return broken("masks do not turn", photo.masks.?);
    photo.masks = try closed(a, out);
}

fn heal(a: Allocator, photo: *Photo, n: [4]u32) !void {
    const blobs = try a.alloc(spots.Blob, photo.strokes.len);
    for (blobs, photo.strokes) |*blob, bytes| blob.* = .{ .data = bytes.ptr, .len = bytes.len };
    var set: ?*spots.Set = null;
    if (spots.sg_spots_read(photo.spots.ptr, photo.spots.len, blobs.ptr, blobs.len, &set) != 0) return broken("saved repairs do not open", photo.spots);
    defer spots.sg_spots_release(set);
    const old = (try parse(a, photo.spots)).object.get("spots").?.array.items;
    const count = old.len;
    const x = 0.2 + @as(f64, @floatFromInt(n[2] % 61)) / 100;
    const y = 0.2 + @as(f64, @floatFromInt(n[2] / 61 % 59)) / 100;
    const action: u32 = if (count == 0 or n[1] % 2 == 0) 0 else 1 + n[1] / 2 % 2;
    const at = if (action == 0) count else n[3] % count;
    const path = [_]@typeInfo(@typeInfo(@typeInfo(@typeInfo(@TypeOf(&spot.sg_spots_edit)).pointer.child).@"fn".param_types[5].?).optional.child).pointer.child{ .{ .x = x * 96, .y = y * 64 }, .{ .x = x * 96 + 2, .y = y * 64 } };
    const status = spot.sg_spots_edit(set.?, &.{ .width = 96, .height = 64, .settings = null, .orientation = 1 }, action, at, .{
        .pin = .{ .target = .{ .x = x, .y = y }, .source = .{ .x = 1 - x, .y = 1 - y }, .size = 0.02 },
        .feather = 0.5,
        .opacity = @as(f32, @floatFromInt(n[3] % 101)) / 100,
        .clone = n[3] % 2 == 0,
    }, &path, 1 + n[3] / 3 % 2);
    if (status != 0) return;
    const bytes = try a.dupe(u8, set.?.snapshot.bytes);
    const new = (try parse(a, bytes)).object.get("spots").?.array.items;
    const wanted = switch (action) {
        0 => count + 1,
        1 => count,
        else => count - 1,
    };
    if (new.len != wanted) return broken("a repair is missing", bytes);
    for (old, 0..) |spotted, i| if (i != at) {
        if (!eql(try text(a, spotted), try text(a, new[if (action == 2 and i > at) i - 1 else i]))) return broken("a repair step changed another repair", bytes);
    };
    var strokes: std.ArrayList(Text) = .empty;
    for (set.?.paths) |list| for (list) |stroke| try strokes.append(a, try a.dupe(u8, stroke.bytes));
    photo.spots = bytes;
    photo.strokes = strokes.items;
}

fn play(a: Allocator, steps: []const Step) !void {
    var world: [2]Photo = @splat(.{});
    for (steps) |step| {
        const from = step.n[0] % 2;
        switch (step.kind) {
            .control, .sync_control => {
                const path = if (step.n[3] == 0) "white" else controls[step.n[1] % controls.len];
                const next = try turnControl(a, world[from].edits, path, step.n[2]);
                if (step.kind == .control) world[from].edits = next else try syncEdits(a, &world, from, next);
            },
            .glow => world[from].edits = try glowEdit(a, world[from].edits, step.n),
            .sync_glow => try syncEdits(a, &world, from, try glowEdit(a, world[from].edits, step.n)),
            .paste => try paste(a, &world, step.n),
            .preset => try preset(a, &world, step.n),
            .mask => try maskEdit(a, &world, step.n, false),
            .sync_mask => try maskEdit(a, &world, step.n, true),
            .add_masks => {
                if (step.n[1] % 4 == 0) try stored(a, &world[from], 1 + step.n[2] % 8);
                try addMasks(a, &world, step.n);
            },
            .copy => world[1 - from] = world[from],
            .heal => try heal(a, &world[from], step.n),
        }
    }
}

fn fails(arena: *std.heap.ArenaAllocator, steps: []const Step) !bool {
    _ = arena.reset(.retain_capacity);
    play(arena.allocator(), steps) catch |err| {
        if (err != error.Broken) return err;
        return true;
    };
    return false;
}

fn ruleOf(why_text: Text) Text {
    return why_text[0 .. std.mem.indexOfScalar(u8, why_text, ':') orelse why_text.len];
}

extern "c" fn signal(c_int, *const fn (c_int) callconv(.c) void) ?*const anyopaque;
extern "c" fn _exit(c_int) noreturn;
extern "c" fn backtrace([*]?*anyopaque, c_int) c_int;
extern "c" fn backtrace_symbols_fd([*]const ?*anyopaque, c_int, c_int) void;
var running: u64 = 0;
/// Otherwise macOS shows a window about the crash.
fn crashed(number_of: c_int) callconv(.c) void {
    std.debug.print("crashed with signal {d} in sequence {d}\n", .{ number_of, running });
    var stack: [40]?*anyopaque = undefined;
    backtrace_symbols_fd(&stack, backtrace(&stack, stack.len), 2);
    _exit(1);
}

/// About five seconds. AppChecks sequences does the same with the app itself.
const runs = 2000;

fn setting(name: [*:0]const u8, otherwise: u64) !u64 {
    const value = std.c.getenv(name) orelse return otherwise;
    return std.fmt.parseInt(u64, std.mem.span(value), 10);
}

test "generated edits, masks, repairs, presets and Auto Sync change only what they should" {
    for ([_]c_int{ 4, 5, 6, 8, 10, 11 }) |number_of| _ = signal(number_of, crashed);
    const total = try setting("SEQUENCES", runs);
    const first = try setting("SEED", 1);
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var found: std.ArrayList(Text) = .empty;
    defer {
        for (found.items) |rule| std.heap.c_allocator.free(rule);
        found.deinit(std.heap.c_allocator);
    }
    var ran: [std.enums.values(Kind).len]usize = @splat(0);
    var failures: usize = 0;
    for (first..first + total) |seed| {
        running = seed;
        var random = std.Random.DefaultPrng.init(seed);
        var buffer: [24]Step = undefined;
        var steps: []Step = buffer[0 .. 4 + random.random().uintLessThan(usize, 21)];
        // A few kinds of steps and controls at a time meet each other far more often than all of them.
        var pool: [4]Kind = undefined;
        for (&pool) |*kind| kind.* = random.random().enumValue(Kind);
        const kinds = 1 + random.random().uintLessThan(usize, pool.len);
        const near = random.random().int(u16);
        const white = random.random().uintLessThan(u32, 8) == 0;
        for (steps) |*step| {
            step.kind = pool[random.random().uintLessThan(usize, kinds)];
            for (&step.n) |*n| n.* = random.random().int(u32);
            if (step.kind == .control or step.kind == .sync_control) {
                step.n[1] = near + random.random().uintLessThan(u32, 4);
                step.n[3] = @intFromBool(!white);
            }
            ran[@backingInt(step.kind)] += 1;
        }
        if (!try fails(&arena, steps)) continue;
        failures += 1;
        const rule = try std.heap.c_allocator.dupe(u8, ruleOf(reason));
        for (found.items) |known| {
            if (eql(known, rule)) break;
        } else {
            try found.append(std.heap.c_allocator, rule);
            var i = steps.len;
            while (i > 0) {
                i -= 1;
                const removed = steps[i];
                std.mem.copyForwards(Step, steps[i .. steps.len - 1], steps[i + 1 ..]);
                if (try fails(&arena, steps[0 .. steps.len - 1]) and eql(ruleOf(reason), rule)) {
                    steps.len -= 1;
                    i = @min(i + 1, steps.len);
                    continue;
                }
                std.mem.copyBackwards(Step, steps[i + 1 ..], steps[i .. steps.len - 1]);
                steps[i] = removed;
            }
            _ = try fails(&arena, steps);
            std.debug.print("\nSequence {d}. {s}\n", .{ seed, reason });
            for (steps) |step| std.debug.print("  {t} {any}\n", .{ step.kind, step.n });
            continue;
        }
        std.heap.c_allocator.free(rule);
    }
    if (total > runs or failures != 0) std.debug.print("{d} sequences, {d} failed, {d} rules broken, steps {any}\n", .{ total, failures, found.items.len, ran });
    try std.testing.expectEqual(0, failures);
}
