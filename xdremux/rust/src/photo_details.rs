//! Fast on-demand inspection of photo EXIF and HDR metadata.
//!
//! Extracts camera shooting parameters (Make, Model, F-Number, Shutter, ISO,
//! Focal Length, Exposure Bias, DateTime, Dimensions) and HDR GainMap attributes
//! for both JPEG and HEIF/AVIF containers.

use std::fs;
use std::ops::Deref;
use std::path::Path;

use crate::edr;
use crate::isobmff::{self, ParsedMeta};
use crate::isobmff_write;

#[derive(Debug, Clone, Default)]
pub struct PhotoDetails {
    pub success: bool,
    pub error_message: Option<String>,

    // EXIF Shooting & Camera Parameters
    pub make: Option<String>,
    pub model: Option<String>,
    pub date_time: Option<String>,
    pub exposure_time: Option<String>,
    pub f_number: Option<String>,
    pub iso: Option<String>,
    pub focal_length: Option<String>,
    pub focal_length_35mm: Option<String>,
    pub exposure_bias: Option<String>,
    pub width: Option<u32>,
    pub height: Option<u32>,

    // Apple editing metadata. These are structural checks for converted
    // HEIF outputs, not claims that Apple Photos can render every feature.
    pub apple_photographic_styles: bool,
    pub apple_portrait: bool,

    // HDR GainMap Properties
    pub hdr_kind: Option<String>,
    pub apple_gain_map: bool,
    pub hdr_parse_error: Option<String>,
    pub edr_scale: Option<f64>,
    pub gain_map_max: Option<f64>,

    pub apple: Option<serde_json::Value>,

    // OPPO private tail data, see `oppo_details`. Absent without a tail.
    pub oppo: Option<serde_json::Value>,
    // Xiaomi private photo data, see `xiaomi_details`. Absent when none of
    // the checked fields are present.
    pub xiaomi: Option<serde_json::Value>,
}

impl PhotoDetails {
    pub fn to_json(&self) -> serde_json::Value {
        let mut map = serde_json::Map::new();
        map.insert("success".into(), serde_json::Value::Bool(self.success));
        map.insert(
            "applePhotographicStyles".into(),
            serde_json::Value::Bool(self.apple_photographic_styles),
        );
        map.insert(
            "applePortrait".into(),
            serde_json::Value::Bool(self.apple_portrait),
        );
        if let Some(err) = &self.error_message {
            map.insert(
                "errorMessage".into(),
                serde_json::Value::String(err.clone()),
            );
        }
        if let Some(v) = &self.make {
            map.insert("make".into(), serde_json::Value::String(v.clone()));
        }
        if let Some(v) = &self.model {
            map.insert("model".into(), serde_json::Value::String(v.clone()));
        }
        if let Some(v) = &self.date_time {
            map.insert("dateTime".into(), serde_json::Value::String(v.clone()));
        }
        if let Some(v) = &self.exposure_time {
            map.insert("exposureTime".into(), serde_json::Value::String(v.clone()));
        }
        if let Some(v) = &self.f_number {
            map.insert("fNumber".into(), serde_json::Value::String(v.clone()));
        }
        if let Some(v) = &self.iso {
            map.insert("iso".into(), serde_json::Value::String(v.clone()));
        }
        if let Some(v) = &self.focal_length {
            map.insert("focalLength".into(), serde_json::Value::String(v.clone()));
        }
        if let Some(v) = &self.focal_length_35mm {
            map.insert(
                "focalLength35mm".into(),
                serde_json::Value::String(v.clone()),
            );
        }
        if let Some(v) = &self.exposure_bias {
            map.insert("exposureBias".into(), serde_json::Value::String(v.clone()));
        }
        if let Some(v) = self.width {
            map.insert("width".into(), serde_json::Value::Number(v.into()));
        }
        if let Some(v) = self.height {
            map.insert("height".into(), serde_json::Value::Number(v.into()));
        }
        if self.apple_gain_map {
            map.insert("appleGainMap".into(), serde_json::Value::Bool(true));
        }
        if let Some(v) = &self.hdr_kind {
            map.insert("hdrKind".into(), serde_json::Value::String(v.clone()));
        }
        if let Some(v) = &self.hdr_parse_error {
            map.insert("hdrParseError".into(), serde_json::Value::String(v.clone()));
        }
        if let Some(v) = self.edr_scale {
            if let Some(n) = serde_json::Number::from_f64(v) {
                map.insert("edrScale".into(), serde_json::Value::Number(n));
            }
        }
        if let Some(v) = self.gain_map_max {
            if let Some(n) = serde_json::Number::from_f64(v) {
                map.insert("gainMapMax".into(), serde_json::Value::Number(n));
            }
        }
        if let Some(v) = &self.oppo {
            map.insert("oppo".into(), v.clone());
        }
        if let Some(v) = &self.apple {
            map.insert("apple".into(), v.clone());
        }
        if let Some(v) = &self.xiaomi {
            map.insert("xiaomi".into(), v.clone());
        }
        serde_json::Value::Object(map)
    }
}

