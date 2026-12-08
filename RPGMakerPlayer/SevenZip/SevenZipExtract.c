/* SevenZipExtract.c -- streaming 7z extraction (see SevenZipExtract.h).
 *
 * How it works, in one paragraph: SzArEx_Open reads only the
 * archive header (file list, folder table, CRCs). For each folder
 * (solid block) the packed bytes are decoded in 1 MB chunks by the
 * SDK's decoders, the BCJ/Delta filter (if any) is applied to each
 * chunk with its streaming state, and the chunk is sliced into the
 * folder's files as the bytes flow past -- file boundaries are
 * known up front from UnpackPositions, so no temp file and no
 * whole-block buffer is ever needed. Per-file CRC32 is verified
 * as the bytes are written.
 *
 * Memory bound: one 1 MB output chunk + one 256 KB input lookahead
 * + the codec's dictionary (sized by the archive's own properties,
 * typically 8-64 MB) + the PPMd model (sized by the archive, if
 * PPMd is used). Nothing scales with the archive size.
 */
#include "Precomp.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <limits.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <errno.h>

#include "7z.h"
#include "7zCrc.h"
#include "7zFile.h"
#include "7zAlloc.h"
#include "Bra.h"
#include "Delta.h"
#include "LzmaDec.h"
#include "Lzma2Dec.h"
#include "Ppmd7.h"

#include "SevenZipExtract.h"

/* ------------------------------------------------------------------ */
/* Method IDs (packed big-endian from the ID bytes, as the SDK does). */
/* ------------------------------------------------------------------ */
#define M_COPY   0
#define M_LZMA2  0x21
#define M_LZMA   0x30101
#define M_PPMD   0x30401
#define M_DELTA  3
#define M_BCJ    0x3030103
#define M_BCJ2   0x303011B
#define M_AES    0x06F10701
#define M_BZIP2  0x040202
#define M_ZSTD   0x040501

#define CHUNK_OUT (1u << 20)   /* 1 MB decoded-output chunks */
#define CHUNK_IN  (1u << 18)   /* 256 KB input lookahead, as in SzDecodeLzma */
#define SPACE_MARGIN (512ULL * 1024ULL * 1024ULL)  /* keep 512 MB free, as in ZipExtractor */

static ISzAlloc g_alloc = { SzAlloc, SzFree };
static ISzAlloc g_allocTemp = { SzAllocTemp, SzFreeTemp };

/* ------------------------------------------------------------------ */
/* Errors                                                              */
/* ------------------------------------------------------------------ */
typedef struct {
  int code;
  char msg[512];
} Sz7Err;

static void errSet(Sz7Err *e, int code, const char *fmt, ...) {
  va_list ap;
  e->code = code;
  va_start(ap, fmt);
  vsnprintf(e->msg, sizeof(e->msg), fmt, ap);
  va_end(ap);
}

/* ------------------------------------------------------------------ */
static size_t utf16ToUtf8(const UInt16 *src, size_t len, char *dst, size_t dstCap) {
  size_t o = 0;
  size_t i;
  if (dstCap == 0) return (size_t)-1;
  for (i = 0; i < len; i++) {
    unsigned cp = src[i];
    if (cp >= 0xD800 && cp <= 0xDBFF && i + 1 < len) {
      unsigned lo = src[i + 1];
      if (lo >= 0xDC00 && lo <= 0xDFFF) {
        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
        i++;
      } else {
        cp = '?';
      }
    } else if (cp >= 0xD800 && cp <= 0xDFFF) {
      cp = '?';
    }
    /* Encode cp as UTF-8. Keep room for the NUL; overflow is an error. */
    if (cp < 0x80) {
      if (o + 1 >= dstCap) return (size_t)-1;
      dst[o++] = (char)cp;
    } else if (cp < 0x800) {
      if (o + 2 >= dstCap) return (size_t)-1;
      dst[o++] = (char)(0xC0 | (cp >> 6));
      dst[o++] = (char)(0x80 | (cp & 0x3F));
    } else if (cp < 0x10000) {
      if (o + 3 >= dstCap) return (size_t)-1;
      dst[o++] = (char)(0xE0 | (cp >> 12));
      dst[o++] = (char)(0x80 | ((cp >> 6) & 0x3F));
      dst[o++] = (char)(0x80 | (cp & 0x3F));
    } else {
      if (o + 4 >= dstCap) return (size_t)-1;
      dst[o++] = (char)(0xF0 | (cp >> 18));
      dst[o++] = (char)(0x80 | ((cp >> 12) & 0x3F));
      dst[o++] = (char)(0x80 | ((cp >> 6) & 0x3F));
      dst[o++] = (char)(0x80 | (cp & 0x3F));
    }
  }
  dst[o] = '\0';
  return o;
}

/* ------------------------------------------------------------------ */
static int mkdirP(const char *path) {
  char tmp[PATH_MAX];
  size_t len = strlen(path);
  size_t i;
  if (len == 0 || len >= sizeof(tmp)) return -1;
  memcpy(tmp, path, len + 1);
  for (i = 1; i <= len; i++) {
    if (tmp[i] == '/' || tmp[i] == '\0') {
      char save = tmp[i];
      tmp[i] = '\0';
      if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return -1;
      tmp[i] = save;
    }
  }
  return 0;
}

static void formatBytes(UInt64 bytes, char *out, size_t outCap) {
  double gb = (double)bytes / 1000000000.0;
  double mb = (double)bytes / 1000000.0;
  if (gb >= 1.0) snprintf(out, outCap, "%.1f GB", gb);
  else if (mb >= 1.0) snprintf(out, outCap, "%.0f MB", mb);
  else snprintf(out, outCap, "%llu bytes", (unsigned long long)bytes);
}

