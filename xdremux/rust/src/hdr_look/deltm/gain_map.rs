// SPDX-License-Identifier: GPL-3.0-only
// Adapted from 21Z121Z1/XDRemux (634f1066), crates/xdremux-hdr/src/de_ltm.
use super::curves::quantile;
use super::{invalid, Result, HDR_MASTER_HEADROOM};

const GAIN_OFFSET: f32 = 1. / 64.;
const MAX_GAIN_EV: f64 = 3.5;
// Leave room for the quantized HEVC carrier around the mastering peak.
const CARRIER_PEAK_MARGIN_EV: f32 = 0.14;

pub struct RgbGainMap {
    pub pixels: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub min_ev: [f64; 3],
    pub max_ev: [f64; 3],
    pub gamma: [f64; 3],
    pub offset: f64,
    pub capacity_ev: f64,
}

/// Synthesize the stored bidirectional RGB gain from area-averaged SDR and
/// rendered HDR. Each row-major pixel contains the two linear Display P3
/// triples. The source-resolution SDR maxima cover the same storage cells
/// and constrain the encoded gain near high-contrast highlights.
pub fn encode_gains(
    base_and_target: &[[f32; 6]],
    base_peaks: &[[f32; 3]],
    (width, height): (usize, usize),
) -> Result<RgbGainMap> {
    if width.checked_mul(height).filter(|&n| n != 0) != Some(base_and_target.len())
        || width.checked_mul(3).is_none()
        || base_peaks.len() != base_and_target.len()
        || base_and_target
            .iter()
            .flatten()
            .chain(base_peaks.iter().flatten())
            .any(|v| !v.is_finite())
    {
        return Err(invalid("invalid raster for De-LTM gain map"));
    }
    let mut peaks: Vec<_> = base_and_target
        .chunks_exact(width)
        .step_by(4)
        .flat_map(|row| row.iter().step_by(4))
        .map(|pixel| f64::from(pixel[3].max(pixel[4]).max(pixel[5])))
        .collect();
    peaks.sort_unstable_by(f64::total_cmp);
    let capacity_ev = quantile(&peaks, 0.9995)
        .clamp(2., HDR_MASTER_HEADROOM)
        .log2();

    let mut min_ev = [0.; 3];
    let mut max_ev = [0.; 3];
    let mut gamma = [0.; 3];
    let mut codes = vec![0; width * height * 3];
    let mut gain = vec![0.; base_and_target.len()];
    let mut horizontal = gain.clone();
    let mut channel_gains = vec![[0.; 3]; gain.len()];
    for c in 0..3 {
        for (ev, pixel) in gain.iter_mut().zip(base_and_target) {
            let base = pixel[c].max(0.);
            let target = pixel[c + 3].max(0.);
            *ev = ((target + GAIN_OFFSET) / (base + GAIN_OFFSET)).log2();
        }
        filter_stored_gains(&mut gain, &mut horizontal, width, height);
        for (rgb, &ev) in channel_gains.iter_mut().zip(&gain) {
            rgb[c] = ev;
        }
    }
    limit_carrier_peaks(&mut channel_gains, base_peaks, width, height);
    for c in 0..3 {
        for (ev, rgb) in gain.iter_mut().zip(&channel_gains) {
            *ev = rgb[c];
        }
        let mut sample: Vec<_> = gain
            .chunks_exact(width)
            .step_by(2)
            .flat_map(|row| row.iter().step_by(2))
            .map(|&v| f64::from(v))
            .collect();
        sample.sort_unstable_by(f64::total_cmp);
        let lo = ((quantile(&sample, 0.0005) * 20.).floor() / 20.).clamp(-MAX_GAIN_EV, 0.);
        let hi = ((quantile(&sample, 0.9995) * 20.).ceil() / 20.).clamp(0.5, MAX_GAIN_EV);
        let normalize = |ev: f32| ((ev - lo as f32) / (hi - lo) as f32).clamp(0., 1.);
        let g = quantization_gamma(
            gain.chunks_exact(width)
                .step_by(4)
                .flat_map(|row| row.iter().step_by(4))
                .map(|&v| normalize(v)),
        );
        min_ev[c] = lo;
        max_ev[c] = hi;
        gamma[c] = g;
        for (pixel, &ev) in codes.as_chunks_mut::<3>().0.iter_mut().zip(&gain) {
            pixel[c] = (normalize(ev).powf(g as f32) * 255.).round() as u8;
        }
    }
    Ok(RgbGainMap {
        pixels: codes,
        width: width as u32,
        height: height as u32,
        min_ev,
        max_ev,
        gamma,
        offset: f64::from(GAIN_OFFSET),
        capacity_ev,
    })
}

