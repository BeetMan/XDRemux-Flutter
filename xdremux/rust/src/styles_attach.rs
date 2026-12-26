//! Photographic Styles attach — bring the 2023 styles + PS3 (texture_styles +
//! 12 semantic part mattes + Apple maker note) contract to ANY HEIC/HEIF
//! input, not just OPPO ProXDR conversions.
//!
//! Routing semantics (see docs/research/styles-upstream-logic-comparison.md):
//! - non-Apple HEIC (no 2023 styles item): inject the styles item (identity
//!   state), texture_styles, the 12 matte placeholders, and merge the Apple
//!   maker note (the X-probe proved its absence removes every style entry).
//! - Apple HEIC with styles but no PS3 contract: add only what is missing;
//!   the native styles payload is never overwritten.
//! - files already carrying the full contract: untouched.
//!
//! SDR captures (no tmap) are handled: references degrade to [primary].

use crate::apple_texture::TextureInferenceMode;
use crate::isobmff;
use crate::isobmff_write::replace_item_payload;
use crate::semantic_mattes::inject_semantic_mattes_with;
use crate::styles_native::{build_style_metadata_with, StyleStateOverride};
use crate::styles_scaffold::compose_styles_maker_note;
use crate::texture_styles::{
    apply_styles3_texture_with_contour, has_active_semantic_mattes, inject_texture_styles,
    inject_uri_metadata_item, inspect_existing_styles3_state, strip_items_from_heif,
    ExistingStyles3State, TEXTURE_STYLES_URI,
};

pub const STYLES_URI: &str = "tag:apple.com,2023:photo:metadata:styles";
pub const MATTE_MARK_URN: &str = "tag:apple.com,2026:photo:aux:semanticnosematte";

/// Drop the source MakerNote from a bare TIFF so the styles scaffold can
/// compose a fresh, complete Apple note.
///
/// Sources otherwise fail the Exif rewrite in one of two ways: a foreign note
/// (Huawei writes `0x927c` twice, which the upsert rejects as a duplicate) or
/// a partial Apple note carrying an opaque out-of-line UNDEFINED payload that
/// the expander cannot relocate.
pub fn strip_note_from_tiff(tiff: &[u8]) -> Vec<u8> {
    let mut payload = Vec::with_capacity(tiff.len() + 10);
    payload.extend_from_slice(&6u32.to_be_bytes());
    payload.extend_from_slice(b"Exif\0\0");
    payload.extend_from_slice(tiff);
    match upsert_maker_note_in_tiff(&payload, b"") {
        Ok(stripped) if stripped.len() > 10 && &stripped[4..10] == b"Exif\0\0" => {
            stripped[10..].to_vec()
        }
        _ => tiff.to_vec(),
    }
}

/// TIFF payload of a container's Exif item, with the `Exif\0\0` preamble
/// stripped. Full re-encodes carry this forward so the output keeps the
/// original capture metadata (date, GPS, camera).
pub fn extract_exif_tiff(data: &[u8]) -> Option<Vec<u8>> {
    let parsed = isobmff::parse_source_meta(data).ok()?;
    let item = parsed.items.iter().find(|i| i.itype == "Exif")?;
    let payload = item_payload_bytes(data, &parsed, item.item_id)?;
    let tiff = exif_tiff_bytes(&payload);
    Some(strip_note_from_tiff(tiff))
}

/// TIFF bytes inside an HEIF Exif item.
///
/// Writers use a 4-byte offset, sometimes followed by `Exif\0\0`. Huawei HDR
/// stores offset 0 and puts the TIFF (`II*`/`MM*`) in the next four bytes.
/// The offset value itself does not point at the header, so both bases are
/// tried. Callers that wrap a TIFF again need the bare header, not the
/// offset field.
pub(crate) fn exif_tiff_bytes(payload: &[u8]) -> &[u8] {
    if payload.len() > 10 && &payload[4..10] == b"Exif\0\0" {
        return &payload[10..];
    }
    if payload.len() > 6 && &payload[..6] == b"Exif\0\0" {
        return &payload[6..];
    }
    if payload.starts_with(b"II") || payload.starts_with(b"MM") {
        return payload;
    }
    if payload.len() >= 8 {
        let offset = u32::from_be_bytes([payload[0], payload[1], payload[2], payload[3]]) as usize;
        let mut starts = vec![offset];
        if let Some(next) = offset.checked_add(4) {
            starts.push(next);
        }
        for start in starts {
            if payload
                .get(start..start + 2)
                .is_some_and(|mark| mark == b"II" || mark == b"MM")
            {
                return &payload[start..];
            }
        }
    }
    payload
}

