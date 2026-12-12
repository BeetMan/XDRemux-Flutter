//! R5: native Portrait graph writer. Attaches a disparity auxiliary map +
//! portrait effects mattes + Apple sidecars to a converted base, so Photos
//! shows the depth (aperture) slider.
//!
//! Data flow (all formulas ported from the Swift pipeline and verified
//! numerically against the golden candidates):
//!   rear.depth (zstd) -> rank plane -> disparity floats
//!     value = near - pow(rank/255, exponentiation) * span,
//!     span = 255 * scale, near = span, far = 0
//!   scale = calibration decision (passthrough embedded, or p50 fallback for
//!     the zero-quantization producer variant)
//!   quantization: linear remap to 0..=255 with apdi FloatMin/Max = the
//!     actual data range (what ImageIO records for f16->u8 storage)
//!   REND = static template + 7 dynamic records from the recovered XHLRB
//!     scaler formulas (+0x01c5 gain-map headroom)
//!
//! Mattes v1: the OPPO portrait plane upscaled 2x stands in for the
//! person/skin/teeth/glasses mattes, the OPPO hair plane for the hair matte
//! (the Swift pipeline fused Vision semantic mattes with these planes as
//! priors; portable semantic mattes are the R4 segmenter's later job).

#[cfg(test)]
#[path = "portrait_tests.rs"]
mod tests;

use crate::isobmff::{self, BoxHeader, IlocEntry, IpmaEntry, IrefEntry, ParsedMeta};

use crate::portrait_consts::{PORTRAIT_MAKER_NOTE, REND_TEMPLATE};
use crate::portrait_depth as pd;
use crate::portrait_graft::{self, find_top, idat_payload, top_level_boxes};

const AUXC_DISPARITY: &[u8] = b"urn:mpeg:hevc:2015:auxid:2";
const AUXC_PORTRAIT_MATTE: &[u8] = b"urn:com:apple:photo:2018:aux:portraiteffectsmatte";
const AUXC_SKIN: &[u8] = b"urn:com:apple:photo:2019:aux:semanticskinmatte";
const AUXC_HAIR: &[u8] = b"urn:com:apple:photo:2019:aux:semantichairmatte";
const AUXC_TEETH: &[u8] = b"urn:com:apple:photo:2019:aux:semanticteethmatte";
const AUXC_GLASSES: &[u8] = b"urn:com:apple:photo:2020:aux:semanticglassesmatte";

// Device-specific calibration block (this OPPO unit; see portrait_consts.rs).
const INTRINSIC_REF_W: u32 = 4208;
const INTRINSIC_REF_H: u32 = 3156;
const INTRINSIC: [f64; 9] = [
    2860.37890625,
    0.0,
    0.0,
    0.0,
    2860.37890625,
    0.0,
    2098.31103515625,
    1591.0140380859375,
    1.0,
];
const INV_LENS_DISTORTION: [f64; 8] = [
    0.0,
    0.54487484693527222,
    -0.05080728605389595,
    0.0016805990599095821,
    7.3705832619452849e-06,
    -1.7933325580088422e-06,
    3.9592695344481392e-08,
    -2.6891447402199731e-10,
];
const LENS_DISTORTION: [f64; 8] = [
    0.0,
    -0.55521947145462036,
    0.053949449211359024,
    -0.0018901334842666984,
    -4.6210166146920528e-06,
    1.9594019704527454e-06,
    -4.5183909946899803e-08,
    3.1430857916348032e-10,
];
const DISTORTION_CENTER_X: f64 = 2105.552734375;
const DISTORTION_CENTER_Y: f64 = 1589.492919921875;
const PIXEL_SIZE_MM: f64 = 0.002546086957;

/// Structured parse of the rear.depth payload (depth header + full planes).
struct DepthData {
    width: usize,
    height: usize,
    ranks: Vec<u8>,
    hair: Option<Vec<u8>>,
    portrait: Option<Vec<u8>>,
    embedded_scale: f64,
    exponentiation: u8,
    disparity_minimum: u16,
    disparity_maximum: u16,
    near_object_detected: bool,
    focal_length: f64,
    stereo_baseline: f64,
    config: Option<pd::ConfigSummary>,
    decision: pd::ScaleDecision,
    src_dims: (u32, u32),
}

fn parse_depth(source: &[u8]) -> Result<DepthData, String> {
    if crate::container::extract_tail_entry(source, "rear.depth").is_some() {
        return parse_rear_depth(source);
    }
    parse_front_depth(source)
}

/// Front-camera portrait. `front.depth` is raw 8-bit gray, `front.segment`
/// is the person mask, and `front.hair.mask` is the hair mask. The config's
/// first two integers are the depth width and height. Which end of the gray
/// scale is near is read from the person mask, see [front_near_is_high].
fn parse_front_depth(source: &[u8]) -> Result<DepthData, String> {
    let depth = crate::container::extract_tail_entry(source, "front.depth")
        .ok_or("no rear.depth or front.depth tail entry (not an OPPO portrait photo?)")?;
    let config_bytes = crate::container::extract_tail_entry(source, "front.depth.config")
        .ok_or("front.depth is present but front.depth.config is missing")?;
    let version = pd::read_f32le(&config_bytes, 0).ok_or("front.depth.config truncated")?;
    if !version.is_finite() || !(1.0..3.0).contains(&version) {
        return Err(format!(
            "front.depth.config version {version} is not a front-camera layout"
        ));
    }
    let width = pd::read_u32le(&config_bytes, 4).ok_or("front.depth.config truncated")? as usize;
    let height = pd::read_u32le(&config_bytes, 8).ok_or("front.depth.config truncated")? as usize;
    if width == 0 || height == 0 || width > 8_192 || height > 8_192 {
        return Err("front.depth dimensions invalid".into());
    }
    let plane = width * height;
    if depth.len() != plane {
        return Err(format!(
            "front.depth is {} bytes, config says {width}x{height}",
            depth.len()
        ));
    }
    let portrait = match crate::container::extract_tail_entry(source, "front.segment") {
        Some(segment) if segment.len() == plane => Some(segment),
        // Observed segment is the depth size plus two trailing rows.
        Some(segment) if segment.len() == width * (height + 2) => Some(segment[..plane].to_vec()),
        Some(segment) => {
            return Err(format!(
                "front.segment is {} bytes, expected {plane} or {}",
                segment.len(),
                width * (height + 2)
            ));
        }
        None => Some(person_mask_from_near_depth(&depth)),
    };
    // Rear ranks use 0 as near, so near gray values must end up low.
    let ranks: Vec<u8> = if front_near_is_high(&depth, portrait.as_deref()) {
        depth.iter().map(|value| 255 - value).collect()
    } else {
        depth
    };
    let hair = crate::container::extract_tail_entry(source, "front.hair.mask")
        .filter(|mask| mask.len() == plane);
    let src_dims = crate::container::extract_tail_entry(source, "src.image")
        .and_then(|bytes| pd::image_dimensions(&bytes))
        .or_else(|| {
            let w = pd::read_u32le(&config_bytes, 64)?;
            let h = pd::read_u32le(&config_bytes, 68)?;
            (w > 100 && h > 100 && w < 20_000 && h < 20_000).then_some((w, h))
        })
        .unwrap_or((width as u32, height as u32));
    let f_number = pd::read_f32le(&config_bytes, config_bytes.len().saturating_sub(4))
        .filter(|value| value.is_finite() && (1.0..=22.0).contains(value));
    let (focus_x, focus_y) =
        person_focus(portrait.as_deref().unwrap_or(&[]), width, height, src_dims);
    let person_fraction = portrait
        .as_deref()
        .map(|mask| mask.iter().filter(|byte| **byte >= 128).count() as f64 / plane as f64)
        .unwrap_or(0.0);
    let scale = pd::APPLE_REFERENCE_SPAN / 255.0;
    Ok(DepthData {
        width,
        height,
        ranks,
        hair,
        portrait,
        embedded_scale: 0.0,
        exponentiation: 1,
        disparity_minimum: 0,
        disparity_maximum: 0,
        near_object_detected: person_fraction > 0.08,
        focal_length: 0.0,
        stereo_baseline: 0.0,
        config: Some(pd::ConfigSummary {
            version,
            canvas_width: src_dims.0 as i32,
            canvas_height: src_dims.1 as i32,
            focus_x,
            focus_y,
            current_f_number: f_number,
            object_distance: None,
            focus_roi_type: None,
        }),
        decision: pd::ScaleDecision::FrontStretch(scale),
        src_dims,
    })
}

/// Whether high `front.depth` values are near. The person is the near subject
/// of a front-camera portrait, so the side of the gray scale the person mask
/// sits on is the near side. Both camera originals checked store near as low:
/// one has the person around 93, the chair behind at 140 to 160 and the far
/// wall above 224, the other the person at 56 and the background at 232. A
/// mask that does not split the plane decides nothing, and low = near is
/// taken. See docs/modules/portrait-pipeline.md §3.2.
fn front_near_is_high(depth: &[u8], person: Option<&[u8]>) -> bool {
    let Some(mask) = person.filter(|mask| mask.len() == depth.len()) else {
        return false;
    };
    let (mut inside, mut inside_count, mut outside, mut outside_count) = (0u64, 0u64, 0u64, 0u64);
    for (&value, &covered) in depth.iter().zip(mask) {
        if covered >= 128 {
            inside += value as u64;
            inside_count += 1;
        } else {
            outside += value as u64;
            outside_count += 1;
        }
    }
    // Either side below 1% of the plane says nothing about the other.
    let floor = depth.len() as u64 / 100;
    if inside_count <= floor || outside_count <= floor {
        return false;
    }
    // mean(inside) > mean(outside), without the divisions.
    inside * outside_count > outside * inside_count
}

/// Person mask for a file without `front.segment`: the near half of the gray
/// scale, near being low. In the two camera originals the person sits at 56
/// and 93 and the nearest thing behind them at 140.
fn person_mask_from_near_depth(depth: &[u8]) -> Vec<u8> {
    depth
        .iter()
        .map(|value| if *value < 128 { 254 } else { 0 })
        .collect()
}

/// Focus point in source pixels, at the centroid of the person mask.
fn person_focus(mask: &[u8], width: usize, height: usize, src: (u32, u32)) -> (i32, i32) {
    let mut count = 0u64;
    let mut sum_x = 0u64;
    let mut sum_y = 0u64;
    for y in 0..height {
        for x in 0..width {
            if mask.get(y * width + x).copied().unwrap_or(0) >= 128 {
                sum_x += x as u64;
                sum_y += y as u64;
                count += 1;
            }
        }
    }
    if count == 0 || width == 0 || height == 0 {
        return (src.0 as i32 / 2, src.1 as i32 / 2);
    }
    let cx = sum_x as f64 / count as f64;
    let cy = sum_y as f64 / count as f64;
    (
        (cx * src.0 as f64 / width as f64).round() as i32,
        (cy * src.1 as f64 / height as f64).round() as i32,
    )
}

fn parse_rear_depth(source: &[u8]) -> Result<DepthData, String> {
    let compressed = crate::container::extract_tail_entry(source, "rear.depth")
        .ok_or("no rear.depth tail entry (not an OPPO portrait photo?)")?;
    let config_bytes = crate::container::extract_tail_entry(source, "rear.depth.config");
    let decoded =
        zstd::decode_all(compressed.as_slice()).map_err(|e| format!("rear.depth zstd: {e}"))?;
    if decoded.len() < pd::HEADER_SIZE {
        return Err("rear.depth shorter than 768-byte header".into());
    }
    let width = pd::read_u32le(&decoded, 0).ok_or("header truncated")? as usize;
    let height = pd::read_u32le(&decoded, 4).ok_or("header truncated")? as usize;
    if width == 0 || height == 0 || width > 16_384 || height > 16_384 {
        return Err("rear.depth dimensions invalid".into());
    }
    let plane_size = width * height;
    if decoded.len() < pd::HEADER_SIZE + plane_size {
        return Err("rank plane truncated".into());
    }
    let ranks = decoded[pd::HEADER_SIZE..pd::HEADER_SIZE + plane_size].to_vec();
    let hair_present = decoded[0x24] != 0;
    let portrait_present = decoded[0x25] != 0;
    let pet_present = decoded[0x26] != 0;
    let mut cursor = pd::HEADER_SIZE + plane_size;
    let mut take = |present: bool| -> Option<Vec<u8>> {
        if !present {
            return None;
        }
        let plane = decoded.get(cursor..cursor + plane_size).map(|p| p.to_vec());
        cursor += plane_size;
        plane
    };
    let hair = take(hair_present);
    let portrait = take(portrait_present);
    let _pet = take(pet_present);

    let raw_scale = pd::read_u32le(&decoded, 0x18).ok_or("header truncated")?;
    let embedded_scale = f32::from_bits(raw_scale) as f64;
    let focal_length = pd::read_f32le(&decoded, 0x1c).ok_or("header truncated")? as f64;
    let stereo_baseline = pd::read_f32le(&decoded, 0x20).ok_or("header truncated")? as f64;
    let near_object_detected = decoded[0x27] != 0;
    let disparity_minimum = pd::read_u16le(&decoded, 0x2e).ok_or("header truncated")?;
    let disparity_maximum = pd::read_u16le(&decoded, 0x30).ok_or("header truncated")?;
    let exponentiation = decoded[0x32];

    let config = pd::parse_config(config_bytes.as_deref());
    let src_dims = crate::container::extract_tail_entry(source, "src.image")
        .and_then(|b| pd::image_dimensions(&b))
        .or_else(|| {
            config
                .as_ref()
                .map(|c| (c.canvas_width.max(0) as u32, c.canvas_height.max(0) as u32))
        })
        .unwrap_or((0, 0));

    // Calibration decision (same rule as the diagnostic): passthrough when
    // producer quantization is valid, otherwise the p50 physical fallback.
    let quantization_valid =
        disparity_maximum > disparity_minimum && (1..=2).contains(&exponentiation);
    let rank_max = ranks.iter().copied().max().unwrap_or(0);
    let decision = if quantization_valid && pd::usable_producer_scale(embedded_scale) {
        pd::ScaleDecision::Passthrough(embedded_scale)
    } else if rank_max > 0 {
        // The empty-rank gate applies to every calibrated path, and the curve
        // is preferred over the physical reconstruction when available.
        if let Some(scale) = config_bytes.as_deref().and_then(pd::scale_from_depth_curve) {
            pd::ScaleDecision::CurveDerived(scale)
        } else {
            let cfg = config.as_ref();
            let dist = cfg.and_then(|c| c.object_distance).filter(|&d| d > 0);
            match (cfg, dist) {
                (Some(cfg), Some(dist)) if focal_length > 0.0 && stereo_baseline > 0.0 => {
                    match pd::focus_window_ranks(&decoded, width, height, cfg, src_dims) {
                        Some(sorted) => {
                            let p50 = pd::percentile(&sorted, 0.50);
                            let scale = pd::scale_for_rank(
                                p50,
                                rank_max as u32,
                                focal_length,
                                stereo_baseline,
                                dist as f64,
                            );
                            if scale.is_finite() && scale > 0.0 {
                                pd::ScaleDecision::CalibratedP50(scale)
                            } else {
                                pd::ScaleDecision::Unavailable("p50 formula non-finite".into())
                            }
                        }
                        None => pd::ScaleDecision::Unavailable("focus window out of range".into()),
                    }
                }
                _ => pd::ScaleDecision::Unavailable(
                    "missing objectDistance/focalLength/stereoBaseline".into(),
                ),
            }
        }
    } else {
        pd::ScaleDecision::Unavailable("empty rank plane".into())
    };

    Ok(DepthData {
        width,
        height,
        ranks,
        hair,
        portrait,
        embedded_scale,
        exponentiation,
        disparity_minimum,
        disparity_maximum,
        near_object_detected,
        focal_length,
        stereo_baseline,
        config,
        decision,
        src_dims,
    })
}

