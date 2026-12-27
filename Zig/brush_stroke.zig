//! A lift freezes settings and upright points. A new run begins after
//! leaving the photo. Runs share the same pre-stroke coverage.
const std = @import("std");
const alpha = @import("subject.zig");
const b = @import("brush.zig");
const handles = @import("mask_handles.zig");
const alloc = std.heap.c_allocator;
const Head = b.Head;
const Point = b.Point;
const Settings = b.Settings;
pub const max_stroke = 1 << 20;
pub const max_edit = 64 << 20;
const invalid = error.DamagedBrush;

// Little-endian radius, feather, signed flow, Follow edges, then runs
// of (count, x/y/pressure triples). The first centre anchors each run.
comptime {
    if (@import("builtin").cpu.arch.endian() != .little or @sizeOf(Settings) != 16 or @sizeOf(Point) != 12) @compileError("Brush layout");
}

pub fn digest(parent: ?Head, data: []const u8, subject: bool) Head {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(&.{if (subject) 2 else @intFromBool(parent != null)});
    if (parent) |p| hash.update(&p);
    hash.update(data);
    return hash.finalResult();
}

pub fn visit(data: []const u8, canvas: ?b.Canvas, id: u32) !Settings {
    if (data.len < 32 or data.len > max_stroke) return invalid;
    var s: Settings = undefined;
    @memcpy(std.mem.asBytes(&s), data[0..16]);
    if (!s.valid()) return invalid;
    var rest = data[16..];
    while (rest.len != 0) {
        if (rest.len < 4) return invalid;
        const n = std.mem.readInt(u32, rest[0..4], .little);
        rest = rest[4..];
        if (n == 0 or n > rest.len / 12) return invalid;
        const points = std.mem.bytesAsSlice(Point, rest[0 .. n * 12]);
        for (points) |p| if (!b.unit(p.x) or !b.unit(p.y) or !b.unit(p.pressure)) return invalid;
        if (canvas) |target| try target.paint(id, s, @alignCast(points), true);
        rest = rest[n * 12 ..];
    }
    return s;
}

// Each retained head owns one reference to its parent. Release iteratively
// even for a very long series of clicks. No bitmap belongs to a snapshot.
pub const Node = struct {
    refs: std.atomic.Value(usize) = .init(1),
    key: Head,
    parent: ?*Node,
    data: []const u8,
    total: usize,
    guided: bool,
    is_subject: bool = false,

    pub fn subject(bytes: []const u8) !*Node {
        const node = try alloc.create(Node);
        errdefer alloc.destroy(node);
        node.* = .{ .parent = null, .key = digest(null, bytes, true), .data = try alloc.dupe(u8, bytes), .total = bytes.len, .guided = false, .is_subject = true };
        return node;
    }

    pub fn create(parent: ?*Node, bytes: []const u8) !*Node {
        const total = if (parent) |p| p.total else 0;
        if (bytes.len > max_stroke or bytes.len > max_edit - total) return error.BrushLimit;
        const s = try visit(bytes, null, 0);
        const node = try alloc.create(Node);
        errdefer alloc.destroy(node);
        const data = try alloc.dupe(u8, bytes);
        node.* = .{ .parent = if (parent) |p| p.retain() else null, .key = digest(if (parent) |p| p.key else null, data, false), .data = data, .total = total + bytes.len, .guided = s.follow != 0 or (parent != null and parent.?.guided) };
        return node;
    }

    pub fn retain(self: *Node) *Node {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *Node) void {
        var current: ?*Node = self;
        while (current) |node| {
            if (node.refs.fetchSub(1, .acq_rel) != 1) break;
            current = node.parent;
            alloc.free(node.data);
            alloc.destroy(node);
        }
    }

    pub fn replay(self: *Node, canvas: b.Canvas) !u32 {
        var stack: std.ArrayList(*Node) = .empty;
        defer stack.deinit(alloc);
        var current: ?*Node = self;
        while (current) |node| : (current = node.parent) try stack.append(alloc, node);
        var serial: u32 = 0;
        while (stack.pop()) |node| {
            serial += 1;
            _ = try visit(node.data, canvas, serial);
            if (serial % 128 == 0) try canvas.submit();
        }
        try canvas.submit();
        return serial;
    }
};