#[derive(Debug, Clone, PartialEq)]
pub struct AttachReport {
    /// "attached" | "already-complete"
    pub status: &'static str,
    pub added: Vec<&'static str>,
    /// "native" | "standard" | "none"
    pub texture_inference: &'static str,
    /// "huawei-contour" | "native-vision" | "standard-placeholder" | "none"
    pub person_matte_source: &'static str,
    pub people_count: usize,
    pub instance_keys: Vec<String>,
}

fn has_bytes(data: &[u8], needle: &str) -> bool {
    let n = needle.as_bytes();
    data.windows(n.len()).any(|w| w == n)
}

pub(crate) fn find_item(parsed: &isobmff::ParsedMeta, uri: &str) -> Option<u32> {
    parsed
        .items
        .iter()
        .find(|i| i.raw_infe.windows(uri.len()).any(|w| w == uri.as_bytes()))
        .map(|i| i.item_id)
}

/// Read an item payload (construction 0 from mdat / 1 from idat).
pub(crate) fn item_payload_bytes(
    data: &[u8],
    parsed: &isobmff::ParsedMeta,
    item_id: u32,
) -> Option<Vec<u8>> {
    let loc = parsed.iloc_entries.iter().find(|e| e.item_id == item_id)?;
    match loc.construction_method & 0xF {
        0 => {
            // Multi-extent items (e.g. Huawei Exif) concatenate in order.
            let mut blob = Vec::new();
            for &(off, len) in &loc.extents {
                blob.extend_from_slice(data.get(off as usize..(off + len) as usize)?);
            }
            Some(blob)
        }
        1 => {
            let top = isobmff::parse_boxes(data, 0, data.len());
            let meta = top.iter().find(|b| b.btype == *b"meta")?;
            let idat = isobmff::parse_boxes(data, meta.data_start + 4, meta.data_end)
                .into_iter()
                .find(|b| b.btype == *b"idat")?;
            let blob = &data[idat.data_start..idat.data_end];
            let (off, len) = *loc.extents.first()?;
            Some(blob.get(off as usize..(off + len) as usize)?.to_vec())
        }
        _ => None,
    }
}

const EXIF_TYPE_SIZES: [usize; 13] = [0, 1, 1, 2, 4, 8, 1, 1, 0, 4, 8, 4, 8]; // TIFF: 7=UNDEFINED(1B/ct), 11=FLOAT(4), 12=DOUBLE(8)

struct TiffIfd {
    entries: Vec<(u16, u16, u32, [u8; 4])>, // (tag, typ, count, value_field)
    next: u32,
    block_len: usize, // 2 + entries*12 + 4
}

fn read_tiff_ifd(tiff: &[u8], be: bool, off: usize) -> Option<TiffIfd> {
    let rd_u16 = |b: &[u8]| {
        if be {
            u16::from_be_bytes([b[0], b[1]])
        } else {
            u16::from_le_bytes([b[0], b[1]])
        }
    };
    let rd_u32 = |b: &[u8]| {
        if be {
            u32::from_be_bytes([b[0], b[1], b[2], b[3]])
        } else {
            u32::from_le_bytes([b[0], b[1], b[2], b[3]])
        }
    };
    if off + 2 > tiff.len() {
        return None;
    }
    let n = rd_u16(&tiff[off..off + 2]) as usize;
    if off + 2 + n * 12 + 4 > tiff.len() {
        return None;
    }
    let mut entries = Vec::with_capacity(n);
    for i in 0..n {
        let e = off + 2 + i * 12;
        let tag = rd_u16(&tiff[e..e + 2]);
        let typ = rd_u16(&tiff[e + 2..e + 4]);
        let cnt = rd_u32(&tiff[e + 4..e + 8]);
        let mut vf = [0u8; 4];
        vf.copy_from_slice(&tiff[e + 8..e + 12]);
        entries.push((tag, typ, cnt, vf));
    }
    let next = rd_u32(&tiff[off + 2 + n * 12..off + 6 + n * 12]);
    Some(TiffIfd {
        entries,
        next,
        block_len: 2 + n * 12 + 4,
    })
}

