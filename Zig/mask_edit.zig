//! What the masks panel and the marks on the photo need: reading the list,
//! changing the record, outlines, grips and painted coverage.
//! Keep in sync with include/mask_edit.h.
const std = @import("std");
const stroke = @import("brush_stroke.zig");
const m = @import("masks.zig");
const record = @import("mask_record.zig");
const handles = @import("mask_handles.zig");
const coordinates = @import("edit_coordinates.zig");
const pages = std.heap.page_allocator;
const Allocator = std.mem.Allocator;

/// The sliders of a mask in Develop's order. This is the only list. Set
/// `ready` once the engine's response is finished.
const sliders = [_]struct { field: [:0]const u8, name: [:0]const u8, group: [:0]const u8, action: [:0]const u8, lower: f64 = -100, upper: f64 = 100, digits: u32 = 0, ready: bool = true }{
    .{ .field = "temperature", .name = "Temp", .group = "White Balance", .action = "Adjusts blue to yellow balance" },
    .{ .field = "tint", .name = "Tint", .group = "White Balance", .action = "Adjusts green to magenta balance" },
    .{ .field = "exposure", .name = "Exposure", .group = "Tone", .action = "Brightens or darkens the masked area", .lower = -4, .upper = 4, .digits = 2 },
    .{ .field = "contrast", .name = "Contrast", .group = "Tone", .action = "Changes how far light and dark tones sit apart" },
    .{ .field = "highlights", .name = "Highlights", .group = "Tone", .action = "Changes bright detail" },
    .{ .field = "shadows", .name = "Shadows", .group = "Tone", .action = "Changes dark detail" },
    .{ .field = "whites", .name = "Whites", .group = "Tone", .action = "Sets the brightest tones" },
    .{ .field = "blacks", .name = "Blacks", .group = "Tone", .action = "Sets the darkest tones" },
    .{ .field = "texture", .name = "Texture", .group = "Presence", .action = "Changes contrast in fine surface detail" },
    .{ .field = "clarity", .name = "Clarity", .group = "Presence", .action = "Changes midtone contrast around edges" },
    .{ .field = "dehaze", .name = "Dehaze", .group = "Presence", .action = "Changes the strength of haze" },
    .{ .field = "hue", .name = "Hue", .group = "Colour", .action = "Turns colours around the hue wheel", .lower = -180, .upper = 180, .ready = false },
    .{ .field = "saturation", .name = "Saturation", .group = "Colour", .action = "Changes colour strength" },
    .{ .field = "sharpness", .name = "Sharpness", .group = "Detail", .action = "Strengthens edges", .lower = 0 },
    .{ .field = "noise", .name = "Noise", .group = "Detail", .action = "Smooths noise" },
};

const Text = extern struct {
    bytes: ?[*]const u8 = null,
    count: usize = 0,
    fn of(s: []const u8) Text {
        return .{ .bytes = s.ptr, .count = s.len };
    }
};
const Slider = extern struct { name: [*:0]const u8, group: [*:0]const u8, field: [*:0]const u8, action: [*:0]const u8, lower: f64, upper: f64, digits: u32 };
const Point = handles.P;
const Gradient = handles.Gradient;
const View = handles.View;
const Item = extern struct { id: Text, name: Text, kind: Text, locked: bool, enabled: bool, invert: bool, amount: f64, parts: usize, limit: ?*const m.Range };
const Part = extern struct { id: Text, name: Text, combine: u32, invert: bool, editable: bool, gradient: Gradient };
const Action = enum(u32) { new, append, reshape, combine, invert_part, delete_part, duplicate, delete, reorder, rename, enable, invert, amount, slide, reset, limit, _ };
const Change = extern struct { action: Action, combine: u32 = 0, mask: usize = 0, part: usize = 0, to: usize = 0, slider: usize = 0, value: f64 = 0, text: Text = .{}, gradient: ?*const Gradient = null, subject: bool = false, limited: bool = false, limit: m.Range = .{} };

fn maskAt(ptr: ?*const m.Set, index: usize) ?*const m.Mask {
    const set = ptr orelse return null;
    return if (index < set.masks.len) &set.masks[index] else null;
}

pub export fn sg_masks_count(set: ?*const m.Set) usize {
    return if (set) |s| s.masks.len else 0;
}

pub export fn sg_masks_active(set: ?*const m.Set) bool {
    if (set) |s| for (s.masks) |mask| if (mask.active() and !std.meta.eql(mask.edits, m.Edits{})) return true;
    return false;
}

pub export fn sg_masks_change_saturation(set: ?*const m.Set) bool {
    const masks = set orelse return false;
    return masks.changesSlider("saturation", false);
}

pub export fn sg_masks_change_exposure(set: ?*const m.Set, lower_only: bool) bool {
    const masks = set orelse return false;
    if (lower_only) return masks.changesSlider("exposure", true);
    for (masks.masks) |mask| if (mask.active() and mask.edits.exposure != 0) return true;
    return false;
}

// Without the original we cannot tell which masks overlap. Count the
// brightest possible sum, including areas outside any negative mask.
pub export fn sg_masks_raise_shadows(set: *const m.Set, global: f32) bool {
    var lift: f32 = 0;
    for (set.masks) |mask| {
        if (mask.active() and mask.edits.shadows > 0) lift += mask.edits.shadows * (mask.amount / 100);
    }
    return global + lift > 0;
}

pub export fn sg_masks_sharpen(set: ?*const m.Set) bool {
    const masks = set orelse return false;
    for (masks.masks) |mask| if (mask.active() and mask.edits.sharpness > 0) return true;
    return false;
}

// Overlay draws one shape, even when disabled or at zero Amount.
pub export fn sg_masks_same_coverage(a: *const m.Set, b: *const m.Set, index: usize) bool {
    const left = maskAt(a, index) orelse return false;
    const right = maskAt(b, index) orelse return false;
    return a.orientation == b.orientation and left.unsupported == null and right.unsupported == null and
        left.invert == right.invert and std.meta.eql(left.limit, right.limit) and m.sameComponents(left.components, right.components);
}

pub export fn sg_masks_item(set: ?*const m.Set, index: usize, out: *Item) bool {
    const mask = maskAt(set, index) orelse return false;
    out.* = .{ .id = .of(mask.id), .name = .of(mask.name), .kind = if (mask.unsupported) |u| .of(u.kind) else .{}, .locked = mask.unsupported != null, .enabled = mask.enabled, .invert = mask.invert, .amount = mask.amount, .parts = mask.components.len, .limit = if (mask.limit) |*limit| limit else null };
    return true;
}

pub export fn sg_masks_part(set: ?*const m.Set, index: usize, part: usize, width: usize, height: usize, out: *Part) bool {
    const mask = maskAt(set, index) orelse return false;
    if (part >= mask.components.len) return false;
    const c = &mask.components[part];
    out.* = .{ .id = .of(c.id), .name = .of(c.name), .combine = if (part == 0) 0 else @backingInt(c.combine), .invert = c.invert, .editable = true, .gradient = std.mem.zeroes(Gradient) };
    switch (c.shape) {
        .linear => |l| out.gradient = .{ .kind = 0, .a = wide(l.start), .b = wide(l.end), .angle = 0, .feather = 0 },
        .radial => |r| {
            var radii = r.radii;
            if (r.diagonal) {
                // Presets store a corner. The engine turns it into the radii of this photo.
                if (width == 0 or height == 0) return false;
                const ordinary = m.Selection.init(.init(width, height, set.?.orientation), c.*, pages) catch return false;
                radii = ordinary.component.shape.radial.radii;
            }
            out.gradient = .{ .kind = 1, .a = wide(r.centre), .b = wide(radii), .angle = r.angle, .feather = r.feather };
        },
        .brush, .subject => {
            out.editable = false;
            out.gradient.kind = if (c.shape == .brush) 2 else 3;
        },
        .group => out.editable = false,
    }
    return true;
}

fn wide(p: [2]f32) Point {
    return .{ .x = p[0], .y = p[1] };
}

fn narrow(p: Point) [2]f32 {
    return .{ @floatCast(p.x), @floatCast(p.y) };
}

pub export fn sg_mask_slider_at(index: usize, out: *Slider) bool {
    comptime var offered = 0;
    inline for (sliders) |s| if (comptime s.ready) {
        if (index == offered) {
            out.* = .{ .name = s.name.ptr, .group = s.group.ptr, .field = s.field.ptr, .action = s.action.ptr, .lower = s.lower, .upper = s.upper, .digits = s.digits };
            return true;
        }
        offered += 1;
    };
    return false;
}

