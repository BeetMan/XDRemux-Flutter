// SPDX-License-Identifier: GPL-3.0-only
// Adapted from 21Z121Z1/XDRemux (634f1066), crates/xdremux-hdr/src/de_ltm/video.
//! Live Photo tone reconstruction on the coded video canvas.
mod motion;

use super::curves::{eval_grid_ev, quantile};
use super::curves::{MonotoneCurveBoard, DELTM_BOARD_COLUMNS, DELTM_BOARD_ROWS};
use super::LinearPixel;
use super::{
    apple_log_inverse, eval_luma_grid_y, fit_monotone_local_grid_weighted, invalid,
    positive_luminance, render_deltm_color, sample_bilinear, smoothstep, Bt2100Shoulder, Result,
    EPS, HDR_MASTER_HEADROOM,
};

pub use motion::{register_video_luma, GlobalMotion};

pub const LIVE_CLIP_THRESHOLD: f32 = 0.90;
/// Multiplier for the outermost thumbnail ring, the ring one pixel inside it,
/// and everything further in. A 128x96 LinearThumbnail carries 8 pixels per
/// 12x16 board node, so a hard 5 px exclusion drops 62.5% of the top row's
/// observations and lets the spatial prior place a bright sky edge. Tapering
/// keeps every row anchored while a lone border outlier cannot dominate.
const KEYFRAME_EDGE_WEIGHTS: [f32; 3] = [0.15, 0.50, 1.0];
const KEYFRAME_SIGMA: f64 = 1.25;
const KEYFRAME_REACH: usize = 2;

pub fn decode_live_thumbnail(codes: &[LinearPixel], key4: f64, h: f64) -> Result<Vec<[f32; 1]>> {
    let scale = key4 * h;
    if !scale.is_finite() || key4 <= 0. || h <= 0. {
        return Err(invalid("invalid video LinearThumbnail key 4 or h"));
    }
    // H.273 linear BT.2020 to XYZ has this Y row. Converting the
    // thumbnail's linear RGB to Display P3 first would yield the same Y
    // before gamut clipping. Signed values in the Apple Log toe are retained
    // through the luminance projection.
    codes
        .iter()
        .map(|p| {
            let rgb = [p[0], p[1], p[2]].map(|v| apple_log_inverse(f64::from(v)));
            let y = ((rgb[0] * 0.2627 + rgb[1] * 0.6780 + rgb[2] * 0.0593) * scale) as f32;
            if p.iter().all(|v| v.is_finite()) && y.is_finite() {
                Ok([y.max(EPS as f32)])
            } else {
                Err(invalid("invalid video Apple Log thumbnail pixels"))
            }
        })
        .collect()
}

pub struct LiveKeyframe {
    pub frame_index: usize,
    pub pts_seconds: f64,
    board: MonotoneCurveBoard,
    scene_y: Vec<[f32; 1]>,
}

impl LiveKeyframe {
    pub fn fit(
        frame_index: usize,
        pts_seconds: f64,
        frame_y: &[[f32; 1]],
        scene_y: Vec<[f32; 1]>,
        (width, height): (usize, usize),
    ) -> Result<Self> {
        let dimensions = (width, height);
        if !pts_seconds.is_finite()
            || width.checked_mul(height) != Some(frame_y.len())
            || frame_y.len() != scene_y.len()
            || width <= 10
            || height <= 10
        {
            return Err(invalid("invalid video curve fit geometry"));
        }
        let log = |&[y]: &[f32; 1]| y.max(EPS as f32).log2();
        let weights = frame_y
            .iter()
            .zip(&scene_y)
            .enumerate()
            .map(|(i, (a, b))| {
                keyframe_weight(i % width, i / width, dimensions, a[0] > 8e-5 && b[0] > 8e-5)
            })
            .collect::<Vec<_>>();
        let board = fit_monotone_local_grid_weighted(
            &frame_y.iter().map(log).collect::<Vec<_>>(),
            &scene_y.iter().map(log).collect::<Vec<_>>(),
            &weights,
            dimensions,
        )?;
        Ok(Self {
            frame_index,
            pts_seconds,
            board,
            scene_y,
        })
    }
}

