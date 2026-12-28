#ifndef FLOWSTATE_PROJECTS_H
#define FLOWSTATE_PROJECTS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// One picture stands for a project: up to nine of its photos. Up to twelve more can take turns in it.
enum { SG_MOSAIC_PHOTOS = 9, SG_MOSAIC_EXTRAS = 12, SG_MOSAIC_TURNS = 12 };

// In import order. family is the slot of the original that virtual copies share.
typedef struct {
    size_t family;
    int64_t rating;
    uint32_t day;    // Such as 20260614. 0 if unknown.
    uint32_t second; // Of that day.
    uint8_t flag;    // 1 pick, 2 reject.
    bool edited;
    bool hidden;     // No saved preview to show.
    bool repeated;   // Looks like one that was chosen.
} sg_mosaic_photo;

// Writes the slots of at most count photos, and at most SG_MOSAIC_EXTRAS, in the order they were taken and returns how many.
// Every shoot day has one before any day has two. With moments, frames taken within seconds
// of each other count as one, and all of them are repeated if one is. Returns -1 without memory.
intptr_t sg_mosaic_choose(const sg_mosaic_photo *photos, size_t length, size_t count, bool moments, size_t *slots);

// A photo squeezed into 16 by 16 RGB pixels.
typedef struct { uint8_t pixels[16 * 16 * 3]; } sg_mosaic_look;
// The first of these chosen photos that looks like a better one before or after it, or -1.
// Photos from one day only have to show the same subject in the same light.
intptr_t sg_mosaic_repeat(const sg_mosaic_photo *photos, const size_t *slots, const sg_mosaic_look *looks, size_t count);

typedef struct { double x, y, width, height; } sg_mosaic_frame;

// The cost is at least this if the photos don't fill the picture and stay whole.
#define SG_MOSAIC_UNFILLED 1000
// Places photos of these width to height ratios side by side, in order. A photo
// whose frame has another ratio is cropped about its centre. Lower cost is better,
// also between different numbers of photos. Infinite unless count is 1 to SG_MOSAIC_PHOTOS.
double sg_mosaic_arrange(const double *ratios, size_t count, double width, double height, double gap,
                         sg_mosaic_frame *frames);

// Up to SG_MOSAIC_EXTRAS photos that can take the place of those on show, the best first. None if there are fewer
// than four, -1 without memory.
intptr_t sg_mosaic_extras(const sg_mosaic_photo *photos, size_t length, const size_t *shown, size_t shown_count, size_t *slots);

typedef struct { uint32_t frame, extra; } sg_mosaic_turn;
// Which extra photo goes into which frame, one after the other, and how many turns there are. Never the largest frame,
// the same frame twice running, an upright photo in a wide frame or a photo that is still in another one.
size_t sg_mosaic_turns(const sg_mosaic_frame *frames, size_t count, const double *ratios, size_t extras, uint64_t seed,
                       sg_mosaic_turn *turns);

// The screen with every project. All in points. margin is on the left and right, spacing between tiles both ways.
typedef struct { double tile, picture_width, picture_height, margin, spacing; uint32_t columns; } sg_wall;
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
