// SPDX-License-Identifier: GPL-3.0-only
//! E2/E3 host bridge for Apple native Texture Styles inference and readback.
//!
//! All private Apple framework calls (`CMImaging`, `PhotoImaging`, `NeutrinoCore`,
//! private Vision segmentation classes) live strictly out-of-process inside
//! `xdremux-texture-adapter` (macOS 27+ Apple Silicon only). Each operation runs
//! in a fresh one-shot subprocess to avoid process-global ObjC collection/cache
//! mutations across effects and images.

use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashSet};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use crate::exif::ExifOrientation;
use crate::iso_validate;
use crate::isobmff;
use crate::styles_bplist::{self, BplistWriter, PlistValue};
use crate::texture_styles::{TextureMaskCarrier, TEXTURE_STYLES_URI};

pub const TEXTURE_ADAPTER_SCHEMA_VERSION: i64 = 2;
pub const ANALYSIS_MAX_DIMENSION: u32 = 4096;
pub const MASK_CARRIER_MAX_DIMENSION: u32 = 768;
pub const MIN_FACE_INSTANCE_OVERLAP: f64 = 0.02;
const ADAPTER_TIMEOUT: Duration = Duration::from_secs(60);

static WORKDIR_SEQ: AtomicU64 = AtomicU64::new(1);
static PROBED_ADAPTER: OnceLock<Result<PathBuf, String>> = OnceLock::new();

pub const NATIVE_PART_ROLES: &[(&str, &str)] = &[
    (
        "semanticskinmattev2",
        "tag:apple.com,2026:photo:aux:semanticskinmattev2",
    ),
    (
        "semantichairmatte",
        "urn:com:apple:photo:2019:aux:semantichairmatte",
    ),
    (
        "semanticteethmattev2",
        "tag:apple.com,2026:photo:aux:semanticteethmattev2",
    ),
    (
        "semanticglassesmattev2",
        "tag:apple.com,2026:photo:aux:semanticglassesmattev2",
    ),
    (
        "semanticpersonmatte",
        "tag:apple.com,2026:photo:aux:semanticpersonmatte",
    ),
    (
        "semanticfaceskinmatte",
        "tag:apple.com,2026:photo:aux:semanticfaceskinmatte",
    ),
    (
        "semanticnonfaceskinmatte",
        "tag:apple.com,2026:photo:aux:semanticnonfaceskinmatte",
    ),
    (
        "semanticnosematte",
        "tag:apple.com,2026:photo:aux:semanticnosematte",
    ),
    (
        "semanticlipsmatte",
        "tag:apple.com,2026:photo:aux:semanticlipsmatte",
    ),
    (
        "semanticeyebrowsmatte",
        "tag:apple.com,2026:photo:aux:semanticeyebrowsmatte",
    ),
    (
        "semantichandsmatte",
        "tag:apple.com,2026:photo:aux:semantichandsmatte",
    ),
    (
        "semanticearsmatte",
        "tag:apple.com,2026:photo:aux:semanticearsmatte",
    ),
    (
        "semantictattoomatte",
        "tag:apple.com,2026:photo:aux:semantictattoomatte",
    ),
];

pub const PERSON_INSTANCES_URI: &str = "tag:apple.com,2026:photo:aux:semanticpersoninstances";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TextureInferenceMode {
    /// Use native Apple inference when running on macOS 27+ arm64; Standard on other hosts.
    /// Note: once on macOS 27+ arm64, errors fail explicitly instead of silently writing black mattes.
    Auto,
    /// Require native inference (fail on unsupported platforms/hosts).
    Native,
    /// Explicitly emit Standard 12-black-matte placeholder structure.
    Standard,
}

#[derive(Debug, Clone, Default)]
pub struct TextureTimings {
    pub prepare_ms: u64,
    pub infer_ms: u64,
    pub statistics_ms: u64,
    pub encode_ms: u64,
    pub assemble_ms: u64,
    pub readback_ms: u64,
    pub total_ms: u64,
    pub peak_children_rss_kb: u64,
}

#[derive(Debug, Clone)]
pub struct TextureInferResult {
    pub semantic_flags: crate::styles_native::SemanticFlags,
    pub plist_bytes: Vec<u8>,
    pub part_masks: Vec<TextureMaskCarrier>,
    pub instance_masks: Vec<TextureMaskCarrier>,
    pub people_count: usize,
    pub instance_keys: Vec<String>,
    pub storage_width: u32,
    pub storage_height: u32,
    pub analysis_width: u32,
    pub analysis_height: u32,
    pub source_orientation: u16,
    pub timings: TextureTimings,
}

#[derive(Debug, Clone)]
pub struct TextureReadbackResult {
    pub load: bool,
    pub asset_loaded: i64,
    pub texture_properties_present: i64,
    pub texture_person_count: usize,
    pub instance_keys: Vec<String>,
    pub raw: Value,
}

pub(crate) struct WorkDir(PathBuf);

impl WorkDir {
    pub(crate) fn new(tag: &str) -> Result<Self, String> {
        let id = WORKDIR_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir =
            std::env::temp_dir().join(format!("xdremux_tex_{tag}_{}_{}", std::process::id(), id));
        std::fs::create_dir_all(&dir)
            .map_err(|e| format!("create texture workdir {}: {e}", dir.display()))?;
        Ok(Self(dir))
    }

