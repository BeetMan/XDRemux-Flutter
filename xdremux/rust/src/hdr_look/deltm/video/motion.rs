// SPDX-License-Identifier: GPL-3.0-only
// Adapted from 21Z121Z1/XDRemux (634f1066), crates/xdremux-hdr/src/de_ltm/video.
//! Global similarity registration of the coded luma canvas.
use super::super::{invalid, Result};

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GlobalMotion {
    matrix: [f64; 6],
}

impl GlobalMotion {
    pub const IDENTITY: Self = Self {
        matrix: [1., 0., 0., 1., 0., 0.],
    };

    pub fn apply(self, x: f64, y: f64) -> (f64, f64) {
        let [a, b, c, d, tx, ty] = self.matrix;
        (a * x + b * y + tx, c * x + d * y + ty)
    }

    pub fn then(self, next: Self) -> Self {
        let [a, b, c, d, x, y] = self.matrix;
        let [e, f, g, h, _, _] = next.matrix;
        let (x, y) = next.apply(x, y);
        Self {
            matrix: [
                e * a + f * c,
                e * b + f * d,
                g * a + h * c,
                g * b + h * d,
                x,
                y,
            ],
        }
    }

    pub fn inverse(self) -> Self {
        let [a, b, c, d, x, y] = self.matrix;
        let determinant = a * d - b * c;
        Self {
            matrix: [
                d / determinant,
                -b / determinant,
                -c / determinant,
                a / determinant,
                (b * y - d * x) / determinant,
                (c * x - a * y) / determinant,
            ],
        }
    }