fn sliderIn(edits: *m.Edits, index: usize) ?*f32 {
    comptime var offered = 0;
    inline for (sliders) |s| if (comptime s.ready) {
        if (index == offered) return &@field(edits, s.field);
        offered += 1;
    };
    return null;
}

pub export fn sg_masks_value(set: ?*const m.Set, index: usize, slider: usize) f64 {
    var edits = (maskAt(set, index) orelse return 0).edits;
    // The shortest decimal, so that a stored 0.35 never reads as 0.3499999.
    const value = (sliderIn(&edits, slider) orelse return 0).*;
    return @round(@as(f64, value) * 1e4) / 1e4;
}

// MARK: Changes

const Failure = error{ Impossible, Locked, OutOfMemory };

fn code(err: Failure) c_int {
    return switch (err) {
        error.Impossible => 2,
        error.Locked => 3,
        error.OutOfMemory => 4,
    };
}

fn newID(a: Allocator) ![]const u8 {
    var bytes: [16]u8 = undefined;
    // Only the portable tests run on Linux.
    if (@import("builtin").os.tag == .linux) {
        if (std.os.linux.getrandom(&bytes, bytes.len, 0) != bytes.len) return error.OutOfMemory;
    } else std.c.arc4random_buf(&bytes, bytes.len);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .upper);
    return std.fmt.allocPrint(a, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..] });
}

/// One above the highest number in use, so a name never appears twice.
fn newName(a: Allocator, masks: []const m.Mask) ![]const u8 {
    var last: u32 = 0;
    for (masks) |mask| if (std.mem.cutPrefix(u8, mask.name, "Mask ")) |digits| {
        last = @max(last, std.fmt.parseInt(u16, digits, 10) catch 0);
    };
    return std.fmt.allocPrint(a, "Mask {d}", .{last + 1});
}

fn component(a: Allocator, change: Change, combine: u32) Failure!m.Component {
    return .{ .id = try newID(a), .combine = try operation(combine), .shape = try shape(change) };
}

fn shape(change: Change) Failure!@FieldType(m.Component, "shape") {
    if (change.gradient == null and change.text.count == 64) {
        const key = change.text.bytes orelse return error.Impossible;
        return if (change.subject) .{ .subject = key[0..64] } else .{ .brush = key[0..64] };
    }
    const g = change.gradient orelse return error.Impossible;
    return switch (g.kind) {
        0 => .{ .linear = .{ .start = narrow(g.a), .end = narrow(g.b) } },
        1 => .{ .radial = .{ .centre = narrow(g.a), .radii = narrow(g.b), .angle = @floatCast(g.angle), .feather = @floatCast(g.feather) } },
        else => error.Impossible,
    };
}

fn operation(value: u32) Failure!@FieldType(m.Component, "combine") {
    return std.enums.fromInt(@FieldType(m.Component, "combine"), value) orelse error.Impossible;
}

/// The first part always starts the selection, whatever it was before.
fn settle(parts: []m.Component) void {
    if (parts.len > 0) parts[0].combine = .add;
}

fn finish(a: Allocator, masks: []const m.Mask, orientation: u8, out: *?*m.Set) c_int {
    const bytes = std.json.Stringify.valueAlloc(a, .{ .version = record.version(masks), .orientation = orientation, .masks = masks }, .{}) catch return 4;
    // Reading it back checks every range and gives the caller an owned copy.
    return record.sg_masks_read(bytes.ptr, bytes.len, out);
}

pub export fn sg_masks_change(ptr: ?*const m.Set, change: ?*const Change, out: ?*?*m.Set, selected: ?*usize, part: ?*usize) c_int {
    const slot = out orelse return 1;
    slot.* = null;
    const c = change orelse return 1;
    if (ptr) |set| if (set.locked) return 3;
    var arena = std.heap.ArenaAllocator.init(pages);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(m.Mask) = .empty;
    list.appendSlice(a, if (ptr) |set| set.masks else &.{}) catch return 4;
    const chosen = apply(a, &list, c.*) catch |err| return code(err);
    const status = finish(a, list.items, if (ptr) |set| set.orientation else 1, slot);
    if (status == 0) {
        if (selected) |s| s.* = chosen[0];
        if (part) |p| p.* = chosen[1];
    }
    return status;
}

fn apply(a: Allocator, list: *std.ArrayList(m.Mask), c: Change) Failure![2]usize {
    if (c.action == .new) {
        const parts = try a.alloc(m.Component, 1);
        parts[0] = try component(a, c, 0);
        try list.append(a, .{ .id = try newID(a), .name = try newName(a, list.items), .components = parts });
        return .{ list.items.len - 1, 0 };
    }
    if (c.mask >= list.items.len) return error.Impossible;
    const mask = &list.items[c.mask];
    switch (c.action) {
        .delete => {
            _ = list.orderedRemove(c.mask);
            return .{ @min(c.mask, list.items.len -| 1), 0 };
        },
        .reorder => {
            if (c.to >= list.items.len) return error.Impossible;
            const moved = list.orderedRemove(c.mask);
            try list.insert(a, c.to, moved);
            return .{ c.to, c.part };
        },
        else => if (mask.unsupported != null) return error.Locked,
    }
    const parts = try a.dupe(m.Component, mask.components);
    mask.components = parts;
    switch (c.action) {
        .append => {
            const grown = try a.alloc(m.Component, parts.len + 1);
            @memcpy(grown[0..parts.len], parts);
            grown[parts.len] = try component(a, c, c.combine);
            settle(grown);
            mask.components = grown;
            return .{ c.mask, parts.len };
        },
        .duplicate => {
            var copy = mask.*;
            copy.id = try newID(a);
            copy.name = try std.fmt.allocPrint(a, "{s} copy", .{mask.name});
            const own = try a.dupe(m.Component, parts);
            for (own) |*p| {
                p.id = try newID(a);
                if (p.shape == .group) {
                    const inner = try a.dupe(m.Component, p.shape.group);
                    for (inner) |*child| child.id = try newID(a);
                    p.shape = .{ .group = inner };
                }
            }
            copy.components = own;
            try list.insert(a, c.mask + 1, copy);
            return .{ c.mask + 1, c.part };
        },
        .rename => {
            const bytes = c.text.bytes orelse return error.Impossible;
            const name = std.mem.trim(u8, bytes[0..c.text.count], " \t\r\n");
            if (name.len == 0 or name.len > 256 or !std.unicode.utf8ValidateSlice(name)) return error.Impossible;
            mask.name = name;
        },
        .enable => mask.enabled = !mask.enabled,
        .invert => mask.invert = !mask.invert,
        .limit => mask.limit = if (c.limited) c.limit else null,
        .amount => mask.amount = @floatCast(c.value),
        .slide => (sliderIn(&mask.edits, c.slider) orelse return error.Impossible).* = @floatCast(c.value),
        .reset => {
            mask.edits = .{};
            mask.amount = 100;
        },
        .reshape, .combine, .invert_part, .delete_part => {
            if (c.part >= parts.len) return error.Impossible;
            const target = &parts[c.part];
            switch (c.action) {
                .reshape => {
                    if (target.shape == .subject or target.shape == .group or (target.shape == .brush) != (c.gradient == null)) return error.Impossible;
                    target.shape = try shape(c);
                },
                .combine => {
                    if (c.part == 0) return error.Impossible;
                    target.combine = try operation(c.combine);
                },
                .invert_part => target.invert = !target.invert,
                else => {
                    if (parts.len == 1) {
                        _ = list.orderedRemove(c.mask);
                        return .{ @min(c.mask, list.items.len -| 1), 0 };
                    }
                    std.mem.copyForwards(m.Component, parts[c.part .. parts.len - 1], parts[c.part + 1 ..]);
                    mask.components = parts[0 .. parts.len - 1];
                    settle(parts[0 .. parts.len - 1]);
                    return .{ c.mask, @min(c.part, parts.len - 2) };
                },
            }
        },
        else => return error.Impossible,
    }
    return .{ c.mask, c.part };
}

