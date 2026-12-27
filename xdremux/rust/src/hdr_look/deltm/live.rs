// SPDX-License-Identifier: GPL-3.0-only
// Adapted from 21Z121Z1/XDRemux (634f1066), xdremux-runtime/src/hdr_look/live.rs.
//! Fit curves at real thumbnail timestamps. Encode every primary frame on
//! the original timeline, including variable-rate and reordered samples.
use super::render::ThumbnailEncoding;
use super::video::{
    decode_live_thumbnail, register_video_luma, GlobalMotion, LiveCurveSequence, LiveFrameCurves,
    LiveKeyframe, NativeLookAnchor,
};
use super::{positive_luminance, sample_bilinear, AreaReduction, LinearPixel, Result};
use crate::apple_texture::{run_adapter_request, WorkDir, TEXTURE_ADAPTER_SCHEMA_VERSION};
use crate::hdr_look::movie::{replace_live_hdr_primary, LiveHdrPrimary};
use crate::hdr_look::{adapter, io, resources::Styles, SourceMovie};
use crate::progress::check_cancelled;
use serde::Deserialize;
use serde_json::{json, Value};
use std::fs;
use std::path::Path;

type Size = (usize, usize);
type Luma = Vec<[f32; 1]>;

#[derive(Clone, Copy, Deserialize)]
struct Time {
    value: i64,
    scale: u32,
}

impl Time {
    fn ticks(self, scale: u32) -> Result<i64> {
        let value = i128::from(self.value) * i128::from(scale);
        let denominator = i128::from(self.scale);
        if denominator == 0 || value % denominator != 0 {
            return Err("native frame timestamp is not integral in source ticks".to_string());
        }
        i64::try_from(value / denominator).map_err(|_| "native timestamp overflow".to_string())
    }

    fn seconds(self) -> Result<f64> {
        if self.scale == 0 {
            return Err("native timestamp has zero timescale".to_string());
        }
        Ok(self.value as f64 / f64::from(self.scale))
    }
}

#[derive(Deserialize)]
struct Frame {
    pts: Time,
    key4: f64,
    h: f64,
}

#[derive(Deserialize)]
struct Thumbnail {
    pts: Time,
    width: usize,
    height: usize,
}

#[derive(Deserialize)]
struct Collection {
    track_id: u32,
    width: usize,
    height: usize,
    frames: Vec<Frame>,
    end: Time,
    still_time: Time,
    thumbnails: Vec<Thumbnail>,
    bypassed: bool,
    reversed: bool,
    clean: [f64; 4],
}

#[derive(Deserialize)]
struct StillObservation {
    thumbnail: Geometry,
    linear_thumbnail_encoding: ThumbnailEncoding,
}

#[derive(Deserialize)]
struct Geometry {
    width: usize,
    height: usize,
}

fn read_pixels<const N: usize>(
    path: &Path,
    size: Size,
    decode: impl Fn([u8; N]) -> f32,
) -> Result<Vec<LinearPixel>> {
    let data = fs::read(path).map_err(io)?;
    let count = size
        .0
        .checked_mul(size.1)
        .filter(|&n| n > 0)
        .ok_or_else(|| "invalid native video raster size".to_string())?;
    if count.checked_mul(4 * N) != Some(data.len()) {
        return Err(format!(
            "incomplete decoded video raster {}",
            path.display()
        ));
    }
    data.chunks_exact(4 * N)
        .map(|pixel| {
            let pixel = std::array::from_fn(|channel| {
                decode(pixel[channel * N..(channel + 1) * N].try_into().unwrap())
            });
            if pixel.iter().all(|x| x.is_finite()) {
                Ok(pixel)
            } else {
                Err("non-finite decoded video sample".to_string())
            }
        })
        .collect()
}

fn half_pixels(path: &Path, size: Size) -> Result<Vec<LinearPixel>> {
    read_pixels(path, size, |bits| {
        crate::styles_fit::f16_to_f32(u16::from_le_bytes(bits))
    })
}

fn float_pixels(path: &Path, size: Size) -> Result<Vec<LinearPixel>> {
    read_pixels(path, size, f32::from_le_bytes)
}

fn reduce_luma(pixels: &[LinearPixel], source: Size, target: Size) -> Result<Luma> {
    let mut reducer = AreaReduction::<1>::new(source, target)?;
    let mut row = vec![[0.]; source.0];
    for pixels in pixels.chunks_exact(source.0) {
        for (out, pixel) in row.iter_mut().zip(pixels) {
            *out = [positive_luminance(pixel)];
        }
        reducer.push_row(&row)?;
    }
    reducer.finish()
}

