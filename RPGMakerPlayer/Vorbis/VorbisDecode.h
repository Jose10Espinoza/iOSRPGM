#ifndef IOSRPGM_VORBIS_DECODE_H
#define IOSRPGM_VORBIS_DECODE_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque handle for one in-memory Ogg Vorbis stream.
typedef struct iosrpgm_ogg_decoder iosrpgm_ogg_decoder;

/// Open a Vorbis stream held in memory. Returns NULL when the data
/// is not a valid Ogg Vorbis stream. On success, *sampleRateOut and
/// *channelsOut describe the stream. The caller must keep `data`
/// alive until iosrpgm_ogg_close — the decoder only reads from it,
/// never takes ownership. Each handle is independent and may be
/// used from its own thread.
iosrpgm_ogg_decoder *iosrpgm_ogg_open(const unsigned char *data, size_t len,
                                      int *sampleRateOut, int *channelsOut);

/// Read up to maxFrames of interleaved little-endian int16 PCM
/// into `out`. Returns the frames actually read: 0 at end of
/// stream, < 0 on a decode error. A short read is normal — call
/// again until 0. Fills the buffer by looping over packets, so one
/// call usually returns exactly maxFrames unless the stream ends.
long iosrpgm_ogg_read(iosrpgm_ogg_decoder *dec, short *out, long maxFrames);

/// Free the decoder. Safe to call with NULL.
void iosrpgm_ogg_close(iosrpgm_ogg_decoder *dec);

#ifdef __cplusplus
}
#endif

#endif /* IOSRPGM_VORBIS_DECODE_H */