/* ------------------------------------------------------------------ */
/* The slicer: decoded bytes flow in, files come out.                  */
/* ------------------------------------------------------------------ */
typedef struct {
  const CSzArEx *db;
  char destDir[PATH_MAX];

  /* Current folder's file range [firstFile, lastFile). */
  UInt32 firstFile, lastFile;
  UInt32 curFolder;        /* folder index being decoded */
  UInt32 curFile;          /* file being filled (or next to start) */
  UInt32 curIndex;         /* file index being filled (curFile was already
    advanced past it when the file finishes -- the CRC and the
    directory check must use this, not curFile) */
  UInt64 fileRemaining;    /* stream bytes left in curFile */
  UInt64 fileSize;         /* curFile's full stream size */
  FILE *out;               /* open output for curFile, or NULL */
  UInt32 crc;              /* running CRC of curFile's written bytes */
  int writing;             /* False when curFile is skipped (symlink / junk) */
  int fileOpen;            /* True once curFile has been started */
  char curName[PATH_MAX];  /* curFile's UTF-8 name (for progress/errors) */

  /* Filter state, applied to each decoded chunk before slicing. */
  int filterKind;          /* 0 none, 1 BCJ-x86, 2 Delta */
  UInt32 bcjState;
  UInt64 bcjPos;
  Byte deltaState[DELTA_STATE_SIZE];
  unsigned deltaVal;

  /* One heap chunk buffer, shared by the decoders (a 1 MB stack
   * array would overflow the small stack of a Swift Task thread). */
  Byte *chunkBuf;

  UInt64 filesDone, filesTotal;
  Sz7ProgressFn progress;
  void *progressCtx;
  Sz7Err *err;
} Sz7Sink;

/* Decide what to do with one archive entry: write it, create it as
 * a directory / empty file, or skip its bytes entirely. Returns
 * False (with err set) only for a path that tries to escape the
 * destination -- the same rule as the ZIP path. */
static int sinkPrepareFile(Sz7Sink *s, UInt32 fileIndex) {
  const CSzArEx *db = s->db;
  UInt16 *name16 = NULL;
  size_t nameLen;
  char name[PATH_MAX];
  size_t nameBytes;
  int isDir;
  UInt64 size;
  int i;

  nameLen = SzArEx_GetFileNameUtf16(db, fileIndex, NULL);
  name16 = (UInt16 *)malloc((nameLen + 1) * sizeof(UInt16));
  if (!name16) { errSet(s->err, SZ7_ERR_MEM, "Out of memory reading a file name."); return 0; }
  SzArEx_GetFileNameUtf16(db, fileIndex, name16);
  nameBytes = utf16ToUtf8(name16, nameLen, name, sizeof(name));
  free(name16);
  if (nameBytes == (size_t)-1) {
    errSet(s->err, SZ7_ERR_CORRUPT, "A file name in the 7z archive is too long to unpack.");
    return 0;
  }
  s->curIndex = fileIndex;

  /* 7z paths use '/'; Windows-made archives may use '\'. */
  for (i = 0; name[i]; i++) if (name[i] == '\\') name[i] = '/';
  while (name[0] == '.' && name[1] == '/') memmove(name, name + 2, strlen(name + 2) + 1);

  s->curName[0] = '\0';
  strncpy(s->curName, name, sizeof(s->curName) - 1);
  s->curName[sizeof(s->curName) - 1] = '\0';

  isDir = SzArEx_IsDir(db, fileIndex);
  size = SzArEx_GetFileSize(db, fileIndex);
  s->fileSize = size;
  s->fileRemaining = size;
  s->crc = CRC_INIT_VAL;
  s->out = NULL;
  s->writing = 1;
  s->fileOpen = 1;

  /* Path safety: no absolute paths, no ".." component. */
  if (name[0] == '/' || name[0] == '\0') {
    errSet(s->err, SZ7_ERR_CORRUPT, "The 7z archive has an entry that tries to escape the game folder: '%s'", name);
    return 0;
  }
  {
    const char *p = name;
    while (*p) {
      const char *slash = strchr(p, '/');
      size_t compLen = slash ? (size_t)(slash - p) : strlen(p);
      if (compLen == 2 && p[0] == '.' && p[1] == '.') {
        errSet(s->err, SZ7_ERR_CORRUPT, "The 7z archive has an entry that tries to escape the game folder: '%s'", name);
        return 0;
      }
      if (!slash) break;
      p = slash + 1;
    }
  }

  /* Junk entries: never written, but their bytes are still consumed. */
  if (strncmp(name, "__MACOSX/", 9) == 0) s->writing = 0;
  {
    const char *base = strrchr(name, '/');
    base = base ? base + 1 : name;
    if (strcmp(base, ".DS_Store") == 0) s->writing = 0;
  }
  /* Symlinks (Unix mode 0120000 in the high bits) are never followed. */
  if (SzBitWithVals_Check(&db->Attribs, fileIndex)) {
    UInt32 attr = db->Attribs.Vals[fileIndex];
    if (((attr >> 16) & 0xF000) == 0xA000) s->writing = 0;
  }

  if (isDir) {
    char dirPath[PATH_MAX];
    if (s->writing) {
      if (snprintf(dirPath, sizeof(dirPath), "%s/%s", s->destDir, name) >= (int)sizeof(dirPath)) {
        errSet(s->err, SZ7_ERR_CORRUPT, "A path in the 7z archive is too long: '%s'", name);
        return 0;
      }
      if (mkdirP(dirPath) != 0) {
        errSet(s->err, SZ7_ERR_IO, "Couldn't create the folder '%s' (%s)", name, strerror(errno));
        return 0;
      }
    }
    s->fileRemaining = 0;
    return 1;
  }

  if (size == 0) {
    /* Empty file: create it now (or skip it). No stream bytes. */
    if (s->writing) {
      char filePath[PATH_MAX];
      char *slash;
      if (snprintf(filePath, sizeof(filePath), "%s/%s", s->destDir, name) >= (int)sizeof(filePath)) {
        errSet(s->err, SZ7_ERR_CORRUPT, "A path in the 7z archive is too long: '%s'", name);
        return 0;
      }
      slash = strrchr(filePath, '/');
      if (slash) { *slash = '\0'; mkdirP(filePath); *slash = '/'; }
      FILE *f = fopen(filePath, "wb");
      if (!f) {
        errSet(s->err, SZ7_ERR_IO, "Couldn't create '%s' (%s)", name, strerror(errno));
        return 0;
      }
      fclose(f);
    }
    s->fileRemaining = 0;
    return 1;
  }

  /* A real file with data: open it for writing (or skip mode). */
  if (s->writing) {
    char filePath[PATH_MAX];
    char *slash;
    if (snprintf(filePath, sizeof(filePath), "%s/%s", s->destDir, name) >= (int)sizeof(filePath)) {
      errSet(s->err, SZ7_ERR_CORRUPT, "A path in the 7z archive is too long: '%s'", name);
      return 0;
    }
    slash = strrchr(filePath, '/');
    if (slash) { *slash = '\0'; mkdirP(filePath); *slash = '/'; }
    s->out = fopen(filePath, "wb");
    if (!s->out) {
      errSet(s->err, SZ7_ERR_IO, "Couldn't create '%s' (%s)", name, strerror(errno));
      return 0;
    }
  }
  return 1;
}

