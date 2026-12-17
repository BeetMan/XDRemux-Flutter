//! Real HEIF (and gain-map JPEG) input for static dual-layer HDR JPEG export.
//!
//! The JPEG assembler in [`crate::jpeg_export`] is container-agnostic. This
//! module owns the source-specific half: locating standard ISO `tmap` pairs,
//! OPPO LHDR/UHDR camera-tail gain data or an Ultra HDR JPEG's MPF gain map,
//! decoding primary and gain images into
//! a shared presentation coordinate frame, preserving capture metadata, and
//! validating the serialized ISO operation by reading the finished JPEG back.

use std::ops::Range;

use crate::exif::ExifOrientation;
use crate::heif_item_decode::{self, ComponentImage, ItemTransform};
use crate::iso21496::IsoMeta;
use crate::jpeg_export::{self, HdrJpegExport, StaticJpegMetadata};

fn invalid(stage: &str, detail: impl Into<String>) -> String {
    format!("static HDR JPEG export {stage}: {}", detail.into())
}

/// Finished HEIF-to-JPEG export plus the facts needed by regression checks
/// and by the future platform integration layer.
#[derive(Debug, Clone)]
pub struct HeifStaticHdrJpegExport {
    pub bytes: Vec<u8>,
    pub primary_range: Range<usize>,
    pub gain_map_range: Range<usize>,
    pub iso_metadata: IsoMeta,
    pub primary_width: u32,
    pub primary_height: u32,
    pub gain_map_width: u32,
    pub gain_map_height: u32,
    pub orientation_applied: ExifOrientation,
}

impl HeifStaticHdrJpegExport {
    pub fn primary_len(&self) -> usize {
        self.primary_range.len()
    }

    pub fn gain_map_len(&self) -> usize {
        self.gain_map_range.len()
    }
}

struct GainSource {
    image: ComponentImage,
    metadata: IsoMeta,
    /// HEIF item id when the gain map is a native coded item. OPPO camera-tail
    /// JPEG gain data has no item id and follows the primary's display transform.
    item_id: Option<u32>,
    /// Exact bare GainMapMetadata bytes for standard ISO input. Preserving
    /// them avoids requantizing the source rationals during the JPEG remux.
    exact_iso_parameters: Option<Vec<u8>>,
}

fn locate_standard_iso_gain(
    data: &[u8],
    meta: &crate::isobmff::ParsedMeta,
) -> Result<Option<GainSource>, String> {
    let Some((tmap_id, gain_id)) = crate::isobmff::primary_tone_map(meta) else {
        return Ok(None);
    };
    let payload = crate::iso_validate::read_item_payload(data, meta, tmap_id)
        .map_err(|error| invalid("tmap payload", error))?;
    let iso_meta = crate::iso21496::parse_heif_tmap_payload(&payload)
        .map_err(|error| invalid("tmap metadata", error))?;
    let exact_iso_parameters = crate::iso21496::heif_tmap_iso_parameters(&payload)
        .map_err(|error| invalid("tmap metadata", error))?
        .to_vec();
    crate::iso21496::validate_iso_meta(&iso_meta)
        .map_err(|error| invalid("tmap metadata", error))?;
    if iso_meta.base_rendition_is_hdr {
        return Err(invalid(
            "tmap metadata",
            "an HDR base rendition cannot be reused as the SDR base of this JPEG",
        ));
    }
    let image =
        heif_item_decode::decode_gain_components8(data, meta, gain_id, iso_meta.channel_count)
            .map_err(|error| invalid("gain-map decode", error))?;
    Ok(Some(GainSource {
        image,
        metadata: iso_meta,
        item_id: Some(gain_id),
        exact_iso_parameters: Some(exact_iso_parameters),
    }))
}

