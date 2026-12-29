//! Static dual-layer ISO 21496-1 HDR JPEG assembly.
//!
//! The module owns the JPEG image scanner, MPF index, ISO APP2 serialization
//! and the final two-image layout. Inputs are complete JPEG codestreams; the
//! assembler never guesses boundaries from length fields alone.

use std::ops::Range;

use crate::iso21496::IsoMeta;

// Re-exported here so the integration layer has one JPEG-export entry point.
pub use crate::jpeg_export_heif::{
    export_static_hdr_jpeg_from_heif, export_static_hdr_jpeg_from_heif_with_quality,
    export_static_hdr_jpeg_from_heif_with_xmp,
    export_static_hdr_jpeg_from_heif_with_xmp_and_quality, HeifStaticHdrJpegExport,
};

/// Integration-test bridge returning the standard-ISO source gain plane in
/// its storage orientation. This is intentionally narrow: production callers
/// use [`export_static_hdr_jpeg_from_heif`].
#[doc(hidden)]
pub fn decode_iso_gain_reference_for_test(
    source: &[u8],
    channel_count: usize,
) -> Result<(Vec<u8>, u8, u32, u32), String> {
    let meta = crate::isobmff::parse_source_meta(source)?;
    let (_, gain_id) = crate::isobmff::primary_tone_map(&meta)
        .ok_or_else(|| "no primary tmap/gain pair".to_string())?;
    if !meta.items.iter().any(|item| item.item_id == gain_id) {
        return Err("missing gain item info".into());
    }
    let image =
        crate::heif_item_decode::decode_gain_components8(source, &meta, gain_id, channel_count)?;
    Ok((image.pixels, image.channels, image.width, image.height))
}

pub const JPEG_QUALITY: u8 = 95;
pub const ISO_GAIN_MAP_APP2_IDENTIFIER: &[u8] = b"urn:iso:std:iso:ts:21496:-1\0";
pub const MPF_APP2_IDENTIFIER: &[u8] = b"MPF\0";
const ICC_APP2_IDENTIFIER: &[u8] = b"ICC_PROFILE\0";
pub const MAX_APP_SEGMENT_PAYLOAD: usize = 65_533;

fn invalid(message: impl Into<String>) -> String {
    format!("dual-layer JPEG: {}", message.into())
}

