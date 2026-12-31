//! The shader folds this short instruction stream at each sample position.
//! No image-sized upload or maximum number of masks. Groups nest once.
const std = @import("std");
const m = @import("masks.zig");
const d = @import("develop.zig");
const tone = @import("develop_tone.zig");
const Kind = enum(u32) { header, linear, radial, begin, end, adjust, mask, brush, limit };
const Packet = extern struct {
    kind: Kind,
    count: u32 = 0,
    op: u32 = 0,
    flags: u32 = 0, // Slider bits in the header and at the start of a mask, inversion elsewhere.
    clarity_signs: u32 = 0,
    values: [17]f32 = @splat(0),
    origin: [2]u32 = @splat(0),
};
const pages = std.heap.page_allocator;
pub const Commands = struct {
    list: std.ArrayList(Packet) = .empty,
    brushes: std.ArrayList(*anyopaque) = .empty,
    active: m.Edits = .{},

    pub fn deinit(self: *Commands) void {
        self.list.deinit(pages);
        self.brushes.deinit(pages);
    }

    pub fn bytes(self: Commands) []const u8 {
        return std.mem.sliceAsBytes(self.list.items);
    }

    fn components(self: *Commands, set: *const m.Set, parts: []const m.Component, grid: m.Grid, arena: std.mem.Allocator) error{ InvalidMask, OutOfMemory }!void {
        for (parts, 0..) |part, i| {
            var packet = Packet{ .kind = undefined, .op = if (i == 0) 0 else @backingInt(part.combine), .flags = @intFromBool(part.invert) };
            if (part.shape == .group) {
                try self.list.append(pages, .{ .kind = .begin });
                try self.components(set, part.shape.group, grid, arena);
                packet.kind = .end;
            } else if (part.shape == .brush or part.shape == .subject) {
                const key = if (part.shape == .brush) part.shape.brush else part.shape.subject;
                const plane = set.brushes.get(try @import("brush.zig").head(key)) orelse return error.InvalidMask;
                if (plane.width != grid.width or plane.height != grid.height) return error.InvalidMask;
                try self.brushes.append(pages, plane.handle);
                packet.kind = .brush;
                packet.count = plane.width;
                // Byte 24 is the aligned device pointer in BrushSample.
                packet.values[1..3].* = @bitCast(plane.address);
            } else {
                const shape = try m.Selection.init(grid, part, arena);
                packet.kind = if (part.shape == .linear) .linear else .radial;
                packet.flags = @intFromBool(shape.component.invert);
                packet.values[0..4].* = .{ shape.origin[0], shape.origin[1], shape.axis[0], shape.axis[1] };
                if (part.shape == .radial) {
                    const r = shape.component.shape.radial;
                    packet.values[4..7].* = .{ r.radii[0], r.radii[1], shape.feather.scale };
                    packet.values[7..15].* = shape.feather.knots;
                }
            }
            try self.list.append(pages, packet);
        }
    }

    pub fn encode(self: *Commands, s: d.Settings, w: usize, h: usize, meter: tone.Meter) !void {
        const set = s.masks orelse return;
        if (set.locked) return error.InvalidMask;
        const grid = m.Grid.init(w, h, set.orientation);
        var header = Packet{ .kind = .header, .op = set.orientation };
        header.values[0..15].* = .{ grid.step, grid.aspect[0], grid.aspect[1], @floatCast(meter.pivot_ev), s.contrast, s.whites, s.blacks, s.highlights, s.shadows, s.texture, s.clarity, s.dehaze, s.luminance, s.sharpen, 1.4 - 0.008 * s.luma_detail };
        header.values[15] = @floatCast(meter.room());
        header.values[16] = @floatCast(meter.toe());
        try self.list.append(pages, header);
        for (set.masks, 0..) |mask, index| {
            if (!mask.active()) continue;
            const start = self.list.items.len;
            try self.list.append(pages, .{ .kind = .mask });
            try self.components(set, mask.components, grid, pages);
            // Complete the inversion before multiplying by the limit.
            if (mask.limit != null) {
                if (index >= set.limits.len) return error.InvalidMask;
                const plane = set.limits[index] orelse return error.InvalidMask;
                try self.brushes.append(pages, plane.handle);
                var limit = Packet{ .kind = .limit, .count = plane.width, .op = 2, .flags = if (mask.invert) 2 else 0 };
                limit.values[1..3].* = @bitCast(plane.address);
                if (plane.width != w or plane.height != h) {
                    limit.values[3] = @as(f32, @floatFromInt(plane.width)) / @as(f32, @floatFromInt(w));
                    limit.values[4] = @as(f32, @floatFromInt(plane.height)) / @as(f32, @floatFromInt(h));
                }
                try self.list.append(pages, limit);
            }
            var packet = Packet{ .kind = .adjust, .flags = @intFromBool(mask.invert and mask.limit == null) };
            inline for (@typeInfo(m.Edits).@"struct".field_names, 0..) |name, i| {
                const done = comptime std.mem.eql(u8, name, "noise");
                const amount = if (done and s.noise_done) 0 else mask.edits.strength(name) * mask.amount / 100;
                packet.values[i] = amount;
                if (amount != 0) {
                    @field(self.active, name) = @abs(amount);
                    self.list.items[0].flags |= 1 << i;
                    self.list.items[start].flags |= 1 << i;
                    if (comptime std.mem.eql(u8, name, "clarity")) self.list.items[0].clarity_signs |= if (amount < 0) @as(u32, 1) else 2;
                }
            }
            try self.list.append(pages, packet);
            self.list.items[start].count = @intCast(self.list.items.len - 1 - start);
        }
        self.list.items[0].count = @intCast(self.list.items.len - 1);
    }
};
