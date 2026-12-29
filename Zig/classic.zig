// Read only a private copy. Never give SQLite the original catalogue path.
const std = @import("std");
const c = @import("sqlite");

const Stamp = struct {
    device: c.dev_t,
    inode: c.ino_t,
    bytes: c.off_t,
    modified: c.struct_timespec,
    changed: c.struct_timespec,
};

fn stamp(path: [:0]const u8) !?Stamp {
    var s: c.struct_stat = undefined;
    if (c.lstat(path.ptr, &s) != 0) {
        if (c.__error().* == c.ENOENT) return null;
        return error.CannotInspectFile;
    }
    if ((s.st_mode & c.S_IFMT) != c.S_IFREG) return error.ExpectedRegularFile;
    return .{ .device = s.st_dev, .inode = s.st_ino, .bytes = s.st_size, .modified = s.st_mtimespec, .changed = s.st_ctimespec };
}

const Paths = struct {
    db: [:0]const u8,
    wal: [:0]const u8,
    journal: [:0]const u8,

    fn init(a: std.mem.Allocator, db: [:0]const u8) !Paths {
        return .{ .db = db, .wal = try std.fmt.allocPrintSentinel(a, "{s}-wal", .{db}, 0), .journal = try std.fmt.allocPrintSentinel(a, "{s}-journal", .{db}, 0) };
    }

    fn inspect(self: Paths) ![2]?Stamp {
        if (try stamp(self.journal) != null) return error.RollbackJournalPresent;
        const db = try stamp(self.db) orelse return error.MissingCatalogue;
        const wal = try stamp(self.wal);
        if (wal) |w| if (w.bytes > 0 and w.bytes < 32) return error.IncompleteWal;
        return .{ db, wal };
    }
};

fn copy(source: [:0]const u8, target: [:0]const u8) !void {
    if (c.copyfile(source.ptr, target.ptr, null, c.COPYFILE_DATA | c.COPYFILE_EXCL | c.COPYFILE_NOFOLLOW_SRC) != 0)
        return error.CannotCopyCatalogue;
}

fn prepare(db: *c.sqlite3, sql: [:0]const u8) !*c.sqlite3_stmt {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.UnrecognisedStructure;
    return stmt.?;
}

fn next(stmt: *c.sqlite3_stmt) !bool {
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => true,
        c.SQLITE_DONE => false,
        else => error.UnreadableSnapshot,
    };
}

// The reference stores a big-endian byte count and a zlib stream.
// Report unrecognised packets separately. These are literal tag counts.
fn metadata(db: *c.sqlite3, report: *Report) !void {
    const stmt = try prepare(db, "SELECT xmp FROM Adobe_AdditionalMetadata WHERE xmp IS NOT NULL");
    defer _ = c.sqlite3_finalize(stmt);
    const bytes = try std.heap.c_allocator.alloc(u8, 1024 * 1024);
    defer std.heap.c_allocator.free(bytes);
    var titles: usize = 0;
    var credits: usize = 0;
    var unread: usize = 0;
    while (try next(stmt)) {
        const raw = c.sqlite3_column_blob(stmt, 0);
        const size: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
        if (raw == null or size <= 4) {
            unread += 1;
            continue;
        }
        const packet: [*]const u8 = @ptrCast(raw);
        var n: c_ulong = std.mem.readInt(u32, packet[0..4], .big);
        if (n > bytes.len or c.uncompress(bytes.ptr, &n, packet + 4, size - 4) != c.Z_OK or
            n != std.mem.readInt(u32, packet[0..4], .big))
        {
            unread += 1;
            continue;
        }
        titles += @intFromBool(std.mem.indexOf(u8, bytes[0..n], "dc:title") != null);
        credits += @intFromBool(std.mem.indexOf(u8, bytes[0..n], "photoshop:Credit") != null);
    }
    report.titles = titles;
    report.credits = credits;
    report.unread = unread;
}

