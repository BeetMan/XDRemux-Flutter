//! Local model inventory and ONNX graph contracts. Verify the files declared
//! in models.json before initializing an ONNX Runtime session.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::{BufReader, Cursor, Read, Seek};
use std::path::{Component, Path, PathBuf};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub const MANIFEST_FILE_NAME: &str = "models.json";
pub const MANIFEST_SCHEMA_VERSION: u32 = 1;

/// Verification, planning and conversion use the same local model directory.
pub(crate) fn models_directory(explicit: &str) -> PathBuf {
    if !explicit.is_empty() {
        return PathBuf::from(explicit);
    }
    ["XDREMUX_MODELS_DIR", "XDREMUX_PORTABLE_MODELS_DIR"]
        .into_iter()
        .filter_map(std::env::var_os)
        .find(|path| !path.is_empty())
        .map(PathBuf::from)
        .unwrap_or_default()
}

/// Roles a Styles/Texture portable profile is expected to declare for the
/// desktop Styles/Texture path. Other roles (depth, SAM, scene vision, hands)
/// are optional and do not gate the Styles/Texture availability check.
pub const CORE_STYLES_ROLES: &[&str] = &[
    "face_detect",
    "face_landmarks",
    "person",
    "sky",
    "selfie_multiclass",
];

// ---------------------------------------------------------------------------
// Manifest schema
// ---------------------------------------------------------------------------

/// One model weight declaration inside a profile.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ModelRoleSpec {
    /// Adapter implementation identifier (e.g. `yunet`, `modnet`,
    /// `u2net_sky`, `mediapipe_face_landmarker`,
    /// `mediapipe_selfie_multiclass`).
    pub kind: String,
    /// Relative path to the primary `.onnx` file under `models_dir`.
    pub path: String,
    /// Required lowercase 64-char SHA-256 hex digest of `path`.
    pub sha256: String,
    /// Declared upstream SPDX / license identifier (e.g. `Apache-2.0`, `MIT`).
    pub license: String,
    /// When `true`, requires an explicit research-only opt-in at runtime.
    #[serde(default)]
    pub research_only: bool,
    /// Optional secondary decoder `.onnx` path (two-stage SAM encoder+decoder).
    #[serde(default)]
    pub decoder_path: Option<String>,
    /// Required SHA-256 when `decoder_path` is set.
    #[serde(default)]
    pub decoder_sha256: Option<String>,
    #[serde(default)]
    pub input_width: Option<u32>,
    #[serde(default)]
    pub input_height: Option<u32>,
    #[serde(default)]
    pub mean: Option<[f32; 3]>,
    #[serde(default)]
    pub std: Option<[f32; 3]>,
    /// `true` when the model expects NHWC `[N,H,W,3]`; `false` for NCHW
    /// `[N,3,H,W]`.
    #[serde(default)]
    pub nhwc: bool,
    /// Expected graph input name. When set, the ONNX graph must expose an
    /// input with this exact name.
    #[serde(default)]
    pub input_name: Option<String>,
    /// Output names that must be present in the ONNX graph. Empty means output
    /// names are not asserted by the manifest.
    #[serde(default)]
    pub output_names: Vec<String>,
    #[serde(default)]
    pub note: Option<String>,
}

impl ModelRoleSpec {
    pub fn is_research_only(&self) -> bool {
        self.research_only
            || self.kind.eq_ignore_ascii_case("depth_pro_2")
            || self.license.to_ascii_lowercase().contains("research")
            || self.license.to_ascii_lowercase().contains("non-commercial")
            || self.license.to_ascii_lowercase().contains("-nc")
    }
}

// The graph can accept symbolic dimensions even when an adapter is fixed.
// Check the effective preprocessing before starting any expensive sessions.
fn check_styles_adapter(role: &str, spec: &ModelRoleSpec, graph: &OnnxGraph) -> Result<(), String> {
    use crate::portable_infer::{MODNET_INPUT, SELFIE_INPUT, SKY_INPUT, YUNET_INPUT};
    let (kind, input_name, dim, nhwc, mean, std) = match role {
        "person" => ("modnet", Some(MODNET_INPUT), 512, false, [0.5; 3], [0.5; 3]),
        "sky" => (
            "u2net_sky",
            Some(SKY_INPUT),
            320,
            false,
            [0.485, 0.456, 0.406],
            [0.229, 0.224, 0.225],
        ),
        "face_detect" => (
            "yunet",
            Some(YUNET_INPUT),
            640,
            false,
            [0.; 3],
            [1. / 255.; 3],
        ),
        "face_landmarks" => (
            "mediapipe_face_landmarker",
            None,
            256,
            true,
            [0.; 3],
            [1.; 3],
        ),
        "selfie_multiclass" => (
            "mediapipe_selfie_multiclass",
            Some(SELFIE_INPUT),
            256,
            true,
            [0.; 3],
            [1.; 3],
        ),
        _ => return Err(format!("unknown texture role {role}")),
    };
    if spec.kind != kind
        || spec.input_width != Some(dim)
        || spec.input_height != Some(dim)
        || spec.nhwc != nhwc
    {
        let layout = if nhwc { "NHWC" } else { "NCHW" };
        return Err(format!(
            "{role}: Portable texture requires {kind} {dim}×{dim} {layout}"
        ));
    }
    if spec.mean.unwrap_or(mean) != mean || spec.std.unwrap_or(std) != std {
        return Err(format!(
            "{role}: Portable texture requires mean {mean:?} and std {std:?}"
        ));
    }
    let [input] = graph.inputs.as_slice() else {
        return Err(format!("{role}: expected one input"));
    };
    if let Some(name) = input_name {
        if input.name != name {
            return Err(format!(
                "{role}: adapter requires input '{name}', graph exposes '{}'",
                input.name
            ));
        }
    }
    if matches!(input.shape.first(), Some(ShapeDim::Value(n)) if *n != 1) {
        return Err(format!("{role}: adapter requires batch size 1"));
    }
    // run_f32 supplies and extracts ONNX FLOAT tensors, including side outputs.
    if input.elem_type != 1 || graph.outputs.iter().any(|o| o.elem_type != 1) {
        return Err(format!(
            "{role}: adapter requires float32 inputs and outputs"
        ));
    }
    Ok(())
}

