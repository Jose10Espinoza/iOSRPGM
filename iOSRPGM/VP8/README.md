# VP8/VP9 decoding, vendored in-app (builds 29, 94)

iOS has no WebM demuxer and no VP8/VP9 decoder: WebKit rejects a
VP8 `.webm` with `NotSupportedError` and AVFoundation cannot even
open one. Before build 29 the video converter could only hand the
file to AVFoundation, so every VP8 movie failed with a "convert it
on a PC with ffmpeg" log line. This folder vendors the decoder so
the movie converts on the phone (see `MediaConverter.swift` —
`transcodeWebmToMp4`). Build 94 added the VP9 decoder the same way,
so VP9 movies convert on the phone too instead of taking the PC
ffmpeg fallback.

## What is here

- `libvpx/` — libvpx 1.15.0 (BSD-style license, `LICENSE`/`PATENTS`
  in that folder), VP8 and VP9 decoders (VP9 added in build 94).
  The whole tree is vendored except `vp8/encoder/`,
  `vp9/encoder/`, `examples/`, `test/`, `tools/`, `build/`, and
  `*.asm` — the same pattern as the vendored libvorbis/libogg under
  `Vorbis/` (whole libraries, not a hand-picked subset of files), so
  any header a decoder file includes is present. Only the files
  listed under "Compiled files" below are in the Xcode target; the
  rest is inert.
- `nestegg/` — libnestegg from Mozilla's mozilla-central
  (`media/libnestegg`, ISC license, `nestegg.h` + `nestegg.c`),
  the standard minimal WebM/EBML demuxer. Pure C, one file pair.
  Chosen over libwebm because it needs no C++/ObjC++ wrapper to
  reach from Swift, and over a hand-rolled EBML parser because it
  already handles lacing, cues, and the CodecPrivate split.
- `WebmVpxDecode.h` / `WebmVpxDecode.c` — the thin wrapper the app
  calls (exposed to Swift through the bridging header): nestegg
  demux + libvpx VP8/VP9 decode to I420 frames, and raw Vorbis packets
  decoded with the vendored libvorbis. Two independent handles
  (video, audio), each its own linear pass over the file. The video
  handle picks the decoder from the track's codec ID
  (`NESTEGG_CODEC_VP8` → `vpx_codec_vp8_dx()`,
  `NESTEGG_CODEC_VP9` → `vpx_codec_vp9_dx()`); a file with neither
  returns NULL with an empty error, as before. This is
  decode-for-conversion only: the frames feed the existing
  transcode path, not playback.
- `generated/` — files libvpx's own tooling generates and Xcode
  cannot: `vpx_config.h`, `vpx_version.h`, the four `*_rtcd.h`
  headers (`vpx_dsp_rtcd.h`, `vp8_rtcd.h`, `vpx_scale_rtcd.h`,
  and `vp9_rtcd.h`, added in build 94), and `vpx_config.c`.

## How the generated files were made

The configure run (on a Linux VM, libvpx 1.15.0):

```
./configure --target=x86_64-linux-gcc --enable-external-build \
  --disable-examples --disable-tools --disable-docs \
  --disable-unit-tests --disable-webm-io \
  --disable-vp9 --disable-vp8-encoder --disable-vp9-encoder \
  --enable-vp8-decoder --disable-multithread \
  --disable-postproc --disable-vp9-postproc \
  --disable-runtime-cpu-detect --disable-spatial-resampling \
  --disable-error-concealment \
  --disable-mmx --disable-sse --disable-sse2 --disable-sse3 \
  --disable-ssse3 --disable-sse4_1 --disable-avx --disable-avx2 \
  --disable-avx512
```

`--enable-external-build` only skips the assembler detection (there
is no assembler to run — every SIMD extension is disabled, so the
build is pure C). That run produced the real `vpx_config.h`,
`vpx_version.h` (via `build/make/version.sh`), and the
`config.mk` that `rtcd.pl` reads.