/// Per-pixel disparity: near - pow(rank/255, exp) * span, quantized linearly
/// to 0..=255; returns (u8 plane, float_min, float_max).
fn build_disparity(
    ranks: &[u8],
    exponentiation: u8,
    scale: f64,
    stretch_to_span: bool,
) -> (Vec<u8>, f64, f64, (f64, f64)) {
    let span = 255.0 * scale;
    let exp = exponentiation.max(1) as f64; // zero-quant variant is patched to 1
    let normalized: Vec<f64> = ranks
        .iter()
        .map(|&r| (r as f64 / 255.0).powf(exp))
        .collect();
    // A curve-derived scale is a target for the *usable* range, so stretch this
    // scene's rank distribution across the whole span and let the declared
    // FloatMin/FloatMax carry the absolute scale. Producer-supplied scales keep
    // the legacy mapping (the scene's own rank coverage sets the used range).
    let (lo, hi) = if stretch_to_span {
        let mn = normalized.iter().copied().fold(f64::INFINITY, f64::min);
        let mx = normalized.iter().copied().fold(f64::NEG_INFINITY, f64::max);
        (mn, (mx - mn).max(1e-9))
    } else {
        (0.0, 1.0)
    };
    let floats: Vec<f32> = normalized
        .iter()
        .map(|&n| (span * (1.0 - (n - lo) / hi)).clamp(0.0, span) as f32)
        .collect();
    let mut min = f32::INFINITY;
    let mut max = f32::NEG_INFINITY;
    for &v in &floats {
        min = min.min(v);
        max = max.max(v);
    }
    let range = (max - min).max(1e-9);
    let quantized: Vec<u8> = floats
        .iter()
        .map(|&v| ((v - min) / range * 255.0).round().clamp(0.0, 255.0) as u8)
        .collect();
    // The normalization window is returned so the REND focus value can be
    // mapped through exactly the same transform as the pixels.
    (quantized, min as f64, max as f64, (lo, hi))
}

/// Recovered XHLRB CPU scaler (iOS 26.5 ControlLogicForXHLRB): dynamic REND
/// record values from scene activation + gain-map headroom.
fn xhlrb_dynamic_values(
    activation: f64,
    headroom_stops: f64,
    profile_is_1x: bool,
) -> Vec<(u16, f64)> {
    let activation = activation.clamp(0.0, 1.0);
    let headroom = headroom_stops.max(0.0);
    let headroom_factor = headroom.min(4.0) / 4.0;
    let max_intensity = if profile_is_1x { 0.25 } else { 0.10 };
    let max_weight = if profile_is_1x { 20.0 } else { 23.0 };
    let max_obscene = if profile_is_1x { 0.60 } else { 0.70 };
    let secondary = activation * headroom_factor;
    vec![
        (0x0190, (50.0 * activation).round()),
        (0x0191, 0.25 * activation),
        (0x0192, 12.0 * activation),
        (0x0193, max_intensity * activation),
        (0x01c2, 8.0 * secondary),
        (0x01c3, max_weight * secondary),
        (0x01c4, max_obscene * secondary),
        (0x01c5, headroom),
    ]
}

/// Patch the dynamic records in the REND template. Record types: 1 = f32
/// bits, 2 = i32, 3/4 = u32 (per the Swift builder).
fn patch_rend(dynamic: &[(u16, f64)]) -> Result<Vec<u8>, String> {
    let mut data = REND_TEMPLATE.to_vec();
    if data.len() < 16 || &data[0..4] != b"REND" {
        return Err("REND template header invalid".into());
    }
    let declared = u32::from_le_bytes([data[8], data[9], data[10], data[11]]) as usize;
    if declared != data.len() {
        return Err("REND template length mismatch".into());
    }
    for &(id, value) in dynamic {
        let mut cursor = 16usize;
        let mut found = false;
        while cursor + 8 <= declared {
            let rid = u16::from_le_bytes([data[cursor], data[cursor + 1]]);
            let rtype = u16::from_le_bytes([data[cursor + 2], data[cursor + 3]]);
            if rid == id {
                let raw: u32 = match rtype {
                    1 => (value as f32).to_bits(),
                    2 => (value.round() as i32) as u32,
                    3 | 4 => value.round().max(0.0) as u32,
                    _ => return Err(format!("REND record 0x{id:04x} bad type {rtype}")),
                };
                data[cursor + 4..cursor + 8].copy_from_slice(&raw.to_le_bytes());
                found = true;
                break;
            }
            cursor += 8;
        }
        if !found {
            return Err(format!("REND template missing record 0x{id:04x}"));
        }
    }
    Ok(data)
}

fn fmt_f64(v: f64) -> String {
    format!("{v:.6}")
}

fn disparity_xmp(
    float_min: f64,
    float_max: f64,
    rend_b64: &str,
    simulated_aperture: f64,
) -> Vec<u8> {
    let intrinsic: String = INTRINSIC
        .iter()
        .map(|v| format!("               <rdf:li>{v}</rdf:li>\n"))
        .collect();
    let inv_distortion: String = INV_LENS_DISTORTION
        .iter()
        .map(|v| format!("               <rdf:li>{v}</rdf:li>\n"))
        .collect();
    let distortion: String = LENS_DISTORTION
        .iter()
        .map(|v| format!("               <rdf:li>{v}</rdf:li>\n"))
        .collect();
    format!(
        r##"<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="XMP Core 6.0.0">
   <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <rdf:Description rdf:about=""
            xmlns:apdi="http://ns.apple.com/pixeldatainfo/1.0/"
            xmlns:depthData="http://ns.apple.com/depthData/1.0/"
            xmlns:depthBlurEffect="http://ns.apple.com/depthBlurEffect/1.0/"
            xmlns:portraitLightingEffect="http://ns.apple.com/portraitLightingEffect/1.0/">
         <apdi:IntMaxValue>255</apdi:IntMaxValue>
         <apdi:StoredFormat>1278226488</apdi:StoredFormat>
         <apdi:NativeFormat>1751411059</apdi:NativeFormat>
         <apdi:IntMinValue>0</apdi:IntMinValue>
         <apdi:FloatMaxValue>{float_max}</apdi:FloatMaxValue>
         <apdi:FloatMinValue>{float_min}</apdi:FloatMinValue>
         <apdi:AuxiliaryImageType>disparity</apdi:AuxiliaryImageType>
         <depthData:IntrinsicMatrixReferenceWidth>{INTRINSIC_REF_W}</depthData:IntrinsicMatrixReferenceWidth>
         <depthData:DepthDataVersion>65541</depthData:DepthDataVersion>
         <depthData:Quality>high</depthData:Quality>
         <depthData:IntrinsicMatrix>
            <rdf:Seq>
{intrinsic}            </rdf:Seq>
         </depthData:IntrinsicMatrix>
         <depthData:IntrinsicMatrixReferenceHeight>{INTRINSIC_REF_H}</depthData:IntrinsicMatrixReferenceHeight>
         <depthData:InverseLensDistortionCoefficients>
            <rdf:Seq>
{inv_distortion}            </rdf:Seq>
         </depthData:InverseLensDistortionCoefficients>
         <depthData:LensDistortionCenterOffsetX>{DISTORTION_CENTER_X:.12}</depthData:LensDistortionCenterOffsetX>
         <depthData:Accuracy>relative</depthData:Accuracy>
         <depthData:PixelSize>{PIXEL_SIZE_MM:.12}</depthData:PixelSize>
         <depthData:Filtered>True</depthData:Filtered>
         <depthData:ExtrinsicMatrix>
            <rdf:Seq>
               <rdf:li>1</rdf:li>
               <rdf:li>0</rdf:li>
               <rdf:li>0</rdf:li>
               <rdf:li>0</rdf:li>
               <rdf:li>1</rdf:li>
               <rdf:li>0</rdf:li>
               <rdf:li>0</rdf:li>
               <rdf:li>0</rdf:li>
               <rdf:li>1</rdf:li>
               <rdf:li>0</rdf:li>
               <rdf:li>0</rdf:li>
               <rdf:li>0</rdf:li>
            </rdf:Seq>
         </depthData:ExtrinsicMatrix>
         <depthData:LensDistortionCenterOffsetY>{DISTORTION_CENTER_Y:.12}</depthData:LensDistortionCenterOffsetY>
         <depthBlurEffect:RenderingParameters>{rend_b64}</depthBlurEffect:RenderingParameters>
         <depthBlurEffect:SimulatedAperture>{simulated_aperture:.6}</depthBlurEffect:SimulatedAperture>
         <portraitLightingEffect:EffectStrength>0.500000</portraitLightingEffect:EffectStrength>
      </rdf:Description>
   </rdf:RDF>
</x:xmpmeta>"##
    )
    .into_bytes()
}

fn portrait_matte_xmp() -> Vec<u8> {
    r##"<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="XMP Core 6.0.0">
   <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <rdf:Description rdf:about=""
            xmlns:apdi="http://ns.apple.com/pixeldatainfo/1.0/"
            xmlns:portraitEffectsMatte="http://ns.apple.com/portraitEffectsMatte/1.0/">
         <apdi:AuxiliaryImageSubType>portraiteffectsmatte</apdi:AuxiliaryImageSubType>
         <apdi:NativeFormat>1278226488</apdi:NativeFormat>
         <apdi:AuxiliaryImageType>depth</apdi:AuxiliaryImageType>
         <apdi:StoredFormat>1278226488</apdi:StoredFormat>
         <portraitEffectsMatte:PortraitEffectsMatteVersion>65537</portraitEffectsMatte:PortraitEffectsMatteVersion>
      </rdf:Description>
   </rdf:RDF>
</x:xmpmeta>"##
        .as_bytes()
        .to_vec()
}

/// Content rectangle in primary pixels. Recognize the observed packed Hasselblad
/// layout explicitly; retain the older aligned symmetric-corner format separately.
fn watermark_content_rect(
    input: &[u8],
    primary_w: u32,
    primary_h: u32,
    source_dims: (u32, u32),
    orientation: u16,
) -> Option<(u32, u32, u32, u32)> {
    let tail = crate::container::extract_tail_entry(input, "watermark.master.params")?;
    let crop = crate::container::extract_tail_entry(input, "crop.region");
    parse_watermark_rect(
        &tail,
        (primary_w, primary_h),
        source_dims,
        orientation,
        crop.as_deref(),
    )
}

/// Content rect of the framed styles `hassel_style_4` and
/// `hassel_style_master_mode_1`, from the block at `len - 56`. The four floats
/// at `+24` are the corners of the picture inside the primary frame (left,
/// top, right, bottom), not an origin and a size: with equal margins
/// `left + right` also equals the frame width, so the two readings cannot be
/// told apart by that sum. Only the two styles with samples are read here;
/// `hassel_style_1` keeps its own checked layout and every other style falls
/// back to the full frame. The checks on the block are in
/// [crate::container::frame_picture_rect_in_params].
/// See docs/formats/oppo-watermark.md §4.3.
fn hassel_end_content_rect(
    tail: &[u8],
    primary_w: u32,
    primary_h: u32,
) -> Option<(u32, u32, u32, u32)> {
    const FRAMED_STYLES: [&[u8]; 2] = [b"hassel_style_4", b"hassel_style_master_mode_1"];
    crate::container::frame_picture_rect_in_params(tail, &FRAMED_STYLES, primary_w, primary_h)
}

fn parse_watermark_rect(
    tail: &[u8],
    primary: (u32, u32),
    source: (u32, u32),
    orientation: u16,
    crop: Option<&[u8]>,
) -> Option<(u32, u32, u32, u32)> {
    let (primary_w, primary_h) = primary;
    // This exact version/style/length was observed in both 192113 and 192141.
    // Its geometry starts at byte 14129 (unaligned); never scan arbitrary bytes.
    if tail.len() % 4 != 0 || tail.get(4..10) == Some(b"hassel") {
        let style_1 = tail.len() == 14185
            && tail.get(..4) == Some(&1f32.to_le_bytes())
            && tail.get(4..19) == Some(b"hassel_style_1\0")
            && tail[19..68].iter().all(|&b| b == 0)
            && tail[14149..14153] == [0xff; 4];
        if !style_1 {
            return hassel_end_content_rect(tail, primary_w, primary_h);
        }
        let integer = |offset| -> Option<u32> {
            let value = pd::read_f32le(tail, offset)?;
            (value.is_finite() && value >= 0.0 && value <= 1_000_000.0 && value.fract() == 0.0)
                .then_some(value as u32)
        };
        let raw = (integer(14177)?, integer(14181)?);
        let (x, y, w, h) = (
            integer(14153)?,
            integer(14157)?,
            integer(14161)?,
            integer(14165)?,
        );
        let oriented = match orientation {
            1 | 3 => source,
            6 | 8 => (source.1, source.0),
            _ => return None,
        };
        let crop = crop?;
        if crop.len() != 20 || pd::read_f32le(crop, 0)? != 1.0
            || pd::read_u32le(crop, 4)? != 0 || pd::read_u32le(crop, 8)? != 0
            || (pd::read_u32le(crop, 12)?, pd::read_u32le(crop, 16)?) != source
            || raw != source || source.0 == 0 || source.1 == 0
            || integer(14129)? != source.0 || integer(14133)? != primary_w
            || integer(14137)? != primary_h
            || integer(14141)? != 0 || integer(14145)? != 0
            || integer(14169)? != 0 || integer(14173)? != 0
            // Only zero-origin packed content is demonstrated by these samples;
            // nonzero origins would require distinguishing sizes from corners.
            || x != 0 || y != 0
            || (w, h) != oriented || w == 0 || h == 0
            || x.checked_add(w)? > primary_w || y.checked_add(h)? > primary_h
        {
            return None;
        }
        return Some((x, y, w, h));
    }
    let n = tail.len() / 4;
    let mut f = vec![0f32; n];
    for (k, chunk) in tail.chunks_exact(4).enumerate() {
        f[k] = f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
    }
    for k in 0..n.saturating_sub(4) {
        let quad = [f[k], f[k + 1], f[k + 2], f[k + 3]];
        if !quad.iter().all(|v| {
            v.is_finite() && v.abs() <= 1_000_000.0 && *v > 1.0 && (v - v.round()).abs() < 0.01
        }) {
            continue;
        }
        let (x, y, w, h) = (
            quad[0].round() as i64,
            quad[1].round() as i64,
            quad[2].round() as i64,
            quad[3].round() as i64,
        );
        if (x + w - primary_w as i64).abs() <= 3
            && (y + h - primary_h as i64).abs() <= 3
            && w > primary_w as i64 / 2
            && h > primary_h as i64 / 2
            && w <= primary_w as i64
            && h <= primary_h as i64
        {
            // corner quad (x0, y0, x1, y1) -> (x0, y0, w, h)
            let (cw, ch) = (w - x, h - y);
            if cw > 0 && ch > 0 {
                return Some((x as u32, y as u32, cw as u32, ch as u32));
            }
        }
    }
    None
}