#[derive(Clone, Copy)]
struct Bo(bool); // true = big-endian ("MM"), false = little-endian ("II")

impl Bo {
    #[inline]
    fn u16(self, b: &[u8]) -> u16 {
        if self.0 {
            u16::from_be_bytes([b[0], b[1]])
        } else {
            u16::from_le_bytes([b[0], b[1]])
        }
    }

    #[inline]
    fn u32(self, b: &[u8]) -> u32 {
        if self.0 {
            u32::from_be_bytes([b[0], b[1], b[2], b[3]])
        } else {
            u32::from_le_bytes([b[0], b[1], b[2], b[3]])
        }
    }

    #[inline]
    fn i32(self, b: &[u8]) -> i32 {
        if self.0 {
            i32::from_be_bytes([b[0], b[1], b[2], b[3]])
        } else {
            i32::from_le_bytes([b[0], b[1], b[2], b[3]])
        }
    }
}

fn tiff_header(tiff: &[u8]) -> Option<(Bo, u32)> {
    if tiff.len() < 8 {
        return None;
    }
    let bo = match &tiff[0..2] {
        b"MM" => Bo(true),
        b"II" => Bo(false),
        _ => return None,
    };
    if bo.u16(&tiff[2..4]) != 42 {
        return None;
    }
    Some((bo, bo.u32(&tiff[4..8])))
}

#[inline]
fn type_size(typ: u16) -> usize {
    match typ {
        1 | 2 | 6 | 7 => 1,
        3 | 8 => 2,
        4 | 9 | 11 => 4,
        5 | 10 | 12 => 8,
        _ => 1,
    }
}

struct IfdEntry {
    tag: u16,
    typ: u16,
    count: u32,
    val_bytes: [u8; 4],
    val_offset: u32,
}

enum EntryData<'a> {
    Inline([u8; 4], usize),
    Borrowed(&'a [u8]),
}

impl<'a> Deref for EntryData<'a> {
    type Target = [u8];
    fn deref(&self) -> &[u8] {
        match self {
            EntryData::Inline(b, len) => &b[..*len],
            EntryData::Borrowed(s) => s,
        }
    }
}

fn read_ifd(tiff: &[u8], bo: Bo, ifd_off: u32) -> Option<Vec<IfdEntry>> {
    let base = ifd_off as usize;
    if base + 2 > tiff.len() {
        return None;
    }
    let count = bo.u16(&tiff[base..base + 2]) as usize;
    let entries_start = base + 2;
    if entries_start + count * 12 > tiff.len() {
        return None;
    }
    let mut entries = Vec::with_capacity(count);
    for i in 0..count {
        let e = entries_start + i * 12;
        let tag = bo.u16(&tiff[e..e + 2]);
        let typ = bo.u16(&tiff[e + 2..e + 4]);
        let cnt = bo.u32(&tiff[e + 4..e + 8]);
        let mut val_bytes = [0u8; 4];
        val_bytes.copy_from_slice(&tiff[e + 8..e + 12]);
        let val_offset = bo.u32(&val_bytes);
        entries.push(IfdEntry {
            tag,
            typ,
            count: cnt,
            val_bytes,
            val_offset,
        });
    }
    Some(entries)
}

