//! Standard ISO 21496-1 HDR HEICs through the public entry points (plan
//! 0.4.9 §2; acceptance B, D and E).
//!
//! The files are built here, not by the writer under test, so the conversion
//! has to cope with a container it did not produce: payloads spread over
//! several extents, a gridded primary image, 8/10/12-bit and one/three-channel
//! gain maps, and tone-map references that do not form a usable graph.

use std::ffi::{CStr, CString};
use std::path::{Path, PathBuf};

use xdremux_core::iso_validate::validate_gain_map_structure;
use xdremux_core::isobmff::{
    make_box, make_iinf_box, make_iloc_box, make_infe_box, make_ipma_entry, make_iref_full_box,
    make_ispe_box, make_pitm_box, IlocEntry, IrefEntry, ParsedMeta,
};
use xdremux_core::{ConversionResult, ConvertConfig};

const PRIMARY: u32 = 1;
const TMAP: u32 = 2;
const GAIN: u32 = 3;
const FIRST_GAIN_TILE: u32 = 4;
const PRIMARY_TILE: (u32, u32) = (256, 128);
const GAIN_TILE: (u32, u32) = (16, 16);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Fault {
    /// The tone map references the primary image and its gain map, in that order.
    None,
    /// The tone map references the gain map only.
    ToneMapReferencesGainOnly,
    /// The tone map lists the gain map where the primary image belongs.
    GainMapListedAsPrimary,
    /// The tone map is located, but its extent is empty.
    ToneMapPayloadEmpty,
    /// A gain-map tile has no `iloc` entry.
    GainTileNotLocated,
    /// The tone map lists the primary image where its gain map belongs.
    GainMapIsThePrimaryImage,
    /// The primary grid lists itself as one of its tiles.
    PrimaryGridListsItself,
    /// The primary grid lists fewer tiles than its payload declares.
    PrimaryGridListsFewerTiles,
}

#[derive(Clone, Copy)]
struct Spec {
    /// 1: the primary image is one coded image. More: a grid of that many tiles.
    primary_tiles: usize,
    /// Rows and columns of the gain map grid.
    gain_grid: (usize, usize),
    /// Bit depth of the gain map tiles.
    gain_bits: u8,
    /// Channels the gain map declares.
    gain_channels: u8,
    /// chroma_format_idc of the gain map tiles.
    gain_chroma: u8,
    /// Store every payload as two extents that are not next to each other.
    split_extents: bool,
    /// The gain map is one coded image, not a grid of tiles.
    gain_coded: bool,
    fault: Fault,
}

impl Default for Spec {
    fn default() -> Self {
        Self {
            primary_tiles: 1,
            gain_grid: (1, 1),
            gain_bits: 8,
            gain_channels: 1,
            gain_chroma: 0,
            split_extents: false,
            gain_coded: false,
            fault: Fault::None,
        }
    }
}

/// Bytes that differ from item to item, so a swapped payload would be noticed.
fn blob(seed: u8, len: usize) -> Vec<u8> {
    (0..len)
        .map(|i| {
            let step = i as u8;
            (seed.wrapping_mul(step.wrapping_add(7)) ^ step.wrapping_mul(29)).wrapping_add(seed)
        })
        .collect()
}

fn hvcc(chroma: u8, bits: u8) -> Vec<u8> {
    let mut record = vec![
        1,    // configurationVersion
        0x01, // general_profile_idc = 1 (Main)
        0x60, 0, 0, 0, // general_profile_compatibility_flags
        0x90, 0, 0, 0, 0, 0,  // general_constraint_indicator_flags
        93, // general_level_idc
        0xF0, 0,    // min_spatial_segmentation_idc
        0xFC, // parallelismType
    ];
    record.push(0xFC | chroma);
    record.push(0xF8 | (bits - 8));
    record.push(0xF8 | (bits - 8));
    record.extend_from_slice(&[0, 0]); // avgFrameRate
    record.push(0x0F); // constantFrameRate, lengthSizeMinusOne
    record.push(0); // numOfArrays
    make_box(b"hvcC", &record)
}

fn pixi(channels: u8, bits: u8) -> Vec<u8> {
    let mut payload = vec![0, 0, 0, 0, channels];
    payload.extend(std::iter::repeat(bits).take(usize::from(channels)));
    make_box(b"pixi", &payload)
}

/// An `nclx` colour information box (Display P3 primaries).
fn colr() -> Vec<u8> {
    make_box(b"colr", &[b'n', b'c', b'l', b'x', 0, 9, 0, 16, 0, 0, 0x80])
}