    pub(crate) fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for WorkDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// Returns true only on macOS 27+ Apple Silicon (`aarch64`).
pub fn native_texture_os_supported() -> bool {
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    {
        macos_product_major_version().unwrap_or(0) >= 27
    }
    #[cfg(not(all(target_os = "macos", target_arch = "aarch64")))]
    {
        false
    }
}

#[cfg(target_os = "macos")]
fn macos_product_major_version() -> Option<u32> {
    let mut buf = [0u8; 64];
    let mut len = buf.len();
    let name = c"kern.osproductversion";
    let rc = unsafe {
        libc::sysctlbyname(
            name.as_ptr(),
            buf.as_mut_ptr().cast(),
            &mut len,
            std::ptr::null_mut(),
            0,
        )
    };
    if rc != 0 || len == 0 {
        return None;
    }
    let slice = &buf[..len.min(buf.len())];
    let s = std::str::from_utf8(slice)
        .ok()?
        .trim_end_matches('\0')
        .trim();
    s.split('.').next()?.parse::<u32>().ok()
}

pub fn should_use_native_texture(mode: TextureInferenceMode) -> Result<bool, String> {
    match mode {
        TextureInferenceMode::Standard => Ok(false),
        TextureInferenceMode::Native => {
            if !native_texture_os_supported() {
                return Err(
                    "native Texture Styles requires macOS 27+ on Apple Silicon (arm64)".into(),
                );
            }
            let _ = discover_and_probe_adapter()?;
            Ok(true)
        }
        TextureInferenceMode::Auto => {
            if native_texture_os_supported() {
                // Once host is macOS 27+ arm64, require the native adapter rather than
                // silently falling back to black placeholder mattes.
                let _ = discover_and_probe_adapter()?;
                Ok(true)
            } else {
                Ok(false)
            }
        }
    }
}

pub fn native_texture_adapter_available() -> bool {
    native_texture_os_supported() && discover_and_probe_adapter().is_ok()
}

pub fn discover_and_probe_adapter() -> Result<PathBuf, String> {
    if let Some(env_path) = std::env::var_os("XDREMUX_TEXTURE_ADAPTER") {
        let p = PathBuf::from(env_path);
        return probe_adapter_binary(&p);
    }
    PROBED_ADAPTER
        .get_or_init(|| {
            for candidate in adapter_candidates() {
                if candidate.is_file() {
                    if let Ok(verified) = probe_adapter_binary(&candidate) {
                        return Ok(verified);
                    }
                }
            }
            Err(
                "xdremux-texture-adapter helper binary not found or probe failed \
                 (build xdremux/apple-texture-adapter or set XDREMUX_TEXTURE_ADAPTER)"
                    .into(),
            )
        })
        .clone()
}

#[cfg(unix)]
fn current_dylib_dir() -> Option<PathBuf> {
    let mut info: libc::Dl_info = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::dladdr(current_dylib_dir as *const libc::c_void, &mut info) };
    if rc == 0 || info.dli_fname.is_null() {
        return None;
    }
    let path = unsafe { std::ffi::CStr::from_ptr(info.dli_fname) }
        .to_str()
        .ok()?;
    Path::new(path).parent().map(Path::to_path_buf)
}

fn adapter_candidates() -> Vec<PathBuf> {
    let mut list = Vec::new();
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            list.push(dir.join("xdremux-texture-adapter"));
            list.push(dir.join("../Helpers/xdremux-texture-adapter"));
            list.push(dir.join("../Resources/xdremux-texture-adapter"));
            // Handle unit test binaries inside target/{debug,release}/deps/
            if let Some(p2) = dir.parent() {
                list.push(p2.join("xdremux-texture-adapter"));
            }
        }
    }
    #[cfg(unix)]
    if let Some(lib_dir) = current_dylib_dir() {
        list.push(lib_dir.join("xdremux-texture-adapter"));
        list.push(lib_dir.join("../Helpers/xdremux-texture-adapter"));
        list.push(lib_dir.join("../Resources/xdremux-texture-adapter"));
    }
    let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    list.push(manifest_dir.join("../apple-texture-adapter/.build/release/xdremux-texture-adapter"));
    list.push(manifest_dir.join("../apple-texture-adapter/.build/debug/xdremux-texture-adapter"));
    list
}

fn probe_adapter_binary(path: &Path) -> Result<PathBuf, String> {
    if !path.is_file() {
        return Err(format!("adapter binary missing: {}", path.display()));
    }
    let resp = run_adapter_request(
        path,
        &json!({
            "schema_version": TEXTURE_ADAPTER_SCHEMA_VERSION,
            "operation": "probe"
        }),
        "probe",
    )?;
    if resp.get("ok").and_then(Value::as_bool) != Some(true) {
        return Err(format!(
            "native texture adapter host capability probe failed: {resp}"
        ));
    }
    Ok(path.to_path_buf())
}

pub(crate) fn run_adapter_request(
    adapter: &Path,
    req: &Value,
    stage: &str,
) -> Result<Value, String> {
    run_adapter_request_with_cancel(adapter, req, stage, 0)
}

fn run_adapter_request_with_cancel(
    adapter: &Path,
    req: &Value,
    stage: &str,
    cancel_handle: u32,
) -> Result<Value, String> {
    crate::progress::check_cancelled_for(cancel_handle)?;
    let mut payload =
        serde_json::to_vec(req).map_err(|e| format!("{stage}: serialize adapter request: {e}"))?;
    payload.push(b'\n');

    let mut child = Command::new(adapter)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("{stage}: spawn {}: {e}", adapter.display()))?;

    if let Some(mut stdin) = child.stdin.take() {
        stdin
            .write_all(&payload)
            .map_err(|e| format!("{stage}: write adapter stdin: {e}"))?;
    }

    let deadline = Instant::now() + ADAPTER_TIMEOUT;
    loop {
        if let Err(cancel_err) = crate::progress::check_cancelled_for(cancel_handle) {
            let _ = child.kill();
            let _ = child.wait();
            return Err(cancel_err);
        }
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(format!(
                        "{stage}: xdremux-texture-adapter timed out after {}s",
                        ADAPTER_TIMEOUT.as_secs()
                    ));
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("{stage}: wait adapter: {e}"));
            }
        }
    }

    let out = child
        .wait_with_output()
        .map_err(|e| format!("{stage}: collect adapter output: {e}"))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(format!(
            "{stage}: xdremux-texture-adapter failed (exit {:?}): {stderr}",
            out.status.code()
        ));
    }
    let stdout = String::from_utf8(out.stdout)
        .map_err(|e| format!("{stage}: non-utf8 adapter response: {e}"))?;
    serde_json::from_str::<Value>(stdout.trim())
        .map_err(|e| format!("{stage}: parse adapter response json: {e}"))
}

#[cfg(unix)]
fn children_max_rss_kb() -> u64 {
    let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::getrusage(libc::RUSAGE_CHILDREN, &mut usage) };
    if rc != 0 {
        return 0;
    }
    #[cfg(target_os = "macos")]
    {
        (usage.ru_maxrss.max(0) as u64) / 1024
    }
    #[cfg(not(target_os = "macos"))]
    {
        usage.ru_maxrss.max(0) as u64
    }
}

#[cfg(not(unix))]
fn children_max_rss_kb() -> u64 {
    0
}

