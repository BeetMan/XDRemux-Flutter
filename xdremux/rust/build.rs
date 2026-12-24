//! Build script: compiles x265_helper.c and links a static libx265.
//!
//! Encoder selection (`XDREMUX_HEVC_BACKEND`):
//! - unset or `x265`: static x265, the default on every platform. Sets
//!   `cfg(xdremux_hevc_x265)`.
//! - `ffmpeg`: skip linking x265 and use the ffmpeg subprocess fallback
//!   instead (Windows/macOS/Linux smoke builds). Sets
//!   `cfg(xdremux_ffmpeg_fallback)`. The older `XDREMUX_USE_FFMPEG=1` still
//!   selects this.
//! - `videotoolbox` (Apple targets only): the VideoToolbox backend alone.
//!   Sets `cfg(xdremux_hevc_vt)`, compiles `src/vt_hevc.c` and links the
//!   system frameworks. Nothing from x265 is compiled, searched for or linked,
//!   and `xdremux_main10` is never set (VideoToolbox does Main10 itself).
//! - `videotoolbox+x265` (Apple targets only): both backends in one binary,
//!   chosen per conversion at run time; VideoToolbox is the default. Sets
//!   both `cfg(xdremux_hevc_vt)` and `cfg(xdremux_hevc_x265)`.
//! - anything else is rejected.
//! - Android: always x265 static (SELinux blocks subprocess execution).
//!
//! Expected layout:
//! - Headers: vendor/x265/include/{x265.h,x265_config.h} (x265_config.h copied
//!   from any configure pass; it only holds X265_BUILD/feature macros).
//! - Libraries:
//!   - Android: vendor/x265/build_android/libx265.a
//!   - Windows (MSVC): vendor/x265/build_windows/Release/x265-static.lib
//!   - macOS/Linux: vendor/x265/build_desktop/libx265.a

