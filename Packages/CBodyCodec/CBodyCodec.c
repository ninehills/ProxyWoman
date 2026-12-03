// SPDX-License-Identifier: Apache-2.0
#include "CBodyCodec.h"
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

struct PWZlibStream { z_stream stream; };

PWZlibStream *pw_zlib_create(int format, int *status) {
    static const int windows[3] = {15 + 16, 15, -15};
    if (format < 0 || format > 2) { if (status) *status = Z_STREAM_ERROR; return NULL; }
    PWZlibStream *s = (PWZlibStream *)calloc(1, sizeof(PWZlibStream));
    if (!s) { if (status) *status = Z_MEM_ERROR; return NULL; }
    int rc = inflateInit2(&s->stream, windows[format]);
    if (rc != Z_OK) { free(s); if (status) *status = rc; return NULL; }
    if (status) *status = Z_OK;
    return s;
}

int pw_zlib_inflate(PWZlibStream *s, const uint8_t *in_buf, size_t in_len, size_t *consumed, uint8_t *out_buf, size_t out_cap, size_t *produced) {
    if (consumed) *consumed = 0;
    if (produced) *produced = 0;
    if (!s || !consumed || !produced || !out_buf || (in_len > 0 && !in_buf)) return Z_STREAM_ERROR;
    uInt cin = in_len > (size_t)UINT_MAX ? UINT_MAX : (uInt)in_len;
    uInt cout = out_cap > (size_t)UINT_MAX ? UINT_MAX : (uInt)out_cap;
    s->stream.next_in = (Bytef *)in_buf;
    s->stream.avail_in = cin;
    s->stream.next_out = out_buf;
    s->stream.avail_out = cout;
    int rc = inflate(&s->stream, Z_NO_FLUSH);
    *consumed = (size_t)(cin - s->stream.avail_in);
    *produced = (size_t)(cout - s->stream.avail_out);
    s->stream.next_in = NULL; s->stream.avail_in = 0;
    s->stream.next_out = NULL; s->stream.avail_out = 0;
    return rc;
}

void pw_zlib_destroy(PWZlibStream *s) {
    if (!s) return;
    inflateEnd(&s->stream);
    free(s);
}

static uint32_t pw_checksum(uint32_t init, const uint8_t *buf, size_t len, uLong (*fn)(uLong, const Bytef *, uInt)) {
    uLong acc = (uLong)init;
    while (len > 0) {
        uInt chunk = len > (size_t)UINT_MAX ? UINT_MAX : (uInt)len;
        acc = fn(acc, buf, chunk);
        buf += chunk;
        len -= chunk;
    }
    return (uint32_t)acc;
}

uint32_t pw_zlib_crc32(uint32_t crc, const uint8_t *buf, size_t len) {
    return (!buf || len == 0) ? crc : pw_checksum(crc, buf, len, crc32);
}

uint32_t pw_zlib_adler32(uint32_t adler, const uint8_t *buf, size_t len) {
    if (!buf) return (len == 0 && adler == 0) ? 1u : adler;
    return len == 0 ? adler : pw_checksum(adler, buf, len, adler32);
}

static inline uint8_t pw_ascii_lower(uint8_t b) {
    return (uint8_t)((uint8_t)(b - (uint8_t)'A') <= (uint8_t)('Z' - 'A') ? (b | 0x20u) : b);
}

static inline int pw_ascii_ci_eq(const uint8_t *a, const uint8_t *b, size_t len) {
    for (size_t i = 0; i < len; i++) if (pw_ascii_lower(a[i]) != pw_ascii_lower(b[i])) return 0;
    return 1;
}

ptrdiff_t pw_simd_find(const uint8_t *haystack, size_t hlen, const uint8_t *needle, size_t nlen, int case_insensitive) {
    if (nlen == 0) return 0;
    if (nlen > hlen || !haystack || !needle) return -1;
    if (!case_insensitive) {
        const uint8_t *p = (const uint8_t *)memmem(haystack, hlen, needle, nlen);
        return p ? (ptrdiff_t)(p - haystack) : -1;
    }
    size_t last_off = nlen - 1, limit = hlen - nlen + 1, i = 0;
    uint8_t first = pw_ascii_lower(needle[0]), last = pw_ascii_lower(needle[last_off]);
    uint8_t fmask = (first >= (uint8_t)'a' && first <= (uint8_t)'z') ? 0x20u : 0x00u;
    uint8_t lmask = (last >= (uint8_t)'a' && last <= (uint8_t)'z') ? 0x20u : 0x00u;
#if defined(__aarch64__)
    if (limit >= 16) {
        uint8x16_t vf = vdupq_n_u8(first), vl = vdupq_n_u8(last), vfm = vdupq_n_u8(fmask), vlm = vdupq_n_u8(lmask);
        for (size_t simd_limit = limit - 16; i <= simd_limit; i += 16) {
            uint8x16_t eq = vandq_u8(
                vceqq_u8(vorrq_u8(vld1q_u8(haystack + i), vfm), vf),
                vceqq_u8(vorrq_u8(vld1q_u8(haystack + i + last_off), vlm), vl));
            if (vmaxvq_u8(eq) != 0) {
                uint8x8_t narrowed = vshrn_n_u16(vreinterpretq_u16_u8(eq), 4);
                uint64_t mask = vget_lane_u64(vreinterpret_u64_u8(narrowed), 0) & 0x1111111111111111ULL;
                while (mask != 0) {
                    size_t pos = i + ((size_t)__builtin_ctzll(mask) >> 2);
                    if (nlen <= 2 || pw_ascii_ci_eq(haystack + pos + 1, needle + 1, nlen - 2)) return (ptrdiff_t)pos;
                    mask &= mask - 1;
                }
            }
        }
    }
#endif
    for (; i < limit; i++) {
        if ((haystack[i] | fmask) == first && (haystack[i + last_off] | lmask) == last
            && (nlen <= 2 || pw_ascii_ci_eq(haystack + i + 1, needle + 1, nlen - 2))) return (ptrdiff_t)i;
    }
    return -1;
}
