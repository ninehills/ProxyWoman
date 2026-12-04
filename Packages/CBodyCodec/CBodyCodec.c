// SPDX-License-Identifier: Apache-2.0
#include "CBodyCodec.h"
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

struct PWZlibStream { z_stream s; };
static inline uInt clmp(size_t n) { return n > (size_t)UINT_MAX ? UINT_MAX : (uInt)n; }

PWZlibStream *pw_zlib_create(int format, int *status) {
  static const int w[3] = {31, 15, -15};
  int rc = Z_STREAM_ERROR;
  PWZlibStream *z = NULL;
  if (format >= 0 && format <= 2) {
    z = calloc(1, sizeof(*z));
    if (!z) rc = Z_MEM_ERROR;
    else if ((rc = inflateInit2(&z->s, w[format])) != Z_OK) { free(z); z = NULL; }
  }
  if (status) *status = rc;
  return z;
}

int pw_zlib_inflate(PWZlibStream *z, const uint8_t *in_b, size_t in_n, size_t *cons, uint8_t *out_b, size_t out_c, size_t *prod) {
  if (cons) *cons = 0;
  if (prod) *prod = 0;
  if (!z || !cons || !prod || !out_b || (in_n && !in_b)) return Z_STREAM_ERROR;
  uInt ci = clmp(in_n), co = clmp(out_c);
  z->s.next_in = (Bytef *)in_b; z->s.avail_in = ci;
  z->s.next_out = out_b; z->s.avail_out = co;
  int rc = inflate(&z->s, Z_NO_FLUSH);
  *cons = ci - z->s.avail_in; *prod = co - z->s.avail_out;
  z->s.next_in = NULL; z->s.avail_in = 0; z->s.next_out = NULL; z->s.avail_out = 0;
  return rc;
}

int pw_zlib_inflate_raw(const uint8_t *in_b, size_t in_n, uint8_t *out_b, size_t out_c, size_t *prod) {
  if (prod) *prod = 0;
  if (!in_b || !in_n || !out_b || !prod) return Z_STREAM_ERROR;
  z_stream s = {0};
  int rc = inflateInit2(&s, -15);
  if (rc != Z_OK) return rc;
  size_t off = 0, tot = 0;
  for (;;) {
    uInt ci = clmp(in_n - off), co = clmp(out_c - tot);
    s.next_in = (Bytef *)(in_b + off); s.avail_in = ci;
    s.next_out = out_b + tot; s.avail_out = co;
    rc = inflate(&s, Z_NO_FLUSH);
    size_t c = ci - s.avail_in, p = co - s.avail_out;
    off += c; tot += p;
    if (rc == Z_STREAM_END || !((rc == Z_OK || rc == Z_BUF_ERROR) && (c || p) && tot < out_c)) break;
  }
  inflateEnd(&s);
  *prod = tot;
  return rc;
}

void pw_zlib_destroy(PWZlibStream *z) { if (z) { inflateEnd(&z->s); free(z); } }

static uint32_t ck(uint32_t init, const uint8_t *b, size_t n, uLong (*fn)(uLong, const Bytef *, uInt)) {
  uLong a = init;
  while (n) { uInt k = clmp(n); a = fn(a, b, k); b += k; n -= k; }
  return (uint32_t)a;
}
uint32_t pw_zlib_crc32(uint32_t c, const uint8_t *b, size_t n) { return (!b || !n) ? c : ck(c, b, n, crc32); }
uint32_t pw_zlib_adler32(uint32_t a, const uint8_t *b, size_t n) { return !b ? ((!n && !a) ? 1u : a) : (!n ? a : ck(a, b, n, adler32)); }

static inline uint8_t lo(uint8_t b) { return (uint8_t)((uint8_t)(b - 'A') <= 25 ? (b | 32u) : b); }
static inline int ci_eq(const uint8_t *a, const uint8_t *b, size_t n) {
  for (size_t i = 0; i < n; i++) if (lo(a[i]) != lo(b[i])) return 0;
  return 1;
}

ptrdiff_t pw_simd_find(const uint8_t *h, size_t hn, const uint8_t *nd, size_t nn, int ci) {
  if (!nn) return 0;
  if (nn > hn || !h || !nd) return -1;
  if (!ci) { const uint8_t *p = memmem(h, hn, nd, nn); return p ? (ptrdiff_t)(p - h) : -1; }
  size_t loff = nn - 1, lim = hn - nn + 1, i = 0;
  uint8_t f = lo(nd[0]), l = lo(nd[loff]);
  uint8_t fm = (f >= 'a' && f <= 'z') ? 32u : 0u, lm = (l >= 'a' && l <= 'z') ? 32u : 0u;
#if defined(__aarch64__)
  if (lim >= 16) {
    uint8x16_t vf = vdupq_n_u8(f), vl = vdupq_n_u8(l), vfm = vdupq_n_u8(fm), vlm = vdupq_n_u8(lm);
    for (size_t sl = lim - 16; i <= sl; i += 16) {
      uint8x16_t eq = vandq_u8(vceqq_u8(vorrq_u8(vld1q_u8(h + i), vfm), vf), vceqq_u8(vorrq_u8(vld1q_u8(h + i + loff), vlm), vl));
      if (vmaxvq_u8(eq)) {
        uint64_t m = vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(eq), 4)), 0) & 0x1111111111111111ULL;
        while (m) {
          size_t pos = i + ((size_t)__builtin_ctzll(m) >> 2);
          if (nn <= 2 || ci_eq(h + pos + 1, nd + 1, nn - 2)) return (ptrdiff_t)pos;
          m &= m - 1;
        }
      }
    }
  }
#endif
  for (; i < lim; i++) if ((h[i] | fm) == f && (h[i + loff] | lm) == l && (nn <= 2 || ci_eq(h + i + 1, nd + 1, nn - 2))) return (ptrdiff_t)i;
  return -1;
}