/// Observation weight of one thumbnail pixel. Only a pixel without signal is
/// excluded outright; the outermost ring keeps a share of its vote so the
/// boundary board rows stay anchored by measurement instead of by the spatial
/// prior.
fn keyframe_weight(
    column: usize,
    row: usize,
    (width, height): (usize, usize),
    has_signal: bool,
) -> f32 {
    if !has_signal {
        return 0.;
    }
    let edge = column
        .min(width - 1 - column)
        .min(row.min(height - 1 - row))
        .min(KEYFRAME_EDGE_WEIGHTS.len() - 1);
    KEYFRAME_EDGE_WEIGHTS[edge]
}

pub struct LiveCurveSequence {
    keys: Vec<LiveKeyframe>,
    /// Frame coordinates to the first frame's coordinates.
    origin: Vec<GlobalMotion>,
    thumb_size: (usize, usize),
}

impl LiveCurveSequence {
    pub fn new(
        mut keys: Vec<LiveKeyframe>,
        origin: Vec<GlobalMotion>,
        thumb_size: (usize, usize),
    ) -> Result<Self> {
        if keys.len() < 2
            || keys
                .windows(2)
                .any(|p| p[0].pts_seconds >= p[1].pts_seconds)
            || keys.iter().any(|k| {
                k.frame_index >= origin.len()
                    || thumb_size.0.checked_mul(thumb_size.1) != Some(k.scene_y.len())
            })
        {
            return Err(invalid("invalid Live Photo curve timeline"));
        }
        let mut knots = keys
            .iter()
            .flat_map(|k| k.board.knots_ev().iter().copied())
            .collect::<Vec<_>>();
        knots.sort_unstable_by(f64::total_cmp);
        knots.dedup();
        let mut smoothed = Vec::with_capacity(keys.len());
        for (index, center) in keys.iter().enumerate() {
            let first = index.saturating_sub(KEYFRAME_REACH);
            let last = (index + KEYFRAME_REACH + 1).min(keys.len());
            let contributors = keys[first..last]
                .iter()
                .map(|other| {
                    let distance = (other.pts_seconds - center.pts_seconds) / KEYFRAME_SIGMA;
                    (
                        (-0.5 * distance * distance).exp(),
                        other,
                        origin[center.frame_index].then(origin[other.frame_index].inverse()),
                    )
                })
                .collect::<Vec<_>>();
            let total: f64 = contributors.iter().map(|v| v.0).sum();
            let mut nodes = vec![0.; DELTM_BOARD_ROWS * DELTM_BOARD_COLUMNS * knots.len()];
            for (node, values) in nodes.chunks_exact_mut(knots.len()).enumerate() {
                let x = (f64::from((node % DELTM_BOARD_COLUMNS) as u32) + 0.5)
                    / DELTM_BOARD_COLUMNS as f64;
                let y = (f64::from((node / DELTM_BOARD_COLUMNS) as u32) + 0.5)
                    / DELTM_BOARD_ROWS as f64;
                for &(weight, other, motion) in &contributors {
                    let (x, y) = motion.apply(x, y);
                    for (v, &knot) in values.iter_mut().zip(&knots) {
                        *v += weight / total * eval_grid_ev(&other.board, knot, x, y);
                    }
                }
            }
            smoothed.push(MonotoneCurveBoard::from_nodes(knots.clone(), nodes)?);
        }
        for (key, board) in keys.iter_mut().zip(smoothed) {
            key.board = board;
        }
        Ok(Self {
            keys,
            origin,
            thumb_size,
        })
    }

    pub fn frame(&self, index: usize, pts_seconds: f64) -> Result<LiveFrameCurves<'_>> {
        let origin = *self
            .origin
            .get(index)
            .ok_or_else(|| invalid("frame outside motion timeline"))?;
        if !pts_seconds.is_finite() {
            return Err(invalid("invalid video frame time"));
        }
        let right = self
            .keys
            .partition_point(|key| key.pts_seconds < pts_seconds)
            .min(self.keys.len() - 1);
        let left = if pts_seconds >= self.keys[right].pts_seconds {
            right
        } else {
            right.saturating_sub(1)
        };
        let a = &self.keys[left];
        let b = &self.keys[right];
        let amount = if left == right {
            0.
        } else {
            (pts_seconds - a.pts_seconds) / (b.pts_seconds - a.pts_seconds)
        };
        Ok(LiveFrameCurves {
            first: a,
            last: b,
            amount,
            thumb: self.thumb_size,
            first_motion: origin.then(self.origin[a.frame_index].inverse()),
            last_motion: origin.then(self.origin[b.frame_index].inverse()),
        })
    }
}

