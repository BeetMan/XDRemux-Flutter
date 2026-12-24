//! Real Linear Thumbnail generation (`tag:apple.com,2023:photo:aux:linearthumbnail`).
//!
//! Native spec: a HEVC preview in **Apple Log code space**, stored in the
//! primary's coded orientation with the primary's `irot`, long edge capped at
//! 1024 and both edges forced even. Our generation path:
//!
//! 1. decode the primary (grid-aware, orientation-applied, sRGB) via
//!    heif-oxide — 8-bit sources yield `Rgb8`, 10/12-bit yield `Rgb16`;
//! 2. undo the display rotation so storage matches the primary's coded frame
//!    (the aux item inherits `irot`);
//! 3. sRGB decode to linear light, resize in the linear domain with the
//!    upstream `fitted_even_dimensions` geometry (aspect preserved, no crop,
//!    no upscale);
//! 4. divide by the Styles baseline exposure (`styleData` plist key 4), apply
//!    the Apple Log curve, and encode 8-bit 4:2:0 HEVC.
//!
//! HDR headroom comes from the ISO 21496-1 gain map when the caller supplies
//! one (plan 0.5.0-C): the conversion pipeline passes the gain pixels it
//! already decoded, and the preserved-HDR path decodes the gain item from
//! the source container (`decode_iso_gain_map`). Reconstruction follows
//! ISO 21496-1 §6.2–6.3: unnormalize per channel in the log2 domain with
//! the channel gamma, then `Alternate = (Baseline + k_baseline) * 2^G -
//! k_alternate`. Remaining gap vs native: the 8-bit encoder path (MAIN10
//! removes the code-range quantization when linked).

#[derive(Debug, Clone)]
pub struct LinearThumbnailOutput {
    pub stream: Vec<u8>,
    pub hvcc: Vec<u8>,
    pub light_c: Vec<u8>,
    pub light_d: Vec<u8>,
    /// Stored thumbnail width (long edge <= 1024, even).
    pub width: u32,
    /// Stored thumbnail height (even).
    pub height: u32,
    /// HEVC bit depth of the encoded stream: 10 when the optional Main10
    /// encoder was linked, 8 for the Apple Log interim path.
    pub bit_depth: u8,
    /// Display-order linear primary / scene pair at thumbnail geometry, the
    /// input of the per-image key 1 / key 3 fits (`styles_fit`).
    pub fit_raster: crate::styles_fit::StyleFitRaster,
}

/// Generate the linear thumbnail HEVC stream + hvcC for a converted HEIC.
///
/// `rotate_cw_quarter_turns` is the primary's `irot` value (quarter turns
/// CCW applied at display time): heif-oxide returns the display-oriented
/// image, and the stored thumbnail must undo that rotation (rotate CW by
/// the same amount) so the inherited `irot` renders it upright again.
/// `baseline_exposure` is the Styles `styleData` plist key 4 value written into
/// the same file; the Apple Log code is relative to it.
/// Returns `(length-prefixed stream, hvcC box payload, width, height)`.
pub fn generate_linear_thumbnail(
    source_heic: &[u8],
    rotate_cw_quarter_turns: u32,
    baseline_exposure: f32,
) -> Result<(Vec<u8>, Vec<u8>, u32, u32), String> {
    generate_linear_thumbnail_and_light_maps(
        source_heic,
        rotate_cw_quarter_turns,
        1,
        baseline_exposure,
    )
    .map(|out| (out.stream, out.hvcc, out.width, out.height))
}

/// Per-channel ISO 21496-1 gain parameters (`tmap` metadata), log2 domain.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GainChannelParams {
    /// `gain_map_min` in stops (log2 gain at stored code 0).
    pub min_log2: f32,
    /// `gain_map_max` in stops (log2 gain at the maximum code).
    pub max_log2: f32,
    /// Stored-code gamma: unnormalization raises `code/max_code` to `1/gamma`.
    pub gamma: f32,
    /// `k_baseline` (base offset).
    pub offset_sdr: f32,
    /// `k_alternate` (alternate offset).
    pub offset_hdr: f32,
}

impl GainChannelParams {
    /// Unit gain with no offsets — validity anchor for the numeric tests.
    pub const IDENTITY: Self = Self {
        min_log2: 0.0,
        max_log2: 0.0,
        gamma: 1.0,
        offset_sdr: 0.0,
        offset_hdr: 0.0,
    };

    /// Build the per-channel parameters from parsed `tmap` metadata.
    /// RGB samples may share one parameter set. Three parameter sets
    /// require a three-channel sample plane.
    pub fn from_iso_meta(
        meta: &crate::iso21496::IsoMeta,
        plane_channels: u8,
    ) -> Result<Vec<Self>, String> {
        if meta.channel_count != plane_channels as usize
            && !(meta.channel_count == 1 && plane_channels == 3)
        {
            return Err(format!(
                "gain map metadata describes {} channel(s) but the plane carries {plane_channels}",
                meta.channel_count
            ));
        }
        let pick = |values: &[f32], channel: usize| -> Result<f32, String> {
            values
                .get(if meta.channel_count == 1 { 0 } else { channel })
                .copied()
                .filter(|v| v.is_finite())
                .ok_or_else(|| "gain map metadata has a missing/non-finite channel value".into())
        };
        let mut out = Vec::with_capacity(plane_channels as usize);
        for c in 0..plane_channels as usize {
            let gamma = pick(&meta.gamma, c)?;
            if !(gamma > 0.0) {
                return Err(format!(
                    "gain map channel {c} gamma must be > 0, got {gamma}"
                ));
            }
            out.push(Self {
                min_log2: pick(&meta.gain_map_min, c)?,
                max_log2: pick(&meta.gain_map_max, c)?,
                gamma,
                offset_sdr: pick(&meta.offset_sdr, c)?,
                offset_hdr: pick(&meta.offset_hdr, c)?,
            });
        }
        Ok(out)
    }
}

/// Borrowed ISO 21496 gain-map plane, at whatever resolution the source
/// carries it (base resolution or half of it).
///
/// Path 3 of `docs/research/gainmap-decode-feasibility-20261025.md`: the
/// conversion pipeline already holds the reconstructed gain map in memory, so
/// the linear thumbnail can apply HDR headroom without decoding the HEVC-coded
/// gain-map item. The preserved-HDR path decodes that item instead
/// (`decode_iso_gain_map` below).
///
/// Samples are raw codes at the plane's own `bit_depth` (never prematurely
/// squeezed to 8 bit). `channels` is 1 (monochrome: one gain per pixel,
/// applied to every base channel) or 3 (RGB: per-channel gains, never
/// averaged into a single luma gain).
#[derive(Debug, Clone, Copy)]
pub struct GainMapPlane<'a> {
    pub samples: &'a [u16],
    pub width: u32,
    pub height: u32,
    pub channels: u8,
    /// Bits per stored code (8/10/12…); the maximum code is `2^bit_depth - 1`.
    pub bit_depth: u8,
    /// One parameter set per channel (`params.len() == channels`).
    pub params: &'a [GainChannelParams],
    /// True when the primary already is the HDR rendition (positive base
    /// headroom in the metadata): the scene value is the base itself and no
    /// gain is applied on top.
    pub base_rendition_is_hdr: bool,
}

impl GainMapPlane<'_> {
    pub fn max_code(&self) -> f32 {
        ((1u32 << self.bit_depth) - 1) as f32
    }

    /// Structural validation with stage-tagged errors, run before any pixel
    /// math so a malformed plane fails the thumbnail instead of silently
    /// degrading to SDR.
    pub fn validate(&self) -> Result<(), String> {
        if self.width == 0 || self.height == 0 {
            return Err("gain map plane has zero extent".into());
        }
        if !(1..=16).contains(&self.bit_depth) {
            return Err(format!(
                "gain map bit depth {} out of range",
                self.bit_depth
            ));
        }
        let channels = self.channels as usize;
        if channels != 1 && channels != 3 {
            return Err(format!(
                "gain map channels must be 1 or 3, got {}",
                self.channels
            ));
        }
        if self.params.len() != channels {
            return Err(format!(
                "gain map has {channels} channel(s) but {} parameter set(s)",
                self.params.len()
            ));
        }
        let expected = (self.width as usize)
            .checked_mul(self.height as usize)
            .and_then(|n| n.checked_mul(channels))
            .ok_or("gain map sample count overflow")?;
        if self.samples.len() != expected {
            return Err(format!(
                "gain map has {} samples for {}x{}x{}",
                self.samples.len(),
                self.width,
                self.height,
                channels
            ));
        }
        for (c, p) in self.params.iter().enumerate() {
            if ![p.min_log2, p.max_log2, p.gamma, p.offset_sdr, p.offset_hdr]
                .iter()
                .all(|v| v.is_finite())
            {
                return Err(format!("gain map channel {c} parameters are non-finite"));
            }
            if !(p.gamma > 0.0) {
                return Err(format!("gain map channel {c} gamma must be > 0"));
            }
        }
        Ok(())
    }

    /// Log2 gain for `channel` at base-image pixel `(x, y)` in a
    /// `base_width × base_height` raster, by nearest-neighbour lookup in the
    /// (possibly smaller) gain plane — ISO 21496-1 §6.2.1 formula (1):
    /// `G = min + (max - min) * (code/max_code)^(1/gamma)`.
    pub fn gain_log2_at(
        &self,
        x: u32,
        y: u32,
        base_width: u32,
        base_height: u32,
        channel: usize,
    ) -> f32 {
        let params = self.params[channel.min(self.params.len().saturating_sub(1))];
        let sample_channel = if self.channels == 1 { 0 } else { channel };
        let channels = self.channels.max(1) as usize;
        let gx = ((u64::from(x) * u64::from(self.width)) / u64::from(base_width.max(1)))
            .min(u64::from(self.width.saturating_sub(1))) as usize;
        let gy = ((u64::from(y) * u64::from(self.height)) / u64::from(base_height.max(1)))
            .min(u64::from(self.height.saturating_sub(1))) as usize;
        let Some(&code) = self
            .samples
            .get((gy * self.width as usize + gx) * channels + sample_channel)
        else {
            return params.min_log2;
        };
        let p = (f32::from(code) / self.max_code().max(1.0)).clamp(0.0, 1.0);
        params.min_log2 + (params.max_log2 - params.min_log2) * p.powf(1.0 / params.gamma)
    }

    /// Scene-linear value for one base channel sample — ISO 21496-1 §6.3
    /// formula (2) at full weight: `(base + k_baseline) * 2^G - k_alternate`.
    pub fn scene_sample(
        &self,
        base_linear: f32,
        x: u32,
        y: u32,
        base_width: u32,
        base_height: u32,
        channel: usize,
    ) -> f32 {
        if self.base_rendition_is_hdr {
            return base_linear;
        }
        let params = self.params[channel.min(self.params.len().saturating_sub(1))];
        let gain_log2 = self.gain_log2_at(x, y, base_width, base_height, channel);
        (base_linear + params.offset_sdr) * gain_log2.exp2() - params.offset_hdr
    }
}

/// Owned counterpart of [`GainMapPlane`] for callers that must outlive the
/// borrow (the conversion pipeline decodes the gain map before writing the
/// output, then hands it to the thumbnail generator).
#[derive(Debug, Clone)]
pub struct OwnedGainMap {
    pub samples: Vec<u16>,
    pub width: u32,
    pub height: u32,
    pub channels: u8,
    pub bit_depth: u8,
    pub params: Vec<GainChannelParams>,
    pub base_rendition_is_hdr: bool,
}

impl OwnedGainMap {
    pub fn plane(&self) -> GainMapPlane<'_> {
        GainMapPlane {
            samples: &self.samples,
            width: self.width,
            height: self.height,
            channels: self.channels,
            bit_depth: self.bit_depth,
            params: &self.params,
            base_rendition_is_hdr: self.base_rendition_is_hdr,
        }
    }

    /// Assemble from raw decoded codes plus parsed `tmap` metadata.
    pub fn from_iso_meta(
        samples: Vec<u16>,
        width: u32,
        height: u32,
        channels: u8,
        bit_depth: u8,
        meta: &crate::iso21496::IsoMeta,
    ) -> Result<Self, String> {
        let owned = Self {
            samples,
            width,
            height,
            channels,
            bit_depth,
            params: GainChannelParams::from_iso_meta(meta, channels)?,
            base_rendition_is_hdr: meta.base_rendition_is_hdr,
        };
        owned.plane().validate()?;
        Ok(owned)
    }
}

