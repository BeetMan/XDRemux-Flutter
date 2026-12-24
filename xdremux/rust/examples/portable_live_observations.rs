//! Produce the U3 v2 observations consumed by XDREMUX_U3_SEQUENCE.
//! portable_live_observations <models-dir> <source.mov> <new-directory> [source-notes]
mod sequence;

use serde_json::{json, Value};
use std::{
    env, fs,
    io::Read,
    path::Path,
    process::{Command, Stdio},
    time::Instant,
};
use xdremux_core::{
    live_photo_styles::{movie_timeline, DisplayCrop, FrameObservation, MovieTimeline},
    portable_models::sha256_bytes_hex,
    portable_texture::PortableTexture,
};

fn display_filters(crop: DisplayCrop, turns: u32, mirrored: bool) -> String {
    // Crop RGB so an odd clean-aperture origin is not rounded by chroma subsampling.
    let mut filters = format!(
        "format=rgb24,crop={}:{}:{}:{}",
        crop.width, crop.height, crop.left, crop.top
    );
    filters.push_str(match turns {
        1 => ",transpose=clock",
        2 => ",hflip,vflip",
        3 => ",transpose=cclock",
        _ => "",
    });
    if mirrored {
        filters.push_str(",hflip");
    }
    filters
}

fn write_frame(
    dir: &Path,
    index: usize,
    display: (u32, u32),
    duration_us: i64,
    obs: FrameObservation,
) -> Result<Value, String> {
    let mut mattes = serde_json::Map::new();
    for (role, mask) in [("sky", obs.sky), ("person", obs.person), ("skin", obs.skin)] {
        let file = format!("mattes/f{index:03}_{role}.bin");
        fs::write(dir.join(&file), &mask.bytes).map_err(|e| format!("{file}: {e}"))?;
        mattes.insert(
            role.into(),
            json!({
                "file":file, "encoding":"u8-gray", "width":mask.width, "height":mask.height,
                "stride":mask.stride, "sha256":sha256_bytes_hex(&mask.bytes),
            }),
        );
    }
    let faces: Vec<_> = obs
        .faces
        .into_iter()
        .map(|f| {
            json!({
                "bbox_xywh":f.bbox_xywh, "confidence":f.confidence, "pose_deg": f.pose_deg,
            })
        })
        .collect();
    Ok(json!({
        "presentation_timestamp_us":obs.presentation_timestamp_us,
        "duration_us":duration_us,
        "width":display.0,"height":display.1,"orientation":1,
        "faces":faces,"mattes":mattes,
    }))
}

fn observe(
    input: &Path,
    dir: &Path,
    notes: &str,
    backend: &PortableTexture,
    t: &MovieTimeline,
) -> Result<(), String> {
    fs::create_dir(dir.join("mattes")).map_err(|e| e.to_string())?;
    let filters = display_filters(t.display_crop, t.orientation_turns, t.display_mirrored);
    let mut decoder = Command::new("ffmpeg")
        .args(["-nostdin", "-v", "error", "-xerror", "-noautorotate", "-i"])
        .arg(input)
        .arg("-map")
        .arg(format!("0:i:{}", t.track_id))
        .args([
            "-vf",
            &filters,
            "-fps_mode",
            "passthrough",
            "-pix_fmt",
            "rgb24",
            "-f",
            "rawvideo",
            "pipe:1",
        ])
        .stdout(Stdio::piped())
        .spawn()
        .map_err(|e| format!("start ffmpeg: {e}"))?;
    let mut frames = Vec::with_capacity(t.frame_count);
    let mut infer_time = std::time::Duration::ZERO;
    let read = (|| -> Result<(), String> {
        let mut stream = decoder.stdout.take().unwrap();
        let (w, h) = (t.display_width as usize, t.display_height as usize);
        for (index, &pts) in t.presentation_timestamps_us.iter().enumerate() {
            let mut rgb = vec![0; w * h * 3];
            stream
                .read_exact(&mut rgb)
                .map_err(|e| format!("decode frame {index} at {pts} us: {e}"))?;
            let start = Instant::now();
            let obs = backend
                .observe_live_frame(rgb, w, h, pts)
                .map_err(|e| format!("frame {index}: {e}"))?;
            infer_time += start.elapsed();
            frames.push(write_frame(
                dir,
                index,
                (t.display_width, t.display_height),
                t.frame_durations_us[index],
                obs,
            )?);
        }
        if stream.read(&mut [0]).map_err(|e| e.to_string())? != 0 {
            return Err(format!("decoded more than {} frames", t.frame_count));
        }
        Ok(())
    })();
    if read.is_err() {
        let _ = decoder.kill();
    }
    let status = decoder
        .wait()
        .map_err(|e| format!("wait for ffmpeg: {e}"))?;
    read?;
    if !status.success() {
        return Err(format!("ffmpeg exited with {status}"));
    }
    sequence::write_manifest(
        dir,
        "portable_live_observations",
        &input.file_name().unwrap().to_string_lossy(),
        notes,
        frames,
    )?;
    println!(
        "frames={} display={}x{} poster={:?} inference_ms={}",
        t.frame_count,
        t.display_width,
        t.display_height,
        t.poster_presentation_index,
        infer_time.as_millis()
    );
    Ok(())
}

