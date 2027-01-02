#ifndef FLOWSTATE_JOBS_H
#define FLOWSTATE_JOBS_H
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include "model.h"

typedef struct {
    size_t total, workers, pending, completed, written, skipped, failed;
    bool refresh;
} sg_progress;

size_t sg_export_workers(const uint64_t *bytes, size_t count, uint64_t room);

// Index into the frozen batch, or -1 if full or exhausted.
ptrdiff_t sg_queue_next(sg_progress *queue);
void sg_queue_finish(sg_progress *queue, size_t written, size_t skipped, size_t failed);
typedef struct {
    sg_span id, family, camera, capture, stem, folded;
    bool raw, jpeg;
} sg_delivery_source;
typedef struct { sg_span prefix; int64_t first; bool padded, jpeg, both; } sg_delivery_batch;

// Non-null counts request just the first two files and totals for the whole selection.
typedef struct { size_t groups, files; } sg_delivery_counts;

// Each RAW's JPEG slot, or -1 for every other source.
bool sg_delivery_pairs(const uint8_t *data, const sg_delivery_source *photos, size_t count, ptrdiff_t *partners);

// Returns an owned plan, released with sg_bytes_free. NULL and size=1
// means the requested numbering sequence would be invalid.
uint8_t *sg_delivery_plan(const uint8_t *data, const sg_delivery_source *photos, size_t count,
                          sg_delivery_batch batch, sg_delivery_counts *example, size_t *size);

bool sg_card_names(const uint8_t *bytes, const sg_span *stems, size_t count,
                   const sg_span *occupied, size_t taken, size_t *counters);
#endif