fn entry_bytes<'a>(tiff: &'a [u8], _bo: Bo, entry: &IfdEntry) -> Option<EntryData<'a>> {
    let total = (entry.count as usize).checked_mul(type_size(entry.typ))?;
    if total <= 4 {
        Some(EntryData::Inline(entry.val_bytes, total))
    } else {
        let off = entry.val_offset as usize;
        if off.checked_add(total)? <= tiff.len() {
            Some(EntryData::Borrowed(&tiff[off..off + total]))
        } else {
            None
        }
    }
}

fn read_ascii(tiff: &[u8], bo: Bo, entry: &IfdEntry) -> Option<String> {
    let bytes = entry_bytes(tiff, bo, entry)?;
    let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
    let s = String::from_utf8_lossy(&bytes[..end]).trim().to_string();
    if s.is_empty() {
        None
    } else {
        Some(s)
    }
}

fn read_u32(tiff: &[u8], bo: Bo, entry: &IfdEntry) -> Option<u32> {
    let bytes = entry_bytes(tiff, bo, entry)?;
    match entry.typ {
        3 if bytes.len() >= 2 => Some(bo.u16(&bytes[0..2]) as u32),
        4 if bytes.len() >= 4 => Some(bo.u32(&bytes[0..4])),
        _ => None,
    }
}

fn read_urational(tiff: &[u8], bo: Bo, entry: &IfdEntry) -> Option<(u32, u32)> {
    if entry.typ != 5 {
        return None;
    }
    let bytes = entry_bytes(tiff, bo, entry)?;
    if bytes.len() < 8 {
        return None;
    }
    Some((bo.u32(&bytes[0..4]), bo.u32(&bytes[4..8])))
}

fn read_srational(tiff: &[u8], bo: Bo, entry: &IfdEntry) -> Option<(i32, i32)> {
    if entry.typ != 10 {
        return None;
    }
    let bytes = entry_bytes(tiff, bo, entry)?;
    if bytes.len() < 8 {
        return None;
    }
    Some((bo.i32(&bytes[0..4]), bo.i32(&bytes[4..8])))
}

fn format_exposure_time(num: u32, den: u32) -> Option<String> {
    if num == 0 || den == 0 {
        return None;
    }
    if num >= den {
        if num % den == 0 {
            Some(format!("{}s", num / den))
        } else {
            Some(format!("{:.1}s", num as f64 / den as f64))
        }
    } else {
        let frac = (den as f64 / num as f64).round() as u64;
        Some(format!("1/{}s", frac))
    }
}

fn format_f_number(num: u32, den: u32) -> Option<String> {
    if num == 0 || den == 0 {
        return None;
    }
    let val = num as f64 / den as f64;
    if (val * 10.0).round() == val * 10.0 {
        Some(format!("f/{:.1}", val))
    } else {
        Some(format!("f/{:.2}", val))
    }
}

fn format_focal_length(num: u32, den: u32) -> Option<String> {
    if num == 0 || den == 0 {
        return None;
    }
    let val = num as f64 / den as f64;
    Some(format!("{:.1}mm", val))
}

fn format_exposure_bias(num: i32, den: i32) -> Option<String> {
    if den == 0 {
        return None;
    }
    let val = num as f64 / den as f64;
    if val.abs() < 0.01 {
        Some("0.0 EV".to_string())
    } else if val > 0.0 {
        Some(format!("+{:.1} EV", val))
    } else {
        Some(format!("{:.1} EV", val))
    }
}

fn format_date_time(raw: String) -> String {
    // Standard Exif date is "YYYY:MM:DD HH:MM:SS" -> convert date colons to hyphens
    if raw.len() >= 10 && raw.as_bytes()[4] == b':' && raw.as_bytes()[7] == b':' {
        let mut chars: Vec<char> = raw.chars().collect();
        chars[4] = '-';
        chars[7] = '-';
        chars.into_iter().collect()
    } else {
        raw
    }
}