fn locate_oppo_tail_gain(data: &[u8]) -> Result<Option<GainSource>, String> {
    let extracted = match crate::container::extract_lhdr_from_bytes(data) {
        Ok(extracted) => extracted,
        Err(_) => return Ok(None),
    };
    match extracted.mode.as_str() {
        "uhdr" => {
            let gainmap_jpeg = extracted
                .gainmap_data
                .as_deref()
                .ok_or_else(|| invalid("OPPO UHDR", "missing local.uhdr.gainmap.data"))?;
            let (pixels, width, height) = crate::jpeg_decode::decode_jpeg_to_rgb(gainmap_jpeg)
                .map_err(|error| invalid("OPPO UHDR gain JPEG decode", error.to_string()))?;
            if width == 0 || height == 0 || pixels.len() != width as usize * height as usize * 3 {
                return Err(invalid(
                    "OPPO UHDR",
                    "gain JPEG dimensions do not match its pixels",
                ));
            }
            let mut metadata =
                crate::iso21496::build_iso_metadata_from_uhdr(&extracted.meta_floats)
                    .map_err(|error| invalid("OPPO UHDR metadata", error))?;
            metadata.use_base_color_space = extracted.gainmap_use_base_color_space;
            Ok(Some(GainSource {
                image: ComponentImage {
                    width,
                    height,
                    channels: 3,
                    pixels,
                    icc_profile: None,
                    nclx: heif_item_decode::Nclx::default(),
                },
                metadata,
                item_id: None,
                exact_iso_parameters: None,
            }))
        }
        "lhdr" => {
            let mask_jpeg = extracted
                .mask_data
                .as_deref()
                .ok_or_else(|| invalid("OPPO LHDR", "missing local.hdr.linear.mask"))?;
            let (mask, width, height) = crate::jpeg_decode::decode_jpeg_to_gray(mask_jpeg)
                .map_err(|error| invalid("OPPO LHDR mask JPEG decode", error.to_string()))?;
            if width == 0 || height == 0 || mask.len() != width as usize * height as usize {
                return Err(invalid(
                    "OPPO LHDR",
                    "mask JPEG dimensions do not match its pixels",
                ));
            }
            let edr = crate::edr::edr_scale_calculator(&extracted.meta_floats);
            if !edr.is_finite() || edr <= 0.0 {
                return Err(invalid(
                    "OPPO LHDR metadata",
                    format!("invalid EDR scale {edr}"),
                ));
            }
            let pixels = crate::gainmap::reconstruct(
                &mask,
                width as usize,
                height as usize,
                width as usize,
                edr,
                extracted.meta_floats.first().copied().unwrap_or(3.0),
            );
            Ok(Some(GainSource {
                image: ComponentImage {
                    width,
                    height,
                    channels: 1,
                    pixels,
                    icc_profile: None,
                    nclx: heif_item_decode::Nclx::default(),
                },
                metadata: crate::iso21496::build_iso_metadata(edr),
                item_id: None,
                exact_iso_parameters: None,
            }))
        }
        other => Err(invalid(
            "OPPO camera tail",
            format!("unsupported extracted mode {other:?}"),
        )),
    }
}

fn orientation_matrix_equal_chain(
    meta: &crate::isobmff::ParsedMeta,
    item_id: u32,
) -> Result<(Vec<ItemTransform>, ExifOrientation), String> {
    let chain = heif_item_decode::item_transform_chain(meta, item_id)
        .map_err(|error| invalid("orientation properties", error))?;
    let orientation = if chain.is_empty() {
        ExifOrientation::Normal
    } else {
        heif_item_decode::transform_chain_orientation(&chain)
            .map_err(|error| invalid("orientation properties", error))?
    };
    Ok((chain, orientation))
}

