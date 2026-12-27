//! ISOBMFF LHDR/UHDR output assembly.
//!
//! Takes a parsed source HEIC, decoded gain map pixels, HEVC-encoded gain map
//! tiles, and ISO metadata, and assembles a complete ISO HDR HEIC file.
//!
//! Supports both LHDR (reconstructed gray gain map) and UHDR (pre-computed
//! gain map JPEG) paths, with optional OPPO Gallery compatibility modes.
//!
//! Ported from Swift `writePrivateJPEGPassthroughOutput()` /
//! `writeHybridPrimaryPassthrough()` and informed by Python `heif_io`.

use crate::container::OppoCameraTail;
use crate::exif::{self, ExifOrientation, OppoCompat};
use crate::isobmff::{
    self, BoxHeader, IlocEntry, IpmaEntry, IrefEntry, AUX_C_BOX, COLR_BT2020_PQ_BOX, COLR_SRGB_BOX,
    COLR_UNSPECIFIED_BT601_BOX, DINF_BOX, PIXI_RGB10_BOX, PIXI_RGB8_BOX,
};

/// Context for output assembly.
struct OutputConfig {
    _oppo_compat: OppoCompat,
    gain_colr: Option<&'static [u8]>,
    tail_policy: OppoCameraTail,
    tile_payloads: Vec<Vec<u8>>,
    tile_ids: Vec<u32>,
    gain_grid_id: u32,
    tmap_id: u32,
    xmp_id: u32,
    group_id: u32,
    tmap_payload: Vec<u8>,
    xmp_bytes: Vec<u8>,
    gain_hvcc: Vec<u8>, // pre-extracted HEVC decoder config (byte-stream → hvcC)
    // clli (content light level) properties, mirroring the Python/Swift
    // reference. base_clli goes on the primary grid, tmap_clli on the tmap item.
    base_clli: Vec<u8>,
    tmap_clli: Vec<u8>,
    /// Whether the gain-map pixels were already moved into the primary's
    /// presentation frame (`true`) or still sit in its storage layout
    /// (`false`). Decides the transform chain of the new gain grid and tmap;
    /// see `assemble_and_write`.
    gain_pixels_oriented: bool,
    /// When `true` (used by ISO→OPPO remux), declare the `tmap` item in the
    /// primary's presentation dimensions with a zero-turn `irot`, matching
    /// ISO/IEC 23008-12 and Apple ImageIO's own `tmap` convention so rotated
    /// iPhone photos keep full macOS/iOS HDR recognition after remux.
    tmap_presentation_oriented: bool,
    /// Source `tmap` colour property to keep. `None` writes the default
    /// BT.2020 PQ box used by newly generated tone maps.
    tmap_colr_index: Option<u32>,
}

/// Locate the source Exif item and apply the OPPO UserComment patch to the
/// source mdat payload, confined to the Exif iloc extent (Swift
/// `applyOppoUserCommentPatch` behaviour). Returns `None` when no patch is
/// wanted, the Exif item is absent, or the patch would not apply.
fn patch_oppo_usercomment(
    parsed: &ParsedSource,
    source_mdat: &mut Vec<u8>,
    mdat_data_start: usize,
    oppo_compat: OppoCompat,
) -> Option<exif::OppoUserCommentPatch> {
    if !oppo_compat.wants_patch() {
        return None;
    }
    let exif_entry = exif::find_exif_iloc_entry(&parsed.items, &parsed.iloc_entries)?;
    exif::apply_oppo_usercomment_patch(source_mdat, mdat_data_start, exif_entry, oppo_compat)
}

// ---------------------------------------------------------------------------
// LHDR output
// ---------------------------------------------------------------------------

/// Write a complete ISO HDR HEIC for LHDR input.
pub fn write_lhdr_iso_output(
    source_data: &[u8],
    mask_pixels: &[u8],
    mask_width: u32,
    mask_height: u32,
    meta_floats: &[f32],
    edr_scale: f32,
    oppo_compat: OppoCompat,
    tail_policy: OppoCameraTail,
    output_path: &str,
) -> Result<(), String> {
    let top = isobmff::parse_boxes(source_data, 0, source_data.len());
    let ftyp = find(&top, b"ftyp")?;
    let meta = find(&top, b"meta")?;
    let mdat = find(&top, b"mdat")?;

    let (parsed, mut source_mdat, idat_opt) = parse_source_structure(source_data, &top, meta)?;
    let orientation = exif::read_heif_exif_orientation(
        source_data,
        &parsed.items,
        &parsed.iloc_entries,
        idat_opt.as_ref(),
    )?;

    // Reconstruct the gain map from the OPPO mask through the Reinhard knee
    // LUT chain, exactly like the Swift reference (GainMapReconstructor).
    // Verified against Swift's debug output: for this x6 LHDR sample the mask
    // (mean ≈ 46) reconstructs to a gain map with mean ≈ 31.5. Using the mask
    // pixels directly (mean ≈ 18.6 after tiling) produces a different, brighter
    // result that does not match Swift.
    let gainmap = crate::gainmap::reconstruct(
        mask_pixels,
        mask_width as usize,
        mask_height as usize,
        mask_width as usize,
        edr_scale,
        meta_floats.first().copied().unwrap_or(3.0),
    );
    // The mask shares the primary's storage frame, so it keeps it and takes
    // the primary's transform chain (see `assemble_and_write`). It moves only
    // when the primary's tiles are already presentation oriented — the
    // same rule as the UHDR writer.
    let gain_pixels_oriented = primary_is_presentation_oriented(&parsed, orientation);
    let (mut gainmap, gain_width, gain_height) = if gain_pixels_oriented {
        orient_gainmap_pixels(
            &gainmap,
            mask_width,
            mask_height,
            1,
            mask_width as usize,
            orientation,
        )?
    } else {
        (gainmap, mask_width, mask_height)
    };

    // Keep the LHDR mask as a single plane for Apple output. The encoder
    // fills neutral chroma so the stream agrees with the RGB pixi.
    let (hevc_pixels, pixel_bytes): (&[u8], usize) = if oppo_compat.wants_oppo_rgb() {
        // OPPO Gallery reads a 4:2:0 RGB stream; replicate gray → RGB.
        let n_pixels = (gain_width * gain_height) as usize;
        let mut rgb = vec![0u8; n_pixels * 3];
        for i in 0..n_pixels {
            let v = gainmap[i];
            rgb[i * 3] = v;
            rgb[i * 3 + 1] = v;
            rgb[i * 3 + 2] = v;
        }
        gainmap = rgb;
        (&gainmap[..], 3)
    } else {
        (&gainmap[..], 1)
    };

    // Tile & HEVC-encode
    let (tile_payloads, tile_ids, cols, rows, gain_hvcc) = tile_and_encode(
        hevc_pixels,
        gain_width,
        gain_height,
        pixel_bytes,
        gain_width as usize * pixel_bytes,
        &parsed,
        true, // 4:2:0, like the hardware tile path
    )?;

    // ISO metadata
    let iso_meta = crate::iso21496::build_iso_metadata(edr_scale);
    let xmp_bytes: Vec<u8> = if oppo_compat.wants_oppo_rgb() {
        // OPPO mode: minimal XMP (dates only, no hdrgm namespace).
        // The 142-byte tmap payload carries all HDR metadata;
        // hdrgm:* tags in XMP confuse OPPO Gallery routing.
        crate::iso21496::format_minimal_xmp().into_bytes()
    } else {
        crate::iso21496::format_hdrgm_xmp(&iso_meta).into_bytes()
    };
    let tmap_payload = if oppo_compat.wants_oppo_rgb() {
        crate::iso21496::make_imageio_native_tmap_payload(&iso_meta)
    } else {
        crate::iso21496::make_apple_tmap_payload(&iso_meta)
    };

    // Item IDs
    let (gain_grid_id, tmap_id, xmp_id, group_id) =
        assign_new_ids(&parsed, tile_payloads.len() as u32);

    let cfg = OutputConfig {
        _oppo_compat: oppo_compat,
        gain_colr: oppo_compat
            .wants_oppo_rgb()
            .then_some(COLR_UNSPECIFIED_BT601_BOX),
        tail_policy,
        tile_payloads: tile_payloads.clone(),
        tile_ids: tile_ids.clone(),
        gain_grid_id,
        tmap_id,
        xmp_id,
        group_id,
        tmap_payload: tmap_payload.clone(),
        xmp_bytes: xmp_bytes.clone(),
        gain_hvcc,
        base_clli: crate::iso21496::make_iso_clli_box(&iso_meta, false),
        tmap_clli: crate::iso21496::make_iso_clli_box(&iso_meta, true),
        gain_pixels_oriented,
        tmap_presentation_oriented: false,
        tmap_colr_index: None,
    };

    // OPPO UserComment patch
    let patch = patch_oppo_usercomment(
        &parsed,
        &mut source_mdat,
        mdat.data_start as usize,
        oppo_compat,
    );

    assemble_and_write(
        source_data,
        ftyp,
        meta,
        mdat,
        &parsed,
        idat_opt,
        &source_mdat,
        patch,
        gain_width,
        gain_height,
        cols,
        rows,
        orientation,
        &cfg,
        output_path,
    )
}
// ---------------------------------------------------------------------------
// UHDR output
// ---------------------------------------------------------------------------

// Software and MediaCodec both receive full-range BT.709 samples. Keep
// the camera-compatible tag for the OPPO Gallery profile.
fn uhdr_gain_colr(mode: OppoCompat) -> &'static [u8] {
    if mode.wants_oppo_rgb() {
        COLR_UNSPECIFIED_BT601_BOX
    } else {
        isobmff::COLR_UNSPECIFIED_BT709_BOX
    }
}

/// Write a complete ISO HDR HEIC for UHDR input.
///
/// UHDR gain maps are pre-computed (no pixel reconstruction needed).
/// The gain map JPEG is decoded to raw pixels and encoded as HEVC tiles.
pub fn write_uhdr_iso_output(
    source_data: &[u8],
    gainmap_jpeg: &[u8],
    meta_floats: &[f32],
    oppo_compat: OppoCompat,
    tail_policy: OppoCameraTail,
    output_path: &str,
) -> Result<(), String> {
    write_uhdr_iso_output_with_color_space(
        source_data,
        gainmap_jpeg,
        meta_floats,
        true,
        false,
        oppo_compat,
        tail_policy,
        output_path,
    )
}

pub fn write_uhdr_iso_output_with_color_space(
    source_data: &[u8],
    gainmap_jpeg: &[u8],
    meta_floats: &[f32],
    use_base_color_space: bool,
    gain_map_444: bool,
    oppo_compat: OppoCompat,
    tail_policy: OppoCameraTail,
    output_path: &str,
) -> Result<(), String> {
    let top = isobmff::parse_boxes(source_data, 0, source_data.len());
    let ftyp = find(&top, b"ftyp")?;
    let meta = find(&top, b"meta")?;
    let mdat = find(&top, b"mdat")?;

    let (parsed, mut source_mdat, idat_opt) = parse_source_structure(source_data, &top, meta)?;
    let orientation = exif::read_heif_exif_orientation(
        source_data,
        &parsed.items,
        &parsed.iloc_entries,
        idat_opt.as_ref(),
    )?;

    // Decode gain map JPEG to raw pixels
    // UHDR gain maps are RGB JPEGs; we decode to RGB and optionally extract gray
    let (rgb_pixels, gm_w, gm_h) = crate::jpeg_decode::decode_jpeg_to_rgb(gainmap_jpeg)
        .map_err(|e| format!("UHDR gain map JPEG decode failed: {e}"))?;
    // Keep the gain map in its storage orientation when the primary tiles are
    // too. It inherits the primary's transform chain (see the ipma assembly
    // below), so applying the EXIF presentation transform to its pixels here
    // would rotate or mirror it twice. Only visible when the source primary
    // carries a non-normal EXIF orientation - e.g. an OPPO tail `src.image`
    // whose JPEG is orientation=6: the primary stayed 4096x3072 while its gain
    // map became 3072x4096 and HDR stopped rendering. A primary whose tiles are
    // already presentation oriented (the synthesized `src.image` container)
    // instead needs the EXIF transform here to stay a 0.5x companion in the
    // same frame.
    let gain_pixels_oriented = primary_is_presentation_oriented(&parsed, orientation);
    let (rgb_pixels, gain_width, gain_height) = if gain_pixels_oriented {
        orient_gainmap_pixels(&rgb_pixels, gm_w, gm_h, 3, gm_w as usize * 3, orientation)?
    } else {
        (rgb_pixels, gm_w, gm_h)
    };

    // UHDR gain maps are 3-channel RGB regardless of compat mode
    let (hevc_pixels, pixel_bytes): (&[u8], usize) = (&rgb_pixels[..], 3);

    // Tile & HEVC-encode
    let (tile_payloads, tile_ids, cols, rows, gain_hvcc) = tile_and_encode(
        hevc_pixels,
        gain_width,
        gain_height,
        pixel_bytes,
        gain_width as usize * pixel_bytes,
        &parsed,
        !gain_map_444,
    )?;

    // ISO metadata from UHDR 20-float info
    let mut iso_meta = crate::iso21496::build_iso_metadata_from_uhdr(meta_floats)
        .map_err(|e| format!("UHDR metadata: {e}"))?;
    iso_meta.use_base_color_space = use_base_color_space;
    let xmp_bytes: Vec<u8> = if oppo_compat.wants_oppo_rgb() {
        crate::iso21496::format_minimal_xmp().into_bytes()
    } else {
        crate::iso21496::format_hdrgm_xmp(&iso_meta).into_bytes()
    };

    // tmap: OPPO gets 142-byte ImageIO-native, clean gets 62-byte Apple
    let tmap_payload = if oppo_compat.wants_oppo_rgb() {
        crate::iso21496::make_imageio_native_tmap_payload(&iso_meta)
    } else {
        crate::iso21496::make_clean_tmap_payload(&iso_meta)
    };

    // Item IDs
    let (gain_grid_id, tmap_id, xmp_id, group_id) =
        assign_new_ids(&parsed, tile_payloads.len() as u32);

    let cfg = OutputConfig {
        _oppo_compat: oppo_compat,
        gain_colr: Some(uhdr_gain_colr(oppo_compat)),
        tail_policy,
        tile_payloads: tile_payloads.clone(),
        tile_ids: tile_ids.clone(),
        gain_grid_id,
        tmap_id,
        xmp_id,
        group_id,
        tmap_payload: tmap_payload.clone(),
        xmp_bytes: xmp_bytes.clone(),
        gain_hvcc,
        base_clli: crate::iso21496::make_iso_clli_box(&iso_meta, false),
        tmap_clli: crate::iso21496::make_iso_clli_box(&iso_meta, true),
        gain_pixels_oriented,
        tmap_presentation_oriented: false,
        tmap_colr_index: None,
    };

    // OPPO UserComment patch
    let patch = patch_oppo_usercomment(
        &parsed,
        &mut source_mdat,
        mdat.data_start as usize,
        oppo_compat,
    );

    assemble_and_write(
        source_data,
        ftyp,
        meta,
        mdat,
        &parsed,
        idat_opt,
        &source_mdat,
        patch,
        gain_width,
        gain_height,
        cols,
        rows,
        orientation,
        &cfg,
        output_path,
    )
}

// ---------------------------------------------------------------------------
// Standard ISO 21496-1 HDR HEIC → OPPO-compatible HEIC (lossless primary)
// ---------------------------------------------------------------------------

pub(crate) fn inverse_orientation(orientation: ExifOrientation) -> ExifOrientation {
    match orientation {
        ExifOrientation::Rotate90Clockwise => ExifOrientation::Rotate90CounterClockwise,
        ExifOrientation::Rotate90CounterClockwise => ExifOrientation::Rotate90Clockwise,
        other => other,
    }
}

fn read_item_payload_from_iloc(
    data: &[u8],
    entry: &IlocEntry,
    idat: Option<&BoxHeader>,
) -> Result<Vec<u8>, String> {
    if entry.extents.is_empty() {
        return Err(format!("item {} has no iloc extents", entry.item_id));
    }
    let mut out = Vec::new();
    for &(offset, length) in &entry.extents {
        let base = match entry.construction_method {
            0 => 0usize,
            1 => {
                idat.ok_or_else(|| format!("item {} references missing idat", entry.item_id))?
                    .data_start
            }
            other => {
                return Err(format!(
                    "item {} uses unsupported construction method {other}",
                    entry.item_id
                ))
            }
        };
        let start = base
            .checked_add(usize::try_from(offset).map_err(|_| "item offset overflow")?)
            .ok_or("item offset overflow")?;
        let end = start
            .checked_add(usize::try_from(length).map_err(|_| "item length overflow")?)
            .ok_or("item extent overflow")?;
        let slice = data
            .get(start..end)
            .ok_or_else(|| format!("item {} extent is outside the file", entry.item_id))?;
        out.extend_from_slice(slice);
    }
    Ok(out)
}

fn iso_heic_oppo_graph_ready(source_data: &[u8]) -> Option<crate::isobmff::ParsedMeta> {
    let structure = crate::iso_validate::validate_gain_map_graph(source_data).ok()?;
    if structure.chroma_format_idc != 1 {
        return None;
    }
    let parsed_meta = isobmff::parse_source_meta(source_data).ok()?;
    let idat = isobmff::find_idat_box(source_data);
    let tmap_entry = parsed_meta
        .iloc_entries
        .iter()
        .find(|e| e.item_id == structure.tmap_item_id)?;
    let tmap_payload = read_item_payload_from_iloc(source_data, tmap_entry, idat.as_ref()).ok()?;
    if tmap_payload.len() != 142 {
        return None;
    }
    let iso_meta = crate::iso21496::parse_heif_tmap_payload(&tmap_payload).ok()?;
    if iso_meta.channel_count != 3 {
        return None;
    }
    Some(parsed_meta)
}

/// True when `source_data` already satisfies OPPO/ColorOS ProXDR recognition:
/// a 4:2:0 3-channel HEVC gain map (`chroma_format_idc == 1`), a 3-channel
/// `tmap` payload, and the primary image's effective Exif `UserComment`
/// carrying `OPPO_ULTRA_HDR_FLAG`.
pub fn iso_heic_is_oppo_ready(source_data: &[u8]) -> bool {
    iso_heic_satisfies_oppo_compat(source_data, OppoCompat::On)
}

/// True when `source_data` already is the ISO→OPPO remux result for `mode`.
pub fn iso_heic_satisfies_oppo_compat(source_data: &[u8], oppo_compat: OppoCompat) -> bool {
    if oppo_compat == OppoCompat::Off {
        return false;
    }
    let Some(meta) = iso_heic_oppo_graph_ready(source_data) else {
        return false;
    };
    if oppo_compat == OppoCompat::Auto {
        return true;
    }
    exif::find_primary_exif_iloc_entry(&meta.items, &meta.iloc_entries, &meta.refs, meta.primary_id)
        .and_then(|entry| {
            crate::iso_validate::read_item_payload(source_data, &meta, entry.item_id).ok()
        })
        .is_some_and(|payload| exif::user_comment_matches_mode(&payload, oppo_compat))
}

/// Convert a standard ISO 21496-1 HDR HEIC (such as an iPhone photo) into an
/// OPPO/ColorOS ProXDR-compatible HEIC in memory without touching the primary
/// image's HEVC tiles or Apple MakerNote / `ContentIdentifier`.
///
/// Re-encodes only the gain map as 3-channel 4:2:0 BT.709 full-range HEVC
/// tiles, emits a 142-byte 3-channel `tmap`, and patches or inserts the Exif
/// `UserComment` OPPO routing flag (`oplus_536870912`). No synthetic `QTI `
/// camera tail is appended.
pub fn write_iso_oppo_compat_bytes(
    source_data: &[u8],
    oppo_compat: OppoCompat,
) -> Result<(Vec<u8>, crate::iso21496::IsoMeta), String> {
    let top = isobmff::parse_boxes(source_data, 0, source_data.len());
    let ftyp = find(&top, b"ftyp")?;
    let meta = find(&top, b"meta")?;
    let mdat = find(&top, b"mdat")?;

    let (mut parsed, mut source_mdat, idat_opt) = parse_source_structure(source_data, &top, meta)?;
    let parsed_meta = isobmff::parse_source_meta(source_data)?;
    crate::iso_source::oppo_compat_probe(source_data, &parsed_meta, oppo_compat)?;
    let primary_exif = exif::find_primary_exif_iloc_entry(
        &parsed_meta.items,
        &parsed_meta.iloc_entries,
        &parsed_meta.refs,
        parsed_meta.primary_id,
    );
    let exif_orientation = if let Some(entry) = primary_exif {
        let payload = read_item_payload_from_iloc(source_data, entry, idat_opt.as_ref())?;
        // A routing edit needs one contiguous extent. Keep the TIFF bytes and
        // all internal offsets intact when moving an inline or split Exif.
        if exif::mode_requires_routing_exif(oppo_compat)
            && (entry.construction_method == 1 || entry.extents.len() > 1)
        {
            let dest = parsed
                .iloc_entries
                .iter_mut()
                .find(|e| e.item_id == entry.item_id)
                .ok_or("primary Exif item has no output location")?;
            dest.construction_method = 0;
            dest.extents = vec![(
                (mdat.data_start + source_mdat.len()) as u64,
                payload.len() as u64,
            )];
            source_mdat.extend_from_slice(&payload);
        }
        exif::parse_exif_orientation(&payload)?
    } else {
        ExifOrientation::Normal
    };

    let (old_tmap_id, old_gain_id) =
        isobmff::primary_tone_map_parts(&parsed.items, &parsed.refs, parsed.primary_id)
            .ok_or("source HEIC has no primary tone-map graph")?;
    let tmap_entry = parsed
        .iloc_entries
        .iter()
        .find(|e| e.item_id == old_tmap_id)
        .ok_or("source tmap item has no iloc entry")?;
    let old_tmap_payload = read_item_payload_from_iloc(source_data, tmap_entry, idat_opt.as_ref())?;
    let iso_meta = crate::iso21496::parse_heif_tmap_payload(&old_tmap_payload)?;
    crate::iso21496::validate_iso_meta(&iso_meta)?;

    // Decode only the gain map in its coded (storage) orientation; primary
    // tiles stay untouched in `source_mdat`.
    let decoded = crate::heif_item_decode::decode_gain_components8(
        source_data,
        &parsed_meta,
        old_gain_id,
        iso_meta.channel_count,
    )?;

    // Ensure the re-encoded gain map sits in the primary's storage frame so
    // inheriting the primary's transform chain in `assemble_bytes` preserves
    // exact display alignment.
    let primary_chain =
        crate::heif_item_decode::item_transform_chain(&parsed_meta, parsed.primary_id)?;
    let gain_chain = crate::heif_item_decode::item_transform_chain(&parsed_meta, old_gain_id)?;
    let effective_primary_orient = if primary_chain.is_empty() {
        exif_orientation
    } else {
        crate::heif_item_decode::transform_chain_orientation(&primary_chain)?
    };
    let source_gain_orient = if gain_chain.is_empty() && primary_chain.is_empty() {
        exif_orientation
    } else {
        crate::heif_item_decode::transform_chain_orientation(&gain_chain)?
    };
    let channels = usize::from(decoded.channels);
    let (aligned_pixels, gain_width, gain_height) =
        if source_gain_orient == effective_primary_orient {
            (decoded.pixels, decoded.width, decoded.height)
        } else {
            let (pres, pw, ph) = orient_gainmap_pixels(
                &decoded.pixels,
                decoded.width,
                decoded.height,
                channels,
                decoded.width as usize * channels,
                source_gain_orient,
            )?;
            orient_gainmap_pixels(
                &pres,
                pw,
                ph,
                channels,
                pw as usize * channels,
                inverse_orientation(effective_primary_orient),
            )?
        };

    // Expand monochrome gain map to true 3-channel RGB so ColorOS decodes a
    // 3-channel 4:2:0 stream.
    let rgb_pixels = if channels == 1 {
        let n_pixels = (gain_width * gain_height) as usize;
        let mut rgb = Vec::with_capacity(n_pixels * 3);
        for &v in &aligned_pixels[..n_pixels] {
            rgb.push(v);
            rgb.push(v);
            rgb.push(v);
        }
        rgb
    } else {
        aligned_pixels
    };

    let (tile_payloads, tile_ids, cols, rows, gain_hvcc) = tile_and_encode(
        &rgb_pixels,
        gain_width,
        gain_height,
        3,
        gain_width as usize * 3,
        &parsed,
        true,
    )?;

    let (gain_grid_id, tmap_id, xmp_id, group_id) =
        assign_new_ids(&parsed, tile_payloads.len() as u32);

    // Avoid emitting a second primary-associated XMP item when the source
    // already carries a surviving primary XMP packet (e.g. Apple Photos /
    // iPhone 18 Pro `application/rdf+xml` metadata).
    let replaced = isobmff::ReplacedGainMap::resolve(
        &parsed.items,
        &parsed.refs,
        parsed.primary_id,
        tmap_id,
        gain_grid_id,
    )
    .unwrap_or_default();
    let has_surviving_primary_xmp = parsed.items.iter().any(|item| {
        item.itype == "mime"
            && !replaced.is_removed(item.item_id)
            && parsed.refs.iter().any(|r| {
                r.rtype == "cdsc" && r.from == item.item_id && r.to.contains(&parsed.primary_id)
            })
    });
    let xmp_bytes = if has_surviving_primary_xmp {
        Vec::new()
    } else {
        crate::iso21496::format_minimal_xmp().into_bytes()
    };

    let tmap_colr_index = item_property_index_from_meta(&parsed_meta, old_tmap_id, "colr");
    if !iso_meta.use_base_color_space && tmap_colr_index.is_none() {
        return Err(
            "alternate gain-map colour space has no tmap colr association to preserve".into(),
        );
    }

    let tmap_payload = crate::iso21496::make_imageio_native_tmap_payload(&iso_meta);
    let cfg = OutputConfig {
        _oppo_compat: oppo_compat,
        gain_colr: Some(isobmff::COLR_UNSPECIFIED_BT709_BOX),
        tail_policy: OppoCameraTail::Off,
        tile_payloads,
        tile_ids,
        gain_grid_id,
        tmap_id,
        xmp_id,
        group_id,
        tmap_payload,
        xmp_bytes,
        gain_hvcc,
        base_clli: crate::iso21496::make_iso_clli_box(&iso_meta, false),
        tmap_clli: crate::iso21496::make_iso_clli_box(&iso_meta, true),
        gain_pixels_oriented: false,
        tmap_presentation_oriented: true,
        tmap_colr_index: if iso_meta.use_base_color_space {
            None
        } else {
            tmap_colr_index
        },
    };

    let patch = exif::find_primary_exif_iloc_entry(
        &parsed.items,
        &parsed.iloc_entries,
        &parsed.refs,
        parsed.primary_id,
    )
    .and_then(|entry| {
        exif::apply_or_insert_oppo_usercomment_patch(
            &mut source_mdat,
            mdat.data_start,
            entry,
            oppo_compat,
        )
    });

    let bytes = assemble_bytes(
        source_data,
        ftyp,
        meta,
        mdat,
        &parsed,
        idat_opt,
        &source_mdat,
        patch,
        gain_width,
        gain_height,
        cols,
        rows,
        exif_orientation,
        &cfg,
    )?;
    if exif::mode_requires_routing_exif(oppo_compat)
        && !iso_heic_satisfies_oppo_compat(&bytes, oppo_compat)
    {
        return Err("ISO to OPPO output is missing the requested routing markers".into());
    }
    Ok((bytes, iso_meta))
}

