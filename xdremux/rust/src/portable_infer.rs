//! Portable inference orchestration on top of the ort session wrapper.
//!
//! [`run_yunet_detection`] feeds an RGB8 raster through the YuNet detector
//! (BGR, 0–255, 640×640 NCHW) and decodes faces with the strict decoder in
//! [`crate::portable_yunet`]. Manifest/weight verification lives in
//! [`crate::portable_models`]; session lifecycle in [`crate::portable_ort`].

use crate::portable_ort::{PortableInferError, PortableSession};
use crate::portable_preprocess::{resize_gray_f32, rgb8_to_tensor_f32, yunet_bgr_0_255_tensor};
use crate::portable_yunet::{decode_yunet_faces, YunetFace, YunetOutput};

pub(crate) const YUNET_INPUT: &str = "input";
pub(crate) const SELFIE_INPUT: &str = "input_29";
pub(crate) const SKY_INPUT: &str = "input.1";
pub(crate) const MODNET_INPUT: &str = "input";

/// Run YuNet face detection on an RGB8 raster.
///
/// `rgb8` is `src_w * src_h * 3` in RGB order. The detector is the
/// BGR 0–255 640×640 NCHW model; the landmark model has a different contract.
pub fn run_yunet_detection(
    session: &PortableSession,
    rgb8: &[u8],
    src_w: usize,
    src_h: usize,
) -> Result<Vec<YunetFace>, PortableInferError> {
    let tensor = yunet_bgr_0_255_tensor(rgb8, src_w, src_h)
        .map_err(|e| PortableInferError::TensorInput(e))?;
    let outputs = session.run_f32(YUNET_INPUT, &[1, 3, 640, 640], tensor, None)?;

    let yunet_outputs: Vec<YunetOutput> = outputs
        .iter()
        .map(|o| YunetOutput {
            name: o.name.clone(),
            dims: o.shape.clone(),
            data: o.data.clone(),
        })
        .collect();

    decode_yunet_faces(&yunet_outputs, 640, 640).map_err(|e| PortableInferError::SessionRun(e))
}

/// 256×256 u8 mattes from the MediaPipe selfie multiclass segmenter.
///
/// Class layout (per the model card / selfie README): 0 background, 1 hair,
/// 2 body skin, 3 face skin, 4 clothes, 5 others. `person` is the union of
/// hair/body/face/clothes; `skin` merges body and face skin.
pub struct SelfieMasks {
    pub person: Vec<u8>,
    pub skin: Vec<u8>,
    pub hair: Vec<u8>,
    pub face_skin: Vec<u8>,
}

/// Run the selfie multiclass segmenter. Input is NHWC 256×256 RGB scaled to
/// 0..1 for the standard profile; output `Identity` is `[1,256,256,6]`
/// class logits, softmaxed per pixel. Mattes are native 256×256 u8.
pub fn run_selfie_multiclass(
    session: &PortableSession,
    rgb8: &[u8],
    src_w: usize,
    src_h: usize,
) -> Result<SelfieMasks, PortableInferError> {
    let tensor = rgb8_to_tensor_f32(
        rgb8, src_w, src_h, 256, 256, [0.0; 3], [1.0; 3], false, true, true,
    )
    .map_err(PortableInferError::TensorInput)?;
    let outputs = session.run_f32(SELFIE_INPUT, &[1, 256, 256, 3], tensor, None)?;
    let out = outputs
        .iter()
        .find(|o| o.name == "Identity")
        .or_else(|| (outputs.len() == 1).then(|| &outputs[0]))
        .ok_or_else(|| PortableInferError::SessionRun("selfie output missing".to_owned()))?;

    let npix = 256 * 256;
    if out.shape != [1, 256, 256, 6] {
        return Err(PortableInferError::SessionRun(format!(
            "selfie output shape {:?}; expected [1, 256, 256, 6]",
            out.shape
        )));
    }

    let mut person = vec![0u8; npix];
    let mut skin = vec![0u8; npix];
    let mut hair = vec![0u8; npix];
    let mut face_skin = vec![0u8; npix];
    for p in 0..npix {
        let mut max = f32::NEG_INFINITY;
        for c in 0..6 {
            max = max.max(out.data[p * 6 + c]);
        }
        let mut sum = 0.0;
        let mut probs = [0.0f32; 6];
        for c in 0..6 {
            let e = (out.data[p * 6 + c] - max).exp();
            probs[c] = e;
            sum += e;
        }
        if sum <= 0.0 {
            continue;
        }
        hair[p] = (255.0 * probs[1] / sum).round() as u8;
        face_skin[p] = (255.0 * probs[3] / sum).round() as u8;
        let person_prob = (probs[1] + probs[2] + probs[3] + probs[4]) / sum;
        let skin_prob = (probs[2] + probs[3]) / sum;
        person[p] = (person_prob.clamp(0.0, 1.0) * 255.0).round() as u8;
        skin[p] = (skin_prob.clamp(0.0, 1.0) * 255.0).round() as u8;
    }
    Ok(SelfieMasks {
        person,
        skin,
        hair,
        face_skin,
    })
}

