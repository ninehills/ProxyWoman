// SPDX-License-Identifier: Apache-2.0
// Original adapter for system zlib and SIMD/Teddy body search routines.
#include "CBodyCodec.h"

#include <limits.h>
#include <stdlib.h>
#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

// ---------------------------------------------------------------------------
// 1. Single-pass libz streaming inflater & checksums
// ---------------------------------------------------------------------------

struct PWZlibStream {
    z_stream stream;
};

PWZlibStream *pw_zlib_create(int format, int *status) {
    int window_bits;
    switch (format) {
    case 0:
        window_bits = 15 + 16; // gzip
        break;
    case 1:
        window_bits = 15; // zlib
        break;
    case 2:
        window_bits = -15; // raw deflate
        break;
    default:
        if (status) *status = Z_STREAM_ERROR;
        return NULL;
    }

    PWZlibStream *s = (PWZlibStream *)calloc(1, sizeof(PWZlibStream));
    if (!s) {
        if (status) *status = Z_MEM_ERROR;
        return NULL;
    }

    int rc = inflateInit2(&s->stream, window_bits);
    if (rc != Z_OK) {
        free(s);
        if (status) *status = rc;
        return NULL;
    }

    if (status) *status = Z_OK;
    return s;
}

int pw_zlib_inflate(
    PWZlibStream *s,
    const uint8_t *in_buf, size_t in_len, size_t *consumed,
    uint8_t *out_buf, size_t out_cap, size_t *produced) {
    if (consumed) *consumed = 0;
    if (produced) *produced = 0;
    if (!s || !consumed || !produced) return Z_STREAM_ERROR;
    if (in_len > 0 && !in_buf) return Z_STREAM_ERROR;
    if (!out_buf) return Z_STREAM_ERROR;

    uInt chunk_in = (in_len > (size_t)UINT_MAX) ? UINT_MAX : (uInt)in_len;
    uInt chunk_out = (out_cap > (size_t)UINT_MAX) ? UINT_MAX : (uInt)out_cap;

    s->stream.next_in = (Bytef *)in_buf;
    s->stream.avail_in = chunk_in;
    s->stream.next_out = out_buf;
    s->stream.avail_out = chunk_out;

    int rc = inflate(&s->stream, Z_NO_FLUSH);

    *consumed = (size_t)(chunk_in - s->stream.avail_in);
    *produced = (size_t)(chunk_out - s->stream.avail_out);

    s->stream.next_in = NULL;
    s->stream.avail_in = 0;
    s->stream.next_out = NULL;
    s->stream.avail_out = 0;

    return rc;
}

void pw_zlib_destroy(PWZlibStream *s) {
    if (!s) return;
    inflateEnd(&s->stream);
    free(s);
}

uint32_t pw_zlib_crc32(uint32_t crc, const uint8_t *buf, size_t len) {
    if (!buf || len == 0) {
        return crc;
    }
    uLong acc = (uLong)crc;
    while (len > 0) {
        uInt chunk = (len > (size_t)UINT_MAX) ? UINT_MAX : (uInt)len;
        acc = crc32(acc, buf, chunk);
        buf += chunk;
        len -= chunk;
    }
    return (uint32_t)acc;
}

uint32_t pw_zlib_adler32(uint32_t adler, const uint8_t *buf, size_t len) {
    if (!buf) {
        return (len == 0 && adler == 0) ? 1u : adler;
    }
    if (len == 0) {
        return adler;
    }
    uLong acc = (uLong)adler;
    while (len > 0) {
        uInt chunk = (len > (size_t)UINT_MAX) ? UINT_MAX : (uInt)len;
        acc = adler32(acc, buf, chunk);
        buf += chunk;
        len -= chunk;
    }
    return (uint32_t)acc;
}

// ---------------------------------------------------------------------------
// Shared ASCII / NEON helpers
// ---------------------------------------------------------------------------

static inline uint8_t pw_ascii_lower(uint8_t b) {
    return (uint8_t)((uint8_t)(b - (uint8_t)'A') <= (uint8_t)('Z' - 'A') ? (b | 0x20u) : b);
}

static inline int pw_ascii_ci_eq(const uint8_t *haystack, const uint8_t *needle, size_t len) {
    for (size_t i = 0; i < len; i++) {
        if (pw_ascii_lower(haystack[i]) != pw_ascii_lower(needle[i])) {
            return 0;
        }
    }
    return 1;
}

