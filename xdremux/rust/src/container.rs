use std::fmt::Write;

// ---------------------------------------------------------------------------
// Public types
// ---------------------------------------------------------------------------

/// Parsed result of container extraction.
#[derive(Debug, Clone)]
pub struct ExtractedLhdr {
    pub mode: String, // "lhdr" or "uhdr"
    pub meta_bytes: Vec<u8>,
    pub meta_floats: Vec<f32>,
    pub gainmap_use_base_color_space: bool,
    pub mask_data: Option<Vec<u8>>,
    pub gainmap_data: Option<Vec<u8>>,
    pub manifest_entries: Option<Vec<ManifestEntry>>,
}

#[derive(Debug, Clone)]
pub struct ManifestEntry {
    pub name: String,
    pub offset: u64,
    pub length: u64,
}

/// Which application wrote the private footer found at EOF.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PrivateTailKind {
    /// Camera capture main tail (`NUL + "jxrs" + u32`).
    CameraJxrs,
    /// Camera capture variant (`NUL + "jxrsq" + u32`).
    CameraJxrsq,
    /// Gallery "edit → save as new image" JPEG (`NUL + "wtmk" + u32`).
    GalleryWtmk,
}

impl PrivateTailKind {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::CameraJxrs => "jxrs",
            Self::CameraJxrsq => "jxrsq",
            Self::GalleryWtmk => "wtmk",
        }
    }
}

/// Validated Gallery `wtmk` footer/container bounds (PKJ110 / Gallery 17.31.12).
///
/// Observed layout: payload area + compact manifest JSON + `NUL + "wtmk"` +
/// little-endian `u32` whose value equals `manifest_length + 9`. Entries use
/// the same `{length,name,offset,version}` objects as camera tails, with
/// `offset` counted backwards from the manifest start. Gallery uses this tag
/// after editing a photo and saving it as a new JPEG; it is not a camera HEIC
/// `jxrs` tail and `filter.info` inside it is the retained capture baseline.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct GalleryWtmkFooter {
    pub footer_offset: usize,
    pub manifest_offset: usize,
    pub manifest_length: usize,
    pub footer_value: u32,
}

/// Family classification from the LHDR metadata.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Family {
    /// Early LHDR generation (x6)
    X6,
    /// Modern UHDR / LHDR v3+ (x7)
    X7,
}

impl Family {
    pub fn as_str(&self) -> &'static str {
        match self {
            Family::X6 => "x6",
            Family::X7 => "x7",
        }
    }
}

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

const QTI_MARKERS: &[&[u8]] = &[b"QTI Debug", b"QTI "];
const FLOAT_144_BYTES: [u8; 4] = 144.0_f32.to_le_bytes();

const JPEG_START: &[u8] = b"\xff\xd8\xff";
const JPEG_END: &[u8] = b"\xff\xd9";

const WATERMARK_AUXILIARY_ENTRY_NAMES: &[&str] = &[
    "color.space",
    "gr.effect.info",
    "master.mode.preset.info",
    "private.emptyspace",
];

const PORTRAIT_EDITING_ENTRY_NAMES: &[&str] = &[
    "crop.region",
    "front.depth",
    "front.depth.config",
    "front.hair.mask",
    "front.matter.info",
    "front.negevimg",
    "front.segment",
    "mesh.coord",
    "mesh.coord.config",
    // Gallery's color-palette re-edit uses the plaintext mask before
    // filter.info 5.2 and `portrait_mask_jpeg_crypt` from 5.2 on. The latter
    // is only XOR-obfuscated, so it must follow the same portrait policy.
    "portrait_mask_jpeg",
    "portrait_mask_jpeg_crypt",
    "rear.depth",
    "rear.depth.config",
    "rear.spotlight",
    "src.image",
    "src.image.block",
];

const PRIVATE_UHDR_ENTRY_NAMES: &[&str] = &["local.uhdr.gainmap.data", "local.uhdr.gainmap.info"];

/// Policy controlling which OPPO camera-tail entries are copied to output.
/// Values 0 through 9 mirror upstream `OppoCameraTail`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OppoCameraTail {
    Off,
    Watermark,
    Compact,
    Preserve,
    PreserveWithoutPortrait,
    PreserveWithoutPortraitOrPrivateHdr,
    PreserveWithoutPrivateUhdr,
    PreserveWithoutPrivateHdr,
    PreserveNoUhdr,
    PreserveNoHdr,
}

impl OppoCameraTail {
    /// FFI value that asks the library to select the legacy-compatible default.
    pub const AUTOMATIC: u8 = u8::MAX;

    pub const fn from_u8(value: u8) -> Option<Self> {
        match value {
            0 => Some(Self::Off),
            1 => Some(Self::Watermark),
            2 => Some(Self::Compact),
            3 => Some(Self::Preserve),
            4 => Some(Self::PreserveWithoutPortrait),
            5 => Some(Self::PreserveWithoutPortraitOrPrivateHdr),
            6 => Some(Self::PreserveWithoutPrivateUhdr),
            7 => Some(Self::PreserveWithoutPrivateHdr),
            8 => Some(Self::PreserveNoUhdr),
            9 => Some(Self::PreserveNoHdr),
            _ => None,
        }
    }

    /// Preserve the old default: clean ISO removes private HDR entries, while
    /// OPPO-compatible output retains the entire camera tail.
    pub const fn default_for_compat(oppo_compat: crate::exif::OppoCompat) -> Self {
        if oppo_compat.wants_oppo_compat() {
            Self::Preserve
        } else {
            Self::PreserveWithoutPrivateHdr
        }
    }

    pub const fn resolve(value: u8, oppo_compat: crate::exif::OppoCompat) -> Self {
        match Self::from_u8(value) {
            Some(mode) => mode,
            None => Self::default_for_compat(oppo_compat),
        }
    }
}

// ---------------------------------------------------------------------------
// Main entry point
// ---------------------------------------------------------------------------

/// Extract LHDR or UHDR metadata and mask/gainmap from a HEIC file.
pub fn extract_lhdr(path: &str) -> Result<ExtractedLhdr, String> {
    let data = std::fs::read(path).map_err(|e| format!("cannot read input: {e}"))?;
    extract_lhdr_from_bytes(&data)
}

/// Extract from in-memory bytes (for testing and FFI).
pub fn extract_lhdr_from_bytes(data: &[u8]) -> Result<ExtractedLhdr, String> {
    let (ext_start, ext) = find_extension_region(data)?;

    let manifest = parse_manifest(&ext);

    // Check for UHDR entries first
    if let Some((entries, json_start, _json_end)) = &manifest {
        let info_entry = entries.iter().find(|e| e.name == "local.uhdr.gainmap.info");
        let data_entry = entries.iter().find(|e| e.name == "local.uhdr.gainmap.data");
        if let (Some(info), Some(data_e)) = (info_entry, data_entry) {
            let info_start = (*json_start as i64 - info.offset as i64) as usize;
            let info_end = info_start + info.length as usize;
            if info_end <= ext.len() {
                let info_bytes = &ext[info_start..info_end];
                let info_floats = bytes_to_f32s(info_bytes);
                if info_floats.len() >= 20 {
                    let data_start = (*json_start as i64 - data_e.offset as i64) as usize;
                    let data_end = data_start + data_e.length as usize;
                    let gainmap_bytes = if data_end <= ext.len() {
                        Some(ext[data_start..data_end].to_vec())
                    } else {
                        None
                    };
                    return Ok(ExtractedLhdr {
                        mode: "uhdr".into(),
                        meta_bytes: info_bytes.to_vec(),
                        meta_floats: info_floats,
                        gainmap_use_base_color_space: true,
                        mask_data: None,
                        gainmap_data: gainmap_bytes,
                        manifest_entries: Some(entries.clone()),
                    });
                }
            }
        }
    }

    // Try float144 scan
    let result = extract_lhdr_meta_float144(&ext)
        .or_else(|| {
            // Fallback: manifest-based extraction
            extract_lhdr_meta_manifest(if ext_start == 0 { data } else { &ext })
        })
        .ok_or_else(|| "Failed to locate LHDR metadata block".to_string())?;

    let (meta_bytes, floats) = result;

    // Extract mask JPEG
    let mask_data = if let Some((entries, json_start, _json_end)) = &manifest {
        entries
            .iter()
            .find(|e| e.name == "local.hdr.linear.mask")
            .and_then(|mask_entry| {
                let mask_start = (*json_start as i64 - mask_entry.offset as i64) as usize;
                let mask_end = mask_start + mask_entry.length as usize;
                if mask_end <= ext.len() {
                    Some(ext[mask_start..mask_end].to_vec())
                } else {
                    None
                }
            })
    } else {
        find_jpeg_in_data(&ext, None)
    };

    Ok(ExtractedLhdr {
        mode: "lhdr".into(),
        meta_bytes: meta_bytes.to_vec(),
        meta_floats: floats,
        gainmap_use_base_color_space: true,
        mask_data,
        gainmap_data: None,
        manifest_entries: manifest.map(|m| m.0),
    })
}