// Apple MakerNote offsets are relative to the note, independent of the
// enclosing EXIF byte order. Tags 33 and 48 are raw camera parameters.
fn apple_maker_details(note: &[u8]) -> Option<serde_json::Value> {
    const HEADER: &[u8] = b"Apple iOS\0\0\x01MM";
    if !note.starts_with(HEADER) {
        return None;
    }
    let bo = Bo(true);
    let entries = read_ifd(note, bo, HEADER.len() as u32)?;
    let mut fields = serde_json::Map::new();
    for e in &entries {
        let key = match e.tag {
            1 => "version",
            4 => "aeStable",
            7 => "afStable",
            17 => "contentIdentifier",
            33 => "hdrHeadroom",
            39 => "signalToNoiseRatio",
            43 => "photoIdentifier",
            45 => "colorTemperature",
            47 => "focusPosition",
            48 => "hdrGain",
            61 => "afConfidence",
            _ => continue,
        };
        let value = match (e.tag, e.typ, e.count) {
            (17 | 43, 2, _) => read_ascii(note, bo, e).map(serde_json::Value::from),
            (33 | 39 | 48, 10, 1) => read_srational(note, bo, e)
                .filter(|(_, d)| *d != 0)
                .map(|(n, d)| serde_json::Value::from(f64::from(n) / f64::from(d))),
            (4 | 7, 9, 1) if e.val_offset <= 1 => Some((e.val_offset == 1).into()),
            (1 | 45 | 47 | 61, 9, 1) => Some(bo.i32(&e.val_bytes).into()),
            _ => None,
        };
        if let Some(value) = value {
            fields.insert(key.into(), value);
        }
    }
    (!fields.is_empty()).then_some(serde_json::Value::Object(fields))
}

/// Parse EXIF IFD0 and ExifSubIFD tags from raw TIFF data.
fn parse_tiff_exif(tiff: &[u8], details: &mut PhotoDetails) {
    let (bo, ifd0_off) = match tiff_header(tiff) {
        Some(h) => h,
        None => return,
    };
    let ifd0 = match read_ifd(tiff, bo, ifd0_off) {
        Some(entries) => entries,
        None => return,
    };

    let mut exif_ifd_off = None;
    let mut fallback_datetime = None;

    for e in &ifd0 {
        match e.tag {
            0x010F => details.make = read_ascii(tiff, bo, e),
            0x0110 => details.model = read_ascii(tiff, bo, e),
            0x0132 => fallback_datetime = read_ascii(tiff, bo, e),
            0x0100 if details.width.is_none() => {
                details.width = read_u32(tiff, bo, e).filter(|value| *value > 0)
            }
            0x0101 if details.height.is_none() => {
                details.height = read_u32(tiff, bo, e).filter(|value| *value > 0)
            }
            0x8769 => exif_ifd_off = Some(e.val_offset),
            _ => {}
        }
    }

    if let Some(sub_off) = exif_ifd_off {
        if let Some(sub_entries) = read_ifd(tiff, bo, sub_off) {
            for e in &sub_entries {
                match e.tag {
                    0x829A => {
                        if let Some((n, d)) = read_urational(tiff, bo, e) {
                            details.exposure_time = format_exposure_time(n, d);
                        }
                    }
                    0x829D => {
                        if let Some((n, d)) = read_urational(tiff, bo, e) {
                            details.f_number = format_f_number(n, d);
                        }
                    }
                    0x8827 => {
                        if let Some(iso_val) = read_u32(tiff, bo, e) {
                            details.iso = Some(format!("ISO {iso_val}"));
                        }
                    }
                    0x9003 => {
                        if let Some(dt) = read_ascii(tiff, bo, e) {
                            details.date_time = Some(format_date_time(dt));
                        }
                    }
                    0x9204 => {
                        if let Some((n, d)) = read_srational(tiff, bo, e) {
                            details.exposure_bias = format_exposure_bias(n, d);
                        }
                    }
                    0x927C if e.typ == 7 && details.apple.is_none() => {
                        details.apple =
                            entry_bytes(tiff, bo, e).and_then(|note| apple_maker_details(&note));
                    }
                    0x920A => {
                        if let Some((n, d)) = read_urational(tiff, bo, e) {
                            details.focal_length = format_focal_length(n, d);
                        }
                    }
                    0xA405 => {
                        if let Some(fl35) = read_u32(tiff, bo, e) {
                            details.focal_length_35mm = Some(format!("{fl35}mm"));
                        }
                    }
                    0xA002 if details.width.is_none() => {
                        details.width = read_u32(tiff, bo, e).filter(|value| *value > 0)
                    }
                    0xA003 if details.height.is_none() => {
                        details.height = read_u32(tiff, bo, e).filter(|value| *value > 0)
                    }
                    _ => {}
                }
            }
        }
    }

    if details.date_time.is_none() {
        if let Some(dt) = fallback_datetime {
            details.date_time = Some(format_date_time(dt));
        }
    }
}

