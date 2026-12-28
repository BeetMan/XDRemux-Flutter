//! Photographic Styles 3 — inject a Standard `texture_styles` item into an
//! existing HEIC so Photos offers texture/grain editing on it.
//!
//! The item is a `uri metadata` item with content type
//! `tag:apple.com,2026:photo:metadata:texture_styles`, a `metadata` item name,
//! a `cdsc` reference to the primary image, and a Standard textureInfo bplist
//! payload (Preset=Standard / CaptureType=LF / CaptureMode=Still /
//! PortTypeBack / HardwareModel=iPhone 18 Pro / TextureStylePeopleDataVersion=3 /
//! FilmGrainSeed). Mirrors the native Apple capture contract.

use std::collections::{BTreeMap, HashMap, HashSet};

use crate::apple_texture::{TextureInferenceMode, TextureTimings, PERSON_INSTANCES_URI};
use crate::iso_validate;
use crate::isobmff::{
    self, make_box, make_iloc_box, make_iref_full_box, parse_boxes, write_u16be, write_u32be,
    IlocEntry, IpmaEntry, IrefEntry, ItemInfo,
};
use crate::styles_bplist::{self, BplistWriter, PlistValue};

pub const TEXTURE_STYLES_URI: &str = "tag:apple.com,2026:photo:metadata:texture_styles";
pub const NATIVE_SKIN_CARRIER_URI: &str = "urn:com:apple:photo:2019:aux:semanticskinmatte";
pub const HAIR_MATTE_URI: &str = "urn:com:apple:photo:2019:aux:semantichairmatte";
pub const APPLE_IMAGE_PROCESSING_FLAG_TEXTURE: u32 = 0x0020_2000;

/// One texture mask carrier produced out-of-process (task E): a codec HEIC
/// carrying the mask, its auxiliary-type URI, and the instance reference
/// key when the mask belongs to a detected person instance.
#[derive(Debug, Clone)]
pub struct TextureMaskCarrier {
    pub auxiliary_type: String,
    pub codec_heic: Vec<u8>,
    pub instance_reference_key: Option<String>,
}

/// Summary returned by [`apply_styles3_texture_with_contour`] so callers and
/// pipeline JSON reports accurately distinguish Standard placeholders from
/// completed native Apple inference.
#[derive(Debug, Clone)]
pub struct NativeTextureApplyResult {
    pub semantic_flags: crate::styles_native::SemanticFlags,
    pub bytes: Vec<u8>,
    pub used_native_inference: bool,
    pub used_huawei_contour: bool,
    pub people_count: usize,
    pub instance_keys: Vec<String>,
    pub timings: Option<TextureTimings>,
}

/// Build the Standard textureInfo bplist payload.
pub fn texture_info_payload(grain_seed: u64) -> Vec<u8> {
    let mut w = BplistWriter::new();
    let k_preset = w.add_str("Preset");
    let v_preset = w.add_str("Standard");
    let k_ctype = w.add_str("CaptureType");
    let v_ctype = w.add_str("LF");
    let k_cmode = w.add_str("CaptureMode");
    let v_cmode = w.add_str("Still");
    let k_ptype = w.add_str("PortType");
    let v_ptype = w.add_str("PortTypeBack");
    let k_hw = w.add_str("HardwareModel");
    let v_hw = w.add_str("iPhone 18 Pro");
    let k_pdv = w.add_str("TextureStylePeopleDataVersion");
    let v_pdv = w.add_int(3);
    let k_gs = w.add_str("FilmGrainSeed");
    let v_gs = w.add_int(grain_seed);
    let top = w.add_dict(&[
        (k_preset, v_preset),
        (k_ctype, v_ctype),
        (k_cmode, v_cmode),
        (k_ptype, v_ptype),
        (k_hw, v_hw),
        (k_pdv, v_pdv),
        (k_gs, v_gs),
    ]);
    w.finish(top)
}

/// Find an item's `ispe` dimensions via ipma association.
fn item_ispe(meta: &isobmff::ParsedMeta, item_id: u32) -> Option<(u32, u32)> {
    let assoc = meta.ipma_entries.iter().find(|e| e.item_id == item_id)?;
    assoc.associations.iter().find_map(|(index, _)| {
        meta.props
            .iter()
            .find(|p| p.index == *index && p.ptype == "ispe")
            .and_then(|p| isobmff::ispe_dimensions(&p.raw).ok())
    })
}

fn make_uri_metadata_infe(item_id: u32, uri: &str) -> Vec<u8> {
    // version=2, flags=1, item_id(u16), protection_index(u16), item_type="uri ",
    // item_name="metadata\0", content_type=<uri>\0
    let mut payload = vec![2u8, 0, 0, 1];
    payload.extend_from_slice(&(item_id as u16).to_be_bytes());
    payload.extend_from_slice(&0u16.to_be_bytes());
    payload.extend_from_slice(b"uri ");
    payload.extend_from_slice(b"metadata\0");
    payload.extend_from_slice(uri.as_bytes());
    payload.push(0);
    make_box(b"infe", &payload)
}

/// Inject a `uri metadata` item with the given URI and payload into `data`.
pub fn inject_uri_metadata_item(data: &[u8], uri: &str, payload: &[u8]) -> Result<Vec<u8>, String> {
    let top = isobmff::parse_boxes(data, 0, data.len());
    let meta_box = top
        .iter()
        .find(|b| b.btype == *b"meta")
        .ok_or("meta box not found")?;
    let content_start = meta_box.data_start + 4; // meta FullBox: + version/flags
    let content_end = meta_box.box_start + meta_box.size as usize;
    let children = isobmff::parse_boxes(data, content_start, content_end);

    let iinf = children
        .iter()
        .find(|b| b.btype == *b"iinf")
        .ok_or("iinf not found")?;
    let iloc = children
        .iter()
        .find(|b| b.btype == *b"iloc")
        .ok_or("iloc not found")?;
    let iref = children.iter().find(|b| b.btype == *b"iref");
    let pitm = children
        .iter()
        .find(|b| b.btype == *b"pitm")
        .ok_or("pitm not found")?;

    // The texture_styles cdsc content-describes the MAIN IMAGE (a grid item).
    // Our own outputs can carry primary_id=0, so resolve the largest-ispe grid
    // item instead, falling back to pitm primary_id when it names a real item.
    let parsed = isobmff::parse_source_meta(data)?;
    let uri_z = [uri.as_bytes(), b"\0"].concat();
    if parsed.items.iter().any(|item| {
        item.itype == "uri "
            && item
                .raw_infe
                .windows(uri_z.len())
                .any(|window| window == uri_z.as_slice())
    }) {
        return Err(format!("URI metadata item {uri} already present"));
    }
    let pitm_id = isobmff::parse_pitm(data, pitm);
    let id_exists = |id: u32| parsed.items.iter().any(|i| i.item_id == id);
    let main_image_id = if pitm_id != 0 && id_exists(pitm_id) {
        pitm_id
    } else {
        parsed
            .items
            .iter()
            .filter(|i| i.itype == "grid")
            .max_by_key(|i| {
                let (w, h) = item_ispe(&parsed, i.item_id).unwrap_or((0, 0));
                (w as u64) * (h as u64)
            })
            .map(|i| i.item_id)
            .unwrap_or(pitm_id)
    };
    let primary_id = main_image_id;

    // Parse iinf entries (keep full boxes for re-emit) and find next free id.
    let iinf_items = isobmff::parse_iinf(data, iinf)?;
    let next_id = iinf_items
        .iter()
        .map(|i| i.item_id)
        .max()
        .unwrap_or(0)
        .saturating_add(1);
    let iinf_version = data[iinf.data_start];
    let entry_count_pos = iinf.data_start + 4;
    let count_size = if iinf_version == 0 { 2 } else { 4 };

    let new_infe = make_uri_metadata_infe(next_id, uri);

    // Rebuild iinf body: version/flags + (count+1) + existing infe boxes + new infe.
    let mut new_iinf_body = data[iinf.data_start..iinf.data_start + 4].to_vec();
    let entry_count_end = entry_count_pos + count_size;
    new_iinf_body.extend_from_slice(&(iinf_items.len() as u64 + 1).to_be_bytes()[8 - count_size..]);
    new_iinf_body.extend_from_slice(&data[entry_count_end..(iinf.box_start + iinf.size)]);
    new_iinf_body.extend_from_slice(&new_infe);
    let new_iinf = make_box(b"iinf", &new_iinf_body);
    let d_iinf = new_iinf.len() as i64 - iinf.size as i64;

    // Rebuild iref: append cdsc entry. Native Apple captures reference the
    // primary grid AND the tmap item (texture_styles applies to the composed
    // grid + its tile map), so mirror that contract when a tmap exists.
    let tmap_id = parsed
        .items
        .iter()
        .find(|i| i.itype == "tmap")
        .map(|i| i.item_id);
    let mut to_ids: Vec<u32> = vec![primary_id];
    if let Some(tid) = tmap_id {
        if tid != primary_id {
            to_ids.push(tid);
        }
    }
    let mut d_iref: i64 = 0;
    let new_iref = if let Some(iref_box) = iref {
        let mut body = data[iref_box.data_start..(iref_box.box_start + iref_box.size)].to_vec();
        let id_size_4 = body[0] >= 1;
        let write_id = |v: u32| {
            if id_size_4 {
                v.to_be_bytes().to_vec()
            } else {
                (v as u16).to_be_bytes().to_vec()
            }
        };
        let mut cdsc = Vec::new();
        let mut cdsc_payload = Vec::new();
        cdsc_payload.extend_from_slice(&write_id(next_id));
        cdsc_payload.extend_from_slice(&(to_ids.len() as u16).to_be_bytes());
        for id in &to_ids {
            cdsc_payload.extend_from_slice(&write_id(*id));
        }
        cdsc.extend_from_slice(&((8 + cdsc_payload.len()) as u32).to_be_bytes());
        cdsc.extend_from_slice(b"cdsc");
        cdsc.extend_from_slice(&cdsc_payload);
        body.extend_from_slice(&cdsc);
        let b = make_box(b"iref", &body);
        d_iref = b.len() as i64 - iref_box.size as i64;
        b
    } else {
        make_box(b"iref", &[])
    };

    // Rebuild iloc: bump construction=0 extents by delta; append new entry.
    // The payload is placed INSIDE mdat (native Apple captures keep the
    // texture_styles item data within mdat; a trailing extent after mdat is
    // rejected by Photos and leaves the style editor "unavailable").
    let mdat = top
        .iter()
        .find(|b| b.btype == *b"mdat")
        .ok_or("mdat box not found")?;
    let mdat_end = mdat.box_start + mdat.size;
    let iloc_entries = isobmff::parse_iloc(data, iloc)?;
    // Two-pass: the iloc growth (4-byte base fields on every entry + the new
    // entry) must be known before the new entry's payload offset can be
    // computed. Sizes are identical across passes, so pass 1 measures.
    let payload_len = payload.len() as i64;
    let build_entries = |delta_total: i64, payload_abs: u64| -> Vec<isobmff::IlocEntry> {
        let mut v: Vec<isobmff::IlocEntry> = Vec::with_capacity(iloc_entries.len() + 1);
        for mut e in iloc_entries.clone() {
            for ext in e.extents.iter_mut() {
                if (e.construction_method & 0xF) == 0 {
                    let past_mdat = (ext.0 as i64) >= mdat_end as i64;
                    let shift = delta_total + if past_mdat { payload_len } else { 0 };
                    ext.0 = (ext.0 as i64 + shift) as u64;
                }
            }
            v.push(e);
        }
        v.push(isobmff::IlocEntry {
            item_id: next_id,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(payload_abs, payload.len() as u64)],
        });
        v
    };
    let probe = isobmff::make_iloc_box(&build_entries(d_iinf + d_iref, 0));
    let d_iloc = probe.len() as i64 - iloc.size as i64;
    let delta_total = d_iinf + d_iref + d_iloc;
    let payload_abs = (mdat_end as i64 + delta_total) as u64;
    let new_iloc = isobmff::make_iloc_box(&build_entries(delta_total, payload_abs));

    // Rebuild meta with the new children.
    let mut new_meta_body = data[meta_box.data_start..content_start].to_vec();
    for child in &children {
        if child.btype == *b"iinf" {
            new_meta_body.extend_from_slice(&new_iinf);
        } else if child.btype == *b"iloc" {
            new_meta_body.extend_from_slice(&new_iloc);
        } else if child.btype == *b"iref" {
            new_meta_body.extend_from_slice(&new_iref);
        } else {
            new_meta_body.extend_from_slice(&data[child.box_start..(child.box_start + child.size)]);
        }
    }
    let new_meta = make_box(b"meta", &new_meta_body);

    // Patch the mdat size so the payload lands inside it.
    let mut mdat_bytes = data[mdat.box_start..mdat_end].to_vec();
    let declared = u32::from_be_bytes([mdat_bytes[0], mdat_bytes[1], mdat_bytes[2], mdat_bytes[3]]);
    let grown = mdat.size as u64 + payload.len() as u64;
    if declared == 1 {
        mdat_bytes[8..16].copy_from_slice(&grown.to_be_bytes());
    } else {
        if grown > u32::MAX as u64 {
            return Err("mdat growth exceeds 32-bit size".into());
        }
        mdat_bytes[0..4].copy_from_slice(&(grown as u32).to_be_bytes());
    }

    let mut out = Vec::with_capacity(data.len() + delta_total as usize + payload.len());
    out.extend_from_slice(&data[..meta_box.box_start]);
    out.extend_from_slice(&new_meta);
    out.extend_from_slice(&data[meta_box.box_start + meta_box.size as usize..mdat.box_start]);
    out.extend_from_slice(&mdat_bytes);
    out.extend_from_slice(&payload);
    out.extend_from_slice(&data[mdat_end..]);
    Ok(out)
}

/// Inject a Standard texture_styles item into `data` (an XDRemux converted
/// HEIC). Rebuilds iinf/iloc/iref and shifts absolute (construction=0) iloc
/// extents by the meta growth; idat (construction=1) extents stay relative.
/// Returns the patched file bytes.
pub fn inject_texture_styles(data: &[u8], grain_seed: u64) -> Result<Vec<u8>, String> {
    let payload = texture_info_payload(grain_seed);
    inject_uri_metadata_item(data, TEXTURE_STYLES_URI, &payload)
}

pub(crate) fn collect_texture_style_items(parsed: &isobmff::ParsedMeta) -> Vec<u32> {
    let tex_uri_z = [TEXTURE_STYLES_URI.as_bytes(), b"\0"].concat();
    parsed
        .items
        .iter()
        .filter(|i| {
            i.itype == "uri "
                && i.raw_infe
                    .windows(tex_uri_z.len())
                    .any(|w| w == tex_uri_z.as_slice())
        })
        .map(|i| i.item_id)
        .collect()
}