/// Kuhn-Munkres (Hungarian) maximum-weight bipartite assignment with explicit
/// unmatched threshold (`min_overlap`).
///
/// For `n_faces` faces and `n_insts` instances, builds a square padded matrix of
/// size `n = max(n_faces, n_insts) + n_faces` (each face also gets a dedicated
/// unmatched slack option with score `min_overlap - eps`) and solves exact min-cost
/// assignment so overlapping or out-of-order Vision instances never mispair.
pub fn match_faces_to_instances(
    overlaps: &[Vec<f64>],
    min_overlap: f64,
) -> Result<Vec<Option<usize>>, String> {
    let n_faces = overlaps.len();
    if n_faces == 0 {
        return Ok(Vec::new());
    }
    let n_insts = overlaps.iter().map(Vec::len).max().unwrap_or(0);
    for row in overlaps {
        if row.len() != n_insts {
            return Err("inconsistent overlap matrix width".into());
        }
    }
    if n_insts == 0 {
        return Ok(vec![None; n_faces]);
    }

    // Standard rectangular Hungarian on padded matrix of size dim x dim where
    // cols 0..n_insts are real instances and cols n_insts..n_insts+n_faces are unmatched options.
    // Maximize total sum of selected entries; an entry < min_overlap can never beat its slack column.
    let cols = n_insts + n_faces;
    let dim = cols.max(n_faces);
    let slack_score = min_overlap - 1e-9;

    // Convert to min-cost non-negative matrix: cost = max_val - weight
    let mut max_w = min_overlap;
    for row in overlaps {
        for &w in row {
            if w.is_finite() && w > max_w {
                max_w = w;
            }
        }
    }
    let big = max_w + 10.0;
    let mut cost = vec![vec![big; dim]; dim];
    for r in 0..n_faces {
        for c in 0..n_insts {
            let w = overlaps[r][c];
            if w.is_finite() && w >= min_overlap {
                cost[r][c] = max_w - w;
            }
        }
        // Unmatched slack column strictly for face r:
        cost[r][n_insts + r] = max_w - slack_score;
    }
    for r in n_faces..dim {
        for c in 0..dim {
            cost[r][c] = 0.0;
        }
    }

    // 1-indexed Kuhn-Munkres (O(dim^3))
    let mut u = vec![0.0f64; dim + 1];
    let mut v = vec![0.0f64; dim + 1];
    let mut p = vec![0usize; dim + 1];
    let mut way = vec![0usize; dim + 1];

    for i in 1..=dim {
        p[0] = i;
        let mut j0 = 0usize;
        let mut minv = vec![f64::INFINITY; dim + 1];
        let mut used = vec![false; dim + 1];
        loop {
            used[j0] = true;
            let i0 = p[j0];
            let mut delta = f64::INFINITY;
            let mut j1 = 0usize;
            for j in 1..=dim {
                if !used[j] {
                    let cur = cost[i0 - 1][j - 1] - u[i0] - v[j];
                    if cur < minv[j] {
                        minv[j] = cur;
                        way[j] = j0;
                    }
                    if minv[j] < delta {
                        delta = minv[j];
                        j1 = j;
                    }
                }
            }
            for j in 0..=dim {
                if used[j] {
                    u[p[j]] += delta;
                    v[j] -= delta;
                } else {
                    minv[j] -= delta;
                }
            }
            j0 = j1;
            if p[j0] == 0 {
                break;
            }
        }
        loop {
            let j1 = way[j0];
            p[j0] = p[j1];
            j0 = j1;
            if j0 == 0 {
                break;
            }
        }
    }

    let mut out = vec![None; n_faces];
    let mut used_insts = HashSet::new();
    for j in 1..=dim {
        let r = p[j];
        if r >= 1 && r <= n_faces && j - 1 < n_insts {
            let inst_idx = j - 1;
            let w = overlaps[r - 1][inst_idx];
            if w.is_finite() && w >= min_overlap {
                if !used_insts.insert(inst_idx) {
                    return Err("duplicate instance assignment".into());
                }
                out[r - 1] = Some(inst_idx);
            }
        }
    }
    Ok(out)
}

/// Transform normalized top-left upright point `(x, y)` in `[0, 1]^2` into unrotated
/// storage normalized coordinates matching EXIF Orientation `1..=8`.
pub fn norm_point_upright_to_storage(x: f64, y: f64, exif_orient: u16) -> (f64, f64) {
    match exif_orient {
        2 => (1.0 - x, y),
        3 => (1.0 - x, 1.0 - y),
        4 => (x, 1.0 - y),
        5 => (y, x),
        6 => (y, 1.0 - x), // storage -> display 90 CW; inverse 90 CCW
        7 => (1.0 - y, 1.0 - x),
        8 => (1.0 - y, x), // storage -> display 90 CCW; inverse 90 CW
        _ => (x, y),
    }
}

pub fn norm_rect_upright_to_storage(rect: &Value, exif_orient: u16) -> Result<Value, String> {
    if exif_orient <= 1 {
        return Ok(rect.clone());
    }
    let x0 = rect
        .get("x")
        .and_then(Value::as_f64)
        .ok_or("rect missing x")?;
    let y0 = rect
        .get("y")
        .and_then(Value::as_f64)
        .ok_or("rect missing y")?;
    let w = rect
        .get("width")
        .and_then(Value::as_f64)
        .ok_or("rect missing width")?;
    let h = rect
        .get("height")
        .and_then(Value::as_f64)
        .ok_or("rect missing height")?;
    let corners = [
        norm_point_upright_to_storage(x0, y0, exif_orient),
        norm_point_upright_to_storage(x0 + w, y0, exif_orient),
        norm_point_upright_to_storage(x0, y0 + h, exif_orient),
        norm_point_upright_to_storage(x0 + w, y0 + h, exif_orient),
    ];
    let min_x = corners.iter().map(|c| c.0).fold(f64::INFINITY, f64::min);
    let max_x = corners
        .iter()
        .map(|c| c.0)
        .fold(f64::NEG_INFINITY, f64::max);
    let min_y = corners.iter().map(|c| c.1).fold(f64::INFINITY, f64::min);
    let max_y = corners
        .iter()
        .map(|c| c.1)
        .fold(f64::NEG_INFINITY, f64::max);
    Ok(json!({
        "x": min_x,
        "y": min_y,
        "width": max_x - min_x,
        "height": max_y - min_y,
    }))
}

pub fn transform_person_upright_to_storage(
    mut person: Value,
    exif_orient: u16,
) -> Result<Value, String> {
    if exif_orient <= 1 {
        return Ok(person);
    }
    let obj = person
        .as_object_mut()
        .ok_or("person entry must be a JSON object")?;
    for key in ["faceROI", "faceSkinROI", "instanceROI"] {
        if let Some(rect) = obj.get(key) {
            obj.insert(key.into(), norm_rect_upright_to_storage(rect, exif_orient)?);
        }
    }
    if let Some(Value::Array(lms)) = obj.get_mut("faceLandmarks") {
        for lm in lms {
            if let Some(pt) = lm.get_mut("point").and_then(Value::as_object_mut) {
                let x = pt.get("x").and_then(Value::as_f64).unwrap_or(0.0);
                let y = pt.get("y").and_then(Value::as_f64).unwrap_or(0.0);
                let (sx, sy) = norm_point_upright_to_storage(x, y, exif_orient);
                pt.insert("x".into(), json!(sx));
                pt.insert("y".into(), json!(sy));
            }
        }
    }
    if matches!(exif_orient, 5..=8) {
        if let Some(sc) = obj
            .get_mut("faceROIAndLandmarksROIRelativeScalingROI")
            .and_then(Value::as_object_mut)
        {
            let x = sc.get("x").cloned().unwrap_or(json!(0));
            let y = sc.get("y").cloned().unwrap_or(json!(0));
            let w = sc.get("width").cloned().unwrap_or(json!(1));
            let h = sc.get("height").cloned().unwrap_or(json!(1));
            sc.insert("x".into(), y);
            sc.insert("y".into(), x);
            sc.insert("width".into(), h);
            sc.insert("height".into(), w);
        }
    }
    Ok(person)
}

