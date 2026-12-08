//! Xiaomi private photo data for the details view.
//!
//! Only fields checked on MIX Flip 2 originals are reported. Opaque blobs are
//! a name and a length. Gain-map metadata stays in the HDR summary.
//! See the MIX Flip 2 sample note: JPEG APP segments versus HEIF items.

use std::io::Read;

use flate2::read::{DeflateDecoder, ZlibDecoder};
use serde_json::{json, Map, Value};

const SWITCH_KEYS: &[&str] = &[
    "time_switch",
    "model_switch",
    "exif_switch",
    "mi_logo_switch",
    "custom_signature_enable",
    "custom_icon_enable",
    "dynamic_effect_switch",
    "drive_mode_switch",
    "altitude_switch",
];

/// What a Xiaomi camera wrote into `data`, or `None` when none of the
/// checked fields or opaque blobs are present.
pub fn inspect(data: &[u8]) -> Option<Value> {
    let mut report = Map::new();
    let mut entries: Vec<Value> = Vec::new();

    if let Some(length) = maker_note_length(data) {
        report.insert("makerNote".into(), json!({ "length": length }));
        entries.push(json!({ "name": "MakerNote", "length": length }));
    }
    if let Some(watermark) = watermark(data) {
        report.insert("watermark".into(), watermark);
    }
    if let Some(madrid) = madrid(data) {
        report.insert("madrid".into(), madrid);
    }
    if heif_item_type(data, "User") {
        report.insert("user".into(), json!(true));
    }
    if let Some(length) = app_payloads(data, b"ALGO_COMMON")
        .into_iter()
        .map(|payload| payload.len())
        .sum::<usize>()
        .checked()
    {
        entries.push(json!({ "name": "ALGO_COMMON", "length": length }));
    }
    if let Some(length) = qti_debug_length(data) {
        entries.push(json!({ "name": "QTI debug", "length": length }));
    }
    if !entries.is_empty() {
        report.insert("entries".into(), Value::Array(entries));
    }
    if report.is_empty() || !identified_as_xiaomi(data, &report) {
        None
    } else {
        Some(Value::Object(report))
    }
}

/// Make/Model says Xiaomi or Redmi, or a marker this parser already treats
/// as Xiaomi is present. A lone `User` item or QTI debug blob is not enough.
fn identified_as_xiaomi(data: &[u8], report: &Map<String, Value>) -> bool {
    let (make, model) = crate::photo_details::camera_make_model(data);
    if brand_matches(&[make.as_deref(), model.as_deref()], &["xiaomi", "redmi"]) {
        return true;
    }
    report.contains_key("makerNote")
        || report.contains_key("watermark")
        || report.contains_key("madrid")
        || report
            .get("entries")
            .and_then(Value::as_array)
            .is_some_and(|entries| entries.iter().any(|entry| entry["name"] == "ALGO_COMMON"))
}

fn brand_matches(fields: &[Option<&str>], needles: &[&str]) -> bool {
    fields.iter().flatten().any(|field| {
        let lower = field.to_ascii_lowercase();
        needles.iter().any(|needle| lower.contains(needle))
    })
}

trait NonZeroSum {
    fn checked(self) -> Option<usize>;
}

impl NonZeroSum for usize {
    fn checked(self) -> Option<usize> {
        (self > 0).then_some(self)
    }
}

fn watermark(data: &[u8]) -> Option<Value> {
    let mut report = Map::new();
    if let Some(customize) = customize(data) {
        if let Some(device) = customize.get("waterName").and_then(Value::as_str) {
            if !device.is_empty() {
                report.insert("device".into(), json!(device));
            }
        }
        if let Some(logo) = customize.get("waterLogo").and_then(Value::as_str) {
            if !logo.is_empty() {
                report.insert("logo".into(), json!(logo));
            }
        }
    }
    if let Some(switches) = switches(data) {
        report.insert("switches".into(), switches);
    }
    (!report.is_empty()).then_some(Value::Object(report))
}

/// `XIAOMI_CUSTOMIZE` JSON, then the nested `889e` object. JPEG only.
fn customize(data: &[u8]) -> Option<Value> {
    let payload = app_payloads(data, b"XIAOMI_CUSTOMIZE").into_iter().next()?;
    let start = payload.iter().position(|byte| *byte == b'{')?;
    let outer: Value = serde_json::from_slice(&payload[start..]).ok()?;
    let nested = outer.get("889e")?.as_str()?;
    serde_json::from_str(nested).ok()
}