fn item_property_index_from_meta(
    parsed: &isobmff::ParsedMeta,
    item_id: u32,
    property_type: &str,
) -> Option<u32> {
    let entry = parsed
        .ipma_entries
        .iter()
        .find(|entry| entry.item_id == item_id)?;
    entry.associations.iter().find_map(|(index, _)| {
        parsed
            .props
            .iter()
            .find(|property| property.index == *index && property.ptype == property_type)
            .map(|_| *index)
    })
}

/// Write an OPPO/ColorOS-compatible HEIC from a standard ISO 21496-1 HDR HEIC
/// source, replacing `output_path` atomically.
pub fn write_iso_oppo_compat_output(
    source_data: &[u8],
    oppo_compat: OppoCompat,
    output_path: &str,
) -> Result<crate::iso21496::IsoMeta, String> {
    let (bytes, iso_meta) = write_iso_oppo_compat_bytes(source_data, oppo_compat)?;
    crate::live_photo_publish::publish_replacing_file(std::path::Path::new(output_path), &bytes)?;
    Ok(iso_meta)
}

// ---------------------------------------------------------------------------
// Split encode: prepare (gain map → tiled YUV420) + assemble (HEVC → ISO)
//
// Used by the Android hardware-encoding path: Rust decodes/rebuilds/orients
// the gain map and tiles it into 512×512 YUV420 buffers; Dart drives a
// MediaCodec encoder over those buffers; the resulting HEVC byte-streams are
// handed back here to be wrapped into the final ISO 21496-1 HEIC.
// ---------------------------------------------------------------------------

/// Everything needed to assemble the final HEIC once per-tile HEVC encoding
/// is done. Owns the source bytes so assembly is self-contained.
pub struct PreparedOutput {
    pub source: Vec<u8>,
    pub meta_floats: Vec<f32>,
    pub gainmap_use_base_color_space: bool,
    pub edr_scale: f32,
    pub mode_key: String,
    pub family: String,
    pub oppo_compat: OppoCompat,
    pub tail_policy: OppoCameraTail,
    pub orientation: ExifOrientation,
    pub gain_width: u32,
    pub gain_height: u32,
    pub cols: u32,
    pub rows: u32,
    /// Whether the gain map is RGB (3ch, OPPO / UHDR) or gray (1ch, clean LHDR).
    pub oppo_rgb: bool,
    /// Whether the gain-map pixels were already moved into the EXIF
    /// presentation frame; mirrors `OutputConfig::gain_pixels_oriented`.
    pub gain_pixels_oriented: bool,
}

/// Grid dimensions for a gain map at [GAIN_TILE_SIZE] tiles.
fn tile_grid_dims(width: u32, height: u32) -> (u32, u32) {
    let cols = ((width + GAIN_TILE_SIZE - 1) / GAIN_TILE_SIZE).max(1);
    let rows = ((height + GAIN_TILE_SIZE - 1) / GAIN_TILE_SIZE).max(1);
    (cols, rows)
}

/// Tile a gain map into [GAIN_TILE_SIZE]-square 4:2:0 YUV buffers, packed
/// contiguously as [Y][U][V] per tile in row-major order. Gray input (1 byte
/// per pixel) becomes Y = gray with chroma at 128; RGB input is converted with
/// BT.709 full-range coefficients.
fn tile_all_to_yuv420(
    pixels: &[u8],
    width: u32,
    height: u32,
    pixel_bytes: usize,
) -> Result<Vec<u8>, String> {
    let stride = width as usize * pixel_bytes;
    let (cols, rows) = tile_grid_dims(width, height);
    let mut out = Vec::with_capacity((rows * cols) as usize * 512 * 512 * 3 / 2);
    for row in 0..rows {
        for col in 0..cols {
            let tile = build_padded_gain_tile(
                pixels,
                width,
                height,
                pixel_bytes,
                stride,
                col * GAIN_TILE_SIZE,
                row * GAIN_TILE_SIZE,
            )?;
            tile_to_yuv420_into(&tile, pixel_bytes, &mut out)?;
        }
    }
    Ok(out)
}

fn tile_to_yuv420_into(tile: &[u8], pixel_bytes: usize, out: &mut Vec<u8>) -> Result<(), String> {
    let tw = GAIN_TILE_SIZE as usize;
    match pixel_bytes {
        1 => {
            out.extend_from_slice(tile);
            let chroma = vec![128u8; (tw / 2) * (tw / 2)];
            out.extend_from_slice(&chroma);
            out.extend_from_slice(&chroma);
        }
        3 => {
            let (y, u, v) = crate::hevc::rgb_to_yuv420(tile, GAIN_TILE_SIZE, GAIN_TILE_SIZE);
            out.extend_from_slice(&y);
            out.extend_from_slice(&u);
            out.extend_from_slice(&v);
        }
        other => return Err(format!("unsupported gain-map pixel bytes: {other}")),
    }
    Ok(())
}

/// Prepare an LHDR source for external tile encoding: reconstruct the gain
/// map, bring it into the primary's frame, tile, and pack YUV420. Returns the prepared
/// context plus the packed YUV tile buffer.
pub fn prepare_lhdr_tiles(
    source_data: &[u8],
    mask_pixels: &[u8],
    mask_width: u32,
    mask_height: u32,
    meta_floats: &[f32],
    edr_scale: f32,
    oppo_compat: OppoCompat,
    tail_policy: OppoCameraTail,
) -> Result<(PreparedOutput, Vec<u8>), String> {
    let top = isobmff::parse_boxes(source_data, 0, source_data.len());
    let meta = find(&top, b"meta")?;
    let (parsed, _, idat_opt) = parse_source_structure(source_data, &top, meta)?;
    let orientation = exif::read_heif_exif_orientation(
        source_data,
        &parsed.items,
        &parsed.iloc_entries,
        idat_opt.as_ref(),
    )?;

    let gainmap = crate::gainmap::reconstruct(
        mask_pixels,
        mask_width as usize,
        mask_height as usize,
        mask_width as usize,
        edr_scale,
        meta_floats[0],
    );
    let aligned_row = ((mask_width as usize + 255) / 256) * 256;
    // Same rule as `write_lhdr_iso_output`: the mask stays in the primary's
    // storage frame unless the primary's tiles are already presentation
    // oriented. The reconstruction pads rows, so the raster is repacked
    // either way.
    let gain_pixels_oriented = primary_is_presentation_oriented(&parsed, orientation);
    let (mut gainmap, gain_width, gain_height) = orient_gainmap_pixels(
        &gainmap,
        mask_width,
        mask_height,
        1,
        aligned_row,
        if gain_pixels_oriented {
            orientation
        } else {
            ExifOrientation::Normal
        },
    )?;

    let oppo_rgb = oppo_compat.wants_oppo_rgb();
    let (hevc_pixels, pixel_bytes) = if oppo_rgb {
        let n_pixels = (gain_width * gain_height) as usize;
        let mut rgb = vec![0u8; n_pixels * 3];
        for i in 0..n_pixels {
            let v = gainmap[i];
            rgb[i * 3] = v;
            rgb[i * 3 + 1] = v;
            rgb[i * 3 + 2] = v;
        }
        gainmap = rgb;
        (&gainmap[..], 3)
    } else {
        (&gainmap[..], 1)
    };

    let yuv = tile_all_to_yuv420(hevc_pixels, gain_width, gain_height, pixel_bytes)?;
    let (cols, rows) = tile_grid_dims(gain_width, gain_height);
    let family = if meta_floats[0] >= 3.0 { "x7" } else { "x6" };

    Ok((
        PreparedOutput {
            source: source_data.to_vec(),
            meta_floats: meta_floats.to_vec(),
            gainmap_use_base_color_space: true,
            edr_scale,
            mode_key: "lhdr".into(),
            family: family.into(),
            oppo_compat,
            tail_policy,
            orientation,
            gain_width,
            gain_height,
            cols,
            rows,
            oppo_rgb,
            gain_pixels_oriented,
        },
        yuv,
    ))
}

/// Prepare a UHDR source for external tile encoding. UHDR gain maps are
/// pre-computed RGB JPEGs; the decoded raster is oriented, tiled, and packed.
pub fn prepare_uhdr_tiles(
    source_data: &[u8],
    gainmap_jpeg: &[u8],
    meta_floats: &[f32],
    oppo_compat: OppoCompat,
    tail_policy: OppoCameraTail,
) -> Result<(PreparedOutput, Vec<u8>), String> {
    prepare_uhdr_tiles_with_color_space(
        source_data,
        gainmap_jpeg,
        meta_floats,
        true,
        oppo_compat,
        tail_policy,
    )
}

pub fn prepare_uhdr_tiles_with_color_space(
    source_data: &[u8],
    gainmap_jpeg: &[u8],
    meta_floats: &[f32],
    use_base_color_space: bool,
    oppo_compat: OppoCompat,
    tail_policy: OppoCameraTail,
) -> Result<(PreparedOutput, Vec<u8>), String> {
    let top = isobmff::parse_boxes(source_data, 0, source_data.len());
    let meta = find(&top, b"meta")?;
    let (parsed, _, idat_opt) = parse_source_structure(source_data, &top, meta)?;
    let orientation = exif::read_heif_exif_orientation(
        source_data,
        &parsed.items,
        &parsed.iloc_entries,
        idat_opt.as_ref(),
    )?;

    let (rgb_pixels, gm_w, gm_h) = crate::jpeg_decode::decode_jpeg_to_rgb(gainmap_jpeg)
        .map_err(|e| format!("UHDR gain map JPEG decode failed: {e}"))?;
    // Keep the storage orientation for a passthrough primary: the gain map
    // inherits the primary's transform chain, so rotating pixels here would
    // double-apply the presentation transform. A primary whose tiles are
    // already presentation oriented needs the EXIF transform (see
    // `primary_is_presentation_oriented`).
    let gain_pixels_oriented = primary_is_presentation_oriented(&parsed, orientation);
    let (rgb_pixels, gain_width, gain_height) = if gain_pixels_oriented {
        orient_gainmap_pixels(&rgb_pixels, gm_w, gm_h, 3, gm_w as usize * 3, orientation)?
    } else {
        (rgb_pixels, gm_w, gm_h)
    };

    let yuv = tile_all_to_yuv420(&rgb_pixels, gain_width, gain_height, 3)?;
    let (cols, rows) = tile_grid_dims(gain_width, gain_height);

    Ok((
        PreparedOutput {
            source: source_data.to_vec(),
            meta_floats: meta_floats.to_vec(),
            edr_scale: meta_floats.get(18).copied().unwrap_or(1.0),
            mode_key: "uhdr".into(),
            gainmap_use_base_color_space: use_base_color_space,
            family: "x7".into(),
            oppo_compat,
            tail_policy,
            orientation,
            gain_width,
            gain_height,
            cols,
            rows,
            oppo_rgb: true, // UHDR gain maps are always 3-channel
            gain_pixels_oriented,
        },
        yuv,
    ))
}

/// Wrap per-tile HEVC byte-streams (row-major, one per tile) into the final
/// ISO 21496-1 HEIC. Extracts hvcC from the first stream, length-prefixes the
/// NALs, and reuses the shared assembler. Returns (edr_scale, gain_map_max).
pub fn assemble_prepared_tiles(
    prepared: &PreparedOutput,
    tile_streams: &[&[u8]],
    output_path: &str,
) -> Result<(f32, f32), String> {
    let top = isobmff::parse_boxes(&prepared.source, 0, prepared.source.len());
    let ftyp = find(&top, b"ftyp")?;
    let meta = find(&top, b"meta")?;
    let mdat = find(&top, b"mdat")?;
    let (parsed, mut source_mdat, idat_opt) = parse_source_structure(&prepared.source, &top, meta)?;

    let mut tile_payloads: Vec<Vec<u8>> = Vec::with_capacity(tile_streams.len());
    let mut gain_hvcc: Vec<u8> = Vec::new();
    for (i, stream) in tile_streams.iter().enumerate() {
        if gain_hvcc.is_empty() {
            // The hardware path always encodes 4:2:0 (MediaCodec has no 4:4:4),
            // so the hvcC must claim chroma_format_idc=1 regardless of the
            // x265 fallback's cfg/env-driven default. These streams come from
            // the host's encoder, not from a `crate::hevc` backend, so there
            // is no backend-reported layout to use here.
            gain_hvcc = crate::hevc::extract_hvcc_config_with_chroma(stream, 1).unwrap_or_default();
        }
        // Strip VPS/SPS/PPS (and SEI) so each tile is a pure IDR slice, matching
        // the software path and libheif — the decoder config lives only in hvcC.
        let idr_bs = crate::hevc::tile_stream_for_container(stream);
        tile_payloads.push(crate::hevc::hevc_byte_stream_to_length_prefixed(&idr_bs));
        crate::progress::set_progress(4, (i + 1) as u32, tile_streams.len() as u32);
    }

    let mut iso_meta = if prepared.mode_key == "uhdr" {
        crate::iso21496::build_iso_metadata_from_uhdr(&prepared.meta_floats)
            .map_err(|e| format!("UHDR metadata: {e}"))?
    } else {
        crate::iso21496::build_iso_metadata(prepared.edr_scale)
    };
    iso_meta.use_base_color_space = prepared.gainmap_use_base_color_space;
    // tmap/xmp format follows the user's OPPO compat mode, exactly like the
    // software path (`write_uhdr_iso_output`). `oppo_rgb` (UHDR 3-channel
    // layout) must NOT drive this: an OPPO-native 142-byte tmap paired with a
    // MediaCodec 4:2:0 stream breaks OPPO gallery decoding (color channel
    // mismatch → garbled image).
    let oppo_meta = prepared.oppo_compat.wants_oppo_rgb();
    let xmp_bytes: Vec<u8> = if oppo_meta {
        crate::iso21496::format_minimal_xmp().into_bytes()
    } else {
        crate::iso21496::format_hdrgm_xmp(&iso_meta).into_bytes()
    };
    let tmap_payload = if oppo_meta {
        crate::iso21496::make_imageio_native_tmap_payload(&iso_meta)
    } else {
        crate::iso21496::make_clean_tmap_payload(&iso_meta)
    };

    let tile_ids: Vec<u32> = {
        let first_new = (parsed.max_src_id + 1).max(2);
        (0..tile_payloads.len())
            .map(|i| first_new + i as u32)
            .collect()
    };
    let (gain_grid_id, tmap_id, xmp_id, group_id) =
        assign_new_ids(&parsed, tile_payloads.len() as u32);

    let cfg = OutputConfig {
        _oppo_compat: prepared.oppo_compat,
        gain_colr: if prepared.mode_key == "uhdr" {
            Some(uhdr_gain_colr(prepared.oppo_compat))
        } else {
            prepared.oppo_rgb.then_some(COLR_UNSPECIFIED_BT601_BOX)
        },
        tail_policy: prepared.tail_policy,
        tile_payloads: tile_payloads.clone(),
        tile_ids: tile_ids.clone(),
        gain_grid_id,
        tmap_id,
        xmp_id,
        group_id,
        tmap_payload: tmap_payload.clone(),
        xmp_bytes: xmp_bytes.clone(),
        gain_hvcc,
        base_clli: crate::iso21496::make_iso_clli_box(&iso_meta, false),
        tmap_clli: crate::iso21496::make_iso_clli_box(&iso_meta, true),
        gain_pixels_oriented: prepared.gain_pixels_oriented,
        tmap_presentation_oriented: false,
        tmap_colr_index: None,
    };

    let patch = patch_oppo_usercomment(
        &parsed,
        &mut source_mdat,
        mdat.data_start as usize,
        prepared.oppo_compat,
    );

    assemble_and_write(
        &prepared.source,
        ftyp,
        meta,
        mdat,
        &parsed,
        idat_opt,
        &source_mdat,
        patch,
        prepared.gain_width,
        prepared.gain_height,
        prepared.cols,
        prepared.rows,
        prepared.orientation,
        &cfg,
        output_path,
    )?;

    if prepared.mode_key == "uhdr" {
        let scale = prepared.meta_floats.get(18).copied().unwrap_or(1.0);
        let ratio_max = prepared
            .meta_floats
            .get(4..7)
            .map(|s| s.iter().copied().fold(0.0f32, f32::max))
            .unwrap_or(0.0);
        let gm_max = if ratio_max > 0.0 {
            ratio_max.log2()
        } else {
            0.0
        };
        Ok((scale, gm_max))
    } else {
        let edr = prepared.edr_scale;
        let gm_max = if edr > 1.0 { edr.log2() } else { 0.0 };
        Ok((edr, gm_max))
    }
}

// ---------------------------------------------------------------------------
// Shared: source parsing
// ---------------------------------------------------------------------------

struct ParsedSource {
    items: Vec<crate::isobmff::ItemInfo>,
    iloc_entries: Vec<IlocEntry>,
    props: Vec<crate::isobmff::PropertyInfo>,
    ipma_entries: Vec<crate::isobmff::IpmaEntry>,
    ipma_flags: u32,
    ipco_box_raw: Option<BoxHeader>,
    #[allow(dead_code)]
    ipma_data: Vec<BoxHeader>,
    refs: Vec<IrefEntry>,
    iref_version: u8,
    pitm_version: u8,
    iinf_version: u8,
    primary_id: u32,
    max_src_id: u32,
}

fn parse_source_structure(
    source_data: &[u8],
    top: &[BoxHeader],
    meta: &BoxHeader,
) -> Result<(ParsedSource, Vec<u8>, Option<BoxHeader>), String> {
    let meta_kids = isobmff::parse_boxes(source_data, meta.data_start + 4, meta.data_end);
    let pitm = find(&meta_kids, b"pitm")?;
    let iinf = find(&meta_kids, b"iinf")?;
    let iloc_box = find(&meta_kids, b"iloc")?;
    let iprp = find(&meta_kids, b"iprp")?;
    let idat_opt = meta_kids.iter().find(|b| &b.btype == b"idat").cloned();
    let iref_opt = meta_kids.iter().find(|b| &b.btype == b"iref").cloned();
    let mdat = find(top, b"mdat")?;

    let primary_id = isobmff::parse_pitm(source_data, pitm);
    let items = isobmff::parse_iinf(source_data, iinf)?;
    let iloc_entries = isobmff::parse_iloc(source_data, iloc_box)?;
    let props = isobmff::parse_iprp_properties(source_data, iprp)?;

    let ipma_data = isobmff::parse_boxes(source_data, iprp.data_start, iprp.data_end);
    let (ipma_flags, ipma_entries) = isobmff::parse_ipma_boxes(source_data, &ipma_data)?;

    let (iref_version, refs) = if let Some(iref) = &iref_opt {
        isobmff::parse_iref_checked(source_data, iref)?
    } else {
        (0, Vec::new())
    };

    let max_src_id = items.iter().map(|i| i.item_id).max().unwrap_or(1);
    let source_mdat = source_data[mdat.data_start..mdat.data_end].to_vec();
    let ipco_box_raw = ipma_data.iter().find(|b| &b.btype == b"ipco").cloned();

    Ok((
        ParsedSource {
            items,
            iloc_entries,
            props,
            ipma_entries,
            ipma_flags,
            ipco_box_raw,
            ipma_data,
            refs,
            iref_version,
            pitm_version: source_data[pitm.data_start],
            iinf_version: source_data[iinf.data_start],
            primary_id,
            max_src_id,
        },
        source_mdat,
        idat_opt,
    ))
}

// ---------------------------------------------------------------------------
// Gain-map orientation
// ---------------------------------------------------------------------------

/// Apply the primary image's EXIF storage-to-presentation transform to a
/// tightly strided pixel raster. Input rows may be padded; the returned raster
/// is tightly packed. Used for both gain maps and the Ultra HDR primary tiles
/// (`uhdr_jpeg::synthesize_source_container`).
pub fn orient_gainmap_pixels(
    pixels: &[u8],
    width: u32,
    height: u32,
    pixel_bytes: usize,
    stride: usize,
    orientation: ExifOrientation,
) -> Result<(Vec<u8>, u32, u32), String> {
    if width == 0 || height == 0 || pixel_bytes == 0 {
        return Err("gain map has invalid dimensions or pixel format".into());
    }
    let packed_row = width as usize * pixel_bytes;
    if stride < packed_row {
        return Err("gain map stride is smaller than a packed row".into());
    }
    let required_len = stride
        .checked_mul(height as usize)
        .ok_or("gain map input size overflow")?;
    if pixels.len() < required_len {
        return Err("gain map buffer is shorter than its declared geometry".into());
    }

    let (out_width, out_height) = orientation.output_dimensions(width, height);
    let out_len = (out_width as usize)
        .checked_mul(out_height as usize)
        .and_then(|pixels| pixels.checked_mul(pixel_bytes))
        .ok_or("gain map output size overflow")?;
    let mut output = vec![0u8; out_len];

    for source_y in 0..height {
        for source_x in 0..width {
            let (dest_x, dest_y) = match orientation {
                ExifOrientation::Normal => (source_x, source_y),
                ExifOrientation::FlipHorizontal => (width - 1 - source_x, source_y),
                ExifOrientation::Rotate180 => (width - 1 - source_x, height - 1 - source_y),
                ExifOrientation::FlipVertical => (source_x, height - 1 - source_y),
                ExifOrientation::Transpose => (source_y, source_x),
                ExifOrientation::Rotate90Clockwise => (height - 1 - source_y, source_x),
                ExifOrientation::Transverse => (height - 1 - source_y, width - 1 - source_x),
                ExifOrientation::Rotate90CounterClockwise => (source_y, width - 1 - source_x),
            };
            let source_start = source_y as usize * stride + source_x as usize * pixel_bytes;
            let dest_start = (dest_y as usize * out_width as usize + dest_x as usize) * pixel_bytes;
            output[dest_start..dest_start + pixel_bytes]
                .copy_from_slice(&pixels[source_start..source_start + pixel_bytes]);
        }
    }

    Ok((output, out_width, out_height))
}

