//! XDRemux cross-platform conversion core.
//!
//! Exposes a small C FFI surface consumed by Flutter via `dart:ffi`.

#![recursion_limit = "256"]

pub mod apple_log;
pub mod categorize;
pub mod codec_capabilities;
pub mod container;
pub mod container_build;
pub mod dng_recognize;
pub mod edr;
pub mod exif;
mod ffi_guard;
pub mod gainmap;
mod hdr_look;
#[cfg(any(feature = "libheif-decoder", test))]
mod heif_decode;
mod heif_item_decode;
pub mod hevc;
pub mod huawei_heic;
pub mod iso21496;
mod iso_source;
pub mod iso_validate;
pub mod isobmff;
pub mod isobmff_write;
mod jpeg_color;
pub mod jpeg_decode;
pub mod jpeg_export;
mod jpeg_export_heif;
mod jpeg_gainmap_metadata;
pub mod linear_thumbnail;
pub mod live_photo;
pub mod live_photo_bundle;
mod live_photo_publish;
pub mod live_photo_styles;
mod model_report;
pub mod motion_photo;
pub mod motion_photo_export;
pub mod oppo_details;
pub mod photo_details;
pub mod pipeline;
pub mod preview;
pub mod progress;
pub mod sdr_source;
pub mod uhdr_jpeg;
pub mod xiaomi_details;

// Apple Photographic Styles writer (R3c). This is intentionally kept as a
// separate native Rust path until the Photos conformance surface is stable.
mod apple_note_payload;
pub mod apple_texture;
pub mod portable_texture;
pub mod semantic_mattes;
pub mod styles_attach;
pub mod styles_bplist;
mod styles_consts;
pub mod styles_fit;
mod styles_graft;
pub mod styles_native;
pub mod styles_scaffold;
pub mod texture_styles;

// R5 native Rust Portrait graph writer, ported from the conformance research
// implementation. It produces an Apple-editable depth graph from OPPO rear.depth.
mod portrait;
// Huawei portrait remux entry (see examples/huawei_portrait_remux.rs); the
// portrait module itself stays private.
pub use portrait::run_huawei_portrait;
mod portrait_consts;
mod portrait_depth;
mod portrait_graft;
mod portrait_scaffold;

// U3 portable ONNX path: manifest/registry, offline gate, ort session wrapper,
// and the YuNet face decoder + 478-point landmark input contract.
pub mod portable_infer;
pub mod portable_models;
pub mod portable_ort;
pub mod portable_preprocess;
pub mod portable_yunet;

pub use portable_models::{
    audit_profile, evaluate_portable_backend, load_and_verify_profile, parse_onnx_graph,
    ModelProfileSpec, ModelRoleSpec, ModelsManifest, OnnxContractReport, OnnxGraph,
    PortableBackendStatus, RoleVerificationSummary, ShapeDim, TensorInfo, TensorLayout,
    VerifiedModelFile, VerifiedProfile,
};
pub use portable_ort::{
    CancelToken, ModelOutput, PortableInferError, PortableRuntime, PortableSession, SessionReport,
};
pub use portable_yunet::{
    decode_yunet_faces, validate_landmark_478_contract, YunetFace, YunetOutput,
};

pub mod watermark_codec;

#[cfg(xdremux_hevc_x265)]
pub mod x265_ffi;

use std::ffi::{c_char, CStr, CString};
use std::ptr;

use container::OppoCameraTail;
use exif::OppoCompat;
use isobmff_write::PreparedOutput;

fn paths_refer_to_same_file(input: &str, output: &str) -> bool {
    if input == output {
        return true;
    }
    // Two existing paths: compare the files themselves, which also catches
    // a different spelling on a case-insensitive volume and hard links.
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if let (Ok(a), Ok(b)) = (std::fs::metadata(input), std::fs::metadata(output)) {
            return a.dev() == b.dev() && a.ino() == b.ino() && a.len() == b.len();
        }
    }
    match (std::fs::canonicalize(input), std::fs::canonicalize(output)) {
        (Ok(input), Ok(output)) => input == output,
        _ => false,
    }
}

/// Opaque result struct returned to Dart. Dart must call `xdremux_free_result`.
#[repr(C)]
pub struct ConversionResult {
    pub success: bool,
    pub mode: *mut c_char,
    pub family: *mut c_char,
    pub edr_scale: f64,
    pub gain_map_max: f64,
    pub error_message: *mut c_char,
}

/// Capture-mode result returned to Dart by `xdremux_classify`.
/// All string pointers are owned by Rust and must be released with
/// `xdremux_free_classification_result`.
#[repr(C)]
pub struct ClassificationResult {
    pub mode_key: *mut c_char,
    pub folder_name: *mut c_char,
    pub status: *mut c_char,
    pub raw_user_comment: *mut c_char,
    pub has_tag_flags: bool,
    pub tag_flags: u64,
    pub unknown_flags: u64,
    /// "lhdr" or "uhdr" (from the source container), or null if not a ProXDR file.
    pub hdr_kind: *mut c_char,
    /// "x6" or "x7" family, or null when unknown.
    pub family: *mut c_char,
}

/// Configuration for conversion.
///
/// Fields match the Swift `OppoCompatibility` enum:
/// - `oppo_compat`: 0=off, 1=auto, 2=on, 3=tail, 4=iso,
///   5=iso-no-local, 6=iso-graph
/// - `oppo_camera_tail`: 0=off through 9=preserve-no-hdr;
///   255 selects the compatibility-dependent default.
/// - `strict_tmap`: 0x80 requests 4:4:4 UHDR gain maps. Legacy 0/1 use 4:2:0.
/// - `apple_photographic_styles`: 1 generates the native Rust Styles 2 graph;
///   2 generates or upgrades Styles 2 to Photographic Styles 3.
#[repr(C)]
pub struct ConvertConfig {
    pub oppo_compat: u8,
    pub oppo_camera_tail: u8,
    pub strict_tmap: u8,
    pub apple_photographic_styles: u8,
    /// 1 generates the native Rust Apple Portrait graph.
    pub apple_portrait: u8,
}

const GAIN_MAP_444: u8 = 0x80;

// ---------------------------------------------------------------------------
// FFI: version
// ---------------------------------------------------------------------------

/// Returns an owned version string. Caller must free with `xdremux_free_string`.
#[no_mangle]
pub extern "C" fn xdremux_version() -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), xdremux_version_impl)
}

fn xdremux_version_impl() -> *mut c_char {
    match CString::new(env!("CARGO_PKG_VERSION")) {
        Ok(s) => s.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

/// JSON capability report; free with xdremux_free_string.
#[no_mangle]
pub extern "C" fn xdremux_codec_capabilities() -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        CString::new(codec_capabilities::report().to_string())
            .ok()
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    })
}

/// List profiles in models.json (NULL profile) or verify a named local profile.
/// Only verification opens ONNX Runtime. Free the JSON with xdremux_free_string.
#[no_mangle]
pub extern "C" fn xdremux_models_report(
    models_dir: *const c_char,
    profile: *const c_char,
    allow_research_models: bool,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        let result = (|| {
            let directory = if models_dir.is_null() {
                ""
            } else {
                unsafe { CStr::from_ptr(models_dir) }
                    .to_str()
                    .map_err(|_| "models_dir is not valid UTF-8")?
            };
            let profile = if profile.is_null() {
                None
            } else {
                Some(
                    unsafe { CStr::from_ptr(profile) }
                        .to_str()
                        .map_err(|_| "profile is not valid UTF-8")?,
                )
            };
            model_report::report(directory, profile, allow_research_models)
        })();
        let value = result.unwrap_or_else(
            |reason| serde_json::json!({ "success": false, "errorMessage": reason }),
        );
        CString::new(value.to_string())
            .ok()
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    })
}

/// Choose the HEVC encoder for calls that carry no per-conversion config
/// (Live Photo, writeback, the legacy convert entry points). `name` is one of
/// `hevcEncoders` from `xdremux_codec_capabilities`; NULL or "" restores the
/// build's default. Returns false, changing nothing, when this binary does
/// not have that encoder. `hevcEncoder` in the `xdremux_convert_pipeline`
/// config takes precedence for that conversion.
#[no_mangle]
pub extern "C" fn xdremux_set_hevc_encoder(name: *const c_char) -> bool {
    ffi_guard::catch_or(false, || {
        if name.is_null() {
            hevc::HevcBackend::set_process_choice(None);
            return true;
        }
        let Some(name) = ffi_guard::borrow_cstr(name) else {
            return false;
        };
        if name.is_empty() {
            hevc::HevcBackend::set_process_choice(None);
            return true;
        }
        match hevc::HevcBackend::from_name(name) {
            Some(backend) => {
                hevc::HevcBackend::set_process_choice(Some(backend));
                true
            }
            None => false,
        }
    })
}

/// Plan or publish one static HDR Look HEIC. Returns a JSON report. Existing
/// files are never replaced. A dry run does not write files or call the adapter.
#[no_mangle]
pub extern "C" fn xdremux_hdr_look(
    input: *const c_char,
    output: *const c_char,
    de_ltm: bool,
    hdr_upconvert: bool,
    dry_run: bool,
) -> *mut c_char {
    xdremux_hdr_look_with_progress(
        input,
        ptr::null(),
        output,
        de_ltm,
        hdr_upconvert,
        dry_run,
        0,
    )
}

/// Plan or publish one HDR Look still or Live Photo. A null movie selects a
/// still. With a paired MOV, output names the .heic (sibling .mov) or .pvt.
/// The caller owns the optional progress handle. No existing target is replaced.
#[no_mangle]
pub extern "C" fn xdremux_hdr_look_with_progress(
    input: *const c_char,
    movie: *const c_char,
    output: *const c_char,
    de_ltm: bool,
    hdr_upconvert: bool,
    dry_run: bool,
    handle: u32,
) -> *mut c_char {
    use std::path::Path;
    let report = ffi_guard::catch_or(ptr::null_mut(), || {
        progress::begin_progress_with(handle);
        let path = |value| {
            ffi_guard::borrow_cstr(value)
                .map(Path::new)
                .ok_or_else(|| "HDR Look requires UTF-8 input and output paths".to_string())
        };
        let result = (|| {
            let video = (!movie.is_null()).then(|| path(movie)).transpose()?;
            hdr_look::process(
                path(input)?,
                video,
                path(output)?,
                de_ltm,
                hdr_upconvert,
                dry_run,
            )
        })();
        let report = result.unwrap_or_else(|message| {
            serde_json::json!({"success": false, "status": "failed", "errorMessage": message})
        });
        ffi_string(Some(&report.to_string()))
    });
    if handle != 0 {
        progress::end_progress_thread_only();
    }
    report
}

/// Inspect a photo for Motion Photo structure. Returns a JSON report with
/// `isMotionPhoto` plus the resolved still/video byte ranges when present.
#[no_mangle]
pub extern "C" fn xdremux_motion_photo_inspect(path: *const c_char) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || xdremux_motion_photo_inspect_impl(path))
}

fn xdremux_motion_photo_inspect_impl(path: *const c_char) -> *mut c_char {
    let result = (|| -> Result<serde_json::Value, String> {
        if path.is_null() {
            return Err("path is missing".into());
        }
        let path = unsafe { CStr::from_ptr(path) }
            .to_str()
            .map_err(|_| "path is not valid UTF-8".to_string())?;
        let data = std::fs::read(path).map_err(|e| format!("cannot read photo: {e}"))?;
        match motion_photo::parse_motion_photo(&data)? {
            Some(asset) => Ok(asset.to_json_with_media(&data)),
            None => Ok(serde_json::json!({ "isMotionPhoto": false })),
        }
    })();
    let payload = match result {
        Ok(v) => v,
        Err(e) => serde_json::json!({ "isMotionPhoto": false, "errorMessage": e }),
    };
    match CString::new(payload.to_string()) {
        Ok(s) => s.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

/// Split a Motion Photo into its still image and video resources.
///
/// Writes `<stem>.still.<ext>`, `<stem>.video.mp4`, and for a distinct
/// primary stream also `<stem>.primary.mp4` (the high-quality stream) into `out_dir`.
/// Returns a JSON report with the written paths and asset metadata.
#[no_mangle]
pub extern "C" fn xdremux_motion_photo_split(
    path: *const c_char,
    out_dir: *const c_char,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        xdremux_motion_photo_split_impl(path, out_dir)
    })
}

fn xdremux_motion_photo_split_impl(path: *const c_char, out_dir: *const c_char) -> *mut c_char {
    let result = (|| -> Result<serde_json::Value, String> {
        if path.is_null() || out_dir.is_null() {
            return Err("path/out_dir is missing".into());
        }
        let path = unsafe { CStr::from_ptr(path) }
            .to_str()
            .map_err(|_| "path is not valid UTF-8".to_string())?;
        let out_dir = unsafe { CStr::from_ptr(out_dir) }
            .to_str()
            .map_err(|_| "out_dir is not valid UTF-8".to_string())?;
        let data = std::fs::read(path).map_err(|e| format!("cannot read photo: {e}"))?;
        let asset =
            motion_photo::parse_motion_photo(&data)?.ok_or("photo is not a Motion Photo")?;
        std::fs::create_dir_all(out_dir).map_err(|e| format!("create out_dir: {e}"))?;
        let stem = std::path::Path::new(path)
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("motion");
        let still_ext = {
            let mime = asset
                .items
                .first()
                .map(|it| it.mime.to_ascii_lowercase())
                .unwrap_or_default();
            if mime.contains("heic") || mime.contains("heif") {
                "heic"
            } else {
                "jpg"
            }
        };
        let write_range = |range: motion_photo::ByteRange, name: &str| -> Result<String, String> {
            let dest = format!("{out_dir}/{name}");
            std::fs::write(&dest, &data[range.start as usize..range.end as usize])
                .map_err(|e| format!("write {name}: {e}"))?;
            Ok(dest)
        };
        let still_path = write_range(asset.still_range, &format!("{stem}.still.{still_ext}"))?;
        let (video_range, primary) = motion_photo::split_video_ranges(&data, &asset);
        let video_path = write_range(video_range, &format!("{stem}.video.mp4"))?;
        let primary_path = if primary != video_range {
            Some(write_range(primary, &format!("{stem}.primary.mp4"))?)
        } else {
            None
        };
        let mut report = asset.to_json();
        report["videoStart"] = video_range.start.into();
        report["videoEnd"] = video_range.end.into();
        report["success"] = true.into();
        report["stillPath"] = still_path.into();
        report["videoPath"] = video_path.into();
        if let Some(p) = primary_path {
            report["primaryVideoPath"] = p.into();
        }
        Ok(report)
    })();
    let payload = match result {
        Ok(v) => v,
        Err(e) => serde_json::json!({ "success": false, "errorMessage": e }),
    };
    match CString::new(payload.to_string()) {
        Ok(s) => s.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

/// Write only the still range of a Motion Photo to a distinct output path.
/// This avoids carrying the appended video into a standalone HEIC export.
#[no_mangle]
pub extern "C" fn xdremux_motion_photo_extract_still(
    path: *const c_char,
    output_path: *const c_char,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        xdremux_motion_photo_extract_still_impl(path, output_path)
    })
}

fn xdremux_motion_photo_extract_still_impl(
    path: *const c_char,
    output_path: *const c_char,
) -> *mut c_char {
    let result = (|| -> Result<serde_json::Value, String> {
        if path.is_null() || output_path.is_null() {
            return Err("path/output_path is missing".into());
        }
        let path = unsafe { CStr::from_ptr(path) }
            .to_str()
            .map_err(|_| "path is not valid UTF-8".to_string())?;
        let output_path = unsafe { CStr::from_ptr(output_path) }
            .to_str()
            .map_err(|_| "output_path is not valid UTF-8".to_string())?;
        if path == output_path {
            return Err("input and output paths must differ".into());
        }
        let data = std::fs::read(path).map_err(|e| format!("cannot read photo: {e}"))?;
        let asset =
            motion_photo::parse_motion_photo(&data)?.ok_or("photo is not a Motion Photo")?;
        let still = &data[asset.still_range.start as usize..asset.still_range.end as usize];
        crate::live_photo_publish::publish_replacing_file(std::path::Path::new(output_path), still)
            .map_err(|e| format!("write still: {e}"))?;
        Ok(serde_json::json!({ "success": true, "stillBytes": still.len() }))
    })();
    let payload = match result {
        Ok(value) => value,
        Err(error) => serde_json::json!({ "success": false, "errorMessage": error }),
    };
    CString::new(payload.to_string()).map_or(ptr::null_mut(), CString::into_raw)
}

/// Compose an Apple Live Photo pair from a converted HEIC still and the
/// original Motion Photo source (its video range and OPPO LPEX metadata are
/// read from the source; the high-quality primary stream is used for
/// dual-stream files). Writes `<stem>.heic` and `<stem>.mov` into out_dir.
/// Returns a JSON report with the paths and the shared content identifier.
/// Files already at those paths are replaced, unless one of them is the
/// source or the still (then nothing is written). The composed pair is
/// checked in memory, written, and read back before success is reported; on
/// failure the files this call wrote are removed, replaced ones are restored,
/// and `errorMessage` says so. The source and still are never written.
#[no_mangle]
pub extern "C" fn xdremux_make_live_photo(
    source_path: *const c_char,
    still_path: *const c_char,
    out_dir: *const c_char,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        xdremux_make_live_photo_impl(source_path, still_path, out_dir)
    })
}

fn xdremux_make_live_photo_impl(
    source_path: *const c_char,
    still_path: *const c_char,
    out_dir: *const c_char,
) -> *mut c_char {
    let result = (|| -> Result<serde_json::Value, String> {
        if source_path.is_null() || still_path.is_null() || out_dir.is_null() {
            return Err("source/still/out_dir path is missing".into());
        }
        let source_path = unsafe { CStr::from_ptr(source_path) }
            .to_str()
            .map_err(|_| "source path is not valid UTF-8".to_string())?;
        let still_path = unsafe { CStr::from_ptr(still_path) }
            .to_str()
            .map_err(|_| "still path is not valid UTF-8".to_string())?;
        let out_dir = unsafe { CStr::from_ptr(out_dir) }
            .to_str()
            .map_err(|_| "out_dir is not valid UTF-8".to_string())?;
        let stem = std::path::Path::new(source_path)
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("livephoto");
        let still_out_path = format!("{out_dir}/{stem}.heic");
        let mov_path = format!("{out_dir}/{stem}.mov");
        // Create out_dir first: a path through a directory that does not
        // exist yet (`<dir>/new/..`) cannot be resolved, so the checks below
        // would not see that it leads back to the source.
        std::fs::create_dir_all(out_dir).map_err(|e| format!("create out_dir: {e}"))?;
        for output in [&still_out_path, &mov_path] {
            if paths_refer_to_same_file(source_path, output) {
                return Err("Live Photo output must not overwrite the source".into());
            }
            if paths_refer_to_same_file(still_path, output) {
                return Err("Live Photo output must not overwrite the converted still".into());
            }
        }
        let source = std::fs::read(source_path).map_err(|e| format!("cannot read source: {e}"))?;
        let still = std::fs::read(still_path).map_err(|e| format!("cannot read still: {e}"))?;
        let still = if let Ok(Some(still_asset)) = motion_photo::parse_motion_photo(&still) {
            let image = &still
                [still_asset.still_range.start as usize..still_asset.still_range.end as usize];
            if still_asset.source_kind == "androidHeifMotionPhotoV1" {
                motion_photo_export::rewrite_heif_motion_xmp(image, None)?.0
            } else {
                image.to_vec()
            }
        } else {
            still
        };
        let asset =
            motion_photo::parse_motion_photo(&source)?.ok_or("source is not a Motion Photo")?;
        let primary = motion_photo::primary_video_range(&source, &asset);
        let video_full = &source[primary.start as usize..primary.end as usize];
        // ColorOS Stream-1 payloads can carry an opaque vendor suffix after
        // the last complete BMFF box; strip it before remuxing.
        let clean_len = motion_photo::standalone_bmff_length(video_full)?;
        let video = &video_full[..clean_len];
        let (still_out, mov, content_id) = live_photo::make_live_photo(
            &still,
            video,
            asset.presentation_timestamp_us,
            asset.vendor_metadata.as_ref(),
        )?;
        // Only the composed pair is needed from here on.
        drop(still);
        drop(source);
        live_photo::publish_pair(
            &still_out,
            &mov,
            std::path::Path::new(&still_out_path),
            std::path::Path::new(&mov_path),
            true,
        )
        .map_err(String::from)?;
        Ok(serde_json::json!({
            "success": true,
            "stillPath": still_out_path,
            "videoPath": mov_path,
            "contentIdentifier": content_id,
        }))
    })();
    let payload = match result {
        Ok(v) => v,
        Err(e) => serde_json::json!({ "success": false, "errorMessage": e }),
    };
    match CString::new(payload.to_string()) {
        Ok(s) => s.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

/// Inspect detailed EXIF and HDR GainMap properties of a photo.
/// Returns a JSON string with shooting parameters (model, f-number, shutter, iso, etc.)
/// and HDR headroom. Free the returned pointer with `xdremux_free_string`.
#[no_mangle]
pub extern "C" fn xdremux_inspect_photo_details(path: *const c_char) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || xdremux_inspect_photo_details_impl(path))
}

fn xdremux_inspect_photo_details_impl(path: *const c_char) -> *mut c_char {
    let result = (|| -> Result<serde_json::Value, String> {
        if path.is_null() {
            return Err("path is missing".into());
        }
        let path_str = unsafe { CStr::from_ptr(path) }
            .to_str()
            .map_err(|_| "path is not valid UTF-8".to_string())?;
        let details = photo_details::inspect_photo_details(path_str)?;
        Ok(details.to_json())
    })();
    let payload = match result {
        Ok(v) => v,
        Err(e) => serde_json::json!({ "success": false, "errorMessage": e }),
    };
    match CString::new(payload.to_string()) {
        Ok(s) => s.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

/// EXPERIMENT (Live Photo style triggering): take a styled HEIC, replace the
/// styleMetadata/metadata uri item's payload with the bytes from
/// payload_path (a patched bplist) and optionally rename the item to the
/// Apple-native `metadata` name, writing the result to out_path.
#[no_mangle]
pub extern "C" fn xdremux_style_experiment(
    still_path: *const c_char,
    payload_path: *const c_char,
    out_path: *const c_char,
    rename_to_metadata: u8,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        xdremux_style_experiment_impl(still_path, payload_path, out_path, rename_to_metadata)
    })
}

fn xdremux_style_experiment_impl(
    still_path: *const c_char,
    payload_path: *const c_char,
    out_path: *const c_char,
    rename_to_metadata: u8,
) -> *mut c_char {
    let result = (|| -> Result<serde_json::Value, String> {
        let read = |p: *const c_char, what: &str| -> Result<String, String> {
            ffi_guard::read_cstr(p)
                .ok_or_else(|| format!("{what} path is missing or not valid UTF-8"))
        };
        let still_path = read(still_path, "still")?;
        let payload_path = read(payload_path, "payload")?;
        let out_path = read(out_path, "out")?;
        let data = std::fs::read(&still_path).map_err(|e| format!("cannot read still: {e}"))?;
        let new_payload =
            std::fs::read(&payload_path).map_err(|e| format!("cannot read payload: {e}"))?;
        let parsed = isobmff::parse_source_meta(&data).map_err(|e| format!("meta parse: {e}"))?;
        // The style item's infe item_type is "uri "; the distinguishing
        // item_name is styleMetadata (ours) or metadata (Apple native).
        let item_id = parsed
            .items
            .iter()
            .find(|it| {
                it.itype.starts_with("uri")
                    && (it.raw_infe.windows(13).any(|w| w == b"styleMetadata")
                        || it.raw_infe.windows(8).any(|w| w == b"metadata"))
            })
            .map(|it| it.item_id)
            .ok_or("no styleMetadata/metadata uri item")?;
        let mut out = data;
        let itype = if rename_to_metadata != 0 {
            Some("metadata")
        } else {
            None
        };
        isobmff_write::replace_item_payload(&mut out, item_id, itype, &new_payload)?;
        std::fs::write(&out_path, &out).map_err(|e| format!("write out: {e}"))?;
        Ok(serde_json::json!({
            "success": true,
            "outPath": out_path,
            "renamed": rename_to_metadata != 0,
            "payloadLen": new_payload.len(),
        }))
    })();
    let payload = match result {
        Ok(v) => v,
        Err(e) => serde_json::json!({ "success": false, "errorMessage": e }),
    };
    match CString::new(payload.to_string()) {
        Ok(s) => s.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

/// Validate that a still HEIC + MOV form a consistent Apple Live Photo pair
/// (their content identifiers match). Returns 1 when the pair is valid.
#[no_mangle]
pub extern "C" fn xdremux_live_photo_pair_valid(
    still_path: *const c_char,
    mov_path: *const c_char,
) -> u8 {
    ffi_guard::catch_or(0, || {
        xdremux_live_photo_pair_valid_impl(still_path, mov_path)
    })
}

fn xdremux_live_photo_pair_valid_impl(still_path: *const c_char, mov_path: *const c_char) -> u8 {
    let result = (|| -> Option<bool> {
        let still_path = ffi_guard::read_cstr(still_path)?;
        let mov_path = ffi_guard::read_cstr(mov_path)?;
        let still = std::fs::read(still_path).ok()?;
        let mov = std::fs::read(mov_path).ok()?;
        Some(live_photo::existing_pair_is_valid(&still, &mov))
    })();
    if result == Some(true) {
        1
    } else {
        0
    }
}

/// Copy a composed Live Photo pair (`still_path` + `mov_path`, e.g. from
/// `xdremux_make_live_photo` in a staging directory) to its final paths
/// `out_still_path` + `out_mov_path`. With `replace` = 1, files already there
/// are replaced. With 0, an existing file at either path makes the call fail;
/// when rollback completes leaving the destination untouched, `targetExists` is
/// `true` in the report so the caller can pick another name and retry (if
/// rollback is incomplete, `targetExists` is `false`). The pair is checked in
/// memory, written, and read back before success is reported; on failure the
/// outputs this call wrote are removed, replaced files are restored, and
/// `errorMessage` says so. The inputs are never written. Returns a JSON report
/// with the paths and the content identifier.
#[no_mangle]
pub extern "C" fn xdremux_publish_live_photo_pair(
    still_path: *const c_char,
    mov_path: *const c_char,
    out_still_path: *const c_char,
    out_mov_path: *const c_char,
    replace: u8,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        xdremux_publish_live_photo_pair_impl(
            still_path,
            mov_path,
            out_still_path,
            out_mov_path,
            replace,
        )
    })
}

