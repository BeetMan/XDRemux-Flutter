// SPDX-License-Identifier: GPL-3.0-only
// Adapted from 21Z121Z1/XDRemux (634f1066), crates/xdremux-hdr/src/de_ltm.
use std::fs::File;
use std::io::{BufReader, Read, Seek};
use std::path::Path;

use serde::Deserialize;

use super::*;
use crate::linear_thumbnail::fitted_even_dimensions;
fn io(error: std::io::Error) -> String {
    format!("De-LTM raster: {error}")
}
#[derive(Deserialize)]
struct NativeObservations {
    unstyled: Geometry,
    sdr: Geometry,
    thumbnail: Geometry,
    source_hdr: SourceHdrObservation,
    linear_thumbnail_encoding: ThumbnailEncoding,
}

#[derive(Deserialize)]
struct SourceHdrObservation {
    content_headroom: f64,
    raster: Option<Geometry>,
}

#[derive(Deserialize)]
struct Geometry {
    width: usize,
    height: usize,
}

impl Geometry {
    fn size(&self) -> (usize, usize) {
        (self.width, self.height)
    }
}

#[derive(Deserialize)]
pub(super) struct ThumbnailEncoding {
    #[serde(rename = "Gain")]
    gain: f32,
    #[serde(rename = "OriginalRangeMin")]
    minimum: f32,
    #[serde(rename = "OriginalRangeMax")]
    maximum: f32,
    #[serde(rename = "4")]
    exposure: f64,
    h: f64,
}

impl ThumbnailEncoding {
    pub(super) fn decode(&self, codes: &[LinearPixel]) -> Result<Vec<LinearPixel>> {
        decode_deltm_thumbnail(
            codes,
            LinearThumbnailEncoding {
                gain: self.gain,
                minimum: self.minimum,
                maximum: self.maximum,
            },
            self.exposure,
            self.h,
        )
    }
}