/* Close the current file, verify its CRC, report progress.
 * Directories don't count toward filesDone (filesTotal excludes them). */
static int sinkFinishFile(Sz7Sink *s) {
  const CSzArEx *db = s->db;
  UInt32 idx = s->curIndex;
  int isDir = SzArEx_IsDir(db, idx);
  if (s->out) { fclose(s->out); s->out = NULL; }
  if (s->writing && !isDir && SzBitWithVals_Check(&db->CRCs, idx)) {
    UInt32 digest = CRC_GET_DIGEST(s->crc);
    if (digest != db->CRCs.Vals[idx]) {
      errSet(s->err, SZ7_ERR_CORRUPT, "'%s' failed its checksum", s->curName);
      return 0;
    }
  }
  if (!isDir) {
    s->filesDone++;
    if (s->progress) s->progress(s->curName, s->filesDone, s->filesTotal, s->progressCtx);
  }
  s->fileOpen = 0;
  return 1;
}

/* Advance to the next file in the folder range, creating
 * directories and empty files as they come. Returns 1 when a data
 * file is open and ready for bytes, 0 when the range is exhausted,
 * and -1 on error (err set). */
static int sinkAdvance(Sz7Sink *s) {
  while (s->curFile < s->lastFile) {
    UInt32 idx = s->curFile;
    UInt32 folderOfFile = s->db->FileToFolder[idx];
    /* Streamless files (directories, empty files, entries with no
     * stream) are handled without consuming bytes. */
    if (folderOfFile == (UInt32)-1 || SzArEx_IsDir(s->db, idx)) {
      if (!sinkPrepareFile(s, idx)) return -1;
      s->curFile++;
      if (!sinkFinishFile(s)) return -1;
      continue;
    }
    if (folderOfFile != s->curFolder) {
      errSet(s->err, SZ7_ERR_CORRUPT, "The 7z archive's file list doesn't match its folders.");
      return -1;
    }
    if (!sinkPrepareFile(s, idx)) return -1;
    s->curFile++;
    if (s->fileRemaining == 0) {
      /* Empty file: already created, report it done. */
      if (!sinkFinishFile(s)) return -1;
      continue;
    }
    return 1;
  }
  return 0;
}

/* Feed decoded (already filtered) bytes into the slicer. */
static int sinkFeed(Sz7Sink *s, const Byte *data, size_t size) {
  while (size > 0) {
    int adv;
    size_t take;
    if (!s->fileOpen) {
      adv = sinkAdvance(s);
      if (adv < 0) return 0;
      if (adv == 0) {
        errSet(s->err, SZ7_ERR_CORRUPT, "The 7z archive has more decoded data than its file list accounts for.");
        return 0;
      }
    }
    take = size < (size_t)s->fileRemaining ? size : (size_t)s->fileRemaining;
    if (s->writing && s->out) {
      if (fwrite(data, 1, take, s->out) != take) {
        errSet(s->err, SZ7_ERR_IO, "Couldn't write '%s' (%s)", s->curName, strerror(errno));
        return 0;
      }
    }
    if (s->writing) s->crc = CrcUpdate(s->crc, data, take);
    data += take;
    size -= take;
    s->fileRemaining -= take;
    if (s->fileRemaining == 0) {
      if (!sinkFinishFile(s)) return 0;
    }
  }
  return 1;
}

/* After a folder's bytes are exhausted, finish any trailing
 * directories / empty files in its range. Errors if a data file
 * was left unfilled (the archive is short). */
static int sinkDrainFolder(Sz7Sink *s) {
  int adv;
  if (s->fileOpen && s->fileRemaining > 0) {
    errSet(s->err, SZ7_ERR_CORRUPT, "The 7z archive ends before '%s' is complete.", s->curName);
    return 0;
  }
  for (;;) {
    adv = sinkAdvance(s);
    if (adv < 0) return 0;
    if (adv == 0) return 1;
    /* A data file with bytes still to come means the folder's
     * decoded size doesn't cover its files. */
    errSet(s->err, SZ7_ERR_CORRUPT, "The 7z archive ends before '%s' is complete.", s->curName);
    return 0;
  }
}

/* Apply the folder's filter to one decoded chunk, in place. */
static void sinkFilter(Sz7Sink *s, Byte *data, size_t size) {
  if (s->filterKind == 1) {
    z7_BranchConvSt_X86_Dec(data, size, (UInt32)s->bcjPos, &s->bcjState);
    s->bcjPos += size;
  } else if (s->filterKind == 2) {
    Delta_Decode(s->deltaState, s->deltaVal, data, size);
  }
}

