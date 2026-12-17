//! OPPO private tail data for the photo details view.
//!
//! Only fields whose layout has been checked are reported: against camera
//! originals, against the Gallery APK, or both. Anything else in the tail is
//! listed by name and size and left unread.
//! See docs/modules/photo-details.md.

use serde_json::{json, Map, Value};

use crate::container;
use crate::portrait_depth as pd;

/// What the OPPO tail of `data` says, or `None` when the file is not
/// identified as OPPO. A tail of unrecognized names is not enough.
pub fn inspect(data: &[u8]) -> Option<Value> {
    let entries = container::tail_entries(data);
    if entries.is_empty() || !identified_as_oppo(data, &entries) {
        return None;
    }
    let has = |name: &str| entries.iter().any(|(entry, _)| entry == name);
    let mut report = Map::new();
    report.insert(
        "entries".into(),
        entries
            .iter()
            .map(|(name, length)| json!({ "name": name, "length": length }))
            .collect(),
    );
    if let Some(device) = device_name(data) {
        report.insert("device".into(), json!(device));
    }
    report.insert("watermark".into(), watermark(data));
    let filter = filter_info(data);
    if let Some(filter) = &filter {
        report.insert("filter".into(), filter.clone());
    }
    if let Some(edit) = gallery_edit(data, filter.as_ref()) {
        report.insert("galleryEdit".into(), edit);
    }
    let portrait = if has("rear.depth") {
        Some(rear_portrait(data))
    } else if has("front.depth") {
        Some(front_portrait(data))
    } else {
        None
    };
    if let Some(portrait) = portrait {
        report.insert("portrait".into(), portrait);
    }
    let source = container::extract_tail_entry(data, "src.image")
        .and_then(|image| pd::image_dimensions(&image));
    if let Some((width, height)) = source {
        report.insert(
            "sourceImage".into(),
            json!({ "width": width, "height": height }),
        );
    }
    Some(Value::Object(report))
}

/// Make/Model says OPPO, OnePlus, or realme, or the tail contains a marker
/// this parser already understands. Other trailer names do not count.
fn identified_as_oppo(data: &[u8], entries: &[(String, u64)]) -> bool {
    let (make, model) = crate::photo_details::camera_make_model(data);
    if brand_matches(
        &[make.as_deref(), model.as_deref()],
        &["oppo", "oneplus", "realme"],
    ) {
        return true;
    }
    const MARKERS: &[&str] = &[
        "watermark.device",
        "watermark",
        "watermark.master.params",
        "filter.info",
        "rear.depth",
        "front.depth",
        "src.image",
    ];
    entries
        .iter()
        .any(|(name, _)| MARKERS.contains(&name.as_str()) || name.starts_with("watermark"))
}

fn brand_matches(fields: &[Option<&str>], needles: &[&str]) -> bool {
    fields.iter().flatten().any(|field| {
        let lower = field.to_ascii_lowercase();
        needles.iter().any(|needle| lower.contains(needle))
    })
}

/// Printable ASCII up to the first NUL of `bytes`, or `None` when that is
/// empty or holds anything else.
fn ascii_field(bytes: &[u8]) -> Option<String> {
    let text = bytes.split(|&byte| byte == 0).next()?;
    (!text.is_empty() && text.iter().all(|byte| (0x20..0x7f).contains(byte)))
        .then(|| String::from_utf8_lossy(text).into_owned())
}

/// A float as JSON, rounded to two decimals so 5.1 does not print as
/// 5.099999904632568. `None` for NaN and infinities.
fn rounded(value: f32) -> Option<f64> {
    value
        .is_finite()
        .then(|| (value as f64 * 100.0).round() / 100.0)
}

/// `watermark.device`: a version float, one byte, then the NUL-terminated
/// name the camera prints in the watermark ("OPPO Find X8 Ultra").
fn device_name(data: &[u8]) -> Option<String> {
    let device = container::extract_tail_entry(data, "watermark.device")?;
    ascii_field(device.get(5..)?)
}

/// Pixel size of the primary image, the frame the watermark geometry is in.
fn primary_dimensions(data: &[u8]) -> Option<(u32, u32)> {
    if data.starts_with(b"\xff\xd8") {
        return pd::image_dimensions(data);
    }
    let meta = crate::isobmff::parse_source_meta(data).ok()?;
    crate::portrait::base_primary_dims(&meta).ok()
}

