//! HDR 回归实验室的批处理驱动。
//!
//! ```sh
//! cargo run --locked -p xdremux-core --release --example hdr_lab -- <jobs.json> <results.json>
//! ```
//!
//! `jobs.json` 形如 `{"jobs": [ … ]}`，每条任务一种 `kind`：
//!
//! * `convert`：`input` / `output` / `config`（与前端一致的管线配置 JSON）。
//! * `motion`：`still` / `movie` / `output` / `target`（`google-heic` 或
//!   `google-jpeg`），可选 `jpegQuality`。
//! * `pair`：`still` / `movie` / `bundle`，把已转换的实况静帧与原片 MOV 配对，
//!   `bundle == true` 时发布为 `.pvt`。
//! * `inspect`：只对 `path` 做结构回读，不产出文件。
//!
//! 每条任务结束后都对产物做一次结构回读：文件大小、
//! `PhotoDetails`、Exif 方向、容器变换（`irot` / `imir`）、item 构成、
//! 增益映射结构校验，以及按产物类型选择的双层 JPEG / Motion Photo 校验。
//! 回读只读文件，不改动任何产物。

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::time::Instant;

use serde_json::{json, Map, Value};

use xdremux_core::exif;
use xdremux_core::iso_validate;
use xdremux_core::isobmff;
use xdremux_core::photo_details;
use xdremux_core::pipeline;

fn string_field(job: &Value, key: &str) -> Result<String, String> {
    job.get(key)
        .and_then(Value::as_str)
        .map(str::to_string)
        .ok_or_else(|| format!("job is missing string field `{key}`"))
}

/// JPEG APP1 Exif 段里的方向；没有 Exif 段时按 1（Normal）处理。
fn jpeg_exif_orientation(bytes: &[u8]) -> Option<u16> {
    let mut pos = 2usize;
    while pos + 4 <= bytes.len() {
        if bytes[pos] != 0xFF {
            return None;
        }
        let marker = bytes[pos + 1];
        if marker == 0xD8 || (0xD0..=0xD9).contains(&marker) {
            pos += 2;
            continue;
        }
        let length = usize::from(u16::from_be_bytes([bytes[pos + 2], bytes[pos + 3]]));
        let body_start = pos + 4;
        let body_end = pos + 2 + length;
        if length < 2 || body_end > bytes.len() {
            return None;
        }
        if marker == 0xE1 && bytes[body_start..body_end].starts_with(b"Exif\0\0") {
            let tiff = &bytes[body_start + 6..body_end];
            return exif::parse_exif_orientation(tiff).ok().map(|o| o.to_u16());
        }
        if marker == 0xDA {
            return None; // 图像数据开始，之后不再有 Exif
        }
        pos = body_end;
    }
    None
}