/// Returns true if `data` carries an active `texture_styles` item in its HEIF meta box.
pub fn has_texture_style_metadata(data: &[u8]) -> bool {
    let Ok(parsed) = isobmff::parse_source_meta(data) else {
        return false;
    };
    !collect_texture_style_items(&parsed).is_empty()
}

/// Build the `fsincMattes` XMP sidecar (`cdsc`) payload for part mattes
/// (`instance_reference_key == None`) or per-person instance mattes.
pub fn make_fsinc_xmp(instance_reference_key: Option<&str>) -> Vec<u8> {
    let key_line = match instance_reference_key {
        Some(k) => format!(
            "         <fsincMattes:InstanceMaskReferenceKey>{k}</fsincMattes:InstanceMaskReferenceKey>\n"
        ),
        None => String::new(),
    };
    format!(
        "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\" x:xmptk=\"XMP Core 6.0.0\">\n\
         \x20  <rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">\n\
         \x20     <rdf:Description rdf:about=\"\"\n\
         \x20           xmlns:fsincMattes=\"http://ns.apple.com/fsinc/1.0/\">\n\
         {key_line}\
         \x20        <fsincMattes:FSINCMatteVersion>0</fsincMattes:FSINCMatteVersion>\n\
         \x20     </rdf:Description>\n\
         \x20  </rdf:RDF>\n\
         </x:xmpmeta>\n"
    )
    .into_bytes()
}

fn aux_c_uri(raw_prop: &[u8]) -> Option<&str> {
    if raw_prop.len() < 12 || &raw_prop[4..8] != b"auxC" {
        return None;
    }
    let body = &raw_prop[12..];
    let end = body.iter().position(|&b| b == 0).unwrap_or(body.len());
    std::str::from_utf8(&body[..end]).ok()
}

fn make_aux_c_box(uri: &str) -> Vec<u8> {
    let mut pl = Vec::with_capacity(4 + uri.len() + 1);
    pl.extend_from_slice(&[0u8; 4]);
    pl.extend_from_slice(uri.as_bytes());
    pl.push(0);
    make_box(b"auxC", &pl)
}

fn make_infe_box_full(
    item_id: u32,
    itype: &[u8; 4],
    flags: u32,
    name: &str,
    content_type: &str,
    use_v3: bool,
) -> Vec<u8> {
    let mut pl = Vec::new();
    pl.push(if use_v3 { 3 } else { 2 });
    pl.push(((flags >> 16) & 0xff) as u8);
    pl.push(((flags >> 8) & 0xff) as u8);
    pl.push((flags & 0xff) as u8);
    if use_v3 {
        write_u32be(item_id, &mut pl);
    } else {
        write_u16be(item_id as u16, &mut pl);
    }
    write_u16be(0, &mut pl);
    pl.extend_from_slice(itype);
    pl.extend_from_slice(name.as_bytes());
    pl.push(0);
    if itype == b"mime" || itype == b"uri " || !content_type.is_empty() {
        pl.extend_from_slice(content_type.as_bytes());
        pl.push(0);
    }
    make_box(b"infe", &pl)
}

fn dict_lookup<'a>(entries: &'a [(String, PlistValue)], key: &str) -> Option<&'a PlistValue> {
    entries.iter().find(|(k, _)| k == key).map(|(_, v)| v)
}

/// Validate that `plist_bytes` is a well-formed Styles 3 `texture_styles`
/// binary plist and return `(people_count, instance_keys)` in stored order.
pub fn validate_texture_plist_contract(plist_bytes: &[u8]) -> Result<(usize, Vec<String>), String> {
    if !plist_bytes.starts_with(b"bplist00") {
        return Err("assemble: texture_styles payload is not a binary plist (bplist00)".into());
    }
    let root = styles_bplist::read_dict(plist_bytes)
        .map_err(|e| format!("assemble: invalid texture_styles plist: {e}"))?;
    for req_key in [
        "Preset",
        "CaptureType",
        "CaptureMode",
        "PortType",
        "HardwareModel",
        "TextureStylePeopleDataVersion",
        "FilmGrainSeed",
    ] {
        if dict_lookup(&root, req_key).is_none() {
            return Err(format!(
                "assemble: texture_styles plist missing key {req_key}"
            ));
        }
    }
    let people = match dict_lookup(&root, "TextureStylePostProcessedPeopleData") {
        None => return Ok((0, Vec::new())),
        Some(PlistValue::Array(items)) => items,
        Some(_) => {
            return Err("assemble: TextureStylePostProcessedPeopleData must be an array".into())
        }
    };
    let mut keys = Vec::with_capacity(people.len());
    let mut seen = HashSet::new();
    for (idx, p) in people.iter().enumerate() {
        let PlistValue::Dict(pdict) = p else {
            return Err(format!("assemble: person[{idx}] is not a dictionary"));
        };
        let key = match dict_lookup(pdict, "instanceMaskReferenceKey") {
            Some(PlistValue::Str(s)) if !s.is_empty() && s.is_ascii() => s.clone(),
            _ => {
                return Err(format!(
                    "assemble: person[{idx}] missing valid instanceMaskReferenceKey"
                ))
            }
        };
        if !seen.insert(key.clone()) {
            return Err(format!(
                "assemble: duplicate instanceMaskReferenceKey in plist: {key}"
            ));
        }
        match dict_lookup(pdict, "imageStats") {
            Some(PlistValue::Dict(stats)) if dict_lookup(stats, "Mattify").is_some() => {}
            _ => {
                return Err(format!(
                    "assemble: person[{idx}] missing required imageStats.Mattify"
                ))
            }
        }
        for roi_key in ["faceROI", "faceSkinROI", "instanceROI"] {
            if !matches!(dict_lookup(pdict, roi_key), Some(PlistValue::Dict(_))) {
                return Err(format!("assemble: person[{idx}] missing {roi_key}"));
            }
        }
        keys.push(key);
    }
    Ok((keys.len(), keys))
}

fn tiff_read_u16(b: &[u8], little: bool) -> u16 {
    if little {
        u16::from_le_bytes([b[0], b[1]])
    } else {
        u16::from_be_bytes([b[0], b[1]])
    }
}

fn tiff_read_u32(b: &[u8], little: bool) -> u32 {
    if little {
        u32::from_le_bytes([b[0], b[1], b[2], b[3]])
    } else {
        u32::from_be_bytes([b[0], b[1], b[2], b[3]])
    }
}

fn tiff_write_u16(b: &mut [u8], v: u16, little: bool) {
    let bytes = if little {
        v.to_le_bytes()
    } else {
        v.to_be_bytes()
    };
    b.copy_from_slice(&bytes);
}

fn tiff_write_u32(b: &mut [u8], v: u32, little: bool) {
    let bytes = if little {
        v.to_le_bytes()
    } else {
        v.to_be_bytes()
    };
    b.copy_from_slice(&bytes);
}

fn tiff_type_size(t: u16) -> Option<usize> {
    match t {
        1 | 2 | 6 | 7 => Some(1),
        3 | 8 => Some(2),
        4 | 9 | 11 => Some(4),
        5 | 10 | 12 | 16 | 17 | 18 => Some(8),
        _ => None,
    }
}

struct AppleMakerNote0019 {
    tiff_start: usize,
    little: bool,
    mn_ent_pos: usize,
    mn_off: usize,
    mn_len: usize,
    mn_little: bool,
    dir_end: usize,
    flag_entry: Option<(usize, u32)>,
}

fn locate_apple_makernote_0x0019(
    exif_payload: &[u8],
) -> Result<Option<AppleMakerNote0019>, String> {
    if exif_payload.len() < 12 {
        return Ok(None);
    }
    let tiff_offset = u32::from_be_bytes(exif_payload[0..4].try_into().unwrap()) as usize;
    let tiff_start = 4usize
        .checked_add(tiff_offset)
        .ok_or("Exif offset overflow")?;
    if tiff_start + 8 > exif_payload.len() {
        return Ok(None);
    }
    let tiff = &exif_payload[tiff_start..];
    let little = match &tiff[0..2] {
        b"II" => true,
        b"MM" => false,
        _ => return Ok(None),
    };
    if tiff_read_u16(&tiff[2..4], little) != 42 {
        return Ok(None);
    }
    let ifd0 = tiff_read_u32(&tiff[4..8], little) as usize;
    if ifd0 + 2 > tiff.len() {
        return Ok(None);
    }
    let n0 = tiff_read_u16(&tiff[ifd0..ifd0 + 2], little) as usize;
    let mut exif_ifd_off = None;
    for i in 0..n0 {
        let e = ifd0 + 2 + i * 12;
        if e + 12 > tiff.len() {
            return Ok(None);
        }
        if tiff_read_u16(&tiff[e..e + 2], little) == 0x8769 {
            exif_ifd_off = Some(tiff_read_u32(&tiff[e + 8..e + 12], little) as usize);
            break;
        }
    }
    let Some(ex_off) = exif_ifd_off else {
        return Ok(None);
    };
    if ex_off + 2 > tiff.len() {
        return Ok(None);
    }
    let nex = tiff_read_u16(&tiff[ex_off..ex_off + 2], little) as usize;
    let mut mn_entry_info = None;
    for i in 0..nex {
        let e = ex_off + 2 + i * 12;
        if e + 12 > tiff.len() {
            return Ok(None);
        }
        if tiff_read_u16(&tiff[e..e + 2], little) == 0x927C {
            let len = tiff_read_u32(&tiff[e + 4..e + 8], little) as usize;
            let off = tiff_read_u32(&tiff[e + 8..e + 12], little) as usize;
            mn_entry_info = Some((e, off, len));
            break;
        }
    }
    let Some((mn_ent_pos, mn_off, mn_len)) = mn_entry_info else {
        return Ok(None);
    };
    if mn_len < 20 || mn_off + mn_len > tiff.len() {
        return Ok(None);
    }
    let mn = &tiff[mn_off..mn_off + mn_len];
    if !mn.starts_with(b"Apple iOS\0") || mn.len() < 20 {
        return Ok(None);
    }
    let mn_little = match &mn[12..14] {
        b"MM" => false,
        b"II" => true,
        _ => return Ok(None),
    };
    let mn_cnt = tiff_read_u16(&mn[14..16], mn_little) as usize;
    let dir_end = 16usize
        .checked_add(mn_cnt.checked_mul(12).ok_or("mn cnt overflow")?)
        .and_then(|v| v.checked_add(4))
        .ok_or("mn dir overflow")?;
    if dir_end > mn.len() {
        return Ok(None);
    }
    let mut flag_entry = None;
    for i in 0..mn_cnt {
        let e = 16 + i * 12;
        let tag = tiff_read_u16(&mn[e..e + 2], mn_little);
        let typ = tiff_read_u16(&mn[e + 2..e + 4], mn_little);
        let cnt = tiff_read_u32(&mn[e + 4..e + 8], mn_little);
        if tag == 0x0019 && cnt == 1 && matches!(typ, 3 | 4 | 9) {
            let val = tiff_read_u32(&mn[e + 8..e + 12], mn_little);
            flag_entry = Some((e, val));
            break;
        }
    }
    Ok(Some(AppleMakerNote0019 {
        tiff_start,
        little,
        mn_ent_pos,
        mn_off,
        mn_len,
        mn_little,
        dir_end,
        flag_entry,
    }))
}

/// Read Apple MakerNote tag `0x0019` (`ImageProcessingFlags`) from an Exif payload, if present.
pub(crate) fn read_apple_exif_processing_flags(exif_payload: &[u8]) -> Option<u32> {
    locate_apple_makernote_0x0019(exif_payload)
        .ok()??
        .flag_entry
        .map(|(_, val)| val)
}

/// Safely OR `set_bits` (`0x0020_2000`) into Apple MakerNote tag `0x0019`
/// (`ImageProcessingFlags`) inside a HEIC `Exif` item payload.
///
/// - Preserves photo UUID (`0x002b`), Styles (`0x0054`), and unknown vendor blobs.
/// - Returns `Ok(None)` when the Exif carries no Apple MakerNote or has an
///   unrelocatable out-of-line MakerNote structure (leaving Exif untouched).
pub fn patch_apple_exif_processing_flags(
    exif_payload: &[u8],
    set_bits: u32,
) -> Result<Option<Vec<u8>>, String> {
    if set_bits == 0 {
        return Ok(None);
    }
    let Some(loc) = locate_apple_makernote_0x0019(exif_payload)? else {
        return Ok(None);
    };
    let prefix = &exif_payload[..loc.tiff_start];
    let mut tiff = exif_payload[loc.tiff_start..].to_vec();
    let little = loc.little;
    let mn_ent_pos = loc.mn_ent_pos;
    let mn_off = loc.mn_off;
    let mn_len = loc.mn_len;
    let mn_little = loc.mn_little;
    let dir_end = loc.dir_end;

    if let Some((e, old_val)) = loc.flag_entry {
        let new_val = old_val | set_bits;
        if new_val == old_val {
            return Ok(None);
        }
        tiff_write_u32(
            &mut tiff[mn_off + e + 8..mn_off + e + 12],
            new_val,
            mn_little,
        );
        let mut out = Vec::with_capacity(prefix.len() + tiff.len());
        out.extend_from_slice(prefix);
        out.extend_from_slice(&tiff);
        return Ok(Some(out));
    }

    let mn = &tiff[mn_off..mn_off + mn_len];
    let mn_cnt = tiff_read_u16(&mn[14..16], mn_little) as usize;
    let next_ifd = tiff_read_u32(&mn[dir_end - 4..dir_end], mn_little);
    if next_ifd != 0 {
        return Ok(None);
    }
    let mut entries: Vec<(u16, u16, u32, [u8; 4])> = Vec::with_capacity(mn_cnt + 1);
    for i in 0..mn_cnt {
        let e = 16 + i * 12;
        let tag = tiff_read_u16(&mn[e..e + 2], mn_little);
        let typ = tiff_read_u16(&mn[e + 2..e + 4], mn_little);
        let cnt = tiff_read_u32(&mn[e + 4..e + 8], mn_little);
        let mut raw4: [u8; 4] = mn[e + 8..e + 12].try_into().unwrap();
        let Some(esize) = tiff_type_size(typ) else {
            return Ok(None);
        };
        let blen = (cnt as usize).saturating_mul(esize);
        if blen > 4 {
            let val_off = tiff_read_u32(&raw4, mn_little) as usize;
            if val_off < dir_end || val_off + blen > mn.len() {
                return Ok(None);
            }
            let shifted = u32::try_from(val_off + 12).map_err(|_| "MakerNote offset overflow")?;
            tiff_write_u32(&mut raw4, shifted, mn_little);
        }
        entries.push((tag, typ, cnt, raw4));
    }
    let mut new_raw4 = [0u8; 4];
    tiff_write_u32(&mut new_raw4, set_bits, mn_little);
    entries.push((0x0019, 9, 1, new_raw4));
    entries.sort_by_key(|x| x.0);

    let mut new_mn = Vec::with_capacity(mn.len() + 12);
    new_mn.extend_from_slice(&mn[..14]);
    let mut cnt_buf = [0u8; 2];
    tiff_write_u16(&mut cnt_buf, entries.len() as u16, mn_little);
    new_mn.extend_from_slice(&cnt_buf);
    for (tag, typ, cnt, raw4) in &entries {
        let mut b2 = [0u8; 2];
        let mut b4 = [0u8; 4];
        tiff_write_u16(&mut b2, *tag, mn_little);
        new_mn.extend_from_slice(&b2);
        tiff_write_u16(&mut b2, *typ, mn_little);
        new_mn.extend_from_slice(&b2);
        tiff_write_u32(&mut b4, *cnt, mn_little);
        new_mn.extend_from_slice(&b4);
        new_mn.extend_from_slice(raw4);
    }
    new_mn.extend_from_slice(&[0u8; 4]);
    new_mn.extend_from_slice(&mn[dir_end..]);

    if mn_off + mn_len == tiff.len() {
        tiff_write_u32(
            &mut tiff[mn_ent_pos + 4..mn_ent_pos + 8],
            new_mn.len() as u32,
            little,
        );
        tiff.splice(mn_off.., new_mn);
    } else {
        let new_mn_off = tiff.len() as u32;
        tiff_write_u32(
            &mut tiff[mn_ent_pos + 4..mn_ent_pos + 8],
            new_mn.len() as u32,
            little,
        );
        tiff_write_u32(
            &mut tiff[mn_ent_pos + 8..mn_ent_pos + 12],
            new_mn_off,
            little,
        );
        tiff.extend_from_slice(&new_mn);
    }

    let mut out = Vec::with_capacity(prefix.len() + tiff.len());
    out.extend_from_slice(prefix);
    out.extend_from_slice(&tiff);
    Ok(Some(out))
}

