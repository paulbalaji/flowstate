// SQLite storage behind Sources/Grain/Project.swift. Records are opaque JSON
// here, except for the file URL and $.rendering. An older build replaces the
// whole record when it saves a photo and drops keys it does not know. It never
// touches the rendering column, so that copy is the one to trust.
const std = @import("std");
const c = @import("sqlite");
const brushes = @import("brush_store.zig");
const Book = @import("brush_stroke.zig").Book;

const application_id = 0x5347524E; // SGRN
const photos_schema = "CREATE TABLE IF NOT EXISTS photos(path TEXT PRIMARY KEY, record TEXT NOT NULL, rendering TEXT)";
const filters_schema = "CREATE TABLE IF NOT EXISTS saved_filters(id INTEGER PRIMARY KEY, record TEXT NOT NULL)";
const metadata_schema = "CREATE TABLE IF NOT EXISTS catalogue_metadata(key TEXT PRIMARY KEY, record TEXT NOT NULL)";
const settings_schema = filters_schema ++ ";" ++ metadata_schema;
const save_folders =
    \\INSERT INTO catalogue_metadata(key,record) VALUES('tracked_folders',?)
    \\ON CONFLICT(key) DO UPDATE SET record=excluded.record
;
const project_schema = std.fmt.comptimePrint("PRAGMA application_id = {d}; {s}", .{ application_id, photos_schema });
const newer_failure = "Made with a newer version of flowstate. Update to open it.";
const open_failure = "Cannot open the flowstate project.";

const Error = error{Project};
const Rows = c.sqlite3_stmt;

const Project = struct {
    db: ?*c.sqlite3 = null,
    writer: ?*c.sqlite3_stmt = null,
    classic: ?*Rows = null,
    version: c_int = 0,
    counter: ?u32 = null,
    prior_changes: i64 = 0,
    batch: bool = false,
    newest: i64,
    next_photo: i64 = 0,
    writing: enum { none, schema, normal, relink } = .none,
    message: [*c]const u8 = "",
    owned: [*c]u8 = null,
    system_error: c_int = 0,

    fn fail(self: *Project, text: [*:0]const u8) Error {
        c.sqlite3_free(@ptrCast(self.owned));
        self.owned = null;
        self.message = text;
        self.system_error = 0;
        return error.Project;
    }

    // Copies SQLite's text before cleanup on the same connection can replace it.
    fn sqliteFail(self: *Project) Error {
        const text = c.sqlite3_mprintf("%s", c.sqlite3_errmsg(self.db));
        if (text == null) return self.fail("out of memory");
        c.sqlite3_free(@ptrCast(self.owned));
        self.system_error = switch (c.sqlite3_errcode(self.db) & 255) {
            c.SQLITE_FULL => @backingInt(std.c.E.NOSPC),
            c.SQLITE_READONLY => @backingInt(std.c.E.ROFS),
            c.SQLITE_CANTOPEN, c.SQLITE_IOERR => c.sqlite3_system_errno(self.db),
            else => 0,
        };
        self.owned = text;
        self.message = text;
        return error.Project;
    }

    fn exec(self: *Project, sql: [*:0]const u8) Error!void {
        if (c.sqlite3_exec(self.db, sql, null, null, null) != c.SQLITE_OK) return self.sqliteFail();
    }

    fn prepare(self: *Project, sql: [*:0]const u8) Error!*c.sqlite3_stmt {
        var statement: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &statement, null) != c.SQLITE_OK) return self.sqliteFail();
        return statement orelse return self.sqliteFail();
    }

    fn dataVersion(self: *Project) Error!c_int {
        const query = try self.prepare("PRAGMA data_version");
        defer _ = c.sqlite3_finalize(query);
        if (c.sqlite3_step(query) != c.SQLITE_ROW) return self.fail("Cannot read project version.");
        return c.sqlite3_column_int(query, 0);
    }

    // Rejects anything but a writable project before the first statement that could modify it.
    fn validate(self: *Project) Error!void {
        const query = try self.prepare("PRAGMA application_id");
        defer _ = c.sqlite3_finalize(query);
        if (c.sqlite3_step(query) != c.SQLITE_ROW or c.sqlite3_column_int(query, 0) != application_id or
            c.sqlite3_db_readonly(self.db, "main") != 0) return self.fail("Choose a writable flowstate project.");
        _ = c.sqlite3_finalize(try self.prepare("SELECT path, record FROM photos LIMIT 0"));
    }

    fn hasColumn(self: *Project, comptime name: []const u8) Error!bool {
        const query = try self.prepare("SELECT 1 FROM pragma_table_info('photos') WHERE name='" ++ name ++ "'");
        defer _ = c.sqlite3_finalize(query);
        return switch (c.sqlite3_step(query)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => self.sqliteFail(),
        };
    }

    // A newer build can save edits that this one would drop. Leave its project alone.
    fn refuseNewer(self: *Project) Error!void {
        const header = try self.prepare("PRAGMA user_version");
        defer _ = c.sqlite3_finalize(header);
        if (c.sqlite3_step(header) != c.SQLITE_ROW) return self.sqliteFail();
        if (c.sqlite3_column_int64(header, 0) > self.newest) return self.fail(newer_failure);
        if (!try self.hasColumn("rendering")) return;
        const query = try self.prepare("SELECT 1 FROM photos WHERE json_extract(rendering,'$.version') > ? LIMIT 1");
        defer _ = c.sqlite3_finalize(query);
        if (c.sqlite3_bind_int64(query, 1, self.newest) != c.SQLITE_OK) return self.sqliteFail();
        switch (c.sqlite3_step(query)) {
            c.SQLITE_ROW => return self.fail(newer_failure),
            c.SQLITE_DONE => {},
            else => return self.sqliteFail(),
        }
    }

    fn hasSchema(self: *Project) Error!bool {
        return try self.hasColumn("rendering") and try self.hasColumn("dng") and scalarEquals(self.db,
            \\SELECT count(*) FROM sqlite_schema WHERE type='table'
            \\AND name IN ('saved_filters','catalogue_metadata','exports','export_values')
        , "4");
    }

    /// Opens a file only to read it. Nothing beside it changes either.
    fn read(self: *Project, path: [*:0]const u8) Error!void {
        if (c.sqlite3_open_v2(path, &self.db, c.SQLITE_OPEN_READONLY, null) != c.SQLITE_OK) return self.fail(open_failure);
        // The first query of a database with a write-ahead log makes files beside it. Look
        // through SQLite's own handle: closing another one would drop this process's locks.
        var file: ?*c.sqlite3_file = null;
        var versions: [2]u8 = undefined;
        if (c.sqlite3_file_control(self.db, "main", c.SQLITE_FCNTL_FILE_POINTER, @ptrCast(&file)) != c.SQLITE_OK) return self.fail(open_failure);
        const methods = (file orelse return self.fail(open_failure)).pMethods orelse return self.fail(open_failure);
        if (methods.*.xRead.?(file, &versions, versions.len, 18) != c.SQLITE_OK or versions[0] != 1 or versions[1] != 1)
            return self.fail("This project must be opened first.");
        if (!scalarEquals(self.db, "PRAGMA application_id", std.fmt.comptimePrint("{d}", .{application_id})) or
            !try self.hasSchema()) return self.fail("This project must be opened first.");
        try self.refuseNewer();
    }

    fn openWriter(self: *Project, path: [*:0]const u8, create: bool) Error!void {
        const creation: c_int = if (create) c.SQLITE_OPEN_CREATE else 0;
        const flags = @as(c_int, c.SQLITE_OPEN_READWRITE) | creation;
        if (c.sqlite3_open_v2(path, &self.db, flags, null) != c.SQLITE_OK) {
            const failure = self.fail(open_failure);
            if (self.db != null) self.system_error = c.sqlite3_system_errno(self.db);
            return failure;
        }
        if (c.sqlite3_create_function(self.db, "picture_matches", 2, c.SQLITE_UTF8 | c.SQLITE_DIRECTONLY, null, matchesPicture, null, null) != c.SQLITE_OK)
            return self.sqliteFail();
    }

    fn connect(self: *Project, path: [*:0]const u8, create: bool) Error!void {
        try self.openWriter(path, create);
        // Two instances can open the same project at once. Saves still fail straight away.
        _ = c.sqlite3_busy_timeout(self.db, 5000);
        defer _ = c.sqlite3_busy_timeout(self.db, 0);
        if (!create) try self.validate();
        // Before anything below can write.
        try self.refuseNewer();
        // Existing projects that need schema work stay transactional until
        // the native decoder has validated the entire snapshot, including settings.
        const existing = scalarEquals(self.db, "SELECT count(*) FROM sqlite_schema WHERE type='table' AND name='photos'", "1");
        if (!existing or !try self.hasSchema()) {
            if (c.sqlite3_db_readonly(self.db, "main") != 0)
                return self.fail("This project is read-only. Make it writable to open it.");
            try self.exec("BEGIN IMMEDIATE");
            self.writing = .schema;
            errdefer self.rollback();
            // Another opener may have finished while BEGIN waited for its lock.
            try self.refuseNewer();
            if (try self.hasSchema()) {
                try self.commit();
            } else {
                if (create) try self.exec(project_schema);
                try self.completeSchema();
                if (!existing) try self.commit();
            }
        }
        self.counter = fileCounter(self.db);
        self.version = try self.dataVersion();
    }

    fn completeSchema(self: *Project) Error!void {
        try self.exec(settings_schema);
        try addExports(self);
        if (!try self.hasColumn("rendering")) try self.exec("ALTER TABLE photos ADD COLUMN rendering TEXT");
        if (!try self.hasColumn("dng")) try self.exec("ALTER TABLE photos ADD COLUMN dng BLOB");
    }

    fn resumeSchema(self: *Project) Error!void {
        try self.exec("BEGIN IMMEDIATE");
        self.writing = .schema;
        errdefer self.rollback();
        try self.checkCurrent();
        try self.completeSchema();
    }

    fn checkCurrent(self: *Project) Error!void {
        if (try self.dataVersion() != self.version) return self.fail("The project changed elsewhere. Reopen it before saving.");
    }

    // data_version is local to a connection. Only a rollback journal has a
    // comparable change counter (SQLite file format §1.3.6). Use SQLite's
    // descriptor, since closing a second one can release our locks.
    fn fileCounter(db: ?*c.sqlite3) ?u32 {
        var file: ?*c.sqlite3_file = null;
        if (c.sqlite3_file_control(db, "main", c.SQLITE_FCNTL_FILE_POINTER, @ptrCast(&file)) != c.SQLITE_OK) return null;
        const methods = (file orelse return null).pMethods orelse return null;
        var header: [10]u8 = undefined;
        if (methods.*.xRead.?(file, &header, header.len, 18) != c.SQLITE_OK or header[0] != 1 or header[1] != 1) return null;
        return std.mem.readInt(u32, header[6..10], .big);
    }

    // macOS can invalidate the connection permanently when a file is
    // renamed, even after the same inode returns. Never create or upgrade
    // anything on retry. The caller checks file identity on both sides.
    fn reconnect(self: *Project, retry: ?[*:0]const u8) Error!void {
        const path = c.sqlite3_db_filename(self.db, "main") orelse return self.fail(open_failure);
        const counter = self.counter orelse return self.fail("Could not verify the returning project.");
        var fresh = Project{ .newest = self.newest };
        defer {
            _ = c.sqlite3_close(fresh.db);
            c.sqlite3_free(@ptrCast(fresh.owned));
        }
        fresh.openWriter(path, false) catch return self.fail(open_failure);
        const version = fresh.dataVersion() catch return self.fail(open_failure);
        // The batch and its token advance the rollback journal counter once.
        // A later writer can leave our token intact, so check both.
        const arrived = if (retry) |token| fresh.hasSave(token) orelse return self.fail(open_failure) else false;
        const expected = counter +% @as(u32, @intFromBool(arrived));
        if (!stillAtPath(fresh.db) or fileCounter(fresh.db) != expected)
            return self.fail("The project changed elsewhere. Reopen it before saving.");
        self.prior_changes = sg_project_changes(self);
        std.mem.swap(?*c.sqlite3, &self.db, &fresh.db);
        self.version = version;
    }

    fn beginWrite(self: *Project) Error!void {
        if (self.batch) {
            // The batch already owns the write lock and checked data_version.
            if (c.sqlite3_get_autocommit(self.db) != 0) return self.fail("The save was interrupted.");
            self.writing = .normal;
            return;
        }
        if (self.writing != .schema) try self.exec("BEGIN IMMEDIATE");
        self.writing = .normal;
        errdefer self.rollback();
        // Only commits from *other* connections advance this connection's data_version.
        try self.checkCurrent();
    }

    fn begin(self: *Project, sql: [*:0]const u8) Error!void {
        try self.beginWrite();
        errdefer self.rollback();
        self.writer = try self.prepare(sql);
    }

    fn put(self: *Project, values: []const [*:0]const u8) Error!void {
        const statement = self.writer orelse return self.fail("No project write is active.");
        // Values are bound without copying, so unbind them before the caller's buffers expire.
        defer {
            _ = c.sqlite3_reset(statement);
            _ = c.sqlite3_clear_bindings(statement);
        }
        for (values, 1..) |value, i| {
            if (c.sqlite3_bind_text64(statement, @intCast(i), value, std.mem.len(value), null, c.SQLITE_UTF8) != c.SQLITE_OK)
                return self.sqliteFail();
        }
        if (c.sqlite3_step(statement) != c.SQLITE_DONE) return self.sqliteFail();
    }

    fn finishWriter(self: *Project) void {
        _ = c.sqlite3_finalize(self.writer);
        self.writer = null;
        _ = c.sqlite3_finalize(self.classic);
        self.classic = null;
    }

    fn relinkFolders(self: *Project, record: [*:0]const u8) Error!void {
        if (self.writing != .relink or c.sqlite3_get_autocommit(self.db) != 0)
            return self.fail("No folder relink is active.");
        errdefer self.rollback();
        // Switch statements under the existing write lock. A root may have
        // no photos, so the photo statement may never have been stepped.
        self.finishWriter();
        self.writing = .normal;
        self.writer = try self.prepare(save_folders);
        defer self.finishWriter();
        try self.put(&.{record});
        if (c.sqlite3_changes(self.db) != 1) return self.fail("Could not update the tracked folders.");
    }

    fn commit(self: *Project) Error!void {
        self.finishWriter();
        if (self.batch) {
            self.writing = .none;
            return;
        }
        try self.finish(null);
    }

    fn saved(self: *Project, token: [*:0]const u8) Error!void {
        if (!self.batch or self.writing != .none or c.sqlite3_get_autocommit(self.db) != 0)
            return self.fail("The save was interrupted.");
        self.writer = try self.prepare("INSERT OR REPLACE INTO catalogue_metadata(key,record) VALUES('save',?)");
        try self.put(&.{token});
        self.finishWriter();
        self.batch = false;
        self.writing = .normal;
        try self.finish(token);
    }

    // A failed read gives no answer. Keep the original write error for the user.
    fn hasSave(self: *Project, token: [*:0]const u8) ?bool {
        var query: ?*Rows = null;
        if (c.sqlite3_prepare_v2(self.db, "SELECT record FROM catalogue_metadata WHERE key='save'", -1, &query, null) != c.SQLITE_OK) return null;
        defer _ = c.sqlite3_finalize(query);
        return switch (c.sqlite3_step(query)) {
            c.SQLITE_DONE => false,
            c.SQLITE_ROW => std.mem.eql(u8, std.mem.span(c.sqlite3_column_text(query, 0) orelse return null), std.mem.span(token)),
            else => null,
        };
    }

    fn finish(self: *Project, confirmation: ?[*:0]const u8) Error!void {
        self.exec("COMMIT") catch |err| {
            // Never take our own uncommitted token for proof of a save.
            self.rollback();
            const token = confirmation orelse return err;
            if (c.sqlite3_get_autocommit(self.db) == 0 or !stillAtPath(self.db)) return err;
            const arrived = self.hasSave(token) orelse return err;
            if (!arrived) return err;
            try self.checkCurrent();
        };
        self.writing = .none;
        // A concurrent writer may have won the lock immediately after COMMIT.
        self.counter = fileCounter(self.db);
        if (self.counter != null) self.checkCurrent() catch {
            self.counter = null;
        };
    }

    // Leaves message alone: it describes the failure that caused the rollback.
    fn rollback(self: *Project) void {
        self.finishWriter();
        if (self.writing != .none) _ = c.sqlite3_exec(self.db, "ROLLBACK", null, null, null);
        self.writing = .none;
    }

    fn next(self: *Project, rows: *Rows, record: *[*c]const u8, length: *usize) Error!bool {
        switch (c.sqlite3_step(rows)) {
            c.SQLITE_DONE => return false,
            c.SQLITE_ROW => {
                // Only the photo query has this column.
                if (c.sqlite3_column_int(rows, 2) != 0) return self.fail(newer_failure);
                const text = c.sqlite3_column_text(rows, 0);
                if (text == null) return self.sqliteFail();
                record.* = text;
                length.* = @intCast(c.sqlite3_column_bytes(rows, 0));
                return true;
            },
            else => return self.sqliteFail(),
        }
    }
};

