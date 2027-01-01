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

const Replay = enum { exact, footprint };

fn visit(data: []const u8, canvas: ?b.Canvas, id: u32, mode: Replay) !Settings {
    if (data.len < 32 or data.len > max_stroke) return invalid;
    var s: Settings = undefined;
    @memcpy(std.mem.asBytes(&s), data[0..16]);
    if (!s.valid()) return invalid;
    if (mode == .footprint) s.follow = 0;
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
        const s = try visit(bytes, null, 0, .exact);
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

    fn replay(self: *Node, canvas: b.Canvas, mode: Replay) !u32 {
        var stack: std.ArrayList(*Node) = .empty;
        defer stack.deinit(alloc);
        var current: ?*Node = self;
        while (current) |node| : (current = node.parent) try stack.append(alloc, node);
        var serial: u32 = 0;
        while (stack.pop()) |node| {
            serial += 1;
            _ = try visit(node.data, canvas, serial, mode);
            if (serial % 128 == 0) try canvas.submit();
        }
        try canvas.submit();
        return serial;
    }
};

pub const Drag = struct {
    // The event thread records only the settings and original points. A
    // preview can paint the same samples independently, even after a lift.
    canvas: ?b.Canvas,
    dirty: b.Region = .{},
    serial: u32 = 0,
    settings: Settings = undefined,
    bytes: std.ArrayList(u8) = .empty,
    run: ?usize = null,
    last: Point = undefined,

    pub fn begin(self: *Drag, s: Settings) !void {
        if (!s.valid() or (s.follow != 0 and self.canvas != null and self.canvas.?.guide == null)) return invalid;
        self.settings = s;
        self.serial += 1;
        self.run = null;
        self.bytes.clearRetainingCapacity();
        try self.bytes.appendSlice(alloc, std.mem.asBytes(&s));
    }

    pub fn input(self: *Drag, view: handles.View, pos: handles.P, pressure: f32) !void {
        if (self.canvas) |canvas| if (view.width != canvas.width or view.height != canvas.height) return invalid;
        if (self.bytes.items.len < 16 or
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
        if (self.canvas) |canvas| {
            try canvas.paint(self.serial, self.settings, if (first) pair[1..] else &pair, first);
            try canvas.submit();
        }
        self.last = point;
    }

    pub fn deinit(self: *Drag) void {
        self.bytes.deinit(alloc);
        if (self.canvas) |canvas| canvas.deinit();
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
                const node = (if (subject) try source.getSubject(key) else try source.getBrush(key)) orelse {
                    self.missing = true;
                    continue;
                };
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

// A preset is self-contained. Write parents before children and share every
// common prefix. Zero starts a stroke chain, maxInt marks a Subject plane.
const subject_tag = std.math.maxInt(u32);

fn pack(book: *const Book) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(alloc);
    var indices: std.AutoHashMapUnmanaged(Head, u32) = .empty;
    defer indices.deinit(alloc);
    var chain: std.ArrayList(*Node) = .empty;
    defer chain.deinit(alloc);
    var roots = book.roots.valueIterator();
    while (roots.next()) |root| {
        var next: ?*Node = root.*;
        while (next) |node| : (next = node.parent) {
            if (indices.contains(node.key)) break;
            try chain.append(alloc, node);
        }
        while (chain.pop()) |node| {
            const parent: u32 = if (node.parent) |p| indices.get(p.key).? else if (node.is_subject) subject_tag else 0;
            try bytes.appendSlice(alloc, std.mem.asBytes(&parent));
            const size: u32 = @intCast(node.data.len);
            try bytes.appendSlice(alloc, std.mem.asBytes(&size));
            try bytes.appendSlice(alloc, node.data);
            try indices.put(alloc, node.key, indices.count() + 1);
        }
    }
    return bytes.toOwnedSlice(alloc);
}

pub export fn sg_brush_pack(book: *const Book, length: *usize) ?[*]u8 {
    const bytes = pack(book) catch return null;
    length.* = bytes.len;
    return bytes.ptr;
}

fn unpack(bytes: []const u8, book: *Book) !void {
    var nodes: std.ArrayList(?*Node) = .empty;
    defer nodes.deinit(alloc);
    var rest = bytes;
    var remaining: usize = max_edit;
    while (rest.len >= 8) {
        const parent = std.mem.readInt(u32, rest[0..4], .little);
        const len = std.mem.readInt(u32, rest[4..8], .little);
        rest = rest[8..];
        if (len > rest.len or len > remaining or len < 9) break;
        const data = rest[0..len];
        rest = rest[len..];
        remaining -= len;
        try nodes.append(alloc, null);
        const node = if (parent == subject_tag) blk: {
            alpha.validate(data) catch continue;
            break :blk try Node.subject(data);
        } else blk: {
            if (parent >= nodes.items.len) continue;
            const prior = if (parent == 0) null else nodes.items[parent - 1] orelse continue;
            if (prior) |p| if (p.is_subject) continue;
            break :blk Node.create(prior, data) catch continue;
        };
        defer node.release();
        const entry = try book.roots.getOrPut(alloc, node.key);
        if (!entry.found_existing) entry.value_ptr.* = node.retain();
        nodes.items[nodes.items.len - 1] = entry.value_ptr.*;
    }
}

pub export fn sg_brush_unpack(set: *const m.Set, data: ?[*]const u8, len: usize, out: *?*Book) c_int {
    var all: Book = .{ .missing = true };
    defer all.deinit();
    if (data) |bytes| unpack(bytes[0..len], &all) catch return 4;
    // Recomputed hashes must match the exact heads in the saved edit.
    return sg_brush_select(set, &all, null, null, out);
}

const Sources = struct {
    first: ?*const Book,
    other: ?*const Book,
    lift: ?*Node,
    fn getSubject(self: Sources, key: Head) !?*Node {
        return self.getBrush(key);
    }
    fn getBrush(self: Sources, key: Head) !?*Node {
        if (self.lift) |n| if (std.mem.eql(u8, &n.key, &key)) return n.retain();
        for ([_]?*const Book{ self.first, self.other }) |src| if (src) |book| {
            if (book.roots.get(key)) |node| return node.retain();
        };
        if ((self.first != null and self.first.?.missing) or (self.other != null and self.other.?.missing)) return null;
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
pub export fn sg_mask_missing(book: *const Book, set: *const m.Set, index: usize) bool {
    return book.missing and index < set.masks.len and missingData(book, set.masks[index].components);
}
pub export fn sg_brush_incomplete(book: *const Book) bool {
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

// Only strokes contributing to the picture count for After update.
pub export fn sg_brush_changes_edges(book: *const Book, set: *const m.Set) bool {
    var it = book.roots.valueIterator();
    while (it.next()) |node| {
        if (!node.*.guided) continue;
        for (set.masks) |mask| {
            if (!mask.active() or std.meta.eql(mask.edits, m.Edits{})) continue;
            if (book.missing and missingData(book, mask.components)) continue;
            if (uses(mask.components, node.*.key)) return true;
        }
    }
    return false;
}

pub export fn sg_brush_recorder() ?*Drag {
    const drag = alloc.create(Drag) catch return null;
    drag.* = .{ .canvas = null };
    return drag;
}

pub export fn sg_brush_open(w: u32, h: u32, guide: ?[*]const [4]u8, parent: ?*Node) ?*Drag {
    const drag = alloc.create(Drag) catch return null;
    drag.* = .{ .canvas = b.Canvas.init(w, h, guide) catch {
        alloc.destroy(drag);
        return null;
    } };
    if (parent) |node| drag.serial = node.replay(drag.canvas.?, .exact) catch {
        sg_brush_close(drag);
        return null;
    };
    drag.canvas.?.dirty = &drag.dirty;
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
// Leave the visible photo and start a separate run on re-entry, still in one Undo.
pub export fn sg_brush_break(drag: *Drag) void {
    drag.run = null;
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

fn missingData(book: *const Book, parts: []const m.Component) bool {
    for (parts) |part| switch (part.shape) {
        .group => |items| if (missingData(book, items)) return true,
        .brush, .subject => |key| if (!book.roots.contains(b.head(key) catch return true)) return true,
        else => {},
    };
    return false;
}

pub export fn sg_brush_bind(set: *m.Set, book: ?*const Book, w: u32, h: u32, guide: ?[*]const [4]u8, live: ?*Drag) bool {
    return bind(set, book, w, h, guide, live, null, null);
}

// The overlay reads one layer. A group in it can use several roots.
pub export fn sg_brush_bind_layer(set: *m.Set, book: *const Book, w: u32, h: u32, guide: ?[*]const [4]u8, index: usize) bool {
    if (index >= set.masks.len) return false;
    return bind(set, book, w, h, guide, null, index, null);
}

const Guide = struct { width: u32, height: u32, pixels: [*]const [4]u8 };

pub export fn sg_brush_fit_bytes(book: *const Book, w: u32, h: u32) u64 {
    return @as(u64, w) * h * @sizeOf(u16) * book.roots.count();
}

pub export fn sg_brush_bind_fit(set: *m.Set, book: *const Book, w: u32, h: u32, native_w: u32, native_h: u32, pixels: ?[*]const [4]u8) bool {
    const guide: ?Guide = if (pixels) |p| .{ .width = native_w, .height = native_h, .pixels = p } else null;
    return bind(set, book, w, h, null, null, null, guide);
}

pub export fn sg_brush_fit_matches(owner: *const m.Set, book: *const Book) bool {
    if (book.missing or owner.brushes.count() != book.roots.count()) return false;
    var keys = book.roots.keyIterator();
    while (keys.next()) |key| if (!owner.brushes.contains(key.*)) return false;
    return true;
}

// The caller retains the owner through the draw. Only the head planes
// are borrowed. Adjustment values and component operations come from set.
pub export fn sg_brush_borrow_fit(set: *m.Set, owner: *const m.Set) bool {
    if (set.brushes.count() != 0) return false;
    set.brushes = owner.brushes.clone(set.owner.allocator()) catch return false;
    return true;
}

fn bind(set: *m.Set, book: ?*const Book, w: u32, h: u32, guide: ?[*]const [4]u8, live: ?*Drag, layer: ?usize, fit_guide: ?Guide) bool {
    if (set.brushes.count() != 0 or set.frame.width != 0) return false;
    const a = set.owner.allocator();
    if (live) |drag| {
        if (drag.canvas) |*canvas| set.brushes.put(a, pending, canvas) catch return false else return false;
    }
    const roots = book orelse return true;
    if (roots.missing) {
        // Disable the entire dependent layer before inversion or subtraction.
        // Keep the original record intact for recovery from a backup.
        const masks = a.dupe(m.Mask, set.masks) catch return false;
        for (masks) |*mask| if (missingData(roots, mask.components)) {
            mask.unsupported = .{ .kind = "Subject", .data = "" };
        };
        set.masks = masks;
    }
    var it = roots.roots.valueIterator();
    while (it.next()) |root| {
        const node = root.*;
        if (layer) |index| {
            if (!uses(set.masks[index].components, node.key)) continue;
        } else if (live != null) {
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
        } else if (node.guided and fit_guide != null) {
            const full = fit_guide.?;
            // Matching colour requires the original's neighbourhood.
            // Keep only the coverage the live picture will sample.
            const native = b.Canvas.init(full.width, full.height, full.pixels) catch return false;
            defer native.deinit();
            _ = node.replay(native, .exact) catch return false;
            if (w == full.width and h == full.height) {
                @memcpy(@constCast(plane.pixels), native.pixels);
            } else {
                alpha.resize(u16, native.pixels, full.width, full.height, plane.*) catch return false;
            }
        } else {
            // Only a thumbnail or overlay may show the stroke footprint
            // while the original loads. Develop and export need the guide.
            const mode: Replay = if (layer != null and guide == null) .footprint else .exact;
            _ = node.replay(plane.*, mode) catch return false;
        }
        set.brushes.put(a, node.key, plane) catch return false;
    }
    return true;
}

pub export fn sg_brush_changed(set: *m.Set) void {
    // A single brush reads the live canvas directly. Rebuild coverage
    // only when the stroke contributes to a precomputed combination.
    for (set.frame.layers) |layer| {
        if (layer.plane.weights.len != 0 and uses(layer.mask.components, pending)) return set.invalidate();
    }
    set.markChanged();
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