// ---------------------------------------------------------------------------
// JPEG marker scanner
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct JpegComponent {
    pub id: u8,
    pub horizontal_sampling: u8,
    pub vertical_sampling: u8,
    pub quantization_table: u8,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JpegFrameProfile {
    pub sof_marker: u8,
    pub precision: u8,
    pub width: u16,
    pub height: u16,
    pub components: Vec<JpegComponent>,
}

impl JpegFrameProfile {
    pub fn component_count(&self) -> u8 {
        u8::try_from(self.components.len()).unwrap_or(u8::MAX)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JpegSegment {
    pub marker: u8,
    /// Marker prefix, length field and payload. Standalone markers cover only
    /// their two-byte marker.
    pub range: Range<usize>,
    /// Payload bytes only. Empty for standalone markers.
    pub payload: Range<usize>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JpegScan {
    /// SOS marker through the end of entropy-coded data, excluding the next
    /// marker.
    pub range: Range<usize>,
    pub restart_marker_count: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JpegImage {
    /// SOI through EOI, inclusive.
    pub range: Range<usize>,
    pub frame: JpegFrameProfile,
    pub segments: Vec<JpegSegment>,
    pub scans: Vec<JpegScan>,
}

impl JpegImage {
    /// Reassemble a chunked ICC APP2 profile, validating count and order.
    pub fn icc_profile(&self, data: &[u8]) -> Result<Option<Vec<u8>>, String> {
        let mut chunks: Vec<(u8, u8, &[u8])> = Vec::new();
        for segment in &self.segments {
            if segment.marker != 0xe2 {
                continue;
            }
            let payload = data
                .get(segment.payload.clone())
                .ok_or_else(|| invalid("ICC APP2 payload is outside the image"))?;
            let Some(rest) = payload.strip_prefix(ICC_APP2_IDENTIFIER) else {
                continue;
            };
            if rest.len() < 2 {
                return Err(invalid("ICC APP2 chunk is shorter than its header"));
            }
            chunks.push((rest[0], rest[1], &rest[2..]));
        }
        if chunks.is_empty() {
            return Ok(None);
        }
        let declared = chunks[0].1;
        if declared == 0 {
            return Err(invalid("ICC APP2 declares zero chunks"));
        }
        if usize::from(declared) != chunks.len() {
            return Err(invalid(format!(
                "ICC APP2 declares {declared} chunks but the image carries {}",
                chunks.len()
            )));
        }
        let mut ordered: Vec<Option<&[u8]>> = vec![None; usize::from(declared)];
        for (sequence, count, payload) in chunks {
            if count != declared {
                return Err(invalid("ICC APP2 chunks disagree on their count"));
            }
            if sequence == 0 || sequence > declared {
                return Err(invalid("ICC APP2 sequence number is out of range"));
            }
            let slot = &mut ordered[usize::from(sequence) - 1];
            if slot.replace(payload).is_some() {
                return Err(invalid("ICC APP2 repeats a sequence number"));
            }
        }
        let mut profile = Vec::new();
        for chunk in ordered {
            profile.extend_from_slice(chunk.ok_or_else(|| invalid("ICC APP2 is missing a chunk"))?);
        }
        Ok(Some(profile))
    }
}

fn truncated(offset: usize, needed: usize, end: usize) -> String {
    invalid(format!(
        "truncated input at offset {offset}: need {needed} bytes, end is {end}"
    ))
}

fn read_u16_be(data: &[u8], offset: usize) -> Result<u16, String> {
    let bytes = data
        .get(offset..offset.saturating_add(2))
        .ok_or_else(|| truncated(offset, 2, data.len()))?;
    Ok(u16::from_be_bytes([bytes[0], bytes[1]]))
}

fn is_sof_marker(marker: u8) -> bool {
    matches!(
        marker,
        0xc0..=0xc3 | 0xc5..=0xc7 | 0xc9..=0xcb | 0xcd..=0xcf
    )
}

fn parse_sof(
    data: &[u8],
    marker: u8,
    payload_start: usize,
    payload_end: usize,
) -> Result<JpegFrameProfile, String> {
    let payload = data
        .get(payload_start..payload_end)
        .ok_or_else(|| truncated(payload_start, payload_end - payload_start, data.len()))?;
    if payload.len() < 6 {
        return Err(invalid("SOF payload is shorter than its fixed header"));
    }
    let precision = payload[0];
    let height = u16::from_be_bytes([payload[1], payload[2]]);
    let width = u16::from_be_bytes([payload[3], payload[4]]);
    let component_count = usize::from(payload[5]);
    if width == 0 || height == 0 {
        return Err(invalid("SOF dimensions must be non-zero"));
    }
    if component_count == 0 {
        return Err(invalid("SOF declares zero components"));
    }
    let expected = 6usize
        .checked_add(
            component_count
                .checked_mul(3)
                .ok_or("JPEG SOF length overflow")?,
        )
        .ok_or("JPEG SOF length overflow")?;
    if payload.len() != expected {
        return Err(invalid(format!(
            "SOF declares {component_count} components but has {} payload bytes",
            payload.len()
        )));
    }
    let mut components = Vec::with_capacity(component_count);
    for chunk in payload[6..].chunks_exact(3) {
        let horizontal_sampling = chunk[1] >> 4;
        let vertical_sampling = chunk[1] & 0x0f;
        if horizontal_sampling == 0 || vertical_sampling == 0 {
            return Err(invalid("SOF contains a zero sampling factor"));
        }
        components.push(JpegComponent {
            id: chunk[0],
            horizontal_sampling,
            vertical_sampling,
            quantization_table: chunk[2],
        });
    }
    Ok(JpegFrameProfile {
        sof_marker: marker,
        precision,
        width,
        height,
        components,
    })
}

fn read_marker(data: &[u8], offset: usize) -> Result<(u8, usize), String> {
    if data.get(offset) != Some(&0xff) {
        return Err(invalid(format!(
            "expected marker prefix at offset {offset}"
        )));
    }
    let mut cursor = offset.checked_add(1).ok_or("JPEG marker offset overflow")?;
    while data.get(cursor) == Some(&0xff) {
        cursor = cursor.checked_add(1).ok_or("JPEG fill offset overflow")?;
    }
    let marker = *data
        .get(cursor)
        .ok_or_else(|| truncated(cursor, 1, data.len()))?;
    Ok((marker, cursor + 1))
}

/// Advance through entropy-coded data to the next real marker. Stuffed FF00
/// bytes and restart markers remain inside the scan.
fn scan_entropy(data: &[u8], offset: usize) -> Result<(usize, usize), String> {
    let mut cursor = offset;
    let mut restarts = 0usize;
    while cursor < data.len() {
        if data[cursor] != 0xff {
            cursor += 1;
            continue;
        }
        let mut next = cursor + 1;
        while data.get(next) == Some(&0xff) {
            next += 1;
        }
        let marker = *data
            .get(next)
            .ok_or_else(|| truncated(next, 1, data.len()))?;
        match marker {
            0x00 => cursor = next + 1,
            0xd0..=0xd7 => {
                restarts += 1;
                cursor = next + 1;
            }
            _ => return Ok((cursor, restarts)),
        }
    }
    Err(invalid(
        "entropy-coded data ends without a marker or End Of Image",
    ))
}

/// Index the complete JPEG image whose SOI is exactly at `start`.
pub fn scan_jpeg_image_at(data: &[u8], start: usize) -> Result<JpegImage, String> {
    if data.get(start..start.saturating_add(2)) != Some(&[0xff, 0xd8]) {
        return Err(invalid(format!(
            "expected a Start Of Image marker at offset {start}"
        )));
    }
    let mut segments = vec![JpegSegment {
        marker: 0xd8,
        range: start..start + 2,
        payload: start + 2..start + 2,
    }];
    let mut scans = Vec::new();
    let mut frame = None;
    let mut cursor = start + 2;
    loop {
        let marker_start = cursor;
        let (marker, after_marker) = read_marker(data, marker_start)?;
        if marker == 0x00 {
            return Err(invalid("stuffed byte outside entropy-coded data"));
        }
        if marker == 0xd9 {
            segments.push(JpegSegment {
                marker,
                range: marker_start..after_marker,
                payload: after_marker..after_marker,
            });
            let Some(frame) = frame else {
                return Err(invalid("End Of Image precedes any Start Of Frame"));
            };
            return Ok(JpegImage {
                range: start..after_marker,
                frame,
                segments,
                scans,
            });
        }
        if marker == 0x01 || marker == 0xd8 || (0xd0..=0xd7).contains(&marker) {
            segments.push(JpegSegment {
                marker,
                range: marker_start..after_marker,
                payload: after_marker..after_marker,
            });
            cursor = after_marker;
            continue;
        }
        let segment_length = usize::from(read_u16_be(data, after_marker)?);
        if segment_length < 2 {
            return Err(invalid(format!(
                "marker 0x{marker:02x} declares invalid segment length {segment_length}"
            )));
        }
        let payload_start = after_marker + 2;
        let payload_end = after_marker
            .checked_add(segment_length)
            .ok_or("JPEG segment end overflow")?;
        if payload_end > data.len() {
            return Err(truncated(payload_start, segment_length - 2, data.len()));
        }
        if marker == 0xda {
            if frame.is_none() {
                return Err(invalid("Start Of Scan precedes any Start Of Frame"));
            }
            let (entropy_end, restart_marker_count) = scan_entropy(data, payload_end)?;
            scans.push(JpegScan {
                range: marker_start..entropy_end,
                restart_marker_count,
            });
            segments.push(JpegSegment {
                marker,
                range: marker_start..payload_end,
                payload: payload_start..payload_end,
            });
            cursor = entropy_end;
            continue;
        }
        if is_sof_marker(marker) {
            if frame.is_some() {
                return Err(invalid("image declares more than one Start Of Frame"));
            }
            frame = Some(parse_sof(data, marker, payload_start, payload_end)?);
        }
        segments.push(JpegSegment {
            marker,
            range: marker_start..payload_end,
            payload: payload_start..payload_end,
        });
        cursor = payload_end;
    }
}

/// Index contiguous complete JPEG images. Trailing non-JPEG bytes are an
/// error here; use [`scan_jpeg_image_at`] when a container intentionally
/// appends another resource.
pub fn scan_jpeg_images(data: &[u8]) -> Result<Vec<JpegImage>, String> {
    let mut images = Vec::new();
    let mut offset = 0usize;
    while offset < data.len() {
        let image = scan_jpeg_image_at(data, offset)?;
        offset = image.range.end;
        images.push(image);
    }
    if images.is_empty() {
        return Err(invalid("buffer contains no JPEG image"));
    }
    Ok(images)
}

// ---------------------------------------------------------------------------
// MPF index
// ---------------------------------------------------------------------------

const MP_ENTRY_BYTES: usize = 16;
const MPF_VERSION: [u8; 4] = *b"0100";
const MP_ATTR_PRIMARY_IMAGE: u32 = 0x0003_0000;
const MP_ATTR_GAIN_MAP_IMAGE: u32 = 0;
const TAG_VERSION: u16 = 0xb000;
const TAG_IMAGE_COUNT: u16 = 0xb001;
const TAG_ENTRIES: u16 = 0xb002;
const TIFF_TYPE_LONG: u16 = 4;
const TIFF_TYPE_UNDEFINED: u16 = 7;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MpEntry {
    pub attributes: u32,
    pub image_size: u32,
    pub data_offset: u32,
    pub dependent_image_1: u16,
    pub dependent_image_2: u16,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MpIndex {
    pub version: [u8; 4],
    pub image_count: u32,
    pub entries: Vec<MpEntry>,
}

#[derive(Clone, Copy)]
enum Endian {
    Little,
    Big,
}

impl Endian {
    fn u16(self, bytes: &[u8]) -> u16 {
        match self {
            Self::Little => u16::from_le_bytes([bytes[0], bytes[1]]),
            Self::Big => u16::from_be_bytes([bytes[0], bytes[1]]),
        }
    }
    fn u32(self, bytes: &[u8]) -> u32 {
        match self {
            Self::Little => u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]),
            Self::Big => u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]),
        }
    }
}

fn mpf_bounded<'a>(data: &'a [u8], range: Range<usize>, context: &str) -> Result<&'a [u8], String> {
    data.get(range)
        .ok_or_else(|| invalid(format!("MPF {context} is outside the index")))
}

