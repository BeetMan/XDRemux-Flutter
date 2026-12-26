//! Admission of a standard ISO 21496-1 dual-layer HDR HEIC (plan 0.4.9 §2).
//!
//! Such a file carries its tone map (`tmap`) and gain map in the container
//! itself, so nothing has to be decoded to keep its HDR: a request that does
//! not change its content re-exports it as it is, and a Photographic Styles
//! request adds its layers around the untouched HDR graph. The decision is
//! made here once, from the primary image's references and the payloads that
//! are really in the file, and shared by the public conversion entry and
//! `plan_output`, so admission and execution cannot disagree.

use crate::exif::OppoCompat;
use crate::iso_validate;
use crate::isobmff::ParsedMeta;

#[derive(Debug)]
pub(crate) enum IsoSource {
    /// Not a standard ISO HDR HEIC: another container, or a vendor file that
    /// keeps its own path (OPPO ProXDR, Ultra HDR JPEG, Huawei HDR).
    Other,
    /// A standard ISO HDR HEIC whose tone map, gain map and primary image are
    /// all present and located.
    Hdr(ParsedMeta),
    /// Carries a `tmap` item, but its HDR graph or its payloads cannot be
    /// used. The string names what is wrong.
    Unusable(String),
}

/// What a request does with a standard ISO HDR HEIC.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum IsoAction {
    /// Add the Photographic Styles layers around the untouched HDR graph.
    AddStyles,
    /// Re-encode only the gain map as 3-channel 4:2:0 + 142B 3-channel `tmap`
    /// + OPPO Exif `UserComment` routing marker while keeping primary tiles
    /// byte-for-byte lossless.
    OppoCompat,
    /// Publish the file as it is.
    Export,
}

pub(crate) fn classify(source: &[u8]) -> IsoSource {
    if source.starts_with(&[0xFF, 0xD8]) {
        return IsoSource::Other;
    }
    let meta = match crate::isobmff::parse_source_meta(source) {
        Ok(meta) => meta,
        Err(_) => return IsoSource::Other,
    };
    if !meta.items.iter().any(|item| item.itype == "tmap") {
        return IsoSource::Other;
    }
    // Vendor containers keep their existing rules and priority: an OPPO
    // ProXDR HEIC is recognised by its tail and Huawei HDR by its report,
    // whatever else the file carries.
    if crate::container::extract_lhdr_from_bytes(source).is_ok()
        || crate::huawei_heic::inspect_bytes(source).is_huawei_hdr
    {
        return IsoSource::Other;
    }
    // A `tmap` item alone says nothing. The tone map, the gain map and the
    // primary image must be three different items, every grid must declare
    // exactly the tiles it lists, and every payload must be where `iloc` says
    // it is. The check is the one `xdremux_verify_output` runs on a written
    // file, so what is admitted is what would verify. Only the coding
    // declarations stay the file's own, since its bytes are kept as they are
    // (older clean outputs declared an RGB `pixi` over a monochrome
    // gain-map stream, see `iso_validate::validate_gain_map_graph`).
    match iso_validate::validate_gain_map_graph(source) {
        Ok(_) => IsoSource::Hdr(meta),
        Err(reason) => IsoSource::Unusable(reason),
    }
}

/// Why a Photographic Styles request would not change `source`: `None` when
/// it adds what is missing.
///
/// Styles already present are neither stacked again nor replaced. The one
/// request that still changes the file is Styles 3 on a file that carries
/// Styles 2 only.
pub(crate) fn styles_refusal(meta: &ParsedMeta, wants_styles3: bool) -> Option<&'static str> {
    let has_styles2 = crate::photographic_styles_item(meta).is_some();
    // Removing a texture layer may leave old auxC properties in ipco.
    // Only associations with existing items indicate an active matte.
    let has_styles3 =
        crate::has_texture_styles(meta) || crate::texture_styles::has_active_semantic_mattes(meta);
    if has_styles3 {
        return Some(if wants_styles3 {
            "source already carries Photographic Styles 3"
        } else {
            "source already carries Photographic Styles"
        });
    }
    if has_styles2 && !wants_styles3 {
        return Some("source already carries Photographic Styles");
    }
    None
}