/// Integer cover crop shared by focus and all auxiliary planes.
fn cover_crop(rw: usize, rh: usize, tw: usize, th: usize) -> (usize, usize, usize, usize) {
    let scale = (tw as f64 / rw as f64).max(th as f64 / rh as f64);
    let sw = ((tw as f64 / scale).round() as usize).clamp(1, rw);
    let sh = ((th as f64 / scale).round() as usize).clamp(1, rh);
    ((rw - sw) / 2, (rh - sh) / 2, sw, sh)
}

struct PortraitPlacement {
    canvas: (usize, usize),
    content: (usize, usize, usize, usize),
    source: (usize, usize),
    crop: (usize, usize, usize, usize),
}

impl PortraitPlacement {
    fn new(frame: (u32, u32), rect: Option<(u32, u32, u32, u32)>, source: (usize, usize)) -> Self {
        let half = |n: u32| ((n as f64 * 0.5).round() as usize).max(64) & !1;
        let canvas = (half(frame.0), half(frame.1));
        let (x, y, w, h) = rect.unwrap_or((0, 0, frame.0, frame.1));
        let scaled = |n: u32, full: u32, target: usize| {
            (n as f64 / full as f64 * target as f64).round() as usize
        };
        let cx = scaled(x, frame.0, canvas.0).min(canvas.0 - 1);
        let cy = scaled(y, frame.1, canvas.1).min(canvas.1 - 1);
        let cw = scaled(w, frame.0, canvas.0).clamp(1, canvas.0 - cx);
        let ch = scaled(h, frame.1, canvas.1).clamp(1, canvas.1 - cy);
        Self {
            canvas,
            content: (cx, cy, cw, ch),
            source,
            crop: cover_crop(source.0, source.1, cw, ch),
        }
    }

    fn focus(&self, normalized: (f64, f64)) -> (f64, f64) {
        let (sx, sy, sw, sh) = self.crop;
        let (cx, cy, cw, ch) = self.content;
        // Inverse crop: divide by the retained fraction, never multiply.
        let x = ((normalized.0 * self.source.0 as f64 - sx as f64) / sw as f64).clamp(0.0, 1.0);
        let y = ((normalized.1 * self.source.1 as f64 - sy as f64) / sh as f64).clamp(0.0, 1.0);
        (
            (cx as f64 + x * cw as f64) / self.canvas.0 as f64,
            (cy as f64 + y * ch as f64) / self.canvas.1 as f64,
        )
    }

    fn place(&self, plane: &[u8], rw: usize, rh: usize) -> (Vec<u8>, u32, u32) {
        let (sx, sy, sw, sh) = self.crop;
        // Mattes are 2x the depth plane: scale the SAME crop rather than rounding
        // a second crop independently and moving subject edges by a pixel.
        let (sx, sy, sw, sh) = (
            sx * rw / self.source.0,
            sy * rh / self.source.1,
            sw * rw / self.source.0,
            sh * rh / self.source.1,
        );
        let mut cropped = vec![0; sw * sh];
        for y in 0..sh {
            cropped[y * sw..(y + 1) * sw]
                .copy_from_slice(&plane[(sy + y) * rw + sx..(sy + y) * rw + sx + sw]);
        }
        let (cx, cy, cw, ch) = self.content;
        let content = resample_plane(&cropped, sw, sh, cw, ch);
        let mut canvas = vec![0; self.canvas.0 * self.canvas.1];
        for y in 0..ch {
            let start = (cy + y) * self.canvas.0 + cx;
            canvas[start..start + cw].copy_from_slice(&content[y * cw..(y + 1) * cw]);
        }
        (canvas, self.canvas.0 as u32, self.canvas.1 as u32)
    }
}

/// Whether the camera saved the picture mirrored relative to its source
/// frame, as it does for a front-camera shot with the mirror setting on.
/// `filter.info` keeps the flag as the integer at byte 12 (`srcMirror`). A
/// file without that entry is read from `front.depth.config`, and a file with
/// neither is taken as not mirrored.
/// See docs/modules/portrait-pipeline.md §3.2.
fn source_is_mirrored(input: &[u8]) -> bool {
    if let Some(info) = crate::container::extract_tail_entry(input, "filter.info") {
        return pd::read_u32le(&info, 12) == Some(1);
    }
    crate::container::extract_tail_entry(input, "front.depth.config")
        .and_then(|config| front_config_mirror(&config))
        .unwrap_or(false)
}

/// `mirrorEnable` of `front.depth.config`. The entry ends with `mirrorEnable`,
/// `cameraRoll` and, from version 1.1, the f-number, so the field is found
/// from the end. `None` when the two integers are not a flag and a rotation.
pub(crate) fn front_config_mirror(config: &[u8]) -> Option<bool> {
    let version = pd::read_f32le(config, 0)?;
    let end = if version >= 1.1 {
        config.len().checked_sub(4)?
    } else {
        config.len()
    };
    // The fixed fields before the two integers take 276 bytes.
    let at = end.checked_sub(8).filter(|at| *at >= 276)?;
    let mirror = pd::read_u32le(config, at)?;
    let roll = pd::read_u32le(config, at + 4)?;
    (mirror <= 1 && matches!(roll, 0 | 90 | 180 | 270)).then_some(mirror == 1)
}

/// Source-frame plane as it sits in the saved picture: rotated upright, then
/// flipped left to right when the picture was saved mirrored.
fn orient_plane(
    plane: &[u8],
    w: usize,
    h: usize,
    turns: u8,
    mirrored: bool,
) -> (Vec<u8>, usize, usize) {
    let (mut oriented, ow, oh) = rotate_plane(plane, w, h, turns);
    if mirrored {
        for row in oriented.chunks_exact_mut(ow.max(1)) {
            row.reverse();
        }
    }
    (oriented, ow, oh)
}

/// The focus point through the same rotation and flip as [orient_plane].
fn orient_focus(focus: (f64, f64), turns: u8, mirrored: bool) -> (f64, f64) {
    let (x, y) = rotate_focus(focus, turns);
    if mirrored {
        (1.0 - x, y)
    } else {
        (x, y)
    }
}

fn rotate_focus((x, y): (f64, f64), turns: u8) -> (f64, f64) {
    match turns {
        1 => (1.0 - y, x),
        2 => (1.0 - x, 1.0 - y),
        3 => (y, 1.0 - x),
        _ => (x, y),
    }
}

fn rotate_plane(plane: &[u8], w: usize, h: usize, turns: u8) -> (Vec<u8>, usize, usize) {
    match turns {
        1 => rotate_cw90(plane, w, h),
        2 => (rotate_180(plane, w, h), w, h),
        3 => {
            let (r, rw, rh) = rotate_cw90(plane, w, h);
            (rotate_180(&r, rw, rh), rw, rh)
        }
        _ => (plane.to_vec(), w, h),
    }
}

/// Bilinear-resample a gray plane to arbitrary target dims.
fn resample_plane(plane: &[u8], w: usize, h: usize, tw: usize, th: usize) -> Vec<u8> {
    if w == tw && h == th {
        return plane.to_vec();
    }
    let mut out = vec![0u8; tw * th];
    for y in 0..th {
        let sy = (y as f64 + 0.5) * h as f64 / th as f64 - 0.5;
        let sy = sy.clamp(0.0, (h - 1) as f64);
        let y0 = sy.floor() as usize;
        let y1 = (y0 + 1).min(h - 1);
        let fy = sy - y0 as f64;
        for x in 0..tw {
            let sx = (x as f64 + 0.5) * w as f64 / tw as f64 - 0.5;
            let sx = sx.clamp(0.0, (w - 1) as f64);
            let x0 = sx.floor() as usize;
            let x1 = (x0 + 1).min(w - 1);
            let fx = sx - x0 as f64;
            let p00 = plane[y0 * w + x0] as f64;
            let p01 = plane[y0 * w + x1] as f64;
            let p10 = plane[y1 * w + x0] as f64;
            let p11 = plane[y1 * w + x1] as f64;
            let v = p00 * (1.0 - fx) * (1.0 - fy)
                + p01 * fx * (1.0 - fy)
                + p10 * (1.0 - fx) * fy
                + p11 * fx * fy;
            out[y * tw + x] = v.round().clamp(0.0, 255.0) as u8;
        }
    }
    out
}

/// Read the EXIF orientation from the embedded `src.image` JPEG.
fn jpeg_orientation(data: &[u8]) -> u16 {
    if !data.starts_with(&[0xff, 0xd8]) {
        return 1;
    }
    let mut pos = 2usize;
    while pos + 4 <= data.len() {
        if data[pos] != 0xff {
            pos += 1;
            continue;
        }
        let marker = data[pos + 1];
        if marker == 0xda || marker == 0xd9 {
            break;
        }
        let len = u16::from_be_bytes([data[pos + 2], data[pos + 3]]) as usize;
        if len < 2 || pos + 2 + len > data.len() {
            break;
        }
        if marker == 0xe1 && len >= 8 && &data[pos + 4..pos + 10] == b"Exif\0\0" {
            let tiff = pos + 10;
            let little = data.get(tiff..tiff + 2) == Some(b"II");
            let read_u16 = |at: usize| -> Option<u16> {
                let b = data.get(at..at + 2)?;
                Some(if little {
                    u16::from_le_bytes([b[0], b[1]])
                } else {
                    u16::from_be_bytes([b[0], b[1]])
                })
            };
            let read_u32 = |at: usize| -> Option<u32> {
                let b = data.get(at..at + 4)?;
                Some(if little {
                    u32::from_le_bytes([b[0], b[1], b[2], b[3]])
                } else {
                    u32::from_be_bytes([b[0], b[1], b[2], b[3]])
                })
            };
            let Some(ifd_offset) = read_u32(tiff + 4) else {
                continue;
            };
            let Some(ifd) = tiff.checked_add(ifd_offset as usize) else {
                continue;
            };
            let Some(count) = read_u16(ifd).map(|value| value as usize) else {
                continue;
            };
            for i in 0..count {
                let entry = ifd + 2 + i * 12;
                if read_u16(entry) == Some(0x0112) {
                    return read_u16(entry + 8).unwrap_or(1);
                }
            }
        }
        pos += 2 + len;
    }
    1
}

/// Rotate a WxH plane 180 degrees (EXIF orientation-3 mapping).
fn rotate_180(plane: &[u8], w: usize, h: usize) -> Vec<u8> {
    let mut out = vec![0u8; w * h];
    for y in 0..h {
        for x in 0..w {
            out[y * w + x] = plane[(h - 1 - y) * w + (w - 1 - x)];
        }
    }
    out
}

/// Rotate a WxH plane 90 degrees clockwise (orientation-6 display mapping).
fn rotate_cw90(plane: &[u8], w: usize, h: usize) -> (Vec<u8>, usize, usize) {
    let (nw, nh) = (h, w);
    let mut out = vec![0u8; nw * nh];
    for y in 0..nh {
        for x in 0..nw {
            // CW: new(x, y) = old(y, h - 1 - x)
            out[y * nw + x] = plane[(h - 1 - x) * w + y];
        }
    }
    (out, nw, nh)
}

/// The base primary's ispe dims (frame the aux maps must align with).
pub(crate) fn base_primary_dims(meta: &ParsedMeta) -> Result<(u32, u32), String> {
    let entry = meta
        .ipma_entries
        .iter()
        .find(|e| e.item_id == meta.primary_id)
        .ok_or("primary has no ipma entry")?;
    for (idx, _) in &entry.associations {
        if let Some(p) = meta.props.iter().find(|p| p.index == *idx) {
            if p.ptype == "ispe" && p.raw.len() >= 20 {
                let w = u32::from_be_bytes([p.raw[12], p.raw[13], p.raw[14], p.raw[15]]);
                let h = u32::from_be_bytes([p.raw[16], p.raw[17], p.raw[18], p.raw[19]]);
                if w > 512 && h > 512 {
                    return Ok((w, h));
                }
            }
        }
    }
    Err("primary ispe not found".into())
}

/// Encode a mono plane as an in-container HEVC item payload + hvcC.
fn encode_mono(
    pixels: &[u8],
    w: u32,
    h: u32,
    content: crate::hevc::HevcContent,
) -> Result<(Vec<u8>, Vec<u8>), String> {
    let refs: Vec<&[u8]> = vec![pixels];
    let (stream, chroma) = crate::hevc::encode_tiles(&refs, w, h, 1, false, content)
        .map_err(|e| format!("mono encode: {e}"))?
        .into_single()
        .ok_or("mono encode produced no stream")?;
    let hvcc = crate::hevc::extract_hvcc_config_with_chroma(&stream, chroma)
        .ok_or("mono hvcC extraction failed")?;
    let idr = crate::hevc::drop_parameter_nals(&stream);
    Ok((crate::hevc::hevc_byte_stream_to_length_prefixed(&idr), hvcc))
}