/* ------------------------------------------------------------------ */
/* Main-method decoders: each reads inSize packed bytes from the     */
/* look stream and feeds outSize decoded bytes through the sink.     */
/* The per-file CRC is the integrity backstop, so a stream that is  */
/* fully consumed and fully produced is accepted even when the     */
/* codec never reports an end marker (some LZMA streams have none). */
/* ------------------------------------------------------------------ */
static SRes decodeCopy(UInt64 inSize, ILookInStreamPtr inStream, Sz7Sink *sink, UInt64 outSize) {
  Byte *buf = sink->chunkBuf;
  UInt64 produced = 0;
  if (!buf) return SZ_ERROR_MEM;
  if (inSize != outSize) return SZ_ERROR_DATA;
  while (inSize > 0) {
    const void *inBuf = NULL;
    size_t look = CHUNK_IN;
    SRes res;
    size_t take;
    if ((UInt64)look > inSize) look = (size_t)inSize;
    res = ILookInStream_Look(inStream, &inBuf, &look);
    if (res != SZ_OK) return res;
    if (look == 0) return SZ_ERROR_INPUT_EOF;
    take = look;
    if (take > CHUNK_OUT) take = CHUNK_OUT;
    memcpy(buf, inBuf, take);
    sinkFilter(sink, buf, take);
    if (!sinkFeed(sink, buf, take)) return SZ_ERROR_FAIL;
    produced += take;
    inSize -= take;
    res = ILookInStream_Skip(inStream, take);
    if (res != SZ_OK) return res;
  }
  return produced == outSize ? SZ_OK : SZ_ERROR_DATA;
}

static SRes decodeLzma(const Byte *props, unsigned propsSize, UInt64 inSize,
                       ILookInStreamPtr inStream, Sz7Sink *sink, UInt64 outSize) {
  CLzmaDec st;
  SRes res = SZ_OK;
  Byte *outBuf = sink->chunkBuf;
  UInt64 produced = 0;
  if (!outBuf) return SZ_ERROR_MEM;
  LzmaDec_CONSTRUCT(&st);
  res = LzmaDec_Allocate(&st, props, propsSize, &g_alloc);
  if (res != SZ_OK) return res;
  LzmaDec_Init(&st);
  for (;;) {
    const void *inBuf = NULL;
    size_t look = CHUNK_IN;
    SizeT inProcessed;
    SizeT destLen;
    ELzmaStatus status;
    SizeT dicPosBefore;
    /* The SDK's whole-buffer decoder passes LZMA_FINISH_END because
     * its output limit IS the end of the stream. Here a 1 MB chunk
     * is not the end: FINISH_END would make the decoder demand the
     * end marker after every chunk and fail with SZ_ERROR_DATA.
     * Only the final chunk (the one that produces the last bytes)
     * uses FINISH_END. */
    int isFinal = (outSize - produced) <= (UInt64)CHUNK_OUT;
    ELzmaFinishMode finishMode = isFinal ? LZMA_FINISH_END : LZMA_FINISH_ANY;
    if (produced == outSize && inSize == 0) break;
    if ((UInt64)look > inSize) look = (size_t)inSize;
    res = ILookInStream_Look(inStream, &inBuf, &look);
    if (res != SZ_OK) break;
    inProcessed = (SizeT)look;
    destLen = CHUNK_OUT;
    if ((UInt64)destLen > outSize - produced) destLen = (SizeT)(outSize - produced);
    dicPosBefore = st.dicPos;
    res = LzmaDec_DecodeToBuf(&st, outBuf, &destLen, (const Byte *)inBuf, &inProcessed,
                              finishMode, &status);
    inSize -= inProcessed;
    if (res != SZ_OK) break;
    if (destLen > 0) {
      produced += destLen;
      sinkFilter(sink, outBuf, destLen);
      if (!sinkFeed(sink, outBuf, destLen)) { res = SZ_ERROR_FAIL; break; }
    }
    if (status == LZMA_STATUS_FINISHED_WITH_MARK) {
      if (produced != outSize || inSize != 0) res = SZ_ERROR_DATA;
      break;
    }
    if (produced == outSize && inSize == 0) break;
    if (inProcessed == 0 && destLen == 0 && st.dicPos == dicPosBefore) {
      res = SZ_ERROR_DATA;
      break;
    }
    res = ILookInStream_Skip(inStream, inProcessed);
    if (res != SZ_OK) break;
  }
  LzmaDec_Free(&st, &g_alloc);
  return res;
}

