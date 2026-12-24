//! Photographic Styles companion tracks for the Live Photo MOV.
//!
//! When the paired still declares Photographic Styles, Photos builds the
//! Live Photo edit pipeline with a style branch on the *video* too:
//! `/video/photographicStyleLearn` consumes the asset's `linearThumbnail`
//! port, which comes from the MOV auxiliary picture track tagged
//! `com.apple.quicktime.video-map.smart-style-linear-thumbnail`. A MOV
//! without it makes `-[_NUPipeline connect:to:]` assert and Photos aborts
//! on Edit (macOS 27.2, 2026-10-31).
//!
//! Native iOS 27 styled Live Photo MOVs (`smartstyle.bypassed = 1`) carry:
//!
//! * auxv `smart-style-linear-thumbnail`: HEVC Main10 128×96, `colr nclc
//!   9/1/9`, `logs` = `com.apple.rec2020.apple-log`, `udta/tagc`;
//! * auxv `sky` / `person` / `skin` mattes: 8-bit 256×192, `colr nclc 12/1/6`;
//! * mebx `live-photo-info`: per-frame binary record (faces, camera state);
//! * mebx `smartstyle-info`: per-frame bplist `{0: 16, 3, 4, 5, h[, b]}`;
//! * mebx `texturestyle-info` and the `smartstyle.*` / `texturestyle.*`
//!   movie keys.
//!
//! Apple decodes the linear thumbnail, tone curve, faces and available
//! semantic mattes from the same video frames. Other platforms reuse the
//! still's thumbnail and tone curve at the video timing. An explicit U3
//! sequence supplies the observations on any platform. Companion samples
//! go into an appended `mdat`.
//! Which of these Photos actually requires is still being narrowed down on
//! device, hence [`MovieStyleLevel`].

use crate::live_photo::{
    direct_child, full_box, handler_type, make_box, mdhd_timescale, movie_timescale,
    sample_pts_units, scan_boxes, track_id, MovBox, QUICKTIME_EPOCH_OFFSET,
};
use crate::motion_photo_export::{parse_edit_list, round_ratio_to_i64};
use crate::styles_attach::{find_item, item_payload_bytes, STYLES_URI};
use crate::styles_bplist::BplistWriter;
use crate::texture_styles::TEXTURE_STYLES_URI;
use sha2::{Digest, Sha256};
use std::path::Path;

#[cfg(any(target_os = "macos", target_os = "ios"))]
#[path = "live_photo_styles_apple.rs"]
mod apple;

/// Environment override for [`MovieStyleLevel`] (`off|thumbnail|info|full`).
pub const LEVEL_ENV: &str = "XDREMUX_LIVE_STYLE_TRACKS";

const THUMBNAIL_TAG: &[u8] = b"com.apple.quicktime.video-map.smart-style-linear-thumbnail";
const MATTE_TAGS: [&[u8]; 3] = [
    b"com.apple.quicktime.video-map.sky",
    b"com.apple.quicktime.video-map.person",
    b"com.apple.quicktime.video-map.skin",
];
const SMARTSTYLE_INFO_KEY: &[u8] = b"com.apple.quicktime.smartstyle-info";
const TEXTURESTYLE_INFO_KEY: &[u8] = b"com.apple.quicktime.texturestyle-info";
const APPLE_LOG_TRANSFER: &[u8] = b"com.apple.rec2020.apple-log";
const THUMBNAIL_MAX_EDGE: u32 = 128;
const MATTE_MAX_EDGE: u32 = 256;
/// `smartstyle-info` key 0 on every iOS 27 MOV we have (HEIC says 15/16).
const SMARTSTYLE_INFO_VERSION: u64 = 16;

/// How much of the native style payload to write into the MOV.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum MovieStyleLevel {
    Off,
    /// The linear thumbnail and `live-photo-info` tracks: the two asset
    /// ports `photographicStyleLearn` asserted on (2026-10-31).
    Thumbnail,
    /// Plus `smartstyle-info` and the `smartstyle.*` movie keys.
    Info,
    /// Plus available sky/person/skin mattes and the texture style track/keys.
    Full,
}

impl MovieStyleLevel {
    pub fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "off" | "0" | "none" => Some(Self::Off),
            "thumbnail" | "thumb" | "a" => Some(Self::Thumbnail),
            "info" | "b" => Some(Self::Info),
            "full" | "c" => Some(Self::Full),
            _ => None,
        }
    }

    /// [`LEVEL_ENV`] when set and valid, otherwise [`MovieStyleLevel::Full`].
    pub fn from_env() -> Self {
        std::env::var(LEVEL_ENV)
            .ok()
            .and_then(|v| Self::parse(&v))
            .unwrap_or(Self::Full)
    }
}

// ---------------------------------------------------------------------------
// Still side: Styles / texture plists
// ---------------------------------------------------------------------------

/// The still's Styles values the MOV mirrors.
#[derive(Debug, Clone, PartialEq)]
pub struct StillStyles {
    /// Key 3: 257-point u16 tone curve (516 bytes).
    pub tone_curve: Vec<u8>,
    /// Key 4: baseline exposure; equals the MOV value at the still frame.
    pub baseline_exposure: f64,
    /// Key 5.
    pub key5: u64,
    /// Key h. Native MOV `h` ≈ HEIC `h` / 4 (IMG_0004: 2.375 → 0.589).
    pub h: f64,
    pub texture: Option<StillTexture>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct StillTexture {
    pub preset: String,
    pub port_type: String,
    pub hardware_model: String,
    pub people_data_version: u64,
}

/// Provenance recorded alongside the fixed placeholder observations.
pub const FIXED_SYNTHETIC_PROVENANCE: &str = "fixed-synthetic (no U3 sequence selected)";

/// Identifies the detector or fallback responsible for this frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ObservationSource {
    /// Vision ran on the upright, visible frame at this exact presentation time.
    AppleVision,
    /// No U3 handoff matched this sample; the Portable placeholder is used.
    FixedSynthetic,
    /// This frame carries a real still-frame observation from the U3 handoff
    /// (`observations.json`). The handoff is still-frame, not a per-frame
    /// time series; the same observation is inherited by every frame below.
    U3StillFrame,
    /// This frame carries a real per-frame observation from the U3 adjacent-
    /// frame sequence (`sequence/observations.json`): faces and person/skin/
    /// sky matte rasters aligned by presentation microsecond.
    U3Sequence,
    /// A sample was referenced but the handoff supplied no observation for it.
    Fallback,
}

/// A detected face inside one frame's observation.
///
/// Coordinates follow the U3 handoff convention: normalized `[x, y, w, h]`,
/// `0..=1`, top-left origin, x right, y down, in the display-oriented raster
/// (EXIF rotation applied before inference). This is the source convention
/// only; the MOV writer maps boxes into normalized coded coordinates.
#[derive(Debug, Clone, PartialEq)]
pub struct FaceObservation {
    pub bbox_xywh: [f32; 4],
    pub confidence: f32,
    /// `[pitch, yaw, roll]` in degrees when the detector supplied a full pose.
    pub pose_deg: Option<[f32; 3]>,
}

/// Mask comparison statistics for one role. The U3 handoff ships IoU / mean
/// statistics only — there is **no** matte bitmap here. Do not synthesise a
/// mask raster from these numbers.
#[derive(Debug, Clone, PartialEq)]
pub struct MaskStat {
    pub role: String,
    pub soft_iou: Option<f64>,
    pub iou32: Option<f64>,
    pub iou128: Option<f64>,
    pub mean_portable: Option<f64>,
    pub nonzero_portable: Option<f64>,
    pub mean_native: Option<f64>,
}

/// One 8-bit gray semantic matte raster: raw row-major bytes with its source
/// geometry. An empty raster means that role was unavailable for the frame;
/// it must not be read as an all-zero matte.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct MatteRaster {
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub bytes: Vec<u8>,
}

impl MatteRaster {
    /// True when the raster carries no matte bytes (role unavailable).
    pub fn is_empty(&self) -> bool {
        self.bytes.is_empty()
    }
}

/// Per-frame semantic observation the person / skin / sky matte and face-info
/// tracks carry.
///
/// Apple Vision uses the visible frame at the presentation timestamp.
/// An explicit U3 sequence takes precedence over the platform default.
#[derive(Debug, Clone, PartialEq)]
pub struct FrameObservation {
    /// Person matte raster. Empty when the role is unavailable for the frame.
    pub person: MatteRaster,
    /// Skin matte raster.
    pub skin: MatteRaster,
    /// Sky matte raster.
    pub sky: MatteRaster,
    pub faces: Vec<FaceObservation>,
    pub mask_stats: Vec<MaskStat>,
    pub source: ObservationSource,
    /// Presentation time of a U3 sequence or Apple video frame in microseconds.
    pub presentation_timestamp_us: Option<i64>,
}

/// Per-role observation availability flags from the handoff (`null` when the
/// role was not assessed for that sample).
#[derive(Debug, Clone, PartialEq, Default)]
pub struct ObservationFlags {
    pub face: Option<bool>,
    pub skin: Option<bool>,
    pub hair: Option<bool>,
    pub sky: Option<bool>,
}

/// One fixed still-frame sample from the U3 handoff.
#[derive(Debug, Clone, PartialEq)]
pub struct U3ObservationSample {
    pub sample_id: String,
    pub role: String,
    pub orientation: u32,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub faces: Vec<FaceObservation>,
    pub face_count: u32,
    pub mask_stats: Vec<MaskStat>,
    pub false_positives: Vec<String>,
    pub flags: ObservationFlags,
}

/// Coordinate-convention and device-validation metadata from the handoff.
#[derive(Debug, Clone, PartialEq)]
pub struct U3CoordinateConventions {
    pub space: String,
    pub box_format: String,
    pub keypoints: String,
    pub pose_deg: String,
    pub masks: String,
    pub rotation: String,
    /// Device-side validation has not been run.
    pub device_validation: bool,
}

/// Parsed U3 handoff (`u3-to-u4/observations.json`).
#[derive(Debug, Clone, PartialEq)]
pub struct U3Handoff {
    pub schema_version: u32,
    pub coordinate: U3CoordinateConventions,
    pub samples: Vec<U3ObservationSample>,
    pub limitations: Vec<String>,
}

fn opt_f64(v: &serde_json::Value) -> Option<f64> {
    v.as_f64()
}

fn norm_f32(v: &serde_json::Value, name: &str) -> Result<f32, String> {
    let f = v
        .as_f64()
        .ok_or_else(|| format!("observation field {name} is not a number"))?;
    if !(0.0..=1.0).contains(&f) {
        return Err(format!("observation field {name} out of [0, 1]: {f}"));
    }
    Ok(f as f32)
}

fn parse_face(v: &serde_json::Value) -> Result<FaceObservation, String> {
    let bbox = v
        .get("bbox_xywh")
        .and_then(|b| b.as_array())
        .ok_or_else(|| "face missing bbox_xywh".to_string())?;
    if bbox.len() != 4 {
        return Err("face bbox_xywh must have 4 values".to_string());
    }
    let x = norm_f32(&bbox[0], "x")?;
    let y = norm_f32(&bbox[1], "y")?;
    let w = norm_f32(&bbox[2], "width")?;
    let h = norm_f32(&bbox[3], "height")?;
    let confidence = norm_f32(
        v.get("confidence").unwrap_or(&serde_json::Value::Null),
        "confidence",
    )?;
    let pose = v
        .get("pose_deg")
        .and_then(|p| p.as_array())
        .ok_or_else(|| "face missing pose_deg".to_string())?;
    if pose.len() != 3 {
        return Err("face pose_deg must have 3 values".to_string());
    }
    let mut pose_deg = [0.0f32; 3];
    for (i, p) in pose.iter().enumerate() {
        pose_deg[i] =
            p.as_f64()
                .ok_or_else(|| "face pose_deg is not a number".to_string())? as f32;
    }
    Ok(FaceObservation {
        bbox_xywh: [x, y, w, h],
        confidence,
        pose_deg: Some(pose_deg),
    })
}

fn parse_mask_stat(v: &serde_json::Value) -> Result<MaskStat, String> {
    let role = v
        .get("role")
        .and_then(|r| r.as_str())
        .ok_or_else(|| "mask stat missing role".to_string())?
        .to_string();
    Ok(MaskStat {
        role,
        soft_iou: opt_f64(v.get("soft_iou").unwrap_or(&serde_json::Value::Null)),
        iou32: opt_f64(v.get("iou32").unwrap_or(&serde_json::Value::Null)),
        iou128: opt_f64(v.get("iou128").unwrap_or(&serde_json::Value::Null)),
        mean_portable: opt_f64(v.get("mean_portable").unwrap_or(&serde_json::Value::Null)),
        nonzero_portable: opt_f64(
            v.get("nonzero_portable")
                .unwrap_or(&serde_json::Value::Null),
        ),
        mean_native: opt_f64(v.get("mean_native").unwrap_or(&serde_json::Value::Null)),
    })
}

fn parse_flags(v: &serde_json::Value) -> ObservationFlags {
    let flag = |key: &str| v.get(key).and_then(|f| f.as_bool());
    ObservationFlags {
        face: flag("face"),
        skin: flag("skin"),
        hair: flag("hair"),
        sky: flag("sky"),
    }
}

