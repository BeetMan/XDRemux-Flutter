//! Run several Portable conversions with a single set of ONNX sessions.
use serde_json::json;
use std::{path::Path, time::Instant};

fn print_report(report: serde_json::Value) {
    // Darwin reports ru_maxrss in bytes. Read the same process at launch,
    // after loading the models, and after each conversion.
    #[cfg(target_os = "macos")]
    let report = {
        let mut report = report;
        let mut usage = std::mem::MaybeUninit::<libc::rusage>::uninit();
        // SAFETY: on success getrusage initializes the whole rusage structure.
        if unsafe { libc::getrusage(libc::RUSAGE_SELF, usage.as_mut_ptr()) } == 0 {
            report["peakRssBytes"] = json!(unsafe { usage.assume_init() }.ru_maxrss);
        }
        // The high-water mark includes temporary buffers released by the loader.
        let mut task = std::mem::MaybeUninit::<libc::proc_taskinfo>::uninit();
        let size = std::mem::size_of::<libc::proc_taskinfo>() as i32;
        // SAFETY: PROC_PIDTASKINFO initializes the struct on a full-size read.
        unsafe {
            if libc::proc_pidinfo(
                libc::getpid(),
                libc::PROC_PIDTASKINFO,
                0,
                task.as_mut_ptr().cast(),
                size,
            ) == size
            {
                report["residentBytes"] = json!(task.assume_init().pti_resident_size);
            }
        }
        report
    };
    println!("{report}");
}

fn main() -> Result<(), String> {
    let mut args = std::env::args().skip(1).peekable();
    let native = args.next_if(|a| a == "--native-readback").is_some();
    let pairs: Vec<_> = args.collect();
    if pairs.len() < 3 || pairs.len().is_multiple_of(2) {
        return Err("usage: portable_texture [--native-readback] <models> <input> <new-output.heic> [<input> <new-output.heic> ...]".into());
    }
    #[cfg(target_os = "macos")]
    print_report(json!({"stage":"startup"}));
    let start = Instant::now();
    let backend =
        xdremux_core::portable_texture::PortableTexture::load(Path::new(&pairs[0]), "standard")?;
    print_report(json!({"loadMs":start.elapsed().as_millis()}));
    for pair in pairs[1..].chunks_exact(2) {
        print_report(backend.convert(&pair[0], &pair[1], native)?);
    }
    Ok(())
}
