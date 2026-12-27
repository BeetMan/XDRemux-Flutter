// SPDX-License-Identifier: GPL-3.0-only
//! Resolve the primary's embedded Styles, retaining the original coded orientation.
//! Based on 21Z121Z1/XDRemux (634f1066), xdremux-heif/style_reconstruction.
use super::Result;
use crate::iso_validate::{parse_grid_payload, read_item_payload};
use crate::isobmff::{self as bmff, item_property, make_box, ParsedMeta};
use crate::styles_bplist::{read_dict, PlistValue};

const STYLE_URI: &[u8] = b"tag:apple.com,2023:photo:metadata:styles\0";
const LINEAR_URI: &[u8] = b"tag:apple.com,2023:photo:aux:linearthumbnail\0";
const DELTA_URI: &[u8] = b"tag:apple.com,2023:photo:aux:styledeltamap\0";
pub(super) const APPLE_GAIN_URI: &[u8] = b"urn:com:apple:photo:2020:aux:hdrgainmap\0";

fn linked(meta: &ParsedMeta, id: u32, kind: &str) -> bool {
    meta.refs
        .iter()
        .any(|r| r.rtype == kind && r.from == id && r.to.contains(&meta.primary_id))
}

pub(super) fn auxiliary(meta: &ParsedMeta, uri: &[u8], name: &str) -> Result<u32> {
    let ids = meta.ipma_entries.iter().filter_map(|entry| {
        let id = entry.item_id;
        (linked(meta, id, "auxl")
            && item_property(meta, id, "auxC")
                .and_then(|p| p.raw.get(12..))
                .is_some_and(|v| v.starts_with(uri)))
        .then_some(id)
    });
    unique(ids, name)
}

fn unique(mut ids: impl Iterator<Item = u32>, name: &str) -> Result<u32> {
    let first = ids
        .next()
        .ok_or_else(|| format!("missing {name} linked to primary"))?;
    if ids.next().is_some() {
        return Err(format!("ambiguous {name} linked to primary"));
    }
    Ok(first)
}

pub(super) fn dimensions(meta: &ParsedMeta, id: u32) -> Result<(u32, u32)> {
    let size = item_property(meta, id, "ispe").ok_or_else(|| format!("image {id} has no ispe"))?;
    let (w, h) = bmff::ispe_dimensions(&size.raw)?;
    if w == 0 || h == 0 {
        return Err(format!("image {id} has zero dimensions"));
    }
    Ok((w, h))
}

/// The camera writes either a single HEVC item or one grid over HEVC items.
fn image_ids(source: &[u8], meta: &ParsedMeta, root: u32) -> Result<Vec<u32>> {
    let mut ids = vec![root];
    let kind = |id| {
        meta.items
            .iter()
            .find(|i| i.item_id == id)
            .map(|i| i.itype.as_str())
    };
    if kind(root) == Some("grid") {
        let (rows, columns, w, h) = parse_grid_payload(&read_item_payload(source, meta, root)?)?;
        let tiles = meta
            .refs
            .iter()
            .find(|r| r.rtype == "dimg" && r.from == root)
            .ok_or_else(|| format!("missing dimg tiles for grid {root}"))?;
        if tiles.to.len() != (rows * columns) as usize || dimensions(meta, root)? != (w, h) {
            return Err(format!(
                "grid {root} dimensions or tile count differ from the image"
            ));
        }
        ids.extend_from_slice(&tiles.to);
    }
    let tiles = if ids.len() == 1 { &ids[..] } else { &ids[1..] };
    for &id in tiles {
        if kind(id) != Some("hvc1")
            || item_property(meta, id, "hvcC").is_none_or(|p| p.raw.len() < 31)
        {
            return Err(format!(
                "image {root} requires an HEVC configuration for tile {id}"
            ));
        }
    }
    Ok(ids)
}