/// Read full-resolution observations by row. Keep only thumbnail-sized
/// observations and half-resolution gain cells resident between passes.
pub(in crate::hdr_look) fn render(
    dir: &Path,
    size: (usize, usize),
    stored_thumb: (usize, usize),
    response: serde_json::Value,
) -> Result<RgbGainMap> {
    let observations: NativeObservations =
        serde_json::from_value(response).map_err(|e| format!("De-LTM observations: {e}"))?;
    if observations.unstyled.size() != size || observations.sdr.size() != size {
        return Err(
            "native SDR and unstyled rasters must match the full coded primary".to_string(),
        );
    }
    let thumb_size = observations.thumbnail.size();
    if thumb_size != stored_thumb {
        return Err(
            "decoded LinearThumbnail dimensions disagree with the coded thumbnail".to_string(),
        );
    }

    let (w, h) = size;
    let mut sdr = Rows::open(&dir.join("original_sdr.f32"), size)?;
    let mut unstyled = Rows::open(&dir.join("unstyled.f32"), size)?;
    let mut source_hdr = if observations.source_hdr.content_headroom > 1. {
        let raster = observations
            .source_hdr
            .raster
            .ok_or_else(|| "missing native source HDR raster".to_string())?;
        if raster.size() != size {
            return Err("native source HDR raster must match the full coded primary".to_string());
        }
        Some(Rows::open(&dir.join("original_hdr.f32"), size)?)
    } else {
        None
    };
    let mut analysis = AreaReduction::<4>::new(size, thumb_size)?;
    let mut guide = source_hdr
        .is_some()
        .then(|| AreaReduction::<1>::new(size, thumb_size))
        .transpose()?;
    let mut guide_row = vec![[0.]; w];
    for _ in 0..h {
        crate::progress::check_cancelled()?;
        let u = unstyled.read()?;
        analysis.push_row(u)?;
        if let (Some(source_hdr), Some(guide)) = (&mut source_hdr, &mut guide) {
            let s = sdr.read()?;
            let hdr = source_hdr.read()?;
            for (x, [y]) in guide_row.iter_mut().enumerate() {
                *y = camera_guided_luminance(&u[x], &s[x], &hdr[x]);
            }
            guide.push_row(&guide_row)?;
        }
    }
    let base = analysis.finish()?;

    let thumb = {
        let mut rows = Rows::open(&dir.join("thumbnail_codes.f32"), thumb_size)?;
        let mut codes = Vec::with_capacity(thumb_size.0 * thumb_size.1);
        for _ in 0..thumb_size.1 {
            codes.extend_from_slice(rows.read()?);
        }
        let m = observations.linear_thumbnail_encoding;
        let thumbnail = m.decode(&codes)?;
        Thumb {
            pixels: thumbnail,
            ceiling: m.maximum * (m.exposure * m.h) as f32,
        }
    };

    let base_y: Vec<_> = base.iter().map(positive_luminance).collect();
    let thumb_y: Vec<_> = thumb.pixels.iter().map(positive_luminance).collect();
    let (dx, dy) = register_thumbnail(&base_y, &thumb_y, thumb_size)?;
    let aligned: Vec<_> = (0..thumb.pixels.len())
        .map(|i| {
            let (x, y) = ((i % thumb_size.0) as f64, (i / thumb_size.0) as f64);
            sample_bilinear(&thumb.pixels, thumb_size, x + dx, y + dy)
        })
        .collect();
    let target_y: Vec<_> = aligned.iter().map(positive_luminance).collect();
    let weights = thumbnail_fit_weights(&target_y, thumb_size)?;
    let log_y = |y: f32| y.max(1e-5).log2();
    let input_ev: Vec<_> = if let Some(guide) = guide {
        guide.finish()?.into_iter().map(|[y]| log_y(y)).collect()
    } else {
        base_y.iter().copied().map(log_y).collect()
    };
    let board = fit_monotone_local_grid_weighted(
        &input_ev,
        &target_y.iter().copied().map(log_y).collect::<Vec<_>>(),
        &weights,
        thumb_size,
    )?;
    let clip_detail = thumb.clipped_detail(&base, &aligned);
    let shoulder = Bt2100Shoulder::new(STILL_OOTF_GAMMA)?;
    let threshold = STILL_CLIPPED_CORE_THRESHOLD;
    let edge = (w.max(h) / 2) as u32;
    let (gain_w, gain_h) = fitted_even_dimensions(w as u32, h as u32, edge & !1)?;
    let gain_size = (gain_w as usize, gain_h as usize);
    let mut reduce = AreaReduction::<6>::new(size, gain_size)?;
    let (gain_w, gain_h) = gain_size;
    let mut base_peaks = vec![[0.0_f32; 3]; gain_w * gain_h];
    let gain_columns: Vec<_> = (0..w).map(|x| x * gain_w / w).collect();

    unstyled.rewind()?;
    if let Some(source_hdr) = &mut source_hdr {
        sdr.rewind()?;
        source_hdr.rewind()?;
    }
    let mut row = vec![[0.; 6]; w];
    for y in 0..h {
        crate::progress::check_cancelled()?;
        let fy = (y as f64 + 0.5) / h as f64;
        let s = sdr.read()?;
        let u = unstyled.read()?;
        let hdr = source_hdr.as_mut().map(Rows::read).transpose()?;
        let gain_row_start = (y * gain_h / h) * gain_w;
        let peak_row = &mut base_peaks[gain_row_start..gain_row_start + gain_w];
        for (x, dst) in row.iter_mut().enumerate() {
            for (channel, value) in peak_row[gain_columns[x]].iter_mut().zip(s[x]) {
                *channel = channel.max(value);
            }
            let fx = (x as f64 + 0.5) / w as f64;
            let max = s[x][0].max(s[x][1]).max(s[x][2]);
            let curve_input = match hdr {
                Some(hdr) => camera_guided_luminance(&u[x], &s[x], &hdr[x]),
                None => positive_luminance(&u[x]),
            };
            let mut scene = eval_luma_grid_y(&board, curve_input, fx, fy);
            let chroma = if max > threshold {
                let sx = fx * thumb_size.0 as f64 - 0.5 + dx;
                let sy = fy * thumb_size.1 as f64 - 0.5 + dy;
                let [y, a, b, trust] = sample_bilinear(&clip_detail, thumb_size, sx, sy);
                scene = recover_clipped_highlight_core(scene, y, max, threshold);
                Some([a, b, trust])
            } else {
                None
            };
            let target = render_deltm_color(
                [u[x][0], u[x][1], u[x][2]],
                shoulder.map_luminance(scene),
                max,
                threshold,
                chroma,
            );
            *dst = [s[x][0], s[x][1], s[x][2], target[0], target[1], target[2]];
        }
        reduce.push_row(&row)?;
    }
    encode_gains(&reduce.finish()?, &base_peaks, gain_size)
}