/// Sample layout for the linear thumbnail, independent of the number
/// of parameter sets in the tone map.
enum GainCoding {
    Luma,
    Rgb420,
    Rgb444,
}

struct LocatedGainMap {
    coding: GainCoding,
    gain_id: u32,
    iso_meta: crate::iso21496::IsoMeta,
    width: u32,
    height: u32,
    tile_ids: Vec<u32>,
    columns: u32,
}

/// Shared first half of gain decoding (and of the plan-time probe): locate
/// the primary's tmap/gain pair, parse the tmap metadata, and resolve the
/// gain item (grid tiles in `dimg` order, or one direct coded item) with
/// its declared output size. Stage-tagged errors match execution exactly.
fn locate_iso_gain_map(
    source: &[u8],
    meta: &crate::isobmff::ParsedMeta,
) -> Result<LocatedGainMap, String> {
    let (tmap_id, gain_id) = crate::isobmff::primary_tone_map(meta)
        .ok_or("gain decode locate: no primary tmap/gain pair")?;
    let tmap_payload = crate::iso_validate::read_item_payload(source, meta, tmap_id)
        .map_err(|e| format!("gain decode tmap payload: {e}"))?;
    let iso_meta = crate::iso21496::parse_heif_tmap_payload(&tmap_payload)
        .map_err(|e| format!("gain decode tmap metadata: {e}"))?;
    let gain_item = meta
        .items
        .iter()
        .find(|item| item.item_id == gain_id)
        .ok_or("gain decode locate: gain item missing from iinf")?;

    let ispe_dims = |item_id: u32| -> Option<(u32, u32)> {
        let entry = meta.ipma_entries.iter().find(|e| e.item_id == item_id)?;
        entry.associations.iter().find_map(|(index, _)| {
            let property = meta.props.iter().find(|p| p.index == *index)?;
            if property.ptype == "ispe" && property.raw.len() >= 20 {
                Some((
                    u32::from_be_bytes(property.raw[12..16].try_into().ok()?),
                    u32::from_be_bytes(property.raw[16..20].try_into().ok()?),
                ))
            } else {
                None
            }
        })
    };

    let (width, height, tile_ids, columns) = match gain_item.itype.as_str() {
        "grid" => {
            let payload = crate::iso_validate::read_item_payload(source, meta, gain_id)
                .map_err(|e| format!("gain decode grid payload: {e}"))?;
            let (rows, cols, w, h) = crate::iso_validate::parse_grid_payload(&payload)
                .map_err(|e| format!("gain decode grid payload: {e}"))?;
            let tiles = crate::isobmff::gain_map_tiles(&meta.refs, gain_id);
            if tiles.len() as u32 != rows * cols {
                return Err(format!(
                    "gain decode stitch: grid declares {rows}x{cols} tiles but dimg lists {}",
                    tiles.len()
                ));
            }
            (w, h, tiles, cols)
        }
        "hvc1" => {
            let (w, h) =
                ispe_dims(gain_id).ok_or("gain decode locate: direct gain item has no ispe")?;
            (w, h, vec![gain_id], 1)
        }
        other => {
            return Err(format!(
                "gain decode locate: gain item {gain_id} has unsupported type {other:?}"
            ))
        }
    };
    let Some(&first_tile) = tile_ids.first() else {
        return Err("gain decode stitch: no gain tiles".into());
    };
    let hvcc = crate::isobmff::item_property(meta, first_tile, "hvcC")
        .map(|p| &p.raw)
        .filter(|raw| raw.len() > 29)
        .ok_or_else(|| format!("gain decode tile {first_tile}: no hvcC property"))?;
    let chroma = hvcc[24] & 3;
    let bit_depth_minus8 = hvcc[25] & 7;
    let rgb = crate::heif_item_decode::declares_rgb_gain(meta, gain_id);
    let coding = if chroma == 3 {
        let length_size = (hvcc[29] & 3) + 1;
        if length_size != 4 {
            return Err(format!(
                "gain decode tile {first_tile}: 4:4:4 gain tile uses {length_size}-byte NAL lengths, expected 4"
            ));
        }
        if bit_depth_minus8 != 0 {
            return Err(format!(
                "gain decode tile {first_tile}: 4:4:4 gain tile is not 8-bit; the VideoToolbox 444 path is 8-bit only"
            ));
        }
        if !cfg!(xdremux_hevc_vt_decode) {
            return Err(format!(
                "gain decode tile {first_tile}: 4:4:4-coded gain samples are not supported by the HEVC decoder on this platform"
            ));
        }
        if rgb || iso_meta.channel_count == 3 {
            GainCoding::Rgb444
        } else {
            GainCoding::Luma
        }
    } else if rgb && chroma == 1 {
        GainCoding::Rgb420
    } else if iso_meta.channel_count == 3 {
        let coding = match chroma {
            0 => "monochrome (4:0:0)",
            1 => "4:2:0",
            _ => "unknown chroma",
        };
        return Err(format!(
            "gain decode tile {first_tile}: RGB metadata over {coding}-coded gain samples cannot be reconstructed per-channel (only single-channel maps are supported)"
        ));
    } else {
        GainCoding::Luma
    };
    Ok(LocatedGainMap {
        coding,
        gain_id,
        iso_meta,
        width,
        height,
        tile_ids,
        columns,
    })
}

/// Planning uses the same coding and metadata checks as the decoder.
pub fn iso_gain_map_probe(source: &[u8], meta: &crate::isobmff::ParsedMeta) -> Result<(), String> {
    locate_iso_gain_map(source, meta).map(|_| ())
}

/// Decode an ISO gain map in storage orientation, cropping padded tiles.
/// Preserve native luma depth and expand shared parameters for RGB pixels.
pub fn decode_iso_gain_map(
    source: &[u8],
    meta: &crate::isobmff::ParsedMeta,
) -> Result<OwnedGainMap, String> {
    let located = locate_iso_gain_map(source, meta)?;
    let iso_meta = &located.iso_meta;
    let (out_w, out_h, tile_ids, columns) = (
        located.width,
        located.height,
        &located.tile_ids,
        located.columns,
    );

    if matches!(located.coding, GainCoding::Rgb420) {
        return crate::heif_item_decode::decode_item_planar(source, meta, located.gain_id)
            .and_then(|image| image.rgb_gain_map(iso_meta))
            .map_err(|e| format!("gain decode RGB: {e}"));
    }
    let channels = if matches!(located.coding, GainCoding::Rgb444) {
        3
    } else {
        1
    };
    let mut samples = vec![0u16; (out_w * out_h) as usize * channels as usize];
    let mut plane_bit_depth: Option<u8> = None;
    let mut tile_w = 0u32;
    let mut tile_h = 0u32;
    for (index, tile_id) in tile_ids.iter().enumerate() {
        let decoded = decode_gain_tile(source, meta, *tile_id)?;
        match plane_bit_depth {
            None => {
                plane_bit_depth = Some(decoded.bit_depth);
                tile_w = decoded.width;
                tile_h = decoded.height;
            }
            Some(depth) if depth != decoded.bit_depth => {
                return Err(format!(
                    "gain decode stitch: tile {tile_id} bit depth {depth} != first tile {}",
                    decoded.bit_depth
                ));
            }
            _ => {}
        }
        if decoded.width != tile_w || decoded.height != tile_h {
            return Err(format!(
                "gain decode stitch: tile {tile_id} is {}x{} but the first tile is {tile_w}x{tile_h}",
                decoded.width, decoded.height
            ));
        }
        let rgb = if channels == 3 {
            let (u, v, vui) = decoded.chroma_planes.as_ref().ok_or_else(|| format!("gain decode tile {tile_id}: expected 4:4:4 gain samples, found chroma format {}", decoded.chroma))?;
            let color =
                crate::heif_item_decode::gain_444_color(meta, located.gain_id, *tile_id, *vui);
            let convert = crate::heif_item_decode::gain_444_converter(color)
                .map_err(|e| format!("gain decode tile {tile_id}: {e}"))?;
            Some((u, v, convert))
        } else {
            None
        };
        let origin_x = (index as u32 % columns) * tile_w;
        let origin_y = (index as u32 / columns) * tile_h;
        for y in 0..decoded.height {
            let dst_y = origin_y + y;
            if dst_y >= out_h {
                break;
            }
            for x in 0..decoded.width {
                let dst_x = origin_x + x;
                if dst_x >= out_w {
                    break;
                }
                let src_at = (y * decoded.width + x) as usize;
                let dst_at = ((dst_y * out_w + dst_x) * channels as u32) as usize;
                if let Some((u, v, convert)) = &rgb {
                    samples[dst_at..dst_at + 3].copy_from_slice(&convert(
                        decoded.samples[src_at] as u8,
                        u[src_at],
                        v[src_at],
                    ));
                } else {
                    samples[dst_at] = decoded.samples[src_at];
                }
            }
        }
    }
    let bit_depth = plane_bit_depth.ok_or("gain decode stitch: no gain tiles")?;
    OwnedGainMap::from_iso_meta(samples, out_w, out_h, channels, bit_depth, iso_meta)
        .map_err(|e| format!("gain decode metadata: {e}"))
}

struct DecodedGainTile {
    /// Luma codes (the whole sample set for monochrome/4:2:0 coding).
    samples: Vec<u16>,
    /// Cb/Cr planes for 4:4:4 coding (8-bit, from VideoToolbox).
    chroma_planes: Option<(Vec<u8>, Vec<u8>, crate::heif_item_decode::Nclx)>,
    width: u32,
    height: u32,
    bit_depth: u8,
    chroma: u8,
}

