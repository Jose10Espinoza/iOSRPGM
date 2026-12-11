/* SevenZipExtract.c -- streaming 7z extraction (see SevenZipExtract.h).
 *
 * How it works, in one paragraph: SzArEx_Open reads only the
 * archive header (file list, folder table, CRCs). For each folder
 * (solid block) the packed bytes are decoded in 1 MB chunks by a
 * pull producer (one per packed stream) and the bytes flow into the
 * sink, which slices them into the folder's files as they pass --
 * file boundaries are known up front from UnpackPositions, so no
 * temp file and no whole-block buffer is ever needed. Per-file
 * CRC32 is verified as the bytes are written.
 *
 * Memory bound: one 1 MB output chunk + one 256 KB input lookahead
 * + the codec's dictionary (sized by the archive's own properties,
 * typically 8-64 MB) + the PPMd model (sized by the archive, if
 * PPMd is used). Nothing scales with the archive size. A BCJ2
 * folder decodes four packed streams in parallel (main / CALL /
 * JUMP / range-coder streams) through Bcj2Dec_Decode, so it holds
 * four look buffers and four small input chunks instead of one --
 * still bounded, still no whole-block buffer.
 *
 * Method IDs: the Zstandard ID is 0x04F71101 (bytes 04 F7 11 01),
 * as written by 7-Zip ZS and py7zr -- NOT 0x040501, which build 41
 * had and which matches no real archive. Every rejection names
 * the full coder chain (method IDs in hex, properties, human name)
 * in the error and in the debug log, so a real archive that still
 * fails can be diagnosed from the log alone.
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
#include "Bcj2.h"
#include "BZip2/bzlib.h"
#include "ZstdDeclib.h"

#include "SevenZipExtract.h"

/* ------------------------------------------------------------------ */
/* Method IDs (packed big-endian from the ID bytes, as the SDK does). */
/* Zstandard is 0x04F71101 -- verified against 7-Zip ZS 26.05, which
 * registers "4F71101 ZSTD", and py7zr (MISC_ZSTD = 04f71101).      */
/* ------------------------------------------------------------------ */
#define M_COPY    0
#define M_DELTA   3
#define M_LZMA2   0x21
#define M_LZMA    0x30101
#define M_PPMD    0x30401
#define M_BCJ     0x3030103
#define M_BCJ2    0x303011B
#define M_BCJ_PPC 0x3030205
#define M_BCJ_IA64 0x3030401
#define M_BCJ_ARM 0x3030501
#define M_BCJ_ARMT 0x3030701
#define M_BCJ_SPARC 0x3030805
#define M_BCJ_ARM64 0x3030A01
#define M_BCJ_RISCV 0x3030B01
#define M_SWAP2   0x3020302
#define M_SWAP4   0x3020304
#define M_AES     0x06F10701
#define M_AES256CBC 0x06F00181
#define M_BZIP2   0x040202
#define M_DEFLATE 0x040108
#define M_DEFLATE64 0x040109
#define M_ZSTD    0x04F71101
#define M_BROTLI  0x04F71102
#define M_LZ4     0x04F71104
#define M_LZ5     0x04F71105
#define M_LIZARD  0x04F71106

#define CHUNK_OUT (1u << 20)   /* 1 MB decoded-output chunks */
#define CHUNK_IN  (1u << 18)   /* 256 KB input lookahead, as in SzDecodeLzma */
#define BCJ2_CHUNK_MAIN (1u << 18) /* 256 KB BCJ2 main-stream chunks */
#define BCJ2_CHUNK_SUB  (1u << 16) /* 64 KB BCJ2 CALL/JUMP/RC chunks (multiple of 4) */
#define SPACE_MARGIN (512ULL * 1024ULL * 1024ULL)  /* keep 512 MB free, as in ZipExtractor */
#define ZSTD_MAX_WINDOW (64ULL << 20) /* 64 MB cap on a Zstd frame's window */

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
/* Method names + the coder-chain formatter. Every rejection names
 * the chain, so the debug log alone says which method failed.       */
/* ------------------------------------------------------------------ */
static const char *methodName(UInt64 m) {
  switch ((UInt32)m) {
    case M_COPY: return "Copy (stored)";
    case M_LZMA: return "LZMA";
    case M_LZMA2: return "LZMA2";
    case M_PPMD: return "PPMd";
    case M_DELTA: return "Delta";
    case M_BCJ: return "BCJ-x86";
    case M_BCJ2: return "BCJ2";
    case M_BCJ_PPC: return "BCJ-PPC";
    case M_BCJ_IA64: return "BCJ-IA64";
    case M_BCJ_ARM: return "BCJ-ARM";
    case M_BCJ_ARMT: return "BCJ-ARMT";
    case M_BCJ_SPARC: return "BCJ-SPARC";
    case M_BCJ_ARM64: return "BCJ-ARM64";
    case M_BCJ_RISCV: return "BCJ-RISCV";
    case M_SWAP2: return "Swap2";
    case M_SWAP4: return "Swap4";
    case M_AES: return "AES encryption (7zAES)";
    case M_AES256CBC: return "AES-256-CBC encryption";
    case M_BZIP2: return "BZip2";
    case M_DEFLATE: return "Deflate";
    case M_DEFLATE64: return "Deflate64";
    case M_ZSTD: return "Zstandard";
    case M_BROTLI: return "Brotli";
    case M_LZ4: return "LZ4";
    case M_LZ5: return "LZ5";
    case M_LIZARD: return "Lizard";
    default: return "an unknown compression method";
  }
}

/* Is this method ID a known one (i.e. methodName gives a real name)? */
static int methodKnown(UInt64 m) {
  return strcmp(methodName(m), "an unknown compression method") != 0;
}

/* Append formatted text to a bounded buffer; returns the new offset. */
static size_t bufCat(char *dst, size_t cap, size_t off, const char *fmt, ...) {
  va_list ap;
  int n;
  if (off >= cap) return off;
  va_start(ap, fmt);
  n = vsnprintf(dst + off, cap - off, fmt, ap);
  va_end(ap);
  if (n < 0) return off;
  off += (size_t)n;
  if (off > cap) off = cap;
  return off;
}

/* Render one folder's coder chain into `out`, e.g.:
 *   "LZMA2 (0x21, props=5d) + BCJ2 (0x0303011B, 4 streams) [2 coders, 4 pack streams, 1 bond]"
 * Properties are hex-dumped (up to 8 bytes) so an exotic filter
 * chain can be identified from the log alone. */
