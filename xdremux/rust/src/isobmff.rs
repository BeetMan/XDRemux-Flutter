//! ISOBMFF box types, parsers, constructors, and byte-level helpers.
//!
//! Ported from the Swift production reference (`XDRemux.swift`):
//! - Box iteration: `isobmffBoxes(in:start:end:)` → `parse_boxes()`
//! - Parsers: `parseISOBMFFILoc/IInf/PITM/IPMA/IRefs/IPCOPropertyInfos/ItemInfos`
//! - Constructors: `makeBox/makePitmBox/makeIinfBox/makeIlocV1Box/makeIrefFullBox/...`
//! - Static box constants: `isoAuxCBox/isoDinfBox/isoIrotBox/isoColrSRGBBox/...`

// ---------------------------------------------------------------------------
// Public types
// ---------------------------------------------------------------------------

/// A parsed ISOBMFF box header.
#[derive(Debug, Clone)]
pub struct BoxHeader {
    /// Four-character box type code (e.g. `b"ftyp"`).
    pub btype: [u8; 4],
    /// Offset of the first payload byte (right after the 8- or 16-byte header).
    pub data_start: usize,
    /// Offset of the first byte past the box (data_start + payload_len).
    pub data_end: usize,
    /// Offset of the box start in the parent buffer.
    pub box_start: usize,
    /// Total box size including header (size field value).
    pub size: usize,
}

/// An iloc entry (item location).
#[derive(Debug, Clone)]
pub struct IlocEntry {
    pub item_id: u32,
    pub construction_method: u16,
    pub data_reference_index: u16,
    pub extents: Vec<(u64, u64)>, // (offset, length)
}

/// An ipma entry (item–property association).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IpmaEntry {
    pub item_id: u32,
    /// Each element is (property_index, essential).
    pub associations: Vec<(u32, bool)>,
}

/// Parsed item-info entry from iinf.
#[derive(Debug, Clone)]
pub struct ItemInfo {
    pub item_id: u32,
    pub itype: String,
    pub flags: u32,
    pub raw_infe: Vec<u8>,
}

/// A single iref reference rule.
#[derive(Debug, Clone)]
pub struct IrefEntry {
    pub rtype: String,
    pub from: u32,
    pub to: Vec<u32>,
}

/// A property from ipco.
#[derive(Debug, Clone)]
pub struct PropertyInfo {
    /// 1-based index in the ipco box.
    pub index: u32,
    pub ptype: String,
    pub raw: Vec<u8>,
}

/// Complete parsed metadata from a source HEIC.
#[derive(Debug, Clone)]
pub struct ParsedMeta {
    pub iloc_entries: Vec<IlocEntry>,
    pub ipma_entries: Vec<IpmaEntry>,
    /// FullBox header: version in the high byte, flags in the low 24 bits.
    pub ipma_flags: u32,
    pub items: Vec<ItemInfo>,
    pub refs: Vec<IrefEntry>,
    pub props: Vec<PropertyInfo>,
    pub primary_id: u32,
    pub pitm_version: u8,
    pub iinf_version: u8,
}

// ---------------------------------------------------------------------------
// Static box constants (exact bytes from Swift)
// ---------------------------------------------------------------------------

/// ISO 21496-1 auxiliary type marker: `urn:iso:std:iso:ts:21496:-1`
pub const AUX_C_BOX: &[u8] = &[
    0x00, 0x00, 0x00, 0x28, 0x61, 0x75, 0x78, 0x43, 0x00, 0x00, 0x00, 0x00, 0x75, 0x72, 0x6e, 0x3a,
    0x69, 0x73, 0x6f, 0x3a, 0x73, 0x74, 0x64, 0x3a, 0x69, 0x73, 0x6f, 0x3a, 0x74, 0x73, 0x3a, 0x32,
    0x31, 0x34, 0x39, 0x36, 0x3a, 0x2d, 0x31, 0x00,
];

/// Data information box with dref + url.
pub const DINF_BOX: &[u8] = &[
    0x00, 0x00, 0x00, 0x24, 0x64, 0x69, 0x6e, 0x66, 0x00, 0x00, 0x00, 0x1c, 0x64, 0x72, 0x65, 0x66,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x0c, 0x75, 0x72, 0x6c, 0x20,
    0x00, 0x00, 0x00, 0x01,
];

/// Image rotation box (rotation = 0).
pub const IROT_BOX: &[u8] = &[0x00, 0x00, 0x00, 0x09, 0x69, 0x72, 0x6f, 0x74, 0x00];

/// Build an `irot` box from counter-clockwise quarter turns.
pub fn make_irot_box(quarter_turns_ccw: u8) -> Vec<u8> {
    make_box(b"irot", &[quarter_turns_ccw & 0x03])
}

/// Build an `imir` box. ISO/IEC 23008-12:2022 axis 0 exchanges the top and
/// bottom parts of the image; axis 1 exchanges the left and right parts.
pub fn make_imir_box(axis: u8) -> Vec<u8> {
    make_box(b"imir", &[axis & 0x01])
}

/// Read the mirror axis from a complete `imir` property box.
pub fn imir_axis(imir: &[u8]) -> Result<u8, String> {
    if imir.len() < 9 || &imir[4..8] != b"imir" {
        return Err("invalid imir property".into());
    }
    Ok(imir[8] & 0x01)
}

/// Width and height of the primary image item. Not the first `ispe` in
/// `ipco`, which may be a thumbnail.
pub(crate) fn primary_image_dimensions(meta: &ParsedMeta) -> Option<(u32, u32)> {
    let property = item_property(meta, meta.primary_id, "ispe")?;
    let (width, height) = ispe_dimensions(&property.raw).ok()?;
    (width > 0 && height > 0).then_some((width, height))
}

/// Read the dimensions from a complete `ispe` property box.
pub fn ispe_dimensions(ispe: &[u8]) -> Result<(u32, u32), String> {
    if ispe.len() < 20 || &ispe[4..8] != b"ispe" {
        return Err("invalid ispe property".into());
    }
    Ok((read_u32be(ispe, 12), read_u32be(ispe, 16)))
}

/// Read the counter-clockwise quarter-turn count from a complete `irot`
/// property box.
pub fn irot_quarter_turns(irot: &[u8]) -> Result<u8, String> {
    if irot.len() < 9 || &irot[4..8] != b"irot" {
        return Err("invalid irot property".into());
    }
    Ok(irot[8] & 0x03)
}

/// Build the tmap `ispe` geometry expected by ImageIO. The tmap item shares
/// the primary image's orientation, so odd `irot` values swap its dimensions.
pub fn make_imageio_canonical_tmap_ispe_box(
    primary_ispe: &[u8],
    _irot: &[u8],
) -> Result<Vec<u8>, String> {
    let (width, height) = ispe_dimensions(primary_ispe)?;
    // The tmap keeps the primary's storage dimensions. Verified against an
    // Apple portrait reference: primary 4284x5712, tmap 4284x5712 and gain map
    // grid 2142x2856, i.e. the gain map matches the primary's storage
    // orientation rather than its presented one. Transposing by the irot here
    // turned a 4096x3072 primary with a 90 degree rotation into a 3072x4096
    // tmap that disagreed with both the primary and its own gain map grid.
    Ok(make_ispe_box(width, height))
}

/// sRGB color box (nclx: primaries=2, transfer=2, matrix=2).
pub const COLR_SRGB_BOX: &[u8] = &[
    0x00, 0x00, 0x00, 0x13, 0x63, 0x6f, 0x6c, 0x72, 0x6e, 0x63, 0x6c, 0x78, 0x00, 0x02, 0x00, 0x02,
    0x00, 0x02, 0x80,
];

/// BT.2020 PQ color box (nclx: primaries=9, transfer=16, matrix=9).
pub const COLR_BT2020_PQ_BOX: &[u8] = &[
    0x00, 0x00, 0x00, 0x13, 0x63, 0x6f, 0x6c, 0x72, 0x6e, 0x63, 0x6c, 0x78, 0x00, 0x09, 0x00, 0x10,
    0x00, 0x09, 0x80,
];

/// Full-range gain samples encoded with the BT.709 matrix.
pub const COLR_UNSPECIFIED_BT709_BOX: &[u8] = &[
    0, 0, 0, 19, b'c', b'o', b'l', b'r', b'n', b'c', b'l', b'x', 0, 2, 0, 2, 0, 1, 0x80,
];

