//! Android Linker Namespace Bypass via dynamic /proc/self/maps and ELF parsing.
//!
//! On modern Android (7.0+ through Android 17 / API 37), untrusted applications are
//! placed in an isolated classloader namespace (`clns-X`), which denies standard `dlopen()`
//! on vendor and ODM libraries (`/odm/lib64`, `/vendor/lib64`), throwing:
//! `library "..." is not accessible for the namespace "clns-X"`.
//!
//! In Android's Project Treble architecture:
//! - Vendor and ODM hardware acceleration libraries belong to the `sphal` (Same-Process HAL) namespace.
//! - The `(default)` / system namespace is restricted to `/system` and `/apex` partitions and cannot
//!   load `/odm/lib64` libraries.
//! - Therefore, passing a `libc.so` caller address fails with:
//!   `library "/odm/lib64/..." needed or dlopened by "...libc.so" is not accessible for the namespace "(default)"`.
//!
//! To successfully load `/odm/lib64/libQnnHtp.so` and its Qualcomm V79 companion stubs,
//! this module implements two complementary mechanisms:
//! 1. **Explicit Namespace Loading (`__loader_android_dlopen_ext`)**:
//!    Retrieves the exported `"sphal"` namespace handle via `__loader_android_get_exported_namespace("sphal")`
//!    and loads the library directly into `sphal` using `ANDROID_DLEXT_USE_NAMESPACE` (0x200).
//! 2. **Vendor Caller Address Spoofing (`__loader_dlopen`)**:
//!    Scans `/proc/self/maps` for mapped vendor modules (such as `/vendor/lib64/egl/libGLESv2_adreno.so` or
//!    other SP-HAL modules). When `caller_addr` resides in a `/vendor/` library, the linker associates
//!    the call with the `sphal` namespace, allowing unrestricted access to `/odm/lib64/`.

use std::collections::HashMap;
use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::{Mutex, OnceLock};

pub type FnLoaderDlopen = unsafe extern "C" fn(*const c_char, i32, *const c_void) -> *mut c_void;
pub type FnLoaderDlsym = unsafe extern "C" fn(*mut c_void, *const c_char, *const c_void) -> *mut c_void;
pub type FnLoaderDlclose = unsafe extern "C" fn(*mut c_void) -> i32;
pub type FnLoaderDlerror = unsafe extern "C" fn() -> *const c_char;
pub type FnLoaderGetExportedNamespace = unsafe extern "C" fn(*const c_char) -> *mut c_void;

pub const ANDROID_DLEXT_USE_NAMESPACE: u64 = 0x200;

#[repr(C)]
pub struct AndroidDlExtInfo {
    pub flags: u64,
    pub reserved_addr: *mut c_void,
    pub reserved_size: usize,
    pub relro_fd: i32,
    pub library_fd: i32,
    pub library_fd_offset: i64,
    pub library_namespace: *mut c_void,
}

pub type FnLoaderDlopenExt = unsafe extern "C" fn(
    *const c_char,
    i32,
    *const AndroidDlExtInfo,
    *const c_void,
) -> *mut c_void;

#[derive(Clone, Copy)]
pub struct LinkerSymbols {
    pub dlopen: FnLoaderDlopen,
    pub dlsym: Option<FnLoaderDlsym>,
    pub dlclose: Option<FnLoaderDlclose>,
    pub dlerror: Option<FnLoaderDlerror>,
    pub get_exported_namespace: Option<FnLoaderGetExportedNamespace>,
    pub dlopen_ext: Option<FnLoaderDlopenExt>,
}

static LINKER_SYMBOLS: OnceLock<Option<LinkerSymbols>> = OnceLock::new();
static BYPASS_LOG: Mutex<Vec<String>> = Mutex::new(Vec::new());

pub fn log_bypass(msg: &str) {
    if let Ok(mut g) = BYPASS_LOG.lock() {
        g.push(msg.to_string());
    }
}