/// Decode one HEVC gain tile (length-prefixed slices + its `hvcC` parameter
/// sets) to luma codes at the tile's native bit depth.
fn decode_gain_tile(
    source: &[u8],
    meta: &crate::isobmff::ParsedMeta,
    tile_id: u32,
) -> Result<DecodedGainTile, String> {
    let stage = |detail: String| format!("gain decode tile {tile_id}: {detail}");
    let hvcc_raw = meta
        .ipma_entries
        .iter()
        .find(|entry| entry.item_id == tile_id)
        .and_then(|entry| {
            entry.associations.iter().find_map(|(index, _)| {
                meta.props
                    .iter()
                    .find(|p| p.index == *index && p.ptype == "hvcC")
                    .map(|property| property.raw.as_slice())
            })
        })
        .ok_or_else(|| stage("no hvcC property".into()))?;
    // PropertyInfo::raw carries the 8-byte box header ahead of the hvcC body.
    let hvcc = if hvcc_raw.len() > 8 && &hvcc_raw[4..8] == b"hvcC" {
        &hvcc_raw[8..]
    } else {
        hvcc_raw
    };
    if hvcc.len() <= 21 {
        return Err(stage("hvcC too short".into()));
    }
    let chroma = hvcc[16] & 0x03;
    let length_size = (hvcc[21] & 0x03) as usize + 1;

    let payload = crate::iso_validate::read_item_payload(source, meta, tile_id).map_err(stage)?;
    // First VPS/SPS/PPS of each kind, for the VideoToolbox 4:4:4 path.
    let (mut vps, mut sps, mut pps) = (Vec::new(), Vec::new(), Vec::new());
    let mut annex_b = Vec::new();
    {
        let array_count = hvcc[22] as usize;
        let mut position = 23usize;
        for _ in 0..array_count {
            if position + 3 > hvcc.len() {
                return Err(stage("hvcC array truncated".into()));
            }
            let nal_type = hvcc[position] & 0x3f;
            position += 1;
            let count = u16::from_be_bytes([hvcc[position], hvcc[position + 1]]) as usize;
            position += 2;
            for _ in 0..count {
                if position + 2 > hvcc.len() {
                    return Err(stage("hvcC array truncated".into()));
                }
                let length = u16::from_be_bytes([hvcc[position], hvcc[position + 1]]) as usize;
                position += 2;
                if position + length > hvcc.len() {
                    return Err(stage("hvcC NAL extends past the property".into()));
                }
                let nal = &hvcc[position..position + length];
                match nal_type {
                    32 if vps.is_empty() => vps = nal.to_vec(),
                    33 if sps.is_empty() => sps = nal.to_vec(),
                    34 if pps.is_empty() => pps = nal.to_vec(),
                    _ => {}
                }
                annex_b.extend_from_slice(&[0, 0, 0, 1]);
                annex_b.extend_from_slice(nal);
                position += length;
            }
        }
    }
    if chroma == 3 {
        return decode_gain_tile_444(
            &stage,
            meta,
            tile_id,
            hvcc,
            length_size,
            &vps,
            &sps,
            &pps,
            &payload,
        );
    }
    let mut position = 0usize;
    while position + length_size <= payload.len() {
        let mut nal_length = 0usize;
        for b in &payload[position..position + length_size] {
            nal_length = (nal_length << 8) | *b as usize;
        }
        position += length_size;
        if position + nal_length > payload.len() {
            return Err(stage(
                "length-prefixed NAL extends past the tile payload".into(),
            ));
        }
        annex_b.extend_from_slice(&[0, 0, 0, 1]);
        annex_b.extend_from_slice(&payload[position..position + nal_length]);
        position += nal_length;
    }

    let mut decoder = rust_h265::Decoder::new();
    let mut frame = None;
    for nal in rust_h265::parse_annex_b(&annex_b) {
        match decoder.decode_nal(&nal) {
            Ok(Some(decoded)) => {
                frame = Some(decoded);
                break;
            }
            Ok(None) => {}
            Err(error) => return Err(stage(format!("HEVC decode failed: {error:?}"))),
        }
    }
    let frame = frame
        .or_else(|| decoder.flush())
        .ok_or_else(|| stage("HEVC decode produced no frame".into()))?;
    let samples: Vec<u16> = match &frame.y {
        rust_h265::PixelData::U8(values) => values.iter().map(|&v| u16::from(v)).collect(),
        rust_h265::PixelData::U16(values) => values.clone(),
    };
    if samples.len() != (frame.width * frame.height) as usize {
        return Err(stage(format!(
            "decoded luma has {} samples for {}x{}",
            samples.len(),
            frame.width,
            frame.height
        )));
    }
    Ok(DecodedGainTile {
        samples,
        chroma_planes: None,
        width: frame.width,
        height: frame.height,
        bit_depth: frame.bit_depth,
        chroma,
    })
}

/// Decode one 4:4:4 gain tile via VideoToolbox (Apple platforms).
/// The vendored software decoder covers monochrome/4:2:0 only; without the
/// VT backend this is a stage-named refusal, never an identity-gain
/// substitute (acceptance 0.5.0-C/D返修）.
#[allow(clippy::too_many_arguments)]
fn decode_gain_tile_444(
    stage: &dyn Fn(String) -> String,
    meta: &crate::isobmff::ParsedMeta,
    tile_id: u32,
    hvcc: &[u8],
    length_size: usize,
    vps: &[u8],
    sps: &[u8],
    pps: &[u8],
    payload: &[u8],
) -> Result<DecodedGainTile, String> {
    if length_size != 4 {
        return Err(stage(format!(
            "4:4:4 gain tile uses {length_size}-byte NAL lengths, expected 4"
        )));
    }
    if (hvcc[17] & 0x07) != 0 {
        return Err(stage(
            "4:4:4 gain tile is not 8-bit; the VideoToolbox 444 path is 8-bit only".into(),
        ));
    }
    #[cfg(not(xdremux_hevc_vt_decode))]
    {
        let _ = (meta, tile_id, vps, sps, pps, payload);
        Err(stage(
            "4:4:4-coded gain samples are not supported by the HEVC decoder on this platform"
                .into(),
        ))
    }
    #[cfg(xdremux_hevc_vt_decode)]
    {
        if vps.is_empty() || sps.is_empty() || pps.is_empty() {
            return Err(stage("4:4:4 gain tile hvcC lacks VPS/SPS/PPS".into()));
        }
        // Buffer sizing from the tile's ispe (coded tile size).
        let (expected_w, expected_h) = meta
            .ipma_entries
            .iter()
            .find(|e| e.item_id == tile_id)
            .and_then(|entry| {
                entry.associations.iter().find_map(|(index, _)| {
                    let property = meta.props.iter().find(|p| p.index == *index)?;
                    if property.ptype == "ispe" && property.raw.len() >= 20 {
                        Some((
                            u32::from_be_bytes(property.raw[12..16].try_into().ok()?),
                            u32::from_be_bytes(property.raw[16..20].try_into().ok()?),
                        ))
                    } else {
                        None
                    }
                })
            })
            .ok_or_else(|| stage("4:4:4 gain tile has no ispe".into()))?;
        // SPS VUI full-range signalling decides whether the VT output
        // surface's limited-range representation needs inverting.
        let vui = {
            // hvcC stores the full NAL unit; parse_sps wants the RBSP
            // (2-byte header skipped, emulation-prevention bytes removed).
            let body = if sps.len() > 2 { &sps[2..] } else { sps };
            let mut rbsp = Vec::with_capacity(body.len());
            let mut i = 0;
            while i < body.len() {
                if i + 2 < body.len() && body[i] == 0 && body[i + 1] == 0 && body[i + 2] == 3 {
                    rbsp.extend_from_slice(&body[i..i + 2]);
                    i += 3;
                } else {
                    rbsp.push(body[i]);
                    i += 1;
                }
            }
            // Distinguish "SPS says limited/unspecified" (no inversion)
            // from "SPS could not be parsed" (refuse rather than silently
            // treating full-range samples as limited — acceptance
            // 0.5.0-C/D round 2).
            match rust_h265::parse_sps(&rbsp) {
                Ok(parsed) => crate::heif_item_decode::Nclx {
                    matrix: parsed
                        .colour_description
                        .map(|(_, _, matrix)| u16::from(matrix))
                        .unwrap_or(2),
                    full_range: parsed.video_full_range_flag.unwrap_or(false),
                    ..Default::default()
                },
                Err(e) => return Err(stage(format!("4:4:4 gain tile SPS parse failed: {e:?}"))),
            }
        };
        let (y, u, v, width, height) = crate::hevc::vt_decode::decode_hevc_444_tile(
            vps,
            sps,
            pps,
            payload,
            expected_w,
            expected_h,
            vui.full_range,
        )
        .map_err(stage)?;
        if width == 0 || height == 0 {
            return Err(stage("VideoToolbox returned empty geometry".into()));
        }
        Ok(DecodedGainTile {
            samples: y.into_iter().map(u16::from).collect(),
            chroma_planes: Some((u, v, vui)),
            width,
            height,
            bit_depth: 8,
            chroma: 3,
        })
    }
}

/// Generate linear thumbnail and dynamic 32×32 photographic style light maps.
pub fn generate_linear_thumbnail_and_light_maps(
    source_heic: &[u8],
    rotate_cw_quarter_turns: u32,
    orientation: u16,
    baseline_exposure: f32,
) -> Result<LinearThumbnailOutput, String> {
    generate_linear_thumbnail_and_light_maps_with_gain_map(
        source_heic,
        rotate_cw_quarter_turns,
        orientation,
        baseline_exposure,
        None,
    )
}

/// One display transform property from the primary's `ipma` association
/// list, in association order. Readers apply the chain in that order to
/// the coded image; the thumbnail generator undoes it in reverse to reach
/// coded (storage) coordinates — where the gain map also lives — and
/// replays it forward for the display-order fit rasters.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ItemTransform {
    /// `irot`: counter-clockwise quarter turns at display time.
    RotateCcw(u32),
    /// `imir`: axis 0 mirrors left↔right, axis 1 top↔bottom.
    Mirror(u8),
}

/// Like [`generate_linear_thumbnail_and_light_maps`], but reconstructs the
/// scene-linear HDR base through the supplied ISO 21496 gain map before
/// resampling, so the Apple Log codes carry the file's HDR headroom. A
/// malformed gain plane is an error here — never a silent SDR fallback.
///
pub fn generate_linear_thumbnail_and_light_maps_with_gain_map(
    source_heic: &[u8],
    rotate_cw_quarter_turns: u32,
    orientation: u16,
    baseline_exposure: f32,
    gain_map: Option<&GainMapPlane<'_>>,
) -> Result<LinearThumbnailOutput, String> {
    let chain = if rotate_cw_quarter_turns % 4 == 0 {
        Vec::new()
    } else {
        vec![ItemTransform::RotateCcw(rotate_cw_quarter_turns)]
    };
    generate_linear_thumbnail_and_light_maps_with_chain(
        source_heic,
        &chain,
        orientation,
        baseline_exposure,
        gain_map,
    )
}

/// [`generate_linear_thumbnail_and_light_maps_with_gain_map`] with the
/// primary's full transform chain (rotation *and* mirror, in `ipma`
/// order) instead of rotation alone. The decoded display base is undone
/// through the reversed chain into storage coordinates, so the gain map
/// (coded frame), the stored thumbnail, the light maps and the
/// display-order fit rasters all share one geometry (acceptance
/// 0.5.0-C/D镜像返修）.
pub fn generate_linear_thumbnail_and_light_maps_with_chain(
    source_heic: &[u8],
    chain: &[ItemTransform],
    orientation: u16,
    baseline_exposure: f32,
    gain_map: Option<&GainMapPlane<'_>>,
) -> Result<LinearThumbnailOutput, String> {
    const LINEAR_THUMBNAIL_MAX_SIZE: u32 = 1024;

    if let Some(plane) = gain_map {
        plane
            .validate()
            .map_err(|e| format!("linear thumb gain map: {e}"))?;
    }

    let (rgb, w, h) = decode_primary_rgb8(source_heic)?;

    // Light map "c" (tone guide) comes from the displayed primary; map "d"
    // (linear guide) is derived below from the resized scene-linear raster
    // that the linear thumbnail encodes, per plan 0.5.0-C2. With a mirror
    // in the chain, the EXIF-based presentation→storage remap no longer
    // describes the storage frame, so "c" is computed directly on the
    // storage raster (cell means in storage order).
    let has_mirror = chain
        .iter()
        .any(|op| matches!(op, ItemTransform::Mirror(_)));
    let (rgb_storage, sw, sh, light_c) = if has_mirror {
        let (storage, sw, sh) = undo_transform_chain_rgb8(rgb, w, h, chain);
        let lc = compute_presentation_light_maps(&storage, sw, sh).0;
        (storage, sw, sh, lc)
    } else {
        let lc = compute_storage_light_maps(&rgb, w, h, orientation).0;
        let (storage, sw, sh) = undo_transform_chain_rgb8(rgb, w, h, chain);
        (storage, sw, sh, lc)
    };

    let (rgb, w, h) = (rgb_storage, sw, sh);

    // Linearize the display-referred sRGB samples, because Apple Log codes are
    // defined over linear light. Skipping this would make the Photos consumer
    // decode log over sRGB (double transfer -> washed-out style preview).
    // With a gain plane, each channel reconstructs independently through
    // ISO 21496-1 §6.3 (a monochrome plane applies its one gain to all three).
    //
    // Native geometry contract: long edge capped, both edges even, coded
    // aspect preserved (no 4:3 crop), never upscaled.
    let (out_w, out_h) = fitted_even_dimensions(w, h, LINEAR_THUMBNAIL_MAX_SIZE)?;
    // Fuse linearization with the area-covered average in one pass through a
    // 256-entry transfer table so we never allocate two full-resolution f32
    // linear rasters (hundreds of MiB each at 24 MP).
    let (resized, primary_resized) =
        area_resize_scene_and_primary(&rgb, w, h, gain_map, out_w, out_h)?;
    // "d" tracks the linear thumbnail itself: 32×32 storage-order cell means
    // of the scene-linear luma (relative to the same baseline exposure the
    // Apple Log encode divides by), with the existing d calibration.
    let light_d = light_map_d_from_scene(&resized, out_w, out_h, baseline_exposure)?;
    // Fits run in display order (upstream `bb66981b`); replay the primary's
    // transform chain forward on the small storage buffers.
    let (fit_w, fit_h, scene_display) =
        apply_transform_chain_rgb_f32(&resized, out_w, out_h, chain);
    let (_, _, primary_display) =
        apply_transform_chain_rgb_f32(&primary_resized, out_w, out_h, chain);
    let fit_raster = crate::styles_fit::StyleFitRaster {
        width: fit_w as usize,
        height: fit_h as usize,
        primary_linear: primary_display,
        scene_linear: scene_display,
    };

    // Baseline exposure (Styles plist key 4) then Apple Log. Both encoders
    // consume the same 16-bit codes; only the quantization/encoder differs, so
    // the 8-bit interim and the Main10 path cannot drift apart.
    let codes16 = crate::apple_log::thumbnail_codes(&resized, baseline_exposure)?;
    let (stream, hvcc, bit_depth) = encode_linear_thumbnail_codes(&codes16, out_w, out_h)?;
    let idr = crate::hevc::drop_parameter_nals(&stream);
    Ok(LinearThumbnailOutput {
        stream: crate::hevc::hevc_byte_stream_to_length_prefixed(&idr),
        hvcc,
        light_c,
        light_d,
        width: out_w,
        height: out_h,
        bit_depth,
        fit_raster,
    })
}