/// Complete role map for one quality profile (`standard` or `high-quality`).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct ModelProfileSpec {
    #[serde(default)]
    pub depth: Option<ModelRoleSpec>,
    #[serde(default)]
    pub person: Option<ModelRoleSpec>,
    #[serde(default)]
    pub person_instances: Option<ModelRoleSpec>,
    #[serde(default)]
    pub sky: Option<ModelRoleSpec>,
    #[serde(default)]
    pub face_detect: Option<ModelRoleSpec>,
    #[serde(default)]
    pub face_landmarks: Option<ModelRoleSpec>,
    #[serde(default)]
    pub face_pose: Option<ModelRoleSpec>,
    #[serde(default)]
    pub selfie_multiclass: Option<ModelRoleSpec>,
    #[serde(default)]
    pub hands: Option<ModelRoleSpec>,
    #[serde(default)]
    pub sam_prompt: Option<ModelRoleSpec>,
    #[serde(default)]
    pub scene_vision: Option<ModelRoleSpec>,
}

impl ModelProfileSpec {
    pub fn named_roles(&self) -> Vec<(&'static str, &ModelRoleSpec)> {
        let mut out = Vec::new();
        for (name, slot) in [
            ("depth", &self.depth),
            ("person", &self.person),
            ("person_instances", &self.person_instances),
            ("sky", &self.sky),
            ("face_detect", &self.face_detect),
            ("face_landmarks", &self.face_landmarks),
            ("face_pose", &self.face_pose),
            ("selfie_multiclass", &self.selfie_multiclass),
            ("hands", &self.hands),
            ("sam_prompt", &self.sam_prompt),
            ("scene_vision", &self.scene_vision),
        ] {
            if let Some(spec) = slot {
                out.push((name, spec));
            }
        }
        out
    }
}

/// Top-level `models.json` manifest structure.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ModelsManifest {
    pub schema_version: u32,
    pub profiles: BTreeMap<String, ModelProfileSpec>,
}

/// One verified on-disk model role ready for a later ONNX session.
#[derive(Debug, Clone)]
pub struct VerifiedModelFile {
    pub role: String,
    pub spec: ModelRoleSpec,
    pub absolute_path: PathBuf,
    pub absolute_decoder_path: Option<PathBuf>,
    pub contract: OnnxContractReport,
}

/// Configured model roles and their verified weight files.
#[derive(Debug, Clone)]
pub struct VerifiedProfile {
    pub profile_name: String,
    pub files: BTreeMap<String, VerifiedModelFile>,
    pub research_models_enabled: Vec<String>,
}

/// Per-role verification record returned by [`audit_profile`].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RoleVerificationSummary {
    pub role: String,
    pub kind: String,
    pub path: String,
    pub license: String,
    pub research_only: bool,
    pub sha256: String,
    pub verified: bool,
    pub error: Option<String>,
}

// ---------------------------------------------------------------------------
// ONNX graph inspection (minimal protobuf wire reader; no onnxruntime dep)
// ---------------------------------------------------------------------------

/// One ONNX shape dimension. `Value` is a static int64; `Param` is a symbolic
/// dimension (e.g. the batch axis); `Unknown` could not be decoded.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ShapeDim {
    Value(i64),
    Param(String),
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TensorInfo {
    pub name: String,
    pub elem_type: i64,
    pub shape: Vec<ShapeDim>,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct OnnxGraph {
    /// Runtime inputs without an initializer-supplied default.
    pub inputs: Vec<TensorInfo>,
    pub outputs: Vec<TensorInfo>,
}

/// Detected spatial layout of an image model input.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TensorLayout {
    Nchw,
    Nhwc,
    Unknown,
}

/// Contract comparison result for one role.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OnnxContractReport {
    pub input_name: Option<String>,
    pub input_shape: Vec<ShapeDim>,
    pub layout: TensorLayout,
    pub output_names: Vec<String>,
}

struct Wire<R> {
    reader: R,
    remaining: u64,
}

impl<R: Read> Wire<R> {
    fn read_varint(&mut self) -> Result<u64, String> {
        let mut value = 0;
        for shift in (0..64).step_by(7) {
            let mut byte = [0];
            if self.remaining == 0 || self.reader.read_exact(&mut byte).is_err() {
                return Err("truncated varint in ONNX protobuf".to_owned());
            }
            self.remaining -= 1;
            value |= u64::from(byte[0] & 0x7f) << shift;
            if byte[0] & 0x80 == 0 {
                return Ok(value);
            }
        }
        Err("varint overflow in ONNX protobuf".to_owned())
    }