fn parse_sample(v: &serde_json::Value) -> Result<U3ObservationSample, String> {
    let sample_id = v
        .get("sample_id")
        .and_then(|s| s.as_str())
        .ok_or_else(|| "sample missing sample_id".to_string())?
        .to_string();
    let role = v
        .get("role")
        .and_then(|r| r.as_str())
        .unwrap_or("")
        .to_string();
    let orientation = v.get("orientation").and_then(|o| o.as_u64()).unwrap_or(1) as u32;
    let width = v.get("width").and_then(|w| w.as_u64()).map(|w| w as u32);
    let height = v.get("height").and_then(|h| h.as_u64()).map(|h| h as u32);
    let faces: Vec<FaceObservation> = v
        .get("faces")
        .and_then(|f| f.as_array())
        .ok_or_else(|| format!("sample {sample_id} missing faces"))?
        .iter()
        .map(parse_face)
        .collect::<Result<_, _>>()?;
    let face_count = v
        .get("face_count")
        .and_then(|c| c.as_u64())
        .unwrap_or(faces.len() as u64) as u32;
    let mask_stats: Vec<MaskStat> = v
        .get("masks")
        .and_then(|m| m.as_array())
        .map(|a| a.iter().map(parse_mask_stat).collect::<Result<_, _>>())
        .transpose()?
        .unwrap_or_default();
    let false_positives: Vec<String> = v
        .get("false_positives")
        .and_then(|f| f.as_array())
        .map(|a| {
            a.iter()
                .filter_map(|p| p.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default();
    let flags = v.get("observations").map(parse_flags).unwrap_or_default();
    Ok(U3ObservationSample {
        sample_id,
        role,
        orientation,
        width,
        height,
        faces,
        face_count,
        mask_stats,
        false_positives,
        flags,
    })
}

/// Parse the U3 handoff JSON. Validates face boxes / confidence stay in the
/// normalized convention and preserves the device-validation flag and
/// limitations verbatim.
pub fn parse_u3_handoff(json: &[u8]) -> Result<U3Handoff, String> {
    let value: serde_json::Value =
        serde_json::from_slice(json).map_err(|e| format!("invalid U3 handoff JSON: {e}"))?;
    let conventions = value
        .get("coordinate_conventions")
        .ok_or_else(|| "handoff missing coordinate_conventions".to_string())?;
    let coordinate = U3CoordinateConventions {
        space: conventions
            .get("space")
            .and_then(|s| s.as_str())
            .unwrap_or("")
            .to_string(),
        box_format: conventions
            .get("box")
            .and_then(|s| s.as_str())
            .unwrap_or("")
            .to_string(),
        keypoints: conventions
            .get("keypoints")
            .and_then(|s| s.as_str())
            .unwrap_or("")
            .to_string(),
        pose_deg: conventions
            .get("pose_deg")
            .and_then(|s| s.as_str())
            .unwrap_or("")
            .to_string(),
        masks: conventions
            .get("masks")
            .and_then(|s| s.as_str())
            .unwrap_or("")
            .to_string(),
        rotation: conventions
            .get("rotation")
            .and_then(|s| s.as_str())
            .unwrap_or("")
            .to_string(),
        device_validation: conventions
            .get("device_validation")
            .and_then(|d| d.as_bool())
            .unwrap_or(false),
    };
    let samples: Vec<U3ObservationSample> = value
        .get("samples")
        .and_then(|s| s.as_array())
        .ok_or_else(|| "handoff missing samples".to_string())?
        .iter()
        .map(parse_sample)
        .collect::<Result<_, _>>()?;
    let limitations: Vec<String> = value
        .get("limitations")
        .and_then(|l| l.as_array())
        .map(|a| {
            a.iter()
                .filter_map(|p| p.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default();
    Ok(U3Handoff {
        schema_version: value
            .get("schema_version")
            .and_then(|s| s.as_u64())
            .unwrap_or(1) as u32,
        coordinate,
        samples,
        limitations,
    })
}

/// Look up a handoff sample by id.
pub fn sample_by_id<'a>(
    handoff: &'a U3Handoff,
    sample_id: &str,
) -> Option<&'a U3ObservationSample> {
    handoff.samples.iter().find(|s| s.sample_id == sample_id)
}

/// Build a per-frame observation from one handoff sample. The handoff is a
/// still-frame record, so every frame inherits the same observation; the
/// source tag keeps this explicit.
fn empty_observation(source: ObservationSource) -> FrameObservation {
    FrameObservation {
        person: MatteRaster::default(),
        skin: MatteRaster::default(),
        sky: MatteRaster::default(),
        faces: Vec::new(),
        mask_stats: Vec::new(),
        source,
        presentation_timestamp_us: None,
    }
}

fn frame_from_sample(sample: &U3ObservationSample) -> FrameObservation {
    FrameObservation {
        person: MatteRaster::default(),
        skin: MatteRaster::default(),
        sky: MatteRaster::default(),
        faces: sample.faces.clone(),
        mask_stats: sample.mask_stats.clone(),
        source: ObservationSource::U3StillFrame,
        presentation_timestamp_us: None,
    }
}

/// Build the observation set for a video track of `count` frames.
///
/// * `sample_id = None`: fixed synthetic placeholder (`FixedSynthetic`).
/// * `sample_id` matches a handoff sample: that still-frame observation is
///   inherited by every frame (`U3StillFrame`).
/// * `sample_id` set but absent from the handoff: empty fallback frames
///   (`Fallback`), distinct from the placeholder.
pub fn observations_for_sample(
    handoff: Option<&U3Handoff>,
    sample_id: Option<&str>,
    count: usize,
) -> Vec<FrameObservation> {
    match (handoff, sample_id) {
        (Some(hand), Some(id)) => match sample_by_id(hand, id) {
            Some(sample) => (0..count).map(|_| frame_from_sample(sample)).collect(),
            None => (0..count)
                .map(|_| empty_observation(ObservationSource::Fallback))
                .collect(),
        },
        _ => (0..count)
            .map(|_| empty_observation(ObservationSource::FixedSynthetic))
            .collect(),
    }
}

/// Build the fixed synthetic observation set for `count` frames.
///
/// Each frame carries an empty matte and no face; this is the placeholder
/// the Portable path writes when no U3 observation matches.
pub fn fixed_synthetic_observations(count: usize) -> Vec<FrameObservation> {
    observations_for_sample(None, None, count)
}

/// Environment variable pointing at a U3 adjacent-frame sequence
/// (`sequence/observations.json`). When unset, the Portable path falls back to
/// the fixed synthetic placeholder.
pub const U3_SEQUENCE_ENV: &str = "XDREMUX_U3_SEQUENCE";

/// One semantic matte raster loaded from the U3 sequence handoff.
#[derive(Debug, Clone, PartialEq)]
pub struct SequenceMatte {
    pub role: String,
    pub encoding: String,
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub sha256: String,
    pub bytes: Vec<u8>,
}

/// One adjacent-frame observation from the U3 sequence handoff.
#[derive(Debug, Clone, PartialEq)]
pub struct SequenceFrame {
    pub presentation_timestamp_us: i64,
    pub duration_us: Option<i64>,
    pub orientation: u32,
    pub width: u32,
    pub height: u32,
    pub faces: Vec<FaceObservation>,
    pub mattes: Vec<SequenceMatte>,
}

/// Parsed U3 adjacent-frame sequence (`sequence/observations.json`).
#[derive(Debug, Clone, PartialEq)]
pub struct U3Sequence {
    pub schema_version: u32,
    pub source_kind: String,
    pub source_notes: String,
    pub frames: Vec<SequenceFrame>,
}

fn parse_sequence_face(v: &serde_json::Value) -> Result<FaceObservation, String> {
    let bbox = v
        .get("bbox_xywh")
        .and_then(|b| b.as_array())
        .ok_or_else(|| "face missing bbox_xywh".to_string())?;
    if bbox.len() != 4 {
        return Err("face bbox_xywh must have 4 values".to_string());
    }
    let x = norm_f32(&bbox[0], "x")?;
    let y = norm_f32(&bbox[1], "y")?;
    let w = norm_f32(&bbox[2], "width")?;
    let h = norm_f32(&bbox[3], "height")?;
    let confidence = norm_f32(
        v.get("confidence").unwrap_or(&serde_json::Value::Null),
        "confidence",
    )?;
    let pose = match v.get("pose_deg") {
        Some(serde_json::Value::Array(pose)) => {
            if pose.len() != 3 {
                return Err("face pose_deg must have 3 values".to_string());
            }
            let mut pose_deg = [0.0f32; 3];
            for (i, p) in pose.iter().enumerate() {
                pose_deg[i] = p
                    .as_f64()
                    .ok_or_else(|| "face pose_deg is not a number".to_string())?
                    as f32;
            }
            Some(pose_deg)
        }
        _ => None,
    };
    Ok(FaceObservation {
        bbox_xywh: [x, y, w, h],
        confidence,
        pose_deg: pose,
    })
}

fn parse_sequence_mattes(
    frame: &serde_json::Value,
    base_dir: &Path,
    idx: usize,
) -> Result<Vec<SequenceMatte>, String> {
    let Some(mattes) = frame.get("mattes").and_then(|m| m.as_object()) else {
        return Ok(Vec::new());
    };
    let mut out = Vec::with_capacity(mattes.len());
    for (role, desc) in mattes {
        let encoding = desc
            .get("encoding")
            .and_then(|e| e.as_str())
            .ok_or_else(|| format!("frame {idx} matte {role} missing encoding"))?;
        if encoding != "u8-gray" {
            return Err(format!(
                "frame {idx} matte {role} unsupported encoding {encoding}"
            ));
        }
        let width = desc
            .get("width")
            .and_then(|w| w.as_u64())
            .ok_or_else(|| format!("frame {idx} matte {role} missing width"))?
            as u32;
        let height = desc
            .get("height")
            .and_then(|h| h.as_u64())
            .ok_or_else(|| format!("frame {idx} matte {role} missing height"))?
            as u32;
        let stride = desc
            .get("stride")
            .and_then(|s| s.as_u64())
            .ok_or_else(|| format!("frame {idx} matte {role} missing stride"))?
            as u32;
        if stride != width {
            return Err(format!(
                "frame {idx} matte {role} stride {stride} != width {width}"
            ));
        }
        if width == 0 || height == 0 {
            return Err(format!("frame {idx} matte {role} has zero size"));
        }
        let sha256 = desc
            .get("sha256")
            .and_then(|s| s.as_str())
            .ok_or_else(|| format!("frame {idx} matte {role} missing sha256"))?
            .to_lowercase();
        let file = desc
            .get("file")
            .and_then(|f| f.as_str())
            .ok_or_else(|| format!("frame {idx} matte {role} missing file"))?;
        let bytes = std::fs::read(base_dir.join(file))
            .map_err(|e| format!("frame {idx} matte {role} read {file}: {e}"))?;
        let expected = (width as usize)
            .checked_mul(height as usize)
            .ok_or_else(|| format!("frame {idx} matte {role} geometry overflow"))?;
        if bytes.len() != expected {
            return Err(format!(
                "frame {idx} matte {role} size {} != width*height {expected}",
                bytes.len()
            ));
        }
        let actual_hex = format!("{:x}", Sha256::digest(&bytes));
        if actual_hex != sha256 {
            return Err(format!("frame {idx} matte {role} sha256 mismatch"));
        }
        out.push(SequenceMatte {
            role: role.clone(),
            encoding: encoding.to_string(),
            width,
            height,
            stride,
            sha256,
            bytes,
        });
    }
    Ok(out)
}

/// Parse a U3 adjacent-frame sequence JSON. Sidecar matte files are resolved
/// relative to `base_dir`; SHA-256, dimensions, stride and byte length are
/// validated. All failures surface as `Err` — the parser never panics on bad
/// input.
pub fn parse_u3_sequence(json: &[u8], base_dir: &Path) -> Result<U3Sequence, String> {
    let value: serde_json::Value =
        serde_json::from_slice(json).map_err(|e| format!("invalid U3 sequence JSON: {e}"))?;
    let schema_version = value
        .get("schema_version")
        .and_then(|s| s.as_u64())
        .unwrap_or(2) as u32;
    let source = value.get("source");
    let source_kind = source
        .and_then(|s| s.get("kind"))
        .and_then(|k| k.as_str())
        .unwrap_or("")
        .to_string();
    let source_notes = source
        .and_then(|s| s.get("notes"))
        .and_then(|n| n.as_str())
        .unwrap_or("")
        .to_string();
    let frames = value
        .get("frames")
        .and_then(|f| f.as_array())
        .ok_or_else(|| "sequence missing frames".to_string())?;
    let mut out = Vec::with_capacity(frames.len());
    for (idx, frame) in frames.iter().enumerate() {
        let presentation_timestamp_us = frame
            .get("presentation_timestamp_us")
            .and_then(|t| t.as_i64())
            .ok_or_else(|| format!("frame {idx} missing presentation_timestamp_us"))?;
        let duration_us = frame.get("duration_us").and_then(|d| d.as_i64());
        let orientation = frame
            .get("orientation")
            .and_then(|o| o.as_u64())
            .unwrap_or(1) as u32;
        let width = frame
            .get("width")
            .and_then(|w| w.as_u64())
            .ok_or_else(|| format!("frame {idx} missing width"))? as u32;
        let height = frame
            .get("height")
            .and_then(|h| h.as_u64())
            .ok_or_else(|| format!("frame {idx} missing height"))? as u32;
        let faces = frame
            .get("faces")
            .and_then(|f| f.as_array())
            .ok_or_else(|| format!("frame {idx} missing faces"))?
            .iter()
            .map(parse_sequence_face)
            .collect::<Result<_, _>>()?;
        let mattes = parse_sequence_mattes(frame, base_dir, idx)?;
        out.push(SequenceFrame {
            presentation_timestamp_us,
            duration_us,
            orientation,
            width,
            height,
            faces,
            mattes,
        });
    }
    for pair in out.windows(2) {
        if pair[1].presentation_timestamp_us <= pair[0].presentation_timestamp_us {
            return Err(format!(
                "sequence timestamps must be strictly increasing: {} <= {}",
                pair[1].presentation_timestamp_us, pair[0].presentation_timestamp_us
            ));
        }
    }
    Ok(U3Sequence {
        schema_version,
        source_kind,
        source_notes,
        frames: out,
    })
}

fn sequence_matte<'a>(mattes: &'a [SequenceMatte], role: &str) -> Option<&'a SequenceMatte> {
    mattes.iter().find(|m| m.role == role)
}

fn raster_from(m: Option<&SequenceMatte>) -> MatteRaster {
    let Some(m) = m else {
        return MatteRaster::default();
    };
    // An all-zero raster means the role covers nothing on this frame (the
    // subject left); treat it as an unavailable empty matte rather than a
    // zero-filled bitmap.
    if m.bytes.iter().all(|&b| b == 0) {
        return MatteRaster::default();
    }
    MatteRaster {
        width: m.width,
        height: m.height,
        stride: m.stride,
        bytes: m.bytes.clone(),
    }
}

/// Map a U3 sequence frame onto a per-frame [`FrameObservation`].
fn frame_observation_from_sequence(frame: &SequenceFrame) -> FrameObservation {
    FrameObservation {
        person: raster_from(sequence_matte(&frame.mattes, "person")),
        skin: raster_from(sequence_matte(&frame.mattes, "skin")),
        sky: raster_from(sequence_matte(&frame.mattes, "sky")),
        faces: frame.faces.clone(),
        mask_stats: Vec::new(),
        source: ObservationSource::U3Sequence,
        presentation_timestamp_us: Some(frame.presentation_timestamp_us),
    }
}

/// Only an explicitly selected sequence supplies per-frame observations.
fn load_sequence() -> Result<Option<U3Sequence>, String> {
    let Ok(path) = std::env::var(U3_SEQUENCE_ENV) else {
        return Ok(None);
    };
    if path.is_empty() {
        return Ok(None);
    }
    let json = std::fs::read(&path).map_err(|e| format!("read U3 sequence {path}: {e}"))?;
    let base = Path::new(&path)
        .parent()
        .ok_or_else(|| format!("sequence path {path} has no parent"))?;
    parse_u3_sequence(&json, base).map(Some)
}

/// Map a parsed U3 sequence onto per-frame observations in presentation order.
pub fn sequence_observations(sequence: &U3Sequence) -> Vec<FrameObservation> {
    sequence
        .frames
        .iter()
        .map(frame_observation_from_sequence)
        .collect()
}

/// True when the still declares Photographic Styles (the case Photos
/// routes through the styled Live Photo pipeline).
pub fn still_has_styles(still_heic: &[u8]) -> bool {
    crate::isobmff::parse_source_meta(still_heic)
        .map(|meta| find_item(&meta, STYLES_URI).is_some())
        .unwrap_or(false)
}

/// Read the Styles (and optional texture) plist of a converted still.
pub fn read_still_styles(still_heic: &[u8]) -> Option<StillStyles> {
    let meta = crate::isobmff::parse_source_meta(still_heic).ok()?;
    let payload = item_payload_bytes(still_heic, &meta, find_item(&meta, STYLES_URI)?)?;
    let dict = parse_bplist_dict(&payload)?;
    let tone_curve = match lookup(&dict, "3")? {
        PlistValue::Data(d) => d.clone(),
        _ => return None,
    };
    let baseline_exposure = lookup(&dict, "4")?.as_f64()?;
    let key5 = lookup(&dict, "5")
        .and_then(PlistValue::as_f64)
        .unwrap_or(0.0)
        .max(0.0) as u64;
    let h = lookup(&dict, "h")
        .and_then(PlistValue::as_f64)
        .unwrap_or(0.0);
    let texture =
        find_item(&meta, TEXTURE_STYLES_URI).and_then(|id| read_texture(still_heic, &meta, id));
    if !baseline_exposure.is_finite() || baseline_exposure <= 0.0 {
        return None;
    }
    Some(StillStyles {
        tone_curve,
        baseline_exposure,
        key5,
        h: h / 4.0,
        texture,
    })
}

fn read_texture(
    still_heic: &[u8],
    meta: &crate::isobmff::ParsedMeta,
    id: u32,
) -> Option<StillTexture> {
    item_payload_bytes(still_heic, meta, id)
        .and_then(|p| parse_bplist_dict(&p))
        .map(|t| {
            let text = |k: &str, default: &str| match lookup(&t, k) {
                Some(PlistValue::Str(s)) => s.clone(),
                _ => default.to_string(),
            };
            StillTexture {
                preset: text("Preset", "Standard"),
                port_type: text("PortType", "PortTypeBack"),
                hardware_model: text("HardwareModel", ""),
                people_data_version: lookup(&t, "TextureStylePeopleDataVersion")
                    .and_then(PlistValue::as_f64)
                    .unwrap_or(3.0) as u64,
            }
        })
}

#[derive(Debug, Clone, PartialEq)]
enum PlistValue {
    Bool(bool),
    Int(i64),
    Real(f64),
    Data(Vec<u8>),
    Str(String),
    Other,
}

impl PlistValue {
    fn as_f64(&self) -> Option<f64> {
        match self {
            PlistValue::Int(v) => Some(*v as f64),
            PlistValue::Real(v) => Some(*v),
            PlistValue::Bool(v) => Some(*v as u8 as f64),
            _ => None,
        }
    }
}

fn lookup<'a>(dict: &'a [(String, PlistValue)], key: &str) -> Option<&'a PlistValue> {
    dict.iter().find(|(k, _)| k == key).map(|(_, v)| v)
}

