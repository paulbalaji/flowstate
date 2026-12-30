#ifndef FLOWSTATE_CATALOGUE_H
#define FLOWSTATE_CATALOGUE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// One SQLite connection. Use from one thread at a time.
typedef struct sg_catalogue sg_catalogue;
// One running query. Close it before closing its catalogue.
typedef struct sg_catalogue_rows sg_catalogue_rows;

// Lightroom Classic. The visitor consumes borrowed strings synchronously.
// It returns twice the number of accepted memberships plus one when offline,
// or -1 for invalid data, -2 for an existing photo, -3 for unsupported media
// or an unmatched copy, -4 for edits only, -5 for conflicting metadata,
// -6 for another reference to the same file.
typedef struct {
    size_t originals, added, offline, skipped, unsupported, ratings, flags, memberships;
    size_t edits, updated, copies, added_copies, labels, sets, rules, snapshots, history, stacks, keywords;
    size_t captions, titles, credits, unread, ambiguous, mismatched, duplicates, orphan_edits, broken_links;
} sg_classic_report;
typedef struct {
    const char *id, *path, *albums, *capture;
    int32_t rating, pick, width, height, orientation;
    const char *settings;
    size_t length;
    const char *master, *name;
} sg_classic_item;
int32_t sg_classic_turns(int32_t original, int32_t shown);
bool sg_classic_match(int64_t width, int64_t height, const char *capture,
                      int64_t w, int64_t h, const char *exif, bool same_path);
const char *sg_classic_plan(const char *path, const char *temporary, void *context,
                            int (*visit)(void *, const sg_classic_item *), int (*cancel)(void *),
                            sg_classic_report *report);
sg_catalogue_rows *sg_catalogue_classic_ids(sg_catalogue *catalogue);
int32_t sg_catalogue_begin_classic(sg_catalogue *catalogue, int64_t count);
int32_t sg_catalogue_put_classic(sg_catalogue *catalogue, const char *key, const char *record, const char *source, bool edited);
int32_t sg_catalogue_classic_edits(sg_catalogue *catalogue, const char *key, const char *source,
                                   const char *edits, const char *note, bool undo);

// Status results are 0 on success and -1 on failure unless stated otherwise.
// Strings passed in are NUL-terminated UTF-8 and are not retained.

// Always sets *out. On failure *out is either NULL (out of memory) or a handle
// good only for error reporting and sg_catalogue_close; the caller must
// close it. create = false never creates a file and requires a writable project.
// Fails without writing if any photo has a rendering version above newest.
int32_t sg_catalogue_open(const char *path, bool create, int64_t newest,
                          sg_catalogue **out);
// Opens a catalogue only to read its photos, with the same rules for *out. Fails if it
// needs recovery, a newer schema or a write-ahead log, so nothing on its drive changes.
// Returns -2 for a newer project, -1 for other failures.
int32_t sg_catalogue_read(const char *path, int64_t newest, sg_catalogue **out);
bool sg_catalogue_consolidate(const char *path);
bool sg_catalogue_untouched(const char *path);
// While held, every write to this open catalogue fails, whoever asks. Reading goes on.
int32_t sg_catalogue_hold(sg_catalogue *catalogue, bool held);
// Rolls back any active write and releases the connection. NULL is allowed.
void sg_catalogue_close(sg_catalogue *catalogue);

// Compare a previously published upgrade backup with the committed source.
bool sg_catalogue_matches_backup(const char *source, const char *backup);

// SQLite checks that the open database still owns its pathname.
bool sg_catalogue_at_path(sg_catalogue *catalogue);

// Snapshot committed data from an open or closed source into a self-contained
// project. The caller reserves a fresh empty temporary file, owns its cleanup
// on failure and publishes it only on success. Neither path is created here.
// Returns -2 if the source moved during the copy.
int32_t sg_catalogue_backup(const char *source, bool project, const char *temporary);

// Describes the most recent failure. Valid until the next failure or close;
// rollback leaves it intact. Never NULL, including for a NULL catalogue.
const char *sg_catalogue_error(const sg_catalogue *catalogue);
// System cause captured before rollback, or zero if unavailable.
int sg_catalogue_errno(const sg_catalogue *catalogue);

// Return NULL on failure. The caller closes the rows exactly once.
sg_catalogue_rows *sg_catalogue_query_originals(sg_catalogue *catalogue);
sg_catalogue_rows *sg_catalogue_query_photos(sg_catalogue *catalogue);
sg_catalogue_rows *sg_catalogue_query_filters(sg_catalogue *catalogue);
sg_catalogue_rows *sg_catalogue_query_tracked_folders(sg_catalogue *catalogue);
// 1 = row, 0 = done, -1 = failure. The record is borrowed until the next call
// on these rows, and its length excludes the terminator.
int32_t sg_catalogue_next(sg_catalogue *catalogue, sg_catalogue_rows *rows,
                          const char **record, size_t *length);