The shipped `vpx_config.h` is that generated file with only the
architecture defines flipped for arm64 iOS (`VPX_ARCH_ARM` /
`VPX_ARCH_AARCH64` = 1, `VPX_ARCH_X86_64` = 0, `CONFIG_PIC` = 1,
`CONFIG_EXTERNAL_BUILD` = 0, `CONFIG_LIBYUV` = 0 — none of those
three is referenced by the decoder sources). The three `*_rtcd.h`
headers were generated from the same feature selection with
`rtcd.pl --arch=arm64` and every NEON/SVE extension disabled:

```
perl build/make/rtcd.pl --arch=arm64 --sym=vpx_dsp_rtcd \
  --config=rtcd-arm64.mk --disable-neon --disable-neon-asm \
  --disable-neon-dotprod --disable-neon-i8mm --disable-sve --disable-sve2 \
  vpx_dsp/vpx_dsp_rtcd_defs.pl > vpx_dsp_rtcd.h
perl build/make/rtcd.pl --arch=arm64 --sym=vp8_rtcd \
  --config=rtcd-arm64.mk --disable-neon --disable-neon-asm \
  --disable-neon-dotprod --disable-neon-i8mm --disable-sve --disable-sve2 \
  vp8/common/rtcd_defs.pl > vp8_rtcd.h
perl build/make/rtcd.pl --arch=arm64 --sym=vpx_scale_rtcd \
  --config=rtcd-arm64.mk --disable-neon --disable-neon-asm \
  --disable-neon-dotprod --disable-neon-i8mm --disable-sve --disable-sve2 \
  vpx_scale/vpx_scale_rtcd.pl > vpx_scale_rtcd.h
```

(`rtcd-arm64.mk` is the `key=yes/no` file those runs read; it is
shipped in `generated/` alongside the headers.)

## VP9 (build 94)

The VP9 decoder was vendored the same way: the whole `vp9/` tree
was copied into `libvpx/vp9/` with the same exclusions
(`vp9/encoder/`, `*.asm`), and libvpx's configure was re-run on
the VM with the VP9 decoder enabled — the same flags as the VP8
run above, except `--enable-vp9-decoder` in place of
`--disable-vp9`:

```
./configure --target=x86_64-linux-gcc --enable-external-build \
  --disable-examples --disable-tools --disable-docs \
  --disable-unit-tests --disable-webm-io \
  --disable-vp9-encoder --disable-vp8-encoder \
  --enable-vp8-decoder --enable-vp9-decoder --disable-multithread \
  --disable-postproc --disable-vp9-postproc \
  --disable-runtime-cpu-detect --disable-spatial-resampling \
  --disable-error-concealment \
  --disable-mmx --disable-sse --disable-sse2 --disable-sse3 \
  --disable-ssse3 --disable-sse4_1 --disable-avx --disable-avx2 \
  --disable-avx512
```

That run's `vpx_config.h` differs from the VP8-only one in exactly
two feature defines (`CONFIG_VP9_DECODER` and `CONFIG_VP9`, both
0 → 1); `CONFIG_VP9_HIGHBITDEPTH` stays 0, so no high-bit-depth
paths are compiled. The shipped `vpx_config.h` is that file with
the same arm64 flips as the VP8 one, and its header comment says
so. `vpx_config.c`'s build string now reads "VP8 + VP9 decoders".

The four `*_rtcd.h` headers were regenerated from the same
feature selection (`CONFIG_VP9_DECODER=yes`, `CONFIG_VP9=yes` in
`rtcd-arm64.mk`), with the new `vp9_rtcd.h` from
`vp9/common/vp9_rtcd_defs.pl`:

```
perl build/make/rtcd.pl --arch=arm64 --sym=vp9_rtcd \
  --config=rtcd-arm64.mk --disable-neon --disable-neon_asm \
  --disable-neon_dotprod --disable-neon_i8mm --disable-sve --disable-sve2 \
  vp9/common/vp9_rtcd_defs.pl > vp9_rtcd.h
```