struct ExtractedCarrier {
    item_type: [u8; 4],
    payload: Vec<u8>,
    tiles: Vec<(Vec<u8>, Vec<(Vec<u8>, bool)>)>,
    props: Vec<(Vec<u8>, bool)>,
    width: u32,
    height: u32,
}

fn extract_skin_carrier(codec_heic: &[u8]) -> Result<ExtractedCarrier, String> {
    let meta = isobmff::parse_source_meta(codec_heic)
        .map_err(|e| format!("assemble: parse carrier HEIC: {e}"))?;
    let mut skin_id = None;
    for item in &meta.items {
        if let Some(ipma) = meta.ipma_entries.iter().find(|e| e.item_id == item.item_id) {
            for &(idx, _) in &ipma.associations {
                if let Some(prop) = meta.props.get(idx as usize - 1) {
                    if aux_c_uri(&prop.raw) == Some(NATIVE_SKIN_CARRIER_URI) {
                        skin_id = Some(item.item_id);
                        break;
                    }
                }
            }
        }
        if skin_id.is_some() {
            break;
        }
    }
    let skin_id =
        skin_id.ok_or("assemble: carrier HEIC missing semanticskinmatte auxiliary item")?;
    let skin_info = meta
        .items
        .iter()
        .find(|i| i.item_id == skin_id)
        .ok_or("assemble: missing skin carrier ItemInfo")?;
    let skin_ipma = meta
        .ipma_entries
        .iter()
        .find(|e| e.item_id == skin_id)
        .ok_or("assemble: missing skin carrier ipma")?;

    let mut props = Vec::new();
    let mut width = 0u32;
    let mut height = 0u32;
    for &(idx, ess) in &skin_ipma.associations {
        let Some(prop) = meta.props.get(idx as usize - 1) else {
            continue;
        };
        if &prop.raw[4..8] == b"auxC" {
            continue;
        }
        if let Ok((w, h)) = isobmff::ispe_dimensions(&prop.raw) {
            width = w;
            height = h;
        }
        props.push((prop.raw.clone(), ess));
    }
    if width == 0 || height == 0 {
        return Err("assemble: carrier auxiliary item missing valid ispe".into());
    }

    let payload = iso_validate::read_item_payload(codec_heic, &meta, skin_id)?;
    let mut tiles = Vec::new();
    if skin_info.itype == "grid" {
        for r in &meta.refs {
            if r.rtype == "dimg" && r.from == skin_id {
                for &tid in &r.to {
                    let tp = iso_validate::read_item_payload(codec_heic, &meta, tid)?;
                    let tprops: Vec<(Vec<u8>, bool)> = meta
                        .ipma_entries
                        .iter()
                        .find(|e| e.item_id == tid)
                        .map(|ip| {
                            ip.associations
                                .iter()
                                .filter_map(|&(i, e)| {
                                    meta.props.get(i as usize - 1).map(|p| (p.raw.clone(), e))
                                })
                                .collect()
                        })
                        .unwrap_or_default();
                    tiles.push((tp, tprops));
                }
            }
        }
    }
    let mut item_type = [0u8; 4];
    item_type.copy_from_slice(
        skin_info
            .itype
            .as_bytes()
            .get(..4)
            .ok_or("assemble: invalid carrier item type")?,
    );
    Ok(ExtractedCarrier {
        item_type,
        payload,
        tiles,
        props,
        width,
        height,
    })
}

pub(crate) fn find_existing_aux_by_uri(meta: &isobmff::ParsedMeta, uri: &str) -> Option<u32> {
    for item in &meta.items {
        if let Some(ipma) = meta.ipma_entries.iter().find(|e| e.item_id == item.item_id) {
            for &(idx, _) in &ipma.associations {
                if let Some(prop) = meta.props.get(idx as usize - 1) {
                    if aux_c_uri(&prop.raw) == Some(uri) {
                        return Some(item.item_id);
                    }
                }
            }
        }
    }
    None
}

fn verify_aspect_orientation_parity(
    primary_dims: (u32, u32),
    mask_dims: (u32, u32),
    role: &str,
) -> Result<(), String> {
    let (pw, ph) = primary_dims;
    let (mw, mh) = mask_dims;
    if pw == ph || mw == mh {
        return Ok(());
    }
    if (pw > ph) != (mw > mh) {
        return Err(format!(
            "assemble: orientation mismatch on {role}: mask {mw}x{mh} opposes primary {pw}x{ph}"
        ));
    }
    Ok(())
}

struct PreservedMetaChildren {
    hdlr: Vec<u8>,
    dinf: Vec<u8>,
    pitm: Vec<u8>,
    idat: Vec<u8>,
    extra: Vec<u8>,
}

fn extract_preserved_meta_children(
    data: &[u8],
    meta_box: &isobmff::BoxHeader,
) -> PreservedMetaChildren {
    let meta_children = parse_boxes(data, meta_box.data_start + 4, meta_box.data_end);
    let mut preserved = PreservedMetaChildren {
        hdlr: Vec::new(),
        dinf: Vec::new(),
        pitm: Vec::new(),
        idat: Vec::new(),
        extra: Vec::new(),
    };
    for ch in &meta_children {
        let slice = &data[ch.box_start..ch.data_end];
        match &ch.btype {
            b"hdlr" => preserved.hdlr = slice.to_vec(),
            b"dinf" => preserved.dinf = slice.to_vec(),
            b"pitm" => preserved.pitm = slice.to_vec(),
            b"idat" => preserved.idat = slice.to_vec(),
            b"iinf" | b"iloc" | b"iref" | b"iprp" => {}
            _ => preserved.extra.extend_from_slice(slice),
        }
    }
    preserved
}

fn rebuild_meta_box_with_iloc(
    preserved: &PreservedMetaChildren,
    iinf_box: &[u8],
    iref_box: &[u8],
    iprp_box: &[u8],
    iloc_box: &[u8],
) -> Vec<u8> {
    let mut inner = vec![0u8; 4];
    inner.extend_from_slice(&preserved.hdlr);
    inner.extend_from_slice(&preserved.dinf);
    inner.extend_from_slice(&preserved.pitm);
    inner.extend_from_slice(iinf_box);
    inner.extend_from_slice(iref_box);
    inner.extend_from_slice(iprp_box);
    inner.extend_from_slice(&preserved.idat);
    inner.extend_from_slice(&preserved.extra);
    inner.extend_from_slice(iloc_box);
    make_box(b"meta", &inner)
}

fn build_iprp_for_items(
    parsed: &isobmff::ParsedMeta,
    keep_item: impl Fn(u32) -> bool,
    extra_items: &[(u32, &[(Vec<u8>, bool)])],
) -> Vec<u8> {
    let mut ipco_boxes: Vec<Vec<u8>> = Vec::new();
    let mut ipco_lookup: HashMap<Vec<u8>, u32> = HashMap::new();
    let mut intern_prop = |raw: Vec<u8>| -> u32 {
        if let Some(&idx) = ipco_lookup.get(&raw) {
            return idx;
        }
        let idx = ipco_boxes.len() as u32 + 1;
        ipco_lookup.insert(raw.clone(), idx);
        ipco_boxes.push(raw);
        idx
    };

    let mut all_ipma: Vec<IpmaEntry> = Vec::new();
    for entry in &parsed.ipma_entries {
        if !keep_item(entry.item_id) {
            continue;
        }
        let mut assocs = Vec::with_capacity(entry.associations.len());
        for &(old_idx, ess) in &entry.associations {
            if let Some(prop) = old_idx
                .checked_sub(1)
                .and_then(|i| parsed.props.get(i as usize))
            {
                assocs.push((intern_prop(prop.raw.clone()), ess));
            }
        }
        if !assocs.is_empty() {
            all_ipma.push(IpmaEntry {
                item_id: entry.item_id,
                associations: assocs,
            });
        }
    }
    for &(item_id, props) in extra_items {
        if !props.is_empty() {
            let mut assocs = Vec::with_capacity(props.len());
            for (raw, ess) in props {
                assocs.push((intern_prop(raw.clone()), *ess));
            }
            all_ipma.push(IpmaEntry {
                item_id,
                associations: assocs,
            });
        }
    }
    all_ipma.sort_by_key(|e| e.item_id);

    let ipma_pl = isobmff::make_ipma_payload(parsed.ipma_flags, all_ipma.iter());
    let ipco_payload: Vec<u8> = ipco_boxes.into_iter().flatten().collect();
    make_box(
        b"iprp",
        &[
            make_box(b"ipco", &ipco_payload),
            make_box(b"ipma", &ipma_pl),
        ]
        .concat(),
    )
}

const SEMANTIC_AUX_URI_PREFIX: &str = "tag:apple.com,2026:photo:aux:semantic";
const PERSON_MATTE_URI: &str = "tag:apple.com,2026:photo:aux:semanticpersonmatte";
const TEXTURE_PROCESSING_FLAG_BIT: u32 = 0x0020_2000;

#[derive(Debug)]
pub(crate) enum ExistingStyles3State {
    Absent,
    StandardPlaceholders {
        has_texture: bool,
        has_mattes: bool,
        item_ids: HashSet<u32>,
    },
    CompleteNonPlaceholder,
    InvalidPartial(String),
}

fn has_subslice(haystack: &[u8], needle: &[u8]) -> bool {
    !needle.is_empty() && haystack.windows(needle.len()).any(|w| w == needle)
}

fn is_xdremux_standard_texture_plist(payload: &[u8]) -> bool {
    let Ok(dict) = crate::styles_bplist::read_dict(payload) else {
        return false;
    };
    let Some(seed) = dict.iter().find_map(|(k, v)| match (k.as_str(), v) {
        ("FilmGrainSeed", PlistValue::Int(s)) => Some(*s),
        _ => None,
    }) else {
        return false;
    };
    let Ok(expected) = crate::styles_bplist::read_dict(&texture_info_payload(seed)) else {
        return false;
    };
    dict.len() == expected.len()
        && expected
            .iter()
            .all(|(ek, ev)| dict.iter().any(|(k, v)| k == ek && v == ev))
}

fn verify_xdremux_standard_placeholders(
    data: &[u8],
    parsed: &isobmff::ParsedMeta,
    texture_items: &[u32],
    semantic_items: &[(u32, String, String)],
    has_native_0019_bit: bool,
    has_semantic_fsinc: bool,
) -> Result<HashSet<u32>, String> {
    if has_native_0019_bit {
        return Err("Exif MakerNote 0x0019 texture processing bit is already set".into());
    }
    if has_semantic_fsinc {
        return Err("native fsincMattes XMP metadata is present".into());
    }
    if semantic_items
        .iter()
        .any(|(_, _, uri)| uri == PERSON_INSTANCES_URI)
    {
        return Err("native semanticpersoninstances data is present".into());
    }
    if texture_items.len() > 1 {
        return Err(format!(
            "expected at most 1 texture_styles item, found {}",
            texture_items.len()
        ));
    }

    let mut placeholder_ids = HashSet::new();
    if let Some(&tex_id) = texture_items.first() {
        let payload = iso_validate::read_item_payload(data, parsed, tex_id)
            .map_err(|e| format!("unreadable texture_styles payload: {e}"))?;
        if !is_xdremux_standard_texture_plist(&payload) {
            return Err("texture_styles plist differs from XDRemux Standard placeholder".into());
        }
        placeholder_ids.insert(tex_id);
    }

    if !semantic_items.is_empty() {
        let expected_urns = crate::semantic_mattes::SEMANTIC_MATTE_URNS;
        if semantic_items.len() != expected_urns.len() {
            return Err(format!(
                "expected {} semantic matte placeholders, found {}",
                expected_urns.len(),
                semantic_items.len()
            ));
        }
        let mut seen_urns = HashSet::with_capacity(expected_urns.len());
        let (matte_w, matte_h) = crate::semantic_mattes::black_matte_dims();
        let huawei_contour = crate::portrait::huawei_person_contour(data);
        let mut reference_non_person: Option<(&[u8], Vec<u8>)> = None;

        for (item_id, itype, uri) in semantic_items {
            if !expected_urns.contains(&uri.as_str()) {
                return Err(format!("unexpected semantic matte URN '{uri}'"));
            }
            if !seen_urns.insert(uri.as_str()) {
                return Err(format!("duplicate semantic matte URN '{uri}'"));
            }
            if itype != "hvc1" {
                return Err(format!(
                    "non-placeholder semantic matte item type '{itype}'"
                ));
            }
            let ipma = parsed
                .ipma_entries
                .iter()
                .find(|e| e.item_id == *item_id)
                .ok_or_else(|| format!("semantic matte item {item_id} missing ipma"))?;
            let mut dims = None;
            let mut hvcc = None;
            for &(idx, _) in &ipma.associations {
                let Some(prop) = idx
                    .checked_sub(1)
                    .and_then(|i| parsed.props.get(i as usize))
                else {
                    continue;
                };
                if let Ok((w, h)) = isobmff::ispe_dimensions(&prop.raw) {
                    dims = Some((w, h));
                } else if prop.raw.len() >= 8 && &prop.raw[4..8] == b"hvcC" {
                    hvcc = Some(&prop.raw[8..]);
                }
            }
            let dims = dims.ok_or_else(|| format!("semantic matte {uri} missing ispe"))?;
            let hvcc = hvcc.ok_or_else(|| format!("semantic matte {uri} missing hvcC"))?;
            let payload = iso_validate::read_item_payload(data, parsed, *item_id)
                .map_err(|e| format!("unreadable semantic matte {uri}: {e}"))?;

            if uri != PERSON_MATTE_URI {
                if dims != (matte_w, matte_h) {
                    return Err(format!(
                        "semantic matte {uri} dimensions {}x{} differ from placeholder {matte_w}x{matte_h}",
                        dims.0, dims.1
                    ));
                }
                if let Some((ref_hvcc, ref_payload)) = &reference_non_person {
                    if hvcc != *ref_hvcc || payload != *ref_payload {
                        return Err(format!(
                            "semantic matte {uri} differs from shared XDRemux Standard placeholder"
                        ));
                    }
                } else {
                    let dec =
                        crate::heif_item_decode::decode_item_components8(data, parsed, *item_id)
                            .map_err(|e| format!("decode placeholder matte {uri}: {e}"))?;
                    if dec.width != matte_w
                        || dec.height != matte_h
                        || dec.channels != 1
                        || dec.pixels.iter().any(|&px| px != 0)
                    {
                        return Err(format!(
                            "semantic matte {uri} has non-zero placeholder pixels"
                        ));
                    }
                    reference_non_person = Some((hvcc, payload));
                }
            } else {
                let dec = crate::heif_item_decode::decode_item_components8(data, parsed, *item_id)
                    .map_err(|e| format!("decode semanticpersonmatte: {e}"))?;
                let matches_black = dims == (matte_w, matte_h)
                    && dec.width == matte_w
                    && dec.height == matte_h
                    && dec.channels == 1
                    && dec.pixels.iter().all(|&px| px == 0);
                let matches_huawei_contour = huawei_contour.as_ref().is_some_and(|(_, cw, ch)| {
                    dims == (*cw, *ch) && dec.width == *cw && dec.height == *ch && dec.channels == 1
                });
                if !matches_black && !matches_huawei_contour {
                    return Err(format!(
                        "semantic matte {uri} differs from XDRemux Standard placeholder"
                    ));
                }
            }
            placeholder_ids.insert(*item_id);
        }
    }

    Ok(placeholder_ids)
}