/// Minimal binary plist reader: the top-level dictionary's scalar values.
/// Nested containers come back as [`PlistValue::Other`].
fn parse_bplist_dict(buf: &[u8]) -> Option<Vec<(String, PlistValue)>> {
    if buf.len() < 40 || &buf[..8] != b"bplist00" {
        return None;
    }
    let trailer = &buf[buf.len() - 32..];
    let offset_size = trailer[6] as usize;
    let ref_size = trailer[7] as usize;
    let num_objects = be(&trailer[8..16]);
    let top = be(&trailer[16..24]);
    let table = be(&trailer[24..32]);
    if offset_size == 0 || ref_size == 0 || top >= num_objects {
        return None;
    }
    let object_offset = |index: usize| -> Option<usize> {
        let start = table.checked_add(index.checked_mul(offset_size)?)?;
        Some(be(buf.get(start..start + offset_size)?))
    };
    // Length of a container/data object: inline nibble or a following int.
    let length = |off: usize| -> Option<(usize, usize)> {
        let nibble = (buf[off] & 0x0f) as usize;
        if nibble < 15 {
            return Some((nibble, off + 1));
        }
        let marker = *buf.get(off + 1)?;
        if marker >> 4 != 1 {
            return None;
        }
        let n = 1usize << (marker & 0x0f);
        Some((be(buf.get(off + 2..off + 2 + n)?), off + 2 + n))
    };
    let scalar = |index: usize| -> Option<PlistValue> {
        let off = object_offset(index)?;
        let marker = *buf.get(off)?;
        Some(match marker >> 4 {
            0x0 if marker == 0x08 => PlistValue::Bool(false),
            0x0 if marker == 0x09 => PlistValue::Bool(true),
            0x1 => {
                let n = 1usize << (marker & 0x0f);
                let bytes = buf.get(off + 1..off + 1 + n)?;
                PlistValue::Int(be(bytes) as i64)
            }
            0x2 => match marker & 0x0f {
                2 => PlistValue::Real(f32::from_be_bytes(
                    buf.get(off + 1..off + 5)?.try_into().ok()?,
                ) as f64),
                3 => PlistValue::Real(f64::from_be_bytes(
                    buf.get(off + 1..off + 9)?.try_into().ok()?,
                )),
                _ => PlistValue::Other,
            },
            0x4 => {
                let (n, start) = length(off)?;
                PlistValue::Data(buf.get(start..start + n)?.to_vec())
            }
            0x5 => {
                let (n, start) = length(off)?;
                PlistValue::Str(String::from_utf8_lossy(buf.get(start..start + n)?).into_owned())
            }
            0x6 => {
                let (n, start) = length(off)?;
                let units: Vec<u16> = buf
                    .get(start..start + 2 * n)?
                    .chunks_exact(2)
                    .map(|c| u16::from_be_bytes([c[0], c[1]]))
                    .collect();
                PlistValue::Str(String::from_utf16_lossy(&units))
            }
            _ => PlistValue::Other,
        })
    };
    let off = object_offset(top)?;
    if *buf.get(off)? >> 4 != 0xd {
        return None;
    }
    let (count, refs) = length(off)?;
    let read_ref = |i: usize| -> Option<usize> {
        let start = refs.checked_add(i.checked_mul(ref_size)?)?;
        Some(be(buf.get(start..start + ref_size)?))
    };
    let mut out = Vec::with_capacity(count);
    for i in 0..count {
        let key = match scalar(read_ref(i)?)? {
            PlistValue::Str(s) => s,
            _ => return None,
        };
        out.push((key, scalar(read_ref(count + i)?)?));
    }
    Some(out)
}

fn be(bytes: &[u8]) -> usize {
    bytes.iter().fold(0usize, |v, b| {
        v.saturating_mul(256).saturating_add(*b as usize)
    })
}

// ---------------------------------------------------------------------------
// Movie side
// ---------------------------------------------------------------------------

/// The main video track facts the companion tracks copy.
struct VideoTrack {
    id: u32,
    matrix: [u8; 36],
    /// Track duration in the movie timescale.
    duration: u64,
    coded_width: u32,
    coded_height: u32,
    crop: DisplayCrop,
    media_timescale: u32,
    /// Presentation-order sample durations in the media timescale.
    durations: Vec<u32>,
    /// Movie time of the first frame (leading empty edits).
    start: u64,
    /// Offset from the leading edit to the first frame, in media ticks.
    first_frame_offset: u32,
}

impl VideoTrack {
    /// Quarter turns (CW) the track matrix applies to coded frames.
    fn display_cw_quarter_turns(&self) -> u32 {
        matrix_orientation(&self.matrix).0
    }

    fn display_mirrored(&self) -> bool {
        matrix_orientation(&self.matrix).1
    }

    fn display_dimensions(&self) -> (u32, u32) {
        if self.display_cw_quarter_turns() % 2 == 1 {
            (self.crop.height, self.crop.width)
        } else {
            (self.crop.width, self.crop.height)
        }
    }

    /// Use the clock that will actually be written. Apple decoding can
    /// replace the source timing with the visible frame times from AVFoundation.
    fn presentation_times_us(&self, movie_scale: u32) -> Result<Vec<i64>, String> {
        let media = i128::from(self.media_timescale);
        let movie = i128::from(movie_scale);
        let mut tick = i128::from(self.first_frame_offset);
        self.durations
            .iter()
            .map(|&duration| {
                let time = i128::from(self.start) * media + tick * movie;
                tick += i128::from(duration);
                round_ratio_to_i64(time * 1_000_000, media * movie)
            })
            .collect()
    }

    fn end_us(&self, movie_scale: u32) -> Result<i64, String> {
        round_ratio_to_i64(
            i128::from(self.duration) * 1_000_000,
            i128::from(movie_scale),
        )
    }

    /// Find the frame on screen at the marker, in presentation order.
    fn poster_index(
        &self,
        movie_scale: u32,
        pts_us: &[i64],
        poster_us: Option<i64>,
    ) -> Option<usize> {
        let poster = poster_us?;
        if poster < *pts_us.first()? || poster >= self.end_us(movie_scale).ok()? {
            return None;
        }
        let next = pts_us.partition_point(|&pts| pts <= poster);
        if next < pts_us.len() && pts_us[next - 1] != poster {
            // write_live_photo_movie places the marker via an edit rounded to
            // movie ticks. A frame starting at 1364511 µs can therefore have
            // a 1364500 µs marker. Match that exact edit, not a time window.
            let media_tick = i128::from(self.first_frame_offset)
                + self.durations[..next]
                    .iter()
                    .map(|&d| i128::from(d))
                    .sum::<i128>();
            let scale = i128::from(movie_scale);
            let movie_tick = i128::from(self.start)
                + i128::from(
                    round_ratio_to_i64(media_tick * scale, i128::from(self.media_timescale))
                        .ok()?,
                );
            if round_ratio_to_i64(movie_tick * 1_000_000, scale).ok()? == poster {
                return Some(next);
            }
        }
        Some(next - 1)
    }