/// Encoded Live Photo MOV linear thumbnail (`smart-style-linear-thumbnail`).
#[derive(Debug, Clone)]
pub struct MovieLinearThumbnail {
    /// One length-prefixed IDR access unit, parameter sets stripped.
    pub sample: Vec<u8>,
    pub hvcc: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub bit_depth: u8,
}

/// Build the repeated MOV thumbnail when the conversion uses the still.
///
/// Native iPhone MOVs carry a 128×96 Main10 Apple Log track at the video's
/// coded geometry. Decode the display-oriented primary, rotate it into the
/// video's coded orientation (`coded_cw_quarter_turns`), resize in linear
/// light to `width`×`height`, then apply the same baseline exposure and Apple
/// Log curve as the HEIC linear thumbnail.
pub fn generate_movie_linear_thumbnail(
    source_heic: &[u8],
    coded_cw_quarter_turns: u32,
    width: u32,
    height: u32,
    baseline_exposure: f32,
) -> Result<MovieLinearThumbnail, String> {
    let (rgb, w, h) = decode_primary_rgb8(source_heic)?;
    let (rgb, w, h) = rotate_cw_rgb8(rgb, w, h, coded_cw_quarter_turns);
    let linear: Vec<f32> = rgb
        .iter()
        .map(|&sample| crate::apple_log::srgb8_to_linear(sample) as f32)
        .collect();
    let resized = area_resize_linear_rgb(&linear, w, h, width, height)?;
    let codes16 = crate::apple_log::thumbnail_codes(&resized, baseline_exposure)?;
    let (stream, hvcc, bit_depth) = encode_linear_thumbnail_codes(&codes16, width, height)?;
    let idr = crate::hevc::drop_parameter_nals(&stream);
    Ok(MovieLinearThumbnail {
        sample: crate::hevc::hevc_byte_stream_to_length_prefixed(&idr),
        hvcc,
        width,
        height,
        bit_depth,
    })
}

/// Decode the primary of a converted HEIC to display-oriented 8-bit RGB.
pub(crate) fn decode_primary_rgb8(source_heic: &[u8]) -> Result<(Vec<u8>, u32, u32), String> {
    // Converted OPPO files keep the donor's trailing extension region after
    // mdat; a claimed box size past EOF makes heif-oxide bail with
    // Truncated("top-level"). Decode from the valid ISOBMFF prefix only.
    let mut pos = 0usize;
    while pos + 8 <= source_heic.len() {
        let size = u32::from_be_bytes(source_heic[pos..pos + 4].try_into().unwrap()) as usize;
        let (size, hdr) = if size == 1 {
            if pos + 16 > source_heic.len() {
                break;
            }
            (
                usize::try_from(u64::from_be_bytes(
                    source_heic[pos + 8..pos + 16].try_into().unwrap(),
                ))
                .unwrap_or(usize::MAX),
                16,
            )
        } else {
            (size, 8)
        };
        if size < hdr || pos + size > source_heic.len() {
            break;
        }
        pos += size;
    }
    let good_end = pos;
    let decodable = if good_end == source_heic.len() || good_end == 0 {
        source_heic
    } else {
        &source_heic[..good_end]
    };

    let mut image = heif_oxide::decode_bytes(decodable)
        .map_err(|e| format!("linear thumb: decode primary: {e:?}"))?;
    let (width, height) = (image.width, image.height);
    let (rgb, w, h) =
        match std::mem::replace(&mut image.pixels, heif_oxide::Pixels::Rgb8(Vec::new())) {
            heif_oxide::Pixels::Rgb8(v) => (v, width, height),
            heif_oxide::Pixels::Rgba8(v) => (
                v.chunks_exact(4)
                    .flat_map(|p| p[..3].iter().copied())
                    .collect(),
                width,
                height,
            ),
            heif_oxide::Pixels::Rgb16(v) => (
                v.chunks_exact(3)
                    .flat_map(|p| p.iter().map(|&s| (s >> 8) as u8))
                    .collect(),
                width,
                height,
            ),
            heif_oxide::Pixels::Rgba16(v) => (
                v.chunks_exact(4)
                    .flat_map(|p| p[..3].iter().map(|&s| (s >> 8) as u8))
                    .collect(),
                width,
                height,
            ),
        };
    if w == 0 || h == 0 {
        return Err("linear thumb: decoded primary has zero extent".into());
    }

    Ok((rgb, w, h))
}

/// Rotate an interleaved 8-bit RGB raster clockwise by `turns` quarter turns.
fn rotate_cw_rgb8(rgb: Vec<u8>, w: u32, h: u32, turns: u32) -> (Vec<u8>, u32, u32) {
    let (mut rgb, mut w, mut h) = (rgb, w, h);
    for _ in 0..(turns % 4) {
        let mut out = vec![0u8; rgb.len()];
        for y in 0..h {
            for x in 0..w {
                let src = ((y * w + x) * 3) as usize;
                let dst = ((x * h + (h - 1 - y)) * 3) as usize;
                out[dst..dst + 3].copy_from_slice(&rgb[src..src + 3]);
            }
        }
        rgb = out;
        std::mem::swap(&mut w, &mut h);
    }

    (rgb, w, h)
}

/// Rotate an interleaved f32 RGB raster counter-clockwise by `turns` quarter
/// turns (the inverse of the storage CW rotation above).
fn rotate_ccw_rgb_f32(rgb: &[f32], w: u32, h: u32, turns: u32) -> (u32, u32, Vec<f32>) {
    let (mut data, mut w, mut h) = (rgb.to_vec(), w as usize, h as usize);
    for _ in 0..(turns % 4) {
        // Output is h x w; out(x', y') = src(w - 1 - y', x').
        let mut out = vec![0.0f32; data.len()];
        for yo in 0..w {
            for xo in 0..h {
                let src = ((xo * w) + (w - 1 - yo)) * 3;
                let dst = (yo * h + xo) * 3;
                out[dst..dst + 3].copy_from_slice(&data[src..src + 3]);
            }
        }
        data = out;
        std::mem::swap(&mut w, &mut h);
    }
    (w as u32, h as u32, data)
}

/// Mirror an interleaved RGB8 raster: axis 0 flips left↔right (mirror about
/// the vertical axis), axis 1 flips top↔bottom. Self-inverse.
fn mirror_rgb8(rgb: Vec<u8>, w: u32, h: u32, axis: u8) -> Vec<u8> {
    let (w, h) = (w as usize, h as usize);
    let mut out = vec![0u8; rgb.len()];
    for y in 0..h {
        for x in 0..w {
            let (dx, dy) = if axis == 0 {
                (w - 1 - x, y)
            } else {
                (x, h - 1 - y)
            };
            let src = (y * w + x) * 3;
            let dst = (dy * w + dx) * 3;
            out[dst..dst + 3].copy_from_slice(&rgb[src..src + 3]);
        }
    }
    out
}

/// Mirror an interleaved f32 RGB raster (see [`mirror_rgb8`]).
fn mirror_rgb_f32(rgb: &[f32], w: u32, h: u32, axis: u8) -> Vec<f32> {
    let (w, h) = (w as usize, h as usize);
    let mut out = vec![0.0f32; rgb.len()];
    for y in 0..h {
        for x in 0..w {
            let (dx, dy) = if axis == 0 {
                (w - 1 - x, y)
            } else {
                (x, h - 1 - y)
            };
            let src = (y * w + x) * 3;
            let dst = (dy * w + dx) * 3;
            out[dst..dst + 3].copy_from_slice(&rgb[src..src + 3]);
        }
    }
    out
}

/// Undo a display transform chain on an RGB8 raster: ops reversed,
/// rotations inverted (CCW→CW), mirrors self-inverse.
fn undo_transform_chain_rgb8(
    rgb: Vec<u8>,
    w: u32,
    h: u32,
    chain: &[ItemTransform],
) -> (Vec<u8>, u32, u32) {
    let (mut data, mut w, mut h) = (rgb, w, h);
    for op in chain.iter().rev() {
        match *op {
            ItemTransform::RotateCcw(turns) => {
                let (out, ow, oh) = rotate_cw_rgb8(data, w, h, turns);
                data = out;
                w = ow;
                h = oh;
            }
            ItemTransform::Mirror(axis) => {
                data = mirror_rgb8(data, w, h, axis);
            }
        }
    }
    (data, w, h)
}

/// Replay a display transform chain forward on an f32 RGB raster.
fn apply_transform_chain_rgb_f32(
    rgb: &[f32],
    w: u32,
    h: u32,
    chain: &[ItemTransform],
) -> (u32, u32, Vec<f32>) {
    let (mut data, mut w, mut h) = (rgb.to_vec(), w, h);
    for op in chain {
        match *op {
            ItemTransform::RotateCcw(turns) => {
                let (ow, oh, out) = rotate_ccw_rgb_f32(&data, w, h, turns);
                data = out;
                w = ow;
                h = oh;
            }
            ItemTransform::Mirror(axis) => {
                data = mirror_rgb_f32(&data, w, h, axis);
            }
        }
    }
    (w, h, data)
}

/// Encode Apple Log codes with the best encoder this build has.
///
/// The optional Main10 encoder is used when the 10-bit x265 archive was linked
/// at build time (`xdremux_main10`); otherwise the 8-bit Apple Log interim path
/// quantizes the same codes in the log domain, which is the behaviour that
/// shipped before Main10 landed.
fn encode_linear_thumbnail_codes(
    codes16: &[u16],
    width: u32,
    height: u32,
) -> Result<(Vec<u8>, Vec<u8>, u8), String> {
    // Some backends have a minimum Main10 picture size; tiny thumbnails then
    // fall back to the 8-bit path which has its own small-picture handling.
    if crate::hevc::main10_supported(width, height) {
        let (stream, chroma) = crate::hevc::encode_thumbnail_10bit(codes16, width, height)
            .map_err(|e| format!("linear thumb 10-bit encode: {e}"))?
            .into_single()
            .ok_or("linear thumb 10-bit encode produced no stream")?;
        let hvcc = crate::hevc::extract_hvcc_config_with_chroma_and_depth(&stream, chroma, 10)
            .ok_or("linear thumb hvcC extraction failed (10-bit)")?;
        return Ok((stream, hvcc, 10));
    }
    let codes8: Vec<u8> = codes16
        .iter()
        .map(|&code| ((u32::from(code) + 128) / 257) as u8)
        .collect();
    let (stream, chroma) = crate::hevc::encode_tiles(
        &[codes8.as_slice()],
        width,
        height,
        3,
        true,
        crate::hevc::HevcContent::LinearThumbnail,
    )
    .map_err(|e| format!("linear thumb encode: {e}"))?
    .into_single()
    .ok_or("linear thumb encode produced no stream")?;
    let hvcc = crate::hevc::extract_hvcc_config_with_chroma(&stream, chroma)
        .ok_or("linear thumb hvcC extraction failed")?;
    Ok((stream, hvcc, 8))
}

