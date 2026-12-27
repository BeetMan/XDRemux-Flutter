// SPDX-License-Identifier: GPL-3.0-only
// Adapted from 21Z121Z1/XDRemux (634f1066), crates/xdremux-hdr/src/de_ltm.
use super::{invalid, Result, EPS};

pub const DELTM_BOARD_ROWS: usize = 12;
pub const DELTM_BOARD_COLUMNS: usize = 16;
const NODE_COUNT: usize = DELTM_BOARD_ROWS * DELTM_BOARD_COLUMNS;
const FIT_KNOTS: usize = 9;
const HUBER_DELTA_EV: f64 = 0.15;

/// A 12×16 board of monotone log-luminance curves. Each row-major spatial
/// node stores its output EV at every common input EV knot. This form can
/// be resampled spatially or blended over time by a frame pipeline.
#[derive(Debug, Clone, PartialEq)]
pub struct MonotoneCurveBoard {
    knots_ev: Vec<f64>,
    nodes_ev: Vec<f64>,
}

impl MonotoneCurveBoard {
    pub fn from_nodes(knots_ev: Vec<f64>, nodes_ev: Vec<f64>) -> Result<Self> {
        if knots_ev.len() < 2
            || knots_ev.iter().any(|v| !v.is_finite())
            || knots_ev.windows(2).any(|p| p[0] >= p[1])
            || knots_ev.len().checked_mul(NODE_COUNT) != Some(nodes_ev.len())
            || nodes_ev.iter().any(|v| !v.is_finite())
            || nodes_ev
                .chunks_exact(knots_ev.len())
                .any(|n| n.windows(2).any(|p| p[0] > p[1]))
        {
            return Err(invalid("invalid monotone curve board knots or node values"));
        }
        Ok(Self { knots_ev, nodes_ev })
    }

    pub(super) fn knots_ev(&self) -> &[f64] {
        &self.knots_ev
    }

    fn segment(&self, input_ev: f64) -> (usize, f64) {
        let knots = &self.knots_ev;
        let k = knots
            .partition_point(|&v| v <= input_ev)
            .saturating_sub(1)
            .min(knots.len() - 2);
        (k, (input_ev - knots[k]) / (knots[k + 1] - knots[k]))
    }

    fn interpolate(&self, node: usize, k: usize, fraction: f64) -> f64 {
        let start = node * self.knots_ev.len() + k;
        let v = &self.nodes_ev[start..start + 2];
        v[0] + fraction * (v[1] - v[0])
    }
}

#[derive(Clone, Copy)]
struct NodeBlend {
    index: [usize; 4],
    weight: [f64; 4],
}

impl NodeBlend {
    fn at(x: f64, y: f64) -> Self {
        let interp = |center: f64, count: usize| {
            let coord = (center * count as f64 - 0.5).clamp(0., (count - 1) as f64);
            let lo = coord.floor() as usize;
            (lo, (lo + 1).min(count - 1), coord - lo as f64)
        };
        let (x0, x1, wx) = interp(x, DELTM_BOARD_COLUMNS);
        let (y0, y1, wy) = interp(y, DELTM_BOARD_ROWS);
        Self {
            index: [
                y0 * DELTM_BOARD_COLUMNS + x0,
                y0 * DELTM_BOARD_COLUMNS + x1,
                y1 * DELTM_BOARD_COLUMNS + x0,
                y1 * DELTM_BOARD_COLUMNS + x1,
            ],
            weight: [
                (1. - wx) * (1. - wy),
                wx * (1. - wy),
                (1. - wx) * wy,
                wx * wy,
            ],
        }
    }
}

/// Evaluate the board at the actual full-resolution pixel luminance and
/// normalized pixel-center coordinates. Only curve parameters are blended
/// spatially.
pub fn eval_luma_grid_y(board: &MonotoneCurveBoard, pixel_y: f32, x: f64, y: f64) -> f32 {
    eval_grid_ev(board, f64::from(pixel_y).max(EPS).log2(), x, y).exp2() as f32
}