fn collect_semantic_aux_items(parsed: &isobmff::ParsedMeta) -> Vec<(u32, String, String)> {
    let mut semantic_items = Vec::new();
    for item in &parsed.items {
        let Some(ipma) = parsed
            .ipma_entries
            .iter()
            .find(|e| e.item_id == item.item_id)
        else {
            continue;
        };
        for &(idx, _) in &ipma.associations {
            let Some(prop) = idx
                .checked_sub(1)
                .and_then(|i| parsed.props.get(i as usize))
            else {
                continue;
            };
            if let Some(uri) = aux_c_uri(&prop.raw) {
                if uri.starts_with(SEMANTIC_AUX_URI_PREFIX) {
                    semantic_items.push((item.item_id, item.itype.clone(), uri.to_string()));
                    break;
                }
            }
        }
    }
    semantic_items
}

pub(crate) fn has_active_semantic_mattes(parsed: &isobmff::ParsedMeta) -> bool {
    !collect_semantic_aux_items(parsed).is_empty()
}

pub(crate) fn inspect_existing_styles3_state(data: &[u8]) -> Result<ExistingStyles3State, String> {
    let parsed = isobmff::parse_source_meta(data)?;
    let texture_items = collect_texture_style_items(&parsed);
    let semantic_items = collect_semantic_aux_items(&parsed);

    let semantic_id_set: HashSet<u32> = semantic_items.iter().map(|(id, _, _)| *id).collect();
    let has_semantic_fsinc = parsed.items.iter().any(|i| {
        if i.itype != "mime" {
            return false;
        }
        let Ok(pl) = iso_validate::read_item_payload(data, &parsed, i.item_id) else {
            return false;
        };
        if !has_subslice(&pl, b"fsincMattes")
            && !has_subslice(&pl, b"http://ns.apple.com/fsinc/1.0/")
        {
            return false;
        }
        if has_subslice(&pl, b"InstanceMaskReferenceKey") {
            return true;
        }
        parsed.refs.iter().any(|r| {
            r.rtype == "cdsc"
                && r.from == i.item_id
                && r.to.iter().any(|target| semantic_id_set.contains(target))
        })
    });

    let has_native_0019_bit = parsed
        .items
        .iter()
        .find(|i| i.itype == "Exif")
        .and_then(|i| iso_validate::read_item_payload(data, &parsed, i.item_id).ok())
        .and_then(|pl| read_apple_exif_processing_flags(&pl))
        .is_some_and(|flags| (flags & TEXTURE_PROCESSING_FLAG_BIT) != 0);

    if texture_items.is_empty() && semantic_items.is_empty() {
        if has_semantic_fsinc {
            return Ok(ExistingStyles3State::InvalidPartial(
                "unidentifiable partial texture/matte metadata bytes in source".into(),
            ));
        }
        return Ok(ExistingStyles3State::Absent);
    }

    match verify_xdremux_standard_placeholders(
        data,
        &parsed,
        &texture_items,
        &semantic_items,
        has_native_0019_bit,
        has_semantic_fsinc,
    ) {
        Ok(item_ids) => Ok(ExistingStyles3State::StandardPlaceholders {
            has_texture: !texture_items.is_empty(),
            has_mattes: !semantic_items.is_empty(),
            item_ids,
        }),
        Err(reason) => {
            let mut part_urns = HashSet::new();
            for (_, _, uri) in &semantic_items {
                if crate::semantic_mattes::SEMANTIC_MATTE_URNS.contains(&uri.as_str()) {
                    part_urns.insert(uri.as_str());
                }
            }
            let valid_tex_bplist = texture_items.len() == 1
                && iso_validate::read_item_payload(data, &parsed, texture_items[0])
                    .ok()
                    .and_then(|pl| crate::styles_bplist::read_dict(&pl).ok())
                    .is_some();
            if valid_tex_bplist
                && part_urns.len() == crate::semantic_mattes::SEMANTIC_MATTE_URNS.len()
            {
                Ok(ExistingStyles3State::CompleteNonPlaceholder)
            } else {
                Ok(ExistingStyles3State::InvalidPartial(format!(
                    "existing partial/non-placeholder texture or semantic matte data cannot be overwritten: {reason}"
                )))
            }
        }
    }
}

/// Explicit redo replaces only the texture graph. The source file, HDR,
/// Styles 2 and independent portrait resources stay untouched.
pub(crate) fn texture_base_for_redo(
    data: &[u8],
    meta: &isobmff::ParsedMeta,
) -> Result<Option<(Vec<u8>, Option<u64>)>, String> {
    let mut remove = match inspect_existing_styles3_state(data)? {
        ExistingStyles3State::Absent => return Ok(None),
        ExistingStyles3State::InvalidPartial(reason) => return Err(reason),
        ExistingStyles3State::StandardPlaceholders { item_ids, .. } => item_ids,
        ExistingStyles3State::CompleteNonPlaceholder => {
            crate::verify_style_state(data, 3, crate::StylesCheck::PortableRedo)?;
            let mut ids: HashSet<_> = collect_texture_style_items(meta).into_iter().collect();
            for (id, _, uri) in collect_semantic_aux_items(meta) {
                if uri == PERSON_INSTANCES_URI
                    || crate::semantic_mattes::SEMANTIC_MATTE_URNS.contains(&uri.as_str())
                {
                    ids.insert(id);
                }
            }
            ids
        }
    };
    let seed = collect_texture_style_items(meta).first().and_then(|&id| {
        let bytes = iso_validate::read_item_payload(data, meta, id).ok()?;
        crate::styles_bplist::read_dict(&bytes)
            .ok()?
            .into_iter()
            .find_map(|(k, v)| match (k.as_str(), v) {
                ("FilmGrainSeed", PlistValue::Int(seed)) => Some(seed),
                _ => None,
            })
    });
    let hair = find_existing_aux_by_uri(meta, HAIR_MATTE_URI);
    // Remove fsinc references and private tiles of the replaced items, never
    // shared tiles or a metadata item also describing an unrelated resource.
    for r in &meta.refs {
        if r.rtype == "cdsc"
            && r.to.iter().any(|id| remove.contains(id))
            && r.to
                .iter()
                .all(|id| remove.contains(id) || Some(*id) == hair)
            && meta
                .items
                .iter()
                .any(|i| i.item_id == r.from && i.itype == "mime")
        {
            let xmp = iso_validate::read_item_payload(data, meta, r.from)?;
            if has_subslice(&xmp, b"fsincMattes")
                || has_subslice(&xmp, b"http://ns.apple.com/fsinc/1.0/")
            {
                // Only discard a hair matte produced as part of this texture set.
                remove.extend(&r.to);
                remove.insert(r.from);
            }
        }
    }
    let tiles: Vec<_> = meta
        .refs
        .iter()
        .filter(|r| r.rtype == "dimg" && remove.contains(&r.from))
        .flat_map(|r| r.to.iter().copied())
        .filter(|id| {
            !meta
                .refs
                .iter()
                .any(|r| !remove.contains(&r.from) && r.to.contains(id))
        })
        .collect();
    remove.extend(tiles);
    Ok(Some((strip_items_for_texture_redo(data, &remove)?, seed)))
}

/// Strip replaced texture items in the texture redo path and compact the old
/// `mdat` payload so bytes owned exclusively by removed items (and stale
/// unreferenced payload ranges left by earlier appends) are not carried
/// forward. `strip_items_from_heif` used by other pipelines is left unchanged.
pub(crate) fn strip_items_for_texture_redo(
    data: &[u8],
    remove_ids: &HashSet<u32>,
) -> Result<Vec<u8>, String> {
    if remove_ids.is_empty() {
        return Ok(data.to_vec());
    }
    if let Some(out) = strip_items_reclaim_mdat(data, remove_ids)? {
        return Ok(out);
    }
    strip_items_from_heif(data, remove_ids)
}