/// Account for bright SDR pixels within a texel's reconstruction footprint.
/// A common EV reduction keeps the ratios between boosted channels stable.
fn limit_carrier_peaks(gains: &mut [[f32; 3]], peaks: &[[f32; 3]], w: usize, h: usize) {
    let peak_limit = (HDR_MASTER_HEADROOM as f32) * (-CARRIER_PEAK_MARGIN_EV).exp2();
    for (i, g) in gains.iter_mut().enumerate() {
        let y = i / w;
        let x = i % w;
        let mut peak = [0.0_f32; 3];
        for row in y.saturating_sub(1)..=(y + 1).min(h - 1) {
            for column in x.saturating_sub(1)..=(x + 1).min(w - 1) {
                for (channel, value) in peak.iter_mut().zip(peaks[row * w + column]) {
                    *channel = channel.max(value);
                }
            }
        }
        let excess = (0..3)
            .map(|c| g[c] - ((peak_limit + GAIN_OFFSET) / (peak[c] + GAIN_OFFSET)).log2())
            .fold(0.0_f32, f32::max);
        for channel in g {
            *channel -= excess;
        }
    }
}

/// σ=0.5 Gaussian prefilter at the carrier resolution, as in Route A.
/// It is applied during down-resolution storage, after full-resolution tone
/// and highlight reconstruction.
fn filter_stored_gains(gain: &mut [f32], horizontal: &mut [f32], w: usize, h: usize) {
    const CENTER: f32 = 0.7865707;
    const NEAR: f32 = 0.10645077;
    const FAR: f32 = 0.00026386508;
    let reflected = |i: usize, len: usize| {
        if i < len {
            i
        } else {
            (2 * len - 1).saturating_sub(i)
        }
    };
    let left_two = |i: usize, len: usize| {
        if i == 0 {
            1.min(len - 1)
        } else {
            i.saturating_sub(2)
        }
    };
    for (row, output) in gain.chunks_exact(w).zip(horizontal.chunks_exact_mut(w)) {
        for (x, v) in output.iter_mut().enumerate() {
            *v = CENTER * row[x]
                + NEAR * (row[x.saturating_sub(1)] + row[reflected(x + 1, w)])
                + FAR * (row[left_two(x, w)] + row[reflected(x + 2, w)]);
        }
    }
    for (y, dst) in gain.chunks_exact_mut(w).enumerate() {
        let row = |y: usize| &horizontal[y * w..(y + 1) * w];
        let (a, b, c, d, e) = (
            row(left_two(y, h)),
            row(y.saturating_sub(1)),
            row(y),
            row(reflected(y + 1, h)),
            row(reflected(y + 2, h)),
        );
        for (x, value) in dst.iter_mut().enumerate() {
            *value = CENTER * c[x] + NEAR * (b[x] + d[x]) + FAR * (a[x] + e[x]);
        }
    }
}

fn quantization_gamma(values: impl Iterator<Item = f32>) -> f64 {
    const BINS: usize = 8192;
    let mut counts = vec![0u32; BINS + 1];
    for value in values {
        counts[(value * BINS as f32).round() as usize] += 1;
    }
    let histogram: Vec<_> = counts
        .into_iter()
        .enumerate()
        .filter(|&(_, n)| n > 0)
        .map(|(i, n)| (i as f64 / BINS as f64, f64::from(n)))
        .collect();
    let error = |gamma: f64| {
        histogram
            .iter()
            .map(|&(value, count)| {
                let code = (255. * value.powf(gamma)).round() / 255.;
                count * (code.powf(gamma.recip()) - value).powi(2)
            })
            .sum::<f64>()
    };
    (14..=36)
        .map(|i| f64::from(i) / 20.)
        .map(|g| (g, error(g)))
        .min_by(|a, b| a.1.total_cmp(&b.1))
        .unwrap()
        .0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn carrier_peak_guard_accounts_for_bright_pixels_in_an_adjacent_footprint() {
        let mut nodes = [[2.5, 2.3, 2.2], [0.0, 0.0, 0.0]];
        let source_peaks = [[0.5, 0.45, 0.4], [1.2, 1.1, 0.9]];
        limit_carrier_peaks(&mut nodes, &source_peaks, 2, 1);
        assert!(nodes[0][0] < 2.5);
        assert!((nodes[0][0] - nodes[0][1] - 0.2).abs() < 1e-6);
        assert_eq!(nodes[1], [0.0; 3]);
        let decoded = (1.2 + GAIN_OFFSET) * nodes[0][0].exp2() - GAIN_OFFSET;
        assert!(decoded < HDR_MASTER_HEADROOM as f32);
    }

    #[test]
    fn signed_map_carries_both_directions_using_the_same_unchanged_base() {
        let mut pixels = vec![[0.4, 0.3, 0.2, 0.15, 0.18, 0.17]; 16 * 8];
        for pixel in pixels.iter_mut().skip(16 * 4) {
            *pixel = [0.4, 0.3, 0.2, 0.8, 0.9, 0.6];
        }
        let map = encode_gains(&pixels, &[[0.4, 0.3, 0.2]; 16 * 8], (16, 8)).unwrap();
        for i in [0, 16 * 7] {
            for c in 0..3 {
                let code = f64::from(map.pixels[i * 3 + c]) / 255.;
                let ev =
                    map.min_ev[c] + (map.max_ev[c] - map.min_ev[c]) * code.powf(1. / map.gamma[c]);
                let target = (f64::from(pixels[i][c]) + map.offset) * ev.exp2() - map.offset;
                assert!((target - f64::from(pixels[i][c + 3])).abs() < 0.006);
            }
        }
    }
}
