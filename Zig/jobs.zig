// A queue owns immutable source identities, never indices into a live selection.
// The native executor takes one item and acknowledges it after publication.
const std = @import("std");
const alloc = std.heap.c_allocator;

const Progress = extern struct {
    total: usize = 0,
    completed: usize = 0,
    written: usize = 0,
    skipped: usize = 0,
    failed: usize = 0,
    refresh: bool = false,
};

const Queue = struct {
    data: []u8,
    cursor: usize = 0,
    pending: bool = false,
    progress: Progress,
};

export fn sg_queue_create(data: [*]const u8, size: usize) ?*Queue {
    const bytes = data[0..size];
    if (size > 0 and bytes[size - 1] != 0) return null;
    const q = alloc.create(Queue) catch return null;
    q.* = .{
        .data = alloc.dupe(u8, bytes) catch {
            alloc.destroy(q);
            return null;
        },
        .progress = .{ .total = std.mem.countScalar(u8, bytes, 0) },
    };
    return q;
}

export fn sg_queue_destroy(q: *Queue) void {
    alloc.free(q.data);
    alloc.destroy(q);
}

export fn sg_queue_next(q: *Queue) ?[*:0]const u8 {
    if (q.pending or q.cursor == q.data.len) return null;
    const key: [*:0]const u8 = @ptrCast(q.data.ptr + q.cursor);
    q.cursor += std.mem.len(key) + 1;
    q.pending = true;
    return key;
}

export fn sg_queue_finish(q: *Queue, written: usize, skipped: usize, failed: usize) Progress {
    std.debug.assert(q.pending);
    q.pending = false;
    const p = &q.progress;
    p.completed += 1;
    p.written += written;
    p.skipped += skipped;
    p.failed += failed;
    p.refresh = written != 0 and (p.written == 1 or p.written % 25 == 0);
    return p.*;
}

test "a failed import leaves the next source runnable and does not count as a saved photo" {
    const keys = "first\x00second\x00";
    const q = sg_queue_create(keys, keys.len).?;
    defer sg_queue_destroy(q);
    try std.testing.expectEqualStrings("first", std.mem.span(sg_queue_next(q).?));
    try std.testing.expect(sg_queue_next(q) == null);
    _ = sg_queue_finish(q, 0, 0, 1);
    try std.testing.expectEqualStrings("second", std.mem.span(sg_queue_next(q).?));
    const result = sg_queue_finish(q, 1, 0, 0);
    try std.testing.expect(result.written == 1 and result.failed == 1 and result.refresh and result.completed == result.total);
    try std.testing.expect(sg_queue_next(q) == null);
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
};

const Batch = extern struct {
    prefix: Span,
    first: i64,
    padded: bool,
    jpeg: bool,
};

const Delivery = struct {
    source: usize,
    jpeg: ?usize = null,
    raw: ?usize = null,
    name: Text = "",
};

fn compatible(x: Text, y: Text) bool {
    return x.len == 0 or y.len == 0 or std.mem.eql(u8, x, y);
}

fn plan(bytes: [*]const u8, photos: []const Input, batch: Batch) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = batch.prefix.read(bytes);
    const Family = struct { count: usize = 0, raw: ?Source = null, jpeg: ?Source = null };
    var families: std.StringHashMapUnmanaged(Family) = .empty;
    for (photos, 0..) |input, slot| {
        const p = input.read(bytes, slot);
        const entry = try families.getOrPut(a, p.family);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const group = entry.value_ptr;
        group.count += 1;
        if (p.raw) group.raw = p;
        if (p.jpeg) group.jpeg = p;
    }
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
        if (group.count == 2 and group.raw != null and group.jpeg != null) {
            const raw = group.raw.?;
            const jpeg = group.jpeg.?;
            if (compatible(raw.camera, jpeg.camera) and compatible(raw.capture, jpeg.capture)) {
                item.raw = raw.slot;
                if (batch.jpeg) item.jpeg = jpeg.slot;
                try seen.put(a, raw.id, {});
                try seen.put(a, jpeg.id, {});
            }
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

export fn sg_delivery_plan(data: [*]const u8, photos: [*]const Input, count: usize, batch: Batch, size: *usize) ?[*]u8 {
    const output = plan(data, photos[0..count], batch) catch |err| {
        size.* = if (err == error.Sequence) 1 else 0;
        return null;
    };
    size.* = output.len;
    return output.ptr;
}

// Swift supplies one stem per family in selection order, after matching
// existing copies by content. Keep the next free number per base stem.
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
