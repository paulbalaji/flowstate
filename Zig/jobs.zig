const std = @import("std");
const alloc = std.heap.c_allocator;

const Progress = extern struct {
    total: usize,
    workers: usize,
    pending: usize = 0,
    completed: usize = 0,
    written: usize = 0,
    skipped: usize = 0,
    failed: usize = 0,
    refresh: bool = false,
};

// Size the pool for the widest run that fits in delivery order. The shared
// photo queue still admits each output against what is running at that time.
export fn sg_export_workers(bytes: [*]const u64, count: usize, room: u64) usize {
    var best: usize = 0;
    for (0..count) |first| {
        var left = room;
        for (bytes[first..@min(count, first + 3)], 1..) |charge, width| {
            if (charge > left) break;
            left -= charge;
            best = @max(best, width);
            if (best == 3) return best;
        }
    }
    // A single oversized photo may run alone.
    return if (count == 0) 0 else @max(1, best);
}

test "an expensive export only limits its neighbours" {
    try std.testing.expectEqual(1, sg_export_workers(&.{ 6, 2, 6, 2 }, 4, 5));
    try std.testing.expectEqual(2, sg_export_workers(&.{ 6, 2, 3, 6 }, 4, 5));
    try std.testing.expectEqual(3, sg_export_workers(&.{ 6, 2, 1, 2, 6 }, 5, 5));
    try std.testing.expectEqual(3, sg_export_workers(&.{ 1, 1, 1, 1 }, 4, 5));
}

// A slot always indexes the immutable batch, never the live selection.
// One owner admits work and acknowledges each result in completion order.
export fn sg_queue_next(q: *Progress) isize {
    if (q.pending >= q.workers or q.completed + q.pending == q.total) return -1;
    const slot = q.completed + q.pending;
    q.pending += 1;
    return @intCast(slot);
}

export fn sg_queue_finish(p: *Progress, written: usize, skipped: usize, failed: usize) void {
    std.debug.assert(p.pending != 0);
    p.pending -= 1;
    p.completed += 1;
    p.written += written;
    p.skipped += skipped;
    p.failed += failed;
    p.refresh = written != 0 and (p.written == 1 or p.written % 25 == 0);
}

test "failed imports and overlapping exports never repeat or drop a batch slot" {
    for (1..3) |workers| {
        var q = Progress{ .total = 3, .workers = workers };
        for (0..workers) |i| try std.testing.expect(sg_queue_next(&q) == i);
        try std.testing.expectEqual(-1, sg_queue_next(&q));
        sg_queue_finish(&q, 0, 0, 1);
        try std.testing.expect(sg_queue_next(&q) == workers);
        sg_queue_finish(&q, 1, 0, 0);
        try std.testing.expect(q.refresh);
        if (workers == 1) try std.testing.expectEqual(2, sg_queue_next(&q));
        sg_queue_finish(&q, 0, 1, 0);
        try std.testing.expectEqual(-1, sg_queue_next(&q));
        try std.testing.expect(q.written == 1 and q.failed == 1 and q.skipped == 1 and q.completed == q.total);
    }
}

// Pair only the two selected siblings. The first selected item determines
// numbering even when its partner supplies the rendered image.
const Text = []const u8;
const Span = @import("model.zig").Span;
const Input = extern struct {
    id: Span,
    family: Span,
    camera: Span,
    capture: Span,
    stem: Span,
    folded: Span,
    raw: bool,
    jpeg: bool,

    fn read(input: Input, bytes: [*]const u8, slot: usize) Source {
        return .{
            .slot = slot,
            .id = input.id.read(bytes),
            .family = input.family.read(bytes),
            .camera = input.camera.read(bytes),
            .capture = input.capture.read(bytes),
            .stem = input.stem.read(bytes),
            .folded = input.folded.read(bytes),
            .raw = input.raw,
            .jpeg = input.jpeg,
        };
    }
};