/// One Exif item payload, laid out like a camera's: the offset to the TIFF
/// header, the `Exif` marker, an IFD0 (Make, Orientation, Exif IFD pointer)
/// and an Exif IFD (version, time, colour space, pixel dimensions).
fn exif_item() -> Vec<u8> {
    let entry = |tiff: &mut Vec<u8>, tag: u16, typ: u16, count: u32, value: [u8; 4]| {
        tiff.extend_from_slice(&tag.to_le_bytes());
        tiff.extend_from_slice(&typ.to_le_bytes());
        tiff.extend_from_slice(&count.to_le_bytes());
        tiff.extend_from_slice(&value);
    };
    let mut tiff = Vec::new();
    tiff.extend_from_slice(b"II");
    tiff.extend_from_slice(&42u16.to_le_bytes());
    tiff.extend_from_slice(&8u32.to_le_bytes());
    // IFD0 occupies 8..50; the Exif IFD that follows occupies 50..116.
    tiff.extend_from_slice(&3u16.to_le_bytes());
    entry(&mut tiff, 0x010F, 2, 8, 116u32.to_le_bytes()); // Make
    entry(&mut tiff, 0x0112, 3, 1, [1, 0, 0, 0]); // Orientation = normal
    entry(&mut tiff, 0x8769, 4, 1, 50u32.to_le_bytes()); // Exif IFD pointer
    tiff.extend_from_slice(&0u32.to_le_bytes());
    tiff.extend_from_slice(&5u16.to_le_bytes());
    entry(&mut tiff, 0x9000, 7, 4, *b"0232"); // ExifVersion
    entry(&mut tiff, 0x9003, 2, 20, 124u32.to_le_bytes()); // DateTimeOriginal
    entry(&mut tiff, 0xA001, 3, 1, [1, 0, 0, 0]); // ColorSpace = sRGB
    entry(
        &mut tiff,
        0xA002,
        4,
        1,
        PRIMARY_TILE.0.to_le_bytes(), // PixelXDimension
    );
    entry(
        &mut tiff,
        0xA003,
        4,
        1,
        PRIMARY_TILE.1.to_le_bytes(), // PixelYDimension
    );
    tiff.extend_from_slice(&0u32.to_le_bytes());
    tiff.extend_from_slice(b"XDRemux\0");
    tiff.extend_from_slice(b"2026:12:12 10:00:00\0");

    let mut item = 6u32.to_be_bytes().to_vec();
    item.extend_from_slice(b"Exif\0\0");
    item.extend_from_slice(&tiff);
    item
}

fn grid_payload(rows: u32, columns: u32, tile: (u32, u32)) -> Vec<u8> {
    let width = tile.0 * columns;
    let height = tile.1 * rows;
    let mut payload = vec![0, 0, (rows - 1) as u8, (columns - 1) as u8];
    payload.extend_from_slice(&(width as u16).to_be_bytes());
    payload.extend_from_slice(&(height as u16).to_be_bytes());
    payload
}