    /// A video-map track inherits the movie matrix. Its samples and the
    /// live-photo-info rectangles must therefore be in coded coordinates.
    fn coded_face(&self, [x, y, w, h]: [f32; 4]) -> [f32; 4] {
        let x = if self.display_mirrored() {
            1.0 - x - w
        } else {
            x
        };
        let [u, v, du, dv] = match self.display_cw_quarter_turns() {
            1 => [y, 1.0 - x - w, h, w],
            2 => [1.0 - x - w, 1.0 - y - h, w, h],
            3 => [1.0 - y - h, x, h, w],
            _ => [x, y, w, h],
        };
        let c = self.crop;
        let cw = self.coded_width as f32;
        let ch = self.coded_height as f32;
        [
            (c.left as f32 + u.max(0.0) * c.width as f32) / cw,
            (c.top as f32 + v.max(0.0) * c.height as f32) / ch,
            du * c.width as f32 / cw,
            dv * c.height as f32 / ch,
        ]
    }

    /// Sample at output pixel centers. Pixels outside the clean aperture
    /// remain zero. The handoff is already upright, including EXIF rotation.
    fn coded_matte(&self, raster: &MatteRaster, width: u32, height: u32) -> Vec<u8> {
        let mut pixels = vec![0; (width * height) as usize];
        let (turns, mirrored) = matrix_orientation(&self.matrix);
        let crop = self.crop;
        for y in 0..height {
            let v = ((y as f64 + 0.5) * self.coded_height as f64 / height as f64 - crop.top as f64)
                / crop.height as f64;
            if !(0.0..1.0).contains(&v) {
                continue;
            }
            for x in 0..width {
                let u = ((x as f64 + 0.5) * self.coded_width as f64 / width as f64
                    - crop.left as f64)
                    / crop.width as f64;
                if !(0.0..1.0).contains(&u) {
                    continue;
                }
                let (sx, sy) = match turns {
                    1 => (1.0 - v, u),
                    2 => (1.0 - u, 1.0 - v),
                    3 => (v, 1.0 - u),
                    _ => (u, v),
                };
                let sx = if mirrored { 1.0 - sx } else { sx };
                let col = ((sx * raster.width as f64) as u32).min(raster.width - 1);
                let row = ((sy * raster.height as f64) as u32).min(raster.height - 1);
                pixels[(y * width + x) as usize] =
                    raster.bytes[(row * raster.stride + col) as usize];
            }
        }
        pixels
    }

    fn observations(
        &self,
        movie_scale: u32,
        sequence: &U3Sequence,
    ) -> Result<Vec<FrameObservation>, String> {
        let times = self.presentation_times_us(movie_scale)?;
        if sequence.frames.len() != times.len() {
            return Err(format!(
                "U3 sequence frames {} != video frames {}",
                sequence.frames.len(),
                times.len()
            ));
        }
        let (w, h) = self.display_dimensions();
        // Both inputs are in presentation order. Require a one-to-one PTS
        // match, allowing a microsecond for independent timestamp rounding.
        times
            .iter()
            .zip(&sequence.frames)
            .enumerate()
            .map(|(i, (&pts, frame))| {
                if pts.abs_diff(frame.presentation_timestamp_us) > 1 {
                    return Err(format!(
                        "U3 frame {i} PTS {} us does not match video {pts} us",
                        frame.presentation_timestamp_us
                    ));
                }
                // Only adjacent PTS constrain a supplied duration. The
                // final observation has no successor and may be held to track end.
                if let (Some(&next), Some(duration)) = (times.get(i + 1), frame.duration_us) {
                    if duration.abs_diff(next - pts) > 1 {
                        return Err(format!(
                            "U3 frame {i} duration {duration} us does not match video {} us",
                            next - pts
                        ));
                    }
                }
                if frame.orientation != 1 {
                    return Err(format!(
                        "U3 frame {i} orientation {} must be upright before mapping",
                        frame.orientation
                    ));
                }
                let aspect_error = (u64::from(frame.width) * u64::from(h))
                    .abs_diff(u64::from(frame.height) * u64::from(w));
                if frame.width == 0 || frame.height == 0 || aspect_error > u64::from(w.max(h)) {
                    return Err(format!(
                        "U3 frame {i} display {}x{} does not match video {w}x{h}",
                        frame.width, frame.height
                    ));
                }
                let mut obs = frame_observation_from_sequence(frame);
                for face in &mut obs.faces {
                    face.bbox_xywh = self.coded_face(face.bbox_xywh);
                }
                Ok(obs)
            })
            .collect()
    }

    fn media_duration(&self) -> u64 {
        self.durations.iter().map(|&d| d as u64).sum()
    }
}

/// Clockwise quarter turns followed by a horizontal reflection in display space.
fn matrix_orientation(matrix: &[u8; 36]) -> (u32, bool) {
    let fixed = |i: usize| i32::from_be_bytes(matrix[i * 4..i * 4 + 4].try_into().unwrap());
    match (
        fixed(0).signum(),
        fixed(1).signum(),
        fixed(3).signum(),
        fixed(4).signum(),
    ) {
        (0, 1, -1, 0) => (1, false),
        (-1, 0, 0, -1) => (2, false),
        (0, -1, 1, 0) => (3, false),
        (-1, 0, 0, 1) => (0, true),
        (0, 1, 1, 0) => (1, true),
        (1, 0, 0, -1) => (2, true),
        (0, -1, -1, 0) => (3, true),
        _ => (0, false),
    }
}

fn find_video_trak(moov: &[u8]) -> Result<MovBox, String> {
    let root = MovBox {
        offset: 0,
        size: moov.len(),
        kind: *b"moov",
        header_size: 8,
    };
    scan_boxes(moov, root.payload_offset(), root.end())?
        .into_iter()
        .find(|b| {
            &b.kind == b"trak"
                && handler_type(moov, b)
                    .map(|h| &h == b"vide")
                    .unwrap_or(false)
        })
        .ok_or_else(|| "movie has no video track".to_string())
}

/// Read the clean aperture from the first visual sample entry. The
/// horizontal and vertical offsets are signed distances from the center.
fn video_crop(moov: &[u8], stsd: &MovBox, width: u32, height: u32) -> Result<DisplayCrop, String> {
    let entry = stsd.payload_offset() + 8;
    let end = entry + u32::from_be_bytes(moov[entry..entry + 4].try_into().unwrap()) as usize;
    if end > stsd.end() {
        return Err("truncated video sample entry".into());
    }
    let full = DisplayCrop {
        left: 0,
        top: 0,
        width,
        height,
    };
    if end <= entry + 86 {
        return Ok(full);
    }
    let extensions = entry + 86;
    // QuickTime image descriptions can terminate their extensions with
    // a zero word. An ordinary BMFF extension can also end in zero bytes.
    let boxes = match scan_boxes(moov, extensions, end) {
        Err(_) if moov[extensions..end].ends_with(&[0; 4]) => {
            scan_boxes(moov, extensions, end - 4)?
        }
        result => result?,
    };
    let Some(clap) = boxes.into_iter().find(|b| &b.kind == b"clap") else {
        return Ok(full);
    };
    let data = &moov[clap.payload_offset()..clap.end()];
    if data.len() != 32 {
        return Err("invalid video clean aperture".into());
    }
    let value = |at: usize| {
        let num = i32::from_be_bytes(data[at..at + 4].try_into().unwrap());
        let den = u32::from_be_bytes(data[at + 4..at + 8].try_into().unwrap());
        f64::from(num) / f64::from(den)
    };
    let axis = |extent: u32, size: f64, offset: f64| -> Result<(u32, u32), String> {
        let origin = ((f64::from(extent) - size) * 0.5 + offset).round();
        let size = size.round();
        if !(origin >= 0.0 && size >= 1.0 && origin + size <= f64::from(extent)) {
            return Err("invalid video clean aperture bounds".into());
        }
        Ok((origin as u32, size as u32))
    };
    let (left, width) = axis(width, value(0), value(16))?;
    let (top, height) = axis(height, value(8), value(24))?;
    Ok(DisplayCrop {
        left,
        top,
        width,
        height,
    })
}

fn video_track(moov: &[u8], movie_scale: u32) -> Result<VideoTrack, String> {
    let track = find_video_trak(moov)?;
    let id = track_id(moov, &track)?;
    let tkhd = direct_child(moov, &track, b"tkhd")?;
    let version = moov[tkhd.payload_offset()];
    let (duration, matrix_at) = if version == 1 {
        let at = tkhd.payload_offset() + 28;
        (
            u64::from_be_bytes(moov[at..at + 8].try_into().unwrap()),
            tkhd.payload_offset() + 52,
        )
    } else {
        let at = tkhd.payload_offset() + 20;
        (
            u32::from_be_bytes(moov[at..at + 4].try_into().unwrap()) as u64,
            tkhd.payload_offset() + 40,
        )
    };
    if matrix_at + 36 > tkhd.end() {
        return Err("truncated video tkhd".into());
    }
    let matrix: [u8; 36] = moov[matrix_at..matrix_at + 36].try_into().unwrap();

    let mdia = direct_child(moov, &track, b"mdia")?;
    let minf = direct_child(moov, &mdia, b"minf")?;
    let stbl = direct_child(moov, &minf, b"stbl")?;
    let stsd = direct_child(moov, &stbl, b"stsd")?;
    let entry = stsd.payload_offset() + 8;
    if entry + 36 > stsd.end() {
        return Err("truncated video sample description".into());
    }
    let coded_width = u16::from_be_bytes(moov[entry + 32..entry + 34].try_into().unwrap()) as u32;
    let coded_height = u16::from_be_bytes(moov[entry + 34..entry + 36].try_into().unwrap()) as u32;
    if coded_width == 0 || coded_height == 0 {
        return Err("video sample description has zero extent".into());
    }

    let source_scale = mdhd_timescale(moov, &track)?;
    let edits = parse_edit_list(moov, &track)?;
    // A speed-up can squeeze distinct frames into one source tick or
    // round the last frame onto the edit end. Map directly to microseconds
    // for accelerated tracks, retaining finer source clocks.
    let media_timescale = if edits.iter().any(|e| e.media_time != -1 && e.rate > 65536) {
        source_scale.max(1_000_000)
    } else {
        source_scale
    };
    let mut pts = sample_pts_units(moov, &track)?;
    pts.sort_unstable();
    let movie_ts = i128::from(movie_scale);
    let source_ts = i128::from(source_scale);
    let media_ts = i128::from(media_timescale);
    let media_ticks = |ticks: u64| round_ratio_to_i64(i128::from(ticks) * media_ts, movie_ts);

    // Preserve leading empty edits in edts. Flatten the remaining edits into
    // presentation order so the metadata excludes video preroll and tail cuts.
    let mut start = 0;
    if !edits.is_empty() {
        let mut cursor = 0;
        let mut visible = Vec::new();
        for edit in edits {
            if edit.media_time == -1 {
                if cursor == start {
                    start += edit.segment_duration;
                }
            } else {
                let rate = i128::from(edit.rate);
                if rate <= 0 {
                    return Err("unsupported video edit-list playback rate".into());
                }
                // Compare source PTS with the exact edit end, then round
                // the movie position once, in the metadata track's clock.
                let width = i128::from(edit.segment_duration) * source_ts * rate;
                let offset = i128::from(cursor - start) * source_ts * rate;
                for &time in &pts {
                    let delta = (i128::from(time) - i128::from(edit.media_time)) * movie_ts * 65536;
                    if (0..width).contains(&delta) {
                        visible.push(round_ratio_to_i64(
                            (offset + delta) * media_ts,
                            movie_ts * rate * source_ts,
                        )?);
                    }
                }
            }
            cursor += edit.segment_duration;
        }
        pts = visible;
    }

    let first = *pts.first().ok_or("video edits contain no visible frames")?;
    let first_frame_offset = u32::try_from(first).map_err(|_| "invalid first video PTS")?;
    let end = media_ticks(duration.saturating_sub(start))?;
    let mut durations: Vec<u32> = pts
        .windows(2)
        .map(|w| (w[1] - w[0]).max(1) as u32)
        .collect();
    durations.push((end - pts[pts.len() - 1]).max(1) as u32);

    Ok(VideoTrack {
        id,
        matrix,
        duration,
        coded_width,
        coded_height,
        crop: video_crop(moov, &stsd, coded_width, coded_height)?,
        media_timescale,
        durations,
        start,
        first_frame_offset,
    })
}

/// One companion track: its `trak` minus `stco`, plus its sample bytes.
struct Companion {
    /// Builds the trak once the chunk offset is known.
    build: Box<dyn Fn(u64) -> Vec<u8>>,
    data: Vec<u8>,
}

struct TrackSamples {
    sizes: Vec<u32>,
    data: Vec<u8>,
}

impl TrackSamples {
    fn repeated(sample: &[u8], count: usize) -> Self {
        Self {
            sizes: vec![sample.len() as u32],
            data: sample.repeat(count),
        }
    }