pub fn parse_mp_index(tiff: &[u8]) -> Result<MpIndex, String> {
    let endian = match tiff.get(..2) {
        Some(b"II") => Endian::Little,
        Some(b"MM") => Endian::Big,
        _ => return Err(invalid("MPF has invalid TIFF byte order")),
    };
    if endian.u16(mpf_bounded(tiff, 2..4, "magic")?) != 42 {
        return Err(invalid("MPF has invalid TIFF magic"));
    }
    let ifd_offset = usize::try_from(endian.u32(mpf_bounded(tiff, 4..8, "IFD offset")?))
        .map_err(|_| invalid("MPF IFD offset exceeds usize"))?;
    let entry_count = usize::from(endian.u16(mpf_bounded(
        tiff,
        ifd_offset..ifd_offset.saturating_add(2),
        "IFD",
    )?));
    let ifd_end = ifd_offset
        .checked_add(2)
        .and_then(|start| start.checked_add(entry_count.checked_mul(12)?))
        .ok_or_else(|| invalid("MPF IFD length overflows"))?;
    mpf_bounded(tiff, ifd_offset..ifd_end, "IFD entries")?;

    let mut version = None;
    let mut image_count = None;
    let mut entries = None;
    for index in 0..entry_count {
        let start = ifd_offset + 2 + index * 12;
        let entry = mpf_bounded(tiff, start..start + 12, "IFD entry")?;
        let tag = endian.u16(&entry[0..2]);
        let field_type = endian.u16(&entry[2..4]);
        let count = endian.u32(&entry[4..8]);
        match tag {
            TAG_VERSION => {
                if field_type != TIFF_TYPE_UNDEFINED || count != 4 {
                    return Err(invalid("MPFVersion must be four undefined bytes"));
                }
                version = Some([entry[8], entry[9], entry[10], entry[11]]);
            }
            TAG_IMAGE_COUNT => {
                if field_type != TIFF_TYPE_LONG || count != 1 {
                    return Err(invalid("NumberOfImages must be one LONG"));
                }
                if image_count.replace(endian.u32(&entry[8..12])).is_some() {
                    return Err(invalid("NumberOfImages appears more than once"));
                }
            }
            TAG_ENTRIES => {
                if field_type != TIFF_TYPE_UNDEFINED {
                    return Err(invalid("MPEntry must be undefined bytes"));
                }
                let bytes = usize::try_from(count).map_err(|_| invalid("MPEntry length"))?;
                if bytes == 0 || bytes % MP_ENTRY_BYTES != 0 {
                    return Err(invalid("MPEntry length is not a multiple of 16"));
                }
                let offset = usize::try_from(endian.u32(&entry[8..12]))
                    .map_err(|_| invalid("MPEntry offset exceeds usize"))?;
                let payload =
                    mpf_bounded(tiff, offset..offset.saturating_add(bytes), "MPEntry data")?;
                let mut parsed = Vec::with_capacity(bytes / MP_ENTRY_BYTES);
                for chunk in payload.chunks_exact(MP_ENTRY_BYTES) {
                    parsed.push(MpEntry {
                        attributes: endian.u32(&chunk[0..4]),
                        image_size: endian.u32(&chunk[4..8]),
                        data_offset: endian.u32(&chunk[8..12]),
                        dependent_image_1: endian.u16(&chunk[12..14]),
                        dependent_image_2: endian.u16(&chunk[14..16]),
                    });
                }
                if entries.replace(parsed).is_some() {
                    return Err(invalid("MPEntry appears more than once"));
                }
            }
            _ => {}
        }
    }
    let version = version.ok_or_else(|| invalid("MPFVersion is missing"))?;
    let image_count = image_count.ok_or_else(|| invalid("NumberOfImages is missing"))?;
    let entries = entries.ok_or_else(|| invalid("MPEntry is missing"))?;
    if usize::try_from(image_count).ok() != Some(entries.len()) {
        return Err(invalid(format!(
            "NumberOfImages is {image_count} but MPEntry declares {} entries",
            entries.len()
        )));
    }
    Ok(MpIndex {
        version,
        image_count,
        entries,
    })
}