/// Whether the source primary's tiles are already stored in presentation
/// orientation, i.e. its gain map still needs the container's EXIF transform.
///
/// `uhdr_jpeg::synthesize_source_container` bakes the Ultra HDR base JPEG's
/// EXIF transform into the primary tiles and declares an explicit zero-turn
/// `irot`, while its Exif item keeps the source JPEG's orientation so the gain
/// map can be brought into the same presentation frame. Any other primary —
/// a non-zero `irot`, or an `imir` wherever it sits in the chain — keeps its
/// storage layout, so it and its gain map share the primary's transform chain
/// and the gain-map pixels must not move.
/// Whether the primary item associates no `irot` or `imir` at all, so that
/// only its Exif orientation says how it is meant to be shown.
fn primary_states_no_transform(parsed: &ParsedSource) -> bool {
    item_transform_chain(parsed, parsed.primary_id).is_none_or(|chain| chain.is_empty())
}

fn primary_is_presentation_oriented(parsed: &ParsedSource, orientation: ExifOrientation) -> bool {
    orientation != ExifOrientation::Normal
        && item_transform_chain(parsed, parsed.primary_id)
            .is_some_and(|chain| transform_chain_is_zero_rotation(chain.iter().copied()))
}

/// `irot` / `imir` properties an item associates, in `ipma` association
/// order: the order a reader applies them to the item's coded pixels.
fn item_transform_chain<'a>(
    parsed: &'a ParsedSource,
    item_id: u32,
) -> Option<Vec<&'a crate::isobmff::PropertyInfo>> {
    let entry = parsed
        .ipma_entries
        .iter()
        .find(|entry| entry.item_id == item_id)?;
    Some(
        entry
            .associations
            .iter()
            .filter_map(|(index, _)| {
                parsed
                    .props
                    .get(index.checked_sub(1)? as usize)
                    .filter(|property| is_transform_type(&property.ptype))
            })
            .collect(),
    )
}

/// Whether a property type transforms the coded pixels of an image.
fn is_transform_type(ptype: &str) -> bool {
    ptype == "irot" || ptype == "imir"
}

/// Whether a transform chain leaves coded pixels where they are: exactly one
/// zero-turn `irot` and no mirror. Shared with the thumbnail's gain-map
/// orientation rule (`lib.rs::gain_map_needs_orientation`).
pub(crate) fn transform_chain_is_zero_rotation<'a>(
    chain: impl Iterator<Item = &'a crate::isobmff::PropertyInfo>,
) -> bool {
    let mut chain = chain;
    let only = chain.next();
    only.is_some_and(|property| {
        property.ptype == "irot"
            && isobmff::irot_quarter_turns(&property.raw).is_ok_and(|turns| turns == 0)
            && chain.next().is_none()
    })
}

// ---------------------------------------------------------------------------
// Shared: tile & encode
// ---------------------------------------------------------------------------

const GAIN_TILE_SIZE: u32 = 512;

/// Copy one logical gain-map tile into a full-size HEVC input tile. Edge pixels
/// are replicated only to the right and bottom, so the top-left origin remains
/// identical to the source raster and the ImageGrid can crop the padded tail.
fn build_padded_gain_tile(
    pixels: &[u8],
    width: u32,
    height: u32,
    pixel_bytes: usize,
    stride: usize,
    x0: u32,
    y0: u32,
) -> Result<Vec<u8>, String> {
    if width == 0 || height == 0 || pixel_bytes == 0 || x0 >= width || y0 >= height {
        return Err("gain-map tile has invalid geometry".into());
    }
    let packed_row = width as usize * pixel_bytes;
    if stride < packed_row {
        return Err("gain-map tile stride is smaller than a packed row".into());
    }
    let required_len = stride
        .checked_mul(height as usize)
        .ok_or("gain-map tile input size overflow")?;
    if pixels.len() < required_len {
        return Err("gain-map tile input is shorter than its declared geometry".into());
    }

    let tw = GAIN_TILE_SIZE.min(width - x0);
    let th = GAIN_TILE_SIZE.min(height - y0);
    let tile_row_stride = GAIN_TILE_SIZE as usize * pixel_bytes;
    let copy_len = tw as usize * pixel_bytes;
    let mut tile = vec![0u8; GAIN_TILE_SIZE as usize * tile_row_stride];

    for ty in 0..th {
        let src = (y0 + ty) as usize * stride + x0 as usize * pixel_bytes;
        let dst = ty as usize * tile_row_stride;
        tile[dst..dst + copy_len].copy_from_slice(&pixels[src..src + copy_len]);
        for tx in tw..GAIN_TILE_SIZE {
            let dst_col = dst + tx as usize * pixel_bytes;
            let src_last = src + copy_len - pixel_bytes;
            tile[dst_col..dst_col + pixel_bytes]
                .copy_from_slice(&pixels[src_last..src_last + pixel_bytes]);
        }
    }
    for ty in th..GAIN_TILE_SIZE {
        let src_row = (y0 + th - 1) as usize * stride + x0 as usize * pixel_bytes;
        let dst = ty as usize * tile_row_stride;
        tile[dst..dst + copy_len].copy_from_slice(&pixels[src_row..src_row + copy_len]);
        for tx in tw..GAIN_TILE_SIZE {
            let dst_col = dst + tx as usize * pixel_bytes;
            let src_last = src_row + copy_len - pixel_bytes;
            tile[dst_col..dst_col + pixel_bytes]
                .copy_from_slice(&pixels[src_last..src_last + pixel_bytes]);
        }
    }

    Ok(tile)
}

/// Pixel decoders can reject 4:4:4 gain maps. OPPO and HarmonyOS require 4:2:0.
pub(crate) const fn allow_gain_map_444(mode: OppoCompat, requested: bool) -> bool {
    requested && !mode.wants_oppo_compat() && !cfg!(target_env = "ohos")
}

fn tile_and_encode(
    pixels: &[u8],
    width: u32,
    height: u32,
    pixel_bytes: usize,
    stride: usize, // bytes per row of the input pixel buffer
    parsed: &ParsedSource,
    use_420: bool,
) -> Result<(Vec<Vec<u8>>, Vec<u32>, u32, u32, Vec<u8>), String> {
    let tile_size = GAIN_TILE_SIZE;
    let cols = ((width + tile_size - 1) / tile_size).max(1);
    let rows = ((height + tile_size - 1) / tile_size).max(1);
    let mut tile_payloads: Vec<Vec<u8>> = Vec::with_capacity((rows * cols) as usize);
    let mut gain_hvcc: Vec<u8> = Vec::new();

    let total_tiles = rows * cols;
    let mut tile_index: u32 = 0;
    crate::progress::set_progress(3, 0, total_tiles);

    // Build all padded tiles first, then encode them in ONE x265 session.
    // Session reuse avoids per-tile encoder open/close (~6.6x faster on a
    // 48-tile UHDR gain map) while keyint=1 keeps every tile an independent
    // keyframe with its own VPS/SPS/PPS.
    let mut padded: Vec<Vec<u8>> = Vec::with_capacity(total_tiles as usize);
    crate::progress::check_cancelled()?;
    for row in 0..rows {
        for col in 0..cols {
            let x0 = col * tile_size;
            let y0 = row * tile_size;
            padded.push(build_padded_gain_tile(
                pixels,
                width,
                height,
                pixel_bytes,
                stride,
                x0,
                y0,
            )?);
            tile_index += 1;
            crate::progress::set_progress(3, tile_index, total_tiles);
        }
    }

    let tile_refs: Vec<&[u8]> = padded.iter().map(|t| t.as_slice()).collect();
    // VideoToolbox subsamples RGB. Use software only for the full-chroma batch.
    let software = if pixel_bytes == 3 && !use_420 {
        Some(
            crate::hevc::HevcBackend::from_name("x265")
                .or_else(|| crate::hevc::HevcBackend::from_name("ffmpeg"))
                .ok_or("4:4:4 gain maps require a software HEVC encoder")?,
        )
    } else {
        None
    };
    let batch = crate::hevc::HevcBackend::scoped(software, || {
        crate::hevc::encode_tiles(
            &tile_refs,
            tile_size,
            tile_size,
            pixel_bytes,
            use_420,
            crate::hevc::HevcContent::GainMap,
        )
    })
    .map_err(|e| {
        if e.to_string().contains(crate::progress::CANCELLED_MESSAGE) {
            crate::progress::CANCELLED_MESSAGE.to_string()
        } else {
            format!("HEVC batch encode: {e}")
        }
    })?;
    // Monochrome (gray) gain maps encode as chroma_format_idc=0, 4:2:0
    // as 1, 4:4:4 RGB as 3. The encoder reports what it actually
    // produced, which is what hvcC has to say.
    let hvc_chroma = batch.chroma_format_idc();
    let batch_streams = batch.streams;
    debug_assert_eq!(batch_streams.len(), total_tiles as usize);

    for (i, hevc_bs) in batch_streams.iter().enumerate() {
        // Extract hvcC from the first tile's byte-stream HEVC (before
        // length-prefix conversion). extract_hvcc_config searches for
        // 00 00 00 01 start codes, which only exist in byte-stream format.
        if gain_hvcc.is_empty() {
            gain_hvcc = crate::hevc::extract_hvcc_config_with_chroma(hevc_bs, hvc_chroma)
                .unwrap_or_default();
        }

        // Convert from byte-stream (00 00 00 01 start codes) to length-prefixed
        // format (4-byte big-endian NAL length). ISOBMFF with hvcC requires
        // length-prefixed NAL units in mdat.
        //
        // Strip VPS/SPS/PPS (and SEI) from EVERY tile, including tile 0, so
        // each gain-map tile is a pure IDR slice — exactly what libheif (the
        // Python reference) writes. The decoder config lives only in hvcC;
        // Android's gain-map path (Google Photos, OPPO gallery) fails to apply
        // a tile that carries its own parameter sets.
        let idr_bs = crate::hevc::tile_stream_for_container(hevc_bs);
        tile_payloads.push(crate::hevc::hevc_byte_stream_to_length_prefixed(&idr_bs));

        crate::progress::set_progress(3, (i + 1) as u32, total_tiles);
    }

    let first_new = (parsed.max_src_id + 1).max(2);
    let tile_ids: Vec<u32> = (0..tile_payloads.len())
        .map(|i| first_new + i as u32)
        .collect();

    Ok((tile_payloads, tile_ids, cols, rows, gain_hvcc))
}

fn assign_new_ids(parsed: &ParsedSource, num_tiles: u32) -> (u32, u32, u32, u32) {
    let first_new = (parsed.max_src_id + 1).max(2);
    let gain_grid_id = first_new + num_tiles;
    let tmap_id = gain_grid_id + 1;
    let xmp_id = gain_grid_id + 2;
    let group_id = gain_grid_id + 3;
    (gain_grid_id, tmap_id, xmp_id, group_id)
}

/// Attach an RGB gain raster in primary storage coordinates. The compressed
/// SDR tree and its presentation transforms pass through the common writer.
pub(crate) fn assemble_hdr_look(
    source: &[u8],
    pixels: &[u8],
    width: u32,
    height: u32,
    iso: &crate::iso21496::IsoMeta,
) -> Result<Vec<u8>, String> {
    use crate::iso21496;
    iso21496::validate_iso_meta(iso)?;
    let top = isobmff::parse_boxes(source, 0, source.len());
    let ftyp = find(&top, b"ftyp")?;
    let meta = find(&top, b"meta")?;
    let mdat = find(&top, b"mdat")?;
    let (parsed, source_mdat, idat) = parse_source_structure(source, &top, meta)?;
    let (tile_payloads, tile_ids, cols, rows, gain_hvcc) =
        tile_and_encode(pixels, width, height, 3, width as usize * 3, &parsed, true)?;
    let (gain_grid_id, tmap_id, xmp_id, group_id) =
        assign_new_ids(&parsed, tile_payloads.len() as u32);
    let cfg = OutputConfig {
        _oppo_compat: OppoCompat::Off,
        gain_colr: Some(isobmff::COLR_UNSPECIFIED_BT709_BOX),
        tail_policy: OppoCameraTail::Off,
        tile_payloads,
        tile_ids,
        gain_grid_id,
        tmap_id,
        xmp_id,
        group_id,
        // Even perfectly neutral scenes have a three-channel carrier.
        tmap_payload: iso21496::make_imageio_native_tmap_payload(iso),
        xmp_bytes: iso21496::format_hdrgm_xmp(iso).into_bytes(),
        gain_hvcc,
        base_clli: iso21496::make_iso_clli_box(iso, false),
        tmap_clli: iso21496::make_iso_clli_box(iso, true),
        gain_pixels_oriented: false,
        // ImageIO expects a displayed-size tmap with zero rotation for
        // portrait captures. Only the primary and gain grid share irot.
        tmap_presentation_oriented: true,
        tmap_colr_index: None,
    };
    assemble_bytes(
        source,
        ftyp,
        meta,
        mdat,
        &parsed,
        idat,
        &source_mdat,
        None,
        width,
        height,
        cols,
        rows,
        ExifOrientation::Normal,
        &cfg,
    )
}

// ---------------------------------------------------------------------------
// Shared: assembly & write
// ---------------------------------------------------------------------------

