//! Item-level HEIF/HEVC decoding for gain maps, Styles and JPEG export.
//!
//! Unlike the display-oriented high-level decoder, this path exposes the
//! coded item planes before container orientation is applied. That is required
//! for gain maps: ISO metadata applies to coded component values, and the
//! orientation of the gain plane must be chosen deliberately rather than as a
//! side effect of primary-image color conversion.

use crate::isobmff::{self, ParsedMeta};

/// One transformative item property in `ipma` application order.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ItemTransform {
    /// Counter-clockwise quarter turns declared by `irot`.
    Rotation(u8),
    /// Mirror axis declared by `imir` (0 exchanges top/bottom, 1 exchanges left/right).
    Mirror(u8),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Nclx {
    pub primaries: u16,
    pub transfer: u16,
    pub matrix: u16,
    pub full_range: bool,
}

impl Default for Nclx {
    fn default() -> Self {
        // heif-oxide's conservative fallback when neither colr nor the SPS VUI
        // carries a statement: limited-range BT.709.
        Self {
            primaries: 1,
            transfer: 1,
            matrix: 1,
            full_range: false,
        }
    }
}

#[derive(Debug, Clone)]
pub(crate) struct ColorFacts {
    pub nclx: Nclx,
    pub icc_profile: Option<Vec<u8>>,
}

#[derive(Debug)]
pub(crate) struct PlanarImage {
    width: u32,
    height: u32,
    chroma_format: u8,
    bit_depth_luma: u8,
    bit_depth_chroma: u8,
    /// H.273 4:2:0 chroma sample location (0 when unspecified).
    chroma_sample_loc_type: Option<u8>,
    y: Vec<u16>,
    u: Vec<u16>,
    v: Vec<u16>,
    color: ColorFacts,
}

#[derive(Debug)]
pub(crate) struct ComponentImage {
    pub width: u32,
    pub height: u32,
    /// 1 for interleaved grayscale, 3 for interleaved RGB.
    pub channels: u8,
    pub pixels: Vec<u8>,
    pub icc_profile: Option<Vec<u8>>,
    pub nclx: Nclx,
}

fn err(stage: &str, detail: impl Into<String>) -> String {
    format!("HEIF item decode {stage}: {}", detail.into())
}

fn property_payload<'a>(
    property: &'a isobmff::PropertyInfo,
    kind: &[u8; 4],
) -> Result<&'a [u8], String> {
    if property.raw.len() < 8 || &property.raw[4..8] != kind {
        return Err(format!(
            "invalid {} property box",
            String::from_utf8_lossy(kind)
        ));
    }
    Ok(&property.raw[8..])
}

fn properties_in_ipma_order<'a>(
    meta: &'a ParsedMeta,
    item_id: u32,
) -> Vec<(bool, &'a isobmff::PropertyInfo)> {
    let Some(entry) = meta
        .ipma_entries
        .iter()
        .find(|entry| entry.item_id == item_id)
    else {
        return Vec::new();
    };
    entry
        .associations
        .iter()
        .filter_map(|(index, essential)| {
            meta.props
                .iter()
                .find(|property| property.index == *index)
                .map(|property| (*essential, property))
        })
        .collect()
}

fn check_item_properties(meta: &ParsedMeta, item_id: u32) -> Result<(), String> {
    const KNOWN: &[&str] = &[
        "ispe", "hvcC", "colr", "pixi", "irot", "imir", "clap", "auxC", "pasp",
    ];
    for (essential, property) in properties_in_ipma_order(meta, item_id) {
        if property.ptype == "clap" {
            return Err(format!(
                "item {item_id} uses a clean-aperture crop, which static JPEG export does not support"
            ));
        }
        if essential && !KNOWN.contains(&property.ptype.as_str()) {
            return Err(format!(
                "item {item_id} has unsupported essential property {}",
                property.ptype
            ));
        }
    }
    Ok(())
}

fn imir_axis(imir: &[u8]) -> Result<u8, String> {
    if imir.len() < 9 || &imir[4..8] != b"imir" {
        return Err("invalid imir property".into());
    }
    Ok(imir[8] & 0x01)
}

pub(crate) fn item_transform_chain(
    meta: &ParsedMeta,
    item_id: u32,
) -> Result<Vec<ItemTransform>, String> {
    let mut chain = Vec::new();
    for (_, property) in properties_in_ipma_order(meta, item_id) {
        match property.ptype.as_str() {
            "irot" => chain.push(ItemTransform::Rotation(
                isobmff::irot_quarter_turns(&property.raw)?,
            )),
            "imir" => chain.push(ItemTransform::Mirror(
                imir_axis(&property.raw)?,
            )),
            "clap" => {
                return Err(format!(
                    "item {item_id} uses a clean-aperture crop, which static JPEG export does not support"
                ))
            }
            _ => {}
        }
    }
    Ok(chain)
}

type Matrix2 = [[i32; 2]; 2];

fn mat_mul(after: Matrix2, before: Matrix2) -> Matrix2 {
    let mut out = [[0; 2]; 2];
    for row in 0..2 {
        for column in 0..2 {
            out[row][column] =
                after[row][0] * before[0][column] + after[row][1] * before[1][column];
        }
    }
    out
}

fn orientation_matrix(orientation: crate::exif::ExifOrientation) -> Matrix2 {
    use crate::exif::ExifOrientation as O;
    match orientation {
        O::Normal => [[1, 0], [0, 1]],
        O::FlipHorizontal => [[-1, 0], [0, 1]],
        O::Rotate180 => [[-1, 0], [0, -1]],
        O::FlipVertical => [[1, 0], [0, -1]],
        O::Transpose => [[0, 1], [1, 0]],
        O::Rotate90Clockwise => [[0, -1], [1, 0]],
        O::Transverse => [[0, -1], [-1, 0]],
        O::Rotate90CounterClockwise => [[0, 1], [-1, 0]],
    }
}

fn item_transform_matrix(transform: ItemTransform) -> Result<Matrix2, String> {
    match transform {
        ItemTransform::Rotation(0) => Ok([[1, 0], [0, 1]]),
        ItemTransform::Rotation(1) => Ok([[0, 1], [-1, 0]]),
        ItemTransform::Rotation(2) => Ok([[-1, 0], [0, -1]]),
        ItemTransform::Rotation(3) => Ok([[0, -1], [1, 0]]),
        ItemTransform::Rotation(turns) => Err(format!("invalid irot quarter-turn count {turns}")),
        // ISO/IEC 23008-12:2022 `imir`: axis 0 exchanges the top and bottom
        // parts of the image; axis 1 exchanges the left and right parts.
        ItemTransform::Mirror(0) => Ok([[1, 0], [0, -1]]),
        ItemTransform::Mirror(1) => Ok([[-1, 0], [0, 1]]),
        ItemTransform::Mirror(axis) => Err(format!("invalid imir axis {axis}")),
    }
}

