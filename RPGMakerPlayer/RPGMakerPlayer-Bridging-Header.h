// Bridging header: exposes the vendored native Vorbis decoder
// (Vorbis/VorbisDecode.c, libvorbis 1.3.7 + libogg 1.3.5) to Swift.
// Only AudioConverter uses it; the runtime WASM shim in GameAudio
// is untouched and stays as the fallback for unconverted files.
#include "Vorbis/VorbisDecode.h"
