// One main-actor model per project. Only the projection uses positions.
// Relinking replaces the key in-place without changing the session identity.
const std = @import("std");
const alloc = std.heap.c_allocator;
const Text = []const u8;
fn equal(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}
const absent = std.math.maxInt(usize);

pub const Span = extern struct {
    start: usize,
    length: usize,

    pub fn read(s: Span, bytes: [*]const u8) Text {
        return bytes[s.start..][0..s.length];
    }
};

const Record = extern struct {
    key: Span,
    digest: Span,
    folder: Span,
    credit: Span,
    albums: Span,
    search: Span,
    camera: Span,
    body: Span,
    lens: Span,
    capture: Span,
    focal: f64,
    aperture: f64,
    iso: f64,
    shutter: f64,
    rating: i64,
    flag: u8,
    master_length: usize,
    updated: bool = false,
    raw_review: bool = false,
    stack: StackID,
    shot: u32,
    raw: bool,
};

const Value = extern struct {
    text: Span = .{ .start = 0, .length = 0 },
    number: f64 = 0,
    kind: u8 = 0,

    fn order(v: Value, bytes: [*]const u8, other: Value, query: [*]const u8) std.math.Order {
        if (v.kind != other.kind) return std.math.order(v.kind, other.kind);
        return if (v.kind == 1) std.mem.order(u8, v.text.read(bytes), other.text.read(query)) else std.math.order(v.number, other.number);
    }
};
const Constraint = extern struct { low: Value, high: Value, field: u8 };
const Query = extern struct {
    term: Span,
    credit: Span,
    words: Span,
    stars: i64,
    scope: u8,
    ordering: u8,
    exact: bool,
    recursive: bool,
};
const Photo = struct {
    id: u64,
    data: Text,
    row: Record,
    offline: bool = false,
    visible: usize = absent,
    number: usize = 0,
    sibling: usize = absent,
    search_slot: usize = absent,

    fn text(self: Photo, field: Span) Text {
        return field.read(self.data.ptr);
    }

    fn value(self: Photo, field: u8) Value {
        const r = self.row;
        if (field == 0) return .{ .number = @floatFromInt(r.flag), .kind = 2 };
        if (field >= 4 and field <= 7) {
            const n = switch (field) {
                4 => r.focal,
                5 => r.aperture,
                6 => r.iso,
                else => r.shutter,
            };
            return if (n > 0 and std.math.isFinite(n)) .{ .number = n, .kind = 2 } else .{};
        }
        const s = switch (field) {
            1 => r.camera,
            2 => r.body,
            3 => r.lens,
            else => r.capture,
        };
        return if (s.length == 0) .{} else .{ .text = s, .kind = 1 };
    }

    fn matches(p: Photo, m: *const Model, q: Query, bytes: [*]const u8, ranges: []const Constraint, facet: i32, snapshot: Text) bool {
        const r = p.row;
        if (r.rating < q.stars or (q.exact and r.rating != q.stars)) return false;
        const term = q.term.read(bytes);
        switch (q.scope) {
            1 => if (r.flag != 1) return false,
            2 => if (r.flag != 2) return false,
            3 => if (r.master_length != 0 or (m.digests.get(p.text(r.digest)) orelse 0) < 2) return false,
            4 => if (!p.offline) return false,
            5 => {
                const path = p.text(r.folder);
                if (!equal(path, term) and !(q.recursive and path.len > term.len and std.mem.startsWith(u8, path, term) and (term.len == 1 or path[term.len] == '/'))) return false;
            },
            6 => {
                var albums = std.mem.splitScalar(u8, p.text(r.albums), 0);
                while (albums.next()) |name| {
                    if (equal(name, term)) break;
                } else return false;
            },
            7 => if (!r.updated) return false,
            8 => if (!r.raw_review) return false,
            else => {},
        }
        if (q.credit.length != 0 and !equal(p.text(r.credit), q.credit.read(bytes))) return false;
        for (ranges) |range| {
            if (range.field == facet) continue;
            const v = p.value(range.field);
            if (v.order(p.data.ptr, range.low, bytes) == .lt or v.order(p.data.ptr, range.high, bytes) == .gt) return false;
        }
        const search = if (r.search.length != 0) p.text(r.search) else snapshot;
        var words = std.mem.tokenizeScalar(u8, q.words.read(bytes), 0);
        while (words.next()) |word| if (std.mem.indexOf(u8, search, word) == null) return false;
        return true;
    }
};

