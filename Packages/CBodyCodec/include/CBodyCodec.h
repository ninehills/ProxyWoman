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
PWZlibStream *pw_zlib_create(int format, int *status);
int pw_zlib_inflate(PWZlibStream *s, const uint8_t *in_buf, size_t in_len, size_t *consumed, uint8_t *out_buf, size_t out_cap, size_t *produced);
int pw_zlib_inflate_raw(const uint8_t *in_buf, size_t in_len, uint8_t *out_buf, size_t out_cap, size_t *produced);
void pw_zlib_destroy(PWZlibStream *s);
uint32_t pw_zlib_crc32(uint32_t crc, const uint8_t *buf, size_t len);
uint32_t pw_zlib_adler32(uint32_t adler, const uint8_t *buf, size_t len);
ptrdiff_t pw_simd_find(const uint8_t *haystack, size_t hlen, const uint8_t *needle, size_t nlen, int case_insensitive);
#ifdef __cplusplus
}
#endif
#endif
