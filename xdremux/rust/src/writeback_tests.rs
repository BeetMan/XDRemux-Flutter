use super::*;
use std::ffi::CStr;
use std::path::{Path, PathBuf};

#[test]
fn raster_restore_requires_both_switch_and_rendered_watermark() {
    for restore in [0u8, 1, 2] {
        assert!(!should_restore_raster_watermark(restore, false));
    }
    assert!(!should_restore_raster_watermark(0, true));
    assert!(should_restore_raster_watermark(1, true));
    assert!(should_restore_raster_watermark(2, true));
}

fn call_writeback(
    donor: Option<&Path>,
    returned: &Path,
    output: &Path,
    mode: u8,
    restore: u8,
) -> serde_json::Value {
    let donor_c = donor.map(|p| CString::new(p.to_str().unwrap()).unwrap());
    let returned_c = CString::new(returned.to_str().unwrap()).unwrap();
    let output_c = CString::new(output.to_str().unwrap()).unwrap();
    let ptr = xdremux_writeback_returned_photo(
        donor_c.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
        returned_c.as_ptr(),
        output_c.as_ptr(),
        mode,
        restore,
    );
    assert!(!ptr.is_null(), "writeback returned null report");
    let text = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_owned();
    unsafe { xdremux_free_string(ptr) };
    serde_json::from_str(&text).expect("writeback JSON report")
}

#[test]
fn writeback_requires_a_donor_for_explicit_apple_watermark_restoration() {
    let report = call_writeback(
        None,
        Path::new("returned.heic"),
        Path::new("out.heic"),
        0,
        1,
    );
    assert_eq!(report["outputMode"], "apple");
    assert_eq!(report["requestedRasterWatermark"], true);
    assert_eq!(report["rasterWatermarkRestored"], false);
    assert_eq!(report["success"], false);
    assert!(report["errorMessage"]
        .as_str()
        .unwrap()
        .contains("donor photo"));
}

#[test]
fn writeback_failure_reports_the_request_and_drains_phases_before_retry() {
    let missing = Path::new("missing/returned.heic");
    watermark_codec::record_phase("decode", std::time::Instant::now());
    let report = call_writeback(None, missing, missing, 1, 1);
    assert_eq!(report["success"], false);
    assert_eq!(report["outputValid"], false);
    assert_eq!(report["outputMode"], "oppo");
    assert_eq!(report["requestedRasterWatermark"], true);
    assert_eq!(report["rasterWatermarkRestored"], false);
    assert_eq!(report["watermarkMetadataPreserved"], false);
    assert_eq!(report["restoredOppoEntries"], serde_json::json!([]));
    assert!(report["timingsMs"]["decode"].is_number());

    let retry = call_writeback(None, missing, missing, 0, 0);
    assert_eq!(retry["outputMode"], "apple");
    assert_eq!(retry["requestedRasterWatermark"], false);
    assert_eq!(retry["timingsMs"], serde_json::json!({}));
}

fn mean_abs_diff(a: &[u8], b: &[u8], predicate: impl Fn(u32, u32) -> bool, w: u32) -> f64 {
    let (mut sum, mut count) = (0u64, 0u64);
    for (i, (pa, pb)) in a.chunks_exact(4).zip(b.chunks_exact(4)).enumerate() {
        let x = (i as u32) % w;
        let y = (i as u32) / w;
        if predicate(x, y) {
            for c in 0..3 {
                sum += (pa[c] as i64 - pb[c] as i64).unsigned_abs();
            }
            count += 3;
        }
    }
    if count == 0 {
        0.0
    } else {
        sum as f64 / count as f64
    }
}

fn decode_rgba(path: &Path) -> (u32, u32, Vec<u8>) {
    let bytes = std::fs::read(path).unwrap();
    let img = heif_oxide::decode_bytes(&bytes).expect("decode HEIF output");
    let w = img.width;
    let h = img.height;
    (w, h, img.to_rgba8())
}

