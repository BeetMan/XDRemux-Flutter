//! Portable ONNX Runtime session wrapper (ort, `load-dynamic`).
//!
//! This module is the runtime half of the portable model path. The manifest /
//! weight-sha256 gate lives in [`crate::portable_models`] and never touches the
//! ONNX Runtime dylib; this module owns the actual inference session. A model
//! passing manifest verification does **not** imply a session is loadable:
//! the dylib may be missing, the environment may fail to initialize, or the
//! model file may fail to load. Each failure is recorded as a distinct
//! [`PortableInferError`] variant rather than a panic.
//!
//! Construction does not load a library. An explicit availability probe or a
//! session request binds the process to the selected ONNX Runtime library.
//!
//! Cargo features: `ort = { default-features = false, features = ["std",
//! "load-dynamic", "api-17"] }`. No default download/link feature is enabled.

use std::collections::BTreeMap;
use std::env::consts::{ARCH, OS};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use ort::environment::Environment;
use ort::session::{RunOptions, Session};
use ort::value::Tensor;

fn library_name(os: &str) -> Option<&'static str> {
    match os {
        "windows" => Some("onnxruntime.dll"),
        "linux" => Some("libonnxruntime.so"),
        "macos" => Some("libonnxruntime.dylib"),
        _ => None,
    }
}

/// A copied CPU distribution may only contain the versioned file, without
/// its unversioned symlink. Ignore provider libraries and compare numerically.
fn library_in(directory: &Path, os: &str) -> Option<PathBuf> {
    let path = directory.join(library_name(os)?);
    if path.is_file() {
        return Some(path);
    }
    if os == "windows" {
        return None;
    }
    std::fs::read_dir(directory)
        .ok()?
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name();
            let name = name.to_str()?;
            let version = match os {
                "linux" => name.strip_prefix("libonnxruntime.so.")?,
                "macos" => name
                    .strip_prefix("libonnxruntime.")?
                    .strip_suffix(".dylib")?,
                _ => return None,
            };
            let parts = version
                .split('.')
                .map(str::parse::<u32>)
                .collect::<Result<Vec<_>, _>>()
                .ok()?;
            let path = entry.path();
            path.is_file().then_some((parts, path))
        })
        .max()
        .map(|(_, path)| path)
}

fn discover_library(
    os: &str,
    explicit: Option<PathBuf>,
    models: Option<&Path>,
    executable: Option<&Path>,
) -> Option<PathBuf> {
    if let Some(path) = explicit.filter(|path| !path.as_os_str().is_empty()) {
        return Some(path);
    }
    if let Some(path) = models.and_then(|dir| library_in(dir, os)) {
        return Some(path);
    }
    if let Some(dir) = executable.and_then(Path::parent) {
        let lib_dir = match os {
            "windows" => dir.to_owned(),
            "linux" => dir.join("lib"),
            "macos" => dir.join("../Frameworks"),
            _ => return None,
        };
        if let Some(path) = library_in(&lib_dir, os) {
            return Some(path);
        }
    }
    if os == "macos" {
        let brew = if ARCH == "x86_64" {
            ["/usr/local/lib", "/opt/homebrew/lib"]
        } else {
            ["/opt/homebrew/lib", "/usr/local/lib"]
        };
        return brew
            .into_iter()
            .find_map(|dir| library_in(Path::new(dir), os));
    }
    None
}

/// Planning cannot load a library. Read only the target machine from the
/// PE/ELF header so a wrong-architecture runtime is rejected before execution.
fn check_machine(path: &Path, os: &str, arch: &str) -> Result<(), String> {
    use std::io::{Read, Seek, SeekFrom};
    if !matches!(os, "windows" | "linux") || !matches!(arch, "x86_64" | "aarch64") {
        return Ok(());
    }
    let invalid = || {
        format!(
            "Expected {os}/{arch} ONNX Runtime library at {} (set ORT_DYLIB_PATH)",
            path.display()
        )
    };
    let mut file = std::fs::File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let mut header = [0u8; 64];
    file.read_exact(&mut header).map_err(|_| invalid())?;
    let actual = match os {
        "windows" if &header[..2] == b"MZ" => {
            let offset = u32::from_le_bytes(header[60..64].try_into().unwrap());
            file.seek(SeekFrom::Start(offset.into()))
                .map_err(|_| invalid())?;
            file.read_exact(&mut header[..6]).map_err(|_| invalid())?;
            if &header[..4] != b"PE\0\0" {
                return Err(invalid());
            }
            match u16::from_le_bytes([header[4], header[5]]) {
                0x8664 => "x86_64",
                0xaa64 => "aarch64",
                0x014c => "x86",
                _ => return Err(invalid()),
            }
        }
        "linux" if &header[..6] == b"\x7fELF\x02\x01" => {
            match u16::from_le_bytes([header[18], header[19]]) {
                62 => "x86_64",
                183 => "aarch64",
                _ => return Err(invalid()),
            }
        }
        _ => return Err(invalid()),
    };
    if arch != actual {
        return Err(format!("{} (found {actual})", invalid()));
    }
    Ok(())
}