/// Returns `Ok(None)` when the file layout is outside the recognizable
/// single-`mdat`-after-`meta` layout (caller then falls back to non-reclaiming
/// stripping). Kept item payloads and shared extents are preserved verbatim.
fn strip_items_reclaim_mdat(
    data: &[u8],
    remove_ids: &HashSet<u32>,
) -> Result<Option<Vec<u8>>, String> {
    let top = parse_boxes(data, 0, data.len());
    if top.iter().any(|b| b.data_end > data.len()) {
        return Ok(None);
    }
    let mdat_boxes: Vec<&isobmff::BoxHeader> = top.iter().filter(|b| b.btype == *b"mdat").collect();
    if mdat_boxes.len() != 1 {
        return Ok(None);
    }
    let mdat_box = mdat_boxes[0];
    let Some(meta_box) = top.iter().find(|b| b.btype == *b"meta") else {
        return Ok(None);
    };
    if meta_box.data_end > mdat_box.box_start || mdat_box.data_start - mdat_box.box_start != 8 {
        return Ok(None);
    }

    let parsed = isobmff::parse_source_meta(data)?;
    let kept_items: Vec<&isobmff::ItemInfo> = parsed
        .items
        .iter()
        .filter(|i| !remove_ids.contains(&i.item_id))
        .collect();
    if kept_items.is_empty() {
        return Ok(None);
    }
    let max_item_id = kept_items.iter().map(|i| i.item_id).max().unwrap_or(0);
    let iprp_box = build_iprp_for_items(&parsed, |id| !remove_ids.contains(&id), &[]);
    let infe_boxes: Vec<Vec<u8>> = kept_items.iter().map(|i| i.raw_infe.clone()).collect();
    let iinf_ver = parsed
        .iinf_version
        .max(if infe_boxes.len() > u16::MAX as usize {
            1
        } else {
            0
        });
    let iinf_box = isobmff::make_iinf_box(iinf_ver, &infe_boxes);

    let kept_irefs: Vec<IrefEntry> = parsed
        .refs
        .iter()
        .filter(|r| !remove_ids.contains(&r.from))
        .filter_map(|r| {
            let to: Vec<u32> =
                r.to.iter()
                    .copied()
                    .filter(|id| !remove_ids.contains(id))
                    .collect();
            if to.is_empty() {
                None
            } else {
                Some(IrefEntry {
                    rtype: r.rtype.clone(),
                    from: r.from,
                    to,
                })
            }
        })
        .collect();
    let orig_iref_ver = parse_boxes(data, meta_box.data_start + 4, meta_box.data_end)
        .into_iter()
        .find(|b| &b.btype == b"iref")
        .map(|b| data[b.data_start])
        .unwrap_or(0);
    let iref_ver = orig_iref_ver.max(if max_item_id > u16::MAX as u32 { 1 } else { 0 });
    let iref_box = make_iref_full_box(iref_ver, &kept_irefs);
    let preserved = extract_preserved_meta_children(data, meta_box);
    if preserved.pitm.is_empty() {
        return Ok(None);
    }

    // Collect file-offset mdat extents of kept items and verify all other
    // file-offset extents lie inside non-meta, non-mdat boxes.
    let (ms0, me0) = (mdat_box.data_start as u64, mdat_box.data_end as u64);
    let mut intervals: Vec<(u64, u64)> = Vec::new();
    for ent in &parsed.iloc_entries {
        if remove_ids.contains(&ent.item_id)
            || ent.construction_method != 0
            || ent.data_reference_index != 0
        {
            continue;
        }
        for &(off, len) in &ent.extents {
            if len == 0 || off.checked_add(len).is_none() || off + len > data.len() as u64 {
                return Ok(None);
            }
            if off >= ms0 && off + len <= me0 {
                intervals.push((off, off + len));
            } else {
                let in_plain_box = top.iter().any(|b| {
                    &b.btype != b"meta"
                        && &b.btype != b"mdat"
                        && (b.box_start as u64) <= off
                        && (off + len) <= b.data_end as u64
                });
                if !in_plain_box {
                    return Ok(None);
                }
            }
        }
    }
    if intervals.is_empty() {
        return Ok(None);
    }
    intervals.sort_unstable();
    let mut merged: Vec<(u64, u64)> = Vec::with_capacity(intervals.len());
    for (s, e) in intervals {
        if let Some(last) = merged.last_mut() {
            if s <= last.1 {
                last.1 = last.1.max(e);
                continue;
            }
        }
        merged.push((s, e));
    }

    let mut new_mdat_payload = Vec::new();
    let mut merged_rel: Vec<(u64, u64, u64)> = Vec::with_capacity(merged.len());
    for (s, e) in &merged {
        let rel = new_mdat_payload.len() as u64;
        new_mdat_payload.extend_from_slice(&data[*s as usize..*e as usize]);
        merged_rel.push((*s, *e, rel));
    }
    let new_mdat_box_size = 8 + new_mdat_payload.len();
    if new_mdat_box_size >= u32::MAX as usize {
        return Ok(None);
    }

    // Pass 1: dummy iloc with unmapped offsets (same byte width as final iloc).
    let dummy_entries: Vec<IlocEntry> = parsed
        .iloc_entries
        .iter()
        .filter(|ent| !remove_ids.contains(&ent.item_id))
        .cloned()
        .collect();
    let dummy_iloc = make_iloc_box(&dummy_entries);
    let new_meta_len =
        rebuild_meta_box_with_iloc(&preserved, &iinf_box, &iref_box, &iprp_box, &dummy_iloc).len();

    // Ordered mapping blocks (old_start, old_end, new_start) for every retained
    // region of the file outside dropped mdat gaps.
    let mut blocks: Vec<(u64, u64, u64)> = Vec::new();
    let mut cursor_old = 0u64;
    let mut cursor_new = 0u64;
    for b in &top {
        let bs = b.box_start as u64;
        let be = b.data_end as u64;
        if cursor_old < bs {
            blocks.push((cursor_old, bs, cursor_new));
            cursor_new += bs - cursor_old;
        }
        if &b.btype == b"meta" {
            blocks.push((bs, be, cursor_new));
            cursor_new += new_meta_len as u64;
        } else if &b.btype == b"mdat" {
            blocks.push((bs, b.data_start as u64, cursor_new));
            cursor_new += 8;
            for &(s, e, _) in &merged_rel {
                blocks.push((s, e, cursor_new));
                cursor_new += e - s;
            }
        } else {
            blocks.push((bs, be, cursor_new));
            cursor_new += be - bs;
        }
        cursor_old = be;
    }
    if cursor_old < data.len() as u64 {
        blocks.push((cursor_old, data.len() as u64, cursor_new));
    }

    let map_extent = |off: u64, len: u64| -> Option<(u64, u64)> {
        for &(bs, be, ns) in &blocks {
            if bs <= off && off + len <= be {
                let mapped = ns + (off - bs);
                if mapped + len < u32::MAX as u64 {
                    return Some((mapped, len));
                }
                return None;
            }
        }
        None
    };

    let mut final_entries = Vec::with_capacity(dummy_entries.len());
    for ent in &parsed.iloc_entries {
        if remove_ids.contains(&ent.item_id) {
            continue;
        }
        if ent.construction_method != 0 || ent.data_reference_index != 0 {
            final_entries.push(ent.clone());
            continue;
        }
        let mut extents = Vec::with_capacity(ent.extents.len());
        for &(off, len) in &ent.extents {
            let Some(mapped) = map_extent(off, len) else {
                return Ok(None);
            };
            extents.push(mapped);
        }
        final_entries.push(IlocEntry {
            item_id: ent.item_id,
            construction_method: ent.construction_method,
            data_reference_index: ent.data_reference_index,
            extents,
        });
    }
    let final_iloc = make_iloc_box(&final_entries);
    if final_iloc.len() != dummy_iloc.len() {
        return Ok(None);
    }
    let final_meta =
        rebuild_meta_box_with_iloc(&preserved, &iinf_box, &iref_box, &iprp_box, &final_iloc);
    if final_meta.len() != new_meta_len {
        return Ok(None);
    }

    let mut out = Vec::new();
    cursor_old = 0;
    for b in &top {
        if (cursor_old as usize) < b.box_start {
            out.extend_from_slice(&data[cursor_old as usize..b.box_start]);
        }
        if &b.btype == b"meta" {
            out.extend_from_slice(&final_meta);
        } else if &b.btype == b"mdat" {
            write_u32be(new_mdat_box_size as u32, &mut out);
            out.extend_from_slice(b"mdat");
            out.extend_from_slice(&new_mdat_payload);
        } else {
            out.extend_from_slice(&data[b.box_start..b.data_end]);
        }
        cursor_old = b.data_end as u64;
    }
    if (cursor_old as usize) < data.len() {
        out.extend_from_slice(&data[cursor_old as usize..]);
    }
    Ok(Some(out))
}

pub(crate) fn strip_items_from_heif(
    data: &[u8],
    remove_ids: &HashSet<u32>,
) -> Result<Vec<u8>, String> {
    if remove_ids.is_empty() {
        return Ok(data.to_vec());
    }
    let top = parse_boxes(data, 0, data.len());
    let meta_box = top
        .iter()
        .find(|b| &b.btype == b"meta")
        .ok_or("strip: meta box not found")?;
    let parsed = isobmff::parse_source_meta(data)?;

    let kept_items: Vec<&isobmff::ItemInfo> = parsed
        .items
        .iter()
        .filter(|i| !remove_ids.contains(&i.item_id))
        .collect();
    let max_item_id = kept_items.iter().map(|i| i.item_id).max().unwrap_or(0);
    let iprp_box = build_iprp_for_items(&parsed, |id| !remove_ids.contains(&id), &[]);

    let infe_boxes: Vec<Vec<u8>> = kept_items.iter().map(|i| i.raw_infe.clone()).collect();
    let iinf_ver = parsed
        .iinf_version
        .max(if infe_boxes.len() > u16::MAX as usize {
            1
        } else {
            0
        });
    let iinf_box = isobmff::make_iinf_box(iinf_ver, &infe_boxes);

    let kept_irefs: Vec<IrefEntry> = parsed
        .refs
        .iter()
        .filter(|r| !remove_ids.contains(&r.from))
        .filter_map(|r| {
            let to: Vec<u32> =
                r.to.iter()
                    .copied()
                    .filter(|id| !remove_ids.contains(id))
                    .collect();
            if to.is_empty() {
                None
            } else {
                Some(IrefEntry {
                    rtype: r.rtype.clone(),
                    from: r.from,
                    to,
                })
            }
        })
        .collect();
    let orig_iref_ver = parse_boxes(data, meta_box.data_start + 4, meta_box.data_end)
        .into_iter()
        .find(|b| &b.btype == b"iref")
        .map(|b| data[b.data_start])
        .unwrap_or(0);
    let iref_ver = orig_iref_ver.max(if max_item_id > u16::MAX as u32 { 1 } else { 0 });
    let iref_box = make_iref_full_box(iref_ver, &kept_irefs);

    let preserved = extract_preserved_meta_children(data, meta_box);
    let old_meta_end = meta_box.data_end;
    let build_iloc = |delta_meta: i64| -> Vec<IlocEntry> {
        parsed
            .iloc_entries
            .iter()
            .filter(|ent| !remove_ids.contains(&ent.item_id))
            .map(|ent| {
                if ent.construction_method == 1 {
                    ent.clone()
                } else {
                    let extents = ent
                        .extents
                        .iter()
                        .map(|&(off, len)| {
                            let abs = if off as usize >= old_meta_end {
                                (off as i64 + delta_meta) as u64
                            } else {
                                off
                            };
                            (abs, len)
                        })
                        .collect();
                    IlocEntry {
                        item_id: ent.item_id,
                        construction_method: ent.construction_method,
                        data_reference_index: ent.data_reference_index,
                        extents,
                    }
                }
            })
            .collect()
    };

    let dummy_iloc = make_iloc_box(&build_iloc(0));
    let new_meta_dummy =
        rebuild_meta_box_with_iloc(&preserved, &iinf_box, &iref_box, &iprp_box, &dummy_iloc);
    let delta_meta = new_meta_dummy.len() as i64 - meta_box.size as i64;
    let final_iloc = make_iloc_box(&build_iloc(delta_meta));
    if final_iloc.len() != dummy_iloc.len() {
        return Err("strip: iloc length changed between passes".into());
    }
    let final_meta =
        rebuild_meta_box_with_iloc(&preserved, &iinf_box, &iref_box, &iprp_box, &final_iloc);

    let mut out = Vec::with_capacity((data.len() as i64 + delta_meta).max(0) as usize);
    out.extend_from_slice(&data[..meta_box.box_start]);
    out.extend_from_slice(&final_meta);
    out.extend_from_slice(&data[meta_box.data_end..]);
    Ok(out)
}

/// Assemble a native-inferred Texture Styles `texture_styles` plist and encoded L8
/// auxiliary matte carriers onto `source`, preserving HDR/Styles2/portrait/XMP/MakerNote
/// state and patching Apple MakerNote `ImageProcessingFlags` (`0x0019 |= 0x0020_2000`).
pub fn assemble_texture_styles_heif(
    source: &[u8],
    plist_bytes: &[u8],
    part_masks: &[TextureMaskCarrier],
    instance_masks: &[TextureMaskCarrier],
) -> Result<Vec<u8>, String> {
    if has_texture_style_metadata(source) {
        return Err("assemble: source already carries Photographic Styles 3 metadata".into());
    }
    let extract = |input: &[TextureMaskCarrier]| {
        input
            .iter()
            .map(|m| {
                Ok(EncodedMask {
                    auxiliary_type: m.auxiliary_type.clone(),
                    instance_reference_key: m.instance_reference_key.clone(),
                    carrier: extract_skin_carrier(&m.codec_heic)?,
                })
            })
            .collect::<Result<Vec<_>, String>>()
    };
    assemble_encoded_masks(
        source,
        plist_bytes,
        extract(part_masks)?,
        extract(instance_masks)?,
    )
}

/// A coded matte from a native carrier or the in-process HEVC encoder.
pub(crate) struct EncodedMask {
    auxiliary_type: String,
    instance_reference_key: Option<String>,
    carrier: ExtractedCarrier,
}

impl EncodedMask {
    pub(crate) fn from_l8(
        uri: &str,
        key: Option<String>,
        pixels: &[u8],
        width: u32,
        height: u32,
    ) -> Result<Self, String> {
        let (payload, hvcc) = crate::semantic_mattes::encode_gray(pixels, width, height)?;
        Ok(Self {
            auxiliary_type: uri.into(),
            instance_reference_key: key,
            carrier: ExtractedCarrier {
                item_type: *b"hvc1",
                payload,
                width,
                height,
                tiles: vec![],
                props: vec![
                    (isobmff::make_ispe_box(width, height), false),
                    (isobmff::PIXI_MONO8_BOX.to_vec(), false),
                    (make_box(b"hvcC", &hvcc), true),
                ],
            },
        })
    }

    /// Encode multiple same-size 8-bit mattes in one HEVC encoder session.
    ///
    /// All masks in Portable conversion share one matte size, so running them
    /// through a single `encode_tiles` batch avoids opening a separate encoder
    /// session per mask and shares one `hvcC` parameter-set record.
    pub(crate) fn from_l8_batch(
        items: &[(String, Option<String>, Vec<u8>)],
        width: u32,
        height: u32,
    ) -> Result<Vec<Self>, String> {
        if items.is_empty() {
            return Ok(Vec::new());
        }
        if items.len() == 1 {
            let (uri, key, pixels) = &items[0];
            return Ok(vec![Self::from_l8(
                uri,
                key.clone(),
                pixels,
                width,
                height,
            )?]);
        }
        for (_, _, pixels) in items {
            if pixels.len() != (width as usize) * (height as usize) {
                return Err("matte batch: pixel buffer size does not match extent".into());
            }
        }
        let refs: Vec<&[u8]> = items.iter().map(|(_, _, p)| p.as_slice()).collect();
        let encoded = crate::hevc::encode_tiles(
            &refs,
            width,
            height,
            1,
            false,
            crate::hevc::HevcContent::Matte,
        )
        .map_err(|e| format!("matte batch HEVC encode: {e}"))?;
        if encoded.streams.len() != items.len() {
            return Err(format!(
                "matte batch HEVC encode produced {} streams for {} mattes",
                encoded.streams.len(),
                items.len()
            ));
        }
        let chroma = encoded.chroma_format_idc();
        let hvcc = crate::hevc::extract_hvcc_config_with_chroma(&encoded.streams[0], chroma)
            .ok_or("matte batch hvcC extraction failed")?;
        let hvc_c_box = make_box(b"hvcC", &hvcc);
        Ok(items
            .iter()
            .zip(&encoded.streams)
            .map(|((uri, key, _), stream)| {
                let idr = crate::hevc::drop_parameter_nals(stream);
                let payload = crate::hevc::hevc_byte_stream_to_length_prefixed(&idr);
                Self {
                    auxiliary_type: uri.clone(),
                    instance_reference_key: key.clone(),
                    carrier: ExtractedCarrier {
                        item_type: *b"hvc1",
                        payload,
                        width,
                        height,
                        tiles: vec![],
                        props: vec![
                            (isobmff::make_ispe_box(width, height), false),
                            (isobmff::PIXI_MONO8_BOX.to_vec(), false),
                            (hvc_c_box.clone(), true),
                        ],
                    },
                }
            })
            .collect())
    }
}