/// ImageIO needs a standalone primary to decode raw Apple Log and DeltaMap
/// code values. Reuse the camera's tiles and strip display transforms only
/// on these temporary views. The final image retains the primary transforms.
fn standalone(source: &[u8], meta: &ParsedMeta, root: u32, linear: bool) -> Result<Vec<u8>> {
    let ids = image_ids(source, meta, root)?;
    let mut data = Vec::new();
    let mut entries = Vec::new();
    let mut items = Vec::new();
    for &id in &ids {
        let grid = id == root && ids.len() > 1;
        if linear && !grid {
            let hvcc = &item_property(meta, id, "hvcC")
                .ok_or("missing LinearThumbnail hvcC")?
                .raw;
            if (hvcc[25] & 7, hvcc[26] & 7) != (2, 2) {
                return Err("LinearThumbnail must use 10-bit Apple Log samples".into());
            }
        }
        let payload = read_item_payload(source, meta, id)?;
        if payload.is_empty() {
            return Err(format!("empty auxiliary item {id}"));
        }
        entries.push(bmff::IlocEntry {
            item_id: id,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(data.len() as u64, payload.len() as u64)],
        });
        data.extend(payload);
        items.push(bmff::make_infe_box(
            id,
            if grid { "grid" } else { "hvc1" },
            u32::from(id != root),
        ));
    }
    let mut associations: Vec<_> = meta
        .ipma_entries
        .iter()
        .filter(|e| ids.contains(&e.item_id))
        .cloned()
        .collect();
    for e in &mut associations {
        e.associations.retain(|(idx, _)| {
            !meta
                .props
                .iter()
                .any(|p| p.index == *idx && matches!(p.ptype.as_str(), "auxC" | "irot" | "imir"))
        });
    }
    let properties: Vec<u8> = meta
        .props
        .iter()
        .flat_map(|p| p.raw.iter().copied())
        .collect();
    let mut iprp = make_box(b"ipco", &properties);
    iprp.extend(make_box(
        b"ipma",
        &bmff::make_ipma_payload(0, associations.iter()),
    ));
    let mut tail = bmff::make_iinf_box(0, &items);
    tail.extend(make_box(b"iprp", &iprp));
    if ids.len() > 1 {
        tail.extend(bmff::make_iref_full_box(
            1,
            &[bmff::IrefEntry {
                rtype: "dimg".into(),
                from: root,
                to: ids[1..].to_vec(),
            }],
        ));
    }
    let mut output = make_box(b"ftyp", b"heic\0\0\0\0mif1heic");
    let mut body = vec![0; 4];
    body.extend(make_box(
        b"hdlr",
        b"\0\0\0\0\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0",
    ));
    body.extend(bmff::make_pitm_box(1, root));
    let offset =
        output.len() + 8 + body.len() + bmff::make_iloc_box(&entries).len() + tail.len() + 8;
    for entry in &mut entries {
        entry.extents[0].0 += offset as u64;
    }
    body.extend(bmff::make_iloc_box(&entries));
    body.extend(tail);
    output.extend(make_box(b"meta", &body));
    output.extend(make_box(b"mdat", &data));
    Ok(output)
}

pub(super) struct Styles {
    pub metadata: Vec<u8>,
    pub version: u32,
    pub exposure: Option<f64>,
    pub thumbnail_size: (u32, u32),
    pub linear: Vec<u8>,
    pub delta: Vec<u8>,
}

pub(super) fn extract(source: &[u8], meta: &ParsedMeta) -> Result<Styles> {
    let id = unique(
        meta.items
            .iter()
            .filter(|i| {
                i.itype == "uri "
                    && i.raw_infe.ends_with(STYLE_URI)
                    && linked(meta, i.item_id, "cdsc")
            })
            .map(|i| i.item_id),
        "photographic Styles metadata",
    )?;
    let metadata = read_item_payload(source, meta, id)?;
    let plist = read_dict(&metadata).map_err(|e| format!("Styles property list: {e}"))?;
    let value = |key| plist.iter().find(|(k, _)| k == key).map(|(_, v)| v);
    let version = match value("0") {
        Some(PlistValue::Int(v @ (8 | 9 | 15 | 16))) => *v as u32,
        other => {
            return Err(format!(
                "unsupported Styles metadata version {:?}",
                other.and_then(PlistValue::as_number)
            ))
        }
    };
    if !matches!(value("1"), Some(PlistValue::Data(c)) if !c.is_empty()) {
        return Err("missing Styles coefficients".into());
    }
    let linear = auxiliary(meta, LINEAR_URI, "LinearThumbnail")?;
    let delta = auxiliary(meta, DELTA_URI, "StyleDeltaMap")?;
    let thumbnail_size = dimensions(meta, linear)?;
    let (w, h) = dimensions(meta, meta.primary_id)?;
    let (tw, th) = thumbnail_size;
    if !matches!(thumbnail_size, (1024, 768) | (768, 1024))
        || (w as u64 * th as u64).abs_diff(h as u64 * tw as u64) > w.max(h) as u64
    {
        return Err(format!(
            "LinearThumbnail {tw}x{th} must be 1024x768 in the coded orientation of {w}x{h}"
        ));
    }
    Ok(Styles {
        metadata,
        version,
        exposure: value("4").and_then(PlistValue::as_number),
        thumbnail_size,
        linear: standalone(source, meta, linear, true)?,
        delta: standalone(source, meta, delta, false)?,
    })
}

pub(super) fn verify_primary(
    source: &[u8],
    meta: &ParsedMeta,
    output: &[u8],
    after: &ParsedMeta,
) -> Result<()> {
    let before = image_ids(source, meta, meta.primary_id)?;
    if before != image_ids(output, after, after.primary_id)? {
        return Err("HDR Look changed the primary image tile order".into());
    }
    for id in before {
        if read_item_payload(source, meta, id)? != read_item_payload(output, after, id)?
            || ["hvcC", "ispe", "irot", "imir", "colr"].iter().any(|k| {
                item_property(meta, id, k).map(|p| &p.raw)
                    != item_property(after, id, k).map(|p| &p.raw)
            })
        {
            return Err(format!(
                "HDR Look changed the compressed SDR primary item {id}"
            ));
        }
    }
    Ok(())
}