/// Resolve the storage-to-presentation transform for the two images.
///
/// Container `irot`/`imir` is authoritative. EXIF orientation is a fallback
/// only when the primary declares no container transform, matching the
/// platform-decoder rule used elsewhere in this crate. A native gain item
/// normally shares the primary chain. When it has no chain of its own we use
/// the primary's: that is the layout written by this project's HEIF writer.
fn orientations_for_export(
    meta: &crate::isobmff::ParsedMeta,
    gain_item: Option<u32>,
    exif_orientation: ExifOrientation,
) -> Result<(ExifOrientation, ExifOrientation), String> {
    let (primary_chain, primary_container) = orientation_matrix_equal_chain(meta, meta.primary_id)?;
    if !primary_chain.is_empty() {
        // A bare zero-turn irot is the writer's explicit marker that the
        // primary tiles were already baked into presentation orientation while
        // the source EXIF orientation was retained as metadata. In that one
        // case a companion that has no transformative chain of its own still
        // lives in the original storage frame and must receive the EXIF
        // transform here. Any non-zero primary chain instead applies equally
        // to a companion stored in the primary frame.
        let zero_rotation_primary =
            matches!(primary_chain.as_slice(), [ItemTransform::Rotation(0)]);
        let inherited_orientation = if zero_rotation_primary {
            exif_orientation
        } else {
            primary_container
        };
        let gain_orientation = match gain_item {
            Some(gain_id) => {
                let (gain_chain, gain_container) = orientation_matrix_equal_chain(meta, gain_id)?;
                if gain_chain.is_empty() {
                    inherited_orientation
                } else if gain_container == primary_container {
                    gain_container
                } else {
                    return Err(invalid(
                        "orientation",
                        format!(
                            "primary transform {:?} and gain transform {:?} disagree",
                            primary_container, gain_container
                        ),
                    ));
                }
            }
            None => inherited_orientation,
        };
        return Ok((primary_container, gain_orientation));
    }

    if let Some(gain_id) = gain_item {
        let (gain_chain, gain_container) = orientation_matrix_equal_chain(meta, gain_id)?;
        if !gain_chain.is_empty() && gain_container != exif_orientation {
            return Err(invalid(
                "orientation",
                format!(
                    "primary uses EXIF fallback {:?} but the gain item transform is {:?}",
                    exif_orientation, gain_container
                ),
            ));
        }
    }
    Ok((exif_orientation, exif_orientation))
}

fn orient_component(
    mut image: ComponentImage,
    orientation: ExifOrientation,
) -> Result<ComponentImage, String> {
    if orientation == ExifOrientation::Normal {
        return Ok(image);
    }
    let (pixels, width, height) = crate::isobmff_write::orient_gainmap_pixels(
        &image.pixels,
        image.width,
        image.height,
        usize::from(image.channels),
        image.width as usize * usize::from(image.channels),
        orientation,
    )
    .map_err(|error| invalid("orientation", error))?;
    image.pixels = pixels;
    image.width = width;
    image.height = height;
    Ok(image)
}

fn validate_companion_geometry(
    primary: &ComponentImage,
    gain: &ComponentImage,
) -> Result<(), String> {
    let primary_aspect = f64::from(primary.width) / f64::from(primary.height);
    let gain_aspect = f64::from(gain.width) / f64::from(gain.height);
    let relative_delta = (primary_aspect / gain_aspect - 1.0).abs();
    if relative_delta > 0.02 {
        return Err(invalid(
            "geometry",
            format!(
                "primary is {}x{} but gain map is {}x{} after orientation (aspect mismatch)",
                primary.width, primary.height, gain.width, gain.height
            ),
        ));
    }
    Ok(())
}

fn bare_tiff_from_heif_exif(data: &[u8]) -> Result<Option<Vec<u8>>, String> {
    let Some(payload) =
        crate::isobmff_write::read_exif_payload(data).map_err(|error| invalid("Exif", error))?
    else {
        return Ok(None);
    };
    let tiff = if payload.starts_with(b"II") || payload.starts_with(b"MM") {
        payload
    } else {
        if payload.len() < 4 {
            return Err(invalid("Exif", "item is shorter than its TIFF offset"));
        }
        let offset = u32::from_be_bytes(payload[0..4].try_into().unwrap()) as usize;
        let mut found = None;
        for start in [offset, offset.saturating_add(4)] {
            if let Some(candidate) = payload.get(start..) {
                if candidate.starts_with(b"II") || candidate.starts_with(b"MM") {
                    found = Some(candidate.to_vec());
                    break;
                }
            }
        }
        found.ok_or_else(|| invalid("Exif", "TIFF offset does not point at a TIFF header"))?
    };
    let mut tiff = tiff;
    crate::exif::normalize_tiff_orientation(&mut tiff);
    Ok(Some(tiff))
}