fn heic_readback(bytes: &[u8], out: &mut Map<String, Value>) {
    let top = isobmff::parse_boxes(bytes, 0, bytes.len());
    let box_types: Vec<String> = top
        .iter()
        .map(|b| String::from_utf8_lossy(&b.btype).to_string())
        .collect();
    out.insert("topLevelBoxes".into(), json!(box_types));
    out.insert(
        "hasMotionTrailer".into(),
        json!(box_types.iter().any(|t| t == "mpvd")),
    );

    let meta = match isobmff::parse_source_meta(bytes) {
        Ok(meta) => meta,
        Err(error) => {
            out.insert("metaError".into(), json!(error));
            return;
        }
    };

    let mut item_types: BTreeMap<String, usize> = BTreeMap::new();
    for item in &meta.items {
        *item_types.entry(item.itype.clone()).or_default() += 1;
    }
    out.insert("items".into(), json!(item_types));

    out.insert(
        "refs".into(),
        json!(meta
            .refs
            .iter()
            .map(|reference| json!({
                "type": reference.rtype,
                "from": reference.from,
                "to": reference.to,
            }))
            .collect::<Vec<_>>()),
    );

    // 每个 item 关联的属性类型，以及 auxC 声明的 URN —— 用来区分不同的增益映射表示。
    let mut item_properties: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for entry in &meta.ipma_entries {
        let types: Vec<String> = entry
            .associations
            .iter()
            .filter_map(|(index, _)| meta.props.iter().find(|p| p.index == *index))
            .map(|property| property.ptype.clone())
            .collect();
        item_properties.insert(entry.item_id.to_string(), types);
    }
    out.insert("itemProperties".into(), json!(item_properties));

    let aux_c_urns: Vec<String> = meta
        .props
        .iter()
        .filter(|property| property.ptype == "auxC")
        .map(|property| {
            let payload = &property.raw;
            let body = if payload.len() > 12 {
                &payload[12..]
            } else {
                &[][..]
            };
            let end = body.iter().position(|b| *b == 0).unwrap_or(body.len());
            String::from_utf8_lossy(&body[..end]).to_string()
        })
        .collect();
    out.insert("auxCTypes".into(), json!(aux_c_urns));

    let idat = top
        .iter()
        .find(|b| &b.btype == b"meta")
        .and_then(|meta_box| {
            isobmff::find_box(bytes, b"idat", meta_box.data_start + 4, meta_box.data_end)
        });

    match exif::read_heif_exif_orientation(bytes, &meta.items, &meta.iloc_entries, idat.as_ref()) {
        Ok(orientation) => {
            out.insert("exifOrientation".into(), json!(orientation.to_u16()));
        }
        Err(error) => {
            out.insert("exifOrientationError".into(), json!(error));
        }
    }

    // 按 ipma 顺序保留主图变换。旋转与镜像交换顺序时结果不同。
    let mut transforms = Vec::new();
    if let Some(entry) = meta
        .ipma_entries
        .iter()
        .find(|e| e.item_id == meta.primary_id)
    {
        for (index, _essential) in &entry.associations {
            let Some(property) = meta.props.iter().find(|p| p.index == *index) else {
                continue;
            };
            match property.ptype.as_str() {
                "imir" => {
                    if let Ok(axis) = isobmff::imir_axis(&property.raw) {
                        transforms.push(json!(["imir", axis]));
                    }
                }
                "irot" => {
                    if let Ok(turns) = isobmff::irot_quarter_turns(&property.raw) {
                        transforms.push(json!(["irot", turns]));
                    }
                }
                _ => {}
            }
        }
    }
    out.insert("containerTransforms".into(), json!(transforms));

    match iso_validate::validate_gain_map_structure(bytes) {
        Ok(structure) => {
            out.insert(
                "gainMapStructure".into(),
                json!({
                    "valid": true,
                    "width": structure.width,
                    "height": structure.height,
                    "rows": structure.rows,
                    "columns": structure.columns,
                    "channelCount": structure.channel_count,
                    "lumaBitDepth": structure.luma_bit_depth,
                }),
            );
        }
        Err(error) => {
            out.insert(
                "gainMapStructure".into(),
                json!({"valid": false, "error": error}),
            );
        }
    };
}

fn readback(path: &Path, hint: &str) -> Value {
    if hint == "bundle" {
        return json!({"bundleValid": xdremux_core::live_photo_bundle::bundle_is_valid(path)});
    }
    let mut out = Map::new();
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(error) => return json!({"error": format!("read {}: {error}", path.display())}),
    };
    out.insert("bytes".into(), json!(bytes.len()));

    out.insert(
        "details".into(),
        photo_details::inspect_photo_details_from_bytes(&bytes).to_json(),
    );

    let extension = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    let looks_heif = matches!(extension.as_str(), "heic" | "heif" | "avif")
        || bytes.len() > 12 && &bytes[4..8] == b"ftyp";
    let looks_jpeg = bytes.len() > 3 && bytes[0..3] == [0xFF, 0xD8, 0xFF];

    if looks_heif {
        heic_readback(&bytes, &mut out);
        // LHDR clean outputs intentionally carry an RGB pixi over a monochrome
        // stream. Keep the strict discrepancy visible beside graph validity.
        if out
            .get("gainMapStructure")
            .is_some_and(|s| s["valid"] == false)
        {
            let plan = pipeline::plan_output(&path.to_string_lossy(), r#"{"outputMode":"apple"}"#);
            out.insert(
                "gainMapGraphValid".into(),
                json!(plan["requestSatisfied"] == true),
            );
        }
    }
    if looks_jpeg {
        out.insert(
            "exifOrientation".into(),
            json!(jpeg_exif_orientation(&bytes)),
        );
        // The standalone JPEG verifier expects the still without its MP4.
        let jpeg = if hint == "google-jpeg" {
            xdremux_core::motion_photo::parse_motion_photo(&bytes)
                .ok()
                .flatten()
                .and_then(|asset| bytes.get(..asset.video_range.start as usize))
                .unwrap_or_default()
        } else {
            &bytes
        };
        out.insert(
            "hdrJpegValid".into(),
            json!(pipeline::verify_hdr_jpeg_bytes(jpeg)),
        );
    }
    if hint.starts_with("google-") {
        out.insert(
            "motionPhotoValid".into(),
            json!(pipeline::verify_google_motion_photo_bytes(&bytes, hint)),
        );
    }
    Value::Object(out)
}