/// How the camera put its watermark in the picture. `png`: an overlay kept as
/// a PNG entry. `frame`: baked into the pixels, described by
/// `watermark.master.params`. `unknown`: watermark entries of neither kind.
/// `none`: no rendered watermark.
fn watermark(data: &[u8]) -> Value {
    let overlay = container::extract_tail_entry(data, "watermark")
        .filter(|png| png.starts_with(b"\x89PNG\r\n\x1a\n"));
    if let Some(png) = overlay {
        let mut report = Map::new();
        report.insert("kind".into(), json!("png"));
        if let Some((width, height)) = pd::image_dimensions(&png) {
            report.insert("width".into(), json!(width));
            report.insert("height".into(), json!(height));
        }
        return Value::Object(report);
    }
    let Some(params) = container::extract_tail_entry(data, "watermark.master.params") else {
        let kind = if container::has_rendered_watermark(data) {
            "unknown"
        } else {
            "none"
        };
        return json!({ "kind": kind });
    };
    let mut report = Map::new();
    report.insert("kind".into(), json!("frame"));
    // The style id is a NUL-padded string in bytes 4..68.
    if let Some(style) = params.get(4..68).and_then(ascii_field) {
        report.insert("style".into(), json!(style));
    }
    let picture = primary_dimensions(data).and_then(|(width, height)| {
        let rect = container::watermark_frame_picture_rect(data, width, height)?;
        Some((width, height, rect))
    });
    if let Some((width, height, (x, y, w, h))) = picture {
        report.insert(
            "picture".into(),
            json!({ "x": x, "y": y, "width": w, "height": h }),
        );
        report.insert(
            "margins".into(),
            json!({ "left": x, "top": y, "right": width - x - w, "bottom": height - y - h }),
        );
    }
    Value::Object(report)
}

/// `filter.info`, the display-time filter recipe. Field order and the version
/// each field appears in come from the Gallery 17.24.12 parser; the three
/// luma floats of version 5.1 are left out because their offset is unsettled.
/// Gallery 17.31.12 still reads the same fields for 5.2; that version only
/// changes where the palette portrait mask is carried (`portrait_mask_jpeg_crypt`
/// in the tail instead of `portrait_mask_jpeg`).
/// See docs/research/oppo-gallery-17.24.12-20261114.md §1.
fn filter_info(data: &[u8]) -> Option<Value> {
    let info = container::extract_tail_entry(data, "filter.info")?;
    let version = pd::read_f32le(&info, 0).filter(|v| v.is_finite() && (1.0..100.0).contains(v))?;
    if info.len() < 128 {
        return None;
    }
    let mut report = Map::new();
    report.insert("version".into(), json!(rounded(version)));
    report.insert("intensity".into(), json!(pd::read_i32le(&info, 4)));
    report.insert("sourceOrientation".into(), json!(pd::read_i32le(&info, 8)));
    report.insert(
        "mirrored".into(),
        json!(pd::read_i32le(&info, 12) == Some(1)),
    );
    report.insert(
        "softLight".into(),
        json!(pd::read_i32le(&info, 16).is_some_and(|v| v != 0)),
    );
    report.insert(
        "enabled".into(),
        json!(pd::read_i32le(&info, 24).is_some_and(|v| v != 0)),
    );
    if let Some(lut) = ascii_field(&info[28..128]) {
        report.insert("lut".into(), json!(lut));
    }
    let float = |offset: usize| pd::read_f32le(&info, offset).and_then(rounded);
    if version >= 2.0 {
        if let Some(value) = float(128) {
            report.insert("colorTemperature".into(), json!(value));
        }
    }
    if version >= 4.0 {
        if let Some(value) = float(132) {
            report.insert("luxIndex".into(), json!(value));
        }
        if let Some(value) = float(136) {
            report.insert("saturation".into(), json!(value));
        }
    }
    if version >= 5.0 {
        if let Some(value) = pd::read_i32le(&info, 140) {
            report.insert("palette".into(), json!(value != 0));
        }
        if let Some(value) = pd::read_i32le(&info, 152) {
            report.insert("tone".into(), json!(value));
        }
        if let Some(mode) = info.get(156..206).and_then(ascii_field) {
            report.insert("captureMode".into(), json!(mode));
        }
    }
    Some(Value::Object(report))
}

fn rounded2(value: f64) -> Option<f64> {
    value.is_finite().then(|| (value * 100.0).round() / 100.0)
}

/// `global_key_execute_command` Gallery writes for its 标准 (Standard) style,
/// observed on Gallery 17.31.12 (docs/validation/oppo-gallery-palette-reedit-20261217.md §9).
const GALLERY_STANDARD_STYLE: &str = "default";

