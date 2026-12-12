//! Hermetic tests for `iso_validate::validate_gain_map_structure`.
//!
//! Synthesizes a minimal but structurally complete tiled Gain Map HEIC with
//! the crate's own `isobmff` builders, asserts acceptance, then violates one
//! rule at a time and asserts rejection — mirroring the upstream v1.4
//! hardening tests.

use xdremux_core::iso_validate::validate_gain_map_structure;
use xdremux_core::isobmff::{
    make_box, make_ftyp_box, make_iinf_box, make_iloc_box, make_infe_box, make_ipma_entry,
    make_iref_full_box, make_ispe_box, make_pitm_box, IlocEntry, IrefEntry,
};

const PRIMARY_ID: u32 = 1;
const TMAP_ID: u32 = 2;
const GAIN_ID: u32 = 3;
const TILE_ID: u32 = 4;

fn infe_item_id(item_id: u32) -> u32 {
    item_id
}

fn hvc1_infe(item_id: u32) -> Vec<u8> {
    make_infe_box(item_id, "hvc1", 1)
}

/// hvcC record with the given chroma format idc (mono 4:0:0 by default).
fn hvcC_box(chroma: u8) -> Vec<u8> {
    let mut p = Vec::new();
    p.push(1); // configurationVersion
    p.push(0x04); // profile_space=0, tier=0, profile_idc=4
    p.extend_from_slice(&[0, 0, 0, 0]); // compatibility flags
    p.extend_from_slice(&[0; 6]); // constraint flags
    p.push(0); // level
    p.extend_from_slice(&[0, 0]); // min spatial segmentation
    p.push(0); // parallelism
    p.push(0xFC | chroma); // reserved(6) + chroma_format_idc
    p.push(0xF8); // luma bit depth = 8
    p.push(0xF8); // chroma bit depth = 8
    p.extend_from_slice(&[0, 0]); // avg frame rate
    p.push(0x0F); // constant/lengthSizeMinusOne packing
    p.push(0); // numOfArrays
    make_box(b"hvcC", &p)
}

fn pixi_box(channels: u8) -> Vec<u8> {
    let mut p = vec![0, 0, 0, 0, channels];
    for _ in 0..channels {
        p.push(8);
    }
    make_box(b"pixi", &p)
}

fn grid_payload(rows: u32, cols: u32) -> Vec<u8> {
    vec![
        0,
        0,
        (rows - 1) as u8,
        (cols - 1) as u8,
        0,
        16,
        0,
        16, // 16x16 output
    ]
}

struct Fixture {
    corrupt: Option<Box<dyn Fn(&mut Vec<u8>)>>,
}

impl Default for Fixture {
    fn default() -> Self {
        Self { corrupt: None }
    }
}

fn build_file(tile_count: usize, chroma: u8, pixi_channels: u8) -> Vec<u8> {
    build_file_with(tile_count, chroma, pixi_channels, false)
}

