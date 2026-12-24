//! Read-only OPPO Find X9 Ultra DNG recognition.
//!
//! Follow the TIFF directories to locate the RAW strip and preview. Check the
//! preview's MPF references, Display P3 profile, Exif orientation and half-size
//! ISO gain map. Candidates still need RAW decoding and profile evaluation.
//!
//! Reference upstream: `7ede8c74` `crates/xdremux-format/src/dng.rs`,
//! `crates/xdremux-engine/src/dng_styles/{mod,profile}.rs`, PR #122 / #123.

use std::collections::BTreeMap;

use serde_json::{json, Value};

use crate::jpeg_export::{
    parse_mp_index, scan_jpeg_image_at, JpegImage, ISO_GAIN_MAP_APP2_IDENTIFIER,
    MPF_APP2_IDENTIFIER,
};
use crate::jpeg_gainmap_metadata::parse_iso;

// ---------------------------------------------------------------------------
// TIFF/DNG tag references (resolved by tag number, not entry order).
// ---------------------------------------------------------------------------

const TAG_IMAGE_WIDTH: u16 = 256;
const TAG_IMAGE_HEIGHT: u16 = 257;
const TAG_BITS_PER_SAMPLE: u16 = 258;
const TAG_COMPRESSION: u16 = 259;
const TAG_PHOTOMETRIC: u16 = 262;
const TAG_STRIP_OFFSETS: u16 = 273;
const TAG_ORIENTATION: u16 = 274;
const TAG_SAMPLES_PER_PIXEL: u16 = 277;
const TAG_STRIP_BYTE_COUNTS: u16 = 279;
const TAG_MAKE: u16 = 271;
const TAG_MODEL: u16 = 272;
const TAG_SUB_IFD: u16 = 330;
const TAG_EXIF_IFD: u16 = 34665;
const TAG_CFA_REPEAT_DIM: u16 = 33421;
const TAG_CFA_PATTERN: u16 = 33422;
const TAG_DNG_VERSION: u16 = 50706;
const TAG_CFA_PLANE_COLOR: u16 = 50710;
const TAG_CFA_LAYOUT: u16 = 50711;
const TAG_LINEARIZATION_TABLE: u16 = 50712;
// DNG 1.4 black/white level tags (upstream 7ede8c74 layout).
const TAG_BLACK_LEVEL_REPEAT_DIM: u16 = 50713;
const TAG_BLACK_LEVEL: u16 = 50714;
const TAG_BLACK_LEVEL_DELTA_H: u16 = 50715;
const TAG_BLACK_LEVEL_DELTA_V: u16 = 50716;
const TAG_ACTIVE_AREA: u16 = 50829;
const TAG_WHITE_LEVEL: u16 = 50717;
const TAG_COLOR_MATRIX1: u16 = 50721;
const TAG_COLOR_MATRIX2: u16 = 50722;
const TAG_CALIBRATION_FIELD: u16 = 50727;
const TAG_AS_SHOT_NEUTRAL: u16 = 50728;
const TAG_EXPOSURE_EV: u16 = 50730;
const TAG_PROFILE_ILLUMINANT1: u16 = 50778;
const TAG_PROFILE_ILLUMINANT2: u16 = 50779;

// Upstream profile transforms that are not supported by the measured layout.
const TAG_UNSUPPORTED_PROFILE_TAGS: [u16; 7] = [50723, 50724, 50964, 50965, 50981, 50982, 51109];
const TAG_PROFILE_EXTENSION_FLAG: u16 = 51107;

// Expected Find X9 Ultra DNG 1.4 layout (upstream 7ede8c74).
const EXPECTED_DNG_VERSION: [u8; 4] = [1, 4, 0, 0];
const MAX_REPORTED_NAME_BYTES: usize = 64;
const EXPECTED_MAKE: &[u8] = b"OPPO\0";
const EXPECTED_MODEL: &[u8] = b"OPPO Find X9 Ultra\0";
const COMPRESSION_JPEG: u16 = 7;
const PREVIEW_PHOTOMETRIC_YCBCR: u16 = 6;
const RAW_PHOTOMETRIC_CFA: u16 = 32803;
const RAW_BITS_PER_SAMPLE: u16 = 16;
const RAW_SAMPLES_PER_PIXEL: u16 = 1;
const CFA_PATTERN_BGGR: [u8; 4] = [2, 1, 1, 0];
const CFA_PLANE_COLOR_RGB: [u8; 3] = [0, 1, 2];
const CFA_LAYOUT_INTERLEAVED: u16 = 1;
const ILLUMINANT_D65: u16 = 21;
const ILLUMINANT_A: u16 = 17;
const MIN_WIDTH: u32 = 720;
const MIN_HEIGHT: u32 = 540;
const MAX_WIDTH: u32 = 8192;
const MAX_HEIGHT: u32 = 6144;

// TIFF field types.
const TYPE_BYTE: u16 = 1;
const TYPE_ASCII: u16 = 2;
const TYPE_SHORT: u16 = 3;
const TYPE_LONG: u16 = 4;
const TYPE_RATIONAL: u16 = 5;
const TYPE_SBYTE: u16 = 6;
const TYPE_UNDEFINED: u16 = 7;
const TYPE_SSHORT: u16 = 8;
const TYPE_SLONG: u16 = 9;
const TYPE_SRATIONAL: u16 = 10;
const TYPE_FLOAT: u16 = 11;
const TYPE_DOUBLE: u16 = 12;
const TYPE_IFD: u16 = 13;

/// Stable check identifier in the recognition report.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ReasonCode {
    // Container / TIFF structure.
    TiffHeaderInvalid,
    TruncatedIfd,
    IfdOffsetOutOfBounds,
    SelfReferentialIfd,
    CyclicIfdChain,
    DuplicateTag,
    UnsupportedFieldType,
    FieldOffsetOutOfBounds,
    MissingRequiredTag,
    // Identity.
    DngVersionMismatch,
    VendorMismatch,
    ModelMismatch,
    // Raw plane.
    RawSubIfdMissing,
    RawPhotometricUnsupported,
    RawBitDepthUnsupported,
    RawCompressionUnsupported,
    RawChannelCountUnsupported,
    RawCfaPatternUnsupported,
    RawCfaLayoutUnsupported,
    RawGeometryInvalid,
    RawStripInvalid,
    // Preview image.
    PreviewPhotometricUnsupported,
    PreviewCompressionUnsupported,
    PreviewNotFullSize,
    OrientationUnsupported,
    PreviewJpegMissing,
    PreviewJpegInvalid,
    PreviewColorSpaceUnsupported,
    // Dual-layer JPEG gain map.
    GainMapMissing,
    GainMapMpfInvalid,
    GainMapIsoMissing,
    GainMapIsoInvalid,
    GainMapColorSpaceUnsupported,
    OrientationMismatch,
    GainMapHalfSizeMismatch,
    // Black/white levels.
    BlackLevelRepeatDimInvalid,
    BlackLevelInvalid,
    WhiteLevelInvalid,
    // Camera profile / dual illuminant.
    DualIlluminantMissing,
    ProfileTransformUnsupported,
    ProfileExposureOutOfRange,
    ProfileNeutralInvalid,
    ProfileMatrixMissing,
    // Deferred deep check (U5b: solve camera-to-XYZ profile matrix against a
    // real Find X9 Ultra sample; needs a genuine DNG).
    DeferredProfileMatrixSolve,
}

impl ReasonCode {
    /// Machine-stable code string.
    pub fn code_str(&self) -> &'static str {
        match self {
            ReasonCode::TiffHeaderInvalid => "tiff_header_invalid",
            ReasonCode::TruncatedIfd => "truncated_ifd",
            ReasonCode::IfdOffsetOutOfBounds => "ifd_offset_out_of_bounds",
            ReasonCode::SelfReferentialIfd => "self_referential_ifd",
            ReasonCode::CyclicIfdChain => "cyclic_ifd_chain",
            ReasonCode::DuplicateTag => "duplicate_tag",
            ReasonCode::UnsupportedFieldType => "unsupported_field_type",
            ReasonCode::FieldOffsetOutOfBounds => "field_offset_out_of_bounds",
            ReasonCode::MissingRequiredTag => "missing_required_tag",
            ReasonCode::DngVersionMismatch => "dng_version_mismatch",
            ReasonCode::VendorMismatch => "vendor_mismatch",
            ReasonCode::ModelMismatch => "model_mismatch",
            ReasonCode::RawSubIfdMissing => "raw_sub_ifd_missing",
            ReasonCode::RawPhotometricUnsupported => "raw_photometric_unsupported",
            ReasonCode::RawBitDepthUnsupported => "raw_bit_depth_unsupported",
            ReasonCode::RawCompressionUnsupported => "raw_compression_unsupported",
            ReasonCode::RawChannelCountUnsupported => "raw_channel_count_unsupported",
            ReasonCode::RawCfaPatternUnsupported => "raw_cfa_pattern_unsupported",
            ReasonCode::RawCfaLayoutUnsupported => "raw_cfa_layout_unsupported",
            ReasonCode::RawGeometryInvalid => "raw_geometry_invalid",
            ReasonCode::RawStripInvalid => "raw_strip_invalid",
            ReasonCode::PreviewPhotometricUnsupported => "preview_photometric_unsupported",
            ReasonCode::PreviewCompressionUnsupported => "preview_compression_unsupported",
            ReasonCode::PreviewNotFullSize => "preview_not_full_size",
            ReasonCode::OrientationUnsupported => "orientation_unsupported",
            ReasonCode::PreviewJpegMissing => "preview_jpeg_missing",
            ReasonCode::PreviewJpegInvalid => "preview_jpeg_invalid",
            ReasonCode::PreviewColorSpaceUnsupported => "preview_color_space_unsupported",
            ReasonCode::GainMapMissing => "gain_map_missing",
            ReasonCode::GainMapMpfInvalid => "gain_map_mpf_invalid",
            ReasonCode::GainMapIsoMissing => "gain_map_iso_missing",
            ReasonCode::GainMapIsoInvalid => "gain_map_iso_invalid",
            ReasonCode::GainMapColorSpaceUnsupported => "gain_map_color_space_unsupported",
            ReasonCode::OrientationMismatch => "orientation_mismatch",
            ReasonCode::GainMapHalfSizeMismatch => "gain_map_half_size_mismatch",
            ReasonCode::BlackLevelRepeatDimInvalid => "black_level_repeat_dim_invalid",
            ReasonCode::BlackLevelInvalid => "black_level_invalid",
            ReasonCode::WhiteLevelInvalid => "white_level_invalid",
            ReasonCode::DualIlluminantMissing => "dual_illuminant_missing",
            ReasonCode::ProfileTransformUnsupported => "profile_transform_unsupported",
            ReasonCode::ProfileExposureOutOfRange => "profile_exposure_out_of_range",
            ReasonCode::ProfileNeutralInvalid => "profile_neutral_invalid",
            ReasonCode::ProfileMatrixMissing => "profile_matrix_missing",
            ReasonCode::DeferredProfileMatrixSolve => "deferred_profile_matrix_solve",
        }
    }

    /// Whether this check belongs to profile evaluation after recognition.
    pub fn is_deferred(&self) -> bool {
        matches!(self, ReasonCode::DeferredProfileMatrixSolve)
    }
}

/// Outcome of a single admission check.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum CheckState {
    Pass,
    Fail,
    /// Not evaluated, for example when an earlier container check failed.
    #[default]
    Deferred,
}

impl CheckState {
    fn as_str(&self) -> &'static str {
        match self {
            CheckState::Pass => "pass",
            CheckState::Fail => "fail",
            CheckState::Deferred => "deferred",
        }
    }
}

#[derive(Debug, Clone)]
pub struct AdmissionCheck {
    pub code: ReasonCode,
    pub state: CheckState,
    pub message: String,
    pub detail: Option<Value>,
}

impl AdmissionCheck {
    fn new(
        code: ReasonCode,
        state: CheckState,
        message: impl Into<String>,
        detail: Option<Value>,
    ) -> Self {
        Self {
            code,
            state,
            message: message.into(),
            detail,
        }
    }

    fn pass(code: ReasonCode, detail: Option<Value>) -> Self {
        Self::new(code, CheckState::Pass, "constraint satisfied", detail)
    }

    fn fail(code: ReasonCode, message: impl Into<String>, detail: Option<Value>) -> Self {
        Self::new(code, CheckState::Fail, message, detail)
    }

    fn deferred(code: ReasonCode) -> Self {
        Self::new(
            code,
            CheckState::Deferred,
            "Camera-to-XYZ matrix solving requires a real sample",
            None,
        )
    }
}

/// Located byte range inside the source TIFF.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ByteRange {
    pub offset: u64,
    pub length: u64,
}

impl ByteRange {
    fn to_json(&self) -> Value {
        json!({ "offset": self.offset, "length": self.length })
    }
}

/// Report for one located resource (raw plane, preview JPEG).
#[derive(Debug, Clone, Default)]
pub struct ResourceReport {
    pub located: bool,
    pub geometry: Option<(u32, u32)>,
    /// JPEG SOF component count (1 luma, 3 RGB) when the frame parses.
    pub components: Option<u32>,
    pub range: Option<ByteRange>,
    /// Per-resource note when the resource could not be located.
    pub note: Option<String>,
}

/// Expected and observed ISO gain-map properties in the preview strip.
#[derive(Debug, Clone, Default)]
pub struct GainMapReport {
    pub expected_half_size: Option<(u32, u32)>,
    pub expected_channel_counts: [u32; 2],
    pub located_in_preview_jpeg: bool,
    /// Absolute byte range of the second JPEG, in the same coordinates as the preview.
    pub range: Option<ByteRange>,
    /// Coded gain-map dimensions, before any display rotation.
    pub geometry: Option<(u32, u32)>,
    /// JPEG components. Both grayscale and RGB use one ISO parameter set.
    pub channel_count: Option<u32>,
    pub state: CheckState,
    pub reason_code: Option<ReasonCode>,
    pub note: Option<String>,
}

/// Convertibility verdict for the parsed container.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AdmissionStatus {
    /// The container and preview match. Native conversion needs a real RAW test.
    Candidate,
    /// A hard structural or layout check failed; conversion is rejected.
    Rejected,
}

impl AdmissionStatus {
    fn as_str(&self) -> &'static str {
        match self {
            AdmissionStatus::Candidate => "candidate",
            AdmissionStatus::Rejected => "rejected",
        }
    }
}