    /// Consume the tag and scalar, leaving the reader at the payload. The
    /// caller consumes exactly `len` bytes before requesting the next field.
    fn header(&mut self) -> Result<Option<(u32, u32, u64, Option<u64>)>, String> {
        if self.remaining == 0 {
            return Ok(None);
        }
        let tag = self.read_varint()?;
        let field_no = (tag >> 3) as u32;
        let wire = (tag & 7) as u32;
        let (len, value) = match wire {
            0 => (0, Some(self.read_varint()?)),
            1 => (8, None),
            2 => (self.read_varint()?, None),
            5 => (4, None),
            other => return Err(format!("unsupported ONNX protobuf wire type {other}")),
        };
        self.remaining = self
            .remaining
            .checked_sub(len)
            .ok_or_else(|| format!("ONNX field {field_no} overruns buffer (len {len})"))?;
        Ok(Some((field_no, wire, len, value)))
    }
}

impl<'a> Wire<&'a [u8]> {
    fn new(buf: &'a [u8]) -> Self {
        Self {
            reader: buf,
            remaining: buf.len() as u64,
        }
    }

    fn next_field(&mut self) -> Result<Option<(u32, u32, &'a [u8], Option<u64>)>, String> {
        let Some((number, wire, len, value)) = self.header()? else {
            return Ok(None);
        };
        let (data, rest) = self.reader.split_at(len as usize);
        self.reader = rest;
        Ok(Some((
            number,
            wire,
            if wire == 2 { data } else { &[] },
            value,
        )))
    }
}

fn parse_dim(data: &[u8]) -> Result<ShapeDim, String> {
    let mut w = Wire::new(data);
    let mut value: Option<i64> = None;
    let mut param: Option<String> = None;
    while let Some((field_no, _wire, data, varint)) = w.next_field()? {
        match field_no {
            1 => {
                let v = varint.ok_or("dim_value varint missing")? as i64;
                value = Some(v);
            }
            2 => {
                param = Some(String::from_utf8_lossy(data).into_owned());
            }
            _ => {}
        }
    }
    match (value, param) {
        (Some(v), _) => Ok(ShapeDim::Value(v)),
        (None, Some(p)) => Ok(ShapeDim::Param(p)),
        (None, None) => Ok(ShapeDim::Unknown),
    }
}

fn parse_shape(data: &[u8]) -> Result<Vec<ShapeDim>, String> {
    let mut w = Wire::new(data);
    let mut dims = Vec::new();
    while let Some((field_no, _wire, data, _varint)) = w.next_field()? {
        if field_no == 1 {
            dims.push(parse_dim(data)?);
        }
    }
    Ok(dims)
}

fn parse_tensor(data: &[u8]) -> Result<(i64, Vec<ShapeDim>), String> {
    let mut w = Wire::new(data);
    let mut elem_type: i64 = 0;
    let mut shape = Vec::new();
    while let Some((field_no, _wire, data, varint)) = w.next_field()? {
        match field_no {
            1 => {
                elem_type = varint.ok_or("elem_type varint missing")? as i64;
            }
            2 => shape = parse_shape(data)?,
            _ => {}
        }
    }
    Ok((elem_type, shape))
}

fn parse_type_proto(data: &[u8]) -> Result<(i64, Vec<ShapeDim>), String> {
    let mut w = Wire::new(data);
    while let Some((field_no, _wire, data, _varint)) = w.next_field()? {
        if field_no == 1 {
            return parse_tensor(data);
        }
    }
    Err("TypeProto has no tensor_type field".to_owned())
}

fn parse_value_info(data: &[u8]) -> Result<TensorInfo, String> {
    let mut w = Wire::new(data);
    let mut name = String::new();
    let mut elem_type: i64 = 0;
    let mut shape = Vec::new();
    while let Some((field_no, _wire, data, _varint)) = w.next_field()? {
        match field_no {
            1 => name = String::from_utf8_lossy(data).into_owned(),
            2 => {
                let (et, sh) = parse_type_proto(data)?;
                elem_type = et;
                shape = sh;
            }
            _ => {}
        }
    }
    Ok(TensorInfo {
        name,
        elem_type,
        shape,
    })
}

// An initializer may also appear in GraphProto.input. Read only its
// TensorProto.name, seeking over the stored weight data in either field order.
fn initializer_name(reader: &mut (impl Read + Seek), size: u64) -> Result<String, String> {
    let mut tensor = Wire {
        reader,
        remaining: size,
    };
    let mut name = String::new();
    while let Some((field, kind, len, _)) = tensor.header()? {
        if (field, kind) == (8, 2) {
            tensor
                .reader
                .by_ref()
                .take(len)
                .read_to_string(&mut name)
                .map_err(|e| e.to_string())?;
        } else {
            tensor
                .reader
                .seek_relative(len as i64)
                .map_err(|e| e.to_string())?;
        }
    }
    Ok(name)
}

fn read_onnx_graph(reader: impl Read + Seek, size: u64) -> Result<OnnxGraph, String> {
    let mut model = Wire {
        reader,
        remaining: size,
    };
    let mut graph = OnnxGraph::default();
    let mut defaults = BTreeSet::new();
    let mut info = Vec::new();
    while let Some((number, wire, len, _)) = model.header()? {
        if (number, wire) != (7, 2) {
            model
                .reader
                .seek_relative(len as i64)
                .map_err(|e| e.to_string())?;
            continue;
        }
        let mut fields = Wire {
            reader: &mut model.reader,
            remaining: len,
        };
        while let Some((field, kind, size, _)) = fields.header()? {
            let list = match (field, kind) {
                (5, 2) => {
                    defaults.insert(initializer_name(fields.reader, size)?);
                    continue;
                }
                (11, 2) => &mut graph.inputs,
                (12, 2) => &mut graph.outputs,
                _ => {
                    fields
                        .reader
                        .seek_relative(size as i64)
                        .map_err(|e| e.to_string())?;
                    continue;
                }
            };
            info.clear();
            fields
                .reader
                .by_ref()
                .take(size)
                .read_to_end(&mut info)
                .map_err(|e| e.to_string())?;
            if info.len() as u64 != size {
                return Err("truncated ONNX value info".to_owned());
            }
            list.push(parse_value_info(&info)?);
        }
    }
    graph.inputs.retain(|i| !defaults.contains(&i.name));
    if graph.inputs.is_empty() {
        return Err("ONNX graph declares no required inputs".to_owned());
    }
    Ok(graph)
}