/// What a request does with a standard ISO HDR HEIC.
///
/// `Err` names a request that cannot be served. The conversion entry and
/// `plan_output` both ask here, so a request one refuses the other refuses
/// too, with the same reason.
pub(crate) fn action(
    meta: &ParsedMeta,
    styles: bool,
    wants_styles3: bool,
    portrait: bool,
    oppo_compat: OppoCompat,
) -> Result<IsoAction, &'static str> {
    if portrait {
        return Err(
            "Apple Portrait layers cannot be added to a standard ISO HDR HEIC without decoding it, which would drop its gain map",
        );
    }
    if styles {
        if let Some(reason) = styles_refusal(meta, wants_styles3) {
            return Err(reason);
        }
        return Ok(IsoAction::AddStyles);
    }
    if oppo_compat != OppoCompat::Off {
        return Ok(IsoAction::OppoCompat);
    }
    Ok(IsoAction::Export)
}

/// Fast read-only check used by `plan_output` so an ISO HDR HEIC whose `tmap`
/// payload cannot be parsed or whose box layout cannot be remuxed is refused
/// with the same error at plan time and at conversion time.
pub(crate) fn oppo_compat_probe(
    source: &[u8],
    meta: &ParsedMeta,
    oppo_compat: OppoCompat,
) -> Result<(), String> {
    let top = crate::isobmff::parse_boxes(source, 0, source.len());
    let ftyp = top
        .iter()
        .find(|b| &b.btype == b"ftyp")
        .ok_or("ftyp missing")?;
    let _ = ftyp;
    let meta_box = top
        .iter()
        .find(|b| &b.btype == b"meta")
        .ok_or("meta missing")?;
    let mdat_box = top
        .iter()
        .find(|b| &b.btype == b"mdat")
        .ok_or("mdat missing")?;
    if meta_box.box_start + meta_box.size > mdat_box.box_start {
        return Err("source HEIC meta box must precede mdat for OPPO-compatible remux".into());
    }
    let (tmap_id, gain_id) =
        crate::isobmff::primary_tone_map_parts(&meta.items, &meta.refs, meta.primary_id)
            .ok_or("source HEIC has no primary tone-map graph")?;
    // The graph validator requires uniform tile coding. Check the same
    // sampling limit as decode_hvc1_item before scheduling the remux.
    let tile = crate::isobmff::gain_map_tiles(&meta.refs, gain_id)
        .first()
        .copied()
        .unwrap_or(gain_id);
    if let Some(chroma @ (2 | 3)) = crate::isobmff::item_property(meta, tile, "hvcC")
        .and_then(|p| crate::isobmff::hvcc_chroma_format_idc(&p.raw))
    {
        let sampling = if chroma == 3 { "4:4:4" } else { "4:2:2" };
        return Err(format!(
            "ISO to OPPO conversion cannot decode {sampling} gain maps"
        ));
    }
    let tmap_entry = meta
        .iloc_entries
        .iter()
        .find(|e| e.item_id == tmap_id)
        .ok_or("tmap item has no iloc entry")?;
    let idat = crate::isobmff::find_idat_box(source);
    let mut payload = Vec::new();
    for &(offset, length) in &tmap_entry.extents {
        let base = match tmap_entry.construction_method {
            0 => 0usize,
            1 => {
                idat.as_ref()
                    .ok_or("tmap item references missing idat")?
                    .data_start
            }
            other => {
                return Err(format!(
                    "tmap item has unsupported construction method {other}"
                ))
            }
        };
        let start = base
            .checked_add(usize::try_from(offset).map_err(|_| "tmap offset overflow")?)
            .ok_or("tmap offset overflow")?;
        let end = start
            .checked_add(usize::try_from(length).map_err(|_| "tmap length overflow")?)
            .ok_or("tmap extent overflow")?;
        let bytes = source.get(start..end).ok_or("tmap extent out of range")?;
        payload.extend_from_slice(bytes);
    }
    let iso_meta = crate::iso21496::parse_heif_tmap_payload(&payload)?;
    crate::iso21496::validate_iso_meta(&iso_meta)?;
    if !iso_meta.use_base_color_space {
        let has_tmap_colr = meta.ipma_entries.iter().any(|entry| {
            entry.item_id == tmap_id
                && entry.associations.iter().any(|(index, _)| {
                    meta.props
                        .iter()
                        .any(|property| property.index == *index && property.ptype == "colr")
                })
        });
        if !has_tmap_colr {
            return Err(
                "alternate gain-map colour space has no tmap colr association to preserve".into(),
            );
        }
    }
    if crate::exif::mode_requires_routing_exif(oppo_compat) {
        let entry = crate::exif::find_primary_exif_iloc_entry(
            &meta.items,
            &meta.iloc_entries,
            &meta.refs,
            meta.primary_id,
        )
        .ok_or("ISO to OPPO conversion needs a primary-associated Exif item")?;
        let payload = crate::iso_validate::read_item_payload(source, meta, entry.item_id)?;
        if payload.len() < 12 {
            return Err("primary Exif item is truncated".into());
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// An ISO HDR HEIC built by the writer, and its parsed tables.
    fn iso_source() -> (Vec<u8>, ParsedMeta) {
        use crate::isobmff_write::graph_fixture;
        let data = graph_fixture::write_graph_output(
            &[
                graph_fixture::image("hvc1", 64, false, Vec::new()),
                graph_fixture::image("hvc1", 48, true, Vec::new()),
                graph_fixture::exif(vec![1]),
            ],
            OppoCompat::Off,
        );
        let meta = crate::isobmff::parse_source_meta(&data).expect("parse output");
        (data, meta)
    }

    #[test]
    fn requests_that_keep_the_content_export_or_add_styles() {
        let (_, meta) = iso_source();
        assert_eq!(
            action(&meta, false, false, false, OppoCompat::Off),
            Ok(IsoAction::Export)
        );
        assert_eq!(
            action(&meta, true, false, false, OppoCompat::On),
            Ok(IsoAction::AddStyles)
        );
        for compat in [OppoCompat::Auto, OppoCompat::On, OppoCompat::IsoGraph] {
            assert_eq!(
                action(&meta, false, false, false, compat),
                Ok(IsoAction::OppoCompat)
            );
        }
        assert!(action(&meta, false, false, true, OppoCompat::Off).is_err());
        assert!(action(&meta, true, false, true, OppoCompat::Off).is_err());
    }

    /// `meta` with one more `uri` item whose name contains `text`: the form
    /// Apple's style metadata takes.
    fn with_uri_item(meta: &ParsedMeta, text: &[u8]) -> ParsedMeta {
        let mut meta = meta.clone();
        let mut item = meta.items[0].clone();
        item.item_id = 90 + meta.items.len() as u32;
        item.itype = "uri ".into();
        item.raw_infe = text.to_vec();
        meta.items.push(item);
        meta
    }

    #[test]
    fn a_file_that_carries_styles_is_not_given_them_again() {
        const STYLES_2: &[u8] = b"tag:apple.com,2023:photo:metadata:styles\0";
        const TEXTURE: &[u8] = b"tag:apple.com,2026:photo:metadata:texture_styles\0";
        let (_, plain_meta) = iso_source();
        let styles2 = with_uri_item(&plain_meta, STYLES_2);
        // Styles already in the file are neither stacked again nor replaced.
        assert_eq!(
            action(&styles2, true, false, false, OppoCompat::Off),
            Err("source already carries Photographic Styles")
        );
        // Styles 2 to 3 is the one request that still changes the file.
        assert_eq!(
            action(&styles2, true, true, false, OppoCompat::Off),
            Ok(IsoAction::AddStyles)
        );
        // A plain export keeps the Styles the file already has.
        assert_eq!(
            action(&styles2, false, false, false, OppoCompat::Off),
            Ok(IsoAction::Export)
        );
        // A texture item alone also blocks duplicate Styles 3 requests.
        let texture = with_uri_item(&styles2, TEXTURE);
        assert_eq!(
            action(&texture, true, false, false, OppoCompat::Off),
            Err("source already carries Photographic Styles")
        );
        assert_eq!(
            action(&texture, true, true, false, OppoCompat::Off),
            Err("source already carries Photographic Styles 3")
        );
    }

    #[test]
    fn only_referenced_matte_properties_block_styles_upgrade() {
        let (_, plain) = iso_source();
        let mut meta = with_uri_item(&plain, b"tag:apple.com,2023:photo:metadata:styles\0");
        let index = meta.props.len() as u32 + 1;
        meta.props.push(crate::isobmff::PropertyInfo {
            index,
            ptype: "auxC".into(),
            raw: crate::isobmff::make_box(
                b"auxC",
                b"\0\0\0\0tag:apple.com,2026:photo:aux:semanticnosematte\0",
            ),
        });
        assert_eq!(
            action(&meta, true, true, false, OppoCompat::Off),
            Ok(IsoAction::AddStyles)
        );
        let aux = meta
            .ipma_entries
            .iter_mut()
            .find(|e| {
                e.item_id != meta.primary_id && meta.items.iter().any(|i| i.item_id == e.item_id)
            })
            .unwrap();
        aux.associations.push((index, true));
        assert_eq!(
            action(&meta, true, true, false, OppoCompat::Off),
            Err("source already carries Photographic Styles 3")
        );
    }

    #[test]
    fn files_without_a_tone_map_are_not_iso_hdr_sources() {
        // JPEGs keep the Ultra HDR path, whatever they contain.
        assert!(matches!(
            classify(&[0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0]),
            IsoSource::Other
        ));
        // Not an ISO-BMFF file.
        assert!(matches!(classify(&[0u8; 4096]), IsoSource::Other));
        // An HEIC without a tone map item.
        let items = [crate::isobmff_write::graph_fixture::image(
            "hvc1",
            64,
            false,
            Vec::new(),
        )];
        let data = crate::isobmff_write::graph_fixture::make_graph_heic(&items);
        assert!(matches!(classify(&data), IsoSource::Other));
    }

    #[test]
    fn a_tone_map_item_without_a_usable_graph_is_reported_not_ignored() {
        use crate::isobmff_write::graph_fixture;
        // `tmap` without any reference to the primary image or a gain map.
        let items = [
            graph_fixture::image("hvc1", 64, false, Vec::new()),
            graph_fixture::image("tmap", 12, false, Vec::new()),
        ];
        let data = graph_fixture::make_graph_heic(&items);
        match classify(&data) {
            IsoSource::Unusable(reason) => {
                assert!(reason.contains("dimg"), "{reason}");
            }
            other => panic!("expected an unusable ISO source, got {other:?}"),
        }
    }

    #[test]
    fn a_complete_graph_with_its_payloads_is_admitted() {
        use crate::isobmff_write::graph_fixture;
        for compat in [OppoCompat::On, OppoCompat::Off] {
            let built = graph_fixture::write_graph_output(
                &[
                    graph_fixture::image("hvc1", 64, false, Vec::new()),
                    graph_fixture::image("hvc1", 48, true, Vec::new()),
                ],
                compat,
            );
            assert!(matches!(classify(&built), IsoSource::Hdr(_)), "{compat:?}");
            assert!(crate::verify_iso_gain_map(&built), "{compat:?}");
        }
    }

    #[test]
    fn vendor_hdr_files_keep_their_own_path() {
        // A Huawei HDR HEIC carries an ISO 21496-1 tone map as well, but it
        // is recognised by its brand and its private markers and keeps its
        // own rules and priority, whatever the admission below would do.
        use crate::isobmff_write::graph_fixture::{self, GraphItem};
        let mut data = graph_fixture::make_graph_heic(&[
            graph_fixture::image("grid", 8, false, vec![("dimg", vec![5])]),
            graph_fixture::image("grid", 8, false, vec![("dimg", vec![6])]),
            graph_fixture::image("tmap", 8, false, vec![("dimg", vec![1, 2])]),
            GraphItem {
                itype: "mime",
                name: "urn:com:huawei:photo:xtstyle",
                payload: vec![0u8; 8],
                assocs: Vec::new(),
                refs: Vec::new(),
            },
            graph_fixture::image("hvc1", 16, false, Vec::new()),
            graph_fixture::image("hvc1", 16, false, Vec::new()),
        ]);
        // The `tmap` brand the Huawei report keys on, in place of `mif1`.
        data[20..24].copy_from_slice(b"tmap");
        let report = crate::huawei_heic::inspect_bytes(&data);
        assert!(
            report.is_huawei_hdr,
            "not recognised as Huawei HDR: {}",
            report.to_json()
        );
        assert!(matches!(classify(&data), IsoSource::Other));
    }

    #[test]
    fn a_mono_gain_map_declared_as_rgb_is_still_admitted() {
        // Older Apple exports declared an RGB pixi over a monochrome
        // stream. Their gain graph remains valid for byte-preserving export.
        use crate::isobmff_write::graph_fixture;
        let mut built = graph_fixture::write_graph_output(
            &[
                graph_fixture::image("hvc1", 64, false, Vec::new()),
                graph_fixture::image("hvc1", 48, true, Vec::new()),
            ],
            OppoCompat::Off,
        );
        let meta = crate::isobmff::parse_source_meta(&built).expect("parse output");
        let (_, gain) = crate::isobmff::primary_tone_map(&meta).expect("gain-map graph");
        let tile = crate::isobmff::gain_map_tiles(&meta.refs, gain)[0];
        let hvcc = &crate::isobmff::item_property(&meta, tile, "hvcC")
            .unwrap()
            .raw;
        let offset = built
            .windows(hvcc.len())
            .position(|bytes| bytes == hvcc)
            .unwrap();
        built[offset + 24] &= !3; // historical chroma_format_idc = 0
        assert!(
            crate::iso_validate::validate_gain_map_structure(&built).is_err(),
            "the strict coding check refuses the monochrome carrier"
        );
        assert!(matches!(classify(&built), IsoSource::Hdr(_)));
    }
}
