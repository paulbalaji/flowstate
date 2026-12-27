#ifndef FLOWSTATE_DELIVERY_H
#define FLOWSTATE_DELIVERY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Edits and settings are JSON snapshots. Returns true for a rendered JPEG.
bool sg_delivery_finish(const char *photo_id, const char *edits, const char *settings, const char *path,
                        bool original, const uint8_t *bytes, size_t count, uint8_t fingerprint[32]);

// The host only grants replacement for the single file reviewed by the user.
enum { SG_CREATE, SG_NUMBER, SG_ORIGINAL, SG_SKIP, SG_REPLACE, SG_LINK };
int sg_delivery_conflict(bool number, bool replace, bool exists, bool original, bool single_file);
size_t sg_delivery_workers(bool jpeg, size_t edge, size_t pixels);
size_t sg_delivery_number(const char *stem, size_t number, uint8_t *out, size_t capacity);
// Apply one change to the list of presets. Returns JSON length, -1 for a duplicate or 0 on failure.
ptrdiff_t sg_delivery_presets(const uint8_t *input, size_t len, uint8_t *output, size_t capacity);

// Comma-separated lists. Output capacity must be strlen(existing) + strlen(edited) + 1.
size_t sg_delivery_keywords(const char *existing, const char *shared, const char *edited, uint8_t *output);

// Decimal start + zero-based index, optionally padded to at least four digits.
// Returns 1...19 bytes without a terminator, or zero without writing if the
// sequence is outside 1...INT64_MAX or the buffer is missing or too small.
size_t sg_delivery_sequence(int64_t start, size_t index, bool padded,
                            uint8_t *output, size_t capacity);

// Decimal kilobytes. Zero signals nonpositive input or overflow.
int64_t sg_delivery_bytes(int64_t kilobytes);

typedef struct {
    uint8_t low, high, current;
} sg_jpeg_search;

// Try the exact ceiling (0.10...1), then binary search lower whole percentages.
// Call next with the measured result of each encode. Retain the last fitting
// buffer. At most eight probes. Zero means invalid input or no more probes.
double sg_jpeg_begin(sg_jpeg_search *search, double ceiling);
double sg_jpeg_next(sg_jpeg_search *search, bool fits);

#ifdef __cplusplus
}
#endif
#endif