static void formatChain(const CSzFolder *folder, const Byte *propsData,
                        char *out, size_t outCap) {
  size_t o = 0;
  UInt32 ci;
  if (outCap == 0) return;
  out[0] = '\0';
  for (ci = 0; ci < folder->NumCoders; ci++) {
    const CSzCoderInfo *c = &folder->Coders[ci];
    unsigned pi;
    if (ci) o = bufCat(out, outCap, o, " + ");
    o = bufCat(out, outCap, o, "%s (0x%llX", methodName(c->MethodID),
               (unsigned long long)c->MethodID);
    if (c->NumStreams != 1)
      o = bufCat(out, outCap, o, ", %u streams", (unsigned)c->NumStreams);
    if (c->PropsSize > 0) {
      unsigned show = c->PropsSize > 8 ? 8 : c->PropsSize;
      o = bufCat(out, outCap, o, ", props=");
      for (pi = 0; pi < show; pi++)
        o = bufCat(out, outCap, o, "%02x", propsData[c->PropsOffset + pi]);
      if (c->PropsSize > 8) o = bufCat(out, outCap, o, "...");
    }
    o = bufCat(out, outCap, o, ")");
  }
  o = bufCat(out, outCap, o, " [%u coder%s, %u pack stream%s, %u bond%s]",
             (unsigned)folder->NumCoders, folder->NumCoders == 1 ? "" : "s",
             (unsigned)folder->NumPackStreams, folder->NumPackStreams == 1 ? "" : "s",
             (unsigned)folder->NumBonds, folder->NumBonds == 1 ? "" : "s");
  if (o >= outCap) out[outCap - 1] = '\0';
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

/* ------------------------------------------------------------------ */
/* Pull producers: decode one packed stream into caller buffers.
 * Each produce() call fills `out` with up to `want` bytes (or fewer
 * at the end of the stream) and reports how many it wrote in *got.
 * A call that writes 0 bytes while `remaining > 0` is a stall and
 * is reported as SZ_ERROR_DATA by every producer, so the callers
 * never spin. The stream's end is verified inside produce() when
 * the last byte is produced (end marker for LZMA/LZMA2, range
 * decoder finished for PPMd, stream end for BZip2/Zstd, exact
 * sizes for Copy) -- the same checks build 41's push decoders
 * made, only at the moment the bytes are produced.
 *
 * FINISH_END rule (LZMA/LZMA2): the end marker is demanded only
 * on the DecodeToBuf call whose destination buffer holds the
 * stream's last bytes, i.e. remaining <= the bytes left in this
 * call's output -- the same rule build 41 used with CHUNK_OUT as
 * the destination size, with `want` in its place.
 */
/* ------------------------------------------------------------------ */
typedef struct Sz7Prod Sz7Prod;
struct Sz7Prod {
  SRes (*produce)(Sz7Prod *self, Byte *out, size_t want, size_t *got);
  void (*destroy)(Sz7Prod *self);
  UInt64 remaining; /* unpacked bytes still to produce */
  UInt64 outSize;   /* total unpacked bytes */
};

/* ---------------- Copy (stored) ---------------- */
typedef struct {
  Sz7Prod base;
  ILookInStreamPtr inStream;
  UInt64 inSize; /* packed bytes left (== remaining, checked at creation) */
} Sz7CopyProd;

static SRes copyProduce(Sz7Prod *base, Byte *out, size_t want, size_t *got) {
  Sz7CopyProd *p = (Sz7CopyProd *)base;
  size_t done = 0;
  SRes res = SZ_OK;
  *got = 0;
  if (base->remaining == 0) return SZ_OK;
  if (want > (size_t)base->remaining) want = (size_t)base->remaining;
  while (done < want) {
    const void *inBuf = NULL;
    size_t look = CHUNK_IN;
    size_t take;
    if (p->inSize == 0) { res = SZ_ERROR_INPUT_EOF; break; }
    if ((UInt64)look > p->inSize) look = (size_t)p->inSize;
    res = ILookInStream_Look(p->inStream, &inBuf, &look);
    if (res != SZ_OK) break;
    if (look == 0) { res = SZ_ERROR_INPUT_EOF; break; }
    take = look;
    if (take > want - done) take = want - done;
    memcpy(out + done, inBuf, take);
    done += take;
    p->inSize -= take;
    base->remaining -= take;
    res = ILookInStream_Skip(p->inStream, take);
    if (res != SZ_OK) break;
  }
  *got = done;
  if (res == SZ_OK && done == 0 && base->remaining > 0) res = SZ_ERROR_DATA;
  if (res == SZ_OK && base->remaining == 0 && p->inSize != 0) res = SZ_ERROR_DATA;
  return res;
}

static void copyDestroy(Sz7Prod *base) { free(base); }

/* ---------------- LZMA ---------------- */
typedef struct {
  Sz7Prod base;
  CLzmaDec dec;
  ILookInStreamPtr inStream;
  UInt64 inSize;
} Sz7LzmaProd;

static SRes lzmaProduce(Sz7Prod *base, Byte *out, size_t want, size_t *got) {
  Sz7LzmaProd *p = (Sz7LzmaProd *)base;
  SRes res = SZ_OK;
  size_t done = 0;
  *got = 0;
  if (base->remaining == 0) return SZ_OK;
  if (want > (size_t)base->remaining) want = (size_t)base->remaining;
  while (done < want) {
    const void *inBuf = NULL;
    size_t look = CHUNK_IN;
    SizeT inProcessed;
    SizeT destLen;
    ELzmaStatus status;
    SizeT dicPosBefore;
    int isFinal = (base->remaining <= (UInt64)(want - done));
    ELzmaFinishMode finishMode = isFinal ? LZMA_FINISH_END : LZMA_FINISH_ANY;
    if (p->inSize == 0) { res = SZ_ERROR_INPUT_EOF; break; }
    if ((UInt64)look > p->inSize) look = (size_t)p->inSize;
    res = ILookInStream_Look(p->inStream, &inBuf, &look);
    if (res != SZ_OK) break;
    if (look == 0) { res = SZ_ERROR_INPUT_EOF; break; }
    inProcessed = (SizeT)look;
    destLen = (SizeT)(want - done);
    dicPosBefore = p->dec.dicPos;
    res = LzmaDec_DecodeToBuf(&p->dec, out + done, &destLen, (const Byte *)inBuf, &inProcessed,
                              finishMode, &status);
    p->inSize -= inProcessed;
    if (res != SZ_OK) break;
    if (destLen > 0) {
      done += destLen;
      base->remaining -= destLen;
    }
    if (status == LZMA_STATUS_FINISHED_WITH_MARK) {
      if (base->remaining != 0 || p->inSize != 0) res = SZ_ERROR_DATA;
      break;
    }
    if (base->remaining == 0) {
      if (p->inSize != 0) res = SZ_ERROR_DATA;
      break;
    }
    if (inProcessed == 0 && destLen == 0 && p->dec.dicPos == dicPosBefore) {
      res = SZ_ERROR_DATA;
      break;
    }
    res = ILookInStream_Skip(p->inStream, inProcessed);
    if (res != SZ_OK) break;
  }
  *got = done;
  if (res == SZ_OK && done == 0 && base->remaining > 0) res = SZ_ERROR_DATA;
  return res;
}

static void lzmaDestroy(Sz7Prod *base) {
  Sz7LzmaProd *p = (Sz7LzmaProd *)base;
  LzmaDec_Free(&p->dec, &g_alloc);
  free(p);
}

/* ---------------- LZMA2 ---------------- */
typedef struct {
  Sz7Prod base;
  CLzma2Dec dec;
  ILookInStreamPtr inStream;
  UInt64 inSize;
} Sz7Lzma2Prod;

static SRes lzma2Produce(Sz7Prod *base, Byte *out, size_t want, size_t *got) {
  Sz7Lzma2Prod *p = (Sz7Lzma2Prod *)base;
  SRes res = SZ_OK;
  size_t done = 0;
  *got = 0;
  if (base->remaining == 0) return SZ_OK;
  if (want > (size_t)base->remaining) want = (size_t)base->remaining;
  while (done < want) {
    const void *inBuf = NULL;
    size_t look = CHUNK_IN;
    SizeT inProcessed;
    SizeT destLen;
    ELzmaStatus status;
    SizeT dicPosBefore;
    int isFinal = (base->remaining <= (UInt64)(want - done));
    ELzmaFinishMode finishMode = isFinal ? LZMA_FINISH_END : LZMA_FINISH_ANY;
    if (p->inSize == 0) { res = SZ_ERROR_INPUT_EOF; break; }
    if ((UInt64)look > p->inSize) look = (size_t)p->inSize;
    res = ILookInStream_Look(p->inStream, &inBuf, &look);
    if (res != SZ_OK) break;
    if (look == 0) { res = SZ_ERROR_INPUT_EOF; break; }
    inProcessed = (SizeT)look;
    destLen = (SizeT)(want - done);
    dicPosBefore = p->dec.decoder.dicPos;
    res = Lzma2Dec_DecodeToBuf(&p->dec, out + done, &destLen, (const Byte *)inBuf, &inProcessed,
                               finishMode, &status);
    p->inSize -= inProcessed;
    if (res != SZ_OK) break;
    if (destLen > 0) {
      done += destLen;
      base->remaining -= destLen;
    }
    if (status == LZMA_STATUS_FINISHED_WITH_MARK) {
      if (base->remaining != 0 || p->inSize != 0) res = SZ_ERROR_DATA;
      break;
    }
    if (base->remaining == 0) {
      if (p->inSize != 0) res = SZ_ERROR_DATA;
      break;
    }
    if (inProcessed == 0 && destLen == 0 && p->dec.decoder.dicPos == dicPosBefore) {
      res = SZ_ERROR_DATA;
      break;
    }
    res = ILookInStream_Skip(p->inStream, inProcessed);
    if (res != SZ_OK) break;
  }
  *got = done;
  if (res == SZ_OK && done == 0 && base->remaining > 0) res = SZ_ERROR_DATA;
  return res;
}

static void lzma2Destroy(Sz7Prod *base) {
  Sz7Lzma2Prod *p = (Sz7Lzma2Prod *)base;
  Lzma2Dec_Free(&p->dec, &g_alloc);
  free(p);
}

/* ---------------- PPMd ---------------- */
/* Input adapter: feeds the range decoder from the look stream,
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

typedef struct {
  Sz7Prod base;
  CPpmd7 ppmd;
  PpmdIn in;
  UInt64 inSize; /* total packed bytes (for the end check) */
} Sz7PpmdProd;