fn xdremux_publish_live_photo_pair_impl(
    still_path: *const c_char,
    mov_path: *const c_char,
    out_still_path: *const c_char,
    out_mov_path: *const c_char,
    replace: u8,
) -> *mut c_char {
    let result = (|| -> Result<serde_json::Value, serde_json::Value> {
        let fail = |message: String| serde_json::json!({ "success": false, "errorMessage": message, "targetExists": false });
        if still_path.is_null()
            || mov_path.is_null()
            || out_still_path.is_null()
            || out_mov_path.is_null()
        {
            return Err(fail("still/mov/output path is missing".into()));
        }
        let read = |p: *const c_char, what: &str| -> Result<String, serde_json::Value> {
            ffi_guard::read_cstr(p)
                .ok_or_else(|| fail(format!("{what} path is missing or not valid UTF-8")))
        };
        let still_path = read(still_path, "still")?;
        let mov_path = read(mov_path, "mov")?;
        let out_still = read(out_still_path, "output still")?;
        let out_mov = read(out_mov_path, "output mov")?;
        for output in [&out_still, &out_mov] {
            if paths_refer_to_same_file(&still_path, output)
                || paths_refer_to_same_file(&mov_path, output)
            {
                return Err(fail(
                    "Live Photo output must not overwrite its input".into(),
                ));
            }
        }
        let still =
            std::fs::read(&still_path).map_err(|e| fail(format!("cannot read still: {e}")))?;
        let mov = std::fs::read(&mov_path).map_err(|e| fail(format!("cannot read movie: {e}")))?;
        live_photo::publish_pair(
            &still,
            &mov,
            std::path::Path::new(&out_still),
            std::path::Path::new(&out_mov),
            replace != 0,
        )
        .map_err(|e| {
            serde_json::json!({
                "success": false,
                "errorMessage": e.to_string(),
                "targetExists": e.target_exists(),
            })
        })?;
        Ok(serde_json::json!({
            "success": true,
            "stillPath": out_still,
            "videoPath": out_mov,
            "contentIdentifier": live_photo::read_still_content_identifier(&still),
        }))
    })();
    let payload = result.unwrap_or_else(|failure| failure);
    match CString::new(payload.to_string()) {
        Ok(s) => s.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

/// Package a composed still HEIC + MOV pair into an Apple Live Photo bundle
/// directory (`bundle_path`, must end with `.pvt`). The pair is verified
/// first and copied byte-for-byte; an existing bundle of the same name is
/// replaced. Success is reported only after the bundle in place was read back
/// and verified; on failure the new bundle is removed, a replaced one is
/// restored, and `errorMessage` says so. Returns a JSON report with the bundle
/// and inner file paths.
#[no_mangle]
pub extern "C" fn xdremux_make_live_photo_bundle(
    still_path: *const c_char,
    mov_path: *const c_char,
    bundle_path: *const c_char,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        xdremux_make_live_photo_bundle_impl(still_path, mov_path, bundle_path)
    })
}

fn xdremux_make_live_photo_bundle_impl(
    still_path: *const c_char,
    mov_path: *const c_char,
    bundle_path: *const c_char,
) -> *mut c_char {
    let result = (|| -> Result<serde_json::Value, String> {
        if still_path.is_null() || mov_path.is_null() || bundle_path.is_null() {
            return Err("still/mov/bundle path is missing".into());
        }
        let read = |p: *const c_char, what: &str| -> Result<String, String> {
            unsafe { CStr::from_ptr(p) }
                .to_str()
                .map(str::to_string)
                .map_err(|_| format!("{what} path is not valid UTF-8"))
        };
        let still = read(still_path, "still")?;
        let mov = read(mov_path, "mov")?;
        let bundle = read(bundle_path, "bundle")?;
        let paths = live_photo_bundle::write_bundle(
            std::path::Path::new(&still),
            std::path::Path::new(&mov),
            std::path::Path::new(&bundle),
        )?;
        Ok(serde_json::json!({
            "success": true,
            "bundlePath": paths.bundle.to_string_lossy(),
            "stillPath": paths.still.to_string_lossy(),
            "videoPath": paths.movie.to_string_lossy(),
        }))
    })();
    let payload = match result {
        Ok(v) => v,
        Err(e) => serde_json::json!({ "success": false, "errorMessage": e }),
    };
    match CString::new(payload.to_string()) {
        Ok(s) => s.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

/// Validate a `.pvt` Live Photo bundle: XML version-1 `metadata.plist` with a
/// unique root `PFVideoComplementMetadataVersionKey` = `<string>1</string>`,
/// exactly one still + one MOV sharing a stem, matching content identifiers.
/// Returns 1 when valid. Never modifies the bundle.
#[no_mangle]
pub extern "C" fn xdremux_live_photo_bundle_valid(bundle_path: *const c_char) -> u8 {
    ffi_guard::catch_or(0, || match ffi_guard::borrow_cstr(bundle_path) {
        Some(p) if live_photo_bundle::bundle_is_valid(std::path::Path::new(p)) => 1,
        _ => 0,
    })
}

/// Inject the 12 zero-content 2026 semantic part-matte items into an
/// existing converted HEIC (post-process). Returns 1 on success, 0 on failure.
#[no_mangle]
pub extern "C" fn xdremux_inject_semantic_mattes(
    input_path: *const c_char,
    output_path: *const c_char,
) -> u8 {
    ffi_guard::catch_or(0, || {
        xdremux_inject_semantic_mattes_impl(input_path, output_path)
    })
}

fn xdremux_inject_semantic_mattes_impl(
    input_path: *const c_char,
    output_path: *const c_char,
) -> u8 {
    let result = (|| -> Option<()> {
        let read = |p: *const c_char| -> Option<String> { ffi_guard::read_cstr(p) };
        let input = read(input_path)?;
        let output = read(output_path)?;
        let data = std::fs::read(input).ok()?;
        let patched = semantic_mattes::inject_semantic_mattes(&data).ok()?;
        crate::live_photo_publish::publish_replacing_file(std::path::Path::new(&output), &patched)
            .ok()?;
        Some(())
    })();
    if result.is_some() {
        1
    } else {
        0
    }
}

/// Styles attach — bring the styles + PS3 contract to any HEIC input
/// (non-OPPO photos). Returns a JSON status string:
/// {"status":"attached"|"already-complete","added":[...]} or
/// {"status":"error","message":"..."}.
#[no_mangle]
pub extern "C" fn xdremux_attach_styles(
    input_path: *const c_char,
    output_path: *const c_char,
    grain_seed: u64,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        xdremux_attach_styles_impl(input_path, output_path, grain_seed)
    })
}

fn attach_report_json(report: &styles_attach::AttachReport) -> String {
    serde_json::json!({
        "status": report.status,
        "added": report.added,
        "textureInference": report.texture_inference,
        "personMatteSource": report.person_matte_source,
        "peopleCount": report.people_count,
        "instanceKeys": report.instance_keys,
    })
    .to_string()
}

fn attach_error_json(message: &str) -> String {
    let stage = if message.starts_with("attach styles2 precheck:") {
        "styles2-precheck"
    } else if message.starts_with("attach styles2:")
        || message.starts_with("attach styles2 inapplicable:")
    {
        "styles2"
    } else {
        "styles3"
    };
    serde_json::json!({
        "status": "error",
        "stage": stage,
        "message": message,
    })
    .to_string()
}

fn xdremux_attach_styles_impl(
    input_path: *const c_char,
    output_path: *const c_char,
    grain_seed: u64,
) -> *mut c_char {
    let result = (|| -> Result<String, String> {
        let read = |p: *const c_char| -> Option<String> { ffi_guard::read_cstr(p) };
        let input = read(input_path).ok_or("bad input path")?;
        let output = read(output_path).ok_or("bad output path")?;
        let data = std::fs::read(input).map_err(|e| format!("read: {e}"))?;
        let (patched, report) = styles_attach::attach_styles(&data, grain_seed)?;
        crate::live_photo_publish::publish_replacing_file(std::path::Path::new(&output), &patched)
            .map_err(|e| format!("write: {e}"))?;
        Ok(attach_report_json(&report))
    })();
    let json = match result {
        Ok(json) => json,
        Err(message) => attach_error_json(&message),
    };
    CString::new(json)
        .map(|s| s.into_raw())
        .unwrap_or_else(|_| std::ptr::null_mut())
}

/// Same JSON contract as [`xdremux_attach_styles`], but only the requested
/// layers are written.
///
/// `flags`: bit 0 = 2023 styles item, bit 1 = texture/grain, bit 2 = the 12
/// semantic part mattes. Huawei portrait calls this after the portrait remux
/// so Photographic Styles can be on without a second encode.
#[no_mangle]
pub extern "C" fn xdremux_attach_style_layers(
    input_path: *const c_char,
    output_path: *const c_char,
    grain_seed: u64,
    flags: u32,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        xdremux_attach_style_layers_impl(input_path, output_path, grain_seed, flags)
    })
}

fn xdremux_attach_style_layers_impl(
    input_path: *const c_char,
    output_path: *const c_char,
    grain_seed: u64,
    flags: u32,
) -> *mut c_char {
    let result = (|| -> Result<String, String> {
        let read = |p: *const c_char| -> Option<String> { ffi_guard::read_cstr(p) };
        let input = read(input_path).ok_or("bad input path")?;
        let output = read(output_path).ok_or("bad output path")?;
        let data = std::fs::read(input).map_err(|e| format!("read: {e}"))?;
        let layers = styles_attach::StyleLayers {
            styles: flags & 1 != 0,
            texture: flags & 2 != 0,
            mattes: flags & 4 != 0,
        };
        let (patched, report) = styles_attach::attach_style_layers(&data, grain_seed, layers)?;
        crate::live_photo_publish::publish_replacing_file(std::path::Path::new(&output), &patched)
            .map_err(|e| format!("write: {e}"))?;
        Ok(attach_report_json(&report))
    })();
    let json = match result {
        Ok(json) => json,
        Err(message) => attach_error_json(&message),
    };
    CString::new(json)
        .map(|s| s.into_raw())
        .unwrap_or_else(|_| std::ptr::null_mut())
}

/// Unified Photographic Styles 3 application / upgrade entry point returning a
/// heap-allocated JSON report (`success`, `stage`, `inferenceMode`, `peopleCount`,
/// `instanceKeys`, `errorMessage`). Free with [`xdremux_free_string`].
///
/// On macOS 27+ Apple Silicon, executes full native inference + assembly +
/// `NeutrinoCore` readback and fails cleanly without overwriting `output_path`
/// on error. On non-supported hosts, writes Standard 12-matte placeholders.
#[no_mangle]
pub extern "C" fn xdremux_apply_styles3(
    input_path: *const c_char,
    output_path: *const c_char,
    grain_seed: u64,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        xdremux_apply_styles3_impl(input_path, output_path, grain_seed)
    })
}

fn xdremux_apply_styles3_impl(
    input_path: *const c_char,
    output_path: *const c_char,
    grain_seed: u64,
) -> *mut c_char {
    let run = (|| -> Result<serde_json::Value, String> {
        let input = ffi_guard::read_cstr(input_path).ok_or("bad input path")?;
        let output = ffi_guard::read_cstr(output_path).ok_or("bad output path")?;
        let data = std::fs::read(&input).map_err(|e| format!("read input: {e}"))?;
        if texture_styles::has_texture_style_metadata(&data) {
            return Err("source already carries Photographic Styles 3 metadata".into());
        }
        if !verify_photographic_styles(&data) {
            return Err("source is missing base Photographic Styles (Styles 2) metadata".into());
        }
        let src_meta =
            isobmff::parse_source_meta(&data).map_err(|e| format!("parse input: {e}"))?;
        let has_hdr = isobmff::primary_tone_map(&src_meta).is_some();
        if has_hdr && !verify_iso_gain_map(&data) {
            return Err("source HDR gain map verification failed before Styles 3 upgrade".into());
        }
        let prepared = styles_scaffold::ensure_smart_style_flags(&data)
            .map_err(|e| format!("PS3 SmartStyle completion failed: {e}"))?;
        verify_photographic_styles_strict(&prepared, 2)
            .map_err(|e| format!("Styles 2 precheck failed: {e}"))?;
        let contour = portrait::huawei_person_contour(&prepared);
        let res = texture_styles::apply_styles3_texture_with_contour(
            &prepared,
            grain_seed,
            contour.as_ref(),
            apple_texture::TextureInferenceMode::Auto,
        )?;
        let out_path = std::path::Path::new(&output);
        let mut publication = live_photo_publish::Publication::new(true);
        publication.stage_file(out_path, &res.bytes)?;
        publication
            .finish("still", || {
                live_photo_publish::compare_file(out_path, &res.bytes)?;
                verify_photographic_styles_strict(&res.bytes, 3)?;
                if !has_semantic_mattes(&res.bytes) {
                    return Err("Styles 3 output missing semantic mattes".into());
                }
                if has_hdr && !verify_iso_gain_map(&res.bytes) {
                    return Err("Styles 3 output HDR gain map verification failed".into());
                }
                Ok(())
            })
            .map_err(|e| e.to_string())?;
        Ok(serde_json::json!({
            "success": true,
            "stage": "done",
            "usedNativeInference": res.used_native_inference,
            "usedHuaweiContour": res.used_huawei_contour,
            "inferenceMode": if res.used_native_inference { "native" } else { "standard" },
            "peopleCount": res.people_count,
            "instanceKeys": res.instance_keys,
        }))
    })();
    let json = match run {
        Ok(v) => v.to_string(),
        Err(msg) => serde_json::json!({
            "success": false,
            "stage": "styles3",
            "errorMessage": msg,
        })
        .to_string(),
    };
    CString::new(json)
        .map(|s| s.into_raw())
        .unwrap_or_else(|_| std::ptr::null_mut())
}

/// Frees a string previously returned by `xdremux_version`.
#[no_mangle]
pub unsafe extern "C" fn xdremux_free_string(s: *mut c_char) {
    if !s.is_null() {
        unsafe {
            drop(CString::from_raw(s));
        }
    }
}

/// Inject a Standard Photographic Styles 3 `texture_styles` item into an
/// existing converted HEIC (post-process). Returns 1 on success, 0 on failure.
#[no_mangle]
pub extern "C" fn xdremux_inject_texture_styles(
    input_path: *const c_char,
    output_path: *const c_char,
    grain_seed: u64,
) -> u8 {
    ffi_guard::catch_or(0, || {
        xdremux_inject_texture_styles_impl(input_path, output_path, grain_seed)
    })
}

fn xdremux_inject_texture_styles_impl(
    input_path: *const c_char,
    output_path: *const c_char,
    grain_seed: u64,
) -> u8 {
    let result = (|| -> Option<()> {
        let read = |p: *const c_char| -> Option<String> { ffi_guard::read_cstr(p) };
        let input = read(input_path)?;
        let output = read(output_path)?;
        let data = std::fs::read(input).ok()?;
        let patched = texture_styles::inject_texture_styles(&data, grain_seed).ok()?;
        crate::live_photo_publish::publish_replacing_file(std::path::Path::new(&output), &patched)
            .ok()?;
        Some(())
    })();
    if result.is_some() {
        1
    } else {
        0
    }
}

/// Return a portable JSON diagnostic for Apple Portrait input eligibility.
/// The report is intentionally read-only: it only inspects the private tail
/// and never transforms or rewrites the source file.
#[no_mangle]
pub extern "C" fn xdremux_diagnose_portrait(input_path: *const c_char) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        xdremux_diagnose_portrait_impl(input_path)
    })
}

fn xdremux_diagnose_portrait_impl(input_path: *const c_char) -> *mut c_char {
    let report = if input_path.is_null() {
        serde_json::json!({
            "schema": "xdremux-portrait-depth-diagnostic-v1",
            "available": false,
            "safeToTransform": false,
            "classification": "invalid-input-path",
        })
    } else {
        let path = unsafe { CStr::from_ptr(input_path) }.to_string_lossy();
        match std::fs::read(path.as_ref()) {
            Ok(data) => match portrait_depth::portrait_depth_report(&data) {
                Ok(report) => report,
                Err(error) => serde_json::json!({
                    "schema": "xdremux-portrait-depth-diagnostic-v1",
                    "available": false,
                    "safeToTransform": false,
                    "classification": "diagnostic-error",
                    "error": error,
                }),
            },
            Err(error) => serde_json::json!({
                "schema": "xdremux-portrait-depth-diagnostic-v1",
                "available": false,
                "safeToTransform": false,
                "classification": "input-read-error",
                "error": error.to_string(),
            }),
        }
    };
    serde_json::to_string(&report)
        .ok()
        .and_then(|json| CString::new(json).ok())
        .map(CString::into_raw)
        .unwrap_or(ptr::null_mut())
}

/// Portable returned-photo writeback for platforms without ImageIO.
/// Mode 0 keeps the Apple Styles writeback and mode 1 keeps the donor's OPPO
/// footer. In either mode the visible watermark canvas is restored from the
/// donor only when `restore_watermark != 0` and the donor actually has a
/// rendered watermark. Without a donor, only mode 0 with restoration off is valid.
#[no_mangle]
pub extern "C" fn xdremux_writeback_returned_photo(
    original_path: *const c_char,
    returned_path: *const c_char,
    output_path: *const c_char,
    output_mode: u8,
    restore_watermark: u8,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        xdremux_writeback_returned_photo_impl(
            original_path,
            returned_path,
            output_path,
            output_mode,
            restore_watermark,
        )
    })
}

fn xdremux_writeback_returned_photo_impl(
    original_path: *const c_char,
    returned_path: *const c_char,
    output_path: *const c_char,
    output_mode: u8,
    restore_watermark: u8,
) -> *mut c_char {
    let mode = match output_mode {
        0 => "apple",
        1 => "oppo",
        _ => "unknown",
    };
    let result = (|| -> Result<serde_json::Value, String> {
        if returned_path.is_null() || output_path.is_null() {
            return Err("returned/output path is missing".into());
        }
        if output_mode > 1 {
            return Err("unknown returned-photo output mode".into());
        }
        if original_path.is_null() {
            if output_mode == 1 {
                return Err("OPPO output requires the untouched donor photo".into());
            }
            if restore_watermark != 0 {
                return Err("watermark restoration requires the untouched donor photo".into());
            }
        }
        let returned_path = unsafe { CStr::from_ptr(returned_path) }
            .to_str()
            .map_err(|_| "returned path is not valid UTF-8".to_string())?;
        let output_path = unsafe { CStr::from_ptr(output_path) }
            .to_str()
            .map_err(|_| "output path is not valid UTF-8".to_string())?;
        let returned =
            std::fs::read(returned_path).map_err(|e| format!("cannot read returned photo: {e}"))?;
        if !is_heif_container(&returned) {
            return Err("returned photo is not a readable HEIF/HEIC container".into());
        }

        if paths_refer_to_same_file(returned_path, output_path) {
            return Err("writeback output must differ from the returned photo".into());
        }
        let mut output = container::strip_oppo_tail(&returned);
        let mut raster_restored = false;
        let mut watermark_metadata = false;
        let mut entries = Vec::new();
        let mut exif_grafted = false;
        if !original_path.is_null() {
            let donor_path = unsafe { CStr::from_ptr(original_path) }
                .to_str()
                .map_err(|_| "original path is not valid UTF-8".to_string())?;
            if paths_refer_to_same_file(donor_path, output_path) {
                return Err("writeback output must differ from the donor photo".into());
            }
            let donor =
                std::fs::read(donor_path).map_err(|e| format!("cannot read donor photo: {e}"))?;
            let extracted = container::extract_lhdr_from_bytes(&donor)
                .map_err(|e| format!("cannot read donor UHDR gain-map: {e}"))?;
            let gainmap = extracted
                .gainmap_data
                .as_deref()
                .filter(|bytes| !bytes.is_empty())
                .ok_or("donor photo has no UHDR gain-map payload (LHDR writeback unsupported)")?;

            // Both modes reuse the spatial gain map even when restoration is off.
            watermark_codec::check_gain_map_frame(&donor, &output)?;

            // Both outputs use the edited primary and the donor's ISO/UHDR
            // graph. Restore the canvas before replacing the old gain map.
            if should_restore_raster_watermark(
                restore_watermark,
                container::has_rendered_watermark(&donor),
            ) {
                let t = std::time::Instant::now();
                output = watermark_codec::restore_on_donor_graph(&donor, &output)?;
                raster_restored = true;
                watermark_codec::record_phase("restore_canvas", t);
            }
            container::disable_apple_filter_recipe(&mut output);
            let source = watermark_codec::strip_existing_gain_map_graph(&output)?;
            let iso_path = format!("{output_path}.{mode}-iso-{}", std::process::id());
            let t = std::time::Instant::now();
            let iso_result = isobmff_write::write_uhdr_iso_output(
                &source,
                gainmap,
                &extracted.meta_floats,
                OppoCompat::Iso,
                OppoCameraTail::Off,
                &iso_path,
            )
            .and_then(|()| {
                std::fs::read(&iso_path).map_err(|e| format!("read {mode} ISO intermediate: {e}"))
            });
            let _ = std::fs::remove_file(&iso_path);
            output = iso_result?;
            watermark_codec::record_phase("iso_write", t);

            if output_mode == 0 {
                // Build a fresh Apple Styles recipe with an HDR preview.
                let t = std::time::Instant::now();
                let gain_map = thumbnail_gain_map(&extracted, &source)?;
                let gain_plane = gain_map.as_ref().map(|g| g.plane());
                output = styles_native::styles_native_with_gain_map(&output, gain_plane.as_ref())
                    .map_err(|e| format!("Rust Apple Styles writeback: {e}"))?;
                watermark_codec::record_phase("styles", t);
            }
            // Exif grafting shifts mdat offsets, so append the camera footer last.
            exif_grafted = isobmff_write::graft_exif_item(&mut output, &donor)
                .map_err(|e| format!("Exif graft: {e}"))?;
            if output_mode == 1 {
                let tail = container::get_oppo_tail_without_display_filter_keep_local(&donor)
                    .ok_or("donor photo has no OPPO camera footer")?;
                entries = container::restored_oppo_entry_names(&tail);
                watermark_metadata = container::has_watermark_entries(&tail);
                output.extend_from_slice(&tail);
            }
        }
        if !is_heif_container(&output) {
            return Err("writeback output is not a readable HEIF container".into());
        }
        if let Some(parent) = std::path::Path::new(output_path).parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("create writeback directory: {e}"))?;
        }
        crate::live_photo_publish::publish_replacing_file(
            std::path::Path::new(output_path),
            &output,
        )
        .map_err(|e| format!("write writeback output: {e}"))?;
        Ok(serde_json::json!({
            "success": true,
            "outputMode": mode,
            "outputValid": true,
            "rasterWatermarkRestored": raster_restored,
            "exifGrafted": exif_grafted,
            "watermarkMetadataPreserved": watermark_metadata,
            "requestedRasterWatermark": restore_watermark != 0,
            "restoredOppoEntries": entries,
            "errorMessage": serde_json::Value::Null,
        }))
    })();
    let mut report = result.unwrap_or_else(|error| {
        serde_json::json!({
            "success": false,
            "outputMode": mode,
            "outputValid": false,
            "rasterWatermarkRestored": false,
            "requestedRasterWatermark": restore_watermark != 0,
            "watermarkMetadataPreserved": false,
            "restoredOppoEntries": [],
            "exifGrafted": false,
            "errorMessage": error,
        })
    });
    // A failed canvas or ISO write may have recorded phases on this worker.
    report["timingsMs"] = watermark_codec::take_phase_timings();
    serde_json::to_string(&report)
        .ok()
        .and_then(|json| CString::new(json).ok())
        .map(CString::into_raw)
        .unwrap_or(ptr::null_mut())
}

/// Raster watermark restoration happens only on explicit request and when the
/// donor actually carries a rendered watermark (not just `watermark.device`).
fn should_restore_raster_watermark(restore_watermark: u8, donor_has_rendered: bool) -> bool {
    restore_watermark != 0 && donor_has_rendered
}

#[cfg(test)]
#[path = "writeback_tests.rs"]
mod writeback_tests;

fn is_heif_container(data: &[u8]) -> bool {
    let boxes = isobmff::parse_boxes(data, 0, data.len());
    boxes.iter().any(|b| &b.btype == b"ftyp")
        && boxes.iter().any(|b| &b.btype == b"meta")
        && boxes.iter().any(|b| &b.btype == b"mdat")
        && isobmff::parse_source_meta(data).is_ok()
}