    fn individual(samples: impl IntoIterator<Item = Vec<u8>>) -> Self {
        let mut data = Vec::new();
        let mut sizes = Vec::new();
        for sample in samples {
            sizes.push(sample.len() as u32);
            data.extend(sample);
        }
        Self { sizes, data }
    }
}

#[derive(Clone, Copy)]
struct TrackCommon<'a> {
    id: u32,
    timestamp: u64,
    video: &'a VideoTrack,
}

fn tkhd_box(common: TrackCommon<'_>, flags: u32, width: u32, height: u32) -> Vec<u8> {
    let mut p = Vec::new();
    for v in [
        common.timestamp,
        common.timestamp,
        common.id as u64,
        0,
        common.video.duration,
    ] {
        p.extend_from_slice(&(v as u32).to_be_bytes());
    }
    p.extend_from_slice(&[0u8; 8]);
    p.extend_from_slice(&[0u8; 8]); // layer, alternate group, volume, reserved
    p.extend_from_slice(&common.video.matrix);
    p.extend_from_slice(&(width << 16).to_be_bytes());
    p.extend_from_slice(&(height << 16).to_be_bytes());
    full_box(b"tkhd", 0, flags, &p)
}

fn edts_box(video: &VideoTrack) -> Vec<u8> {
    let mut entries = Vec::new();
    let mut count = 0u32;
    if video.start > 0 {
        entries.extend_from_slice(&(video.start as u32).to_be_bytes());
        entries.extend_from_slice(&(-1i32).to_be_bytes());
        entries.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        count += 1;
    }
    let body = video.duration.saturating_sub(video.start).max(1);
    entries.extend_from_slice(&(body as u32).to_be_bytes());
    entries.extend_from_slice(&0i32.to_be_bytes());
    entries.extend_from_slice(&0x0001_0000u32.to_be_bytes());
    count += 1;
    let mut p = count.to_be_bytes().to_vec();
    p.extend_from_slice(&entries);
    make_box(b"edts", &full_box(b"elst", 0, 0, &p))
}

fn mdhd_box(common: TrackCommon<'_>) -> Vec<u8> {
    let mut p = Vec::new();
    for v in [
        common.timestamp,
        common.timestamp,
        common.video.media_timescale as u64,
        common.video.media_duration(),
    ] {
        p.extend_from_slice(&(v as u32).to_be_bytes());
    }
    p.extend_from_slice(&0x55C4u16.to_be_bytes()); // und
    p.extend_from_slice(&0u16.to_be_bytes());
    full_box(b"mdhd", 0, 0, &p)
}

fn handler_box(component: &[u8; 4], subtype: &[u8; 4], flags: u32, name: &[u8]) -> Vec<u8> {
    let mut p = component.to_vec();
    p.extend_from_slice(subtype);
    p.extend_from_slice(b"appl");
    p.extend_from_slice(&flags.to_be_bytes());
    p.extend_from_slice(&0u32.to_be_bytes());
    p.push(name.len() as u8);
    p.extend_from_slice(name);
    full_box(b"hdlr", 0, 0, &p)
}

fn data_info_boxes() -> Vec<u8> {
    let data_handler = handler_box(b"dhlr", b"alis", 0, b"Core Media Data Handler");
    let mut dref = 1u32.to_be_bytes().to_vec();
    dref.extend_from_slice(&full_box(b"alis", 0, 1, &[]));
    [
        data_handler,
        make_box(b"dinf", &full_box(b"dref", 0, 0, &dref)),
    ]
    .concat()
}

/// Sample table for one chunk holding all samples in presentation order.
fn stbl_box(
    stsd_entry: &[u8],
    durations: &[u32],
    sizes: &[u32],
    first_offset: u32,
    chunk_offset: u64,
) -> Vec<u8> {
    let mut stsd = 1u32.to_be_bytes().to_vec();
    stsd.extend_from_slice(stsd_entry);
    let mut runs: Vec<(u32, u32)> = Vec::new();
    for &d in durations {
        match runs.last_mut() {
            Some((count, delta)) if *delta == d => *count += 1,
            _ => runs.push((1, d)),
        }
    }
    let mut stts = (runs.len() as u32).to_be_bytes().to_vec();
    for (count, delta) in runs {
        stts.extend_from_slice(&count.to_be_bytes());
        stts.extend_from_slice(&delta.to_be_bytes());
    }
    let mut stsc = 1u32.to_be_bytes().to_vec();
    for v in [1u32, durations.len() as u32, 1] {
        stsc.extend_from_slice(&v.to_be_bytes());
    }
    let constant_size = if sizes.len() == 1 { sizes[0] } else { 0 };
    let mut stsz = constant_size.to_be_bytes().to_vec();
    stsz.extend_from_slice(&(durations.len() as u32).to_be_bytes());
    if constant_size == 0 {
        for size in sizes {
            stsz.extend_from_slice(&size.to_be_bytes());
        }
    }
    let ctts = if first_offset == 0 {
        Vec::new()
    } else {
        let mut p = 1u32.to_be_bytes().to_vec();
        p.extend_from_slice(&(durations.len() as u32).to_be_bytes());
        p.extend_from_slice(&first_offset.to_be_bytes());
        full_box(b"ctts", 0, 0, &p)
    };
    let chunk = if chunk_offset > 0xFFFF_FFFF {
        let mut p = 1u32.to_be_bytes().to_vec();
        p.extend_from_slice(&chunk_offset.to_be_bytes());
        full_box(b"co64", 0, 0, &p)
    } else {
        let mut p = 1u32.to_be_bytes().to_vec();
        p.extend_from_slice(&(chunk_offset as u32).to_be_bytes());
        full_box(b"stco", 0, 0, &p)
    };
    make_box(
        b"stbl",
        &[
            full_box(b"stsd", 0, 0, &stsd),
            full_box(b"stts", 0, 0, &stts),
            ctts,
            full_box(b"stsc", 0, 0, &stsc),
            full_box(b"stsz", 0, 0, &stsz),
            chunk,
        ]
        .concat(),
    )
}

/// `hvc1` sample entry with `hvcC`, `colr nclc` and an optional `logs`.
fn hvc1_entry(
    width: u32,
    height: u32,
    hvcc: &[u8],
    nclc: (u16, u16, u16),
    logs: Option<&[u8]>,
) -> Vec<u8> {
    let mut e = vec![0u8; 6];
    e.extend_from_slice(&1u16.to_be_bytes()); // data reference index
    e.extend_from_slice(&[0u8; 8]); // version, revision, vendor
    e.extend_from_slice(&0x200u32.to_be_bytes()); // temporal quality
    e.extend_from_slice(&0x200u32.to_be_bytes()); // spatial quality
    e.extend_from_slice(&(width as u16).to_be_bytes());
    e.extend_from_slice(&(height as u16).to_be_bytes());
    e.extend_from_slice(&0x0048_0000u32.to_be_bytes());
    e.extend_from_slice(&0x0048_0000u32.to_be_bytes());
    e.extend_from_slice(&0u32.to_be_bytes());
    e.extend_from_slice(&1u16.to_be_bytes()); // frame count
    let mut compressor = [0u8; 32];
    compressor[0] = 4;
    compressor[1..5].copy_from_slice(b"HEVC");
    e.extend_from_slice(&compressor);
    e.extend_from_slice(&0x0018u16.to_be_bytes());
    e.extend_from_slice(&(-1i16).to_be_bytes());
    e.extend_from_slice(&make_box(b"hvcC", hvcc));
    let mut colr = b"nclc".to_vec();
    for v in [nclc.0, nclc.1, nclc.2] {
        colr.extend_from_slice(&v.to_be_bytes());
    }
    e.extend_from_slice(&make_box(b"colr", &colr));
    if let Some(name) = logs {
        e.extend_from_slice(&make_box(b"logs", name));
    }
    make_box(b"hvc1", &e)
}

/// Auxiliary picture track at the video timing.
fn aux_video_track(
    common: TrackCommon<'_>,
    tag: &'static [u8],
    samples: TrackSamples,
    stsd_entry: Vec<u8>,
    width: u32,
    height: u32,
) -> Companion {
    let video = common.video;
    let TrackSamples { sizes, data } = samples;
    let tkhd = tkhd_box(common, 0x0e, width, height);
    let edts = edts_box(video);
    let tref = make_box(b"tref", &make_box(b"vmap", &video.id.to_be_bytes()));
    let mdhd = mdhd_box(common);
    let hdlr = handler_box(b"mhlr", b"auxv", 0, b"Core Media Auxiliary Picture");
    let mut vmhd = 0x40u16.to_be_bytes().to_vec();
    for _ in 0..3 {
        vmhd.extend_from_slice(&0x8000u16.to_be_bytes());
    }
    let vmhd = full_box(b"vmhd", 0, 1, &vmhd);
    let udta = make_box(b"udta", &make_box(b"tagc", tag));
    let durations = video.durations.clone();
    let first_offset = video.first_frame_offset;
    Companion {
        build: Box::new(move |offset| {
            let stbl = stbl_box(&stsd_entry, &durations, &sizes, first_offset, offset);
            let minf = make_box(b"minf", &[vmhd.clone(), data_info_boxes(), stbl].concat());
            let mdia = make_box(b"mdia", &[mdhd.clone(), hdlr.clone(), minf].concat());
            make_box(
                b"trak",
                &[tkhd.clone(), edts.clone(), tref.clone(), mdia, udta.clone()].concat(),
            )
        }),
        data,
    }
}

/// Local key atom body for a plain `mdta` key with a raw (0/0) data type.
fn plain_key_body(key: &[u8]) -> Vec<u8> {
    let mut keyd = b"mdta".to_vec();
    keyd.extend_from_slice(key);
    let mut dtyp = 0u32.to_be_bytes().to_vec();
    dtyp.extend_from_slice(&0u32.to_be_bytes());
    let sdpd = make_box(b"sdpd", &make_box(b"sdpi", &0u32.to_be_bytes()));
    [make_box(b"keyd", &keyd), make_box(b"dtyp", &dtyp), sdpd].concat()
}

fn mebx_sample(payload: &[u8]) -> Vec<u8> {
    let mut sample = ((payload.len() + 8) as u32).to_be_bytes().to_vec();
    sample.extend_from_slice(&1u32.to_be_bytes());
    sample.extend_from_slice(payload);
    sample
}

fn mebx_track(common: TrackCommon<'_>, key_body: &[u8], samples: TrackSamples) -> Companion {
    let video = common.video;
    let TrackSamples { sizes, data } = samples;
    let key_atom = make_box(&1u32.to_be_bytes(), key_body);
    let mut mebx = vec![0u8; 6];
    mebx.extend_from_slice(&1u16.to_be_bytes());
    mebx.extend_from_slice(&make_box(b"keys", &key_atom));
    let stsd_entry = make_box(b"mebx", &mebx);

    let tkhd = tkhd_box(common, 0x0f, 0, 0);
    let edts = edts_box(video);
    let mut refs = make_box(b"cdsc", &video.id.to_be_bytes());
    refs.extend_from_slice(&make_box(b"cdep", &video.id.to_be_bytes()));
    let tref = make_box(b"tref", &refs);
    let mdhd = mdhd_box(common);
    let hdlr = handler_box(b"mhlr", b"meta", 1, b"Core Media Metadata");
    let mut gmin = 0x40u16.to_be_bytes().to_vec();
    for _ in 0..3 {
        gmin.extend_from_slice(&0x8000u16.to_be_bytes());
    }
    gmin.extend_from_slice(&[0u8; 4]);
    let gmhd = make_box(b"gmhd", &full_box(b"gmin", 0, 0, &gmin));
    let durations = video.durations.clone();
    let first_offset = video.first_frame_offset;
    Companion {
        build: Box::new(move |offset| {
            let stbl = stbl_box(&stsd_entry, &durations, &sizes, first_offset, offset);
            let minf = make_box(b"minf", &[gmhd.clone(), data_info_boxes(), stbl].concat());
            let mdia = make_box(b"mdia", &[mdhd.clone(), hdlr.clone(), minf].concat());
            make_box(
                b"trak",
                &[tkhd.clone(), edts.clone(), tref.clone(), mdia].concat(),
            )
        }),
        data,
    }
}

fn smartstyle_info_payload(
    tone_curve: &[u8],
    exposure: f64,
    key5: u64,
    headroom: f64,
    with_mattes: bool,
) -> Vec<u8> {
    let mut w = BplistWriter::new();
    let mut entries = Vec::new();
    let k = w.add_str("0");
    let v = w.add_int(SMARTSTYLE_INFO_VERSION);
    entries.push((k, v));
    let k = w.add_str("3");
    let v = w.add_data(tone_curve);
    entries.push((k, v));
    let k = w.add_str("4");
    let v = w.add_real(exposure as f32 as f64);
    entries.push((k, v));
    let k = w.add_str("5");
    let v = w.add_int(key5);
    entries.push((k, v));
    let k = w.add_str("h");
    let v = w.add_real(headroom as f32 as f64);
    entries.push((k, v));
    if with_mattes {
        // Native frames that carry matte samples also carry b = 0.0.
        let k = w.add_str("b");
        let v = w.add_real(0.0);
        entries.push((k, v));
    }
    let top = w.add_dict(&entries);
    w.finish(top)
}