/// Inverse of EXIF orientation transform on an L8 grayscale buffer `(width x height)`.
pub fn transform_l8_upright_to_storage(
    src: &[u8],
    width: u32,
    height: u32,
    exif_orient: u16,
) -> Result<(Vec<u8>, u32, u32), String> {
    let w = width as usize;
    let h = height as usize;
    if w == 0 || h == 0 || src.len() != w * h {
        return Err(format!(
            "invalid L8 buffer size {} for {}x{}",
            src.len(),
            width,
            height
        ));
    }
    if exif_orient <= 1 {
        return Ok((src.to_vec(), width, height));
    }
    let (dw, dh) = if matches!(exif_orient, 5..=8) {
        (h, w)
    } else {
        (w, h)
    };
    let mut dst = vec![0u8; dw * dh];
    // Map upright pixel (sx in 0..w, sy in 0..h) -> storage (dx in 0..dw, dy in 0..dh),
    // matching norm_point_upright_to_storage.
    for sy in 0..h {
        for sx in 0..w {
            let (dx, dy) = match exif_orient {
                2 => (w - 1 - sx, sy),
                3 => (w - 1 - sx, h - 1 - sy),
                4 => (sx, h - 1 - sy),
                5 => (sy, sx),
                6 => (sy, w - 1 - sx),
                7 => (h - 1 - sy, w - 1 - sx),
                8 => (h - 1 - sy, sx),
                _ => (sx, sy),
            };
            dst[dy * dw + dx] = src[sy * w + sx];
        }
    }
    Ok((dst, dw as u32, dh as u32))
}

fn sha256_hex(bytes: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(bytes);
    format!("{:x}", h.finalize())
}

fn resolve_storage_orientation(source_bytes: &[u8], prep_exif_orient: u16) -> u16 {
    if let Ok(meta) = isobmff::parse_source_meta(source_bytes) {
        let mut irot = 0u8;
        let mut imir = None;
        if let Some(ipma) = meta
            .ipma_entries
            .iter()
            .find(|e| e.item_id == meta.primary_id)
        {
            for &(idx, _) in &ipma.associations {
                if let Some(prop) = meta.props.iter().find(|p| p.index == idx) {
                    if let Ok(turns) = isobmff::irot_quarter_turns(&prop.raw) {
                        irot = turns;
                    }
                    if let Ok(axis) = isobmff::imir_axis(&prop.raw) {
                        imir = Some(axis);
                    }
                }
            }
        }
        if imir.is_none() && irot != 0 {
            return match irot {
                1 => ExifOrientation::Rotate90CounterClockwise.to_u16(),
                2 => ExifOrientation::Rotate180.to_u16(),
                3 => ExifOrientation::Rotate90Clockwise.to_u16(),
                _ => 1,
            };
        }
    }
    prep_exif_orient
}

/// Run the full Apple-native E2 pipeline (prepare -> infer -> match -> Studio statistics
/// -> coordinate/mask storage alignment -> Standard plist + encoded carrier HEICs).
pub fn infer_texture_styles(
    source_bytes: &[u8],
    grain_seed: u64,
) -> Result<TextureInferResult, String> {
    infer_texture_styles_with_cancel(source_bytes, grain_seed, 0)
}