/// Parse ONNX input/output tensor names and shapes without loading ONNX Runtime.
pub fn parse_onnx_graph(bytes: &[u8]) -> Result<OnnxGraph, String> {
    read_onnx_graph(Cursor::new(bytes), bytes.len() as u64)
}

fn detect_layout(shape: &[ShapeDim]) -> TensorLayout {
    if shape.len() != 4 {
        return TensorLayout::Unknown;
    }
    let channels = |d: &ShapeDim| matches!(d, ShapeDim::Value(3));
    if channels(&shape[3]) && !channels(&shape[1]) {
        TensorLayout::Nhwc
    } else if channels(&shape[1]) && !channels(&shape[3]) {
        TensorLayout::Nchw
    } else {
        TensorLayout::Unknown
    }
}

/// Compare the manifest-declared input name, spatial size and layout against
/// the ONNX graph's actual first input, and verify declared output names exist.
pub fn check_role_contract(
    spec: &ModelRoleSpec,
    graph: &OnnxGraph,
) -> Result<OnnxContractReport, String> {
    let input = graph
        .inputs
        .first()
        .ok_or_else(|| "ONNX graph declares no inputs".to_owned())?;

    if let Some(expected) = &spec.input_name {
        if expected != &input.name {
            return Err(format!(
                "ONNX input name mismatch for role '{}': manifest declares '{}', graph exposes '{}'",
                role_label(spec),
                expected,
                input.name
            ));
        }
    }

    let layout = detect_layout(&input.shape);
    match layout {
        TensorLayout::Nhwc => {
            if !spec.nhwc {
                return Err(format!(
                    "ONNX input is NHWC for role '{}' but manifest declares NCHW",
                    role_label(spec)
                ));
            }
        }
        TensorLayout::Nchw => {
            if spec.nhwc {
                return Err(format!(
                    "ONNX input is NCHW for role '{}' but manifest declares NHWC",
                    role_label(spec)
                ));
            }
        }
        TensorLayout::Unknown => {
            return Err(format!(
                "ONNX input rank/channel layout could not be determined for role '{}' (shape {:?})",
                role_label(spec),
                input.shape
            ));
        }
    }

    // Compare static spatial dims. Symbolic dims are accepted and recorded.
    let (h_dim, w_dim) = match layout {
        TensorLayout::Nhwc => (input.shape.get(1), input.shape.get(2)),
        TensorLayout::Nchw => (input.shape.get(2), input.shape.get(3)),
        TensorLayout::Unknown => (None, None),
    };
    if let (Some(expected_w), Some(w_dim)) = (spec.input_width, w_dim) {
        if let ShapeDim::Value(w) = w_dim {
            if *w != i64::from(expected_w) {
                return Err(format!(
                    "ONNX input width mismatch for role '{}': manifest declares {expected_w}, graph has {w}",
                    role_label(spec)
                ));
            }
        }
    }
    if let (Some(expected_h), Some(h_dim)) = (spec.input_height, h_dim) {
        if let ShapeDim::Value(h) = h_dim {
            if *h != i64::from(expected_h) {
                return Err(format!(
                    "ONNX input height mismatch for role '{}': manifest declares {expected_h}, graph has {h}",
                    role_label(spec)
                ));
            }
        }
    }

    let output_names: Vec<String> = graph.outputs.iter().map(|t| t.name.clone()).collect();
    for expected in &spec.output_names {
        if !output_names.iter().any(|n| n == expected) {
            return Err(format!(
                "ONNX output '{}' missing for role '{}' (graph outputs: {output_names:?})",
                expected,
                role_label(spec)
            ));
        }
    }

    Ok(OnnxContractReport {
        input_name: Some(input.name.clone()),
        input_shape: input.shape.clone(),
        layout,
        output_names,
    })
}

fn role_label(spec: &ModelRoleSpec) -> &str {
    spec.kind.as_str()
}

// ---------------------------------------------------------------------------
// Hashing, path resolution
// ---------------------------------------------------------------------------

pub fn sha256_file_hex(path: &Path) -> Result<String, String> {
    let mut file =
        File::open(path).map_err(|e| format!("cannot open model file {}: {e}", path.display()))?;
    let mut hasher = Sha256::new();
    let mut buf = [0_u8; 64 * 1024];
    loop {
        let n = file
            .read(&mut buf)
            .map_err(|e| format!("cannot read model file {}: {e}", path.display()))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex_lower(&hasher.finalize()))
}

pub fn sha256_bytes_hex(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    hex_lower(&hasher.finalize())
}

fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        use std::fmt::Write as _;
        let _ = write!(out, "{b:02x}");
    }
    out
}

fn is_valid_sha256_hex(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

pub(crate) fn resolve_safe_relative(base: &Path, relative: &str) -> Result<PathBuf, String> {
    if relative.is_empty() {
        return Err("model path must be non-empty".to_owned());
    }
    let rel = Path::new(relative);
    if rel.is_absolute() {
        return Err(format!(
            "model path '{relative}' must be relative to models_dir"
        ));
    }
    for comp in rel.components() {
        match comp {
            Component::Normal(_) | Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(format!(
                    "model path '{relative}' escapes models_dir via parent/root component"
                ));
            }
        }
    }
    Ok(base.join(rel))
}