#[test]
fn writeback_falls_back_to_exif_only_without_a_container_transform() {
    use isobmff_write::graph_fixture::{
        exif_with_orientation, image, make_graph_heic_with_properties,
    };
    let frame = |exif, transform: Option<Vec<u8>>| {
        let mut primary = image("hvc1", 16, false, vec![]);
        if transform.is_some() {
            primary.assocs.push((4, true));
        }
        make_graph_heic_with_properties(
            &[primary, exif_with_orientation(vec![1], exif)],
            &transform.unwrap_or_default(),
        )
    };
    let donor = frame(6, None);
    let edit = frame(1, Some(isobmff::make_irot_box(3)));
    watermark_codec::check_gain_map_frame(&donor, &edit).unwrap();
    let mirror = frame(6, Some(isobmff::make_imir_box(1)));
    watermark_codec::check_gain_map_frame(&frame(2, None), &mirror).unwrap();
    let upright = frame(1, None);
    let baked = frame(6, Some(isobmff::make_irot_box(0)));
    watermark_codec::check_gain_map_frame(&baked, &baked).unwrap();
    for changed in [mirror, baked, frame(3, None)] {
        let error = watermark_codec::check_gain_map_frame(&upright, &changed).unwrap_err();
        assert!(error.contains("orientations differ"), "{error}");
    }
}

#[test]
fn writeback_checks_storage_grid_and_orientation_even_when_display_sizes_match() {
    use isobmff_write::graph_fixture::{image, make_graph_heic_with_properties};
    let grid = |width, height, turns| {
        let mut primary = image("grid", 0, false, vec![]);
        primary.payload = isobmff::make_grid_box(512, 512, 2, 2, width, height)[8..].to_vec();
        primary.assocs.push((4, true));
        make_graph_heic_with_properties(&[primary], &isobmff::make_irot_box(turns))
    };
    let donor = grid(900, 720, 0);
    watermark_codec::check_gain_map_frame(&donor, &grid(900, 720, 0)).unwrap();
    for turns in [1, 2, 3] {
        let error =
            watermark_codec::check_gain_map_frame(&donor, &grid(900, 720, turns)).unwrap_err();
        assert!(error.contains("orientations differ"), "{error}");
    }
    for cropped in [grid(880, 720, 0), grid(900, 700, 0), grid(720, 900, 1)] {
        let error = watermark_codec::check_gain_map_frame(&donor, &cropped).unwrap_err();
        assert!(error.contains("dimensions differ"), "{error}");
    }
}

#[test]
#[ignore = "requires private writeback fixtures via XDREMUX_WRITEBACK_FIXTURE_DIR"]
fn writeback_cropped_return_cannot_reuse_the_original_gain_map() {
    let root = PathBuf::from(std::env::var("XDREMUX_WRITEBACK_FIXTURE_DIR").unwrap());
    let out = root.join("rust-test-out");
    std::fs::create_dir_all(&out).unwrap();
    let donor = root.join("wm/donor.heic");
    let (width, height, rgba) = decode_rgba(&root.join("wm/returned.heic"));
    let rgb: Vec<u8> = rgba
        .chunks_exact(width as usize * 4)
        .flat_map(|row| row[128 * 4..].chunks_exact(4))
        .flat_map(|px| px[..3].iter().copied())
        .collect();
    drop(rgba);
    let cropped = container_build::build_heic_grid(&rgb, width - 128, height)
        .unwrap()
        .data;
    drop(rgb);
    let image = heif_oxide::decode_bytes(&cropped).unwrap();
    assert_eq!((image.width, image.height), (width - 128, height));
    drop(image);
    let returned = out.join("cropped.heic");
    let target = out.join("cropped-final.heic");
    std::fs::write(&returned, &cropped).unwrap();
    std::fs::write(&target, b"KEEP").unwrap();
    for mode in [1, 0] {
        for restore in [0, 1] {
            let report = call_writeback(Some(&donor), &returned, &target, mode, restore);
            assert_eq!(report["success"], false, "{report}");
            assert!(
                report["errorMessage"]
                    .as_str()
                    .unwrap()
                    .contains("dimensions differ"),
                "{report}"
            );
            assert_eq!(std::fs::read(&target).unwrap(), b"KEEP");
        }
    }
    let report = call_writeback(None, &returned, &target, 0, 0);
    assert_eq!(report["success"], true, "{report}");
    assert_eq!(std::fs::read(&target).unwrap(), cropped);
}

