#ifndef FLOWSTATE_JOBS_H
#define FLOWSTATE_JOBS_H
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include "model.h"

typedef struct sg_queue sg_queue;
typedef struct {
    size_t total, completed, written, skipped, failed;
    bool refresh;
} sg_progress;

// Supply NUL-terminated UTF-8 identities. The queue copies the buffer.
// Each borrowed identity remains valid until destroy.
sg_queue *sg_queue_create(const uint8_t *data, size_t size);
void sg_queue_destroy(sg_queue *queue);
const char *sg_queue_next(sg_queue *queue);
sg_progress sg_queue_finish(sg_queue *queue, size_t written, size_t skipped, size_t failed);
typedef struct {
    sg_span id, family, camera, capture, stem, folded;
    bool raw, jpeg;
} sg_delivery_source;
typedef struct { sg_span prefix; int64_t first; bool padded, jpeg; } sg_delivery_batch;

// Returns an owned plan, released with sg_bytes_free. NULL and size=1
// means the requested numbering sequence would be invalid.
uint8_t *sg_delivery_plan(const uint8_t *data, const sg_delivery_source *photos, size_t count,
                          sg_delivery_batch batch, size_t *size);

typedef struct { sg_span family, stem; } sg_card_file;
bool sg_card_names(const uint8_t *bytes, const sg_card_file *files, size_t count, size_t *counters);
#endif
