//! R5 stage 3: OPPO rear.depth diagnostics + disparity-scale calibration.
//!
//! Rust port of `PortraitDepthDiagnostics.swift` (schema
//! `xdremux-portrait-depth-diagnostic-v1`) plus the calibration decision the
//! 2026-08-18 candidate acceptance settled: **pass through the
//! producer-embedded rankDisparityScale (upstream behaviour); fall back to
//! the p50 physical formula** (`focal * baseline / (disparity * distance)`,
//! median focus-window rank) when the embedded scale is missing/invalid.
//!
//! Acceptance note: all four calibration candidates (p20/p50/p80/uniform)
//! produced working Photos depth sliders — the scale only shifts the
//! f-number mapping, and Photos tolerates a wide plausible range.

use serde_json::{json, Map, Value};
use std::ops::Range;

pub(crate) const HEADER_SIZE: usize = 768;
// X8 and X9 captures contain 6–10 MiB including camera data after the mattes.
const MAX_REAR_BYTES: usize = 32 * 1024 * 1024;

/// Parse pixel dimensions from a JPEG (SOF0/1/2) or PNG (IHDR) payload.
pub(crate) fn image_dimensions(data: &[u8]) -> Option<(u32, u32)> {
    // PNG: 8-byte signature + IHDR
    if data.starts_with(b"\x89PNG\r\n\x1a\n") && data.len() > 24 {
        let w = u32::from_be_bytes([data[16], data[17], data[18], data[19]]);
        let h = u32::from_be_bytes([data[20], data[21], data[22], data[23]]);
        return Some((w, h));
    }
    // JPEG: scan markers for SOF0/1/2
    if data.starts_with(b"\xff\xd8") {
        let mut pos = 2usize;
        while pos + 4 <= data.len() {
            if data[pos] != 0xff {
                pos += 1;
                continue;
            }
            let marker = data[pos + 1];
            if marker == 0xc0 || marker == 0xc1 || marker == 0xc2 {
                if pos + 9 <= data.len() {
                    let h = u16::from_be_bytes([data[pos + 5], data[pos + 6]]) as u32;
                    let w = u16::from_be_bytes([data[pos + 7], data[pos + 8]]) as u32;
                    return Some((w, h));
                }
                return None;
            }
            if marker == 0xd8 || marker == 0x01 || (0xd0..=0xd7).contains(&marker) {
                pos += 2;
                continue;
            }
            let len = u16::from_be_bytes([data[pos + 2], data[pos + 3]]) as usize;
            if len < 2 {
                return None;
            }
            pos += 2 + len;
        }
    }
    None
}

pub(crate) fn read_u32le(d: &[u8], off: usize) -> Option<u32> {
    d.get(off..off + 4)
        .map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
}
pub(crate) fn read_u16le(d: &[u8], off: usize) -> Option<u16> {
    d.get(off..off + 2)
        .map(|b| u16::from_le_bytes([b[0], b[1]]))
}
pub(crate) fn read_i32le(d: &[u8], off: usize) -> Option<i32> {
    d.get(off..off + 4)
        .map(|b| i32::from_le_bytes([b[0], b[1], b[2], b[3]]))
}
pub(crate) fn read_f32le(d: &[u8], off: usize) -> Option<f32> {
    read_u32le(d, off).map(f32::from_bits)
}

struct PlaneStats {
    minimum: u8,
    maximum: u8,
    zero_count: usize,
    mean: f64,
}

fn plane_stats(plane: &[u8]) -> PlaneStats {
    let mut minimum = u8::MAX;
    let mut maximum = 0u8;
    let mut zero_count = 0usize;
    let mut sum = 0u64;
    for &v in plane {
        minimum = minimum.min(v);
        maximum = maximum.max(v);
        if v == 0 {
            zero_count += 1;
        }
        sum += v as u64;
    }
    PlaneStats {
        minimum,
        maximum,
        zero_count,
        mean: sum as f64 / plane.len() as f64,
    }
}

impl PlaneStats {
    fn json(&self, count: usize) -> Value {
        json!({
            "min": self.minimum,
            "max": self.maximum,
            "zeroCount": self.zero_count,
            "nonZeroCount": count - self.zero_count,
            "mean": self.mean,
        })
    }
}

pub(crate) struct ConfigSummary {
    pub(crate) version: f32,
    pub(crate) canvas_width: i32,
    pub(crate) canvas_height: i32,
    pub(crate) focus_x: i32,
    pub(crate) focus_y: i32,
    pub(crate) current_f_number: Option<f32>,
    pub(crate) object_distance: Option<i32>,
    pub(crate) focus_roi_type: Option<i32>,
}

pub(crate) fn parse_config(data: Option<&[u8]>) -> Option<ConfigSummary> {
    let data = data?;
    let version = read_f32le(data, 0)?;
    if !version.is_finite() || !(1.0..=4.0).contains(&version) {
        return None;
    }
    let canvas_width = read_i32le(data, 4)?;
    let canvas_height = read_i32le(data, 8)?;
    let focus_x = read_i32le(data, 12)?;
    let focus_y = read_i32le(data, 16)?;
    let current_f_number =
        read_f32le(data, 292).filter(|v| v.is_finite() && (1.0..=64.0).contains(v));
    let object_distance = read_i32le(data, 296).filter(|&v| v > 0);
    let focus_roi_type = read_i32le(data, 404);
    Some(ConfigSummary {
        version,
        canvas_width,
        canvas_height,
        focus_x,
        focus_y,
        current_f_number,
        object_distance,
        focus_roi_type,
    })
}

