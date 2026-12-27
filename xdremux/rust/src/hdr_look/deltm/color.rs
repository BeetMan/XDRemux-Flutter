// SPDX-License-Identifier: GPL-3.0-only
// Adapted from 21Z121Z1/XDRemux (634f1066), crates/xdremux-hdr/src/de_ltm.
use super::{display_p3_luminance, linear_display_p3_to_bt2020, LinearPixel};
use super::{smoothstep, HDR_MASTER_HEADROOM};

type Rgb = [f32; 3];

const P3_TO_LMS: [Rgb; 3] = [
    [0.48137987, 0.46211836, 0.05650177],
    [0.22883195, 0.65321684, 0.11795124],
    [0.083945744, 0.22416528, 0.691889],
];
const LMS_TO_P3: [Rgb; 3] = [
    [3.127769, -2.2571356, 0.12936683],
    [-1.091009, 2.4133317, -0.3223227],
    [-0.02601077, -0.5080413, 1.5340521],
];
const LMS_TO_OKLAB: [Rgb; 3] = [
    [0.21045426, 0.7936178, -0.004072047],
    [1.9779985, -2.4285922, 0.4505937],
    [0.025904037, 0.78277177, -0.80867577],
];
const OKLAB_TO_LMS: [Rgb; 3] = [
    [1., 0.3963378, 0.21580376],
    [1., -0.10556134, -0.06385417],
    [1., -0.08948418, -1.2914855],
];

fn multiply(matrix: [Rgb; 3], [r, g, b]: Rgb) -> Rgb {
    matrix.map(|row| row[0] * r + row[1] * g + row[2] * b)
}

pub fn p3_to_oklab(rgb: Rgb) -> Rgb {
    multiply(
        LMS_TO_OKLAB,
        multiply(P3_TO_LMS, rgb.map(|v| v.max(0.))).map(f32::cbrt),
    )
}

fn oklab_to_p3(lab: Rgb) -> Rgb {
    multiply(LMS_TO_P3, multiply(OKLAB_TO_LMS, lab).map(|v| v * v * v))
}

fn with_luminance(rgb: Rgb, y: f32) -> LinearPixel {
    let luminance = display_p3_luminance(&[rgb[0], rgb[1], rgb[2], 1.]);
    if luminance <= 1e-8 {
        return [y, y, y, 1.];
    }
    let scale = y / luminance;
    [rgb[0] * scale, rgb[1] * scale, rgb[2] * scale, 1.]
}

fn in_both_gamuts(p3: &LinearPixel) -> bool {
    let bt2020 = linear_display_p3_to_bt2020(p3);
    p3[..3]
        .iter()
        .chain(&bt2020[..3])
        .all(|v| (0. ..=HDR_MASTER_HEADROOM as f32).contains(v))
}

/// Render the target luminance with the unstyled pixel's chromaticity. Clipped
/// pixels can blend in trustworthy thumbnail chroma (a/L, b/L, confidence).
/// Chroma reduction toward neutral preserves OkLab hue in both legal gamuts.
pub fn render_deltm_color(
    unstyled_p3: Rgb,
    target_y: f32,
    sdr_max: f32,
    clip_threshold: f32,
    thumbnail_chroma: Option<[f32; 3]>,
) -> LinearPixel {
    let rgb = unstyled_p3.map(|v| v.max(0.));
    let base = with_luminance(rgb, target_y);
    let recovery = if sdr_max > clip_threshold {
        thumbnail_chroma
            .map(|[a, b, confidence]| {
                [
                    a,
                    b,
                    confidence.clamp(0., 1.)
                        * smoothstep(
                            sdr_max,
                            clip_threshold,
                            0.99_f32.max(clip_threshold + 0.001),
                        ),
                ]
            })
            .filter(|c| c[2] > 0.)
    } else {
        None
    };
    let highlight = ((target_y - 1.25).max(0.) / (HDR_MASTER_HEADROOM as f32 - 1.25)).powf(1.5);
    if recovery.is_none() && highlight == 0. && in_both_gamuts(&base) {
        return base;
    }

    let [lightness, mut a, mut b] = p3_to_oklab([base[0], base[1], base[2]]);
    if let Some([ta, tb, w]) = recovery {
        a += w * (ta * lightness - a);
        b += w * (tb * lightness - b);
    }
    let chroma = (1. + 0.35 * highlight).recip();
    let project = |scale: f32| {
        let scale = scale * chroma;
        with_luminance(oklab_to_p3([lightness, a * scale, b * scale]), target_y)
    };
    let candidate = project(1.);
    if in_both_gamuts(&candidate) {
        return candidate;
    }
    let mut best = [target_y, target_y, target_y, 1.];
    let (mut lo, mut hi) = (0., 1.);
    for _ in 0..12 {
        let mid = (lo + hi) * 0.5;
        let candidate = project(mid);
        if in_both_gamuts(&candidate) {
            best = candidate;
            lo = mid;
        } else {
            hi = mid;
        }
    }
    best
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hue(lab: Rgb) -> f32 {
        lab[2].atan2(lab[1]).to_degrees()
    }

    #[test]
    fn diffuse_uses_native_hue_and_chroma_and_highlights_stay_in_both_gamuts() {
        for (color, y) in [
            ([0.63, 0.32, 0.22], 0.25),
            ([1., 0.001, 0.], 4.2),
            ([0.02, 0.15, 1.], 4.8),
        ] {
            let pixel = render_deltm_color(color, y, 0.85, 0.88, None);
            assert!(in_both_gamuts(&pixel), "{pixel:?}");
            assert!((display_p3_luminance(&pixel) - y).abs() < 1e-6);
            let source = p3_to_oklab(color);
            let target = p3_to_oklab([pixel[0], pixel[1], pixel[2]]);
            assert!((hue(source) - hue(target)).abs() < 0.01, "{color:?}");
            if y < 1. {
                let saturation = |[l, a, b]: Rgb| a.hypot(b) / l;
                assert!((saturation(target) / saturation(source) - 1.).abs() < 1e-5);
            }
        }
    }

    #[test]
    fn thumbnail_chroma_changes_only_the_clipped_core() {
        let source = [0.95, 0.6, 0.55];
        let thumb = Some([0.08, -0.09, 1.]);
        let clear = render_deltm_color(source, 1.1, 0.88, 0.88, thumb);
        assert_eq!(clear, render_deltm_color(source, 1.1, 0.88, 0.88, None));
        assert_ne!(clear, render_deltm_color(source, 1.1, 0.98, 0.88, thumb));
    }
}