/// Unspecified BT.601 color box (nclx: primaries=2, transfer=2, matrix=6).
/// This is the color metadata expected for RGB compatibility gain-map tiles.
pub const COLR_UNSPECIFIED_BT601_BOX: &[u8] = &[
    0x00, 0x00, 0x00, 0x13, 0x63, 0x6f, 0x6c, 0x72, 0x6e, 0x63, 0x6c, 0x78, 0x00, 0x02, 0x00, 0x02,
    0x00, 0x06, 0x80,
];

/// Pixel information: 1 channel × 8 bits.
pub const PIXI_MONO8_BOX: &[u8] = &[
    0x00, 0x00, 0x00, 0x0e, 0x70, 0x69, 0x78, 0x69, 0x00, 0x00, 0x00, 0x00, 0x01, 0x08,
];

/// Pixel information: 3 channels × 8 bits.
pub const PIXI_RGB8_BOX: &[u8] = &[
    0x00, 0x00, 0x00, 0x10, 0x70, 0x69, 0x78, 0x69, 0x00, 0x00, 0x00, 0x00, 0x03, 0x08, 0x08, 0x08,
];

/// Pixel information: 3 channels × 10 bits.
pub const PIXI_RGB10_BOX: &[u8] = &[
    0x00, 0x00, 0x00, 0x10, 0x70, 0x69, 0x78, 0x69, 0x00, 0x00, 0x00, 0x00, 0x03, 0x0a, 0x0a, 0x0a,
];

// ---------------------------------------------------------------------------
// Byte helpers — reading
// ---------------------------------------------------------------------------

/// Read a big-endian u16 at `offset`. Caller must ensure `offset+2 <= data.len()`.
pub fn read_u16be(data: &[u8], offset: usize) -> u16 {
    u16::from_be_bytes([data[offset], data[offset + 1]])
}

/// Read a big-endian u32 at `offset`. Caller must ensure `offset+4 <= data.len()`.
pub fn read_u32be(data: &[u8], offset: usize) -> u32 {
    u32::from_be_bytes([
        data[offset],
        data[offset + 1],
        data[offset + 2],
        data[offset + 3],
    ])
}

/// Read a big-endian u64 at `offset`. Caller must ensure `offset+8 <= data.len()`.
pub fn read_u64be(data: &[u8], offset: usize) -> u64 {
    u64::from_be_bytes([
        data[offset],
        data[offset + 1],
        data[offset + 2],
        data[offset + 3],
        data[offset + 4],
        data[offset + 5],
        data[offset + 6],
        data[offset + 7],
    ])
}

// ---------------------------------------------------------------------------
// Byte helpers — writing
// ---------------------------------------------------------------------------

/// Append a big-endian u16 to `out`.
pub fn write_u16be(value: u16, out: &mut Vec<u8>) {
    out.extend_from_slice(&value.to_be_bytes());
}

/// Append a big-endian u32 to `out`.
pub fn write_u32be(value: u32, out: &mut Vec<u8>) {
    out.extend_from_slice(&value.to_be_bytes());
}

/// Append a big-endian i32 to `out`.
pub fn write_i32be(value: i32, out: &mut Vec<u8>) {
    out.extend_from_slice(&value.to_be_bytes());
}

// ---------------------------------------------------------------------------
// Box construction
// ---------------------------------------------------------------------------

/// Build an ISOBMFF box: `[size:4][type:4][payload]`.
pub fn make_box(btype: &[u8; 4], payload: &[u8]) -> Vec<u8> {
    let size = (payload.len() + 8) as u32;
    let mut out = Vec::with_capacity(size as usize);
    write_u32be(size, &mut out);
    out.extend_from_slice(btype);
    out.extend_from_slice(payload);
    out
}

/// Build the ftyp box with required brands appended.
pub fn make_ftyp_box(original_ftyp_payload: &[u8]) -> Vec<u8> {
    // Advertise the ISO 21496-1 gain-map brands exactly like the Python/Swift
    // reference outputs. `tmap`/`MiHE`/`MiHB` are what Google's Ultra HDR /
    // Gain Map tooling and Apple ImageIO use to recognize the file as an
    // ISO 21496-1 image.
    let required_brands: &[&[u8]] = &[b"tmap", b"MiHE", b"MiHB"];

    // Collect existing brands from the original payload
    let existing_bytes: Vec<Vec<u8>> = original_ftyp_payload[8..]
        .chunks_exact(4)
        .take_while(|c| c.len() == 4)
        .map(|c| c.to_vec())
        .collect();

    let mut payload = original_ftyp_payload.to_vec();
    for brand in required_brands {
        if !existing_bytes.iter().any(|e| e.as_slice() == *brand) {
            payload.extend_from_slice(brand);
        }
    }
    make_box(b"ftyp", &payload)
}

/// Build the pitm box.
pub fn make_pitm_box(version: u8, primary_id: u32) -> Vec<u8> {
    let mut payload = vec![version, 0, 0, 0];
    if version >= 1 {
        write_u32be(primary_id, &mut payload);
    } else {
        write_u16be(primary_id as u16, &mut payload);
    }
    make_box(b"pitm", &payload)
}

/// Build the iinf box from raw infe entries.
pub fn make_iinf_box(version: u8, infes: &[Vec<u8>]) -> Vec<u8> {
    let version = version.max(u8::from(infes.len() > u16::MAX as usize));
    let mut payload = vec![version, 0, 0, 0];
    if version >= 1 {
        write_u32be(infes.len() as u32, &mut payload);
    } else {
        write_u16be(infes.len() as u16, &mut payload);
    }
    for infe in infes {
        payload.extend_from_slice(infe);
    }
    make_box(b"iinf", &payload)
}

fn infe_header(item_id: u32, flags: u32) -> Vec<u8> {
    let version = if item_id > u16::MAX as u32 { 3 } else { 2 };
    let mut payload = flags.to_be_bytes().to_vec();
    payload[0] = version;
    if version == 3 {
        write_u32be(item_id, &mut payload);
    } else {
        write_u16be(item_id as u16, &mut payload);
    }
    write_u16be(0, &mut payload); // item_protection_index
    payload
}

/// Build an infe box for item types like hvc1, grid, tmap, jpeg.
pub fn make_infe_box(item_id: u32, itype: &str, flags: u32) -> Vec<u8> {
    let mut payload = infe_header(item_id, flags);
    payload.extend_from_slice(itype.as_bytes());
    payload.push(0); // null terminator
    make_box(b"infe", &payload)
}

/// Build an infe box for mime-type items (XMP).
pub fn make_mime_infe_box(item_id: u32, flags: u32) -> Vec<u8> {
    let mut payload = infe_header(item_id, flags);
    payload.extend_from_slice(b"mime");
    payload.extend_from_slice(b"hdrgm-xmp\0");
    payload.extend_from_slice(b"application/rdf+xml\0");
    payload.push(0); // null terminator
    make_box(b"infe", &payload)
}

/// Use iloc v2 for wide item IDs or counts. Parsed offsets include base_offset.
pub fn make_iloc_box(entries: &[IlocEntry]) -> Vec<u8> {
    let wide =
        entries.len() > u16::MAX as usize || entries.iter().any(|e| e.item_id > u16::MAX as u32);
    let mut payload = vec![if wide { 2 } else { 1 }, 0, 0, 0, 0x44, 0x00];
    if wide {
        write_u32be(entries.len() as u32, &mut payload);
    } else {
        write_u16be(entries.len() as u16, &mut payload);
    }
    for entry in entries {
        if wide {
            write_u32be(entry.item_id, &mut payload);
        } else {
            write_u16be(entry.item_id as u16, &mut payload);
        }
        write_u16be(entry.construction_method, &mut payload);
        write_u16be(entry.data_reference_index, &mut payload);
        write_u16be(entry.extents.len() as u16, &mut payload);
        for &(offset, length) in &entry.extents {
            write_u32be(offset as u32, &mut payload);
            write_u32be(length as u32, &mut payload);
        }
    }
    make_box(b"iloc", &payload)
}

/// Build the ispe (image spatial extents) box.
pub fn make_ispe_box(width: u32, height: u32) -> Vec<u8> {
    let mut payload = vec![0u8, 0, 0, 0]; // version + flags
    write_u32be(width, &mut payload);
    write_u32be(height, &mut payload);
    make_box(b"ispe", &payload)
}

