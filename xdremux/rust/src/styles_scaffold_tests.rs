use super::*;

#[test]
fn normalize_primary_orientation_preserves_every_other_byte() {
    for bo in [Bo(false), Bo(true)] {
        let absent = exif_fixture(bo);
        assert_eq!(normalize_primary_orientation(&absent).unwrap(), absent);
        for typ in [3, 4] {
            for orientation in 1..=8 {
                let mut input = absent.clone();
                // Replace the first IFD0 field with Orientation, leaving the
                // other directories and opaque payloads untouched.
                let e = 10 + 8 + 2;
                bo.put_u16(&mut input[e..e + 2], 0x0112);
                bo.put_u16(&mut input[e + 2..e + 4], typ);
                bo.put_u32(&mut input[e + 4..e + 8], 1);
                if typ == 3 {
                    bo.put_u16(&mut input[e + 8..e + 10], orientation);
                } else {
                    bo.put_u32(&mut input[e + 8..e + 12], orientation as u32);
                }
                let mut expected = input.clone();
                if typ == 3 {
                    bo.put_u16(&mut expected[e + 8..e + 10], 1);
                } else {
                    bo.put_u32(&mut expected[e + 8..e + 12], 1);
                }
                let output = normalize_primary_orientation(&input).unwrap();
                assert_eq!(output, expected);
                assert_eq!(
                    crate::exif::parse_exif_orientation(&output).unwrap(),
                    crate::exif::ExifOrientation::Normal
                );
                assert_eq!(normalize_primary_orientation(&output).unwrap(), output);
                bo.put_u32(&mut input[e + 4..e + 8], 2);
                assert!(normalize_primary_orientation(&input).is_err());
            }
        }
    }
}

#[test]
fn restore_capture_exif_keeps_capture_gps_and_replaces_render_fields() {
    for bo in [Bo(false), Bo(true)] {
        let original = exif_fixture(bo);
        let mut rendered_color = [0; 2];
        bo.put_u16(&mut rendered_color, 65535);
        let rendered = upsert_exif_field(&original, 0xa001, 3, 1, &rendered_color).unwrap();
        let restored = restore_capture_exif(&original, &rendered, 3072, 4096).unwrap();
        assert_exif_preserved(&original, &restored);
        let prefix = exif_prefix_len(&restored).unwrap();
        let tiff = &restored[prefix..];
        let (_, ifd0) = tiff_header(tiff).unwrap();
        assert_eq!(read_ifd(tiff, bo, ifd0).unwrap().1, 0, "no stale thumbnail");
        let (_, entries, _) = exif_directory(tiff, bo, ifd0).unwrap();
        for (tag, expected) in [(0xa002, 3072), (0xa003, 4096)] {
            let e = entries.iter().find(|e| e.tag == tag).unwrap();
            assert_eq!(bo.u32(entry_bytes(tiff, e).unwrap()), expected);
        }
        let color = entries.iter().find(|e| e.tag == 0xa001).unwrap();
        assert_eq!(bo.u16(entry_bytes(tiff, color).unwrap()), 65535);
        // Portrait marking after restoration must retain the capture fields.
        let marked = set_portrait_custom_rendered(&restored).unwrap();
        let marked = inject_maker_note(&marked, b"Apple test note").unwrap();
        assert_exif_preserved(&original, &marked);
    }
}