/// Extract a named entry payload from the OPPO/FileExtendedContainer tail
/// manifest (e.g. "rear.depth", "rear.depth.config"). Payload offsets in the
/// manifest are relative to the manifest JSON start, counting backwards.
pub fn extract_tail_entry(data: &[u8], name: &str) -> Option<Vec<u8>> {
    let (_ext_start, ext) = find_extension_region(data).ok()?;
    let (entries, json_start, _json_end) = parse_manifest(ext)?;
    let entry = entries.iter().find(|e| e.name == name)?;
    let start = (json_start as i64 - entry.offset as i64) as usize;
    let end = start.checked_add(entry.length as usize)?;
    if end > ext.len() {
        return None;
    }
    Some(ext[start..end].to_vec())
}

/// List the tail entry names present in the manifest (diagnostics).
pub fn tail_entry_names(data: &[u8]) -> Vec<String> {
    let Ok((_ext_start, ext)) = find_extension_region(data) else {
        return Vec::new();
    };
    match parse_manifest(ext) {
        Some((entries, _, _)) => entries.into_iter().map(|e| e.name).collect(),
        None => Vec::new(),
    }
}

/// The tail manifest as `(name, payload length)` pairs, in manifest order.
pub fn tail_entries(data: &[u8]) -> Vec<(String, u64)> {
    let Ok((_ext_start, ext)) = find_extension_region(data) else {
        return Vec::new();
    };
    match parse_manifest(ext) {
        Some((entries, _, _)) => entries.into_iter().map(|e| (e.name, e.length)).collect(),
        None => Vec::new(),
    }
}

// ---------------------------------------------------------------------------
// Extension region discovery
// ---------------------------------------------------------------------------

/// Extract the complete OPPO/QTI/FileExtendedContainer tail bytes from a
/// source HEIC file. Returns `None` if no extension region is found.
///
/// The policy supports compact watermark-only tails, portrait-editing removal,
/// private-HDR removal, and full preservation. `Off` removes the tail.
pub fn get_oppo_tail(data: &[u8], policy: OppoCameraTail) -> Option<Vec<u8>> {
    let tail_start = find_qti_box_start(data)?;
    let raw_tail = &data[tail_start..];
    apply_oppo_tail_policy(raw_tail, policy)
}

/// Preserve the OPPO container wrappers while disabling display-time recipes.
/// Rebuilding a filtered tail would drop the vendor's outer FileExtendedContainer
/// boxes, so this path neutralizes only their manifest names in place.
pub fn get_oppo_tail_without_display_adjustments(data: &[u8]) -> Option<Vec<u8>> {
    let tail_start = find_qti_box_start(data)?;
    let raw_tail = &data[tail_start..];
    let mut tail = raw_tail.to_vec();
    let names = [
        "filter.info",
        "filtEr.info",
        "basictone.info",
        "basictone.vig.table",
        "master.mode.preset.info",
        "hdr.transform.data",
        "local.uhdr.gainmap.data",
        "local.uhdr.gainmap.info",
    ];
    neutralize_named_tail_entries(&mut tail, &names)?;
    Some(tail)
}

/// Keep the donor watermark/container and local HDR payload, but disable
/// only display recipes that would recolor an already-rendered returned raster.
pub fn get_oppo_tail_without_display_filter_keep_local(data: &[u8]) -> Option<Vec<u8>> {
    let tail_start = find_qti_box_start(data)?;
    let raw_tail = &data[tail_start..];
    let mut tail = raw_tail.to_vec();
    let names = [
        "filter.info",
        "filtEr.info",
        "basictone.info",
        "basictone.vig.table",
        "master.mode.preset.info",
    ];
    neutralize_named_tail_entries(&mut tail, &names)?;
    Some(tail)
}

/// Keep the donor watermark/container and HDR transform, but disable only
/// display recipes that would recolor an already-rendered returned raster.
pub fn get_oppo_tail_without_display_filter(data: &[u8]) -> Option<Vec<u8>> {
    let tail_start = find_qti_box_start(data)?;
    let raw_tail = &data[tail_start..];
    let mut tail = raw_tail.to_vec();
    let names = [
        "filter.info",
        "filtEr.info",
        "basictone.info",
        "basictone.vig.table",
        "master.mode.preset.info",
        "local.uhdr.gainmap.data",
        "local.uhdr.gainmap.info",
    ];
    neutralize_named_tail_entries(&mut tail, &names)?;
    Some(tail)
}

/// Remove an existing OPPO/FileExtendedContainer footer from a returned
/// photo. The returned Apple file may already contain a stale footer, so a
/// writeback must never append a second competing manifest.
pub fn strip_oppo_tail(data: &[u8]) -> Vec<u8> {
    find_qti_box_start(data)
        .map(|start| data[..start].to_vec())
        .unwrap_or_else(|| data.to_vec())
}

/// Return whether the file contains the manifest entries used by OPPO's
/// visible watermark and its layout metadata.
pub fn has_watermark_entries(data: &[u8]) -> bool {
    tail_entry_names(data)
        .iter()
        .any(|name| name == "watermark" || name.starts_with("watermark."))
}

/// Return whether the camera rendered a watermark into the picture, which is
/// what a writeback has to restore. `watermark.device` alone does not say so:
/// it only names the phone, and Find X10 originals shot with the watermark off
/// carry it with no other watermark entry and no frame in the pixels.
pub fn has_rendered_watermark(data: &[u8]) -> bool {
    tail_entry_names(data).iter().any(|name| {
        name == "watermark" || (name.starts_with("watermark.") && name != "watermark.device")
    })
}

/// Disable Apple's display-time filter recipe after raster watermark restore.
///
/// Photos may keep the returned edit recipe in an Exif/XMP JSON payload even
/// after its rendered primary image has been replaced. If that recipe remains
/// named `filter`, Photos applies it again to the newly restored watermark.
/// Rename the JSON key and OPPO manifest entry in place so the already-rendered
/// pixels are preserved without changing ISOBMFF item offsets or lengths. This
/// is intentionally limited to the exact metadata forms and leaves ordinary
/// text values untouched.
pub fn disable_apple_filter_recipe(data: &mut [u8]) -> usize {
    const FILTER_KEY: &[u8] = b"\"filter\"";
    const DISABLED_KEY: &[u8] = b"\"filtEr\"";
    const FILTER_ENTRY: &[u8] = b"\"name\":\"filter.info\"";
    const DISABLED_ENTRY: &[u8] = b"\"name\":\"filtEr.info\"";
    let mut replacements = 0;
    let mut offset = 0;
    while let Some(relative) = data[offset..]
        .windows(FILTER_KEY.len())
        .position(|window| window == FILTER_KEY)
    {
        let start = offset + relative;
        let mut cursor = start + FILTER_KEY.len();
        while data
            .get(cursor)
            .is_some_and(|byte| byte.is_ascii_whitespace())
        {
            cursor += 1;
        }
        if data.get(cursor) == Some(&b':') {
            data[start..start + FILTER_KEY.len()].copy_from_slice(DISABLED_KEY);
            replacements += 1;
        }
        offset = start + FILTER_KEY.len();
    }
    offset = 0;
    while let Some(relative) = data[offset..]
        .windows(FILTER_ENTRY.len())
        .position(|window| window == FILTER_ENTRY)
    {
        let start = offset + relative;
        data[start..start + FILTER_ENTRY.len()].copy_from_slice(DISABLED_ENTRY);
        replacements += 1;
        offset = start + FILTER_ENTRY.len();
    }
    replacements
}