// The checksum covers the first 24 header bytes, then the first eight
// bytes of each frame and its page. The stored sums are always big endian.
const WalChecksum = struct {
    order: std.builtin.Endian,
    first: u32 = 0,
    second: u32 = 0,

    fn add(self: *WalChecksum, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len >= 8) : (rest = rest[8..]) {
            self.first +%= std.mem.readInt(u32, rest[0..4], self.order) +% self.second;
            self.second +%= std.mem.readInt(u32, rest[4..8], self.order) +% self.first;
        }
    }

    fn matches(self: WalChecksum, bytes: *const [8]u8) bool {
        return self.first == std.mem.readInt(u32, bytes[0..4], .big) and
            self.second == std.mem.readInt(u32, bytes[4..8], .big);
    }
};

fn checkWal(path: [:0]const u8, bytes: c.off_t, plan: *Plan) !void {
    const stream = c.fopen(path.ptr, "rb") orelse return error.IncompleteWal;
    defer _ = c.fclose(stream);
    var header: [32]u8 = undefined;
    if (c.fread(&header, 1, header.len, stream) != header.len) return error.IncompleteWal;
    var sum = WalChecksum{ .order = switch (std.mem.readInt(u32, header[0..4], .big)) {
        0x377f0682 => .little,
        0x377f0683 => .big,
        else => return error.IncompleteWal,
    } };
    sum.add(header[0..24]);
    const page = std.mem.readInt(u32, header[8..12], .big);
    if (!sum.matches(header[24..32]) or std.mem.readInt(u32, header[4..8], .big) != 3007000 or
        page < 512 or page > 65536 or !std.math.isPowerOfTwo(page) or
        @mod(bytes - 32, page + 24) != 0) return error.IncompleteWal;

    // A reused log can have an old tail. SQLite stops at the first invalid
    // frame. Refuse if that would silently hide a commit in this generation.
    var valid = true;
    var buffer: [65536 + 24]u8 = undefined;
    const frame = buffer[0 .. page + 24];
    var offset: c.off_t = 32;
    while (offset < bytes) : (offset += page + 24) {
        if (plan.cancel(plan.context) != 0) return error.Cancelled;
        if (c.fread(frame.ptr, 1, frame.len, stream) != frame.len) return error.IncompleteWal;
        if (!std.mem.eql(u8, header[16..24], frame[8..16])) {
            valid = false;
            continue;
        }
        if (valid) {
            sum.add(frame[0..8]);
            sum.add(frame[24..]);
            valid = std.mem.readInt(u32, frame[0..4], .big) != 0 and sum.matches(frame[16..24]);
        }
        if (!valid and std.mem.readInt(u32, frame[4..8], .big) != 0) return error.IncompleteWal;
    }
}

fn run(file: [:0]const u8, temp: [:0]const u8, plan: *Plan) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try Paths.init(a, file);
    const before = try source.inspect();
    const dir = try std.fmt.allocPrintSentinel(a, "{s}/classic.XXXXXX", .{temp}, 0);
    if (c.mkdtemp(dir.ptr) == null) return error.CannotCreateSnapshot;
    defer _ = c.rmdir(dir.ptr);
    const target = try Paths.init(a, try std.fmt.allocPrintSentinel(a, "{s}/copy.lrcat", .{dir}, 0));
    const shm = try std.fmt.allocPrintSentinel(a, "{s}-shm", .{target.db}, 0);
    defer for ([_][:0]const u8{ shm, target.wal, target.db }) |p| {
        _ = c.unlink(p.ptr);
    };
    try copy(source.db, target.db);
    if (before[1] != null) try copy(source.wal, target.wal);
    if (!std.meta.eql(before, try source.inspect())) return error.CatalogueChanged;
    if (before[1]) |wal| {
        if (wal.bytes > 0) try checkWal(target.wal, wal.bytes, plan);
    }
    // SQLite NOFOLLOW also rejects the /var alias in the macOS temporary path.
    const private = c.realpath(target.db.ptr, null) orelse return error.CannotCreateSnapshot;
    defer c.free(private);
    try plan.read(std.mem.span(private));
}

fn seconds(raw: [*:0]const u8, format: [*:0]const u8) ?i64 {
    var date = std.mem.zeroes(c.struct_tm);
    if (c.strptime(raw, format, &date) == null) return null;
    return c.timegm(&date);
}

