// Private, aggregate-only probe. No path stored in the catalogue is followed.
// Build with Scripts/classic-inventory.sh and run .build/classic-inventory/inventory file.lrcat.
const std = @import("std");
const c = @import("native");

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

// Counts are of records or explicit markers, never a claim that a setting
// translates. Cached mask flags can be clear even with mask data in the text.
const counts =
    \\SELECT count(*) versions, count(*)-count(masterImage) originals, count(masterImage) virtual_copies,
    \\ count(*)-count(nullif(id_global,'')) missing_image_ids,
    \\ (SELECT count(*) FROM AgLibraryKeyword) keyword_records,
    \\ count(CASE WHEN rating>0 THEN 1 END) rated, count(CASE WHEN pick=1 THEN 1 END) picks,
    \\ count(CASE WHEN pick=-1 THEN 1 END) rejects, count(nullif(colorLabels,'')) colour_labels,
    \\ (SELECT count(*) FROM AgLibraryRootFolder) roots, (SELECT count(*) FROM AgLibraryFolder) folders,
    \\ (SELECT count(*) FROM AgLibraryFile) files,
    \\ (SELECT count(*) FROM (SELECT lc_idx_filename FROM AgLibraryFile GROUP BY lc_idx_filename HAVING count(*)>1)) repeated_names,
    \\ (SELECT count(*) FROM AgLibraryFile WHERE errorMessage IS NOT NULL) file_errors,
    \\ (SELECT count(*) FROM AgLibraryCollectionImage) memberships,
    \\ (SELECT count(*) FROM AgLibraryKeywordImage) keyword_links,
    \\ (SELECT count(*) FROM AgLibraryIPTC WHERE length(caption)>0) captions,
    \\ (SELECT count(*) FROM AgLibraryIPTC WHERE length(copyright)>0) copyrights,
    \\ (SELECT count(*) FROM AgHarvestedIptcMetadata WHERE creatorRef IS NOT NULL) creators,
    \\ (SELECT count(*) FROM Adobe_libraryImageDevelopSnapshot) snapshots,
    \\ (SELECT count(*) FROM Adobe_libraryImageDevelopHistoryStep) history_steps,
    \\ (SELECT count(*) FROM AgLibraryFolderStack) folder_stacks,
    \\ (SELECT count(*) FROM AgLibraryCollectionStack) collection_stacks,
    \\ (SELECT count(*) FROM AgLibraryDuplicateStack) duplicate_stacks,
    \\ (SELECT count(*) FROM Adobe_imageDevelopBeforeSettings WHERE beforePresetID IS NOT NULL) prior_preset_refs
    \\ FROM Adobe_images
;
const collections =
    \\SELECT count(CASE WHEN creationId='com.adobe.ag.library.collection' THEN 1 END) collections,
    \\ count(CASE WHEN creationId='com.adobe.ag.library.group' THEN 1 END) sets,
    \\ count(CASE WHEN creationId='com.adobe.ag.library.smart_collection' THEN 1 END) smart_collections,
    \\ count(*) user_collections_total FROM AgLibraryCollection WHERE coalesce(systemOnly,0)=0
;
const settings =
    \\SELECT count(*) develop_records, count(CASE WHEN hasDevelopAdjustmentsEx=1 THEN 1 END) adjusted,
    \\ count(CASE WHEN croppedWidth<>fileWidth OR croppedHeight<>fileHeight OR instr(text,'CropAngle =')>0 THEN 1 END) crop_markers,
    \\ count(CASE WHEN hasMasks OR hasAIMasks OR instr(text,'MaskGroupBasedCorrections =')>0 THEN 1 END) mask_markers,
    \\ count(CASE WHEN hasRetouch IS NOT NULL AND hasRetouch<>'00000' THEN 1 END) retouch_markers,
    \\ count(CASE WHEN instr(text,'ConvertToGrayscale = true')>0 THEN 1 END) monochrome_markers,
    \\ count(CASE WHEN instr(text,'CameraProfile =')>0 OR instr(text,'Look =')>0 THEN 1 END) profile_markers,
    \\ count(CASE WHEN hasBigData THEN 1 END) large_data_markers FROM Adobe_imageDevelopSettings
;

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
fn metadata(db: *c.sqlite3, result: *std.Io.Writer) !void {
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
    try result.print("title_markers\t{d}\ncredit_markers\t{d}\nunread_metadata\t{d}\n", .{ titles, credits, unread });
}

fn inventory(path: [:0]const u8) !void {
    var conn: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(conn);
    if (c.sqlite3_open_v2(path.ptr, &conn, c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_NOFOLLOW, null) != c.SQLITE_OK)
        return error.UnreadableSnapshot;
    const db = conn.?;
    if (c.sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; PRAGMA mmap_size=0; PRAGMA cache_size=-4096", null, null, null) != c.SQLITE_OK)
        return error.UnreadableSnapshot;
    const version = try prepare(db, "SELECT value FROM Adobe_variablesTable WHERE name='Adobe_DBVersion'");
    defer _ = c.sqlite3_finalize(version);
    if (!try next(version) or c.sqlite3_column_bytes(version, 0) != 7 or
        !std.mem.eql(u8, c.sqlite3_column_text(version, 0)[0..7], "1504001") or try next(version))
        return error.UnknownCatalogueVersion;

    var buffer: [4096]u8 = undefined;
    var result = std.Io.Writer.fixed(&buffer);
    for ([_][:0]const u8{ counts, collections, settings }) |sql| {
        const stmt = try prepare(db, sql);
        defer _ = c.sqlite3_finalize(stmt);
        if (!try next(stmt)) return error.UnreadableSnapshot;
        for (0..@intCast(c.sqlite3_column_count(stmt))) |n| {
            const i: c_int = @intCast(n);
            try result.print("{s}\t{d}\n", .{ std.mem.span(c.sqlite3_column_name(stmt, i)), c.sqlite3_column_int64(stmt, i) });
        }
    }
    try metadata(db, &result);
    const processes = try prepare(db, "SELECT processVersion,count(*) FROM Adobe_imageDevelopSettings GROUP BY processVersion");
    defer _ = c.sqlite3_finalize(processes);
    while (try next(processes)) {
        const p = c.sqlite3_column_text(processes, 0);
        const value = if (p == null) "" else p[0..@intCast(c.sqlite3_column_bytes(processes, 0))];
        const numeric = value.len > 0 and value.len <= 12 and std.mem.indexOfNone(u8, value, "0123456789.") == null;
        try result.print("process_{s}\t{d}\n", .{ if (numeric) value else "unknown", c.sqlite3_column_int64(processes, 1) });
    }
    try result.writeByte(0);
    if (c.fputs(&buffer, c.stdout()) < 0) return error.OutputFailed;
}

fn run(file: [:0]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try Paths.init(a, file);
    const before = try source.inspect();
    const temp = c.getenv("TMPDIR") orelse return error.NoTemporaryDirectory;
    const dir = try std.fmt.allocPrintSentinel(a, "{s}/classic.XXXXXX", .{std.mem.span(temp)}, 0);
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
    try inventory(target.db);
}

export fn main(argc: c_int, argv: [*]const [*:0]const u8) c_int {
    if (argc != 2) return 2;
    run(std.mem.span(argv[1])) catch |err| {
        std.debug.print("Inventory refused ({s}). Nothing imported.\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}