/// Structured recognition report returned by [`recognize_find_x9_ultra_dng`].
#[derive(Debug, Clone)]
pub struct DngRecognition {
    pub status: AdmissionStatus,
    pub make: Option<String>,
    pub model: Option<String>,
    pub dng_version: Option<Vec<u8>>,
    pub orientation: Option<u32>,
    pub raw_plane: ResourceReport,
    pub preview: ResourceReport,
    pub gain_map: GainMapReport,
    pub exif_ifd_present: bool,
    pub checks: Vec<AdmissionCheck>,
}

impl DngRecognition {
    /// Check identifiers in stable order.
    pub fn all_reason_codes() -> &'static [ReasonCode] {
        &[
            ReasonCode::TiffHeaderInvalid,
            ReasonCode::TruncatedIfd,
            ReasonCode::IfdOffsetOutOfBounds,
            ReasonCode::SelfReferentialIfd,
            ReasonCode::CyclicIfdChain,
            ReasonCode::DuplicateTag,
            ReasonCode::UnsupportedFieldType,
            ReasonCode::FieldOffsetOutOfBounds,
            ReasonCode::MissingRequiredTag,
            ReasonCode::DngVersionMismatch,
            ReasonCode::VendorMismatch,
            ReasonCode::ModelMismatch,
            ReasonCode::RawSubIfdMissing,
            ReasonCode::RawPhotometricUnsupported,
            ReasonCode::RawBitDepthUnsupported,
            ReasonCode::RawCompressionUnsupported,
            ReasonCode::RawChannelCountUnsupported,
            ReasonCode::RawCfaPatternUnsupported,
            ReasonCode::RawCfaLayoutUnsupported,
            ReasonCode::RawGeometryInvalid,
            ReasonCode::RawStripInvalid,
            ReasonCode::PreviewPhotometricUnsupported,
            ReasonCode::PreviewCompressionUnsupported,
            ReasonCode::PreviewNotFullSize,
            ReasonCode::OrientationUnsupported,
            ReasonCode::PreviewJpegMissing,
            ReasonCode::PreviewJpegInvalid,
            ReasonCode::PreviewColorSpaceUnsupported,
            ReasonCode::GainMapMissing,
            ReasonCode::GainMapMpfInvalid,
            ReasonCode::GainMapIsoMissing,
            ReasonCode::GainMapIsoInvalid,
            ReasonCode::GainMapColorSpaceUnsupported,
            ReasonCode::OrientationMismatch,
            ReasonCode::GainMapHalfSizeMismatch,
            ReasonCode::BlackLevelRepeatDimInvalid,
            ReasonCode::BlackLevelInvalid,
            ReasonCode::WhiteLevelInvalid,
            ReasonCode::DualIlluminantMissing,
            ReasonCode::ProfileTransformUnsupported,
            ReasonCode::ProfileExposureOutOfRange,
            ReasonCode::ProfileNeutralInvalid,
            ReasonCode::ProfileMatrixMissing,
            ReasonCode::DeferredProfileMatrixSolve,
        ]
    }

    /// Machine-readable JSON report for the dev CLI.
    pub fn to_json(&self) -> Value {
        json!({
            "status": self.status.as_str(),
            "source": {
                "make": self.make,
                "model": self.model,
                "dng_version": self.dng_version,
                "orientation": self.orientation,
                "exif_ifd_present": self.exif_ifd_present,
            },
            "raw_plane": {
                "located": self.raw_plane.located,
                "geometry": self.raw_plane.geometry.map(|(w, h)| [w, h]),
                "range": self.raw_plane.range.map(|r| r.to_json()),
                "note": self.raw_plane.note,
            },
            "preview": {
                "located": self.preview.located,
                "geometry": self.preview.geometry.map(|(w, h)| [w, h]),
                "components": self.preview.components,
                "range": self.preview.range.map(|r| r.to_json()),
                "note": self.preview.note,
            },
            "gain_map": {
                "expected_half_size": self.gain_map.expected_half_size.map(|(w, h)| [w, h]),
                "expected_channel_counts": self.gain_map.expected_channel_counts,
                "located_in_preview_jpeg": self.gain_map.located_in_preview_jpeg,
                "range": self.gain_map.range.map(|r| r.to_json()),
                "geometry": self.gain_map.geometry.map(|(w, h)| [w, h]),
                "channel_count": self.gain_map.channel_count,
                "state": self.gain_map.state.as_str(),
                "reason_code": self.gain_map.reason_code.map(|c| c.code_str()),
                "note": self.gain_map.note,
            },
            "checks": self.checks.iter().map(|c| json!({
                "code": c.code.code_str(),
                "state": c.state.as_str(),
                "message": c.message,
                "detail": c.detail,
            })).collect::<Vec<_>>(),
        })
    }
}

// ---------------------------------------------------------------------------
// Safe TIFF/IFD reader.
// ---------------------------------------------------------------------------

struct Field<'a> {
    kind: u16,
    count: u32,
    bytes: &'a [u8],
}

struct Directory<'a> {
    data: &'a [u8],
    ifd_offset: u32,
    tags: BTreeMap<u16, Field<'a>>,
}

/// Structural parse failure carrying a stable reason code.
#[derive(Debug)]
struct ParseFail {
    code: ReasonCode,
    message: String,
}

impl ParseFail {
    fn new(code: ReasonCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}

/// Decode a NUL-terminated ASCII/byte tag value into a String without the trailing NUL.
fn cstr(value: &[u8]) -> String {
    let last = value
        .iter()
        .rposition(|b| *b != 0)
        .map(|i| i + 1)
        .unwrap_or(0);
    String::from_utf8_lossy(&value[..last]).into_owned()
}

fn type_width(kind: u16) -> Option<usize> {
    Some(match kind {
        TYPE_BYTE | TYPE_ASCII | TYPE_SBYTE | TYPE_UNDEFINED => 1,
        TYPE_SHORT | TYPE_SSHORT => 2,
        TYPE_LONG | TYPE_SLONG | TYPE_FLOAT | TYPE_IFD => 4,
        TYPE_RATIONAL | TYPE_SRATIONAL | TYPE_DOUBLE => 8,
        _ => return None,
    })
}

impl<'a> Directory<'a> {
    fn root(data: &'a [u8]) -> Result<Self, ParseFail> {
        if data.len() < 8 || &data[0..4] != b"II*\0" {
            return Err(ParseFail::new(
                ReasonCode::TiffHeaderInvalid,
                "expected a little-endian classic TIFF header",
            ));
        }
        let root_offset = u32::from_le_bytes([data[4], data[5], data[6], data[7]]);
        let mut visited = Vec::new();
        Self::at(data, root_offset, &mut visited)
    }

    fn at(data: &'a [u8], offset: u32, visited: &mut Vec<u32>) -> Result<Self, ParseFail> {
        if offset < 8 {
            return Err(ParseFail::new(
                ReasonCode::IfdOffsetOutOfBounds,
                format!("IFD offset {offset} is below the header"),
            ));
        }
        if visited.contains(&offset) {
            return Err(ParseFail::new(
                ReasonCode::CyclicIfdChain,
                format!("IFD offset {offset} repeats in the reference chain"),
            ));
        }
        let body = data
            .get(offset as usize..)
            .filter(|b| b.len() >= 2)
            .ok_or_else(|| {
                ParseFail::new(
                    ReasonCode::IfdOffsetOutOfBounds,
                    format!("IFD offset {offset} points outside the file"),
                )
            })?;
        let count = u16::from_le_bytes([body[0], body[1]]) as usize;
        // The two-byte count and the four-byte next-IFD pointer flank the entries.
        let records_end = 2 + 12 * count;
        if body.len() < records_end + 4 {
            return Err(ParseFail::new(
                ReasonCode::TruncatedIfd,
                format!("IFD at offset {offset} is truncated"),
            ));
        }
        let records = &body[2..records_end];
        visited.push(offset);

        let mut tags = BTreeMap::new();
        for entry in records.as_chunks::<12>().0 {
            let tag = u16::from_le_bytes([entry[0], entry[1]]);
            let kind = u16::from_le_bytes([entry[2], entry[3]]);
            let count = u32::from_le_bytes([entry[4], entry[5], entry[6], entry[7]]);
            let width = type_width(kind).ok_or_else(|| {
                ParseFail::new(
                    ReasonCode::UnsupportedFieldType,
                    format!("tag {tag} has unsupported type {kind}"),
                )
            })?;
            let size = (count as usize).checked_mul(width).ok_or_else(|| {
                ParseFail::new(
                    ReasonCode::FieldOffsetOutOfBounds,
                    format!("tag {tag} size overflow"),
                )
            })?;
            let bytes = if size <= 4 {
                &entry[8..8 + size]
            } else {
                let start = u32::from_le_bytes([entry[8], entry[9], entry[10], entry[11]]);
                data.get(start as usize..)
                    .and_then(|b| b.get(..size))
                    .ok_or_else(|| {
                        ParseFail::new(
                            ReasonCode::FieldOffsetOutOfBounds,
                            format!("tag {tag} value is outside the file"),
                        )
                    })?
            };
            if tags.insert(tag, Field { kind, count, bytes }).is_some() {
                return Err(ParseFail::new(
                    ReasonCode::DuplicateTag,
                    format!("tag {tag} appears twice in the IFD"),
                ));
            }
        }
        Ok(Self {
            data,
            ifd_offset: offset,
            tags,
        })
    }

    fn resolve_child(
        &self,
        tag: u16,
        visited: &mut Vec<u32>,
    ) -> Result<Option<Directory<'a>>, ParseFail> {
        let field = match self.tags.get(&tag) {
            Some(f) => f,
            None => return Ok(None),
        };
        if field.count == 0 {
            return Ok(None);
        }
        let offset = self.integer(tag)?;
        if offset == self.ifd_offset {
            return Err(ParseFail::new(
                ReasonCode::SelfReferentialIfd,
                format!("tag {tag} points back to this IFD"),
            ));
        }
        if offset == 0 {
            return Ok(None);
        }
        Ok(Some(Self::at(self.data, offset, visited)?))
    }

    fn field(&self, tag: u16) -> Result<&Field<'a>, ParseFail> {
        self.tags.get(&tag).ok_or_else(|| {
            ParseFail::new(ReasonCode::MissingRequiredTag, format!("missing tag {tag}"))
        })
    }

    fn has(&self, tag: u16) -> bool {
        self.tags.contains_key(&tag)
    }

    fn integer(&self, tag: u16) -> Result<u32, ParseFail> {
        let f = self.field(tag)?;
        match f.kind {
            TYPE_SHORT if f.bytes.len() == 2 => {
                Ok(u16::from_le_bytes([f.bytes[0], f.bytes[1]]) as u32)
            }
            TYPE_LONG | TYPE_IFD if f.bytes.len() == 4 => Ok(u32::from_le_bytes([
                f.bytes[0], f.bytes[1], f.bytes[2], f.bytes[3],
            ])),
            _ => Err(ParseFail::new(
                ReasonCode::UnsupportedFieldType,
                format!("tag {tag} is not an integer"),
            )),
        }
    }

    fn bytes(&self, tag: u16) -> Result<&'a [u8], ParseFail> {
        let f = self.field(tag)?;
        match f.kind {
            TYPE_BYTE | TYPE_ASCII => Ok(f.bytes),
            _ => Err(ParseFail::new(
                ReasonCode::UnsupportedFieldType,
                format!("tag {tag} is not a byte array"),
            )),
        }
    }

    fn numbers<const N: usize>(&self, tag: u16) -> Result<[f64; N], ParseFail> {
        let f = self.field(tag)?;
        let stride = match f.kind {
            TYPE_SHORT => 2,
            TYPE_LONG => 4,
            TYPE_RATIONAL | TYPE_SRATIONAL => 8,
            _ => {
                return Err(ParseFail::new(
                    ReasonCode::UnsupportedFieldType,
                    format!("tag {tag} is not a numeric array"),
                ));
            }
        };
        if f.bytes.len() != N * stride {
            return Err(ParseFail::new(
                ReasonCode::UnsupportedFieldType,
                format!("tag {tag} has the wrong count"),
            ));
        }
        let mut out = [0.; N];
        for (slot, chunk) in out.iter_mut().zip(f.bytes.chunks_exact(stride)) {
            *slot = match f.kind {
                TYPE_SHORT => u16::from_le_bytes([chunk[0], chunk[1]]) as f64,
                TYPE_LONG => u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]) as f64,
                TYPE_RATIONAL | TYPE_SRATIONAL => {
                    let read = |bytes: [u8; 4]| {
                        if f.kind == TYPE_SRATIONAL {
                            i32::from_le_bytes(bytes) as f64
                        } else {
                            u32::from_le_bytes(bytes) as f64
                        }
                    };
                    let num = read(chunk[..4].try_into().unwrap());
                    let den = read(chunk[4..].try_into().unwrap());
                    if den == 0.0 {
                        return Err(ParseFail::new(
                            ReasonCode::UnsupportedFieldType,
                            format!("tag {tag} has a zero rational denominator"),
                        ));
                    }
                    num / den
                }
                _ => unreachable!(),
            };
        }
        Ok(out)
    }

    fn strip_range(&self, tag_offset: u16, tag_count: u16) -> Result<ByteRange, ParseFail> {
        let offset = self.integer(tag_offset)? as usize;
        let length = self.integer(tag_count)? as usize;
        self.data
            .get(offset..)
            .and_then(|b| b.get(..length))
            .ok_or_else(|| {
                ParseFail::new(
                    ReasonCode::FieldOffsetOutOfBounds,
                    "strip offset or length is outside the file",
                )
            })?;
        Ok(ByteRange {
            offset: offset as u64,
            length: length as u64,
        })
    }
}

// ---------------------------------------------------------------------------
// Recognition entry point.
// ---------------------------------------------------------------------------