// Classic stores the final orientation. The decoder already applies EXIF.
// A change of handedness cannot be expressed by a quarter turn.
pub export fn sg_classic_turns(original: i32, shown: i32) i32 {
    var tag = original;
    for (0..4) |turns| {
        if (tag == shown) return @intCast(turns);
        tag = switch (tag) {
            1 => 6,
            6 => 3,
            3 => 8,
            8 => 1,
            2 => 7,
            7 => 4,
            4 => 5,
            5 => 2,
            else => return -1,
        };
    }
    return -1;
}

// Classic records wall time with fractions of a second. EXIF may round
// to seconds or use a different time zone. Neither identifies a new file.
pub export fn sg_classic_match(width: i64, height: i64, capture: [*:0]const u8, w: i64, h: i64, exif: [*:0]const u8, same_path: bool) bool {
    if (width > 1 and height > 1 and w > 0 and h > 0) {
        if (!(width == w and height == h) and !(width == h and height == w)) return false;
    } else if (!same_path) return false;
    const expected = seconds(capture, "%Y-%m-%dT%H:%M:%S") orelse return same_path;
    const actual = seconds(exif, "%Y:%m:%d %H:%M:%S") orelse return same_path;
    const difference = @abs(expected - actual);
    const offset = difference % (15 * 60);
    return difference <= 14 * 3600 + 1 and (offset <= 1 or offset >= 15 * 60 - 1);
}

const Report = extern struct {
    originals: usize = 0,
    added: usize = 0,
    offline: usize = 0,
    skipped: usize = 0,
    unsupported: usize = 0,
    ratings: usize = 0,
    flags: usize = 0,
    memberships: usize = 0,
    edits: usize = 0,
    updated: usize = 0,
    copies: usize = 0,
    added_copies: usize = 0,
    labels: usize = 0,
    sets: usize = 0,
    rules: usize = 0,
    snapshots: usize = 0,
    history: usize = 0,
    stacks: usize = 0,
    keywords: usize = 0,
    captions: usize = 0,
    titles: usize = 0,
    credits: usize = 0,
    unread: usize = 0,
    ambiguous: usize = 0,
    mismatched: usize = 0,
    duplicates: usize = 0,
    orphan_edits: usize = 0,
    broken_links: usize = 0,
};

const Item = extern struct {
    id: [*:0]const u8,
    path: [*:0]const u8,
    albums: [*:0]const u8,
    capture: [*:0]const u8,
    rating: i32,
    pick: i32,
    width: i32,
    height: i32,
    orientation: i32,
    settings: ?[*:0]const u8,
    length: usize,
    master: ?[*:0]const u8,
    name: ?[*:0]const u8,
};

const Visit = *const fn (?*anyopaque, *const Item) callconv(.c) c_int;
const Cancel = *const fn (?*anyopaque) callconv(.c) c_int;

fn text(stmt: *c.sqlite3_stmt, col: c_int) ![:0]const u8 {
    const p = c.sqlite3_column_text(stmt, col) orelse return error.InvalidCatalogue;
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt, col));
    const value = p[0..len :0];
    if (std.mem.indexOfScalar(u8, value, 0) != null or !std.unicode.utf8ValidateSlice(value)) return error.InvalidCatalogue;
    return value;
}

fn total(stmt: *c.sqlite3_stmt, col: c_int) usize {
    return @intCast(c.sqlite3_column_int64(stmt, col));
}

