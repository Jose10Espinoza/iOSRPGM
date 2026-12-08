/* ZstdDeclib.h -- declarations for the vendored Zstandard
 * decompressor (zstddeclib.c, the single-file decompression-only
 * amalgamation generated from facebook/zstd 1.5.6).
 *
 * The declarations below are copied verbatim from zstddeclib.c
 * (which amalgamates zstd.h); they are NOT re-typed, so the struct
 * layouts and prototypes match the vendored implementation
 * exactly. Only the six functions SevenZipExtract.c needs are
 * declared here. zstddeclib.c itself is compiled as its own
 * translation unit by the Xcode project.
 *
 * ZSTD_DCtx is opaque (struct ZSTD_DCtx_s). ZSTD_inBuffer /
 * ZSTD_outBuffer are plain structs whose layout is part of zstd's
 * stable ABI.
 */
#ifndef SZ7_ZSTD_DECLIB_H
#define SZ7_ZSTD_DECLIB_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ZSTD_inBuffer_s {
  const void* src;    /**< start of input buffer */
  size_t size;        /**< size of input buffer */
  size_t pos;         /**< position where reading stopped. Will be updated. Necessarily 0 <= pos <= size */
} ZSTD_inBuffer;

typedef struct ZSTD_outBuffer_s {
  void*  dst;         /**< start of output buffer */
  size_t size;        /**< size of output buffer */
  size_t pos;         /**< position where writing stopped. Will be updated. Necessarily 0 <= pos <= size */
} ZSTD_outBuffer;

typedef struct ZSTD_DCtx_s ZSTD_DCtx;
typedef ZSTD_DCtx ZSTD_DStream;

unsigned    ZSTD_isError(size_t code);
const char* ZSTD_getErrorName(size_t code);
ZSTD_DCtx*  ZSTD_createDCtx(void);
size_t      ZSTD_freeDCtx(ZSTD_DCtx* dctx);
size_t      ZSTD_decompressStream(ZSTD_DStream* zds, ZSTD_outBuffer* output, ZSTD_inBuffer* input);
size_t      ZSTD_DCtx_setMaxWindowSize(ZSTD_DCtx* dctx, size_t maxWindowSize);

#ifdef __cplusplus
}
#endif

#endif /* SZ7_ZSTD_DECLIB_H */