pub(crate) fn mp_index_payload_len(entry_count: usize) -> Result<usize, String> {
    let entry_bytes = entry_count
        .checked_mul(MP_ENTRY_BYTES)
        .ok_or_else(|| invalid("MPEntry length overflows"))?;
    MPF_APP2_IDENTIFIER
        .len()
        .checked_add(8 + 2 + 3 * 12 + 4)
        .and_then(|fixed| fixed.checked_add(entry_bytes))
        .ok_or_else(|| invalid("MPF payload length overflows"))
}

pub(crate) fn make_mp_index_payload(entries: &[MpEntry]) -> Result<Vec<u8>, String> {
    if entries.is_empty() {
        return Err(invalid("MPF requires at least one image entry"));
    }
    let count = u32::try_from(entries.len()).map_err(|_| invalid("image count exceeds u32"))?;
    let entry_bytes = entries
        .len()
        .checked_mul(MP_ENTRY_BYTES)
        .ok_or_else(|| invalid("MPEntry length overflows"))?;
    let ifd_offset = 8_u32;
    let entries_offset = ifd_offset + 2 + 3 * 12 + 4;
    let mut tiff = Vec::with_capacity(entries_offset as usize + entry_bytes);
    tiff.extend_from_slice(b"II");
    tiff.extend_from_slice(&42_u16.to_le_bytes());
    tiff.extend_from_slice(&ifd_offset.to_le_bytes());
    tiff.extend_from_slice(&3_u16.to_le_bytes());
    tiff.extend_from_slice(&TAG_VERSION.to_le_bytes());
    tiff.extend_from_slice(&TIFF_TYPE_UNDEFINED.to_le_bytes());
    tiff.extend_from_slice(&4_u32.to_le_bytes());
    tiff.extend_from_slice(&MPF_VERSION);
    tiff.extend_from_slice(&TAG_IMAGE_COUNT.to_le_bytes());
    tiff.extend_from_slice(&TIFF_TYPE_LONG.to_le_bytes());
    tiff.extend_from_slice(&1_u32.to_le_bytes());
    tiff.extend_from_slice(&count.to_le_bytes());
    tiff.extend_from_slice(&TAG_ENTRIES.to_le_bytes());
    tiff.extend_from_slice(&TIFF_TYPE_UNDEFINED.to_le_bytes());
    tiff.extend_from_slice(
        &u32::try_from(entry_bytes)
            .map_err(|_| invalid("MPEntry length exceeds u32"))?
            .to_le_bytes(),
    );
    tiff.extend_from_slice(&entries_offset.to_le_bytes());
    tiff.extend_from_slice(&0_u32.to_le_bytes());
    for entry in entries {
        tiff.extend_from_slice(&entry.attributes.to_le_bytes());
        tiff.extend_from_slice(&entry.image_size.to_le_bytes());
        tiff.extend_from_slice(&entry.data_offset.to_le_bytes());
        tiff.extend_from_slice(&entry.dependent_image_1.to_le_bytes());
        tiff.extend_from_slice(&entry.dependent_image_2.to_le_bytes());
    }
    let mut payload = MPF_APP2_IDENTIFIER.to_vec();
    payload.extend_from_slice(&tiff);
    if payload.len() != mp_index_payload_len(entries.len())? {
        return Err(invalid("MPF payload length disagrees with its layout"));
    }
    parse_mp_index(&payload[MPF_APP2_IDENTIFIER.len()..])?;
    Ok(payload)
}

// ---------------------------------------------------------------------------
// Dual-image assembly and readback
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct AppSegment<'a> {
    pub marker: u8,
    pub payload: &'a [u8],
}

#[derive(Debug, Clone, Copy)]
pub struct DualLayerJpegAssembly<'a> {
    pub base: &'a [u8],
    pub gain_map: &'a [u8],
    pub base_segments: &'a [AppSegment<'a>],
    pub gain_segments: &'a [AppSegment<'a>],
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DualLayerJpegIndex {
    pub base: JpegImage,
    pub gain_map: JpegImage,
    pub mp: MpIndex,
    /// Absolute offset of the TIFF header that MP entry offsets refer to.
    pub mpf_tiff_start: usize,
    pub base_has_iso_declaration: bool,
    pub gain_map_has_iso_parameters: bool,
    pub base_has_icc: bool,
    pub gain_map_has_icc: bool,
}

pub(crate) fn app_segment_bytes(segment: &AppSegment<'_>) -> Result<Vec<u8>, String> {
    if !(0xe0..=0xef).contains(&segment.marker) {
        return Err(invalid(format!(
            "segment marker 0x{:02x} is not an APP marker",
            segment.marker
        )));
    }
    if segment.payload.is_empty() || segment.payload.len() > MAX_APP_SEGMENT_PAYLOAD {
        return Err(invalid("APP segment payload length is not representable"));
    }
    let mut bytes = vec![0xff, segment.marker];
    bytes.extend_from_slice(
        &u16::try_from(segment.payload.len() + 2)
            .map_err(|_| invalid("APP segment length exceeds u16"))?
            .to_be_bytes(),
    );
    bytes.extend_from_slice(segment.payload);
    Ok(bytes)
}

