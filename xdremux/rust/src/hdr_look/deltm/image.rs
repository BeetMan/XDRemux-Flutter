// SPDX-License-Identifier: GPL-3.0-only
// Adapted from 21Z121Z1/XDRemux (634f1066), crates/xdremux-hdr/src/de_ltm.
//! Spatial operations on the camera observation and stored Gain Map footprint.
use super::curves::quantile;
use super::{display_p3_luminance, LinearPixel};
use super::{invalid, Result};

/// Row-fed box reduction in linear light. The source can be streamed
/// instead of materializing several full-resolution float images at once.
pub struct AreaReduction<const N: usize> {
    columns: Vec<Coverage>,
    rows: Vec<Coverage>,
    horizontal: Vec<[f32; N]>,
    output: Vec<[f32; N]>,
    next_row: usize,
}

struct Coverage {
    first: usize,
    weights: [f32; 2],
}

fn coverage(source: usize, dest: usize) -> Vec<Coverage> {
    (0..source)
        .map(|i| {
            let start = i * dest;
            let first = start / source;
            let first_overlap = dest.min(source - start % source);
            Coverage {
                first,
                weights: [
                    first_overlap as f32 / source as f32,
                    (dest - first_overlap) as f32 / source as f32,
                ],
            }
        })
        .collect()
}

impl<const N: usize> AreaReduction<N> {
    pub fn new(source: (usize, usize), output: (usize, usize)) -> Result<Self> {
        let (sw, sh) = source;
        let (ow, oh) = output;
        let count = ow.checked_mul(oh).filter(|&n| n != 0);
        if ow > sw || oh > sh || sw.checked_mul(ow).is_none() || sh.checked_mul(oh).is_none() {
            return Err(invalid("area reduction requires a smaller positive raster"));
        }
        let count = count.ok_or_else(|| invalid("invalid area reduction raster size"))?;
        Ok(Self {
            columns: coverage(sw, ow),
            rows: coverage(sh, oh),
            horizontal: vec![[0.; N]; ow],
            output: vec![[0.; N]; count],
            next_row: 0,
        })
    }

    pub fn push_row(&mut self, row: &[[f32; N]]) -> Result<()> {
        let y = self
            .rows
            .get(self.next_row)
            .ok_or_else(|| invalid("too many source rows"))?;
        if row.len() != self.columns.len() {
            return Err(invalid("incorrect width for an area reduction row"));
        }
        self.horizontal.fill([0.; N]);
        for (pixel, x) in row.iter().zip(&self.columns) {
            accumulate(&mut self.horizontal[x.first], pixel, x.weights[0]);
            if x.weights[1] > 0. {
                accumulate(&mut self.horizontal[x.first + 1], pixel, x.weights[1]);
            }
        }
        let width = self.horizontal.len();
        for (offset, weight) in y.weights.into_iter().enumerate() {
            if weight > 0. {
                let start = (y.first + offset) * width;
                for (dest, src) in self.output[start..start + width]
                    .iter_mut()
                    .zip(&self.horizontal)
                {
                    accumulate(dest, src, weight);
                }
            }
        }
        self.next_row += 1;
        Ok(())
    }

    pub fn finish(self) -> Result<Vec<[f32; N]>> {
        if self.next_row != self.rows.len() {
            return Err(invalid("area reduction is missing source rows"));
        }
        Ok(self.output)
    }
}

fn accumulate<const N: usize>(dest: &mut [f32; N], source: &[f32; N], weight: f32) {
    for (d, s) in dest.iter_mut().zip(source) {
        *d += weight * s;
    }
}

pub fn positive_luminance(p: &LinearPixel) -> f32 {
    display_p3_luminance(&p.map(|v| v.max(0.)))
}

/// Sample a scene observation at a pixel center in its own raster coordinates.
pub fn sample_bilinear<const N: usize>(
    pixels: &[[f32; N]],
    (w, h): (usize, usize),
    x: f64,
    y: f64,
) -> [f32; N] {
    let x = x.clamp(0., (w - 1) as f64);
    let y = y.clamp(0., (h - 1) as f64);
    let (x0, y0) = (x.floor() as usize, y.floor() as usize);
    let (x1, y1) = ((x0 + 1).min(w - 1), (y0 + 1).min(h - 1));
    let (wx, wy) = ((x - x0 as f64) as f32, (y - y0 as f64) as f32);
    let lerp = |a, b, t| a * (1. - t) + b * t;
    std::array::from_fn(|c| {
        lerp(
            lerp(pixels[y0 * w + x0][c], pixels[y0 * w + x1][c], wx),
            lerp(pixels[y1 * w + x0][c], pixels[y1 * w + x1][c], wx),
            wy,
        )
    })
}