const summary =
    \\SELECT count(*)-count(masterImage),count(masterImage),count(nullif(colorLabels,'')),
    \\ (SELECT count(*) FROM AgLibraryCollection WHERE coalesce(systemOnly,0)=0 AND creationId='com.adobe.ag.library.group'),
    \\ (SELECT count(*) FROM AgLibraryCollection WHERE coalesce(systemOnly,0)=0 AND creationId='com.adobe.ag.library.smart_collection'),
    \\ (SELECT count(*) FROM Adobe_libraryImageDevelopSnapshot),
    \\ (SELECT count(*) FROM Adobe_libraryImageDevelopHistoryStep),
    \\ (SELECT count(*) FROM AgLibraryFolderStack)+(SELECT count(*) FROM AgLibraryCollectionStack)+(SELECT count(*) FROM AgLibraryDuplicateStack),
    \\ (SELECT count(*) FROM AgLibraryKeywordImage),
    \\ (SELECT count(*) FROM AgLibraryIPTC WHERE length(caption)>0),
    \\ (SELECT count(i.id_local)-count(DISTINCT i.id_local) FROM Adobe_imageDevelopSettings d LEFT JOIN Adobe_images i ON i.id_local=d.image),
    \\ count(DISTINCT id_global),
    \\ count(CASE WHEN rating NOT IN (0,1,2,3,4,5) OR pick NOT IN (-1,0,1) THEN 1 END)
    \\ ,(SELECT count(*) FROM Adobe_imageDevelopSettings d LEFT JOIN Adobe_images i ON d.image=i.id_local WHERE i.id_local IS NULL)
    \\ FROM Adobe_images i
;

// Keep collection identity until we know whether a flat name is unambiguous.
// Do not silently combine equally named collections in separate sets.
const rows =
    \\WITH ordinary AS (
    \\ SELECT id_local,name,count(*) OVER (PARTITION BY name COLLATE NOCASE) AS matches
    \\ FROM AgLibraryCollection WHERE creationId='com.adobe.ag.library.collection' AND coalesce(systemOnly,0)=0
    \\), albums AS (
    \\ SELECT CAST(m.image AS INTEGER) AS image,json_group_array(o.name) FILTER (WHERE o.matches=1 AND length(trim(o.name))>0) AS names,
    \\ count(*) AS memberships
    \\ FROM AgLibraryCollectionImage m JOIN ordinary o ON m.collection=o.id_local GROUP BY m.image
    \\)
    \\SELECT i.id_global,r.absolutePath,g.pathFromRoot,f.baseName,f.extension,coalesce(a.names,'[]'),
    \\ coalesce(i.captureTime,''),i.rating,i.pick,i.fileWidth,i.fileHeight,a.memberships,
    \\ CASE i.orientation WHEN 'AB' THEN 1 WHEN 'BC' THEN 6 WHEN 'CD' THEN 3 WHEN 'DA' THEN 8
    \\   WHEN 'BA' THEN 2 WHEN 'DC' THEN 4 WHEN 'CB' THEN 5 WHEN 'AD' THEN 7 ELSE 0 END,
    \\ CASE WHEN d.image IS NOT NULL AND (coalesce(d.hasDevelopAdjustmentsEx,d.hasDevelopAdjustments,1) NOT IN (-1,0)
    \\   OR d.hasMasks OR d.hasBigData OR d.hasRetouch IS NOT NULL) THEN coalesce(d.text,'') END,
    \\ i.masterImage,m.id_global,i.copyName
    \\ FROM Adobe_images i LEFT JOIN AgLibraryFile f ON i.rootFile=f.id_local
    \\ LEFT JOIN AgLibraryFolder g ON f.folder=g.id_local LEFT JOIN AgLibraryRootFolder r ON g.rootFolder=r.id_local
    \\ LEFT JOIN Adobe_imageDevelopSettings d ON d.image=i.id_local
    \\ LEFT JOIN albums a ON a.image=i.id_local
    \\ LEFT JOIN Adobe_images m ON i.masterImage=m.id_local AND m.masterImage IS NULL AND m.rootFile=i.rootFile
    \\ ORDER BY coalesce(i.masterImage,i.id_local) DESC, i.masterImage IS NOT NULL, i.id_local DESC
;

fn safePath(root: []const u8, folder: []const u8, base: []const u8, ext: []const u8) bool {
    if (root.len == 0 or root[0] != '/' or root[root.len - 1] != '/' or
        (folder.len != 0 and (folder[0] == '/' or folder[folder.len - 1] != '/')) or base.len == 0 or ext.len == 0 or
        std.mem.indexOfScalar(u8, base, '/') != null or std.mem.indexOfScalar(u8, ext, '/') != null) return false;
    for ([_][]const u8{ root, folder }) |part| {
        if (std.mem.indexOf(u8, part, "//") != null) return false;
        var components = std.mem.tokenizeScalar(u8, part, '/');
        while (components.next()) |name| {
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
        }
    }
    return true;
}

