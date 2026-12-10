# Open Source Attributions

iOSRPGM is original code written for this app, plus the open-source
libraries below, used under their licenses. This file lists libraries
only — it names no other app or product.

| Library | Version | License | Upstream | License text in this repo |
|---|---|---|---|---|
| ZIPFoundation | 0.9.19 | MIT | https://github.com/weichsel/ZIPFoundation | `RPGMakerPlayer/ZIPFoundation/LICENSE` |
| libogg | 1.3.5 | BSD (Xiph) | https://xiph.org/ogg/ | `RPGMakerPlayer/Vorbis/libogg-1.3.5/COPYING` |
| libvorbis | 1.3.7 | BSD (Xiph) | https://xiph.org/vorbis/ | `RPGMakerPlayer/Vorbis/libvorbis-1.3.7/COPYING` |
| libvpx | 1.15.0 | BSD | https://www.webmproject.org/code/ | `RPGMakerPlayer/VP8/libvpx/LICENSE` (+ `PATENTS`) |
| libnestegg | (Mozilla mozilla-central) | ISC | https://hg.mozilla.org/mozilla-central/file/tip/media/libnestegg | `RPGMakerPlayer/VP8/nestegg/LICENSE` |
| BZip2 (libbzip2) | 1.0.8 | BSD-style | https://sourceware.org/bzip2/ | `RPGMakerPlayer/SevenZip/BZip2/LICENSE` |
| Zstd (`zstddeclib.c`) | 1.5.6 | BSD (dual BSD/GPLv2; BSD chosen) | https://github.com/facebook/zstd | `RPGMakerPlayer/SevenZip/ZSTD-LICENSE` |
| LZMA SDK (7-Zip) | 25.01 | Public domain | https://www.7-zip.org/sdk.html | None needed (public domain); provenance in `RPGMakerPlayer/SevenZip/README.md` |
| ogg-vorbis-decoder | 0.1.19 | MIT | https://github.com/eshaz/wasm-audio-decoders | `RPGMakerPlayer/OggVorbis/LICENSE` |
| lz-string | 1.5.0 | MIT | https://github.com/pieroxy/lz-string | Full MIT text below; notice in `RPGMakerPlayer/LZString.swift` header |

## What each library does here

- **ZIPFoundation** — ZIP extraction for game imports.
- **libogg + libvorbis** — the native Vorbis decoder that converts `.ogg`
  audio to `.m4a` at import (build 18).
- **libvpx + libnestegg** — the VP8 decoder (libvpx) and WebM demuxer
  (libnestegg) that convert the title movie to `.mp4` at import (build 29).
- **BZip2, Zstd, LZMA SDK** — the 7z extractor's codecs (build 42).
- **ogg-vorbis-decoder** — the JavaScript Vorbis decoder used as a
  fallback by the audio shim (`GameAudio.swift`).
- **lz-string** — `RPGMakerPlayer/LZString.swift` is a Swift
  transliteration of pieroxy/lz-string 1.5.0's base64/UTF16
  compress/decompress. It is kept as-is (not rewritten) because the
  engine's save format *is* this algorithm — a different implementation
  would produce bytes the engine cannot read.

## MIT License (lz-string)

Copyright (c) 2013 pieroxy

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
