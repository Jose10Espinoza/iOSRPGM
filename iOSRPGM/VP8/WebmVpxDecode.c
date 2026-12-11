/* WebM VP8 video + Vorbis audio decoding, vendored in-app.
 *
 * Why this file exists: MV/MZ games ship their title/event movies as
 * .webm (VP8/VP9) and iOS has no WebM demuxer and no VP8/VP9 decoder
 * — WebKit rejects the file (NotSupportedError) and AVFoundation
 * cannot even open it. The PC ffmpeg workaround works but Jose wants
 * the conversion on the phone, so the decoder lives here:
 *
 *   - Demuxing: libnestegg (Mozilla, ISC license, single .c/.h) —
 *     the standard minimal WebM/EBML demuxer. Chosen over libwebm
 *     because it is pure C (no C++/ObjC++ wrapper needed to reach it
 *     from Swift) and over a hand-rolled EBML parser because it
 *     already handles lacing, cues, and the CodecPrivate split.
 *   - Video decode: libvpx 1.15.0, VP8 and VP9 decoders, pure C (no
 *     asm, no NEON, no multithreading). The vendored subset is exactly
 *     the file list libvpx's own makefiles give for a VP8+VP9-decoder
 *     build (see VP8/README.md); vpx_config.h and the four *_rtcd.h
 *     headers are the ones libvpx's configure + rtcd.pl generate for
 *     that configuration, adapted for arm64 (VPX_ARCH_ARM /
 *     VPX_ARCH_AARCH64 = 1, all SIMD = 0). The track's codec ID picks
 *     the decoder (vpx_codec_vp8_dx / vpx_codec_vp9_dx); both decode
 *     to I420 frames. This is decode-for-conversion only — the frames
 *     feed the existing transcode path, not playback.
 *   - Audio decode: the vendored libvorbis 1.3.7 directly (the same
 *     library the ogg converter uses), fed the raw Vorbis packets
 *     from the WebM audio track. Vorbis-in-WebM has no Ogg framing,
 *     so the Ogg wrapper (VorbisDecode.c) cannot be reused here —
 *     the packets go straight to vorbis_synthesis_headerin /
 *     vorbis_synthesis.
 *
 * Two independent handles (video, audio) each do their own linear
 * nestegg pass over the file and skip the other track's packets.
 * Nothing is buffered whole: packets are decoded as they are read,
 * so a big movie never sits in memory decoded.
 *
 * Verified on the VM (see VP8/README.md): the vendored subset
 * compiles with gcc and decodes ffmpeg-made VP8 and VP9 WebMs
 * (video-only and VP8/VP9+Vorbis) — frame counts, dimensions, and
 * audio sample counts match ffprobe, and the decoded Y plane matches
 * ffmpeg's own decode.
 */

#include "WebmVpxDecode.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "nestegg/nestegg.h"

#define VPX_CODEC_DISABLE_COMPAT 1
#include "vpx/vpx_decoder.h"
#include "vpx/vp8dx.h"
#include "vpx/vpx_image.h"

#include <vorbis/codec.h>

/* ------------------------------------------------------------------ */
/* Shared helpers                                                      */
/* ------------------------------------------------------------------ */

static void set_error(char *out, size_t cap, const char *msg) {
    if (!out || cap == 0) return;
    snprintf(out, cap, "%s", msg ? msg : "unknown error");
}

/* FILE-backed nestegg IO. */
static int64_t file_io_read(void *buffer, size_t length, void *userdata) {
    FILE *f = (FILE *)userdata;
    size_t n;
    if (!buffer) return -1;
    n = fread(buffer, 1, length, f);
    if (n == 0 && ferror(f)) return -1;
    return (int64_t)n;
}

static int file_io_seek(int64_t offset, int whence, void *userdata) {
    FILE *f = (FILE *)userdata;
    return fseeko(f, (off_t)offset, whence) == 0 ? 0 : -1;
}

static int64_t file_io_tell(void *userdata) {
    FILE *f = (FILE *)userdata;
    return (int64_t)ftello(f);
}

/* Open `path` and init a nestegg context over it. Returns 0 on
 * success with *fileOut/*demuxOut set; on failure writes the reason
 * to errorOut and returns -1. */
