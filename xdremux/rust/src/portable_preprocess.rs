//! Deterministic image preprocessing for the portable ONNX path: bilinear
//! resize of an RGB8 raster into an NCHW/NHWC f32 tensor, with explicit
//! channel order and pixel scale per model contract.

/// Bilinear-resize an RGB8 raster (`src_w * src_h * 3`, RGB order) into an
/// f32 tensor.
///
/// - `bgr`: swap R and B (OpenCV BGR convention for the YuNet detector).
/// - `nhwc`: emit `[N,H,W,3]` instead of `[N,3,H,W]`.
/// - `normalize`: when true, apply `(sample/255 - mean) / std`; when false,
///   keep the raw 0–255 byte value as f32 (the YuNet 0–255 detector contract).
///
/// Returns row-major f32 values; length = `3 * dst_w * dst_h`.
#[allow(clippy::too_many_arguments)]
pub fn rgb8_to_tensor_f32(
    rgb8: &[u8],
    src_w: usize,
    src_h: usize,
    dst_w: usize,
    dst_h: usize,
    mean: [f32; 3],
    std: [f32; 3],
    bgr: bool,
    nhwc: bool,
    normalize: bool,
) -> Result<Vec<f32>, String> {
    if src_w == 0 || src_h == 0 || dst_w == 0 || dst_h == 0 {
        return Err("tensor resize dimensions must be non-zero".to_owned());
    }
    let expected = src_w
        .checked_mul(src_h)
        .and_then(|p| p.checked_mul(3))
        .ok_or_else(|| "source RGB8 dimensions overflow".to_owned())?;
    if rgb8.len() != expected {
        return Err(format!(
            "RGB8 buffer has {} bytes; expected {expected}",
            rgb8.len()
        ));
    }

    let plane = dst_w
        .checked_mul(dst_h)
        .ok_or_else(|| "destination tensor dimensions overflow".to_owned())?;
    let mut out = vec![0.0_f32; plane * 3];

    for dy in 0..dst_h {
        let sy =
            ((dy as f32 + 0.5) * src_h as f32 / dst_h as f32 - 0.5).clamp(0.0, (src_h - 1) as f32);
        let y0 = sy.floor() as usize;
        let y1 = (y0 + 1).min(src_h - 1);
        let fy = sy - y0 as f32;
        for dx in 0..dst_w {
            let sx = ((dx as f32 + 0.5) * src_w as f32 / dst_w as f32 - 0.5)
                .clamp(0.0, (src_w - 1) as f32);
            let x0 = sx.floor() as usize;
            let x1 = (x0 + 1).min(src_w - 1);
            let fx = sx - x0 as f32;

            let w00 = (1.0 - fx) * (1.0 - fy);
            let w10 = fx * (1.0 - fy);
            let w01 = (1.0 - fx) * fy;
            let w11 = fx * fy;

            let i00 = (y0 * src_w + x0) * 3;
            let i10 = (y0 * src_w + x1) * 3;
            let i01 = (y1 * src_w + x0) * 3;
            let i11 = (y1 * src_w + x1) * 3;

            for c in 0..3 {
                let sample = f32::from(rgb8[i00 + c]) * w00
                    + f32::from(rgb8[i10 + c]) * w10
                    + f32::from(rgb8[i01 + c]) * w01
                    + f32::from(rgb8[i11 + c]) * w11;
                let value = if normalize {
                    let normalized = (sample / 255.0 - mean[c]) / std[c];
                    normalized
                } else {
                    sample
                };
                // RGB input; swap to BGR when requested.
                let channel = if bgr { 2 - c } else { c };
                if nhwc {
                    out[(dy * dst_w + dx) * 3 + channel] = value;
                } else {
                    out[channel * plane + dy * dst_w + dx] = value;
                }
            }
        }
    }
    Ok(out)
}

/// Bilinear-resize a single-channel f32 matte (`sw * sh`) to `ow * oh` values.
///
/// Used to bring model-native spatial mattes (256 / 320 / 512) down to the
/// shared 256×256 handoff raster. Bilinear sampling mirrors the RGB resizer
/// above; edge coordinates are clamped.
pub fn resize_gray_f32(
    src: &[f32],
    sw: usize,
    sh: usize,
    ow: usize,
    oh: usize,
) -> Result<Vec<f32>, String> {
    if sw == 0 || sh == 0 || ow == 0 || oh == 0 {
        return Err("matte resize dimensions must be non-zero".to_owned());
    }
    if src.len() != sw * sh {
        return Err(format!(
            "matte buffer has {} values; expected {}",
            src.len(),
            sw * sh
        ));
    }
    let mut out = vec![0.0_f32; ow * oh];
    for dy in 0..oh {
        let sy = ((dy as f32 + 0.5) * sh as f32 / oh as f32 - 0.5).clamp(0.0, (sh - 1) as f32);
        let y0 = sy.floor() as usize;
        let y1 = (y0 + 1).min(sh - 1);
        let fy = sy - y0 as f32;
        for dx in 0..ow {
            let sx = ((dx as f32 + 0.5) * sw as f32 / ow as f32 - 0.5).clamp(0.0, (sw - 1) as f32);
            let x0 = sx.floor() as usize;
            let x1 = (x0 + 1).min(sw - 1);
            let fx = sx - x0 as f32;

            let w00 = (1.0 - fx) * (1.0 - fy);
            let w10 = fx * (1.0 - fy);
            let w01 = (1.0 - fx) * fy;
            let w11 = fx * fy;

            let v00 = src[y0 * sw + x0];
            let v10 = src[y0 * sw + x1];
            let v01 = src[y1 * sw + x0];
            let v11 = src[y1 * sw + x1];
            out[dy * ow + dx] = v00 * w00 + v10 * w10 + v01 * w01 + v11 * w11;
        }
    }
    Ok(out)
}

/// YuNet detector preprocess: fixed 640×640, NCHW, BGR, 0–255 f32.
///
/// **Only** this `face_detection_yunet_2023mar.onnx` detector uses the BGR
/// 0–255 convention; the 478-point landmark model is RGB/NHWC 256×256.
pub fn yunet_bgr_0_255_tensor(rgb8: &[u8], src_w: usize, src_h: usize) -> Result<Vec<f32>, String> {
    rgb8_to_tensor_f32(
        rgb8, src_w, src_h, 640, 640, [0.0; 3], [1.0; 3], true, false, false,
    )
}
