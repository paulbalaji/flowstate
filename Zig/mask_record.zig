//! Bounded, versioned value snapshots for saved edits. Never persist planes.
const std = @import("std");
const m = @import("masks.zig");
const pages = std.heap.page_allocator;
const Str = []const u8;
const Record = struct {
    version: u32,
    orientation: u8 = 1,
    masks: []const m.Mask,
};

pub fn version(masks: []const m.Mask) u32 {
    for (masks) |mask| if (mask.limit != null) return 2;
    return 1;
}

fn ids(a: std.mem.Allocator, items: anytype) !void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (items) |item| {
        if (item.id.len == 0 or item.id.len > 128 or (try seen.getOrPut(a, item.id)).found_existing) return error.InvalidMask;
    }
}

const Snapshot = @import("edit_snapshot.zig");
fn parse(a: std.mem.Allocator, snapshot: Snapshot) !Record {
    try snapshot.checkVersion(a, 2);
    const bytes = snapshot.bytes;
    const record = try std.json.parseFromSliceLeaky(Record, a, bytes, .{ .allocate = .alloc_always });
    if (record.orientation < 1 or record.orientation > 8) return error.InvalidMask;
    if (record.version < version(record.masks)) return error.InvalidMask;
    try ids(a, record.masks);
    for (record.masks) |mask| {
        try ids(a, mask.components);
        for (mask.components) |part| if (part.shape == .group) try ids(a, part.shape.group);
    }
    return record;
}

pub export fn sg_masks_read(bytes: ?[*]const u8, len: usize, out: ?*?*m.Set) c_int {
    const slot = out orelse return 1;
    slot.* = null;
    const data = bytes orelse return 1;
    const snapshot = Snapshot.read(data, len) catch |err| return if (err == error.OutOfMemory) 4 else 2;
    defer if (slot.* == null) snapshot.deinit();
    var arena = std.heap.ArenaAllocator.init(pages);
    defer if (slot.* == null) arena.deinit();
    const record = parse(arena.allocator(), snapshot) catch |err| return switch (err) {
        error.UnknownVersion => {
            const handle = pages.create(m.Set) catch return 4;
            handle.* = .{ .owner = arena, .masks = &.{}, .locked = true, .snapshot = snapshot };
            slot.* = handle;
            return 3;
        },
        error.OutOfMemory => 4,
        else => 2,
    };
    var set = m.Set.init(record.masks) catch return 2;
    set.orientation = record.orientation;
    set.owner = arena;
    set.snapshot = snapshot;
    const handle = pages.create(m.Set) catch return 4;
    handle.* = set;
    slot.* = handle;
    return 0;
}

pub export fn sg_masks_json(ptr: ?*m.Set, len: ?*usize) ?[*]const u8 {
    const set = ptr orelse return null;
    if (set.snapshot.bytes.len == 0) {
        set.snapshot.replace(Record{ .version = version(set.masks), .orientation = set.orientation, .masks = set.masks }) catch return null;
    }
    return set.snapshot.json(len);
}

/// A frame with Noise belongs to these masks and to no others.
pub export fn sg_masks_noise(ptr: ?*const m.Set, amount: f32) u64 {
    const set = ptr orelse return 0;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var hash = std.hash.Wyhash.init(set.orientation);
    var any = false;
    for (set.masks) |mask| {
        if (!mask.active() or mask.edits.noise == 0) continue;
        // A mask can take away only what the photo or another mask adds.
        any = any or amount > 0 or mask.edits.noise > 0;
        var only = mask;
        only.id = "";
        only.name = "";
        only.edits = .{ .noise = mask.edits.noise };
        // Out of memory only means one mix more.
        hash.update(std.json.Stringify.valueAlloc(arena.allocator(), only, .{}) catch return Snapshot.revision() | 1);
    }
    return if (any) hash.final() | 1 else 0;
}

pub export fn sg_masks_prepare(ptr: ?*m.Set, previous: ?*const m.Set, w: usize, h: usize) c_int {
    const set = ptr orelse return 1;
    if (previous == set) return 2;
    set.prepare(w, h, previous) catch |err| return switch (err) {
        error.UnknownVersion => 3,
        error.OutOfMemory => 4,
        else => 2,
    };
    return 0;
}

pub export fn sg_masks_release(ptr: ?*m.Set) void {
    const set = ptr orelse return;
    set.deinit();
    pages.destroy(set);
}

comptime {
    _ = @import("mask_handles.zig");
}