static SRes ppmdProduce(Sz7Prod *base, Byte *out, size_t want, size_t *got) {
  Sz7PpmdProd *p = (Sz7PpmdProd *)base;
  SRes res = SZ_OK;
  size_t done = 0;
  *got = 0;
  if (base->remaining == 0) return SZ_OK;
  if (want > (size_t)base->remaining) want = (size_t)base->remaining;
  while (done < want) {
    int sym = Ppmd7z_DecodeSymbol(&p->ppmd);
    if (p->in.extra || sym < 0) { res = SZ_ERROR_DATA; break; }
    out[done++] = (Byte)sym;
    base->remaining--;
    if (base->remaining == 0) break;
  }
  if (res == SZ_OK && base->remaining == 0) {
    /* End checks, as in the SDK's SzDecodePpmd. */
    if (!Ppmd7z_RangeDec_IsFinishedOK(&p->ppmd.rc.dec)) res = SZ_ERROR_DATA;
    else if (p->in.extra) res = (p->in.res != SZ_OK ? p->in.res : SZ_ERROR_DATA);
    else if (p->in.processed + (size_t)(p->in.cur - p->in.begin) != p->inSize) res = SZ_ERROR_DATA;
  }
  *got = done;
  if (res == SZ_OK && done == 0 && base->remaining > 0) res = SZ_ERROR_DATA;
  return res;
}

static void ppmdDestroy(Sz7Prod *base) {
  Sz7PpmdProd *p = (Sz7PpmdProd *)base;
  Ppmd7_Free(&p->ppmd, &g_alloc);
  free(p);
}

/* ---------------- BZip2 (libbzip2 1.0.8, vendored) ---------------- */
typedef struct {
  Sz7Prod base;
  bz_stream strm;
  ILookInStreamPtr inStream;
  UInt64 inSize;
} Sz7Bzip2Prod;

static SRes bzip2Produce(Sz7Prod *base, Byte *out, size_t want, size_t *got) {
  Sz7Bzip2Prod *p = (Sz7Bzip2Prod *)base;
  SRes res = SZ_OK;
  size_t done = 0;
  *got = 0;
  if (base->remaining == 0) return SZ_OK;
  if (want > (size_t)base->remaining) want = (size_t)base->remaining;
  while (done < want) {
    int ret;
    unsigned inBefore, outBefore, inUsed, outMade;
    if (p->strm.avail_in == 0) {
      const void *inBuf = NULL;
      size_t look = CHUNK_IN;
      if (p->inSize == 0) { res = SZ_ERROR_INPUT_EOF; break; }
      if ((UInt64)look > p->inSize) look = (size_t)p->inSize;
      res = ILookInStream_Look(p->inStream, &inBuf, &look);
      if (res != SZ_OK) break;
      if (look == 0) { res = SZ_ERROR_INPUT_EOF; break; }
      p->strm.next_in = (char *)inBuf;
      p->strm.avail_in = (unsigned)look;
    }
    inBefore = p->strm.avail_in;
    outBefore = (unsigned)(want - done);
    p->strm.next_out = (char *)(out + done);
    p->strm.avail_out = outBefore;
    ret = BZ2_bzDecompress(&p->strm);
    inUsed = inBefore - p->strm.avail_in;
    outMade = outBefore - p->strm.avail_out;
    p->inSize -= inUsed;
    done += outMade;
    base->remaining -= outMade;
    if (inUsed > 0) {
      res = ILookInStream_Skip(p->inStream, inUsed);
      if (res != SZ_OK) break;
    }
    if (ret == BZ_STREAM_END) {
      if (base->remaining != 0) res = SZ_ERROR_DATA;
      break;
    } else if (ret != BZ_OK) {
      res = (ret == BZ_MEM_ERROR) ? SZ_ERROR_MEM : SZ_ERROR_DATA;
      break;
    } else if (inUsed == 0 && outMade == 0) {
      res = SZ_ERROR_DATA; /* stalled with input and output room */
      break;
    }
    if (base->remaining == 0) break;
  }
  *got = done;
  if (res == SZ_OK && done == 0 && base->remaining > 0) res = SZ_ERROR_DATA;
  return res;
}

static void bzip2Destroy(Sz7Prod *base) {
  Sz7Bzip2Prod *p = (Sz7Bzip2Prod *)base;
  BZ2_bzDecompressEnd(&p->strm);
  free(p);
}

/* ---------------- Zstandard (vendored zstddeclib.c, 1.5.6) ---------------- */
typedef struct {
  Sz7Prod base;
  ZSTD_DCtx *dctx;
  ILookInStreamPtr inStream;
  UInt64 inSize;
} Sz7ZstdProd;

static SRes zstdProduce(Sz7Prod *base, Byte *out, size_t want, size_t *got) {
  Sz7ZstdProd *p = (Sz7ZstdProd *)base;
  SRes res = SZ_OK;
  size_t done = 0;
  ZSTD_inBuffer in = { NULL, 0, 0 };
  *got = 0;
  if (base->remaining == 0) return SZ_OK;
  if (want > (size_t)base->remaining) want = (size_t)base->remaining;
  while (done < want) {
    ZSTD_outBuffer outBuf;
    size_t ret, inBefore, outBefore, inUsed, outMade;
    if (in.pos == in.size) {
      const void *inBuf = NULL;
      size_t look = CHUNK_IN;
      if (p->inSize == 0) { res = SZ_ERROR_INPUT_EOF; break; }
      if ((UInt64)look > p->inSize) look = (size_t)p->inSize;
      res = ILookInStream_Look(p->inStream, &inBuf, &look);
      if (res != SZ_OK) break;
      if (look == 0) { res = SZ_ERROR_INPUT_EOF; break; }
      in.src = inBuf; in.size = look; in.pos = 0;
    }
    outBuf.dst = out + done;
    outBuf.size = want;
    outBuf.pos = done;
    inBefore = in.pos;
    outBefore = outBuf.pos;
    ret = ZSTD_decompressStream(p->dctx, &outBuf, &in);
    if (ZSTD_isError(ret)) { res = SZ_ERROR_DATA; break; }
    inUsed = in.pos - inBefore;
    outMade = outBuf.pos - outBefore;
    p->inSize -= inUsed;
    done = outBuf.pos;
    base->remaining -= outMade;
    if (inUsed > 0) {
      res = ILookInStream_Skip(p->inStream, inUsed);
      if (res != SZ_OK) break;
    }
    if (ret == 0) {
      /* Frame finished: the folder's bytes must be complete. */
      if (base->remaining != 0) res = SZ_ERROR_DATA;
      break;
    }
    if (inUsed == 0 && outMade == 0) {
      res = SZ_ERROR_DATA; /* stalled with input and output room */
      break;
    }
    if (base->remaining == 0) break;
  }
  *got = done;
  if (res == SZ_OK && done == 0 && base->remaining > 0) res = SZ_ERROR_DATA;
  return res;
}