#if defined(__aarch64__)
// Converts a 16-lane 0x00/0xFF comparison vector into a 64-bit mask with bit (4*k)
// set iff lane k == 0xFF.
static inline uint64_t pw_neon_eq_mask(uint8x16_t eq) {
    uint8x8_t narrowed = vshrn_n_u16(vreinterpretq_u16_u8(eq), 4);
    return vget_lane_u64(vreinterpret_u64_u8(narrowed), 0) & 0x1111111111111111ULL;
}

static inline uint8x16_t pw_neon_ascii_lower(uint8x16_t v) {
    uint8x16_t shifted = vsubq_u8(v, vdupq_n_u8('A'));
    uint8x16_t is_upper = vcleq_u8(shifted, vdupq_n_u8('Z' - 'A'));
    return vorrq_u8(v, vandq_u8(is_upper, vdupq_n_u8(0x20)));
}
#endif

// ---------------------------------------------------------------------------
// 2. High-performance single-pattern search
// ---------------------------------------------------------------------------

ptrdiff_t pw_simd_find(
    const uint8_t *haystack, size_t hlen,
    const uint8_t *needle, size_t nlen,
    int case_insensitive) {
    if (nlen == 0) return 0;
    if (nlen > hlen || !haystack || !needle) return -1;

    if (nlen == 1) {
        if (!case_insensitive) {
            const uint8_t *p = (const uint8_t *)memchr(haystack, needle[0], hlen);
            return p ? (ptrdiff_t)(p - haystack) : -1;
        }
        uint8_t c = pw_ascii_lower(needle[0]);
        if (c < (uint8_t)'a' || c > (uint8_t)'z') {
            const uint8_t *p = (const uint8_t *)memchr(haystack, c, hlen);
            return p ? (ptrdiff_t)(p - haystack) : -1;
        }
        size_t i = 0;
#if defined(__aarch64__)
        if (hlen >= 16) {
            uint8x16_t vc = vdupq_n_u8(c);
            uint8x16_t v20 = vdupq_n_u8(0x20);
            size_t simd_limit = hlen - 16;
            for (; i <= simd_limit; i += 16) {
                uint8x16_t chunk = vld1q_u8(haystack + i);
                uint8x16_t eq = vceqq_u8(vorrq_u8(chunk, v20), vc);
                if (vmaxvq_u8(eq) != 0) {
                    uint64_t mask = pw_neon_eq_mask(eq);
                    return (ptrdiff_t)(i + ((size_t)__builtin_ctzll(mask) >> 2));
                }
            }
        }
#endif
        for (; i < hlen; i++) {
            if ((haystack[i] | 0x20u) == c) {
                return (ptrdiff_t)i;
            }
        }
        return -1;
    }

    size_t last_off = nlen - 1;
    size_t limit = hlen - nlen + 1;
    size_t i = 0;

    if (!case_insensitive) {
        uint8_t first = needle[0];
        uint8_t last = needle[last_off];
#if defined(__aarch64__)
        if (limit >= 16) {
            uint8x16_t vfirst = vdupq_n_u8(first);
            uint8x16_t vlast = vdupq_n_u8(last);
            size_t simd_limit = limit - 16;
            for (; i <= simd_limit; i += 16) {
                uint8x16_t b0 = vld1q_u8(haystack + i);
                uint8x16_t b1 = vld1q_u8(haystack + i + last_off);
                uint8x16_t eq = vandq_u8(vceqq_u8(b0, vfirst), vceqq_u8(b1, vlast));
                if (vmaxvq_u8(eq) != 0) {
                    uint64_t mask = pw_neon_eq_mask(eq);
                    while (mask != 0) {
                        size_t pos = i + ((size_t)__builtin_ctzll(mask) >> 2);
                        if (nlen == 2 || memcmp(haystack + pos + 1, needle + 1, nlen - 2) == 0) {
                            return (ptrdiff_t)pos;
                        }
                        mask &= mask - 1;
                    }
                }
            }
        }
#endif
        for (; i < limit; i++) {
            if (haystack[i] == first && haystack[i + last_off] == last) {
                if (nlen == 2 || memcmp(haystack + i + 1, needle + 1, nlen - 2) == 0) {
                    return (ptrdiff_t)i;
                }
            }
        }
        return -1;
    }

    // ASCII case-insensitive path (nlen >= 2).
    // For any ASCII-lowercased byte c: lower(x) == c iff (x | mask) == c,
    // where mask = 0x20 when c in 'a'..'z' and 0x00 otherwise.
    uint8_t first = pw_ascii_lower(needle[0]);
    uint8_t last = pw_ascii_lower(needle[last_off]);
    uint8_t first_mask = (first >= (uint8_t)'a' && first <= (uint8_t)'z') ? 0x20u : 0x00u;
    uint8_t last_mask = (last >= (uint8_t)'a' && last <= (uint8_t)'z') ? 0x20u : 0x00u;

#if defined(__aarch64__)
    if (limit >= 16) {
        uint8x16_t vfirst = vdupq_n_u8(first);
        uint8x16_t vlast = vdupq_n_u8(last);
        uint8x16_t vfmask = vdupq_n_u8(first_mask);
        uint8x16_t vlmask = vdupq_n_u8(last_mask);
        size_t simd_limit = limit - 16;
        for (; i <= simd_limit; i += 16) {
            uint8x16_t b0 = vorrq_u8(vld1q_u8(haystack + i), vfmask);
            uint8x16_t b1 = vorrq_u8(vld1q_u8(haystack + i + last_off), vlmask);
            uint8x16_t eq = vandq_u8(vceqq_u8(b0, vfirst), vceqq_u8(b1, vlast));
            if (vmaxvq_u8(eq) != 0) {
                uint64_t mask = pw_neon_eq_mask(eq);
                while (mask != 0) {
                    size_t pos = i + ((size_t)__builtin_ctzll(mask) >> 2);
                    if (nlen == 2 || pw_ascii_ci_eq(haystack + pos + 1, needle + 1, nlen - 2)) {
                        return (ptrdiff_t)pos;
                    }
                    mask &= mask - 1;
                }
            }
        }
    }
#endif
    for (; i < limit; i++) {
        if ((haystack[i] | first_mask) == first &&
            (haystack[i + last_off] | last_mask) == last) {
            if (nlen == 2 || pw_ascii_ci_eq(haystack + i + 1, needle + 1, nlen - 2)) {
                return (ptrdiff_t)i;
            }
        }
    }
    return -1;
}