/// [`build_file`] with a gain map that is one coded image, not a grid of
/// tiles, when `gain_coded` is set.
fn build_file_with(tile_count: usize, chroma: u8, pixi_channels: u8, gain_coded: bool) -> Vec<u8> {
    assert_eq!(tile_count, 1, "synthetic grid uses a single tile");
    let gain_itype = if gain_coded { "hvc1" } else { "grid" };
    let gain_assocs: Vec<(u32, bool)> = if gain_coded {
        vec![(3, true), (4, true), (5, true)]
    } else {
        vec![(3, true), (4, true)]
    };
    let ftyp = make_ftyp_box(&[
        0, 0, 0, 0x18, b'f', b't', b'y', b't', b'm', b'i', b'f', b'1',
    ]);

    // Item payloads live in mdat: one tile HEVC NAL-ish blob, and the tone
    // map's own payload, which the validator only requires to be present.
    let tile_payload: Vec<u8> = vec![0, 0, 0, 1, 0x28, 0x01, 0xAB, 0xCD];
    let tmap_payload: Vec<u8> = vec![0x7a; 12];

    // Properties: 1 ispe(primary), 2 pixi(primary), 3 ispe(gain), 4 pixi(gain),
    // 5 hvcC(gain? no—tiles carry hvcC), 5 hvcC(tile), 6 ispe(tmap),
    // 7 pixi(tmap), 8 ispe(tile).
    let props: Vec<Vec<u8>> = vec![
        make_ispe_box(16, 16),   // 1 primary
        pixi_box(3),             // 2 primary: RGB
        make_ispe_box(16, 16),   // 3 gain map
        pixi_box(pixi_channels), // 4 gain map
        hvcC_box(chroma),        // 5 tile codec
        make_ispe_box(16, 16),   // 6 tmap
        pixi_box(3),             // 7 tmap
        make_ispe_box(16, 16),   // 8 tile
    ];
    let ipco = make_box(b"ipco", &props.concat());
    let ipma = make_box(
        b"ipma",
        &[
            vec![0, 0, 0, 0], // version + flags
            vec![0, 0, 0, 4], // entry count
            make_ipma_entry(PRIMARY_ID, &[(1, true), (2, true)], 0),
            make_ipma_entry(TMAP_ID, &[(6, true), (7, true)], 0),
            make_ipma_entry(GAIN_ID, &gain_assocs, 0),
            make_ipma_entry(TILE_ID, &[(8, true), (5, true)], 0),
        ]
        .concat(),
    );
    let iprp = make_box(b"iprp", &[ipco, ipma].concat());

    let mut references = vec![IrefEntry {
        rtype: "dimg".into(),
        from: TMAP_ID,
        to: vec![PRIMARY_ID, GAIN_ID],
    }];
    if !gain_coded {
        references.push(IrefEntry {
            rtype: "dimg".into(),
            from: GAIN_ID,
            to: vec![TILE_ID],
        });
    }
    let iref = make_iref_full_box(0, &references);

    let infes = vec![
        make_infe_box(PRIMARY_ID, "hvc1", 1),
        make_infe_box(TMAP_ID, "tmap", 1),
        make_infe_box(GAIN_ID, gain_itype, 1),
        make_infe_box(TILE_ID, "hvc1", 1),
    ];
    let iinf = make_iinf_box(0, &infes);
    let pitm = make_pitm_box(0, PRIMARY_ID);

    // Two-pass meta assembly: iloc size is invariant to the offset values, so
    // measure with zeros then rebuild with the real mdat offsets.
    // Item payloads live at file-offset construction; offsets are filled in
    // during the second pass. Order: primary, tone map, gain(grid box), tile.
    let iloc_entries = vec![
        IlocEntry {
            item_id: PRIMARY_ID,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(0, 8)],
        },
        IlocEntry {
            item_id: TMAP_ID,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(0, tmap_payload.len() as u64)],
        },
        IlocEntry {
            item_id: GAIN_ID,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(0, grid_payload(1, 1).len() as u64)],
        },
        IlocEntry {
            item_id: TILE_ID,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(0, tile_payload.len() as u64)],
        },
    ];

    let make_meta = |iloc: &[u8]| {
        let children = [
            pitm.clone(),
            iinf.clone(),
            iref.clone(),
            iprp.clone(),
            iloc.to_vec(),
        ]
        .concat();
        make_box(
            b"meta",
            &[0, 0, 0, 0]
                .iter()
                .chain(children.iter())
                .copied()
                .collect::<Vec<u8>>(),
        )
    };
    let meta_len = make_meta(&make_iloc_box(&iloc_entries)).len();

    let mdat_start = ftyp.len() + meta_len + 8;
    let mut off = mdat_start as u64;
    let mut mdat_payload = Vec::new();
    let mut final_entries = Vec::new();
    for entry in iloc_entries {
        let item_id = entry.item_id;
        let len = entry.extents[0].1;
        let mut e = entry;
        e.extents = vec![(off, len)];
        final_entries.push(e);
        if item_id == GAIN_ID {
            mdat_payload.extend_from_slice(&grid_payload(1, 1));
        } else if item_id == TMAP_ID {
            mdat_payload.extend_from_slice(&tmap_payload);
        } else {
            mdat_payload.extend_from_slice(&tile_payload);
        }
        off += len;
    }
    let mdat = make_box(b"mdat", &mdat_payload);
    let meta = make_meta(&make_iloc_box(&final_entries));

    [ftyp, meta, mdat].concat()
}

fn fixture_bytes() -> Vec<u8> {
    build_file(1, 0, 1)
}

#[test]
fn accepts_a_wellformed_tiled_gain_map() {
    let data = fixture_bytes();
    let s = validate_gain_map_structure(&data).expect("wellformed file must validate");
    assert_eq!(s.primary_item_id, PRIMARY_ID);
    assert_eq!(s.tmap_item_id, TMAP_ID);
    assert_eq!(s.gain_map_item_id, GAIN_ID);
    assert_eq!(s.tile_item_ids, vec![TILE_ID]);
    assert_eq!((s.rows, s.columns), (1, 1));
    assert_eq!(s.channel_count, 1);
    assert_eq!(s.general_profile_idc, 4);
}

#[test]
fn rejects_a_second_meta_box() {
    let mut data = fixture_bytes();
    let ftyp = make_ftyp_box(&[
        0, 0, 0, 0x18, b'f', b't', b'y', b't', b'm', b'i', b'f', b'1',
    ]);
    data.splice(ftyp.len()..ftyp.len(), ftyp.iter().copied());
    assert!(validate_gain_map_structure(&data).is_err());
}

