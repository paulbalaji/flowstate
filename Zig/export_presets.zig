const std = @import("std");

// Preserve the complete settings object without a second schema or
// converting sequence numbers through floating point.
const Value = std.json.Value;
const ExportPreset = struct { name: Value, settings: Value };
const PresetChange = struct {
    presets: []const ExportPreset,
    original: ?Value = null,
    name: ?Value = null,
    settings: ?Value = null,
};

fn presetName(value: Value) ![]const u8 {
    if (value != .string or value.string.len == 0) return error.Missing;
    return value.string;
}

// Keep the displayed spelling. Use the system Unicode tables to compare
// NFC names without case, independent of the language of the current Mac.
const CFString = *opaque {};
extern fn CFStringCreateMutable(?*const anyopaque, isize) ?CFString;
extern fn CFStringAppendCString(CFString, [*:0]const u8, u32) void;
extern fn CFStringNormalize(CFString, isize) void;
extern fn CFStringCompare(CFString, CFString, usize) isize;
extern fn CFRelease(CFString) void;

fn normalName(a: std.mem.Allocator, text: []const u8) !CFString {
    if (std.mem.indexOfScalar(u8, text, 0) != null) return error.Missing;
    const utf8 = try a.dupeSentinel(u8, text, 0);
    const name = CFStringCreateMutable(null, 0) orelse return error.OutOfMemory;
    CFStringAppendCString(name, utf8, 0x08000100); // kCFStringEncodingUTF8
    CFStringNormalize(name, 2); // kCFStringNormalizationFormC
    return name;
}

fn sameName(lhs: CFString, rhs: CFString) bool {
    return CFStringCompare(lhs, rhs, 1) == 0; // kCFCompareCaseInsensitive
}

// A save carries settings, a rename carries just the new name, and a
// deletion carries only the original name. Reject collisions before writing.
fn applyPreset(allocator: std.mem.Allocator, change: PresetChange) ![]const ExportPreset {
    const result = try allocator.alloc(ExportPreset, change.presets.len + 1);
    var used: usize = 0;
    var previous: ?Value = null;
    const original = try normalName(allocator, if (change.original) |n| try presetName(n) else "");
    defer CFRelease(original);
    const name = try normalName(allocator, if (change.name) |n| try presetName(n) else "");
    defer CFRelease(name);
    for (change.presets) |preset| {
        const saved = try normalName(allocator, try presetName(preset.name));
        defer CFRelease(saved);
        if (sameName(saved, original)) {
            if (previous != null) return error.Duplicate;
            previous = preset.settings;
            continue;
        }
        if (sameName(name, saved)) return error.Duplicate;
        result[used] = preset;
        used += 1;
    }
    if (change.original != null and previous == null) return error.Missing;
    if (change.name) |title| {
        result[used] = .{ .name = title, .settings = change.settings orelse previous orelse return error.Missing };
        used += 1;
    }
    return result[0..used];
}

pub export fn sg_delivery_presets(input: [*]const u8, len: usize, output: [*]u8, capacity: usize) isize {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const change = std.json.parseFromSliceLeaky(PresetChange, a, input[0..len], .{ .parse_numbers = false }) catch return 0;
    const updated = applyPreset(a, change) catch |err| return if (err == error.Duplicate) -1 else 0;
    const data = std.json.Stringify.valueAlloc(a, updated, .{}) catch return 0;
    if (data.len > capacity) return 0;
    @memcpy(output[0..data.len], data);
    return @intCast(data.len);
}