impl ConfigSummary {
    fn json(&self) -> Value {
        json!({
            "version": self.version,
            "canvasWidth": self.canvas_width,
            "canvasHeight": self.canvas_height,
            "focusX": self.focus_x,
            "focusY": self.focus_y,
            "currentFNumber": self.current_f_number,
            "objectDistance": self.object_distance,
            "focusROIType": self.focus_roi_type,
        })
    }
}

/// The calibration decision (R5 stage 3 closure).
#[derive(Debug, Clone)]
pub(crate) enum ScaleDecision {
    /// Producer quantization is present: pass the embedded scale through
    /// (upstream behaviour).
    Passthrough(f64),
    /// Zero-quantization variant: embedded scale unusable; use the p50
    /// physical formula derived from the focus window.
    CalibratedP50(f64),
    /// Per-photo depth curve from `rear.depth.config` mapped onto the
    /// observed Apple disparity span. Preferred over the physical
    /// reconstruction whenever the curve is present.
    CurveDerived(f64),
    /// Front-camera depth is an 8-bit map, not a rear rank plane. Stretch it
    /// across the Apple reference span; there is no producer scale to pass
    /// through.
    FrontStretch(f64),
}

impl ScaleDecision {
    pub(crate) fn scale(&self) -> f64 {
        match self {
            Self::Passthrough(v)
            | Self::CalibratedP50(v)
            | Self::CurveDerived(v)
            | Self::FrontStretch(v) => *v,
        }
    }

    fn json(&self) -> Value {
        match self {
            Self::Passthrough(s) => json!({
                "mode": "passthrough",
                "scale": s,
                "rationale": "producer quantization present; matches upstream behaviour",
            }),
            Self::CalibratedP50(s) => json!({
                "mode": "calibrated-p50",
                "scale": s,
                "rationale": "zero-quantization depth; focal*baseline/(disparity*distance) at the median focus-window rank",
            }),
            Self::CurveDerived(s) => json!({
                "mode": "curve-derived",
                "scale": s,
                "rationale": "per-photo rear.depth.config blur-strength curve maximum mapped onto the observed Apple absolute disparity span",
            }),
            Self::FrontStretch(s) => json!({
                "mode": "front-stretch",
                "scale": s,
                "rationale": "front.depth 8-bit map stretched across the Apple reference disparity span",
            }),
        }
    }
}

/// Smallest producer rank->disparity scale treated as usable.
///
/// Derivations other than a real float land here: OPPO stores the header scale
/// as `f32::from_bits` over the same 4 bytes as the raw uint32, so a producer
/// that writes an integer (observed `rawScaleUInt32 = 14`) reads back as a
/// denormal-ish `1.96e-44`. `is_finite() && > 0.0` accepts that and the whole
/// disparity span collapses to ~0, which Photos renders as "no depth at all".
pub(crate) const MIN_USABLE_SCALE: f64 = 1e-6;

/// A producer scale is only usable when it is finite and meaningfully non-zero.
pub(crate) fn usable_producer_scale(scale: f64) -> bool {
    scale.is_finite() && scale > MIN_USABLE_SCALE
}

/// Full-scale value of the OPPO per-photo blur-strength curve, observed as the
/// maximum across Find X8 Ultra and Find X10 samples (one X10 sample read 145).
pub(crate) const CURVE_FULL_SCALE: f64 = 150.0;

/// Apple's observed absolute disparity span for a typical portrait scene.
/// Measured on iPhone Air references: 2.127 on a 26mm wide scene, 1.546-1.898
/// at 52mm, 0.411-0.421 at the cropped 78mm setting.
pub(crate) const APPLE_REFERENCE_SPAN: f64 = 2.1;

/// The per-photo depth-scale indicator OPPO writes into `rear.depth.config`.
///
/// Layout (identical across every OPPO sample examined, both devices):
///   float 0       = version (4.0)
///   floats 1..4   = canvas width/height then focus x/y (u32 bit patterns)
///   floats 5..26  = supported simulated apertures (16, 14, .. 1.4)
///   floats 38..58 = per-aperture blur strength, increasing as the aperture
///                   opens
///
/// The curve maximum is a clean absolute-scale indicator, verified by the
/// parent across two devices and three lenses:
///   - it is byte-identical across aperture edits of the same photo (one photo
///     exported at f/16, f/9, f/6.3 and f/1.4 produced the same curve while the
///     depth payload hashes also matched), so it encodes depth, not rendering;
///   - it scales with the lens focal length (705 -> 50, 1468 -> 84, 1941 -> 145,
///     2063 -> 150), the behaviour expected of an absolute disparity scale.
///
/// This matters because the `focal*baseline/(disparity*distance)` reconstruction
/// disagrees with the producer's own scale by 1.8x..45x and drifts with the
/// shooting distance, while this value comes from the phone itself.
pub(crate) fn depth_curve_max(config: &[u8]) -> Option<f64> {
    const CURVE_START: usize = 38;
    const CURVE_END: usize = 59; // exclusive
    if config.len() < CURVE_END * 4 {
        return None;
    }
    let mut max = 0.0f64;
    for i in CURVE_START..CURVE_END {
        let b = &config[i * 4..i * 4 + 4];
        let v = f32::from_le_bytes([b[0], b[1], b[2], b[3]]) as f64;
        if v.is_finite() && v > max {
            max = v;
        }
    }
    (max > 0.0).then_some(max)
}

/// Observed envelope for the derived span. Apple reference portraits measure
/// 0.41..2.13, so a curve claiming far outside that range is untrusted.
pub(crate) const MIN_REFERENCE_SPAN: f64 = 0.3;
pub(crate) const MAX_REFERENCE_SPAN: f64 = 2.4;