/// Read the current conversion progress tuple.
///
/// `buf` must point to 3 × u32 (12 bytes).  Returns (stage, current, total).
///
/// Stage: 0=idle, 1=extract, 2=decode, 3=encode tiles, 4=assemble.
/// Dart should poll this on a timer during conversion.
#[no_mangle]
pub unsafe extern "C" fn xdremux_read_progress(buf: *mut u32) {
    if buf.is_null() {
        return;
    }
    let (stage, current, total) = progress::read_progress();
    unsafe {
        *buf = stage;
        *buf.add(1) = current;
        *buf.add(2) = total;
    }
}

/// Read the progress tuple for a specific conversion handle.
///
/// `handle` must be the value from [xdremux_progress_begin] (or 0 for the
/// legacy most-recent view). `buf` must point to 3 × u32.
#[no_mangle]
pub unsafe extern "C" fn xdremux_read_progress_for(handle: u32, buf: *mut u32) {
    if buf.is_null() {
        return;
    }
    let (stage, current, total) = if handle == 0 {
        progress::read_progress()
    } else {
        progress::read_progress_for(handle).unwrap_or((0, 0, 0))
    };
    unsafe {
        *buf = stage;
        *buf.add(1) = current;
        *buf.add(2) = total;
    }
}

// ---------------------------------------------------------------------------
// FFI: capture-mode classification
// ---------------------------------------------------------------------------

fn ffi_string(value: Option<&str>) -> *mut c_char {
    value
        .and_then(|text| CString::new(text).ok())
        .map(CString::into_raw)
        .unwrap_or(ptr::null_mut())
}

fn classification_result(
    classification: categorize::Classification,
    hdr_kind: Option<&str>,
    family: Option<&str>,
) -> ClassificationResult {
    let mode = classification.mode;
    ClassificationResult {
        mode_key: ffi_string(mode.map(|value| value.key())),
        folder_name: ffi_string(mode.map(|value| value.folder_name())),
        status: ffi_string(Some(classification.status.as_str())),
        raw_user_comment: ffi_string(classification.raw_user_comment.as_deref()),
        has_tag_flags: classification.tag_flags.is_some(),
        tag_flags: classification.tag_flags.unwrap_or(0),
        unknown_flags: classification.unknown_flags,
        hdr_kind: ffi_string(hdr_kind),
        family: ffi_string(family),
    }
}

/// Extract LHDR/UHDR metadata from in-memory photo bytes, checking both HEIF
/// containers and Ultra HDR JPEGs (MPF + hdrgm).
pub(crate) fn extract_lhdr_or_uhdr_from_bytes(
    data: &[u8],
) -> Result<container::ExtractedLhdr, String> {
    if data.starts_with(&[0xFF, 0xD8]) {
        match uhdr_jpeg::parse(data) {
            Ok(Some(uhdr)) => Ok(container::ExtractedLhdr {
                mode: "uhdr".into(),
                meta_bytes: Vec::new(),
                meta_floats: uhdr.meta_floats,
                gainmap_use_base_color_space: uhdr.use_base_color_space,
                mask_data: None,
                gainmap_data: Some(uhdr.gainmap_jpeg),
                manifest_entries: None,
            }),
            Ok(None) => Err("JPEG lacks an Ultra HDR gain map".into()),
            Err(e) => Err(e),
        }
    } else {
        match container::extract_lhdr_from_bytes(data) {
            Ok(e) => Ok(e),
            Err(e) => {
                // Fallback: file might be JPEG disguised with .heic or other extension
                if let Ok(Some(uhdr)) = uhdr_jpeg::parse(data) {
                    Ok(container::ExtractedLhdr {
                        mode: "uhdr".into(),
                        meta_bytes: Vec::new(),
                        meta_floats: uhdr.meta_floats,
                        gainmap_use_base_color_space: uhdr.use_base_color_space,
                        mask_data: None,
                        gainmap_data: Some(uhdr.gainmap_jpeg),
                        manifest_entries: None,
                    })
                } else {
                    Err(e)
                }
            }
        }
    }
}

/// Classify one image into an OPPO/OnePlus capture mode.
///
/// The result always contains a status. `mode_key` and `folder_name` are null
/// for unreadable, missing, malformed, or unknown-only UserComment metadata.
/// `hdr_kind` ("lhdr"/"uhdr") and `family` ("x6"/"x7") come from the source
/// container when it is a ProXDR HEIC or Ultra HDR JPEG.
#[no_mangle]
pub extern "C" fn xdremux_classify(input_path: *const c_char) -> ClassificationResult {
    ffi_guard::catch_or_else(ffi_guard::classification_panicked, || {
        xdremux_classify_impl(input_path)
    })
}

fn xdremux_classify_impl(input_path: *const c_char) -> ClassificationResult {
    let (path, data) = if input_path.is_null() {
        (String::new(), None)
    } else {
        unsafe { CStr::from_ptr(input_path) }
            .to_str()
            .map(|p| (p.to_string(), std::fs::read(p).ok()))
            .unwrap_or((String::new(), None))
    };
    let classification = if path.is_empty() {
        categorize::classify_path("")
    } else {
        categorize::classify_path(&path)
    };

    // Parse the container for LHDR/UHDR kind and x6/x7 family when readable.
    let (hdr_kind, family) = match data.as_deref() {
        Some(bytes) => match extract_lhdr_or_uhdr_from_bytes(bytes) {
            Ok(extracted) => {
                let kind = Some(extracted.mode.clone());
                let fam = if extracted.mode == "uhdr" {
                    Some("x7".to_string())
                } else if extracted
                    .meta_floats
                    .first()
                    .map(|v| *v >= 3.0)
                    .unwrap_or(false)
                {
                    Some("x7".to_string())
                } else {
                    Some("x6".to_string())
                };
                (kind, fam)
            }
            Err(_) => (None, None),
        },
        None => (None, None),
    };
    classification_result(classification, hdr_kind.as_deref(), family.as_deref())
}

/// Free a `ClassificationResult` previously returned by `xdremux_classify`.
#[no_mangle]
pub unsafe extern "C" fn xdremux_free_classification_result(result: ClassificationResult) {
    for value in [
        result.mode_key,
        result.folder_name,
        result.status,
        result.raw_user_comment,
        result.hdr_kind,
        result.family,
    ] {
        if !value.is_null() {
            unsafe {
                drop(CString::from_raw(value));
            }
        }
    }
}

/// Inspect a Huawei HDR HEIC without decoding or rewriting it.
///
/// The returned JSON is owned and must be released with `xdremux_free_string`.
#[no_mangle]
pub extern "C" fn xdremux_huawei_inspect(input_path: *const c_char) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || xdremux_huawei_inspect_impl(input_path))
}

fn xdremux_huawei_inspect_impl(input_path: *const c_char) -> *mut c_char {
    let report = std::panic::catch_unwind(|| {
        if input_path.is_null() {
            serde_json::json!({
                "schema": "xdremux-huawei-heic-v1",
                "status": "invalid-input-path",
                "isHuaweiHdr": false,
                "applePhotosHdrCompatible": false,
                "recommendedAction": "inspect",
                "error": "input path is missing",
            })
            .to_string()
        } else {
            match unsafe { CStr::from_ptr(input_path) }.to_str() {
                Ok(path) => match huawei_heic::inspect_path(path) {
                    Ok(report) => report.to_json(),
                    Err(error) => serde_json::json!({
                        "schema": "xdremux-huawei-heic-v1",
                        "status": "input-read-error",
                        "isHuaweiHdr": false,
                        "applePhotosHdrCompatible": false,
                        "recommendedAction": "inspect",
                        "error": error,
                    })
                    .to_string(),
                },
                Err(_) => serde_json::json!({
                    "schema": "xdremux-huawei-heic-v1",
                    "status": "invalid-input-path",
                    "isHuaweiHdr": false,
                    "applePhotosHdrCompatible": false,
                    "recommendedAction": "inspect",
                    "error": "input path is not valid UTF-8",
                })
                .to_string(),
            }
        }
    })
    .unwrap_or_else(|_| {
        serde_json::json!({
            "schema": "xdremux-huawei-heic-v1",
            "status": "diagnostic-panic",
            "isHuaweiHdr": false,
            "applePhotosHdrCompatible": false,
            "recommendedAction": "inspect",
            "error": "malformed HEIF metadata caused a diagnostic parser failure",
        })
        .to_string()
    });
    CString::new(report).unwrap_or_default().into_raw()
}

/// Remux a native Huawei Portrait HEIC into an Apple-compatible Portrait HEIC.
///
/// Returns a JSON string with `{"success": true}` or `{"success": false, "error": "..."}`.
/// The returned string is owned and must be released with `xdremux_free_string`.
#[no_mangle]
pub extern "C" fn xdremux_remux_huawei_portrait(
    input_path: *const c_char,
    output_path: *const c_char,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        xdremux_remux_huawei_portrait_impl(input_path, output_path)
    })
}

fn xdremux_remux_huawei_portrait_impl(
    input_path: *const c_char,
    output_path: *const c_char,
) -> *mut c_char {
    let result = std::panic::catch_unwind(|| {
        if input_path.is_null() || output_path.is_null() {
            return serde_json::json!({
                "success": false,
                "error": "null path pointer",
            })
            .to_string();
        }
        let in_str = match unsafe { CStr::from_ptr(input_path) }.to_str() {
            Ok(s) => s,
            Err(e) => {
                return serde_json::json!({
                    "success": false,
                    "error": format!("invalid utf-8 input path: {e}"),
                })
                .to_string()
            }
        };
        let out_str = match unsafe { CStr::from_ptr(output_path) }.to_str() {
            Ok(s) => s,
            Err(e) => {
                return serde_json::json!({
                    "success": false,
                    "error": format!("invalid utf-8 output path: {e}"),
                })
                .to_string()
            }
        };
        if paths_refer_to_same_file(in_str, out_str) {
            return serde_json::json!({
                "success": false,
                "error": "portrait output must not overwrite the source",
            })
            .to_string();
        }
        let data = match std::fs::read(in_str) {
            Ok(d) => d,
            Err(e) => {
                return serde_json::json!({
                    "success": false,
                    "error": format!("read error: {e}"),
                })
                .to_string()
            }
        };
        match portrait::run_huawei_portrait(&data) {
            Ok(remuxed) => {
                if let Some(parent) = std::path::Path::new(out_str)
                    .parent()
                    .filter(|parent| !parent.as_os_str().is_empty())
                {
                    if let Err(e) = std::fs::create_dir_all(parent) {
                        return serde_json::json!({
                            "success": false,
                            "error": format!("create output directory: {e}"),
                        })
                        .to_string();
                    }
                }
                if let Err(e) = std::fs::write(out_str, remuxed) {
                    return serde_json::json!({
                        "success": false,
                        "error": format!("write error: {e}"),
                    })
                    .to_string();
                }
                serde_json::json!({
                    "success": true,
                })
                .to_string()
            }
            Err(e) => serde_json::json!({
                "success": false,
                "error": e,
            })
            .to_string(),
        }
    })
    .unwrap_or_else(|_| {
        serde_json::json!({
            "success": false,
            "error": "panic in xdremux_remux_huawei_portrait",
        })
        .to_string()
    });

    CString::new(result).unwrap_or_default().into_raw()
}

// ---------------------------------------------------------------------------
// FFI: inspect
// ---------------------------------------------------------------------------

/// Inspect a ProXDR HEIC or Ultra HDR JPEG file and return parsed metadata.
#[no_mangle]
pub extern "C" fn xdremux_inspect(input_path: *const c_char) -> ConversionResult {
    ffi_guard::catch_or_else(ffi_guard::conversion_panicked, || {
        xdremux_inspect_impl(input_path)
    })
}

fn xdremux_inspect_impl(input_path: *const c_char) -> ConversionResult {
    let path = match ffi_guard::borrow_cstr(input_path) {
        Some(p) => p,
        None => {
            return ConversionResult {
                success: false,
                mode: ptr::null_mut(),
                family: ptr::null_mut(),
                edr_scale: 0.0,
                gain_map_max: 0.0,
                error_message: CString::new("input path is missing or not valid UTF-8")
                    .unwrap()
                    .into_raw(),
            };
        }
    };

    if path.is_empty() {
        return ConversionResult {
            success: false,
            mode: ptr::null_mut(),
            family: ptr::null_mut(),
            edr_scale: 0.0,
            gain_map_max: 0.0,
            error_message: CString::new("empty input path").unwrap().into_raw(),
        };
    }

    let data = match std::fs::read(path) {
        Ok(d) => d,
        Err(e) => {
            return ConversionResult {
                success: false,
                mode: ptr::null_mut(),
                family: ptr::null_mut(),
                edr_scale: 0.0,
                gain_map_max: 0.0,
                error_message: CString::new(format!("cannot read input: {e}"))
                    .unwrap()
                    .into_raw(),
            };
        }
    };

    match extract_lhdr_or_uhdr_from_bytes(&data) {
        Ok(extracted) => {
            let (edr_scale, gain_map_max) = if extracted.mode == "uhdr" {
                let scale = if extracted.meta_floats.len() >= 19 {
                    extracted.meta_floats[18]
                } else {
                    1.0
                };
                let ratio_max = if extracted.meta_floats.len() >= 7 {
                    extracted.meta_floats[4]
                        .max(extracted.meta_floats[5])
                        .max(extracted.meta_floats[6])
                } else {
                    1.0
                };
                let gm_max = if ratio_max > 0.0 {
                    ratio_max.log2()
                } else {
                    0.0
                };
                (scale as f64, gm_max as f64)
            } else {
                let edr = edr::edr_scale_calculator(&extracted.meta_floats);
                let gm_max = if edr > 1.0 { (edr as f64).log2() } else { 0.0 };
                (edr as f64, gm_max)
            };

            let family = if extracted
                .meta_floats
                .first()
                .map(|v| *v >= 3.0)
                .unwrap_or(false)
                || extracted.mode == "uhdr"
            {
                "x7"
            } else {
                "x6"
            };

            ConversionResult {
                success: true,
                mode: CString::new(extracted.mode.as_str()).unwrap().into_raw(),
                family: CString::new(family).unwrap().into_raw(),
                edr_scale,
                gain_map_max,
                error_message: ptr::null_mut(),
            }
        }
        Err(e) => ConversionResult {
            success: false,
            mode: ptr::null_mut(),
            family: ptr::null_mut(),
            edr_scale: 0.0,
            gain_map_max: 0.0,
            error_message: CString::new(e).unwrap().into_raw(),
        },
    }
}

// ---------------------------------------------------------------------------
// FFI: convert
// ---------------------------------------------------------------------------

/// Convert a single ProXDR HEIC file to ISO 21496-1 HDR HEIC.
///
/// `config` can be null (treated as clean ISO with its legacy tail policy).
/// Returns a [ConversionResult] that the caller must free.
/// Allocate a progress handle and bind it to the calling thread. The UI calls
/// this on the main isolate, passes the handle to the worker, then polls with
/// [xdremux_read_progress_for]. Release with [xdremux_progress_end].
#[no_mangle]
pub extern "C" fn xdremux_progress_begin() -> u32 {
    progress::begin_progress()
}

/// Release a progress handle allocated by [xdremux_progress_begin].
#[no_mangle]
pub extern "C" fn xdremux_progress_end(handle: u32) {
    progress::end_progress_with(handle);
}

/// One-call pipeline: convert, verify (ISO gain map, plus the Styles /
/// Portrait structure checks when requested), and the Photographic Styles 3
/// post-process. `config_json` uses the front-ends' `ConversionConfig` keys
/// (see `pipeline.rs`); `handle` is a progress handle from
/// [xdremux_progress_begin] or 0. Returns JSON (`success`, `stage`,
/// `cancelled`, `errorMessage`, `mode`, `family`, `edrScale`, `gainMapMax`,
/// `outputValid`, `verified`, `styles3Applied`); free with
/// [xdremux_free_string]. On failure the partial output is left for the
/// caller to delete, like [xdremux_convert_with_progress].
#[no_mangle]
pub extern "C" fn xdremux_convert_pipeline(
    input_path: *const c_char,
    output_path: *const c_char,
    config_json: *const c_char,
    handle: u32,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        let report = match (
            ffi_guard::read_cstr(input_path),
            ffi_guard::read_cstr(output_path),
        ) {
            (Some(i), Some(o)) => pipeline::run_pipeline(
                &i,
                &o,
                &ffi_guard::read_cstr(config_json).unwrap_or_default(),
                handle,
            ),
            _ => serde_json::json!({
                "success": false, "stage": "config", "errorMessage": "path is missing or not UTF-8"
            }),
        };
        CString::new(report.to_string())
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    })
}

/// Read-only plan for one input: classification (`modeKey`, `folderName`,
/// `hdrKind`, `family`), `huawei` (`isHdr`, `portraitReady`) or null,
/// `isMotionPhoto`, the shared Huawei admission `policy`, and `output`
/// (`fileName`, `captureModeFolder`, `outputModeFolder`). `config_json` as
/// for [xdremux_convert_pipeline]. Free with [xdremux_free_string].
#[no_mangle]
pub extern "C" fn xdremux_plan_output(
    input_path: *const c_char,
    config_json: *const c_char,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        let report = match ffi_guard::read_cstr(input_path) {
            Some(i) => {
                pipeline::plan_output(&i, &ffi_guard::read_cstr(config_json).unwrap_or_default())
            }
            None => {
                serde_json::json!({ "success": false, "errorMessage": "path is missing or not UTF-8" })
            }
        };
        CString::new(report.to_string())
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    })
}

/// Discover a verified same-stem Apple Live Photo companion video next to
/// `still_path`. Free returned JSON string with [xdremux_free_string].
#[no_mangle]
pub extern "C" fn xdremux_discover_apple_live_movie(still_path: *const c_char) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        let report = match ffi_guard::read_cstr(still_path) {
            Some(s) => pipeline::discover_apple_live_movie(&s),
            None => serde_json::json!({ "found": false }),
        };
        CString::new(report.to_string())
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    })
}

/// Verify an explicit Apple Live Photo `(still_path, movie_path)` pair by
/// content identifier. Free returned JSON string with [xdremux_free_string].
#[no_mangle]
pub extern "C" fn xdremux_verify_apple_live_pair(
    still_path: *const c_char,
    movie_path: *const c_char,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        let report = match (
            ffi_guard::read_cstr(still_path),
            ffi_guard::read_cstr(movie_path),
        ) {
            (Some(s), Some(m)) => pipeline::verify_apple_live_pair(&s, &m),
            _ => serde_json::json!({
                "paired": false,
                "errorMessage": "still or movie path is missing or not UTF-8",
            }),
        };
        CString::new(report.to_string())
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    })
}

/// Export a verified Apple Live Photo pair as one Google Motion Photo
/// (`target`: `"google-heic"` or `"google-jpeg"`). Free returned JSON string
/// with [xdremux_free_string].
#[no_mangle]
pub extern "C" fn xdremux_export_google_motion_photo(
    still_path: *const c_char,
    movie_path: *const c_char,
    output_path: *const c_char,
    target: *const c_char,
) -> *mut c_char {
    xdremux_export_google_motion_photo_with_quality(
        still_path,
        movie_path,
        output_path,
        target,
        jpeg_export::JPEG_QUALITY,
    )
}

/// Same as [xdremux_export_google_motion_photo], with configurable JPEG
/// primary quality (`1..=100`, ignored for `"google-heic"`).
#[no_mangle]
pub extern "C" fn xdremux_export_google_motion_photo_with_quality(
    still_path: *const c_char,
    movie_path: *const c_char,
    output_path: *const c_char,
    target: *const c_char,
    jpeg_quality: u8,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        let report = match (
            ffi_guard::read_cstr(still_path),
            ffi_guard::read_cstr(movie_path),
            ffi_guard::read_cstr(output_path),
            ffi_guard::read_cstr(target),
        ) {
            (Some(s), Some(m), Some(o), Some(t)) => {
                pipeline::export_google_motion_photo_with_quality(&s, &m, &o, &t, jpeg_quality)
            }
            _ => serde_json::json!({
                "success": false,
                "errorMessage": "path or target is missing or not UTF-8",
            }),
        };
        CString::new(report.to_string())
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    })
}

/// Pair an already-converted Apple Live Photo still with its source MOV,
/// adding Photographic Styles companion movie tracks when needed, and publish
/// as a `.pvt` bundle (`bundle != 0`) or sibling `.heic` + `.mov`.
#[no_mangle]
pub extern "C" fn xdremux_pair_apple_live_movie(
    still_path: *const c_char,
    source_movie_path: *const c_char,
    bundle: u8,
) -> *mut c_char {
    ffi_guard::catch_or(ptr::null_mut(), || {
        let report = match (
            ffi_guard::read_cstr(still_path),
            ffi_guard::read_cstr(source_movie_path),
        ) {
            (Some(s), Some(m)) => pipeline::pair_apple_live_movie(&s, &m, bundle != 0),
            _ => serde_json::json!({
                "success": false,
                "errorMessage": "still or movie path is missing or not UTF-8",
            }),
        };
        CString::new(report.to_string())
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    })
}

/// Ask the conversion running under `handle` (from
/// [xdremux_progress_begin]) to stop. Safe from any thread. The worker
/// checks the flag between tiles and returns a failed [ConversionResult]
/// whose `error_message` is "conversion cancelled"; the caller still owns
/// the handle and releases it with [xdremux_progress_end]. The partially
/// written output must be deleted by the caller.
#[no_mangle]
pub extern "C" fn xdremux_progress_cancel(handle: u32) {
    progress::cancel(handle);
}

#[no_mangle]
pub extern "C" fn xdremux_convert(
    input_path: *const c_char,
    output_path: *const c_char,
    config: *const ConvertConfig,
) -> ConversionResult {
    // On panic, conversion_panicked also detaches this thread's progress handle.
    ffi_guard::catch_or_else(ffi_guard::conversion_panicked, || {
        xdremux_convert_legacy_impl(input_path, output_path, config)
    })
}

// Not `xdremux_convert_impl`: that is the body both convert exports share.
fn xdremux_convert_legacy_impl(
    input_path: *const c_char,
    output_path: *const c_char,
    config: *const ConvertConfig,
) -> ConversionResult {
    // Legacy path: own a progress slot for this thread so the plain
    // `xdremux_read_progress` view tracks this conversion.
    progress::begin_progress();
    let result = xdremux_convert_impl(input_path, output_path, config);
    progress::end_progress();
    result
}

/// Convert with a caller-supplied progress handle (from
/// [xdremux_progress_begin]). The handle is adopted for this thread's
/// duration; the caller keeps ownership and releases it after polling.
#[no_mangle]
pub extern "C" fn xdremux_convert_with_progress(
    input_path: *const c_char,
    output_path: *const c_char,
    config: *const ConvertConfig,
    handle: u32,
) -> ConversionResult {
    // On panic, conversion_panicked also detaches this thread's progress handle.
    ffi_guard::catch_or_else(ffi_guard::conversion_panicked, || {
        xdremux_convert_with_progress_impl(input_path, output_path, config, handle)
    })
}

fn xdremux_convert_with_progress_impl(
    input_path: *const c_char,
    output_path: *const c_char,
    config: *const ConvertConfig,
    handle: u32,
) -> ConversionResult {
    progress::begin_progress_with(handle);
    let result = xdremux_convert_impl(input_path, output_path, config);
    // Detach from this thread only; the caller releases the handle itself so
    // it can read the final stage after we return.
    progress::end_progress();
    result
}

/// Variant for `pipeline::run_with_config` that retains `handle` in the
/// shared progress registry across downstream Styles 3 inference, assembly,
/// readback, and publication stages.
pub(crate) fn convert_with_progress_keeping_handle(
    input_path: *const c_char,
    output_path: *const c_char,
    config: *const ConvertConfig,
    handle: u32,
) -> ConversionResult {
    ffi_guard::catch_or_else(ffi_guard::conversion_panicked, || {
        progress::begin_progress_with(handle);
        let result = xdremux_convert_impl(input_path, output_path, config);
        progress::end_progress_thread_only();
        result
    })
}

/// SDR source synthesis, gated on Apple Photographic Styles being requested.
///
/// The styles scaffold needs a standard container; a non-ProXDR input has to be
/// decoded and rebuilt into one. Returns `None` when styles are off — a plain
/// SDR photo then has nothing to convert and the caller reports its own error.
fn sdr_fallback(
    source: &[u8],
    wants_styles: bool,
    input_path: &str,
) -> Option<Result<(Vec<u8>, container::ExtractedLhdr), String>> {
    if !wants_styles {
        return None;
    }
    // Sources without Exif inherit the file's timestamp so the output is not
    // stamped 1970.
    let datetime = std::fs::metadata(input_path)
        .and_then(|m| m.modified())
        .map(sdr_source::exif_datetime_from_system)
        .ok();
    Some(sdr_source::synthesize_sdr_source(
        source,
        datetime.as_deref(),
    ))
}