fn exif_fixture(bo: Bo) -> Vec<u8> {
    let mut tiff = vec![0; 212];
    tiff[..2].copy_from_slice(if bo.0 { b"MM" } else { b"II" });
    bo.put_u16(&mut tiff[2..4], 42);
    bo.put_u32(&mut tiff[4..8], 8);
    let mut directory = |offset: usize, records: &[(u16, u16, u32, u32)], next| {
        bo.put_u16(&mut tiff[offset..offset + 2], records.len() as u16);
        for (i, &(tag, typ, count, value)) in records.iter().enumerate() {
            let e = offset + 2 + 12 * i;
            bo.put_u16(&mut tiff[e..e + 2], tag);
            bo.put_u16(&mut tiff[e + 2..e + 4], typ);
            bo.put_u32(&mut tiff[e + 4..e + 8], count);
            bo.put_u32(&mut tiff[e + 8..e + 12], value);
        }
        let end = offset + 2 + records.len() * 12;
        bo.put_u32(&mut tiff[end..end + 4], next);
    };
    directory(
        8,
        &[(0x010e, 2, 6, 180), (0x8769, 4, 1, 50), (0x8825, 4, 1, 128)],
        152,
    );
    directory(50, &[(0xa404, 5, 1, 188), (0xcafe, 7, 6, 196)], 0);
    directory(128, &[(0, 1, 4, 0)], 0);
    directory(152, &[(0x0201, 4, 1, 204)], 0);
    tiff[180..186].copy_from_slice(b"hello\0");
    bo.put_u32(&mut tiff[188..192], 3);
    bo.put_u32(&mut tiff[192..196], 2);
    tiff[196..202].copy_from_slice(b"opaque");
    tiff[204..212].copy_from_slice(b"jpegdata");
    let mut exif = b"\0\0\0\x06Exif\0\0".to_vec();
    exif.extend(tiff);
    exif
}

fn assert_exif_preserved(before: &[u8], after: &[u8]) {
    let a = tiff_slice(before).unwrap();
    let b = tiff_slice(after).unwrap();
    let (bo, ifd0) = tiff_header(&a).unwrap();
    let (_, ae, _) = exif_directory(&a, bo, ifd0).unwrap();
    let (_, be, _) = exif_directory(&b, bo, ifd0).unwrap();
    for old in ae.iter().filter(|e| e.tag != 0xa401 && e.tag != 0x927c) {
        let new = be.iter().find(|e| e.tag == old.tag).unwrap();
        assert_eq!(
            (old.typ, old.count, old.payload_offset),
            (new.typ, new.count, new.payload_offset)
        );
        assert_eq!(entry_bytes(&a, old), entry_bytes(&b, new));
    }
    // GPS, thumbnail directory, ASCII, rational, unknown bytes and JPEG data
    // all remain at the same TIFF-relative offsets.
    assert_eq!(&a[128..], &b[128..a.len()]);
    assert_eq!(
        find_ascii_tag(&b, bo, ifd0, 0x010e).as_deref(),
        Some("hello")
    );
}

#[test]
fn custom_rendered_insert_update_le_be_preserves_digital_zoom_and_offsets() {
    for bo in [Bo(false), Bo(true)] {
        let original = exif_fixture(bo);
        let inserted = set_portrait_custom_rendered(&original).unwrap();
        assert_exif_preserved(&original, &inserted);
        let prefix = exif_prefix_len(&inserted).unwrap();
        let (_, entries, _) = exif_directory(&inserted[prefix..], bo, 8).unwrap();
        let e = entries.iter().find(|e| e.tag == 0xa401).unwrap();
        assert_eq!((e.typ, e.count), (3, 1));
        assert_eq!(bo.u16(entry_bytes(&inserted[prefix..], e).unwrap()), 9);
        assert_eq!(set_portrait_custom_rendered(&inserted).unwrap(), inserted);
        // Existing incorrectly typed CustomRendered must be replaced, not duplicated.
        let mut wrong = inserted.clone();
        bo.put_u16(
            &mut wrong[prefix + e.value_field_pos - 6..prefix + e.value_field_pos - 4],
            4,
        );
        bo.put_u32(
            &mut wrong[prefix + e.value_field_pos..prefix + e.value_field_pos + 4],
            1,
        );
        assert_eq!(set_portrait_custom_rendered(&wrong).unwrap(), inserted);
    }
}