/// Errors surfaced by the portable inference session, kept distinct from the
/// manifest / weight verification errors in [`crate::portable_models`].
#[derive(Debug, Clone)]
pub enum PortableInferError {
    /// ONNX Runtime shared library could not be located or loaded.
    DylibUnavailable(String),
    /// ONNX Runtime environment initialization failed.
    EnvironmentInit(String),
    /// The model session could not be created from the model file.
    SessionLoad(String),
    /// The inference run failed.
    SessionRun(String),
    /// The inference run was cancelled through the cancel handle.
    Cancelled(String),
    /// The input tensor could not be constructed.
    TensorInput(String),
}

impl PortableInferError {
    /// Human-readable description for logging / reporting.
    pub fn message(&self) -> String {
        match self {
            PortableInferError::DylibUnavailable(m) => format!("dylib unavailable: {m}"),
            PortableInferError::EnvironmentInit(m) => format!("environment init: {m}"),
            PortableInferError::SessionLoad(m) => format!("session load: {m}"),
            PortableInferError::SessionRun(m) => format!("inference: {m}"),
            PortableInferError::Cancelled(m) => format!("cancelled: {m}"),
            PortableInferError::TensorInput(m) => format!("tensor input: {m}"),
        }
    }

    /// True when the run was cancelled via the cancel handle.
    pub fn is_cancelled(&self) -> bool {
        matches!(self, PortableInferError::Cancelled(_))
    }
}

impl std::fmt::Display for PortableInferError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message())
    }
}

impl std::error::Error for PortableInferError {}

/// Classify an ONNX Runtime run error message. A terminated run is reported as
/// a cancellation; everything else is a generic session-run failure.
fn classify_run_message(message: &str) -> PortableInferError {
    if message.to_lowercase().contains("terminate") {
        PortableInferError::Cancelled(message.to_owned())
    } else {
        PortableInferError::SessionRun(message.to_owned())
    }
}

impl From<ort::Error> for PortableInferError {
    fn from(e: ort::Error) -> Self {
        classify_run_message(e.message())
    }
}

/// A run-scoped cancellation handle. Call [`CancelToken::cancel`] to request
/// termination of the associated run; the run returns
/// [`PortableInferError::Cancelled`] when honored.
pub struct CancelToken {
    options: Arc<RunOptions>,
}

impl CancelToken {
    /// Create a cancellation handle after initializing a portable session.
    pub fn new() -> Result<Self, PortableInferError> {
        // Calling RunOptions before init_from would let ort load its own default library.
        if ENV
            .lock()
            .map_err(|_| PortableInferError::EnvironmentInit("runtime lock poisoned".into()))?
            .as_ref()
            .is_none_or(|e| e.environment.is_err())
        {
            return Err(PortableInferError::EnvironmentInit(
                "initialize the portable runtime before creating a cancel token".into(),
            ));
        }
        let options =
            RunOptions::new().map_err(|e| PortableInferError::SessionRun(e.to_string()))?;
        Ok(Self {
            options: Arc::new(options),
        })
    }

    /// Request termination of the run associated with this token.
    pub fn cancel(&self) -> Result<(), PortableInferError> {
        self.options
            .terminate()
            .map_err(|e| PortableInferError::SessionRun(e.to_string()))
    }
}

