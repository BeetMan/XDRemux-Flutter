//! Synthetic dual-layer HDR JPEG assembly tests. No photographic fixtures are
//! needed: the tests independently decode tiny generated pixel planes and then
//! validate the container-level MPF/ISO/ICC/Exif layout byte-for-byte.

use xdremux_core::iso21496::IsoMeta;
use xdremux_core::jpeg_export::{
    assemble_dual_layer_jpeg, assemble_hdr_jpeg, encode_jpeg, index_dual_layer_jpeg,
    strip_assembly_owned_segments, AppSegment, DualLayerJpegAssembly, StaticJpegMetadata,
    ISO_GAIN_MAP_APP2_IDENTIFIER, MPF_APP2_IDENTIFIER,
};

fn mono_metadata() -> IsoMeta {
    IsoMeta {
        gain_map_min: vec![0.0],
        gain_map_max: vec![1.25],
        gamma: vec![0.8],
        offset_sdr: vec![0.015625],
        offset_hdr: vec![0.03125],
        hdr_capacity_min: 0.0,
        hdr_capacity_max: 2.375,
        base_rendition_is_hdr: false,
        scale: 5.192,
        channel_count: 1,
        use_base_color_space: true,
    }
}

fn rgb_metadata() -> IsoMeta {
    IsoMeta {
        gain_map_min: vec![0.0, -0.125, 0.0625],
        gain_map_max: vec![1.25, 1.125, 1.5],
        gamma: vec![0.8, 0.875, 0.75],
        offset_sdr: vec![0.015625, 0.02, 0.025],
        offset_hdr: vec![0.03125, 0.03, 0.04],
        hdr_capacity_min: 0.25,
        hdr_capacity_max: 2.375,
        base_rendition_is_hdr: false,
        scale: 5.192,
        channel_count: 3,
        use_base_color_space: true,
    }
}

fn expected_ratio_floats(meta: &IsoMeta) -> Vec<f32> {
    let mut out = vec![0.0f32; 20];
    for channel in 0..meta.channel_count {
        out[channel] = 2.0f32.powf(meta.gain_map_min[channel]);
        out[4 + channel] = 2.0f32.powf(meta.gain_map_max[channel]);
        out[7 + channel] = meta.gamma[channel];
        out[10 + channel] = meta.offset_sdr[channel];
        out[13 + channel] = meta.offset_hdr[channel];
    }
    if meta.channel_count == 1 {
        for start in [0usize, 4, 7, 10, 13] {
            out[start + 1] = out[start];
            out[start + 2] = out[start];
        }
    }
    out[16] = 2.0f32.powf(meta.hdr_capacity_min);
    out[17] = 2.0f32.powf(meta.hdr_capacity_max);
    out[18] = out[17];
    out
}

#[derive(Debug)]
struct IsoWireParams {
    channel_count: usize,
    use_base_color_space: bool,
    hdr_capacity_min: f64,
    hdr_capacity_max: f64,
    gain_map_min: Vec<f64>,
    gain_map_max: Vec<f64>,
    gamma: Vec<f64>,
    offset_sdr: Vec<f64>,
    offset_hdr: Vec<f64>,
}

fn read_u16_be(bytes: &[u8], cursor: &mut usize) -> u16 {
    let value = u16::from_be_bytes(bytes[*cursor..*cursor + 2].try_into().unwrap());
    *cursor += 2;
    value
}

fn read_wire_rational(bytes: &[u8], cursor: &mut usize, signed: bool) -> (i64, u32, f64) {
    let numerator = if signed {
        i64::from(i32::from_be_bytes(
            bytes[*cursor..*cursor + 4].try_into().unwrap(),
        ))
    } else {
        i64::from(u32::from_be_bytes(
            bytes[*cursor..*cursor + 4].try_into().unwrap(),
        ))
    };
    *cursor += 4;
    let denominator = u32::from_be_bytes(bytes[*cursor..*cursor + 4].try_into().unwrap());
    *cursor += 4;
    assert_ne!(denominator, 0, "ISO rational denominator must be nonzero");
    (
        numerator,
        denominator,
        numerator as f64 / f64::from(denominator),
    )
}

fn iso_parameter_payload<'a>(bytes: &'a [u8], range: std::ops::Range<usize>) -> &'a [u8] {
    let image = xdremux_core::jpeg_export::scan_jpeg_image_at(bytes, range.start)
        .expect("scan gain JPEG for ISO APP2");
    assert_eq!(image.range, range);
    image
        .segments
        .iter()
        .filter(|segment| segment.marker == 0xe2)
        .filter_map(|segment| bytes.get(segment.payload.clone()))
        .find_map(|payload| payload.strip_prefix(ISO_GAIN_MAP_APP2_IDENTIFIER))
        .expect("gain JPEG carries ISO parameters")
}

fn iso_wire_params(bytes: &[u8], range: std::ops::Range<usize>) -> IsoWireParams {
    let payload = iso_parameter_payload(bytes, range);
    let mut cursor = 0usize;
    assert_eq!(read_u16_be(payload, &mut cursor), 0, "ISO minimum version");
    assert_eq!(read_u16_be(payload, &mut cursor), 0, "ISO writer version");
    let flags = payload[cursor];
    cursor += 1;
    assert_eq!(flags & 0x3f, 0, "ISO JPEG reserved flags must be zero");
    let channel_count = if flags & 0x80 != 0 { 3 } else { 1 };
    let use_base_color_space = flags & 0x40 != 0;
    let (_, _, hdr_capacity_min) = read_wire_rational(payload, &mut cursor, false);
    let (_, _, hdr_capacity_max) = read_wire_rational(payload, &mut cursor, false);
    let mut gain_map_min = Vec::new();
    let mut gain_map_max = Vec::new();
    let mut gamma = Vec::new();
    let mut offset_sdr = Vec::new();
    let mut offset_hdr = Vec::new();
    for _ in 0..channel_count {
        gain_map_min.push(read_wire_rational(payload, &mut cursor, true).2);
        gain_map_max.push(read_wire_rational(payload, &mut cursor, true).2);
        gamma.push(read_wire_rational(payload, &mut cursor, false).2);
        offset_sdr.push(read_wire_rational(payload, &mut cursor, true).2);
        offset_hdr.push(read_wire_rational(payload, &mut cursor, true).2);
    }
    assert_eq!(
        cursor,
        payload.len(),
        "ISO parameter payload has trailing bytes"
    );
    IsoWireParams {
        channel_count,
        use_base_color_space,
        hdr_capacity_min,
        hdr_capacity_max,
        gain_map_min,
        gain_map_max,
        gamma,
        offset_sdr,
        offset_hdr,
    }
}

fn assert_wire_close(actual: f64, expected: f32, label: &str) {
    let expected = f64::from(expected);
    let tolerance = 2e-6f64.max(expected.abs() * 1e-6);
    assert!(
        (actual - expected).abs() <= tolerance,
        "{label}: wire {actual}, expected {expected}"
    );
}

fn assert_iso_wire_matches(bytes: &[u8], range: std::ops::Range<usize>, metadata: &IsoMeta) {
    let wire = iso_wire_params(bytes, range);
    assert_eq!(wire.channel_count, metadata.channel_count);
    assert_eq!(wire.use_base_color_space, metadata.use_base_color_space);
    assert_wire_close(
        wire.hdr_capacity_min,
        metadata.hdr_capacity_min,
        "hdr_capacity_min",
    );
    assert_wire_close(
        wire.hdr_capacity_max,
        metadata.hdr_capacity_max,
        "hdr_capacity_max",
    );
    for channel in 0..metadata.channel_count {
        assert_wire_close(
            wire.gain_map_min[channel],
            metadata.gain_map_min[channel],
            "gain_map_min",
        );
        assert_wire_close(
            wire.gain_map_max[channel],
            metadata.gain_map_max[channel],
            "gain_map_max",
        );
        assert_wire_close(wire.gamma[channel], metadata.gamma[channel], "gamma");
        assert_wire_close(
            wire.offset_sdr[channel],
            metadata.offset_sdr[channel],
            "offset_sdr",
        );
        assert_wire_close(
            wire.offset_hdr[channel],
            metadata.offset_hdr[channel],
            "offset_hdr",
        );
    }
}