#[allow(clippy::too_many_arguments)]
fn assemble_bytes(
    source_data: &[u8],
    ftyp: &BoxHeader,
    meta: &BoxHeader,
    mdat: &BoxHeader,
    parsed: &ParsedSource,
    idat_opt: Option<BoxHeader>,
    source_mdat: &[u8],
    // OPPO UserComment patch. The patch only changes the Exif item's payload
    // (value appended to the item end), so cm=0 extents are adjusted with the
    // Swift `adjustedExtentForOppoUserCommentPatch` rule: before the Exif item
    // → unchanged; after → shifted by delta; the Exif item itself → length
    // grows by delta with offset kept.
    patch: Option<exif::OppoUserCommentPatch>,
    mask_width: u32,
    mask_height: u32,
    cols: u32,
    rows: u32,
    orientation: ExifOrientation,
    cfg: &OutputConfig,
) -> Result<Vec<u8>, String> {
    let tile_size = GAIN_TILE_SIZE;

    // A gain-map graph already in the source is replaced by the one written
    // here: its items are dropped and the surviving references map by role.
    let replaced = isobmff::ReplacedGainMap::resolve(
        &parsed.items,
        &parsed.refs,
        parsed.primary_id,
        cfg.tmap_id,
        cfg.gain_grid_id,
    )
    .unwrap_or_default();

    // Extract hvcC from the pre-extracted gain tile HEVC config (already
    // extracted from byte-stream format before length-prefix conversion).
    let gain_hvcc_box = isobmff::make_box(b"hvcC", &cfg.gain_hvcc);

    // Find source's first colr property index (ICC profile, primary color).
    // Gain tiles and primary items reference this.
    let first_colr_idx = parsed
        .props
        .iter()
        .position(|p| p.ptype == "colr")
        .map(|i| i as u32 + 1);

    // Find source's first hvcC property index (primary HEVC config).
    let _first_hvcc_idx = parsed
        .props
        .iter()
        .position(|p| p.ptype == "hvcC")
        .map(|i| i as u32 + 1);

    // The primary item's associated `irot`, when present, is authoritative.
    // Otherwise synthesize the ImageIO-compatible rotation from EXIF.
    let primary_irot_idx = item_property_index(parsed, parsed.primary_id, "irot");
    let primary_ispe_idx = item_property_index(parsed, parsed.primary_id, "ispe")
        .ok_or("primary item has no ispe property association")?;
    let primary_ispe = parsed
        .props
        .get(primary_ispe_idx as usize - 1)
        .ok_or("primary ispe property index is invalid")?;
    //
    // A primary that states no transform of its own has the EXIF orientation
    // moved into the container, mirror included: a reader goes by `irot` and
    // `imir` once either is present and pays no further attention to the Exif
    // tag, so a rotation alone left a mirrored original unmirrored.
    let (mirror_axis, quarter_turns) = if primary_states_no_transform(parsed) {
        orientation.container_transform()
    } else {
        (None, 0)
    };
    let generated_irot = isobmff::make_irot_box(quarter_turns);
    let generated_imir = mirror_axis.map(isobmff::make_imir_box);
    let selected_irot = primary_irot_idx
        .and_then(|index| parsed.props.get(index as usize - 1))
        .map(|property| property.raw.as_slice())
        .unwrap_or(generated_irot.as_slice());
    let tmap_ispe_box = if cfg.tmap_presentation_oriented {
        let (pw, ph) = isobmff::ispe_dimensions(&primary_ispe.raw)?;
        let (tw, th) = if primary_states_no_transform(parsed) {
            orientation.output_dimensions(pw, ph)
        } else {
            let chain = item_transform_chain(parsed, parsed.primary_id).unwrap_or_default();
            let mut swaps = false;
            for prop in chain {
                if prop.ptype == "irot"
                    && isobmff::irot_quarter_turns(&prop.raw).is_ok_and(|t| t % 2 == 1)
                {
                    swaps = !swaps;
                }
            }
            if swaps {
                (ph, pw)
            } else {
                (pw, ph)
            }
        };
        isobmff::make_ispe_box(tw, th)
    } else {
        isobmff::make_imageio_canonical_tmap_ispe_box(&primary_ispe.raw, selected_irot)?
    };

    // Build ipco (source + new properties, matching Python reference order)
    let (ipco_start, ipco_end) = parsed
        .ipco_box_raw
        .as_ref()
        .map(|b| (b.data_start, b.data_end))
        .unwrap_or((0, 0));
    let mut ipco = source_data[ipco_start..ipco_end].to_vec();
    let mut next_property_index = parsed.props.len() as u32;
    let mut append_property = |property: &[u8]| {
        next_property_index += 1;
        ipco.extend_from_slice(property);
        next_property_index
    };
    // auxC property stays in ipco (ISO 21496-1 signaling) even though the
    // Python/Swift reference does not associate it in ipma.
    let _auxc_i = append_property(AUX_C_BOX);
    let irot_i = append_property(&generated_irot);
    let imir_i = generated_imir
        .as_ref()
        .map(|mirror| append_property(mirror));
    let pq_colr_i = cfg
        .tmap_colr_index
        .unwrap_or_else(|| append_property(COLR_BT2020_PQ_BOX));
    let srgb_colr_i = append_property(COLR_SRGB_BOX);
    let pixi10_i = append_property(PIXI_RGB10_BOX);
    let base_clli_i = append_property(&cfg.base_clli);
    let tmap_clli_i = append_property(&cfg.tmap_clli);
    // Google Photos recognises Ultra HDR from an RGB pixi, even for
    // LHDR masks whose encoded chroma planes are neutral.
    let gain_pixi_i = append_property(PIXI_RGB8_BOX);
    let gain_tile_colr_i = cfg
        .gain_colr
        .map(&mut append_property)
        .unwrap_or(srgb_colr_i);
    let gm_hvcc_i = append_property(&gain_hvcc_box);
    let gm_grid_ispe_i = append_property(&isobmff::make_ispe_box(
        mask_width.max(1),
        mask_height.max(1),
    ));
    let gm_tile_ispe_i = append_property(&isobmff::make_ispe_box(tile_size, tile_size));
    let tmap_ispe_i = if tmap_ispe_box == primary_ispe.raw {
        primary_ispe_idx
    } else {
        append_property(&tmap_ispe_box)
    };

    // Build ipma — rebuild from parsed entries, augmenting primary grid's
    // associations to match Python reference (Apple ImageIO requirement).
    let colr_prof = first_colr_idx.unwrap_or(1);
    let irot_pick = primary_irot_idx.unwrap_or(irot_i);
    let mut ipma_entries = Vec::with_capacity(parsed.ipma_entries.len() + cfg.tile_ids.len() + 2);
    // Retained items keep every association in its source order, the primary
    // included; only its colour, clli and rotation additions are appended.
    let mut primary_assocs: Vec<(u32, bool)> = Vec::new();
    for entry in &parsed.ipma_entries {
        if replaced.is_removed(entry.item_id) {
            continue;
        }
        let mut assocs = entry.associations.clone();
        if entry.item_id == parsed.primary_id {
            // The primary grid references the source ICC colour profile
            // (matching Swift/ImageIO), the base clli, and a rotation so
            // ImageIO/Google identify the file as an ISO 21496-1 gain-map image.
            if !assocs.iter().any(|(idx, _)| *idx == colr_prof) {
                assocs.push((colr_prof, true));
            }
            if !assocs.iter().any(|(idx, _)| *idx == base_clli_i) {
                assocs.push((base_clli_i, false));
            }
            // The mirror comes first: that is the order the EXIF orientation
            // is made of, and the order the gain map repeats.
            if let Some(imir_i) = imir_i {
                if !assocs.iter().any(|(idx, _)| *idx == imir_i) {
                    assocs.push((imir_i, true));
                }
            }
            if !assocs.iter().any(|(idx, _)| *idx == irot_pick) {
                assocs.push((irot_pick, true));
            }
            primary_assocs = assocs.clone();
        }
        ipma_entries.push(IpmaEntry {
            item_id: entry.item_id,
            associations: assocs,
        });
    }

    // Transform chain of the new gain grid and tmap. A reader applies an
    // item's own `irot` / `imir` associations, in order, to its coded pixels,
    // so the gain map must carry the transform that maps *its* pixels into the
    // primary's presentation frame:
    //
    // * Pixels still in the primary's storage layout take the primary's whole
    //   chain — rotation and mirror, in association order, with the source's
    //   essential flags. Copying only the `irot` left a mirrored primary
    //   (front-camera `imir`, or `irot` + `imir`) with a gain map that was not
    //   mirrored with it, i.e. highlights applied along the wrong axis.
    // * Pixels already moved into the presentation frame (see
    //   `OutputConfig::gain_pixels_oriented`) get a zero-turn `irot`: any
    //   further transform would rotate or mirror them a second time.
    // * A primary without any container transform takes the EXIF orientation
    //   apart into a mirror and a rotation and states both, for itself and
    //   for the gain map, whose pixels then stay as they are stored.
    // Properties appended above are not part of `parsed.props`; the two
    // transforms that can be appended are known by index.
    let zero_irot = (cfg.gain_pixels_oriented || cfg.tmap_presentation_oriented).then(|| {
        primary_assocs
            .iter()
            .filter(|(index, _)| *index <= parsed.props.len() as u32)
            .find_map(|(index, _)| {
                parsed.props.get(*index as usize - 1).and_then(|property| {
                    (property.ptype == "irot"
                        && isobmff::irot_quarter_turns(&property.raw).is_ok_and(|turns| turns == 0))
                    .then_some(*index)
                })
            })
            .unwrap_or_else(|| append_property(&isobmff::make_irot_box(0)))
    });
    let is_transform = |index: u32| {
        index == irot_i
            || Some(index) == imir_i
            || Some(index) == zero_irot
            || parsed
                .props
                .get(
                    index
                        .checked_sub(1)
                        .map(|i| i as usize)
                        .unwrap_or(usize::MAX),
                )
                .is_some_and(|property| is_transform_type(&property.ptype))
    };
    let mut gain_transform: Vec<(u32, bool)> = Vec::new();
    if cfg.gain_pixels_oriented {
        if let Some(zero_irot) = zero_irot {
            gain_transform.push((zero_irot, true));
        }
    } else {
        gain_transform.extend(
            primary_assocs
                .iter()
                .filter(|(index, _)| is_transform(*index))
                .copied(),
        );
    }

    // Gain tiles (hvc1 items): hvcC(e) + ispe(e) + a colour box matching the
    // Swift/ImageIO reference (BT.601 nclx for OPPO RGB gain maps).
    for tid in &cfg.tile_ids {
        ipma_entries.push(IpmaEntry {
            item_id: *tid,
            associations: vec![
                (gm_tile_ispe_i, true),
                (gain_tile_colr_i, true),
                (gm_hvcc_i, true),
            ],
        });
    }
    // Gain grid: ispe(grid)(e) + colr(e) + pixi(e) + the transform chain,
    // matching the Python/Swift reference for a rotation-only source. (No
    // auxC association here; the auxC property is still present in ipco for
    // ISO 21496-1 signaling.)
    let mut gain_grid_assocs = vec![
        (gm_grid_ispe_i, true),
        (gain_tile_colr_i, true),
        (gain_pixi_i, true),
    ];
    gain_grid_assocs.extend_from_slice(&gain_transform);
    ipma_entries.push(IpmaEntry {
        item_id: cfg.gain_grid_id,
        associations: gain_grid_assocs,
    });
    // tmap: PQ colr(e) + pixi10(e) + ispe(e) + tmap clli + the transform
    // chain (or zero-turn `irot` when `tmap` already uses presentation dims).
    let mut tmap_assocs = vec![
        (pq_colr_i, true),
        (pixi10_i, true),
        (tmap_ispe_i, true),
        (tmap_clli_i, false),
    ];
    if cfg.tmap_presentation_oriented {
        if let Some(zero_irot) = zero_irot {
            tmap_assocs.push((zero_irot, true));
        }
    } else {
        tmap_assocs.extend_from_slice(&gain_transform);
    }
    ipma_entries.push(IpmaEntry {
        item_id: cfg.tmap_id,
        associations: tmap_assocs,
    });
    let ipma_full = isobmff::make_ipma_payload(parsed.ipma_flags, ipma_entries.iter());

    // Build iinf
    let mut infes: Vec<Vec<u8>> = parsed
        .items
        .iter()
        .filter(|it| !replaced.is_removed(it.item_id))
        .map(|it| it.raw_infe.clone())
        .collect();
    for tid in &cfg.tile_ids {
        infes.push(isobmff::make_infe_box(*tid, "hvc1", 1));
    }
    infes.push(isobmff::make_infe_box(cfg.gain_grid_id, "grid", 1));
    infes.push(isobmff::make_infe_box(cfg.tmap_id, "tmap", 0));
    if !cfg.xmp_bytes.is_empty() {
        infes.push(isobmff::make_mime_infe_box(cfg.xmp_id, 1));
    }
    let iinf_box = isobmff::make_iinf_box(parsed.iinf_version, &infes);

    // Build iref. Source records keep their boundaries; a replaced gain-map
    // graph only has its roles mapped and its dropped items removed.
    let had_iref = parsed.refs.iter().any(|r| r.rtype != "grpl");
    let mut output_refs: Vec<IrefEntry> = Vec::with_capacity(parsed.refs.len() + 4);
    for reference in &parsed.refs {
        if reference.rtype == "grpl" || replaced.is_removed(reference.from) {
            continue;
        }
        if let Some(entry) = replaced.remap(reference) {
            output_refs.push(entry);
        }
    }

    // Python/Swift reference behaviour: keep the source EXIF cdsc records
    // untouched — including targets shared with other items — and add a
    // SEPARATE cdsc entry pointing at [primary, tmap]. (Merging tmap into the
    // source entry in-place differs from the reference and makes Android's
    // MediaExtractor refuse the file.) A record already pointing at
    // [primary, tmap], kept from an earlier conversion, is reused: only Exif describing
    // the primary can acquire this compatibility record.
    let compat = vec![parsed.primary_id, cfg.tmap_id];
    for item in parsed
        .items
        .iter()
        .filter(|item| item.itype == "Exif" && !replaced.is_removed(item.item_id))
    {
        let mut has_compat = false;
        output_refs.retain(|reference| {
            if reference.rtype == "cdsc" && reference.from == item.item_id && reference.to == compat
            {
                let first = !has_compat;
                has_compat = true;
                first
            } else {
                true
            }
        });
        let describes = output_refs.iter().any(|reference| {
            reference.rtype == "cdsc"
                && reference.from == item.item_id
                && reference.to.contains(&parsed.primary_id)
        });
        if describes && !has_compat {
            output_refs.push(IrefEntry {
                rtype: "cdsc".into(),
                from: item.item_id,
                to: compat.clone(),
            });
        }
    }

    if !cfg.tile_ids.is_empty() {
        output_refs.push(IrefEntry {
            rtype: "dimg".into(),
            from: cfg.gain_grid_id,
            to: cfg.tile_ids.clone(),
        });
    }
    output_refs.push(IrefEntry {
        rtype: "dimg".into(),
        from: cfg.tmap_id,
        to: vec![parsed.primary_id, cfg.gain_grid_id],
    });
    // NOTE: the Python/Swift reference does not emit an `auxl` reference. It
    // relies on the tmap/auxC items + grpl/altr grouping alone for ISO 21496-1
    // signaling; adding auxl was a Rust-only deviation.
    if !cfg.xmp_bytes.is_empty() {
        output_refs.push(IrefEntry {
            rtype: "cdsc".into(),
            from: cfg.xmp_id,
            to: vec![parsed.primary_id, cfg.tmap_id],
        });
    }
    let use_ver1 = output_refs
        .iter()
        .any(|r| r.from > 0xffff || r.to.iter().any(|&id| id > 0xffff));
    let iref_v = if use_ver1 { 1u8 } else { parsed.iref_version };

    // Build idat
    // Always keep the source idat payload. In OPPO mode the source file's idat
    // may contain an 8-byte QTI wrapper, but source items with construction_method=1
    // still reference their data at offsets within the original idat. Discarding
    // the old idat breaks those items' extents, corrupting EXIF and grid configs.
    // Instead we append the new payloads (tmap, XMP, grid box) after the old idat,
    // exactly as the Swift writeHybridPrimaryPassthrough does.
    let old_idat: &[u8] = if let Some(ref idat) = idat_opt {
        &source_data[idat.data_start..idat.data_end]
    } else {
        &[]
    };
    let _idat_base = old_idat.len();
    // Order matches the Python/Swift reference: the gain-map grid box comes
    // immediately after the retained source idat, then tmap, then XMP. Android's
    // MediaExtractor resolves the gain-map item before the metadata items.
    let mut idat = old_idat.to_vec();
    // Wipe unreferenced `cm=1` extents belonging to items dropped by
    // `ReplacedGainMap` (e.g. a replaced `hdrgm-xmp` packet in `idat`),
    // keeping `idat` length unchanged so surviving `cm=1` offsets stay valid.
    // Leaving a stale `<x:xmpmeta>` in `meta/idat` causes prefix-scanning
    // Motion Photo readers to see the orphaned packet before the real XMP in
    // `mdat`.
    if !idat.is_empty() {
        let surviving_cm1: Vec<(usize, usize)> = parsed
            .iloc_entries
            .iter()
            .filter(|e| !replaced.is_removed(e.item_id) && e.construction_method == 1)
            .flat_map(|e| {
                e.extents
                    .iter()
                    .filter(|(_, len)| *len > 0)
                    .filter_map(|&(off, len)| {
                        let s = usize::try_from(off).ok()?;
                        let end = s.checked_add(usize::try_from(len).ok()?)?;
                        Some((s, end))
                    })
            })
            .collect();
        for entry in parsed
            .iloc_entries
            .iter()
            .filter(|e| replaced.is_removed(e.item_id) && e.construction_method == 1)
        {
            for &(off, len) in &entry.extents {
                let (Ok(s), Ok(l)) = (usize::try_from(off), usize::try_from(len)) else {
                    continue;
                };
                let Some(e) = s.checked_add(l) else {
                    continue;
                };
                if l == 0 || e > idat.len() {
                    continue;
                }
                let overlaps = surviving_cm1.iter().any(|&(ks, ke)| s < ke && e > ks);
                if !overlaps {
                    idat[s..e].fill(0);
                }
            }
        }
    }
    let grid_box =
        isobmff::make_grid_box(tile_size, tile_size, rows, cols, mask_width, mask_height);
    let grid_off = idat.len();
    idat.extend_from_slice(&grid_box[8..]);
    let tmap_off = idat.len();
    idat.extend_from_slice(&cfg.tmap_payload);
    let xmp_off = idat.len();
    if !cfg.xmp_bytes.is_empty() {
        idat.extend_from_slice(&cfg.xmp_bytes);
    }

    // iloc
    let mut all_iloc: Vec<IlocEntry> = parsed
        .iloc_entries
        .iter()
        .filter(|entry| !replaced.is_removed(entry.item_id))
        .cloned()
        .collect();
    let source_iloc_count = all_iloc.len();
    for (i, tile) in cfg.tile_payloads.iter().enumerate() {
        all_iloc.push(IlocEntry {
            item_id: cfg.tile_ids[i],
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(0, tile.len() as u64)],
        });
    }
    all_iloc.push(IlocEntry {
        item_id: cfg.gain_grid_id,
        construction_method: 1,
        data_reference_index: 0,
        extents: vec![(grid_off as u64, (grid_box.len() - 8) as u64)],
    });
    all_iloc.push(IlocEntry {
        item_id: cfg.tmap_id,
        construction_method: 1,
        data_reference_index: 0,
        extents: vec![(tmap_off as u64, cfg.tmap_payload.len() as u64)],
    });
    if !cfg.xmp_bytes.is_empty() {
        all_iloc.push(IlocEntry {
            item_id: cfg.xmp_id,
            construction_method: 1,
            data_reference_index: 0,
            extents: vec![(xmp_off as u64, cfg.xmp_bytes.len() as u64)],
        });
    }

    // --- PASS 1: placeholder iloc ---
    let pass1_iloc = isobmff::make_iloc_box(&all_iloc);
    let meta_kids = isobmff::parse_boxes(source_data, meta.data_start + 4, meta.data_end);
    let meta_part1 = assemble_meta(
        source_data,
        meta,
        &meta_kids,
        parsed.primary_id,
        parsed.pitm_version,
        &iinf_box,
        &pass1_iloc,
        &ipco,
        &ipma_full,
        &output_refs,
        had_iref,
        iref_v,
        &idat,
        cfg.group_id,
        cfg.tmap_id,
        parsed.primary_id,
    );

    let ftyp_box = isobmff::make_ftyp_box(&source_data[ftyp.data_start..ftyp.data_end]);
    if meta.box_start + meta.size > mdat.box_start {
        return Err("source HEIC meta box must precede mdat".into());
    }
    let between = &source_data[meta.box_start + meta.size..mdat.box_start];
    let new_mdat_data_start = ftyp_box.len() + meta_part1.len() + between.len() + 8; // +8 for mdat box header

    // --- Fix iloc offsets ---
    // `mdat.data_start` is the source mdat content start; `new_mdat_data_start`
    // is the new mdat content start. Source items are byte-for-byte copies, but
    // the OPPO UserComment patch only grew the Exif item's payload. Each cm=0
    // extent is adjusted with the Swift `adjustedExtentForOppoUserCommentPatch`
    // rule, then shifted by `file_delta` into the new file layout.
    let file_delta = new_mdat_data_start as i64 - mdat.data_start as i64;
    let mut final_iloc: Vec<IlocEntry> = all_iloc
        .iter()
        .enumerate()
        .map(|(index, e)| {
            if e.construction_method == 0 {
                // Only source cm=0 extents carry real offsets that shift under
                // the UserComment patch. Newly appended gain tiles use offset 0
                // placeholders (their real offsets are fixed below), so they
                // must not run through adjusted_extent_for_patch.
                if index < source_iloc_count {
                    IlocEntry {
                        item_id: e.item_id,
                        construction_method: e.construction_method,
                        data_reference_index: e.data_reference_index,
                        extents: e
                            .extents
                            .iter()
                            .map(|(off, len)| {
                                let (adj_off, adj_len) =
                                    exif::adjusted_extent_for_patch(*off, *len, patch.as_ref())
                                        .expect(
                                        "OPPO UserComment patch crosses an item extent boundary",
                                    );
                                let shifted = adj_off as i64 + file_delta;
                                ((shifted as u64), adj_len)
                            })
                            .collect(),
                    }
                } else {
                    IlocEntry {
                        item_id: e.item_id,
                        construction_method: e.construction_method,
                        data_reference_index: e.data_reference_index,
                        extents: e.extents.clone(),
                    }
                }
            } else {
                e.clone()
            }
        })
        .collect();
    // Fix tile offsets: they come after source mdat
    let mut toff = new_mdat_data_start + source_mdat.len();
    for (i, tile) in cfg.tile_payloads.iter().enumerate() {
        if let Some(entry) = final_iloc.iter_mut().find(|e| e.item_id == cfg.tile_ids[i]) {
            entry.extents = vec![(toff as u64, tile.len() as u64)];
        }
        toff += tile.len();
    }
    let pass2_iloc = isobmff::make_iloc_box(&final_iloc);

    // --- PASS 2: final meta ---
    let final_meta = assemble_meta(
        source_data,
        meta,
        &meta_kids,
        parsed.primary_id,
        parsed.pitm_version,
        &iinf_box,
        &pass2_iloc,
        &ipco,
        &ipma_full,
        &output_refs,
        had_iref,
        iref_v,
        &idat,
        cfg.group_id,
        cfg.tmap_id,
        parsed.primary_id,
    );

    // Build mdat
    let mut mdat_payload = source_mdat.to_vec();
    for tile in &cfg.tile_payloads {
        mdat_payload.extend_from_slice(tile);
    }
    let mdat_box = isobmff::make_box(b"mdat", &mdat_payload);

    // Write
    let mut out = Vec::new();
    out.extend_from_slice(&ftyp_box);
    out.extend_from_slice(&final_meta);
    out.extend_from_slice(between);
    out.extend_from_slice(&mdat_box);

    // Preserve OPPO/QTI/FileExtendedContainer metadata using the configured
    // policy (watermark-only, compact, portrait filtering, or full tail).
    if let Some(tail) = crate::container::get_oppo_tail(source_data, cfg.tail_policy) {
        out.extend_from_slice(&tail);
    }

    Ok(out)
}

#[allow(clippy::too_many_arguments)]
fn assemble_and_write(
    source_data: &[u8],
    ftyp: &BoxHeader,
    meta: &BoxHeader,
    mdat: &BoxHeader,
    parsed: &ParsedSource,
    idat_opt: Option<BoxHeader>,
    source_mdat: &[u8],
    patch: Option<exif::OppoUserCommentPatch>,
    mask_width: u32,
    mask_height: u32,
    cols: u32,
    rows: u32,
    orientation: ExifOrientation,
    cfg: &OutputConfig,
    output_path: &str,
) -> Result<(), String> {
    let out = assemble_bytes(
        source_data,
        ftyp,
        meta,
        mdat,
        parsed,
        idat_opt,
        source_mdat,
        patch,
        mask_width,
        mask_height,
        cols,
        rows,
        orientation,
        cfg,
    )?;
    crate::live_photo_publish::publish_replacing_file(std::path::Path::new(output_path), &out)?;
    Ok(())
}

fn find<'a>(boxes: &'a [BoxHeader], btype: &[u8; 4]) -> Result<&'a BoxHeader, String> {
    boxes
        .iter()
        .find(|b| &b.btype == btype)
        .ok_or_else(|| format!("{} missing", String::from_utf8_lossy(btype)))
}

/// Return the first property of `property_type` explicitly associated with an
/// item. Looking at the primary item's IPMA associations avoids accidentally
/// selecting a tile `ispe` from elsewhere in the property container.
fn item_property_index(parsed: &ParsedSource, item_id: u32, property_type: &str) -> Option<u32> {
    let entry = parsed
        .ipma_entries
        .iter()
        .find(|entry| entry.item_id == item_id)?;
    entry.associations.iter().find_map(|(index, _)| {
        parsed
            .props
            .get(index.checked_sub(1)? as usize)
            .filter(|property| property.ptype == property_type)
            .map(|_| *index)
    })
}

#[allow(clippy::too_many_arguments)]
fn assemble_meta(
    source: &[u8],
    meta: &BoxHeader,
    meta_kids: &[BoxHeader],
    primary_id: u32,
    pitm_version: u8,
    iinf_box: &[u8],
    iloc_box: &[u8],
    ipco: &[u8],
    ipma: &[u8],
    refs: &[IrefEntry],
    _had_iref: bool,
    iref_version: u8,
    idat: &[u8],
    group_id: u32,
    tmap_id: u32,
    _primary_id: u32,
) -> Vec<u8> {
    let idat_box = isobmff::make_box(b"idat", idat);
    let iref_box = isobmff::make_iref_full_box(iref_version, refs);
    let ipco_box = isobmff::make_box(b"ipco", ipco);
    let ipma_box = isobmff::make_box(b"ipma", ipma);
    let mut iprp = Vec::new();
    iprp.extend_from_slice(&ipco_box);
    iprp.extend_from_slice(&ipma_box);
    let iprp_box = isobmff::make_box(b"iprp", &iprp);
    let grpl_box = isobmff::make_grpl_altr_box(group_id, tmap_id, primary_id);

    let meta_ver = &source[meta.data_start..meta.data_start + 4];
    let mut parts: Vec<Vec<u8>> = Vec::new();
    let mut shown_iref = false;
    let mut shown_idat = false;

    for kid in meta_kids {
        match &kid.btype {
            b"hdlr" => {
                parts.push(source[kid.box_start..kid.box_start + kid.size].to_vec());
                if !meta_kids.iter().any(|k| &k.btype == b"dinf") {
                    parts.push(DINF_BOX.to_vec());
                }
            }
            b"dinf" => parts.push(source[kid.box_start..kid.box_start + kid.size].to_vec()),
            b"pitm" => parts.push(isobmff::make_pitm_box(pitm_version, primary_id)),
            b"iinf" => parts.push(iinf_box.to_vec()),
            b"iloc" => parts.push(iloc_box.to_vec()),
            b"iprp" => parts.push(iprp_box.clone()),
            b"iref" => {
                parts.push(iref_box.clone());
                shown_iref = true;
            }
            b"idat" => {
                parts.push(idat_box.clone());
                shown_idat = true;
            }
            b"grpl" => { /* drop old grpl */ }
            _ => parts.push(source[kid.box_start..kid.box_start + kid.size].to_vec()),
        }
    }
    if !shown_iref {
        parts.push(iref_box);
    }
    if !shown_idat {
        parts.push(idat_box);
    }
    parts.push(grpl_box);

    let mut payload = meta_ver.to_vec();
    for p in &parts {
        payload.extend_from_slice(p);
    }
    isobmff::make_box(b"meta", &payload)
}

// ---------------------------------------------------------------------------
// OPPO compat helper
// ---------------------------------------------------------------------------

