//! U3 → U4 adjacent-frame observation handoff driver.
//!
//! Reads real video frames decoded to upright PNG rasters (the ffmpeg extractor
//! applies the stored rotation metadata, so frames are already in display
//! orientation), runs the verified portable ONNX models frame by frame, and
//! writes the schema-v2 sequence handoff under the chosen output directory:
//!
//! - `observations.json`: frame records, normalized face boxes, matte sidecar
//!   descriptors.
//! - `mattes/f###_<role>.bin`: 256×256 u8-gray sidecar rasters.
//!
//! Real private pixels, frames and model weights stay outside Git; this driver
//! only writes derived diagnostics under the supplied research-artifacts root.
//!
//! Usage:
//! ```text
//! sequence_handoff <frames_dir> <pts.txt> <out_dir> <models_dir>
//! ```

use std::path::PathBuf;

use sha2::{Digest, Sha256};
use xdremux_core::portable_infer::{
    run_modnet_portrait, run_selfie_multiclass, run_sky_segmentation, run_yunet_detection,
};
use xdremux_core::portable_models::load_and_verify_profile;
use xdremux_core::portable_ort::PortableRuntime;

/// Shared handoff matte raster size (model-native / unified 256×256).
const MATTE: usize = 256;

fn sha256_bytes(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    hasher
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn load_pts(path: &str) -> Vec<f64> {
    std::fs::read_to_string(path)
        .expect("pts.txt readable")
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| l.trim().parse::<f64>().expect("pts f64"))
        .collect()
}

/// Decode one PNG to an RGB8 raster in row-major order.
fn decode_png(data: &[u8]) -> Result<(Vec<u8>, u32, u32), String> {
    let mut decoder = png::Decoder::new(std::io::Cursor::new(data));
    decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
    let mut reader = decoder
        .read_info()
        .map_err(|e| format!("PNG header: {e}"))?;
    let mut buf = vec![0u8; reader.output_buffer_size()];
    let info = reader
        .next_frame(&mut buf)
        .map_err(|e| format!("PNG decode: {e}"))?;
    let (w, h) = (info.width, info.height);
    let channels = match info.color_type {
        png::ColorType::Rgb => 3,
        png::ColorType::Rgba => 4,
        png::ColorType::Grayscale => 1,
        png::ColorType::GrayscaleAlpha => 2,
        png::ColorType::Indexed => return Err("PNG palette did not expand".into()),
    };
    let mut rgb = Vec::with_capacity((w as usize) * (h as usize) * 3);
    for px in buf[..info.buffer_size()].chunks_exact(channels) {
        match channels {
            1 => rgb.extend_from_slice(&[px[0], px[0], px[0]]),
            2 => rgb.extend_from_slice(&[px[0], px[0], px[0]]),
            3 => rgb.extend_from_slice(&px[..3]),
            _ => rgb.extend_from_slice(&px[..3]),
        }
    }
    Ok((rgb, w, h))
}

