//! Called inside the catalogue's existing transactions. Only a rendering
//! upgrade or a new-version save creates the table, never opening v4.
const std = @import("std");
const c = @import("sqlite");
const stroke = @import("brush_stroke.zig");
const Head = @import("brush.zig").Head;
const alpha = @import("subject.zig");
const Node = stroke.Node;
const Book = stroke.Book;
const alloc = std.heap.c_allocator;

pub const version = 5;
pub export fn sg_brush_version() i64 {
    return version;
}
const schema = "CREATE TABLE IF NOT EXISTS brush_nodes(hash BLOB PRIMARY KEY, parent BLOB, kind INTEGER NOT NULL, stroke BLOB NOT NULL) WITHOUT ROWID";
const damaged = error.DamagedBrush;

fn statement(db: ?*c.sqlite3, sql: [*:0]const u8) !*c.sqlite3_stmt {
    var s: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &s, null) != c.SQLITE_OK) return error.BrushTable;
    return s orelse error.BrushTable;
}

fn bind(s: *c.sqlite3_stmt, index: c_int, bytes: []const u8) !void {
    if (c.sqlite3_bind_blob(s, index, bytes.ptr, @intCast(bytes.len), null) != c.SQLITE_OK) return error.BrushTable;
}

fn reset(s: *c.sqlite3_stmt) void {
    _ = c.sqlite3_reset(s);
    _ = c.sqlite3_clear_bindings(s);
}

const Entry = struct { parent: ?Head, bytes: []const u8 };
fn blob(s: *c.sqlite3_stmt, column: c_int, size: usize) ![]const u8 {
    if (c.sqlite3_column_type(s, column) != c.SQLITE_BLOB or c.sqlite3_column_bytes(s, column) != size) return damaged;
    const p: [*]const u8 = @ptrCast(c.sqlite3_column_blob(s, column) orelse return damaged);
    return p[0..size];
}

pub const Reader = struct {
    db: ?*c.sqlite3,
    query: ?*c.sqlite3_stmt = null,
    seen: std.AutoHashMapUnmanaged(Head, ?*Node) = .empty,
    total: usize = 0,

    pub fn deinit(self: *Reader) void {
        _ = c.sqlite3_finalize(self.query);
        var it = self.seen.valueIterator();
        while (it.next()) |slot| if (slot.*) |node| node.release();
        self.seen.deinit(alloc);
    }

    fn read(self: *Reader, key: Head, subject: bool) !Entry {
        if (self.query == null) self.query = try statement(self.db, "SELECT parent,length(stroke),CASE WHEN length(stroke)<=? THEN stroke END FROM brush_nodes WHERE hash=? AND kind=?");
        const s = self.query.?;
        defer reset(s);
        const limit: usize = if (subject) alpha.limit else stroke.max_stroke;
        if (c.sqlite3_bind_int(s, 1, @intCast(limit)) != c.SQLITE_OK or c.sqlite3_bind_int(s, 3, @intFromBool(subject)) != c.SQLITE_OK) return error.BrushTable;
        try bind(s, 2, &key);
        switch (c.sqlite3_step(s)) {
            c.SQLITE_DONE => return error.MissingBrush,
            c.SQLITE_ROW => {},
            else => return error.BrushTable,
        }
        const size = c.sqlite3_column_int64(s, 1);
        if (size < (if (subject) @as(i64, 9) else 32)) return damaged;
        if (size > limit or size > stroke.max_edit - self.total) return error.BrushLimit;
        const parent: ?Head = if (c.sqlite3_column_type(s, 0) == c.SQLITE_NULL) null else (try blob(s, 0, 32))[0..32].*;
        const bytes = try blob(s, 2, @intCast(size));
        if ((subject and parent != null) or !std.mem.eql(u8, &key, &stroke.digest(parent, bytes, subject))) return damaged;
        self.total += bytes.len;
        return .{ .parent = parent, .bytes = try alloc.dupe(u8, bytes) };
    }

    pub fn getSubject(self: *Reader, key: Head) !?*Node {
        const entry = self.read(key, true) catch |err| switch (err) {
            error.DamagedBrush, error.MissingBrush, error.BrushLimit, error.BrushTable => return null,
            else => return err,
        };
        defer alloc.free(entry.bytes);
        alpha.validate(entry.bytes) catch |err| switch (err) {
            error.DamagedBrush => return null,
            else => return err,
        };
        return Node.subject(entry.bytes);
    }

    pub fn getBrush(self: *Reader, head: Head) !?*Node {
        return self.get(head) catch |err| switch (err) {
            error.MissingBrush, error.DamagedBrush, error.BrushTable, error.BrushLimit => null,
            else => return err,
        };
    }

    fn get(self: *Reader, head: Head) !*Node {
        var stack: std.ArrayList(Entry) = .empty;
        defer {
            for (stack.items) |entry| alloc.free(entry.bytes);
            stack.deinit(alloc);
        }
        var key: ?Head = head;
        var parent: ?*Node = null;
        while (key) |hash| {
            const slot = try self.seen.getOrPut(alloc, hash);
            if (slot.found_existing) {
                parent = slot.value_ptr.* orelse return damaged; // cycle
                break;
            }
            slot.value_ptr.* = null;
            try stack.ensureUnusedCapacity(alloc, 1);
            const entry = try self.read(hash, false);
            stack.appendAssumeCapacity(entry);
            key = entry.parent;
        }
        while (stack.pop()) |entry| {
            defer alloc.free(entry.bytes);
            const node = try Node.create(parent, entry.bytes);
            self.seen.getPtr(node.key).?.* = node;
            parent = node;
        }
        return parent.?.retain();
    }
};

// Write back only the new suffix. Existing nodes are immutable and
// verified on read. A racing writer is rejected by Catalogue.begin.
pub fn save(db: ?*c.sqlite3, books: []const *const Book) !void {
    if (c.sqlite3_exec(db, schema, null, null, null) != c.SQLITE_OK) return error.BrushTable;
    if (books.len == 0) return;
    const put = try statement(db, "INSERT INTO brush_nodes(hash,parent,stroke,kind) VALUES(?,?,?,?) ON CONFLICT(hash) DO NOTHING");
    defer _ = c.sqlite3_finalize(put);
    for (books) |book| {
        try book.check();
        var it = book.roots.valueIterator();
        while (it.next()) |root| {
            var next: ?*Node = root.*;
            while (next) |node| : (next = node.parent) {
                defer reset(put);
                try bind(put, 1, &node.key);
                if (node.parent) |p| try bind(put, 2, &p.key);
                try bind(put, 3, node.data);
                if (c.sqlite3_bind_int(put, 4, @intFromBool(node.is_subject)) != c.SQLITE_OK) return error.BrushTable;
                if (c.sqlite3_step(put) != c.SQLITE_DONE) return error.BrushTable;
                if (c.sqlite3_changes(db) == 0) break;
            }
        }
    }
}