#[test]
fn portrait_then_styles_preserves_complete_live_maker_note_byte_exact() {
    for bo in [Bo(false), Bo(true)] {
        let source = exif_fixture(bo);
        let marked = set_portrait_custom_rendered(&source).unwrap();
        let portrait =
            inject_maker_note(&marked, crate::portrait_consts::PORTRAIT_MAKER_NOTE).unwrap();
        let composed = compose_styles_maker_note(&portrait).unwrap();
        assert_eq!(composed, crate::portrait_consts::PORTRAIT_MAKER_NOTE);
        // A complete valid directory need not be sorted to remain byte-exact.
        let mut unsorted = composed.clone();
        let first = unsorted[16..28].to_vec();
        let last = unsorted[700..712].to_vec();
        unsorted[16..28].copy_from_slice(&last);
        unsorted[700..712].copy_from_slice(&first);
        assert_eq!(
            merge_styles_note(&unsorted, &build_maker_note()).unwrap(),
            unsorted
        );
        let output = inject_maker_note(&portrait, &composed).unwrap();
        assert_exif_preserved(&source, &output);
        let tiff = tiff_slice(&output).unwrap();
        let (_, entries, _) = exif_directory(&tiff, bo, 8).unwrap();
        let note = entry_bytes(&tiff, entries.iter().find(|e| e.tag == 0x927c).unwrap()).unwrap();
        assert_eq!(note, crate::portrait_consts::PORTRAIT_MAKER_NOTE);
        assert_eq!(read_ifd(note, Bo(true), 14).unwrap().0.len(), 58);
        let custom = entries.iter().find(|e| e.tag == 0xa401).unwrap();
        assert_eq!(bo.u16(entry_bytes(&tiff, custom).unwrap()), 9);
    }
}

fn incomplete_note(bo: Bo) -> Vec<u8> {
    let mut note = b"Apple iOS\0\0\x01".to_vec();
    note.extend(if bo.0 { b"MM" } else { b"II" });
    note.resize(68, 0); // count + four entries + next pointer
    bo.put_u16(&mut note[14..16], 4);
    let fields: &[(u16, u16, &[u8])] = &[
        (43, 2, b"12345678-1234-4234-8234-123456789ABC\0"),
        (0xbeef, 2, b"unknown ASCII payload\0"),
        (0xcafe, 16, b"12345678"), // Apple LONG8, not inline in this classic IFD
        (0xcaff, 10, b"12345678"), // signed rational; bytes retain the original byte order
    ];
    for (i, &(tag, typ, bytes)) in fields.iter().enumerate() {
        let p = 16 + i * 12;
        bo.put_u16(&mut note[p..p + 2], tag);
        bo.put_u16(&mut note[p + 2..p + 4], typ);
        bo.put_u32(
            &mut note[p + 4..p + 8],
            bytes.len() as u32 / type_size(typ).unwrap() as u32,
        );
        let offset = note.len() as u32;
        bo.put_u32(&mut note[p + 8..p + 12], offset);
        note.extend(bytes);
    }
    note
}

#[test]
fn zero_padding_allows_opaque_note_growth_without_payload_relocation() {
    for bo in [Bo(false), Bo(true)] {
        let mut note = incomplete_note(bo);
        bo.put_u16(&mut note[30..32], 7);
        let (entries, _) = read_ifd(&note, bo, 14).unwrap();
        note.splice(68..68, [0; 24]);
        for entry in entries {
            bo.put_u32(
                &mut note[entry.value_field_pos..entry.value_field_pos + 4],
                entry.payload_offset.unwrap() + 24,
            );
        }
        let (original, _) = read_ifd(&note, bo, 14).unwrap();
        let output = merge_styles_note(&note, &build_maker_note()).unwrap();
        let (merged, _) = read_ifd(&output, bo, 14).unwrap();
        for old in original {
            let new = merged.iter().find(|e| e.tag == old.tag).unwrap();
            assert_eq!(old.payload_offset, new.payload_offset);
            assert_eq!(entry_bytes(&note, &old), entry_bytes(&output, new));
        }
        assert_eq!(
            merge_styles_note(&output, &build_maker_note()).unwrap(),
            output
        );
    }
}