/// Recognize an OPPO Find X9 Ultra DNG 1.4 container and locate its raw
/// plane, preview JPEG and the expected half-size ISO gain map slot.
///
/// A candidate still requires camera-profile solving and rendering validation.
pub fn recognize_find_x9_ultra_dng(data: &[u8]) -> DngRecognition {
    let mut checks: Vec<AdmissionCheck> = Vec::new();
    let mut report = DngRecognition {
        status: AdmissionStatus::Rejected,
        make: None,
        model: None,
        dng_version: None,
        orientation: None,
        raw_plane: ResourceReport::default(),
        preview: ResourceReport::default(),
        gain_map: GainMapReport {
            expected_channel_counts: [1, 3],
            ..Default::default()
        },
        exif_ifd_present: false,
        checks: Vec::new(),
    };

    let root = match Directory::root(data) {
        Ok(d) => d,
        Err(e) => {
            checks.push(AdmissionCheck::fail(e.code, e.message, None));
            report.checks = checks;
            return report;
        }
    };

    // The DNG ExifIFD is distinct from the embedded JPEG Exif APP1.
    let mut visited = vec![root.ifd_offset];
    let exif_ifd = match root.resolve_child(TAG_EXIF_IFD, &mut visited) {
        Ok(d) => d,
        Err(e) => {
            checks.push(AdmissionCheck::fail(e.code, e.message, None));
            report.checks = checks;
            return report;
        }
    };
    report.exif_ifd_present = exif_ifd.is_some();

    // Identity: DNG version, make, model.
    match root.bytes(TAG_DNG_VERSION) {
        Ok(v) if v == EXPECTED_DNG_VERSION.as_slice() => {
            report.dng_version = Some(v.to_vec());
            checks.push(AdmissionCheck::pass(ReasonCode::DngVersionMismatch, None));
        }
        Ok(v) => checks.push(AdmissionCheck::fail(
            ReasonCode::DngVersionMismatch,
            "expected DNG version 1.4.0.0",
            Some(json!({
                "length": v.len(),
                "actual": (v.len() == EXPECTED_DNG_VERSION.len()).then_some(v),
                "expected": EXPECTED_DNG_VERSION,
            })),
        )),
        Err(_) => checks.push(AdmissionCheck::fail(
            ReasonCode::DngVersionMismatch,
            "DNG version tag 50706 is absent; not a DNG 1.4 container",
            None,
        )),
    }

    match root.bytes(TAG_MAKE) {
        Ok(v) if v == EXPECTED_MAKE => {
            report.make = Some(cstr(v));
            checks.push(AdmissionCheck::pass(ReasonCode::VendorMismatch, None));
        }
        Ok(v) => checks.push(AdmissionCheck::fail(
            ReasonCode::VendorMismatch,
            "expected camera make OPPO",
            Some(json!({ "length": v.len(), "actual": (v.len() <= MAX_REPORTED_NAME_BYTES).then(|| cstr(v)) })),
        )),
        Err(_) => checks.push(AdmissionCheck::fail(
            ReasonCode::VendorMismatch,
            "camera make tag 271 is absent",
            None,
        )),
    }

    match root.bytes(TAG_MODEL) {
        Ok(v) if v == EXPECTED_MODEL => {
            report.model = Some(cstr(v));
            checks.push(AdmissionCheck::pass(ReasonCode::ModelMismatch, None));
        }
        Ok(v) => checks.push(AdmissionCheck::fail(
            ReasonCode::ModelMismatch,
            "expected camera model OPPO Find X9 Ultra",
            Some(json!({ "length": v.len(), "actual": (v.len() <= MAX_REPORTED_NAME_BYTES).then(|| cstr(v)) })),
        )),
        Err(_) => checks.push(AdmissionCheck::fail(
            ReasonCode::ModelMismatch,
            "camera model tag 272 is absent",
            None,
        )),
    }

    // Orientation: root IFD tag 274, accepted 1 or 6.
    match root.integer(TAG_ORIENTATION) {
        Ok(o) if matches!(o, 1 | 6) => {
            report.orientation = Some(o);
            checks.push(AdmissionCheck::pass(
                ReasonCode::OrientationUnsupported,
                Some(json!({ "orientation": o })),
            ));
        }
        Ok(o) => checks.push(AdmissionCheck::fail(
            ReasonCode::OrientationUnsupported,
            format!("orientation {o} is neither 1 nor 6"),
            Some(json!({ "orientation": o })),
        )),
        Err(e) => checks.push(AdmissionCheck::fail(e.code, e.message, None)),
    }

    // Preview geometry and container-level codec/photometric checks.
    let root_w = root.integer(TAG_IMAGE_WIDTH).ok();
    let root_h = root.integer(TAG_IMAGE_HEIGHT).ok();
    match root.integer(TAG_COMPRESSION) {
        Ok(c) if c == COMPRESSION_JPEG as u32 => {
            checks.push(AdmissionCheck::pass(
                ReasonCode::PreviewCompressionUnsupported,
                None,
            ));
        }
        Ok(c) => checks.push(AdmissionCheck::fail(
            ReasonCode::PreviewCompressionUnsupported,
            format!("preview compression {c} is not JPEG (7)"),
            Some(json!({ "compression": c })),
        )),
        Err(e) => checks.push(AdmissionCheck::fail(e.code, e.message, None)),
    }
    match root.integer(TAG_PHOTOMETRIC) {
        Ok(p) if p == PREVIEW_PHOTOMETRIC_YCBCR as u32 => {
            checks.push(AdmissionCheck::pass(
                ReasonCode::PreviewPhotometricUnsupported,
                None,
            ));
        }
        Ok(p) => checks.push(AdmissionCheck::fail(
            ReasonCode::PreviewPhotometricUnsupported,
            format!("preview photometric {p} is not YCbCr (6)"),
            Some(json!({ "photometric": p })),
        )),
        Err(e) => checks.push(AdmissionCheck::fail(e.code, e.message, None)),
    }

    // Preview strip: bounded in file. The actual JPEG frame, MPF second image,
    // ISO parameters, color space and orientation are validated in
    // [`analyze_preview_jpeg`]; an SOI marker alone is not admission.
    let preview_bytes: &[u8] = match root.strip_range(TAG_STRIP_OFFSETS, TAG_STRIP_BYTE_COUNTS) {
        Ok(range) => {
            report.preview.range = Some(range);
            report.preview_range(data, range)
        }
        Err(e) => {
            checks.push(AdmissionCheck::fail(e.code, e.message, None));
            &[]
        }
    };

    // Raw plane SubIFD.
    let raw = match root.resolve_child(TAG_SUB_IFD, &mut visited) {
        Ok(Some(d)) => Some(d),
        Ok(None) => {
            checks.push(AdmissionCheck::fail(
                ReasonCode::RawSubIfdMissing,
                "SubIFD (tag 330) reference is absent".to_string(),
                None,
            ));
            None
        }
        Err(e) => {
            checks.push(AdmissionCheck::fail(e.code, e.message, None));
            None
        }
    };

    let mut raw_w = None;
    let mut raw_h = None;
    if let Some(raw) = raw.as_ref() {
        raw_w = raw.integer(TAG_IMAGE_WIDTH).ok();
        raw_h = raw.integer(TAG_IMAGE_HEIGHT).ok();
        if let (Some(w), Some(h)) = (raw_w, raw_h) {
            report.raw_plane.geometry = Some((w, h));
        }

        check_raw_photometric(raw, &mut checks);
        check_raw_bits(raw, &mut checks);
        check_raw_compression(raw, &mut checks);
        check_raw_channel_count(raw, &mut checks);
        check_raw_cfa(raw, &mut checks);
        check_raw_geometry(raw_w, raw_h, &mut checks);

        match raw.strip_range(TAG_STRIP_OFFSETS, TAG_STRIP_BYTE_COUNTS) {
            Ok(range)
                if range.length == 0
                    || range.offset < 8
                    || report.preview.range.is_some_and(|preview| {
                        range.offset < preview.offset + preview.length
                            && preview.offset < range.offset + range.length
                    }) =>
            {
                let message = "RAW strip is empty or overlaps the TIFF header or preview";
                report.raw_plane.note = Some(message.into());
                checks.push(AdmissionCheck::fail(
                    ReasonCode::RawStripInvalid,
                    message,
                    Some(range.to_json()),
                ));
            }
            Ok(range) => {
                report.raw_plane.located = true;
                report.raw_plane.range = Some(range);
            }
            Err(e) => {
                report.raw_plane.note = Some(e.message.clone());
                checks.push(AdmissionCheck::fail(e.code, e.message, None));
            }
        }

        if let Err(e) = raw.resolve_child(TAG_SUB_IFD, &mut visited) {
            checks.push(AdmissionCheck::fail(e.code, e.message, None));
        }
    }

    // Camera profile / dual illuminant (root IFD, upstream profile layout).
    check_dual_illuminant(&root, &mut checks);
    check_profile_transforms(&root, &mut checks);
    check_profile_exposure(&root, &mut checks);
    check_profile_neutral(&root, &mut checks);
    check_profile_matrices(&root, &mut checks);

    // Expected half-size ISO gain map, carried inside the preview dual-layer
    // JPEG. Channel counts: one parameter channel, or three RGB channels that
    // share one parameter set.
    if let (Some(w), Some(h)) = (raw_w.or(root_w), raw_h.or(root_h)) {
        if w > 0 && h > 0 {
            report.gain_map.expected_half_size = Some((w / 2, h / 2));
        }
    }
    let check = analyze_preview_jpeg(preview_bytes, root_w.zip(root_h), &mut report);
    report.gain_map.state = check.state;
    if check.state == CheckState::Fail {
        report.gain_map.reason_code = Some(check.code);
        report.gain_map.note = Some(check.message.clone());
    }
    checks.push(check);

    // Solving the camera-to-XYZ profile needs a real Find X9 Ultra sample.
    checks.push(AdmissionCheck::deferred(
        ReasonCode::DeferredProfileMatrixSolve,
    ));

    let hard_fail = checks.iter().any(|c| c.state == CheckState::Fail);
    report.status = if hard_fail {
        AdmissionStatus::Rejected
    } else {
        AdmissionStatus::Candidate
    };
    report.checks = checks;
    report
}

impl DngRecognition {
    fn preview_range<'a>(&self, data: &'a [u8], range: ByteRange) -> &'a [u8] {
        data.get(range.offset as usize..)
            .and_then(|b| b.get(..range.length as usize))
            .unwrap_or(&[])
    }
}

fn check_raw_photometric(raw: &Directory, checks: &mut Vec<AdmissionCheck>) {
    match raw.integer(TAG_PHOTOMETRIC) {
        Ok(p) if p == RAW_PHOTOMETRIC_CFA as u32 => {
            checks.push(AdmissionCheck::pass(
                ReasonCode::RawPhotometricUnsupported,
                None,
            ));
        }
        Ok(p) => checks.push(AdmissionCheck::fail(
            ReasonCode::RawPhotometricUnsupported,
            format!("raw photometric {p} is not CFA (32803)"),
            Some(json!({ "photometric": p })),
        )),
        Err(e) => checks.push(AdmissionCheck::fail(e.code, e.message, None)),
    }
}

fn check_raw_bits(raw: &Directory, checks: &mut Vec<AdmissionCheck>) {
    match raw.integer(TAG_BITS_PER_SAMPLE) {
        Ok(b) if b == RAW_BITS_PER_SAMPLE as u32 => {
            checks.push(AdmissionCheck::pass(
                ReasonCode::RawBitDepthUnsupported,
                None,
            ));
        }
        Ok(b) => checks.push(AdmissionCheck::fail(
            ReasonCode::RawBitDepthUnsupported,
            format!("raw bits per sample {b} is not 16"),
            Some(json!({ "bits_per_sample": b })),
        )),
        Err(e) => checks.push(AdmissionCheck::fail(e.code, e.message, None)),
    }
}

fn check_raw_compression(raw: &Directory, checks: &mut Vec<AdmissionCheck>) {
    match raw.integer(TAG_COMPRESSION) {
        Ok(c) if c == COMPRESSION_JPEG as u32 => {
            checks.push(AdmissionCheck::pass(
                ReasonCode::RawCompressionUnsupported,
                None,
            ));
        }
        Ok(c) => checks.push(AdmissionCheck::fail(
            ReasonCode::RawCompressionUnsupported,
            format!("raw compression {c} is not JPEG (7)"),
            Some(json!({ "compression": c })),
        )),
        Err(e) => checks.push(AdmissionCheck::fail(e.code, e.message, None)),
    }
}

fn check_raw_channel_count(raw: &Directory, checks: &mut Vec<AdmissionCheck>) {
    match raw.integer(TAG_SAMPLES_PER_PIXEL) {
        Ok(n) if n == RAW_SAMPLES_PER_PIXEL as u32 => {
            checks.push(AdmissionCheck::pass(
                ReasonCode::RawChannelCountUnsupported,
                None,
            ));
        }
        Ok(n) => checks.push(AdmissionCheck::fail(
            ReasonCode::RawChannelCountUnsupported,
            format!("raw samples per pixel {n} is not 1"),
            Some(json!({ "samples_per_pixel": n })),
        )),
        Err(e) => checks.push(AdmissionCheck::fail(e.code, e.message, None)),
    }
}

fn check_raw_cfa(raw: &Directory, checks: &mut Vec<AdmissionCheck>) {
    let repeat = raw.numbers::<2>(TAG_CFA_REPEAT_DIM);
    match repeat {
        Ok([w, h]) if w == 2. && h == 2. => {}
        Ok([w, h]) => checks.push(AdmissionCheck::fail(
            ReasonCode::RawCfaPatternUnsupported,
            format!("CFA repeat dims [{w},{h}] are not [2,2]"),
            Some(json!({ "repeat": [w, h] })),
        )),
        Err(e) => checks.push(AdmissionCheck::fail(e.code, e.message, None)),
    }

    match raw.bytes(TAG_CFA_PATTERN) {
        Ok(p) if p == CFA_PATTERN_BGGR.as_slice() => {
            checks.push(AdmissionCheck::pass(
                ReasonCode::RawCfaPatternUnsupported,
                None,
            ));
        }
        Ok(p) => checks.push(AdmissionCheck::fail(
            ReasonCode::RawCfaPatternUnsupported,
            "expected a 2x2 BGGR pattern",
            Some(json!({ "length": p.len(), "pattern": (p.len() == CFA_PATTERN_BGGR.len()).then_some(p) })),
        )),
        Err(e) => checks.push(AdmissionCheck::fail(e.code, e.message, None)),
    }

    let plane_color = raw.bytes(TAG_CFA_PLANE_COLOR);
    let layout_ok = match plane_color {
        Ok(c) if c == CFA_PLANE_COLOR_RGB.as_slice() => true,
        Ok(c) => {
            checks.push(AdmissionCheck::fail(
                ReasonCode::RawCfaLayoutUnsupported,
                "expected RGB plane colors",
                Some(json!({ "length": c.len(), "plane_color": (c.len() == CFA_PLANE_COLOR_RGB.len()).then_some(c) })),
            ));
            false
        }
        Err(e) => {
            checks.push(AdmissionCheck::fail(e.code, e.message, None));
            false
        }
    };
    match raw.integer(TAG_CFA_LAYOUT) {
        Ok(l) if l == CFA_LAYOUT_INTERLEAVED as u32 && layout_ok => {
            checks.push(AdmissionCheck::pass(
                ReasonCode::RawCfaLayoutUnsupported,
                None,
            ));
        }
        Ok(l) if layout_ok => checks.push(AdmissionCheck::fail(
            ReasonCode::RawCfaLayoutUnsupported,
            format!("CFA layout {l} is not interleaved (1)"),
            Some(json!({ "layout": l })),
        )),
        Err(e) if layout_ok => checks.push(AdmissionCheck::fail(e.code, e.message, None)),
        _ => {}
    }

    // This camera layout uses linear RAW values without a lookup table.
    if raw.has(TAG_LINEARIZATION_TABLE) {
        checks.push(AdmissionCheck::fail(
            ReasonCode::RawCfaLayoutUnsupported,
            "unsupported LinearizationTable (50712)",
            None,
        ));
    }

    // Required black/white level tags (upstream 7ede8c74 layout).
    check_black_white_levels(raw, checks);
}