/// Map the per-photo curve maximum onto the absolute disparity span Apple
/// expects, returned as a `rank -> disparity` scale (span = 255 * scale).
pub(crate) fn scale_from_depth_curve(config: &[u8]) -> Option<f64> {
    // Only trust the documented layout: version 1.0..=4.0 at float 0, which is
    // what `parse_config` validates. A different layout would make floats
    // 38..=58 meaningless.
    let version = f32::from_le_bytes(config.get(0..4)?.try_into().ok()?);
    if !(1.0..=4.0).contains(&version) {
        return None;
    }
    let max = depth_curve_max(config)?;
    let span = ((max / CURVE_FULL_SCALE) * APPLE_REFERENCE_SPAN)
        .clamp(MIN_REFERENCE_SPAN, MAX_REFERENCE_SPAN);
    let scale = span / 255.0;
    (scale.is_finite() && scale > 0.0).then_some(scale)
}

/// Physical scale formula shared by the diagnostic candidates and the p50
/// fallback: map a focus-window rank through the rank normalization into an
/// internal disparity, then `focal * baseline / (disparity * distance)`.
pub(crate) fn scale_for_rank(
    rank: f64,
    rank_maximum: u32,
    focal_length: f64,
    stereo_baseline: f64,
    object_distance: f64,
) -> f64 {
    let normalized = (rank / 255.0).clamp(0.0, 1.0);
    let internal_disparity = 65_535.0 - normalized * rank_maximum as f64;
    focal_length * stereo_baseline / (internal_disparity * object_distance)
}

/// Focus-window rank percentiles (p20/p50/p80) of the rank plane around the
/// config focus point, mapped into the source-image coordinate space.
pub(crate) fn focus_window_ranks(
    data: &[u8],
    width: usize,
    height: usize,
    config: &ConfigSummary,
    source_dims: (u32, u32),
) -> Option<Vec<u8>> {
    let (sw, sh) = source_dims;
    if sw == 0 || sh == 0 {
        return None;
    }
    if config.focus_x < 0
        || config.focus_y < 0
        || config.focus_x >= sw as i32
        || config.focus_y >= sh as i32
    {
        return None;
    }
    let nx = (config.focus_x as f64 / sw as f64).clamp(0.0, 1.0);
    let ny = (config.focus_y as f64 / sh as f64).clamp(0.0, 1.0);
    let center_x = ((nx * width as f64).floor() as usize).min(width - 1);
    let center_y = ((ny * height as f64).floor() as usize).min(height - 1);
    let radius_x = (width / 20).max(4);
    let radius_y = (height / 20).max(4);
    let min_x = center_x.saturating_sub(radius_x);
    let max_x = (center_x + radius_x).min(width - 1);
    let min_y = center_y.saturating_sub(radius_y);
    let max_y = (center_y + radius_y).min(height - 1);
    let mut ranks = Vec::with_capacity((max_x - min_x + 1) * (max_y - min_y + 1));
    for y in min_y..=max_y {
        for x in min_x..=max_x {
            ranks.push(*data.get(HEADER_SIZE + y * width + x)?);
        }
    }
    if ranks.is_empty() {
        return None;
    }
    ranks.sort_unstable();
    Some(ranks)
}

pub(crate) fn percentile(sorted: &[u8], fraction: f64) -> f64 {
    let idx = ((sorted.len() - 1) as f64 * fraction).round() as usize;
    sorted[idx.min(sorted.len() - 1)] as f64
}

#[derive(Debug, PartialEq)]
pub(crate) struct PortraitRejection {
    code: &'static str,
    pub message: &'static str,
}

const INCOMPLETE_DEPTH: PortraitRejection = PortraitRejection {
    code: "oppo-portrait-depth-truncated",
    message:
        "这张 OPPO 人像的景深数据不完整或已损坏。请使用相机原图，或关闭「人像模式」继续转换 HDR。",
};

pub(crate) struct FrontDepth {
    pub depth: Vec<u8>,
    pub config: Vec<u8>,
    pub width: usize,
    pub height: usize,
    pub version: f32,
    pub f_number: Option<f32>,
    pub segment: Option<Vec<u8>>,
    pub hair: Option<Vec<u8>>,
}

pub(crate) struct RearDepth {
    pub decoded: Vec<u8>,
    decoded_len: usize,
    pub width: usize,
    pub height: usize,
    pub ranks: Range<usize>,
    pub hair: Option<Range<usize>>,
    pub portrait: Range<usize>,
    pub pet: Option<Range<usize>>,
    compressed_len: usize,
    pub config: Option<ConfigSummary>,
    config_len: Option<usize>,
    pub decision: ScaleDecision,
    embedded_scale: f64,
    disparity_minimum: u16,
    disparity_maximum: u16,
    pub exponentiation: u8,
    focal_length: f64,
    stereo_baseline: f64,
}

pub(crate) enum OppoDepth {
    Front(FrontDepth),
    Rear(RearDepth),
}

pub(crate) fn source_dimensions(
    image: Option<(u32, u32)>,
    config: Option<&ConfigSummary>,
) -> (u32, u32) {
    // The focus is in full-resolution image pixels. The config canvas is a
    // preview-sized fallback for captures that omit src.image.
    image
        .or_else(|| config.map(|c| (c.canvas_width.max(0) as u32, c.canvas_height.max(0) as u32)))
        .unwrap_or((0, 0))
}