pub fn split_icc_app2(profile: &[u8]) -> Result<Vec<Vec<u8>>, String> {
    const MAX_CHUNK: usize = MAX_APP_SEGMENT_PAYLOAD - ICC_APP2_IDENTIFIER.len() - 2;
    if profile.is_empty() {
        return Err(invalid("ICC profile is empty"));
    }
    let count = profile.len().div_ceil(MAX_CHUNK);
    if count > 255 {
        return Err(invalid("ICC profile needs more than 255 APP2 chunks"));
    }
    Ok(profile
        .chunks(MAX_CHUNK)
        .enumerate()
        .map(|(index, chunk)| {
            let mut payload = ICC_APP2_IDENTIFIER.to_vec();
            payload.push(u8::try_from(index + 1).unwrap());
            payload.push(u8::try_from(count).unwrap());
            payload.extend_from_slice(chunk);
            payload
        })
        .collect())
}

/// Offset after leading JFIF/Adobe APP segments, relative to `image.range`.
fn injection_offset(image: &JpegImage) -> usize {
    let mut offset = image.range.start + 2;
    for segment in image.segments.iter().skip(1) {
        if matches!(segment.marker, 0xe0 | 0xee) {
            offset = segment.range.end;
        } else {
            break;
        }
    }
    offset
}

fn existing_segments(image: &JpegImage, data: &[u8]) -> Result<(bool, bool, bool), String> {
    let mut mpf = false;
    let mut iso = false;
    let mut icc = false;
    for segment in &image.segments {
        if segment.marker != 0xe2 {
            continue;
        }
        let payload = data
            .get(segment.payload.clone())
            .ok_or_else(|| invalid("APP2 payload is outside the image"))?;
        if payload.starts_with(MPF_APP2_IDENTIFIER) {
            mpf = true;
        } else if payload.starts_with(ISO_GAIN_MAP_APP2_IDENTIFIER) {
            iso = true;
        } else if payload.starts_with(ICC_APP2_IDENTIFIER) {
            icc = true;
        }
    }
    Ok((mpf, iso, icc))
}

fn single_image(data: &[u8], context: &str) -> Result<JpegImage, String> {
    let mut images = scan_jpeg_images(data)?;
    if images.len() != 1 {
        return Err(invalid(format!(
            "{context} must contain exactly one JPEG image"
        )));
    }
    Ok(images.remove(0))
}