fn main() -> Result<(), String> {
    let args: Vec<_> = env::args_os().collect();
    if !(4..=5).contains(&args.len()) {
        return Err(
            "usage: portable_live_observations <models-dir> <source.mov> <new-directory> [source-notes]".into(),
        );
    }
    let (input, dir) = (Path::new(&args[2]), Path::new(&args[3]));
    let t = movie_timeline(&fs::read(input).map_err(|e| e.to_string())?)?;
    let backend = PortableTexture::load(Path::new(&args[1]), "standard")?;
    fs::create_dir(dir).map_err(|e| format!("create {}: {e}", dir.display()))?;
    let notes = args.get(4).map(|s| s.to_string_lossy()).unwrap_or_default();
    let notes = format!("FFmpeg RGB24, clean aperture in presentation order, ONNX Runtime standard profile. {notes}");
    let result = observe(input, dir, notes.trim_end(), &backend, &t);
    if result.is_err() {
        let _ = fs::remove_dir_all(dir);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use xdremux_core::live_photo_styles::{
        parse_u3_sequence, sequence_observations, FaceObservation, MatteRaster, ObservationSource,
    };

    #[test]
    fn handoff_round_trips_body_after_face_disappears() {
        let dir = env::temp_dir().join(format!("live-frame-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        fs::create_dir(dir.join("mattes")).unwrap();
        let matte = |bytes| MatteRaster {
            width: 2,
            height: 2,
            stride: 2,
            bytes,
        };
        let first = FrameObservation {
            person: matte(vec![0, 255, 128, 0]),
            skin: matte(vec![0, 200, 0, 0]),
            sky: matte(vec![220, 0, 0, 0]),
            faces: vec![FaceObservation {
                bbox_xywh: [0.5, 0., 0.5, 0.5],
                confidence: 0.8,
                pose_deg: Some([-5., 23., 7.]),
            }],
            mask_stats: vec![],
            source: ObservationSource::U3Sequence,
            presentation_timestamp_us: Some(0),
        };
        let start = write_frame(&dir, 0, (480, 640), 33333, first.clone()).unwrap();
        let mut next = first.clone();
        next.faces.clear();
        next.presentation_timestamp_us = Some(33333);
        next.skin.bytes.fill(0);
        let end = write_frame(&dir, 1, (480, 640), 16667, next.clone()).unwrap();
        sequence::write_manifest(&dir, "test", "video.mov", "", vec![start, end]).unwrap();
        let json = fs::read(dir.join("observations.json")).unwrap();
        let seq = parse_u3_sequence(&json, &dir).unwrap();
        fs::remove_dir_all(dir).unwrap();
        assert_eq!(seq.frames[1].duration_us, Some(16667));
        assert_eq!((seq.frames[1].width, seq.frames[1].height), (480, 640));
        let skin = seq.frames[1]
            .mattes
            .iter()
            .find(|m| m.role == "skin")
            .unwrap();
        assert_eq!(skin.bytes, [0; 4]);
        // The U3 reader represents an all-zero sidecar as empty coverage.
        next.skin = MatteRaster::default();
        assert_eq!(sequence_observations(&seq), [first, next]);
    }
}