fn expected_wire_floats(meta: &IsoMeta) -> Vec<f32> {
    let mut floats = vec![0.0f32; 20];
    for channel in 0..meta.channel_count {
        floats[channel] = 2.0f32.powf(meta.gain_map_min[channel]);
        floats[4 + channel] = 2.0f32.powf(meta.gain_map_max[channel]);
        floats[7 + channel] = meta.gamma[channel];
        floats[10 + channel] = meta.offset_sdr[channel];
        floats[13 + channel] = meta.offset_hdr[channel];
    }
    if meta.channel_count == 1 {
        for start in [0usize, 4, 7, 10, 13] {
            floats[start + 1] = floats[start];
            floats[start + 2] = floats[start];
        }
    }
    floats[16] = 2.0f32.powf(meta.hdr_capacity_min);
    floats[17] = 2.0f32.powf(meta.hdr_capacity_max);
    // The compact JPEG ISO wire form has no separate alternate-scale field.
    floats[18] = floats[17];
    floats
}

fn validate_finished_jpeg(bytes: &[u8], metadata: &IsoMeta) -> Result<(), String> {
    jpeg_export::index_dual_layer_jpeg(bytes).map_err(|error| invalid("readback", error))?;
    let parsed = crate::uhdr_jpeg::parse(bytes)
        .map_err(|error| invalid("ISO metadata readback", error))?
        .ok_or_else(|| {
            invalid(
                "ISO metadata readback",
                "finished JPEG is not recognized as a gain-map JPEG",
            )
        })?;
    if parsed.use_base_color_space != metadata.use_base_color_space {
        return Err(invalid(
            "ISO metadata readback",
            "use_base_color_space changed during serialization",
        ));
    }
    let expected = expected_wire_floats(metadata);
    if parsed.meta_floats.len() != expected.len() {
        return Err(invalid(
            "ISO metadata readback",
            "unexpected metadata float count",
        ));
    }
    for (index, (&actual, &expected)) in parsed.meta_floats.iter().zip(&expected).enumerate() {
        let tolerance = 2e-5f32.max(expected.abs() * 2e-5);
        if (actual - expected).abs() > tolerance {
            return Err(invalid(
                "ISO metadata readback",
                format!("float {index}: read {actual}, expected {expected}"),
            ));
        }
    }
    Ok(())
}

/// Export a static dual-layer ISO 21496-1 JPEG from a standard ISO HDR HEIF
/// or an OPPO LHDR/UHDR HEIC. The output pixels are baked into presentation
/// orientation and the preserved Exif Orientation tag is normalized to 1, so
/// ordinary JPEG readers do not rotate the result a second time.
pub fn export_static_hdr_jpeg_from_heif(data: &[u8]) -> Result<HeifStaticHdrJpegExport, String> {
    export_static_hdr_jpeg_from_heif_with_quality(data, jpeg_export::JPEG_QUALITY)
}

/// Export a static dual-layer ISO 21496-1 JPEG with a caller-specified primary
/// JPEG quality (`1..=100`). The gain map stays at `quality.max(95)` so HDR
/// highlight reconstruction remains free of quantization banding.
pub fn export_static_hdr_jpeg_from_heif_with_quality(
    data: &[u8],
    quality: u8,
) -> Result<HeifStaticHdrJpegExport, String> {
    export_static_hdr_jpeg_from_heif_with_xmp_and_quality(data, quality, |_| Ok(None))
}

/// Same as [`export_static_hdr_jpeg_from_heif`], but lets a caller (Task B
/// `google-jpeg`) supply an XMP packet derived from the finalized gain-map
/// JPEG byte length while preserving source Exif, ICC profile and exact ISO
/// gain-map parameters in one pass.
pub fn export_static_hdr_jpeg_from_heif_with_xmp<F>(
    data: &[u8],
    build_xmp: F,
) -> Result<HeifStaticHdrJpegExport, String>
where
    F: FnOnce(usize) -> Result<Option<Vec<u8>>, String>,
{
    export_static_hdr_jpeg_from_heif_with_xmp_and_quality(
        data,
        jpeg_export::JPEG_QUALITY,
        build_xmp,
    )
}

