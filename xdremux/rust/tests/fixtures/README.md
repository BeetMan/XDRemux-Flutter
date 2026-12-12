`apple_live_flat_red.heic` is a synthetic 64x64 test fixture derived from
`heif-oxide`'s MIT/Apache-2.0 `testdata/flat_red_64.heic`, with a synthetic
Apple MakerNote/Exif Live Photo content identifier added for pair-validation
tests. It is small and contains no personal or third-party photograph imagery.
The heif-oxide MIT license notice is retained in `LICENSE-heif-oxide-MIT`.

`mono64-lossless.h265` / `.y` and `mono65x67-lossless.h265` / `.y` are
synthetic monochrome HEVC fixtures generated locally with x265 `--input-csp
i400 --lossless` from procedural luma planes. They contain no photographic
content; the odd-sized pair exercises HEVC conformance-window cropping.

`main10-chroma-qpneg-64x64.h265` / `.yuv` are synthetic 64x64 10-bit 4:2:0
HEVC planes generated locally from procedural samples. The stream uses x265
CQP 0 with Cb/Cr QP offsets of -12, so correct decoding requires the negative
QP range introduced by 10-bit QpBdOffset. The `.yuv` reference is FFmpeg's
little-endian planar 10-bit decode of that stream; neither file contains
photographic content.