pub(super) fn eval_grid_ev(board: &MonotoneCurveBoard, input_ev: f64, x: f64, y: f64) -> f64 {
    let (k, t) = board.segment(input_ev);
    let blend = NodeBlend::at(x, y);
    blend
        .index
        .iter()
        .zip(blend.weight)
        .map(|(&node, weight)| weight * board.interpolate(node, k, t))
        .sum()
}

struct Sample {
    blend: NodeBlend,
    basis: [f64; FIT_KNOTS],
    weight: f64,
    target: f64,
}

pub(super) fn quantile(sorted: &[f64], q: f64) -> f64 {
    let i = (sorted.len() - 1) as f64 * q;
    let lo = i.floor() as usize;
    let hi = i.ceil() as usize;
    sorted[lo] + (sorted[hi] - sorted[lo]) * (i - lo as f64)
}

/// Fit Route A's robust local curve objective to registered log-luminance
/// thumbnails, with optional per-sample confidence expressed by weights
/// (zero excludes a sample). Input and output values are log2 light levels.
pub fn fit_monotone_local_grid_weighted(
    base_ev: &[f32],
    target_ev: &[f32],
    weights: &[f32],
    dimensions: (usize, usize),
) -> Result<MonotoneCurveBoard> {
    let (w, h) = dimensions;
    if w.checked_mul(h) != Some(base_ev.len())
        || w == 0
        || h == 0
        || base_ev.len() != target_ev.len()
        || weights.len() != base_ev.len()
        || weights.iter().any(|v| !v.is_finite() || *v < 0.)
    {
        return Err(invalid(
            "invalid local curve observation geometry or weights",
        ));
    }
    let mut selected: Vec<_> = (0..base_ev.len())
        .filter(|&i| weights[i] > 0.05 && base_ev[i].is_finite() && target_ev[i].is_finite())
        .collect();
    if selected.len() > 80_000 {
        selected = selected
            .iter()
            .step_by((selected.len() / 60_000).max(2))
            .copied()
            .collect();
    }
    if selected.len() < 96 {
        return Err(invalid(
            "insufficient LinearThumbnail observations for a 12×16 curve fit",
        ));
    }
    let strong: Vec<_> = selected
        .iter()
        .copied()
        .filter(|&i| weights[i] > 0.35)
        .collect();
    let offsets_from = if strong.is_empty() {
        &selected
    } else {
        &strong
    };
    let mut offsets: Vec<_> = offsets_from
        .iter()
        .map(|&i| f64::from(target_ev[i]) - f64::from(base_ev[i]))
        .collect();
    offsets.sort_unstable_by(f64::total_cmp);
    let exposure = quantile(&offsets, 0.5);
    let mut source: Vec<_> = (if strong.len() >= 64 {
        &strong
    } else {
        &selected
    })
    .iter()
    .map(|&i| f64::from(base_ev[i]))
    .collect();
    source.sort_unstable_by(f64::total_cmp);
    let mut knots: [f64; FIT_KNOTS] =
        std::array::from_fn(|i| quantile(&source, 0.01 + 0.98 * i as f64 / (FIT_KNOTS - 1) as f64));
    for i in 1..FIT_KNOTS {
        knots[i] = knots[i].max(knots[i - 1] + 0.05);
    }
    knots[0] = knots[0].min(source[0] - 0.5);
    knots[FIT_KNOTS - 1] = knots[FIT_KNOTS - 1].max(source[source.len() - 1] + 0.5);
    let widths: [f64; FIT_KNOTS - 1] = std::array::from_fn(|i| knots[i + 1] - knots[i]);
    let total_weight: f64 = selected.iter().map(|&i| f64::from(weights[i])).sum();
    let samples: Vec<_> = selected
        .iter()
        .map(|&i| {
            let x = (i % w) as f64 + 0.5;
            let y = (i / w) as f64 + 0.5;
            let mut basis = [1.; FIT_KNOTS];
            for j in 0..FIT_KNOTS - 1 {
                basis[j + 1] = ((f64::from(base_ev[i]) - knots[j]) / widths[j]).clamp(0., 1.);
            }
            Sample {
                blend: NodeBlend::at(x / w as f64, y / h as f64),
                basis,
                weight: f64::from(weights[i]) / total_weight,
                target: f64::from(target_ev[i]) - exposure,
            }
        })
        .collect();
    let solution = solve(&samples, knots[0], widths);
    let nodes = solution
        .iter()
        .flat_map(|node| {
            let mut ev = exposure;
            node.map(|increment| {
                ev += increment;
                ev
            })
        })
        .collect();
    MonotoneCurveBoard::from_nodes(knots.into(), nodes)
}