static void zstdDestroy(Sz7Prod *base) {
  Sz7ZstdProd *p = (Sz7ZstdProd *)base;
  ZSTD_freeDCtx(p->dctx);
  free(p);
}

/* ---------------- Producer factory ---------------- */
static Sz7Prod *makeProducer(UInt32 method, const Byte *props, unsigned propsSize,
                             ILookInStreamPtr inStream, UInt64 inSize, UInt64 outSize,
                             Sz7Err *err) {
  Sz7Prod *base = NULL;
  switch (method) {
    case M_COPY: {
      Sz7CopyProd *p = (Sz7CopyProd *)calloc(1, sizeof(*p));
      if (!p) { errSet(err, SZ7_ERR_MEM, "Out of memory unpacking the 7z archive."); return NULL; }
      if (inSize != outSize) {
        free(p);
        errSet(err, SZ7_ERR_CORRUPT, "The 7z archive is damaged (a stored folder's sizes don't match).");
        return NULL;
      }
      p->base.produce = copyProduce;
      p->base.destroy = copyDestroy;
      p->base.remaining = outSize;
      p->base.outSize = outSize;
      p->inStream = inStream;
      p->inSize = inSize;
      base = &p->base;
      break;
    }
    case M_LZMA: {
      Sz7LzmaProd *p = (Sz7LzmaProd *)calloc(1, sizeof(*p));
      SRes r;
      if (!p) { errSet(err, SZ7_ERR_MEM, "Out of memory unpacking the 7z archive."); return NULL; }
      p->base.produce = lzmaProduce;
      p->base.destroy = lzmaDestroy;
      p->base.remaining = outSize;
      p->base.outSize = outSize;
      p->inStream = inStream;
      p->inSize = inSize;
      LzmaDec_CONSTRUCT(&p->dec);
      r = LzmaDec_Allocate(&p->dec, props, propsSize, &g_alloc);
      if (r != SZ_OK) {
        free(p);
        errSet(err, r == SZ_ERROR_MEM ? SZ7_ERR_MEM : SZ7_ERR_CORRUPT,
               "The 7z archive's LZMA settings are damaged.");
        return NULL;
      }
      LzmaDec_Init(&p->dec);
      base = &p->base;
      break;
    }
    case M_LZMA2: {
      Sz7Lzma2Prod *p = (Sz7Lzma2Prod *)calloc(1, sizeof(*p));
      SRes r;
      if (!p) { errSet(err, SZ7_ERR_MEM, "Out of memory unpacking the 7z archive."); return NULL; }
      if (propsSize != 1) {
        free(p);
        errSet(err, SZ7_ERR_CORRUPT, "The 7z archive's LZMA2 settings are damaged.");
        return NULL;
      }
      p->base.produce = lzma2Produce;
      p->base.destroy = lzma2Destroy;
      p->base.remaining = outSize;
      p->base.outSize = outSize;
      p->inStream = inStream;
      p->inSize = inSize;
      Lzma2Dec_CONSTRUCT(&p->dec);
      r = Lzma2Dec_Allocate(&p->dec, props[0], &g_alloc);
      if (r != SZ_OK) {
        free(p);
        errSet(err, r == SZ_ERROR_MEM ? SZ7_ERR_MEM : SZ7_ERR_CORRUPT,
               "The 7z archive's LZMA2 settings are damaged.");
        return NULL;
      }
      Lzma2Dec_Init(&p->dec);
      base = &p->base;
      break;
    }
    case M_PPMD: {
      Sz7PpmdProd *p = (Sz7PpmdProd *)calloc(1, sizeof(*p));
      unsigned order;
      UInt32 memSize;
      if (!p) { errSet(err, SZ7_ERR_MEM, "Out of memory unpacking the 7z archive."); return NULL; }
      if (propsSize != 5) {
        free(p);
        errSet(err, SZ7_ERR_CORRUPT, "The 7z archive's PPMd settings are damaged.");
        return NULL;
      }
      order = props[0];
      memSize = GetUi32(props + 1);
      if (order < PPMD7_MIN_ORDER || order > PPMD7_MAX_ORDER ||
          memSize < PPMD7_MIN_MEM_SIZE || memSize > PPMD7_MAX_MEM_SIZE) {
        free(p);
        errSet(err, SZ7_ERR_CORRUPT, "The 7z archive's PPMd settings are damaged.");
        return NULL;
      }
      p->base.produce = ppmdProduce;
      p->base.destroy = ppmdDestroy;
      p->base.remaining = outSize;
      p->base.outSize = outSize;
      p->inSize = inSize;
      Ppmd7_Construct(&p->ppmd);
      if (!Ppmd7_Alloc(&p->ppmd, memSize, &g_alloc)) {
        free(p);
        errSet(err, SZ7_ERR_MEM, "Out of memory unpacking the 7z archive.");
        return NULL;
      }
      Ppmd7_Init(&p->ppmd, order);
      p->in.vt.Read = ppmdReadByte;
      p->in.inStream = inStream;
      p->in.begin = p->in.end = p->in.cur = NULL;
      p->in.extra = False;
      p->in.res = SZ_OK;
      p->in.processed = 0;
      p->ppmd.rc.dec.Stream = &p->in.vt;
      if (!Ppmd7z_RangeDec_Init(&p->ppmd.rc.dec)) {
        Ppmd7_Free(&p->ppmd, &g_alloc);
        free(p);
        errSet(err, SZ7_ERR_CORRUPT, "The 7z archive's PPMd stream is damaged.");
        return NULL;
      }
      base = &p->base;
      break;
    }
    case M_BZIP2: {
      Sz7Bzip2Prod *p = (Sz7Bzip2Prod *)calloc(1, sizeof(*p));
      int ret;
      if (!p) { errSet(err, SZ7_ERR_MEM, "Out of memory unpacking the 7z archive."); return NULL; }
      p->base.produce = bzip2Produce;
      p->base.destroy = bzip2Destroy;
      p->base.remaining = outSize;
      p->base.outSize = outSize;
      p->inStream = inStream;
      p->inSize = inSize;
      p->strm.bzalloc = NULL;
      p->strm.bzfree = NULL;
      p->strm.opaque = NULL;
      ret = BZ2_bzDecompressInit(&p->strm, 0, 0);
      if (ret != BZ_OK) {
        free(p);
        errSet(err, ret == BZ_MEM_ERROR ? SZ7_ERR_MEM : SZ7_ERR_CORRUPT,
               "The 7z archive's BZip2 stream couldn't be started.");
        return NULL;
      }
      base = &p->base;
      break;
    }
    case M_ZSTD: {
      Sz7ZstdProd *p = (Sz7ZstdProd *)calloc(1, sizeof(*p));
      size_t r;
      if (!p) { errSet(err, SZ7_ERR_MEM, "Out of memory unpacking the 7z archive."); return NULL; }
      p->base.produce = zstdProduce;
      p->base.destroy = zstdDestroy;
      p->base.remaining = outSize;
      p->base.outSize = outSize;
      p->inStream = inStream;
      p->inSize = inSize;
      p->dctx = ZSTD_createDCtx();
      if (!p->dctx) {
        free(p);
        errSet(err, SZ7_ERR_MEM, "Out of memory unpacking the 7z archive.");
        return NULL;
      }
      /* Cap the frame window so a hostile archive can't make the
       * decoder allocate an unbounded window (real game archives
       * use at most a few MB). */
      r = ZSTD_DCtx_setMaxWindowSize(p->dctx, (size_t)ZSTD_MAX_WINDOW);
      if (ZSTD_isError(r)) {
        ZSTD_freeDCtx(p->dctx);
        free(p);
        errSet(err, SZ7_ERR_CORRUPT, "The 7z archive's Zstandard settings are damaged.");
        return NULL;
      }
      base = &p->base;
      break;
    }
    default:
      errSet(err, SZ7_ERR_UNSUPPORTED,
             "This 7z archive uses %s compression (0x%llX), which this player can't unpack. Re-pack it as LZMA2 and try again.",
             methodName(method), (unsigned long long)method);
      return NULL;
  }
  return base;
}