pub struct LiveFrameCurves<'a> {
    first: &'a LiveKeyframe,
    last: &'a LiveKeyframe,
    amount: f64,
    first_motion: GlobalMotion,
    last_motion: GlobalMotion,
    thumb: (usize, usize),
}

impl LiveFrameCurves<'_> {
    fn scene(&self, input_y: f32, x: f64, y: f64) -> f32 {
        let (ax, ay) = self.first_motion.apply(x, y);
        let a = eval_luma_grid_y(&self.first.board, input_y, ax, ay);
        if self.amount == 0. {
            return a;
        }
        let (bx, by) = self.last_motion.apply(x, y);
        let b = eval_luma_grid_y(&self.last.board, input_y, bx, by);
        geometric_blend(a, b, self.amount)
    }

    fn core(&self, current_y: f32, peak: f32, x: f64, y: f64) -> f32 {
        if peak <= LIVE_CLIP_THRESHOLD {
            return current_y;
        }
        let sample = |key: &LiveKeyframe, motion: GlobalMotion| {
            let (sx, sy) = motion.apply(x, y);
            sample_bilinear(
                &key.scene_y,
                self.thumb,
                sx * self.thumb.0 as f64 - 0.5,
                sy * self.thumb.1 as f64 - 0.5,
            )[0]
        };
        let a = sample(self.first, self.first_motion);
        let observation = if self.amount == 0. {
            a
        } else {
            geometric_blend(a, sample(self.last, self.last_motion), self.amount)
        };
        // Test the same coded pixel at admission and when applying the
        // observation. Only positive scene energy within the clipped core enters.
        super::recover_clipped_highlight_core(current_y, observation, peak, LIVE_CLIP_THRESHOLD)
    }

    /// Physical scene luminance: the inverse-LTM curve without the display
    /// shoulder. This is the quantity a paired HDR still's gain is a function
    /// of, so the native-look fit compares it with the still, not with the
    /// shoulder-compressed display value.
    pub fn scene_y(&self, input_y: f32, sdr_peak: f32, x: f64, y: f64) -> f32 {
        self.core(self.scene(input_y, x, y), sdr_peak, x, y)
    }

    pub fn de_ltm_y(&self, unstyled_y: f32, sdr_peak: f32, x: f64, y: f64) -> f32 {
        const GAMMA_ONE: Bt2100Shoulder = Bt2100Shoulder { gamma_ootf: 1. };
        GAMMA_ONE.map_luminance(self.scene_y(unstyled_y, sdr_peak, x, y))
    }

    /// Apply the paired still's own gain curve. Nothing here decides which
    /// pixels are highlights: the still does, through its gain at the same
    /// object point. A sunlit diffuse surface the still leaves at unit gain
    /// therefore keeps its SDR luminance even when it is the brightest thing
    /// in an otherwise dark frame.
    pub fn native_y(
        &self,
        sdr_y: f32,
        sdr_peak: f32,
        x: f64,
        y: f64,
        anchor: &NativeLookAnchor,
    ) -> f32 {
        // Fade the still's gain out below the shadow noise floor; a gain
        // measured from a much brighter neighbour must not lift deep shadow.
        let guard = smoothstep(sdr_y, 0.30, 0.50);
        if guard == 0. {
            return sdr_y;
        }
        let gain_ev = anchor.gain_ev(self.scene_y(sdr_y, sdr_peak, x, y)) * f64::from(guard);
        if gain_ev <= 0. {
            return sdr_y;
        }
        (f64::from(sdr_y) * gain_ev.exp2()).min(f64::from(anchor.headroom)) as f32
    }

    pub fn render(
        &self,
        color: &LinearPixel,
        sdr: &LinearPixel,
        x: f64,
        y: f64,
        anchor: Option<&NativeLookAnchor>,
    ) -> LinearPixel {
        let y_in = positive_luminance(color);
        let peak = sdr[0].max(sdr[1]).max(sdr[2]);
        let y_out = match anchor {
            Some(calibration) => self.native_y(y_in, peak, x, y, calibration),
            None => self.de_ltm_y(y_in, peak, x, y),
        };
        render_deltm_color(
            [color[0], color[1], color[2]],
            y_out,
            peak,
            LIVE_CLIP_THRESHOLD,
            None,
        )
    }
}