impl OppoCompat {
    /// Whether this mode wants OPPO-oriented output (RGB gain map, 142B tmap,
    /// BT.2020 PQ colr).
    fn wants_oppo_rgb(self) -> bool {
        self.wants_oppo_compat()
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Exif grafting (writeback GPS preservation)
// ---------------------------------------------------------------------------

/// Graft the donor's Exif item payload into an already-assembled HEIC output.
///
/// Apple Photos return files frequently drop the Exif item entirely; the
/// writeback paths rebuild the container from that returned source, so the
/// final output would silently lose EXIF (including the GPS IFD) unless the
/// untouched donor's Exif is grafted back in.
///
/// Behaviour:
/// - donor has no Exif item → Ok(false), output untouched
/// - output already has an Exif item → its iloc entry is re-pointed at the
///   donor payload appended to mdat (the donor is capture-time ground truth;
///   a Photos-processed Exif may have had location data stripped)
/// - output has no Exif item → a new item (infe + iloc + cdsc→primary) is
///   created with the donor payload appended to mdat
///
/// Must be called before any trailing vendor footer (e.g. the OPPO camera
/// tail) is appended, because grafting shifts absolute mdat offsets.
/// Returns Ok(true) when the output was modified.
pub fn graft_exif_item(output: &mut Vec<u8>, donor: &[u8]) -> Result<bool, String> {
    // ---- extract donor Exif payload ----
    let donor_meta =
        isobmff::parse_source_meta(donor).map_err(|e| format!("donor meta parse: {e}"))?;
    let Some(donor_exif_id) = donor_meta
        .items
        .iter()
        .find(|it| it.itype == "Exif")
        .map(|it| it.item_id)
    else {
        return Ok(false);
    };
    let donor_entry = donor_meta
        .iloc_entries
        .iter()
        .find(|e| e.item_id == donor_exif_id)
        .ok_or("donor Exif item has no iloc entry")?;
    if donor_entry.extents.is_empty() {
        return Ok(false);
    }
    let donor_top = isobmff::parse_boxes(donor, 0, donor.len());
    let dmeta_box = donor_top
        .iter()
        .find(|b| &b.btype == b"meta")
        .ok_or("donor meta box not found")?;
    let idat_range = isobmff::parse_boxes(donor, dmeta_box.data_start + 4, dmeta_box.data_end)
        .iter()
        .find(|b| &b.btype == b"idat")
        .map(|b| (b.data_start, b.data_end));
    let mut payload = Vec::new();
    for &(off, len) in &donor_entry.extents {
        let start = match donor_entry.construction_method {
            0 => off as usize,
            1 => {
                let (idat_start, idat_end) =
                    idat_range.ok_or("donor Exif uses idat but no idat box found")?;
                let s = idat_start + off as usize;
                if s + len as usize > idat_end {
                    return Err("donor Exif idat extent out of range".into());
                }
                s
            }
            other => {
                return Err(format!(
                    "unsupported donor Exif construction method {other}"
                ))
            }
        };
        let end = start + len as usize;
        if end > donor.len() {
            return Err("donor Exif extent out of range".into());
        }
        payload.extend_from_slice(&donor[start..end]);
    }
    if payload.is_empty() {
        return Ok(false);
    }
    install_exif_payload(output, &payload)
}

/// Read the Exif item payload of a HEIF container, if present.
pub fn read_exif_payload(data: &[u8]) -> Result<Option<Vec<u8>>, String> {
    let meta = match isobmff::parse_source_meta(data) {
        Ok(m) => m,
        Err(_) => return Ok(None),
    };
    let Some(exif_id) = meta
        .items
        .iter()
        .find(|it| it.itype == "Exif")
        .map(|it| it.item_id)
    else {
        return Ok(None);
    };
    let Some(entry) = meta.iloc_entries.iter().find(|e| e.item_id == exif_id) else {
        return Ok(None);
    };
    let top = isobmff::parse_boxes(data, 0, data.len());
    let meta_box = top
        .iter()
        .find(|b| &b.btype == b"meta")
        .ok_or("meta box not found")?;
    let idat_range = isobmff::parse_boxes(data, meta_box.data_start + 4, meta_box.data_end)
        .iter()
        .find(|b| &b.btype == b"idat")
        .map(|b| (b.data_start, b.data_end));
    let mut payload = Vec::new();
    for &(off, len) in &entry.extents {
        let start = match entry.construction_method {
            0 => off as usize,
            1 => {
                let (idat_start, _) = idat_range.ok_or("Exif uses idat but no idat box found")?;
                idat_start + off as usize
            }
            other => return Err(format!("unsupported Exif construction method {other}")),
        };
        let end = start + len as usize;
        if end > data.len() {
            return Err("Exif extent out of range".into());
        }
        payload.extend_from_slice(&data[start..end]);
    }
    if payload.is_empty() {
        return Ok(None);
    }
    Ok(Some(payload))
}

/// Install an Exif payload into a HEIF container: when an Exif item already
/// exists its iloc entry is re-pointed at the new payload appended to mdat;
/// otherwise a new item (infe + iloc + cdsc→primary) is created.
pub fn install_exif_payload(output: &mut Vec<u8>, payload: &[u8]) -> Result<bool, String> {
    if payload.is_empty() {
        return Ok(false);
    }

    // ---- parse output container ----
    let top = isobmff::parse_boxes(output, 0, output.len());
    let meta = top
        .iter()
        .find(|b| &b.btype == b"meta")
        .ok_or("output meta box not found")?
        .clone();
    let mdat = top
        .iter()
        .find(|b| &b.btype == b"mdat")
        .ok_or("output mdat box not found")?
        .clone();
    if mdat.box_start < meta.box_start + meta.size {
        return Err("unexpected box order: mdat before meta".into());
    }
    // Extended-size (largesize) mdat is supported: the original header form
    // is preserved when re-emitting so interior offsets shift uniformly.
    let mdat_header_size = mdat.data_start - mdat.box_start;
    let parsed =
        isobmff::parse_source_meta(output).map_err(|e| format!("output meta parse: {e}"))?;
    let meta_kids = isobmff::parse_boxes(output, meta.data_start + 4, meta.data_end);
    let iref_box = meta_kids.iter().find(|b| &b.btype == b"iref").cloned();

    let existing_exif_id = parsed
        .items
        .iter()
        .find(|it| it.itype == "Exif")
        .map(|it| it.item_id);
    let exif_id = match existing_exif_id {
        Some(id) => id,
        None => (parsed.items.iter().map(|it| it.item_id).max().unwrap_or(1) + 1).max(2),
    };
    if exif_id > 0xffff {
        return Err("no u16 item id space left for the Exif graft".into());
    }

    // ---- build updated boxes ----
    let old_mdat_payload_len = (mdat.data_end - mdat.data_start) as u64;
    let align_pad = ((4 - (old_mdat_payload_len % 4)) % 4) as u64;

    let mut iloc = parsed.iloc_entries.clone();
    if let Some(entry) = iloc.iter_mut().find(|e| e.item_id == exif_id) {
        entry.construction_method = 0;
        entry.data_reference_index = 0;
        entry.extents = vec![(0, payload.len() as u64)]; // offset fixed below
    } else {
        iloc.push(IlocEntry {
            item_id: exif_id,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(0, payload.len() as u64)],
        });
    }

    // iinf: unchanged when the Exif item already exists; append a new infe otherwise.
    let new_iinf: Option<Vec<u8>> = if existing_exif_id.is_none() {
        let mut infes: Vec<Vec<u8>> = parsed.items.iter().map(|it| it.raw_infe.clone()).collect();
        infes.push(isobmff::make_infe_box(exif_id, "Exif", 0));
        Some(isobmff::make_iinf_box(parsed.iinf_version, &infes))
    } else {
        None
    };

    // iref: unchanged when the Exif item already exists (its cdsc refs survive);
    // otherwise add a cdsc reference from the new item to the primary.
    let new_iref: Option<Vec<u8>> = if existing_exif_id.is_none() {
        let mut refs = parsed.refs.clone();
        refs.push(IrefEntry {
            rtype: "cdsc".into(),
            from: exif_id,
            to: vec![parsed.primary_id],
        });
        let iref_version = iref_box.as_ref().map(|b| output[b.data_start]).unwrap_or(0);
        Some(isobmff::make_iref_full_box(iref_version, &refs))
    } else {
        None
    };

    let prefix = &output[..meta.box_start];
    let between = &output[meta.box_start + meta.size..mdat.box_start];
    let suffix = &output[mdat.box_start + mdat.size..];
    if !suffix.is_empty() {
        // A trailing vendor footer may carry absolute offsets; refuse rather
        // than corrupt it. Callers graft before appending tails.
        return Err("output has trailing data after mdat; graft before appending tails".into());
    }

    let assemble_meta_box =
        |iloc_box: &[u8]| -> Vec<u8> {
            let meta_ver = &output[meta.data_start..meta.data_start + 4];
            let mut parts: Vec<Vec<u8>> = Vec::new();
            let mut shown_iref = false;
            for kid in &meta_kids {
                match &kid.btype {
                    b"iinf" => parts.push(new_iinf.clone().unwrap_or_else(|| {
                        output[kid.box_start..kid.box_start + kid.size].to_vec()
                    })),
                    b"iloc" => parts.push(iloc_box.to_vec()),
                    b"iref" => {
                        parts.push(new_iref.clone().unwrap_or_else(|| {
                            output[kid.box_start..kid.box_start + kid.size].to_vec()
                        }));
                        shown_iref = true;
                    }
                    _ => parts.push(output[kid.box_start..kid.box_start + kid.size].to_vec()),
                }
            }
            if !shown_iref {
                if let Some(iref) = &new_iref {
                    parts.push(iref.clone());
                }
            }
            let mut body = meta_ver.to_vec();
            for p in &parts {
                body.extend_from_slice(p);
            }
            isobmff::make_box(b"meta", &body)
        };

    // Pass 1: placeholder offsets. make_iloc_box uses fixed 4-byte widths, so
    // the iloc box size is stable across passes.
    let pass1_iloc = isobmff::make_iloc_box(&iloc);
    let meta_pass1 = assemble_meta_box(&pass1_iloc);
    let new_mdat_data_start = prefix.len() + meta_pass1.len() + between.len() + mdat_header_size;
    let delta = new_mdat_data_start as i64 - mdat.data_start as i64;

    // Pass 2: final offsets. Source cm=0 extents are absolute file offsets and
    // shift by delta; the grafted Exif payload sits at the end of mdat.
    for entry in &mut iloc {
        if entry.item_id == exif_id {
            entry.extents = vec![(
                new_mdat_data_start as u64 + old_mdat_payload_len + align_pad,
                payload.len() as u64,
            )];
        } else if entry.construction_method == 0 {
            for extent in &mut entry.extents {
                extent.0 = (extent.0 as i64 + delta) as u64;
            }
        }
    }
    let final_iloc = isobmff::make_iloc_box(&iloc);
    let meta_final = assemble_meta_box(&final_iloc);
    debug_assert_eq!(meta_pass1.len(), meta_final.len());

    let mut new_mdat_payload =
        Vec::with_capacity(old_mdat_payload_len as usize + align_pad as usize + payload.len());
    new_mdat_payload.extend_from_slice(&output[mdat.data_start..mdat.data_end]);
    new_mdat_payload.extend(std::iter::repeat(0u8).take(align_pad as usize));
    new_mdat_payload.extend_from_slice(&payload);
    let mdat_box = if mdat_header_size == 8 {
        isobmff::make_box(b"mdat", &new_mdat_payload)
    } else {
        let mut v = Vec::with_capacity(16 + new_mdat_payload.len());
        v.extend_from_slice(&1u32.to_be_bytes());
        v.extend_from_slice(b"mdat");
        v.extend_from_slice(&((16 + new_mdat_payload.len()) as u64).to_be_bytes());
        v.extend_from_slice(&new_mdat_payload);
        v
    };

    let mut out =
        Vec::with_capacity(prefix.len() + meta_final.len() + between.len() + mdat_box.len());
    out.extend_from_slice(prefix);
    out.extend_from_slice(&meta_final);
    out.extend_from_slice(between);
    out.extend_from_slice(&mdat_box);
    *output = out;
    Ok(true)
}

/// Replace an existing item's payload and optionally rename its infe item
/// type. The item must already exist; the new payload is appended to mdat
/// and the iloc entry re-pointed. Used for the Live Photo style-metadata
/// experiments (e.g. renaming styleMetadata → metadata, patching plist
/// keys).
pub fn replace_item_payload(
    output: &mut Vec<u8>,
    item_id: u32,
    new_itype: Option<&str>,
    new_payload: &[u8],
) -> Result<(), String> {
    let top = isobmff::parse_boxes(output, 0, output.len());
    let meta = top
        .iter()
        .find(|b| &b.btype == b"meta")
        .ok_or("output meta box not found")?
        .clone();
    let mdat = top
        .iter()
        .find(|b| &b.btype == b"mdat")
        .ok_or("output mdat box not found")?
        .clone();
    if mdat.box_start < meta.box_start + meta.size {
        return Err("unexpected box order: mdat before meta".into());
    }
    let mdat_header_size = mdat.data_start - mdat.box_start;
    let parsed =
        isobmff::parse_source_meta(output).map_err(|e| format!("output meta parse: {e}"))?;
    let meta_kids = isobmff::parse_boxes(output, meta.data_start + 4, meta.data_end);
    if parsed.iloc_entries.iter().all(|e| e.item_id != item_id) {
        return Err(format!("item {item_id} has no iloc entry"));
    }

    let old_mdat_payload_len = (mdat.data_end - mdat.data_start) as u64;
    let align_pad = ((4 - (old_mdat_payload_len % 4)) % 4) as u64;

    let mut iloc = parsed.iloc_entries.clone();
    if let Some(entry) = iloc.iter_mut().find(|e| e.item_id == item_id) {
        entry.construction_method = 0;
        entry.data_reference_index = 0;
        entry.extents = vec![(0, new_payload.len() as u64)];
    }

    // iinf: patch the infe when renaming. For `uri ` items the infe layout is
    // version/flags + id + protection + "uri " + item_name(NUL) +
    // content_type(NUL); the Apple-native name is "metadata" and the content
    // type must be preserved.
    let new_iinf: Option<Result<Vec<u8>, String>> = new_itype.map(|itype| {
        let mut infes: Vec<Vec<u8>> = Vec::new();
        for it in &parsed.items {
            let rebuilt = if it.item_id != item_id {
                it.raw_infe.clone()
            } else if it.itype.starts_with("uri") {
                // raw_infe is the full infe box (header included). Layout:
                // [size(4)][infe(4)][ver(1)][flags(3)][id][protection]
                // ["uri "][item_name NUL][content_type NUL].
                // Rebuild the whole box cleanly with the item_name swapped,
                // preserving content_type.
                let raw = &it.raw_infe;
                let pos_type = raw
                    .windows(4)
                    .position(|w| w == b"uri ")
                    .ok_or_else(|| "uri item without 'uri ' item_type".to_string())?;
                let name_start = pos_type + 4;
                let name_end = raw[name_start..]
                    .iter()
                    .position(|&b| b == 0)
                    .map(|p| name_start + p)
                    .unwrap_or(raw.len());
                let content_type = &raw[name_end + 1..]; // includes its NUL
                let mut payload = Vec::new();
                payload.extend_from_slice(&raw[pos_type - 8..pos_type]); // ver/flags/id/prot
                payload.extend_from_slice(b"uri ");
                payload.extend_from_slice(itype.as_bytes());
                payload.push(0);
                payload.extend_from_slice(content_type);
                isobmff::make_box(b"infe", &payload)
            } else {
                isobmff::make_infe_box(item_id, itype, it.flags)
            };
            infes.push(rebuilt);
        }
        Ok(isobmff::make_iinf_box(parsed.iinf_version, &infes))
    });

    let prefix = &output[..meta.box_start];
    let between = &output[meta.box_start + meta.size..mdat.box_start];
    let suffix = &output[mdat.box_start + mdat.size..];
    if !suffix.is_empty() {
        return Err("output has trailing data after mdat".into());
    }

    let new_iinf_resolved: Option<Vec<u8>> = match new_iinf {
        Some(r) => Some(r?),
        None => None,
    };

    let assemble_meta_box =
        |iloc_box: &[u8]| -> Vec<u8> {
            let meta_ver = &output[meta.data_start..meta.data_start + 4];
            let mut parts: Vec<Vec<u8>> = Vec::new();
            for kid in &meta_kids {
                match &kid.btype {
                    b"iinf" => parts.push(new_iinf_resolved.clone().unwrap_or_else(|| {
                        output[kid.box_start..kid.box_start + kid.size].to_vec()
                    })),
                    b"iloc" => parts.push(iloc_box.to_vec()),
                    _ => parts.push(output[kid.box_start..kid.box_start + kid.size].to_vec()),
                }
            }
            let mut body = meta_ver.to_vec();
            for p in &parts {
                body.extend_from_slice(p);
            }
            isobmff::make_box(b"meta", &body)
        };

    let pass1_iloc = isobmff::make_iloc_box(&iloc);
    let meta_pass1 = assemble_meta_box(&pass1_iloc);
    let new_mdat_data_start = prefix.len() + meta_pass1.len() + between.len() + mdat_header_size;
    let delta = new_mdat_data_start as i64 - mdat.data_start as i64;

    for entry in &mut iloc {
        if entry.item_id == item_id {
            entry.extents = vec![(
                new_mdat_data_start as u64 + old_mdat_payload_len + align_pad,
                new_payload.len() as u64,
            )];
        } else if entry.construction_method == 0 {
            for extent in &mut entry.extents {
                extent.0 = (extent.0 as i64 + delta) as u64;
            }
        }
    }
    let final_iloc = isobmff::make_iloc_box(&iloc);
    let meta_final = assemble_meta_box(&final_iloc);
    debug_assert_eq!(meta_pass1.len(), meta_final.len());

    let mut new_mdat_payload =
        Vec::with_capacity(old_mdat_payload_len as usize + align_pad as usize + new_payload.len());
    new_mdat_payload.extend_from_slice(&output[mdat.data_start..mdat.data_end]);
    new_mdat_payload.extend(std::iter::repeat(0u8).take(align_pad as usize));
    new_mdat_payload.extend_from_slice(new_payload);
    let mdat_box = if mdat_header_size == 8 {
        isobmff::make_box(b"mdat", &new_mdat_payload)
    } else {
        let mut v = Vec::with_capacity(16 + new_mdat_payload.len());
        v.extend_from_slice(&1u32.to_be_bytes());
        v.extend_from_slice(b"mdat");
        v.extend_from_slice(&((16 + new_mdat_payload.len()) as u64).to_be_bytes());
        v.extend_from_slice(&new_mdat_payload);
        v
    };

    let mut out =
        Vec::with_capacity(prefix.len() + meta_final.len() + between.len() + mdat_box.len());
    out.extend_from_slice(prefix);
    out.extend_from_slice(&meta_final);
    out.extend_from_slice(between);
    out.extend_from_slice(&mdat_box);
    *output = out;
    Ok(())
}

/// Synthetic containers for reference-graph regressions: a primary image
/// plus whatever auxiliary items, descriptors and references a test needs.
#[cfg(test)]
pub(crate) mod graph_fixture {
    use super::*;

    /// `ipco` index of the image size property in [`make_graph_heic`].
    pub(crate) const ISPE: u32 = 1;
    /// `ipco` index of the decoder configuration property.
    pub(crate) const HVCC: u32 = 2;
    /// `ipco` index of the ISO 21496-1 auxiliary type property.
    pub(crate) const AUXC: u32 = 3;

    /// One item of the container [`make_graph_heic`] builds. Item IDs are the
    /// 1-based position, and the first item is the primary image.
    pub(crate) struct GraphItem {
        pub(crate) itype: &'static str,
        /// Item name of a `mime` item (content type is always RDF/XML).
        pub(crate) name: &'static str,
        pub(crate) payload: Vec<u8>,
        pub(crate) assocs: Vec<(u32, bool)>,
        /// Outgoing references as `(type, targets)`.
        pub(crate) refs: Vec<(&'static str, Vec<u32>)>,
    }

    /// A coded image item of `size` payload bytes.
    pub(crate) fn image(
        itype: &'static str,
        size: usize,
        aux: bool,
        refs: Vec<(&'static str, Vec<u32>)>,
    ) -> GraphItem {
        let mut assocs = vec![(ISPE, true), (HVCC, true)];
        if aux {
            assocs.push((AUXC, true));
        }
        GraphItem {
            itype,
            name: "",
            payload: vec![0x5a; size],
            assocs,
            refs,
        }
    }

    /// An XMP packet item describing `to`.
    pub(crate) fn xmp(name: &'static str, to: Vec<u32>) -> GraphItem {
        GraphItem {
            itype: "mime",
            name,
            payload: b"<x:xmpmeta xmlns:hdrgm='http://ns.adobe.com/hdr-gain-map/1.0/'/>".to_vec(),
            assocs: Vec::new(),
            refs: vec![("cdsc", to)],
        }
    }

    /// An Exif item describing `to`.
    pub(crate) fn exif(to: Vec<u32>) -> GraphItem {
        exif_with_orientation(to, 1)
    }

    /// An Exif item with the given orientation tag describing `to`.
    pub(crate) fn exif_with_orientation(to: Vec<u32>, orientation: u16) -> GraphItem {
        GraphItem {
            itype: "Exif",
            name: "",
            payload: super::tests::heif_exif_blob(orientation),
            assocs: Vec::new(),
            refs: vec![("cdsc", to)],
        }
    }

    /// Run the real writer on `items` (a 4×4 LHDR mask) and return the file.
    pub(crate) fn write_graph_output(items: &[GraphItem], oppo_compat: OppoCompat) -> Vec<u8> {
        write_graph_output_with_properties(items, &[], oppo_compat)
    }

    /// [`write_graph_output`] on a container built with
    /// [`make_graph_heic_with_properties`].
    pub(crate) fn write_graph_output_with_properties(
        items: &[GraphItem],
        extra_ipco: &[u8],
        oppo_compat: OppoCompat,
    ) -> Vec<u8> {
        let source = make_graph_heic_with_properties(items, extra_ipco);
        let mut meta = [0.0f32; 36];
        meta[0] = 3.5;
        meta[2] = 144.0;
        meta[5] = -1.0;
        meta[18] = 10.0;
        meta[19] = 6.0;
        meta[29] = 200.0;
        meta[32] = 30000.0;
        use std::sync::atomic::{AtomicUsize, Ordering};
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let unique = format!(
            "xdremux_test_reference_graph_{}_{}.heic",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        );
        let tmp = std::env::temp_dir().join(unique);
        write_lhdr_iso_output(
            &source,
            &[128u8; 16],
            4,
            4,
            &meta,
            3.0,
            oppo_compat,
            OppoCameraTail::default_for_compat(oppo_compat),
            tmp.to_str().expect("temporary path is valid UTF-8"),
        )
        .expect("writer accepts the reference-graph source");
        let written = std::fs::read(&tmp).expect("read generated HEIC");
        let _ = std::fs::remove_file(&tmp);
        written
    }

    /// Assemble `items` into a HEIC: primary item 1, every payload in `mdat`,
    /// and one `iref` box holding the outgoing references in item order.
    pub(crate) fn make_graph_heic(items: &[GraphItem]) -> Vec<u8> {
        make_graph_heic_with_properties(items, &[])
    }

    /// [`make_graph_heic`] with complete property boxes appended to `ipco`
    /// after the three built-in ones, so items can associate `irot`, `imir`
    /// or any other property at index 4 onwards.
    pub(crate) fn make_graph_heic_with_properties(
        items: &[GraphItem],
        extra_ipco: &[u8],
    ) -> Vec<u8> {
        let mut ftyp_payload = Vec::new();
        ftyp_payload.extend_from_slice(b"heic");
        isobmff::write_u32be(0, &mut ftyp_payload);
        ftyp_payload.extend_from_slice(b"heic");
        ftyp_payload.extend_from_slice(b"mif1");
        let ftyp = isobmff::make_box(b"ftyp", &ftyp_payload);

        let mut ipco = Vec::new();
        ipco.extend_from_slice(&isobmff::make_ispe_box(512, 256));
        ipco.extend_from_slice(&isobmff::make_box(b"hvcC", &[0u8; 23]));
        ipco.extend_from_slice(AUX_C_BOX);
        ipco.extend_from_slice(extra_ipco);
        let ipco = isobmff::make_box(b"ipco", &ipco);
        let mut iprp = ipco;
        let mut ipma = vec![0u8; 4];
        isobmff::write_u32be(items.len() as u32, &mut ipma);
        for (index, item) in items.iter().enumerate() {
            ipma.extend_from_slice(&isobmff::make_ipma_entry(index as u32 + 1, &item.assocs, 0));
        }
        iprp.extend_from_slice(&isobmff::make_box(b"ipma", &ipma));
        let iprp = isobmff::make_box(b"iprp", &iprp);

        let infes: Vec<Vec<u8>> = items
            .iter()
            .enumerate()
            .map(|(index, item)| {
                let id = index as u32 + 1;
                if item.itype != "mime" {
                    return isobmff::make_infe_box(id, item.itype, 0);
                }
                let mut payload = vec![2u8, 0, 0, 0];
                isobmff::write_u16be(id as u16, &mut payload);
                isobmff::write_u16be(0, &mut payload);
                payload.extend_from_slice(b"mime");
                payload.extend_from_slice(item.name.as_bytes());
                payload.push(0);
                payload.extend_from_slice(b"application/rdf+xml\0");
                isobmff::make_box(b"infe", &payload)
            })
            .collect();
        let iinf = isobmff::make_iinf_box(0, &infes);

        let refs: Vec<IrefEntry> = items
            .iter()
            .enumerate()
            .flat_map(|(index, item)| {
                item.refs.iter().map(move |(rtype, to)| IrefEntry {
                    rtype: rtype.to_string(),
                    from: index as u32 + 1,
                    to: to.clone(),
                })
            })
            .collect();
        let iref = isobmff::make_iref_full_box(0, &refs);
        let hdlr = isobmff::make_box(b"hdlr", &[0u8; 8]);
        let pitm = isobmff::make_pitm_box(0, 1);

        let build_meta = |iloc: &[u8]| {
            let mut kids = Vec::new();
            kids.extend_from_slice(&hdlr);
            kids.extend_from_slice(&pitm);
            kids.extend_from_slice(&iinf);
            kids.extend_from_slice(iloc);
            kids.extend_from_slice(&iprp);
            kids.extend_from_slice(&iref);
            let mut payload = vec![0u8; 4];
            payload.extend_from_slice(&kids);
            isobmff::make_box(b"meta", &payload)
        };
        let entry = |index: usize, offset: u64| IlocEntry {
            item_id: index as u32 + 1,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(offset, items[index].payload.len() as u64)],
        };
        // The iloc size does not depend on the offsets, so a placeholder pass
        // gives the `mdat` position the final pass writes.
        let placeholder: Vec<IlocEntry> = (0..items.len()).map(|index| entry(index, 0)).collect();
        let probe = build_meta(&isobmff::make_iloc_box(&placeholder));
        let mut offset = (ftyp.len() + probe.len() + 8) as u64;
        let entries: Vec<IlocEntry> = (0..items.len())
            .map(|index| {
                let entry = entry(index, offset);
                offset += items[index].payload.len() as u64;
                entry
            })
            .collect();
        let meta = build_meta(&isobmff::make_iloc_box(&entries));
        assert_eq!(
            meta.len(),
            probe.len(),
            "iloc size must not depend on offsets"
        );

        let mut out = ftyp;
        out.extend_from_slice(&meta);
        let mut mdat = Vec::new();
        for item in items {
            mdat.extend_from_slice(&item.payload);
        }
        out.extend_from_slice(&isobmff::make_box(b"mdat", &mdat));
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn orient_gainmap_applies_all_exif_transforms() {
        // Two 3-pixel rows with one byte of padding each. The transform must
        // ignore the padding and emit a tightly packed raster.
        let input = [1, 2, 3, 99, 4, 5, 6, 99];
        let cases = [
            (ExifOrientation::Normal, (3, 2), vec![1, 2, 3, 4, 5, 6]),
            (
                ExifOrientation::FlipHorizontal,
                (3, 2),
                vec![3, 2, 1, 6, 5, 4],
            ),
            (ExifOrientation::Rotate180, (3, 2), vec![6, 5, 4, 3, 2, 1]),
            (
                ExifOrientation::FlipVertical,
                (3, 2),
                vec![4, 5, 6, 1, 2, 3],
            ),
            (ExifOrientation::Transpose, (2, 3), vec![1, 4, 2, 5, 3, 6]),
            (
                ExifOrientation::Rotate90Clockwise,
                (2, 3),
                vec![4, 1, 5, 2, 6, 3],
            ),
            (ExifOrientation::Transverse, (2, 3), vec![6, 3, 5, 2, 4, 1]),
            (
                ExifOrientation::Rotate90CounterClockwise,
                (2, 3),
                vec![3, 6, 2, 5, 1, 4],
            ),
        ];

        for (orientation, dimensions, expected) in cases {
            let (output, width, height) =
                orient_gainmap_pixels(&input, 3, 2, 1, 4, orientation).unwrap();
            assert_eq!((width, height), dimensions, "{orientation:?}");
            assert_eq!(output, expected, "{orientation:?}");
        }
    }

    #[test]
    fn orient_gainmap_preserves_multibyte_pixels() {
        let input = [1, 2, 3, 4, 5, 6];
        let (output, width, height) =
            orient_gainmap_pixels(&input, 2, 1, 3, 6, ExifOrientation::FlipHorizontal).unwrap();
        assert_eq!((width, height), (2, 1));
        assert_eq!(output, vec![4, 5, 6, 1, 2, 3]);
    }

    #[test]
    fn edge_tiles_preserve_origin_and_pad_only_bottom_right() {
        let width = 513u32;
        let height = 515u32;
        let pixels: Vec<u8> = (0..height)
            .flat_map(|y| (0..width).map(move |x| ((y * 31 + x * 17) % 251) as u8))
            .collect();
        let at = |x: u32, y: u32| pixels[(y * width + x) as usize];

        let origin = build_padded_gain_tile(&pixels, width, height, 1, width as usize, 0, 0)
            .expect("origin tile");
        assert_eq!(origin[0], at(0, 0));
        assert_eq!(origin[511 * GAIN_TILE_SIZE as usize + 511], at(511, 511));

        let edge = build_padded_gain_tile(
            &pixels,
            width,
            height,
            1,
            width as usize,
            GAIN_TILE_SIZE,
            GAIN_TILE_SIZE,
        )
        .expect("bottom-right edge tile");
        let row = GAIN_TILE_SIZE as usize;
        assert_eq!(edge[0], at(512, 512));
        assert_eq!(edge[2 * row], at(512, 514));
        assert_eq!(edge[row - 1], at(512, 512), "right edge is replicated");
        assert_eq!(edge[2 * row + row - 1], at(512, 514));
        assert_eq!(
            edge[(row - 1) * row],
            at(512, 514),
            "bottom edge is replicated"
        );
        assert_eq!(edge[row * row - 1], at(512, 514));

        let grid = isobmff::make_grid_box(GAIN_TILE_SIZE, GAIN_TILE_SIZE, 2, 2, width, height);
        assert_eq!(&grid[10..12], &[1, 1], "two rows and columns");
        assert_eq!(isobmff::read_u16be(&grid, 12), width as u16);
        assert_eq!(isobmff::read_u16be(&grid, 14), height as u16);
    }

    /// Build a minimal valid ISOBMFF HEIC buffer for testing.
    fn make_minimal_heic() -> Vec<u8> {
        make_minimal_heic_with_exif_orientation(None)
    }

    fn make_minimal_heic_with_exif_orientation(orientation: Option<u16>) -> Vec<u8> {
        let mut out = Vec::new();
        let exif_blob = orientation.map(heif_exif_blob);

        // ftyp
        let mut ftyp_payload = Vec::new();
        ftyp_payload.extend_from_slice(b"heic");
        isobmff::write_u32be(0, &mut ftyp_payload);
        ftyp_payload.extend_from_slice(b"heic");
        ftyp_payload.extend_from_slice(b"mif1");
        out.extend_from_slice(&isobmff::make_box(b"ftyp", &ftyp_payload));

        // ipco with ispe
        let mut ipco = Vec::new();
        ipco.extend_from_slice(&isobmff::make_ispe_box(512, 256));
        let ipco_box = isobmff::make_box(b"ipco", &ipco);

        // ipma
        let mut ipma_payload = vec![0u8; 4];
        isobmff::write_u32be(1, &mut ipma_payload);
        ipma_payload.extend_from_slice(&isobmff::make_ipma_entry(1, &[(1, true)], 0));
        let ipma_box = isobmff::make_box(b"ipma", &ipma_payload);

        let mut iprp = Vec::new();
        iprp.extend_from_slice(&ipco_box);
        iprp.extend_from_slice(&ipma_box);
        let iprp_box = isobmff::make_box(b"iprp", &iprp);

        let infe1 = isobmff::make_infe_box(1, "hvc1", 0);
        let mut iinf_payload = vec![0, 0, 0, 0];
        isobmff::write_u16be(if exif_blob.is_some() { 2 } else { 1 }, &mut iinf_payload);
        iinf_payload.extend_from_slice(&infe1);
        if exif_blob.is_some() {
            iinf_payload.extend_from_slice(&isobmff::make_infe_box(2, "Exif", 0));
        }
        let iinf_box = isobmff::make_box(b"iinf", &iinf_payload);

        let pitm_box = isobmff::make_pitm_box(0, 1);

        let mut iloc_entries = vec![IlocEntry {
            item_id: 1,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(0, 4)],
        }];
        if let Some(blob) = &exif_blob {
            iloc_entries.push(IlocEntry {
                item_id: 2,
                construction_method: 1,
                data_reference_index: 0,
                extents: vec![(0, blob.len() as u64)],
            });
        }
        let iloc = isobmff::make_iloc_box(&iloc_entries);
        let idat_box = isobmff::make_box(b"idat", exif_blob.as_deref().unwrap_or(&[]));
        let hdlr = isobmff::make_box(b"hdlr", &[0u8; 8]);

        let mut meta_kids = Vec::new();
        meta_kids.extend_from_slice(&hdlr);
        meta_kids.extend_from_slice(&pitm_box);
        meta_kids.extend_from_slice(&iinf_box);
        meta_kids.extend_from_slice(&iloc);
        meta_kids.extend_from_slice(&iprp_box);
        meta_kids.extend_from_slice(&idat_box);
        let mut meta_payload = vec![0u8; 4];
        meta_payload.extend_from_slice(&meta_kids);
        out.extend_from_slice(&isobmff::make_box(b"meta", &meta_payload));

        out.extend_from_slice(&isobmff::make_box(b"mdat", &[0u8; 4]));

        out
    }

