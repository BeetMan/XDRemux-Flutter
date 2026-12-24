//! YuNet face detector stride-wise decoder and the 478-point face-landmark
//! input contract for the portable (ONNX) path.
//!
//! Research baseline: `wt-portable-styles3/docs/research/portable-styles3-20261213.md`
//! §3.1–3.3. The OpenCV Zoo YuNet model exposes 12 outputs (stride 8/16/32,
//! each with `cls`, `obj`, `bbox`, `kps`); the generic first-output parser
//! cannot build boxes. This decoder walks every stride, scores
//! `sqrt(cls * obj)`, decodes center/offset, restores width/height by
//! `exp`, applies IoU NMS, and decodes the five keypoints.
//!
//! Input conventions (verified against the research diagnostics):
//! - Detector: fixed 640×640, NCHW `[1,3,640,640]`, **BGR** channel order
//!   (OpenCV training convention), float32 pixel scale **0–255** (no `/255`,
//!   no mean/std subtraction). This 0–255 convention applies **only** to this
//!   specific `face_detection_yunet_2023mar.onnx` detector; do not apply it to
//!   other models. The research spike recorded 0 faces on RGB input and 1 face
//!   (confidence 0.8398) once only the detector input was swapped to BGR;
//!   landmark crops still use the original RGB.
//! - Landmark: 478-point Face Mesh V2, **NHWC** `[N,256,256,3]`, RGB,
//!   0–255. The 2023mar ONNX audit confirms this contract; upstream's example
//!   manifest declared 192×192 without `nhwc`, which fails on shape mismatch
//!   once detection actually reaches the landmark model.
//!
//! Coordinates: all boxes and keypoints are normalized `0..=1`, top-left
//! origin, x horizontal, y vertical, in the display-oriented raster handed to
//! the detector (the caller orients EXIF rotation before inference).

use crate::portable_models::ModelRoleSpec;

/// YuNet detector fixed input width (pixels).
pub const YUNET_INPUT_W: usize = 640;
/// YuNet detector fixed input height (pixels).
pub const YUNET_INPUT_H: usize = 640;
/// Detection score threshold (OpenCV Zoo wrapper default 0.6).
pub const YUNET_SCORE_THRESHOLD: f64 = 0.6;
/// NMS IoU threshold (OpenCV Zoo wrapper default 0.3).
pub const YUNET_NMS_IOU_THRESHOLD: f64 = 0.3;
/// Hard cap on returned faces per image.
pub const YUNET_MAX_FACES: usize = 8;

/// Face-landmark (478-point) fixed contract.
pub const LANDMARK_478_POINTS: usize = 478;
pub const LANDMARK_478_INPUT_W: u32 = 256;
pub const LANDMARK_478_INPUT_H: u32 = 256;

/// One ONNX output tensor handed to the decoder.
#[derive(Debug, Clone, PartialEq)]
pub struct YunetOutput {
    pub name: String,
    pub dims: Vec<usize>,
    pub data: Vec<f32>,
}

/// Detected face. `bbox_xywh` is normalized `[x, y, width, height]`, top-left
/// origin; `keypoints` are the five YuNet points (right eye, left eye, nose,
/// right mouth corner, left mouth corner) in normalized coordinates.
#[derive(Debug, Clone, PartialEq)]
pub struct YunetFace {
    pub bbox_xywh: [f64; 4],
    pub confidence: f64,
    pub keypoints: [[f64; 2]; 5],
}

const STRIDES: [usize; 3] = [8, 16, 32];

fn face_box_iou(a: [f64; 4], b: [f64; 4]) -> f64 {
    let ax2 = a[0] + a[2];
    let ay2 = a[1] + a[3];
    let bx2 = b[0] + b[2];
    let by2 = b[1] + b[3];
    let iw = (ax2.min(bx2) - a[0].max(b[0])).max(0.0);
    let ih = (ay2.min(by2) - a[1].max(b[1])).max(0.0);
    let inter = iw * ih;
    let union = a[2] * a[3] + b[2] * b[3] - inter;
    if union <= 0.0 {
        0.0
    } else {
        inter / union
    }
}

fn find_output<'a>(outputs: &'a [YunetOutput], name: &str) -> Option<&'a YunetOutput> {
    outputs.iter().find(|o| o.name == name)
}

/// Resolve one stride's output tensor by name, returning a clear error when a
/// required tensor is missing from the output set.
fn require_output<'a>(outputs: &'a [YunetOutput], name: &str) -> Result<&'a YunetOutput, String> {
    find_output(outputs, name).ok_or_else(|| format!("YuNet output '{name}' is missing"))
}