fn geometric_blend(a: f32, b: f32, amount: f64) -> f32 {
    let a = f64::from(a).max(EPS).log2();
    let b = f64::from(b).max(EPS).log2();
    (a + (b - a) * amount).exp2() as f32
}

const NATIVE_GAIN_BINS: usize = 16;
const NATIVE_GAIN_MIN_OBSERVATIONS: usize = 32;
/// A still that gains a diffuse surface by no more than this is leaving it
/// alone. Expressed in EV so the threshold does not move with level.
const GAIN_DEADZONE_EV: f64 = 0.03;

/// The paired still's gain as a function of the physical scene luminance the
/// video carries: `G_scene(log2 Y_scene)`, in EV, monotone non-decreasing.
#[derive(Clone, Debug)]
pub struct NativeLookAnchor {
    pub(super) supported: bool,
    scene_knots_ev: Vec<f64>,
    gain_values_ev: Vec<f64>,
    headroom: f32,
}

impl NativeLookAnchor {
    /// Fit `G_scene` from co-located pairs of the video's physical scene
    /// luminance and the still's gain `(HDR still / SDR still)` at the same
    /// object point.
    ///
    /// Physical scene luminance separates a sunlit diffuse surface from a
    /// specular even when both reach a similar SDR code value, so the curve
    /// can follow the still without an SDR luminance gate and without passing
    /// the video through the display shoulder first. Gains at or below the
    /// dead zone stay at unit gain, which is what the still reports for a
    /// diffuse surface it does not lift.
    pub fn fit(observations: impl Iterator<Item = (f32, f32)>, headroom: f32) -> Result<Self> {
        if !headroom.is_finite() || headroom <= 1. {
            return Err(invalid(
                "native-look video requires a resolved HDR still headroom",
            ));
        }
        let headroom = headroom.min((HDR_MASTER_HEADROOM as f32).next_down());
        let max_gain_ev = f64::from(headroom).log2();
        let mut pairs: Vec<(f64, f64)> = observations
            .filter(|(scene, gain)| {
                scene.is_finite() && gain.is_finite() && *scene > 0. && *gain > 0.
            })
            .map(|(scene, gain)| {
                (
                    f64::from(scene).log2(),
                    f64::from(gain.max(1.)).log2().clamp(0., max_gain_ev),
                )
            })
            .collect();
        if pairs.len() < NATIVE_GAIN_MIN_OBSERVATIONS {
            return Ok(Self::neutral(headroom));
        }
        pairs.sort_unstable_by(|a, b| a.0.total_cmp(&b.0));
        let observed = pairs.len();
        let bins = NATIVE_GAIN_BINS.min(observed / 8).max(2);
        let mut knots = Vec::with_capacity(bins);
        let mut raw = Vec::with_capacity(bins);
        for bin in 0..bins {
            let start = bin * observed / bins;
            let end = ((bin + 1) * observed / bins).max(start + 1).min(observed);
            let mut scene: Vec<f64> = pairs[start..end].iter().map(|pair| pair.0).collect();
            let mut gain: Vec<f64> = pairs[start..end].iter().map(|pair| pair.1).collect();
            scene.sort_unstable_by(f64::total_cmp);
            gain.sort_unstable_by(f64::total_cmp);
            let knot = quantile(&scene, 0.5);
            if knots
                .last()
                .is_some_and(|&previous| knot <= previous + 1e-4)
            {
                continue;
            }
            knots.push(knot);
            raw.push(deadzone(quantile(&gain, 0.5)));
        }
        // Pool Adjacent Violators: a specular is brighter than the diffuse
        // surface around it, so noise is the only reason the bin medians can
        // fall with scene luminance.
        let mut blocks: Vec<(f64, usize)> = Vec::with_capacity(raw.len());
        let count = raw.len();
        for gain in raw {
            blocks.push((gain, 1));
            while let [.., (previous, previous_size), (current, current_size)] = blocks[..] {
                if previous <= current {
                    break;
                }
                blocks.truncate(blocks.len() - 2);
                let size = previous_size + current_size;
                let pooled =
                    (previous * previous_size as f64 + current * current_size as f64) / size as f64;
                blocks.push((pooled, size));
            }
        }
        let mut gains = Vec::with_capacity(count);
        for (gain, size) in blocks {
            gains.extend(std::iter::repeat_n(deadzone(gain.min(max_gain_ev)), size));
        }
        if knots.len() < 2 || knots.len() != gains.len() {
            return Ok(Self::neutral(headroom));
        }
        Ok(Self {
            supported: true,
            scene_knots_ev: knots,
            gain_values_ev: gains,
            headroom,
        })
    }