fn build(spec: Spec) -> Vec<u8> {
    assert!(
        spec.gain_bits >= 8 && spec.gain_bits <= 12,
        "8, 10 or 12 bits"
    );
    let gain_tiles = spec.gain_grid.0 * spec.gain_grid.1;
    let primary_is_grid = spec.primary_tiles > 1;
    assert!(
        !spec.gain_coded || gain_tiles == 1,
        "a coded gain map is one image"
    );
    let gain_itype = if spec.gain_coded { "hvc1" } else { "grid" };
    assert!(
        !matches!(
            spec.fault,
            Fault::PrimaryGridListsItself | Fault::PrimaryGridListsFewerTiles
        ) || primary_is_grid,
        "these faults need a gridded primary image"
    );
    let primary_tile_ids: Vec<u32> = (0..spec.primary_tiles)
        .map(|index| FIRST_GAIN_TILE + gain_tiles as u32 + index as u32)
        .collect();
    let exif_id = FIRST_GAIN_TILE + (gain_tiles + spec.primary_tiles) as u32;
    let gain_tile_ids: Vec<u32> = (0..gain_tiles)
        .map(|index| FIRST_GAIN_TILE + index as u32)
        .collect();
    let width = PRIMARY_TILE.0 * spec.primary_tiles.max(1) as u32;
    let height = PRIMARY_TILE.1;

    // Item payloads. The tone map's content is opaque to the container.
    let primary_payload = if primary_is_grid {
        grid_payload(1, spec.primary_tiles as u32, PRIMARY_TILE)
    } else {
        blob(1, 240)
    };
    let mut payloads: Vec<(u32, &str, Vec<u8>)> = vec![
        (PRIMARY, "hvc1", primary_payload),
        (TMAP, "tmap", blob(2, 12)),
        (
            GAIN,
            gain_itype,
            if spec.gain_coded {
                blob(9, 64)
            } else {
                grid_payload(spec.gain_grid.0 as u32, spec.gain_grid.1 as u32, GAIN_TILE)
            },
        ),
    ];
    payloads.extend(
        gain_tile_ids
            .iter()
            .map(|&id| (id, "hvc1", blob(id as u8, 40 + usize::from(id as u8)))),
    );
    payloads.extend(
        primary_tile_ids
            .iter()
            .map(|&id| (id, "hvc1", blob(id as u8, 300 + usize::from(id as u8)))),
    );
    payloads.push((exif_id, "Exif", exif_item()));

    let primary_itype = if primary_is_grid { "grid" } else { "hvc1" };
    let infes: Vec<Vec<u8>> = std::iter::once(make_infe_box(PRIMARY, primary_itype, 0))
        .chain(
            payloads[1..]
                .iter()
                .map(|&(id, itype, _)| make_infe_box(id, itype, 0)),
        )
        .collect();
    let iinf = make_iinf_box(0, &infes);

    let mut refs = vec![IrefEntry {
        rtype: "dimg".into(),
        from: TMAP,
        to: match spec.fault {
            Fault::None => vec![PRIMARY, GAIN],
            Fault::ToneMapReferencesGainOnly => vec![GAIN],
            Fault::GainMapListedAsPrimary => vec![GAIN, PRIMARY],
            Fault::GainMapIsThePrimaryImage => vec![PRIMARY, PRIMARY],
            _ => vec![PRIMARY, GAIN],
        },
    }];
    if !spec.gain_coded {
        refs.push(IrefEntry {
            rtype: "dimg".into(),
            from: GAIN,
            to: gain_tile_ids.clone(),
        });
    }
    if primary_is_grid {
        let mut listed = primary_tile_ids.clone();
        match spec.fault {
            Fault::PrimaryGridListsItself => listed[0] = PRIMARY,
            Fault::PrimaryGridListsFewerTiles => {
                listed.pop();
            }
            _ => {}
        }
        refs.push(IrefEntry {
            rtype: "dimg".into(),
            from: PRIMARY,
            to: listed,
        });
    }
    refs.push(IrefEntry {
        rtype: "cdsc".into(),
        from: exif_id,
        to: vec![PRIMARY, TMAP],
    });
    let iref = make_iref_full_box(0, &refs);

    let props = [
        make_ispe_box(width, height), // 1
        hvcc(1, 8),                   // 2 primary decoder
        colr(),                       // 3
        pixi(3, 8),                   // 4 primary channels
        make_ispe_box(width, height), // 5 tone map
        pixi(3, 8),                   // 6 tone map channels
        make_ispe_box(
            GAIN_TILE.0 * spec.gain_grid.1 as u32,
            GAIN_TILE.1 * spec.gain_grid.0 as u32,
        ), // 7 gain map
        pixi(spec.gain_channels, spec.gain_bits), // 8 gain map channels
        hvcc(spec.gain_chroma, spec.gain_bits), // 9 gain tile decoder
        make_ispe_box(GAIN_TILE.0, GAIN_TILE.1), // 10 gain tile
        make_ispe_box(PRIMARY_TILE.0, PRIMARY_TILE.1), // 11 primary tile
    ]
    .concat();
    let ipco = make_box(b"ipco", &props);
    let essential = |index: u32| (index, true);
    let plain = |index: u32| (index, false);
    let mut associations: Vec<(u32, Vec<(u32, bool)>)> = Vec::new();
    associations.push((
        PRIMARY,
        if primary_is_grid {
            vec![essential(1), essential(3), plain(4)]
        } else {
            vec![essential(1), essential(2), essential(3), plain(4)]
        },
    ));
    associations.push((TMAP, vec![essential(5), plain(6)]));
    associations.push((
        GAIN,
        if spec.gain_coded {
            // A coded gain map carries its own decoder configuration.
            vec![essential(7), plain(8), essential(9)]
        } else {
            vec![essential(7), plain(8)]
        },
    ));
    for &id in &gain_tile_ids {
        associations.push((id, vec![essential(10), essential(9)]));
    }
    for &id in &primary_tile_ids {
        associations.push((id, vec![essential(11), essential(2)]));
    }
    let mut ipma = vec![0, 0, 0, 0];
    ipma.extend_from_slice(&(associations.len() as u32).to_be_bytes());
    for (id, assocs) in &associations {
        ipma.extend_from_slice(&make_ipma_entry(*id, assocs, 0));
    }
    let iprp = make_box(b"iprp", &[ipco, make_box(b"ipma", &ipma)].concat());

    // `mdat` layout. A split payload has its halves far apart: the first
    // halves come in item order, the second halves in reverse order.
    let mut located: Vec<(u32, Vec<Vec<u8>>)> = Vec::new();
    for &(id, _, ref payload) in &payloads {
        if spec.fault == Fault::GainTileNotLocated
            && id == *gain_tile_ids.last().expect("gain tiles")
        {
            continue;
        }
        let parts = if spec.split_extents && payload.len() > 1 {
            let (head, tail) = payload.split_at(payload.len() / 2);
            vec![head.to_vec(), tail.to_vec()]
        } else {
            vec![payload.clone()]
        };
        located.push((id, parts));
    }
    // (item, part) in storage order.
    let mut order: Vec<(u32, usize)> = located.iter().map(|&(id, _)| (id, 0)).collect();
    for &(id, ref parts) in located.iter().rev() {
        if parts.len() == 2 {
            order.push((id, 1));
        }
    }

    let make_meta = |iloc: &[u8]| {
        let hdlr = make_box(b"hdlr", &[0u8; 8]);
        let pitm = make_pitm_box(0, PRIMARY);
        let children = [
            hdlr,
            pitm,
            iinf.clone(),
            iref.clone(),
            iprp.clone(),
            iloc.to_vec(),
        ]
        .concat();
        let mut payload = vec![0, 0, 0, 0];
        payload.extend_from_slice(&children);
        make_box(b"meta", &payload)
    };

    // The `iloc` entries and the `mdat` bytes for a payload area at `base`.
    let assemble = |base: u64| -> (Vec<IlocEntry>, Vec<u8>) {
        let mut offset = base;
        let mut entries: Vec<IlocEntry> = Vec::new();
        let mut mdat = Vec::new();
        for &(id, part) in &order {
            let parts = &located
                .iter()
                .find(|(item, _)| *item == id)
                .expect("located")
                .1;
            let bytes = &parts[part];
            let stored = if spec.fault == Fault::ToneMapPayloadEmpty && id == TMAP {
                0
            } else {
                bytes.len()
            };
            match entries.iter_mut().find(|entry| entry.item_id == id) {
                Some(entry) => entry.extents.push((offset, stored as u64)),
                None => entries.push(IlocEntry {
                    item_id: id,
                    construction_method: 0,
                    data_reference_index: 0,
                    extents: vec![(offset, stored as u64)],
                }),
            }
            mdat.extend_from_slice(bytes);
            offset += bytes.len() as u64;
        }
        (entries, mdat)
    };

    let mut ftyp_payload = Vec::new();
    ftyp_payload.extend_from_slice(b"mif1");
    ftyp_payload.extend_from_slice(&[0, 0, 0, 0]);
    ftyp_payload.extend_from_slice(b"mif1heic");
    let ftyp = make_box(b"ftyp", &ftyp_payload);

    // The iloc size does not depend on the offsets, so a placeholder pass
    // gives the position the final pass writes.
    let (placeholder, _) = assemble(0);
    let probe = make_meta(&make_iloc_box(&placeholder));
    let mdat_start = (ftyp.len() + probe.len() + 8) as u64;
    let (entries, mdat_payload) = assemble(mdat_start);
    let meta = make_meta(&make_iloc_box(&entries));
    assert_eq!(
        meta.len(),
        probe.len(),
        "iloc size must not depend on offsets"
    );

    let mut out = ftyp;
    out.extend_from_slice(&meta);
    out.extend_from_slice(&make_box(b"mdat", &mdat_payload));
    out
}