static void freeProducer(Sz7Prod *p) {
  if (p) p->destroy(p);
}

/* ------------------------------------------------------------------ */
/* Folder handling                                                   */
/* ------------------------------------------------------------------ */
#define FOLDER_SINGLE 0 /* one main coder */
#define FOLDER_FILTER 1 /* main coder + Delta/BCJ-x86 filter */
#define FOLDER_BCJ2_2 2 /* main coder + BCJ2, 2-coder layout (real 7-Zip) */
#define FOLDER_BCJ2_4 3 /* three main coders + BCJ2, 4-coder layout (SDK) */
#define FOLDER_BCJ2_1 4 /* BCJ2 alone, 1-coder layout (`7z a -m0=BCJ2`) */

static int isMainMethod(UInt32 m) {
  switch (m) {
    case M_COPY: case M_LZMA: case M_LZMA2: case M_PPMD: case M_BZIP2: case M_ZSTD:
      return 1;
    default:
      return 0;
  }
}

static int isFilterMethod(UInt32 m) {
  return m == M_DELTA || m == M_BCJ;
}

/* Parse one folder and validate its coder chain. On success fills
 * *folder, *propsData, *unpackSizes and *packPositions. Every
 * rejection names the full coder chain (see formatChain), so the
 * error dialog and the debug log say which method failed. */
static int parseFolder(const CSzArEx *db, UInt32 folderIndex, CSzFolder *folder,
                       const Byte **propsData, const UInt64 **unpackSizes,
                       const UInt64 **packPositions, Sz7Err *err) {
  CSzData sd;
  SRes res;
  const Byte *data = db->db.CodersData + db->db.FoCodersOffsets[folderIndex];
  char chain[512];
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

  formatChain(folder, data, chain, sizeof(chain));

  if (folder->NumCoders < 1 || folder->NumCoders > 4) {
    errSet(err, SZ7_ERR_UNSUPPORTED, "This 7z archive uses a compression layout this player can't unpack: %s. Re-pack it as LZMA2 and try again.", chain);
    return 0;
  }
  /* Any AES coder anywhere in the chain means the archive is
   * password-protected -- say so, instead of "unsupported". */
  {
    UInt32 ci;
    for (ci = 0; ci < folder->NumCoders; ci++) {
      UInt32 m = folder->Coders[ci].MethodID;
      if (m == M_AES || m == M_AES256CBC) {
        errSet(err, SZ7_ERR_PASSWORD, "This 7z archive is password-protected (%s). Password-protected archives aren't supported -- unpack it on your computer first, then import the folder or a plain archive. [%s]", methodName(m), chain);
        return 0;
      }
    }
  }
  /* Main coder: Coders[0]. Must be a supported single-stream method --
   * except a lone BCJ2 coder, which is the 1-coder BCJ2 layout
   * validated below (its four streams are packed raw, no main
   * coder at all). */
  {
    const CSzCoderInfo *c = &folder->Coders[0];
    int loneBcj2 = (folder->NumCoders == 1 && c->MethodID == M_BCJ2);
    if (!loneBcj2 && (c->NumStreams != 1 || !isMainMethod(c->MethodID))) {
      if (c->NumStreams == 1 && methodKnown(c->MethodID)) {
        errSet(err, SZ7_ERR_UNSUPPORTED, "This 7z archive uses %s compression (0x%llX), which this player can't unpack. Re-pack it as LZMA2 and try again. [%s]", methodName(c->MethodID), (unsigned long long)c->MethodID, chain);
      } else {
        errSet(err, SZ7_ERR_UNSUPPORTED, "This 7z archive uses a compression method this player can't unpack: %s. Re-pack it as LZMA2 and try again.", chain);
      }
      return 0;
    }
  }
  if (folder->NumCoders == 1) {
    if (folder->Coders[0].MethodID == M_BCJ2) {
      /* 1-coder BCJ2 layout -- what `7z a -m0=BCJ2` writes with no
       * second method: the four BCJ2 streams (main / CALL / JUMP /
       * RC) are packed raw as streams 0..3. The SDK's
       * CheckSupportedFolder rejects this (it requires
       * NumPackStreams == 1 for 1-coder folders), but the layout
       * is unambiguous and the streaming driver below handles it
       * like the other BCJ2 layouts. */
      if (folder->Coders[0].NumStreams != 4 || folder->NumPackStreams != 4 ||
          folder->PackStreams[0] != 0 || folder->PackStreams[1] != 1 ||
          folder->PackStreams[2] != 2 || folder->PackStreams[3] != 3 ||
          folder->NumBonds != 0)
        goto unsupported;
      return 1;
    }
    if (folder->NumPackStreams != 1 || folder->PackStreams[0] != 0 || folder->NumBonds != 0)
      goto unsupported;
    return 1;
  }
  if (folder->NumCoders == 2) {
    const CSzCoderInfo *c = &folder->Coders[1];
    if (c->MethodID == M_BCJ2) {
      /* 2-coder BCJ2 layout -- what real 7-Zip writes (verified
       * against 7-Zip 25.01 and 7-Zip ZS 26.05): the main coder's
       * output feeds BCJ2's main input (bond 1->0); the CALL,
       * JUMP and range-coder streams are packed raw as streams
       * 2, 3 and 4. Build 41 rejected this with the generic
       * "compression layout" error because it required the
       * second coder to have exactly 1 stream; BCJ2 has 4. */
      if (c->NumStreams != 4 || folder->NumPackStreams != 4 ||
          folder->PackStreams[0] != 0 || folder->PackStreams[1] != 2 ||
          folder->PackStreams[2] != 3 || folder->PackStreams[3] != 4 ||
          folder->NumBonds != 1 || folder->Bonds[0].InIndex != 1 || folder->Bonds[0].OutIndex != 0)
        goto unsupported;
      return 1;
    }
    if (c->NumStreams != 1 || folder->NumPackStreams != 1 || folder->PackStreams[0] != 0 ||
        folder->NumBonds != 1 || folder->Bonds[0].InIndex != 1 || folder->Bonds[0].OutIndex != 0)
      goto unsupported;
    if (isFilterMethod(c->MethodID)) return 1;
    if (methodKnown(c->MethodID)) {
      errSet(err, SZ7_ERR_UNSUPPORTED, "This 7z archive uses the %s filter (0x%llX), which this player can't unpack. Re-pack it as LZMA2 and try again. [%s]", methodName(c->MethodID), (unsigned long long)c->MethodID, chain);
      return 0;
    }
    goto unsupported;
  }
  if (folder->NumCoders == 4) {
    /* 4-coder BCJ2 layout -- the SDK's layout (see 7zDec.c
     * CheckSupportedFolder): three main coders compress the
     * JUMP, CALL and main streams, and the range-coder stream
     * is packed raw. */
    if (!isMainMethod(folder->Coders[1].MethodID) || folder->Coders[1].NumStreams != 1 ||
        !isMainMethod(folder->Coders[2].MethodID) || folder->Coders[2].NumStreams != 1 ||
        folder->Coders[3].MethodID != M_BCJ2 || folder->Coders[3].NumStreams != 4)
      goto unsupported;
    if (folder->NumPackStreams != 4 ||
        folder->PackStreams[0] != 2 || folder->PackStreams[1] != 6 ||
        folder->PackStreams[2] != 1 || folder->PackStreams[3] != 0 ||
        folder->NumBonds != 3 ||
        folder->Bonds[0].InIndex != 5 || folder->Bonds[0].OutIndex != 0 ||
        folder->Bonds[1].InIndex != 4 || folder->Bonds[1].OutIndex != 1 ||
        folder->Bonds[2].InIndex != 3 || folder->Bonds[2].OutIndex != 2)
      goto unsupported;
    return 1;
  }
  /* NumCoders == 3: no supported layout. */
unsupported:
  errSet(err, SZ7_ERR_UNSUPPORTED, "This 7z archive uses a compression layout this player can't unpack: %s. Re-pack it as LZMA2 and try again.", chain);
  return 0;
}