    fn neutral(headroom: f32) -> Self {
        Self {
            supported: false,
            scene_knots_ev: vec![0., 1.],
            gain_values_ev: vec![0., 0.],
            headroom,
        }
    }

    /// Evaluate a disjoint set of co-located (scene Y, still HDR/SDR)
    /// observations. A sparse fit's neutral fallback is not an observed anchor.
    /// The caller owns the spatial split, registration and acceptance threshold.
    #[cfg(test)]
    pub fn held_out_p95_ev(&self, observations: impl Iterator<Item = (f32, f32)>) -> Result<f64> {
        if !self.supported {
            return Err(invalid("insufficient gain anchor support"));
        }
        let mut errors = Vec::new();
        for (scene, gain) in observations {
            if !scene.is_finite() || scene <= 0. || !gain.is_finite() || gain <= 0. {
                return Err(invalid("invalid held-out gain observation"));
            }
            errors.push((self.gain_ev(scene) - f64::from(gain.max(1.)).log2()).abs());
        }
        if errors.len() < NATIVE_GAIN_MIN_OBSERVATIONS {
            return Err(invalid("insufficient held-out gain observations"));
        }
        let at = errors.len() * 95 / 100;
        Ok(*errors.select_nth_unstable_by(at, f64::total_cmp).1)
    }

    /// Gain in EV for a physical scene luminance. The dead zone is enforced
    /// again here so an interpolated value cannot faintly brighten a diffuse
    /// surface.
    pub fn gain_ev(&self, scene_y: f32) -> f64 {
        deadzone(self.interpolate(f64::from(scene_y).max(EPS).log2()))
    }

    fn interpolate(&self, scene_ev: f64) -> f64 {
        let knots = &self.scene_knots_ev;
        let gains = &self.gain_values_ev;
        if scene_ev <= knots[0] {
            return gains[0];
        }
        let last = knots.len() - 1;
        if scene_ev >= knots[last] {
            return gains[last];
        }
        let index = knots
            .partition_point(|&knot| knot <= scene_ev)
            .saturating_sub(1)
            .min(last - 1);
        let fraction = (scene_ev - knots[index]) / (knots[index + 1] - knots[index]);
        gains[index] + fraction * (gains[index + 1] - gains[index])
    }
}