fn tiff_entry_value<'a>(
    tiff: &'a [u8],
    be: bool,
    typ: u16,
    count: u32,
    value_field: &'a [u8; 4],
) -> Option<&'a [u8]> {
    let size = *EXIF_TYPE_SIZES.get(typ as usize)?;
    let len = size.checked_mul(count as usize)?;
    if len <= 4 {
        Some(&value_field[..len])
    } else {
        let off = if be {
            u32::from_be_bytes(*value_field) as usize
        } else {
            u32::from_le_bytes(*value_field) as usize
        };
        tiff.get(off..off.checked_add(len)?)
    }
}

fn wr_u16(out: &mut Vec<u8>, be: bool, v: u16) {
    if be {
        out.extend_from_slice(&v.to_be_bytes());
    } else {
        out.extend_from_slice(&v.to_le_bytes());
    }
}

fn wr_u32(out: &mut Vec<u8>, be: bool, v: u32) {
    if be {
        out.extend_from_slice(&v.to_be_bytes());
    } else {
        out.extend_from_slice(&v.to_le_bytes());
    }
}

/// Insert or update the MakerNote (0x927c) entry in the Exif TIFF with
/// `note`, rebuilding the TIFF (IFD0 + chained IFDs + ExifIFD + data area).
/// `note` may be empty to REMOVE the MakerNote entry entirely.
fn upsert_maker_note_in_tiff(exif_payload: &[u8], note: &[u8]) -> Result<Vec<u8>, String> {
    let prefix = 10usize; // 4-byte length word + "Exif\0\0"
    if exif_payload.len() < prefix + 8 {
        return Err("Exif payload too short".into());
    }
    let tiff = &exif_payload[prefix..];
    let be = tiff[0] == b'M';
    if tiff[2..4] != [0, 42] {
        return Err("bad TIFF magic".into());
    }
    let ifd0_off = if be {
        u32::from_be_bytes(tiff[4..8].try_into().unwrap()) as usize
    } else {
        u32::from_le_bytes(tiff[4..8].try_into().unwrap()) as usize
    };
    let ifd0 = read_tiff_ifd(tiff, be, ifd0_off).ok_or("IFD0 out of bounds")?;
    let exif_ptr = ifd0
        .entries
        .iter()
        .find(|e| e.0 == 0x8769)
        .ok_or("no ExifIFD pointer")?;
    let exif_off = if be {
        u32::from_be_bytes(exif_ptr.3) as usize
    } else {
        u32::from_le_bytes(exif_ptr.3) as usize
    };
    let exif_ifd = read_tiff_ifd(tiff, be, exif_off).ok_or("ExifIFD out of bounds")?;

    let mut chain: Vec<TiffIfd> = Vec::new();
    let mut next = ifd0.next;
    let mut guard = 0;
    while next != 0 {
        guard += 1;
        if guard > 8 {
            return Err("TIFF IFD chain too long".into());
        }
        let ifd = read_tiff_ifd(tiff, be, next as usize).ok_or("chained IFD out of bounds")?;
        next = ifd.next;
        chain.push(ifd);
    }

    // ExifIFD entries; the MakerNote entry gets an explicit value override
    // (Some(note)), everything else reads its value from the source TIFF.
    let mut exif_entries: Vec<(u16, u16, u32, [u8; 4], Option<Vec<u8>>)> = exif_ifd
        .entries
        .iter()
        .map(|(t, ty, c, vf)| (*t, *ty, *c, *vf, None))
        .collect();
    if let Some(e) = exif_entries.iter_mut().find(|e| e.0 == 0x927c) {
        e.2 = note.len() as u32;
        e.4 = Some(note.to_vec());
    } else {
        exif_entries.push((0x927c, 7, note.len() as u32, [0; 4], Some(note.to_vec())));
    }
    // drop any additional MakerNote entries (vendors write duplicates)
    exif_entries.retain(|e| e.0 != 0x927c || e.4.is_some());

    // layout: header(8) + IFD0 + chain... + ExifIFD + data
    let ifd0_block = 2 + ifd0.entries.len() * 12 + 4;
    let mut chain_offs: Vec<u32> = Vec::new();
    let mut cur = 8 + ifd0_block;
    for ifd in &chain {
        chain_offs.push(cur as u32);
        cur += ifd.block_len;
    }
    let exif_new_off = cur as u32;
    cur += 2 + exif_entries.len() * 12 + 4;
    let data_start = cur;

    let mut out: Vec<u8> = Vec::new();
    let mut data_area: Vec<u8> = Vec::new();
    out.extend_from_slice(&tiff[..8]); // endian + magic + IFD0 offset

    // IFD0 (ExifIFD pointer re-pointed)
    wr_u16(&mut out, be, ifd0.entries.len() as u16);
    for (t, ty, c, vf) in &ifd0.entries {
        let mut rec: Vec<u8> = Vec::new();
        wr_u16(&mut rec, be, *t);
        wr_u16(&mut rec, be, *ty);
        wr_u32(&mut rec, be, *c);
        if *t == 0x8769 {
            wr_u32(&mut rec, be, exif_new_off);
        } else {
            let Some(value) = tiff_entry_value(tiff, be, *ty, *c, vf).map(|s| s.to_vec()) else {
                continue; // unreadable entry (exotic type / OOB): drop entirely
            };
            if value.len() <= 4 {
                let mut field = [0u8; 4];
                field[..value.len()].copy_from_slice(&value);
                rec.extend_from_slice(&field);
            } else {
                wr_u32(&mut rec, be, (data_start + data_area.len()) as u32);
                data_area.extend_from_slice(&value);
                if data_area.len() % 2 == 1 {
                    data_area.push(0);
                }
            }
        }
        out.extend_from_slice(&rec);
    }
    out.extend_from_slice(&0u32.to_be_bytes()); // IFD0 next

    let mut chain_ptrs: Vec<usize> = Vec::new();
    for ifd in &chain {
        chain_ptrs.push(out.len() + 2 + ifd.entries.len() * 12);
        wr_u16(&mut out, be, ifd.entries.len() as u16);
        for (t, ty, c, vf) in &ifd.entries {
            let mut rec: Vec<u8> = Vec::new();
            wr_u16(&mut rec, be, *t);
            wr_u16(&mut rec, be, *ty);
            wr_u32(&mut rec, be, *c);
            let Some(value) = tiff_entry_value(tiff, be, *ty, *c, vf).map(|s| s.to_vec()) else {
                continue; // unreadable entry (exotic type / OOB): drop entirely
            };
            if value.len() <= 4 {
                let mut field = [0u8; 4];
                field[..value.len()].copy_from_slice(&value);
                rec.extend_from_slice(&field);
            } else {
                wr_u32(&mut rec, be, (data_start + data_area.len()) as u32);
                data_area.extend_from_slice(&value);
                if data_area.len() % 2 == 1 {
                    data_area.push(0);
                }
            }
            out.extend_from_slice(&rec);
        }
        out.extend_from_slice(&0u32.to_be_bytes());
    }
    // patch chain next-pointers
    let mut prev_next = 8 + ifd0_block - 4; // IFD0 next field position
    for (i, off) in chain_offs.iter().enumerate() {
        if be {
            out[prev_next..prev_next + 4].copy_from_slice(&off.to_be_bytes());
        } else {
            out[prev_next..prev_next + 4].copy_from_slice(&off.to_le_bytes());
        }
        prev_next = chain_ptrs[i];
    }

    // ExifIFD
    wr_u16(&mut out, be, exif_entries.len() as u16);
    for (t, ty, c, vf, override_value) in &exif_entries {
        let mut rec: Vec<u8> = Vec::new();
        wr_u16(&mut rec, be, *t);
        wr_u16(&mut rec, be, *ty);
        wr_u32(&mut rec, be, *c);
        let value = match override_value {
            Some(v) => v.clone(),
            None => match tiff_entry_value(tiff, be, *ty, *c, vf).map(|s| s.to_vec()) {
                Some(v) => v,
                None => continue, // unreadable entry: drop entirely
            },
        };
        if value.len() <= 4 {
            let mut field = [0u8; 4];
            field[..value.len()].copy_from_slice(&value);
            rec.extend_from_slice(&field);
        } else {
            wr_u32(&mut rec, be, (data_start + data_area.len()) as u32);
            data_area.extend_from_slice(&value);
            if data_area.len() % 2 == 1 {
                data_area.push(0);
            }
        }
        out.extend_from_slice(&rec);
    }
    out.extend_from_slice(&0u32.to_be_bytes());
    out.extend_from_slice(&data_area);

    let mut payload: Vec<u8> = exif_payload[..prefix].to_vec();
    payload.extend_from_slice(&out);
    Ok(payload)
}