/// Real-sample matrix, opt-in:
/// `XDREMUX_WRITEBACK_FIXTURE_DIR` points to a directory containing
/// `wm/{donor,returned}.heic`, `nowm/{donor,returned}.heic` and
/// `lhdr/{donor,returned}.heic` (LHDR donor has no UHDR gain map).
#[test]
#[ignore = "requires private writeback fixtures via XDREMUX_WRITEBACK_FIXTURE_DIR"]
fn writeback_switch_matrix_on_real_samples() {
    let root = PathBuf::from(
        std::env::var("XDREMUX_WRITEBACK_FIXTURE_DIR").expect("set XDREMUX_WRITEBACK_FIXTURE_DIR"),
    );
    let out_root = root.join("rust-test-out");
    std::fs::create_dir_all(&out_root).unwrap();

    for case in ["wm", "nowm"] {
        let dir = root.join(case);
        let donor_path = dir.join("donor.heic");
        let base_returned_path = dir.join("returned.heic");
        let donor_bytes = std::fs::read(&donor_path).unwrap();
        let donor_has_rendered = container::has_rendered_watermark(&donor_bytes);
        assert_eq!(donor_has_rendered, case == "wm", "{case} donor watermark");

        // For the watermark donor, simulate a Photos filter/edit return whose
        // frame was recoloured and body slightly warmed, so restore-off and
        // restore-on must produce measurably different frame pixels.
        let (dw, dh, mut returned_rgba) = decode_rgba(&base_returned_path);
        let (_, _, donor_rgba) = decode_rgba(&donor_path);
        let picture_rect = container::watermark_frame_picture_rect(&donor_bytes, dw, dh);
        let bands = watermark_codec::detect_frame_bands(&donor_rgba, dw, dh).unwrap_or_default();
        eprintln!("{case} picture_rect={picture_rect:?} bands={bands:?}");
        let is_canvas = move |x: u32, y: u32| {
            if let Some((px, py, pw, ph)) = picture_rect {
                !(x >= px && x < px + pw && y >= py && y < py + ph)
            } else {
                bands.iter().any(|&(y0, y1)| y >= y0 && y < y1)
            }
        };
        let returned_path = out_root.join(format!("{case}-filtered-returned.heic"));
        if case == "wm" {
            for (i, px) in returned_rgba.chunks_exact_mut(4).enumerate() {
                let x = (i as u32) % dw;
                let y = (i as u32) / dw;
                if is_canvas(x, y) {
                    // Strong cool tint on the watermark frame/border.
                    px[0] = (px[0] as u16 / 4) as u8;
                    px[1] = (px[1] as u16 / 2 + 30) as u8;
                    px[2] = (px[2] as u16 * 4 / 5 + 40).min(255) as u8;
                } else {
                    px[0] = (px[0] as u16 * 9 / 10 + 12).min(255) as u8;
                }
            }
            let rgb: Vec<u8> = returned_rgba
                .chunks_exact(4)
                .flat_map(|p| p[..3].iter().copied())
                .collect();
            let filtered = watermark_codec::rewrite_primary_grid_in_place(
                &std::fs::read(&base_returned_path).unwrap(),
                &rgb,
                dw,
                dh,
                false,
            )
            .expect("encode filtered returned grid");
            std::fs::write(&returned_path, &filtered).unwrap();
        } else {
            std::fs::copy(&base_returned_path, &returned_path).unwrap();
        }

        for mode in [0u8, 1] {
            let mut paths = Vec::new();
            for restore in [0u8, 1] {
                let expected_restore = (restore == 1) && donor_has_rendered;
                let out = out_root.join(format!("{case}-m{mode}-r{restore}.heic"));
                let report = call_writeback(Some(&donor_path), &returned_path, &out, mode, restore);
                assert_eq!(report["success"], true, "{report}");
                assert_eq!(report["outputValid"], true, "{report}");
                assert_eq!(report["requestedRasterWatermark"], restore == 1, "{report}");
                assert_eq!(
                    report["rasterWatermarkRestored"], expected_restore,
                    "{report}"
                );
                assert_eq!(report["exifGrafted"], true, "{report}");
                let final_bytes = std::fs::read(&out).unwrap();
                assert!(is_heif_container(&final_bytes));
                if mode == 1 {
                    let donor_names = container::tail_entry_names(&donor_bytes);
                    let mut active = container::tail_entry_names(&final_bytes);
                    active.retain(|name| donor_names.contains(name));
                    assert_eq!(report["restoredOppoEntries"], serde_json::json!(active));
                    if restore == 1 {
                        let second = out_root.join(format!("{case}-second.heic"));
                        let repeat =
                            call_writeback(Some(&out), &returned_path, &second, mode, restore);
                        assert_eq!(repeat["success"], true, "{repeat}");
                        assert_eq!(repeat["restoredOppoEntries"], report["restoredOppoEntries"]);
                    }
                    assert_eq!(
                        report["watermarkMetadataPreserved"],
                        container::has_watermark_entries(&final_bytes),
                        "OPPO metadata flag must reflect the output tail: {report}"
                    );
                    assert_eq!(
                        report["watermarkMetadataPreserved"],
                        container::has_watermark_entries(&donor_bytes)
                    );
                } else {
                    assert_eq!(report["watermarkMetadataPreserved"], false);
                    assert_eq!(report["restoredOppoEntries"], serde_json::json!([]));
                }
                paths.push(out);
            }
            let off_bytes = std::fs::read(&paths[0]).unwrap();
            let on_bytes = std::fs::read(&paths[1]).unwrap();
            if !donor_has_rendered {
                assert_eq!(
                    off_bytes, on_bytes,
                    "{case} mode {mode}: switch changed output"
                );
                continue;
            }
            assert_ne!(off_bytes, on_bytes, "{case} mode {mode}: on/off identical");

            let (rw, rh, _) = decode_rgba(&returned_path);
            let (ow, oh, off_rgba) = decode_rgba(&paths[0]);
            let (_, _, on_rgba) = decode_rgba(&paths[1]);
            assert_eq!((dw, dh), (rw, rh));
            assert_eq!((ow, oh), (dw, dh));

            let rect = picture_rect.unwrap_or((dw / 10, dh / 10, dw * 8 / 10, dh * 8 / 10));
            let (px, py, pw, ph) = rect;
            let in_picture = move |x: u32, y: u32| x >= px && x < px + pw && y >= py && y < py + ph;

            let body_on_vs_off = mean_abs_diff(&on_rgba, &off_rgba, &in_picture, dw);
            let frame_on_vs_donor = mean_abs_diff(&on_rgba, &donor_rgba, &is_canvas, dw);
            let frame_off_vs_donor = mean_abs_diff(&off_rgba, &donor_rgba, &is_canvas, dw);
            let frame_on_vs_returned = mean_abs_diff(&on_rgba, &returned_rgba, &is_canvas, dw);
            let frame_off_vs_returned = mean_abs_diff(&off_rgba, &returned_rgba, &is_canvas, dw);
            eprintln!(
                "{case} mode {mode}: body(on,off)={body_on_vs_off:.2} \
                 frame(on,donor)={frame_on_vs_donor:.2} frame(off,donor)={frame_off_vs_donor:.2} \
                 frame(on,returned)={frame_on_vs_returned:.2} frame(off,returned)={frame_off_vs_returned:.2}"
            );
            // Canvas region: restore-on returns to donor watermark pixels while
            // restore-off keeps the returned picture's (tinted) frame pixels.
            assert!(
                frame_on_vs_donor < 6.0,
                "restored frame far from donor: {frame_on_vs_donor}"
            );
            assert!(
                frame_off_vs_returned < 12.0,
                "off did not keep returned frame: {frame_off_vs_returned}"
            );
            assert!(
                frame_off_vs_donor > 20.0,
                "tint did not separate frame: {frame_off_vs_donor}"
            );
            assert!(
                frame_on_vs_returned > 20.0,
                "on did not replace frame: {frame_on_vs_returned}"
            );
            assert!(
                body_on_vs_off < 8.0,
                "body region changed by restore: {body_on_vs_off}"
            );
        }
    }

    // A published OPPO result can be selected as the next donor. A retry
    // must not replace either input when its target resolves to that file.
    let donor = root.join("nowm/donor.heic");
    let returned = root.join("nowm/returned.heic");
    let passthrough = out_root.join("apple-passthrough.heic");
    let report = call_writeback(None, &returned, &passthrough, 0, 0);
    assert_eq!(report["success"], true, "{report}");
    assert_eq!(report["requestedRasterWatermark"], false);
    let before = std::fs::read(&passthrough).unwrap();
    let rejected = call_writeback(None, &returned, &passthrough, 0, 1);
    assert_eq!(rejected["success"], false);
    assert_eq!(std::fs::read(&passthrough).unwrap(), before);

    let existing = out_root.join("nowm-second.heic");
    let keep = std::fs::read(&existing).unwrap();
    for mode in [0u8, 1] {
        let alias = call_writeback(Some(&existing), &returned, &existing, mode, 0);
        assert!(alias["errorMessage"]
            .as_str()
            .unwrap()
            .contains("donor photo"));
        let alias = call_writeback(Some(&donor), &existing, &existing, mode, 0);
        assert!(alias["errorMessage"]
            .as_str()
            .unwrap()
            .contains("returned photo"));
        assert_eq!(std::fs::read(&existing).unwrap(), keep);
    }

    // LHDR original without a UHDR gain map must fail explicitly and leave
    // any pre-existing target untouched, in both modes and both switch states.
    let lhdr_dir = root.join("lhdr");
    for mode in [0u8, 1] {
        for restore in [0u8, 1] {
            let out = out_root.join(format!("lhdr-m{mode}-r{restore}.heic"));
            std::fs::write(&out, b"previous-target").unwrap();
            let report = call_writeback(
                Some(&lhdr_dir.join("donor.heic")),
                &lhdr_dir.join("returned.heic"),
                &out,
                mode,
                restore,
            );
            assert_eq!(report["success"], false, "{report}");
            assert_eq!(report["outputValid"], false, "{report}");
            assert_eq!(report["rasterWatermarkRestored"], false, "{report}");
            assert_eq!(report["requestedRasterWatermark"], restore == 1, "{report}");
            let msg = report["errorMessage"].as_str().unwrap_or("");
            assert!(
                msg.contains("UHDR gain-map"),
                "unclear LHDR error: {report}"
            );
            assert_eq!(std::fs::read(&out).unwrap(), b"previous-target");

            let missing = out_root.join(format!("lhdr-new-m{mode}-r{restore}.heic"));
            let _ = std::fs::remove_file(&missing);
            let report = call_writeback(
                Some(&lhdr_dir.join("donor.heic")),
                &lhdr_dir.join("returned.heic"),
                &missing,
                mode,
                restore,
            );
            assert_eq!(report["success"], false, "{report}");
            assert!(!missing.exists(), "failed writeback created a target");
        }
    }
}