// DNG 1.4 defines the horizontal and vertical delta counts over ActiveArea.
// A camera that omits ActiveArea uses its entire stored RAW plane.
fn active_size(raw: &Directory) -> Option<(u32, u32)> {
    let w = raw.integer(TAG_IMAGE_WIDTH).ok()?;
    let h = raw.integer(TAG_IMAGE_HEIGHT).ok()?;
    let Some(area) = raw.tags.get(&TAG_ACTIVE_AREA) else {
        return Some((w, h));
    };
    if !matches!(area.kind, TYPE_SHORT | TYPE_LONG) {
        return None;
    }
    let [top, left, bottom, right] = raw.numbers::<4>(TAG_ACTIVE_AREA).ok()?.map(|x| x as u32);
    (left < right && right <= w && top < bottom && bottom <= h)
        .then(|| (right - left, bottom - top))
}

fn check_black_white_levels(raw: &Directory, checks: &mut Vec<AdmissionCheck>) {
    for (tag, code, valid, expected) in [
        (
            TAG_BLACK_LEVEL_REPEAT_DIM,
            ReasonCode::BlackLevelRepeatDimInvalid,
            raw.numbers::<2>(TAG_BLACK_LEVEL_REPEAT_DIM).ok() == Some([2., 2.]),
            "BlackLevelRepeatDim [2, 2]",
        ),
        (
            TAG_BLACK_LEVEL,
            ReasonCode::BlackLevelInvalid,
            raw.numbers::<4>(TAG_BLACK_LEVEL).ok() == Some([0.; 4]),
            "BlackLevel [0, 0, 0, 0]",
        ),
        (
            TAG_WHITE_LEVEL,
            ReasonCode::WhiteLevelInvalid,
            raw.integer(TAG_WHITE_LEVEL).ok() == Some(65535),
            "WhiteLevel 65535",
        ),
    ] {
        let details = Some(json!({ "tag": tag }));
        checks.push(if valid {
            AdmissionCheck::pass(code, details)
        } else {
            AdmissionCheck::fail(code, format!("expected {expected}"), details)
        });
    }
    if !raw.has(TAG_BLACK_LEVEL_DELTA_H) && !raw.has(TAG_BLACK_LEVEL_DELTA_V) {
        return;
    }
    let Some((width, height)) = active_size(raw) else {
        checks.push(AdmissionCheck::fail(
            ReasonCode::BlackLevelInvalid,
            "invalid active area for the black level deltas",
            Some(json!({ "tag": TAG_ACTIVE_AREA })),
        ));
        return;
    };
    for (tag, count) in [
        (TAG_BLACK_LEVEL_DELTA_H, width),
        (TAG_BLACK_LEVEL_DELTA_V, height),
    ] {
        let Some(field) = raw.tags.get(&tag) else {
            continue;
        };
        let zero = field.kind == TYPE_SRATIONAL
            && field.count == count
            && field
                .bytes
                .chunks_exact(8)
                .all(|r| r[..4] == [0; 4] && r[4..] != [0; 4]);
        if !zero {
            checks.push(AdmissionCheck::fail(
                ReasonCode::BlackLevelInvalid,
                format!("expected {count} zero black level deltas for tag {tag}"),
                Some(json!({ "tag": tag, "count": field.count })),
            ));
        }
    }
}

fn check_raw_geometry(w: Option<u32>, h: Option<u32>, checks: &mut Vec<AdmissionCheck>) {
    let (Some(w), Some(h)) = (w, h) else {
        checks.push(AdmissionCheck::fail(
            ReasonCode::RawGeometryInvalid,
            "raw width or height is missing",
            None,
        ));
        return;
    };
    let in_range = (MIN_WIDTH..=MAX_WIDTH).contains(&w)
        && (MIN_HEIGHT..=MAX_HEIGHT).contains(&h)
        && w % 2 == 0
        && h % 2 == 0;
    let aspect = in_range && (3 * w).abs_diff(4 * h) <= w / 64;
    if in_range && aspect {
        checks.push(AdmissionCheck::pass(
            ReasonCode::RawGeometryInvalid,
            Some(json!({ "geometry": [w, h] })),
        ));
    } else {
        checks.push(AdmissionCheck::fail(
            ReasonCode::RawGeometryInvalid,
            format!("raw geometry {w}x{h} is outside the accepted range or aspect"),
            Some(json!({ "geometry": [w, h], "in_range": in_range, "aspect_ok": aspect })),
        ));
    }
}

// ---------------------------------------------------------------------------
// Real dual-layer JPEG preview / gain-map inspection.
// ---------------------------------------------------------------------------

/// Collect every APP2 segment whose payload starts with `prefix`.
fn app2_payloads<'a>(img: &'a JpegImage, data: &'a [u8], prefix: &[u8]) -> Vec<&'a [u8]> {
    img.segments
        .iter()
        .filter(|segment| segment.marker == 0xe2)
        .filter_map(|segment| data.get(segment.payload.clone()))
        .filter(|payload| payload.strip_prefix(prefix).is_some())
        .map(|payload| &payload[prefix.len()..])
        .collect()
}

fn primary_exif_orientation(img: &JpegImage, data: &[u8]) -> Option<u32> {
    let tiff = img
        .segments
        .iter()
        .filter(|s| s.marker == 0xe1)
        .find_map(|s| data.get(s.payload.clone())?.strip_prefix(b"Exif\0\0"))?;
    crate::exif::explicit_tiff_orientation(tiff).ok().flatten()
}

fn icc_is_display_p3(profile: &[u8]) -> bool {
    if crate::jpeg_color::validate_rgb_icc(profile).is_err() || &profile[20..24] != b"XYZ " {
        return false;
    }
    // validate_rgb_icc has already checked the complete table and tag extents.
    let read = |p| u32::from_be_bytes(profile[p..p + 4].try_into().unwrap()) as usize;
    let tag = |signature: &[u8; 4]| {
        let pos = (0..read(128))
            .map(|i| 132 + 12 * i)
            .find(|&p| &profile[p..p + 4] == signature)?;
        let start = read(pos + 4);
        Some(&profile[start..start + read(pos + 8)])
    };
    // Display P3 is a D65 space. ICC colorants are already adapted to the D50
    // profile connection space, with signed s15Fixed16 XYZ after the type header.
    for (name, expected) in [
        (b"rXYZ", [0.5151, 0.2412, -0.00105]),
        (b"gXYZ", [0.2920, 0.6922, 0.0419]),
        (b"bXYZ", [0.1571, 0.0666, 0.7841]),
        (b"wtpt", [0.9642, 1.0, 0.8249]),
    ] {
        let Some(xyz) = tag(name) else { return false };
        if xyz.len() != 20 || &xyz[..4] != b"XYZ " || !icc_fixed_match(&xyz[8..], &expected) {
            return false;
        }
    }
    [b"rTRC", b"gTRC", b"bTRC"]
        .into_iter()
        .all(|name| tag(name).is_some_and(icc_srgb_curve))
}

fn icc_fixed_match(data: &[u8], expected: &[f64]) -> bool {
    data.len() == 4 * expected.len()
        && data.chunks_exact(4).zip(expected).all(|(v, target)| {
            let value = i32::from_be_bytes(v.try_into().unwrap()) as f64 / 65536.;
            (value - target).abs() < 0.002
        })
}

fn icc_srgb_curve(curve: &[u8]) -> bool {
    if curve.len() < 12 {
        return false;
    }
    match &curve[..4] {
        b"para" => {
            let params = [2.4, 1. / 1.055, 0.055 / 1.055, 1. / 12.92, 0.04045, 0., 0.];
            match u16::from_be_bytes([curve[8], curve[9]]) {
                3 => icc_fixed_match(&curve[12..], &params[..5]),
                4 => icc_fixed_match(&curve[12..], &params),
                _ => false,
            }
        }
        b"curv" => {
            let count = u32::from_be_bytes(curve[8..12].try_into().unwrap()) as usize;
            count > 2
                && curve.len() == 12 + 2 * count
                && curve[12..].chunks_exact(2).enumerate().all(|(i, bytes)| {
                    let x = i as f64 / (count - 1) as f64;
                    let y = u16::from_be_bytes([bytes[0], bytes[1]]) as f64 / 65535.;
                    (crate::apple_log::srgb_to_linear(x) - y).abs() < 0.003
                })
        }
        _ => false,
    }
}

/// Each restart marker contributes exactly one non-FF byte, regardless of
/// prefix padding. Any extra non-FF byte, including the 00 in FF 00, is data.
fn has_scan_data(image: &JpegImage, preview: &[u8]) -> bool {
    image
        .segments
        .iter()
        .filter(|s| s.marker == 0xda)
        .zip(&image.scans)
        .any(|(sos, scan)| {
            preview[sos.range.end..scan.range.end]
                .iter()
                .filter(|&&byte| byte != 0xff)
                .nth(scan.restart_marker_count)
                .is_some()
        })
}