pub(crate) fn assemble_encoded_masks(
    source: &[u8],
    plist_bytes: &[u8],
    part_masks: Vec<EncodedMask>,
    instance_masks: Vec<EncodedMask>,
) -> Result<Vec<u8>, String> {
    let (people_count, plist_keys) = validate_texture_plist_contract(plist_bytes)?;
    if people_count != instance_masks.len() {
        return Err(format!(
            "assemble: plist reports {people_count} people but {} instance masks supplied",
            instance_masks.len()
        ));
    }

    let mut seen_part_uris = HashSet::new();
    for pm in &part_masks {
        if pm.instance_reference_key.is_some() {
            return Err(format!(
                "assemble: part mask {} unexpectedly carries instance_reference_key",
                pm.auxiliary_type
            ));
        }
        if !seen_part_uris.insert(pm.auxiliary_type.as_str()) {
            return Err(format!(
                "assemble: duplicate part mask auxiliary_type {}",
                pm.auxiliary_type
            ));
        }
    }
    let mut inst_by_key = HashMap::new();
    for im in instance_masks {
        if im.auxiliary_type != PERSON_INSTANCES_URI {
            return Err(format!(
                "assemble: instance mask has wrong auxiliary_type {}",
                im.auxiliary_type
            ));
        }
        let Some(ref key) = im.instance_reference_key else {
            return Err("assemble: instance mask missing instance_reference_key".into());
        };
        if key.is_empty() || !key.is_ascii() {
            return Err(format!("assemble: invalid instance_reference_key '{key}'"));
        }
        if inst_by_key.insert(key.clone(), im.carrier).is_some() {
            return Err(format!(
                "assemble: duplicate instance_reference_key '{key}'"
            ));
        }
    }
    for key in &plist_keys {
        if !inst_by_key.contains_key(key.as_str()) {
            return Err(format!(
                "assemble: plist references instanceMaskReferenceKey '{key}' missing from masks"
            ));
        }
    }

    let top = parse_boxes(source, 0, source.len());
    let meta_box = top
        .iter()
        .find(|b| &b.btype == b"meta")
        .ok_or("assemble: meta box not found")?;
    let mdat_box = top
        .iter()
        .find(|b| &b.btype == b"mdat")
        .ok_or("assemble: mdat box not found")?;
    if meta_box.box_start >= mdat_box.box_start {
        return Err("assemble: expected meta box before mdat".into());
    }

    let parsed = isobmff::parse_source_meta(source)?;
    let primary_id = parsed.primary_id;
    let primary_dims = isobmff::primary_image_dimensions(&parsed)
        .ok_or("assemble: primary image missing ispe dimensions")?;
    let tmap_id = isobmff::primary_tone_map(&parsed).map(|(t, _)| t);

    // HEIF applies transforms in ipma order. Keep the same chain on all
    // storage-aligned matte items, including mirror-before-rotate captures.
    let mut transforms: Vec<_> = parsed
        .ipma_entries
        .iter()
        .find(|e| e.item_id == primary_id)
        .into_iter()
        .flat_map(|ip| &ip.associations)
        .filter_map(|&(idx, _)| parsed.props.iter().find(|p| p.index == idx))
        .filter(|p| matches!(p.ptype.as_str(), "irot" | "imir"))
        .map(|p| (p.raw.clone(), true))
        .collect();
    if transforms.is_empty() {
        transforms.push((isobmff::make_irot_box(0), true));
    }

    let targets_for_aux: Vec<u32> = match tmap_id {
        Some(t) => vec![primary_id, t],
        None => vec![primary_id],
    };

    let mut replaced_payloads: BTreeMap<u32, Vec<u8>> = BTreeMap::new();
    if let Some(exif_item) = parsed.items.iter().find(|i| i.itype == "Exif") {
        let exif_bytes = iso_validate::read_item_payload(source, &parsed, exif_item.item_id)?;
        if let Some(patched_exif) =
            patch_apple_exif_processing_flags(&exif_bytes, APPLE_IMAGE_PROCESSING_FLAG_TEXTURE)?
        {
            replaced_payloads.insert(exif_item.item_id, patched_exif);
        }
    }

    let mut next_id = parsed.items.iter().map(|i| i.item_id).max().unwrap_or(0) + 1;
    let mut alloc_id = || {
        let id = next_id;
        next_id += 1;
        id
    };

    struct NewItem {
        item_id: u32,
        itype: [u8; 4],
        flags: u32,
        name: String,
        content_type: String,
        payload: Vec<u8>,
        props: Vec<(Vec<u8>, bool)>,
    }
    let mut new_items: Vec<NewItem> = Vec::new();
    let mut new_irefs: Vec<IrefEntry> = Vec::new();

    let ts_id = alloc_id();
    new_items.push(NewItem {
        item_id: ts_id,
        itype: *b"uri ",
        flags: 1,
        name: "metadata".into(),
        content_type: TEXTURE_STYLES_URI.into(),
        payload: plist_bytes.to_vec(),
        props: Vec::new(),
    });
    new_irefs.push(IrefEntry {
        rtype: "cdsc".into(),
        from: ts_id,
        to: targets_for_aux.clone(),
    });

    let build_aux_props = |carrier_props: &[(Vec<u8>, bool)], uri: &str| -> Vec<(Vec<u8>, bool)> {
        let mut out = Vec::new();
        for (pb, _) in carrier_props {
            let t = &pb[4..8];
            if t == b"ispe" || t == b"pixi" {
                out.push((pb.clone(), false));
            }
        }
        out.push((make_aux_c_box(uri), true));
        for (pb, _) in carrier_props {
            if &pb[4..8] == b"hvcC" {
                out.push((pb.clone(), true));
            }
        }
        out.extend_from_slice(&transforms);
        out
    };

    let mut new_part_ids = Vec::new();
    for pm in part_masks {
        if pm.auxiliary_type == HAIR_MATTE_URI
            && find_existing_aux_by_uri(&parsed, HAIR_MATTE_URI).is_some()
        {
            continue;
        }
        let carrier = pm.carrier;
        verify_aspect_orientation_parity(
            primary_dims,
            (carrier.width, carrier.height),
            &pm.auxiliary_type,
        )?;
        let aux_id = alloc_id();
        if carrier.tiles.is_empty() {
            new_items.push(NewItem {
                item_id: aux_id,
                itype: carrier.item_type,
                flags: 1,
                name: String::new(),
                content_type: String::new(),
                payload: carrier.payload,
                props: build_aux_props(&carrier.props, &pm.auxiliary_type),
            });
        } else {
            let mut tile_ids = Vec::with_capacity(carrier.tiles.len());
            for (tp, tprops) in carrier.tiles {
                let tid = alloc_id();
                tile_ids.push(tid);
                new_items.push(NewItem {
                    item_id: tid,
                    itype: *b"hvc1",
                    flags: 1,
                    name: String::new(),
                    content_type: String::new(),
                    payload: tp,
                    props: tprops,
                });
            }
            new_items.push(NewItem {
                item_id: aux_id,
                itype: *b"grid",
                flags: 1,
                name: String::new(),
                content_type: String::new(),
                payload: carrier.payload,
                props: build_aux_props(&carrier.props, &pm.auxiliary_type),
            });
            new_irefs.push(IrefEntry {
                rtype: "dimg".into(),
                from: aux_id,
                to: tile_ids,
            });
        }
        new_irefs.push(IrefEntry {
            rtype: "auxl".into(),
            from: aux_id,
            to: targets_for_aux.clone(),
        });
        new_part_ids.push(aux_id);
    }

    if !new_part_ids.is_empty() {
        let xmp_id = alloc_id();
        new_items.push(NewItem {
            item_id: xmp_id,
            itype: *b"mime",
            flags: 1,
            name: String::new(),
            content_type: "application/rdf+xml".into(),
            payload: make_fsinc_xmp(None),
            props: Vec::new(),
        });
        new_irefs.push(IrefEntry {
            rtype: "cdsc".into(),
            from: xmp_id,
            to: new_part_ids,
        });
    }

    for key in &plist_keys {
        let carrier = inst_by_key.remove(key).ok_or("missing instance carrier")?;
        verify_aspect_orientation_parity(
            primary_dims,
            (carrier.width, carrier.height),
            &format!("semanticpersoninstances:{key}"),
        )?;
        let inst_id = alloc_id();
        new_items.push(NewItem {
            item_id: inst_id,
            itype: carrier.item_type,
            flags: 1,
            name: String::new(),
            content_type: String::new(),
            payload: carrier.payload,
            props: build_aux_props(&carrier.props, PERSON_INSTANCES_URI),
        });
        new_irefs.push(IrefEntry {
            rtype: "auxl".into(),
            from: inst_id,
            to: targets_for_aux.clone(),
        });
        let xmp_id = alloc_id();
        new_items.push(NewItem {
            item_id: xmp_id,
            itype: *b"mime",
            flags: 1,
            name: String::new(),
            content_type: "application/rdf+xml".into(),
            payload: make_fsinc_xmp(Some(key)),
            props: Vec::new(),
        });
        new_irefs.push(IrefEntry {
            rtype: "cdsc".into(),
            from: xmp_id,
            to: vec![inst_id],
        });
    }

    let extra_ipma: Vec<(u32, &[(Vec<u8>, bool)])> = new_items
        .iter()
        .map(|ni| (ni.item_id, ni.props.as_slice()))
        .collect();
    let max_item_id = next_id - 1;
    let iprp_box = build_iprp_for_items(&parsed, |_| true, &extra_ipma);

    let use_v3_infe = max_item_id > u16::MAX as u32;
    let mut infe_rows: Vec<(u32, Vec<u8>)> = parsed
        .items
        .iter()
        .map(|i| (i.item_id, i.raw_infe.clone()))
        .collect();
    for ni in &new_items {
        infe_rows.push((
            ni.item_id,
            make_infe_box_full(
                ni.item_id,
                &ni.itype,
                ni.flags,
                &ni.name,
                &ni.content_type,
                use_v3_infe,
            ),
        ));
    }
    infe_rows.sort_by_key(|r| r.0);
    let infe_boxes: Vec<Vec<u8>> = infe_rows.into_iter().map(|r| r.1).collect();
    let iinf_ver = if infe_boxes.len() > u16::MAX as usize {
        1
    } else {
        0
    };
    let iinf_box = isobmff::make_iinf_box(iinf_ver, &infe_boxes);

    let mut all_irefs = parsed.refs.clone();
    all_irefs.extend(new_irefs);
    let iref_ver = if use_v3_infe { 1 } else { 0 };
    let iref_box = make_iref_full_box(iref_ver, &all_irefs);

    let preserved = extract_preserved_meta_children(source, meta_box);

    let mut appended_mdat = Vec::new();
    let mut rel_extents: BTreeMap<u32, (usize, usize)> = BTreeMap::new();
    for (&iid, payload) in &replaced_payloads {
        let off = appended_mdat.len();
        appended_mdat.extend_from_slice(payload);
        rel_extents.insert(iid, (off, payload.len()));
    }
    for ni in &new_items {
        let off = appended_mdat.len();
        appended_mdat.extend_from_slice(&ni.payload);
        rel_extents.insert(ni.item_id, (off, ni.payload.len()));
    }

    let old_mdat_payload = &source[mdat_box.data_start..mdat_box.data_end];
    let new_mdat_payload_len = old_mdat_payload.len() + appended_mdat.len();
    if new_mdat_payload_len + 8 >= u32::MAX as usize {
        return Err("assemble: combined mdat exceeds 4 GiB limit".into());
    }
    let old_meta_end = meta_box.data_end;
    let old_mdat_data_start = mdat_box.data_start;

    let build_meta_with_iloc = |iloc_box: &[u8]| -> Vec<u8> {
        rebuild_meta_box_with_iloc(&preserved, &iinf_box, &iref_box, &iprp_box, iloc_box)
    };

    let build_iloc = |delta_meta: i64, delta_mdat: i64, append_base: u64| -> Vec<IlocEntry> {
        let mut entries: Vec<IlocEntry> = Vec::new();
        for ent in &parsed.iloc_entries {
            if let Some(&(rel_off, len)) = rel_extents.get(&ent.item_id) {
                entries.push(IlocEntry {
                    item_id: ent.item_id,
                    construction_method: 0,
                    data_reference_index: 0,
                    extents: vec![(append_base + rel_off as u64, len as u64)],
                });
            } else if ent.construction_method == 1 {
                entries.push(ent.clone());
            } else {
                let extents = ent
                    .extents
                    .iter()
                    .map(|&(off, len)| {
                        let abs = if off as usize >= old_mdat_data_start {
                            (off as i64 + delta_mdat) as u64
                        } else if off as usize >= old_meta_end {
                            (off as i64 + delta_meta) as u64
                        } else {
                            off
                        };
                        (abs, len)
                    })
                    .collect();
                entries.push(IlocEntry {
                    item_id: ent.item_id,
                    construction_method: ent.construction_method,
                    data_reference_index: ent.data_reference_index,
                    extents,
                });
            }
        }
        for ni in &new_items {
            let &(rel_off, len) = rel_extents.get(&ni.item_id).unwrap();
            entries.push(IlocEntry {
                item_id: ni.item_id,
                construction_method: 0,
                data_reference_index: 0,
                extents: vec![(append_base + rel_off as u64, len as u64)],
            });
        }
        entries.sort_by_key(|e| e.item_id);
        entries
    };

    let dummy_iloc = make_iloc_box(&build_iloc(0, 0, 0));
    let new_meta_dummy = build_meta_with_iloc(&dummy_iloc);
    let delta_meta = new_meta_dummy.len() as i64 - meta_box.size as i64;

    let mut pre_mdat_len = 0usize;
    for b in &top {
        if &b.btype == b"mdat" {
            break;
        }
        if &b.btype == b"meta" {
            pre_mdat_len += new_meta_dummy.len();
        } else {
            pre_mdat_len += b.size;
        }
    }
    let new_mdat_data_start = pre_mdat_len + 8;
    let delta_mdat = new_mdat_data_start as i64 - old_mdat_data_start as i64;
    let append_base = (new_mdat_data_start + old_mdat_payload.len()) as u64;

    let final_iloc = make_iloc_box(&build_iloc(delta_meta, delta_mdat, append_base));
    if final_iloc.len() != dummy_iloc.len() {
        return Err("assemble: iloc length changed between passes".into());
    }
    let final_meta = build_meta_with_iloc(&final_iloc);

    let mut out = Vec::with_capacity(source.len() + appended_mdat.len() + 4096);
    for b in &top {
        if &b.btype == b"meta" {
            out.extend_from_slice(&final_meta);
        } else if &b.btype == b"mdat" {
            write_u32be((8 + new_mdat_payload_len) as u32, &mut out);
            out.extend_from_slice(b"mdat");
            out.extend_from_slice(old_mdat_payload);
            out.extend_from_slice(&appended_mdat);
        } else {
            out.extend_from_slice(&source[b.box_start..b.data_end]);
        }
    }
    Ok(out)
}

/// E3 structural + logical invariance + optional native `NeutrinoCore` readback verification.
pub fn verify_assembled_texture_heif(
    source: &[u8],
    assembled: &[u8],
    expected_people: usize,
    expected_keys: &[String],
    verify_native_readback: bool,
) -> Result<(), String> {
    verify_assembled_texture_heif_with_cancel(
        source,
        assembled,
        expected_people,
        expected_keys,
        verify_native_readback,
        0,
    )
}