static SRes decodeLzma2(const Byte *props, unsigned propsSize, UInt64 inSize,
                        ILookInStreamPtr inStream, Sz7Sink *sink, UInt64 outSize) {
  CLzma2Dec st;
  SRes res = SZ_OK;
  Byte *outBuf = sink->chunkBuf;
  UInt64 produced = 0;
  if (!outBuf) return SZ_ERROR_MEM;
  if (propsSize != 1) return SZ_ERROR_DATA;
  Lzma2Dec_CONSTRUCT(&st);
  /* Lzma2Dec_Allocate derives the LZMA properties from the LZMA2
   * byte and allocates probabilities + dictionary. */
  res = Lzma2Dec_Allocate(&st, props[0], &g_alloc);
  if (res != SZ_OK) return res;
  Lzma2Dec_Init(&st);
  for (;;) {
    const void *inBuf = NULL;
    size_t look = CHUNK_IN;
    SizeT inProcessed;
    SizeT destLen;
    ELzmaStatus status;
    SizeT dicPosBefore;
    /* FINISH_END only on the final chunk: see decodeLzma. */
    int isFinal = (outSize - produced) <= (UInt64)CHUNK_OUT;
    ELzmaFinishMode finishMode = isFinal ? LZMA_FINISH_END : LZMA_FINISH_ANY;
    if (produced == outSize && inSize == 0) break;
    if ((UInt64)look > inSize) look = (size_t)inSize;
    res = ILookInStream_Look(inStream, &inBuf, &look);
    if (res != SZ_OK) break;
    inProcessed = (SizeT)look;
    destLen = CHUNK_OUT;
    if ((UInt64)destLen > outSize - produced) destLen = (SizeT)(outSize - produced);
    dicPosBefore = st.decoder.dicPos;
    res = Lzma2Dec_DecodeToBuf(&st, outBuf, &destLen, (const Byte *)inBuf, &inProcessed,
                               finishMode, &status);
    inSize -= inProcessed;
    if (res != SZ_OK) break;
    if (destLen > 0) {
      produced += destLen;
      sinkFilter(sink, outBuf, destLen);
      if (!sinkFeed(sink, outBuf, destLen)) { res = SZ_ERROR_FAIL; break; }
    }
    if (status == LZMA_STATUS_FINISHED_WITH_MARK) {
      if (produced != outSize || inSize != 0) res = SZ_ERROR_DATA;
      break;
    }
    if (produced == outSize && inSize == 0) break;
    if (inProcessed == 0 && destLen == 0 && st.decoder.dicPos == dicPosBefore) {
      res = SZ_ERROR_DATA;
      break;
    }
    res = ILookInStream_Skip(inStream, inProcessed);
    if (res != SZ_OK) break;
  }
  Lzma2Dec_Free(&st, &g_alloc);
  return res;
}

/* PPMd input adapter: feeds the range decoder from the look stream,
 * exactly as the SDK's SzDecodePpmd does (same 32 MB lookahead). */
typedef struct {
  IByteIn vt;
  const Byte *cur;
  const Byte *end;
  const Byte *begin;
  UInt64 processed;
  BoolInt extra;
  SRes res;
  ILookInStreamPtr inStream;
} PpmdIn;

static Byte ppmdReadByte(IByteInPtr pp) {
  Z7_CONTAINER_FROM_VTBL_TO_DECL_VAR_pp_vt_p(PpmdIn)
  if (p->cur != p->end) return *p->cur++;
  if (p->res == SZ_OK) {
    size_t size = (size_t)(p->cur - p->begin);
    p->processed += size;
    p->res = ILookInStream_Skip(p->inStream, size);
    size = (1 << 25);
    p->res = ILookInStream_Look(p->inStream, (const void **)&p->begin, &size);
    p->cur = p->begin;
    p->end = p->begin + size;
    if (size != 0) return *p->cur++;
  }
  p->extra = True;
  return 0;
}

static SRes decodePpmd(const Byte *props, unsigned propsSize, UInt64 inSize,
                       ILookInStreamPtr inStream, Sz7Sink *sink, UInt64 outSize) {
  CPpmd7 ppmd;
  PpmdIn s;
  SRes res = SZ_OK;
  Byte *outBuf = sink->chunkBuf;
  size_t outPos = 0;
  UInt64 produced = 0;
  if (!outBuf) return SZ_ERROR_MEM;

  s.vt.Read = ppmdReadByte;
  s.inStream = inStream;
  s.begin = s.end = s.cur = NULL;
  s.extra = False;
  s.res = SZ_OK;
  s.processed = 0;

  if (propsSize != 5) return SZ_ERROR_UNSUPPORTED;
  {
    unsigned order = props[0];
    UInt32 memSize = GetUi32(props + 1);
    if (order < PPMD7_MIN_ORDER || order > PPMD7_MAX_ORDER ||
        memSize < PPMD7_MIN_MEM_SIZE || memSize > PPMD7_MAX_MEM_SIZE)
      return SZ_ERROR_UNSUPPORTED;
    Ppmd7_Construct(&ppmd);
    if (!Ppmd7_Alloc(&ppmd, memSize, &g_alloc)) return SZ_ERROR_MEM;
    Ppmd7_Init(&ppmd, order);
  }
  ppmd.rc.dec.Stream = &s.vt;
  if (!Ppmd7z_RangeDec_Init(&ppmd.rc.dec)) {
    res = SZ_ERROR_DATA;
  } else if (!s.extra) {
    /* Same symbol loop as the SDK's SzDecodePpmd, only the output
     * goes through a 1 MB chunk buffer instead of one big buffer. */
    for (produced = 0; produced < outSize; produced++) {
      int sym = Ppmd7z_DecodeSymbol(&ppmd);
      if (s.extra || sym < 0) break;
      outBuf[outPos++] = (Byte)sym;
      if (outPos == CHUNK_OUT) {
        sinkFilter(sink, outBuf, outPos);
        if (!sinkFeed(sink, outBuf, outPos)) { res = SZ_ERROR_FAIL; break; }
        outPos = 0;
      }
    }
    if (res == SZ_OK && outPos > 0) {
      sinkFilter(sink, outBuf, outPos);
      if (!sinkFeed(sink, outBuf, outPos)) res = SZ_ERROR_FAIL;
      outPos = 0;
    }
    if (res == SZ_OK) {
      if (produced != outSize) res = SZ_ERROR_DATA;
      else if (!Ppmd7z_RangeDec_IsFinishedOK(&ppmd.rc.dec)) res = SZ_ERROR_DATA;
    }
  }
  if (res == SZ_OK) {
    if (s.extra) res = (s.res != SZ_OK ? s.res : SZ_ERROR_DATA);
    else if (s.processed + (size_t)(s.cur - s.begin) != inSize) res = SZ_ERROR_DATA;
  }
  Ppmd7_Free(&ppmd, &g_alloc);
  return res;
}

/* ------------------------------------------------------------------ */
/* Folder handling                                                   */
/* ------------------------------------------------------------------ */
static const char *methodName(UInt32 m) {
  switch (m) {
    case M_COPY: return "Copy (stored)";
    case M_LZMA: return "LZMA";
    case M_LZMA2: return "LZMA2";
    case M_PPMD: return "PPMd";
    case M_DELTA: return "Delta";
    case M_BCJ: return "BCJ-x86";
    case M_BCJ2: return "BCJ2";
    case M_AES: return "AES encryption";
    case M_BZIP2: return "BZip2";
    case M_ZSTD: return "Zstandard";
    default: return "an unknown compression method";
  }
}

