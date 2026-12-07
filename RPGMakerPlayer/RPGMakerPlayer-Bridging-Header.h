// Bridging header: exposes the vendored native Vorbis decoder
// (Vorbis/VorbisDecode.c, libvorbis 1.3.7 + libogg 1.3.5) and the
// vendored WebM/VP8 decoder (VP8/WebmVpxDecode.c, libnestegg +
// libvpx 1.15.0 VP8-only) to Swift. Only MediaConverter uses them;
// the runtime WASM shim in GameAudio is untouched and stays as the
// fallback for unconverted files.
#include "Vorbis/VorbisDecode.h"
#include "VP8/WebmVpxDecode.h"