fn find_tiff_slice(bytes: &[u8]) -> Option<&[u8]> {
    if let Some(pos) = bytes.windows(6).position(|w| w == b"Exif\0\0") {
        let tiff = &bytes[pos + 6..];
        if tiff.starts_with(b"II*\0") || tiff.starts_with(b"MM\0*") {
            return Some(tiff);
        }
    }
    if let Some(pos) = bytes
        .windows(4)
        .position(|w| w == b"II*\0" || w == b"MM\0*")
    {
        return Some(&bytes[pos..]);
    }
    None
}

const APPLE_GAIN_MAP_URI: &[u8] = b"urn:com:apple:photo:2020:aux:hdrgainmap\0";

// An iPhone still can carry both ISO tmap and an Apple auxiliary image.
fn has_apple_gain_map(meta: &ParsedMeta) -> bool {
    meta.refs.iter().any(|link| {
        link.rtype == "auxl"
            && link.to.contains(&meta.primary_id)
            && isobmff::item_property(meta, link.from, "auxC")
                .and_then(|aux| aux.raw.get(12..))
                .is_some_and(|uri| uri.starts_with(APPLE_GAIN_MAP_URI))
    })
}

fn inspect_heif_hdr(
    data: &[u8],
    meta: &ParsedMeta,
    tiff: Option<&[u8]>,
    details: &mut PhotoDetails,
) {
    use crate::iso_validate::read_item_payload;
    if let Some((id, _)) = isobmff::primary_tone_map(meta) {
        details.hdr_kind = Some("iso".into());
        match read_item_payload(data, meta, id)
            .and_then(|bytes| crate::iso21496::parse_heif_tmap_payload(&bytes))
        {
            Ok(map) => {
                let stops = map.hdr_capacity_min.max(map.hdr_capacity_max);
                details.edr_scale = Some(f64::from(stops).exp2()).filter(|v| v.is_finite());
                details.gain_map_max = map.gain_map_max.into_iter().reduce(f32::max).map(f64::from);
            }
            Err(error) => details.hdr_parse_error = Some(error),
        }
        return;
    }

    for link in meta
        .refs
        .iter()
        .filter(|r| r.rtype == "auxl" && r.to.contains(&meta.primary_id))
    {
        let Some(aux) = isobmff::item_property(meta, link.from, "auxC") else {
            continue;
        };
        let Some(uri) = aux.raw.get(12..) else {
            continue;
        };
        if uri.starts_with(b"urn:iso:std:iso:ts:21496:-1\0") {
            details.hdr_kind = Some("iso".into());
            return;
        }
        if !uri.starts_with(APPLE_GAIN_MAP_URI) {
            continue;
        }
        details.hdr_kind = Some("apple".into());
        // HEIC XMP carries linear headroom. MakerNote 33/48 yield stops.
        let headroom = meta
            .refs
            .iter()
            .filter(|r| {
                r.rtype == "cdsc" && (r.to.contains(&link.from) || r.to.contains(&meta.primary_id))
            })
            .find_map(|r| {
                if !meta
                    .items
                    .iter()
                    .any(|i| i.item_id == r.from && i.itype == "mime")
                {
                    return None;
                }
                let xmp = read_item_payload(data, meta, r.from).ok()?;
                let (_, value) = crate::jpeg_gainmap_metadata::apple_xmp_fields(&xmp).ok()?;
                value.filter(|v| v.is_finite() && *v >= 1.0).map(f64::from)
            })
            .or_else(|| {
                let stops = crate::jpeg_gainmap_metadata::apple_exif_stops(tiff?).ok()?;
                Some(f64::from(stops).exp2())
            });
        details.edr_scale = headroom;
        details.gain_map_max = headroom.map(f64::log2);
        return;
    }
    if meta.items.iter().any(|item| item.itype == "tmap") {
        details.hdr_parse_error = Some("No valid tone map linked to the primary image".into());
    }
}