const Source = struct {
    slot: usize,
    id: Text,
    family: Text,
    camera: Text,
    capture: Text,
    stem: Text,
    folded: Text,
    raw: bool,
    jpeg: bool,

    fn relation(raw: Source, jpeg: Source) enum { uncertain, unrelated, confirmed } {
        if (raw.camera.len == 0 or jpeg.camera.len == 0 or raw.capture.len == 0 or jpeg.capture.len == 0) return .uncertain;
        if (!std.mem.eql(u8, raw.camera, jpeg.camera) or !std.mem.eql(u8, raw.capture, jpeg.capture)) return .unrelated;
        return .confirmed;
    }
};

const Batch = extern struct {
    prefix: Span,
    first: i64,
    padded: bool,
    jpeg: bool,
    both: bool,
};

const Counts = extern struct {
    groups: usize = 0,
    files: usize = 0,
};

const Delivery = struct {
    source: usize,
    jpeg: ?usize = null,
    raw: ?usize = null,
    raw_sibling: bool = false,
    name: Text = "",
};

const Family = struct {
    count: usize = 0,
    raw: ?Source = null,
    other_raws: std.ArrayList(Source) = .empty,
    jpeg: ?Source = null,

    fn pair(self: Family) ?struct { raw: Source, jpeg: Source, confirmed: bool } {
        if (self.count != 2) return null;
        const raw = self.raw orelse return null;
        const jpeg = self.jpeg orelse return null;
        const relation = raw.relation(jpeg);
        if (relation == .unrelated) return null;
        return .{ .raw = raw, .jpeg = jpeg, .confirmed = relation == .confirmed };
    }

    fn hasPotentialRaw(self: Family, jpeg: Source) bool {
        const raw = self.raw orelse return false;
        if (raw.relation(jpeg) != .unrelated) return true;
        for (self.other_raws.items) |other| {
            if (other.relation(jpeg) != .unrelated) return true;
        }
        return false;
    }
};
const Families = std.StringHashMapUnmanaged(Family);

fn deliveryFamilies(a: std.mem.Allocator, bytes: [*]const u8, photos: []const Input) !Families {
    var families: Families = .empty;
    for (photos, 0..) |input, slot| {
        const p = input.read(bytes, slot);
        const entry = try families.getOrPut(a, p.family);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const group = entry.value_ptr;
        group.count += 1;
        if (p.raw) {
            if (group.raw == null) group.raw = p else try group.other_raws.append(a, p);
        }
        if (p.jpeg) group.jpeg = p;
    }
    return families;
}

export fn sg_delivery_pairs(bytes: [*]const u8, photos: [*]const Input, count: usize, partners: [*]isize) bool {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const families = deliveryFamilies(arena.allocator(), bytes, photos[0..count]) catch return false;
    @memset(partners[0..count], -1);
    var groups = families.valueIterator();
    while (groups.next()) |group| {
        if (group.pair()) |pair| {
            if (pair.confirmed) partners[pair.raw.slot] = @intCast(pair.jpeg.slot);
        }
    }
    return true;
}