fn build_image(
    image: &JpegImage,
    data: &[u8],
    injected: &[AppSegment<'_>],
) -> Result<Vec<u8>, String> {
    let inject_at = injection_offset(image);
    let mut output = data
        .get(image.range.start..inject_at)
        .ok_or_else(|| invalid("image prefix is outside the source"))?
        .to_vec();
    for segment in injected {
        output.extend_from_slice(&app_segment_bytes(segment)?);
    }
    output.extend_from_slice(
        data.get(inject_at..image.range.end)
            .ok_or_else(|| invalid("image body is outside the source"))?,
    );
    Ok(output)
}

/// Drop MPF and ISO APP2 carriers while preserving unrelated segments.
pub fn strip_assembly_owned_segments(data: &[u8]) -> Result<Vec<u8>, String> {
    let image = single_image(data, "image")?;
    let mut output = Vec::with_capacity(image.range.len());
    let mut cursor = image.range.start;
    for segment in &image.segments {
        if segment.range.start > cursor {
            output.extend_from_slice(
                data.get(cursor..segment.range.start)
                    .ok_or_else(|| invalid("scan data is outside the image"))?,
            );
        }
        let mut drop = false;
        if segment.marker == 0xe2 {
            let payload = data
                .get(segment.payload.clone())
                .ok_or_else(|| invalid("APP2 payload is outside the image"))?;
            drop = payload.starts_with(MPF_APP2_IDENTIFIER)
                || payload.starts_with(ISO_GAIN_MAP_APP2_IDENTIFIER);
        }
        if !drop {
            output.extend_from_slice(
                data.get(segment.range.clone())
                    .ok_or_else(|| invalid("segment is outside the image"))?,
            );
        }
        cursor = segment.range.end;
    }
    output.extend_from_slice(
        data.get(cursor..image.range.end)
            .ok_or_else(|| invalid("image tail is outside the source"))?,
    );
    let stripped = single_image(&output, "stripped image")?;
    if stripped.range.len() != output.len() || stripped.scans.len() != image.scans.len() {
        return Err(invalid("stripping changed the image structure"));
    }
    Ok(output)
}

pub fn assemble_dual_layer_jpeg(assembly: &DualLayerJpegAssembly<'_>) -> Result<Vec<u8>, String> {
    let base = single_image(assembly.base, "primary image")?;
    let gain_map = single_image(assembly.gain_map, "gain-map image")?;
    for (image, data, injected, context) in [
        (
            &base,
            assembly.base,
            assembly.base_segments,
            "primary image",
        ),
        (
            &gain_map,
            assembly.gain_map,
            assembly.gain_segments,
            "gain-map image",
        ),
    ] {
        let (mpf, iso, icc) = existing_segments(image, data)?;
        if mpf {
            return Err(invalid(format!("{context} already declares an MPF index")));
        }
        if iso {
            return Err(invalid(format!(
                "{context} already declares ISO 21496-1 metadata"
            )));
        }
        let injects_icc = injected
            .iter()
            .any(|segment| segment.payload.starts_with(ICC_APP2_IDENTIFIER));
        if icc && injects_icc {
            return Err(invalid(format!("{context} already carries an ICC profile")));
        }
    }

    let mpf_len = mp_index_payload_len(2)?;
    let placeholder_payload = vec![0u8; mpf_len];
    let placeholder = AppSegment {
        marker: 0xe2,
        payload: &placeholder_payload,
    };
    let mut base_segments = assembly.base_segments.to_vec();
    base_segments.push(placeholder);
    let mut image_one = build_image(&base, assembly.base, &base_segments)?;
    let image_two = build_image(&gain_map, assembly.gain_map, assembly.gain_segments)?;

    let placeholder_start = injection_offset(&base)
        + assembly
            .base_segments
            .iter()
            .try_fold(0usize, |total, segment| {
                total
                    .checked_add(app_segment_bytes(segment)?.len())
                    .ok_or_else(|| invalid("MPF placeholder position overflows"))
            })?;
    let tiff_start = placeholder_start
        .checked_add(4 + MPF_APP2_IDENTIFIER.len())
        .ok_or_else(|| invalid("MPF TIFF offset overflows"))?;
    let first_length = image_one.len();
    let second_length = image_two.len();
    let second_offset = first_length
        .checked_sub(tiff_start)
        .ok_or_else(|| invalid("second image starts before the MPF TIFF header"))?;
    let entries = [
        MpEntry {
            attributes: MP_ATTR_PRIMARY_IMAGE,
            image_size: u32::try_from(first_length)
                .map_err(|_| invalid("primary image exceeds u32 bytes"))?,
            data_offset: 0,
            dependent_image_1: 0,
            dependent_image_2: 0,
        },
        MpEntry {
            attributes: MP_ATTR_GAIN_MAP_IMAGE,
            image_size: u32::try_from(second_length)
                .map_err(|_| invalid("gain-map image exceeds u32 bytes"))?,
            data_offset: u32::try_from(second_offset)
                .map_err(|_| invalid("gain-map offset exceeds u32 bytes"))?,
            dependent_image_1: 0,
            dependent_image_2: 0,
        },
    ];
    let payload = make_mp_index_payload(&entries)?;
    if payload.len() != mpf_len {
        return Err(invalid("MPF index length changed after layout"));
    }
    let payload_start = placeholder_start + 4;
    let end = payload_start
        .checked_add(payload.len())
        .ok_or_else(|| invalid("MPF payload end overflows"))?;
    image_one
        .get_mut(payload_start..end)
        .ok_or_else(|| invalid("MPF placeholder is outside the primary image"))?
        .copy_from_slice(&payload);

    let mut output = image_one;
    output.extend_from_slice(&image_two);
    Ok(output)
}

pub fn index_dual_layer_jpeg(data: &[u8]) -> Result<DualLayerJpegIndex, String> {
    let mut images = scan_jpeg_images(data)?;
    if images.len() != 2 {
        return Err(invalid(format!(
            "a dual-layer JPEG must contain exactly two images, found {}",
            images.len()
        )));
    }
    let gain_map = images.remove(1);
    let base = images.remove(0);

    let mut mp = None;
    let mut tiff_start = 0usize;
    let mut iso_declaration = false;
    let mut icc = false;
    for segment in &base.segments {
        if segment.marker != 0xe2 {
            continue;
        }
        let payload = data
            .get(segment.payload.clone())
            .ok_or_else(|| invalid("APP2 payload is outside the primary image"))?;
        if let Some(tiff) = payload.strip_prefix(MPF_APP2_IDENTIFIER) {
            if mp.is_some() {
                return Err(invalid("primary image declares more than one MPF index"));
            }
            mp = Some(parse_mp_index(tiff)?);
            tiff_start = segment.payload.start + MPF_APP2_IDENTIFIER.len();
        } else if let Some(payload) = payload.strip_prefix(ISO_GAIN_MAP_APP2_IDENTIFIER) {
            if payload.len() != 4 {
                return Err(invalid(
                    "primary ISO APP2 must declare only the four-byte version",
                ));
            }
            if u16::from_be_bytes([payload[0], payload[1]]) != 0 {
                return Err(invalid("unsupported primary ISO APP2 minimum version"));
            }
            if iso_declaration {
                return Err(invalid("primary image has duplicate ISO APP2 declarations"));
            }
            iso_declaration = true;
        } else if payload.starts_with(ICC_APP2_IDENTIFIER) {
            icc = true;
        }
    }
    let mp = mp.ok_or_else(|| invalid("primary image has no MPF index"))?;
    if mp.entries.len() != 2 {
        return Err(invalid("MPF index must describe exactly two images"));
    }
    if mp.entries[0].data_offset != 0 || mp.entries[0].image_size as usize != base.range.len() {
        return Err(invalid(
            "first MP entry must describe the primary image from the file start",
        ));
    }
    let expected = base
        .range
        .end
        .checked_sub(tiff_start)
        .ok_or_else(|| invalid("second image starts before the MPF TIFF header"))?;
    if mp.entries[1].data_offset as usize != expected
        || mp.entries[1].image_size as usize != gain_map.range.len()
    {
        return Err(invalid(
            "second MP entry does not describe the gain-map image",
        ));
    }

    let mut gain_iso = false;
    let mut gain_icc = false;
    for segment in &gain_map.segments {
        if segment.marker != 0xe2 {
            continue;
        }
        let payload = data
            .get(segment.payload.clone())
            .ok_or_else(|| invalid("APP2 payload is outside the gain-map image"))?;
        if let Some(payload) = payload.strip_prefix(ISO_GAIN_MAP_APP2_IDENTIFIER) {
            if payload.len() <= 4 {
                return Err(invalid(
                    "gain-map ISO APP2 must carry parameters after its version",
                ));
            }
            if gain_iso {
                return Err(invalid("gain-map image has duplicate ISO APP2 parameters"));
            }
            gain_iso = true;
        } else if payload.starts_with(ICC_APP2_IDENTIFIER) {
            gain_icc = true;
        }
    }
    Ok(DualLayerJpegIndex {
        base,
        gain_map,
        mp,
        mpf_tiff_start: tiff_start,
        base_has_iso_declaration: iso_declaration,
        gain_map_has_iso_parameters: gain_iso,
        base_has_icc: icc,
        gain_map_has_icc: gain_icc,
    })
}

// ---------------------------------------------------------------------------
// JPEG encoding and ISO 21496-1 serialization
// ---------------------------------------------------------------------------

pub fn encode_jpeg(
    width: u32,
    height: u32,
    channels: u8,
    samples: &[u8],
) -> Result<Vec<u8>, String> {
    encode_jpeg_with_quality(width, height, channels, samples, JPEG_QUALITY)
}

pub fn encode_jpeg_with_quality(
    width: u32,
    height: u32,
    channels: u8,
    samples: &[u8],
    quality: u8,
) -> Result<Vec<u8>, String> {
    if !(1..=100).contains(&quality) {
        return Err(invalid(format!(
            "JPEG quality {quality} is outside 1..=100"
        )));
    }
    if width == 0 || height == 0 || width > u16::MAX as u32 || height > u16::MAX as u32 {
        return Err(invalid(
            "JPEG dimensions are zero or exceed the u16 frame fields",
        ));
    }
    let color = match channels {
        1 => jpeg_encoder::ColorType::Luma,
        3 => jpeg_encoder::ColorType::Rgb,
        other => return Err(invalid(format!("unsupported JPEG channel count {other}"))),
    };
    let expected = (width as usize)
        .checked_mul(height as usize)
        .and_then(|pixels| pixels.checked_mul(channels as usize))
        .ok_or_else(|| invalid("JPEG sample count overflows"))?;
    if samples.len() != expected {
        return Err(invalid(format!(
            "JPEG input has {} samples, expected {expected} for {width}x{height}x{channels}",
            samples.len()
        )));
    }
    let mut jpeg = Vec::new();
    jpeg_encoder::Encoder::new(&mut jpeg, quality)
        .encode(samples, width as u16, height as u16, color)
        .map_err(|error| invalid(format!("JPEG encode failed: {error}")))?;
    Ok(jpeg)
}

fn push_u16_be(value: u16, output: &mut Vec<u8>) {
    output.extend_from_slice(&value.to_be_bytes());
}
fn push_u32_be(value: u32, output: &mut Vec<u8>) {
    output.extend_from_slice(&value.to_be_bytes());
}
fn push_i32_be(value: i32, output: &mut Vec<u8>) {
    output.extend_from_slice(&value.to_be_bytes());
}

/// Best rational in the ISO wire range, using bounded continued fractions.
/// Values that cannot meet a tight error budget are rejected instead of being
/// silently clamped or rounded to a different operation.
fn rational(value: f64, signed: bool) -> Result<(i64, u32), String> {
    let limit = if signed {
        if value.is_sign_negative() {
            1u64 << 31
        } else {
            i32::MAX as u64
        }
    } else {
        u32::MAX as u64
    };
    if !value.is_finite() || (!signed && value < 0.0) || value.abs() > limit as f64 {
        return Err(invalid(format!(
            "ISO rational value {value} is out of range"
        )));
    }
    let x = value.abs();
    let (mut p0, mut q0, mut p1, mut q1) = (0u64, 1u64, 1u64, 0u64);
    let mut remainder = x;
    loop {
        let a = remainder.floor();
        let k = (limit - p0).checked_div(p1).unwrap_or(u64::MAX).min(
            (u64::from(u32::MAX) - q0)
                .checked_div(q1)
                .unwrap_or(u64::MAX),
        );
        if a > k as f64 {
            let candidate = (p0 + k * p1, q0 + k * q1);
            if candidate.1 != 0
                && (q1 == 0
                    || (candidate.0 as f64 / candidate.1 as f64 - x).abs()
                        < (p1 as f64 / q1 as f64 - x).abs())
            {
                (p1, q1) = candidate;
            }
            break;
        }
        let a = a as u64;
        let (p, q) = (p0 + a * p1, q0 + a * q1);
        (p0, q0, p1, q1) = (p1, q1, p, q);
        let fraction = remainder - a as f64;
        if fraction == 0.0 || (p as f64 / q as f64 - x).abs() <= x * f64::EPSILON {
            break;
        }
        remainder = 1.0 / fraction;
    }
    if q1 == 0
        || (p1 as f64 / q1 as f64 - x).abs() > 1e-12_f64.max(x * 1e-9)
        || (x > 0.0 && p1 == 0)
    {
        return Err(invalid(format!(
            "ISO rational value {value} cannot meet the serialization error budget"
        )));
    }
    Ok((
        if value.is_sign_negative() {
            -(p1 as i64)
        } else {
            p1 as i64
        },
        q1 as u32,
    ))
}

fn append_rational(value: f64, signed: bool, output: &mut Vec<u8>) -> Result<(), String> {
    let (numerator, denominator) = rational(value, signed)?;
    if signed {
        push_i32_be(numerator as i32, output);
    } else {
        push_u32_be(numerator as u32, output);
    }
    push_u32_be(denominator, output);
    Ok(())
}

/// Serialize compact JPEG ISO parameters, excluding the APP2 namespace.
/// `IsoMeta` is already in the log2 domain used by ISO 21496-1.
pub(crate) fn serialize_iso_app2_payload(meta: &IsoMeta) -> Result<Vec<u8>, String> {
    crate::iso21496::validate_iso_meta(meta)?;
    if meta.base_rendition_is_hdr {
        return Err(invalid(
            "HDR-base ISO JPEG gain maps are outside static SDR JPEG export",
        ));
    }
    if !matches!(meta.channel_count, 1 | 3) {
        return Err(invalid(format!(
            "ISO JPEG supports one or three metadata channels, got {}",
            meta.channel_count
        )));
    }
    if meta.hdr_capacity_min < 0.0 {
        return Err(invalid("ISO HDR capacity minimum must be non-negative"));
    }
    let flags = if meta.channel_count == 3 { 0x80 } else { 0 }
        | if meta.use_base_color_space { 0x40 } else { 0 };
    let mut output = Vec::with_capacity(if meta.channel_count == 1 { 61 } else { 141 });
    push_u16_be(0, &mut output); // minimum version
    push_u16_be(0, &mut output); // writer version
    output.push(flags);
    append_rational(meta.hdr_capacity_min as f64, false, &mut output)?;
    append_rational(meta.hdr_capacity_max as f64, false, &mut output)?;
    for channel in 0..meta.channel_count {
        append_rational(meta.gain_map_min[channel] as f64, true, &mut output)?;
        append_rational(meta.gain_map_max[channel] as f64, true, &mut output)?;
        append_rational(meta.gamma[channel] as f64, false, &mut output)?;
        append_rational(meta.offset_sdr[channel] as f64, true, &mut output)?;
        append_rational(meta.offset_hdr[channel] as f64, true, &mut output)?;
    }
    crate::jpeg_gainmap_metadata::parse_iso(&output).map_err(|error| {
        invalid(format!(
            "serialized ISO metadata does not read back: {error}"
        ))
    })?;
    Ok(output)
}

/// Static capture metadata that may be carried by the primary JPEG.
#[derive(Debug, Clone, Copy, Default)]
pub struct StaticJpegMetadata<'a> {
    /// Bare TIFF payload, without JPEG's `Exif\0\0` prefix.
    pub exif_tiff: Option<&'a [u8]>,
    /// Complete ICC profile. It is split into as many APP2 chunks as needed.
    pub icc_profile: Option<&'a [u8]>,
    /// Complete XMP packet, without the APP1 namespace.
    pub xmp_packet: Option<&'a [u8]>,
}

