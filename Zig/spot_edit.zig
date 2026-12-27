//! Apply one edit to a private handle. The caller publishes a snapshot only
//! after the entire edit, including an automatic source choice, succeeds.
const std = @import("std");
const r = @import("spot_record.zig");
const h = @import("spot_handles.zig");
const patch = @import("spot_patch.zig");
const shared = @import("edit_view.zig");
const View = shared.View;
const P = shared.P;
const Repair = extern struct { pin: h.Pin, feather: f32, opacity: f32, clone: bool };
const Action = enum(u32) { add, update, delete, fit };

pub export fn sg_spots_count(set: *const r.Set) usize {
    return set.record.spots.len;
}

pub export fn sg_spots_item(set: *const r.Set, index: usize, out: *Repair) bool {
    if (index >= set.record.spots.len) return false;
    const s = set.record.spots[index];
    out.* = .{
        .pin = .{ .target = P.point(s.target), .source = P.point(s.source orelse s.target), .size = s.size },
        .feather = s.feather,
        .opacity = s.opacity,
        .clone = s.mode == .clone,
    };
    return true;
}

pub export fn sg_spots_pick(set: *const r.Set, view: *const View, at: P, tolerance: f64, selected: usize, index: *usize) c_int {
    var best = tolerance * tolerance;
    var action: c_int = -1;
    for (0..set.record.spots.len) |i| {
        var item: Repair = undefined;
        if (!sg_spots_item(set, i, &item)) continue;
        const handle = h.hit(view, &item.pin, at, &best, selected == i);
        if (handle > 0) {
            index.* = i;
            action = handle;
        }
    }
    return action;
}

fn append(set: *r.Set, view: View, path: []const P, item: Repair) !void {
    const a = set.owner.allocator();
    const map = try shared.Map.init(view);
    const offsets = try a.alloc(r.Point, path.len);
    var target: @Vector(2, f64) = undefined;
    for (path, offsets, 0..) |point, *offset, i| {
        const p = (map.photo(point.vec(), false) orelse return error.Outside) / map.aspect;
        if (!r.validPoint(p)) return error.Outside;
        if (i == 0) target = p;
        offset.* = p - target;
    }
    const n = set.record.spots.len;
    const spots = try a.alloc(r.Spot, n + 1);
    const paths = try a.alloc([]const r.Path, n + 1);
    @memcpy(spots[0..n], set.record.spots);
    @memcpy(paths[0..n], set.paths);
    var suffix = n;
    const id = while (true) : (suffix += 1) {
        const name = try std.fmt.allocPrint(a, "repair-{d}", .{suffix});
        for (set.record.spots) |s| {
            if (std.mem.eql(u8, name, s.id)) break;
        } else break name;
    };
    spots[n] = .{
        .id = id,
        .mode = if (item.clone) .clone else .heal,
        .target = target,
        .size = item.pin.size,
        .opacity = item.opacity,
        .feather = item.feather,
    };
    paths[n] = &.{};
    if (offsets.len > 1) {
        const stroke = r.Stroke{ .points = offsets };
        const bytes = try std.json.Stringify.valueAlloc(a, stroke, .{});
        var remaining: usize = 64 << 20;
        var blobs: usize = 0;
        for (set.paths) |list| for (list) |entry| {
            remaining -|= entry.bytes.len;
            blobs += 1;
        };
        if (bytes.len > remaining or blobs >= 65536) return error.InvalidSpot;
        const one = try a.alloc(r.Path, 1);
        one[0] = .{ .bytes = bytes, .stroke = stroke };
        paths[n] = one;
        const names = try a.alloc([]const u8, 1);
        names[0] = try a.dupe(u8, &r.digest(bytes));
        spots[n].strokes = names;
    }
    set.record.spots = spots;
    set.paths = paths;
}

