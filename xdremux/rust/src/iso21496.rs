//! ISO 21496-1 HDR metadata construction.
//!
//! Builds the standardized `hdrgm:*` XMP metadata block and tmap payloads
//! from EDR scale projections. Two tmap payload formats are supported:
//!
//! | Format | Size | Use case |
//! |--------|------|----------|
//! | Apple baseline | 62 bytes | Clean ISO output |
//! | ImageIO-native | 142 bytes | OPPO Gallery compatibility |
//!
//! Also handles UHDR 20-float info parsing and reverse construction.

// ---------------------------------------------------------------------------
// Public types
// ---------------------------------------------------------------------------

/// ISO 21496-1 gain map metadata in linear domain.
///
/// Per-channel fields are `Vec<f32>` with length equal to `channel_count`.
#[derive(Debug, Clone, PartialEq)]
pub struct IsoMeta {
    pub gain_map_min: Vec<f32>,
    pub gain_map_max: Vec<f32>,
    pub gamma: Vec<f32>,
    pub offset_sdr: Vec<f32>,
    pub offset_hdr: Vec<f32>,
    pub hdr_capacity_min: f32,
    pub hdr_capacity_max: f32,
    pub base_rendition_is_hdr: bool,
    pub scale: f32,
    pub channel_count: usize,
    pub use_base_color_space: bool,
}