fn xdremux_convert_impl(
    input_path: *const c_char,
    output_path: *const c_char,
    config: *const ConvertConfig,
) -> ConversionResult {
    let (oppo_compat, oppo_camera_tail, apple_photographic_styles, wants_styles3, apple_portrait) =
        if config.is_null() {
            let oppo_compat = OppoCompat::Off;
            (
                oppo_compat,
                OppoCameraTail::default_for_compat(oppo_compat),
                false,
                false,
                false,
            )
        } else {
            let oppo_compat = OppoCompat::from_u8(unsafe { (*config).oppo_compat });
            let tail_value = unsafe { (*config).oppo_camera_tail };
            let styles_mode = unsafe { (*config).apple_photographic_styles };
            (
                oppo_compat,
                OppoCameraTail::resolve(tail_value, oppo_compat),
                styles_mode != 0,
                styles_mode >= 2,
                unsafe { (*config).apple_portrait != 0 },
            )
        };

    let input = match unsafe { CStr::from_ptr(input_path) }.to_str() {
        Ok(p) => p,
        Err(_) => {
            return ConversionResult {
                success: false,
                mode: ptr::null_mut(),
                family: ptr::null_mut(),
                edr_scale: 0.0,
                gain_map_max: 0.0,
                error_message: CString::new("input path is not valid UTF-8")
                    .unwrap()
                    .into_raw(),
            };
        }
    };
    let output = match unsafe { CStr::from_ptr(output_path) }.to_str() {
        Ok(p) => p,
        Err(_) => {
            return ConversionResult {
                success: false,
                mode: ptr::null_mut(),
                family: ptr::null_mut(),
                edr_scale: 0.0,
                gain_map_max: 0.0,
                error_message: CString::new("output path is not valid UTF-8")
                    .unwrap()
                    .into_raw(),
            };
        }
    };

    // Create the output parent directory before writing, matching Swift's
    // `ensureDirectory(parentURL)`. Without this, clearing the output folder
    // while the app keeps its path breaks every later conversion with
    // "write error: No such file or directory".
    if let Some(parent) = std::path::Path::new(output).parent() {
        if !parent.as_os_str().is_empty() {
            if let Err(e) = std::fs::create_dir_all(parent) {
                return ConversionResult {
                    success: false,
                    mode: ptr::null_mut(),
                    family: ptr::null_mut(),
                    edr_scale: 0.0,
                    gain_map_max: 0.0,
                    error_message: CString::new(format!("cannot create output directory: {e}"))
                        .unwrap()
                        .into_raw(),
                };
            }
        }
    }

    // 1. Read source HEIC bytes before parsing. This permits a clear rejection
    // for already-lossy ISO inputs instead of attempting an invalid promotion.
    let source = match std::fs::read(input) {
        Ok(d) => d,
        Err(e) => {
            return ConversionResult {
                success: false,
                mode: ptr::null_mut(),
                family: ptr::null_mut(),
                edr_scale: 0.0,
                gain_map_max: 0.0,
                error_message: CString::new(format!("cannot read input: {e}"))
                    .unwrap()
                    .into_raw(),
            };
        }
    };

    // A standard ISO 21496-1 HDR HEIC already is the ISO form: nothing is
    // decoded, re-encoded or promoted, so the lossy-promotion guard below
    // does not apply to it. Photographic Styles are added around its untouched
    // HDR graph, and a request that keeps its content publishes the file as it
    // is. A request that would change the content, or a `tmap` item without a
    // usable HDR graph, fails here instead of dropping to an SDR rebuild.
    match iso_source::classify(&source) {
        iso_source::IsoSource::Unusable(reason) => return conversion_failure(reason),
        iso_source::IsoSource::Hdr(ref meta) => {
            return match iso_source::action(
                meta,
                apple_photographic_styles,
                wants_styles3,
                apple_portrait,
                oppo_compat,
            ) {
                Err(reason) => conversion_failure(reason.to_string()),
                Ok(iso_source::IsoAction::AddStyles) => {
                    add_styles_to_iso_source(&source, &meta, output, wants_styles3)
                }
                Ok(iso_source::IsoAction::OppoCompat) => {
                    convert_iso_to_oppo_compat(&source, oppo_compat, output)
                }
                Ok(iso_source::IsoAction::Export) => export_iso_source(input, &source, output),
            };
        }
        iso_source::IsoSource::Other => {}
    }

    if apple_portrait {
        if let Some(reason) =
            portrait_depth::oppo_portrait_rejection(&source, &container::tail_entry_names(&source))
        {
            return conversion_failure(reason.message.to_string());
        }
    }

    let gain_map_444 = isobmff_write::allow_gain_map_444(
        oppo_compat,
        !config.is_null() && unsafe { (*config).strict_tmap == GAIN_MAP_444 },
    );
    if gain_map_444 && isobmff::has_lossy_iso_gainmap_420(&source) {
        let error = "cannot promote an existing 4:2:0 gain map to high-spec 4:4:4 because chroma information has already been discarded";
        return ConversionResult {
            success: false,
            mode: ptr::null_mut(),
            family: ptr::null_mut(),
            edr_scale: 0.0,
            gain_map_max: 0.0,
            error_message: CString::new(error).unwrap().into_raw(),
        };
    }

    // 2. Extract source metadata from the already-read bytes. Ultra HDR
    // JPEGs (OPPO Motion Photo stills, Google Ultra HDR) carry their gain
    // map via MPF instead of an OPPO tail: decode the base JPEG, re-encode
    // the primary as HEVC tiles and synthesize a source container so the
    // regular UHDR path runs unchanged.
    //
    // Portrait photos take the tail `src.image` Ultra HDR JPEG as their base
    // instead of the OPPO primary (see [portrait_src_image_base]). Both HEIC
    // and JPEG inputs can carry that tail entry; a portrait input without a
    // usable one falls through to the unchanged paths below.
    let raw_source = source;
    let mut source = raw_source.clone();
    let src_image_base = if apple_portrait {
        portrait_src_image_base(&source)
    } else {
        None
    };
    let portrait_base_origin = if src_image_base.is_some() {
        portrait::BaseOrigin::SrcImage
    } else {
        portrait::BaseOrigin::OppoPrimary
    };
    let extracted = if let Some((synth, extracted)) = src_image_base {
        source = synth;
        extracted
    } else if source.starts_with(&[0xFF, 0xD8]) {
        // A real Ultra HDR JPEG keeps its own gain map. Everything else — a
        // plain SDR JPEG — is the same non-ProXDR case as a foreign container
        // and goes through the
        // shared SDR synthesis, so the Exif and orientation handling can never
        // disagree between the two entry conditions.
        // Never silently replace a malformed HDR gain map with SDR identity,
        // even when Styles enables the ordinary SDR synthesis path.
        let parsed_jpeg = match uhdr_jpeg::parse(&source) {
            Ok(info) => info,
            Err(e) => {
                return ConversionResult {
                    success: false,
                    mode: ptr::null_mut(),
                    family: ptr::null_mut(),
                    edr_scale: 0.0,
                    gain_map_max: 0.0,
                    error_message: CString::new(format!("Ultra HDR JPEG parse: {e}"))
                        .unwrap()
                        .into_raw(),
                }
            }
        };
        let real_gain_map = matches!(parsed_jpeg,
            Some(ref info) if info.gainmap_jpeg != uhdr_jpeg::IDENTITY_GAINMAP_JPEG);
        if real_gain_map {
            let mut info = parsed_jpeg.expect("checked above");
            // Primary image in HEIF must always be 4:2:0 (Main profile) so that
            // hardware decoders (OPPO/Qualcomm/MediaTek/Apple) and parser
            // libraries (heif-oxide) can decode it properly without
            // black-screening.
            let use_420 = true;
            uhdr_jpeg::inherit_missing_exif(&mut info, input);
            let synth = match uhdr_jpeg::synthesize_source_container(&source, &info, use_420) {
                Ok(s) => s,
                Err(e) => {
                    return ConversionResult {
                        success: false,
                        mode: ptr::null_mut(),
                        family: ptr::null_mut(),
                        edr_scale: 0.0,
                        gain_map_max: 0.0,
                        error_message: CString::new(format!(
                            "Ultra HDR JPEG container synthesis: {e}"
                        ))
                        .unwrap()
                        .into_raw(),
                    };
                }
            };
            source = synth;
            container::ExtractedLhdr {
                mode: "uhdr".into(),
                meta_bytes: Vec::new(),
                meta_floats: info.meta_floats,
                gainmap_use_base_color_space: info.use_base_color_space,
                mask_data: None,
                gainmap_data: Some(info.gainmap_jpeg),
                manifest_entries: None,
            }
        } else {
            match sdr_fallback(&source, apple_photographic_styles, input) {
                Some(Ok((synth, extracted))) => {
                    source = synth;
                    extracted
                }
                Some(Err(e)) => {
                    return ConversionResult {
                        success: false,
                        mode: ptr::null_mut(),
                        family: ptr::null_mut(),
                        edr_scale: 0.0,
                        gain_map_max: 0.0,
                        error_message: CString::new(format!("SDR styles source: {e}"))
                            .unwrap()
                            .into_raw(),
                    };
                }
                None => {
                    let reason = match uhdr_jpeg::parse(&source) {
                        Err(e) => format!("Ultra HDR JPEG parse: {e}"),
                        _ => "JPEG input requires an Ultra HDR gain map (MPF); plain JPEG is not supported".to_string(),
                    };
                    return ConversionResult {
                        success: false,
                        mode: ptr::null_mut(),
                        family: ptr::null_mut(),
                        edr_scale: 0.0,
                        gain_map_max: 0.0,
                        error_message: CString::new(reason).unwrap().into_raw(),
                    };
                }
            }
        }
    } else if huawei_heic::inspect_bytes(&source).is_huawei_hdr {
        // Huawei HDR already carries its own gain map. LHDR/UHDR tails are the
        // OPPO container, so they are not searched here. Photographic Styles
        // decode the picture and rebuild a standard container around it.
        match sdr_fallback(&source, apple_photographic_styles, input) {
            Some(Ok((synth, extracted))) => {
                source = synth;
                extracted
            }
            Some(Err(sdr_err)) => {
                return ConversionResult {
                    success: false,
                    mode: ptr::null_mut(),
                    family: ptr::null_mut(),
                    edr_scale: 0.0,
                    gain_map_max: 0.0,
                    error_message: CString::new(format!(
                        "Huawei HDR Photographic Styles decode failed: {sdr_err}"
                    ))
                    .unwrap()
                    .into_raw(),
                };
            }
            None => {
                return ConversionResult {
                    success: false,
                    mode: ptr::null_mut(),
                    family: ptr::null_mut(),
                    edr_scale: 0.0,
                    gain_map_max: 0.0,
                    error_message: CString::new("Huawei HDR is not an OPPO LHDR/UHDR container")
                        .unwrap()
                        .into_raw(),
                };
            }
        }
    } else {
        match container::extract_lhdr_from_bytes(&source) {
            Ok(e) => e,
            Err(e) => {
                // Not a ProXDR container: there is no gain map to convert. When
                // Apple Photographic Styles are requested we still need the
                // styles scaffold, and the scaffold needs a standard container
                // — so decode the image in Rust and rebuild one around it
                // instead of failing. Without styles there is nothing to do for
                // a foreign SDR photo, so the original error stands.
                match sdr_fallback(&source, apple_photographic_styles, input) {
                    Some(Ok((synth, extracted))) => {
                        source = synth;
                        extracted
                    }
                    Some(Err(sdr_err)) => {
                        return ConversionResult {
                            success: false,
                            mode: ptr::null_mut(),
                            family: ptr::null_mut(),
                            edr_scale: 0.0,
                            gain_map_max: 0.0,
                            error_message: CString::new(format!(
                                "{e} (SDR styles source: {sdr_err})"
                            ))
                            .unwrap()
                            .into_raw(),
                        };
                    }
                    None => {
                        return ConversionResult {
                            success: false,
                            mode: ptr::null_mut(),
                            family: ptr::null_mut(),
                            edr_scale: 0.0,
                            gain_map_max: 0.0,
                            error_message: CString::new(e).unwrap().into_raw(),
                        };
                    }
                }
            }
        }
    };

    let family = if extracted.meta_floats[0] >= 3.0 || extracted.mode == "uhdr" {
        "x7"
    } else {
        "x6"
    };

    // 3. Route to UHDR or LHDR path. Styles is a post-processor over the
    // normal Rust ISO output, so render the base into a private sibling file
    // first and publish the styled graph only after it succeeds.
    let standard_output = if apple_photographic_styles || apple_portrait {
        format!("{output}.apple-features-base-{}.heic", std::process::id())
    } else {
        output.to_string()
    };
    let result = if extracted.mode == "uhdr" {
        convert_uhdr(
            &extracted,
            &source,
            &standard_output,
            oppo_compat,
            oppo_camera_tail,
            gain_map_444,
        )
    } else {
        convert_lhdr(
            &extracted,
            &source,
            &standard_output,
            oppo_compat,
            oppo_camera_tail,
        )
    };

    match result {
        Ok((edr, gm_max)) => {
            if apple_portrait {
                let base = match std::fs::read(&standard_output) {
                    Ok(data) => data,
                    Err(error) => {
                        let _ = std::fs::remove_file(&standard_output);
                        return ConversionResult {
                            success: false,
                            mode: ptr::null_mut(),
                            family: ptr::null_mut(),
                            edr_scale: 0.0,
                            gain_map_max: 0.0,
                            error_message: CString::new(format!(
                                "read Rust Portrait base output: {error}"
                            ))
                            .unwrap()
                            .into_raw(),
                        };
                    }
                };
                match portrait::run_portrait(&raw_source, &base, portrait_base_origin) {
                    Ok(portraited) => {
                        if let Err(error) = crate::live_photo_publish::publish_replacing_file(
                            std::path::Path::new(&standard_output),
                            &portraited,
                        ) {
                            let _ = std::fs::remove_file(&standard_output);
                            return ConversionResult {
                                success: false,
                                mode: ptr::null_mut(),
                                family: ptr::null_mut(),
                                edr_scale: 0.0,
                                gain_map_max: 0.0,
                                error_message: CString::new(format!(
                                    "write Rust Portrait output: {error}"
                                ))
                                .unwrap()
                                .into_raw(),
                            };
                        }
                    }
                    Err(error) => {
                        let _ = std::fs::remove_file(&standard_output);
                        return ConversionResult {
                            success: false,
                            mode: ptr::null_mut(),
                            family: ptr::null_mut(),
                            edr_scale: 0.0,
                            gain_map_max: 0.0,
                            error_message: CString::new(format!("Rust Apple Portrait: {error}"))
                                .unwrap()
                                .into_raw(),
                        };
                    }
                }
            }
            if apple_photographic_styles {
                // Path 3 of the gain-map feasibility note: hand the already
                // reconstructed gain-map plane to the thumbnail generator so
                // the Apple Log codes carry HDR headroom without decoding the
                // HEVC-coded tmap gain map.
                let gain_map = match thumbnail_gain_map(&extracted, &source) {
                    Ok(gain_map) => gain_map,
                    Err(error) => {
                        let _ = std::fs::remove_file(&standard_output);
                        return ConversionResult {
                            success: false,
                            mode: ptr::null_mut(),
                            family: ptr::null_mut(),
                            edr_scale: 0.0,
                            gain_map_max: 0.0,
                            error_message: CString::new(error).unwrap().into_raw(),
                        };
                    }
                };
                if let Err(error) =
                    finalize_native_styles(&standard_output, output, gain_map.as_ref())
                {
                    let _ = std::fs::remove_file(&standard_output);
                    return ConversionResult {
                        success: false,
                        mode: ptr::null_mut(),
                        family: ptr::null_mut(),
                        edr_scale: 0.0,
                        gain_map_max: 0.0,
                        error_message: CString::new(error).unwrap().into_raw(),
                    };
                }
            } else if apple_portrait {
                if let Err(error) = std::fs::rename(&standard_output, output) {
                    let _ = std::fs::remove_file(&standard_output);
                    return ConversionResult {
                        success: false,
                        mode: ptr::null_mut(),
                        family: ptr::null_mut(),
                        edr_scale: 0.0,
                        gain_map_max: 0.0,
                        error_message: CString::new(format!(
                            "publish Rust Portrait output: {error}"
                        ))
                        .unwrap()
                        .into_raw(),
                    };
                }
            }
            ConversionResult {
                success: true,
                mode: CString::new(extracted.mode.as_str()).unwrap().into_raw(),
                family: CString::new(family).unwrap().into_raw(),
                edr_scale: edr as f64,
                gain_map_max: gm_max as f64,
                error_message: ptr::null_mut(),
            }
        }
        Err(e) => {
            if apple_photographic_styles || apple_portrait {
                let _ = std::fs::remove_file(&standard_output);
            }
            ConversionResult {
                success: false,
                mode: ptr::null_mut(),
                family: ptr::null_mut(),
                edr_scale: 0.0,
                gain_map_max: 0.0,
                error_message: CString::new(e).unwrap().into_raw(),
            }
        }
    }
}

/// Decide whether the stored gain map lives in the presentation frame.
///
/// Mirrors the writer's `primary_is_presentation_oriented` rule: EXIF
/// orientation non-normal **and** the primary's transform chain being exactly
/// a zero-turn `irot` (no `imir`) means the tiles are already
/// presentation-oriented, so the gain map was oriented to that frame too.
fn gain_map_needs_orientation(
    orientation: exif::ExifOrientation,
    primary_transform_is_zero_rotation: bool,
) -> bool {
    !matches!(orientation, exif::ExifOrientation::Normal) && primary_transform_is_zero_rotation
}

/// Orientation the stored gain map needs to match the decoded thumbnail base.
///
/// The writer keeps the gain map in the primary's storage orientation, and
/// orients it to the presentation frame only when the primary tiles are already
/// presentation-oriented (EXIF orientation non-normal **and** a transform chain
/// that is just a zero-turn `irot`). The linear thumbnail decodes the
/// presentation-oriented base and un-rotates it with `irot`, so for that same
/// case the in-memory gain-map plane has to be oriented here too; otherwise a
/// rotated source would apply the gain map along the wrong axes.
fn gain_map_plane_orientation(source: &[u8]) -> Option<exif::ExifOrientation> {
    let meta = isobmff::parse_source_meta(source).ok()?;
    let idat = isobmff::find_idat_box(source);
    let orientation =
        exif::read_heif_exif_orientation(source, &meta.items, &meta.iloc_entries, idat.as_ref())
            .ok()?;
    if matches!(orientation, exif::ExifOrientation::Normal) {
        return None;
    }
    let zero_rotation = meta
        .ipma_entries
        .iter()
        .find(|entry| entry.item_id == meta.primary_id)
        .is_some_and(|entry| {
            isobmff_write::transform_chain_is_zero_rotation(entry.associations.iter().filter_map(
                |(index, _)| {
                    meta.props.iter().find(|property| {
                        property.index == *index
                            && (property.ptype == "irot" || property.ptype == "imir")
                    })
                },
            ))
        });
    if gain_map_needs_orientation(orientation, zero_rotation) {
        Some(orientation)
    } else {
        None
    }
}

/// Apply [`gain_map_plane_orientation`] to a single-channel gain plane.
fn orient_gain_plane(
    luma: Vec<u8>,
    width: u32,
    height: u32,
    orientation: Option<exif::ExifOrientation>,
) -> (Vec<u8>, u32, u32) {
    let Some(orientation) = orientation else {
        return (luma, width, height);
    };
    match isobmff_write::orient_gainmap_pixels(&luma, width, height, 1, width as usize, orientation)
    {
        Ok(oriented) => oriented,
        Err(_) => (luma, width, height),
    }
}

/// Build the gain-map plane for the linear thumbnail from data the conversion
/// pipeline already decoded ("path 3" of the gain-map feasibility note): the
/// UHDR gain-map JPEG (kept per-channel RGB — never collapsed to luma), or
/// the LHDR mask run through the same knee reconstruction the writer uses.
///
/// `Ok(None)` only when the source carries no gain data at all (a genuine
/// SDR thumbnail). When gain data is present but unusable the Err names the
/// failing stage, so an HDR Styles request cannot silently publish an SDR
/// preview (plan 0.5.0-C2).
fn thumbnail_gain_map(
    extracted: &container::ExtractedLhdr,
    source: &[u8],
) -> Result<Option<linear_thumbnail::OwnedGainMap>, String> {
    let orientation = gain_map_plane_orientation(source);
    if let Some(gainmap_jpeg) = extracted.gainmap_data.as_deref() {
        let (rgb, width, height) = jpeg_decode::decode_jpeg_to_rgb(gainmap_jpeg)
            .map_err(|e| format!("linear thumb gain map: UHDR gain JPEG decode: {e}"))?;
        if width == 0 || height == 0 || rgb.len() % 3 != 0 {
            return Err("linear thumb gain map: UHDR gain JPEG has invalid geometry".into());
        }
        let info = iso21496::parse_oppo_uhdr_info(&extracted.meta_floats)
            .map_err(|e| format!("linear thumb gain map: UHDR metadata: {e}"))?;
        let max_gain = info.ratio_max.iter().copied().fold(f32::MIN, f32::max);
        if !(max_gain > 1.0) || !max_gain.is_finite() {
            return Ok(None);
        }
        let meta = iso21496::build_iso_metadata_from_uhdr(&extracted.meta_floats)
            .map_err(|e| format!("linear thumb gain map: UHDR metadata: {e}"))?;
        let (rgb, width, height) = match orientation {
            Some(orient) => isobmff_write::orient_gainmap_pixels(
                &rgb,
                width,
                height,
                3,
                width as usize * 3,
                orient,
            )
            .unwrap_or((rgb, width, height)),
            None => (rgb, width, height),
        };
        let samples: Vec<u16> = rgb.into_iter().map(u16::from).collect();
        return linear_thumbnail::OwnedGainMap::from_iso_meta(samples, width, height, 3, 8, &meta)
            .map(Some)
            .map_err(|e| format!("linear thumb gain map: {e}"));
    }
    if let Some(mask_jpeg) = extracted.mask_data.as_deref() {
        let (mask_pixels, width, height) = jpeg_decode::decode_jpeg_to_gray(mask_jpeg)
            .map_err(|e| format!("linear thumb gain map: LHDR mask JPEG decode: {e}"))?;
        if width == 0 || height == 0 {
            return Err("linear thumb gain map: LHDR mask has invalid geometry".into());
        }
        let edr = edr::edr_scale_calculator(&extracted.meta_floats);
        if !(edr > 1.0) || !edr.is_finite() {
            return Ok(None);
        }
        let version = extracted.meta_floats.first().copied().unwrap_or(3.0);
        let luma = gainmap::reconstruct(
            &mask_pixels,
            width as usize,
            height as usize,
            width as usize,
            edr,
            version,
        );
        let (luma, width, height) = orient_gain_plane(luma, width, height, orientation);
        let meta = iso21496::build_iso_metadata(edr);
        let samples: Vec<u16> = luma.into_iter().map(u16::from).collect();
        return linear_thumbnail::OwnedGainMap::from_iso_meta(samples, width, height, 1, 8, &meta)
            .map(Some)
            .map_err(|e| format!("linear thumb gain map: {e}"));
    }
    Ok(None)
}

fn finalize_native_styles(
    base_path: &str,
    output_path: &str,
    gain_map: Option<&linear_thumbnail::OwnedGainMap>,
) -> Result<(), String> {
    let base =
        std::fs::read(base_path).map_err(|e| format!("read Rust Styles base output: {e}"))?;
    let plane = gain_map.map(|owned| owned.plane());
    let styled = styles_native::styles_native_with_gain_map(&base, plane.as_ref())
        .map_err(|e| format!("Rust Photographic Styles: {e}"))?;
    crate::live_photo_publish::publish_replacing_file(std::path::Path::new(output_path), &styled)
        .map_err(|e| format!("write Rust Photographic Styles output: {e}"))?;
    std::fs::remove_file(base_path).map_err(|e| format!("remove Styles base output: {e}"))?;
    Ok(())
}

/// Build the portrait conversion base from the OPPO tail `src.image` entry.
///
/// The OPPO portrait primary is the already blur-rendered portrait result, so
/// Photos can never recover the clear original or re-render the depth from a
/// wider aperture. `src.image` is the clear, un-blurred Ultra HDR JPEG the
/// camera stored before rendering (primary JPEG + its own MPF GainMap), so the
/// standard Ultra HDR JPEG path consumes it unchanged: no new JPEG/HEVC
/// pipeline, and no OPPO-primary pixel or gain-map data is reused.
///
/// Returns the synthesized source container plus its extracted UHDR metadata,
/// or `None` when there is no usable Ultra HDR `src.image` (entry missing,
/// plain JPEG, unparsable) — the caller then keeps the OPPO primary exactly as
/// before. `XDREMUX_PORTRAIT_OPPO_BASE=1` forces that previous behaviour for
/// A/B testing.
fn portrait_src_image_base(source: &[u8]) -> Option<(Vec<u8>, container::ExtractedLhdr)> {
    if std::env::var("XDREMUX_PORTRAIT_OPPO_BASE")
        .map(|v| v == "1")
        .unwrap_or(false)
    {
        return None;
    }
    let src_image = container::extract_tail_entry(source, "src.image")?;
    let info = match uhdr_jpeg::parse(&src_image) {
        Ok(Some(info)) => info,
        Ok(None) => {
            eprintln!(
                "portrait: src.image carries no Ultra HDR gain map; keeping the OPPO primary base"
            );
            return None;
        }
        Err(e) => {
            eprintln!(
                "portrait: src.image Ultra HDR parse failed ({e}); keeping the OPPO primary base"
            );
            return None;
        }
    };
    // Same 4:2:0 requirement as the standalone JPEG path: a HEIF primary must
    // be Main profile 4:2:0 for hardware decoders and heif-oxide.
    let synth = match uhdr_jpeg::synthesize_source_container(&src_image, &info, true) {
        Ok(synth) => synth,
        Err(e) => {
            eprintln!("portrait: src.image container synthesis failed ({e}); keeping the OPPO primary base");
            return None;
        }
    };
    eprintln!(
        "portrait: base from src.image Ultra HDR JPEG ({} bytes, gain map {} bytes)",
        src_image.len(),
        info.gainmap_jpeg.len()
    );
    Some((
        synth,
        container::ExtractedLhdr {
            mode: "uhdr".into(),
            meta_bytes: Vec::new(),
            meta_floats: info.meta_floats,
            gainmap_use_base_color_space: info.use_base_color_space,
            mask_data: None,
            gainmap_data: Some(info.gainmap_jpeg),
            manifest_entries: None,
        },
    ))
}