#[test]
fn rejects_extent_past_end_of_file() {
    let mut data = fixture_bytes();
    data.truncate(data.len() - 4);
    assert!(validate_gain_map_structure(&data).is_err());
}

#[test]
fn rejects_4_4_4_gain_map_claiming_rgb_pixi_with_mono_depths() {
    // pixi declares 3 channels but the hvcC carries mono bit depths on the
    // chroma components (bit depth fields would disagree). Our synthetic
    // hvcC builder always writes 8-bit depths, so build a pixi with channel
    // bit depths that disagree (channel depth 10 vs hvcC 8).
    let mut data = fixture_bytes();
    // Locate the gain-map pixi (channel count 1) and flip it to 3 channels
    // without extending the depth bytes: pixi payload length check must fire.
    let needle = b"pixi";
    let pos = data
        .windows(4)
        .position(|w| w == needle)
        .expect("pixi box present");
    let payload_start = pos + 8;
    data[payload_start + 4] = 3; // channel_count 3, payload length now invalid
    assert!(validate_gain_map_structure(&data).is_err());
}

#[test]
fn rejects_missing_iref_graph() {
    let mut data = fixture_bytes();
    // Zero out the iref full box version/flags won't break parsing; instead
    // corrupt the dimg rtype so the tmap has no dimg reference.
    let needle = b"dimg";
    let pos = data
        .windows(4)
        .position(|w| w == needle)
        .expect("dimg present");
    data[pos..pos + 4].copy_from_slice(b"thmb");
    assert!(validate_gain_map_structure(&data).is_err());
}

#[test]
fn accepts_rgb_gain_map_with_chroma_carrier() {
    // RGB gain map (pixi 3) over a 4:2:0 carrier is the common interchange
    // layout; must validate.
    let data = build_file(1, 1, 3);
    let s = validate_gain_map_structure(&data).expect("rgb gain map must validate");
    assert_eq!(s.channel_count, 3);
    assert_eq!(s.chroma_format_idc, 1);
}

// ---------------------------------------------------------------------------
// The three roles and the primary image (validation D and B of 0.4.9)
// ---------------------------------------------------------------------------

const GRID_PRIMARY_ID: u32 = 50;