static int folderKind(const CSzFolder *folder) {
  if (folder->NumCoders == 1) {
    if (folder->Coders[0].MethodID == M_BCJ2) return FOLDER_BCJ2_1;
    return FOLDER_SINGLE;
  }
  if (folder->NumCoders == 2) {
    if (folder->Coders[1].MethodID == M_BCJ2) return FOLDER_BCJ2_2;
    return FOLDER_FILTER;
  }
  return FOLDER_BCJ2_4;
}

/* ------------------------------------------------------------------ */
/* BCJ2 folders: four packed streams decoded in parallel through
 * Bcj2Dec_Decode, which consumes the main / CALL / JUMP / RC
 * streams interleaved and produces the folder's bytes. Each stream
 * has its own producer (main methods decode through the same pull
 * producers as a plain folder; the CALL/JUMP/RC streams are raw
 * copies) over its own file stream, so the four decoders run
 * chunk by chunk with no whole-block buffer. Bcj2Dec_Decode is
 * resumable: it returns SZ_OK whenever an input is exhausted or
 * the output buffer fills, with its state saved, so refilling a
 * stream and calling it again is safe.
 *
 * Sub-stream assignment (verified against 7-Zip 25.01, 7-Zip ZS
 * 26.05 and the SDK's SzFolder_Decode2):
 *   2-coder layout, pack streams in file order:
 *     [0] main coder's input  -> BCJ2 main input (unpackSizes[0])
 *     [1] CALL stream, raw    -> BCJ2 CALL input
 *     [2] JUMP stream, raw    -> BCJ2 JUMP input
 *     [3] RC stream, raw      -> BCJ2 RC input
 *   4-coder layout, pack streams in file order:
 *     [0] coder 2's input     -> BCJ2 main input (unpackSizes[2])
 *     [1] RC stream, raw      -> BCJ2 RC input
 *     [2] coder 1's input     -> BCJ2 CALL input (unpackSizes[1])
 *     [3] coder 0's input     -> BCJ2 JUMP input (unpackSizes[0])
 * In both layouts the three compressed sub-streams plus the RC
 * stream sum to the folder's unpack size.
 */
/* ------------------------------------------------------------------ */
typedef struct {
  Sz7Prod *prod;
  CFileInStream fileStream;
  CLookToRead2 lookStream;
  Byte *lookBuf;    /* LookToRead2's buffer (256 KB) */
  Byte *chunkBuf;   /* decoded chunk for this sub-stream */
  size_t chunkSize; /* chunkBuf capacity */
  size_t chunkLen;  /* valid bytes in chunkBuf */
  size_t chunkPos;  /* consumed offset in chunkBuf */
  int streamOpen;
} Bcj2Input;

static void bcj2InputClose(Bcj2Input *in) {
  if (in->prod) { freeProducer(in->prod); in->prod = NULL; }
  free(in->chunkBuf); in->chunkBuf = NULL;
  SzFree(NULL, in->lookBuf); in->lookBuf = NULL;
  if (in->streamOpen) { File_Close(&in->fileStream.file); in->streamOpen = 0; }
}