/// Upscale a gray plane 2x with bilinear interpolation.
fn upscale2x(plane: &[u8], w: usize, h: usize) -> (Vec<u8>, u32, u32) {
    let (dw, dh) = (w * 2, h * 2);
    let mut out = vec![0u8; dw * dh];
    for y in 0..dh {
        let sy = (y as f64 / 2.0).min((h - 1) as f64);
        let y0 = sy.floor() as usize;
        let y1 = (y0 + 1).min(h - 1);
        let fy = sy - y0 as f64;
        for x in 0..dw {
            let sx = (x as f64 / 2.0).min((w - 1) as f64);
            let x0 = sx.floor() as usize;
            let x1 = (x0 + 1).min(w - 1);
            let fx = sx - x0 as f64;
            let p00 = plane[y0 * w + x0] as f64;
            let p01 = plane[y0 * w + x1] as f64;
            let p10 = plane[y1 * w + x0] as f64;
            let p11 = plane[y1 * w + x1] as f64;
            let v = p00 * (1.0 - fx) * (1.0 - fy)
                + p01 * fx * (1.0 - fy)
                + p10 * (1.0 - fx) * fy
                + p11 * fx * fy;
            out[y * dw + x] = v.round().clamp(0.0, 255.0) as u8;
        }
    }
    (out, dw as u32, dh as u32)
}

/// Which rendition the conversion base primary was built from.
///
/// The OPPO primary is crop/framed by the Hasselblad watermark, so the depth
/// and matte planes have to be mapped through the watermark content rectangle.
/// The `src.image` base (`lib::portrait_src_image_base`) is the clean,
/// un-cropped camera frame, so its aux planes map by plain proportional
/// scaling of the src.image geometry and no content rectangle is consulted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BaseOrigin {
    OppoPrimary,
    SrcImage,
}

pub fn run_portrait(input: &[u8], base: &[u8], origin: BaseOrigin) -> Result<Vec<u8>, String> {
    let depth = parse_depth(input)?;
    // Base conversion has already consumed src.image orientation for both
    // primary and gain map. Restore capture EXIF now, before portrait/Styles
    // write their Apple-specific fields and timestamp-dependent XMP.
    let restored_base = if origin == BaseOrigin::SrcImage {
        let original = if input.starts_with(&[0xff, 0xd8]) {
            crate::uhdr_jpeg::read_exif_payload(input)?
        } else {
            crate::isobmff_write::read_exif_payload(input)?
        };
        if let Some(original) = original {
            let rendered = crate::isobmff_write::read_exif_payload(base)?.unwrap_or_default();
            let meta = isobmff::parse_source_meta(base)?;
            let (width, height) = base_primary_dims(&meta)?;
            let restored =
                crate::styles_scaffold::restore_capture_exif(&original, &rendered, width, height)?;
            let mut output = base.to_vec();
            crate::isobmff_write::install_exif_payload(&mut output, &restored)?;
            Some(output)
        } else {
            None
        }
    } else {
        None
    };
    let base = restored_base.as_deref().unwrap_or(base);
    // Disparity scale selection.
    //
    // `Passthrough` uses the producer's own rank->disparity scale from the
    // rear.depth header (offset 0x18), which is already in the absolute range
    // Photos expects; upstream XDRemux 1.4 relies on exactly this value and
    // explicitly warns not to multiply the focal length into the range a
    // second time.
    //
    // `CalibratedP50` covers OPPO's zero-quantization depth variant, which
    // carries no usable producer scale (header 0x18 is not a positive float)
    // and which upstream 1.4 refuses outright. Our physical reconstruction
    // (focal*baseline/(disparity*distance)) systematically undershoots the
    // absolute disparity range Photos needs: on the reference samples it
    // produced 0.04..0.47 where an Apple portrait reference (IMG_3953)
    // carries 0.49..2.62. At the raw value Photos reads the whole scene as
    // far away and applies no depth blur, so the aperture slider has no
    // visible effect. Empirically calibrated on OPPO Find X8 Ultra samples;
    // a different device needs its own calibration.
    const ZERO_QUANTIZATION_CALIBRATION: f64 = 5.6;
    let mut scale = match &depth.decision {
        // Producer-supplied and producer-curve values are already in the
        // absolute range; only the physical reconstruction is rescaled.
        pd::ScaleDecision::Passthrough(value)
        | pd::ScaleDecision::CurveDerived(value)
        | pd::ScaleDecision::FrontStretch(value) => *value,
        pd::ScaleDecision::CalibratedP50(value) => *value * ZERO_QUANTIZATION_CALIBRATION,
        pd::ScaleDecision::Unavailable(reason) => {
            return Err(format!("no usable disparity scale: {reason}"));
        }
    };
    // Debug escape hatch: keep the raw recovered scale.
    if std::env::var("XDREMUX_PORTRAIT_SCALE_UNCALIBRATED")
        .map(|v| v == "1")
        .unwrap_or(false)
    {
        scale = depth.decision.scale().unwrap_or(scale);
    }
    eprintln!(
        "portrait: depth {}x{}, scale={:.7} ({:?})",
        depth.width, depth.height, scale, depth.decision
    );

    // ---- disparity pixels + apdi range ------------------------------------
    let stretch_to_span = matches!(
        depth.decision,
        pd::ScaleDecision::CurveDerived(_) | pd::ScaleDecision::FrontStretch(_)
    );
    let (disparity_u8, float_min, float_max, norm_range) =
        build_disparity(&depth.ranks, depth.exponentiation, scale, stretch_to_span);

    // ---- REND dynamic records ---------------------------------------------
    // Focus: median rank of the config focus window (matches the p50
    // calibration choice).
    let span = 255.0 * scale;
    let focus_rank = depth
        .config
        .as_ref()
        .and_then(|cfg| {
            let mut plane = vec![0u8; pd::HEADER_SIZE];
            plane.extend_from_slice(&depth.ranks);
            pd::focus_window_ranks(&plane, depth.width, depth.height, cfg, depth.src_dims)
        })
        .map(|sorted| pd::percentile(&sorted, 0.50))
        .unwrap_or(128.0);
    let exp = depth.exponentiation.max(1) as f64;
    // Map the focus rank through the same normalization window build_disparity
    // used, so the REND activation agrees with the plane it was derived from
    // (a curve-derived plane stretches the scene's own rank range across the
    // span, so the unstretched `rank/255` form would disagree).
    let (norm_lo, norm_hi) = norm_range;
    let focus_norm = (focus_rank / 255.0).clamp(0.0, 1.0).powf(exp);
    let normalized_focus = ((focus_norm - norm_lo) / norm_hi).clamp(0.0, 1.0);
    let focus_disparity = span * (1.0 - normalized_focus);
    let focus_normalized = if span > 0.0 {
        (focus_disparity / span).clamp(0.0, 1.0)
    } else {
        0.0
    };
    // Gain-map headroom from the LHDR/UHDR metadata floats (index 17 holds
    // the alternate headroom as a linear ratio; REND wants stops).
    let headroom = crate::extract_lhdr_or_uhdr_from_bytes(input)
        .ok()
        .and_then(|l| l.meta_floats.get(17).copied())
        .map(|v| (v.max(1.0) as f64).log2().max(0.0))
        .unwrap_or(0.0);
    let headroom_normalized = (headroom / 4.0).min(1.0);
    let lux_normalized = 0.5; // Swift default when aecLuxIndex is absent
    let near_boost = if depth.near_object_detected {
        1.15
    } else {
        1.0
    };
    // Temporary experimental knob for REND strength. Default = 1.0.
    let rend_boost: f64 = std::env::var("XDREMUX_PORTRAIT_REND_BOOST")
        .ok()
        .and_then(|s| s.parse::<f64>().ok())
        .unwrap_or(1.0)
        .max(0.0);
    let fitted_primary_gain =
        ((0.02 + 0.17 * focus_normalized + 0.04 * headroom_normalized + 0.02 * lux_normalized)
            * near_boost
            * rend_boost)
            .clamp(0.005, 0.25);
    let activation = fitted_primary_gain / 0.25;
    let dynamic = xhlrb_dynamic_values(activation, headroom, true);
    let rend = patch_rend(&dynamic)?;
    let rend_b64 = base64_encode(&rend);

    let aperture = depth
        .config
        .as_ref()
        .and_then(|c| c.current_f_number)
        .unwrap_or(9.0) as f64;
    let disparity_xmp = disparity_xmp(f64::from(float_min).into(), float_max, &rend_b64, aperture);

    // ---- mattes -------------------------------------------------------------
    let person_plane = depth
        .portrait
        .as_ref()
        .ok_or("rear.depth has no portrait (person) plane")?;
    let (person_up, mu_w, mu_h) = upscale2x(person_plane, depth.width, depth.height);
    let hair_up = depth
        .hair
        .as_ref()
        .map(|h| upscale2x(h, depth.width, depth.height).0);

    // Keep the OPPO primary pixels when that is the base. Rotate
    // source-coordinate auxiliaries to the actual content frame, then share
    // one cover-crop/padding map with focus.
    let m0 = isobmff::parse_source_meta(base).map_err(|e| format!("meta parse: {e}"))?;
    let (pw_frame, ph_frame) = base_primary_dims(&m0)?;
    let source_orientation = crate::container::extract_tail_entry(input, "src.image")
        .as_deref()
        .map(jpeg_orientation)
        .unwrap_or(1);
    let content_rect = match origin {
        BaseOrigin::OppoPrimary => watermark_content_rect(
            input,
            pw_frame,
            ph_frame,
            depth.src_dims,
            source_orientation,
        ),
        // The src.image base has no watermark frame: the primary storage frame
        // is the whole clean frame, so the aux planes cover it proportionally.
        BaseOrigin::SrcImage => None,
    };
    let (_, _, content_w, content_h) = content_rect.unwrap_or((0, 0, pw_frame, ph_frame));
    let rotate = content_h > content_w && depth.width > depth.height;
    let turns = if rotate {
        if source_orientation == 8 {
            3
        } else {
            1
        }
    } else if source_orientation == 3 {
        2
    } else {
        0
    };
    let source = if turns % 2 == 1 {
        (depth.height, depth.width)
    } else {
        (depth.width, depth.height)
    };
    let placement = PortraitPlacement::new((pw_frame, ph_frame), content_rect, source);
    // A mirrored selfie is saved flipped left to right, while the tail planes
    // keep the source frame. src.image is that source frame, so only the OPPO
    // primary base needs the flip.
    let mirrored = origin == BaseOrigin::OppoPrimary && source_is_mirrored(input);
    eprintln!("portrait: primary frame {pw_frame}x{ph_frame}, quarter-turns={turns}, mirrored={mirrored}, watermark content rect: {content_rect:?}");
    let cfg = depth.config.as_ref();
    let source_focus = (
        cfg.map(|c| c.focus_x as f64 / depth.src_dims.0.max(1) as f64)
            .unwrap_or(0.5),
        cfg.map(|c| c.focus_y as f64 / depth.src_dims.1.max(1) as f64)
            .unwrap_or(0.5),
    );
    let focus = placement.focus(orient_focus(source_focus, turns, mirrored));
    let place = |plane: &[u8], w: usize, h: usize| {
        let (oriented, ow, oh) = orient_plane(plane, w, h, turns, mirrored);
        placement.place(&oriented, ow, oh)
    };
    let (disp_final, disp_fw, disp_fh) = place(&disparity_u8, depth.width, depth.height);
    let (matte_final, matte_fw, matte_fh) = place(&person_up, mu_w as usize, mu_h as usize);
    let hair_final = hair_up
        .as_ref()
        .map(|h| place(h, mu_w as usize, mu_h as usize).0);
    let (disparity_stream, disparity_hvcc) = encode_mono(
        &disp_final,
        disp_fw,
        disp_fh,
        crate::hevc::HevcContent::Disparity,
    )?;
    let (person_stream, person_hvcc) = encode_mono(
        &matte_final,
        matte_fw,
        matte_fh,
        crate::hevc::HevcContent::Matte,
    )?;
    let (hair_stream, hair_hvcc) = match &hair_final {
        Some(h) => encode_mono(h, matte_fw, matte_fh, crate::hevc::HevcContent::Matte)?,
        None => (person_stream.clone(), person_hvcc.clone()),
    };

    // ---- graph assembly -----------------------------------------------------
    attach_portrait_graph(
        base,
        origin,
        disparity_stream,
        disparity_hvcc,
        disparity_xmp,
        disp_fw,
        disp_fh,
        person_stream,
        person_hvcc,
        hair_stream,
        hair_hvcc,
        matte_fw,
        matte_fh,
        focus,
        (pw_frame, ph_frame),
    )
}

fn base64_encode(data: &[u8]) -> String {
    const TABLE: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(data.len().div_ceil(3) * 4);
    for chunk in data.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = *chunk.get(1).unwrap_or(&0) as u32;
        let b2 = *chunk.get(2).unwrap_or(&0) as u32;
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[(n >> 18) as usize & 63] as char);
        out.push(TABLE[(n >> 12) as usize & 63] as char);
        out.push(if chunk.len() > 1 {
            TABLE[(n >> 6) as usize & 63] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[n as usize & 63] as char
        } else {
            '='
        });
    }
    out
}