fn merge_maker_note(data: &mut Vec<u8>) -> Result<bool, String> {
    // Re-parse: callers may have injected items (shifting iloc offsets) before
    // this merge, so a stale parse would read the wrong extents.
    let parsed = isobmff::parse_source_meta(data)?;
    let exif_id = parsed
        .items
        .iter()
        .find(|i| i.itype == "Exif")
        .map(|i| i.item_id);
    let Some(exif_id) = exif_id else {
        // No Exif item in the source: nothing to merge into.
        return Ok(false);
    };
    let payload = item_payload_bytes(data, &parsed, exif_id).ok_or("unreadable Exif payload")?;

    // If an Apple-format maker note is already present (native captures,
    // Apple-edited exports, previous attaches), leave it untouched: it is
    // complete for Photos' purposes and expanding it is not always possible
    // (unknown out-of-line UNDEFINED blobs).
    if let Some(tiff_off) = find_makernote_offset(&payload) {
        let starts_apple = payload[tiff_off..].starts_with(b"Apple iOS");
        if starts_apple {
            return Ok(false);
        }
    }

    let note = compose_styles_maker_note(&payload)?;
    let merged = upsert_maker_note_in_tiff(&payload, &note)?;
    if merged != payload {
        replace_item_payload(data, exif_id, None, &merged)?;
    }
    Ok(true)
}