fn status(result: Error!void) i32 {
    result catch return -1;
    return 0;
}

fn make(newest: i64, out: *?*Project) ?*Project {
    out.* = null;
    // SQLite's allocator keeps this module independent of how libc is linked.
    const memory = c.sqlite3_malloc64(@sizeOf(Project)) orelse return null;
    const self: *Project = @ptrCast(@alignCast(memory));
    self.* = .{ .newest = newest };
    out.* = self;
    return self;
}

pub export fn sg_project_open(path: [*:0]const u8, create: bool, newest: i64, out: *?*Project) i32 {
    return status((make(newest, out) orelse return -1).connect(path, create));
}

pub export fn sg_project_read(path: [*:0]const u8, newest: i64, out: *?*Project) i32 {
    const self = make(newest, out) orelse return -1;
    self.read(path) catch return if (self.message == newer_failure.ptr) -2 else -1;
    return 0;
}

// Only after the replacement is listed and backed up. A kill between
// unlinking a database and its WAL would leave the WAL for an unrelated
// file of the same name. Fold it in first, with SQLite holding the lock.
pub export fn sg_project_consolidate(path: [*:0]const u8) bool {
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    if (c.sqlite3_open_v2(path, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK or
        !scalarEquals(db, "PRAGMA journal_mode=DELETE", "delete") or
        c.sqlite3_exec(db, "BEGIN EXCLUSIVE", null, null, null) != c.SQLITE_OK or
        !stillAtPath(db)) return false;
    return true;
}

// Only a verified copy with no user content can be discarded.
pub export fn sg_project_untouched(path: [*:0]const u8) bool {
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    return c.sqlite3_open_v2(path, &db, c.SQLITE_OPEN_READONLY, null) == c.SQLITE_OK and scalarEquals(db,
        \\SELECT EXISTS(SELECT 1 FROM photos) + EXISTS(SELECT 1 FROM saved_filters)
        \\ + EXISTS(SELECT 1 FROM catalogue_metadata) + EXISTS(SELECT 1 FROM exports)
        \\ + EXISTS(SELECT 1 FROM export_values) + EXISTS(SELECT 1 FROM sqlite_sequence)
        \\ + EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name NOT IN
        \\ ('photos','saved_filters','catalogue_metadata','exports','export_values','sqlite_sequence'))
    , "0");
}

pub export fn sg_project_begin_batch(self: *Project, retry: ?[*:0]const u8) i32 {
    if (self.batch or self.writing != .none) return status(self.fail("A save is already in progress."));
    if (c.sqlite3_get_autocommit(self.db) == 0) self.exec("ROLLBACK") catch return -1;
    // Recovering a journal when a folder returns can advance data_version
    // even on an unchanged file. Compare the on-disk counter on a fresh
    // connection when available. WAL needs the original connection.
    if (!stillAtPath(self.db) or (retry != null and self.counter != null))
        self.reconnect(retry) catch return -1;
    self.beginWrite() catch return -1;
    if (retry) |token| {
        const arrived = self.hasSave(token) orelse {
            self.rollback();
            return status(self.fail("Could not confirm the last save. Try again when the project is available."));
        };
        if (arrived) {
            self.counter = Project.fileCounter(self.db);
            self.rollback();
            return 1;
        }
    }
    self.writing = .none;
    self.batch = true;
    return 0;
}

pub export fn sg_project_saved(self: *Project, token: [*:0]const u8) i32 {
    return status(self.saved(token));
}

pub export fn sg_project_cancel_batch(self: *Project) void {
    if (!self.batch) return;
    self.batch = false;
    self.writing = .normal;
    self.rollback();
}

// SQLite itself refuses every change on this connection while it is held.
pub export fn sg_project_hold(self: *Project, held: bool) i32 {
    return status(self.exec(if (held) "PRAGMA query_only=1" else "PRAGMA query_only=0"));
}

pub export fn sg_project_resume_schema(self: *Project) i32 {
    return status(self.resumeSchema());
}

pub export fn sg_project_pending(self: *const Project) bool {
    return self.writing != .none;
}

pub export fn sg_project_close(project: ?*Project) void {
    const self = project orelse return;
    sg_project_cancel_batch(self);
    self.rollback();
    _ = c.sqlite3_close(self.db);
    c.sqlite3_free(@ptrCast(self.owned));
    c.sqlite3_free(@ptrCast(self));
}

fn scalarEquals(db: ?*c.sqlite3, sql: [*:0]const u8, expected: []const u8) bool {
    var statement: ?*Rows = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &statement, null) != c.SQLITE_OK) return false;
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return false;
    const text = c.sqlite3_column_text(statement, 0);
    return text != null and std.mem.eql(u8, std.mem.span(text), expected) and c.sqlite3_step(statement) == c.SQLITE_DONE;
}

fn stillAtPath(db: ?*c.sqlite3) bool {
    var moved: c_int = 0;
    return c.sqlite3_file_control(db, "main", c.SQLITE_FCNTL_HAS_MOVED, &moved) == c.SQLITE_OK and moved == 0;
}

pub export fn sg_project_at_path(self: *Project) bool {
    return stillAtPath(self.db);
}

// A crash after publishing the backup can leave it next to the unchanged
// project. Never trust the filename alone. Compare both committed snapshots,
// including import order, without writing a second copy to a nearly full disk.
pub export fn sg_project_matches_backup(source: [*:0]const u8, backup: [*:0]const u8) bool {
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    if (c.sqlite3_open_v2(source, &db, c.SQLITE_OPEN_READONLY, null) != c.SQLITE_OK) return false;
    var attach: ?*Rows = null;
    defer _ = c.sqlite3_finalize(attach);
    if (c.sqlite3_prepare_v2(db, "ATTACH DATABASE ? AS saved", -1, &attach, null) != c.SQLITE_OK or
        c.sqlite3_bind_text(attach, 1, backup, -1, null) != c.SQLITE_OK or
        c.sqlite3_step(attach) != c.SQLITE_DONE or
        c.sqlite3_exec(db, "BEGIN", null, null, null) != c.SQLITE_OK) return false;

    // An update may start with any earlier schema. Include import order,
    // export history and brush strokes. Unknown tables need a fresh backup.
    if (!scalarEquals(db, "PRAGMA saved.application_id", std.fmt.comptimePrint("{d}", .{application_id})) or
        !scalarEquals(db, "PRAGMA saved.integrity_check", "ok") or
        !scalarEquals(db,
            \\SELECT NOT EXISTS (SELECT * FROM main.sqlite_schema EXCEPT SELECT * FROM saved.sqlite_schema)
            \\ AND NOT EXISTS (SELECT * FROM saved.sqlite_schema EXCEPT SELECT * FROM main.sqlite_schema)
        , "1")) return false;
    var checked: usize = 0;
    inline for (.{
        .{ "photos", "rowid" },        .{ "saved_filters", "rowid" }, .{ "catalogue_metadata", "rowid" },
        .{ "export_values", "rowid" }, .{ "exports", "rowid" },       .{ "sqlite_sequence", "rowid" },
        .{ "brush_nodes", "hash" },    .{ "classic_imports", "id" },
    }) |table| {
        const name, const key = table;
        if (scalarEquals(db, "SELECT count(*) FROM main.sqlite_schema WHERE type='table' AND name='" ++ name ++ "'", "1")) {
            checked += 1;
            // Compare every column, including those absent in the oldest projects.
            // Probe by key instead of sorting two copies of the brush data.
            if (!scalarEquals(db, "SELECT count(*)=(SELECT count(*) FROM main." ++ name ++ ")" ++
                " AND count(*)=(SELECT count(*) FROM saved." ++ name ++ ")" ++
                " FROM main." ++ name ++ " a JOIN saved." ++ name ++ " b ON a." ++ key ++ "=b." ++ key ++
                " WHERE (SELECT * FROM main." ++ name ++ " WHERE " ++ key ++ "=a." ++ key ++ ")" ++
                " IS (SELECT * FROM saved." ++ name ++ " WHERE " ++ key ++ "=b." ++ key ++ ")", "1")) return false;
        }
    }
    var count: [16]u8 = undefined;
    if (!scalarEquals(db, "SELECT count(*) FROM main.sqlite_schema WHERE type='table'", std.fmt.bufPrint(&count, "{d}", .{checked}) catch return false)) return false;
    return stillAtPath(db);
}