    pub(crate) fn heif_exif_blob(orientation: u16) -> Vec<u8> {
        let mut tiff = Vec::new();
        tiff.extend_from_slice(b"II");
        tiff.extend_from_slice(&42u16.to_le_bytes());
        tiff.extend_from_slice(&8u32.to_le_bytes());
        tiff.extend_from_slice(&1u16.to_le_bytes());
        tiff.extend_from_slice(&0x0112u16.to_le_bytes());
        tiff.extend_from_slice(&3u16.to_le_bytes());
        tiff.extend_from_slice(&1u32.to_le_bytes());
        tiff.extend_from_slice(&orientation.to_le_bytes());
        tiff.extend_from_slice(&[0, 0]);
        tiff.extend_from_slice(&0u32.to_le_bytes());

        let mut blob = 6u32.to_be_bytes().to_vec();
        blob.extend_from_slice(b"Exif\0\0");
        blob.extend_from_slice(&tiff);
        blob
    }

    #[test]
    fn write_lhdr_minimal_smoke() {
        let source = make_minimal_heic();
        let mask = vec![128u8; 16];
        let mut meta = [0.0f32; 36];
        meta[0] = 3.5;
        meta[2] = 144.0;
        meta[5] = -1.0;
        meta[18] = 10.0;
        meta[19] = 6.0;
        meta[29] = 200.0;
        meta[32] = 30000.0;

        let tmp = std::env::temp_dir().join("xdremux_test_m3_output.heic");
        let result = write_lhdr_iso_output(
            &source,
            &mask,
            4,
            4,
            &meta,
            3.0,
            OppoCompat::Off,
            OppoCameraTail::default_for_compat(OppoCompat::Off),
            tmp.to_str().unwrap(),
        );
        if let Err(ref e) = result {
            eprintln!("write_lhdr_iso_output failed: {e}");
        }
        if let Ok(()) = result {
            let written = std::fs::read(&tmp).unwrap();
            assert!(written.len() > 100, "output should be > 100 bytes");
            let boxes = isobmff::parse_boxes(&written, 0, written.len());
            assert!(boxes.iter().any(|b| &b.btype == b"ftyp"), "ftyp missing");
            assert!(boxes.iter().any(|b| &b.btype == b"meta"), "meta missing");
            assert!(boxes.iter().any(|b| &b.btype == b"mdat"), "mdat missing");
            let _ = std::fs::remove_file(&tmp);
        }
    }

    fn associated_property<'a>(
        meta: &'a isobmff::ParsedMeta,
        item_id: u32,
        property_type: &str,
    ) -> &'a isobmff::PropertyInfo {
        let association = meta
            .ipma_entries
            .iter()
            .find(|entry| entry.item_id == item_id)
            .unwrap_or_else(|| panic!("item {item_id} has no property associations"));
        let (property_index, _) = association
            .associations
            .iter()
            .find(|(index, _)| {
                meta.props
                    .iter()
                    .any(|property| property.index == *index && property.ptype == property_type)
            })
            .unwrap_or_else(|| panic!("item {item_id} has no {property_type} property"));
        meta.props
            .iter()
            .find(|property| property.index == *property_index)
            .expect("associated property is present in ipco")
    }

    fn write_minimal_lhdr_for_properties(oppo_compat: OppoCompat) -> isobmff::ParsedMeta {
        let source = make_minimal_heic();
        let mask = vec![128u8; 16];
        let mut meta = [0.0f32; 36];
        meta[0] = 3.5;
        meta[2] = 144.0;
        meta[5] = -1.0;
        meta[18] = 10.0;
        meta[19] = 6.0;
        meta[29] = 200.0;
        meta[32] = 30000.0;

        let unique = format!(
            "xdremux_test_gain_properties_{}_{}.heic",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("system clock is after the Unix epoch")
                .as_nanos(),
        );
        let tmp = std::env::temp_dir().join(unique);
        write_lhdr_iso_output(
            &source,
            &mask,
            4,
            4,
            &meta,
            3.0,
            oppo_compat,
            OppoCameraTail::default_for_compat(oppo_compat),
            tmp.to_str().expect("temporary path is valid UTF-8"),
        )
        .expect("writer accepts a minimal LHDR source");

        let written = std::fs::read(&tmp).expect("read generated HEIC");
        std::fs::remove_file(&tmp).expect("remove generated HEIC");
        let gain = crate::iso_validate::validate_gain_map_structure(&written)
            .expect("LHDR gain-map declarations match the coded tiles");
        assert_eq!((gain.channel_count, gain.chroma_format_idc), (3, 1));
        isobmff::parse_source_meta(&written).expect("parse generated HEIC metadata")
    }

    #[test]
    fn full_chroma_requires_explicit_apple_output() {
        assert!(!allow_gain_map_444(OppoCompat::Off, false));
        assert_eq!(
            allow_gain_map_444(OppoCompat::Off, true),
            !cfg!(target_env = "ohos")
        );
        assert!(!allow_gain_map_444(OppoCompat::On, true));
        assert!(!allow_gain_map_444(OppoCompat::Auto, true));
    }

    #[test]
    fn gain_map_properties_match_iso_and_oppo_channel_layouts() {
        // Check both LHDR layouts, including their individual colour tags.
        let mono = write_minimal_lhdr_for_properties(OppoCompat::Off);
        let mono_grid_id = mono
            .items
            .iter()
            .find(|item| item.itype == "grid")
            .expect("generated gain grid")
            .item_id;
        assert_eq!(
            associated_property(&mono, mono_grid_id, "pixi").raw,
            isobmff::PIXI_RGB8_BOX
        );
        assert_eq!(
            associated_property(&mono, mono_grid_id, "colr").raw,
            isobmff::COLR_SRGB_BOX
        );
        let mono_tile_id = mono
            .refs
            .iter()
            .find(|reference| reference.rtype == "dimg" && reference.from == mono_grid_id)
            .and_then(|reference| reference.to.first())
            .copied()
            .expect("mono gain grid references a tile");
        assert_eq!(
            associated_property(&mono, mono_tile_id, "colr").raw,
            isobmff::COLR_SRGB_BOX
        );

        let rgb = write_minimal_lhdr_for_properties(OppoCompat::On);
        let rgb_grid_id = rgb
            .items
            .iter()
            .find(|item| item.itype == "grid")
            .expect("generated RGB gain grid")
            .item_id;
        assert_eq!(
            associated_property(&rgb, rgb_grid_id, "pixi").raw,
            isobmff::PIXI_RGB8_BOX
        );
        assert_eq!(
            associated_property(&rgb, rgb_grid_id, "colr").raw,
            isobmff::COLR_UNSPECIFIED_BT601_BOX
        );
        let rgb_tile_id = rgb
            .refs
            .iter()
            .find(|reference| reference.rtype == "dimg" && reference.from == rgb_grid_id)
            .and_then(|reference| reference.to.first())
            .copied()
            .expect("RGB gain grid references a tile");
        assert_eq!(
            associated_property(&rgb, rgb_tile_id, "colr").raw,
            isobmff::COLR_UNSPECIFIED_BT601_BOX
        );
    }

    #[test]
    fn lhdr_iso_tmap_is_written_as_normative_62_byte_item() {
        let source = make_minimal_heic();
        let mask = vec![128u8; 16];
        let mut meta = [0.0f32; 36];
        meta[0] = 3.5;
        meta[2] = 144.0;
        meta[5] = -1.0;
        meta[18] = 10.0;
        meta[19] = 6.0;
        meta[29] = 200.0;
        meta[32] = 30000.0;

        let unique = format!(
            "xdremux_test_normative_tmap_{}_{}.heic",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("system clock is after the Unix epoch")
                .as_nanos(),
        );
        let tmp = std::env::temp_dir().join(unique);
        write_lhdr_iso_output(
            &source,
            &mask,
            4,
            4,
            &meta,
            3.0,
            OppoCompat::Off,
            OppoCameraTail::default_for_compat(OppoCompat::Off),
            tmp.to_str().expect("temporary path is valid UTF-8"),
        )
        .expect("writer writes normative tmap output");

        let written = std::fs::read(&tmp).expect("read generated HEIC");
        std::fs::remove_file(&tmp).expect("remove generated HEIC");
        let parsed = isobmff::parse_source_meta(&written).expect("parse generated HEIC metadata");
        let tmap_id = parsed
            .items
            .iter()
            .find(|item| item.itype == "tmap")
            .expect("generated tmap item")
            .item_id;
        let tmap_extent = parsed
            .iloc_entries
            .iter()
            .find(|entry| entry.item_id == tmap_id)
            .and_then(|entry| entry.extents.first())
            .expect("tmap item extent");
        assert_eq!(tmap_extent.1, 62);
    }

    /// A source primary without its own `irot` gets the EXIF-derived rotation
    /// and a tmap that keeps the primary's storage dimensions. The gain-map
    /// pixels were already rotated by that EXIF orientation, so the gain grid
    /// and the tmap must not rotate them a second time.
    #[test]
    fn write_lhdr_derives_irot_from_exif_and_keeps_tmap_storage_dimensions() {
        let source = make_minimal_heic_with_exif_orientation(Some(6));
        let mask = vec![128u8; 16];
        let mut meta = [0.0f32; 36];
        meta[0] = 3.5;
        meta[2] = 144.0;
        meta[5] = -1.0;
        meta[18] = 10.0;
        meta[19] = 6.0;
        meta[29] = 200.0;
        meta[32] = 30000.0;

        let unique = format!(
            "xdremux_test_exif_orientation_{}_{}.heic",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("system clock is after the Unix epoch")
                .as_nanos(),
        );
        let tmp = std::env::temp_dir().join(unique);
        write_lhdr_iso_output(
            &source,
            &mask,
            4,
            4,
            &meta,
            3.0,
            OppoCompat::Off,
            OppoCameraTail::default_for_compat(OppoCompat::Off),
            tmp.to_str().expect("temporary path is valid UTF-8"),
        )
        .expect("writer accepts a valid HEIC with EXIF orientation");

        let written = std::fs::read(&tmp).expect("read generated HEIC");
        let parsed = isobmff::parse_source_meta(&written).expect("parse generated HEIC metadata");
        let primary_irot = associated_property(&parsed, parsed.primary_id, "irot");
        assert_eq!(isobmff::irot_quarter_turns(&primary_irot.raw).unwrap(), 3);

        let tmap_id = parsed
            .items
            .iter()
            .find(|item| item.itype == "tmap")
            .expect("generated tmap item")
            .item_id;
        let tmap_irot = associated_property(&parsed, tmap_id, "irot");
        assert_eq!(isobmff::irot_quarter_turns(&tmap_irot.raw).unwrap(), 3);
        let tmap_ispe = associated_property(&parsed, tmap_id, "ispe");
        assert_eq!(
            isobmff::ispe_dimensions(&tmap_ispe.raw).unwrap(),
            (512, 256)
        );

        std::fs::remove_file(&tmp).expect("remove generated HEIC");
    }

    #[test]
    fn parse_heic_roundtrip() {
        let source = make_minimal_heic();
        let top = isobmff::parse_boxes(&source, 0, source.len());
        assert!(top.iter().any(|b| &b.btype == b"ftyp"));
        assert!(top.iter().any(|b| &b.btype == b"meta"));
        assert!(top.iter().any(|b| &b.btype == b"mdat"));
    }

    #[test]
    fn prepare_assemble_split_matches_direct_lhdr_write() {
        // The split path (prepare → yuv tiles → assemble) must produce a
        // working ISO output for the same minimal LHDR source as the direct
        // writer, and the YUV tile buffer must be non-empty with the expected
        // per-tile 4:2:0 geometry.
        let source = make_minimal_heic();
        let mask = vec![128u8; 16];
        let mut meta = [0.0f32; 36];
        meta[0] = 3.5;
        meta[2] = 144.0;
        meta[5] = -1.0;
        meta[18] = 10.0;
        meta[19] = 6.0;
        meta[29] = 200.0;
        meta[32] = 30000.0;

        // Compensate for tile padding: a 4x4 gain map gets tiled/padded to
        // 512x512 with edge replication; encode with the gray path's own tile.
        let (prepared, yuv) = prepare_lhdr_tiles(
            &source,
            &mask,
            4,
            4,
            &meta,
            3.0,
            OppoCompat::Off,
            OppoCameraTail::default_for_compat(OppoCompat::Off),
        )
        .expect("prepare_lhdr_tiles succeeds");
        assert_eq!(prepared.rows, 1);
        assert_eq!(prepared.cols, 1);
        assert_eq!(prepared.gain_width, 4);
        assert_eq!(prepared.gain_height, 4);
        // One 512x512 tile, gray → Y(512²) + U(256²) + V(256²)
        let per_tile = 512 * 512 + 256 * 256 + 256 * 256;
        assert_eq!(yuv.len(), per_tile, "single gray tile in 4:2:0 YUV");

        // Encode the tile back with the same x265 path and reassemble.
        // The split path hardcodes hvcC chroma=1 (MediaCodec only does 4:2:0),
        // so re-encode the tile as 4:2:0 gray to keep SPS and hvcC consistent.
        let tile = yuv.clone();
        std::env::set_var("XDREMUX_GM_420", "1");
        let hevc = crate::hevc::encode_hevc_tile_gray(&tile[..512 * 512], 512, 512)
            .expect("re-encode prepared Y tile");
        std::env::remove_var("XDREMUX_GM_420");
        assert!(
            hevc.len() > 100,
            "tile stream should contain NALs (got {} bytes)",
            hevc.len()
        );
        let streams: Vec<&[u8]> = vec![hevc.as_slice()];
        let tmp = std::env::temp_dir().join("xdremux_split_assemble_test.heic");
        let (edr, gm) = assemble_prepared_tiles(&prepared, &streams, tmp.to_str().unwrap())
            .expect("assemble_prepared_tiles succeeds");
        assert!(edr > 0.0);
        assert!(gm > 0.0);

        let written = std::fs::read(&tmp).unwrap();
        assert!(written.len() > 100, "output should be > 100 bytes");
        let tmp_c = std::ffi::CString::new(tmp.to_str().unwrap()).unwrap();
        assert!(
            crate::xdremux_verify_output(tmp_c.as_ptr()),
            "output verifies as ISO HDR"
        );
        let _ = std::fs::remove_file(&tmp);
    }

    // ---- Reference graph (v0.4.9) ------------------------------------------

    use graph_fixture::{
        exif, exif_with_orientation, image, make_graph_heic_with_properties, xmp, GraphItem,
    };

    /// `cdsc` target lists of the item `from`, in file order.
    fn describes(meta: &isobmff::ParsedMeta, from: u32) -> Vec<Vec<u32>> {
        meta.refs
            .iter()
            .filter(|reference| reference.rtype == "cdsc" && reference.from == from)
            .map(|reference| reference.to.clone())
            .collect()
    }

    /// ID of the `mime` item whose name is `name`.
    fn item_named(meta: &isobmff::ParsedMeta, name: &str) -> Option<u32> {
        let needle = format!("{name}\0");
        meta.items
            .iter()
            .find(|item| {
                item.raw_infe
                    .windows(needle.len())
                    .any(|w| w == needle.as_bytes())
            })
            .map(|item| item.item_id)
    }

    /// The only item of `itype`.
    fn only_item(meta: &isobmff::ParsedMeta, itype: &str) -> u32 {
        let mut found = meta.items.iter().filter(|item| item.itype == itype);
        let id = found
            .next()
            .unwrap_or_else(|| panic!("no {itype} item"))
            .item_id;
        assert!(found.next().is_none(), "more than one {itype} item");
        id
    }

    /// The bytes `iloc` locates for `item_id` in `written`.
    fn payload_of(written: &[u8], meta: &isobmff::ParsedMeta, item_id: u32) -> Vec<u8> {
        let entry = meta
            .iloc_entries
            .iter()
            .find(|entry| entry.item_id == item_id)
            .unwrap_or_else(|| panic!("item {item_id} has no extent"));
        assert_eq!(
            entry.construction_method, 0,
            "item {item_id} is not stored in mdat"
        );
        let mut bytes = Vec::new();
        for &(offset, length) in &entry.extents {
            let start = offset as usize;
            let end = start + length as usize;
            bytes.extend_from_slice(&written[start..end]);
        }
        bytes
    }

    /// Parse `written` and check that no item or reference points at
    /// something the file no longer declares.
    fn closed_graph(written: &[u8]) -> isobmff::ParsedMeta {
        let meta = isobmff::parse_source_meta(written).expect("parse output");
        let declared = |id: u32| meta.items.iter().any(|item| item.item_id == id);
        for reference in &meta.refs {
            assert!(
                declared(reference.from),
                "{} reference from undeclared item {}",
                reference.rtype,
                reference.from
            );
            for target in &reference.to {
                assert!(
                    declared(*target),
                    "{} reference {} → {target} dangles",
                    reference.rtype,
                    reference.from
                );
            }
        }
        for entry in meta
            .iloc_entries
            .iter()
            .map(|entry| entry.item_id)
            .chain(meta.ipma_entries.iter().map(|entry| entry.item_id))
        {
            assert!(declared(entry), "item {entry} is not declared");
        }
        for item in &meta.items {
            assert!(
                meta.iloc_entries
                    .iter()
                    .any(|entry| entry.item_id == item.item_id),
                "item {} has no extent",
                item.item_id
            );
            if matches!(item.itype.as_str(), "hvc1" | "grid" | "tmap") {
                assert!(
                    meta.ipma_entries
                        .iter()
                        .any(|entry| entry.item_id == item.item_id),
                    "item {} has no properties",
                    item.item_id
                );
            }
        }
        meta
    }

    #[test]
    fn exif_cdsc_keeps_shared_targets_and_adds_one_compat_record() {
        // Item 2 is an auxiliary image the Exif record shares with the
        // primary. The Android record is added beside it, and the Exif's own
        // record is left exactly as the source wrote it.
        let meta = closed_graph(&graph_fixture::write_graph_output(
            &[
                image("hvc1", 64, false, vec![]),
                image("grid", 8, true, vec![]),
                exif(vec![1, 2]),
                xmp("xmp", vec![1]),
                exif(vec![2]),
            ],
            OppoCompat::Off,
        ));
        let tmap = only_item(&meta, "tmap");
        assert_eq!(describes(&meta, 3), vec![vec![1, 2], vec![1, tmap]]);
        assert_eq!(describes(&meta, 5), vec![vec![2]]);
        // A packet describing something else is not the gain map's business.
        assert_eq!(describes(&meta, 4), vec![vec![1]]);
        let hdrgm = item_named(&meta, "hdrgm-xmp").expect("gain-map XMP is written");
        assert_eq!(describes(&meta, hdrgm), vec![vec![1, tmap]]);

        // A single-target Exif record keeps the reference behaviour.
        let meta = closed_graph(&graph_fixture::write_graph_output(
            &[image("hvc1", 64, false, vec![]), exif(vec![1])],
            OppoCompat::Off,
        ));
        let tmap = only_item(&meta, "tmap");
        assert_eq!(describes(&meta, 2), vec![vec![1], vec![1, tmap]]);
    }