fn deadzone(gain_ev: f64) -> f64 {
    if gain_ev <= GAIN_DEADZONE_EV {
        0.
    } else {
        gain_ev
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn simple_key(frame_index: usize, pts_seconds: f64, offset: f64) -> LiveKeyframe {
        let nodes = [offset, offset + 1.].repeat(DELTM_BOARD_ROWS * DELTM_BOARD_COLUMNS);
        LiveKeyframe {
            frame_index,
            pts_seconds,
            board: MonotoneCurveBoard::from_nodes(vec![0., 1.], nodes).unwrap(),
            scene_y: vec![[12.]; 8 * 8],
        }
    }

    #[test]
    fn moving_frame_uses_the_same_scene_nodes_during_smoothing_and_evaluation() {
        let key = |index, time, shift| {
            let mut nodes = Vec::new();
            for _ in 0..DELTM_BOARD_ROWS {
                for x in 0..DELTM_BOARD_COLUMNS {
                    let offset = (x as f64 + 0.5) / DELTM_BOARD_COLUMNS as f64 + shift;
                    nodes.extend([offset, offset + 1.]);
                }
            }
            LiveKeyframe {
                frame_index: index,
                pts_seconds: time,
                board: MonotoneCurveBoard::from_nodes(vec![0., 1.], nodes).unwrap(),
                scene_y: vec![[1.]; 8 * 8],
            }
        };
        let motion = |dx| GlobalMotion::similarity([1., 0., dx, 0.], 4. / 3.);
        let sequence = LiveCurveSequence::new(
            vec![key(0, 0., 0.), key(2, 0.5, 0.1)],
            vec![motion(0.), motion(0.18), motion(0.1)],
            (8, 8),
        )
        .unwrap();
        let measured = sequence.frame(1, 0.25).unwrap().scene(1., 0.4, 0.5).log2();
        assert!((measured - 0.58).abs() < 1e-5, "{measured}");
    }

    #[test]
    fn two_sided_smoothing_and_pts_interpolation_keep_diffuse_native() {
        let curves = LiveCurveSequence::new(
            vec![simple_key(0, 0., 0.), simple_key(2, 0.5, 2.)],
            vec![GlobalMotion::IDENTITY; 3],
            (8, 8),
        )
        .unwrap();
        let start = curves.frame(0, 0.).unwrap().scene(1., 0.3, 0.3);
        let middle = curves.frame(1, 0.25).unwrap();
        let end = curves.frame(2, 0.5).unwrap().scene(1., 0.3, 0.3);
        assert!(start > 1. && end < 4.);
        assert!((middle.scene(1., 0.3, 0.3) - 2.).abs() < 1e-5);
        assert_eq!(middle.core(2., LIVE_CLIP_THRESHOLD, 0.4, 0.4), 2.);
        assert!(middle.core(2., 0.97, 0.4, 0.4) > 2.);
    }

    /// Production sees a 128x96 LinearThumbnail: 8 pixels per 12x16 board node.
    const THUMB: (usize, usize) = (128, 96);

    fn thumbnail(rows: impl Fn(usize, usize) -> (f32, f32)) -> (Vec<[f32; 1]>, Vec<[f32; 1]>) {
        let (width, height) = THUMB;
        let mut base = Vec::with_capacity(width * height);
        let mut scene = Vec::with_capacity(width * height);
        for row in 0..height {
            for column in 0..width {
                let (base_y, scene_y) = rows(row, column);
                base.push([base_y]);
                scene.push([scene_y]);
            }
        }
        (base, scene)
    }

    /// A horizontal exposure ramp keeps the fit knots well conditioned.
    fn ramp(column: usize) -> f32 {
        0.10 + 0.50 * column as f32 / 127.
    }

    #[test]
    fn keyframe_edge_taper_keeps_the_boundary_ring() {
        for row in 0..THUMB.1 {
            for column in 0..THUMB.0 {
                let edge = column
                    .min(THUMB.0 - 1 - column)
                    .min(row.min(THUMB.1 - 1 - row));
                let expected = match edge {
                    0 => 0.15,
                    1 => 0.50,
                    _ => 1.0,
                };
                assert_eq!(
                    keyframe_weight(column, row, THUMB, true),
                    expected,
                    "column {column} row {row}"
                );
            }
        }
        assert_eq!(keyframe_weight(64, 0, THUMB, false), 0.);
    }

    #[test]
    fn keyframe_top_edge_fit_does_not_drift_on_a_sky_gradient() {
        // The sky brightens upwards by 0.06 EV per thumbnail row. A border the
        // fit cannot see leaves the top board rows extrapolating from below,
        // so the frame edge reads darker than the thumbnail measured it.
        let (base, scene) = thumbnail(|row, column| {
            let base_y = ramp(column);
            (base_y, base_y * (0.06 * (THUMB.1 - 1 - row) as f32).exp2())
        });
        let key = LiveKeyframe::fit(0, 0., &base, scene, THUMB).unwrap();
        let column = 64;
        let base_y = ramp(column);
        let x = (column as f64 + 0.5) / THUMB.0 as f64;
        let mut drift = 0.;
        for row in 0..5 {
            let y = (row as f64 + 0.5) / THUMB.1 as f64;
            let truth = f64::from(0.06 * (THUMB.1 - 1 - row) as f32);
            let recovered = eval_luma_grid_y(&key.board, base_y, x, y).log2();
            let error = f64::from(recovered - base_y.log2()) - truth;
            assert!(error.abs() < 0.25, "row {row} errs {error} EV");
            drift += error;
        }
        let drift = drift / 5.;
        assert!(drift.abs() < 0.18, "top edge drifts {drift} EV");
    }

    #[test]
    fn sparse_or_misregistered_gain_anchors_cannot_pass_a_holdout() {
        let pairs = |offset: f32| {
            (0..2048).map(move |i| {
                let y = 2f32.powf((i as f32 + offset) / 512. - 1.);
                (y, y.clamp(1., 4.))
            })
        };
        let sparse = NativeLookAnchor::fit(pairs(0.).take(1), 4.).unwrap();
        assert!(sparse.held_out_p95_ev(pairs(0.5)).is_err());
        let model = NativeLookAnchor::fit(pairs(0.), 4.).unwrap();
        assert!(model.held_out_p95_ev(pairs(0.5).take(3)).is_err());
        assert!(model.held_out_p95_ev(pairs(0.5)).unwrap() < 0.15);
        let wrong = pairs(0.5)
            .rev()
            .zip(pairs(0.5))
            .map(|((x, _), (_, g))| (x, g));
        assert!(model.held_out_p95_ev(wrong).unwrap() > 1.);
    }

    /// The paired still leaves every surface below 2.0 scene luminance at unit
    /// gain and lifts the speculars above it. That is the whole input: the
    /// video pixel's own SDR code value plays no part in choosing a gain.
    fn still_gain_anchor() -> NativeLookAnchor {
        NativeLookAnchor::fit(
            (0..512).map(|index| {
                let scene = 0.20 + index as f32 * 0.0075;
                (scene, (scene / 2.).max(1.))
            }),
            4.,
        )
        .unwrap()
    }

    /// The keyframe with this offset maps `sdr_y` to `sdr_y * 2^offset`
    /// physical scene luminance for every SDR value at or below 1.0.
    fn offset_key(offset_ev: f32) -> LiveCurveSequence {
        LiveCurveSequence::new(
            vec![
                simple_key(0, 0., f64::from(offset_ev)),
                simple_key(2, 0.5, f64::from(offset_ev)),
            ],
            vec![GlobalMotion::IDENTITY; 3],
            (8, 8),
        )
        .unwrap()
    }

    #[test]
    fn bright_diffuse_surface_keeps_its_sdr_luminance() {
        let anchor = still_gain_anchor();
        // 0.88 is the brightest luminance in its neighbourhood and above the
        // removed SDR gate, but its physical scene luminance stays in the
        // still's unit-gain region.
        let curves = offset_key(0.);
        let frame = curves.frame(0, 0.).unwrap();
        let output = frame.native_y(0.88, 0.90, 0.5, 0.5, &anchor);
        assert_eq!(output, 0.88);
    }

    #[test]
    fn specular_takes_the_still_gain_without_a_shoulder() {
        let anchor = still_gain_anchor();
        // scene 3.0 -> the still's gain is 1.5, so its HDR luminance is 1.35
        // at 0.90 SDR luminance. Headroom 4.0 is far above that, so a second
        // compression would leave a visible deficit here.
        let curves = offset_key((3.0_f32 / 0.90).log2());
        let frame = curves.frame(0, 0.).unwrap();
        let output = frame.native_y(0.90, 0.90, 0.5, 0.5, &anchor);
        assert!((output - 1.35).abs() < 0.03, "{output}");
    }

    #[test]
    fn shadow_noise_guard_holds_the_gain_out_of_dark_pixels() {
        let anchor = still_gain_anchor();
        let curves = offset_key(15_f32.log2());
        let frame = curves.frame(0, 0.).unwrap();
        // The scene luminance of this pixel is 3.0, but a 0.20 SDR luminance
        // is inside the shadow noise floor.
        assert_eq!(frame.native_y(0.20, 0.30, 0.5, 0.5, &anchor), 0.20);
        let ramped = frame.native_y(0.40, 0.40, 0.5, 0.5, &anchor);
        assert!(ramped > 0.40 && ramped < 0.40 * 1.5, "{ramped}");
    }
}