fn plan(bytes: [*]const u8, photos: []const Input, batch: Batch, example: ?*Counts) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = batch.prefix.read(bytes);
    if (example) |counts| counts.* = .{};
    const families = try deliveryFamilies(a, bytes, photos);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var names: std.StringHashMapUnmanaged(usize) = .empty;
    var candidate: std.ArrayList(u8) = .empty;
    var result: std.ArrayList(Delivery) = .empty;
    var index: usize = 0;
    for (photos, 0..) |input, slot| {
        const p = input.read(bytes, slot);
        if ((try seen.getOrPut(a, p.id)).found_existing) continue;
        var item = Delivery{ .source = slot, .jpeg = if (batch.jpeg) slot else null, .raw = if (p.raw) slot else null };
        const group = families.get(p.family).?;
        const pair = group.pair();
        // A same-named RAW may still belong to the JPEG when metadata is missing or the family is ambiguous.
        item.raw_sibling = batch.both and p.jpeg and group.hasPotentialRaw(p);
        if (pair) |siblings| {
            if (siblings.confirmed) {
                item.raw = siblings.raw.slot;
                if (batch.jpeg) item.jpeg = siblings.jpeg.slot;
                try seen.put(a, siblings.raw.id, {});
                try seen.put(a, siblings.jpeg.id, {});
            }
        }
        // Later siblings still affect pairing and the last valid sequence number.
        // Only the first two output groups need stems for the dialogue.
        if (example) |counts| {
            if (!batch.jpeg and item.raw == null) continue;
            counts.groups += 1;
            const shown = counts.files;
            counts.files += if (batch.both and item.raw != null) @as(usize, 2) else 1;
            if (shown >= 2) continue;
            if (shown == 1 and batch.both) item.raw = null;
        }
        if (batch.jpeg or item.raw != null) {
            if (prefix.len != 0) {
                var digits: [19]u8 = undefined;
                const n = @import("delivery.zig").sequence(batch.first, index, batch.padded, &digits, digits.len);
                if (n == 0) return error.Sequence;
                item.name = try std.mem.concat(a, u8, &.{ prefix, "-", digits[0..n] });
            } else {
                // Every reserved name can also be a later source stem.
                const entry = try names.getOrPut(a, p.folded);
                if (!entry.found_existing) {
                    entry.value_ptr.* = 2;
                    item.name = p.stem;
                } else {
                    while (true) {
                        const suffix = entry.value_ptr.*;
                        entry.value_ptr.* += 1;
                        candidate.clearRetainingCapacity();
                        try candidate.print(a, "{s}-{d}", .{ p.folded, suffix });
                        if (names.contains(candidate.items)) continue;
                        try names.put(a, try a.dupe(u8, candidate.items), 2);
                        item.name = try std.fmt.allocPrint(a, "{s}-{d}", .{ p.stem, suffix });
                        break;
                    }
                }
            }
            index += 1;
        }
        try result.append(a, item);
    }
    return std.json.Stringify.valueAlloc(alloc, result.items, .{});
}

export fn sg_delivery_plan(data: [*]const u8, photos: [*]const Input, count: usize, batch: Batch, example: ?*Counts, size: *usize) ?[*]u8 {
    const output = plan(data, photos[0..count], batch, example) catch |err| {
        size.* = if (err == error.Sequence) 1 else 0;
        return null;
    };
    size.* = output.len;
    return output.ptr;
}

// Reserve existing names before numbering repeated card families.
fn cardNames(bytes: [*]const u8, stems: []const Span, occupied: []const Span, counters: []usize) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var next: std.StringHashMapUnmanaged(usize) = .empty;
    for (occupied) |name| try used.put(a, name.read(bytes), {});
    for (stems) |name| try next.put(a, name.read(bytes), 1);
    for (stems, counters) |name, *counter| {
        const stem = name.read(bytes);
        const suffix = next.getPtr(stem).?;
        while (true) : (suffix.* += 1) {
            const key = if (suffix.* == 1) stem else try std.fmt.allocPrint(a, "{s}-{d}", .{ stem, suffix.* });
            if (suffix.* > 1 and next.contains(key)) continue;
            if (!(try used.getOrPut(a, key)).found_existing) break;
        }
        counter.* = suffix.*;
        suffix.* += 1;
    }
}

export fn sg_card_names(bytes: [*]const u8, stems: [*]const Span, count: usize, occupied: [*]const Span, taken: usize, counters: [*]usize) bool {
    cardNames(bytes, stems[0..count], occupied[0..taken], counters[0..count]) catch return false;
    return true;
}