pub const Drag = struct {
    canvas: b.Canvas,
    dirty: b.Region = .{},
    serial: u32 = 0,
    settings: Settings = undefined,
    bytes: std.ArrayList(u8) = .empty,
    run: ?usize = null,
    last: Point = undefined,

    pub fn begin(self: *Drag, s: Settings) !void {
        if (!s.valid() or (s.follow != 0 and self.canvas.guide == null)) return invalid;
        self.settings = s;
        self.serial += 1;
        self.run = null;
        self.bytes.clearRetainingCapacity();
        try self.bytes.appendSlice(alloc, std.mem.asBytes(&s));
    }

    pub fn input(self: *Drag, view: handles.View, pos: handles.P, pressure: f32) !void {
        if (view.width != self.canvas.width or view.height != self.canvas.height or self.bytes.items.len < 16 or
            !b.unit(pressure) or !(@abs(pos.x) <= 1e12 and @abs(pos.y) <= 1e12)) return invalid;
        var upright = view;
        upright.orientation = 1;
        const map = try handles.Map.init(upright);
        const src = map.photo(pos.vec(), true) orelse {
            self.run = null;
            return;
        };
        const xy = src / map.aspect;
        const point = Point{ .x = @floatCast(xy[0]), .y = @floatCast(xy[1]), .pressure = pressure };
        if (!b.unit(point.x) or !b.unit(point.y)) {
            self.run = null;
            return;
        }
        const first = self.run == null;
        const needed: usize = if (first) 16 else 12;
        if (self.bytes.items.len > max_stroke - needed) return error.BrushLimit;
        try self.bytes.ensureUnusedCapacity(alloc, needed);
        if (first) {
            self.run = self.bytes.items.len;
            self.bytes.appendSliceAssumeCapacity(&.{ 0, 0, 0, 0 });
            self.last = point;
        }
        self.bytes.appendSliceAssumeCapacity(std.mem.asBytes(&point));
        const run = self.bytes.items[self.run.?..];
        std.mem.writeInt(u32, run[0..4], @intCast((run.len - 4) / 12), .little);
        const pair = [_]Point{ self.last, point };
        try self.canvas.paint(self.serial, self.settings, if (first) pair[1..] else &pair, first);
        try self.canvas.submit();
        self.last = point;
    }

    pub fn deinit(self: *Drag) void {
        self.bytes.deinit(alloc);
        self.canvas.deinit();
    }
};

const m = @import("masks.zig");
const Roots = std.AutoHashMapUnmanaged(Head, *Node);
pub const Book = struct {
    roots: Roots = .empty,
    missing: bool = false,
    has_subject: bool = false,

    pub fn deinit(self: *Book) void {
        var values = self.roots.valueIterator();
        while (values.next()) |node| node.*.release();
        self.roots.deinit(alloc);
    }

    // A single chain has a cached total. Count shared prefixes just
    // once when a copy has diverged from its original.
    pub fn check(self: *const Book) !void {
        if (self.roots.count() <= 1) return;
        var seen: std.AutoHashMapUnmanaged(Head, void) = .empty;
        defer seen.deinit(alloc);
        var total: usize = 0;
        var values = self.roots.valueIterator();
        while (values.next()) |root| {
            var current: ?*Node = root.*;
            while (current) |node| : (current = node.parent) {
                if ((try seen.getOrPut(alloc, node.key)).found_existing) break;
                total += node.data.len;
                if (total > max_edit) return error.BrushLimit;
            }
        }
    }

    fn add(self: *Book, parts: []const m.Component, source: anytype) anyerror!void {
        for (parts) |part| switch (part.shape) {
            .group => |items| try self.add(items, source),
            .brush, .subject => |text| {
                const key = try b.head(text);
                const subject = part.shape == .subject;
                self.has_subject = self.has_subject or subject;
                if (self.roots.get(key)) |old| {
                    if (old.is_subject != subject) return invalid;
                    continue;
                }
                try self.roots.ensureUnusedCapacity(alloc, 1);
                const node = if (subject) try source.getSubject(key) orelse {
                    self.missing = true;
                    continue;
                } else try source.get(key);
                if (node.is_subject != subject) {
                    node.release();
                    return invalid;
                }
                self.roots.putAssumeCapacity(key, node);
            },
            else => {},
        };
    }
    pub fn collect(set: *const m.Set, source: anytype) !?*Book {
        var book: Book = .{};
        errdefer book.deinit();
        for (set.masks) |mask| try book.add(mask.components, source);
        if (!book.missing and book.roots.count() == 0) return null;
        try book.check();
        const result = try alloc.create(Book);
        result.* = book;
        return result;
    }
};