const Model = struct {
    photos: std.ArrayList(Photo) = .empty,
    keys: std.StringHashMapUnmanaged(usize) = .empty,
    ids: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    digests: std.StringHashMapUnmanaged(usize) = .empty,
    matched: usize = 0,
    next: u64 = 1,
    append_from: u64 = std.math.maxInt(u64),
    copies: usize = 0,
    groups: std.AutoHashMapUnmanaged(StackID, Group) = .empty,
    expanded: std.AutoHashMapUnmanaged(StackID, void) = .empty,
    dirty_groups: bool = false,
    recent: std.AutoHashMapUnmanaged(u64, Recent) = .empty,

    fn removeDigest(m: *Model, photo: Photo) void {
        const digest = photo.text(photo.row.digest);
        const n = m.digests.getPtr(digest).?;
        n.* -= 1;
        if (n.* == 0) alloc.free(m.digests.fetchRemove(digest).?.key);
    }

    fn addDigest(m: *Model, p: Photo) !void {
        const digest = p.text(p.row.digest);
        if (p.row.master_length != 0 or digest.len == 0) return;
        const entry = try m.digests.getOrPut(alloc, digest);
        if (!entry.found_existing) {
            entry.key_ptr.* = try alloc.dupe(u8, digest);
            entry.value_ptr.* = 0;
        }
        entry.value_ptr.* += 1;
    }

    fn update(m: *Model, bytes: [*]const u8, records: []const Record, slots: []const usize, restoring: ?[*]const u64) !void {
        for (records, slots, 0..) |input, slot, i| {
            var r = input;
            const start = r.key.start;
            const data = try alloc.dupe(u8, bytes[start .. r.capture.start + r.capture.length]);
            const info = @typeInfo(Record).@"struct";
            inline for (info.field_names, info.field_types) |name, T| {
                if (T == Span) @field(r, name).start -= start;
            }
            var p = Photo{ .row = r, .data = data, .id = m.next };
            if (restoring != null or slot == m.photos.items.len) {
                if (r.shot != 0 or restoring != null) m.dirty_groups = true;
                if (restoring) |ids| p.id = ids[i] else m.next += 1;
                try m.ids.put(alloc, p.id, slot);
                if (r.master_length != 0) m.copies += 1;
                try m.addDigest(p);
                try m.photos.insert(alloc, slot, p);
            } else {
                const old = m.photos.items[slot];
                if (old.row.master_length == 0 and !std.mem.eql(u8, old.text(old.row.digest), p.text(r.digest))) {
                    if (old.row.digest.length != 0) m.removeDigest(old);
                    try m.addDigest(p);
                }
                p.number = old.number;
                if (old.row.shot != r.shot or !equal(&old.row.stack, &r.stack) or
                    (r.shot != 0 and r.raw != old.row.raw)) m.dirty_groups = true;
                p.id = old.id;
                p.offline = old.offline;
                _ = m.keys.remove(old.text(old.row.key));
                alloc.free(old.data);
                m.photos.items[slot] = p;
            }
            try m.keys.put(alloc, p.text(r.key), slot);
        }
        if (restoring != null) {
            for (m.photos.items[slots[0]..], slots[0]..) |p, slot| {
                m.keys.getPtr(p.text(p.row.key)).?.* = slot;
                m.ids.getPtr(p.id).?.* = slot;
            }
        }
    }
};

// A catalogue can identify a camera and a container without mounting the
// drive. Only the decoder can verify compression, crop and file integrity.
export fn sg_known_raw(camera: [*:0]const u8, format: [*:0]const u8) bool {
    const model = std.mem.trim(u8, std.mem.span(camera), " ");
    const file = std.mem.span(format);
    const dng = equal(file, "DNG");
    if (equal(model, "CANON EOS 5D MARK IV")) return dng or equal(file, "CR2");
    if (equal(model, "CANON EOS R6 MARK III")) return dng or equal(file, "CR3");
    if (equal(model, "NIKON ZR")) return equal(file, "NEF");
    if (equal(model, "ILCE-7M4")) return equal(file, "ARW");
    return dng and (equal(model, "LEICA Q3") or equal(model, "RICOH GR III") or equal(model, "IPHONE 18 PRO"));
}