// Use the same IDs, ordering and validation as the other components.
// While dragging, only the ephemeral copy names the live plane.
pub export fn sg_masks_node(ptr: ?*const m.Set, action: Action, mask: usize, index: usize, combine: u32, node: ?*const stroke.Node, out: *?*m.Set, selected: *usize, part: *usize) c_int {
    switch (action) {
        .new, .append, .reshape => {},
        else => return 2,
    }
    const subject = node != null and node.?.is_subject;
    if (subject and action == .reshape) return 2;
    const key = std.fmt.bytesToHex(if (node) |n| n.key else stroke.pending, .lower);
    return sg_masks_change(ptr, &.{ .action = action, .mask = mask, .part = index, .combine = combine, .subject = subject, .text = .of(&key) }, out, selected, part);
}

// MARK: Auto Sync

fn find(comptime T: type, items: []const T, id: []const u8) ?usize {
    for (items, 0..) |item, i| if (std.mem.eql(u8, item.id, id)) return i;
    return null;
}

fn same(a: Allocator, x: anytype, y: @TypeOf(x)) !bool {
    const left = try std.json.Stringify.valueAlloc(a, x, .{});
    const right = try std.json.Stringify.valueAlloc(a, y, .{});
    return std.mem.eql(u8, left, right);
}

pub export fn sg_masks_sync(target: ?*const m.Set, before: ?*const m.Set, after: ?*const m.Set, removing_last: bool, skipped_limit: ?*bool, out: ?*?*m.Set) c_int {
    const slot = out orelse return 1;
    slot.* = null;
    for ([_]?*const m.Set{ target, before, after }) |set| if (set) |s| if (s.locked) return 3;
    var arena = std.heap.ArenaAllocator.init(pages);
    defer arena.deinit();
    const a = arena.allocator();
    const none: []const m.Mask = &.{};
    var list: std.ArrayList(m.Mask) = .empty;
    list.appendSlice(a, if (target) |s| s.masks else none) catch return 4;
    const orientation = if (list.items.len > 0) target.?.orientation else if (after) |s| s.orientation else 1;
    const old = if (before) |s| placed(a, s, orientation) catch return 4 else none;
    const new = if (after) |s| placed(a, s, orientation) catch return 4 else none;
    var skipped = false;
    merge(a, &list, old, new, removing_last, &skipped) catch return 4;
    if (skipped_limit) |value| value.* = skipped;
    // Unchanged masks still borrow the recipient's strings and parts. Keep
    // the original JSON so formatting alone cannot cause a write or Undo.
    if (target) |s| {
        if (s.snapshot.bytes.len != 0 and s.masks.len == list.items.len) {
            for (s.masks, list.items) |own, merged| {
                if (!std.meta.eql(own, merged)) break;
            } else return record.sg_masks_read(s.snapshot.bytes.ptr, s.snapshot.bytes.len, slot);
        }
    }
    return finish(a, list.items, orientation, slot);
}

fn matches(a: Allocator, before: anytype, target: @TypeOf(before)) !bool {
    return !@import("mask_xmp.zig").positional(before.id) or try same(a, before, target);
}

// Append to the recipient's selection. Subtract and Intersect then act on
// everything selected there, just as if the part had been drawn there.
fn mergeParts(a: Allocator, target: []const m.Component, before: []const m.Component, after: []const m.Component) ![]const m.Component {
    var parts: std.ArrayList(m.Component) = .empty;
    for (target) |part| {
        var local = part;
        if (find(m.Component, before, part.id)) |i| {
            const old = before[i];
            if (try matches(a, old, part)) {
                const j = find(m.Component, after, part.id) orelse continue;
                const next = after[j];
                // Deleting the first part promotes the next one on each
                // photo independently. Only an explicit mode change travels.
                if (j != 0 and old.combine != next.combine) local.combine = next.combine;
                if (old.invert != next.invert) local.invert = next.invert;
                if (!try same(a, old.shape, next.shape)) local.shape = next.shape;
            }
        }
        try parts.append(a, local);
    }
    for (after) |part| {
        if (find(m.Component, before, part.id) == null and find(m.Component, target, part.id) == null)
            try parts.append(a, part);
    }
    if (parts.items.len > 0 and (target.len == 0 or !std.mem.eql(u8, parts.items[0].id, target[0].id))) settle(parts.items);
    return parts.items;
}

// Off and removing the last swatch both leave no limit on the sender.
// Only Off is a mode switch. A removal must leave the recipient a colour.
fn removeSample(own: *m.Range, sample: [3]f32) bool {
    if (own.count <= 1) return false;
    for (own.picks[0..own.count], 0..) |pick, i| {
        if (!std.meta.eql(pick, sample)) continue;
        own.count -= 1;
        std.mem.copyForwards([3]f32, own.picks[i..own.count], own.picks[i + 1 .. own.count + 1]);
        own.picks[own.count] = @splat(0);
        return true;
    }
    return false;
}

// False means this control didn't apply here, even if other edits did.
fn syncLimit(before: ?m.Range, after: ?m.Range, target: *?m.Range, removing_last: bool) bool {
    if (removing_last and before != null and before.?.count == 1 and after == null) {
        return if (target.*) |*own| removeSample(own, before.?.picks[0]) else false;
    }
    const next = after orelse {
        target.* = null;
        return true;
    };
    if (before == null or (before.?.count == 0) != (next.count == 0)) {
        // Colour is pending until the first pick. Commit both together,
        // keeping an existing recipient's samples and Width.
        if (next.count == 0) {
            if (target.* == null or target.*.?.count != 0) target.* = next;
            return true;
        }
        if (next.count != 1) return false;
        if (target.* == null or target.*.?.count == 0) target.* = .{};
        target.*.?.add(next.picks[0]) catch return false;
        return true;
    }
    const prev = before.?;
    const own = if (target.*) |*value| value else return false;
    if ((own.count == 0) != (next.count == 0)) return false;
    if (next.count == 0) {
        if (prev.low != next.low) own.low = @min(next.low, if (prev.high != next.high) next.high else own.high);
        if (prev.high != next.high) own.high = @max(next.high, own.low);
        return true;
    }
    if (prev.width != next.width) own.width = next.width;
    if (next.count == prev.count + 1) {
        own.add(next.picks[prev.count]) catch return false;
    } else if (prev.count == next.count + 1) {
        // Swatches keep their order on the sender, but can be anywhere here.
        var i: usize = 0;
        while (i < next.count and std.meta.eql(prev.picks[i], next.picks[i])) i += 1;
        return removeSample(own, prev.picks[i]);
    }
    return true;
}

fn merge(a: Allocator, list: *std.ArrayList(m.Mask), old: []const m.Mask, new: []const m.Mask, removing_last: bool, skipped: *bool) !void {
    for (old) |mask| if (find(m.Mask, new, mask.id) == null) {
        if (find(m.Mask, list.items, mask.id)) |i| {
            if (try matches(a, mask, list.items[i])) _ = list.orderedRemove(i);
        }
    };
    for (new) |mask| {
        const prior = if (find(m.Mask, old, mask.id)) |i| old[i] else null;
        if (prior) |p| if (try same(a, p, mask)) continue;
        const limit_changed = prior != null and !std.meta.eql(prior.?.limit, mask.limit);
        const at = find(m.Mask, list.items, mask.id) orelse {
            if (limit_changed) skipped.* = true;
            // A change to an existing mask must not bring back one removed here.
            if (prior == null) try list.append(a, mask);
            continue;
        };
        const mine = &list.items[at];
        const was = prior orelse continue;
        if (mine.unsupported != null or !try matches(a, was, mine.*)) {
            if (limit_changed) skipped.* = true;
            continue;
        }
        inline for (.{ "enabled", "invert", "amount" }) |field| {
            if (@field(was, field) != @field(mask, field)) @field(mine, field) = @field(mask, field);
        }
        if (limit_changed and !syncLimit(was.limit, mask.limit, &mine.limit, removing_last)) skipped.* = true;
        if (!std.mem.eql(u8, was.name, mask.name)) mine.name = mask.name;
        inline for (@typeInfo(m.Edits).@"struct".field_names) |field| {
            if (@field(was.edits, field) != @field(mask.edits, field)) @field(mine.edits, field) = @field(mask.edits, field);
        }
        if (!try same(a, was.components, mask.components)) {
            mine.components = try mergeParts(a, mine.components, was.components, mask.components);
            if (mine.components.len == 0) _ = list.orderedRemove(at);
        }
    }
}