/// Publish a standard ISO HDR HEIC as it is.
///
/// Every payload, property and reference the source carries is what the output
/// gets, so its primary image, gain map and tone map stay byte-for-byte. The
/// publication is the transactional one: a target that already exists is
/// replaced only after the new file is in place and has been read back, and
/// an entry that is the input itself is left alone.
fn export_iso_source(input: &str, source: &[u8], output: &str) -> ConversionResult {
    progress::set_progress(4, 1, 1); // assemble: nothing to decode or encode
    let target = std::path::Path::new(output);
    let is_the_input = match (std::fs::canonicalize(input), std::fs::canonicalize(target)) {
        (Ok(from), Ok(to)) => from == to,
        _ => false,
    };
    if !is_the_input {
        if let Err(e) = crate::live_photo_publish::publish_replacing_file(target, source) {
            return conversion_failure(format!("write ISO HEIC output: {e}"));
        }
    }
    progress::set_progress(0, 0, 0); // done
    ConversionResult {
        success: true,
        mode: CString::new("iso").unwrap().into_raw(),
        family: CString::new("iso").unwrap().into_raw(),
        edr_scale: 0.0,
        gain_map_max: 0.0,
        error_message: ptr::null_mut(),
    }
}

fn convert_iso_to_oppo_compat(
    source: &[u8],
    oppo_compat: exif::OppoCompat,
    output: &str,
) -> ConversionResult {
    progress::set_progress(1, 0, 1);
    let iso_meta = match isobmff_write::write_iso_oppo_compat_output(source, oppo_compat, output) {
        Ok(meta) => meta,
        Err(e) => return conversion_failure(format!("ISO to OPPO HEIC: {e}")),
    };
    progress::set_progress(0, 0, 0);
    let gain_map_max = iso_meta
        .gain_map_max
        .iter()
        .copied()
        .fold(0.0_f32, f32::max);
    let edr_scale = 2.0_f32.powf(iso_meta.hdr_capacity_max.max(0.0));
    ConversionResult {
        success: true,
        mode: CString::new("iso").unwrap().into_raw(),
        family: CString::new("iso").unwrap().into_raw(),
        edr_scale: f64::from(edr_scale),
        gain_map_max: f64::from(gain_map_max),
        error_message: ptr::null_mut(),
    }
}

fn conversion_failure(message: String) -> ConversionResult {
    ConversionResult {
        success: false,
        mode: ptr::null_mut(),
        family: ptr::null_mut(),
        edr_scale: 0.0,
        gain_map_max: 0.0,
        error_message: CString::new(message).unwrap().into_raw(),
    }
}

/// Add Photographic Styles to a finished ISO HDR HEIC, keeping its HDR graph.
///
/// The linear thumbnail is generated without the gain map (its plane is not
/// decoded back out of the HEVC-coded item), so the Styles preview carries no
/// HDR headroom; the primary image and gain map themselves are untouched.
/// When the source already carries Styles 2 (`styleMetadata`) without Styles 3
/// (`texture_styles` / 2026 semantic mattes) and `wants_styles3` is set, the
/// existing HDR + Styles 2 container is kept intact so callers can append
/// Styles 3 layers on top without rejecting or stacking a second Styles graph.
fn add_styles_to_iso_source(
    source: &[u8],
    meta: &isobmff::ParsedMeta,
    output: &str,
    wants_styles3: bool,
) -> ConversionResult {
    if let Some(reason) = iso_source::styles_refusal(meta, wants_styles3) {
        return conversion_failure(reason.into());
    }
    if isobmff::primary_tone_map(meta).is_none() {
        return conversion_failure("source has no valid primary tone-map relationship".into());
    }
    let styled = if photographic_styles_item(meta).is_some() {
        Ok(source.to_vec())
    } else {
        styles_native::styles_native_preserving_hdr(source)
    };
    let styled = match styled {
        Ok(bytes) => bytes,
        Err(e) => return conversion_failure(format!("Rust Photographic Styles: {e}")),
    };
    if let Err(e) =
        crate::live_photo_publish::publish_replacing_file(std::path::Path::new(output), &styled)
    {
        return conversion_failure(format!("write Rust Photographic Styles output: {e}"));
    }
    ConversionResult {
        success: true,
        mode: CString::new("iso").unwrap().into_raw(),
        family: CString::new("iso").unwrap().into_raw(),
        edr_scale: 0.0,
        gain_map_max: 0.0,
        error_message: ptr::null_mut(),
    }
}

fn convert_lhdr(
    extracted: &container::ExtractedLhdr,
    source: &[u8],
    output: &str,
    oppo_compat: OppoCompat,
    oppo_camera_tail: OppoCameraTail,
) -> Result<(f32, f32), String> {
    progress::set_progress(1, 0, 0); // extract

    let edr = edr::edr_scale_calculator(&extracted.meta_floats);

    let mask_data = extracted
        .mask_data
        .as_ref()
        .ok_or_else(|| "no mask JPEG in extracted LHDR data".to_string())?;

    progress::set_progress(2, 0, 0); // decode JPEG
    let (mask_pixels, mask_w, mask_h) = jpeg_decode::decode_jpeg_to_gray(mask_data)
        .map_err(|e| format!("mask JPEG decode failed: {e}"))?;

    progress::set_progress(4, 1, 1); // assemble
    isobmff_write::write_lhdr_iso_output(
        source,
        &mask_pixels,
        mask_w,
        mask_h,
        &extracted.meta_floats,
        edr,
        oppo_compat,
        oppo_camera_tail,
        output,
    )?;

    progress::set_progress(0, 0, 0); // done
    let gm_max = if edr > 1.0 { edr.log2() } else { 0.0 };
    Ok((edr, gm_max))
}

fn convert_uhdr(
    extracted: &container::ExtractedLhdr,
    source: &[u8],
    output: &str,
    oppo_compat: OppoCompat,
    oppo_camera_tail: OppoCameraTail,
    gain_map_444: bool,
) -> Result<(f32, f32), String> {
    progress::set_progress(1, 0, 0); // extract

    let gainmap_jpeg = extracted
        .gainmap_data
        .as_ref()
        .ok_or_else(|| "no gainmap JPEG in extracted UHDR data".to_string())?;

    progress::set_progress(2, 0, 0); // decode JPEG

    progress::set_progress(4, 1, 1); // assemble
    isobmff_write::write_uhdr_iso_output_with_color_space(
        source,
        gainmap_jpeg,
        &extracted.meta_floats,
        extracted.gainmap_use_base_color_space,
        gain_map_444,
        oppo_compat,
        oppo_camera_tail,
        output,
    )?;

    progress::set_progress(0, 0, 0); // done
    let scale = if extracted.meta_floats.len() >= 19 {
        extracted.meta_floats[18]
    } else {
        1.0
    };
    let ratio_max = if extracted.meta_floats.len() >= 7 {
        extracted.meta_floats[4]
            .max(extracted.meta_floats[5])
            .max(extracted.meta_floats[6])
    } else {
        1.0
    };
    let gm_max = if ratio_max > 0.0 {
        ratio_max.log2()
    } else {
        0.0
    };
    Ok((scale, gm_max))
}

// ---------------------------------------------------------------------------
// FFI: hardware-encoding split (prepare → Dart encodes tiles → assemble)
// ---------------------------------------------------------------------------

/// Result of `xdremux_prepare_tiles`. All pointers are owned by Rust and must
/// be released with `xdremux_free_prepared`.
#[repr(C)]
pub struct PreparedTilesResult {
    pub success: bool,
    pub opaque: *mut std::os::raw::c_void,
    pub tile_data: *mut u8,
    pub tile_data_len: usize,
    pub tile_w: u32,
    pub tile_h: u32,
    pub tile_count: u32,
    pub error_message: *mut c_char,
}

/// `xdremux_convert_impl` internals reuse `progress::begin_progress` per-call.
/// These split helpers accept an explicit `handle` from the caller so the UI
/// can poll real per-tile progress across the Dart-side MediaCodec loop.
#[no_mangle]
pub extern "C" fn xdremux_prepare_tiles(
    input_path: *const c_char,
    config: *const ConvertConfig,
    handle: u32,
) -> PreparedTilesResult {
    ffi_guard::catch_or_else(prepared_tiles_failed, || {
        xdremux_prepare_tiles_impl(input_path, config, handle)
    })
}

fn prepared_tiles_failed() -> PreparedTilesResult {
    PreparedTilesResult {
        success: false,
        opaque: ptr::null_mut(),
        tile_data: ptr::null_mut(),
        tile_data_len: 0,
        tile_w: 0,
        tile_h: 0,
        tile_count: 0,
        error_message: crate::ffi_string(Some(ffi_guard::PANIC_MESSAGE)),
    }
}

fn xdremux_prepare_tiles_impl(
    input_path: *const c_char,
    config: *const ConvertConfig,
    handle: u32,
) -> PreparedTilesResult {
    let fail = PreparedTilesResult {
        success: false,
        opaque: ptr::null_mut(),
        tile_data: ptr::null_mut(),
        tile_data_len: 0,
        tile_w: 0,
        tile_h: 0,
        tile_count: 0,
        error_message: ptr::null_mut(),
    };
    let (oppo_compat, tail_policy) = if config.is_null() {
        let c = OppoCompat::Off;
        (c, OppoCameraTail::default_for_compat(c))
    } else {
        let c = OppoCompat::from_u8(unsafe { (*config).oppo_compat });
        (
            c,
            OppoCameraTail::resolve(unsafe { (*config).oppo_camera_tail }, c),
        )
    };
    let input = match ffi_guard::borrow_cstr(input_path) {
        Some(p) => p,
        None => {
            return PreparedTilesResult {
                error_message: CString::new("input path is missing or not valid UTF-8")
                    .unwrap()
                    .into_raw(),
                ..fail
            };
        }
    };

    if handle != 0 {
        progress::begin_progress_with(handle);
    }

    progress::set_progress(1, 0, 0); // extract

    let result = (|| -> Result<(PreparedOutput, Vec<u8>), String> {
        let source = std::fs::read(input).map_err(|e| format!("cannot read input: {e}"))?;
        let (source, extracted) = if source.starts_with(&[0xFF, 0xD8]) {
            let mut info = uhdr_jpeg::parse(&source)?
                .ok_or_else(|| "JPEG lacks an Ultra HDR gain map".to_string())?;
            uhdr_jpeg::inherit_missing_exif(&mut info, input);
            let synth = uhdr_jpeg::synthesize_source_container(&source, &info, false)?;
            let ext = container::ExtractedLhdr {
                mode: "uhdr".into(),
                meta_bytes: Vec::new(),
                meta_floats: info.meta_floats,
                gainmap_use_base_color_space: info.use_base_color_space,
                mask_data: None,
                gainmap_data: Some(info.gainmap_jpeg),
                manifest_entries: None,
            };
            (synth, ext)
        } else {
            let ext = extract_lhdr_or_uhdr_from_bytes(&source)?;
            (source, ext)
        };
        if extracted.mode == "uhdr" {
            let gm = extracted
                .gainmap_data
                .as_ref()
                .ok_or("no gainmap JPEG in UHDR data")?;
            progress::set_progress(2, 0, 0); // decode JPEG
            isobmff_write::prepare_uhdr_tiles_with_color_space(
                &source,
                gm,
                &extracted.meta_floats,
                extracted.gainmap_use_base_color_space,
                oppo_compat,
                tail_policy,
            )
        } else {
            let mask = extracted
                .mask_data
                .as_ref()
                .ok_or("no mask JPEG in extracted LHDR data")?;
            progress::set_progress(2, 0, 0); // decode JPEG
            let (mp, mw, mh) = jpeg_decode::decode_jpeg_to_gray(mask)
                .map_err(|e| format!("mask JPEG decode failed: {e}"))?;
            let edr = edr::edr_scale_calculator(&extracted.meta_floats);
            isobmff_write::prepare_lhdr_tiles(
                &source,
                &mp,
                mw,
                mh,
                &extracted.meta_floats,
                edr,
                oppo_compat,
                tail_policy,
            )
        }
    })();

    if handle != 0 {
        progress::end_progress();
    }

    match result {
        Ok((prepared, yuv)) => {
            let tile_count = (prepared.rows * prepared.cols) as u32;
            let mut yuv_box = yuv.into_boxed_slice();
            let tile_data = yuv_box.as_mut_ptr();
            let tile_data_len = yuv_box.len();
            std::mem::forget(yuv_box);
            let opaque = Box::into_raw(Box::new(prepared)) as *mut std::os::raw::c_void;
            PreparedTilesResult {
                success: true,
                opaque,
                tile_data,
                tile_data_len,
                tile_w: 512,
                tile_h: 512,
                tile_count,
                error_message: ptr::null_mut(),
            }
        }
        Err(e) => PreparedTilesResult {
            error_message: CString::new(e).unwrap().into_raw(),
            ..fail
        },
    }
}

/// Free a `PreparedTilesResult` returned by `xdremux_prepare_tiles`.
#[no_mangle]
pub unsafe extern "C" fn xdremux_free_prepared(result: PreparedTilesResult) {
    if !result.tile_data.is_null() && result.tile_data_len > 0 {
        unsafe {
            let slice = std::slice::from_raw_parts_mut(result.tile_data, result.tile_data_len);
            drop(Box::from_raw(slice));
        }
    }
    if !result.opaque.is_null() {
        unsafe {
            drop(Box::from_raw(result.opaque as *mut PreparedOutput));
        }
    }
    if !result.error_message.is_null() {
        unsafe {
            drop(CString::from_raw(result.error_message));
        }
    }
}

/// Assemble the final HEIC from externally-encoded tile byte-streams.
///
/// `tile_streams` points to `tile_count` elements; each is a null-terminated
/// list of pointers to byte-stream HEVC NAL data with per-stream lengths in
/// `tile_lengths`. Returns a `ConversionResult` like `xdremux_convert`.
#[no_mangle]
pub unsafe extern "C" fn xdremux_assemble_tiles(
    opaque: *mut std::os::raw::c_void,
    tile_streams: *const *const c_char,
    tile_lengths: *const usize,
    tile_count: usize,
    output_path: *const c_char,
    handle: u32,
) -> ConversionResult {
    ffi_guard::catch_or_else(ffi_guard::conversion_panicked, || {
        xdremux_assemble_tiles_impl(
            opaque,
            tile_streams,
            tile_lengths,
            tile_count,
            output_path,
            handle,
        )
    })
}

fn xdremux_assemble_tiles_impl(
    opaque: *mut std::os::raw::c_void,
    tile_streams: *const *const c_char,
    tile_lengths: *const usize,
    tile_count: usize,
    output_path: *const c_char,
    handle: u32,
) -> ConversionResult {
    let fail = ConversionResult {
        success: false,
        mode: ptr::null_mut(),
        family: ptr::null_mut(),
        edr_scale: 0.0,
        gain_map_max: 0.0,
        error_message: ptr::null_mut(),
    };
    if opaque.is_null() || tile_streams.is_null() || tile_lengths.is_null() {
        return ConversionResult {
            error_message: CString::new("invalid prepared tiles handle")
                .unwrap()
                .into_raw(),
            ..fail
        };
    }
    let output = match ffi_guard::borrow_cstr(output_path) {
        Some(p) => p,
        None => {
            return ConversionResult {
                error_message: CString::new("output path is missing or not valid UTF-8")
                    .unwrap()
                    .into_raw(),
                ..fail
            };
        }
    };

    // Collect the tile streams into owned Vec<u8> for the assembler.
    let mut streams: Vec<Vec<u8>> = Vec::with_capacity(tile_count);
    for i in 0..tile_count {
        let ptr = unsafe { *tile_streams.add(i) };
        let len = unsafe { *tile_lengths.add(i) };
        if ptr.is_null() {
            return ConversionResult {
                error_message: CString::new(format!("tile {i} stream is null"))
                    .unwrap()
                    .into_raw(),
                ..fail
            };
        }
        let slice = unsafe { std::slice::from_raw_parts(ptr as *const u8, len) };
        streams.push(slice.to_vec());
    }

    if handle != 0 {
        progress::begin_progress_with(handle);
    }

    let result = (|| -> Result<(f32, f32), String> {
        let prepared = unsafe { &*(opaque as *const PreparedOutput) };
        let refs: Vec<&[u8]> = streams.iter().map(|s| s.as_slice()).collect();
        isobmff_write::assemble_prepared_tiles(prepared, &refs, output)
    })();

    if handle != 0 {
        progress::end_progress();
    }

    match result {
        Ok((edr, gm_max)) => {
            let prepared = unsafe { &*(opaque as *const PreparedOutput) };
            ConversionResult {
                success: true,
                mode: CString::new(prepared.mode_key.as_str()).unwrap().into_raw(),
                family: CString::new(prepared.family.as_str()).unwrap().into_raw(),
                edr_scale: edr as f64,
                gain_map_max: gm_max as f64,
                error_message: ptr::null_mut(),
            }
        }
        Err(e) => ConversionResult {
            error_message: CString::new(e).unwrap().into_raw(),
            ..fail
        },
    }
}

/// Report per-tile encode progress into a handle from the Dart encoding loop.
#[no_mangle]
pub extern "C" fn xdremux_progress_report(handle: u32, current: u32, total: u32) {
    progress::set_progress_for(handle, 3, current, total);
}

// ---------------------------------------------------------------------------
// FFI: verify
// ---------------------------------------------------------------------------

/// Verifies the output's `tmap` links the primary and gain-map image items.
#[no_mangle]
pub extern "C" fn xdremux_verify_output(path: *const c_char) -> bool {
    if path.is_null() {
        return false;
    }
    ffi_guard::catch_or(false, || {
        ffi_guard::borrow_cstr(path)
            .and_then(|path| std::fs::read(path).ok())
            .is_some_and(|data| verify_iso_gain_map(&data))
    })
}

/// Verifies a dual-layer ISO 21496-1 HDR JPEG output (MPF + ISO gain map).
#[no_mangle]
pub extern "C" fn xdremux_verify_hdr_jpeg_output(path: *const c_char) -> bool {
    if path.is_null() {
        return false;
    }
    ffi_guard::catch_or(false, || {
        ffi_guard::borrow_cstr(path)
            .and_then(|path| std::fs::read(path).ok())
            .is_some_and(|data| pipeline::verify_hdr_jpeg_bytes(&data))
    })
}

/// Verifies a Google Motion Photo output for `target` (`"google-heic"` or
/// `"google-jpeg"`). A `google-heic` whose still is standard ISO HDR must
/// already carry OPPO routing; Google JPEG is unchanged.
#[no_mangle]
pub extern "C" fn xdremux_verify_google_motion_photo_output(
    path: *const c_char,
    target: *const c_char,
) -> bool {
    if path.is_null() || target.is_null() {
        return false;
    }
    ffi_guard::catch_or(false, || {
        match (ffi_guard::borrow_cstr(path), ffi_guard::borrow_cstr(target)) {
            (Some(p), Some(t)) => std::fs::read(p)
                .ok()
                .is_some_and(|data| pipeline::verify_google_motion_photo_bytes(&data, t)),
            _ => false,
        }
    })
}

/// Verifies a Rust Photographic Styles output in addition to the ordinary
/// ISO gain-map structure. This remains a structural validator; Photos is the
/// final authority for edit behaviour.
#[no_mangle]
pub extern "C" fn xdremux_verify_styles_output(path: *const c_char) -> bool {
    ffi_guard::catch_or(false, || xdremux_verify_styles_output_impl(path))
}

fn xdremux_verify_styles_output_impl(path: *const c_char) -> bool {
    let path_str = match ffi_guard::borrow_cstr(path) {
        Some(s) => s,
        None => return false,
    };
    let data = match std::fs::read(path_str) {
        Ok(d) => d,
        Err(_) => return false,
    };
    verify_iso_gain_map(&data) && verify_photographic_styles(&data)
}

/// Verifies a Photographic Styles 3 output: the ISO gain-map structure, the
/// Styles 2 item of [`xdremux_verify_styles_output`], and the Styles 3 layers
/// (the `texture_styles` item and the semantic mattes).
///
/// Importers use the layers to distinguish a redo from a Styles 2 upgrade.
/// The output plan also checks the editing state before skipping a request.
#[no_mangle]
pub extern "C" fn xdremux_verify_styles3_output(path: *const c_char) -> bool {
    ffi_guard::catch_or(false, || xdremux_verify_styles3_output_impl(path))
}

fn xdremux_verify_styles3_output_impl(path: *const c_char) -> bool {
    let path_str = match ffi_guard::borrow_cstr(path) {
        Some(s) => s,
        None => return false,
    };
    let data = match std::fs::read(path_str) {
        Ok(d) => d,
        Err(_) => return false,
    };
    let meta = match isobmff::parse_source_meta(&data) {
        Ok(meta) => meta,
        Err(_) => return false,
    };
    verify_iso_gain_map(&data)
        && verify_photographic_styles(&data)
        && has_texture_styles(&meta)
        && texture_styles::has_active_semantic_mattes(&meta)
}

/// Portrait graph written by the Huawei remux. Photos already accepts this
/// file. [`xdremux_verify_portrait_output`] does not: it also requires an
/// ISO 21496-1 gain-map `auxC` and a `mimehdrgm-xmp` item, and the Huawei
/// container stores the matte XMP inside `mime` items instead.
pub fn huawei_portrait_output_ok(data: &[u8]) -> bool {
    contains_ascii(data, b"portraiteffectsmatte")
        && contains_ascii(data, b"semanticskinmatte")
        && contains_ascii(data, b"semantichairmatte")
        && contains_ascii(data, b"portraitLightingEffect")
}

/// Verifies a Rust Apple Portrait output structurally. Photos remains the
/// final authority for rendering the editable depth effect.
#[no_mangle]
pub extern "C" fn xdremux_verify_portrait_output(path: *const c_char) -> bool {
    ffi_guard::catch_or(false, || xdremux_verify_portrait_output_impl(path))
}

fn xdremux_verify_portrait_output_impl(path: *const c_char) -> bool {
    let path_str = match ffi_guard::borrow_cstr(path) {
        Some(s) => s,
        None => return false,
    };
    let data = match std::fs::read(path_str) {
        Ok(d) => d,
        Err(_) => return false,
    };
    verify_iso_gain_map(&data) && verify_portrait_graph(&data)
}

/// Huawei portrait check used by the app. See [`huawei_portrait_output_ok`].
#[no_mangle]
pub extern "C" fn xdremux_verify_huawei_portrait_output(path: *const c_char) -> bool {
    ffi_guard::catch_or(false, || xdremux_verify_huawei_portrait_output_impl(path))
}

fn xdremux_verify_huawei_portrait_output_impl(path: *const c_char) -> bool {
    let path_str = match ffi_guard::borrow_cstr(path) {
        Some(s) => s,
        None => return false,
    };
    let data = match std::fs::read(path_str) {
        Ok(d) => d,
        Err(_) => return false,
    };
    huawei_portrait_output_ok(&data)
}

fn verify_portrait_graph(data: &[u8]) -> bool {
    let meta = match isobmff::parse_source_meta(data) {
        Ok(meta) => meta,
        Err(_) => return false,
    };
    portrait_mime_items_present(&meta.items)
        && contains_ascii(data, b"portraiteffectsmatte")
        && contains_ascii(data, b"semanticskinmatte")
        && contains_ascii(data, b"semantichairmatte")
        && contains_ascii(data, b"portraitLightingEffect")
}

/// The portrait graph needs the primary `hdrgm-xmp` XMP item plus at least
/// one unnamed `mime` item (the matte XMP).
///
/// `parse_iinf` reports the four-byte item type only, so the item name has to
/// be read from the raw `infe`. The check used to compare the type with
/// `"mimehdrgm-xmp"`, the type and name folded together by the old
/// null-terminated parser, which never matches any more.
fn portrait_mime_items_present(items: &[isobmff::ItemInfo]) -> bool {
    const NAMED: &[u8] = b"mimehdrgm-xmp\0";
    let is_primary_xmp = |item: &isobmff::ItemInfo| {
        item.raw_infe
            .windows(NAMED.len())
            .any(|window| window == NAMED)
    };
    let mime = || items.iter().filter(|item| item.itype == "mime");
    mime().any(is_primary_xmp) && mime().any(|item| !is_primary_xmp(item))
}

fn contains_ascii(data: &[u8], needle: &[u8]) -> bool {
    !needle.is_empty() && data.windows(needle.len()).any(|window| window == needle)
}

fn photographic_styles_item(meta: &isobmff::ParsedMeta) -> Option<&isobmff::ItemInfo> {
    meta.items.iter().find(|item| {
        item.itype == "uri "
            && (contains_ascii(&item.raw_infe, b"styleMetadata\0")
                || contains_ascii(
                    &item.raw_infe,
                    b"tag:apple.com,2023:photo:metadata:styles\0",
                ))
    })
}

fn has_texture_styles(meta: &isobmff::ParsedMeta) -> bool {
    meta.items.iter().any(|item| {
        item.itype == "uri "
            && contains_ascii(
                &item.raw_infe,
                b"tag:apple.com,2026:photo:metadata:texture_styles\0",
            )
    })
}

fn has_semantic_mattes(data: &[u8]) -> bool {
    contains_ascii(data, semantic_mattes::SEMANTIC_MATTE_URNS[0].as_bytes())
}

