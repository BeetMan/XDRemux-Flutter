//! One-call conversion pipeline and output planning shared by every
//! front-end (plan: docs/plans/apple-native.md §4.2).
//!
//! Until now each UI (Dart, Swift, ArkTS) re-implemented the same policy
//! glue around the C ABI: map its config enums to `ConvertConfig` bytes,
//! call convert, verify the output (plus the Styles / Portrait structure
//! checks when those were requested), and for Photographic Styles 3 run the
//! two injection passes. [`run_pipeline`] does all of that from one JSON
//! config, and [`plan_output`] answers the pre-conversion questions
//! (capture-mode folder, Huawei admission, Motion Photo, output file name)
//! so the three apps stop drifting.
//!
//! The JSON config uses the Dart / Swift `ConversionConfig` keys verbatim:
//! `outputMode` ("oppo" | "apple"), `oppoCompatibility`, `oppoCameraTail`,
//! `applePhotographicStyles`, `applePhotographicStyles3`, `applePortrait`,
//! `gainMap444`, `fileNameSuffix`, `categorizeOutputByMode`. Deprecated `strictTmap` keys in
//! saved configs are accepted and ignored. Missing keys take the shared
//! defaults.

use std::ffi::CString;

use serde_json::{json, Value};

use crate::{
    apple_texture::TextureInferenceMode, portable_texture::PortableOptions, ConvertConfig,
    StylesCheck,
};

/// Only consulted when writing a Styles 3 still. Auto never opens local models.
#[derive(Debug, Clone, PartialEq)]
pub enum InferenceBackend {
    System(TextureInferenceMode),
    Portable(PortableOptions),
}

impl InferenceBackend {
    fn parse(value: &Value) -> Result<Self, String> {
        let name = value
            .get("inferenceBackend")
            .and_then(Value::as_str)
            .unwrap_or("auto");
        Ok(match name {
            "auto" => Self::System(TextureInferenceMode::Auto),
            "apple" | "native" => Self::System(TextureInferenceMode::Native),
            "standard" => Self::System(TextureInferenceMode::Standard),
            "portable" => {
                let models = crate::portable_models::models_directory(
                    value
                        .get("modelsDir")
                        .and_then(Value::as_str)
                        .unwrap_or_default(),
                );
                let profile = value
                    .get("modelProfile")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("standard")
                    .to_owned();
                Self::Portable(PortableOptions { models, profile })
            }
            _ => return Err(format!("unknown inferenceBackend: {name}")),
        })
    }
}

/// Target container for the shared conversion pipeline.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum OutputContainer {
    #[default]
    Heic,
    Jpeg,
}

impl OutputContainer {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Heic => "heic",
            Self::Jpeg => "jpeg",
        }
    }

    pub fn extension(self) -> &'static str {
        match self {
            Self::Heic => "heic",
            Self::Jpeg => "jpg",
        }
    }
}

/// Parsed front-end config.
#[derive(Debug, Clone, PartialEq)]
pub struct PipelineConfig {
    pub apple_output: bool,
    pub output_container: OutputContainer,
    pub jpeg_quality: u8,
    pub oppo_compat: u8,
    pub oppo_camera_tail: u8,
    pub styles: bool,
    pub styles3: bool,
    /// Original filename when the caller staged the photo under a different name.
    pub grain_source_name: Option<String>,
    pub inference_backend: InferenceBackend,
    pub android_motion: Option<crate::motion_photo_export::android::Request>,
    pub portrait: bool,
    pub gain_map_444: bool,
    pub file_name_suffix: String,
    pub categorize_output_by_mode: bool,
    /// `hevcEncoder`: which compiled HEVC encoder this conversion uses (a
    /// name from `xdremux_codec_capabilities().hevcEncoders`). `None`, or a
    /// name this build does not have, means the build's default.
    pub hevc_encoder: Option<String>,
    pub heif_decoder: crate::heif_decode::Decoder,
}

impl Default for PipelineConfig {
    fn default() -> Self {
        Self {
            apple_output: false,
            output_container: OutputContainer::Heic,
            jpeg_quality: crate::jpeg_export::JPEG_QUALITY,
            oppo_compat: 2,        // "on"
            oppo_camera_tail: 255, // "automatic"
            styles: false,
            styles3: false,
            grain_source_name: None,
            inference_backend: InferenceBackend::System(TextureInferenceMode::Auto),
            android_motion: None,
            portrait: false,
            gain_map_444: false,
            file_name_suffix: "_iso".to_string(),
            categorize_output_by_mode: false,
            hevc_encoder: None,
            heif_decoder: Default::default(),
        }
    }
}

/// `oppoCompatibility` names → `ConvertConfig.oppo_compat` (same table as
/// Dart `OppoCompatMode.rustValue` / Swift `OppoCompatMode.rustValue`).
fn oppo_compat_byte(name: &str) -> Result<u8, String> {
    Ok(match name {
        "off" => 0,
        "auto" => 1,
        "on" => 2,
        "tail" => 3,
        "iso" => 4,
        "isoNoLocal" => 5,
        "isoGraph" => 6,
        other => return Err(format!("unknown oppoCompatibility: {other}")),
    })
}

/// `oppoCameraTail` names → `ConvertConfig.oppo_camera_tail` (255 = let the
/// core choose).
fn oppo_camera_tail_byte(name: &str) -> Result<u8, String> {
    Ok(match name {
        "automatic" => 255,
        "off" => 0,
        "watermark" => 1,
        "compact" => 2,
        "preserve" => 3,
        "preserveWithoutPortrait" => 4,
        "preserveWithoutPortraitOrPrivateHdr" => 5,
        "preserveWithoutPrivateUhdr" => 6,
        "preserveWithoutPrivateHdr" => 7,
        "preserveNoUhdr" => 8,
        "preserveNoHdr" => 9,
        other => return Err(format!("unknown oppoCameraTail: {other}")),
    })
}

pub fn parse_config(config_json: &str) -> Result<PipelineConfig, String> {
    config_from_value(&config_value(config_json)?)
}

fn config_value(config_json: &str) -> Result<Value, String> {
    if config_json.trim().is_empty() {
        Ok(json!({}))
    } else {
        serde_json::from_str(config_json).map_err(|e| format!("config is not JSON: {e}"))
    }
}

fn config_from_value(v: &Value) -> Result<PipelineConfig, String> {
    let mut cfg = PipelineConfig::default();
    let s = |key: &str| v.get(key).and_then(Value::as_str);
    let b = |key: &str, default: bool| v.get(key).and_then(Value::as_bool).unwrap_or(default);
    match s("outputMode") {
        None | Some("oppo") => cfg.apple_output = false,
        Some("apple") => cfg.apple_output = true,
        Some(other) => return Err(format!("unknown outputMode: {other}")),
    }
    match s("outputContainer") {
        None | Some("heic") => cfg.output_container = OutputContainer::Heic,
        Some("jpeg") | Some("jpg") => cfg.output_container = OutputContainer::Jpeg,
        Some(other) => return Err(format!("unknown outputContainer: {other}")),
    }
    if let Some(q_val) = v.get("jpegQuality") {
        let q = q_val
            .as_u64()
            .ok_or_else(|| format!("jpegQuality must be an integer 1..=100, got {q_val}"))?;
        if !(1..=100).contains(&q) {
            return Err(format!("jpegQuality must be in 1..=100, got {q}"));
        }
        cfg.jpeg_quality = q as u8;
    }
    if let Some(name) = s("oppoCompatibility") {
        cfg.oppo_compat = oppo_compat_byte(name)?;
    }
    if let Some(name) = s("oppoCameraTail") {
        cfg.oppo_camera_tail = oppo_camera_tail_byte(name)?;
    }
    cfg.styles = b("applePhotographicStyles", false);
    cfg.styles3 = b("applePhotographicStyles3", false);
    cfg.grain_source_name = s("grainSourceName")
        .filter(|name| !name.is_empty())
        .map(str::to_owned);
    cfg.inference_backend = InferenceBackend::parse(v)?;
    cfg.gain_map_444 = b("gainMap444", false);
    cfg.portrait = b("applePortrait", false);
    cfg.android_motion = crate::motion_photo_export::android::Request::parse(v)?;
    if cfg.android_motion.is_some()
        && (cfg.portrait || cfg.styles || cfg.styles3 || cfg.gain_map_444)
    {
        return Err("Android Motion Photo export does not apply Apple editing layers".into());
    }
    if let Some(suffix) = s("fileNameSuffix") {
        cfg.file_name_suffix = suffix.to_string();
    }
    cfg.categorize_output_by_mode = b("categorizeOutputByMode", false);
    if let Some(name) = s("heifDecoder") {
        cfg.heif_decoder = crate::heif_decode::Decoder::parse(name)?;
    }
    cfg.hevc_encoder = s("hevcEncoder").map(str::to_string);
    Ok(cfg)
}