pub export fn sg_masks_add(target: ?*const m.Set, added: ?*const m.Set, out: ?*?*m.Set) c_int {
    const slot = out orelse return 1;
    slot.* = null;
    const new = added orelse return 1;
    const mine: []const m.Mask = if (target) |s| s.masks else &.{};
    if (new.locked) return 3;
    if (target) |s| if (s.locked) return 3;
    const orientation = if (mine.len > 0) target.?.orientation else new.orientation;
    var arena = std.heap.ArenaAllocator.init(pages);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(m.Mask) = .empty;
    list.appendSlice(a, mine) catch return 4;
    // Turning a mask there and back rounds. One that came from here is still equal the other way up.
    const there = if (target) |s| placed(a, s, new.orientation) catch return 4 else mine;
    for (placed(a, new, orientation) catch return 4, new.masks) |mask, original| {
        if ((contains(a, mine, mask) catch return 4) or (contains(a, there, original) catch return 4)) continue;
        var fresh = mask;
        // A different correction can already own this ID on the recipient.
        if (find(m.Mask, list.items, mask.id) != null) fresh.id = newID(a) catch return 4;
        list.append(a, fresh) catch return 4;
    }
    return finish(a, list.items, orientation, slot);
}

/// Masks from another photo. They keep their place on the picture you see, whichever way up the two files are.
fn placed(a: Allocator, set: *const m.Set, orientation: u8) ![]const m.Mask {
    if (set.orientation == orientation) return set.masks;
    const out = try a.dupe(m.Mask, set.masks);
    for (out) |*mask| mask.components = try turned(a, mask.components, set.orientation, orientation);
    return out;
}

/// The same places on the picture you see, counted along the sides of a file stored another way up.
fn turned(a: Allocator, parts: []const m.Component, from: u8, to: u8) Allocator.Error![]const m.Component {
    const out = try a.dupe(m.Component, parts);
    for (out) |*part| switch (part.shape) {
        .brush, .subject => {}, // Points already follow the upright image.
        .group => |items| part.shape = .{ .group = try turned(a, items, from, to) },
        .linear => |l| part.shape = .{ .linear = .{ .start = turn(l.start, from, to), .end = turn(l.end, from, to) } },
        .radial => |*r| {
            const angle = std.math.degreesToRadians(r.angle);
            const axis = turnDirection(.{ @cos(angle), @sin(angle) }, from, to);
            r.angle = std.math.radiansToDegrees(std.math.atan2(axis[1], axis[0]));
            r.centre = turn(r.centre, from, to);
            if (r.diagonal) r.radii = turnDirection(r.radii, from, to);
        },
    };
    return out;
}

fn turn(p: [2]f32, from: u8, to: u8) [2]f32 {
    const place = coordinates.original(coordinates.upright(.{ p[0], p[1] }, from), to);
    return .{ @floatCast(place[0]), @floatCast(place[1]) };
}

fn turnDirection(p: [2]f32, from: u8, to: u8) [2]f32 {
    const tip = turn(p, from, to);
    const origin = turn(.{ 0, 0 }, from, to);
    return .{ tip[0] - origin[0], tip[1] - origin[1] };
}

/// Lightroom counts a photo's own masks along the sides of the stored file. Masks that cannot be drawn stay behind.
pub export fn sg_masks_stored(set: ?*const m.Set, orientation: u32, out: ?*?*m.Set) c_int {
    const slot = out orelse return 1;
    slot.* = null;
    const from = set orelse return 1;
    if (orientation < 1 or orientation > 8) return 2;
    if (from.locked) return 3;
    var arena = std.heap.ArenaAllocator.init(pages);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(m.Mask) = .empty;
    for (from.masks) |mask| if (mask.unsupported == null) list.append(a, mask) catch return 4;
    return finish(a, list.items, @intCast(orientation), slot);
}

/// A mask that is there unchanged, whatever its ID. That belongs to the photo.
fn contains(a: Allocator, masks: []const m.Mask, mask: m.Mask) !bool {
    const parts = try a.dupe(m.Component, mask.components);
    var fresh = mask;
    fresh.components = parts;
    for (masks) |old| {
        if (parts.len != old.components.len) continue;
        fresh.id = old.id;
        // Applying the same preset again also works across the change
        // from positional to content-based IDs.
        for (parts, old.components) |*part, other| part.id = other.id;
        if (try same(a, old, fresh)) return true;
    }
    return false;
}

// MARK: Marks on the photo

const run = 97;

fn marks(view: *const View, g: *const Gradient) ?handles.Handles {
    const map = handles.Map.init(view.*) catch return null;
    return map.handles(g.*);
}

pub export fn sg_mask_outline(view: ?*const View, gradient: ?*const Gradient, points: ?[*]Point, count: usize) c_int {
    const v = view orelse return 1;
    const g = gradient orelse return 1;
    const out = (points orelse return 1)[0..count];
    const map = handles.Map.init(v.*) catch return 2;
    if (count != 3 * run or map.handles(g.*) == null) return 2;
    const missing = Point{ .x = std.math.nan(f64), .y = std.math.nan(f64) };
    @memset(out, missing);
    const ax = g.a.x * map.aspect[0];
    const ay = g.a.y * map.aspect[1];
    if (g.kind == 0) {
        const bx = g.b.x * map.aspect[0];
        const by = g.b.y * map.aspect[1];
        const length = std.math.hypot(bx - ax, by - ay);
        // Long enough to cross the photo from anywhere near it.
        const nx = -(by - ay) / length;
        const ny = (bx - ax) / length;
        for (0..3) |line| {
            const t = @as(f64, @floatFromInt(line)) / 2;
            const cx = ax + (bx - ax) * t;
            const cy = ay + (by - ay) * t;
            const reach = 1.5 + std.math.hypot(cx - map.aspect[0] / 2, cy - map.aspect[1] / 2);
            for (out[line * run ..][0..run], 0..) |*p, i| {
                const s = reach * (@as(f64, @floatFromInt(i)) / (run - 1) * 2 - 1);
                p.* = map.screen(.{ cx + nx * s, cy + ny * s }) orelse missing;
            }
        }
        return 0;
    }
    const angle = std.math.degreesToRadians(g.angle);
    for ([_]f64{ 1, 1 - g.feather }, 0..) |scale, ring| {
        for (out[ring * run ..][0..run], 0..) |*p, i| {
            const t = std.math.tau * @as(f64, @floatFromInt(i % (run - 1))) / (run - 1);
            const x = g.b.x * scale * @cos(t);
            const y = g.b.y * scale * @sin(t);
            p.* = map.screen(.{ ax + x * @cos(angle) - y * @sin(angle), ay + x * @sin(angle) + y * @cos(angle) }) orelse missing;
        }
    }
    return 0;
}

fn distance(p: Point, a: Point, b: Point) f64 {
    const x = b.x - a.x;
    const y = b.y - a.y;
    const square = x * x + y * y;
    const t = if (square > 0) std.math.clamp(((p.x - a.x) * x + (p.y - a.y) * y) / square, 0, 1) else 0;
    return std.math.hypot(p.x - a.x - x * t, p.y - a.y - y * t);
}

const Grip = enum(u32) { move = 1, first, second, rotate, feather, first_opposite, second_opposite, first_line, second_line };

/// The far ends of a radial gradient, half a turn round.
fn opposite(view: *const View, g: *const Gradient) ?handles.Handles {
    if (g.kind != 1) return null;
    var half = g.*;
    half.angle = if (g.angle > 0) g.angle - 180 else g.angle + 180;
    return marks(view, &half);
}

pub export fn sg_mask_grip(view: ?*const View, gradient: ?*const Gradient, p: Point, tolerance: f64) c_int {
    const v = view orelse return -1;
    const g = gradient orelse return -1;
    const near = handles.sg_mask_hit(v, g, p, tolerance);
    if (near > 0) return near;
    if (opposite(v, g)) |far| {
        if (std.math.hypot(p.x - far.first.x, p.y - far.first.y) <= tolerance) return @backingInt(Grip.first_opposite);
        if (std.math.hypot(p.x - far.second.x, p.y - far.second.y) <= tolerance) return @backingInt(Grip.second_opposite);
    }
    var points: [3 * run]Point = undefined;
    if (sg_mask_outline(v, g, &points, points.len) != 0) return -1;
    // Lines are easier to hit than to miss, so they get less room than handles.
    var best = tolerance * 0.7;
    var found: c_int = -1;
    // The middle line and the edge of the oval turn the gradient, as in Lightroom.
    const linear = [_]?Grip{ .first_line, .rotate, .second_line };
    const radial = [_]?Grip{ .rotate, null, null };
    for (if (g.kind == 0) linear else radial, 0..) |grip, line| if (grip) |target| {
        const row = points[line * run ..][0..run];
        for (row[0 .. run - 1], row[1..]) |a, b| {
            const d = distance(p, a, b);
            if (d < best) {
                best = d;
                found = @intCast(@backingInt(target));
            }
        }
    };
    return found;
}