/// Same as [`export_static_hdr_jpeg_from_heif_with_xmp`], with configurable
/// primary JPEG quality (`1..=100`).
pub fn export_static_hdr_jpeg_from_heif_with_xmp_and_quality<F>(
    data: &[u8],
    quality: u8,
    build_xmp: F,
) -> Result<HeifStaticHdrJpegExport, String>
where
    F: FnOnce(usize) -> Result<Option<Vec<u8>>, String>,
{
    if !(1..=100).contains(&quality) {
        return Err(invalid(
            "quality",
            format!("JPEG quality {quality} is outside 1..=100"),
        ));
    }
    if data.starts_with(&[0xFF, 0xD8]) {
        return export_from_gain_map_jpeg(data, quality, build_xmp);
    }
    let meta = crate::isobmff::parse_source_meta(data)
        .map_err(|error| invalid("container parse", error))?;

    let gain = match locate_standard_iso_gain(data, &meta)? {
        Some(gain) => gain,
        None => locate_oppo_tail_gain(data)?.ok_or_else(|| {
            invalid(
                "locate",
                "no primary tmap/gain pair and no OPPO LHDR/UHDR gain payload",
            )
        })?,
    };
    crate::iso21496::validate_iso_meta(&gain.metadata)
        .map_err(|error| invalid("gain metadata", error))?;
    if gain.metadata.base_rendition_is_hdr {
        return Err(invalid(
            "gain metadata",
            "an HDR base rendition cannot be exported as this SDR-base JPEG",
        ));
    }

    let primary = heif_item_decode::decode_item_components8(data, &meta, meta.primary_id)
        .map_err(|error| invalid("primary decode", error))?;
    if primary.channels != 3 {
        return Err(invalid(
            "primary decode",
            format!(
                "primary decoded to {} channel(s), expected RGB",
                primary.channels
            ),
        ));
    }

    let idat = crate::isobmff::find_idat_box(data);
    let exif_orientation = crate::exif::read_heif_exif_orientation(
        data,
        &meta.items,
        &meta.iloc_entries,
        idat.as_ref(),
    )
    .map_err(|error| invalid("Exif orientation", error))?;
    let (primary_orientation, gain_orientation) =
        orientations_for_export(&meta, gain.item_id, exif_orientation)?;
    let primary = orient_component(primary, primary_orientation)?;
    let gain_image = orient_component(gain.image, gain_orientation)?;
    validate_companion_geometry(&primary, &gain_image)?;

    let exif_tiff = bare_tiff_from_heif_exif(data)?;
    finish_export(
        primary,
        gain_image,
        gain.metadata,
        gain.exact_iso_parameters,
        exif_tiff,
        primary_orientation,
        quality,
        build_xmp,
    )
}

/// Export from a gain-map JPEG source (Google Ultra HDR / ISO 21496-1 / Apple
/// HDR JPEG, including OPPO camera JPEGs). The base JPEG and the MPF gain map
/// share the capture frame, so both follow the Exif Orientation; the result is
/// rebuilt through the same encoder and readback checks as HEIF sources.
fn export_from_gain_map_jpeg<F>(
    data: &[u8],
    quality: u8,
    build_xmp: F,
) -> Result<HeifStaticHdrJpegExport, String>
where
    F: FnOnce(usize) -> Result<Option<Vec<u8>>, String>,
{
    let (info, mut metadata) = gain_map_jpeg_source(data)?;

    let icc_profile =
        crate::jpeg_color::read_rgb_icc(data).map_err(|error| invalid("ICC profile", error))?;
    let (pixels, width, height) = crate::jpeg_decode::decode_jpeg_to_rgb(data)
        .map_err(|error| invalid("primary decode", error.to_string()))?;
    let primary = ComponentImage {
        width,
        height,
        channels: 3,
        pixels,
        icc_profile,
        nclx: heif_item_decode::Nclx::default(),
    };
    let (pixels, width, height) = crate::jpeg_decode::decode_jpeg_to_rgb(&info.gainmap_jpeg)
        .map_err(|error| invalid("gain-map decode", error.to_string()))?;
    let gain_image = ComponentImage {
        width,
        height,
        channels: 3,
        pixels,
        icc_profile: None,
        nclx: heif_item_decode::Nclx::default(),
    };

    let orientation = info
        .exif_tiff
        .as_deref()
        .map(crate::exif::parse_exif_orientation)
        .transpose()
        .map_err(|error| invalid("Exif orientation", error))?
        .unwrap_or(ExifOrientation::Normal);
    let primary = orient_component(primary, orientation)?;
    let gain_image = orient_component(gain_image, orientation)?;
    validate_companion_geometry(&primary, &gain_image)?;

    let exif_tiff = info.exif_tiff.map(|mut tiff| {
        crate::exif::normalize_tiff_orientation(&mut tiff);
        tiff
    });
    finish_export(
        primary,
        gain_image,
        metadata,
        None,
        exif_tiff,
        orientation,
        quality,
        build_xmp,
    )
}