impl PipelineConfig {
    /// The bytes every front-end used to compute itself: Apple output turns
    /// OPPO compat and tail off and is the only mode where Styles / Portrait
    /// apply (Styles 3 implies Styles).
    pub fn convert_config(&self) -> ConvertConfig {
        if self.apple_output {
            ConvertConfig {
                oppo_compat: 0,
                oppo_camera_tail: 0,
                strict_tmap: if self.gain_map_444 && self.output_container == OutputContainer::Heic
                {
                    crate::GAIN_MAP_444
                } else {
                    0
                },
                apple_photographic_styles: if self.styles3 {
                    2
                } else if self.styles {
                    1
                } else {
                    0
                },
                apple_portrait: self.portrait as u8,
            }
        } else {
            ConvertConfig {
                oppo_compat: self.oppo_compat,
                oppo_camera_tail: self.oppo_camera_tail,
                strict_tmap: 0,
                apple_photographic_styles: 0,
                apple_portrait: 0,
            }
        }
    }

    pub fn wants_styles(&self) -> bool {
        self.apple_output && (self.styles || self.styles3)
    }
    pub fn wants_styles3(&self) -> bool {
        self.apple_output && self.styles3
    }
    fn portable(&self) -> Option<&PortableOptions> {
        match &self.inference_backend {
            InferenceBackend::Portable(options) if self.wants_styles3() => Some(options),
            _ => None,
        }
    }

    // Preserve the original Styles 2 graph. A Portable redo replaces only
    // texture and semantic items after the lossless ISO export.
    fn base_config(&self, already_styled: bool) -> ConvertConfig {
        let mut config = self.convert_config();
        if already_styled && self.portable().is_some() {
            config.apple_photographic_styles = 0;
        }
        config
    }

    pub fn wants_portrait(&self) -> bool {
        self.apple_output && self.portrait
    }

    pub fn jpeg_conflict_reason(&self) -> Option<&'static str> {
        if self.output_container != OutputContainer::Jpeg {
            return None;
        }
        if self.styles || self.styles3 || self.portrait {
            return Some(
                "dual-layer HDR JPEG does not support Apple Photographic Styles or Portrait layers",
            );
        }
        if !self.apple_output && self.oppo_camera_tail != 0 && self.oppo_camera_tail != 255 {
            return Some("dual-layer HDR JPEG does not support OPPO private camera-tail retention");
        }
        None
    }
}

/// Whether `data` already is the product this request would publish.
///
/// Reconversion can still be refused (for example a Styles 3 file asked for
/// Styles 3 again). That refusal is about writing a new file, not about
/// whether the existing file already satisfies the request.
fn request_already_satisfied(data: &[u8], cfg: &PipelineConfig) -> bool {
    if cfg.portable().is_some() {
        return false;
    }
    if cfg.output_container == OutputContainer::Jpeg {
        return verify_hdr_jpeg_bytes(data);
    }
    if crate::iso_validate::validate_gain_map_graph(data).is_err() {
        return false;
    }
    if cfg.apple_output {
        if cfg.wants_styles3() {
            if !crate::verify_iso_gain_map(data)
                || crate::verify_style_state(data, 3, StylesCheck::Reuse).is_err()
                || !styles3_layers_present(data)
            {
                return false;
            }
        } else if cfg.wants_styles()
            && crate::verify_style_state(data, 2, StylesCheck::Reuse).is_err()
        {
            return false;
        }
        if cfg.wants_portrait() && !crate::verify_portrait_graph(data) {
            return false;
        }
        return true;
    }
    let mode = crate::exif::OppoCompat::from_u8(cfg.oppo_compat);
    if mode != crate::exif::OppoCompat::Off
        && matches!(
            crate::iso_source::classify(data),
            crate::iso_source::IsoSource::Hdr(_)
        )
        && !crate::isobmff_write::iso_heic_satisfies_oppo_compat(data, mode)
    {
        return false;
    }
    true
}

fn styles3_layers_present(data: &[u8]) -> bool {
    let Ok(meta) = crate::isobmff::parse_source_meta(data) else {
        return false;
    };
    crate::has_texture_styles(&meta) && crate::texture_styles::has_active_semantic_mattes(&meta)
}

/// Verify that `data` is a readable dual-layer ISO 21496-1 HDR JPEG.
pub fn verify_hdr_jpeg_bytes(data: &[u8]) -> bool {
    crate::jpeg_export::index_dual_layer_jpeg(data).is_ok()
        && crate::uhdr_jpeg::parse(data).ok().flatten().is_some()
}

/// Verify that `data` is a readable Google Motion Photo in the requested
/// container (`"google-heic"` or `"google-jpeg"`).
///
/// A `google-heic` whose still is standard ISO HDR must already carry OPPO
/// routing. Older exports packaged the iPhone still unchanged, so a generic
/// Motion Photo check is not enough to treat them as the current product.
/// Google JPEG and HEIC stills that are not ISO HDR keep the previous check.
pub fn verify_google_motion_photo_bytes(data: &[u8], target: &str) -> bool {
    let Ok(Some(asset)) = crate::motion_photo::parse_motion_photo(data) else {
        return false;
    };
    if asset.video_range.end <= asset.video_range.start
        || asset.video_range.end as usize > data.len()
    {
        return false;
    }
    match target {
        "google-heic" => {
            data.len() >= 12
                && &data[4..8] == b"ftyp"
                && google_heic_still_satisfies_oppo_upgrade(data)
        }
        "google-jpeg" => data.starts_with(&[0xFF, 0xD8]),
        _ => false,
    }
}

fn google_heic_still_satisfies_oppo_upgrade(data: &[u8]) -> bool {
    let Ok(still) = crate::motion_photo_export::unpack_google_heic_still(data) else {
        return false;
    };
    match crate::iso_source::classify(&still) {
        crate::iso_source::IsoSource::Hdr(_) => {
            crate::isobmff_write::iso_heic_is_oppo_ready(&still)
        }
        _ => true,
    }
}

/// Grain seed for the Styles 3 texture item: Dart's `_grainSeedFor` (Java
/// string hash over UTF-16 units, 31-bit mask) so the same file name gives
/// the same grain on every platform.
pub fn grain_seed(name: &str) -> u64 {
    let mut h: u64 = 0;
    for unit in name.encode_utf16() {
        h = (h.wrapping_mul(31).wrapping_add(unit as u64)) & 0x7fff_ffff;
    }
    h
}

fn file_name(path: &str) -> &str {
    std::path::Path::new(path)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(path)
}

fn file_stem(path: &str) -> String {
    std::path::Path::new(path)
        .file_stem()
        .and_then(|n| n.to_str())
        .unwrap_or("")
        .to_string()
}

/// Convert → verify → (Styles 3 post-process → verify again). `handle` is a
/// progress handle from `xdremux_progress_begin` (0 for none); cancellation
/// through `xdremux_progress_cancel` surfaces as `cancelled: true`.
pub fn run_pipeline(input: &str, output: &str, config_json: &str, handle: u32) -> Value {
    let cfg = match parse_config(config_json) {
        Ok(c) => c,
        Err(e) => return json!({ "success": false, "stage": "config", "errorMessage": e }),
    };
    // Every encode of this conversion (including the Styles 3 post-process)
    // runs on this thread, inside the scope.
    let encoder = cfg
        .hevc_encoder
        .as_deref()
        .and_then(crate::hevc::HevcBackend::from_name);
    cfg.heif_decoder.scoped(|| {
        crate::hevc::HevcBackend::scoped(encoder, || run_with_config(input, output, &cfg, handle))
    })
}

pub(crate) struct TempStageFile(pub(crate) std::path::PathBuf);

impl TempStageFile {
    pub(crate) fn for_output(output: &str) -> Result<Self, String> {
        static STAGE_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
        let out_path = std::path::Path::new(output);
        let parent = out_path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| std::path::Path::new("."));
        if !parent.exists() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("create output parent {}: {e}", parent.display()))?;
        }
        let seq = STAGE_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let stage = parent.join(format!(
            ".xdremux_stage_{}_{}.heic",
            std::process::id(),
            seq
        ));
        Ok(Self(stage))
    }
}

impl Drop for TempStageFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

struct PipelineProgressGuard(u32);

impl Drop for PipelineProgressGuard {
    fn drop(&mut self) {
        if self.0 != 0 {
            crate::progress::end_progress_with(self.0);
        }
    }
}