export fn sg_model_create() ?*Model {
    const m = alloc.create(Model) catch return null;
    m.* = .{};
    return m;
}
export fn sg_model_destroy(m: *Model) void {
    for (m.photos.items) |p| alloc.free(p.data);
    var keys = m.digests.keyIterator();
    while (keys.next()) |key| alloc.free(key.*);
    var recent = m.recent.valueIterator();
    while (recent.next()) |entry| entry.deinit();
    clearGroups(m);
    m.groups.deinit(alloc);
    m.expanded.deinit(alloc);
    m.recent.deinit(alloc);
    m.photos.deinit(alloc);
    m.keys.deinit(alloc);
    m.ids.deinit(alloc);
    m.digests.deinit(alloc);
    alloc.destroy(m);
}
export fn sg_model_update(m: *Model, bytes: [*]const u8, records: [*]const Record, slots: [*]const usize, count: usize, restoring: ?[*]const u64) void {
    m.update(bytes, records[0..count], slots[0..count], restoring) catch @panic("out of memory");
}
export fn sg_model_mark(m: *Model, slot: usize, rating: i64, flag: u8) u64 {
    const photo = &m.photos.items[slot];
    photo.row.rating = rating;
    photo.row.flag = flag;
    return photo.id;
}
// Compact in catalogue order. Surviving photos keep their session IDs, so
// earlier undo actions and edits still resolve after another photo is removed.
export fn sg_model_remove(m: *Model, slots: [*]const usize, count: usize) void {
    m.dirty_groups = true;
    var removed: usize = 0;
    for (m.photos.items, 0..) |photo, i| {
        const key = photo.text(photo.row.key);
        if (removed < count and i == slots[removed]) {
            _ = m.keys.remove(key);
            _ = m.ids.remove(photo.id);
            if (photo.row.master_length != 0) {
                m.copies -= 1;
            } else if (photo.row.digest.length != 0) {
                m.removeDigest(photo);
            }
            if (m.recent.getPtr(photo.id)) |entry| {
                entry.deinit();
                _ = m.recent.remove(photo.id);
            }
            alloc.free(photo.data);
            removed += 1;
        } else if (removed > 0) {
            m.photos.items[i - removed] = photo;
            m.keys.getPtr(key).?.* = i - removed;
            m.ids.getPtr(photo.id).?.* = i - removed;
        }
    }
    std.debug.assert(removed == count);
    m.photos.items.len -= removed;
}

// Keep offsets into the first search snapshot stable across compaction.
// Changed and restored rows carry their own text, even during indexing.
export fn sg_model_begin_search(m: *Model) void {
    for (m.photos.items, 0..) |*p, i| p.search_slot = i;
}

export fn sg_model_slot(m: *const Model, id: u64) usize {
    return m.ids.get(id) orelse absent;
}

export fn sg_model_offline(m: *Model, slots: [*]const usize, count: usize) void {
    for (m.photos.items) |*p| p.offline = false;
    for (slots[0..count]) |slot| m.photos.items[slot].offline = true;
}
export fn sg_model_find(m: *const Model, key: [*:0]const u8, visible: bool) usize {
    const slot = m.keys.get(std.mem.span(key)) orelse return absent;
    return if (visible) m.photos.items[slot].visible else slot;
}
export fn sg_model_positions(m: *const Model, bytes: [*]const u8, keys: [*]const Span, count: usize, visible: bool, out: [*]usize) usize {
    var n: usize = 0;
    for (keys[0..count]) |key| {
        const slot = m.keys.get(key.read(bytes)) orelse continue;
        const index = if (visible) m.photos.items[slot].visible else slot;
        if (index == absent) continue;
        out[n] = index;
        n += 1;
    }
    std.mem.sortUnstable(usize, out[0..n], {}, std.sort.asc(usize));
    return n;
}
export fn sg_model_duplicate(m: *const Model, digest: [*:0]const u8) bool {
    return (m.digests.get(std.mem.span(digest)) orelse 0) > 1;
}
export fn sg_model_identities(m: *const Model, bytes: [*]const u8, keys: [*]const Span, count: usize, ids: [*]u64) bool {
    for (keys[0..count], ids[0..count]) |key, *id| {
        const slot = m.keys.get(key.read(bytes)) orelse return false;
        id.* = m.photos.items[slot].id;
    }
    return true;
}