pub export fn sg_project_backup(source: ?[*:0]const u8, project: bool, temporary: ?[*:0]const u8) i32 {
    const path = source orelse return -1;
    const temp = temporary orelse return -1;
    if (path[0] == 0 or temp[0] == 0) return -1;
    // Swift exclusively reserves this file. SQLite reports one-byte files as empty.
    var info: std.c.Stat = undefined;
    if (std.c.stat(temp, &info) != 0 or !std.c.S.ISREG(info.mode) or info.size != 0) return -1;
    var src: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(src);
    // An earlier database is a private copy with its journal. Let SQLite roll back
    // an interrupted save there. Ordinary backups never write to their source.
    const flags: c_int = if (project) c.SQLITE_OPEN_READONLY else c.SQLITE_OPEN_READWRITE;
    if (c.sqlite3_open_v2(path, &src, flags, null) != c.SQLITE_OK) return -1;
    // Recovery of the private input must give the same copy before and after
    // retirement checkpoints the original WAL, including SQLite's change counter.
    if (!project and !scalarEquals(src, "PRAGMA journal_mode=DELETE", "delete")) return -1;
    // Pin the same committed snapshot for schema validation and the copy.
    if (c.sqlite3_exec(src, "BEGIN; SELECT rowid FROM photos LIMIT 0", null, null, null) != c.SQLITE_OK or
        !scalarEquals(src, "PRAGMA application_id", if (project) std.fmt.comptimePrint("{d}", .{application_id}) else "0") or
        !scalarEquals(src,
            \\SELECT EXISTS(SELECT 1 FROM pragma_table_info('photos') WHERE name='path' AND type='TEXT' AND pk=1)
            \\   AND EXISTS(SELECT 1 FROM pragma_table_info('photos') WHERE name='record' AND type='TEXT' AND pk=0)
            \\   AND NOT EXISTS(SELECT 1 FROM pragma_table_info('photos') WHERE pk>1)
            \\   AND (NOT EXISTS(SELECT 1 FROM sqlite_schema WHERE name='saved_filters')
            \\       OR (EXISTS(SELECT 1 FROM pragma_table_info('saved_filters') WHERE name='id' AND type='INTEGER' AND pk=1)
            \\       AND EXISTS(SELECT 1 FROM pragma_table_info('saved_filters') WHERE name='record' AND type='TEXT' AND pk=0)
            \\       AND NOT EXISTS(SELECT 1 FROM pragma_table_info('saved_filters') WHERE pk>1)))
            \\   AND (NOT EXISTS(SELECT 1 FROM sqlite_schema WHERE name='catalogue_metadata')
            \\       OR (EXISTS(SELECT 1 FROM pragma_table_info('catalogue_metadata') WHERE name='key' AND type='TEXT' AND pk=1)
            \\       AND EXISTS(SELECT 1 FROM pragma_table_info('catalogue_metadata') WHERE name='record' AND type='TEXT' AND pk=0)
            \\       AND NOT EXISTS(SELECT 1 FROM pragma_table_info('catalogue_metadata') WHERE pk>1)))
        , "1")) return -1;

    var dst: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(dst);
    if (c.sqlite3_open_v2(temp, &dst, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_NOFOLLOW, null) != c.SQLITE_OK) return -1;
    const backup = c.sqlite3_backup_init(dst, "main", src, "main") orelse return -1;
    const step = c.sqlite3_backup_step(backup, -1);
    if (c.sqlite3_backup_finish(backup) != c.SQLITE_OK or step != c.SQLITE_DONE) return -1;
    if (!stillAtPath(src)) return -2;
    // Release the source read lock before verifying the copy.
    if (c.sqlite3_exec(src, "COMMIT", null, null, null) != c.SQLITE_OK) return -1;

    // A WAL source must still yield one movable file. Only the copy gets a
    // project identifier and any settings tables missing in older projects.
    if (!scalarEquals(dst, "PRAGMA journal_mode=DELETE", "delete") or
        c.sqlite3_exec(dst, project_schema ++ ";" ++ settings_schema, null, null, null) != c.SQLITE_OK or
        !scalarEquals(dst, "PRAGMA integrity_check", "ok")) return -1;
    return 0;
}

pub export fn sg_project_error(project: ?*const Project) [*c]const u8 {
    const self = project orelse return open_failure;
    return self.message;
}

pub export fn sg_project_errno(project: ?*const Project) c_int {
    return if (project) |self| self.system_error else 0;
}

pub export fn sg_project_query_photos(self: *Project) ?*Rows {
    // A newer build can update the project after it opens here. One statement
    // sees one snapshot, so check the version again with the photos.
    const rows = self.prepare(
        \\SELECT CASE WHEN dng IS NOT NULL THEN json_set(record,'$.dngDigest',lower(hex(dng)),'$.rendering',json(rendering))
        \\ WHEN rendering IS NULL THEN record
        \\  ELSE json_set(record,'$.rendering',json(rendering)) END, path,
        \\  (SELECT max(json_extract(rendering,'$.version')) FROM photos) > ?, rowid
        \\FROM photos ORDER BY rowid
    ) catch return null;
    _ = c.sqlite3_bind_int64(rows, 1, self.newest);
    return rows;
}

pub export fn sg_project_query_filters(self: *Project) ?*Rows {
    return self.prepare("SELECT record FROM saved_filters WHERE id = 1") catch null;
}

// An empty suffix is the last folder used, where a new photographer starts.
// Changing one photographer's destination must never redirect the others.
pub export fn sg_project_import_destinations(self: *Project) ?*Rows {
    return self.prepare(
        \\SELECT json_group_object(substr(key,8),json(record)) FROM catalogue_metadata WHERE key GLOB 'import/*'
    ) catch null;
}

pub export fn sg_project_save_destination(self: *Project, credit: [*:0]const u8, record: [*:0]const u8) i32 {
    self.begin(
        \\INSERT INTO catalogue_metadata(key,record) VALUES('import/',?2),('import/'||?1,?2)
        \\ON CONFLICT(key) DO UPDATE SET record=excluded.record
    ) catch return -1;
    defer self.rollback();
    self.put(&.{ credit, record }) catch return -1;
    return status(self.commit());
}

// Contents the photographer removed. A tracked folder must not offer them again.
pub export fn sg_project_removed(self: *Project) ?*Rows {
    return self.prepare("SELECT json_group_array(substr(key,9)) FROM catalogue_metadata WHERE key GLOB 'removed/*'") catch null;
}

// Only inside the transaction that removes or restores the photos.
pub export fn sg_project_set_removed(self: *Project, digests: [*:0]const u8, removed: bool) i32 {
    return status(write(self, if (removed)
        "INSERT OR IGNORE INTO catalogue_metadata(key,record) SELECT 'removed/'||value,'' FROM json_each(?)"
    else
        "DELETE FROM catalogue_metadata WHERE key IN (SELECT 'removed/'||value FROM json_each(?))", &.{digests}));
}

// Contents that Copy brought in with the camera's picture. They stay here until the RAW's own pixels have been read, so a
// lost drive, another project or Quit only pauses that. One that can't be read stays, with the reason as its record.
// Saved with the photo, see sg_project_save.
pub export fn sg_project_unread(self: *Project) ?*Rows {
    return self.prepare("SELECT json_group_object(substr(key,8),record) FROM catalogue_metadata WHERE key GLOB 'unread/*'") catch null;
}

// Leave out the reason once the pixels have been read. Neither adds a key for a photo that was removed in the meantime.
pub export fn sg_project_pixels_read(self: *Project, digest: [*:0]const u8, reason: ?[*:0]const u8) i32 {
    self.beginWrite() catch return -1;
    defer self.rollback();
    (if (reason) |text| write(self, "UPDATE catalogue_metadata SET record=?2 WHERE key='unread/'||?1", &.{ digest, text }) else write(self, "DELETE FROM catalogue_metadata WHERE key='unread/'||?1", &.{digest})) catch return -1;
    return status(self.commit());
}

// New metadata in a DNG changes its contents but not its pixels. `moved` lists the old and the new contents, after the
// last sg_project_update_dng or sg_project_relink_photo and before the commit. Another photo can still have the old ones.
pub export fn sg_project_move_unread(self: *Project, moved: [*:0]const u8) i32 {
    write(self,
        \\INSERT OR IGNORE INTO catalogue_metadata(key,record)
        \\SELECT 'unread/'||(j.value->>1),m.record FROM json_each(?) j JOIN catalogue_metadata m ON m.key='unread/'||(j.value->>0)
    , &.{moved}) catch return -1;
    return status(dropUnread(self));
}

// Two photos can have the same contents, so only the last one takes the key along.
fn dropUnread(self: *Project) Error!void {
    try write(self,
        \\DELETE FROM catalogue_metadata WHERE key GLOB 'unread/*' AND substr(key,8) NOT IN
        \\ (SELECT record->>'digest' FROM photos WHERE record->>'digest' IS NOT NULL)
    , &.{});
}

pub export fn sg_project_query_tracked_folders(self: *Project) ?*Rows {
    return self.prepare("SELECT record FROM catalogue_metadata WHERE key='tracked_folders'") catch null;
}

pub export fn sg_project_save_tracked_folders(self: *Project, record: [*:0]const u8) i32 {
    self.begin(save_folders) catch return -1;
    defer self.rollback();
    self.put(&.{record}) catch return -1;
    return status(self.commit());
}

pub export fn sg_project_next(self: *Project, rows: *Rows, record: *[*c]const u8, length: *usize) i32 {
    const found = self.next(rows, record, length) catch return -1;
    return if (found) 1 else 0;
}

pub export fn sg_project_rows_close(rows: ?*Rows) void {
    _ = c.sqlite3_finalize(rows);
}