pub export fn sg_mask_pull(view: ?*const View, gradient: ?*Gradient, grip: u32, from: Point, to: Point, shift: bool) c_int {
    const v = view orelse return 1;
    const g = gradient orelse return 1;
    const action = std.enums.fromInt(Grip, grip) orelse return 2;
    const now = marks(v, g) orelse return 2;
    const handle: Grip = switch (action) {
        .first_opposite, .first_line => .first,
        .second_opposite, .second_line => .second,
        else => action,
    };
    // Keep the pointer's distance to the handle, so nothing jumps on the press.
    var target = to;
    const anchor: ?Point = switch (action) {
        .move, .rotate => null,
        .first, .first_line => now.first,
        .second, .second_line => now.second,
        .feather => now.feather,
        .first_opposite => (opposite(v, g) orelse return 2).first,
        .second_opposite => (opposite(v, g) orelse return 2).second,
    };
    if (anchor) |start| {
        var x = to.x - from.x;
        var y = to.y - from.y;
        if (action == .first_line or action == .second_line) {
            // An outer line only moves along the gradient. Its ends also turn it.
            const ax = now.first.x - now.second.x;
            const ay = now.first.y - now.second.y;
            const along = (x * ax + y * ay) / @max(ax * ax + ay * ay, 1e-9);
            x = ax * along;
            y = ay * along;
        }
        target = .{ .x = start.x + x, .y = start.y + y };
    }
    return handles.sg_mask_drag(v, g, @backingInt(handle), from, target, shift);
}

pub export fn sg_masks_paint(set: ?*m.Set, mask: usize, view: ?*const View, colour: ?*const [4]f32, rgba: ?[*]u8, count: usize) c_int {
    const out = (rgba orelse return 1)[0..count];
    if (count == 0 or count % 4 != 0) return 2;
    const weights = pages.alloc(f32, count / 4) catch return 4;
    defer pages.free(weights);
    const status = handles.sg_masks_overlay(set, mask, view, weights.ptr, weights.len);
    if (status != 0) return status;
    for (weights, 0..) |w, i| {
        const pixel = out[i * 4 ..][0..4];
        if (colour) |c| {
            const alpha = std.math.clamp(w * c[3], 0, 1);
            for (pixel[0..3], c[0..3]) |*v, channel| v.* = @intFromFloat(@round(std.math.clamp(channel, 0, 1) * alpha * 255));
            pixel[3] = @intFromFloat(@round(alpha * 255));
        } else {
            const v: u8 = @intFromFloat(@round(std.math.clamp(w, 0, 1) * 255));
            pixel.* = .{ v, v, v, 255 };
        }
    }
    return 0;
}

// MARK: Tests

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const slope = Gradient{ .kind = 0, .a = .{ .x = 0.5, .y = 0.2 }, .b = .{ .x = 0.5, .y = 0.6 }, .angle = 0, .feather = 0 };
const oval = Gradient{ .kind = 1, .a = .{ .x = 0.5, .y = 0.5 }, .b = .{ .x = 0.2, .y = 0.1 }, .angle = 20, .feather = 0.5 };

const Session = struct {
    set: ?*m.Set = null,
    mask: usize = 0,
    part: usize = 0,

    fn send(self: *Session, change: Change) !void {
        var next: ?*m.Set = null;
        try expectEqual(0, sg_masks_change(self.set, &change, &next, &self.mask, &self.part));
        record.sg_masks_release(self.set);
        self.set = next;
    }
    fn refuse(self: *Session, status: c_int, change: Change) !void {
        var next: ?*m.Set = null;
        try expectEqual(status, sg_masks_change(self.set, &change, &next, null, null));
        try expectEqual(null, next);
    }
    fn json(self: *Session) []const u8 {
        var len: usize = 0;
        return record.sg_masks_json(self.set, &len).?[0..len];
    }
};

test "exposure on matching masks counts the net reduction for finished pictures" {
    const gradient = m.Component{ .shape = .{ .linear = .{ .start = .{ 0, 0 }, .end = .{ 1, 0 } } } };
    const lower = m.Mask{ .components = &.{gradient}, .edits = .{ .exposure = -1 } };
    const raise = m.Mask{ .components = &.{gradient}, .amount = 50, .edits = .{ .exposure = 2 } };
    var masks = [_]m.Mask{ lower, raise };
    var set = try m.Set.init(&masks);
    defer set.deinit();
    try std.testing.expect(!sg_masks_change_exposure(&set, true));
    masks[1].amount = 100;
    try std.testing.expect(!sg_masks_change_exposure(&set, true));
    masks[1].invert = true;
    try std.testing.expect(sg_masks_change_exposure(&set, true));
    masks[1].invert = false;
    masks[1].enabled = false;
    try std.testing.expect(sg_masks_change_exposure(&set, true));
}

test "the red overlay is drawn again for every change of its shape, and only for those" {
    const area = m.Component{ .shape = .{ .radial = .{ .centre = .{ 0.4, 0.5 }, .radii = .{ 0.2, 0.3 } } } };
    var moved = area;
    moved.shape.radial.centre[0] = 0.6;
    var inverted = area;
    inverted.invert = true;
    var taken = area;
    taken.combine = .subtract;
    const before = [_]m.Mask{.{ .components = &.{ area, area } }};
    var old = try m.Set.init(&before);
    defer old.deinit();
    for ([_]struct { bool, m.Mask }{
        .{ true, .{ .components = &.{ area, area }, .amount = 30, .edits = .{ .exposure = 1 } } },
        .{ false, .{ .components = &.{ area, moved } } },
        .{ false, .{ .components = &.{ area, inverted } } },
        .{ false, .{ .components = &.{ area, taken } } },
        .{ false, .{ .components = &.{area} } },
        .{ false, .{ .components = &.{ area, area }, .invert = true } },
        .{ false, .{ .components = &.{ area, area }, .limit = .{} } },
    }) |change| {
        const after = [_]m.Mask{change[1]};
        var new = try m.Set.init(&after);
        defer new.deinit();
        try expectEqual(change[0], sg_masks_same_coverage(&old, &new, 0));
    }
}

test "mask changes keep IDs through reorder and reshape, and copies get their own" {
    var s = Session{};
    defer record.sg_masks_release(s.set);
    try s.send(.{ .action = .new, .gradient = &slope });
    try s.send(.{ .action = .append, .mask = 0, .gradient = &oval, .combine = 1 });
    try expectEqual([2]usize{ 0, 1 }, .{ s.mask, s.part });
    try s.send(.{ .action = .slide, .slider = 2, .value = -0.35 });
    try expectEqual(-0.35, sg_masks_value(s.set, 0, 2));
    try s.send(.{ .action = .duplicate });
    try expectEqual(1, s.mask);
    const masks = s.set.?.masks;
    try std.testing.expectEqualStrings("Mask 1 copy", masks[1].name);
    try expect(!std.mem.eql(u8, masks[0].id, masks[1].id) and !std.mem.eql(u8, masks[0].components[1].id, masks[1].components[1].id));
    const first = try std.testing.allocator.dupe(u8, masks[0].id);
    defer std.testing.allocator.free(first);
    try s.send(.{ .action = .reorder, .mask = 0, .to = 1 });
    try std.testing.expectEqualStrings(first, s.set.?.masks[1].id);
    try s.send(.{ .action = .reshape, .mask = 1, .part = 0, .gradient = &oval });
    try std.testing.expectEqualStrings(first, s.set.?.masks[1].id);
    try expectEqual(-0.35, sg_masks_value(s.set, 1, 2));
    // A new mask never reuses a number, and the subtraction left alone must start the selection.
    try s.send(.{ .action = .new, .gradient = &slope });
    try std.testing.expectEqualStrings("Mask 2", s.set.?.masks[2].name);
    try s.send(.{ .action = .delete_part, .mask = 0, .part = 0 });
    try expectEqual(.add, s.set.?.masks[0].components[0].combine);
    try s.send(.{ .action = .delete_part, .mask = 0, .part = 0 });
    try expectEqual(2, sg_masks_count(s.set));
    const refused = [_]Change{
        .{ .action = .new },                                      .{ .action = .delete, .mask = 2 },
        .{ .action = .reorder, .mask = 0, .to = 2 },              .{ .action = .combine, .mask = 0, .part = 0, .combine = 1 },
        .{ .action = .amount, .value = 201 },                     .{ .action = .slide, .slider = 2, .value = 6 },
        .{ .action = .slide, .slider = 99 },                      .{ .action = .rename, .text = .of(" \n") },
        .{ .action = .append, .gradient = &slope, .combine = 3 }, .{ .action = .amount, .value = std.math.nan(f64) },
        .{ .action = @fromBackingInt(77) },
    };
    for (refused) |change| try s.refuse(2, change);
}