fn verify_photographic_styles(data: &[u8]) -> bool {
    let meta = match isobmff::parse_source_meta(data) {
        Ok(meta) => meta,
        Err(_) => return false,
    };
    let Some(style_item) = photographic_styles_item(&meta) else {
        return false;
    };
    let Ok(payload) = iso_validate::read_item_payload(data, &meta, style_item.item_id) else {
        return false;
    };
    styles_bplist::contains_data_object(&payload, 51_840)
}

/// Primary-anchored Styles graph linkage (acceptance 0.5.0-C/D返修）:
/// following references *from the primary image*, the styleMetadata item
/// must describe `[primary, tmap]` via `cdsc`, and the linear-thumbnail
/// item (identified by its exact `auxC` URN) must link back via
/// `auxl → [primary, tmap]` with a resolvable payload, `hvcC` and a
/// positive `ispe`. Existence checks by name (the lenient recognizer)
/// cannot see these breaks — acceptance samples nometa/nolink/notype
/// each sever one link while keeping the 51,840-byte object and tag 84.
pub(crate) fn verify_styles_linkage(data: &[u8], meta: &isobmff::ParsedMeta) -> Result<(), String> {
    let (tmap, _gain) =
        isobmff::primary_tone_map(meta).ok_or("styles linkage: no primary tmap/gain pair")?;
    let primary = meta.primary_id;
    let targets = |from: u32, rtype: &str| -> Vec<u32> {
        meta.refs
            .iter()
            .filter(|r| r.from == from && r.rtype == rtype)
            .flat_map(|r| r.to.iter().copied())
            .collect()
    };
    let style_item =
        photographic_styles_item(meta).ok_or("styles linkage: no styleMetadata item")?;
    let cdsc = targets(style_item.item_id, "cdsc");
    // Native iOS 27+ (iPhone 18 Pro) captures link `styleMetadata` via `cdsc`
    // to `[primary]` alone or `[primary, tmap]`, whereas broken containers
    // (`nometa`) omit `primary` or point to auxiliary items (`gain`, `lt`).
    if !cdsc.contains(&primary) || cdsc.iter().any(|&id| id != primary && id != tmap) {
        return Err(format!(
            "styles linkage: styleMetadata item {} cdsc {cdsc:?} does not describe primary {primary} (and optional tmap {tmap})",
            style_item.item_id
        ));
    }
    let urn = b"tag:apple.com,2023:photo:aux:linearthumbnail";
    let lt_item = meta.items.iter().find(|item| {
        meta.ipma_entries
            .iter()
            .filter(|e| e.item_id == item.item_id)
            .flat_map(|e| e.associations.iter())
            .filter_map(|(index, _)| meta.props.iter().find(|p| p.index == *index))
            .any(|p| p.ptype == "auxC" && p.raw.windows(urn.len()).any(|w| w == urn))
    });
    let Some(lt_item) = lt_item else {
        return Err("styles linkage: no item with the linear-thumbnail auxC type".into());
    };
    let auxl = targets(lt_item.item_id, "auxl");
    if !auxl.contains(&primary) || !auxl.contains(&tmap) {
        return Err(format!(
            "styles linkage: linear thumbnail {} auxl {auxl:?} does not link primary {primary} and tmap {tmap}",
            lt_item.item_id
        ));
    }
    let payload = iso_validate::read_item_payload(data, meta, lt_item.item_id)
        .map_err(|e| format!("styles linkage: linear thumbnail payload: {e}"))?;
    if payload.is_empty() {
        return Err("styles linkage: linear thumbnail payload is empty".into());
    }
    let has_hvcc = meta
        .ipma_entries
        .iter()
        .find(|e| e.item_id == lt_item.item_id)
        .is_some_and(|entry| {
            entry.associations.iter().any(|(index, _)| {
                meta.props
                    .iter()
                    .find(|p| p.index == *index)
                    .is_some_and(|p| p.ptype == "hvcC")
            })
        });
    if !has_hvcc {
        return Err("styles linkage: linear thumbnail has no hvcC property".into());
    }
    Ok(())
}

enum StylesCheck {
    Reuse,
    Output,
    PortableRedo,
}

pub(crate) fn verify_photographic_styles_strict(data: &[u8], level: u8) -> Result<(), String> {
    verify_style_state(data, level, StylesCheck::Output)
}

fn verify_style_state(data: &[u8], level: u8, check: StylesCheck) -> Result<(), String> {
    if !verify_photographic_styles(data) {
        return Err(format!(
            "level {level}: missing styleMetadata item or its 51840-byte styleData object"
        ));
    }
    let meta =
        isobmff::parse_source_meta(data).map_err(|e| format!("level {level}: meta parse: {e}"))?;
    verify_styles_linkage(data, &meta).map_err(|e| format!("level {level}: {e}"))?;
    if level >= 3 && !has_texture_styles(&meta) {
        return Err("level 3: texture_styles item is missing".into());
    }
    let flags = styles_scaffold::smart_style_flags_of_heic(data)
        .map_err(|e| format!("level {level}: SmartStyle readback failed: {e}"))?
        .ok_or_else(|| format!("level {level}: MakerNote tag 84 is missing"))?;
    let get = |key: &str| flags.iter().find(|(k, _)| k == key).map(|(_, v)| v);
    // A native Styles 2 state can end at key 5. Keep the full output
    // requirements for a partial extension or an existing texture layer.
    let keys = &styles_scaffold::SMART_STYLE_REQUIRED_KEYS;
    let native_six = matches!(check, StylesCheck::Reuse)
        && level == 2
        && !has_texture_styles(&meta)
        && keys[6..].iter().all(|key| get(key).is_none());
    let required = if native_six { 6 } else { 8 };
    for key in &keys[..required] {
        let Some(value) = get(key) else {
            return Err(format!("level {level}: tag 84 key {key} is missing"));
        };
        if !value.is_number() {
            return Err(format!("level {level}: tag 84 key {key} is not numeric"));
        }
    }
    if get("0").and_then(|v| v.as_number()) != Some(1.0) {
        return Err(format!("level {level}: tag 84 key 0 must be 1"));
    }
    for key in ["8", "9", "10", "11", "12"] {
        if let Some(value) = get(key) {
            let ok = value.is_number()
                || (key == "11" && matches!(value, styles_bplist::PlistValue::Bool(_)));
            if !ok {
                return Err(format!("level {level}: tag 84 key {key} is not numeric"));
            }
        }
    }
    // Portable redo enables editing as it replaces the texture.
    if !matches!(check, StylesCheck::PortableRedo)
        && get("5").and_then(|v| v.as_number()) == Some(0.0)
    {
        return Err(format!(
            "level {level}: tag 84 key 5 disables Styles editing"
        ));
    }
    Ok(())
}

/// Whether `data` is a complete ISO HDR HEIC.
///
/// This is the same check that decides whether a file is admitted as a
/// standard ISO HDR HEIC ([`iso_source::classify`]), so a file the plan or
/// the conversion accepts verifies here, and a file that fails here — a
/// broken graph, a grid that disagrees with its tiles, a missing payload —
/// is refused before anything is published.
fn verify_iso_gain_map(data: &[u8]) -> bool {
    iso_validate::validate_gain_map_graph(data).is_ok()
}

// ---------------------------------------------------------------------------
// FFI: thumbnail extraction
// ---------------------------------------------------------------------------

/// Result of thumbnail extraction. Dart must call `xdremux_free_thumbnail`.
#[repr(C)]
#[derive(Default)]
pub struct ThumbnailResult {
    pub data: *mut u8,
    pub len: usize,
    pub success: bool,
}

/// Oriented RGBA8 gain pixels and linear display parameters for an existing
/// SDR primary. Free `rgba` once with `xdremux_free_thumbnail`.
#[repr(C)]
#[derive(Default)]
pub struct PreviewGainMap {
    pub rgba: ThumbnailResult,
    pub width: u32,
    pub height: u32,
    pub ratio_min: [f32; 3],
    pub ratio_max: [f32; 3],
    pub gamma: [f32; 3],
    pub epsilon_sdr: [f32; 3],
    pub epsilon_hdr: [f32; 3],
    pub display_sdr: f32,
    pub display_hdr: f32,
    /// 0 uses the primary's gamut. Otherwise the tmap's H.273 colour primaries.
    pub alternate_primaries: u16,
}

/// Decode only the gain plane of a HEIF file. The supplied dimensions refer
/// to the already oriented native preview, including any decoder downscaling.
#[no_mangle]
pub extern "C" fn xdremux_preview_gain_map(
    path: *const c_char,
    width: u32,
    height: u32,
) -> PreviewGainMap {
    ffi_guard::catch_or_else(PreviewGainMap::default, || {
        ffi_guard::borrow_cstr(path)
            .and_then(|path| preview::gain_map(path, width, height).ok())
            .unwrap_or_default()
    })
}

fn thumbnail_fail() -> ThumbnailResult {
    ThumbnailResult::default()
}

/// Extract an embedded JPEG thumbnail from a HEIC file.
///
/// Strategy:
/// 1. Parse ISOBMFF → find `Exif` item → read EXIF blob from mdat
/// 2. Parse TIFF/EXIF → find JPEGInterchangeFormat (tag 0x0201) in IFD1
/// 3. Return the thumbnail JPEG bytes
///
/// Falls back to scanning the file for the first embedded JPEG if EXIF
/// thumbnail is not found.
#[no_mangle]
pub extern "C" fn xdremux_extract_thumbnail(path: *const c_char) -> ThumbnailResult {
    ffi_guard::catch_or_else(thumbnail_fail, || {
        let fail = thumbnail_fail();
        let path_str = match ffi_guard::borrow_cstr(path) {
            Some(s) => s,
            None => return fail,
        };

        let data = match std::fs::read(path_str) {
            Ok(d) => d,
            Err(_) => return fail,
        };

        // Try EXIF thumbnail first
        if let Some(jpeg) = extract_exif_thumbnail(&data) {
            return return_thumbnail(jpeg);
        }

        // Fallback: scan for any embedded JPEG (e.g. gain map preview)
        if let Some(jpeg) = find_first_jpeg(&data) {
            return return_thumbnail(jpeg);
        }

        fail
    })
}

/// Additive preview API, using the existing owned buffer ABI.
#[no_mangle]
pub extern "C" fn xdremux_render_thumbnail(path: *const c_char, max_size: u32) -> ThumbnailResult {
    ffi_guard::catch_or_else(thumbnail_fail, || {
        ffi_guard::borrow_cstr(path)
            .and_then(|path| preview::render(path, max_size).ok())
            .map(return_thumbnail)
            .unwrap_or_else(thumbnail_fail)
    })
}

fn return_thumbnail(jpeg: Vec<u8>) -> ThumbnailResult {
    let len = jpeg.len();
    let mut boxed = jpeg.into_boxed_slice();
    let data = boxed.as_mut_ptr();
    std::mem::forget(boxed);
    ThumbnailResult {
        data,
        len,
        success: true,
    }
}

/// Free a `ThumbnailResult` previously returned by `xdremux_extract_thumbnail`.
#[no_mangle]
pub unsafe extern "C" fn xdremux_free_thumbnail(result: ThumbnailResult) {
    if !result.data.is_null() && result.len > 0 {
        unsafe {
            let slice = std::slice::from_raw_parts_mut(result.data, result.len);
            drop(Box::from_raw(slice));
        }
    }
}

/// Extract JPEG thumbnail from EXIF data embedded in a HEIC container.
fn extract_exif_thumbnail(data: &[u8]) -> Option<Vec<u8>> {
    let top = isobmff::parse_boxes(data, 0, data.len());
    let meta = top.iter().find(|b| &b.btype == b"meta")?;
    let meta_kids = isobmff::parse_boxes(data, meta.data_start + 4, meta.data_end);

    let iinf = meta_kids.iter().find(|b| &b.btype == b"iinf")?;
    let iloc = meta_kids.iter().find(|b| &b.btype == b"iloc")?;

    let items = isobmff::parse_iinf(data, iinf).ok()?;
    let iloc_entries = isobmff::parse_iloc(data, iloc).ok()?;

    // Find the Exif item
    let exif_item = items.iter().find(|it| it.itype == "Exif")?;
    let exif_id = exif_item.item_id;

    // Get its data location from iloc
    let iloc_entry = iloc_entries.iter().find(|e| e.item_id == exif_id)?;
    let (offset, length) = iloc_entry.extents.first()?;
    let start = *offset as usize;
    let end = start + *length as usize;
    if end > data.len() {
        return None;
    }

    let exif_blob = &data[start..end];

    // HEIC Exif item: first 4 bytes = offset to TIFF header (usually 0 or 6)
    if exif_blob.len() < 8 {
        return None;
    }
    let tiff_offset =
        u32::from_be_bytes([exif_blob[0], exif_blob[1], exif_blob[2], exif_blob[3]]) as usize;
    if tiff_offset + 8 > exif_blob.len() {
        return None;
    }
    let tiff = &exif_blob[tiff_offset..];

    // Parse TIFF header
    let little_endian = match &tiff[0..2] {
        b"II" => true,
        b"MM" => false,
        _ => return None,
    };

    let read_u16 = |buf: &[u8], pos: usize| -> u16 {
        if pos + 2 > buf.len() {
            return 0;
        }
        if little_endian {
            u16::from_le_bytes([buf[pos], buf[pos + 1]])
        } else {
            u16::from_be_bytes([buf[pos], buf[pos + 1]])
        }
    };
    let read_u32 = |buf: &[u8], pos: usize| -> u32 {
        if pos + 4 > buf.len() {
            return 0;
        }
        if little_endian {
            u32::from_le_bytes([buf[pos], buf[pos + 1], buf[pos + 2], buf[pos + 3]])
        } else {
            u32::from_be_bytes([buf[pos], buf[pos + 1], buf[pos + 2], buf[pos + 3]])
        }
    };

    // Verify TIFF magic (42)
    if read_u16(tiff, 2) != 42 {
        return None;
    }

    // Walk IFD chain: IFD0 → next IFD (IFD1 = thumbnail)
    let ifd0_offset = read_u32(tiff, 4) as usize;
    if ifd0_offset == 0 || ifd0_offset + 2 > tiff.len() {
        return None;
    }

    // Find next IFD pointer at end of IFD0
    let entry_count = read_u16(tiff, ifd0_offset) as usize;
    let next_ifd_pos = ifd0_offset + 2 + entry_count * 12;
    if next_ifd_pos + 4 > tiff.len() {
        return None;
    }
    let ifd1_offset = read_u32(tiff, next_ifd_pos) as usize;
    if ifd1_offset == 0 || ifd1_offset + 2 > tiff.len() {
        return None;
    }

    // Parse IFD1 for JPEGInterchangeFormat (0x0201) and JPEGInterchangeFormatLength (0x0202)
    let ifd1_count = read_u16(tiff, ifd1_offset) as usize;
    let mut thumb_offset: Option<u32> = None;
    let mut thumb_length: Option<u32> = None;

    for i in 0..ifd1_count {
        let entry_pos = ifd1_offset + 2 + i * 12;
        if entry_pos + 12 > tiff.len() {
            break;
        }
        let tag = read_u16(tiff, entry_pos);
        let value = read_u32(tiff, entry_pos + 8);
        match tag {
            0x0201 => thumb_offset = Some(value),
            0x0202 => thumb_length = Some(value),
            _ => {}
        }
    }

    let (t_off, t_len) = match (thumb_offset, thumb_length) {
        (Some(o), Some(l)) if o > 0 && l > 0 => (o as usize, l as usize),
        _ => return None,
    };

    if t_off + t_len > tiff.len() {
        return None;
    }

    let jpeg = &tiff[t_off..t_off + t_len];
    // Verify JPEG SOI marker
    if jpeg.len() >= 2 && jpeg[0] == 0xFF && jpeg[1] == 0xD8 {
        Some(jpeg.to_vec())
    } else {
        None
    }
}

/// Scan raw bytes for the first complete JPEG blob.
fn find_first_jpeg(data: &[u8]) -> Option<Vec<u8>> {
    let soi = b"\xff\xd8\xff";
    let mut pos = 0;
    while pos + 3 < data.len() {
        if let Some(hit) = data[pos..].windows(3).position(|w| w == soi) {
            let start = pos + hit;
            // Find EOI
            if let Some(eoi) = data[start + 3..].windows(2).position(|w| w == b"\xff\xd9") {
                let end = start + 3 + eoi + 2;
                let blob = &data[start..end];
                // Only accept reasonably-sized thumbnails (>1KB, <2MB)
                if blob.len() > 1024 && blob.len() < 2 * 1024 * 1024 {
                    return Some(blob.to_vec());
                }
            }
            pos = start + 3;
        } else {
            break;
        }
    }
    None
}

// ---------------------------------------------------------------------------
// FFI: free
// ---------------------------------------------------------------------------