// Validate records and settings before committing pending schema work.
int32_t sg_catalogue_resume_schema(sg_catalogue *catalogue);
bool sg_catalogue_pending(const sg_catalogue *catalogue);
// Each entry is an int64_t rowid followed by a NUL-terminated key and NUL-terminated JSON. Free every returned page.
uint8_t *sg_catalogue_page(sg_catalogue *catalogue, sg_catalogue_rows *rows, size_t *length, bool *done);
void sg_bytes_free(uint8_t *bytes, size_t length);
// Begin once before removing or restoring batches, commit once after the last.
int32_t sg_catalogue_begin_removal(sg_catalogue *catalogue);
uint8_t *sg_catalogue_remove(sg_catalogue *catalogue, const char *keys, size_t count, size_t *length, bool classic);
int32_t sg_catalogue_restore(sg_catalogue *catalogue, const char *saved, const char *targets, bool classic);
int64_t sg_catalogue_reserve(sg_catalogue *catalogue, int64_t count);
// An empty record drops only a provisional row. For admission pass its
// provisional UUID, or "" for insert only. NULL is an ordinary edit.
struct sg_masks;
struct sg_brush_book;
int64_t sg_brush_version(void);
int32_t sg_catalogue_brushes(sg_catalogue *, const struct sg_masks *, struct sg_brush_book **out);
int32_t sg_catalogue_save(sg_catalogue *catalogue, const uint8_t *data, size_t length,
                          const uint8_t *defaults, size_t size, const char *pending, const int64_t *reserved,
                          const struct sg_brush_book *const *books, size_t count, const char *edited, const char *notice);
sg_catalogue_rows *sg_catalogue_update_notice(sg_catalogue *catalogue);
int32_t sg_catalogue_dismiss_update(sg_catalogue *catalogue);
void sg_catalogue_rows_close(sg_catalogue_rows *rows);

sg_catalogue_rows *sg_catalogue_import_destinations(sg_catalogue *catalogue);
sg_catalogue_rows *sg_catalogue_removed(sg_catalogue *catalogue);
int32_t sg_catalogue_set_removed(sg_catalogue *catalogue, const char *digests, bool removed);
int32_t sg_catalogue_save_destination(sg_catalogue *catalogue, const char *credit, const char *record);

// Atomically replace only the tracked folders JSON array.
int32_t sg_catalogue_save_tracked_folders(sg_catalogue *catalogue, const char *record);

int32_t sg_catalogue_orientation(sg_catalogue *catalogue, const char *keys, const char *digest, const char *value);

// Begin takes the write lock and rejects changes made by other connections.
// A failed begin or commit has already rolled back. After a failed put, or to
// abandon a write, call rollback; it does nothing when no write is active.
int32_t sg_catalogue_begin_dng(sg_catalogue *catalogue);
int32_t sg_catalogue_update_dng(sg_catalogue *catalogue, const char *key, const char *old_hash,
                               const char *new_hash, const char *picture_hash);
int32_t sg_catalogue_record_export(sg_catalogue *catalogue, const char *key, const char *photo, const char *edits,
                                  const char *settings, int64_t rendering, const uint8_t digest[32], const struct sg_brush_book *book);
void sg_picture(const uint8_t grey[32400], uint8_t result[724]);
bool sg_picture_matches(const uint8_t query[724], const uint8_t photo[400]);
sg_catalogue_rows *sg_catalogue_exports(sg_catalogue *catalogue, const char *hex, const uint8_t query[724]);
// Pass NULL for a new batch or its original token to retry. Return 1 if already
// committed, 0 to write the batch, -1 on failure. Only saved commits to disk.
// Cancel on any failure, including one between operations.
int32_t sg_catalogue_begin_batch(sg_catalogue *catalogue, const char *retry);
int32_t sg_catalogue_saved(sg_catalogue *catalogue, const char *token);
void sg_catalogue_cancel_batch(sg_catalogue *catalogue);
int64_t sg_catalogue_revision(sg_catalogue *catalogue);
int64_t sg_catalogue_changes(sg_catalogue *catalogue);
int32_t sg_catalogue_begin_relink(sg_catalogue *catalogue);
int32_t sg_catalogue_relink_photo(sg_catalogue *catalogue, const char *old_path,
                                  const char *new_path, const char *url, const char *completed);
// Optional final write after zero or more relink_photo calls. The caller
// still commits or rolls back the complete relink, including this record.
int32_t sg_catalogue_relink_folders(sg_catalogue *catalogue, const char *record);
int32_t sg_catalogue_begin_marks(sg_catalogue *catalogue);
int32_t sg_catalogue_put_mark(sg_catalogue *catalogue, const char *path, int64_t rating, const char *flag);
int32_t sg_catalogue_begin_filters(sg_catalogue *catalogue);
int32_t sg_catalogue_put_filters(sg_catalogue *catalogue, const char *record);
int32_t sg_catalogue_commit(sg_catalogue *catalogue);
void sg_catalogue_rollback(sg_catalogue *catalogue);

#ifdef __cplusplus
}
#endif
#endif