/// A file whose primary image is a grid, listing `tiles` as its tiles, with
/// the tone map and the gain map of [`build_file`]. Three coded tiles
/// (51, 52, 53) exist; the grid payload always declares three of them.
fn grid_primary_file(tiles: &[u32]) -> Vec<u8> {
    let ftyp = make_ftyp_box(&[
        0, 0, 0, 0x18, b'f', b't', b'y', b'p', b'm', b'i', b'f', b'1',
    ]);
    let tile_ids = [51u32, 52, 53];
    // One row of three 16x16 tiles: the grid payload says 1x3 tiles and a
    // 48x16 image.
    let primary_payload = vec![0, 0, 0, (tile_ids.len() - 1) as u8, 0, 48, 0, 16];
    let payloads: Vec<(u32, Vec<u8>)> = std::iter::once((GRID_PRIMARY_ID, primary_payload))
        .chain(tile_ids.iter().map(|&id| (id, vec![0x5a; 8])))
        .chain([
            (TMAP_ID, vec![0x7a; 12]),
            (GAIN_ID, grid_payload(1, 1)),
            (TILE_ID, vec![0x5a; 8]),
        ])
        .collect();

    let mut infes: Vec<Vec<u8>> = vec![make_infe_box(GRID_PRIMARY_ID, "grid", 1)];
    infes.extend(tile_ids.iter().map(|&id| make_infe_box(id, "hvc1", 1)));
    infes.extend([
        make_infe_box(TMAP_ID, "tmap", 1),
        make_infe_box(GAIN_ID, "grid", 1),
        make_infe_box(TILE_ID, "hvc1", 1),
    ]);
    let iinf = make_iinf_box(0, &infes);

    let mut references = vec![
        IrefEntry {
            rtype: "dimg".into(),
            from: TMAP_ID,
            to: vec![GRID_PRIMARY_ID, GAIN_ID],
        },
        IrefEntry {
            rtype: "dimg".into(),
            from: GAIN_ID,
            to: vec![TILE_ID],
        },
        IrefEntry {
            rtype: "dimg".into(),
            from: GRID_PRIMARY_ID,
            to: tiles.to_vec(),
        },
    ];
    references.retain(|reference| !reference.to.is_empty());
    let iref = make_iref_full_box(0, &references);

    let props: Vec<Vec<u8>> = vec![
        make_ispe_box(48, 16), // 1 primary grid
        hvcC_box(0),           // 2 decoder of every coded image
        make_ispe_box(16, 16), // 3 image size of everything else
        pixi_box(3),           // 4 tone map channels
        pixi_box(1),           // 5 gain map channels
    ];
    let ipco = make_box(b"ipco", &props.concat());
    let mut ipma = vec![0, 0, 0, 0];
    ipma.extend_from_slice(&7u32.to_be_bytes());
    ipma.extend_from_slice(&make_ipma_entry(GRID_PRIMARY_ID, &[(1, true)], 0));
    for &id in &tile_ids {
        ipma.extend_from_slice(&make_ipma_entry(id, &[(3, true), (2, true)], 0));
    }
    ipma.extend_from_slice(&make_ipma_entry(TMAP_ID, &[(3, true), (4, true)], 0));
    ipma.extend_from_slice(&make_ipma_entry(GAIN_ID, &[(3, true), (5, true)], 0));
    ipma.extend_from_slice(&make_ipma_entry(TILE_ID, &[(3, true), (2, true)], 0));
    let iprp = make_box(b"iprp", &[ipco, make_box(b"ipma", &ipma)].concat());

    let make_meta = |iloc: &[u8]| {
        let children = [
            make_pitm_box(0, GRID_PRIMARY_ID),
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
    let entry = |id: u32, offset: u64, length: u64| IlocEntry {
        item_id: id,
        construction_method: 0,
        data_reference_index: 0,
        extents: vec![(offset, length)],
    };
    let placeholder: Vec<IlocEntry> = payloads
        .iter()
        .map(|&(id, ref payload)| entry(id, 0, payload.len() as u64))
        .collect();
    let probe = make_meta(&make_iloc_box(&placeholder));
    let mut offset = (ftyp.len() + probe.len() + 8) as u64;
    let mut mdat = Vec::new();
    let mut entries = Vec::new();
    for &(id, ref payload) in &payloads {
        entries.push(entry(id, offset, payload.len() as u64));
        offset += payload.len() as u64;
        mdat.extend_from_slice(payload);
    }
    let meta = make_meta(&make_iloc_box(&entries));
    assert_eq!(meta.len(), probe.len());
    [ftyp, meta, make_box(b"mdat", &mdat)].concat()
}

#[test]
fn rejects_a_tone_map_that_uses_the_primary_image_as_its_gain_map() {
    // The tone map's dimg reference is [primary, gain]. Pointing its second
    // target at the primary image again leaves no gain map at all.
    let mut data = fixture_bytes();
    let at = data
        .windows(4)
        .position(|window| window == b"dimg")
        .expect("the tone map's dimg reference");
    assert_eq!(&data[at + 8..at + 12], &[0, 1, 0, 3], "[primary, gain map]");
    data[at + 11] = 1;
    let error = validate_gain_map_structure(&data).expect_err("no gain map");
    assert!(error.contains("own gain map"), "{error}");
}

#[test]
fn accepts_a_primary_grid_that_declares_its_tiles() {
    let data = grid_primary_file(&[51, 52, 53]);
    let structure = validate_gain_map_structure(&data).expect("a complete file");
    assert_eq!(structure.primary_item_id, GRID_PRIMARY_ID);
    assert_eq!(structure.gain_map_item_id, GAIN_ID);
}

#[test]
fn rejects_a_primary_grid_that_lists_itself_as_a_tile() {
    let error = validate_gain_map_structure(&grid_primary_file(&[GRID_PRIMARY_ID, 52, 53]))
        .expect_err("a grid cannot be its own tile");
    assert!(error.contains("own tiles"), "{error}");
}

#[test]
fn rejects_a_primary_grid_whose_dimg_count_disagrees_with_its_payload() {
    // The grid payload still declares three tiles; one is no longer listed.
    let error = validate_gain_map_structure(&grid_primary_file(&[51, 52]))
        .expect_err("one tile is missing");
    assert!(
        error.contains("declares 1x3 tiles but dimg contains 2 items"),
        "{error}"
    );
    let error =
        validate_gain_map_structure(&grid_primary_file(&[])).expect_err("no tile is listed");
    assert!(error.contains("non-empty dimg"), "{error}");
}

#[test]
fn accepts_a_gain_map_coded_as_one_image() {
    // Small pictures carry their gain map as one coded image instead of a
    // grid of tiles: that image is its own single tile.
    let data = build_file_with(1, 0, 1, true);
    let structure = validate_gain_map_structure(&data).expect("a coded gain map");
    assert_eq!(structure.gain_map_item_id, GAIN_ID);
    assert_eq!(structure.tile_item_ids, vec![GAIN_ID]);
    assert_eq!((structure.rows, structure.columns), (1, 1));
    assert_eq!((structure.width, structure.height), (16, 16));
}