// Created only on a successful first import. The source ID survives renames
// and normal removal. Undo Import alone forgets it. A reset does not make
// a local Develop edit eligible for a later automatic transfer.
const ledger_schema =
    \\CREATE TABLE IF NOT EXISTS classic_imports(id TEXT PRIMARY KEY, edited INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID
;

pub export fn sg_project_classic_ids(self: *Project) ?*Rows {
    if (scalarEquals(self.db, "SELECT count(*) FROM sqlite_schema WHERE name='classic_imports'", "0"))
        return self.prepare("SELECT NULL WHERE 0") catch null;
    return self.prepare("SELECT json_object('id',id,'edited',edited) FROM classic_imports") catch null;
}

pub export fn sg_project_begin_classic(self: *Project, count: i64) i32 {
    self.begin("INSERT INTO photos(path,record,rendering,rowid) VALUES(?1,?2,json_extract(?2,'$.rendering'),?3)") catch return -1;
    self.exec(ledger_schema) catch {
        self.rollback();
        return -1;
    };
    const start = sg_project_reserve(self, count);
    if (start == 0) {
        self.rollback();
        return -1;
    }
    self.next_photo = start;
    self.classic = self.prepare("INSERT INTO classic_imports(id,edited) VALUES(?,?)") catch {
        self.rollback();
        return -1;
    };
    return 0;
}

pub export fn sg_project_put_classic(self: *Project, key: [*:0]const u8, record: [*:0]const u8, source: [*:0]const u8, edited: bool) i32 {
    const insert = self.classic orelse return status(self.fail("No Lightroom import is active."));
    defer _ = c.sqlite3_reset(insert);
    defer _ = c.sqlite3_clear_bindings(insert);
    if (c.sqlite3_bind_text(insert, 1, source, -1, null) != c.SQLITE_OK or
        c.sqlite3_bind_int(insert, 2, @intFromBool(edited)) != c.SQLITE_OK or c.sqlite3_step(insert) != c.SQLITE_DONE)
        return status(self.sqliteFail());
    return sg_project_put_photo(self, key, record);
}

// Run after inserts, in the same transaction as Import, Undo or Redo.
// Claim the source once under the write lock. Preserve the current row,
// including any new rating, completed preview, relink and export history.
pub export fn sg_project_classic_edits(self: *Project, key: [*:0]const u8, source: [*:0]const u8, edits: [*:0]const u8, note: [*:0]const u8, undo: bool) i32 {
    if (self.writing != .normal or c.sqlite3_get_autocommit(self.db) != 0)
        return status(self.fail("No Lightroom import is active."));
    const changed = "The imported photos changed. Try again.";
    const claim = if (undo) "UPDATE classic_imports SET edited=0 WHERE id=? AND edited=1" else "UPDATE classic_imports SET edited=1 WHERE id=? AND edited=0";
    write(self, claim, &.{source}) catch return -1;
    if (c.sqlite3_changes(self.db) != 1) return status(self.fail(changed));
    write(self,
        \\UPDATE photos SET record=CASE WHEN ?2='null' THEN json_remove(json_set(record,'$.edits',json(?1)),'$.classicNote')
        \\ ELSE json_set(record,'$.edits',json(?1),'$.classicNote',json(?2)) END
        \\WHERE path=?3 AND record->>'classicID'=?4
    , &.{ edits, note, key, source }) catch return -1;
    if (c.sqlite3_changes(self.db) != 1) return status(self.fail(changed));
    return 0;
}

fn sg_project_begin_photos(self: *Project) i32 {
    return status(self.begin(
        \\INSERT INTO photos(path,record,rendering,rowid,dng)
        \\VALUES(?1,CASE WHEN json_type(?2,'$.dngDigest') IS NULL THEN ?2 ELSE json_remove(?2,'$.dngDigest') END,
        \\ json_extract(?2,'$.rendering'),?3,unhex(json_extract(?2,'$.dngDigest')))
        \\ON CONFLICT(path) DO UPDATE SET record=excluded.record, rendering=excluded.rendering, dng=excluded.dng
    ));
}

pub export fn sg_project_changes(self: *Project) i64 {
    return self.prior_changes + c.sqlite3_total_changes64(self.db);
}

// Only the header field belongs to this write. A Develop or export snapshot
// can be older than the user's latest edits.
pub export fn sg_project_orientation(self: *Project, keys: [*:0]const u8, digest: [*:0]const u8, value: [*:0]const u8) i32 {
    self.begin(
        \\UPDATE photos SET record=json_set(record,'$.exifOrientation',CAST(?3 AS INTEGER))
        \\WHERE path IN (SELECT value FROM json_each(?1)) AND record->>'digest'=?2
        \\AND record->>'exifOrientation' IS NULL AND CAST(?3 AS INTEGER) BETWEEN 1 AND 8
    ) catch return -1;
    defer self.rollback();
    self.put(&.{ keys, digest, value }) catch return -1;
    return status(self.commit());
}

pub export fn sg_project_begin_dng(self: *Project) i32 {
    return status(self.begin(
        \\UPDATE photos SET record=json_replace(record,'$.digest',?3),dng=unhex(?4)
        \\WHERE path=?1 AND record->>'digest'=?2 AND (dng=unhex(?4) OR (dng IS NULL AND ?2=?3))
    ));
}

pub export fn sg_project_update_dng(self: *Project, key: [*:0]const u8, old: [*:0]const u8, new: [*:0]const u8, picture_hash: [*:0]const u8) i32 {
    self.put(&.{ key, old, new, picture_hash }) catch return -1;
    if (c.sqlite3_changes(self.db) != 1) return status(self.fail("The original changed during verification."));
    return 0;
}

// Never upsert a move. A collision or a missing source invalidates the entire
// group of versions. Updating in place also preserves the original import order.
pub export fn sg_project_begin_relink(self: *Project) i32 {
    // Keep unknown keys and finish an interrupted Add in the same transaction.
    self.begin(
        \\UPDATE OR ABORT photos SET path=?1, record=CASE WHEN ?4=''
        \\THEN json_replace(record,'$.url',?2)
        \\ELSE json_patch(json_remove(record,'$.pending'),?4) END
        \\WHERE path=?3 AND json_type(record,'$.url')='text'
    ) catch return -1;
    self.writing = .relink;
    return 0;
}

pub export fn sg_project_relink_photo(self: *Project, old: [*:0]const u8, new: [*:0]const u8, url: [*:0]const u8, completed: [*:0]const u8) i32 {
    self.put(&.{ new, url, old, completed }) catch return -1;
    if (c.sqlite3_changes(self.db) != 1) return status(self.fail("The original is no longer in this project."));
    return 0;
}

pub export fn sg_project_relink_folders(self: *Project, record: [*:0]const u8) i32 {
    return status(self.relinkFolders(record));
}

pub export fn sg_project_begin_marks(self: *Project) i32 {
    return status(self.begin("UPDATE photos SET record=json_set(record,'$.rating',?3,'$.flag',?2) WHERE path=?1"));
}

pub export fn sg_project_put_mark(self: *Project, path: [*:0]const u8, rating: i64, flag: [*:0]const u8) i32 {
    if (c.sqlite3_bind_int64(self.writer, 3, rating) != c.SQLITE_OK) return status(self.sqliteFail());
    self.put(&.{ path, flag }) catch return -1;
    if (c.sqlite3_changes(self.db) != 1) return status(self.fail("The selection changed. Try again."));
    return 0;
}

pub export fn sg_project_begin_filters(self: *Project) i32 {
    // Filter names are unique in a project. Preserve unknown options when
    // another collection is added or removed, without reviving deleted rows.
    return status(self.begin(
        \\INSERT INTO saved_filters(id,record) VALUES(1,?1)
        \\ON CONFLICT(id) DO UPDATE SET record=(
        \\  SELECT json_group_array(json(CASE WHEN item.type='object' THEN
        \\    json_patch(coalesce((SELECT old.value FROM json_each(saved_filters.record) old
        \\      WHERE old.value->>'name'=item.value->>'name' LIMIT 1),'{}'),item.value)
        \\    ELSE item.value END))
        \\  FROM json_each(excluded.record) item)
    ));
}

// Allocate in listing order, before any early rating can insert a row.
// Never reuse a number held by Undo, even when the last photo was removed.
pub export fn sg_project_reserve(self: *Project, count: i64) i64 {
    const query = self.prepare("SELECT coalesce(max(rowid),0) FROM photos") catch return 0;
    defer _ = c.sqlite3_finalize(query);
    if (c.sqlite3_step(query) != c.SQLITE_ROW) {
        self.sqliteFail() catch {};
        return 0;
    }
    const first = @max(self.next_photo, c.sqlite3_column_int64(query, 0) +| 1, 1);
    if (count > std.math.maxInt(i64) - first) {
        self.fail("The project is full.") catch {};
        return 0;
    }
    self.next_photo = first + count;
    return first;
}

fn sg_project_put_photo(self: *Project, path: [*:0]const u8, record: [*:0]const u8) i32 {
    // Leave holes for Undo even when we removed the last row before importing.
    if (self.next_photo != 0) {
        if (c.sqlite3_bind_int64(self.writer, 3, self.next_photo) != c.SQLITE_OK) return status(self.sqliteFail());
        self.next_photo += 1;
    }
    return status(self.put(&.{ path, record }));
}

pub export fn sg_project_put_filters(self: *Project, record: [*:0]const u8) i32 {
    return status(self.put(&.{record}));
}

pub export fn sg_project_commit(self: *Project) i32 {
    return status(self.commit());
}

pub export fn sg_project_rollback(self: *Project) void {
    self.rollback();
}

const alloc = std.heap.c_allocator;
const Json = std.json.Value;

// At most 256 records per page so verification and relinks have bounded memory.
// Path and JSON are both NUL-free. The page belongs to the caller.
pub export fn sg_project_page(self: *Project, rows: *Rows, length: *usize, done: *bool) ?[*]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(alloc);
    length.* = 0;
    for (0..256) |_| {
        var record: [*c]const u8 = null;
        var size: usize = 0;
        const found = self.next(rows, &record, &size) catch return null;
        if (!found) {
            done.* = true;
            break;
        }
        const key = c.sqlite3_column_text(rows, 1);
        const n: usize = @intCast(c.sqlite3_column_bytes(rows, 1));
        if (key == null or n == 0 or std.mem.indexOfScalar(u8, key[0..n], 0) != null or
            std.mem.indexOfScalar(u8, record[0..size], 0) != null)
        {
            _ = status(self.fail("A photo does not match its project entry."));
            return null;
        }
        const row = c.sqlite3_column_int64(rows, 3);
        bytes.appendSlice(alloc, std.mem.asBytes(&row)) catch @panic("out of memory");
        bytes.appendSlice(alloc, key[0..n]) catch @panic("out of memory");
        bytes.append(alloc, 0) catch @panic("out of memory");
        bytes.appendSlice(alloc, record[0..size]) catch @panic("out of memory");
        bytes.append(alloc, 0) catch @panic("out of memory");
    }
    const data = bytes.toOwnedSlice(alloc) catch @panic("out of memory");
    length.* = data.len;
    return data.ptr;
}

pub export fn sg_bytes_free(bytes: [*]u8, length: usize) void {
    alloc.free(bytes[0..length]);
}

fn listed(name: []const u8, fields: []const u8) bool {
    var names = std.mem.tokenizeScalar(u8, fields, ' ');
    while (names.next()) |field| if (std.mem.eql(u8, name, field)) return true;
    return false;
}

// Required fields are always encoded. Absent optionals and map entries are
// deliberate removals. Carry unrecognised siblings through a known-field save.
fn preserve(a: std.mem.Allocator, old: Json, new: *Json, parent: []const u8, defaults: Json) !bool {
    if (old != .object or new.* != .object) return false;
    var changed = false;
    var it = old.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const prior = entry.value_ptr.*;
        if (new.object.getPtr(key)) |next| {
            if (try preserve(a, prior, next, key, defaults)) changed = true;
        } else if (std.mem.eql(u8, parent, "edits") and defaults.object.get(key) != null and listed(key, "basic curves colour finishing")) {
            // Reset to a full neutral group if future controls still need a home.
            var neutral = defaults.object.get(key).?;
            if (try preserve(a, prior, &neutral, key, defaults)) {
                try new.object.put(a, key, neutral);
                changed = true;
            }
        } else if (std.mem.eql(u8, parent, "earlier") and std.mem.eql(u8, key, "profile")) {
            // This profile belongs to the edit that just moved into history.
            continue;
        } else if (!listed(parent, "mixer grading primaries grayMixer") and
            !listed(key, "pending focus virtualCopy stack snapshots creditKeywords copyright exif correctedCapture requiresLensWarp nefWarpChecked noiseReduced recipe written proRAWColour rendering earlier earlierProRAW serial focalLength aperture iso shutter tint white vibrance framing glow repairs masks sensorOrientation grayMixer perspective"))
        {
            try new.object.put(a, key, prior);
            changed = true;
        }
    }
    return changed;
}

fn mergeRecord(a: std.mem.Allocator, prior: []const u8, record: [:0]const u8, defaults: []const u8) ![:0]const u8 {
    const options = std.json.ParseOptions{ .parse_numbers = false };
    const old = try std.json.parseFromSliceLeaky(Json, a, prior, options);
    var new = try std.json.parseFromSliceLeaky(Json, a, record, options);
    const neutral = try std.json.parseFromSliceLeaky(Json, a, defaults, options);
    if (old != .object or new != .object or neutral != .object) return error.InvalidRecord;
    if (!try preserve(a, old, &new, "photo", neutral)) return record;
    return a.dupeSentinel(u8, try std.json.Stringify.valueAlloc(a, new, .{}), 0);
}

fn write(self: *Project, sql: [*:0]const u8, args: []const [*:0]const u8) Error!void {
    self.finishWriter();
    self.writer = try self.prepare(sql);
    try self.put(args);
}

// Only Undo holds the deleted rows. Keep the exact stored records, including
// unknown fields, and the original rowids for import and delivery order.
pub export fn sg_project_begin_removal(self: *Project) i32 {
    return status(self.beginWrite());
}