pub fn get_bypass_logs() -> Vec<String> {
    if let Ok(g) = BYPASS_LOG.lock() {
        g.clone()
    } else {
        Vec::new()
    }
}

/// Retrieve the resolved Bionic linker functions.
pub fn get_linker_symbols() -> Option<LinkerSymbols> {
    *LINKER_SYMBOLS.get_or_init(resolve_linker_symbols)
}

/// Fallback / System caller address inside libc.so.
pub fn get_system_caller_addr() -> *const c_void {
    #[cfg(target_os = "android")]
    {
        extern "C" {
            fn malloc(size: usize) -> *mut c_void;
        }
        malloc as *const c_void
    }
    #[cfg(not(target_os = "android"))]
    {
        std::ptr::null()
    }
}

/// Scan `/proc/self/maps` to find any mapped module under `/vendor/` or `/odm/`
/// that belongs to the `sphal` namespace.
pub fn find_vendor_caller_addr() -> Option<(*const c_void, String)> {
    let content = std::fs::read_to_string("/proc/self/maps").ok()?;
    for line in content.lines() {
        if (line.contains("/vendor/lib64/") || line.contains("/odm/lib64/"))
            && !line.contains("libQnnHtp")
        {
            let mut parts = line.split_whitespace();
            let range = parts.next()?;
            let perms = parts.next()?;
            let offset = parts.next()?;
            let _dev = parts.next()?;
            let _inode = parts.next()?;
            let path = parts.next()?;

            // Look for executable segments first, or ELF header (offset 0)
            if perms.contains('x') || offset == "00000000" || offset == "0" {
                let start_str = range.split('-').next()?;
                if let Ok(addr) = usize::from_str_radix(start_str, 16) {
                    return Some((addr as *const c_void, path.to_string()));
                }
            }
        }
    }
    None
}

/// Ensure the `sphal` namespace is active by loading a public vendor HAL library (e.g. libEGL.so).
pub fn warmup_sphal_namespace() {
    #[cfg(target_os = "android")]
    {
        extern "C" {
            fn dlopen(filename: *const c_char, flags: i32) -> *mut c_void;
        }
        unsafe {
            // libEGL is in /system/etc/public.libraries.txt and automatically triggers the vendor EGL/GLES driver in sphal
            let _ = dlopen(b"libEGL.so\0".as_ptr() as *const c_char, 2 /* RTLD_NOW */);
        }
    }
}