/// Collapse an ordered irot/imir chain into the equivalent EXIF orientation.
/// All transformative operations are orthogonal axis permutations, so the
/// translation terms are irrelevant for equivalence and the matrix determines
/// exactly one of the eight EXIF orientations.
pub(crate) fn transform_chain_orientation(
    chain: &[ItemTransform],
) -> Result<crate::exif::ExifOrientation, String> {
    let mut total = [[1, 0], [0, 1]];
    for transform in chain {
        total = mat_mul(item_transform_matrix(*transform)?, total);
    }
    use crate::exif::ExifOrientation as O;
    for orientation in [
        O::Normal,
        O::FlipHorizontal,
        O::Rotate180,
        O::FlipVertical,
        O::Transpose,
        O::Rotate90Clockwise,
        O::Transverse,
        O::Rotate90CounterClockwise,
    ] {
        if orientation_matrix(orientation) == total {
            return Ok(orientation);
        }
    }
    Err(format!(
        "transform chain matrix {total:?} is not a JPEG orientation"
    ))
}

pub(crate) fn colr_facts(meta: &ParsedMeta, item_id: u32) -> (Option<Nclx>, Option<Vec<u8>>) {
    let mut nclx = None;
    let mut icc = None;
    for (_, property) in properties_in_ipma_order(meta, item_id) {
        if property.ptype != "colr" {
            continue;
        }
        let Ok(payload) = property_payload(property, b"colr") else {
            continue;
        };
        if payload.len() < 4 {
            continue;
        }
        match &payload[..4] {
            b"nclx" if payload.len() >= 11 => {
                if nclx.is_none() {
                    nclx = Some(Nclx {
                        primaries: u16::from_be_bytes([payload[4], payload[5]]),
                        transfer: u16::from_be_bytes([payload[6], payload[7]]),
                        matrix: u16::from_be_bytes([payload[8], payload[9]]),
                        full_range: payload[10] & 0x80 != 0,
                    });
                }
            }
            b"prof" | b"rICC" => {
                if icc.is_none() && payload.len() > 4 {
                    icc = Some(payload[4..].to_vec());
                }
            }
            _ => {}
        }
    }
    (nclx, icc)
}

struct HvcConfig {
    nal_length_size: u8,
    parameter_sets: Vec<Vec<u8>>,
}

fn parse_hvcc(record: &[u8]) -> Result<HvcConfig, String> {
    if record.len() < 23 {
        return Err("hvcC record is truncated".into());
    }
    if record[0] != 1 {
        return Err(format!(
            "hvcC configurationVersion {} is unsupported",
            record[0]
        ));
    }
    let nal_length_size = (record[21] & 0x03) + 1;
    let array_count = usize::from(record[22]);
    let mut position = 23usize;
    let mut parameter_sets = Vec::new();
    for _ in 0..array_count {
        if position + 3 > record.len() {
            return Err("hvcC array header is truncated".into());
        }
        position += 1; // completeness/reserved/NAL type byte
        let count = usize::from(u16::from_be_bytes([record[position], record[position + 1]]));
        position += 2;
        for _ in 0..count {
            if position + 2 > record.len() {
                return Err("hvcC NAL length is truncated".into());
            }
            let length = usize::from(u16::from_be_bytes([record[position], record[position + 1]]));
            position += 2;
            let bytes = record
                .get(position..position + length)
                .ok_or("hvcC NAL extends past the property")?;
            parameter_sets.push(bytes.to_vec());
            position += length;
        }
    }
    Ok(HvcConfig {
        nal_length_size,
        parameter_sets,
    })
}

fn build_annex_b(config: &HvcConfig, payload: &[u8]) -> Result<Vec<u8>, String> {
    const START: [u8; 4] = [0, 0, 0, 1];
    let mut stream = Vec::with_capacity(payload.len() + config.parameter_sets.len() * 16);
    for parameter_set in &config.parameter_sets {
        stream.extend_from_slice(&START);
        stream.extend_from_slice(parameter_set);
    }
    let mut position = 0usize;
    let length_size = usize::from(config.nal_length_size);
    while position < payload.len() {
        if position + length_size > payload.len() {
            return Err("length-prefixed HEVC NAL header is truncated".into());
        }
        let mut length = 0usize;
        for byte in &payload[position..position + length_size] {
            length = (length << 8) | usize::from(*byte);
        }
        position += length_size;
        let nal = payload
            .get(position..position + length)
            .ok_or("length-prefixed HEVC NAL extends past the item payload")?;
        stream.extend_from_slice(&START);
        stream.extend_from_slice(nal);
        position += length;
    }
    Ok(stream)
}

fn u16_plane(data: rust_h265::PixelData) -> Vec<u16> {
    match data {
        rust_h265::PixelData::U8(values) => values.into_iter().map(u16::from).collect(),
        rust_h265::PixelData::U16(values) => values,
    }
}

struct CodedItem {
    image: PlanarImage,
    bitstream_color: Nclx,
    container_nclx: Option<Nclx>,
}

fn hvcc_property<'a>(meta: &'a ParsedMeta, item_id: u32) -> Result<&'a [u8], String> {
    properties_in_ipma_order(meta, item_id)
        .into_iter()
        .find_map(|(_, property)| {
            (property.ptype == "hvcC").then(|| property_payload(property, b"hvcC"))
        })
        .transpose()?
        .ok_or_else(|| format!("item {item_id} has no hvcC property"))
}

fn decode_hvc1_item(data: &[u8], meta: &ParsedMeta, item_id: u32) -> Result<CodedItem, String> {
    check_item_properties(meta, item_id).map_err(|e| err("properties", e))?;
    decode_tile(data, meta, item_id)
}