pub export fn sg_project_remove(self: *Project, keys: [*:0]const u8, count: usize, length: *usize, classic: bool) ?[*]u8 {
    const selection =
        \\'id',p.rowid,'record',p.record,'rendering',p.rendering,
        \\ 'exports',(SELECT json_group_array(json_array(x.id,hex(x.fingerprint),a.value,e.value,s.value,x.rendering,x.finished))
        \\ FROM exports x JOIN export_values a ON a.id=x.photo JOIN export_values e ON e.id=x.edits
        \\ JOIN export_values s ON s.id=x.settings WHERE x.owner=p.rowid),
        \\ 'unread',(SELECT u.record FROM catalogue_metadata u WHERE u.key='unread/'||(p.record->>'digest')))),
        \\ (SELECT max(rowid) FROM photos)
        \\FROM json_each(?) k CROSS JOIN photos p WHERE p.path=k.value
    ;
    const classic_prefix = "SELECT json_group_array(json_object('path',p.path,'dng',hex(p.dng),'edited',(SELECT edited FROM classic_imports WHERE id=p.record->>'classicID'),";
    const ordinary_prefix = "SELECT json_group_array(json_object(";
    self.finishWriter();
    self.writer = self.prepare(if (classic) classic_prefix ++ selection else ordinary_prefix ++ selection) catch return null;
    const row = self.writer.?;
    if (c.sqlite3_bind_text(row, 1, keys, -1, null) != c.SQLITE_OK or c.sqlite3_step(row) != c.SQLITE_ROW) {
        _ = status(self.sqliteFail());
        return null;
    }
    self.next_photo = @max(self.next_photo, c.sqlite3_column_int64(row, 1) + 1);
    const data = c.sqlite3_column_text(row, 0);
    if (data == null) {
        _ = status(self.sqliteFail());
        return null;
    }
    const saved = alloc.dupe(u8, std.mem.span(data)) catch {
        _ = status(self.fail("Cannot save the removed photos for Undo."));
        return null;
    };
    removeRows(self, keys, count, classic) catch {
        alloc.free(saved);
        return null;
    };
    length.* = saved.len;
    return saved.ptr;
}

fn removeRows(self: *Project, keys: [*:0]const u8, count: usize, classic: bool) Error!void {
    try self.exec("PRAGMA secure_delete=ON");
    try write(self, "DELETE FROM exports WHERE owner IN (SELECT rowid FROM photos WHERE path IN (SELECT value FROM json_each(?)))", &.{keys});
    if (c.sqlite3_changes(self.db) != 0) try self.exec(
        \\DELETE FROM export_values WHERE id NOT IN
        \\ (SELECT photo FROM exports UNION SELECT edits FROM exports UNION SELECT settings FROM exports)
    );
    if (classic) {
        try write(self, "DELETE FROM classic_imports WHERE id IN (SELECT record->>'classicID' FROM photos WHERE path IN (SELECT value FROM json_each(?)))", &.{keys});
        if (c.sqlite3_changes64(self.db) != count) return self.fail("The imported photos changed. Try again.");
    }
    try write(self, "DELETE FROM photos WHERE path IN (SELECT value FROM json_each(?))", &.{keys});
    if (c.sqlite3_changes64(self.db) != count) return self.fail("The selection changed. Try again.");
    try dropUnread(self);
}

pub export fn sg_project_restore(self: *Project, saved: [*:0]const u8, targets: [*:0]const u8, classic: bool) i32 {
    return status(restoreRows(self, saved, targets, classic));
}

fn restoreRows(self: *Project, saved: [*:0]const u8, targets: [*:0]const u8, classic: bool) Error!void {
    if (classic) {
        // Restore the exact paths. Never replace a photo added after Undo.
        try write(self, "INSERT INTO classic_imports(id,edited) SELECT json_extract(value,'$.record') ->> 'classicID',value->>'edited' FROM json_each(?)", &.{saved});
        try write(self, "INSERT INTO photos(rowid,path,record,rendering,dng) SELECT value->>'id',value->>'path',value->>'record',value->>'rendering',unhex(nullif(value->>'dng','')) FROM json_each(?)", &.{saved});
    } else {
        // A matching reimport can already have deliveries of its own.
        try write(self,
            \\UPDATE exports SET owner=json_extract(?1,'$[0].id')
            \\WHERE owner=(SELECT rowid FROM photos WHERE path=json_extract(?2,'$[0][0]'))
        , &.{ saved, targets });
        // Both arrays follow removal order. A join on json_each.key rescans all
        // targets per photo, so advance the two cursors together instead.
        const rows = try self.prepare("SELECT value FROM json_each(?)");
        defer _ = c.sqlite3_finalize(rows);
        const paths = try self.prepare("SELECT value FROM json_each(?)");
        defer _ = c.sqlite3_finalize(paths);
        if (c.sqlite3_bind_text(rows, 1, saved, -1, null) != c.SQLITE_OK or
            c.sqlite3_bind_text(paths, 1, targets, -1, null) != c.SQLITE_OK) return self.sqliteFail();
        self.finishWriter();
        self.writer = try self.prepare(
            \\INSERT INTO photos(rowid,path,record,rendering,dng)
            \\VALUES(?1->>'id', ?2->>0, json_replace(?1->>'record','$.url',?2->>1,'$.digest',?2->>2), ?1->>'rendering',unhex(?2->>3))
            \\ON CONFLICT(path) DO UPDATE SET rowid=excluded.rowid,record=excluded.record,rendering=excluded.rendering,dng=excluded.dng
        );
        while (true) {
            var row: [*c]const u8 = null;
            var path: [*c]const u8 = null;
            var length: usize = 0;
            const more = try self.next(rows, &row, &length);
            if (more != try self.next(paths, &path, &length)) return self.fail("The selection changed. Try again.");
            if (!more) break;
            try self.put(&.{ row, path });
        }
    }
    const deliveries = " FROM json_each(?) r, json_each(r.value,'$.exports') x ";
    try write(self,
        \\INSERT OR IGNORE INTO export_values(value)
        \\SELECT v.value
    ++ deliveries ++ ", json_each(x.value) v WHERE v.key BETWEEN 2 AND 4", &.{saved});
    try write(self,
        \\INSERT INTO exports
        \\SELECT x.value->>0, r.value->>'id', unhex(x.value->>1), p.id,e.id,s.id,x.value->>5,x.value->>6
    ++ deliveries ++
        \\JOIN export_values p ON p.value=x.value->>2 JOIN export_values e ON e.value=x.value->>3
        \\JOIN export_values s ON s.value=x.value->>4
    , &.{saved});
    try write(self,
        \\INSERT OR IGNORE INTO catalogue_metadata(key,record)
        \\SELECT 'unread/'||(value->>'record'->>'digest'),value->>'unread' FROM json_each(?) WHERE value->>'unread' IS NOT NULL
    , &.{saved});
    try dropUnread(self);
}

pub export fn sg_project_brushes(self: *Project, set: *const @import("masks.zig").Set, out: *?*Book) i32 {
    var reader = brushes.Reader{ .db = self.db };
    defer reader.deinit();
    out.* = Book.collect(set, &reader) catch |err| return status(self.fail(switch (err) {
        error.MissingBrush => "A saved brush stroke is missing.",
        error.DamagedBrush => "A saved brush stroke is damaged.",
        error.BrushLimit => "The saved brush strokes exceed the size limit.",
        else => "Could not read the saved brush strokes.",
    }));
    return 0;
}

pub export fn sg_project_update_notice(self: *Project) ?*Rows {
    return self.prepare("SELECT record FROM catalogue_metadata WHERE key='update_notice'") catch null;
}

pub export fn sg_project_dismiss_update(self: *Project) i32 {
    self.begin("DELETE FROM catalogue_metadata WHERE key='update_notice'") catch return -1;
    defer self.rollback();
    self.put(&.{}) catch return -1;
    return status(self.commit());
}

pub export fn sg_project_save(self: *Project, data: [*]const u8, length: usize, defaults: [*]const u8, size: usize, pending: ?[*:0]const u8, reserved: ?[*]const i64, books: [*]const *const Book, count: usize, edited: ?[*:0]const u8, notice: ?[*:0]const u8, unread: ?[*:0]const u8) i32 {
    if (sg_project_begin_photos(self) != 0) return -1;
    defer self.rollback();
    if (self.newest >= brushes.version) {
        brushes.save(self.db, books[0..count]) catch return status(self.fail("Could not save the brush strokes."));
    } else if (count != 0) return status(self.fail(newer_failure));
    const prior = self.prepare(
        \\SELECT CASE WHEN rendering IS NULL THEN record
        \\  ELSE json_set(record,'$.rendering',json(rendering)) END,
        \\  json_extract(record,'$.digest'),json_type(record,'$.pending')='object' FROM photos WHERE path=?
    ) catch return -1;
    defer _ = c.sqlite3_finalize(prior);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var discard: ?*c.sqlite3_stmt = null;
    defer if (discard) |statement| {
        _ = c.sqlite3_finalize(statement);
    };
    var bytes = data[0..length];
    var index: usize = 0;
    while (bytes.len > 0) : (index += 1) {
        const k = std.mem.indexOfScalar(u8, bytes, 0) orelse return status(self.fail("Invalid photo key."));
        const key = bytes[0..k :0];
        bytes = bytes[k + 1 ..];
        const n = std.mem.indexOfScalar(u8, bytes, 0) orelse return status(self.fail("Invalid photo record."));
        var record = bytes[0..n :0];
        bytes = bytes[n + 1 ..];
        // A blank record withdraws only a provisional edit. Keep this in
        // the same transaction as Undo on the rest of a mixed selection.
        if (n == 0) {
            if (discard == null) discard = self.prepare(
                \\DELETE FROM photos WHERE path=? AND json_type(record,'$.pending')='object'
            ) catch return -1;
            const statement = discard.?;
            if (c.sqlite3_bind_text64(statement, 1, key.ptr, k, null, c.SQLITE_UTF8) != c.SQLITE_OK or
                c.sqlite3_step(statement) != c.SQLITE_DONE) return status(self.sqliteFail());
            _ = c.sqlite3_reset(statement);
            continue;
        }
        if (c.sqlite3_bind_text64(prior, 1, key.ptr, k, null, c.SQLITE_UTF8) != c.SQLITE_OK) return status(self.sqliteFail());
        switch (c.sqlite3_step(prior)) {
            c.SQLITE_ROW => {
                const old = c.sqlite3_column_text(prior, 0);
                if (old == null) return status(self.sqliteFail());
                // Admission runs under the same write lock as the insert. Add
                // alone can complete its own provisional record, identified by UUID.
                if (pending) |expected| {
                    const digest = c.sqlite3_column_text(prior, 1);
                    if (digest == null or c.sqlite3_column_int(prior, 2) == 0 or !std.mem.eql(u8, std.mem.span(digest), std.mem.span(expected)))
                        return status(self.fail("Another photo in this project already uses this destination."));
                }
                _ = arena.reset(.retain_capacity);
                record = mergeRecord(arena.allocator(), std.mem.span(old), record, defaults[0..size]) catch return status(self.fail("Cannot update this photo record."));
            },
            c.SQLITE_DONE => {},
            else => return status(self.sqliteFail()),
        }
        _ = c.sqlite3_reset(prior);
        if (reserved) |order| {
            if (order[index] != 0) {
                if (c.sqlite3_bind_int64(self.writer, 3, order[index]) != c.SQLITE_OK) return status(self.sqliteFail());
                self.put(&.{ key.ptr, record.ptr }) catch return -1;
                continue;
            }
        }
        if (sg_project_put_photo(self, key.ptr, record.ptr) != 0) return -1;
    }
    if (notice) |record| write(self, "INSERT OR REPLACE INTO catalogue_metadata VALUES('update_notice',?)", &.{record}) catch return -1;
    if (edited) |ids| write(self, "UPDATE classic_imports SET edited=1 WHERE id IN (SELECT value FROM json_each(?))", &.{ids}) catch return -1;
    if (unread) |digest| write(self, "INSERT OR IGNORE INTO catalogue_metadata(key,record) VALUES('unread/'||?1,'')", &.{digest}) catch return -1;
    return status(self.commit());
}

// Canonical JSON values (photo, edits and settings) are shared across exports.
fn addExports(self: *Project) Error!void {
    try self.exec(
        \\CREATE TABLE IF NOT EXISTS export_values(id INTEGER PRIMARY KEY, value TEXT NOT NULL UNIQUE);
        \\CREATE TABLE IF NOT EXISTS exports(
        \\ id INTEGER PRIMARY KEY AUTOINCREMENT, owner INTEGER NOT NULL,
        \\ fingerprint BLOB NOT NULL, photo INTEGER NOT NULL, edits INTEGER NOT NULL,
        \\ settings INTEGER NOT NULL, rendering INTEGER NOT NULL, finished INTEGER NOT NULL);
        \\CREATE INDEX IF NOT EXISTS export_owner ON exports(owner);
        \\CREATE INDEX IF NOT EXISTS export_fingerprint ON exports(fingerprint);
    );
}

