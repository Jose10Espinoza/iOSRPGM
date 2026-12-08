# SevenZip — vendored LZMA SDK (7-Zip 25.01) + streaming extractor

## Provenance

- The SDK sources here are the **LZMA SDK** from 7-Zip **25.01**
  (public domain), taken from the mcmilk/7-Zip mirror on GitHub,
  commit `bd76c3c`. The SDK's own download page listed a newer
  `lzma2606.7z` at the time, but that file was not fetchable from
  this machine; 25.01 is a real released version and the extractor
  was built and proven against it.
- Only the C part of the SDK is vendored — the files this folder
  needs to decode 7z archives. The C++ part (BZip2 lives there)
  is deliberately not included; BZip2 archives fail with a named
  error instead.

## Files

- `SevenZipExtract.h` / `SevenZipExtract.c` — the extractor
  written for this app. `Sz7_Extract()` is the only entry point.
- SDK files used: `7z.h`, `7zTypes.h`, `7zDec.c`, `7zArcIn.c`,
  `7zBuf.c`, `7zBuf.h`, `7zCrc.c`, `7zCrc.h`, `7zCrcOpt.c`,
  `7zFile.c`, `7zFile.h`, `7zStream.c`, `7zAlloc.c`, `7zAlloc.h`,
  `CpuArch.c`, `CpuArch.h`, `Compiler.h`, `Precomp.h`,
  `7zVersion.h`, `LzmaDec.c`, `LzmaDec.h`, `Lzma2Dec.c`,
  `Lzma2Dec.h`, `Bra86.c`, `Bra.h`, `Bra.c`, `BraIA64.c`,
  `RotateDefs.h`, `Delta.c`, `Delta.h`, `Ppmd7.c`, `Ppmd7.h`,
  `Ppmd7Dec.c`, `Ppmd.h`, `Bcj2.c`, `Bcj2.h`.
  (`Bcj2.c`/`Bcj2.h` are present because the SDK's decoder
  references them; BCJ2 archives are still rejected — the
  streamer cannot drive that filter.)

## Design

`Sz7_Extract()` does **not** use the SDK's `SzArEx_Extract`,
which allocates the whole solid block before decoding it — a
600 MB single-block file would need 600 MB of RAM. Instead it
opens the headers with `SzArEx_Open`, then decodes each solid
block in 1 MB chunks straight into its files, slicing each
chunk across the file boundaries the header already knows
(`UnpackPositions`), verifying CRC32 per file as bytes are
written. Live memory is the codec's dictionary (sized by the
archive, typically 8–64 MB) plus a 1 MB chunk buffer and a
256 KB input lookahead — nothing scales with archive size.
Proven by `hidden_files/sevenzip-harness-41.js`: a 600 MB
single-solid-block LZMA2 file extracts byte-identical at
18.7 MB peak RSS.

## Supported / unsupported

- Supported: Copy, LZMA, LZMA2, PPMd, with an optional BCJ-x86
  or Delta filter.
- Unsupported, failing fast with a named error before anything
  is written: AES (password-protected archives — there is no
  password prompt), BZip2, BCJ2, Zstandard, and multi-filter
  chains the streamer cannot drive.
- Skipped, never followed: directory entries, `__MACOSX/`,
  `.DS_Store`, symlinks (including ones pointing outside the
  game folder). Absolute paths and `..` components are rejected.
- The 1 MB chunk buffer is heap-allocated, not a stack array:
  a Swift `Task.detached` thread stack is ~512 KB and a 1 MB
  stack array would overflow it.

## Harness

`hidden_files/sevenzip-harness-41.js` builds real .7z archives
with p7zip (and a symlink archive with py7zr, since p7zip
cannot store symlink entries) and runs the extractor against
every method and failure mode, including the 600 MB
single-block memory-bound test. Run: `node sevenzip-harness-41.js`
from `hidden_files/`.