fn read_rear_depth(data: &[u8]) -> Result<RearDepth, PortraitRejection> {
    use crate::container::extract_tail_entry;
    use std::io::Read;

    let compressed = extract_tail_entry(data, "rear.depth").ok_or(INCOMPLETE_DEPTH)?;
    let mut decoder =
        zstd::Decoder::with_buffer(compressed.as_slice()).map_err(|_| INCOMPLETE_DEPTH)?;
    decoder
        .window_log_max(MAX_REAR_BYTES.ilog2())
        .map_err(|_| INCOMPLETE_DEPTH)?;
    let mut decoded = vec![0; HEADER_SIZE];
    decoder
        .read_exact(&mut decoded)
        .map_err(|_| INCOMPLETE_DEPTH)?;
    let width = read_u32le(&decoded, 0).ok_or(INCOMPLETE_DEPTH)? as usize;
    let height = read_u32le(&decoded, 4).ok_or(INCOMPLETE_DEPTH)? as usize;
    if decoded[0x25] == 0 || !(1..=16_384).contains(&width) || !(1..=16_384).contains(&height) {
        return Err(INCOMPLETE_DEPTH);
    }

    // The camera packs only the flagged planes, in hair/person/pet order.
    // The Apple portrait graph requires a person matte on rear captures.
    let mut cursor = HEADER_SIZE;
    let mut take = || {
        let start = cursor;
        cursor += width * height;
        start..cursor
    };
    let ranks = take();
    let hair = (decoded[0x24] != 0).then(&mut take);
    let portrait = take();
    let pet = (decoded[0x26] != 0).then(&mut take);
    if cursor > MAX_REAR_BYTES {
        return Err(INCOMPLETE_DEPTH);
    }
    decoded.resize(cursor, 0);
    decoder
        .read_exact(&mut decoded[HEADER_SIZE..])
        .map_err(|_| INCOMPLETE_DEPTH)?;

    // Check the end of the frame without retaining the camera's private suffix.
    let remaining = MAX_REAR_BYTES - cursor;
    let suffix = std::io::copy(
        &mut decoder.take(remaining as u64 + 1),
        &mut std::io::sink(),
    )
    .map_err(|_| INCOMPLETE_DEPTH)? as usize;
    if suffix > remaining {
        return Err(INCOMPLETE_DEPTH);
    }

    let config_bytes = extract_tail_entry(data, "rear.depth.config");
    let config = parse_config(config_bytes.as_deref());
    let embedded_scale = read_f32le(&decoded, 0x18).ok_or(INCOMPLETE_DEPTH)? as f64;
    let focal_length = read_f32le(&decoded, 0x1c).ok_or(INCOMPLETE_DEPTH)? as f64;
    let stereo_baseline = read_f32le(&decoded, 0x20).ok_or(INCOMPLETE_DEPTH)? as f64;
    let disparity_minimum = read_u16le(&decoded, 0x2e).ok_or(INCOMPLETE_DEPTH)?;
    let disparity_maximum = read_u16le(&decoded, 0x30).ok_or(INCOMPLETE_DEPTH)?;
    let exponentiation = decoded[0x32];
    let quantization_valid =
        disparity_maximum > disparity_minimum && (1..=2).contains(&exponentiation);
    // Only the physical fallback needs the full-resolution image dimensions
    // during planning. A usable producer scale is independent of the config.
    let decision = if quantization_valid && usable_producer_scale(embedded_scale) {
        ScaleDecision::Passthrough(embedded_scale)
    } else {
        let maximum = decoded[ranks.clone()].iter().copied().max().unwrap_or(0);
        if maximum == 0 {
            return Err(INCOMPLETE_DEPTH);
        }
        if let Some(scale) = config_bytes.as_deref().and_then(scale_from_depth_curve) {
            ScaleDecision::CurveDerived(scale)
        } else {
            let cfg = config.as_ref().ok_or(INCOMPLETE_DEPTH)?;
            let distance = cfg.object_distance.ok_or(INCOMPLETE_DEPTH)?;
            if focal_length <= 0.0 || stereo_baseline <= 0.0 {
                return Err(INCOMPLETE_DEPTH);
            }
            let image = extract_tail_entry(data, "src.image").and_then(|b| image_dimensions(&b));
            let focus = focus_window_ranks(
                &decoded,
                width,
                height,
                cfg,
                source_dimensions(image, Some(cfg)),
            )
            .ok_or(INCOMPLETE_DEPTH)?;
            let scale = scale_for_rank(
                percentile(&focus, 0.5),
                maximum as u32,
                focal_length,
                stereo_baseline,
                distance as f64,
            );
            if !scale.is_finite() || scale <= 0.0 {
                return Err(INCOMPLETE_DEPTH);
            }
            ScaleDecision::CalibratedP50(scale)
        }
    };
    Ok(RearDepth {
        decoded,
        decoded_len: cursor + suffix,
        width,
        height,
        ranks,
        hair,
        portrait,
        pet,
        compressed_len: compressed.len(),
        config,
        config_len: config_bytes.as_ref().map(Vec::len),
        decision,
        embedded_scale,
        focal_length,
        stereo_baseline,
        disparity_minimum,
        disparity_maximum,
        exponentiation,
    })
}