fn assert_floats_close(actual: &[f32], expected: &[f32]) {
    assert_eq!(actual.len(), expected.len());
    for (index, (&actual, &expected)) in actual.iter().zip(expected).enumerate() {
        let tolerance = 2e-5f32.max(expected.abs() * 2e-6);
        assert!(
            (actual - expected).abs() <= tolerance,
            "float {index}: actual {actual}, expected {expected}"
        );
    }
}

fn rgb_pixels(width: usize, height: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(width * height * 3);
    for y in 0..height {
        for x in 0..width {
            // Smooth low-frequency planes: JPEG q95 is intentionally lossy, so
            // the comparison should measure encoder round-trip error rather
            // than alias a synthetic one-pixel checkerboard.
            out.push(
                (x as u8)
                    .saturating_mul(3)
                    .saturating_add((y as u8).saturating_mul(2)),
            );
            out.push(
                (x as u8)
                    .saturating_mul(2)
                    .saturating_add((y as u8).saturating_mul(3)),
            );
            out.push(
                (x as u8)
                    .saturating_mul(2)
                    .saturating_add((y as u8).saturating_mul(2))
                    .saturating_add(40),
            );
        }
    }
    out
}

fn luma_pixels(width: usize, height: usize) -> Vec<u8> {
    (0..height)
        .flat_map(|y| {
            (0..width).map(move |x| {
                (x as u8)
                    .saturating_mul(7)
                    .saturating_add((y as u8).saturating_mul(5))
            })
        })
        .collect()
}

fn tiny_exif_tiff() -> Vec<u8> {
    // II, magic 42, one IFD0 entry: Orientation SHORT 1 = 1.
    let mut tiff = b"II*\0\x08\0\0\0".to_vec();
    tiff.extend_from_slice(&1u16.to_le_bytes());
    tiff.extend_from_slice(&0x0112u16.to_le_bytes());
    tiff.extend_from_slice(&3u16.to_le_bytes());
    tiff.extend_from_slice(&1u32.to_le_bytes());
    tiff.extend_from_slice(&1u16.to_le_bytes());
    tiff.extend_from_slice(&[0, 0]);
    tiff.extend_from_slice(&0u32.to_le_bytes());
    tiff
}

fn decode_rgb(jpeg: &[u8]) -> (Vec<u8>, u32, u32) {
    xdremux_core::jpeg_decode::decode_jpeg_to_rgb(jpeg).expect("decode RGB JPEG")
}

fn decode_gray(jpeg: &[u8]) -> (Vec<u8>, u32, u32) {
    xdremux_core::jpeg_decode::decode_jpeg_to_gray(jpeg).expect("decode gray JPEG")
}

fn mean_max_error(a: &[u8], b: &[u8]) -> (f64, u8) {
    assert_eq!(a.len(), b.len());
    let mut sum = 0u64;
    let mut max = 0u8;
    for (&a, &b) in a.iter().zip(b) {
        let diff = a.abs_diff(b);
        sum += u64::from(diff);
        max = max.max(diff);
    }
    (sum as f64 / a.len() as f64, max)
}

fn find_app_payload<'a>(
    image: &xdremux_core::jpeg_export::JpegImage,
    data: &'a [u8],
    marker: u8,
    prefix: &[u8],
) -> Option<&'a [u8]> {
    image.segments.iter().find_map(|segment| {
        (segment.marker == marker)
            .then(|| data.get(segment.payload.clone()))
            .flatten()
            .and_then(|payload| payload.strip_prefix(prefix))
    })
}

fn assemble_mono(
    xmp_len: usize,
) -> (
    xdremux_core::jpeg_export::HdrJpegExport,
    Vec<u8>,
    Vec<u8>,
    Vec<u8>,
    Vec<u8>,
    Vec<u8>,
) {
    let primary_rgb = rgb_pixels(32, 24);
    let gain_luma = luma_pixels(16, 12);
    let primary = encode_jpeg(32, 24, 3, &primary_rgb).unwrap();
    let gain = encode_jpeg(16, 12, 1, &gain_luma).unwrap();
    let exif = tiny_exif_tiff();
    // 70,001 bytes forces two ICC APP2 chunks while remaining small in memory.
    let icc: Vec<u8> = (0..70_001u32).map(|i| (i % 251) as u8).collect();
    let xmp_text = format!(
        "<x:xmpmeta xmlns:x='adobe:ns:meta/'>{}</x:xmpmeta>",
        "a".repeat(xmp_len)
    );
    let output = assemble_hdr_jpeg(
        &primary,
        &gain,
        &mono_metadata(),
        StaticJpegMetadata {
            exif_tiff: Some(&exif),
            icc_profile: Some(&icc),
            xmp_packet: Some(xmp_text.as_bytes()),
        },
    )
    .unwrap();
    (
        output,
        primary_rgb,
        gain_luma,
        exif,
        icc,
        xmp_text.into_bytes(),
    )
}

#[test]
fn mono_gain_map_layout_roundtrips_with_multipart_icc_exif_and_xmp() {
    for xmp_len in [0usize, 977, 12_345] {
        let (output, primary_rgb, gain_luma, exif, icc, xmp) = assemble_mono(xmp_len);
        let index = index_dual_layer_jpeg(&output.bytes).unwrap();
        assert!(index.base_has_iso_declaration);
        assert!(index.gain_map_has_iso_parameters);
        assert!(index.base_has_icc);
        assert!(!index.gain_map_has_icc);
        assert_eq!(index.mp.image_count, 2);
        assert_eq!(index.mp.entries.len(), 2);
        assert_eq!(
            index.mp.entries[0].image_size as usize,
            output.primary_len()
        );
        assert_eq!(index.mp.entries[0].data_offset, 0);
        assert_eq!(
            index.mp.entries[1].image_size as usize,
            output.gain_map_len()
        );
        assert_eq!(index.base.range.end, index.gain_map.range.start);
        assert_eq!(
            index.gain_map.range.start - index.mpf_tiff_start,
            index.mp.entries[1].data_offset as usize,
            "the second MP offset is relative to the TIFF header and moves with XMP/ICC size"
        );
        assert_eq!(
            &output.bytes[output.primary_range.clone()],
            &output.bytes[index.base.range.clone()]
        );
        assert_eq!(
            output.bytes[index.base.range.end..index.base.range.end + 2],
            [0xff, 0xd8]
        );

        let base_jpeg = &output.bytes[index.base.range.clone()];
        let gain_jpeg = &output.bytes[index.gain_map.range.clone()];
        let (decoded_base, width, height) = decode_rgb(base_jpeg);
        assert_eq!((width, height), (32, 24));
        let (mean, max) = mean_max_error(&decoded_base, &primary_rgb);
        assert!(mean < 2.0, "primary mean error {mean}");
        assert!(max < 24, "primary max error {max}");
        let (decoded_gain, width, height) = decode_gray(gain_jpeg);
        assert_eq!((width, height), (16, 12));
        let (mean, max) = mean_max_error(&decoded_gain, &gain_luma);
        assert!(mean < 2.0, "gain mean error {mean}");
        assert!(max < 24, "gain max error {max}");

        assert_eq!(
            find_app_payload(&index.base, &output.bytes, 0xe1, b"Exif\0\0"),
            Some(exif.as_slice()),
            "source TIFF must survive byte-exactly inside APP1"
        );
        assert_eq!(
            find_app_payload(
                &index.base,
                &output.bytes,
                0xe1,
                b"http://ns.adobe.com/xap/1.0/\0"
            ),
            Some(xmp.as_slice())
        );
        assert_eq!(
            index.base.icc_profile(&output.bytes).unwrap(),
            Some(icc.clone())
        );

        let parsed = xdremux_core::uhdr_jpeg::parse(&output.bytes)
            .unwrap()
            .expect("assembled output must parse as Ultra HDR JPEG");
        assert!(parsed.use_base_color_space);
        assert_floats_close(
            &parsed.meta_floats,
            &expected_ratio_floats(&mono_metadata()),
        );
        assert_iso_wire_matches(
            &output.bytes,
            output.gain_map_range.clone(),
            &mono_metadata(),
        );
        let (parsed_gain, width, height) = decode_gray(&parsed.gainmap_jpeg);
        assert_eq!((width, height), (16, 12));
        let (mean, max) = mean_max_error(&parsed_gain, &gain_luma);
        assert!(mean < 2.0 && max < 24);
    }
}