/// Resolve `__loader_*` functions from `linker64` in memory or on disk.
fn resolve_linker_symbols() -> Option<LinkerSymbols> {
    #[cfg(target_os = "android")]
    {
        let (base_addr, path) = match find_linker_in_maps() {
            Some(pair) => {
                log_bypass(&format!("✓ Found linker in /proc/self/maps: base=0x{:x}, path={}", pair.0, pair.1));
                pair
            }
            None => {
                log_bypass("✗ Linker not found in /proc/self/maps");
                return None;
            }
        };

        // Strategy 1: Read the linker ELF file from disk (e.g. /apex/com.android.runtime/bin/linker64)
        let symbols = if let Ok(data) = std::fs::read(&path) {
            log_bypass(&format!("✓ Read {} bytes from {}", data.len(), path));
            find_symbols_in_elf_bytes(&data, base_addr)
        } else {
            log_bypass(&format!("⚠ Could not read {} from disk, attempting in-memory ELF parsing", path));
            // Strategy 2: Parse directly from mapped memory
            unsafe { find_symbols_in_memory(base_addr) }
        };

        let sym_map = match symbols {
            Some(map) => {
                log_bypass(&format!("✓ Discovered {} linker symbols in ELF", map.len()));
                map
            }
            None => {
                log_bypass("✗ Failed to parse symbols from linker ELF");
                return None;
            }
        };

        let dlopen_addr = match sym_map.get("__loader_dlopen").or_else(|| sym_map.get("dlopen")) {
            Some(&a) => {
                log_bypass(&format!("✓ Located __loader_dlopen at 0x{:x}", a));
                a
            }
            None => {
                log_bypass("✗ __loader_dlopen symbol not found in linker");
                return None;
            }
        };

        let dlsym_addr = sym_map.get("__loader_dlsym").or_else(|| sym_map.get("dlsym")).copied();
        if let Some(a) = dlsym_addr {
            log_bypass(&format!("✓ Located __loader_dlsym at 0x{:x}", a));
        }

        let dlclose_addr = sym_map.get("__loader_dlclose").or_else(|| sym_map.get("dlclose")).copied();
        let dlerror_addr = sym_map.get("__loader_dlerror").or_else(|| sym_map.get("dlerror")).copied();

        let get_exported_ns = sym_map
            .get("__loader_android_get_exported_namespace")
            .or_else(|| sym_map.get("android_get_exported_namespace"))
            .copied();
        if let Some(a) = get_exported_ns {
            log_bypass(&format!("✓ Located __loader_android_get_exported_namespace at 0x{:x}", a));
        }

        let dlopen_ext = sym_map
            .get("__loader_android_dlopen_ext")
            .or_else(|| sym_map.get("android_dlopen_ext"))
            .copied();
        if let Some(a) = dlopen_ext {
            log_bypass(&format!("✓ Located __loader_android_dlopen_ext at 0x{:x}", a));
        }

        unsafe {
            Some(LinkerSymbols {
                dlopen: std::mem::transmute(dlopen_addr),
                dlsym: dlsym_addr.map(|a| std::mem::transmute(a)),
                dlclose: dlclose_addr.map(|a| std::mem::transmute(a)),
                dlerror: dlerror_addr.map(|a| std::mem::transmute(a)),
                get_exported_namespace: get_exported_ns.map(|a| std::mem::transmute(a)),
                dlopen_ext: dlopen_ext.map(|a| std::mem::transmute(a)),
            })
        }
    }
    #[cfg(not(target_os = "android"))]
    {
        None
    }
}

/// Find base virtual address and path of `linker64` / `linker` in `/proc/self/maps`.
pub fn find_linker_in_maps() -> Option<(usize, String)> {
    let content = std::fs::read_to_string("/proc/self/maps").ok()?;
    for line in content.lines() {
        if line.contains("/linker64") || line.contains("/linker") {
            let mut parts = line.split_whitespace();
            let range = parts.next()?;
            let _perms = parts.next()?;
            let offset = parts.next()?;
            let _dev = parts.next()?;
            let _inode = parts.next()?;
            let path = parts.next()?;

            // The ELF base mapping is at file offset 0
            if offset == "00000000" || offset == "0" {
                let start_str = range.split('-').next()?;
                if let Ok(base_addr) = usize::from_str_radix(start_str, 16) {
                    return Some((base_addr, path.to_string()));
                }
            }
        }
    }
    None
}