    #[test]
    fn replacing_the_gain_map_maps_shared_references_by_role() {
        const PRIMARY: u32 = 1;
        const AUX: u32 = 2;
        const EXIF: u32 = 3;
        const OLD_TMAP: u32 = 4;
        const OLD_GAIN: u32 = 5;
        const OLD_TILE: u32 = 6;
        const OLD_HDRGM: u32 = 7;
        const SHARED: u32 = 8;
        const REGISTERED: u32 = 9;
        let replaced = [
            image("hvc1", 64, false, vec![]),
            image("grid", 8, true, vec![("auxl", vec![PRIMARY, OLD_GAIN])]),
            GraphItem {
                // The Android record of an earlier conversion.
                refs: vec![("cdsc", vec![PRIMARY]), ("cdsc", vec![PRIMARY, OLD_TMAP])],
                ..exif(vec![])
            },
            image("tmap", 8, false, vec![("dimg", vec![PRIMARY, OLD_GAIN])]),
            image("grid", 8, false, vec![("dimg", vec![OLD_TILE])]),
            image("hvc1", 32, false, vec![]),
            xmp("hdrgm-xmp", vec![PRIMARY, OLD_TMAP]),
            xmp("xmp", vec![PRIMARY, OLD_TMAP, AUX]),
            image("it35", 4, false, vec![("cdsc", vec![OLD_TMAP])]),
        ];
        assert_eq!(replaced.len(), REGISTERED as usize);
        let meta = closed_graph(&graph_fixture::write_graph_output(
            &replaced,
            OppoCompat::Off,
        ));

        // The replaced graph and what described it alone are gone.
        for gone in [OLD_TMAP, OLD_GAIN, OLD_TILE, OLD_HDRGM, REGISTERED] {
            assert!(
                !meta.items.iter().any(|item| item.item_id == gone),
                "item {gone} should be replaced"
            );
        }
        let (tmap, gain) = isobmff::primary_tone_map(&meta).expect("output has one gain-map graph");
        assert_ne!((tmap, gain), (OLD_TMAP, OLD_GAIN));
        assert_eq!(only_item(&meta, "tmap"), tmap);
        assert_ne!(item_named(&meta, "hdrgm-xmp"), Some(OLD_HDRGM));

        // The Exif keeps its own record and reuses the one it already had.
        assert_eq!(
            describes(&meta, EXIF),
            vec![vec![PRIMARY], vec![PRIMARY, tmap]]
        );
        // Shared descriptors follow the role instead of being dropped.
        assert_eq!(describes(&meta, SHARED), vec![vec![PRIMARY, tmap, AUX]]);
        let auxl = meta
            .refs
            .iter()
            .find(|reference| reference.rtype == "auxl" && reference.from == AUX)
            .expect("auxiliary link survives");
        assert_eq!(auxl.to, vec![PRIMARY, gain]);
        let hdrgm = item_named(&meta, "hdrgm-xmp").expect("gain-map XMP is written");
        assert_eq!(describes(&meta, hdrgm), vec![vec![PRIMARY, tmap]]);
        assert_eq!(
            meta.items
                .iter()
                .filter(|item| item.itype == "mime")
                .count(),
            2,
            "one gain-map XMP and the shared packet"
        );
    }

    /// The source graph of the cases below: a primary image, an old gain-map
    /// graph of one tile, and a derived image `2` that tiles with `shared`.
    fn written_over_a_shared_image(shared: u32) -> (Vec<u8>, isobmff::ParsedMeta) {
        const PRIMARY: u32 = 1;
        const OLD_TMAP: u32 = 3;
        const OLD_GAIN: u32 = 4;
        const TILE: u32 = 5;
        let written = graph_fixture::write_graph_output(
            &[
                image("hvc1", 64, false, vec![]),
                image("grid", 8, true, vec![("dimg", vec![shared])]),
                image("tmap", 8, false, vec![("dimg", vec![PRIMARY, OLD_GAIN])]),
                image("grid", 8, false, vec![("dimg", vec![TILE])]),
                image("hvc1", 32, false, vec![]),
            ],
            OppoCompat::Off,
        );
        let meta = closed_graph(&written);
        // Whatever else is kept, the primary image ends up with the one tone
        // map that was written, and the file is one this app reads again as
        // a standard ISO HDR HEIC.
        let (tmap, _) = isobmff::primary_tone_map(&meta).expect("one gain-map graph");
        assert_eq!(only_item(&meta, "tmap"), tmap);
        assert!(
            !meta.items.iter().any(|item| item.item_id == OLD_TMAP),
            "the old tone map is replaced"
        );
        assert!(crate::iso_validate::validate_gain_map_graph(&written).is_ok());
        assert!(matches!(
            crate::iso_source::classify(&written),
            crate::iso_source::IsoSource::Hdr(_)
        ));
        (written, meta)
    }

    #[test]
    fn a_tile_another_image_uses_stays_while_the_old_tone_map_gives_way() {
        const DERIVED: u32 = 2;
        const OLD_GAIN: u32 = 4;
        const TILE: u32 = 5;
        let (written, meta) = written_over_a_shared_image(TILE);

        // The derived image keeps the tile it lists, with its bytes and its
        // properties; the rest of the old graph is replaced.
        assert!(
            meta.items
                .iter()
                .any(|item| item.item_id == TILE && item.itype == "hvc1"),
            "the shared tile is kept"
        );
        assert!(
            !meta.items.iter().any(|item| item.item_id == OLD_GAIN),
            "the old gain map is replaced"
        );
        let dimg = meta
            .refs
            .iter()
            .find(|reference| reference.rtype == "dimg" && reference.from == DERIVED)
            .expect("the derived image keeps its tile list");
        assert_eq!(dimg.to, vec![TILE]);
        assert_eq!(payload_of(&written, &meta, TILE), vec![0x5a; 32]);
        assert!(
            meta.ipma_entries.iter().any(|entry| entry.item_id == TILE),
            "the shared tile keeps its properties"
        );
    }

    #[test]
    fn a_gain_map_another_image_tiles_with_is_kept_whole() {
        const DERIVED: u32 = 2;
        const OLD_GAIN: u32 = 4;
        const TILE: u32 = 5;
        let (written, meta) = written_over_a_shared_image(OLD_GAIN);

        // A derived image that tiles with the old gain map itself keeps that
        // image, and with it every tile the image is made of.
        let dimg = meta
            .refs
            .iter()
            .find(|reference| reference.rtype == "dimg" && reference.from == DERIVED)
            .expect("the derived image keeps its tile list");
        assert_eq!(dimg.to, vec![OLD_GAIN]);
        let tiles = meta
            .refs
            .iter()
            .find(|reference| reference.rtype == "dimg" && reference.from == OLD_GAIN)
            .expect("the kept gain map keeps its tiles");
        assert_eq!(tiles.to, vec![TILE]);
        assert_eq!(payload_of(&written, &meta, OLD_GAIN), vec![0x5a; 8]);
        assert_eq!(payload_of(&written, &meta, TILE), vec![0x5a; 32]);
    }

    #[test]
    fn the_tile_list_of_a_derived_image_keeps_every_position() {
        // A derived image may list one tile twice. Its list is not a record
        // to merge: the image is built from the tiles in that order.
        const DERIVED: u32 = 2;
        const OLD_TMAP: u32 = 3;
        const OLD_GAIN: u32 = 4;
        const TILE: u32 = 5;
        let written = graph_fixture::write_graph_output(
            &[
                image("hvc1", 64, false, vec![]),
                image("grid", 8, true, vec![("dimg", vec![TILE, TILE])]),
                image("tmap", 8, false, vec![("dimg", vec![1, OLD_GAIN])]),
                image("grid", 8, false, vec![("dimg", vec![TILE])]),
                image("hvc1", 32, false, vec![]),
            ],
            OppoCompat::Off,
        );
        let meta = closed_graph(&written);
        let dimg = meta
            .refs
            .iter()
            .find(|reference| reference.rtype == "dimg" && reference.from == DERIVED)
            .expect("the derived image keeps its tile list");
        assert_eq!(dimg.to, vec![TILE, TILE]);
        assert_eq!(only_item(&meta, "tmap") != OLD_TMAP, true);
    }

    #[test]
    fn a_packet_that_carries_gain_map_metadata_is_not_dropped_for_that_alone() {
        const PRIMARY: u32 = 1;
        const AUX: u32 = 2;
        const OLD_TMAP: u32 = 3;
        const OLD_GAIN: u32 = 4;
        const TILE: u32 = 5;
        const SHARED: u32 = 6;
        const DEDICATED: u32 = 7;
        const MAIN: u32 = 8;
        // An XMP packet with the gain-map namespace besides its own metadata.
        let packet = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/"><rdf:RDF><rdf:Description dc:title="kept" hdrgm:Version="1.0" hdrgm:Gain="3.5"/></rdf:RDF></x:xmpmeta>"#;
        let mut shared = xmp("xmp", vec![PRIMARY, OLD_TMAP, AUX]);
        shared.payload = packet.to_vec();
        // The dedicated gain-map packet, describing an auxiliary image too.
        let mut dedicated = xmp("hdrgm-xmp", vec![PRIMARY, OLD_TMAP, AUX]);
        dedicated.payload = packet.to_vec();
        // The primary image's own packet, with the gain-map namespace in it.
        let mut main = xmp("main-xmp", vec![PRIMARY, OLD_TMAP]);
        main.payload = packet.to_vec();
        let written = graph_fixture::write_graph_output(
            &[
                image("hvc1", 64, false, vec![]),
                image("grid", 8, true, vec![("auxl", vec![PRIMARY])]),
                image("tmap", 8, false, vec![("dimg", vec![PRIMARY, OLD_GAIN])]),
                image("grid", 8, false, vec![("dimg", vec![TILE])]),
                image("hvc1", 32, false, vec![]),
                shared,
                dedicated,
                main,
            ],
            OppoCompat::Off,
        );
        let meta = closed_graph(&written);
        let tmap = only_item(&meta, "tmap");

        // Every packet survives with its bytes untouched, and what it
        // described it still describes; the tone map is the new one.
        for (item, name) in [(SHARED, "shared"), (DEDICATED, "dedicated"), (MAIN, "main")] {
            assert!(
                meta.items.iter().any(|found| found.item_id == item),
                "the {name} packet is kept"
            );
            assert_eq!(
                payload_of(&written, &meta, item),
                packet.to_vec(),
                "the {name} packet is not rewritten"
            );
        }
        assert_eq!(describes(&meta, SHARED), vec![vec![PRIMARY, tmap, AUX]]);
        assert_eq!(describes(&meta, DEDICATED), vec![vec![PRIMARY, tmap, AUX]]);
        assert_eq!(describes(&meta, MAIN), vec![vec![PRIMARY, tmap]]);
        assert!(
            meta.refs
                .iter()
                .any(|reference| reference.rtype == "auxl" && reference.from == AUX),
            "the auxiliary image keeps its link"
        );
    }

    #[test]
    fn ipma_widens_properties_when_new_gain_map_crosses_index_127() {
        let padding = isobmff::make_box(b"free", &[]).repeat(124);
        let written = graph_fixture::write_graph_output_with_properties(
            &[image("hvc1", 32, false, vec![])],
            &padding,
            OppoCompat::On,
        );
        let meta = closed_graph(&written);
        assert_eq!(meta.ipma_flags, 1);
        let (_, gain) = isobmff::primary_tone_map(&meta).unwrap();
        let pixi = associated_property(&meta, gain, "pixi");
        assert!(pixi.index > 127);
        assert_eq!(pixi.raw, PIXI_RGB8_BOX);
        crate::iso_validate::validate_gain_map_structure(&written).unwrap();
    }

    #[test]
    fn replaced_gain_map_output_is_a_valid_gain_map_file() {
        let written = graph_fixture::write_graph_output(
            &[
                image("hvc1", 64, false, vec![]),
                image("grid", 8, true, vec![("auxl", vec![1, 4])]),
                image("tmap", 8, false, vec![("dimg", vec![1, 4])]),
                image("grid", 8, false, vec![("dimg", vec![5])]),
                image("hvc1", 32, false, vec![]),
                xmp("hdrgm-xmp", vec![1, 3]),
            ],
            OppoCompat::On,
        );
        crate::iso_validate::validate_gain_map_structure(&written)
            .expect("output keeps a well-formed gain-map graph");
        let meta = closed_graph(&written);
        let (_, gain) = isobmff::primary_tone_map(&meta).unwrap();
        assert_eq!(
            meta.refs
                .iter()
                .find(|reference| reference.rtype == "auxl")
                .map(|reference| reference.to.clone()),
            Some(vec![1, gain])
        );
    }

    #[test]
    fn styles_reject_fake_compressed_payloads_at_the_thumbnail_stage() {
        // An Exif with the fields the Styles scaffold rewrites, describing
        // both the primary and an auxiliary image kept from the source.
        let mut payload = 6u32.to_be_bytes().to_vec();
        payload.extend_from_slice(b"Exif\0\0");
        payload.extend_from_slice(&crate::sdr_source::minimal_exif_tiff("2020:01:01 00:00:00"));
        let base = graph_fixture::write_graph_output(
            &[
                image("hvc1", 64, false, vec![]),
                image("grid", 8, true, vec![("auxl", vec![1, 5])]),
                GraphItem {
                    itype: "Exif",
                    name: "",
                    payload,
                    assocs: Vec::new(),
                    refs: vec![("cdsc", vec![1, 2])],
                },
                image("tmap", 8, false, vec![("dimg", vec![1, 5])]),
                image("grid", 8, false, vec![("dimg", vec![6])]),
                image("hvc1", 32, false, vec![]),
                xmp("xmp", vec![1, 4, 2]),
            ],
            OppoCompat::Off,
        );
        let before = isobmff::parse_source_meta(&base).expect("parse base");
        // The graph fixture's image payloads are synthetic byte patterns, not
        // decodable HEVC. Since plan 0.5.0-C2 removed the black-placeholder
        // thumbnail fallback, adding Styles to such a file must fail at the
        // thumbnail stage (naming it) rather than publish a structurally
        // valid file with a fake preview. Shared-reference preservation
        // through a *real* Styles addition is covered by the lib.rs ISO
        // gain-map tests, which build decodable primaries and gain tiles.
        let error = crate::styles_native::styles_native_preserving_hdr(&base)
            .expect_err("fake compressed payloads cannot produce a real thumbnail");
        assert!(
            error.contains("linear thumb") || error.contains("gain decode"),
            "failure must name its stage, got: {error}"
        );
        let _ = before;
    }

    // ---- Orientation (v0.4.9) ----------------------------------------------

    /// One transform property: `irot` with `value` counter-clockwise quarter
    /// turns (`IROT`), or `imir` with `value` as the mirror axis (`IMIR`).
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    struct Transform(u8, u8);

    const IROT: u8 = 0;
    const IMIR: u8 = 1;

    /// `ipco` index of the first transform property in [`transform_source`].
    const FIRST_TRANSFORM: u32 = 4;

    fn transform_box(transform: Transform) -> Vec<u8> {
        match transform.0 {
            IROT => isobmff::make_irot_box(transform.1),
            _ => isobmff::make_imir_box(transform.1),
        }
    }

    /// A source whose primary (item 1) carries `chain` in this association
    /// order, plus — for `exif_orientation` — an Exif item (item 2) holding
    /// that orientation tag.
    fn transform_source(exif_orientation: Option<u16>, chain: &[(Transform, bool)]) -> Vec<u8> {
        let mut extra_ipco = Vec::new();
        let mut assocs = vec![(graph_fixture::ISPE, true), (graph_fixture::HVCC, true)];
        for (position, (transform, essential)) in chain.iter().enumerate() {
            extra_ipco.extend_from_slice(&transform_box(*transform));
            assocs.push((FIRST_TRANSFORM + position as u32, *essential));
        }
        let mut items = vec![GraphItem {
            itype: "hvc1",
            name: "",
            payload: vec![0x5a; 64],
            assocs,
            refs: Vec::new(),
        }];
        if let Some(orientation) = exif_orientation {
            items.push(exif_with_orientation(vec![1], orientation));
        }
        make_graph_heic_with_properties(&items, &extra_ipco)
    }

    /// Transform chain an item associates, in `ipma` order, with essential flags.
    fn transform_chain(meta: &isobmff::ParsedMeta, item_id: u32) -> Vec<(Transform, bool)> {
        meta.ipma_entries
            .iter()
            .find(|entry| entry.item_id == item_id)
            .map(|entry| {
                entry
                    .associations
                    .iter()
                    .filter_map(|(index, essential)| {
                        let property = meta.props.iter().find(|p| p.index == *index)?;
                        match property.ptype.as_str() {
                            "irot" => Some((
                                Transform(IROT, isobmff::irot_quarter_turns(&property.raw).ok()?),
                                *essential,
                            )),
                            "imir" => Some((
                                Transform(IMIR, isobmff::imir_axis(&property.raw).ok()?),
                                *essential,
                            )),
                            _ => None,
                        }
                    })
                    .collect()
            })
            .unwrap_or_default()
    }

    /// `(property type, essential)` of every association of an item.
    fn associations(meta: &isobmff::ParsedMeta, item_id: u32) -> Vec<(String, bool)> {
        meta.ipma_entries
            .iter()
            .find(|entry| entry.item_id == item_id)
            .map(|entry| {
                entry
                    .associations
                    .iter()
                    .map(|(index, essential)| {
                        let ptype = meta
                            .props
                            .iter()
                            .find(|property| property.index == *index)
                            .map(|property| property.ptype.clone())
                            .unwrap_or_default();
                        (ptype, *essential)
                    })
                    .collect()
            })
            .unwrap_or_default()
    }

    /// A tightly packed 8-bit plane.
    #[derive(Clone, Debug)]
    struct Plane {
        width: usize,
        height: usize,
        pixels: Vec<u8>,
    }

    impl Plane {
        fn build(width: usize, height: usize, value: impl Fn(usize, usize) -> u8) -> Self {
            let mut pixels = Vec::with_capacity(width * height);
            for y in 0..height {
                for x in 0..width {
                    pixels.push(value(x, y));
                }
            }
            Self {
                width,
                height,
                pixels,
            }
        }

        fn get(&self, x: usize, y: usize) -> u8 {
            self.pixels[y * self.width + x]
        }

        /// `irot` with one quarter turn: rotate 90° counter-clockwise.
        fn rotate_ccw(&self) -> Self {
            Self::build(self.height, self.width, |x, y| {
                self.get(self.width - 1 - y, x)
            })
        }

        /// `imir`: axis 0 mirrors along the vertical axis (left ↔ right),
        /// axis 1 along the horizontal axis (top ↔ bottom).
        fn mirror(&self, axis: u8) -> Self {
            Self::build(self.width, self.height, |x, y| {
                if axis == 0 {
                    self.get(self.width - 1 - x, y)
                } else {
                    self.get(x, self.height - 1 - y)
                }
            })
        }

        /// Apply an item's transform chain the way a reader displays it.
        fn present(&self, chain: &[(Transform, bool)]) -> Self {
            chain
                .iter()
                .fold(self.clone(), |plane, (transform, _)| match transform.0 {
                    IROT => (0..transform.1).fold(plane, |plane, _| plane.rotate_ccw()),
                    _ => plane.mirror(transform.1),
                })
        }

        /// Top-left pixel of the brightest region: highest value, ties broken
        /// by the smallest row and then column.
        fn brightest(&self) -> (usize, usize) {
            let mut best = (0usize, 0usize);
            for y in 0..self.height {
                for x in 0..self.width {
                    if self.get(x, y) > self.get(best.0, best.1) {
                        best = (x, y);
                    }
                }
            }
            best
        }
    }

    /// Where the HDR picture is brightest: the base lightened by the gain
    /// map aligned with it (base × gain, so nothing saturates), ties broken
    /// like [`Plane::brightest`]. Both layers are given in display
    /// coordinates.
    fn hdr_highlight(base: &Plane, gain: &Plane) -> (usize, usize) {
        assert_eq!((base.width, base.height), (gain.width, gain.height));
        let value = |x: usize, y: usize| u32::from(base.get(x, y)) * u32::from(gain.get(x, y));
        let mut best = (0usize, 0usize);
        for y in 0..base.height {
            for x in 0..base.width {
                if value(x, y) > value(best.0, best.1) {
                    best = (x, y);
                }
            }
        }
        best
    }

    const PHOTO_WIDTH: usize = 640;
    const PHOTO_HEIGHT: usize = 320;

    /// The stored picture: a non-square frame with a different shade in each
    /// corner block and one bright rectangle right of centre in the upper
    /// half. Every edge lies on an 8-pixel boundary so the UHDR fixture JPEG
    /// can code it block by block without loss.
    fn photo_value(x: usize, y: usize) -> u8 {
        const BLOCK: usize = 96;
        if (400..496).contains(&x) && (48..144).contains(&y) {
            255
        } else if x < BLOCK && y < BLOCK {
            20
        } else if x >= PHOTO_WIDTH - BLOCK && y < BLOCK {
            90
        } else if x < BLOCK && y >= PHOTO_HEIGHT - BLOCK {
            150
        } else if x >= PHOTO_WIDTH - BLOCK && y >= PHOTO_HEIGHT - BLOCK {
            210
        } else {
            120
        }
    }

    /// The six shades of [`photo_value`]: four corners, background, highlight.
    const SHADES: [u8; 6] = [20, 90, 150, 210, 120, 255];

    fn photo() -> Plane {
        Plane::build(PHOTO_WIDTH, PHOTO_HEIGHT, photo_value)
    }

    /// Index of the `candidates` entry nearest to `value`.
    fn nearest(value: u8, candidates: &[u8]) -> usize {
        let mut best = 0;
        for (index, candidate) in candidates.iter().enumerate() {
            if candidate.abs_diff(value) < candidates[best].abs_diff(value) {
                best = index;
            }
        }
        best
    }

    /// Luma of the gain map a prepare function packed for the platform
    /// encoder: the exact pixels every encoder receives, before compression.
    fn packed_gain_luma(yuv: &[u8], width: usize, height: usize) -> Plane {
        const TILE: usize = 512;
        const TILE_BYTES: usize = TILE * TILE * 3 / 2;
        let cols = width.div_ceil(TILE);
        Plane::build(width, height, |x, y| {
            let tile = (y / TILE) * cols + x / TILE;
            yuv[tile * TILE_BYTES + (y % TILE) * TILE + (x % TILE)]
        })
    }

    fn lhdr_meta() -> [f32; 36] {
        let mut meta = [0.0f32; 36];
        meta[0] = 3.5;
        meta[2] = 144.0;
        meta[5] = -1.0;
        meta[18] = 10.0;
        meta[19] = 6.0;
        meta[29] = 200.0;
        meta[32] = 30000.0;
        meta
    }

    const LHDR_EDR: f32 = 3.0;

    /// Gain value the LHDR reconstruction yields for a constant mask shade.
    fn lhdr_gain_of(mask: u8) -> u8 {
        crate::gainmap::reconstruct_tight(&[mask; 16], 4, 4, LHDR_EDR, 3.5)[0]
    }

    fn tail_for(oppo_compat: OppoCompat) -> OppoCameraTail {
        OppoCameraTail::default_for_compat(oppo_compat)
    }

    fn unique_temp(name: &str) -> std::path::PathBuf {
        std::env::temp_dir().join(format!(
            "xdremux_test_orientation_{name}_{}_{}.heic",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("system clock is after the Unix epoch")
                .as_nanos(),
        ))
    }

    #[test]
    #[cfg(all(xdremux_hevc_x265, not(target_env = "ohos")))]
    fn uhdr_gain_map_sampling_in_written_heic() {
        let source = transform_source(Some(6), &[(Transform(IMIR, 0), true)]);
        let jpeg = crate::uhdr_jpeg::IDENTITY_GAINMAP_JPEG;
        let default = write_uhdr_fixture(&source, jpeg, "default420");
        assert!(isobmff::has_lossy_iso_gainmap_420(&default));

        let primary = isobmff::parse_source_meta(&default).unwrap();
        assert_eq!(
            transform_chain(&primary, primary.primary_id),
            vec![(Transform(IMIR, 0), true), (Transform(IROT, 0), true)]
        );
        let tmp = unique_temp("full444");
        write_uhdr_iso_output_with_color_space(
            &source,
            jpeg,
            &crate::uhdr_jpeg::neutral_meta_floats(),
            true,
            true,
            OppoCompat::Off,
            tail_for(OppoCompat::Off),
            tmp.to_str().unwrap(),
        )
        .unwrap();
        let full = std::fs::read(&tmp).unwrap();
        let plan = crate::pipeline::plan_output(
            tmp.to_str().unwrap(),
            r#"{"outputMode":"oppo","oppoCompatibility":"on"}"#,
        );
        assert_eq!(plan["convertible"], false, "{plan}");
        assert!(
            plan["convertError"].as_str().unwrap().contains("4:4:4"),
            "{plan}"
        );
        let error = write_iso_oppo_compat_bytes(&full, OppoCompat::On)
            .err()
            .unwrap();
        assert_eq!(error, plan["convertError"].as_str().unwrap());
        std::fs::remove_file(tmp).unwrap();
        let meta = isobmff::parse_source_meta(&full).unwrap();
        let (_, gain) = isobmff::primary_tone_map(&meta).unwrap();
        let tile = meta
            .refs
            .iter()
            .find(|r| r.from == gain && r.rtype == "dimg")
            .unwrap()
            .to[0];
        let hvcc = associated_property(&meta, tile, "hvcC");
        assert_eq!(hvcc.raw[8 + 16] & 3, 3);
    }

