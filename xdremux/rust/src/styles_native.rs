//! Native styles writer (R3c): generate the full Apple Photographic Styles
//! payload in Rust — no Swift golden oracle.
//!
//! Runs on top of `scaffold` (R3b): standard output → scaffold equivalent →
//! styles payload, all in one call.
//!
//! Payload layout mirrors the golden Swift identity output:
//!   - delta map: grid of 512×512 neutral tiles (embedded golden IDR
//!     slice + hvcC — content-neutral, photo-independent), auxC
//!     `tag:apple.com,2023:photo:aux:styledeltamap`, output dims ≈ 5/7 ×
//!     primary (see `delta_map_layout`).
//!   - linear thumbnail: real generated preview in Apple Log code space
//!     (see `linear_thumbnail`), auxC `…:linearthumbnail`. Generation
//!     failure aborts the request — no placeholder frame is ever written.
//!   - styles sky matte: zero mono item + matte XMP sidecar (same approach
//!     as scaffold.rs; real segmentation is R4).
//!   - styleMetadata `uri ` item: native bplist. When the linear thumbnail
//!     is generated, key 1 (864 blocks × 30 f16) and key 3 (GTC) are fitted
//!     per image (`styles_fit`); otherwise they fall back to the identity
//!     resources (1.0 at [3,7,11] — verified fixed across the two available
//!     goldens, both 4096×3512).
//!
//! Photo-dependent bplist fields that are currently REFERENCE VALUES from
//! the golden sample (need image decode to compute — blocked on a decoder):
//!   - "i" gain range, "h" headroom, "6" histogram stats, "c"/"d" LUTs.

use crate::isobmff::{self, IlocEntry, IpmaEntry, IrefEntry, ParsedMeta};

use crate::styles_bplist::BplistWriter;
use crate::styles_consts::{DELTA_HVCC_BOX, DELTA_TILE, FIELD_3, FIELD_C, FIELD_D};
use crate::styles_graft::{find_top, top_level_boxes};
use crate::styles_scaffold;

const STYLE_DATA_BLOCKS: usize = 864;
const DELTA_TILE_SIZE: u32 = 512;

/// Styles baseline exposure written as `styleData` plist key 4 and used by the
/// Linear Thumbnail Apple Log encode (the consumer multiplies it back after
/// decoding). Single source of truth for both places.
pub const IDENTITY_BASELINE_EXPOSURE: f32 = 4.0;

fn fitted_size(source_w: u32, source_h: u32, max_w: u32, max_h: u32) -> (u32, u32) {
    let scale = 1.0f64.min((max_w as f64 / source_w as f64).min(max_h as f64 / source_h as f64));
    let w = (((source_w as f64 * scale / 2.0).round() * 2.0) as u32).max(2);
    let h = (((source_h as f64 * scale / 2.0).round() * 2.0) as u32).max(2);
    (w.min(max_w), h.min(max_h))
}

/// Smallest delta-map scale the legacy 2880x2560 cap may produce before the
/// iPhone scale takes over. 2880 / 4096 (the 12 MP case the cap was fitted to)
/// is 0.703, so 4:3 primaries up to 4096 on the long side keep their old size.
const DELTA_LEGACY_MIN_SCALE: f64 = 0.7;

/// Style delta map size and tile grid (`rows`, `cols`) for a primary image.
///
/// iPhone files declare the delta map at about 5/7 of the primary with no upper
/// bound (4032x3024 -> 2880x2160, 8064x6048 -> 5760x4320). Capping it at
/// 2880x2560 made large primaries land on ratios Photos renders badly: a
/// 4416x6624 primary with a 1920x2880 delta map shows a green grid after the
/// style is changed and saved. Primaries the cap shrinks further than
/// `DELTA_LEGACY_MIN_SCALE` therefore use 5/7 and as many 512 px tiles as the
/// size needs; smaller primaries keep the legacy size and 30-tile grid.
fn delta_map_layout(pw: u32, ph: u32) -> (u32, u32, u32, u32) {
    let landscape = pw >= ph;
    let (max_w, max_h, min_rows, min_cols) = if landscape {
        (2880u32, 2560u32, 5u32, 6u32)
    } else {
        (2560, 2880, 6, 5)
    };
    let legacy_scale = (max_w as f64 / pw as f64).min(max_h as f64 / ph as f64);
    let (w, h) = if legacy_scale >= DELTA_LEGACY_MIN_SCALE {
        fitted_size(pw, ph, max_w, max_h)
    } else {
        let even = |v: u32| (((v as f64 * 5.0 / 7.0 / 2.0).round() * 2.0) as u32).max(2);
        (even(pw), even(ph))
    };
    let rows = h.div_ceil(DELTA_TILE_SIZE).max(min_rows);
    let cols = w.div_ceil(DELTA_TILE_SIZE).max(min_cols);
    (w, h, rows, cols)
}

pub fn styles_native(standard: &[u8]) -> Result<Vec<u8>, String> {
    styles_native_with_gain_map(standard, None)
}

/// Like [`styles_native`], but applies an ISO 21496 gain map to the linear
/// thumbnail (path 3 of `docs/research/gainmap-decode-feasibility-20261025.md`:
/// the conversion pipeline already holds the reconstructed gain-map plane in
/// memory, so no HEVC gain-map decode is needed).
pub fn styles_native_with_gain_map(
    standard: &[u8],
    gain_map: Option<&crate::linear_thumbnail::GainMapPlane<'_>>,
) -> Result<Vec<u8>, String> {
    let scaffolded = styles_scaffold::scaffold(standard, false)?;
    assemble_styles(&scaffolded, gain_map)
}

/// Add Styles to an existing HDR container while retaining its HDR properties.
///
/// The gain map is decoded from the untouched source *before* scaffolding
/// (plan 0.5.0-C/D联调： C 先从未改写的输入取得图像数据）, so the linear
/// thumbnail carries the file's real HDR headroom. A gain-decode failure
/// aborts the Styles request with the failing stage named — it never
/// degrades to an SDR preview of an HDR photo.
pub(crate) fn styles_native_preserving_hdr(standard: &[u8]) -> Result<Vec<u8>, String> {
    let parsed = isobmff::parse_source_meta(standard)
        .map_err(|e| format!("styles HDR source meta parse: {e}"))?;
    let gain_map = crate::linear_thumbnail::decode_iso_gain_map(standard, &parsed)?;
    let scaffolded = styles_scaffold::scaffold(standard, true)?;
    assemble_styles(&scaffolded, Some(&gain_map.plane()))
}

