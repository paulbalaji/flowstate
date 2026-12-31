#ifndef FLOWSTATE_PANORAMA_H
#define FLOWSTATE_PANORAMA_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct sg_raw_frame sg_raw_frame;
typedef struct sg_panorama sg_panorama;

enum {
    SG_PANORAMA_CANCELLED = 2,
    SG_PANORAMA_ALONE = 3, // One photo shares too little with the others
    SG_PANORAMA_ROUND = 4, // Too far around, or up to the zenith
    SG_PANORAMA_LIGHT = 6, // Exposures too far apart
    SG_PANORAMA_SIZE = 7,
    SG_PANORAMA_DISK = 8,
};

// 2 to 32 photos of one camera.
sg_panorama *sg_panorama_create(size_t count);
void sg_panorama_release(sg_panorama *panorama);
// Keeps a small copy, so the frame may be released afterwards. Safe to call for
// different photos at the same time. `width` and `height` describe the upright
// original, `exposure` is time * ISO / aperture^2 or 0, and `focal` the 35 mm
// equivalent in millimetres or 0.
int32_t sg_panorama_add(sg_panorama *panorama, size_t photo, const sg_raw_frame *frame,
                        size_t width, size_t height, double exposure, double focal);
// Once all photos are in. Names the photo that doesn't fit.
int32_t sg_panorama_solve(sg_panorama *panorama, bool (*cancelled)(void), size_t *photo);
// Full size of the result, after a successful solve.
void sg_panorama_size(const sg_panorama *panorama, size_t size[2]);
// A small frame of the whole result for the normal profile and Develop path.
sg_raw_frame *sg_panorama_preview(const sg_panorama *panorama, size_t edge, size_t size[2]);

#ifdef __cplusplus
}
#endif

#endif