/// Cancellable variant of [`verify_assembled_texture_heif`].
pub fn verify_assembled_texture_heif_with_cancel(
    source: &[u8],
    assembled: &[u8],
    expected_people: usize,
    expected_keys: &[String],
    verify_native_readback: bool,
    cancel_handle: u32,
) -> Result<(), String> {
    let src_meta = isobmff::parse_source_meta(source)
        .map_err(|e| format!("verify: parse source meta: {e}"))?;
    let out_meta = isobmff::parse_source_meta(assembled)
        .map_err(|e| format!("verify: parse assembled meta: {e}"))?;

    if src_meta.primary_id != out_meta.primary_id {
        return Err("verify: primary_id changed".into());
    }

    let ts_items: Vec<&ItemInfo> = out_meta
        .items
        .iter()
        .filter(|i| {
            i.itype == "uri "
                && i.raw_infe
                    .windows(TEXTURE_STYLES_URI.len())
                    .any(|w| w == TEXTURE_STYLES_URI.as_bytes())
        })
        .collect();
    if ts_items.len() != 1 {
        return Err(format!(
            "verify: expected 1 texture_styles item, found {}",
            ts_items.len()
        ));
    }
    let ts_payload = iso_validate::read_item_payload(assembled, &out_meta, ts_items[0].item_id)?;
    let (pcount, pkeys) = validate_texture_plist_contract(&ts_payload)?;
    if pcount != expected_people || pkeys != expected_keys {
        return Err(format!(
            "verify: plist people=({pcount}, {pkeys:?}) != expected=({expected_people}, {expected_keys:?})"
        ));
    }

    let mut part_uris = HashSet::new();
    let mut hair_count = 0usize;
    let mut inst_xmp_keys: Vec<String> = Vec::new();
    let mut aux_ids: Vec<u32> = Vec::new();
    for item in &out_meta.items {
        let Some(ipma) = out_meta
            .ipma_entries
            .iter()
            .find(|e| e.item_id == item.item_id)
        else {
            continue;
        };
        let mut uri_found = None;
        for &(idx, _) in &ipma.associations {
            if let Some(prop) = out_meta.props.get(idx as usize - 1) {
                if let Some(u) = aux_c_uri(&prop.raw) {
                    uri_found = Some(u.to_string());
                    break;
                }
            }
        }
        let Some(uri) = uri_found else {
            continue;
        };
        if uri == HAIR_MATTE_URI {
            hair_count += 1;
            aux_ids.push(item.item_id);
        } else if uri == PERSON_INSTANCES_URI {
            aux_ids.push(item.item_id);
            let payload = iso_validate::read_item_payload(assembled, &out_meta, item.item_id)?;
            if payload.is_empty() {
                return Err(format!("verify: empty instance item {}", item.item_id));
            }
            let xmp_id = out_meta
                .refs
                .iter()
                .find(|r| r.rtype == "cdsc" && r.to.contains(&item.item_id))
                .map(|r| r.from)
                .ok_or_else(|| format!("verify: instance {} missing cdsc XMP", item.item_id))?;
            let xmp = String::from_utf8(iso_validate::read_item_payload(
                assembled, &out_meta, xmp_id,
            )?)
            .map_err(|_| "verify: non-utf8 fsincMattes XMP")?;
            let start = xmp
                .find("<fsincMattes:InstanceMaskReferenceKey>")
                .ok_or("verify: instance XMP missing InstanceMaskReferenceKey")?
                + "<fsincMattes:InstanceMaskReferenceKey>".len();
            let end = xmp[start..]
                .find("</fsincMattes:InstanceMaskReferenceKey>")
                .ok_or("verify: instance XMP malformed closing tag")?
                + start;
            inst_xmp_keys.push(xmp[start..end].to_string());
        } else if uri.starts_with("tag:apple.com,2026:photo:aux:") {
            aux_ids.push(item.item_id);
            if !part_uris.insert(uri.clone()) {
                return Err(format!("verify: duplicate 2026 matte URN {uri}"));
            }
            let payload = iso_validate::read_item_payload(assembled, &out_meta, item.item_id)?;
            if payload.is_empty() {
                return Err(format!("verify: empty part matte {uri}"));
            }
        }
    }
    if hair_count != 1 {
        return Err(format!(
            "verify: expected 1 semantichairmatte, found {hair_count}"
        ));
    }
    if part_uris.len() != 12 {
        return Err(format!(
            "verify: expected 12 tag:apple.com,2026 part mattes, found {}",
            part_uris.len()
        ));
    }
    if inst_xmp_keys != expected_keys {
        return Err(format!(
            "verify: instance XMP keys {inst_xmp_keys:?} != expected {expected_keys:?}"
        ));
    }
    for aid in aux_ids {
        let linked = out_meta
            .refs
            .iter()
            .any(|r| r.rtype == "auxl" && r.from == aid && r.to.contains(&out_meta.primary_id));
        if !linked {
            return Err(format!("verify: aux item {aid} missing auxl -> primary"));
        }
    }

    for item in &src_meta.items {
        if item.itype == "Exif" {
            continue;
        }
        if !src_meta
            .iloc_entries
            .iter()
            .any(|e| e.item_id == item.item_id)
        {
            continue;
        }
        let sb = iso_validate::read_item_payload(source, &src_meta, item.item_id)?;
        let ob =
            iso_validate::read_item_payload(assembled, &out_meta, item.item_id).map_err(|e| {
                format!(
                    "verify: source item {} missing in output: {e}",
                    item.item_id
                )
            })?;
        if sb != ob {
            return Err(format!(
                "verify: source item {} ({}) modified by texture assembly",
                item.item_id, item.itype
            ));
        }
    }

    if verify_native_readback {
        let _ = crate::apple_texture::verify_heif_with_native_readback_with_cancel(
            assembled,
            expected_people,
            expected_keys,
            cancel_handle,
        )?;
    }
    Ok(())
}

/// Unified E2+E3/Standard Styles 3 entry point.
///
/// - On macOS 27+ Apple Silicon (`Auto` or `Native`): executes full native inference,
///   assembles real semantic/instance mattes + `texture_styles` plist, patches MakerNote
///   `0x0019`, and passes `NeutrinoCore` readback verification. Any failure returns an
///   explicit stage-tagged error (never falls back to black placeholders).
/// - On unsupported platforms or explicit `TextureInferenceMode::Standard`: emits Standard
///   12 black/contour placeholders and marks `used_native_inference = false`.
pub fn apply_styles3_texture_with_contour(
    source: &[u8],
    grain_seed: u64,
    huawei_contour: Option<&(Vec<u8>, u32, u32)>,
    mode: TextureInferenceMode,
) -> Result<NativeTextureApplyResult, String> {
    apply_styles3_texture_with_contour_and_cancel(source, grain_seed, huawei_contour, mode, 0)
}