#[allow(clippy::too_many_arguments)]
fn attach_portrait_graph(
    base: &[u8],
    origin: BaseOrigin,
    disparity_stream: Vec<u8>,
    disparity_hvcc: Vec<u8>,
    disparity_xmp: Vec<u8>,
    disp_w: u32,
    disp_h: u32,
    person_stream: Vec<u8>,
    person_hvcc: Vec<u8>,
    hair_stream: Vec<u8>,
    hair_hvcc: Vec<u8>,
    matte_w: u32,
    matte_h: u32,
    focus_normalized: (f64, f64),
    primary_frame: (u32, u32),
) -> Result<Vec<u8>, String> {
    let top = top_level_boxes(base)?;
    let meta_hdr = find_top(&top, b"meta").ok_or("no meta box")?;
    let mdat_hdr = find_top(&top, b"mdat").ok_or("no mdat box")?;
    let meta = isobmff::parse_source_meta(base).map_err(|e| format!("meta parse: {e}"))?;

    let primary = meta.primary_id;
    // The gain-map grid is the second input of the tone map (tmap → dimg
    // [primary, gain]), not merely the first non-primary grid: an auxiliary
    // grid listed ahead of it must not take the auxiliaries' place.
    let gain_grid = isobmff::primary_tone_map(&meta)
        .filter(|(tmap, gain)| *tmap != primary && *gain != primary)
        .map(|(_, gain)| gain)
        .ok_or("no gain-map grid item")?;

    let mut next_id = meta
        .items
        .iter()
        .map(|i| i.item_id)
        .max()
        .unwrap_or(0)
        .max(crate::portrait_scaffold::max_group_id_pub(base, &meta_hdr).unwrap_or(0))
        + 1;
    let mut alloc = move || {
        let id = next_id;
        next_id += 1;
        id
    };
    let disparity_id = alloc();
    let disparity_xmp_id = alloc();
    let portrait_matte_id = alloc();
    let portrait_matte_xmp_id = alloc();
    let skin_id = alloc();
    let skin_xmp_id = alloc();
    let hair_id = alloc();
    let hair_xmp_id = alloc();
    let teeth_id = alloc();
    let teeth_xmp_id = alloc();
    let glasses_id = alloc();
    let glasses_xmp_id = alloc();

    // ---- properties ---------------------------------------------------------
    let mut new_props: Vec<Vec<u8>> = Vec::new();
    let mut add_prop = |raw: Vec<u8>| -> u32 {
        new_props.push(raw);
        (meta.props.len() + new_props.len()) as u32
    };
    let pixi_mono_idx = meta
        .props
        .iter()
        .find(|p| p.raw == isobmff::PIXI_MONO8_BOX)
        .map(|p| p.index)
        .unwrap_or_else(|| add_prop(isobmff::PIXI_MONO8_BOX.to_vec()));
    let irot_idx = meta
        .ipma_entries
        .iter()
        .find(|e| e.item_id == primary)
        .and_then(|e| {
            e.associations.iter().find(|(idx, _)| {
                meta.props
                    .iter()
                    .find(|p| p.index == *idx)
                    .map(|p| p.ptype == "irot")
                    .unwrap_or(false)
            })
        })
        .map(|(idx, _)| *idx);
    let ispe_disp_idx = add_prop(isobmff::make_ispe_box(disp_w, disp_h));
    let ispe_matte_idx = add_prop(isobmff::make_ispe_box(matte_w, matte_h));
    let auxc_disp_idx = add_prop(make_auxc(AUXC_DISPARITY));
    let auxc_portrait_idx = add_prop(make_auxc(AUXC_PORTRAIT_MATTE));
    let auxc_skin_idx = add_prop(make_auxc(AUXC_SKIN));
    let auxc_hair_idx = add_prop(make_auxc(AUXC_HAIR));
    let auxc_teeth_idx = add_prop(make_auxc(AUXC_TEETH));
    let auxc_glasses_idx = add_prop(make_auxc(AUXC_GLASSES));
    let hvcc_disp_idx = add_prop(isobmff::make_box(b"hvcC", &disparity_hvcc));
    let hvcc_person_idx = add_prop(isobmff::make_box(b"hvcC", &person_hvcc));
    let hvcc_hair_idx = add_prop(isobmff::make_box(b"hvcC", &hair_hvcc));

    // ---- infes ---------------------------------------------------------------
    // iinf must carry ALL entries. Order matters to ImageIO's XMP merge:
    // the golden (ImageIO-written) places the main XMP mime item immediately
    // after the Exif item, so insert ours there instead of appending at the
    // end.
    // iinf carries ALL entries (originals first, then the new ones). The
    // Focus XMP is NOT a separate mime item: the base converter already
    // emits an hdrgm-xmp mime item with cdsc->primary, and ImageIO merges
    // only that one as the primary XMP. We rewrite its payload in place.
    let mut new_infes: Vec<Vec<u8>> = meta.items.iter().map(|i| i.raw_infe.clone()).collect();
    for id in [
        disparity_id,
        portrait_matte_id,
        skin_id,
        hair_id,
        teeth_id,
        glasses_id,
    ] {
        new_infes.push(isobmff::make_infe_box(id, "hvc1", 1)); // hidden
    }
    for id in [
        disparity_xmp_id,
        portrait_matte_xmp_id,
        skin_xmp_id,
        hair_xmp_id,
        teeth_xmp_id,
        glasses_xmp_id,
    ] {
        new_infes.push(make_xmp_infe(id));
    }

    // ---- ipma (new entries only; build_output chains them onto the source) ---
    let mut extra_ipma: Vec<IpmaEntry> = Vec::new();
    let image_assocs = |ispe_idx: u32, auxc_idx: u32, hvcc_idx: u32| {
        let mut a = vec![
            (ispe_idx, false),
            (pixi_mono_idx, false),
            (auxc_idx, true),
            (hvcc_idx, true),
        ];
        if let Some(ir) = irot_idx {
            a.push((ir, true));
        }
        a
    };
    extra_ipma.push(IpmaEntry {
        item_id: disparity_id,
        associations: image_assocs(ispe_disp_idx, auxc_disp_idx, hvcc_disp_idx),
    });
    extra_ipma.push(IpmaEntry {
        item_id: portrait_matte_id,
        associations: image_assocs(ispe_matte_idx, auxc_portrait_idx, hvcc_person_idx),
    });
    extra_ipma.push(IpmaEntry {
        item_id: skin_id,
        associations: image_assocs(ispe_matte_idx, auxc_skin_idx, hvcc_person_idx),
    });
    extra_ipma.push(IpmaEntry {
        item_id: hair_id,
        associations: image_assocs(ispe_matte_idx, auxc_hair_idx, hvcc_hair_idx),
    });
    extra_ipma.push(IpmaEntry {
        item_id: teeth_id,
        associations: image_assocs(ispe_matte_idx, auxc_teeth_idx, hvcc_person_idx),
    });
    extra_ipma.push(IpmaEntry {
        item_id: glasses_id,
        associations: image_assocs(ispe_matte_idx, auxc_glasses_idx, hvcc_person_idx),
    });

    // ---- refs ------------------------------------------------------------------
    let mut new_refs: Vec<IrefEntry> = meta.refs.clone();
    for image_id in [
        disparity_id,
        portrait_matte_id,
        skin_id,
        hair_id,
        teeth_id,
        glasses_id,
    ] {
        new_refs.push(IrefEntry {
            rtype: "auxl".into(),
            from: image_id,
            to: vec![primary, gain_grid],
        });
    }
    new_refs.push(IrefEntry {
        rtype: "cdsc".into(),
        from: disparity_xmp_id,
        to: vec![disparity_id],
    });
    for (xmp_id, image_id) in [
        (portrait_matte_xmp_id, portrait_matte_id),
        (skin_xmp_id, skin_id),
        (hair_xmp_id, hair_id),
        (teeth_xmp_id, teeth_id),
        (glasses_xmp_id, glasses_id),
    ] {
        new_refs.push(IrefEntry {
            rtype: "cdsc".into(),
            from: xmp_id,
            to: vec![image_id],
        });
    }

    // ---- payloads ----------------------------------------------------------------
    let std_idat = idat_payload(base, &meta_hdr).unwrap_or_default();
    let new_idat = std_idat; // XMP payloads go to mdat (golden layout), idat stays untouched
    let semantic_xmp = crate::portrait_scaffold::matte_xmp_pub();
    let datetime =
        extract_exif_datetime(base, &meta).unwrap_or_else(|| "1970:01:01 00:00:00".into());
    // Merge the Focus region into the base converter's hdrgm-xmp mime item
    // (the only mime XMP ImageIO merges for the primary).
    let hdrgm_item = find_primary_xmp_item(&meta, primary)?;
    let hdrgm_payload =
        read_item_payload(base, &meta, hdrgm_item).ok_or("hdrgm-xmp item payload unreadable")?;

    // Swift-reference marker metadata: CustomRendered = 9 + the Apple portrait
    // MakerNote. These repairs do not by themselves prove Photos capability gating.
    // A base without an Exif item (some JPEG exports synthesize one only when the
    // JPEG carries APP1 Exif) still gets the complete depth graph; only the marker
    // repair is skipped.
    let exif_item = meta
        .items
        .iter()
        .find(|i| i.itype == "Exif")
        .map(|i| i.item_id);
    let patched_exif = match exif_item {
        Some(id) => {
            let exif_payload =
                read_item_payload(base, &meta, id).ok_or("Exif payload unreadable")?;
            let marked = patch_exif_portrait_markers(&exif_payload, PORTRAIT_MAKER_NOTE)?;
            // The src.image primary and gain map have already been rotated by
            // the base writer. Keep source orientation until that stage, then
            // normalize the final EXIF to agree with upright pixels / irot=0.
            // Passthrough OPPO primaries retain their original transform.
            Some(match origin {
                BaseOrigin::SrcImage => {
                    crate::styles_scaffold::normalize_primary_orientation(&marked)?
                }
                BaseOrigin::OppoPrimary => marked,
            })
        }
        None => None,
    };
    let merged_main_xmp = merge_focus_into_xmp(
        &hdrgm_payload,
        focus_normalized.0,
        focus_normalized.1,
        primary_frame.0,
        primary_frame.1,
        &datetime,
    )?;

    let std_mdat_payload = base[mdat_hdr.data_start..mdat_hdr.data_end].to_vec();
    let mut appended_mdat = Vec::new();
    let mut mdat_items: Vec<(u32, u64, u64)> = Vec::new();
    let mut push_mdat = |id: u32, payload: &[u8], buf: &mut Vec<u8>| {
        let off = buf.len() as u64;
        buf.extend_from_slice(payload);
        mdat_items.push((id, off, payload.len() as u64));
    };
    // Golden-exact: XMP mime payloads live in MDAT referenced cm=0 absolute.
    // (ImageIO's reader merges mime XMP only in this layout: idat-relative
    // cm=1 is ignored, and cm=0 pointing back into meta is ignored too.)
    push_mdat(disparity_xmp_id, &disparity_xmp, &mut appended_mdat);
    // The rewritten hdrgm-xmp payload goes to mdat too; its iloc extent is
    // repointed below (cm=0 absolute, like the golden layout).
    let hdrgm_rel = appended_mdat.len() as u64;
    appended_mdat.extend_from_slice(&merged_main_xmp);
    let hdrgm_len = merged_main_xmp.len() as u64;
    let exif_rewrite: Option<(u64, u64)> = patched_exif.as_ref().map(|patched| {
        let rel = appended_mdat.len() as u64;
        appended_mdat.extend_from_slice(patched);
        (rel, patched.len() as u64)
    });
    push_mdat(
        portrait_matte_xmp_id,
        &portrait_matte_xmp(),
        &mut appended_mdat,
    );
    for xmp_id in [skin_xmp_id, hair_xmp_id, teeth_xmp_id, glasses_xmp_id] {
        push_mdat(xmp_id, &semantic_xmp, &mut appended_mdat);
    }
    push_mdat(disparity_id, &disparity_stream, &mut appended_mdat);
    push_mdat(portrait_matte_id, &person_stream, &mut appended_mdat);
    push_mdat(skin_id, &person_stream, &mut appended_mdat);
    push_mdat(hair_id, &hair_stream, &mut appended_mdat);
    push_mdat(teeth_id, &person_stream, &mut appended_mdat);
    push_mdat(glasses_id, &person_stream, &mut appended_mdat);

    // ---- two-pass assembly (same pattern as scaffold) -----------------------
    let new_ipco: Vec<u8> = meta
        .props
        .iter()
        .flat_map(|p| p.raw.clone())
        .chain(new_props.iter().flatten().copied())
        .collect();

    let build = |iloc_entries: &[IlocEntry]| -> Vec<u8> {
        portrait_graft::build_output_pub(
            None,
            None,
            None,
            base,
            &top,
            &meta_hdr,
            &mdat_hdr,
            &meta,
            &new_infes,
            iloc_entries,
            &new_ipco,
            &extra_ipma,
            &new_refs,
            &new_idat,
            &std_mdat_payload,
            &appended_mdat,
        )
    };

    let mut placeholder_iloc = meta.iloc_entries.clone();
    for (id, _, _) in mdat_items.iter() {
        placeholder_iloc.push(IlocEntry {
            item_id: *id,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(0, 0)],
        });
    }
    let preliminary = build(&placeholder_iloc);
    let prelim_top = top_level_boxes(&preliminary)?;
    let prelim_meta_hdr = find_top(&prelim_top, b"meta").ok_or("prelim: no meta")?;
    let prelim_meta_size = prelim_meta_hdr.size;
    let mut prefix = 0usize;
    for hdr in &top {
        if hdr.box_start == mdat_hdr.box_start {
            break;
        }
        prefix += if hdr.box_start == meta_hdr.box_start {
            prelim_meta_size
        } else {
            hdr.size
        };
    }
    let new_mdat_data_start = prefix + 8;
    let file_delta = new_mdat_data_start as i64 - mdat_hdr.data_start as i64;

    let mut final_iloc: Vec<IlocEntry> = meta
        .iloc_entries
        .iter()
        .map(|entry| {
            if Some(entry.item_id) == exif_item {
                // Repoint Exif to the portrait-marked rewrite (mdat-appended).
                if let Some((exif_rel, exif_len)) = exif_rewrite {
                    return IlocEntry {
                        item_id: entry.item_id,
                        construction_method: 0,
                        data_reference_index: 0,
                        extents: vec![(
                            (new_mdat_data_start + std_mdat_payload.len()) as u64 + exif_rel,
                            exif_len,
                        )],
                    };
                }
            }
            if entry.item_id == hdrgm_item {
                // Repoint to the merged payload appended to mdat.
                return IlocEntry {
                    item_id: entry.item_id,
                    construction_method: 0,
                    data_reference_index: 0,
                    extents: vec![(
                        (new_mdat_data_start + std_mdat_payload.len()) as u64 + hdrgm_rel,
                        hdrgm_len,
                    )],
                };
            }
            let extents = entry
                .extents
                .iter()
                .map(|&(offset, length)| {
                    let off = offset as i64;
                    let shift = entry.construction_method == 0
                        && off >= mdat_hdr.data_start as i64
                        && off < mdat_hdr.data_end as i64;
                    let new_off = if shift { off + file_delta } else { off };
                    (new_off as u64, length)
                })
                .collect();
            IlocEntry {
                extents,
                ..entry.clone()
            }
        })
        .collect();
    // New mdat items: absolute file offsets after the original mdat payload.
    for (id, rel, len) in &mdat_items {
        final_iloc.push(IlocEntry {
            item_id: *id,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(
                (new_mdat_data_start + std_mdat_payload.len()) as u64 + rel,
                *len,
            )],
        });
    }
    Ok(build(&final_iloc))
}

/// Find the base converter's primary-XMP mime item (the hdrgm-xmp mime with
/// cdsc -> [primary, tmap]); ImageIO merges only this one as the primary's
/// XMP metadata.
fn find_primary_xmp_item(meta: &ParsedMeta, primary: u32) -> Result<u32, String> {
    for r in &meta.refs {
        if r.rtype == "cdsc" && r.to.contains(&primary) {
            let is_mime = meta
                .items
                .iter()
                .find(|i| i.item_id == r.from)
                .map(|i| i.itype.contains("mime"))
                .unwrap_or(false);
            if is_mime {
                return Ok(r.from);
            }
        }
    }
    Err("no primary mime XMP item (hdrgm-xmp) in base".into())
}

