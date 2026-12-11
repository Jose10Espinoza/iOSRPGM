#ifndef IOSRPGM_WEBM_VPX_DECODE_H
#define IOSRPGM_WEBM_VPX_DECODE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque handle for one WebM file's VP8 or VP9 video track.
typedef struct iosrpgm_webm_video iosrpgm_webm_video;

/// Opaque handle for one WebM file's Vorbis audio track.
typedef struct iosrpgm_webm_audio iosrpgm_webm_audio;

/// Open `path` for VP8/VP9 video decode. Returns NULL on failure, with a
/// message in `errorOut` ("" when the file simply has no VP8 or VP9 video
/// track — that is not an error, it just means there is nothing to
/// decode). On success, *widthOut/*heightOut are the display
/// dimensions in pixels. Each handle is independent and may be used
/// from its own thread; a file opened twice (once for video, once
/// for audio) is two independent linear passes.
iosrpgm_webm_video *iosrpgm_webm_video_open(const char *path, int *widthOut,
                                            int *heightOut, char *errorOut,
                                            size_t errorCap);

/// Read the next decoded video frame. Returns 1 = a frame was
/// returned, 0 = end of stream, < 0 = decode error (message in
/// `errorOut` when non-NULL). Plane pointers are BORROWED — valid
/// only until the next call or close — copy them before reading
/// again. Width/height are the DISPLAY size (d_w/d_h); the planes
/// hold the coded size, so copy only width bytes per Y row and
/// width/2 per chroma row, honoring the strides. pts/duration are
/// in nanoseconds. `keyframeOut` is 1 for a keyframe, 0 otherwise.
int iosrpgm_webm_video_read_frame(
    iosrpgm_webm_video *dec, const unsigned char **yOut,
    const unsigned char **uOut, const unsigned char **vOut,
    int *yStrideOut, int *uStrideOut, int *vStrideOut, int *widthOut,
    int *heightOut, int64_t *ptsNsOut, int64_t *durationNsOut,
    int *keyframeOut, char *errorOut, size_t errorCap);

/// Free a video handle. Safe to call with NULL.
void iosrpgm_webm_video_close(iosrpgm_webm_video *dec);

/// Open `path` for Vorbis audio decode. Returns NULL when the file
/// has no Vorbis audio track (errorOut left empty — that is normal,
/// the file is video-only) or when the track cannot be decoded
/// (errorOut carries the reason). On success, *rateOut/*channelsOut
/// describe the stream.
iosrpgm_webm_audio *iosrpgm_webm_audio_open(const char *path, int *rateOut,
                                            int *channelsOut, char *errorOut,
                                            size_t errorCap);

/// Read up to maxFrames of interleaved little-endian int16 PCM into
/// `out`. Returns the frames actually read: 0 at end of stream,
/// < 0 on a decode error. *ptsNsOut is the presentation time of the
/// first returned frame, in nanoseconds (0 when no frames are
/// returned). A short read is normal — call again until 0. Bad
/// packets are skipped, not fatal.
long iosrpgm_webm_audio_read(iosrpgm_webm_audio *dec, short *out,
                             long maxFrames, int64_t *ptsNsOut);

/// Free an audio handle. Safe to call with NULL.
void iosrpgm_webm_audio_close(iosrpgm_webm_audio *dec);

#ifdef __cplusplus
}
#endif

#endif /* IOSRPGM_WEBM_VPX_DECODE_H */
