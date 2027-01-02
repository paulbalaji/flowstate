#ifndef FLOWSTATE_PREVIEW_NUMBERS_H
#define FLOWSTATE_PREVIEW_NUMBERS_H

#include <stddef.h>
#include <stdint.h>

// sRGB pixels, four bytes per pixel. Bins are in R, G, B order.
double sg_preview_numbers(const uint8_t *pixels, size_t width, size_t height,
                          size_t row_bytes, uint32_t bins[768]);

#endif