fn run_job(job: &Value) -> Value {
    let id = job
        .get("id")
        .and_then(Value::as_str)
        .unwrap_or("?")
        .to_string();
    let kind = job
        .get("kind")
        .and_then(Value::as_str)
        .unwrap_or("?")
        .to_string();
    let started = Instant::now();
    let mut result = Map::new();
    result.insert("id".into(), json!(id));
    result.insert("kind".into(), json!(kind));

    let outcome: Result<(Value, Option<String>, Option<String>), String> = match kind.as_str() {
        "convert" => (|| {
            let input = string_field(job, "input")?;
            let output = string_field(job, "output")?;
            let config = job
                .get("config")
                .map(|c| c.to_string())
                .unwrap_or_else(|| "{}".to_string());
            let value = pipeline::run_pipeline(&input, &output, &config, 0);
            let hint = value
                .get("container")
                .and_then(Value::as_str)
                .map(|c| {
                    if c == "jpeg" {
                        "hdr-jpeg".to_string()
                    } else {
                        "heic".to_string()
                    }
                })
                .unwrap_or_else(|| "heic".to_string());
            Ok((value, Some(output), Some(hint)))
        })(),
        "motion" => (|| {
            let still = string_field(job, "still")?;
            let movie = string_field(job, "movie")?;
            let output = string_field(job, "output")?;
            let target = string_field(job, "target")?;
            let quality = match job.get("jpegQuality") {
                Some(value) => Some(
                    value
                        .as_u64()
                        .filter(|q| (1..=100).contains(q))
                        .ok_or("jpegQuality must be an integer in 1..=100")?
                        as u8,
                ),
                None => None,
            };
            let value = match quality {
                Some(q) => pipeline::export_google_motion_photo_with_quality(
                    &still, &movie, &output, &target, q,
                ),
                None => pipeline::export_google_motion_photo(&still, &movie, &output, &target),
            };
            let hint = target.clone();
            Ok((value, Some(output), Some(hint)))
        })(),
        "pair" => (|| {
            let still = string_field(job, "still")?;
            let movie = string_field(job, "movie")?;
            let bundle = job.get("bundle").and_then(Value::as_bool).unwrap_or(false);
            let value = pipeline::pair_apple_live_movie(&still, &movie, bundle);
            let (key, hint) = if bundle {
                ("bundlePath", "bundle")
            } else {
                ("stillPath", "heic")
            };
            let produced = value.get(key).and_then(Value::as_str).map(str::to_string);
            Ok((value, produced, Some(hint.to_owned())))
        })(),
        "inspect" => (|| {
            let path = string_field(job, "path")?;
            let hint = job
                .get("hint")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            Ok((json!({"success": true}), Some(path), Some(hint)))
        })(),
        other => Err(format!("unknown job kind: {other}")),
    };

    match outcome {
        Ok((value, produced, hint)) => {
            let success = value
                .get("success")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            result.insert("success".into(), json!(success));
            result.insert("pipeline".into(), value);
            if let Some(path) = produced {
                let path = Path::new(&path);
                if path.exists() {
                    result.insert(
                        "readback".into(),
                        readback(path, hint.as_deref().unwrap_or("")),
                    );
                } else {
                    result.insert(
                        "readback".into(),
                        json!({"error": "output file is missing"}),
                    );
                }
            }
        }
        Err(error) => {
            result.insert("success".into(), json!(false));
            result.insert("errorMessage".into(), json!(error));
        }
    }
    result.insert(
        "durationMs".into(),
        json!(started.elapsed().as_millis() as u64),
    );
    Value::Object(result)
}

fn main() {
    let mut arguments = std::env::args().skip(1);
    let Some(jobs_path) = arguments.next() else {
        eprintln!("usage: hdr_lab <jobs.json> <results.json>");
        std::process::exit(2);
    };
    let Some(results_path) = arguments.next() else {
        eprintln!("usage: hdr_lab <jobs.json> <results.json>");
        std::process::exit(2);
    };

    let text = match fs::read_to_string(&jobs_path) {
        Ok(text) => text,
        Err(error) => {
            eprintln!("cannot read {jobs_path}: {error}");
            std::process::exit(2);
        }
    };
    let document: Value = match serde_json::from_str(&text) {
        Ok(value) => value,
        Err(error) => {
            eprintln!("{jobs_path} is not JSON: {error}");
            std::process::exit(2);
        }
    };
    let jobs = document
        .get("jobs")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();

    let mut results = Vec::with_capacity(jobs.len());
    for job in &jobs {
        let result = run_job(job);
        let id = result.get("id").and_then(Value::as_str).unwrap_or("?");
        let ok = result
            .get("success")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let ms = result
            .get("durationMs")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        println!("[{id}] {} ({ms} ms)", if ok { "ok" } else { "FAILED" });
        results.push(result);
    }

    let document = json!({"results": results});
    if let Err(error) = fs::write(&results_path, format!("{document:#}\n")) {
        eprintln!("cannot write {results_path}: {error}");
        std::process::exit(2);
    }
    let failed = results
        .iter()
        .filter(|r| !r.get("success").and_then(Value::as_bool).unwrap_or(false))
        .count();
    println!(
        "{}/{} job(s) ok → {results_path}",
        results.len() - failed,
        results.len()
    );
}