struct Thumb {
    pixels: Vec<LinearPixel>,
    ceiling: f32,
}

fn max_channel(pixel: &LinearPixel) -> f32 {
    pixel[0].max(pixel[1]).max(pixel[2])
}

impl Thumb {
    fn clipped_detail(&self, base: &[LinearPixel], aligned: &[LinearPixel]) -> Vec<[f32; 4]> {
        // Align the thumbnail's two color ratios using unclipped native
        // observations. The resulting chroma is only used in clipped cores.
        let mut red = Vec::new();
        let mut blue = Vec::new();
        let mut chroma = Vec::new();
        for (u, t) in base.iter().zip(aligned).step_by(4) {
            let [r, g, b, _] = *u;
            let [l, a, z] = p3_to_oklab([r, g, b]);
            chroma.push(a.hypot(z) / l.max(1e-4));
            if [r, g, b].into_iter().all(|v| (0.05..0.85).contains(&v))
                && t[..3].iter().all(|&v| v > 1e-4)
                && max_channel(t) < 0.85 * self.ceiling
            {
                red.push(((r / g) / (t[0] / t[1])).log2());
                blue.push(((b / g) / (t[2] / t[1])).log2());
            }
        }
        let median_gain = |v: &mut Vec<f32>| {
            let mid = v.len() / 2;
            if v.is_empty() {
                1.
            } else {
                v.select_nth_unstable_by(mid, f32::total_cmp)
                    .1
                    .exp2()
                    .clamp(0.5, 2.)
            }
        };
        let (r, b) = (median_gain(&mut red), median_gain(&mut blue));
        let p95 = chroma.len() * 95 / 100;
        let p95 = *chroma.select_nth_unstable_by(p95, f32::total_cmp).1;
        let t = ((p95 - 0.015) / 0.025).clamp(0., 1.);
        let color_confidence = t * t * (3. - 2. * t);
        self.pixels
            .iter()
            .map(|pixel| {
                let [l, a, z] = p3_to_oklab([r * pixel[0], pixel[1], b * pixel[2]]);
                let confidence = if max_channel(pixel) < 0.94 * self.ceiling {
                    color_confidence
                } else {
                    0.
                };
                [
                    positive_luminance(pixel),
                    a / l.max(1e-4),
                    z / l.max(1e-4),
                    confidence,
                ]
            })
            .collect()
    }
}

struct Rows {
    file: BufReader<File>,
    bytes: Vec<u8>,
    pixels: Vec<LinearPixel>,
}

impl Rows {
    fn open(path: &Path, (w, h): (usize, usize)) -> Result<Self> {
        let file = File::open(path).map_err(io)?;
        let len = w
            .checked_mul(h)
            .and_then(|n| n.checked_mul(16))
            .ok_or_else(|| "native RGBA byte length overflows".to_string())?;
        if file.metadata().map_err(io)?.len() != len as u64 || w == 0 || h == 0 {
            return Err(format!("incomplete native RGBA raster {}", path.display()));
        }
        Ok(Self {
            file: BufReader::new(file),
            bytes: vec![0; w * 16],
            pixels: vec![[0.; 4]; w],
        })
    }

    fn read(&mut self) -> Result<&[LinearPixel]> {
        self.file.read_exact(&mut self.bytes).map_err(io)?;
        for (dst, bytes) in self.pixels.iter_mut().zip(self.bytes.as_chunks::<16>().0) {
            for (c, data) in dst.iter_mut().zip(bytes.as_chunks::<4>().0) {
                *c = f32::from_le_bytes(*data);
                if !c.is_finite() {
                    return Err("Apple adapter returned a non-finite RGBA sample".to_string());
                }
            }
        }
        Ok(&self.pixels)
    }

    fn rewind(&mut self) -> Result<()> {
        self.file.rewind().map_err(io)
    }
}
