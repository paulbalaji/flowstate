#ifndef FLOWSTATE_DEVELOP_H
#define FLOWSTATE_DEVELOP_H

#include "curve.h"
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    double hue;
    double saturation;
    double luminance;
} sg_control;

typedef struct {
    const sg_curve_point *points; // increasing x in [0,1], hold y outside the knots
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
    float grey_mix[8]; // same order, nonzero selects B&W
    bool black_and_white; // convert even with a neutral mix
    float vibrance, saturation;
    sg_control grading[4]; // shadows, midtones, highlights, global. Hue in degrees
    float blending, balance;
    float texture, clarity, dehaze;
    float luminance, luma_detail, luma_contrast, chroma, chroma_detail, smoothness;
    float sharpen, radius, detail, masking;
    float distortion, lens_amount, lens_midpoint;
    float vertical, horizontal, rotation, aspect, scale, offset_x, offset_y;
    // Upright framing from sg_render_framing. Preserve fractional edges.
    double crop[4]; // normalised left, top, right, bottom
    double straighten; // degrees
    uint32_t sensor_orientation; // 1/3/6/8 for unstraightened imports, otherwise 0
    uint32_t turns; // clockwise quarter turns after framing
    double crop_ratio, centre_x, centre_y; // ratio crop after Transform if no framing
    size_t edge; // long edge limit, zero for original size
    float vignette, midpoint, roundness, feather, vignette_highlights;
    uint32_t vignette_style; // 1 highlight priority, 2 colour priority, 3 paint overlay
    float grain, size, roughness;
    uint32_t grain_type; // Standard, Speckled, Coarse, Soft Colour, Night Colour
    struct {
        float shadow_tint;
        float hue[3], saturation[3]; // red, green, blue primaries
    } calibration;
} sg_develop_settings;

void sg_develop_defaults(sg_develop_settings *out);
// Query the packed output dimensions before applying crop, rotation or resize.
int32_t sg_develop_size(size_t width, size_t height, const sg_develop_settings *settings,
                        size_t *out_width, size_t *out_height);
// In place, linear ProPhoto RGB. count is input width * height * 3 floats.
// The result occupies the first out_width * out_height * 3 floats.
// full_long_edge is the original long edge in pixels, before preview scaling.
// All buffers are disjoint and borrowed until return. Discard on failure.
// 0 success, 1 null argument, 2 invalid layout, 7 processing error.
int32_t sg_develop(float *pixels, size_t count, size_t width, size_t height,
                   size_t full_long_edge, const sg_develop_settings *settings);

// Row-major linear ProPhoto to output RGB, with white mapped to (1,1,1).
// For display, supply the screen's own matrix in the same convention.
enum { SG_SRGB, SG_DISPLAY_P3, SG_ADOBE_RGB, SG_PROPHOTO };
int32_t sg_delivery_matrix(int32_t space, double matrix[9]);
// Map in place after Develop, before the output transfer function.
// count is width * height * 3 floats. Result is linear destination RGB.
// 0 success, 1 null argument, 2 invalid layout or matrix, 7 processing error.
int32_t sg_deliver(float *pixels, size_t count, size_t width, size_t height,
                   const double matrix[9]);

#ifdef __cplusplus
}
#endif
#endif