#[test]
fn rgb_gain_map_serializes_three_channel_iso_metadata() {
    let primary = encode_jpeg(24, 16, 3, &rgb_pixels(24, 16)).unwrap();
    let gain_rgb = rgb_pixels(12, 8);
    let gain = encode_jpeg(12, 8, 3, &gain_rgb).unwrap();
    let metadata = rgb_metadata();
    let output =
        assemble_hdr_jpeg(&primary, &gain, &metadata, StaticJpegMetadata::default()).unwrap();
    let index = index_dual_layer_jpeg(&output.bytes).unwrap();

    let iso = index
        .gain_map
        .segments
        .iter()
        .filter(|segment| segment.marker == 0xe2)
        .find_map(|segment| {
            output.bytes[segment.payload.clone()].strip_prefix(ISO_GAIN_MAP_APP2_IDENTIFIER)
        })
        .expect("gain ISO APP2");
    assert_eq!(iso[4] & 0x80, 0x80, "multichannel metadata flag");
    assert_eq!(iso[4] & 0x40, 0x40, "base-color-space flag");

    let parsed = xdremux_core::uhdr_jpeg::parse(&output.bytes)
        .unwrap()
        .expect("assembled RGB output parses");
    assert_floats_close(&parsed.meta_floats, &expected_ratio_floats(&metadata));
    assert_iso_wire_matches(&output.bytes, output.gain_map_range.clone(), &metadata);
    let (decoded, width, height) = decode_rgb(&parsed.gainmap_jpeg);
    assert_eq!((width, height), (12, 8));
    let (mean, max) = mean_max_error(&decoded, &gain_rgb);
    assert!(mean < 2.0 && max < 24);
}

#[test]
fn binary_rationals_survive_iso_serialization_without_requantization() {
    let primary = encode_jpeg(16, 16, 3, &rgb_pixels(16, 16)).unwrap();
    let gain = encode_jpeg(8, 8, 1, &luma_pixels(8, 8)).unwrap();
    let metadata = mono_metadata();
    let output =
        assemble_hdr_jpeg(&primary, &gain, &metadata, StaticJpegMetadata::default()).unwrap();
    let payload = iso_parameter_payload(&output.bytes, output.gain_map_range.clone());
    assert_ne!(payload[4] & 0x40, 0, "base-color-space flag must be set");

    // Exact binary fractions should not be needlessly requantized. Payload
    // layout after two version u16s and the flag byte is two unsigned headroom
    // rationals followed by min/max/gamma/SDR-offset/HDR-offset for channel 0.
    let unsigned_at = |at: usize| {
        (
            u32::from_be_bytes(payload[at..at + 4].try_into().unwrap()),
            u32::from_be_bytes(payload[at + 4..at + 8].try_into().unwrap()),
        )
    };
    let signed_at = |at: usize| {
        (
            i32::from_be_bytes(payload[at..at + 4].try_into().unwrap()),
            u32::from_be_bytes(payload[at + 4..at + 8].try_into().unwrap()),
        )
    };
    assert_eq!(unsigned_at(13), (19, 8), "hdr_capacity_max 2.375");
    assert_eq!(signed_at(29), (5, 4), "gain_map_max 1.25");
    assert_eq!(signed_at(45), (1, 64), "offset_sdr 0.015625");
    assert_eq!(signed_at(53), (1, 32), "offset_hdr 0.03125");
    for at in [5usize, 13, 21, 29, 37, 45, 53] {
        let denominator = u32::from_be_bytes(payload[at + 4..at + 8].try_into().unwrap());
        assert_ne!(denominator, 0, "zero denominator at {at}");
    }

    let parsed = xdremux_core::uhdr_jpeg::parse(&output.bytes)
        .unwrap()
        .expect("assembled output parses");
    assert!(parsed.use_base_color_space);
    assert_iso_wire_matches(&output.bytes, output.gain_map_range.clone(), &metadata);
}

#[test]
fn signed_negative_iso_offsets_survive_assembly_and_readback() {
    let primary = encode_jpeg(16, 16, 3, &rgb_pixels(16, 16)).unwrap();
    let gain = encode_jpeg(8, 8, 1, &luma_pixels(8, 8)).unwrap();
    let mut metadata = mono_metadata();
    metadata.offset_sdr[0] = -0.25;
    metadata.offset_hdr[0] = -0.5;
    let output =
        assemble_hdr_jpeg(&primary, &gain, &metadata, StaticJpegMetadata::default()).unwrap();
    assert_iso_wire_matches(&output.bytes, output.gain_map_range.clone(), &metadata);
    let parsed = xdremux_core::uhdr_jpeg::parse(&output.bytes)
        .unwrap()
        .expect("assembled output parses");
    assert_eq!(&parsed.meta_floats[10..13], &[-0.25; 3]);
    assert_eq!(&parsed.meta_floats[13..16], &[-0.5; 3]);
}

#[test]
fn alternate_gain_application_color_space_is_rejected_without_gain_icc() {
    let primary = encode_jpeg(16, 16, 3, &rgb_pixels(16, 16)).unwrap();
    let gain = encode_jpeg(8, 8, 1, &luma_pixels(8, 8)).unwrap();
    let mut metadata = mono_metadata();
    metadata.use_base_color_space = false;
    let error =
        assemble_hdr_jpeg(&primary, &gain, &metadata, StaticJpegMetadata::default()).unwrap_err();
    assert!(
        error.contains("alternate gain application color space"),
        "{error}"
    );
}

#[test]
fn finite_but_unrepresentable_iso_rationals_are_rejected_before_writing() {
    let primary = encode_jpeg(16, 16, 3, &rgb_pixels(16, 16)).unwrap();
    let gain = encode_jpeg(8, 8, 1, &luma_pixels(8, 8)).unwrap();
    let mut metadata = mono_metadata();
    metadata.hdr_capacity_max = f32::MAX;
    let error =
        assemble_hdr_jpeg(&primary, &gain, &metadata, StaticJpegMetadata::default()).unwrap_err();
    assert!(error.contains("out of range"), "{error}");

    let mut metadata = mono_metadata();
    metadata.offset_sdr[0] = f32::NAN;
    let error =
        assemble_hdr_jpeg(&primary, &gain, &metadata, StaticJpegMetadata::default()).unwrap_err();
    assert!(error.contains("finite"), "{error}");
}

#[test]
fn assembler_rejects_inputs_already_carrying_mpf_or_iso_and_strip_removes_owned_carriers() {
    let primary = encode_jpeg(16, 16, 3, &rgb_pixels(16, 16)).unwrap();
    let gain = encode_jpeg(8, 8, 1, &luma_pixels(8, 8)).unwrap();
    let first = assemble_hdr_jpeg(
        &primary,
        &gain,
        &mono_metadata(),
        StaticJpegMetadata::default(),
    )
    .unwrap();
    let index = index_dual_layer_jpeg(&first.bytes).unwrap();
    let owned_base = &first.bytes[index.base.range.clone()];

    let error = assemble_dual_layer_jpeg(&DualLayerJpegAssembly {
        base: owned_base,
        gain_map: &gain,
        base_segments: &[],
        gain_segments: &[],
    })
    .unwrap_err();
    assert!(error.contains("already declares an MPF index"), "{error}");

    let stripped = strip_assembly_owned_segments(owned_base).unwrap();
    let stripped_image = xdremux_core::jpeg_export::scan_jpeg_images(&stripped)
        .unwrap()
        .remove(0);
    for segment in &stripped_image.segments {
        if segment.marker != 0xe2 {
            continue;
        }
        let payload = &stripped[segment.payload.clone()];
        assert!(!payload.starts_with(MPF_APP2_IDENTIFIER));
        assert!(!payload.starts_with(ISO_GAIN_MAP_APP2_IDENTIFIER));
    }

    // The stripped primary can be indexed again with fresh carriers.
    let second = assemble_hdr_jpeg(
        &stripped,
        &gain,
        &mono_metadata(),
        StaticJpegMetadata::default(),
    )
    .unwrap();
    index_dual_layer_jpeg(&second.bytes).unwrap();
}