/// Cancellable variant of [`apply_styles3_texture_with_contour`].
pub fn apply_styles3_texture_with_contour_and_cancel(
    source: &[u8],
    grain_seed: u64,
    huawei_contour: Option<&(Vec<u8>, u32, u32)>,
    mode: TextureInferenceMode,
    cancel_handle: u32,
) -> Result<NativeTextureApplyResult, String> {
    crate::progress::check_cancelled_for(cancel_handle)?;
    if has_texture_style_metadata(source) {
        return Err("source already carries Photographic Styles 3 metadata".into());
    }
    let valid_contour = huawei_contour.filter(|(pixels, w, h)| {
        *w > 0 && *h > 0 && pixels.len() == (*w as usize).saturating_mul(*h as usize)
    });
    let use_native = crate::apple_texture::should_use_native_texture(mode)?;
    if !use_native {
        let textured = inject_texture_styles(source, grain_seed)
            .map_err(|e| format!("PS3 texture_styles injection failed: {e}"))?;
        let patched = crate::semantic_mattes::inject_semantic_mattes_with(&textured, valid_contour)
            .map_err(|e| format!("PS3 semantic matte injection failed: {e}"))?;
        let mut semantic_flags = crate::styles_native::SemanticFlags::default();
        if let Some((pixels, _, _)) = valid_contour {
            semantic_flags.measure("semanticpersonmatte", pixels);
        }
        return Ok(NativeTextureApplyResult {
            semantic_flags,
            bytes: patched,
            used_native_inference: false,
            used_huawei_contour: valid_contour.is_some(),
            people_count: 0,
            instance_keys: Vec::new(),
            timings: None,
        });
    }

    let t0 = std::time::Instant::now();
    let mut inferred =
        crate::apple_texture::infer_texture_styles_with_cancel(source, grain_seed, cancel_handle)?;
    crate::progress::check_cancelled_for(cancel_handle)?;

    // When a real Huawei RfDataB person contour is present, align it to primary
    // coded storage orientation and preserve it on `semanticpersonmatte`.
    let mut used_huawei_contour = false;
    if let Some((pixels, cw, ch)) = valid_contour {
        let (rot_pixels, rw, rh) = crate::apple_texture::transform_l8_upright_to_storage(
            pixels,
            *cw,
            *ch,
            inferred.source_orientation,
        )?;
        let person_heic = crate::apple_texture::encode_l8_plane_with_native_adapter(
            &rot_pixels,
            rw,
            rh,
            cancel_handle,
        )?;
        const PERSON_MATTE_URI: &str = "tag:apple.com,2026:photo:aux:semanticpersonmatte";
        if let Some(slot) = inferred
            .part_masks
            .iter_mut()
            .find(|m| m.auxiliary_type == PERSON_MATTE_URI)
        {
            slot.codec_heic = person_heic;
        } else {
            inferred.part_masks.push(TextureMaskCarrier {
                auxiliary_type: PERSON_MATTE_URI.to_string(),
                codec_heic: person_heic,
                instance_reference_key: None,
            });
        }
        inferred
            .semantic_flags
            .measure("semanticpersonmatte", &rot_pixels);
        used_huawei_contour = true;
        crate::progress::check_cancelled_for(cancel_handle)?;
    }

    let t_asm = std::time::Instant::now();
    let assembled = assemble_texture_styles_heif(
        source,
        &inferred.plist_bytes,
        &inferred.part_masks,
        &inferred.instance_masks,
    )?;
    inferred.timings.assemble_ms = t_asm.elapsed().as_millis() as u64;
    crate::progress::check_cancelled_for(cancel_handle)?;

    let t_rb = std::time::Instant::now();
    verify_assembled_texture_heif_with_cancel(
        source,
        &assembled,
        inferred.people_count,
        &inferred.instance_keys,
        true,
        cancel_handle,
    )?;
    inferred.timings.readback_ms = t_rb.elapsed().as_millis() as u64;
    inferred.timings.total_ms = t0.elapsed().as_millis() as u64;

    Ok(NativeTextureApplyResult {
        semantic_flags: inferred.semantic_flags,
        bytes: assembled,
        used_native_inference: true,
        used_huawei_contour,
        people_count: inferred.people_count,
        instance_keys: inferred.instance_keys,
        timings: Some(inferred.timings),
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn batch_matte_encode_matches_single_session_shared_hvcc() {
        let (w, h) = (64u32, 48u32);
        let mk = |k: u8| -> Vec<u8> {
            (0..(w * h) as usize)
                .map(|i| ((i / (k as usize + 3)) % 255) as u8)
                .collect()
        };
        let items = vec![
            ("uri.part.0".to_string(), None, mk(1)),
            ("uri.part.1".to_string(), None, mk(7)),
            (
                "uri.inst".to_string(),
                Some("DerivedVisionInstance1".into()),
                mk(19),
            ),
        ];
        let batch = EncodedMask::from_l8_batch(&items, w, h).unwrap();
        assert_eq!(batch.len(), 3);
        for (b, (uri, key, _)) in batch.iter().zip(&items) {
            assert_eq!(b.auxiliary_type, uri.as_str());
            assert_eq!(&b.instance_reference_key, key);
            assert_eq!((b.carrier.width, b.carrier.height), (w, h));
            assert!(!b.carrier.payload.is_empty());
        }
        let hvcc = |m: &EncodedMask| -> Vec<u8> {
            m.carrier
                .props
                .iter()
                .find(|(p, _)| p.iter().skip(4).take(4).eq(b"hvcC"))
                .unwrap()
                .0
                .clone()
        };
        assert_eq!(hvcc(&batch[0]), hvcc(&batch[1]));
        assert_eq!(hvcc(&batch[1]), hvcc(&batch[2]));
        assert_ne!(batch[0].carrier.payload, batch[1].carrier.payload);
    }

    use super::*;

    #[test]
    fn fsinc_xmp_and_validation_enforce_contract() {
        let xmp_part = String::from_utf8(make_fsinc_xmp(None)).unwrap();
        assert!(xmp_part.contains("FSINCMatteVersion>0<"));
        assert!(!xmp_part.contains("InstanceMaskReferenceKey"));

        let xmp_inst = String::from_utf8(make_fsinc_xmp(Some("DerivedVisionInstance1"))).unwrap();
        assert!(xmp_inst.contains("<fsincMattes:InstanceMaskReferenceKey>DerivedVisionInstance1</fsincMattes:InstanceMaskReferenceKey>"));

        let bad_plist = b"not a bplist";
        assert!(validate_texture_plist_contract(bad_plist).is_err());

        let zero_p = texture_info_payload(42);
        let (cnt, keys) = validate_texture_plist_contract(&zero_p).unwrap();
        assert_eq!((cnt, keys), (0, vec![]));

        let mut w = BplistWriter::new();
        let dup_person = serde_json::json!({
            "faceROI": {"x": 0.1, "y": 0.1, "width": 0.2, "height": 0.2},
            "faceSkinROI": {"x": 0.1, "y": 0.1, "width": 0.2, "height": 0.2},
            "instanceROI": {"x": 0.0, "y": 0.0, "width": 1.0, "height": 1.0},
            "instanceMaskReferenceKey": "DerivedVisionInstance1",
            "imageStats": {"Mattify": {"SkipPerson": false}}
        });
        let root_val = serde_json::json!({
            "Preset": "Standard",
            "CaptureType": "LF",
            "CaptureMode": "Still",
            "PortType": "PortTypeBack",
            "HardwareModel": "iPhone19,2",
            "TextureStylePeopleDataVersion": 3u64,
            "FilmGrainSeed": 7u64,
            "TextureStylePostProcessedPeopleData": [dup_person.clone(), dup_person]
        });
        let top = w.add_json_value(&root_val).unwrap();
        let bytes = w.finish(top);
        assert!(validate_texture_plist_contract(&bytes).is_err());
    }

    #[test]
    fn makernote_0x0019_patch_preserves_uuid_and_tag84() {
        let mut exif = vec![0, 0, 0, 6];
        exif.extend_from_slice(b"Exif\0\0");
        exif.extend_from_slice(&crate::sdr_source::minimal_exif_tiff("2026:07:23 12:00:00"));
        let mn = crate::styles_scaffold::compose_styles_maker_note(&exif).unwrap();
        exif = crate::styles_scaffold::inject_maker_note(&exif, &mn).unwrap();

        let patched = patch_apple_exif_processing_flags(&exif, APPLE_IMAGE_PROCESSING_FLAG_TEXTURE)
            .unwrap()
            .expect("should insert 0x0019");
        let tag84 = crate::styles_scaffold::read_tag84_from_exif(&patched)
            .unwrap()
            .expect("tag 84 must remain readable after 0x0019 insertion");
        assert!(crate::styles_scaffold::tag84_has_required_keys(&tag84));
        assert!(
            patch_apple_exif_processing_flags(&patched, APPLE_IMAGE_PROCESSING_FLAG_TEXTURE)
                .unwrap()
                .is_none()
        );
    }

    #[test]
    fn orientation_parity_guard_rejects_90_deg_mismatch() {
        assert!(verify_aspect_orientation_parity((4032, 3024), (1024, 768), "skin").is_ok());
        assert!(verify_aspect_orientation_parity((4032, 3024), (768, 1024), "skin").is_err());
        assert!(verify_aspect_orientation_parity((1000, 1000), (768, 1024), "skin").is_ok());
    }

    struct SyntheticItem {
        id: u32,
        itype: [u8; 4],
        cm: u16,
        exts: Vec<(u64, u64)>,
    }

    fn build_synthetic_heif(
        items: &[SyntheticItem],
        mdat_payload: &[u8],
        idat_bytes: &[u8],
        primary_id: u16,
        refs: &[IrefEntry],
        trailing_box: &[u8],
        mdat_first: bool,
    ) -> Vec<u8> {
        let ftyp = make_box(b"ftyp", b"heic\0\0\0\0mif1heic");
        let pitm = make_box(
            b"pitm",
            &[0, 0, 0, 0, (primary_id >> 8) as u8, primary_id as u8],
        );
        let ispe = isobmff::make_ispe_box(64, 64);
        let mut ipco = ispe.clone();
        ipco.extend_from_slice(&isobmff::make_ispe_box(16, 16));
        let ipma_entries: Vec<IpmaEntry> = items
            .iter()
            .map(|it| IpmaEntry {
                item_id: it.id,
                associations: vec![(1, true)],
            })
            .collect();
        let iprp = make_box(
            b"iprp",
            &[
                make_box(b"ipco", &ipco),
                make_box(b"ipma", &isobmff::make_ipma_payload(0, ipma_entries.iter())),
            ]
            .concat(),
        );
        let infes: Vec<Vec<u8>> = items
            .iter()
            .map(|it| make_infe_box_full(it.id, &it.itype, 0, "", "", false))
            .collect();
        let iinf = isobmff::make_iinf_box(0, &infes);
        let iref = make_iref_full_box(0, refs);
        let mut idat = Vec::new();
        if !idat_bytes.is_empty() {
            idat = make_box(b"idat", idat_bytes);
        }

        let build_meta = |iloc_bytes: &[u8]| {
            let mut inner = vec![0u8; 4]; // meta version/flags
            inner.extend_from_slice(&pitm);
            inner.extend_from_slice(&iinf);
            inner.extend_from_slice(&iref);
            inner.extend_from_slice(&iprp);
            inner.extend_from_slice(&idat);
            inner.extend_from_slice(iloc_bytes);
            make_box(b"meta", &inner)
        };

        // Build once with placeholder offsets of identical byte width to find mdat start.
        let dummy_ilocs: Vec<IlocEntry> = items
            .iter()
            .map(|it| IlocEntry {
                item_id: it.id,
                construction_method: it.cm,
                data_reference_index: 0,
                extents: it.exts.clone(),
            })
            .collect();
        let meta0 = build_meta(&make_iloc_box(&dummy_ilocs));
        let trailing = if trailing_box.is_empty() {
            Vec::new()
        } else {
            make_box(b"free", trailing_box)
        };
        let mdat_hdr_len = 8usize;
        let meta_pos = if mdat_first {
            ftyp.len() + 8 + mdat_payload.len()
        } else {
            ftyp.len()
        };
        let mdat_data_start = if mdat_first {
            ftyp.len() + mdat_hdr_len
        } else {
            meta_pos + meta0.len() + mdat_hdr_len
        };
        let mdat_box = make_box(b"mdat", mdat_payload);

        let real_ilocs: Vec<IlocEntry> = items
            .iter()
            .map(|it| IlocEntry {
                item_id: it.id,
                construction_method: it.cm,
                data_reference_index: 0,
                extents: it
                    .exts
                    .iter()
                    .map(|&(off, len)| {
                        let abs = if it.cm == 1 {
                            off
                        } else {
                            mdat_data_start as u64 + off
                        };
                        (abs, len)
                    })
                    .collect(),
            })
            .collect();
        let meta1 = build_meta(&make_iloc_box(&real_ilocs));
        assert_eq!(
            meta1.len(),
            meta0.len(),
            "iloc width must be value-independent"
        );

        let mut out = ftyp;
        if mdat_first {
            out.extend_from_slice(&mdat_box);
            out.extend_from_slice(&meta1);
        } else {
            out.extend_from_slice(&meta1);
            out.extend_from_slice(&mdat_box);
        }
        out.extend_from_slice(&trailing);
        out
    }

    #[test]
    fn texture_redo_reclaims_exclusive_mdat_and_preserves_shared_and_kept() {
        let mut mdat = Vec::new();
        mdat.extend(std::iter::repeat(0xA1u8).take(100)); // 0..100 primary
        mdat.extend(std::iter::repeat(0xB2u8).take(20)); // 100..120 removed exclusive
        mdat.extend(std::iter::repeat(0xB5u8).take(60)); // 120..180 shared with kept item 5
        mdat.extend(std::iter::repeat(0xB2u8).take(70)); // 180..250 removed exclusive
        mdat.extend(std::iter::repeat(0xC3u8).take(100)); // 250..350 removed matte
        mdat.extend(std::iter::repeat(0xD4u8).take(50)); // 350..400 hair matte (kept)
        mdat.extend(std::iter::repeat(0xE5u8).take(40)); // 400..440 fully shared by kept 6 and removed 7
        mdat.extend(std::iter::repeat(0xEEu8).take(30)); // 440..470 unreferenced stale bytes

        let idat_bytes = b"idat-payload-xyz".to_vec();
        let items = vec![
            SyntheticItem {
                id: 1,
                itype: *b"hvc1",
                cm: 0,
                exts: vec![(0, 100)],
            },
            SyntheticItem {
                id: 2,
                itype: *b"uri ",
                cm: 0,
                exts: vec![(100, 150)],
            },
            SyntheticItem {
                id: 3,
                itype: *b"hvc1",
                cm: 0,
                exts: vec![(250, 100)],
            },
            SyntheticItem {
                id: 4,
                itype: *b"hvc1",
                cm: 0,
                exts: vec![(350, 50)],
            },
            SyntheticItem {
                id: 5,
                itype: *b"hvc1",
                cm: 0,
                exts: vec![(120, 60), (10, 10)],
            },
            SyntheticItem {
                id: 6,
                itype: *b"hvc1",
                cm: 0,
                exts: vec![(400, 40)],
            },
            SyntheticItem {
                id: 7,
                itype: *b"hvc1",
                cm: 0,
                exts: vec![(400, 40)],
            },
            SyntheticItem {
                id: 8,
                itype: *b"uri ",
                cm: 1,
                exts: vec![(2, 10)],
            },
        ];
        let refs = vec![
            IrefEntry {
                rtype: "cdsc".into(),
                from: 2,
                to: vec![1],
            },
            IrefEntry {
                rtype: "auxl".into(),
                from: 3,
                to: vec![1],
            },
            IrefEntry {
                rtype: "auxl".into(),
                from: 4,
                to: vec![1],
            },
            IrefEntry {
                rtype: "cdsc".into(),
                from: 5,
                to: vec![1, 2],
            },
            IrefEntry {
                rtype: "dimg".into(),
                from: 7,
                to: vec![6],
            },
        ];
        let src = build_synthetic_heif(&items, &mdat, &idat_bytes, 1, &refs, b"trail", false);
        let orig_meta = isobmff::parse_source_meta(&src).unwrap();
        let mut expected_kept = HashMap::new();
        for it in items.iter().filter(|i| ![2u32, 3, 7].contains(&i.id)) {
            expected_kept.insert(
                it.id,
                iso_validate::read_item_payload(&src, &orig_meta, it.id).unwrap(),
            );
        }

        let remove: HashSet<u32> = [2u32, 3, 7].into_iter().collect();
        let out = strip_items_for_texture_redo(&src, &remove).unwrap();
        let out_meta = isobmff::parse_source_meta(&out).unwrap();
        assert!(out.len() < src.len());
        // Reclaimed: [100..120) 20B + [180..250) 70B + [250..350) 100B + 30B stale = 220B
        // (60B at [120..180) shared by kept item 5 and 40B at [400..440) shared by kept item 6 stay).
        let out_mdat_hdr = parse_boxes(&out, 0, out.len())
            .into_iter()
            .find(|b| b.btype == *b"mdat")
            .unwrap();
        let src_mdat_hdr = parse_boxes(&src, 0, src.len())
            .into_iter()
            .find(|b| b.btype == *b"mdat")
            .unwrap();
        assert_eq!(
            (src_mdat_hdr.data_end - src_mdat_hdr.data_start)
                - (out_mdat_hdr.data_end - out_mdat_hdr.data_start),
            220,
            "only unreferenced/removed-exclusive mdat bytes are reclaimed"
        );
        for id in [1u32, 4, 5, 6, 8] {
            let got = iso_validate::read_item_payload(&out, &out_meta, id).unwrap();
            assert_eq!(got, expected_kept[&id], "kept item {id} payload changed");
        }
        assert!(!out_meta.items.iter().any(|i| remove.contains(&i.item_id)));
        assert!(!out_meta
            .iloc_entries
            .iter()
            .any(|e| remove.contains(&e.item_id)));
        assert!(!out_meta
            .ipma_entries
            .iter()
            .any(|e| remove.contains(&e.item_id)));
        assert!(out_meta
            .refs
            .iter()
            .all(|r| { !remove.contains(&r.from) && r.to.iter().all(|id| !remove.contains(id)) }));
        // Kept refs survive: auxl 4->1 and cdsc 5->1.
        assert!(out_meta
            .refs
            .iter()
            .any(|r| r.rtype == "auxl" && r.from == 4 && r.to == vec![1]));
        assert!(out_meta
            .refs
            .iter()
            .any(|r| r.rtype == "cdsc" && r.from == 5 && r.to == vec![1]));

        // Physically confirm removed unique markers and stale bytes are gone from mdat.
        let out_mdat = parse_boxes(&out, 0, out.len())
            .into_iter()
            .find(|b| b.btype == *b"mdat")
            .unwrap();
        let out_payload = &out[out_mdat.data_start..out_mdat.data_end];
        assert!(!has_subslice(out_payload, &vec![0xB2u8; 30]));
        assert!(!has_subslice(out_payload, &vec![0xC3u8; 30]));
        assert!(!has_subslice(out_payload, &vec![0xEEu8; 20]));
        // Shared segment is still present and referenced.
        assert!(has_subslice(out_payload, &vec![0xB5u8; 60]));
        assert!(has_subslice(out_payload, &vec![0xE5u8; 30]));

        // Old non-reclaiming strip kept the removed bytes; confirm difference.
        let old_strip = strip_items_from_heif(&src, &remove).unwrap();
        assert!(old_strip.len() > out.len() + 150);

        // Also verify non-reclaiming fallback when a kept extent lies inside meta (not in mdat/plain boxes).
    }

    #[test]
    fn texture_redo_reclaims_non_mdat_kept_box_and_falls_back_cleanly() {
        // mdat before meta layout is non-recognizable: fallback must still strip cleanly
        // and keep all retained item payloads readable.
        let mut mdat = Vec::new();
        mdat.extend(std::iter::repeat(0x11u8).take(80));
        mdat.extend(std::iter::repeat(0x22u8).take(120));
        let items = vec![
            SyntheticItem {
                id: 1,
                itype: *b"hvc1",
                cm: 0,
                exts: vec![(0, 80)],
            },
            SyntheticItem {
                id: 2,
                itype: *b"uri ",
                cm: 0,
                exts: vec![(80, 120)],
            },
        ];
        let src = build_synthetic_heif(
            &items,
            &mdat,
            &[],
            1,
            &[IrefEntry {
                rtype: "auxl".into(),
                from: 2,
                to: vec![1],
            }],
            b"",
            true,
        );
        let remove: HashSet<u32> = [2u32].into_iter().collect();
        // Force non-recognizable mdat header (simulate size != 8 by testing via strip_items_reclaim_mdat directly).
        assert!(strip_items_reclaim_mdat(&src, &remove).unwrap().is_none());
        let out = strip_items_for_texture_redo(&src, &remove).unwrap();
        let out_meta = isobmff::parse_source_meta(&out).unwrap();
        assert_eq!(
            iso_validate::read_item_payload(&out, &out_meta, 1).unwrap(),
            vec![0x11u8; 80]
        );
        assert!(!out_meta.items.iter().any(|i| i.item_id == 2));

        // Kept item with an extent in a non-mdat top-level box (trailing free box).
        // Place trailing bytes after mdat and add item 3 pointing into them.
        let mut mdat2 = vec![0x11u8; 80];
        mdat2.extend(vec![0x22u8; 120]);
        let trailing_payload = vec![0x77u8; 40];
        // Compute offsets iteratively: build once to find trailing payload absolute offset.
        let items_pre = vec![
            SyntheticItem {
                id: 1,
                itype: *b"hvc1",
                cm: 0,
                exts: vec![(0, 80)],
            },
            SyntheticItem {
                id: 2,
                itype: *b"uri ",
                cm: 0,
                exts: vec![(80, 120)],
            },
            SyntheticItem {
                id: 3,
                itype: *b"Exif",
                cm: 0,
                exts: vec![(0, 40)],
            },
        ];
        let probe = build_synthetic_heif(&items_pre, &mdat2, &[], 1, &[], &trailing_payload, false);
        let top = parse_boxes(&probe, 0, probe.len());
        let free_box = top.iter().find(|b| b.btype == *b"free").unwrap();
        let mdat_box = top.iter().find(|b| b.btype == *b"mdat").unwrap();
        let rel_off = (free_box.data_start - mdat_box.data_start) as u64;
        let items2 = vec![
            SyntheticItem {
                id: 1,
                itype: *b"hvc1",
                cm: 0,
                exts: vec![(0, 80)],
            },
            SyntheticItem {
                id: 2,
                itype: *b"uri ",
                cm: 0,
                exts: vec![(80, 120)],
            },
            SyntheticItem {
                id: 3,
                itype: *b"Exif",
                cm: 0,
                exts: vec![(rel_off, 40)],
            },
        ];
        let src2 = build_synthetic_heif(&items2, &mdat2, &[], 1, &[], &trailing_payload, false);
        let out2 = strip_items_for_texture_redo(&src2, &remove).unwrap();
        let out_meta2 = isobmff::parse_source_meta(&out2).unwrap();
        assert_eq!(
            iso_validate::read_item_payload(&out2, &out_meta2, 1).unwrap(),
            vec![0x11u8; 80]
        );
        assert_eq!(
            iso_validate::read_item_payload(&out2, &out_meta2, 3).unwrap(),
            trailing_payload
        );
        let m2_out = parse_boxes(&out2, 0, out2.len())
            .into_iter()
            .find(|b| b.btype == *b"mdat")
            .unwrap();
        assert_eq!(
            (mdat2.len() as usize) - (m2_out.data_end - m2_out.data_start),
            120
        );
    }
}