fn texturestyle_info_payload(texture: &StillTexture) -> Vec<u8> {
    let mut w = BplistWriter::new();
    let mut entries = Vec::new();
    for (key, value) in [
        ("Preset", texture.preset.as_str()),
        ("CaptureType", "None"),
        ("PortType", texture.port_type.as_str()),
        ("CaptureMode", "LivePhoto"),
        ("HardwareModel", texture.hardware_model.as_str()),
    ] {
        let k = w.add_str(key);
        let v = w.add_str(value);
        entries.push((k, v));
    }
    let k = w.add_str("BrightnessValue");
    let v = w.add_real(0.0);
    entries.push((k, v));
    let k = w.add_str("TextureStyleFaceAttitudeMetadata");
    let v = w.add_array(&[]);
    entries.push((k, v));
    let k = w.add_str("TextureStylePeopleDataVersion");
    let v = w.add_int(texture.people_data_version);
    entries.push((k, v));
    let top = w.add_dict(&entries);
    w.finish(top)
}

/// `texturestyle.preset` integer for a texture `Preset` name.
fn texture_preset_code(preset: &str) -> u64 {
    match preset {
        "Studio" => 3,
        _ => 1,
    }
}

/// One encoded 8-bit 4:0:0 matte picture from an actual gray raster:
/// (length-prefixed IDR, hvcC).
fn encode_matte_gray(pixels: &[u8], width: u32, height: u32) -> Result<(Vec<u8>, Vec<u8>), String> {
    let (stream, chroma) = crate::hevc::encode_tiles(
        &[pixels],
        width,
        height,
        1,
        false,
        crate::hevc::HevcContent::Matte,
    )
    .map_err(|e| format!("Live Photo matte encode: {e}"))?
    .into_single()
    .ok_or("Live Photo matte encode produced no stream")?;
    let hvcc = crate::hevc::extract_hvcc_config_with_chroma(&stream, chroma)
        .ok_or("Live Photo matte hvcC extraction failed")?;
    let idr = crate::hevc::drop_parameter_nals(&stream);
    Ok((crate::hevc::hevc_byte_stream_to_length_prefixed(&idr), hvcc))
}

fn matte_raster_for<'a>(obs: &'a FrameObservation, role: &str) -> &'a MatteRaster {
    match role {
        "person" => &obs.person,
        "skin" => &obs.skin,
        _ => &obs.sky,
    }
}

/// Matte tag reverse-DNS atom suffix to observation role.
fn matte_role(tag: &[u8]) -> &str {
    if tag.ends_with(b"person") {
        "person"
    } else if tag.ends_with(b"skin") {
        "skin"
    } else {
        "sky"
    }
}

/// Face-info record for one frame's observation.
///
/// Vision writes our binary plist for every successful request, including
/// an empty face list. The detector supplies no native camera state.
/// The U3 and Portable paths retain their existing no-face record.
fn face_record_payload(observation: &FrameObservation) -> Vec<u8> {
    if observation.faces.is_empty() && observation.source != ObservationSource::AppleVision {
        return LIVE_PHOTO_INFO_RECORD.to_vec();
    }
    let mut w = BplistWriter::new();
    let mut face_refs = Vec::with_capacity(observation.faces.len());
    for face in &observation.faces {
        let bx = w.add_real(face.bbox_xywh[0] as f64);
        let by = w.add_real(face.bbox_xywh[1] as f64);
        let bw = w.add_real(face.bbox_xywh[2] as f64);
        let bh = w.add_real(face.bbox_xywh[3] as f64);
        let conf_ref = w.add_real(face.confidence as f64);
        let mut entries = vec![
            (w.add_str("bbox_x"), bx),
            (w.add_str("bbox_y"), by),
            (w.add_str("bbox_w"), bw),
            (w.add_str("bbox_h"), bh),
            (w.add_str("confidence"), conf_ref),
        ];
        if let Some([pitch, yaw, roll]) = face.pose_deg {
            for (key, value) in [
                ("pose_pitch", pitch),
                ("pose_yaw", yaw),
                ("pose_roll", roll),
            ] {
                entries.push((w.add_str(key), w.add_real(value as f64)));
            }
        }
        face_refs.push(w.add_dict(&entries));
    }
    let faces_ref = w.add_array(&face_refs);
    let key_ref = w.add_str("faces");
    let top = w.add_dict(&[(key_ref, faces_ref)]);
    w.finish(top)
}

/// Each track takes its decoder configuration from its first encoded
/// sample. Reuse one blank frame for absent observations and subject exits.
fn matte_samples_for_role(
    video: &VideoTrack,
    observations: &[FrameObservation],
    role: &str,
    width: u32,
    height: u32,
) -> Result<(TrackSamples, Vec<u8>), String> {
    let mut blank = None;
    let mut config = None;
    let mut samples = Vec::with_capacity(observations.len());
    for obs in observations {
        crate::progress::check_cancelled()?;
        let raster = matte_raster_for(obs, role);
        if raster.is_empty() {
            if let Some(sample) = &blank {
                samples.push(Vec::clone(sample));
                continue;
            }
        }
        let pixels = if raster.is_empty() {
            vec![0; (width * height) as usize]
        } else {
            video.coded_matte(raster, width, height)
        };
        let (sample, hvcc) = encode_matte_gray(&pixels, width, height)?;
        config.get_or_insert(hvcc);
        if raster.is_empty() {
            blank = Some(sample.clone());
        }
        samples.push(sample);
    }
    Ok((
        TrackSamples::individual(samples),
        config.ok_or("empty movie matte track")?,
    ))
}

/// Native `live-photo-info` key atom body (iPhone Air, iOS 27.0): keyd,
/// reverse-DNS dtyp, sdpd, setu/cfgv setup plist, dims, ctps. Only `dims`
/// changes, to the video's coded size.
fn live_photo_info_key_body(width: u32, height: u32) -> Vec<u8> {
    let mut body = LIVE_PHOTO_INFO_KEY_BODY.to_vec();
    let at = LIVE_PHOTO_INFO_DIMS_OFFSET;
    debug_assert_eq!(&body[at..at + 4], b"dims");
    body[at + 4..at + 8].copy_from_slice(&width.to_be_bytes());
    body[at + 8..at + 12].copy_from_slice(&height.to_be_bytes());
    body
}

/// Offset of the `dims` box type inside [`LIVE_PHOTO_INFO_KEY_BODY`].
const LIVE_PHOTO_INFO_DIMS_OFFSET: usize = 518;

#[rustfmt::skip]
const LIVE_PHOTO_INFO_KEY_BODY: [u8; 554] = [
    0x00, 0x00, 0x00, 0x2f, 0x6b, 0x65, 0x79, 0x64, 0x6d, 0x64, 0x74, 0x61, 0x63, 0x6f, 0x6d, 0x2e,
    0x61, 0x70, 0x70, 0x6c, 0x65, 0x2e, 0x71, 0x75, 0x69, 0x63, 0x6b, 0x74, 0x69, 0x6d, 0x65, 0x2e,
    0x6c, 0x69, 0x76, 0x65, 0x2d, 0x70, 0x68, 0x6f, 0x74, 0x6f, 0x2d, 0x69, 0x6e, 0x66, 0x6f, 0x00,
    0x00, 0x00, 0x43, 0x64, 0x74, 0x79, 0x70, 0x00, 0x00, 0x00, 0x01, 0x63, 0x6f, 0x6d, 0x2e, 0x61,
    0x70, 0x70, 0x6c, 0x65, 0x2e, 0x71, 0x75, 0x69, 0x63, 0x6b, 0x74, 0x69, 0x6d, 0x65, 0x2e, 0x63,
    0x6f, 0x6d, 0x2e, 0x61, 0x70, 0x70, 0x6c, 0x65, 0x2e, 0x71, 0x75, 0x69, 0x63, 0x6b, 0x74, 0x69,
    0x6d, 0x65, 0x2e, 0x6c, 0x69, 0x76, 0x65, 0x2d, 0x70, 0x68, 0x6f, 0x74, 0x6f, 0x2d, 0x69, 0x6e,
    0x66, 0x6f, 0x00, 0x00, 0x00, 0x14, 0x73, 0x64, 0x70, 0x64, 0x00, 0x00, 0x00, 0x0c, 0x73, 0x64,
    0x70, 0x69, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x8c, 0x73, 0x65, 0x74, 0x75, 0x00, 0x00,
    0x01, 0x74, 0x63, 0x66, 0x67, 0x76, 0x62, 0x70, 0x6c, 0x69, 0x73, 0x74, 0x30, 0x30, 0xd3, 0x01,
    0x02, 0x03, 0x04, 0x05, 0x0c, 0x5f, 0x10, 0x21, 0x4c, 0x69, 0x76, 0x65, 0x50, 0x68, 0x6f, 0x74,
    0x6f, 0x4d, 0x65, 0x74, 0x61, 0x64, 0x61, 0x74, 0x61, 0x53, 0x65, 0x74, 0x75, 0x70, 0x44, 0x61,
    0x74, 0x61, 0x56, 0x65, 0x72, 0x73, 0x69, 0x6f, 0x6e, 0x5d, 0x53, 0x79, 0x73, 0x74, 0x65, 0x6d,
    0x56, 0x65, 0x72, 0x73, 0x69, 0x6f, 0x6e, 0x5f, 0x10, 0x11, 0x46, 0x72, 0x61, 0x6d, 0x65, 0x77,
    0x6f, 0x72, 0x6b, 0x56, 0x65, 0x72, 0x73, 0x69, 0x6f, 0x6e, 0x73, 0x10, 0x01, 0xd3, 0x06, 0x07,
    0x08, 0x09, 0x0a, 0x0b, 0x5f, 0x10, 0x13, 0x50, 0x72, 0x6f, 0x64, 0x75, 0x63, 0x74, 0x42, 0x75,
    0x69, 0x6c, 0x64, 0x56, 0x65, 0x72, 0x73, 0x69, 0x6f, 0x6e, 0x5b, 0x50, 0x72, 0x6f, 0x64, 0x75,
    0x63, 0x74, 0x4e, 0x61, 0x6d, 0x65, 0x5e, 0x50, 0x72, 0x6f, 0x64, 0x75, 0x63, 0x74, 0x56, 0x65,
    0x72, 0x73, 0x69, 0x6f, 0x6e, 0x58, 0x32, 0x34, 0x41, 0x35, 0x34, 0x32, 0x34, 0x61, 0x59, 0x69,
    0x50, 0x68, 0x6f, 0x6e, 0x65, 0x20, 0x4f, 0x53, 0x54, 0x32, 0x37, 0x2e, 0x30, 0xd5, 0x0d, 0x0e,
    0x0f, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x5a, 0x43, 0x6f, 0x72, 0x65, 0x4d, 0x6f, 0x74,
    0x69, 0x6f, 0x6e, 0x5b, 0x49, 0x53, 0x50, 0x53, 0x65, 0x72, 0x76, 0x69, 0x63, 0x65, 0x73, 0x5d,
    0x43, 0x4d, 0x43, 0x61, 0x70, 0x74, 0x75, 0x72, 0x65, 0x43, 0x6f, 0x72, 0x65, 0x5e, 0x48, 0x31,
    0x36, 0x49, 0x53, 0x50, 0x53, 0x65, 0x72, 0x76, 0x69, 0x63, 0x65, 0x73, 0x59, 0x43, 0x6f, 0x72,
    0x65, 0x4d, 0x65, 0x64, 0x69, 0x61, 0x5c, 0x33, 0x31, 0x38, 0x35, 0x2e, 0x30, 0x2e, 0x36, 0x2e,
    0x30, 0x2e, 0x33, 0x55, 0x32, 0x30, 0x2e, 0x37, 0x37, 0x59, 0x37, 0x36, 0x34, 0x2e, 0x32, 0x32,
    0x2e, 0x31, 0x33, 0x54, 0x36, 0x2e, 0x32, 0x31, 0x5b, 0x33, 0x33, 0x35, 0x30, 0x2e, 0x37, 0x37,
    0x2e, 0x31, 0x2e, 0x36, 0x00, 0x08, 0x00, 0x0f, 0x00, 0x33, 0x00, 0x41, 0x00, 0x55, 0x00, 0x57,
    0x00, 0x5e, 0x00, 0x74, 0x00, 0x80, 0x00, 0x8f, 0x00, 0x98, 0x00, 0xa2, 0x00, 0xa7, 0x00, 0xb2,
    0x00, 0xbd, 0x00, 0xc9, 0x00, 0xd7, 0x00, 0xe6, 0x00, 0xf0, 0x00, 0xfd, 0x01, 0x03, 0x01, 0x0d,
    0x01, 0x12, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x17, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x01, 0x1e, 0x00, 0x00, 0x00, 0x10, 0x64, 0x69, 0x6d, 0x73, 0x00, 0x00, 0x07, 0x80, 0x00, 0x00,
    0x05, 0xa0, 0x00, 0x00, 0x00, 0x18, 0x63, 0x74, 0x70, 0x73, 0x00, 0x00, 0x00, 0x10, 0x64, 0x74,
    0x79, 0x70, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
];