fn main() {
    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    // OHOS Rust targets report os=linux + env=ohos (like Android's os=linux
    // + env=... distinction); detect via env so the x265 path picks build_ohos.
    let target_env = std::env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    let target_arch = std::env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();
    let is_ohos = target_env == "ohos";
    // `x86_64-apple-ios` is the Intel simulator target and reports env="",
    // unlike `aarch64-apple-ios-sim`; both need the simulator x265 build.
    let is_ios_sim = target_os == "ios" && (target_env == "sim" || target_arch == "x86_64");
    build_libheif_decoder(&target_os);
    if matches!(target_os.as_str(), "macos" | "ios") {
        build_live_style_decoder();
    }

    println!("cargo:rerun-if-env-changed=XDREMUX_HEVC_BACKEND");
    println!("cargo:rerun-if-env-changed=XDREMUX_USE_FFMPEG");
    // The build scripts skip *building* Main10 when XDREMUX_MAIN10=0; honor
    // the same switch here so a stale archive left in the default platform
    // directory is not picked up and linked anyway.
    println!("cargo:rerun-if-env-changed=XDREMUX_MAIN10");
    let main10_disabled = std::env::var("XDREMUX_MAIN10").ok().as_deref() == Some("0");
    let legacy_ffmpeg = std::env::var_os("XDREMUX_USE_FFMPEG").is_some();
    let backend = std::env::var("XDREMUX_HEVC_BACKEND")
        .ok()
        .filter(|s| !s.is_empty());
    let mut want_vt = false;
    let mut vt_with_x265 = false;
    let want_ffmpeg = match backend.as_deref() {
        None => legacy_ffmpeg,
        Some(name @ ("x265" | "videotoolbox" | "videotoolbox+x265")) => {
            if legacy_ffmpeg {
                panic!(
                    "XDREMUX_HEVC_BACKEND={name} contradicts XDREMUX_USE_FFMPEG; unset one of them"
                );
            }
            if name != "x265" {
                if !matches!(target_os.as_str(), "macos" | "ios") {
                    panic!(
                        "XDREMUX_HEVC_BACKEND={name} needs an Apple target (macOS or iOS), not {target_os}"
                    );
                }
                want_vt = true;
                vt_with_x265 = name == "videotoolbox+x265";
            }
            false
        }
        Some("ffmpeg") => true,
        Some(other) => panic!(
            "unsupported XDREMUX_HEVC_BACKEND={other:?}; expected \"x265\" (default), \"ffmpeg\", \
             \"videotoolbox\" or \"videotoolbox+x265\""
        ),
    };
    let use_x265 = target_os == "android" || !(want_ffmpeg || (want_vt && !vt_with_x265));
    if want_vt {
        build_videotoolbox_backend();
    }
    // VideoToolbox *decode* (4:4:4 gain tiles) is compiled on every Apple
    // target, independent of the encode backend choice; when the VT encode
    // backend is already compiled in, its copy of vt_hevc.c provides the
    // decode symbols too.
    build_videotoolbox_decode(&target_os, want_vt);
    println!("cargo:rustc-check-cfg=cfg(xdremux_hevc_vt_decode)");
    // Declared unconditionally so cfg-off builds do not warn (the cfg is only
    // set below when a 10-bit archive is present).
    println!("cargo:rustc-check-cfg=cfg(xdremux_main10)");
    if !use_x265 {
        if !want_vt {
            println!("cargo:rustc-cfg=xdremux_ffmpeg_fallback");
        }
        return;
    }
    println!("cargo:rustc-cfg=xdremux_hevc_x265");

    let manifest = std::env::var("CARGO_MANIFEST_DIR").unwrap();
    let x265_root = format!("{manifest}/vendor/x265");
    let x265_include = format!("{x265_root}/include");

    // Compile the C++ helper that sets x265_picture/x265_param struct fields.
    // Compiled as C++ everywhere: x265.h uses `bool`, which MSVC's C mode lacks.
    let mut build = cc::Build::new();
    build
        .file("src/x265_helper.c")
        .include(&x265_include)
        .opt_level(2);
    if target_os != "windows" {
        build.flag("-fvisibility=default");
    }
    build.compile("x265_helper");

    // Static libx265 location per platform. `XDREMUX_X265_DIR` overrides the
    // 8-bit archive directory (build_apple.sh uses it for per-architecture
    // builds of the same platform); `XDREMUX_X265_MAIN10_DIR` likewise below.
    println!("cargo:rerun-if-env-changed=XDREMUX_X265_DIR");
    println!("cargo:rerun-if-env-changed=XDREMUX_X265_MAIN10_DIR");
    let x265_dir_override = std::env::var("XDREMUX_X265_DIR")
        .ok()
        .filter(|s| !s.is_empty());
    let (link_search, lib_name) = match target_os.as_str() {
        _ if x265_dir_override.is_some() => {
            (x265_dir_override.clone().unwrap(), "x265".to_string())
        }
        "android" => (format!("{x265_root}/build_android"), "x265".to_string()),
        // The iOS simulator needs a library built against the iphonesimulator
        // SDK; linking the device archive fails with "building for
        // 'iOS-simulator', but linking in object file ... built for 'iOS'".
        "ios" if is_ios_sim => (format!("{x265_root}/build_ios_sim"), "x265".to_string()),
        "ios" => (format!("{x265_root}/build_ios"), "x265".to_string()),
        "windows" => (
            format!("{x265_root}/build_windows/Release"),
            "x265-static".to_string(),
        ),
        _ if is_ohos => (format!("{x265_root}/build_ohos"), "x265".to_string()),
        _ => (format!("{x265_root}/build_desktop"), "x265".to_string()),
    };

    let lib_file = if target_os == "windows" {
        format!("{link_search}/{lib_name}.lib")
    } else {
        format!("{link_search}/lib{lib_name}.a")
    };
    if !std::path::Path::new(&lib_file).exists() {
        panic!(
            "static libx265 not found at {lib_file}.\n\
             Build it first (see docs/next-phase-plan.md):\n\
             - Windows: cmake -S vendor/x265/source -B vendor/x265/build_windows \\\n\
                 -G \"Visual Studio 17 2022\" -A x64 -DENABLE_SHARED=OFF -DENABLE_CLI=OFF \\\n\
                 -DXDREMUX_SKIP_RC=ON && \\\n\
               cmake --build vendor/x265/build_windows --config Release --target x265-static\n\
             - macOS/Linux: cmake -S vendor/x265/source -B vendor/x265/build_desktop \\\n\
                 -DENABLE_SHARED=OFF -DENABLE_CLI=OFF && \\\n\
               cmake --build vendor/x265/build_desktop --target x265-static -j\n\
             Or set XDREMUX_HEVC_BACKEND=ffmpeg to use the ffmpeg subprocess fallback."
        );
    }

    // Optional 10-bit (Main10) encoder for the Styles Linear Thumbnail.
    // Built with HIGH_BIT_DEPTH=ON + EXPORT_C_API=OFF so its objects live in
    // `namespace x265_10bit` and coexist with the 8-bit archive; see
    // docs/research/x265-main10-feasibility-20261025.md. When the archive is
    // absent the bridge is not compiled and the 8-bit Apple Log path stays in
    // use, so each platform can adopt 10-bit independently.
    let main10_file_and_dir: Option<(String, String)> = if main10_disabled {
        None
    } else {
        let main10_override = std::env::var("XDREMUX_X265_MAIN10_DIR")
            .ok()
            .filter(|s| !s.is_empty());
        let candidates: Vec<String> = match target_os.as_str() {
            _ if main10_override.is_some() => vec![main10_override.unwrap()],
            "android" => vec![format!("{x265_root}/build_android_10bit")],
            "ios" if is_ios_sim => vec![format!("{x265_root}/build_ios_sim_10bit")],
            "ios" => vec![format!("{x265_root}/build_ios_10bit")],
            "windows" => vec![
                format!("{x265_root}/build_windows_10bit/Release"),
                format!("{x265_root}/build_windows_10bit"),
            ],
            _ if is_ohos => vec![format!("{x265_root}/build_ohos_10bit")],
            _ => vec![format!("{x265_root}/build_desktop_10bit")],
        };
        let mut found = None;
        for dir in candidates {
            // Watch the location even while absent so adding the archive later
            // reruns this script instead of silently staying 8-bit only.
            println!("cargo:rerun-if-changed={dir}");
            let lib_name = if target_os == "windows" {
                "x265-static"
            } else {
                "x265"
            };
            let file = if target_os == "windows" {
                format!("{dir}/{lib_name}.lib")
            } else {
                format!("{dir}/lib{lib_name}.a")
            };
            if std::path::Path::new(&file).exists() {
                found = Some((file, dir));
                break;
            }
        }
        found
    };

    if let Some((main10_file, _main10_dir)) = &main10_file_and_dir {
        let mut bridge = cc::Build::new();
        bridge
            .cpp(true)
            .file("src/x265_10bit_bridge.cpp")
            .include(&x265_include)
            .opt_level(2)
            .define("XDREMUX_MAIN10", None);
        if target_os != "windows" {
            bridge.flag("-fvisibility=default");
        }
        bridge.compile("x265_10bit_bridge");
        // Both x265 archives are usually called `x265-static` (Windows) or
        // `libx265.a`; cargo dedupes identical -l names and the linker would
        // then only ever pick one of them. Copy the 10-bit archive into
        // OUT_DIR under a unique name so both get linked, in dependency order
        // (10-bit objects reference the global C API provided by the 8-bit
        // archive, so the 10-bit one is emitted first).
        let out_dir = std::env::var("OUT_DIR").expect("OUT_DIR");
        let unique_name = if target_os == "windows" {
            "x265-main10.lib"
        } else {
            "libx265-main10.a"
        };
        let staged = std::path::Path::new(&out_dir).join(unique_name);
        // Always overwrite the staged copy. A rebuilt archive can have the
        // same length with different contents (e.g. only the SDK or the
        // deployment target changed), so length is not a valid freshness
        // check; this script runs only when Cargo detected an input change,
        // and the copy is cheap next to the link it feeds.
        std::fs::copy(main10_file, &staged).expect("stage the 10-bit x265 archive");
        println!("cargo:rustc-link-search=native={out_dir}");
        // On iOS too: link args never reach the staticlib that Xcode links,
        // while a static -l is bundled into libxdremux_core.a next to the
        // bridge. The app force-loads that archive; the 10-bit objects only
        // overlap the 8-bit libx265.a on weak template symbols.
        println!("cargo:rustc-link-lib=static=x265-main10");
        println!("cargo:rustc-cfg=xdremux_main10");
        println!("cargo:rustc-check-cfg=cfg(xdremux_main10)");
        println!("cargo:rerun-if-changed=src/x265_10bit_bridge.cpp");
    }

    println!("cargo:rustc-link-search=native={link_search}");
    if target_os != "ios" {
        println!("cargo:rustc-link-lib=static={lib_name}");
    }

    match target_os.as_str() {
        "android" => {
            // Resolve C helper symbols locally (avoid PLT/dynamic lookup).
            println!("cargo:rustc-link-arg=-Wl,-Bsymbolic");
            println!("cargo:rustc-link-lib=c++_shared");
            println!("cargo:rustc-link-lib=m");
            println!("cargo:rustc-link-lib=log");
        }
        "windows" => {
            // x265 ThreadPool reads the registry for CPU group config.
            println!("cargo:rustc-link-lib=advapi32");
        }
        "macos" => {
            println!("cargo:rustc-link-lib=c++");
            println!("cargo:rustc-link-lib=m");
        }
        "ios" => {
            // iOS uses libc++ (not libstdc++); m/pthread are part of libSystem.
            // libx265.a has internal cross-references between the common and
            // encoder objects; force-load so no object is dropped by the
            // linker's dead-strip / ordering.
            println!("cargo:rustc-link-lib=c++");
            println!("cargo:rustc-link-arg=-Wl,-force_load,{link_search}/libx265.a");
        }
        _ if is_ohos => {
            // OHOS is musl-based with LLVM libc++; like Android, ship
            // libc++_shared.so next to the Rust cdylib. No numa/pthread:
            // musl folds them into libc and the NDK has no libnuma.
            println!("cargo:rustc-link-arg=-Wl,-Bsymbolic");
            println!("cargo:rustc-link-lib=c++_shared");
            println!("cargo:rustc-link-lib=m");
        }
        _ => {
            println!("cargo:rustc-link-lib=stdc++");
            println!("cargo:rustc-link-lib=m");
            println!("cargo:rustc-link-lib=pthread");
            if target_os == "linux" {
                // x265 detects libnuma during its static build, so the
                // dependency must be repeated when the archive is linked.
                println!("cargo:rustc-link-lib=numa");
            }
        }
    }

    println!("cargo:rerun-if-changed=src/x265_helper.c");
    println!("cargo:rerun-if-changed={lib_file}");
}

