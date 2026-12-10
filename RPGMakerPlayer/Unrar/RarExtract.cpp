// RarExtract.cpp — C wrapper around the vendored unRAR DLL API.
// See RarExtract.h for the public contract and licence note.
//
// Build: compile together with the unrar sources in this folder using
//   -DRARDLL -D_FILE_OFFSET_BITS=64 -D_LARGEFILE_SOURCE -DRAR_SMP
// (same defines as the upstream makefile "lib" target). rar.cpp's main()
// is compiled out by RARDLL; the DLL entry points in dll.cpp provide
// RAROpenArchiveEx / RARReadHeaderEx / RARProcessFile / RARCloseArchive.

#include "RarExtract.h"

// dll.hpp needs _UNIX (defined via raros.hpp) for its Windows-type
// shims, so include rar.hpp first; under RARDLL it pulls dll.hpp in,
// and the direct include below covers a build without -DRARDLL.
#include "rar.hpp"
#include "dll.hpp"

#include <errno.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <string>
#include <sys/stat.h>
#include <sys/types.h>

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

namespace {

// Write a formatted message into errorOut (if any), always NUL-terminated.
void SetError(char *errorOut, size_t errorCap, const char *fmt, ...)
{
  if (errorOut == nullptr || errorCap == 0)
    return;
  va_list args;
  va_start(args, fmt);
  vsnprintf(errorOut, errorCap, fmt, args);
  va_end(args);
  errorOut[errorCap - 1] = '\0';
}

// mkdir -p equivalent: create every component of path (which must be a
// directory path). Returns true on success or if it already exists.
bool MakeDirs(const std::string &path)
{
  if (path.empty())
    return false;
  std::string cur;
  size_t i = 0;
  // Preserve a leading '/' for absolute paths.
  if (path[0] == '/')
  {
    cur = "/";
    i = 1;
  }
  while (i <= path.size())
  {
    size_t slash = path.find('/', i);
    if (slash == std::string::npos)
      slash = path.size();
    if (slash > i)
    {
      if (!cur.empty() && cur[cur.size() - 1] != '/')
        cur += '/';
      cur += path.substr(i, slash - i);
      if (mkdir(cur.c_str(), 0755) != 0 && errno != EEXIST)
        return false;
    }
    i = slash + 1;
  }
  return true;
}

// Sanitise one archive entry name into a relative path under destDir.
// Returns false when the entry must be skipped (unsafe name). On success
// outPath is the full destination path (destDir + sanitised relative path).
// Rules: backslashes become separators; absolute paths, ".." components
// and Windows drive letters ("C:...") are rejected; "." and empty
// components are dropped.
bool SafeEntryPath(const char *destDir, const char *entryName,
                   std::string &outPath)
{
  if (entryName == nullptr || *entryName == '\0')
    return false;

  std::string name(entryName);
  for (char &c : name)
    if (c == '\\')
      c = '/';

  // Absolute path, or Windows drive letter.
  if (name[0] == '/' || (name.size() >= 2 && name[1] == ':' &&
                         ((name[0] >= 'A' && name[0] <= 'Z') ||
                          (name[0] >= 'a' && name[0] <= 'z'))))
    return false;

  std::string rel;
  size_t i = 0;
  while (i < name.size())
  {
    size_t slash = name.find('/', i);
    if (slash == std::string::npos)
      slash = name.size();
    std::string comp = name.substr(i, slash - i);
    if (comp == "..")
      return false; // Path traversal: skip the entry entirely.
    if (!comp.empty() && comp != ".")
    {
      if (!rel.empty())
        rel += '/';
      rel += comp;
    }
    i = slash + 1;
  }
  if (rel.empty())
    return false;

  outPath = destDir;
  if (!outPath.empty() && outPath[outPath.size() - 1] != '/')
    outPath += '/';
  outPath += rel;
  return true;
}

const char *DllErrorText(int code)
{
  switch (code)
  {
    case ERAR_NO_MEMORY:      return "out of memory";
    case ERAR_BAD_DATA:       return "corrupt data in archive";
    case ERAR_BAD_ARCHIVE:    return "not a valid RAR archive";
    case ERAR_UNKNOWN_FORMAT: return "unknown archive format";
    case ERAR_EOPEN:          return "cannot open archive or a required volume is missing";
    case ERAR_ECREATE:        return "cannot create output file";
    case ERAR_ECLOSE:         return "cannot close file";
    case ERAR_EREAD:          return "read error";
    case ERAR_EWRITE:         return "write error";
    case ERAR_SMALL_BUF:      return "buffer too small";
    case ERAR_UNKNOWN:        return "unknown error";
    case ERAR_MISSING_PASSWORD: return "password-protected archive (password required)";
    case ERAR_BAD_PASSWORD:   return "password-protected archive (encrypted headers or wrong password)";
    case ERAR_EREFERENCE:     return "missing file reference";
    case ERAR_LARGE_DICT:     return "dictionary too large";
    default:                  return "extraction failed";
  }
}

// unRAR DLL callback. We never have a password and never have a next
// volume, so those requests are refused immediately (-1 aborts the
// operation). UCM_LARGEDICT returns 1 (proceed): game archives with a
// large dictionary are legitimate, and refusing would break imports.
// UCM_PROCESSDATA returns 1 (continue).
int CALLBACK RarCallback(UINT msg, LPARAM /*userData*/, LPARAM /*p1*/,
                         LPARAM /*p2*/)
{
  switch (msg)
  {
    case UCM_NEEDPASSWORD:
    case UCM_NEEDPASSWORDW:
    case UCM_CHANGEVOLUME:
    case UCM_CHANGEVOLUMEW:
      return -1;
    case UCM_LARGEDICT:
    case UCM_PROCESSDATA:
      return 1;
    default:
      return 0;
  }
}

} // namespace

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

