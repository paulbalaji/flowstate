//! The saved value owns the choices, never a raster or a search seed.
//! Stroke blobs are immutable and can be shared across undo and sync.
const std = @import("std");
const pages = std.heap.page_allocator;
const Allocator = std.mem.Allocator;
const Str = []const u8;
pub const Point = [2]f64;
pub const Mode = enum { clone, heal };

pub const Stroke = struct {
    points: []const Point,
    pressure: []const f32 = &.{},
    erase: bool = false,
    scale: f32 = 1,
};

pub const Spot = struct {
    id: Str,
    mode: Mode,
    target: Point,
    source: ?Point = null,
    size: f64,
    feather: f32 = 0.5,
    opacity: f32 = 1,
    algorithm: u32 = 1,
    strokes: []const Str = &.{},
};

pub const Record = struct {
    version: u32 = 1,
    orientation: u8,
    // Upright dimensions of the destination photo, required for proxies.
    original: ?[2]u32 = null,
    spots: []Spot,
};

pub const Blob = extern struct { data: ?[*]const u8, len: usize };
pub const Path = struct { stroke: Stroke, bytes: Str };
const Snapshot = @import("edit_snapshot.zig");
pub const Set = struct {
    owner: std.heap.ArenaAllocator,
    record: Record,
    paths: []const []const Path,
    snapshot: Snapshot,
    locked: bool = false,
};

pub fn validPoint(p: Point) bool {
    return p[0] >= 0 and p[0] <= 1 and p[1] >= 0 and p[1] <= 1;
}

fn validate(s: Spot) !void {
    if (s.algorithm != 1) return error.UnknownVersion;
    if (s.id.len == 0 or s.id.len > 128 or !validPoint(s.target) or
        (s.source != null and !validPoint(s.source.?)) or
        !(s.size > 0 and s.size <= 1 and s.feather >= 0 and s.feather <= 1 and s.opacity >= 0 and s.opacity <= 1))
        return error.InvalidSpot;
}

pub fn digest(data: Str) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

fn parseStroke(a: Allocator, data: Str) !Path {
    const bytes = try a.dupe(u8, data);
    const stroke = try std.json.parseFromSliceLeaky(Stroke, a, bytes, .{});
    if (stroke.points.len == 0 or !(stroke.scale > 0 and stroke.scale <= 4) or
        (stroke.pressure.len != 0 and stroke.pressure.len != stroke.points.len)) return error.InvalidSpot;
    for (stroke.points) |p| if (!(@abs(p[0]) <= 1 and @abs(p[1]) <= 1)) return error.InvalidSpot;
    for (stroke.pressure) |p| if (!(p >= 0 and p <= 1)) return error.InvalidSpot;
    return .{ .stroke = stroke, .bytes = bytes };
}

const Parsed = struct { record: Record, paths: []const []const Path };

fn parse(a: Allocator, snapshot: Snapshot, blobs: []const Blob) !Parsed {
    try snapshot.checkVersion(a, 1);
    const record = try std.json.parseFromSliceLeaky(Record, a, snapshot.bytes, .{ .allocate = .alloc_always });
    if (record.orientation < 1 or record.orientation > 8) return error.InvalidSpot;
    if (record.original) |size| if (@min(size[0], size[1]) == 0) return error.InvalidSpot;
    var library: std.StringHashMapUnmanaged(Path) = .empty;
    var available: usize = 64 << 20;
    for (blobs) |blob| {
        if (blob.len > available) return error.InvalidSpot;
        available -= blob.len;
        const data = (blob.data orelse return error.InvalidSpot)[0..blob.len];
        const key = try a.dupe(u8, &digest(data));
        if (!library.contains(key)) try library.put(a, key, try parseStroke(a, data));
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const paths = try a.alloc([]const Path, record.spots.len);
    for (record.spots, paths) |spot, *path| {
        try validate(spot);
        if ((try seen.getOrPut(a, spot.id)).found_existing) return error.InvalidSpot;
        const strokes = try a.alloc(Path, spot.strokes.len);
        for (strokes, spot.strokes) |*item, key| item.* = library.get(key) orelse return error.MissingStroke;
        path.* = strokes;
    }
    return .{ .record = record, .paths = paths };
}

pub export fn sg_spots_read(data: ?[*]const u8, len: usize, blobs: ?[*]const Blob, count: usize, out: ?*?*Set) c_int {
    const dest = out orelse return 1;
    dest.* = null;
    if (data == null or (blobs == null and count != 0)) return 1;
    if (count > 65536) return 2;
    var arena = std.heap.ArenaAllocator.init(pages);
    defer if (dest.* == null) arena.deinit();
    const a = arena.allocator();
    const snapshot = Snapshot.read(data.?, len) catch |err| return if (err == error.OutOfMemory) 4 else 2;
    defer if (dest.* == null) snapshot.deinit();
    const parsed = parse(a, snapshot, if (blobs) |b| b[0..count] else &.{}) catch |err| switch (err) {
        error.UnknownVersion => null,
        error.MissingStroke => return 6,
        error.OutOfMemory => return 4,
        else => return 2,
    };
    const set = pages.create(Set) catch return 4;
    set.* = .{
        .owner = arena,
        .snapshot = snapshot,
        .locked = parsed == null,
        .record = if (parsed) |p| p.record else .{ .orientation = 1, .spots = &.{} },
        .paths = if (parsed) |p| p.paths else &.{},
    };
    dest.* = set;
    return if (set.locked) 3 else 0;
}

// The catalogue keeps independent entries so moving a pin need only
// replace this part of the record. The bytes live until release.
pub export fn sg_spots_entry(set: *Set, index: usize, len: *usize) ?[*]const u8 {
    if (index >= set.record.spots.len) return null;
    const bytes = std.json.Stringify.valueAlloc(set.owner.allocator(), set.record.spots[index], .{}) catch return null;
    len.* = bytes.len;
    return bytes.ptr;
}

pub export fn sg_spots_blob(ptr: ?*const Set, index: usize, stroke: usize, len: ?*usize) ?[*]const u8 {
    const set = ptr orelse return null;
    if (index >= set.paths.len or stroke >= set.paths[index].len) return null;
    const blob = set.paths[index][stroke].bytes;
    (len orelse return null).* = blob.len;
    return blob.ptr;
}

pub export fn sg_spots_release(ptr: ?*Set) void {
    const set = ptr orelse return;
    set.snapshot.deinit();
    set.owner.deinit();
    pages.destroy(set);
}

comptime {
    _ = @import("spot_handles.zig");
    _ = @import("spot_edit.zig");
}