static int open_demux(const char *path, FILE **fileOut, nestegg **demuxOut,
                      char *errorOut, size_t errorCap) {
    FILE *f = fopen(path, "rb");
    nestegg_io io;
    nestegg *demux = NULL;
    long size = -1;
    if (!f) {
        set_error(errorOut, errorCap, "could not open file");
        return -1;
    }
    /* File size, so nestegg can use cues and bound its reads. */
    if (fseeko(f, 0, SEEK_END) == 0) {
        size = ftell(f);
        fseeko(f, 0, SEEK_SET);
    }
    io.read = file_io_read;
    io.seek = file_io_seek;
    io.tell = file_io_tell;
    io.userdata = f;
    if (nestegg_init(&demux, io, NULL, (int64_t)size) != 0) {
        fclose(f);
        set_error(errorOut, errorCap, "not a readable WebM file");
        return -1;
    }
    *fileOut = f;
    *demuxOut = demux;
    return 0;
}

/* First track of the given type (NESTEGG_TRACK_VIDEO/AUDIO) whose
 * codec matches `codec`, or -1 when there is none. */
static int find_track(nestegg *demux, int type, int codec) {
    unsigned int count = 0;
    unsigned int i;
    if (nestegg_track_count(demux, &count) != 0) return -1;
    for (i = 0; i < count; i++) {
        if (nestegg_track_type(demux, i) != type) continue;
        if (nestegg_track_codec_id(demux, i) != codec) continue;
        return (int)i;
    }
    return -1;
}

/* ------------------------------------------------------------------ */
/* VP8/VP9 video                                                       */
/* ------------------------------------------------------------------ */

struct iosrpgm_webm_video {
    FILE *file;
    nestegg *demux;
    unsigned int track;
    vpx_codec_ctx_t codec;
    int is_vp9; /* 1 = VP9 track (vpx_codec_vp9_dx), 0 = VP8 track. */
    int width;
    int height;
    uint64_t default_duration_ns;
    uint64_t last_pts_ns;
    int have_last_pts;
    int flushed;
    int packets_decoded;
    int frames_returned;
};

iosrpgm_webm_video *iosrpgm_webm_video_open(const char *path, int *widthOut,
                                            int *heightOut, char *errorOut,
                                            size_t errorCap) {
    iosrpgm_webm_video *dec = NULL;
    int track;
    nestegg_video_params params;
    uint64_t default_duration = 0;
    vpx_codec_err_t err;
    if (!path) {
        set_error(errorOut, errorCap, "no file path");
        return NULL;
    }
    dec = (iosrpgm_webm_video *)calloc(1, sizeof(*dec));
    if (!dec) {
        set_error(errorOut, errorCap, "out of memory");
        return NULL;
    }
    if (open_demux(path, &dec->file, &dec->demux, errorOut, errorCap) != 0) {
        free(dec);
        return NULL;
    }
    track = find_track(dec->demux, NESTEGG_TRACK_VIDEO, NESTEGG_CODEC_VP8);
    if (track >= 0) {
        dec->is_vp9 = 0;
    } else {
        track = find_track(dec->demux, NESTEGG_TRACK_VIDEO, NESTEGG_CODEC_VP9);
        if (track >= 0) dec->is_vp9 = 1;
    }
    if (track < 0) {
        /* No VP8 or VP9 video track — not an error, just nothing to
         * do. Leave errorOut empty so the caller can tell the two
         * apart. */
        if (errorOut && errorCap > 0) errorOut[0] = '\0';
        nestegg_destroy(dec->demux);
        fclose(dec->file);
        free(dec);
        return NULL;
    }
    dec->track = (unsigned int)track;
    memset(&params, 0, sizeof(params));
    if (nestegg_track_video_params(dec->demux, dec->track, &params) == 0) {
        dec->width = (int)params.display_width;
        dec->height = (int)params.display_height;
        if (dec->width <= 0) dec->width = (int)params.width;
        if (dec->height <= 0) dec->height = (int)params.height;
    }
    if (nestegg_track_default_duration(dec->demux, dec->track,
                                       &default_duration) == 0) {
        dec->default_duration_ns = default_duration;
    }
    /* vpx_codec_vp9_dx() is declared in vpx/vp8dx.h (libvpx 1.15 has
     * no separate vp9dx.h); both codecs decode to I420. */
    err = vpx_codec_dec_init(&dec->codec,
                             dec->is_vp9 ? vpx_codec_vp9_dx()
                                         : vpx_codec_vp8_dx(),
                             NULL, 0);
    if (err != VPX_CODEC_OK) {
        set_error(errorOut, errorCap,
                  dec->is_vp9 ? "could not initialise VP9 decoder"
                              : "could not initialise VP8 decoder");
        nestegg_destroy(dec->demux);
        fclose(dec->file);
        free(dec);
        return NULL;
    }
    if (widthOut) *widthOut = dec->width;
    if (heightOut) *heightOut = dec->height;
    return dec;
}

