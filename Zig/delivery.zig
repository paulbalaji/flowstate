const std = @import("std");

pub export fn sg_delivery_sequence(start: i64, index: usize, padded: bool, output: ?[*]u8, capacity: usize) usize {
    const out = output orelse return 0;
    if (start < 1) return 0;
    const first: u64 = @intCast(start);
    if (index > std.math.maxInt(i64) - first) return 0;
    const value = first + @as(u64, index);

    // Stage the longest possible sequence so a short buffer stays untouched.
    var bytes: [19]u8 = undefined;
    const digits = if (padded)
        std.fmt.bufPrint(&bytes, "{d:0>4}", .{value}) catch return 0
    else
        std.fmt.bufPrint(&bytes, "{d}", .{value}) catch return 0;
    if (digits.len > capacity) return 0;
    @memcpy(out[0..digits.len], digits);
    return digits.len;
}

pub export fn sg_delivery_bytes(kilobytes: i64) i64 {
    if (kilobytes < 1 or kilobytes > std.math.maxInt(i64) / 1000) return 0;
    return kilobytes * 1000;
}

pub const JpegSearch = extern struct {
    low: u8,
    high: u8,
    current: u8,
};

fn quality(percent: u8) f64 {
    return @as(f64, @floatFromInt(percent)) / 100;
}

pub export fn sg_jpeg_begin(search: ?*JpegSearch, ceiling: f64) f64 {
    const s = search orelse return 0;
    if (!(ceiling >= 0.10 and ceiling <= 1)) return 0;
    // Compare on the encoder's grid. ceil(0.55 * 100) can be 56, causing
    // a redundant probe at the same quality after the first miss.
    const nearest: u8 = @intFromFloat(@round(ceiling * 100));
    const high = if (quality(nearest) < ceiling) nearest + 1 else nearest;
    s.* = .{ .low = 10, .high = high, .current = high };
    return ceiling;
}

pub export fn sg_jpeg_next(search: ?*JpegSearch, fits: bool) f64 {
    const s = search orelse return 0;
    if (s.low < 10 or s.high > 100 or s.current < s.low or s.current > s.high) return 0;
    if (fits) s.low = s.current + 1 else s.high = s.current - 1;
    if (s.low > s.high) return 0;
    s.current = (s.low + s.high) / 2;
    return quality(s.current);
}

test "sequences start at the requested number and padding never truncates" {
    var out: [20]u8 = @splat('!');
    try std.testing.expectEqual(4, sg_delivery_sequence(1, 0, true, &out, 4));
    try std.testing.expectEqualStrings("0001!", out[0..5]);
    try std.testing.expectEqual(2, sg_delivery_sequence(9, 1, false, &out, 2));
    try std.testing.expectEqualStrings("10", out[0..2]);
    try std.testing.expectEqual(5, sg_delivery_sequence(9999, 1, true, &out, out.len));
    try std.testing.expectEqualStrings("10000", out[0..5]);
    try std.testing.expectEqual(19, sg_delivery_sequence(std.math.maxInt(i64) - 1, 1, true, &out, 19));
    try std.testing.expectEqualStrings("9223372036854775807!", &out);
}

test "invalid, overflowing and undersized sequences write nothing" {
    const expected: [19]u8 = @splat('!');
    var out = expected;
    try std.testing.expectEqual(0, sg_delivery_sequence(1, 0, false, null, 19));
    try std.testing.expectEqual(0, sg_delivery_sequence(0, 1, false, &out, 19));
    try std.testing.expectEqual(0, sg_delivery_sequence(-1, 2, true, &out, 19));
    try std.testing.expectEqual(0, sg_delivery_sequence(std.math.maxInt(i64), 1, false, &out, 19));
    try std.testing.expectEqual(0, sg_delivery_sequence(1, std.math.maxInt(usize), false, &out, 19));
    try std.testing.expectEqual(0, sg_delivery_sequence(1, 0, true, &out, 3));
    try std.testing.expectEqual(0, sg_delivery_sequence(1, 0, false, &out, 0));
    try std.testing.expectEqualStrings(&expected, &out);
}

test "decimal JPEG budgets reject zero, negative values and overflow" {
    const largest = std.math.maxInt(i64) / 1000;
    try std.testing.expectEqual(1000, sg_delivery_bytes(1));
    try std.testing.expectEqual(largest * 1000, sg_delivery_bytes(largest));
    for ([_]i64{ std.math.minInt(i64), -1, 0, largest + 1, std.math.maxInt(i64) }) |kb| {
        try std.testing.expectEqual(0, sg_delivery_bytes(kb));
    }
}