#[test]
fn readback_rejects_corrupt_mpf_offsets_and_duplicate_iso_declarations() {
    let primary = encode_jpeg(16, 16, 3, &rgb_pixels(16, 16)).unwrap();
    let gain = encode_jpeg(8, 8, 1, &luma_pixels(8, 8)).unwrap();
    let output = assemble_hdr_jpeg(
        &primary,
        &gain,
        &mono_metadata(),
        StaticJpegMetadata::default(),
    )
    .unwrap();
    let index = index_dual_layer_jpeg(&output.bytes).unwrap();
    let mpf_segment = index
        .base
        .segments
        .iter()
        .find(|segment| {
            segment.marker == 0xe2
                && output.bytes[segment.payload.clone()].starts_with(MPF_APP2_IDENTIFIER)
        })
        .unwrap();
    let mut corrupt = output.bytes.clone();
    // MPF payload = MPF\0 + TIFF. TIFF entries start at byte 50 of the TIFF;
    // the second entry's data offset is eight bytes into its 16-byte record.
    let offset_pos = mpf_segment.payload.start + 4 + 50 + 16 + 8;
    corrupt[offset_pos] = corrupt[offset_pos].wrapping_add(1);
    let error = index_dual_layer_jpeg(&corrupt).unwrap_err();
    assert!(error.contains("second MP entry"), "{error}");

    let mut declaration = ISO_GAIN_MAP_APP2_IDENTIFIER.to_vec();
    declaration.extend_from_slice(&[0, 0, 0, 0]);
    let duplicate = assemble_dual_layer_jpeg(&DualLayerJpegAssembly {
        base: &primary,
        gain_map: &gain,
        base_segments: &[
            AppSegment {
                marker: 0xe2,
                payload: &declaration,
            },
            AppSegment {
                marker: 0xe2,
                payload: &declaration,
            },
        ],
        gain_segments: &[],
    })
    .unwrap();
    let error = index_dual_layer_jpeg(&duplicate).unwrap_err();
    assert!(error.contains("duplicate ISO"), "{error}");
}

#[test]
fn invalid_gain_metadata_is_rejected_before_writing() {
    let primary = encode_jpeg(16, 16, 3, &rgb_pixels(16, 16)).unwrap();
    let gain = encode_jpeg(8, 8, 1, &luma_pixels(8, 8)).unwrap();
    let mut bad = mono_metadata();
    bad.gain_map_max[0] = -0.5;
    let error =
        assemble_hdr_jpeg(&primary, &gain, &bad, StaticJpegMetadata::default()).unwrap_err();
    assert!(error.contains("reversed ISO gain-map range"), "{error}");

    let mut hdr_base = mono_metadata();
    hdr_base.base_rendition_is_hdr = true;
    let error =
        assemble_hdr_jpeg(&primary, &gain, &hdr_base, StaticJpegMetadata::default()).unwrap_err();
    assert!(error.contains("HDR-base"), "{error}");
}

#[test]
fn gain_component_count_must_match_iso_metadata_before_assembly() {
    let primary = encode_jpeg(16, 16, 3, &rgb_pixels(16, 16)).unwrap();
    let mono_gain = encode_jpeg(8, 8, 1, &luma_pixels(8, 8)).unwrap();
    let error = assemble_hdr_jpeg(
        &primary,
        &mono_gain,
        &rgb_metadata(),
        StaticJpegMetadata::default(),
    )
    .unwrap_err();
    assert!(error.contains("ISO metadata declares 3"), "{error}");

    let gray_primary = encode_jpeg(16, 16, 1, &luma_pixels(16, 16)).unwrap();
    let error = assemble_hdr_jpeg(
        &gray_primary,
        &mono_gain,
        &mono_metadata(),
        StaticJpegMetadata::default(),
    )
    .unwrap_err();
    assert!(error.contains("expected RGB"), "{error}");
}

#[test]
fn heif_without_any_gain_payload_is_rejected_before_encoding() {
    let source = include_bytes!("fixtures/apple_live_flat_red.heic");
    let error = xdremux_core::jpeg_export::export_static_hdr_jpeg_from_heif(source)
        .expect_err("plain HEIF has no HDR gain payload");
    assert!(
        error.contains("no primary tmap/gain pair")
            || error.contains("no OPPO LHDR/UHDR gain payload"),
        "unexpected error: {error}"
    );
}

#[test]
fn vendored_hevc_decoder_decodes_lossless_monochrome_exactly_including_odd_crop() {
    for (stem, width, height) in [
        ("mono64-lossless", 64u32, 64u32),
        ("mono65x67-lossless", 65, 67),
    ] {
        let stream = std::fs::read(format!("tests/fixtures/{stem}.h265"))
            .or_else(|_| std::fs::read(format!("xdremux/rust/tests/fixtures/{stem}.h265")))
            .expect("mono HEVC fixture");
        let expected = std::fs::read(format!("tests/fixtures/{stem}.y"))
            .or_else(|_| std::fs::read(format!("xdremux/rust/tests/fixtures/{stem}.y")))
            .expect("mono reference luma");
        let mut decoder = rust_h265::Decoder::new();
        let mut frames = Vec::new();
        for nal in rust_h265::parse_annex_b(&stream) {
            if let Some(frame) = decoder.decode_nal(&nal).expect("mono NAL must decode") {
                frames.push(frame);
            }
        }
        while let Some(frame) = decoder.flush() {
            frames.push(frame);
        }
        assert_eq!(frames.len(), 1, "{stem} must contain one frame");
        let frame = frames.remove(0);
        assert_eq!(
            (frame.width, frame.height, frame.bit_depth),
            (width, height, 8)
        );
        let rust_h265::PixelData::U8(luma) = frame.y else {
            panic!("8-bit mono frame must yield u8 luma")
        };
        assert_eq!(luma.len(), expected.len());
        assert_eq!(luma, expected, "{stem} lossless luma mismatch");
    }
}

#[test]
fn vendored_hevc_decoder_decodes_main10_negative_chroma_qp_exactly() {
    // x265 CQP-0 with --cbqpoffs/-crqpoffs -12. At 10-bit depth QpBdOffsetC
    // makes negative chroma QPs legal; clipping them at zero decorrelates
    // chroma while luma still decodes exactly. FFmpeg decoded the checked-in
    // reference planes from the same stream.
    let stream = include_bytes!("fixtures/main10-chroma-qpneg-64x64.h265");
    let reference = include_bytes!("fixtures/main10-chroma-qpneg-64x64.yuv");
    let mut decoder = rust_h265::Decoder::new();
    let mut frames = Vec::new();
    for nal in rust_h265::parse_annex_b(stream) {
        if let Some(frame) = decoder.decode_nal(&nal).expect("Main10 NAL must decode") {
            frames.push(frame);
        }
    }
    while let Some(frame) = decoder.flush() {
        frames.push(frame);
    }
    assert_eq!(frames.len(), 1, "fixture must contain one frame");
    let frame = frames.remove(0);
    assert_eq!((frame.width, frame.height, frame.bit_depth), (64, 64, 10));

    let planes = [&frame.y, &frame.u, &frame.v];
    let mut actual = Vec::new();
    for plane in planes {
        let rust_h265::PixelData::U16(samples) = plane else {
            panic!("10-bit Main10 fixture must yield u16 planes")
        };
        for sample in samples {
            actual.extend_from_slice(&sample.to_le_bytes());
        }
    }
    assert_eq!(actual.len(), reference.len());
    assert_eq!(actual, reference, "Main10 negative-chroma-QP planes differ");
}