/// Build a single iref reference entry.
pub fn make_iref_entry(rtype: &str, from: u32, to: &[u32], id_size_4: bool) -> Vec<u8> {
    let mut payload = Vec::new();
    if id_size_4 {
        write_u32be(from, &mut payload);
    } else {
        write_u16be(from as u16, &mut payload);
    }
    write_u16be(to.len() as u16, &mut payload);
    for &item in to {
        if id_size_4 {
            write_u32be(item, &mut payload);
        } else {
            write_u16be(item as u16, &mut payload);
        }
    }
    let btype: [u8; 4] = {
        let b = rtype.as_bytes();
        [b[0], b[1], b[2], b[3]]
    };
    make_box(&btype, &payload)
}

/// Build the iref full box containing multiple reference entries.
pub fn make_iref_full_box(version: u8, refs: &[IrefEntry]) -> Vec<u8> {
    let id_size_4 = version >= 1;
    let mut payload = vec![version, 0, 0, 0];
    for r in refs {
        let entry = make_iref_entry(&r.rtype, r.from, &r.to, id_size_4);
        payload.extend_from_slice(&entry);
    }
    make_box(b"iref", &payload)
}

/// Preserve the source widths and widen only the field that needs it.
/// Version selects the item ID width. Flag bit 0 selects the index width.
pub(crate) fn make_ipma_payload<'a>(
    mut header: u32,
    entries: impl Iterator<Item = &'a IpmaEntry> + Clone,
) -> Vec<u8> {
    let mut count = 0;
    for entry in entries.clone() {
        count += 1;
        if entry.item_id > u16::MAX as u32 && header >> 24 == 0 {
            header |= 1 << 24;
        }
        if entry.associations.iter().any(|&(index, _)| index > 127) {
            header |= 1;
        }
    }
    let mut payload = Vec::new();
    write_u32be(header, &mut payload);
    write_u32be(count, &mut payload);
    for entry in entries {
        payload.extend(make_ipma_entry(entry.item_id, &entry.associations, header));
    }
    payload
}

/// Build a single ipma entry using the box's packed version and flags.
pub fn make_ipma_entry(item_id: u32, assocs: &[(u32, bool)], header: u32) -> Vec<u8> {
    let wide_indices = (header & 1) != 0;
    let mut out = Vec::new();
    if header >> 24 != 0 {
        write_u32be(item_id, &mut out);
    } else {
        write_u16be(item_id as u16, &mut out);
    }
    out.push(assocs.len() as u8);
    for &(index, essential) in assocs {
        if wide_indices {
            let val = if essential {
                0x8000 | (index as u16)
            } else {
                index as u16
            };
            write_u16be(val, &mut out);
        } else {
            let val = if essential {
                0x80 | (index as u8)
            } else {
                index as u8
            };
            out.push(val);
        }
    }
    out
}

/// Build the grpl/altr box (entity group for alternate renditions).
pub fn make_grpl_altr_box(group_id: u32, tmap_id: u32, primary_id: u32) -> Vec<u8> {
    let mut altr_payload = vec![0u8; 4]; // version + flags
    write_u32be(group_id, &mut altr_payload);
    write_u32be(2, &mut altr_payload); // entity count
    write_u32be(tmap_id, &mut altr_payload);
    write_u32be(primary_id, &mut altr_payload);
    let grpl_child = make_box(b"altr", &altr_payload);
    make_box(b"grpl", &grpl_child)
}

/// Build a clli (content light level information) box.
pub fn make_clli_box(max_content_light_level: u32, max_pic_average_light_level: u32) -> Vec<u8> {
    let mut payload = Vec::with_capacity(4);
    write_u16be(max_content_light_level as u16, &mut payload);
    write_u16be(max_pic_average_light_level as u16, &mut payload);
    make_box(b"clli", &payload)
}

/// Build a grid box for HEVC tile grids (ISOBMFF ImageGrid).
/// `output_width` and `output_height` are the composed image dimensions.
/// `tile_width` and `tile_height` are per-tile dimensions.
/// `cols` and `rows` define the grid layout.
pub fn make_grid_box(
    _tile_width: u32,
    _tile_height: u32,
    rows: u32,
    cols: u32,
    output_width: u32,
    output_height: u32,
) -> Vec<u8> {
    // Compact ImageGrid payload (per Apple idat convention):
    // version(1) flags(1) rows_minus_one(1) columns_minus_one(1)
    // output_width(2) output_height(2) = 8 bytes total.
    let mut payload = Vec::with_capacity(8);
    payload.push(0); // version
    payload.push(0); // flags (1 byte in compact form)
    payload.push((rows - 1) as u8); // rows_minus_one
    payload.push((cols - 1) as u8); // columns_minus_one
    write_u16be(output_width as u16, &mut payload);
    write_u16be(output_height as u16, &mut payload);
    make_box(b"grid", &payload)
}

// ---------------------------------------------------------------------------
// Box parsing
// ---------------------------------------------------------------------------

/// Iterate over top-level ISOBMFF boxes in `data[start..end]`.
pub fn parse_boxes(data: &[u8], start: usize, end: usize) -> Vec<BoxHeader> {
    let mut result = Vec::new();
    let end = end.min(data.len());
    let mut pos = start;
    while pos < end {
        if end - pos < 8 {
            break;
        }
        let size32 = read_u32be(data, pos);
        let btype = [data[pos + 4], data[pos + 5], data[pos + 6], data[pos + 7]];
        let mut header = 8usize;

        let size = if size32 == 1 {
            // Extended 64-bit size
            if end - pos < 16 {
                break;
            }
            let large = read_u64be(data, pos + 8);
            let Ok(size) = usize::try_from(large) else {
                break;
            };
            header = 16;
            size
        } else if size32 == 0 {
            // Size extends to end of parent
            end - pos
        } else {
            size32 as usize
        };

        if size < header || size > end - pos {
            break;
        }

        result.push(BoxHeader {
            btype,
            data_start: pos + header,
            data_end: pos + size,
            box_start: pos,
            size,
        });
        pos += size;
    }
    result
}

fn checked_bytes<'a>(
    data: &'a [u8],
    offset: usize,
    len: usize,
    end: usize,
    what: &str,
) -> Result<&'a [u8], String> {
    let end = end.min(data.len());
    let Some(stop) = offset.checked_add(len) else {
        return Err(format!("{what} offset overflow"));
    };
    if offset > end || stop > end {
        return Err(format!("truncated {what}"));
    }
    Ok(&data[offset..stop])
}

fn checked_u16be(data: &[u8], offset: usize, end: usize, what: &str) -> Result<u16, String> {
    Ok(u16::from_be_bytes(
        checked_bytes(data, offset, 2, end, what)?
            .try_into()
            .unwrap(),
    ))
}

fn checked_u32be(data: &[u8], offset: usize, end: usize, what: &str) -> Result<u32, String> {
    Ok(u32::from_be_bytes(
        checked_bytes(data, offset, 4, end, what)?
            .try_into()
            .unwrap(),
    ))
}

/// Find the first box of a given type in `data`.
pub fn find_box(data: &[u8], btype: &[u8; 4], start: usize, end: usize) -> Option<BoxHeader> {
    parse_boxes(data, start, end)
        .into_iter()
        .find(|b| &b.btype == btype)
}