/// Parsed OPPO UHDR 20-float info block.
#[derive(Debug, Clone)]
pub struct OppoUhdrInfo {
    pub ratio_min: [f32; 3],
    pub ratio_max: [f32; 3],
    pub gamma: [f32; 3],
    pub epsilon_sdr: [f32; 3],
    pub epsilon_hdr: [f32; 3],
    pub display_ratio_sdr: f32,
    pub display_ratio_hdr: f32,
    pub scale: f32,
    pub base_image_type: f32,
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Safe log2: returns 0.0 for values ≤ 0.
fn safe_log2(v: f32) -> f32 {
    if v > 0.0 {
        v.log2()
    } else {
        0.0
    }
}

fn make_vector3(value: &[f32], default: f32) -> [f32; 3] {
    let mut result = [default; 3];
    for (i, &v) in value.iter().enumerate().take(3) {
        result[i] = v;
    }
    result
}

// ---------------------------------------------------------------------------
// UHDR 20-float parsing
// ---------------------------------------------------------------------------

/// Parse the confirmed 20-float OPPO UHDR info layout.
///
/// Field layout:
/// ```text
/// [0..2]  = ratioMin
/// [3]     = padding
/// [4..6]  = ratioMax
/// [7..9]  = gamma
/// [10..12] = epsilonSdr
/// [13..15] = epsilonHdr
/// [16]    = displayRatioSdr
/// [17]    = displayRatioHdr
/// [18]    = scale
/// [19]    = baseImageType
/// ```
pub fn parse_oppo_uhdr_info(floats: &[f32]) -> Result<OppoUhdrInfo, String> {
    if floats.len() < 20 {
        return Err(format!(
            "local.uhdr.gainmap.info must contain at least 20 float32 values (got {})",
            floats.len()
        ));
    }

    Ok(OppoUhdrInfo {
        ratio_min: [floats[0], floats[1], floats[2]],
        ratio_max: [floats[4], floats[5], floats[6]],
        gamma: [floats[7], floats[8], floats[9]],
        epsilon_sdr: [floats[10], floats[11], floats[12]],
        epsilon_hdr: [floats[13], floats[14], floats[15]],
        display_ratio_sdr: floats[16],
        display_ratio_hdr: floats[17],
        scale: floats[18],
        base_image_type: floats[19],
    })
}

// ---------------------------------------------------------------------------
// ISO metadata construction
// ---------------------------------------------------------------------------

/// Reject UHDR gain-map parameters that cannot form a valid ISO 21496-1
/// `tmap`, while the values are still in the ratio domain the 20-float block
/// stores them in.
///
/// This mirrors the upstream (21Z121Z1/XDRemux) "reversed per-channel gain
/// ranges" fix, with the port's tolerance for unset values: OPPO sources and
/// the synthetic-HDR path can carry an all-zero 20-float block, where `0` means
/// "not provided" and historical code maps it to `log2 -> 0` (no boost). Such
/// blocks must keep converting, so only these cases are refused:
///
/// - non-finite ratio, gamma or offset values;
/// - a channel whose *positive* bounds are inverted (`ratio_max < ratio_min`),
///   which would serialize as `gain_map_max < gain_map_min`;
/// - negative gamma.
///
/// A zero gamma is tolerated for the same legacy reason. It means "unset", and
/// [`build_iso_metadata_from_uhdr`] writes it as 1.
fn validate_uhdr_gain_parameters(info: &OppoUhdrInfo) -> Result<(), String> {
    for channel in 0..3 {
        let min = info.ratio_min[channel];
        let max = info.ratio_max[channel];
        if !min.is_finite() || !max.is_finite() {
            return Err(format!(
                "non-finite UHDR gain-map ratio for channel {channel}: min {min}, max {max}"
            ));
        }
        // Zero/negative bounds are legacy "unset" markers; only an inverted
        // pair of real (positive) bounds is the bug this guard exists for.
        if min > 0.0 && max > 0.0 && max < min {
            return Err(format!(
                "reversed UHDR gain-map range for channel {channel}: max {max} < min {min}"
            ));
        }
        let gamma = info.gamma[channel];
        if !gamma.is_finite() || gamma < 0.0 {
            return Err(format!(
                "invalid UHDR gain-map gamma for channel {channel}: {gamma} (must be finite and >= 0)"
            ));
        }
        if !info.epsilon_sdr[channel].is_finite() || !info.epsilon_hdr[channel].is_finite() {
            return Err(format!(
                "invalid UHDR gain-map offset for channel {channel} (must be finite)"
            ));
        }
    }
    for (name, value) in [
        ("display_ratio_sdr", info.display_ratio_sdr),
        ("display_ratio_hdr", info.display_ratio_hdr),
        ("scale", info.scale),
    ] {
        if !value.is_finite() {
            return Err(format!("invalid UHDR {name}: {value} (must be finite)"));
        }
    }
    Ok(())
}

/// Validate an assembled ISO 21496-1 gain-map metadata set before it reaches a
/// `tmap` writer or an XMP block.
///
/// Checks the invariants a byte-level writer cannot repair: every channel
/// field must cover `channel_count`, bounds and gamma must be finite, gamma's
/// numerator must not be 0 (ISO 21496-1 C.2.3), the upper bound must not be
/// below the lower bound, headroom and scale must be finite, and the two
/// headrooms must not be equal (C.2.3). Trailing values beyond `channel_count`
/// are ignored, matching how [`make_imageio_native_tmap_payload`] and
/// [`make_iso21496_metadata_payload`] read per-channel fields.
///
/// [`build_iso_metadata`] maps the zero-boost LHDR case (EDR scale 1) onto
/// a placeholder alternate headroom before writing, so its output passes
/// this validation by construction.
pub fn validate_iso_meta(meta: &IsoMeta) -> Result<(), String> {
    if meta.channel_count == 0 || meta.channel_count > 3 {
        return Err(format!(
            "ISO gain-map channel count must be 1..=3, got {}",
            meta.channel_count
        ));
    }
    if !meta.hdr_capacity_min.is_finite()
        || !meta.hdr_capacity_max.is_finite()
        || !meta.scale.is_finite()
    {
        return Err("ISO gain-map headroom and scale must be finite".into());
    }
    if meta.hdr_capacity_min == meta.hdr_capacity_max {
        return Err("ISO gain-map base and alternate headrooms must not be equal".into());
    }

    let channel_fields: [(&str, &Vec<f32>); 5] = [
        ("gain_map_min", &meta.gain_map_min),
        ("gain_map_max", &meta.gain_map_max),
        ("gamma", &meta.gamma),
        ("offset_sdr", &meta.offset_sdr),
        ("offset_hdr", &meta.offset_hdr),
    ];
    for (name, values) in channel_fields {
        if values.len() < meta.channel_count {
            return Err(format!(
                "ISO gain-map {name} has {} values, expected at least {}",
                values.len(),
                meta.channel_count
            ));
        }
    }

    for channel in 0..meta.channel_count {
        let gain_min = meta.gain_map_min[channel];
        let gain_max = meta.gain_map_max[channel];
        let gamma = meta.gamma[channel];
        if !gain_min.is_finite() || !gain_max.is_finite() {
            return Err(format!(
                "ISO gain-map bounds for channel {channel} must be finite \
                 (min {gain_min}, max {gain_max})"
            ));
        }
        if gain_max < gain_min {
            return Err(format!(
                "reversed ISO gain-map range for channel {channel}: max {gain_max} < min {gain_min}"
            ));
        }
        if !gamma.is_finite() || gamma <= 0.0 {
            return Err(format!(
                "ISO gain-map gamma for channel {channel} must be finite and > 0, got {gamma}"
            ));
        }
        if !meta.offset_sdr[channel].is_finite() || !meta.offset_hdr[channel].is_finite() {
            return Err(format!(
                "ISO gain-map offsets for channel {channel} must be finite"
            ));
        }
    }
    Ok(())
}

/// Build ISO 21496-1 metadata from UHDR 20-float info block.
///
/// Unset values in the block become values C.2.3 accepts:
///
/// - gamma `0` is written as `1`;
/// - when the two headrooms come out equal (for example `display_ratio_hdr`
///   is `0` or below `1`), the alternate headroom is the largest
///   `gain_map_max`, as libultrahdr derives capacity from max content boost.
///   If that is not above the base headroom either, the map has no boost and
///   the alternate headroom is the base headroom plus 1. A zero-gain map
///   still renders the SDR base at any headroom.
pub fn build_iso_metadata_from_uhdr(floats: &[f32]) -> Result<IsoMeta, String> {
    let info = parse_oppo_uhdr_info(floats)?;
    validate_uhdr_gain_parameters(&info)?;

    let gain_map_min: Vec<f32> = info.ratio_min.iter().map(|&v| safe_log2(v)).collect();
    let gain_map_max: Vec<f32> = info.ratio_max.iter().map(|&v| safe_log2(v)).collect();
    let cap_min = safe_log2(info.display_ratio_sdr).max(0.0);
    // Upstream clamps the alternate headroom at unity before the log, so a
    // malformed source ratio below 1.0 yields 0.0 instead of negative capacity.
    let mut cap_max = safe_log2(info.display_ratio_hdr.max(1.0));
    if cap_max == cap_min {
        let content_boost = gain_map_max.iter().copied().fold(f32::MIN, f32::max);
        cap_max = if content_boost > cap_min {
            content_boost
        } else {
            cap_min + 1.0
        };
    }
    let base_hdr = info.base_image_type > 0.5;
    let gamma: Vec<f32> = info
        .gamma
        .iter()
        .map(|&g| if g == 0.0 { 1.0 } else { g })
        .collect();

    let meta = IsoMeta {
        gain_map_min,
        gain_map_max,
        gamma,
        offset_sdr: info.epsilon_sdr.to_vec(),
        offset_hdr: info.epsilon_hdr.to_vec(),
        hdr_capacity_min: cap_min,
        hdr_capacity_max: cap_max,
        base_rendition_is_hdr: base_hdr,
        scale: info.scale,
        channel_count: 3,
        use_base_color_space: true,
    };
    validate_iso_meta(&meta)?;
    Ok(meta)
}

/// Build ISO 21496-1 metadata from LHDR EDR scale.
///
/// For LHDR, the gain map is monochrome (channel_count = 1) and derived
/// purely from the EDR scale factor.
///
/// An EDR scale of 1 means the scene had no highlight boost, so the gain
/// map is all zeroes and both headrooms would come out 0. C.2.3 rejects
/// equal headrooms, so this follows the same placeholder the UHDR path
/// uses: the alternate headroom becomes the base headroom plus 1. The map
/// still renders the SDR base unchanged at any headroom.
pub fn build_iso_metadata(edr_scale: f32) -> IsoMeta {
    let edr = edr_scale.max(1.0);
    let gm_max = safe_log2(edr);
    let cap_max = if gm_max == 0.0 { 1.0 } else { gm_max };

    let meta = IsoMeta {
        gain_map_min: vec![0.0],
        gain_map_max: vec![gm_max],
        gamma: vec![1.0],
        offset_sdr: vec![0.0],
        offset_hdr: vec![0.0],
        hdr_capacity_min: 0.0,
        hdr_capacity_max: cap_max,
        base_rendition_is_hdr: false,
        scale: edr,
        channel_count: 1,
        use_base_color_space: true,
    };
    debug_assert!(validate_iso_meta(&meta).is_ok());
    meta
}

/// Build a HEIF `clli` (content light level) item property for an ISO 21496-1
/// gain map. Mirrors the Python reference `_build_clli_box`: the SDR
/// representation is 203/64 nits, scaled by the headroom (2^hdr_capacity).
/// `alternate=false` uses hdr_capacity_min (base), `true` uses
/// hdr_capacity_max (alternate/gain map).
pub fn make_iso_clli_box(meta: &IsoMeta, alternate: bool) -> Vec<u8> {
    const REF_MAX_CLL: f32 = 203.0;
    const REF_MAX_FALL: f32 = 64.0;
    let headroom = if alternate {
        meta.hdr_capacity_max.max(0.0)
    } else {
        meta.hdr_capacity_min.max(0.0)
    };
    let scale = 2.0f32.powf(headroom);
    let u16_nits = |v: f32| (v.max(1.0).min(65535.0)).round() as u16;
    let max_cll = u16_nits(REF_MAX_CLL * scale);
    let max_fall = u16_nits(REF_MAX_FALL * scale);
    crate::isobmff::make_clli_box(max_cll as u32, max_fall as u32)
}

// ---------------------------------------------------------------------------
// UHDR info bytes (reverse: ISO meta → 80-byte OPPO payload)
// ---------------------------------------------------------------------------

/// Build OPPO's 80-byte `local.uhdr.gainmap.info` payload from ISO metadata.
pub fn build_oppo_uhdr_info_bytes(meta: &IsoMeta) -> Vec<u8> {
    let gm_min = make_vector3(&meta.gain_map_min, 0.0);
    let gm_max = make_vector3(&meta.gain_map_max, 0.0);
    let gamma = make_vector3(&meta.gamma, 1.0);
    let offset_sdr = make_vector3(&meta.offset_sdr, 0.0);
    let offset_hdr = make_vector3(&meta.offset_hdr, 0.0);

    let display_ratio_sdr = if meta.hdr_capacity_min > 0.0 {
        2.0_f32.powf(meta.hdr_capacity_min)
    } else {
        1.0
    };
    let display_ratio_hdr = if meta.hdr_capacity_max > 0.0 {
        2.0_f32.powf(meta.hdr_capacity_max)
    } else {
        1.0
    };
    let scale_val = meta.scale;

    let floats: [f32; 20] = [
        2.0_f32.powf(gm_min[0]),
        2.0_f32.powf(gm_min[1]),
        2.0_f32.powf(gm_min[2]),
        1.0, // padding
        2.0_f32.powf(gm_max[0]),
        2.0_f32.powf(gm_max[1]),
        2.0_f32.powf(gm_max[2]),
        gamma[0],
        gamma[1],
        gamma[2],
        offset_sdr[0],
        offset_sdr[1],
        offset_sdr[2],
        offset_hdr[0],
        offset_hdr[1],
        offset_hdr[2],
        display_ratio_sdr,
        display_ratio_hdr,
        scale_val,
        0.0, // base image type (placeholder)
    ];

    let mut out = Vec::with_capacity(80);
    for f in &floats {
        out.extend_from_slice(&f.to_le_bytes());
    }
    out
}

// ---------------------------------------------------------------------------
// XMP formatting
// ---------------------------------------------------------------------------

/// Format ISO 21496 metadata as `hdrgm` XMP string.
///
/// Produces a full XMP document with `<x:xmpmeta>` wrapper and xmlns
/// declarations matching Apple CGImageDestination output, which is
/// required for CIImage `expandToHDR` Headroom detection.
///
/// Per-channel fields (GainMapMin/Max, Gamma, Offsets) are always written as
/// three space-separated values (Adobe Gain Map tooling reads all three), even
/// when the metadata is monochrome.
pub fn format_hdrgm_xmp(meta: &IsoMeta) -> String {
    // Python reference `fmt()`: a list becomes space-separated `str(x)` values,
    // padded to three channels. `0.0` / `1.0` instead of `0.000000`.
    let py_float = |v: f32| {
        let r = (v * 1e7).round() / 1e7;
        if r.fract() == 0.0 {
            format!("{r:.1}")
        } else {
            format!("{r}")
        }
    };
    let vec3 = |slice: &[f32], default: f32| -> String {
        // Single value (monochrome) is replicated to all three channels, like
        // the Python reference (`[round(x,7)] * 3`).
        let mut vals: Vec<String> = if slice.len() == 1 {
            vec![py_float(slice[0]); 3]
        } else {
            slice.iter().map(|&v| py_float(v)).collect()
        };
        while vals.len() < 3 {
            vals.push(py_float(default));
        }
        vals.join(" ")
    };
    let capacity = |v: f32| py_float(v);
    format!(
        r##"<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="XMP Core 6.0.0">
   <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <rdf:Description rdf:about=""
            xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/"
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">
         <hdrgm:Version>1.0</hdrgm:Version>
         <hdrgm:GainMapMin>{gain_map_min}</hdrgm:GainMapMin>
         <hdrgm:GainMapMax>{gain_map_max}</hdrgm:GainMapMax>
         <hdrgm:Gamma>{gamma}</hdrgm:Gamma>
         <hdrgm:OffsetSDR>{offset_sdr}</hdrgm:OffsetSDR>
         <hdrgm:OffsetHDR>{offset_hdr}</hdrgm:OffsetHDR>
         <hdrgm:HDRCapacityMin>{hdr_capacity_min}</hdrgm:HDRCapacityMin>
         <hdrgm:HDRCapacityMax>{hdr_capacity_max}</hdrgm:HDRCapacityMax>
         <hdrgm:BaseRenditionIsHDR>{base_hdr}</hdrgm:BaseRenditionIsHDR>
      </rdf:Description>
   </rdf:RDF>
</x:xmpmeta>
<?xpacket end="w"?>"##,
        gain_map_min = vec3(&meta.gain_map_min, 0.0),
        gain_map_max = vec3(&meta.gain_map_max, 0.0),
        gamma = vec3(&meta.gamma, 1.0),
        offset_sdr = vec3(&meta.offset_sdr, 0.0),
        offset_hdr = vec3(&meta.offset_hdr, 0.0),
        hdr_capacity_min = capacity(meta.hdr_capacity_min),
        hdr_capacity_max = capacity(meta.hdr_capacity_max),
        base_hdr = if meta.base_rendition_is_hdr {
            "True"
        } else {
            "False"
        },
    )
}

/// Minimal XMP for OPPO Gallery compatibility mode.
///
/// OPPO Gallery does not expect `hdrgm:*` tags in the XMP block; the 142-byte
/// ImageIO-native tmap payload carries all HDR metadata. This minimal block
/// contains only the core XMP/Photoshop date tags observed in Mac Swift CLI
/// OPPO output.
pub fn format_minimal_xmp() -> String {
    r##"<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="XMP Core 6.0.0">
   <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <rdf:Description rdf:about=""
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">
      </rdf:Description>
   </rdf:RDF>
</x:xmpmeta>
<?xpacket end="w"?>"##
        .to_string()
}

// ---------------------------------------------------------------------------
// tmap payloads
// ---------------------------------------------------------------------------

const RATIONAL_DEN: i64 = 100_000;

fn append_i32be(value: i32, out: &mut Vec<u8>) {
    out.extend_from_slice(&value.to_be_bytes());
}

fn append_u16be(value: u16, out: &mut Vec<u8>) {
    out.extend_from_slice(&value.to_be_bytes());
}

fn append_u32be(value: u32, out: &mut Vec<u8>) {
    out.extend_from_slice(&value.to_be_bytes());
}

fn fixed_i32(value: f32) -> i32 {
    (value as f64 * RATIONAL_DEN as f64).round() as i32
}

fn fixed_u32(value: f32) -> u32 {
    (value as f64 * RATIONAL_DEN as f64).round() as u32
}

/// Encode the ratio `numerator / RATIONAL_DEN` as a fixed-point rational.
/// When `numerator` is exactly 0.0, Python writes 1 instead.
fn _fixed_i32_zero_as_one(value: f32) -> i32 {
    if value == 0.0 {
        1
    } else {
        fixed_i32(value)
    }
}

/// Generate the 62-byte Apple baseline tmap payload.
///
/// Fixed-point rational format with denominator 100,000.
/// Uses the same values for all channels (monochrome-compatible).
///
/// Payload layout:
/// ```text
/// [0x00, 0x00, 0x00, 0x00, 0x00, 0x40]  // header (6 bytes)
/// + 14 × i32be fixed-point values       // 56 bytes
/// = 62 bytes
/// ```
pub fn make_apple_tmap_payload(meta: &IsoMeta) -> Vec<u8> {
    let cap_min = meta.hdr_capacity_min.max(0.0);
    let cap_max = meta.hdr_capacity_max;
    let gain_min = meta.gain_map_min.first().copied().unwrap_or(0.0);
    let gain_max = meta.gain_map_max.first().copied().unwrap_or(0.0);
    let gamma = meta.gamma.first().copied().unwrap_or(1.0);
    let base_offset = meta.offset_sdr.first().copied().unwrap_or(0.0);
    let alt_offset = meta.offset_hdr.first().copied().unwrap_or(0.0);

    // 14 values in the exact order from Swift makeAppleTmapPayload
    let values: [f32; 14] = [
        cap_min,
        1.0,
        cap_max,
        1.0,
        gain_min,
        1.0,
        gain_max,
        1.0,
        gamma,
        1.0,
        base_offset,
        1.0,
        alt_offset,
        1.0,
    ];

    let mut out = Vec::with_capacity(62);
    // Header: 6 bytes
    out.extend_from_slice(&[
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        if meta.use_base_color_space { 0x40 } else { 0 },
    ]);
    // 14 × i32be fixed-point values. Base/alternate offset use
    // zero_as_one — writing 1/100000 instead of 0/100000.
    for (i, v) in values.iter().enumerate() {
        let pair_idx = i / 2;
        let num = if (pair_idx == 5 || pair_idx == 6) && *v == 0.0 {
            1
        } else {
            fixed_i32(*v)
        };
        append_i32be(num, &mut out);
    }

    debug_assert_eq!(out.len(), 62, "Apple tmap payload must be exactly 62 bytes");
    out
}

/// Generate the 142-byte ImageIO-native tmap payload.
///
/// This compatibility form is intentionally distinct from strict ISO 21496-1's
/// padded 145-byte check. Observed in OPPO-recognized CoreImage output.
///
/// Payload layout:
/// ```text
/// 0x00                                    // version (1 byte)
/// + u16be(0) u16be(0) 0xC0                // min_version, writer_version, flags (5 bytes)
/// + u32be(capMin*100k) u32be(100k)         // base_hdr_headroom (8 bytes)
/// + u32be(capMax*100k) u32be(100k)         // alternate_hdr_headroom (8 bytes)
/// + 3 channels × (                          // (1+21+120 = 142 bytes)
///     i32be(gainMin*100k) u32be(100k)       //   gain_map_min (8 bytes)
///     i32be(gainMax*100k) u32be(100k)       //   gain_map_max (8 bytes)
///     i32be(gamma*100k) u32be(100k)         //   gamma (8 bytes)
///     i32be(baseOffset*100k) u32be(100k)    //   base_offset (8 bytes)
///     i32be(altOffset*100k) u32be(100k)     //   alternate_offset (8 bytes)
///   )
/// = 142 bytes
/// ```
pub fn make_imageio_native_tmap_payload(meta: &IsoMeta) -> Vec<u8> {
    let gain_min = meta.gain_map_min.first().copied().unwrap_or(0.0);
    let gain_max = meta.gain_map_max.first().copied().unwrap_or(0.0);
    let gamma = meta.gamma.first().copied().unwrap_or(1.0);
    let base_offset = meta.offset_sdr.first().copied().unwrap_or(0.0);
    let alt_offset = meta.offset_hdr.first().copied().unwrap_or(0.0);
    let cap_min = meta.hdr_capacity_min.max(0.0);
    let cap_max = meta.hdr_capacity_max;

    // Python's `_build_imageio_native_tmap_config` does NOT apply
    // `zero_as_one` to base/alt offset here (it does in the 62B Apple
    // payload). Mirroring Python's behavior for byte-equivalence.
    let base_num = base_offset;
    let alt_num = alt_offset;

    let mut out = Vec::with_capacity(142);

    // Version byte
    out.push(0x00);

    // Common header (21 bytes)
    append_u16be(0, &mut out); // minimum_version
    append_u16be(0, &mut out); // writer_version
    out.push(0x80 | if meta.use_base_color_space { 0x40 } else { 0 });
    append_u32be(fixed_u32(cap_min), &mut out); // base_hdr_headroom numerator
    append_u32be(RATIONAL_DEN as u32, &mut out); // base_hdr_headroom denominator
    append_u32be(fixed_u32(cap_max), &mut out); // alternate_hdr_headroom numerator
    append_u32be(RATIONAL_DEN as u32, &mut out); // alternate_hdr_headroom denominator

    // 3 channels × 40 bytes; retain imported per-channel metadata.
    for c in 0..3 {
        let channel = |v: &[f32], fallback| v.get(c).copied().unwrap_or(fallback);
        append_i32be(fixed_i32(channel(&meta.gain_map_min, gain_min)), &mut out);
        append_u32be(RATIONAL_DEN as u32, &mut out);
        append_i32be(fixed_i32(channel(&meta.gain_map_max, gain_max)), &mut out);
        append_u32be(RATIONAL_DEN as u32, &mut out);
        append_u32be(fixed_u32(channel(&meta.gamma, gamma)), &mut out);
        append_u32be(RATIONAL_DEN as u32, &mut out);
        append_i32be(fixed_i32(channel(&meta.offset_sdr, base_num)), &mut out);
        append_u32be(RATIONAL_DEN as u32, &mut out);
        append_i32be(fixed_i32(channel(&meta.offset_hdr, alt_num)), &mut out);
        append_u32be(RATIONAL_DEN as u32, &mut out);
    }

    debug_assert_eq!(
        out.len(),
        142,
        "ImageIO-native tmap payload must be exactly 142 bytes"
    );
    out
}

/// Keep the established 62-byte output for scalar metadata; do not discard
/// distinct channel values when importing ISO JPEG metadata.
pub fn make_clean_tmap_payload(meta: &IsoMeta) -> Vec<u8> {
    if channel_count_for_iso_meta(meta) == 3 {
        make_imageio_native_tmap_payload(meta)
    } else {
        make_apple_tmap_payload(meta)
    }
}

/// Parse a HEIF `tmap` item payload back into [`IsoMeta`].
///
/// The item form is `ToneMapImage.version` (1 byte) + the bare ISO 21496-1
/// `GainMapMetadata` (Appendix C.2.2): at least 62 bytes mono / 142 bytes
/// multichannel. Padding or future optional fields after the recognized
/// fields are ignored. Rationals are
/// read generically (`numerator/denominator`), never assuming the writers'
/// fixed denominator of 100000 — denominators are only required non-zero.
/// Per-channel vectors come back with `channel_count` entries (1 or 3);
/// callers must not collapse a multichannel map to a single gain.
/// Return the ISO 21496-1 `GainMapMetadata` bytes inside a HEIF `tmap` item
/// payload, stripping the one-byte `ToneMapImage.version` and retaining any
/// padding or future optional fields. Keeping these bytes is
/// what lets a JPEG remux preserve the source's exact rational numerators and
/// denominators instead of requantizing floats.
fn iso_parameters_required_len(parameters: &[u8]) -> Result<usize, String> {
    if parameters.len() < 5 {
        return Err("tmap payload: truncated ISO gain-map metadata".into());
    }
    let channel_count = if parameters[4] & 0x80 != 0 { 3 } else { 1 };
    let required = 21 + channel_count * 40;
    if parameters.len() < required {
        return Err(format!(
            "tmap payload: flags say {channel_count} channel(s) but length is {} (expected at least {required})",
            parameters.len()
        ));
    }
    Ok(required)
}

fn heif_tmap_parameter_start(payload: &[u8]) -> Result<usize, String> {
    match payload.first() {
        None => Err("tmap payload: empty".into()),
        Some(&version) if version != 0 => Err(format!(
            "tmap payload: unsupported HEIF tone-map version {version}"
        )),
        Some(_) => {
            if payload.len() == 1 {
                return Err("tmap payload: truncated ISO gain-map metadata".into());
            }
            iso_parameters_required_len(&payload[1..])?;
            Ok(1)
        }
    }
}

pub fn heif_tmap_iso_parameters(payload: &[u8]) -> Result<&[u8], String> {
    let start = heif_tmap_parameter_start(payload)?;
    iso_parameters_required_len(&payload[start..])?;
    Ok(&payload[start..])
}

pub fn parse_heif_tmap_payload(payload: &[u8]) -> Result<IsoMeta, String> {
    let start = heif_tmap_parameter_start(payload)?;
    let i32_at = |at: usize| -> Result<i32, String> {
        payload
            .get(at..at + 4)
            .map(|b| i32::from_be_bytes(b.try_into().unwrap()))
            .ok_or_else(|| "tmap payload: truncated".to_string())
    };
    let u16_at = |at: usize| -> Result<u16, String> {
        payload
            .get(at..at + 2)
            .map(|b| u16::from_be_bytes(b.try_into().unwrap()))
            .ok_or_else(|| "tmap payload: truncated".to_string())
    };
    let u32_at = |at: usize| -> Result<u32, String> {
        payload
            .get(at..at + 4)
            .map(|b| u32::from_be_bytes(b.try_into().unwrap()))
            .ok_or_else(|| "tmap payload: truncated".to_string())
    };
    // Signed numerator / unsigned denominator rational.
    let rational = |at: usize| -> Result<f32, String> {
        let num = i32_at(at)? as f32;
        let den = u32_at(at + 4)?;
        if den == 0 {
            return Err("tmap payload: zero rational denominator".into());
        }
        Ok(num / den as f32)
    };
    let unsigned_rational = |at: usize| -> Result<f32, String> {
        let num = u32_at(at)? as f32;
        let den = u32_at(at + 4)?;
        if den == 0 {
            return Err("tmap payload: zero rational denominator".into());
        }
        Ok(num / den as f32)
    };

    let minimum_version = u16_at(start)?;
    if minimum_version != 0 {
        return Err(format!(
            "tmap payload: unsupported minimum version {minimum_version}"
        ));
    }
    let flags = payload[start + 4];
    if flags & 0x3f != 0 {
        return Err(format!(
            "tmap payload: nonzero reserved gain-map flags 0x{flags:02x}"
        ));
    }
    let is_multichannel = flags & 0x80 != 0;
    let channel_count = if is_multichannel { 3 } else { 1 };
    let expected = start + 21 + channel_count * 40;
    if payload.len() < expected {
        return Err(format!(
            "tmap payload: flags say {channel_count} channel(s) but length is {} (expected at least {expected})",
            payload.len()
        ));
    }
    let cap_min = unsigned_rational(start + 5)?;
    let cap_max = unsigned_rational(start + 13)?;
    let mut gain_map_min = Vec::with_capacity(channel_count);
    let mut gain_map_max = Vec::with_capacity(channel_count);
    let mut gamma = Vec::with_capacity(channel_count);
    let mut offset_sdr = Vec::with_capacity(channel_count);
    let mut offset_hdr = Vec::with_capacity(channel_count);
    for c in 0..channel_count {
        let base = start + 21 + c * 40;
        gain_map_min.push(rational(base)?);
        gain_map_max.push(rational(base + 8)?);
        let g = unsigned_rational(base + 16)?;
        if !(g > 0.0) || !g.is_finite() {
            return Err(format!(
                "tmap payload: channel {c} gamma must be finite and > 0, got {g}"
            ));
        }
        gamma.push(g);
        offset_sdr.push(rational(base + 24)?);
        offset_hdr.push(rational(base + 32)?);
    }
    for (name, values) in [
        ("gain_map_min", &gain_map_min),
        ("gain_map_max", &gain_map_max),
        ("offset_sdr", &offset_sdr),
        ("offset_hdr", &offset_hdr),
    ] {
        if values.iter().any(|v| !v.is_finite()) {
            return Err(format!("tmap payload: non-finite {name}"));
        }
    }
    Ok(IsoMeta {
        gain_map_min,
        gain_map_max,
        gamma,
        offset_sdr,
        offset_hdr,
        hdr_capacity_min: cap_min,
        hdr_capacity_max: cap_max,
        // The ISO fields are base/alternate headrooms in that order. Their
        // ordering, not the base headroom's absolute value, determines the
        // gain direction.
        base_rendition_is_hdr: cap_min > cap_max,
        scale: cap_max.max(1.0),
        channel_count,
        use_base_color_space: flags & 0x40 != 0,
    })
}

// ---------------------------------------------------------------------------
// Strict ISO 21496-1 GainMapMetadata (C.2.2)
// ---------------------------------------------------------------------------

/// Returns 3 if any channel-valued field has 3 values and at least one
/// differs from the first. A 2-element list never triggers multichannel.
fn channel_count_for_iso_meta(meta: &IsoMeta) -> usize {
    let check =
        |v: &[f32]| v.len() >= 3 && ((v[0] - v[1]).abs() > 1e-6 || (v[0] - v[2]).abs() > 1e-6);
    if check(&meta.gain_map_min)
        || check(&meta.gain_map_max)
        || check(&meta.gamma)
        || check(&meta.offset_sdr)
        || check(&meta.offset_hdr)
    {
        3
    } else {
        1
    }
}

/// Build bare ISO 21496-1 GainMapMetadata (Appendix C.2.2).
///
/// This is not the tmap item. The item adds `ToneMapImage.version` and is
/// 62 or 142 bytes. Layout:
/// ```text
/// [u16be minimum_version=0][u16be writer_version=0]   // 4 bytes
/// [u8 flags]                                          // 1 byte
/// [u32be base_hdr_headroom_num][u32be 100000]         // 8 bytes
/// [u32be alt_hdr_headroom_num][u32be 100000]          // 8 bytes
/// per channel:
///     i32be gain_min *100k      u32be 100000          // 8 bytes
///     i32be gain_max *100k      u32be 100000          // 8 bytes
///     u32be gamma *100k         u32be 100000          // 8 bytes
///     i32be base_offset *100k   u32be 100000          // 8 bytes
///     i32be alt_offset *100k    u32be 100000          // 8 bytes
/// = 61 bytes (1 channel) or 141 bytes (3 channels)
/// ```
///
/// The conformance export reports these bytes as `iso21496`. It does not
/// report the old 64/144 form that padded three bytes after `flags`.
pub fn make_iso21496_metadata_payload(meta: &IsoMeta) -> Vec<u8> {
    let base_headroom = meta.hdr_capacity_min;
    let alternate_headroom = meta.hdr_capacity_max;

    let channel_count = channel_count_for_iso_meta(meta);
    let is_multichannel = channel_count == 3;
    let use_base_color_space = meta.use_base_color_space;
    let flags: u8 =
        (if is_multichannel { 0x80 } else { 0 }) | (if use_base_color_space { 0x40 } else { 0 });

    // Bare C.2.2 GainMapMetadata: 61 bytes (1 channel) or 141 (3 channels).
    // The on-disk tmap item is this metadata plus ToneMapImage.version, 62/142.
    // The old 64/144 form inserted three zero bytes after flags; that is not
    // `reserved` and is not written or labeled as ISO metadata.
    let mut out = Vec::with_capacity(if is_multichannel { 141 } else { 61 });

    // GainMapVersion
    append_u16be(0, &mut out); // minimum_version
    append_u16be(0, &mut out); // writer_version
    out.push(flags);

    // Headroom rationals
    append_u32be(fixed_u32(base_headroom), &mut out);
    append_u32be(RATIONAL_DEN as u32, &mut out);
    append_u32be(fixed_u32(alternate_headroom), &mut out);
    append_u32be(RATIONAL_DEN as u32, &mut out);

    for channel in 0..channel_count {
        let gain_min = meta.gain_map_min.get(channel).copied().unwrap_or(0.0);
        let gain_max = meta
            .gain_map_max
            .get(channel)
            .copied()
            .unwrap_or(alternate_headroom);
        let gamma = meta.gamma.get(channel).copied().unwrap_or(1.0);
        let base_offset = meta.offset_sdr.get(channel).copied().unwrap_or(0.0);
        let alt_offset = meta.offset_hdr.get(channel).copied().unwrap_or(0.0);

        // gain_min / gain_max / base_offset / alt_offset are signed rationals
        append_i32be(fixed_i32(gain_min), &mut out);
        append_u32be(RATIONAL_DEN as u32, &mut out);
        append_i32be(fixed_i32(gain_max), &mut out);
        append_u32be(RATIONAL_DEN as u32, &mut out);
        // gamma is unsigned rational
        append_u32be(fixed_u32(gamma), &mut out);
        append_u32be(RATIONAL_DEN as u32, &mut out);
        append_i32be(fixed_i32(base_offset), &mut out);
        append_u32be(RATIONAL_DEN as u32, &mut out);
        append_i32be(fixed_i32(alt_offset), &mut out);
        append_u32be(RATIONAL_DEN as u32, &mut out);
    }

    debug_assert_eq!(
        out.len(),
        if is_multichannel { 141 } else { 61 },
        "ISO 21496-1 GainMapMetadata must be 61 or 141 bytes"
    );
    out
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn make_sample_uhdr_floats() -> Vec<f32> {
        vec![
            1.0, 1.0, 1.0, // ratioMin
            1.0, // padding
            4.926, 4.926, 4.926, // ratioMax
            1.0, 1.0, 1.0, // gamma
            0.0, 0.0, 0.0, // epsilonSdr
            0.0, 0.0, 0.0,   // epsilonHdr
            1.0,   // displayRatioSdr
            4.926, // displayRatioHdr
            4.926, // scale
            0.0,   // baseImageType
        ]
    }

    // ---------- safe_log2 ----------

    #[test]
    fn safe_log2_zero() {
        assert_eq!(safe_log2(0.0), 0.0);
    }

    #[test]
    fn safe_log2_negative() {
        assert_eq!(safe_log2(-5.0), 0.0);
    }

    #[test]
    fn safe_log2_positive() {
        assert!((safe_log2(4.0) - 2.0).abs() < 0.001);
    }

    // ---------- LHDR scale-to-ISO projection ----------

    #[test]
    fn lhdr_scale_one_writes_valid_placeholder_headroom() {
        // Regression: scale 1 used to produce hdr_capacity_min == max == 0,
        // which ISO 21496-1 C.2.3 rejects, yet the 62-byte tmap was written.
        let meta = build_iso_metadata(1.0);
        assert!(validate_iso_meta(&meta).is_ok());
        assert_ne!(meta.hdr_capacity_min, meta.hdr_capacity_max);
        assert_eq!(meta.hdr_capacity_max, 1.0);
        // The gain map itself stays truthful: zero boost everywhere.
        assert_eq!(meta.gain_map_max, vec![0.0]);
    }

    #[test]
    fn lhdr_scale_below_one_clamps_like_scale_one() {
        let meta = build_iso_metadata(0.5);
        assert!(validate_iso_meta(&meta).is_ok());
        assert_eq!(meta.scale, 1.0);
    }

    #[test]
    fn lhdr_boosted_scale_keeps_natural_headroom() {
        let meta = build_iso_metadata(4.0);
        assert!(validate_iso_meta(&meta).is_ok());
        assert!((meta.hdr_capacity_max - 2.0).abs() < 0.001);
        assert_eq!(meta.hdr_capacity_min, 0.0);
    }

    // ---------- UHDR parsing ----------

    #[test]
    fn parse_uhdr_20_float() {
        let floats = make_sample_uhdr_floats();
        let info = parse_oppo_uhdr_info(&floats).unwrap();
        assert!((info.ratio_min[0] - 1.0).abs() < 0.001);
        assert!((info.ratio_max[0] - 4.926).abs() < 0.001);
        assert!((info.gamma[0] - 1.0).abs() < 0.001);
        assert!((info.display_ratio_hdr - 4.926).abs() < 0.001);
        assert!((info.scale - 4.926).abs() < 0.001);
    }

    #[test]
    fn parse_uhdr_too_few_floats() {
        let floats = vec![1.0; 10];
        assert!(parse_oppo_uhdr_info(&floats).is_err());
    }

    // ---------- write-side gain-map validation ----------

    fn rejects(floats: &[f32], needle: &str) {
        let error = build_iso_metadata_from_uhdr(floats).unwrap_err();
        assert!(
            error.contains(needle),
            "expected error containing {needle:?}, got {error:?}"
        );
    }

    #[test]
    fn reversed_per_channel_gain_ranges_are_rejected() {
        for channel in 0..3 {
            let mut floats = make_sample_uhdr_floats();
            floats[channel] = 4.0;
            floats[4 + channel] = 2.0;
            rejects(&floats, "reversed UHDR gain-map range");
        }
    }

    #[test]
    fn equal_and_sub_unity_gain_ranges_are_accepted() {
        // Equal bounds are the "no boost" case and are valid.
        for channel in 0..3 {
            let mut floats = make_sample_uhdr_floats();
            floats[channel] = 2.0;
            floats[4 + channel] = 2.0;
            assert!(
                build_iso_metadata_from_uhdr(&floats).is_ok(),
                "equal range must be accepted (channel {channel})"
            );
        }
        // Ratios below unity are valid: they expand the SDR base.
        for channel in 0..3 {
            let mut floats = make_sample_uhdr_floats();
            floats[channel] = 0.5;
            floats[4 + channel] = 1.0;
            assert!(
                build_iso_metadata_from_uhdr(&floats).is_ok(),
                "sub-unity range must be accepted (channel {channel})"
            );
        }
    }

    #[test]
    fn non_finite_ratios_are_rejected() {
        for bad in [f32::NAN, f32::INFINITY] {
            let mut floats = make_sample_uhdr_floats();
            floats[1] = bad;
            rejects(&floats, "non-finite UHDR gain-map ratio");
        }
    }

    #[test]
    fn zero_and_negative_ratios_are_tolerated_as_unset() {
        // An all-zero block is "unset": gamma 1, no boost, and an alternate
        // headroom one stop above the base so C.2.3 accepts the pair.
        let meta = build_iso_metadata_from_uhdr(&vec![0.0f32; 20]).unwrap();
        assert_eq!(meta.gamma, vec![1.0, 1.0, 1.0]);
        assert_eq!(meta.gain_map_min, vec![0.0, 0.0, 0.0]);
        assert_eq!(meta.gain_map_max, vec![0.0, 0.0, 0.0]);
        assert_eq!(meta.hdr_capacity_min, 0.0);
        assert_eq!(meta.hdr_capacity_max, 1.0);
        assert!(validate_iso_meta(&meta).is_ok());
        assert_eq!(make_clean_tmap_payload(&meta).len(), 62);
        assert_eq!(make_imageio_native_tmap_payload(&meta).len(), 142);

        // A single unset bound next to a real bound is not an inverted range.
        // The sample still has gamma 1 and unequal headrooms.
        let mut floats = make_sample_uhdr_floats();
        floats[0] = 0.0;
        floats[1] = -1.0;
        assert!(build_iso_metadata_from_uhdr(&floats).is_ok());
    }

    #[test]
    fn negative_or_non_finite_gamma_is_rejected() {
        for bad in [-0.5, f32::NAN] {
            let mut floats = make_sample_uhdr_floats();
            floats[8] = bad;
            rejects(&floats, "invalid UHDR gain-map gamma");
        }
        // A zero gamma is unset and is written as 1, only on that channel.
        let mut floats = make_sample_uhdr_floats();
        floats[7] = 2.2;
        floats[8] = 0.0;
        let meta = build_iso_metadata_from_uhdr(&floats).unwrap();
        assert_eq!(meta.gamma, vec![2.2, 1.0, 1.0]);
    }

    #[test]
    fn non_finite_uhdr_offsets_are_rejected() {
        let mut floats = make_sample_uhdr_floats();
        floats[10] = f32::NAN;
        rejects(&floats, "invalid UHDR gain-map offset");
        let mut floats = make_sample_uhdr_floats();
        floats[14] = f32::INFINITY;
        rejects(&floats, "invalid UHDR gain-map offset");
    }

    #[test]
    fn hdr_capacity_is_clamped_when_source_ratio_is_below_one() {
        // Clamping a sub-unity alternate ratio to 1 makes both headrooms 0.
        // The alternate headroom then falls back to the max content boost.
        for unset in [0.5, 0.0] {
            let mut floats = make_sample_uhdr_floats();
            floats[17] = unset;
            let meta = build_iso_metadata_from_uhdr(&floats).unwrap();
            assert_eq!(meta.hdr_capacity_min, 0.0);
            assert!((meta.hdr_capacity_max - 4.926f32.log2()).abs() < 1e-6);
        }
        // The LHDR builder applies the same zero-boost placeholder, so a
        // scale of 1 no longer yields the equal pair either.
        let lhdr = build_iso_metadata(1.0);
        assert_ne!(lhdr.hdr_capacity_min, lhdr.hdr_capacity_max);
        assert!(validate_iso_meta(&lhdr).is_ok());
    }

    #[test]
    fn validate_iso_meta_rejects_manual_reversed_ranges() {
        let mut meta = build_iso_metadata(4.0);
        assert!(validate_iso_meta(&meta).is_ok());
        meta.gain_map_min = vec![2.0];
        meta.gain_map_max = vec![1.0];
        assert!(validate_iso_meta(&meta)
            .unwrap_err()
            .contains("reversed ISO gain-map range"));
    }

    #[test]
    fn validate_iso_meta_rejects_bad_channel_fields() {
        // Short per-channel vectors cannot fill the declared channel count.
        let mut meta = build_iso_metadata(4.0);
        meta.channel_count = 3;
        assert!(validate_iso_meta(&meta).is_err());

        // Non-finite gamma must not reach the unsigned rational writer.
        let mut meta = build_iso_metadata(4.0);
        meta.gamma = vec![f32::NAN];
        assert!(validate_iso_meta(&meta).is_err());

        // Negative gamma and a zero numerator are both invalid.
        let mut meta = build_iso_metadata(4.0);
        meta.gamma = vec![-1.0];
        assert!(validate_iso_meta(&meta).is_err());
        let mut meta = build_iso_metadata(4.0);
        meta.gamma = vec![0.0];
        assert!(validate_iso_meta(&meta).unwrap_err().contains("gamma"));

        // Equal headrooms are invalid. LHDR scale 1 no longer produces
        // them, so force the pair equal manually.
        let mut meta = build_iso_metadata(4.0);
        meta.hdr_capacity_max = meta.hdr_capacity_min;
        assert!(validate_iso_meta(&meta)
            .unwrap_err()
            .contains("headrooms must not be equal"));
        meta.hdr_capacity_max = 1.0;
        assert!(validate_iso_meta(&meta).is_ok());

        // Headroom must be finite.
        let mut meta = build_iso_metadata(4.0);
        meta.hdr_capacity_max = f32::NAN;
        assert!(validate_iso_meta(&meta).is_err());
    }

    #[test]
    fn valid_sample_meta_passes_validation() {
        let meta = build_iso_metadata_from_uhdr(&make_sample_uhdr_floats()).unwrap();
        assert!(validate_iso_meta(&meta).is_ok());
    }

    // ---------- ISO metadata ----------

    #[test]
    fn build_iso_from_uhdr_known_values() {
        let floats = make_sample_uhdr_floats();
        let meta = build_iso_metadata_from_uhdr(&floats).unwrap();
        assert_eq!(meta.channel_count, 3);
        // gainMapMin = log2(1.0) = 0.0
        assert!((meta.gain_map_min[0] - 0.0).abs() < 0.001);
        // gainMapMax = log2(4.926)
        let expected = 4.926_f32.log2();
        assert!((meta.gain_map_max[0] - expected).abs() < 0.01);
        assert_eq!(meta.base_rendition_is_hdr, false);
    }

    #[test]
    fn build_iso_from_edr() {
        let meta = build_iso_metadata(4.0);
        assert_eq!(meta.channel_count, 1);
        // gainMapMax = log2(4.0) = 2.0
        assert!((meta.gain_map_max[0] - 2.0).abs() < 0.001);
        assert_eq!(meta.gain_map_min[0], 0.0);
        assert_eq!(meta.base_rendition_is_hdr, false);
    }

    #[test]
    fn build_iso_from_edr_one() {
        let meta = build_iso_metadata(1.0);
        assert_eq!(meta.channel_count, 1);
        // No highlight boost: the alternate headroom is the C.2.3-legal
        // placeholder (base + 1), never equal to the base headroom.
        assert!((meta.hdr_capacity_max - 1.0).abs() < 0.001);
    }

    // ---------- XMP ----------

    #[test]
    fn xmp_contains_namespaces() {
        let meta = build_iso_metadata(4.0);
        let xmp = format_hdrgm_xmp(&meta);
        assert!(xmp.contains("http://ns.adobe.com/hdr-gain-map/1.0/"));
        assert!(xmp.contains("adobe:ns:meta/"));
        assert!(xmp.contains("hdrgm:Version"));
        assert!(xmp.contains("hdrgm:GainMapMin"));
        assert!(xmp.contains("hdrgm:GainMapMax"));
        assert!(xmp.contains("hdrgm:Gamma"));
        assert!(xmp.contains("hdrgm:OffsetSDR"));
        assert!(xmp.contains("hdrgm:OffsetHDR"));
        assert!(xmp.contains("hdrgm:HDRCapacityMin"));
        assert!(xmp.contains("hdrgm:HDRCapacityMax"));
        assert!(xmp.contains("hdrgm:BaseRenditionIsHDR"));
    }

    #[test]
    fn xmp_contains_known_values() {
        let meta = build_iso_metadata(4.0);
        let xmp = format_hdrgm_xmp(&meta);
        // Per-channel fields are three space-separated values matching the
        // Python reference (0.0 / 2.0, not 0.000000 / 2.000000).
        assert!(
            xmp.contains("0.0 0.0 0.0"),
            "expected '0.0 0.0 0.0' in XMP, got: {xmp}"
        );
        assert!(
            xmp.contains("2.0 2.0 2.0"),
            "expected '2.0 2.0 2.0' in XMP, got: {xmp}"
        );
        assert!(xmp.contains("False"), "expected 'False' in XMP, got: {xmp}");
    }

    #[test]
    fn xmp_wraps_with_xpacket() {
        let meta = build_iso_metadata(4.0);
        let xmp = format_hdrgm_xmp(&meta);
        assert!(xmp.starts_with("<?xpacket begin"));
        assert!(xmp.ends_with("<?xpacket end=\"w\"?>"));
    }

    // ---------- tmap ----------

    #[test]
    fn apple_tmap_62_bytes() {
        let meta = build_iso_metadata_from_uhdr(&make_sample_uhdr_floats()).unwrap();
        let payload = make_apple_tmap_payload(&meta);
        assert_eq!(payload.len(), 62);
    }

    #[test]
    fn apple_tmap_header_bytes() {
        let meta = build_iso_metadata_from_uhdr(&make_sample_uhdr_floats()).unwrap();
        let payload = make_apple_tmap_payload(&meta);
        assert_eq!(&payload[..6], &[0x00, 0x00, 0x00, 0x00, 0x00, 0x40]);
    }

    #[test]
    fn imageio_tmap_142_bytes() {
        let meta = build_iso_metadata_from_uhdr(&make_sample_uhdr_floats()).unwrap();
        let payload = make_imageio_native_tmap_payload(&meta);
        assert_eq!(payload.len(), 142);
    }

    #[test]
    fn imageio_tmap_version_byte_zero() {
        let meta = build_iso_metadata_from_uhdr(&make_sample_uhdr_floats()).unwrap();
        let payload = make_imageio_native_tmap_payload(&meta);
        assert_eq!(payload[0], 0x00);
    }

    #[test]
    fn imageio_tmap_flags_byte() {
        let meta = build_iso_metadata_from_uhdr(&make_sample_uhdr_floats()).unwrap();
        let payload = make_imageio_native_tmap_payload(&meta);
        // flags at offset 5 (after version + two u16)
        assert_eq!(payload[5], 0xC0);
    }

    #[test]
    fn tmap_from_default_meta() {
        // A default IsoMeta (no explicit values) still produces a 62-byte
        // Apple baseline payload.
        let meta = build_iso_metadata(2.0);
        let payload = make_apple_tmap_payload(&meta);
        assert_eq!(payload.len(), 62);
    }

    // ---------- UHDR info bytes ----------

    #[test]
    fn oppo_uhdr_info_bytes_80_bytes() {
        let meta = build_iso_metadata(4.0);
        let bytes = build_oppo_uhdr_info_bytes(&meta);
        assert_eq!(bytes.len(), 80);
    }

    #[test]
    fn oppo_uhdr_info_bytes_roundtrip() {
        let original_floats = make_sample_uhdr_floats();
        let meta = build_iso_metadata_from_uhdr(&original_floats).unwrap();
        let info_bytes = build_oppo_uhdr_info_bytes(&meta);

        // Parse the bytes back as f32s
        let parsed: Vec<f32> = info_bytes
            .chunks_exact(4)
            .map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]]))
            .collect();

        assert_eq!(parsed.len(), 20);
        // padding field should be 1.0
        assert!((parsed[3] - 1.0).abs() < 0.001);
        // gamma should be 1.0
        assert!((parsed[7] - 1.0).abs() < 0.1);
    }

    // ---------- strict ISO 21496-1 GainMapMetadata ----------

    #[test]
    fn iso21496_payload_multichannel_is_141_bytes() {
        // The sample UHDR floats produce *identical* per-channel values for
        // gain/gamma/offset. Python's _iso_channel_count returns 1 in that
        // case (it only escalates to 3 when channels actually differ), so
        // the bare metadata is 61 bytes here. Use a meta with three
        // distinct per-channel gainMapMax values to exercise the 141-byte
        // path.
        let mut meta = build_iso_metadata(4.0);
        // Three distinct channels force channel_count=3 in the helper.
        meta.gain_map_max = vec![1.0, 2.0, 3.0];
        meta.gain_map_min = vec![0.0, 0.0, 0.0];
        meta.gamma = vec![1.0, 1.0, 1.0];
        meta.offset_sdr = vec![0.0, 0.0, 0.0];
        meta.offset_hdr = vec![0.0, 0.0, 0.0];
        meta.channel_count = 3;
        let payload = make_iso21496_metadata_payload(&meta);
        assert_eq!(
            payload.len(),
            141,
            "multichannel ISO 21496-1 metadata must be 141 bytes"
        );
    }

    #[test]
    fn imported_metadata_preserves_color_space_and_partially_distinct_channels() {
        let mut meta = build_iso_metadata(8.0);
        meta.gain_map_max = vec![1.0, 1.0, 3.0];
        meta.gain_map_min = vec![-1.0; 3];
        meta.use_base_color_space = false;
        let clean = make_clean_tmap_payload(&meta);
        assert_eq!(clean.len(), 142);
        assert_eq!(clean[5], 0x80);
        let value = |offset| i32::from_be_bytes(clean[offset..offset + 4].try_into().unwrap());
        assert_eq!(value(22), -100000);
        assert_eq!(value(30), 100000);
        assert_eq!(value(110), 300000);
        let iso = make_iso21496_metadata_payload(&meta);
        assert_eq!(iso.len(), 141);
        assert_eq!(iso[4], 0x80);
        meta.gain_map_max = vec![3.0; 3];
        assert_eq!(make_clean_tmap_payload(&meta)[5], 0);
    }

    #[test]
    fn iso21496_payload_monochannel_is_61_bytes() {
        let meta = build_iso_metadata(4.0);
        let payload = make_iso21496_metadata_payload(&meta);
        assert_eq!(
            payload.len(),
            61,
            "monochannel ISO 21496-1 metadata must be 61 bytes"
        );
    }

    #[test]
    fn iso21496_payload_header_layout() {
        let meta = build_iso_metadata(4.0);
        let payload = make_iso21496_metadata_payload(&meta);
        // version
        assert_eq!(&payload[0..2], &[0, 0]); // min_version
        assert_eq!(&payload[2..4], &[0, 0]); // writer_version
                                             // monochannel: flags = 0x40 (use_base_colour_space only)
        assert_eq!(payload[4], 0x40);
        // No padding after flags. base headroom starts at byte 5.
        // base headroom num (hdr_capacity_min=0.0) → 0
        assert_eq!(&payload[5..9], &[0, 0, 0, 0]);
        // base headroom den (100000 = 0x000186A0)
        assert_eq!(&payload[9..13], &[0x00, 0x01, 0x86, 0xA0]);
        // alt headroom num (hdr_capacity_max = log2(4) = 2.0) → 200000 = 0x00030D40
        assert_eq!(&payload[13..17], &[0x00, 0x03, 0x0D, 0x40]);
        // alt headroom den (100000)
        assert_eq!(&payload[17..21], &[0x00, 0x01, 0x86, 0xA0]);
    }

    #[test]
    fn parse_heif_tmap_derives_base_direction_from_headroom_order() {
        let mut upward = build_iso_metadata(4.0);
        upward.hdr_capacity_min = 1.0;
        upward.hdr_capacity_max = 2.0;
        let parsed = parse_heif_tmap_payload(&make_apple_tmap_payload(&upward)).unwrap();
        assert!(!parsed.base_rendition_is_hdr);

        let mut downward = upward.clone();
        downward.hdr_capacity_min = 2.0;
        downward.hdr_capacity_max = 1.0;
        let parsed = parse_heif_tmap_payload(&make_apple_tmap_payload(&downward)).unwrap();
        assert!(parsed.base_rendition_is_hdr);
    }

    #[test]
    fn heif_tmap_accepts_future_trailing_bytes_and_requires_item_version_zero() {
        let mut payload = make_apple_tmap_payload(&build_iso_metadata(4.0));
        payload[4] = 1; // higher backwards-compatible writer version
        payload.extend_from_slice(&[0xaa, 0xbb, 0xcc]);
        let parsed = parse_heif_tmap_payload(&payload).unwrap();
        assert_eq!(parsed.channel_count, 1);
        assert_eq!(
            heif_tmap_iso_parameters(&payload).unwrap(),
            &payload[1..],
            "the exact JPEG payload must retain future extension bytes"
        );

        let mut bad_version = payload;
        bad_version[0] = 1;
        let error = parse_heif_tmap_payload(&bad_version).unwrap_err();
        assert!(error.contains("tone-map version"), "{error}");
    }

    #[test]
    fn parse_heif_tmap_payload_round_trips_all_writer_forms() {
        // 62-byte Apple form (mono) and 142-byte ImageIO form (RGB).
        let mut mono = build_iso_metadata(4.0);
        mono.gain_map_min = vec![0.0];
        mono.gain_map_max = vec![2.0];
        mono.gamma = vec![1.0];
        mono.offset_sdr = vec![0.0];
        mono.offset_hdr = vec![0.0];
        let parsed = parse_heif_tmap_payload(&make_apple_tmap_payload(&mono)).unwrap();
        assert_eq!(parsed.channel_count, 1);
        assert_eq!(parsed.gain_map_max, vec![2.0]);
        assert_eq!(parsed.hdr_capacity_max, 2.0);
        assert!(!parsed.base_rendition_is_hdr);

        let mut rgb = build_iso_metadata(8.0);
        rgb.gain_map_min = vec![-1.0, 0.0, 0.5];
        rgb.gain_map_max = vec![1.0, 2.0, 3.0];
        rgb.gamma = vec![1.0, 1.5, 2.2];
        rgb.offset_sdr = vec![0.01, 0.02, 0.03];
        rgb.offset_hdr = vec![0.04, 0.05, 0.06];
        let parsed = parse_heif_tmap_payload(&make_imageio_native_tmap_payload(&rgb)).unwrap();
        assert_eq!(parsed.channel_count, 3);
        assert_eq!(parsed.gain_map_min, rgb.gain_map_min);
        assert_eq!(parsed.gain_map_max, rgb.gain_map_max);
        assert_eq!(parsed.gamma, rgb.gamma);
        assert_eq!(parsed.offset_sdr, rgb.offset_sdr);
        assert_eq!(parsed.offset_hdr, rgb.offset_hdr);

        // The bare 61-byte strict form is the payload after the item version.
        let bare = make_iso21496_metadata_payload(&mono);
        assert_eq!(bare.len(), 61);
        let mut item = vec![0];
        item.extend_from_slice(&bare);
        let parsed = parse_heif_tmap_payload(&item).unwrap();
        assert_eq!(parsed.channel_count, 1);
        assert_eq!(parsed.gain_map_max, vec![2.0]);
    }

    #[test]
    fn parse_heif_tmap_payload_reads_generic_denominators_and_rejects_bad_forms() {
        // Hand-built 62-byte payload with denominator 16 (not the writers'
        // 100000): gamma 24/16 = 1.5, gain max 32/16 = 2, offsets 1/16.
        let mut payload = vec![0u8; 62];
        payload[5] = 0x40;
        let put = |payload: &mut [u8], at: usize, v: i32| {
            payload[at..at + 4].copy_from_slice(&v.to_be_bytes());
        };
        // rationals start at 6: capMin, capMax, gainMin, gainMax, gamma, baseOff, altOff
        put(&mut payload, 6, 0);
        put(&mut payload, 10, 16);
        put(&mut payload, 14, 32);
        put(&mut payload, 18, 16);
        put(&mut payload, 22, 0);
        put(&mut payload, 26, 16);
        put(&mut payload, 30, 32);
        put(&mut payload, 34, 16);
        put(&mut payload, 38, 24);
        put(&mut payload, 42, 16);
        put(&mut payload, 46, 1);
        put(&mut payload, 50, 16);
        put(&mut payload, 54, 2);
        put(&mut payload, 58, 16);
        let parsed = parse_heif_tmap_payload(&payload).unwrap();
        assert_eq!(parsed.hdr_capacity_max, 2.0);
        assert_eq!(parsed.gain_map_max, vec![2.0]);
        assert_eq!(parsed.gamma, vec![1.5]);
        assert_eq!(parsed.offset_sdr, vec![0.0625]);
        assert_eq!(parsed.offset_hdr, vec![0.125]);
        assert!(parsed.use_base_color_space);

        // Zero denominators and truncated payloads are rejected, not guessed.
        let mut bad = payload.clone();
        bad[42] = 0;
        bad[43] = 0;
        bad[44] = 0;
        bad[45] = 0;
        assert!(parse_heif_tmap_payload(&bad).is_err());
        assert!(parse_heif_tmap_payload(&payload[..40]).is_err());
        // Flags/length mismatch: multichannel flag on a 62-byte payload.
        let mut bad = payload.clone();
        bad[5] = 0x80;
        assert!(parse_heif_tmap_payload(&bad).is_err());
        // Reserved low flag bits and a nonzero minimum version are not
        // silently ignored; writers use zero for both in the C.2.2 form.
        let mut bad = payload.clone();
        bad[5] |= 0x01;
        assert!(parse_heif_tmap_payload(&bad)
            .unwrap_err()
            .contains("reserved gain-map flags"));
        let mut bad = payload.clone();
        bad[2] = 1;
        assert!(parse_heif_tmap_payload(&bad)
            .unwrap_err()
            .contains("unsupported minimum version"));
    }
}
