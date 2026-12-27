#ifndef FLOWSTATE_DELIVERY_H
#define FLOWSTATE_DELIVERY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// The host only grants replacement for the single file reviewed by the user.
enum { SG_CREATE, SG_NUMBER, SG_ORIGINAL, SG_SKIP, SG_REPLACE, SG_LINK };
int sg_delivery_conflict(bool number, bool replace, bool exists, bool original, bool single_file);
size_t sg_delivery_workers(uint64_t memory, size_t pixels, size_t bytes_per_pixel);
size_t sg_delivery_number(const char *stem, size_t number, uint8_t *out, size_t capacity);
// Apply one change to the list of presets. Returns JSON length, -1 for a duplicate or 0 on failure.
ptrdiff_t sg_delivery_presets(const uint8_t *input, size_t len, uint8_t *output, size_t capacity);

// Comma-separated lists. Output capacity must be strlen(existing) + strlen(edited) + 1.
size_t sg_delivery_keywords(const char *existing, const char *shared, const char *edited, uint8_t *output);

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