const Sources = struct {
    first: ?*const Book,
    other: ?*const Book,
    lift: ?*Node,
    fn getSubject(self: Sources, key: Head) !?*Node {
        return self.get(key) catch |err| if (self.first != null and self.first.?.missing) null else err;
    }
    fn get(self: Sources, key: Head) !*Node {
        if (self.lift) |n| if (std.mem.eql(u8, &n.key, &key)) return n.retain();
        for ([_]?*const Book{ self.first, self.other }) |src| if (src) |book| {
            if (book.roots.get(key)) |node| return node.retain();
        };
        return error.MissingBrush;
    }
};

pub export fn sg_brush_select(set: *const m.Set, first: ?*const Book, other: ?*const Book, lift: ?*Node, out: *?*Book) c_int {
    out.* = Book.collect(set, Sources{ .first = first, .other = other, .lift = lift }) catch |err| return if (err == error.BrushLimit) 5 else 2;
    return 0;
}

pub export fn sg_has_subject(book: *const Book) bool {
    return book.has_subject;
}
pub export fn sg_subject_missing(book: *const Book) bool {
    return book.missing;
}
pub export fn sg_brush_release(book: *Book) void {
    book.deinit();
    alloc.destroy(book);
}
pub export fn sg_brush_guided(book: *const Book) bool {
    var it = book.roots.valueIterator();
    while (it.next()) |node| if (node.*.guided) return true;
    return false;
}

pub export fn sg_brush_open(w: u32, h: u32, guide: ?[*]const [4]u8, parent: ?*Node) ?*Drag {
    const drag = alloc.create(Drag) catch return null;
    drag.* = .{ .canvas = b.Canvas.init(w, h, guide) catch {
        alloc.destroy(drag);
        return null;
    } };
    if (parent) |node| drag.serial = node.replay(drag.canvas) catch {
        sg_brush_close(drag);
        return null;
    };
    drag.canvas.dirty = &drag.dirty;
    return drag;
}
pub export fn sg_brush_close(drag: *Drag) void {
    drag.deinit();
    alloc.destroy(drag);
}
pub export fn sg_brush_down(drag: *Drag, s: Settings) bool {
    drag.begin(s) catch return false;
    return true;
}
pub export fn sg_brush_input(drag: *Drag, view: *const handles.View, pos: handles.P, pressure: f32) c_int {
    drag.input(view.*, pos, pressure) catch |err| return if (err == error.BrushLimit) 5 else 2;
    return 0;
}
pub export fn sg_brush_lift(drag: *Drag, parent: ?*Node, out: *?*Node) c_int {
    out.* = null;
    if (drag.bytes.items.len <= 16) return 0;
    out.* = Node.create(parent, drag.bytes.items) catch |err| return if (err == error.BrushLimit) 5 else 2;
    drag.bytes.clearRetainingCapacity();
    return 0;
}
pub export fn sg_brush_node_release(node: *Node) void {
    node.release();
}