test "JPEG quality probes stay bounded and find the best fit for monotone sizes" {
    for (100..1001) |tenths| {
        const ceiling = @as(f64, @floatFromInt(tenths)) / 1000;
        for (9..101) |cutoff| {
            const limit = quality(@intCast(cutoff));
            var search: JpegSearch = undefined;
            var probe = sg_jpeg_begin(&search, ceiling);
            try std.testing.expectEqual(ceiling, probe);
            var count: usize = 0;
            var best: f64 = 0;
            var missed: f64 = 2;
            while (probe != 0) {
                count += 1;
                try std.testing.expect(count <= 8 and probe >= 0.10 and probe > best and probe < missed);
                if (probe <= limit) best = probe else missed = probe;
                probe = sg_jpeg_next(&search, probe <= limit);
            }
            if (ceiling <= limit) try std.testing.expectEqual(1, count);
            try std.testing.expectEqual(if (cutoff < 10) 0 else @min(ceiling, limit), best);
            try std.testing.expectEqual(0, sg_jpeg_next(&search, false));
        }
    }
}

test "JPEG search ignores invalid ceilings and uninitialised calls" {
    var search = std.mem.zeroes(JpegSearch);
    for ([_]f64{ 0, 0.099, 1.001, std.math.inf(f64), std.math.nan(f64) }) |ceiling| {
        try std.testing.expectEqual(0, sg_jpeg_begin(&search, ceiling));
    }
    try std.testing.expectEqual(0, sg_jpeg_begin(null, 0.92));
    try std.testing.expectEqual(0, sg_jpeg_next(null, true));
    try std.testing.expectEqual(0, sg_jpeg_next(&search, false));
}

// Catalogue keywords are flat. One field edits the shared set, leaving
// individual photos' other keywords intact in a mixed selection.
pub export fn sg_delivery_keywords(existing: [*:0]const u8, shared: [*:0]const u8, edited: [*:0]const u8, out: [*]u8) usize {
    var used: usize = 0;
    for ([_][]const u8{ std.mem.span(existing), std.mem.span(edited) }, 0..) |list, index| {
        var parts = std.mem.splitScalar(u8, list, ',');
        while (parts.next()) |part| {
            const word = std.mem.trim(u8, part, " \t\n\r");
            if (word.len == 0 or (index == 0 and containsKeyword(std.mem.span(shared), word)) or
                containsKeyword(out[0..used], word)) continue;
            if (used != 0) {
                out[used] = ',';
                used += 1;
            }
            @memcpy(out[used..][0..word.len], word);
            used += word.len;
        }
    }
    return used;
}

fn containsKeyword(list: []const u8, word: []const u8) bool {
    var parts = std.mem.splitScalar(u8, list, ',');
    while (parts.next()) |part| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, part, " \t\n\r"), word)) return true;
    }
    return false;
}

test "editing shared keywords drops only the removed shared terms" {
    var buf: [100]u8 = undefined;
    const len = sg_delivery_keywords("Lake,Blue,Sky", "Lake,Sky", " lake, BLUE,,Ice ", &buf);
    try std.testing.expectEqualStrings("Blue,lake,Ice", buf[0..len]);
}

// The host supplies filesystem facts. Only an ordinary, single-link file
// outside the catalogue may be replaced, and only after confirmation.
pub export fn sg_delivery_conflict(number: bool, replace: bool, exists: bool, original: bool, single_file: bool) c_int {
    if (!exists and !original) return 0;
    if (number) return 1;
    if (original) return 2;
    if (!replace) return 3;
    return if (single_file) 4 else 5;
}

pub export fn sg_delivery_number(stem: [*:0]const u8, number: usize, out: [*]u8, capacity: usize) usize {
    return (std.fmt.bufPrint(out[0..capacity], "{s}-{d}", .{ std.mem.span(stem), number }) catch return 0).len;
}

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
    const utf8 = try a.dupeZ(u8, text);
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

// A full RAW render can already occupy most of the export memory budget.
// Overlap only smaller JPEG deliveries, never two large renders or TIFFs.
pub export fn sg_delivery_workers(jpeg: bool, edge: usize, pixels: usize) usize {
    return if (jpeg and edge > 0 and edge <= 3000 and pixels <= 37_000_000) 2 else 1;
}

// The sole completion point for a published file. The source is the actual
// render choice after resolving a JPEG and RAW pair. Keep the edit and export
// snapshots here, independent of changes made since the batch started.
pub export fn sg_delivery_finish(photo_id: [*:0]const u8, edits: [*:0]const u8, settings: [*:0]const u8, path: [*:0]const u8, original: bool, bytes: [*]const u8, count: usize, fingerprint: *[32]u8) bool {
    std.debug.assert(photo_id[0] != 0 and edits[0] == '{' and settings[0] == '{');
    std.crypto.hash.sha2.Sha256.hash(bytes[0..count], fingerprint, .{});
    // Only finished, rendered JPEGs may go to the post-processor.
    return !original and std.mem.endsWith(u8, std.mem.span(path), ".jpg") and
        count >= 2 and bytes[0] == 0xff and bytes[1] == 0xd8;
}