static int decodeBcj2Folder(const CSzArEx *db, UInt32 folderIndex,
                            const CSzFolder *folder, const Byte *propsData,
                            const UInt64 *unpackSizes, const UInt64 *packPositions,
                            const char *archivePath, Sz7Sink *sink, Sz7Err *err) {
  /* Sub-stream descriptors in BCJ2 order: MAIN, CALL, JUMP, RC. */
  struct {
    UInt32 method;
    const Byte *props;
    unsigned propsSize;
    UInt64 packStart; /* absolute file offset */
    UInt64 packSize;
    UInt64 unpackSize;
    size_t chunkSize;
  } subs[4];
  Bcj2Input inputs[4];
  CBcj2Dec dec;
  UInt64 remaining;
  int kind = folderKind(folder);
  int i;
  int ok = 0;

  memset(inputs, 0, sizeof(inputs));

  if (kind == FOLDER_BCJ2_1) {
    /* 1-coder BCJ2 layout: all four streams are raw pack streams
     * 0..3 (main / CALL / JUMP / RC). The folder's unpack size is
     * main + CALL + JUMP (the RC stream is consumed, not
     * emitted); the end checks below verify the split. */
    int j;
    for (j = 0; j < 4; j++) {
      subs[j].method = M_COPY; subs[j].props = NULL; subs[j].propsSize = 0;
      subs[j].packStart = packPositions[j];
      subs[j].packSize = packPositions[j + 1] - packPositions[j];
      subs[j].unpackSize = subs[j].packSize;
      subs[j].chunkSize = (j == 0) ? BCJ2_CHUNK_MAIN : BCJ2_CHUNK_SUB;
    }
  } else if (kind == FOLDER_BCJ2_2) {
    const CSzCoderInfo *mainCoder = &folder->Coders[0];
    subs[0].method = mainCoder->MethodID;
    subs[0].props = propsData + mainCoder->PropsOffset;
    subs[0].propsSize = mainCoder->PropsSize;
    subs[0].packStart = packPositions[0];
    subs[0].packSize = packPositions[1] - packPositions[0];
    subs[0].unpackSize = unpackSizes[0];
    subs[0].chunkSize = BCJ2_CHUNK_MAIN;
    /* CALL / JUMP / RC are raw pack streams 1, 2, 3. */
    subs[1].method = M_COPY; subs[1].props = NULL; subs[1].propsSize = 0;
    subs[1].packStart = packPositions[1];
    subs[1].packSize = packPositions[2] - packPositions[1];
    subs[1].unpackSize = subs[1].packSize;
    subs[1].chunkSize = BCJ2_CHUNK_SUB;
    subs[2].method = M_COPY; subs[2].props = NULL; subs[2].propsSize = 0;
    subs[2].packStart = packPositions[2];
    subs[2].packSize = packPositions[3] - packPositions[2];
    subs[2].unpackSize = subs[2].packSize;
    subs[2].chunkSize = BCJ2_CHUNK_SUB;
    subs[3].method = M_COPY; subs[3].props = NULL; subs[3].propsSize = 0;
    subs[3].packStart = packPositions[3];
    subs[3].packSize = packPositions[4] - packPositions[3];
    subs[3].unpackSize = subs[3].packSize;
    subs[3].chunkSize = BCJ2_CHUNK_SUB;
  } else {
    /* 4-coder layout: coder 2 -> main, coder 1 -> CALL,
     * coder 0 -> JUMP, pack stream 1 -> RC (raw). */
    const CSzCoderInfo *c0 = &folder->Coders[0];
    const CSzCoderInfo *c1 = &folder->Coders[1];
    const CSzCoderInfo *c2 = &folder->Coders[2];
    subs[0].method = c2->MethodID;
    subs[0].props = propsData + c2->PropsOffset;
    subs[0].propsSize = c2->PropsSize;
    subs[0].packStart = packPositions[0];
    subs[0].packSize = packPositions[1] - packPositions[0];
    subs[0].unpackSize = unpackSizes[2];
    subs[0].chunkSize = BCJ2_CHUNK_MAIN;
    subs[1].method = c1->MethodID;
    subs[1].props = propsData + c1->PropsOffset;
    subs[1].propsSize = c1->PropsSize;
    subs[1].packStart = packPositions[2];
    subs[1].packSize = packPositions[3] - packPositions[2];
    subs[1].unpackSize = unpackSizes[1];
    subs[1].chunkSize = BCJ2_CHUNK_SUB;
    subs[2].method = c0->MethodID;
    subs[2].props = propsData + c0->PropsOffset;
    subs[2].propsSize = c0->PropsSize;
    subs[2].packStart = packPositions[3];
    subs[2].packSize = packPositions[4] - packPositions[3];
    subs[2].unpackSize = unpackSizes[0];
    subs[2].chunkSize = BCJ2_CHUNK_SUB;
    subs[3].method = M_COPY; subs[3].props = NULL; subs[3].propsSize = 0;
    subs[3].packStart = packPositions[1];
    subs[3].packSize = packPositions[2] - packPositions[1];
    subs[3].unpackSize = subs[3].packSize;
    subs[3].chunkSize = BCJ2_CHUNK_SUB;
  }

  remaining = SzAr_GetFolderUnpackSize(&db->db, folderIndex);

  for (i = 0; i < 4; i++) {
    SRes res;
    FileInStream_CreateVTable(&inputs[i].fileStream);
    LookToRead2_CreateVTable(&inputs[i].lookStream, True);
    if (InFile_Open(&inputs[i].fileStream.file, archivePath) != 0) {
      errSet(err, SZ7_ERR_IO, "Couldn't read the 7z archive.");
      goto done;
    }
    inputs[i].streamOpen = 1;
    inputs[i].lookBuf = (Byte *)SzAlloc(NULL, 1 << 18);
    if (!inputs[i].lookBuf) {
      errSet(err, SZ7_ERR_MEM, "Out of memory unpacking the 7z archive.");
      goto done;
    }
    inputs[i].lookStream.buf = inputs[i].lookBuf;
    inputs[i].lookStream.bufSize = 1 << 18;
    inputs[i].lookStream.realStream = &inputs[i].fileStream.vt;
    LookToRead2_INIT(&inputs[i].lookStream);
    res = LookInStream_SeekTo(&inputs[i].lookStream.vt, db->dataPos + subs[i].packStart);
    if (res != SZ_OK) {
      errSet(err, SZ7_ERR_IO, "Couldn't read the 7z archive.");
      goto done;
    }
    inputs[i].chunkBuf = (Byte *)malloc(subs[i].chunkSize);
    if (!inputs[i].chunkBuf) {
      errSet(err, SZ7_ERR_MEM, "Out of memory unpacking the 7z archive.");
      goto done;
    }
    inputs[i].chunkSize = subs[i].chunkSize;
    inputs[i].chunkLen = 0;
    inputs[i].chunkPos = 0;
    inputs[i].prod = makeProducer(subs[i].method, subs[i].props, subs[i].propsSize,
                                  &inputs[i].lookStream.vt, subs[i].packSize,
                                  subs[i].unpackSize, err);
    if (!inputs[i].prod) goto done;
  }

  Bcj2Dec_Init(&dec);

  while (remaining > 0) {
    size_t want = CHUNK_OUT;
    size_t produced = 0;
    size_t consumed[4] = { 0, 0, 0, 0 };
    int allStalled = 1;
    SRes res;
    /* Refill any exhausted input chunk. */
    for (i = 0; i < 4; i++) {
      if (inputs[i].chunkPos == inputs[i].chunkLen) {
        if (inputs[i].prod->remaining == 0) {
          inputs[i].chunkLen = 0;
          inputs[i].chunkPos = 0;
        } else {
          size_t got = 0;
          res = inputs[i].prod->produce(inputs[i].prod, inputs[i].chunkBuf,
                                        inputs[i].chunkSize, &got);
          if (res != SZ_OK) {
            if (err->code == SZ7_OK) {
              if (res == SZ_ERROR_MEM) errSet(err, SZ7_ERR_MEM, "Out of memory unpacking the 7z archive.");
              else if (res == SZ_ERROR_INPUT_EOF) errSet(err, SZ7_ERR_CORRUPT, "The 7z archive is truncated.");
              else errSet(err, SZ7_ERR_CORRUPT, "The 7z archive is damaged (BCJ2 stream error).");
            }
            if (sink->out) { fclose(sink->out); sink->out = NULL; }
            goto done;
          }
          if (got == 0) {
            errSet(err, SZ7_ERR_CORRUPT, "The 7z archive is damaged (BCJ2 stream stalled).");
            if (sink->out) { fclose(sink->out); sink->out = NULL; }
            goto done;
          }
          inputs[i].chunkLen = got;
          inputs[i].chunkPos = 0;
        }
      }
    }
    if ((UInt64)want > remaining) want = (size_t)remaining;
    dec.bufs[0] = inputs[0].chunkBuf + inputs[0].chunkPos;
    dec.lims[0] = inputs[0].chunkBuf + inputs[0].chunkLen;
    dec.bufs[1] = inputs[1].chunkBuf + inputs[1].chunkPos;
    dec.lims[1] = inputs[1].chunkBuf + inputs[1].chunkLen;
    dec.bufs[2] = inputs[2].chunkBuf + inputs[2].chunkPos;
    dec.lims[2] = inputs[2].chunkBuf + inputs[2].chunkLen;
    dec.bufs[3] = inputs[3].chunkBuf + inputs[3].chunkPos;
    dec.lims[3] = inputs[3].chunkBuf + inputs[3].chunkLen;
    dec.dest = sink->chunkBuf;
    dec.destLim = sink->chunkBuf + want;
    res = Bcj2Dec_Decode(&dec);
    if (res != SZ_OK) {
      if (err->code == SZ7_OK)
        errSet(err, SZ7_ERR_CORRUPT, "The 7z archive's BCJ2 stream is damaged.");
      if (sink->out) { fclose(sink->out); sink->out = NULL; }
      goto done;
    }
    produced = (size_t)(dec.dest - sink->chunkBuf);
    for (i = 0; i < 4; i++) {
      consumed[i] = (size_t)(dec.bufs[i] - (inputs[i].chunkBuf + inputs[i].chunkPos));
      inputs[i].chunkPos += consumed[i];
      if (consumed[i] > 0) allStalled = 0;
    }
    if (produced == 0 && allStalled) {
      errSet(err, SZ7_ERR_CORRUPT, "The 7z archive's BCJ2 stream is damaged (decoder stalled).");
      if (sink->out) { fclose(sink->out); sink->out = NULL; }
      goto done;
    }
    if (produced > 0) {
      if (!sinkFeed(sink, sink->chunkBuf, produced)) goto done;
      remaining -= produced;
    }
  }

  /* End checks, as in the SDK's SzFolder_Decode2: every sub-stream
   * fully consumed, every producer at its end, and the range
   * decoder finished. */
  for (i = 0; i < 4; i++) {
    if (inputs[i].prod->remaining != 0 || inputs[i].chunkPos != inputs[i].chunkLen) {
      errSet(err, SZ7_ERR_CORRUPT, "The 7z archive's BCJ2 stream is damaged (a sub-stream wasn't fully used).");
      goto done;
    }
  }
  if (!Bcj2Dec_IsMaybeFinished(&dec)) {
    errSet(err, SZ7_ERR_CORRUPT, "The 7z archive's BCJ2 stream is damaged (range decoder didn't finish).");
    goto done;
  }
  ok = 1;

done:
  for (i = 0; i < 4; i++) bcj2InputClose(&inputs[i]);
  return ok;
}

