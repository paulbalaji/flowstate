//! The unedited guide owns the cache. A draw retains its planes while
//! another draw may change the slider or close the panel.
const std = @import("std");
const r = @import("mask_range.zig");
const Canvas = @import("brush.zig").Canvas;
const m = @import("masks.zig");
const alloc = std.heap.c_allocator;

extern fn sg_limit_render(handle: *anyopaque, filtered: *?*anyopaque, rgba: [*]const r.Pixel, threshold: u32, settings: *const r.Range, bytes: usize, columns: u32, rows: u32) bool;
extern fn sg_brush_free(handle: *anyopaque) void;

pub const Plane = struct {
    range: r.Range,
    canvas: Canvas,
    refs: std.atomic.Value(usize) = .init(1),

    pub fn release(self: *Plane) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.canvas.deinit();
            alloc.destroy(self);
        }
    }
};

const Cache = struct {
    width: u32,
    height: u32,
    filtered: ?*anyopaque = null,
    recent: [4]?*Plane = @splat(null),

    fn draw(self: *Cache, guide: r.Guide, range: r.Range) !*Plane {
        for (self.recent) |entry| {
            const plane = entry orelse continue;
            if (std.meta.eql(plane.range, range)) return plane;
        }
        // Bound spare planes by the same 256 MiB as gradient weights.
        const slots = std.math.clamp((128 << 20) / guide.rgba.len, 1, self.recent.len);
        if (self.recent[slots - 1]) |old| old.release();
        self.recent[slots - 1] = null;
        const plane = try alloc.create(Plane);
        errdefer alloc.destroy(plane);
        plane.* = .{ .canvas = try Canvas.init(self.width, self.height, null), .range = range };
        errdefer plane.canvas.deinit();
        const threshold = if (self.filtered == null) guide.threshold() else 0;
        if (!sg_limit_render(plane.canvas.handle, &self.filtered, guide.rgba.ptr, threshold, &range, @sizeOf(r.Range), r.columns(self.width), r.columns(self.height))) return error.Metal;
        std.mem.copyBackwards(?*Plane, self.recent[1..slots], self.recent[0 .. slots - 1]);
        self.recent[0] = plane;
        return plane;
    }
};

pub export fn sg_limits_release(cache: *Cache) void {
    for (cache.recent) |entry| if (entry) |plane| plane.release();
    if (cache.filtered) |buffer| sg_brush_free(buffer);
    alloc.destroy(cache);
}

pub export fn sg_masks_limited(set: *const m.Set) bool {
    for (set.masks) |mask| if (mask.limit != null) return true;
    return false;
}

// The caller serialises access and passes only the bytes of this guide.
pub export fn sg_limits_bind(set: *m.Set, slot: *?*Cache, width: u32, height: u32, rgba: [*]const r.Pixel) bool {
    if (set.limits.len != 0 or set.frame.width != 0 or @max(width, height) > 65535) return false;
    const guide = r.Guide.init(rgba[0 .. width * height], width, height) catch return false;
    if (slot.* == null) {
        const cache = alloc.create(Cache) catch return false;
        cache.* = .{ .width = width, .height = height };
        slot.* = cache;
    }
    const cache = slot.*.?;
    if (cache.width != width or cache.height != height) return false;
    const planes = set.owner.allocator().alloc(?*Plane, set.masks.len) catch return false;
    @memset(planes, null);
    set.limits = planes;
    for (set.masks, planes) |mask, *item| {
        const range = mask.limit orelse continue;
        const plane = cache.draw(guide, range) catch return false;
        _ = plane.refs.fetchAdd(1, .monotonic);
        item.* = plane;
    }
    return true;
}

test "limited mask retains its original match after inversion, cache eviction and rotation" {
    if (!@import("preview.zig").sg_metal_available()) return error.SkipZigTest;
    const handles = @import("mask_handles.zig");
    const w = 127;
    const h = 79;
    var guide: [w * h]r.Pixel = undefined;
    for (&guide, 0..) |*pixel, i| pixel.* = if (i % w < 63) .{ 220, 30, 10, 255 } else .{ 0, 80, 240, 255 };
    var range = r.Range{};
    const point = handles.P{ .x = 25, .y = 45 };
    var colour: [3]f32 = undefined;
    try std.testing.expect(handles.sg_mask_pick(&.{ .width = w, .height = h, .orientation = 6, .settings = null }, &guide, point, point, &colour));
    try range.add(colour);
    const component = m.Component{ .shape = .{ .linear = .{ .start = .{ -1, 0 }, .end = .{ 0, 0 } } } };
    var set = try m.Set.init(&.{.{ .components = &.{component}, .invert = true, .limit = range, .edits = .{ .exposure = -1 } }});
    defer set.deinit();
    var cache: ?*Cache = null;
    defer if (cache) |c| sg_limits_release(c);
    try std.testing.expect(sg_limits_bind(&set, &cache, w, h, &guide));
    try set.prepare(w, h, null);
    try std.testing.expect(set.frame.layers[0].coverage(35 * w + 24) > 0.999);
    try std.testing.expect(set.frame.layers[0].coverage(35 * w + 100) < 0.001);
    for (0..6) |i| {
        var next = try m.Set.init(&.{.{ .components = &.{component}, .limit = range }});
        defer next.deinit();
        try std.testing.expect(sg_limits_bind(&next, &cache, w, h, &guide));
        if (i == 0) try std.testing.expect(next.limits[0] == set.limits[0]);
        range.width += 1;
    }
    const s = @import("develop.zig").Settings{ .turns = 2 };
    var overlay: [w * h]f32 = undefined;
    try std.testing.expectEqual(0, handles.sg_masks_overlay(&set, 0, &.{ .width = w, .height = h, .settings = &s, .orientation = 1 }, &overlay, w * h));
    try std.testing.expect(overlay[35 * w + 24] < 0.001);
    try std.testing.expect(overlay[35 * w + 100] > 0.999);
}
