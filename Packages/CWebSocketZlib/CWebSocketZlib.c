#include "CWebSocketZlib.h"
#include <limits.h>
#include <string.h>
struct PWWSInflater { z_stream s; void *ctx; PWWSAlloc alloc; PWWSFree free_fn; };
typedef union { max_align_t a; size_t bytes; } PWWSAllocHdr;
static voidpf alloc_blk(voidpf op, uInt n, uInt sz) {
  PWWSInflater *o = op;
  if (sz && n > SIZE_MAX / sz) return NULL;
  size_t b = (size_t)n * sz;
  if (b > SIZE_MAX - sizeof(PWWSAllocHdr)) return NULL;
  b += sizeof(PWWSAllocHdr);
  PWWSAllocHdr *h = o->alloc(o->ctx, b);
  if (!h) return NULL;
  h->bytes = b;
  return h + 1;
}
static void free_blk(voidpf op, voidpf p) {
  if (!p) return;
  PWWSInflater *o = op;
  PWWSAllocHdr *h = (PWWSAllocHdr *)p - 1;
  o->free_fn(o->ctx, h, h->bytes);
}
PWWSInflater *pwws_create(int bits, void *ctx, PWWSAlloc alloc, PWWSFree free_fn, int *st) {
  if (!st) return NULL;
  *st = Z_STREAM_ERROR;
  if (bits < 8 || bits > 15 || !alloc || !free_fn) return NULL;
  PWWSInflater *o = alloc(ctx, sizeof(*o));
  if (!o) { *st = Z_MEM_ERROR; return NULL; }
  memset(o, 0, sizeof(*o));
  o->ctx = ctx; o->alloc = alloc; o->free_fn = free_fn;
  o->s.zalloc = alloc_blk; o->s.zfree = free_blk; o->s.opaque = o;
  *st = inflateInit2_(&o->s, -bits, ZLIB_VERSION, sizeof(z_stream));
  if (*st != Z_OK) { free_fn(ctx, o, sizeof(*o)); return NULL; }
  return o;
}
int pwws_inflate(PWWSInflater *o, const uint8_t *in, size_t n, size_t *rd, uint8_t *out, size_t cap, size_t *wr) {
  if (!rd || !wr) return Z_STREAM_ERROR;
  *rd = 0; *wr = 0;
  if (!o || n > UINT_MAX || cap > UINT_MAX || (n && !in) || !out || !cap) return Z_STREAM_ERROR;
  o->s.next_in = (Bytef *)in; o->s.avail_in = (uInt)n;
  o->s.next_out = out; o->s.avail_out = (uInt)cap;
  int st = inflate(&o->s, Z_BLOCK);
  *rd = n - o->s.avail_in; *wr = cap - o->s.avail_out;
  o->s.next_in = NULL; o->s.avail_in = 0;
  o->s.next_out = NULL; o->s.avail_out = 0;
  return st;
}
int pwws_get_dictionary(PWWSInflater *o, uint8_t *out, size_t cap, size_t *n) {
  if (!o || !out || !n || cap < 32768) return Z_STREAM_ERROR;
  uInt len = 0;
  int st = inflateGetDictionary(&o->s, out, &len);
  *n = len;
  return st;
}
int pwws_at_block_boundary(const PWWSInflater *o) { return o && (o->s.data_type & 128) != 0; }
int pwws_reset(PWWSInflater *o) { return o ? inflateReset(&o->s) : Z_STREAM_ERROR; }
int pwws_set_dictionary(PWWSInflater *o, const uint8_t *d, size_t n) {
  if (!o || n > 32768 || (n && !d)) return Z_STREAM_ERROR;
  return inflateSetDictionary(&o->s, d, (uInt)n);
}
void pwws_destroy(PWWSInflater *o) {
  if (!o) return;
  inflateEnd(&o->s);
  o->free_fn(o->ctx, o, sizeof(*o));
}