    pub(super) fn similarity([scale, angle, x, y]: [f64; 4], aspect: f64) -> Self {
        let (sin, cos) = angle.sin_cos();
        let a = cos * scale;
        let b = -sin * scale / aspect;
        let c = sin * scale * aspect;
        Self {
            matrix: [a, b, c, a, x + 0.5 * (1. - a - b), y + 0.5 * (1. - c - a)],
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct MotionFit {
    pub transform: GlobalMotion,
    pub correlation: f64,
}

fn box_mean(input: &[f32], (width, height): (usize, usize), radius: usize) -> Vec<f32> {
    let mut horizontal = vec![0.; input.len()];
    for (src, dst) in input
        .chunks_exact(width)
        .zip(horizontal.chunks_exact_mut(width))
    {
        let mut sum = src[..=radius.min(width - 1)].iter().sum::<f32>();
        for (x, output) in dst.iter_mut().enumerate() {
            *output = sum / ((x + radius).min(width - 1) + 1 - x.saturating_sub(radius)) as f32;
            if x >= radius {
                sum -= src[x - radius];
            }
            if x + radius + 1 < width {
                sum += src[x + radius + 1];
            }
        }
    }
    let mut columns = vec![0.; width];
    for row in horizontal.chunks_exact(width).take(radius + 1) {
        for (v, p) in columns.iter_mut().zip(row) {
            *v += p;
        }
    }
    let mut output = vec![0.; input.len()];
    for (y, row) in output.chunks_exact_mut(width).enumerate() {
        let n = ((y + radius).min(height - 1) + 1 - y.saturating_sub(radius)) as f32;
        for (x, pixel) in row.iter_mut().enumerate() {
            *pixel = columns[x] / n;
            if y >= radius {
                columns[x] -= horizontal[(y - radius) * width + x];
            }
            if y + radius + 1 < height {
                columns[x] += horizontal[(y + radius + 1) * width + x];
            }
        }
    }
    output
}

fn detail(image: &[[f32; 1]], shape: (usize, usize)) -> Vec<[f32; 1]> {
    let logs = image
        .iter()
        .map(|[y]| y.max(1e-5).log2())
        .collect::<Vec<_>>();
    let narrow = box_mean(&logs, shape, 1);
    let broad = box_mean(&logs, shape, 5);
    let high = narrow
        .into_iter()
        .zip(broad)
        .map(|(a, b)| a - b)
        .collect::<Vec<_>>();
    let energy = box_mean(&high.iter().map(|v| v * v).collect::<Vec<_>>(), shape, 5);
    high.iter()
        .zip(energy)
        .map(|(v, e)| [(v / e.max(0.).sqrt().max(0.05)).clamp(-3., 3.)])
        .collect()
}

// The score skips the outer two pixels, so all four taps are in bounds.
#[inline]
fn sample_interior_luma(pixels: &[[f32; 1]], width: usize, x: f64, y: f64) -> f32 {
    let (x0, y0) = (x as usize, y as usize);
    let (wx, wy) = ((x - x0 as f64) as f32, (y - y0 as f64) as f32);
    let i = y0 * width + x0;
    let top = pixels[i][0] * (1. - wx) + pixels[i + 1][0] * wx;
    let bottom = pixels[i + width][0] * (1. - wx) + pixels[i + width + 1][0] * wx;
    top * (1. - wy) + bottom * wy
}

/// Estimate the transform that samples `source` at each `target` coordinate.
/// Correlation is measured on locally normalized log-luma detail. A bounded
/// coarse search supplies translations before subpixel scale/rotation fitting.
pub fn register_video_luma(
    source: &[[f32; 1]],
    target: &[[f32; 1]],
    shape: (usize, usize),
) -> Result<MotionFit> {
    let (width, height) = shape;
    if width.checked_mul(height) != Some(source.len())
        || source.len() != target.len()
        || width < 32
        || height < 32
        || source.iter().chain(target).any(|[y]| !y.is_finite())
    {
        return Err(invalid("invalid luma rasters for video motion"));
    }
    let source = detail(source, shape);
    let target = detail(target, shape);
    let aspect = width as f64 / height as f64;
    let score = |parameters, step| {
        let motion = GlobalMotion::similarity(parameters, aspect);
        let (mut ab, mut aa, mut bb, mut count) = (0., 0., 0., 0);
        for y in (6..height - 6).step_by(step) {
            for x in (6..width - 6).step_by(step) {
                let (sx, sy) = motion.apply(
                    (x as f64 + 0.5) / width as f64,
                    (y as f64 + 0.5) / height as f64,
                );
                let px = sx * width as f64 - 0.5;
                let py = sy * height as f64 - 0.5;
                if px < 2. || px > (width - 3) as f64 || py < 2. || py > (height - 3) as f64 {
                    continue;
                }
                let a = f64::from(sample_interior_luma(&source, width, px, py));
                let b = f64::from(target[y * width + x][0]);
                ab += a * b;
                aa += a * a;
                bb += b * b;
                count += 1;
            }
        }
        if count < (width - 12) * (height - 12) / (step * step * 2) || aa * bb < 1e-9 {
            return 0.;
        }
        ab / (aa * bb).sqrt()
    };

    let identity = [1., 0., 0., 0.];
    let mut best = identity;
    let mut quality = score(best, 4);
    let scope = if quality >= 0.83 { 2 } else { 5 };
    let scales: &[f64] = if scope == 2 { &[1.] } else { &[1., 0.85, 1.15] };
    for &scale in scales {
        for dy in -scope..=scope {
            for dx in -scope..=scope {
                let candidate = [scale, 0., f64::from(dx) * 0.035, f64::from(dy) * 0.035];
                let value = score(candidate, 4);
                if value > quality {
                    (best, quality) = (candidate, value);
                }
            }
        }
    }
    quality = score(best, 2);
    for fraction in [1., 0.5, 0.25, 0.125, 0.0625] {
        for _ in 0..3 {
            let initial = quality;
            for (parameter, increment) in [0.04, 0.04, 0.035, 0.035].into_iter().enumerate() {
                for direction in [-1., 1.] {
                    let mut candidate = best;
                    candidate[parameter] += direction * fraction * increment;
                    if !(0.75..=1.25).contains(&candidate[0]) || candidate[1].abs() > 0.18 {
                        continue;
                    }
                    let value = score(candidate, 2);
                    if value > quality {
                        (best, quality) = (candidate, value);
                    }
                }
            }
            if quality == initial {
                break;
            }
        }
    }
    Ok(MotionFit {
        transform: if quality >= 0.5 {
            GlobalMotion::similarity(best, aspect)
        } else {
            GlobalMotion::IDENTITY
        },
        correlation: quality,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn interior_sampler_matches_generic_bilinear_bit_for_bit() {
        let shape = (32, 37);
        let raster: Vec<_> = (0..shape.0 * shape.1)
            .map(|i| [((i * 17 % 37) as f32 - 17.) / 13.])
            .collect();
        for y in [2., 2.5, 13.37, 33.8, 34.] {
            for x in [2., 2.01, 9.73, 28.9, 29.] {
                let generic = super::super::super::sample_bilinear(&raster, shape, x, y)[0];
                assert_eq!(
                    sample_interior_luma(&raster, shape.0, x, y).to_bits(),
                    generic.to_bits()
                );
            }
        }
    }

    #[test]
    fn recovers_subpixel_global_translation_and_composes_in_reverse() {
        let shape = (96, 72);
        let pattern = |x: f64, y: f64| {
            [
                ((0.25 * x + 0.19 * y).sin() * (0.43 * y).cos() + (0.11 * x - 0.33 * y).sin() + 2.8)
                    as f32,
            ]
        };
        let image = |dx, dy| {
            (0..shape.0 * shape.1)
                .map(|i| pattern((i % shape.0) as f64 + dx, (i / shape.0) as f64 + dy))
                .collect::<Vec<_>>()
        };
        let model = register_video_luma(&image(0., 0.), &image(3.2, -2.4), shape).unwrap();
        let (x, y) = model.transform.apply(0.5, 0.5);
        assert!(((x - 0.5) * 96. - 3.2).abs() < 0.45, "{model:?}");
        assert!(((y - 0.5) * 72. + 2.4).abs() < 0.45, "{model:?}");
        let (x, y) = model
            .transform
            .then(model.transform.inverse())
            .apply(0.33, 0.65);
        assert!((x - 0.33).abs() + (y - 0.65).abs() < 1e-12);
    }
}