/// Offset (within the Exif payload) of the MakerNote entry data, if any.
fn find_makernote_offset(exif_payload: &[u8]) -> Option<usize> {
    let prefix = 10usize;
    let tiff = &exif_payload[prefix..];
    let be = tiff[0] == b'M';
    let rd_u16 = |b: &[u8]| {
        if be {
            u16::from_be_bytes([b[0], b[1]])
        } else {
            u16::from_le_bytes([b[0], b[1]])
        }
    };
    let rd_u32 = |b: &[u8]| {
        if be {
            u32::from_be_bytes([b[0], b[1], b[2], b[3]])
        } else {
            u32::from_le_bytes([b[0], b[1], b[2], b[3]])
        }
    };
    let ifd0_off = rd_u32(&tiff[4..8]) as usize;
    let ifd0 = read_tiff_ifd(tiff, be, ifd0_off)?;
    let exif_ptr = ifd0.entries.iter().find(|e| e.0 == 0x8769)?;
    let exif_off = rd_u32(&exif_ptr.3) as usize;
    let exif_ifd = read_tiff_ifd(tiff, be, exif_off)?;
    let mn = exif_ifd.entries.iter().find(|e| e.0 == 0x927c)?;
    let off = rd_u32(&mn.3) as usize;
    Some(prefix + off)
}

/// Which Photographic Styles layers to add. Unset layers are left absent
/// even when the file does not already carry them.
#[derive(Clone, Copy, Debug)]
pub struct StyleLayers {
    pub styles: bool,
    pub texture: bool,
    pub mattes: bool,
}

impl StyleLayers {
    /// 2023 styles item, texture/grain, and the 12 semantic part mattes.
    pub const ALL: Self = Self {
        styles: true,
        texture: true,
        mattes: true,
    };

    /// 2023 styles item only. Photographic Styles 3 stays off.
    pub const STYLES_ONLY: Self = Self {
        styles: true,
        texture: false,
        mattes: false,
    };
}

/// Attach the full styles + Photographic Styles 3 contract to `data`.
pub fn attach_styles(data: &[u8], grain_seed: u64) -> Result<(Vec<u8>, AttachReport), String> {
    attach_style_layers(data, grain_seed, StyleLayers::ALL)
}