fn inspect_uhdr(floats: &[f32], scale_index: usize, details: &mut PhotoDetails) {
    details.edr_scale = floats
        .get(scale_index)
        .copied()
        .filter(|v| v.is_finite() && *v > 0.0)
        .map(f64::from);
    details.gain_map_max = floats
        .get(4..7)
        .and_then(|rgb| rgb.iter().copied().reduce(f32::max))
        .filter(|v| v.is_finite() && *v > 0.0)
        .map(|v| f64::from(v).log2());
}

/// Inspects photo details from in-memory photo buffer.
pub fn inspect_photo_details_from_bytes(data: &[u8]) -> PhotoDetails {
    let mut details = PhotoDetails {
        success: true,
        ..Default::default()
    };

    // 1. JPEG path
    if data.starts_with(b"\xff\xd8\xff") {
        let mut pos = 2;
        let mut tiff_slice: Option<&[u8]> = None;
        while pos + 4 <= data.len() {
            if data[pos] != 0xFF {
                pos += 1;
                continue;
            }
            let marker = data[pos + 1];
            if marker == 0xD9 || marker == 0xDA {
                break;
            }
            if marker == 0x00 || marker == 0xFF || (0xD0..=0xD7).contains(&marker) {
                pos += 2;
                continue;
            }
            let seg_len = u16::from_be_bytes([data[pos + 2], data[pos + 3]]) as usize;
            if seg_len < 2 || pos + 2 + seg_len > data.len() {
                break;
            }
            let payload = &data[pos + 4..pos + 2 + seg_len];
            if marker == 0xE1 && tiff_slice.is_none() {
                if let Some(tiff) = find_tiff_slice(payload) {
                    tiff_slice = Some(tiff);
                }
            } else if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2) && payload.len() >= 5 {
                if details.height.is_none() {
                    details.height = Some(u16::from_be_bytes([payload[1], payload[2]]) as u32);
                }
                if details.width.is_none() {
                    details.width = Some(u16::from_be_bytes([payload[3], payload[4]]) as u32);
                }
            }
            pos += 2 + seg_len;
        }

        if let Some(tiff) = tiff_slice {
            parse_tiff_exif(tiff, &mut details);
        }
    }
    // 2. HEIF / ISO BMFF path
    else if data.len() >= 12 && &data[4..8] == b"ftyp" {
        details.apple_photographic_styles = crate::verify_photographic_styles(data);
        details.apple_portrait =
            crate::verify_portrait_graph(data) || crate::huawei_portrait_output_ok(data);
        let exif = isobmff_write::read_exif_payload(data).ok().flatten();
        let tiff = exif.as_deref().and_then(find_tiff_slice);
        if let Some(tiff) = tiff {
            parse_tiff_exif(tiff, &mut details);
        }
        if let Ok(extracted) = crate::extract_lhdr_or_uhdr_from_bytes(data) {
            if extracted.mode == "uhdr" {
                inspect_uhdr(&extracted.meta_floats, 18, &mut details);
            } else {
                let edr = f64::from(edr::edr_scale_calculator(&extracted.meta_floats));
                details.edr_scale = Some(edr);
                details.gain_map_max = Some(edr.max(1.0).log2());
            }
            details.hdr_kind = Some(extracted.mode);
        }
        let meta = isobmff::parse_source_meta(data);
        if let Ok(meta) = &meta {
            details.apple_gain_map = has_apple_gain_map(meta);
        }
        if details.hdr_kind.is_none() {
            match &meta {
                Ok(meta) => inspect_heif_hdr(data, meta, tiff, &mut details),
                Err(error) => details.hdr_parse_error = Some(error.to_string()),
            }
        }
        // IFD0 on some Xiaomi HEICs stores 0×0. That is not a size: use the
        // primary item's ispe. The first ispe in the file is the 512×512
        // thumbnail, and madrid_image is the framed picture, not this field.
        if details.width.is_none() || details.height.is_none() {
            if let Ok(meta) = meta {
                if let Some((w, h)) = crate::isobmff::primary_image_dimensions(&meta) {
                    details.width = Some(w);
                    details.height = Some(h);
                }
            }
        }
    }

    // 3. Identity metadata for styles is not evidence of HDR.
    if data.starts_with(b"\xff\xd8") {
        use crate::uhdr_jpeg::GainMapKind;
        match crate::uhdr_jpeg::parse_with_kind(data) {
            Ok(Some((info, kind))) => {
                details.hdr_kind = match kind {
                    GainMapKind::Identity => None,
                    GainMapKind::Apple => Some("apple".into()),
                    GainMapKind::UltraHdr => Some("uhdr-jpeg".into()),
                };
                if details.hdr_kind.is_some() {
                    inspect_uhdr(&info.meta_floats, 17, &mut details);
                }
            }
            Err(error) => details.hdr_parse_error = Some(error),
            _ => {}
        }
    }

    // 4. OPPO private tail, then Xiaomi private data. Each brand is its own
    // optional object and is omitted when that brand wrote nothing we report.
    details.oppo = crate::oppo_details::inspect(data);
    details.xiaomi = crate::xiaomi_details::inspect(data);

    details
}