/// Availability summary for one portable model session, kept separate from the
/// manifest/weight verification result.
#[derive(Debug, Clone)]
pub struct SessionReport {
    /// True when the ONNX Runtime environment was initialized and sessions can
    /// be created.
    pub session_available: bool,
    /// Requested library path, including invalid explicit choices.
    pub dylib_path: Option<String>,
    /// Human-readable reason when the session is not available.
    pub reason: Option<String>,
}

type SessionMap = Arc<Mutex<BTreeMap<String, Session>>>;

// ort keeps the first successfully opened library for the life of the process.
// Keep its identity even if creating the environment subsequently fails.
struct LoadedRuntime {
    path: PathBuf,
    environment: Result<Environment, PortableInferError>,
}

static ENV: Mutex<Option<LoadedRuntime>> = Mutex::new(None);

/// Cached model sessions for one selected runtime.
pub struct PortableRuntime {
    sessions: SessionMap,
    dylib_path: Option<PathBuf>,
}

impl PortableRuntime {
    pub fn new() -> Self {
        Self::discover(None)
    }

    pub(crate) fn for_models(models: &Path) -> Self {
        Self::discover(Some(models))
    }

    fn discover(models: Option<&Path>) -> Self {
        let os = if cfg!(target_env = "ohos") {
            "ohos"
        } else {
            OS
        };
        let dylib_path = discover_library(
            os,
            std::env::var_os("ORT_DYLIB_PATH").map(PathBuf::from),
            models,
            std::env::current_exe().ok().as_deref(),
        );
        Self {
            sessions: SessionMap::default(),
            dylib_path,
        }
    }

    fn checked_path(&self, loaded: Option<&LoadedRuntime>) -> Result<PathBuf, String> {
        let requested = self.dylib_path.as_deref().ok_or_else(|| {
            let name = library_name(OS).unwrap_or("the runtime library");
            format!("ONNX Runtime not configured for {OS}/{ARCH}. Place {name} next to models.json or set ORT_DYLIB_PATH")
        })?;
        let path = requested.canonicalize();
        if let Some(loaded) = loaded {
            if path.as_ref().ok() != Some(&loaded.path) {
                return Err(format!(
                    "requested {}, but this process already loaded {}. Restart to switch ONNX Runtime libraries",
                    requested.display(),
                    loaded.path.display()
                ));
            }
            return Ok(loaded.path.clone());
        }
        let path = path.ok().filter(|p| p.is_file()).ok_or_else(|| {
            format!(
                "ONNX Runtime library missing for {OS}/{ARCH}: {} (set ORT_DYLIB_PATH)",
                requested.display()
            )
        })?;
        check_machine(&path, OS, ARCH)?;
        Ok(path)
    }

    pub(crate) fn library_path(&self) -> Result<PathBuf, String> {
        let active = ENV.lock().map_err(|_| "runtime lock poisoned")?;
        self.checked_path(active.as_ref())
    }

    /// Use only the selected library, without consulting environment or defaults.
    pub fn from_dylib_path(path: &str) -> Self {
        Self {
            sessions: SessionMap::default(),
            dylib_path: Some(path.into()),
        }
    }

    fn environment(&self) -> Result<Environment, PortableInferError> {
        let mut active = ENV
            .lock()
            .map_err(|_| PortableInferError::EnvironmentInit("runtime lock poisoned".into()))?;
        let path = self
            .checked_path(active.as_ref())
            .map_err(PortableInferError::DylibUnavailable)?;
        if let Some(loaded) = active.as_ref() {
            return loaded.environment.clone();
        }
        let builder = ort::init_from(&path).map_err(|e| {
            PortableInferError::DylibUnavailable(format!("{OS}/{ARCH} {}: {e}", path.display()))
        })?;
        let environment = builder
            .with_name("xdremux-portable")
            .with_telemetry(false)
            .build()
            .map_err(|e| PortableInferError::EnvironmentInit(e.to_string()));
        *active = Some(LoadedRuntime {
            path,
            environment: environment.clone(),
        });
        environment
    }

    /// Probe the selected library and initialize its environment if necessary.
    pub fn is_available(&self) -> bool {
        self.environment().is_ok()
    }

    /// Report the same initialization result used for model session creation.
    pub fn report(&self) -> SessionReport {
        let reason = self.environment().err().map(|e| e.to_string());
        SessionReport {
            session_available: reason.is_none(),
            dylib_path: self
                .dylib_path
                .as_deref()
                .map(|p| p.to_string_lossy().into_owned()),
            reason,
        }
    }

