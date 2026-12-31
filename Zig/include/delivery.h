#ifndef FLOWSTATE_DELIVERY_H
#define FLOWSTATE_DELIVERY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// The host only grants replacement for the single file reviewed by the user.
enum { SG_CREATE, SG_NUMBER, SG_ORIGINAL, SG_SKIP, SG_REPLACE, SG_LINK };
int sg_delivery_conflict(bool number, bool replace, bool exists, bool original, bool single_file);
size_t sg_delivery_sequence(int64_t start, size_t index, size_t groups, bool padded, uint8_t *out, size_t capacity);
size_t sg_delivery_number(const char *stem, size_t number, uint8_t *out, size_t capacity);

// Comma-separated lists. Output capacity must be strlen(existing) + strlen(edited) + 1.
size_t sg_delivery_keywords(const char *existing, const char *shared, const char *edited, uint8_t *output);

// Decimal kilobytes. Zero signals nonpositive input or overflow.
int64_t sg_delivery_bytes(int64_t kilobytes);

// Remove a wrapped IPTC segment from ImageIO output in place. Returns the new length.
size_t sg_jpeg_trim_iptc(uint8_t *bytes, size_t length);

// Developed premultiplied RGBA16 to RGBX8 on white (JPEG) or premultiplied RGBA16 (TIFF). Release with sg_pages_release.
uint8_t *sg_export_rgb(const uint8_t *pixels, size_t count, bool tiff, bool display_p3);

// Opaque RGBX8 with an ImageIO sample for the profile and approved metadata.
// Quality from 0.10 up to (excluding) 1. Returns owned JPEG bytes (release with sg_bytes_free), or NULL on failure.
// NULL with length > limit means this quality cannot fit. Other failures set length to zero.
uint8_t *sg_jpeg_encode(const uint8_t *pixels, size_t width, size_t height, size_t stride, double quality,
                        const uint8_t *sample, size_t size, size_t limit, size_t *length);

typedef struct {
    uint8_t low, high, current;
} sg_jpeg_search;

// Try the exact ceiling (0.10...1), then binary search lower whole percentages.
// Call next with the measured result of each encode. Retain the last fitting
// buffer. At most eight probes. Zero means invalid input or no more probes.
double sg_jpeg_begin(sg_jpeg_search *search, double ceiling);
double sg_jpeg_next(sg_jpeg_search *search, bool fits);

#ifdef __cplusplus
}
#endif
#endif
