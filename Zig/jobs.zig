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