// ---------------------------------------------------------------------------
// Real-file A2 probes. Private photographic fixtures stay outside Git; these
// tests are ignored unless the caller explicitly selects them and provides the
// sample paths.
// ---------------------------------------------------------------------------

fn error_metrics(actual: &[u8], expected: &[u8]) -> (f64, u8, u8) {
    assert_eq!(actual.len(), expected.len());
    let mut diffs: Vec<u8> = actual
        .iter()
        .zip(expected)
        .map(|(&a, &e)| a.abs_diff(e))
        .collect();
    let sum: u64 = diffs.iter().map(|&d| u64::from(d)).sum();
    let max = diffs.iter().copied().max().unwrap_or(0);
    diffs.sort_unstable();
    let p99_index = ((diffs.len() - 1) * 99) / 100;
    (sum as f64 / diffs.len() as f64, max, diffs[p99_index])
}

fn output_pair_pixels(
    output: &xdremux_core::jpeg_export::HeifStaticHdrJpegExport,
) -> (Vec<u8>, Vec<u8>) {
    let index = index_dual_layer_jpeg(&output.bytes).unwrap();
    let (base, bw, bh) = decode_rgb(&output.bytes[index.base.range.clone()]);
    assert_eq!((bw, bh), (output.primary_width, output.primary_height));
    let gain = if output.iso_metadata.channel_count == 1 {
        decode_gray(&output.bytes[index.gain_map.range.clone()]).0
    } else {
        decode_rgb(&output.bytes[index.gain_map.range.clone()]).0
    };
    (base, gain)
}