fn fit_size(size: Size) -> Size {
    if size.0 >= size.1 {
        (size.0.min(192), (size.1 * size.0.min(192) / size.0).max(32))
    } else {
        ((size.0 * size.1.min(192) / size.1).max(32), size.1.min(192))
    }
}

fn frame_path(dir: &Path, role: &str, index: usize) -> std::path::PathBuf {
    dir.join(format!("{role}-{index}.f16"))
}

fn scalar_at(values: &[[f32; 1]], size: Size, x: f64, y: f64) -> f32 {
    sample_bilinear(
        values,
        size,
        x * size.0 as f64 - 0.5,
        y * size.1 as f64 - 0.5,
    )[0]
}

fn center(index: usize, size: Size) -> (f64, f64) {
    (
        ((index % size.0) as f64 + 0.5) / size.0 as f64,
        ((index / size.0) as f64 + 0.5) / size.1 as f64,
    )
}

struct StillAlignment {
    transform: GlobalMotion,
    correlation: f64,
    /// The still's published SDR luminance. Co-located with `hdr` so a pair
    /// yields the still's own gain at that object point.
    sdr: Luma,
    hdr: Luma,
    hdr_size: Size,
    headroom: f32,
    thumbnail: Option<StillObservation>,
}

fn align_still(
    adapter: &Path,
    dir: &Path,
    video_y: &[[f32; 1]],
    motion_size: Size,
    read_size: Size,
    gap: Option<&Styles>,
) -> Result<StillAlignment> {
    if let Some(styles) = gap {
        fs::write(dir.join("styles.plist"), &styles.metadata).map_err(io)?;
        fs::write(dir.join("linear.heic"), &styles.linear).map_err(io)?;
    }
    let response = run_adapter_request(
        adapter,
        &json!({
            "schema_version": TEXTURE_ADAPTER_SCHEMA_VERSION, "operation":"hdr-look-anchor",
            "input_path":dir.join("hdr.heic"), "output_path":dir, "width":read_size.0, "height":read_size.1
        }),
        "HDR Look cover registration",
    )?;
    let headroom = response["hdr_content_headroom"]
        .as_f64()
        .filter(|v| *v > 1.)
        .ok_or_else(|| "the paired still does not expose native HDR headroom".to_string())?
        as f32;
    let read = |role: &str| -> Result<Vec<LinearPixel>> {
        let path = dir.join(role);
        let values = float_pixels(&path, read_size)?;
        fs::remove_file(path).map_err(io)?;
        Ok(values)
    };
    let published_sdr = read("published_sdr.f32")?;
    let still_y = reduce_luma(&published_sdr, read_size, motion_size)?;
    let sdr = published_sdr
        .iter()
        .map(|pixel| [positive_luminance(pixel)])
        .collect::<Luma>();
    drop(published_sdr);
    let hdr = read("published_hdr.f32")?
        .iter()
        .map(|pixel| [positive_luminance(pixel)])
        .collect::<Luma>();
    let fit = register_video_luma(&still_y, video_y, motion_size)?;
    Ok(StillAlignment {
        transform: fit.transform,
        correlation: fit.correlation,
        sdr,
        hdr,
        hdr_size: read_size,
        headroom,
        thumbnail: if gap.is_some() {
            Some(serde_json::from_value(response).map_err(|e| format!("still thumbnail: {e}"))?)
        } else {
            None
        },
    })
}

fn check_collection(collection: &Collection, primary: &LiveHdrPrimary, de_ltm: bool) -> Result<()> {
    if collection.track_id != primary.track_id
        || collection.width != usize::from(primary.width)
        || collection.height != usize::from(primary.height)
        || collection.frames.len() != primary.presentation_ticks.len()
        || collection.end.ticks(primary.movie_timescale)?
            != i64::try_from(primary.movie_duration)
                .map_err(|_| "source movie duration exceeds native timestamps".to_string())?
        || collection.reversed != (de_ltm && !collection.bypassed)
    {
        return Err(
            "native decoder disagrees with source primary track geometry, timing or style state"
                .to_string(),
        );
    }
    for (frame, tick) in collection.frames.iter().zip(&primary.presentation_ticks) {
        if frame.pts.ticks(primary.media_timescale)? != *tick
            || !frame.key4.is_finite()
            || frame.key4 <= 0.
            || !frame.h.is_finite()
            || frame.h <= 0.
        {
            return Err("invalid exact primary PTS or smartstyle-info exposure".to_string());
        }
    }
    Ok(())
}

