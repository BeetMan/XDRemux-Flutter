//! Screen OPPO Find X9 Ultra DNG containers without modifying them.
//!
//! ```bash
//! cargo run -p xdremux-core --example dng_recognize -- sample.dng [...]
//! ```
//!
//! Prints one JSON object per input. Returns 0 for candidates, 1 if any
//! container was rejected, and 2 for missing arguments or unreadable files.

use std::path::PathBuf;
use std::process::ExitCode;

use serde_json::json;
use xdremux_core::dng_recognize::{recognize_find_x9_ultra_dng, AdmissionStatus};

fn main() -> ExitCode {
    let paths = std::env::args_os().skip(1).map(PathBuf::from);
    if paths.len() == 0 {
        eprintln!("usage: dng_recognize <sample.dng> [...]");
        return ExitCode::from(2);
    }

    let mut status = 0;
    for path in paths {
        let name = path
            .file_name()
            .unwrap_or(path.as_os_str())
            .to_string_lossy();
        let result = match std::fs::read(&path) {
            Ok(data) => {
                let report = recognize_find_x9_ultra_dng(&data);
                if report.status == AdmissionStatus::Rejected {
                    status = status.max(1);
                }
                let mut result = report.to_json();
                result["file"] = json!(name);
                result
            }
            Err(error) => {
                status = 2;
                json!({"file": name, "error": error.to_string()})
            }
        };
        println!("{result}");
    }
    ExitCode::from(status)
}
