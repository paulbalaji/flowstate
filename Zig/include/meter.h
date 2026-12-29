#ifndef FLOWSTATE_METER_H
#define FLOWSTATE_METER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// RGBA rows, borrowed for the call. Use the whole photo for Auto white
// balance and keep the displayed framing for Auto tone and the eyedropper.
typedef struct {
    const void *pixels;
    size_t width, height, row_bytes;
    bool wide; // 16-bit ProPhoto RGB with a gamma of 461/256, otherwise 8-bit sRGB
} sg_meter_picture;

// Start with Temp and Tint as shot, the highest Temp allowed (the lowest is
// 2000 K) and zeros. Zig owns the rest.
typedef struct {
    double temperature, tint, highest;
    uint32_t count;
    double goal[2], at[2], cast[2], slope[2][2];
} sg_meter_white_search;

// Start with zeros.
typedef struct {
    double exposure;
    uint32_t count;
    double low, high, under, over;
} sg_meter_exposure_search;

// Call with the picture as shot, then with the picture at each setting the
// search asks for. reference is always the first picture.
// 0 the picture just measured has the answer, 1 draw it again at the new values,
// 2 no white balance makes this area neutral, 3 too bright, 4 too dark,
// 5 invalid argument.
// area is left, top, right and bottom, 0 to 1 from the top left. NULL measures
// the whole picture for Auto.
int32_t sg_meter_white(sg_meter_white_search *search, const sg_meter_picture *reference,
                       const sg_meter_picture *picture, const double *area);
int32_t sg_meter_exposure(sg_meter_exposure_search *search, const sg_meter_picture *reference,
                          const sg_meter_picture *picture);

#ifdef __cplusplus
}
#endif
#endif