/* Parse one folder and validate its coder chain. On success fills
 * *folder, *propsData, *unpackSizes and *packPositions. */
static int parseFolder(const CSzArEx *db, UInt32 folderIndex, CSzFolder *folder,
                       const Byte **propsData, const UInt64 **unpackSizes,
                       const UInt64 **packPositions, Sz7Err *err) {
  CSzData sd;
  SRes res;
  const Byte *data = db->db.CodersData + db->db.FoCodersOffsets[folderIndex];
  sd.Data = data;
  sd.Size = db->db.FoCodersOffsets[(size_t)folderIndex + 1] - db->db.FoCodersOffsets[folderIndex];
  res = SzGetNextFolderItem(folder, &sd);
  if (res != SZ_OK) {
    errSet(err, SZ7_ERR_CORRUPT, "The 7z archive's folder table is damaged.");
    return 0;
  }
  if (sd.Size != 0 || folder->UnpackStream != db->db.FoToMainUnpackSizeIndex[folderIndex]) {
    errSet(err, SZ7_ERR_CORRUPT, "The 7z archive's folder table is damaged.");
    return 0;
  }
  *propsData = data;
  *unpackSizes = &db->db.CoderUnpackSizes[db->db.FoToCoderUnpackSizes[folderIndex]];
  *packPositions = db->db.PackPositions + db->db.FoStartPackStreamIndex[folderIndex];

  if (folder->NumCoders < 1 || folder->NumCoders > 4) {
    errSet(err, SZ7_ERR_UNSUPPORTED, "This 7z archive uses a compression layout this player can't unpack. Re-pack it as LZMA2 and try again.");
    return 0;
  }
  /* Any AES coder anywhere in the chain means the archive is
   * password-protected -- say so, instead of "unsupported". */
  {
    UInt32 ci;
    for (ci = 0; ci < folder->NumCoders; ci++) {
      if (folder->Coders[ci].MethodID == M_AES) {
        errSet(err, SZ7_ERR_PASSWORD, "This 7z archive is password-protected. Password-protected archives aren't supported -- unpack it on your computer first, then import the folder or a plain archive.");
        return 0;
      }
    }
  }
  /* Main coder: Coders[0]. Must be a single-stream main method. */
  {
    const CSzCoderInfo *c = &folder->Coders[0];
    if (c->NumStreams != 1) goto unsupported;
    switch (c->MethodID) {
      case M_COPY: case M_LZMA: case M_LZMA2: case M_PPMD: break;
      case M_BZIP2: case M_ZSTD: case M_BCJ2:
        errSet(err, SZ7_ERR_UNSUPPORTED, "This 7z archive uses %s compression, which this player can't unpack. Re-pack it as LZMA2 and try again.", methodName(c->MethodID));
        return 0;
      default: goto unsupported;
    }
  }
  if (folder->NumCoders == 1) {
    if (folder->NumPackStreams != 1 || folder->PackStreams[0] != 0 || folder->NumBonds != 0)
      goto unsupported;
    return 1;
  }
  if (folder->NumCoders == 2) {
    const CSzCoderInfo *c = &folder->Coders[1];
    if (c->NumStreams != 1 || folder->NumPackStreams != 1 || folder->PackStreams[0] != 0 ||
        folder->NumBonds != 1 || folder->Bonds[0].InIndex != 1 || folder->Bonds[0].OutIndex != 0)
      goto unsupported;
    switch (c->MethodID) {
      case M_DELTA: case M_BCJ: break;
      default:
        errSet(err, SZ7_ERR_UNSUPPORTED, "This 7z archive uses the %s filter, which this player can't unpack. Re-pack it as LZMA2 and try again.", methodName(c->MethodID));
        return 0;
    }
    return 1;
  }
unsupported:
  errSet(err, SZ7_ERR_UNSUPPORTED, "This 7z archive uses a compression layout this player can't unpack. Re-pack it as LZMA2 and try again.");
  return 0;
}