test "locked masks move and delete without losing a byte, newer records refuse every change" {
    const data = "{\"dabs\":[\"d 0.1 0.2\"],\"é\":1}";
    const text = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .version = 1, .masks = .{.{ .id = "b", .name = "Hair", .unsupported = .{ .kind = "brush", .data = data }, .components = .{} }} }, .{});
    defer std.testing.allocator.free(text);
    var s = Session{};
    defer record.sg_masks_release(s.set);
    try expectEqual(0, record.sg_masks_read(text.ptr, text.len, &s.set));
    var next: ?*m.Set = null;
    for ([_]Action{ .append, .reshape, .combine, .invert_part, .delete_part, .duplicate, .rename, .enable, .invert, .amount, .slide, .reset }) |action|
        try s.refuse(3, .{ .action = action, .gradient = &slope, .text = .of("x"), .value = 1 });
    try s.send(.{ .action = .new, .gradient = &slope });
    try s.send(.{ .action = .reorder, .mask = 0, .to = 1 });
    try std.testing.expectEqualStrings(data, s.set.?.masks[1].unsupported.?.data);
    try s.send(.{ .action = .delete, .mask = 1 });
    try expectEqual(1, sg_masks_count(s.set));

    const future = "{\"version\":3}";
    var newer: ?*m.Set = null;
    try expectEqual(3, record.sg_masks_read(future, future.len, &newer));
    defer record.sg_masks_release(newer);
    try expectEqual(3, sg_masks_change(newer, &.{ .action = .new, .gradient = &slope }, &next, null, null));
    try expectEqual(3, sg_masks_sync(newer, null, s.set, false, null, &next));
    try expectEqual(null, next);
}

test "Auto Sync carries only what changed and leaves the other photo's masks alone" {
    var base = Session{};
    defer record.sg_masks_release(base.set);
    try base.send(.{ .action = .new, .gradient = &slope });
    try base.send(.{ .action = .slide, .slider = 0, .value = 1 });
    var other = Session{};
    defer record.sg_masks_release(other.set);
    // Same mask, moved and with its own contrast, plus one of its own.
    try other.send(.{ .action = .new, .gradient = &slope });
    record.sg_masks_release(other.set);
    other.set = null;
    try expectEqual(0, record.sg_masks_read(base.json().ptr, base.json().len, &other.set));
    try other.send(.{ .action = .reshape, .gradient = &oval });
    try other.send(.{ .action = .slide, .slider = 1, .value = 40 });
    try other.send(.{ .action = .new, .gradient = &oval });
    var after = Session{};
    defer record.sg_masks_release(after.set);
    try expectEqual(0, record.sg_masks_read(base.json().ptr, base.json().len, &after.set));
    try after.send(.{ .action = .slide, .slider = 0, .value = -2 });
    try after.send(.{ .action = .new, .gradient = &oval });
    var result: ?*m.Set = null;
    try expectEqual(0, sg_masks_sync(other.set, base.set, after.set, false, null, &result));
    defer record.sg_masks_release(result);
    try expectEqual(3, sg_masks_count(result));
    try expectEqual([2]f64{ -2, 40 }, .{ sg_masks_value(result, 0, 0), sg_masks_value(result, 0, 1) });
    try expect(result.?.masks[0].components[0].shape == .radial);
    var gone: ?*m.Set = null;
    try expectEqual(0, sg_masks_sync(result, after.set, null, false, null, &gone));
    defer record.sg_masks_release(gone);
    try expectEqual(1, sg_masks_count(gone));
    try std.testing.expectEqualStrings(other.set.?.masks[1].id, gone.?.masks[0].id);
}

test "Auto Sync appends to a mask without losing the other photo's own part" {
    var base = Session{};
    defer record.sg_masks_release(base.set);
    try base.send(.{ .action = .new, .gradient = &slope });
    var other = Session{};
    defer record.sg_masks_release(other.set);
    try expectEqual(0, record.sg_masks_read(base.json().ptr, base.json().len, &other.set));
    try other.send(.{ .action = .append, .gradient = &oval });
    var after = Session{};
    defer record.sg_masks_release(after.set);
    try expectEqual(0, record.sg_masks_read(base.json().ptr, base.json().len, &after.set));
    try after.send(.{ .action = .append, .gradient = &slope });
    var result: ?*m.Set = null;
    try expectEqual(0, sg_masks_sync(other.set, base.set, after.set, false, null, &result));
    defer record.sg_masks_release(result);
    const parts = result.?.masks[0].components;
    try expectEqual(3, parts.len);
    try std.testing.expectEqualStrings(other.set.?.masks[0].components[1].id, parts[1].id);
    try std.testing.expectEqualStrings(after.set.?.masks[0].components[1].id, parts[2].id);
}

test "Auto Sync edits mask parts by ID in the recipient's own order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shared = m.Component{ .id = "base", .shape = try shape(.{ .action = .new, .gradient = &slope }) };
    const own = m.Component{ .id = "own", .shape = try shape(.{ .action = .append, .gradient = &oval }) };
    for (0..3) |mode| {
        var extra = shared;
        extra.id = "new";
        extra.combine = try operation(@intCast(mode));
        const added = try mergeParts(a, &.{ shared, own }, &.{shared}, &.{ shared, extra });
        try expect(try same(a, added, &[_]m.Component{ shared, own, extra }));
        var changed = extra;
        changed.shape = own.shape;
        const moved = try mergeParts(a, added, &.{ shared, extra }, &.{ shared, changed });
        try expect(try same(a, moved, &[_]m.Component{ shared, own, changed }));
        extra.invert = true;
        const inverted = try mergeParts(a, moved, &.{ shared, added[2] }, &.{ shared, extra });
        try expect(inverted[2].invert and inverted[2].shape == .radial);
        const deleted = try mergeParts(a, inverted, &.{ shared, extra }, &.{shared});
        try expect(try same(a, deleted, &[_]m.Component{ shared, own }));
    }
}

test "Auto Sync moves a mask to the same place on a photo stored another way up" {
    var base = Session{};
    defer record.sg_masks_release(base.set);
    try base.send(.{ .action = .new, .gradient = &slope });
    try base.send(.{ .action = .slide, .slider = 0, .value = 1 });
    // The other photo has the same mask, as after a preset, below one of its own.
    var own = Session{};
    defer record.sg_masks_release(own.set);
    try own.send(.{ .action = .new, .gradient = &oval });
    try own.send(.{ .action = .slide, .slider = 0, .value = -1 });
    var sideways: ?*m.Set = null;
    try expectEqual(0, sg_masks_stored(own.set, 6, &sideways));
    defer record.sg_masks_release(sideways);
    var target: ?*m.Set = null;
    try expectEqual(0, sg_masks_add(sideways, base.set, &target));
    defer record.sg_masks_release(target);
    var after = Session{};
    defer record.sg_masks_release(after.set);
    try expectEqual(0, record.sg_masks_read(base.json().ptr, base.json().len, &after.set));
    try after.send(.{ .action = .reshape, .gradient = &.{ .kind = 0, .a = .{ .x = 0.2, .y = 0.3 }, .b = .{ .x = 0.7, .y = 0.6 }, .angle = 0, .feather = 0 } });
    try after.send(.{ .action = .new, .gradient = &oval });
    try after.send(.{ .action = .slide, .mask = 1, .slider = 0, .value = 1 });
    var result: ?*m.Set = null;
    try expectEqual(0, sg_masks_sync(target, base.set, after.set, false, null, &result));
    defer record.sg_masks_release(result);
    try expectEqual(6, result.?.orientation);
    try expectEqual(3, sg_masks_count(result));
    const w = 90;
    const h = 61;
    for ([_]?*m.Set{ after.set, result }) |set| try expectEqual(0, record.sg_masks_prepare(set, w, h));
    for (after.set.?.frame.layers, result.?.frame.layers[1..]) |want, got| {
        for (0..w * h) |i| try std.testing.expectApproxEqAbs(want.coverage(i), got.coverage(i), 0.0005);
    }
}