const Plan = struct {
    context: ?*anyopaque,
    visit: Visit,
    cancel: Cancel,
    report: *Report,

    fn read(self: *Plan, path: [:0]const u8) !void {
        var conn: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(conn);
        if (c.sqlite3_open_v2(path.ptr, &conn, c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_NOFOLLOW, null) != c.SQLITE_OK)
            return error.UnreadableSnapshot;
        const db = conn.?;
        c.sqlite3_progress_handler(db, 4096, self.cancel, self.context);
        _ = c.sqlite3_limit(db, c.SQLITE_LIMIT_LENGTH, 32 * 1024 * 1024);
        if (c.sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; PRAGMA mmap_size=0; PRAGMA cache_size=-4096", null, null, null) != c.SQLITE_OK)
            return error.UnreadableSnapshot;
        const tables = try prepare(db,
            \\SELECT count(*) FROM pragma_table_list WHERE schema='main' AND type='table' AND name IN (
            \\ 'Adobe_variablesTable','Adobe_images','AgLibraryFile','AgLibraryRootFolder','AgLibraryFolder',
            \\ 'AgLibraryCollection','AgLibraryCollectionImage','AgLibraryFolderStack','AgLibraryCollectionStack',
            \\ 'AgLibraryDuplicateStack','Adobe_libraryImageDevelopSnapshot','Adobe_libraryImageDevelopHistoryStep',
            \\ 'AgLibraryKeywordImage','AgLibraryIPTC','Adobe_AdditionalMetadata','Adobe_imageDevelopSettings')
        );
        defer _ = c.sqlite3_finalize(tables);
        if (!try next(tables) or total(tables, 0) != 16) return error.UnrecognisedStructure;
        const version = try prepare(db, "SELECT value FROM Adobe_variablesTable WHERE name='Adobe_DBVersion'");
        defer _ = c.sqlite3_finalize(version);
        if (!try next(version) or !std.mem.eql(u8, try text(version, 0), "1504001") or try next(version)) return error.UnknownCatalogueVersion;
        const check = try prepare(db, "PRAGMA quick_check(1)");
        defer _ = c.sqlite3_finalize(check);
        if (!try next(check) or !std.mem.eql(u8, try text(check, 0), "ok")) return error.InvalidCatalogue;
        const counts = try prepare(db, summary);
        defer _ = c.sqlite3_finalize(counts);
        if (!try next(counts)) return error.InvalidCatalogue;
        const report = self.report;
        report.originals = total(counts, 0);
        const copies = total(counts, 1);
        report.labels = total(counts, 2);
        report.sets = total(counts, 3);
        report.rules = total(counts, 4);
        report.snapshots = total(counts, 5);
        report.history = total(counts, 6);
        report.stacks = total(counts, 7);
        report.keywords = total(counts, 8);
        report.captions = total(counts, 9);
        if (total(counts, 10) != 0) return error.InvalidCatalogue;
        if (total(counts, 11) != report.originals + copies or total(counts, 12) != 0) return error.InvalidCatalogue;
        report.orphan_edits = total(counts, 13);
        try metadata(db, report);

        const items = try prepare(db, rows);
        defer _ = c.sqlite3_finalize(items);
        while (try next(items)) {
            if (self.cancel(self.context) != 0) return error.Cancelled;
            // Require both the original's identity and the shared file. A
            // dangling link, chain of copies or guessed name stays behind.
            const is_copy = c.sqlite3_column_type(items, 14) != c.SQLITE_NULL;
            var master: ?[*:0]const u8 = null;
            var name: ?[*:0]const u8 = null;
            if (is_copy) {
                if (c.sqlite3_column_type(items, 15) != c.SQLITE_TEXT) {
                    report.broken_links += 1;
                    continue;
                }
                report.copies += 1;
                master = (try text(items, 15)).ptr;
                switch (c.sqlite3_column_type(items, 16)) {
                    c.SQLITE_NULL => {},
                    c.SQLITE_TEXT => {
                        const label = text(items, 16) catch continue;
                        if (label.len > 0) name = label.ptr;
                    },
                    else => continue,
                }
            }
            const id = try text(items, 0);
            if (id.len == 0 or id.len > 128) return error.InvalidCatalogue;
            const root = try text(items, 1);
            const folder = try text(items, 2);
            const base = try text(items, 3);
            const ext = try text(items, 4);
            var buf: [4096]u8 = undefined;
            if (!safePath(root, folder, base, ext)) {
                if (!is_copy) report.unsupported += 1;
                continue;
            }
            const absolute = std.fmt.bufPrintSentinel(&buf, "{s}{s}{s}.{s}", .{ root, folder, base, ext }, 0) catch return error.InvalidCatalogue;
            const settings = if (c.sqlite3_column_type(items, 13) == c.SQLITE_NULL) null else try text(items, 13);
            const item = Item{
                .id = id.ptr,
                .master = master,
                .name = name,
                .path = absolute.ptr,
                .albums = (try text(items, 5)).ptr,
                .capture = (try text(items, 6)).ptr,
                .rating = c.sqlite3_column_int(items, 7),
                .pick = c.sqlite3_column_int(items, 8),
                .width = c.sqlite3_column_int(items, 9),
                .height = c.sqlite3_column_int(items, 10),
                .orientation = c.sqlite3_column_int(items, 12),
                .settings = if (settings) |s| s.ptr else null,
                .length = if (settings) |s| s.len else 0,
            };
            const accepted = self.visit(self.context, &item);
            if (is_copy) {
                if (accepted == -3) continue;
                report.copies -= 1;
                if (accepted >= 0) report.added_copies += 1;
            }
            if (settings != null and (accepted >= 0 or accepted == -4)) report.edits += 1;
            switch (accepted) {
                -6 => {
                    report.duplicates += 1;
                    continue;
                },
                -5 => {
                    report.mismatched += 1;
                    continue;
                },
                -4 => {
                    report.updated += 1;
                    continue;
                },
                -1 => return error.InvalidCatalogue,
                -2 => {
                    report.skipped += 1;
                    continue;
                },
                -3 => {
                    report.unsupported += 1;
                    continue;
                },
                else => {},
            }
            if (accepted < 0) return error.InvalidCatalogue;
            const links: usize = @intCast(accepted >> 1);
            if (links > total(items, 11)) return error.InvalidCatalogue;
            report.memberships += links;
            report.ambiguous += total(items, 11) - links;
            report.offline += @intCast(accepted & 1);
            report.added += 1;
            if (item.rating != 0) report.ratings += 1;
            if (item.pick != 0) report.flags += 1;
        }
        if (report.originals + copies != report.added + report.updated + report.skipped + report.unsupported + report.mismatched + report.duplicates + report.copies + report.broken_links) return error.InvalidCatalogue;
    }
};

pub export fn sg_classic_plan(file: [*:0]const u8, directory: [*:0]const u8, context: ?*anyopaque, visit: Visit, cancel: Cancel, report: *Report) ?[*:0]const u8 {
    report.* = .{};
    var plan = Plan{ .context = context, .visit = visit, .cancel = cancel, .report = report };
    run(std.mem.span(file), std.mem.span(directory), &plan) catch |err| {
        return switch (err) {
            error.IncompleteWal => "Open this catalogue in Lightroom, close it and try again.",
            error.UnknownCatalogueVersion, error.UnrecognisedStructure => "flowstate couldn’t recognise this catalogue. We’ve tested Lightroom Classic 16.1. Nothing was imported.",
            error.CatalogueChanged, error.RollbackJournalPresent => "The catalogue changed while we read it. Close Lightroom Classic and try again.",
            error.CannotCopyCatalogue, error.CannotCreateSnapshot => "Couldn’t copy the Lightroom catalogue. Check access and free space.",
            else => "Couldn’t read the Lightroom catalogue. Choose a complete catalogue or backup. Nothing was imported.",
        };
    };
    return null;
}