fn assemble_styles(
    base: &[u8],
    gain_map: Option<&crate::linear_thumbnail::GainMapPlane<'_>>,
) -> Result<Vec<u8>, String> {
    // ---- parse the scaffolded base -------------------------------------
    let top = top_level_boxes(base)?;
    let meta_hdr = find_top(&top, b"meta").ok_or("no meta box")?;
    let mdat_hdr = find_top(&top, b"mdat").ok_or("no mdat box")?;
    let meta = isobmff::parse_source_meta(base).map_err(|e| format!("meta parse: {e}"))?;

    let primary = meta.primary_id;
    let tmap = meta
        .items
        .iter()
        .find(|i| i.itype == "tmap")
        .map(|i| i.item_id)
        .ok_or("no tmap item")?;
    let (pw, ph) = primary_dims(&meta, primary)?;

    // Style delta map: 512x512 constant tiles covering the declared size.
    let (delta_w, delta_h, delta_rows, delta_cols) = delta_map_layout(pw, ph);

    // ---- existing sky matte detection (dedup) --------------------------
    // The scaffold stage already emits a zero sky matte + XMP sidecar;
    // re-adding one here duplicated the item (observed as V3 item76/112).
    // When the base already carries a sky matte, we REUSE that item:
    // replace its payload + hvcC association instead of appending a new
    // item/mime/refs trio.
    let sky_urn = b"urn:com:apple:photo:2020:aux:semanticskymatte";
    let existing_sky: Option<u32> = meta.ipma_entries.iter().find_map(|e| {
        let has_sky_auxc = e.associations.iter().any(|(idx, _)| {
            meta.props
                .iter()
                .find(|p| p.index == *idx)
                .map(|p| p.ptype == "auxC" && p.raw.windows(sky_urn.len()).any(|w| w == sky_urn))
                .unwrap_or(false)
        });
        if has_sky_auxc {
            Some(e.item_id)
        } else {
            None
        }
    });
    // When reusing, the base's sky iloc entry must be dropped (its payload is
    // replaced by the appended one) and its ipma associations rewritten with
    // the new hvcC.

    // ---- new item ids (clear of grpl/altr group ids) -------------------
    let mut next_id = meta.items.iter().map(|i| i.item_id).max().unwrap_or(1) + 1;
    let max_group = crate::styles_scaffold::max_group_id_pub(base, &meta_hdr).unwrap_or(0);
    if next_id <= max_group {
        next_id = max_group + 1;
    }
    let delta_tile_ids: Vec<u32> = (0..delta_rows * delta_cols).map(|i| next_id + i).collect();
    let delta_grid_id = next_id + delta_rows * delta_cols;
    let linear_id = delta_grid_id + 1;
    let style_meta_id = linear_id + 1;
    let (sky_id, sky_mime_id, add_sky_items) = match existing_sky {
        Some(id) => (id, 0, false),
        None => (style_meta_id + 1, style_meta_id + 2, true),
    };

    // ---- encode payloads ------------------------------------------------
    // Sky matte (styles stage): x265 mono, same as the scaffold stage
    // (ImageIO accepts length-prefixed pure-IDR x265 mono). Diagnostic:
    // XSTYLES_SKY_STREAM / XSTYLES_SKY_HVCC swap in another (e.g. golden
    // real Vision) matte for Photos-behaviour bisection.
    let (matte_w, matte_h) = ((pw / 2) & !1, (ph / 2) & !1);
    let env_sky_stream = std::env::var("XSTYLES_SKY_STREAM")
        .ok()
        .map(|p| std::fs::read(p).expect("sky stream file"));
    let env_sky_hvcc = std::env::var("XSTYLES_SKY_HVCC")
        .ok()
        .map(|p| std::fs::read(p).expect("sky hvcc file"));
    let (sky_stream, sky_hvcc) = if let Ok(raw_path) = std::env::var("XSTYLES_SKY_RAW") {
        // Real matte bitmap (raw gray8, matte_w x matte_h), e.g. SegFormer.
        let raw = std::fs::read(&raw_path).map_err(|e| format!("sky raw: {e}"))?;
        if raw.len() != (matte_w * matte_h) as usize {
            return Err(format!(
                "sky raw size {} != {}x{}",
                raw.len(),
                matte_w,
                matte_h
            ));
        }
        let refs: Vec<&[u8]> = vec![&raw];
        let (stream, chroma) = crate::hevc::encode_tiles(
            &refs,
            matte_w,
            matte_h,
            1,
            false,
            crate::hevc::HevcContent::Matte,
        )
        .map_err(|e| format!("sky matte encode: {e}"))?
        .into_single()
        .ok_or("sky matte encode produced no stream")?;
        let hvcc = crate::hevc::extract_hvcc_config_with_chroma(&stream, chroma)
            .ok_or("sky hvcC extraction failed")?;
        let idr = crate::hevc::drop_parameter_nals(&stream);
        (crate::hevc::hevc_byte_stream_to_length_prefixed(&idr), hvcc)
    } else if env_sky_stream.is_some() || env_sky_hvcc.is_some() {
        let pixels = vec![0u8; (matte_w * matte_h) as usize];
        let refs: Vec<&[u8]> = vec![&pixels];
        let (stream, chroma) = crate::hevc::encode_tiles(
            &refs,
            matte_w,
            matte_h,
            1,
            false,
            crate::hevc::HevcContent::Matte,
        )
        .map_err(|e| format!("sky matte encode: {e}"))?
        .into_single()
        .ok_or("sky matte encode produced no stream")?;
        let hvcc = crate::hevc::extract_hvcc_config_with_chroma(&stream, chroma)
            .ok_or("sky hvcC extraction failed")?;
        let idr = crate::hevc::drop_parameter_nals(&stream);
        let stream = crate::hevc::hevc_byte_stream_to_length_prefixed(&idr);
        (
            env_sky_stream.unwrap_or(stream),
            env_sky_hvcc.unwrap_or(hvcc),
        )
    } else {
        let pixels = vec![0u8; (matte_w * matte_h) as usize];
        let refs: Vec<&[u8]> = vec![&pixels];
        let (stream, chroma) = crate::hevc::encode_tiles(
            &refs,
            matte_w,
            matte_h,
            1,
            false,
            crate::hevc::HevcContent::Matte,
        )
        .map_err(|e| format!("sky matte encode: {e}"))?
        .into_single()
        .ok_or("sky matte encode produced no stream")?;
        let hvcc = crate::hevc::extract_hvcc_config_with_chroma(&stream, chroma)
            .ok_or("sky hvcC extraction failed")?;
        let idr = crate::hevc::drop_parameter_nals(&stream);
        (crate::hevc::hevc_byte_stream_to_length_prefixed(&idr), hvcc)
    };

    // Linear thumbnail: real generated preview in Apple Log code space. The
    // stored item follows the primary's coded aspect ratio (long edge <= 1024,
    // even edges) and inherits its irot. Diagnostic: XSTYLES_LINEAR_STREAM /
    // XSTYLES_LINEAR_HVCC swap in a real (e.g. golden) thumbnail for
    // Photos-behaviour bisection; those keep the legacy 1024x768 geometry
    // because the env stream's real dimensions are not known here. (This
    // env swap is a deliberate diagnostic override; the generated path has
    // no placeholder fallback.)
    const LEGACY_LT_W: u32 = 1024;
    const LEGACY_LT_H: u32 = 768;
    let env_lt_stream = std::env::var("XSTYLES_LINEAR_STREAM")
        .ok()
        .map(|p| std::fs::read(p).expect("linear stream file"));
    let env_lt_hvcc = std::env::var("XSTYLES_LINEAR_HVCC")
        .ok()
        .map(|p| std::fs::read(p).expect("linear hvcc file"));
    let (lt_w, lt_h, linear_stream, linear_hvcc, dynamic_light_maps) = if let Some(stream) =
        env_lt_stream
    {
        let hvcc = env_lt_hvcc.ok_or("XDREMUX_LT_STREAM requires XDREMUX_LT_HVCC")?;
        let idr = crate::hevc::drop_parameter_nals(&stream);
        let stream = crate::hevc::hevc_byte_stream_to_length_prefixed(&idr);
        (LEGACY_LT_W, LEGACY_LT_H, stream, hvcc, None)
    } else {
        // The primary's full transform chain (rotation and mirror) in ipma
        // association order: the thumbnail generator undoes it in reverse
        // so base, gain map and stored thumbnail share storage coordinates
        // (acceptance 0.5.0-C/D镜像返修 — rotation alone misplaced the gain
        // map under a shared imir).
        let primary_chain: Vec<crate::linear_thumbnail::ItemTransform> = meta
            .ipma_entries
            .iter()
            .find(|e| e.item_id == primary)
            .map(|entry| {
                entry
                    .associations
                    .iter()
                    .filter_map(|(idx, _)| meta.props.iter().find(|p| p.index == *idx))
                    .filter_map(|prop| match prop.ptype.as_str() {
                        "irot" => isobmff::irot_quarter_turns(&prop.raw).ok().map(|t| {
                            crate::linear_thumbnail::ItemTransform::RotateCcw(u32::from(t))
                        }),
                        "imir" => isobmff::imir_axis(&prop.raw)
                            .ok()
                            .map(crate::linear_thumbnail::ItemTransform::Mirror),
                        _ => None,
                    })
                    .collect()
            })
            .unwrap_or_default();
        let orientation =
            crate::exif::read_heif_exif_orientation(base, &meta.items, &meta.iloc_entries, None)
                .map(|o| o.to_u16())
                .unwrap_or(1);
        match crate::linear_thumbnail::generate_linear_thumbnail_and_light_maps_with_chain(
            base,
            &primary_chain,
            orientation,
            IDENTITY_BASELINE_EXPOSURE,
            gain_map,
        ) {
            Ok(out) => (
                out.width,
                out.height,
                out.stream,
                out.hvcc,
                Some((out.light_c, out.light_d, out.fit_raster)),
            ),
            Err(e) => {
                // No black placeholder (plan 0.5.0-C2): a failed thumbnail
                // generation aborts the Styles request with the stage named
                // in `e`, instead of publishing a structurally valid file
                // whose preview (and fits) silently carry no image.
                return Err(e);
            }
        }
    };

    // ---- style metadata bplist ------------------------------------------
    let mut style_state = StyleStateOverride::identity();
    if let Some((c, d, fit_raster)) = dynamic_light_maps {
        style_state.light_c = c;
        style_state.light_d = d;
        apply_per_image_fit(&mut style_state, &fit_raster);
    }
    let bplist = build_style_metadata_with(&style_state);

    // ---- iinf ------------------------------------------------------------
    let mut new_infes: Vec<Vec<u8>> = meta.items.iter().map(|i| i.raw_infe.clone()).collect();
    for id in &delta_tile_ids {
        new_infes.push(isobmff::make_infe_box(*id, "hvc1", 1));
    }
    new_infes.push(isobmff::make_infe_box(delta_grid_id, "grid", 1));
    new_infes.push(isobmff::make_infe_box(linear_id, "hvc1", 1));
    new_infes.push(make_style_meta_infe(style_meta_id));
    if add_sky_items {
        new_infes.push(isobmff::make_infe_box(sky_id, "hvc1", 1));
        new_infes.push(make_xmp_infe(sky_mime_id));
    }

    // ---- ipco ------------------------------------------------------------
    let mut next_index = meta.props.iter().map(|p| p.index).max().unwrap_or(0) + 1;
    let mut new_props: Vec<Vec<u8>> = Vec::new();
    let mut add_prop = |raw: Vec<u8>| -> u32 {
        let idx = next_index;
        next_index += 1;
        new_props.push(raw);
        idx
    };
    let find_prop = |ptype: &str, pred: &dyn Fn(&[u8]) -> bool| -> Option<u32> {
        meta.props
            .iter()
            .find(|p| p.ptype == ptype && pred(&p.raw))
            .map(|p| p.index)
    };
    let colr_idx = find_prop("colr", &|_| true).ok_or("no colr property")?;
    // Primary transform property indices (irot/imir) in ipma order: the
    // auxiliary layers inherit the same chain so readers display them
    // aligned with the primary (the thumbnail previously inherited only
    // rotation and rendered unmirrored under a shared imir).
    let transform_idxs: Vec<u32> = meta
        .ipma_entries
        .iter()
        .find(|e| e.item_id == primary)
        .map(|entry| {
            entry
                .associations
                .iter()
                .filter_map(|(idx, _)| {
                    meta.props
                        .iter()
                        .find(|p| p.index == *idx)
                        .filter(|p| p.ptype == "irot" || p.ptype == "imir")
                        .map(|_| *idx)
                })
                .collect()
        })
        .unwrap_or_default();
    let pixi10_idx = find_prop("pixi", &|raw| raw == isobmff::PIXI_RGB10_BOX)
        .unwrap_or_else(|| add_prop(isobmff::PIXI_RGB10_BOX.to_vec()));
    let pixi_mono_idx = find_prop("pixi", &|raw| raw == isobmff::PIXI_MONO8_BOX)
        .unwrap_or_else(|| add_prop(isobmff::PIXI_MONO8_BOX.to_vec()));
    let ispe512_idx = find_prop("ispe", &|raw| {
        raw.len() >= 20
            && &raw[12..16] == &512u32.to_be_bytes()
            && &raw[16..20] == &512u32.to_be_bytes()
    })
    .unwrap_or_else(|| add_prop(isobmff::make_ispe_box(512, 512)));

    // Delta grid dims: see `delta_map_layout`.
    let ispe_delta_idx = add_prop(isobmff::make_ispe_box(delta_w, delta_h));
    let auxc_delta_idx = add_prop(make_auxc_box(b"tag:apple.com,2023:photo:aux:styledeltamap"));
    let ispe_lt_idx = add_prop(isobmff::make_ispe_box(lt_w, lt_h));
    let auxc_lt_idx = add_prop(make_auxc_box(
        b"tag:apple.com,2023:photo:aux:linearthumbnail",
    ));
    let hvcc_lt_idx = add_prop(isobmff::make_box(b"hvcC", &linear_hvcc));
    let ispe_sky_idx = add_prop(isobmff::make_ispe_box(matte_w, matte_h));
    let auxc_sky_idx = add_prop(make_auxc_box(
        b"urn:com:apple:photo:2020:aux:semanticskymatte",
    ));
    let hvcc_sky_idx = add_prop(isobmff::make_box(b"hvcC", &sky_hvcc));
    let hvcc_delta_idx = add_prop(DELTA_HVCC_BOX.to_vec());

    // ---- ipma ------------------------------------------------------------
    // Extra entries ONLY (build_output chains them onto the source entries;
    // passing a cloned full list here previously doubled every entry).
    let mut ipma_entries: Vec<IpmaEntry> = Vec::new();
    for id in &delta_tile_ids {
        ipma_entries.push(IpmaEntry {
            item_id: *id,
            associations: vec![
                (ispe512_idx, true),
                (colr_idx, true),
                (hvcc_delta_idx, true),
            ],
        });
    }
    let mut delta_grid_assocs = vec![
        (colr_idx, true),
        (ispe_delta_idx, false),
        (pixi10_idx, false),
        (auxc_delta_idx, true),
    ];
    for &tx in &transform_idxs {
        delta_grid_assocs.push((tx, true));
    }
    ipma_entries.push(IpmaEntry {
        item_id: delta_grid_id,
        associations: delta_grid_assocs,
    });
    let mut lt_assocs = vec![
        (ispe_lt_idx, true),
        (pixi10_idx, false),
        (hvcc_lt_idx, true),
        (auxc_lt_idx, true),
    ];
    for &tx in &transform_idxs {
        lt_assocs.push((tx, true));
    }
    ipma_entries.push(IpmaEntry {
        item_id: linear_id,
        associations: lt_assocs,
    });
    let mut sky_assocs = vec![
        (ispe_sky_idx, false),
        (pixi_mono_idx, false),
        (auxc_sky_idx, true),
        (hvcc_sky_idx, true),
    ];
    for &tx in &transform_idxs {
        sky_assocs.push((tx, true));
    }
    if add_sky_items {
        ipma_entries.push(IpmaEntry {
            item_id: sky_id,
            associations: sky_assocs.clone(),
        });
    }
    // For the reuse path the base's ipma entry for the existing sky matte is
    // rewritten below via ipma_base_override (same association set).
    let sky_ipma_override: Option<IpmaEntry> = if add_sky_items {
        None
    } else {
        Some(IpmaEntry {
            item_id: sky_id,
            associations: sky_assocs,
        })
    };

    // ---- iref ------------------------------------------------------------
    let mut new_refs = meta.refs.clone();
    new_refs.push(IrefEntry {
        rtype: "dimg".into(),
        from: delta_grid_id,
        to: delta_tile_ids.clone(),
    });
    new_refs.push(IrefEntry {
        rtype: "auxl".into(),
        from: delta_grid_id,
        to: vec![primary, tmap],
    });
    new_refs.push(IrefEntry {
        rtype: "auxl".into(),
        from: linear_id,
        to: vec![primary, tmap],
    });
    if add_sky_items {
        new_refs.push(IrefEntry {
            rtype: "auxl".into(),
            from: sky_id,
            to: vec![primary, tmap],
        });
        new_refs.push(IrefEntry {
            rtype: "cdsc".into(),
            from: sky_mime_id,
            to: vec![sky_id],
        });
    }
    new_refs.push(IrefEntry {
        rtype: "cdsc".into(),
        from: style_meta_id,
        to: vec![primary, tmap],
    });

    // ---- payloads ----------------------------------------------------------
    let std_idat = crate::styles_graft::idat_payload(base, &meta_hdr).unwrap_or_default();
    // grid item payload = compact ImageGrid (8 bytes, no box header).
    let mut grid_payload = vec![0u8, 0, (delta_rows - 1) as u8, (delta_cols - 1) as u8];
    grid_payload.extend_from_slice(&(delta_w as u16).to_be_bytes());
    grid_payload.extend_from_slice(&(delta_h as u16).to_be_bytes());

    let mut new_idat = std_idat;
    let grid_off = new_idat.len() as u64;
    new_idat.extend_from_slice(&grid_payload);
    let grid_len = grid_payload.len() as u64;
    let bplist_off = new_idat.len() as u64;
    let bplist_len = bplist.len() as u64;
    new_idat.extend_from_slice(&bplist);
    let mut sky_mime_off = 0u64;
    let mut sky_mime_len = 0u64;
    if add_sky_items {
        let sky_mime_payload = crate::styles_scaffold::matte_xmp_pub();
        sky_mime_off = new_idat.len() as u64;
        sky_mime_len = sky_mime_payload.len() as u64;
        new_idat.extend_from_slice(&sky_mime_payload);
    }

    let std_mdat_payload = base[mdat_hdr.data_start..mdat_hdr.data_end].to_vec();
    let mut appended_mdat = Vec::new();
    let mut tile_rel_offsets = Vec::new();
    for _ in &delta_tile_ids {
        tile_rel_offsets.push(appended_mdat.len() as u64);
        appended_mdat.extend_from_slice(DELTA_TILE);
    }
    let linear_rel = appended_mdat.len() as u64;
    appended_mdat.extend_from_slice(&linear_stream);
    let sky_rel = appended_mdat.len() as u64;
    appended_mdat.extend_from_slice(&sky_stream);

    // ---- ipco rebuild -------------------------------------------------------
    let mut new_ipco: Vec<u8> = meta.props.iter().flat_map(|p| p.raw.clone()).collect();
    for raw in &new_props {
        new_ipco.extend_from_slice(raw);
    }

    // ---- two-pass assembly --------------------------------------------------
    // Reuse path: rewrite the base ipma entry for the existing sky matte with
    // the new associations (hvcC/ispe/auxC/pixi/irot). build_ipma_filtered
    // consumes the whole base list when an override is supplied, so clone +
    // patch the single entry.
    let ipma_base_override: Option<Vec<IpmaEntry>> = sky_ipma_override.map(|patched| {
        let mut list = meta.ipma_entries.clone();
        if let Some(entry) = list.iter_mut().find(|e| e.item_id == sky_id) {
            *entry = patched;
        }
        list
    });
    let build = |iloc_entries: &[IlocEntry]| -> Vec<u8> {
        crate::styles_graft::build_output_pub(
            None,
            ipma_base_override.as_deref(),
            base,
            &top,
            &meta_hdr,
            &mdat_hdr,
            &meta,
            &new_infes,
            iloc_entries,
            &new_ipco,
            &ipma_entries,
            &new_refs,
            &new_idat,
            &std_mdat_payload,
            &appended_mdat,
        )
    };

    let mut placeholder_iloc = meta.iloc_entries.clone();
    // Reuse path: drop the base iloc entry for the existing sky matte FIRST
    // (its payload is replaced by the appended one). Must precede the
    // placeholder pushes so the two-pass iloc entry sets match exactly.
    if !add_sky_items {
        placeholder_iloc.retain(|e| e.item_id != sky_id);
    }
    let mut new_item_ids: Vec<u32> = delta_tile_ids.clone();
    new_item_ids.extend([delta_grid_id, linear_id, style_meta_id]);
    // The sky placeholder must exist in BOTH paths so the placeholder iloc
    // matches the final iloc entry set (two-pass meta size stability).
    new_item_ids.push(sky_id);
    if add_sky_items {
        new_item_ids.push(sky_mime_id);
    }
    for id in new_item_ids {
        placeholder_iloc.push(IlocEntry {
            item_id: id,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(0, 0)],
        });
    }
    let preliminary = build(&placeholder_iloc);
    let prelim_meta_size = find_top(&top_level_boxes(&preliminary)?, b"meta")
        .map(|h| h.size)
        .unwrap_or(0);
    let mut prefix = 0usize;
    for hdr in &top {
        if hdr.box_start == mdat_hdr.box_start {
            break;
        }
        prefix += if hdr.box_start == meta_hdr.box_start {
            prelim_meta_size
        } else {
            hdr.size
        };
    }
    let new_mdat_data_start = prefix + 8;
    let file_delta = new_mdat_data_start as i64 - mdat_hdr.data_start as i64;
    let appended_abs = (new_mdat_data_start + std_mdat_payload.len()) as u64;

    let mut final_iloc: Vec<IlocEntry> = meta
        .iloc_entries
        .iter()
        .filter(|entry| add_sky_items || entry.item_id != sky_id)
        .map(|entry| {
            let extents = entry
                .extents
                .iter()
                .map(|&(offset, length)| {
                    let off = offset as i64;
                    let shift = entry.construction_method == 0
                        && off >= mdat_hdr.data_start as i64
                        && off < mdat_hdr.data_end as i64;
                    let new_off = if shift { off + file_delta } else { off };
                    (new_off as u64, length)
                })
                .collect();
            IlocEntry {
                extents,
                ..entry.clone()
            }
        })
        .collect();
    for (id, rel) in delta_tile_ids.iter().zip(tile_rel_offsets.iter()) {
        final_iloc.push(IlocEntry {
            item_id: *id,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(appended_abs + rel, DELTA_TILE.len() as u64)],
        });
    }
    final_iloc.push(IlocEntry {
        item_id: delta_grid_id,
        construction_method: 1,
        data_reference_index: 0,
        extents: vec![(grid_off, grid_len)],
    });
    final_iloc.push(IlocEntry {
        item_id: linear_id,
        construction_method: 0,
        data_reference_index: 0,
        extents: vec![(appended_abs + linear_rel, linear_stream.len() as u64)],
    });
    final_iloc.push(IlocEntry {
        item_id: style_meta_id,
        construction_method: 1,
        data_reference_index: 0,
        extents: vec![(bplist_off, bplist_len)],
    });
    final_iloc.push(IlocEntry {
        item_id: sky_id,
        construction_method: 0,
        data_reference_index: 0,
        extents: vec![(appended_abs + sky_rel, sky_stream.len() as u64)],
    });
    if add_sky_items {
        final_iloc.push(IlocEntry {
            item_id: sky_mime_id,
            construction_method: 1,
            data_reference_index: 0,
            extents: vec![(sky_mime_off, sky_mime_len)],
        });
    }

    Ok(build(&final_iloc))
}