/// Parse ELF64 bytes and find symbol virtual addresses (base_addr + symbol_offset).
pub fn find_symbols_in_elf_bytes(bytes: &[u8], base_addr: usize) -> Option<HashMap<String, usize>> {
    if bytes.len() < 64 || &bytes[0..4] != b"\x7fELF" || bytes[4] != 2 {
        return None; // Must be 64-bit ELF
    }

    let is_little_endian = bytes[5] == 1;
    if !is_little_endian {
        return None;
    }

    let mut results = HashMap::new();

    // 1. Try Section Headers (if present)
    let e_shoff = u64::from_le_bytes(bytes[0x28..0x30].try_into().ok()?) as usize;
    let e_shentsize = u16::from_le_bytes(bytes[0x3A..0x3C].try_into().ok()?) as usize;
    let e_shnum = u16::from_le_bytes(bytes[0x3C..0x3E].try_into().ok()?) as usize;

    if e_shoff != 0 && e_shnum > 0 && e_shentsize >= 64 {
        let mut dynsym_off = 0usize;
        let mut dynsym_size = 0usize;
        let mut strtab_idx = 0usize;

        for i in 0..e_shnum {
            let sh_start = e_shoff + i * e_shentsize;
            if sh_start + 64 > bytes.len() {
                break;
            }
            let sh = &bytes[sh_start..sh_start + 64];
            let sh_type = u32::from_le_bytes(sh[4..8].try_into().ok()?);
            if sh_type == 11 {
                // SHT_DYNSYM
                dynsym_off = u64::from_le_bytes(sh[24..32].try_into().ok()?) as usize;
                dynsym_size = u64::from_le_bytes(sh[32..40].try_into().ok()?) as usize;
                strtab_idx = u32::from_le_bytes(sh[40..44].try_into().ok()?) as usize;
                break;
            }
        }

        if dynsym_off != 0 && strtab_idx < e_shnum {
            let strtab_sh_start = e_shoff + strtab_idx * e_shentsize;
            if strtab_sh_start + 64 <= bytes.len() {
                let strtab_sh = &bytes[strtab_sh_start..strtab_sh_start + 64];
                let strtab_off = u64::from_le_bytes(strtab_sh[24..32].try_into().ok()?) as usize;
                let strtab_size = u64::from_le_bytes(strtab_sh[32..40].try_into().ok()?) as usize;

                if strtab_off + strtab_size <= bytes.len() {
                    let strtab = &bytes[strtab_off..strtab_off + strtab_size];
                    let sym_count = dynsym_size / 24;

                    for i in 0..sym_count {
                        let sym_start = dynsym_off + i * 24;
                        if sym_start + 24 > bytes.len() {
                            break;
                        }
                        let sym = &bytes[sym_start..sym_start + 24];
                        let st_name = u32::from_le_bytes(sym[0..4].try_into().ok()?) as usize;
                        let st_value = u64::from_le_bytes(sym[8..16].try_into().ok()?) as usize;

                        if st_name < strtab.len() {
                            let mut end = st_name;
                            while end < strtab.len() && strtab[end] != 0 {
                                end += 1;
                            }
                            if let Ok(name) = std::str::from_utf8(&strtab[st_name..end]) {
                                if name.starts_with("__loader_")
                                    || name.starts_with("android_")
                                    || name == "malloc"
                                    || name == "dlopen"
                                    || name == "dlsym"
                                {
                                    results.insert(name.to_string(), base_addr + st_value);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // 2. If section headers didn't yield __loader_dlopen, parse Program Headers (PT_DYNAMIC)
    if !results.contains_key("__loader_dlopen") {
        let e_phoff = u64::from_le_bytes(bytes[0x20..0x28].try_into().ok()?) as usize;
        let e_phentsize = u16::from_le_bytes(bytes[0x36..0x38].try_into().ok()?) as usize;
        let e_phnum = u16::from_le_bytes(bytes[0x38..0x3A].try_into().ok()?) as usize;

        if e_phoff != 0 && e_phnum > 0 && e_phentsize >= 56 {
            let mut dynamic_vaddr = 0usize;
            let mut dynamic_filesz = 0usize;
            let mut load_segments = Vec::new();

            for i in 0..e_phnum {
                let ph_start = e_phoff + i * e_phentsize;
                if ph_start + 56 > bytes.len() {
                    break;
                }
                let ph = &bytes[ph_start..ph_start + 56];
                let p_type = u32::from_le_bytes(ph[0..4].try_into().ok()?);
                let p_offset = u64::from_le_bytes(ph[8..16].try_into().ok()?) as usize;
                let p_vaddr = u64::from_le_bytes(ph[16..24].try_into().ok()?) as usize;
                let p_filesz = u64::from_le_bytes(ph[32..40].try_into().ok()?) as usize;

                if p_type == 1 {
                    load_segments.push((p_vaddr, p_offset, p_filesz));
                } else if p_type == 2 {
                    dynamic_vaddr = p_vaddr;
                    dynamic_filesz = p_filesz;
                }
            }

            let vaddr_to_offset = |va: usize| -> Option<usize> {
                for &(seg_va, seg_off, seg_sz) in &load_segments {
                    if va >= seg_va && va < seg_va + seg_sz {
                        return Some(seg_off + (va - seg_va));
                    }
                }
                None
            };

            if let Some(dyn_off) = vaddr_to_offset(dynamic_vaddr) {
                let mut symtab_vaddr = 0usize;
                let mut strtab_vaddr = 0usize;
                let mut strtab_size = 0usize;
                let mut hash_vaddr = 0usize;

                let dyn_entries = dynamic_filesz / 16;
                for i in 0..dyn_entries {
                    let entry_off = dyn_off + i * 16;
                    if entry_off + 16 > bytes.len() {
                        break;
                    }
                    let tag = i64::from_le_bytes(bytes[entry_off..entry_off + 8].try_into().ok()?);
                    let val = u64::from_le_bytes(bytes[entry_off + 8..entry_off + 16].try_into().ok()?) as usize;

                    match tag {
                        5 => strtab_vaddr = val,    // DT_STRTAB
                        6 => symtab_vaddr = val,    // DT_SYMTAB
                        10 => strtab_size = val,   // DT_STRSZ
                        4 => hash_vaddr = val,      // DT_HASH
                        _ => {}
                    }
                }

                if let (Some(sym_off), Some(str_off)) = (vaddr_to_offset(symtab_vaddr), vaddr_to_offset(strtab_vaddr)) {
                    let mut num_syms = 0usize;
                    if let Some(h_off) = vaddr_to_offset(hash_vaddr) {
                        if h_off + 8 <= bytes.len() {
                            let _nbucket = u32::from_le_bytes(bytes[h_off..h_off + 4].try_into().ok()?) as usize;
                            let nchain = u32::from_le_bytes(bytes[h_off + 4..h_off + 8].try_into().ok()?) as usize;
                            num_syms = nchain;
                        }
                    }
                    if num_syms == 0 {
                        num_syms = 4096;
                    }

                    let str_limit = if strtab_size > 0 { str_off + strtab_size } else { bytes.len() };
                    let max_str = str_limit.min(bytes.len());
                    let strtab = &bytes[str_off..max_str];

                    for i in 0..num_syms {
                        let sym_start = sym_off + i * 24;
                        if sym_start + 24 > bytes.len() {
                            break;
                        }
                        let sym = &bytes[sym_start..sym_start + 24];
                        let st_name = u32::from_le_bytes(sym[0..4].try_into().ok()?) as usize;
                        let st_value = u64::from_le_bytes(sym[8..16].try_into().ok()?) as usize;

                        if st_name < strtab.len() {
                            let mut end = st_name;
                            while end < strtab.len() && strtab[end] != 0 {
                                end += 1;
                            }
                            if let Ok(name) = std::str::from_utf8(&strtab[st_name..end]) {
                                if name.starts_with("__loader_")
                                    || name.starts_with("android_")
                                    || name == "malloc"
                                    || name == "dlopen"
                                    || name == "dlsym"
                                {
                                    results.insert(name.to_string(), base_addr + st_value);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if results.is_empty() {
        None
    } else {
        Some(results)
    }
}

/// Fallback: parse symbols directly from memory mapped at `base_addr`.
#[cfg(target_os = "android")]
unsafe fn find_symbols_in_memory(base_addr: usize) -> Option<HashMap<String, usize>> {
    let ehdr_ptr = base_addr as *const u8;
    if ehdr_ptr.is_null() {
        return None;
    }
    if std::slice::from_raw_parts(ehdr_ptr, 4) != b"\x7fELF" {
        return None;
    }
    let is_64 = *ehdr_ptr.add(4) == 2;
    if !is_64 {
        return None;
    }

    let e_phoff = std::ptr::read_unaligned(ehdr_ptr.add(0x20) as *const u64) as usize;
    let e_phentsize = std::ptr::read_unaligned(ehdr_ptr.add(0x36) as *const u16) as usize;
    let e_phnum = std::ptr::read_unaligned(ehdr_ptr.add(0x38) as *const u16) as usize;

    let mut dynamic_vaddr = 0usize;
    let mut dynamic_memsz = 0usize;

    for i in 0..e_phnum {
        let ph_ptr = ehdr_ptr.add(e_phoff + i * e_phentsize);
        let p_type = std::ptr::read_unaligned(ph_ptr as *const u32);
        if p_type == 2 {
            dynamic_vaddr = std::ptr::read_unaligned(ph_ptr.add(16) as *const u64) as usize;
            dynamic_memsz = std::ptr::read_unaligned(ph_ptr.add(40) as *const u64) as usize;
            break;
        }
    }

    if dynamic_vaddr == 0 {
        return None;
    }

    let dyn_ptr = (base_addr + dynamic_vaddr) as *const u8;
    let dyn_entries = dynamic_memsz / 16;
    let mut symtab_addr = 0usize;
    let mut strtab_addr = 0usize;
    let mut strtab_size = 0usize;
    let mut hash_addr = 0usize;

    let to_addr = |v: usize| -> usize {
        if v < base_addr {
            base_addr + v
        } else {
            v
        }
    };

    for i in 0..dyn_entries {
        let entry_ptr = dyn_ptr.add(i * 16);
        let tag = std::ptr::read_unaligned(entry_ptr as *const i64);
        let val = std::ptr::read_unaligned(entry_ptr.add(8) as *const u64) as usize;

        match tag {
            5 => strtab_addr = to_addr(val),  // DT_STRTAB
            6 => symtab_addr = to_addr(val),  // DT_SYMTAB
            10 => strtab_size = val,          // DT_STRSZ
            4 => hash_addr = to_addr(val),    // DT_HASH
            _ => {}
        }
    }

    if symtab_addr == 0 || strtab_addr == 0 {
        return None;
    }

    let mut num_syms = 2048usize;
    if hash_addr != 0 {
        let nchain = std::ptr::read_unaligned((hash_addr + 4) as *const u32) as usize;
        if nchain > 0 && nchain < 65536 {
            num_syms = nchain;
        }
    }

    let strtab_bytes = std::slice::from_raw_parts(strtab_addr as *const u8, strtab_size.max(4096));
    let mut results = HashMap::new();

    for i in 0..num_syms {
        let sym_ptr = (symtab_addr + i * 24) as *const u8;
        let st_name = std::ptr::read_unaligned(sym_ptr as *const u32) as usize;
        let st_value = std::ptr::read_unaligned(sym_ptr.add(8) as *const u64) as usize;

        if st_name < strtab_bytes.len() {
            let mut end = st_name;
            while end < strtab_bytes.len() && strtab_bytes[end] != 0 {
                end += 1;
            }
            if let Ok(name) = std::str::from_utf8(&strtab_bytes[st_name..end]) {
                if name.starts_with("__loader_")
                    || name.starts_with("android_")
                    || name == "malloc"
                    || name == "dlopen"
                    || name == "dlsym"
                {
                    results.insert(name.to_string(), base_addr + st_value);
                }
            }
        }
    }

    if results.is_empty() {
        None
    } else {
        Some(results)
    }
}

/// Perform a namespace-bypassing `dlopen()`.
pub unsafe fn bypass_dlopen(path: &str, flags: i32) -> Result<*mut c_void, String> {
    let c_path = CString::new(path).map_err(|e| e.to_string())?;

    // Warm up sphal namespace if not already initialized
    warmup_sphal_namespace();

    let vendor_caller = find_vendor_caller_addr();
    if let Some((addr, ref p)) = vendor_caller {
        log_bypass(&format!("ℹ Found vendor module in maps: {} (addr: {:p})", p, addr));
    } else {
        log_bypass("ℹ No vendor module currently mapped in /proc/self/maps");
    }

    if let Some(syms) = get_linker_symbols() {
        // Strategy 1: Explicit Namespace Loading via __loader_android_dlopen_ext
        // Target the `sphal` namespace (Same-Process HAL, home of /odm/lib64 and /vendor/lib64)
        if let (Some(get_ns_fn), Some(dlopen_ext_fn)) = (syms.get_exported_namespace, syms.dlopen_ext) {
            for target_ns in &["sphal", "vendor", "odm"] {
                if let Ok(c_ns) = CString::new(*target_ns) {
                    let ns_ptr = get_ns_fn(c_ns.as_ptr());
                    if !ns_ptr.is_null() {
                        log_bypass(&format!("✓ Retrieved exported namespace '{}' handle: {:p}", target_ns, ns_ptr));
                        let extinfo = AndroidDlExtInfo {
                            flags: ANDROID_DLEXT_USE_NAMESPACE,
                            reserved_addr: std::ptr::null_mut(),
                            reserved_size: 0,
                            relro_fd: -1,
                            library_fd: -1,
                            library_fd_offset: 0,
                            library_namespace: ns_ptr,
                        };

                        let caller = vendor_caller.as_ref().map(|(a, _)| *a).unwrap_or_else(get_system_caller_addr);
                        let handle = dlopen_ext_fn(c_path.as_ptr(), flags, &extinfo, caller);
                        if !handle.is_null() {
                            log_bypass(&format!("✓ Successfully loaded {} into namespace '{}'", path, target_ns));
                            return Ok(handle);
                        } else if let Some(err_fn) = syms.dlerror {
                            let p = err_fn();
                            if !p.is_null() {
                                let err_str = CStr::from_ptr(p).to_string_lossy().to_string();
                                log_bypass(&format!("ℹ dlopen_ext for {} into '{}' returned: {}", path, target_ns, err_str));
                            }
                        }
                    }
                }
            }
        }

        // Strategy 2: Vendor Caller Address Spoofing via __loader_dlopen
        // Passing an address inside a /vendor/ module causes Bionic to treat the caller as sphal
        if let Some((v_addr, ref v_path)) = vendor_caller {
            log_bypass(&format!("ℹ Attempting caller spoofing with vendor module {} ({:p})", v_path, v_addr));
            let handle = (syms.dlopen)(c_path.as_ptr(), flags, v_addr);
            if !handle.is_null() {
                log_bypass(&format!("✓ Successfully loaded {} via vendor caller spoofing", path));
                return Ok(handle);
            } else if let Some(err_fn) = syms.dlerror {
                let p = err_fn();
                if !p.is_null() {
                    let err_str = CStr::from_ptr(p).to_string_lossy().to_string();
                    log_bypass(&format!("ℹ dlopen with vendor caller returned: {}", err_str));
                }
            }
        }

        // Strategy 3: Standard __loader_dlopen with system caller
        let sys_caller = get_system_caller_addr();
        let handle = (syms.dlopen)(c_path.as_ptr(), flags, sys_caller);
        if !handle.is_null() {
            log_bypass(&format!("✓ Successfully loaded {} via system caller", path));
            return Ok(handle);
        }
        if let Some(err_fn) = syms.dlerror {
            let p = err_fn();
            if !p.is_null() {
                let err_str = CStr::from_ptr(p).to_string_lossy().to_string();
                return Err(format!("__loader_dlopen failed: {err_str}"));
            }
        }
    }

    // Fallback to standard dlopen
    #[cfg(target_os = "android")]
    {
        extern "C" {
            fn dlopen(filename: *const c_char, flags: i32) -> *mut c_void;
            fn dlerror() -> *const c_char;
        }
        let _ = dlerror();
        let h = dlopen(c_path.as_ptr(), flags);
        if !h.is_null() {
            return Ok(h);
        }
        let p = dlerror();
        let msg = if !p.is_null() {
            CStr::from_ptr(p).to_string_lossy().to_string()
        } else {
            "dlopen returned null".to_string()
        };
        Err(msg)
    }
    #[cfg(not(target_os = "android"))]
    {
        Err(format!("bypass_dlopen not supported on non-Android for {path}"))
    }
}

/// Perform a namespace-bypassing `dlsym()`.
pub unsafe fn bypass_dlsym(handle: *mut c_void, symbol: &str) -> Result<*mut c_void, String> {
    let c_sym = CString::new(symbol).map_err(|e| e.to_string())?;

    if let Some(syms) = get_linker_symbols() {
        if let Some(dlsym_fn) = syms.dlsym {
            // First try with vendor caller if available
            if let Some((v_addr, _)) = find_vendor_caller_addr() {
                let sym_ptr = dlsym_fn(handle, c_sym.as_ptr(), v_addr);
                if !sym_ptr.is_null() {
                    return Ok(sym_ptr);
                }
            }

            // Fallback to system caller
            let caller_addr = get_system_caller_addr();
            let sym_ptr = dlsym_fn(handle, c_sym.as_ptr(), caller_addr);
            if !sym_ptr.is_null() {
                return Ok(sym_ptr);
            }
            if let Some(err_fn) = syms.dlerror {
                let p = err_fn();
                if !p.is_null() {
                    let err_str = CStr::from_ptr(p).to_string_lossy().to_string();
                    return Err(format!("__loader_dlsym failed: {err_str}"));
                }
            }
        }
    }

    #[cfg(target_os = "android")]
    {
        extern "C" {
            fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
            fn dlerror() -> *const c_char;
        }
        let _ = dlerror();
        let p = dlsym(handle, c_sym.as_ptr());
        if !p.is_null() {
            return Ok(p);
        }
        let ep = dlerror();
        let msg = if !ep.is_null() {
            CStr::from_ptr(ep).to_string_lossy().to_string()
        } else {
            "dlsym returned null".to_string()
        };
        Err(msg)
    }
    #[cfg(not(target_os = "android"))]
    {
        Err("bypass_dlsym not supported on non-Android".to_string())
    }
}

/// Perform a namespace-bypassing `dlclose()`.
pub unsafe fn bypass_dlclose(handle: *mut c_void) -> i32 {
    if let Some(syms) = get_linker_symbols() {
        if let Some(close_fn) = syms.dlclose {
            return close_fn(handle);
        }
    }
    #[cfg(target_os = "android")]
    {
        extern "C" {
            fn dlclose(handle: *mut c_void) -> i32;
        }
        dlclose(handle)
    }
    #[cfg(not(target_os = "android"))]
    {
        0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_elf_parser_on_ndk_library() {
        let ndk_libc = r"C:\Users\Beet\AppData\Local\Android\sdk\ndk\28.2.13676358\toolchains\llvm\prebuilt\windows-x86_64\sysroot\usr\lib\aarch64-linux-android\35\libc.so";
        if let Ok(bytes) = std::fs::read(ndk_libc) {
            let syms = find_symbols_in_elf_bytes(&bytes, 0x100000);
            assert!(syms.is_some(), "Expected ELF parsing to succeed on NDK libc.so");
            let map = syms.unwrap();
            println!("Found {} matching symbols in NDK libc.so", map.len());
            assert!(map.contains_key("malloc"), "Expected malloc to be found");
            println!("malloc offset: 0x{:x}", map["malloc"]);
        }
    }
}