/// Validate one stride tensor's shape and exact data length against the
/// expected anchor grid and channel count.
///
/// Accepted shapes are `[1, anchors, channels]` or `[anchors, channels]`. A
/// wrong anchor count, channel count, or a data buffer shorter/longer than
/// `anchors * channels` is a hard error: the decoder never indexes a short
/// buffer, and it does not silently ignore a malformed stride.
fn check_stride_tensor(
    tensor: &YunetOutput,
    anchors: usize,
    channels: usize,
    kind: &str,
    stride: usize,
) -> Result<(), String> {
    let (n, c) = match tensor.dims.as_slice() {
        [1, n, c] => (*n, *c),
        [n, c] => (*n, *c),
        other => {
            return Err(format!(
                "YuNet {kind}_{stride} has unsupported shape {other:?}; expected [1, {anchors}, {channels}]"
            ));
        }
    };
    if n != anchors {
        return Err(format!(
            "YuNet {kind}_{stride} anchor count {n} does not match grid {anchors}"
        ));
    }
    if c != channels {
        return Err(format!(
            "YuNet {kind}_{stride} channel count {c} does not match expected {channels}"
        ));
    }
    let expected = anchors
        .checked_mul(channels)
        .ok_or_else(|| format!("YuNet {kind}_{stride} length overflow"))?;
    if tensor.data.len() != expected {
        return Err(format!(
            "YuNet {kind}_{stride} buffer has {} values; expected {expected}",
            tensor.data.len()
        ));
    }
    Ok(())
}

/// Decode YuNet faces from the model's 12 stride-wise outputs.
///
/// Returns an error when:
/// - the output set is empty;
/// - any tensor contains a non-finite value;
/// - any of the 12 required stride tensors (`cls`/`obj`/`bbox`/`kps` for
///   strides 8/16/32) is missing, has a mismatched shape/anchor/channel count,
///   or a data buffer whose length does not exactly match the grid.
///
/// A shape-valid image whose decoded scores are all below threshold decodes to
/// an empty list (`Ok(vec![])`); that is the normal "no face" result, not an
/// error.
pub fn decode_yunet_faces(
    outputs: &[YunetOutput],
    input_w: usize,
    input_h: usize,
) -> Result<Vec<YunetFace>, String> {
    if outputs.is_empty() {
        return Err("YuNet returned no outputs".to_owned());
    }
    for output in outputs {
        if output.data.iter().any(|v| !v.is_finite()) {
            return Err(format!(
                "YuNet output '{}' contains non-finite values",
                output.name
            ));
        }
    }

    let mut candidates: Vec<YunetFace> = Vec::new();
    let input_w_f = input_w as f64;
    let input_h_f = input_h as f64;

    for stride in STRIDES {
        let cols = input_w.div_ceil(stride);
        let rows = input_h.div_ceil(stride);
        let anchors = cols
            .checked_mul(rows)
            .ok_or_else(|| format!("YuNet stride {stride} grid size overflow"))?;

        let cls = require_output(outputs, &format!("cls_{stride}"))?;
        let obj = require_output(outputs, &format!("obj_{stride}"))?;
        let bbox = require_output(outputs, &format!("bbox_{stride}"))?;
        let kps = require_output(outputs, &format!("kps_{stride}"))?;

        check_stride_tensor(cls, anchors, 1, "cls", stride)?;
        check_stride_tensor(obj, anchors, 1, "obj", stride)?;
        check_stride_tensor(bbox, anchors, 4, "bbox", stride)?;
        check_stride_tensor(kps, anchors, 10, "kps", stride)?;

        let stride_f = stride as f64;
        for row in 0..rows {
            for col in 0..cols {
                let idx = row * cols + col;
                let cls_score = f64::from(cls.data[idx]).clamp(0.0, 1.0);
                let obj_score = f64::from(obj.data[idx]).clamp(0.0, 1.0);
                let score = (cls_score * obj_score).sqrt();
                if score < YUNET_SCORE_THRESHOLD {
                    continue;
                }

                let bx = f64::from(bbox.data[idx * 4]);
                let by = f64::from(bbox.data[idx * 4 + 1]);
                let bw = f64::from(bbox.data[idx * 4 + 2]);
                let bh = f64::from(bbox.data[idx * 4 + 3]);
                let cx = (col as f64 + bx) * stride_f;
                let cy = (row as f64 + by) * stride_f;
                let w = bw.exp() * stride_f;
                let h = bh.exp() * stride_f;
                if !(w.is_finite() && h.is_finite() && w > 1.0 && h > 1.0) {
                    continue;
                }
                // Pixel-space box, then normalize to the display raster.
                let x0 = (cx - 0.5 * w) / input_w_f;
                let y0 = (cy - 0.5 * h) / input_h_f;
                let x1 = (cx + 0.5 * w) / input_w_f;
                let y1 = (cy + 0.5 * h) / input_h_f;
                // Clamp the endpoints to the raster *before* deriving width and
                // height; a box that collapses to a non-positive area is dropped.
                let x0 = x0.clamp(0.0, 1.0);
                let y0 = y0.clamp(0.0, 1.0);
                let x1 = x1.clamp(0.0, 1.0);
                let y1 = y1.clamp(0.0, 1.0);
                let bw = x1 - x0;
                let bh = y1 - y0;
                if bw <= 0.0 || bh <= 0.0 {
                    continue;
                }

                let mut keypoints = [[0.0_f64; 2]; 5];
                for k in 0..5 {
                    let kx = f64::from(kps.data[idx * 10 + k * 2]);
                    let ky = f64::from(kps.data[idx * 10 + k * 2 + 1]);
                    keypoints[k] = [
                        ((col as f64 + kx) * stride_f / input_w_f).clamp(0.0, 1.0),
                        ((row as f64 + ky) * stride_f / input_h_f).clamp(0.0, 1.0),
                    ];
                }

                candidates.push(YunetFace {
                    bbox_xywh: [x0, y0, bw, bh],
                    confidence: score,
                    keypoints,
                });
            }
        }
    }

    // NMS: highest score first, drop boxes overlapping an already kept box.
    candidates.sort_by(|a, b| b.confidence.total_cmp(&a.confidence));
    let mut kept: Vec<YunetFace> = Vec::new();
    for candidate in candidates {
        let overlapping = kept.iter().any(|existing| {
            face_box_iou(candidate.bbox_xywh, existing.bbox_xywh) > YUNET_NMS_IOU_THRESHOLD
        });
        if overlapping {
            continue;
        }
        kept.push(candidate);
        if kept.len() >= YUNET_MAX_FACES {
            break;
        }
    }
    Ok(kept)
}

