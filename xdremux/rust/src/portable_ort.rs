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
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use ort::environment::Environment;
use ort::session::{RunOptions, Session};
use ort::value::Tensor;

/// Built-in candidate dylib locations on the research machine.
const DYLIB_CANDIDATES: &[&str] = &[
    "/opt/homebrew/lib/libonnxruntime.1.32.0.dylib",
    "/opt/homebrew/lib/libonnxruntime.dylib",
    "/usr/local/lib/libonnxruntime.dylib",
];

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
    dylib_path: Option<String>,
}

impl PortableRuntime {
    /// Explicit environment configuration takes precedence over discovery,
    /// including when the configured file is missing.
    pub fn new() -> Self {
        let dylib_path = std::env::var("ORT_DYLIB_PATH")
            .ok()
            .filter(|s| !s.is_empty())
            .or_else(|| {
                DYLIB_CANDIDATES
                    .iter()
                    .find(|path| Path::new(path).is_file())
                    .map(|s| s.to_string())
            });
        Self {
            sessions: SessionMap::default(),
            dylib_path,
        }
    }

    pub(crate) fn library_path(&self) -> Result<&Path, String> {
        let path = self
            .dylib_path
            .as_deref()
            .ok_or("ONNX Runtime not configured (set ORT_DYLIB_PATH)")?;
        if !Path::new(path).is_file() {
            return Err(format!(
                "ONNX Runtime library missing: {path} (set ORT_DYLIB_PATH)"
            ));
        }
        Ok(Path::new(path))
    }

    /// Use only the selected library, without consulting environment or defaults.
    pub fn from_dylib_path(path: &str) -> Self {
        Self {
            sessions: SessionMap::default(),
            dylib_path: Some(path.to_owned()),
        }
    }

    fn environment(&self) -> Result<Environment, PortableInferError> {
        let requested = self.dylib_path.as_deref().ok_or_else(|| {
            PortableInferError::DylibUnavailable(
                "ONNX Runtime not configured (set ORT_DYLIB_PATH)".into(),
            )
        })?;
        let path = Path::new(requested).canonicalize();
        let mut active = ENV
            .lock()
            .map_err(|_| PortableInferError::EnvironmentInit("runtime lock poisoned".into()))?;
        if let Some(loaded) = active.as_ref() {
            if path.as_ref().ok() != Some(&loaded.path) {
                return Err(PortableInferError::DylibUnavailable(format!(
                    "requested {requested}, but this process already loaded {}",
                    loaded.path.display()
                )));
            }
            return loaded.environment.clone();
        }
        let path =
            path.map_err(|e| PortableInferError::DylibUnavailable(format!("{requested}: {e}")))?;
        let builder = ort::init_from(&path)
            .map_err(|e| PortableInferError::DylibUnavailable(format!("{requested}: {e}")))?;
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
            dylib_path: self.dylib_path.clone(),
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
    fn runtime_construction_keeps_library_unloaded() {
        let active = ENV.lock().unwrap().is_some();
        let configured = PortableRuntime::new();
        let explicit = PortableRuntime::from_dylib_path("libonnxruntime");
        assert!(configured.sessions.lock().unwrap().is_empty());
        assert_eq!(explicit.dylib_path.as_deref(), Some("libonnxruntime"));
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