fn build_live_style_decoder() {
    println!("cargo:rerun-if-changed=src/apple_live_style_video.m");
    cc::Build::new()
        .file("src/apple_live_style_video.m")
        .flag("-fobjc-arc")
        // The synchronous track APIs also work on the app's iOS 15 target.
        .flag("-Wno-deprecated-declarations")
        .opt_level(2)
        .compile("xdremux_live_style_video");
    for framework in [
        "AVFoundation",
        "Vision",
        "CoreImage",
        "CoreGraphics",
        "CoreMedia",
        "CoreVideo",
        "Foundation",
    ] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
}

/// VideoToolbox backend: one C file against the public C API of
/// VideoToolbox / CoreMedia / CoreVideo. The framework link lines reach
/// `cargo test` and the cdylib; consumers of the staticlib (the Swift
/// package) link the same frameworks themselves.
fn build_videotoolbox_backend() {
    println!("cargo:rustc-cfg=xdremux_hevc_vt");
    println!("cargo:rerun-if-changed=src/vt_hevc.c");
    cc::Build::new()
        .file("src/vt_hevc.c")
        .opt_level(2)
        .flag("-fvisibility=default")
        .warnings(true)
        .compile("xdremux_vt_hevc");
    for framework in ["VideoToolbox", "CoreMedia", "CoreVideo", "CoreFoundation"] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
}