/// Parse iloc box. Supports version 0, 1, 2.
pub fn parse_iloc(data: &[u8], box_hdr: &BoxHeader) -> Result<Vec<IlocEntry>, String> {
    let end = box_hdr.data_end.min(data.len());
    checked_bytes(data, box_hdr.data_start, 4, end, "iloc full header")?;
    let version = data[box_hdr.data_start];
    if version > 2 {
        return Err(format!("unsupported iloc version {version}"));
    }
    let mut pos = box_hdr.data_start + 4;

    let sizes = checked_bytes(data, pos, 2, end, "iloc field sizes")?;
    pos += 2;
    let offset_size = ((sizes[0] >> 4) & 0x0f) as usize;
    let length_size = (sizes[0] & 0x0f) as usize;
    let base_offset_size = ((sizes[1] >> 4) & 0x0f) as usize;
    let index_size = if version == 1 || version == 2 {
        (sizes[1] & 0x0f) as usize
    } else {
        0
    };
    if offset_size > 8 || length_size > 8 || base_offset_size > 8 || index_size > 8 {
        return Err("unsupported iloc field size".into());
    }

    let count_width = if version >= 2 { 4 } else { 2 };
    checked_bytes(data, pos, count_width, end, "iloc item count")?;
    let count: usize = if version >= 2 {
        let c = read_u32be(data, pos) as usize;
        pos += 4;
        c
    } else {
        let c = read_u16be(data, pos) as usize;
        pos += 2;
        c
    };

    let mut entries = Vec::with_capacity(count.min(4096));
    for _ in 0..count {
        let id_width = if version >= 2 { 4 } else { 2 };
        checked_bytes(data, pos, id_width, end, "iloc item id")?;
        let item_id: u32 = if version >= 2 {
            let id = read_u32be(data, pos);
            pos += 4;
            id
        } else {
            let id = read_u16be(data, pos) as u32;
            pos += 2;
            id
        };

        let construction_method = if version == 1 || version == 2 {
            checked_bytes(data, pos, 2, end, "iloc construction method")?;
            let cm = read_u16be(data, pos) & 0x0f;
            pos += 2;
            cm
        } else {
            0
        };

        checked_bytes(data, pos, 2, end, "iloc data reference")?;
        let data_ref = read_u16be(data, pos);
        pos += 2;

        let base_bytes = checked_bytes(data, pos, base_offset_size, end, "iloc base offset")?;
        pos += base_offset_size;
        let base_offset = base_bytes
            .iter()
            .fold(0u64, |value, byte| (value << 8) | u64::from(*byte));

        checked_bytes(data, pos, 2, end, "iloc extent count")?;
        let extent_count = read_u16be(data, pos) as usize;
        pos += 2;

        let extent_width = index_size
            .checked_add(offset_size)
            .and_then(|width| width.checked_add(length_size))
            .ok_or("iloc extent width overflow")?;
        let mut extents = Vec::with_capacity(extent_count.min(4096));
        for _ in 0..extent_count {
            checked_bytes(data, pos, extent_width, end, "iloc extent")?;
            pos += index_size;
            let extent_offset = checked_bytes(data, pos, offset_size, end, "iloc extent offset")?
                .iter()
                .fold(0u64, |value, byte| (value << 8) | u64::from(*byte));
            pos += offset_size;
            let length = checked_bytes(data, pos, length_size, end, "iloc extent length")?
                .iter()
                .fold(0u64, |value, byte| (value << 8) | u64::from(*byte));
            pos += length_size;
            let offset = base_offset
                .checked_add(extent_offset)
                .ok_or("iloc extent offset overflow")?;
            extents.push((offset, length));
        }

        entries.push(IlocEntry {
            item_id,
            construction_method,
            data_reference_index: data_ref,
            extents,
        });
    }
    Ok(entries)
}

/// Parse iinf box. Returns version and item infos.
pub fn parse_iinf(data: &[u8], box_hdr: &BoxHeader) -> Result<Vec<ItemInfo>, String> {
    let end = box_hdr.data_end.min(data.len());
    checked_bytes(data, box_hdr.data_start, 4, end, "iinf full header")?;
    let version = data[box_hdr.data_start];
    let mut pos = box_hdr.data_start + 4;

    let count_width = if version >= 1 { 4 } else { 2 };
    checked_bytes(data, pos, count_width, end, "iinf entry count")?;
    if version >= 1 {
        pos += 4;
    } else {
        pos += 2;
    }

    let mut items = Vec::new();
    for child in parse_boxes(data, pos, end) {
        if &child.btype != b"infe" {
            continue;
        }
        let infe_start = child.box_start;
        let infe_end = child.data_end;
        checked_bytes(data, child.data_start, 4, infe_end, "infe full header")?;

        let v = data[child.data_start];
        let mut p = child.data_start + 4;

        // Parse item_id (width depends on version and type).  Some vendor v2
        // packets make the width ambiguous, so retain the printable-fourcc
        // heuristic, but only after proving that the fixed tail exists inside
        // this infe box.
        let id_width = if v == 3 {
            4
        } else if v == 2 {
            if p.checked_add(8).is_none_or(|needed| needed > infe_end) {
                return Err("truncated infe item id".into());
            }
            let printable = data[p + 4..p + 8].iter().all(|b| (0x20..=0x7e).contains(b));
            if printable {
                2
            } else {
                4
            }
        } else {
            2
        };
        if p.checked_add(id_width + 2 + 4)
            .is_none_or(|needed| needed > infe_end)
        {
            return Err("truncated infe fixed fields".into());
        }
        let item_id: u32 = if id_width == 4 {
            let id = read_u32be(data, p);
            p += 4;
            id
        } else {
            let id = read_u16be(data, p) as u32;
            p += 2;
            id
        };

        // Skip item_protection_index (u16)
        p += 2;

        // ISO BMFF item_type is exactly four bytes. The item name/content
        // follows it; do not fold those strings into the type (Huawei's
        // `gridbase`, `tmapTone-mapped representation`, and `mime...`
        // items exposed this bug in the previous null-terminated parser).
        let itype = std::str::from_utf8(&data[p..p + 4])
            .unwrap_or("????")
            .to_string();
        let flags = if v >= 2 {
            ((data[child.data_start + 1] as u32) << 16)
                | ((data[child.data_start + 2] as u32) << 8)
                | (data[child.data_start + 3] as u32)
        } else {
            0
        };

        let raw_infe = data[infe_start..infe_end].to_vec();

        items.push(ItemInfo {
            item_id,
            itype,
            flags,
            raw_infe,
        });
    }
    Ok(items)
}

/// Parse pitm box, rejecting a truncated primary-item field.
pub fn parse_pitm_checked(data: &[u8], box_hdr: &BoxHeader) -> Result<u32, String> {
    let end = box_hdr.data_end.min(data.len());
    checked_bytes(data, box_hdr.data_start, 4, end, "pitm full header")?;
    let version = data[box_hdr.data_start];
    if version >= 1 {
        checked_u32be(data, box_hdr.data_start + 4, end, "pitm primary item")
    } else {
        Ok(checked_u16be(data, box_hdr.data_start + 4, end, "pitm primary item")? as u32)
    }
}

/// Parse pitm box. Returns the primary item ID.
///
/// This legacy infallible wrapper is kept for diagnostic/debug paths. Strict
/// container readers use [`parse_pitm_checked`].
pub fn parse_pitm(data: &[u8], box_hdr: &BoxHeader) -> u32 {
    parse_pitm_checked(data, box_hdr).unwrap_or(0)
}

/// Read the packed FullBox version and flags, then the bounded ipma entries.
pub fn parse_ipma_checked(
    data: &[u8],
    box_hdr: &BoxHeader,
) -> Result<(u32, Vec<IpmaEntry>), String> {
    let end = box_hdr.data_end.min(data.len());
    if box_hdr
        .data_start
        .checked_add(8)
        .is_none_or(|needed| needed > end)
    {
        return Err("truncated ipma header".into());
    }
    let version_and_flags = read_u32be(data, box_hdr.data_start);
    let wide_ids = version_and_flags >> 24 != 0;
    let wide_indices = (version_and_flags & 1) != 0;
    let count = read_u32be(data, box_hdr.data_start + 4) as usize;

    let mut pos = box_hdr.data_start + 8;
    let mut entries = Vec::with_capacity(count.min(4096));

    for _ in 0..count {
        let id_len = if wide_ids { 4 } else { 2 };
        if pos.checked_add(id_len).is_none_or(|needed| needed > end) {
            return Err("truncated ipma item id".into());
        }
        let item_id = if wide_ids {
            read_u32be(data, pos)
        } else {
            read_u16be(data, pos) as u32
        };
        pos += id_len;

        if pos >= end {
            return Err("truncated ipma association count".into());
        }
        let assoc_count = data[pos] as usize;
        pos += 1;

        let association_width = if wide_indices { 2 } else { 1 };
        let association_bytes = assoc_count
            .checked_mul(association_width)
            .ok_or("ipma association size overflow")?;
        if pos
            .checked_add(association_bytes)
            .is_none_or(|needed| needed > end)
        {
            return Err("truncated ipma associations".into());
        }

        let mut associations = Vec::with_capacity(assoc_count);
        for _ in 0..assoc_count {
            if wide_indices {
                let raw = read_u16be(data, pos);
                pos += 2;
                let essential = (raw & 0x8000) != 0;
                let index = (raw & 0x7fff) as u32;
                associations.push((index, essential));
            } else {
                let raw = data[pos];
                pos += 1;
                let essential = (raw & 0x80) != 0;
                let index = (raw & 0x7f) as u32;
                associations.push((index, essential));
            }
        }

        entries.push(IpmaEntry {
            item_id,
            associations,
        });
    }

    Ok((version_and_flags, entries))
}