const StackID = [16]u8;
const Stack = extern struct {
    top: usize = 0,
    shots: usize = 0,
    number: usize = 0,
    files: usize = 0,
    expanded: bool = false,
    partial: bool = false,
};

const Group = struct {
    members: std.ArrayList(usize) = .empty,
    shots: usize = 0,
    partial: bool = false,

    fn less(photos: []const Photo, a: usize, b: usize) bool {
        const x = photos[a].row;
        const y = photos[b].row;
        if (x.shot != y.shot) return x.shot < y.shot;
        return x.raw and !y.raw;
    }
};

fn clearGroups(m: *Model) void {
    var it = m.groups.valueIterator();
    while (it.next()) |group| group.members.deinit(alloc);
    m.groups.clearRetainingCapacity();
}

// Build the ordered membership once, independently of sort and filter changes.
fn indexGroups(m: *Model) !void {
    if (!m.dirty_groups) return;
    clearGroups(m);
    const photos = m.photos.items;
    for (photos, 0..) |p, slot| {
        if (p.row.shot == 0) continue;
        const entry = try m.groups.getOrPut(alloc, p.row.stack);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        try entry.value_ptr.members.append(alloc, slot);
    }
    var it = m.groups.valueIterator();
    while (it.next()) |group| {
        std.mem.sort(usize, group.members.items, photos, Group.less);
        var previous: u32 = 0;
        for (group.members.items) |slot| {
            const p = &photos[slot];
            if (p.row.shot != previous) group.shots += 1;
            previous = p.row.shot;
            p.number = group.shots;
        }
    }
    m.dirty_groups = false;
}

fn groupFor(m: *const Model, slot: usize) ?*Group {
    if (slot >= m.photos.items.len or m.dirty_groups) return null;
    const r = m.photos.items[slot].row;
    if (r.shot == 0) return null;
    const group = m.groups.getPtr(r.stack) orelse return null;
    return if (group.shots > 1) group else null;
}

export fn sg_model_stack(m: *const Model, slot: usize) Stack {
    const group = groupFor(m, slot) orelse return .{};
    const p = m.photos.items[slot];
    return .{ .top = group.members.items[0], .number = p.number, .shots = group.shots, .files = group.members.items.len, .partial = group.partial, .expanded = group.partial or m.expanded.contains(p.row.stack) };
}

export fn sg_model_expand(m: *Model, slot: usize, expanded: bool) void {
    if (slot >= m.photos.items.len) return;
    const r = m.photos.items[slot].row;
    if (r.shot == 0) return;
    if (expanded) {
        m.expanded.put(alloc, r.stack, {}) catch @panic("out of memory");
    } else _ = m.expanded.remove(r.stack);
}

export fn sg_model_members(m: *const Model, slot: usize, slots: [*]usize, representatives: bool) usize {
    const group = groupFor(m, slot) orelse return 0;
    var n: usize = 0;
    for (group.members.items) |i| {
        if (representatives and m.photos.items[i].number == n) continue;
        slots[n] = i;
        n += 1;
    }
    return n;
}

const Change = extern struct { slot: usize, shot: u32, reject: bool };
const Decision = extern struct {
    rejected: usize = 0,
    files: usize = 0,
    protected: usize = 0,
};