test "a preset's masks join the photo's own, once" {
    const read = struct {
        fn read(text: []const u8) !?*m.Set {
            var set: ?*m.Set = null;
            try expectEqual(0, record.sg_masks_read(text.ptr, text.len, &set));
            return set;
        }
    }.read;
    const tail = "\"components\":[{\"id\":\"import-0\",\"shape\":{\"linear\":{\"start\":[0.5,0.2],\"end\":[0.5,0.8]}}}]}]}";
    const mine = try read("{\"version\":1,\"orientation\":1,\"masks\":[{\"id\":\"import-0\",\"name\":\"Mine\"," ++ tail);
    defer record.sg_masks_release(mine);
    const theirs = try read("{\"version\":1,\"orientation\":1,\"masks\":[{\"id\":\"import-0\",\"name\":\"Theirs\"," ++ tail);
    defer record.sg_masks_release(theirs);
    // Already saved projects keep their positional IDs. Only a matching
    // pre-edit correction is safe to remove.
    var kept: ?*m.Set = null;
    try expectEqual(0, sg_masks_sync(mine, theirs, null, false, null, &kept));
    defer record.sg_masks_release(kept);
    try expectEqual(1, sg_masks_count(kept));
    try std.testing.expectEqualStrings("Mine", kept.?.masks[0].name);
    var first: ?*m.Set = null;
    try expectEqual(0, sg_masks_add(mine, theirs, &first));
    defer record.sg_masks_release(first);
    try expectEqual(2, first.?.masks.len);
    try expect(std.mem.eql(u8, first.?.masks[0].name, "Mine") and std.mem.eql(u8, first.?.masks[0].id, "import-0"));
    try expect(std.mem.eql(u8, first.?.masks[1].name, "Theirs") and !std.mem.eql(u8, first.?.masks[1].id, "import-0"));
    var again: ?*m.Set = null;
    try expectEqual(0, sg_masks_add(first, theirs, &again));
    defer record.sg_masks_release(again);
    try expectEqual(2, again.?.masks.len);
}

test "a preset's masks keep their place on a photo stored another way up" {
    const read = struct {
        fn read(orientation: u8, masks: []const u8) !?*m.Set {
            var text: [2048]u8 = undefined;
            const json = try std.fmt.bufPrint(&text, "{{\"version\":1,\"orientation\":{d},\"masks\":[{s}]}}", .{ orientation, masks });
            var set: ?*m.Set = null;
            try expectEqual(0, record.sg_masks_read(json.ptr, json.len, &set));
            return set;
        }
    }.read;
    const own = "{\"id\":\"own\",\"edits\":{\"exposure\":1},\"components\":[{\"id\":\"a\",\"shape\":{\"linear\":{\"start\":[0.1,0.2],\"end\":[0.3,0.9]}}}]}";
    const preset =
        \\{"id":"sky","edits":{"exposure":1},"components":[{"id":"a","shape":{"linear":{"start":[0.2,0.3],"end":[0.6,0.8]}}}]},
        \\{"id":"oval","edits":{"exposure":1},"components":[{"id":"a","shape":{"radial":{"centre":[0.3,0.4],"radii":[0.3,0.12],"angle":34}}}]},
        \\{"id":"corner","edits":{"exposure":1},"components":[{"id":"a","shape":{"radial":{"centre":[0.6,0.4],"radii":[0.3,0.2],"diagonal":true,"angle":-340}}}]},
        \\{"id":"both","edits":{"exposure":1},"components":[{"id":"g","shape":{"group":[{"id":"a","shape":{"linear":{"start":[0.9,0.1],"end":[0.2,0.4]}}},{"id":"b","combine":"subtract","shape":{"radial":{"centre":[0.7,0.2],"radii":[0.2,0.1],"angle":60}}}]}}]}
    ;
    const w = 90;
    const h = 61;
    for ([_]u8{ 1, 6 }) |from| for (1..9) |to| {
        const added = try read(from, preset);
        defer record.sg_masks_release(added);
        const target = try read(@intCast(to), own);
        defer record.sg_masks_release(target);
        var both: ?*m.Set = null;
        try expectEqual(0, sg_masks_add(target, added, &both));
        defer record.sg_masks_release(both);
        try expectEqual(@as(u8, @intCast(to)), both.?.orientation);
        for ([_]?*m.Set{ added, target, both }) |set| try expectEqual(0, record.sg_masks_prepare(set, w, h));
        for (0..w * h) |i| {
            try expectEqual(target.?.frame.layers[0].coverage(i), both.?.frame.layers[0].coverage(i));
            for (added.?.frame.layers, both.?.frame.layers[1..]) |want, got| try std.testing.expectApproxEqAbs(want.coverage(i), got.coverage(i), 0.0005);
        }
        var again: ?*m.Set = null;
        try expectEqual(0, sg_masks_add(both, added, &again));
        defer record.sg_masks_release(again);
        try expectEqual(5, again.?.masks.len);
        // Copied back, they are the masks the first photo already has.
        var back: ?*m.Set = null;
        try expectEqual(0, sg_masks_add(added, both, &back));
        defer record.sg_masks_release(back);
        try expectEqual(5, back.?.masks.len);
    };
    const sideways = try read(6, preset);
    defer record.sg_masks_release(sideways);
    var alone: ?*m.Set = null;
    try expectEqual(0, sg_masks_add(null, sideways, &alone));
    defer record.sg_masks_release(alone);
    try expectEqual(6, alone.?.orientation);
}

test "outlines lie on the weights they stand for, and a grip never jumps" {
    const d = @import("develop.zig");
    const settings = d.Settings{ .crop = .{ 0.1, 0.08, 0.93, 0.9 }, .straighten = -4, .turns = 1, .distortion = 22, .vertical = 15 };
    const view = View{ .width = 900, .height = 600, .settings = &settings, .orientation = 1 };
    const size = try @import("geometry.zig").dimensions(900, 600, settings);
    for ([_]Gradient{ slope, oval }) |g| {
        var s = Session{};
        defer record.sg_masks_release(s.set);
        try s.send(.{ .action = .new, .gradient = &g });
        const weights = try std.testing.allocator.alloc(f32, size[0] * size[1]);
        defer std.testing.allocator.free(weights);
        try expectEqual(0, handles.sg_masks_overlay(s.set, 0, &view, weights.ptr, weights.len));
        var points: [3 * run]Point = undefined;
        try expectEqual(0, sg_mask_outline(&view, &g, &points, points.len));
        var checked: usize = 0;
        var seen: [3]f32 = @splat(-1);
        for (points, 0..) |p, i| {
            if (!(p.x >= 2 and p.y >= 2 and p.x < @as(f64, @floatFromInt(size[0] - 2)) and p.y < @as(f64, @floatFromInt(size[1] - 2)))) continue;
            const at = @as(usize, @intFromFloat(p.y)) * size[0] + @as(usize, @intFromFloat(p.x));
            // Every point of one line has the same weight, whatever the falloff.
            const same_line = &seen[i / run];
            if (same_line.* < 0) same_line.* = weights[at];
            try std.testing.expectApproxEqAbs(same_line.*, weights[at], 0.03);
            checked += 1;
        }
        try expect(checked > 60);
        if (g.kind == 0) try expect(seen[0] > 0.98 and seen[2] < 0.02) else try expect(seen[1] > 0.5 and seen[0] < 0.3);
        // Press on every grip, off centre by a few pixels, and let go without moving.
        const now = marks(&view, &g).?;
        for ([_]Grip{ .move, .first, .second, .rotate, .first_line, .second_line }) |grip| {
            var moved = g;
            const start = Point{ .x = now.first.x + 3, .y = now.first.y - 2 };
            try expectEqual(0, sg_mask_pull(&view, &moved, @backingInt(grip), start, start, false));
            inline for (.{ "a", "b" }) |field| {
                try std.testing.expectApproxEqAbs(@field(g, field).x, @field(moved, field).x, 1e-6);
                try std.testing.expectApproxEqAbs(@field(g, field).y, @field(moved, field).y, 1e-6);
            }
        }
        try expectEqual(1, sg_mask_grip(&view, &g, now.move, 8));
        if (opposite(&view, &g)) |far| {
            try expectEqual(@as(c_int, @backingInt(Grip.first_opposite)), sg_mask_grip(&view, &g, far.first, 8));
            // Dragging the far end outwards widens the oval by the same amount.
            var wider = g;
            const away = Point{ .x = far.first.x + (far.first.x - now.move.x) * 0.25, .y = far.first.y + (far.first.y - now.move.y) * 0.25 };
            try expectEqual(0, sg_mask_pull(&view, &wider, @backingInt(Grip.first_opposite), far.first, away, false));
            try expect(wider.b.x > g.b.x * 1.15 and wider.b.x < g.b.x * 1.35 and wider.b.y == g.b.y);
        }
    }
}