fn switches(data: &[u8]) -> Option<Value> {
    let payload = app_payloads(data, b"CLOUD_WATER").into_iter().next()?;
    let text = user_config_json(&payload)?;
    let config: Map<String, Value> = serde_json::from_str(&text).ok()?;
    let mut list = Vec::new();
    for key in SWITCH_KEYS {
        if let Some(on) = config.get(*key).and_then(Value::as_bool) {
            list.push(json!({ "name": key, "on": on }));
        }
    }
    (!list.is_empty()).then_some(Value::Array(list))
}

fn user_config_json(payload: &[u8]) -> Option<String> {
    let start = payload
        .windows(4)
        .position(|window| window == b"PK\x03\x04")?;
    let header = payload.get(start..)?;
    if header.len() < 30 {
        return None;
    }
    let flags = u16::from_le_bytes([header[6], header[7]]);
    let method = u16::from_le_bytes([header[8], header[9]]);
    let mut compressed = u32::from_le_bytes(header[18..22].try_into().ok()?) as usize;
    let name_len = u16::from_le_bytes([header[26], header[27]]) as usize;
    let extra_len = u16::from_le_bytes([header[28], header[29]]) as usize;
    let name_at = 30;
    let data_at = name_at + name_len + extra_len;
    if header.len() < data_at || &header[name_at..name_at + name_len] != b"userConfig.json" {
        return None;
    }
    // Bit 3 stores the sizes after the bytes, not in the local header.
    if flags & 0x0008 != 0 || compressed == 0 {
        let descriptor = header[data_at..]
            .windows(4)
            .position(|window| window == b"PK\x07\x08")?;
        compressed = descriptor;
    }
    if header.len() < data_at + compressed {
        return None;
    }
    let raw = &header[data_at..data_at + compressed];
    let bytes = match method {
        0 => raw.to_vec(),
        8 => {
            let mut decoded = Vec::new();
            DeflateDecoder::new(raw).read_to_end(&mut decoded).ok()?;
            decoded
        }
        _ => return None,
    };
    String::from_utf8(bytes).ok()
}

fn madrid(data: &[u8]) -> Option<Value> {
    let text = String::from_utf8_lossy(data);
    let start = text.find("madrid_image")?;
    // `find` is a char boundary. The window end is a byte offset and can
    // land inside a multibyte character in the Xiaomi XML.
    let end = text.floor_char_boundary(start.saturating_add(600).min(text.len()));
    let window = text.get(start..end)?;
    let end = window
        .find("/>")
        .map(|index| index + 2)
        .unwrap_or(window.len());
    let slice = window[..end].replace("&quot;", "\"").replace("&amp;", "&");
    let width = attr_u32(&slice, "width")?;
    let height = attr_u32(&slice, "height")?;
    let mut report = Map::new();
    report.insert("width".into(), json!(width));
    report.insert("height".into(), json!(height));
    if let Some(on) = attr_bool(&slice, "location_enabled") {
        report.insert("location".into(), json!(on));
    }
    if let Some(on) = attr_bool(&slice, "time_enabled") {
        report.insert("time".into(), json!(on));
    }
    if let Some(on) = attr_bool(&slice, "dark") {
        report.insert("dark".into(), json!(on));
    }
    Some(Value::Object(report))
}

fn attr_u32(text: &str, key: &str) -> Option<u32> {
    let pattern = format!("{key}=\"");
    let rest = text.get(text.find(&pattern)? + pattern.len()..)?;
    let digits: String = rest.chars().take_while(|ch| ch.is_ascii_digit()).collect();
    digits.parse().ok()
}

fn attr_bool(text: &str, key: &str) -> Option<bool> {
    match attr_u32(text, key) {
        Some(0) => Some(false),
        Some(1) => Some(true),
        _ => None,
    }
}

fn qti_debug_length(data: &[u8]) -> Option<usize> {
    let parts = app_payloads(data, b"XMI Camera Data");
    if parts.is_empty() {
        return None;
    }
    let mut stream = Vec::new();
    for part in &parts {
        if part.len() > 16 && part.starts_with(b"XMI Camera Data\0") {
            stream.extend_from_slice(&part[16..]);
        }
    }
    let mut decoded = Vec::new();
    ZlibDecoder::new(stream.as_slice())
        .read_to_end(&mut decoded)
        .ok()?;
    if !decoded
        .windows(b"QTI Debug Metadata".len())
        .any(|window| window == b"QTI Debug Metadata")
    {
        return None;
    }
    Some(parts.iter().map(|part| part.len()).sum())
}