    fn write_uhdr_fixture(source: &[u8], gainmap_jpeg: &[u8], name: &str) -> Vec<u8> {
        let mut meta_floats = crate::uhdr_jpeg::neutral_meta_floats();
        meta_floats[4..7].fill(4.0);
        meta_floats[17..19].fill(4.0);
        let tmp = unique_temp(name);
        write_uhdr_iso_output(
            source,
            gainmap_jpeg,
            &meta_floats,
            OppoCompat::Off,
            tail_for(OppoCompat::Off),
            tmp.to_str().expect("temporary path is valid UTF-8"),
        )
        .expect("writer accepts the UHDR source");
        let written = std::fs::read(&tmp).expect("read generated HEIC");
        let _ = std::fs::remove_file(&tmp);
        written
    }

    fn write_lhdr_fixture(
        source: &[u8],
        mask: &[u8],
        name: &str,
        oppo_compat: OppoCompat,
    ) -> Vec<u8> {
        let tmp = unique_temp(name);
        write_lhdr_iso_output(
            source,
            mask,
            PHOTO_WIDTH as u32,
            PHOTO_HEIGHT as u32,
            &lhdr_meta(),
            LHDR_EDR,
            oppo_compat,
            tail_for(oppo_compat),
            tmp.to_str().expect("temporary path is valid UTF-8"),
        )
        .expect("writer accepts the LHDR source");
        let written = std::fs::read(&tmp).expect("read generated HEIC");
        let _ = std::fs::remove_file(&tmp);
        written
    }

    fn gain_grid_id(meta: &isobmff::ParsedMeta) -> u32 {
        meta.items
            .iter()
            .find(|item| item.itype == "grid")
            .expect("generated gain grid")
            .item_id
    }

    /// A baseline grayscale JPEG that codes each 8×8 block by its DC
    /// coefficient only. With the quantiser table set to 1 it reproduces a
    /// block-constant picture exactly, so a test can hand the UHDR path a gain
    /// map with known pixels.
    fn encode_block_constant_jpeg(plane: &Plane) -> Vec<u8> {
        fn push_bits(bits: &mut Vec<bool>, value: u32, count: u8) {
            for shift in (0..count).rev() {
                bits.push((value >> shift) & 1 == 1);
            }
        }

        assert_eq!(plane.width % 8, 0);
        assert_eq!(plane.height % 8, 0);
        let mut out = vec![0xFF, 0xD8];
        // DQT: table 0, every coefficient quantised by 1.
        out.extend_from_slice(&[0xFF, 0xDB, 0x00, 0x43, 0x00]);
        out.extend(std::iter::repeat(1u8).take(64));
        // SOF0: 8-bit baseline, one component, 1x1 sampling, table 0.
        let mut frame = vec![0x08];
        frame.extend_from_slice(&(plane.height as u16).to_be_bytes());
        frame.extend_from_slice(&(plane.width as u16).to_be_bytes());
        frame.extend_from_slice(&[0x01, 0x01, 0x11, 0x00]);
        out.extend_from_slice(&[0xFF, 0xC0, 0x00, 0x0B]);
        out.extend_from_slice(&frame);
        // DHT: the standard luminance DC table (Annex K).
        let lengths: [u8; 16] = [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0];
        let symbols: [u8; 12] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];
        out.extend_from_slice(&[0xFF, 0xC4, 0x00, 0x1F, 0x00]);
        out.extend_from_slice(&lengths);
        out.extend_from_slice(&symbols);
        // The AC table holds a single one-bit code for the end-of-block
        // symbol (0x00): every block ends right after its DC coefficient.
        out.extend_from_slice(&[0xFF, 0xC4, 0x00, 0x14, 0x10]);
        out.extend_from_slice(&[1u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00]);
        let mut codes: Vec<(u8, u16)> = Vec::new();
        let mut code = 0u16;
        for (index, count) in lengths.iter().enumerate() {
            for _ in 0..*count {
                codes.push((index as u8 + 1, code));
                code += 1;
            }
            code <<= 1;
        }
        // SOS: component 1, DC and AC table 0.
        out.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00]);

        let mut bits = Vec::new();
        let mut previous_dc = 0i32;
        for top in (0..plane.height).step_by(8) {
            for left in (0..plane.width).step_by(8) {
                let dc = (i32::from(plane.get(left, top)) - 128) * 8;
                let difference = dc - previous_dc;
                previous_dc = dc;
                let category = if difference == 0 {
                    0
                } else {
                    (32 - difference.unsigned_abs().leading_zeros()) as u8
                };
                let (length, pattern) = codes[category as usize];
                push_bits(&mut bits, u32::from(pattern), length);
                if category > 0 {
                    // Negative differences are stored as their one's complement.
                    let stored = if difference < 0 {
                        difference - 1
                    } else {
                        difference
                    };
                    push_bits(&mut bits, stored as u32, category);
                }
                // End of block: all 63 AC coefficients are zero.
                bits.push(false);
            }
        }
        for chunk in bits.chunks(8) {
            let mut byte = 0u8;
            for (position, bit) in chunk.iter().enumerate() {
                if *bit {
                    byte |= 0x80 >> position;
                }
            }
            out.push(byte);
            if byte == 0xFF {
                out.push(0x00);
            }
        }
        out.extend_from_slice(&[0xFF, 0xD9]);
        out
    }

    #[test]
    fn remux_keeps_each_images_transforms_in_association_order() {
        let primary_chain = [(Transform(IROT, 1), true), (Transform(IMIR, 0), false)];
        let thumb_chain = [(Transform(IMIR, 1), true), (Transform(IROT, 3), true)];
        let mut extra_ipco = Vec::new();
        let mut primary_assocs = vec![(graph_fixture::ISPE, true), (graph_fixture::HVCC, true)];
        for (position, (transform, essential)) in primary_chain.iter().enumerate() {
            extra_ipco.extend_from_slice(&transform_box(*transform));
            primary_assocs.push((FIRST_TRANSFORM + position as u32, *essential));
        }
        let mut thumb_assocs = vec![(graph_fixture::ISPE, true), (graph_fixture::HVCC, true)];
        for (position, (transform, essential)) in thumb_chain.iter().enumerate() {
            extra_ipco.extend_from_slice(&transform_box(*transform));
            thumb_assocs.push((FIRST_TRANSFORM + 2 + position as u32, *essential));
        }
        let items = [
            GraphItem {
                itype: "hvc1",
                name: "",
                payload: vec![0x5a; 64],
                assocs: primary_assocs,
                refs: Vec::new(),
            },
            GraphItem {
                itype: "hvc1",
                name: "",
                payload: vec![0x5a; 32],
                assocs: thumb_assocs,
                refs: Vec::new(),
            },
            exif_with_orientation(vec![1, 2], 6),
        ];
        let source = make_graph_heic_with_properties(&items, &extra_ipco);
        let before = isobmff::parse_source_meta(&source).expect("parse source");
        let written =
            graph_fixture::write_graph_output_with_properties(&items, &extra_ipco, OppoCompat::Off);
        let after = isobmff::parse_source_meta(&written).expect("parse output");

        // Another retained image keeps every association exactly as it was.
        assert_eq!(associations(&after, 2), associations(&before, 2));
        // The primary keeps its own as a prefix; only additions follow.
        let source_primary = associations(&before, 1);
        assert_eq!(
            &associations(&after, 1)[..source_primary.len()],
            source_primary.as_slice()
        );
        assert_eq!(transform_chain(&after, 1), primary_chain.to_vec());
        assert_eq!(transform_chain(&after, 2), thumb_chain.to_vec());
        // Both new HDR items follow the primary, not the other image.
        let (tmap, gain) = isobmff::primary_tone_map(&after).expect("gain-map graph");
        assert_eq!(transform_chain(&after, gain), primary_chain.to_vec());
        assert_eq!(transform_chain(&after, tmap), primary_chain.to_vec());
        assert!(
            crate::verify_iso_gain_map(&written),
            "the output stays a valid gain-map file"
        );
    }

    #[test]
    fn gain_map_items_inherit_the_primary_rotation_and_mirror_chain() {
        let chains: [(&str, Vec<(Transform, bool)>); 5] = [
            ("rotation", vec![(Transform(IROT, 1), true)]),
            (
                "rotate then mirror",
                vec![(Transform(IROT, 1), true), (Transform(IMIR, 0), false)],
            ),
            (
                "mirror then rotate",
                vec![(Transform(IMIR, 1), true), (Transform(IROT, 3), true)],
            ),
            ("mirror", vec![(Transform(IMIR, 0), true)]),
            (
                "three steps",
                vec![
                    (Transform(IROT, 2), true),
                    (Transform(IMIR, 1), true),
                    (Transform(IROT, 1), true),
                ],
            ),
        ];
        for (label, chain) in chains {
            let source = transform_source(None, &chain);
            let written =
                write_uhdr_fixture(&source, crate::uhdr_jpeg::IDENTITY_GAINMAP_JPEG, label);
            let meta = isobmff::parse_source_meta(&written).expect("parse output");
            let (tmap, gain) = isobmff::primary_tone_map(&meta).expect("gain-map graph");
            let written_chain = transform_chain(&meta, meta.primary_id);
            assert!(
                written_chain.starts_with(&chain),
                "{label}: primary keeps its chain first: {written_chain:?}"
            );
            // A primary that carries no `irot` also gets the EXIF-derived
            // zero rotation; the gain map follows the primary exactly.
            assert_eq!(
                transform_chain(&meta, gain),
                written_chain,
                "{label}: gain grid"
            );
            assert_eq!(transform_chain(&meta, tmap), written_chain, "{label}: tmap");
            if chain.iter().any(|(transform, _)| transform.0 == IROT) {
                assert_eq!(written_chain, chain, "{label}: nothing is added");
            }
            assert!(
                crate::verify_iso_gain_map(&written),
                "{label}: the output stays a valid gain-map file"
            );
        }
    }

    #[test]
    fn lhdr_gain_map_lines_up_with_the_primary_in_display_coordinates() {
        // (label, EXIF orientation, primary chain, display position of the
        // bright rectangle). The four display positions are all different, so
        // a missing or repeated rotation or mirror moves the highlight of the
        // gain map away from the highlight of the primary.
        let cases: [(&str, Option<u16>, Vec<(Transform, bool)>, (usize, usize)); 4] = [
            ("none", None, vec![], (400, 48)),
            ("exif_only", Some(6), vec![], (176, 400)),
            (
                "rotate_then_mirror",
                None,
                vec![(Transform(IROT, 1), true), (Transform(IMIR, 0), false)],
                (176, 144),
            ),
            (
                "mirror_then_rotate",
                None,
                vec![(Transform(IMIR, 0), true), (Transform(IROT, 1), true)],
                (48, 400),
            ),
        ];
        // The reconstruction maps each shade of the mask to its own gain value.
        let gain_of: Vec<u8> = SHADES.iter().map(|shade| lhdr_gain_of(*shade)).collect();
        for (first, value) in gain_of.iter().enumerate() {
            for other in &gain_of[first + 1..] {
                assert!(
                    value.abs_diff(*other) >= 6,
                    "mask shades must stay distinguishable: {gain_of:?}"
                );
            }
        }

        let mask = photo();
        // The transform chain every case writes for its gain map, to show
        // below that the check tells the chains apart.
        let mut written_chains: Vec<Vec<(Transform, bool)>> = Vec::new();
        for (label, exif_orientation, chain, _) in &cases {
            let source = transform_source(*exif_orientation, chain);
            let software = write_lhdr_fixture(&source, &mask.pixels, label, OppoCompat::Off);
            let meta = isobmff::parse_source_meta(&software).expect("parse software output");
            written_chains.push(transform_chain(&meta, gain_grid_id(&meta)));
        }
        assert_eq!(
            written_chains
                .iter()
                .map(|chain| format!("{chain:?}"))
                .collect::<std::collections::HashSet<_>>()
                .len(),
            cases.len(),
            "every case writes a different chain: {written_chains:?}"
        );
        // Both LHDR input layouts must land in the same display frame.
        for oppo_compat in [OppoCompat::Off, OppoCompat::On] {
            for (label, exif_orientation, chain, bright) in &cases {
                let (label, exif_orientation, bright) = (*label, *exif_orientation, *bright);
                let source = transform_source(exif_orientation, chain);
                let (prepared, yuv) = prepare_lhdr_tiles(
                    &source,
                    &mask.pixels,
                    PHOTO_WIDTH as u32,
                    PHOTO_HEIGHT as u32,
                    &lhdr_meta(),
                    LHDR_EDR,
                    oppo_compat,
                    tail_for(oppo_compat),
                )
                .expect("prepare LHDR tiles");
                let software = write_lhdr_fixture(&source, &mask.pixels, label, oppo_compat);
                let meta = isobmff::parse_source_meta(&software).expect("parse software output");
                let gain = gain_grid_id(&meta);
                let label = format!("{label}/{oppo_compat:?}");

                // What a reader shows for each image: stored pixels plus the
                // transform chain written for that item.
                let primary_display = mask.present(&transform_chain(&meta, meta.primary_id));
                let gain_stored = packed_gain_luma(
                    &yuv,
                    prepared.gain_width as usize,
                    prepared.gain_height as usize,
                );
                let gain_display = gain_stored.present(&transform_chain(&meta, gain));
                assert_eq!(
                    (gain_display.width, gain_display.height),
                    (primary_display.width, primary_display.height),
                    "{label}: displayed sizes"
                );
                assert_eq!(
                    primary_display.brightest(),
                    bright,
                    "{label}: primary highlight"
                );
                assert_eq!(
                    gain_display.brightest(),
                    bright,
                    "{label}: gain-map highlight"
                );
                // The HDR picture a reader rebuilds from the two layers is
                // brightest where the picture is.
                assert_eq!(
                    hdr_highlight(&primary_display, &gain_display),
                    bright,
                    "{label}: HDR highlight"
                );
                // The same gain map under any other chain of this test does not
                // line up with the primary, so the check tells them apart.
                for other in &written_chains {
                    if other.as_slice() == transform_chain(&meta, gain).as_slice() {
                        continue;
                    }
                    let misplaced = gain_stored.present(other);
                    if (misplaced.width, misplaced.height)
                        == (primary_display.width, primary_display.height)
                    {
                        assert_ne!(
                            hdr_highlight(&primary_display, &misplaced),
                            bright,
                            "{label}: a gain map transformed by {other:?} must not line up"
                        );
                    }
                }
                let width = primary_display.width;
                let height = primary_display.height;
                for (x, y) in [
                    (48, 48),
                    (width - 48, 48),
                    (48, height - 48),
                    (width - 48, height - 48),
                ] {
                    let expected = SHADES[nearest(primary_display.get(x, y), &SHADES)];
                    let actual = SHADES[nearest(gain_display.get(x, y), &gain_of)];
                    assert_eq!(actual, expected, "{label}: display corner ({x}, {y})");
                }

                // The platform-encoding path hands the same pixels and the same
                // transform chain to the shared assembler.
                if label == "rotate_then_mirror" && oppo_compat == OppoCompat::Off {
                    std::env::set_var("XDREMUX_GM_420", "1");
                    let streams: Vec<Vec<u8>> = (0..prepared.cols * prepared.rows)
                        .map(|tile| {
                            const TILE_BYTES: usize = 512 * 512 * 3 / 2;
                            let luma = &yuv[tile as usize * TILE_BYTES
                                ..tile as usize * TILE_BYTES + 512 * 512];
                            crate::hevc::encode_hevc_tile_gray(luma, 512, 512)
                                .expect("encode prepared tile")
                        })
                        .collect();
                    std::env::remove_var("XDREMUX_GM_420");
                    let streams: Vec<&[u8]> =
                        streams.iter().map(|stream| stream.as_slice()).collect();
                    let tmp = unique_temp(&label);
                    assemble_prepared_tiles(&prepared, &streams, tmp.to_str().unwrap())
                        .expect("assemble the platform-encoded tiles");
                    let split = std::fs::read(&tmp).expect("read split output");
                    let _ = std::fs::remove_file(&tmp);
                    let split_meta =
                        isobmff::parse_source_meta(&split).expect("parse split output");
                    let (split_tmap, split_gain) =
                        isobmff::primary_tone_map(&split_meta).expect("gain-map graph");
                    assert_eq!(
                        transform_chain(&split_meta, split_meta.primary_id),
                        transform_chain(&meta, meta.primary_id),
                        "primary chain is the same in both paths"
                    );
                    assert_eq!(transform_chain(&split_meta, split_gain), chain.as_slice());
                    assert_eq!(transform_chain(&split_meta, split_tmap), chain.as_slice());
                }
            }
        }
    }

    #[test]
    fn exif_only_mirrors_are_stated_in_the_container_for_both_images() {
        let mask = photo();
        // (EXIF orientation, the chain that means the same to a reader).
        let cases: [(u16, Vec<(Transform, bool)>); 4] = [
            (
                2,
                vec![(Transform(IMIR, 1), true), (Transform(IROT, 0), true)],
            ),
            (
                4,
                vec![(Transform(IMIR, 0), true), (Transform(IROT, 0), true)],
            ),
            (
                5,
                vec![(Transform(IMIR, 1), true), (Transform(IROT, 1), true)],
            ),
            (
                7,
                vec![(Transform(IMIR, 1), true), (Transform(IROT, 3), true)],
            ),
        ];
        for oppo_compat in [OppoCompat::Off, OppoCompat::On] {
            for (value, same) in &cases {
                let source = transform_source(Some(*value), &[]);
                let (prepared, yuv) = prepare_lhdr_tiles(
                    &source,
                    &mask.pixels,
                    PHOTO_WIDTH as u32,
                    PHOTO_HEIGHT as u32,
                    &lhdr_meta(),
                    LHDR_EDR,
                    oppo_compat,
                    tail_for(oppo_compat),
                )
                .expect("prepare LHDR tiles");
                let software =
                    write_lhdr_fixture(&source, &mask.pixels, "exif_mirror", oppo_compat);
                let meta = isobmff::parse_source_meta(&software).expect("parse software output");
                let (tmap, gain) = isobmff::primary_tone_map(&meta).expect("gain-map graph");
                let label = format!("EXIF {value}/{oppo_compat:?}");
                // The primary and the gain map each say in the container what
                // the original said only in its Exif tag.
                assert_eq!(
                    transform_chain(&meta, meta.primary_id),
                    *same,
                    "{label}: primary"
                );
                assert_eq!(transform_chain(&meta, gain), *same, "{label}: gain grid");
                assert_eq!(transform_chain(&meta, tmap), *same, "{label}: tmap");
                let shown = mask.present(same);
                let primary_display = mask.present(&transform_chain(&meta, meta.primary_id));
                let gain_display = packed_gain_luma(
                    &yuv,
                    prepared.gain_width as usize,
                    prepared.gain_height as usize,
                )
                .present(&transform_chain(&meta, gain));
                assert_eq!(
                    primary_display.brightest(),
                    shown.brightest(),
                    "{label}: primary highlight"
                );
                assert_eq!(
                    gain_display.brightest(),
                    shown.brightest(),
                    "{label}: gain-map highlight"
                );
                assert_eq!(
                    hdr_highlight(&primary_display, &gain_display),
                    shown.brightest(),
                    "{label}: HDR highlight"
                );
                let (width, height) = (primary_display.width, primary_display.height);
                for (x, y) in [
                    (48, 48),
                    (width - 48, 48),
                    (48, height - 48),
                    (width - 48, height - 48),
                ] {
                    assert_eq!(
                        SHADES[nearest(primary_display.get(x, y), &SHADES)],
                        SHADES[nearest(shown.get(x, y), &SHADES)],
                        "{label}: primary corner ({x}, {y})"
                    );
                }
                assert!(
                    crate::verify_iso_gain_map(&software),
                    "{label}: the output stays a valid gain-map file"
                );
            }
        }
    }

    #[test]
    fn uhdr_gain_pixels_move_only_into_an_already_oriented_frame() {
        let picture = photo();
        let gainmap_jpeg = encode_block_constant_jpeg(&picture);
        let (rgb, width, height) =
            crate::jpeg_decode::decode_jpeg_to_rgb(&gainmap_jpeg).expect("decode fixture JPEG");
        assert_eq!(
            (width as usize, height as usize),
            (PHOTO_WIDTH, PHOTO_HEIGHT)
        );
        assert!(
            rgb.chunks_exact(3)
                .zip(&picture.pixels)
                .all(|(pixel, value)| pixel[0] == *value
                    && pixel[1] == *value
                    && pixel[2] == *value),
            "the fixture JPEG reproduces the picture"
        );

        // (label, EXIF orientation, primary chain, pixels moved by the writer,
        // display position of the highlight, displayed size)
        let clockwise = picture.present(&[(Transform(IROT, 3), true)]);
        assert_eq!(clockwise.brightest(), (176, 400));
        assert_eq!(
            (clockwise.width, clockwise.height),
            (PHOTO_HEIGHT, PHOTO_WIDTH)
        );
        let cases: [(&str, Option<u16>, Vec<(Transform, bool)>); 4] = [
            ("exif_only", Some(6), vec![]),
            (
                "stored_with_mirror",
                None,
                vec![(Transform(IROT, 1), true), (Transform(IMIR, 0), true)],
            ),
            ("oriented", Some(6), vec![(Transform(IROT, 0), true)]),
            (
                "oriented_with_mirror",
                Some(6),
                vec![(Transform(IROT, 0), true), (Transform(IMIR, 0), true)],
            ),
        ];
        for (label, exif_orientation, chain) in cases {
            let source = transform_source(exif_orientation, &chain);
            let mut meta_floats = crate::uhdr_jpeg::neutral_meta_floats();
            meta_floats[4..7].fill(4.0);
            meta_floats[17..19].fill(4.0);
            let (prepared, yuv) = prepare_uhdr_tiles_with_color_space(
                &source,
                &gainmap_jpeg,
                &meta_floats,
                true,
                OppoCompat::Off,
                tail_for(OppoCompat::Off),
            )
            .expect("prepare UHDR tiles");
            let software = write_uhdr_fixture(&source, &gainmap_jpeg, label);
            let meta = isobmff::parse_source_meta(&software).expect("parse output");
            let gain = gain_grid_id(&meta);
            let (tmap, _) = isobmff::primary_tone_map(&meta).expect("gain-map graph");

            let stored = packed_gain_luma(
                &yuv,
                prepared.gain_width as usize,
                prepared.gain_height as usize,
            );
            let expected_stored = if prepared.gain_pixels_oriented {
                &clockwise
            } else {
                &picture
            };
            assert_eq!(
                (stored.width, stored.height),
                (expected_stored.width, expected_stored.height),
                "{label}: stored gain-map size"
            );
            assert_eq!(
                stored.brightest(),
                expected_stored.brightest(),
                "{label}: stored pixels"
            );
            for (x, y) in [
                (48usize, 48usize),
                (stored.width - 48, 48),
                (48, stored.height - 48),
                (stored.width - 48, stored.height - 48),
            ] {
                assert_eq!(
                    SHADES[nearest(stored.get(x, y), &SHADES)],
                    SHADES[nearest(expected_stored.get(x, y), &SHADES)],
                    "{label}: stored corner ({x}, {y})"
                );
            }

            // What a reader displays must equal the primary's presentation:
            // the stored primary with its own chain, except for the
            // presentation-oriented tiles of a synthesized container.
            let displayed = stored.present(&transform_chain(&meta, gain));
            let expected_display = if prepared.gain_pixels_oriented {
                &clockwise
            } else {
                &picture.present(&transform_chain(&meta, meta.primary_id))
            };
            assert_eq!(
                displayed.brightest(),
                expected_display.brightest(),
                "{label}: display highlight"
            );
            // The HDR picture rebuilt from the two layers is brightest
            // where the primary is.
            assert_eq!(
                hdr_highlight(expected_display, &displayed),
                expected_display.brightest(),
                "{label}: HDR highlight"
            );
            assert_eq!(
                (displayed.width, displayed.height),
                (expected_display.width, expected_display.height),
                "{label}: displayed size"
            );
            // The tmap shares the gain map's chain, and the chain is not
            // repeated: pixels already in the presentation frame get an
            // identity transform.
            assert_eq!(
                transform_chain(&meta, tmap),
                transform_chain(&meta, gain),
                "{label}"
            );
            if prepared.gain_pixels_oriented {
                assert_eq!(
                    transform_chain(&meta, gain),
                    vec![(Transform(IROT, 0), true)],
                    "{label}: no second transform"
                );
            }
        }
    }
}