fn decode_tile(data: &[u8], meta: &ParsedMeta, item_id: u32) -> Result<CodedItem, String> {
    let hvcc_record = hvcc_property(meta, item_id).map_err(|e| err("hvcC", e))?;
    let config = parse_hvcc(hvcc_record).map_err(|e| err("hvcC", e))?;
    let payload = crate::iso_validate::read_item_payload(data, meta, item_id)
        .map_err(|e| err("payload", e))?;
    let annex_b = build_annex_b(&config, &payload).map_err(|e| err("framing", e))?;
    let nals = rust_h265::parse_annex_b(&annex_b);
    if nals.is_empty() {
        return Err(err("framing", "no HEVC NAL units"));
    }
    let sps = nals
        .iter()
        .find(|nal| nal.nal_unit_type == rust_h265::NalUnitType::Sps)
        .map(|nal| rust_h265::parse_sps(&nal.rbsp))
        .transpose()
        .map_err(|error| err("SPS", format!("{error:?}")))?
        .ok_or_else(|| err("SPS", "missing sequence parameter set"))?;
    if !matches!(sps.chroma_format_idc, 0 | 1 | 3) {
        return Err(err(
            "SPS",
            format!(
                "unsupported chroma_format_idc {} (expected monochrome, 4:2:0 or 4:4:4)",
                sps.chroma_format_idc
            ),
        ));
    }
    let (primaries, transfer, matrix) = sps.vui.colour_description.unwrap_or((2, 2, 2));
    let bitstream_color = Nclx {
        primaries: primaries.into(),
        transfer: transfer.into(),
        matrix: matrix.into(),
        full_range: sps.vui.video_full_range_flag.unwrap_or(false),
    };

    let mut decoder = rust_h265::Decoder::new();
    let mut frame = None;
    for nal in &nals {
        match decoder.decode_nal(nal) {
            Ok(Some(decoded)) => {
                frame = Some(decoded);
                break;
            }
            Ok(None) => {}
            Err(error) => return Err(err("HEVC", format!("item {item_id}: {error:?}"))),
        }
    }
    let frame = frame
        .or_else(|| decoder.flush())
        .ok_or_else(|| err("HEVC", format!("item {item_id} produced no frame")))?;
    let width = frame.width;
    let height = frame.height;
    let pixels = usize::try_from(width)
        .ok()
        .and_then(|w| usize::try_from(height).ok().map(|h| w * h))
        .ok_or_else(|| err("geometry", "frame dimensions overflow usize"))?;
    let y = u16_plane(frame.y);
    if y.len() != pixels {
        return Err(err(
            "geometry",
            format!("decoded luma has {} samples for {width}x{height}", y.len()),
        ));
    }
    let monochrome = sps.chroma_format_idc == 0;
    let (u, v) = if monochrome {
        (Vec::new(), Vec::new())
    } else {
        let step = if sps.chroma_format_idc == 3 { 1 } else { 2 };
        let cw = (width as usize).div_ceil(step);
        let ch = (height as usize).div_ceil(step);
        let expected = cw * ch;
        let u = u16_plane(frame.u);
        let v = u16_plane(frame.v);
        if u.len() != expected || v.len() != expected {
            return Err(err(
                "geometry",
                format!(
                    "decoded chroma has {}/{} samples for {cw}x{ch}",
                    u.len(),
                    v.len()
                ),
            ));
        }
        (u, v)
    };
    let (container_nclx, icc) = colr_facts(meta, item_id);
    let resolved_nclx = resolve_nclx(container_nclx, Some(bitstream_color));
    Ok(CodedItem {
        image: PlanarImage {
            width,
            height,
            chroma_format: sps.chroma_format_idc as u8,
            bit_depth_luma: sps.bit_depth_luma,
            bit_depth_chroma: sps.bit_depth_chroma,
            chroma_sample_loc_type: sps.vui.chroma_sample_loc_type,
            y,
            u,
            v,
            color: ColorFacts {
                nclx: resolved_nclx,
                icc_profile: icc,
            },
        },
        bitstream_color,
        container_nclx,
    })
}

fn grid_tile_ids(meta: &ParsedMeta, grid_id: u32) -> Result<Vec<u32>, String> {
    meta.refs
        .iter()
        .find(|reference| reference.rtype == "dimg" && reference.from == grid_id)
        .map(|reference| reference.to.clone())
        .ok_or_else(|| format!("grid item {grid_id} has no dimg tile list"))
}

fn copy_plane(
    dst: &mut [u16],
    dst_width: usize,
    src: &[u16],
    src_width: usize,
    origin_x: usize,
    origin_y: usize,
    copy_width: usize,
    copy_height: usize,
) {
    for row in 0..copy_height {
        let dst_start = (origin_y + row) * dst_width + origin_x;
        let src_start = row * src_width;
        dst[dst_start..dst_start + copy_width]
            .copy_from_slice(&src[src_start..src_start + copy_width]);
    }
}

pub(crate) fn decode_item_planar(
    data: &[u8],
    meta: &ParsedMeta,
    item_id: u32,
) -> Result<PlanarImage, String> {
    check_item_properties(meta, item_id).map_err(|e| err("properties", e))?;
    let item = meta
        .items
        .iter()
        .find(|item| item.item_id == item_id)
        .ok_or_else(|| err("locate", format!("item {item_id} is missing from iinf")))?;
    match item.itype.as_str() {
        "hvc1" | "hev1" => {
            let mut tile = decode_hvc1_item(data, meta, item_id)?;
            if tile.image.chroma_format == 3
                && isobmff::primary_tone_map(meta).is_some_and(|(_, gain)| gain == item_id)
            {
                tile.image.color.nclx =
                    resolve_gain_444_color(None, tile.container_nclx, tile.bitstream_color);
            }
            Ok(tile.image)
        }
        "grid" => {
            let payload = crate::iso_validate::read_item_payload(data, meta, item_id)
                .map_err(|e| err("grid payload", e))?;
            let (rows, columns, out_w, out_h) = crate::iso_validate::parse_grid_payload(&payload)
                .map_err(|e| err("grid payload", e))?;
            let tile_ids = grid_tile_ids(meta, item_id).map_err(|e| err("grid refs", e))?;
            if tile_ids.len() as u32 != rows * columns {
                return Err(err(
                    "grid refs",
                    format!(
                        "grid declares {rows}x{columns} tiles but dimg lists {}",
                        tile_ids.len()
                    ),
                ));
            }
            if tile_ids.is_empty() {
                return Err(err("grid refs", "grid has no tiles"));
            }

            let mut tiles = Vec::with_capacity(tile_ids.len());
            for tile_id in &tile_ids {
                let decoded = decode_hvc1_item(data, meta, *tile_id)
                    .map_err(|e| format!("grid tile {tile_id}: {e}"))?;
                tiles.push(decoded);
            }
            let first = &tiles[0].image;
            for (tile_id, tile) in tile_ids.iter().zip(&tiles) {
                let image = &tile.image;
                if image.width != first.width
                    || image.height != first.height
                    || image.chroma_format != first.chroma_format
                    || image.bit_depth_luma != first.bit_depth_luma
                    || image.bit_depth_chroma != first.bit_depth_chroma
                    || image.chroma_sample_loc_type != first.chroma_sample_loc_type
                    || tile.bitstream_color != tiles[0].bitstream_color
                    || tile.container_nclx != tiles[0].container_nclx
                {
                    return Err(err(
                        "grid stitch",
                        format!(
                            "tile {tile_id} geometry, depth, or color differs from the first tile"
                        ),
                    ));
                }
            }
            if first.chroma_format == 1 && (first.width % 2 != 0 || first.height % 2 != 0) {
                return Err(err(
                    "grid stitch",
                    "odd-sized 4:2:0 grid tiles do not have aligned chroma phases",
                ));
            }

            let out_width = out_w as usize;
            let out_height = out_h as usize;
            let pixel_count = out_width
                .checked_mul(out_height)
                .ok_or_else(|| err("grid stitch", "output dimensions overflow usize"))?;
            let step = if first.chroma_format == 3 { 1 } else { 2 };
            let monochrome = first.chroma_format == 0;
            let mut y = vec![0u16; pixel_count];
            let chroma_count = if monochrome {
                0
            } else {
                out_width.div_ceil(step) * out_height.div_ceil(step)
            };
            let mut u = if monochrome {
                Vec::new()
            } else {
                vec![0u16; chroma_count]
            };
            let mut v = if monochrome {
                Vec::new()
            } else {
                vec![0u16; chroma_count]
            };

            let tile_w = first.width as usize;
            let tile_h = first.height as usize;
            for (index, tile) in tiles.iter().enumerate() {
                let column = index % columns as usize;
                let row = index / columns as usize;
                let origin_x = column * tile_w;
                let origin_y = row * tile_h;
                let copy_width = tile_w.min(out_width.saturating_sub(origin_x));
                let copy_height = tile_h.min(out_height.saturating_sub(origin_y));
                if copy_width == 0 || copy_height == 0 {
                    return Err(err("grid stitch", "tile lies outside the declared grid"));
                }
                copy_plane(
                    &mut y,
                    out_width,
                    &tile.image.y,
                    tile_w,
                    origin_x,
                    origin_y,
                    copy_width,
                    copy_height,
                );
                if !monochrome {
                    let tile_cw = tile_w.div_ceil(step);
                    let tile_ch = tile_h.div_ceil(step);
                    let out_cw = out_width.div_ceil(step);
                    let c_origin_x = origin_x / step;
                    let c_origin_y = origin_y / step;
                    let c_copy_width = copy_width.div_ceil(step).min(tile_cw);
                    let c_copy_height = copy_height.div_ceil(step).min(tile_ch);
                    copy_plane(
                        &mut u,
                        out_cw,
                        &tile.image.u,
                        tile_cw,
                        c_origin_x,
                        c_origin_y,
                        c_copy_width,
                        c_copy_height,
                    );
                    copy_plane(
                        &mut v,
                        out_cw,
                        &tile.image.v,
                        tile_cw,
                        c_origin_x,
                        c_origin_y,
                        c_copy_width,
                        c_copy_height,
                    );
                }
            }

            let (grid_nclx, grid_icc) = colr_facts(meta, item_id);
            let tile_color = &first.color;
            let nclx = if first.chroma_format == 3
                && isobmff::primary_tone_map(meta).is_some_and(|(_, gain)| gain == item_id)
            {
                resolve_gain_444_color(grid_nclx, tiles[0].container_nclx, tiles[0].bitstream_color)
            } else {
                resolve_nclx(grid_nclx, Some(tile_color.nclx))
            };
            Ok(PlanarImage {
                width: out_w,
                height: out_h,
                chroma_format: first.chroma_format,
                bit_depth_luma: first.bit_depth_luma,
                bit_depth_chroma: first.bit_depth_chroma,
                chroma_sample_loc_type: first.chroma_sample_loc_type,
                y,
                u,
                v,
                color: ColorFacts {
                    nclx,
                    icc_profile: grid_icc.or_else(|| tile_color.icc_profile.clone()),
                },
            })
        }
        other => Err(err(
            "locate",
            format!("item {item_id} has unsupported type {other}"),
        )),
    }
}