pub export fn sg_brush_parent(set: *const m.Set, book: *const Book, mask: usize, index: usize) ?*Node {
    if (mask >= set.masks.len or index >= set.masks[mask].components.len) return null;
    const part = set.masks[mask].components[index];
    if (part.shape != .brush) return null;
    return book.roots.get(b.head(part.shape.brush) catch return null);
}

// A live set borrows the active plane in place of its eventual hash.
// Do not publish or save the placeholder.
pub const pending: Head = @splat(0);
fn uses(parts: []const m.Component, key: Head) bool {
    for (parts) |part| switch (part.shape) {
        .group => |items| if (uses(items, key)) return true,
        .brush, .subject => |text| if (std.mem.eql(u8, &key, &(b.head(text) catch continue))) return true,
        else => {},
    };
    return false;
}

fn missingSubject(book: *const Book, parts: []const m.Component) bool {
    for (parts) |part| switch (part.shape) {
        .group => |items| if (missingSubject(book, items)) return true,
        .subject => |key| if (!book.roots.contains(b.head(key) catch return true)) return true,
        else => {},
    };
    return false;
}

pub export fn sg_brush_bind(set: *m.Set, book: ?*const Book, w: u32, h: u32, guide: ?[*]const [4]u8, live: ?*Drag) bool {
    if (set.brushes.count() != 0 or set.frame.width != 0) return false;
    const a = set.owner.allocator();
    if (live) |drag| set.brushes.put(a, pending, &drag.canvas) catch return false;
    const roots = book orelse return true;
    if (roots.missing) {
        // Disable the entire dependent layer before inversion or subtraction.
        // Keep the original record intact for recovery from a backup.
        const masks = a.dupe(m.Mask, set.masks) catch return false;
        for (masks) |*mask| if (missingSubject(roots, mask.components)) {
            mask.unsupported = .{ .kind = "Subject", .data = "" };
        };
        set.masks = masks;
    }
    var it = roots.roots.valueIterator();
    while (it.next()) |root| {
        const node = root.*;
        if (live != null) {
            for (set.masks) |mask| {
                if (uses(mask.components, node.key)) break;
            } else continue;
        }
        const plane = a.create(b.Canvas) catch return false;
        plane.* = b.Canvas.init(w, h, if (node.guided) guide else null) catch return false;
        set.owned_brushes.append(a, plane) catch {
            plane.deinit();
            return false;
        };
        if (node.is_subject) {
            alpha.draw(node.data, plane.*) catch return false;
        } else _ = node.replay(plane.*) catch return false;
        set.brushes.put(a, node.key, plane) catch return false;
    }
    return true;
}

pub export fn sg_brush_changed(set: *m.Set) void {
    set.invalidate();
}

test "brush limits and invalid stored paths fail without a partial edit" {
    const expectError = std.testing.expectError;
    const packet = try std.testing.allocator.alloc(u8, max_stroke + 1);
    defer std.testing.allocator.free(packet);
    @memset(packet, 0);
    const s = Settings{ .radius = 0.02, .feather = 0.5, .flow = 1 };
    @memcpy(packet[0..16], std.mem.asBytes(&s));
    packet[16] = 1;
    try expectError(error.BrushLimit, Node.create(null, packet));
    try expectError(error.DamagedBrush, Node.create(null, packet[0..31]));
    try expectError(error.DamagedBrush, Node.create(null, packet[0..33]));
    for ([_]usize{ 0, 4, 8, 12, 16, 20, 24, 28 }) |offset| {
        const word = packet[offset..][0..4];
        const old = word.*;
        std.mem.writeInt(u32, word, 0x7fc00000, .little);
        try expectError(error.DamagedBrush, Node.create(null, packet[0..32]));
        word.* = old;
    }
    const one = try Node.create(null, packet[0..32]);
    defer one.release();
    one.total = max_edit - 32;
    const last = try Node.create(one, packet[0..32]);
    defer last.release();
    try expectError(error.BrushLimit, Node.create(last, packet[0..32]));
}