// Moving one shot also moves its JPEG. Protect the whole shot if the
// photographer marked either version. Preview and save use the same plan.
export fn sg_model_promote(m: *const Model, slot: usize, changes: [*]Change) Decision {
    const group = groupFor(m, slot) orelse return .{};
    const photos = m.photos.items;
    const winner = photos[slot].number;
    const members = group.members.items;
    var plan: Decision = .{};
    var start: usize = 0;
    while (start < members.len) {
        const number = photos[members[start]].number;
        var end = start;
        var protect = false;
        while (end < members.len and photos[members[end]].number == number) : (end += 1) {
            const row = photos[members[end]].row;
            if (row.rating > 0 or row.flag == 1) protect = true;
        }
        const top = number == winner;
        if (!top and protect) plan.protected += 1;
        const rank = if (top) 1 else if (number < winner) number + 1 else number;
        const before = plan.files;
        for (members[start..end], start..) |i, j| {
            const reject = !top and !protect and photos[i].row.flag != 2;
            if (reject) plan.files += 1;
            changes[j] = .{ .slot = i, .shot = @intCast(rank), .reject = reject };
        }
        if (plan.files > before) plan.rejected += 1;
        start = end;
    }
    return plan;
}

fn foldGroups(m: *Model, slots: []usize) !usize {
    try indexGroups(m);
    if (m.groups.count() == 0) return slots.len;
    const photos = m.photos.items;
    var it = m.groups.valueIterator();
    while (it.next()) |group| {
        group.partial = false;
        for (group.members.items) |i| {
            if (photos[i].visible == absent) {
                group.partial = true;
                break;
            }
        }
    }
    const order = try alloc.dupe(usize, slots);
    defer alloc.free(order);
    var n: usize = 0;
    for (order) |slot| {
        if (groupFor(m, slot)) |group| {
            if (!group.partial) {
                if (slot != group.members.items[0]) continue;
                const open = m.expanded.contains(photos[slot].row.stack);
                for (group.members.items) |i| {
                    if (!open and i != slot) {
                        photos[i].visible = absent;
                        continue;
                    }
                    slots[n] = i;
                    photos[i].visible = n;
                    n += 1;
                }
                continue;
            }
        }
        photos[slot].visible = n;
        slots[n] = slot;
        n += 1;
    }
    return n;
}

// Identities survive edits, removal and Undo. A later header must not
// insert an earlier shot under the pointer while the photographer culls.
export fn sg_model_append_new(m: *Model, append: bool) void {
    m.append_from = if (append) @min(m.next, m.append_from) else std.math.maxInt(u64);
}

const Sort = struct {
    append_from: u64,
    photos: []const Photo,
    order: u8,
    fn less(s: Sort, a: usize, b: usize) bool {
        const x = s.photos[a];
        const y = s.photos[b];
        return switch (s.order) {
            1 => if (x.id >= s.append_from or y.id >= s.append_from)
                x.id < y.id
            else
                std.mem.lessThan(u8, x.text(x.row.capture), y.text(y.row.capture)),
            else => x.row.rating > y.row.rating,
        };
    }
};

// The grid and filmstrip share this projection. Sort the originals, then
// splice visible copies beside them. A copy can pass a filter on its own.
fn groupCopies(m: *Model, slots: []usize) !void {
    if (m.copies == 0) return;
    const ordered = try alloc.dupe(usize, slots);
    defer alloc.free(ordered);
    const photos = m.photos.items;
    var i = ordered.len;
    while (i > 0) {
        i -= 1;
        const p = &photos[ordered[i]];
        const length = p.row.master_length;
        if (length == 0) continue;
        const key = p.text(p.row.key);
        const parent = m.keys.get(key[key.len - length ..]) orelse continue;
        if (photos[parent].visible == absent) continue;
        p.sibling = photos[parent].sibling;
        photos[parent].sibling = ordered[i];
        ordered[i] = absent;
    }
    var n: usize = 0;
    for (ordered) |head| {
        var slot = head;
        while (slot != absent) : (slot = photos[slot].sibling) {
            slots[n] = slot;
            photos[slot].visible = n;
            n += 1;
        }
    }
    std.debug.assert(n == slots.len);
}