test "a repeated counter skips existing families and another family's actual name" {
    const bytes = "img-2img-3";
    const stem = Span{ .start = 0, .length = 3 };
    const stems = [_]Span{ stem, stem, .{ .start = 0, .length = 5 }, stem };
    var counts: [stems.len]usize = undefined;
    try cardNames(bytes, &stems, &.{.{ .start = 5, .length = 5 }}, &counts);
    try std.testing.expectEqualSlices(usize, &.{ 1, 4, 1, 5 }, &counts);
}

test "delivery pairs known siblings and reports JPEGs with a known different RAW" {
    const camera = Span{ .start = 2, .length = 4 };
    const capture = Span{ .start = 6, .length = 19 };
    const other_camera = Span{ .start = 37, .length = 4 };
    const other_capture = Span{ .start = 41, .length = 19 };
    const missing = Span{ .start = 0, .length = 0 };
    const raw = Input{
        .id = .{ .start = 0, .length = 1 },
        .family = .{ .start = 25, .length = 6 },
        .camera = camera,
        .capture = capture,
        .stem = .{ .start = 25, .length = 6 },
        .folded = .{ .start = 31, .length = 6 },
        .raw = true,
        .jpeg = false,
    };
    var jpeg = raw;
    jpeg.id.start = 1;
    jpeg.raw = false;
    jpeg.jpeg = true;
    const batch = Batch{ .prefix = missing, .first = 1, .padded = true, .jpeg = true, .both = true };
    const cases = [_]struct { camera: Span, capture: Span, matched: bool = false, uncertain: bool = false, matches_second_raw: bool = false }{
        .{ .camera = camera, .capture = capture, .matched = true },
        .{ .camera = other_camera, .capture = capture, .matches_second_raw = true },
        .{ .camera = camera, .capture = other_capture },
        .{ .camera = missing, .capture = missing, .uncertain = true },
        .{ .camera = missing, .capture = other_capture, .uncertain = true },
        .{ .camera = other_camera, .capture = missing, .uncertain = true },
    };
    var tiff = jpeg;
    tiff.id = .{ .start = 25, .length = 1 };
    tiff.jpeg = false;
    var second_raw = raw;
    second_raw.id = .{ .start = 27, .length = 1 };
    second_raw.camera = other_camera;
    for (cases) |fields| {
        jpeg.camera = fields.camera;
        jpeg.capture = fields.capture;
        const output = try plan("abBody2027:01:02 00:00:00SamplesampleElse2027:01:02 00:00:01", &.{ raw, jpeg }, batch, null);
        defer alloc.free(output);
        const deliveries = try std.json.parseFromSlice([]Delivery, std.testing.allocator, output, .{});
        defer deliveries.deinit();
        errdefer std.debug.print("JPEG delivery: {s}\n", .{output});
        if (fields.matched) {
            try std.testing.expectEqual(1, deliveries.value.len);
            try std.testing.expectEqual(@as(?usize, 1), deliveries.value[0].jpeg);
        } else {
            try std.testing.expectEqual(2, deliveries.value.len);
            try std.testing.expectEqualStrings("Sample", deliveries.value[0].name);
            try std.testing.expectEqualStrings("Sample-2", deliveries.value[1].name);
            try std.testing.expectEqual(fields.uncertain, deliveries.value[1].raw_sibling);
        }
        for ([_]Input{ tiff, second_raw }) |third| {
            const with_third = try plan("abBody2027:01:02 00:00:00SamplesampleElse2027:01:02 00:00:01", &.{ raw, jpeg, third }, batch, null);
            defer alloc.free(with_third);
            const separate = try std.json.parseFromSlice([]Delivery, std.testing.allocator, with_third, .{});
            defer separate.deinit();
            errdefer std.debug.print("JPEG delivery with a third file: {s}\n", .{with_third});
            try std.testing.expectEqual(3, separate.value.len);
            try std.testing.expectEqual(fields.matched or fields.uncertain or (third.raw and fields.matches_second_raw), separate.value[1].raw_sibling);
        }
    }
}