fn resolve_nclx(container: Option<Nclx>, bitstream: Option<Nclx>) -> Nclx {
    let mut resolved = Nclx::default();
    if let Some(bitstream) = bitstream {
        if bitstream.matrix != 2 {
            resolved.matrix = bitstream.matrix;
        }
        if bitstream.primaries != 2 {
            resolved.primaries = bitstream.primaries;
        }
        if bitstream.transfer != 2 {
            resolved.transfer = bitstream.transfer;
        }
        resolved.full_range = bitstream.full_range;
    }
    if let Some(container) = container {
        if container.matrix != 2 {
            resolved.matrix = container.matrix;
        }
        if container.primaries != 2 {
            resolved.primaries = container.primaries;
        }
        if container.transfer != 2 {
            resolved.transfer = container.transfer;
        }
        resolved.full_range = container.full_range;
    }
    resolved
}

fn validate_color_for_static_jpeg(color: &ColorFacts, monochrome: bool) -> Result<(), String> {
    if monochrome {
        return Ok(());
    }
    let nclx = color.nclx;
    if nclx.primaries == 9 || matches!(nclx.transfer, 16 | 18) {
        return Err("BT.2020/PQ/HLG source color is outside static SDR-base JPEG export".into());
    }
    if !matches!(nclx.matrix, 0 | 1 | 5 | 6 | 9) {
        return Err(format!(
            "unsupported YCbCr matrix coefficient {} in source",
            nclx.matrix
        ));
    }
    if color.icc_profile.is_none()
        && (!matches!(nclx.primaries, 1 | 2) || !matches!(nclx.transfer, 1 | 2 | 13 | 14 | 15))
    {
        return Err(format!(
            "non-sRGB source color (primaries {}, transfer {}) has no ICC profile to preserve",
            nclx.primaries, nclx.transfer
        ));
    }
    Ok(())
}

fn clip_u8(value: f32) -> u8 {
    (value * 255.0).round().clamp(0.0, 255.0) as u8
}

fn full_code(value: f32, bit_depth: u8) -> f32 {
    let max = ((1u32 << bit_depth) - 1) as f32;
    value / max
}

fn limited_luma(value: f32, bit_depth: u8) -> f32 {
    let scale = (1u32 << (bit_depth - 8)) as f32;
    (value - 16.0 * scale) / (219.0 * scale)
}

fn limited_chroma(value: f32, bit_depth: u8) -> f32 {
    let scale = (1u32 << (bit_depth - 8)) as f32;
    (value - 128.0 * scale) / (224.0 * scale)
}

fn component_value(value: f32, bit_depth: u8, full_range: bool, chroma: bool) -> f32 {
    if full_range {
        if chroma {
            let max = ((1u32 << bit_depth) - 1) as f32;
            let center = (1u32 << (bit_depth - 1)) as f32;
            (value - center) / max
        } else {
            full_code(value, bit_depth)
        }
    } else if chroma {
        limited_chroma(value, bit_depth)
    } else {
        limited_luma(value, bit_depth)
    }
}

fn chroma_sample_offsets(location: u8) -> Result<(f32, f32), String> {
    // H.273 4:2:0 sample locations in luma-sample coordinates. Horizontal
    // offsets are 0 for left co-siting and 0.5 for centered sampling; vertical
    // offsets are 0, 0.5 or 1 for top/center/bottom within the 2x2 cell.
    match location {
        0 => Ok((0.0, 0.5)), // left
        1 => Ok((0.5, 0.5)), // center
        2 => Ok((0.0, 0.0)), // top-left
        3 => Ok((0.5, 0.0)), // top
        4 => Ok((0.0, 1.0)), // bottom-left
        5 => Ok((0.5, 1.0)), // bottom
        other => Err(format!(
            "unsupported 4:2:0 chroma sample location type {other}"
        )),
    }
}

fn bilinear_chroma_sample(
    plane: &[u16],
    chroma_width: usize,
    chroma_height: usize,
    x: usize,
    y: usize,
    offset_x: f32,
    offset_y: f32,
) -> f32 {
    let cx = ((x as f32 - offset_x) / 2.0).clamp(0.0, chroma_width.saturating_sub(1) as f32);
    let cy = ((y as f32 - offset_y) / 2.0).clamp(0.0, chroma_height.saturating_sub(1) as f32);
    let cx0 = cx.floor() as usize;
    let cy0 = cy.floor() as usize;
    let cx1 = (cx0 + 1).min(chroma_width.saturating_sub(1));
    let cy1 = (cy0 + 1).min(chroma_height.saturating_sub(1));
    let fx = cx - cx0 as f32;
    let fy = cy - cy0 as f32;
    let s00 = f32::from(plane[cy0 * chroma_width + cx0]);
    let s01 = f32::from(plane[cy0 * chroma_width + cx1]);
    let s10 = f32::from(plane[cy1 * chroma_width + cx0]);
    let s11 = f32::from(plane[cy1 * chroma_width + cx1]);
    s00 * (1.0 - fx) * (1.0 - fy) + s01 * fx * (1.0 - fy) + s10 * (1.0 - fx) * fy + s11 * fx * fy
}