GOTCHA — the `--disable-*` names must use underscores, not
dashes. `rtcd.pl` matches them literally against the extension
names in the defs files (`neon_dotprod`, `neon_i8mm`), so the
dashed forms in the VP8 commands above (`--disable-neon-dotprod`,
`--disable-neon-i8mm`) silently fail to disable anything. That
was harmless for VP8: no VP8-selected function has a
`neon_dotprod`/`neon_i8mm` variant, so the shipped VP8 headers
still resolve everything to `_c`. For VP9 it is not harmless —
with the dashed flags, `vpx_convolve8` and friends resolve to
`vpx_convolve8_neon_i8mm`, a symbol no compiled file defines,
which would fail at link time on iOS. The VP9 regeneration
re-ran all four headers with the underscore flags; verified
afterwards that every `#define` in all four headers resolves to a
`_c` implementation. (`vp8_rtcd.h` is byte-identical to the VP8
run; `vpx_scale_rtcd.h` gains the `vpx_extend_frame_borders`,
`vpx_extend_frame_inner_borders`, and `vpx_yv12_copy_frame`
entries VP9 uses; `vpx_dsp_rtcd.h` gains the convolve / inverse
transform / loopfilter entries.)

The compiled file list for the new configuration comes from
libvpx's own makefiles the same way as the VP8 list: the expanded
`CODEC_SRCS-yes` for the configure run above (81 `.c` files for
the `x86_64-linux-gcc` run), minus the two x86_64-host-only files
`vp8/common/x86/loopfilter_x86.c` and
`vp8/common/x86/vp8_asm_stubs.c` (selected by
`VPX_ARCH_X86$(VPX_ARCH_X86_64)`, not compiled for arm64), plus
`vpx_ports/aarch64_cpudetect.c` (selected by `VPX_ARCH_AARCH64`;
the x86_64 run does not list it). The full list — 80 libvpx
`.c` files, plus `nestegg/nestegg.c` and `WebmVpxDecode.c` — is
in `~/workspace/goals/rpg-maker-mv-mz-player-for-iphone/hidden_files/vp9-file-list.md`.
New vs the VP8-only build (32 files): the 29 `vp9/` `.c` files
plus `vpx_dsp/inv_txfm.c`, `vpx_dsp/loopfilter.c`, and
`vpx_dsp/vpx_convolve.c` (all three gated on `CONFIG_VP9` in
`vpx_dsp/vpx_dsp.mk`).

## Compiled files (the Xcode target)

The exact file list libvpx's own makefiles give for a
VP8+VP9-decoder build with this configuration (no asm, no
multithread, no postproc, no spatial resampling, no error
concealment) — the full list is in
`~/workspace/goals/rpg-maker-mv-mz-player-for-iphone/hidden_files/vp9-file-list.md`:

- `vpx/src/vpx_codec.c`, `vpx_decoder.c`, `vpx_encoder.c`,
  `vpx_image.c`
- `vpx_mem/vpx_mem.c`
- `vpx_ports/aarch64_cpudetect.c` — required even with runtime
  CPU detection off: the generated `setup_rtcd_internal()` calls
  `arm_cpu_caps()` unconditionally (with detection off it just
  returns 0).
- `vpx_scale/generic/yv12config.c`, `generic/yv12extend.c`,
  `vpx_scale_rtcd.c`
- `vpx_dsp/prob.c`, `bitreader.c`, `bitreader_buffer.c`,
  `intrapred.c`, `skin_detection.c`, `vpx_dsp_rtcd.c`, plus the
  three VP9 additions: `inv_txfm.c`, `loopfilter.c`,
  `vpx_convolve.c`
- `vpx_util/vpx_thread.c`, `vpx_write_yuv_frame.c`
- `vp8/vp8_dx_iface.c`
- `vp8/decoder/dboolhuff.c`, `decodemv.c`, `decodeframe.c`,
  `detokenize.c`, `onyxd_if.c`