void iosrpgm_webm_video_close(iosrpgm_webm_video *dec) {
    if (!dec) return;
    vpx_codec_destroy(&dec->codec);
    if (dec->demux) nestegg_destroy(dec->demux);
    if (dec->file) fclose(dec->file);
    free(dec);
}

/* Decode one packet and, if it produced a displayable frame, fill the
 * outputs from it. Returns 1 = frame, 0 = packet produced no frame
 * (invisible alt-ref frame — keep reading), < 0 = fatal decode error. */
static int decode_packet_to_frame(iosrpgm_webm_video *dec,
                                  const unsigned char *data, size_t len,
                                  uint64_t pts_ns, uint64_t duration_ns,
                                  int keyframe, const unsigned char **yOut,
                                  const unsigned char **uOut,
                                  const unsigned char **vOut, int *yStrideOut,
                                  int *uStrideOut, int *vStrideOut,
                                  int *widthOut, int *heightOut,
                                  int64_t *ptsNsOut, int64_t *durationNsOut,
                                  int *keyframeOut, char *errorOut,
                                  size_t errorCap) {
    vpx_codec_err_t err;
    vpx_codec_iter_t iter = NULL;
    vpx_image_t *img;
    err = vpx_codec_decode(&dec->codec, data, (unsigned int)len, NULL, 0);
    if (err != VPX_CODEC_OK) {
        if (errorOut && errorCap > 0) {
            const char *detail = vpx_codec_error_detail(&dec->codec);
            snprintf(errorOut, errorCap, "%s decode failed: %s",
                     dec->is_vp9 ? "VP9" : "VP8",
                     detail ? detail : vpx_codec_err_to_string(err));
        }
        return -1;
    }
    dec->packets_decoded++;
    img = vpx_codec_get_frame(&dec->codec, &iter);
    if (!img) return 0; /* Invisible frame — no display output. */
    if (img->fmt != VPX_IMG_FMT_I420) {
        set_error(errorOut, errorCap,
                  "video frame is not I420 (unsupported pixel format)");
        return -1;
    }
    dec->frames_returned++;
    dec->last_pts_ns = pts_ns;
    dec->have_last_pts = 1;
    *yOut = img->planes[VPX_PLANE_Y];
    *uOut = img->planes[VPX_PLANE_U];
    *vOut = img->planes[VPX_PLANE_V];
    *yStrideOut = img->stride[VPX_PLANE_Y];
    *uStrideOut = img->stride[VPX_PLANE_U];
    *vStrideOut = img->stride[VPX_PLANE_V];
    /* Display size (d_w/d_h) — the coded size (w/h) is macroblock
     * padded, the visible picture is the top-left d_w x d_h. */
    *widthOut = (int)img->d_w;
    *heightOut = (int)img->d_h;
    *ptsNsOut = (int64_t)pts_ns;
    if (duration_ns > 0) {
        *durationNsOut = (int64_t)duration_ns;
    } else if (dec->default_duration_ns > 0) {
        *durationNsOut = (int64_t)dec->default_duration_ns;
    } else {
        *durationNsOut = 1000000000 / 30;
    }
    *keyframeOut = keyframe;
    return 1;
}