// ---------------------------------------------------------------------------
// 3. Multi-pattern 2-byte Slim Teddy (8 buckets)
// ---------------------------------------------------------------------------

static inline uint8_t pw_teddy_active_buckets(
    const PWTeddy *t, uint32_t count, uint64_t done_mask) {
    uint8_t active = 0;
    for (unsigned b = 0; b < 8u; b++) {
        uint32_t start = t->bucket_offsets[b];
        uint32_t end = t->bucket_offsets[b + 1];
        if (end > 64u) end = 64u;
        for (uint32_t idx = start; idx < end; idx++) {
            uint32_t pid = t->bucket_pattern_ids[idx];
            if (pid < count && (done_mask & (1ULL << pid)) == 0) {
                active |= (uint8_t)(1u << b);
                break;
            }
        }
    }
    return active;
}

// Returns:
//   0 = continue (done_mask unchanged)
//   1 = continue (done_mask and active_buckets updated)
//   2 = stop scan immediately
static inline int pw_teddy_verify_pos(
    const PWTeddy *t,
    uint32_t count,
    uint64_t all_mask,
    const uint8_t *buf,
    size_t len,
    size_t pos,
    uint8_t bmask,
    uint64_t *local_done,
    uint64_t *done_mask,
    uint8_t *active_buckets,
    int stop_on_first,
    PWTeddyCallback callback,
    void *ctx) {
    int changed = 0;
    bmask &= *active_buckets;
    while (bmask != 0) {
        unsigned bucket = (unsigned)__builtin_ctz((unsigned)bmask);
        bmask &= (uint8_t)(bmask - 1u);
        uint32_t start = t->bucket_offsets[bucket];
        uint32_t end = t->bucket_offsets[bucket + 1];
        if (end > 64u) end = 64u;
        for (uint32_t idx = start; idx < end; idx++) {
            uint32_t pid = t->bucket_pattern_ids[idx];
            if (pid >= count) continue;
            uint64_t bit = 1ULL << pid;
            if ((*local_done & bit) != 0) continue;

            size_t plen = t->pattern_lens[pid];
            const uint8_t *pat = t->patterns[pid];
            if (!pat || plen == 0 || plen > len - pos) continue;

            int matched = t->case_insensitive
                ? pw_ascii_ci_eq(buf + pos, pat, plen)
                : (memcmp(buf + pos, pat, plen) == 0);
            if (!matched) continue;

            if (callback == NULL) {
                *local_done |= bit;
                if (done_mask) *done_mask = *local_done;
                if (stop_on_first || (*local_done & all_mask) == all_mask) {
                    return 2;
                }
                changed = 1;
                *active_buckets = pw_teddy_active_buckets(t, count, *local_done);
                if (*active_buckets == 0) {
                    return 2;
                }
                bmask &= *active_buckets;
            } else {
                int action = callback(pid, pos, ctx);
                if (action == 2) {
                    return 2;
                }
                if (action == 1) {
                    *local_done |= bit;
                    if (done_mask) *done_mask = *local_done;
                    if ((*local_done & all_mask) == all_mask) {
                        return 2;
                    }
                    changed = 1;
                    *active_buckets = pw_teddy_active_buckets(t, count, *local_done);
                    if (*active_buckets == 0) {
                        return 2;
                    }
                    bmask &= *active_buckets;
                }
            }
        }
    }
    return changed;
}