/// Planning, diagnostics and conversion use the same camera layout. Only a
/// source without an OPPO manifest falls through to other input policies.
pub(crate) fn read_oppo_depth(
    data: &[u8],
    names: &[String],
) -> Result<Option<OppoDepth>, PortraitRejection> {
    use crate::container::extract_tail_entry;

    if names.is_empty() {
        return Ok(None);
    }
    if names.iter().any(|n| n == "rear.depth") {
        return read_rear_depth(data).map(|rear| Some(OppoDepth::Rear(rear)));
    }
    if names.iter().any(|n| n == "front.depth") {
        let depth = extract_tail_entry(data, "front.depth").ok_or(INCOMPLETE_DEPTH)?;
        let config = extract_tail_entry(data, "front.depth.config").ok_or(INCOMPLETE_DEPTH)?;
        let version = read_f32le(&config, 0).ok_or(INCOMPLETE_DEPTH)?;
        let width = read_u32le(&config, 4).ok_or(INCOMPLETE_DEPTH)? as usize;
        let height = read_u32le(&config, 8).ok_or(INCOMPLETE_DEPTH)? as usize;
        if !(1.0..3.0).contains(&version)
            || !(1..=8192).contains(&width)
            || !(1..=8192).contains(&height)
            || depth.len() != width * height
        {
            return Err(INCOMPLETE_DEPTH);
        }
        // Only an absent mask may fall back to inference. A declared mask
        // whose payload cannot be read is part of the damaged capture.
        let mask = |key: &str| {
            names
                .iter()
                .any(|name| name == key)
                .then(|| extract_tail_entry(data, key).ok_or(INCOMPLETE_DEPTH))
                .transpose()
        };
        // Some front cameras append two unused rows to the person mask.
        let segment = mask("front.segment")?;
        if segment
            .as_ref()
            .is_some_and(|m| m.len() != depth.len() && m.len() != width * (height + 2))
        {
            return Err(INCOMPLETE_DEPTH);
        }
        let hair = mask("front.hair.mask")?;
        if hair.as_ref().is_some_and(|m| m.len() != depth.len()) {
            return Err(INCOMPLETE_DEPTH);
        }
        let f_number = read_f32le(&config, config.len() - 4).filter(|v| (1.0..=22.0).contains(v));
        return Ok(Some(OppoDepth::Front(FrontDepth {
            depth,
            config,
            version,
            width,
            height,
            segment,
            hair,
            f_number,
        })));
    }
    let edited = extract_tail_entry(data, "edit.project.config")
        .and_then(|bytes| {
            serde_json::from_slice::<Vec<Value>>(bytes.strip_suffix(&[0]).unwrap_or(&bytes)).ok()
        })
        .is_some_and(|effects| {
            effects
                .iter()
                .any(|e| e["effectName"] == "PortraitBlurEffect")
        });
    Err(if edited {
        PortraitRejection {
            code: "oppo-edited-no-depth",
            message: "这张 OPPO 相册编辑版没有保留原始景深。请使用相机原图，或关闭「人像模式」继续转换 HDR。",
        }
    } else {
        PortraitRejection {
            code: "oppo-no-depth",
            message: "这张照片缺少原始景深。请使用人像原图，或关闭「人像模式」继续转换 HDR。",
        }
    })
}

pub(crate) fn oppo_portrait_rejection(data: &[u8], names: &[String]) -> Option<PortraitRejection> {
    read_oppo_depth(data, names).err()
}

