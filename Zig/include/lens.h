#ifndef SILVERGRAIN_LENS_H
#define SILVERGRAIN_LENS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool distortion;
    bool vignetting;
    bool chromatic; // lateral chromatic aberration
} sg_lens_set;

typedef struct {
    sg_lens_set carried; // stored in the original
    sg_lens_set applied; // corrected by sg_raw_prepare for this file
    bool required;       // the file asks for its distortion correction in every rendering
    bool adjustable;     // Enable Profile Corrections works under the standard profiles
} sg_lens_corrections;

// Reads metadata only. 0 on success, 1 when the file is not a RAW it can read.
int32_t sg_read_lens_corrections(const uint8_t *bytes, size_t len, sg_lens_corrections *out);

#ifdef __cplusplus
}
#endif
#endif