/// An iprp can split items across several ipma boxes with different
/// widths. Rewriters emit one box, retaining the widest source fields.
pub(crate) fn parse_ipma_boxes(
    data: &[u8],
    children: &[BoxHeader],
) -> Result<(u32, Vec<IpmaEntry>), String> {
    let mut boxes = children.iter().filter(|b| &b.btype == b"ipma");
    let (mut header, mut entries) =
        parse_ipma_checked(data, boxes.next().ok_or("ipma not found in iprp")?)?;
    for b in boxes {
        let (other, items) = parse_ipma_checked(data, b)?;
        header = ((header >> 24).max(other >> 24) << 24) | ((header | other) & 0x00ff_ffff);
        entries.extend(items);
    }
    Ok((header, entries))
}

/// Parse ipma box. Returns (packed version and flags, entries).
///
/// This legacy infallible wrapper is kept for diagnostic/debug paths.  Strict
/// container readers use [`parse_ipma_checked`] so malformed input is an error
/// rather than a truncated interpretation.
pub fn parse_ipma(data: &[u8], box_hdr: &BoxHeader) -> (u32, Vec<IpmaEntry>) {
    parse_ipma_checked(data, box_hdr).unwrap_or((0, Vec::new()))
}

/// Parse iprp box → extract property infos from ipco.
pub fn parse_iprp_properties(
    data: &[u8],
    iprp_box: &BoxHeader,
) -> Result<Vec<PropertyInfo>, String> {
    let children = parse_boxes(data, iprp_box.data_start, iprp_box.data_end);
    let ipco = children
        .iter()
        .find(|b| &b.btype == b"ipco")
        .ok_or("ipco not found in iprp")?;

    let props = parse_boxes(data, ipco.data_start, ipco.data_end);
    let mut result = Vec::with_capacity(props.len());

    for (i, prop_box) in props.iter().enumerate() {
        let ptype = std::str::from_utf8(&prop_box.btype)
            .unwrap_or("????")
            .to_string();
        let raw = data[prop_box.box_start..prop_box.data_end].to_vec();
        result.push(PropertyInfo {
            index: (i + 1) as u32, // 1-based
            ptype,
            raw,
        });
    }

    Ok(result)
}

/// Parse iref box, rejecting references that extend beyond their boxes.
pub fn parse_iref_checked(
    data: &[u8],
    box_hdr: &BoxHeader,
) -> Result<(u8, Vec<IrefEntry>), String> {
    let end = box_hdr.data_end.min(data.len());
    checked_bytes(data, box_hdr.data_start, 4, end, "iref full header")?;
    let version = data[box_hdr.data_start];
    let id_size_4 = version >= 1;
    let id_width = if id_size_4 { 4 } else { 2 };

    let children = parse_boxes(data, box_hdr.data_start + 4, end);
    let mut refs = Vec::with_capacity(children.len());

    for child in &children {
        let rtype = std::str::from_utf8(&child.btype)
            .unwrap_or("????")
            .to_string();
        let mut pos = child.data_start;
        let child_end = child.data_end.min(data.len());

        checked_bytes(data, pos, id_width, child_end, "iref source item")?;
        let from: u32 = if id_size_4 {
            read_u32be(data, pos)
        } else {
            read_u16be(data, pos) as u32
        };
        pos += id_width;

        checked_bytes(data, pos, 2, child_end, "iref target count")?;
        let to_count = read_u16be(data, pos) as usize;
        pos += 2;

        let target_bytes = to_count
            .checked_mul(id_width)
            .ok_or("iref target list overflow")?;
        checked_bytes(data, pos, target_bytes, child_end, "iref target list")?;
        let mut to = Vec::with_capacity(to_count.min(4096));
        for _ in 0..to_count {
            let item: u32 = if id_size_4 {
                read_u32be(data, pos)
            } else {
                read_u16be(data, pos) as u32
            };
            pos += id_width;
            to.push(item);
        }

        refs.push(IrefEntry { rtype, from, to });
    }

    Ok((version, refs))
}

/// Parse iref box. Returns (version, entries).
///
/// This legacy infallible wrapper is kept for diagnostic/debug paths. Strict
/// container readers use [`parse_iref_checked`].
pub fn parse_iref(data: &[u8], box_hdr: &BoxHeader) -> (u8, Vec<IrefEntry>) {
    parse_iref_checked(data, box_hdr).unwrap_or((0, Vec::new()))
}

/// Parse all metadata from a source HEIC file.
///
/// This is the main entry point for reading an existing HEIC's ISOBMFF structure.
pub fn parse_source_meta(data: &[u8]) -> Result<ParsedMeta, String> {
    let top = parse_boxes(data, 0, data.len());

    let meta = top
        .iter()
        .find(|b| &b.btype == b"meta")
        .ok_or("meta box not found")?;

    let meta_children = parse_boxes(data, meta.data_start + 4, meta.data_end);

    // Find required boxes
    let iloc_box = meta_children
        .iter()
        .find(|b| &b.btype == b"iloc")
        .ok_or("iloc not found in meta")?;
    let iinf_box = meta_children
        .iter()
        .find(|b| &b.btype == b"iinf")
        .ok_or("iinf not found in meta")?;
    let pitm_box = meta_children
        .iter()
        .find(|b| &b.btype == b"pitm")
        .ok_or("pitm not found in meta")?;
    let iprp_box = meta_children
        .iter()
        .find(|b| &b.btype == b"iprp")
        .ok_or("iprp not found in meta")?;
    let iref_box = meta_children.iter().find(|b| &b.btype == b"iref");

    let iloc_entries = parse_iloc(data, iloc_box)?;
    let items = parse_iinf(data, iinf_box)?;
    let primary_id = parse_pitm_checked(data, pitm_box)?;
    let pitm_version = *checked_bytes(
        data,
        pitm_box.data_start,
        1,
        pitm_box.data_end,
        "pitm version",
    )?
    .first()
    .ok_or("truncated pitm version")?;
    let iinf_version = *checked_bytes(
        data,
        iinf_box.data_start,
        1,
        iinf_box.data_end,
        "iinf version",
    )?
    .first()
    .ok_or("truncated iinf version")?;
    let ipma_data = parse_boxes(data, iprp_box.data_start, iprp_box.data_end);
    let (ipma_flags, ipma_entries) = parse_ipma_boxes(data, &ipma_data)?;
    let props = parse_iprp_properties(data, iprp_box)?;
    let (_iref_version, refs) = if let Some(iref) = iref_box {
        parse_iref_checked(data, iref)?
    } else {
        (0, Vec::new())
    };

    Ok(ParsedMeta {
        iloc_entries,
        ipma_entries,
        ipma_flags,
        items,
        refs,
        props,
        primary_id,
        pitm_version,
        iinf_version,
    })
}

/// Locate the `idat` box inside `meta` (item payload storage for
/// `construction_method == 1` iloc entries; offsets are relative to its data).
pub fn find_idat_box(data: &[u8]) -> Option<BoxHeader> {
    let top = parse_boxes(data, 0, data.len());
    let meta = top.iter().find(|b| &b.btype == b"meta")?;
    // `meta` is a full box: skip its 4-byte version/flags before children.
    let children = parse_boxes(data, meta.data_start + 4, meta.data_end);
    children.into_iter().find(|b| &b.btype == b"idat")
}

/// [`primary_tone_map`] over the tables of a container that is not held as a
/// [`ParsedMeta`], for writers working from their own parse of the source.
pub(crate) fn primary_tone_map_parts(
    items: &[ItemInfo],
    refs: &[IrefEntry],
    primary_id: u32,
) -> Option<(u32, u32)> {
    let tmap = items.iter().find(|item| item.itype == "tmap")?.item_id;
    let reference = refs.iter().find(|r| r.rtype == "dimg" && r.from == tmap)?;
    let &[base, gain] = reference.to.as_slice() else {
        return None;
    };
    (base == primary_id
        && gain != base
        && gain != tmap
        && items.iter().any(|item| item.item_id == base)
        && items.iter().any(|item| item.item_id == gain))
    .then_some((tmap, gain))
}

/// The tiles of the gain-map item `gain`, in `dimg` order.
pub(crate) fn gain_map_tiles(refs: &[IrefEntry], gain: u32) -> Vec<u32> {
    refs.iter()
        .find(|r| r.rtype == "dimg" && r.from == gain)
        .map(|r| r.to.clone())
        .unwrap_or_default()
}