#if defined(__aarch64__)
static inline int pw_teddy_verify_neon_chunk(
    const PWTeddy *t,
    uint32_t count,
    uint64_t all_mask,
    const uint8_t *buf,
    size_t len,
    size_t chunk_offset,
    uint8x16_t cand,
    uint64_t *local_done,
    uint64_t *done_mask,
    uint8_t *active_buckets,
    uint8x16_t *vlo0,
    uint8x16_t *prev_res0,
    int stop_on_first,
    PWTeddyCallback callback,
    void *ctx) {
    uint8x16_t nonzero = vtstq_u8(cand, cand);
    uint64_t lane_mask = pw_neon_eq_mask(nonzero);
    uint8_t cand_bytes[16];
    vst1q_u8(cand_bytes, cand);
    while (lane_mask != 0) {
        size_t lane = (size_t)__builtin_ctzll(lane_mask) >> 2;
        lane_mask &= lane_mask - 1;
        uint8_t bmask = (uint8_t)(cand_bytes[lane] & *active_buckets);
        if (bmask == 0) continue;
        // On chunk_offset == 0, prev_res0 is all-zero so lane 0 of cand is always 0.
        size_t pos = chunk_offset + lane - 1;
        int res = pw_teddy_verify_pos(
            t, count, all_mask, buf, len, pos, bmask,
            local_done, done_mask, active_buckets,
            stop_on_first, callback, ctx);
        if (res == 2) return 1;
        if (res == 1) {
            uint8x16_t vactive = vdupq_n_u8(*active_buckets);
            *vlo0 = vandq_u8(*vlo0, vactive);
            *prev_res0 = vandq_u8(*prev_res0, vactive);
        }
    }
    return 0;
}
#endif

