//! A snapshot owns the exact input until an explicit edit replaces it.
//! Decoded values live separately so a replacement can free the old JSON.
const std = @import("std");
const pages = std.heap.page_allocator;
const Snapshot = @This();
const limit = 8 << 20;
var serial = std.atomic.Value(u64).init(1);
bytes: []const u8 = &.{},

pub fn revision() u64 {
    return serial.fetchAdd(1, .monotonic);
}

pub fn read(data: [*]const u8, len: usize) !Snapshot {
    if (len > limit or len > std.math.maxInt(usize) - @intFromPtr(data)) return error.InvalidRecord;
    return .{ .bytes = try pages.dupe(u8, data[0..len]) };
}

pub fn checkVersion(self: Snapshot, a: std.mem.Allocator, latest: u32) !void {
    var scanner = std.json.Scanner.initCompleteInput(pages, self.bytes);
    defer scanner.deinit();
    while (try scanner.next() != .end_of_document) if (scanner.stackHeight() > 32) return error.InvalidRecord;
    const header = try std.json.parseFromSliceLeaky(struct { version: u32 }, a, self.bytes, .{ .ignore_unknown_fields = true });
    if (header.version == 0 or header.version > latest) return error.UnknownVersion;
}

pub fn replace(self: *Snapshot, record: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(pages, record, .{});
    errdefer pages.free(bytes);
    if (bytes.len > limit) return error.InvalidRecord;
    self.deinit();
    self.bytes = bytes;
}

pub fn json(self: Snapshot, len: ?*usize) ?[*]const u8 {
    (len orelse return null).* = self.bytes.len;
    return self.bytes.ptr;
}

pub fn deinit(self: Snapshot) void {
    pages.free(self.bytes);
}