/// Read an item payload handling both cm=0 (absolute) and cm=1 (idat).
fn read_item_payload(data: &[u8], meta: &ParsedMeta, item_id: u32) -> Option<Vec<u8>> {
    let entry = meta.iloc_entries.iter().find(|e| e.item_id == item_id)?;
    let &(off, len) = entry.extents.first()?;
    let abs = if entry.construction_method == 1 {
        // idat-relative: locate idat via a fresh top-level scan
        let top = top_level_boxes(data).ok()?;
        let meta_hdr = find_top(&top, b"meta")?;
        let idat = find_meta_child(data, &meta_hdr, b"idat")?;
        idat.data_start as u64 + off
    } else {
        off
    };
    data.get(abs as usize..(abs + len) as usize)
        .map(|p| p.to_vec())
}

/// Inject the MWG Focus region (+ dates/creator) into an existing XMP packet
/// before </rdf:RDF>, mirroring the golden's main-XMP content.
fn merge_focus_into_xmp(
    xmp: &[u8],
    focus_x_normalized: f64,
    focus_y_normalized: f64,
    src_w: u32,
    src_h: u32,
    datetime: &str,
) -> Result<Vec<u8>, String> {
    let text = String::from_utf8(xmp.to_vec()).map_err(|_| "hdrgm XMP not UTF-8")?;
    // Callers supply normalized primary-frame coordinates, not source pixels.
    let nx = focus_x_normalized;
    let ny = focus_y_normalized;
    let mut chars: Vec<char> = datetime.chars().collect();
    for i in [4usize, 7] {
        if chars.get(i) == Some(&':') {
            chars[i] = '-';
        }
    }
    let date: String = chars.into_iter().collect();
    let block = format!(
        r##"      <rdf:Description rdf:about=""
            xmlns:mwg-rs="http://www.metadataworkinggroup.com/schemas/regions/"
            xmlns:stArea="http://ns.adobe.com/xmp/sType/Area#"
            xmlns:stDim="http://ns.adobe.com/xap/1.0/sType/Dimensions#">
         <mwg-rs:Regions rdf:parseType="Resource">
            <mwg-rs:RegionList>
               <rdf:Seq>
                  <rdf:li rdf:parseType="Resource">
                     <mwg-rs:Area rdf:parseType="Resource">
                        <stArea:y>{ny}</stArea:y>
                        <stArea:w>0.12</stArea:w>
                        <stArea:x>{nx}</stArea:x>
                        <stArea:h>0.12</stArea:h>
                        <stArea:unit>normalized</stArea:unit>
                     </mwg-rs:Area>
                     <mwg-rs:Type>Focus</mwg-rs:Type>
                     <mwg-rs:Extensions rdf:parseType="Resource"/>
                  </rdf:li>
               </rdf:Seq>
            </mwg-rs:RegionList>
            <mwg-rs:AppliedToDimensions rdf:parseType="Resource">
               <stDim:h>{src_h}</stDim:h>
               <stDim:w>{src_w}</stDim:w>
               <stDim:unit>pixel</stDim:unit>
            </mwg-rs:AppliedToDimensions>
         </mwg-rs:Regions>
         <xmp:CreatorTool xmlns:xmp="http://ns.adobe.com/xap/1.0/">XDRemux</xmp:CreatorTool>
         <photoshop:DateCreated xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">{date}</photoshop:DateCreated>
      </rdf:Description>
"##
    );
    let Some(pos) = text.rfind("</rdf:RDF>") else {
        return Err("hdrgm XMP has no </rdf:RDF>".into());
    };
    let mut out = text[..pos].to_string();
    out.push_str(&block);
    out.push_str(&text[pos..]);
    Ok(out.into_bytes())
}

/// Source-supported CustomRendered=9 (SHORT), without touching DigitalZoomRatio.
fn patch_exif_portrait_markers(exif: &[u8], maker_note: &[u8]) -> Result<Vec<u8>, String> {
    let marked = crate::styles_scaffold::set_portrait_custom_rendered(exif)?;
    crate::styles_scaffold::inject_maker_note(&marked, maker_note)
}

fn make_auxc(urn: &[u8]) -> Vec<u8> {
    // auxC FullBox: version/flags (4) + urn + NUL
    let mut payload = vec![0u8; 4];
    payload.extend_from_slice(urn);
    payload.push(0);
    isobmff::make_box(b"auxC", &payload)
}

fn make_xmp_infe(item_id: u32) -> Vec<u8> {
    // Golden-exact mime XMP infe (empty item name).
    let mut payload = vec![2u8, 0, 0, 1]; // version 2, flags = hidden
    payload.extend_from_slice(&(item_id as u16).to_be_bytes());
    payload.extend_from_slice(&[0, 0]); // protection index
    payload.extend_from_slice(b"mime");
    payload.push(0); // empty item name
    payload.extend_from_slice(b"application/rdf+xml\0");
    isobmff::make_box(b"infe", &payload)
}

fn item_dims(meta: &ParsedMeta, item_id: u32) -> Result<(u32, u32), String> {
    let entry = meta
        .ipma_entries
        .iter()
        .find(|e| e.item_id == item_id)
        .ok_or_else(|| format!("item {item_id} has no ipma entry"))?;
    for (idx, _) in &entry.associations {
        if let Some(p) = meta.props.iter().find(|p| p.index == *idx) {
            if p.ptype == "ispe" && p.raw.len() >= 20 {
                let w = u32::from_be_bytes([p.raw[12], p.raw[13], p.raw[14], p.raw[15]]);
                let h = u32::from_be_bytes([p.raw[16], p.raw[17], p.raw[18], p.raw[19]]);
                if w > 512 && h > 512 {
                    return Ok((w, h));
                }
            }
        }
    }
    Err(format!("item {item_id} ispe not found"))
}

fn make_primary_xmp_infe(item_id: u32) -> Vec<u8> {
    // Golden-exact primary mime XMP infe (hdrgm-xmp name).
    let mut payload = vec![2u8, 0, 0, 1]; // version 2, flags = hidden
    payload.extend_from_slice(&(item_id as u16).to_be_bytes());
    payload.extend_from_slice(&[0, 0]); // protection index
    payload.extend_from_slice(b"mime");
    payload.extend_from_slice(b"hdrgm-xmp\0");
    payload.extend_from_slice(b"application/rdf+xml\0\0");
    isobmff::make_box(b"infe", &payload)
}

fn find_meta_child(data: &[u8], meta_hdr: &BoxHeader, target: &[u8; 4]) -> Option<BoxHeader> {
    isobmff::parse_boxes(
        data,
        meta_hdr.data_start + 4,
        meta_hdr.box_start + meta_hdr.size,
    )
    .into_iter()
    .find(|b| &b.btype == target)
}

fn extract_exif_fnumber(payload: &[u8]) -> Option<f64> {
    let tiff_start = if payload.starts_with(b"II") || payload.starts_with(b"MM") {
        0usize
    } else if payload.len() >= 10 && &payload[4..10] == b"Exif\0\0" {
        10usize
    } else if payload.len() >= 4 {
        let off = u32::from_be_bytes([payload[0], payload[1], payload[2], payload[3]]) as usize;
        4 + off
    } else {
        0usize
    };
    let tiff = payload.get(tiff_start..)?;
    let le = tiff.starts_with(b"II");
    let u16v = |o: usize| -> Option<u16> {
        let b: [u8; 2] = tiff.get(o..o + 2)?.try_into().ok()?;
        Some(if le {
            u16::from_le_bytes(b)
        } else {
            u16::from_be_bytes(b)
        })
    };
    let u32v = |o: usize| -> Option<u32> {
        let b: [u8; 4] = tiff.get(o..o + 4)?.try_into().ok()?;
        Some(if le {
            u32::from_le_bytes(b)
        } else {
            u32::from_be_bytes(b)
        })
    };
    let ifd0 = u32v(4)? as usize;
    let n0 = u16v(ifd0)? as usize;
    let mut exif_ifd = None;
    for k in 0..n0 {
        let pos = ifd0 + 2 + k * 12;
        if u16v(pos)? == 0x8769 {
            exif_ifd = Some(u32v(pos + 8)? as usize);
            break;
        }
    }
    let exif_ifd = exif_ifd?;
    let ne = u16v(exif_ifd)? as usize;
    for k in 0..ne {
        let pos = exif_ifd + 2 + k * 12;
        if u16v(pos)? == 0x829d {
            // FNumber
            let off = u32v(pos + 8)? as usize;
            let num = u32v(off)? as f64;
            let den = u32v(off + 4)? as f64;
            if den > 0.0 {
                return Some(num / den);
            }
        }
    }
    None
}

fn extract_exif_datetime(base: &[u8], meta: &ParsedMeta) -> Option<String> {
    let exif_item = meta.items.iter().find(|i| i.itype == "Exif")?;
    let entry = meta
        .iloc_entries
        .iter()
        .find(|e| e.item_id == exif_item.item_id)?;
    if entry.construction_method != 0 {
        return None;
    }
    let (off, len) = entry.extents.first()?;
    let start = *off as usize;
    let payload = base.get(start..start + *len as usize)?;
    // TIFF tag 0x9003 (DateTimeOriginal), ASCII "YYYY:MM:DD HH:MM:SS"
    let mut windows = payload.windows(4);
    let mut pos = 0;
    while let Some(p) = windows.position(|w| {
        w[0] == b'2' && w[1] == b'0' && w[2].is_ascii_digit() && w[3].is_ascii_digit()
    }) {
        let at = pos + p;
        if let Some(slice) = payload.get(at..at + 19) {
            if slice[4] == b':' && slice[7] == b':' && slice[10] == b' ' {
                return String::from_utf8(slice.to_vec()).ok();
            }
        }
        pos = at + 1;
        windows = payload[pos..].windows(4);
    }
    None
}

/// CLI entry: `portrait <source.heic> <base.heic> <output.heic> [src-image]`.
/// `base` is the standard converted output for the same photo (the portrait
/// graph attaches onto it); pass `src-image` when that base was built from the
/// tail `src.image` rendition instead of the OPPO primary.
pub(crate) fn cmd_portrait(args: &[String]) -> Result<(), String> {
    if args.len() < 3 || args.len() > 4 {
        return Err(
            "portrait: expected <source.heic> <base.heic> <output.heic> [src-image]".into(),
        );
    }
    let origin = match args.get(3).map(String::as_str) {
        None => BaseOrigin::OppoPrimary,
        Some("src-image") => BaseOrigin::SrcImage,
        Some(other) => return Err(format!("portrait: unknown base origin {other}")),
    };
    let input = std::fs::read(&args[0]).map_err(|e| format!("read {}: {e}", args[0]))?;
    let base = std::fs::read(&args[1]).map_err(|e| format!("read {}: {e}", args[1]))?;
    let out = run_portrait(&input, &base, origin)?;
    std::fs::write(&args[2], &out).map_err(|e| format!("write {}: {e}", args[2]))?;
    println!("portrait: {} -> {} bytes", args[2], out.len());
    Ok(())
}

/// Derive a smooth Apple Portrait Effects Matte (foreground person segmentation mask)
/// from Huawei disparity map and face detection bounding box / focus point.
fn derive_huawei_portrait_matte(
    raw_plane: &[u8],
    rf_payload: &[u8],
    disp_oriented: &[u8],
    ow: usize,
    oh: usize,
    dim_major: f64,
    dim_minor: f64,
    focus_rank: f64,
) -> Vec<u8> {
    let p1_end = 64 + 1024 * 768;
    let mut subj_depth_opt = None;

    // 1. Check for face / subject bounding box in RfDataB subsegment (tag 0x00007b07)
    if rf_payload.len() >= p1_end + 64 {
        let sub = &rf_payload[p1_end..];
        if sub.len() >= 64 && u32::from_le_bytes([sub[0], sub[1], sub[2], sub[3]]) == 0x7b07 {
            let u32_at =
                |o: usize| u32::from_le_bytes([sub[o], sub[o + 1], sub[o + 2], sub[o + 3]]);
            let c1_x = u32_at(20);
            let c1_y = u32_at(24);
            let c2_x = u32_at(28);
            let c3_y = u32_at(40);
            let (xmin, xmax) = (c1_x.min(c2_x), c1_x.max(c2_x));
            let (ymin, ymax) = (c1_y.min(c3_y), c1_y.max(c3_y));
            let d_major = if dim_major > 0.0 { dim_major } else { 4096.0 };
            let d_minor = if dim_minor > 0.0 { dim_minor } else { 3072.0 };
            if xmax > xmin && ymax > ymin && xmax <= 8192 && ymax <= 8192 {
                let d_xmin = ((xmin as f64 / d_major) * 1024.0).clamp(0.0, 1023.0) as usize;
                let d_xmax = ((xmax as f64 / d_major) * 1024.0).clamp(0.0, 1023.0) as usize;
                let d_ymin = ((ymin as f64 / d_minor) * 768.0).clamp(0.0, 767.0) as usize;
                let d_ymax = ((ymax as f64 / d_minor) * 768.0).clamp(0.0, 767.0) as usize;
                let mut box_vals = Vec::new();
                for y in d_ymin..=d_ymax {
                    for x in d_xmin..=d_xmax {
                        let v = raw_plane[y * 1024 + x];
                        if v > 60 {
                            box_vals.push(v);
                        }
                    }
                }
                if box_vals.len() >= 30 {
                    box_vals.sort_unstable();
                    let m = box_vals[box_vals.len() / 2];
                    subj_depth_opt = Some(m);
                }
            }
        }
    }

    // 2. Fallbacks if bounding box not present or empty
    let subj_depth = if let Some(m) = subj_depth_opt {
        m
    } else if focus_rank >= 80.0 {
        focus_rank as u8
    } else {
        // Histogram cluster search: find foreground cluster (disparity >= 90)
        let mut hist = [0u32; 256];
        for &b in disp_oriented {
            hist[b as usize] += 1;
        }
        let min_cluster_size = (ow * oh / 20) as u32; // >= 5% of pixels
        let mut fg_vals = Vec::new();
        for d in 90..=255 {
            if hist[d] > 500 {
                fg_vals.push((d as u8, hist[d]));
            }
        }
        let total_fg: u32 = fg_vals.iter().map(|(_, c)| *c).sum();
        if total_fg >= min_cluster_size {
            let mut acc = 0;
            let mut med = 170u8;
            for &(d, c) in &fg_vals {
                acc += c;
                if acc >= total_fg / 2 {
                    med = d;
                    break;
                }
            }
            med
        } else {
            focus_rank.max(80.0) as u8
        }
    };

    let delta = 30.0f32;
    let thresh_high = (subj_depth as f32 - 15.0).max(35.0);
    let thresh_low = (thresh_high - delta).max(10.0);

    let mut matte_oriented = vec![0u8; ow * oh];
    for i in 0..ow * oh {
        let d = disp_oriented[i] as f32;
        if d >= thresh_high {
            matte_oriented[i] = 255;
        } else if d <= thresh_low {
            matte_oriented[i] = 0;
        } else {
            let t = (d - thresh_low) / (thresh_high - thresh_low);
            let s = t * t * (3.0 - 2.0 * t);
            matte_oriented[i] = (s * 255.0).round() as u8;
        }
    }

    matte_oriented
}

