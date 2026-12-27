#ifndef FLOWSTATE_RENDER_H
#define FLOWSTATE_RENDER_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// Pure render decisions. No allocation and no retained pointers.
// 0 = success, 1 = invalid arguments, leaving the output untouched.
// Flags are 0 or 1. Extents are standardised: non-negative width and height.

typedef struct {
    double x;
    double y;
    double width;
    double height;
} sg_render_rect;

typedef struct {
    double left;
    double top;
    double right;
    double bottom;
} sg_render_bounds;

typedef struct {
    double translate_x;
    double translate_y;
    double scale; // 1 unless resize is set
    uint32_t resize;
    uint32_t reserved; // always 0
} sg_render_fit;

// Normalised top-left sensor corners to straightened, display-oriented bounds.
// Width and height are sensor pixels. Supported EXIF orientations are 1, 3, 6 and 8.
int32_t sg_render_framing(const sg_render_bounds *sensor, double degrees, int64_t width,
                          int64_t height, int64_t orientation, sg_render_bounds *result);

// Zero-angle crop in oriented source pixels, before final sizing.
sg_render_rect sg_render_framed_region(sg_render_bounds box, double width, double height, int64_t orientation);

// Straightened display dimensions in pixels before rounding.
sg_render_rect sg_render_framed_size(double width, double height);

// extent follows orientation and finishing geometry. center_y is measured downward.
int32_t sg_render_crop(const sg_render_rect *extent, double ratio, double center_x,
                       double center_y, sg_render_rect *result);

// Normalised position from a drag translation in display points. Travel is
// image length minus guide length on the same axis, positive right or down.
double sg_crop_position(double start, double delta, double travel);

// extent follows every filter. edge <= 0 keeps the full size.
int32_t sg_render_fit_edge(const sg_render_rect *extent, int64_t edge, sg_render_fit *result);

// Output pixels for the final extent, after translation and any resize.
int32_t sg_render_output(double width, double height, sg_render_rect *result);

#ifdef __cplusplus
}
#endif
#endif