/// Cancellable variant of [`infer_texture_styles`].
pub fn infer_texture_styles_with_cancel(
    source_bytes: &[u8],
    grain_seed: u64,
    cancel_handle: u32,
) -> Result<TextureInferResult, String> {
    crate::progress::check_cancelled_for(cancel_handle)?;
    let adapter = discover_and_probe_adapter()?;
    let t_total = Instant::now();
    let mut timings = TextureTimings::default();
    let work = WorkDir::new("infer")?;

    let src_path = work.path().join("source.heic");
    std::fs::write(&src_path, source_bytes)
        .map_err(|e| format!("prepare: write temp source: {e}"))?;

    let prep_dir = work.path().join("prep");
    let t_p = Instant::now();
    run_adapter_request_with_cancel(
        &adapter,
        &json!({
            "schema_version": TEXTURE_ADAPTER_SCHEMA_VERSION,
            "operation": "texture-prepare",
            "input_path": src_path,
            "output_path": prep_dir,
            "texture": { "max_dimension": ANALYSIS_MAX_DIMENSION },
        }),
        "prepare",
        cancel_handle,
    )?;
    timings.prepare_ms = t_p.elapsed().as_millis() as u64;
    crate::progress::check_cancelled_for(cancel_handle)?;

    let input_json: Value = serde_json::from_slice(
        &std::fs::read(prep_dir.join("input.json"))
            .map_err(|e| format!("prepare: read input.json: {e}"))?,
    )
    .map_err(|e| format!("prepare: parse input.json: {e}"))?;
    if input_json.get("source_unchanged").and_then(Value::as_bool) != Some(true) {
        return Err("prepare: adapter modified source unexpectedly".into());
    }
    let prep_orient = input_json
        .get("source_orientation")
        .and_then(Value::as_u64)
        .unwrap_or(1) as u16;
    let exif_orient = resolve_storage_orientation(source_bytes, prep_orient);
    let analysis_w = input_json
        .get("working_width")
        .and_then(Value::as_u64)
        .unwrap_or(0) as u32;
    let analysis_h = input_json
        .get("working_height")
        .and_then(Value::as_u64)
        .unwrap_or(0) as u32;
    if analysis_w == 0 || analysis_h == 0 {
        return Err("prepare: working image has zero dimensions".into());
    }

    let working_png = prep_dir.join("working.png");
    let infer_dir = work.path().join("infer");
    let t_i = Instant::now();
    run_adapter_request_with_cancel(
        &adapter,
        &json!({
            "schema_version": TEXTURE_ADAPTER_SCHEMA_VERSION,
            "operation": "texture-infer",
            "input_path": working_png,
            "output_path": infer_dir,
        }),
        "infer",
        cancel_handle,
    )?;
    timings.infer_ms = t_i.elapsed().as_millis() as u64;
    crate::progress::check_cancelled_for(cancel_handle)?;

    let cp: Value = serde_json::from_slice(
        &std::fs::read(infer_dir.join("carrier-production.json"))
            .map_err(|e| format!("infer: read carrier-production.json: {e}"))?,
    )
    .map_err(|e| format!("infer: parse carrier-production.json: {e}"))?;
    if cp.get("stage").and_then(Value::as_str) != Some("finished") {
        return Err(format!(
            "infer: unfinished stage {:?} exception {:?}",
            cp.get("stage"),
            cp.get("exception")
        ));
    }
    if cp.get("exception").is_some() {
        return Err(format!("infer: native exception {:?}", cp.get("exception")));
    }

    // Cross-validate matched people & Hungarian invariants
    let people_raw = cp
        .get("people")
        .and_then(Value::as_array)
        .ok_or("infer: missing people array")?;
    let inst_resources = cp
        .get("instance_resources")
        .and_then(Value::as_array)
        .ok_or("infer: missing instance_resources")?;
    let mut inst_by_role: BTreeMap<String, &Value> = BTreeMap::new();
    for ir in inst_resources {
        if let Some(role) = ir.get("role").and_then(Value::as_str) {
            inst_by_role.insert(role.to_string(), ir);
        }
    }

    let mut seen_keys = HashSet::new();
    let mut seen_roles = HashSet::new();
    let mut seen_faces = HashSet::new();
    let tuning = json!({
        "hardware_model": "iPhone19,2",
        "port_type": "PortTypeBack",
        "capture_mode": "Still",
        "preset": "Studio",
        "capture_type": "LF",
    });

    let t_s = Instant::now();
    let mut people_plist_vals = Vec::with_capacity(people_raw.len());
    let mut matched_instance_entries = Vec::with_capacity(people_raw.len());
    let mut instance_keys = Vec::with_capacity(people_raw.len());

    for (p_idx, p_entry) in people_raw.iter().enumerate() {
        let face_idx = p_entry
            .get("face_index")
            .and_then(Value::as_u64)
            .ok_or_else(|| format!("infer: person {p_idx} missing face_index"))?;
        let overlap = p_entry
            .get("face_probability_overlap")
            .and_then(Value::as_f64)
            .unwrap_or(0.0);
        if overlap < MIN_FACE_INSTANCE_OVERLAP {
            return Err(format!(
                "infer: person {p_idx} overlap {overlap} below minimum {MIN_FACE_INSTANCE_OVERLAP}"
            ));
        }
        let role = p_entry
            .get("instance_role")
            .and_then(Value::as_str)
            .ok_or_else(|| format!("infer: person {p_idx} missing instance_role"))?;
        let ref_key = p_entry
            .get("instance_reference_key")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| format!("infer: person {p_idx} missing instance_reference_key"))?;
        if !seen_faces.insert(face_idx)
            || !seen_roles.insert(role.to_string())
            || !seen_keys.insert(ref_key.to_string())
        {
            return Err(format!(
                "infer: duplicate face/role/key assignment for person {p_idx}"
            ));
        }
        let inst_meta = inst_by_role
            .get(role)
            .copied()
            .ok_or_else(|| format!("infer: missing instance resource for role {role}"))?;
        matched_instance_entries.push((role.to_string(), ref_key.to_string(), inst_meta));
        instance_keys.push(ref_key.to_string());

        let mut merged_person: Option<serde_json::Map<String, Value>> = None;
        let mut image_stats = serde_json::Map::new();
        for (eff, stat_key, required) in [
            ("Mattify", "Mattify", true),
            ("UnderEyeBrighten", "UnderEyeBrightening", false),
            ("SkinSmoothStandalone", "SkinSmoothingStandalone", false),
        ] {
            crate::progress::check_cancelled_for(cancel_handle)?;
            let stat_out = work.path().join(format!("stat_p{p_idx}_{eff}.json"));
            run_adapter_request_with_cancel(
                &adapter,
                &json!({
                    "schema_version": TEXTURE_ADAPTER_SCHEMA_VERSION,
                    "operation": "texture-statistics",
                    "input_path": working_png,
                    "output_path": stat_out,
                    "texture": {
                        "context_path": infer_dir,
                        "person_index": p_idx as u32,
                        "effect": eff,
                        "tuning": tuning,
                    }
                }),
                &format!("statistics/{eff}"),
                cancel_handle,
            )?;
            let st: Value = serde_json::from_slice(
                &std::fs::read(&stat_out)
                    .map_err(|e| format!("statistics/{eff}: read output: {e}"))?,
            )
            .map_err(|e| format!("statistics/{eff}: parse output: {e}"))?;
            if st.get("stage").and_then(Value::as_str) != Some("finished") {
                return Err(format!(
                    "statistics/{eff}: failed stage {:?}",
                    st.get("stage")
                ));
            }
            let np = st
                .get("normalized_person_with_stats")
                .and_then(Value::as_object)
                .ok_or_else(|| format!("statistics/{eff}: missing normalized_person_with_stats"))?;
            if merged_person.is_none() {
                merged_person = Some(np.clone());
            }
            if let Some(sub_stats) = np
                .get("imageStats")
                .and_then(Value::as_object)
                .and_then(|m| m.get(stat_key))
            {
                image_stats.insert(stat_key.to_string(), sub_stats.clone());
            } else if required {
                return Err(format!(
                    "statistics/{eff}: missing required {stat_key} payload"
                ));
            }
        }
        let mut p_obj = merged_person.ok_or("statistics: empty person payload")?;
        p_obj.insert("imageStats".into(), Value::Object(image_stats));
        p_obj.insert("instanceMaskReferenceKey".into(), json!(ref_key));
        let aligned = transform_person_upright_to_storage(Value::Object(p_obj), exif_orient)?;
        people_plist_vals.push(aligned);
    }
    timings.statistics_ms = t_s.elapsed().as_millis() as u64;

    let people_count = people_plist_vals.len();
    let plist_bytes = texture_plist_bytes(grain_seed, people_plist_vals)?;

    // Collect/encode L8 codec carriers aligned to primary storage orientation
    let t_e = Instant::now();
    let (mask_w, mask_h) = mask_carrier_dims(analysis_w, analysis_h);
    let (storage_w, storage_h) = if matches!(exif_orient, 5..=8) {
        (mask_h, mask_w)
    } else {
        (mask_w, mask_h)
    };

    let mut semantic_flags = crate::styles_native::SemanticFlags::default();
    let mut load_or_encode_carrier = |role: &str,
                                      l8_file: &str,
                                      uri: &str,
                                      ref_key: Option<String>,
                                      expected_sha: Option<&str>|
     -> Result<TextureMaskCarrier, String> {
        let l8_path = infer_dir.join(l8_file);
        let l8_bytes = std::fs::read(&l8_path)
            .map_err(|e| format!("encode_l8: read {}: {e}", l8_path.display()))?;
        if l8_bytes.len() != (analysis_w as usize) * (analysis_h as usize) {
            return Err(format!(
                "encode_l8: {} length {} != {}x{}",
                l8_file,
                l8_bytes.len(),
                analysis_w,
                analysis_h
            ));
        }
        if let Some(sha) = expected_sha {
            if sha256_hex(&l8_bytes) != sha {
                return Err(format!("encode_l8: sha256 mismatch on {l8_file}"));
            }
        }
        semantic_flags.measure(role, &l8_bytes);
        let codec_heic = if exif_orient <= 1 {
            let cp_path = infer_dir.join(format!("codec-{role}.heic"));
            std::fs::read(&cp_path)
                .map_err(|e| format!("encode_l8: read {}: {e}", cp_path.display()))?
        } else {
            let scaled = downsample_l8(&l8_bytes, analysis_w, analysis_h, mask_w, mask_h);
            let (rot_bytes, rw, rh) =
                transform_l8_upright_to_storage(&scaled, mask_w, mask_h, exif_orient)?;
            let rot_l8 = work.path().join(format!("rot-{role}.l8"));
            let rot_heic = work.path().join(format!("codec-rot-{role}.heic"));
            std::fs::write(&rot_l8, &rot_bytes)
                .map_err(|e| format!("encode_l8: write {}: {e}", rot_l8.display()))?;
            run_adapter_request_with_cancel(
                &adapter,
                &json!({
                    "schema_version": TEXTURE_ADAPTER_SCHEMA_VERSION,
                    "operation": "texture-encode-l8",
                    "input_path": rot_l8,
                    "output_path": rot_heic,
                    "texture": { "width": rw, "height": rh }
                }),
                &format!("encode_l8/{role}"),
                cancel_handle,
            )?;
            std::fs::read(&rot_heic)
                .map_err(|e| format!("encode_l8: read {}: {e}", rot_heic.display()))?
        };
        Ok(TextureMaskCarrier {
            auxiliary_type: uri.to_string(),
            codec_heic,
            instance_reference_key: ref_key,
        })
    };

    let res_list = cp
        .get("resources")
        .and_then(Value::as_array)
        .ok_or("infer: missing resources array")?;
    let mut part_sha: BTreeMap<String, String> = BTreeMap::new();
    for r in res_list {
        if let (Some(role), Some(sha)) = (
            r.get("role").and_then(Value::as_str),
            r.get("sha256").and_then(Value::as_str),
        ) {
            part_sha.insert(role.to_string(), sha.to_string());
        }
    }

    let mut part_masks = Vec::with_capacity(NATIVE_PART_ROLES.len());
    for &(role, uri) in NATIVE_PART_ROLES {
        crate::progress::check_cancelled_for(cancel_handle)?;
        let sha = part_sha.get(role).map(String::as_str);
        part_masks.push(load_or_encode_carrier(
            role,
            &format!("{role}.l8"),
            uri,
            None,
            sha,
        )?);
    }

    let mut instance_masks = Vec::with_capacity(matched_instance_entries.len());
    for (role, ref_key, inst_meta) in matched_instance_entries {
        crate::progress::check_cancelled_for(cancel_handle)?;
        let file = inst_meta
            .get("file")
            .and_then(Value::as_str)
            .ok_or_else(|| format!("infer: instance {role} missing file"))?;
        let sha = inst_meta.get("sha256").and_then(Value::as_str);
        instance_masks.push(load_or_encode_carrier(
            &role,
            file,
            PERSON_INSTANCES_URI,
            Some(ref_key),
            sha,
        )?);
    }

    timings.encode_ms = t_e.elapsed().as_millis() as u64;
    timings.total_ms = t_total.elapsed().as_millis() as u64;
    timings.peak_children_rss_kb = children_max_rss_kb();

    Ok(TextureInferResult {
        semantic_flags,
        plist_bytes,
        part_masks,
        instance_masks,
        people_count,
        instance_keys,
        storage_width: storage_w,
        storage_height: storage_h,
        analysis_width: analysis_w,
        analysis_height: analysis_h,
        source_orientation: exif_orient,
        timings,
    })
}