// ---------------------------------------------------------------------------
// Manifest loading and verification
// ---------------------------------------------------------------------------

pub(crate) fn read_manifest(models_dir: &Path) -> Result<ModelsManifest, String> {
    let manifest_path = models_dir.join(MANIFEST_FILE_NAME);
    let raw = fs::read(&manifest_path).map_err(|e| {
        format!(
            "cannot read model manifest {}: {e} (configure --models-dir or XDREMUX_MODELS_DIR)",
            manifest_path.display()
        )
    })?;
    let manifest: ModelsManifest = serde_json::from_slice(&raw)
        .map_err(|e| format!("invalid {}: {e}", manifest_path.display()))?;
    if manifest.schema_version != MANIFEST_SCHEMA_VERSION {
        return Err(format!(
            "unsupported models.json schema_version {}; expected {MANIFEST_SCHEMA_VERSION}",
            manifest.schema_version
        ));
    }
    Ok(manifest)
}

pub(crate) fn verify_role(
    models_dir: &Path,
    role: &str,
    spec: &ModelRoleSpec,
    allow_research_models: bool,
) -> Result<VerifiedModelFile, String> {
    if spec.is_research_only() && !allow_research_models {
        return Err(format!(
            "model role '{role}' (kind='{}', license='{}') is marked research-only; pass the explicit research-models opt-in or switch to a permissive-license model",
            spec.kind, spec.license
        ));
    }
    if !is_valid_sha256_hex(&spec.sha256) {
        return Err(format!(
            "role '{role}' has malformed sha256 '{}' (expected 64 lowercase hex chars)",
            spec.sha256
        ));
    }
    let absolute_path = resolve_safe_relative(models_dir, &spec.path)?;
    if !absolute_path.is_file() {
        return Err(format!("model file missing: {}", absolute_path.display()));
    }
    let actual_sha = sha256_file_hex(&absolute_path)?;
    if actual_sha != spec.sha256 {
        return Err(format!(
            "SHA-256 mismatch for role '{role}' ({}): expected {}, got {actual_sha}",
            absolute_path.display(),
            spec.sha256
        ));
    }
    let absolute_decoder_path = match (&spec.decoder_path, &spec.decoder_sha256) {
        (Some(dec_rel), Some(dec_sha)) => {
            if !is_valid_sha256_hex(dec_sha) {
                return Err(format!(
                    "role '{role}' has malformed decoder_sha256 '{dec_sha}'"
                ));
            }
            let dec_abs = resolve_safe_relative(models_dir, dec_rel)?;
            if !dec_abs.is_file() {
                return Err(format!("decoder model file missing: {}", dec_abs.display()));
            }
            let actual_dec = sha256_file_hex(&dec_abs)?;
            if actual_dec != *dec_sha {
                return Err(format!(
                    "SHA-256 mismatch for role '{role}' decoder ({}): expected {dec_sha}, got {actual_dec}",
                    dec_abs.display()
                ));
            }
            Some(dec_abs)
        }
        (Some(_), None) => {
            return Err(format!(
                "role '{role}' specifies decoder_path without decoder_sha256"
            ));
        }
        (None, Some(_)) => {
            return Err(format!(
                "role '{role}' specifies decoder_sha256 without decoder_path"
            ));
        }
        (None, None) => None,
    };

    let file = File::open(&absolute_path)
        .map_err(|e| format!("cannot read ONNX model {}: {e}", absolute_path.display()))?;
    let size = file.metadata().map_err(|e| e.to_string())?.len();
    let graph = read_onnx_graph(BufReader::new(file), size)?;
    let contract = check_role_contract(spec, &graph)?;
    if CORE_STYLES_ROLES.contains(&role) {
        check_styles_adapter(role, spec, &graph)?;
    }

    Ok(VerifiedModelFile {
        role: role.to_owned(),
        spec: spec.clone(),
        absolute_path,
        absolute_decoder_path,
        contract,
    })
}

/// Load `models.json` and verify every weight file for `profile_name` against
/// its pinned SHA-256, license policy and ONNX graph contract. Fails closed on
/// any role problem.
pub fn load_and_verify_profile(
    models_dir: &Path,
    profile_name: &str,
    allow_research_models: bool,
) -> Result<VerifiedProfile, String> {
    let manifest = read_manifest(models_dir)?;
    let profile = manifest.profiles.get(profile_name).ok_or_else(|| {
        let available: Vec<&str> = manifest.profiles.keys().map(String::as_str).collect();
        format!(
            "profile '{profile_name}' not found in {} (available: {available:?})",
            models_dir.join(MANIFEST_FILE_NAME).display()
        )
    })?;

    let mut files = BTreeMap::new();
    let mut research_models_enabled = Vec::new();
    for (role, spec) in profile.named_roles() {
        let verified = verify_role(models_dir, role, spec, allow_research_models)?;
        if spec.is_research_only() {
            research_models_enabled.push(format!("{}:{} ({})", role, spec.kind, spec.license));
        }
        files.insert(role.to_owned(), verified);
    }

    Ok(VerifiedProfile {
        profile_name: profile_name.to_owned(),
        files,
        research_models_enabled,
    })
}