/// Frees a `ConversionResult` previously returned by this library.
#[no_mangle]
pub unsafe extern "C" fn xdremux_free_result(result: ConversionResult) {
    if !result.mode.is_null() {
        unsafe {
            drop(CString::from_raw(result.mode));
        }
    }
    if !result.family.is_null() {
        unsafe {
            drop(CString::from_raw(result.family));
        }
    }
    if !result.error_message.is_null() {
        unsafe {
            drop(CString::from_raw(result.error_message));
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn portrait_mime_items_follow_four_byte_item_types() {
        let parse = |infes: &[Vec<u8>]| {
            let iinf = isobmff::make_iinf_box(0, infes);
            let header = isobmff::find_box(&iinf, b"iinf", 0, iinf.len()).expect("iinf box");
            isobmff::parse_iinf(&iinf, &header).expect("parse iinf")
        };
        let primary_xmp = isobmff::make_mime_infe_box(1, 1);
        let matte_xmp = isobmff::make_infe_box(2, "mime", 1);

        let items = parse(&[primary_xmp.clone(), matte_xmp.clone()]);
        assert!(items.iter().all(|item| item.itype == "mime"), "{items:?}");
        assert!(portrait_mime_items_present(&items));

        assert!(!portrait_mime_items_present(&parse(&[primary_xmp])));
        assert!(!portrait_mime_items_present(&parse(&[matte_xmp])));
    }

    #[test]
    fn gain_plane_orientation_follows_exif_transform() {
        // 3x2 luma plane rotated 90 degrees clockwise becomes 2x3.
        let luma = vec![1u8, 2, 3, 4, 5, 6];
        let (rotated, width, height) = orient_gain_plane(
            luma.clone(),
            3,
            2,
            Some(crate::exif::ExifOrientation::Rotate90Clockwise),
        );
        assert_eq!((width, height), (2, 3));
        assert_eq!(rotated.len(), luma.len());
        assert_ne!(rotated, luma, "rotation must reorder the pixels");

        // No orientation means the plane is passed through untouched.
        let (same, same_w, same_h) = orient_gain_plane(luma.clone(), 3, 2, None);
        assert_eq!((same_w, same_h), (3, 2));
        assert_eq!(same, luma);
    }

    #[test]
    fn gain_map_orientation_decision_matches_writer_rule() {
        use crate::exif::ExifOrientation;
        // Normal EXIF never needs the extra transform.
        assert!(!gain_map_needs_orientation(ExifOrientation::Normal, true));
        // Presentation-oriented primary (non-normal EXIF, chain = zero-turn irot).
        assert!(gain_map_needs_orientation(
            ExifOrientation::Rotate90Clockwise,
            true
        ));
        assert!(gain_map_needs_orientation(
            ExifOrientation::FlipHorizontal,
            true
        ));
        // Storage-oriented primary keeps its chain, so the gain map stays as-is.
        assert!(!gain_map_needs_orientation(
            ExifOrientation::Rotate90Clockwise,
            false
        ));
    }

    #[test]
    fn only_a_bare_zero_turn_rotation_counts_as_presentation_oriented() {
        use crate::isobmff::PropertyInfo;
        let property = |ptype: &str, raw: Vec<u8>| PropertyInfo {
            index: 1,
            ptype: ptype.to_string(),
            raw,
        };
        let irot = |turns: u8| property("irot", isobmff::make_irot_box(turns));
        let imir = property("imir", isobmff::make_imir_box(0));
        assert!(isobmff_write::transform_chain_is_zero_rotation(
            [&irot(0)].into_iter()
        ));
        assert!(!isobmff_write::transform_chain_is_zero_rotation(
            [&irot(1)].into_iter()
        ));
        assert!(!isobmff_write::transform_chain_is_zero_rotation(
            [&irot(0), &imir].into_iter()
        ));
        assert!(!isobmff_write::transform_chain_is_zero_rotation(
            [&imir, &irot(0)].into_iter()
        ));
        assert!(!isobmff_write::transform_chain_is_zero_rotation(
            [&imir].into_iter()
        ));
        assert!(!isobmff_write::transform_chain_is_zero_rotation(
            std::iter::empty()
        ));
    }

    /// Build a finished ISO HDR HEIC with non-neutral gain metadata.
    ///
    /// The LHDR mask uses monochrome tiles supported by the thumbnail decoder.
    fn iso_hdr_fixture(tag: &str) -> (Vec<u8>, std::path::PathBuf) {
        iso_hdr_fixture_with_color(tag, [80; 3])
    }

    pub(super) fn iso_hdr_fixture_with_color(
        tag: &str,
        color: [u8; 3],
    ) -> (Vec<u8>, std::path::PathBuf) {
        let dir =
            std::env::temp_dir().join(format!("xdremux_iso_styles_{tag}_{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let exif = Some(sdr_source::minimal_exif_tiff("2020:01:01 00:00:00"));
        let source = uhdr_jpeg::synthesize_source_container_from_rgb(
            &color.repeat(128 * 96),
            128,
            96,
            exif,
            true,
        )
        .unwrap();
        // 36-float LHDR block: version 3, precomputed EDR bypass (f[33]) = 4.
        let mut meta_floats = vec![0.0f32; 36];
        meta_floats[0] = 3.0;
        meta_floats[33] = 4.0;
        let extracted = container::ExtractedLhdr {
            mode: "lhdr".into(),
            meta_bytes: Vec::new(),
            meta_floats,
            gainmap_use_base_color_space: true,
            mask_data: Some(uhdr_jpeg::IDENTITY_GAINMAP_JPEG.to_vec()),
            gainmap_data: None,
            manifest_entries: None,
        };
        let base = dir.join("base.heic");
        convert_lhdr(
            &extracted,
            &source,
            base.to_str().unwrap(),
            OppoCompat::Off,
            OppoCameraTail::default_for_compat(OppoCompat::Off),
        )
        .unwrap();
        (std::fs::read(&base).unwrap(), dir)
    }

    #[test]
    fn iso_hdr_sources_are_only_finished_iso_gain_map_heics() {
        use crate::iso_source::{classify, IsoSource};
        assert!(matches!(classify(b"not a photo"), IsoSource::Other));
        assert!(matches!(
            classify(&[0xFF, 0xD8, 0xFF, 0xD9]),
            IsoSource::Other
        ));
        let (iso, dir) = iso_hdr_fixture("detect");
        assert!(matches!(classify(&iso), IsoSource::Hdr(_)));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn styles_are_added_to_an_iso_hdr_heic_without_touching_its_hdr_graph() {
        let (mut iso, dir) = iso_hdr_fixture("add");
        // Native HEICs may signal HDR through tmap/dimg alone.
        let urn = b"urn:iso:std:iso:ts:21496:-1";
        let urn_start = iso.windows(urn.len()).position(|w| w == urn).unwrap();
        iso[urn_start] = b'x';
        let input = dir.join("input.heic");
        std::fs::write(&input, &iso).unwrap();
        let output = dir.join("styled.heic");
        // Deprecated `strictTmap:true` in legacy configs must be ignored so the
        // existing normative tmap payload is preserved untouched.
        let cfg = r#"{"outputMode":"apple","applePhotographicStyles":true,"strictTmap":true}"#;
        let result =
            pipeline::run_pipeline(input.to_str().unwrap(), output.to_str().unwrap(), cfg, 0);
        assert_eq!(result["success"], true, "{result}");
        assert_eq!(result["mode"], "iso", "{result}");
        let styled = std::fs::read(&output).unwrap();
        let before = isobmff::parse_source_meta(&iso).unwrap();
        let after = isobmff::parse_source_meta(&styled).unwrap();
        let (tmap, gain) = isobmff::primary_tone_map(&before).unwrap();
        assert_eq!(isobmff::primary_tone_map(&after), Some((tmap, gain)));
        let original_tmap = iso_validate::read_item_payload(&iso, &before, tmap).unwrap();
        let preserved_tmap = iso_validate::read_item_payload(&styled, &after, tmap).unwrap();
        assert_eq!(preserved_tmap, original_tmap);
        for id in [before.primary_id, gain] {
            let tile_refs = |meta: &isobmff::ParsedMeta| {
                meta.refs
                    .iter()
                    .find(|r| r.rtype == "dimg" && r.from == id)
                    .map(|r| r.to.clone())
                    .unwrap_or_default()
            };
            let tiles = tile_refs(&before);
            assert_eq!(tiles, tile_refs(&after));
            for item in std::iter::once(id).chain(tiles) {
                assert_eq!(
                    iso_validate::read_item_payload(&iso, &before, item).unwrap(),
                    iso_validate::read_item_payload(&styled, &after, item).unwrap()
                );
            }
        }

        // A second pass must refuse rather than stack a second Styles graph.
        let twice = dir.join("twice.heic");
        let again =
            pipeline::run_pipeline(output.to_str().unwrap(), twice.to_str().unwrap(), cfg, 0);
        assert_eq!(
            again["errorMessage"],
            "source already carries Photographic Styles"
        );
        assert!(!twice.exists());
        let _ = std::fs::remove_dir_all(dir);
    }

    /// Minimal Apple MakerNote with a fixed UUID and an optional tag-84
    /// payload, for SmartStyle readback tests.
    fn apple_note_with_tag84(uuid: &str, tag84: Option<&[u8]>) -> Vec<u8> {
        let mut entries: Vec<(u16, u16, Vec<u8>)> = vec![(43, 2, format!("{uuid}\0").into_bytes())];
        if let Some(payload) = tag84 {
            entries.push((84, 7, payload.to_vec()));
        }
        let mut out = b"Apple iOS\0\0\x01MM".to_vec();
        out.extend_from_slice(&(entries.len() as u16).to_be_bytes());
        let mut offset = (16 + entries.len() * 12 + 4) as u32;
        let mut payloads = Vec::new();
        for (tag, typ, payload) in &entries {
            out.extend_from_slice(&tag.to_be_bytes());
            out.extend_from_slice(&typ.to_be_bytes());
            out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
            out.extend_from_slice(&offset.to_be_bytes());
            offset += payload.len() as u32;
            payloads.extend_from_slice(payload);
        }
        out.extend_from_slice(&[0, 0, 0, 0]);
        out.extend_from_slice(&payloads);
        out
    }

    fn replace_exif_payload(heic: &[u8], new_exif: &[u8]) -> Vec<u8> {
        let meta = isobmff::parse_source_meta(heic).unwrap();
        let exif_id = meta
            .items
            .iter()
            .find(|item| item.itype == "Exif")
            .map(|item| item.item_id)
            .expect("exif item");
        let mut out = heic.to_vec();
        isobmff_write::replace_item_payload(&mut out, exif_id, None, new_exif).unwrap();
        out
    }

    fn with_style_flags(
        data: &[u8],
        uuid: &str,
        entries: &[(String, styles_bplist::PlistValue)],
    ) -> Vec<u8> {
        let payload = styles_scaffold::build_tag84_bplist(entries);
        let note = apple_note_with_tag84(uuid, Some(&payload));
        let exif = isobmff_write::read_exif_payload(data).unwrap().unwrap();
        let exif = styles_scaffold::inject_maker_note(&exif, &note).unwrap();
        replace_exif_payload(data, &exif)
    }

    #[test]
    fn styles2_reuse_accepts_an_editable_native_six_key_state() {
        use styles_bplist::PlistValue::{Int, Real};
        let (iso, dir) = iso_hdr_fixture("styles2_reuse");
        let styled = styles_native::styles_native_preserving_hdr(&iso).unwrap();
        let uuid = "11111111-2222-4333-8444-555555555555";
        let mut flags = styles_scaffold::smart_style_default_flags();
        flags[1].1 = Real(-0.30);
        flags[2].1 = Real(0.33);
        let path = dir.join("native.heic");
        let request = r#"{"outputMode":"apple","applePhotographicStyles":true}"#;
        for (count, enabled, reusable) in [(6, 0, false), (6, 1, true), (7, 1, false)] {
            flags[5].1 = Int(enabled);
            let native = with_style_flags(&styled, uuid, &flags[..count]);
            std::fs::write(&path, &native).unwrap();
            let plan = pipeline::plan_output(path.to_str().unwrap(), request);
            assert_eq!(plan["convertible"], false, "{plan}");
            assert_eq!(plan["requestSatisfied"], reusable, "{plan}");
            assert!(verify_photographic_styles_strict(&native, 2).is_err());
        }
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn photos_styles_enable_editing_on_first_write_and_redo() {
        use styles_bplist::PlistValue::{Int, Real};
        let (iso, dir) = iso_hdr_fixture("photos_styles_enabled");
        let uuid = "11111111-2222-4333-8444-555555555555";
        let mut flags = styles_scaffold::smart_style_default_flags();
        flags[1].1 = Real(-0.25);
        flags[2].1 = Real(0.5);
        flags[5].1 = Int(0);
        let source = with_style_flags(&iso, uuid, &flags[..6]);
        let styled = styles_native::styles_native_preserving_hdr(&source).unwrap();
        let mut expected = flags.clone();
        expected[5].1 = Int(1);
        let check = |bytes: &[u8]| {
            let read = styles_scaffold::smart_style_flags_of_heic(bytes)
                .unwrap()
                .unwrap();
            assert_eq!(read, expected);
            let exif = isobmff_write::read_exif_payload(bytes).unwrap().unwrap();
            assert!(contains_ascii(&exif, uuid.as_bytes()));
            assert_eq!(
                styles_scaffold::ensure_smart_style_flags(bytes).unwrap(),
                bytes
            );
        };
        check(&styled);
        let textured = texture_styles::apply_styles3_texture_with_contour(
            &styled,
            1,
            None,
            apple_texture::TextureInferenceMode::Standard,
        )
        .unwrap();
        let disabled = with_style_flags(&textured.bytes, uuid, &flags);
        assert!(verify_photographic_styles_strict(&disabled, 3)
            .unwrap_err()
            .contains("key 5"));
        let path = dir.join("disabled.heic");
        std::fs::write(&path, &disabled).unwrap();
        let c = std::ffi::CString::new(path.to_str().unwrap()).unwrap();
        assert!(
            xdremux_verify_styles3_output(c.as_ptr()),
            "the original texture and mattes must remain recognizable for redo"
        );
        let request = r#"{"outputMode":"apple","applePhotographicStyles3":true}"#;
        let plan = pipeline::plan_output(path.to_str().unwrap(), request);
        assert_eq!(plan["requestSatisfied"], false, "{plan}");
        let repaired = styles_scaffold::ensure_smart_style_flags(&disabled).unwrap();
        check(&repaired);
        verify_photographic_styles_strict(&repaired, 3).unwrap();
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn strict_verify_rejects_missing_tag84_even_when_style_data_present() {
        use crate::styles_scaffold;
        let (iso, dir) = iso_hdr_fixture("strict_negative");
        let input = dir.join("input.heic");
        std::fs::write(&input, &iso).unwrap();
        let styled_path = dir.join("styled.heic");
        let cfg = r#"{"outputMode":"apple","applePhotographicStyles":true}"#;
        let result = pipeline::run_pipeline(
            input.to_str().unwrap(),
            styled_path.to_str().unwrap(),
            cfg,
            0,
        );
        assert_eq!(result["success"], true, "{result}");
        let styled = std::fs::read(&styled_path).unwrap();
        assert!(verify_photographic_styles_strict(&styled, 2).is_ok());

        let exif = isobmff_write::read_exif_payload(&styled)
            .unwrap()
            .expect("styled exif");
        let note = apple_note_with_tag84("11111111-2222-4333-8444-555555555555", None);
        let new_exif = styles_scaffold::inject_maker_note(&exif, &note).unwrap();
        let stripped = replace_exif_payload(&styled, &new_exif);
        assert!(
            verify_photographic_styles(&stripped),
            "51840-byte styleData is still present"
        );
        let error = verify_photographic_styles_strict(&stripped, 2).unwrap_err();
        assert!(error.contains("tag 84 is missing"), "got: {error}");
        let _ = std::fs::remove_dir_all(dir);
    }

    /// Plan 0.5.0-D1.2/D2 upgrade: an edited legacy tag 84 (keys 0-7, real
    /// adjustments) keeps its values through `ensure_smart_style_flags`,
    /// gains the missing required keys, and then passes strict checks.
    #[test]
    fn smart_style_upgrade_preserves_user_values_and_adds_missing_keys() {
        use crate::styles_bplist::PlistValue;
        use crate::styles_scaffold;
        let (iso, dir) = iso_hdr_fixture("smart_upgrade");
        let input = dir.join("input.heic");
        std::fs::write(&input, &iso).unwrap();
        let styled_path = dir.join("styled.heic");
        let cfg = r#"{"outputMode":"apple","applePhotographicStyles":true}"#;
        let result = pipeline::run_pipeline(
            input.to_str().unwrap(),
            styled_path.to_str().unwrap(),
            cfg,
            0,
        );
        assert_eq!(result["success"], true, "{result}");
        let styled = std::fs::read(&styled_path).unwrap();

        let edited: Vec<(String, PlistValue)> = vec![
            ("0".into(), PlistValue::Int(1)),
            ("1".into(), PlistValue::Real(0.83)),
            ("2".into(), PlistValue::Real(-0.68)),
            ("3".into(), PlistValue::Real(0.48)),
            ("4".into(), PlistValue::Int(4)),
            ("5".into(), PlistValue::Int(1)),
            ("6".into(), PlistValue::Int(4)),
            ("7".into(), PlistValue::Int(0)),
        ];
        let edited_bplist = styles_scaffold::build_tag84_bplist(&edited);
        let exif = isobmff_write::read_exif_payload(&styled)
            .unwrap()
            .expect("styled exif");
        let note =
            apple_note_with_tag84("AAAAAAAA-BBBB-4333-8444-555555555555", Some(&edited_bplist));
        let new_exif = styles_scaffold::inject_maker_note(&exif, &note).unwrap();
        let legacy = replace_exif_payload(&styled, &new_exif);
        assert!(verify_photographic_styles_strict(&legacy, 2).is_ok());

        let ensured = styles_scaffold::ensure_smart_style_flags(&legacy).unwrap();
        let flags = styles_scaffold::smart_style_flags_of_heic(&ensured)
            .unwrap()
            .expect("tag 84 present");
        let get = |key: &str| flags.iter().find(|(k, _)| k == key).map(|(_, v)| v);
        assert_eq!(
            get("1"),
            Some(&PlistValue::Real(0.83)),
            "user value preserved"
        );
        assert_eq!(get("2"), Some(&PlistValue::Real(-0.68)));
        assert_eq!(get("3"), Some(&PlistValue::Real(0.48)));
        for key in ["8", "9", "10", "11", "12"] {
            assert!(
                get(key).is_some_and(|v| v.is_number()),
                "key {key} completed"
            );
        }
        assert!(verify_photographic_styles_strict(&ensured, 2).is_ok());
        // Idempotent: a second ensure changes nothing.
        let again = styles_scaffold::ensure_smart_style_flags(&ensured).unwrap();
        assert_eq!(again, ensured);
        let upgraded = texture_styles::apply_styles3_texture_with_contour(
            &ensured,
            1,
            None,
            apple_texture::TextureInferenceMode::Standard,
        )
        .unwrap();
        assert!(verify_photographic_styles_strict(&upgraded.bytes, 3).is_ok());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn styles2_iso_hdr_heic_upgrades_to_styles3_preserving_hdr_and_styles2() {
        let (iso, dir) = iso_hdr_fixture("upgrade_s2_s3");
        let input = dir.join("input.heic");
        std::fs::write(&input, &iso).unwrap();

        let styles2_path = dir.join("styles2.heic");
        let cfg_s2 = r#"{"outputMode":"apple","applePhotographicStyles":true}"#;
        let r2 = pipeline::run_pipeline(
            input.to_str().unwrap(),
            styles2_path.to_str().unwrap(),
            cfg_s2,
            0,
        );
        assert_eq!(r2["success"], true, "{r2}");

        let styles2_bytes = std::fs::read(&styles2_path).unwrap();
        let meta_s2 = isobmff::parse_source_meta(&styles2_bytes).unwrap();
        let style_id_s2 = photographic_styles_item(&meta_s2).unwrap().item_id;
        let style_payload_s2 =
            iso_validate::read_item_payload(&styles2_bytes, &meta_s2, style_id_s2).unwrap();
        let (tmap, gain) = isobmff::primary_tone_map(&meta_s2).unwrap();
        let tmap_payload_s2 =
            iso_validate::read_item_payload(&styles2_bytes, &meta_s2, tmap).unwrap();

        // Adding Styles 3 on top of Styles 2 must keep HDR + Styles 2 intact and add PS3 layers.
        let styles3_path = dir.join("styles3.heic");
        let cfg_s3 = r#"{"outputMode":"apple","applePhotographicStyles":true,"applePhotographicStyles3":true}"#;
        let r3 = pipeline::run_pipeline(
            styles2_path.to_str().unwrap(),
            styles3_path.to_str().unwrap(),
            cfg_s3,
            0,
        );
        assert_eq!(r3["success"], true, "{r3}");
        assert_eq!(r3["mode"], "iso", "{r3}");
        assert_eq!(r3["styles3Applied"], true, "{r3}");

        let styles3_bytes = std::fs::read(&styles3_path).unwrap();
        let meta_s3 = isobmff::parse_source_meta(&styles3_bytes).unwrap();
        assert_eq!(isobmff::primary_tone_map(&meta_s3), Some((tmap, gain)));
        assert_eq!(
            iso_validate::read_item_payload(&styles3_bytes, &meta_s3, tmap).unwrap(),
            tmap_payload_s2
        );
        let style_items_s3: Vec<_> = meta_s3
            .items
            .iter()
            .filter(|item| {
                item.itype == "uri "
                    && (contains_ascii(&item.raw_infe, b"styleMetadata\0")
                        || contains_ascii(
                            &item.raw_infe,
                            b"tag:apple.com,2023:photo:metadata:styles\0",
                        ))
            })
            .collect();
        assert_eq!(style_items_s3.len(), 1);
        assert_eq!(
            iso_validate::read_item_payload(&styles3_bytes, &meta_s3, style_items_s3[0].item_id)
                .unwrap(),
            style_payload_s2
        );
        assert!(verify_photographic_styles(&styles3_bytes));
        assert!(has_texture_styles(&meta_s3));
        assert!(has_semantic_mattes(&styles3_bytes));

        // Duplicate Styles 2 and Styles 3 passes on the Styles 3 output must still refuse.
        let dup_s3 = dir.join("dup_s3.heic");
        let again_s3 = pipeline::run_pipeline(
            styles3_path.to_str().unwrap(),
            dup_s3.to_str().unwrap(),
            cfg_s3,
            0,
        );
        assert_eq!(again_s3["success"], false, "{again_s3}");
        assert_eq!(
            again_s3["errorMessage"],
            "source already carries Photographic Styles 3"
        );
        let dup_s2 = dir.join("dup_s2.heic");
        let again_s2 = pipeline::run_pipeline(
            styles3_path.to_str().unwrap(),
            dup_s2.to_str().unwrap(),
            cfg_s2,
            0,
        );
        assert_eq!(again_s2["success"], false, "{again_s2}");
        assert_eq!(
            again_s2["errorMessage"],
            "source already carries Photographic Styles"
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn native_cm0_styles2_heic_verifies_and_upgrades_to_styles3() {
        let (iso, dir) = iso_hdr_fixture("cm0_s2_s3");
        let raw_in = dir.join("raw.heic");
        std::fs::write(&raw_in, &iso).unwrap();
        let idat_s2_path = dir.join("idat_s2.heic");
        let cfg_s2 = r#"{"outputMode":"apple","applePhotographicStyles":true}"#;
        let r2 = pipeline::run_pipeline(
            raw_in.to_str().unwrap(),
            idat_s2_path.to_str().unwrap(),
            cfg_s2,
            0,
        );
        assert_eq!(r2["success"], true, "{r2}");
        let mut native_s2 = std::fs::read(&idat_s2_path).unwrap();
        let meta_s2 = isobmff::parse_source_meta(&native_s2).unwrap();
        let style_id = photographic_styles_item(&meta_s2).unwrap().item_id;
        let style_payload =
            iso_validate::read_item_payload(&native_s2, &meta_s2, style_id).unwrap();
        isobmff_write::replace_item_payload(&mut native_s2, style_id, None, &style_payload)
            .unwrap();
        let meta_cm0 = isobmff::parse_source_meta(&native_s2).unwrap();
        assert_eq!(
            meta_cm0
                .iloc_entries
                .iter()
                .find(|e| e.item_id == style_id)
                .map(|e| e.construction_method),
            Some(0),
            "styleMetadata item must live in mdat (cm=0)"
        );
        assert!(
            verify_photographic_styles(&native_s2),
            "cm=0 mdat Styles 2 item must verify"
        );
        assert!(verify_photographic_styles_strict(&native_s2, 2).is_ok());

        let input = dir.join("native_s2.heic");
        std::fs::write(&input, &native_s2).unwrap();
        let output = dir.join("native_s3.heic");
        let cfg_s3 = r#"{"outputMode":"apple","applePhotographicStyles":true,"applePhotographicStyles3":true}"#;
        let report =
            pipeline::run_pipeline(input.to_str().unwrap(), output.to_str().unwrap(), cfg_s3, 0);
        assert_eq!(report["success"], true, "{report}");
        assert_eq!(report["styles3Applied"], true, "{report}");
        let out_bytes = std::fs::read(&output).unwrap();
        let out_meta = isobmff::parse_source_meta(&out_bytes).unwrap();
        assert!(verify_iso_gain_map(&out_bytes));
        assert!(verify_photographic_styles(&out_bytes));
        assert!(has_texture_styles(&out_meta));
        assert!(has_semantic_mattes(&out_bytes));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn styles3_output_verifier_tells_the_layers_apart() {
        let (iso, dir) = iso_hdr_fixture("verify_styles3");
        let c = |path: &std::path::Path| std::ffi::CString::new(path.to_str().unwrap()).unwrap();

        // An ISO HDR HEIC without Styles is an ordinary output and no Styles
        // output.
        let plain = dir.join("plain.heic");
        std::fs::write(&plain, &iso).unwrap();
        assert!(xdremux_verify_output(c(&plain).as_ptr()));
        assert!(!xdremux_verify_styles_output(c(&plain).as_ptr()));
        assert!(!xdremux_verify_styles3_output(c(&plain).as_ptr()));

        // With Styles 2 it is a Styles 2 output. A Styles 3 request is still
        // open on it.
        let styled = dir.join("styles2.heic");
        let cfg_s2 = r#"{"outputMode":"apple","applePhotographicStyles":true}"#;
        let r2 =
            pipeline::run_pipeline(plain.to_str().unwrap(), styled.to_str().unwrap(), cfg_s2, 0);
        assert_eq!(r2["success"], true, "{r2}");
        assert!(xdremux_verify_styles_output(c(&styled).as_ptr()));
        assert!(!xdremux_verify_styles3_output(c(&styled).as_ptr()));

        // The Styles 2 to 3 upgrade answers that request.
        let upgraded = dir.join("styles3.heic");
        let cfg = r#"{"outputMode":"apple","applePhotographicStyles":true,"applePhotographicStyles3":true}"#;
        let report =
            pipeline::run_pipeline(styled.to_str().unwrap(), upgraded.to_str().unwrap(), cfg, 0);
        assert_eq!(report["success"], true, "{report}");
        assert!(xdremux_verify_styles_output(c(&upgraded).as_ptr()));
        assert!(xdremux_verify_styles3_output(c(&upgraded).as_ptr()));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn version_returns_non_null() {
        let v = xdremux_version();
        assert!(!v.is_null());
        unsafe {
            xdremux_free_string(v);
        };
    }

    #[test]
    fn malformed_jpeg_gain_metadata_cannot_be_downgraded_by_styles() {
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let folder = std::env::temp_dir().join(format!(
            "xdremux_bad_gainmap_{}_{}",
            std::process::id(),
            nonce
        ));
        std::fs::create_dir(&folder).unwrap();
        let input_path = folder.join("input.jpg");
        let output_path = folder.join("output.heic");
        let mut jpeg = vec![0xff, 0xd8];
        for _ in 0..2 {
            let namespace = jpeg_gainmap_metadata::ISO_NAMESPACE;
            jpeg.extend([0xff, 0xe2]);
            jpeg.extend(((namespace.len() + 2) as u16).to_be_bytes());
            jpeg.extend(namespace);
        }
        jpeg.extend([0xff, 0xd9]);
        std::fs::write(&input_path, jpeg).unwrap();
        let input = CString::new(input_path.to_str().unwrap()).unwrap();
        let output = CString::new(output_path.to_str().unwrap()).unwrap();
        for styles in [0, 1] {
            let config = ConvertConfig {
                oppo_compat: 0,
                oppo_camera_tail: 0,
                strict_tmap: 0,
                apple_photographic_styles: styles,
                apple_portrait: 0,
            };
            let result = xdremux_convert(input.as_ptr(), output.as_ptr(), &config);
            assert!(!result.success);
            let message = unsafe { CStr::from_ptr(result.error_message) }
                .to_string_lossy()
                .into_owned();
            unsafe {
                xdremux_free_result(result);
            };
            assert!(message.contains("duplicate ISO gain-map APP2"), "{message}");
            assert!(!output_path.exists());
        }
        std::fs::remove_file(input_path).unwrap();
        std::fs::remove_dir(folder).unwrap();
    }

    #[test]
    fn portrait_src_image_base_needs_a_tail_entry_that_is_ultra_hdr() {
        // No container tail, an empty input and a bare JPEG all fall back to
        // the OPPO primary / standalone JPEG base.
        assert!(portrait_src_image_base(b"not a container").is_none());
        assert!(portrait_src_image_base(b"\xff\xd8\xff\xd9").is_none());
        assert!(portrait_src_image_base(&[]).is_none());
    }

    #[test]
    fn inspect_rejects_empty() {
        let empty = CString::new("").unwrap();
        let res = xdremux_inspect(empty.as_ptr());
        assert!(!res.success);
        unsafe {
            xdremux_free_result(res);
        };
    }

    #[test]
    fn inspect_rejects_nonexistent_file() {
        let path = CString::new("nonexistent_file_12345.heic").unwrap();
        let res = xdremux_inspect(path.as_ptr());
        assert!(!res.success);
        unsafe {
            xdremux_free_result(res);
        };
    }

    #[test]
    fn classify_nonexistent_returns_unreadable_status() {
        let path = CString::new("nonexistent_classify_test.heic").unwrap();
        let result = xdremux_classify(path.as_ptr());
        assert_eq!(
            unsafe { CStr::from_ptr(result.status) }.to_str().unwrap(),
            "unreadable-image"
        );
        assert!(result.mode_key.is_null());
        unsafe {
            xdremux_free_classification_result(result);
        };
    }

    #[test]
    fn classify_ffi_returns_mode_key_and_folder_name() {
        let path =
            std::env::temp_dir().join(format!("xdremux_classify_ffi_{}.heic", std::process::id()));
        std::fs::write(&path, b"metadata Oplus_16").unwrap();
        let path_c = CString::new(path.to_str().unwrap()).unwrap();
        let result = xdremux_classify(path_c.as_ptr());
        assert_eq!(
            unsafe { CStr::from_ptr(result.mode_key) }.to_str().unwrap(),
            "portrait"
        );
        assert_eq!(
            unsafe { CStr::from_ptr(result.folder_name) }
                .to_str()
                .unwrap(),
            "人像"
        );
        assert!(result.has_tag_flags);
        assert_eq!(result.tag_flags, 16);
        unsafe {
            xdremux_free_classification_result(result);
        };
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn classify_recognizes_uhdr_jpeg_sample() {
        let sample = r"C:\Users\Beet\Desktop\Find X10\IMG20260910130245.heic";
        if std::path::Path::new(sample).exists() {
            let path_c = CString::new(sample).unwrap();
            let result = xdremux_classify(path_c.as_ptr());
            assert!(!result.hdr_kind.is_null());
            assert_eq!(
                unsafe { CStr::from_ptr(result.hdr_kind) }.to_str().unwrap(),
                "uhdr"
            );
            assert!(!result.family.is_null());
            assert_eq!(
                unsafe { CStr::from_ptr(result.family) }.to_str().unwrap(),
                "x7"
            );
            unsafe {
                xdremux_free_classification_result(result);
            };

            let inspect = xdremux_inspect(path_c.as_ptr());
            assert!(inspect.success);
            assert_eq!(
                unsafe { CStr::from_ptr(inspect.mode) }.to_str().unwrap(),
                "uhdr"
            );
            assert_eq!(
                unsafe { CStr::from_ptr(inspect.family) }.to_str().unwrap(),
                "x7"
            );
            assert!(inspect.edr_scale > 3.0);
            assert!(inspect.gain_map_max > 2.0);
            unsafe {
                xdremux_free_result(inspect);
            };
        }
    }

    /// Diagnostic: dump source and output ISOBMFF structures for comparison.
    #[test]
    #[ignore = "local diagnostic; set XDREMUX_DIAGNOSTIC_SOURCE and XDREMUX_DIAGNOSTIC_OUTPUT"]
    fn dump_diagnostics() {
        let input_path = std::env::var("XDREMUX_DIAGNOSTIC_SOURCE")
            .expect("set XDREMUX_DIAGNOSTIC_SOURCE to a source HEIC path");
        let output_path = std::env::var("XDREMUX_DIAGNOSTIC_OUTPUT")
            .expect("set XDREMUX_DIAGNOSTIC_OUTPUT to a converted HEIC path");

        let src = std::fs::read(&input_path).unwrap();
        let out = std::fs::read(&output_path).unwrap();

        fn dump(name: &str, data: &[u8]) {
            fn btype_str(b: &[u8; 4]) -> String {
                String::from_utf8_lossy(b).to_string()
            }

            let top = isobmff::parse_boxes(data, 0, data.len());
            eprintln!("\n===== {name} =====");
            eprintln!(
                "Top: {:?}",
                top.iter().map(|b| btype_str(&b.btype)).collect::<Vec<_>>()
            );

            let meta = top.iter().find(|b| &b.btype == b"meta").unwrap();
            let kids = isobmff::parse_boxes(data, meta.data_start + 4, meta.data_end);
            eprintln!(
                "Meta kids: {:?}",
                kids.iter().map(|b| btype_str(&b.btype)).collect::<Vec<_>>()
            );

            if let Some(pitm) = kids.iter().find(|b| &b.btype == b"pitm") {
                eprintln!("pitm primary: {}", isobmff::parse_pitm(data, pitm));
            }
            if let Some(iinf) = kids.iter().find(|b| &b.btype == b"iinf") {
                let items = isobmff::parse_iinf(data, iinf).unwrap();
                let max_id = items.iter().map(|i| i.item_id).max().unwrap_or(0);
                eprintln!(
                    "iinf v{}: {} items, max_id={}",
                    data[iinf.data_start],
                    items.len(),
                    max_id
                );
                for it in &items {
                    eprintln!("  id={} type={} flags={}", it.item_id, it.itype, it.flags);
                }
            }
            if let Some(iloc) = kids.iter().find(|b| &b.btype == b"iloc") {
                let entries = isobmff::parse_iloc(data, iloc).unwrap();
                eprintln!("iloc v{}: {} entries", data[iloc.data_start], entries.len());
                let mut entry_strs: Vec<String> = entries
                    .iter()
                    .map(|e| {
                        let ext_strs: Vec<String> = e
                            .extents
                            .iter()
                            .map(|(o, l)| format!("({}+{})", o, l))
                            .collect();
                        format!(
                            "id={} cm={} dr={} ext=[{}]",
                            e.item_id,
                            e.construction_method,
                            e.data_reference_index,
                            ext_strs.join(",")
                        )
                    })
                    .collect();
                entry_strs.sort_by_key(|s| s.split_whitespace().next().unwrap_or("").to_string());
                for s in &entry_strs {
                    eprintln!("  {}", s);
                }
            }
            if let Some(iref) = kids.iter().find(|b| &b.btype == b"iref") {
                let (ver, refs) = isobmff::parse_iref(data, iref);
                eprintln!("iref v{}: {} refs", ver, refs.len());
                for r in &refs {
                    let to_s: Vec<String> = r.to.iter().map(|x| x.to_string()).collect();
                    eprintln!("  {} {} -> [{}]", r.rtype, r.from, to_s.join(","));
                }
            }
            if let Some(iprp) = kids.iter().find(|b| &b.btype == b"iprp") {
                let props = isobmff::parse_iprp_properties(data, iprp).unwrap();
                eprintln!("ipco: {} props", props.len());
                for p in &props {
                    let btype = std::str::from_utf8(&p.raw[4..8]).unwrap_or("?");
                    eprintln!("  [{}] {} ({}B)", p.index, p.ptype, p.raw.len());
                    if btype == "colr" && p.raw.len() >= 16 {
                        eprintln!(
                            "       nclx: prim={} tf={} matrix={}",
                            p.raw[12], p.raw[13], p.raw[14]
                        );
                    }
                    if btype == "pixi" && p.raw.len() >= 15 {
                        eprintln!("       bits: {:?}", &p.raw[12..15]);
                    }
                    if btype == "ispe" && p.raw.len() >= 16 {
                        let w = isobmff::read_u32be(&p.raw, 12);
                        let h = isobmff::read_u32be(&p.raw, 16);
                        eprintln!("       size: {}x{}", w, h);
                    }
                }
                let iprp_kids = isobmff::parse_boxes(data, iprp.data_start, iprp.data_end);
                if let Some(ipma) = iprp_kids.iter().find(|b| &b.btype == b"ipma") {
                    let (flags, entries) = isobmff::parse_ipma(data, ipma);
                    eprintln!("ipma: flags={} large={}", flags, (flags & 1) != 0);
                    for e in &entries {
                        let a: Vec<String> = e
                            .associations
                            .iter()
                            .map(|(i, ess)| format!("{}{}", i, if *ess { "!" } else { "" }))
                            .collect();
                        eprintln!("  id={}: [{}]", e.item_id, a.join(","));
                    }
                }
            }
            // Find mdat
            for b in &top {
                if &b.btype == b"mdat" {
                    eprintln!("mdat: @{} size={}", b.box_start, b.size);
                }
            }
        }

        dump("SOURCE", &src);
        dump("OUTPUT", &out);
    }

    /// Side-by-side comparison of tmap, XMP, and colr between PY and RUST outputs.
    #[test]
    #[ignore = "local diagnostic; set XDREMUX_DIAGNOSTIC_PY_OUTPUT and XDREMUX_DIAGNOSTIC_RUST_OUTPUT"]
    fn compare_py_rust_payloads() {
        let py_path = std::env::var("XDREMUX_DIAGNOSTIC_PY_OUTPUT")
            .expect("set XDREMUX_DIAGNOSTIC_PY_OUTPUT to a Python-converted HEIC path");
        let rust_path = std::env::var("XDREMUX_DIAGNOSTIC_RUST_OUTPUT")
            .expect("set XDREMUX_DIAGNOSTIC_RUST_OUTPUT to a Rust-converted HEIC path");

        let py_data = std::fs::read(&py_path).unwrap();
        let rust_data = std::fs::read(&rust_path).unwrap();

        fn hex(data: &[u8]) -> String {
            data.iter()
                .map(|b| format!("{b:02x}"))
                .collect::<Vec<_>>()
                .join("")
        }

        // Use iloc + iinf to find exact tmap/xmp offsets in idat
        fn find_payloads(data: &[u8]) -> (Vec<u8>, Vec<u8>, Vec<u8>) {
            let top = isobmff::parse_boxes(data, 0, data.len());
            let meta = top.iter().find(|b| &b.btype == b"meta").unwrap();
            let kids = isobmff::parse_boxes(data, meta.data_start + 4, meta.data_end);

            let idat_box = kids.iter().find(|b| &b.btype == b"idat").unwrap();
            let idat = data[idat_box.data_start..idat_box.data_end].to_vec();

            let iinf = kids.iter().find(|b| &b.btype == b"iinf").unwrap();
            let iloc = kids.iter().find(|b| &b.btype == b"iloc").unwrap();

            let items = isobmff::parse_iinf(data, iinf).unwrap();
            let entries = isobmff::parse_iloc(data, iloc).unwrap();

            let find_item = |itype: &str| -> u32 {
                items
                    .iter()
                    .find(|i| i.itype == itype)
                    .map(|i| i.item_id)
                    .unwrap_or(0)
            };
            let find_extent = |item_id: u32| -> (usize, usize) {
                entries
                    .iter()
                    .find(|e| e.item_id == item_id)
                    .and_then(|e| e.extents.first())
                    .map(|&(off, len)| (off as usize, len as usize))
                    .unwrap_or((0, 0))
            };

            let tmap_id = find_item("tmap");
            let xmp_id = find_item("mime");
            let grid_id = find_item("grid");

            let (tmap_off, tmap_len) = find_extent(tmap_id);
            let (xmp_off, xmp_len) = find_extent(xmp_id);
            let (_grid_off, _grid_len) = find_extent(grid_id);

            let tmap = idat[tmap_off..tmap_off + tmap_len].to_vec();
            let xmp = idat[xmp_off..xmp_off + xmp_len].to_vec();

            eprintln!(
                "  idat={}B tmap@{} len={} xmp@{} len={} grid@{} len={}",
                idat.len(),
                tmap_off,
                tmap_len,
                xmp_off,
                xmp_len,
                _grid_off,
                _grid_len
            );

            (idat, tmap, xmp)
        }

        eprintln!("\n===== IDAT COMPARISON =====");
        eprintln!("PY:");
        let (_py_idat, py_tmap, py_xmp) = find_payloads(&py_data);
        eprintln!("RUST:");
        let (_rust_idat, rust_tmap, rust_xmp) = find_payloads(&rust_data);

        eprintln!("\n--- tmap ---");
        eprintln!("PY  : {}B {}", py_tmap.len(), hex(&py_tmap));
        eprintln!("RUST: {}B {}", rust_tmap.len(), hex(&rust_tmap));
        eprintln!("Match: {}", py_tmap == rust_tmap);

        let tmap_i32 = |data: &[u8]| -> Vec<i32> {
            (0..data.len())
                .step_by(4)
                .take(data.len() / 4)
                .map(|i| i32::from_be_bytes([data[i], data[i + 1], data[i + 2], data[i + 3]]))
                .collect()
        };
        eprintln!("PY  tmap i32: {:?}", tmap_i32(&py_tmap));
        eprintln!("RUST tmap i32: {:?}", tmap_i32(&rust_tmap));

        eprintln!("\n--- XMP ---");
        eprintln!(
            "PY  XMP ({}B): {}",
            py_xmp.len(),
            String::from_utf8_lossy(&py_xmp)
        );
        eprintln!(
            "RUST XMP ({}B): {}",
            rust_xmp.len(),
            String::from_utf8_lossy(&rust_xmp)
        );
        eprintln!("XMP Match: {}", py_xmp == rust_xmp);

        // Compare colr nclx boxes
        let find_colr_nclx = |data: &[u8], label: &str| {
            let top = isobmff::parse_boxes(data, 0, data.len());
            let meta = top.iter().find(|b| &b.btype == b"meta").unwrap();
            let kids = isobmff::parse_boxes(data, meta.data_start + 4, meta.data_end);
            let iprp = kids.iter().find(|b| &b.btype == b"iprp").unwrap();
            let props = isobmff::parse_iprp_properties(data, iprp).unwrap();
            for p in &props {
                if p.ptype == "colr" && p.raw.len() >= 16 {
                    let ct = std::str::from_utf8(&p.raw[8..12]).unwrap_or("?");
                    if ct == "nclx" {
                        eprintln!(
                            "{label} colr nclx [{}]: prim={} tf={} matrix={} full_range={}",
                            p.index,
                            p.raw[12],
                            p.raw[13],
                            p.raw[14],
                            p.raw[15] & 0x80 != 0
                        );
                        eprintln!("{label}   raw: {}", hex(&p.raw));
                    }
                }
            }
        };

        eprintln!("\n--- COLR NCLX ---");
        find_colr_nclx(&py_data, "PY");
        find_colr_nclx(&rust_data, "RUST");

        // Compare hvcC for gain map tiles
        let find_hvcc = |data: &[u8], label: &str| {
            let top = isobmff::parse_boxes(data, 0, data.len());
            let meta = top.iter().find(|b| &b.btype == b"meta").unwrap();
            let kids = isobmff::parse_boxes(data, meta.data_start + 4, meta.data_end);
            let iprp = kids.iter().find(|b| &b.btype == b"iprp").unwrap();
            let props = isobmff::parse_iprp_properties(data, iprp).unwrap();
            for p in &props {
                if p.ptype == "hvcC" {
                    eprintln!("{label} hvcC [{}]: {}B", p.index, p.raw.len());
                    eprintln!("{label}   raw: {}", hex(&p.raw));
                }
            }
        };

        eprintln!("\n--- hvcC ---");
        find_hvcc(&py_data, "PY");
        find_hvcc(&rust_data, "RUST");

        // Compare ipma for key items
        let find_ipma = |data: &[u8], label: &str| {
            let top = isobmff::parse_boxes(data, 0, data.len());
            let meta = top.iter().find(|b| &b.btype == b"meta").unwrap();
            let kids = isobmff::parse_boxes(data, meta.data_start + 4, meta.data_end);

            let iinf = kids.iter().find(|b| &b.btype == b"iinf").unwrap();
            let items = isobmff::parse_iinf(data, iinf).unwrap();
            let item_map: std::collections::HashMap<u32, &str> = items
                .iter()
                .map(|it| (it.item_id, it.itype.as_str()))
                .collect();

            let pitm = kids.iter().find(|b| &b.btype == b"pitm").unwrap();
            let primary = isobmff::parse_pitm(data, pitm);

            let iprp = kids.iter().find(|b| &b.btype == b"iprp").unwrap();
            let iprp_kids = isobmff::parse_boxes(data, iprp.data_start, iprp.data_end);
            let ipma = iprp_kids.iter().find(|b| &b.btype == b"ipma").unwrap();
            let (flags, entries) = isobmff::parse_ipma(data, ipma);

            let key_types = ["grid", "tmap", "hvc1", "Exif", "mime"];
            let mut key_ids: Vec<u32> = items
                .iter()
                .filter(|it| key_types.contains(&it.itype.as_str()))
                .map(|it| it.item_id)
                .collect();
            key_ids.push(primary);
            key_ids.sort();
            key_ids.dedup();

            eprintln!("{label} ipma (flags={flags}):");
            for e in &entries {
                if key_ids.contains(&e.item_id) {
                    let it = item_map.get(&e.item_id).map(|s| *s).unwrap_or("?");
                    let a: Vec<String> = e
                        .associations
                        .iter()
                        .map(|(i, ess)| format!("{i}{}", if *ess { "!" } else { "" }))
                        .collect();
                    eprintln!("  id={} ({it}): [{a}]", e.item_id, a = a.join(","));
                }
            }
        };

        eprintln!("\n--- IPMA ---");
        find_ipma(&py_data, "PY");
        find_ipma(&rust_data, "RUST");

        // Compare iloc offsets for key items
        let find_iloc = |data: &[u8], label: &str| {
            let top = isobmff::parse_boxes(data, 0, data.len());
            let meta = top.iter().find(|b| &b.btype == b"meta").unwrap();
            let kids = isobmff::parse_boxes(data, meta.data_start + 4, meta.data_end);
            let iloc = kids.iter().find(|b| &b.btype == b"iloc").unwrap();
            let iinf = kids.iter().find(|b| &b.btype == b"iinf").unwrap();
            let items = isobmff::parse_iinf(data, iinf).unwrap();
            let entries = isobmff::parse_iloc(data, iloc).unwrap();

            let key_types = ["grid", "tmap", "hvc1", "mime"];
            let mut key_ids: Vec<u32> = items
                .iter()
                .filter(|it| key_types.contains(&it.itype.as_str()))
                .map(|it| it.item_id)
                .collect();
            // Add a few gain tile IDs (the first few hvc1 items for gain map)
            let gain_tiles: Vec<u32> = items
                .iter()
                .filter(|it| it.itype == "hvc1" && it.item_id >= 10050)
                .map(|it| it.item_id)
                .take(3)
                .collect();
            key_ids.extend(gain_tiles);
            key_ids.sort();
            key_ids.dedup();

            eprintln!("{label} iloc key entries:");
            for e in &entries {
                if key_ids.contains(&e.item_id) {
                    let it = items
                        .iter()
                        .find(|i| i.item_id == e.item_id)
                        .map(|i| i.itype.as_str())
                        .unwrap_or("?");
                    let ext_strs: Vec<String> =
                        e.extents.iter().map(|(o, l)| format!("{o}+{l}")).collect();
                    eprintln!(
                        "  id={} ({it}) cm={} ext=[{}]",
                        e.item_id,
                        e.construction_method,
                        ext_strs.join(",")
                    );
                }
            }
        };

        eprintln!("\n--- ILOC ---");
        find_iloc(&py_data, "PY");
        find_iloc(&rust_data, "RUST");

        // Compare iinf hidden flags
        let find_iinf = |data: &[u8], label: &str| {
            let top = isobmff::parse_boxes(data, 0, data.len());
            let meta = top.iter().find(|b| &b.btype == b"meta").unwrap();
            let kids = isobmff::parse_boxes(data, meta.data_start + 4, meta.data_end);
            let iinf = kids.iter().find(|b| &b.btype == b"iinf").unwrap();
            let items = isobmff::parse_iinf(data, iinf).unwrap();
            eprintln!("{label} iinf ({} items):", items.len());
            for it in &items {
                if it.flags != 0
                    || it.itype == "grid"
                    || it.itype == "tmap"
                    || it.itype == "Exif"
                    || it.itype == "mime"
                {
                    eprintln!(
                        "  id={} type={} flags=0x{:06x}",
                        it.item_id, it.itype, it.flags
                    );
                }
            }
        };

        eprintln!("\n--- IINF FLAGS ---");
        find_iinf(&py_data, "PY");
        find_iinf(&rust_data, "RUST");
    }

    #[test]
    fn verify_output_returns_false_for_nonexistent() {
        let path = CString::new("nonexistent_verify_test.heic").unwrap();
        assert!(!xdremux_verify_output(path.as_ptr()));
    }

    #[test]
    fn verify_output_empty_data() {
        // Empty bytes should not pass verification
        assert!(!verify_iso_gain_map(&[]));
    }

    #[test]
    fn verify_output_junk_data() {
        // Junk data should not crash and should return false
        assert!(!verify_iso_gain_map(&[0u8; 1024]));
    }

    #[test]
    fn huawei_hdr_styles_native_skips_primary_reencode() {
        let path = std::path::Path::new(
            r"C:\tmp\huawei\run-20260930-0104\1790700513983-IMG_20260907_234311.heic",
        );
        if !path.exists() {
            return;
        }
        let data = std::fs::read(path).expect("huawei hdr");
        let started = std::time::Instant::now();
        let (styled, report) =
            styles_attach::attach_style_layers(&data, 1, styles_attach::StyleLayers::STYLES_ONLY)
                .expect("styles on huawei hdr");
        let elapsed = started.elapsed();
        eprintln!("huawei hdr styles {} bytes in {elapsed:?}", styled.len());
        assert!(
            report.added.iter().any(|layer| *layer == "styles-native"),
            "{report:?}"
        );
        assert!(verify_photographic_styles(&styled), "styleMetadata");
        assert!(
            elapsed.as_secs() < 5,
            "grafting styles re-encoded the primary ({elapsed:?})"
        );
    }

    #[test]
    fn huawei_portrait_full_styles_keeps_portrait_markers() {
        let path = std::path::Path::new(
            r"C:\tmp\huawei\run-20260930-0104\1790697212348-IMG_20260907_021118_iso.heic",
        );
        if !path.exists() {
            return;
        }
        let data = std::fs::read(path).expect("portrait remux");
        let (styled, report) =
            styles_attach::attach_style_layers(&data, 1, styles_attach::StyleLayers::ALL)
                .expect("portrait styles");
        assert!(
            report.added.iter().any(|layer| *layer == "styles-native"),
            "{report:?}"
        );
        for needle in [
            b"portraiteffectsmatte".as_slice(),
            b"semanticskinmatte".as_slice(),
            b"semantichairmatte".as_slice(),
            b"portraitLightingEffect".as_slice(),
            b"styleMetadata".as_slice(),
            b"semanticpersonmatte".as_slice(),
        ] {
            assert!(
                styled.windows(needle.len()).any(|window| window == needle),
                "missing {}",
                String::from_utf8_lossy(needle)
            );
        }
        if portrait::huawei_person_contour(&data).is_some() {
            assert!(
                report.added.iter().any(|layer| *layer == "mattes-person"),
                "{report:?}"
            );
            let meta = isobmff::parse_source_meta(&styled).expect("styled meta");
            let len_of = |urn: &[u8]| -> u64 {
                let item = meta
                    .ipma_entries
                    .iter()
                    .find(|entry| {
                        entry.associations.iter().any(|(idx, _)| {
                            meta.props.iter().any(|prop| {
                                prop.index == *idx
                                    && prop.raw.windows(urn.len()).any(|window| window == urn)
                            })
                        })
                    })
                    .unwrap_or_else(|| panic!("missing {}", String::from_utf8_lossy(urn)));
                meta.iloc_entries
                    .iter()
                    .find(|entry| entry.item_id == item.item_id)
                    .and_then(|entry| entry.extents.first())
                    .map(|extent| extent.1)
                    .unwrap_or(0)
            };
            assert_ne!(
                len_of(b"semanticpersonmatte"),
                len_of(b"semanticnosematte"),
                "person matte stayed empty"
            );
        }
    }

    #[test]
    fn huawei_hdr_is_not_searched_as_oppo_lhdr() {
        let path = std::path::Path::new(
            r"C:\tmp\huawei\fail-20260930\1790700513983-IMG_20260907_234311.heic",
        );
        if !path.exists() {
            return;
        }
        let input = CString::new(path.to_str().unwrap()).unwrap();
        let output = CString::new(r"C:\tmp\huawei\fail-20260930\unused-output.heic").unwrap();
        let config = ConvertConfig {
            oppo_compat: 0,
            oppo_camera_tail: 0,
            strict_tmap: 0,
            apple_photographic_styles: 0,
            apple_portrait: 0,
        };
        let result = xdremux_convert(input.as_ptr(), output.as_ptr(), &config);
        assert!(!result.success);
        let message = unsafe { CStr::from_ptr(result.error_message) }
            .to_string_lossy()
            .into_owned();
        unsafe {
            xdremux_free_string(result.error_message);
        };
        assert!(!message.contains("Failed to locate LHDR"), "{message}");
    }

    #[test]
    fn styles_item_named_style_metadata_counts() {
        let path = std::path::Path::new(
            r"C:\tmp\huawei\fail-20260930\1790700514014-IMG_20260907_021033_iso.heic",
        );
        if !path.exists() {
            return;
        }
        let data = std::fs::read(path).expect("styled output");
        assert!(
            verify_photographic_styles(&data),
            "uri item named styleMetadata must pass"
        );
        assert!(verify_iso_gain_map(&data));
    }

    #[test]
    fn motion_photo_split_trims_trailing_jxrs_and_avoids_duplicate_primary() {
        fn bmff_box(kind: &[u8; 4], payload: &[u8]) -> Vec<u8> {
            let mut v = ((payload.len() + 8) as u32).to_be_bytes().to_vec();
            v.extend_from_slice(kind);
            v.extend_from_slice(payload);
            v
        }
        fn mp4_stream(mdat_body: &[u8], lpex_json: Option<&[u8]>) -> Vec<u8> {
            let mut v = Vec::new();
            let ftyp = b"mp42\0\0\0\0isommp42";
            v.extend_from_slice(&bmff_box(b"ftyp", ftyp));
            let mut moov_payload = Vec::new();
            if let Some(lpex) = lpex_json {
                moov_payload.extend_from_slice(b"lpexLivePhotoExtension");
                moov_payload.extend_from_slice(lpex);
            }
            v.extend_from_slice(&bmff_box(b"moov", &moov_payload));
            v.extend_from_slice(&bmff_box(b"mdat", mdat_body));
            v
        }

        let main_mp4 = mp4_stream(
            b"main-video-payload",
            Some(br#"{"version":1,"coverFramePts":1268130,"videoSize":[1728,1296]}"#),
        );
        let sub_mp4 = mp4_stream(b"sub-video", None);
        let src_jpg = [0xFF, 0xD8, 0x11, 0x22, 0xFF, 0xD9];
        let mut jxrs_tail = Vec::new();
        jxrs_tail.extend_from_slice(&src_jpg);
        jxrs_tail.extend_from_slice(&sub_mp4);
        let payload_len = jxrs_tail.len();
        let manifest = format!(
            r#"[{{"name":"src.image","offset":{payload_len},"length":{},"version":1}},{{"name":"live.subVideo","offset":{},"length":{},"version":1}}]"#,
            src_jpg.len(),
            sub_mp4.len(),
            sub_mp4.len()
        );
        jxrs_tail.extend_from_slice(manifest.as_bytes());
        jxrs_tail.push(0);
        let tail_len = (manifest.len() + 9) as u32;
        jxrs_tail.extend_from_slice(b"jxrs");
        jxrs_tail.extend_from_slice(&tail_len.to_le_bytes());

        let video_len = main_mp4.len() + jxrs_tail.len();
        let xmp = format!(
            r#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:GCamera="http://ns.google.com/photos/1.0/camera/" xmlns:OpCamera="http://com.oppo/camera" GCamera:MotionPhoto="1" GCamera:MotionPhotoVersion="1" OpCamera:VideoLength="{}"><Container:Directory><rdf:Seq><rdf:li rdf:parseType="Resource"><Container:Item Item:Mime="image/jpeg" Item:Semantic="Primary" Item:Length="0" Item:Padding="0"/></rdf:li><rdf:li rdf:parseType="Resource"><Container:Item Item:Mime="video/mp4" Item:Semantic="MotionPhoto" Item:Length="{video_len}" Item:Padding="0"/></rdf:li></rdf:Seq></Container:Directory></rdf:Description></rdf:RDF></x:xmpmeta>"#,
            main_mp4.len()
        );
        let mut file_bytes = vec![0xFF, 0xD8, 0xAA, 0xBB, 0xFF, 0xD9];
        file_bytes.extend_from_slice(xmp.as_bytes());
        file_bytes.extend_from_slice(&main_mp4);
        file_bytes.extend_from_slice(&jxrs_tail);

        let dir = std::env::temp_dir().join(format!("xdremux_split_trim_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let input_path = dir.join("sample.jpg");
        std::fs::write(&input_path, &file_bytes).unwrap();

        let c_in = CString::new(input_path.to_str().unwrap()).unwrap();
        let c_out = CString::new(dir.to_str().unwrap()).unwrap();
        let raw_ptr = xdremux_motion_photo_split(c_in.as_ptr(), c_out.as_ptr());
        let json_str = unsafe { CStr::from_ptr(raw_ptr) }
            .to_string_lossy()
            .into_owned();
        unsafe {
            xdremux_free_string(raw_ptr);
        };

        let report: serde_json::Value = serde_json::from_str(&json_str).unwrap();
        assert_eq!(report["success"], true);
        assert!(report["primaryVideoPath"].is_null(), "{report}");
        let reported_video_len =
            report["videoEnd"].as_u64().unwrap() - report["videoStart"].as_u64().unwrap();
        assert_eq!(reported_video_len, main_mp4.len() as u64);
        let exported_video = std::fs::read(report["videoPath"].as_str().unwrap()).unwrap();
        assert_eq!(exported_video, main_mp4);

        let _ = std::fs::remove_dir_all(&dir);
    }

    // Real-photo conversions live in `tests/local_samples.rs`. They are
    // opt-in, discover their input through XDREMUX_SAMPLE_DIR, and only write
    // under the operating system temporary directory.
}