fn matrix_weights(matrix: u16) -> Result<(f32, f32), String> {
    match matrix {
        1 => Ok((0.2126, 0.0722)),
        5 | 6 => Ok((0.299, 0.114)),
        9 => Ok((0.2627, 0.0593)),
        other => Err(format!("unsupported YCbCr matrix coefficient {other}")),
    }
}

fn ycbcr_to_rgb((kr, kb): (f32, f32), y: f32, cb: f32, cr: f32) -> [f32; 3] {
    let red = y + 2.0 * (1.0 - kr) * cr;
    let blue = y + 2.0 * (1.0 - kb) * cb;
    let green = (y - kr * red - kb * blue) / (1.0 - kr - kb);
    [red, green, blue]
}

pub(crate) struct GainTile {
    pub samples: Vec<u16>,
    pub width: u32,
    pub height: u32,
    pub bit_depth: u8,
}

/// Luma and 4:4:4 need no interpolation across tile boundaries.
pub(crate) fn decode_gain_tile(
    data: &[u8],
    meta: &ParsedMeta,
    gain_id: u32,
    tile_id: u32,
    rgb: bool,
) -> Result<GainTile, String> {
    let tile = decode_tile(data, meta, tile_id)?;
    let mut image = tile.image;
    let bit_depth = image.bit_depth_luma;
    let samples = if rgb {
        if image.chroma_format != 3 {
            return Err("expected 4:4:4 gain samples".into());
        }
        let grid = (gain_id != tile_id)
            .then(|| colr_facts(meta, gain_id).0)
            .flatten();
        image.color.nclx = resolve_gain_444_color(grid, tile.container_nclx, tile.bitstream_color);
        let max = ((1u32 << bit_depth) - 1) as f32;
        planar_rgb(&image, |value| (value * max).round().clamp(0.0, max) as u16)?
    } else {
        image.y
    };
    Ok(GainTile {
        samples,
        width: image.width,
        height: image.height,
        bit_depth,
    })
}

fn resolve_gain_444_color(grid: Option<Nclx>, tile: Option<Nclx>, vui: Nclx) -> Nclx {
    let mut color = resolve_nclx(grid, Some(resolve_nclx(tile, Some(vui))));
    // Older Apple exports stamped 2/2/6 on the gain grid and tiles, but
    // encoded full-range BT.709 and signalled that matrix in the SPS.
    let legacy = Nclx {
        primaries: 2,
        transfer: 2,
        matrix: 6,
        full_range: true,
    };
    if vui.matrix == 1
        && vui.full_range
        && grid.or(tile) == Some(legacy)
        && tile.is_none_or(|tag| tag == legacy)
    {
        color.matrix = vui.matrix;
    }
    color
}

fn planar_rgb<T>(image: &PlanarImage, encode: impl Fn(f32) -> T) -> Result<Vec<T>, String> {
    let width = image.width as usize;
    let height = image.height as usize;
    let matrix = image.color.nclx.matrix;
    let full_range = image.color.nclx.full_range;
    let mut pixels = Vec::with_capacity(width * height * 3);
    if matrix == 0 {
        // Matrix coefficient 0 is planar GBR-order RGB in H.273/HEIF usage.
        for index in 0..width * height {
            // HEVC matrix_coefficients=0 carries RGB in the G/B/R plane
            // positions (Y=G, Cb=B, Cr=R); output byte order is R/G/B.
            for plane in [&image.v, &image.y, &image.u] {
                let sample = plane
                    .get(index)
                    .copied()
                    .ok_or("RGB planar sample missing")?;
                pixels.push(encode(component_value(
                    f32::from(sample),
                    image.bit_depth_luma,
                    full_range,
                    false,
                )));
            }
        }
    } else if image.chroma_format == 3 {
        let weights = matrix_weights(matrix)?;
        for ((&y, &u), &v) in image.y.iter().zip(&image.u).zip(&image.v) {
            let yy = component_value(f32::from(y), image.bit_depth_luma, full_range, false);
            let cb = component_value(f32::from(u), image.bit_depth_chroma, full_range, true);
            let cr = component_value(f32::from(v), image.bit_depth_chroma, full_range, true);
            pixels.extend(ycbcr_to_rgb(weights, yy, cb, cr).map(&encode));
        }
    } else {
        let weights = matrix_weights(matrix)?;
        let chroma_width = width.div_ceil(2);
        let chroma_height = height.div_ceil(2);
        let (chroma_offset_x, chroma_offset_y) =
            chroma_sample_offsets(image.chroma_sample_loc_type.unwrap_or(0))?;
        for y_pos in 0..height {
            for x_pos in 0..width {
                let luma_index = y_pos * width + x_pos;
                let yy = component_value(
                    f32::from(image.y[luma_index]),
                    image.bit_depth_luma,
                    full_range,
                    false,
                );
                let cb_code = bilinear_chroma_sample(
                    &image.u,
                    chroma_width,
                    chroma_height,
                    x_pos,
                    y_pos,
                    chroma_offset_x,
                    chroma_offset_y,
                );
                let cr_code = bilinear_chroma_sample(
                    &image.v,
                    chroma_width,
                    chroma_height,
                    x_pos,
                    y_pos,
                    chroma_offset_x,
                    chroma_offset_y,
                );
                let cb = component_value(cb_code, image.bit_depth_chroma, full_range, true);
                let cr = component_value(cr_code, image.bit_depth_chroma, full_range, true);
                pixels.extend(ycbcr_to_rgb(weights, yy, cb, cr).map(&encode));
            }
        }
    }
    Ok(pixels)
}

/// Decode the HEIC Styles thumbnail without reducing Main10 samples to RGB8.
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub(crate) fn decode_linear_thumbnail_rgb(
    data: &[u8],
    meta: &ParsedMeta,
    item_id: u32,
) -> Result<Vec<f32>, String> {
    let item = decode_hvc1_item(data, meta, item_id)?;
    let mut image = item.image;
    if image.chroma_format != 1 {
        return Err("expected a 4:2:0 linear thumbnail".into());
    }
    // Our Main10 thumbnails use limited BT.601 without an explicit matrix.
    // An item colr or SPS matrix takes precedence when present.
    if image.bit_depth_luma == 10
        && !image.color.nclx.full_range
        && item.container_nclx.is_none_or(|n| n.matrix == 2)
        && item.bitstream_color.matrix == 2
    {
        image.color.nclx.matrix = 6;
    }
    planar_rgb(&image, |code| {
        crate::apple_log::decode(f64::from(code)) as f32
    })
}

fn planar_to_components(image: &PlanarImage) -> Result<ComponentImage, String> {
    if image.chroma_format == 0 {
        return Ok(planar_mono_luma8(image));
    }
    let pixels = planar_rgb(image, clip_u8)?;
    Ok(ComponentImage {
        width: image.width,
        height: image.height,
        channels: 3,
        pixels,
        icc_profile: image.color.icc_profile.clone(),
        nclx: image.color.nclx,
    })
}

