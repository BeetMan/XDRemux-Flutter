//! Explicit, reusable Portable still-photo conversion and video observations. Loading the five ONNX
//! sessions is opt-in and never part of the default pipeline.
mod face;
mod live;

use crate::{
    apple_texture, heif_item_decode, isobmff, linear_thumbnail, live_photo_publish, pipeline,
    portable_infer::{self, SelfieMasks},
    portable_preprocess::resize_gray_f32,
    texture_styles::{self, EncodedMask},
    PortableRuntime, PortableSession,
};
pub(crate) use face::run_face_landmarks;
use face::Face;
use serde_json::{json, Value};
use std::{
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Instant, SystemTime},
};

const SIDE: usize = 256;

fn position(i: usize) -> [f64; 2] {
    [(i % SIDE) as f64, (i / SIDE) as f64].map(|v| (v + 0.5) / SIDE as f64)
}

struct Raster {
    rgb: Vec<u8>,
    width: usize,
    height: usize,
}

impl Raster {
    fn decode(source: &[u8], meta: &isobmff::ParsedMeta) -> Result<Self, String> {
        let (rgb, width, height) =
            linear_thumbnail::decode_primary_rgb8_downsampled(source, meta, 1536)?;
        Ok(Self {
            rgb,
            width: width as usize,
            height: height as usize,
        })
    }

    fn sample(&self, [u, v]: [f64; 2]) -> [f64; 3] {
        let ix = |p: f64, n: usize| ((p * n as f64) as usize).min(n - 1);
        let start = (ix(u, self.width) + ix(v, self.height) * self.width) * 3;
        std::array::from_fn(|i| self.rgb[start + i] as f64 / 255.)
    }
}

struct Mattes {
    person: Vec<u8>,
    skin: Vec<u8>,
    face_skin: Vec<u8>,
    body_skin: Vec<u8>,
    hair: Vec<u8>,
    parts: [Vec<u8>; 3],
    instances: Vec<Vec<u8>>,
}

impl Mattes {
    fn blank(face_count: usize) -> Self {
        let blank = || vec![0_u8; SIDE * SIDE];
        Self {
            person: blank(),
            skin: blank(),
            face_skin: blank(),
            body_skin: blank(),
            hair: blank(),
            parts: std::array::from_fn(|_| blank()),
            instances: vec![blank(); face_count],
        }
    }

    fn fuse(selfie: SelfieMasks, portrait: &[u8], sky: &[u8], faces: &[Face]) -> Self {
        let mut masks = Self::blank(faces.len());
        // A face-free scene cannot support per-person texture effects. Do
        // not publish sparse skin/hair detections on rocks, clouds or signs.
        if faces.is_empty() {
            return masks;
        }
        let parts: Vec<_> = faces.iter().map(Face::parts).collect();
        for i in 0..SIDE * SIDE {
            // Require semantic support. Portrait matting alone also segments foreground objects.
            let person = selfie.person[i].min(portrait[i]).min(255 - sky[i]);
            if person < 16 {
                continue;
            }
            masks.person[i] = person;
            masks.hair[i] = selfie.hair[i].min(person);
            let skin = selfie.skin[i].min(person);
            masks.skin[i] = skin;
            masks.face_skin[i] = selfie.face_skin[i].min(skin);
            masks.body_skin[i] = skin - masks.face_skin[i];

            // One owner per foreground pixel. Measure distance in head widths,
            // allowing a longer vertical extent below each detected face.
            let [u, v] = position(i);
            let nearest = faces
                .iter()
                .enumerate()
                .map(|(j, f)| {
                    let [x, y, w, h] = f.bbox;
                    let dx = (u - x) / w - 0.5;
                    let dy = (v - y) / h - 0.5;
                    (j, dx * dx + if dy < 0. { dy * dy } else { dy * dy / 9. })
                })
                .min_by(|a, b| a.1.total_cmp(&b.1));
            let Some((owner, distance)) = nearest else {
                continue;
            };
            if distance > 9. || !faces[owner].reliable {
                continue;
            }
            masks.instances[owner][i] = person;
            for ([x, y, w, h], part) in parts[owner] {
                let d2 = (2. * (u - x) / w - 1.).powi(2) + (2. * (v - y) / h - 1.).powi(2);
                let alpha = (4. * (1. - d2)).clamp(0., 1.) * skin as f64;
                masks.parts[part][i] = masks.parts[part][i].max(alpha.round() as u8);
            }
        }
        masks
    }