/// Person silhouette from Huawei `RfDataB`, in the same orientation as the
/// primary frame. This is the contour `derive_huawei_portrait_matte` writes
/// onto `portraiteffectsmatte`, before the 2× upscale.
///
/// Photographic Styles 3 has no separate contour item. Callers place this
/// plane on `semanticpersonmatte`.
pub fn huawei_person_contour(source: &[u8]) -> Option<(Vec<u8>, u32, u32)> {
    let meta = isobmff::parse_source_meta(source).ok()?;
    let edof_item = meta
        .items
        .iter()
        .find(|i| i.itype == "grid" && i.raw_infe.windows(4).any(|w| w == b"edof"))
        .map(|i| i.item_id);
    let primary = edof_item.unwrap_or(meta.primary_id);
    let (pw_frame, ph_frame) = item_dims(&meta, primary).ok()?;
    let rf_item = meta
        .items
        .iter()
        .find(|i| i.itype == "mime" && i.raw_infe.windows(7).any(|w| w == b"RfDataB"))?;
    let rf_payload = read_item_payload(source, &meta, rf_item.item_id)?;
    if rf_payload.len() < 64 + 1024 * 768 {
        return None;
    }
    let raw_plane = &rf_payload[64..64 + 1024 * 768];
    let u16_at = |off: usize| -> u16 { u16::from_le_bytes([rf_payload[off], rf_payload[off + 1]]) };
    let mode_flags = u16_at(2);
    let dim_major = u16_at(24) as f64;
    let dim_minor = u16_at(26) as f64;
    let pos_major = u16_at(28) as f64;
    let pos_minor = u16_at(30) as f64;
    let is_portrait = ph_frame > pw_frame;
    let (disp_oriented, ow, oh, focus_x, focus_y) = if is_portrait {
        let (r, w2, h2) = rotate_cw90(raw_plane, 1024, 768);
        let fx = if dim_minor > 0.0 && pos_minor > 0.0 {
            (pos_minor / dim_minor).clamp(0.0, 1.0)
        } else {
            0.5
        };
        let fy = if dim_major > 0.0 && pos_major > 0.0 {
            (pos_major / dim_major).clamp(0.0, 1.0)
        } else {
            0.5
        };
        (r, w2 as u32, h2 as u32, fx, fy)
    } else {
        let rotate_180 = mode_flags == 0x2200;
        let r = if rotate_180 {
            raw_plane.iter().rev().copied().collect()
        } else {
            raw_plane.to_vec()
        };
        let (fx, fy) = if dim_major > 0.0 && dim_minor > 0.0 && pos_major > 0.0 {
            if rotate_180 {
                (
                    ((dim_major - pos_major) / dim_major).clamp(0.0, 1.0),
                    ((dim_minor - pos_minor) / dim_minor).clamp(0.0, 1.0),
                )
            } else {
                (
                    (pos_major / dim_major).clamp(0.0, 1.0),
                    (pos_minor / dim_minor).clamp(0.0, 1.0),
                )
            }
        } else {
            (0.5, 0.5)
        };
        (r, 1024u32, 768u32, fx, fy)
    };
    let fx_px = (focus_x * ow as f64).clamp(0.0, (ow - 1) as f64) as usize;
    let fy_px = (focus_y * oh as f64).clamp(0.0, (oh - 1) as f64) as usize;
    let mut window = Vec::with_capacity(25);
    for dy in -2i32..=2i32 {
        let y = (fy_px as i32 + dy).clamp(0, oh as i32 - 1) as usize;
        for dx in -2i32..=2i32 {
            let x = (fx_px as i32 + dx).clamp(0, ow as i32 - 1) as usize;
            window.push(disp_oriented[y * ow as usize + x]);
        }
    }
    window.sort_unstable();
    let focus_rank = window[window.len() / 2] as f64;
    let matte = derive_huawei_portrait_matte(
        raw_plane,
        &rf_payload,
        &disp_oriented,
        ow as usize,
        oh as usize,
        dim_major,
        dim_minor,
        focus_rank,
    );
    Some((matte, ow, oh))
}

