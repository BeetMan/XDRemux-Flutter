// SPDX-License-Identifier: GPL-3.0-only
//! E2–E4 integration test suite for Apple Texture Styles inference, HEIC assembly,
//! negative/failure rollbacks, invariant preservation, and native `NeutrinoCore` readback.
//!
//! Offline hermetic suite:
//!   `cargo test -p xdremux-core --test texture_styles_export`
//!
//! Real-Mac native suite (macOS 27+ Apple Silicon):
//!   `XDREMUX_TEXTURE_SAMPLE_DIR="$PWD/../test-media/sources" \`
//!   `  cargo test --release -p xdremux-core --test texture_styles_export -- --ignored --nocapture`

use serde_json::{json, Value};
use std::collections::HashSet;
use std::ffi::{CStr, CString};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Instant;

use xdremux_core::apple_texture::{
    match_faces_to_instances, native_texture_adapter_available, native_texture_os_supported,
    norm_point_upright_to_storage, transform_l8_upright_to_storage,
    verify_heif_with_native_readback, TextureInferenceMode, NATIVE_PART_ROLES,
    PERSON_INSTANCES_URI,
};
use xdremux_core::iso21496::IsoMeta;
use xdremux_core::iso_validate;
use xdremux_core::isobmff::{
    self, make_box, make_iinf_box, make_iloc_box, make_infe_box, make_ipma_entry,
    make_iref_full_box, make_ispe_box, make_pitm_box, parse_boxes, write_u16be, write_u32be,
    IlocEntry, IpmaEntry, IrefEntry, ParsedMeta,
};
use xdremux_core::isobmff_write;
use xdremux_core::jpeg_export::{assemble_hdr_jpeg, encode_jpeg, StaticJpegMetadata};
use xdremux_core::styles_bplist::BplistWriter;
use xdremux_core::styles_scaffold;
use xdremux_core::texture_styles::{
    apply_styles3_texture_with_contour, apply_styles3_texture_with_contour_and_cancel,
    assemble_texture_styles_heif, has_texture_style_metadata, inject_uri_metadata_item,
    make_fsinc_xmp, patch_apple_exif_processing_flags, texture_info_payload,
    validate_texture_plist_contract, verify_assembled_texture_heif, TextureMaskCarrier,
    APPLE_IMAGE_PROCESSING_FLAG_TEXTURE, HAIR_MATTE_URI, NATIVE_SKIN_CARRIER_URI,
    TEXTURE_STYLES_URI,
};
use xdremux_core::{
    xdremux_apply_styles3, xdremux_attach_style_layers, xdremux_convert_pipeline,
    xdremux_free_string, xdremux_progress_begin, xdremux_progress_cancel, xdremux_progress_end,
    xdremux_verify_output, xdremux_verify_styles3_output, xdremux_verify_styles_output,
};

struct TempDir(PathBuf);