// A second connection changes data_version, local writes change total_changes.
pub export fn sg_project_revision(self: *Project) i64 {
    self.checkCurrent() catch return -1;
    return sg_project_changes(self);
}

pub export fn sg_project_query_originals(self: *Project) ?*Rows {
    // Snapshot just the keys in index order. A rating cannot change this
    // byte string. Project keys never contain NUL, including virtual copies.
    return self.prepare("SELECT coalesce(group_concat(path,char(0)),'') FROM (SELECT path FROM photos ORDER BY path)") catch null;
}

pub export fn sg_project_record_export(self: *Project, key: [*:0]const u8, photo: [*:0]const u8, edits: [*:0]const u8, settings: [*:0]const u8, rendering: i64, digest: *const [32]u8, book: ?*const Book) i32 {
    self.begin("INSERT INTO export_values(value) VALUES(?),(?),(?) ON CONFLICT(value) DO NOTHING") catch return -1;
    defer self.rollback();
    if (book) |nodes| brushes.save(self.db, &.{nodes}) catch return status(self.fail("Could not save the exported masks."));
    recordExport(self, key, photo, edits, settings, rendering, digest) catch return -1;
    return status(self.commit());
}

fn recordExport(self: *Project, key: [*:0]const u8, photo: [*:0]const u8, edits: [*:0]const u8, settings: [*:0]const u8, rendering: i64, digest: *const [32]u8) Error!void {
    try self.put(&.{ photo, edits, settings });
    const row = try self.prepare(
        \\INSERT INTO exports SELECT NULL,original.rowid,?1, p.id, e.id, s.id, ?2, unixepoch()
        \\FROM export_values p, export_values e, export_values s, photos original
        \\WHERE p.value=?3 AND e.value=?4 AND s.value=?5 AND original.path=?6
    );
    defer _ = c.sqlite3_finalize(row);
    if (c.sqlite3_bind_blob(row, 1, digest, 32, null) != c.SQLITE_OK or
        c.sqlite3_bind_int64(row, 2, rendering) != c.SQLITE_OK) return self.sqliteFail();
    for ([_][*:0]const u8{ photo, edits, settings, key }, 3..) |value, i| {
        if (c.sqlite3_bind_text(row, @intCast(i), value, -1, null) != c.SQLITE_OK) return self.sqliteFail();
    }
    if (c.sqlite3_step(row) != c.SQLITE_DONE) return self.sqliteFail();
    if (c.sqlite3_changes(self.db) != 1) return self.fail("Cannot save this export.");
}

const picture = @import("picture.zig");

fn matchesPicture(context: ?*c.sqlite3_context, _: c_int, args: [*c]?*c.sqlite3_value) callconv(.c) void {
    c.sqlite3_result_int(context, 0);
    if (c.sqlite3_value_bytes(args[0]) != @sizeOf(picture.Query)) return;
    const query: *const picture.Query = @ptrCast(c.sqlite3_value_blob(args[0]) orelse return);
    const encoded = c.sqlite3_value_text(args[1]);
    if (encoded == null) return;
    var cells: picture.Signature = undefined;
    const decoder = std.base64.standard.Decoder;
    const text = std.mem.span(encoded);
    if ((decoder.calcSizeForSlice(text) catch return) != cells.len) return;
    decoder.decode(&cells, text) catch return;
    if (picture.sg_picture_matches(query, &cells)) c.sqlite3_result_int(context, 1);
}

pub export fn sg_project_exports(self: *Project, hex: ?[*:0]const u8, query: ?*const picture.Query) ?*Rows {
    var digest: [32]u8 = undefined;
    const needle: []const u8 = if (hex) |key| std.fmt.hexToBytes(&digest, std.mem.span(key)) catch return null else query orelse return null;
    const select =
        \\SELECT json_object('owner',original.path,'ownerDigest',CASE WHEN original.dng IS NOT NULL THEN original.record->>'digest' END,
        \\                   'photo',json(p.value),'edits',json(e.value),'settings',json(s.value),
        \\                   'rendering',x.rendering,'finished',x.finished)
        \\FROM exports x JOIN export_values p ON x.photo=p.id JOIN export_values e ON x.edits=e.id
        \\JOIN export_values s ON x.settings=s.id JOIN photos original ON original.rowid=x.owner
    ;
    const order = " ORDER BY x.rowid DESC";
    const rows = self.prepare(if (hex != null) select ++ " WHERE x.fingerprint=?" ++ order else select ++
        " WHERE picture_matches(?,json_extract(p.value,'$.picture'))" ++ order) catch return null;
    // The cursor outlives the Swift buffer.
    const size: c_int = @intCast(needle.len);
    const copy = c.sqlite3_malloc(size) orelse {
        _ = status(self.fail("Cannot query exports."));
        _ = c.sqlite3_finalize(rows);
        return null;
    };
    @memcpy(@as([*]u8, @ptrCast(copy))[0..needle.len], needle);
    if (c.sqlite3_bind_blob(rows, 1, copy, size, c.sqlite3_free) != c.SQLITE_OK) {
        _ = status(self.sqliteFail());
        _ = c.sqlite3_finalize(rows);
        return null;
    }
    return rows;
}

const testing = std.testing;

fn testOpen(path: [*:0]const u8, create: bool) !*Project {
    var handle: ?*Project = null;
    if (sg_project_open(path, create, 2, &handle) != 0) {
        sg_project_close(handle);
        return error.OpenFailed;
    }
    if (sg_project_pending(handle.?)) try handle.?.commit();
    return handle.?;
}

fn testPath(tmp: *std.testing.TmpDir, name: []const u8) ![:0]u8 {
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &root);
    return std.fs.path.joinZ(testing.allocator, &.{ root[0..length], name });
}

fn expectRecords(rows: ?*Rows, self: *Project, expected: []const []const u8) !void {
    const query = rows orelse return error.QueryFailed;
    defer sg_project_rows_close(query);
    var record: [*c]const u8 = null;
    var length: usize = 0;
    for (expected) |value| {
        try testing.expectEqual(1, sg_project_next(self, query, &record, &length));
        try testing.expectEqualStrings(value, record[0..length]);
    }
    try testing.expectEqual(0, sg_project_next(self, query, &record, &length));
}

fn expectMessage(expected: []const u8, self: ?*Project) !void {
    try testing.expectEqualStrings(expected, std.mem.span(sg_project_error(self)));
}

test "Undo pairs each saved photo with its new path without scanning all targets per row" {
    const self = try testOpen(":memory:", true);
    defer sg_project_close(self);
    const inputs = try self.prepare(
        \\WITH RECURSIVE ids(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM ids WHERE i<512)
        \\SELECT json_group_array(json_object('id',i,'record',printf('{"url":"old","future":%d}',i),'exports',json_array())),
        \\       json_group_array(json_array('path'||i,'url'||i)) FROM ids
    );
    defer _ = c.sqlite3_finalize(inputs);
    try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(inputs));
    // Give a linear plan nearly 1,000 VM instructions per photo, independent of machine speed.
    const budget = struct {
        fn stop(_: ?*anyopaque) callconv(.c) c_int {
            return 1;
        }
    };
    c.sqlite3_progress_handler(self.db, 500_000, budget.stop, null);
    try restoreRows(self, c.sqlite3_column_text(inputs, 0), c.sqlite3_column_text(inputs, 1), false);
    c.sqlite3_progress_handler(self.db, 0, null, null);
    try testing.expect(scalarEquals(self.db,
        \\SELECT count(*) FROM photos WHERE path='path'||rowid
        \\AND record->>'url'='url'||rowid AND record->>'future'=rowid
    , "512"));
}

test "a project update drops the retired ProRAW marker without removing future edits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const saved =
        \\{"edits":{"earlierProRAW":true,"future":42}}
    ;
    const current =
        \\{"edits":{"exposure":0.3}}
    ;
    const expected =
        \\{"edits":{"exposure":0.3,"future":42}}
    ;
    try testing.expectEqualStrings(expected, try mergeRecord(arena.allocator(), saved, current, "{}"));
}

test "records round trip in insertion order and updates keep their place" {
    const self = try testOpen(":memory:", true);
    defer sg_project_close(self);
    try expectRecords(sg_project_query_filters(self), self, &.{});
    try testing.expectEqual(0, sg_project_begin_photos(self));
    try testing.expectEqual(0, sg_project_put_photo(self, "/b", "\"one\""));
    try testing.expectEqual(0, sg_project_put_photo(self, "/a", "\"two\""));
    try testing.expectEqual(0, sg_project_put_photo(self, "/b", "\"caf\u{e9}\""));
    try testing.expectEqual(0, sg_project_commit(self));
    try expectRecords(sg_project_query_photos(self), self, &.{ "\"caf\u{e9}\"", "\"two\"" });
    for ([_][*:0]const u8{ "[]", "[1]" }) |value| {
        try testing.expectEqual(0, sg_project_begin_filters(self));
        try testing.expectEqual(0, sg_project_put_filters(self, value));
        try testing.expectEqual(0, sg_project_commit(self));
    }
    try expectRecords(sg_project_query_filters(self), self, &.{"[1]"});
}

test "relink rejects stale keys and conflicts without losing versions or changing order" {
    const self = try testOpen(":memory:", true);
    defer sg_project_close(self);
    try self.exec("INSERT INTO catalogue_metadata VALUES('future','keep')");
    try testing.expectEqual(0, sg_project_begin_photos(self));
    try testing.expectEqual(0, sg_project_put_photo(self, "/a", "{\"url\":\"master\",\"extra\":1}"));
    try testing.expectEqual(0, sg_project_put_photo(self, "/b", "{\"url\":\"other\",\"extra\":1}"));
    try testing.expectEqual(0, sg_project_put_photo(self, "v:/a", "{\"url\":\"copy\",\"extra\":1}"));
    try testing.expectEqual(0, sg_project_commit(self));
    try testing.expectEqual(0, sg_project_begin_relink(self));
    try testing.expectEqual(-1, sg_project_relink_photo(self, "/gone", "/new", "missing", ""));
    sg_project_rollback(self);
    try testing.expectEqual(0, sg_project_begin_relink(self));
    try testing.expectEqual(0, sg_project_relink_photo(self, "/a", "/new", "moved", ""));
    try testing.expectEqual(-1, sg_project_relink_photo(self, "v:/a", "/b", "conflict", ""));
    sg_project_rollback(self);
    try expectRecords(sg_project_query_photos(self), self, &.{ "{\"url\":\"master\",\"extra\":1}", "{\"url\":\"other\",\"extra\":1}", "{\"url\":\"copy\",\"extra\":1}" });
    try testing.expectEqual(0, sg_project_begin_relink(self));
    try testing.expectEqual(0, sg_project_relink_photo(self, "/a", "/new", "moved", ""));
    try testing.expectEqual(0, sg_project_relink_photo(self, "v:/a", "v:/new", "edited", ""));
    const folders = "[\"file:///new/\",\"file:///b/\"]";
    try testing.expectEqual(0, sg_project_relink_folders(self, folders));
    try testing.expectEqual(0, sg_project_commit(self));
    try expectRecords(sg_project_query_tracked_folders(self), self, &.{folders});
    try testing.expect(scalarEquals(self.db, "SELECT record FROM catalogue_metadata WHERE key='future'", "keep"));
    try expectRecords(sg_project_query_photos(self), self, &.{ "{\"url\":\"moved\",\"extra\":1}", "{\"url\":\"other\",\"extra\":1}", "{\"url\":\"edited\",\"extra\":1}" });
}

test "tracked folders require a relink and can move without photos" {
    const self = try testOpen(":memory:", true);
    defer sg_project_close(self);
    const folders = "[\"file:///new/\"]";
    try testing.expectEqual(-1, sg_project_relink_folders(self, folders));
    try testing.expectEqual(0, sg_project_begin_photos(self));
    try testing.expectEqual(-1, sg_project_relink_folders(self, folders));
    sg_project_rollback(self);
    try expectRecords(sg_project_query_tracked_folders(self), self, &.{});
    try testing.expectEqual(0, sg_project_begin_relink(self));
    try testing.expectEqual(0, sg_project_relink_folders(self, folders));
    try testing.expectEqual(0, sg_project_commit(self));
    try testing.expectEqual(-1, sg_project_relink_folders(self, "[]"));
    try expectRecords(sg_project_query_tracked_folders(self), self, &.{folders});
    try expectRecords(sg_project_query_photos(self), self, &.{});
}