/// A source gain-map graph of the primary image that the output replaces.
///
/// Two tone maps for one image leave every reader picking whichever comes
/// first, so a graph the writer rebuilds takes the old one's place: its tone
/// map is dropped and surviving references are mapped by role (upstream #109).
/// The gain map's images go with it unless another derived image tiles with
/// them; those stay, and nothing that survives loses a tile or a descriptor.
#[derive(Debug, Default)]
pub(crate) struct ReplacedGainMap {
    /// Old item and the new item that takes over its role.
    roles: Vec<(u32, u32)>,
    /// Replaced items and the descriptors that described them alone.
    removed: Vec<u32>,
}

/// The item tables of a container, as far as [`ReplacedGainMap`] reads them.
struct Tables<'a> {
    items: &'a [ItemInfo],
    refs: &'a [IrefEntry],
    primary_id: u32,
}

impl ReplacedGainMap {
    /// Resolve the graph `new_tmap` / `new_gain` replaces in `source`, or
    /// `None` when the source has none.
    pub(crate) fn resolve(
        items: &[ItemInfo],
        refs: &[IrefEntry],
        primary_id: u32,
        new_tmap: u32,
        new_gain: u32,
    ) -> Option<Self> {
        let source = Tables {
            items,
            refs,
            primary_id,
        };
        let (old_tmap, old_gain) = primary_tone_map_parts(items, refs, primary_id)?;
        if new_tmap == old_tmap || new_gain == old_gain {
            return None;
        }
        let tiles = gain_map_tiles(refs, old_gain);
        let mut graph = vec![old_tmap, old_gain];
        graph.extend(tiles.iter().copied());
        if graph.contains(&source.primary_id) {
            return None;
        }
        // A derived image that tiles with an image of the old graph keeps
        // every tile it lists. A gain map kept that way keeps its own tiles.
        let used_elsewhere = |id: &u32| {
            source
                .refs
                .iter()
                .any(|r| r.rtype == "dimg" && !graph.contains(&r.from) && r.to.contains(id))
        };
        let gain_kept = used_elsewhere(&old_gain);
        let tile_kept = |tile: &u32| gain_kept || used_elsewhere(tile);
        let mut removed: Vec<u32> = Vec::with_capacity(graph.len());
        for id in &graph {
            let kept = if *id == old_tmap {
                false
            } else if *id == old_gain {
                gain_kept
            } else {
                tile_kept(id)
            };
            if !kept {
                removed.push(*id);
            }
        }
        let is_removed = |id: &u32| removed.contains(id);
        let mut descriptors = Vec::new();
        for item in source.items {
            if item.item_id == source.primary_id || is_removed(&item.item_id) {
                continue;
            }
            let from_item = |r: &&IrefEntry| r.from == item.item_id;
            if !source
                .refs
                .iter()
                .filter(from_item)
                .any(|r| r.rtype == "cdsc" && r.to.iter().any(is_removed))
            {
                continue;
            }
            // Everything it refers to is replaced: it described the old
            // graph alone.
            let alone = source
                .refs
                .iter()
                .filter(from_item)
                .all(|r| r.to.iter().all(is_removed));
            // The gain map's registered metadata or dedicated packet is
            // written anew, unless it also describes an image of its own:
            // that part of it is not the gain map's to take away.
            let describes_other = source.refs.iter().filter(from_item).any(|r| {
                r.rtype == "cdsc"
                    && r.to
                        .iter()
                        .any(|id| !is_removed(id) && *id != source.primary_id)
            });
            if alone || (is_gain_map_descriptor(item) && !describes_other) {
                descriptors.push(item.item_id);
            }
        }
        removed.extend(descriptors);
        let mut roles = vec![(old_tmap, new_tmap)];
        if !gain_kept {
            roles.push((old_gain, new_gain));
        }
        Some(Self { roles, removed })
    }

    pub(crate) fn is_removed(&self, item_id: u32) -> bool {
        self.removed.contains(&item_id)
    }

    /// The surviving item that takes over `item_id`'s role, if it had one.
    fn replacement(&self, item_id: u32) -> Option<u32> {
        self.roles
            .iter()
            .find(|(old, _)| *old == item_id)
            .map(|(_, new)| *new)
    }

    /// `reference` with replaced roles mapped and dropped items removed.
    /// `None` when nothing it refers to survives.
    ///
    /// The tile list of a derived image keeps every entry and its position.
    /// Only the records of a descriptor are merged, so that a compatibility
    /// record is not listed twice for the same item.
    pub(crate) fn remap(&self, reference: &IrefEntry) -> Option<IrefEntry> {
        if self.removed.is_empty() {
            return Some(reference.clone());
        }
        let merge = reference.rtype == "cdsc";
        let mut to: Vec<u32> = Vec::with_capacity(reference.to.len());
        for id in &reference.to {
            let id = self.replacement(*id).unwrap_or(*id);
            if self.is_removed(id) || (merge && to.contains(&id)) {
                continue;
            }
            to.push(id);
        }
        (!to.is_empty()).then(|| IrefEntry {
            rtype: reference.rtype.clone(),
            from: reference.from,
            to,
        })
    }
}

/// Whether `item` exists to describe the gain map: the tone map's
/// registered metadata, or the dedicated gain-map XMP packet.
fn is_gain_map_descriptor(item: &ItemInfo) -> bool {
    item.itype == "it35"
        || (item.itype == "mime" && item.raw_infe.windows(9).any(|w| w == b"hdrgm-xmp"))
}

/// Return the tone-map item and its gain-map input for the primary image.
/// The ordered dimg pair identifies the gain map in both native HEICs and
/// XDRemux output.
pub(crate) fn primary_tone_map(meta: &ParsedMeta) -> Option<(u32, u32)> {
    let tmap = meta.items.iter().find(|item| item.itype == "tmap")?.item_id;
    let reference = meta
        .refs
        .iter()
        .find(|r| r.rtype == "dimg" && r.from == tmap)?;
    let &[base, gain] = reference.to.as_slice() else {
        return None;
    };
    (base == meta.primary_id
        && gain != base
        && gain != tmap
        && meta.items.iter().any(|item| item.item_id == base)
        && meta.items.iter().any(|item| item.item_id == gain))
    .then_some((tmap, gain))
}

/// Return true when an existing ISO 21496 gain-map graph is encoded as
/// 4:2:0. Follow the gain-map input or a legacy ISO auxiliary link.
pub fn has_lossy_iso_gainmap_420(data: &[u8]) -> bool {
    parse_source_meta(data)
        .map(|meta| has_lossy_iso_gainmap_420_in_meta(&meta))
        .unwrap_or(false)
}

fn has_lossy_iso_gainmap_420_in_meta(meta: &ParsedMeta) -> bool {
    let legacy_aux = meta
        .refs
        .iter()
        .filter(|reference| {
            reference.rtype == "auxl"
                && reference.to.contains(&meta.primary_id)
                && item_has_iso_auxc(meta, reference.from)
        })
        .map(|reference| reference.from);
    primary_tone_map(meta)
        .map(|(_, gain)| gain)
        .into_iter()
        .chain(legacy_aux)
        .any(|gain| {
            let is_420 = |item_id| {
                item_property(meta, item_id, "hvcC")
                    .and_then(|property| hvcc_chroma_format_idc(&property.raw))
                    == Some(1)
            };
            match meta
                .refs
                .iter()
                .find(|reference| reference.rtype == "dimg" && reference.from == gain)
            {
                Some(reference) if !reference.to.is_empty() => {
                    reference.to.iter().copied().any(is_420)
                }
                _ => is_420(gain),
            }
        })
}

fn item_has_iso_auxc(meta: &ParsedMeta, item_id: u32) -> bool {
    item_property(meta, item_id, "auxC").is_some_and(|property| {
        property
            .raw
            .windows(b"urn:iso:std:iso:ts:21496:-1".len())
            .any(|window| window == b"urn:iso:std:iso:ts:21496:-1")
    })
}

pub(crate) fn item_property<'a>(
    meta: &'a ParsedMeta,
    item_id: u32,
    property_type: &str,
) -> Option<&'a PropertyInfo> {
    let associations = meta
        .ipma_entries
        .iter()
        .find(|entry| entry.item_id == item_id)?;
    associations.associations.iter().find_map(|(index, _)| {
        meta.props
            .iter()
            .find(|property| property.index == *index && property.ptype == property_type)
    })
}