// ---------------------------------------------------------------------------
// Reading the HDR layers back out of a file
// ---------------------------------------------------------------------------

/// The HDR layers of one file, by role and in tile order.
#[derive(Debug, PartialEq, Eq)]
struct Layers {
    /// [primary image or its tiles, gain map tiles, gain map grid, tone map].
    payloads: Vec<Vec<u8>>,
    /// Property bytes in association order, for the same items.
    properties: Vec<Vec<Vec<u8>>>,
}

fn payload_of(data: &[u8], meta: &ParsedMeta, item_id: u32) -> Vec<u8> {
    let entry = meta
        .iloc_entries
        .iter()
        .find(|entry| entry.item_id == item_id)
        .unwrap_or_else(|| panic!("item {item_id} is located"));
    assert_eq!(entry.construction_method, 0, "payload comes from mdat");
    entry
        .extents
        .iter()
        .flat_map(|&(offset, length)| {
            data[offset as usize..(offset + length) as usize]
                .iter()
                .copied()
        })
        .collect()
}

fn properties_of(meta: &ParsedMeta, item_id: u32) -> Vec<Vec<u8>> {
    let entry = meta
        .ipma_entries
        .iter()
        .find(|entry| entry.item_id == item_id)
        .unwrap_or_else(|| panic!("item {item_id} has properties"));
    entry
        .associations
        .iter()
        .map(|&(index, _)| {
            meta.props
                .iter()
                .find(|property| property.index == index)
                .expect("associated property")
                .raw
                .clone()
        })
        .collect()
}

fn targets(meta: &ParsedMeta, from: u32, rtype: &str) -> Vec<u32> {
    meta.refs
        .iter()
        .find(|r| r.from == from && r.rtype == rtype)
        .map(|r| r.to.clone())
        .unwrap_or_default()
}

fn layers(data: &[u8]) -> Layers {
    let meta = xdremux_core::isobmff::parse_source_meta(data).expect("the file parses");
    let tmap = meta
        .items
        .iter()
        .find(|item| item.itype == "tmap")
        .expect("tone map")
        .item_id;
    let structure = validate_gain_map_structure(data).expect("a complete HDR graph");
    let mut primary = targets(&meta, meta.primary_id, "dimg");
    if primary.is_empty() {
        primary.push(meta.primary_id);
    }
    let items: Vec<u32> = primary
        .iter()
        .chain(&structure.tile_item_ids)
        .copied()
        .chain([structure.gain_map_item_id, tmap])
        .collect();
    Layers {
        payloads: items
            .iter()
            .map(|&id| payload_of(data, &meta, id))
            .collect(),
        // Sorted: the order of size, decoder and colour properties carries no
        // meaning, their bytes do.
        properties: items
            .iter()
            .map(|&id| {
                let mut properties = properties_of(&meta, id);
                properties.sort();
                properties
            })
            .collect(),
    }
}