fn detail(luma: &[f32], (w, h): (usize, usize)) -> Vec<[f32; 1]> {
    let logs: Vec<_> = luma.iter().map(|v| v.max(1e-4).log2()).collect();
    // Gaussian high pass at thumbnail scale, with the 2-pixel reference sigma.
    let mut kernel = std::array::from_fn::<_, 17, _>(|i| {
        let d = i as f32 - 8.;
        (-d * d / 8.).exp()
    });
    let sum: f32 = kernel.iter().sum();
    kernel.iter_mut().for_each(|v| *v /= sum);
    let blurred_row: Vec<f32> = logs
        .iter()
        .enumerate()
        .map(|(i, _)| {
            let (y, x) = (i / w, i % w);
            kernel
                .iter()
                .enumerate()
                .map(|(k, v)| {
                    let index = (x + k).saturating_sub(8).min(w - 1);
                    v * logs[y * w + index]
                })
                .sum()
        })
        .collect();
    logs.iter()
        .enumerate()
        .map(|(i, log)| {
            let (y, x) = (i / w, i % w);
            let blur: f32 = kernel
                .iter()
                .enumerate()
                .map(|(k, v)| {
                    let index = (y + k).saturating_sub(8).min(h - 1);
                    v * blurred_row[index * w + x]
                })
                .sum();
            [log - blur]
        })
        .collect()
}

/// Subpixel translation (dx, dy) from the primary to the observed thumbnail.
pub fn register_thumbnail(
    primary_y: &[f32],
    thumbnail_y: &[f32],
    (w, h): (usize, usize),
) -> Result<(f64, f64)> {
    if w.checked_mul(h) != Some(primary_y.len())
        || primary_y.len() != thumbnail_y.len()
        || w <= 32
        || h <= 32
    {
        return Err(invalid("invalid LinearThumbnail registration geometry"));
    }
    let shape = (w, h);
    let base = detail(primary_y, shape);
    let observation = detail(thumbnail_y, shape);
    let compare = |dx: f64, dy: f64| {
        let (mut aa, mut bb, mut ab, mut sa, mut sb, mut count) = (0., 0., 0., 0., 0., 0.);
        for y in (16..h - 16).step_by(4) {
            for x in (16..w - 16).step_by(4) {
                let a = f64::from(base[y * w + x][0]);
                let b = f64::from(
                    sample_bilinear(&observation, shape, x as f64 + dx, y as f64 + dy)[0],
                );
                aa += a * a;
                bb += b * b;
                ab += a * b;
                sa += a;
                sb += b;
                count += 1.0;
            }
        }
        let denom = ((aa - sa * sa / count) * (bb - sb * sb / count))
            .max(0.)
            .sqrt();
        if denom > 1e-12 {
            (ab - sa * sb / count) / denom
        } else {
            0.
        }
    };
    let mut best = (compare(0., 0.), (0., 0.));
    for y in -6..=6 {
        for x in -6..=6 {
            let shift = (f64::from(x) / 4., f64::from(y) / 4.);
            let score = compare(shift.0, shift.1);
            if score > best.0 {
                best = (score, shift);
            }
        }
    }
    Ok(best.1)
}

pub fn thumbnail_fit_weights(target_y: &[f32], (w, h): (usize, usize)) -> Result<Vec<f32>> {
    if w.checked_mul(h) != Some(target_y.len()) || w <= 32 || h <= 32 {
        return Err(invalid("invalid LinearThumbnail fit geometry"));
    }
    let interior = |x, y| (16..w - 16).contains(&x) && (16..h - 16).contains(&y);
    let mut levels: Vec<_> = target_y
        .iter()
        .enumerate()
        .filter(|(i, _)| interior(i % w, i / w))
        .map(|(_, &v)| f64::from(v))
        .collect();
    levels.sort_unstable_by(f64::total_cmp);
    let low = quantile(&levels, 0.02).max(1e-4) as f32;
    let high = quantile(&levels, 0.995) as f32;
    Ok(target_y
        .iter()
        .enumerate()
        .map(|(i, &y)| f32::from(interior(i % w, i / w) && (low..=high).contains(&y)))
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn area_reduction_uses_fractional_pixel_coverage() {
        let mut reduction = AreaReduction::<1>::new((3, 2), (2, 1)).unwrap();
        reduction.push_row(&[[0.], [1.], [2.]]).unwrap();
        reduction.push_row(&[[2.], [3.], [4.]]).unwrap();
        let reduced = reduction.finish().unwrap();
        assert!((reduced[0][0] - 4. / 3.).abs() < 1e-6);
        assert!((reduced[1][0] - 8. / 3.).abs() < 1e-6);
    }
}