fn main() {
    let mut args = std::env::args().skip(1);
    let frames_dir = PathBuf::from(args.next().expect("frames_dir"));
    let pts_path = PathBuf::from(args.next().expect("pts.txt"));
    let out_dir = PathBuf::from(args.next().expect("out_dir"));
    let models_dir = PathBuf::from(args.next().expect("models_dir"));
    let source_path = args.next().expect("source_path");
    let source_notes = args.next().expect("source_notes");

    let pts = load_pts(pts_path.to_str().unwrap());

    // Enumerate upright PNG frames in decode order (`f###.png` only).
    let mut frame_files: Vec<PathBuf> = std::fs::read_dir(&frames_dir)
        .expect("frames_dir readable")
        .filter_map(|e| e.ok().map(|x| x.path()))
        .filter(|p| {
            p.extension().and_then(|s| s.to_str()) == Some("png")
                && p.file_name()
                    .and_then(|n| n.to_str())
                    .map(|n| n.starts_with('f') && n.ends_with(".png"))
                    .unwrap_or(false)
        })
        .collect();
    frame_files.sort();
    let frame_count = frame_files.len();
    if frame_count != pts.len() {
        panic!(
            "frame count {} does not match pts count {}",
            frame_count,
            pts.len()
        );
    }

    let matte_dir = out_dir.join("mattes");
    std::fs::create_dir_all(&matte_dir).expect("matte dir created");

    let profile =
        load_and_verify_profile(&models_dir, "standard", false).expect("profile verifies");
    let runtime = PortableRuntime::new();
    assert!(runtime.is_available(), "ONNX Runtime dylib unavailable");

    let yunet_session = runtime
        .load_session(
            profile
                .files
                .get("face_detect")
                .expect("face_detect")
                .absolute_path
                .as_path(),
        )
        .expect("yunet session loads");
    let selfie_session = runtime
        .load_session(
            profile
                .files
                .get("selfie_multiclass")
                .expect("selfie")
                .absolute_path
                .as_path(),
        )
        .expect("selfie session loads");
    let sky_session = runtime
        .load_session(
            profile
                .files
                .get("sky")
                .expect("sky")
                .absolute_path
                .as_path(),
        )
        .expect("sky session loads");
    let portrait_session = runtime
        .load_session(
            profile
                .files
                .get("person")
                .expect("person")
                .absolute_path
                .as_path(),
        )
        .expect("modnet session loads");

    let mut frame_records = Vec::with_capacity(frame_count);

    for i in 0..frame_count {
        let (rgb8, width, height) =
            decode_png(&std::fs::read(&frame_files[i]).expect("frame read")).expect("frame decode");
        let (width, height) = (width as usize, height as usize);

        let faces = run_yunet_detection(&yunet_session, &rgb8, width, height)
            .expect("yunet detection runs");
        let selfie =
            run_selfie_multiclass(&selfie_session, &rgb8, width, height).expect("selfie runs");
        let sky = run_sky_segmentation(&sky_session, &rgb8, width, height).expect("sky runs");
        let portrait =
            run_modnet_portrait(&portrait_session, &rgb8, width, height).expect("modnet runs");

        let face_records: Vec<serde_json::Value> = faces
            .iter()
            .map(|f| {
                serde_json::json!({
                    "bbox_xywh": f.bbox_xywh,
                    "confidence": f.confidence,
                    "pose_deg": null,
                })
            })
            .collect();

        // Matte sidecars. The overall `person` matte is the MODNet portrait
        // alpha (matching the upstream styles/person role); `skin` is the
        // selfie body+face skin union. Selfie's other classes (hair/others)
        // are not emitted as a handoff matte in this batch.
        let roles: [(&str, &[u8]); 4] = [
            ("person", &portrait),
            ("skin", &selfie.skin),
            ("sky", &sky),
            ("portrait", &portrait),
        ];
        let mut mattes = serde_json::Map::new();
        for (role, data) in roles {
            let file = format!("mattes/f{i:03}_{role}.bin");
            std::fs::write(matte_dir.join(format!("f{i:03}_{role}.bin")), data)
                .expect("matte sidecar written");
            mattes.insert(
                role.to_owned(),
                serde_json::json!({
                    "file": file,
                    "encoding": "u8-gray",
                    "width": MATTE,
                    "height": MATTE,
                    "stride": MATTE,
                    "sha256": sha256_bytes(data),
                }),
            );
        }

        // Duration in µs: next-frame PTS minus this one; last frame reuses the
        // previous interval. Real PTS are preserved rather than a fixed fake gap.
        let duration_us = if i + 1 < frame_count {
            ((pts[i + 1] - pts[i]) * 1_000_000.0).round() as i64
        } else {
            ((pts[i] - pts[i - 1]) * 1_000_000.0).round() as i64
        };
        let pts_us = (pts[i] * 1_000_000.0).round() as i64;

        frame_records.push(serde_json::json!({
            "presentation_timestamp_us": pts_us,
            "duration_us": duration_us,
            "orientation": 1,
            "width": width,
            "height": height,
            "faces": face_records,
            "mattes": mattes,
        }));

        println!(
            "frame {i}: faces={} person_nz={} skin_nz={} sky_nz={}",
            faces.len(),
            portrait.iter().filter(|&&v| v > 16).count(),
            selfie.skin.iter().filter(|&&v| v > 16).count(),
            sky.iter().filter(|&&v| v > 16).count(),
        );
    }

    let observations = serde_json::json!({
        "schema_version": 2,
        "generated_at": chrono_iso8601(),
        "generator": "xdremux-core sequence_handoff example",
        "source": {
            "kind": "video",
            "path": source_path,
            "total_frames": frame_count,
            "notes": source_notes,
        },
        "coordinate_conventions": {
            "space": "display-oriented raster; EXIF rotation already applied before inference",
            "box": "normalized [x, y, width, height], 0..=1, top-left origin, x right, y down",
            "pose_deg": "[pitch, yaw, roll] degrees; null when not estimated",
            "orientation": "EXIF orientation value; 1 means the frame is already rotated to display orientation",
            "mask_encoding": "u8-gray: raw 8-bit row-major bytes, one byte per pixel, 0..255",
        },
        "frames": frame_records,
    });

    std::fs::write(
        out_dir.join("observations.json"),
        serde_json::to_string_pretty(&observations).expect("json serialize"),
    )
    .expect("observations.json written");

    println!("wrote {}/observations.json", out_dir.display());
}

/// UTC ISO-8601 timestamp without pulling in chrono as a dependency.
fn chrono_iso8601() -> String {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .expect("epoch")
        .as_secs();
    let days = secs / 86_400;
    let rem = secs % 86_400;
    let (year, month, day) = civil_from_days(days as i64);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}+00:00",
        rem / 3600,
        (rem % 3600) / 60,
        rem % 60
    )
}

fn civil_from_days(days: i64) -> (i64, i64, i64) {
    let z = days + 719_468;
    let era = (if z >= 0 { z } else { z - 146_096 }) / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    (y, m, d)
}