/// Calculate the complete bottom canvas reserved for OPPO's visible watermark.
/// The config stores the watermark image size and its horizontal/vertical
/// insets as little-endian u32 values at offsets 4, 8, 12 and 16.
pub fn watermark_canvas_rect(
    data: &[u8],
    image_width: u32,
    image_height: u32,
) -> Result<(u32, u32, u32, u32), String> {
    let watermark =
        extract_tail_entry(data, "watermark").ok_or("OPPO watermark payload is missing")?;
    let config =
        extract_tail_entry(data, "watermark.config").ok_or("OPPO watermark config is missing")?;
    if config.len() < 20 || watermark.len() < 24 {
        return Err("OPPO watermark payload or config is truncated".into());
    }
    if watermark[..8] != [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
        || &watermark[12..16] != b"IHDR"
    {
        return Err("OPPO watermark is not a PNG payload".into());
    }
    let png_width = read_u32_be(&watermark, 16);
    let png_height = read_u32_be(&watermark, 20);
    let configured_width = read_u32_le(&config, 4);
    let configured_height = read_u32_le(&config, 8);
    let side_inset = read_u32_le(&config, 12);
    let vertical_inset = read_u32_le(&config, 16);
    if png_width != configured_width
        || png_height != configured_height
        || configured_width.saturating_add(side_inset.saturating_mul(2)) != image_width
        || configured_height.saturating_add(vertical_inset.saturating_mul(2)) > image_height
    {
        return Err("OPPO watermark geometry does not match image dimensions".into());
    }
    let canvas_height = configured_height + vertical_inset * 2;
    Ok((0, image_height - canvas_height, image_width, canvas_height))
}

/// Styles whose `watermark.master.params` end block has been checked against
/// camera originals: 14, 1 and 20 of them.
const FRAMED_WATERMARK_STYLES: [&[u8]; 3] = [
    b"hassel_style_1",
    b"hassel_style_4",
    b"hassel_style_master_mode_1",
];

/// Picture rectangle inside a framed primary, `(x, y, width, height)`: the
/// part of the image that is photograph, with the baked-in frame around it.
/// `None` when the file has no `watermark.master.params`, the style is not one
/// of the checked ones, or the stored geometry does not fit the image.
pub fn watermark_frame_picture_rect(
    data: &[u8],
    image_width: u32,
    image_height: u32,
) -> Option<(u32, u32, u32, u32)> {
    let params = extract_tail_entry(data, "watermark.master.params")?;
    frame_picture_rect_in_params(&params, &FRAMED_WATERMARK_STYLES, image_width, image_height)
}

/// Read the picture rectangle, `(x, y, width, height)`, from the 14
/// little-endian floats that end `watermark.master.params`: the part of a
/// framed primary that is photograph. Only the styles in `styles` are read.
///
/// Floats 6 to 9 are the corners of the picture in the primary frame (left,
/// top, right, bottom). The rest of the block is checked against them: float
/// 0 is the bottom edge (two rows lower in one `hassel_style_1` original),
/// float 1 lies between the right edge and the image width (one column short
/// of the edge in some files), float 2 is the primary height, floats 3 and 4
/// are zero and float 5 is all ones.
/// See docs/formats/oppo-watermark.md §4.3.
pub(crate) fn frame_picture_rect_in_params(
    params: &[u8],
    styles: &[&[u8]],
    image_width: u32,
    image_height: u32,
) -> Option<(u32, u32, u32, u32)> {
    if params.len() < 80 || params.get(..4) != Some(&1f32.to_le_bytes()) {
        return None;
    }
    // The style id is a NUL-padded string in bytes 4..68.
    let style = params.get(4..68)?.split(|&byte| byte == 0).next()?;
    if !styles.contains(&style) {
        return None;
    }
    let origin = params.len() - 56;
    if params.get(origin + 20..origin + 24) != Some(&[0xff; 4]) {
        return None;
    }
    let integer = |word: usize| -> Option<u32> {
        let bytes = params.get(origin + word * 4..origin + word * 4 + 4)?;
        let value = f32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
        (value.is_finite() && (0.0..=1_000_000.0).contains(&value) && value.fract() == 0.0)
            .then_some(value as u32)
    };
    let (left, top, right, bottom) = (integer(6)?, integer(7)?, integer(8)?, integer(9)?);
    let (below, beside) = (integer(0)?, integer(1)?);
    if below < bottom
        || below > bottom + 2
        || beside + 1 < right
        || beside > image_width
        || integer(2)? != image_height
        || integer(3)? != 0
        || integer(4)? != 0
        || right > image_width
        || bottom > image_height
    {
        return None;
    }
    let width = right.checked_sub(left)?;
    let height = bottom.checked_sub(top)?;
    // A frame leaves most of the image to the picture, and keeps some of it.
    if width < image_width / 2
        || height < image_height / 2
        || (width == image_width && height == image_height)
    {
        return None;
    }
    Some((left, top, width, height))
}

/// Return the actual PNG overlay rectangle inside the reserved watermark
/// canvas: `(x, y, width, height)`. Unlike `watermark_canvas_rect`, this
/// excludes the transparent/configured insets and is suitable for a pixel
/// mask, so callers do not overwrite the edited background around the text.
pub fn watermark_overlay_rect(
    data: &[u8],
    image_width: u32,
    image_height: u32,
) -> Result<(u32, u32, u32, u32), String> {
    let watermark =
        extract_tail_entry(data, "watermark").ok_or("OPPO watermark payload is missing")?;
    let config =
        extract_tail_entry(data, "watermark.config").ok_or("OPPO watermark config is missing")?;
    if config.len() < 20 || watermark.len() < 24 {
        return Err("OPPO watermark payload or config is truncated".into());
    }
    let png_width = read_u32_be(&watermark, 16);
    let png_height = read_u32_be(&watermark, 20);
    let configured_width = read_u32_le(&config, 4);
    let configured_height = read_u32_le(&config, 8);
    let side_inset = read_u32_le(&config, 12);
    let vertical_inset = read_u32_le(&config, 16);
    if png_width != configured_width
        || png_height != configured_height
        || configured_width.saturating_add(side_inset.saturating_mul(2)) != image_width
        || configured_height.saturating_add(vertical_inset.saturating_mul(2)) > image_height
    {
        return Err("OPPO watermark geometry does not match image dimensions".into());
    }
    Ok((
        side_inset,
        image_height - configured_height - vertical_inset * 2 + vertical_inset,
        png_width,
        png_height,
    ))
}

/// Find the start of the QTI box in the data. Returns the absolute offset
/// of the 4-byte size header preceding the QTI marker.
///
/// The QTI box only exists in OPPO camera HEIF files. A JPEG source never has
/// one: its private tail is a camera `jxrs` or a Gallery `wtmk` project, and
/// both describe the JPEG's own pixels, so neither may be carried into a
/// converted HEIC. Refusing JPEG here also keeps a chance "QTI " byte run in
/// compressed data or EXIF/XMP from being taken for a tail start.
fn find_qti_box_start(data: &[u8]) -> Option<usize> {
    if data.starts_with(JPEG_START) {
        return None;
    }
    for marker in QTI_MARKERS {
        if let Some(pos) = data.windows(marker.len()).position(|w| w == *marker) {
            if pos >= 4 {
                return Some(pos - 4);
            }
        }
    }
    None
}

/// Apply a camera-tail policy to a raw source tail.
fn apply_oppo_tail_policy(tail: &[u8], policy: OppoCameraTail) -> Option<Vec<u8>> {
    match policy {
        OppoCameraTail::Off => return None,
        OppoCameraTail::Preserve => return Some(tail.to_vec()),
        OppoCameraTail::PreserveNoUhdr | OppoCameraTail::PreserveNoHdr => {
            return neutralize_oppo_tail_entries(tail, policy)
        }
        OppoCameraTail::Watermark
        | OppoCameraTail::Compact
        | OppoCameraTail::PreserveWithoutPortrait
        | OppoCameraTail::PreserveWithoutPortraitOrPrivateHdr
        | OppoCameraTail::PreserveWithoutPrivateUhdr
        | OppoCameraTail::PreserveWithoutPrivateHdr => {}
    }

    let (entries, json_start, _json_end) = parse_manifest(tail)?;
    let mut kept: Vec<(usize, &ManifestEntry)> = entries
        .iter()
        .filter(|entry| should_preserve_oppo_tail_entry(&entry.name, policy))
        .filter_map(|entry| {
            let source_start = json_start.checked_sub(entry.offset as usize)?;
            let source_end = source_start.checked_add(entry.length as usize)?;
            (source_end <= tail.len()).then_some((source_start, entry))
        })
        .collect();
    if kept.is_empty() {
        return None;
    }
    kept.sort_by_key(|(source_start, _)| *source_start);

    // Rebuild payload: kept entry bytes + new manifest + vendor footer.
    let mut payload = Vec::new();
    let mut offsets_from_start: Vec<usize> = Vec::new();
    let mut emptyspace_pos: Option<usize> = None;
    for (source_start, entry) in &kept {
        let start_in_payload = payload.len();
        let end = source_start + entry.length as usize;
        payload.extend_from_slice(&tail[*source_start..end]);
        if entry.name == "private.emptyspace" && entry.length == 4 {
            emptyspace_pos = Some(start_in_payload);
        }
        offsets_from_start.push(start_in_payload);
    }

    let payload_length = payload.len();
    // The manifest offset is measured backwards from its own start, matching
    // OPPO's `jsonStart - entry.offset` lookup convention.
    let mut manifest = String::from("[");
    for (i, (start_in_payload, (_, entry))) in offsets_from_start.iter().zip(&kept).enumerate() {
        if i > 0 {
            manifest.push(',');
        }
        let offset = payload_length - *start_in_payload;
        write!(
            &mut manifest,
            r#"{{"length":{},"name":"{}","offset":{},"version":1}}"#,
            entry.length, entry.name, offset
        )
        .unwrap();
    }
    manifest.push(']');
    let manifest_bytes = manifest.as_bytes();
    payload.extend_from_slice(manifest_bytes);
    payload.push(0); // null before footer

    // Footer is NUL + vendor tag + manifest length, just as in source tails.
    let footer_size = (manifest_bytes.len() + 9) as u32;
    payload.extend_from_slice(b"jxrs");
    payload.extend_from_slice(&footer_size.to_le_bytes());

    // `private.emptyspace` stores the big-endian total length of the `jxrs`
    // region so standard ISOBMFF readers can skip it as one top-level box.
    if let Some(pos) = emptyspace_pos {
        let remaining = payload.len().checked_sub(pos)?;
        let total_len = u32::try_from(remaining).ok()?;
        payload[pos..pos + 4].copy_from_slice(&total_len.to_be_bytes());
    }

    Some(payload)
}

fn neutralize_oppo_tail_entries(tail: &[u8], policy: OppoCameraTail) -> Option<Vec<u8>> {
    let names: Vec<String> = parse_manifest(tail)?
        .0
        .into_iter()
        .filter(|entry| should_neutralize_oppo_tail_entry(&entry.name, policy))
        .map(|entry| entry.name)
        .collect();
    let mut result = tail.to_vec();
    neutralize_named_tail_entries(&mut result, &names)?;
    Some(result)
}

fn neutralize_named_tail_entries<S: AsRef<str>>(tail: &mut [u8], names: &[S]) -> Option<()> {
    let (_, json_start, json_end) = parse_manifest(tail)?;
    for name in names {
        let name_bytes = name.as_ref().as_bytes();
        if let Some(relative) = tail[json_start..json_end]
            .windows(name_bytes.len())
            .position(|window| window == name_bytes)
        {
            tail[json_start + relative] = b'x';
        }
    }
    Some(())
}

/// Mirror of upstream `shouldPreserveOppoCameraTailEntry`.
fn should_preserve_oppo_tail_entry(name: &str, policy: OppoCameraTail) -> bool {
    match policy {
        OppoCameraTail::Off => false,
        OppoCameraTail::Watermark => {
            name.starts_with("watermark.") || WATERMARK_AUXILIARY_ENTRY_NAMES.contains(&name)
        }
        OppoCameraTail::Compact => {
            should_preserve_oppo_tail_entry(name, OppoCameraTail::Watermark)
                || PORTRAIT_EDITING_ENTRY_NAMES.contains(&name)
                || matches!(name, "hdr.transform.data" | "src.local.hdr.linear.mask")
        }
        OppoCameraTail::PreserveWithoutPortrait => !PORTRAIT_EDITING_ENTRY_NAMES.contains(&name),
        OppoCameraTail::PreserveWithoutPortraitOrPrivateHdr => {
            !PORTRAIT_EDITING_ENTRY_NAMES.contains(&name) && !is_private_hdr_tail_entry(name)
        }
        OppoCameraTail::PreserveWithoutPrivateUhdr => !PRIVATE_UHDR_ENTRY_NAMES.contains(&name),
        OppoCameraTail::PreserveWithoutPrivateHdr => !is_private_hdr_tail_entry(name),
        OppoCameraTail::Preserve
        | OppoCameraTail::PreserveNoUhdr
        | OppoCameraTail::PreserveNoHdr => true,
    }
}

fn should_neutralize_oppo_tail_entry(name: &str, policy: OppoCameraTail) -> bool {
    match policy {
        OppoCameraTail::PreserveNoUhdr => PRIVATE_UHDR_ENTRY_NAMES.contains(&name),
        OppoCameraTail::PreserveNoHdr => is_private_hdr_tail_entry(name),
        _ => false,
    }
}

fn is_private_hdr_tail_entry(name: &str) -> bool {
    PRIVATE_UHDR_ENTRY_NAMES.contains(&name)
        || name.starts_with("hdr.")
        || name.starts_with("local.hdr.")
        || name.starts_with("src.local.hdr.")
}

/// Locate the OPPO extension region in the HEIC file.
///
/// Returns `(ext_start, extension_bytes)` where `ext_start` is the absolute
/// offset within `data` and `extension_bytes` is a slice of `data` starting
/// at that offset.
fn find_extension_region(data: &[u8]) -> Result<(usize, &[u8]), String> {
    // Gallery-edited JPEG: validate the real footer before the generic QTI /
    // camera-tail scans. A JPEG has no JXRS/QTI capture region.
    if gallery_wtmk_footer(data).is_some() {
        return Ok((0, data));
    }

    // Try QTI marker first
    if let Ok(ext_start) = find_extension_start(data) {
        return Ok((ext_start, &data[ext_start..]));
    }

    // No QTI marker — locate container header by scanning backward
    let footer_pos = data
        .windows(6)
        .rposition(|w| w == b"\x00jxrsq")
        .or_else(|| data.windows(5).rposition(|w| w == b"\x00jxrs"));

    if let Some(footer_pos) = footer_pos {
        let scan_start = footer_pos.saturating_sub(8192);
        let json_end = data[..footer_pos].iter().rposition(|&b| b == b']');
        if let Some(json_end) = json_end {
            if json_end >= scan_start {
                let json_start = data[..json_end].iter().rposition(|&b| b == b'[');
                if let Some(json_start) = json_start {
                    if json_start >= scan_start
                        && json_start + 1 < json_end
                        && data[json_start] == b'['
                        && data[json_start + 1] == b'{'
                    {
                        // Scan ISOBMFF boxes to find extension region
                        let known_types: &[&[u8]] = &[b"ftyp", b"meta", b"free", b"mdat", b"QTI "];
                        let mut pos = 0usize;
                        let ext_start = loop {
                            if pos + 8 > data.len() {
                                break 0usize;
                            }
                            let box_size = read_u32_be(data, pos) as usize;
                            let box_type = &data[pos + 4..pos + 8];
                            if box_size < 8 || pos + box_size > data.len() {
                                break 0;
                            }
                            if !known_types.contains(&box_type) {
                                break pos;
                            }
                            pos += box_size;
                        };
                        let ext = if ext_start > 0 && ext_start + 2168 < data.len() {
                            &data[ext_start + 2168..]
                        } else {
                            data
                        };
                        return Ok((ext_start, ext));
                    }
                }
            }
        }
    }

    // Last resort: treat whole file as extension region
    Ok((0, data))
}

/// Find the start of the OPPO extension region via QTI Debug marker.
///
/// The size header preceding the marker must be plausible (in-bounds and a
/// sensible box length); otherwise a `QTI ` sequence inside compressed or
/// embedded data (e.g. the HDR container in a camera JPEG) would be misread
/// as an extension header and produce an out-of-range slice.
fn find_extension_start(data: &[u8]) -> Result<usize, String> {
    for marker in QTI_MARKERS {
        if let Some(pos) = data.windows(marker.len()).position(|w| w == *marker) {
            if pos >= 4 {
                let box_start = pos - 4;
                let box_size = read_u32_be(data, box_start) as usize;
                if box_size >= 8
                    && box_size <= 100_000_000
                    && box_start
                        .checked_add(box_size)
                        .is_some_and(|end| end <= data.len())
                {
                    return Ok(box_start + box_size);
                }
            }
        }
    }
    Err("QTI extension marker not found".into())
}

// ---------------------------------------------------------------------------
// Manifest parsing
// ---------------------------------------------------------------------------

const GALLERY_WTMK_TAG: &[u8] = b"wtmk";
const WTMK_FOOTER_LEN: usize = 1 + GALLERY_WTMK_TAG.len() + 4;

/// Parse a Gallery JPEG's `NUL + "wtmk" + u32 LE` footer and exact manifest.
///
/// The footer length value must equal manifest bytes plus the 9-byte footer.
/// The manifest slice must be valid JSON with at least one named entry and
/// each entry's backward offset/length must point inside the bytes before the
/// manifest. This intentionally does not use substring searches: `wtmk` is
/// only accepted when both the four-byte tag and length accounting validate.
pub fn gallery_wtmk_footer(data: &[u8]) -> Option<GalleryWtmkFooter> {
    // The only verified carrier is JPEG from Gallery "save as new image".
    if !data.starts_with(&[0xff, 0xd8]) || data.len() <= WTMK_FOOTER_LEN + 2 {
        return None;
    }
    let footer_offset = data.len() - WTMK_FOOTER_LEN;
    let footer = &data[footer_offset..];
    if footer[0] != 0 || &footer[1..1 + GALLERY_WTMK_TAG.len()] != GALLERY_WTMK_TAG {
        return None;
    }
    let footer_value = u32::from_le_bytes([footer[5], footer[6], footer[7], footer[8]]);
    let manifest_length = (footer_value as usize).checked_sub(WTMK_FOOTER_LEN)?;
    let manifest_offset = footer_offset.checked_sub(manifest_length)?;
    let raw = &data[manifest_offset..footer_offset];
    if raw.len() < 2 || raw.first() != Some(&b'[') || raw.last() != Some(&b']') {
        return None;
    }
    let json = std::str::from_utf8(raw).ok()?;
    let entries = parse_manifest_json(json)?;
    if entries.is_empty() {
        return None;
    }
    for entry in &entries {
        let start = (manifest_offset as u64).checked_sub(entry.offset)? as usize;
        let end = start.checked_add(entry.length as usize)?;
        if start < 2 || end > manifest_offset {
            return None;
        }
    }
    Some(GalleryWtmkFooter {
        footer_offset,
        manifest_offset,
        manifest_length,
        footer_value,
    })
}

/// Which validated private footer, if any, is present at EOF.
pub fn private_tail_kind(data: &[u8]) -> Option<PrivateTailKind> {
    if gallery_wtmk_footer(data).is_some() {
        return Some(PrivateTailKind::GalleryWtmk);
    }
    if data.windows(6).rposition(|w| w == b"\x00jxrsq").is_some() {
        return Some(PrivateTailKind::CameraJxrsq);
    }
    if data.windows(5).rposition(|w| w == b"\x00jxrs").is_some() {
        return Some(PrivateTailKind::CameraJxrs);
    }
    None
}

/// Extract one named payload from a Gallery-edited `wtmk` JPEG.
///
/// `None` for either an invalid footer or a missing/out-of-area entry.
pub fn extract_gallery_wtmk_entry(data: &[u8], name: &str) -> Option<Vec<u8>> {
    let footer = gallery_wtmk_footer(data)?;
    let entries = parse_manifest(&data[footer.manifest_offset..footer.footer_offset])?.0;
    let entry = entries.iter().find(|entry| entry.name == name)?;
    let payload_length = footer.manifest_offset;
    let start = payload_length.checked_sub(entry.offset as usize)?;
    let end = start.checked_add(entry.length as usize)?;
    (start >= 2 && end <= payload_length).then(|| data[start..end].to_vec())
}

/// Parse JSON manifest from the extension region tail.
///
/// Returns `(entries, json_start_offset, json_end_offset)` or `None`.
fn parse_manifest(data: &[u8]) -> Option<(Vec<ManifestEntry>, usize, usize)> {
    if let Some(footer) = gallery_wtmk_footer(data) {
        let entries = parse_manifest_json(
            std::str::from_utf8(&data[footer.manifest_offset..footer.footer_offset]).ok()?,
        )?;
        return Some((entries, footer.manifest_offset, footer.footer_offset));
    }
    let json_start = data.windows(2).rposition(|w| w == b"[{")?;
    let json_end = data[json_start..].iter().position(|&b| b == b']')? + json_start;

    let json_str = std::str::from_utf8(&data[json_start..=json_end]).ok()?;
    let entries = parse_manifest_json(json_str)?;

    Some((entries, json_start, json_end + 1))
}

/// Minimal JSON array-of-objects parser for the manifest format.
///
/// The manifest is always `[{"name":"...","offset":N,"length":N}, ...]`.
/// We parse it by hand to avoid a serde_json dependency at this stage.
fn parse_manifest_json(json: &str) -> Option<Vec<ManifestEntry>> {
    let json = json.trim();
    let inner = json.strip_prefix('[')?.strip_suffix(']')?.trim();
    if inner.is_empty() {
        return Some(Vec::new());
    }

    let mut entries = Vec::new();
    let mut depth = 0;
    let mut obj_start = 0;

    for (i, ch) in inner.char_indices() {
        match ch {
            '{' => {
                if depth == 0 {
                    obj_start = i;
                }
                depth += 1;
            }
            '}' => {
                depth -= 1;
                if depth == 0 {
                    let obj_str = &inner[obj_start..=i];
                    if let Some(entry) = parse_one_manifest_entry(obj_str) {
                        entries.push(entry);
                    }
                }
            }
            _ => {}
        }
    }

    Some(entries)
}

fn parse_one_manifest_entry(obj: &str) -> Option<ManifestEntry> {
    let mut name = None;
    let mut offset = None;
    let mut length = None;

    let mut pos = 0;
    let bytes = obj.as_bytes();

    while pos < bytes.len() {
        // Skip to next quote — break if no more keys to parse
        let next = bytes[pos..].iter().position(|&b| b == b'"');
        if next.is_none() {
            break;
        }
        pos = next.unwrap() + pos;
        let key_start = pos + 1;
        let key_end = bytes[key_start..].iter().position(|&b| b == b'"')? + key_start;
        let key = std::str::from_utf8(&bytes[key_start..key_end]).ok()?;
        pos = key_end + 1;

        // Skip colon
        pos = bytes[pos..].iter().position(|&b| b == b':')? + pos + 1;

        // Skip whitespace
        while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
            pos += 1;
        }

        match key {
            "name" => {
                if bytes[pos] == b'"' {
                    let val_start = pos + 1;
                    let val_end = bytes[val_start..].iter().position(|&b| b == b'"')? + val_start;
                    name = Some(
                        std::str::from_utf8(&bytes[val_start..val_end])
                            .ok()?
                            .to_string(),
                    );
                    pos = val_end + 1;
                }
            }
            "offset" | "length" => {
                let val_end = bytes[pos..]
                    .iter()
                    .position(|&b| b == b',' || b == b'}' || b == b']' || b.is_ascii_whitespace())
                    .unwrap_or(bytes.len() - pos);
                let val_str = std::str::from_utf8(&bytes[pos..pos + val_end]).ok()?;
                let val: u64 = val_str.parse().ok()?;
                if key == "offset" {
                    offset = Some(val);
                } else {
                    length = Some(val);
                }
                pos += val_end;
            }
            _ => {
                // Skip unknown values
                if bytes[pos] == b'"' {
                    let val_end = bytes[pos + 1..].iter().position(|&b| b == b'"')? + pos + 2;
                    pos = val_end;
                } else {
                    let val_end = bytes[pos..]
                        .iter()
                        .position(|&b| b == b',' || b == b'}')
                        .unwrap_or(bytes.len() - pos);
                    pos += val_end;
                }
            }
        }

        // Skip trailing comma
        while pos < bytes.len() && (bytes[pos].is_ascii_whitespace() || bytes[pos] == b',') {
            pos += 1;
        }
    }

    match (name, offset, length) {
        (Some(n), Some(o), Some(l)) => Some(ManifestEntry {
            name: n,
            offset: o,
            length: l,
        }),
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// LHDR metadata extraction
// ---------------------------------------------------------------------------

/// Score a 36-float candidate for LHDR metadata validity.
fn score_lhdr_meta(floats: &[f32]) -> i32 {
    let mut score = 0;
    if (floats[2] - 144.0).abs() < 0.01 {
        score += 5;
    }
    if (floats[5] + 1.0).abs() < 0.01 {
        score += 3;
    }
    if (floats[18] - 10.0).abs() < 0.01 {
        score += 2;
    }
    if (floats[19] - 6.0).abs() < 0.01 {
        score += 2;
    }
    if (2.0..=5.0).contains(&floats[0]) {
        score += 2;
    }
    if (0.0..=2000.0).contains(&floats[29]) {
        score += 1;
    }
    score
}

/// Scan for 144-byte LHDR metadata block using the float144 sentinel.
///
/// Minimum plausibility score for a float144 LHDR metadata candidate.
///
/// A genuine OPPO LHDR block scores ~15: every field occupies its expected
/// range (f0 ≈ 2-5, f2 == 144, f5 == -1, f18 == 10, f19 == 6, f29 ∈ 0-2000).
/// A false positive in compressed data typically only matches f2 == 144
/// (the sentinel itself) and scores 5-6. Requiring 10 keeps the whole-file
/// fallback path from misclassifying plain HEICs as LHDR.
const MIN_FLOAT144_SCORE: i32 = 10;

fn extract_lhdr_meta_float144(data: &[u8]) -> Option<(Vec<u8>, Vec<f32>)> {
    let mut best: Option<(Vec<u8>, Vec<f32>)> = None;
    let mut best_sc = 0;
    let mut off = 0;

    while let Some(hit) = data[off..].windows(4).position(|w| w == FLOAT_144_BYTES) {
        let hit = off + hit;
        let start = hit.wrapping_sub(8);
        if start + 144 <= data.len() {
            let floats = bytes_to_f32s(&data[start..start + 144]);
            if floats.len() == 36 && plausible_lhdr_meta(&floats) {
                let sc = score_lhdr_meta(&floats);
                if sc >= MIN_FLOAT144_SCORE && sc > best_sc {
                    best_sc = sc;
                    best = Some((data[start..start + 144].to_vec(), floats));
                }
            }
        }
        off = hit + 1;
        if off >= data.len() {
            break;
        }
    }
    best
}

/// Reject a candidate whose fields contradict the LHDR block layout even if
/// individual scoring rules happen to match. `f5` is the first channel's
/// display-ratio-max; it is -1.0 in every known OPPO LHDR sample. Compressed
/// data that collides with the 144.0 sentinel almost never satisfies this,
/// so it acts as a second line of defense behind the score threshold.
fn plausible_lhdr_meta(floats: &[f32]) -> bool {
    if floats.len() < 36 {
        return false;
    }
    // f5 is the -1 sentinel that distinguishes genuine LHDR blocks; a
    // candidate lacking it is not OPPO LHDR.
    (floats[5] + 1.0).abs() < 0.01
}

/// Extract LHDR meta via manifest offset calculation.
fn extract_lhdr_meta_manifest(data: &[u8]) -> Option<(Vec<u8>, Vec<f32>)> {
    let (entries, json_start, _json_end) = parse_manifest(data)?;
    for entry in &entries {
        if entry.name == "local.hdr.meta.data" && entry.length >= 144 {
            let phys = json_start.checked_sub(entry.offset as usize)?;
            if phys + 144 <= data.len() {
                let floats = bytes_to_f32s(&data[phys..phys + 144]);
                if floats.len() == 36 && (2.0..=5.0).contains(&floats[0]) {
                    return Some((data[phys..phys + 144].to_vec(), floats));
                }
            }
        }
    }
    None
}

// ---------------------------------------------------------------------------
// JPEG scanner
// ---------------------------------------------------------------------------

/// Find a JPEG blob in raw bytes, optionally matching a target length.
fn find_jpeg_in_data(data: &[u8], target_length: Option<usize>) -> Option<Vec<u8>> {
    let mut pos = 0;
    while let Some(hit) = data[pos..].windows(3).position(|w| w == JPEG_START) {
        let hit = pos + hit;
        let search_start = hit + 3;
        if let Some(end_rel) = data[search_start..].windows(2).position(|w| w == JPEG_END) {
            let end = search_start + end_rel + 2;
            let blob = &data[hit..end];
            if let Some(target) = target_length {
                if blob.len().abs_diff(target) < 64 {
                    return Some(blob.to_vec());
                }
                pos = end;
            } else {
                return Some(blob.to_vec());
            }
        } else {
            pos = hit + 1;
        }
    }
    None
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Read a big-endian u32 at `offset`.
fn read_u32_be(data: &[u8], offset: usize) -> u32 {
    u32::from_be_bytes([
        data[offset],
        data[offset + 1],
        data[offset + 2],
        data[offset + 3],
    ])
}

fn read_u32_le(data: &[u8], offset: usize) -> u32 {
    u32::from_le_bytes([
        data[offset],
        data[offset + 1],
        data[offset + 2],
        data[offset + 3],
    ])
}

/// Interpret a byte slice as little-endian f32 values.
fn bytes_to_f32s(bytes: &[u8]) -> Vec<f32> {
    bytes
        .chunks_exact(4)
        .map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]]))
        .collect()
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
pub(crate) mod test_support {
    /// A file ending in an OPPO tail that holds `entries`.
    pub(crate) fn tail_file(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut payload = Vec::new();
        let mut starts = Vec::new();
        for (_, bytes) in entries {
            starts.push(payload.len());
            payload.extend_from_slice(bytes);
        }
        let payload_length = payload.len();
        let items: Vec<String> = entries
            .iter()
            .zip(starts)
            .map(|((name, bytes), start)| {
                format!(
                    r#"{{"length":{},"name":"{name}","offset":{},"version":1}}"#,
                    bytes.len(),
                    payload_length - start
                )
            })
            .collect();
        let manifest = format!("[{}]", items.join(",")).into_bytes();
        payload.extend_from_slice(&manifest);
        payload.push(0);
        payload.extend_from_slice(b"jxrs");
        payload.extend_from_slice(&((manifest.len() + 9) as u32).to_le_bytes());
        let mut file = vec![0u8; 32];
        file.extend(payload);
        file
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Build a synthetic buffer that exercises container extraction via the
    /// no-QTI-marker fallback path (ext = entire data).
    ///
    /// Layout: [meta_bytes:144]["PADDING":7][manifest_json]
    /// No QTI marker — the function falls through to using the entire buffer
    /// as the extension region, then finds LHDR via manifest offset.
    fn make_synthetic_ext(meta_bytes: &[u8; 144], manifest_json: &str) -> Vec<u8> {
        let mut data = Vec::new();
        data.extend_from_slice(meta_bytes);
        data.extend_from_slice(b"PADDING");
        data.extend_from_slice(manifest_json.as_bytes());
        data
    }

    #[test]
    fn extract_lhdr_from_synthetic() {
        let mut floats = [0.0f32; 36];
        floats[0] = 3.5;
        floats[2] = 144.0;
        floats[5] = -1.0;
        floats[18] = 10.0;
        floats[19] = 6.0;
        floats[29] = 500.0;
        floats[32] = 30000.0;

        let meta_bytes: [u8; 144] = std::array::from_fn(|i| {
            let float_idx = i / 4;
            let byte_idx = i % 4;
            floats[float_idx].to_le_bytes()[byte_idx]
        });

        // manifest offset = distance from json_start backward to meta start
        // json_start = meta_bytes.len() + b"PADDING".len() = 144 + 7 = 151
        let json_start: u64 = 151;
        let manifest_json = format!(
            r#"[{{"name":"local.hdr.meta.data","offset":{},"length":144}}]"#,
            json_start
        );

        let data = make_synthetic_ext(&meta_bytes, &manifest_json);
        let result = extract_lhdr_from_bytes(&data).unwrap();

        assert_eq!(result.mode, "lhdr");
        assert_eq!(result.meta_floats.len(), 36);
        assert!((result.meta_floats[0] - 3.5).abs() < 0.001);
        assert!((result.meta_floats[32] - 30000.0).abs() < 0.1);
    }

    #[test]
    fn float144_rejects_plain_heic_false_positive() {
        // A candidate matching only the 144.0 sentinel (score 5) with a
        // nonsensical f5 must be rejected — this is what a plain HEIC's
        // compressed data produces when the whole file is scanned.
        let mut floats = [0.0f32; 36];
        floats[2] = 144.0; // sentinel hit
                           // f0, f5, f18, f19, f29 all left at garbage defaults
        assert!(!plausible_lhdr_meta(&floats));
        assert!(score_lhdr_meta(&floats) < MIN_FLOAT144_SCORE);

        // A genuine block still passes.
        floats[0] = 3.5;
        floats[5] = -1.0;
        floats[18] = 10.0;
        floats[19] = 6.0;
        floats[29] = 500.0;
        assert!(plausible_lhdr_meta(&floats));
        assert!(score_lhdr_meta(&floats) >= MIN_FLOAT144_SCORE);
    }

    #[test]
    fn find_jpeg_soi_eoi() {
        let mut data = vec![0u8; 100];
        data[10..13].copy_from_slice(b"\xff\xd8\xff");
        data[50..52].copy_from_slice(b"\xff\xd9");
        let result = find_jpeg_in_data(&data, None);
        assert!(result.is_some());
        let blob = result.unwrap();
        assert!(blob.starts_with(b"\xff\xd8\xff"));
        assert!(blob.ends_with(b"\xff\xd9"));
    }

    #[test]
    fn find_qti_debug_marker() {
        // Real ProXDR files have: [extension_size:4]["QTI Debug":9][content...]
        // The 4 bytes before the marker are the raw extension size (big-endian u32),
        // not an ISOBMFF box header. So pos - 4 = size field, pos = marker.
        let ext_size: u32 = 154;
        let mut data = Vec::new();
        data.extend_from_slice(&ext_size.to_be_bytes()); // offset 0-4: size
        data.extend_from_slice(b"QTI Debug"); // offset 4-13: marker
        data.extend_from_slice(&[0xAAu8; 200]); // extension content (≥ size)

        // find_extension_start finds "QTI Debug" at pos=4, reads size from pos-4=0,
        // returns pos-4 + size = 0 + 154
        let ext_start = find_extension_start(&data).unwrap();
        assert_eq!(ext_start, ext_size as usize);
    }

    #[test]
    fn find_qti_rejects_bogus_size_header() {
        // A `QTI ` sequence inside compressed/embedded data whose preceding
        // 4 bytes are not a plausible box size must be ignored, not treated
        // as an extension header (previously caused out-of-range slicing on
        // camera JPEGs that embed an Ultra HDR container).
        let mut data = Vec::new();
        data.extend_from_slice(&0xFFFF_FFFFu32.to_be_bytes());
        data.extend_from_slice(b"QTI Debug");
        data.extend_from_slice(&[0xAAu8; 32]);
        assert!(find_extension_start(&data).is_err());

        // Sanity: the valid form still resolves.
        let mut valid = Vec::new();
        valid.extend_from_slice(&60u32.to_be_bytes());
        valid.extend_from_slice(b"QTI Debug");
        valid.extend_from_slice(&[0xAAu8; 100]);
        assert_eq!(find_extension_start(&valid).unwrap(), 60);
    }

    #[test]
    fn find_extension_region_recognizes_jxrs_and_jxrsq() {
        let tail_jxrs = make_manifest_tail(&[("test.entry", b"hello")]);
        let mut file_jxrs = Vec::new();
        file_jxrs.extend_from_slice(&[0u8; 32]);
        file_jxrs.extend_from_slice(&tail_jxrs);
        assert!(extract_tail_entry(&file_jxrs, "test.entry").is_some());

        // Also verify jxrsq footer variant
        let mut tail_jxrsq = tail_jxrs.clone();
        // Replace "jxrs" with "jxrsq"
        let pos = tail_jxrsq
            .windows(5)
            .rposition(|w| w == b"\x00jxrs")
            .unwrap();
        tail_jxrsq.insert(pos + 5, b'q');
        let mut file_jxrsq = Vec::new();
        file_jxrsq.extend_from_slice(&[0u8; 32]);
        file_jxrsq.extend_from_slice(&tail_jxrsq);
        assert!(extract_tail_entry(&file_jxrsq, "test.entry").is_some());
    }

    fn make_manifest_tail(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut payload = Vec::new();
        let mut positions = Vec::new();
        for (_, bytes) in entries {
            positions.push(payload.len());
            payload.extend_from_slice(bytes);
        }
        let payload_len = payload.len();
        let mut manifest = String::from("[");
        for (index, ((name, bytes), start)) in entries.iter().zip(&positions).enumerate() {
            if index > 0 {
                manifest.push(',');
            }
            write!(
                &mut manifest,
                r#"{{"length":{},"name":"{}","offset":{},"version":1}}"#,
                bytes.len(),
                name,
                payload_len - start,
            )
            .unwrap();
        }
        manifest.push(']');
        payload.extend_from_slice(manifest.as_bytes());
        payload.push(0);
        payload.extend_from_slice(b"jxrs");
        payload.extend_from_slice(&((manifest.len() + 9) as u32).to_le_bytes());
        payload
    }

    /// Gallery 17.31.12 "save as new image" JPEG tail: JPEG prefix + payloads
    /// + compact manifest + NUL+"wtmk"+u32(manifest length + 9).
    fn make_gallery_wtmk_jpeg(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut payload = vec![0xff, 0xd8, 0xff, 0xe0, 0x00, 0x04, 0xff, 0xd9];
        let mut positions = Vec::new();
        for (_, bytes) in entries {
            positions.push(payload.len());
            payload.extend_from_slice(bytes);
        }
        let payload_len = payload.len();
        let mut manifest = String::from("[");
        for (index, ((name, bytes), start)) in entries.iter().zip(&positions).enumerate() {
            if index > 0 {
                manifest.push(',');
            }
            write!(
                &mut manifest,
                r#"{{"length":{},"name":"{}","offset":{},"version":1}}"#,
                bytes.len(),
                name,
                payload_len - start,
            )
            .unwrap();
        }
        manifest.push(']');
        payload.extend_from_slice(manifest.as_bytes());
        payload.push(0);
        payload.extend_from_slice(b"wtmk");
        payload.extend_from_slice(&((manifest.len() + 9) as u32).to_le_bytes());
        payload
    }

    fn manifest_names(tail: &[u8]) -> Vec<String> {
        parse_manifest(tail)
            .unwrap()
            .0
            .into_iter()
            .map(|entry| entry.name)
            .collect()
    }

    #[test]
    fn camera_tail_policies_select_watermark_compact_and_non_portrait_entries() {
        let tail = make_manifest_tail(&[
            ("watermark.text", b"w"),
            ("color.space", b"c"),
            ("front.depth", b"d"),
            ("hdr.transform.data", b"t"),
            ("local.uhdr.gainmap.data", b"u"),
            ("camera.params", b"p"),
        ]);

        assert_eq!(
            manifest_names(
                &apply_oppo_tail_policy(&tail, OppoCameraTail::Watermark).expect("watermark tail"),
            ),
            vec!["watermark.text", "color.space"],
        );
        assert_eq!(
            manifest_names(
                &apply_oppo_tail_policy(&tail, OppoCameraTail::Compact).expect("compact tail"),
            ),
            vec![
                "watermark.text",
                "color.space",
                "front.depth",
                "hdr.transform.data"
            ],
        );
        let without_portrait = manifest_names(
            &apply_oppo_tail_policy(&tail, OppoCameraTail::PreserveWithoutPortrait)
                .expect("non-portrait tail"),
        );
        assert!(!without_portrait.contains(&"front.depth".to_string()));
        assert!(without_portrait.contains(&"local.uhdr.gainmap.data".to_string()));
        assert!(without_portrait.contains(&"camera.params".to_string()));
    }

    #[test]
    fn portrait_mask_policies_cover_plaintext_and_encrypted_palette_masks() {
        let tail = make_manifest_tail(&[
            ("watermark.text", b"w"),
            ("portrait_mask_jpeg", b"plain"),
            ("portrait_mask_jpeg_crypt", b"crypt"),
            ("front.depth", b"d"),
            ("local.uhdr.gainmap.data", b"u"),
        ]);

        let compact = apply_oppo_tail_policy(&tail, OppoCameraTail::Compact).expect("compact tail");
        assert_eq!(
            manifest_names(&compact),
            vec![
                "watermark.text",
                "portrait_mask_jpeg",
                "portrait_mask_jpeg_crypt",
                "front.depth",
            ],
        );

        let without_portrait =
            apply_oppo_tail_policy(&tail, OppoCameraTail::PreserveWithoutPortrait)
                .expect("non-portrait tail");
        assert_eq!(
            manifest_names(&without_portrait),
            vec!["watermark.text", "local.uhdr.gainmap.data"],
        );
        let without_portrait_or_hdr =
            apply_oppo_tail_policy(&tail, OppoCameraTail::PreserveWithoutPortraitOrPrivateHdr)
                .expect("non-portrait non-HDR tail");
        assert_eq!(
            manifest_names(&without_portrait_or_hdr),
            vec!["watermark.text"],
        );

        let preserved = apply_oppo_tail_policy(&tail, OppoCameraTail::Preserve).expect("full tail");
        assert_eq!(preserved, tail);
    }

    #[test]
    fn rebuilt_tail_refreshes_private_emptyspace_length() {
        let tail_with_emptyspace = make_manifest_tail(&[
            ("private.emptyspace", &999_999u32.to_be_bytes()),
            ("watermark.device", b"Find X8 Ultra"),
            ("src.image", &[0x55u8; 256]),
        ]);
        let watermark_only =
            apply_oppo_tail_policy(&tail_with_emptyspace, OppoCameraTail::Watermark)
                .expect("watermark tail with emptyspace");
        assert_eq!(
            manifest_names(&watermark_only),
            vec!["private.emptyspace", "watermark.device"],
        );
        assert_eq!(
            &watermark_only[..4],
            &(watermark_only.len() as u32).to_be_bytes()
        );
    }

    #[test]
    fn filtered_tail_manifest_offsets_remain_readable() {
        let tail = make_manifest_tail(&[
            ("camera.params", b"first"),
            ("local.hdr.meta.data", b"discard"),
            ("watermark.text", b"last"),
        ]);
        let filtered = apply_oppo_tail_policy(&tail, OppoCameraTail::PreserveWithoutPrivateHdr)
            .expect("filtered tail");
        let (entries, json_start, _) = parse_manifest(&filtered).expect("rebuilt manifest");
        assert_eq!(entries.len(), 2);
        for entry in entries {
            let start = json_start - entry.offset as usize;
            let end = start + entry.length as usize;
            assert!(
                end <= filtered.len(),
                "{} must point inside the tail",
                entry.name
            );
        }
    }

    #[test]
    fn no_hdr_policy_neutralizes_manifest_names_in_place() {
        let tail = make_manifest_tail(&[
            ("local.uhdr.gainmap.data", b"u"),
            ("hdr.transform.data", b"h"),
            ("camera.params", b"p"),
        ]);
        let neutralized =
            apply_oppo_tail_policy(&tail, OppoCameraTail::PreserveNoHdr).expect("neutralized tail");
        let names = manifest_names(&neutralized);
        assert!(!names.iter().any(|name| name == "local.uhdr.gainmap.data"));
        assert!(!names.iter().any(|name| name == "hdr.transform.data"));
        assert!(names.iter().any(|name| name == "camera.params"));
    }

    #[test]
    fn apple_filter_recipe_key_is_disabled_without_changing_payload_length() {
        let mut payload =
            br#"{"filter":"gourmet.cube.rgb.bin:-1","note":"filter","name":"filter.info"}"#
                .to_vec();
        let length = payload.len();
        assert_eq!(disable_apple_filter_recipe(&mut payload), 2);
        assert_eq!(payload.len(), length);
        assert!(payload
            .windows(b"\"filtEr\"".len())
            .any(|window| window == b"\"filtEr\""));
        assert!(payload
            .windows(b"\"name\":\"filtEr.info\"".len())
            .any(|window| window == b"\"name\":\"filtEr.info\""));
        assert!(payload
            .windows(b"\"filter\"".len())
            .any(|window| window == b"\"filter\""));
    }

    #[test]
    fn display_adjustment_tail_names_are_neutralized_in_place() {
        let mut tail = make_manifest_tail(&[
            ("filter.info", b"filter"),
            ("basictone.info", b"tone"),
            ("watermark.params", b"watermark"),
        ]);
        neutralize_named_tail_entries(
            &mut tail,
            &["filter.info", "basictone.info", "master.mode.preset.info"],
        )
        .expect("manifest should be readable");
        let names = manifest_names(&tail);
        assert!(names.iter().any(|name| name == "xilter.info"));
        assert!(names.iter().any(|name| name == "xasictone.info"));
        assert!(names.iter().any(|name| name == "watermark.params"));
    }

    #[test]
    fn gallery_wtmk_footer_is_validated_and_entries_are_extractable() {
        let raw_json =
            br#"[{"effectName":"FilterEffect","arguments":{"qing_tou.bin":0.97},"version":0.1}]"#;
        let tail = make_gallery_wtmk_jpeg(&[
            ("private.emptyspace", b"\0"),
            ("hdr.transform.data", b"\x33\x33\xb3\x3f"),
            ("edit.project.config", raw_json),
            ("watermark.device", b"OPPO Find X8 Ultra"),
            ("filter.info", b"baseline-bytes"),
        ]);
        let footer = gallery_wtmk_footer(&tail).expect("Gallery footer");
        assert_eq!(private_tail_kind(&tail), Some(PrivateTailKind::GalleryWtmk));
        assert_eq!(private_tail_kind(&tail).unwrap().as_str(), "wtmk");
        assert_eq!(footer.footer_offset + 9, tail.len());
        assert_eq!(
            footer.footer_offset,
            footer.manifest_offset + footer.manifest_length
        );
        assert_eq!(footer.footer_value as usize, footer.manifest_length + 9);
        assert_eq!(
            footer.manifest_offset,
            tail.len() - 9 - footer.manifest_length
        );
        assert_eq!(
            extract_gallery_wtmk_entry(&tail, "filter.info").as_deref(),
            Some(&b"baseline-bytes"[..]),
        );
        assert_eq!(
            extract_gallery_wtmk_entry(&tail, "edit.project.config").as_deref(),
            Some(&raw_json[..]),
        );
        // Generic readers remain compatible through the exact Gallery branch.
        assert_eq!(
            extract_tail_entry(&tail, "filter.info").as_deref(),
            Some(&b"baseline-bytes"[..]),
        );
        assert_eq!(
            tail_entry_names(&tail),
            vec![
                "private.emptyspace",
                "hdr.transform.data",
                "edit.project.config",
                "watermark.device",
                "filter.info",
            ],
        );
        // The HEIC/returned-photo stripper must not touch Gallery's JPEG tail.
        assert_eq!(strip_oppo_tail(&tail), tail);
        // extract_lhdr is for OPPO camera HEIC tails, not this JPEG project.
        assert!(extract_lhdr_from_bytes(&tail).is_err());
    }

    #[test]
    fn jpeg_sources_never_yield_a_qti_tail_even_with_stray_marker_bytes() {
        // Compressed data or EXIF/XMP text can contain "QTI " by chance. A
        // JPEG has no ISOBMFF QTI box, so neither its Gallery project nor any
        // bytes after the stray marker may be appended to a HEIC output.
        let tail = make_gallery_wtmk_jpeg(&[
            ("hdr.transform.data", b"xxQTI Debug yy"),
            ("edit.project.config", b"[]"),
            ("filter.info", b"baseline-bytes"),
        ]);
        assert!(tail.windows(4).any(|w| w == b"QTI "));
        for policy in [
            OppoCameraTail::Watermark,
            OppoCameraTail::Compact,
            OppoCameraTail::Preserve,
            OppoCameraTail::PreserveWithoutPortrait,
        ] {
            assert!(get_oppo_tail(&tail, policy).is_none(), "{policy:?}");
        }
        assert!(get_oppo_tail_without_display_adjustments(&tail).is_none());
        assert_eq!(strip_oppo_tail(&tail), tail);
        // The Gallery project itself stays readable for the details view.
        assert_eq!(
            extract_tail_entry(&tail, "filter.info").as_deref(),
            Some(&b"baseline-bytes"[..]),
        );
    }

    #[test]
    fn gallery_wtmk_footer_rejects_wrong_tag_length_json_or_bounds() {
        let good = make_gallery_wtmk_jpeg(&[("filter.info", b"baseline-bytes")]);
        assert!(gallery_wtmk_footer(&good).is_some());
        let footer = gallery_wtmk_footer(&good).unwrap();

        let mut wrong_tag = good.clone();
        wrong_tag[good.len() - 8] = b'x';
        assert!(gallery_wtmk_footer(&wrong_tag).is_none());

        let mut wrong_len = good.clone();
        let len_at = good.len() - 4;
        wrong_len[len_at] ^= 1;
        assert!(gallery_wtmk_footer(&wrong_len).is_none());

        let mut bad_json = good.clone();
        bad_json[footer.manifest_offset] = b'{';
        assert!(gallery_wtmk_footer(&bad_json).is_none());

        // Same-length replacement of the first entry's offset makes its
        // backward start underflow before the payload area.
        let mut out_of_bounds = good.clone();
        let hay = std::str::from_utf8(&out_of_bounds[footer.manifest_offset..footer.footer_offset])
            .unwrap()
            .to_string();
        let needle = r#""offset":14"#;
        assert!(hay.contains(needle), "{hay}");
        let hit = hay.find(needle).unwrap();
        let at = footer.manifest_offset + hit;
        out_of_bounds[at + 9..at + needle.len()].copy_from_slice(b"99");
        assert_eq!(out_of_bounds.len(), good.len());
        assert!(gallery_wtmk_footer(&out_of_bounds).is_none());

        // An earlier occurrence of the tag inside a longer file is not EOF.
        let mut embedded = vec![0xff, 0xd8];
        embedded.extend_from_slice(&good);
        embedded.extend_from_slice(&[0, b'w', b't', b'm', b'k', 1, 0, 0, 0, 1]);
        assert!(gallery_wtmk_footer(&embedded).is_none());
    }
}