/// Parse a gain-map JPEG source and check everything a JPEG export needs from
/// its metadata before any pixel work. `pipeline::plan_output` calls this too,
/// so the plan refuses exactly the JPEG sources a run refuses.
pub(crate) fn gain_map_jpeg_source(
    data: &[u8],
) -> Result<(crate::uhdr_jpeg::UhdrJpeg, IsoMeta), String> {
    let (info, kind) = crate::uhdr_jpeg::parse_with_kind(data)
        .map_err(|error| invalid("gain-map JPEG parse", error))?
        .ok_or_else(|| invalid("gain-map JPEG parse", "input is not a JPEG"))?;
    if matches!(kind, crate::uhdr_jpeg::GainMapKind::Identity) {
        return Err(invalid("locate", NO_JPEG_GAIN_MAP));
    }
    let mut metadata = crate::iso21496::build_iso_metadata_from_uhdr(&info.meta_floats)
        .map_err(|error| invalid("gain metadata", error))?;
    metadata.use_base_color_space = info.use_base_color_space;
    crate::iso21496::validate_iso_meta(&metadata)
        .map_err(|error| invalid("gain metadata", error))?;
    if metadata.base_rendition_is_hdr {
        return Err(invalid("gain metadata", HDR_BASE_JPEG));
    }
    Ok((info, metadata))
}

/// Why a JPEG whose gain map maps HDR down to SDR cannot become the
/// SDR-base dual-layer JPEG this export writes.
pub(crate) const HDR_BASE_JPEG: &str =
    "an HDR base rendition cannot be exported as this SDR-base JPEG";

/// Why a plain SDR JPEG cannot become a dual-layer HDR JPEG. Shared with
/// `pipeline::plan_output` so the plan refuses exactly what a run refuses.
pub(crate) const NO_JPEG_GAIN_MAP: &str =
    "JPEG source has no gain map, so there is no HDR layer to export";