/// Inspect and verify every role in a profile, returning detailed per-role
/// status. Unlike [`load_and_verify_profile`], one bad role does not abort the
/// audit: each failure is recorded in its summary.
pub fn audit_profile(
    models_dir: &Path,
    profile_name: &str,
    allow_research_models: bool,
) -> Result<Vec<RoleVerificationSummary>, String> {
    let manifest = read_manifest(models_dir)?;
    let profile = manifest
        .profiles
        .get(profile_name)
        .ok_or_else(|| format!("profile '{profile_name}' not found in models.json"))?;

    let mut summaries = Vec::new();
    for (role, spec) in profile.named_roles() {
        let research = spec.is_research_only();
        let err = match verify_role(models_dir, role, spec, allow_research_models) {
            Ok(_) => None,
            Err(e) => Some(e),
        };
        summaries.push(RoleVerificationSummary {
            role: role.to_owned(),
            kind: spec.kind.clone(),
            path: spec.path.clone(),
            license: spec.license.clone(),
            research_only: research,
            sha256: spec.sha256.clone(),
            verified: err.is_none(),
            error: err,
        });
    }
    Ok(summaries)
}

// ---------------------------------------------------------------------------
// Offline backend availability gate
// ---------------------------------------------------------------------------

/// Outcome of checking whether the portable inference backend may be offered.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PortableBackendStatus {
    /// `true` only when a profile was explicitly selected and every core
    /// Styles/Texture role verified.
    pub available: bool,
    /// `true` when portable inference was not selected at all; the app starts
    /// offline and keeps Standard/Native as the default path.
    pub offline: bool,
    pub profile: Option<String>,
    pub verified_roles: Vec<String>,
    pub unavailable_roles: Vec<String>,
    /// Human-readable reason when `available` is false.
    pub reason: Option<String>,
    /// Backends that remain available when portable is not.
    pub alternatives: Vec<String>,
}

impl PortableBackendStatus {
    fn offline_startup() -> Self {
        Self {
            available: false,
            offline: true,
            profile: None,
            verified_roles: Vec::new(),
            unavailable_roles: Vec::new(),
            reason: Some(
                "portable inference not explicitly selected; offline Standard/Native startup"
                    .to_owned(),
            ),
            alternatives: vec![
                "Standard".to_owned(),
                "Native (macOS 27+ Apple Silicon)".to_owned(),
            ],
        }
    }

    fn unavailable(reason: String, profile: Option<String>) -> Self {
        Self {
            available: false,
            offline: false,
            profile,
            verified_roles: Vec::new(),
            unavailable_roles: Vec::new(),
            reason: Some(reason),
            alternatives: vec![
                "Standard".to_owned(),
                "Native (macOS 27+ Apple Silicon)".to_owned(),
            ],
        }
    }
}