int iosrpgm_webm_video_read_frame(
    iosrpgm_webm_video *dec, const unsigned char **yOut,
    const unsigned char **uOut, const unsigned char **vOut, int *yStrideOut,
    int *uStrideOut, int *vStrideOut, int *widthOut, int *heightOut,
    int64_t *ptsNsOut, int64_t *durationNsOut, int *keyframeOut,
    char *errorOut, size_t errorCap) {
    nestegg_packet *packet = NULL;
    int r;
    if (!dec) {
        set_error(errorOut, errorCap, "decoder is NULL");
        return -1;
    }
    for (;;) {
        unsigned int packet_track = 0;
        unsigned int chunk_count = 0;
        unsigned char *data = NULL;
        size_t len = 0;
        uint64_t pts = 0;
        uint64_t duration = 0;
        int keyframe = 0;
        int frame;
        r = nestegg_read_packet(dec->demux, &packet);
        if (r == 0) {
            /* End of stream: flush the decoder and drain any
             * frames it still holds. */
            vpx_codec_iter_t iter = NULL;
            vpx_image_t *img;
            if (dec->flushed) return 0;
            dec->flushed = 1;
            vpx_codec_decode(&dec->codec, NULL, 0, NULL, 0);
            img = vpx_codec_get_frame(&dec->codec, &iter);
            if (!img) return 0;
            if (img->fmt != VPX_IMG_FMT_I420) {
                set_error(errorOut, errorCap,
                          "video frame is not I420 (unsupported pixel "
                          "format)");
                return -1;
            }
            dec->frames_returned++;
            *yOut = img->planes[VPX_PLANE_Y];
            *uOut = img->planes[VPX_PLANE_U];
            *vOut = img->planes[VPX_PLANE_V];
            *yStrideOut = img->stride[VPX_PLANE_Y];
            *uStrideOut = img->stride[VPX_PLANE_U];
            *vStrideOut = img->stride[VPX_PLANE_V];
            *widthOut = (int)img->d_w;
            *heightOut = (int)img->d_h;
            /* Flushed frames have no packet timestamp: continue
             * from the last one. */
            *ptsNsOut = (int64_t)(dec->last_pts_ns +
                                   (dec->default_duration_ns > 0
                                        ? dec->default_duration_ns
                                        : 1000000000 / 30));
            dec->last_pts_ns = (uint64_t)*ptsNsOut;
            *durationNsOut = (int64_t)(dec->default_duration_ns > 0
                                            ? dec->default_duration_ns
                                            : 1000000000 / 30);
            *keyframeOut = 0;
            return 1;
        }
        if (r < 0) {
            set_error(errorOut, errorCap, "WebM demux error");
            return -1;
        }
        /* r == 1: a packet. Only video packets on our track matter. */
        if (nestegg_packet_track(packet, &packet_track) != 0 ||
            packet_track != dec->track) {
            nestegg_free_packet(packet);
            packet = NULL;
            continue;
        }
        if (nestegg_packet_count(packet, &chunk_count) != 0 ||
            chunk_count == 0) {
            nestegg_free_packet(packet);
            packet = NULL;
            continue;
        }
        /* A VP8/VP9 WebM packet is a single chunk holding one frame
         * in practice (ffmpeg-made files are unlaced). A laced
         * block would arrive as one packet with one chunk per
         * frame; only the first chunk is decoded here, same as the
         * VP8 behaviour before VP9 support. */
        if (nestegg_packet_data(packet, 0, &data, &len) != 0 || !data ||
            len == 0) {
            nestegg_free_packet(packet);
            packet = NULL;
            continue;
        }
        nestegg_packet_tstamp(packet, &pts);
        nestegg_packet_duration(packet, &duration);
        /* nestegg reports (uint64_t)-1 when a packet has no
         * duration; treat that as unknown. */
        if (duration == (uint64_t)-1) duration = 0;
        keyframe = nestegg_packet_has_keyframe(packet) == 1 ? 1 : 0;
        frame = decode_packet_to_frame(
            dec, data, len, pts, duration, keyframe, yOut, uOut, vOut,
            yStrideOut, uStrideOut, vStrideOut, widthOut, heightOut,
            ptsNsOut, durationNsOut, keyframeOut, errorOut, errorCap);
        nestegg_free_packet(packet);
        packet = NULL;
        if (frame != 0) return frame; /* 1 = frame, < 0 = fatal error. */
        /* frame == 0: invisible frame, keep reading. */
    }
}

/* ------------------------------------------------------------------ */
/* Vorbis audio                                                        */
/* ------------------------------------------------------------------ */

struct iosrpgm_webm_audio {
    FILE *file;
    nestegg *demux;
    unsigned int track;
    vorbis_info vi;
    vorbis_comment vc;
    vorbis_dsp_state vd;
    vorbis_block vb;
    int rate;
    int channels;
    /* Staged PCM from the last decoded packet: float** from
     * vorbis_synthesis_pcmout, consumed in chunks. */
    float **pcm;
    int pcm_count;
    int pcm_pos;
    int64_t pcm_pts_ns;
    uint64_t default_duration_ns;
    long packet_no;
    long packets_skipped;
};