/// Finished dual-layer JPEG and its exact image ranges.
#[derive(Debug, Clone)]
pub struct HdrJpegExport {
    pub bytes: Vec<u8>,
    pub primary_range: Range<usize>,
    pub gain_map_range: Range<usize>,
}

impl HdrJpegExport {
    pub fn primary_len(&self) -> usize {
        self.primary_range.len()
    }
    pub fn gain_map_len(&self) -> usize {
        self.gain_map_range.len()
    }
}

/// Assemble two encoded JPEGs and ISO parameters into the final static HDR JPEG.
pub fn assemble_hdr_jpeg(
    primary_jpeg: &[u8],
    gain_map_jpeg: &[u8],
    metadata: &IsoMeta,
    static_metadata: StaticJpegMetadata<'_>,
) -> Result<HdrJpegExport, String> {
    let iso_parameters = serialize_iso_app2_payload(metadata)?;
    assemble_hdr_jpeg_with_iso_parameters(
        primary_jpeg,
        gain_map_jpeg,
        metadata,
        static_metadata,
        &iso_parameters,
    )
}

pub(crate) fn validate_gain_color_space(metadata: &IsoMeta) -> Result<(), String> {
    if !metadata.use_base_color_space {
        return Err(invalid(
            "alternate gain application color space requires an ICC profile on the gain-map JPEG, which this assembly does not carry",
        ));
    }
    Ok(())
}

