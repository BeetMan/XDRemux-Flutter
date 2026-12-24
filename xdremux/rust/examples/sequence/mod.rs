//! Schema v2 for upright observations from PNG sequences and MOV streams.
pub fn write_manifest(
    out_dir: &std::path::Path,
    generator: &str,
    source_path: &str,
    source_notes: &str,
    frame_records: Vec<serde_json::Value>,
) -> Result<(), String> {
    let observations = serde_json::json!({
        "schema_version": 2,
        "generated_at": chrono_iso8601(),
        "generator": generator,
        "source": {
            "kind": "video",
            "path": source_path,
            "total_frames": frame_records.len(),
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

    let bytes = serde_json::to_vec_pretty(&observations).map_err(|e| e.to_string())?;
    std::fs::write(out_dir.join("observations.json"), bytes).map_err(|e| e.to_string())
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
