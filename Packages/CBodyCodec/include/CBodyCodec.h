// SPDX-License-Identifier: Apache-2.0
#ifndef C_BODY_CODEC_H
#define C_BODY_CODEC_H

#include <stddef.h>
#include <stdint.h>
#include <zlib.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PWZlibStream PWZlibStream;

// format: 0 = gzip (15+16), 1 = zlib (15), 2 = raw deflate (-15)
PWZlibStream *pw_zlib_create(int format, int *status);

int pw_zlib_inflate(
    PWZlibStream *s,
    const uint8_t *in_buf, size_t in_len, size_t *consumed,
    uint8_t *out_buf, size_t out_cap, size_t *produced);

void pw_zlib_destroy(PWZlibStream *s);

uint32_t pw_zlib_crc32(uint32_t crc, const uint8_t *buf, size_t len);
uint32_t pw_zlib_adler32(uint32_t adler, const uint8_t *buf, size_t len);

// If case_insensitive != 0, caller guarantees `needle` is already ASCII-lowercased.
// Returns first byte offset >= 0, or -1 if not found.
ptrdiff_t pw_simd_find(
    const uint8_t *haystack, size_t hlen,
    const uint8_t *needle, size_t nlen,
    int case_insensitive);

typedef struct {
    uint8_t lo0[16];
    uint8_t hi0[16];
    uint8_t lo1[16];
    uint8_t hi1[16];
    int case_insensitive;
    uint32_t pattern_count; // up to 64, each pattern len >= 2
    uint32_t bucket_offsets[9];
    uint32_t bucket_pattern_ids[64];
    const uint8_t *patterns[64];
    size_t pattern_lens[64];
} PWTeddy;

// Return values from callback:
//   0 = continue scanning for this pattern and others
//   1 = mark pattern_id as done (skip future hits of pattern_id)
//   2 = abort entire scan immediately
typedef int (*PWTeddyCallback)(uint32_t pattern_id, size_t pos, void *ctx);

// Scans buf[0..<len]. Patterns whose bit is already set in *done_mask are skipped.
// If callback == NULL: sets bit in *done_mask on match (and stops early if stop_on_first && *done_mask != 0, or all bits set).
// If callback != NULL: calls callback(pid, pos, ctx) on each match; marks pid done if callback returns 1; aborts if callback returns 2.
void pw_teddy_scan(
    const PWTeddy *t,
    const uint8_t *buf,
    size_t len,
    uint64_t *done_mask,
    int stop_on_first,
    PWTeddyCallback callback,
    void *ctx);

#ifdef __cplusplus
}
#endif

#endif