    fn part(&self, role: &str) -> Option<&[u8]> {
        Some(match role {
            "semanticpersonmatte" => &self.person,
            "semanticskinmattev2" => &self.skin,
            "semanticfaceskinmatte" => &self.face_skin,
            "semanticnonfaceskinmatte" => &self.body_skin,
            "semantichairmatte" => &self.hair,
            "semanticnosematte" => &self.parts[0],
            "semanticlipsmatte" => &self.parts[1],
            "semanticeyebrowsmatte" => &self.parts[2],
            _ => return None,
        })
    }
}

pub(crate) fn existing_base(
    source: Vec<u8>,
    meta: &isobmff::ParsedMeta,
    seed: u64,
) -> Result<(Vec<u8>, &'static str, u64), String> {
    if let Some((base, old_seed)) = texture_styles::texture_base_for_redo(&source, meta)? {
        Ok((base, "redo", old_seed.unwrap_or(seed)))
    } else {
        Ok((source, "upgrade", seed))
    }
}

fn prepare_base(input: &str, output: &str) -> Result<(Vec<u8>, &'static str, u64), String> {
    let seed = pipeline::grain_seed(
        Path::new(input)
            .file_name()
            .and_then(|v| v.to_str())
            .ok_or("invalid filename")?,
    );
    let source = std::fs::read(input).map_err(|e| e.to_string())?;
    match crate::iso_source::classify(&source) {
        crate::iso_source::IsoSource::Unusable(reason) => Err(reason),
        crate::iso_source::IsoSource::Hdr(meta) => {
            let (raw, mode, seed) = if crate::photographic_styles_item(&meta).is_some() {
                existing_base(source, &meta, seed)?
            } else {
                if let Some(reason) = crate::iso_source::styles_refusal(&meta, true) {
                    return Err(reason.into());
                }
                (
                    crate::styles_native::styles_native_preserving_hdr(&source)?,
                    "first",
                    seed,
                )
            };
            // Apple files with the older SmartStyle key set need the same
            // completion step as an ordinary Styles 3 conversion.
            Ok((
                crate::styles_scaffold::ensure_smart_style_flags(&raw)?,
                mode,
                seed,
            ))
        }
        crate::iso_source::IsoSource::Other => {
            drop(source);
            let stage = pipeline::TempStageFile::for_output(output)?;
            let report = pipeline::run_pipeline(
                input,
                stage.0.to_str().ok_or("non-UTF8 output path")?,
                r#"{"outputMode":"apple","applePhotographicStyles":true}"#,
                0,
            );
            if report["success"] != true {
                return Err(format!("Styles 2: {}", report["errorMessage"]));
            }
            Ok((
                std::fs::read(&stage.0).map_err(|e| e.to_string())?,
                "first",
                seed,
            ))
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct PortableOptions {
    pub models: PathBuf,
    pub profile: String,
}

// Share just the current profile across the desktop queue. Replacing a
// weight or the manifest makes the next use re-run full model verification.
struct LoadedProfile {
    options: PortableOptions,
    files: Vec<(PathBuf, SystemTime)>,
    backend: Arc<PortableTexture>,
}

impl PortableOptions {
    /// File checks only. Planning a photo must not load ONNX sessions.
    pub(crate) fn probe(&self) -> Result<Vec<(PathBuf, SystemTime)>, String> {
        use crate::portable_models::{
            read_manifest, resolve_safe_relative, CORE_STYLES_ROLES, MANIFEST_FILE_NAME,
        };
        if self.models.as_os_str().is_empty() {
            return Err(
                "Select a Portable folder containing models.json or set XDREMUX_MODELS_DIR".into(),
            );
        }
        let manifest = read_manifest(&self.models)?;
        let roles = manifest
            .profiles
            .get(&self.profile)
            .ok_or_else(|| format!("Profile '{}' not found in models.json", self.profile))?
            .named_roles();
        let mut files = Vec::new();
        let mut record = |path: PathBuf| -> Result<(), String> {
            let metadata = path
                .metadata()
                .map_err(|e| format!("Portable file {}: {e}", path.display()))?;
            if !metadata.is_file() {
                return Err(format!("Expected Portable file at {}", path.display()));
            }
            let modified = metadata
                .modified()
                .map_err(|e| format!("Portable file {}: {e}", path.display()))?;
            files.push((path, modified));
            Ok(())
        };
        record(self.models.join(MANIFEST_FILE_NAME))?;
        for role in CORE_STYLES_ROLES {
            if !roles.iter().any(|(name, _)| name == role) {
                return Err(format!("missing Portable texture role {role}"));
            }
        }
        for (role, spec) in roles {
            if spec.is_research_only() {
                return Err(format!("Portable model '{role}' is marked research-only"));
            }
            record(resolve_safe_relative(&self.models, &spec.path)?)?;
            if let Some(decoder) = &spec.decoder_path {
                record(resolve_safe_relative(&self.models, decoder)?)?;
            }
        }
        record(PortableRuntime::for_models(&self.models).library_path()?)?;
        Ok(files)
    }

    pub(crate) fn load(&self) -> Result<Arc<PortableTexture>, String> {
        static CURRENT: Mutex<Option<LoadedProfile>> = Mutex::new(None);
        let files = self.probe()?;
        let mut current = CURRENT
            .lock()
            .map_err(|_| "Portable session lock poisoned")?;
        if let Some(loaded) = current.as_ref() {
            if loaded.options == *self && loaded.files == files {
                return Ok(Arc::clone(&loaded.backend));
            }
        }
        *current = None;
        let backend = Arc::new(PortableTexture::load(&self.models, &self.profile)?);
        *current = Some(LoadedProfile {
            options: self.clone(),
            files,
            backend: Arc::clone(&backend),
        });
        Ok(backend)
    }
}

pub(crate) struct RenderedTexture {
    pub bytes: Vec<u8>,
    pub keys: Vec<String>,
    pub report: Value,
}

/// An opt-in converter. Reuse it for consecutive stills to retain model sessions.
pub struct PortableTexture {
    detect: PortableSession,
    runtime: PortableRuntime,
    profile: crate::VerifiedProfile,
}

impl PortableTexture {
    /// Verify the entire profile up front. Keep the models directory available
    /// until the first portrait initializes the four remaining sessions.
    pub fn load(models: &Path, profile: &str) -> Result<Self, String> {
        let models = std::path::absolute(models).map_err(|e| e.to_string())?;
        let profile = crate::load_and_verify_profile(&models, profile, false)?;
        for &role in crate::portable_models::CORE_STYLES_ROLES {
            if !profile.files.contains_key(role) {
                return Err(format!("missing Portable texture role {role}"));
            }
        }
        let runtime = PortableRuntime::for_models(&models);
        let detect = runtime
            .load_session(&profile.files["face_detect"].absolute_path)
            .map_err(|e| format!("face_detect: {e}"))?;
        Ok(Self {
            detect,
            runtime,
            profile,
        })
    }

    fn session(&self, role: &str) -> Result<PortableSession, String> {
        self.runtime
            .load_session(&self.profile.files[role].absolute_path)
            .map_err(|e| format!("{role}: {e}"))
    }

    fn segment(&self, image: &Raster) -> Result<(SelfieMasks, Vec<u8>, Vec<u8>), String> {
        let (rgb, w, h) = (&image.rgb, image.width, image.height);
        let selfie =
            portable_infer::run_selfie_multiclass(&self.session("selfie_multiclass")?, rgb, w, h)
                .map_err(|e| format!("selfie_multiclass: {e}"))?;
        let portrait = portable_infer::run_modnet_portrait(&self.session("person")?, rgb, w, h)
            .map_err(|e| format!("person: {e}"))?;
        let sky = portable_infer::run_sky_segmentation(&self.session("sky")?, rgb, w, h)
            .map_err(|e| format!("sky: {e}"))?;
        Ok((selfie, portrait, sky))
    }

    /// Observe an upright, visible RGB8 frame, in display coordinates. Each
    /// call is independent: even when no face is visible, the frame may still
    /// contain a body or sky. Never propagate a detection across a cut.
    pub fn observe_live_frame(
        &self,
        rgb: Vec<u8>,
        width: usize,
        height: usize,
        pts_us: i64,
    ) -> Result<crate::live_photo_styles::FrameObservation, String> {
        use crate::live_photo_styles::{
            FaceObservation, FrameObservation, MatteRaster, ObservationSource,
        };

        let detections = portable_infer::run_yunet_detection(&self.detect, &rgb, width, height)
            .map_err(|e| format!("face_detect: {e}"))?;
        let image = Raster { rgb, width, height };
        let mut faces = Vec::with_capacity(detections.len());
        if !detections.is_empty() {
            let landmarks = self.session("face_landmarks")?;
            for detection in detections {
                let face = Face::infer(&detection, &image, &landmarks)?;
                faces.push(FaceObservation {
                    bbox_xywh: face.bbox.map(|x| x as f32),
                    confidence: detection.confidence as f32,
                    pose_deg: face.reliable.then(|| face.pose.map(|x| x as f32)),
                });
            }
        }
        let (selfie, portrait, mut sky) = self.segment(&image)?;
        // A black transition can retain a few RGB code values after YUV
        // compression. The sky network labels that featureless frame as sky.
        if image.rgb.iter().all(|&v| v <= 3) {
            sky.fill(0);
        }
        let (person, skin) = self.live_people(&image, selfie, &portrait, &sky)?;
        let matte = |bytes| MatteRaster {
            width: SIDE as u32,
            height: SIDE as u32,
            stride: SIDE as u32,
            bytes,
        };
        Ok(FrameObservation {
            person: matte(person),
            skin: matte(skin),
            sky: matte(sky),
            faces,
            mask_stats: Vec::new(),
            source: ObservationSource::U3Sequence,
            presentation_timestamp_us: Some(pts_us),
        })
    }

    fn infer(&self, image: &Raster) -> Result<(usize, Vec<Face>, Mattes), String> {
        let (rgb, w, h) = (&image.rgb, image.width, image.height);
        let detections = portable_infer::run_yunet_detection(&self.detect, rgb, w, h)
            .map_err(|e| format!("face_detect: {e}"))?;
        // Without detections, fuse always publishes empty portrait layers.
        if detections.is_empty() {
            return Ok((0, Vec::new(), Mattes::blank(0)));
        }
        let landmarks = self.session("face_landmarks")?;
        let mut faces = detections
            .iter()
            .map(|d| Face::infer(d, image, &landmarks))
            .collect::<Result<Vec<_>, _>>()?;
        let (selfie, portrait, sky) = self.segment(image)?;
        // Tiny background detections may have valid landmarks but no actual
        // face pixels in either segmentation. Exclude them before partitioning
        // the foreground so they cannot take pixels from another person.
        // On profile views the mesh presence logit can be negative even
        // for a large, well-segmented face. Require an actual skin patch.
        faces.retain(|face| {
            let support = |i: usize| {
                selfie.face_skin[i] >= 128
                    && portrait[i] >= 128
                    && sky[i] < 128
                    && face::contains(face.bbox, position(i))
            };
            (0..SIDE * (SIDE - 1)).any(|i| {
                i % SIDE != SIDE - 1
                    && support(i)
                    && support(i + 1)
                    && support(i + SIDE)
                    && support(i + SIDE + 1)
            })
        });
        let masks = Mattes::fuse(selfie, &portrait, &sky, &faces);
        Ok((detections.len(), faces, masks))
    }

    /// Write one new HEIC. Existing output files are never replaced.
    pub fn convert(
        &self,
        input: &str,
        output: &str,
        native_readback: bool,
    ) -> Result<Value, String> {
        let start = Instant::now();
        let path = Path::new(output);
        if path.exists() {
            return Err(format!("output already exists: {output}"));
        }
        let t = Instant::now();
        let (base, mode, seed) = prepare_base(input, output)?;
        if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("create output parent {}: {e}", parent.display()))?;
        }
        let prepare_ms = t.elapsed().as_millis();
        let RenderedTexture {
            bytes, mut report, ..
        } = self.render(base, mode, seed, native_readback, 0)?;
        let t = Instant::now();
        let mut publication = live_photo_publish::Publication::new(false);
        publication.stage_file(path, &bytes)?;
        publication
            .finish("still", || live_photo_publish::compare_file(path, &bytes))
            .map_err(|e| e.to_string())?;
        report["input"] = json!(input);
        report["output"] = json!(output);
        report["stagesMs"]["prepareBase"] = json!(prepare_ms);
        report["stagesMs"]["publish"] = json!(t.elapsed().as_millis());
        report["totalMs"] = json!(start.elapsed().as_millis());
        Ok(report)
    }

    /// Render in memory. The caller owns cancellation and publication of the final file.
    pub(crate) fn render(
        &self,
        mut base: Vec<u8>,
        mode: &str,
        seed: u64,
        native_readback: bool,
        handle: u32,
    ) -> Result<RenderedTexture, String> {
        crate::progress::check_cancelled_for(handle)?;
        let mut stages = serde_json::Map::new();
        let t = Instant::now();
        crate::verify_photographic_styles_strict(&base, 2)?;
        let meta = isobmff::parse_source_meta(&base)?;
        let chain = heif_item_decode::item_transform_chain(&meta, meta.primary_id)?;
        let orientation = heif_item_decode::transform_chain_orientation(&chain)?.to_u16();
        stages.insert("parseMeta".into(), json!(t.elapsed().as_millis()));
        let t = Instant::now();
        let image = Raster::decode(&base, &meta)?;
        stages.insert("rasterDecode".into(), json!(t.elapsed().as_millis()));
        crate::progress::check_cancelled_for(handle)?;
        let before_infer = Instant::now();
        let (detected, faces, masks) = self.infer(&image)?;
        crate::progress::check_cancelled_for(handle)?;
        let infer_ms = before_infer.elapsed().as_millis();
        stages.insert("infer".into(), json!(infer_ms));
        let t = Instant::now();
        let (w, h) =
            linear_thumbnail::fitted_even_dimensions(image.width as u32, image.height as u32, 768)?;
        let mut batch_extent: Option<(u32, u32)> = None;
        let mut prepare = |mask: &[u8]| -> Result<Vec<u8>, String> {
            let floats: Vec<_> = mask.iter().map(|&a| a as f32).collect();
            let resized: Vec<_> = resize_gray_f32(&floats, SIDE, SIDE, w as usize, h as usize)?
                .into_iter()
                .map(|v| v.round() as u8)
                .collect();
            let (stored, sw, sh) =
                apple_texture::transform_l8_upright_to_storage(&resized, w, h, orientation)?;
            batch_extent = Some((sw, sh));
            Ok(stored)
        };
        let blank = vec![0; SIDE * SIDE];
        let mut batch_items: Vec<(String, Option<String>, Vec<u8>)> = vec![];
        let mut coverage = json!({});
        let area = |mask: &[u8]| mask.iter().filter(|&&a| a >= 128).count();
        let preserved_hair =
            texture_styles::find_existing_aux_by_uri(&meta, texture_styles::HAIR_MATTE_URI)
                .is_some();
        let mut part_count = 0usize;
        for &(role, uri) in apple_texture::NATIVE_PART_ROLES {
            if preserved_hair && uri == texture_styles::HAIR_MATTE_URI {
                continue;
            }
            let mask = masks.part(role).unwrap_or(&blank);
            coverage[role] = json!(area(mask));
            batch_items.push((uri.to_string(), None, prepare(mask)?));
            part_count += 1;
        }
        let mut people = vec![];
        let mut keys = vec![];
        let mut report = vec![];
        for (face, mask) in faces.iter().zip(&masks.instances) {
            let id = keys.len() + 1;
            let key = format!("DerivedVisionInstance{id}");
            let Some(person) = face.metadata(id, &key, &image, mask, &masks.face_skin) else {
                continue;
            };
            people.push(apple_texture::transform_person_upright_to_storage(
                person,
                orientation,
            )?);
            batch_items.push((
                apple_texture::PERSON_INSTANCES_URI.to_string(),
                Some(key.clone()),
                prepare(mask)?,
            ));
            report.push(json!({
                "bbox":face.bbox, "area":area(mask), "key":key, "presenceLogit":face.presence_logit
            }));
            keys.push(key);
        }
        let (bw, bh) = batch_extent.unwrap_or((w, h));
        crate::progress::check_cancelled_for(handle)?;
        let encoded_all = EncodedMask::from_l8_batch(&batch_items, bw, bh)?;
        stages.insert("encodeMasks".into(), json!(t.elapsed().as_millis()));
        let mut encoded_all = encoded_all.into_iter();
        let mut parts = Vec::with_capacity(part_count);
        let mut instances = Vec::with_capacity(keys.len());
        for _ in 0..part_count {
            if let Some(m) = encoded_all.next() {
                parts.push(m);
            }
        }
        for m in encoded_all {
            instances.push(m);
        }
        let t = Instant::now();
        crate::progress::check_cancelled_for(handle)?;
        let plist = apple_texture::texture_plist_bytes(seed, people)?;
        if mode == "first" {
            let mut flags = crate::styles_native::SemanticFlags::default();
            flags.measure("semanticpersonmatte", &masks.person);
            flags.measure("semanticskinmattev2", &masks.skin);
            flags.write_new_style(&mut base)?;
        }
        let bytes = texture_styles::assemble_encoded_masks(&base, &plist, parts, instances)?;
        stages.insert("assemble".into(), json!(t.elapsed().as_millis()));
        let t = Instant::now();
        crate::progress::check_cancelled_for(handle)?;
        texture_styles::verify_assembled_texture_heif(
            &base,
            &bytes,
            keys.len(),
            &keys,
            native_readback,
        )?;
        crate::iso_validate::validate_gain_map_graph(&bytes)?;
        crate::verify_photographic_styles_strict(&bytes, 3)?;
        stages.insert("verify".into(), json!(t.elapsed().as_millis()));
        let report = json!({
            "mode":mode, "orientation":orientation,
            "inferenceMs":infer_ms,
            "stagesMs":stages,
            "detected":detected, "people":report, "coverage256":coverage,
            "segmentationOnly": faces.iter().filter(|face|!face.reliable).count(),
            "preservedHair":preserved_hair, "nativeReadback":native_readback
        });
        Ok(RenderedTexture {
            bytes,
            keys,
            report,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "requires ONNX Runtime and the local portrait and landscape fixtures"]
    fn landscape_skips_portrait_sessions_and_portraits_share_them() {
        let root =
            std::path::PathBuf::from(std::env::var_os("XDREMUX_PORTABLE_MEDIA_ROOT").unwrap());
        let models =
            std::path::PathBuf::from(std::env::var_os("XDREMUX_PORTABLE_MODELS_DIR").unwrap());
        let backend = PortableTexture::load(&models, "standard").unwrap();
        let decode = |file: &str| {
            let bytes = std::fs::read(root.join(file)).unwrap();
            Raster::decode(&bytes, &isobmff::parse_source_meta(&bytes).unwrap()).unwrap()
        };
        let landscape = decode("test-media/sources/iphone-outdoor-live/IMG_3675/IMG_3675.HEIC");
        let portrait = decode("test-media/sources/iphone-18-pro-live/IMG_3265/IMG_3265.HEIC");
        assert_eq!(backend.runtime.session_count(), 1);
        assert_eq!(backend.infer(&landscape).unwrap().0, 0);
        assert_eq!(backend.runtime.session_count(), 1);
        for _ in 0..2 {
            assert_eq!(backend.infer(&portrait).unwrap().1.len(), 2);
            assert_eq!(backend.runtime.session_count(), 5);
        }
    }

    #[test]
    #[ignore = "requires ONNX Runtime and the local portrait and landscape fixtures"]
    fn live_frames_keep_sky_across_face_transitions_and_reuse_sessions() {
        let root =
            std::path::PathBuf::from(std::env::var_os("XDREMUX_PORTABLE_MEDIA_ROOT").unwrap());
        let models =
            std::path::PathBuf::from(std::env::var_os("XDREMUX_PORTABLE_MODELS_DIR").unwrap());
        let backend = PortableTexture::load(&models, "standard").unwrap();
        let observe = |file: &str, pts| {
            let bytes = std::fs::read(root.join(file)).unwrap();
            let image =
                Raster::decode(&bytes, &isobmff::parse_source_meta(&bytes).unwrap()).unwrap();
            backend
                .observe_live_frame(image.rgb, image.width, image.height, pts)
                .unwrap()
        };
        let landscape = "test-media/sources/iphone-outdoor-live/IMG_3675/IMG_3675.HEIC";
        let empty = observe(landscape, 0);
        assert!(empty.faces.is_empty());
        assert!(empty.sky.bytes.iter().any(|&v| v > 128));
        assert_eq!(backend.runtime.session_count(), 4);

        let people = observe(
            "test-media/sources/iphone-18-pro-live/IMG_3265/IMG_3265.HEIC",
            33333,
        );
        assert_eq!(people.faces.len(), 2);
        assert_eq!(backend.runtime.session_count(), 5);
        let dark = backend
            .observe_live_frame(vec![2; 320 * 240 * 3], 320, 240, 66667)
            .unwrap();
        assert!(dark.faces.is_empty());
        assert!(dark.sky.bytes.iter().all(|&v| v == 0));
        let again = observe(landscape, 100000);
        assert!(again.faces.is_empty());
        assert_eq!(again.presentation_timestamp_us, Some(100000));
        assert_eq!(empty.sky.bytes, again.sky.bytes);
        assert_eq!(empty.person.bytes, again.person.bytes);
        assert_eq!(empty.skin.bytes, again.skin.bytes);
        assert_eq!(backend.runtime.session_count(), 5);
    }

    #[test]
    fn background_without_faces_has_no_spurious_texture() {
        let noise = vec![192; SIDE * SIDE];
        let selfie = SelfieMasks {
            person: noise.clone(),
            skin: noise.clone(),
            hair: noise.clone(),
            face_skin: noise.clone(),
        };
        let masks = Mattes::fuse(selfie, &noise, &vec![0; SIDE * SIDE], &[]);
        assert!(masks.instances.is_empty());
        for &(role, _) in apple_texture::NATIVE_PART_ROLES {
            if let Some(layer) = masks.part(role) {
                assert!(layer.iter().all(|&v| v == 0));
            }
        }
    }

    // Read the published HEVC mattes. Weak brow signals can be meaningful even
    // when no individual sample crosses half opacity.
    fn check_face_mattes(target: &[u8], report: &Value) {
        let people = report["people"].as_array().unwrap();
        if people.is_empty() {
            return;
        }
        assert_eq!(report["orientation"], 1);
        let meta = isobmff::parse_source_meta(target).unwrap();
        for &(role, uri) in apple_texture::NATIVE_PART_ROLES {
            // The smallest face-region fractions in these portraits are
            // 1.15% for brows, 2.17% for lips and 40.16% for face skin.
            let floor = match role {
                "semanticeyebrowsmatte" | "semanticlipsmatte" => 0.005,
                "semanticfaceskinmatte" => 0.20,
                _ => continue,
            };
            let id = texture_styles::find_existing_aux_by_uri(&meta, uri).unwrap();
            let mask = heif_item_decode::decode_item_components8(target, &meta, id).unwrap();
            assert_eq!(mask.channels, 1);
            let (w, h) = (mask.width as f64, mask.height as f64);
            for person in people {
                let [x, y, width, height]: [f64; 4] =
                    serde_json::from_value(person["bbox"].clone()).unwrap();
                let x0 = (x * w) as usize;
                let y0 = (y * h) as usize;
                let x1 = ((x + width).min(1.) * w).ceil() as usize;
                let y1 = ((y + height).min(1.) * h).ceil() as usize;
                let alpha: u64 = mask
                    .pixels
                    .chunks_exact(mask.width as usize)
                    .take(y1)
                    .skip(y0)
                    .flat_map(|row| &row[x0..x1])
                    .map(|&v| u64::from(v))
                    .sum();
                let fraction = alpha as f64 / (255. * ((x1 - x0) * (y1 - y0)) as f64);
                assert!(
                    fraction > floor,
                    "{} {} {role}: {fraction}",
                    report["input"],
                    person["key"]
                );
            }
        }
    }

    fn compare_hdr(source: &[u8], target: &[u8]) {
        let before = isobmff::parse_source_meta(source).unwrap();
        let after = isobmff::parse_source_meta(target).unwrap();
        let (tmap, gain) = isobmff::primary_tone_map(&before).unwrap();
        assert_eq!(after.primary_id, before.primary_id);
        assert_eq!(isobmff::primary_tone_map(&after), Some((tmap, gain)));
        let mut ids = vec![before.primary_id, gain, tmap];
        for id in [before.primary_id, gain] {
            if let Some(tiles) = before
                .refs
                .iter()
                .find(|r| r.from == id && r.rtype == "dimg")
            {
                assert!(after
                    .refs
                    .iter()
                    .any(|r| r.from == id && r.rtype == "dimg" && r.to == tiles.to));
                ids.extend(&tiles.to);
            }
        }
        for id in ids {
            let a = crate::iso_validate::read_item_payload(source, &before, id).unwrap();
            let b = crate::iso_validate::read_item_payload(target, &after, id).unwrap();
            assert!(a == b, "changed HDR item {id}");
        }
    }

    #[test]
    #[ignore = "requires ONNX Runtime, five texture models and the local HDR fixtures"]
    fn real_portable_stills_keep_primary_tiles_gain_and_tone_map() {
        let root =
            std::path::PathBuf::from(std::env::var_os("XDREMUX_PORTABLE_MEDIA_ROOT").unwrap());
        let models =
            std::path::PathBuf::from(std::env::var_os("XDREMUX_PORTABLE_MODELS_DIR").unwrap());
        let backend = PortableTexture::load(&models, "standard").unwrap();
        let out = std::env::temp_dir().join(format!("portable-stills-{}", std::process::id()));
        std::fs::create_dir(&out).unwrap();
        for (file, mode, detected, count) in [
            (
                "test-media/sources/cast-study/cast1_琥珀/IMG_3754.HEIC",
                "upgrade",
                1,
                1,
            ),
            (
                "test-media/sources/iphone-18-pro-live/IMG_3265/IMG_3265.HEIC",
                "redo",
                2,
                2,
            ),
            ("samples/portraits-20260902/IMG_2929.HEIC", "first", 3, 1),
            (
                "test-media/sources/iphone-outdoor-live/IMG_3675/IMG_3675.HEIC",
                "upgrade",
                0,
                0,
            ),
        ] {
            let input = root.join(file);
            let output = out
                .join(mode)
                .join("nested")
                .join(input.file_name().unwrap());
            let report = backend
                .convert(input.to_str().unwrap(), output.to_str().unwrap(), false)
                .unwrap();
            assert_eq!(report["mode"], mode);
            assert_eq!(report["detected"], detected);
            assert_eq!(report["people"].as_array().unwrap().len(), count);
            let target = std::fs::read(&output).unwrap();
            assert!(backend
                .convert(input.to_str().unwrap(), output.to_str().unwrap(), false)
                .unwrap_err()
                .contains("output already exists"));
            assert_eq!(std::fs::read(&output).unwrap(), target);
            let source = std::fs::read(input).unwrap();
            compare_hdr(&source, &target);
            check_face_mattes(&target, &report);
            let style = |data: &[u8]| {
                let meta = isobmff::parse_source_meta(data).unwrap();
                let id = crate::photographic_styles_item(&meta).unwrap().item_id;
                crate::iso_validate::read_item_payload(data, &meta, id).unwrap()
            };
            if mode == "first" {
                let fields = crate::styles_bplist::read_dict(&style(&target)).unwrap();
                let (_, crate::styles_bplist::PlistValue::Dict(flags)) =
                    fields.iter().find(|(k, _)| k == "7").unwrap()
                else {
                    panic!("missing semantics")
                };
                let value = |key: &str| {
                    flags
                        .iter()
                        .find(|(k, _)| k == key)
                        .unwrap()
                        .1
                        .as_number()
                        .unwrap()
                };
                assert_eq!(value("PersonMasksValidHint"), 1.0);
                assert!(value("SkinRatio") > 0.0 && value("PeopleRatio") >= value("SkinRatio"));
            } else {
                assert_eq!(style(&source), style(&target), "{mode}");
            }
        }
        for (file, orientation, segmentation_only) in [
            (
                "test-media/xiaomi-mix-flip-2/photos/IMG_20261031_203552.jpg",
                1,
                true,
            ),
            ("test-media/p0-2-verify/IMG_0015.HEIC", 6, false),
            (
                "test-media/conversions/cd-20261212/inputs/mirror.heic",
                4,
                false,
            ),
        ] {
            let input = root.join(file);
            let output = out.join(input.file_name().unwrap()).with_extension("heic");
            let report = backend
                .convert(input.to_str().unwrap(), output.to_str().unwrap(), false)
                .unwrap();
            assert_eq!(report["orientation"], orientation);
            assert_eq!(report["segmentationOnly"], usize::from(segmentation_only));
            assert_eq!(
                report["people"].as_array().unwrap().len(),
                usize::from(!segmentation_only)
            );
            assert!(report["coverage256"]["semantichairmatte"].as_u64().unwrap() > 0);
            assert!(
                report["coverage256"]["semanticskinmattev2"]
                    .as_u64()
                    .unwrap()
                    > 0
            );
            if segmentation_only {
                assert_eq!(report["coverage256"]["semanticnosematte"], 0);
                assert_eq!(report["coverage256"]["semanticlipsmatte"], 0);
            }
        }
        std::fs::remove_dir_all(out).unwrap();
    }
}