fn native_anchor(
    frame: &LiveFrameCurves<'_>,
    source: &[LinearPixel],
    size: Size,
    clean: [f64; 4],
    still: &StillAlignment,
) -> Result<NativeLookAnchor> {
    if still.correlation < 0.5 {
        return Err(format!(
            "cannot register the native HDR still to video (correlation {:.3})",
            still.correlation
        ));
    }
    let [x0, y0, w, h] = clean;
    let (fw, fh) = (size.0 as f64, size.1 as f64);
    // Use co-located coded-canvas pixels inside the clean aperture. Each pair
    // is the video's physical scene luminance at a pixel and the gain the
    // still applies at the same object point. A sparse thumbnail would miss
    // narrow speculars; a global SDR highlight gate would confuse a sunlit
    // diffuse surface with one.
    let observations = source.iter().enumerate().filter_map(|(i, sdr)| {
        let luma = positive_luminance(sdr);
        if luma < 0.25 {
            return None;
        }
        let (x, y) = center(i, size);
        if x * fw < x0 + 8. || x * fw >= x0 + w - 8. || y * fh < y0 + 8. || y * fh >= y0 + h - 8. {
            return None;
        }
        let (sx, sy) = still.transform.apply(x, y);
        if !(0. ..=1.).contains(&sx) || !(0. ..=1.).contains(&sy) {
            return None;
        }
        let still_sdr = scalar_at(&still.sdr, still.hdr_size, sx, sy);
        if still_sdr < 0.05 {
            return None;
        }
        let peak = sdr[0].max(sdr[1]).max(sdr[2]);
        let scene_y = frame.scene_y(luma, peak, x, y);
        // The still never darkens a diffuse surface; a ratio below one is
        // registration residue and would fit a negative gain.
        let still_gain = (scalar_at(&still.hdr, still.hdr_size, sx, sy) / still_sdr).max(1.0);
        Some((scene_y, still_gain))
    });
    NativeLookAnchor::fit(observations, still.headroom)
}

fn render_frame(
    path: &Path,
    frame: &LiveFrameCurves<'_>,
    styled: &[LinearPixel],
    color: &[LinearPixel],
    size: Size,
    calibration: Option<&NativeLookAnchor>,
) -> Result<()> {
    let mut output = vec![0u8; color.len() * 8];
    let workers = std::thread::available_parallelism()
        .map_or(1, usize::from)
        .min(8);
    let stripe = size.1.div_ceil(workers) * size.0;
    std::thread::scope(|scope| {
        for (part, buffer) in output.chunks_mut(stripe * 8).enumerate() {
            let start = part * stripe;
            scope.spawn(move || {
                for (i, pixel) in buffer.as_chunks_mut::<8>().0.iter_mut().enumerate() {
                    let index = start + i;
                    let (x, y) = center(index, size);
                    let hdr = frame.render(&color[index], &styled[index], x, y, calibration);
                    for (channel, bytes) in hdr.into_iter().zip(pixel.as_chunks_mut::<2>().0) {
                        bytes.copy_from_slice(
                            &crate::linear_thumbnail::f32_to_f16(channel).to_le_bytes(),
                        );
                    }
                }
            });
        }
    });
    fs::write(path, output).map_err(io)
}

