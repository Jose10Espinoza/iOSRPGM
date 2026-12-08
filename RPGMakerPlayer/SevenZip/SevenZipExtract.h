/* SevenZipExtract.h -- streaming 7z extraction for iOSRPGM
 *
 * Extracts a .7z archive into a folder without ever loading the
 * archive (or a solid block) into memory: each solid block is
 * decoded in 1 MB chunks straight into its files, so a ~9 GB game
 * archive extracts with a few tens of MB of live memory (the
 * codec's dictionary, sized by the archive itself, plus buffers).
 *
 * Built on the LZMA SDK C sources vendored in this folder (7-Zip
 * 25.01, public domain) -- but NOT on its SzArEx_Extract, which
 * allocates the whole solid block before decoding it. The folder
 * decoder here drives the SDK's LZMA / LZMA2 / PPMd / Copy
 * decoders chunk by chunk (LzmaDec_DecodeToBuf, Lzma2Dec_DecodeToBuf,
 * the Ppmd7 symbol loop) and applies the BCJ-x86 / Delta filters
 * per chunk with their streaming state, exactly as the SDK's own
 * whole-buffer path does, only in pieces.
 *
 * Supported: Copy, LZMA, LZMA2, PPMd, with optional BCJ-x86 or
 * Delta filter. Everything else fails with a named error before
 * anything is written: AES (password-protected), BZip2, BCJ2,
 * Zstandard, and multi-filter chains the streamer cannot drive.
 */
#ifndef SZ7_EXTRACT_H
#define SZ7_EXTRACT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SZ7_OK 0
#define SZ7_ERR_NOT_ARCHIVE 1  /* not a 7z file at all */
#define SZ7_ERR_CORRUPT 2      /* a 7z file that is damaged / truncated */
#define SZ7_ERR_PASSWORD 3     /* AES-encrypted: password-protected */
#define SZ7_ERR_UNSUPPORTED 4  /* a compression method this player can't unpack */
#define SZ7_ERR_NO_SPACE 5     /* not enough free space on the device */
#define SZ7_ERR_IO 6           /* couldn't read the archive / write a file */
#define SZ7_ERR_MEM 7          /* out of memory */

/* Called after each file finishes (including skipped ones), so the
 * caller can show progress. fileName is UTF-8, filesDone/filesTotal
 * count files (directories excluded). */
typedef void (*Sz7ProgressFn)(const char *fileName, uint64_t filesDone,
                              uint64_t filesTotal, void *ctx);

/* Extract archivePath into destDir (created if needed, including
 * parent directories). On failure returns a SZ7_ERR_* code and
 * writes a human-readable message into errorBuf (always
 * NUL-terminated). The archive is read in place; nothing is
 * copied first. progress may be NULL. */
int Sz7_Extract(const char *archivePath, const char *destDir,
                Sz7ProgressFn progress, void *progressCtx,
                char *errorBuf, size_t errorBufSize);

#ifdef __cplusplus
}
#endif

#endif /* SZ7_EXTRACT_H */