fn planar_mono_luma8(image: &PlanarImage) -> ComponentImage {
    let width = image.width as usize;
    let height = image.height as usize;
    let mut pixels = Vec::with_capacity(width * height);
    for &sample in &image.y {
        let normalized = component_value(
            f32::from(sample),
            image.bit_depth_luma,
            image.color.nclx.full_range,
            false,
        );
        pixels.push(clip_u8(normalized));
    }
    ComponentImage {
        width: image.width,
        height: image.height,
        channels: 1,
        pixels,
        icc_profile: image.color.icc_profile.clone(),
        nclx: image.color.nclx,
    }
}

/// ISO 21496-1 §5.2.5.1 allows one parameter set for an RGB gain map.
/// The pixel declaration and the coded planes determine the sample layout.
pub(crate) fn declares_rgb_gain(meta: &ParsedMeta, item_id: u32) -> bool {
    isobmff::item_property(meta, item_id, "pixi").is_some_and(|p| p.raw.get(12) == Some(&3))
}

impl PlanarImage {
    fn neutral_chroma(&self) -> bool {
        self.color.nclx.matrix != 0
            && self
                .u
                .iter()
                .chain(&self.v)
                .all(|&v| v == 1 << (self.bit_depth_chroma - 1))
    }

    /// Styles evaluates gain codes at their native precision, including RGB
    /// pixels with a single shared set of ISO parameters.
    pub(crate) fn rgb_gain_map(
        &self,
        iso: &crate::iso21496::IsoMeta,
    ) -> Result<crate::linear_thumbnail::OwnedGainMap, String> {
        if self.chroma_format != 1 {
            return Err("expected a 4:2:0 RGB gain map".into());
        }
        let depth = self.bit_depth_luma;
        let max = ((1u32 << depth) - 1) as f32;
        let encode = |value: f32| (value * max).round().clamp(0.0, max) as u16;
        let (channels, samples) = if iso.channel_count == 1 && self.neutral_chroma() {
            (
                1,
                self.y
                    .iter()
                    .map(|&y| {
                        encode(component_value(
                            f32::from(y),
                            depth,
                            self.color.nclx.full_range,
                            false,
                        ))
                    })
                    .collect(),
            )
        } else {
            (3, planar_rgb(self, encode)?)
        };
        crate::linear_thumbnail::OwnedGainMap::from_iso_meta(
            samples,
            self.width,
            self.height,
            channels,
            depth,
            iso,
        )
    }
}

#[cfg(feature = "libheif-decoder")]
pub(crate) fn native_gain_channels(meta: &ParsedMeta, id: u32, parameters: usize) -> u8 {
    let first = isobmff::gain_map_tiles(&meta.refs, id)
        .first()
        .copied()
        .unwrap_or(id);
    let mono = isobmff::item_property(meta, first, "hvcC")
        .and_then(|p| isobmff::hvcc_chroma_format_idc(&p.raw))
        == Some(0);
    if parameters == 3 || (declares_rgb_gain(meta, id) && !mono) {
        3
    } else {
        1
    }
}

#[cfg(feature = "libheif-decoder")]
fn native_components(
    data: &[u8],
    meta: &ParsedMeta,
    id: u32,
    channels: u8,
) -> Result<ComponentImage, String> {
    check_item_properties(meta, id)?;
    let (nclx, icc_profile) = colr_facts(meta, id);
    let color = ColorFacts {
        nclx: resolve_nclx(nclx, None),
        icc_profile,
    };
    if id == meta.primary_id {
        validate_color_for_static_jpeg(&color, false)?;
    }
    let (codes, width, height, depth) = crate::heif_decode::native_item(data, id, channels)?;
    let max = (1u32 << depth) - 1;
    let pixels = codes
        .into_iter()
        .map(|c| ((u32::from(c) * 255 + max / 2) / max) as u8)
        .collect();
    Ok(ComponentImage {
        width,
        height,
        channels,
        pixels,
        icc_profile: color.icc_profile,
        nclx: color.nclx,
    })
}

pub(crate) fn decode_gain_components8(
    data: &[u8],
    meta: &ParsedMeta,
    item_id: u32,
    channel_count: usize,
) -> Result<ComponentImage, String> {
    #[cfg(feature = "libheif-decoder")]
    if crate::heif_decode::native() {
        return native_components(
            data,
            meta,
            item_id,
            native_gain_channels(meta, item_id, channel_count),
        );
    }
    let planar = decode_item_planar(data, meta, item_id)?;
    match channel_count {
        // Legacy LHDR uses a monochrome stream with an RGB pixi. New LHDR
        // preserves exactly the same Y codes with neutral chroma.
        1 if !declares_rgb_gain(meta, item_id)
            || planar.chroma_format == 0
            || planar.neutral_chroma() =>
        {
            Ok(planar_mono_luma8(&planar))
        }
        1 | 3 => {
            if planar.chroma_format == 0 {
                return Err(
                    "RGB gain-map metadata over monochrome-coded gain samples cannot be reconstructed per-channel"
                        .into(),
                );
            }
            let image = planar_to_components(&planar)?;
            if image.channels != 3 {
                return Err("RGB gain-map decode did not produce three channels".into());
            }
            Ok(image)
        }
        other => Err(format!(
            "ISO gain-map metadata has unsupported channel count {other}"
        )),
    }
}

/// Decode an hvc1/hev1 item or a grid of such items to interleaved 8-bit
/// components in coded (storage) orientation.
pub(crate) fn decode_item_components8(
    data: &[u8],
    meta: &ParsedMeta,
    item_id: u32,
) -> Result<ComponentImage, String> {
    #[cfg(feature = "libheif-decoder")]
    if crate::heif_decode::native() {
        return native_components(data, meta, item_id, 3);
    }
    let planar = decode_item_planar(data, meta, item_id)?;
    validate_color_for_static_jpeg(&planar.color, planar.chroma_format == 0)?;
    planar_to_components(&planar)
}

#[cfg(test)]
mod tests {
    #[test]
    fn imir_axes_and_transform_order_match_heif_presentation_semantics() {
        use crate::exif::ExifOrientation as O;
        assert_eq!(
            super::transform_chain_orientation(&[super::ItemTransform::Mirror(0)]).unwrap(),
            O::FlipVertical
        );
        assert_eq!(
            super::transform_chain_orientation(&[super::ItemTransform::Mirror(1)]).unwrap(),
            O::FlipHorizontal
        );
        // Transformative properties apply in ipma association order. The
        // two orders of a quarter-turn plus a mirror are distinct.
        assert_eq!(
            super::transform_chain_orientation(&[
                super::ItemTransform::Rotation(1),
                super::ItemTransform::Mirror(0),
            ])
            .unwrap(),
            O::Transpose
        );
        assert_eq!(
            super::transform_chain_orientation(&[
                super::ItemTransform::Mirror(0),
                super::ItemTransform::Rotation(1),
            ])
            .unwrap(),
            O::Transverse
        );
    }

