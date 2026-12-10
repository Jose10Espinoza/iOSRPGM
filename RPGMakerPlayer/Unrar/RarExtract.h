// RarExtract.h — minimal C wrapper around the vendored unRAR DLL API.
//
// Extracts a whole .rar archive (RAR4/RAR5, including solid archives) into
// a destination directory, preserving the archive's directory structure.
//
// Licence note (unRAR licence, see license.txt in this folder):
//   The unRAR sources are free to use for handling RAR archives. They may
//   NOT be used to develop a RAR archiver, to re-create RAR compression, or
//   to develop a RAR-compatible archiver. This wrapper only extracts; it
//   never creates or writes RAR archives.
//
// Callable from Swift via the bridging header: plain C linkage, plain C
// types only, no C++ in this header.

#ifndef IOSRPGM_RAR_EXTRACT_H
#define IOSRPGM_RAR_EXTRACT_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Extract every entry of the RAR archive at archivePath into destDir,
// preserving the archive's internal directory structure. Intermediate
// directories are created as needed. Solid archives are handled by the
// library (entries are processed in archive order).
//
// Safety:
//  - Entries whose names would escape destDir (absolute paths, ".."
//    components, Windows drive letters) are skipped, never written.
//  - Symlink / hardlink entries are skipped (games do not need them, and a
//    hostile link could redirect later writes outside destDir).
//  - Encrypted (password-protected) archives fail cleanly with a
//    "password-protected" message; no password is ever prompted for and
//    the call never blocks waiting for input.
//
// Returns 0 on success, non-zero on failure:
//   1  cannot open the archive (missing file, not a RAR, bad volume)
//   2  archive is corrupt / unreadable / unsupported format
//   3  password-protected (encrypted file data or encrypted headers)
//   4  write error (cannot create directory/file, disk full, ...)
//   5  other failure (out of memory, ...)
// On failure errorOut (if non-NULL) receives a human-readable message,
// NUL-terminated and truncated to errorCap-1 chars. On success errorOut
// is left untouched.
//
// archivePath and destDir are UTF-8 filesystem paths.
int iosrpgm_rar_extract(const char *archivePath, const char *destDir,
                        char *errorOut, size_t errorCap);

#ifdef __cplusplus
}
#endif

#endif // IOSRPGM_RAR_EXTRACT_H