    #[cfg(test)]
    pub(crate) fn session_count(&self) -> usize {
        self.sessions.lock().unwrap().len()
    }

    /// Load (or reuse) a session for the model file.
    pub fn load_session(&self, model_path: &Path) -> Result<PortableSession, PortableInferError> {
        let env = self.environment()?;

        let key = model_path
            .canonicalize()
            .unwrap_or_else(|_| model_path.to_path_buf())
            .to_string_lossy()
            .into_owned();

        // A first portrait may request several large sessions. Keep creation
        // under the same lock as inference to avoid two copies of one model.
        let mut sessions = self
            .sessions
            .lock()
            .map_err(|e| PortableInferError::SessionRun(format!("session lock: {e}")))?;
        if let std::collections::btree_map::Entry::Vacant(slot) = sessions.entry(key.clone()) {
            // The models run serially. A separate arena and retained allocation
            // pattern per model otherwise hold several workspaces between photos.
            let session = Session::builder(&env)
                .map_err(|e| PortableInferError::SessionLoad(e.to_string()))?
                .with_execution_providers([ort::ep::CPU::default()
                    .with_arena_allocator(false)
                    .build()])
                .map_err(|e| PortableInferError::SessionLoad(e.to_string()))?
                .with_memory_pattern(false)
                .map_err(|e| PortableInferError::SessionLoad(e.to_string()))?
                .commit_from_file(model_path)
                .map_err(|e| {
                    PortableInferError::SessionLoad(format!(
                        "load model {}: {e}",
                        model_path.display()
                    ))
                })?;
            slot.insert(session);
        }

        Ok(PortableSession {
            sessions: Arc::clone(&self.sessions),
            key,
        })
    }
}

impl Default for PortableRuntime {
    fn default() -> Self {
        Self::new()
    }
}

/// A handle to a cached session in a [`PortableRuntime`].
pub struct PortableSession {
    sessions: SessionMap,
    key: String,
}

/// One extracted model output: name, shape, and f32 values in row-major order.
pub struct ModelOutput {
    pub name: String,
    pub shape: Vec<usize>,
    pub data: Vec<f32>,
}

impl PortableSession {
    /// Names of the model inputs, in session order.
    pub fn input_names(&self) -> Result<Vec<String>, PortableInferError> {
        let guard = self
            .sessions
            .lock()
            .map_err(|e| PortableInferError::SessionRun(format!("session lock: {e}")))?;
        let session = guard.get(&self.key).ok_or_else(|| {
            PortableInferError::SessionLoad("session dropped from cache".to_owned())
        })?;
        Ok(session
            .inputs()
            .iter()
            .map(|o| o.name().to_owned())
            .collect())
    }