export fn sg_model_query(m: *Model, q: Query, bytes: [*]const u8, ranges: [*]const Constraint, count: usize, slots: [*]usize, facet: i32, frequencies: [*]usize, search: [*]const u8, offsets: [*]const usize, indexed: usize) usize {
    var texts: std.StringHashMapUnmanaged(usize) = .empty;
    var numbers: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    defer texts.deinit(alloc);
    defer numbers.deinit(alloc);
    var n: usize = 0;
    for (m.photos.items, 0..) |*p, i| {
        if (facet < 0) {
            p.visible = absent;
            p.sibling = absent;
        }
        const j = p.search_slot;
        const snapshot = if (q.words.length != 0 and j < indexed) search[offsets[j]..offsets[j + 1]] else "";
        if (!p.matches(m, q, bytes, ranges[0..count], facet, snapshot)) continue;
        if (facet >= 0) {
            const value = p.value(@intCast(facet));
            const index = if (value.kind == 1) blk: {
                const entry = texts.getOrPut(alloc, p.text(value.text)) catch @panic("out of memory");
                if (!entry.found_existing) entry.value_ptr.* = n;
                break :blk entry.value_ptr.*;
            } else blk: {
                const entry = numbers.getOrPut(alloc, @bitCast(value.number)) catch @panic("out of memory");
                if (!entry.found_existing) entry.value_ptr.* = n;
                break :blk entry.value_ptr.*;
            };
            frequencies[index] += 1;
            if (index != n) continue;
        }
        slots[n] = i;
        n += 1;
    }
    if (facet < 0) {
        if (q.ordering != 0) std.mem.sort(usize, slots[0..n], Sort{ .photos = m.photos.items, .order = q.ordering, .append_from = m.append_from }, Sort.less);
        for (slots[0..n], 0..) |slot, i| m.photos.items[slot].visible = i;
        m.matched = n;
        n = foldGroups(m, slots[0..n]) catch @panic("out of memory");
        groupCopies(m, slots[0..n]) catch @panic("out of memory");
    }
    return n;
}

// A grid that is empty while its search text is read shows nothing, so nothing has a place in it.
export fn sg_model_hide(m: *Model) void {
    for (m.photos.items) |*p| p.visible = absent;
    m.matched = 0;
}

export fn sg_model_matched(m: *const Model) usize {
    return m.matched;
}

export fn sg_model_identity(m: *const Model, slot: usize) u64 {
    return m.photos.items[slot].id;
}

// Only cancellation or failure of Add retires identities permanently.
// Keep snapshot offsets stable for surviving members of a batch.
export fn sg_inverse_discard(m: *const Model, ids: [*]u64, length: usize, slots: [*]const usize, count: usize) bool {
    var empty = true;
    for (ids[0..length]) |*id| {
        if (m.ids.get(id.*)) |slot| {
            if (std.sort.binarySearch(usize, slots[0..count], slot, orderSlot) != null) id.* = 0;
        }
        if (id.* != 0) empty = false;
    }
    return empty;
}

fn orderSlot(a: usize, b: usize) std.math.Order {
    return std.math.order(a, b);
}

const Recent = struct {
    edits: std.ArrayList(Text) = .empty,

    fn deinit(self: *Recent) void {
        for (self.edits.items) |data| alloc.free(data);
        self.edits.deinit(alloc);
    }
};

export fn sg_history_push(m: *Model, slot: usize, data: [*]const u8, length: usize) void {
    const entry = m.recent.getOrPut(alloc, m.photos.items[slot].id) catch @panic("out of memory");
    if (!entry.found_existing) entry.value_ptr.* = .{};
    const edits = &entry.value_ptr.edits;
    if (edits.items.len == 20) alloc.free(edits.pop().?);
    edits.insert(alloc, 0, alloc.dupe(u8, data[0..length]) catch @panic("out of memory")) catch @panic("out of memory");
}

export fn sg_history(m: *const Model, slot: usize, length: *usize) ?[*]u8 {
    const history = m.recent.get(m.photos.items[slot].id) orelse return null;
    const records = std.mem.join(alloc, ",", history.edits.items) catch @panic("out of memory");
    defer alloc.free(records);
    const result = std.mem.concat(alloc, u8, &.{ "[", records, "]" }) catch @panic("out of memory");
    length.* = result.len;
    return result.ptr;
}