test "mask snapshots protect newer edits, reuse stable layers and invert twice without a seam" {
    const future = "{\"version\":3,\"future\":42}";
    var old: ?*m.Set = null;
    try std.testing.expectEqual(3, sg_masks_read(future, future.len, &old));
    defer sg_masks_release(old);
    try std.testing.expectEqual(3, sg_masks_prepare(old, null, 51, 8));
    var len: usize = 0;
    const untouched = sg_masks_json(old, &len).?;
    try std.testing.expectEqualSlices(u8, future, untouched[0..len]);
    const raw =
        \\{"version":1,"masks":[{"id":"a","name":"Roof","invert":true,"edits":{"exposure":1},"components":[
        \\{"id":"g","combine":"subtract","invert":true,"shape":{"group":[{"id":"base","shape":{"linear":{"start":[0,0],"end":[1,0]}}}]}}]}]}
    ;
    var bytes = raw.*;
    var first: ?*m.Set = null;
    try std.testing.expectEqual(0, sg_masks_read(&bytes, bytes.len, &first));
    defer sg_masks_release(first);
    @memset(&bytes, 0);
    const snapshot = sg_masks_json(first, &len).?;
    var second: ?*m.Set = null;
    try std.testing.expectEqual(0, sg_masks_read(snapshot, len, &second));
    defer sg_masks_release(second);
    const w = 513;
    const h = 283;
    try std.testing.expectEqual(0, sg_masks_prepare(first, null, w, h));
    try std.testing.expectEqual(0, sg_masks_prepare(second, first, w, h));
    const layer = second.?.frame.layers[0];
    var serial = layer.plane;
    serial.weights = try std.testing.allocator.alloc(u16, w * h);
    defer std.testing.allocator.free(serial.weights);
    @import("develop.zig").strips(&serial, h, 1, m.Plane.rows);
    try std.testing.expectEqualSlices(u16, serial.weights, layer.plane.weights);
    for (0..h) |y| {
        try std.testing.expectApproxEqAbs(@as(f32, 0.4375), layer.coverage(y * w + w / 2), 0.000016);
        try std.testing.expect(layer.coverage(y * w) > 0.999 and layer.coverage(y * w + w - 1) < 0.001);
    }
}

test "disabled short gradient cannot block export" {
    const raw =
        \\{"version":1,"masks":[{"id":"a","enabled":false,"edits":{"exposure":1},"components":[{"id":"g","shape":{"linear":{"start":[0,0],"end":[1e-9,0]}}}]}]}
    ;
    var set: ?*m.Set = null;
    try std.testing.expectEqual(0, sg_masks_read(raw, raw.len, &set));
    defer sg_masks_release(set);
    var pixel = [_]f32{ 0.25, 0.5, 1 };
    const before = pixel;
    try std.testing.expectEqual(0, @import("develop.zig").sg_develop(&pixel, 3, 1, 1, 1, &.{ .masks = set }));
    try std.testing.expectEqual(before, pixel);
}

test "compact mask near the limit remains readable after saving" {
    const prefix =
        \\{"version":1,"masks":[{"id":"a","components":[],"name":"
    ;
    const suffix = "\"}]}";
    const raw = try std.testing.allocator.alloc(u8, 8 << 20);
    defer std.testing.allocator.free(raw);
    @memset(raw, 'x');
    @memcpy(raw[0..prefix.len], prefix);
    @memcpy(raw[raw.len - suffix.len ..], suffix);
    var set: ?*m.Set = null;
    try std.testing.expectEqual(0, sg_masks_read(raw.ptr, raw.len, &set));
    defer sg_masks_release(set);
    var n: usize = 0;
    const saved = sg_masks_json(set, &n).?;
    var reopened: ?*m.Set = null;
    try std.testing.expectEqual(0, sg_masks_read(saved, n, &reopened));
    defer sg_masks_release(reopened);
    try std.testing.expectEqual(raw.len - prefix.len - suffix.len, reopened.?.masks[0].name.len);
}

test "a mask with a limit stays locked on older readers, never applied everywhere" {
    const raw =
        \\{"version":2,"masks":[{"id":"a","limit":{"low":25,"high":75},"components":[]}]}
    ;
    var set: ?*m.Set = null;
    defer sg_masks_release(set);
    try std.testing.expectEqual(0, sg_masks_read(raw, raw.len, &set));
    const crossed =
        \\{"version":2,"masks":[{"id":"a","limit":{"low":90,"high":20},"components":[]}]}
    ;
    var invalid: ?*m.Set = null;
    defer sg_masks_release(invalid);
    try std.testing.expectEqual(2, sg_masks_read(crossed, crossed.len, &invalid));
}
