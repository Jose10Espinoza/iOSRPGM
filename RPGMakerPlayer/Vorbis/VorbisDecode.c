/* Streaming Ogg Vorbis decode via libvorbis (vorbisfile), for
 * AudioConverter. The game ships .ogg audio; iOS has no Vorbis
 * decoder, so the WASM decoder in a hidden WKWebView was doing
 * this job — one file at a time, with a base64 round-trip through
 * JS for every track. This does the same decode in native code:
 * no JS bridge, no base64, no temp WAV file, and each handle is
 * independent, so several files can decode in parallel.
 *
 * The decoder reads from memory the caller owns (the .ogg Data in
 * Swift) and yields int16 PCM in chunks, so a long track never
 * sits in memory whole — the converter feeds each chunk straight
 * to the AAC encoder.
 *
 * libvorbis 1.3.7 + libogg 1.3.5, BSD-style license, vendored
 * under Vorbis/ (COPYING files in each folder). No configure step:
 * on Apple platforms libogg's os_types.h defines its own types,
 * and libvorbis needs no config.h — nothing here depends on a
 * generated config_types.h.
 */

#include "VorbisDecode.h"

#include <stdlib.h>
#include <string.h>
#include <vorbis/codec.h>
#include <vorbis/vorbisfile.h>

/* The datasource vorbisfile reads from: a memory buffer. */
typedef struct {
    const unsigned char *data;
    size_t len;
    size_t pos;
} MemFile;

struct iosrpgm_ogg_decoder {
    OggVorbis_File vf;
    MemFile *mem;
    int channels;
    int bitstream;
};

static size_t mem_read(void *ptr, size_t size, size_t nmemb, void *ds) {
    MemFile *mem = (MemFile *)ds;
    size_t want = size * nmemb;
    size_t avail = mem->len - mem->pos;
    size_t n = want < avail ? want : avail;
    if (n > 0) {
        memcpy(ptr, mem->data + mem->pos, n);
        mem->pos += n;
    }
    return size == 0 ? 0 : n / size;
}

static int mem_seek(void *ds, ogg_int64_t offset, int whence) {
    MemFile *mem = (MemFile *)ds;
    ogg_int64_t target;
    switch (whence) {
        case SEEK_SET: target = offset; break;
        case SEEK_CUR: target = (ogg_int64_t)mem->pos + offset; break;
        case SEEK_END: target = (ogg_int64_t)mem->len + offset; break;
        default: return -1;
    }
    if (target < 0 || (ogg_uint64_t)target > mem->len) return -1;
    mem->pos = (size_t)target;
    return 0;
}

/* ov_clear calls this exactly once for a successfully opened
 * stream; it owns freeing the MemFile. On an open failure the
 * caller frees it instead (see iosrpgm_ogg_open). */
static int mem_close(void *ds) {
    free(ds);
    return 0;
}

static long mem_tell(void *ds) {
    return (long)((MemFile *)ds)->pos;
}

iosrpgm_ogg_decoder *iosrpgm_ogg_open(const unsigned char *data, size_t len,
                                      int *sampleRateOut, int *channelsOut) {
    if (!data || len == 0) return NULL;
    iosrpgm_ogg_decoder *dec = (iosrpgm_ogg_decoder *)calloc(1, sizeof(*dec));
    if (!dec) return NULL;
    dec->mem = (MemFile *)malloc(sizeof(MemFile));
    if (!dec->mem) {
        free(dec);
        return NULL;
    }
    dec->mem->data = data;
    dec->mem->len = len;
    dec->mem->pos = 0;
    dec->bitstream = 0;

    ov_callbacks callbacks;
    callbacks.read_func = mem_read;
    callbacks.seek_func = mem_seek;
    callbacks.close_func = mem_close;
    callbacks.tell_func = mem_tell;

    /* ov_open_callbacks returns < 0 without taking ownership of
     * the datasource, so free the MemFile here on failure. On
     * success ov_clear (via iosrpgm_ogg_close) calls mem_close. */
    if (ov_open_callbacks(dec->mem, &dec->vf, NULL, 0, callbacks) < 0) {
        free(dec->mem);
        free(dec);
        return NULL;
    }
    vorbis_info *info = ov_info(&dec->vf, -1);
    if (!info || info->channels <= 0 || info->rate <= 0) {
        ov_clear(&dec->vf);
        free(dec);
        return NULL;
    }
    dec->channels = info->channels;
    if (sampleRateOut) *sampleRateOut = (int)info->rate;
    if (channelsOut) *channelsOut = info->channels;
    return dec;
}

long iosrpgm_ogg_read(iosrpgm_ogg_decoder *dec, short *out, long maxFrames) {
    if (!dec || !out || maxFrames <= 0) return -1;
    long frameSize = dec->channels * 2;
    long wanted = maxFrames * frameSize;
    long got = 0;
    long holes = 0;
    while (got < wanted) {
        /* word=2 (16-bit), sgned=1, bigendianp=0 (little-endian,
         * matching AVAudioFormat int16 on iOS). ov_read returns
         * bytes; 0 is end of stream. OV_HOLE is one corrupt
         * packet in an otherwise good stream: skip it and keep
         * decoding (a hole used to fail the whole file), giving
         * up only after many consecutive holes with no progress
         * so a garbage stream cannot spin forever. OV_EBADLINK /
         * OV_EINVAL are still fatal. */
        long n = ov_read(&dec->vf, (char *)out + got, (int)(wanted - got),
                         0, 2, 1, &dec->bitstream);
        if (n == OV_HOLE) {
            if (++holes > 16) return -1;
            continue;
        }
        if (n < 0) return -1;
        holes = 0;
        if (n == 0) break;
        got += n;
    }
    return got / frameSize;
}

void iosrpgm_ogg_close(iosrpgm_ogg_decoder *dec) {
    if (!dec) return;
    ov_clear(&dec->vf);
    free(dec);
}