#[test]
fn self_relative_plist_fields_preserve_bytes_and_unknown_tag_identity() {
    for bo in [Bo(false), Bo(true)] {
        let mut note = incomplete_note(bo);
        let mut writer = crate::styles_bplist::BplistWriter::new();
        let key = writer.add_str("unknown");
        let value = writer.add_real(1.25);
        let top = writer.add_dict(&[(key, value)]);
        let plist = writer.finish(top);
        let pos = 28;
        bo.put_u16(&mut note[pos + 2..pos + 4], 7);
        bo.put_u32(&mut note[pos + 4..pos + 8], plist.len() as u32);
        let offset = note.len() as u32;
        bo.put_u32(&mut note[pos + 8..pos + 12], offset);
        note.extend(plist);
        let (old, _) = read_ifd(&note, bo, 14).unwrap();
        let output = merge_styles_note(&note, &build_maker_note()).unwrap();
        let (new, _) = read_ifd(&output, bo, 14).unwrap();
        for entry in old {
            let merged = new.iter().find(|e| e.tag == entry.tag).unwrap();
            assert_eq!((entry.typ, entry.count), (merged.typ, merged.count));
            assert_eq!(entry_bytes(&note, &entry), entry_bytes(&output, merged));
        }
    }
}

#[test]
#[ignore = "requires public libultrahdr Apple JPEG fixtures via XDREMUX_APPLE_JPEG_FIXTURES"]
fn apple_jpeg_reference_notes_preserve_every_original_tag() {
    let root = std::env::var("XDREMUX_APPLE_JPEG_FIXTURES").expect("set fixture directory");
    for name in ["apple_gainmap_old.jpg", "apple_gainmap_new.jpg"] {
        let jpeg = std::fs::read(std::path::Path::new(&root).join(name)).unwrap();
        let tiff = crate::uhdr_jpeg::extract_exif_tiff(&jpeg).unwrap();
        let mut exif = vec![0; 4];
        exif.extend(tiff);
        let prefix = exif_prefix_len(&exif).unwrap();
        let tiff = &exif[prefix..];
        let (bo, ifd0) = tiff_header(tiff).unwrap();
        let (_, entries, _) = exif_directory(tiff, bo, ifd0).unwrap();
        let note = entry_bytes(tiff, entries.iter().find(|e| e.tag == 0x927c).unwrap()).unwrap();
        let output = compose_styles_maker_note(&exif).unwrap();
        let bo = Bo(true);
        let (old, _) = read_ifd(note, bo, 14).unwrap();
        let (new, _) = read_ifd(&output, bo, 14).unwrap();
        assert_eq!(old.len(), 51);
        assert_eq!(new.len(), 52);
        for entry in old {
            let merged = new.iter().find(|e| e.tag == entry.tag).unwrap();
            assert_eq!((entry.typ, entry.count), (merged.typ, merged.count));
            assert_eq!(entry_bytes(note, &entry), entry_bytes(&output, merged));
        }
        assert_eq!(
            merge_styles_note(&output, &build_maker_note()).unwrap(),
            output
        );
    }
}

#[test]
fn incomplete_apple_note_merge_le_be_preserves_uuid_and_note_relative_payloads() {
    for bo in [Bo(false), Bo(true)] {
        let note = incomplete_note(bo);
        let out = merge_styles_note(&note, &build_maker_note()).unwrap();
        let (old, _) = read_ifd(&note, bo, 14).unwrap();
        let (new, _) = read_ifd(&out, bo, 14).unwrap();
        assert_eq!(new.len(), 5);
        for e in old {
            let merged = new.iter().find(|n| n.tag == e.tag).unwrap();
            assert_eq!(entry_bytes(&note, &e), entry_bytes(&out, merged));
            assert_eq!(merged.payload_offset, e.payload_offset.map(|o| o + 12));
        }
        assert!(new.iter().any(|e| {
            e.tag == 84
                && e.typ == 7
                && e.count as usize == build_tag84_bplist(&smart_style_default_flags()).len()
        }));
        assert_eq!(merge_styles_note(&out, &build_maker_note()).unwrap(), out);
    }
}