pub export fn sg_spots_edit(set: *r.Set, view: *const View, code: u32, index: usize, item: Repair, path: ?[*]const P, count: usize) c_int {
    if (set.locked) return 3;
    const action = std.enums.fromInt(Action, code) orelse return 2;
    const n = set.record.spots.len;
    if (@min(view.width, view.height) == 0 or @max(view.width, view.height) > std.math.maxInt(u32)) return 2;
    const image = patch.Image{ .width = view.width, .height = view.height, .pixels = &.{} };
    set.record.original = .{ @intCast(view.width), @intCast(view.height) };
    if (action == .add or action == .update) {
        if (!(item.pin.size > 0 and item.pin.size <= 1 and item.opacity >= 0 and item.opacity <= 1 and item.feather >= 0 and item.feather <= 1)) return 2;
    }
    switch (action) {
        .add => {
            if (count == 0 or count > 65536) return 2;
            append(set, view.*, (path orelse return 1)[0..count], item) catch |err| return if (err == error.OutOfMemory) 4 else 2;
        },
        .update => {
            if (index >= n or !r.validPoint(item.pin.target.vec()) or !r.validPoint(item.pin.source.vec())) return 2;
            const s = &set.record.spots[index];
            s.target = item.pin.target.vec();
            s.source = item.pin.source.vec();
            s.size = item.pin.size;
            s.feather = item.feather;
            s.opacity = item.opacity;
            s.mode = if (item.clone) .clone else .heal;
        },
        .delete => {
            if (index >= n) return 2;
            const paths = set.owner.allocator().alloc([]const r.Path, n - 1) catch return 4;
            @memcpy(paths[0..index], set.paths[0..index]);
            @memcpy(paths[index..], set.paths[index + 1 ..]);
            set.paths = paths;
            for (index..n - 1) |i| set.record.spots[i] = set.record.spots[i + 1];
            set.record.spots.len -= 1;
        },
        .fit => {},
    }
    for (0..set.record.spots.len) |i| {
        patch.Patch.validate(image, set, i, action != .add or i != n) catch |err| return if (err == error.SpotTooLarge) 8 else 5;
    }
    set.snapshot.replace(set.record) catch |err| return if (err == error.OutOfMemory) 4 else 2;
    return 0;
}

test "paint survives a move and deletion of a neighbouring repair on a rotated photo" {
    const empty =
        \\{"version":1,"orientation":1,"spots":[{"id":"repair-1","mode":"clone","target":[0.4,0.4],"source":[0.7,0.7],"size":0.03}]}
    ;
    var ptr: ?*r.Set = null;
    try std.testing.expectEqual(0, r.sg_spots_read(empty.ptr, empty.len, null, 0, &ptr));
    defer r.sg_spots_release(ptr);
    const set = ptr.?;
    const settings = @import("develop.zig").Settings{ .turns = 1 };
    const view = View{ .width = 200, .height = 160, .orientation = 1, .settings = &settings };
    var item: Repair = undefined;
    try std.testing.expect(sg_spots_item(set, 0, &item));
    const path = [_]P{ .{ .x = 80, .y = 100 }, .{ .x = 80, .y = 110 } };
    try std.testing.expectEqual(0, sg_spots_edit(set, &view, 0, 1, item, &path, 2));
    try std.testing.expect(sg_spots_item(set, 1, &item));
    item.pin.source = .{ .x = 0.25, .y = 0.5 };
    try std.testing.expectEqual(0, sg_spots_edit(set, &view, 1, 1, item, null, 0));
    try std.testing.expectEqual(0, sg_spots_edit(set, &view, 2, 0, item, null, 0));
    const data = set.snapshot.bytes;
    const stroke = set.paths[0][0].bytes;
    const blobs = [_]r.Blob{.{ .data = stroke.ptr, .len = stroke.len }};
    var saved: ?*r.Set = null;
    try std.testing.expectEqual(0, r.sg_spots_read(data.ptr, data.len, &blobs, 1, &saved));
    defer r.sg_spots_release(saved);
    var rgb: [200 * 160][3]f32 = @splat(@splat(0));
    for (0..160) |y| for (45..65) |x| {
        rgb[y * 200 + x] = @splat(1);
    };
    try @import("spots.zig").process(&rgb, 200, 160, 200, saved.?);
    for (100..111) |x| try std.testing.expectEqual(1, rgb[80 * 200 + x][0]);
    try std.testing.expectEqual(0, rgb[86 * 200 + 105][0]);
}
