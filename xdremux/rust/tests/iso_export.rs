//! Standard ISO 21496-1 HDR HEICs through the public entry points (plan
//! 0.4.9 §2; acceptance B, D and E).
//!
//! The files are built here, not by the writer under test, so the conversion
//! has to cope with a container it did not produce: payloads spread over
//! several extents, a gridded primary image, 8/10/12-bit and one/three-channel
//! gain maps, and tone-map references that do not form a usable graph.

use std::ffi::{CStr, CString};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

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

#[test]
fn details_distinguish_sdr_from_iso_with_missing_or_readable_parameters() {
    use xdremux_core::photo_details::inspect_photo_details_from_bytes as inspect;
    let sdr = inspect(&plain_heic());
    assert!(sdr.hdr_kind.is_none() && sdr.hdr_parse_error.is_none());
    let opaque = inspect(&build(Spec::default()));
    assert_eq!(opaque.hdr_kind.as_deref(), Some("iso"));
    assert!(opaque.hdr_parse_error.is_some());
    assert!(opaque.edr_scale.is_none() && opaque.gain_map_max.is_none());

    let scratch = Scratch::new("details");
    let hdr = inspect(&app_output(0, &scratch.0.join("details.heic")));
    assert_eq!(hdr.hdr_kind.as_deref(), Some("iso"));
    assert!((hdr.edr_scale.unwrap() - 3.0).abs() < 1e-4);
    assert!((hdr.gain_map_max.unwrap() - 3f64.log2()).abs() < 1e-4);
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

/// A genuinely decodable ISO HDR HEIC (real HEVC primary and neutral-chroma
/// gain tiles, real 62-byte tmap), built through the public writers.
/// Styles addition now decodes the primary and the gain map for the
/// linear thumbnail (plan 0.5.0-C), so the positive Styles tests need
/// real streams; the synthetic `Spec` containers remain for the
/// structural ones (export-as-is, graph refusal), which never decode.
/// Minimal little-endian TIFF with DateTime + DateTimeOriginal (mirrors the
/// crate-internal `sdr_source::minimal_exif_tiff`, unavailable here).
fn minimal_exif_tiff() -> Vec<u8> {
    let dt = b"2020:01:01 00:00:00\0";
    let ifd0 = 8usize;
    let exif_ifd = ifd0 + 2 + 2 * 12 + 4;
    let date_off = exif_ifd + 2 + 12 + 4;
    let original_off = date_off + 20;
    let mut out = Vec::with_capacity(original_off + 20);
    out.extend_from_slice(b"II");
    out.extend_from_slice(&42u16.to_le_bytes());
    out.extend_from_slice(&(ifd0 as u32).to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&0x0132u16.to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&20u32.to_le_bytes());
    out.extend_from_slice(&(date_off as u32).to_le_bytes());
    out.extend_from_slice(&0x8769u16.to_le_bytes());
    out.extend_from_slice(&4u16.to_le_bytes());
    out.extend_from_slice(&1u32.to_le_bytes());
    out.extend_from_slice(&(exif_ifd as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&0x9003u16.to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&20u32.to_le_bytes());
    out.extend_from_slice(&(original_off as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(dt);
    out.extend_from_slice(dt);
    out
}

/// Primary tiles + gain tiles + tmap payloads of a file, for "HDR layers
/// untouched" comparisons on real writer output.
fn hdr_payloads(data: &[u8]) -> Vec<Vec<u8>> {
    let meta = xdremux_core::isobmff::parse_source_meta(data).expect("parses");
    let tmap = meta
        .items
        .iter()
        .find(|item| item.itype == "tmap")
        .expect("tone map")
        .item_id;
    let pair = targets(&meta, tmap, "dimg");
    assert_eq!(pair.len(), 2, "tmap dimg pair");
    let gain = pair[1];
    let targets = |from: u32| {
        meta.refs
            .iter()
            .filter(|r| r.rtype == "dimg" && r.from == from)
            .flat_map(|r| r.to.iter().copied())
            .collect::<Vec<u32>>()
    };
    let mut items = targets(meta.primary_id);
    if items.is_empty() {
        items.push(meta.primary_id);
    }
    items.extend(targets(gain));
    items.push(gain);
    items.push(tmap);
    // Local multi-extent payload reader (the `payload_of` helper asserts
    // mdat construction, but real writer output stores the tmap in idat).
    let idat_start = xdremux_core::isobmff::find_idat_box(data)
        .map(|b| b.data_start as u64)
        .unwrap_or(0);
    items
        .iter()
        .map(|&id| {
            let entry = meta
                .iloc_entries
                .iter()
                .find(|e| e.item_id == id)
                .expect("iloc entry");
            let base = if entry.construction_method == 1 {
                idat_start
            } else {
                0
            };
            let mut payload = Vec::new();
            for &(off, len) in &entry.extents {
                let start = (base + off) as usize;
                payload.extend_from_slice(&data[start..start + len as usize]);
            }
            payload
        })
        .collect()
}

fn real_staged(scratch: &Scratch, name: &str) -> (PathBuf, Vec<u8>, PathBuf) {
    use xdremux_core::{container, exif, isobmff_write, uhdr_jpeg};
    let (w, h) = (128u32, 96u32);
    let mut rgb = vec![0u8; (w * h * 3) as usize];
    for y in 0..h {
        for x in 0..w {
            let at = ((y * w + x) * 3) as usize;
            rgb[at] = (x * 255 / w) as u8;
            rgb[at + 1] = (y * 255 / h) as u8;
            rgb[at + 2] = ((x + y) * 255 / (w + h)) as u8;
        }
    }
    let source_container = uhdr_jpeg::synthesize_source_container_from_rgb(
        &rgb,
        w,
        h,
        Some(minimal_exif_tiff()),
        true,
    )
    .expect("synthesize source container");
    let mut meta_floats = vec![0.0f32; 36];
    meta_floats[0] = 3.0;
    meta_floats[33] = 4.0; // precomputed EDR bypass
    let mask: Vec<u8> = (0..64 * 48).map(|i| (i % 256) as u8).collect();
    let source = scratch.0.join(name);
    isobmff_write::write_lhdr_iso_output(
        &source_container,
        &mask,
        64,
        48,
        &meta_floats,
        4.0,
        exif::OppoCompat::Off,
        container::OppoCameraTail::default_for_compat(exif::OppoCompat::Off),
        source.to_str().expect("UTF-8 path"),
    )
    .expect("write real ISO HDR HEIC");
    let bytes = std::fs::read(&source).expect("read real ISO");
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
fn styles_are_added_around_untouched_hdr_layers() {
    let scratch = Scratch::new("styles");
    // Real decodable fixture (see `real_staged`): the former synthetic
    // 10-bit/RGB-gain spec cannot be decoded by any HEVC decoder in this
    // build, and Styles addition now refuses such inputs at the gain
    // stage instead of publishing an SDR thumbnail over them.
    let (source, bytes, target) = real_staged(&scratch, "source.heic");
    let before = hdr_payloads(&bytes);

    // Styles 2.
    let report = convert(&source, &target, config(0, 1, 0));
    assert!(report.success, "{}", report.error.unwrap_or_default());
    assert_eq!(report.mode.as_deref(), Some("iso"));
    let styled = std::fs::read(&target).expect("styled output");
    assert!(verify(&target));
    assert!(verify_styles(&target));
    assert_eq!(
        hdr_payloads(&styled),
        before,
        "HDR layers survive the styles"
    );
    assert_eq!(
        described_by_exif(&styled),
        described_by_exif(&bytes),
        "the Exif item still describes the primary image and the tone map"
    );
    let structure =
        validate_gain_map_structure(&styled).expect("Styles preserves valid LHDR coding");
    assert_eq!(structure.luma_bit_depth, 8);

    // Styles 2 to 3 keeps them too.
    let upgraded = scratch.0.join("styles3.heic");
    let report = convert(&target, &upgraded, config(0, 2, 0));
    assert!(report.success, "{}", report.error.unwrap_or_default());
    let upgraded_bytes = std::fs::read(&upgraded).expect("styles 3 output");
    assert_eq!(hdr_payloads(&upgraded_bytes), before);
    assert!(verify(&upgraded));

    // A plain export of a file that already carries styles keeps them.
    let copied = scratch.0.join("copied.heic");
    let report = convert(&target, &copied, config(0, 0, 0));
    assert!(report.success);
    assert_eq!(std::fs::read(&copied).unwrap(), styled);

    // Asking for styles again is still refused.
    let refused = convert(&target, &scratch.0.join("twice.heic"), config(0, 1, 0));
    assert!(!refused.success);
    assert!(!scratch.0.join("twice.heic").exists());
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
        // A front-end shows this as a damaged file, not as a refused request.
        assert_eq!(plan["refusalKind"], "unusable", "{fault:?}: {plan}");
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

    // Synthetic Spec::default() carries a fake 12-byte tmap payload that cannot
    // be decoded for OPPO-compatible remux, so both the plan and the run refuse
    // it cleanly without touching the target.
    let plan = plan_for(&source, r#"{"outputMode":"oppo","oppoCompatibility":"on"}"#);
    assert_eq!(plan["convertible"], false, "{plan}");
    assert_eq!(plan["refusalKind"], "request", "{plan}");
    for compat in [1u8, 2, 3, 4, 5, 6] {
        let report = convert(&source, &target, config(compat, 0, 0));
        assert!(!report.success, "compat {compat}: {report:?}");
        assert_untouched(&scratch, &source, &bytes, &target, &[]);
    }

    // Portrait layers would need the picture decoded, which drops HDR.
    let plan = plan_for(&source, r#"{"outputMode":"apple","applePortrait":true}"#);
    assert_eq!(plan["convertible"], false, "{plan}");
    assert_eq!(plan["refusalKind"], "request", "{plan}");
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
    assert!(plan["refusalKind"].is_null(), "{plan}");
    assert_eq!(plan["classification"]["hdrKind"], "iso");
    assert_eq!(plan["classification"]["family"], "iso");
}

#[test]
fn a_batch_of_runs_agrees_with_a_single_run() {
    let scratch = Scratch::new("batch");
    let specs = [
        Spec::default(),
        Spec {
            gain_channels: 3,
            gain_chroma: 1,
            ..Spec::default()
        },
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
        // Sampling applies only to newly encoded gain maps.
        r#"{"outputMode":"apple","gainMap444":true}"#,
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
/// rebuilding them. The preference for newly encoded 4:4:4 maps must
/// also leave an existing 4:2:0 gain map unchanged.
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
        let mut request = config(0, 0, 0);
        request.strict_tmap = 0x80; // prefer 4:4:4 for newly encoded maps
        let report = convert(&output, &target, request);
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

        // Styles on this synthetic container refuse at the gain stage, in
        // the plan as in the run: its 12-byte tmap payload is not a real
        // ISO 21496 payload and its tiles are not decodable streams, so no
        // HDR thumbnail can be reconstructed from it (plan 0.5.0-C2). The
        // decodable-fixture Styles flow is covered by
        // `styles_are_added_around_untouched_hdr_layers`.
        let plan = plan_for(
            &source,
            r#"{"outputMode":"apple","applePhotographicStyles":true}"#,
        );
        assert_eq!(plan["convertible"], false, "{plan}");
        let reason = plan["convertError"].as_str().expect("a reason").to_string();
        assert!(reason.contains("gain decode"), "{plan}");
        let styled = scratch.0.join(format!("styled{index}.heic"));
        let report = convert(&source, &styled, config(0, 1, 0));
        assert!(!report.success, "{report:?}");
        assert!(
            report.error.as_deref().is_some_and(|e| e.contains(&reason)),
            "run refuses with the plan's reason: {report:?} vs {reason}"
        );
        assert!(!styled.exists(), "nothing is written for a refused request");
    }
}

/// The plan says of a Styles request exactly what a run does with it, so a
/// file that already carries Styles is not queued for a request that would
/// be refused, and Styles 2 to 3 stays possible.
#[test]
fn the_plan_and_the_run_agree_on_every_styles_request() {
    const STYLES: &str = r#"{"outputMode":"apple","applePhotographicStyles":true}"#;
    const STYLES_3: &str = r#"{"outputMode":"apple","applePhotographicStyles3":true}"#;
    const PLAIN: &str = r#"{"outputMode":"apple"}"#;
    let scratch = Scratch::new("plan-run");
    // Real decodable fixture: Styles requests now decode the gain map, so
    // the synthetic Spec container would (correctly) refuse at both the
    // plan probe and the run — see `real_staged`.
    let (source, bytes, target) = real_staged(&scratch, "source.heic");

    // A file without Styles is given them.
    let plan = plan_for(&source, STYLES);
    assert_eq!(plan["convertible"], true, "{plan}");
    let report = convert(&source, &target, config(0, 1, 0));
    assert!(report.success, "{}", report.error.unwrap_or_default());
    let styled = std::fs::read(&target).expect("styled output");
    assert_ne!(styled, bytes, "Styles were added");

    // Asking for Styles 2 again is refused, by the plan as by the run, and
    // the run leaves the target as it was.
    let plan = plan_for(&target, STYLES);
    assert_eq!(plan["convertible"], false, "{plan}");
    assert_eq!(plan["requestSatisfied"], true, "{plan}");
    assert!(
        plan["convertError"]
            .as_str()
            .is_some_and(|error| error.contains("already carries Photographic Styles")),
        "{plan}"
    );
    let again = scratch.0.join("again.heic");
    let report = convert(&target, &again, config(0, 1, 0));
    assert!(!report.success, "{report:?}");
    assert!(!again.exists(), "nothing is written for a refused request");
    assert_eq!(std::fs::read(&target).unwrap(), styled);

    // Styles 3 on a file that carries Styles 2 is still an open request.
    let plan = plan_for(&target, STYLES_3);
    assert_eq!(plan["convertible"], true, "{plan}");
    assert_eq!(plan["requestSatisfied"], false, "{plan}");
    let upgraded = scratch.0.join("upgraded.heic");
    let report = xdremux_core::pipeline::run_pipeline(
        target.to_str().unwrap(),
        upgraded.to_str().unwrap(),
        STYLES_3,
        0,
    );
    assert_eq!(report["success"], true, "{report}");
    let upgraded_bytes = std::fs::read(&upgraded).expect("Styles 3 output");
    assert_eq!(hdr_payloads(&upgraded_bytes), hdr_payloads(&styled));

    // With Styles 3 in the file no Styles request changes it, in the plan
    // as in a run. The finished product still satisfies the request.
    for config_json in [STYLES, STYLES_3] {
        let plan = plan_for(&upgraded, config_json);
        assert_eq!(plan["convertible"], false, "{config_json}: {plan}");
        assert_eq!(plan["requestSatisfied"], true, "{config_json}: {plan}");
        assert!(
            plan["convertError"]
                .as_str()
                .is_some_and(|error| error.contains("already carries Photographic Styles")),
            "{config_json}: {plan}"
        );
    }
    for styles_mode in [1u8, 2u8] {
        let refused = scratch.0.join(format!("refused{styles_mode}.heic"));
        let report = convert(&upgraded, &refused, config(0, styles_mode, 0));
        assert!(!report.success, "{report:?}");
        assert!(!refused.exists());
    }

    // A plain export keeps the Styles the file carries.
    let plan = plan_for(&upgraded, PLAIN);
    assert_eq!(plan["convertible"], true, "{plan}");
    let copied = scratch.0.join("copied.heic");
    let report = convert(&upgraded, &copied, config(0, 0, 0));
    assert!(report.success, "{report:?}");
    assert_eq!(std::fs::read(&copied).unwrap(), upgraded_bytes);
}

#[test]
fn iso_hdr_converts_to_oppo_compat_with_lossless_primary_and_markers() {
    const OPPO: &str = r#"{"outputMode":"oppo","oppoCompatibility":"on"}"#;
    let scratch = Scratch::new("iso-to-oppo");
    let (source, source_bytes, target) = real_staged(&scratch, "source.heic");

    assert!(
        !xdremux_core::isobmff_write::iso_heic_is_oppo_ready(&source_bytes),
        "Apple-mode ISO HDR source has a compact tmap and no OPPO Exif flag"
    );

    let plan = plan_for(&source, OPPO);
    assert_eq!(plan["convertible"], true, "{plan}");
    assert!(plan["refusalKind"].is_null(), "{plan}");
    assert_eq!(plan["classification"]["hdrKind"], "iso");
    assert_eq!(plan["classification"]["family"], "iso");

    let report = run_pipeline(&source, &target, OPPO);
    assert_eq!(report["success"], true, "{report}");
    assert_eq!(report["mode"], "iso", "{report}");
    assert_eq!(report["family"], "iso", "{report}");
    assert!(verify(&target), "output passes xdremux_verify_output");

    let out_bytes = std::fs::read(&target).expect("read OPPO output");
    assert!(
        xdremux_core::isobmff_write::iso_heic_is_oppo_ready(&out_bytes),
        "output carries 4:2:0 3ch gain map + 142B 3ch tmap + Exif oplus_536870912"
    );
    let structure =
        xdremux_core::iso_validate::validate_gain_map_structure(&out_bytes).expect("valid graph");
    let parsed = xdremux_core::isobmff::parse_source_meta(&out_bytes).unwrap();
    for id in std::iter::once(&structure.gain_map_item_id).chain(&structure.tile_item_ids) {
        let props = properties_of(&parsed, *id);
        let colr = props.iter().find(|p| &p[4..8] == b"colr").unwrap();
        assert_eq!(&colr[16..19], &[0, 1, 0x80], "BT.709 full range");
    }
    assert_eq!(structure.chroma_format_idc, 1);
    assert!(
        !out_bytes.windows(4).any(|w| w == b"QTI "),
        "ISO->OPPO remux must not fabricate an OPPO private QTI camera tail"
    );

    // Primary image HEVC tile payloads must remain byte-for-byte lossless.
    let primary_tile_payloads = |data: &[u8]| -> Vec<Vec<u8>> {
        let meta = xdremux_core::isobmff::parse_source_meta(data).expect("parse meta");
        let mut tiles = targets(&meta, meta.primary_id, "dimg");
        if tiles.is_empty() {
            tiles.push(meta.primary_id);
        }
        tiles
            .into_iter()
            .map(|id| {
                let entry = meta
                    .iloc_entries
                    .iter()
                    .find(|e| e.item_id == id)
                    .expect("primary tile iloc");
                assert_eq!(entry.construction_method, 0);
                let mut payload = Vec::new();
                for &(off, len) in &entry.extents {
                    let s = off as usize;
                    payload.extend_from_slice(&data[s..s + len as usize]);
                }
                payload
            })
            .collect()
    };
    assert_eq!(
        primary_tile_payloads(&out_bytes),
        primary_tile_payloads(&source_bytes),
        "primary HEVC tiles must be passed through losslessly"
    );
}

// ---------------------------------------------------------------------------
// Real files
// ---------------------------------------------------------------------------

/// `xdremux_verify_styles3_output` through the public entry.
fn verify_styles3(path: &Path) -> bool {
    let path = CString::new(path.to_str().expect("UTF-8 path")).expect("path");
    xdremux_core::xdremux_verify_styles3_output(path.as_ptr())
}

/// Run the pipeline that the plan belongs to, as a queue does.
fn run_pipeline(source: &Path, target: &Path, config_json: &str) -> serde_json::Value {
    xdremux_core::pipeline::run_pipeline(
        source.to_str().expect("UTF-8 path"),
        target.to_str().expect("UTF-8 path"),
        config_json,
        0,
    )
}

const JPEG_REQUEST: &str = r#"{"outputContainer":"jpeg","jpegQuality":90}"#;

fn sdr_grid() -> Vec<u8> {
    xdremux_core::uhdr_jpeg::synthesize_source_container_from_rgb(
        &vec![128; 128 * 96 * 3],
        128,
        96,
        Some(minimal_exif_tiff()),
        true,
    )
    .unwrap()
}

#[test]
fn oppo_remux_keeps_wide_gain_ids_addressable() {
    use xdremux_core::{container::OppoCameraTail, exif::OppoCompat, isobmff::*, isobmff_write};
    let scratch = Scratch::new("wide-gain");
    let mut source = sdr_grid();
    // Occupy the last narrow ID with the source Exif. The first new tile
    // then needs a wide ID even though the property indices are still small.
    let mut meta = parse_source_meta(&source).unwrap();
    let exif = meta.items.iter_mut().find(|i| i.itype == "Exif").unwrap();
    let last = u32::from(u16::MAX);
    meta.iloc_entries
        .iter_mut()
        .find(|i| i.item_id == exif.item_id)
        .unwrap()
        .item_id = last;
    meta.refs
        .iter_mut()
        .find(|r| r.from == exif.item_id)
        .unwrap()
        .from = last;
    exif.raw_infe = make_infe_box(last, "Exif", exif.flags);
    let infes = meta
        .items
        .into_iter()
        .map(|i| i.raw_infe)
        .collect::<Vec<_>>();
    let parent = parse_boxes(&source, 0, source.len())
        .into_iter()
        .find(|b| &b.btype == b"meta")
        .unwrap();
    for b in parse_boxes(&source, parent.data_start + 4, parent.data_end) {
        let bytes = match &b.btype {
            b"iinf" => make_iinf_box(0, &infes),
            b"iloc" => make_iloc_box(&meta.iloc_entries),
            b"iref" => make_iref_full_box(0, &meta.refs),
            _ => continue,
        };
        source[b.box_start..b.data_end].copy_from_slice(&bytes);
    }
    let path = scratch.0.join("wide.heic");
    let mut params = vec![0.0f32; 36];
    params[0] = 3.0;
    params[33] = 4.0;
    isobmff_write::write_lhdr_iso_output(
        &source,
        &[100; 64 * 48],
        64,
        48,
        &params,
        4.0,
        OppoCompat::Off,
        OppoCameraTail::default_for_compat(OppoCompat::Off),
        path.to_str().unwrap(),
    )
    .unwrap();
    let apple = std::fs::read(path).unwrap();
    assert!(
        validate_gain_map_structure(&apple)
            .unwrap()
            .gain_map_item_id
            > last
    );
    let oppo = convert_iso_oppo(&apple, OppoCompat::On);
    let graph = validate_gain_map_structure(&oppo).unwrap();
    assert!(graph.gain_map_item_id > last);
    assert!(isobmff_write::iso_heic_is_oppo_ready(&oppo));
    let parsed = parse_source_meta(&oppo).unwrap();
    assert_eq!(parsed.ipma_flags, 1 << 24);
    for id in graph.tile_item_ids {
        assert!(id > last);
        assert!(!any_payload(&oppo, &parsed, id).is_empty());
    }
}

#[test]
fn same_gain_parameters_do_not_flatten_rgb_gain_pixels() {
    use xdremux_core::{
        container::OppoCameraTail, exif::OppoCompat, isobmff, isobmff_write, jpeg_export,
        linear_thumbnail, uhdr_jpeg,
    };
    let scratch = Scratch::new("shared-rgb");
    let source = sdr_grid();
    let gain = jpeg_export::encode_jpeg(64, 48, 3, &[210, 96, 32].repeat(64 * 48)).unwrap();
    let mut params = uhdr_jpeg::neutral_meta_floats();
    params[4..7].fill(4.0);
    params[17..19].fill(4.0);
    let assert_rgb = |v: &[u8]| {
        for (actual, expected) in v.iter().take(3).zip([210, 96, 32]) {
            assert!(actual.abs_diff(expected) < 12, "RGB {:?}", &v[..3]);
        }
    };

    for (label, max_blue, count) in [("shared", 4.0, 1), ("separate", 2.0, 3)] {
        params[6] = max_blue;
        let path = scratch.0.join(format!("{label}.heic"));
        isobmff_write::write_uhdr_iso_output(
            &source,
            &gain,
            &params,
            OppoCompat::Off,
            OppoCameraTail::default_for_compat(OppoCompat::Off),
            path.to_str().unwrap(),
        )
        .unwrap();
        let bytes = std::fs::read(&path).unwrap();
        let graph = validate_gain_map_structure(&bytes).unwrap();
        assert_eq!((graph.channel_count, graph.chroma_format_idc), (3, 1));
        let meta = isobmff::parse_source_meta(&bytes).unwrap();
        for id in [graph.gain_map_item_id, graph.tile_item_ids[0]] {
            assert!(properties_of(&meta, id)
                .iter()
                .any(|p| p == isobmff::COLR_UNSPECIFIED_BT709_BOX));
        }
        let tmap = any_payload(&bytes, &meta, graph.tmap_item_id);
        assert_eq!(tmap.len(), if count == 1 { 62 } else { 142 });
        linear_thumbnail::iso_gain_map_probe(&bytes, &meta).unwrap();
        let plane = linear_thumbnail::decode_iso_gain_map(&bytes, &meta).unwrap();
        assert_eq!(plane.channels, 3);
        assert_rgb(
            &plane.samples[..3]
                .iter()
                .map(|x| *x as u8)
                .collect::<Vec<_>>(),
        );
        assert_eq!(plane.params[0].max_log2, 2.0);
        assert_eq!(plane.params[2].max_log2, max_blue.log2());

        let exported = jpeg_export::export_static_hdr_jpeg_from_heif(&bytes).unwrap();
        assert_eq!(exported.iso_metadata.channel_count, count);
        let index = jpeg_export::index_dual_layer_jpeg(&exported.bytes).unwrap();
        assert_eq!(index.gain_map.frame.component_count(), 3);
        let (samples, _, _) =
            xdremux_core::jpeg_decode::decode_jpeg_to_rgb(&exported.bytes[index.gain_map.range])
                .unwrap();
        assert_rgb(&samples);

        let oppo = scratch.0.join(format!("{label}-oppo.heic"));
        let report = run_pipeline(
            &path,
            &oppo,
            r#"{"outputMode":"oppo","oppoCompatibility":"on"}"#,
        );
        assert_eq!(report["success"], true, "{report}");
        let oppo = std::fs::read(oppo).unwrap();
        let (samples, channels, _, _) =
            jpeg_export::decode_iso_gain_reference_for_test(&oppo, 3).unwrap();
        assert_eq!(channels, 3);
        assert_rgb(&samples);
    }
    let (_, lhdr, _) = real_staged(&scratch, "mono.heic");
    let (_, channels, _, _) = jpeg_export::decode_iso_gain_reference_for_test(&lhdr, 1).unwrap();
    assert_eq!(channels, 1, "neutral chroma carries only a luma gain");
}

#[test]
fn styles_admission_keeps_plain_heic_usable_without_enabling_hdr_jpeg() {
    let scratch = Scratch::new("sdr-styles");
    let bytes = sdr_grid();
    let source = scratch.write("plain.heic", &bytes);
    let options = &plan_for(&source, r#"{"includeAdmissionOptions":true}"#)["admissionOptions"];
    assert!(
        options["apple"].is_string() && options["jpeg"].is_string(),
        "{options}"
    );
    assert!(
        options["styles2"].is_null() && options["styles3"].is_null(),
        "{options}"
    );
    let request = r#"{"outputMode":"apple","applePhotographicStyles":true}"#;
    assert_eq!(plan_for(&source, request)["convertible"], true);
    let run = run_pipeline(&source, &scratch.0.join("styled.heic"), request);
    assert_eq!(run["success"], true, "{run}");
    // A grid's chroma layout is declared on its coded tiles, not the grid.
    let mut coded = bytes;
    let position = coded.windows(4).position(|w| w == b"hvcC").unwrap() + 4 + 16;
    for (chroma, name) in [(2, "4:2:2"), (3, "4:4:4")] {
        coded[position] = (coded[position] & !3) | chroma;
        let input = scratch.write("extended.heic", &coded);
        let plan = plan_for(&input, request);
        let options = &plan_for(&input, r#"{"includeAdmissionOptions":true}"#)["admissionOptions"];
        assert_eq!(
            plan["convertible"],
            chroma == 3 || cfg!(feature = "libheif-decoder"),
            "{plan}"
        );
        if chroma == 2 && !cfg!(feature = "libheif-decoder") {
            assert!(plan["convertError"].as_str().unwrap().contains(name));
            assert_eq!(options["styles2"], plan["convertError"]);
            assert_eq!(options["styles3"], plan["convertError"]);
        }
    }
    let invalid = scratch.write("not-an-image.heic", b"not an image");
    assert_eq!(plan_for(&invalid, request)["convertible"], false);
}

fn check_sdr_grid_styles(tag: &str, bytes: &[u8]) {
    let scratch = Scratch::new(tag);
    let input = scratch.write("source.heic", bytes);
    let request =
        r#"{"outputMode":"apple","applePhotographicStyles":true,"includeAdmissionOptions":true}"#;
    let plan = plan_for(&input, request);
    let run = run_pipeline(&input, &scratch.0.join("styled.heic"), request);
    assert_eq!(run["success"], true, "{run}");
    assert_eq!(plan["convertible"], true, "{plan}");
    for key in ["styles2", "styles3"] {
        assert!(plan["admissionOptions"][key].is_null(), "{plan}");
    }
}

#[test]
fn styles_admission_accepts_grid_extent_through_end_of_idat() {
    let mut bytes = sdr_grid();
    let iloc = iloc_box(&bytes);
    let mut entries = xdremux_core::isobmff::parse_iloc(&bytes, &iloc).unwrap();
    assert_eq!(entries[0].construction_method, 1);
    entries[0].extents[0].1 = 0;
    bytes[iloc.box_start..iloc.data_end].copy_from_slice(&make_iloc_box(&entries));
    check_sdr_grid_styles("grid-open-extent", &bytes);
}

#[test]
fn styles_admission_accepts_tile_properties_in_a_second_ipma() {
    use xdremux_core::isobmff::{parse_boxes, parse_source_meta};
    let mut bytes = sdr_grid();
    let mut parsed = parse_source_meta(&bytes).unwrap();
    let top = parse_boxes(&bytes, 0, bytes.len());
    let meta = top.iter().find(|b| &b.btype == b"meta").unwrap();
    let children = parse_boxes(&bytes, meta.data_start + 4, meta.data_end);
    let iprp = children.iter().find(|b| &b.btype == b"iprp").unwrap();
    let props = parse_boxes(&bytes, iprp.data_start, iprp.data_end);
    let ipma = props.iter().find(|b| &b.btype == b"ipma").unwrap();

    // Grid in v0 with 15-bit indices, coded tile in v1 with 7-bit indices.
    let mut split = Vec::new();
    for (i, entry) in parsed.ipma_entries.iter().enumerate() {
        let header = [1u32, 0x0100_0000][i];
        let mut body = header.to_be_bytes().to_vec();
        body.extend_from_slice(&1u32.to_be_bytes());
        body.extend(make_ipma_entry(entry.item_id, &entry.associations, header));
        split.extend(make_box(b"ipma", &body));
    }
    let delta = split.len() - ipma.size;
    bytes.splice(ipma.box_start..ipma.data_end, split);
    for parent in [meta, iprp] {
        write_be_u32(&mut bytes, parent.box_start, (parent.size + delta) as u32);
    }
    for entry in &mut parsed.iloc_entries {
        if entry.construction_method == 0 {
            entry.extents[0].0 += delta as u64;
        }
    }
    let iloc = iloc_box(&bytes);
    bytes[iloc.box_start..iloc.data_end].copy_from_slice(&make_iloc_box(&parsed.iloc_entries));
    let split = parse_source_meta(&bytes).unwrap();
    assert_eq!(split.ipma_flags, 0x0100_0001);
    assert_eq!(split.ipma_entries, parsed.ipma_entries);
    check_sdr_grid_styles("grid-split-ipma", &bytes);
}

#[test]
fn styles_admission_requires_readable_png_pixels() {
    let scratch = Scratch::new("png-styles");
    let mut bytes = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut bytes, 128, 96);
        encoder.set_color(png::ColorType::Rgb);
        encoder.set_depth(png::BitDepth::Eight);
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&vec![128; 128 * 96 * 3]).unwrap();
    }
    let request = r#"{"outputMode":"apple","applePhotographicStyles":true}"#;
    let source = scratch.write("plain.png", &bytes);
    let options = &plan_for(&source, r#"{"includeAdmissionOptions":true}"#)["admissionOptions"];
    assert!(
        options["styles2"].is_null() && options["styles3"].is_null(),
        "{options}"
    );
    assert!(options["jpeg"].is_string());
    assert_eq!(plan_for(&source, request)["convertible"], true);
    let run = run_pipeline(&source, &scratch.0.join("styled.heic"), request);
    assert_eq!(run["success"], true, "{run}");

    let idat = bytes.windows(4).position(|w| w == b"IDAT").unwrap();
    for end in [33, idat + 6] {
        let source = scratch.write("truncated.png", &bytes[..end]);
        let options = &plan_for(&source, r#"{"includeAdmissionOptions":true}"#)["admissionOptions"];
        let plan = plan_for(&source, request);
        assert_eq!(plan["convertible"], false);
        assert_eq!(options["styles2"], plan["convertError"]);
        assert_eq!(options["styles3"], plan["convertError"]);
        assert!(plan["convertError"].as_str().unwrap().contains("PNG"));
        assert_eq!(
            run_pipeline(&source, &scratch.0.join("bad.heic"), request)["success"],
            false
        );
    }
}

#[test]
fn admission_options_match_individual_requests() {
    let scratch = Scratch::new("admission-options");
    let (source, _, _) = real_staged(&scratch, "source.heic");
    let styled = scratch.0.join("styles.heic");
    let report = convert(&source, &styled, config(0, 1, 0));
    assert!(report.success, "{:?}", report.error);
    let jpeg = scratch.write(
        "source.jpg",
        &xdremux_core::jpeg_export::encode_jpeg(128, 96, 3, &vec![128; 128 * 96 * 3]).unwrap(),
    );
    for input in [&source, &styled, &jpeg] {
        let default_plan = plan_for(input, "{}");
        assert!(default_plan.get("admissionOptions").is_none());
        let mut combined = plan_for(input, r#"{"includeAdmissionOptions":true}"#);
        let options = combined
            .as_object_mut()
            .unwrap()
            .remove("admissionOptions")
            .unwrap();
        assert_eq!(combined, default_plan);
        for (key, config) in [
            ("oppo", "{}"),
            ("apple", r#"{"outputMode":"apple"}"#),
            (
                "styles2",
                r#"{"outputMode":"apple","applePhotographicStyles":true}"#,
            ),
            (
                "styles3",
                r#"{"outputMode":"apple","applePhotographicStyles3":true}"#,
            ),
            ("portrait", r#"{"outputMode":"apple","applePortrait":true}"#),
            ("jpeg", JPEG_REQUEST),
        ] {
            let plan = plan_for(input, config);
            let reason = if plan["policy"]["admitted"] == false {
                &plan["policy"]["reason"]
            } else {
                &plan["convertError"]
            };
            assert_eq!(options.get(key), Some(reason), "{input:?} {key}");
        }
    }
}

#[test]
fn jpeg_export_rejects_sdr_and_identity_gain_before_publication() {
    let scratch = Scratch::new("jpeg-admission");
    let bytes =
        xdremux_core::jpeg_export::encode_jpeg(128, 96, 3, &vec![128; 128 * 96 * 3]).unwrap();
    let jpeg = scratch.write("source.jpg", &bytes);
    let styled = scratch.0.join("styles.heic");
    let result = convert(&jpeg, &styled, config(0, 1, 0));
    assert!(result.success, "{:?}", result.error);
    let target = scratch.write("out.jpg", b"KEEP");
    for (input, reason) in [(&jpeg, "HEIC"), (&styled, "identity gain map")] {
        let plan = plan_for(input, JPEG_REQUEST);
        let combined = plan_for(input, r#"{"includeAdmissionOptions":true}"#);
        assert_eq!(combined["admissionOptions"]["jpeg"], plan["convertError"]);
        assert_eq!(plan["convertible"], false, "{plan}");
        assert_eq!(plan["refusalKind"], "request");
        assert!(
            plan["convertError"].as_str().unwrap().contains(reason),
            "{plan}"
        );
        let report = run_pipeline(input, &target, JPEG_REQUEST);
        assert_eq!(report["success"], false, "{report}");
        assert_eq!(report["errorMessage"], plan["convertError"]);
        assert_eq!(std::fs::read(&target).unwrap(), b"KEEP");
    }
    assert_eq!(
        plan_for(&styled, r#"{"outputMode":"apple"}"#)["convertible"],
        true
    );
}

#[test]
fn jpeg_export_creates_missing_parent_and_preserves_existing_results() {
    let scratch = Scratch::new("jpeg-output");
    let (source, _, _) = real_staged(&scratch, "source.heic");
    let target = scratch.0.join("new/album/photo.jpg");
    let plan = plan_for(&source, JPEG_REQUEST);
    assert_eq!(plan["convertible"], true, "{plan}");
    let report = run_pipeline(&source, &target, JPEG_REQUEST);
    assert_eq!(report["success"], true, "{report}");
    assert_eq!(report["jpegQuality"], 90);
    let bytes = std::fs::read(&target).unwrap();
    assert!(xdremux_core::pipeline::verify_hdr_jpeg_bytes(&bytes));
    assert_eq!(plan_for(&target, JPEG_REQUEST)["requestSatisfied"], true);
    let blocked = run_pipeline(&source, &target.join("blocked.jpg"), JPEG_REQUEST);
    assert_eq!(blocked["success"], false);
    assert_eq!(std::fs::read(&target).unwrap(), bytes);
}

/// Native iPhone photos that are standard ISO HDR HEICs, met the way a queue
/// with "skip existing results" on meets them: the photo reads as an output,
/// so it is skipped when nothing more is requested, and converted when
/// Photographic Styles are.
///
/// ```sh
/// XDREMUX_NATIVE_ISO_SAMPLES="<photo>[:<photo>…]" \
///   cargo test -p xdremux-core --test iso_export native_iso -- --ignored --nocapture
/// ```
#[test]
#[ignore = "needs XDREMUX_NATIVE_ISO_SAMPLES"]
fn native_iso_photos_follow_the_plan_in_every_styles_request() {
    const PLAIN: &str = r#"{"outputMode":"apple"}"#;
    const STYLES: &str = r#"{"outputMode":"apple","applePhotographicStyles":true}"#;
    const STYLES_3: &str =
        r#"{"outputMode":"apple","applePhotographicStyles":true,"applePhotographicStyles3":true}"#;
    let list = std::env::var("XDREMUX_NATIVE_ISO_SAMPLES")
        .expect("set XDREMUX_NATIVE_ISO_SAMPLES to the native ISO HDR HEICs to check");
    let scratch = Scratch::new("native-iso");
    for (index, sample) in list.split(':').filter(|s| !s.is_empty()).enumerate() {
        let bytes = std::fs::read(sample).unwrap_or_else(|e| panic!("{sample}: {e}"));
        let name = Path::new(sample)
            .file_name()
            .unwrap()
            .to_string_lossy()
            .into_owned();
        // A copy, as the queue keeps a copy of a picked file before it runs.
        let source = scratch.write(&format!("source{index}.heic"), &bytes);

        // The photo reads as one of this app's outputs. With nothing more
        // requested that makes it the requested result, and a run would only
        // publish it as it is.
        assert!(verify(&source), "{name}: a complete ISO HDR HEIC");
        let plan = plan_for(&source, PLAIN);
        assert_eq!(plan["convertible"], true, "{name}: {plan}");
        let target = scratch.0.join(format!("plain{index}.heic"));
        let report = convert(&source, &target, config(0, 0, 0));
        assert!(report.success, "{name}: {report:?}");
        assert_eq!(std::fs::read(&target).expect("output"), bytes, "{name}");

        // A Styles 2 request. The plan and the run say the same.
        let plan = plan_for(&source, STYLES);
        let styled = scratch.0.join(format!("styles{index}.heic"));
        let report = convert(&source, &styled, config(0, 1, 0));
        let carried = plan["convertible"] == false;
        println!(
            "{name}: Styles 2 → plan convertible={}, run success={}",
            plan["convertible"], report.success
        );
        if carried {
            // The plan refuses: either the photo already carries Styles, or
            // its MakerNote cannot be merged (IMG_0015-class layout, plan
            // 0.5.0 probe). Both refuse in the run with the plan's reason,
            // and nothing is written.
            let reason = plan["convertError"].as_str().expect("a reason");
            assert!(
                reason.contains("already carries Photographic Styles")
                    || reason.contains("cannot expand Apple MakerNote"),
                "{plan}"
            );
            assert!(!report.success, "{name}: {report:?}");
            assert!(
                report.error.as_deref().is_some_and(|e| e.contains(reason)),
                "{name}: the run refuses with the plan's reason: {report:?}"
            );
            assert!(!styled.exists(), "{name}: nothing is written");
        } else if !report.success {
            // The one open request the engine cannot serve yet: a MakerNote
            // with an out-of-line UNDEFINED payload (tracked in
            // docs/validation/v0.4.9-hdr-20261212.md). The photo is left as
            // it is; the field is never dropped to make the request pass.
            assert!(
                report
                    .error
                    .as_deref()
                    .is_some_and(|e| e.contains("cannot expand Apple MakerNote")),
                "{name}: {report:?}"
            );
            assert!(!styled.exists(), "{name}: nothing is written");
            println!(
                "{name}: Styles 2 refused by the engine: {}",
                report.error.unwrap_or_default()
            );
        } else {
            assert!(verify_styles(&styled), "{name}: Styles 2 output");
            assert_eq!(layers(&std::fs::read(&styled).unwrap()), layers(&bytes));
            let again = plan_for(&styled, STYLES);
            assert_eq!(again["convertible"], false, "{name}: {again}");
        }
        assert_eq!(
            std::fs::read(&source).unwrap(),
            bytes,
            "{name}: the input is not written"
        );

        // Styles 3 on what the photo is now. Styles 2 to 3 stays an open
        // request; Styles 3 is not asked for twice.
        let styles2 = if styled.exists() { &styled } else { &source };
        let plan = plan_for(styles2, STYLES_3);
        let upgraded = scratch.0.join(format!("styles3-{index}.heic"));
        let report = run_pipeline(styles2, &upgraded, STYLES_3);
        println!(
            "{name}: Styles 3 → plan convertible={}, run success={}{}",
            plan["convertible"],
            report["success"],
            report["errorMessage"]
                .as_str()
                .map(|e| format!(" ({e})"))
                .unwrap_or_default()
        );
        if plan["convertible"] == true && report["success"] == true {
            assert!(verify_styles3(&upgraded), "{name}: Styles 3 output");
            let again = plan_for(&upgraded, STYLES_3);
            assert_eq!(again["convertible"], false, "{name}: {again}");
        } else {
            // A request that is refused, or that the engine cannot serve yet,
            // leaves no file behind.
            assert!(
                !upgraded.exists(),
                "{name}: a failed Styles 3 request wrote a file: {report}"
            );
        }
    }
}

/// IMG_0015 regression: a native iPhone 16e front-camera ISO HDR HEIC carrying
/// Apple MakerNote tag 49 (44-byte `[1, 8, 9 x f32]` matrix) now plans
/// convertible and produces a valid Styles 2 output while preserving the
/// source untouched.
///
/// ```sh
/// XDREMUX_IMG0015_SAMPLE="../test-media/conversions/16e-examples/原图/IMG_0015/IMG_0015.HEIC" \
///   cargo test -p xdremux-core --test iso_export img0015 -- --ignored --nocapture
/// ```
#[test]
#[ignore = "needs XDREMUX_IMG0015_SAMPLE"]
fn img0015_tag49_note_plans_and_converts_to_styles2() {
    const STYLES: &str = r#"{"outputMode":"apple","applePhotographicStyles":true}"#;
    let sample = std::env::var("XDREMUX_IMG0015_SAMPLE")
        .expect("set XDREMUX_IMG0015_SAMPLE to the IMG_0015-class native ISO HEIC");
    let bytes = std::fs::read(&sample).expect("read sample");
    let scratch = Scratch::new("img0015");
    let source = scratch.write("input.heic", &bytes);

    let plan = plan_for(&source, STYLES);
    assert_eq!(
        plan["convertible"], true,
        "IMG_0015 with relocatable tag 49 should plan convertible: {plan}"
    );

    let target = scratch.0.join("styled.heic");
    let report = convert(&source, &target, config(0, 1, 0));
    assert!(report.success, "{report:?}");
    let target_c = std::ffi::CString::new(target.to_str().unwrap()).unwrap();
    assert!(xdremux_core::xdremux_verify_output(target_c.as_ptr()));
    assert!(xdremux_core::xdremux_verify_styles_output(
        target_c.as_ptr()
    ));
    assert_eq!(std::fs::read(&source).unwrap(), bytes, "input untouched");
}

/// Round-2 numeric regression: the self-produced full-range 4:4:4 gain
/// map must decode through the VideoToolbox range inversion back to the
/// coded values — zero gain stays zero (no limited-range lift), mean
/// matches the FFmpeg-read plane (62.90) within quantization tolerance.
///
/// ```sh
/// XDREMUX_P0_SAMPLES="../test-media/conversions/p0-20261212" \
///   cargo test -p xdremux-core --test iso_export uhdr_444 -- --ignored --nocapture
/// ```
#[test]
#[ignore = "needs XDREMUX_P0_SAMPLES (uhdrapple.heic)"]
fn uhdr_444_gain_codes_keep_zero_at_zero() {
    check_uhdr_444();
}

#[cfg(feature = "libheif-decoder")]
#[test]
#[ignore = "needs XDREMUX_P0_SAMPLES"]
fn uhdr_444_libheif_preserves_rgb8_and_luma() {
    xdremux_core::heif_decode::Decoder::Libheif.scoped(check_uhdr_444);
}

fn check_uhdr_444() {
    let root = std::env::var("XDREMUX_P0_SAMPLES")
        .expect("set XDREMUX_P0_SAMPLES to the p0-20261212 sample directory");
    let path = Path::new(&root).join("uhdrapple.heic");
    let data = std::fs::read(&path).expect("read uhdrapple.heic");
    let mut meta = xdremux_core::isobmff::parse_source_meta(&data).expect("parse meta");
    let rgb = xdremux_core::linear_thumbnail::decode_iso_gain_map(&data, &meta).unwrap();
    assert_eq!((rgb.channels, rgb.bit_depth), (3, 8));
    assert_eq!(&rgb.samples[..3], &[0, 0, 0], "no lift at zero gain");
    let means = [0, 1, 2].map(|channel| {
        rgb.samples
            .iter()
            .skip(channel)
            .step_by(3)
            .map(|v| f64::from(*v))
            .sum::<f64>()
            / (rgb.width * rgb.height) as f64
    });
    // Independent FFmpeg tile decode, full-range BT.709 reconstruction.
    for (actual, expected) in means.into_iter().zip([62.927, 62.918, 62.752]) {
        assert!((actual - expected).abs() < 1.0, "RGB means {means:?}");
    }
    assert!(rgb
        .samples
        .chunks_exact(3)
        .any(|v| v[0].abs_diff(v[2]) > 40));

    // Read the same coded tiles as luma to check the raw Y range separately.
    // Change only the in-memory interpretation of the gain item's pixi.
    let gain = targets(&meta, tmap_item_id(&meta), "dimg")[1];
    let entry = meta
        .ipma_entries
        .iter()
        .find(|e| e.item_id == gain)
        .unwrap();
    let pixi = meta
        .props
        .iter_mut()
        .find(|p| p.ptype == "pixi" && entry.associations.iter().any(|(id, _)| *id == p.index))
        .unwrap();
    pixi.raw = xdremux_core::isobmff::PIXI_MONO8_BOX.to_vec();
    let plane =
        xdremux_core::linear_thumbnail::decode_iso_gain_map(&data, &meta).expect("decode gain");
    assert_eq!(plane.channels, 1);
    assert_eq!(plane.bit_depth, 8);
    let min = plane.samples.iter().min().copied().unwrap();
    let max = plane.samples.iter().max().copied().unwrap();
    let mean =
        plane.samples.iter().map(|&v| f64::from(v)).sum::<f64>() / plane.samples.len() as f64;
    assert_eq!(min, 0, "zero gain codes must stay zero (no range lift)");
    assert_eq!(max, 155, "coded maximum preserved");
    assert!(
        (58.0..68.0).contains(&mean),
        "plane mean {mean} vs FFmpeg 62.90"
    );
    let view = plane.plane();
    let corner = view.scene_sample(0.25, 0, 0, plane.width, plane.height, 0);
    assert!(
        (corner - 0.25).abs() < 1e-4,
        "zero-gain corner reconstructs the base: {corner}"
    );
}

/// Acceptance 0.5.0-C/D linkage negatives: styled files with exactly one
/// severed Styles link (styleMetadata cdsc, thumbnail auxl, thumbnail
/// auxC type) must be refused by plan and run alike while a pre-existing
/// target stays byte-identical; the intact control upgrades fine.
///
/// ```sh
/// XDREMUX_CD_SAMPLES="../test-media/conversions/cd-20261212" \
///   cargo test -p xdremux-core --test iso_export cd_acceptance -- --ignored --nocapture
/// ```
#[test]
#[ignore = "needs XDREMUX_CD_SAMPLES"]
fn cd_acceptance_linkage_negatives_refuse_and_keep_target() {
    const STYLES_3: &str =
        r#"{"outputMode":"apple","applePhotographicStyles":true,"applePhotographicStyles3":true}"#;
    let root = std::env::var("XDREMUX_CD_SAMPLES")
        .expect("set XDREMUX_CD_SAMPLES to the cd-20261212 sample directory");
    let scratch = Scratch::new("cd-linkage");
    for name in ["nometa", "nolink", "notype", "tag0"] {
        let source = Path::new(&root).join("inputs").join(format!("{name}.heic"));
        let plan = plan_for(&source, STYLES_3);
        let target = scratch.write(&format!("{name}.heic"), b"KEEP");
        let report = run_pipeline(&source, &target, STYLES_3);
        assert_eq!(report["success"], false, "{name}: {report}");
        assert_eq!(
            std::fs::read(&target).unwrap(),
            b"KEEP",
            "{name}: pre-existing target must survive a refused upgrade"
        );
        if name != "tag0" {
            assert_eq!(plan["convertible"], false, "{name}: plan refuses: {plan}");
            let reason = plan["convertError"].as_str().expect("plan reason");
            assert!(reason.contains("styles linkage"), "{name}: {plan}");
            assert!(
                report["errorMessage"]
                    .as_str()
                    .is_some_and(|e| e.contains(reason)),
                "{name}: run refuses with the plan's reason: {report} vs {reason}"
            );
        }
    }
    // The intact control upgrades cleanly.
    let source = Path::new(&root).join("inputs/lhdrstyled.heic");
    let upgraded = scratch.0.join("upgraded.heic");
    let report = run_pipeline(&source, &upgraded, STYLES_3);
    assert_eq!(report["success"], true, "{report}");
    assert!(verify_styles(&upgraded));
}

// ---------------------------------------------------------------------------
// ISO → OPPO remux remediations (review of the ISO HDR OPPO path)
// ---------------------------------------------------------------------------

const OPPO_ON: &str = r#"{"outputMode":"oppo","oppoCompatibility":"on"}"#;
const OPPO_ISO: &str = r#"{"outputMode":"oppo","oppoCompatibility":"iso"}"#;

fn any_payload(data: &[u8], meta: &ParsedMeta, item_id: u32) -> Vec<u8> {
    let entry = meta
        .iloc_entries
        .iter()
        .find(|entry| entry.item_id == item_id)
        .unwrap_or_else(|| panic!("item {item_id} is located"));
    let idat = xdremux_core::isobmff::find_idat_box(data);
    let mut payload = Vec::new();
    for &(offset, length) in &entry.extents {
        let base = match entry.construction_method {
            0 => 0usize,
            1 => idat.as_ref().expect("idat payload").data_start,
            other => panic!("unsupported construction method {other}"),
        };
        let start = base + offset as usize;
        payload.extend_from_slice(&data[start..start + length as usize]);
    }
    payload
}

fn primary_tile_payloads(data: &[u8]) -> Vec<Vec<u8>> {
    let meta = xdremux_core::isobmff::parse_source_meta(data).expect("parse meta");
    let mut tiles = targets(&meta, meta.primary_id, "dimg");
    if tiles.is_empty() {
        tiles.push(meta.primary_id);
    }
    tiles
        .into_iter()
        .map(|id| any_payload(data, &meta, id))
        .collect()
}

fn tmap_item_id(meta: &ParsedMeta) -> u32 {
    meta.items
        .iter()
        .find(|item| item.itype == "tmap")
        .expect("tmap")
        .item_id
}

fn tmap_colr_primaries(data: &[u8]) -> u16 {
    let meta = xdremux_core::isobmff::parse_source_meta(data).expect("parse meta");
    let tmap = tmap_item_id(&meta);
    let assoc = meta
        .ipma_entries
        .iter()
        .find(|entry| entry.item_id == tmap)
        .expect("tmap associations");
    let color = meta
        .props
        .iter()
        .find(|property| {
            property.ptype == "colr"
                && assoc
                    .associations
                    .iter()
                    .any(|(index, _)| *index == property.index)
        })
        .expect("tmap colr");
    u16::from_be_bytes(color.raw[12..14].try_into().unwrap())
}

fn tmap_payload(data: &[u8]) -> Vec<u8> {
    let meta = xdremux_core::isobmff::parse_source_meta(data).expect("parse meta");
    any_payload(data, &meta, tmap_item_id(&meta))
}

fn primary_exif_payload(data: &[u8]) -> Vec<u8> {
    let meta = xdremux_core::isobmff::parse_source_meta(data).expect("parse meta");
    let entry = xdremux_core::exif::find_primary_exif_iloc_entry(
        &meta.items,
        &meta.iloc_entries,
        &meta.refs,
        meta.primary_id,
    )
    .expect("primary Exif");
    any_payload(data, &meta, entry.item_id)
}

fn convert_iso_oppo(source: &[u8], mode: xdremux_core::exif::OppoCompat) -> Vec<u8> {
    xdremux_core::isobmff_write::write_iso_oppo_compat_bytes(source, mode)
        .unwrap_or_else(|error| panic!("ISO to OPPO {mode:?}: {error}"))
        .0
}

fn assert_refused_and_keeps_target(source: &Path, target: &Path, config_json: &str) {
    let plan = plan_for(source, config_json);
    assert_eq!(plan["convertible"], false, "{plan}");
    let reason = plan["convertError"].as_str().expect("plan reason");
    let before = std::fs::read(target).expect("old target");
    let report = run_pipeline(source, target, config_json);
    assert_eq!(report["success"], false, "{report}");
    assert!(
        report["errorMessage"]
            .as_str()
            .is_some_and(|error| error.contains(reason)),
        "run refuses with the plan reason: {report} vs {reason}"
    );
    assert_eq!(
        std::fs::read(target).expect("kept target"),
        before,
        "a refused conversion must leave the old target untouched"
    );
}

fn hide_exif_item_type(data: &mut [u8]) {
    let pos = data
        .windows(4)
        .position(|window| window == b"Exif")
        .expect("Exif item type");
    data[pos..pos + 4].copy_from_slice(b"free");
}

fn be_u16(data: &[u8], at: usize) -> u16 {
    u16::from_be_bytes(data[at..at + 2].try_into().unwrap())
}

fn be_u32(data: &[u8], at: usize) -> u32 {
    u32::from_be_bytes(data[at..at + 4].try_into().unwrap())
}

fn write_be_u32(data: &mut [u8], at: usize, value: u32) {
    data[at..at + 4].copy_from_slice(&value.to_be_bytes());
}

fn iloc_box(data: &[u8]) -> xdremux_core::isobmff::BoxHeader {
    let top = xdremux_core::isobmff::parse_boxes(data, 0, data.len());
    let meta = top.iter().find(|b| &b.btype == b"meta").expect("meta");
    xdremux_core::isobmff::parse_boxes(data, meta.data_start + 4, meta.data_end)
        .into_iter()
        .find(|b| &b.btype == b"iloc")
        .expect("iloc")
}

fn set_primary_exif_construction_method(data: &mut [u8], method: u16) {
    let meta = xdremux_core::isobmff::parse_source_meta(data).expect("parse meta");
    let exif_id = xdremux_core::exif::find_primary_exif_iloc_entry(
        &meta.items,
        &meta.iloc_entries,
        &meta.refs,
        meta.primary_id,
    )
    .expect("primary Exif")
    .item_id;
    let iloc = iloc_box(data);
    let version = data[iloc.data_start];
    assert!(version >= 1, "construction_method needs iloc version 1+");
    let sizes = data[iloc.data_start + 4];
    let offset_size = ((sizes >> 4) & 0x0f) as usize;
    let length_size = (sizes & 0x0f) as usize;
    let base_offset_size = ((data[iloc.data_start + 5] >> 4) & 0x0f) as usize;
    let index_size = (data[iloc.data_start + 5] & 0x0f) as usize;
    let count_width = if version >= 2 { 4 } else { 2 };
    let mut pos = iloc.data_start + 6;
    let count = if version >= 2 {
        be_u32(data, pos) as usize
    } else {
        be_u16(data, pos) as usize
    };
    pos += count_width;
    for _ in 0..count {
        let id_width = if version >= 2 { 4 } else { 2 };
        let item_id = if version >= 2 {
            be_u32(data, pos)
        } else {
            u32::from(be_u16(data, pos))
        };
        pos += id_width;
        let method_at = pos;
        pos += 2; // construction_method
        pos += 2; // data_reference_index
        pos += base_offset_size;
        let extent_count = be_u16(data, pos) as usize;
        pos += 2;
        let extent_width = index_size + offset_size + length_size;
        if item_id == exif_id {
            data[method_at..method_at + 2].copy_from_slice(&method.to_be_bytes());
            return;
        }
        pos += extent_count * extent_width;
    }
    panic!("Exif iloc entry not found");
}

fn relocate_primary_exif(data: &[u8], inline: bool) -> Vec<u8> {
    use xdremux_core::isobmff::*;
    let parsed = parse_source_meta(data).unwrap();
    let exif = xdremux_core::exif::find_primary_exif_iloc_entry(
        &parsed.items,
        &parsed.iloc_entries,
        &parsed.refs,
        parsed.primary_id,
    )
    .unwrap();
    let payload = any_payload(data, &parsed, exif.item_id);
    let top = parse_boxes(data, 0, data.len());
    let meta = top.iter().find(|b| &b.btype == b"meta").unwrap();
    let idat = find_idat_box(data).unwrap();
    let iloc = iloc_box(data);
    let mut entries = parsed.iloc_entries.clone();
    let dest = entries
        .iter_mut()
        .find(|e| e.item_id == exif.item_id)
        .unwrap();
    let mut out = data.to_vec();
    if inline {
        dest.construction_method = 1;
        dest.extents = vec![(
            (idat.data_end - idat.data_start) as u64,
            payload.len() as u64,
        )];
        out.splice(idat.data_end..idat.data_end, payload.iter().copied());
        write_be_u32(&mut out, idat.box_start, (idat.size + payload.len()) as u32);
    } else {
        let (start, len) = dest.extents[0];
        let half = len / 2;
        dest.extents = vec![(start, half), (start + half, len - half)];
    }
    let delta = out.len() - data.len() + make_iloc_box(&entries).len() - iloc.size;
    for e in entries.iter_mut().filter(|e| e.construction_method == 0) {
        for (offset, _) in &mut e.extents {
            *offset += delta as u64;
        }
    }
    let shift = if inline && idat.data_end <= iloc.box_start {
        payload.len()
    } else {
        0
    };
    out.splice(
        iloc.box_start + shift..iloc.data_end + shift,
        make_iloc_box(&entries),
    );
    write_be_u32(&mut out, meta.box_start, (meta.size + delta) as u32);
    assert_eq!(primary_exif_payload(&out), payload);
    out
}

fn paint_alternate_p3_tmap(data: &mut [u8]) {
    let payload_at = {
        let meta = xdremux_core::isobmff::parse_source_meta(data).expect("parse meta");
        let entry = meta
            .iloc_entries
            .iter()
            .find(|entry| entry.item_id == tmap_item_id(&meta))
            .expect("tmap iloc");
        let base = if entry.construction_method == 1 {
            xdremux_core::isobmff::find_idat_box(data)
                .expect("idat")
                .data_start
        } else {
            0
        };
        base + entry.extents[0].0 as usize
    };
    data[payload_at + 5] &= !0x40;
    data[payload_at + 30..payload_at + 34].copy_from_slice(&10000u32.to_be_bytes());
    let box_bytes = xdremux_core::isobmff::COLR_BT2020_PQ_BOX;
    for index in 0..data.len().saturating_sub(box_bytes.len()) {
        if &data[index..index + box_bytes.len()] == box_bytes {
            data[index + 13] = 12;
        }
    }
}

fn nclx_to_xyz(rgb: [f32; 3], primaries: u16) -> [f32; 3] {
    let (xr, yr, xg, yg, xb, yb) = match primaries {
        12 => (0.680, 0.320, 0.265, 0.690, 0.150, 0.060),
        9 => (0.708, 0.292, 0.170, 0.797, 0.131, 0.046),
        1 => (0.640, 0.330, 0.300, 0.600, 0.150, 0.060),
        other => panic!("unsupported nclx primaries {other}"),
    };
    let xr_m = xr / yr;
    let zr_m = (1.0 - xr - yr) / yr;
    let xg_m = xg / yg;
    let zg_m = (1.0 - xg - yg) / yg;
    let xb_m = xb / yb;
    let zb_m = (1.0 - xb - yb) / yb;
    // D65 white.
    let xw = 0.95047;
    let yw = 1.0;
    let zw = 1.08883;
    let det = xr_m * (yg * zb_m - zg_m * yb) - xg_m * (yr * zb_m - zr_m * yb)
        + xb_m * (yr * zg_m - zr_m * yg);
    let sr = (xw * (yg * zb_m - zg_m * yb) - xg_m * (yw * zb_m - zw * yb)
        + xb_m * (yw * zg_m - zw * yg))
        / det;
    let sg = (xr_m * (yw * zb_m - zw * yb) - xw * (yr * zb_m - zr_m * yb)
        + xb_m * (yr * zw - zr_m * yw))
        / det;
    let sb = (xr_m * (yg * zw - zg_m * yw) - xg_m * (yr * zw - zr_m * yw)
        + xw * (yr * zg_m - zr_m * yg))
        / det;
    let r = rgb[0];
    let g = rgb[1];
    let b = rgb[2];
    [
        sr * xr_m * r + sg * xg_m * g + sb * xb_m * b,
        sr * yr * r + sg * yg * g + sb * yb * b,
        sr * zr_m * r + sg * zg_m * g + sb * zb_m * b,
    ]
}

fn primary_ispe(bytes: &[u8]) -> (u32, u32) {
    let meta = xdremux_core::isobmff::parse_source_meta(bytes).expect("parse meta");
    let ispe = meta
        .ipma_entries
        .iter()
        .find(|entry| entry.item_id == meta.primary_id)
        .and_then(|entry| {
            entry.associations.iter().find_map(|(index, _)| {
                meta.props
                    .iter()
                    .find(|property| property.index == *index && property.ptype == "ispe")
            })
        })
        .expect("primary ispe");
    (be_u32(&ispe.raw, 12), be_u32(&ispe.raw, 16))
}

fn decode_mapped_rgb(bytes: &[u8], map: &str, name: &str) -> (u32, u32, Vec<u8>) {
    let path = scratch_bytes(name, bytes);
    let decoded = ffmpeg_file(&[
        "-v",
        "error",
        "-i",
        path.to_str().unwrap(),
        "-map",
        map,
        "-frames:v",
        "1",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "rgb24",
        "pipe:1",
    ]);
    let _ = std::fs::remove_file(&path);
    let pixels = decoded.len() / 3;
    let side = (pixels as f64).sqrt() as u32;
    assert_eq!(side * side * 3, decoded.len() as u32, "decoded RGB canvas");
    (side, side, decoded)
}

fn ffmpeg_file(args: &[&str]) -> Vec<u8> {
    let exe = std::env::var("XDREMUX_FFMPEG").unwrap_or_else(|_| "ffmpeg".into());
    let output = Command::new(&exe)
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .unwrap_or_else(|error| panic!("cannot start {exe}: {error}"));
    assert!(
        output.status.success(),
        "ffmpeg failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    output.stdout
}

fn scratch_bytes(name: &str, bytes: &[u8]) -> PathBuf {
    let path =
        std::env::temp_dir().join(format!("xdremux-iso-export-{}-{name}", std::process::id()));
    std::fs::write(&path, bytes).expect("scratch bytes");
    path
}

fn reconstructed_xyz(bytes: &[u8]) -> Vec<[f32; 3]> {
    let meta = xdremux_core::isobmff::parse_source_meta(bytes).expect("parse meta");
    let tmap = xdremux_core::iso21496::parse_heif_tmap_payload(&tmap_payload(bytes)).expect("tmap");
    let (gain_w, gain_h, gain_rgb) = decode_mapped_rgb(bytes, "0:g:1", "gain.heic");
    let gain_ch = tmap.channel_count as u8;
    let samples: Vec<u16> = if gain_ch == 1 {
        gain_rgb.chunks(3).map(|px| u16::from(px[0])).collect()
    } else {
        gain_rgb.iter().map(|&v| u16::from(v)).collect()
    };
    let gain = xdremux_core::linear_thumbnail::OwnedGainMap::from_iso_meta(
        samples, gain_w, gain_h, gain_ch, 8, &tmap,
    )
    .expect("gain metadata");
    let plane = gain.plane();
    let (canvas_w, canvas_h, rgb) = decode_mapped_rgb(bytes, "0:g:0", "primary.heic");
    let (width, height) = primary_ispe(bytes);
    assert!(
        width <= canvas_w && height <= canvas_h,
        "decoded primary {canvas_w}x{canvas_h} must cover ispe {width}x{height}"
    );
    let primaries = if tmap.use_base_color_space {
        let primary = meta
            .ipma_entries
            .iter()
            .find(|entry| entry.item_id == meta.primary_id)
            .expect("primary associations");
        let color = meta
            .props
            .iter()
            .find(|property| {
                property.ptype == "colr"
                    && primary
                        .associations
                        .iter()
                        .any(|(index, _)| *index == property.index)
            })
            .expect("primary colr");
        u16::from_be_bytes(color.raw[12..14].try_into().unwrap())
    } else {
        tmap_colr_primaries(bytes)
    };
    let mut out = Vec::new();
    for y in (0..height).step_by((height / 8).max(1) as usize) {
        for x in (0..width).step_by((width / 8).max(1) as usize) {
            let at = ((y * canvas_w + x) * 3) as usize;
            let mut scene = [0.0f32; 3];
            for channel in 0..3 {
                let encoded = f32::from(rgb[at + channel]) / 255.0;
                let linear = if encoded <= 0.04045 {
                    encoded / 12.92
                } else {
                    ((encoded + 0.055) / 1.055).powf(2.4)
                };
                scene[channel] = plane.scene_sample(linear, x, y, width, height, channel);
            }
            out.push(nclx_to_xyz(scene, primaries));
        }
    }
    out
}

fn mean_xyz_delta(left: &[[f32; 3]], right: &[[f32; 3]]) -> f32 {
    assert_eq!(left.len(), right.len());
    left.iter()
        .zip(right)
        .map(|(a, b)| ((a[0] - b[0]).abs() + (a[1] - b[1]).abs() + (a[2] - b[2]).abs()) / 3.0)
        .sum::<f32>()
        / left.len() as f32
}

#[test]
fn iso_oppo_on_then_iso_reads_effective_user_comment_and_restores_routing() {
    let scratch = Scratch::new("stale-comment");
    let (source, source_bytes, _) = real_staged(&scratch, "source.heic");
    let on = convert_iso_oppo(&source_bytes, xdremux_core::exif::OppoCompat::On);
    assert!(xdremux_core::isobmff_write::iso_heic_is_oppo_ready(&on));
    let on_path = scratch.write("on.heic", &on);

    let iso_plan = plan_for(&on_path, OPPO_ISO);
    assert_eq!(iso_plan["convertible"], true, "{iso_plan}");
    assert_eq!(iso_plan["requestSatisfied"], false, "{iso_plan}");
    let iso_target = scratch.0.join("iso.heic");
    let iso_report = run_pipeline(&on_path, &iso_target, OPPO_ISO);
    assert_eq!(iso_report["success"], true, "{iso_report}");
    let iso = std::fs::read(&iso_target).unwrap();
    let iso_exif = primary_exif_payload(&iso);
    assert!(
        iso_exif
            .windows(b"oplus_536870912".len())
            .any(|w| w == b"oplus_536870912")
            || iso
                .windows(b"oplus_536870912".len())
                .any(|w| w == b"oplus_536870912"),
        "the previous On tag-flag may remain as leftover bytes"
    );
    let flags = xdremux_core::exif::effective_oppo_tag_flags(&iso_exif).expect("effective flags");
    assert_eq!(
        flags & xdremux_core::exif::OPPO_ULTRA_HDR_FLAG,
        0,
        "Iso must clear the OPPO routing bit in the effective UserComment"
    );
    assert_ne!(
        flags & xdremux_core::exif::ISO_ULTRA_HDR_FLAG,
        0,
        "Iso must set the ISO routing bit"
    );
    assert!(
        !xdremux_core::isobmff_write::iso_heic_is_oppo_ready(&iso),
        "leftover On bytes must not keep the file OPPO-ready"
    );
    let iso_ready_plan = plan_for(&iso_target, OPPO_ISO);
    assert_eq!(iso_ready_plan["requestSatisfied"], true, "{iso_ready_plan}");

    let restored_plan = plan_for(&iso_target, OPPO_ON);
    assert_eq!(restored_plan["convertible"], true, "{restored_plan}");
    assert_eq!(restored_plan["requestSatisfied"], false, "{restored_plan}");
    let restored_target = scratch.0.join("restored.heic");
    let restored_report = run_pipeline(&iso_target, &restored_target, OPPO_ON);
    assert_eq!(restored_report["success"], true, "{restored_report}");
    let restored = std::fs::read(&restored_target).unwrap();
    assert!(xdremux_core::isobmff_write::iso_heic_is_oppo_ready(
        &restored
    ));
    assert_eq!(
        xdremux_core::exif::effective_oppo_tag_flags(&primary_exif_payload(&restored)).unwrap()
            & xdremux_core::exif::OPPO_ULTRA_HDR_FLAG,
        xdremux_core::exif::OPPO_ULTRA_HDR_FLAG
    );
    assert_eq!(std::fs::read(&source).unwrap(), source_bytes);
}

#[test]
fn iso_oppo_refuses_missing_and_unwritable_exif_and_keeps_old_target() {
    let scratch = Scratch::new("exif-refuse");
    let (_source, source_bytes, target) = real_staged(&scratch, "source.heic");

    let mut missing = source_bytes.clone();
    hide_exif_item_type(&mut missing);
    let missing_path = scratch.write("missing.heic", &missing);
    assert_refused_and_keeps_target(&missing_path, &target, OPPO_ON);

    let auto = r#"{"outputMode":"oppo","oppoCompatibility":"auto"}"#;
    let auto_out = convert_iso_oppo(&missing, xdremux_core::exif::OppoCompat::Auto);
    let path = scratch.write("auto.heic", &auto_out);
    assert_eq!(plan_for(&path, auto)["requestSatisfied"], true);
    assert_eq!(plan_for(&path, OPPO_ON)["requestSatisfied"], false);

    let mut unwritable = source_bytes.clone();
    set_primary_exif_construction_method(&mut unwritable, 2);
    let unwritable_path = scratch.write("unwritable.heic", &unwritable);
    assert_refused_and_keeps_target(&unwritable_path, &target, OPPO_ON);
}

#[test]
fn iso_oppo_rejects_exif_linked_only_to_secondary_images() {
    use xdremux_core::isobmff::{make_iref_entry, parse_source_meta};
    let scratch = Scratch::new("secondary-exif");
    let (_, source, target) = real_staged(&scratch, "source.heic");
    let mut bytes = convert_iso_oppo(&source, xdremux_core::exif::OppoCompat::On);
    let meta = parse_source_meta(&bytes).unwrap();
    let exif = meta
        .items
        .iter()
        .find(|item| item.itype == "Exif")
        .unwrap()
        .item_id;
    let graph = validate_gain_map_structure(&bytes).unwrap();
    for r in meta
        .refs
        .iter()
        .filter(|r| r.from == exif && r.rtype == "cdsc")
    {
        let original = make_iref_entry("cdsc", exif, &r.to, false);
        let at = bytes
            .windows(original.len())
            .position(|b| b == original)
            .unwrap();
        let mut other = r.to.clone();
        for id in &mut other {
            if *id == meta.primary_id {
                *id = graph.gain_map_item_id;
            }
        }
        bytes[at..at + original.len()]
            .copy_from_slice(&make_iref_entry("cdsc", exif, &other, false));
    }
    validate_gain_map_structure(&bytes).unwrap();
    assert!(!xdremux_core::isobmff_write::iso_heic_is_oppo_ready(&bytes));
    let path = scratch.write("secondary.heic", &bytes);
    let plan = plan_for(&path, OPPO_ON);
    assert!(
        plan["convertError"]
            .as_str()
            .unwrap()
            .contains("primary-associated Exif"),
        "{plan}"
    );
    assert_refused_and_keeps_target(&path, &target, OPPO_ON);
}

#[test]
fn iso_oppo_routes_inline_and_split_exif_without_changing_primary_tiles() {
    let scratch = Scratch::new("exif-layout");
    let (_, source, target) = real_staged(&scratch, "source.heic");
    for inline in [true, false] {
        let bytes = relocate_primary_exif(&source, inline);
        let path = scratch.write("relocated.heic", &bytes);
        let plan = plan_for(&path, OPPO_ON);
        assert_eq!(plan["convertible"], true, "{plan}");
        let report = run_pipeline(&path, &target, OPPO_ON);
        assert_eq!(report["success"], true, "{report}");
        let out = std::fs::read(&target).unwrap();
        assert!(xdremux_core::isobmff_write::iso_heic_is_oppo_ready(&out));
        assert_eq!(primary_tile_payloads(&out), primary_tile_payloads(&source));
    }
}

#[test]
fn iso_oppo_preserves_alternate_p3_gamut_and_reconstructs_colour() {
    let scratch = Scratch::new("p3-gamut");
    let (_source, source_bytes, target) = real_staged(&scratch, "source.heic");
    let mut p3 = convert_iso_oppo(&source_bytes, xdremux_core::exif::OppoCompat::On);
    paint_alternate_p3_tmap(&mut p3);
    assert_eq!(tmap_colr_primaries(&p3), 12);
    let painted = xdremux_core::iso21496::parse_heif_tmap_payload(&tmap_payload(&p3)).unwrap();
    assert!(!painted.use_base_color_space);
    assert_ne!(painted.gain_map_max[0], painted.gain_map_max[1]);
    let p3_path = scratch.write("p3.heic", &p3);

    let jpeg = plan_for(&p3_path, JPEG_REQUEST);
    assert_eq!(jpeg["convertible"], false, "{jpeg}");
    assert!(jpeg["convertError"]
        .as_str()
        .unwrap()
        .contains("alternate gain application color space"));

    let plan = plan_for(&p3_path, OPPO_ON);
    assert_eq!(plan["convertible"], true, "{plan}");
    let report = run_pipeline(&p3_path, &target, OPPO_ON);
    assert_eq!(report["success"], true, "{report}");
    let out = std::fs::read(&target).unwrap();
    let out_meta = xdremux_core::iso21496::parse_heif_tmap_payload(&tmap_payload(&out)).unwrap();
    assert_eq!(painted.gain_map_max, out_meta.gain_map_max);
    assert!(!out_meta.use_base_color_space);
    assert_eq!(
        tmap_colr_primaries(&out),
        12,
        "P3 alternate must not be relabeled BT.2020"
    );
    assert_eq!(primary_tile_payloads(&out), primary_tile_payloads(&p3));
}

/// Pixel reconstruction of the P3 remux. Needs FFmpeg that can decode HEIC
/// item groups (`-map 0:g:0` / `0:g:1`). Default `cargo test` keeps the
/// structure and primary-byte assertions above.
#[test]
#[ignore = "needs FFmpeg HEIC group decode"]
fn iso_oppo_p3_reconstructs_colour() {
    let scratch = Scratch::new("p3-pixels");
    let (_source, source_bytes, target) = real_staged(&scratch, "source.heic");
    let mut p3 = convert_iso_oppo(&source_bytes, xdremux_core::exif::OppoCompat::On);
    paint_alternate_p3_tmap(&mut p3);
    let p3_path = scratch.write("p3.heic", &p3);
    let report = run_pipeline(&p3_path, &target, OPPO_ON);
    assert_eq!(report["success"], true, "{report}");
    let out = std::fs::read(&target).unwrap();

    let before = reconstructed_xyz(&p3);
    let after = reconstructed_xyz(&out);
    let delta = mean_xyz_delta(&before, &after);
    assert!(
        delta < 0.04,
        "reconstructed HDR colour drifted after remux: {delta}"
    );
    let mut relabeled = out.clone();
    let box_bytes = xdremux_core::isobmff::COLR_BT2020_PQ_BOX;
    for index in 0..relabeled.len().saturating_sub(box_bytes.len()) {
        if relabeled[index + 4..index + 8] == *b"colr" && relabeled[index + 13] == 12 {
            relabeled[index + 13] = 9;
        }
    }
    assert_eq!(
        tmap_colr_primaries(&relabeled),
        9,
        "the reconstruction control must actually relabel the alternate gamut"
    );
    let wrong = reconstructed_xyz(&relabeled);
    let wrong_delta = mean_xyz_delta(&before, &wrong);
    assert!(
        wrong_delta > delta,
        "relabeling P3 as BT.2020 must change reconstructed colour more than a faithful remux ({wrong_delta} vs {delta})"
    );
}

#[test]
fn iso_oppo_plan_marks_request_satisfied_only_after_routing_is_present() {
    let scratch = Scratch::new("request-satisfied");
    let (source, source_bytes, target) = real_staged(&scratch, "source.heic");
    let before = plan_for(&source, OPPO_ON);
    assert_eq!(before["convertible"], true, "{before}");
    assert_eq!(before["requestSatisfied"], false, "{before}");
    let report = run_pipeline(&source, &target, OPPO_ON);
    assert_eq!(report["success"], true, "{report}");
    let after = plan_for(&target, OPPO_ON);
    assert_eq!(after["requestSatisfied"], true, "{after}");
    assert_eq!(
        primary_tile_payloads(&std::fs::read(&target).unwrap()),
        primary_tile_payloads(&source_bytes)
    );
}

fn env_path(name: &str) -> Option<PathBuf> {
    std::env::var_os(name).map(PathBuf::from)
}

#[test]
#[ignore = "needs XDREMUX_ISO_LIVE_STILL"]
fn iphone_iso_still_converts_to_oppo_and_keeps_primary_bytes() {
    let sample = env_path("XDREMUX_ISO_LIVE_STILL")
        .expect("set XDREMUX_ISO_LIVE_STILL to a native iPhone ISO HDR HEIC");
    let bytes = std::fs::read(&sample).expect("read iPhone still");
    let scratch = Scratch::new("iphone-still");
    let source = scratch.write("IMG.HEIC", &bytes);
    let target = scratch.write("out.heic", b"KEEP");
    let plan = plan_for(&source, OPPO_ON);
    assert_eq!(plan["convertible"], true, "{plan}");
    assert_eq!(plan["requestSatisfied"], false, "{plan}");
    let report = run_pipeline(&source, &target, OPPO_ON);
    assert_eq!(report["success"], true, "{report}");
    let out = std::fs::read(&target).unwrap();
    assert!(xdremux_core::isobmff_write::iso_heic_is_oppo_ready(&out));
    assert_eq!(primary_tile_payloads(&out), primary_tile_payloads(&bytes));
    assert_eq!(std::fs::read(&source).unwrap(), bytes);
    let satisfied = plan_for(&target, OPPO_ON);
    assert_eq!(satisfied["requestSatisfied"], true, "{satisfied}");

    let on = convert_iso_oppo(&bytes, xdremux_core::exif::OppoCompat::On);
    let iso = convert_iso_oppo(&on, xdremux_core::exif::OppoCompat::Iso);
    assert!(!xdremux_core::isobmff_write::iso_heic_is_oppo_ready(&iso));
    let restored = convert_iso_oppo(&iso, xdremux_core::exif::OppoCompat::On);
    assert!(xdremux_core::isobmff_write::iso_heic_is_oppo_ready(
        &restored
    ));
}

#[test]
#[ignore = "needs XDREMUX_COLOROS_PROXDR_SAMPLE"]
fn coloros_proxdr_keeps_compatibility_path() {
    let sample = env_path("XDREMUX_COLOROS_PROXDR_SAMPLE")
        .expect("set XDREMUX_COLOROS_PROXDR_SAMPLE to a ColorOS ProXDR HEIC");
    let bytes = std::fs::read(&sample).expect("read ColorOS sample");
    assert!(
        matches!(xdremux_core::isobmff::parse_source_meta(&bytes), Ok(_)),
        "ColorOS sample must parse as HEIF"
    );
    let scratch = Scratch::new("coloros");
    let source = scratch.write("coloros.heic", &bytes);
    let target = scratch.0.join("out.heic");
    let plan = plan_for(&source, OPPO_ON);
    assert_eq!(plan["convertible"], true, "{plan}");
    let report = run_pipeline(&source, &target, OPPO_ON);
    assert_eq!(report["success"], true, "{report}");
    assert!(verify(&target), "ColorOS conversion must still verify");
    assert_eq!(std::fs::read(&source).unwrap(), bytes);
}

/// Private iPhone HDR screenshot. Both 3x4 grids carry full-range 10-bit
/// 4:4:4 samples, with one set of ISO parameters shared across RGB.
#[test]
#[ignore = "needs XDREMUX_HDR_SCREENSHOT (IMG_6108.heic) and the Apple texture adapter"]
fn iphone_hdr_screenshot_444() {
    check_iphone_hdr_screenshot("rust");
}

#[cfg(feature = "libheif-decoder")]
#[test]
#[ignore = "needs XDREMUX_HDR_SCREENSHOT and the Apple texture adapter"]
fn iphone_hdr_screenshot_444_libheif() {
    check_iphone_hdr_screenshot("libheif");
}

fn check_iphone_hdr_screenshot(backend: &str) {
    let decoder = xdremux_core::heif_decode::Decoder::parse(backend).unwrap();
    use xdremux_core::{isobmff, jpeg_export, linear_thumbnail};
    let source = PathBuf::from(std::env::var_os("XDREMUX_HDR_SCREENSHOT").unwrap());
    let data = std::fs::read(&source).unwrap();
    let meta = isobmff::parse_source_meta(&data).unwrap();
    let gain = decoder
        .scoped(|| linear_thumbnail::decode_iso_gain_map(&data, &meta))
        .unwrap();
    assert_eq!(
        (gain.width, gain.height, gain.channels, gain.bit_depth),
        (1260, 1843, 3, 10)
    );
    // FFmpeg YCbCr samples converted with the signalled full-range BT.601 matrix.
    for (x, y, rgb) in [
        (200, 100, [44, 0, 2]),
        (768, 300, [102, 200, 1]),
        (1259, 1842, [0, 1, 0]),
    ] {
        let i = (y * 1260 + x) * 3;
        assert_eq!(&gain.samples[i..i + 3], &rgb);
    }
    let path = CString::new(source.to_str().unwrap()).unwrap();
    let preview = xdremux_core::xdremux_preview_gain_map(path.as_ptr(), 1260, 1843);
    assert!(preview.rgba.success);
    unsafe { xdremux_core::xdremux_free_thumbnail(preview.rgba) };
    let scratch = Scratch::new("iphone444");
    let expected = hdr_payloads(&data);
    for (name, request) in [
        (
            "styles2.heic",
            r#"{"outputMode":"apple","applePhotographicStyles":true}"#,
        ),
        (
            "styles3.heic",
            r#"{"outputMode":"apple","applePhotographicStyles3":true}"#,
        ),
        ("hdr.jpg", JPEG_REQUEST),
    ] {
        let output = scratch.0.join(name);
        let mut config: serde_json::Value = serde_json::from_str(request).unwrap();
        config["heifDecoder"] = backend.into();
        let request = config.to_string();
        let plan = plan_for(&source, &request);
        assert_eq!(plan["convertible"], true, "{name}: {plan}");
        let report = run_pipeline(&source, &output, &request);
        assert_eq!(report["success"], true, "{name}: {report}");
        let result = std::fs::read(&output).unwrap();
        if name == "hdr.jpg" {
            let index = jpeg_export::index_dual_layer_jpeg(&result).unwrap();
            assert_eq!(index.gain_map.frame.component_count(), 3);
        } else {
            assert!(
                hdr_payloads(&result) == expected,
                "{name}: changed HDR layers"
            );
            assert!(if name == "styles3.heic" {
                verify_styles3(&output)
            } else {
                verify_styles(&output)
            });
        }
    }
}