/// Run the U²-Net style sky segmenter. Input is NCHW 320×320 RGB with ImageNet
/// mean/std; the fused sky map (`1959`) is resized to the shared 256×256 u8
/// handoff raster.
pub fn run_sky_segmentation(
    session: &PortableSession,
    rgb8: &[u8],
    src_w: usize,
    src_h: usize,
) -> Result<Vec<u8>, PortableInferError> {
    let tensor = rgb8_to_tensor_f32(
        rgb8,
        src_w,
        src_h,
        320,
        320,
        [0.485, 0.456, 0.406],
        [0.229, 0.224, 0.225],
        false,
        false,
        true,
    )
    .map_err(PortableInferError::TensorInput)?;
    let outputs = session.run_f32(SKY_INPUT, &[1, 3, 320, 320], tensor, None)?;
    let out = outputs
        .iter()
        .find(|o| o.name == "1959")
        .or_else(|| (outputs.len() == 1).then(|| &outputs[0]))
        .ok_or_else(|| PortableInferError::SessionRun("sky output missing".to_owned()))?;

    if out.shape != [1, 1, 320, 320] {
        return Err(PortableInferError::SessionRun(format!(
            "sky output shape {:?}; expected [1, 1, 320, 320]",
            out.shape
        )));
    }
    let matte =
        resize_gray_f32(&out.data, 320, 320, 256, 256).map_err(PortableInferError::SessionRun)?;
    Ok(matte
        .iter()
        .map(|&v| (v.clamp(0.0, 1.0) * 255.0).round() as u8)
        .collect())
}