fn maker_note_length(data: &[u8]) -> Option<u64> {
    let mut offset = 0;
    while let Some(found) = data[offset..]
        .windows(4)
        .position(|window| window == b"MM\x00*" || window == b"II*\x00")
    {
        let at = offset + found;
        if let Some(length) = tiff_maker_note_length(&data[at..]) {
            return Some(length);
        }
        offset = at + 4;
        if offset >= data.len() {
            break;
        }
    }
    None
}

fn tiff_maker_note_length(tiff: &[u8]) -> Option<u64> {
    if tiff.len() < 8 {
        return None;
    }
    let be = tiff.starts_with(b"MM");
    let u16 = |offset: usize| -> Option<u16> {
        let bytes = tiff.get(offset..offset + 2)?;
        Some(if be {
            u16::from_be_bytes([bytes[0], bytes[1]])
        } else {
            u16::from_le_bytes([bytes[0], bytes[1]])
        })
    };
    let u32 = |offset: usize| -> Option<u32> {
        let bytes = tiff.get(offset..offset + 4)?;
        Some(if be {
            u32::from_be_bytes(bytes.try_into().ok()?)
        } else {
            u32::from_le_bytes(bytes.try_into().ok()?)
        })
    };
    let mut ifd = u32(4)? as usize;
    for _ in 0..4 {
        let count = u16(ifd)? as usize;
        if count > 200 {
            return None;
        }
        let mut next_exif = None;
        for index in 0..count {
            let entry = ifd + 2 + index * 12;
            let tag = u16(entry)?;
            let kind = u16(entry + 2)?;
            let count = u32(entry + 4)?;
            if tag == 0x927c {
                let bytes = if count <= 4 {
                    tiff.get(entry + 8..entry + 8 + count as usize)?
                } else {
                    let ptr = u32(entry + 8)? as usize;
                    tiff.get(ptr..ptr + count as usize)?
                };
                if bytes.starts_with(b"Xiaomi\x00") {
                    return Some(u64::from(count));
                }
            }
            if tag == 0x8769 && kind == 4 && count == 1 {
                next_exif = Some(u32(entry + 8)? as usize);
            }
        }
        ifd = next_exif?;
    }
    None
}

fn heif_item_type(data: &[u8], wanted: &str) -> bool {
    let region = &data[..data.len().min(16_384)];
    let mut offset = 0;
    while let Some(found) = region[offset..]
        .windows(4)
        .position(|window| window == b"infe")
    {
        let at = offset + found;
        if at >= 4 {
            let size = u32::from_be_bytes(region[at - 4..at].try_into().unwrap_or([0; 4])) as usize;
            if (16..64).contains(&size) && at + size <= region.len() + 4 {
                let payload = &region[at + 4..at - 4 + size];
                if payload.first() == Some(&2)
                    && payload.len() >= 12
                    && &payload[8..12] == wanted.as_bytes()
                {
                    return true;
                }
            }
        }
        offset = at + 4;
        if offset >= region.len() {
            break;
        }
    }
    false
}