fn run_with_config(input: &str, output: &str, cfg: &PipelineConfig, handle: u32) -> Value {
    let _progress_guard = PipelineProgressGuard(handle);
    if let Err(e) = crate::progress::check_cancelled_for(handle) {
        return json!({
            "success": false, "stage": "convert", "cancelled": true,
            "errorMessage": e,
        });
    }
    if let Some(request) = &cfg.android_motion {
        return request.convert(input, output, cfg.jpeg_quality, handle).unwrap_or_else(|error| {
            let cancelled = error.contains(crate::progress::CANCELLED_MESSAGE) ||
                crate::progress::is_cancelled_for(handle);
            json!({"success":false,"stage":"motionPhoto","cancelled":cancelled,"errorMessage":error})
        });
    }
    if cfg.output_container == OutputContainer::Jpeg {
        return run_hdr_jpeg_pipeline(input, output, cfg, handle);
    }
    let stage = match TempStageFile::for_output(output) {
        Ok(s) => s,
        Err(e) => return json!({ "success": false, "stage": "config", "errorMessage": e }),
    };
    let (c_in, c_stage) = match (
        CString::new(input),
        CString::new(stage.0.to_string_lossy().as_bytes()),
    ) {
        (Ok(a), Ok(b)) => (a, b),
        _ => {
            return json!({ "success": false, "stage": "config", "errorMessage": "path contains NUL" })
        }
    };
    if let Some(options) = cfg.portable() {
        if input == output
            || std::fs::canonicalize(input)
                .ok()
                .zip(std::fs::canonicalize(output).ok())
                .is_some_and(|(a, b)| a == b)
        {
            return json!({"success":false, "stage":"config", "errorMessage":"Portable output must not replace the source photo"});
        }
        if let Err(e) = options.probe() {
            return json!({"success":false, "stage":"styles3", "errorMessage":e});
        }
    }
    let (upgrade, contour) = if cfg.wants_styles3() {
        let raw = match std::fs::read(input) {
            Ok(data) => data,
            Err(e) => {
                return json!({"success":false, "stage":"convert","errorMessage":format!("read Styles 3 source: {e}")})
            }
        };
        let existing = matches!(crate::iso_source::classify(&raw),
            crate::iso_source::IsoSource::Hdr(ref meta) if crate::photographic_styles_item(meta).is_some());
        let contour = if cfg.portable().is_none() {
            crate::portrait::huawei_person_contour(&raw)
        } else {
            None
        };
        (existing, contour)
    } else {
        (false, None)
    };
    let bytes = cfg.base_config(upgrade);
    let result = crate::convert_with_progress_keeping_handle(
        c_in.as_ptr(),
        c_stage.as_ptr(),
        &bytes,
        handle,
    );
    let take = |p: *mut std::os::raw::c_char| -> Option<String> {
        if p.is_null() {
            None
        } else {
            Some(
                unsafe { std::ffi::CStr::from_ptr(p) }
                    .to_string_lossy()
                    .into_owned(),
            )
        }
    };
    let success = result.success;
    let mode = take(result.mode);
    let family = take(result.family);
    let edr_scale = result.edr_scale;
    let gain_map_max = result.gain_map_max;
    let error = take(result.error_message);
    unsafe { crate::xdremux_free_result(result) };

    if !success {
        let cancelled = error.as_deref() == Some(crate::progress::CANCELLED_MESSAGE)
            || crate::progress::is_cancelled_for(handle);
        return json!({
            "success": false, "stage": "convert", "cancelled": cancelled,
            "errorMessage": if cancelled { Some(crate::progress::CANCELLED_MESSAGE.to_string()) } else { error },
            "mode": mode, "family": family,
        });
    }
    if let Err(e) = crate::progress::check_cancelled_for(handle) {
        return json!({
            "success": false, "stage": "convert", "cancelled": true,
            "errorMessage": e, "mode": mode, "family": family,
        });
    }

    let data = match std::fs::read(&stage.0) {
        Ok(d) => d,
        Err(e) => {
            return json!({ "success": false, "stage": "verify", "outputValid": false,
                           "errorMessage": format!("core reported success but the staged output is unreadable: {e}") })
        }
    };
    let _ = std::fs::remove_file(&stage.0);
    let mut verified: Vec<&str> = Vec::new();
    let verify =
        |data: &[u8], verified: &mut Vec<&str>, strict_level: Option<u8>| -> Result<(), String> {
            if !crate::verify_iso_gain_map(data) {
                return Err("output failed the ISO gain-map structure check".into());
            }
            verified.push("iso");
            if cfg.wants_styles() {
                if let Some(level) = strict_level {
                    crate::verify_photographic_styles_strict(data, level).map_err(|e| {
                        format!("output Photographic Styles verification failed: {e}")
                    })?;
                } else if !crate::verify_photographic_styles(data) {
                    return Err("output is missing Apple Photographic Styles data".into());
                }
                verified.push("styles");
            }
            if cfg.wants_portrait() {
                if !crate::verify_portrait_graph(data) {
                    return Err("output is missing Apple Portrait data".into());
                }
                verified.push("portrait");
            }
            Ok(())
        };
    // Intermediate strictness: a Styles 3 upgrade source may carry a legacy
    // SmartStyle key set (e.g. keys 0-5) that the completion step below
    // fills in before its own strict Styles 2 check — deferring strict
    // verification to the final file avoids rejecting those upgrades
    // (acceptance 0.5.0-C/D IMG_E3730 case).
    let intermediate_level = if cfg.wants_styles3() { None } else { Some(2) };
    if let Err(e) = verify(&data, &mut verified, intermediate_level) {
        return json!({ "success": false, "stage": "verify", "outputValid": false, "errorMessage": e,
                       "mode": mode, "family": family, "edrScale": edr_scale, "gainMapMax": gain_map_max });
    }
    if let Err(e) = crate::progress::check_cancelled_for(handle) {
        return json!({ "success": false, "stage": "verify", "cancelled": true, "errorMessage": e,
                       "mode": mode, "family": family });
    }

    let mut result_fields = json!({
        "styles3Applied": false, "styles3Inference": null, "styles3PeopleCount": null,
        "styles3InstanceKeys": null, "grainSeed": null
    });
    let final_bytes = if cfg.wants_styles3() {
        let seed = grain_seed(file_name(cfg.grain_source_name.as_deref().unwrap_or(input)));
        let step = (|| -> Result<Vec<u8>, String> {
            crate::progress::check_cancelled_for(handle)?;
            let (base, mode, seed) = if upgrade && cfg.portable().is_some() {
                let meta = crate::isobmff::parse_source_meta(&data)?;
                crate::portable_texture::existing_base(data, &meta, seed)?
            } else {
                (data, if upgrade { "upgrade" } else { "first" }, seed)
            };
            let ensured = crate::styles_scaffold::ensure_smart_style_flags(&base)
                .map_err(|e| format!("PS3 SmartStyle completion failed: {e}"))?;
            drop(base);
            let (output, inference, count, keys) = match &cfg.inference_backend {
                InferenceBackend::Portable(options) => {
                    let rendered = options.load()?.render(ensured, mode, seed, false, handle)?;
                    (
                        rendered.bytes,
                        "portable",
                        rendered.keys.len(),
                        rendered.keys,
                    )
                }
                InferenceBackend::System(selected) => {
                    crate::verify_photographic_styles_strict(&ensured, 2)
                        .map_err(|e| format!("PS3 base Styles 2 validation failed: {e}"))?;
                    let mut result =
                        crate::texture_styles::apply_styles3_texture_with_contour_and_cancel(
                            &ensured,
                            seed,
                            contour.as_ref(),
                            *selected,
                            handle,
                        )?;
                    if !upgrade {
                        result.semantic_flags.write_new_style(&mut result.bytes)?;
                    }
                    (
                        result.bytes,
                        if result.used_native_inference {
                            "native"
                        } else {
                            "standard"
                        },
                        result.people_count,
                        result.instance_keys,
                    )
                }
            };
            result_fields = json!({
                "styles3Applied": true, "styles3Inference": inference, "styles3Mode":mode,
                "styles3PeopleCount": count, "styles3InstanceKeys": keys, "grainSeed":seed
            });
            Ok(output)
        })();
        match step {
            Ok(applied) => applied,
            Err(e) => {
                let cancelled = e == crate::progress::CANCELLED_MESSAGE
                    || crate::progress::is_cancelled_for(handle);
                return json!({
                    "success": false, "stage": "styles3", "cancelled": cancelled,
                    "errorMessage": e
                });
            }
        }
    } else {
        data
    };

    if let Err(e) = crate::progress::check_cancelled_for(handle) {
        let st = if cfg.wants_styles3() {
            "styles3"
        } else {
            "verify"
        };
        return json!({ "success": false, "stage": st, "cancelled": true, "errorMessage": e });
    }

    // Publish atomically ONLY after base conversion, Styles 2/3, and native readback succeed.
    // Any failure or cancellation preserves pre-existing `output` intact.
    let out_path = std::path::Path::new(output);
    let mut publication = crate::live_photo_publish::Publication::new(true);
    if let Err(e) = publication.stage_file(out_path, &final_bytes) {
        let st = if cfg.wants_styles3() {
            "styles3"
        } else {
            "verify"
        };
        return json!({ "success": false, "stage": st, "errorMessage": e });
    }
    verified.clear();
    if let Err(e) = publication.finish("still", || {
        crate::progress::check_cancelled_for(handle)?;
        crate::live_photo_publish::compare_file(out_path, &final_bytes)?;
        let final_level = if cfg.wants_styles3() { 3 } else { 2 };
        verify(&final_bytes, &mut verified, Some(final_level))
    }) {
        let st = if cfg.wants_styles3() {
            "styles3"
        } else {
            "verify"
        };
        let msg = e.to_string();
        let cancelled = msg.contains(crate::progress::CANCELLED_MESSAGE)
            || crate::progress::is_cancelled_for(handle);
        return json!({ "success": false, "stage": st, "cancelled": cancelled,
                       "outputValid": false, "errorMessage": msg });
    }

    let mut report = json!({
        "success": true, "stage": "done", "cancelled": false,
        "container": "heic", "lossy": false,
        "mode": mode, "family": family, "edrScale": edr_scale, "gainMapMax": gain_map_max,
        "outputValid": true, "verified": verified,
    });
    report
        .as_object_mut()
        .unwrap()
        .append(result_fields.as_object_mut().unwrap());
    report
}

