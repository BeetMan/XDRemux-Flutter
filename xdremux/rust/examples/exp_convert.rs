//! EXPERIMENT (apple-drop-x265 phase 0) -- never merge.
//! exp_convert plan <input> [config.json-string]
//! exp_convert run <input> <output> <config-json-string>
//! exp_convert live <source> <still> <out_dir>
//! exp_convert verify <output>
use std::ffi::{CStr, CString};

fn take(ptr: *mut std::os::raw::c_char) -> String {
    if ptr.is_null() {
        return "null".into();
    }
    let s = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
    xdremux_core::xdremux_free_string(ptr);
    s
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let c = |i: usize| CString::new(args.get(i).map(String::as_str).unwrap_or("")).unwrap();
    match args.get(1).map(String::as_str) {
        Some("plan") => println!("{}", take(xdremux_core::xdremux_plan_output(c(2).as_ptr(), c(3).as_ptr()))),
        Some("run") => println!(
            "{}",
            take(xdremux_core::xdremux_convert_pipeline(c(2).as_ptr(), c(3).as_ptr(), c(4).as_ptr(), 0))
        ),
        Some("live") => println!(
            "{}",
            take(xdremux_core::xdremux_make_live_photo(c(2).as_ptr(), c(3).as_ptr(), c(4).as_ptr()))
        ),
        Some("verify") => println!(
            "iso={} styles={} portrait={}",
            xdremux_core::xdremux_verify_output(c(2).as_ptr()),
            xdremux_core::xdremux_verify_styles_output(c(2).as_ptr()),
            xdremux_core::xdremux_verify_portrait_output(c(2).as_ptr())
        ),
        _ => {
            eprintln!("usage: exp_convert plan|run|live|verify ...");
            std::process::exit(2);
        }
    }
}