extern "C" int iosrpgm_rar_extract(const char *archivePath,
                                   const char *destDir, char *errorOut,
                                   size_t errorCap)
{
  if (archivePath == nullptr || *archivePath == '\0' ||
      destDir == nullptr || *destDir == '\0')
  {
    SetError(errorOut, errorCap, "invalid arguments");
    return 1;
  }

  if (!MakeDirs(destDir))
  {
    SetError(errorOut, errorCap,
             "cannot create destination directory '%s': %s", destDir,
             strerror(errno));
    return 4;
  }

  RAROpenArchiveDataEx openData{};
  openData.ArcName = const_cast<char *>(archivePath);
  openData.OpenMode = RAR_OM_EXTRACT;
  openData.Callback = RarCallback;
  openData.UserData = 0;

  HANDLE hArc = RAROpenArchiveEx(&openData);
  if (hArc == nullptr)
  {
    if (openData.OpenResult == ERAR_MISSING_PASSWORD ||
        openData.OpenResult == ERAR_BAD_PASSWORD ||
        (openData.Flags & ROADF_ENCHEADERS) != 0)
    {
      SetError(errorOut, errorCap,
               "password-protected archive (encrypted headers)");
      return 3;
    }
    SetError(errorOut, errorCap, "cannot open archive '%s': %s",
             archivePath, DllErrorText((int)openData.OpenResult));
    return 1;
  }

  int result = 0;
  long skippedUnsafe = 0;
  long skippedLinks = 0;

  for (;;)
  {
    RARHeaderDataEx header{};
    int code = RARReadHeaderEx(hArc, &header);
    if (code == ERAR_END_ARCHIVE)
      break; // Normal end of archive.
    if (code == ERAR_BAD_PASSWORD || code == ERAR_MISSING_PASSWORD)
    {
      SetError(errorOut, errorCap,
               "password-protected archive (encrypted headers)");
      result = 3;
      break;
    }
    if (code != ERAR_SUCCESS)
    {
      SetError(errorOut, errorCap, "cannot read archive '%s': %s",
               archivePath, DllErrorText(code));
      result = 2;
      break;
    }

    // Encrypted file data: fail cleanly, never prompt, never hang.
    // (The callback also refuses any password request, but checking the
    // flag first gives the clear message and avoids wasted work.)
    if ((header.Flags & RHDF_ENCRYPTED) != 0)
    {
      SetError(errorOut, errorCap,
               "password-protected archive: file '%s' is encrypted",
               header.FileName);
      result = 3;
      break;
    }

    // Symlinks / hard links / junctions: skip. A hostile link could
    // redirect later writes outside destDir, and games do not need them.
    // FSREDIR_FILECOPY (5) is NOT skipped: it is a regular file whose
    // data is copied from another entry in the archive, and unrar
    // extracts it as a normal file. (Enum in headers.hpp:
    // 0 NONE, 1 UNIXSYMLINK, 2 WINSYMLINK, 3 JUNCTION, 4 HARDLINK,
    // 5 FILECOPY.)
    if (header.RedirType != 0 && header.RedirType != 5)
    {
      ++skippedLinks;
      RARProcessFile(hArc, RAR_SKIP, nullptr, nullptr);
      continue;
    }

    std::string outPath;
    if (!SafeEntryPath(destDir, header.FileName, outPath))
    {
      // Unsafe name (absolute path, ".." component, drive letter):
      // skip the entry, never write outside destDir.
      ++skippedUnsafe;
      RARProcessFile(hArc, RAR_SKIP, nullptr, nullptr);
      continue;
    }

    // Directory entries: the RHDF_DIRECTORY flag is the primary signal,
    // but some RAR5 archives store directories as zero-size entries
    // whose only marker is a trailing separator in the name (7z and
    // WinRAR both treat those as folders). Accept either, or extraction
    // fails: the directory already exists as the parent of earlier
    // files, and unrar then cannot create a *file* of the same name.
    size_t nameLen = strlen(header.FileName);
    bool nameIsDir = nameLen > 0 &&
                     (header.FileName[nameLen - 1] == '/' ||
                      header.FileName[nameLen - 1] == '\\');
    if ((header.Flags & RHDF_DIRECTORY) != 0 || nameIsDir)
    {
      // Directory entry: create it ourselves, then skip (no data).
      if (!MakeDirs(outPath))
      {
        SetError(errorOut, errorCap,
                 "cannot create directory '%s': %s", outPath.c_str(),
                 strerror(errno));
        result = 4;
        break;
      }
      RARProcessFile(hArc, RAR_SKIP, nullptr, nullptr);
      continue;
    }

    // Regular file: create the parent directories, then extract.
    // DestName is the full destination path; unrar writes exactly there
    // (its own path processing is off when DestName is set), which is
    // what we want because we already sanitised the name.
    size_t slash = outPath.rfind('/');
    if (slash != std::string::npos &&
        !MakeDirs(outPath.substr(0, slash)))
    {
      SetError(errorOut, errorCap,
               "cannot create directory for '%s': %s", outPath.c_str(),
               strerror(errno));
      result = 4;
      break;
    }

    code = RARProcessFile(hArc, RAR_EXTRACT, nullptr,
                          const_cast<char *>(outPath.c_str()));
    if (code == ERAR_BAD_PASSWORD || code == ERAR_MISSING_PASSWORD)
    {
      SetError(errorOut, errorCap,
               "password-protected archive: file '%s' is encrypted",
               header.FileName);
      result = 3;
      break;
    }
    if (code != ERAR_SUCCESS)
    {
      SetError(errorOut, errorCap, "cannot extract '%s': %s",
               header.FileName, DllErrorText(code));
      result = (code == ERAR_ECREATE || code == ERAR_EWRITE ||
                code == ERAR_ECLOSE)
                   ? 4
                   : 2;
      break;
    }
  }

  RARCloseArchive(hArc);

  if (result == 0 && (skippedUnsafe > 0 || skippedLinks > 0))
  {
    // Extraction succeeded, but some entries were deliberately skipped.
    // Not fatal: the archive itself extracted. (The caller can treat
    // this as success; the counts are only visible in a debug build.)
    (void)skippedUnsafe;
    (void)skippedLinks;
  }
  return result;
}