/// Long-edge cap for the stored linear thumbnail (native files use 1024).
const MAX_LINEAR_THUMBNAIL_EDGE: u32 = 1024;

/// Fit `(width, height)` into a square `maximum_edge` budget with both edges
/// even, preserving aspect and never upscaling. Mirrors the upstream
/// `fitted_even_dimensions` contract that native Styles thumbnails follow.
pub fn fitted_even_dimensions(
    width: u32,
    height: u32,
    maximum_edge: u32,
) -> Result<(u32, u32), String> {
    if width == 0 || height == 0 || maximum_edge < 2 {
        return Err(format!(
            "linear thumb geometry: width/height must be positive and max edge at least 2 \
             (got {width}x{height}, max {maximum_edge})"
        ));
    }
    let maximum = f64::from(maximum_edge);
    let scale = (maximum / f64::from(width))
        .min(maximum / f64::from(height))
        .min(1.0);
    let even = |value: u32| -> u32 {
        let scaled = (f64::from(value) * scale / 2.0).round() * 2.0;
        scaled.clamp(2.0, maximum) as u32
    };
    Ok((even(width), even(height)))
}

/// One-pass linearize + area-covered average for the scene-linear raster and
/// (when a gain plane is present) the displayed primary linear raster.
///
/// `srgb8_to_linear` is a pure function of the 8-bit sample, so a 256-entry
/// lookup table is bit-identical to calling it per sample. Accumulating in
/// `f64` in the same row-major `(sy, sx)` order as [`area_resize_linear_rgb`]
/// keeps the arithmetic identical without materializing full-size f32 planes.
pub fn area_resize_scene_and_primary(
    rgb: &[u8],
    width: u32,
    height: u32,
    plane: Option<&GainMapPlane<'_>>,
    target_width: u32,
    target_height: u32,
) -> Result<(Vec<f32>, Vec<f32>), String> {
    let (width, height) = (width as usize, height as usize);
    let (target_width, target_height) = (target_width as usize, target_height as usize);
    if width == 0 || height == 0 || target_width == 0 || target_height == 0 {
        return Err("linear thumb resize: zero extent".into());
    }
    if rgb.len() != width * height * 3 {
        return Err(format!(
            "linear thumb resize: rgb raster has {} samples for {width}x{height}x3",
            rgb.len()
        ));
    }
    let mut lut = [0.0f32; 256];
    for (sample, slot) in lut.iter_mut().enumerate() {
        *slot = crate::apple_log::srgb8_to_linear(sample as u8) as f32;
    }

    // Precompute `exp2(G(code))` per gain-map channel. `gain_log2_at` is a pure
    // function of the integer gain code and the constant channel parameters,
    // so evaluating `exp2` once per possible code is bit-identical to calling
    // `scene_sample` per pixel while avoiding tens of millions of `powf`/`exp2`.
    struct GainLut<'a> {
        stride: usize,
        factors: Vec<f32>,
        off_sdr: [f32; 3],
        off_hdr: [f32; 3],
        channels: usize,
        row_stride: usize,
        gx_map: Vec<usize>,
        gy_map: Vec<usize>,
        samples: &'a [u16],
    }
    let gain_lut: Option<GainLut<'_>> = match plane {
        Some(p) if !p.base_rendition_is_hdr => {
            let max_code = p.max_code().max(1.0);
            let stride = max_code as usize + 1;
            let nch = (p.channels.max(1) as usize).min(3);
            let mut factors = vec![0.0f32; stride * nch];
            for (c, factor_chunk) in factors.chunks_exact_mut(stride).enumerate() {
                let params = p.params[c.min(p.params.len().saturating_sub(1))];
                let diff = params.max_log2 - params.min_log2;
                let inv_gamma = 1.0 / params.gamma;
                for (code, slot) in factor_chunk.iter_mut().enumerate() {
                    let norm = (code as f32 / max_code).clamp(0.0, 1.0);
                    let gain_log2 = params.min_log2 + diff * norm.powf(inv_gamma);
                    *slot = gain_log2.exp2();
                }
            }
            let mut off_sdr = [0.0f32; 3];
            let mut off_hdr = [0.0f32; 3];
            for c in 0..3 {
                let params = p.params[c.min(p.params.len().saturating_sub(1))];
                off_sdr[c] = params.offset_sdr;
                off_hdr[c] = params.offset_hdr;
            }
            let gw = p.width as usize;
            let gh = p.height as usize;
            let gx_map = (0..width)
                .map(|x| {
                    ((x as u64 * gw as u64) / width as u64).min(gw.saturating_sub(1) as u64)
                        as usize
                })
                .collect();
            let gy_map = (0..height)
                .map(|y| {
                    ((y as u64 * gh as u64) / height as u64).min(gh.saturating_sub(1) as u64)
                        as usize
                })
                .collect();
            Some(GainLut {
                stride,
                factors,
                off_sdr,
                off_hdr,
                channels: p.channels.max(1) as usize,
                row_stride: gw * p.channels.max(1) as usize,
                gx_map,
                gy_map,
                samples: &p.samples,
            })
        }
        _ => None,
    };

    if width == target_width && height == target_height {
        let mut scene = vec![0.0f32; width * height * 3];
        let mut prim = vec![0.0f32; width * height * 3];
        for (px, chunk) in rgb.chunks_exact(3).enumerate() {
            for c in 0..3 {
                let b = lut[chunk[c] as usize];
                prim[px * 3 + c] = b;
                scene[px * 3 + c] = match &gain_lut {
                    Some(g) => {
                        let ch_i = if g.channels == 1 { 0 } else { c };
                        let gx = g.gx_map[px % width];
                        let gy = g.gy_map[px / width];
                        let code = g.samples[gy * g.row_stride + gx * g.channels + ch_i] as usize;
                        let factor = g.factors[ch_i * g.stride + code.min(g.stride - 1)];
                        (b + g.off_sdr[c]) * factor - g.off_hdr[c]
                    }
                    None => b,
                };
            }
        }
        return Ok((scene, prim));
    }

    // Precompute horizontal overlap weights for every destination column.
    let x_spans: Vec<(usize, Vec<f64>)> = (0..target_width)
        .map(|tx| {
            let x0 = tx as f64 * width as f64 / target_width as f64;
            let x1 = (tx + 1) as f64 * width as f64 / target_width as f64;
            let sx0 = x0.floor() as usize;
            let sx1 = (x1.ceil() as usize).min(width);
            let w = (sx0..sx1)
                .map(|sx| ((sx + 1) as f64).min(x1) - (sx as f64).max(x0))
                .collect();
            (sx0, w)
        })
        .collect();

    let mut scene_out = vec![0.0f32; target_width * target_height * 3];
    let mut prim_out = vec![0.0f32; target_width * target_height * 3];
    for ty in 0..target_height {
        let y0 = ty as f64 * height as f64 / target_height as f64;
        let y1 = (ty + 1) as f64 * height as f64 / target_height as f64;
        let sy_start = y0.floor() as usize;
        let sy_end = (y1.ceil() as usize).min(height);
        for tx in 0..target_width {
            let (sx0, xw) = &x_spans[tx];
            let sx0 = *sx0;
            let mut scene_acc = [0.0f64; 3];
            let mut prim_acc = [0.0f64; 3];
            let mut coverage = 0.0f64;
            for sy in sy_start..sy_end {
                let y_cov = ((sy + 1) as f64).min(y1) - (sy as f64).max(y0);
                if y_cov <= 0.0 {
                    continue;
                }
                let row_base = gain_lut.as_ref().map(|g| g.gy_map[sy] * g.row_stride);
                for (i, &x_cov) in xw.iter().enumerate() {
                    let weight = x_cov * y_cov;
                    let sx = sx0 + i;
                    let off = (sy * width + sx) * 3;
                    for c in 0..3 {
                        let base = lut[rgb[off + c] as usize];
                        prim_acc[c] += f64::from(base) * weight;
                        let s_val = match (&gain_lut, row_base) {
                            (Some(g), Some(rb)) => {
                                let ch_i = if g.channels == 1 { 0 } else { c };
                                let code =
                                    g.samples[rb + g.gx_map[sx] * g.channels + ch_i] as usize;
                                let factor = g.factors[ch_i * g.stride + code.min(g.stride - 1)];
                                (base + g.off_sdr[c]) * factor - g.off_hdr[c]
                            }
                            _ => base,
                        };
                        scene_acc[c] += f64::from(s_val) * weight;
                    }
                    coverage += weight;
                }
            }
            if coverage <= 0.0 {
                return Err("linear thumb resize: destination pixel has no coverage".into());
            }
            let dst = (ty * target_width + tx) * 3;
            for c in 0..3 {
                let sv = scene_acc[c] / coverage;
                let pv = prim_acc[c] / coverage;
                if !sv.is_finite() || !pv.is_finite() {
                    return Err("linear thumb resize: non-finite sample".into());
                }
                scene_out[dst + c] = sv as f32;
                prim_out[dst + c] = pv as f32;
            }
        }
    }
    if plane.is_none() {
        prim_out = scene_out.clone();
    }
    Ok((scene_out, prim_out))
}