fn run_hdr_jpeg_pipeline(input: &str, output: &str, cfg: &PipelineConfig, handle: u32) -> Value {
    if let Some(reason) = cfg.jpeg_conflict_reason() {
        return json!({
            "success": false, "stage": "config", "cancelled": false,
            "container": "jpeg", "lossy": true,
            "errorMessage": reason,
        });
    }
    if let Err(e) = crate::progress::check_cancelled_for(handle) {
        return json!({
            "success": false, "stage": "convert", "cancelled": true,
            "container": "jpeg", "lossy": true,
            "errorMessage": e,
        });
    }
    crate::progress::set_progress_for(handle, 1, 0, 1);
    let data = match std::fs::read(input) {
        Ok(d) => d,
        Err(e) => {
            return json!({
                "success": false, "stage": "convert", "cancelled": false,
                "container": "jpeg", "lossy": true,
                "errorMessage": format!("cannot read input: {e}"),
            })
        }
    };
    if let Err(e) = crate::progress::check_cancelled_for(handle) {
        return json!({
            "success": false, "stage": "convert", "cancelled": true,
            "container": "jpeg", "lossy": true,
            "errorMessage": e,
        });
    }
    crate::progress::set_progress_for(handle, 2, 0, 1);
    let exported = match crate::jpeg_export::export_static_hdr_jpeg_from_heif_with_quality(
        &data,
        cfg.jpeg_quality,
    ) {
        Ok(e) => e,
        Err(e) => {
            return json!({
                "success": false, "stage": "convert", "cancelled": false,
                "container": "jpeg", "lossy": true,
                "errorMessage": e,
            })
        }
    };
    if let Err(e) = crate::progress::check_cancelled_for(handle) {
        return json!({
            "success": false, "stage": "verify", "cancelled": true,
            "container": "jpeg", "lossy": true,
            "errorMessage": e,
        });
    }
    crate::progress::set_progress_for(handle, 4, 0, 1);
    let out_path = std::path::Path::new(output);
    let mut publication = crate::live_photo_publish::Publication::new(true);
    let parent = crate::live_photo_publish::parent_of(out_path);
    let staged = std::fs::create_dir_all(parent)
        .map_err(|e| format!("create output parent {}: {e}", parent.display()))
        .and_then(|()| publication.stage_file(out_path, &exported.bytes));
    if let Err(e) = staged {
        return json!({
            "success": false, "stage": "verify", "cancelled": false,
            "container": "jpeg", "lossy": true,
            "errorMessage": e.to_string(),
        });
    }
    if let Err(e) = publication.finish("hdr-jpeg", || {
        crate::progress::check_cancelled_for(handle)?;
        crate::live_photo_publish::compare_file(out_path, &exported.bytes)?;
        if !verify_hdr_jpeg_bytes(&exported.bytes) {
            return Err("output failed dual-layer ISO HDR JPEG readback".into());
        }
        Ok(())
    }) {
        let msg = e.to_string();
        let cancelled = msg.contains(crate::progress::CANCELLED_MESSAGE)
            || crate::progress::is_cancelled_for(handle);
        return json!({
            "success": false, "stage": "verify", "cancelled": cancelled,
            "container": "jpeg", "lossy": true,
            "outputValid": false, "errorMessage": msg,
        });
    }
    let gain_map_max = exported
        .iso_metadata
        .gain_map_max
        .iter()
        .copied()
        .map(f64::from)
        .fold(0.0_f64, f64::max);
    let edr_scale = f64::from(exported.iso_metadata.hdr_capacity_max);
    json!({
        "success": true, "stage": "done", "cancelled": false,
        "container": "jpeg", "lossy": true,
        "jpegQuality": cfg.jpeg_quality,
        "mode": "hdr-jpeg", "family": "iso",
        "edrScale": edr_scale, "gainMapMax": gain_map_max,
        "outputValid": true, "verified": ["iso-jpeg"],
        "styles3Applied": false,
    })
}

/// Discover a verified same-stem Apple Live Photo companion video next to
/// `still_path`. Returns JSON:
/// - `{found: true, moviePath, presentationTimestampUs, presentationTimestampSource}`
/// - `{found: false, conflict: true, errorMessage}` when >1 verified videos match
/// - `{found: false, mismatch: true, candidatePath, errorMessage}` when a same-stem
///   video exists but its content identifier does not match
/// - `{found: false}` when no companion video exists.
pub fn discover_apple_live_movie(still_path: &str) -> Value {
    let still = std::path::Path::new(still_path);
    let Some(parent) = still.parent() else {
        return json!({ "found": false });
    };
    let Some(stem) = still.file_stem().and_then(|s| s.to_str()) else {
        return json!({ "found": false });
    };
    let Ok(entries) = std::fs::read_dir(parent) else {
        return json!({ "found": false });
    };
    let mut candidates: Vec<std::path::PathBuf> = entries
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.is_file())
        .filter(|p| {
            p.extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| e.eq_ignore_ascii_case("mov") || e.eq_ignore_ascii_case("mp4"))
        })
        .filter(|p| {
            p.file_stem()
                .and_then(|s| s.to_str())
                .is_some_and(|s| s.eq_ignore_ascii_case(stem))
        })
        .collect();
    candidates.sort();
    if candidates.is_empty() {
        return json!({ "found": false });
    }
    let still_bytes = match std::fs::read(still) {
        Ok(b) => b,
        Err(_) => return json!({ "found": false }),
    };
    let mut matched: Vec<(std::path::PathBuf, Option<i64>, &'static str)> = Vec::new();
    let mut first_mismatch: Option<(std::path::PathBuf, String)> = None;
    for candidate in candidates {
        let Ok(video_bytes) = std::fs::read(&candidate) else {
            continue;
        };
        match crate::motion_photo_export::verify_apple_pair(&still_bytes, &video_bytes) {
            Ok(_) => {
                let (ts, src) = crate::motion_photo_export::cover_timestamp_us(&video_bytes)
                    .unwrap_or((
                        None,
                        crate::motion_photo_export::PresentationTimestampSource::Unknown,
                    ));
                matched.push((candidate, ts, src.as_str()));
            }
            Err(reason) => {
                if first_mismatch.is_none() {
                    first_mismatch = Some((candidate, reason));
                }
            }
        }
    }
    if matched.len() == 1 {
        let (path, ts, src) = matched.remove(0);
        return json!({
            "found": true,
            "moviePath": path.to_string_lossy(),
            "presentationTimestampUs": ts,
            "presentationTimestampSource": src,
        });
    }
    if matched.len() > 1 {
        return json!({
            "found": false,
            "conflict": true,
            "errorMessage": "同目录存在多个匹配的实况视频候选，请手动确认配对",
        });
    }
    if let Some((candidate, reason)) = first_mismatch {
        return json!({
            "found": false,
            "mismatch": true,
            "candidatePath": candidate.to_string_lossy(),
            "errorMessage": reason,
        });
    }
    json!({ "found": false })
}

/// Verify an explicit Apple Live Photo `(still_path, movie_path)` pair.
pub fn verify_apple_live_pair(still_path: &str, movie_path: &str) -> Value {
    let still_bytes = match std::fs::read(still_path) {
        Ok(b) => b,
        Err(e) => {
            return json!({ "paired": false, "errorMessage": format!("cannot read still: {e}") })
        }
    };
    let video_bytes = match std::fs::read(movie_path) {
        Ok(b) => b,
        Err(e) => {
            return json!({ "paired": false, "errorMessage": format!("cannot read movie: {e}") })
        }
    };
    if let Err(reason) = crate::motion_photo_export::verify_apple_pair(&still_bytes, &video_bytes) {
        let code = if reason.starts_with("Apple Live Photo content identifiers do not match") {
            "live_photo_pair_mismatch"
        } else {
            "unsupported_live_photo"
        };
        return json!({ "paired": false, "code": code, "errorMessage": reason });
    }
    let (ts, src) = crate::motion_photo_export::cover_timestamp_us(&video_bytes).unwrap_or((
        None,
        crate::motion_photo_export::PresentationTimestampSource::Unknown,
    ));
    json!({
        "paired": true,
        "stillPath": still_path,
        "moviePath": movie_path,
        "presentationTimestampUs": ts,
        "presentationTimestampSource": src.as_str(),
    })
}