/// Read `chroma_format_idc` from a complete `hvcC` property box. ISO/IEC
/// 14496-15 stores it in the low two bits of byte 16 of the hvcC payload.
pub(crate) fn hvcc_chroma_format_idc(hvcc: &[u8]) -> Option<u8> {
    if hvcc.len() < 25 || &hvcc[4..8] != b"hvcC" {
        return None;
    }
    Some(hvcc[24] & 0x03)
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn make_box_roundtrip() {
        let payload = b"\x00\x01\x02\x03";
        let box_bytes = make_box(b"ftyp", payload);
        assert!(box_bytes.len() >= 8);
        let size = read_u32be(&box_bytes, 0);
        assert_eq!(size as usize, box_bytes.len());
        assert_eq!(&box_bytes[4..8], b"ftyp");
        assert_eq!(&box_bytes[8..], payload);
    }

    #[test]
    fn parse_empty_boxes() {
        let boxes = parse_boxes(&[], 0, 0);
        assert!(boxes.is_empty());
    }

    #[test]
    fn parse_single_box() {
        // ftyp box: size=12, type="ftyp", payload=[0,0,0,0]
        let mut data = Vec::new();
        write_u32be(12, &mut data);
        data.extend_from_slice(b"ftyp");
        data.extend_from_slice(&[0u8; 4]);
        let boxes = parse_boxes(&data, 0, data.len());
        assert_eq!(boxes.len(), 1);
        assert_eq!(&boxes[0].btype, b"ftyp");
        assert_eq!(boxes[0].size, 12);
    }

    #[test]
    fn iloc_v1_one_entry() {
        let entry = IlocEntry {
            item_id: 1,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(0, 100)],
        };
        let iloc = make_iloc_box(&[entry]);
        // Parse it back
        let boxes = parse_boxes(&iloc, 0, iloc.len());
        assert_eq!(boxes.len(), 1);
        let parsed = parse_iloc(&iloc, &boxes[0]).unwrap();
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].item_id, 1);
        assert_eq!(parsed[0].extents.len(), 1);
        assert_eq!(parsed[0].extents[0], (0, 100));
    }

    #[test]
    fn remux_preserves_wide_image_and_xmp_ids_in_both_item_tables() {
        let entries = [7, 0x10007, 0x10008].map(|id| IlocEntry {
            item_id: id,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(u64::from(id), 20)],
        });
        let iloc = make_iloc_box(&entries);
        let iinf = make_iinf_box(
            0,
            &[
                make_infe_box(7, "hvc1", 0),
                make_infe_box(0x10007, "grid", 1),
                make_mime_infe_box(0x10008, 1),
            ],
        );
        assert_eq!(iloc[8], 2);
        let info = parse_iinf(&iinf, &parse_boxes(&iinf, 0, iinf.len())[0]).unwrap();
        let locations = parse_iloc(&iloc, &parse_boxes(&iloc, 0, iloc.len())[0]).unwrap();
        assert_eq!((info.len(), locations.len()), (3, 3));
        for (i, entry) in entries.iter().enumerate() {
            assert_eq!(info[i].item_id, entry.item_id);
            assert_eq!(info[i].raw_infe[8], if i == 0 { 2 } else { 3 });
            assert_eq!(locations[i].item_id, entry.item_id);
            assert_eq!(locations[i].extents, entry.extents);
        }
    }

    #[test]
    fn ipma_preserves_independent_id_and_property_widths() {
        // Real byte layouts, including a nonessential index with bit 7 set.
        for (header, id, index, raw) in [
            (0, 7, 127, &[0, 7, 2, 127, 0x81][..]),
            (1, 7, 128, &[0, 7, 2, 0, 128, 128, 1][..]),
            (0x0100_0000, 65537, 127, &[0, 1, 0, 1, 2, 127, 0x81][..]),
            (
                0x0100_0001,
                65537,
                128,
                &[0, 1, 0, 1, 2, 0, 128, 128, 1][..],
            ),
        ] {
            let entry = IpmaEntry {
                item_id: id,
                associations: vec![(index, false), (1, true)],
            };
            let payload = make_ipma_payload(0, std::iter::once(&entry));
            assert_eq!(read_u32be(&payload, 0), header);
            assert_eq!(&payload[8..], raw);
            let bytes = make_box(b"ipma", &payload);
            let boxes = parse_boxes(&bytes, 0, bytes.len());
            assert_eq!(
                parse_ipma_checked(&bytes, &boxes[0]).unwrap(),
                (header, vec![entry])
            );
            assert!(parse_ipma_checked(&bytes[..bytes.len() - 1], &boxes[0]).is_err());
        }
    }

    #[test]
    fn ipma_retains_wide_source_layout_for_small_ids() {
        let entry = IpmaEntry {
            item_id: 1,
            associations: vec![(1, true)],
        };
        let bytes = make_ipma_payload(0x0100_0000, std::iter::once(&entry));
        assert_eq!(&bytes[..4], &[1, 0, 0, 0]);
        assert_eq!(&bytes[8..], &[0, 0, 0, 1, 1, 0x81]);
    }

    #[test]
    fn iloc_adds_nonzero_base_offset_instead_of_shifting_it() {
        let mut payload = vec![1, 0, 0, 0, 0x44, 0x40];
        payload.extend(1u16.to_be_bytes()); // item count
        payload.extend(2u16.to_be_bytes()); // item ID
        payload.extend(0u16.to_be_bytes()); // construction method
        payload.extend(0u16.to_be_bytes()); // data reference
        payload.extend(1000u32.to_be_bytes()); // base offset
        payload.extend(1u16.to_be_bytes()); // extent count
        payload.extend(50u32.to_be_bytes()); // extent offset
        payload.extend(32u32.to_be_bytes()); // extent length
        let data = make_box(b"iloc", &payload);
        let boxes = parse_boxes(&data, 0, data.len());
        let parsed = parse_iloc(&data, &boxes[0]).unwrap();
        assert_eq!(parsed[0].extents, vec![(1050, 32)]);
    }

    #[test]
    fn infe_hvc1_roundtrip() {
        let infe = make_infe_box(5, "hvc1", 1);
        // Should be a valid box
        assert!(infe.len() >= 8);
        assert_eq!(&infe[4..8], b"infe");

        // Verify it contains "hvc1"
        let hvc1_pos = infe.windows(4).position(|w| w == b"hvc1");
        assert!(hvc1_pos.is_some(), "infe should contain 'hvc1'");
    }

    #[test]
    fn parse_iinf_keeps_four_byte_item_type_separate_from_name() {
        let iinf = make_iinf_box(0, &[make_mime_infe_box(20, 1)]);
        let header = find_box(&iinf, b"iinf", 0, iinf.len()).expect("iinf box");
        let items = parse_iinf(&iinf, &header).expect("parse iinf");
        assert_eq!(items[0].itype, "mime");
    }

    #[test]
    fn iref_entry_roundtrip() {
        let entry = make_iref_entry("dimg", 1, &[2, 3], false);
        // Should be a valid box
        assert!(entry.len() >= 8);
        assert_eq!(&entry[4..8], b"dimg");
    }

    #[test]
    fn auxc_box_constant() {
        assert_eq!(AUX_C_BOX.len(), 40);
        assert_eq!(&AUX_C_BOX[4..8], b"auxC");
        // Check URN substring exists
        let urn = b"urn:iso:std:iso:ts:21496:-1";
        assert!(AUX_C_BOX.windows(urn.len()).any(|w| w == urn));
    }

    #[test]
    fn dinf_box_present() {
        assert_eq!(&DINF_BOX[4..8], b"dinf");
        assert!(DINF_BOX.len() >= 36);
    }

    #[test]
    fn static_boxes_correct_type() {
        assert_eq!(&IROT_BOX[4..8], b"irot");
        assert_eq!(&COLR_SRGB_BOX[4..8], b"colr");
        assert_eq!(&COLR_BT2020_PQ_BOX[4..8], b"colr");
        assert_eq!(&COLR_UNSPECIFIED_BT601_BOX[4..8], b"colr");
        assert_eq!(&PIXI_MONO8_BOX[4..8], b"pixi");
        assert_eq!(&PIXI_RGB8_BOX[4..8], b"pixi");
        assert_eq!(&PIXI_RGB10_BOX[4..8], b"pixi");
    }

    #[test]
    fn make_ftyp_appends_brands() {
        // Original ftyp payload: major="heic", minor=0, brands=["heic","mif1"]
        let mut original = Vec::new();
        original.extend_from_slice(b"heic"); // major brand
        write_u32be(0, &mut original); // minor version
        original.extend_from_slice(b"heic");
        original.extend_from_slice(b"mif1");

        let new_ftyp = make_ftyp_box(&original);
        // Adds the ISO 21496-1 gain-map brands, matching the Python/Swift
        // reference output (`tmap`/`MiHE`/`MiHB`) that Google's Ultra HDR and
        // Apple ImageIO use to recognize the file.
        let new_str = String::from_utf8_lossy(&new_ftyp);
        assert!(new_str.contains("tmap"));
        assert!(new_str.contains("MiHE"));
        assert!(new_str.contains("MiHB"));
    }

    #[test]
    fn ispe_box_dimensions() {
        let ispe = make_ispe_box(512, 1024);
        let boxes = parse_boxes(&ispe, 0, ispe.len());
        assert_eq!(boxes.len(), 1);
        assert_eq!(&boxes[0].btype, b"ispe");
        // Payload should be 12 bytes: version(4) + width(4) + height(4)
        assert_eq!(boxes[0].data_end - boxes[0].data_start, 12);
        let w = read_u32be(&ispe, boxes[0].data_start + 4);
        let h = read_u32be(&ispe, boxes[0].data_start + 8);
        assert_eq!(w, 512);
        assert_eq!(h, 1024);
    }

    /// The tmap keeps the primary's storage dimensions; ImageIO only applies
    /// the primary's `irot` at display time, so the tmap ispe must not be
    /// transposed by it. Verified against an Apple portrait reference with a
    /// 4284x5712 primary, 4284x5712 tmap and 2142x2856 gain map.
    #[test]
    fn canonical_tmap_ispe_keeps_primary_storage_dimensions() {
        let primary_ispe = make_ispe_box(4000, 3000);
        let even = make_imageio_canonical_tmap_ispe_box(&primary_ispe, &make_irot_box(2)).unwrap();
        let odd = make_imageio_canonical_tmap_ispe_box(&primary_ispe, &make_irot_box(3)).unwrap();
        assert_eq!(ispe_dimensions(&even).unwrap(), (4000, 3000));
        assert_eq!(ispe_dimensions(&odd).unwrap(), (4000, 3000));
    }

    #[test]
    fn grpl_altr_box() {
        let grpl = make_grpl_altr_box(100, 50, 1);
        assert!(grpl.len() > 8);
        assert_eq!(&grpl[4..8], b"grpl");
        // Should contain "altr" child
        assert!(grpl.windows(4).any(|w| w == b"altr"));
    }

    #[test]
    fn parse_multiple_boxes() {
        let mut data = Vec::new();
        // Box 1: ftyp
        write_u32be(12, &mut data);
        data.extend_from_slice(b"ftyp");
        data.extend_from_slice(b"xxxx");
        // Box 2: mdat (empty)
        write_u32be(8, &mut data);
        data.extend_from_slice(b"mdat");
        // Box 3: free
        write_u32be(16, &mut data);
        data.extend_from_slice(b"free");
        data.extend_from_slice(&[0u8; 8]);

        let boxes = parse_boxes(&data, 0, data.len());
        assert_eq!(boxes.len(), 3);
        assert_eq!(&boxes[0].btype, b"ftyp");
        assert_eq!(&boxes[1].btype, b"mdat");
        assert_eq!(&boxes[2].btype, b"free");
    }

    #[test]
    fn read_write_u32be() {
        let mut buf = Vec::new();
        write_u32be(0xDEAD_BEEF, &mut buf);
        assert_eq!(buf.len(), 4);
        assert_eq!(read_u32be(&buf, 0), 0xDEAD_BEEF);
    }

    #[test]
    fn read_write_u16be() {
        let mut buf = Vec::new();
        write_u16be(0xABCD, &mut buf);
        assert_eq!(buf.len(), 2);
        assert_eq!(read_u16be(&buf, 0), 0xABCD);
    }

    #[test]
    fn parse_pitm_v0() {
        // Version 0 pitm: version(1) flags(3) item_id(2)
        let mut payload = vec![0u8, 0, 0, 0];
        write_u16be(42, &mut payload);
        let box_bytes = make_box(b"pitm", &payload);
        let boxes = parse_boxes(&box_bytes, 0, box_bytes.len());
        let id = parse_pitm(&box_bytes, &boxes[0]);
        assert_eq!(id, 42);
    }

    #[test]
    fn parse_pitm_v1() {
        // Version 1 pitm: version(1) flags(3) item_id(4)
        let mut payload = vec![1u8, 0, 0, 0];
        write_u32be(4242, &mut payload);
        let box_bytes = make_box(b"pitm", &payload);
        let boxes = parse_boxes(&box_bytes, 0, box_bytes.len());
        let id = parse_pitm(&box_bytes, &boxes[0]);
        assert_eq!(id, 4242);
    }

    #[test]
    fn grid_box_structure() {
        let grid = make_grid_box(512, 512, 2, 2, 1024, 1024);
        assert!(&grid[4..8] == b"grid");
        // Compact payload: version(1)+flags(1)+rows_m1(1)+cols_m1(1)+w(2)+h(2) = 8 bytes
        let boxes = parse_boxes(&grid, 0, grid.len());
        assert_eq!(boxes[0].data_end - boxes[0].data_start, 8);
    }

    #[test]
    fn make_infe_contains_type() {
        let infe = make_infe_box(10, "tmap", 0);
        assert!(infe.windows(4).any(|w| w == b"tmap"));

        let infe = make_infe_box(11, "grid", 1);
        assert!(infe.windows(4).any(|w| w == b"grid"));
    }

    fn test_hvcc(chroma_format_idc: u8) -> Vec<u8> {
        let mut raw = vec![0u8; 25];
        raw[4..8].copy_from_slice(b"hvcC");
        raw[24] = chroma_format_idc;
        raw
    }

    fn test_iso_gainmap_meta(chroma_format_idc: u8) -> ParsedMeta {
        ParsedMeta {
            iloc_entries: Vec::new(),
            ipma_entries: vec![
                IpmaEntry {
                    item_id: 20,
                    associations: vec![(1, true)],
                },
                IpmaEntry {
                    item_id: 21,
                    associations: vec![(2, true)],
                },
            ],
            ipma_flags: 0,
            items: Vec::new(),
            refs: vec![
                IrefEntry {
                    rtype: "auxl".into(),
                    from: 20,
                    to: vec![1],
                },
                IrefEntry {
                    rtype: "dimg".into(),
                    from: 20,
                    to: vec![21],
                },
            ],
            props: vec![
                PropertyInfo {
                    index: 1,
                    ptype: "auxC".into(),
                    raw: AUX_C_BOX.to_vec(),
                },
                PropertyInfo {
                    index: 2,
                    ptype: "hvcC".into(),
                    raw: test_hvcc(chroma_format_idc),
                },
            ],
            primary_id: 1,
            pitm_version: 0,
            iinf_version: 0,
        }
    }

    #[test]
    fn detects_only_iso_gain_tiles_with_420_chroma() {
        assert!(has_lossy_iso_gainmap_420_in_meta(&test_iso_gainmap_meta(1)));
        assert!(!has_lossy_iso_gainmap_420_in_meta(&test_iso_gainmap_meta(
            3
        )));

        let mut only_primary_is_420 = test_iso_gainmap_meta(3);
        only_primary_is_420.ipma_entries.push(IpmaEntry {
            item_id: 1,
            associations: vec![(2, true)],
        });
        assert!(!has_lossy_iso_gainmap_420_in_meta(&only_primary_is_420));
    }

    #[test]
    fn detects_420_gain_tiles_referenced_by_tmap_without_auxl() {
        let mut meta = test_iso_gainmap_meta(1);
        meta.items = [(1, "grid"), (20, "grid"), (21, "hvc1"), (22, "tmap")]
            .into_iter()
            .map(|(item_id, itype)| ItemInfo {
                item_id,
                itype: itype.into(),
                flags: 0,
                raw_infe: Vec::new(),
            })
            .collect();
        meta.refs[0] = IrefEntry {
            rtype: "dimg".into(),
            from: 22,
            to: vec![1, 20],
        };
        assert!(has_lossy_iso_gainmap_420_in_meta(&meta));
    }

    #[test]
    fn make_mime_infe() {
        let infe = make_mime_infe_box(20, 1);
        assert!(infe.windows(4).any(|w| w == b"mime"));
        assert!(infe.windows(9).any(|w| w == b"hdrgm-xmp"));
    }
}