/// Encode a storage-oriented `width x height` L8 plane as a standalone carrier
/// HEIC via `xdremux-texture-adapter` (`texture-encode-l8`), e.g. for preserving a
/// real Huawei `RfDataB` person contour on `semanticpersonmatte`.
pub fn encode_l8_plane_with_native_adapter(
    l8_bytes: &[u8],
    width: u32,
    height: u32,
    cancel_handle: u32,
) -> Result<Vec<u8>, String> {
    crate::progress::check_cancelled_for(cancel_handle)?;
    let expected = (width as usize)
        .checked_mul(height as usize)
        .ok_or("encode_l8: dimension overflow")?;
    if width == 0 || height == 0 || l8_bytes.len() != expected {
        return Err(format!(
            "encode_l8: buffer length {} != {}x{}",
            l8_bytes.len(),
            width,
            height
        ));
    }
    let adapter = discover_and_probe_adapter()?;
    let work = WorkDir::new("encode_contour")?;
    let l8_path = work.path().join("contour.l8");
    let heic_path = work.path().join("contour.heic");
    std::fs::write(&l8_path, l8_bytes).map_err(|e| format!("encode_l8: write contour: {e}"))?;
    run_adapter_request_with_cancel(
        &adapter,
        &json!({
            "schema_version": TEXTURE_ADAPTER_SCHEMA_VERSION,
            "operation": "texture-encode-l8",
            "input_path": l8_path,
            "output_path": heic_path,
            "texture": { "width": width, "height": height }
        }),
        "encode_l8/huawei_contour",
        cancel_handle,
    )?;
    std::fs::read(&heic_path).map_err(|e| format!("encode_l8: read contour heic: {e}"))
}

pub(crate) fn texture_plist_bytes(
    grain_seed: u64,
    people_plist_vals: Vec<Value>,
) -> Result<Vec<u8>, String> {
    // Build Standard output binary plist (Tuning = Studio, final Preset = Standard, caller grain_seed)
    let mut plist_obj = serde_json::Map::new();
    plist_obj.insert("Preset".into(), json!("Standard"));
    plist_obj.insert("CaptureType".into(), json!("LF"));
    plist_obj.insert("CaptureMode".into(), json!("Still"));
    plist_obj.insert("PortType".into(), json!("PortTypeBack"));
    plist_obj.insert("HardwareModel".into(), json!("iPhone19,2"));
    plist_obj.insert("TextureStylePeopleDataVersion".into(), json!(3u64));
    plist_obj.insert("FilmGrainSeed".into(), json!(grain_seed));
    if !people_plist_vals.is_empty() {
        plist_obj.insert(
            "TextureStylePostProcessedPeopleData".into(),
            Value::Array(people_plist_vals),
        );
    }
    let mut writer = BplistWriter::new();
    let root = writer.add_json_value(&Value::Object(plist_obj))?;
    Ok(writer.finish(root))
}