/// Export a verified Apple Live Photo pair as a single Google Motion Photo
/// (`target`: `"google-heic"` or `"google-jpeg"`).
///
/// For `"google-jpeg"`, combines Task A's dual-layer ISO HDR JPEG export
/// (preserving Exif, ICC and exact ISO gain-map metadata) with Task B's
/// Motion Photo XMP and trailing video publication.
pub fn export_google_motion_photo(
    still_path: &str,
    movie_path: &str,
    output_path: &str,
    target: &str,
) -> Value {
    export_google_motion_photo_with_quality(
        still_path,
        movie_path,
        output_path,
        target,
        crate::jpeg_export::JPEG_QUALITY,
    )
}

pub fn export_google_motion_photo_with_quality(
    still_path: &str,
    movie_path: &str,
    output_path: &str,
    target: &str,
    jpeg_quality: u8,
) -> Value {
    let parsed_target = match target {
        "google-heic" => crate::motion_photo_export::GoogleMotionPhotoTarget::Heic,
        "google-jpeg" => crate::motion_photo_export::GoogleMotionPhotoTarget::Jpeg,
        other => {
            return json!({
                "success": false,
                "errorMessage": format!("unknown Google Motion Photo target: {other}"),
            })
        }
    };
    if parsed_target == crate::motion_photo_export::GoogleMotionPhotoTarget::Jpeg
        && !(1..=100).contains(&jpeg_quality)
    {
        return json!({
            "success": false,
            "errorMessage": format!("jpegQuality must be in 1..=100, got {jpeg_quality}"),
        });
    }
    let still = std::path::Path::new(still_path);
    let movie = std::path::Path::new(movie_path);
    let out = std::path::Path::new(output_path);

    let result = match parsed_target {
        crate::motion_photo_export::GoogleMotionPhotoTarget::Heic => (|| {
            let still_bytes = std::fs::read(still)
                .map_err(|e| format!("failed to read {}: {e}", still.display()))?;
            let video_bytes = std::fs::read(movie)
                .map_err(|e| format!("failed to read {}: {e}", movie.display()))?;
            let _pair = crate::motion_photo_export::verify_apple_pair(&still_bytes, &video_bytes)?;
            // A previous google-heic export already carries motion XMP and an
            // `mpvd` box. Drop the old video before the ISO upgrade so remux
            // cannot leave a motion declaration without its `mpvd`.
            let still_bytes = crate::motion_photo_export::unpack_google_heic_still(&still_bytes)?;
            // Standard ISO 21496-1 HDR HEICs (such as iPhone Live Photos)
            // carry monochrome gain maps and lack OPPO's Exif routing flag, so
            // ColorOS ignores their gain map when packaged as `google-heic`.
            // Upgrade only the gain map + tmap + Exif UserComment in memory
            // (primary tiles and Apple ContentIdentifier stay lossless) so the
            // resulting Motion Photo lights up ProXDR on OPPO/OnePlus while
            // staying valid ISO 21496-1 HDR on Apple/Google platforms.
            let prepared_still = if matches!(
                crate::iso_source::classify(&still_bytes),
                crate::iso_source::IsoSource::Hdr(_)
            ) && !crate::isobmff_write::iso_heic_is_oppo_ready(&still_bytes)
            {
                crate::isobmff_write::write_iso_oppo_compat_bytes(
                    &still_bytes,
                    crate::exif::OppoCompat::On,
                )
                .map_err(|e| format!("ISO HDR Motion Photo OPPO upgrade: {e}"))?
                .0
            } else {
                still_bytes
            };
            crate::motion_photo_export::export_apple_pair_bytes_to(
                still,
                movie,
                out,
                &prepared_still,
                &video_bytes,
                parsed_target,
                None,
            )
        })(),
        crate::motion_photo_export::GoogleMotionPhotoTarget::Jpeg => (|| {
            let still_bytes = std::fs::read(still)
                .map_err(|e| format!("failed to read {}: {e}", still.display()))?;
            let video_bytes = std::fs::read(movie)
                .map_err(|e| format!("failed to read {}: {e}", movie.display()))?;
            let _pair = crate::motion_photo_export::verify_apple_pair(&still_bytes, &video_bytes)?;
            let prepared_export =
                crate::jpeg_export::export_static_hdr_jpeg_from_heif_with_xmp_and_quality(
                    &still_bytes,
                    jpeg_quality,
                    |gain_len| {
                        let xmp = crate::motion_photo_export::google_jpeg_motion_xmp_for_video(
                            &video_bytes,
                            Some(gain_len as u64),
                        )?;
                        Ok(Some(xmp.xmp))
                    },
                )?;
            let prepared = crate::motion_photo_export::PreparedJpegInput {
                bytes: &prepared_export.bytes,
                video_offset: prepared_export.gain_map_range.end,
            };
            crate::motion_photo_export::export_apple_pair_files_to(
                still,
                movie,
                out,
                parsed_target,
                Some(prepared),
            )
        })(),
    };

    match result {
        Ok(exported) => json!({
            "success": true,
            "outputPath": exported.output_path.to_string_lossy(),
            "container": exported.container,
            "lossy": parsed_target == crate::motion_photo_export::GoogleMotionPhotoTarget::Jpeg,
            "jpegQuality": if parsed_target == crate::motion_photo_export::GoogleMotionPhotoTarget::Jpeg { Some(jpeg_quality) } else { None },
            "videoMime": exported.video_mime,
            "videoStart": exported.video_range.start,
            "videoEnd": exported.video_range.end,
            "presentationTimestampUs": exported.presentation_timestamp_us,
            "presentationTimestampSource": exported.presentation_timestamp_source.as_str(),
        }),
        Err(error) => json!({
            "success": false,
            "errorMessage": error,
        }),
    }
}

/// Pair an already-converted Apple Live Photo still at `still_path` with its
/// original companion video at `source_movie_path`, attaching Apple
/// Photographic Styles companion movie tracks when `still_path` carries Styles
/// and `source_movie_path` does not yet have them, then publishing either as a
/// `<stem>.pvt` bundle (`bundle == true`) or sibling `.heic` + `.mov`.
pub fn pair_apple_live_movie(still_path: &str, source_movie_path: &str, bundle: bool) -> Value {
    let still_p = std::path::Path::new(still_path);
    let src_mov_p = std::path::Path::new(source_movie_path);
    let result = (|| -> Result<Value, String> {
        let still_bytes = std::fs::read(still_p)
            .map_err(|e| format!("failed to read converted still {}: {e}", still_p.display()))?;
        let movie_bytes = std::fs::read(src_mov_p)
            .map_err(|e| format!("failed to read source MOV {}: {e}", src_mov_p.display()))?;
        if !crate::live_photo::existing_pair_is_valid(&still_bytes, &movie_bytes) {
            return Err(
                "converted still and source MOV do not share a valid Apple ContentIdentifier"
                    .into(),
            );
        }
        let styled = if crate::live_photo_styles::still_has_styles(&still_bytes) {
            crate::live_photo_styles::complete_style_tracks(
                &movie_bytes,
                &still_bytes,
                crate::live_photo_styles::MovieStyleLevel::from_env(),
            )?
        } else {
            None
        };
        let movie_styles_attached = styled.is_some();
        let final_movie = styled.unwrap_or(movie_bytes);
        if !crate::live_photo::existing_pair_is_valid(&still_bytes, &final_movie) {
            return Err("styled MOV lost Apple Live Photo ContentIdentifier pairing".into());
        }
        if bundle {
            let bundle_path = still_p.with_extension("pvt");
            let temp_mov = TempStageFile::for_output(
                still_p.with_extension("mov").to_string_lossy().as_ref(),
            )?;
            std::fs::write(&temp_mov.0, &final_movie)
                .map_err(|e| format!("failed to stage MOV: {e}"))?;
            let paths = crate::live_photo_bundle::write_bundle(still_p, &temp_mov.0, &bundle_path)?;
            let _ = std::fs::remove_file(still_p);
            Ok(json!({
                "success": true,
                "bundlePath": paths.bundle.to_string_lossy(),
                "stillPath": paths.still.to_string_lossy(),
                "videoPath": paths.movie.to_string_lossy(),
                "movieStylesAttached": movie_styles_attached,
            }))
        } else {
            let out_mov = still_p.with_extension("mov");
            let same_mov = std::fs::canonicalize(src_mov_p)
                .ok()
                .zip(std::fs::canonicalize(&out_mov).ok())
                .is_some_and(|(a, b)| a == b)
                || src_mov_p == out_mov;
            if same_mov {
                return Err("paired MOV output must not overwrite the original MOV".into());
            }
            crate::live_photo_publish::publish_replacing_file(&out_mov, &final_movie)
                .map_err(|e| e.to_string())?;
            Ok(json!({
                "success": true,
                "stillPath": still_p.to_string_lossy(),
                "videoPath": out_mov.to_string_lossy(),
                "movieStylesAttached": movie_styles_attached,
            }))
        }
    })();
    match result {
        Ok(v) => v,
        Err(e) => json!({ "success": false, "errorMessage": e }),
    }
}

