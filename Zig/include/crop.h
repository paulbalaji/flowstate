#ifndef SILVERGRAIN_CROP_H
#define SILVERGRAIN_CROP_H

#include <stdbool.h>
#include <stdint.h>
#include "render.h"

// A crop frame on the photo as shown, after quarter turns. The centre and size
// are photo pixels from the top left. The frame stays level on screen and the
// photo turns under it: positive degrees turn the photo anticlockwise.
typedef struct {
    double x, y, width, height, degrees;
} sg_crop_frame;

// Edges to drag. Corners combine two.
enum { SG_CROP_LEFT = 1, SG_CROP_TOP = 2, SG_CROP_RIGHT = 4, SG_CROP_BOTTOM = 8, SG_CROP_INSIDE = 16 };

// photo_width and photo_height are always those of the photo as shown.
sg_crop_frame sg_crop_open(sg_render_bounds box, double degrees, double photo_width, double photo_height, int32_t turns);
sg_render_bounds sg_crop_store(sg_crop_frame frame, double photo_width, double photo_height, int32_t turns);
// The frame of a fixed shape and centre, to the pixel.
sg_crop_frame sg_crop_fixed(double ratio, double center_x, double center_y, double photo_width, double photo_height);

// What a press reaches, from the frame's size and the distance to its centre
// in points. 0 is outside, where a drag turns the photo.
uint32_t sg_crop_grip(double width, double height, double dx, double dy);
// Every result keeps the frame inside the photo. Movements are photo pixels
// along the screen's axes, measured from where the drag began.
sg_crop_frame sg_crop_resize(sg_crop_frame start, uint32_t edges, double dx, double dy, bool locked,
                             double minimum, double photo_width, double photo_height);
sg_crop_frame sg_crop_pan(sg_crop_frame start, double dx, double dy, double photo_width, double photo_height);
sg_crop_frame sg_crop_turn(sg_crop_frame start, double degrees, double photo_width, double photo_height);
// A new shape keeps the area, unless the frame already is as large as it can be.
sg_crop_frame sg_crop_shape(sg_crop_frame start, double ratio, double photo_width, double photo_height);
// Degrees to add so that a line on screen becomes level or upright, whichever is nearer.
double sg_crop_level(double dx, double dy);

#endif