impl TempDir {
    fn new(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!(
            "xdremux_tex_test_{tag}_{}_{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("create temp test dir");
        Self(dir)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn make_aux_c(uri: &str) -> Vec<u8> {
    let mut pl = Vec::with_capacity(4 + uri.len() + 1);
    pl.extend_from_slice(&[0u8; 4]);
    pl.extend_from_slice(uri.as_bytes());
    pl.push(0);
    make_box(b"auxC", &pl)
}

fn make_hvcc_mono() -> Vec<u8> {
    let mut p = Vec::new();
    p.push(1);
    p.push(0x04);
    p.extend_from_slice(&[0, 0, 0, 0]);
    p.extend_from_slice(&[0; 6]);
    p.push(0);
    p.extend_from_slice(&[0, 0]);
    p.push(0);
    p.push(0xFC); // chroma = 0 (4:0:0 mono)
    p.push(0xF8);
    p.push(0xF8);
    p.extend_from_slice(&[0, 0]);
    p.push(0x0F);
    p.push(0);
    make_box(b"hvcC", &p)
}

fn make_pixi(channels: u8) -> Vec<u8> {
    let mut p = vec![0, 0, 0, 0, channels];
    for _ in 0..channels {
        p.push(8);
    }
    make_box(b"pixi", &p)
}

fn build_exif_tiff_with_makernote(mn: Option<&[u8]>) -> Vec<u8> {
    let dt = b"2026:12:12 12:00:00\0"; // 20 bytes
    let mut tiff = Vec::new();
    tiff.extend_from_slice(b"II");
    tiff.extend_from_slice(&42u16.to_le_bytes());
    tiff.extend_from_slice(&8u32.to_le_bytes()); // IFD0 offset = 8

    // IFD0 at 8: 1 entry (0x8769 ExifIFDPointer) -> 2 + 12 + 4 = 18 bytes -> ExifIFD at 26
    let exif_ifd_off = 26u32;
    tiff.extend_from_slice(&1u16.to_le_bytes());
    tiff.extend_from_slice(&0x8769u16.to_le_bytes());
    tiff.extend_from_slice(&4u16.to_le_bytes()); // LONG
    tiff.extend_from_slice(&1u32.to_le_bytes());
    tiff.extend_from_slice(&exif_ifd_off.to_le_bytes());
    tiff.extend_from_slice(&0u32.to_le_bytes());

    let n_entries = if mn.is_some() { 2u16 } else { 1u16 };
    let data_off = exif_ifd_off + 2 + (n_entries as u32) * 12 + 4;
    tiff.extend_from_slice(&n_entries.to_le_bytes());
    // 0x9003 DateTimeOriginal
    tiff.extend_from_slice(&0x9003u16.to_le_bytes());
    tiff.extend_from_slice(&2u16.to_le_bytes()); // ASCII
    tiff.extend_from_slice(&(dt.len() as u32).to_le_bytes());
    tiff.extend_from_slice(&data_off.to_le_bytes());
    if let Some(note) = mn {
        let mn_off = data_off + dt.len() as u32;
        tiff.extend_from_slice(&0x927Cu16.to_le_bytes());
        tiff.extend_from_slice(&7u16.to_le_bytes()); // UNDEFINED
        tiff.extend_from_slice(&(note.len() as u32).to_le_bytes());
        tiff.extend_from_slice(&mn_off.to_le_bytes());
    }
    tiff.extend_from_slice(&0u32.to_le_bytes()); // next IFD
    tiff.extend_from_slice(dt);
    if let Some(note) = mn {
        tiff.extend_from_slice(note);
    }

    let mut exif = vec![0, 0, 0, 6];
    exif.extend_from_slice(b"Exif\0\0");
    exif.extend_from_slice(&tiff);
    exif
}

fn make_exif_with_apple_styles_mn() -> Vec<u8> {
    let base = build_exif_tiff_with_makernote(None);
    let mn = styles_scaffold::compose_styles_maker_note(&base).expect("compose Apple MakerNote");
    build_exif_tiff_with_makernote(Some(&mn))
}

fn read_item_payload_test(data: &[u8], meta: &ParsedMeta, item_id: u32) -> Result<Vec<u8>, String> {
    let loc = meta
        .iloc_entries
        .iter()
        .find(|e| e.item_id == item_id)
        .ok_or_else(|| format!("missing iloc for item {item_id}"))?;
    if (loc.construction_method & 0xF) != 0 {
        return Err(format!(
            "unsupported iloc construction_method {} for item {item_id}",
            loc.construction_method
        ));
    }
    let mut out = Vec::new();
    for &(off, len) in &loc.extents {
        let start = off as usize;
        let end = start + len as usize;
        let slice = data
            .get(start..end)
            .ok_or_else(|| format!("iloc out of bounds for item {item_id}: {start}..{end}"))?;
        out.extend_from_slice(slice);
    }
    Ok(out)
}

fn verify_output_file(p: &Path) -> bool {
    let c = CString::new(p.to_string_lossy().as_ref()).unwrap();
    xdremux_verify_output(c.as_ptr())
}

fn verify_styles_file(p: &Path) -> bool {
    let c = CString::new(p.to_string_lossy().as_ref()).unwrap();
    xdremux_verify_styles_output(c.as_ptr())
}

fn verify_styles3_file(p: &Path) -> bool {
    let c = CString::new(p.to_string_lossy().as_ref()).unwrap();
    xdremux_verify_styles3_output(c.as_ptr())
}

/// Build a synthetic carrier HEIC matching native adapter `texture-encode-l8` layout
/// (`semanticskinmatte` auxiliary item).
fn make_synthetic_carrier_heic(
    w: u32,
    h: u32,
    aux_uri: &str,
    key: Option<&str>,
) -> TextureMaskCarrier {
    let ftyp = make_box(b"ftyp", b"heic\0\0\0\0heicmif1");
    let hdlr = make_box(b"hdlr", b"\0\0\0\0\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0");
    let pitm = make_pitm_box(0, 1);
    let primary_bytes = vec![0u8, 0, 0, 1, 0x26, 0x01, 0xAA, 0xBB];
    let aux_bytes = vec![0u8, 0, 0, 1, 0x28, 0x01, 0xCC, 0xDD, 0xEE];

    let props = [
        make_ispe_box(w, h),                 // 1
        make_pixi(3),                        // 2
        make_hvcc_mono(),                    // 3
        make_aux_c(NATIVE_SKIN_CARRIER_URI), // 4
        make_pixi(1),                        // 5
    ];
    let ipco = make_box(b"ipco", &props.concat());
    let mut ipma_pl = vec![0, 0, 0, 0, 0, 0, 0, 2];
    ipma_pl.extend_from_slice(&make_ipma_entry(1, &[(1, false), (2, false), (3, true)], 0));
    ipma_pl.extend_from_slice(&make_ipma_entry(
        2,
        &[(4, true), (1, false), (5, false), (3, true)],
        0,
    ));
    let ipma = make_box(b"ipma", &ipma_pl);
    let iprp = make_box(b"iprp", &[ipco, ipma].concat());
    let iref = make_iref_full_box(
        0,
        &[IrefEntry {
            rtype: "auxl".into(),
            from: 2,
            to: vec![1],
        }],
    );
    let iinf = make_iinf_box(
        0,
        &[make_infe_box(1, "hvc1", 0), make_infe_box(2, "hvc1", 1)],
    );

    let build_meta = |base_off: u64| {
        let iloc = make_iloc_box(&[
            IlocEntry {
                item_id: 1,
                construction_method: 0,
                data_reference_index: 0,
                extents: vec![(base_off, primary_bytes.len() as u64)],
            },
            IlocEntry {
                item_id: 2,
                construction_method: 0,
                data_reference_index: 0,
                extents: vec![(
                    base_off + primary_bytes.len() as u64,
                    aux_bytes.len() as u64,
                )],
            },
        ]);
        let children = [
            hdlr.clone(),
            pitm.clone(),
            iinf.clone(),
            iref.clone(),
            iprp.clone(),
            iloc,
        ]
        .concat();
        let mut meta_pl = vec![0u8; 4];
        meta_pl.extend_from_slice(&children);
        make_box(b"meta", &meta_pl)
    };

    let meta0 = build_meta(0);
    let base_off = (ftyp.len() + meta0.len() + 8) as u64;
    let meta = build_meta(base_off);
    assert_eq!(meta.len(), meta0.len());

    let mut mdat_pl = Vec::new();
    mdat_pl.extend_from_slice(&primary_bytes);
    mdat_pl.extend_from_slice(&aux_bytes);
    let mdat = make_box(b"mdat", &mdat_pl);

    let mut codec_heic = Vec::new();
    codec_heic.extend_from_slice(&ftyp);
    codec_heic.extend_from_slice(&meta);
    codec_heic.extend_from_slice(&mdat);

    TextureMaskCarrier {
        auxiliary_type: aux_uri.to_string(),
        codec_heic,
        instance_reference_key: key.map(str::to_string),
    }
}

/// Build a synthetic Styles 2 HEIC containing:
///   1: primary hvc1 (`w x h`, optional `irot`)
///   2: Exif (Apple MakerNote with tag 84 = 2)
///   3: tmap
///   4: hdrgainmap hvc1
///   5: styledeltamap hvc1
///   6: styleMetadata (`tag:apple.com,2023:photo:metadata:styles`)
///   optional 7: existing `urn:com:apple:photo:2019:aux:semantichairmatte`
fn make_synthetic_styles2_heif(w: u32, h: u32, irot_turns: u8, include_hair: bool) -> Vec<u8> {
    let ftyp = make_box(b"ftyp", b"heic\0\0\0\0heicmif1");
    let hdlr = make_box(b"hdlr", b"\0\0\0\0\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0");
    let pitm = make_pitm_box(0, 1);

    let primary_bytes = b"SYNTH_PRIMARY_PAYLOAD_BYTES".to_vec();
    let exif_bytes = make_exif_with_apple_styles_mn();
    let tmap_bytes = b"SYNTH_TMAP_BYTES".to_vec();
    let gain_bytes = b"SYNTH_GAINMAP_BYTES".to_vec();
    let delta_bytes = b"SYNTH_STYLEDELTAMAP_BYTES".to_vec();
    let styles_bytes = b"bplist00SYNTH_STYLE_META".to_vec();
    let hair_bytes = b"SYNTH_EXISTING_HAIR_MATTE".to_vec();

    let mut props = vec![
        make_ispe_box(w, h),                                      // 1
        make_pixi(3),                                             // 2
        make_hvcc_mono(),                                         // 3
        make_aux_c("urn:com:apple:photo:2020:aux:hdrgainmap"),    // 4
        make_pixi(1),                                             // 5
        make_aux_c("urn:com:apple:photo:2024:aux:styledeltamap"), // 6
        isobmff::make_irot_box(irot_turns),                       // 7
        make_aux_c(HAIR_MATTE_URI),                               // 8
    ];
    let _ = &mut props;
    let ipco = make_box(b"ipco", &props.concat());

    let mut primary_assocs = vec![(1, false), (2, false), (3, true)];
    if irot_turns != 0 {
        primary_assocs.push((7, true));
    }

    let mut ipma_entries = vec![
        make_ipma_entry(1, &primary_assocs, 0),
        make_ipma_entry(3, &[(1, false), (2, false)], 0),
        make_ipma_entry(4, &[(4, true), (1, false), (5, false), (3, true)], 0),
        make_ipma_entry(5, &[(6, true), (1, false), (2, false), (3, true)], 0),
    ];
    let mut infes = vec![
        make_infe_box(1, "hvc1", 0),
        make_infe_box(2, "Exif", 0),
        make_infe_box(3, "tmap", 0),
        make_infe_box(4, "hvc1", 1),
        make_infe_box(5, "hvc1", 1),
        make_infe_mime_uri(6, "tag:apple.com,2023:photo:metadata:styles"),
    ];
    let mut refs = vec![
        IrefEntry {
            rtype: "cdsc".into(),
            from: 2,
            to: vec![1],
        },
        IrefEntry {
            rtype: "dimg".into(),
            from: 3,
            to: vec![1, 4],
        },
        IrefEntry {
            rtype: "auxl".into(),
            from: 4,
            to: vec![1],
        },
        IrefEntry {
            rtype: "auxl".into(),
            from: 5,
            to: vec![1, 3],
        },
        IrefEntry {
            rtype: "cdsc".into(),
            from: 6,
            to: vec![1],
        },
    ];
    let mut payloads: Vec<(u32, Vec<u8>)> = vec![
        (1, primary_bytes),
        (2, exif_bytes),
        (3, tmap_bytes),
        (4, gain_bytes),
        (5, delta_bytes),
        (6, styles_bytes),
    ];

    if include_hair {
        infes.push(make_infe_box(7, "hvc1", 1));
        let mut h_assocs = vec![(8, true), (1, false), (5, false), (3, true)];
        if irot_turns != 0 {
            h_assocs.push((7, true));
        }
        ipma_entries.push(make_ipma_entry(7, &h_assocs, 0));
        refs.push(IrefEntry {
            rtype: "auxl".into(),
            from: 7,
            to: vec![1, 3],
        });
        payloads.push((7, hair_bytes));
    }

    let mut ipma_pl = vec![0, 0, 0, 0];
    ipma_pl.extend_from_slice(&(ipma_entries.len() as u32).to_be_bytes());
    for e in ipma_entries {
        ipma_pl.extend_from_slice(&e);
    }
    let ipma = make_box(b"ipma", &ipma_pl);
    let iprp = make_box(b"iprp", &[ipco, ipma].concat());
    let iref = make_iref_full_box(0, &refs);
    let iinf = make_iinf_box(0, &infes);

    let build_meta = |base_off: u64| {
        let mut cur = base_off;
        let mut locs = Vec::new();
        for (id, pl) in &payloads {
            locs.push(IlocEntry {
                item_id: *id,
                construction_method: 0,
                data_reference_index: 0,
                extents: vec![(cur, pl.len() as u64)],
            });
            cur += pl.len() as u64;
        }
        let iloc = make_iloc_box(&locs);
        let children = [
            hdlr.clone(),
            pitm.clone(),
            iinf.clone(),
            iref.clone(),
            iprp.clone(),
            iloc,
        ]
        .concat();
        let mut meta_pl = vec![0u8; 4];
        meta_pl.extend_from_slice(&children);
        make_box(b"meta", &meta_pl)
    };

    let meta0 = build_meta(0);
    let base_off = (ftyp.len() + meta0.len() + 8) as u64;
    let meta = build_meta(base_off);
    assert_eq!(meta.len(), meta0.len());

    let mut mdat_pl = Vec::new();
    for (_, pl) in &payloads {
        mdat_pl.extend_from_slice(pl);
    }
    let mdat = make_box(b"mdat", &mdat_pl);

    let mut file = Vec::new();
    file.extend_from_slice(&ftyp);
    file.extend_from_slice(&meta);
    file.extend_from_slice(&mdat);
    file
}

fn make_infe_mime_uri(item_id: u32, uri: &str) -> Vec<u8> {
    let mut pl = Vec::new();
    pl.push(2);
    pl.extend_from_slice(&[0, 0, 0]);
    write_u16be(item_id as u16, &mut pl);
    write_u16be(0, &mut pl);
    pl.extend_from_slice(b"uri ");
    pl.extend_from_slice(b"metadata\0");
    pl.extend_from_slice(uri.as_bytes());
    pl.push(0);
    make_box(b"infe", &pl)
}

fn make_valid_plist(keys: &[&str]) -> Vec<u8> {
    let people: Vec<Value> = keys
        .iter()
        .enumerate()
        .map(|(idx, k)| {
            let offset = (idx as f64) * 0.25;
            json!({
                "faceROI": {"x": 0.1 + offset, "y": 0.1, "width": 0.15, "height": 0.2},
                "faceSkinROI": {"x": 0.11 + offset, "y": 0.11, "width": 0.13, "height": 0.18},
                "instanceROI": {"x": 0.05 + offset, "y": 0.05, "width": 0.3, "height": 0.7},
                "faceLandmarks": [],
                "facePitch": 0.0,
                "faceRoll": 0.0,
                "faceYaw": 0.0,
                "faceROIAndLandmarksROIRelativeScalingROI": {"x": 0, "y": 0, "width": 1, "height": 1},
                "instanceMaskReferenceKey": k,
                "imageStats": {
                    "Mattify": {"SkipPerson": false},
                    "UnderEyeBrighten": {"SkipPerson": false},
                    "SkinSmoothStandalone": {"SkipPerson": false}
                }
            })
        })
        .collect();
    let root = json!({
        "Preset": "Standard",
        "CaptureType": "LF",
        "CaptureMode": "Still",
        "PortType": "PortTypeBack",
        "HardwareModel": "iPhone19,2",
        "TextureStylePeopleDataVersion": 3u64,
        "FilmGrainSeed": 123u64,
        "TextureStylePostProcessedPeopleData": people
    });
    let mut w = BplistWriter::new();
    let top = w.add_json_value(&root).expect("encode plist json");
    w.finish(top)
}

fn call_apply_styles3_ffi(input: &Path, output: &Path, seed: u64) -> Value {
    let cin = CString::new(input.to_string_lossy().as_ref()).unwrap();
    let cout = CString::new(output.to_string_lossy().as_ref()).unwrap();
    let raw = xdremux_apply_styles3(cin.as_ptr(), cout.as_ptr(), seed);
    assert!(!raw.is_null());
    let text = unsafe { CStr::from_ptr(raw) }
        .to_string_lossy()
        .into_owned();
    unsafe { xdremux_free_string(raw) };
    serde_json::from_str(&text).expect("valid apply_styles3 JSON")
}

fn call_convert_pipeline_ffi(input: &Path, output: &Path, cfg: &Value) -> Value {
    let cin = CString::new(input.to_string_lossy().as_ref()).unwrap();
    let cout = CString::new(output.to_string_lossy().as_ref()).unwrap();
    let ccfg = CString::new(cfg.to_string()).unwrap();
    let raw = xdremux_convert_pipeline(cin.as_ptr(), cout.as_ptr(), ccfg.as_ptr(), 0);
    assert!(!raw.is_null());
    let text = unsafe { CStr::from_ptr(raw) }
        .to_string_lossy()
        .into_owned();
    unsafe { xdremux_free_string(raw) };
    serde_json::from_str(&text).expect("valid convert_pipeline JSON")
}

fn peak_children_rss_kb() -> u64 {
    unsafe {
        let mut usage: libc::rusage = std::mem::zeroed();
        if libc::getrusage(libc::RUSAGE_CHILDREN, &mut usage) == 0 {
            #[cfg(target_os = "macos")]
            return (usage.ru_maxrss as u64) / 1024;
            #[cfg(not(target_os = "macos"))]
            return usage.ru_maxrss as u64;
        }
    }
    0
}

// ===========================================================================
// Offline / Hermetic Suite (always runs)
// ===========================================================================

#[test]
fn hungarian_matching_swapped_and_drops_background_instances() {
    let overlaps = vec![
        vec![0.005, 0.82, 0.01], // face 0 best matches instance 1 (swapped order)
        vec![0.71, 0.01, 0.004], // face 1 matches instance 0; instance 2 is bg noise
    ];
    let matched = match_faces_to_instances(&overlaps, 0.02).expect("hungarian ok");
    assert_eq!(matched, vec![Some(1), Some(0)]);

    // Background-only instance below threshold with 1 face must remain unmatched.
    let bg_only = vec![vec![0.019]];
    assert_eq!(
        match_faces_to_instances(&bg_only, 0.02).unwrap(),
        vec![None]
    );
}

#[test]
fn orientation_roundtrip_all_exif_values() {
    let w = 4u32;
    let h = 3u32;
    let src: Vec<u8> = (0..(w * h) as u8).collect();
    for orient in 1u16..=8 {
        let (st, sw, sh) = transform_l8_upright_to_storage(&src, w, h, orient).unwrap();
        assert_eq!(st.len(), (sw * sh) as usize);
        let nonzero_in: u64 = src.iter().map(|&b| b as u64).sum();
        let nonzero_st: u64 = st.iter().map(|&b| b as u64).sum();
        assert_eq!(nonzero_in, nonzero_st, "orient={orient} lost mass");

        let (sx, sy) = norm_point_upright_to_storage(0.25, 0.75, orient);
        assert!(
            (0.0..=1.0).contains(&sx) && (0.0..=1.0).contains(&sy),
            "orient={orient} out of [0,1]: ({sx},{sy})"
        );
    }
    // Check 90 deg dimension swap on orient 5..8
    let (_, sw6, sh6) = transform_l8_upright_to_storage(&src, w, h, 6).unwrap();
    assert_eq!((sw6, sh6), (h, w));
    let (_, sw8, sh8) = transform_l8_upright_to_storage(&src, w, h, 8).unwrap();
    assert_eq!((sw8, sh8), (h, w));
}

#[test]
fn assembly_happy_path_and_semantichairmatte_reuse_and_invariant_bytes() {
    let src_with_hair = make_synthetic_styles2_heif(4032, 3024, 0, true);
    let parts: Vec<TextureMaskCarrier> = NATIVE_PART_ROLES
        .iter()
        .map(|(_, uri)| make_synthetic_carrier_heic(1024, 768, uri, None))
        .collect();
    let insts = vec![make_synthetic_carrier_heic(
        1024,
        768,
        PERSON_INSTANCES_URI,
        Some("DerivedVisionInstance1"),
    )];
    let plist = make_valid_plist(&["DerivedVisionInstance1"]);

    let assembled =
        assemble_texture_styles_heif(&src_with_hair, &plist, &parts, &insts).expect("assemble ok");
    verify_assembled_texture_heif(
        &src_with_hair,
        &assembled,
        1,
        &["DerivedVisionInstance1".to_string()],
        false,
    )
    .expect("structural invariance + semantichairmatte reuse verified");

    // Verify existing semantichairmatte was NOT duplicated (still item 7) and non-Exif items match byte-for-byte.
    let src_meta = isobmff::parse_source_meta(&src_with_hair).unwrap();
    let out_meta = isobmff::parse_source_meta(&assembled).unwrap();
    for id in [1u32, 3, 4, 5, 6, 7] {
        assert_eq!(
            read_item_payload_test(&src_with_hair, &src_meta, id).unwrap(),
            read_item_payload_test(&assembled, &out_meta, id).unwrap(),
            "source item {id} must be byte-for-byte unchanged"
        );
    }

    // Verify MakerNote 0x0019 |= 0x0020_2000 while keeping tag 84 intact.
    let out_exif = read_item_payload_test(&assembled, &out_meta, 2).unwrap();
    assert!(
        styles_scaffold::read_tag84_from_exif(&out_exif)
            .unwrap()
            .is_some(),
        "MakerNote tag 84 must remain intact"
    );
    assert!(
        patch_apple_exif_processing_flags(&out_exif, APPLE_IMAGE_PROCESSING_FLAG_TEXTURE)
            .unwrap()
            .is_none(),
        "0x0019 bit 0x0020_2000 should already be set after assembly"
    );

    // Also test source WITHOUT pre-existing semantichairmatte adds one cleanly.
    let src_no_hair = make_synthetic_styles2_heif(4032, 3024, 0, false);
    let assembled_nh = assemble_texture_styles_heif(&src_no_hair, &plist, &parts, &insts)
        .expect("assemble no hair");
    verify_assembled_texture_heif(
        &src_no_hair,
        &assembled_nh,
        1,
        &["DerivedVisionInstance1".to_string()],
        false,
    )
    .expect("fresh semantichairmatte addition verified");
}

#[test]
fn assembly_negative_cases_reject_cleanly() {
    let src = make_synthetic_styles2_heif(4032, 3024, 0, true);
    let parts: Vec<TextureMaskCarrier> = NATIVE_PART_ROLES
        .iter()
        .map(|(_, uri)| make_synthetic_carrier_heic(1024, 768, uri, None))
        .collect();

    // 1) Duplicate instance keys
    let dup_plist = make_valid_plist(&["DerivedVisionInstance1", "DerivedVisionInstance1"]);
    let dup_insts = vec![
        make_synthetic_carrier_heic(
            1024,
            768,
            PERSON_INSTANCES_URI,
            Some("DerivedVisionInstance1"),
        ),
        make_synthetic_carrier_heic(
            1024,
            768,
            PERSON_INSTANCES_URI,
            Some("DerivedVisionInstance1"),
        ),
    ];
    let e = assemble_texture_styles_heif(&src, &dup_plist, &parts, &dup_insts).unwrap_err();
    assert!(
        e.contains("duplicate"),
        "expected duplicate error, got: {e}"
    );

    // 2) Person references missing instance matte
    let p_one = make_valid_plist(&["DerivedVisionInstance1"]);
    let e = assemble_texture_styles_heif(&src, &p_one, &parts, &[]).unwrap_err();
    assert!(
        e.contains("people") || e.contains("missing"),
        "expected missing matte error, got: {e}"
    );

    // 3) Key mismatch between plist and instance carrier
    let wrong_inst = vec![make_synthetic_carrier_heic(
        1024,
        768,
        PERSON_INSTANCES_URI,
        Some("DerivedVisionInstance9"),
    )];
    let e = assemble_texture_styles_heif(&src, &p_one, &parts, &wrong_inst).unwrap_err();
    assert!(e.contains("missing from masks"), "got: {e}");

    // 4) Wrong matte orientation (source primary 4032x3024 vs vertical 768x1024 matte)
    let bad_orient_parts: Vec<TextureMaskCarrier> = NATIVE_PART_ROLES
        .iter()
        .map(|(_, uri)| make_synthetic_carrier_heic(768, 1024, uri, None))
        .collect();
    let insts_ok = vec![make_synthetic_carrier_heic(
        1024,
        768,
        PERSON_INSTANCES_URI,
        Some("DerivedVisionInstance1"),
    )];
    let e = assemble_texture_styles_heif(&src, &p_one, &bad_orient_parts, &insts_ok).unwrap_err();
    assert!(e.contains("orientation mismatch"), "got: {e}");

    // 5) Missing required statistics / Tuning fields in plist
    let mut w = BplistWriter::new();
    let bad_stats = json!({
        "Preset": "Standard",
        "CaptureType": "LF",
        "CaptureMode": "Still",
        "PortType": "PortTypeBack",
        "HardwareModel": "iPhone19,2",
        "TextureStylePeopleDataVersion": 3u64,
        "FilmGrainSeed": 1u64,
        "TextureStylePostProcessedPeopleData": [{
            "faceROI": {"x": 0.1, "y": 0.1, "width": 0.2, "height": 0.2},
            "faceSkinROI": {"x": 0.1, "y": 0.1, "width": 0.2, "height": 0.2},
            "instanceROI": {"x": 0.0, "y": 0.0, "width": 1.0, "height": 1.0},
            "instanceMaskReferenceKey": "DerivedVisionInstance1",
            "imageStats": {}
        }]
    });
    let top = w.add_json_value(&bad_stats).unwrap();
    let bad_plist = w.finish(top);
    let e = validate_texture_plist_contract(&bad_plist).unwrap_err();
    assert!(e.contains("Mattify"), "got: {e}");

    // 6) Duplicate PS3 refusal (already carries texture_styles)
    let assembled = assemble_texture_styles_heif(&src, &p_one, &parts, &insts_ok).unwrap();
    assert!(has_texture_style_metadata(&assembled));
    let e = apply_styles3_texture_with_contour(&assembled, 1, None, TextureInferenceMode::Standard)
        .unwrap_err();
    assert!(
        e.contains("already carries Photographic Styles 3"),
        "got: {e}"
    );
}

#[test]
fn atomic_failure_rollback_preserves_preexisting_target_bytes() {
    // Trigger subprocess failure check when invoked specifically for adapter-missing test.
    if std::env::var_os("XDREMUX_TEST_FAIL_ADAPTER_SUBPROC").is_some() {
        let src = make_synthetic_styles2_heif(640, 480, 0, false);
        let dir = TempDir::new("subproc_fail");
        let in_path = dir.path().join("in_s2.heic");
        let out_path = dir.path().join("target.heic");
        let sentinel = b"PREEXISTING_OUTPUT_SENTINEL_BYTES_0123456789";
        std::fs::write(&in_path, &src).unwrap();
        std::fs::write(&out_path, sentinel).unwrap();

        let rep = call_apply_styles3_ffi(&in_path, &out_path, 7);
        assert_eq!(rep["success"], json!(false));
        assert_eq!(rep["stage"], json!("styles3"));
        let msg = rep["errorMessage"].as_str().unwrap_or("");
        assert!(!msg.is_empty());
        assert_eq!(
            std::fs::read(&out_path).unwrap(),
            sentinel,
            "adapter failure must NOT overwrite pre-existing output with placeholders!"
        );
        return;
    }

    let dir = TempDir::new("rollback");
    let target = dir.path().join("existing.heic");
    let sentinel = b"KEEP_PREEXISTING_GOOD_HEIC_BYTES_ABCDEF";
    std::fs::write(&target, sentinel).unwrap();

    // 1) Corrupt input via xdremux_apply_styles3 leaves target untouched.
    let corrupt_in = dir.path().join("corrupt.heic");
    std::fs::write(&corrupt_in, b"NOT_A_VALID_HEIC_AT_ALL").unwrap();
    let rep = call_apply_styles3_ffi(&corrupt_in, &target, 42);
    assert_eq!(rep["success"], json!(false));
    assert_eq!(rep["stage"], json!("styles3"));
    assert_eq!(std::fs::read(&target).unwrap(), sentinel);

    // 2) Pipeline with styles3=true on corrupt/missing input preserves pre-existing target.
    let cfg_s3 = json!({
        "outputMode": "apple",
        "oppoCompatibility": "off",
        "oppoCameraTail": "automatic",
        "applePhotographicStyles": true,
        "applePhotographicStyles3": true,
        "applePortrait": false
    });
    let pipe_rep = call_convert_pipeline_ffi(&corrupt_in, &target, &cfg_s3);
    assert_eq!(pipe_rep["success"], json!(false));
    assert_eq!(std::fs::read(&target).unwrap(), sentinel);

    // 3) Pipeline with styles3=false NEVER enters texture inference & keeps output untouched on bad input.
    let cfg_s2 = json!({
        "outputMode": "apple",
        "oppoCompatibility": "off",
        "oppoCameraTail": "automatic",
        "applePhotographicStyles": true,
        "applePhotographicStyles3": false,
        "applePortrait": false
    });
    let s2_rep = call_convert_pipeline_ffi(&corrupt_in, &target, &cfg_s2);
    assert_eq!(s2_rep["success"], json!(false));
    assert!(s2_rep["styles3Inference"].is_null());
    assert_eq!(std::fs::read(&target).unwrap(), sentinel);

    // Verify no leftover temp files remain next to target.
    let entries: Vec<String> = std::fs::read_dir(dir.path())
        .unwrap()
        .filter_map(|e| e.ok())
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .collect();
    assert!(
        !entries
            .iter()
            .any(|n| n.contains(".tmp") || n.starts_with('.')),
        "unexpected leftover scratch files: {entries:?}"
    );

    // 4) On supported macOS 27+ arm64, verify failing native adapter never silently
    // degrades to 12 black placeholder mattes and preserves target.
    if native_texture_os_supported() {
        let exe = std::env::current_exe().unwrap();
        let status = Command::new(exe)
            .arg("--exact")
            .arg("atomic_failure_rollback_preserves_preexisting_target_bytes")
            .arg("--nocapture")
            .env("XDREMUX_TEST_FAIL_ADAPTER_SUBPROC", "1")
            .env(
                "XDREMUX_TEXTURE_ADAPTER",
                "/nonexistent/xdremux-missing-adapter",
            )
            .status()
            .expect("spawn subprocess failure rollback check");
        assert!(
            status.success(),
            "native adapter rollback subprocess check failed"
        );
    }
}

#[test]
fn non_apple_pipeline_styles3_refuses_not_to_invoke_texture_and_standard_payload_is_valid() {
    let src = make_synthetic_styles2_heif(640, 480, 0, false);
    let std_res =
        apply_styles3_texture_with_contour(&src, 99, None, TextureInferenceMode::Standard)
            .expect("explicit Standard fallback succeeds structurally");
    assert!(!std_res.used_native_inference);
    assert_eq!(std_res.people_count, 0);
    assert!(std_res.instance_keys.is_empty());
    assert!(std_res.timings.is_none());
    assert!(has_texture_style_metadata(&std_res.bytes));
    let meta = isobmff::parse_source_meta(&std_res.bytes).unwrap();
    for &(_, uri) in NATIVE_PART_ROLES {
        if uri == HAIR_MATTE_URI {
            continue;
        }
        assert!(
            std_res
                .bytes
                .windows(uri.len())
                .any(|w| w == uri.as_bytes()),
            "Standard fallback missing {uri}"
        );
    }
    assert!(
        !std_res
            .bytes
            .windows(PERSON_INSTANCES_URI.len())
            .any(|w| w == PERSON_INSTANCES_URI.as_bytes()),
        "Standard fallback must not invent instance mattes"
    );
    let ts_id = meta
        .items
        .iter()
        .find(|i| {
            i.itype == "uri "
                && i.raw_infe
                    .windows(TEXTURE_STYLES_URI.len())
                    .any(|w| w == TEXTURE_STYLES_URI.as_bytes())
        })
        .map(|i| i.item_id)
        .expect("texture_styles item present");
    let ts_payload = read_item_payload_test(&std_res.bytes, &meta, ts_id).unwrap();
    let (cnt, keys) = validate_texture_plist_contract(&ts_payload).unwrap();
    assert_eq!((cnt, keys), (0, vec![]));

    let p = texture_info_payload(99);
    let (cnt, keys) = validate_texture_plist_contract(&p).unwrap();
    assert_eq!((cnt, keys), (0, vec![]));
}

fn call_attach_style_layers_ffi(input: &Path, output: &Path, seed: u64, flags: u32) -> Value {
    let cin = CString::new(input.to_string_lossy().as_ref()).unwrap();
    let cout = CString::new(output.to_string_lossy().as_ref()).unwrap();
    let raw = xdremux_attach_style_layers(cin.as_ptr(), cout.as_ptr(), seed, flags);
    assert!(!raw.is_null());
    let text = unsafe { CStr::from_ptr(raw) }
        .to_string_lossy()
        .into_owned();
    unsafe { xdremux_free_string(raw) };
    serde_json::from_str(&text).expect("valid attach_style_layers JSON")
}

fn write_tiny_uhdr_jpeg(path: &Path) {
    let primary_rgb = vec![96u8; 640 * 520 * 3];
    let gain_luma = vec![128u8; 160 * 130];
    let primary = encode_jpeg(640, 520, 3, &primary_rgb).expect("encode tiny primary JPEG");
    let gain = encode_jpeg(160, 130, 1, &gain_luma).expect("encode tiny gain JPEG");
    let bare_tiff = build_exif_tiff_with_makernote(None)[10..].to_vec();
    let meta = IsoMeta {
        gain_map_min: vec![0.0],
        gain_map_max: vec![1.25],
        gamma: vec![1.0],
        offset_sdr: vec![0.015625],
        offset_hdr: vec![0.015625],
        hdr_capacity_min: 0.0,
        hdr_capacity_max: 1.25,
        base_rendition_is_hdr: false,
        scale: 4.0,
        channel_count: 1,
        use_base_color_space: true,
    };
    let export = assemble_hdr_jpeg(
        &primary,
        &gain,
        &meta,
        StaticJpegMetadata {
            exif_tiff: Some(&bare_tiff),
            icc_profile: None,
            xmp_packet: None,
        },
    )
    .expect("assemble tiny UHDR JPEG");
    std::fs::write(path, &export.bytes).unwrap();
}

fn build_real_hdr_and_styles2_fixtures(dir: &Path) -> (PathBuf, PathBuf) {
    let src_jpg = dir.join("src.jpg");
    write_tiny_uhdr_jpeg(&src_jpg);

    let plain_iso = dir.join("plain_iso.heic");
    let cfg_plain = json!({
        "outputMode": "apple",
        "oppoCompatibility": "off",
        "oppoCameraTail": "automatic",
        "applePhotographicStyles": false,
        "applePhotographicStyles3": false,
        "applePortrait": false
    });
    let rp = call_convert_pipeline_ffi(&src_jpg, &plain_iso, &cfg_plain);
    assert_eq!(rp["success"], json!(true), "plain ISO convert failed: {rp}");

    let styles2_iso = dir.join("styles2_iso.heic");
    let cfg_s2 = json!({
        "outputMode": "apple",
        "oppoCompatibility": "off",
        "oppoCameraTail": "automatic",
        "applePhotographicStyles": true,
        "applePhotographicStyles3": false,
        "applePortrait": false
    });
    let rs2 = call_convert_pipeline_ffi(&src_jpg, &styles2_iso, &cfg_s2);
    assert_eq!(
        rs2["success"],
        json!(true),
        "Styles 2 convert failed: {rs2}"
    );

    (plain_iso, styles2_iso)
}

fn inject_rfdatab_mime_item(heic: &[u8], rf_payload: &[u8]) -> Vec<u8> {
    let mut patched =
        inject_uri_metadata_item(heic, "RfDataB", rf_payload).expect("inject RfDataB carrier slot");
    let from = b"uri metadata\0RfDataB\0";
    let to = b"mimeRfDataB\0raw/dat\0\0";
    assert_eq!(from.len(), to.len());
    let pos = patched
        .windows(from.len())
        .position(|w| w == from)
        .expect("find injected RfDataB infe entry");
    patched[pos..pos + from.len()].copy_from_slice(to);
    patched
}

fn write_mock_adapter(
    script_path: &Path,
    carrier64_path: &Path,
    contour_carrier_path: Option<&Path>,
    started_marker: Option<&Path>,
    allow_finish_marker: Option<&Path>,
    readback_mode_path: Option<&Path>,
) {
    let contour_s = contour_carrier_path
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|| carrier64_path.to_string_lossy().into_owned());
    let started_s = started_marker
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_default();
    let allow_s = allow_finish_marker
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_default();
    let rb_mode_s = readback_mode_path
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_default();
    let script = format!(
        r#"#!/usr/bin/env python3
import hashlib, json, os, shutil, sys, time

ROLES = [
    "semanticskinmattev2",
    "semantichairmatte",
    "semanticteethmattev2",
    "semanticglassesmattev2",
    "semanticpersonmatte",
    "semanticfaceskinmatte",
    "semanticnonfaceskinmatte",
    "semanticnosematte",
    "semanticlipsmatte",
    "semanticeyebrowsmatte",
    "semantichandsmatte",
    "semanticearsmatte",
    "semantictattoomatte",
]

req = json.loads(sys.stdin.readline())
op = req.get("operation")
out = req.get("output_path", "")
if op == "probe":
    print(json.dumps({{"ok": True}}))
elif op == "texture-prepare":
    os.makedirs(out, exist_ok=True)
    with open(os.path.join(out, "working.png"), "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n")
    with open(os.path.join(out, "input.json"), "w") as f:
        json.dump({{
            "source_unchanged": True,
            "source_orientation": 1,
            "working_width": 64,
            "working_height": 64,
        }}, f)
    print(json.dumps({{"ok": True}}))
elif op == "texture-infer":
    started = {started_s:?}
    allow = {allow_s:?}
    if started:
        with open(started, "w") as f:
            f.write("inferring")
    if allow and not os.path.exists(allow):
        time.sleep(20)
    os.makedirs(out, exist_ok=True)
    resources = []
    l8 = b"\x00" * (64 * 64)
    sha = hashlib.sha256(l8).hexdigest()
    for role in ROLES:
        with open(os.path.join(out, f"{{role}}.l8"), "wb") as f:
            f.write(l8)
        shutil.copyfile({carrier64_s:?}, os.path.join(out, f"codec-{{role}}.heic"))
        resources.append({{"role": role, "sha256": sha}})
    with open(os.path.join(out, "carrier-production.json"), "w") as f:
        json.dump({{
            "stage": "finished",
            "people": [],
            "instance_resources": [],
            "resources": resources,
        }}, f)
    print(json.dumps({{"ok": True}}))
elif op == "texture-encode-l8":
    tex = req.get("texture") or {{}}
    w = tex.get("width", 64)
    src_heic = {contour_s:?} if w == 1024 else {carrier64_s:?}
    shutil.copyfile(src_heic, out)
    print(json.dumps({{"ok": True}}))
elif op == "texture-readback":
    mode_file = {rb_mode_s:?}
    mode = open(mode_file).read().strip() if mode_file and os.path.exists(mode_file) else "zero"
    if mode == "missing":
        people = [{{"instanceMaskReferenceKey": "DerivedVisionInstance1"}}]
    elif mode == "mismatch":
        people = [{{
            "instanceMaskReferenceKey": "DerivedVisionInstance1",
            "imageStats": {{
                "Mattify": {{"SkipPerson": True}},
                "UnderEyeBrighten": {{"SkipPerson": False}},
                "SkinSmoothStandalone": {{"SkipPerson": False}},
            }},
        }}]
    elif mode == "ok":
        people = [{{
            "instanceMaskReferenceKey": "DerivedVisionInstance1",
            "imageStats": {{
                "Mattify": {{"SkipPerson": False}},
                "UnderEyeBrighten": {{"SkipPerson": False}},
                "SkinSmoothStandalone": {{"SkipPerson": False}},
            }},
        }}]
    else:
        people = []
    with open(out, "w") as f:
        json.dump({{
            "load": True,
            "asset_loaded": 1,
            "texture_properties_present": 1,
            "texture_person_count": len(people),
            "native_person_data_readback": people,
        }}, f)
    print(json.dumps({{"ok": True}}))
else:
    print(json.dumps({{"ok": False, "error": f"unknown op {{op}}"}}))
    sys.exit(1)
"#,
        carrier64_s = carrier64_path.to_string_lossy(),
    );
    std::fs::write(script_path, script).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mut perms = std::fs::metadata(script_path).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(script_path, perms).unwrap();
    }
}

#[test]
fn apply_styles3_and_attach_refuse_unstyled_and_tag0_without_clobbering() {
    let dir = TempDir::new("entry_validation");
    let (plain_iso, styles2_iso) = build_real_hdr_and_styles2_fixtures(dir.path());
    let sentinel = b"KEEP";

    // 1) Plain ISO HDR (missing base Styles 2) must fail BEFORE inference/write.
    let plain_out_keep = dir.path().join("plain_keep.heic");
    std::fs::write(&plain_out_keep, sentinel).unwrap();
    let r_plain = call_apply_styles3_ffi(&plain_iso, &plain_out_keep, 1);
    assert_eq!(r_plain["success"], json!(false), "{r_plain}");
    assert!(
        r_plain["errorMessage"]
            .as_str()
            .unwrap_or("")
            .contains("missing base Photographic Styles"),
        "{r_plain}"
    );
    assert_eq!(std::fs::read(&plain_out_keep).unwrap(), sentinel);

    let plain_out_absent = dir.path().join("plain_absent.heic");
    let r_plain_absent = call_apply_styles3_ffi(&plain_iso, &plain_out_absent, 1);
    assert_eq!(r_plain_absent["success"], json!(false));
    assert!(!plain_out_absent.exists());

    // 2) Broken linearthumbnail type (`notype`) must fail Styles 2 strict precheck.
    let mut s2_bytes = std::fs::read(&styles2_iso).unwrap();
    let lt_needle = b"tag:apple.com,2023:photo:aux:linearthumbnail";
    let lt_pos = s2_bytes
        .windows(lt_needle.len())
        .position(|w| w == lt_needle)
        .expect("linearthumbnail URN in Styles 2 fixture");
    let mut notype_bytes = s2_bytes.clone();
    notype_bytes[lt_pos + lt_needle.len() - 1] = b'X';
    let notype_in = dir.path().join("notype.heic");
    std::fs::write(&notype_in, &notype_bytes).unwrap();
    let notype_out = dir.path().join("notype_out.heic");
    std::fs::write(&notype_out, sentinel).unwrap();
    let r_notype = call_apply_styles3_ffi(&notype_in, &notype_out, 1);
    assert_eq!(r_notype["success"], json!(false), "{r_notype}");
    assert_eq!(std::fs::read(&notype_out).unwrap(), sentinel);

    // 3) Tag 84 key "0" = 0 (`tag0`) must be rejected by BOTH xdremux_apply_styles3
    //    and xdremux_attach_style_layers(..., flags=7) before inference/write.
    let meta = isobmff::parse_source_meta(&s2_bytes).unwrap();
    let exif_id = meta
        .items
        .iter()
        .find(|i| i.itype == "Exif")
        .map(|i| i.item_id)
        .unwrap();
    let mut w84 = BplistWriter::new();
    let root84 = w84
        .add_json_value(&json!({
            "0": 0u64,
            "1": 0u64,
            "2": 0u64,
            "3": 1u64,
            "4": 1u64,
            "5": 1u64,
            "6": 4u64,
            "7": 0u64,
        }))
        .unwrap();
    let bad84 = w84.finish(root84);
    let mut uuid_buf = [0u8; 37];
    uuid_buf[..36].copy_from_slice(b"11111111-2222-4333-8444-555555555555");
    // Rebuild MakerNote keeping tag 84 with key "0" = 0.
    let mut mn = Vec::from(b"Apple iOS\0\0\x01MM".as_slice());
    mn.extend_from_slice(&2u16.to_be_bytes());
    let val84_off = 14u32 + 2 + 2 * 12 + 4;
    let uuid_off = val84_off + bad84.len() as u32;
    // Tag 43 (UUID) first, then Tag 84
    mn.extend_from_slice(&43u16.to_be_bytes());
    mn.extend_from_slice(&2u16.to_be_bytes());
    mn.extend_from_slice(&37u32.to_be_bytes());
    mn.extend_from_slice(&uuid_off.to_be_bytes());
    mn.extend_from_slice(&84u16.to_be_bytes());
    mn.extend_from_slice(&7u16.to_be_bytes());
    mn.extend_from_slice(&(bad84.len() as u32).to_be_bytes());
    mn.extend_from_slice(&val84_off.to_be_bytes());
    mn.extend_from_slice(&0u32.to_be_bytes());
    mn.extend_from_slice(&bad84);
    mn.extend_from_slice(&uuid_buf);
    let bad_exif = build_exif_tiff_with_makernote(Some(&mn));
    isobmff_write::replace_item_payload(&mut s2_bytes, exif_id, None, &bad_exif).unwrap();

    let tag0_in = dir.path().join("tag0.heic");
    std::fs::write(&tag0_in, &s2_bytes).unwrap();
    let tag0_apply_out = dir.path().join("tag0_apply_out.heic");
    std::fs::write(&tag0_apply_out, sentinel).unwrap();
    let r_tag0_apply = call_apply_styles3_ffi(&tag0_in, &tag0_apply_out, 1);
    assert_eq!(r_tag0_apply["success"], json!(false), "{r_tag0_apply}");
    assert_eq!(std::fs::read(&tag0_apply_out).unwrap(), sentinel);

    let tag0_attach_out = dir.path().join("tag0_attach_out.heic");
    std::fs::write(&tag0_attach_out, sentinel).unwrap();
    let r_tag0_attach = call_attach_style_layers_ffi(&tag0_in, &tag0_attach_out, 1, 7);
    assert_eq!(r_tag0_attach["status"], json!("error"), "{r_tag0_attach}");
    assert_eq!(
        r_tag0_attach["stage"],
        json!("styles2-precheck"),
        "{r_tag0_attach}"
    );
    assert_eq!(std::fs::read(&tag0_attach_out).unwrap(), sentinel);
}

#[test]
fn attach_style_layers_preserves_huawei_rfdatab_contour_and_reports_source() {
    if std::env::var_os("XDREMUX_TEST_HUAWEI_NATIVE_SUBPROC").is_some() {
        let dir = TempDir::new("hw_native_sub");
        let (_, styles2_iso) = build_real_hdr_and_styles2_fixtures(dir.path());
        let s2_bytes = std::fs::read(&styles2_iso).unwrap();
        let mut rf = vec![0u8; 64 + 1024 * 768];
        rf[2..4].copy_from_slice(&0x2200u16.to_le_bytes());
        rf[24..26].copy_from_slice(&4096u16.to_le_bytes());
        rf[26..28].copy_from_slice(&3072u16.to_le_bytes());
        for y in 150..550 {
            for x in 200..400 {
                rf[64 + y * 1024 + x] = 255;
            }
        }
        let with_rf = inject_rfdatab_mime_item(&s2_bytes, &rf);
        let with_rf_path = dir.path().join("with_rf.heic");
        std::fs::write(&with_rf_path, &with_rf).unwrap();
        let out_path = dir.path().join("attached_native.heic");
        let rep = call_attach_style_layers_ffi(&with_rf_path, &out_path, 42, 7);
        assert_eq!(rep["status"], json!("attached"), "{rep}");
        assert_eq!(rep["personMatteSource"], json!("huawei-contour"), "{rep}");
        assert!(
            rep["added"]
                .as_array()
                .unwrap()
                .iter()
                .any(|v| v == "mattes-person"),
            "{rep}"
        );
        let out_bytes = std::fs::read(&out_path).unwrap();
        let meta = isobmff::parse_source_meta(&out_bytes).unwrap();
        let person_item = meta
            .ipma_entries
            .iter()
            .find(|e| {
                e.associations.iter().any(|(idx, _)| {
                    meta.props.iter().any(|p| {
                        p.index == *idx
                            && p.raw
                                .windows(b"semanticpersonmatte".len())
                                .any(|w| w == b"semanticpersonmatte")
                    })
                })
            })
            .expect("semanticpersonmatte present");
        let nose_item = meta
            .ipma_entries
            .iter()
            .find(|e| {
                e.associations.iter().any(|(idx, _)| {
                    meta.props.iter().any(|p| {
                        p.index == *idx
                            && p.raw
                                .windows(b"semanticnosematte".len())
                                .any(|w| w == b"semanticnosematte")
                    })
                })
            })
            .expect("semanticnosematte present");
        let person_payload =
            read_item_payload_test(&out_bytes, &meta, person_item.item_id).unwrap();
        let nose_payload = read_item_payload_test(&out_bytes, &meta, nose_item.item_id).unwrap();
        assert_ne!(
            person_payload, nose_payload,
            "Native path must preserve Huawei RfDataB contour carrier on semanticpersonmatte"
        );
        return;
    }

    // 1) Offline Standard contour path + provenance check.
    let dir = TempDir::new("hw_std_contour");
    let (_, styles2_iso) = build_real_hdr_and_styles2_fixtures(dir.path());
    let s2_bytes = std::fs::read(&styles2_iso).unwrap();
    let mut rf = vec![0u8; 64 + 1024 * 768];
    rf[2..4].copy_from_slice(&0x2200u16.to_le_bytes());
    rf[24..26].copy_from_slice(&4096u16.to_le_bytes());
    rf[26..28].copy_from_slice(&3072u16.to_le_bytes());
    for y in 150..550 {
        for x in 200..400 {
            rf[64 + y * 1024 + x] = 255;
        }
    }
    let with_rf = inject_rfdatab_mime_item(&s2_bytes, &rf);
    let contour = (rf[64..].to_vec(), 1024u32, 768u32);
    let res_std = apply_styles3_texture_with_contour(
        &with_rf,
        42,
        Some(&contour),
        TextureInferenceMode::Standard,
    )
    .expect("Standard contour apply");
    assert!(res_std.used_huawei_contour);
    let res_none =
        apply_styles3_texture_with_contour(&with_rf, 42, None, TextureInferenceMode::Standard)
            .expect("Standard no-contour apply");
    assert!(!res_none.used_huawei_contour);
    let meta = isobmff::parse_source_meta(&res_std.bytes).unwrap();
    let item_for = |urn: &[u8]| {
        meta.ipma_entries
            .iter()
            .find(|e| {
                e.associations.iter().any(|(idx, _)| {
                    meta.props
                        .iter()
                        .any(|p| p.index == *idx && p.raw.windows(urn.len()).any(|w| w == urn))
                })
            })
            .unwrap()
            .item_id
    };
    let p_bytes =
        read_item_payload_test(&res_std.bytes, &meta, item_for(b"semanticpersonmatte")).unwrap();
    let n_bytes =
        read_item_payload_test(&res_std.bytes, &meta, item_for(b"semanticnosematte")).unwrap();
    assert_ne!(p_bytes, n_bytes);

    // 2) On macOS 27+ Apple Silicon, verify Native attach branch ALSO preserves
    //    Huawei contour onto semanticpersonmatte via mock adapter subprocess.
    if native_texture_os_supported() {
        let c64 = make_synthetic_carrier_heic(64, 64, NATIVE_SKIN_CARRIER_URI, None).codec_heic;
        let carrier64_path = dir.path().join("carrier64.heic");
        std::fs::write(&carrier64_path, &c64).unwrap();

        let mut c_contour =
            make_synthetic_carrier_heic(1024, 768, NATIVE_SKIN_CARRIER_URI, None).codec_heic;
        // Differentiate contour carrier primary/aux stream bytes cleanly without breaking ISO boxes.
        let pos = c_contour
            .windows(3)
            .position(|w| w == [0xCC, 0xDD, 0xEE])
            .expect("aux marker in synthetic carrier");
        c_contour[pos..pos + 3].copy_from_slice(&[0x11, 0x22, 0x33]);
        let contour_carrier_path = dir.path().join("contour1024.heic");
        std::fs::write(&contour_carrier_path, &c_contour).unwrap();

        let mock_adapter = dir.path().join("mock_adapter.py");
        write_mock_adapter(
            &mock_adapter,
            &carrier64_path,
            Some(&contour_carrier_path),
            None,
            None,
            None,
        );

        let exe = std::env::current_exe().unwrap();
        let status = Command::new(exe)
            .arg("--exact")
            .arg("attach_style_layers_preserves_huawei_rfdatab_contour_and_reports_source")
            .arg("--nocapture")
            .env("XDREMUX_TEST_HUAWEI_NATIVE_SUBPROC", "1")
            .env("XDREMUX_TEXTURE_ADAPTER", &mock_adapter)
            .status()
            .expect("spawn Huawei native contour check");
        assert!(
            status.success(),
            "Huawei native contour subprocess check failed"
        );
    }
}

#[test]
fn verify_heif_native_readback_rejects_missing_or_mismatched_image_stats() {
    if std::env::var_os("XDREMUX_TEST_STATS_SUBPROC").is_some() {
        if !native_texture_os_supported() {
            return;
        }
        let dir = TempDir::new("stats_sub");
        let mode_path = PathBuf::from(std::env::var_os("XDREMUX_TEST_STATS_MODE_FILE").unwrap());
        let src = make_synthetic_styles2_heif(640, 480, 0, false);
        let parts: Vec<TextureMaskCarrier> = NATIVE_PART_ROLES
            .iter()
            .map(|(_, uri)| make_synthetic_carrier_heic(64, 64, uri, None))
            .collect();
        let insts = vec![make_synthetic_carrier_heic(
            64,
            64,
            PERSON_INSTANCES_URI,
            Some("DerivedVisionInstance1"),
        )];
        let plist = make_valid_plist(&["DerivedVisionInstance1"]);
        let assembled = assemble_texture_styles_heif(&src, &plist, &parts, &insts).unwrap();
        let keys = vec!["DerivedVisionInstance1".to_string()];

        std::fs::write(&mode_path, b"missing").unwrap();
        let err_missing = verify_heif_with_native_readback(&assembled, 1, &keys).unwrap_err();
        assert!(err_missing.contains("missing imageStats"), "{err_missing}");

        std::fs::write(&mode_path, b"mismatch").unwrap();
        let err_mismatch = verify_heif_with_native_readback(&assembled, 1, &keys).unwrap_err();
        assert!(
            err_mismatch.contains("imageStats.Mattify mismatch"),
            "{err_mismatch}"
        );

        std::fs::write(&mode_path, b"ok").unwrap();
        verify_heif_with_native_readback(&assembled, 1, &keys).expect("matching imageStats passes");
        let _ = dir;
        return;
    }

    if !native_texture_os_supported() {
        return;
    }
    let dir = TempDir::new("stats_parent");
    let c64 = make_synthetic_carrier_heic(64, 64, NATIVE_SKIN_CARRIER_URI, None).codec_heic;
    let carrier64_path = dir.path().join("carrier64.heic");
    std::fs::write(&carrier64_path, &c64).unwrap();
    let mode_path = dir.path().join("rb_mode.txt");
    let mock_adapter = dir.path().join("mock_adapter.py");
    write_mock_adapter(
        &mock_adapter,
        &carrier64_path,
        None,
        None,
        None,
        Some(&mode_path),
    );

    let exe = std::env::current_exe().unwrap();
    let status = Command::new(exe)
        .arg("--exact")
        .arg("verify_heif_native_readback_rejects_missing_or_mismatched_image_stats")
        .arg("--nocapture")
        .env("XDREMUX_TEST_STATS_SUBPROC", "1")
        .env("XDREMUX_TEST_STATS_MODE_FILE", &mode_path)
        .env("XDREMUX_TEXTURE_ADAPTER", &mock_adapter)
        .status()
        .expect("spawn stats fault injection subproc");
    assert!(
        status.success(),
        "stats fault injection subprocess check failed"
    );
}

#[test]
fn mid_inference_cancellation_kills_adapter_preserves_target_and_allows_retry() {
    if std::env::var_os("XDREMUX_TEST_CANCEL_SUBPROC").is_some() {
        let dir = TempDir::new("cancel_sub");
        let started = PathBuf::from(std::env::var_os("XDREMUX_TEST_STARTED_MARKER").unwrap());
        let allow_finish = PathBuf::from(std::env::var_os("XDREMUX_TEST_ALLOW_MARKER").unwrap());
        let src_jpg = dir.path().join("in.jpg");
        write_tiny_uhdr_jpeg(&src_jpg);
        let cfg_s3 = json!({
            "outputMode": "apple",
            "oppoCompatibility": "off",
            "oppoCameraTail": "automatic",
            "applePhotographicStyles": true,
            "applePhotographicStyles3": true,
            "applePortrait": false
        });

        let target_keep = dir.path().join("target_keep.heic");
        std::fs::write(&target_keep, b"KEEP").unwrap();

        let handle1 = xdremux_progress_begin();
        let src_clone = src_jpg.clone();
        let target_clone = target_keep.clone();
        let cfg_clone = cfg_s3.clone();
        let jh = std::thread::spawn(move || {
            let cin = CString::new(src_clone.to_string_lossy().as_ref()).unwrap();
            let cout = CString::new(target_clone.to_string_lossy().as_ref()).unwrap();
            let ccfg = CString::new(cfg_clone.to_string()).unwrap();
            let raw = xdremux_convert_pipeline(cin.as_ptr(), cout.as_ptr(), ccfg.as_ptr(), handle1);
            let text = unsafe { CStr::from_ptr(raw) }
                .to_string_lossy()
                .into_owned();
            unsafe { xdremux_free_string(raw) };
            serde_json::from_str::<Value>(&text).unwrap()
        });

        let deadline = Instant::now() + std::time::Duration::from_secs(20);
        while !started.exists() {
            assert!(
                Instant::now() < deadline,
                "mock adapter never entered texture-infer"
            );
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        let t_cancel = Instant::now();
        xdremux_progress_cancel(handle1);
        let cancel_rep = jh.join().unwrap();
        xdremux_progress_end(handle1);
        let elapsed = t_cancel.elapsed();

        assert_eq!(cancel_rep["success"], json!(false), "{cancel_rep}");
        assert_eq!(cancel_rep["cancelled"], json!(true), "{cancel_rep}");
        assert!(
            elapsed < std::time::Duration::from_secs(5),
            "cancellation waited too long ({elapsed:?}), adapter child was not killed immediately"
        );
        assert_eq!(std::fs::read(&target_keep).unwrap(), b"KEEP");

        // Fresh nonexistent target canceled mid-infer must not create any output file.
        let _ = std::fs::remove_file(&started);
        let target_absent = dir.path().join("target_absent.heic");
        let handle_absent = xdremux_progress_begin();
        let src_c2 = src_jpg.clone();
        let ta_c2 = target_absent.clone();
        let cfg_c2 = cfg_s3.clone();
        let jh2 = std::thread::spawn(move || {
            let cin = CString::new(src_c2.to_string_lossy().as_ref()).unwrap();
            let cout = CString::new(ta_c2.to_string_lossy().as_ref()).unwrap();
            let ccfg = CString::new(cfg_c2.to_string()).unwrap();
            let raw =
                xdremux_convert_pipeline(cin.as_ptr(), cout.as_ptr(), ccfg.as_ptr(), handle_absent);
            let text = unsafe { CStr::from_ptr(raw) }
                .to_string_lossy()
                .into_owned();
            unsafe { xdremux_free_string(raw) };
            serde_json::from_str::<Value>(&text).unwrap()
        });
        while !started.exists() {
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        xdremux_progress_cancel(handle_absent);
        let rep2 = jh2.join().unwrap();
        xdremux_progress_end(handle_absent);
        assert_eq!(rep2["cancelled"], json!(true), "{rep2}");
        assert!(!target_absent.exists(), "cancelled run left output file");

        // Retry with a fresh handle succeeds cleanly and leaves no temp clutter.
        std::fs::write(&allow_finish, b"1").unwrap();
        let handle3 = xdremux_progress_begin();
        let cin = CString::new(src_jpg.to_string_lossy().as_ref()).unwrap();
        let cout = CString::new(target_keep.to_string_lossy().as_ref()).unwrap();
        let ccfg = CString::new(cfg_s3.to_string()).unwrap();
        let raw3 = xdremux_convert_pipeline(cin.as_ptr(), cout.as_ptr(), ccfg.as_ptr(), handle3);
        let rep3: Value =
            serde_json::from_str(&unsafe { CStr::from_ptr(raw3) }.to_string_lossy()).unwrap();
        unsafe { xdremux_free_string(raw3) };
        xdremux_progress_end(handle3);
        assert_eq!(rep3["success"], json!(true), "retry failed: {rep3}");
        assert_eq!(rep3["styles3Applied"], json!(true), "{rep3}");
        assert!(verify_styles3_file(&target_keep));

        let entries: Vec<String> = std::fs::read_dir(dir.path())
            .unwrap()
            .filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        assert!(
            !entries
                .iter()
                .any(|n| n.starts_with('.') || n.contains(".tmp")),
            "leftover temp files after cancel+retry: {entries:?}"
        );
        return;
    }

    // Standard-mode pre-cancelled handle unit check runs on every platform.
    let dir = TempDir::new("cancel_parent");
    let (_, styles2_iso) = build_real_hdr_and_styles2_fixtures(dir.path());
    let s2_bytes = std::fs::read(&styles2_iso).unwrap();
    let h_pre = xdremux_progress_begin();
    xdremux_progress_cancel(h_pre);
    let err = apply_styles3_texture_with_contour_and_cancel(
        &s2_bytes,
        1,
        None,
        TextureInferenceMode::Standard,
        h_pre,
    )
    .unwrap_err();
    xdremux_progress_end(h_pre);
    assert_eq!(err, "conversion cancelled");

    if native_texture_os_supported() {
        let c64 = make_synthetic_carrier_heic(64, 64, NATIVE_SKIN_CARRIER_URI, None).codec_heic;
        let carrier64_path = dir.path().join("carrier64.heic");
        std::fs::write(&carrier64_path, &c64).unwrap();
        let started = dir.path().join("infer_started");
        let allow_finish = dir.path().join("allow_finish");
        let mock_adapter = dir.path().join("mock_adapter.py");
        write_mock_adapter(
            &mock_adapter,
            &carrier64_path,
            None,
            Some(&started),
            Some(&allow_finish),
            None,
        );

        let exe = std::env::current_exe().unwrap();
        let status = Command::new(exe)
            .arg("--exact")
            .arg("mid_inference_cancellation_kills_adapter_preserves_target_and_allows_retry")
            .arg("--nocapture")
            .env("XDREMUX_TEST_CANCEL_SUBPROC", "1")
            .env("XDREMUX_TEST_STARTED_MARKER", &started)
            .env("XDREMUX_TEST_ALLOW_MARKER", &allow_finish)
            .env("XDREMUX_TEXTURE_ADAPTER", &mock_adapter)
            .status()
            .expect("spawn mid-inference cancellation subproc");
        assert!(status.success(), "mid-inference cancel subprocess failed");
    }
}

// ===========================================================================
// Real-Mac Native Inference & Readback Suite (#[ignore])
// ===========================================================================

fn resolve_sample_root() -> Option<PathBuf> {
    if let Ok(v) = std::env::var("XDREMUX_TEXTURE_SAMPLE_DIR") {
        let p = PathBuf::from(v);
        if p.is_dir() {
            return Some(p);
        }
    }
    let fallback = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../test-media/sources");
    if fallback.is_dir() {
        Some(fallback)
    } else {
        None
    }
}

/// Strip `tag:apple.com,2026:photo:metadata:texture_styles`, `tag:apple.com,2026:photo:aux:*`,
/// tile items solely owned by stripped grid aux items, and `cdsc` XMP items referencing them,
/// leaving `mdat` raw bytes intact and shifting `iloc` extents by `delta_meta`.
fn strip_ts3_to_styles2(src: &[u8]) -> Result<Vec<u8>, String> {
    let parsed = isobmff::parse_source_meta(src)?;
    let top = parse_boxes(src, 0, src.len());
    let meta_box = top
        .iter()
        .find(|b| &b.btype == b"meta")
        .ok_or("strip: meta missing")?;
    let mdat_box = top
        .iter()
        .find(|b| &b.btype == b"mdat")
        .ok_or("strip: mdat missing")?;
    if meta_box.box_start >= mdat_box.box_start {
        return Err("strip: meta must precede mdat".into());
    }

    let mut aux_2026_ids = HashSet::new();
    for item in &parsed.items {
        if let Some(ipma) = parsed
            .ipma_entries
            .iter()
            .find(|e| e.item_id == item.item_id)
        {
            for &(idx, _) in &ipma.associations {
                if let Some(prop) = parsed.props.get(idx as usize - 1) {
                    if prop.ptype == "auxC"
                        && prop
                            .raw
                            .windows("tag:apple.com,2026:photo:aux:".len())
                            .any(|w| w == b"tag:apple.com,2026:photo:aux:")
                    {
                        aux_2026_ids.insert(item.item_id);
                    }
                }
            }
        }
    }

    let mut drop_ids = aux_2026_ids.clone();
    for item in &parsed.items {
        if item
            .raw_infe
            .windows(TEXTURE_STYLES_URI.len())
            .any(|w| w == TEXTURE_STYLES_URI.as_bytes())
        {
            drop_ids.insert(item.item_id);
        }
    }
    for r in &parsed.refs {
        if r.rtype == "cdsc" && r.to.iter().any(|t| aux_2026_ids.contains(t)) {
            drop_ids.insert(r.from);
        }
        if r.rtype == "dimg" && aux_2026_ids.contains(&r.from) {
            for &t in &r.to {
                drop_ids.insert(t);
            }
        }
    }

    let kept_infes: Vec<Vec<u8>> = parsed
        .items
        .iter()
        .filter(|i| !drop_ids.contains(&i.item_id))
        .map(|i| i.raw_infe.clone())
        .collect();
    let iinf = make_iinf_box(parsed.iinf_version, &kept_infes);

    let mut kept_refs = Vec::new();
    for r in &parsed.refs {
        if drop_ids.contains(&r.from) {
            continue;
        }
        let kept_to: Vec<u32> =
            r.to.iter()
                .copied()
                .filter(|id| !drop_ids.contains(id))
                .collect();
        if !kept_to.is_empty() {
            kept_refs.push(IrefEntry {
                rtype: r.rtype.clone(),
                from: r.from,
                to: kept_to,
            });
        }
    }
    let iref = make_iref_full_box(0, &kept_refs);

    let kept_ipma: Vec<&IpmaEntry> = parsed
        .ipma_entries
        .iter()
        .filter(|e| !drop_ids.contains(&e.item_id))
        .collect();
    let mut ipma_pl = Vec::new();
    write_u32be(parsed.ipma_flags, &mut ipma_pl);
    write_u32be(kept_ipma.len() as u32, &mut ipma_pl);
    for e in kept_ipma {
        ipma_pl.extend_from_slice(&make_ipma_entry(
            e.item_id,
            &e.associations,
            parsed.ipma_flags,
        ));
    }
    let new_ipma = make_box(b"ipma", &ipma_pl);

    let meta_children = parse_boxes(src, meta_box.data_start + 4, meta_box.data_end);
    let iprp_box = meta_children
        .iter()
        .find(|b| &b.btype == b"iprp")
        .ok_or("strip: iprp missing")?;
    let ipco_box = parse_boxes(src, iprp_box.data_start, iprp_box.data_end)
        .into_iter()
        .find(|b| &b.btype == b"ipco")
        .ok_or("strip: ipco missing")?;
    let new_iprp = make_box(
        b"iprp",
        &[&src[ipco_box.box_start..ipco_box.data_end], &new_ipma].concat(),
    );

    let pitm = make_pitm_box(parsed.pitm_version, parsed.primary_id);
    let hdlr = meta_children
        .iter()
        .find(|b| &b.btype == b"hdlr")
        .map(|b| src[b.box_start..b.data_end].to_vec())
        .unwrap_or_else(|| make_box(b"hdlr", b"\0\0\0\0\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0"));

    let mut other_boxes = Vec::new();
    for b in &meta_children {
        if !matches!(
            &b.btype,
            b"hdlr" | b"pitm" | b"iinf" | b"iref" | b"iprp" | b"iloc"
        ) {
            other_boxes.extend_from_slice(&src[b.box_start..b.data_end]);
        }
    }

    let kept_iloc_base: Vec<IlocEntry> = parsed
        .iloc_entries
        .iter()
        .filter(|e| !drop_ids.contains(&e.item_id))
        .cloned()
        .collect();

    let build_meta = |delta: i64| -> Vec<u8> {
        let shifted: Vec<IlocEntry> = kept_iloc_base
            .iter()
            .map(|e| {
                let mut c = e.clone();
                if (c.construction_method & 0xF) == 0 {
                    c.extents = c
                        .extents
                        .iter()
                        .map(|&(off, len)| {
                            let noff = if off as usize >= mdat_box.data_start {
                                (off as i64 + delta) as u64
                            } else {
                                off
                            };
                            (noff, len)
                        })
                        .collect();
                }
                c
            })
            .collect();
        let iloc = make_iloc_box(&shifted);
        let mut body = vec![0u8; 4];
        body.extend_from_slice(&hdlr);
        body.extend_from_slice(&pitm);
        body.extend_from_slice(&iinf);
        body.extend_from_slice(&iref);
        body.extend_from_slice(&new_iprp);
        body.extend_from_slice(&other_boxes);
        body.extend_from_slice(&iloc);
        make_box(b"meta", &body)
    };

    let meta0 = build_meta(0);
    let delta = meta0.len() as i64 - meta_box.size as i64;
    let final_meta = build_meta(delta);
    assert_eq!(final_meta.len(), meta0.len());

    let mut out = Vec::with_capacity(src.len());
    for b in &top {
        if &b.btype == b"meta" {
            out.extend_from_slice(&final_meta);
        } else {
            out.extend_from_slice(&src[b.box_start..b.data_end]);
        }
    }
    Ok(out)
}

fn require_native_host_and_samples() -> Option<PathBuf> {
    assert!(
        native_texture_os_supported(),
        "real-Mac ignored test requires macOS 27+ Apple Silicon"
    );
    assert!(
        native_texture_adapter_available(),
        "xdremux-texture-adapter helper binary not found/probed"
    );
    let Some(root) = resolve_sample_root() else {
        eprintln!(
            "SKIP real-Mac texture_styles_export: XDREMUX_TEXTURE_SAMPLE_DIR not set/missing"
        );
        return None;
    };
    Some(root)
}

#[test]
#[ignore]
fn real_mac_native_styles2_upgrades_and_orientations() {
    let Some(root) = require_native_host_and_samples() else {
        return;
    };
    let dir = TempDir::new("real_s2_up");
    let mut missing = Vec::new();

    // Case 1: single clear front face Styles 2 (IMG_3754.HEIC)
    let p3754 = root.join("cast-study/cast1_琥珀/IMG_3754.HEIC");
    if p3754.exists() {
        let out = dir.path().join("out_3754.heic");
        let t0 = Instant::now();
        let rep = call_apply_styles3_ffi(&p3754, &out, 3754);
        eprintln!(
            "[IMG_3754] ms={} rss_kb={} rep={}",
            t0.elapsed().as_millis(),
            peak_children_rss_kb(),
            rep
        );
        assert_eq!(rep["success"], json!(true), "{rep}");
        assert_eq!(rep["inferenceMode"], json!("native"));
        assert_eq!(rep["peopleCount"], json!(1));
        assert_eq!(rep["instanceKeys"].as_array().unwrap().len(), 1);
        let out_bytes = std::fs::read(&out).unwrap();
        let src_bytes = std::fs::read(&p3754).unwrap();
        assert!(verify_styles3_file(&out), "PS3 strict check failed");
        let rb = verify_heif_with_native_readback(
            &out_bytes,
            1,
            &["DerivedVisionInstance1".to_string()],
        )
        .expect("NeutrinoCore readback");
        assert_eq!(rb.texture_person_count, 1);
        verify_assembled_texture_heif(
            &src_bytes,
            &out_bytes,
            1,
            &["DerivedVisionInstance1".to_string()],
            false,
        )
        .expect("invariants + semantichairmatte non-duplication");
    } else {
        missing.push(p3754.display().to_string());
    }

    // Case 2: rotated orient=6 Styles 2 portrait (samples/portraits-20260902/IMG_2120.HEIC)
    let p2120 = root.join("../../samples/portraits-20260902/IMG_2120.HEIC");
    if p2120.exists() {
        let out = dir.path().join("out_2120.heic");
        let t0 = Instant::now();
        let rep = call_apply_styles3_ffi(&p2120, &out, 2120);
        eprintln!(
            "[IMG_2120 orient=6] ms={} rss_kb={} rep={}",
            t0.elapsed().as_millis(),
            peak_children_rss_kb(),
            rep
        );
        assert_eq!(rep["success"], json!(true), "{rep}");
        assert_eq!(rep["inferenceMode"], json!("native"));
        assert_eq!(rep["peopleCount"], json!(1));
        let out_bytes = std::fs::read(&out).unwrap();
        assert!(verify_styles3_file(&out), "PS3 strict 2120 failed");
        let keys: Vec<String> = rep["instanceKeys"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect();
        verify_heif_with_native_readback(&out_bytes, 1, &keys).expect("NeutrinoCore readback 2120");
    } else {
        missing.push(p2120.display().to_string());
    }

    if !missing.is_empty() {
        eprintln!("Missing optional samples (not run): {missing:?}");
    }
}

#[test]
#[ignore]
fn real_mac_oppo_pipeline_and_atomic_publish_isolation() {
    let Some(root) = require_native_host_and_samples() else {
        return;
    };
    let dir = TempDir::new("real_oppo");
    let cfg_s3 = json!({
        "outputMode": "apple",
        "oppoCompatibility": "off",
        "oppoCameraTail": "automatic",
        "applePhotographicStyles": true,
        "applePhotographicStyles3": true,
        "applePortrait": false
    });

    // Sequential multi-image isolation across LHDR 1-person portrait and UHDR 0-person scene.
    let cases = [
        ("IMG20260802135928.heic", 1usize), // LHDR clear front face
        ("IMG20260807144352.heic", 0usize), // UHDR 0-person landscape
    ];
    for (fname, expected_people) in cases {
        let src = root.join("oppo-camera-heic").join(fname);
        if !src.exists() {
            eprintln!("SKIP missing sample: {}", src.display());
            continue;
        }
        let out = dir.path().join(format!("out_{fname}.heic"));
        std::fs::write(&out, b"SENTINEL_OVERWRITTEN_ONLY_AFTER_READBACK").unwrap();
        let t0 = Instant::now();
        let rep = call_convert_pipeline_ffi(&src, &out, &cfg_s3);
        eprintln!(
            "[{fname}] ms={} rss_kb={} rep={}",
            t0.elapsed().as_millis(),
            peak_children_rss_kb(),
            rep
        );
        assert_eq!(rep["success"], json!(true), "{fname}: {rep}");
        assert_eq!(rep["styles3Applied"], json!(true));
        assert_eq!(rep["styles3Inference"], json!("native"));
        assert_eq!(rep["styles3PeopleCount"], json!(expected_people));

        let out_bytes = std::fs::read(&out).unwrap();
        assert!(
            verify_output_file(&out),
            "HDR verification failed for {fname}"
        );
        assert!(
            verify_styles_file(&out),
            "Styles 2 verification failed for {fname}"
        );
        assert!(
            verify_styles3_file(&out),
            "PS3 strict verification failed for {fname}"
        );
        iso_validate::validate_gain_map_structure(&out_bytes)
            .expect("gain map container structure must remain valid");
        let keys: Vec<String> = rep["styles3InstanceKeys"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect();
        let rb = verify_heif_with_native_readback(&out_bytes, expected_people, &keys)
            .expect("NeutrinoCore readback failed");
        assert_eq!(rb.texture_person_count, expected_people);
    }

    // Duplicate refusal on IMG_0128.HEIC (existing 16e-examples PS3 output).
    let p0128 = root.join("../conversions/16e-examples/PS3 转换/IMG_0015_iso/IMG_0128.HEIC");
    if p0128.exists() {
        let pre = dir.path().join("keep_0128_target.heic");
        let sentinel = b"DO_NOT_OVERWRITE_0128";
        std::fs::write(&pre, sentinel).unwrap();
        let rep = call_apply_styles3_ffi(&p0128, &pre, 1);
        assert_eq!(rep["success"], json!(false));
        assert!(
            rep["errorMessage"]
                .as_str()
                .unwrap_or("")
                .contains("already carries Photographic Styles 3"),
            "{rep}"
        );
        assert_eq!(std::fs::read(&pre).unwrap(), sentinel);
    } else {
        eprintln!("SKIP missing optional duplicate check: {}", p0128.display());
    }
}

#[test]
#[ignore]
fn real_mac_native_iphone18_reinfer_multi_person_and_edges() {
    let Some(root) = require_native_host_and_samples() else {
        return;
    };
    let dir = TempDir::new("real_ip18");
    let cases = [
        ("iphone-18-pro-live/IMG_3265/IMG_3265.HEIC", 2usize), // multi-person separated
        ("iphone-18-pro-live/IMG_3863/IMG_3863.HEIC", 2usize), // swapped instance order
        ("iphone-18-pro-live/IMG_8588/IMG_8588.HEIC", 2usize), // multi-person orient=6
        ("iphone-18-pro-live/IMG_6021/IMG_6021.HEIC", 1usize), // single orient=8
        ("iphone-18-pro-live/IMG_0009/IMG_0009.HEIC", 0usize), // 0-person landscape
        ("iphone-18-pro-live/IMG_0004/IMG_0004.HEIC", 1usize), // 1 face + bg instance edge
        ("iphone-18-pro-live/IMG_0005/IMG_0005.HEIC", 0usize), // 0 faces + bg instance -> 0 people
    ];

    for (rel, expected_people) in cases {
        let p = root.join(rel);
        if !p.exists() {
            eprintln!("SKIP missing sample: {}", p.display());
            continue;
        }
        let raw = std::fs::read(&p).unwrap();
        assert!(
            has_texture_style_metadata(&raw),
            "expected native PS3 input on {rel}"
        );
        let stripped = strip_ts3_to_styles2(&raw).expect("strip native TS3 layers");
        assert!(
            !has_texture_style_metadata(&stripped),
            "stripped file must not carry texture_styles on {rel}"
        );
        let s2_in = dir.path().join(format!(
            "{}_s2.heic",
            p.file_stem().unwrap().to_string_lossy()
        ));
        let out = dir.path().join(format!(
            "{}_re.heic",
            p.file_stem().unwrap().to_string_lossy()
        ));
        std::fs::write(&s2_in, &stripped).unwrap();

        let t0 = Instant::now();
        let rep = call_apply_styles3_ffi(&s2_in, &out, 77);
        eprintln!(
            "[{rel}] ms={} rss_kb={} rep={}",
            t0.elapsed().as_millis(),
            peak_children_rss_kb(),
            rep
        );
        assert_eq!(rep["success"], json!(true), "{rel}: {rep}");
        assert_eq!(rep["inferenceMode"], json!("native"));
        assert_eq!(rep["peopleCount"], json!(expected_people), "{rel}");
        let out_bytes = std::fs::read(&out).unwrap();
        let keys: Vec<String> = rep["instanceKeys"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect();
        assert_eq!(keys.len(), expected_people);
        let rb = verify_heif_with_native_readback(&out_bytes, expected_people, &keys)
            .expect("NeutrinoCore readback failed");
        assert_eq!(rb.texture_person_count, expected_people, "{rel}");
    }
}

#[test]
#[ignore]
fn real_mac_native_adapter_failure_preserves_preexisting_target_on_oppo() {
    if std::env::var_os("XDREMUX_TEST_REAL_FAIL_SUBPROC").is_some() {
        let Some(root) = resolve_sample_root() else {
            return;
        };
        let src = root.join("oppo-camera-heic/IMG20260802135928.heic");
        if !src.exists() {
            return;
        }
        let dir = TempDir::new("real_fail_sub");
        let target = dir.path().join("target.heic");
        let sentinel = b"REAL_HOST_PREEXISTING_OUTPUT_SENTINEL";
        std::fs::write(&target, sentinel).unwrap();

        let cfg_s3 = json!({
            "outputMode": "apple",
            "oppoCompatibility": "off",
            "oppoCameraTail": "automatic",
            "applePhotographicStyles": true,
            "applePhotographicStyles3": true,
            "applePortrait": false
        });
        let rep = call_convert_pipeline_ffi(&src, &target, &cfg_s3);
        assert_eq!(
            rep["success"],
            json!(false),
            "must fail without adapter: {rep}"
        );
        assert_eq!(rep["stage"], json!("styles3"), "{rep}");
        assert_eq!(
            std::fs::read(&target).unwrap(),
            sentinel,
            "pipeline must not leave intermediate Styles 2 or black mattes on failure"
        );
        return;
    }

    let Some(root) = require_native_host_and_samples() else {
        return;
    };
    let src = root.join("oppo-camera-heic/IMG20260802135928.heic");
    if !src.exists() {
        eprintln!("SKIP missing {}", src.display());
        return;
    }
    let exe = std::env::current_exe().unwrap();
    let status = Command::new(exe)
        .arg("--exact")
        .arg("real_mac_native_adapter_failure_preserves_preexisting_target_on_oppo")
        .arg("--ignored")
        .arg("--nocapture")
        .env("XDREMUX_TEST_REAL_FAIL_SUBPROC", "1")
        .env("XDREMUX_TEXTURE_SAMPLE_DIR", &root)
        .env("XDREMUX_TEXTURE_ADAPTER", "/nonexistent/broken-adapter")
        .status()
        .expect("run real fail rollback subproc");
    assert!(status.success(), "real failure rollback subprocess failed");
}

#[test]
fn partial_layer_completion_replaces_placeholders_reports_native_vision_and_refuses_real_partial() {
    if std::env::var_os("XDREMUX_TEST_PARTIAL_SUBPROC").is_none() && native_texture_os_supported() {
        let dir = TempDir::new("partial_parent");
        let c64 = make_synthetic_carrier_heic(64, 64, NATIVE_SKIN_CARRIER_URI, None).codec_heic;
        let carrier64_path = dir.path().join("carrier64.heic");
        std::fs::write(&carrier64_path, &c64).unwrap();
        let mock_adapter = dir.path().join("mock_adapter.py");
        write_mock_adapter(&mock_adapter, &carrier64_path, None, None, None, None);

        let exe = std::env::current_exe().unwrap();
        let status = Command::new(exe)
            .arg("--exact")
            .arg("partial_layer_completion_replaces_placeholders_reports_native_vision_and_refuses_real_partial")
            .arg("--nocapture")
            .env("XDREMUX_TEST_PARTIAL_SUBPROC", "1")
            .env("XDREMUX_TEXTURE_ADAPTER", &mock_adapter)
            .status()
            .expect("spawn partial layer completion subprocess");
        assert!(
            status.success(),
            "partial layer completion subprocess failed"
        );
        return;
    }

    let dir = TempDir::new("partial_layers");
    let (_plain_iso, styles2_iso) = build_real_hdr_and_styles2_fixtures(dir.path());
    let expected_inf = if native_texture_os_supported() {
        "native"
    } else {
        "standard"
    };
    let expected_matte_src = if native_texture_os_supported() {
        "native-vision"
    } else {
        "standard-placeholder"
    };

    // 1) flags=2 -> flags=7 replaces Standard texture_styles placeholder cleanly.
    let p2 = dir.path().join("p2.heic");
    let r2 = call_attach_style_layers_ffi(&styles2_iso, &p2, 11, 2);
    assert_eq!(r2["status"], json!("attached"), "{r2}");
    assert_eq!(r2["added"], json!(["texture"]), "{r2}");

    let p2_to_7 = dir.path().join("p2_to_7.heic");
    let r2_7 = call_attach_style_layers_ffi(&p2, &p2_to_7, 11, 7);
    assert_eq!(r2_7["status"], json!("attached"), "{r2_7}");
    assert_eq!(r2_7["added"], json!(["texture", "mattes"]), "{r2_7}");
    assert_eq!(r2_7["textureInference"], json!(expected_inf), "{r2_7}");
    assert_eq!(
        r2_7["personMatteSource"],
        json!(expected_matte_src),
        "{r2_7}"
    );
    assert_eq!(r2_7["peopleCount"], json!(0), "{r2_7}");
    assert!(xdremux_verify_styles3_output(
        CString::new(p2_to_7.to_string_lossy().as_ref())
            .unwrap()
            .as_ptr()
    ));

    // Re-running flags=7 is idempotent (already-complete).
    let p2_7_repeat = dir.path().join("p2_7_repeat.heic");
    let r_repeat = call_attach_style_layers_ffi(&p2_to_7, &p2_7_repeat, 11, 7);
    assert_eq!(r_repeat["status"], json!("already-complete"), "{r_repeat}");

    // 2) flags=4 -> flags=7 replaces Standard 12 black 768x576 placeholders cleanly.
    let p4 = dir.path().join("p4.heic");
    let r4 = call_attach_style_layers_ffi(&styles2_iso, &p4, 11, 4);
    assert_eq!(r4["status"], json!("attached"), "{r4}");
    assert_eq!(r4["added"], json!(["mattes"]), "{r4}");

    let p4_to_7 = dir.path().join("p4_to_7.heic");
    let r4_7 = call_attach_style_layers_ffi(&p4, &p4_to_7, 11, 7);
    assert_eq!(r4_7["status"], json!("attached"), "{r4_7}");
    assert_eq!(r4_7["added"], json!(["texture", "mattes"]), "{r4_7}");
    assert_eq!(r4_7["textureInference"], json!(expected_inf), "{r4_7}");
    assert_eq!(
        r4_7["personMatteSource"],
        json!(expected_matte_src),
        "{r4_7}"
    );
    assert!(xdremux_verify_styles3_output(
        CString::new(p4_to_7.to_string_lossy().as_ref())
            .unwrap()
            .as_ptr()
    ));

    // 3) flags=2 -> flags=4 -> flags=7 upgrades both placeholders when Native is active.
    let p24 = dir.path().join("p24.heic");
    let r24 = call_attach_style_layers_ffi(&p2, &p24, 11, 4);
    assert_eq!(r24["status"], json!("attached"), "{r24}");
    let p24_to_7 = dir.path().join("p24_to_7.heic");
    let r24_7 = call_attach_style_layers_ffi(&p24, &p24_to_7, 11, 7);
    if native_texture_os_supported() {
        assert_eq!(r24_7["status"], json!("attached"), "{r24_7}");
        assert_eq!(r24_7["textureInference"], json!("native"), "{r24_7}");
        assert_eq!(
            r24_7["personMatteSource"],
            json!("native-vision"),
            "{r24_7}"
        );
    } else {
        assert_eq!(r24_7["status"], json!("already-complete"), "{r24_7}");
    }

    // 4) Refusal cases preserve pre-existing KEEP target untouched.
    let assert_refused_keeps_target = |tag: &str, mut_bytes: &[u8]| {
        let in_path = dir.path().join(format!("{tag}_in.heic"));
        let out_path = dir.path().join(format!("{tag}_out.heic"));
        std::fs::write(&in_path, mut_bytes).unwrap();
        std::fs::write(&out_path, b"KEEP").unwrap();
        let rep = call_attach_style_layers_ffi(&in_path, &out_path, 11, 7);
        assert_eq!(rep["status"], json!("error"), "{tag}: {rep}");
        assert_eq!(
            std::fs::read(&out_path).unwrap(),
            b"KEEP",
            "{tag}: KEEP target must be untouched on error"
        );
    };

    // 4a) Partial texture_styles containing TextureStylePostProcessedPeopleData.
    let s2_bytes = std::fs::read(&styles2_iso).unwrap();
    let real_plist = make_valid_plist(&["DerivedVisionInstance1"]);
    let with_real_plist =
        inject_uri_metadata_item(&s2_bytes, TEXTURE_STYLES_URI, &real_plist).unwrap();
    assert_refused_keeps_target("real_plist_only", &with_real_plist);

    // 4b) Partial Standard texture_styles + MakerNote 0x0019 texture bit set.
    let mut with_mn_bit = std::fs::read(&p2).unwrap();
    let meta = isobmff::parse_source_meta(&with_mn_bit).unwrap();
    let exif_id = meta
        .items
        .iter()
        .find(|i| i.itype == "Exif")
        .unwrap()
        .item_id;
    let exif_ext = meta
        .iloc_entries
        .iter()
        .find(|e| e.item_id == exif_id)
        .unwrap()
        .extents[0];
    let exif_pl = &with_mn_bit[exif_ext.0 as usize..(exif_ext.0 + exif_ext.1) as usize];
    let patched_exif =
        patch_apple_exif_processing_flags(exif_pl, APPLE_IMAGE_PROCESSING_FLAG_TEXTURE)
            .unwrap()
            .expect("set 0x0020_2000 bit on Exif");
    isobmff_write::replace_item_payload(&mut with_mn_bit, exif_id, None, &patched_exif).unwrap();
    assert_refused_keeps_target("mn_texture_bit_only", &with_mn_bit);

    // 4c) Partial semantic mattes where an auxC URN was altered (not 12 standard URNs).
    let mut altered_urn = std::fs::read(&p4).unwrap();
    let from_urn = b"tag:apple.com,2026:photo:aux:semanticnosematte\0";
    let to_urn = b"tag:apple.com,2026:photo:aux:semanticunknmatte\0";
    let urn_pos = altered_urn
        .windows(from_urn.len())
        .position(|w| w == from_urn)
        .unwrap();
    altered_urn[urn_pos..urn_pos + to_urn.len()].copy_from_slice(to_urn);
    assert_refused_keeps_target("altered_semantic_urn", &altered_urn);

    // 4d) Preserve instance masks even when their texture metadata is missing.
    // Standard output only has replaceable placeholders, so build an explicit instance.
    let parts: Vec<_> = NATIVE_PART_ROLES
        .iter()
        .map(|(_, uri)| make_synthetic_carrier_heic(64, 64, uri, None))
        .collect();
    let key = "DerivedVisionInstance1";
    let instances = [make_synthetic_carrier_heic(
        64,
        64,
        PERSON_INSTANCES_URI,
        Some(key),
    )];
    let mut with_inst_urn =
        assemble_texture_styles_heif(&s2_bytes, &make_valid_plist(&[key]), &parts, &instances)
            .unwrap();
    let tex_uri = TEXTURE_STYLES_URI.as_bytes();
    let tp = with_inst_urn
        .windows(tex_uri.len())
        .position(|w| w == tex_uri)
        .unwrap();
    with_inst_urn[tp] = b'x';
    assert_refused_keeps_target("partial_without_texture", &with_inst_urn);

    // 4e) Partial 12 semantic mattes carrying a non-black semanticpersonmatte without Huawei contour.
    let white_contour = (vec![255u8; 768 * 576], 768u32, 576u32);
    let non_black_mattes =
        xdremux_core::semantic_mattes::inject_semantic_mattes_with(&s2_bytes, Some(&white_contour))
            .expect("inject non-black semanticpersonmatte fixture");
    assert_refused_keeps_target("non_black_person_matte", &non_black_mattes);

    // 4f) Active mime XMP item carrying fsincMattes + InstanceMaskReferenceKey rejects cleanly.
    let active_fsinc =
        inject_rfdatab_mime_item(&s2_bytes, &make_fsinc_xmp(Some("DerivedVisionInstance1")));
    assert_refused_keeps_target("active_fsinc_xmp", &active_fsinc);

    // 5) Unreferenced residual bytes in a non-item container box (simulating stripped mdat bytes)
    //    must NOT block direct flags=7, flags=2->7, or flags=2->4->7.
    let mut residual_payload = Vec::new();
    for key in ["K1", "K2"] {
        residual_payload.extend_from_slice(&make_fsinc_xmp(Some(key)));
    }
    residual_payload.extend_from_slice(TEXTURE_STYLES_URI.as_bytes());
    residual_payload.extend_from_slice(PERSON_INSTANCES_URI.as_bytes());
    residual_payload.extend_from_slice(b"tag:apple.com,2026:photo:aux:semanticnosematte");
    let mut with_dead_bytes = s2_bytes.clone();
    with_dead_bytes.extend_from_slice(&make_box(b"free", &residual_payload));
    let dead_in = dir.path().join("dead_bytes_s2.heic");
    std::fs::write(&dead_in, &with_dead_bytes).unwrap();

    let dead_7 = dir.path().join("dead_7.heic");
    let r_dead_7 = call_attach_style_layers_ffi(&dead_in, &dead_7, 11, 7);
    assert_eq!(r_dead_7["status"], json!("attached"), "{r_dead_7}");
    assert_eq!(
        r_dead_7["textureInference"],
        json!(expected_inf),
        "{r_dead_7}"
    );
    assert_eq!(
        r_dead_7["personMatteSource"],
        json!(expected_matte_src),
        "{r_dead_7}"
    );

    let dead_2 = dir.path().join("dead_2.heic");
    assert_eq!(
        call_attach_style_layers_ffi(&dead_in, &dead_2, 11, 2)["status"],
        json!("attached")
    );
    let dead_2_7 = dir.path().join("dead_2_7.heic");
    let r_dead_2_7 = call_attach_style_layers_ffi(&dead_2, &dead_2_7, 11, 7);
    assert_eq!(r_dead_2_7["status"], json!("attached"), "{r_dead_2_7}");
    assert_eq!(
        r_dead_2_7["textureInference"],
        json!(expected_inf),
        "{r_dead_2_7}"
    );

    let dead_24 = dir.path().join("dead_24.heic");
    assert_eq!(
        call_attach_style_layers_ffi(&dead_2, &dead_24, 11, 4)["status"],
        json!("attached")
    );
    let dead_24_7 = dir.path().join("dead_24_7.heic");
    let r_dead_24_7 = call_attach_style_layers_ffi(&dead_24, &dead_24_7, 11, 7);
    if native_texture_os_supported() {
        assert_eq!(r_dead_24_7["status"], json!("attached"), "{r_dead_24_7}");
        assert_eq!(
            r_dead_24_7["textureInference"],
            json!("native"),
            "{r_dead_24_7}"
        );
        assert_eq!(
            r_dead_24_7["personMatteSource"],
            json!("native-vision"),
            "{r_dead_24_7}"
        );
    } else {
        assert_eq!(
            r_dead_24_7["status"],
            json!("already-complete"),
            "{r_dead_24_7}"
        );
    }
}

#[test]
#[ignore]
fn real_mac_native_partial_upgrade_and_zero_people_vision_source() {
    let Some(root) = require_native_host_and_samples() else {
        return;
    };
    let dir = TempDir::new("real_partial_r2");

    // 1) IMG_3754.HEIC (1+ people): flags 2->7 and flags 4->7 both produce real Native inference.
    let sample_3754 = root.join("cast-study/cast1_琥珀/IMG_3754.HEIC");
    if sample_3754.exists() {
        for flag in [2u32, 4u32] {
            let partial = dir.path().join(format!("3754_f{flag}.heic"));
            let r_part = call_attach_style_layers_ffi(&sample_3754, &partial, 7, flag);
            assert_eq!(r_part["status"], json!("attached"), "{r_part}");

            let upgraded = dir.path().join(format!("3754_f{flag}_to_7.heic"));
            let r7 = call_attach_style_layers_ffi(&partial, &upgraded, 7, 7);
            assert_eq!(r7["status"], json!("attached"), "{r7}");
            assert_eq!(r7["textureInference"], json!("native"), "{r7}");
            assert_eq!(r7["personMatteSource"], json!("native-vision"), "{r7}");
            let cnt = r7["peopleCount"].as_u64().unwrap() as usize;
            assert!(cnt >= 1, "expected peopleCount >= 1 on IMG_3754: {r7}");
            let keys: Vec<String> = r7["instanceKeys"]
                .as_array()
                .unwrap()
                .iter()
                .map(|v| v.as_str().unwrap().to_string())
                .collect();
            let up_bytes = std::fs::read(&upgraded).unwrap();
            let rb = verify_heif_with_native_readback(&up_bytes, cnt, &keys)
                .expect("native readback after placeholder upgrade");
            assert_eq!(rb.texture_person_count, cnt);
        }
    }

    // 2) 0005-s2.heic (peopleCount=0 with Vision person matte): must report native-vision.
    let sample_0005 = root.join("../conversions/e-round2-20261212/0005-s2.heic");
    if sample_0005.exists() {
        let out_0005 = dir.path().join("0005_out.heic");
        let rep = call_attach_style_layers_ffi(&sample_0005, &out_0005, 7, 7);
        assert_eq!(rep["status"], json!("attached"), "{rep}");
        assert_eq!(rep["textureInference"], json!("native"), "{rep}");
        assert_eq!(rep["personMatteSource"], json!("native-vision"), "{rep}");
        assert_eq!(rep["peopleCount"], json!(0), "{rep}");
    }

    // 3) Stripped IMG_3265.HEIC (retains unreferenced mdat/ipco bytes from strip_ts3_to_styles2):
    //    direct 7, 2->7, and 2->4->7 must all run Native inference and detect 2 people;
    //    subsequent 7 on finished output must return already-complete.
    let sample_3265 = root.join("iphone-18-pro-live/IMG_3265/IMG_3265.HEIC");
    if sample_3265.exists() {
        let mut s2_3265 = strip_ts3_to_styles2(&std::fs::read(&sample_3265).unwrap())
            .expect("strip IMG_3265 to Styles 2");
        // Clear MakerNote 0x0019 texture bit (0x0020_2000) in the test fixture to match
        // a Styles 2 capture while preserving unreferenced mdat/ipco bytes.
        let s2_meta = isobmff::parse_source_meta(&s2_3265).unwrap();
        let exif_id = s2_meta
            .items
            .iter()
            .find(|i| i.itype == "Exif")
            .unwrap()
            .item_id;
        let exif_ext = s2_meta
            .iloc_entries
            .iter()
            .find(|e| e.item_id == exif_id)
            .unwrap()
            .extents[0];
        let exif_slice = &s2_3265[exif_ext.0 as usize..(exif_ext.0 + exif_ext.1) as usize];
        let mut cleared_exif = exif_slice.to_vec();
        // Big-endian MakerNote tag 0x0019 holds 0x01202022 on IMG_3265; mask off 0x00202000.
        if let Some(p) = cleared_exif
            .windows(4)
            .position(|w| w == [0x01, 0x20, 0x20, 0x22])
        {
            cleared_exif[p..p + 4].copy_from_slice(&[0x01, 0x00, 0x00, 0x22]);
        }
        isobmff_write::replace_item_payload(&mut s2_3265, exif_id, None, &cleared_exif).unwrap();

        let s2_path = dir.path().join("3265_s2.heic");
        std::fs::write(&s2_path, &s2_3265).unwrap();

        // The ordinary conversion entry must agree with the attachment path
        // even though ipco still contains unused semantic matte properties.
        let cfg =
            r#"{"outputMode":"apple","applePhotographicStyles3":true,"inferenceBackend":"apple"}"#;
        let input = s2_path.to_str().unwrap();
        let plan = xdremux_core::pipeline::plan_output(input, cfg);
        assert_eq!(plan["convertible"], true, "{plan}");
        let converted = dir.path().join("3265_pipeline.heic");
        let result =
            xdremux_core::pipeline::run_pipeline(input, converted.to_str().unwrap(), cfg, 0);
        assert_eq!(result["success"], true, "{result}");
        assert_eq!(result["styles3PeopleCount"], 2);
        let duplicate = xdremux_core::pipeline::plan_output(converted.to_str().unwrap(), cfg);
        assert_eq!(duplicate["convertible"], false, "{duplicate}");
        assert_eq!(duplicate["requestSatisfied"], true);

        let s2_2 = dir.path().join("3265_2.heic");
        let s2_24 = dir.path().join("3265_24.heic");
        assert_eq!(
            call_attach_style_layers_ffi(&s2_path, &s2_2, 55, 2)["status"],
            json!("attached")
        );
        assert_eq!(
            call_attach_style_layers_ffi(&s2_2, &s2_24, 55, 4)["status"],
            json!("attached")
        );

        for (tag, src) in [("direct", &s2_path), ("p2", &s2_2), ("p24", &s2_24)] {
            let out = dir.path().join(format!("3265_{tag}_7.heic"));
            let r = call_attach_style_layers_ffi(src, &out, 55, 7);
            assert_eq!(r["status"], json!("attached"), "{tag}: {r}");
            assert_eq!(r["textureInference"], json!("native"), "{tag}: {r}");
            assert_eq!(r["personMatteSource"], json!("native-vision"), "{tag}: {r}");
            assert_eq!(r["peopleCount"], json!(2), "{tag}: {r}");
            let keys: Vec<String> = r["instanceKeys"]
                .as_array()
                .unwrap()
                .iter()
                .map(|v| v.as_str().unwrap().to_string())
                .collect();
            assert_eq!(keys.len(), 2, "{tag}: {r}");
            let out_bytes = std::fs::read(&out).unwrap();
            let rb = verify_heif_with_native_readback(&out_bytes, 2, &keys)
                .expect("readback 3265 upgraded output");
            assert_eq!(rb.texture_person_count, 2);

            let repeat_out = dir.path().join(format!("3265_{tag}_repeat.heic"));
            let r_repeat = call_attach_style_layers_ffi(&out, &repeat_out, 55, 7);
            assert_eq!(
                r_repeat["status"],
                json!("already-complete"),
                "{tag} repeat: {r_repeat}"
            );
        }
    }
}