type Increments = [f64; FIT_KNOTS];

/// Projected accelerated gradient, with a diagonal bound on the objective's
/// Hessian. Use EV increments as the unknowns so narrow knots do not make
/// the data term ill-conditioned.
fn solve(samples: &[Sample], first: f64, widths: [f64; FIT_KNOTS - 1]) -> Vec<Increments> {
    let prior = std::array::from_fn(|i| if i == 0 { first } else { widths[i - 1] });
    let mut lower = prior.map(|v| 0.45 * v);
    let mut upper = prior.map(|v| 2.6 * v);
    lower[0] = first - 6.;
    upper[0] = first + 6.;

    let anchor = 2. * 2e-4 / (NODE_COUNT * FIT_KNOTS) as f64;
    let down = 2. * 1.5 / ((DELTM_BOARD_ROWS - 1) * DELTM_BOARD_COLUMNS * FIT_KNOTS) as f64;
    let right = 2. * 1.5 / (DELTM_BOARD_ROWS * (DELTM_BOARD_COLUMNS - 1) * FIT_KNOTS) as f64;
    let bend = 2. * 0.5 / (NODE_COUNT * (FIT_KNOTS - 2)) as f64;
    let inverse = widths.map(f64::recip);

    let mut diagonal = vec![[anchor; FIT_KNOTS]; NODE_COUNT];
    for (i, diag) in diagonal.iter_mut().enumerate() {
        let row = i / DELTM_BOARD_COLUMNS;
        let column = i % DELTM_BOARD_COLUMNS;
        let vertical = u32::from(row > 0) + u32::from(row + 1 < DELTM_BOARD_ROWS);
        let horizontal = u32::from(column > 0) + u32::from(column + 1 < DELTM_BOARD_COLUMNS);
        let neighbors = 2. * (down * f64::from(vertical) + right * f64::from(horizontal));
        for value in &mut *diag {
            *value += neighbors;
        }
        for j in 0..FIT_KNOTS - 2 {
            let row_sum = bend * (inverse[j] + inverse[j + 1]);
            diag[j + 1] += row_sum * inverse[j];
            diag[j + 2] += row_sum * inverse[j + 1];
        }
    }
    for sample in samples {
        let row_sum = sample.weight * sample.basis.iter().sum::<f64>();
        for (id, coefficient) in sample.blend.index.into_iter().zip(sample.blend.weight) {
            for (d, b) in diagonal[id].iter_mut().zip(sample.basis) {
                *d += row_sum * coefficient * b;
            }
        }
    }
    let mut previous = vec![prior; NODE_COUNT];
    let mut point = previous.clone();
    let mut gradient = vec![[0.; FIT_KNOTS]; NODE_COUNT];
    for iteration in 0..160 {
        for i in 0..NODE_COUNT {
            gradient[i] = std::array::from_fn(|j| anchor * (point[i][j] - prior[j]));
            for j in 0..FIT_KNOTS - 2 {
                let change =
                    bend * (point[i][j + 1] * inverse[j] - point[i][j + 2] * inverse[j + 1]);
                gradient[i][j + 1] += change * inverse[j];
                gradient[i][j + 2] -= change * inverse[j + 1];
            }
        }
        for i in 0..NODE_COUNT {
            for (neighbor, penalty) in [
                (
                    (i / DELTM_BOARD_COLUMNS + 1 < DELTM_BOARD_ROWS)
                        .then_some(i + DELTM_BOARD_COLUMNS),
                    down,
                ),
                (
                    (i % DELTM_BOARD_COLUMNS + 1 < DELTM_BOARD_COLUMNS).then_some(i + 1),
                    right,
                ),
            ] {
                if let Some(neighbor) = neighbor {
                    for j in 0..FIT_KNOTS {
                        let change = penalty * (point[i][j] - point[neighbor][j]);
                        gradient[i][j] += change;
                        gradient[neighbor][j] -= change;
                    }
                }
            }
        }
        for sample in samples {
            let neighbors = sample.blend.index.into_iter().zip(sample.blend.weight);
            let pred: f64 = neighbors
                .clone()
                .map(|(i, w)| {
                    w * point[i]
                        .iter()
                        .zip(sample.basis)
                        .map(|(v, b)| v * b)
                        .sum::<f64>()
                })
                .sum();
            let error =
                sample.weight * (pred - sample.target).clamp(-HUBER_DELTA_EV, HUBER_DELTA_EV);
            for (i, weight) in neighbors {
                let change = error * weight;
                for (g, basis) in gradient[i].iter_mut().zip(sample.basis) {
                    *g += change * basis;
                }
            }
        }
        let momentum = iteration as f64 / (iteration + 3) as f64;
        for i in 0..NODE_COUNT {
            for j in 0..FIT_KNOTS {
                let next =
                    (point[i][j] - gradient[i][j] / diagonal[i][j]).clamp(lower[j], upper[j]);
                point[i][j] = next + momentum * (next - previous[i][j]);
                previous[i][j] = next;
            }
        }
    }
    previous
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fit_retains_exposure_and_the_full_resolution_step() {
        let (w, h) = (64, 48);
        let base: Vec<_> = (0..w * h).map(|i| -5. + (i % 43) as f32 * 0.12).collect();
        let exposure: Vec<_> = base.iter().map(|v| v + 0.8).collect();
        let weights = vec![1.; w * h];
        let board = fit_monotone_local_grid_weighted(&base, &exposure, &weights, (w, h)).unwrap();
        for (u, x) in [(0.03125, 0.4999), (1.0, 0.5001)] {
            let result = eval_luma_grid_y(&board, u, x, 0.51);
            assert!(((result / u).log2() - 0.8).abs() < 1e-5);
        }
        assert!(
            fit_monotone_local_grid_weighted(&base, &exposure, &vec![0.; w * h], (w, h)).is_err()
        );
    }

    #[test]
    fn spatial_fit_matches_a_known_monotone_surface_and_downweights_an_outlier() {
        let (w, h) = (128, 96);
        let base: Vec<_> = (0..w * h).map(|i| -5. + (i % 83) as f32 * 0.075).collect();
        let clean: Vec<_> = base
            .iter()
            .enumerate()
            .map(|(i, &v)| 1.24 * v + (i % w) as f32 / w as f32 * 1.2)
            .collect();
        let mut target = clean.clone();
        let mut weights = vec![1.; w * h];
        for i in (0..w * h).step_by(23) {
            target[i] += 3.;
            weights[i] = 0.08;
        }
        let b = fit_monotone_local_grid_weighted(&base, &target, &weights, (w, h)).unwrap();
        let mae: f64 = base
            .iter()
            .enumerate()
            .map(|(i, &v)| {
                let x = ((i % w) as f64 + 0.5) / w as f64;
                let y = ((i / w) as f64 + 0.5) / h as f64;
                f64::from((eval_luma_grid_y(&b, v.exp2(), x, y).log2() - clean[i]).abs())
            })
            .sum::<f64>()
            / base.len() as f64;
        assert!(mae < 0.04, "{mae} EV");
        // Antigravity v4 SciPy L-BFGS-B values for this same weighted surface.
        for (i, expected) in [
            (10, -5.150194),
            (100, -3.683676),
            (1000, -4.883274),
            (3303, 0.904847),
            (7500, -2.695483),
            (10000, -2.337382),
            (12000, -0.832163),
        ] {
            let x = ((i % w) as f64 + 0.5) / w as f64;
            let y = ((i / w) as f64 + 0.5) / h as f64;
            let actual = eval_luma_grid_y(&b, base[i].exp2(), x, y).log2();
            assert!(
                (actual - expected).abs() < 0.025,
                "at {i}: {actual} EV vs {expected} EV"
            );
        }
    }
}
