// SPDX-License-Identifier: GPL-3.0-only
// Adapted from 21Z121Z1/XDRemux (634f1066), crates/xdremux-hdr/src/de_ltm.
//! Scene reconstruction and display mapping in extended linear Display P3.
mod color;
mod curves;
mod gain_map;
mod image;
mod live;
mod video;
pub(super) use live::render_live;

use super::Result;
type LinearPixel = [f32; 4];
#[derive(Clone, Copy)]
struct LinearThumbnailEncoding {
    gain: f32,
    minimum: f32,
    maximum: f32,
}

pub fn linear_display_p3_to_bt2020(p: &LinearPixel) -> LinearPixel {
    let [r, g, b, a] = *p;
    [
        0.753_833_06 * r + 0.198_597_37 * g + 0.047_569_6 * b,
        0.045_743_85 * r + 0.941_777_2 * g + 0.012_478_931 * b,
        -0.001_210_340_3 * r + 0.017_601_717 * g + 0.983_608_6 * b,
        a,
    ]
}

pub fn display_p3_luminance(p: &LinearPixel) -> f32 {
    p[0] * 0.22897456 + p[1] * 0.69173855 + p[2] * 0.07928691
}

use color::{p3_to_oklab, render_deltm_color};
use curves::{eval_luma_grid_y, fit_monotone_local_grid_weighted};

use gain_map::encode_gains;
pub(super) use gain_map::RgbGainMap;
use image::{
    positive_luminance, register_thumbnail, sample_bilinear, thumbnail_fit_weights, AreaReduction,
};

mod render;
pub(super) use render::render;

const EPS: f64 = 1e-5;
pub const HDR_DIFFUSE_WHITE_NITS: f64 = 203.0;
pub const HDR_MASTER_HEADROOM: f64 = 1000.0 / HDR_DIFFUSE_WHITE_NITS;
pub const STILL_OOTF_GAMMA: f64 = 1.10;
pub const STILL_CLIPPED_CORE_THRESHOLD: f32 = 0.88;

/// Recover contrast for the inverse-LTM curve input from a co-located
/// camera HDR/SDR pair. The ratio carries detail, while the LinearThumbnail
/// still determines the scene exposure and the unstyled pixel supplies color.
pub fn camera_guided_luminance(
    unstyled: &LinearPixel,
    sdr: &LinearPixel,
    hdr: &LinearPixel,
) -> f32 {
    let floor = EPS as f32;
    let ratio = (positive_luminance(hdr) + floor) / (positive_luminance(sdr) + floor);
    positive_luminance(unstyled) * ratio.clamp(0.5, 16.)
}

pub fn apple_log_inverse(code: f64) -> f64 {
    const R0: f64 = -0.05641088;
    const RT: f64 = 0.01;
    const C: f64 = 47.28711236;
    const PT: f64 = C * (RT - R0) * (RT - R0);
    if code < 0.0 {
        R0
    } else if code < PT {
        (code / C).sqrt() + R0
    } else {
        ((code - 0.69336945) / 0.08550479).exp2() - 0.00964052
    }
}

/// Decode the camera observation in linear Display P3, in units of 203 nits.
///
/// Clamp the source-defined range after dividing by i.Gain, before applying
/// the two exposure factors from the Styles dictionary.
fn decode_deltm_thumbnail(
    codes: &[LinearPixel],
    encoding: LinearThumbnailEncoding,
    key4: f64,
    h: f64,
) -> Result<Vec<LinearPixel>> {
    let scale = key4 * h;
    if !scale.is_finite()
        || key4 <= 0.0
        || h <= 0.0
        || !encoding.gain.is_finite()
        || encoding.gain <= 0.0
        || !encoding.minimum.is_finite()
        || !encoding.maximum.is_finite()
        || encoding.minimum >= encoding.maximum
        || encoding.maximum <= 0.0
    {
        return Err(invalid(
            "invalid LinearThumbnail i.Gain, Range or Styles keys 4/h",
        ));
    }
    codes
        .iter()
        .map(|code| {
            let mut pixel = *code;
            if pixel.iter().any(|v| !v.is_finite()) {
                return Err(invalid("non-finite LinearThumbnail code"));
            }
            for value in &mut pixel[..3] {
                let scene = (apple_log_inverse(f64::from(*value)) / f64::from(encoding.gain))
                    .clamp(f64::from(encoding.minimum), f64::from(encoding.maximum));
                *value = (scene * scale) as f32;
            }
            if pixel.iter().any(|v| !v.is_finite()) {
                return Err(invalid("LinearThumbnail scene values overflow"));
            }
            Ok(pixel)
        })
        .collect()
}