/// Gallery's `soft_light_type` values, read back from the soft light ruler on
/// Gallery 17.31.12: -1 无, 1 弱, 0 中, 2 强 (report §9-§10). The order is not
/// the ruler's, so each value is mapped on its own; others get no level.
fn gallery_soft_light_level(soft_light_type: i64) -> Option<&'static str> {
    match soft_light_type {
        1 => Some("weak"),
        0 => Some("medium"),
        2 => Some("strong"),
        _ => None,
    }
}

/// Read Gallery's NUL-terminated `edit.project.config` JSON. The report only
/// exposes checked editing fields, never license/temp/cache paths.
fn gallery_edit(data: &[u8], baseline: Option<&Value>) -> Option<Value> {
    container::gallery_wtmk_footer(data)?;
    let mut report = Map::new();
    report.insert("footerTag".into(), json!("wtmk"));
    let Some(raw) = container::extract_gallery_wtmk_entry(data, "edit.project.config") else {
        report.insert("error".into(), json!("edit.project.config is missing"));
        return Some(Value::Object(report));
    };
    let end = raw.iter().rposition(|&b| b != 0).map_or(0, |i| i + 1);
    let parsed: Value = match serde_json::from_slice(&raw[..end]) {
        Ok(value) => value,
        Err(_) => {
            report.insert(
                "error".into(),
                json!("edit.project.config is not valid JSON"),
            );
            return Some(Value::Object(report));
        }
    };
    let Some(effect) = parsed
        .as_array()
        .and_then(|items| items.iter().find(|item| item.get("effectName").is_some()))
    else {
        report.insert(
            "error".into(),
            json!("edit.project.config has no effect object"),
        );
        return Some(Value::Object(report));
    };
    let Some(effect_name) = effect.get("effectName").and_then(Value::as_str) else {
        report.insert("error".into(), json!("edit effect has no name"));
        return Some(Value::Object(report));
    };
    report.insert("effectName".into(), json!(effect_name));
    if let Some(version) = effect
        .get("version")
        .and_then(Value::as_f64)
        .and_then(rounded2)
    {
        report.insert("effectVersion".into(), json!(version));
    }
    if effect_name != "FilterEffect" {
        report.insert("error".into(), json!("unsupported Gallery effectName"));
        return Some(Value::Object(report));
    }
    let Some(arguments) = effect.get("arguments").and_then(Value::as_object) else {
        report.insert("error".into(), json!("FilterEffect arguments are missing"));
        return Some(Value::Object(report));
    };

    // Carry over only capture facts that a Gallery edit cannot change. Every
    // edit field (style, strength, tone, saturation, soft light, palette)
    // comes from the saved project alone: copying the whole baseline would
    // report the capture-time style and strength as current whenever Gallery
    // omits a key, e.g. after switching to a style without a LUT command.
    let mut current = Map::new();
    if let Some(baseline) = baseline.and_then(Value::as_object) {
        for key in [
            "version",
            "sourceOrientation",
            "mirrored",
            "colorTemperature",
            "luxIndex",
            "captureMode",
        ] {
            if let Some(value) = baseline.get(key) {
                current.insert(key.into(), value.clone());
            }
        }
    }
    let command = arguments
        .get("global_key_execute_command")
        .and_then(Value::as_str)
        .filter(|lut| !lut.is_empty());
    if command == Some(GALLERY_STANDARD_STYLE) {
        // Gallery's 标准 style: no named LUT and no strength slider. Report it
        // the way the camera's filter.info does for the same style (empty
        // filterType, filterEnable 0), so the views read both alike.
        current.insert("enabled".into(), json!(false));
    } else if let Some(lut) = command {
        current.insert("enabled".into(), json!(true));
        current.insert("lut".into(), json!(lut));
        if let Some(strength) = arguments
            .get(lut)
            .and_then(Value::as_f64)
            .and_then(rounded2)
        {
            // Gallery stores strength as 0..1 (0.97); the details view uses
            // OPPO's 0..100 intensity units, matching filter.info.
            if let Some(percent) = rounded2(strength * 100.0) {
                current.insert("intensity".into(), json!(percent));
            }
            report.insert("strength".into(), json!(strength));
        }
    }
    if let Some(tone) = arguments.get("tone").and_then(Value::as_i64) {
        current.insert("tone".into(), json!(tone));
    }
    if let Some(saturation) = arguments
        .get("filter_saturation")
        .and_then(Value::as_f64)
        .and_then(rounded2)
    {
        current.insert("saturation".into(), json!(saturation));
    }
    if let Some(temp) = arguments
        .get("color_temperature")
        .and_then(Value::as_f64)
        .and_then(rounded2)
    {
        current.insert("colorTemperature".into(), json!(temp));
    }
    if let Some(lux) = arguments
        .get("lux_index")
        .and_then(Value::as_f64)
        .and_then(rounded2)
    {
        current.insert("luxIndex".into(), json!(lux));
    }
    if let Some(mode) = arguments.get("captureMode").and_then(Value::as_str) {
        current.insert("captureMode".into(), json!(mode));
    }
    if let Some(palette) = arguments.get("paletteAlgoUsed").and_then(Value::as_bool) {
        current.insert("palette".into(), json!(palette));
        report.insert("paletteAlgoUsed".into(), json!(palette));
    }
    if let Some(portrait_mask) = arguments.get("portraitMaskUsed").and_then(Value::as_bool) {
        report.insert("portraitMaskUsed".into(), json!(portrait_mask));
    }
    if let Some(lut_type) = arguments.get("filter_lut_type").and_then(Value::as_i64) {
        report.insert("lutType".into(), json!(lut_type));
    }
    if let Some(soft_light_type) = arguments.get("soft_light_type").and_then(Value::as_i64) {
        current.insert("softLight".into(), json!(soft_light_type >= 0));
        if let Some(level) = gallery_soft_light_level(soft_light_type) {
            current.insert("softLightLevel".into(), json!(level));
        }
    }
    report.insert("current".into(), Value::Object(current));
    if let Some(raw_save) = container::extract_gallery_wtmk_entry(data, "edit.project.save_option")
    {
        let save_end = raw_save.iter().rposition(|&b| b != 0).map_or(0, |i| i + 1);
        if let Ok(save) = serde_json::from_slice::<Value>(&raw_save[..save_end]) {
            if let Some(save_obj) = save.as_object() {
                let mut checked = Map::new();
                for key in ["qualityValue", "sizeGradeValue", "customLongSide"] {
                    if let Some(value) = save_obj.get(key).filter(|value| value.is_number()) {
                        checked.insert(key.into(), value.clone());
                    }
                }
                if !checked.is_empty() {
                    report.insert("saveOption".into(), Value::Object(checked));
                }
            }
        }
    }
    if let Some(raw_entity) = container::extract_gallery_wtmk_entry(data, "edit.project.entity") {
        let entity_end = raw_entity
            .iter()
            .rposition(|&b| b != 0)
            .map_or(0, |i| i + 1);
        if let Ok(entity) = serde_json::from_slice::<Value>(&raw_entity[..entity_end]) {
            if let Some(value) = entity.get("hasContentEdit").and_then(Value::as_bool) {
                report.insert("hasContentEdit".into(), json!(value));
            }
        }
    }
    Some(Value::Object(report))
}