/// The item types the Exif item describes, in reference order.
fn described_by_exif(data: &[u8]) -> Vec<String> {
    let meta = xdremux_core::isobmff::parse_source_meta(data).expect("the file parses");
    let exif = meta
        .items
        .iter()
        .find(|item| item.itype == "Exif")
        .expect("Exif item")
        .item_id;
    targets(&meta, exif, "cdsc")
        .iter()
        .map(|&id| {
            meta.items
                .iter()
                .find(|item| item.item_id == id)
                .expect("described item")
                .itype
                .clone()
        })
        .collect()
}

// ---------------------------------------------------------------------------
// Calling the entry points
// ---------------------------------------------------------------------------

#[derive(Debug)]
struct Report {
    success: bool,
    mode: Option<String>,
    error: Option<String>,
}

fn config(oppo_compat: u8, styles: u8, portrait: u8) -> ConvertConfig {
    ConvertConfig {
        oppo_compat,
        oppo_camera_tail: 0,
        strict_tmap: 0,
        apple_photographic_styles: styles,
        apple_portrait: portrait,
    }
}

fn convert(input: &Path, output: &Path, config: ConvertConfig) -> Report {
    let input = CString::new(input.to_str().expect("UTF-8 path")).expect("path");
    let output = CString::new(output.to_str().expect("UTF-8 path")).expect("path");
    let mut config = config;
    let result: ConversionResult = xdremux_core::xdremux_convert_with_progress(
        input.as_ptr(),
        output.as_ptr(),
        &mut config,
        0,
    );
    let text = |pointer: *mut std::os::raw::c_char| {
        if pointer.is_null() {
            None
        } else {
            Some(
                unsafe { CStr::from_ptr(pointer) }
                    .to_string_lossy()
                    .into_owned(),
            )
        }
    };
    let report = Report {
        success: result.success,
        mode: text(result.mode),
        error: text(result.error_message),
    };
    unsafe { xdremux_core::xdremux_free_result(result) };
    report
}

fn verify(path: &Path) -> bool {
    let path = CString::new(path.to_str().expect("UTF-8 path")).expect("path");
    xdremux_core::xdremux_verify_output(path.as_ptr())
}

fn verify_styles(path: &Path) -> bool {
    let path = CString::new(path.to_str().expect("UTF-8 path")).expect("path");
    xdremux_core::xdremux_verify_styles_output(path.as_ptr())
}

fn plan_for(input: &Path, config_json: &str) -> serde_json::Value {
    xdremux_core::pipeline::plan_output(input.to_str().expect("UTF-8 path"), config_json)
}

/// A private directory that is removed when the test ends.
struct Scratch(PathBuf);

impl Scratch {
    fn new(tag: &str) -> Self {
        let path =
            std::env::temp_dir().join(format!("xdremux-iso-export-{}-{tag}", std::process::id()));
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(&path).expect("scratch directory");
        Self(path)
    }

    fn write(&self, name: &str, bytes: &[u8]) -> PathBuf {
        let path = self.0.join(name);
        std::fs::write(&path, bytes).expect("write file");
        path
    }