/* Decode one folder's packed bytes through the sink. */
static int decodeFolder(const CSzArEx *db, UInt32 folderIndex, ILookInStreamPtr inStream,
                        Sz7Sink *sink, Sz7Err *err) {
  CSzFolder folder;
  const Byte *propsData;
  const UInt64 *unpackSizes;
  const UInt64 *packPositions;
  const CSzCoderInfo *mainCoder;
  UInt64 inSize, outSize;
  SRes res;

  if (!parseFolder(db, folderIndex, &folder, &propsData, &unpackSizes, &packPositions, err))
    return 0;

  mainCoder = &folder.Coders[0];
  inSize = packPositions[1] - packPositions[0];
  outSize = SzAr_GetFolderUnpackSize(&db->db, folderIndex);

  /* Filter state, fresh for each folder. */
  sink->filterKind = 0;
  sink->bcjState = Z7_BRANCH_CONV_ST_X86_STATE_INIT_VAL;
  sink->bcjPos = 0;
  if (folder.NumCoders == 2) {
    const CSzCoderInfo *f = &folder.Coders[1];
    if (f->MethodID == M_BCJ) {
      sink->filterKind = 1;
    } else if (f->MethodID == M_DELTA) {
      if (f->PropsSize != 1) {
        errSet(err, SZ7_ERR_UNSUPPORTED, "This 7z archive uses a Delta filter this player can't unpack. Re-pack it as LZMA2 and try again.");
        return 0;
      }
      sink->filterKind = 2;
      sink->deltaVal = (unsigned)(propsData[f->PropsOffset]) + 1;
      Delta_Init(sink->deltaState);
    }
  }

  sink->firstFile = db->FolderToFile[folderIndex];
  sink->lastFile = db->FolderToFile[(size_t)folderIndex + 1];
  sink->curFolder = folderIndex;
  sink->curFile = sink->firstFile;
  sink->fileOpen = 0;
  sink->fileRemaining = 0;
  sink->out = NULL;

  /* An empty folder has no packed bytes; just create its
   * directories / empty files. */
  if (outSize == 0) {
    if (inSize != 0) {
      errSet(err, SZ7_ERR_CORRUPT, "The 7z archive is damaged (a folder claims packed data but no files).");
      return 0;
    }
    return sinkDrainFolder(sink);
  }

  res = LookInStream_SeekTo(inStream, db->dataPos + packPositions[0]);
  if (res != SZ_OK) {
    errSet(err, SZ7_ERR_IO, "Couldn't read the 7z archive.");
    return 0;
  }
  switch (mainCoder->MethodID) {
    case M_COPY:
      res = decodeCopy(inSize, inStream, sink, outSize);
      break;
    case M_LZMA:
      res = decodeLzma(propsData + mainCoder->PropsOffset, mainCoder->PropsSize,
                       inSize, inStream, sink, outSize);
      break;
    case M_LZMA2:
      res = decodeLzma2(propsData + mainCoder->PropsOffset, mainCoder->PropsSize,
                        inSize, inStream, sink, outSize);
      break;
    case M_PPMD:
      res = decodePpmd(propsData + mainCoder->PropsOffset, mainCoder->PropsSize,
                       inSize, inStream, sink, outSize);
      break;
    default:
      res = SZ_ERROR_UNSUPPORTED;
      break;
  }
  if (res != SZ_OK) {
    /* sinkFeed already set a specific error (CRC, write failure,
     * bad path); keep it instead of overwriting with a generic one. */
    if (err->code == SZ7_OK) {
      if (res == SZ_ERROR_MEM) errSet(err, SZ7_ERR_MEM, "Out of memory unpacking the 7z archive.");
      else if (res == SZ_ERROR_INPUT_EOF) errSet(err, SZ7_ERR_CORRUPT, "The 7z archive is truncated.");
      else if (res == SZ_ERROR_UNSUPPORTED) errSet(err, SZ7_ERR_UNSUPPORTED, "This 7z archive uses a compression method this player can't unpack. Re-pack it as LZMA2 and try again.");
      else errSet(err, SZ7_ERR_CORRUPT, "The 7z archive is damaged (decoder error).");
    }
    if (sink->out) { fclose(sink->out); sink->out = NULL; }
    return 0;
  }
  if (!sinkDrainFolder(sink)) return 0;
  return 1;
}