/// Rear-camera portrait data: the simulated aperture from `rear.depth.config`.
fn rear_portrait(data: &[u8]) -> Value {
    let config = container::extract_tail_entry(data, "rear.depth.config");
    let aperture = pd::parse_config(config.as_deref())
        .and_then(|config| config.current_f_number)
        .and_then(rounded);
    let mut report = Map::new();
    report.insert("camera".into(), json!("rear"));
    if let Some(aperture) = aperture {
        report.insert("fNumber".into(), json!(aperture));
    }
    Value::Object(report)
}

/// Front-camera portrait data from `front.depth.config`: depth plane size,
/// face count, mirror flag and simulated aperture.
/// See docs/modules/portrait-pipeline.md §3.2 for the field table.
fn front_portrait(data: &[u8]) -> Value {
    let mut report = Map::new();
    report.insert("camera".into(), json!("front"));
    let Some(config) = container::extract_tail_entry(data, "front.depth.config") else {
        return Value::Object(report);
    };
    let version = pd::read_f32le(&config, 0).filter(|v| v.is_finite() && (1.0..3.0).contains(v));
    let Some(version) = version else {
        return Value::Object(report);
    };
    let size = |offset: usize| pd::read_u32le(&config, offset).filter(|v| (1..=8_192).contains(v));
    if let (Some(width), Some(height)) = (size(4), size(8)) {
        report.insert("depthWidth".into(), json!(width));
        report.insert("depthHeight".into(), json!(height));
    }
    // The face arrays hold ten entries each.
    if let Some(faces) = pd::read_u32le(&config, 84).filter(|count| *count <= 10) {
        report.insert("faceCount".into(), json!(faces));
    }
    if let Some(mirrored) = crate::portrait::front_config_mirror(&config) {
        report.insert("mirrored".into(), json!(mirrored));
    }
    if version >= 1.1 {
        let aperture = pd::read_f32le(&config, config.len().saturating_sub(4))
            .filter(|v| (1.0..=22.0).contains(v))
            .and_then(rounded);
        if let Some(aperture) = aperture {
            report.insert("fNumber".into(), json!(aperture));
        }
    }
    Value::Object(report)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::container::test_support::tail_file;

    #[test]
    fn unknown_tail_names_are_not_oppo() {
        let entries = vec![("private.blob".into(), 12)];
        assert!(!identified_as_oppo(b"not a photo", &entries));
    }

    #[test]
    fn a_checked_tail_name_is_oppo() {
        let entries = vec![("filter.info".into(), 140)];
        assert!(identified_as_oppo(b"not a photo", &entries));
    }

    fn device(name: &str) -> Vec<u8> {
        let mut entry = vec![0u8; 80];
        entry[..4].copy_from_slice(&1.2f32.to_le_bytes());
        entry[4] = 0xff;
        entry[5..5 + name.len()].copy_from_slice(name.as_bytes());
        entry
    }

    /// `filter.info` with the values of a camera original: intensity 90,
    /// orientation 270, mirrored, LUT `fuji_cc.bin`.
    fn filter(version: f32, len: usize) -> Vec<u8> {
        let mut info = vec![0u8; len];
        info[..4].copy_from_slice(&version.to_le_bytes());
        for (offset, value) in [(4, 90i32), (8, 270), (12, 1), (24, 1)] {
            info[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
        }
        info[28..39].copy_from_slice(b"fuji_cc.bin");
        if len >= 132 {
            info[128..132].copy_from_slice(&5123.4f32.to_le_bytes());
        }
        if len >= 140 {
            info[132..136].copy_from_slice(&212.5f32.to_le_bytes());
            info[136..140].copy_from_slice(&1.0f32.to_le_bytes());
        }
        if len >= 206 {
            info[152..156].copy_from_slice(&3i32.to_le_bytes());
            info[156..164].copy_from_slice(b"portrait");
        }
        info
    }

    #[test]
    fn file_without_a_tail_reports_nothing() {
        assert_eq!(inspect(&[0u8; 64]), None);
        assert_eq!(inspect(b"\xff\xd8\xff\xd9"), None);
    }

    #[test]
    fn lists_entries_and_reads_the_device_name() {
        let file = tail_file(&[
            ("private.emptyspace", &[0u8; 4]),
            ("watermark.device", &device("OPPO Find X10")),
        ]);
        let report = inspect(&file).expect("report");
        assert_eq!(
            report["entries"],
            json!([
                { "name": "private.emptyspace", "length": 4 },
                { "name": "watermark.device", "length": 80 },
            ])
        );
        assert_eq!(report["device"], "OPPO Find X10");
        // The device name alone is not a watermark.
        assert_eq!(report["watermark"], json!({ "kind": "none" }));
        assert!(report.get("filter").is_none());
        assert!(report.get("portrait").is_none());
    }

    #[test]
    fn watermark_kind_follows_the_entries() {
        let mut png = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR".to_vec();
        png.extend_from_slice(&3688u32.to_be_bytes());
        png.extend_from_slice(&218u32.to_be_bytes());
        png.extend_from_slice(&[8, 6, 0, 0, 0]);
        let overlay = inspect(&tail_file(&[("watermark", &png)])).expect("report");
        assert_eq!(
            overlay["watermark"],
            json!({ "kind": "png", "width": 3688, "height": 218 })
        );

        let mut params = vec![0u8; 6492];
        params[..4].copy_from_slice(&1f32.to_le_bytes());
        params[4..30].copy_from_slice(b"hassel_style_master_mode_1");
        // No readable primary in this file, so the style is all there is.
        let frame = inspect(&tail_file(&[("watermark.master.params", &params)])).expect("report");
        assert_eq!(
            frame["watermark"],
            json!({ "kind": "frame", "style": "hassel_style_master_mode_1" })
        );

        let unknown = inspect(&tail_file(&[("watermark.params", &[0u8; 63])])).expect("report");
        assert_eq!(unknown["watermark"], json!({ "kind": "unknown" }));
    }

    #[test]
    fn filter_fields_appear_with_their_version() {
        let v4 = inspect(&tail_file(&[("filter.info", &filter(4.0, 140))])).expect("report");
        assert_eq!(
            v4["filter"],
            json!({
                "version": 4.0,
                "intensity": 90,
                "sourceOrientation": 270,
                "mirrored": true,
                "softLight": false,
                "enabled": true,
                "lut": "fuji_cc.bin",
                "colorTemperature": 5123.4,
                "luxIndex": 212.5,
                "saturation": 1.0,
            })
        );
        let v5 = inspect(&tail_file(&[("filter.info", &filter(5.1, 228))])).expect("report");
        assert_eq!(v5["filter"]["version"], 5.1);
        assert_eq!(v5["filter"]["palette"], false);
        assert_eq!(v5["filter"]["tone"], 3);
        assert_eq!(v5["filter"]["captureMode"], "portrait");
        // Version 1 stops before the colour temperature.
        let v1 = inspect(&tail_file(&[("filter.info", &filter(1.0, 128))])).expect("report");
        assert!(v1["filter"].get("colorTemperature").is_none());
        // Not a version, or too short for the fixed fields: not reported.
        for bad in [filter(0.0, 140), filter(4.0, 100)] {
            assert!(inspect(&tail_file(&[("filter.info", &bad)]))
                .expect("report")
                .get("filter")
                .is_none());
        }
    }

    #[test]
    fn palette_v52_filter_and_encrypted_mask_entry_are_reported() {
        let mut info = filter(5.2, 228);
        for (offset, value) in [(140, 1i32), (144, 1), (148, 1), (152, 89)] {
            info[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
        }
        info[156..206].fill(0);
        info[156..162].copy_from_slice(b"common");
        let mask = [0x5au8; 96];
        let file = tail_file(&[("portrait_mask_jpeg_crypt", &mask), ("filter.info", &info)]);
        let report = inspect(&file).expect("report");
        assert_eq!(
            report["entries"],
            json!([
                { "name": "portrait_mask_jpeg_crypt", "length": 96 },
                { "name": "filter.info", "length": 228 },
            ])
        );
        assert_eq!(report["filter"]["version"], 5.2);
        assert_eq!(report["filter"]["palette"], true);
        assert_eq!(report["filter"]["tone"], 89);
        assert_eq!(report["filter"]["captureMode"], "common");
    }

    #[test]
    fn front_portrait_reads_the_config_fields() {
        // The 544-byte config of both front originals: depth 820x616, one
        // face, mirrorEnable 1, cameraRoll 270, f-number 4.5.
        let mut config = vec![0u8; 544];
        config[..4].copy_from_slice(&1.2f32.to_le_bytes());
        for (offset, value) in [(4, 820u32), (8, 616), (84, 1), (532, 1), (536, 270)] {
            config[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
        }
        config[540..544].copy_from_slice(&4.5f32.to_le_bytes());
        let file = tail_file(&[("front.depth", &[0u8; 8]), ("front.depth.config", &config)]);
        assert_eq!(
            inspect(&file).expect("report")["portrait"],
            json!({
                "camera": "front",
                "depthWidth": 820,
                "depthHeight": 616,
                "faceCount": 1,
                "mirrored": true,
                "fNumber": 4.5,
            })
        );
        // Without a config the camera is still known.
        let bare = tail_file(&[("front.depth", &[0u8; 8])]);
        assert_eq!(
            inspect(&bare).expect("report")["portrait"],
            json!({ "camera": "front" })
        );
    }

    #[test]
    fn rear_portrait_reads_the_simulated_aperture() {
        let mut config = vec![0u8; 512];
        config[..4].copy_from_slice(&3f32.to_le_bytes());
        config[292..296].copy_from_slice(&1.4f32.to_le_bytes());
        let file = tail_file(&[("rear.depth", &[0u8; 8]), ("rear.depth.config", &config)]);
        assert_eq!(
            inspect(&file).expect("report")["portrait"],
            json!({ "camera": "rear", "fNumber": 1.4 })
        );
    }

    /// Palette `filter.info` baseline like B4: strength 52, tone 100,
    /// saturation 2.0, `qing_tou.bin`.
    fn gallery_baseline_filter() -> Vec<u8> {
        let mut info = vec![0u8; 228];
        info[..4].copy_from_slice(&5.1f32.to_le_bytes());
        for (offset, value) in [(4, 52i32), (8, 90), (24, 1), (140, 1), (144, 1), (152, 100)] {
            info[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
        }
        info[28..40].copy_from_slice(b"qing_tou.bin");
        info[128..132].copy_from_slice(&4572f32.to_le_bytes());
        info[132..136].copy_from_slice(&394.79773f32.to_le_bytes());
        info[136..140].copy_from_slice(&2.0f32.to_le_bytes());
        info[156..162].copy_from_slice(b"common");
        info
    }

    /// Synthetic Gallery "save as new image" JPEG: prefix + payloads +
    /// manifest + `NUL wtmk u32(manifest+9)`.
    fn gallery_wtmk_file(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut payload = b"\xff\xd8\xff\xe0\x00\x04\xff\xd9".to_vec();
        let mut starts = Vec::new();
        for (_, bytes) in entries {
            starts.push(payload.len());
            payload.extend_from_slice(bytes);
        }
        let payload_len = payload.len();
        let mut manifest = String::from("[");
        for (index, ((name, bytes), start)) in entries.iter().zip(starts).enumerate() {
            if index > 0 {
                manifest.push(',');
            }
            manifest.push_str(&format!(
                r#"{{"length":{},"name":"{name}","offset":{},"version":1}}"#,
                bytes.len(),
                payload_len - start,
            ));
        }
        manifest.push(']');
        payload.extend_from_slice(manifest.as_bytes());
        payload.push(0);
        payload.extend_from_slice(b"wtmk");
        payload.extend_from_slice(&((manifest.len() + 9) as u32).to_le_bytes());
        payload
    }

    fn gallery_config(strength: &str) -> Vec<u8> {
        format!(
            r#"[{{"effectName":"FilterEffect","arguments":{{"portraitMaskUsed":false,"paletteAlgoUsed":true,"filter_saturation":2.0,"avgLuma":0.0,"meicam_licence_file_path":"assets:/license/private.lic","filter_lut_type":1,"color_temperature":4572.0,"tone":100,"soft_light_type":-1,"captureMode":"common","should_cached_for_user":false,"global_key_cache_keyword":"FilterEffect_internal","brightLuma":0.0,"global_key_execute_command":"qing_tou.bin","key_is_hdr_resource":true,"qing_tou.bin":{strength},"darkLuma":0.0,"lux_index":394.79773}},"version":0.1}}]"#
        )
        .into_bytes()
    }

    #[test]
    fn gallery_wtmk_reports_capture_baseline_and_current_edit_separately() {
        let baseline = gallery_baseline_filter();
        let config = gallery_config("0.97");
        let save = br#"{"sizeGradeValue":100,"customLongSide":0,"qualityValue":97}"#;
        let entity = br#"{"originalFileSubPath":"/edit/private/origin.heic","contentEditFileSubPath":"/edit/private/content.jpg","hasContentEdit":false}"#;
        let file = gallery_wtmk_file(&[
            ("private.emptyspace", b"\0"),
            ("hdr.transform.data", b"transform"),
            ("edit.project.config", &config),
            ("edit.project.entity", entity),
            ("edit.project.save_option", save),
            ("watermark.device", &device("OPPO Find X8 Ultra")),
            ("image.quality.enhanced", b"\0"),
            ("filter.info", &baseline),
        ]);
        let report = inspect(&file).expect("Gallery report");

        // The camera capture baseline is still reported verbatim.
        assert_eq!(report["filter"]["intensity"], 52);
        assert_eq!(report["filter"]["tone"], 100);
        assert_eq!(report["filter"]["lut"], "qing_tou.bin");
        assert_eq!(report["filter"]["palette"], true);
        // UI takes galleryEdit.current when present: the saved strength wins.
        let edit = &report["galleryEdit"];
        assert_eq!(edit["effectName"], "FilterEffect");
        assert_eq!(edit["effectVersion"], 0.1);
        assert_eq!(edit["footerTag"], "wtmk");
        assert_eq!(edit["strength"], 0.97);
        assert_eq!(edit["paletteAlgoUsed"], true);
        assert_eq!(edit["portraitMaskUsed"], false);
        assert_eq!(edit["lutType"], 1);
        assert_eq!(edit["hasContentEdit"], false);
        assert_eq!(
            edit["saveOption"],
            json!({ "customLongSide": 0, "qualityValue": 97, "sizeGradeValue": 100 })
        );
        assert_eq!(
            edit["current"],
            json!({
                "captureMode": "common",
                "colorTemperature": 4572.0,
                "enabled": true,
                "intensity": 97.0,
                "lut": "qing_tou.bin",
                "luxIndex": 394.8,
                "mirrored": false,
                "palette": true,
                "saturation": 2.0,
                "softLight": false,
                "sourceOrientation": 90,
                "tone": 100,
                "version": 5.1,
            })
        );
        // Internal cache keys, license paths and temp paths are parsed but not
        // copied into the public report.
        let public = report.to_string();
        for private in [
            "meicam_licence_file_path",
            "private.lic",
            "global_key_cache_keyword",
            "/edit/private",
            "origin.heic",
        ] {
            assert!(!public.contains(private), "leaked {private}");
        }

        // A second edit of the same Gallery output only updates project state.
        let config2 = gallery_config("0.55");
        let second = gallery_wtmk_file(&[
            ("edit.project.config", &config2),
            ("filter.info", &baseline),
        ]);
        let report2 = inspect(&second).expect("second Gallery report");
        assert_eq!(report2["filter"]["intensity"], 52);
        assert_eq!(report2["galleryEdit"]["strength"], 0.55);
        assert_eq!(report2["galleryEdit"]["current"]["intensity"], 55.0);
    }

    #[test]
    fn gallery_current_does_not_inherit_capture_style_or_edit_values() {
        // Hypothetical project without a LUT command (e.g. switched to a
        // style Gallery stores differently): the capture-time qing_tou/52,
        // tone and saturation must not be shown as the current edit.
        let baseline = gallery_baseline_filter();
        let config = br#"[{"effectName":"FilterEffect","arguments":{"paletteAlgoUsed":true,"global_key_execute_command":"","qing_tou.bin":0.97},"version":0.1}]"#;
        let file =
            gallery_wtmk_file(&[("edit.project.config", config), ("filter.info", &baseline)]);
        let report = inspect(&file).expect("report");
        assert_eq!(report["filter"]["intensity"], 52);
        assert_eq!(report["filter"]["lut"], "qing_tou.bin");
        assert_eq!(
            report["galleryEdit"]["current"],
            json!({
                "captureMode": "common",
                "colorTemperature": 4572.0,
                "luxIndex": 394.8,
                "mirrored": false,
                "palette": true,
                "sourceOrientation": 90,
                "version": 5.1,
            })
        );
        assert!(report["galleryEdit"].get("strength").is_none());
    }

    #[test]
    fn gallery_soft_light_levels_follow_the_values_read_back_on_device() {
        let baseline = gallery_baseline_filter();
        for (value, on, level) in [
            (-1, false, None),
            (1, true, Some("weak")),
            (0, true, Some("medium")),
            (2, true, Some("strong")),
            (3, true, None),
        ] {
            let config = format!(
                r#"[{{"effectName":"FilterEffect","arguments":{{"paletteAlgoUsed":true,"soft_light_type":{value},"global_key_execute_command":"qing_tou.bin","qing_tou.bin":0.52}},"version":0.1}}]"#
            );
            let file = gallery_wtmk_file(&[
                ("edit.project.config", config.as_bytes()),
                ("filter.info", &baseline),
            ]);
            let current = &inspect(&file).expect("report")["galleryEdit"]["current"];
            assert_eq!(current["softLight"], on, "{value}: {current}");
            assert_eq!(
                current.get("softLightLevel").and_then(Value::as_str),
                level,
                "{value}: {current}"
            );
        }
    }

    #[test]
    fn gallery_standard_style_reads_like_the_camera_standard_style() {
        // Real shape from a Gallery 标准 edit with tone 100 (report §9, 3b):
        // the command is "default" with a 1.0 strength key.
        let baseline = gallery_baseline_filter();
        let config = br#"[{"effectName":"FilterEffect","arguments":{"paletteAlgoUsed":true,"portraitMaskUsed":false,"tone":100,"filter_saturation":1.0,"soft_light_type":-1,"global_key_execute_command":"default","default":1.0},"version":0.1}]"#;
        let file =
            gallery_wtmk_file(&[("edit.project.config", config), ("filter.info", &baseline)]);
        let current = &inspect(&file).expect("report")["galleryEdit"]["current"];
        assert_eq!(current["enabled"], false);
        assert!(current.get("lut").is_none(), "{current}");
        assert!(current.get("intensity").is_none(), "{current}");
        assert_eq!(current["palette"], true);
        assert_eq!(current["tone"], 100);
        assert_eq!(current["saturation"], 1.0);
    }

    #[test]
    fn malformed_gallery_project_is_reported_without_inventing_current_values() {
        let baseline = gallery_baseline_filter();
        let missing = gallery_wtmk_file(&[("filter.info", &baseline)]);
        let report = inspect(&missing).expect("report");
        assert_eq!(report["filter"]["intensity"], 52);
        assert!(report["galleryEdit"]["error"].is_string());
        assert!(report["galleryEdit"].get("current").is_none());

        let bad = b"[{not json";
        let malformed =
            gallery_wtmk_file(&[("edit.project.config", bad), ("filter.info", &baseline)]);
        let report = inspect(&malformed).expect("report");
        assert_eq!(report["filter"]["intensity"], 52);
        assert!(report["galleryEdit"]["error"].is_string());
        assert!(report["galleryEdit"].get("current").is_none());

        // Camera jxrs tails never grow a Gallery overlay block.
        let camera = tail_file(&[("filter.info", &baseline)]);
        let camera_report = inspect(&camera).expect("camera report");
        assert_eq!(camera_report["filter"]["intensity"], 52);
        assert!(camera_report.get("galleryEdit").is_none());
    }
}