    #[test]
    fn every_rotation_mirror_chain_maps_to_the_expected_orientation() {
        use super::ItemTransform as T;
        use crate::exif::ExifOrientation as O;

        for (turns, expected) in [
            (0, O::Normal),
            (1, O::Rotate90CounterClockwise),
            (2, O::Rotate180),
            (3, O::Rotate90Clockwise),
        ] {
            assert_eq!(
                super::transform_chain_orientation(&[T::Rotation(turns)]).unwrap(),
                expected,
                "single rotation {turns}"
            );
        }
        assert_eq!(
            super::transform_chain_orientation(&[T::Mirror(0)]).unwrap(),
            O::FlipVertical
        );
        assert_eq!(
            super::transform_chain_orientation(&[T::Mirror(1)]).unwrap(),
            O::FlipHorizontal
        );

        // Transformative properties are applied in ipma order. These explicit
        // cases cover both reflectivity orders and both transpose diagonals;
        // rotations and mirrors do not commute.
        let cases = [
            // Rotation first, then mirror.
            (&[T::Rotation(0), T::Mirror(0)][..], O::FlipVertical),
            (&[T::Rotation(0), T::Mirror(1)][..], O::FlipHorizontal),
            (&[T::Rotation(1), T::Mirror(0)][..], O::Transpose),
            (&[T::Rotation(1), T::Mirror(1)][..], O::Transverse),
            (&[T::Rotation(2), T::Mirror(0)][..], O::FlipHorizontal),
            (&[T::Rotation(2), T::Mirror(1)][..], O::FlipVertical),
            (&[T::Rotation(3), T::Mirror(0)][..], O::Transverse),
            (&[T::Rotation(3), T::Mirror(1)][..], O::Transpose),
            // Mirror first, then rotation.
            (&[T::Mirror(0), T::Rotation(0)][..], O::FlipVertical),
            (&[T::Mirror(1), T::Rotation(0)][..], O::FlipHorizontal),
            (&[T::Mirror(0), T::Rotation(1)][..], O::Transverse),
            (&[T::Mirror(1), T::Rotation(1)][..], O::Transpose),
            (&[T::Mirror(0), T::Rotation(2)][..], O::FlipHorizontal),
            (&[T::Mirror(1), T::Rotation(2)][..], O::FlipVertical),
            (&[T::Mirror(0), T::Rotation(3)][..], O::Transpose),
            (&[T::Mirror(1), T::Rotation(3)][..], O::Transverse),
        ];
        for (chain, expected) in cases {
            assert_eq!(
                super::transform_chain_orientation(chain).unwrap(),
                expected,
                "chain {chain:?}"
            );
        }
    }

    #[test]
    fn collapsed_rotation_mirror_chains_match_sequential_pixel_transforms() {
        use super::ItemTransform as T;
        let source_width = 3u32;
        let source_height = 2u32;
        let input: Vec<u8> = (1..=6).collect();

        let apply_one = |pixels: &[u8], width: u32, height: u32, transform: T| {
            let orientation = super::transform_chain_orientation(&[transform]).unwrap();
            crate::isobmff_write::orient_gainmap_pixels(
                pixels,
                width,
                height,
                1,
                width as usize,
                orientation,
            )
            .unwrap()
        };

        for first in [
            T::Rotation(0),
            T::Rotation(1),
            T::Rotation(2),
            T::Rotation(3),
        ] {
            for second in [T::Mirror(0), T::Mirror(1)] {
                for chain in [[first, second], [second, first]] {
                    let (after_first, width, height) =
                        apply_one(&input, source_width, source_height, chain[0]);
                    let (sequential, seq_width, seq_height) =
                        apply_one(&after_first, width, height, chain[1]);
                    let collapsed_orientation = super::transform_chain_orientation(&chain).unwrap();
                    let (collapsed, collapsed_width, collapsed_height) =
                        crate::isobmff_write::orient_gainmap_pixels(
                            &input,
                            source_width,
                            source_height,
                            1,
                            source_width as usize,
                            collapsed_orientation,
                        )
                        .unwrap();
                    assert_eq!(
                        (collapsed_width, collapsed_height),
                        (seq_width, seq_height),
                        "chain {chain:?} dimensions"
                    );
                    assert_eq!(collapsed, sequential, "chain {chain:?} pixels");
                }
            }
        }
    }

    #[test]
    fn chroma_upsampling_uses_the_h273_sample_location() {
        // Three-by-three chroma samples with value row*10+column.
        let plane: Vec<u16> = (0..3)
            .flat_map(|y| (0..3).map(move |x| (y * 10 + x) as u16))
            .collect();
        let sample = |x, y, location| {
            let (ox, oy) = super::chroma_sample_offsets(location).unwrap();
            super::bilinear_chroma_sample(&plane, 3, 3, x, y, ox, oy)
        };
        // Top-left co-sited chroma exactly hits chroma sample (0, 0).
        assert!((sample(0, 0, 2) - 0.0).abs() < 1e-6);
        // Type 0 (left): at luma (0, 1) the continuous chroma position is
        // one quarter of the way from row 0 to row 1.
        assert!((sample(0, 1, 0) - 2.5).abs() < 1e-6);
        // Type 1 (center): luma (1, 1) is one quarter of the way in both
        // directions inside the first four chroma samples.
        assert!((sample(1, 1, 1) - 2.75).abs() < 1e-6);
        assert!(super::chroma_sample_offsets(6).is_err());
    }

    #[test]
    fn rgb_gain_420_uses_native_depth_and_bt2020_without_sdr_jpeg_limits() {
        use super::*;
        let iso = crate::iso21496::build_iso_metadata(4.0);
        for (depth, expected) in [
            (8, [215, 100, 68]),
            (10, [864, 399, 273]),
            (12, [3459, 1598, 1094]),
        ] {
            let shift = depth - 8;
            let image = PlanarImage {
                width: 2,
                height: 2,
                chroma_format: 1,
                bit_depth_luma: depth,
                bit_depth_chroma: depth,
                chroma_sample_loc_type: None,
                y: vec![126u16 << shift; 4],
                u: vec![100u16 << shift],
                v: vec![180u16 << shift],
                color: ColorFacts {
                    nclx: Nclx {
                        primaries: 9,
                        transfer: 16,
                        matrix: 9,
                        full_range: false,
                    },
                    icc_profile: None,
                },
            };
            assert!(validate_color_for_static_jpeg(&image.color, false).is_err());
            let gain = image.rgb_gain_map(&iso).unwrap();
            assert_eq!((gain.channels, gain.bit_depth), (3, depth));
            assert_eq!(gain.samples, expected.repeat(4));
            assert_eq!(
                &planar_to_components(&image).unwrap().pixels[..3],
                &[215, 100, 68]
            );
        }
    }