/* ------------------------------------------------------------------ */
/* Entry point                                                       */
/* ------------------------------------------------------------------ */
int Sz7_Extract(const char *archivePath, const char *destDir,
                Sz7ProgressFn progress, void *progressCtx,
                char *errorBuf, size_t errorBufSize) {
  CFileInStream archiveStream;
  CLookToRead2 lookStream;
  Byte *lookBuf = NULL;  /* LookToRead2's buffer: the struct does NOT
    allocate it ("the following variables must be set outside"). */
  CSzArEx db;
  Sz7Err err;
  Sz7Sink sink;
  SRes res;
  UInt32 i;
  UInt64 totalUnpack = 0;
  UInt64 filesTotal = 0;
  int result = SZ7_ERR_CORRUPT;

  err.code = SZ7_OK;
  err.msg[0] = '\0';
  memset(&sink, 0, sizeof(sink));
  sink.err = &err;

  if (!archivePath || !destDir || !errorBuf || errorBufSize == 0)
    return SZ7_ERR_IO;
  errorBuf[0] = '\0';

  CrcGenerateTable();

  /* The 7z signature, for the "looks like 7z but won't open" case. */
  {
    FILE *probe = fopen(archivePath, "rb");
    Byte sig[6];
    if (!probe) {
      snprintf(errorBuf, errorBufSize, "Couldn't read that file.");
      return SZ7_ERR_IO;
    }
    if (fread(sig, 1, sizeof(sig), probe) != sizeof(sig) ||
        memcmp(sig, k7zSignature, k7zSignatureSize) != 0) {
      fclose(probe);
      snprintf(errorBuf, errorBufSize, "That file isn't a 7z archive.");
      return SZ7_ERR_NOT_ARCHIVE;
    }
    fclose(probe);
  }

  SzArEx_Init(&db);
  FileInStream_CreateVTable(&archiveStream);
  LookToRead2_CreateVTable(&lookStream, True);
  if (InFile_Open(&archiveStream.file, archivePath) != 0) {
    snprintf(errorBuf, errorBufSize, "Couldn't read that file.");
    return SZ7_ERR_IO;
  }
  lookBuf = (Byte *)SzAlloc(NULL, 1 << 18);
  if (!lookBuf) {
    SzFree(NULL, lookBuf);
    File_Close(&archiveStream.file);
    snprintf(errorBuf, errorBufSize, "Out of memory unpacking the 7z archive.");
    return SZ7_ERR_MEM;
  }
  lookStream.buf = lookBuf;
  lookStream.bufSize = 1 << 18;
  lookStream.realStream = &archiveStream.vt;
  LookToRead2_INIT(&lookStream);

  res = SzArEx_Open(&db, &lookStream.vt, &g_alloc, &g_allocTemp);
  if (res != SZ_OK) {
    SzFree(NULL, lookBuf);
    File_Close(&archiveStream.file);
    if (res == SZ_ERROR_NO_ARCHIVE)
      snprintf(errorBuf, errorBufSize, "That file isn't a 7z archive.");
    else
      snprintf(errorBuf, errorBufSize, "The 7z archive looks damaged and couldn't be opened. If it is password-protected with its file list encrypted, that is also unsupported -- unpack it on your computer first.");
    return res == SZ_ERROR_NO_ARCHIVE ? SZ7_ERR_NOT_ARCHIVE : SZ7_ERR_CORRUPT;
  }

  if (db.NumFiles == 0) {
    SzArEx_Free(&db, &g_alloc);
    SzFree(NULL, lookBuf);
    File_Close(&archiveStream.file);
    snprintf(errorBuf, errorBufSize, "The 7z archive is empty -- there are no files in it.");
    return SZ7_ERR_CORRUPT;
  }

  /* Pre-scan every folder for password protection / unsupported
   * methods BEFORE writing anything, so a bad archive fails fast
   * instead of half-extracting. */
  for (i = 0; i < db.db.NumFolders; i++) {
    CSzFolder folder;
    const Byte *propsData;
    const UInt64 *unpackSizes, *packPositions;
    if (!parseFolder(&db, i, &folder, &propsData, &unpackSizes, &packPositions, &err)) {
      SzArEx_Free(&db, &g_alloc);
      SzFree(NULL, lookBuf);
      File_Close(&archiveStream.file);
      snprintf(errorBuf, errorBufSize, "%s", err.msg);
      return err.code;
    }
  }

  /* Free-space guard: unpacked total + 512 MB margin, same rule as
   * the ZIP path. (No temp file is used, so nothing extra to add.) */
  for (i = 0; i < db.NumFiles; i++) {
    UInt64 sz = SzArEx_GetFileSize(&db, i);
    UInt64 sum;
    if (!SzArEx_IsDir(&db, i)) filesTotal++;
    if (__builtin_add_overflow(totalUnpack, sz, &sum)) {
      SzArEx_Free(&db, &g_alloc);
      SzFree(NULL, lookBuf);
      File_Close(&archiveStream.file);
      snprintf(errorBuf, errorBufSize, "The 7z archive's total unpacked size overflows.");
      return SZ7_ERR_CORRUPT;
    }
    totalUnpack = sum;
  }

  /* The destination must exist before statvfs can measure it. */
  if (mkdirP(destDir) != 0) {
    SzArEx_Free(&db, &g_alloc);
    SzFree(NULL, lookBuf);
    File_Close(&archiveStream.file);
    snprintf(errorBuf, errorBufSize, "Couldn't create the game folder (%s).", strerror(errno));
    return SZ7_ERR_IO;
  }
  {
    struct statvfs vfs;
    if (statvfs(destDir, &vfs) == 0) {
      UInt64 freeBytes = (UInt64)vfs.f_bavail * (UInt64)vfs.f_frsize;
      UInt64 needed = totalUnpack + SPACE_MARGIN;
      if (needed > freeBytes) {
        char needStr[32], freeStr[32], shortStr[32];
        formatBytes(totalUnpack, needStr, sizeof(needStr));
        formatBytes(freeBytes, freeStr, sizeof(freeStr));
        formatBytes(needed - freeBytes, shortStr, sizeof(shortStr));
        SzArEx_Free(&db, &g_alloc);
        SzFree(NULL, lookBuf);
        File_Close(&archiveStream.file);
        snprintf(errorBuf, errorBufSize,
                 "Not enough free space to import this game: it needs %s unpacked, but only %s is free on this iPhone. Free up %s and try again.",
                 needStr, freeStr, shortStr);
        return SZ7_ERR_NO_SPACE;
      }
    }
    /* If the volume won't tell us its free space, proceed and let
     * the write fail with its own error rather than blocking import. */
  }

  sink.db = &db;
  strncpy(sink.destDir, destDir, sizeof(sink.destDir) - 1);
  sink.destDir[sizeof(sink.destDir) - 1] = '\0';
  sink.filesTotal = filesTotal;
  sink.filesDone = 0;
  sink.progress = progress;
  sink.progressCtx = progressCtx;
  sink.chunkBuf = (Byte *)malloc(CHUNK_OUT);
  if (!sink.chunkBuf) {
    SzArEx_Free(&db, &g_alloc);
    SzFree(NULL, lookBuf);
    File_Close(&archiveStream.file);
    snprintf(errorBuf, errorBufSize, "Out of memory unpacking the 7z archive.");
    return SZ7_ERR_MEM;
  }

  for (i = 0; i < db.db.NumFolders; i++) {
    if (!decodeFolder(&db, i, &lookStream.vt, &sink, &err)) {
      result = err.code != SZ7_OK ? err.code : SZ7_ERR_CORRUPT;
      goto done;
    }
  }
  /* Files with no folder (streamless files listed outside any
   * folder range) still need creating. */
  {
    UInt32 f;
    for (f = 0; f < db.NumFiles; f++) {
      UInt32 folderOfFile = db.FileToFolder[f];
      if (folderOfFile != (UInt32)-1) continue;
      /* Already handled if it fell inside a folder's range. */
      {
        UInt32 g;
        int inside = 0;
        for (g = 0; g < db.db.NumFolders; g++) {
          if (f >= db.FolderToFile[g] && f < db.FolderToFile[g + 1]) { inside = 1; break; }
        }
        if (inside) continue;
      }
      sink.firstFile = f;
      sink.lastFile = f + 1;
      sink.curFolder = (UInt32)-1;
      sink.curFile = f;
      sink.fileOpen = 0;
      sink.fileRemaining = 0;
      sink.out = NULL;
      if (sinkAdvance(&sink) < 0) {
        result = err.code != SZ7_OK ? err.code : SZ7_ERR_CORRUPT;
        goto done;
      }
    }
  }
  result = SZ7_OK;

done:
  if (sink.out) fclose(sink.out);
  free(sink.chunkBuf);
  SzArEx_Free(&db, &g_alloc);
  SzFree(NULL, lookBuf);
  File_Close(&archiveStream.file);
  if (result != SZ7_OK) snprintf(errorBuf, errorBufSize, "%s", err.msg);
  return result;
}
