#ifndef SILVERGRAIN_DEVELOP_H
#define SILVERGRAIN_DEVELOP_H

#include "curve.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    double hue;
    double saturation;
    double luminance;
} sg_control;

typedef struct {
    const sg_curve_point *points; // normalised knots, x increasing from 0 to 1
    size_t count; // zero for identity
} sg_develop_curve;

// Use sg_develop_defaults before setting individual sliders. All amounts in
// slider units, signed percentages except where indicated.
typedef struct {
    float contrast, whites, blacks, highlights, shadows;
    float regions[4]; // shadows, darks, lights, highlights
    float splits[3]; // increasing percentages
    sg_develop_curve curves[4]; // composite, red, green, blue
    sg_control mixer[8]; // red, orange, yellow, green, aqua, blue, purple, magenta
    float grey_mix[8]; // same order, requires source colour
    float vibrance, saturation;
    sg_control grading[4]; // shadows, midtones, highlights, global. Hue in degrees
    float blending, balance;
    float texture, clarity, dehaze;
    float luminance, luma_detail, luma_contrast, chroma, chroma_detail, smoothness;
    float sharpen, radius, detail, masking;
    float distortion, lens_amount, lens_midpoint;
    float vertical, horizontal, rotation, aspect, scale, offset_x, offset_y;
    float crop[4]; // normalised left, top, right, bottom
    float vignette, midpoint, roundness, feather, vignette_highlights;
    float grain, size, roughness;
} sg_develop_settings;

void sg_develop_defaults(sg_develop_settings *out);
// In place, linear ProPhoto RGB. count is width * height * 3 floats.
// full_long_edge is the original long edge in pixels, before preview scaling.
// All buffers are disjoint and borrowed until return. Discard on failure.
// 0 success, 1 null argument, 2 invalid layout, 7 processing error.
int32_t sg_develop(float *pixels, size_t count, size_t width, size_t height,
                   size_t full_long_edge, const sg_develop_settings *settings);

#ifdef __cplusplus
}
#endif
#endif
