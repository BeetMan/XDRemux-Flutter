//! Apple video observations and frame resources. The linear Rec.2020 decode
//! and shared storage exposure follow 21Z121Z1/XDRemux #99 (457c955).

use std::ffi::{c_char, c_void, CStr};

use super::{
    mebx_sample, smartstyle_info_payload, FaceObservation, FrameObservation, MatteRaster,
    MovieStyleLevel, ObservationSource, StillStyles, StyleFrames, TrackSamples, VideoTrack,
    MATTE_MAX_EDGE,
};
use crate::hevc::{self, HevcColor, HevcContent};

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct FrameTime {
    value: i64,
    scale: i32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct VisionConfig {
    left: u32,
    top: u32,
    width: u32,
    height: u32,
    orientation: u32,
    mask_width: u32,
    mask_height: u32,
}

impl VisionConfig {
    fn visible(video: &VideoTrack, level: MovieStyleLevel) -> Result<Self, String> {
        let (w, h) = video.display_dimensions();
        let (mask_width, mask_height) = if level >= MovieStyleLevel::Full {
            crate::linear_thumbnail::fitted_even_dimensions(w, h, MATTE_MAX_EDGE)?
        } else {
            (0, 0)
        };
        let turns = video.display_cw_quarter_turns() as usize;
        // CGImagePropertyOrientation: the four reflected orientations are
        // horizontal flips of the upright display, after the quarter turns.
        let orientation = if video.display_mirrored() {
            [2, 5, 4, 7][turns]
        } else {
            [1, 6, 3, 8][turns]
        };
        Ok(Self {
            left: video.crop.left,
            top: video.crop.top,
            width: video.crop.width,
            height: video.crop.height,
            orientation,
            mask_width,
            mask_height,
        })
    }
}

#[repr(C)]
struct Face {
    bbox_xywh: [f32; 4],
    confidence: f32,
    pose: [f32; 3],
    has_pose: bool,
}

#[repr(C)]
struct FrameAnalysis {
    faces: *const Face,
    count: usize,
    person: *const u8,
    skin: *const u8,
    sky: *const u8,
}

extern "C" {
    fn xdremux_observe_live_style_video(
        movie: *const u8,
        size: usize,
        track_id: i32,
        width: u32,
        height: u32,
        config: VisionConfig,
        receive: extern "C" fn(*mut c_void, FrameTime, *const f32, *const FrameAnalysis) -> bool,
        context: *mut c_void,
        end: *mut FrameTime,
        error: *mut c_char,
        error_size: usize,
    ) -> bool;
}

struct Observation {
    pixel_count: usize,
    config: VisionConfig,
    observations: Option<Vec<FrameObservation>>,
    frames: Vec<(FrameTime, Vec<f32>)>,
}

extern "C" fn receive_frame(
    context: *mut c_void,
    time: FrameTime,
    rgba: *const f32,
    analysis: *const FrameAnalysis,
) -> bool {
    if crate::progress::is_cancelled() {
        return false;
    }
    // The synchronous decoder supplies one tightly packed RGBAf raster.
    let observation = unsafe { &mut *context.cast::<Observation>() };
    if let Some(ref mut frames) = observation.observations {
        let Some(analysis) = (unsafe { analysis.as_ref() }) else {
            return false;
        };
        let (width, height) = (
            observation.config.mask_width,
            observation.config.mask_height,
        );
        // The synchronous callback receives one tightly packed L8 image per
        // available role. Copy them before the per-frame autorelease pool drains.
        let mask = |ptr: *const u8| {
            if ptr.is_null() {
                return MatteRaster::default();
            }
            MatteRaster {
                width,
                height,
                stride: width,
                bytes: unsafe { std::slice::from_raw_parts(ptr, (width * height) as usize) }
                    .to_vec(),
            }
        };
        let faces = if analysis.count == 0 {
            &[][..]
        } else {
            unsafe { std::slice::from_raw_parts(analysis.faces, analysis.count) }
        };
        frames.push(FrameObservation {
            person: mask(analysis.person),
            skin: mask(analysis.skin),
            sky: mask(analysis.sky),
            faces: faces
                .iter()
                .map(|face| FaceObservation {
                    bbox_xywh: face.bbox_xywh,
                    confidence: face.confidence,
                    pose_deg: face.has_pose.then_some(face.pose),
                })
                .collect(),
            mask_stats: Vec::new(),
            source: ObservationSource::AppleVision,
            presentation_timestamp_us: None,
        });
    }
    let rgba = unsafe { std::slice::from_raw_parts(rgba, observation.pixel_count * 4) };
    let rgb = rgba
        .chunks_exact(4)
        .flat_map(|pixel| pixel[..3].iter().map(|&v| v.max(0.0)))
        .collect();
    observation.frames.push((time, rgb));
    true
}

/// Express display timestamps and the leading edit in one exact clock.
fn set_presentation_timing(
    video: &mut VideoTrack,
    movie_scale: u32,
    frames: &[(FrameTime, Vec<f32>)],
    end: FrameTime,
) -> Result<(), String> {
    fn gcd(mut a: u32, mut b: u32) -> u32 {
        while b != 0 {
            (a, b) = (b, a % b);
        }
        a
    }

    let invalid = || "Live Photo video has an invalid presentation timeline".to_string();
    let times = frames
        .iter()
        .map(|&(time, _)| time)
        .chain(std::iter::once(end));
    let base_scale = if video.start > 0 {
        if movie_scale == 0 {
            return Err(invalid());
        }
        movie_scale
    } else {
        1
    };
    let scale = times.clone().try_fold(base_scale, |clock, time| {
        let scale = u32::try_from(time.scale)
            .ok()
            .filter(|&s| s > 0)
            .ok_or_else(invalid)?;
        (clock / gcd(clock, scale))
            .checked_mul(scale)
            .ok_or_else(invalid)
    })?;
    let ticks = times
        .map(|time| {
            let value = u64::try_from(time.value).map_err(|_| invalid())?;
            value
                .checked_mul(u64::from(scale / time.scale as u32))
                .ok_or_else(invalid)
        })
        .collect::<Result<Vec<_>, _>>()?;

    let leading_edit = if video.start > 0 {
        video
            .start
            .checked_mul(u64::from(scale / movie_scale))
            .ok_or_else(invalid)?
    } else {
        0
    };
    let first = *ticks.first().ok_or_else(invalid)?;
    let offset = first.checked_sub(leading_edit).ok_or_else(invalid)?;
    let durations = ticks
        .windows(2)
        .map(|pair| {
            pair[1]
                .checked_sub(pair[0])
                .and_then(|delta| u32::try_from(delta).ok())
                .filter(|&delta| delta > 0)
                .ok_or_else(invalid)
        })
        .collect::<Result<Vec<_>, _>>()?;
    if durations.is_empty() {
        return Err("Live Photo video decoder returned no frames".into());
    }
    video.first_frame_offset = u32::try_from(offset).map_err(|_| invalid())?;
    video.media_timescale = scale;
    video.durations = durations;
    Ok(())
}

fn area_resize_gray(src: &[f32], sw: usize, sh: usize, tw: usize, th: usize) -> Vec<f32> {
    let mut out = vec![0.0f32; tw * th];
    if sw == 0 || sh == 0 || tw == 0 || th == 0 || src.len() != sw * sh {
        return out;
    }
    for y in 0..th {
        let y0 = (y * sh / th).min(sh - 1);
        let y1 = (((y + 1) * sh + th - 1) / th).max(y0 + 1).min(sh);
        for x in 0..tw {
            let x0 = (x * sw / tw).min(sw - 1);
            let x1 = (((x + 1) * sw + tw - 1) / tw).max(x0 + 1).min(sw);
            let mut sum = 0.0f64;
            for yy in y0..y1 {
                let row = yy * sw;
                for xx in x0..x1 {
                    sum += f64::from(src[row + xx]);
                }
            }
            out[y * tw + x] = (sum / ((y1 - y0) * (x1 - x0)) as f64) as f32;
        }
    }
    out
}

/// Recover one global gain so the cover GTC applied to `rgb * gain` at the
/// poster frame has the same mean luma as the cover still's GTC model.
/// Consumer GTC input is `decode(apple_log(rgb / thumb_exposure)) * (key_h * 8)`
/// with `key_h = styles.h`, so `thumb_exposure = 8 * styles.h / gain`.
fn fit_cover_gain(
    poster_rgb: &[f32],
    cover_model_luma: &[f32],
    gtc_samples: &[f32],
) -> Option<f32> {
    if gtc_samples.len() != 256 || poster_rgb.is_empty() || !poster_rgb.len().is_multiple_of(3) {
        return None;
    }
    if cover_model_luma.len() != poster_rgb.len() / 3 {
        return None;
    }
    let target = f64::from(cover_model_luma.iter().sum::<f32>()) / cover_model_luma.len() as f64;
    if !(target > 1e-9) || !target.is_finite() {
        return None;
    }
    let mean_at = |g: f64| -> f64 {
        let mut sum = 0.0f64;
        for px in poster_rgb.chunks_exact(3) {
            let r =
                crate::styles_fit::sample_gtc_linear(gtc_samples, (f64::from(px[0]) * g) as f32);
            let gg =
                crate::styles_fit::sample_gtc_linear(gtc_samples, (f64::from(px[1]) * g) as f32);
            let b =
                crate::styles_fit::sample_gtc_linear(gtc_samples, (f64::from(px[2]) * g) as f32);
            sum += f64::from(0.2126 * r + 0.7152 * gg + 0.0722 * b);
        }
        sum / poster_rgb.len() as f64 * 3.0
    };
    let (mut lo, mut hi) = (0.01f64, 20.0f64);
    for _ in 0..26 {
        let mid = 0.5 * (lo + hi);
        if mean_at(mid) < target {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    let gain = 0.5 * (lo + hi);
    (gain.is_finite() && gain > 0.0).then_some(gain as f32)
}

fn cover_prop_raw<'a>(
    meta: &'a crate::isobmff::ParsedMeta,
    item_id: u32,
    ptype: &str,
) -> Option<&'a [u8]> {
    let entry = meta.ipma_entries.iter().find(|e| e.item_id == item_id)?;
    entry.associations.iter().find_map(|(index, _)| {
        meta.props
            .iter()
            .find(|p| p.index == *index && p.ptype == ptype)
            .map(|p| p.raw.as_slice())
    })
}

/// Decode the cover HEIC `aux:linearthumbnail` Y plane, apply Apple Log decode
/// and the cover's GTC, then area-resize the resulting display-linear luma to
/// `(tw, th)` in coded orientation (matching the video thumbnail grid).
fn cover_model_luma_at_thumb(
    still_heic: &[u8],
    tw: u32,
    th: u32,
    h_heic: f32,
    gtc_samples: &[f32],
) -> Option<Vec<f32>> {
    let meta = crate::isobmff::parse_source_meta(still_heic).ok()?;
    let urn = b"tag:apple.com,2023:photo:aux:linearthumbnail";
    let lt_id = meta
        .items
        .iter()
        .find(|item| {
            meta.ipma_entries
                .iter()
                .filter(|e| e.item_id == item.item_id)
                .flat_map(|e| e.associations.iter())
                .filter_map(|(index, _)| meta.props.iter().find(|p| p.index == *index))
                .any(|p| p.ptype == "auxC" && p.raw.windows(urn.len()).any(|w| w == urn))
        })
        .map(|item| item.item_id)?;
    let hvcc_raw = cover_prop_raw(&meta, lt_id, "hvcC")?;
    let hvcc = hvcc_raw.get(8..)?;
    let entry = meta.iloc_entries.iter().find(|e| e.item_id == lt_id)?;
    let idat_start = crate::isobmff::find_idat_box(still_heic)
        .map(|b| b.data_start as u64)
        .unwrap_or(0);
    let base = if entry.construction_method == 1 {
        idat_start
    } else {
        0
    };
    let mut payload = Vec::new();
    for &(off, len) in &entry.extents {
        let start = usize::try_from(base + off).ok()?;
        let end = start.checked_add(len as usize)?;
        payload.extend_from_slice(still_heic.get(start..end)?);
    }
    if hvcc.len() < 23 {
        return None;
    }
    let length_size = (hvcc[21] & 0x03) as usize + 1;
    let mut annex_b = Vec::new();
    let array_count = hvcc[22] as usize;
    let mut position = 23usize;
    for _ in 0..array_count {
        position += 1;
        if position + 2 > hvcc.len() {
            return None;
        }
        let count = u16::from_be_bytes([hvcc[position], hvcc[position + 1]]) as usize;
        position += 2;
        for _ in 0..count {
            if position + 2 > hvcc.len() {
                return None;
            }
            let length = u16::from_be_bytes([hvcc[position], hvcc[position + 1]]) as usize;
            position += 2;
            if position + length > hvcc.len() {
                return None;
            }
            annex_b.extend_from_slice(&[0, 0, 0, 1]);
            annex_b.extend_from_slice(&hvcc[position..position + length]);
            position += length;
        }
    }
    position = 0;
    while position + length_size <= payload.len() {
        let mut nal_length = 0usize;
        for b in &payload[position..position + length_size] {
            nal_length = (nal_length << 8) | usize::from(*b);
        }
        position += length_size;
        if nal_length == 0 || position + nal_length > payload.len() {
            break;
        }
        annex_b.extend_from_slice(&[0, 0, 0, 1]);
        annex_b.extend_from_slice(&payload[position..position + nal_length]);
        position += nal_length;
    }
    let nals = rust_h265::parse_annex_b(&annex_b);
    let full_range = nals
        .iter()
        .find_map(|nal| rust_h265::parse_sps(&nal.rbsp).ok())
        .and_then(|sps| sps.video_full_range_flag)
        .unwrap_or(false);
    let mut decoder = rust_h265::Decoder::new();
    let mut decoded = None;
    for nal in &nals {
        if let Ok(Some(f)) = decoder.decode_nal(nal) {
            decoded = Some(f);
            break;
        }
    }
    let frame = decoded.or_else(|| decoder.flush())?;
    let max_code = ((1u32 << frame.bit_depth) as f32) - 1.0;
    let scale = max_code / 1023.0;
    let ys: Vec<f32> = match &frame.y {
        rust_h265::PixelData::U8(v) => v.iter().map(|&y| f32::from(y)).collect(),
        rust_h265::PixelData::U16(v) => v.iter().map(|&y| y as f32).collect(),
    };
    let (fw, fh) = (frame.width as usize, frame.height as usize);
    if ys.len() < fw * fh || fw == 0 || fh == 0 {
        return None;
    }
    let mut model_luma = Vec::with_capacity(fw * fh);
    for &y in ys.iter().take(fw * fh) {
        let code = if full_range {
            y / max_code
        } else {
            ((y - 64.0 * scale) / (876.0 * scale)).max(0.0)
        };
        let l = crate::apple_log::decode(f64::from(code)) as f32;
        model_luma.push(crate::styles_fit::sample_gtc_linear(
            gtc_samples,
            l * h_heic,
        ));
    }
    Some(area_resize_gray(
        &model_luma,
        fw,
        fh,
        tw as usize,
        th as usize,
    ))
}

pub(super) fn style_frames(
    mov: &[u8],
    video: &mut VideoTrack,
    movie_scale: u32,
    (width, height): (u32, u32),
    styles: &StillStyles,
    level: MovieStyleLevel,
    observe: bool,
    still_heic: Option<&[u8]>,
) -> Result<StyleFrames, String> {
    let config = if observe {
        VisionConfig::visible(video, level)?
    } else {
        VisionConfig::default()
    };
    let mut observation = Observation {
        config,
        observations: observe.then(|| Vec::with_capacity(video.durations.len())),
        pixel_count: (width * height) as usize,
        frames: Vec::with_capacity(video.durations.len()),
    };
    let mut end = FrameTime::default();
    let mut error = [0 as c_char; 512];
    let ok = unsafe {
        xdremux_observe_live_style_video(
            mov.as_ptr(),
            mov.len(),
            video.id as i32,
            width,
            height,
            config,
            receive_frame,
            (&mut observation as *mut Observation).cast(),
            &mut end,
            error.as_mut_ptr(),
            error.len(),
        )
    };
    if !ok {
        if crate::progress::is_cancelled() {
            return Err(crate::progress::CANCELLED_MESSAGE.into());
        }
        let message = unsafe { CStr::from_ptr(error.as_ptr()) }.to_string_lossy();
        return Err(format!("Live Photo video decode: {message}"));
    }
    let frames = observation.frames;
    set_presentation_timing(video, movie_scale, &frames, end)?;
    let pts_us = video.presentation_times_us(movie_scale)?;
    if let Some(observations) = observation.observations.as_mut() {
        for (obs, &pts) in observations.iter_mut().zip(&pts_us) {
            obs.presentation_timestamp_us = Some(pts);
            for face in &mut obs.faces {
                face.bbox_xywh = video.coded_face(face.bbox_xywh);
            }
        }
    }

    // Anchor video tone mapping on the paired cover still. When the still
    // supplies a valid cover GTC and linear thumbnail, all frames share the
    // cover curve, key 4 and key `h`, and one constant exposure gain solved at
    // the poster frame. Only the thumbnail log divisor changes so that the
    // consumer's decoded sample (scaled by MOV key `h`) lands in the cover GTC
    // input domain. This avoids per-frame curve refits and keeps playback
    // brightness continuous across the cover point.
    let legacy_exposure = frames
        .iter()
        .flat_map(|(_, rgb)| rgb.iter().copied())
        .fold(1.0f32, f32::max);
    let poster_us = crate::motion_photo_export::apple_still_image_time_us(mov)
        .ok()
        .flatten();
    let poster = video
        .poster_index(movie_scale, &pts_us, poster_us)
        .and_then(|index| frames.get(index));

    let mut cover_thumb_exposure: Option<f32> = None;
    if level >= MovieStyleLevel::Info && styles.h.is_finite() && styles.h > 0.0 {
        if let (Some((_, poster_rgb)), Some(still_heic), Ok(gtc_samples)) = (
            poster,
            still_heic,
            crate::styles_fit::decode_global_tone_curve(&styles.tone_curve),
        ) {
            let h_heic = (styles.h * 4.0) as f32;
            if let Some(cover_luma) =
                cover_model_luma_at_thumb(still_heic, width, height, h_heic, &gtc_samples)
            {
                if let Some(gain) = fit_cover_gain(poster_rgb, &cover_luma, &gtc_samples) {
                    let thumb_exposure = (8.0 * styles.h as f32) / gain;
                    if thumb_exposure.is_finite() && thumb_exposure > 0.0 {
                        cover_thumb_exposure = Some(thumb_exposure);
                    }
                }
            }
        }
    }

    let mut codes = Vec::with_capacity(frames.len());
    let mut properties = Vec::new();
    if let Some(thumb_exposure) = cover_thumb_exposure {
        for (_, rgb) in &frames {
            codes.push(crate::apple_log::thumbnail_codes(rgb, thumb_exposure)?);
        }
        if level >= MovieStyleLevel::Info {
            let payload = smartstyle_info_payload(
                &styles.tone_curve,
                styles.baseline_exposure,
                styles.key5,
                styles.h,
                level >= MovieStyleLevel::Full,
            );
            properties = vec![mebx_sample(&payload); frames.len()];
        }
    } else {
        for (_, rgb) in &frames {
            codes.push(crate::apple_log::thumbnail_codes(rgb, legacy_exposure)?);
            if level >= MovieStyleLevel::Info {
                // Legacy fallback: fit key 3 per frame from the normalized log
                // reference onto the frame's clipped display-linear range.
                let reference: Vec<f32> = rgb.iter().map(|&v| v / legacy_exposure).collect();
                let display: Vec<f32> = rgb.iter().map(|&v| v.min(1.0)).collect();
                let curve = crate::styles_fit::monotonic_global_tone_curve(&reference, &display)?;
                let payload = smartstyle_info_payload(
                    &curve.data,
                    f64::from(legacy_exposure),
                    styles.key5,
                    1.0,
                    level >= MovieStyleLevel::Full,
                );
                properties.push(mebx_sample(&payload));
            }
        }
    }
    let (encoded, depth, matrix) = if hevc::main10_supported(width, height) {
        let frames: Vec<&[u16]> = codes.iter().map(Vec::as_slice).collect();
        (
            hevc::encode_thumbnails_10bit(&frames, width, height, HevcColor::Bt2020LimitedLog),
            10,
            9,
        )
    } else {
        // Use the existing 8-bit encoder's BT.709 matrix where Main10 is unavailable.
        let quantized: Vec<Vec<u8>> = codes
            .iter()
            .map(|frame| {
                frame
                    .iter()
                    .map(|&code| ((u32::from(code) + 128) / 257) as u8)
                    .collect()
            })
            .collect();
        let frames: Vec<&[u8]> = quantized.iter().map(Vec::as_slice).collect();
        (
            hevc::encode_tiles(
                &frames,
                width,
                height,
                3,
                true,
                HevcContent::LinearThumbnail,
            ),
            8,
            1,
        )
    };
    let encoded = encoded.map_err(|e| format!("Live Photo thumbnail encode: {e}"))?;
    let hvcc = encoded
        .streams
        .first()
        .and_then(|stream| {
            hevc::extract_hvcc_config_with_chroma_and_depth(
                stream,
                encoded.chroma_format_idc(),
                depth,
            )
        })
        .ok_or("Live Photo thumbnail hvcC extraction failed")?;
    let thumbnails = TrackSamples::individual(encoded.streams.iter().map(|stream| {
        hevc::hevc_byte_stream_to_length_prefixed(&hevc::drop_parameter_nals(stream))
    }));
    let info = (!properties.is_empty()).then(|| TrackSamples::individual(properties));
    Ok(StyleFrames {
        thumbnails,
        observations: observation.observations.unwrap_or_default(),
        hvcc,
        matrix,
        info,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stub_video(start: u64) -> VideoTrack {
        VideoTrack {
            id: 1,
            matrix: [0u8; 36],
            duration: 900,
            coded_width: 1920,
            coded_height: 1440,
            crop: super::super::DisplayCrop {
                left: 0,
                top: 0,
                width: 1920,
                height: 1440,
            },
            media_timescale: 90_000,
            durations: vec![3_000],
            start,
            first_frame_offset: 0,
        }
    }

    fn frame(value: i64, scale: i32) -> (FrameTime, Vec<f32>) {
        (FrameTime { value, scale }, Vec::new())
    }

    fn valid_gtc_bytes_and_samples() -> (Vec<u8>, Vec<f32>) {
        let mut data = Vec::new();
        data.extend_from_slice(&257u16.to_le_bytes());
        for i in 0..257u32 {
            let srgb = i as f64 / 256.0;
            let word = (srgb * 65_535.0).round() as u16;
            data.extend_from_slice(&word.to_le_bytes());
        }
        let samples = crate::styles_fit::decode_global_tone_curve(&data).unwrap();
        (data, samples)
    }

    #[test]
    fn cover_gain_plan_is_self_consistent_through_apple_log_roundtrip() {
        let (gtc_data, gtc_samples) = valid_gtc_bytes_and_samples();
        let styles = StillStyles {
            tone_curve: gtc_data.clone(),
            baseline_exposure: 4.0,
            key5: 2,
            h: 0.46,
            texture: None,
        };
        // Synthetic 16x16 scene; still scene linear = video linear * 0.58.
        let n = 16 * 16;
        let mut poster_rgb = Vec::with_capacity(n * 3);
        for i in 0..n {
            let v = 0.02 + 0.6 * (i as f32 / n as f32);
            poster_rgb.extend_from_slice(&[v * 1.1, v, v * 0.9]);
        }
        let gain_ref = 0.58f32;
        let cover_model_luma: Vec<f32> = (0..n)
            .map(|i| {
                crate::styles_fit::sample_gtc_linear(&gtc_samples, poster_rgb[3 * i + 1] * gain_ref)
            })
            .collect();
        let gain = fit_cover_gain(&poster_rgb, &cover_model_luma, &gtc_samples).unwrap();
        assert!(
            (gain - gain_ref).abs() < 0.02,
            "gain={gain} expected ~{gain_ref}"
        );

        // Consumer round-trip: thumbnail_codes(rgb, thumb_exposure) -> decode ->
        // multiply by MOV key h scale (styles.h * 8) -> sample GTC.
        let thumb_exposure = (8.0 * styles.h as f32) / gain;
        let codes = crate::apple_log::thumbnail_codes(&poster_rgb, thumb_exposure).unwrap();
        let mut rendered_sum = 0.0f64;
        for i in 0..n {
            let mut luma = 0.0f64;
            for (ch, w) in [(0usize, 0.2126f64), (1, 0.7152), (2, 0.0722)] {
                let ld = crate::apple_log::decode(f64::from(codes[3 * i + ch]) / 65_535.0);
                let x = (ld * styles.h * 8.0) as f32;
                luma += w * f64::from(crate::styles_fit::sample_gtc_linear(&gtc_samples, x));
            }
            rendered_sum += luma;
        }
        let rendered_mean = rendered_sum / n as f64;
        let target_mean = cover_model_luma.iter().map(|&v| f64::from(v)).sum::<f64>() / n as f64;
        assert!(
            (rendered_mean / target_mean - 1.0).abs() < 0.02,
            "rendered_mean={rendered_mean} target={target_mean}"
        );
    }

    #[test]
    fn cover_gain_is_constant_for_scene_with_local_specular_flash() {
        let (gtc_data, gtc_samples) = valid_gtc_bytes_and_samples();
        let styles = StillStyles {
            tone_curve: gtc_data,
            baseline_exposure: 4.0,
            key5: 2,
            h: 0.5,
            texture: None,
        };
        let n = 32 * 32;
        let mut base_rgb = Vec::with_capacity(n * 3);
        for i in 0..n {
            let v = 0.5 + 0.5 * ((i % 32) as f32 / 32.0);
            base_rgb.extend_from_slice(&[v, v, v]);
        }
        let cover_model_luma: Vec<f32> = (0..n)
            .map(|i| crate::styles_fit::sample_gtc_linear(&gtc_samples, base_rgb[3 * i] * 0.8))
            .collect();
        let gain = fit_cover_gain(&base_rgb, &cover_model_luma, &gtc_samples).unwrap();
        // Inject a small specular highlight into a neighboring frame; cover curve
        // and gain stay fixed, so mean brightness moves smoothly with real input.
        let mut flash_rgb = base_rgb.clone();
        for i in (0..n).step_by(200) {
            flash_rgb[3 * i] = 2.5;
            flash_rgb[3 * i + 1] = 2.5;
            flash_rgb[3 * i + 2] = 2.5;
        }
        let thumb_exposure = (8.0 * styles.h as f32) / gain;
        let render_mean = |rgb: &[f32]| -> f64 {
            let codes = crate::apple_log::thumbnail_codes(rgb, thumb_exposure).unwrap();
            let mut s = 0.0;
            for i in 0..n {
                let l = crate::apple_log::decode(f64::from(codes[3 * i]) / 65_535.0);
                s += f64::from(crate::styles_fit::sample_gtc_linear(
                    &gtc_samples,
                    (l * styles.h * 8.0) as f32,
                ));
            }
            s / n as f64
        };
        let m0 = render_mean(&base_rgb);
        let m1 = render_mean(&flash_rgb);
        assert!(m0 > 0.0 && m1 > m0);
        assert!(
            m1 / m0 < 1.05,
            "local flash must not pump whole-frame exposure: {m0} -> {m1}"
        );
    }

    #[test]
    fn presentation_timing_preserves_bframe_offset_and_leading_edit() {
        // Leading empty edit = 100/600s (= 15000/90000s); first frame at 18000/90000s -> ctts 3000.
        let mut video = stub_video(100);
        let frames = [
            frame(18_000, 90_000),
            frame(21_000, 90_000),
            frame(24_000, 90_000),
        ];
        set_presentation_timing(
            &mut video,
            600,
            &frames,
            FrameTime {
                value: 27_000,
                scale: 90_000,
            },
        )
        .unwrap();
        assert_eq!(video.media_timescale, 90_000);
        assert_eq!(video.first_frame_offset, 3_000);
        assert_eq!(video.durations, vec![3_000, 3_000, 3_000]);
    }

    #[test]
    fn presentation_timing_skips_unrelated_movie_scale_when_no_leading_edit() {
        // Nanosecond frame clock + coprime movie_scale must not overflow u32 when video.start == 0.
        let mut video = stub_video(0);
        let frames = [
            frame(33_333_333, 1_000_000_000),
            frame(66_666_667, 1_000_000_000),
        ];
        set_presentation_timing(
            &mut video,
            44_100,
            &frames,
            FrameTime {
                value: 100_000_000,
                scale: 1_000_000_000,
            },
        )
        .unwrap();
        assert_eq!(video.media_timescale, 1_000_000_000);
        assert_eq!(video.first_frame_offset, 33_333_333);
        assert_eq!(video.durations, vec![33_333_334, 33_333_333]);
    }

    #[test]
    fn presentation_timing_rejects_non_monotonic_or_invalid_clocks() {
        let mut video = stub_video(0);
        assert!(set_presentation_timing(
            &mut video,
            600,
            &[frame(100, 1000), frame(100, 1000)],
            FrameTime {
                value: 200,
                scale: 1000
            },
        )
        .is_err());
        assert!(set_presentation_timing(
            &mut video,
            600,
            &[frame(100, 1000)],
            FrameTime {
                value: 100,
                scale: 1000
            },
        )
        .is_err());
        assert!(set_presentation_timing(
            &mut video,
            600,
            &[],
            FrameTime {
                value: 100,
                scale: 1000
            },
        )
        .is_err());
    }
}