/// Attach the requested styles layers to `data`.
///
/// Huawei portrait output already carries the portrait aux graph. Styles on
/// that file go through the full styles writer so Photos can open the editor.
/// Other files still get the URI item grafted on.
pub fn attach_style_layers(
    data: &[u8],
    grain_seed: u64,
    layers: StyleLayers,
) -> Result<(Vec<u8>, AttachReport), String> {
    let parsed = isobmff::parse_source_meta(data)?;
    let has_styles = find_item(&parsed, STYLES_URI).is_some();
    let mut has_texture = find_item(&parsed, TEXTURE_STYLES_URI).is_some();
    let mut has_mattes = has_active_semantic_mattes(&parsed);

    let mut added: Vec<&'static str> = Vec::new();
    let mut out = data.to_vec();
    let mut texture_inference = "none";
    let mut person_matte_source = "none";
    let mut people_count = 0usize;
    let mut instance_keys = Vec::new();

    let full_styles3_request = layers.styles && layers.texture && layers.mattes;
    if full_styles3_request {
        match inspect_existing_styles3_state(&out)? {
            ExistingStyles3State::Absent => {
                has_texture = false;
                has_mattes = false;
            }
            ExistingStyles3State::InvalidPartial(reason) => {
                return Err(format!("attach styles3 precheck: {reason}"));
            }
            ExistingStyles3State::CompleteNonPlaceholder => {
                crate::verify_photographic_styles_strict(&out, 2)
                    .map_err(|e| format!("attach styles2 precheck: {e}"))?;
                crate::verify_photographic_styles_strict(&out, 3)
                    .map_err(|e| format!("attach styles3 precheck: {e}"))?;
                if !crate::has_semantic_mattes(&out) {
                    return Err("attach styles3 output missing semantic mattes".into());
                }
                return Ok((
                    out,
                    AttachReport {
                        status: "already-complete",
                        added,
                        texture_inference,
                        person_matte_source,
                        people_count,
                        instance_keys,
                    },
                ));
            }
            ExistingStyles3State::StandardPlaceholders {
                has_texture: ph_tex,
                has_mattes: ph_mat,
                item_ids,
            } => {
                let will_upgrade_complete = has_styles
                    && ph_tex
                    && ph_mat
                    && crate::apple_texture::should_use_native_texture(TextureInferenceMode::Auto)?;
                if has_styles && ph_tex && ph_mat && !will_upgrade_complete {
                    crate::verify_photographic_styles_strict(&out, 2)
                        .map_err(|e| format!("attach styles2 precheck: {e}"))?;
                    crate::verify_photographic_styles_strict(&out, 3)
                        .map_err(|e| format!("attach styles3 precheck: {e}"))?;
                    return Ok((
                        out,
                        AttachReport {
                            status: "already-complete",
                            added,
                            texture_inference,
                            person_matte_source,
                            people_count,
                            instance_keys,
                        },
                    ));
                }
                out = strip_items_from_heif(&out, &item_ids)?;
                has_texture = false;
                has_mattes = false;
            }
        }
    } else {
        let styles_done = !layers.styles || has_styles;
        let texture_done = !layers.texture || has_texture;
        let mattes_done = !layers.mattes || has_mattes;
        if styles_done && texture_done && mattes_done {
            return Ok((
                out,
                AttachReport {
                    status: "already-complete",
                    added,
                    texture_inference,
                    person_matte_source,
                    people_count,
                    instance_keys,
                },
            ));
        }
    }

    if layers.styles && !has_styles {
        // A Huawei portrait remux already has the portrait aux graph. Bolting
        // on only a `metadata` URI item leaves Photographic Styles incomplete,
        // and Photos then refuses to load the editor — portrait included.
        // The full styles writer keeps those aux items and adds the same
        // styleMetadata graph Apple accepted on ordinary Huawei HDR.
        // Portrait remux and ordinary Huawei HDR already carry a Photos-readable
        // gain map and the original HEVC. Re-encoding those pixels is what makes
        // the generic styles path slow. The full styles writer only adds the
        // style graph on top.
        if has_bytes(&out, "portraiteffectsmatte")
            || crate::huawei_heic::inspect_bytes(&out).is_huawei_hdr
        {
            out = crate::styles_native::styles_native(&out)
                .map_err(|e| format!("attach styles2: {e}"))?;
            added.push("styles-native");
        } else {
            let payload = build_style_metadata_with(&StyleStateOverride::identity());
            out = inject_uri_metadata_item(&out, STYLES_URI, &payload)
                .map_err(|e| format!("attach styles2: {e}"))?;
            added.push("styles");
            // Maker-note merge: only when the source has no MakerNote entry at
            // all (clean add — verified on device). In-place replacement of
            // existing notes (native camera or vendor) produced files that
            // crash Photos; those inputs need the full re-encode path instead.
            // The styles-native branch above already writes its own note.
            let has_mn = merge_maker_note(&mut out).map_err(|e| format!("attach styles2: {e}"))?;
            if has_mn {
                added.push("maker-note");
            } else {
                added.push("maker-note-skipped");
                if full_styles3_request {
                    return Err(
                        "attach styles2 inapplicable: could not merge Apple MakerNote cleanly"
                            .into(),
                    );
                }
            }
        }
    }
    if full_styles3_request {
        // Complete missing SmartStyle keys if allowed, then strictly verify
        // Styles 2 (primary <-> styleMetadata <-> linearthumbnail linkage and
        // MakerNote tag 84 key 0 == 1) BEFORE running Styles 3 inference/writes.
        out = crate::styles_scaffold::ensure_smart_style_flags(&out)
            .map_err(|e| format!("attach styles2 precheck: {e}"))?;
        crate::verify_photographic_styles_strict(&out, 2)
            .map_err(|e| format!("attach styles2 precheck: {e}"))?;
    }
    if layers.texture && !has_texture && layers.mattes && !has_mattes {
        // Huawei portrait contour is the person silhouette. PS3 has no
        // contour slot of its own; it belongs on semanticpersonmatte.
        // Read it from the input, before styles_native rewrites the file.
        let contour = crate::portrait::huawei_person_contour(data);
        let res = apply_styles3_texture_with_contour(
            &out,
            grain_seed,
            contour.as_ref(),
            TextureInferenceMode::Auto,
        )?;
        out = res.bytes;
        if layers.styles && !has_styles {
            res.semantic_flags.write_new_style(&mut out)?;
        }
        added.push("texture");
        added.push(if res.used_huawei_contour {
            "mattes-person"
        } else {
            "mattes"
        });
        texture_inference = if res.used_native_inference {
            "native"
        } else {
            "standard"
        };
        person_matte_source = if res.used_huawei_contour {
            "huawei-contour"
        } else if res.used_native_inference {
            "native-vision"
        } else {
            "standard-placeholder"
        };
        people_count = res.people_count;
        instance_keys = res.instance_keys;
    } else {
        if layers.texture && !has_texture {
            out = inject_texture_styles(&out, grain_seed)?;
            added.push("texture");
            texture_inference = "standard";
        }
        if layers.mattes && !has_mattes {
            let contour = crate::portrait::huawei_person_contour(data).filter(|(pixels, w, h)| {
                *w > 0 && *h > 0 && pixels.len() == (*w as usize).saturating_mul(*h as usize)
            });
            out = inject_semantic_mattes_with(&out, contour.as_ref())?;
            added.push(if contour.is_some() {
                "mattes-person"
            } else {
                "mattes"
            });
            person_matte_source = if contour.is_some() {
                "huawei-contour"
            } else {
                "standard-placeholder"
            };
            texture_inference = "standard";
        }
    }
    if full_styles3_request {
        crate::verify_photographic_styles_strict(&out, 3)?;
        if !crate::has_semantic_mattes(&out) {
            return Err("attach styles3 output missing semantic mattes".into());
        }
    }

    Ok((
        out,
        AttachReport {
            status: "attached",
            added,
            texture_inference,
            person_matte_source,
            people_count,
            instance_keys,
        },
    ))
}

/// Probe alias for the TIFF maker-note upsert.
pub fn upsert_for_probe(exif_payload: &[u8], note: &[u8]) -> Result<Vec<u8>, String> {
    upsert_maker_note_in_tiff(exif_payload, note)
}

/// Remove the MakerNote entry entirely (used before attaching when the source
/// carries a native camera maker note whose signature gates the editor).
pub fn strip_makernote(data: &mut Vec<u8>) -> Result<(), String> {
    let parsed = isobmff::parse_source_meta(data)?;
    let exif_id = parsed
        .items
        .iter()
        .find(|i| i.itype == "Exif")
        .map(|i| i.item_id)
        .ok_or("no Exif item")?;
    let payload = item_payload_bytes(data, &parsed, exif_id).ok_or("unreadable Exif payload")?;
    let stripped = upsert_maker_note_in_tiff(&payload, b"")?;
    if stripped != payload {
        replace_item_payload(data, exif_id, None, &stripped)?;
    }
    Ok(())
}
