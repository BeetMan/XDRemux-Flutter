# XDRemux Conformance Report

> 历史文档，勿当现状。归档日期：2026-12-08；原始写作日期与适用范围见正文。

## Implementations

- **rust**
- **python**

## Per-sample summary

| Sample | Implementation | Tier 1 | Tier 2 | XMP | Notes |
|---|---|---|---|---|---|
| IMG20260707155054.heic | rust | pass | pass | pass |  |
| IMG20260707155054.heic | python | pass | pass | pass |  |
| IMG20260707155054_final.heic | rust | pass | pass | pass |  |
| IMG20260707155054_final.heic | python | pass | pass | pass |  |
| IMG20260707155054_oppo.heic | rust | pass | pass | pass |  |
| IMG20260707155054_oppo.heic | python | pass | pass | pass |  |
| IMG20260707155054_py.heic | rust | pass | pass | pass |  |
| IMG20260707155054_py.heic | python | pass | pass | pass |  |
| IMG20260711121521.heic | rust | pass | pass | pass |  |
| IMG20260711121521.heic | python | pass | pass | pass |  |
| IMG20260711121521_final.heic | rust | pass | pass | pass |  |
| IMG20260711121521_final.heic | python | pass | pass | pass |  |
| IMG20260711121521_oppo.heic | rust | pass | pass | pass |  |
| IMG20260711121521_oppo.heic | python | pass | pass | pass |  |
| IMG20260711121521_py.heic | rust | pass | pass | pass |  |
| IMG20260711121521_py.heic | python | pass | pass | pass |  |

## Detail

### IMG20260707155054.heic

- **rust**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

- **python**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

### IMG20260707155054_final.heic

- **rust**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

- **python**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

### IMG20260707155054_oppo.heic

- **rust**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

- **python**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

### IMG20260707155054_py.heic

- **rust**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

- **python**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

### IMG20260711121521.heic

- **rust**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

- **python**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

### IMG20260711121521_final.heic

- **rust**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

- **python**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

### IMG20260711121521_oppo.heic

- **rust**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

- **python**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

### IMG20260711121521_py.heic

- **rust**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```

- **python**:

```
# Conformance report

tolerance: 1e-6

passes: 14
differences: 0

## Passes
- lhdr.mode: equal
- lhdr.meta_floats: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- edr_scale: ≈equal (|Δ|=2.905e-10 ≤ 1e-6)
- family: equal
- iso_meta.gain_map_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.hdr_capacity_max: ≈equal (|Δ|=5.465e-8 ≤ 1e-6)
- iso_meta.channel_count: equal
- tmap.apple_62.md5: equal
- tmap.imageio_142.md5: equal
- tmap.iso21496.md5: equal
- xmp.hdrgm.gainMapMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- xmp.hdrgm.gainMapMin: equal
- xmp.hdrgm.hdrCapacityMax: ≈equal (|Δ|=3.633e-7 ≤ 1e-6)
- lhdr.container_status: equal

```
