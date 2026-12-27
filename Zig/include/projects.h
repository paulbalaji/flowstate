#ifndef FLOWSTATE_PROJECTS_H
#define FLOWSTATE_PROJECTS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// One picture stands for a project: up to nine of its photos.
enum { SG_MOSAIC_PHOTOS = 9 };

// In import order. family is the slot of the original that virtual copies share.
typedef struct {
    size_t family;
    int64_t rating;
    uint32_t day;    // Such as 20260614. 0 if unknown.
    uint32_t second; // Of that day.
    uint8_t flag;    // 1 pick, 2 reject.
    bool edited;
    bool hidden;     // No saved preview to show.
} sg_mosaic_photo;

// Writes the slots of at most count photos in the order they were taken and returns how many.
// Every shoot day has one before any day has two. Returns -1 without memory.
intptr_t sg_mosaic_choose(const sg_mosaic_photo *photos, size_t length, size_t count, size_t *slots);

typedef struct { double x, y, width, height; } sg_mosaic_frame;

// Places photos of these width to height ratios side by side, in order. A photo
// whose frame has another ratio is cropped about its centre. Lower cost is better,
// also between different numbers of photos. count is 1 to SG_MOSAIC_PHOTOS.
double sg_mosaic_arrange(const double *ratios, size_t count, double width, double height, double gap,
                         sg_mosaic_frame *frames);

// The screen with every project. All in points.
typedef struct { double tile, picture_width, picture_height, row, spacing; uint32_t columns; } sg_wall;
sg_wall sg_wall_layout(size_t count, double width, double height);
// dx and dy are -1, 0 or 1. Stays where it is at an edge. position is -1 without a choice.
intptr_t sg_wall_move(intptr_t position, size_t count, uint32_t columns, int32_t dx, int32_t dy);

// The first name with a word that starts like typed, or -1. Both are folded UTF-8.
// Names follow each other, each with a zero at its end.
intptr_t sg_wall_find(const uint8_t *names, size_t length, const uint8_t *typed, size_t typed_length);

#ifdef __cplusplus
}
#endif
#endif
