#ifndef FLOWSTATE_MODEL_H
#define FLOWSTATE_MODEL_H
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

typedef struct sg_model sg_model;
// Offsets into the shared byte buffer for a batch. No input pointer escapes.
typedef struct { size_t start, length; } sg_span;
typedef struct {
    sg_span key, digest, folder, credit, albums, search;
    sg_span camera, body, lens, capture;
    double focal, aperture, iso, shutter;
    int64_t rating;
    uint8_t flag;
    size_t master_length;
    bool updated, raw_review;
    uint8_t stack[16];
    uint32_t shot;
    bool raw;
} sg_record;
typedef struct {
    sg_span source, stem, date, fraction;
    size_t slot;
    uint8_t kind;
    uint8_t stack[16];
    uint32_t rank, last;
    bool fresh;
    int64_t time;
    size_t group, shot;
} sg_burst_frame;
void sg_bursts(const uint8_t *bytes, sg_burst_frame *rows, size_t count, bool manual);
typedef struct {
    size_t top, shots, number, files;
    bool expanded, partial;
} sg_stack;
typedef struct { size_t slot; uint32_t shot; bool reject; } sg_stack_change;
typedef struct { size_t rejected, files, protected_shots; } sg_stack_decision;
sg_stack_decision sg_model_promote(const sg_model *model, size_t slot, sg_stack_change *changes);
size_t sg_model_matched(const sg_model *model);
void sg_model_hide(sg_model *model);
void sg_model_append_new(sg_model *model, bool append);
sg_stack sg_model_stack(const sg_model *model, size_t slot);
void sg_model_expand(sg_model *model, size_t slot, bool expanded);
size_t sg_model_members(const sg_model *model, size_t slot, size_t *slots, bool representatives);
typedef struct { sg_span text; double number; uint8_t kind; } sg_value;
typedef struct { sg_value low, high; uint8_t field; } sg_constraint;
typedef struct {
    sg_span term, credit, words;
    int64_t stars;
    uint8_t scope, ordering;
    bool exact, recursive;
} sg_query;
enum { SG_ALL, SG_PICKS, SG_REJECTS, SG_DUPLICATES, SG_UNAVAILABLE, SG_FOLDER, SG_ALBUM, SG_UPDATED, SG_RAW_REVIEW };
enum { SG_ADDED, SG_TIME, SG_RATING };
uint16_t sg_camera_tuned_in(const char *camera, const char *format);
sg_model *sg_model_create(void);
void sg_model_destroy(sg_model *model);
// Existing slots keep their identity even when a file moves. Append in order.
void sg_model_update(sg_model *model, const uint8_t *bytes, const sg_record *records, const size_t *slots, size_t count, const uint64_t *restoring);
// Update only the two indexed marks and return the stable session ID for Undo.
uint64_t sg_model_mark(sg_model *model, size_t slot, int64_t rating, uint8_t flag);
void sg_model_remove(sg_model *model, const size_t *slots, size_t count);
void sg_model_begin_search(sg_model *model);
size_t sg_model_slot(sg_model *model, uint64_t id);
void sg_model_offline(sg_model *model, const size_t *slots, size_t count);
// Output capacity is the catalogue size. A facet query also writes frequencies.
size_t sg_model_query(sg_model *model, sg_query query, const uint8_t *bytes,
                     const sg_constraint *ranges, size_t count, size_t *slots, int32_t facet, size_t *frequencies,
                     const uint8_t *search, const size_t *offsets, size_t indexed);
size_t sg_model_find(const sg_model *model, const char *key, bool visible);
bool sg_model_identities(const sg_model *model, const uint8_t *bytes, const sg_span *keys, size_t count, uint64_t *ids);
size_t sg_model_positions(const sg_model *model, const uint8_t *bytes, const sg_span *keys, size_t count, bool visible, size_t *out);
bool sg_model_duplicate(const sg_model *model, const char *digest);
// Group replacement, Auto Sync or modified controls on one encoded batch.
uint8_t *sg_edits(const uint8_t *data, size_t count, size_t *size);
uint8_t *sg_edit_preset(const uint8_t *request, size_t len, const uint8_t *file, size_t count, size_t *size);
uint64_t sg_model_identity(const sg_model *model, size_t slot);
// Retire sorted catalogue slots. Returns true when the action is empty.
bool sg_inverse_discard(const sg_model *model, uint64_t *ids, size_t length, const size_t *slots, size_t count);
void sg_history_push(sg_model *model, size_t slot, const uint8_t *data, size_t length);
uint8_t *sg_history(const sg_model *model, size_t slot, size_t *length);
#endif