/// Assemble with already serialized ISO parameters. This crate-internal path
/// is used for standard ISO HEIF input so the source tmap's exact rational
/// numerators and denominators survive the JPEG remux.
pub(crate) fn assemble_hdr_jpeg_with_iso_parameters(
    primary_jpeg: &[u8],
    gain_map_jpeg: &[u8],
    metadata: &IsoMeta,
    static_metadata: StaticJpegMetadata<'_>,
    iso_parameters: &[u8],
) -> Result<HdrJpegExport, String> {
    validate_gain_color_space(metadata)?;
    crate::jpeg_gainmap_metadata::parse_iso(iso_parameters)
        .map_err(|error| invalid(format!("exact ISO metadata does not read back: {error}")))?;
    let primary_frame = single_image(primary_jpeg, "primary image")?.frame;
    if primary_frame.component_count() != 3 {
        return Err(invalid(format!(
            "primary JPEG has {} components, expected RGB",
            primary_frame.component_count()
        )));
    }
    let gain_frame = single_image(gain_map_jpeg, "gain-map image")?.frame;
    let expected_gain_components = u8::try_from(metadata.channel_count)
        .map_err(|_| invalid("ISO channel count exceeds u8"))?;
    // A single ISO parameter set may be shared by three gain samples.
    if gain_frame.component_count() != expected_gain_components
        && !(expected_gain_components == 1 && gain_frame.component_count() == 3)
    {
        return Err(invalid(format!(
            "gain-map JPEG has {} components but ISO metadata declares {expected_gain_components}",
            gain_frame.component_count()
        )));
    }
    let mut base_segments = Vec::new();

    let mut exif_payload = None;
    if let Some(tiff) = static_metadata.exif_tiff {
        let mut payload = b"Exif\0\0".to_vec();
        payload.extend_from_slice(tiff);
        if payload.len() > MAX_APP_SEGMENT_PAYLOAD {
            return Err(invalid("Exif payload exceeds one APP1 segment"));
        }
        exif_payload = Some(payload);
    }
    if let Some(payload) = &exif_payload {
        base_segments.push(AppSegment {
            marker: 0xe1,
            payload,
        });
    }

    let mut xmp_payload = None;
    if let Some(xmp) = static_metadata.xmp_packet {
        let mut payload = b"http://ns.adobe.com/xap/1.0/\0".to_vec();
        payload.extend_from_slice(xmp);
        if payload.len() > MAX_APP_SEGMENT_PAYLOAD {
            return Err(invalid("XMP payload exceeds one APP1 segment"));
        }
        xmp_payload = Some(payload);
    }
    if let Some(payload) = &xmp_payload {
        base_segments.push(AppSegment {
            marker: 0xe1,
            payload,
        });
    }

    let icc_chunks = match static_metadata.icc_profile {
        Some(profile) => split_icc_app2(profile)?,
        None => Vec::new(),
    };
    for payload in &icc_chunks {
        base_segments.push(AppSegment {
            marker: 0xe2,
            payload,
        });
    }

    let mut iso_declaration = ISO_GAIN_MAP_APP2_IDENTIFIER.to_vec();
    iso_declaration.extend_from_slice(&[0, 0, 0, 0]);
    base_segments.push(AppSegment {
        marker: 0xe2,
        payload: &iso_declaration,
    });

    let mut gain_payload = ISO_GAIN_MAP_APP2_IDENTIFIER.to_vec();
    gain_payload.extend_from_slice(iso_parameters);
    let gain_segments = [AppSegment {
        marker: 0xe2,
        payload: &gain_payload,
    }];

    let bytes = assemble_dual_layer_jpeg(&DualLayerJpegAssembly {
        base: primary_jpeg,
        gain_map: gain_map_jpeg,
        base_segments: &base_segments,
        gain_segments: &gain_segments,
    })?;
    let index = index_dual_layer_jpeg(&bytes)?;
    if !index.base_has_iso_declaration || !index.gain_map_has_iso_parameters {
        return Err(invalid("assembled output lost its ISO APP2 carriers"));
    }
    Ok(HdrJpegExport {
        primary_range: index.base.range.clone(),
        gain_map_range: index.gain_map.range.clone(),
        bytes,
    })
}