/// Decide whether portable inference may be advertised.
///
/// - `models_dir` is `None`/empty: offline startup, Standard/Native remain
///   default; no model directory is probed.
/// - Directory/profile selected: audit the profile. Portable is available only
///   when every core Styles/Texture role verifies. Optional roles that fail
///   are recorded in `unavailable_roles` but do not by themselves disable the
///   backend.
///
/// This function performs no network access and does not create an ONNX
/// session; session init failures surface at inference time.
pub fn evaluate_portable_backend(
    models_dir: Option<&Path>,
    profile: Option<&str>,
    allow_research_models: bool,
) -> PortableBackendStatus {
    let models_dir = models_dir.filter(|p| !p.as_os_str().is_empty());
    let Some(models_dir) = models_dir else {
        return PortableBackendStatus::offline_startup();
    };
    if !models_dir.is_dir() {
        return PortableBackendStatus::unavailable(
            format!("models directory not found: {}", models_dir.display()),
            profile.map(str::to_owned),
        );
    }
    let profile_name = profile.unwrap_or("standard");

    let summaries = match audit_profile(models_dir, profile_name, allow_research_models) {
        Ok(v) => v,
        Err(e) => {
            return PortableBackendStatus::unavailable(e, Some(profile_name.to_owned()));
        }
    };

    let verified: Vec<String> = summaries
        .iter()
        .filter(|s| s.verified)
        .map(|s| s.role.clone())
        .collect();
    let unavailable: Vec<String> = summaries
        .iter()
        .filter(|s| !s.verified)
        .map(|s| s.role.clone())
        .collect();

    let missing_core: Vec<String> = CORE_STYLES_ROLES
        .iter()
        .copied()
        .filter(|role| !verified.iter().any(|v| v == role))
        .map(str::to_owned)
        .collect();

    if !missing_core.is_empty() {
        let details: Vec<String> = summaries
            .iter()
            .filter(|s| missing_core.iter().any(|m| m == &s.role))
            .map(|s| match &s.error {
                Some(e) => format!("{}: {e}", s.role),
                None => format!("{}: not declared", s.role),
            })
            .collect();
        return PortableBackendStatus {
            available: false,
            offline: false,
            profile: Some(profile_name.to_owned()),
            verified_roles: verified,
            unavailable_roles: unavailable,
            reason: Some(format!(
                "portable Styles/Texture unavailable; core roles not verified: {} ({})",
                missing_core.join(", "),
                details.join("; ")
            )),
            alternatives: vec![
                "Standard".to_owned(),
                "Native (macOS 27+ Apple Silicon)".to_owned(),
            ],
        };
    }

    PortableBackendStatus {
        available: true,
        offline: false,
        profile: Some(profile_name.to_owned()),
        verified_roles: verified,
        unavailable_roles: unavailable,
        reason: None,
        alternatives: vec![
            "Standard".to_owned(),
            "Native (macOS 27+ Apple Silicon)".to_owned(),
        ],
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn synthetic_weight(bytes: &[u8]) -> (PathBuf, String) {
        use std::sync::atomic::{AtomicU64, Ordering};
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        let dir =
            std::env::temp_dir().join(format!("xdremux_portable_{}_{}", std::process::id(), n));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let sha = sha256_bytes_hex(bytes);
        fs::write(dir.join("model.onnx"), bytes).unwrap();
        (dir, sha)
    }

    #[test]
    fn graph_reader_skips_initializers_and_respects_graph_boundary() {
        // Weight w is declared before the image, with its name after 16 KiB
        // of raw_data. Only x requires a runtime input.
        let mut bytes = vec![
            0x08, 8, 0x3a, 0x9a, 0x80, 1, 0x5a, 3, 0x0a, 1, b'w', 0x5a, 3, 0x0a, 1, b'x', 0x2a,
            0x87, 0x80, 1, 0x4a, 0x80, 0x80, 1,
        ];
        bytes.resize(bytes.len() + 16384, 0xab);
        bytes.extend([0x42, 1, b'w', 0x62, 3, 0x0a, 1, b'y', 0x42, 0]);
        let parsed = parse_onnx_graph(&bytes).unwrap();
        assert_eq!(parsed.inputs.len(), 1);
        assert_eq!(parsed.inputs[0].name, "x");
        assert_eq!(parsed.outputs[0].name, "y");
        let reader = BufReader::with_capacity(4, Cursor::new(&bytes));
        assert_eq!(read_onnx_graph(reader, bytes.len() as u64).unwrap(), parsed);
        // The last byte of y is outside the graph even though it is in the file.
        bytes[3] -= 1;
        assert!(parse_onnx_graph(&bytes).unwrap_err().contains("overruns"));
    }

    #[test]
    fn offline_startup_needs_no_models_dir() {
        let status = evaluate_portable_backend(None, None, false);
        assert!(status.offline);
        assert!(!status.available);
        assert!(status.reason.as_ref().unwrap().contains("offline"));
    }

    #[test]
    fn missing_directory_reports_reason_without_network() {
        let status = evaluate_portable_backend(
            Some(&std::env::temp_dir().join(format!("xdremux_no_models_{}", std::process::id()))),
            Some("standard"),
            false,
        );
        assert!(!status.available);
        assert!(status.reason.as_ref().unwrap().contains("not found"));
    }

    #[test]
    #[ignore = "requires local private ONNX model set via XDREMUX_PORTABLE_MODELS_DIR"]
    fn real_onnx_graph_contract_matches_research_audit() {
        let dir = PathBuf::from(
            std::env::var_os("XDREMUX_PORTABLE_MODELS_DIR")
                .expect("set XDREMUX_PORTABLE_MODELS_DIR"),
        );
        let summaries = audit_profile(&dir, "standard", false).unwrap();
        assert!(!summaries.is_empty(), "profile declares no roles");
        for summary in &summaries {
            assert!(
                summary.verified,
                "role {}: {}",
                summary.role,
                summary.error.as_deref().unwrap_or("")
            );
        }

        let profile = load_and_verify_profile(&dir, "standard", false).unwrap();
        let yunet = profile.files.get("face_detect").expect("face_detect role");
        assert_eq!(yunet.contract.layout, TensorLayout::Nchw);
        assert_eq!(yunet.contract.input_shape.len(), 4);
        assert!(
            yunet.contract.output_names.len() == 12,
            "yunet outputs: {:?}",
            yunet.contract.output_names
        );

        let landmark = profile
            .files
            .get("face_landmarks")
            .expect("face_landmarks role");
        assert_eq!(landmark.contract.layout, TensorLayout::Nhwc);
        let shape = &landmark.contract.input_shape;
        assert_eq!(shape.len(), 4);
        match (&shape[1], &shape[2], &shape[3]) {
            (ShapeDim::Value(256), ShapeDim::Value(256), ShapeDim::Value(3)) => {}
            other => panic!("unexpected landmark shape: {:?}", other),
        }
    }

    #[test]
    fn manifest_missing_file_and_schema_mismatch_fail_closed() {
        let (dir, _sha) = synthetic_weight(b"{}");
        // No models.json at all.
        let status = evaluate_portable_backend(Some(&dir), Some("standard"), false);
        assert!(!status.available);
        assert!(status.reason.as_ref().unwrap().contains("manifest"));

        // Wrong schema version.
        fs::write(
            dir.join(MANIFEST_FILE_NAME),
            serde_json::to_vec_pretty(&serde_json::json!({
                "schema_version": 99,
                "profiles": {}
            }))
            .unwrap(),
        )
        .unwrap();
        let status = evaluate_portable_backend(Some(&dir), Some("standard"), false);
        assert!(!status.available);
        assert!(status.reason.as_ref().unwrap().contains("schema_version"));
        let _ = fs::remove_dir_all(&dir);
    }

    fn base_spec(path: &str, license: &str, sha: &str) -> ModelRoleSpec {
        ModelRoleSpec {
            kind: "yunet".to_owned(),
            path: path.to_owned(),
            sha256: sha.to_owned(),
            license: license.to_owned(),
            research_only: false,
            decoder_path: None,
            decoder_sha256: None,
            input_width: Some(640),
            input_height: Some(640),
            mean: None,
            std: None,
            nhwc: false,
            input_name: None,
            output_names: Vec::new(),
            note: None,
        }
    }

    #[test]
    fn matching_manifest_cannot_override_modnet_adapter_contract() {
        let mut spec = base_spec("person.onnx", "Apache-2.0", "");
        spec.kind = "modnet".into();
        spec.input_height = Some(512);
        spec.input_width = Some(512);
        spec.input_name = Some("image".into());
        let tensor = |name: &str, channels| TensorInfo {
            name: name.into(),
            elem_type: 1,
            shape: vec![
                ShapeDim::Param("batch".into()),
                ShapeDim::Value(channels),
                ShapeDim::Param("height".into()),
                ShapeDim::Param("width".into()),
            ],
        };
        let mut graph = OnnxGraph {
            inputs: vec![tensor("image", 3)],
            outputs: vec![tensor("output", 1)],
        };
        check_role_contract(&spec, &graph).unwrap();
        assert!(check_styles_adapter("person", &spec, &graph)
            .unwrap_err()
            .contains("requires input 'input'"));
        graph.inputs[0].name = "input".into();
        spec.input_name = None;
        check_styles_adapter("person", &spec, &graph).unwrap();
        graph.inputs.push(tensor("other", 3));
        assert!(check_styles_adapter("person", &spec, &graph)
            .unwrap_err()
            .contains("one input"));
        graph.inputs.pop();
        graph.inputs[0].shape[0] = ShapeDim::Value(2);
        assert!(check_styles_adapter("person", &spec, &graph)
            .unwrap_err()
            .contains("batch"));
        graph.inputs[0].shape[0] = ShapeDim::Value(1);
        graph.outputs[0].elem_type = 10;
        assert!(check_styles_adapter("person", &spec, &graph)
            .unwrap_err()
            .contains("float32"));
    }

    fn write_manifest(dir: &Path, profile: &str, roles: BTreeMap<&str, ModelRoleSpec>) {
        let mut profile_spec = ModelProfileSpec::default();
        for (role, spec) in roles {
            match role {
                "face_detect" => profile_spec.face_detect = Some(spec),
                "person" => profile_spec.person = Some(spec),
                "sky" => profile_spec.sky = Some(spec),
                "face_landmarks" => profile_spec.face_landmarks = Some(spec),
                "selfie_multiclass" => profile_spec.selfie_multiclass = Some(spec),
                _ => {}
            }
        }
        let mut profiles = BTreeMap::new();
        profiles.insert(profile.to_owned(), profile_spec);
        let manifest = ModelsManifest {
            schema_version: MANIFEST_SCHEMA_VERSION,
            profiles,
        };
        fs::write(
            dir.join(MANIFEST_FILE_NAME),
            serde_json::to_vec_pretty(&manifest).unwrap(),
        )
        .unwrap();
    }

    #[test]
    fn profile_not_found_reports_available_profiles() {
        let (dir, _sha) = synthetic_weight(b"{}");
        write_manifest(&dir, "standard", BTreeMap::new());
        let err = load_and_verify_profile(&dir, "high-quality", false).unwrap_err();
        assert!(err.contains("high-quality") && err.contains("standard"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn missing_model_file_fails_closed() {
        let (dir, _sha) = synthetic_weight(b"{}");
        let spec = base_spec("nope.onnx", "Apache-2.0", &"a".repeat(64));
        write_manifest(&dir, "standard", BTreeMap::from([("face_detect", spec)]));
        let summaries = audit_profile(&dir, "standard", false).unwrap();
        assert!(!summaries[0].verified);
        assert!(summaries[0].error.as_ref().unwrap().contains("missing"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn tampered_weight_sha_mismatch_fails_closed() {
        let (dir, sha) = synthetic_weight(b"original-bytes");
        // Manifest pins the hash of different bytes.
        let wrong_sha = sha256_bytes_hex(b"tampered-bytes");
        let spec = base_spec("model.onnx", "Apache-2.0", &wrong_sha);
        write_manifest(&dir, "standard", BTreeMap::from([("face_detect", spec)]));
        let summaries = audit_profile(&dir, "standard", false).unwrap();
        assert!(!summaries[0].verified);
        assert!(summaries[0]
            .error
            .as_ref()
            .unwrap()
            .contains("SHA-256 mismatch"));
        assert_ne!(sha, wrong_sha);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn research_only_model_blocked_without_opt_in() {
        let (dir, _sha) = synthetic_weight(b"{}");
        let spec = base_spec("model.onnx", "research-only-nc", &"a".repeat(64));
        write_manifest(&dir, "standard", BTreeMap::from([("face_detect", spec)]));
        let summaries = audit_profile(&dir, "standard", false).unwrap();
        assert!(!summaries[0].verified);
        assert!(summaries[0]
            .error
            .as_ref()
            .unwrap()
            .contains("research-only"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn decoder_pairing_mismatch_rejected() {
        let (dir, _sha) = synthetic_weight(b"{}");
        let mut spec = base_spec("model.onnx", "Apache-2.0", &sha256_bytes_hex(b"{}"));
        spec.decoder_path = Some("decoder.onnx".to_owned());
        // decoder_sha256 intentionally omitted.
        write_manifest(&dir, "standard", BTreeMap::from([("face_detect", spec)]));
        let summaries = audit_profile(&dir, "standard", false).unwrap();
        assert!(!summaries[0].verified);
        assert!(summaries[0].error.as_ref().unwrap().contains("decoder"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn path_escape_rejected() {
        let (dir, _sha) = synthetic_weight(b"{}");
        let spec = base_spec("../escape.onnx", "Apache-2.0", &"a".repeat(64));
        write_manifest(&dir, "standard", BTreeMap::from([("face_detect", spec)]));
        let summaries = audit_profile(&dir, "standard", false).unwrap();
        assert!(!summaries[0].verified);
        assert!(summaries[0].error.as_ref().unwrap().contains("escapes"));
        let _ = fs::remove_dir_all(&dir);
    }
}