/// JPEG APP payload, not including the marker. Stops at the entropy scan.
fn app_payloads<'a>(data: &'a [u8], magic: &[u8]) -> Vec<&'a [u8]> {
    if data.len() < 4 || data[0] != 0xff || data[1] != 0xd8 {
        return Vec::new();
    }
    let mut found = Vec::new();
    let mut pos = 2;
    while pos + 4 <= data.len() && data[pos] == 0xff {
        let marker = data[pos + 1];
        if marker == 0xda || marker == 0xd9 {
            break;
        }
        if marker == 0xd8 || (0xd0..=0xd7).contains(&marker) {
            pos += 2;
            continue;
        }
        let seglen = u16::from_be_bytes([data[pos + 2], data[pos + 3]]) as usize;
        if seglen < 2 || pos + 2 + seglen > data.len() {
            break;
        }
        let payload = &data[pos + 4..pos + 2 + seglen];
        if payload.starts_with(magic) {
            found.push(payload);
        }
        pos += 2 + seglen;
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(name: &str) -> Option<Vec<u8>> {
        let path = format!("/Volumes/MacData/XDRemux/test-media/xiaomi-mix-flip-2/photos/{name}");
        std::fs::read(path).ok()
    }

    #[test]
    fn plain_jpeg_has_no_xiaomi_block() {
        assert!(inspect(b"\xff\xd8\xff\xd9").is_none());
    }

    #[test]
    fn user_item_without_a_xiaomi_marker_is_hidden() {
        let data = b"\x00\x00\x00\x15infe\x02\x00\x00\x00\x00\x01\x00\x00User\x00";
        assert!(inspect(data).is_none());
    }

    #[test]
    fn motion_jpeg_reports_checked_watermark_fields() {
        let Some(data) = sample("MVIMG_20261130_225210.jpg") else {
            return;
        };
        let report = inspect(&data).expect("jpeg");
        assert_eq!(report["watermark"]["device"], "MIX Flip 2");
        assert_eq!(report["watermark"]["logo"], "XIAOMI");
        let switches = report["watermark"]["switches"].as_array().unwrap();
        assert!(switches
            .iter()
            .any(|item| item["name"] == "time_switch" && item["on"] == true));
        assert!(switches
            .iter()
            .any(|item| item["name"] == "mi_logo_switch" && item["on"] == false));
        assert_eq!(report["madrid"]["width"], 3072);
        assert_eq!(report["madrid"]["height"], 4096);
        assert_eq!(report["madrid"]["location"], false);
        assert_eq!(report["makerNote"]["length"], 88);
        let names: Vec<_> = report["entries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| item["name"].as_str().unwrap())
            .collect();
        assert!(names.contains(&"MakerNote"));
        assert!(names.contains(&"ALGO_COMMON"));
        assert!(!names.contains(&"QTI debug"));
        assert!(report.get("user").is_none());
    }

    #[test]
    fn heif_with_frame_has_exif_xmp_and_user() {
        let Some(data) = sample("IMG_20261130_225200.HEIC") else {
            return;
        };
        let report = inspect(&data).expect("heif");
        assert_eq!(report["makerNote"]["length"], 88);
        assert!(report["makerNote"].get("name").is_none());
        assert_eq!(report["user"], true);
        assert_eq!(report["madrid"]["width"], 3072);
        assert_eq!(report["madrid"]["height"], 4096);
        assert!(report.get("watermark").is_none());
        let names: Vec<_> = report["entries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| item["name"].as_str().unwrap())
            .collect();
        assert_eq!(names, ["MakerNote"]);
    }

    /// These four land a byte offset inside a multibyte character when the
    /// madrid window is cut at a fixed 600 bytes.
    #[test]
    fn framed_heic_madrid_window_does_not_panic() {
        for name in [
            "IMG_20261130_225203.HEIC",
            "IMG_20261130_225217.HEIC",
            "IMG_20261130_225226.HEIC",
            "IMG_20261130_225228.HEIC",
        ] {
            let Some(data) = sample(name) else {
                return;
            };
            let report = inspect(&data).unwrap_or_else(|| panic!("{name} produced no report"));
            assert!(report.get("makerNote").is_some(), "{name}");
            assert_eq!(report["madrid"]["width"], 3072, "{name}");
            assert_eq!(report["madrid"]["height"], 4096, "{name}");
        }
    }

    #[test]
    fn heif_without_frame_is_maker_note_only() {
        let Some(data) = sample("IMG_20261130_225311.HEIC") else {
            return;
        };
        let report = inspect(&data).expect("plain heif");
        assert_eq!(report["makerNote"]["length"], 88);
        assert!(report.get("madrid").is_none());
        assert!(report.get("user").is_none());
        assert!(report.get("watermark").is_none());
    }

    #[test]
    fn older_jpeg_names_qti_debug_without_reading_it() {
        let Some(data) = sample("IMG_20261019_014343.jpg") else {
            return;
        };
        let report = inspect(&data).expect("qti jpeg");
        let qti = report["entries"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["name"] == "QTI debug")
            .unwrap();
        assert!(qti["length"].as_u64().unwrap() > 10_000);
        assert!(report.get("watermark").is_none());
        assert!(report["madrid"]["location"].as_bool().is_some());
    }
}