#[test]
fn apple_merge_adds_missing_uuid_and_rejects_unparseable_flags() {
    for bo in [Bo(false), Bo(true)] {
        let mut note = incomplete_note(bo);
        bo.put_u16(&mut note[16..18], 44); // no existing UUID
        let out = merge_styles_note(&note, &build_maker_note()).unwrap();
        let (entries, _) = read_ifd(&out, bo, 14).unwrap();
        assert_eq!(entries.len(), 6);
        assert!(entries
            .iter()
            .any(|e| e.tag == 43 && e.typ == 2 && e.count == 37));
        // A tag-84 dictionary that no longer parses must be refused, not
        // silently overwritten with the template (plan 0.5.0-D1.2): the old
        // behavior repaired any byte damage by replacing the whole state.
        let flags = entries.iter().find(|e| e.tag == 84).unwrap();
        let mut wrong_flags = out.clone();
        // Corrupt the bplist trailer's offset-size field (payload end - 26):
        // the dictionary can no longer be parsed at all.
        let trailer_at = flags.payload_offset.unwrap() as usize + flags.count as usize - 26;
        wrong_flags[trailer_at] = 9;
        let error = merge_styles_note(&wrong_flags, &build_maker_note()).unwrap_err();
        assert!(error.contains("tag 84"), "got: {error}");
    }
}

#[test]
fn tag84_dict_merge_preserves_user_values_and_adds_only_missing_keys() {
    use crate::styles_bplist::PlistValue;
    // A native edited state (keys 0-7, real adjustments) survives merging:
    // values and order kept, missing required keys appended with defaults.
    let edited: Vec<(String, PlistValue)> = vec![
        ("0".into(), PlistValue::Int(1)),
        ("1".into(), PlistValue::Real(0.830901287553649)),
        ("2".into(), PlistValue::Real(0.5939914163090139)),
        ("3".into(), PlistValue::Real(1.0)),
        ("4".into(), PlistValue::Int(4)),
        ("5".into(), PlistValue::Int(0)),
        ("6".into(), PlistValue::Int(4)),
        ("7".into(), PlistValue::Int(0)),
        ("x".into(), PlistValue::Str("keep".into())),
    ];
    let merged = merge_tag84_flags(&edited);
    assert_eq!(merged.len(), edited.len() + 5); // keys 8..12 appended
    assert_eq!(&merged[..edited.len()], edited.as_slice());
    let defaults = smart_style_default_flags();
    for key in ["8", "9", "10", "11", "12"] {
        let expected = defaults.iter().find(|(k, _)| k == key).unwrap();
        assert_eq!(merged.iter().find(|(k, _)| k == key).unwrap(), expected);
    }
    assert!(tag84_has_required_keys(&merged));
    assert!(!tag84_has_required_keys(&edited));
    // The merged dictionary round-trips through the bplist reader.
    let bytes = build_tag84_bplist(&merged);
    assert_eq!(crate::styles_bplist::read_dict(&bytes).unwrap(), merged);
}

#[test]
fn incomplete_opaque_note_expansion_fails_closed_but_complete_note_stays_exact() {
    for bo in [Bo(false), Bo(true)] {
        let typed = incomplete_note(bo);
        let mut opaque = typed.clone();
        bo.put_u16(&mut opaque[30..32], 7); // unknown out-of-line UNDEFINED
        let error = merge_styles_note(&opaque, &build_maker_note()).unwrap_err();
        assert!(error.contains("unknown out-of-line UNDEFINED"));
        let mut complete = merge_styles_note(&typed, &build_maker_note()).unwrap();
        let (entries, _) = read_ifd(&complete, bo, 14).unwrap();
        let unknown = entries.iter().find(|e| e.tag == 0xbeef).unwrap();
        bo.put_u16(
            &mut complete[unknown.value_field_pos - 6..unknown.value_field_pos - 4],
            7,
        );
        assert_eq!(
            merge_styles_note(&complete, &build_maker_note()).unwrap(),
            complete
        );
    }
}