iosrpgm_webm_audio *iosrpgm_webm_audio_open(const char *path, int *rateOut,
                                            int *channelsOut, char *errorOut,
                                            size_t errorCap) {
    iosrpgm_webm_audio *dec = NULL;
    int track;
    unsigned int header_count = 0;
    unsigned int i;
    if (!path) {
        set_error(errorOut, errorCap, "no file path");
        return NULL;
    }
    dec = (iosrpgm_webm_audio *)calloc(1, sizeof(*dec));
    if (!dec) {
        set_error(errorOut, errorCap, "out of memory");
        return NULL;
    }
    if (open_demux(path, &dec->file, &dec->demux, errorOut, errorCap) != 0) {
        free(dec);
        return NULL;
    }
    track = find_track(dec->demux, NESTEGG_TRACK_AUDIO, NESTEGG_CODEC_VORBIS);
    if (track < 0) {
        /* No Vorbis audio track — normal for a video-only movie.
         * Leave errorOut empty so the caller can tell it apart
         * from a real failure. */
        if (errorOut && errorCap > 0) errorOut[0] = '\0';
        nestegg_destroy(dec->demux);
        fclose(dec->file);
        free(dec);
        return NULL;
    }
    dec->track = (unsigned int)track;
    /* Vorbis headers live in the track's codec data (3 chunks: id,
     * comment, setup). Feed them to the decoder in order. */
    if (nestegg_track_codec_data_count(dec->demux, dec->track,
                                       &header_count) != 0 ||
        header_count < 3) {
        set_error(errorOut, errorCap,
                  "Vorbis audio track has no codec headers");
        nestegg_destroy(dec->demux);
        fclose(dec->file);
        free(dec);
        return NULL;
    }
    vorbis_info_init(&dec->vi);
    vorbis_comment_init(&dec->vc);
    for (i = 0; i < 3; i++) {
        unsigned char *data = NULL;
        size_t len = 0;
        ogg_packet op;
        if (nestegg_track_codec_data(dec->demux, dec->track, i, &data,
                                     &len) != 0 ||
            !data || len == 0) {
            set_error(errorOut, errorCap, "Vorbis codec header is missing");
            vorbis_comment_clear(&dec->vc);
            vorbis_info_clear(&dec->vi);
            nestegg_destroy(dec->demux);
            fclose(dec->file);
            free(dec);
            return NULL;
        }
        memset(&op, 0, sizeof(op));
        op.packet = data;
        op.bytes = (long)len;
        op.b_o_s = (i == 0) ? 1 : 0;
        op.e_o_s = 0;
        op.granulepos = 0;
        op.packetno = (ogg_int64_t)i;
        if (vorbis_synthesis_headerin(&dec->vi, &dec->vc, &op) != 0) {
            set_error(errorOut, errorCap,
                      "Vorbis codec header is invalid");
            vorbis_comment_clear(&dec->vc);
            vorbis_info_clear(&dec->vi);
            nestegg_destroy(dec->demux);
            fclose(dec->file);
            free(dec);
            return NULL;
        }
    }
    if (vorbis_synthesis_init(&dec->vd, &dec->vi) != 0 ||
        vorbis_block_init(&dec->vd, &dec->vb) != 0) {
        set_error(errorOut, errorCap,
                  "could not initialise Vorbis decoder");
        vorbis_comment_clear(&dec->vc);
        vorbis_info_clear(&dec->vi);
        nestegg_destroy(dec->demux);
        fclose(dec->file);
        free(dec);
        return NULL;
    }
    dec->rate = (int)dec->vi.rate;
    dec->channels = dec->vi.channels;
    if (dec->rate <= 0 || dec->channels <= 0) {
        set_error(errorOut, errorCap,
                  "Vorbis audio track has an invalid rate/channel count");
        vorbis_block_clear(&dec->vb);
        vorbis_dsp_clear(&dec->vd);
        vorbis_comment_clear(&dec->vc);
        vorbis_info_clear(&dec->vi);
        nestegg_destroy(dec->demux);
        fclose(dec->file);
        free(dec);
        return NULL;
    }
    {
        uint64_t default_duration = 0;
        if (nestegg_track_default_duration(dec->demux, dec->track,
                                           &default_duration) == 0) {
            dec->default_duration_ns = default_duration;
        }
    }
    if (rateOut) *rateOut = dec->rate;
    if (channelsOut) *channelsOut = dec->channels;
    return dec;
}