test "cancelled and failed folder writes roll back the photo moves too" {
    const self = try testOpen(":memory:", true);
    defer sg_project_close(self);
    const before = "[\"file:///old/\"]";
    const after = "[\"file:///new/\"]";
    try testing.expectEqual(0, sg_project_save_tracked_folders(self, before));
    try self.exec("INSERT INTO photos(path,record) VALUES('/old/a','{\"url\":\"old\"}')");
    for ([_]bool{ false, true }) |reject| {
        if (reject) try self.exec(
            \\CREATE TRIGGER reject_update BEFORE UPDATE ON catalogue_metadata
            \\BEGIN SELECT RAISE(ABORT,'metadata rejected'); END
        );
        try testing.expectEqual(0, sg_project_begin_relink(self));
        try testing.expectEqual(0, sg_project_relink_photo(self, "/old/a", "/new/a", "new", ""));
        if (reject) {
            try testing.expectEqual(-1, sg_project_relink_folders(self, after));
            try expectMessage("metadata rejected", self);
            try testing.expect(c.sqlite3_get_autocommit(self.db) != 0);
        } else {
            try testing.expectEqual(0, sg_project_relink_folders(self, after));
            try testing.expect(c.sqlite3_get_autocommit(self.db) == 0);
        }
        sg_project_rollback(self);
        try expectRecords(sg_project_query_tracked_folders(self), self, &.{before});
        try expectRecords(sg_project_query_photos(self), self, &.{"{\"url\":\"old\"}"});
        try testing.expect(scalarEquals(self.db, "SELECT path FROM photos", "/old/a"));
    }
}

test "rollback discards the write, keeps the message and allows another write" {
    const self = try testOpen(":memory:", true);
    defer sg_project_close(self);
    try testing.expectEqual(-1, sg_project_put_photo(self, "/a", "\"one\""));
    try testing.expectEqual(0, sg_project_begin_photos(self));
    try testing.expectEqual(0, sg_project_put_photo(self, "/a", "\"one\""));
    // The photo statement has no record bound, which the schema rejects.
    try testing.expectEqual(-1, sg_project_put_filters(self, "/b"));
    sg_project_rollback(self);
    sg_project_rollback(self);
    try expectMessage("NOT NULL constraint failed: photos.record", self);
    try expectRecords(sg_project_query_photos(self), self, &.{});
    try testing.expectEqual(0, sg_project_begin_photos(self));
    try testing.expectEqual(0, sg_project_put_photo(self, "/a", "\"two\""));
    try testing.expectEqual(0, sg_project_commit(self));
    try expectRecords(sg_project_query_photos(self), self, &.{"\"two\""});
}

test "only reuse an interrupted update's backup with identical records, brushes and import order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try testPath(&tmp, "source");
    defer testing.allocator.free(source);
    const copy = try testPath(&tmp, "copy");
    defer testing.allocator.free(copy);
    const live = try testOpen(source, true);
    defer sg_project_close(live);
    try brushes.save(live.db, &.{});
    try live.exec(
        \\INSERT INTO photos(path,record,dng) VALUES('a','{}',x'1234');
        \\INSERT INTO export_values(value) VALUES('a');
        \\INSERT INTO brush_nodes VALUES(x'01',NULL,1,x'80');
    );
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "copy", .data = "" });
    try testing.expectEqual(0, sg_project_backup(source, true, copy));
    try testing.expect(sg_project_matches_backup(source, copy));
    for ([_][*:0]const u8{
        "UPDATE photos SET rowid=2",
        "UPDATE photos SET dng=NULL",
        "UPDATE export_values SET value='b'",
        "UPDATE brush_nodes SET stroke=x'81'",
        "INSERT INTO catalogue_metadata VALUES('later','[]')",
    }) |change| {
        try live.exec(change);
        try testing.expect(!sg_project_matches_backup(source, copy));
        try live.exec("UPDATE photos SET rowid=1,dng=x'1234'; UPDATE export_values SET value='a'; UPDATE brush_nodes SET stroke=x'80'; DELETE FROM catalogue_metadata;");
    }
}

test "backup snapshots committed WAL rows, preserves unknown data and opens as a project" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try testPath(&tmp, "source");
    defer testing.allocator.free(source);
    const copy = try testPath(&tmp, "copy");
    defer testing.allocator.free(copy);
    const live = try testOpen(source, true);
    defer sg_project_close(live);
    try live.exec(
        \\PRAGMA journal_mode=WAL;
        \\INSERT INTO photos(path,record) VALUES('/offline','{"extra":true}');
        \\INSERT INTO saved_filters VALUES(1,'[1]');
        \\INSERT INTO catalogue_metadata VALUES('future','other');
        \\CREATE TABLE future(data BLOB);
        \\INSERT INTO future VALUES(x'1234');
    );
    live.version = try live.dataVersion(); // Switching journal mode changes data_version.
    const folders = "[\"file:///offline/\"]";
    try testing.expectEqual(0, sg_project_save_tracked_folders(live, folders));
    try testing.expectEqual(0, sg_project_begin_photos(live));
    try testing.expectEqual(0, sg_project_put_photo(live, "/offline", "\"unfinished\""));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "copy", .data = "" });
    try testing.expectEqual(0, sg_project_backup(source, true, copy));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "copy-wal", .{}));
    const restored = try testOpen(copy, false);
    defer sg_project_close(restored);
    try expectRecords(sg_project_query_photos(restored), restored, &.{"{\"extra\":true}"});
    try expectRecords(sg_project_query_filters(restored), restored, &.{"[1]"});
    try expectRecords(sg_project_query_tracked_folders(restored), restored, &.{folders});
    try testing.expect(scalarEquals(restored.db, "SELECT record FROM catalogue_metadata WHERE key='future'", "other"));
    try testing.expect(scalarEquals(restored.db, "SELECT hex(data) FROM future", "1234"));
    try testing.expect(scalarEquals(restored.db, "PRAGMA journal_mode", "delete"));
    try testing.expectEqual(0, sg_project_commit(live));
    try expectRecords(sg_project_query_photos(live), live, &.{"\"unfinished\""});
    try testing.expectEqual(-1, sg_project_backup(source, true, copy));
    try expectRecords(sg_project_query_photos(restored), restored, &.{"{\"extra\":true}"});
}

test "backup upgrades only the copy of an earlier catalogue without settings tables" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try testPath(&tmp, "source");
    defer testing.allocator.free(source);
    const copy = try testPath(&tmp, "copy");
    defer testing.allocator.free(copy);
    const live = try testOpen(source, true);
    defer sg_project_close(live);
    try live.exec("PRAGMA application_id=0; DROP TABLE saved_filters; DROP TABLE catalogue_metadata; INSERT INTO photos(path,record) VALUES('/b','\"two\"'),('/a','\"one\"')");
    try testing.expectEqual(-1, sg_project_backup(source, false, copy));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "copy", .{}));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "copy", .data = "x" });
    try testing.expectEqual(-1, sg_project_backup(source, false, copy));
    try testing.expectEqual(1, (try tmp.dir.statFile(testing.io, "copy", .{})).size);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "copy", .data = "" });
    try testing.expectEqual(-1, sg_project_backup(source, true, copy));
    try testing.expectEqual(0, sg_project_backup(source, false, copy));
    try testing.expect(scalarEquals(live.db, "PRAGMA application_id", "0"));
    try testing.expect(scalarEquals(live.db, "SELECT count(*) FROM sqlite_schema WHERE name IN ('saved_filters','catalogue_metadata')", "0"));
    const restored = try testOpen(copy, false);
    defer sg_project_close(restored);
    try expectRecords(sg_project_query_photos(restored), restored, &.{ "\"two\"", "\"one\"" });
    try expectRecords(sg_project_query_filters(restored), restored, &.{});
    try expectRecords(sg_project_query_tracked_folders(restored), restored, &.{});
}

test "backup refuses missing, foreign, malformed and integrity-failing sources" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try testPath(&tmp, "source");
    defer testing.allocator.free(source);
    const copy = try testPath(&tmp, "copy");
    defer testing.allocator.free(copy);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "copy", .data = "" });
    try testing.expectEqual(-1, sg_project_backup(source, true, copy));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "source", .{}));
    const live = try testOpen(source, true);
    defer sg_project_close(live);
    try live.exec("PRAGMA application_id=42");
    try testing.expectEqual(-1, sg_project_backup(source, true, copy));
    try testing.expectEqual(-1, sg_project_backup(source, false, copy));
    try live.exec(project_schema ++ "; DROP TABLE photos; CREATE TABLE photos(path TEXT, record TEXT)");
    try testing.expectEqual(-1, sg_project_backup(source, true, copy));
    try live.exec("DROP TABLE photos;" ++ photos_schema ++ "; DROP TABLE saved_filters; CREATE TABLE saved_filters(bad TEXT)");
    try testing.expectEqual(-1, sg_project_backup(source, true, copy));
    try testing.expectEqual(0, (try tmp.dir.statFile(testing.io, "copy", .{})).size);
    try live.exec("DROP TABLE saved_filters; DROP TABLE catalogue_metadata; CREATE TABLE catalogue_metadata(key TEXT, record TEXT)");
    try testing.expectEqual(-1, sg_project_backup(source, true, copy));
    try live.exec("DROP TABLE catalogue_metadata; CREATE TABLE invalid(x CHECK(x>0)); PRAGMA ignore_check_constraints=ON; INSERT INTO invalid VALUES(-1)");
    try testing.expectEqual(-1, sg_project_backup(source, true, copy));
}

test "retry after a missing project folder recovers the journal and both ratings" {
    const Move = struct {
        from: [*:0]const u8,
        to: [*:0]const u8,
        fn duringCommit(context: ?*anyopaque) callconv(.c) c_int {
            const move: *@This() = @ptrCast(@alignCast(context orelse return 1));
            return c.rename(move.from, move.to);
        }
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try testPath(&tmp, "folder");
    defer testing.allocator.free(folder);
    const away = try testPath(&tmp, "away");
    defer testing.allocator.free(away);
    const path = try testPath(&tmp, "folder/project");
    defer testing.allocator.free(path);
    try testing.expectEqual(0, c.mkdir(folder, 0o700));
    const self = try testOpen(path, true);
    defer sg_project_close(self);
    try self.beginWrite();
    try self.exec("INSERT INTO photos(path,record) VALUES('/a','0'),('/b','0')");
    try self.commit();
    try testing.expectEqual(0, sg_project_begin_batch(self, null));
    try self.exec("UPDATE photos SET record='5' WHERE path='/a'");
    var move = Move{ .from = folder, .to = away };
    _ = c.sqlite3_commit_hook(self.db, Move.duringCommit, &move);
    const result = sg_project_saved(self, "first");
    _ = c.sqlite3_commit_hook(self.db, null, null);
    try testing.expectEqual(0, c.rename(away, folder));
    if (result != 0) {
        const retry = sg_project_begin_batch(self, "first");
        try testing.expect(retry >= 0);
        if (retry == 0) {
            try self.exec("UPDATE photos SET record='5' WHERE path='/a'");
            try testing.expectEqual(0, sg_project_saved(self, "first"));
        }
    }
    try testing.expectEqual(0, sg_project_begin_batch(self, null));
    try self.exec("UPDATE photos SET record='4' WHERE path='/b'");
    try testing.expectEqual(0, sg_project_saved(self, "next"));
    const reopened = try testOpen(path, false);
    defer sg_project_close(reopened);
    try expectRecords(sg_project_query_photos(reopened), reopened, &.{ "5", "4" });
}

test "retry after a missing project saves a rolled back batch once" {
    try interruptedSave(false, false);
}

test "retry after a missing project recognises a committed batch without replay" {
    try interruptedSave(true, false);
}

test "retry after a missing project refuses a later write even with the same save token" {
    try interruptedSave(true, true);
}

fn interruptedSave(committed: bool, changed: bool) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(&tmp, "project");
    defer testing.allocator.free(path);
    const away = try testPath(&tmp, "away");
    defer testing.allocator.free(away);
    const self = try testOpen(path, true);
    defer sg_project_close(self);

    // End the transaction before finish gets its answer. Its COMMIT fails
    // in both cases, and the file is away when it tries to read the token.
    try self.beginWrite();
    try self.exec("INSERT INTO photos(path,record) VALUES('/a','1'); INSERT INTO catalogue_metadata VALUES('save','one')");
    try self.exec(if (committed) "COMMIT" else "ROLLBACK");
    try testing.expectEqual(0, c.rename(path, away));
    try testing.expectError(error.Project, self.finish("one"));
    try testing.expectEqual(0, c.rename(away, path));

    if (changed) {
        const other = try testOpen(path, false);
        defer sg_project_close(other);
        try other.exec("UPDATE photos SET record='3'");
        try testing.expectEqual(-1, sg_project_begin_batch(self, "one"));
        try expectRecords(sg_project_query_photos(other), other, &.{"3"});
        return;
    }
    try testing.expectEqual(@as(i32, @intFromBool(committed)), sg_project_begin_batch(self, "one"));
    if (!committed) {
        try self.exec("INSERT INTO photos(path,record) VALUES('/a','1')");
        try testing.expectEqual(0, sg_project_saved(self, "one"));
    }
    try testing.expectEqual(0, sg_project_begin_batch(self, null));
    try self.exec("INSERT INTO photos(path,record) VALUES('/b','2')");
    try testing.expectEqual(0, sg_project_saved(self, "two"));
    const reopened = try testOpen(path, false);
    defer sg_project_close(reopened);
    try expectRecords(sg_project_query_photos(reopened), reopened, &.{ "1", "2" });
}