// ---------------------------------------------------------------------------
// style metadata bplist
// ---------------------------------------------------------------------------

/// Take the per-image fits into the plist state: key 3 (GTC) against the
/// key 4 / h this plist carries. Key 1 stays the identity lattice: Photos
/// applies it to the displayed primary, and the primary -> thumbnail ratio
/// (h / key 4 alone is 0.46) does not fit the bounded quadratic, so the
/// clamped fit paints cell-structured colour shifts in the editor (upstream
/// PR #88; `docs/research/styles-key1-color-grid-20261030.md`). The fitted
/// lattice is still computed for diagnostics (`styles_fit_probe`). A failed
/// fit keeps the identity resources (still a valid file).
fn apply_per_image_fit(
    style_state: &mut StyleStateOverride,
    fit_raster: &crate::styles_fit::StyleFitRaster,
) {
    // Only the global tone curve (key 3) is taken into the plist; the local
    // lattice (key 1) intentionally stays identity. Skipping the expensive
    // 864-block local lattice solve here saves ~0.9 s and its large least-
    // squares buffers on every Styles 2 build with bit-identical `gtc` bytes.
    if let Ok(gtc) =
        crate::styles_fit::fit_global_tone_curve(fit_raster, style_state.tag4, style_state.tag_h)
    {
        style_state.gtc = gtc;
    }
}