    #[test]
    fn shared_iso_parameters_preserve_10bit_444_across_grid_edges() {
        use crate::isobmff::{make_box, make_ispe_box, parse_source_meta, PIXI_RGB10_BOX};
        use crate::isobmff_write::graph_fixture::{make_graph_heic_with_properties, GraphItem};
        use crate::{hevc, iso21496, linear_thumbnail};

        let stream = include_bytes!("../vendor/rust_h265/testdata/intra444_10bit_96x96.h265");
        let config = hevc::extract_hvcc_config_with_chroma_and_depth(stream, 3, 10).unwrap();
        let tile = || GraphItem {
            itype: "hvc1",
            name: "",
            payload: hevc::hevc_byte_stream_to_length_prefixed(&hevc::drop_parameter_nals(stream)),
            assocs: vec![(4, true), (5, false), (6, true)],
            refs: vec![],
        };
        let grid = |ids| GraphItem {
            itype: "grid",
            name: "",
            payload: vec![0, 0, 0, 1, 0, 111, 0, 91],
            assocs: vec![(5, false), (7, true)],
            refs: vec![("dimg", ids)],
        };
        let tmap = GraphItem {
            itype: "tmap",
            name: "",
            payload: iso21496::make_clean_tmap_payload(&iso21496::build_iso_metadata(4.0)),
            assocs: vec![(5, false), (7, true)],
            refs: vec![("dimg", vec![1, 2])],
        };
        let props = [
            make_box(b"hvcC", &config),
            PIXI_RGB10_BOX.to_vec(),
            make_ispe_box(96, 96),
            make_ispe_box(111, 91),
        ]
        .concat();
        let data = make_graph_heic_with_properties(
            &[
                grid(vec![4, 5]),
                grid(vec![6, 7]),
                tmap,
                tile(),
                tile(),
                tile(),
                tile(),
            ],
            &props,
        );
        let meta = parse_source_meta(&data).unwrap();
        let gain = linear_thumbnail::decode_iso_gain_map(&data, &meta).unwrap();
        assert_eq!(
            (gain.width, gain.height, gain.channels, gain.bit_depth),
            (111, 91, 3, 10)
        );
        // FFmpeg gives YCbCr (318,865,663) at the start of each tile (limited BT.709).
        for x in [0, 96] {
            assert_eq!(&gain.samples[3 * x..3 * x + 3], &[568, 140, 1023]);
        }
        let preview = super::decode_gain_components8(&data, &meta, 2, 1).unwrap();
        assert_eq!(
            (preview.width, preview.height, preview.channels),
            (111, 91, 3)
        );
        for (code, byte) in gain.samples.iter().zip(preview.pixels) {
            assert!((f32::from(*code) * 255.0 / 1023.0 - f32::from(byte)).abs() < 0.63);
        }
    }

    #[test]
    fn yuv444_bt709_inverse_round_trips_encoder_values() {
        // Forward is the encoder's own conversion (hevc::rgb_to_yuv444);
        // the inverse must recover each channel within quantization error
        // (±1 from the two roundings), especially off-gray colours where
        // channel order mistakes would show up immediately.
        let cases: [[u8; 3]; 6] = [
            [255, 0, 0],
            [0, 255, 0],
            [0, 0, 255],
            [10, 200, 90],
            [240, 30, 130],
            [128, 128, 128],
        ];
        for [r, g, b] in cases {
            let rgb = [r, g, b];
            let (y_plane, u_plane, v_plane) = crate::hevc::rgb_to_yuv444(&rgb, 1, 1);
            let back = pixel444(
                super::Nclx {
                    full_range: true,
                    ..Default::default()
                },
                y_plane[0].into(),
                u_plane[0].into(),
                v_plane[0].into(),
            );
            for (want, got) in rgb.iter().zip(back.iter()) {
                assert!(
                    (*want as i32 - *got as i32).abs() <= 1,
                    "{rgb:?} -> {back:?}"
                );
            }
        }
    }

    fn pixel444(color: super::Nclx, y: u16, u: u16, v: u16) -> Vec<u8> {
        super::planar_rgb(
            &super::PlanarImage {
                width: 1,
                height: 1,
                chroma_format: 3,
                bit_depth_luma: 8,
                bit_depth_chroma: 8,
                chroma_sample_loc_type: None,
                y: vec![y],
                u: vec![u],
                v: vec![v],
                color: super::ColorFacts {
                    nclx: color,
                    icc_profile: None,
                },
            },
            super::clip_u8,
        )
        .unwrap()
    }

    #[test]
    fn legacy_full_range_444_gain_follows_explicit_bt709_stream() {
        use super::*;
        let legacy = Nclx {
            primaries: 2,
            transfer: 2,
            matrix: 6,
            full_range: true,
        };
        let stream = Nclx {
            matrix: 1,
            ..legacy
        };
        let color = resolve_gain_444_color(Some(legacy), Some(legacy), stream);
        let convert = |y, u, v| pixel444(color, y, u, v);
        assert_eq!(convert(182, 30, 12), [0, 255, 0]);
        for other in [
            Nclx {
                matrix: 2,
                ..stream
            },
            Nclx {
                full_range: false,
                ..stream
            },
        ] {
            assert_eq!(
                resolve_gain_444_color(Some(legacy), Some(legacy), other).matrix,
                6
            );
        }
        let tagged = Nclx {
            primaries: 6,
            ..legacy
        };
        assert_eq!(
            resolve_gain_444_color(Some(tagged), Some(legacy), stream).matrix,
            6
        );
    }

    #[test]
    fn rgb_gain_444_uses_signalled_range_and_matrix() {
        use super::*;
        for (matrix, expected) in [(1, [221, 106, 69]), (6, [211, 97, 72]), (9, [215, 100, 68])] {
            let convert = |y, u, v| {
                pixel444(
                    Nclx {
                        matrix,
                        ..Default::default()
                    },
                    y,
                    u,
                    v,
                )
            };
            assert_eq!(convert(16, 128, 128), [0; 3]);
            assert_eq!(convert(235, 128, 128), [255; 3]);
            assert_eq!(convert(126, 100, 180), expected);
        }
    }

    #[test]
    fn static_jpeg_color_validation_rejects_explicit_hdr_transfer_before_encoding() {
        let color = super::ColorFacts {
            nclx: super::Nclx {
                primaries: 9,
                transfer: 16,
                matrix: 9,
                full_range: true,
            },
            icc_profile: None,
        };
        let error = super::validate_color_for_static_jpeg(&color, false).unwrap_err();
        assert!(error.contains("BT.2020/PQ/HLG"), "{error}");

        let color = super::ColorFacts {
            nclx: super::Nclx {
                primaries: 1,
                transfer: 18,
                matrix: 1,
                full_range: false,
            },
            icc_profile: None,
        };
        let error = super::validate_color_for_static_jpeg(&color, false).unwrap_err();
        assert!(error.contains("BT.2020/PQ/HLG"), "{error}");
    }

    #[test]
    fn static_jpeg_color_validation_requires_carrier_for_wide_gamut_rgb() {
        let color = super::ColorFacts {
            nclx: super::Nclx {
                primaries: 12,
                transfer: 13,
                matrix: 6,
                full_range: true,
            },
            icc_profile: None,
        };
        let error = super::validate_color_for_static_jpeg(&color, false).unwrap_err();
        assert!(error.contains("no ICC profile"), "{error}");

        let color = super::ColorFacts {
            icc_profile: Some(vec![0u8; 128]),
            ..color
        };
        assert!(super::validate_color_for_static_jpeg(&color, false).is_ok());
    }
}
