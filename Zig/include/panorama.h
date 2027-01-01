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
    SG_PANORAMA_APART = 3, // Some photos share too little with the others
    SG_PANORAMA_ROUND = 4, // Too far around, or up to the zenith
    SG_PANORAMA_LIGHT = 6, // Exposures too far apart
    SG_PANORAMA_SIZE = 7,
    SG_PANORAMA_DISK = 8, // See errno
    SG_PANORAMA_PROCESSED = 9, // Linear ProRAW
};

// Whether flowstate merged a file from several photos, and as what. Its first
// 128 KB are enough.
enum { SG_MERGED_PANORAMA = 1, SG_MERGED_DOUBLE = 2 };
int32_t sg_merged_kind(const uint8_t *start, size_t length);
// What it says about how it was made: JSON inside `start`, with the `recipe` of a
// double exposure. Null for any other file.
const uint8_t *sg_merged_record(const uint8_t *start, size_t length, size_t *size);
// Whether the photos in it had their colour noise reduced one by one. Other
// apps' files never count, whatever they say.
bool sg_merged_noise_reduced(const uint8_t *start, size_t length);
// 2 to 32 photos of one camera.
sg_panorama *sg_panorama_create(size_t count);
void sg_panorama_release(sg_panorama *panorama);
// Keeps a small copy, so the frame may be released afterwards. Safe to call for
// different photos at the same time. `width` and `height` describe the upright
// original, `exposure` is time * ISO / aperture^2 or 0, and `focal` the 35 mm
// equivalent in millimetres or 0. `turns` are quarter turns clockwise that the
// photographer gave the photo, to know which way is up.
int32_t sg_panorama_add(sg_panorama *panorama, size_t photo, const sg_raw_frame *frame,
                        size_t width, size_t height, double exposure, double focal, int32_t turns);
// Instead of a frame, for a first look: an upright sRGB picture of 4 bytes per
// pixel. `width` and `height` describe the original. A sketch can't be merged.
int32_t sg_panorama_sketch(sg_panorama *panorama, size_t photo, const uint8_t *rgba, size_t w, size_t h,
                           size_t width, size_t height, int32_t turns);
// Its size without `rgba`, then the picture itself.
bool sg_panorama_sketched(const sg_panorama *panorama, size_t edge, size_t size[2], uint8_t *rgba);
// Once all photos are in. `apart` gets a bit for each photo that doesn't join the
// others. Several of them belong together.
int32_t sg_panorama_solve(sg_panorama *panorama, bool (*cancelled)(void), uint32_t *apart);
// Full size of the result, after a successful solve.
void sg_panorama_size(const sg_panorama *panorama, size_t size[2]);
// Starts a linear DNG in an empty file that is open for reading and writing.
// `original` is the file and `frame` the full-size frame of the first photo. For
// checks, the drive is full after `room` bytes.
int32_t sg_panorama_begin(sg_panorama *panorama, const uint8_t *original, size_t length,
                          const sg_raw_frame *frame, int fd, size_t room);
// Then once for each photo and its file, at full size and in any order. The file
// can be opened after the last one.
int32_t sg_panorama_merge(sg_panorama *panorama, size_t photo, const uint8_t *original, size_t length,
                          const sg_raw_frame *frame, bool (*cancelled)(void));
// After the merge, one bit per input photo that contributed no pixels.
uint32_t sg_panorama_left_out(const sg_panorama *panorama);
// A small frame of the whole result for the normal profile and Develop path.
sg_raw_frame *sg_panorama_preview(const sg_panorama *panorama, size_t edge, size_t size[2]);

#ifdef __cplusplus
}
#endif

#endif