#[test]
fn apple_note_rejects_ifd8_directory_pointers_le_be() {
    for bo in [Bo(false), Bo(true)] {
        let typed = incomplete_note(bo);
        let complete = merge_styles_note(&typed, &build_maker_note()).unwrap();
        for mut note in [typed, complete] {
            let (entries, _) = read_ifd(&note, bo, 14).unwrap();
            let entry = entries.iter().find(|e| e.tag == 0xcafe).unwrap();
            let payload = entry.payload_offset.unwrap() as usize;
            let child_offset = note.len() as u64;
            let pointer = if bo.0 {
                child_offset.to_be_bytes()
            } else {
                child_offset.to_le_bytes()
            };
            note[payload..payload + 8].copy_from_slice(&pointer);
            note.extend_from_slice(&[0; 6]); // empty child IFD
            bo.put_u16(
                &mut note[entry.value_field_pos - 6..entry.value_field_pos - 4],
                18,
            );
            assert!(merge_styles_note(&note, &build_maker_note()).is_err());
        }
    }
}

#[test]
fn styles_only_non_apple_note_still_uses_two_tag_scaffold() {
    let source = inject_maker_note(&exif_fixture(Bo(false)), b"OPPO source note").unwrap();
    let note = compose_styles_maker_note(&source).unwrap();
    let (entries, _) = read_ifd(&note, Bo(true), 14).unwrap();
    assert_eq!(entries.iter().map(|e| e.tag).collect::<Vec<_>>(), [43, 84]);
    assert_eq!(
        entry_bytes(&note, &entries[1]).unwrap().len(),
        build_tag84_bplist(&smart_style_default_flags()).len()
    );
}

/// IMG_0015 regression (plan 0.5.0-D1.4): the native note has 56 entries,
/// no tag 84, no zero padding before the first payload (directory ends
/// exactly where payloads start), and out-of-line UNDEFINED payloads that
/// cannot be proven relocatable. Merging must refuse explicitly — never
/// drop a field to make room — and this test prints which payloads block
/// relocation so the refusal stays diagnosable.
///
/// ```sh
/// XDREMUX_IMG0015_SAMPLE="../test-media/conversions/16e-examples/原图/IMG_0015/IMG_0015.HEIC" \
///   cargo test -p xdremux-core --lib img0015_maker_note -- --ignored --nocapture
/// ```
#[test]
#[ignore = "needs XDREMUX_IMG0015_SAMPLE"]
fn img0015_maker_note_blockers_are_named_and_merge_refuses() {
    let sample = std::env::var("XDREMUX_IMG0015_SAMPLE").expect("set XDREMUX_IMG0015_SAMPLE");
    let data = std::fs::read(&sample).unwrap();
    let exif = crate::isobmff_write::read_exif_payload(&data)
        .unwrap()
        .expect("exif payload");
    let prefix = exif_prefix_len(&exif).unwrap();
    let tiff = &exif[prefix..];
    let (bo, ifd0) = tiff_header(tiff).unwrap();
    let (_, entries, _) = exif_directory(tiff, bo, ifd0).unwrap();
    let note = entry_bytes(tiff, entries.iter().find(|e| e.tag == 0x927c).unwrap())
        .unwrap()
        .to_vec();
    let note_bo = match note.get(12..14) {
        Some(b"MM") => Bo(true),
        Some(b"II") => Bo(false),
        _ => panic!("unexpected MakerNote byte order"),
    };
    let (note_entries, _) = read_ifd(&note, note_bo, 14).unwrap();
    let old_end = 16 + note_entries.len() * 12 + 4;
    let first_payload = note_entries
        .iter()
        .filter_map(|e| e.payload_offset)
        .min()
        .unwrap_or(0);
    let has_tag84 = note_entries.iter().any(|e| e.tag == 84);
    eprintln!(
        "IMG_0015 note: {} entries, dir_end={old_end}, first_payload={first_payload}, has_tag84={has_tag84}",
        note_entries.len()
    );
    for entry in &note_entries {
        if entry.typ == 7 && entry.payload_offset.is_some() {
            let payload = entry_bytes(&note, entry).unwrap();
            eprintln!(
                " tag {} (0x{:04x}) {}B relocatable={}",
                entry.tag,
                entry.tag,
                payload.len(),
                crate::apple_note_payload::relocatable(entry.tag, payload)
            );
        }
    }
    let error = compose_styles_maker_note(&exif).unwrap_err();
    eprintln!("merge refused with: {error}");
    assert!(
        error.contains("unknown out-of-line UNDEFINED"),
        "expected the fail-closed refusal, got: {error}"
    );
}