/// Analyze the preview strip as a real dual-layer JPEG and populate the preview
/// and gain-map reports. Every failure emits a stable reason code.
fn analyze_preview_jpeg(
    preview: &[u8],
    declared_size: Option<(u32, u32)>,
    report: &mut DngRecognition,
) -> AdmissionCheck {
    if preview.is_empty() {
        return AdmissionCheck::fail(
            ReasonCode::PreviewJpegMissing,
            "preview strip is empty",
            None,
        );
    }
    if !preview.starts_with(&[0xFF, 0xD8]) {
        return AdmissionCheck::fail(
            ReasonCode::PreviewJpegMissing,
            "preview strip does not start with a JPEG SOI marker",
            None,
        );
    }

    let primary = match scan_jpeg_image_at(preview, 0) {
        Ok(image) => image,
        Err(error) => {
            return AdmissionCheck::fail(
                ReasonCode::PreviewJpegInvalid,
                format!("preview JPEG does not parse: {error}"),
                None,
            );
        }
    };

    if !has_scan_data(&primary, preview) {
        return AdmissionCheck::fail(
            ReasonCode::PreviewJpegInvalid,
            "preview JPEG has no image scan data",
            None,
        );
    }
    let primary_frame = &primary.frame;
    let primary_components = primary_frame.component_count();
    if primary_components != 3 || primary_frame.precision != 8 {
        return AdmissionCheck::fail(
            ReasonCode::PreviewJpegInvalid,
            "expected an 8-bit preview JPEG with three components",
            Some(json!({ "components": primary_components })),
        );
    }
    report.preview.located = true;
    let actual = (primary_frame.width as u32, primary_frame.height as u32);
    report.preview.geometry = Some(actual);
    if declared_size != Some(actual) || report.raw_plane.geometry != Some(actual) {
        return AdmissionCheck::fail(
            ReasonCode::PreviewNotFullSize,
            "JPEG frame size must match both preview IFD and raw plane",
            Some(
                json!({ "preview": actual, "ifd": declared_size, "raw": report.raw_plane.geometry }),
            ),
        );
    }
    report.preview.components = Some(primary_components as u32);

    // MPF second image.
    let mut indexes = primary
        .segments
        .iter()
        .filter(|s| s.marker == 0xe2)
        .filter_map(|s| {
            let tiff = preview
                .get(s.payload.clone())?
                .strip_prefix(MPF_APP2_IDENTIFIER)?;
            Some((s.payload.start + MPF_APP2_IDENTIFIER.len(), tiff))
        });
    let Some((mpf_tiff_start, mpf_tiff)) = indexes.next() else {
        return AdmissionCheck::fail(
            ReasonCode::GainMapMissing,
            "primary JPEG carries no MPF index",
            None,
        );
    };
    if indexes.next().is_some() {
        return AdmissionCheck::fail(
            ReasonCode::GainMapMpfInvalid,
            "primary JPEG carries multiple MPF indexes",
            None,
        );
    }

    let mp_index = match parse_mp_index(mpf_tiff) {
        Ok(index) => index,
        Err(error) => {
            return AdmissionCheck::fail(
                ReasonCode::GainMapMpfInvalid,
                format!("MPF index is corrupt: {error}"),
                None,
            );
        }
    };

    let [base, gain] = mp_index.entries.as_slice() else {
        return AdmissionCheck::fail(
            ReasonCode::GainMapMpfInvalid,
            format!(
                "MPF describes {} images, expected 2",
                mp_index.entries.len()
            ),
            None,
        );
    };
    // Match the same two adjacent images as index_dual_layer_jpeg. The MPF
    // offset counts from its TIFF header, while the report uses file offsets.
    let gain_start = primary.range.end;
    if base.data_offset != 0
        || base.image_size as usize != primary.range.len()
        || gain.data_offset as usize != gain_start - mpf_tiff_start
        || gain.image_size as usize != preview.len() - gain_start
        || gain.image_size == 0
    {
        return AdmissionCheck::fail(
            ReasonCode::GainMapMpfInvalid,
            "MPF entries must describe the complete primary JPEG and one adjacent gain image",
            None,
        );
    }

    let gain_image = match scan_jpeg_image_at(preview, gain_start) {
        Ok(image) => image,
        Err(error) => {
            return AdmissionCheck::fail(
                ReasonCode::GainMapMpfInvalid,
                format!("second JPEG does not parse: {error}"),
                None,
            );
        }
    };
    if !has_scan_data(&gain_image, preview) {
        return AdmissionCheck::fail(
            ReasonCode::GainMapMpfInvalid,
            "second JPEG has no image scan data",
            None,
        );
    }
    if gain_image.range.end != preview.len() {
        return AdmissionCheck::fail(
            ReasonCode::GainMapMpfInvalid,
            "MPF second image size does not match the actual JPEG boundary",
            None,
        );
    }

    report.gain_map.range = report.preview.range.map(|strip| ByteRange {
        offset: strip.offset + gain_start as u64,
        length: gain_image.range.len() as u64,
    });
    report.gain_map.located_in_preview_jpeg = true;
    let gain_frame = &gain_image.frame;
    let gain_components = gain_frame.component_count();
    if !matches!(gain_components, 1 | 3) || gain_frame.precision != 8 {
        return AdmissionCheck::fail(
            ReasonCode::GainMapIsoInvalid,
            "expected an 8-bit gain-map JPEG with one or three components",
            None,
        );
    }

    // Half-size relationship, in coded (stored) order. Orientation 6 swaps
    // display width/height; the recognizer compares stored dimensions here and
    // defers display-orientation remapping to the converter.
    let half_w = primary_frame.width as u32 / 2;
    let half_h = primary_frame.height as u32 / 2;
    if (gain_frame.width as u32 * 2, gain_frame.height as u32 * 2) != actual {
        return AdmissionCheck::fail(
            ReasonCode::GainMapHalfSizeMismatch,
            format!(
                "gain-map frame {}x{} is not half the preview {}x{}",
                gain_frame.width, gain_frame.height, primary_frame.width, primary_frame.height
            ),
            Some(json!({
                "gain": [gain_frame.width as u32, gain_frame.height as u32],
                "expected": [half_w, half_h],
            })),
        );
    }
    report.gain_map.geometry = Some((gain_frame.width as u32, gain_frame.height as u32));

    // The primary image declares the ISO version. Only the gain image
    // contains the actual parameter group.
    let declarations = app2_payloads(&primary, preview, ISO_GAIN_MAP_APP2_IDENTIFIER);
    let iso_payloads = app2_payloads(&gain_image, preview, ISO_GAIN_MAP_APP2_IDENTIFIER);
    if declarations.is_empty() || iso_payloads.is_empty() {
        return AdmissionCheck::fail(
            ReasonCode::GainMapIsoMissing,
            "both primary ISO declaration and gain-map parameters are required",
            Some(json!({"primary": declarations.len(), "gain": iso_payloads.len()})),
        );
    }
    if !matches!(declarations.as_slice(), [[0, 0, _, _]]) || iso_payloads.len() != 1 {
        return AdmissionCheck::fail(
            ReasonCode::GainMapIsoInvalid,
            "expected one ISO version declaration and one gain-map payload",
            None,
        );
    }
    let iso_payload = iso_payloads[0];
    let metadata = match parse_iso(iso_payload) {
        Ok(metadata) => metadata,
        Err(error) => {
            return AdmissionCheck::fail(
                ReasonCode::GainMapIsoInvalid,
                format!("ISO gain-map parameters are invalid: {error}"),
                None,
            );
        }
    };

    // parse_iso checks the rational headrooms before conversion. They must
    // also be distinguishable at the precision used by the renderer.
    if metadata.floats[17] <= metadata.floats[16] {
        return AdmissionCheck::fail(
            ReasonCode::GainMapIsoInvalid,
            "gain map has no usable HDR headroom",
            None,
        );
    }

    // RGB gain pixels share one parameter set, just like a grayscale map.
    if iso_payload[4] & 0x80 != 0 {
        return AdmissionCheck::fail(
            ReasonCode::GainMapIsoInvalid,
            "expected a single shared ISO parameter group",
            Some(json!({"parameter_groups": 3})),
        );
    }
    report.gain_map.channel_count = Some(gain_components as u32);

    // Base color space declaration must match the base Display P3 preview.
    if !metadata.use_base_color_space {
        return AdmissionCheck::fail(
            ReasonCode::GainMapColorSpaceUnsupported,
            "gain map declares an alternate color space rather than the base space",
            None,
        );
    }

    // Preview ICC must identify Display P3.
    let primary_icc = match primary.icc_profile(preview) {
        Ok(profile) => profile,
        Err(error) => {
            return AdmissionCheck::fail(
                ReasonCode::PreviewColorSpaceUnsupported,
                format!("preview ICC is invalid: {error}"),
                None,
            );
        }
    };
    let Some(primary_icc) = primary_icc else {
        return AdmissionCheck::fail(
            ReasonCode::PreviewColorSpaceUnsupported,
            "preview JPEG carries no ICC profile",
            None,
        );
    };
    if !icc_is_display_p3(&primary_icc) {
        return AdmissionCheck::fail(
            ReasonCode::PreviewColorSpaceUnsupported,
            "preview ICC does not identify Display P3",
            None,
        );
    }

    // Orientation: primary Exif orientation must match the DNG container.
    let preview_orientation = primary_exif_orientation(&primary, preview);
    if preview_orientation.is_none() || preview_orientation != report.orientation {
        return AdmissionCheck::fail(
            ReasonCode::OrientationMismatch,
            "an explicit preview Exif orientation matching the DNG orientation is required",
            Some(json!({ "preview": preview_orientation, "container": report.orientation })),
        );
    }

    AdmissionCheck::pass(
        ReasonCode::GainMapMissing,
        Some(json!({
            "preview": [primary_frame.width as u32, primary_frame.height as u32],
            "gain": [gain_frame.width as u32, gain_frame.height as u32],
            "components": gain_components,
            "parameter_groups": 1,
            "orientation": preview_orientation,
        })),
    )
}

fn check_dual_illuminant(root: &Directory, checks: &mut Vec<AdmissionCheck>) {
    let i1 = root.integer(TAG_PROFILE_ILLUMINANT1);
    let i2 = root.integer(TAG_PROFILE_ILLUMINANT2);
    match (i1, i2) {
        (Ok(a), Ok(b)) if a == ILLUMINANT_D65 as u32 && b == ILLUMINANT_A as u32 => {
            checks.push(AdmissionCheck::pass(
                ReasonCode::DualIlluminantMissing,
                Some(json!({ "illuminants": [a, b] })),
            ));
        }
        (Ok(a), Ok(b)) => checks.push(AdmissionCheck::fail(
            ReasonCode::DualIlluminantMissing,
            format!("illuminants [{a},{b}] are not D65 (21) + A (17)"),
            Some(json!({ "illuminants": [a, b] })),
        )),
        _ => checks.push(AdmissionCheck::fail(
            ReasonCode::DualIlluminantMissing,
            "profile illuminant tags 50778/50779 are missing",
            None,
        )),
    }
}

fn check_profile_transforms(root: &Directory, checks: &mut Vec<AdmissionCheck>) {
    let mut unsupported = Vec::new();
    for tag in TAG_UNSUPPORTED_PROFILE_TAGS {
        if root.has(tag) {
            unsupported.push(tag);
        }
    }
    if root.has(TAG_PROFILE_EXTENSION_FLAG)
        && !matches!(root.integer(TAG_PROFILE_EXTENSION_FLAG), Ok(0))
    {
        unsupported.push(TAG_PROFILE_EXTENSION_FLAG);
    }
    if unsupported.is_empty() {
        checks.push(AdmissionCheck::pass(
            ReasonCode::ProfileTransformUnsupported,
            None,
        ));
    } else {
        checks.push(AdmissionCheck::fail(
            ReasonCode::ProfileTransformUnsupported,
            format!("unsupported profile transform tags present: {unsupported:?}"),
            Some(json!({ "tags": unsupported })),
        ));
    }
}

fn check_profile_exposure(root: &Directory, checks: &mut Vec<AdmissionCheck>) {
    match root.numbers::<1>(TAG_EXPOSURE_EV) {
        Ok([ev]) if (-16.0..=16.0).contains(&ev) => {
            checks.push(AdmissionCheck::pass(
                ReasonCode::ProfileExposureOutOfRange,
                Some(json!({ "exposure_ev": ev })),
            ));
        }
        Ok([ev]) => checks.push(AdmissionCheck::fail(
            ReasonCode::ProfileExposureOutOfRange,
            format!("exposure EV {ev} is outside [-16, 16]"),
            Some(json!({ "exposure_ev": ev })),
        )),
        Err(e) => checks.push(AdmissionCheck::fail(e.code, e.message, None)),
    }
}

fn check_profile_neutral(root: &Directory, checks: &mut Vec<AdmissionCheck>) {
    match root.numbers::<3>(TAG_AS_SHOT_NEUTRAL) {
        Ok(n) if n.iter().all(|v| *v > 0. && v.is_finite()) => {
            checks.push(AdmissionCheck::pass(
                ReasonCode::ProfileNeutralInvalid,
                Some(json!({ "neutral": n })),
            ));
        }
        Ok(n) => checks.push(AdmissionCheck::fail(
            ReasonCode::ProfileNeutralInvalid,
            format!("AsShotNeutral {n:?} is not a positive finite triplet"),
            Some(json!({ "neutral": n })),
        )),
        Err(e) => checks.push(AdmissionCheck::fail(e.code, e.message, None)),
    }
}

