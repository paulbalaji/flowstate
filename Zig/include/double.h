#ifndef FLOWSTATE_DOUBLE_H
#define FLOWSTATE_DOUBLE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct sg_raw_frame sg_raw_frame;
typedef struct sg_light sg_light;
typedef struct sg_double sg_double;

// Results are those of a panorama: SG_PANORAMA_CANCELLED, _DISK and _PROCESSED.

typedef struct {
    double x, y; // The middle of the second photo from the middle of the frame, in frames
    double size; // 1 just fills the frame
} sg_double_place;

// How two photos lie on one frame. The first gives the frame.
typedef struct {
    double amount; // How much the first photo counts, 0 to 1
    sg_double_place place;
    bool sandwich; // Two negatives in one enlarger instead of two exposures on one frame
    double lift; // Stops of light that a sandwich gets on top, from sg_double_lift
} sg_double_mix;

typedef struct {
    const char *sha256;
    const char *name;
    int32_t turns; // Quarter turns clockwise
} sg_double_photo;

// A finished picture for sg_light_create and the file, in place of a RAW's frame:
// ProPhoto RGBA16 samples, some rows at a time. Null if there's no memory for it.
sg_raw_frame *sg_picture_create(size_t width, size_t height);
void sg_picture_put(sg_raw_frame *frame, const uint16_t *pixels, size_t first, size_t rows);
// True for a RAW that the camera has already brightened area by area. It comes as
// the picture developed from it.
bool sg_raw_processed(const sg_raw_frame *frame);

// A photo's light for the sheet, at most `edge` pixels long or every pixel with 0.
// The frame may be released afterwards. `width` and `height` describe the upright
// original without the turns that the photographer gave it.
int32_t sg_light_create(const sg_raw_frame *frame, size_t width, size_t height, size_t edge,
                        int32_t turns, sg_light **light);
int32_t sg_light_smaller(const sg_light *light, size_t edge, sg_light **result);
void sg_light_release(sg_light *light);
// Of the original, turned.
void sg_light_size(const sg_light *light, size_t size[2]);
// The result at this size for the normal profile and Develop path. From every
// pixel of both it shows what the file will. NULL also when it was cancelled.
sg_raw_frame *sg_double_preview(const sg_light *first, const sg_light *second, const sg_double_mix *mix,
                                size_t width, size_t height, bool (*cancelled)(void));
// The stops that make a sandwich as bright as the double exposure of the same two.
double sg_double_lift(const sg_light *first, const sg_light *second, const sg_double_mix *mix);
// Starts a linear DNG in an empty file that is open for reading and writing, and
// puts the first photo in. `original` is its file and `frame` its full-size
// frame. The file can't be opened yet. For checks, the drive is full after
// `room` bytes.
int32_t sg_double_begin(const sg_double_mix *mix, const sg_double_photo photos[2],
                        const sg_light *first, const sg_light *second,
                        const uint8_t *original, size_t length, const sg_raw_frame *frame,
                        int fd, size_t room, bool (*cancelled)(void), sg_double **result);
// Then the second photo over it. Now the file can be opened.
int32_t sg_double_finish(sg_double *result, const uint8_t *original, size_t length,
                         const sg_raw_frame *frame, bool (*cancelled)(void));
// Reads a finished file from the drive again. False if it isn't what was written.
bool sg_double_intact(const sg_double *result);
void sg_double_release(sg_double *result);

// The window for them, in points. `width` and `height` are without the margin.
typedef struct { double picture_width, picture_height, width, height, last_row; } sg_double_sheet;
// In a window of w by h points for a frame of this ratio. `beside` is the longer
// side next to the slider: a small photo and what stands at the edge.
sg_double_sheet sg_double_layout(double w, double h, double ratio, double beside, bool partners);
// Distances in frames. `extent` is the second photo's size in frames and
// `picture` the frame's in points.
sg_double_place sg_double_move(sg_double_place start, double dx, double dy,
                               const double extent[2], const double picture[2]);
// Around the pointer, in frames from the middle.
sg_double_place sg_double_zoom(sg_double_place start, double by, double x, double y);
// A slider value that is close to where it rests becomes that.
double sg_double_rest(double value);

#ifdef __cplusplus
}
#endif

#endif