/// Make and Model from the first TIFF header in `data` that carries either.
pub(crate) fn camera_make_model(data: &[u8]) -> (Option<String>, Option<String>) {
    let mut offset = 0;
    while offset + 8 <= data.len() {
        let rest = &data[offset..];
        let Some(found) = rest
            .windows(4)
            .position(|window| window == b"MM\x00*" || window == b"II*\x00")
        else {
            break;
        };
        let at = offset + found;
        if let Some((make, model)) = tiff_make_model(&data[at..]) {
            if make.is_some() || model.is_some() {
                return (make, model);
            }
        }
        offset = at + 4;
    }
    (None, None)
}

fn tiff_make_model(tiff: &[u8]) -> Option<(Option<String>, Option<String>)> {
    let (bo, ifd0_off) = tiff_header(tiff)?;
    let ifd0 = read_ifd(tiff, bo, ifd0_off)?;
    let mut make = None;
    let mut model = None;
    for entry in &ifd0 {
        match entry.tag {
            0x010F => make = read_ascii(tiff, bo, entry),
            0x0110 => model = read_ascii(tiff, bo, entry),
            _ => {}
        }
    }
    Some((make, model))
}

/// Inspects photo details from a file path.
pub fn inspect_photo_details<P: AsRef<Path>>(path: P) -> Result<PhotoDetails, String> {
    let data = fs::read(path).map_err(|e| format!("cannot read photo file: {e}"))?;
    Ok(inspect_photo_details_from_bytes(&data))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn apple_details_use_note_relative_offsets_and_preserve_false() {
        let mut note = crate::styles_scaffold::build_maker_note();
        let fields = apple_maker_details(&note).unwrap();
        assert_eq!(fields["photoIdentifier"].as_str().unwrap().len(), 36);
        note[16..28].copy_from_slice(&[0, 4, 0, 9, 0, 0, 0, 1, 0, 0, 0, 0]);
        assert_eq!(apple_maker_details(&note).unwrap()["aeStable"], false);
        note[0] = 0;
        assert!(apple_maker_details(&note).is_none());
    }

    #[test]
    fn apple_auxiliary_requires_primary_link_and_uses_linear_xmp_headroom() {
        use isobmff::*;
        let xmp = br#"<d xmlns:h="http://ns.apple.com/HDRGainMap/1.0/" h:HDRGainMapVersion="131072" h:HDRGainMapHeadroom="3.765441"/>"#;
        let mut meta =
            parse_source_meta(include_bytes!("../tests/fixtures/apple_live_flat_red.heic"))
                .unwrap();
        let gain = 900;
        let mime = 901;
        meta.props.push(PropertyInfo {
            index: 900,
            ptype: "auxC".into(),
            raw: make_box(
                b"auxC",
                b"\0\0\0\0urn:com:apple:photo:2020:aux:hdrgainmap\0",
            ),
        });
        meta.ipma_entries.push(IpmaEntry {
            item_id: gain,
            associations: vec![(900, false)],
        });
        meta.refs.push(IrefEntry {
            rtype: "auxl".into(),
            from: gain,
            to: vec![meta.primary_id],
        });
        assert!(has_apple_gain_map(&meta));
        let mut d = PhotoDetails::default();
        inspect_heif_hdr(xmp, &meta, None, &mut d);
        assert_eq!(d.hdr_kind.as_deref(), Some("apple"));
        assert_eq!(d.edr_scale, None);
        meta.items.push(ItemInfo {
            item_id: mime,
            itype: "mime".into(),
            flags: 0,
            raw_infe: vec![],
        });
        meta.iloc_entries.push(IlocEntry {
            item_id: mime,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(0, xmp.len() as u64)],
        });
        meta.refs.push(IrefEntry {
            rtype: "cdsc".into(),
            from: mime,
            to: vec![gain],
        });
        inspect_heif_hdr(xmp, &meta, None, &mut d);
        assert!((d.edr_scale.unwrap() - 3.765441).abs() < 1e-5);
        assert!((d.gain_map_max.unwrap() - 1.912819).abs() < 1e-5);
        meta.refs.retain(|r| r.from != gain);
        assert!(!has_apple_gain_map(&meta));
        let mut d = PhotoDetails::default();
        inspect_heif_hdr(xmp, &meta, None, &mut d);
        assert!(d.hdr_kind.is_none());
    }

    #[test]
    fn inspects_real_jpeg_sample_if_present() {
        let path = r"C:\Users\Beet\Desktop\Find X10\IMG20260910130102.jpg";
        if let Ok(details) = inspect_photo_details(path) {
            println!("JPEG details: {:?}", details);
            assert!(details.success);
            assert!(details.model.is_some());
            assert!(details.f_number.is_some());
            assert!(details.exposure_time.is_some());
            assert!(details.focal_length.is_some());
            assert!(details.iso.is_some());
            assert!(details.width.is_some());
            assert!(details.height.is_some());
        }
    }

    /// Xiaomi HEIC writes 0×0 into IFD0. The displayed size is the primary
    /// item, not that zero, the 512×512 thumbnail, or madrid_image.
    #[test]
    fn xiaomi_heic_zero_exif_uses_primary_image_size() {
        let dir = "/Volumes/MacData/XDRemux/test-media/xiaomi-mix-flip-2/photos";
        let cases = [
            ("IMG_20261130_225200.HEIC", 3072, 4552),
            ("IMG_20261130_225203.HEIC", 3072, 4552),
            ("IMG_20261130_225206.HEIC", 3072, 4552),
            ("IMG_20261130_225208.HEIC", 3072, 4552),
            ("IMG_20261130_225215.HEIC", 3072, 4552),
            ("IMG_20261130_225217.HEIC", 3072, 4552),
            ("IMG_20261130_225218.HEIC", 3072, 4552),
            ("IMG_20261130_225220.HEIC", 3072, 4552),
            ("IMG_20261130_225223.HEIC", 3072, 4552),
            ("IMG_20261130_225226.HEIC", 3072, 4552),
            ("IMG_20261130_225228.HEIC", 3072, 4552),
            ("IMG_20261130_225229.HEIC", 3072, 4552),
            ("IMG_20261130_225311.HEIC", 3072, 4096),
            ("IMG_20261130_225312.HEIC", 3072, 4096),
            ("IMG_20261130_225313.HEIC", 3072, 4096),
        ];
        let mut seen = 0;
        for (name, width, height) in cases {
            let path = format!("{dir}/{name}");
            let Ok(details) = inspect_photo_details(&path) else {
                continue;
            };
            seen += 1;
            assert_eq!(details.width, Some(width), "{name}");
            assert_eq!(details.height, Some(height), "{name}");
        }
        if seen == 0 {
            return;
        }
        assert_eq!(seen, cases.len());
    }

    #[test]
    fn inspects_real_heic_sample_if_present() {
        let path = r"C:\Users\Beet\Desktop\Find X10\IMG20260910130226.heic";
        if let Ok(data) = fs::read(path) {
            let res = isobmff_write::read_exif_payload(&data);
            println!(
                "HEIC read_exif_payload res: {:?}",
                res.as_ref()
                    .map(|p| p.as_ref().map(|v| &v[..v.len().min(32)]))
            );
            let details = inspect_photo_details(path).unwrap();
            println!("HEIC details: {:?}", details);
        }
    }
}