/// Identity styleData: 864 blocks × 30 f16 values, 1.0 at [3,7,11].
fn identity_style_data() -> Vec<u8> {
    let mut out = Vec::with_capacity(STYLE_DATA_BLOCKS * 30 * 2);
    for _ in 0..STYLE_DATA_BLOCKS {
        for i in 0..30u32 {
            let v: u16 = if matches!(i, 3 | 7 | 11) {
                0x3c00 // f16 1.0
            } else {
                0
            };
            out.extend_from_slice(&v.to_le_bytes());
        }
    }
    out
}

pub fn build_style_metadata() -> Vec<u8> {
    build_style_metadata_with(&StyleStateOverride::identity())
}

/// Per-photo style-state overrides produced by the upstream universal
/// Photographic Style state model (CoreML prediction, see
/// docs/research/styles-upstream-logic-comparison.md). Fields map to
/// styleMetadata plist keys; `None` keeps the golden-sample reference value.
pub struct StyleStateOverride {
    /// styleMetadata key "0" (native protocol tag; iPhone native = 16).
    pub key0: u64,
    /// Key "1": the 51840-byte key1 lattice (f16 LE).
    pub key1: Vec<u8>,
    /// Key "3": the 516-byte GTC resource.
    pub gtc: Vec<u8>,
    /// Key "4" (base exposure scalar, e.g. predicted Tag4).
    pub tag4: f64,
    /// Key "5" (processing mode flag, e.g. predicted Tag5).
    pub tag5: u64,
    /// Keys "c"/"d": 32x32 f16 tone/linear light maps (2048 bytes each).
    pub light_c: Vec<u8>,
    pub light_d: Vec<u8>,
    /// Key "h" (TagH).
    pub tag_h: f64,
    /// Key "i" gain-range dict.
    pub range_min: f64,
    pub range_max: f64,
    pub gain: f64,
    /// Key "7" semantic flags (None keeps the built-in defaults).
    pub key7: Option<SemanticFlags>,
    /// Key "6" per-scene statistics overrides. `None` keeps the golden
    /// reference dicts. Map keys must match the native dict names; missing
    /// names keep the golden entry.
    pub stats: Option<Vec<(&'static str, [f64; 9])>>,
}

/// Key 7 of styleMetadata. An unmeasured placeholder stays at zero.
#[derive(Debug, Clone, Copy, Default)]
pub struct SemanticFlags {
    pub people_ratio: f64,
    pub skin_ratio: f64,
    pub person_masks_valid_hint: f64,
}

impl SemanticFlags {
    /// Use the soft L8 masks before HEVC compression, including profiles where
    /// a silhouette was found without an identifiable face.
    pub(crate) fn measure(&mut self, role: &str, pixels: &[u8]) {
        if pixels.is_empty() {
            return;
        }
        let mean = || {
            let sum: u64 = pixels.iter().map(|&p| u64::from(p)).sum();
            sum as f64 / (255.0 * pixels.len() as f64)
        };
        match role {
            "semanticpersonmatte" => {
                self.people_ratio = mean();
                let credible = pixels.iter().filter(|&&p| p >= 128).take(16).count() == 16;
                self.person_masks_valid_hint = if credible { 1.0 } else { -1.0 };
            }
            "semanticskinmattev2" => self.skin_ratio = mean(),
            _ => {}
        }
    }