fn smoothstep(value: f32, start: f32, end: f32) -> f32 {
    let t = ((value - start) / (end - start)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

/// Lift a clipped core using the local scene observation. Both the decision
/// and correction are at the full-resolution pixel; no correction crosses
/// into an unclipped neighbor. The observation is scene luminance, in 203-nit units.
pub fn recover_clipped_highlight_core(
    curve_y: f32,
    thumbnail_y: f32,
    sdr_max: f32,
    threshold: f32,
) -> f32 {
    if sdr_max <= threshold || thumbnail_y <= curve_y {
        return curve_y;
    }
    let weight = smoothstep(sdr_max, threshold, 0.96_f32.max(threshold + 0.001));
    let base = curve_y.max(EPS as f32);
    base * (thumbnail_y / base).max(1.0).powf(weight)
}

/// BT.2100 power OOTF with Route A's rational C¹ shoulder at BT.2408 reference
/// white. A caller can use 1.10 for stills or 1.00 for HLG frames.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Bt2100Shoulder {
    gamma_ootf: f64,
}

impl Bt2100Shoulder {
    pub fn new(gamma_ootf: f64) -> Result<Self> {
        if !gamma_ootf.is_finite() || gamma_ootf <= 0.0 {
            return Err(invalid("OOTF gamma must be finite and positive"));
        }
        Ok(Self { gamma_ootf })
    }

    pub fn map_luminance(self, scene_y: f32) -> f32 {
        let y = f64::from(scene_y).max(EPS);
        if y <= 1.0 {
            return y.powf(self.gamma_ootf) as f32;
        }
        let span = HDR_MASTER_HEADROOM - 1.0;
        let excess = self.gamma_ootf * (y - 1.0);
        // Evaluate the asymptotic form without overflow and leave one f32
        // step of room at the master peak for the RGB gamut projection.
        let result = (HDR_MASTER_HEADROOM - span / (1.0 + excess / span)) as f32;
        result.min((HDR_MASTER_HEADROOM as f32).next_down())
    }
}

fn invalid(message: &'static str) -> String {
    format!("De-LTM: {message}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn camera_hdr_resolves_distinct_highlights_below_the_sdr_clip_gate() {
        let gray = |y| [y, y, y, 1.];
        let sdr = gray(0.8);
        let unstyled = gray(0.75);
        let lower = camera_guided_luminance(&unstyled, &sdr, &gray(1.6));
        let higher = camera_guided_luminance(&unstyled, &sdr, &gray(3.2));
        assert!((lower - 1.5).abs() < 5e-5);
        assert!((higher - 3.0).abs() < 5e-5);
        assert_eq!(
            camera_guided_luminance(&unstyled, &sdr, &sdr),
            positive_luminance(&unstyled)
        );
        assert_eq!(camera_guided_luminance(&gray(0.), &gray(0.), &gray(0.)), 0.);
    }

    #[test]
    fn apple_log_matches_the_toe_and_logarithmic_segments() {
        for (code, expected) in [
            (-0.1, -0.05641088),
            (0.0, -0.05641088),
            (0.05, -0.0238936453402799),
            (0.208555315954120, 0.01),
            (0.488272458221657, 0.18),
            (0.694552983055191, 1.0),
        ] {
            let actual = apple_log_inverse(code);
            assert!((actual - expected).abs() < 2e-6, "{code}: {actual}");
        }
    }

    #[test]
    fn thumbnail_anchor_keeps_native_range_and_diffuse_white() {
        let e = LinearThumbnailEncoding {
            gain: 2.0,
            minimum: -0.02,
            maximum: 0.4,
        };
        let raw = [0.6102205, 0., 1., 1.];
        let p = decode_deltm_thumbnail(&[raw], e, 2.0, 2.0).unwrap()[0];
        assert!((p[0] - 1.0).abs() < 2e-6, "{p:?}");
        assert!((p[1] + 0.08).abs() < 1e-6);
        assert!((p[2] - 1.6).abs() < 1e-6);
        assert!(decode_deltm_thumbnail(&[raw], e, 0.0, 2.0).is_err());
    }

    #[test]
    fn shoulder_matches_reference_and_joins_at_white_with_matching_derivatives() {
        for gamma in [1.0, 1.1] {
            let f = Bt2100Shoulder::new(gamma).unwrap();
            assert_eq!(f.map_luminance(1.), 1.);
            assert!((f.map_luminance(0.18) - 0.18_f64.powf(gamma) as f32).abs() < 1e-6);
            let low = (1. - f.map_luminance(0.999)) / 0.001;
            let high = (f.map_luminance(1.001) - 1.) / 0.001;
            assert!((f64::from(low) - gamma).abs() < 0.001);
            assert!((f64::from(high) - gamma).abs() < 0.001);
            assert!(f.map_luminance(1e8) < HDR_MASTER_HEADROOM as f32);
        }
        assert!((Bt2100Shoulder::new(1.1).unwrap().map_luminance(4.) - 2.7929647).abs() < 1e-6);
    }

    #[test]
    fn clipped_recovery_never_crosses_the_full_resolution_gate() {
        for threshold in [0.88, 0.90] {
            assert_eq!(
                recover_clipped_highlight_core(2., 8., threshold, threshold),
                2.
            );
            assert!(recover_clipped_highlight_core(2., 8., 0.95, threshold) > 2.);
            assert_eq!(recover_clipped_highlight_core(2., 8., 1., threshold), 8.);
            assert_eq!(recover_clipped_highlight_core(2., 1., 1., threshold), 2.);
        }
    }
}