test "a commit from another connection blocks later writes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(&tmp, "shared");
    defer testing.allocator.free(path);
    const first = try testOpen(path, true);
    defer sg_project_close(first);
    const second = try testOpen(path, false);
    defer sg_project_close(second);
    // A connection's own commits never block it.
    for ([_][*:0]const u8{ "\"one\"", "\"two\"" }) |value| {
        try testing.expectEqual(0, sg_project_begin_photos(second));
        try testing.expectEqual(0, sg_project_put_photo(second, "/a", value));
        try testing.expectEqual(0, sg_project_commit(second));
    }
    try testing.expectEqual(-1, sg_project_begin_photos(first));
    try expectMessage("The project changed elsewhere. Reopen it before saving.", first);
    try testing.expectEqual(-1, sg_project_save_tracked_folders(first, "[]"));
    try testing.expectEqual(-1, sg_project_begin_relink(first));
    try testing.expectEqual(-1, sg_project_relink_folders(first, "[]"));
    try expectRecords(sg_project_query_tracked_folders(first), first, &.{});
    // The rejected write released its lock.
    try testing.expectEqual(0, sg_project_begin_filters(second));
    sg_project_rollback(second);
    try expectRecords(sg_project_query_photos(first), first, &.{"\"two\""});
}

test "opening a project never creates or modifies another file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const missing = try testPath(&tmp, "missing");
    defer testing.allocator.free(missing);
    var handle: ?*Project = null;
    try testing.expectEqual(-1, sg_project_open(missing, false, 2, &handle));
    try expectMessage(open_failure, handle);
    sg_project_close(handle);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "missing", .{}));

    const foreign = try testPath(&tmp, "foreign");
    defer testing.allocator.free(foreign);
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(foreign.ptr, &db));
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, photos_schema, null, null, null));
    try testing.expectEqual(-1, sg_project_open(foreign, false, 2, &handle));
    try expectMessage("Choose a writable flowstate project.", handle);
    sg_project_close(handle);
    try testing.expectEqual(c.SQLITE_ERROR, c.sqlite3_exec(db, "SELECT 1 FROM saved_filters", null, null, null));
}

test "an older build saves a photo without losing its rendering version or earlier edits" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(&tmp, "older");
    defer testing.allocator.free(path);
    // Both statements are what builds before the rendering column run.
    const older_schema = "PRAGMA application_id=1397183054; CREATE TABLE photos(path TEXT PRIMARY KEY, record TEXT NOT NULL);";
    const older_save = "INSERT INTO photos(path,record) VALUES('/b','{\"rating\":5}') ON CONFLICT(path) DO UPDATE SET record=excluded.record";
    const untouched = "{ \"z\":1.50, \"a\":1e1 }";
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path.ptr, &db));
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, older_schema ++ "INSERT INTO photos VALUES('/a','" ++ untouched ++ "')", null, null, null));

    const rendering = "\"rendering\":{\"version\":2,\"earlier\":{\"version\":1,\"edits\":{\"exposure\":0.5,\"crop\":\"1:1\"}}}";
    const newer = "{\"rating\":1," ++ rendering ++ "}";
    {
        const self = try testOpen(path, false);
        defer sg_project_close(self);
        try testing.expect(scalarEquals(self.db, "SELECT record FROM photos WHERE rendering IS NULL", untouched));
        try expectRecords(sg_project_query_photos(self), self, &.{untouched});
        try testing.expectEqual(0, sg_project_begin_photos(self));
        try testing.expectEqual(0, sg_project_put_photo(self, "/b", newer));
        try testing.expectEqual(0, sg_project_commit(self));
        try expectRecords(sg_project_query_photos(self), self, &.{ untouched, newer });
    }
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, older_save, null, null, null));
    const self = try testOpen(path, false);
    defer sg_project_close(self);
    try expectRecords(sg_project_query_photos(self), self, &.{ untouched, "{\"rating\":5," ++ rendering ++ "}" });
    // A newer build updates another photo while this one has the project open.
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, "INSERT INTO photos(path,record,rendering) VALUES('/c','{}','{\"version\":3}')", null, null, null));
    const rows = sg_project_query_photos(self).?;
    var record: [*c]const u8 = null;
    var length: usize = 0;
    try testing.expectEqual(-1, sg_project_next(self, rows, &record, &length));
    sg_project_rows_close(rows);
    try expectMessage(newer_failure, self);
}

test "saving a record without a version clears the saved copy" {
    const self = try testOpen(":memory:", true);
    defer sg_project_close(self);
    try testing.expectEqual(0, sg_project_begin_photos(self));
    try testing.expectEqual(0, sg_project_put_photo(self, "/b", "{\"rendering\":{\"version\":2}}"));
    try testing.expectEqual(0, sg_project_put_photo(self, "/b", "{}"));
    try testing.expectEqual(0, sg_project_commit(self));
    try expectRecords(sg_project_query_photos(self), self, &.{"{}"});
}

test "two instances can open an older catalogue at once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(&tmp, "shared");
    defer testing.allocator.free(path);
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    const older = "PRAGMA application_id=1397183054; CREATE TABLE photos(path TEXT PRIMARY KEY, record TEXT NOT NULL);" ++ settings_schema;
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path.ptr, &db));
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, older, null, null, null));

    // The app waits here too, since the commit can meet the second one reading.
    _ = c.sqlite3_busy_timeout(db, 5000);
    // The first instance is still adding the column when the second one looks for it.
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, "BEGIN IMMEDIATE; ALTER TABLE photos ADD COLUMN rendering TEXT", null, null, null));
    var second: ?*Project = null;
    var result: i32 = -1;
    const opening = try std.Thread.spawn(.{}, struct {
        fn open(file: [*:0]const u8, handle: *?*Project, out: *i32) void {
            out.* = sg_project_open(file, false, 2, handle);
            if (out.* == 0 and sg_project_pending(handle.*.?)) out.* = sg_project_commit(handle.*.?);
        }
    }.open, .{ path.ptr, &second, &result });
    _ = c.sqlite3_sleep(200);
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, "COMMIT", null, null, null));
    opening.join();
    defer sg_project_close(second);
    try testing.expectEqual(0, result);
    try testing.expectEqual(0, sg_project_begin_photos(second.?));
}

test "a read-only catalogue without the version column says so" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(&tmp, "locked");
    defer testing.allocator.free(path);
    var db: ?*c.sqlite3 = null;
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path.ptr, &db));
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, "CREATE TABLE photos(path TEXT PRIMARY KEY, record TEXT NOT NULL);" ++ settings_schema, null, null, null));
    _ = c.sqlite3_close(db);
    try testing.expectEqual(0, std.c.chmod(path.ptr, 0o400));
    var handle: ?*Project = null;
    try testing.expectEqual(-1, sg_project_open(path, true, 2, &handle));
    defer sg_project_close(handle);
    try expectMessage("This project is read-only. Make it writable to open it.", handle);
}

test "a changed original cannot set its own DNG baseline or update only part of a family" {
    const db = try testOpen(":memory:", true);
    defer sg_project_close(db);
    try db.exec(
        \\INSERT INTO photos(path,record) VALUES('original','{"digest":"old"}'),('copy','{"digest":"old"}');
    );
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    for ([_]bool{ false, true }) |baseline| {
        try testing.expectEqual(0, sg_project_begin_dng(db));
        if (baseline) {
            try testing.expectEqual(0, sg_project_update_dng(db, "original", "old", "old", hash));
            try testing.expectEqual(0, sg_project_update_dng(db, "original", "old", "new", hash));
        }
        try testing.expectEqual(-1, sg_project_update_dng(db, "copy", "old", "new", hash));
        try expectMessage("The original changed during verification.", db);
        sg_project_rollback(db);
        try testing.expect(scalarEquals(db.db, "SELECT count(*) FROM photos WHERE dng IS NULL AND record->>'digest'='old'", "2"));
    }
}

test "a RAW stays unread until its pixels or its last photo are gone, through Undo and new DNG metadata" {
    const db = try testOpen(":memory:", true);
    defer sg_project_close(db);
    try db.exec(
        \\INSERT INTO photos(path,record) VALUES('a','{"digest":"same"}'),('b','{"digest":"same"}'),('c','{"digest":"bad"}'),('d','{"digest":"other"}');
        \\INSERT INTO catalogue_metadata VALUES('unread/same',''),('unread/bad',''),('future','keep');
    );
    const unread = struct {
        fn expect(project: *Project, text: [:0]const u8) !void {
            try testing.expect(scalarEquals(project.db, "SELECT group_concat(key||'='||record,' ') FROM (SELECT * FROM catalogue_metadata ORDER BY key)", text));
        }
        fn remove(project: *Project, keys: [*:0]const u8) ![]u8 {
            try testing.expectEqual(0, sg_project_begin_removal(project));
            defer sg_project_rollback(project);
            var length: usize = 0;
            const saved = sg_project_remove(project, keys, 1, &length, false) orelse return error.Remove;
            try testing.expectEqual(0, sg_project_commit(project));
            return saved[0..length];
        }
        fn restore(project: *Project, saved: []const u8, target: [*:0]const u8) !void {
            const text = try testing.allocator.dupeSentinel(u8, saved, 0);
            defer testing.allocator.free(text);
            try testing.expectEqual(0, sg_project_begin_removal(project));
            defer sg_project_rollback(project);
            try testing.expectEqual(0, sg_project_restore(project, text, target, false));
            try testing.expectEqual(0, sg_project_commit(project));
        }
    };
    // One of two photos with the same contents, then the other one, before anybody has read them.
    const a = try unread.remove(db, "[\"a\"]");
    defer alloc.free(a);
    try unread.expect(db, "future=keep unread/bad= unread/same=");
    const b = try unread.remove(db, "[\"b\"]");
    defer alloc.free(b);
    try unread.expect(db, "future=keep unread/bad=");
    // A check that ends after the photo is gone leaves nothing behind.
    try testing.expectEqual(0, sg_project_pixels_read(db, "same", "Damaged."));
    try unread.expect(db, "future=keep unread/bad=");
    try unread.restore(db, b, "[[\"b\",\"b\",\"same\",null]]");
    try unread.expect(db, "future=keep unread/bad= unread/same=");
    try unread.restore(db, a, "[[\"a\",\"a\",\"same\",null]]");

    // New metadata in one of the two files. The other still has the old contents.
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try testing.expectEqual(0, sg_project_begin_dng(db));
    try testing.expectEqual(0, sg_project_update_dng(db, "a", "same", "same", hash));
    try testing.expectEqual(0, sg_project_update_dng(db, "a", "same", "new", hash));
    try testing.expectEqual(0, sg_project_move_unread(db, "[[\"same\",\"new\"]]"));
    try testing.expectEqual(0, sg_project_commit(db));
    try unread.expect(db, "future=keep unread/bad= unread/new= unread/same=");

    // A damaged one keeps the reason, also through Remove and Undo. The rest are done once they have been read.
    try testing.expectEqual(0, sg_project_pixels_read(db, "bad", "Damaged."));
    for ([_][*:0]const u8{ "new", "same", "other" }) |digest| try testing.expectEqual(0, sg_project_pixels_read(db, digest, null));
    try unread.expect(db, "future=keep unread/bad=Damaged.");
    const damaged = try unread.remove(db, "[\"c\"]");
    defer alloc.free(damaged);
    try unread.expect(db, "future=keep");
    try unread.restore(db, damaged, "[[\"c\",\"c\",\"bad\",null]]");
    try unread.expect(db, "future=keep unread/bad=Damaged.");
}