fn imageio_reference_rgb8(input_path: &str) -> (Vec<u8>, u32, u32) {
    // `sips` converts HEIC pixels without applying container irot/imir. Use
    // ImageIO's transformed thumbnail path instead: it is the platform's
    // presentation-oriented decode and therefore an independent orientation
    // reference. The ignored real-sample tests are macOS-only because of it.
    let script = r##"
import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

let args = CommandLine.arguments
let input = URL(fileURLWithPath: args[1])
let output = URL(fileURLWithPath: args[2])
guard let source = CGImageSourceCreateWithURL(input as CFURL, nil) else { fatalError("image source") }
let options: [CFString: Any] = [
    kCGImageSourceCreateThumbnailWithTransform: true,
    kCGImageSourceCreateThumbnailFromImageAlways: true,
]
guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { fatalError("thumbnail") }
guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { fatalError("destination") }
CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
guard CGImageDestinationFinalize(destination) else { fatalError("finalize") }
"##;
    let directory = std::env::temp_dir().join(format!(
        "xdremux-imageio-presented-{}",
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&directory).unwrap();
    let script_path = directory.join("render.swift");
    let reference_path = directory.join("reference.jpg");
    std::fs::write(&script_path, script).unwrap();
    let status = std::process::Command::new("swift")
        .arg(&script_path)
        .arg(input_path)
        .arg(&reference_path)
        .status()
        .expect("swift ImageIO reference failed to start");
    assert!(status.success(), "swift ImageIO reference render failed");
    let bytes = std::fs::read(&reference_path).unwrap();
    let decoded = decode_rgb(&bytes);
    let _ = std::fs::remove_dir_all(&directory);
    decoded
}
fn heif_item_payload(source: &[u8], item_id: u32) -> Option<Vec<u8>> {
    let meta = xdremux_core::isobmff::parse_source_meta(source).expect("parse source meta");
    let entry = meta
        .iloc_entries
        .iter()
        .find(|entry| entry.item_id == item_id)?;
    if entry.data_reference_index != 0 {
        return None;
    }
    let idat = xdremux_core::isobmff::find_idat_box(source);
    let mut payload = Vec::new();
    for &(offset, length) in &entry.extents {
        let base = match entry.construction_method {
            0 => 0usize,
            1 => idat.as_ref()?.data_start,
            _ => return None,
        };
        let start = base.checked_add(usize::try_from(offset).ok()?)?;
        let end = start.checked_add(usize::try_from(length).ok()?)?;
        payload.extend_from_slice(source.get(start..end)?);
    }
    Some(payload)
}

fn source_exif_tiff(source: &[u8]) -> Option<Vec<u8>> {
    let meta = xdremux_core::isobmff::parse_source_meta(source).expect("parse source meta");
    let item = meta.items.iter().find(|item| item.itype == "Exif")?;
    let payload = heif_item_payload(source, item.item_id)?;
    // HEIF Exif starts with a four-byte TIFF-header offset field. Camera
    // writers commonly leave it zero; accept either form and locate the TIFF
    // magic rather than assuming one padding width.
    let tiff_start = payload
        .windows(4)
        .take(17)
        .position(|w| w == b"II*\0" || w == b"MM\0*")?;
    Some(payload[tiff_start..].to_vec())
}

fn source_iso_parameters(source: &[u8]) -> Vec<u8> {
    let meta = xdremux_core::isobmff::parse_source_meta(source).expect("parse source meta");
    let item = meta
        .items
        .iter()
        .find(|item| item.itype == "tmap")
        .expect("standard ISO source carries tmap");
    let payload = heif_item_payload(source, item.item_id).expect("source tmap payload");
    xdremux_core::iso21496::heif_tmap_iso_parameters(&payload)
        .expect("canonical source tmap parameters")
        .to_vec()
}

fn assert_iso_wire_bytes_preserved(
    source: &[u8],
    output: &xdremux_core::jpeg_export::HeifStaticHdrJpegExport,
) {
    let expected = source_iso_parameters(source);
    let actual = iso_parameter_payload(&output.bytes, output.gain_map_range.clone());
    assert_eq!(
        actual,
        expected.as_slice(),
        "standard ISO remux must preserve exact tmap rational bytes"
    );
}

fn assert_exif_preserved_except_orientation(
    source: &[u8],
    output: &xdremux_core::jpeg_export::HeifStaticHdrJpegExport,
) {
    let Some(mut source_exif) = source_exif_tiff(source) else {
        panic!("source carries no Exif item");
    };
    let output_exif =
        xdremux_core::uhdr_jpeg::extract_exif_tiff(&output.bytes).expect("output primary Exif");
    if xdremux_core::exif::normalize_tiff_orientation(&mut source_exif) {
        // The exporter legitimately rewrites only this value after baking the
        // orientation into pixels. Every other TIFF byte must survive exactly.
    }
    assert_eq!(
        output_exif, source_exif,
        "output Exif must be source-exact after orientation normalization"
    );
}

fn source_icc_profile(source: &[u8]) -> Option<Vec<u8>> {
    // Camera HEIF writers commonly put colr on the coded tiles rather than on
    // the presentation grid. All tiles of these inputs share one profile, so
    // the test compares the first embedded profile byte-for-byte.
    let meta = xdremux_core::isobmff::parse_source_meta(source).expect("parse source meta");
    meta.props.iter().find_map(|property| {
        if property.ptype != "colr" || property.raw.len() < 12 {
            return None;
        }
        let kind = &property.raw[8..12];
        (kind == b"prof" || kind == b"rICC").then(|| property.raw[12..].to_vec())
    })
}

fn assert_icc_preserved(
    source: &[u8],
    output: &xdremux_core::jpeg_export::HeifStaticHdrJpegExport,
) {
    let index = index_dual_layer_jpeg(&output.bytes).unwrap();
    let output_icc = index
        .base
        .icc_profile(&output.bytes)
        .unwrap()
        .expect("output primary ICC");
    let source_icc = source_icc_profile(source).expect("source primary ICC");
    assert_eq!(
        output_icc, source_icc,
        "output primary ICC must be byte-identical to the source colr profile"
    );
}

fn orient_components8(
    pixels: &[u8],
    width: u32,
    height: u32,
    channels: u8,
    orientation: xdremux_core::exif::ExifOrientation,
) -> (Vec<u8>, u32, u32) {
    use xdremux_core::exif::ExifOrientation as O;
    let count = channels as usize;
    let (out_w, out_h) = if orientation.swaps_axes() {
        (height, width)
    } else {
        (width, height)
    };
    let mut out = vec![0u8; pixels.len()];
    for y in 0..height {
        for x in 0..width {
            let (dx, dy) = match orientation {
                O::Normal => (x, y),
                O::FlipHorizontal => (width - 1 - x, y),
                O::Rotate180 => (width - 1 - x, height - 1 - y),
                O::FlipVertical => (x, height - 1 - y),
                O::Transpose => (y, x),
                O::Rotate90Clockwise => (height - 1 - y, x),
                O::Transverse => (width - 1 - y, height - 1 - x),
                O::Rotate90CounterClockwise => (y, width - 1 - x),
            };
            let src = ((y * width + x) as usize) * count;
            let dst = ((dy * out_w + dx) as usize) * count;
            out[dst..dst + count].copy_from_slice(&pixels[src..src + count]);
        }
    }
    (out, out_w, out_h)
}

fn assert_iso_gain_matches_source(
    source: &[u8],
    output: &xdremux_core::jpeg_export::HeifStaticHdrJpegExport,
) {
    let (decoded, channels, gain_w, gain_h) =
        xdremux_core::jpeg_export::decode_iso_gain_reference_for_test(
            source,
            output.iso_metadata.channel_count,
        )
        .expect("decode ISO source gain item");
    let (oriented, oriented_w, oriented_h) = orient_components8(
        &decoded,
        gain_w,
        gain_h,
        channels,
        output.orientation_applied,
    );
    assert_eq!(
        (oriented_w, oriented_h),
        (output.gain_map_width, output.gain_map_height),
        "oriented source gain geometry must match the exported gain JPEG"
    );
    let output_gain = if output.iso_metadata.channel_count == 1 {
        xdremux_core::jpeg_decode::decode_jpeg_to_gray(&output.bytes[output.gain_map_range.clone()])
            .expect("decode output mono gain")
            .0
    } else {
        xdremux_core::jpeg_decode::decode_jpeg_to_rgb(&output.bytes[output.gain_map_range.clone()])
            .expect("decode output RGB gain")
            .0
    };
    let (mean, max, p99) = error_metrics(&output_gain, &oriented);
    println!("gain q95 vs oriented ISO source gain: mean={mean:.4} p99={p99} max={max}");
    assert!(mean < 0.5, "ISO gain mean error {mean}");
    assert!(p99 < 12, "ISO gain p99 error {p99}");
}

fn assert_primary_matches_imageio(
    input_path: &str,
    output: &xdremux_core::jpeg_export::HeifStaticHdrJpegExport,
) {
    let (reference, width, height) = imageio_reference_rgb8(input_path);
    assert_eq!(
        (width, height),
        (output.primary_width, output.primary_height)
    );
    let (actual, _) = output_pair_pixels(output);
    let (mean, max, p99) = error_metrics(&actual, &reference);
    println!("primary q95 vs ImageIO q95: mean={mean:.4} p99={p99} max={max}");
    assert!(mean < 2.0, "primary mean error vs ImageIO {mean}");
    assert!(p99 < 12, "primary p99 error vs ImageIO {p99}");
}

fn nearest_gain_code(
    pixels: &[u8],
    width: u32,
    height: u32,
    channels: u8,
    x: u32,
    y: u32,
    base_w: u32,
    base_h: u32,
    channel: usize,
) -> u8 {
    let gx = ((u64::from(x) * u64::from(width)) / u64::from(base_w.max(1)))
        .min(u64::from(width.saturating_sub(1))) as usize;
    let gy = ((u64::from(y) * u64::from(height)) / u64::from(base_h.max(1)))
        .min(u64::from(height.saturating_sub(1))) as usize;
    let count = channels as usize;
    let sample_channel = if channels == 1 { 0 } else { channel };
    pixels[(gy * width as usize + gx) * count + sample_channel]
}

fn reconstruct_scene_linear(
    base: &[u8],
    base_w: u32,
    base_h: u32,
    gain: &[u8],
    gain_w: u32,
    gain_h: u32,
    channels: u8,
    meta: &IsoMeta,
) -> Vec<f32> {
    let mut out = Vec::with_capacity(base.len());
    for pixel in 0..(base_w as usize * base_h as usize) {
        let x = (pixel % base_w as usize) as u32;
        let y = (pixel / base_w as usize) as u32;
        for channel in 0..3 {
            let base_linear =
                xdremux_core::apple_log::srgb8_to_linear(base[pixel * 3 + channel]) as f32;
            let metadata_channel = if meta.channel_count == 1 { 0 } else { channel };
            let code = nearest_gain_code(
                gain,
                gain_w,
                gain_h,
                channels,
                x,
                y,
                base_w,
                base_h,
                metadata_channel,
            );
            let normalized = f32::from(code) / 255.0;
            let gamma = meta.gamma[metadata_channel];
            let gain_log2 = meta.gain_map_min[metadata_channel]
                + (meta.gain_map_max[metadata_channel] - meta.gain_map_min[metadata_channel])
                    * normalized.powf(1.0 / gamma);
            let scene = (base_linear + meta.offset_sdr[metadata_channel]) * gain_log2.exp2()
                - meta.offset_hdr[metadata_channel];
            out.push(scene);
        }
    }
    out
}

fn scene_error_metrics(actual: &[f32], expected: &[f32]) -> (f64, f32, f32) {
    assert_eq!(actual.len(), expected.len());
    let mut diffs: Vec<f32> = actual
        .iter()
        .zip(expected)
        .map(|(&a, &e)| (a - e).abs())
        .collect();
    let sum: f64 = diffs.iter().map(|&d| f64::from(d)).sum();
    let max = diffs.iter().copied().fold(0.0f32, f32::max);
    diffs.sort_by(f32::total_cmp);
    let p99_index = ((diffs.len() - 1) * 99) / 100;
    (sum as f64 / diffs.len() as f64, max, diffs[p99_index])
}

fn assert_oppo_reconstruction_matches_source(
    source: &[u8],
    output: &xdremux_core::jpeg_export::HeifStaticHdrJpegExport,
) {
    let extracted = xdremux_core::container::extract_lhdr_from_bytes(source).unwrap();
    let (reference_gain, gain_channels) = match extracted.mode.as_str() {
        "uhdr" => (
            xdremux_core::jpeg_decode::decode_jpeg_to_rgb(
                extracted.gainmap_data.as_deref().unwrap(),
            )
            .unwrap()
            .0,
            3u8,
        ),
        "lhdr" => {
            let (mask, width, height) = xdremux_core::jpeg_decode::decode_jpeg_to_gray(
                extracted.mask_data.as_deref().unwrap(),
            )
            .unwrap();
            let edr = xdremux_core::edr::edr_scale_calculator(&extracted.meta_floats);
            (
                xdremux_core::gainmap::reconstruct(
                    &mask,
                    width as usize,
                    height as usize,
                    width as usize,
                    edr,
                    extracted.meta_floats.first().copied().unwrap_or(3.0),
                ),
                1u8,
            )
        }
        other => panic!("unexpected OPPO mode {other}"),
    };
    let (output_base, output_gain) = output_pair_pixels(output);
    let (gain_mean, gain_max, gain_p99) = error_metrics(&output_gain, &reference_gain);
    println!("gain q95 vs source gain plane: mean={gain_mean:.4} p99={gain_p99} max={gain_max}");
    // Apply both gain planes to the same decoded output base. That isolates
    // gain-map preservation from the already separately validated primary
    // compression path.
    let width = output.primary_width;
    let height = output.primary_height;
    let reference_scene = reconstruct_scene_linear(
        &output_base,
        width,
        height,
        &reference_gain,
        output.gain_map_width,
        output.gain_map_height,
        gain_channels,
        &output.iso_metadata,
    );
    let output_scene = reconstruct_scene_linear(
        &output_base,
        width,
        height,
        &output_gain,
        output.gain_map_width,
        output.gain_map_height,
        gain_channels,
        &output.iso_metadata,
    );
    let (mean, max, p99) = scene_error_metrics(&output_scene, &reference_scene);
    println!(
        "HDR reconstruction vs source planes: mean={mean:.6} p99={p99:.6} max={max:.6} (scene-linear)"
    );
    assert!(mean < 0.015, "HDR reconstruction mean error {mean}");
    assert!(p99 < 0.10, "HDR reconstruction p99 error {p99}");
}

fn export_env_sample(env: &str) -> (Vec<u8>, xdremux_core::jpeg_export::HeifStaticHdrJpegExport) {
    let input = std::env::var(env).unwrap_or_else(|_| panic!("set {env}"));
    let source = std::fs::read(&input).expect("read private HEIF sample");
    let output = xdremux_core::jpeg_export::export_static_hdr_jpeg_from_heif(&source)
        .unwrap_or_else(|error| panic!("{env} export failed: {error}"));
    if let Some(dir) = std::env::var_os("XDREMUX_HDR_JPEG_EXPORT_DIR") {
        let dir = std::path::PathBuf::from(dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join(format!("{env}.jpg")), &output.bytes).unwrap();
    }
    (source, output)
}

fn assert_finished_pair_decodes(output: &xdremux_core::jpeg_export::HeifStaticHdrJpegExport) {
    let index = index_dual_layer_jpeg(&output.bytes).expect("finished MPF/ISO layout indexes");
    let base = &output.bytes[index.base.range.clone()];
    let gain = &output.bytes[index.gain_map.range.clone()];
    let (_, base_w, base_h) = decode_rgb(base);
    assert_eq!(
        (base_w, base_h),
        (output.primary_width, output.primary_height)
    );
    if output.iso_metadata.channel_count == 1 {
        let (_, gain_w, gain_h) = decode_gray(gain);
        assert_eq!(
            (gain_w, gain_h),
            (output.gain_map_width, output.gain_map_height)
        );
    } else {
        let (_, gain_w, gain_h) = decode_rgb(gain);
        assert_eq!(
            (gain_w, gain_h),
            (output.gain_map_width, output.gain_map_height)
        );
    }
    let parsed = xdremux_core::uhdr_jpeg::parse(&output.bytes)
        .expect("finished JPEG parses")
        .expect("finished JPEG has a gain map");
    assert_eq!(
        parsed.use_base_color_space,
        output.iso_metadata.use_base_color_space
    );
    assert_floats_close(
        &parsed.meta_floats,
        &expected_ratio_floats(&output.iso_metadata),
    );
    assert_iso_wire_matches(
        &output.bytes,
        output.gain_map_range.clone(),
        &output.iso_metadata,
    );
}

#[test]
#[ignore = "private ISO HEIF sample; set XDREMUX_ISO_HEIF_SAMPLE"]
fn iso_heif_exports_rotated_dual_layer_jpeg_with_capture_metadata() {
    let (_source, output) = export_env_sample("XDREMUX_ISO_HEIF_SAMPLE");
    assert_finished_pair_decodes(&output);
    assert_eq!(
        output.orientation_applied,
        xdremux_core::exif::ExifOrientation::Rotate90Clockwise
    );
    assert_eq!((output.primary_width, output.primary_height), (2316, 3088));
    assert_eq!(
        (output.gain_map_width, output.gain_map_height),
        (1158, 1544)
    );
    assert_primary_matches_imageio(&std::env::var("XDREMUX_ISO_HEIF_SAMPLE").unwrap(), &output);
    assert!(output
        .bytes
        .windows(19)
        .any(|w| w == b"2026:03:31 16:31:26"));
    let exif = xdremux_core::uhdr_jpeg::extract_exif_tiff(&output.bytes)
        .expect("export preserves capture Exif");
    let mut normalized = exif.clone();
    assert!(
        xdremux_core::exif::normalize_tiff_orientation(&mut normalized),
        "output Exif carries an orientation tag"
    );
    assert_eq!(normalized, exif, "orientation must already be normal");
    let index = index_dual_layer_jpeg(&output.bytes).unwrap();
    let icc = index
        .base
        .icc_profile(&output.bytes)
        .unwrap()
        .expect("base ICC");
    assert_eq!(icc.len(), 536);
    assert_exif_preserved_except_orientation(&_source, &output);
    assert_iso_wire_bytes_preserved(&_source, &output);
    assert_iso_gain_matches_source(&_source, &output);
}

#[test]
#[ignore = "private mirrored ISO HEIF sample; set XDREMUX_ISO_MIRROR_HEIF_SAMPLE"]
fn mirrored_iso_heif_exports_aligned_dual_layer_jpeg() {
    let (_source, output) = export_env_sample("XDREMUX_ISO_MIRROR_HEIF_SAMPLE");
    assert_finished_pair_decodes(&output);
    assert_eq!(
        output.orientation_applied,
        xdremux_core::exif::ExifOrientation::FlipVertical
    );
    assert_eq!((output.primary_width, output.primary_height), (4096, 3072));
    assert_primary_matches_imageio(
        &std::env::var("XDREMUX_ISO_MIRROR_HEIF_SAMPLE").unwrap(),
        &output,
    );
    let exif = xdremux_core::uhdr_jpeg::extract_exif_tiff(&output.bytes)
        .expect("mirrored export preserves capture Exif");
    let mut normalized = exif.clone();
    assert!(
        xdremux_core::exif::normalize_tiff_orientation(&mut normalized),
        "output Exif carries an orientation tag"
    );
    assert_eq!(normalized, exif, "orientation must already be normal");
    assert_exif_preserved_except_orientation(&_source, &output);
    assert_iso_wire_bytes_preserved(&_source, &output);
    assert_iso_gain_matches_source(&_source, &output);
}

#[test]
#[ignore = "private OPPO LHDR sample; set XDREMUX_LHDR_HEIF_SAMPLE"]
fn oppo_lhdr_heic_exports_dual_layer_jpeg() {
    let (_source, output) = export_env_sample("XDREMUX_LHDR_HEIF_SAMPLE");
    assert_finished_pair_decodes(&output);
    assert_eq!(output.iso_metadata.channel_count, 1);
    assert_eq!((output.primary_width, output.primary_height), (4096, 3072));
    assert_primary_matches_imageio(&std::env::var("XDREMUX_LHDR_HEIF_SAMPLE").unwrap(), &output);
    assert_icc_preserved(&_source, &output);
    assert_exif_preserved_except_orientation(&_source, &output);
    assert!(output
        .bytes
        .windows(19)
        .any(|w| w == b"2026:08:02 13:59:28"));
    assert_oppo_reconstruction_matches_source(&_source, &output);
    assert!(output.gain_map_width <= output.primary_width);
    assert!(output.gain_map_height <= output.primary_height);
}

#[test]
#[ignore = "private OPPO UHDR sample; set XDREMUX_UHDR_HEIF_SAMPLE"]
fn oppo_uhdr_heic_exports_dual_layer_jpeg() {
    let (_source, output) = export_env_sample("XDREMUX_UHDR_HEIF_SAMPLE");
    assert_finished_pair_decodes(&output);
    assert_eq!(output.iso_metadata.channel_count, 3);
    assert_eq!((output.primary_width, output.primary_height), (3244, 5444));
    assert_primary_matches_imageio(&std::env::var("XDREMUX_UHDR_HEIF_SAMPLE").unwrap(), &output);
    assert_icc_preserved(&_source, &output);
    assert_exif_preserved_except_orientation(&_source, &output);
    assert!(output
        .bytes
        .windows(19)
        .any(|w| w == b"2026:08:07 14:43:52"));
    assert_oppo_reconstruction_matches_source(&_source, &output);
    assert!(output.gain_map_width <= output.primary_width);
    assert!(output.gain_map_height <= output.primary_height);
}

fn exif_tiff_with_orientation(orientation: u16) -> Vec<u8> {
    let mut tiff = tiny_exif_tiff();
    // IFD0 entry 0 value field sits at 8 (IFD) + 2 (count) + 8.
    tiff[18..20].copy_from_slice(&orientation.to_le_bytes());
    tiff
}

/// A synthetic Ultra HDR (ISO 21496-1 + MPF) JPEG whose pixels are stored in
/// capture orientation with Exif Orientation 6, like a phone held upright.
fn synthetic_uhdr_jpeg() -> (Vec<u8>, Vec<u8>, Vec<u8>) {
    let primary_rgb = rgb_pixels(32, 24);
    let gain_rgb = rgb_pixels(16, 12);
    let primary = encode_jpeg(32, 24, 3, &primary_rgb).unwrap();
    let gain = encode_jpeg(16, 12, 3, &gain_rgb).unwrap();
    let exif = exif_tiff_with_orientation(6);
    let source = assemble_hdr_jpeg(
        &primary,
        &gain,
        &rgb_metadata(),
        StaticJpegMetadata {
            exif_tiff: Some(&exif),
            icc_profile: None,
            xmp_packet: None,
        },
    )
    .unwrap();
    (source.bytes, primary_rgb, gain_rgb)
}

fn jpeg_pipeline_dir(tag: &str) -> std::path::PathBuf {
    let directory = std::env::temp_dir().join(format!(
        "xdremux-uhdr-jpeg-{tag}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&directory).unwrap();
    directory
}

#[test]
fn ultra_hdr_jpeg_source_plans_and_runs_to_dual_layer_jpeg() {
    use xdremux_core::exif::ExifOrientation;
    let (source, primary_rgb, gain_rgb) = synthetic_uhdr_jpeg();
    let source_floats = xdremux_core::uhdr_jpeg::parse(&source)
        .unwrap()
        .expect("synthetic source parses as a gain-map JPEG")
        .meta_floats;
    let directory = jpeg_pipeline_dir("uhdr");
    let input = directory.join("uhdr.jpg");
    std::fs::write(&input, &source).unwrap();
    let input = input.to_str().unwrap();

    for (name, config) in [
        (
            "apple",
            r#"{"outputMode":"apple","outputContainer":"jpeg"}"#,
        ),
        ("oppo", r#"{"outputMode":"oppo","outputContainer":"jpeg"}"#),
    ] {
        let plan = xdremux_core::pipeline::plan_output(input, config);
        assert_eq!(plan["convertible"], true, "{name} plan: {plan}");

        let output = directory.join(format!("{name}.jpg"));
        let report =
            xdremux_core::pipeline::run_pipeline(input, output.to_str().unwrap(), config, 0);
        assert_eq!(report["success"], true, "{name} run: {report}");
        assert_eq!(report["container"], "jpeg");

        let bytes = std::fs::read(&output).unwrap();
        let index = index_dual_layer_jpeg(&bytes).expect("finished MPF/ISO layout indexes");
        let parsed = xdremux_core::uhdr_jpeg::parse(&bytes)
            .unwrap()
            .expect("output parses as a gain-map JPEG");
        assert_floats_close(&parsed.meta_floats, &source_floats);
        let exif = parsed.exif_tiff.expect("source Exif carried forward");
        assert_eq!(
            xdremux_core::exif::parse_exif_orientation(&exif).unwrap(),
            ExifOrientation::Normal,
            "pixels are baked upright, so Orientation must be reset"
        );

        // Both layers are rotated into presentation orientation together.
        let (primary_out, w, h) = decode_rgb(&bytes[index.base.range.clone()]);
        let (expected, ew, eh) =
            orient_components8(&primary_rgb, 32, 24, 3, ExifOrientation::Rotate90Clockwise);
        assert_eq!((w, h), (ew, eh));
        let (mean, _) = mean_max_error(&primary_out, &expected);
        assert!(mean < 4.0, "{name} primary drifted: mean {mean}");
        let (gain_out, gw, gh) = decode_rgb(&bytes[index.gain_map.range.clone()]);
        let (expected, ew, eh) =
            orient_components8(&gain_rgb, 16, 12, 3, ExifOrientation::Rotate90Clockwise);
        assert_eq!((gw, gh), (ew, eh));
        let (mean, _) = mean_max_error(&gain_out, &expected);
        assert!(mean < 4.0, "{name} gain map drifted: mean {mean}");
    }
    let _ = std::fs::remove_dir_all(&directory);
}

#[test]
fn plain_sdr_jpeg_to_jpeg_is_refused_alike_by_plan_and_run() {
    let source = encode_jpeg(32, 24, 3, &rgb_pixels(32, 24)).unwrap();
    let directory = jpeg_pipeline_dir("sdr");
    let input = directory.join("sdr.jpg");
    std::fs::write(&input, &source).unwrap();
    let input = input.to_str().unwrap();
    let config = r#"{"outputMode":"apple","outputContainer":"jpeg"}"#;

    let plan = xdremux_core::pipeline::plan_output(input, config);
    assert_eq!(plan["convertible"], false, "{plan}");
    let output = directory.join("out.jpg");
    let report = xdremux_core::pipeline::run_pipeline(input, output.to_str().unwrap(), config, 0);
    assert_eq!(report["success"], false, "{report}");
    assert_eq!(plan["convertError"], report["errorMessage"]);
    assert!(
        report["errorMessage"]
            .as_str()
            .unwrap()
            .contains("no gain map"),
        "{report}"
    );
    assert!(!output.exists());
    let _ = std::fs::remove_dir_all(&directory);
}

#[test]
fn hdr_base_gain_map_jpeg_to_jpeg_is_refused_alike_by_plan_and_run() {
    // ISO 21496-1 with the base headroom above the alternate one: the base
    // rendition is HDR, which this SDR-base export cannot write. Plan and
    // run must refuse it with the same reason.
    // The assembler only writes SDR-base files, so write one and swap the
    // two headroom rationals (bytes 5..13 and 13..21 of the ISO payload).
    let metadata = rgb_metadata();
    let primary = encode_jpeg(32, 24, 3, &rgb_pixels(32, 24)).unwrap();
    let gain = encode_jpeg(16, 12, 3, &rgb_pixels(16, 12)).unwrap();
    let mut source = assemble_hdr_jpeg(
        &primary,
        &gain,
        &metadata,
        StaticJpegMetadata {
            exif_tiff: None,
            icc_profile: None,
            xmp_packet: None,
        },
    )
    .unwrap()
    .bytes;
    let gain_range = index_dual_layer_jpeg(&source).unwrap().gain_map.range;
    let payload = iso_parameter_payload(&source, gain_range);
    let start = payload.as_ptr() as usize - source.as_ptr() as usize;
    let base: Vec<u8> = source[start + 5..start + 13].to_vec();
    let alternate: Vec<u8> = source[start + 13..start + 21].to_vec();
    source[start + 5..start + 13].copy_from_slice(&alternate);
    source[start + 13..start + 21].copy_from_slice(&base);
    let directory = jpeg_pipeline_dir("hdr-base");
    let input = directory.join("hdr-base.jpg");
    std::fs::write(&input, &source).unwrap();
    let input = input.to_str().unwrap();
    let config = r#"{"outputMode":"apple","outputContainer":"jpeg"}"#;

    let plan = xdremux_core::pipeline::plan_output(input, config);
    assert_eq!(plan["convertible"], false, "{plan}");
    let output = directory.join("out.jpg");
    let report = xdremux_core::pipeline::run_pipeline(input, output.to_str().unwrap(), config, 0);
    assert_eq!(report["success"], false, "{report}");
    assert_eq!(plan["convertError"], report["errorMessage"]);
    assert!(
        report["errorMessage"]
            .as_str()
            .unwrap()
            .contains("HDR-base"),
        "{report}"
    );
    assert!(!output.exists());
    let _ = std::fs::remove_dir_all(&directory);
}
