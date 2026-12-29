#ifndef FLOWSTATE_CAPTURE_H
#define FLOWSTATE_CAPTURE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Inputs are UTF-8 byte spans without terminators. Times are EXIF camera
// wall clocks (YYYY:MM:DD HH:MM:SS). Returned timestamps are exactly 19 bytes.
#define SG_CAPTURE_SKIP 0
#define SG_CAPTURE_RESTORE 1
#define SG_CAPTURE_SHIFT 2
typedef struct {
    int32_t action;
    uint8_t timestamp[19]; // valid only for SG_CAPTURE_SHIFT
} sg_capture_result;

bool sg_capture_valid(const uint8_t *text, size_t len);

// Optional ASCII strings borrowed from the supplied RAW bytes.
typedef struct {
    const char *original, *digitised, *offset, *digitised_offset, *fraction, *digitised_fraction;
} sg_raw_time;
sg_raw_time sg_capture_raw_time(const uint8_t *data, size_t len);

// Start offsets of disjoint 19-byte EXIF fields matching the camera clock.
// Zero means export the original bytes. No bytes are changed by this call.
#define SG_CAPTURE_MAX_FIELDS 8
typedef struct {
    size_t offset;
    uint8_t old[19];
} sg_capture_field;
size_t sg_capture_ranges(const uint8_t *data, size_t len, const uint8_t *original,
                         size_t original_len, sg_capture_field offsets[SG_CAPTURE_MAX_FIELDS]);

#define SG_CAPTURE_PROOF_SIZE 51
size_t sg_capture_proof(const uint8_t *data, size_t len, uint8_t out[SG_CAPTURE_PROOF_SIZE]);
// Scratch is disposable, even on failure. Only accept after a full SHA-256 match.
bool sg_capture_restore_clock(uint8_t *scratch, size_t len, const uint8_t *proof, size_t size);

bool sg_capture_verified(const uint8_t *source, const uint8_t *copy, size_t len,
                         const sg_capture_field *fields, size_t count,
                         const uint8_t *target, size_t target_len);

bool sg_capture_align(const uint8_t *reference, size_t reference_len,
                      const uint8_t *target, size_t target_len, int64_t *seconds);

// Nonzero IDs intern original content and camera serials within this call.
// seconds is reference time minus target time, from sg_capture_align.
typedef struct {
    size_t target, reference, target_body, reference_body;
    int64_t seconds;
} sg_clock_pair;
typedef struct {
    int64_t seconds;
    size_t support;
    int64_t residual;
} sg_clock_suggestion;
// Uses pairs as scratch storage. False leaves the result untouched.
bool sg_capture_suggest(sg_clock_pair *pairs, size_t count, sg_clock_suggestion *result);

sg_capture_result sg_capture_adjust(const uint8_t *original, size_t original_len,
                                    const uint8_t *displayed, size_t displayed_len,
                                    bool reset, int64_t seconds);

#ifdef __cplusplus
}
#endif
#endif