/// Validate the 478-point face-landmark model contract against the manifest
/// role declaration: Face Mesh V2 kind, NHWC layout, 256×256 input.
pub fn validate_landmark_478_contract(spec: &ModelRoleSpec) -> Result<(), String> {
    if spec.kind != "mediapipe_face_landmarker" {
        return Err(format!(
            "face_landmarks kind '{}' is not the 478-point Face Mesh V2 model",
            spec.kind
        ));
    }
    if !spec.nhwc {
        return Err(
            "face_landmarks manifest must declare nhwc=true (478-point model is NHWC)".to_owned(),
        );
    }
    match (spec.input_width, spec.input_height) {
        (Some(256), Some(256)) => Ok(()),
        (Some(w), Some(h)) => Err(format!(
            "face_landmarks input must be 256×256, manifest declares {w}×{h}"
        )),
        _ => {
            Err("face_landmarks manifest must declare input_width/input_height 256×256".to_owned())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tensor(name: &str, dims: &[usize], data: &[f32]) -> YunetOutput {
        YunetOutput {
            name: name.to_owned(),
            dims: dims.to_vec(),
            data: data.to_vec(),
        }
    }

    /// Anchor count per stride for a 640×640 input (80² / 40² / 20²).
    fn grid_anchors(stride: usize) -> usize {
        match stride {
            8 => 80 * 80,
            16 => 40 * 40,
            32 => 20 * 20,
            _ => 0,
        }
    }

    /// Build all 12 required stride tensors, zeroed, in the canonical order:
    /// cls/obj/bbox/kps for strides 8, 16, 32.
    fn full_outputs() -> Vec<YunetOutput> {
        let mut out = Vec::new();
        for &stride in &STRIDES {
            let anchors = grid_anchors(stride);
            out.push(tensor(
                &format!("cls_{stride}"),
                &[1, anchors, 1],
                &vec![0.0; anchors],
            ));
            out.push(tensor(
                &format!("obj_{stride}"),
                &[1, anchors, 1],
                &vec![0.0; anchors],
            ));
            out.push(tensor(
                &format!("bbox_{stride}"),
                &[1, anchors, 4],
                &vec![0.0; anchors * 4],
            ));
            out.push(tensor(
                &format!("kps_{stride}"),
                &[1, anchors, 10],
                &vec![0.0; anchors * 10],
            ));
        }
        out
    }

    fn by_name_mut<'a>(outputs: &'a mut [YunetOutput], name: &str) -> &'a mut YunetOutput {
        outputs
            .iter_mut()
            .find(|o| o.name == name)
            .expect(&format!("tensor {name} missing"))
    }

    /// Fill one stride-8 anchor at (`row`, `col`) with the given score and box.
    fn single_anchor_outputs(
        row: usize,
        col: usize,
        score: f32,
        bbox: &[f32; 4],
    ) -> Vec<YunetOutput> {
        let mut outputs = full_outputs();
        let idx = row * 80 + col;
        by_name_mut(&mut outputs, "cls_8").data[idx] = score;
        by_name_mut(&mut outputs, "obj_8").data[idx] = score;
        let bbox_t = by_name_mut(&mut outputs, "bbox_8");
        bbox_t.data[idx * 4..idx * 4 + 4].copy_from_slice(bbox);
        outputs
    }

    #[test]
    fn no_face_when_scores_below_threshold() {
        let outputs = single_anchor_outputs(40, 40, 0.2, &[0.0, 0.0, 0.0, 0.0]);
        let faces = decode_yunet_faces(&outputs, YUNET_INPUT_W, YUNET_INPUT_H).unwrap();
        assert!(faces.is_empty());
    }

    #[test]
    fn single_face_decodes_box_center_and_keypoints() {
        // bbox log 0 → w = h = stride 8 px; offset 0 → box centered on cell.
        let outputs = single_anchor_outputs(40, 40, 0.9, &[0.0, 0.0, 0.0, 0.0]);
        let faces = decode_yunet_faces(&outputs, YUNET_INPUT_W, YUNET_INPUT_H).unwrap();
        assert_eq!(faces.len(), 1);
        let face = &faces[0];
        assert!((face.confidence - 0.9).abs() < 1e-6);
        // Cell (40,40) center = 40*8 = 320 px; box 8px wide, top-left 316 px.
        let [x, y, w, h] = face.bbox_xywh;
        let center_x = (x + w / 2.0) * 640.0;
        let center_y = (y + h / 2.0) * 640.0;
        assert!((center_x - 320.0).abs() < 1.0, "center_x={}", center_x);
        assert!((center_y - 320.0).abs() < 1.0, "center_y={}", center_y);
        assert!((w * 640.0 - 8.0).abs() < 1e-6, "w={}", w);
        assert!((h * 640.0 - 8.0).abs() < 1e-6, "h={}", h);
        // Keypoint at cell center → normalized 0.5.
        for kp in &face.keypoints {
            assert!((kp[0] - 0.5).abs() < 1e-3, "kp={kp:?}");
            assert!((kp[1] - 0.5).abs() < 1e-3, "kp={kp:?}");
        }
    }

    #[test]
    fn multi_face_kept_and_overlapping_duplicate_suppressed_by_nms() {
        let mut outputs = single_anchor_outputs(20, 20, 0.9, &[0.0, 0.0, 0.0, 0.0]);
        // Second, lower-scored face at a distant cell.
        const GRID: usize = 80;
        let idx = 60 * GRID + 60;
        by_name_mut(&mut outputs, "cls_8").data[idx] = 0.7;
        by_name_mut(&mut outputs, "obj_8").data[idx] = 0.7;
        let bbox_t = by_name_mut(&mut outputs, "bbox_8");
        bbox_t.data[idx * 4..idx * 4 + 4].copy_from_slice(&[0.0, 0.0, 0.0, 0.0]);

        // A duplicate anchor near the first cell with a matching box: NMS drops it.
        let dup = 20 * GRID + 21;
        by_name_mut(&mut outputs, "cls_8").data[dup] = 0.8;
        by_name_mut(&mut outputs, "obj_8").data[dup] = 0.8;
        let bbox_dup = by_name_mut(&mut outputs, "bbox_8");
        bbox_dup.data[dup * 4..dup * 4 + 4].copy_from_slice(&[-1.0, 0.0, 0.0, 0.0]);

        let faces = decode_yunet_faces(&outputs, YUNET_INPUT_W, YUNET_INPUT_H).unwrap();
        assert_eq!(faces.len(), 2, "faces={faces:?}");
        assert!(faces[0].confidence >= faces[1].confidence);
    }

    #[test]
    fn edge_smaller_than_one_pixel_rejected_but_tiny_face_kept() {
        // exp(bbox log) < 1 px: rejected.
        let tiny = single_anchor_outputs(5, 5, 0.9, &[0.0, 0.0, -10.0, -10.0]);
        let faces = decode_yunet_faces(&tiny, YUNET_INPUT_W, YUNET_INPUT_H).unwrap();
        assert!(faces.is_empty());

        // ~2px face near the top-left edge: kept, clamped to [0,1].
        let small = single_anchor_outputs(0, 0, 0.9, &[-0.2, -0.2, (2.0_f32).ln(), (2.0_f32).ln()]);
        let faces = decode_yunet_faces(&small, YUNET_INPUT_W, YUNET_INPUT_H).unwrap();
        assert_eq!(faces.len(), 1);
        for v in faces[0].bbox_xywh {
            assert!((0.0..=1.0).contains(&v));
        }
    }

    #[test]
    fn right_edge_box_is_clamped_endpoints_not_negative_width() {
        // Anchor at the rightmost column (79, 40), box offset +0.5 with a 32px
        // box: raw x1 = 652/640 = 1.01875. Endpoints clamp before w/h derive.
        let outputs = single_anchor_outputs(40, 79, 0.9, &[0.5, 0.5, 1.3862944, 1.3862944]);
        let faces = decode_yunet_faces(&outputs, YUNET_INPUT_W, YUNET_INPUT_H).unwrap();
        assert_eq!(faces.len(), 1);
        let [x, y, w, h] = faces[0].bbox_xywh;
        assert!(x >= 0.0 && x <= 1.0 && y >= 0.0 && y <= 1.0);
        assert!(w > 0.0 && h > 0.0);
        assert!(x + w <= 1.0 + 1e-9, "x+w={}", x + w);
        assert!(y + h <= 1.0 + 1e-9, "y+h={}", y + h);
    }

    #[test]
    fn non_finite_output_is_rejected() {
        let mut outputs = single_anchor_outputs(40, 40, 0.9, &[0.0, 0.0, 0.0, 0.0]);
        outputs[0].data[0] = f32::NAN;
        let err = decode_yunet_faces(&outputs, YUNET_INPUT_W, YUNET_INPUT_H).unwrap_err();
        assert!(err.contains("non-finite"));
    }

    #[test]
    fn missing_required_tensor_is_rejected() {
        let mut outputs = full_outputs();
        outputs.retain(|o| o.name != "kps_16");
        let err = decode_yunet_faces(&outputs, YUNET_INPUT_W, YUNET_INPUT_H).unwrap_err();
        assert!(err.contains("kps_16"), "{err}");
    }

    #[test]
    fn truncated_buffer_length_is_rejected_not_panic() {
        let mut outputs = full_outputs();
        by_name_mut(&mut outputs, "cls_8").data.pop(); // 6399 instead of 6400.
        let err = decode_yunet_faces(&outputs, YUNET_INPUT_W, YUNET_INPUT_H).unwrap_err();
        assert!(err.contains("cls_8"), "{err}");
        assert!(err.contains("expected 6400"), "{err}");
    }

    #[test]
    fn mismatched_stride_shape_is_rejected() {
        // cls dims [1, n, 1] but wrong n for the 640/8 grid → hard error.
        let mut outputs = full_outputs();
        by_name_mut(&mut outputs, "cls_8").dims = vec![1, 10, 1];
        by_name_mut(&mut outputs, "cls_8").data = vec![0.9; 10];
        let err = decode_yunet_faces(&outputs, YUNET_INPUT_W, YUNET_INPUT_H).unwrap_err();
        assert!(err.contains("cls_8"), "{err}");
    }

    #[test]
    fn empty_output_set_is_rejected() {
        let err = decode_yunet_faces(&[], YUNET_INPUT_W, YUNET_INPUT_H).unwrap_err();
        assert!(err.contains("no outputs"));
    }

    #[test]
    fn landmark_contract_rejects_192_and_nchw() {
        let base = ModelRoleSpec {
            kind: "mediapipe_face_landmarker".to_owned(),
            path: "standard/face_landmark_478.onnx".to_owned(),
            sha256: "x".repeat(64),
            license: "Apache-2.0".to_owned(),
            research_only: false,
            decoder_path: None,
            decoder_sha256: None,
            input_width: Some(256),
            input_height: Some(256),
            mean: None,
            std: None,
            nhwc: true,
            input_name: None,
            output_names: Vec::new(),
            note: None,
        };
        assert!(validate_landmark_478_contract(&base).is_ok());

        let mut bad = base.clone();
        bad.input_width = Some(192);
        bad.input_height = Some(192);
        assert!(validate_landmark_478_contract(&bad).is_err());

        let mut bad = base.clone();
        bad.nhwc = false;
        assert!(validate_landmark_478_contract(&bad).is_err());

        let mut bad = base.clone();
        bad.kind = "yunet".to_owned();
        assert!(validate_landmark_478_contract(&bad).is_err());
    }
}