/// Compile `vt_hevc.c` for the decode entry points on Apple targets.
/// `cfg(xdremux_hevc_vt_decode)` is set on macOS/iOS regardless of the
/// encode backend; the archive is only built when the VT encode backend
/// did not already compile the same file.
fn build_videotoolbox_decode(target_os: &str, want_vt_backend: bool) {
    if !matches!(target_os, "macos" | "ios") {
        return;
    }
    println!("cargo:rustc-cfg=xdremux_hevc_vt_decode");
    if want_vt_backend {
        return;
    }
    println!("cargo:rerun-if-changed=src/vt_hevc.c");
    cc::Build::new()
        .file("src/vt_hevc.c")
        .opt_level(2)
        .flag("-fvisibility=default")
        .warnings(true)
        .compile("xdremux_vt_hevc_decode");
    for framework in ["VideoToolbox", "CoreMedia", "CoreVideo", "CoreFoundation"] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
}

fn build_libheif_decoder(target_os: &str) {
    println!("cargo:rerun-if-env-changed=XDREMUX_LIBHEIF_PREFIX");
    println!("cargo:rerun-if-changed=src/libheif_helper.cpp");
    if std::env::var_os("CARGO_FEATURE_LIBHEIF_DECODER").is_none() {
        return;
    }
    let prefix = std::env::var_os("XDREMUX_LIBHEIF_PREFIX")
        .map(std::path::PathBuf::from)
        .expect("libheif-decoder requires XDREMUX_LIBHEIF_PREFIX (target-built libheif >= 1.23.4; see tools/native/README.md)");
    let include = prefix.join("include");
    let lib = prefix.join("lib");
    assert!(
        include.join("libheif/heif.h").is_file(),
        "libheif header missing in {}",
        include.display()
    );
    let library = if target_os == "windows" {
        "heif.lib"
    } else if target_os == "macos" || target_os == "ios" {
        "libheif.dylib"
    } else {
        "libheif.so"
    };
    assert!(
        lib.join(library).is_file(),
        "libheif shared/import library missing in {}",
        lib.display()
    );
    cc::Build::new()
        .cpp(true)
        .std("c++17")
        .file("src/libheif_helper.cpp")
        .include(include)
        .compile("xdremux_heif_decode");
    println!("cargo:rustc-link-search=native={}", lib.display());
    println!("cargo:rustc-link-lib=dylib=heif");
    if target_os == "android" || std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("ohos") {
        println!("cargo:rustc-link-lib=c++_shared");
    } else if target_os == "linux" {
        println!("cargo:rustc-link-lib=stdc++");
    } else if target_os == "macos" || target_os == "ios" {
        println!("cargo:rustc-link-lib=c++");
    }
    println!("cargo:rerun-if-changed={}", lib.join(library).display());
}