/// Portable no-face record, version 3 with face count 0 and opaque camera state.
#[rustfmt::skip]
const LIVE_PHOTO_INFO_RECORD: [u8; 136] = [
    0x03, 0x00, 0x00, 0x00, 0xd8, 0xd2, 0x23, 0x3c, 0xff, 0x94, 0x72, 0x5e, 0x26, 0x00, 0x00, 0x00,
    0x36, 0xf2, 0xe1, 0x28, 0xdd, 0x7c, 0x11, 0xa9, 0x31, 0xf0, 0xdf, 0xbe, 0xb4, 0x80, 0xa4, 0xbf,
    0x00, 0x00, 0x80, 0x3f, 0x37, 0x02, 0x46, 0x40, 0x02, 0x08, 0xff, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x07, 0x00, 0x00, 0x00, 0x7d, 0x6a, 0x21, 0xbe, 0x68, 0x5c, 0x4d, 0xbf, 0x50, 0xad, 0x1d, 0xc4,
    0x6c, 0x5a, 0x94, 0xbf, 0xbe, 0x09, 0x11, 0xbe, 0xfe, 0xc3, 0x90, 0x44, 0x85, 0x59, 0x9e, 0xb9,
    0xff, 0x3e, 0x42, 0x39, 0x26, 0x1b, 0x34, 0xbf, 0xe8, 0xdf, 0x2d, 0xef, 0xb3, 0x2b, 0x00, 0x00,
    0xe8, 0xdf, 0x2d, 0xef, 0xb3, 0x2b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
];

// ---------------------------------------------------------------------------
// Movie metadata merge
// ---------------------------------------------------------------------------

/// A movie-level `mdta` item: key, well-known data type, raw value.
type MetaItem = (Vec<u8>, u32, Vec<u8>);

fn style_movie_items(styles: &StillStyles, level: MovieStyleLevel) -> Vec<MetaItem> {
    let key = |s: &str| format!("com.apple.quicktime.{s}").into_bytes();
    let mut items: Vec<MetaItem> = Vec::new();
    if level >= MovieStyleLevel::Info {
        items.push((
            key("smartstyle.rendering-version"),
            21,
            1u32.to_be_bytes().to_vec(),
        ));
        items.push((key("smartstyle.tone"), 23, 0f32.to_be_bytes().to_vec()));
        items.push((key("smartstyle.color"), 23, 0f32.to_be_bytes().to_vec()));
        items.push((key("smartstyle.intensity"), 23, 1f32.to_be_bytes().to_vec()));
        items.push((key("smartstyle.bypassed"), 21, vec![1]));
        items.push((key("smartstyle.cast"), 21, 1u64.to_be_bytes().to_vec()));
    }
    if level >= MovieStyleLevel::Full {
        if let Some(texture) = &styles.texture {
            items.extend(texture_movie_items(texture));
        }
    }
    items
}

fn texture_movie_items(texture: &StillTexture) -> Vec<MetaItem> {
    let key = |s: &str| format!("com.apple.quicktime.{s}").into_bytes();
    vec![
        (
            key("texturestyle.rendering-version"),
            21,
            1u32.to_be_bytes().to_vec(),
        ),
        (
            key("texturestyle.preset"),
            21,
            texture_preset_code(&texture.preset).to_be_bytes().to_vec(),
        ),
        (
            key("texturestyle.intensity"),
            23,
            1f32.to_be_bytes().to_vec(),
        ),
        (key("texturestyle.grain"), 23, 0f32.to_be_bytes().to_vec()),
    ]
}

/// Rebuild `moov/meta` with `extra` appended; existing keys keep their values.
fn merge_movie_meta(moov: &[u8], extra: &[MetaItem]) -> Result<Vec<u8>, String> {
    let root = MovBox {
        offset: 0,
        size: moov.len(),
        kind: *b"moov",
        header_size: 8,
    };
    let mut names: Vec<Vec<u8>> = Vec::new();
    let mut values: Vec<Option<Vec<u8>>> = Vec::new();
    let mut handler: Option<Vec<u8>> = None;
    if let Some(meta) = scan_boxes(moov, root.payload_offset(), root.end())?
        .into_iter()
        .find(|b| &b.kind == b"meta")
    {
        for child in scan_boxes(moov, meta.payload_offset(), meta.end())? {
            match &child.kind {
                b"hdlr" => handler = Some(moov[child.offset..child.end()].to_vec()),
                b"keys" => {
                    for key in scan_boxes(moov, child.payload_offset() + 8, child.end())? {
                        // Namespace + name, e.g. b"mdta" + key.
                        names.push(moov[key.offset + 4..key.end()].to_vec());
                        values.push(None);
                    }
                }
                _ => {}
            }
        }
        if let Ok(ilst) = direct_child(moov, &meta, b"ilst") {
            for item in scan_boxes(moov, ilst.payload_offset(), ilst.end())? {
                let index = u32::from_be_bytes(item.kind) as usize;
                if index >= 1 && index <= values.len() {
                    values[index - 1] = Some(moov[item.payload_offset()..item.end()].to_vec());
                }
            }
        }
    }
    for (key, type_code, value) in extra {
        let mut name = b"mdta".to_vec();
        name.extend_from_slice(key);
        if names.contains(&name) {
            continue;
        }
        let mut data = type_code.to_be_bytes().to_vec();
        data.extend_from_slice(&0u32.to_be_bytes());
        data.extend_from_slice(value);
        names.push(name);
        values.push(Some(make_box(b"data", &data)));
    }
    let handler = handler.unwrap_or_else(|| {
        let mut p = vec![0u8; 8];
        p.extend_from_slice(b"mdta");
        p.extend_from_slice(&[0u8; 14]);
        make_box(b"hdlr", &p)
    });
    let mut keys = (names.len() as u32).to_be_bytes().to_vec();
    for name in &names {
        keys.extend_from_slice(&((name.len() + 4) as u32).to_be_bytes());
        keys.extend_from_slice(name);
    }
    let mut ilst = Vec::new();
    for (i, value) in values.iter().enumerate() {
        if let Some(v) = value {
            ilst.extend_from_slice(&make_box(&((i + 1) as u32).to_be_bytes(), v));
        }
    }
    Ok(make_box(
        b"meta",
        &[
            handler,
            full_box(b"keys", 0, 0, &keys),
            make_box(b"ilst", &ilst),
        ]
        .concat(),
    ))
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

/// True when the MOV already carries Apple Photographic Styles companion tracks
/// (`com.apple.quicktime.video-map.smart-style-linear-thumbnail`).
pub fn movie_has_style_tracks(mov: &[u8]) -> bool {
    movie_has_track(mov, THUMBNAIL_TAG)
}

fn movie_has_track(mov: &[u8], key: &[u8]) -> bool {
    let Ok(top) = scan_boxes(mov, 0, mov.len()) else {
        return false;
    };
    top.iter().find(|b| &b.kind == b"moov").is_some_and(|moov| {
        scan_boxes(mov, moov.payload_offset(), moov.end()).is_ok_and(|children| {
            children.iter().any(|b| {
                &b.kind == b"trak"
                    && mov[b.payload_offset()..b.end()]
                        .windows(key.len())
                        .any(|w| w == key)
            })
        })
    })
}

/// A companion track already present in the source MOV.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExistingCompanion {
    /// Track handler four-character code (`vide`, `soun`, `auxv`, `meta`).
    pub handler: [u8; 4],
    /// Reverse-DNS track tag / timed-metadata key when the track carries one.
    pub tag: Option<Vec<u8>>,
}

/// Clean-aperture rectangle in **coded coordinates** (top-left origin,
/// pixels). `left`/`top` are the coded-image offset of the visible region;
/// `width`/`height` are its coded extent. The track matrix orientation is
/// applied separately: see [`MovieTimeline::display_width`] /
/// [`MovieTimeline::display_height`]. When the sample entry carries no `clap`
/// box the crop defaults to the full coded rectangle.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DisplayCrop {
    pub left: u32,
    pub top: u32,
    pub width: u32,
    pub height: u32,
}

/// Presentation-time facts the companion tracks mirror, read straight from
/// the source MOV: timestamps, duration, poster time, orientation, coded
/// crop, content identifier and the existing auxiliary tracks.
///
/// # Time base and indexing conventions
///
/// * `movie_timescale` is the `mvhd` timescale (ticks per second of the
///   movie clock); `media_timescale` is the video track's `mdhd` timescale.
/// * [`MovieTimeline::presentation_timestamps_us`] and
///   [`MovieTimeline::frame_durations_us`] are in **microseconds**, in
///   presentation (display) order, aligned 1:1 with `frame_count`. Index 0 is
///   the first visible frame after the leading empty edit.
/// * [`MovieTimeline::poster_presentation_index`] is a **0-based** index into
///   `presentation_timestamps_us` for the still/poster frame.
/// * Coordinates: `coded_width`/`coded_height` are the encoded picture
///   extent; [`MovieTimeline::display_width`]/`display_height` are the
///   display-oriented extent after the track matrix quarter turn (90°/270°
///   swaps width and height). [`MovieTimeline::display_crop`] is the clean
///   aperture in coded coordinates.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MovieTimeline {
    pub track_id: u32,
    pub coded_width: u32,
    pub coded_height: u32,
    /// CW quarter turns the video matrix applies to coded frames.
    pub orientation_turns: u32,
    /// Horizontal reflection after rotating into display orientation.
    pub display_mirrored: bool,
    /// Leading empty edit in movie ticks (nonzero start); 0 when absent.
    pub leading_edit: u64,
    /// First frame offset in media ticks after the leading edit.
    pub first_frame_offset: u32,
    pub frame_count: usize,
    /// Per-frame display durations in media ticks, presentation order.
    pub durations: Vec<u32>,
    /// Track duration in movie ticks.
    pub duration: u64,
    /// Poster (still-image) presentation time in microseconds, when the MOV
    /// carries a still-image-time marker.
    pub poster_time_us: Option<i64>,
    /// Movie (`mvhd`) timescale: ticks per second of the movie clock.
    pub movie_timescale: u32,
    /// Video track (`mdhd`) timescale: ticks per second of the media clock.
    pub media_timescale: u32,
    /// Per-frame presentation times in microseconds, presentation order.
    /// Aligned with `durations` / `frame_count`.
    pub presentation_timestamps_us: Vec<i64>,
    /// Per-frame durations in microseconds, presentation order.
    pub frame_durations_us: Vec<i64>,
    /// 0-based index into `presentation_timestamps_us` for the poster frame;
    /// `None` when the marker is missing or outside the visible video.
    pub poster_presentation_index: Option<usize>,
    /// Display-oriented width after the track matrix / clean aperture.
    pub display_width: u32,
    /// Display-oriented height after the track matrix / clean aperture.
    pub display_height: u32,
    /// Clean-aperture rectangle in coded coordinates; full coded rectangle
    /// when the entry carries no `clap` box.
    pub display_crop: DisplayCrop,
    pub content_identifier: Option<String>,
    /// Companion tracks already in the source MOV, in movie order.
    pub companions: Vec<ExistingCompanion>,
}

/// Reverse-DNS tag or timed-metadata key carried by a track, if any.
fn companion_tag(moov: &[u8], trak: &MovBox) -> Option<Vec<u8>> {
    let payload = &moov[trak.payload_offset()..trak.end()];
    for needle in [
        THUMBNAIL_TAG,
        MATTE_TAGS[0],
        MATTE_TAGS[1],
        MATTE_TAGS[2],
        SMARTSTYLE_INFO_KEY,
        TEXTURESTYLE_INFO_KEY,
        b"com.apple.quicktime.live-photo-info".as_slice(),
        b"com.apple.quicktime.still-image-time".as_slice(),
    ] {
        if payload.windows(needle.len()).any(|w| w == needle) {
            return Some(needle.to_vec());
        }
    }
    None
}

/// Read the video timeline facts the style tracks must align to.
///
/// Works for a native styled Live Photo, an ordinary still/video pair and an
/// Android motion photo MOV: presentation timestamps, durations, poster
/// time, orientation, coded crop, content identifier and existing auxiliary
/// tracks are extracted from the source without re-encoding it.
pub fn movie_timeline(mov: &[u8]) -> Result<MovieTimeline, String> {
    let top = scan_boxes(mov, 0, mov.len())?;
    let moov_box = top
        .iter()
        .find(|b| &b.kind == b"moov")
        .ok_or("movie has no moov")?;
    let moov = &mov[moov_box.offset..moov_box.end()];
    let (movie_scale, _) = movie_timescale(moov)?;
    let video = video_track(moov, movie_scale)?;

    let root = MovBox {
        offset: 0,
        size: moov.len(),
        kind: *b"moov",
        header_size: 8,
    };
    let mut companions = Vec::new();
    for child in scan_boxes(moov, root.payload_offset(), root.end())? {
        if &child.kind != b"trak" {
            continue;
        }
        let handler = handler_type(moov, &child)?;
        companions.push(ExistingCompanion {
            handler,
            tag: companion_tag(moov, &child),
        });
    }

    let poster_time_us = crate::motion_photo_export::apple_still_image_time_us(mov)?;

    let presentation_timestamps_us = video.presentation_times_us(movie_scale)?;
    let end_us = video.end_us(movie_scale)?;
    let mut frame_durations_us: Vec<i64> = presentation_timestamps_us
        .windows(2)
        .map(|w| w[1] - w[0])
        .collect();
    let last_pts = presentation_timestamps_us.last().copied().unwrap_or(0);
    frame_durations_us.push((end_us - last_pts).max(1));

    let poster_presentation_index =
        video.poster_index(movie_scale, &presentation_timestamps_us, poster_time_us);

    let turns = video.display_cw_quarter_turns();
    let (display_width, display_height) = video.display_dimensions();
    let display_crop = video.crop;

    Ok(MovieTimeline {
        track_id: video.id,
        coded_width: video.coded_width,
        coded_height: video.coded_height,
        orientation_turns: turns,
        display_mirrored: video.display_mirrored(),
        leading_edit: video.start,
        first_frame_offset: video.first_frame_offset,
        frame_count: video.durations.len(),
        durations: video.durations.clone(),
        duration: video.duration,
        poster_time_us,
        movie_timescale: movie_scale,
        media_timescale: video.media_timescale,
        presentation_timestamps_us,
        frame_durations_us,
        poster_presentation_index,
        display_width,
        display_height,
        display_crop,
        content_identifier: crate::live_photo::read_movie_content_identifier(mov),
        companions,
    })
}