/// Decode the primary image straight into a fitted, area-averaged RGB8 raster
/// capped at `max_edge` on the long edge. For upright `grid` primaries this
/// decodes and downsamples one tile at a time, never holding full-resolution
/// decoded planes or the stitched 24 MP RGB frame in memory. Other layouts
/// fall back to [`decode_primary_rgb8`] + [`box_resize`].
pub(crate) fn decode_primary_rgb8_downsampled(
    source: &[u8],
    meta: &crate::isobmff::ParsedMeta,
    max_edge: u32,
) -> Result<(Vec<u8>, u32, u32), String> {
    let fallback = || -> Result<(Vec<u8>, u32, u32), String> {
        let (rgb, w, h) = decode_primary_rgb8(source)?;
        let (tw, th) = fitted_even_dimensions(w, h, max_edge)?;
        let out = if (tw, th) == (w, h) {
            rgb
        } else {
            box_resize(&rgb, w, h, tw, th)
        };
        Ok((out, tw, th))
    };

    let Some(primary) = meta.items.iter().find(|i| i.item_id == meta.primary_id) else {
        return fallback();
    };
    if primary.itype != "grid" {
        return fallback();
    }
    let chain = crate::heif_item_decode::item_transform_chain(meta, meta.primary_id)?;
    if crate::heif_item_decode::transform_chain_orientation(&chain)?.to_u16() != 1 {
        return fallback();
    }
    let grid_payload = crate::iso_validate::read_item_payload(source, meta, meta.primary_id)?;
    let (rows, columns, out_w, out_h) = crate::iso_validate::parse_grid_payload(&grid_payload)?;
    let tile_ids: Vec<u32> = meta
        .refs
        .iter()
        .filter(|r| r.from == meta.primary_id && r.rtype == "dimg")
        .flat_map(|r| r.to.iter().copied())
        .collect();
    if rows == 0
        || columns == 0
        || tile_ids.len() != (rows * columns) as usize
        || out_w == 0
        || out_h == 0
    {
        return fallback();
    }
    let (tw, th) = fitted_even_dimensions(out_w, out_h, max_edge)?;
    if (tw, th) == (out_w, out_h) {
        return fallback();
    }
    let (tw_u, th_u) = (tw as usize, th as usize);
    let (out_w_u, out_h_u) = (out_w as usize, out_h as usize);

    // Accumulate exact area weights via per-source-pixel splatting (each source
    // pixel overlaps at most 2 destination bins per axis when downscaling).
    let mut acc = vec![0.0f64; tw_u * th_u * 3];
    let mut weights = vec![0.0f64; tw_u * th_u];
    let workers = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .min(8);
    let mut tile_w = 0usize;
    let mut tile_h = 0usize;
    for (wave_idx, wave) in tile_ids.chunks(workers).enumerate() {
        let mut slots: Vec<Option<Result<crate::heif_item_decode::ComponentImage, String>>> =
            Vec::new();
        slots.resize_with(wave.len(), || None);
        std::thread::scope(|scope| {
            for (tile_id, slot) in wave.iter().zip(slots.iter_mut()) {
                scope.spawn(move || {
                    *slot = Some(crate::heif_item_decode::decode_item_components8(
                        source, meta, *tile_id,
                    ));
                });
            }
        });
        for (wave_offset, slot) in slots.into_iter().enumerate() {
            let index = wave_idx * workers + wave_offset;
            // A tile may lack the grid's ICC profile. The full decoder
            // resolves the primary's color declaration for the whole image.
            let Ok(comp) = slot.expect("tile wave slot filled") else {
                return fallback();
            };
            if comp.channels != 3 || comp.width == 0 || comp.height == 0 {
                return fallback();
            }
            if index == 0 {
                tile_w = comp.width as usize;
                tile_h = comp.height as usize;
            }
            let column = index % columns as usize;
            let row = index / columns as usize;
            let origin_x = column * tile_w;
            let origin_y = row * tile_h;
            if origin_x >= out_w_u || origin_y >= out_h_u {
                continue;
            }
            let cw = tile_w.min(out_w_u - origin_x);
            let ch = tile_h.min(out_h_u - origin_y);
            if (comp.width as usize) < cw || (comp.height as usize) < ch {
                return fallback();
            }
            let comp_w = comp.width as usize;
            let x_cols: Vec<(usize, usize, f64, f64)> = (0..cw)
                .map(|lx| {
                    let gx = origin_x + lx;
                    let sx0 = gx as f64 * tw as f64 / out_w as f64;
                    let sx1 = (gx + 1) as f64 * tw as f64 / out_w as f64;
                    let dx0 = (sx0.floor() as usize).min(tw_u - 1);
                    let dx1 = (((sx1 - 1e-9).floor() as usize).max(dx0)).min(tw_u - 1);
                    (dx0, dx1, sx0, sx1)
                })
                .collect();
            for ly in 0..ch {
                let gy = origin_y + ly;
                let sy0 = gy as f64 * th as f64 / out_h as f64;
                let sy1 = (gy + 1) as f64 * th as f64 / out_h as f64;
                let dy0 = (sy0.floor() as usize).min(th_u - 1);
                let dy1 = (((sy1 - 1e-9).floor() as usize).max(dy0)).min(th_u - 1);
                for lx in 0..cw {
                    let (dx0, dx1, sx0, sx1) = x_cols[lx];
                    let s_at = (ly * comp_w + lx) * 3;
                    let r = comp.pixels[s_at] as f64;
                    let g = comp.pixels[s_at + 1] as f64;
                    let b = comp.pixels[s_at + 2] as f64;
                    for dy in dy0..=dy1 {
                        let wy = ((dy + 1) as f64).min(sy1) - (dy as f64).max(sy0);
                        if wy <= 0.0 {
                            continue;
                        }
                        for dx in dx0..=dx1 {
                            let wx = ((dx + 1) as f64).min(sx1) - (dx as f64).max(sx0);
                            let w = wx * wy;
                            if w <= 0.0 {
                                continue;
                            }
                            let d_idx = dy * tw_u + dx;
                            weights[d_idx] += w;
                            acc[d_idx * 3] += r * w;
                            acc[d_idx * 3 + 1] += g * w;
                            acc[d_idx * 3 + 2] += b * w;
                        }
                    }
                }
            }
        }
    }
    let mut out = vec![0u8; tw_u * th_u * 3];
    for i in 0..tw_u * th_u {
        if weights[i] > 0.0 {
            out[i * 3] = (acc[i * 3] / weights[i]).round().clamp(0.0, 255.0) as u8;
            out[i * 3 + 1] = (acc[i * 3 + 1] / weights[i]).round().clamp(0.0, 255.0) as u8;
            out[i * 3 + 2] = (acc[i * 3 + 2] / weights[i]).round().clamp(0.0, 255.0) as u8;
        }
    }
    Ok((out, tw, th))
}

/// Area-covered mean resample in linear light (f32, interleaved RGB).
///
/// The destination pixel is the coverage-weighted mean of the source pixels it
/// covers, which is the resample the native pipeline applies after scene-linear
/// reconstruction. It is not nearest-neighbour and it must run before the log
/// encode, not on encoded codes.
pub fn area_resize_linear_rgb(
    linear: &[f32],
    width: u32,
    height: u32,
    target_width: u32,
    target_height: u32,
) -> Result<Vec<f32>, String> {
    let (width, height) = (width as usize, height as usize);
    let (target_width, target_height) = (target_width as usize, target_height as usize);
    if width == 0 || height == 0 || target_width == 0 || target_height == 0 {
        return Err("linear thumb resize: zero extent".into());
    }
    if linear.len() != width * height * 3 {
        return Err(format!(
            "linear thumb resize: raster has {} samples for {width}x{height}x3",
            linear.len()
        ));
    }
    if width == target_width && height == target_height {
        return Ok(linear.to_vec());
    }

    let mut out = vec![0.0f32; target_width * target_height * 3];
    for ty in 0..target_height {
        let y0 = ty as f64 * height as f64 / target_height as f64;
        let y1 = (ty + 1) as f64 * height as f64 / target_height as f64;
        for tx in 0..target_width {
            let x0 = tx as f64 * width as f64 / target_width as f64;
            let x1 = (tx + 1) as f64 * width as f64 / target_width as f64;
            let mut accumulator = [0.0f64; 3];
            let mut coverage = 0.0f64;
            for sy in (y0.floor() as usize)..(y1.ceil() as usize).min(height) {
                let y_coverage = ((sy + 1) as f64).min(y1) - (sy as f64).max(y0);
                if y_coverage <= 0.0 {
                    continue;
                }
                for sx in (x0.floor() as usize)..(x1.ceil() as usize).min(width) {
                    let x_coverage = ((sx + 1) as f64).min(x1) - (sx as f64).max(x0);
                    if x_coverage <= 0.0 {
                        continue;
                    }
                    let weight = x_coverage * y_coverage;
                    let offset = (sy * width + sx) * 3;
                    for (acc, sample) in accumulator.iter_mut().zip(&linear[offset..offset + 3]) {
                        *acc += f64::from(*sample) * weight;
                    }
                    coverage += weight;
                }
            }
            if coverage <= 0.0 {
                return Err("linear thumb resize: destination pixel has no coverage".into());
            }
            let destination = (ty * target_width + tx) * 3;
            for (slot, acc) in out[destination..destination + 3]
                .iter_mut()
                .zip(accumulator)
            {
                let value = acc / coverage;
                if !value.is_finite() {
                    return Err("linear thumb resize: non-finite sample".into());
                }
                *slot = value as f32;
            }
        }
    }
    Ok(out)
}

/// Area-average (box) downsample of an interleaved RGB8 raster.
pub fn box_resize(rgb: &[u8], w: u32, h: u32, tw: u32, th: u32) -> Vec<u8> {
    let (w, h, tw, th) = (w as usize, h as usize, tw as usize, th as usize);
    let mut out = vec![0u8; tw * th * 3];
    if w == 0 || h == 0 {
        return out;
    }
    for dy in 0..th {
        // Source rows covered by this destination row (fractional bounds).
        let sy0 = dy as f64 * h as f64 / th as f64;
        let sy1 = (dy + 1) as f64 * h as f64 / th as f64;
        for dx in 0..tw {
            let sx0 = dx as f64 * w as f64 / tw as f64;
            let sx1 = (dx + 1) as f64 * w as f64 / tw as f64;
            let mut acc = [0f64; 3];
            let mut count = 0f64;
            let y0 = sy0.floor() as usize;
            let y1 = (sy1.ceil() as usize).min(h);
            let x0 = sx0.floor() as usize;
            let x1 = (sx1.ceil() as usize).min(w);
            for y in y0..y1 {
                let fy = row_weight(y, sy0, sy1);
                for x in x0..x1 {
                    let fx = col_weight(x, sx0, sx1);
                    let weight = fy * fx;
                    if weight <= 0.0 {
                        continue;
                    }
                    let src = (y * w + x) * 3;
                    acc[0] += rgb[src] as f64 * weight;
                    acc[1] += rgb[src + 1] as f64 * weight;
                    acc[2] += rgb[src + 2] as f64 * weight;
                    count += weight;
                }
            }
            let dst = (dy * tw + dx) * 3;
            if count > 0.0 {
                out[dst] = (acc[0] / count).round().clamp(0.0, 255.0) as u8;
                out[dst + 1] = (acc[1] / count).round().clamp(0.0, 255.0) as u8;
                out[dst + 2] = (acc[2] / count).round().clamp(0.0, 255.0) as u8;
            }
        }
    }
    out
}

fn row_weight(y: usize, y0: f64, y1: f64) -> f64 {
    y1.min((y + 1) as f64) - y0.max(y as f64)
}

fn col_weight(x: usize, x0: f64, x1: f64) -> f64 {
    x1.min((x + 1) as f64) - x0.max(x as f64)
}

/// Convert f32 to f16 (IEEE 754 half-precision) using round-to-nearest-even.
pub fn f32_to_f16(val: f32) -> u16 {
    let bits = val.to_bits();
    let sign = ((bits >> 31) & 1) as u16;
    let exp = ((bits >> 23) & 0xff) as i32;
    let frac = bits & 0x7f_ffff;

    if exp == 0xff {
        let f16_frac = if frac != 0 { 0x200 } else { 0 };
        return (sign << 15) | 0x7c00 | f16_frac;
    }
    let new_exp = exp - 127 + 15;
    if new_exp >= 31 {
        return (sign << 15) | 0x7c00;
    }
    if new_exp <= 0 {
        if new_exp < -10 {
            return sign << 15;
        }
        let frac_full = frac | 0x80_0000;
        let shift = (14 - new_exp) as u32;
        let mut f16_frac = frac_full >> shift;
        let round_bits = frac_full & ((1 << shift) - 1);
        let half_way = 1 << (shift - 1);
        if (round_bits > half_way) || (round_bits == half_way && (f16_frac & 1) != 0) {
            f16_frac += 1;
        }
        return (sign << 15) | (f16_frac as u16);
    }
    let mut f16_frac = frac >> 13;
    let round_bits = frac & 0x1fff;
    if (round_bits > 0x1000) || (round_bits == 0x1000 && (f16_frac & 1) != 0) {
        f16_frac += 1;
    }
    let mant = ((new_exp as u16) << 10) + (f16_frac as u16);
    (sign << 15) | mant
}

/// Compute 32×32 toneLightMap (key "c") and linearLightMap (key "d") in display
/// (presentation) order from decoded primary sRGB pixels.
/// Each map is returned as 2048 bytes (32×32 f16 little-endian).
pub fn compute_presentation_light_maps(rgb: &[u8], width: u32, height: u32) -> (Vec<u8>, Vec<u8>) {
    const SIDE: usize = 32;
    const TONE_SCALE: f32 = 0.71372382;
    const TONE_OFFSET: f32 = 0.02554340;
    const LINEAR_SCALE: f32 = 0.93942103;
    const LINEAR_OFFSET: f32 = 0.06494295;
    const TONE_MIN: f32 = 0.040740966796875;
    const TONE_MAX: f32 = 0.76123046875;
    const LINEAR_MIN: f32 = 0.040740966796875;
    const LINEAR_MAX: f32 = 0.75830078125;

    let w = width as usize;
    let h = height as usize;
    let mut light_c = Vec::with_capacity(SIDE * SIDE * 2);
    let mut light_d = Vec::with_capacity(SIDE * SIDE * 2);

    for ty in 0..SIDE {
        let y0 = ty * h / SIDE;
        let y1 = ((ty + 1) * h / SIDE).max(y0 + 1).min(h);
        for tx in 0..SIDE {
            let x0 = tx * w / SIDE;
            let x1 = ((tx + 1) * w / SIDE).max(x0 + 1).min(w);
            let mut sum_luma = 0.0f64;
            let mut count = 0usize;
            for y in y0..y1 {
                let row_start = y * w * 3;
                for x in x0..x1 {
                    let idx = row_start + x * 3;
                    let r = rgb[idx] as f64 / 255.0;
                    let g = rgb[idx + 1] as f64 / 255.0;
                    let b = rgb[idx + 2] as f64 / 255.0;
                    sum_luma += 0.2126 * r + 0.7152 * g + 0.0722 * b;
                    count += 1;
                }
            }
            let avg = if count > 0 {
                (sum_luma / count as f64) as f32
            } else {
                0.0
            };
            let t_val = (avg * TONE_SCALE + TONE_OFFSET).clamp(TONE_MIN, TONE_MAX);
            let l_val = (avg * LINEAR_SCALE + LINEAR_OFFSET).clamp(LINEAR_MIN, LINEAR_MAX);
            light_c.extend_from_slice(&f32_to_f16(t_val).to_le_bytes());
            light_d.extend_from_slice(&f32_to_f16(l_val).to_le_bytes());
        }
    }
    (light_c, light_d)
}