/// Full diagnostic + calibration report for one OPPO HEIC.
pub(crate) fn portrait_depth_report(data: &[u8]) -> Result<Value, String> {
    let names = crate::container::tail_entry_names(data);
    let mut report = Map::new();
    report.insert(
        "schema".into(),
        json!("xdremux-portrait-depth-diagnostic-v1"),
    );
    report.insert("available".into(), json!(false));
    report.insert("safeToTransform".into(), json!(false));
    report.insert("classification".into(), json!("missing-rear-depth"));
    report.insert("resources".into(), json!(names));
    let rear = match read_oppo_depth(data, &names) {
        Err(reason) => {
            report.insert("portraitRejection".into(), json!(reason.code));
            if reason == INCOMPLETE_DEPTH {
                report.insert("classification".into(), json!("invalid-depth"));
            }
            return Ok(Value::Object(report));
        }
        Ok(None) => return Ok(Value::Object(report)),
        Ok(Some(OppoDepth::Front(front))) => {
            report.insert("available".into(), json!(true));
            report.insert("safeToTransform".into(), json!(true));
            report.insert("classification".into(), json!("front-depth"));
            report.insert(
                "front".into(),
                json!({
                    "version": front.version,
                    "width": front.width,
                    "height": front.height,
                    "bytes": front.depth.len(),
                    "segmentBytes": front.segment.as_ref().map(Vec::len),
                    "hairBytes": front.hair.as_ref().map(Vec::len),
                    "currentFNumber": front.f_number,
                }),
            );
            let scale = APPLE_REFERENCE_SPAN / 255.0;
            report.insert(
                "calibration".into(),
                json!({ "decision": ScaleDecision::FrontStretch(scale).json() }),
            );
            return Ok(Value::Object(report));
        }
        Ok(Some(OppoDepth::Rear(rear))) => rear,
    };
    let config = rear.config;
    let decoded = rear.decoded;
    let (width, height) = (rear.width, rear.height);
    let plane_size = rear.ranks.len();
    report.insert("decodedBytes".into(), json!(rear.decoded_len));
    report.insert(
        "resourceLengths".into(),
        json!({
            "rear.depth": rear.compressed_len,
            "rear.depth.config": rear.config_len,
        }),
    );

    let raw_scale = read_u32le(&decoded, 0x18).ok_or("header truncated")?;
    let RearDepth {
        embedded_scale,
        focal_length,
        stereo_baseline,
        disparity_minimum,
        disparity_maximum,
        exponentiation,
        decision,
        ..
    } = rear;
    let rank_stats = plane_stats(&decoded[rear.ranks]);

    let mut planes = Map::new();
    planes.insert("rank".into(), rank_stats.json(plane_size));
    for (range, name) in [
        (rear.hair.as_ref(), "hair"),
        (Some(&rear.portrait), "portrait"),
        (rear.pet.as_ref(), "pet"),
    ] {
        if let Some(range) = range {
            planes.insert(
                name.into(),
                plane_stats(&decoded[range.clone()]).json(plane_size),
            );
        }
    }

    // ---- classification + calibration decision -----------------------------
    let quantization_valid =
        disparity_maximum > disparity_minimum && (1..=2).contains(&exponentiation);
    let zero_quantization = disparity_minimum == 0 && disparity_maximum == 0 && exponentiation == 0;
    let classification = if zero_quantization && rank_stats.maximum > 0 {
        "rear-v4-zero-quantization"
    } else if quantization_valid {
        "rear-v4-validated-quantization"
    } else {
        "rear-depth-invalid-quantization"
    };

    let src_dims =
        crate::container::extract_tail_entry(data, "src.image").and_then(|b| image_dimensions(&b));
    let source_dims = source_dimensions(src_dims, config.as_ref());

    // Diagnostic candidates (kept for parity with the Swift report).
    let mut calibration = Map::new();
    calibration.insert("classification".into(), json!(classification));
    calibration.insert(
        "producerQuantizationValid".into(),
        json!(quantization_valid),
    );
    calibration.insert("safeToTransform".into(), json!(quantization_valid));
    calibration.insert(
        "rankScaleInterpretations".into(),
        json!({"float32": embedded_scale, "uint32": raw_scale}),
    );
    calibration.insert("decision".into(), decision.json());
    if let (Some(cfg), Some(dist)) = (&config, config.as_ref().and_then(|c| c.object_distance)) {
        if rank_stats.maximum > 0 && focal_length > 0.0 && stereo_baseline > 0.0 {
            if let Some(ranks) = focus_window_ranks(&decoded, width, height, cfg, source_dims) {
                let mk = |f: f64| {
                    scale_for_rank(
                        percentile(&ranks, f),
                        rank_stats.maximum as u32,
                        focal_length,
                        stereo_baseline,
                        dist as f64,
                    )
                };
                calibration.insert(
                    "configDistanceScaleCandidates".into(),
                    json!({
                        "scaleForP20": mk(0.20),
                        "scaleForP50": mk(0.50),
                        "scaleForP80": mk(0.80),
                        "fullSpanForP50": mk(0.50) * 255.0,
                    }),
                );
            }
        }
    }

    report.insert("available".into(), json!(true));
    report.insert(
        "sourceImage".into(),
        src_dims
            .map(|(w, h)| json!({"width": w, "height": h}))
            .unwrap_or(Value::Null),
    );
    report.insert("safeToTransform".into(), json!(quantization_valid));
    report.insert("classification".into(), json!(classification));
    report.insert(
        "header".into(),
        json!({
            "width": width,
            "height": height,
            "rawScaleUInt32": raw_scale,
            "rawScaleFloat32": embedded_scale,
            "focalLengthPixels": focal_length,
            "stereoBaseline": stereo_baseline,
            "hairPlanePresent": rear.hair.is_some(),
            "portraitPlanePresent": true,
            "petPlanePresent": rear.pet.is_some(),
            "disparityMinimum": disparity_minimum,
            "disparityMaximum": disparity_maximum,
            "disparityExponentiation": exponentiation,
        }),
    );
    report.insert("planes".into(), Value::Object(planes));
    report.insert(
        "config".into(),
        config.as_ref().map(|c| c.json()).unwrap_or(Value::Null),
    );
    report.insert("calibration".into(), Value::Object(calibration));
    Ok(Value::Object(report))
}