/* Decode one folder's packed bytes through the sink. */
static int decodeFolder(const CSzArEx *db, UInt32 folderIndex, ILookInStreamPtr inStream,
                        const char *archivePath, Sz7Sink *sink, Sz7Err *err) {
  CSzFolder folder;
  const Byte *propsData;
  const UInt64 *unpackSizes;
  const UInt64 *packPositions;
  const CSzCoderInfo *mainCoder;
  UInt64 inSize, outSize;
  int kind;

  if (!parseFolder(db, folderIndex, &folder, &propsData, &unpackSizes, &packPositions, err))
    return 0;

  mainCoder = &folder.Coders[0];
  inSize = packPositions[1] - packPositions[0];
  outSize = SzAr_GetFolderUnpackSize(&db->db, folderIndex);
  kind = folderKind(&folder);

  /* Filter state, fresh for each folder. */
  sink->filterKind = 0;
  sink->bcjState = Z7_BRANCH_CONV_ST_X86_STATE_INIT_VAL;
  sink->bcjPos = 0;
  if (kind == FOLDER_FILTER) {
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
    UInt64 totalIn = packPositions[folder.NumPackStreams] - packPositions[0];
    if (totalIn != 0) {
      errSet(err, SZ7_ERR_CORRUPT, "The 7z archive is damaged (a folder claims packed data but no files).");
      return 0;
    }
    return sinkDrainFolder(sink);
  }

  if (kind == FOLDER_BCJ2_1 || kind == FOLDER_BCJ2_2 || kind == FOLDER_BCJ2_4) {
    if (!decodeBcj2Folder(db, folderIndex, &folder, propsData, unpackSizes, packPositions,
                          archivePath, sink, err))
      return 0;
  } else {
    SRes res;
    Sz7Prod *prod;
    res = LookInStream_SeekTo(inStream, db->dataPos + packPositions[0]);
    if (res != SZ_OK) {
      errSet(err, SZ7_ERR_IO, "Couldn't read the 7z archive.");
      return 0;
    }
    prod = makeProducer(mainCoder->MethodID, propsData + mainCoder->PropsOffset, mainCoder->PropsSize,
                        inStream, inSize, outSize, err);
    if (!prod) return 0;
    while (prod->remaining > 0) {
      size_t got = 0;
      res = prod->produce(prod, sink->chunkBuf, CHUNK_OUT, &got);
      if (res != SZ_OK) {
        if (err->code == SZ7_OK) {
          if (res == SZ_ERROR_MEM) errSet(err, SZ7_ERR_MEM, "Out of memory unpacking the 7z archive.");
          else if (res == SZ_ERROR_INPUT_EOF) errSet(err, SZ7_ERR_CORRUPT, "The 7z archive is truncated.");
          else errSet(err, SZ7_ERR_CORRUPT, "The 7z archive is damaged (decoder error).");
        }
        if (sink->out) { fclose(sink->out); sink->out = NULL; }
        freeProducer(prod);
        return 0;
      }
      if (got == 0) {
        errSet(err, SZ7_ERR_CORRUPT, "The 7z archive is damaged (decoder stalled).");
        if (sink->out) { fclose(sink->out); sink->out = NULL; }
        freeProducer(prod);
        return 0;
      }
      sinkFilter(sink, sink->chunkBuf, got);
      if (!sinkFeed(sink, sink->chunkBuf, got)) {
        if (sink->out) { fclose(sink->out); sink->out = NULL; }
        freeProducer(prod);
        return 0;
      }
    }
    freeProducer(prod);
  }
  if (!sinkDrainFolder(sink)) return 0;
  return 1;
}

/* ------------------------------------------------------------------ */
/* Sz7_DescribeMethods: one-line summary of an archive's coder
 * chains, for the debug log ("7z methods: ..."). Opens only the
 * header; never extracts. Returns 0 on success. On failure returns
 * nonzero and writes a short reason -- the caller logs nothing and
 * lets extraction produce the real error. */
/* ------------------------------------------------------------------ */
int Sz7_DescribeMethods(const char *archivePath, char *outBuf, size_t outBufSize) {
  CFileInStream archiveStream;
  CLookToRead2 lookStream;
  Byte *lookBuf = NULL;
  CSzArEx db;
  SRes res;
  UInt32 i;
  size_t o = 0;

  if (!archivePath || !outBuf || outBufSize == 0) return 1;
  outBuf[0] = '\0';
  CrcGenerateTable();

  {
    FILE *probe = fopen(archivePath, "rb");
    Byte sig[6];
    if (!probe) {
      snprintf(outBuf, outBufSize, "couldn't read that file");
      return 1;
    }
    if (fread(sig, 1, sizeof(sig), probe) != sizeof(sig) ||
        memcmp(sig, k7zSignature, k7zSignatureSize) != 0) {
      fclose(probe);
      snprintf(outBuf, outBufSize, "not a 7z archive");
      return 1;
    }
    fclose(probe);
  }

  SzArEx_Init(&db);
  FileInStream_CreateVTable(&archiveStream);
  LookToRead2_CreateVTable(&lookStream, True);
  if (InFile_Open(&archiveStream.file, archivePath) != 0) {
    snprintf(outBuf, outBufSize, "couldn't read that file");
    return 1;
  }
  lookBuf = (Byte *)SzAlloc(NULL, 1 << 18);
  if (!lookBuf) {
    File_Close(&archiveStream.file);
    snprintf(outBuf, outBufSize, "out of memory");
    return 1;
  }
  lookStream.buf = lookBuf;
  lookStream.bufSize = 1 << 18;
  lookStream.realStream = &archiveStream.vt;
  LookToRead2_INIT(&lookStream);

  res = SzArEx_Open(&db, &lookStream.vt, &g_alloc, &g_allocTemp);
  if (res != SZ_OK) {
    SzFree(NULL, lookBuf);
    File_Close(&archiveStream.file);
    snprintf(outBuf, outBufSize, "couldn't open the archive header");
    return 1;
  }

  o = bufCat(outBuf, outBufSize, o, "%u folder%s: ",
             (unsigned)db.db.NumFolders, db.db.NumFolders == 1 ? "" : "s");
  for (i = 0; i < db.db.NumFolders; i++) {
    CSzFolder folder;
    CSzData sd;
    const Byte *data = db.db.CodersData + db.db.FoCodersOffsets[i];
    char chain[512];
    sd.Data = data;
    sd.Size = db.db.FoCodersOffsets[(size_t)i + 1] - db.db.FoCodersOffsets[i];
    if (SzGetNextFolderItem(&folder, &sd) != SZ_OK) {
      o = bufCat(outBuf, outBufSize, o, "[folder %u: unreadable]%s",
                 (unsigned)i, i + 1 < db.db.NumFolders ? "; " : "");
      continue;
    }
    formatChain(&folder, data, chain, sizeof(chain));
    o = bufCat(outBuf, outBufSize, o, "[folder %u: %s]%s",
               (unsigned)i, chain, i + 1 < db.db.NumFolders ? "; " : "");
    if (o >= outBufSize) break;
  }

  SzArEx_Free(&db, &g_alloc);
  SzFree(NULL, lookBuf);
  File_Close(&archiveStream.file);
  return 0;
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
    if (!decodeFolder(&db, i, &lookStream.vt, archivePath, &sink, &err)) {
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