fn mask_carrier_dims(w: u32, h: u32) -> (u32, u32) {
    let limit = MASK_CARRIER_MAX_DIMENSION;
    if w <= limit && h <= limit {
        return (w, h);
    }
    if w >= h {
        let th = ((h as f64) * (limit as f64) / (w as f64)).round() as u32;
        (limit, (th.saturating_add(1) & !1).max(2))
    } else {
        let tw = ((w as f64) * (limit as f64) / (h as f64)).round() as u32;
        ((tw.saturating_add(1) & !1).max(2), limit)
    }
}

fn downsample_l8(src: &[u8], sw: u32, sh: u32, tw: u32, th: u32) -> Vec<u8> {
    if sw == tw && sh == th {
        return src.to_vec();
    }
    let (sw, sh, tw, th) = (sw as usize, sh as usize, tw as usize, th as usize);
    let mut out = vec![0u8; tw * th];
    for y in 0..th {
        let sy0 = (y * sh) / th;
        let sy1 = (((y + 1) * sh) / th).max(sy0 + 1).min(sh);
        for x in 0..tw {
            let sx0 = (x * sw) / tw;
            let sx1 = (((x + 1) * sw) / tw).max(sx0 + 1).min(sw);
            let mut sum = 0u64;
            let mut cnt = 0u64;
            for sy in sy0..sy1 {
                let row = &src[sy * sw..];
                for &v in &row[sx0..sx1] {
                    sum += v as u64;
                    cnt += 1;
                }
            }
            out[y * tw + x] = if cnt > 0 {
                ((sum + cnt / 2) / cnt) as u8
            } else {
                0
            };
        }
    }
    out
}

fn plist_dict_get<'a>(entries: &'a [(String, PlistValue)], key: &str) -> Option<&'a PlistValue> {
    entries.iter().find(|(k, _)| k == key).map(|(_, v)| v)
}

fn extract_written_person_stats(
    heic_bytes: &[u8],
) -> Result<Vec<(String, Vec<(String, PlistValue)>)>, String> {
    let meta = isobmff::parse_source_meta(heic_bytes)
        .map_err(|e| format!("readback: parse candidate HEIC: {e}"))?;
    let ts_item = meta
        .items
        .iter()
        .find(|i| {
            i.itype == "uri "
                && i.raw_infe
                    .windows(TEXTURE_STYLES_URI.len())
                    .any(|w| w == TEXTURE_STYLES_URI.as_bytes())
        })
        .ok_or("readback: candidate HEIC missing texture_styles item")?;
    let payload = iso_validate::read_item_payload(heic_bytes, &meta, ts_item.item_id)
        .map_err(|e| format!("readback: read texture_styles payload: {e}"))?;
    let root = styles_bplist::read_dict(&payload)
        .map_err(|e| format!("readback: decode texture_styles plist: {e}"))?;
    let Some(PlistValue::Array(people)) =
        plist_dict_get(&root, "TextureStylePostProcessedPeopleData")
    else {
        return Ok(Vec::new());
    };
    let mut out = Vec::with_capacity(people.len());
    for (idx, p) in people.iter().enumerate() {
        let PlistValue::Dict(pdict) = p else {
            return Err(format!("readback: written person[{idx}] is not a dict"));
        };
        let key = match plist_dict_get(pdict, "instanceMaskReferenceKey") {
            Some(PlistValue::Str(s)) if !s.is_empty() => s.clone(),
            _ => return Err(format!("readback: written person[{idx}] missing key")),
        };
        let stats = match plist_dict_get(pdict, "imageStats") {
            Some(PlistValue::Dict(d)) => d.clone(),
            _ => {
                return Err(format!(
                    "readback: written person[{idx}] missing imageStats"
                ))
            }
        };
        out.push((key, stats));
    }
    Ok(out)
}

fn plist_matches_json_value(expected: &PlistValue, actual: &Value) -> bool {
    match (expected, actual) {
        (PlistValue::Bool(eb), Value::Bool(ab)) => eb == ab,
        (PlistValue::Int(ei), Value::Number(an)) => {
            an.as_u64() == Some(*ei)
                || an.as_i64().is_some_and(|v| v >= 0 && v as u64 == *ei)
                || an.as_f64().is_some_and(|f| (f - *ei as f64).abs() <= 1e-4)
        }
        (PlistValue::Real(er), Value::Number(an)) => an.as_f64().is_some_and(|ar| {
            let tol = 1e-4f64.max(er.abs() * 1e-4);
            (er - ar).abs() <= tol
        }),
        (PlistValue::Str(es), Value::String(as_)) => es == as_,
        (PlistValue::Array(ea), Value::Array(aa)) => {
            ea.len() == aa.len()
                && ea
                    .iter()
                    .zip(aa.iter())
                    .all(|(ev, av)| plist_matches_json_value(ev, av))
        }
        (PlistValue::Dict(ed), Value::Object(am)) => ed
            .iter()
            .all(|(k, ev)| am.get(k).is_some_and(|av| plist_matches_json_value(ev, av))),
        (PlistValue::Data(ed), Value::Array(aa)) => {
            ed.len() == aa.len()
                && ed
                    .iter()
                    .zip(aa.iter())
                    .all(|(&b, av)| av.as_u64() == Some(b as u64))
        }
        _ => false,
    }
}

/// Run `NeutrinoCore` `texture-readback` against `heic_bytes` on macOS 27+ arm64
/// and verify that asset loading, semantic properties, texture properties, and
/// person count match expectations.
pub fn verify_heif_with_native_readback(
    heic_bytes: &[u8],
    expected_people: usize,
    expected_keys: &[String],
) -> Result<TextureReadbackResult, String> {
    verify_heif_with_native_readback_with_cancel(heic_bytes, expected_people, expected_keys, 0)
}