    /// Run the session with one f32 input tensor.
    ///
    /// `shape` is the NCHW/NHWC tensor shape; `data` is row-major f32 values.
    /// When `cancel` is provided, its run options are used and the run can be
    /// terminated through [`CancelToken::cancel`].
    pub fn run_f32(
        &self,
        input_name: &str,
        shape: &[usize],
        data: Vec<f32>,
        cancel: Option<&CancelToken>,
    ) -> Result<Vec<ModelOutput>, PortableInferError> {
        let tensor = Tensor::from_array((shape.to_vec(), data))
            .map_err(|e| PortableInferError::TensorInput(e.to_string()))?;

        let mut guard = self
            .sessions
            .lock()
            .map_err(|e| PortableInferError::SessionRun(format!("session lock: {e}")))?;
        let session = guard.get_mut(&self.key).ok_or_else(|| {
            PortableInferError::SessionLoad("session dropped from cache".to_owned())
        })?;

        let inputs = ort::inputs![input_name => tensor];
        let outputs = match cancel {
            Some(token) => session.run_with_options(inputs, token.options.as_ref()),
            None => session.run(inputs),
        }
        .map_err(PortableInferError::from)?;

        let mut extracted = Vec::with_capacity(outputs.len());
        for (name, value) in outputs.iter() {
            let (shape, slice) = value
                .try_extract_tensor::<f32>()
                .map_err(|e| PortableInferError::SessionRun(e.to_string()))?;
            let dims = shape
                .iter()
                .map(|&d| usize::try_from(d).unwrap_or(0))
                .collect();
            extracted.push(ModelOutput {
                name: name.to_owned(),
                shape: dims,
                data: slice.to_vec(),
            });
        }
        Ok(extracted)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn runtime_selection_prefers_explicit_then_models_then_installed_libraries() {
        use std::fs;
        let root = std::env::temp_dir().join(format!("xdremux runtime {}", std::process::id()));
        let models = root.join("本地 模型");
        let app = root.join("安装目录");
        let exe = app.join("xdremux");
        let explicit = root.join("not-installed.dll");
        fs::create_dir_all(&models).unwrap();
        fs::create_dir_all(app.join("lib")).unwrap();
        let installed = app.join("onnxruntime.dll");
        fs::write(&installed, []).unwrap();
        let select = |path| discover_library("windows", path, Some(&models), Some(&exe));
        assert_eq!(select(None), Some(installed));
        let selected = models.join("onnxruntime.dll");
        fs::write(&selected, []).unwrap();
        assert_eq!(select(Some(PathBuf::new())), Some(selected));
        assert_eq!(select(Some(explicit.clone())), Some(explicit));
        let linux = app.join("lib/libonnxruntime.so.1");
        fs::write(&linux, []).unwrap();
        assert_eq!(
            discover_library("linux", None, Some(&models), Some(&exe)),
            Some(linux)
        );
        assert_eq!(discover_library("linux", None, Some(&models), None), None);
        let mac = app.join("Contents/MacOS/XDRemux");
        let framework = app.join("Contents/Frameworks/libonnxruntime.dylib");
        fs::create_dir_all(mac.parent().unwrap()).unwrap();
        fs::create_dir_all(framework.parent().unwrap()).unwrap();
        fs::write(&framework, []).unwrap();
        let found = discover_library("macos", None, Some(&models), Some(&mac)).unwrap();
        assert_eq!(
            found.canonicalize().unwrap(),
            framework.canonicalize().unwrap()
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn versioned_cpu_library_names_exclude_providers_and_prefer_the_unversioned_file() {
        use std::fs;
        let dir = std::env::temp_dir().join(format!("xdremux-versioned-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        for name in [
            "libonnxruntime_providers_shared.so",
            "libonnxruntime.so.1.28.0.bak",
            "libonnxruntime.so.1.23.2",
            "libonnxruntime.so.1.9.0",
            "libonnxruntime.1.23.2.dylib",
        ] {
            fs::write(dir.join(name), []).unwrap();
        }
        assert_eq!(
            library_in(&dir, "linux"),
            Some(dir.join("libonnxruntime.so.1.23.2"))
        );
        assert_eq!(
            library_in(&dir, "macos"),
            Some(dir.join("libonnxruntime.1.23.2.dylib"))
        );
        let plain = dir.join("libonnxruntime.so");
        fs::write(&plain, []).unwrap();
        assert_eq!(library_in(&dir, "linux"), Some(plain));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn runtime_machine_mismatch_is_reported_before_loading() {
        let file = std::env::temp_dir().join(format!("xdremux-runtime-{}", std::process::id()));
        let mut pe = [0u8; 70];
        pe[..2].copy_from_slice(b"MZ");
        pe[60] = 64;
        pe[64..].copy_from_slice(b"PE\0\0\x64\x86");
        std::fs::write(&file, pe).unwrap();
        check_machine(&file, "windows", "x86_64").unwrap();
        assert!(check_machine(&file, "linux", "x86_64").is_err());
        assert!(check_machine(&file, "windows", "aarch64")
            .unwrap_err()
            .contains("found x86_64"));
        let mut elf = [0u8; 64];
        elf[..6].copy_from_slice(b"\x7fELF\x02\x01");
        elf[18] = 183;
        std::fs::write(&file, elf).unwrap();
        check_machine(&file, "linux", "aarch64").unwrap();
        assert!(check_machine(&file, "linux", "x86_64")
            .unwrap_err()
            .contains("found aarch64"));
        std::fs::remove_file(file).unwrap();
    }

    #[test]
    fn runtime_construction_keeps_library_unloaded() {
        let active = ENV.lock().unwrap().is_some();
        let configured = PortableRuntime::new();
        let explicit = PortableRuntime::from_dylib_path("libonnxruntime");
        assert!(configured.sessions.lock().unwrap().is_empty());
        assert_eq!(
            explicit.dylib_path.as_deref(),
            Some(Path::new("libonnxruntime"))
        );
        assert_eq!(ENV.lock().unwrap().is_some(), active);
    }

    #[test]
    fn invalid_dylib_path_reports_dylib_unavailable() {
        let runtime = PortableRuntime::from_dylib_path("/nonexistent/libonnxruntime.dylib");
        assert!(!runtime.is_available());
        assert!(runtime
            .report()
            .reason
            .unwrap()
            .contains("libonnxruntime.dylib"));
        assert!(matches!(
            runtime.load_session(Path::new("model.onnx")),
            Err(PortableInferError::DylibUnavailable(_))
        ));
    }

    fn yunet_path() -> PathBuf {
        PathBuf::from(
            std::env::var_os("XDREMUX_PORTABLE_MODELS_DIR")
                .expect("set XDREMUX_PORTABLE_MODELS_DIR"),
        )
        .join("standard/face_detection_yunet_2023mar.onnx")
    }

    #[test]
    #[ignore = "requires ONNX Runtime and YuNet"]
    fn real_explicit_dylib_controls_valid_model_session() {
        let model = yunet_path();
        let bad = PortableRuntime::from_dylib_path(model.to_str().unwrap());
        let missing = PortableRuntime::from_dylib_path("/nonexistent/libonnxruntime.dylib");
        for runtime in [&missing, &bad] {
            assert!(!runtime.report().session_available);
            assert!(matches!(
                runtime.load_session(&model),
                Err(PortableInferError::DylibUnavailable(_))
            ));
        }
        let selected = std::env::var("ORT_DYLIB_PATH").expect("set ORT_DYLIB_PATH");
        let runtime = PortableRuntime::from_dylib_path(&selected);
        assert!(runtime.is_available(), "{:?}", runtime.report());
        runtime.load_session(&model).expect("YuNet session");
        let canonical = std::fs::canonicalize(&selected).unwrap();
        PortableRuntime::from_dylib_path(canonical.to_str().unwrap())
            .load_session(&model)
            .expect("same library via canonical path");
        assert!(bad.library_path().unwrap_err().contains("Restart"));
        assert!(bad
            .report()
            .reason
            .unwrap()
            .contains(&*canonical.to_string_lossy()));
        assert!(matches!(
            bad.load_session(&model),
            Err(PortableInferError::DylibUnavailable(_))
        ));
    }

    #[test]
    #[ignore = "requires ONNX Runtime and YuNet"]
    fn real_cancel_during_run_and_reuse_session() {
        let runtime = PortableRuntime::new();
        let env = runtime.environment().expect("runtime environment");
        let mut token = CancelToken::new().unwrap();
        const TAG: &str = "cancel-active-yunet";
        Arc::get_mut(&mut token.options)
            .unwrap()
            .set_tag(TAG)
            .unwrap();
        let token = Arc::new(token);
        let active = token.clone();
        // ORT logs the run tag inside Run. Trigger termination from that
        // callback so the cancellation cannot happen before the native call.
        let session = Session::builder(&env)
            .unwrap()
            .with_log_level(ort::logging::LogLevel::Info)
            .unwrap()
            .with_logger(Arc::new(move |_, _, _, _, message| {
                if message.contains(TAG) {
                    let _ = active.cancel();
                }
            }))
            .unwrap()
            .commit_from_file(yunet_path())
            .unwrap();
        let key = "yunet".to_owned();
        runtime
            .sessions
            .lock()
            .unwrap()
            .insert(key.clone(), session);
        let session = PortableSession {
            sessions: runtime.sessions,
            key,
        };
        let run =
            |cancel| session.run_f32("input", &[1, 3, 640, 640], vec![0.0; 3 * 640 * 640], cancel);
        assert!(matches!(
            run(Some(&token)),
            Err(PortableInferError::Cancelled(_))
        ));
        assert_eq!(run(None).expect("uncancelled run").len(), 12);
    }

    #[test]
    fn cancelled_error_is_classified() {
        let cancelled = classify_run_message(
            "Failed to run inference on model: Exiting due to terminate flag being set to true.",
        );
        assert!(cancelled.is_cancelled());
        let other = classify_run_message("some other run failure");
        assert!(!other.is_cancelled());
    }
}
