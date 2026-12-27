#ifndef FLOWSTATE_HISTOGRAM_H
#define FLOWSTATE_HISTOGRAM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Display only. Writes 3 x 256 square-root heights in [0, 1] with a shared RGB
// scale. Clipping bins 0 and 255 stay separate and saturate at the plot height.
// Counts are unchanged. Buffers must not overlap. Returns 0 on success or 1 without writing on invalid input.
int32_t sg_histogram_plot(const uint32_t *bins, size_t bin_count, float *levels, size_t level_count);

#ifdef __cplusplus
}
#endif
#endif