void iosrpgm_webm_audio_close(iosrpgm_webm_audio *dec) {
    if (!dec) return;
    if (dec->pcm_count > 0) vorbis_synthesis_read(&dec->vd, dec->pcm_count);
    vorbis_block_clear(&dec->vb);
    vorbis_dsp_clear(&dec->vd);
    vorbis_comment_clear(&dec->vc);
    vorbis_info_clear(&dec->vi);
    if (dec->demux) nestegg_destroy(dec->demux);
    if (dec->file) fclose(dec->file);
    free(dec);
}

long iosrpgm_webm_audio_read(iosrpgm_webm_audio *dec, short *out,
                             long maxFrames, int64_t *ptsNsOut) {
    long copied = 0;
    int64_t pts_ns = 0;
    if (!dec || !out || maxFrames <= 0) return -1;
    if (ptsNsOut) *ptsNsOut = 0;
    while (copied < maxFrames) {
        /* Serve from the staged PCM first. */
        if (dec->pcm_pos < dec->pcm_count) {
            long avail = dec->pcm_count - dec->pcm_pos;
            long want = maxFrames - copied;
            long n = avail < want ? avail : want;
            long f;
            int ch;
            if (copied == 0) {
                pts_ns = dec->pcm_pts_ns +
                         (int64_t)((double)dec->pcm_pos * 1000000000.0 /
                                   (double)dec->rate);
                if (ptsNsOut) *ptsNsOut = pts_ns;
            }
            for (f = 0; f < n; f++) {
                for (ch = 0; ch < dec->channels; ch++) {
                    float v = dec->pcm[ch][dec->pcm_pos + (int)f];
                    if (v > 1.0f) v = 1.0f;
                    if (v < -1.0f) v = -1.0f;
                    out[(copied + f) * dec->channels + ch] =
                        (short)(v * 32767.0f);
                }
            }
            dec->pcm_pos += (int)n;
            copied += n;
            if (dec->pcm_pos >= dec->pcm_count) {
                vorbis_synthesis_read(&dec->vd, dec->pcm_count);
                dec->pcm_count = 0;
                dec->pcm_pos = 0;
                dec->pcm = NULL;
            }
            continue;
        }
        /* Stage exhausted — decode the next audio packet. */
        for (;;) {
            nestegg_packet *packet = NULL;
            unsigned int packet_track = 0;
            unsigned int chunk_count = 0;
            unsigned char *data = NULL;
            size_t len = 0;
            uint64_t packet_pts = 0;
            ogg_packet op;
            int r = nestegg_read_packet(dec->demux, &packet);
            if (r == 0) return copied; /* End of stream. */
            if (r < 0) return copied > 0 ? copied : -1;
            if (nestegg_packet_track(packet, &packet_track) != 0 ||
                packet_track != dec->track) {
                nestegg_free_packet(packet);
                continue;
            }
            if (nestegg_packet_count(packet, &chunk_count) != 0 ||
                chunk_count == 0) {
                nestegg_free_packet(packet);
                continue;
            }
            if (nestegg_packet_data(packet, 0, &data, &len) != 0 || !data ||
                len == 0) {
                nestegg_free_packet(packet);
                continue;
            }
            nestegg_packet_tstamp(packet, &packet_pts);
            memset(&op, 0, sizeof(op));
            op.packet = data;
            op.bytes = (long)len;
            op.b_o_s = 0;
            op.e_o_s = 0;
            op.granulepos = -1;
            op.packetno = dec->packet_no++;
            if (vorbis_synthesis(&dec->vb, &op) != 0) {
                /* Bad packet — skip it, keep the stream going. */
                dec->packets_skipped++;
                nestegg_free_packet(packet);
                continue;
            }
            nestegg_free_packet(packet);
            vorbis_synthesis_blockin(&dec->vd, &dec->vb);
            dec->pcm_count = vorbis_synthesis_pcmout(&dec->vd, &dec->pcm);
            dec->pcm_pos = 0;
            dec->pcm_pts_ns = (int64_t)packet_pts;
            break; /* Back to the outer loop to serve the staged PCM. */
        }
        if (dec->pcm_count <= 0) {
            /* Packet decoded to nothing — read the next one. */
            dec->pcm_count = 0;
            dec->pcm_pos = 0;
            dec->pcm = NULL;
            continue;
        }
    }
    return copied;
}