test "an imported corner becomes the same oval, and editing it stores ordinary radii" {
    const text = "{\"version\":1,\"orientation\":6,\"masks\":[{\"id\":\"a\",\"components\":[{\"id\":\"b\",\"shape\":{\"radial\":{\"centre\":[0.5,0.5],\"radii\":[0.3,0.2],\"diagonal\":true,\"angle\":25}}}]}]}";
    var s = Session{};
    defer record.sg_masks_release(s.set);
    try expectEqual(0, record.sg_masks_read(text, text.len, &s.set));
    const view = View{ .width = 300, .height = 450, .settings = null, .orientation = 6 };
    var before: [300 * 450]f32 = undefined;
    var after: [300 * 450]f32 = undefined;
    try expectEqual(0, handles.sg_masks_overlay(s.set, 0, &view, &before, before.len));
    var part: Part = undefined;
    try expect(sg_masks_part(s.set, 0, 0, 300, 450, &part));
    try s.send(.{ .action = .reshape, .gradient = &part.gradient });
    try expect(!s.set.?.masks[0].components[0].shape.radial.diagonal);
    try expectEqual(0, handles.sg_masks_overlay(s.set, 0, &view, &after, after.len));
    for (before, after) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-3);
}

test "limited mask round trips, changing From alone leaves the other photo's To alone" {
    var base = Session{};
    defer record.sg_masks_release(base.set);
    try base.send(.{ .action = .new, .gradient = &slope });
    try base.send(.{ .action = .limit, .limited = true, .limit = .{ .low = 25, .high = 85 } });
    var other = Session{};
    defer record.sg_masks_release(other.set);
    try expectEqual(0, record.sg_masks_read(base.json().ptr, base.json().len, &other.set));
    try other.send(.{ .action = .limit, .limited = true, .limit = .{ .low = 25, .high = 65 } });
    var after = Session{};
    defer record.sg_masks_release(after.set);
    try expectEqual(0, record.sg_masks_read(base.json().ptr, base.json().len, &after.set));
    try after.send(.{ .action = .limit, .limited = true, .limit = .{ .low = 35, .high = 85 } });
    var result: ?*m.Set = null;
    try expectEqual(0, sg_masks_sync(other.set, base.set, after.set, false, null, &result));
    defer record.sg_masks_release(result);
    try expectEqual(m.Range{ .low = 35, .high = 65 }, result.?.masks[0].limit.?);
    try base.refuse(2, .{ .action = .limit, .limited = true, .limit = .{ .count = 6 } });
    try base.send(.{ .action = .limit });
    try expect(std.mem.indexOf(u8, base.json(), "\"limit\"") == null);
    try expect(std.mem.indexOf(u8, base.json(), "\"version\":1") != null);
}

test "Auto Sync changing From alone keeps a colour selection on another photo" {
    var base = Session{};
    defer record.sg_masks_release(base.set);
    try base.send(.{ .action = .new, .gradient = &slope });
    try base.send(.{ .action = .limit, .limited = true, .limit = .{ .low = 20, .high = 77 } });
    var other = Session{};
    defer record.sg_masks_release(other.set);
    try expectEqual(0, record.sg_masks_read(base.json().ptr, base.json().len, &other.set));
    var colour = m.Range{ .width = 32, .count = 1 };
    colour.picks[0] = .{ 207, 35, 21 };
    try other.send(.{ .action = .limit, .limited = true, .limit = colour });
    var after = Session{};
    defer record.sg_masks_release(after.set);
    try expectEqual(0, record.sg_masks_read(base.json().ptr, base.json().len, &after.set));
    try after.send(.{ .action = .limit, .limited = true, .limit = .{ .low = 40, .high = 77 } });
    var result: ?*m.Set = null;
    try expectEqual(0, sg_masks_sync(other.set, base.set, after.set, false, null, &result));
    defer record.sg_masks_release(result);
    try expectEqual(colour, result.?.masks[0].limit.?);
}

test "Auto Sync respects the recipient's limit kind and only changes the selected control" {
    const light = m.Range{ .low = 20, .high = 77 };
    const other = m.Range{ .low = 16, .high = 67 };
    var red = m.Range{ .width = 32 };
    try red.add(.{ 207, 35, 21 });
    var pair = red;
    try pair.add(.{ 25, 19, 201 });
    var broad = pair;
    broad.width = 80;
    var wide_red = red;
    wide_red.width = 80;

    const Case = struct { before: ?m.Range, after: ?m.Range, own: ?m.Range, want: ?m.Range };
    for ([_]Case{
        .{ .before = light, .after = .{ .low = 20, .high = 52 }, .own = other, .want = .{ .low = 16, .high = 52 } },
        .{ .before = light, .after = .{ .low = 20, .high = 52 }, .own = red, .want = red },
        .{ .before = light, .after = other, .own = null, .want = null },
        .{ .before = red, .after = wide_red, .own = light, .want = light },
        .{ .before = red, .after = wide_red, .own = null, .want = null },
        .{ .before = red, .after = wide_red, .own = pair, .want = broad },
        .{ .before = red, .after = pair, .own = light, .want = light },
        .{ .before = pair, .after = red, .own = light, .want = light },
        .{ .before = red, .after = pair, .own = wide_red, .want = broad },
        .{ .before = pair, .after = red, .own = broad, .want = wide_red },
        .{ .before = light, .after = null, .own = red, .want = null },
        .{ .before = null, .after = light, .own = red, .want = light },
        .{ .before = light, .after = red, .own = other, .want = .{ .count = 1, .picks = red.picks } },
    }) |case| {
        var before = try m.Set.init(&.{.{ .id = "sky", .components = &.{}, .limit = case.before }});
        defer before.deinit();
        var after = try m.Set.init(&.{.{ .id = "sky", .components = &.{}, .limit = case.after }});
        defer after.deinit();
        var own = try m.Set.init(&.{.{ .id = "sky", .components = &.{}, .limit = case.own }});
        defer own.deinit();
        var result: ?*m.Set = null;
        try expectEqual(0, sg_masks_sync(&own, &before, &after, false, null, &result));
        defer record.sg_masks_release(result);
        try expectEqual(case.want, result.?.masks[0].limit);
        var missing: ?*m.Set = null;
        try expectEqual(0, sg_masks_sync(null, &before, &after, false, null, &missing));
        defer record.sg_masks_release(missing);
        try expectEqual(0, sg_masks_count(missing));
    }
}

test "Auto Sync leaves a skipped photo's exact saved mask untouched" {
    const bytes =
        \\{"version":1,"masks":[{"id":"sky","components":[]}]}
    ;
    var own = Session{};
    defer record.sg_masks_release(own.set);
    try expectEqual(0, record.sg_masks_read(bytes.ptr, bytes.len, &own.set));
    var before = try m.Set.init(&.{.{ .id = "sky", .components = &.{}, .limit = .{ .low = 20 } }});
    defer before.deinit();
    var after = try m.Set.init(&.{.{ .id = "sky", .components = &.{}, .limit = .{ .low = 40 } }});
    defer after.deinit();
    var result = Session{};
    defer record.sg_masks_release(result.set);
    try expectEqual(0, sg_masks_sync(own.set, &before, &after, false, null, &result.set));
    try std.testing.expectEqualStrings(bytes, result.json());
}