/// Pre-conversion plan for one input: classification, Huawei admission,
/// Motion Photo flag, and the output file name. Read-only.
pub fn plan_output(input: &str, config_json: &str) -> Value {
    let value = match config_value(config_json) {
        Ok(value) => value,
        Err(e) => return json!({ "success": false, "errorMessage": e }),
    };
    let cfg = match config_from_value(&value) {
        Ok(c) => c,
        Err(e) => return json!({ "success": false, "errorMessage": e }),
    };
    cfg.heif_decoder
        .scoped(|| plan_with_config(input, value, cfg))
}

fn plan_with_config(input: &str, value: Value, cfg: PipelineConfig) -> Value {
    let data = match std::fs::read(input) {
        Ok(d) => d,
        Err(e) => {
            return json!({ "success": false, "errorMessage": format!("cannot read input: {e}") })
        }
    };
    if let Some(request) = &cfg.android_motion {
        return request.plan(input, &data);
    }
    let classification = crate::categorize::classify_bytes(&data);
    // Option probes reuse the source graph and vendor gain map. The JPEG
    // input restriction does not need a vendor probe for a single request.
    let source = crate::iso_source::classify(&data);
    let vendor = std::cell::LazyCell::new(|| crate::extract_lhdr_or_uhdr_from_bytes(&data));
    // A plain HEIC or PNG can acquire a neutral base for Apple Styles.
    // JPEG parsing already handles ordinary SDR and rejects broken HDR data.
    let styles_source = std::cell::LazyCell::new(|| crate::sdr_source::probe_styles_input(&data));
    // `refusal_kind` tells a front-end whether a refused plan is a damaged
    // file ("unusable") or a request the file cannot serve ("request").
    let evaluate = |cfg: &PipelineConfig| {
        if let Some(conflict) = cfg.jpeg_conflict_reason() {
            let kind = match &source {
                crate::iso_source::IsoSource::Hdr(_)
                | crate::iso_source::IsoSource::Unusable(_) => Some("iso".to_string()),
                crate::iso_source::IsoSource::Other => vendor.as_ref().ok().map(|e| e.mode.clone()),
            };
            (
                kind,
                None,
                false,
                Some(conflict.to_string()),
                Some("request"),
            )
        } else if cfg.output_container == OutputContainer::Jpeg && data.starts_with(&[0xff, 0xd8]) {
            // Existing dual-layer JPEGs may still satisfy the request below.
            // The exporter takes HEIC input and cannot re-encode a JPEG source.
            let hdr = match crate::uhdr_jpeg::parse_with_kind(&data) {
                Ok(Some((_, crate::uhdr_jpeg::GainMapKind::Identity))) => None,
                Ok(Some(_)) => Some("uhdr".to_string()),
                _ => None,
            };
            (
                hdr,
                None,
                false,
                Some(crate::jpeg_export_heif::JPEG_INPUT_REFUSAL.to_string()),
                Some("request"),
            )
        } else {
            match &source {
                // A standard ISO HDR HEIC goes by the same admission and the same
                // request rules as the conversion entry, so what the plan accepts is
                // exactly what a run does with it.
                crate::iso_source::IsoSource::Hdr(ref meta) => {
                    if cfg.output_container == OutputContainer::Jpeg {
                        let refused = crate::isobmff::primary_tone_map(meta).and_then(
                            |(tmap_id, gain_id)| {
                                crate::jpeg_export_heif::iso_gain_metadata(
                                    &data, meta, tmap_id, gain_id,
                                )
                                .and_then(|(iso, _)| {
                                    crate::jpeg_export::validate_gain_color_space(&iso)
                                })
                                .err()
                            },
                        );
                        (
                            Some("iso".to_string()),
                            Some("iso".to_string()),
                            refused.is_none(),
                            refused,
                            Some("request"),
                        )
                    } else {
                        let already_styled = crate::photographic_styles_item(meta).is_some();
                        let config = cfg.base_config(already_styled);
                        let styles = config.apple_photographic_styles;
                        let action = crate::iso_source::action(
                            meta,
                            styles != 0,
                            styles >= 2,
                            config.apple_portrait != 0,
                            crate::exif::OppoCompat::from_u8(config.oppo_compat),
                        );
                        let mut refused = match action {
                            Ok(crate::iso_source::IsoAction::OppoCompat) => {
                                crate::iso_source::oppo_compat_probe(
                                    &data,
                                    meta,
                                    crate::exif::OppoCompat::from_u8(config.oppo_compat),
                                )
                                .err()
                            }
                            Ok(_) => None,
                            Err(reason) => Some(reason.to_string()),
                        };
                        // Plan 0.5.0联调： a Styles request the MakerNote merge cannot
                        // serve (e.g. IMG_0015's unknown out-of-line UNDEFINED payload
                        // with no room to grow the directory) must be refused at plan
                        // time with the same reason execution would give — not planned
                        // convertible and failed mid-conversion.
                        if refused.is_none() && cfg.wants_styles() {
                            // Shared "new thumbnail needed?" judgement (acceptance
                            // 0.5.0-C/D返修）: a file that already carries Styles reuses
                            // its existing linear thumbnail on upgrade, so no gain
                            // decode is needed — skip the gain probe (a 4:4:4-coded
                            // gain map must not block a Styles 2→3 upgrade) but keep
                            // the linkage and MakerNote checks execution will run.
                            // A fresh Styles request mirrors execution order
                            // (preserved-HDR path decodes the gain map before
                            // scaffolding): statically unsupported gain layouts refuse.
                            if already_styled {
                                if let Err(e) = crate::verify_styles_linkage(&data, meta) {
                                    refused = Some(e);
                                } else if let Err(e) =
                                    crate::styles_scaffold::maker_note_merge_probe(&data, true)
                                {
                                    refused = Some(e);
                                } else if cfg.portable().is_some() {
                                    use crate::texture_styles::ExistingStyles3State;
                                    refused =
                                        match crate::texture_styles::inspect_existing_styles3_state(
                                            &data,
                                        ) {
                                            Err(e)
                                            | Ok(ExistingStyles3State::InvalidPartial(e)) => {
                                                Some(e)
                                            }
                                            Ok(ExistingStyles3State::CompleteNonPlaceholder) => {
                                                crate::verify_style_state(
                                                    &data,
                                                    3,
                                                    StylesCheck::PortableRedo,
                                                )
                                                .err()
                                            }
                                            Ok(_) => None,
                                        };
                                }
                            } else if let Err(e) =
                                crate::linear_thumbnail::iso_gain_map_probe(&data, meta)
                            {
                                refused = Some(e);
                            } else if let Err(e) =
                                crate::styles_scaffold::maker_note_merge_probe(&data, false)
                            {
                                refused = Some(e);
                            }
                        }
                        (
                            Some("iso".to_string()),
                            refused.is_none().then(|| "iso".to_string()),
                            refused.is_none(),
                            refused,
                            Some("request"),
                        )
                    }
                }
                crate::iso_source::IsoSource::Unusable(reason) => (
                    Some("iso".to_string()),
                    None,
                    false,
                    Some(reason.clone()),
                    Some("unusable"),
                ),
                crate::iso_source::IsoSource::Other => match vendor.as_ref() {
                    Ok(extracted) => {
                        let fam = if extracted.mode == "uhdr"
                            || extracted
                                .meta_floats
                                .first()
                                .map(|v| *v >= 3.0)
                                .unwrap_or(false)
                        {
                            "x7"
                        } else {
                            "x6"
                        };
                        let refusal = if cfg.wants_portrait() {
                            crate::portrait_depth::oppo_portrait_rejection(
                                &data,
                                &crate::container::tail_entry_names(&data),
                            )
                        } else {
                            None
                        };
                        (
                            Some(extracted.mode.clone()),
                            Some(fam.to_string()),
                            refusal.is_none(),
                            refusal.map(|reason| reason.message.to_string()),
                            None,
                        )
                    }
                    Err(_)
                        if cfg.wants_styles()
                            && !cfg.wants_portrait()
                            && !data.starts_with(&[0xff, 0xd8]) =>
                    {
                        (
                            None,
                            None,
                            styles_source.is_ok(),
                            styles_source.as_ref().err().cloned(),
                            None,
                        )
                    }
                    Err(e) => (
                        None,
                        None,
                        false,
                        Some(e.clone()),
                        if cfg.output_container == OutputContainer::Jpeg {
                            Some("request")
                        } else {
                            None
                        },
                    ),
                },
            }
        }
    };
    let evaluate = |cfg: &PipelineConfig| {
        let result = evaluate(cfg);
        if result.2 {
            if let Some(options) = cfg.portable() {
                if let Err(e) = options.probe() {
                    return (result.0, result.1, false, Some(e), Some("request"));
                }
            }
        }
        result
    };
    let (hdr_kind, family, convertible, convert_error, refusal_kind) = evaluate(&cfg);
    let is_heic = {
        let lower = input.to_ascii_lowercase();
        lower.ends_with(".heic") || lower.ends_with(".heif")
    };
    let huawei = if is_heic {
        let report = crate::huawei_heic::inspect_bytes(&data);
        let portrait_ready = report
            .portrait
            .as_ref()
            .is_some_and(|p| p.safe_to_transform);
        if report.is_huawei_hdr || portrait_ready {
            Some(
                json!({ "isHdr": report.is_huawei_hdr, "hasXtstyle": report.has_xtstyle, "portraitReady": portrait_ready }),
            )
        } else {
            None
        }
    } else {
        None
    };
    let huawei_hdr = huawei
        .as_ref()
        .and_then(|h| h["isHdr"].as_bool())
        .unwrap_or(false);
    let portrait_ready = huawei
        .as_ref()
        .and_then(|h| h["portraitReady"].as_bool())
        .unwrap_or(false);
    let motion = crate::motion_photo::parse_motion_photo(&data)
        .ok()
        .flatten()
        .is_some();
    // Same rule as Dart `HuaweiPhotoPolicy.admission` / Swift `HuaweiPhotoPolicy`.
    let policy = |cfg: &PipelineConfig| {
        let admitted = !huawei_hdr
            || portrait_ready
            || cfg.styles
            || cfg.styles3
            || motion
            || cfg.output_container == OutputContainer::Jpeg;
        (!admitted).then_some("华为 HDR 原生兼容 Apple 照片，无需转换")
    };
    let policy_reason = policy(&cfg);
    let admitted = policy_reason.is_none();

    let capture_folder = classification.mode.map(|m| m.folder_name());
    let output_mode_folder = if cfg.output_container == OutputContainer::Jpeg {
        "HDR JPEG"
    } else if cfg.apple_output {
        "Apple 标准"
    } else {
        "OPPO 兼容"
    };
    let stem = file_stem(input);
    let mut plan = json!({
        "success": true,
        "inputName": file_name(input),
        "convertible": convertible,
        "convertError": convert_error,
        "refusalKind": if convertible { None } else { refusal_kind },
        "classification": {
            "modeKey": classification.mode.map(|m| m.key()),
            "folderName": capture_folder,
            "status": classification.status.as_str(),
            "hdrKind": hdr_kind,
            "family": family,
        },
        "huawei": huawei,
        "isMotionPhoto": motion,
        "requestSatisfied": request_already_satisfied(&data, &cfg),
        "policy": { "admitted": admitted, "reason": policy_reason },
        "output": {
            "fileName": format!("{stem}{}.{}", cfg.file_name_suffix, cfg.output_container.extension()),
            "container": cfg.output_container.as_str(),
            "lossy": cfg.output_container == OutputContainer::Jpeg,
            // Dart groups by capture mode, Swift by output mode; both folders
            // are offered so each front-end keeps its layout.
            "captureModeFolder": if cfg.categorize_output_by_mode { capture_folder } else { None },
            "outputModeFolder": if cfg.categorize_output_by_mode { Some(output_mode_folder) } else { None },
        },
    });
    if value["includeAdmissionOptions"] == true {
        let reason = |request: PipelineConfig| {
            policy(&request).map(str::to_owned).or_else(|| {
                if request == cfg {
                    convert_error.clone()
                } else {
                    evaluate(&request).3
                }
            })
        };
        let apple = PipelineConfig {
            apple_output: true,
            ..Default::default()
        };
        plan["admissionOptions"] = json!({
            "oppo": reason(PipelineConfig::default()),
            "apple": reason(apple.clone()),
            "styles2": reason(PipelineConfig { styles: true, ..apple.clone() }),
            "styles3": reason(PipelineConfig { styles3: true, inference_backend: cfg.inference_backend.clone(), ..apple.clone() }),
            "portrait": reason(PipelineConfig { portrait: true, ..apple.clone() }),
            "jpeg": reason(PipelineConfig { output_container: OutputContainer::Jpeg, ..apple }),
        });
    }
    plan
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gain_map_sampling_is_opt_in_for_apple_heic() {
        for (mode, format, enabled, expected) in [
            ("apple", "heic", false, 0),
            ("apple", "heic", true, crate::GAIN_MAP_444),
            ("oppo", "heic", true, 0),
            ("apple", "jpeg", true, 0),
        ] {
            let config = parse_config(
                &json!({"outputMode":mode,"outputContainer":format,"gainMap444":enabled})
                    .to_string(),
            )
            .unwrap();
            assert_eq!(config.convert_config().strict_tmap, expected);
        }
    }

    #[test]
    fn decoder_choice_is_per_request() {
        use crate::heif_decode::Decoder;
        let report = crate::codec_capabilities::report();
        let default = report["defaultHeifDecoder"].as_str().unwrap();
        assert_eq!(
            default,
            if report["libheif"]["hevcDecoderAvailable"] == true {
                "libheif"
            } else {
                "rust"
            }
        );
        assert_eq!(
            parse_config("{}").unwrap().heif_decoder,
            Decoder::parse(default).unwrap()
        );
        assert_eq!(
            parse_config(r#"{"heifDecoder":"rust"}"#)
                .unwrap()
                .heif_decoder,
            Decoder::Rust
        );
        assert!(parse_config(r#"{"heifDecoder":"unknown"}"#).is_err());
        let native = parse_config(r#"{"heifDecoder":"libheif"}"#);
        #[cfg(not(feature = "libheif-decoder"))]
        assert!(native.is_err());
        #[cfg(feature = "libheif-decoder")]
        {
            native.unwrap().heif_decoder.scoped(|| {
                assert!(crate::heif_decode::native());
                Decoder::Rust.scoped(|| assert!(!crate::heif_decode::native()));
                assert!(crate::heif_decode::native());
            });
            assert!(!crate::heif_decode::native());
        }
    }

    #[test]
    fn config_defaults_and_apple_gating() {
        let d = parse_config("").unwrap();
        assert_eq!(d, PipelineConfig::default());
        let b = d.convert_config();
        assert_eq!(
            (
                b.oppo_compat,
                b.oppo_camera_tail,
                b.apple_photographic_styles,
                b.apple_portrait
            ),
            (2, 255, 0, 0)
        );

        let a = parse_config(r#"{"outputMode":"apple","applePhotographicStyles3":true,"applePortrait":true,"oppoCompatibility":"tail"}"#).unwrap();
        let b = a.convert_config();
        assert_eq!(
            (
                b.oppo_compat,
                b.oppo_camera_tail,
                b.apple_photographic_styles,
                b.apple_portrait
            ),
            (0, 0, 2, 1)
        );
        assert!(a.wants_styles() && a.wants_styles3() && a.wants_portrait());

        let o = parse_config(r#"{"outputMode":"oppo","applePhotographicStyles":true,"oppoCompatibility":"isoGraph","oppoCameraTail":"preserveNoHdr","strictTmap":true}"#).unwrap();
        let b = o.convert_config();
        assert_eq!(
            (
                b.oppo_compat,
                b.oppo_camera_tail,
                b.strict_tmap,
                b.apple_photographic_styles
            ),
            (6, 9, 0, 0)
        );
        assert!(!o.wants_styles());

        assert!(parse_config(r#"{"outputMode":"both"}"#).is_err());
        assert!(parse_config(r#"{"outputContainer":"png"}"#).is_err());
        assert!(parse_config(r#"{"oppoCompatibility":"maybe"}"#).is_err());
        assert!(parse_config("not json").is_err());

        let jpg = parse_config(r#"{"outputContainer":"jpeg"}"#).unwrap();
        assert_eq!(jpg.output_container, OutputContainer::Jpeg);
        assert_eq!(jpg.jpeg_quality, 95);
        assert!(jpg.jpeg_conflict_reason().is_none());

        let jpg_q = parse_config(r#"{"outputContainer":"jpeg","jpegQuality":82}"#).unwrap();
        assert_eq!(jpg_q.jpeg_quality, 82);
        assert!(parse_config(r#"{"outputContainer":"jpeg","jpegQuality":0}"#).is_err());
        assert!(parse_config(r#"{"outputContainer":"jpeg","jpegQuality":101}"#).is_err());

        let jpg_styles =
            parse_config(r#"{"outputContainer":"jpeg","applePhotographicStyles":true}"#).unwrap();
        assert!(jpg_styles.jpeg_conflict_reason().is_some());

        let jpg_tail =
            parse_config(r#"{"outputContainer":"jpeg","oppoCameraTail":"preserve"}"#).unwrap();
        assert!(jpg_tail.jpeg_conflict_reason().is_some());
    }

    #[test]
    fn plan_jpeg_container_sets_jpg_extension_and_refuses_conflicts() {
        let dir = std::env::temp_dir().join(format!("xdremux-plan-jpg-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("sample.heic");
        std::fs::write(&path, vec![0u8; 4096]).unwrap();
        let plan = plan_output(
            path.to_str().unwrap(),
            r#"{"outputContainer":"jpeg","applePhotographicStyles":true,"fileNameSuffix":"_hdr"}"#,
        );
        assert_eq!(plan["success"], true);
        assert_eq!(plan["convertible"], false);
        assert_eq!(plan["refusalKind"], "request");
        assert_eq!(plan["output"]["fileName"], "sample_hdr.jpg");
        assert_eq!(plan["output"]["container"], "jpeg");
        assert_eq!(plan["output"]["lossy"], true);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn grain_seed_matches_dart() {
        assert_eq!(grain_seed("IMG0001.heic"), 1_130_307_681);
        assert_eq!(grain_seed(""), 0);
    }

    #[test]
    fn plan_and_pipeline_reject_missing_input() {
        let plan = plan_output("/nonexistent/x.heic", "{}");
        assert_eq!(plan["success"], false);
        let report = run_pipeline(
            "/nonexistent/x.heic",
            "/tmp/xdremux-pipeline-none.heic",
            "{}",
            0,
        );
        assert_eq!(report["success"], false);
        assert_eq!(report["stage"], "convert");
        assert_eq!(report["cancelled"], false);
    }

    #[test]
    fn plan_on_garbage_is_not_convertible() {
        let dir = std::env::temp_dir().join(format!("xdremux-plan-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("garbage.heic");
        std::fs::write(&path, vec![0u8; 4096]).unwrap();
        let plan = plan_output(
            path.to_str().unwrap(),
            r#"{"fileNameSuffix":"_hdr","categorizeOutputByMode":true,"outputMode":"apple"}"#,
        );
        assert_eq!(plan["success"], true);
        assert_eq!(plan["convertible"], false);
        // Not a standard HDR file, so a front-end keeps its own admission.
        assert!(plan["refusalKind"].is_null());
        assert_eq!(plan["policy"]["admitted"], true);
        assert_eq!(plan["output"]["fileName"], "garbage_hdr.heic");
        assert_eq!(plan["output"]["outputModeFolder"], "Apple 标准");
        assert!(plan["output"]["captureModeFolder"].is_null());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Opt-in: `XDREMUX_SAMPLE_DIR` with ProXDR HEICs → plan, then the full
    /// Apple + Styles 3 pipeline verifies its own output.
    #[test]
    fn local_samples_pipeline() {
        let Ok(dir) = std::env::var("XDREMUX_SAMPLE_DIR") else {
            return;
        };
        let Some(sample) = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .map(|e| e.path())
            .find(|p| {
                p.extension()
                    .and_then(|e| e.to_str())
                    .map(|e| e.eq_ignore_ascii_case("heic"))
                    .unwrap_or(false)
            })
        else {
            return;
        };
        let input = sample.to_str().unwrap();
        let plan = plan_output(input, "{}");
        assert_eq!(plan["success"], true, "{plan}");
        assert_eq!(plan["convertible"], true, "{plan}");
        assert!(plan["huawei"].is_null());
        assert_eq!(plan["policy"]["admitted"], true);

        let out_dir = std::env::temp_dir().join(format!("xdremux-pipeline-{}", std::process::id()));
        std::fs::create_dir_all(&out_dir).unwrap();
        let output = out_dir.join("styles3_iso.heic");
        let report = run_pipeline(
            input,
            output.to_str().unwrap(),
            r#"{"outputMode":"apple","applePhotographicStyles":true,"applePhotographicStyles3":true}"#,
            0,
        );
        assert_eq!(report["success"], true, "{report}");
        assert_eq!(report["styles3Applied"], true);
        assert_eq!(report["verified"], json!(["iso", "styles"]));
        let bytes = std::fs::read(&output).unwrap();
        assert!(crate::verify_photographic_styles(&bytes));
        let _ = std::fs::remove_dir_all(&out_dir);
    }
    #[test]
    fn portable_requires_explicit_styles3_and_cannot_replace_the_source() {
        assert!(parse_config(r#"{"inferenceBackend":"unknown"}"#).is_err());
        let dir = std::env::temp_dir().join(format!("xdremux-ps3-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let src = dir.join("source.heic");
        let dst = dir.join("result.heic");
        std::fs::write(&src, b"SOURCE").unwrap();
        std::fs::write(&dst, b"KEEP").unwrap();
        let mut request =
            json!({"outputMode":"apple", "inferenceBackend":"portable", "modelsDir":dir});
        assert!(config_from_value(&request).unwrap().portable().is_none());
        request["applePhotographicStyles3"] = json!(true);
        let cfg = config_from_value(&request).unwrap();
        assert_eq!(cfg.base_config(true).apple_photographic_styles, 0);
        assert_eq!(cfg.base_config(false).apple_photographic_styles, 2);
        let convert = |output: &std::path::Path, handle| {
            run_pipeline(
                src.to_str().unwrap(),
                output.to_str().unwrap(),
                &request.to_string(),
                handle,
            )
        };
        assert_eq!(convert(&src, 0)["stage"], "config");
        assert_eq!(std::fs::read(&src).unwrap(), b"SOURCE");
        assert!(convert(&dst, 0)["errorMessage"]
            .as_str()
            .unwrap()
            .contains("models.json"));
        let handle = crate::progress::begin_progress();
        crate::progress::cancel(handle);
        assert_eq!(convert(&dst, handle)["cancelled"], true);
        assert_eq!(std::fs::read(&dst).unwrap(), b"KEEP");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    #[ignore = "requires local ISO stills, Portable models and ONNX Runtime"]
    fn portable_pipeline_first_upgrade_and_redo() {
        let root =
            std::path::PathBuf::from(std::env::var_os("XDREMUX_PORTABLE_MEDIA_ROOT").unwrap());
        let models =
            std::path::PathBuf::from(std::env::var_os("XDREMUX_PORTABLE_MODELS_DIR").unwrap());
        let dir = std::env::temp_dir().join(format!("xdremux-ps3-real-{}", std::process::id()));
        let request = json!({"outputMode":"apple","applePhotographicStyles3":true,
                              "inferenceBackend":"portable","modelsDir":models})
        .to_string();
        let mut first_seed = Value::Null;
        for (src, expected, people) in [
            (
                root.join("samples/portraits-20260902/IMG_2929.HEIC"),
                "first",
                1,
            ),
            (
                root.join("test-media/sources/cast-study/cast1_琥珀/IMG_3754.HEIC"),
                "upgrade",
                1,
            ),
            (dir.join("first.heic"), "redo", 1),
            (
                root.join("test-media/sources/iphone-18-pro-live/IMG_3265/IMG_3265.HEIC"),
                "redo",
                2,
            ),
        ] {
            let path = src.to_str().unwrap();
            let plan = plan_output(path, &request);
            assert_eq!(plan["convertible"], true, "{plan}");
            assert_eq!(plan["requestSatisfied"], false);
            let dst = dir.join(format!("{expected}.heic"));
            let result = run_pipeline(path, dst.to_str().unwrap(), &request, 0);
            assert_eq!(result["success"], true, "{result}");
            assert_eq!(result["styles3Inference"], "portable");
            assert_eq!(result["styles3Mode"], expected);
            assert_eq!(result["styles3PeopleCount"], people);
            let written = std::fs::read(&dst).unwrap();
            let flags = crate::styles_scaffold::smart_style_flags_of_heic(&written)
                .unwrap()
                .unwrap();
            assert_eq!(
                flags
                    .iter()
                    .find(|(key, _)| key == "5")
                    .and_then(|(_, v)| v.as_number()),
                Some(1.0),
                "{path}"
            );
            if expected == "first" {
                first_seed = result["grainSeed"].clone();
            }
            if expected == "redo" && people == 1 {
                assert_eq!(result["grainSeed"], first_seed);
            }
        }
        std::fs::remove_dir_all(dir).unwrap();
    }
}