/// CLI entry: `portrait-depth <input.heic> [output.json]`.
pub(crate) fn cmd_portrait_depth(args: &[String]) -> Result<(), String> {
    if args.is_empty() {
        return Err("portrait-depth: expected <input.heic> [output.json]".into());
    }
    let data = std::fs::read(&args[0]).map_err(|e| format!("read {}: {e}", args[0]))?;
    let report = portrait_depth_report(&data)?;
    let text = serde_json::to_string_pretty(&report).map_err(|e| e.to_string())?;
    if let Some(out) = args.get(1) {
        std::fs::write(out, &text).map_err(|e| format!("write {out}: {e}"))?;
        println!("portrait-depth: report written to {out}");
    } else {
        println!("{text}");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::container::test_support::tail_file;

    fn rear_record(flags: [u8; 3]) -> Vec<u8> {
        let planes = 1 + flags.iter().filter(|f| **f != 0).count();
        let mut data = vec![0; HEADER_SIZE + 8 * 8 * planes];
        data[..4].copy_from_slice(&8u32.to_le_bytes());
        data[4..8].copy_from_slice(&8u32.to_le_bytes());
        data[0x18..0x1c].copy_from_slice(&0.008_f32.to_le_bytes());
        data[0x30..0x32].copy_from_slice(&255u16.to_le_bytes());
        data[0x32] = 1;
        data[0x24..0x27].copy_from_slice(&flags);
        data[HEADER_SIZE..HEADER_SIZE + 64].fill(128);
        data
    }

    fn assert_incomplete(photo: &[u8]) {
        let names = crate::container::tail_entry_names(photo);
        assert_eq!(
            oppo_portrait_rejection(photo, &names),
            Some(INCOMPLETE_DEPTH)
        );
        let report = portrait_depth_report(photo).unwrap();
        assert_eq!(report["portraitRejection"], "oppo-portrait-depth-truncated");
        assert_eq!(report["available"], false);
        assert_eq!(report["safeToTransform"], false);
        assert_eq!(
            crate::portrait::run_portrait(photo, &[], crate::portrait::BaseOrigin::OppoPrimary)
                .unwrap_err(),
            INCOMPLETE_DEPTH.message,
        );
    }

    #[test]
    fn edited_portrait_requires_depth_even_with_an_edit_recipe() {
        let config = (
            "edit.project.config",
            &b"[{\"effectName\":\"PortraitBlurEffect\"}]\0"[..],
        );
        let edited = tail_file(&[config]);
        assert_eq!(
            portrait_depth_report(&edited).unwrap()["portraitRejection"],
            "oppo-edited-no-depth"
        );
        let ordinary = tail_file(&[("src.image", b"base"), ("edit.project.entity", b"{}")]);
        assert_eq!(
            portrait_depth_report(&ordinary).unwrap()["portraitRejection"],
            "oppo-no-depth"
        );
        let record = zstd::encode_all(&rear_record([0, 1, 0])[..], 0).unwrap();
        let rear = tail_file(&[config, ("rear.depth", &record)]);
        assert_eq!(
            oppo_portrait_rejection(&rear, &crate::container::tail_entry_names(&rear)),
            None
        );
    }

    #[test]
    fn rear_rank_and_every_flagged_plane_must_fit() {
        let decoded = rear_record([1, 1, 1]);
        let compress =
            |data: &[u8]| tail_file(&[("rear.depth", &zstd::encode_all(data, 0).unwrap())]);
        let complete = compress(&decoded);
        let report = portrait_depth_report(&complete).unwrap();
        assert_eq!(report["available"], true);
        for name in ["rank", "hair", "portrait", "pet"] {
            assert!(report["planes"][name].is_object());
        }
        for last in 1..=4 {
            assert_incomplete(&compress(&decoded[..HEADER_SIZE + last * 64 - 1]));
        }
        // A rank plane alone cannot supply an Apple person matte.
        assert_incomplete(&compress(&rear_record([0, 0, 0])));
    }

    #[test]
    fn rear_depth_retains_only_planes_and_checks_the_whole_frame() {
        let mut record = rear_record([1, 1, 0]);
        let planes_end = record.len();
        record.extend_from_slice(&[7; 8192]);
        let compressed = zstd::encode_all(&record[..], 0).unwrap();
        let photo = tail_file(&[("rear.depth", &compressed)]);
        let rear = read_rear_depth(&photo).unwrap();
        assert_eq!(rear.decoded, record[..planes_end]);
        assert_eq!(
            portrait_depth_report(&photo).unwrap()["decodedBytes"],
            record.len()
        );
        assert_incomplete(&tail_file(&[(
            "rear.depth",
            &compressed[..compressed.len() - 1],
        )]));
    }

    #[test]
    fn rear_depth_limits_the_camera_suffix_as_well_as_the_planes() {
        use std::io::{Read, Write};

        let record = rear_record([1, 1, 0]);
        let mut encoder = zstd::Encoder::new(Vec::new(), 1).unwrap();
        encoder.write_all(&record).unwrap();
        let padding = MAX_REAR_BYTES + 1 - record.len();
        std::io::copy(&mut std::io::repeat(0).take(padding as u64), &mut encoder).unwrap();
        let compressed = encoder.finish().unwrap();
        assert_incomplete(&tail_file(&[("rear.depth", &compressed)]));
    }

    #[test]
    fn rear_depth_needs_a_usable_scale_even_when_the_planes_are_complete() {
        let mut record = rear_record([0, 1, 0]);
        let compress = |data: &[u8]| zstd::encode_all(data, 0).unwrap();
        let photo = tail_file(&[("rear.depth", &compress(&record))]);
        assert_eq!(
            portrait_depth_report(&photo).unwrap()["calibration"]["decision"]["mode"],
            "passthrough"
        );

        record[0x18..0x1c].fill(0);
        record[0x30..0x33].fill(0);
        let rear = compress(&record);
        assert_incomplete(&tail_file(&[("rear.depth", &rear)]));
        let mut config = vec![0; 320];
        config[..4].copy_from_slice(&1.2f32.to_le_bytes());
        config[38 * 4..39 * 4].copy_from_slice(&10f32.to_le_bytes());
        let photo = tail_file(&[("rear.depth", &rear), ("rear.depth.config", &config)]);
        assert_eq!(
            portrait_depth_report(&photo).unwrap()["calibration"]["decision"]["mode"],
            "curve-derived"
        );
        record[HEADER_SIZE..HEADER_SIZE + 64].fill(0);
        assert_incomplete(&tail_file(&[
            ("rear.depth", &compress(&record)),
            ("rear.depth.config", &config),
        ]));
    }

    #[test]
    fn rear_depth_can_use_the_physical_focus_window_when_the_curve_is_missing() {
        let mut record = rear_record([0, 1, 0]);
        record[0x18..0x1c].fill(0);
        record[0x1c..0x20].copy_from_slice(&2800f32.to_le_bytes());
        record[0x20..0x24].copy_from_slice(&7f32.to_le_bytes());
        let compressed = zstd::encode_all(&record[..], 0).unwrap();
        let mut config = vec![0; 320];
        config[..4].copy_from_slice(&1.2f32.to_le_bytes());
        for (offset, value) in [(4, 80i32), (8, 60), (12, 40), (16, 30), (296, 800)] {
            config[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
        }
        let photo = tail_file(&[("rear.depth", &compressed), ("rear.depth.config", &config)]);
        assert_eq!(
            portrait_depth_report(&photo).unwrap()["calibration"]["decision"]["mode"],
            "calibrated-p50"
        );
        config[12..16].copy_from_slice(&100i32.to_le_bytes());
        assert_incomplete(&tail_file(&[
            ("rear.depth", &compressed),
            ("rear.depth.config", &config),
        ]));
    }

    #[test]
    fn unreadable_rear_depth_keeps_the_rejection_in_diagnostics() {
        assert_incomplete(&tail_file(&[("rear.depth", b"not-a-zstd-payload")]));
        let short = zstd::encode_all(&[0u8; 12][..], 0).unwrap();
        assert_incomplete(&tail_file(&[("rear.depth", &short)]));
    }

    fn front_config() -> [u8; 12] {
        let mut config = [0u8; 12];
        config[0..4].copy_from_slice(&1.2f32.to_le_bytes());
        config[4..8].copy_from_slice(&4u32.to_le_bytes());
        config[8..12].copy_from_slice(&2u32.to_le_bytes());
        config
    }

    #[test]
    fn front_depth_checks_dimensions_and_optional_masks_before_conversion() {
        let config = front_config();
        let depth = ("front.depth", &[56u8; 8][..]);
        let layout = ("front.depth.config", &config[..]);
        assert_incomplete(&tail_file(&[depth]));
        assert_incomplete(&tail_file(&[layout, ("front.depth", &[56; 7])]));
        for mask in ["front.segment", "front.hair.mask"] {
            assert_incomplete(&tail_file(&[depth, layout, (mask, &[254; 7])]));
        }
        for len in [8, 16] {
            let front = tail_file(&[depth, layout, ("front.segment", &vec![254; len])]);
            assert_eq!(
                portrait_depth_report(&front).unwrap()["safeToTransform"],
                true
            );
        }
    }

    #[test]
    fn declared_front_masks_must_be_readable() {
        let config = front_config();
        let depth = ("front.depth", &[56u8; 8][..]);
        let layout = ("front.depth.config", &config[..]);
        let bare = tail_file(&[depth, layout]);
        assert_eq!(
            portrait_depth_report(&bare).unwrap()["safeToTransform"],
            true
        );
        for mask in ["front.segment", "front.hair.mask"] {
            let mut front = tail_file(&[(mask, &[254; 8]), depth, layout]);
            // The first entry starts 28 bytes before the manifest. Offset
            // 98 points before the file, leaving the name and size intact.
            let field = br#""offset":28"#;
            let index = front.windows(field.len()).position(|w| w == field).unwrap();
            front[index + field.len() - 2] = b'9';
            assert!(crate::container::extract_tail_entry(&front, mask).is_none());
            assert_incomplete(&front);
        }
    }

    #[test]
    fn missing_rear_depth_is_reported_without_transforming() {
        let report = portrait_depth_report(b"not-an-heic").expect("diagnostic report");
        assert_eq!(report["classification"], "missing-rear-depth");
        assert_eq!(report["safeToTransform"], false);
        assert_eq!(report["available"], false);
    }

    #[test]
    fn producer_scale_must_be_finite_and_meaningfully_nonzero() {
        // Real producer scales (Find X8 Ultra passthrough, 0.0075..0.0102).
        assert!(usable_producer_scale(0.0075));
        assert!(usable_producer_scale(1e-6 + f64::EPSILON));
        // rawScaleUInt32 = 14 reinterpreted as f32: accepted before, but it
        // collapses the disparity span to ~0 and Photos then ignores depth.
        assert!(!usable_producer_scale(f32::from_bits(14) as f64));
        assert!(!usable_producer_scale(0.0));
        assert!(!usable_producer_scale(1e-6));
        assert!(!usable_producer_scale(-0.0075));
        assert!(!usable_producer_scale(f64::NAN));
        assert!(!usable_producer_scale(f64::INFINITY));
    }

    #[test]
    #[ignore = "requires XDREMUX_OPPO_PORTRAIT, XDREMUX_OPPO_EDITED and XDREMUX_OPPO_TRUNCATED"]
    fn oppo_portrait_pipeline_preserves_rejected_targets() {
        let out = std::env::temp_dir().join(format!("xdremux-depth-{}.heic", std::process::id()));
        let path = out.to_str().unwrap();
        for (key, reason) in [
            ("XDREMUX_OPPO_PORTRAIT", None),
            ("XDREMUX_OPPO_EDITED", Some("oppo-edited-no-depth")),
            (
                "XDREMUX_OPPO_TRUNCATED",
                Some("oppo-portrait-depth-truncated"),
            ),
        ] {
            let input = std::env::var(key).expect(key);
            let report = portrait_depth_report(&std::fs::read(&input).unwrap()).unwrap();
            assert_eq!(report["portraitRejection"].as_str(), reason);
            for portrait in [true, false] {
                let config = json!({"outputMode": "apple", "applePortrait": portrait}).to_string();
                let plan = crate::pipeline::plan_output(&input, &config);
                let rejected = portrait && reason.is_some();
                assert_eq!(plan["convertible"], !rejected, "{key}: {plan}");
                if rejected {
                    std::fs::write(&out, b"KEEP").unwrap();
                }
                let run = crate::pipeline::run_pipeline(&input, path, &config, 0);
                assert_eq!(run["success"], !rejected, "{key}: {run}");
                if rejected {
                    assert!(run["errorMessage"].is_string());
                    assert_eq!(plan["convertError"], run["errorMessage"]);
                    assert_eq!(std::fs::read(&out).unwrap(), b"KEEP");
                } else if portrait {
                    assert_eq!(run["verified"], json!(["iso", "portrait"]));
                } else {
                    assert_eq!(run["verified"], json!(["iso"]));
                }
                std::fs::remove_file(&out).unwrap();
            }
        }
    }
}