/// Run MODNet portrait matting. Input is NCHW 512×512 RGB normalized with
/// mean/std 0.5; the alpha matte is resized to the shared 256×256 u8 raster.
pub fn run_modnet_portrait(
    session: &PortableSession,
    rgb8: &[u8],
    src_w: usize,
    src_h: usize,
) -> Result<Vec<u8>, PortableInferError> {
    let tensor = rgb8_to_tensor_f32(
        rgb8, src_w, src_h, 512, 512, [0.5; 3], [0.5; 3], false, false, true,
    )
    .map_err(PortableInferError::TensorInput)?;
    let outputs = session.run_f32(MODNET_INPUT, &[1, 3, 512, 512], tensor, None)?;
    let out = outputs
        .iter()
        .find(|o| o.name == "output")
        .or_else(|| (outputs.len() == 1).then(|| &outputs[0]))
        .ok_or_else(|| PortableInferError::SessionRun("modnet output missing".to_owned()))?;

    if out.shape != [1, 1, 512, 512] {
        return Err(PortableInferError::SessionRun(format!(
            "modnet output shape {:?}; expected [1, 1, 512, 512]",
            out.shape
        )));
    }
    let matte =
        resize_gray_f32(&out.data, 512, 512, 256, 256).map_err(PortableInferError::SessionRun)?;
    Ok(matte
        .iter()
        .map(|&v| (v.clamp(0.0, 1.0) * 255.0).round() as u8)
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::portable_models::load_and_verify_profile;
    use crate::portable_ort::{CancelToken, PortableRuntime};

    #[test]
    #[ignore = "requires local private ONNX model set and sample RGB8 fixtures"]
    fn real_yunet_e2e_regression() {
        let models_dir = std::path::PathBuf::from(
            std::env::var_os("XDREMUX_PORTABLE_MODELS_DIR")
                .expect("set XDREMUX_PORTABLE_MODELS_DIR"),
        );
        let sample_root = std::env::var_os("XDREMUX_PORTABLE_SAMPLE_DIR")
            .expect("set XDREMUX_PORTABLE_SAMPLE_DIR");
        let observations_path =
            std::env::var_os("XDREMUX_U3_OBSERVATIONS").expect("set XDREMUX_U3_OBSERVATIONS");
        let observations = std::fs::read_to_string(observations_path).expect("read observations");
        let observations: serde_json::Value =
            serde_json::from_str(&observations).expect("observations.json parses");
        let samples = observations["samples"].as_array().expect("samples array");

        let profile =
            load_and_verify_profile(&models_dir, "standard", false).expect("profile verifies");
        let yunet_model = profile
            .files
            .get("face_detect")
            .expect("face_detect role")
            .absolute_path
            .clone();

        let runtime = PortableRuntime::new();
        assert!(runtime.is_available(), "ONNX Runtime dylib unavailable");
        let session = runtime
            .load_session(&yunet_model)
            .expect("YuNet session loads");

        let mut report = Vec::new();
        for sample in samples {
            let sample_id = sample["sample_id"].as_str().unwrap_or("?").to_owned();
            let fixed = &sample["fixed_input"];
            let file = fixed["file"]
                .as_str()
                .unwrap_or("input-rgb-full/xiaomi-person-3072x3990.rgb8");
            let width = fixed["width"].as_u64().unwrap_or(3072) as usize;
            let height = fixed["height"].as_u64().unwrap_or(3990) as usize;
            let expected_count = sample["face_count"].as_u64().unwrap_or(0) as usize;

            let rgb8 = std::fs::read(std::path::Path::new(&sample_root).join(file))
                .expect("sample RGB8 fixture present");
            let faces =
                run_yunet_detection(&session, &rgb8, width, height).expect("YuNet detection runs");

            report.push((sample_id.clone(), faces.len(), expected_count));
            assert_eq!(
                faces.len(),
                expected_count,
                "{sample_id}: expected {expected_count} faces, got {}",
                faces.len()
            );

            // Per-face confidence check against the recorded reference, where
            // present. The Xiaomi side face reference is ~0.840045.
            for (face, reference) in faces.iter().zip(
                sample["faces"]
                    .as_array()
                    .cloned()
                    .unwrap_or_default()
                    .iter(),
            ) {
                let ref_conf = reference["confidence"].as_f64().unwrap_or(0.0);
                assert!(
                    (face.confidence - ref_conf).abs() < 0.03,
                    "{sample_id}: confidence {:.6} vs reference {ref_conf:.6}",
                    face.confidence
                );
            }
        }

        for (sample_id, got, expected) in &report {
            println!("{sample_id}: detected={got} reference={expected}");
        }

        // Explicit spot assertion for the Xiaomi side-face confidence ~0.840045.
        let xiaomi = samples
            .iter()
            .find(|s| s["sample_id"].as_str().unwrap_or("").starts_with("Xiaomi"))
            .expect("Xiaomi sample");
        let xiaomi_file = xiaomi["fixed_input"]["file"]
            .as_str()
            .unwrap_or("input-rgb-full/xiaomi-person-3072x3990.rgb8");
        let rgb8 = std::fs::read(std::path::Path::new(&sample_root).join(xiaomi_file))
            .expect("Xiaomi RGB8 fixture present");
        let faces = run_yunet_detection(&session, &rgb8, 3072, 3990).expect("Xiaomi detection");
        assert_eq!(faces.len(), 1);
        let conf = faces[0].confidence;
        assert!((conf - 0.840045).abs() < 0.05, "Xiaomi conf={conf}");
        println!("Xiaomi confidence={conf:.6}");
    }

    #[test]
    #[ignore = "requires real ONNX Runtime dylib"]
    fn real_session_rejects_garbage_model() {
        let runtime = PortableRuntime::new();
        assert!(runtime.is_available(), "ONNX Runtime dylib unavailable");
        let dir =
            std::env::temp_dir().join(format!("xdremux_portable_bad_model_{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let bad = dir.join("garbage.onnx");
        std::fs::write(&bad, b"this is not an ONNX model").unwrap();
        match runtime.load_session(&bad) {
            Err(crate::portable_ort::PortableInferError::SessionLoad(_)) => {}
            Err(e) => panic!("expected SessionLoad error, got {e}"),
            Ok(_) => panic!("garbage model session should not load"),
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[ignore = "requires real ONNX Runtime dylib"]
    fn real_session_cancel_returns_cancelled() {
        let models_dir = std::path::PathBuf::from(
            std::env::var_os("XDREMUX_PORTABLE_MODELS_DIR")
                .expect("set XDREMUX_PORTABLE_MODELS_DIR"),
        );
        let profile = load_and_verify_profile(&models_dir, "standard", false).expect("profile");
        let yunet_model = profile
            .files
            .get("face_detect")
            .expect("face_detect")
            .absolute_path
            .clone();

        let runtime = PortableRuntime::new();
        assert!(runtime.is_available(), "ONNX Runtime dylib unavailable");
        let session = runtime.load_session(&yunet_model).expect("session loads");

        let token = CancelToken::new().expect("cancel token");
        // Terminate before the run; the run must report cancelled rather than hang.
        token.cancel().expect("terminate request");

        let tensor = vec![0.0_f32; 3 * 640 * 640];
        match session.run_f32(YUNET_INPUT, &[1, 3, 640, 640], tensor, Some(&token)) {
            Err(e) => assert!(e.is_cancelled(), "expected Cancelled, got {e}"),
            Ok(_) => panic!("cancelled run should fail"),
        }
    }
}