fn check_profile_matrices(root: &Directory, checks: &mut Vec<AdmissionCheck>) {
    let field = root.numbers::<3>(TAG_CALIBRATION_FIELD);
    match field {
        Ok([a, b, c]) if a == 1. && b == 1. && c == 1. => {}
        Ok(v) => checks.push(AdmissionCheck::fail(
            ReasonCode::ProfileMatrixMissing,
            format!("calibration field {v:?} is not [1,1,1]"),
            Some(json!({ "field": v })),
        )),
        Err(e) => checks.push(AdmissionCheck::fail(e.code, e.message, None)),
    }
    let m1 = root.numbers::<9>(TAG_COLOR_MATRIX1);
    let m2 = root.numbers::<9>(TAG_COLOR_MATRIX2);
    match (m1, m2) {
        (Ok(a), Ok(b)) if a.iter().chain(&b).all(|v| v.is_finite()) => {
            checks.push(AdmissionCheck::pass(ReasonCode::ProfileMatrixMissing, None));
        }
        _ => checks.push(AdmissionCheck::fail(
            ReasonCode::ProfileMatrixMissing,
            "camera calibration matrices 50721/50722 are missing or non-finite",
            None,
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const W: u32 = 720;
    const H: u32 = 540;

    #[derive(Clone)]
    enum Value {
        Short(u16),
        Long(u32),
        ShortArr(Vec<u16>),
        Bytes(Vec<u8>),
        Rational(Vec<(u32, u32)>),
        Double(Vec<f64>),
    }

    #[derive(Clone)]
    struct Entry {
        tag: u16,
        value: Value,
        kind_override: Option<u16>,
    }

    fn short(tag: u16, v: u16) -> Entry {
        Entry {
            tag,
            value: Value::Short(v),
            kind_override: None,
        }
    }
    fn long(tag: u16, v: u32) -> Entry {
        Entry {
            tag,
            value: Value::Long(v),
            kind_override: None,
        }
    }
    fn bytes(tag: u16, v: &[u8]) -> Entry {
        Entry {
            tag,
            value: Value::Bytes(v.to_vec()),
            kind_override: None,
        }
    }
    fn short_arr(tag: u16, v: &[u16]) -> Entry {
        Entry {
            tag,
            value: Value::ShortArr(v.to_vec()),
            kind_override: None,
        }
    }
    fn rational(tag: u16, v: &[(u32, u32)]) -> Entry {
        Entry {
            tag,
            value: Value::Rational(v.to_vec()),
            kind_override: None,
        }
    }

    impl Entry {
        fn kind(&self) -> u16 {
            self.kind_override.unwrap_or(match self.value {
                Value::Short(_) | Value::ShortArr(_) => TYPE_SHORT,
                Value::Long(_) => TYPE_LONG,
                Value::Bytes(_) => TYPE_BYTE,
                Value::Rational(_) => TYPE_RATIONAL,
                Value::Double(_) => TYPE_DOUBLE,
            })
        }
        fn count(&self) -> u32 {
            match &self.value {
                Value::Short(_) | Value::Long(_) => 1,
                Value::ShortArr(v) => v.len() as u32,
                Value::Bytes(v) => v.len() as u32,
                Value::Rational(v) => v.len() as u32,
                Value::Double(v) => v.len() as u32,
            }
        }
        fn body(&self) -> Vec<u8> {
            match &self.value {
                Value::Short(v) => v.to_le_bytes().to_vec(),
                Value::Long(v) => v.to_le_bytes().to_vec(),
                Value::ShortArr(v) => v.iter().flat_map(|x| x.to_le_bytes()).collect(),
                Value::Bytes(v) => v.clone(),
                Value::Double(v) => v.iter().flat_map(|x| x.to_le_bytes()).collect(),
                Value::Rational(v) => v
                    .iter()
                    .flat_map(|(n, d)| {
                        let mut b = n.to_le_bytes().to_vec();
                        b.extend(d.to_le_bytes());
                        b
                    })
                    .collect(),
            }
        }
    }

    struct Fixture {
        root: Vec<Entry>,
        raw: Vec<Entry>,
        exif: Vec<Entry>,
        include_exif: bool,
        include_sub_ifd: bool,
        /// Override the root SubIFD reference (self/cycle negative cases).
        sub_ifd_override: Option<u32>,
        /// Extra entries appended to the raw IFD (deeper-reference cases).
        raw_extra: Vec<Entry>,
        /// Override the raw strip offset (out-of-bounds negative case).
        raw_strip_offset_override: Option<u32>,
        preview: Vec<u8>,
        raw_strip: Vec<u8>,
    }

    fn identity_matrix() -> Vec<(u32, u32)> {
        [1u32, 0, 0, 0, 1, 0, 0, 0, 1]
            .iter()
            .map(|&v| (v, 1))
            .collect()
    }

    fn default_fixture() -> Fixture {
        Fixture {
            root: vec![
                long(TAG_IMAGE_WIDTH, W),
                long(TAG_IMAGE_HEIGHT, H),
                short(TAG_COMPRESSION, COMPRESSION_JPEG),
                short(TAG_PHOTOMETRIC, PREVIEW_PHOTOMETRIC_YCBCR),
                short(TAG_ORIENTATION, 1),
                bytes(TAG_MAKE, b"OPPO\0"),
                bytes(TAG_MODEL, b"OPPO Find X9 Ultra\0"),
                bytes(TAG_DNG_VERSION, &EXPECTED_DNG_VERSION),
                short(TAG_PROFILE_ILLUMINANT1, ILLUMINANT_D65),
                short(TAG_PROFILE_ILLUMINANT2, ILLUMINANT_A),
                rational(TAG_CALIBRATION_FIELD, &[(1, 1), (1, 1), (1, 1)]),
                rational(TAG_AS_SHOT_NEUTRAL, &[(1, 1), (1, 1), (1, 1)]),
                rational(TAG_EXPOSURE_EV, &[(0, 1)]),
                rational(TAG_COLOR_MATRIX1, &identity_matrix()),
                rational(TAG_COLOR_MATRIX2, &identity_matrix()),
            ],
            raw: vec![
                long(TAG_IMAGE_WIDTH, W),
                long(TAG_IMAGE_HEIGHT, H),
                short(TAG_BITS_PER_SAMPLE, RAW_BITS_PER_SAMPLE),
                short(TAG_COMPRESSION, COMPRESSION_JPEG),
                short(TAG_PHOTOMETRIC, RAW_PHOTOMETRIC_CFA),
                short(TAG_SAMPLES_PER_PIXEL, RAW_SAMPLES_PER_PIXEL),
                short_arr(TAG_CFA_REPEAT_DIM, &[2, 2]),
                bytes(TAG_CFA_PATTERN, &CFA_PATTERN_BGGR),
                bytes(TAG_CFA_PLANE_COLOR, &CFA_PLANE_COLOR_RGB),
                short(TAG_CFA_LAYOUT, CFA_LAYOUT_INTERLEAVED),
                short_arr(TAG_BLACK_LEVEL_REPEAT_DIM, &[2, 2]),
                short_arr(TAG_BLACK_LEVEL, &[0, 0, 0, 0]),
                short(TAG_WHITE_LEVEL, 65535),
            ],
            exif: vec![],
            include_exif: true,
            include_sub_ifd: true,
            sub_ifd_override: None,
            raw_extra: vec![],
            raw_strip_offset_override: None,
            preview: build_preview_jpeg(),
            raw_strip: vec![1, 2, 3, 4, 5, 6, 7, 8],
        }
    }

    const EXIF_UPRIGHT: [u8; 26] = [
        73, 73, 42, 0, 8, 0, 0, 0, 1, 0, 18, 1, 3, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0,
    ];

    fn build_preview_jpeg() -> Vec<u8> {
        assemble_preview(W / 2, H / 2, 3, 1, &build_p3_icc(), Some(&EXIF_UPRIGHT))
    }

    // ICC v4 matrix profile. Colorants are given in the D50 PCS and the
    // three TRC records share a single parametric sRGB curve.
    fn matrix_icc(rgb: [[i32; 3]; 3]) -> Vec<u8> {
        let mut profile = vec![0u8; 132 + 9 * 12];
        profile[8] = 4;
        profile[12..24].copy_from_slice(b"mntrRGB XYZ ");
        profile[36..40].copy_from_slice(b"acsp");
        profile[128..132].copy_from_slice(&9u32.to_be_bytes());
        let white = [0xf6d6i32, 0x10000, 0xd32d];
        for (idx, (name, xyz)) in [b"rXYZ", b"gXYZ", b"bXYZ", b"wtpt"]
            .into_iter()
            .zip(rgb.into_iter().chain([white]))
            .enumerate()
        {
            let pos = 132 + idx * 12;
            let offset = profile.len() as u32;
            profile[pos..pos + 4].copy_from_slice(name);
            profile[pos + 4..pos + 8].copy_from_slice(&offset.to_be_bytes());
            profile[pos + 8..pos + 12].copy_from_slice(&20u32.to_be_bytes());
            profile.extend_from_slice(b"XYZ \0\0\0\0");
            profile.extend(xyz.into_iter().flat_map(i32::to_be_bytes));
        }
        profile[68..80].copy_from_slice(
            &white
                .into_iter()
                .flat_map(i32::to_be_bytes)
                .collect::<Vec<_>>(),
        );
        let curve = profile.len() as u32;
        for (idx, name) in [b"rTRC", b"gTRC", b"bTRC"].into_iter().enumerate() {
            let pos = 132 + (idx + 4) * 12;
            profile[pos..pos + 4].copy_from_slice(name);
            profile[pos + 4..pos + 8].copy_from_slice(&curve.to_be_bytes());
            profile[pos + 8..pos + 12].copy_from_slice(&32u32.to_be_bytes());
        }
        profile.extend_from_slice(b"para\0\0\0\0\0\x03\0\0");
        profile.extend(
            [0x26666, 0xf2a7, 0xd59, 0x13d0, 0xa5b]
                .into_iter()
                .flat_map(i32::to_be_bytes),
        );
        for (idx, (name, text)) in [(b"desc", "Matrix"), (b"cprt", "Test")]
            .into_iter()
            .enumerate()
        {
            let pos = 132 + (idx + 7) * 12;
            let offset = profile.len() as u32;
            let n = text.len() as u32 * 2;
            profile[pos..pos + 4].copy_from_slice(name);
            profile[pos + 4..pos + 8].copy_from_slice(&offset.to_be_bytes());
            profile[pos + 8..pos + 12].copy_from_slice(&(28 + n).to_be_bytes());
            profile.extend_from_slice(b"mluc\0\0\0\0\0\0\0\x01\0\0\0\x0cenUS");
            profile.extend_from_slice(&n.to_be_bytes());
            profile.extend_from_slice(&28u32.to_be_bytes());
            profile.extend(text.encode_utf16().flat_map(u16::to_be_bytes));
        }
        let len = profile.len() as u32;
        profile[..4].copy_from_slice(&len.to_be_bytes());
        profile
    }

    fn build_p3_icc() -> Vec<u8> {
        matrix_icc([
            [0x83df, 0x3dbf, -69],
            [0x4abf, 0xb137, 0xab9],
            [0x2838, 0x110b, 0xc8b9],
        ])
    }

    fn build_non_p3_icc() -> Vec<u8> {
        matrix_icc([
            [0x6fa2, 0x38f5, 0x390],
            [0x6299, 0xb785, 0x18da],
            [0x24a0, 0xf84, 0xb6cf],
        ])
    }

    fn gray_jpeg(width: u32, height: u32, channels: u8) -> Vec<u8> {
        crate::jpeg_export::encode_jpeg_with_quality(
            width,
            height,
            channels,
            &vec![128u8; (width * height * channels as u32) as usize],
            80,
        )
        .expect("encode gray JPEG")
    }

    fn test_meta(channel_count: usize, cap_min: f32, cap_max: f32) -> crate::iso21496::IsoMeta {
        let scalar = |v: f32| vec![v; channel_count];
        crate::iso21496::IsoMeta {
            gain_map_min: scalar(-1.0),
            gain_map_max: scalar(3.0),
            gamma: scalar(1.0),
            offset_sdr: scalar(0.0),
            offset_hdr: scalar(0.0),
            hdr_capacity_min: cap_min,
            hdr_capacity_max: cap_max,
            base_rendition_is_hdr: false,
            scale: 1.0,
            channel_count,
            use_base_color_space: true,
        }
    }

    fn assemble_preview(
        gain_w: u32,
        gain_h: u32,
        channels: u8,
        groups: usize,
        icc: &[u8],
        exif_tiff: Option<&[u8]>,
    ) -> Vec<u8> {
        let primary = gray_jpeg(W, H, 3);
        let gain = gray_jpeg(gain_w, gain_h, channels);
        let meta = test_meta(groups, 1.0, 8.0);
        let static_meta = crate::jpeg_export::StaticJpegMetadata {
            exif_tiff,
            icc_profile: Some(icc),
            xmp_packet: None,
        };
        crate::jpeg_export::assemble_hdr_jpeg(&primary, &gain, &meta, static_meta)
            .expect("assemble dual-layer JPEG")
            .bytes
    }

    /// Locate the second MP entry's `image_size` and `data_offset` fields in the
    /// MPF TIFF carried by a valid assembled dual-layer JPEG. Returns absolute
    /// byte offsets into `bytes`: `(image_size_off, data_offset_off)`.
    ///
    /// TIFF layout (see `jpeg_export::make_mp_index_payload`): MPF identifier
    /// 4 bytes, then TIFF. The MPEntry array starts at TIFF offset 50; the
    /// second entry starts at 66, with `image_size` at +4 and `data_offset`
    /// at +8.
    fn mpf_gain_entry_fields(bytes: &[u8]) -> (usize, usize) {
        let primary = scan_jpeg_image_at(bytes, 0).expect("primary parses");
        let segment = primary
            .segments
            .iter()
            .find(|segment| {
                segment.marker == 0xe2
                    && bytes
                        .get(segment.payload.clone())
                        .and_then(|payload| payload.strip_prefix(MPF_APP2_IDENTIFIER))
                        .is_some()
            })
            .expect("MPF APP2 segment present");
        let tiff_start = segment.payload.start + MPF_APP2_IDENTIFIER.len();
        let entry1 = tiff_start + 66;
        (entry1 + 4, entry1 + 8)
    }

    /// Assemble a structurally valid dual-layer JPEG, then hand the caller the
    /// mutable bytes and the second MP entry's field offsets so the recognizer
    /// level can inject a missing/corrupt/out-of-bounds/self-referential MPF.
    fn preview_with_mpf(mutate: impl FnOnce(&mut Vec<u8>, usize, usize)) -> Vec<u8> {
        let mut bytes = build_preview_jpeg();
        let (size_off, off_off) = mpf_gain_entry_fields(&bytes);
        mutate(&mut bytes, size_off, off_off);
        bytes
    }

    impl Fixture {
        fn retain_raw(&mut self, tag: u16) {
            self.raw.retain(|e| e.tag != tag);
        }
    }

    fn build(f: &Fixture) -> Vec<u8> {
        let mut root_entries = f.root.clone();
        let mut raw_entries = f.raw.clone();
        let exif_entries: Vec<Entry> = if f.include_exif {
            f.exif.clone()
        } else {
            Vec::new()
        };

        if f.include_exif {
            root_entries.push(long(TAG_EXIF_IFD, 0));
        }
        if f.include_sub_ifd {
            root_entries.push(long(TAG_SUB_IFD, 0));
        }
        root_entries.push(long(TAG_STRIP_OFFSETS, 0));
        root_entries.push(long(TAG_STRIP_BYTE_COUNTS, 0));
        raw_entries.push(long(TAG_STRIP_OFFSETS, 0));
        raw_entries.push(long(TAG_STRIP_BYTE_COUNTS, 0));
        raw_entries.extend(f.raw_extra.clone());

        let root_ifd_off: u32 = 8;
        let raw_ifd_off = root_ifd_off + 2 + (root_entries.len() * 12) as u32 + 4;
        let exif_ifd_off = raw_ifd_off + 2 + (raw_entries.len() * 12) as u32 + 4;
        let ifd_end = exif_ifd_off + 2 + (exif_entries.len() * 12) as u32 + 4;

        // Dry-run blob collection so payload offsets are known before writing entries.
        let mut blobs: Vec<Vec<u8>> = Vec::new();
        for e in root_entries.iter().chain(&raw_entries).chain(&exif_entries) {
            let body = e.body();
            if body.len() > 4 {
                blobs.push(body);
            }
        }
        let mut cursor = ifd_end;
        let mut blob_off: Vec<u32> = Vec::new();
        for b in &blobs {
            blob_off.push(cursor);
            cursor += b.len() as u32;
        }
        let preview_off = cursor;
        let raw_off = preview_off + f.preview.len() as u32;

        for e in root_entries.iter_mut() {
            match e.tag {
                TAG_EXIF_IFD => e.value = Value::Long(exif_ifd_off),
                TAG_SUB_IFD => e.value = Value::Long(f.sub_ifd_override.unwrap_or(raw_ifd_off)),
                TAG_STRIP_OFFSETS => e.value = Value::Long(preview_off),
                TAG_STRIP_BYTE_COUNTS => e.value = Value::Long(f.preview.len() as u32),
                _ => {}
            }
        }
        for e in raw_entries.iter_mut() {
            match e.tag {
                TAG_STRIP_OFFSETS => {
                    e.value = Value::Long(f.raw_strip_offset_override.unwrap_or(raw_off))
                }
                TAG_STRIP_BYTE_COUNTS => e.value = Value::Long(f.raw_strip.len() as u32),
                _ => {}
            }
        }

        let mut out = Vec::new();
        out.extend_from_slice(b"II*\0");
        out.extend_from_slice(&root_ifd_off.to_le_bytes());

        let mut blob_idx = 0usize;
        let mut write_ifd = |entries: &[Entry], out: &mut Vec<u8>| {
            out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
            for e in entries {
                let body = e.body();
                out.extend_from_slice(&e.tag.to_le_bytes());
                out.extend_from_slice(&e.kind().to_le_bytes());
                out.extend_from_slice(&e.count().to_le_bytes());
                if body.len() <= 4 {
                    let mut v = [0u8; 4];
                    v[..body.len()].copy_from_slice(&body);
                    out.extend_from_slice(&v);
                } else {
                    out.extend_from_slice(&blob_off[blob_idx].to_le_bytes());
                    blob_idx += 1;
                }
            }
            out.extend_from_slice(&0u32.to_le_bytes());
        };
        write_ifd(&root_entries, &mut out);
        write_ifd(&raw_entries, &mut out);
        write_ifd(&exif_entries, &mut out);
        for b in &blobs {
            out.extend_from_slice(b);
        }
        out.extend_from_slice(&f.preview);
        out.extend_from_slice(&f.raw_strip);
        out
    }

    fn fail_codes(report: &DngRecognition) -> Vec<ReasonCode> {
        report
            .checks
            .iter()
            .filter(|c| c.state == CheckState::Fail)
            .map(|c| c.code)
            .collect()
    }
    fn has_fail(report: &DngRecognition, code: ReasonCode) -> bool {
        fail_codes(report).contains(&code)
    }

    #[test]
    fn valid_fixture_locates_resources_and_defers_profile_solve() {
        let bytes = build(&default_fixture());
        let report = recognize_find_x9_ultra_dng(&bytes);
        assert_eq!(
            report.status,
            AdmissionStatus::Candidate,
            "checks: {:#?}",
            report.checks
        );
        assert!(report.raw_plane.located);
        assert!(report.preview.located);
        assert_eq!(report.raw_plane.geometry, Some((W, H)));
        assert_eq!(report.preview.geometry, Some((W, H)));
        assert_eq!(report.preview.components, Some(3));
        assert_eq!(report.gain_map.expected_half_size, Some((W / 2, H / 2)));
        assert_eq!(report.gain_map.geometry, Some((W / 2, H / 2)));
        assert_eq!(report.gain_map.channel_count, Some(3));
        assert!(report.gain_map.located_in_preview_jpeg);
        let range = report.gain_map.range.unwrap();
        let gain = scan_jpeg_image_at(&bytes, range.offset as usize).unwrap();
        assert_eq!(gain.range.len(), range.length as usize);
        assert_eq!(
            gain.range.end,
            report.raw_plane.range.unwrap().offset as usize
        );
        assert!(report.checks.iter().all(|c| c.state != CheckState::Fail));
        let deferred: Vec<ReasonCode> = report
            .checks
            .iter()
            .filter(|c| c.state == CheckState::Deferred)
            .map(|c| c.code)
            .collect();
        assert_eq!(deferred, vec![ReasonCode::DeferredProfileMatrixSolve]);
    }

    #[test]
    fn positive_fixture_jpeg_parses_to_expected_frame_sizes() {
        let preview = build_preview_jpeg();
        let base = crate::jpeg_export::scan_jpeg_image_at(&preview, 0).expect("primary parses");
        let gain_start = base.range.end;
        let gain =
            crate::jpeg_export::scan_jpeg_image_at(&preview, gain_start).expect("gain parses");
        assert_eq!((base.frame.width, base.frame.height), (W as u16, H as u16));
        assert_eq!(base.frame.component_count(), 3);
        assert_eq!(
            (gain.frame.width as u32, gain.frame.height as u32),
            (W / 2, H / 2)
        );
        assert_eq!(gain.frame.component_count(), 3);
    }

    #[test]
    fn ordinary_tiff_is_rejected_as_other_camera() {
        let mut f = default_fixture();
        f.root = vec![long(TAG_IMAGE_WIDTH, W), long(TAG_IMAGE_HEIGHT, H)];
        f.raw = vec![];
        f.include_sub_ifd = false;
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::DngVersionMismatch));
    }

    #[test]
    fn other_camera_model_is_rejected() {
        let mut f = default_fixture();
        f.root.retain(|e| e.tag != TAG_MODEL);
        f.root.push(bytes(TAG_MODEL, b"OPPO Find N5\0"));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::ModelMismatch));
    }

    #[test]
    fn missing_raw_sub_ifd_is_rejected() {
        let mut f = default_fixture();
        f.include_sub_ifd = false;
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::RawSubIfdMissing));
    }

    #[test]
    fn self_referential_ifd_is_rejected() {
        let mut f = default_fixture();
        f.sub_ifd_override = Some(8); // root IFD offset
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::SelfReferentialIfd));
    }

    #[test]
    fn cyclic_ifd_chain_is_rejected() {
        let mut f = default_fixture();
        // Raw IFD references the root IFD back, forming a cycle.
        f.raw_extra = vec![long(TAG_SUB_IFD, 8)];
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::CyclicIfdChain));
    }

    #[test]
    fn strip_offset_out_of_bounds_is_rejected() {
        let mut f = default_fixture();
        f.raw_strip_offset_override = Some(u32::MAX);
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::FieldOffsetOutOfBounds));
    }

    #[test]
    fn wrong_raw_bit_depth_is_rejected() {
        let mut f = default_fixture();
        f.raw.retain(|e| e.tag != TAG_BITS_PER_SAMPLE);
        f.raw.push(short(TAG_BITS_PER_SAMPLE, 8));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert!(has_fail(&report, ReasonCode::RawBitDepthUnsupported));
    }

    #[test]
    fn wrong_raw_compression_is_rejected() {
        let mut f = default_fixture();
        f.raw.retain(|e| e.tag != TAG_COMPRESSION);
        f.raw.push(short(TAG_COMPRESSION, 1));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert!(has_fail(&report, ReasonCode::RawCompressionUnsupported));
    }

    #[test]
    fn wrong_raw_photometric_is_rejected() {
        let mut f = default_fixture();
        f.raw.retain(|e| e.tag != TAG_PHOTOMETRIC);
        f.raw.push(short(TAG_PHOTOMETRIC, 2));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert!(has_fail(&report, ReasonCode::RawPhotometricUnsupported));
    }

    #[test]
    fn wrong_raw_channel_count_is_rejected() {
        let mut f = default_fixture();
        f.raw.retain(|e| e.tag != TAG_SAMPLES_PER_PIXEL);
        f.raw.push(short(TAG_SAMPLES_PER_PIXEL, 3));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert!(has_fail(&report, ReasonCode::RawChannelCountUnsupported));
    }

    #[test]
    fn wrong_cfa_pattern_is_rejected() {
        let mut f = default_fixture();
        f.raw.retain(|e| e.tag != TAG_CFA_PATTERN);
        f.raw.push(bytes(TAG_CFA_PATTERN, &[0, 0, 1, 2]));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert!(has_fail(&report, ReasonCode::RawCfaPatternUnsupported));
    }

    #[test]
    fn preview_not_full_size_is_rejected() {
        let mut f = default_fixture();
        f.root
            .retain(|e| e.tag != TAG_IMAGE_WIDTH && e.tag != TAG_IMAGE_HEIGHT);
        f.root.push(long(TAG_IMAGE_WIDTH, 256));
        f.root.push(long(TAG_IMAGE_HEIGHT, 256));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::PreviewNotFullSize));
    }

    #[test]
    fn missing_dual_illuminant_is_rejected() {
        let mut f = default_fixture();
        f.root.retain(|e| e.tag != TAG_PROFILE_ILLUMINANT2);
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert!(has_fail(&report, ReasonCode::DualIlluminantMissing));
    }

    #[test]
    fn invalid_orientation_is_rejected() {
        let mut f = default_fixture();
        f.root.retain(|e| e.tag != TAG_ORIENTATION);
        f.root.push(short(TAG_ORIENTATION, 3));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert!(has_fail(&report, ReasonCode::OrientationUnsupported));
    }

    #[test]
    fn unsupported_field_type_is_rejected() {
        let mut f = default_fixture();
        for e in f.raw.iter_mut() {
            if e.tag == TAG_BITS_PER_SAMPLE {
                e.value = Value::Double(vec![16.0]);
            }
        }
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert!(has_fail(&report, ReasonCode::UnsupportedFieldType));
    }

    #[test]
    fn missing_calibration_matrix_is_rejected() {
        let mut f = default_fixture();
        f.root.retain(|e| e.tag != TAG_COLOR_MATRIX2);
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert!(has_fail(&report, ReasonCode::ProfileMatrixMissing));
    }

    #[test]
    fn truncated_inputs_are_never_admitted() {
        let full = build(&default_fixture());
        for n in (0..full.len()).step_by(7) {
            let prefix = &full[..n];
            let report = recognize_find_x9_ultra_dng(prefix);
            assert_ne!(
                report.status,
                AdmissionStatus::Candidate,
                "admitted truncated prefix {n}"
            );
        }
    }

    #[test]
    fn truncated_ifd_directory_is_rejected() {
        let mut full = build(&default_fixture());
        // Cut inside the root IFD entry area (after the 2-byte count).
        let cut = 12 + 6;
        full.truncate(cut);
        let report = recognize_find_x9_ultra_dng(&full);
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(
            has_fail(&report, ReasonCode::TruncatedIfd)
                || has_fail(&report, ReasonCode::IfdOffsetOutOfBounds)
        );
    }

    #[test]
    fn recognizer_does_not_mutate_source_bytes() {
        let bytes = build(&default_fixture());
        let before = bytes.clone();
        let _ = recognize_find_x9_ultra_dng(&bytes);
        assert_eq!(bytes, before);
    }

    #[test]
    fn source_and_output_directories_are_untouched() {
        let dir = std::env::temp_dir().join(format!("xdremux_u5_dng_{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let source = dir.join("sample.dng");
        let bytes = build(&default_fixture());
        std::fs::write(&source, &bytes).unwrap();

        let before_listing: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        let before_bytes = std::fs::read(&source).unwrap();

        let report = recognize_find_x9_ultra_dng(&bytes);
        assert_eq!(report.status, AdmissionStatus::Candidate);

        let after_listing: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        let after_bytes = std::fs::read(&source).unwrap();
        assert_eq!(before_listing, after_listing);
        assert_eq!(before_bytes, after_bytes);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn all_reason_codes_are_distinct_and_stable() {
        let codes = DngRecognition::all_reason_codes();
        let mut sorted = codes.to_vec();
        sorted.sort_by_key(|c| c.code_str());
        sorted.dedup();
        assert_eq!(sorted.len(), codes.len(), "duplicate reason codes");
        // Every deferred code is flagged deferred.
        for code in codes {
            assert_eq!(code.is_deferred(), code.code_str().starts_with("deferred_"));
        }
    }

    // ------------------------------------------------------------------
    // Negative matrix: preview / dual-layer JPEG.
    // ------------------------------------------------------------------

    #[test]
    fn raw_strip_must_be_nonempty_and_separate_from_the_preview() {
        let mut f = default_fixture();
        let data = build(&f);
        let preview = Directory::root(&data)
            .unwrap()
            .integer(TAG_STRIP_OFFSETS)
            .unwrap();
        for offset in [0, preview, preview + f.preview.len() as u32 - 1] {
            f.raw_strip_offset_override = Some(offset);
            let report = recognize_find_x9_ultra_dng(&build(&f));
            assert_eq!(fail_codes(&report), [ReasonCode::RawStripInvalid]);
            assert!(!report.raw_plane.located);
        }
        f.raw_strip_offset_override = None;
        f.raw_strip.clear();
        assert_eq!(
            fail_codes(&recognize_find_x9_ultra_dng(&build(&f))),
            [ReasonCode::RawStripInvalid]
        );
    }

    #[test]
    fn exif_version_and_maker_note_are_opaque_tiff_values() {
        let mut f = default_fixture();
        let mut version = bytes(0x9000, b"0220");
        let mut note = bytes(0x927c, b"camera maker note");
        version.kind_override = Some(TYPE_UNDEFINED);
        note.kind_override = Some(TYPE_UNDEFINED);
        f.exif.extend([version, note]);
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Candidate);
        assert!(report.exif_ifd_present);
    }

    #[test]
    fn truncated_next_ifd_pointer_does_not_pass_gain_checks() {
        // Empty IFD with only two of the four bytes for the next offset.
        let report = recognize_find_x9_ultra_dng(b"II*\0\x08\0\0\0\0\0\0\0");
        assert_eq!(fail_codes(&report), [ReasonCode::TruncatedIfd]);
        assert_eq!(report.gain_map.state, CheckState::Deferred);
        assert!(!report.gain_map.located_in_preview_jpeg);
    }

    #[test]
    fn preview_strip_cannot_include_an_unreferenced_third_jpeg() {
        let mut f = default_fixture();
        f.preview.extend(gray_jpeg(W / 2, H / 2, 1));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(fail_codes(&report), [ReasonCode::GainMapMpfInvalid]);
        assert_eq!(
            report.gain_map.reason_code,
            Some(ReasonCode::GainMapMpfInvalid)
        );
    }

    #[test]
    fn unsupported_profile_transform_must_be_an_explicit_zero_if_present() {
        let mut f = default_fixture();
        f.root.push(short(TAG_PROFILE_EXTENSION_FLAG, 0));
        assert_eq!(
            recognize_find_x9_ultra_dng(&build(&f)).status,
            AdmissionStatus::Candidate
        );
        for entry in [
            short(TAG_PROFILE_EXTENSION_FLAG, 1),
            bytes(TAG_PROFILE_EXTENSION_FLAG, b"bad"),
        ] {
            *f.root.last_mut().unwrap() = entry;
            assert_eq!(
                fail_codes(&recognize_find_x9_ultra_dng(&build(&f))),
                [ReasonCode::ProfileTransformUnsupported]
            );
        }
    }

    #[test]
    fn empty_preview_strip_is_rejected() {
        let mut f = default_fixture();
        f.preview = vec![];
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::PreviewJpegMissing));
        assert!(!report.preview.located);
    }

    #[test]
    fn four_byte_fake_jpeg_is_rejected() {
        let mut f = default_fixture();
        f.preview = vec![0xFF, 0xD8, 0xFF, 0xD9];
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::PreviewJpegInvalid));
        assert!(!report.preview.located);
        assert!(!report.gain_map.located_in_preview_jpeg);
    }

    #[test]
    fn truncated_preview_jpeg_is_rejected() {
        let mut f = default_fixture();
        let valid = build_preview_jpeg();
        f.preview = valid[..valid.len() / 2].to_vec();
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(
            has_fail(&report, ReasonCode::PreviewJpegInvalid)
                || has_fail(&report, ReasonCode::GainMapMpfInvalid)
        );
    }

    #[test]
    fn primary_only_jpeg_has_no_gain_map() {
        let mut f = default_fixture();
        f.preview = gray_jpeg(W, H, 3);
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::GainMapMissing));
        assert!(!report.gain_map.located_in_preview_jpeg);
    }

    #[test]
    fn mpf_corrupt_header_is_rejected() {
        let mut f = default_fixture();
        f.preview = preview_with_mpf(|bytes, _, _| {
            // Corrupt the TIFF magic at TIFF offset 2..4 so `parse_mp_index`
            // fails instead of trusting a structurally invalid MPF.
            let primary = scan_jpeg_image_at(bytes, 0).expect("primary parses");
            let segment = primary
                .segments
                .iter()
                .find(|segment| {
                    segment.marker == 0xe2
                        && bytes
                            .get(segment.payload.clone())
                            .and_then(|payload| payload.strip_prefix(MPF_APP2_IDENTIFIER))
                            .is_some()
                })
                .expect("MPF APP2 segment present");
            let tiff_start = segment.payload.start + MPF_APP2_IDENTIFIER.len();
            bytes[tiff_start + 2] = 0;
            bytes[tiff_start + 3] = 0;
        });
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::GainMapMpfInvalid));
        assert!(!report.gain_map.located_in_preview_jpeg);
    }

    #[test]
    fn mpf_second_entry_out_of_bounds_is_rejected() {
        let mut f = default_fixture();
        f.preview = preview_with_mpf(|bytes, size_off, off_off| {
            // Declare a second image whose offset and size overflow / exceed the
            // preview strip; the bounds check must reject it.
            bytes[off_off..off_off + 4].copy_from_slice(&u32::MAX.to_le_bytes());
            bytes[size_off..size_off + 4].copy_from_slice(&u32::MAX.to_le_bytes());
        });
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::GainMapMpfInvalid));
        assert!(!report.gain_map.located_in_preview_jpeg);
    }

    #[test]
    fn mpf_second_entry_self_referential_is_rejected() {
        let mut f = default_fixture();
        f.preview = preview_with_mpf(|bytes, size_off, off_off| {
            // Re-describe the primary image as the "second" image: offset 0 and
            // size equal to the primary range. The second entry must not point
            // at / overlap the primary.
            let primary = scan_jpeg_image_at(bytes, 0).expect("primary parses");
            let primary_len = primary.range.len() as u32;
            bytes[off_off..off_off + 4].copy_from_slice(&0u32.to_le_bytes());
            bytes[size_off..size_off + 4].copy_from_slice(&primary_len.to_le_bytes());
        });
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::GainMapMpfInvalid));
        assert!(!report.gain_map.located_in_preview_jpeg);
    }

    #[test]
    fn preview_sof_must_match_both_ifds() {
        let mut f = default_fixture();
        for ifd in [&mut f.root, &mut f.raw] {
            ifd.retain(|e| !matches!(e.tag, TAG_IMAGE_WIDTH | TAG_IMAGE_HEIGHT));
            ifd.extend([long(TAG_IMAGE_WIDTH, W * 2), long(TAG_IMAGE_HEIGHT, H * 2)]);
        }
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.preview.geometry, Some((W, H)));
        assert_eq!(fail_codes(&report), [ReasonCode::PreviewNotFullSize]);
    }

    #[test]
    fn gain_image_needs_primary_iso_declaration() {
        let mut f = default_fixture();
        let iso = ISO_GAIN_MAP_APP2_IDENTIFIER;
        let start = f.preview.windows(iso.len()).position(|w| w == iso).unwrap();
        f.preview[start] = b'?';
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(fail_codes(&report), [ReasonCode::GainMapIsoMissing]);
    }

    #[test]
    fn one_parameter_set_supports_gray_and_rgb_pixels() {
        let mut f = default_fixture();
        for components in [1, 3] {
            f.preview = assemble_preview(
                W / 2,
                H / 2,
                components,
                1,
                &build_p3_icc(),
                Some(&EXIF_UPRIGHT),
            );
            let report = recognize_find_x9_ultra_dng(&build(&f));
            assert_eq!(
                report.status,
                AdmissionStatus::Candidate,
                "{:?}",
                fail_codes(&report)
            );
            assert_eq!(report.gain_map.channel_count, Some(components as u32));
        }
        f.preview = assemble_preview(W / 2, H / 2, 3, 3, &build_p3_icc(), Some(&EXIF_UPRIGHT));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(fail_codes(&report), [ReasonCode::GainMapIsoInvalid]);
    }

    #[test]
    fn preview_needs_explicit_exif_orientation() {
        let mut f = default_fixture();
        let mut no_orientation = EXIF_UPRIGHT;
        no_orientation[10] = 0x13;
        let mut zero = EXIF_UPRIGHT;
        zero[18] = 0;
        for value in [None, Some(&no_orientation[..]), Some(&zero[..])] {
            f.preview = assemble_preview(W / 2, H / 2, 3, 1, &build_p3_icc(), value);
            assert_eq!(
                fail_codes(&recognize_find_x9_ultra_dng(&build(&f))),
                [ReasonCode::OrientationMismatch]
            );
        }
        let mut rotated = EXIF_UPRIGHT;
        rotated[18] = 6;
        f.root.retain(|e| e.tag != TAG_ORIENTATION);
        f.root.push(short(TAG_ORIENTATION, 6));
        f.preview = assemble_preview(W / 2, H / 2, 3, 1, &build_p3_icc(), Some(&rotated));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(
            report.status,
            AdmissionStatus::Candidate,
            "{:?}",
            fail_codes(&report)
        );
    }

    #[test]
    fn both_jpegs_need_a_scan_with_image_data() {
        for (gain, code) in [
            (false, ReasonCode::PreviewJpegInvalid),
            (true, ReasonCode::GainMapMpfInvalid),
        ] {
            for (scan_data, has_data) in [
                (None, false),
                (Some(&[][..]), false),
                (Some(&[0xff, 0xff, 0xd0][..]), false),
                (Some(&[0xff, 0xff, 0xd0, 0xff, 0x00][..]), true),
            ] {
                let mut f = default_fixture();
                let primary = scan_jpeg_image_at(&f.preview, 0).unwrap();
                let image = if gain {
                    scan_jpeg_image_at(&f.preview, primary.range.end).unwrap()
                } else {
                    primary
                };
                // A comment fills the rest of the original scan so the MPF
                // offsets and both frame headers stay intact.
                let sos = image.segments.iter().find(|s| s.marker == 0xda).unwrap();
                let start = if let Some(bytes) = scan_data {
                    let start = sos.range.end;
                    f.preview[start..start + bytes.len()].copy_from_slice(bytes);
                    start + bytes.len()
                } else {
                    sos.range.start
                };
                let len = u16::try_from(image.scans[0].range.end - start - 2).unwrap();
                f.preview[start..start + 2].copy_from_slice(&[0xff, 0xfe]);
                f.preview[start + 2..start + 4].copy_from_slice(&len.to_be_bytes());
                let report = recognize_find_x9_ultra_dng(&build(&f));
                if has_data {
                    assert_eq!(report.status, AdmissionStatus::Candidate);
                } else {
                    assert_eq!(
                        fail_codes(&report),
                        [code],
                        "gain={gain} scan_data={scan_data:?}"
                    );
                    assert!(report.gain_map.note.unwrap().contains("scan"));
                }
            }
        }
    }

    #[test]
    fn optional_noise_profile_keeps_its_double_extent() {
        let mut f = default_fixture();
        f.raw.push(Entry {
            tag: 51041,
            value: Value::Double([0.0002, 0.000001].repeat(3)),
            kind_override: None,
        });
        let data = build(&f);
        assert_eq!(
            recognize_find_x9_ultra_dng(&data).status,
            AdmissionStatus::Candidate
        );
        let mut truncated = data;
        let raw = Directory::root(&truncated)
            .unwrap()
            .integer(TAG_SUB_IFD)
            .unwrap() as usize;
        let index = f.raw.iter().position(|e| e.tag == 51041).unwrap();
        let value = raw + 2 + 12 * index + 8;
        let end = (truncated.len() - (6 * 8 - 1)) as u32;
        truncated[value..value + 4].copy_from_slice(&end.to_le_bytes());
        assert!(has_fail(
            &recognize_find_x9_ultra_dng(&truncated),
            ReasonCode::FieldOffsetOutOfBounds
        ));
    }

    #[test]
    fn black_level_deltas_match_the_active_area_and_must_be_zero() {
        for (tag, full, active) in [
            (TAG_BLACK_LEVEL_DELTA_H, W, W - 10),
            (TAG_BLACK_LEVEL_DELTA_V, H, H - 6),
        ] {
            for (len, value, valid) in [
                (active, (0, 1), true),
                (full, (0, 1), false),
                (active, (1, 2), false),
                (active, (0, 0), false),
            ] {
                let mut f = default_fixture();
                f.raw.push(short_arr(
                    TAG_ACTIVE_AREA,
                    &[2, 4, H as u16 - 4, W as u16 - 6],
                ));
                let mut values = vec![(0, 1); len as usize];
                *values.last_mut().unwrap() = value;
                let mut delta = rational(tag, &values);
                delta.kind_override = Some(TYPE_SRATIONAL);
                f.raw.push(delta);
                let report = recognize_find_x9_ultra_dng(&build(&f));
                assert_eq!(
                    report.status == AdmissionStatus::Candidate,
                    valid,
                    "tag={tag} len={len} value={value:?}"
                );
                assert_eq!(has_fail(&report, ReasonCode::BlackLevelInvalid), !valid);
            }
        }
    }

    #[test]
    fn signed_denominators_preserve_matrix_values_except_zero() {
        for (den, valid) in [(u32::MAX, true), (0, false)] {
            let mut f = default_fixture();
            let mut matrix = identity_matrix();
            matrix[0] = (u32::MAX, den);
            let mut entry = rational(TAG_COLOR_MATRIX1, &matrix);
            entry.kind_override = Some(TYPE_SRATIONAL);
            f.root.retain(|e| e.tag != TAG_COLOR_MATRIX1);
            f.root.push(entry);
            let data = build(&f);
            assert_eq!(
                recognize_find_x9_ultra_dng(&data).status == AdmissionStatus::Candidate,
                valid
            );
            if valid {
                assert_eq!(
                    Directory::root(&data)
                        .unwrap()
                        .numbers::<9>(TAG_COLOR_MATRIX1)
                        .unwrap()[0],
                    1.0
                );
            }
        }
    }

    #[test]
    fn diagnostics_do_not_expand_oversized_identity_and_cfa_fields() {
        let mut f = default_fixture();
        for entry in f.root.iter_mut().chain(&mut f.raw) {
            if matches!(
                entry.tag,
                TAG_DNG_VERSION | TAG_MAKE | TAG_MODEL | TAG_CFA_PATTERN | TAG_CFA_PLANE_COLOR
            ) {
                *entry = bytes(entry.tag, &[b'X'; 8192]);
            }
        }
        let report = recognize_find_x9_ultra_dng(&build(&f));
        let failures = fail_codes(&report);
        assert_eq!(failures.len(), 5);
        for check in report.checks.iter().filter(|c| c.state == CheckState::Fail) {
            assert_eq!(check.detail.as_ref().unwrap()["length"], 8192);
            assert!(
                check.message.len() < 256 && check.detail.as_ref().unwrap().to_string().len() < 256
            );
        }
    }

    #[test]
    fn raw_requires_two_by_two_zero_black_and_full_white() {
        for (entry, reason) in [
            (
                short_arr(TAG_BLACK_LEVEL_REPEAT_DIM, &[1, 4]),
                ReasonCode::BlackLevelRepeatDimInvalid,
            ),
            (
                short_arr(TAG_BLACK_LEVEL, &[0, 0, 0, 1]),
                ReasonCode::BlackLevelInvalid,
            ),
            (short(TAG_WHITE_LEVEL, 65534), ReasonCode::WhiteLevelInvalid),
        ] {
            let mut f = default_fixture();
            f.retain_raw(entry.tag);
            f.raw.push(entry);
            assert_eq!(
                fail_codes(&recognize_find_x9_ultra_dng(&build(&f))),
                [reason]
            );
        }
    }

    #[test]
    fn signed_camera_matrix_is_read_as_srational() {
        let mut f = default_fixture();
        let mut matrix = identity_matrix();
        matrix[1] = (u32::MAX, 10);
        let mut entry = rational(TAG_COLOR_MATRIX1, &matrix);
        entry.kind_override = Some(TYPE_SRATIONAL);
        f.root.retain(|e| e.tag != TAG_COLOR_MATRIX1);
        f.root.push(entry);
        let data = build(&f);
        let matrix = Directory::root(&data)
            .unwrap()
            .numbers::<9>(TAG_COLOR_MATRIX1)
            .unwrap();
        assert_eq!(matrix[1], -0.1);
        assert_eq!(
            recognize_find_x9_ultra_dng(&data).status,
            AdmissionStatus::Candidate
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn colorsync_profiles_distinguish_display_p3_from_srgb() {
        let mut f = default_fixture();
        let profiles = std::path::Path::new("/System/Library/ColorSync/Profiles");
        for (name, expected) in [
            ("Display P3.icc", vec![]),
            (
                "sRGB Profile.icc",
                vec![ReasonCode::PreviewColorSpaceUnsupported],
            ),
        ] {
            let icc = std::fs::read(profiles.join(name)).unwrap();
            f.preview = assemble_preview(W / 2, H / 2, 3, 1, &icc, Some(&EXIF_UPRIGHT));
            assert_eq!(
                fail_codes(&recognize_find_x9_ultra_dng(&build(&f))),
                expected,
                "{name}"
            );
        }
    }

    #[test]
    fn p3_requires_xyz_type_and_srgb_transfer() {
        let mut bad_type = build_p3_icc();
        bad_type[132 + 9 * 12] = b'?';
        assert!(!icc_is_display_p3(&bad_type));
        let mut bad_trc = build_p3_icc();
        let start = bad_trc.windows(4).position(|w| w == b"para").unwrap() + 12;
        bad_trc[start..start + 4].copy_from_slice(&65536u32.to_be_bytes());
        assert!(!icc_is_display_p3(&bad_trc));
    }

    #[test]
    fn gain_map_half_size_mismatch_is_rejected() {
        let mut f = default_fixture();
        f.preview = assemble_preview(300, 200, 3, 1, &build_p3_icc(), Some(&EXIF_UPRIGHT));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::GainMapHalfSizeMismatch));
    }

    #[test]
    fn non_p3_preview_color_space_is_rejected() {
        let mut f = default_fixture();
        f.preview = assemble_preview(W / 2, H / 2, 3, 1, &build_non_p3_icc(), Some(&EXIF_UPRIGHT));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert_eq!(
            fail_codes(&report),
            [ReasonCode::PreviewColorSpaceUnsupported]
        );
    }

    #[test]
    fn preview_orientation_mismatch_is_rejected() {
        let mut f = default_fixture();
        f.root.retain(|e| e.tag != TAG_ORIENTATION);
        f.root.push(short(TAG_ORIENTATION, 6));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert_eq!(fail_codes(&report), [ReasonCode::OrientationMismatch]);
    }

    // ------------------------------------------------------------------
    // Negative matrix: required black/white level tags.
    // ------------------------------------------------------------------

    #[test]
    fn missing_black_level_repeat_dim_is_rejected() {
        let mut f = default_fixture();
        f.retain_raw(TAG_BLACK_LEVEL_REPEAT_DIM);
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::BlackLevelRepeatDimInvalid));
    }

    #[test]
    fn missing_black_level_is_rejected() {
        let mut f = default_fixture();
        f.retain_raw(TAG_BLACK_LEVEL);
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::BlackLevelInvalid));
    }

    #[test]
    fn missing_white_level_is_rejected() {
        let mut f = default_fixture();
        f.retain_raw(TAG_WHITE_LEVEL);
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::WhiteLevelInvalid));
    }

    #[test]
    fn black_level_wrong_count_is_rejected() {
        let mut f = default_fixture();
        f.retain_raw(TAG_BLACK_LEVEL);
        f.raw.push(short_arr(TAG_BLACK_LEVEL, &[0, 0, 0]));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::BlackLevelInvalid));
    }

    #[test]
    fn black_not_above_white_is_rejected() {
        let mut f = default_fixture();
        f.retain_raw(TAG_WHITE_LEVEL);
        f.raw.push(short(TAG_WHITE_LEVEL, 0));
        let report = recognize_find_x9_ultra_dng(&build(&f));
        assert_eq!(report.status, AdmissionStatus::Rejected);
        assert!(has_fail(&report, ReasonCode::WhiteLevelInvalid));
    }
}