#[test]
fn metadata_rejects_invalid_headers_directories_and_payload_bounds() {
    for bytes in [
        vec![],
        vec![0; 3],
        vec![255; 16],
        b"\0\0\0\0XX\0\0\0\0\0\0".to_vec(),
    ] {
        assert!(set_portrait_custom_rendered(&bytes).is_err());
        assert!(inject_maker_note(&bytes, b"note").is_err());
    }
    for bo in [Bo(false), Bo(true)] {
        let source = exif_fixture(bo);
        for pos in [14, 32, 70] {
            // IFD0 count/Exif pointer, Exif payload offset
            let mut bad = source.clone();
            bad[pos..pos + 4].fill(255);
            assert!(set_portrait_custom_rendered(&bad).is_err());
        }
        let note = incomplete_note(bo);
        for pos in [14, 24, 50] {
            // count, UUID offset, unsupported next IFD
            let mut bad = note.clone();
            bad[pos..pos + 2].fill(255);
            assert!(merge_styles_note(&bad, &build_maker_note()).is_err());
        }
        let mut unsupported = note;
        bo.put_u16(&mut unsupported[42..44], 99);
        assert!(merge_styles_note(&unsupported, &build_maker_note()).is_err());
    }
}

#[test]
fn inject_maker_note_renames_duplicate_927c_entries() {
    // Huawei cameras (e.g. Mate 70 Pro) can emit several 0x927c entries;
    // the Apple MakerNote insert must not fail on the duplicates and the
    // surplus vendor entries must be renamed so ImageIO cannot overwrite
    // the Apple MakerNote afterwards.
    for bo in [Bo(false), Bo(true)] {
        let mut tiff = vec![0u8; 128];
        tiff[..2].copy_from_slice(if bo.0 { b"MM" } else { b"II" });
        bo.put_u16(&mut tiff[2..4], 42);
        bo.put_u32(&mut tiff[4..8], 8);
        // IFD0: only the ExifIFD pointer.
        bo.put_u16(&mut tiff[8..10], 1);
        bo.put_u16(&mut tiff[10..12], 0x8769);
        bo.put_u16(&mut tiff[12..14], 4);
        bo.put_u32(&mut tiff[14..18], 1);
        bo.put_u32(&mut tiff[18..22], 30);
        bo.put_u32(&mut tiff[22..26], 0);
        // ExifIFD: three 0x927c entries (undefined, 8 bytes at offset 96).
        let exif_ifd = 30;
        bo.put_u16(&mut tiff[exif_ifd..exif_ifd + 2], 3);
        for i in 0..3u32 {
            let e = exif_ifd + 2 + 12 * i as usize;
            bo.put_u16(&mut tiff[e..e + 2], 0x927c);
            bo.put_u16(&mut tiff[e + 2..e + 4], 7);
            bo.put_u32(&mut tiff[e + 4..e + 8], 8);
            bo.put_u32(&mut tiff[e + 8..e + 12], 96);
        }
        bo.put_u32(&mut tiff[exif_ifd + 2 + 36..exif_ifd + 2 + 40], 0);
        tiff[96..104].copy_from_slice(b"ven\0data");
        let mut exif = b"\0\0\0\x06Exif\0\0".to_vec();
        exif.extend(tiff);

        let injected = inject_maker_note(&exif, b"apple").unwrap();
        let prefix = exif_prefix_len(&injected).unwrap();
        let out_tiff = &injected[prefix..];
        let (_, ifd0) = tiff_header(out_tiff).unwrap();
        let (_, entries, _) = exif_directory(out_tiff, bo, ifd0).unwrap();
        let apple = entries
            .iter()
            .find(|e| e.tag == 0x927c)
            .expect("Apple MakerNote");
        assert_eq!(entry_bytes(out_tiff, apple).unwrap(), b"apple");
        for tag in [0x927du16, 0x927e] {
            let renamed = entries
                .iter()
                .find(|e| e.tag == tag)
                .expect("renamed duplicate");
            assert_eq!(entry_bytes(out_tiff, renamed).unwrap(), b"ven\0data");
        }
    }
}
