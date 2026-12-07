# VP8 decoding, vendored in-app (build 29)

iOS has no WebM demuxer and no VP8/VP9 decoder: WebKit rejects a
VP8 `.webm` with `NotSupportedError` and AVFoundation cannot even
open one. Before build 29 the video converter could only hand the
file to AVFoundation, so every VP8 movie failed with a "convert it
on a PC with ffmpeg" log line. This folder vendors the decoder so
the movie converts on the phone (see `MediaConverter.swift` —
`transcodeWebmToMp4`).

## What is here

- `libvpx/` — libvpx 1.15.0 (BSD-style license, `LICENSE`/`PATENTS`
  in that folder), VP8 decoder only. The whole tree is vendored
  except `vp9/`, `vp8/encoder/`, `examples/`, `test/`, `tools/`,
  `build/`, and `*.asm` — the same pattern as the vendored
  libvorbis/libogg under `Vorbis/` (whole libraries, not a
  hand-picked subset of files), so any header a decoder file
  includes is present. Only the files listed under "Compiled
  files" below are in the Xcode target; the rest is inert.
- `nestegg/` — libnestegg from Mozilla's mozilla-central
  (`media/libnestegg`, ISC license, `nestegg.h` + `nestegg.c`),
  the standard minimal WebM/EBML demuxer. Pure C, one file pair.
  Chosen over libwebm because it needs no C++/ObjC++ wrapper to
  reach from Swift, and over a hand-rolled EBML parser because it
  already handles lacing, cues, and the CodecPrivate split.
- `WebmVpxDecode.h` / `WebmVpxDecode.c` — the thin wrapper the app
  calls (exposed to Swift through the bridging header): nestegg
  demux + libvpx VP8 decode to I420 frames, and raw Vorbis packets
  decoded with the vendored libvorbis. Two independent handles
  (video, audio), each its own linear pass over the file.
- `generated/` — files libvpx's own tooling generates and Xcode
  cannot: `vpx_config.h`, `vpx_version.h`, the three `*_rtcd.h`
  headers, and `vpx_config.c`.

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

## Compiled files (the Xcode target)

The exact file list libvpx's own makefiles give for a
VP8-decoder-only build with this configuration (no asm, no
multithread, no postproc, no spatial resampling, no error
concealment):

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
  `intrapred.c`, `skin_detection.c`, `vpx_dsp_rtcd.c`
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
- `nestegg/nestegg.c`, `WebmVpxDecode.c`, `generated/vpx_config.c`

VP9 is deliberately not included: it would need the whole `vp9/`
tree, and the real file is VP8. A VP9 `.webm` still fails with the
PC ffmpeg fallback line in the log.

## Verification (on the VM, before the first device test)

The exact shipped subset + generated headers + arm64
`vpx_config.h` were compiled with gcc on Linux and linked into a
test harness that decodes ffmpeg-made VP8 WebMs through
`WebmVpxDecode.c`:

- VP8 + Vorbis, 640x360, 3 s @ 30 fps: 90 frames decoded, first
  frame Y-plane checksum identical to ffmpeg's own decode
  (28,817,319); audio 132,672 frames at 44,100 Hz mono.
- VP8 video-only, 320x240, 2 s @ 25 fps: 50 frames decoded,
  first-frame Y checksum identical to ffmpeg (9,375,362); audio
  correctly reported absent.

A green build proves compilation only. The on-device proof is
Jose's step: launch the game and check the title video plays with
no PC step, and that audio still converts in the same pass.