/// Cancellable variant of [`verify_heif_with_native_readback`].
pub fn verify_heif_with_native_readback_with_cancel(
    heic_bytes: &[u8],
    expected_people: usize,
    expected_keys: &[String],
    cancel_handle: u32,
) -> Result<TextureReadbackResult, String> {
    crate::progress::check_cancelled_for(cancel_handle)?;
    let adapter = discover_and_probe_adapter()?;
    let work = WorkDir::new("readback")?;
    let in_path = work.path().join("candidate.heic");
    let out_json = work.path().join("readback.json");
    std::fs::write(&in_path, heic_bytes).map_err(|e| format!("readback: write temp file: {e}"))?;

    run_adapter_request_with_cancel(
        &adapter,
        &json!({
            "schema_version": TEXTURE_ADAPTER_SCHEMA_VERSION,
            "operation": "texture-readback",
            "input_path": in_path,
            "output_path": out_json,
        }),
        "readback",
        cancel_handle,
    )?;
    let raw: Value = serde_json::from_slice(
        &std::fs::read(&out_json).map_err(|e| format!("readback: read json: {e}"))?,
    )
    .map_err(|e| format!("readback: parse json: {e}"))?;

    let load = raw.get("load").and_then(Value::as_bool).unwrap_or(false);
    let asset_loaded = raw.get("asset_loaded").and_then(Value::as_i64).unwrap_or(0);
    let tp = raw
        .get("texture_properties_present")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    let pcount = raw
        .get("texture_person_count")
        .and_then(Value::as_u64)
        .unwrap_or(0) as usize;
    let instance_keys: Vec<String> = raw
        .get("native_person_data_readback")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|p| p.get("instanceMaskReferenceKey").and_then(Value::as_str))
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();

    if !load || asset_loaded != 1 {
        return Err(format!(
            "readback: NeutrinoCore failed to load HEIC (load={load}, asset_loaded={asset_loaded}, error={:?})",
            raw.get("asset_error")
        ));
    }
    if tp != 1 {
        return Err(format!(
            "readback: texture_properties_present={tp} (expected 1)"
        ));
    }
    if pcount != expected_people {
        return Err(format!(
            "readback: texture_person_count={pcount} != expected {expected_people}"
        ));
    }
    if !expected_keys.is_empty() && instance_keys != expected_keys {
        return Err(format!(
            "readback: instance keys {instance_keys:?} != expected {expected_keys:?}"
        ));
    }

    let written_stats = extract_written_person_stats(heic_bytes)?;
    let rb_people = raw
        .get("native_person_data_readback")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    if rb_people.len() != expected_people || rb_people.len() != written_stats.len() {
        return Err(format!(
            "readback: native_person_data_readback len {} != expected {} (written {})",
            rb_people.len(),
            expected_people,
            written_stats.len()
        ));
    }
    for (idx, ((exp_key, exp_stats), rb_entry)) in
        written_stats.iter().zip(rb_people.iter()).enumerate()
    {
        let rb_key = rb_entry
            .get("instanceMaskReferenceKey")
            .and_then(Value::as_str)
            .unwrap_or("");
        if rb_key != exp_key {
            return Err(format!(
                "readback: person[{idx}] key '{rb_key}' != written '{exp_key}'"
            ));
        }
        let rb_stats = rb_entry
            .get("imageStats")
            .and_then(Value::as_object)
            .ok_or_else(|| format!("readback: person[{idx}] ({exp_key}) missing imageStats"))?;
        if !rb_stats.contains_key("Mattify") {
            return Err(format!(
                "readback: person[{idx}] ({exp_key}) missing imageStats.Mattify"
            ));
        }
        for (stat_name, stat_val) in exp_stats {
            let Some(rb_stat_val) = rb_stats.get(stat_name) else {
                return Err(format!(
                    "readback: person[{idx}] ({exp_key}) missing imageStats.{stat_name}"
                ));
            };
            if !plist_matches_json_value(stat_val, rb_stat_val) {
                return Err(format!(
                    "readback: person[{idx}] ({exp_key}) imageStats.{stat_name} mismatch"
                ));
            }
        }
    }

    Ok(TextureReadbackResult {
        load,
        asset_loaded,
        texture_properties_present: tp,
        texture_person_count: pcount,
        instance_keys,
        raw,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hungarian_matches_swapped_and_separated_instances_above_threshold() {
        // Face 0 overlaps strongest with Instance 1; Face 1 overlaps strongest with Instance 0.
        let overlaps = vec![vec![0.05, 0.91], vec![0.88, 0.03]];
        let assigned = match_faces_to_instances(&overlaps, MIN_FACE_INSTANCE_OVERLAP).unwrap();
        assert_eq!(assigned, vec![Some(1), Some(0)]);

        // Multi-instance single face (e.g. background person/object with low overlap): picks strongest only.
        let one_face = vec![vec![0.04, 0.95]];
        assert_eq!(
            match_faces_to_instances(&one_face, MIN_FACE_INSTANCE_OVERLAP).unwrap(),
            vec![Some(1)]
        );

        // Below threshold 0.02 -> stays unmatched (None).
        let below_thresh = vec![vec![0.019, 0.01]];
        assert_eq!(
            match_faces_to_instances(&below_thresh, MIN_FACE_INSTANCE_OVERLAP).unwrap(),
            vec![None]
        );

        // Zero faces with non-human instances -> empty result.
        let empty: Vec<Vec<f64>> = Vec::new();
        assert!(match_faces_to_instances(&empty, MIN_FACE_INSTANCE_OVERLAP)
            .unwrap()
            .is_empty());
    }

    #[test]
    fn l8_and_point_transforms_invert_across_all_8_orientations() {
        // Distinct 4x3 L8 grid: value = y * 4 + x
        let w = 4u32;
        let h = 3u32;
        let src: Vec<u8> = (0..(w * h) as u8).collect();
        for orient in 1u16..=8 {
            let (stor, sw, sh) = transform_l8_upright_to_storage(&src, w, h, orient).unwrap();
            assert_eq!(stor.len(), src.len());
            if matches!(orient, 5..=8) {
                assert_eq!((sw, sh), (h, w));
            } else {
                assert_eq!((sw, sh), (w, h));
            }
            // Also verify corner pixel moves to expected normalized position:
            // Pixel (3, 0) in top-right (norm ~ (0.875, 0.167))
            let (nx, ny) = norm_point_upright_to_storage(3.5 / w as f64, 0.5 / h as f64, orient);
            let px = (nx * sw as f64).floor().clamp(0.0, (sw - 1) as f64) as usize;
            let py = (ny * sh as f64).floor().clamp(0.0, (sh - 1) as f64) as usize;
            assert_eq!(
                stor[py * sw as usize + px],
                src[3],
                "orient={orient} top-right pixel mismatch"
            );
        }
    }

    #[test]
    fn non_negative_and_negative_json_numbers_encode_into_bplist() {
        let val = json!({
            "Preset": "Standard",
            "FilmGrainSeed": 113u64,
            "faceYaw": -0.4655632f64,
            "negInt": -42i64,
            "SkipPerson": false
        });
        let mut w = BplistWriter::new();
        let top = w.add_json_value(&val).unwrap();
        let bytes = w.finish(top);
        assert!(bytes.starts_with(b"bplist00"));
    }
}
