//! The unedited guide owns the cache. A draw retains its planes while
//! another draw may change the slider or close the panel.
const std = @import("std");
const r = @import("mask_range.zig");
const m = @import("masks.zig");
const alloc = std.heap.c_allocator;

extern fn sg_limit_render(w: u32, h: u32, work: *?*anyopaque, rgba: [*]const r.Pixel, threshold: u32, settings: *const r.Range, bytes: usize, columns: u32, rows: u32, handle: **anyopaque, pixels: *[*]const u8, address: *u64) bool;
extern fn sg_brush_free(handle: *anyopaque) void;

pub const Plane = struct {
    range: r.Range,
    handle: *anyopaque,
    address: u64,
    pixels: []const u8,
    width: u32,
    height: u32,
    refs: std.atomic.Value(usize) = .init(1),

    pub fn release(self: *Plane) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            sg_brush_free(self.handle);
            alloc.destroy(self);
        }
    }
};

const Cache = struct {
    width: u32,
    height: u32,
    work: ?*anyopaque = null,
    recent: [4]?*Plane = @splat(null),

    fn draw(self: *Cache, guide: r.Guide, range: r.Range) !*Plane {
        for (self.recent, 0..) |entry, i| {
            const plane = entry orelse continue;
            if (std.meta.eql(plane.range, range)) {
                // Keep the other visible masks ahead of obsolete slider values.
                std.mem.copyBackwards(?*Plane, self.recent[1 .. i + 1], self.recent[0..i]);
                self.recent[0] = plane;
                return plane;
            }
        }
        // Bound spare planes by the same 256 MiB as gradient weights.
        const slots = std.math.clamp((256 << 20) / guide.rgba.len, 1, self.recent.len);
        if (self.recent[slots - 1]) |old| old.release();
        self.recent[slots - 1] = null;
        const plane = try alloc.create(Plane);
        errdefer alloc.destroy(plane);
        var pixels: [*]const u8 = undefined;
        var address: u64 = undefined;
        var handle: *anyopaque = undefined;
        const threshold = if (self.work == null) guide.threshold() else 0;
        if (!sg_limit_render(self.width, self.height, &self.work, guide.rgba.ptr, threshold, &range, @sizeOf(r.Range), r.columns(self.width), r.columns(self.height), &handle, &pixels, &address)) return error.Metal;
        plane.* = .{ .width = self.width, .height = self.height, .range = range, .address = address, .handle = handle, .pixels = pixels[0..guide.rgba.len] };
        std.mem.copyBackwards(?*Plane, self.recent[1..slots], self.recent[0 .. slots - 1]);
        self.recent[0] = plane;
        return plane;
    }
};

pub export fn sg_limits_bytes(cache: ?*const Cache) usize {
    const c = cache orelse return 0;
    var bytes: usize = 0;
    if (c.work != null) {
        // SGRangeWork holds RGBA8, 16-bit weights and one float4 per fit.
        bytes += @as(usize, c.width) * c.height * 6 + @as(usize, r.columns(c.width)) * r.columns(c.height) * 16;
    }
    for (c.recent) |entry| if (entry) |plane| {
        bytes += plane.pixels.len;
    };
    return bytes;
}

pub export fn sg_limits_end_drag(cache: *Cache) void {
    if (cache.work) |buffer| sg_brush_free(buffer);
    cache.work = null;
}

pub export fn sg_limits_release(cache: *Cache) void {
    sg_limits_end_drag(cache);
    for (cache.recent) |entry| if (entry) |plane| plane.release();
    alloc.destroy(cache);
}

pub export fn sg_masks_limited(set: *const m.Set) bool {
    for (set.masks) |mask| if (mask.limit != null) return true;
    return false;
}

// The caller serialises access and passes only the bytes of this guide.
pub export fn sg_limits_bind(set: *m.Set, slot: *?*Cache, width: u32, height: u32, rgba: [*]const r.Pixel, dragging: bool) bool {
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
    // A move changes the curve, but not the RGB needed to soften its
    // edges. Keep that guide only while the pointer is down.
    defer if (!dragging) sg_limits_end_drag(cache);
    for (set.masks, planes) |mask, *item| {
        const range = mask.limit orelse continue;
        const plane = cache.draw(guide, range) catch return false;
        _ = plane.refs.fetchAdd(1, .monotonic);
        item.* = plane;
    }
    // The next move needs the other masks, not earlier slider values.
    // Any frame still drawing those values owns its own references.
    for (&cache.recent) |*entry| {
        const plane = entry.* orelse continue;
        if (std.mem.indexOfScalar(?*Plane, planes, plane) != null) continue;
        plane.release();
        entry.* = null;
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
    try std.testing.expect(sg_limits_bind(&set, &cache, w, h, &guide, false));
    try set.prepare(w, h, null);
    try std.testing.expect(set.frame.layers[0].coverage(35 * w + 24) > 0.999);
    try std.testing.expect(set.frame.layers[0].coverage(35 * w + 100) < 0.001);
    for (0..6) |i| {
        var next = try m.Set.init(&.{.{ .components = &.{component}, .limit = range }});
        defer next.deinit();
        try std.testing.expect(sg_limits_bind(&next, &cache, w, h, &guide, true));
        if (i == 0) try std.testing.expect(next.limits[0] == set.limits[0]);
        range.width += 1;
    }
    sg_limits_end_drag(cache.?);
    const s = @import("develop.zig").Settings{ .turns = 2 };
    var overlay: [w * h]f32 = undefined;
    try std.testing.expectEqual(0, handles.sg_masks_overlay(&set, 0, &.{ .width = w, .height = h, .settings = &s, .orientation = 1 }, &overlay, w * h));
    try std.testing.expect(overlay[35 * w + 24] < 0.001);
    try std.testing.expect(overlay[35 * w + 100] > 0.999);
}