- `vp8/common/alloccommon.c`, `blockd.c`, `dequantize.c`,
  `entropy.c`, `entropymode.c`, `entropymv.c`, `extend.c`,
  `filter.c`, `findnearmv.c`, `generic/systemdependent.c`,
  `idct_blk.c`, `idctllm.c`, `vp8_loopfilter.c`,
  `loopfilter_filters.c`, `mbpitch.c`, `modecont.c`,
  `quant_common.c`, `reconinter.c`, `reconintra.c`,
  `reconintra4x4.c`, `setupintrarecon.c`, `swapyv12buffer.c`,
  `treecoder.c`, `rtcd.c`
- `vp9/vp9_dx_iface.c`, `vp9_iface_common.c`
- `vp9/decoder/vp9_decodeframe.c`, `vp9_decodemv.c`,
  `vp9_decoder.c`, `vp9_detokenize.c`, `vp9_dsubexp.c`,
  `vp9_job_queue.c`
- `vp9/common/vp9_alloccommon.c`, `vp9_blockd.c`,
  `vp9_common_data.c`, `vp9_entropy.c`, `vp9_entropymode.c`,
  `vp9_entropymv.c`, `vp9_filter.c`, `vp9_frame_buffers.c`,
  `vp9_idct.c`, `vp9_loopfilter.c`, `vp9_mvref_common.c`,
  `vp9_pred_common.c`, `vp9_quant_common.c`, `vp9_reconinter.c`,
  `vp9_reconintra.c`, `vp9_rtcd.c`, `vp9_scale.c`, `vp9_scan.c`,
  `vp9_seg_common.c`, `vp9_thread_common.c`, `vp9_tile_common.c`
- `nestegg/nestegg.c`, `WebmVpxDecode.c`, `generated/vpx_config.c`

## Verification (on the VM, before the first device test)

The exact shipped subset + generated headers + arm64
`vpx_config.h` were compiled with gcc on Linux and linked into a
test harness that decodes ffmpeg-made VP8 and VP9 WebMs through
`WebmVpxDecode.c` (harness and test files kept at
`hidden_files/b94-vp9-verify/` in the goal workspace). The harness
reports frame counts, dimensions, and the first frame's Y-plane
byte sum; ffmpeg's own decode of the same file is the reference.

VP8 (build 29; the VP8 + Vorbis case re-verified in build 94 as a
regression check, identical numbers):

- VP8 + Vorbis, 640x360, 3 s @ 30 fps: 90 frames decoded, first
  frame Y-plane checksum identical to ffmpeg's own decode
  (28,817,319); audio 132,672 frames at 44,100 Hz mono.
- VP8 video-only, 320x240, 2 s @ 25 fps: 50 frames decoded,
  first-frame Y checksum identical to ffmpeg (9,375,362); audio
  correctly reported absent.

VP9 (build 94):

- VP9 + Vorbis, 640x360, 3 s @ 30 fps: 90 frames decoded, first
  frame Y-plane checksum identical to ffmpeg's own decode
  (28,816,981); audio 132,672 frames at 44,100 Hz mono.
- VP9 video-only, 320x240, 2 s @ 25 fps: 50 frames decoded,
  first-frame Y checksum identical to ffmpeg (9,375,699); audio
  correctly reported absent (NULL with an empty error).
- Vorbis-only WebM (no video track): video open returns NULL with
  an empty error, audio decodes 88,640 frames at 44,100 Hz mono —
  the no-track path still works.

(The VP9 first-frame checksums differ slightly from the VP8 ones
because the two encoders encode frame 0 differently; the check
that matters is harness == ffmpeg for the same file, which holds
for all three video files.)

A green build proves compilation only. The on-device proof is
Jose's step: launch the game and check the title video plays with
no PC step, and that audio still converts in the same pass — now
for VP9 movies as well as VP8 ones.