/// Convert a native Huawei Portrait HEIC into an Apple-compatible Portrait HEIC.
pub fn run_huawei_portrait(source: &[u8]) -> Result<Vec<u8>, String> {
    // Huawei Motion Photos append a complete MP4 after the HEIC. Only remux
    // the still container; carrying the movie boxes into the rebuilt HEIC
    // leaves duplicate ftyp/mdat boxes and stale motion offsets.
    let motion = crate::motion_photo::parse_motion_photo(source)?;
    let source = match motion.as_ref() {
        Some(asset) => source
            .get(asset.still_range.start as usize..asset.still_range.end as usize)
            .ok_or("motion still range is out of bounds")?,
        None => source,
    };
    let top = top_level_boxes(source)?;
    let meta_hdr = find_top(&top, b"meta").ok_or("no meta box")?;
    let mdat_hdr = find_top(&top, b"mdat").ok_or("no mdat box")?;
    let meta = isobmff::parse_source_meta(source).map_err(|e| format!("meta parse: {e}"))?;

    let edof_item = meta
        .items
        .iter()
        .find(|i| i.itype == "grid" && i.raw_infe.windows(4).any(|w| w == b"edof"))
        .map(|i| i.item_id);
    let use_base = std::env::var("XDREMUX_PORTRAIT_USE_BASE")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false);
    let primary = if use_base {
        meta.primary_id
    } else {
        edof_item.unwrap_or(meta.primary_id)
    };
    let (pw_frame, ph_frame) = item_dims(&meta, primary)?;

    // Gain-map grid item (must target the gain map grid, not edof or primary).
    let tmap_item = meta
        .items
        .iter()
        .find(|i| i.itype == "tmap")
        .map(|i| i.item_id);
    let gain_grid = tmap_item
        .and_then(|tmap_id| {
            meta.refs
                .iter()
                .find(|r| r.rtype == "dimg" && r.from == tmap_id)
                .and_then(|r| {
                    r.to.iter()
                        .copied()
                        .find(|id| *id != meta.primary_id && *id != primary)
                })
        })
        .or_else(|| {
            meta.items
                .iter()
                .find(|i| {
                    i.itype == "grid"
                        && i.item_id != meta.primary_id
                        && i.item_id != primary
                        && !i.raw_infe.windows(4).any(|w| w == b"edof")
                })
                .map(|i| i.item_id)
        })
        .ok_or("no gain-map grid item found")?;

    // Find RfDataB item.
    let rf_item = meta
        .items
        .iter()
        .find(|i| i.itype == "mime" && i.raw_infe.windows(7).any(|w| w == b"RfDataB"))
        .ok_or("no RfDataB item found in Huawei HEIC")?;

    let rf_payload =
        read_item_payload(source, &meta, rf_item.item_id).ok_or("RfDataB payload unreadable")?;
    if rf_payload.len() < 64 + 1024 * 768 {
        return Err("RfDataB payload too short for 1024x768 plane".into());
    }
    let raw_plane = &rf_payload[64..64 + 1024 * 768];

    // RfDataB header parsing (64 bytes):
    // Offset 2 (u16le): mode_flags (0x2300 for portrait, 0x2200 for landscape)
    // Offset 24 (u16le): dim_major (e.g. 4096)
    // Offset 26 (u16le): dim_minor (e.g. 3072)
    // Offset 28 (u16le): pos_major (focus coordinate along major dimension)
    // Offset 30 (u16le): pos_minor (focus coordinate along minor dimension)
    let u16_at = |off: usize| -> u16 { u16::from_le_bytes([rf_payload[off], rf_payload[off + 1]]) };
    let mode_flags = u16_at(2);
    let dim_major = u16_at(24) as f64;
    let dim_minor = u16_at(26) as f64;
    let pos_major = u16_at(28) as f64;
    let pos_minor = u16_at(30) as f64;

    let is_portrait = ph_frame > pw_frame;
    let (disp_oriented, ow, oh, focus_x, focus_y) = if is_portrait {
        let (r, w2, h2) = rotate_cw90(raw_plane, 1024, 768);
        let fx = if dim_minor > 0.0 && pos_minor > 0.0 {
            (pos_minor / dim_minor).clamp(0.0, 1.0)
        } else {
            0.5
        };
        let fy = if dim_major > 0.0 && pos_major > 0.0 {
            (pos_major / dim_major).clamp(0.0, 1.0)
        } else {
            0.5
        };
        (r, w2 as u32, h2 as u32, fx, fy)
    } else {
        let rotate_180 = mode_flags == 0x2200;
        let r = if rotate_180 {
            raw_plane.iter().rev().copied().collect()
        } else {
            raw_plane.to_vec()
        };
        let (fx, fy) = if dim_major > 0.0 && dim_minor > 0.0 && pos_major > 0.0 {
            if rotate_180 {
                (
                    ((dim_major - pos_major) / dim_major).clamp(0.0, 1.0),
                    ((dim_minor - pos_minor) / dim_minor).clamp(0.0, 1.0),
                )
            } else {
                (
                    (pos_major / dim_major).clamp(0.0, 1.0),
                    (pos_minor / dim_minor).clamp(0.0, 1.0),
                )
            }
        } else {
            (0.5, 0.5)
        };
        (r, 1024u32, 768u32, fx, fy)
    };

    // Upscale 2x: e.g. 768x1024 -> 1536x2048 (matches half of 3072x4096 primary, matching gain map)
    let (disp_final, disp_fw, disp_fh) = upscale2x(&disp_oriented, ow as usize, oh as usize);

    // Encode disparity mono8 stream
    let (disparity_stream, disparity_hvcc) = encode_mono(
        &disp_final,
        disp_fw,
        disp_fh,
        crate::hevc::HevcContent::Disparity,
    )?;

    let exif_item = meta
        .items
        .iter()
        .find(|i| i.itype == "Exif")
        .ok_or("no Exif item in base")?
        .item_id;
    let exif_payload =
        read_item_payload(source, &meta, exif_item).ok_or("Exif payload unreadable")?;
    let aperture = extract_exif_fnumber(&exif_payload).unwrap_or(2.0);

    let fx_px = (focus_x * ow as f64).clamp(0.0, (ow - 1) as f64) as usize;
    let fy_px = (focus_y * oh as f64).clamp(0.0, (oh - 1) as f64) as usize;

    let mut window = Vec::with_capacity(25);
    for dy in -2i32..=2i32 {
        let y = (fy_px as i32 + dy).clamp(0, oh as i32 - 1) as usize;
        for dx in -2i32..=2i32 {
            let x = (fx_px as i32 + dx).clamp(0, ow as i32 - 1) as usize;
            window.push(disp_oriented[y * ow as usize + x]);
        }
    }
    window.sort_unstable();
    let focus_rank = window[window.len() / 2] as f64;
    let focus_normalized = (focus_rank / 255.0).clamp(0.0, 1.0);

    // Apple Disparity parameters:
    // Typical Apple portrait scene absolute disparity span is ~2.1 diopters (0.005 to 2.105),
    // matching APPLE_REFERENCE_SPAN. This ensures Apple Photos' CIDepthBlurEffect
    // calculates a realistic Circle of Confusion across the simulated aperture
    // range (f/1.4 - f/16), rather than a compressed, flat blur.
    let float_min = 0.005f64;
    let float_max = 2.105f64;
    let headroom = 1.0f64;
    let headroom_normalized = (headroom / 4.0).min(1.0);
    let lux_normalized = 0.5f64;
    let fitted_primary_gain =
        (0.02 + 0.17 * focus_normalized + 0.04 * headroom_normalized + 0.02 * lux_normalized)
            .clamp(0.005, 0.25);
    let activation = (fitted_primary_gain / 0.25).clamp(0.1, 1.0);
    let dynamic = xhlrb_dynamic_values(activation, headroom, true);
    let rend = patch_rend(&dynamic)?;
    let rend_b64 = base64_encode(&rend);
    let disparity_xmp = disparity_xmp(float_min, float_max, &rend_b64, aperture);

    // Derive portrait effects / person matte from disparity and bounding box / focus
    let matte_oriented = derive_huawei_portrait_matte(
        raw_plane,
        &rf_payload,
        &disp_oriented,
        ow as usize,
        oh as usize,
        dim_major,
        dim_minor,
        focus_rank,
    );
    let (person_matte, _, _) = upscale2x(&matte_oriented, ow as usize, oh as usize);
    let (person_stream, person_hvcc) = encode_mono(
        &person_matte,
        disp_fw,
        disp_fh,
        crate::hevc::HevcContent::Matte,
    )?;
    let hair_stream = person_stream.clone();
    let hair_hvcc = person_hvcc.clone();

    // ID allocation
    let mut next_id = meta
        .items
        .iter()
        .map(|i| i.item_id)
        .max()
        .unwrap_or(0)
        .max(crate::portrait_scaffold::max_group_id_pub(source, &meta_hdr).unwrap_or(0))
        + 1;
    let mut alloc = move || {
        let id = next_id;
        next_id += 1;
        id
    };

    let disparity_id = alloc();
    let disparity_xmp_id = alloc();
    let portrait_matte_id = alloc();
    let portrait_matte_xmp_id = alloc();
    let skin_id = alloc();
    let skin_xmp_id = alloc();
    let hair_id = alloc();
    let hair_xmp_id = alloc();
    let teeth_id = alloc();
    let teeth_xmp_id = alloc();
    let glasses_id = alloc();
    let glasses_xmp_id = alloc();

    // Check if primary XMP already exists
    let existing_primary_xmp = find_primary_xmp_item(&meta, primary).ok().and_then(|id| {
        let payload = read_item_payload(source, &meta, id)?;
        if payload.starts_with(b"<?xml") || payload.starts_with(b"<x:xmpmeta") {
            Some(id)
        } else {
            None
        }
    });
    let primary_xmp_id = existing_primary_xmp.unwrap_or_else(&mut alloc);

    // Properties:
    let mut new_props: Vec<Vec<u8>> = Vec::new();
    let mut add_prop = |raw: Vec<u8>| -> u32 {
        new_props.push(raw);
        (meta.props.len() + new_props.len()) as u32
    };
    let pixi_mono_idx = meta
        .props
        .iter()
        .find(|p| p.raw == isobmff::PIXI_MONO8_BOX)
        .map(|p| p.index)
        .unwrap_or_else(|| add_prop(isobmff::PIXI_MONO8_BOX.to_vec()));
    let ispe_disp_idx = add_prop(isobmff::make_ispe_box(disp_fw, disp_fh));
    let ispe_matte_idx = add_prop(isobmff::make_ispe_box(disp_fw, disp_fh));
    let auxc_disp_idx = add_prop(make_auxc(AUXC_DISPARITY));
    let auxc_portrait_idx = add_prop(make_auxc(AUXC_PORTRAIT_MATTE));
    let auxc_skin_idx = add_prop(make_auxc(AUXC_SKIN));
    let auxc_hair_idx = add_prop(make_auxc(AUXC_HAIR));
    let auxc_teeth_idx = add_prop(make_auxc(AUXC_TEETH));
    let auxc_glasses_idx = add_prop(make_auxc(AUXC_GLASSES));
    let hvcc_disp_idx = add_prop(isobmff::make_box(b"hvcC", &disparity_hvcc));
    let hvcc_person_idx = add_prop(isobmff::make_box(b"hvcC", &person_hvcc));
    let hvcc_hair_idx = add_prop(isobmff::make_box(b"hvcC", &hair_hvcc));

    // Ensure edof primary inherits the Display P3 colr property from the original primary
    let colr_idx = meta
        .ipma_entries
        .iter()
        .find(|e| e.item_id == meta.primary_id)
        .and_then(|e| {
            e.associations.iter().find(|(idx, _)| {
                meta.props
                    .iter()
                    .any(|p| p.index == *idx && p.ptype == "colr")
            })
        })
        .map(|(idx, _)| *idx);

    let mut base_ipma = meta.ipma_entries.clone();
    if let Some(colr) = colr_idx {
        if let Some(entry) = base_ipma.iter_mut().find(|e| e.item_id == primary) {
            if !entry.associations.iter().any(|(idx, _)| *idx == colr) {
                entry.associations.push((colr, false));
            }
        }
    }

    // infes: ensure the primary item has flags = 0 (visible) and old blurred primary has flags = 1 (hidden)
    let mut new_infes: Vec<Vec<u8>> = meta
        .items
        .iter()
        .map(|i| {
            if i.item_id == primary {
                isobmff::make_infe_box(primary, &i.itype, 0)
            } else if edof_item.is_some() && i.item_id == meta.primary_id {
                isobmff::make_infe_box(i.item_id, &i.itype, 1)
            } else {
                i.raw_infe.clone()
            }
        })
        .collect();
    for id in [
        disparity_id,
        portrait_matte_id,
        skin_id,
        hair_id,
        teeth_id,
        glasses_id,
    ] {
        new_infes.push(isobmff::make_infe_box(id, "hvc1", 1)); // hidden
    }
    for id in [
        disparity_xmp_id,
        portrait_matte_xmp_id,
        skin_xmp_id,
        hair_xmp_id,
        teeth_xmp_id,
        glasses_xmp_id,
    ] {
        new_infes.push(make_xmp_infe(id));
    }
    if existing_primary_xmp.is_none() {
        new_infes.push(make_primary_xmp_infe(primary_xmp_id));
    }

    // ipma
    let mut extra_ipma: Vec<IpmaEntry> = Vec::new();
    let image_assocs = |ispe_idx: u32, auxc_idx: u32, hvcc_idx: u32| {
        vec![
            (ispe_idx, false),
            (pixi_mono_idx, false),
            (auxc_idx, true),
            (hvcc_idx, true),
        ]
    };
    extra_ipma.push(IpmaEntry {
        item_id: disparity_id,
        associations: image_assocs(ispe_disp_idx, auxc_disp_idx, hvcc_disp_idx),
    });
    extra_ipma.push(IpmaEntry {
        item_id: portrait_matte_id,
        associations: image_assocs(ispe_matte_idx, auxc_portrait_idx, hvcc_person_idx),
    });
    extra_ipma.push(IpmaEntry {
        item_id: skin_id,
        associations: image_assocs(ispe_matte_idx, auxc_skin_idx, hvcc_person_idx),
    });
    extra_ipma.push(IpmaEntry {
        item_id: hair_id,
        associations: image_assocs(ispe_matte_idx, auxc_hair_idx, hvcc_hair_idx),
    });
    extra_ipma.push(IpmaEntry {
        item_id: teeth_id,
        associations: image_assocs(ispe_matte_idx, auxc_teeth_idx, hvcc_person_idx),
    });
    extra_ipma.push(IpmaEntry {
        item_id: glasses_id,
        associations: image_assocs(ispe_matte_idx, auxc_glasses_idx, hvcc_person_idx),
    });

    // Exif item ID
    let exif_item = meta
        .items
        .iter()
        .find(|i| i.itype == "Exif")
        .ok_or("no Exif item in base")?
        .item_id;

    // iref: drop any vendor auxl (e.g. Huawei edof unrefocusmap) so only Apple's
    // aux disparity and semantic mattes attach to the primary image and tmap.
    let mut new_refs: Vec<IrefEntry> = meta
        .refs
        .iter()
        .filter(|r| r.rtype != "auxl")
        .cloned()
        .collect();

    let auxl_targets = if let Some(tmap) = tmap_item {
        vec![primary, tmap]
    } else {
        vec![primary]
    };

    // Repoint existing tmap, Exif and vendor metadata to the chosen primary
    for r in &mut new_refs {
        if let Some(tmap) = tmap_item {
            if r.from == tmap && r.rtype == "dimg" {
                r.to = vec![primary, gain_grid];
            }
        }
        if r.from == exif_item && r.rtype == "cdsc" {
            r.to = auxl_targets.clone();
        } else if r.rtype == "cdsc" && r.to.contains(&meta.primary_id) {
            r.to = vec![primary];
        }
    }

    for image_id in [
        disparity_id,
        portrait_matte_id,
        skin_id,
        hair_id,
        teeth_id,
        glasses_id,
    ] {
        new_refs.push(IrefEntry {
            rtype: "auxl".into(),
            from: image_id,
            to: auxl_targets.clone(),
        });
    }
    new_refs.push(IrefEntry {
        rtype: "cdsc".into(),
        from: disparity_xmp_id,
        to: vec![disparity_id],
    });
    new_refs.push(IrefEntry {
        rtype: "cdsc".into(),
        from: portrait_matte_xmp_id,
        to: vec![portrait_matte_id],
    });
    for (xmp_id, image_id) in [
        (skin_xmp_id, skin_id),
        (hair_xmp_id, hair_id),
        (teeth_xmp_id, teeth_id),
        (glasses_xmp_id, glasses_id),
    ] {
        new_refs.push(IrefEntry {
            rtype: "cdsc".into(),
            from: xmp_id,
            to: vec![image_id],
        });
    }
    if existing_primary_xmp.is_none() {
        new_refs.push(IrefEntry {
            rtype: "cdsc".into(),
            from: primary_xmp_id,
            to: auxl_targets.clone(),
        });
    }
    let patched_exif = patch_exif_portrait_markers(&exif_payload, &PORTRAIT_MAKER_NOTE.to_vec())?;

    // Primary XMP with Focus region
    let datetime =
        extract_exif_datetime(source, &meta).unwrap_or_else(|| "1970:01:01 00:00:00".into());
    let base_xmp = match existing_primary_xmp {
        Some(id) => read_item_payload(source, &meta, id).ok_or("existing XMP unreadable")?,
        None => {
            let iso = if datetime.len() >= 19 {
                format!(
                    "{}-{}-{}T{}",
                    &datetime[0..4],
                    &datetime[5..7],
                    &datetime[8..10],
                    &datetime[11..19]
                )
            } else {
                "1970-01-01T00:00:00".to_string()
            };
            format!(
                "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\" x:xmptk=\"XMP Core 6.0.0\">\n   <rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">\n      <rdf:Description rdf:about=\"\"\n            xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\"\n            xmlns:photoshop=\"http://ns.adobe.com/photoshop/1.0/\">\n         <xmp:CreateDate>{iso}</xmp:CreateDate>\n         <xmp:ModifyDate>{iso}</xmp:ModifyDate>\n         <photoshop:DateCreated>{iso}</photoshop:DateCreated>\n      </rdf:Description>\n   </rdf:RDF>\n</x:xmpmeta>\n"
            ).into_bytes()
        }
    };
    let merged_main_xmp =
        merge_focus_into_xmp(&base_xmp, focus_x, focus_y, pw_frame, ph_frame, &datetime)?;

    // Appended mdat
    let std_idat = idat_payload(source, &meta_hdr).unwrap_or_default();
    let std_mdat_payload = source[mdat_hdr.data_start..mdat_hdr.data_end].to_vec();
    let mut appended_mdat = Vec::new();
    let mut mdat_items: Vec<(u32, u64, u64)> = Vec::new();
    let mut push_mdat = |id: u32, payload: &[u8], buf: &mut Vec<u8>| {
        let off = buf.len() as u64;
        buf.extend_from_slice(payload);
        mdat_items.push((id, off, payload.len() as u64));
    };

    let semantic_xmp = crate::portrait_scaffold::matte_xmp_pub();
    push_mdat(disparity_xmp_id, &disparity_xmp, &mut appended_mdat);
    let (hdrgm_rel, hdrgm_len) = if existing_primary_xmp.is_some() {
        let rel = appended_mdat.len() as u64;
        appended_mdat.extend_from_slice(&merged_main_xmp);
        (rel, merged_main_xmp.len() as u64)
    } else {
        push_mdat(primary_xmp_id, &merged_main_xmp, &mut appended_mdat);
        (0, 0)
    };

    let exif_rel = appended_mdat.len() as u64;
    appended_mdat.extend_from_slice(&patched_exif);
    let exif_len = patched_exif.len() as u64;

    push_mdat(
        portrait_matte_xmp_id,
        &portrait_matte_xmp(),
        &mut appended_mdat,
    );
    for xmp_id in [skin_xmp_id, hair_xmp_id, teeth_xmp_id, glasses_xmp_id] {
        push_mdat(xmp_id, &semantic_xmp, &mut appended_mdat);
    }

    push_mdat(disparity_id, &disparity_stream, &mut appended_mdat);
    push_mdat(portrait_matte_id, &person_stream, &mut appended_mdat);
    push_mdat(skin_id, &person_stream, &mut appended_mdat);
    push_mdat(hair_id, &hair_stream, &mut appended_mdat);
    push_mdat(teeth_id, &person_stream, &mut appended_mdat);
    push_mdat(glasses_id, &person_stream, &mut appended_mdat);

    // Two-pass assembly
    let new_ipco: Vec<u8> = meta
        .props
        .iter()
        .flat_map(|p| p.raw.clone())
        .chain(new_props.iter().flatten().copied())
        .collect();

    let primary_override = if edof_item.is_some() {
        Some(primary)
    } else {
        None
    };
    let drop_auxc = if edof_item.is_some() {
        Some(primary)
    } else {
        None
    };
    let build = |iloc_entries: &[IlocEntry]| -> Vec<u8> {
        portrait_graft::build_output_pub(
            primary_override,
            drop_auxc,
            Some(&base_ipma),
            source,
            &top,
            &meta_hdr,
            &mdat_hdr,
            &meta,
            &new_infes,
            iloc_entries,
            &new_ipco,
            &extra_ipma,
            &new_refs,
            &std_idat,
            &std_mdat_payload,
            &appended_mdat,
        )
    };

    let mut placeholder_iloc = meta.iloc_entries.clone();
    for (id, _, _) in mdat_items.iter() {
        placeholder_iloc.push(IlocEntry {
            item_id: *id,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(0, 0)],
        });
    }
    let preliminary = build(&placeholder_iloc);
    let prelim_top = top_level_boxes(&preliminary)?;
    let prelim_meta_hdr = find_top(&prelim_top, b"meta").ok_or("prelim: no meta")?;
    let prelim_meta_size = prelim_meta_hdr.size;
    let mut prefix = 0usize;
    for hdr in &top {
        if hdr.box_start == mdat_hdr.box_start {
            break;
        }
        prefix += if hdr.box_start == meta_hdr.box_start {
            prelim_meta_size
        } else {
            hdr.size
        };
    }
    let new_mdat_data_start = prefix + 8;
    let file_delta = new_mdat_data_start as i64 - mdat_hdr.data_start as i64;

    let mut final_iloc: Vec<IlocEntry> = meta
        .iloc_entries
        .iter()
        .map(|entry| {
            if entry.item_id == exif_item {
                return IlocEntry {
                    item_id: entry.item_id,
                    construction_method: 0,
                    data_reference_index: 0,
                    extents: vec![(
                        (new_mdat_data_start + std_mdat_payload.len()) as u64 + exif_rel,
                        exif_len,
                    )],
                };
            }
            if let Some(existing_xmp_id) = existing_primary_xmp {
                if entry.item_id == existing_xmp_id {
                    return IlocEntry {
                        item_id: entry.item_id,
                        construction_method: 0,
                        data_reference_index: 0,
                        extents: vec![(
                            (new_mdat_data_start + std_mdat_payload.len()) as u64 + hdrgm_rel,
                            hdrgm_len,
                        )],
                    };
                }
            }
            let extents = entry
                .extents
                .iter()
                .map(|&(offset, length)| {
                    let off = offset as i64;
                    let shift = entry.construction_method == 0
                        && off >= mdat_hdr.data_start as i64
                        && off < mdat_hdr.data_end as i64;
                    let new_off = if shift { off + file_delta } else { off };
                    (new_off as u64, length)
                })
                .collect();
            IlocEntry {
                extents,
                ..entry.clone()
            }
        })
        .collect();

    for (id, rel, len) in &mdat_items {
        final_iloc.push(IlocEntry {
            item_id: *id,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(
                (new_mdat_data_start + std_mdat_payload.len()) as u64 + rel,
                *len,
            )],
        });
    }

    Ok(build(&final_iloc))
}

pub fn cmd_huawei_portrait(args: &[String]) -> Result<(), String> {
    if args.len() != 2 {
        return Err("huawei_portrait: expected <source.heic> <output.heic>".into());
    }
    let input = std::fs::read(&args[0]).map_err(|e| format!("read {}: {e}", args[0]))?;
    let out = run_huawei_portrait(&input)?;
    std::fs::write(&args[1], &out).map_err(|e| format!("write {}: {e}", args[1]))?;
    println!("huawei_portrait: {} -> {} bytes", args[1], out.len());
    Ok(())
}