/// Complete a styled still's companion MOV. A native Styles 2 movie already
/// has per-frame thumbnails, mattes and tone curves. Preserve those tracks
/// when adding the texture metadata required by Photos for Styles 3 edits.
/// None means the caller can publish its original MOV unchanged.
pub fn complete_style_tracks(
    mov: &[u8],
    still_heic: &[u8],
    level: MovieStyleLevel,
) -> Result<Option<Vec<u8>>, String> {
    if level == MovieStyleLevel::Off {
        return Ok(None);
    }
    if !movie_has_style_tracks(mov) {
        return attach_style_tracks(mov, still_heic, level).map(Some);
    }
    if level != MovieStyleLevel::Full || movie_has_track(mov, TEXTURESTYLE_INFO_KEY) {
        return Ok(None);
    }
    let meta = crate::isobmff::parse_source_meta(still_heic)?;
    let Some(id) = find_item(&meta, TEXTURE_STYLES_URI) else {
        return Ok(None);
    };
    let texture = read_texture(still_heic, &meta, id)
        .ok_or("paired still has no readable texture styles plist")?;
    append_companions(
        mov,
        &texture_movie_items(&texture),
        |video, _, id, timestamp| {
            Ok(vec![texture_track(
                TrackCommon {
                    id,
                    timestamp,
                    video,
                },
                &texture,
            )])
        },
    )
    .map(Some)
}

fn texture_track(common: TrackCommon<'_>, texture: &StillTexture) -> Companion {
    let payload = texturestyle_info_payload(texture);
    mebx_track(
        common,
        &plain_key_body(TEXTURESTYLE_INFO_KEY),
        TrackSamples::repeated(&mebx_sample(&payload), common.video.durations.len()),
    )
}

/// Add the Photographic Styles companion tracks to a paired Live Photo MOV.
///
/// `still_heic` is the paired still; it must carry the Styles plist. Source
/// samples keep their exact bytes: the companion samples go into one
/// appended `mdat` and a rebuilt `moov` replaces the old one.
pub fn attach_style_tracks(
    mov: &[u8],
    still_heic: &[u8],
    level: MovieStyleLevel,
) -> Result<Vec<u8>, String> {
    if level == MovieStyleLevel::Off {
        return Ok(mov.to_vec());
    }
    let styles = read_still_styles(still_heic)
        .ok_or("paired still has no readable Photographic Styles plist")?;
    attach_with(
        mov,
        &styles,
        level,
        |video, movie_scale, width, height, observe| {
            #[cfg(any(target_os = "macos", target_os = "ios"))]
            return apple::style_frames(
                mov,
                video,
                movie_scale,
                (width, height),
                &styles,
                level,
                observe,
                Some(still_heic),
            );

            #[cfg(not(any(target_os = "macos", target_os = "ios")))]
            {
                let _ = (movie_scale, observe);
                let coded_turns = (4 - video.display_cw_quarter_turns()) % 4;
                let thumbnail = crate::linear_thumbnail::generate_movie_linear_thumbnail(
                    still_heic,
                    coded_turns,
                    width,
                    height,
                    styles.baseline_exposure as f32,
                )?;
                Ok(StyleFrames::from_still(
                    thumbnail,
                    &styles,
                    level,
                    video.durations.len(),
                ))
            }
        },
    )
}

struct StyleFrames {
    thumbnails: TrackSamples,
    hvcc: Vec<u8>,
    matrix: u16,
    info: Option<TrackSamples>,
    observations: Vec<FrameObservation>,
}

#[cfg(any(test, not(any(target_os = "macos", target_os = "ios"))))]
impl StyleFrames {
    fn from_still(
        thumbnail: crate::linear_thumbnail::MovieLinearThumbnail,
        styles: &StillStyles,
        level: MovieStyleLevel,
        count: usize,
    ) -> Self {
        let info = (level >= MovieStyleLevel::Info).then(|| {
            let payload = smartstyle_info_payload(
                &styles.tone_curve,
                styles.baseline_exposure,
                styles.key5,
                styles.h,
                level >= MovieStyleLevel::Full,
            );
            TrackSamples::repeated(&mebx_sample(&payload), count)
        });
        Self {
            thumbnails: TrackSamples::repeated(&thumbnail.sample, count),
            hvcc: thumbnail.hvcc,
            matrix: 9,
            info,
            observations: fixed_synthetic_observations(count),
        }
    }
}

fn attach_with(
    mov: &[u8],
    styles: &StillStyles,
    level: MovieStyleLevel,
    frames: impl FnOnce(&mut VideoTrack, u32, u32, u32, bool) -> Result<StyleFrames, String>,
) -> Result<Vec<u8>, String> {
    if level == MovieStyleLevel::Off {
        return Ok(mov.to_vec());
    }
    if movie_has_style_tracks(mov) {
        return Err("movie already carries style companion tracks".into());
    }
    let sequence = load_sequence()?;
    attach_with_observations(mov, styles, level, frames, sequence.as_ref())
}

fn attach_with_observations(
    mov: &[u8],
    styles: &StillStyles,
    level: MovieStyleLevel,
    frames: impl FnOnce(&mut VideoTrack, u32, u32, u32, bool) -> Result<StyleFrames, String>,
    sequence: Option<&U3Sequence>,
) -> Result<Vec<u8>, String> {
    let build = |video: &mut VideoTrack, movie_scale, first_id: u32, timestamp| {
        let mut ids = first_id..;
        let (tw, th) = crate::linear_thumbnail::fitted_even_dimensions(
            video.coded_width,
            video.coded_height,
            THUMBNAIL_MAX_EDGE,
        )?;
        // An explicitly selected sequence is authoritative. Never run a second
        // observer or substitute its output for an invalid handoff.
        let frames = frames(video, movie_scale, tw, th, sequence.is_none())?;
        let mut common = || TrackCommon {
            id: ids.next().unwrap(),
            timestamp,
            video,
        };
        let count = video.durations.len();
        let observations = match sequence {
            Some(seq) => video.observations(movie_scale, seq)?,
            None if frames.observations.len() == count => frames.observations,
            None => return Err("Live Photo video observation count does not match frames".into()),
        };
        let mut companions: Vec<Companion> = Vec::new();
        let entry = hvc1_entry(
            tw,
            th,
            &frames.hvcc,
            (9, 1, frames.matrix),
            Some(APPLE_LOG_TRANSFER),
        );
        companions.push(aux_video_track(
            common(),
            THUMBNAIL_TAG,
            frames.thumbnails,
            entry,
            tw,
            th,
        ));
        // photographicStyleLearn also reads faceInfoTimedMetadata from the
        // asset's livePhotoInfo port (macOS 27.2 assert once the thumbnail
        // resolved). Every native Live Photo MOV carries this track.
        let face_records: Vec<Vec<u8>> = observations
            .iter()
            .map(|obs| mebx_sample(&face_record_payload(obs)))
            .collect();
        companions.push(mebx_track(
            common(),
            &live_photo_info_key_body(video.coded_width, video.coded_height),
            TrackSamples::individual(face_records),
        ));

        if level >= MovieStyleLevel::Full {
            let (mw, mh) = crate::linear_thumbnail::fitted_even_dimensions(
                video.coded_width,
                video.coded_height,
                MATTE_MAX_EDGE,
            )?;
            for tag in MATTE_TAGS {
                let role = matte_role(tag);
                // An unavailable Vision role has no samples. A real all-zero
                // observation is still a complete raster, e.g. after an exit.
                if observations.iter().any(|obs| {
                    obs.source == ObservationSource::AppleVision
                        && matte_raster_for(obs, role).is_empty()
                }) {
                    continue;
                }
                let (samples, hvcc) = matte_samples_for_role(video, &observations, role, mw, mh)?;
                let entry = hvc1_entry(mw, mh, &hvcc, (12, 1, 6), None);
                companions.push(aux_video_track(common(), tag, samples, entry, mw, mh));
            }
        }
        if let Some(info) = frames.info {
            companions.push(mebx_track(
                common(),
                &plain_key_body(SMARTSTYLE_INFO_KEY),
                info,
            ));
        }
        if level >= MovieStyleLevel::Full {
            if let Some(texture) = &styles.texture {
                companions.push(texture_track(common(), texture));
            }
        }
        Ok(companions)
    };
    append_companions(mov, &style_movie_items(styles, level), build)
}

fn append_companions(
    mov: &[u8],
    items: &[MetaItem],
    build: impl FnOnce(&mut VideoTrack, u32, u32, u64) -> Result<Vec<Companion>, String>,
) -> Result<Vec<u8>, String> {
    let top = scan_boxes(mov, 0, mov.len())?;
    let moov_boxes: Vec<&MovBox> = top.iter().filter(|b| &b.kind == b"moov").collect();
    if moov_boxes.len() != 1 {
        return Err("movie must contain exactly one moov".into());
    }
    let moov_box = *moov_boxes[0];
    let moov = &mov[moov_box.offset..moov_box.end()];
    let (movie_scale, _) = movie_timescale(moov)?;
    let mut video = video_track(moov, movie_scale)?;
    let root = MovBox {
        offset: 0,
        size: moov.len(),
        kind: *b"moov",
        header_size: 8,
    };
    let children = scan_boxes(moov, root.payload_offset(), root.end())?;
    let first_id = children
        .iter()
        .filter(|b| &b.kind == b"trak")
        .map(|t| track_id(moov, t))
        .collect::<Result<Vec<_>, _>>()?
        .into_iter()
        .max()
        .unwrap_or(0)
        + 1;
    let timestamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
        + QUICKTIME_EPOCH_OFFSET;
    let companions = build(&mut video, movie_scale, first_id, timestamp)?;
    let next_id = first_id + companions.len() as u32;

    // Output: source boxes (old moov dropped when last, else blanked), then
    // the companion mdat, then the rebuilt moov.
    let mut out =
        Vec::with_capacity(mov.len() + companions.iter().map(|c| c.data.len()).sum::<usize>());
    let moov_is_last = top
        .last()
        .map(|b| b.offset == moov_box.offset)
        .unwrap_or(false);
    for b in &top {
        if b.offset != moov_box.offset {
            out.extend_from_slice(&mov[b.offset..b.end()]);
        } else if !moov_is_last {
            if b.size > 0xFFFF_FFFF {
                return Err("cannot blank an oversized moov".into());
            }
            out.extend_from_slice(&(b.size as u32).to_be_bytes());
            out.extend_from_slice(b"free");
            out.extend(std::iter::repeat(0u8).take(b.size - 8));
        }
    }
    let payload_len: usize = companions.iter().map(|c| c.data.len()).sum();
    let large = payload_len + 8 > 0xFFFF_FFFF;
    let mut offset = out.len() as u64 + if large { 16 } else { 8 };
    let mut traks = Vec::new();
    let mut mdat_payload = Vec::with_capacity(payload_len);
    for companion in &companions {
        traks.extend_from_slice(&(companion.build)(offset));
        offset += companion.data.len() as u64;
        mdat_payload.extend_from_slice(&companion.data);
    }
    out.extend_from_slice(&make_box(b"mdat", &mdat_payload));

    let mut rebuilt = Vec::new();
    for child in &children {
        if &child.kind == b"meta" {
            continue;
        }
        let mut raw = moov[child.offset..child.end()].to_vec();
        // Pairs written before the QuickTime AAC fix: Photos renders the
        // video of a styled edit, which needs decodable audio.
        if &child.kind == b"trak" && handler_type(moov, child).ok() == Some(*b"soun") {
            if let Some(fixed) = crate::live_photo::quicktime_aac_track(&raw)? {
                raw = fixed;
            }
        }
        if &child.kind == b"mvhd" {
            let pos = raw.len() - 4;
            raw[pos..].copy_from_slice(&next_id.to_be_bytes());
        }
        rebuilt.extend_from_slice(&raw);
    }
    rebuilt.extend_from_slice(&traks);
    rebuilt.extend_from_slice(&merge_movie_meta(moov, items)?);
    out.extend_from_slice(&make_box(b"moov", &rebuilt));
    Ok(out)
}

#[cfg(test)]
#[path = "live_photo_styles_tests.rs"]
mod tests;