pub(in crate::hdr_look) fn render_live(
    source: &SourceMovie,
    still: &[u8],
    styles: Option<&Styles>,
    de_ltm: bool,
) -> Result<(Vec<u8>, Value)> {
    let adapter = adapter()?;
    let work = WorkDir::new("hdr_live")?;
    let dir = work.path();
    let movie = dir.join("original.mov");
    fs::write(&movie, &source.bytes).map_err(io)?;
    let primary = &source.primary;
    let size = (usize::from(primary.width), usize::from(primary.height));
    let facts = run_adapter_request(
        &adapter,
        &json!({
            "schema_version":TEXTURE_ADAPTER_SCHEMA_VERSION, "operation":"hdr-look-video",
            "input_path":movie, "output_path":dir, "unstyled":de_ltm
        }),
        "HDR Look video decode",
    )?;
    let collection: Collection =
        serde_json::from_value(facts).map_err(|e| format!("video observations: {e}"))?;
    check_collection(&collection, primary, de_ltm)?;
    let still_time = collection.still_time.seconds()?;
    if (still_time * 1_000_000.).round() as i64 != source.still_time_us {
        return Err("Apple and MOV readers disagree on the still-image-time".into());
    }
    let times = collection
        .frames
        .iter()
        .map(|f| f.pts.seconds())
        .collect::<Result<Vec<_>>>()?;
    let nearest = times
        .iter()
        .enumerate()
        .min_by(|(_, a), (_, b)| (*a - still_time).abs().total_cmp(&(*b - still_time).abs()))
        .ok_or("missing primary video samples")?
        .0;
    let mut exact = Vec::new();
    let thumb_size = collection
        .thumbnails
        .first()
        .map(|t| (t.width, t.height))
        .ok_or_else(|| "missing video LinearThumbnail observations".to_string())?;
    for thumbnail in &collection.thumbnails {
        if (thumbnail.width, thumbnail.height) != thumb_size {
            return Err("video LinearThumbnail geometry changes within the clip".to_string());
        }
        let tick = thumbnail.pts.ticks(primary.media_timescale)?;
        let index = primary
            .presentation_ticks
            .binary_search(&tick)
            .map_err(|_| "video LinearThumbnail has no exact primary frame PTS".to_string())?;
        if exact.last().is_some_and(|&previous| previous >= index) {
            return Err("duplicate or unordered video LinearThumbnail PTS".to_string());
        }
        exact.push(index);
    }
    let mut spans = exact
        .windows(2)
        .map(|key| times[key[1]] - times[key[0]])
        .collect::<Vec<_>>();
    spans.sort_unstable_by(f64::total_cmp);
    let median = *spans
        .get(spans.len() / 2)
        .ok_or_else(|| "too few exact video LinearThumbnails".to_string())?;
    let gap_limit = (2.5 * median).max(0.14);
    let still_gap = exact.windows(2).find_map(|pair| {
        let a = times[pair[0]];
        let b = times[pair[1]];
        (a < still_time && still_time < b && b - a > gap_limit).then_some(b - a)
    });

    let gap = if still_gap.is_some() {
        Some(styles.ok_or("long Live Photo gap requires the still LinearThumbnail")?)
    } else {
        None
    };
    let still_key4 = styles.and_then(|s| s.exposure);
    let analysis_size = fit_size(size);
    let color_role = if collection.reversed {
        "unstyled"
    } else {
        "sdr"
    };
    let mut origin = vec![GlobalMotion::IDENTITY];
    let mut previous: Option<Luma> = None;
    let mut worst_motion = 1.0_f64;
    let mut keys = Vec::new();
    let mut still_alignment = None;
    let mut still_base = None;
    let mut thumb_index = 0;
    for (index, frame) in collection.frames.iter().enumerate() {
        check_cancelled()?;
        let color = half_pixels(&frame_path(dir, color_role, index), size)?;
        let guide = reduce_luma(&color, size, analysis_size)?;
        if let Some(previous) = &previous {
            let estimate = register_video_luma(previous, &guide, analysis_size)?;
            worst_motion = worst_motion.min(estimate.correlation);
            origin.push(estimate.transform.then(*origin.last().unwrap()));
        }
        if exact.get(thumb_index) == Some(&index) {
            let path = dir.join(format!("thumbnail-{thumb_index}.f32"));
            let codes = float_pixels(&path, thumb_size)?;
            fs::remove_file(path).map_err(io)?;
            let scene = decode_live_thumbnail(&codes, still_key4.unwrap_or(frame.key4), frame.h)?;
            let base = reduce_luma(&color, size, thumb_size)?;
            keys.push(LiveKeyframe::fit(
                index,
                times[index],
                &base,
                scene,
                thumb_size,
            )?);
            thumb_index += 1;
        }
        if index == nearest && (still_gap.is_some() || !de_ltm) {
            let styled_guide = if collection.reversed {
                let styled = half_pixels(&frame_path(dir, "sdr", index), size)?;
                reduce_luma(&styled, size, analysis_size)?
            } else {
                guide.clone()
            };
            let read_size = if !de_ltm { size } else { analysis_size };
            fs::write(dir.join("hdr.heic"), still).map_err(io)?;
            let alignment =
                align_still(&adapter, dir, &styled_guide, analysis_size, read_size, gap)?;
            still_alignment = Some(alignment);
            if still_gap.is_some() {
                still_base = Some(reduce_luma(&color, size, thumb_size)?);
            }
        }
        previous = Some(guide);
    }
    if let Some(base) = still_base {
        let alignment = still_alignment.as_ref().unwrap();
        if alignment.correlation < 0.85 {
            return Err(format!("cannot register the still LinearThumbnail across the video gap (correlation {:.3})", alignment.correlation));
        }
        let still = alignment
            .thumbnail
            .as_ref()
            .ok_or("missing the still LinearThumbnail for the video gap")?;
        let still_size = (still.thumbnail.width, still.thumbnail.height);
        let path = dir.join("thumbnail_codes.f32");
        let scene = still
            .linear_thumbnail_encoding
            .decode(&float_pixels(&path, still_size)?)?
            .iter()
            .map(|p| [positive_luminance(p)])
            .collect::<Luma>();
        fs::remove_file(path).map_err(io)?;
        let scene = (0..thumb_size.0 * thumb_size.1)
            .map(|index| {
                let (x, y) = center(index, thumb_size);
                let (sx, sy) = alignment.transform.apply(x, y);
                if (0. ..=1.).contains(&sx) && (0. ..=1.).contains(&sy) {
                    [scalar_at(&scene, still_size, sx, sy)]
                } else {
                    [0.]
                }
            })
            .collect();
        let position = keys.partition_point(|key| key.pts_seconds < still_time);
        keys.insert(
            position,
            LiveKeyframe::fit(nearest, still_time, &base, scene, thumb_size)?,
        );
    }
    let sequence = LiveCurveSequence::new(keys, origin, thumb_size)?;
    let calibration = if !de_ltm {
        let sdr = half_pixels(&frame_path(dir, "sdr", nearest), size)?;
        Some(native_anchor(
            &sequence.frame(nearest, times[nearest])?,
            &sdr,
            size,
            collection.clean,
            still_alignment.as_ref().unwrap(),
        )?)
    } else {
        None
    };
    for (index, &time) in times.iter().enumerate() {
        check_cancelled()?;
        let curves = sequence.frame(index, time)?;
        let sdr_path = frame_path(dir, "sdr", index);
        let sdr = half_pixels(&sdr_path, size)?;
        let color_path = frame_path(dir, color_role, index);
        let neutral = if collection.reversed {
            Some(half_pixels(&color_path, size)?)
        } else {
            None
        };
        render_frame(
            &frame_path(dir, "hdr", index),
            &curves,
            &sdr,
            neutral.as_deref().unwrap_or(&sdr),
            size,
            calibration.as_ref(),
        )?;
        fs::remove_file(sdr_path).map_err(io)?;
        if collection.reversed {
            fs::remove_file(color_path).map_err(io)?;
        }
    }
    // Keep detail through the Main 10 re-encode, including B-frame reordering.
    let target_bps = (primary.bits_per_second.saturating_mul(11).saturating_add(2) / 5)
        .clamp(28_000_000, 60_000_000);
    let manifest = dir.join("encode.json");
    fs::write(&manifest, json!({
        "width": primary.width, "height":primary.height, "media_timescale":primary.media_timescale,
        "movie_timescale":primary.movie_timescale, "presentation_ticks":primary.presentation_ticks,
        "movie_duration":primary.movie_duration, "target_bps":target_bps
    }).to_string()).map_err(io)?;
    let donor = dir.join("encoded.mov");
    run_adapter_request(
        &adapter,
        &json!({
            "schema_version": TEXTURE_ADAPTER_SCHEMA_VERSION, "operation":"hdr-look-hlg",
            "input_path":manifest, "output_path":donor
        }),
        "HDR Look HLG encode",
    )?;
    let donor = fs::read(donor).map_err(io)?;
    let (output, result) = replace_live_hdr_primary(&source.bytes, &donor)?;
    let receipt = json!({
        "codec": "hevc-main10", "color_primaries": "bt2020", "transfer": "hlg",
        "width": primary.width, "height": primary.height,
        "frames": times.len(), "thumbnail_keyframes": exact.len(),
        "still_anchor_frame": nearest, "still_time_us": source.still_time_us,
        "media_timescale": primary.media_timescale, "movie_timescale": primary.movie_timescale,
        "movie_duration": primary.movie_duration, "still_board_inserted": still_gap.is_some(),
        "still_gap_seconds": still_gap, "minimum_motion_correlation": worst_motion,
        "still_registration_correlation": still_alignment.map(|a| a.correlation),
        "still_gain_calibrated": calibration.as_ref().map(|anchor| anchor.supported),
        "native_reversal": collection.reversed, "style_bypassed": collection.bypassed,
        "source_bps": primary.bits_per_second, "target_bps": target_bps,
        "encoded_bps": result.bits_per_second
    });
    Ok((output, receipt))
}
