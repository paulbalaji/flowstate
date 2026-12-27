#ifndef FLOWSTATE_DELIVERY_H
#define FLOWSTATE_DELIVERY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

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