void pw_teddy_scan(
    const PWTeddy *t,
    const uint8_t *buf,
    size_t len,
    uint64_t *done_mask,
    int stop_on_first,
    PWTeddyCallback callback,
    void *ctx) {
    if (!t || !buf || len < 2 || t->pattern_count == 0) return;

    uint32_t count = (t->pattern_count > 64u) ? 64u : t->pattern_count;
    uint64_t all_mask = (count >= 64u) ? ~0ULL : ((1ULL << count) - 1ULL);
    uint64_t local_done = done_mask ? *done_mask : 0ULL;

    if ((local_done & all_mask) == all_mask) return;
    if (callback == NULL && stop_on_first && local_done != 0) return;

    uint8_t active_buckets = pw_teddy_active_buckets(t, count, local_done);
    if (active_buckets == 0) return;

    size_t i = 0;

#if defined(__aarch64__)
    if (len >= 16) {
        uint8x16_t vactive = vdupq_n_u8(active_buckets);
        uint8x16_t vlo0 = vandq_u8(vld1q_u8(t->lo0), vactive);
        uint8x16_t vhi0 = vld1q_u8(t->hi0);
        uint8x16_t vlo1 = vld1q_u8(t->lo1);
        uint8x16_t vhi1 = vld1q_u8(t->hi1);
        uint8x16_t v0f = vdupq_n_u8(0x0F);
        uint8x16_t prev_res0 = vdupq_n_u8(0);
        size_t simd_limit = len - 16;

        if (!t->case_insensitive) {
            for (; i <= simd_limit; i += 16) {
                uint8x16_t chunk = vld1q_u8(buf + i);
                uint8x16_t lo = vandq_u8(chunk, v0f);
                uint8x16_t hi = vshrq_n_u8(chunk, 4);
                uint8x16_t res0 = vandq_u8(vqtbl1q_u8(vlo0, lo), vqtbl1q_u8(vhi0, hi));
                uint8x16_t res1 = vandq_u8(vqtbl1q_u8(vlo1, lo), vqtbl1q_u8(vhi1, hi));
                uint8x16_t res0_shifted = vextq_u8(prev_res0, res0, 15);
                prev_res0 = res0;
                uint8x16_t cand = vandq_u8(res0_shifted, res1);
                if (vmaxvq_u8(cand) != 0) {
                    if (pw_teddy_verify_neon_chunk(
                            t, count, all_mask, buf, len, i, cand,
                            &local_done, done_mask, &active_buckets,
                            &vlo0, &prev_res0, stop_on_first, callback, ctx)) {
                        return;
                    }
                }
            }
        } else {
            for (; i <= simd_limit; i += 16) {
                uint8x16_t chunk = pw_neon_ascii_lower(vld1q_u8(buf + i));
                uint8x16_t lo = vandq_u8(chunk, v0f);
                uint8x16_t hi = vshrq_n_u8(chunk, 4);
                uint8x16_t res0 = vandq_u8(vqtbl1q_u8(vlo0, lo), vqtbl1q_u8(vhi0, hi));
                uint8x16_t res1 = vandq_u8(vqtbl1q_u8(vlo1, lo), vqtbl1q_u8(vhi1, hi));
                uint8x16_t res0_shifted = vextq_u8(prev_res0, res0, 15);
                prev_res0 = res0;
                uint8x16_t cand = vandq_u8(res0_shifted, res1);
                if (vmaxvq_u8(cand) != 0) {
                    if (pw_teddy_verify_neon_chunk(
                            t, count, all_mask, buf, len, i, cand,
                            &local_done, done_mask, &active_buckets,
                            &vlo0, &prev_res0, stop_on_first, callback, ctx)) {
                        return;
                    }
                }
            }
        }
    }
#endif

    // Scalar tail (or full scalar fallback when !defined(__aarch64__)).
    // If NEON ran for chunks [0 .. i - 1], start positions [0 .. i - 2] were checked,
    // leaving [i - 1 .. len - 2].
    size_t tail_start = (i > 0) ? (i - 1) : 0;
    if (!t->case_insensitive) {
        for (size_t pos = tail_start; pos + 1 < len; pos++) {
            uint8_t b0 = buf[pos];
            uint8_t b1 = buf[pos + 1];
            uint8_t bmask = (uint8_t)(
                t->lo0[b0 & 0x0Fu] & t->hi0[b0 >> 4] &
                t->lo1[b1 & 0x0Fu] & t->hi1[b1 >> 4] &
                active_buckets);
            if (bmask != 0) {
                if (pw_teddy_verify_pos(
                        t, count, all_mask, buf, len, pos, bmask,
                        &local_done, done_mask, &active_buckets,
                        stop_on_first, callback, ctx) == 2) {
                    return;
                }
            }
        }
    } else {
        for (size_t pos = tail_start; pos + 1 < len; pos++) {
            uint8_t b0 = pw_ascii_lower(buf[pos]);
            uint8_t b1 = pw_ascii_lower(buf[pos + 1]);
            uint8_t bmask = (uint8_t)(
                t->lo0[b0 & 0x0Fu] & t->hi0[b0 >> 4] &
                t->lo1[b1 & 0x0Fu] & t->hi1[b1 >> 4] &
                active_buckets);
            if (bmask != 0) {
                if (pw_teddy_verify_pos(
                        t, count, all_mask, buf, len, pos, bmask,
                        &local_done, done_mask, &active_buckets,
                        stop_on_first, callback, ctx) == 2) {
                    return;
                }
            }
        }
    }
}
