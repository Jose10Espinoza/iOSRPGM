// Bridging header: exposes the vendored native Vorbis decoder
// (Vorbis/VorbisDecode.c, libvorbis 1.3.7 + libogg 1.3.5), the
// vendored WebM/VP8 decoder (VP8/WebmVpxDecode.c, libnestegg +
// libvpx 1.15.0 VP8-only), the vendored streaming 7z extractor
// (SevenZip/SevenZipExtract.c, LZMA SDK 25.01), and the vendored
// RAR extractor (Unrar/RarExtract.cpp, unrar 7.1.7 DLL API) to
// Swift. Only MediaConverter uses the first two and only
// SevenZipExtractor uses the third; only RarExtractor uses the
// fourth; the runtime WASM shim in GameAudio is untouched and
// stays as the fallback for unconverted files.
//
// os_proc_available_memory(): the bytes this process may still
// allocate before hitting its jetsam limit (iOS 13+). Used by the
// Settings Memory readout.
#include <os/proc.h>
#include "Vorbis/VorbisDecode.h"
#include "VP8/WebmVpxDecode.h"
#include "SevenZip/SevenZipExtract.h"
#include "Unrar/RarExtract.h"
