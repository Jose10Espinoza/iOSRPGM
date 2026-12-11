# iOSRPGM for iOS

## Open source libraries

iOSRPGM is original code written for this app, plus the open-source
libraries below, used under their licenses. The full list — versions,
licenses, upstream URLs, and where each license text lives in this
repo — is in [`ATTRIBUTIONS.md`](ATTRIBUTIONS.md).

| Library | Version | License | Used for |
|---|---|---|---|
| ZIPFoundation | 0.9.19 | MIT | ZIP extraction for game imports |
| libogg | 1.3.5 | BSD | Native Vorbis decoder (with libvorbis) |
| libvorbis | 1.3.7 | BSD | Native Vorbis decoder — converts `.ogg` to `.m4a` at import |
| libvpx | 1.15.0 | BSD | VP8 decoder — title movie to `.mp4` at import |
| libnestegg | Mozilla mozilla-central | ISC | WebM demuxer for the VP8 decoder |
| BZip2 (libbzip2) | 1.0.8 | BSD-style | 7z extractor codec |
| Zstd | 1.5.6 | BSD | 7z extractor codec |
| LZMA SDK (7-Zip) | 25.01 | Public domain | 7z extractor core |
| ogg-vorbis-decoder | 0.1.19 | MIT | JavaScript Vorbis decoder, fallback in the audio shim |
| lz-string | 1.5.0 | MIT | Save-format compression (`LZString.swift`) |