/// Encode presentation-oriented primary and gain images, assemble the
/// dual-layer JPEG and read the ISO operation back.
#[allow(clippy::too_many_arguments)]
fn finish_export<F>(
    primary: ComponentImage,
    gain_image: ComponentImage,
    metadata: IsoMeta,
    exact_iso_parameters: Option<Vec<u8>>,
    exif_tiff: Option<Vec<u8>>,
    orientation_applied: ExifOrientation,
    quality: u8,
    build_xmp: F,
) -> Result<HeifStaticHdrJpegExport, String>
where
    F: FnOnce(usize) -> Result<Option<Vec<u8>>, String>,
{
    let primary_jpeg = jpeg_export::encode_jpeg_with_quality(
        primary.width,
        primary.height,
        primary.channels,
        &primary.pixels,
        quality,
    )?;
    let gain_quality = quality.max(jpeg_export::JPEG_QUALITY);
    let gain_jpeg = jpeg_export::encode_jpeg_with_quality(
        gain_image.width,
        gain_image.height,
        gain_image.channels,
        &gain_image.pixels,
        gain_quality,
    )?;
    let assemble = |xmp: Option<&[u8]>| -> Result<HdrJpegExport, String> {
        let static_metadata = StaticJpegMetadata {
            exif_tiff: exif_tiff.as_deref(),
            icc_profile: primary.icc_profile.as_deref(),
            xmp_packet: xmp,
        };
        if let Some(exact) = &exact_iso_parameters {
            jpeg_export::assemble_hdr_jpeg_with_iso_parameters(
                &primary_jpeg,
                &gain_jpeg,
                &metadata,
                static_metadata,
                exact,
            )
        } else {
            jpeg_export::assemble_hdr_jpeg(&primary_jpeg, &gain_jpeg, &metadata, static_metadata)
        }
    };
    let baseline = assemble(None)?;
    let assembled = if let Some(xmp_bytes) = build_xmp(baseline.gain_map_len())? {
        assemble(Some(&xmp_bytes))?
    } else {
        baseline
    };
    validate_finished_jpeg(&assembled.bytes, &metadata)?;

    let HdrJpegExport {
        bytes,
        primary_range,
        gain_map_range,
    } = assembled;
    Ok(HeifStaticHdrJpegExport {
        bytes,
        primary_range,
        gain_map_range,
        iso_metadata: metadata,
        primary_width: primary.width,
        primary_height: primary.height,
        gain_map_width: gain_image.width,
        gain_map_height: gain_image.height,
        orientation_applied,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::isobmff::{IpmaEntry, ParsedMeta, PropertyInfo};

    fn transform_meta(primary_turns: Option<u8>, gain_turns: Option<u8>) -> ParsedMeta {
        let mut props = Vec::new();
        let mut primary_associations = Vec::new();
        let mut gain_associations = Vec::new();
        if let Some(turns) = primary_turns {
            props.push(PropertyInfo {
                index: 1,
                ptype: "irot".into(),
                raw: crate::isobmff::make_irot_box(turns),
            });
            primary_associations.push((1, true));
        }
        if let Some(turns) = gain_turns {
            props.push(PropertyInfo {
                index: 2,
                ptype: "irot".into(),
                raw: crate::isobmff::make_irot_box(turns),
            });
            gain_associations.push((2, true));
        }
        ParsedMeta {
            iloc_entries: Vec::new(),
            ipma_entries: vec![
                IpmaEntry {
                    item_id: 1,
                    associations: primary_associations,
                },
                IpmaEntry {
                    item_id: 2,
                    associations: gain_associations,
                },
            ],
            ipma_flags: 0,
            items: Vec::new(),
            refs: Vec::new(),
            props,
            primary_id: 1,
            pitm_version: 0,
            iinf_version: 0,
        }
    }

    #[test]
    fn zero_turn_primary_makes_untransformed_gain_follow_exif_frame() {
        let meta = transform_meta(Some(0), None);
        let (primary, gain) =
            orientations_for_export(&meta, Some(2), ExifOrientation::Rotate90Clockwise).unwrap();
        assert_eq!(primary, ExifOrientation::Normal);
        assert_eq!(gain, ExifOrientation::Rotate90Clockwise);
    }

    #[test]
    fn nonzero_primary_transform_is_shared_by_untransformed_gain() {
        let meta = transform_meta(Some(1), None);
        let (primary, gain) =
            orientations_for_export(&meta, Some(2), ExifOrientation::Rotate90Clockwise).unwrap();
        assert_eq!(primary, ExifOrientation::Rotate90CounterClockwise);
        assert_eq!(gain, ExifOrientation::Rotate90CounterClockwise);
    }

    #[test]
    fn exif_orientation_is_only_a_fallback_without_container_transforms() {
        let meta = transform_meta(None, None);
        let (primary, gain) =
            orientations_for_export(&meta, Some(2), ExifOrientation::FlipHorizontal).unwrap();
        assert_eq!(primary, ExifOrientation::FlipHorizontal);
        assert_eq!(gain, ExifOrientation::FlipHorizontal);
    }

    #[test]
    fn conflicting_primary_and_gain_transforms_are_rejected() {
        let meta = transform_meta(Some(1), Some(3));
        let error = orientations_for_export(&meta, Some(2), ExifOrientation::Normal).unwrap_err();
        assert!(error.contains("disagree"), "{error}");
    }

    #[test]
    fn companion_geometry_rejects_incompatible_aspect_ratios() {
        let primary = ComponentImage {
            width: 4000,
            height: 3000,
            channels: 3,
            pixels: Vec::new(),
            icc_profile: None,
            nclx: crate::heif_item_decode::Nclx::default(),
        };
        let mut gain = ComponentImage {
            width: 1000,
            height: 1000,
            channels: 1,
            pixels: Vec::new(),
            icc_profile: None,
            nclx: crate::heif_item_decode::Nclx::default(),
        };
        let error = validate_companion_geometry(&primary, &gain).unwrap_err();
        assert!(error.contains("aspect mismatch"), "{error}");
        gain.height = 750;
        assert!(validate_companion_geometry(&primary, &gain).is_ok());
    }
}