/// Convert presentation-ordered 32×32 f16 light map into storage coordinates
/// according to EXIF storage orientation (1..8).
pub fn storage_ordered_light_map(presentation: &[u8], orientation: u16) -> Vec<u8> {
    const SIDE: usize = 32;
    if presentation.len() != SIDE * SIDE * 2 {
        return presentation.to_vec();
    }
    let mut out = vec![0u8; SIDE * SIDE * 2];
    for storage_y in 0..SIDE {
        for storage_x in 0..SIDE {
            let (disp_x, disp_y) = match orientation {
                2 => (SIDE - 1 - storage_x, storage_y),
                3 => (SIDE - 1 - storage_x, SIDE - 1 - storage_y),
                4 => (storage_x, SIDE - 1 - storage_y),
                5 => (storage_y, storage_x),
                6 => (SIDE - 1 - storage_y, storage_x),
                7 => (SIDE - 1 - storage_y, SIDE - 1 - storage_x),
                8 => (storage_y, SIDE - 1 - storage_x),
                _ => (storage_x, storage_y),
            };
            let src_idx = (disp_y * SIDE + disp_x) * 2;
            let dst_idx = (storage_y * SIDE + storage_x) * 2;
            out[dst_idx] = presentation[src_idx];
            out[dst_idx + 1] = presentation[src_idx + 1];
        }
    }
    out
}

/// Compute 32×32 toneLightMap and linearLightMap in storage order.
pub fn compute_storage_light_maps(
    rgb: &[u8],
    width: u32,
    height: u32,
    orientation: u16,
) -> (Vec<u8>, Vec<u8>) {
    let (c_pres, d_pres) = compute_presentation_light_maps(rgb, width, height);
    (
        storage_ordered_light_map(&c_pres, orientation),
        storage_ordered_light_map(&d_pres, orientation),
    )
}