    /// The entries in the directory, sorted.
    fn entries(&self) -> Vec<String> {
        let mut names: Vec<String> = std::fs::read_dir(&self.0)
            .expect("read directory")
            .map(|entry| {
                entry
                    .expect("entry")
                    .file_name()
                    .to_string_lossy()
                    .into_owned()
            })
            .collect();
        names.sort();
        names
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn assert_untouched(
    scratch: &Scratch,
    source: &Path,
    source_bytes: &[u8],
    target: &Path,
    previous: &[String],
) {
    assert_eq!(
        std::fs::read(source).expect("read source"),
        source_bytes,
        "the source is never written"
    );
    assert_eq!(
        std::fs::read(target).expect("read target"),
        b"earlier output",
        "an earlier output at the target path is left as it was"
    );
    let mut expected = vec![
        target.file_name().unwrap().to_string_lossy().into_owned(),
        source.file_name().unwrap().to_string_lossy().into_owned(),
    ];
    expected.extend(previous.iter().cloned());
    expected.sort();
    assert_eq!(
        scratch.entries(),
        expected,
        "no half-written entry is left behind"
    );
}

/// A plain HEIC with one coded image: the input of this app's LHDR writer.
fn plain_heic() -> Vec<u8> {
    use xdremux_core::isobmff;
    let mut out = Vec::new();
    let mut ftyp = Vec::new();
    ftyp.extend_from_slice(b"heic");
    isobmff::write_u32be(0, &mut ftyp);
    ftyp.extend_from_slice(b"heic");
    ftyp.extend_from_slice(b"mif1");
    out.extend_from_slice(&isobmff::make_box(b"ftyp", &ftyp));

    let mut ipco = Vec::new();
    ipco.extend_from_slice(&isobmff::make_ispe_box(512, 256));
    let ipco = isobmff::make_box(b"ipco", &ipco);
    let mut ipma = vec![0u8; 4];
    isobmff::write_u32be(1, &mut ipma);
    ipma.extend_from_slice(&isobmff::make_ipma_entry(1, &[(1, true)], 0));
    let iprp = isobmff::make_box(b"iprp", &[ipco, isobmff::make_box(b"ipma", &ipma)].concat());
    let iloc = isobmff::make_iloc_box(&[xdremux_core::isobmff::IlocEntry {
        item_id: 1,
        construction_method: 0,
        data_reference_index: 0,
        extents: vec![(0, 4)],
    }]);
    let mut meta = vec![0u8; 4];
    meta.extend_from_slice(&isobmff::make_box(b"hdlr", &[0u8; 8]));
    meta.extend_from_slice(&isobmff::make_pitm_box(0, 1));
    meta.extend_from_slice(&isobmff::make_iinf_box(
        0,
        &[isobmff::make_infe_box(1, "hvc1", 0)],
    ));
    meta.extend_from_slice(&iloc);
    meta.extend_from_slice(&iprp);
    out.extend_from_slice(&isobmff::make_box(b"meta", &meta));
    out.extend_from_slice(&isobmff::make_box(b"mdat", &[0u8; 4]));
    out
}

/// An HDR HEIC as this app writes it from an OPPO photo, in the OPPO
/// compatibility mode `compat` (`0` off, `2` on).
fn app_output(compat: u8, path: &Path) -> Vec<u8> {
    use xdremux_core::container::OppoCameraTail;
    use xdremux_core::exif::OppoCompat;
    let compat = OppoCompat::from_u8(compat);
    let mut meta = [0.0f32; 36];
    meta[0] = 3.5;
    meta[2] = 144.0;
    meta[5] = -1.0;
    meta[18] = 10.0;
    meta[19] = 6.0;
    meta[29] = 200.0;
    meta[32] = 30000.0;
    xdremux_core::isobmff_write::write_lhdr_iso_output(
        &plain_heic(),
        &[128u8; 256],
        16,
        16,
        &meta,
        3.0,
        compat,
        OppoCameraTail::default_for_compat(compat),
        path.to_str().expect("UTF-8 path"),
    )
    .expect("write an HDR HEIC");
    std::fs::read(path).expect("read output")
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// A source and a target that already holds an earlier output.
fn staged(scratch: &Scratch, spec: Spec, name: &str) -> (PathBuf, Vec<u8>, PathBuf) {
    let bytes = build(spec);
    let source = scratch.write(name, &bytes);
    let target = scratch.0.join("out.heic");
    std::fs::write(&target, b"earlier output").expect("earlier output");
    (source, bytes, target)
}

#[test]
fn plain_export_publishes_the_file_as_it_is() {
    let scratch = Scratch::new("plain");
    for (index, spec) in [
        Spec::default(),
        Spec {
            split_extents: true,
            ..Spec::default()
        },
        Spec {
            primary_tiles: 3,
            gain_grid: (2, 2),
            split_extents: true,
            ..Spec::default()
        },
    ]
    .into_iter()
    .enumerate()
    {
        let (source, bytes, target) = staged(&scratch, spec, &format!("source{index}.heic"));
        let report = convert(&source, &target, config(0, 0, 0));
        assert!(report.success, "{}", report.error.unwrap_or_default());
        assert_eq!(report.mode.as_deref(), Some("iso"));
        assert_eq!(
            std::fs::read(&target).expect("output"),
            bytes,
            "every byte of the source is the output"
        );
        assert!(verify(&target));
        assert_eq!(layers(&bytes), layers(&std::fs::read(&target).unwrap()));
        let mut expected: Vec<String> = (0..=index)
            .map(|earlier| format!("source{earlier}.heic"))
            .collect();
        expected.push("out.heic".to_string());
        expected.sort();
        assert_eq!(
            scratch.entries(),
            expected,
            "the earlier output is replaced and nothing else is left"
        );

        // Exporting the output again changes nothing: no compatibilty
        // reference or other layer accumulates.
        let again = scratch.0.join("again.heic");
        let report = convert(&target, &again, config(0, 0, 0));
        assert!(report.success, "{}", report.error.unwrap_or_default());
        assert_eq!(std::fs::read(&again).unwrap(), bytes);
        let _ = std::fs::remove_file(&again);
    }
}

#[test]
fn bit_depth_channel_layout_and_colour_are_kept() {
    let scratch = Scratch::new("depth");
    for (index, (bits, channels, chroma)) in [
        (8u8, 1u8, 0u8),
        (10, 1, 1),
        (12, 1, 3),
        (8, 3, 1),
        (10, 3, 1),
        (12, 3, 3),
    ]
    .into_iter()
    .enumerate()
    {
        let spec = Spec {
            gain_bits: bits,
            gain_channels: channels,
            gain_chroma: chroma,
            split_extents: true,
            ..Spec::default()
        };
        let (source, bytes, target) = staged(&scratch, spec, &format!("source{index}.heic"));
        let report = convert(&source, &target, config(0, 0, 0));
        assert!(report.success, "{}", report.error.unwrap_or_default());
        let output = std::fs::read(&target).expect("output");
        let structure = validate_gain_map_structure(&output).expect("valid output");
        assert_eq!(
            structure.luma_bit_depth, bits,
            "the gain map keeps its depth"
        );
        assert_eq!(
            structure.channel_count, channels,
            "the gain map keeps its channels"
        );
        assert_eq!(
            structure.chroma_format_idc, chroma,
            "the gain map keeps its carrier"
        );
        assert_eq!(layers(&bytes), layers(&output));
    }
}

#[test]
fn an_unusable_hdr_graph_fails_and_leaves_everything_as_it_was() {
    let scratch = Scratch::new("unusable");
    let mut earlier_sources: Vec<String> = Vec::new();
    for (index, (fault, primary_tiles)) in [
        (Fault::ToneMapReferencesGainOnly, 1),
        (Fault::GainMapListedAsPrimary, 1),
        (Fault::ToneMapPayloadEmpty, 1),
        (Fault::GainTileNotLocated, 1),
        // A tone map whose gain map is the primary image itself, and a
        // primary grid that disagrees with the tiles it lists, used to be
        // published as they were: the first failed only after the target had
        // been replaced, the other two passed as valid outputs.
        (Fault::GainMapIsThePrimaryImage, 3),
        (Fault::PrimaryGridListsItself, 3),
        (Fault::PrimaryGridListsFewerTiles, 3),
    ]
    .into_iter()
    .enumerate()
    {
        let (source, bytes, target) = staged(
            &scratch,
            Spec {
                fault,
                primary_tiles,
                ..Spec::default()
            },
            &format!("source{index}.heic"),
        );
        let plan = plan_for(&source, r#"{"outputMode":"apple"}"#);
        assert_eq!(plan["convertible"], false, "{fault:?}: {plan}");
        assert!(plan["convertError"].is_string(), "{fault:?}: {plan}");
        // The client's own check does not call such a file a valid output,
        // so it is neither skipped as done nor left in place.
        assert!(
            !verify(&source),
            "{fault:?}: the file is not a valid output"
        );

        for (label, styles) in [("plain", 0u8), ("styles", 1u8)] {
            let report = convert(&source, &target, config(0, styles, 0));
            assert!(!report.success, "{fault:?} {label}: {report:?}");
            let error = report.error.unwrap_or_default();
            assert!(
                error.contains("iso-bmff validation"),
                "{fault:?} {label}: {error}"
            );
            assert_untouched(&scratch, &source, &bytes, &target, &earlier_sources);
            // Without an earlier output nothing is created.
            let fresh = scratch.0.join(format!("fresh{index}.heic"));
            let report = convert(&source, &fresh, config(0, styles, 0));
            assert!(!report.success, "{fault:?} {label}: {report:?}");
            assert!(!fresh.exists(), "{fault:?} {label}: no file is left behind");
        }
        earlier_sources.push(source.file_name().unwrap().to_string_lossy().into_owned());
    }
}

#[test]
fn requests_that_would_change_the_content_do_not_publish_a_copy() {
    let scratch = Scratch::new("requests");
    let (source, bytes, target) = staged(&scratch, Spec::default(), "source.heic");

    // OPPO-compatible output needs an OPPO photo to start from.
    let plan = plan_for(&source, r#"{"outputMode":"oppo","oppoCompatibility":"on"}"#);
    assert_eq!(plan["convertible"], false, "{plan}");
    for compat in [1u8, 2, 3, 4, 5, 6] {
        let report = convert(&source, &target, config(compat, 0, 0));
        assert!(!report.success, "compat {compat}: {report:?}");
        assert_untouched(&scratch, &source, &bytes, &target, &[]);
    }

    // Portrait layers would need the picture decoded, which drops HDR.
    let plan = plan_for(&source, r#"{"outputMode":"apple","applePortrait":true}"#);
    assert_eq!(plan["convertible"], false, "{plan}");
    for (styles, portrait) in [(0u8, 1u8), (1, 1)] {
        let report = convert(&source, &target, config(0, styles, portrait));
        assert!(
            !report.success,
            "styles {styles} portrait {portrait}: {report:?}"
        );
        assert_untouched(&scratch, &source, &bytes, &target, &[]);
    }

    // The plan accepts what the entry does.
    let plan = plan_for(&source, r#"{"outputMode":"apple"}"#);
    assert_eq!(plan["convertible"], true, "{plan}");
    assert_eq!(plan["classification"]["hdrKind"], "iso");
    assert_eq!(plan["classification"]["family"], "iso");
}

#[test]
fn a_batch_of_runs_agrees_with_a_single_run() {
    let scratch = Scratch::new("batch");
    let specs = [
        Spec::default(),
        Spec {
            primary_tiles: 2,
            gain_grid: (1, 3),
            ..Spec::default()
        },
        Spec {
            gain_bits: 12,
            gain_channels: 1,
            gain_chroma: 1,
            ..Spec::default()
        },
    ];
    let sources: Vec<(PathBuf, Vec<u8>)> = specs
        .iter()
        .enumerate()
        .map(|(index, spec)| {
            let bytes = build(*spec);
            (scratch.write(&format!("source{index}.heic"), &bytes), bytes)
        })
        .collect();
    for config_json in [
        r#"{"outputMode":"apple"}"#,
        r#"{"outputMode":"oppo","oppoCompatibility":"off"}"#,
    ] {
        for (index, (source, bytes)) in sources.iter().enumerate() {
            let plan = plan_for(source, config_json);
            assert_eq!(plan["convertible"], true, "{plan}");
            let output = scratch.0.join(format!("batch{index}.heic"));
            let report = xdremux_core::pipeline::run_pipeline(
                source.to_str().unwrap(),
                output.to_str().unwrap(),
                config_json,
                0,
            );
            assert_eq!(report["success"], true, "{report}");
            assert_eq!(report["mode"], "iso");
            assert_eq!(report["verified"], serde_json::json!(["iso"]));
            assert_eq!(std::fs::read(&output).unwrap(), *bytes);

            let single = scratch.0.join(format!("single{index}.heic"));
            let report = convert(source, &single, config(0, 0, 0));
            assert!(report.success);
            assert_eq!(
                std::fs::read(&single).unwrap(),
                std::fs::read(&output).unwrap()
            );
            let _ = std::fs::remove_file(&single);
            let _ = std::fs::remove_file(&output);
        }
    }
}

/// Files this app has written are standard ISO HDR HEICs themselves: the
/// client recognises them as converted outputs, so the default request,
/// which changes nothing, must export them again instead of failing or
/// rebuilding them. This holds for the clean output, whose gain map is a
/// monochrome stream declared RGB in `pixi`.
#[test]
fn outputs_of_this_app_are_exported_again_as_they_are() {
    let scratch = Scratch::new("own-outputs");
    for (label, compat) in [("apple", 0u8), ("oppo", 2u8)] {
        let output = scratch.0.join(format!("{label}.heic"));
        let bytes = app_output(compat, &output);
        assert!(verify(&output), "{label}: the client's own check");
        let plan = plan_for(&output, r#"{"outputMode":"apple"}"#);
        assert_eq!(plan["convertible"], true, "{label}: {plan}");
        assert_eq!(plan["classification"]["hdrKind"], "iso", "{label}");
        let target = scratch.0.join(format!("{label}-again.heic"));
        let report = convert(&output, &target, config(0, 0, 0));
        assert!(
            report.success,
            "{label}: {}",
            report.error.unwrap_or_default()
        );
        assert_eq!(report.mode.as_deref(), Some("iso"), "{label}");
        assert_eq!(
            std::fs::read(&target).expect("export"),
            bytes,
            "{label}: exported byte for byte"
        );
    }
}

#[test]
fn files_without_a_tone_map_keep_their_earlier_behaviour() {
    let scratch = Scratch::new("sdr");
    // The same container with the tone map and gain map removed: a plain SDR
    // HEIC has nothing to convert, as before.
    let mut bytes = build(Spec::default());
    let tmap_type = bytes
        .windows(4)
        .position(|window| window == b"tmap")
        .expect("tone map item");
    bytes[tmap_type..tmap_type + 4].copy_from_slice(b"hvc2");
    let source = scratch.write("sdr.heic", &bytes);
    let plan = plan_for(&source, r#"{"outputMode":"apple"}"#);
    assert_eq!(plan["convertible"], false, "{plan}");
    assert!(plan["classification"]["hdrKind"].is_null(), "{plan}");
}

/// Small pictures carry their gain map as one coded image instead of a grid
/// of tiles. That layout is a complete ISO HDR HEIC as well: nothing in it
/// is rebuilt, and the strict report reads it as a one-tile gain map.
#[test]
fn a_gain_map_coded_as_one_image_is_exported_as_it_is() {
    let scratch = Scratch::new("coded-gain");
    for (index, spec) in [
        Spec {
            gain_coded: true,
            ..Spec::default()
        },
        Spec {
            primary_tiles: 2,
            gain_coded: true,
            gain_bits: 10,
            gain_channels: 3,
            gain_chroma: 1,
            ..Spec::default()
        },
    ]
    .into_iter()
    .enumerate()
    {
        let (source, bytes, target) = staged(&scratch, spec, &format!("source{index}.heic"));
        let structure = validate_gain_map_structure(&bytes).expect("a coded gain map");
        assert_eq!(structure.gain_map_item_id, GAIN);
        assert_eq!(structure.tile_item_ids, vec![GAIN]);
        assert_eq!((structure.rows, structure.columns), (1, 1));

        let plan = plan_for(&source, r#"{"outputMode":"apple"}"#);
        assert_eq!(plan["convertible"], true, "{plan}");
        let report = convert(&source, &target, config(0, 0, 0));
        assert!(report.success, "{}", report.error.unwrap_or_default());
        assert_eq!(std::fs::read(&target).expect("output"), bytes);
        assert!(verify(&target));
        assert_eq!(layers(&bytes), layers(&std::fs::read(&target).unwrap()));
    }
}