    /// The two local Styles writers use one extent in idat or mdat. Never
    /// rewrite a camera's own metadata when adding or replacing texture.
    pub(crate) fn write_new_style(&self, data: &mut [u8]) -> Result<(), String> {
        if self.person_masks_valid_hint == 0.0 {
            return Ok(());
        }
        let meta = isobmff::parse_source_meta(data)?;
        let id = crate::photographic_styles_item(&meta)
            .ok_or("missing new styleMetadata")?
            .item_id;
        let loc = meta
            .iloc_entries
            .iter()
            .find(|e| e.item_id == id)
            .ok_or("missing styleMetadata location")?;
        let [(offset, len)] = loc.extents.as_slice() else {
            return Err("expected a single generated styleMetadata extent".into());
        };
        let storage = match loc.construction_method {
            0 => data,
            1 => {
                let idat = isobmff::find_idat_box(data).ok_or("missing styleMetadata idat")?;
                &mut data[idat.data_start..idat.data_end]
            }
            _ => return Err("unsupported styleMetadata storage".into()),
        };
        let payload = storage
            .get_mut(*offset as usize..)
            .and_then(|s| s.get_mut(..*len as usize))
            .ok_or("invalid generated styleMetadata extent")?;
        crate::styles_bplist::set_generated_semantics(payload, self)
    }
}

impl StyleStateOverride {
    /// The golden-sample reference state currently used by the default path.
    pub fn identity() -> Self {
        Self {
            key0: 15,
            key1: identity_style_data(),
            gtc: FIELD_3.to_vec(),
            tag4: f64::from(IDENTITY_BASELINE_EXPOSURE),
            tag5: 2,
            light_c: FIELD_C.to_vec(),
            light_d: FIELD_D.to_vec(),
            tag_h: 1.8384023904800415,
            range_min: 0.0,
            range_max: 0.0762939453125,
            gain: 7.353515625,
            key7: Some(SemanticFlags::default()),
            stats: None,
        }
    }
}

pub fn build_style_metadata_with(state: &StyleStateOverride) -> Vec<u8> {
    let mut w = BplistWriter::new();

    // Golden field order: 0, f, 1, j, g, 4, i, 6, c, k, h, 2, 5, 3, e, 7, d
    let k0 = w.add_str("0");
    let v0 = w.add_int(state.key0);
    let kf = w.add_str("f");
    let vf = w.add_int(32);
    let k1 = w.add_str("1");
    let v1 = w.add_data(&state.key1);
    let kj = w.add_str("j");
    let vj = w.add_real(1.0);
    let kg = w.add_str("g");
    let vg = w.add_int(1278226536);
    let k4 = w.add_str("4");
    let v4 = w.add_real(state.tag4);
    let ki = w.add_str("i");
    let vi = {
        let kmin = w.add_str("OriginalRangeMin");
        let vmin = w.add_real(state.range_min);
        let kmax = w.add_str("OriginalRangeMax");
        let vmax = w.add_real(state.range_max);
        let kgain = w.add_str("Gain");
        let vgain = w.add_real(state.gain);
        w.add_dict(&[(kmin, vmin), (kmax, vmax), (kgain, vgain)])
    };
    let k6 = w.add_str("6");
    let v6 = build_stats_dict(&mut w, state.stats.as_deref());
    let kc = w.add_str("c");
    let vc = w.add_data(&state.light_c);
    let kk = w.add_str("k");
    let vk = w.add_bool(false);
    let kh = w.add_str("h");
    let vh = w.add_real(state.tag_h);
    let k2 = w.add_str("2");
    let v2 = w.add_bool(true);
    let k5 = w.add_str("5");
    let v5 = w.add_int(state.tag5);
    let k3 = w.add_str("3");
    let v3 = w.add_data(&state.gtc);
    let ke = w.add_str("e");
    let ve = w.add_int(32);
    let k7 = w.add_str("7");
    let v7 = {
        let flags = state.key7.unwrap_or(SemanticFlags {
            people_ratio: 0.0,
            skin_ratio: 0.0,
            person_masks_valid_hint: -1.0,
        });
        let kpm = w.add_str("PersonMasksValidHint");
        let vpm = w.add_real(flags.person_masks_valid_hint);
        let ksr = w.add_str("SkinRatio");
        let vsr = w.add_real(flags.skin_ratio);
        let kpr = w.add_str("PeopleRatio");
        let vpr = w.add_real(flags.people_ratio);
        w.add_dict(&[(kpm, vpm), (ksr, vsr), (kpr, vpr)])
    };
    let kd = w.add_str("d");
    let vd = w.add_data(&state.light_d);

    let top = w.add_dict(&[
        (k0, v0),
        (kf, vf),
        (k1, v1),
        (kj, vj),
        (kg, vg),
        (k4, v4),
        (ki, vi),
        (k6, v6),
        (kc, vc),
        (kk, vk),
        (kh, vh),
        (k2, v2),
        (k5, v5),
        (k3, v3),
        (ke, ve),
        (k7, v7),
        (kd, vd),
    ]);
    w.finish(top)
}

/// Scene statistics ("6"). Identity path: person/skin segment histograms are
/// legitimately zero; ToneMappedImage/LinearImage carry reference values from
/// the golden sample (per-photo computation needs a decoder — TODO).
fn build_stats_dict(w: &mut BplistWriter, overrides: Option<&[(&'static str, [f64; 9])]>) -> usize {
    let zero_stats = |w: &mut BplistWriter| -> usize {
        let entries = [
            ("highKey", 1.0f64),
            ("p75", 0.0),
            ("p25", 0.0),
            ("blackPoint", 0.0),
            ("p02", 0.0),
            ("p50", 0.0),
            ("whitePoint", 0.0),
            ("p10", 0.0),
            ("p98", 0.0),
        ];
        let refs: Vec<(usize, usize)> = entries
            .iter()
            .map(|(k, v)| (w.add_str(k), w.add_real(*v)))
            .collect();
        w.add_dict(&refs)
    };
    let golden_tone_mapped = |w: &mut BplistWriter| -> usize {
        let entries = [
            ("p02", 0.0055912993848323805),
            ("p98", 1.0064338445663452),
            ("p10", 0.016773898154497147),
            ("blackPoint", 0.0),
            ("p75", 0.24042586982250214),
            ("highKey", 0.5505164861679077),
            ("whitePoint", 0.0),
            ("p50", 0.08946079015731809),
            ("p25", 0.0279564969241619),
        ];
        let refs: Vec<(usize, usize)> = entries
            .iter()
            .map(|(k, v)| (w.add_str(k), w.add_real(*v)))
            .collect();
        w.add_dict(&refs)
    };
    let golden_linear = |w: &mut BplistWriter| -> usize {
        let entries = [
            ("blackPoint", 0.0),
            ("whitePoint", 0.0),
            ("p02", 0.00032384536461904645),
            ("p50", 0.0032384535297751427),
            ("highKey", 0.9925689101219177),
            ("p98", 0.04630988836288451),
            ("p75", 0.009391515515744686),
            ("p25", 0.0009715360938571393),
            ("p10", 0.0006476907292380929),
        ];
        let refs: Vec<(usize, usize)> = entries
            .iter()
            .map(|(k, v)| (w.add_str(k), w.add_real(*v)))
            .collect();
        w.add_dict(&refs)
    };

    let mut entries: Vec<(&'static str, usize)> = vec![
        ("LinearImagePersonSegmentBased", zero_stats(w)),
        ("ToneMappedImageRedChannelSkinBased", zero_stats(w)),
        ("ToneMappedImagePersonSegmentBased", zero_stats(w)),
        ("LinearGTCImage", zero_stats(w)),
        ("ToneMappedImage", golden_tone_mapped(w)),
        ("ToneMappedImageGreenChannelSkinBased", zero_stats(w)),
        ("LinearImage", golden_linear(w)),
        ("LinearImageSkinBased", zero_stats(w)),
        ("ToneMappedImageBlueChannelSkinBased", zero_stats(w)),
        ("ToneMappedImageSkinBased", zero_stats(w)),
    ];
    if let Some(overrides) = overrides {
        for (name, values) in overrides {
            if let Some(entry) = entries.iter_mut().find(|(n, _)| n == name) {
                entry.1 = stats_dict_from(w, values);
            }
        }
    }
    let refs: Vec<(usize, usize)> = entries
        .into_iter()
        .map(|(k, v)| (w.add_str(k), v))
        .collect();
    w.add_dict(&refs)
}

/// Percentile field order must match the native layout (see iPhone Air
/// samples): blackPoint=p0.5, highKey=p95, p02, p10, p25, p50, p75, p98,
/// whitePoint=p99.5 (upstream `distribution`).
fn stats_dict_from(w: &mut BplistWriter, values: &[f64; 9]) -> usize {
    let entries = [
        ("blackPoint", values[0]),
        ("highKey", values[1]),
        ("p02", values[2]),
        ("p10", values[3]),
        ("p25", values[4]),
        ("p50", values[5]),
        ("p75", values[6]),
        ("p98", values[7]),
        ("whitePoint", values[8]),
    ];
    let refs: Vec<(usize, usize)> = entries
        .iter()
        .map(|(k, v)| (w.add_str(k), w.add_real(*v)))
        .collect();
    w.add_dict(&refs)
}

// ---------------------------------------------------------------------------
// small builders
// ---------------------------------------------------------------------------

fn primary_dims(meta: &ParsedMeta, primary: u32) -> Result<(u32, u32), String> {
    let entry = meta
        .ipma_entries
        .iter()
        .find(|e| e.item_id == primary)
        .ok_or("primary has no ipma entry")?;
    for (idx, _) in &entry.associations {
        if let Some(p) = meta.props.iter().find(|p| p.index == *idx) {
            if p.ptype == "ispe" && p.raw.len() >= 20 {
                let w = u32::from_be_bytes([p.raw[12], p.raw[13], p.raw[14], p.raw[15]]);
                let h = u32::from_be_bytes([p.raw[16], p.raw[17], p.raw[18], p.raw[19]]);
                // This is the primary item's own ispe, not a codec tile.
                // Small photos and narrow screenshots are valid sources too.
                if w > 0 && h > 0 {
                    return Ok((w, h));
                }
            }
        }
    }
    Err("primary ispe not found".into())
}

fn make_auxc_box(urn: &[u8]) -> Vec<u8> {
    let mut payload = vec![0u8, 0, 0, 0];
    payload.extend_from_slice(urn);
    payload.push(0);
    isobmff::make_box(b"auxC", &payload)
}

fn make_style_meta_infe(item_id: u32) -> Vec<u8> {
    let mut payload = vec![2u8, 0, 0, 1]; // version 2, hidden
    payload.extend_from_slice(&(item_id as u16).to_be_bytes());
    payload.extend_from_slice(&[0, 0]);
    payload.extend_from_slice(b"uri ");
    payload.extend_from_slice(b"styleMetadata\0");
    payload.extend_from_slice(b"tag:apple.com,2023:photo:metadata:styles\0");
    isobmff::make_box(b"infe", &payload)
}

fn make_xmp_infe(item_id: u32) -> Vec<u8> {
    let mut payload = vec![2u8, 0, 0, 1];
    payload.extend_from_slice(&(item_id as u16).to_be_bytes());
    payload.extend_from_slice(&[0, 0]);
    payload.extend_from_slice(b"mime");
    payload.push(0);
    payload.extend_from_slice(b"application/rdf+xml\0");
    isobmff::make_box(b"infe", &payload)
}

/// Replace the styleMetadata payload in an already styles-grafted HEIC with a
/// new state (e.g. a prediction from the universal Photographic Style state
/// model). Finds the `styleMetadata` URI item and rewrites its payload in
/// place; the container geometry stays valid because replace_item_payload
/// re-points the iloc extent to the appended payload.
pub fn replace_style_metadata(heic: &[u8], state: &StyleStateOverride) -> Result<Vec<u8>, String> {
    let mut output = heic.to_vec();
    let parsed =
        crate::isobmff::parse_source_meta(&output).map_err(|e| format!("meta parse: {e}"))?;
    let item_id = parsed
        .items
        .iter()
        .find(|i| {
            i.raw_infe.windows(13).any(|w| w == b"styleMetadata")
                || i.raw_infe
                    .windows(40)
                    .any(|w| w == b"tag:apple.com,2023:photo:metadata:styles")
        })
        .map(|i| i.item_id)
        .ok_or("no styleMetadata item in input")?;
    let plist = build_style_metadata_with(state);
    crate::isobmff_write::replace_item_payload(&mut output, item_id, None, &plist)?;
    Ok(output)
}

/// Debug helper: expose the parameterized plist builder for tooling.
pub fn debug_build(state: &StyleStateOverride) -> Vec<u8> {
    build_style_metadata_with(state)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn semantic_ratios_use_soft_masks_and_require_credible_foreground() {
        let mut flags = SemanticFlags::default();
        flags.measure("semanticpersonmatte", &[]);
        assert_eq!(flags.person_masks_valid_hint, 0.0);
        flags.measure("semanticpersonmatte", &[0; 20]);
        assert_eq!(
            (flags.people_ratio, flags.person_masks_valid_hint),
            (0.0, -1.0)
        );
        flags.measure("semanticpersonmatte", &[128; 15]);
        assert_eq!(flags.person_masks_valid_hint, -1.0);
        flags.measure("semanticpersonmatte", &[128; 16]);
        flags.measure("semanticskinmattev2", &[0, 0, 128, 255]);
        assert_eq!(flags.person_masks_valid_hint, 1.0);
        assert_eq!(flags.people_ratio, 128.0 / 255.0);
        assert_eq!(flags.skin_ratio, 383.0 / 1020.0);
        flags.measure("semanticpersonmatte", &vec![255; 4096 * 3072]);
        assert_eq!(flags.people_ratio, 1.0);
    }

    #[test]
    fn semantic_update_preserves_all_other_generated_style_bytes() {
        let mut state = StyleStateOverride::identity();
        state.gtc[1] ^= 1;
        let mut plist = build_style_metadata_with(&state);
        let flags = SemanticFlags {
            people_ratio: 0.27,
            skin_ratio: 0.08,
            person_masks_valid_hint: 1.0,
        };
        crate::styles_bplist::set_generated_semantics(&mut plist, &flags).unwrap();
        state.key7 = Some(flags);
        assert_eq!(plist, build_style_metadata_with(&state));
    }

    #[test]
    fn delta_map_layout_keeps_legacy_size_near_iphone_scale() {
        assert_eq!(delta_map_layout(4096, 3072), (2880, 2160, 5, 6));
        assert_eq!(delta_map_layout(4096, 3512), (2880, 2470, 5, 6));
        assert_eq!(delta_map_layout(3072, 4096), (2160, 2880, 6, 5));
        assert_eq!(delta_map_layout(1000, 800), (1000, 800, 5, 6));
    }

    #[test]
    fn delta_map_layout_follows_iphone_scale_for_large_primaries() {
        // 4416x6624 used to get 1920x2880, which Photos renders with a green grid.
        assert_eq!(delta_map_layout(4416, 6624), (3154, 4732, 10, 7));
        // iPhone 48 MP: 8064x6048 -> 5760x4320.
        assert_eq!(delta_map_layout(8064, 6048), (5760, 4320, 9, 12));
        assert_eq!(delta_map_layout(6484, 10888), (4632, 7778, 16, 10));
        // 2:3 at 14 MP: the cap would shrink it to 0.625.
        assert_eq!(delta_map_layout(3072, 4608), (2194, 3292, 7, 5));
    }

    #[test]
    fn fitted_size_landscape_matches_golden() {
        let (w, h) = fitted_size(4096, 3512, 2880, 2560);
        assert_eq!((w, h), (2880, 2470));
    }

    #[test]
    fn primary_dimensions_accept_small_and_narrow_images() {
        for (w, h) in [(128, 96), (512, 384), (400, 1200)] {
            let source = crate::uhdr_jpeg::synthesize_source_container_from_rgb(
                &vec![80; w as usize * h as usize * 3],
                w,
                h,
                None,
                true,
            )
            .unwrap();
            let meta = crate::isobmff::parse_source_meta(&source).unwrap();
            assert_eq!(primary_dims(&meta, meta.primary_id).unwrap(), (w, h));
        }
    }

    /// Standard key 1 must stay the identity lattice even though the
    /// per-image fit runs and would produce a non-identity lattice (upstream
    /// PR #88: the fitted lattice paints colour blocks in Photos). Key 3 still
    /// carries the per-image tone curve.
    #[test]
    fn per_image_fit_keeps_standard_key1_identity_and_fits_gtc() {
        let (w, h) = (96usize, 72usize);
        let mut primary = Vec::with_capacity(w * h * 3);
        let mut scene = Vec::with_capacity(w * h * 3);
        for y in 0..h {
            for x in 0..w {
                let u = x as f32 / (w - 1) as f32;
                let v = y as f32 / (h - 1) as f32;
                let rgb = [0.05 + 0.85 * u, 0.05 + 0.8 * v, 0.08 + 0.7 * u * v];
                let gain = 1.0 + 1.5 * (1.0 - u) * (1.0 - v);
                for c in rgb {
                    primary.push(c);
                    scene.push(c * gain);
                }
            }
        }
        let raster = crate::styles_fit::StyleFitRaster {
            width: w,
            height: h,
            primary_linear: primary,
            scene_linear: scene,
        };
        let mut state = StyleStateOverride::identity();
        let fitted = crate::styles_fit::fit_style_state(&raster, state.tag4, state.tag_h).unwrap();
        assert_ne!(
            fitted.style_data,
            identity_style_data(),
            "fixture must fit a non-identity key 1"
        );
        apply_per_image_fit(&mut state, &raster);
        assert_eq!(
            state.key1,
            identity_style_data(),
            "Standard key 1 must be written as identity"
        );
        assert_eq!(state.gtc, fitted.global_tone_curve.data);
        assert_ne!(
            state.gtc,
            crate::styles_consts::FIELD_3.to_vec(),
            "GTC should still be fitted"
        );
    }

    #[test]
    fn fitted_size_portrait_covers_height() {
        let (w, h) = fitted_size(3072, 4096, 2560, 2880);
        assert_eq!((w, h), (2160, 2880));
        let (rows, cols) = if 3072 >= 4096 {
            (5u32, 6u32)
        } else {
            (6u32, 5u32)
        };
        assert_eq!(rows, 6);
        assert_eq!(cols, 5);
        assert!(rows * 512 >= h);
        assert!(cols * 512 >= w);
    }
}