/// Compute the linear light map ("d") from the resized scene-linear raster
/// in storage order: per-cell Rec.709 luma of `scene / baseline_exposure`
/// (the same exposure normalization the Apple Log encode applies), then the
/// existing "d" calibration (`LINEAR_*` in
/// [`compute_presentation_light_maps`]). Taking `d` from the scene raster —
/// not the SDR primary — is what makes an HDR gain change move the map.
pub fn light_map_d_from_scene(
    scene_linear: &[f32],
    width: u32,
    height: u32,
    baseline_exposure: f32,
) -> Result<Vec<u8>, String> {
    const SIDE: usize = 32;
    const LINEAR_SCALE: f32 = 0.93942103;
    const LINEAR_OFFSET: f32 = 0.06494295;
    const LINEAR_MIN: f32 = 0.040740966796875;
    const LINEAR_MAX: f32 = 0.75830078125;
    let (w, h) = (width as usize, height as usize);
    if w == 0 || h == 0 || scene_linear.len() != w * h * 3 {
        return Err(format!(
            "linear thumb light map d: raster has {} samples for {width}x{height}x3",
            scene_linear.len()
        ));
    }
    if !baseline_exposure.is_finite() || baseline_exposure <= 0.0 {
        return Err("linear thumb light map d: baseline exposure must be finite and > 0".into());
    }
    let mut out = Vec::with_capacity(SIDE * SIDE * 2);
    for ty in 0..SIDE {
        let y0 = ty * h / SIDE;
        let y1 = ((ty + 1) * h / SIDE).max(y0 + 1).min(h);
        for tx in 0..SIDE {
            let x0 = tx * w / SIDE;
            let x1 = ((tx + 1) * w / SIDE).max(x0 + 1).min(w);
            let mut sum = 0.0f64;
            let mut count = 0usize;
            for y in y0..y1 {
                let row = y * w * 3;
                for x in x0..x1 {
                    let at = row + x * 3;
                    let luma = (0.2126 * scene_linear[at]
                        + 0.7152 * scene_linear[at + 1]
                        + 0.0722 * scene_linear[at + 2])
                        / baseline_exposure;
                    if !luma.is_finite() {
                        return Err("linear thumb light map d: non-finite scene luma".into());
                    }
                    sum += f64::from(luma.max(0.0));
                    count += 1;
                }
            }
            let avg = if count > 0 {
                (sum / count as f64) as f32
            } else {
                0.0
            };
            let value = (avg * LINEAR_SCALE + LINEAR_OFFSET).clamp(LINEAR_MIN, LINEAR_MAX);
            out.extend_from_slice(&f32_to_f16(value).to_le_bytes());
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    #[test]
    #[ignore = "requires XDREMUX_PORTABLE_MEDIA_ROOT"]
    fn portable_grid_falls_back_when_a_tile_requires_the_primary_icc() {
        use crate::isobmff::{make_box, parse_source_meta, PropertyInfo};
        let root =
            std::path::PathBuf::from(std::env::var_os("XDREMUX_PORTABLE_MEDIA_ROOT").unwrap());
        let source =
            std::fs::read(root.join("test-media/sources/cast-study/cast1_琥珀/IMG_3754.HEIC"))
                .unwrap();
        let mut meta = parse_source_meta(&source).unwrap();
        let tile = meta
            .refs
            .iter()
            .find(|r| r.from == meta.primary_id && r.rtype == "dimg")
            .unwrap()
            .to[0];
        // Give the tile a Display P3 declaration without its own profile.
        let index = meta.props.len() as u32 + 1;
        meta.props.push(PropertyInfo {
            index,
            ptype: "colr".into(),
            raw: make_box(b"colr", b"nclx\x00\x0c\x00\x0d\x00\x01\x80"),
        });
        let entry = meta
            .ipma_entries
            .iter_mut()
            .find(|e| e.item_id == tile)
            .unwrap();
        entry
            .associations
            .retain(|&(i, _)| meta.props[i as usize - 1].ptype != "colr");
        entry.associations.push((index, false));
        let err = crate::heif_item_decode::decode_item_components8(&source, &meta, tile)
            .err()
            .unwrap();
        assert!(err.contains("no ICC profile"), "{err}");
        let (actual, w, h) = super::decode_primary_rgb8_downsampled(&source, &meta, 256).unwrap();
        let (full, sw, sh) = super::decode_primary_rgb8(&source).unwrap();
        assert_eq!((w, h), super::fitted_even_dimensions(sw, sh, 256).unwrap());
        assert!(actual == super::box_resize(&full, sw, sh, w, h));
    }

    #[test]
    fn fused_scene_and_primary_resize_matches_reference_bit_exact() {
        let (w, h) = (73u32, 41u32);
        let mut rgb = Vec::with_capacity((w * h * 3) as usize);
        for i in 0..(w * h) {
            rgb.push(((i * 37) % 256) as u8);
            rgb.push(((i * 91 + 17) % 256) as u8);
            rgb.push(((i * 53 + 201) % 256) as u8);
        }
        let ref_linearize = |plane: Option<&GainMapPlane<'_>>| -> Vec<f32> {
            let mut out = Vec::new();
            for (pi, ch) in rgb.chunks_exact(3).enumerate() {
                let x = (pi % w as usize) as u32;
                let y = (pi / w as usize) as u32;
                for (c, &s) in ch.iter().enumerate() {
                    let base = crate::apple_log::srgb8_to_linear(s) as f32;
                    out.push(match plane {
                        Some(p) => p.scene_sample(base, x, y, w, h, c),
                        None => base,
                    });
                }
            }
            out
        };
        for (tw, th) in [(32u32, 20u32), (w, h)] {
            for plane_opt in [None] {
                let (s, p) = area_resize_scene_and_primary(&rgb, w, h, plane_opt, tw, th).unwrap();
                let rs = area_resize_linear_rgb(&ref_linearize(None), w, h, tw, th).unwrap();
                assert_eq!(s, rs);
                assert_eq!(p, rs);
            }
            // Monochrome and RGB gain planes at different resolutions.
            for (gw, gh, gch) in [
                (19usize, 13usize, 1usize),
                (19, 13, 3),
                (w as usize, h as usize, 1),
            ] {
                let params = vec![
                    GainChannelParams {
                        min_log2: -1.25,
                        max_log2: 2.5,
                        gamma: 1.7,
                        offset_sdr: 0.004,
                        offset_hdr: 0.01,
                    };
                    gch.min(3)
                ];
                let samples: Vec<u16> = (0..gw * gh * gch)
                    .map(|i| ((i * 131 + 7) % 1024) as u16)
                    .collect();
                let plane = GainMapPlane {
                    samples: &samples,
                    width: gw as u32,
                    height: gh as u32,
                    channels: gch as u8,
                    bit_depth: 10,
                    params: &params,
                    base_rendition_is_hdr: false,
                };
                let (s, p) =
                    area_resize_scene_and_primary(&rgb, w, h, Some(&plane), tw, th).unwrap();
                let rs =
                    area_resize_linear_rgb(&ref_linearize(Some(&plane)), w, h, tw, th).unwrap();
                let rp = area_resize_linear_rgb(&ref_linearize(None), w, h, tw, th).unwrap();
                assert_eq!(s, rs, "scene mismatch gw={gw} gch={gch} tw={tw}");
                assert_eq!(p, rp, "primary mismatch gw={gw} gch={gch} tw={tw}");
            }
        }
    }

    use super::*;

    #[test]
    fn gain_map_plane_maps_codes_and_samples_nearest() {
        let params = [GainChannelParams {
            min_log2: 0.0,
            max_log2: 2.0,
            gamma: 1.0,
            offset_sdr: 0.0,
            offset_hdr: 0.0,
        }];
        let plane = GainMapPlane {
            samples: &[0u16, 255u16],
            width: 2,
            height: 1,
            channels: 1,
            bit_depth: 8,
            params: &params,
            base_rendition_is_hdr: false,
        };
        assert!(plane.validate().is_ok());
        assert!((plane.gain_log2_at(0, 0, 4, 1, 0) - 0.0).abs() < 1e-6);
        assert!((plane.gain_log2_at(2, 0, 4, 1, 0) - 2.0).abs() < 1e-6);
        assert!((plane.gain_log2_at(3, 0, 4, 1, 0) - 2.0).abs() < 1e-6);
        assert!((plane.scene_sample(0.5, 2, 0, 4, 1, 0) - 2.0).abs() < 1e-5);

        let empty = GainMapPlane {
            samples: &[],
            width: 0,
            height: 0,
            channels: 1,
            bit_depth: 8,
            params: &params,
            base_rendition_is_hdr: false,
        };
        assert!(empty.validate().is_err());

        let identity_params = [GainChannelParams::IDENTITY];
        let no_headroom = GainMapPlane {
            samples: &[255u16],
            width: 1,
            height: 1,
            channels: 1,
            bit_depth: 8,
            params: &identity_params,
            base_rendition_is_hdr: false,
        };
        assert!(no_headroom.validate().is_ok());
        assert!((no_headroom.scene_sample(0.25, 0, 0, 1, 1, 0) - 0.25).abs() < 1e-6);
    }

    /// Plan 0.5.0-C1.4 numeric cases. Expected values are hand-computed from
    /// the ISO 21496-1 formulas in the test body — never by calling the
    /// reconstruction under test.
    #[test]
    fn gain_reconstruction_matches_hand_computed_iso_values() {
        // Case 1: unit gain (min == max == 0 stops) keeps the base at any
        // code, with zero offsets.
        let identity = [GainChannelParams::IDENTITY];
        let unit = GainMapPlane {
            samples: &[0u16, 128u16, 255u16],
            width: 3,
            height: 1,
            channels: 1,
            bit_depth: 8,
            params: &identity,
            base_rendition_is_hdr: false,
        };
        for x in 0..3u32 {
            let expected = 0.4f32; // (0.4 + 0) * 2^0 - 0
            assert!((unit.scene_sample(0.4, x, 0, 3, 1, 0) - expected).abs() < 1e-6);
        }

        // Case 2: non-unit gamma and non-zero offsets, 10-bit codes.
        // code 256 of 1023 -> p = 256/1023; gamma 2 -> p^(1/2);
        // G = -0.5 + (1.5 - (-0.5)) * sqrt(p); scene = (base + 0.25) * 2^G - 0.125.
        let params = [GainChannelParams {
            min_log2: -0.5,
            max_log2: 1.5,
            gamma: 2.0,
            offset_sdr: 0.25,
            offset_hdr: 0.125,
        }];
        let plane = GainMapPlane {
            samples: &[256u16],
            width: 1,
            height: 1,
            channels: 1,
            bit_depth: 10,
            params: &params,
            base_rendition_is_hdr: false,
        };
        let p = 256.0f32 / 1023.0;
        let g_expected = -0.5 + 2.0 * p.sqrt();
        let scene_expected = (0.5f32 + 0.25) * g_expected.exp2() - 0.125;
        assert!((plane.gain_log2_at(0, 0, 1, 1, 0) - g_expected).abs() < 1e-6);
        assert!((plane.scene_sample(0.5, 0, 0, 1, 1, 0) - scene_expected).abs() < 1e-6);

        // Case 3: RGB plane where only the red channel carries gain.
        // Green and blue must pass through their own (identity) parameters
        // unchanged at the same pixel — no luma collapse.
        let rgb_params = [
            GainChannelParams {
                min_log2: 0.0,
                max_log2: 2.0,
                gamma: 1.0,
                offset_sdr: 0.0,
                offset_hdr: 0.0,
            },
            GainChannelParams::IDENTITY,
            GainChannelParams::IDENTITY,
        ];
        let rgb_plane = GainMapPlane {
            samples: &[255u16, 255u16, 255u16],
            width: 1,
            height: 1,
            channels: 3,
            bit_depth: 8,
            params: &rgb_params,
            base_rendition_is_hdr: false,
        };
        assert!((rgb_plane.scene_sample(0.25, 0, 0, 1, 1, 0) - 1.0).abs() < 1e-6); // 0.25 * 2^2
        assert!((rgb_plane.scene_sample(0.25, 0, 0, 1, 1, 1) - 0.25).abs() < 1e-6);
        assert!((rgb_plane.scene_sample(0.25, 0, 0, 1, 1, 2) - 0.25).abs() < 1e-6);

        // A malformed plane reports an error instead of guessing.
        let broken = GainMapPlane {
            samples: &[0u16, 0u16],
            width: 2,
            height: 2,
            channels: 1,
            bit_depth: 8,
            params: &identity,
            base_rendition_is_hdr: false,
        };
        assert!(broken.validate().is_err());
    }

    #[test]
    fn transform_chain_undo_and_replay_are_inverse() {
        // 3x2 raster, distinct value per pixel (R channel).
        let src: Vec<u8> = (0..6).flat_map(|i| [i as u8, 0, 0]).collect();
        let chains: Vec<Vec<ItemTransform>> = vec![
            vec![ItemTransform::Mirror(0)],
            vec![ItemTransform::Mirror(1)],
            vec![ItemTransform::RotateCcw(1), ItemTransform::Mirror(0)],
            vec![ItemTransform::Mirror(1), ItemTransform::RotateCcw(3)],
            vec![ItemTransform::RotateCcw(2)],
            vec![],
        ];
        for chain in chains {
            // Coded → display (forward), then display → coded (undo).
            let (dw, dh, display_f32) = apply_transform_chain_rgb_f32(
                &src.iter().map(|&v| f32::from(v)).collect::<Vec<_>>(),
                3,
                2,
                &chain,
            );
            let display8: Vec<u8> = display_f32.iter().map(|&v| v as u8).collect();
            let (back, bw, bh) = undo_transform_chain_rgb8(display8, dw, dh, &chain);
            assert_eq!((bw, bh), (3, 2), "chain {chain:?}");
            assert_eq!(back, src, "round trip for {chain:?}");
        }
        // Mirror(0) alone flips left↔right: row0 becomes [2,1,0], row1 [5,4,3].
        let (_, _, flipped) = apply_transform_chain_rgb_f32(
            &src.iter().map(|&v| f32::from(v)).collect::<Vec<_>>(),
            3,
            2,
            &[ItemTransform::Mirror(0)],
        );
        let r: Vec<f32> = flipped.chunks_exact(3).map(|p| p[0]).collect();
        assert_eq!(r, vec![2.0, 1.0, 0.0, 5.0, 4.0, 3.0]);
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
            let convert =
                crate::heif_item_decode::gain_444_converter(crate::heif_item_decode::Nclx {
                    full_range: true,
                    ..Default::default()
                })
                .unwrap();
            let back = convert(y_plane[0], u_plane[0], v_plane[0]);
            for (want, got) in rgb.iter().zip(back.iter()) {
                assert!(
                    (*want as i32 - *got as i32).abs() <= 1,
                    "{rgb:?} -> {back:?}"
                );
            }
        }
    }

    #[test]
    fn light_map_d_tracks_scene_raster_not_sdr_primary() {
        // Same footprint, two scene rasters differing only in the bright
        // corner: "d" must differ there, and stay put elsewhere.
        let (w, h) = (32u32, 32u32);
        let mut flat = vec![0.1f32; (w * h * 3) as usize];
        let mut bright_corner = flat.clone();
        for y in 0..8usize {
            for x in 0..8usize {
                let at = (y * w as usize + x) * 3;
                bright_corner[at] = 0.9;
                bright_corner[at + 1] = 0.9;
                bright_corner[at + 2] = 0.9;
            }
        }
        let d_flat = light_map_d_from_scene(&flat, w, h, 1.0).unwrap();
        let d_bright = light_map_d_from_scene(&bright_corner, w, h, 1.0).unwrap();
        assert_eq!(d_flat.len(), 32 * 32 * 2);
        let cell = |bytes: &[u8], tx: usize, ty: usize| -> u16 {
            let at = (ty * 32 + tx) * 2;
            u16::from_le_bytes([bytes[at], bytes[at + 1]])
        };
        assert_ne!(cell(&d_flat, 2, 2), cell(&d_bright, 2, 2));
        assert_eq!(cell(&d_flat, 30, 30), cell(&d_bright, 30, 30));
        assert!(light_map_d_from_scene(&flat[..10], w, h, 1.0).is_err());
    }

    #[test]
    fn test_f32_to_f16_known_values() {
        assert_eq!(f32_to_f16(0.0), 0x0000);
        assert_eq!(f32_to_f16(1.0), 0x3c00);
        assert_eq!(f32_to_f16(0.5), 0x3800);
        assert_eq!(f32_to_f16(2.0), 0x4000);
        assert_eq!(f32_to_f16(-1.0), 0xbc00);
    }

    #[test]
    fn test_light_map_dimensions_and_clamping() {
        // 64x64 white image
        let white = vec![255u8; 64 * 64 * 3];
        let (c, d) = compute_presentation_light_maps(&white, 64, 64);
        assert_eq!(c.len(), 32 * 32 * 2);
        assert_eq!(d.len(), 32 * 32 * 2);

        // 64x64 black image
        let black = vec![0u8; 64 * 64 * 3];
        let (cb, db) = compute_presentation_light_maps(&black, 64, 64);
        assert_eq!(cb.len(), 32 * 32 * 2);
        assert_eq!(db.len(), 32 * 32 * 2);
    }

    #[test]
    fn test_storage_ordered_light_map_identity() {
        let dummy: Vec<u8> = (0..(32 * 32 * 2)).map(|i| (i & 0xff) as u8).collect();
        let reordered = storage_ordered_light_map(&dummy, 1);
        assert_eq!(dummy, reordered);
    }

    // ---------- native geometry contract (P0-1) ----------

    #[test]
    fn rotate_ccw_inverts_the_storage_cw_rotation() {
        // 3x2 raster, one distinct value per pixel (R channel).
        let src: Vec<f32> = (0..6).flat_map(|i| [i as f32, 0.0, 0.0]).collect();
        // One CCW turn: out is 2x3, out(x', y') = src(2 - y', x').
        let (w, h, out) = rotate_ccw_rgb_f32(&src, 3, 2, 1);
        assert_eq!((w, h), (2, 3));
        let r: Vec<f32> = out.chunks_exact(3).map(|p| p[0]).collect();
        assert_eq!(r, vec![2.0, 5.0, 1.0, 4.0, 0.0, 3.0]);
        let (w4, h4, full) = rotate_ccw_rgb_f32(&src, 3, 2, 4);
        assert_eq!((w4, h4, full), (3, 2, src.clone()));
        let (w0, h0, none) = rotate_ccw_rgb_f32(&src, 3, 2, 0);
        assert_eq!((w0, h0, none), (3, 2, src));
    }

    #[test]
    fn fitted_even_dimensions_follow_the_native_contract() {
        // 4:3 landscape keeps the native 1024x768 shape.
        assert_eq!(
            fitted_even_dimensions(4032, 3024, 1024).unwrap(),
            (1024, 768)
        );
        // 16:9 keeps its aspect instead of being cropped to 4:3.
        assert_eq!(
            fitted_even_dimensions(4032, 2268, 1024).unwrap(),
            (1024, 576)
        );
        // Portrait coded frame stays portrait (irot handles display rotation).
        assert_eq!(
            fitted_even_dimensions(3024, 4032, 1024).unwrap(),
            (768, 1024)
        );
        // Small images are never upscaled.
        assert_eq!(fitted_even_dimensions(800, 600, 1024).unwrap(), (800, 600));
        // Odd edges are forced even and stay inside the budget.
        let (w, h) = fitted_even_dimensions(4001, 3001, 1024).unwrap();
        assert_eq!((w % 2, h % 2), (0, 0));
        assert!(w <= 1024 && h <= 1024);
        // Extreme aspect still yields an even raster inside the budget.
        let (w, h) = fitted_even_dimensions(10000, 100, 1024).unwrap();
        assert_eq!((w, h), (1024, 10));
    }

    #[test]
    fn fitted_even_dimensions_rejects_degenerate_input() {
        assert!(fitted_even_dimensions(0, 100, 1024).is_err());
        assert!(fitted_even_dimensions(100, 0, 1024).is_err());
        assert!(fitted_even_dimensions(100, 100, 1).is_err());
    }

    #[test]
    fn area_resize_linear_averages_coverage() {
        // 4x4 with column-graded values -> 2x2 averages per quadrant.
        let mut raster = vec![0.0f32; 4 * 4 * 3];
        for y in 0..4 {
            for x in 0..4 {
                let v = (x + 1) as f32;
                let offset = (y * 4 + x) * 3;
                raster[offset] = v;
                raster[offset + 1] = v;
                raster[offset + 2] = v;
            }
        }
        let out = area_resize_linear_rgb(&raster, 4, 4, 2, 2).unwrap();
        assert_eq!(out.len(), 2 * 2 * 3);
        // Left quadrant covers x=0,1 (mean 1.5); right covers x=2,3 (mean 3.5).
        assert!((out[0] - 1.5).abs() < 1e-6);
        assert!((out[3] - 3.5).abs() < 1e-6);
        // Rows are identical because the source is column-only graded.
        assert!((out[6] - 1.5).abs() < 1e-6);
        assert!((out[9] - 3.5).abs() < 1e-6);
    }

    #[test]
    fn area_resize_linear_identity_and_validation() {
        let raster = vec![0.25f32; 3 * 2 * 3];
        let same = area_resize_linear_rgb(&raster, 3, 2, 3, 2).unwrap();
        assert_eq!(same, raster);
        assert!(area_resize_linear_rgb(&raster, 3, 2, 0, 2).is_err());
        assert!(area_resize_linear_rgb(&[], 0, 0, 2, 2).is_err());
        assert!(area_resize_linear_rgb(&[0.0; 5], 3, 2, 2, 2).is_err());
    }
}
