use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use xdremux_core::live_photo::{
    existing_pair_is_valid, read_movie_content_identifier, read_still_content_identifier,
};
use xdremux_core::motion_photo::{parse_motion_photo, primary_video_range};
use xdremux_core::motion_photo_export::{
    append_video_to_prepared_jpeg, append_video_to_prepared_jpeg_at, apple_still_image_time_us,
    cover_timestamp_us, discover_same_stem_pairs, export_apple_pair_files,
    export_apple_pair_files_to, export_google_heic, google_jpeg_motion_xmp,
    google_jpeg_motion_xmp_for_video, merge_google_jpeg_motion_xmp_for_video, validate_pair_files,
    verify_apple_pair, GoogleMotionPhotoTarget, MotionPhotoExport, PreparedJpegInput,
    PresentationTimestampSource,
};

const CONTENT_ID: &str = "8B2D9F64-3C1A-4E0B-9A57-2F6C1D3E4B5A";
const OTHER_ID: &str = "11111111-2222-3333-4444-555555555555";
const STILL_IMAGE_KEY: &[u8] = b"com.apple.quicktime.still-image-time";
const ANDROID_META_MIME: &[u8] = b"application/motionphoto-image-meta";

fn fixture_still() -> Vec<u8> {
    fs::read(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/apple_live_flat_red.heic"
    ))
    .expect("read HEIC fixture")
}

fn tempdir(name: &str) -> PathBuf {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let path = std::env::temp_dir().join(format!(
        "xdremux-motion-test-{}-{}-{name}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::SeqCst)
    ));
    fs::create_dir_all(&path).unwrap();
    path
}

// ---------------------------------------------------------------------------
// Synthetic QuickTime/BMFF fixture construction
// ---------------------------------------------------------------------------

fn make_box(kind: &[u8; 4], payload: &[u8]) -> Vec<u8> {
    let size = (payload.len() + 8) as u32;
    let mut out = Vec::with_capacity(size as usize);
    out.extend_from_slice(&size.to_be_bytes());
    out.extend_from_slice(kind);
    out.extend_from_slice(payload);
    out
}

fn full_box(kind: &[u8; 4], version: u8, flags: u32, payload: &[u8]) -> Vec<u8> {
    let mut body = Vec::with_capacity(payload.len() + 4);
    body.push(version);
    body.extend_from_slice(&flags.to_be_bytes()[1..]);
    body.extend_from_slice(payload);
    make_box(kind, &body)
}

fn mvhd(timescale: u32, duration: u32) -> Vec<u8> {
    let mut payload = Vec::new();
    for value in [0, 0, timescale, duration] {
        payload.extend_from_slice(&value.to_be_bytes());
    }
    payload.extend_from_slice(&0x0001_0000u32.to_be_bytes()); // rate 1.0
    payload.extend_from_slice(&0x0100u16.to_be_bytes()); // volume
    payload.extend_from_slice(&[0; 10]);
    for value in [0x0001_0000i32, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000] {
        payload.extend_from_slice(&value.to_be_bytes());
    }
    payload.extend_from_slice(&[0; 24]);
    payload.extend_from_slice(&4u32.to_be_bytes()); // next track id
    full_box(b"mvhd", 0, 0, &payload)
}

fn tkhd(track_id: u32, width: u32, height: u32, duration: u32, rotated: bool) -> Vec<u8> {
    let mut payload = Vec::new();
    for value in [0, 0, track_id, 0, duration] {
        payload.extend_from_slice(&value.to_be_bytes());
    }
    payload.extend_from_slice(&[0; 8]);
    payload.extend_from_slice(&[0; 2]); // layer
    payload.extend_from_slice(&[0; 2]); // alternate group
    payload.extend_from_slice(&[0; 2]); // volume
    payload.extend_from_slice(&[0; 2]); // reserved
    let matrix: [i32; 9] = if rotated {
        // Quarter-turn rotation in 16.16 fixed point.  The exact matrix is not
        // interpreted by the exporter, but it must survive byte-identically.
        [
            0,
            0x0001_0000,
            0,
            -0x0001_0000,
            0,
            0,
            width as i32 * 0x1_0000,
            0,
            0x4000_0000,
        ]
    } else {
        [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000]
    };
    for value in matrix {
        payload.extend_from_slice(&value.to_be_bytes());
    }
    payload.extend_from_slice(&(width << 16).to_be_bytes());
    payload.extend_from_slice(&(height << 16).to_be_bytes());
    assert_eq!(payload.len(), 80);
    full_box(b"tkhd", 0, 0x0f, &payload)
}

fn mdhd(timescale: u32, duration: u32) -> Vec<u8> {
    let mut payload = Vec::new();
    for value in [0, 0, timescale, duration] {
        payload.extend_from_slice(&value.to_be_bytes());
    }
    payload.extend_from_slice(&0x55c4u16.to_be_bytes()); // und
    payload.extend_from_slice(&0u16.to_be_bytes());
    full_box(b"mdhd", 0, 0, &payload)
}

fn hdlr(handler: &[u8; 4]) -> Vec<u8> {
    let mut payload = Vec::new();
    payload.extend_from_slice(&[0; 4]); // pre-defined
    payload.extend_from_slice(handler);
    payload.extend_from_slice(&[0; 12]);
    full_box(b"hdlr", 0, 0, &payload)
}

fn elst(entries: &[(u32, i32)]) -> Vec<u8> {
    let mut payload = Vec::new();
    payload.extend_from_slice(&(entries.len() as u32).to_be_bytes());
    for (duration, media_time) in entries {
        payload.extend_from_slice(&duration.to_be_bytes());
        payload.extend_from_slice(&media_time.to_be_bytes());
        payload.extend_from_slice(&1u16.to_be_bytes());
        payload.extend_from_slice(&0u16.to_be_bytes());
    }
    make_box(b"edts", &full_box(b"elst", 0, 0, &payload))
}

fn avc1_entry(width: u16, height: u16) -> Vec<u8> {
    let mut payload = vec![0; 6];
    payload.extend_from_slice(&1u16.to_be_bytes()); // data reference index
    payload.extend_from_slice(&[0; 16]);
    payload.extend_from_slice(&width.to_be_bytes());
    payload.extend_from_slice(&height.to_be_bytes());
    payload.extend_from_slice(&0x0048_0000u32.to_be_bytes());
    payload.extend_from_slice(&0x0048_0000u32.to_be_bytes());
    payload.extend_from_slice(&[0; 4]);
    payload.extend_from_slice(&1u16.to_be_bytes()); // frame count
    payload.extend_from_slice(&[0; 32]);
    payload.extend_from_slice(&0x0018u16.to_be_bytes());
    payload.extend_from_slice(&(-1i16).to_be_bytes());
    assert_eq!(payload.len(), 78);
    make_box(b"avc1", &payload)
}

fn sample_table(
    sample_entry: Vec<u8>,
    sample_sizes: &[u32],
    chunk_offsets: &[u64],
    sample_delta: u32,
    composition_offset: i32,
) -> Vec<u8> {
    assert_eq!(sample_sizes.len(), chunk_offsets.len());
    let mut stsd_payload = Vec::new();
    stsd_payload.extend_from_slice(&1u32.to_be_bytes());
    stsd_payload.extend_from_slice(&sample_entry);
    let stsd = full_box(b"stsd", 0, 0, &stsd_payload);

    let mut stts_payload = Vec::new();
    stts_payload.extend_from_slice(&1u32.to_be_bytes());
    stts_payload.extend_from_slice(&(sample_sizes.len() as u32).to_be_bytes());
    stts_payload.extend_from_slice(&sample_delta.to_be_bytes());
    let stts = full_box(b"stts", 0, 0, &stts_payload);

    let ctts = if composition_offset != 0 {
        let mut payload = Vec::new();
        payload.extend_from_slice(&1u32.to_be_bytes());
        payload.extend_from_slice(&(sample_sizes.len() as u32).to_be_bytes());
        payload.extend_from_slice(&composition_offset.to_be_bytes());
        Some(full_box(b"ctts", 1, 0, &payload))
    } else {
        None
    };

    let mut stsc_payload = Vec::new();
    for value in [1u32, 1, 1, 1] {
        stsc_payload.extend_from_slice(&value.to_be_bytes());
    }
    let stsc = full_box(b"stsc", 0, 0, &stsc_payload);

    let mut stsz_payload = Vec::new();
    stsz_payload.extend_from_slice(&0u32.to_be_bytes());
    stsz_payload.extend_from_slice(&(sample_sizes.len() as u32).to_be_bytes());
    for size in sample_sizes {
        stsz_payload.extend_from_slice(&size.to_be_bytes());
    }
    let stsz = full_box(b"stsz", 0, 0, &stsz_payload);

    let chunk_box = if chunk_offsets.iter().any(|offset| *offset > u32::MAX as u64) {
        let mut payload = Vec::new();
        payload.extend_from_slice(&(chunk_offsets.len() as u32).to_be_bytes());
        for offset in chunk_offsets {
            payload.extend_from_slice(&offset.to_be_bytes());
        }
        full_box(b"co64", 0, 0, &payload)
    } else {
        let mut payload = Vec::new();
        payload.extend_from_slice(&(chunk_offsets.len() as u32).to_be_bytes());
        for offset in chunk_offsets {
            payload.extend_from_slice(&(*offset as u32).to_be_bytes());
        }
        full_box(b"stco", 0, 0, &payload)
    };

    let mut children = vec![stsd, stts];
    if let Some(ctts) = ctts {
        children.push(ctts);
    }
    children.extend([stsc, stsz, chunk_box]);
    make_box(b"stbl", &children.concat())
}

fn metadata_key_atom(local_id: u32, name: &[u8]) -> Vec<u8> {
    let mut keyd_payload = b"mdta".to_vec();
    keyd_payload.extend_from_slice(name);
    let keyd = make_box(b"keyd", &keyd_payload);
    let mut dtyp_payload = Vec::new();
    dtyp_payload.extend_from_slice(&0u32.to_be_bytes());
    dtyp_payload.extend_from_slice(&65u32.to_be_bytes());
    make_box(
        &local_id.to_be_bytes(),
        &[keyd, make_box(b"dtyp", &dtyp_payload)].concat(),
    )
}

fn mebx_entry(key_names: &[&[u8]]) -> Vec<u8> {
    let atoms = key_names
        .iter()
        .enumerate()
        .map(|(index, name)| metadata_key_atom(index as u32 + 1, name))
        .collect::<Vec<_>>();
    let keys = make_box(b"keys", &atoms.concat());
    let mut payload = vec![0; 6];
    payload.extend_from_slice(&1u16.to_be_bytes());
    payload.extend_from_slice(&keys);
    make_box(b"mebx", &payload)
}

fn mett_entry() -> Vec<u8> {
    let mut payload = vec![0; 6];
    payload.extend_from_slice(&1u16.to_be_bytes());
    payload.extend_from_slice(ANDROID_META_MIME);
    payload.push(0);
    make_box(b"mett", &payload)
}

fn metadata_track(
    track_id: u32,
    timescale: u32,
    sample_entry: Vec<u8>,
    sample_sizes: &[u32],
    chunk_offsets: &[u64],
    sample_delta: u32,
    composition_offset: i32,
    edits: Option<Vec<(u32, i32)>>,
) -> Vec<u8> {
    let mut children = vec![tkhd(track_id, 0, 0, 0, false)];
    if let Some(entries) = edits {
        children.push(elst(&entries));
    }
    let stbl = sample_table(
        sample_entry,
        sample_sizes,
        chunk_offsets,
        sample_delta,
        composition_offset,
    );
    let minf = make_box(b"minf", &stbl);
    let mdia = make_box(
        b"mdia",
        &[mdhd(timescale, sample_delta), hdlr(b"meta"), minf].concat(),
    );
    children.push(mdia);
    make_box(b"trak", &children.concat())
}

fn video_track(
    timescale: u32,
    sample_sizes: &[u32],
    chunk_offsets: &[u64],
    frame_delta: u32,
    composition_offset: i32,
    rotated: bool,
) -> Vec<u8> {
    let stbl = sample_table(
        avc1_entry(64, 64),
        sample_sizes,
        chunk_offsets,
        frame_delta,
        composition_offset,
    );
    let minf = make_box(b"minf", &stbl);
    let mdia = make_box(
        b"mdia",
        &[
            mdhd(timescale, frame_delta * sample_sizes.len() as u32),
            hdlr(b"vide"),
            minf,
        ]
        .concat(),
    );
    make_box(b"trak", &[tkhd(1, 64, 64, 0, rotated), mdia].concat())
}

fn movie_metadata(content_id: &str) -> Vec<u8> {
    let mut keys_payload = Vec::new();
    keys_payload.extend_from_slice(&1u32.to_be_bytes());
    keys_payload.extend_from_slice(&make_box(
        b"mdta",
        b"com.apple.quicktime.content.identifier",
    ));
    let keys = full_box(b"keys", 0, 0, &keys_payload);
    let mut data_payload = Vec::new();
    data_payload.extend_from_slice(&1u32.to_be_bytes());
    data_payload.extend_from_slice(&0u32.to_be_bytes());
    data_payload.extend_from_slice(content_id.as_bytes());
    let data = make_box(b"data", &data_payload);
    let ilst = make_box(b"ilst", &make_box(&1u32.to_be_bytes(), &data));
    make_box(b"meta", &[hdlr(b"mdta"), keys, ilst].concat())
}

fn mpeg_descriptor(tag: u8, payload: &[u8]) -> Vec<u8> {
    assert!(payload.len() < 128);
    let mut out = vec![tag, payload.len() as u8];
    out.extend_from_slice(payload);
    out
}

fn android_motion_metadata_sample(timestamp_us: i64) -> Vec<u8> {
    let mut frame = Vec::new();
    frame.extend_from_slice(&1.0f32.to_be_bytes());
    frame.extend_from_slice(&timestamp_us.to_be_bytes());
    let frame = mpeg_descriptor(0xc3, &frame);
    let track = mpeg_descriptor(0xc2, &0u32.to_be_bytes());
    let mut score_payload = Vec::new();
    score_payload.extend_from_slice(&0u32.to_be_bytes());
    score_payload.extend_from_slice(&frame);
    score_payload.extend_from_slice(&track);
    let score = mpeg_descriptor(0xc1, &score_payload);
    let low = mpeg_descriptor(0xc5, &[0]);
    let high = mpeg_descriptor(0xc5, &[0]);
    let flags = mpeg_descriptor(0xc4, &[low, high].concat());
    mpeg_descriptor(0xc0, &[score, flags].concat())
}

#[derive(Clone)]
struct SyntheticMovieSpec {
    content_id: Option<&'static str>,
    major_brand: &'static [u8; 4],
    movie_timescale: u32,
    video_timescale: u32,
    video_frame_count: u32,
    video_frame_delta: u32,
    video_composition_offset: i32,
    metadata_timescale: u32,
    metadata_edit_list: Option<Vec<(u32, i32)>>,
    metadata_composition_offset: i32,
    include_still_key: bool,
    metadata_sample_payload: Vec<u8>,
    leading_irrelevant_meta_track: bool,
    rotated_video: bool,
    android_timestamp: Option<i64>,
}

impl Default for SyntheticMovieSpec {
    fn default() -> Self {
        Self {
            content_id: Some(CONTENT_ID),
            major_brand: b"qt  ",
            movie_timescale: 600,
            video_timescale: 600,
            video_frame_count: 30,
            video_frame_delta: 20,
            video_composition_offset: 0,
            metadata_timescale: 600,
            metadata_edit_list: Some(vec![(0, 0)]),
            metadata_composition_offset: 0,
            include_still_key: true,
            metadata_sample_payload: vec![0xff],
            leading_irrelevant_meta_track: false,
            rotated_video: false,
            android_timestamp: None,
        }
    }
}

fn synthetic_movie(spec: &SyntheticMovieSpec) -> Vec<u8> {
    let ftyp_payload = [
        spec.major_brand.as_slice(),
        &0u32.to_be_bytes(),
        spec.major_brand.as_slice(),
    ]
    .concat();
    let ftyp = make_box(b"ftyp", &ftyp_payload);

    let video_samples = (0..spec.video_frame_count)
        .map(|index| vec![0x67, 0x42, 0x00, 0x1e, index as u8, 0x68])
        .collect::<Vec<_>>();
    let mut metadata_sample = Vec::new();
    if spec.include_still_key {
        metadata_sample.extend_from_slice(&make_box(
            &1u32.to_be_bytes(),
            &spec.metadata_sample_payload,
        ));
    }
    let android_samples = spec
        .android_timestamp
        .map(android_motion_metadata_sample)
        .into_iter()
        .collect::<Vec<_>>();

    let mut chunks = Vec::new();
    chunks.extend(video_samples.iter().cloned());
    chunks.push(metadata_sample.clone());
    if spec.leading_irrelevant_meta_track {
        chunks.push(vec![0xee]);
    }
    chunks.extend(android_samples.iter().cloned());

    let mut chunk_offsets = Vec::new();
    let mut cursor = (ftyp.len() + 8) as u64;
    for chunk in &chunks {
        chunk_offsets.push(cursor);
        cursor += chunk.len() as u64;
    }
    let mdat_payload = chunks.concat();
    let mdat = make_box(b"mdat", &mdat_payload);

    let video_sizes = video_samples
        .iter()
        .map(|sample| sample.len() as u32)
        .collect::<Vec<_>>();
    let video_offsets = chunk_offsets[..video_samples.len()].to_vec();
    let video = video_track(
        spec.video_timescale,
        &video_sizes,
        &video_offsets,
        spec.video_frame_delta,
        spec.video_composition_offset,
        spec.rotated_video,
    );

    let mut next_chunk = video_samples.len();
    let metadata_sizes = [metadata_sample.len() as u32];
    let metadata_offsets = [chunk_offsets[next_chunk]];
    next_chunk += 1;
    let key_names: Vec<&[u8]> = if spec.include_still_key {
        vec![STILL_IMAGE_KEY]
    } else {
        vec![b"com.apple.quicktime.unrelated"]
    };
    let metadata = metadata_track(
        2,
        spec.metadata_timescale,
        mebx_entry(&key_names),
        &metadata_sizes,
        &metadata_offsets,
        1,
        spec.metadata_composition_offset,
        spec.metadata_edit_list.clone(),
    );

    let irrelevant = if spec.leading_irrelevant_meta_track {
        let sample = vec![0xee];
        let sizes = [sample.len() as u32];
        let offsets = [chunk_offsets[next_chunk]];
        next_chunk += 1;
        Some(metadata_track(
            3,
            600,
            mebx_entry(&[b"com.apple.quicktime.unrelated"]),
            &sizes,
            &offsets,
            1,
            0,
            None,
        ))
    } else {
        None
    };

    let android = if let Some(_timestamp) = spec.android_timestamp {
        let sample = android_motion_metadata_sample(spec.android_timestamp.unwrap());
        let sizes = [sample.len() as u32];
        let offsets = [chunk_offsets[next_chunk]];
        Some(metadata_track(
            4,
            1000,
            mett_entry(),
            &sizes,
            &offsets,
            1,
            0,
            None,
        ))
    } else {
        None
    };

    let mut moov_children = vec![mvhd(spec.movie_timescale, 600)];
    if let Some(track) = irrelevant {
        moov_children.push(track);
    }
    moov_children.push(video);
    moov_children.push(metadata);
    if let Some(track) = android {
        moov_children.push(track);
    }
    if let Some(content_id) = spec.content_id {
        moov_children.push(movie_metadata(content_id));
    }
    let moov = make_box(b"moov", &moov_children.concat());
    [ftyp, mdat, moov].concat()
}

fn valid_pair(spec: SyntheticMovieSpec) -> (Vec<u8>, Vec<u8>) {
    let still = fixture_still();
    let video = synthetic_movie(&spec);
    verify_apple_pair(&still, &video).unwrap();
    (still, video)
}

fn top_level_boxes(data: &[u8]) -> Vec<(u64, u64, [u8; 4])> {
    let mut out = Vec::new();
    let mut cursor = 0u64;
    while cursor + 8 <= data.len() as u64 {
        let pos = cursor as usize;
        let size32 = u32::from_be_bytes(data[pos..pos + 4].try_into().unwrap());
        let kind: [u8; 4] = data[pos + 4..pos + 8].try_into().unwrap();
        let (size, header) = if size32 == 1 {
            (
                u64::from_be_bytes(data[pos + 8..pos + 16].try_into().unwrap()),
                16,
            )
        } else if size32 == 0 {
            (data.len() as u64 - cursor, 8)
        } else {
            (size32 as u64, 8)
        };
        assert!(size >= header && cursor + size <= data.len() as u64);
        out.push((cursor, size, kind));
        cursor += size;
    }
    assert_eq!(cursor, data.len() as u64);
    out
}

// ---------------------------------------------------------------------------
// B1: Apple pairing and cover-timestamp extraction
// ---------------------------------------------------------------------------

#[test]
fn apple_pair_and_zero_timestamp_are_valid() {
    let mut spec = SyntheticMovieSpec::default();
    spec.metadata_edit_list = Some(vec![(600, 0)]);
    let (still, video) = valid_pair(spec);
    assert_eq!(
        read_movie_content_identifier(&video).as_deref(),
        Some(CONTENT_ID)
    );
    assert_eq!(apple_still_image_time_us(&video), Ok(Some(0)));
    verify_apple_pair(&still, &video).unwrap();
}

#[test]
fn apple_empty_edit_and_nonzero_media_time_yield_cover_time() {
    let mut spec = SyntheticMovieSpec::default();
    spec.metadata_edit_list = Some(vec![(900, -1), (1, 450)]);
    spec.metadata_composition_offset = 450;
    let (_still, video) = valid_pair(spec);
    assert_eq!(apple_still_image_time_us(&video), Ok(Some(1_500_000)));
}

#[test]
fn apple_non_integer_movie_mapping_uses_movie_timeline() {
    let mut spec = SyntheticMovieSpec::default();
    spec.movie_timescale = 1000;
    spec.video_timescale = 30_000;
    spec.video_frame_delta = 1001;
    spec.metadata_timescale = 30_000;
    // 1.501 s in movie units plus a positive edit whose media_time is the
    // marker sample PTS.  The output is the movie timeline, not raw payload data.
    spec.metadata_edit_list = Some(vec![(1501, -1), (1, 45_045)]);
    spec.metadata_composition_offset = 45_045;
    let (_still, video) = valid_pair(spec);
    assert_eq!(apple_still_image_time_us(&video), Ok(Some(1_501_000)));
}

#[test]
fn apple_metadata_payload_minus_one_is_not_the_timestamp() {
    let mut spec = SyntheticMovieSpec::default();
    spec.metadata_edit_list = Some(vec![(300, -1), (1, 0)]);
    let (_still, video) = valid_pair(spec);
    // Payload is ff/-1 in the default fixture. 300/600 seconds must come from
    // the edit-list placement, not the payload byte interpreted as -1.
    assert_eq!(apple_still_image_time_us(&video), Ok(Some(500_000)));
}

#[test]
fn apple_metadata_payload_zero_is_not_a_cover_marker() {
    let mut spec = SyntheticMovieSpec::default();
    spec.metadata_sample_payload = vec![0];
    spec.metadata_edit_list = Some(vec![(900, -1), (1, 0)]);
    let (_still, video) = valid_pair(spec);
    assert_eq!(apple_still_image_time_us(&video), Ok(None));
}

#[test]
fn apple_missing_still_image_key_is_unknown() {
    let mut spec = SyntheticMovieSpec::default();
    spec.include_still_key = false;
    let (_still, video) = valid_pair(spec);
    assert_eq!(apple_still_image_time_us(&video), Ok(None));
}

#[test]
fn apple_leading_irrelevant_metadata_track_is_ignored() {
    let mut spec = SyntheticMovieSpec::default();
    spec.leading_irrelevant_meta_track = true;
    spec.metadata_edit_list = Some(vec![(900, -1), (1, 0)]);
    let (_still, video) = valid_pair(spec);
    assert_eq!(apple_still_image_time_us(&video), Ok(Some(1_500_000)));
}

#[test]
fn apple_rotated_video_does_not_affect_cover_extraction() {
    let mut spec = SyntheticMovieSpec::default();
    spec.rotated_video = true;
    spec.metadata_edit_list = Some(vec![(900, -1), (1, 0)]);
    let (_still, video) = valid_pair(spec);
    assert_eq!(apple_still_image_time_us(&video), Ok(Some(1_500_000)));
}

#[test]
fn pair_validation_rejects_missing_empty_and_mismatched_identifiers() {
    assert!(!existing_pair_is_valid(&[], &[]));
    let still = fixture_still();
    let mut spec = SyntheticMovieSpec::default();
    spec.content_id = Some(OTHER_ID);
    let video = synthetic_movie(&spec);
    let error = verify_apple_pair(&still, &video).unwrap_err();
    assert!(error.contains("identifiers do not match"), "{error}");
    let mut no_id = SyntheticMovieSpec::default();
    no_id.content_id = None;
    let video = synthetic_movie(&no_id);
    assert!(verify_apple_pair(&still, &video)
        .unwrap_err()
        .contains("identifier"));
    let mut empty_id = SyntheticMovieSpec::default();
    empty_id.content_id = Some("");
    let video = synthetic_movie(&empty_id);
    assert!(verify_apple_pair(&still, &video)
        .unwrap_err()
        .contains("identifier"));
}

#[test]
fn malformed_or_truncated_movie_bytes_fail_closed_without_panicking() {
    let (_still, video) = valid_pair(SyntheticMovieSpec::default());
    let mut inputs = Vec::new();
    for len in [
        0usize,
        1,
        7,
        8,
        15,
        16,
        31,
        64,
        video.len() / 2,
        video.len() - 1,
    ] {
        inputs.push(video[..len.min(video.len())].to_vec());
    }
    let mut state = 0x1357_9bdfu64;
    for _ in 0..256 {
        state = state
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        let index = (state as usize) % video.len();
        let mut mutated = video.clone();
        mutated[index] ^= ((state >> 32) as u8) | 1;
        inputs.push(mutated);
    }
    for bytes in inputs {
        let result = std::panic::catch_unwind(|| {
            let _ = cover_timestamp_us(&bytes);
            let _ = google_jpeg_motion_xmp_for_video(&bytes, None);
        });
        assert!(result.is_ok(), "malformed movie input caused a panic");
    }
}

#[test]
fn truncated_heif_metadata_subboxes_fail_instead_of_panicking() {
    let first_box =
        |bytes: &[u8]| xdremux_core::isobmff::parse_boxes(bytes, 0, bytes.len())[0].clone();

    // A complete but too-short infe box previously made parse_iinf index past
    // the item header while trying to read the fixed item fields.
    let short_infe = make_box(b"infe", &[0, 0, 0, 0]);
    let mut iinf_payload = vec![0, 0, 0, 0, 0, 1];
    iinf_payload.extend_from_slice(&short_infe);
    let iinf_bytes = make_box(b"iinf", &iinf_payload);
    let iinf_box = first_box(&iinf_bytes);
    let result =
        std::panic::catch_unwind(|| xdremux_core::isobmff::parse_iinf(&iinf_bytes, &iinf_box));
    assert!(result.expect("truncated infe caused a panic").is_err());

    // pitm and iref retain infallible diagnostic wrappers, but those wrappers
    // must now fall back empty/zero rather than indexing outside the box.
    let pitm_bytes = make_box(b"pitm", &[0]);
    let pitm_box = first_box(&pitm_bytes);
    let result =
        std::panic::catch_unwind(|| xdremux_core::isobmff::parse_pitm(&pitm_bytes, &pitm_box));
    assert_eq!(result.expect("truncated pitm caused a panic"), 0);
    assert!(xdremux_core::isobmff::parse_pitm_checked(&pitm_bytes, &pitm_box).is_err());

    let short_ref = make_box(b"cdsc", &[0]);
    let mut iref_payload = vec![0, 0, 0, 0];
    iref_payload.extend_from_slice(&short_ref);
    let iref_bytes = make_box(b"iref", &iref_payload);
    let iref_box = first_box(&iref_bytes);
    let result =
        std::panic::catch_unwind(|| xdremux_core::isobmff::parse_iref(&iref_bytes, &iref_box));
    assert!(result.expect("truncated iref caused a panic").1.is_empty());
    assert!(xdremux_core::isobmff::parse_iref_checked(&iref_bytes, &iref_box).is_err());
}

#[test]
fn malformed_heic_table_counts_fail_instead_of_panicking() {
    let still = fixture_still();
    let (_valid_still, video) = valid_pair(SyntheticMovieSpec::default());
    // In the fixture, iloc and ipma both declare one/two small entries near
    // the end of the top-level meta box.  Inflating their entry counts made
    // the old unchecked readers walk through mdat and eventually panic.
    for (offset, expected) in [(116usize, "iloc"), (329usize, "ipma")] {
        let mut malformed = still.clone();
        malformed[offset] = 64;
        let result =
            std::panic::catch_unwind(|| xdremux_core::isobmff::parse_source_meta(&malformed));
        let error = result
            .unwrap_or_else(|_| panic!("malformed {expected} table caused a panic"))
            .expect_err("malformed table count must be rejected");
        assert!(
            error.contains(expected) || error.contains("truncated"),
            "unexpected error for {expected}: {error}"
        );
        let pair_result = std::panic::catch_unwind(|| verify_apple_pair(&malformed, &video));
        assert!(
            pair_result.is_ok(),
            "malformed {expected} table caused pair validation to panic"
        );
    }
}

#[test]
fn malformed_metadata_tables_fail_closed_without_panicking() {
    let (_still, video) = valid_pair(SyntheticMovieSpec::default());
    let stsc_pos = video
        .windows(4)
        .rposition(|window| window == b"stsc")
        .expect("metadata stsc");
    let mut corrupt = video.clone();
    // Inflate the final stsc entry count.  The bounded table reader must reject
    // it instead of borrowing bytes from following boxes as valid entries.
    corrupt[stsc_pos + 8..stsc_pos + 12].copy_from_slice(&100u32.to_be_bytes());
    assert!(apple_still_image_time_us(&corrupt).is_err());
}

#[test]
fn malformed_extended_box_size_fails_instead_of_overflowing() {
    let (_still, video) = valid_pair(SyntheticMovieSpec::default());
    let mut corrupt = video;
    corrupt.extend_from_slice(&1u32.to_be_bytes());
    corrupt.extend_from_slice(b"free");
    corrupt.extend_from_slice(&u64::MAX.to_be_bytes());
    assert!(apple_still_image_time_us(&corrupt).is_err());
}

#[test]
fn video_validation_rejects_unsupported_quicktime_codec() {
    let (_still, video) = valid_pair(SyntheticMovieSpec::default());
    let codec_at = video
        .windows(4)
        .position(|window| window == b"avc1")
        .expect("synthetic video uses avc1");
    let mut mutated = video.clone();
    mutated[codec_at..codec_at + 4].copy_from_slice(b"mp4v");
    let error = google_jpeg_motion_xmp_for_video(&mutated, None)
        .expect_err("unsupported QuickTime codec must be rejected");
    assert!(error.contains("codec"), "{error}");
}

#[test]
fn video_validation_rejects_unknown_brand() {
    let mut spec = SyntheticMovieSpec::default();
    spec.major_brand = b"zzzz";
    let (still, video) = valid_pair(spec);
    let pair = verify_apple_pair(&still, &video).unwrap();
    let error = export_google_heic(pair).unwrap_err();
    assert!(
        error.contains("neither QuickTime nor a recognized MP4 brand"),
        "{error}"
    );
}

// ---------------------------------------------------------------------------
// B2: Google HEIC export
// ---------------------------------------------------------------------------

fn export_default_heic() -> (Vec<u8>, Vec<u8>, MotionPhotoExport) {
    let mut spec = SyntheticMovieSpec::default();
    spec.metadata_edit_list = Some(vec![(900, -1), (1, 0)]);
    let (still, video) = valid_pair(spec);
    let pair = verify_apple_pair(&still, &video).unwrap();
    let export = export_google_heic(pair).unwrap();
    (still, video, export)
}

#[test]
fn google_heic_layout_video_bytes_timestamp_and_still_are_valid() {
    let (still, video, export) = export_default_heic();
    assert_eq!(export.container, "google-heic");
    assert_eq!(export.video_mime, "video/quicktime");
    assert_eq!(export.presentation_timestamp_us, Some(1_500_000));
    assert_eq!(
        export.presentation_timestamp_source,
        PresentationTimestampSource::AppleStillImageTime
    );
    assert_eq!(
        &export.bytes[export.video_range.start as usize..export.video_range.end as usize],
        video.as_slice()
    );

    let boxes = top_level_boxes(&export.bytes);
    assert_eq!(boxes.first().map(|entry| &entry.2), Some(b"ftyp"));
    let mpvd = boxes
        .iter()
        .filter(|entry| &entry.2 == b"mpvd")
        .collect::<Vec<_>>();
    assert_eq!(mpvd.len(), 1);
    assert_eq!(mpvd[0].0 + mpvd[0].1, export.bytes.len() as u64);
    assert_eq!(mpvd[0].0 + 8, export.video_range.start);

    let asset = parse_motion_photo(&export.bytes)
        .unwrap()
        .expect("standard Motion Photo");
    assert_eq!(asset.items.len(), 2);
    assert_eq!(asset.items[0].semantic, "Primary");
    assert_eq!(asset.items[0].mime, "image/heic");
    assert_eq!(asset.items[0].padding, 8);
    assert_eq!(asset.items[1].semantic, "MotionPhoto");
    assert_eq!(asset.items[1].mime, "video/quicktime");
    assert_eq!(asset.items[1].length, video.len() as u64);
    assert_eq!(asset.presentation_timestamp_us, Some(1_500_000));
    assert_eq!(asset.video_range, export.video_range);
    assert_eq!(
        primary_video_range(&export.bytes, &asset),
        export.video_range
    );

    let still_prefix = &export.bytes[..asset.still_range.end as usize];
    let decoded = heif_oxide::decode_bytes(still_prefix).expect("rewritten HEIC primary decodes");
    assert_eq!((decoded.width, decoded.height), (64, 64));
    assert!(still.len() < export.bytes.len());
}

#[test]
fn google_heic_preserves_valid_zero_timestamp() {
    let mut spec = SyntheticMovieSpec::default();
    spec.metadata_edit_list = Some(vec![(600, 0)]);
    let (still, video) = valid_pair(spec);
    let pair = verify_apple_pair(&still, &video).unwrap();
    let export = export_google_heic(pair).unwrap();
    assert_eq!(export.presentation_timestamp_us, Some(0));
    let asset = parse_motion_photo(&export.bytes).unwrap().unwrap();
    assert_eq!(asset.presentation_timestamp_us, Some(0));
}

#[test]
fn google_heic_omits_unknown_timestamp() {
    let mut spec = SyntheticMovieSpec::default();
    spec.metadata_sample_payload = vec![0];
    let (still, video) = valid_pair(spec);
    let pair = verify_apple_pair(&still, &video).unwrap();
    let export = export_google_heic(pair).unwrap();
    assert_eq!(export.presentation_timestamp_us, None);
    let asset = parse_motion_photo(&export.bytes).unwrap().unwrap();
    assert_eq!(asset.presentation_timestamp_us, None);
}

#[test]
fn google_heic_selects_mp4_mime_only_for_mp4_brand() {
    let mut spec = SyntheticMovieSpec::default();
    spec.major_brand = b"isom";
    spec.metadata_edit_list = Some(vec![(900, -1), (1, 0)]);
    let (still, video) = valid_pair(spec);
    let pair = verify_apple_pair(&still, &video).unwrap();
    let export = export_google_heic(pair).unwrap();
    assert_eq!(export.video_mime, "video/mp4");
    let asset = parse_motion_photo(&export.bytes).unwrap().unwrap();
    assert_eq!(asset.items[1].mime, "video/mp4");
}

#[test]
fn google_heic_export_validates_android_metadata_timestamp() {
    let mut spec = SyntheticMovieSpec::default();
    spec.content_id = None;
    spec.include_still_key = false;
    spec.metadata_sample_payload = vec![0];
    spec.android_timestamp = Some(0);
    // This test exercises timestamp extraction consistency without using it as
    // a valid pair; pair validation still requires Apple content identifiers.
    let video = synthetic_movie(&spec);
    assert_eq!(
        xdremux_core::motion_photo_export::cover_timestamp_us(&video)
            .unwrap()
            .0,
        Some(0)
    );
}

#[test]
fn google_heic_rejects_truncated_or_invalid_video() {
    let (still, video) = valid_pair(SyntheticMovieSpec::default());
    let truncated = &video[..video.len() - 13];
    assert!(verify_apple_pair(&still, truncated).is_err());
}

#[test]
fn google_heic_reexport_replaces_old_motion_video_without_duplicate_xmp() {
    let (_still, video, first) = export_default_heic();
    let pair = verify_apple_pair(&first.bytes, &video).unwrap();
    let second = export_google_heic(pair).unwrap();
    assert_eq!(second.bytes, first.bytes);
    assert_eq!(
        &second.bytes[second.video_range.start as usize..second.video_range.end as usize],
        video.as_slice()
    );
    let count_motion = second
        .bytes
        .windows(b"GCamera:MotionPhoto=\"1\"".len())
        .filter(|window| *window == b"GCamera:MotionPhoto=\"1\"")
        .count();
    assert_eq!(count_motion, 1);
    let count_mpvd = top_level_boxes(&second.bytes)
        .iter()
        .filter(|entry| entry.2 == *b"mpvd")
        .count();
    assert_eq!(count_mpvd, 1);
}

// ---------------------------------------------------------------------------
// Safe file publication
// ---------------------------------------------------------------------------

#[test]
fn file_export_publishes_transactionally_and_preserves_inputs() {
    let dir = tempdir("publish");
    let (still, video) = valid_pair({
        let mut spec = SyntheticMovieSpec::default();
        spec.metadata_edit_list = Some(vec![(900, -1), (1, 0)]);
        spec
    });
    let still_path = dir.join("IMG_TEST.HEIC");
    let video_path = dir.join("IMG_TEST.MOV");
    let output_path = dir.join("IMG_TEST_MP.heic");
    fs::write(&still_path, &still).unwrap();
    fs::write(&video_path, &video).unwrap();

    let export = export_apple_pair_files(
        &still_path,
        &video_path,
        GoogleMotionPhotoTarget::Heic,
        None,
    )
    .unwrap();
    assert_eq!(export.output_path, output_path);
    assert!(output_path.exists());
    let published = fs::read(&output_path).unwrap();
    assert_eq!(fs::read(&still_path).unwrap(), still);
    assert_eq!(fs::read(&video_path).unwrap(), video);
    let asset = parse_motion_photo(&published)
        .unwrap()
        .expect("published Motion Photo");
    assert_eq!(asset.video_range, export.video_range);

    // Failed validation must not clobber an existing target.
    fs::write(&output_path, b"sentinel").unwrap();
    fs::write(&video_path, &video[..video.len() - 9]).unwrap();
    assert!(export_apple_pair_files(
        &still_path,
        &video_path,
        GoogleMotionPhotoTarget::Heic,
        None
    )
    .is_err());
    assert_eq!(fs::read(&output_path).unwrap(), b"sentinel");
    let leftovers = fs::read_dir(&dir)
        .unwrap()
        .filter_map(|entry| entry.ok())
        .filter(|entry| {
            entry
                .file_name()
                .to_string_lossy()
                .starts_with(".xdremux-publish-")
        })
        .count();
    assert_eq!(leftovers, 0);
}

#[cfg(unix)]
#[test]
fn file_export_publish_failure_preserves_existing_target_and_inputs() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempdir("publish-failure");
    let (still, video) = valid_pair({
        let mut spec = SyntheticMovieSpec::default();
        spec.metadata_edit_list = Some(vec![(900, -1), (1, 0)]);
        spec
    });
    let still_path = dir.join("IMG_FAIL.HEIC");
    let video_path = dir.join("IMG_FAIL.MOV");
    let output_path = dir.join("IMG_FAIL_MP.heic");
    fs::write(&still_path, &still).unwrap();
    fs::write(&video_path, &video).unwrap();
    fs::write(&output_path, b"previous output").unwrap();
    let original_permissions = fs::metadata(&dir).unwrap().permissions();
    let mut readonly = original_permissions.clone();
    readonly.set_mode(0o555);
    fs::set_permissions(&dir, readonly).unwrap();
    let result = export_apple_pair_files(
        &still_path,
        &video_path,
        GoogleMotionPhotoTarget::Heic,
        None,
    );
    fs::set_permissions(&dir, original_permissions).unwrap();
    if result.is_ok() {
        // Root and some sandboxes can write despite mode bits; in that case
        // this environment cannot simulate the publication failure.
        eprintln!("directory mode bits did not block publication; skipping rollback assertion");
        return;
    }
    assert_eq!(fs::read(&output_path).unwrap(), b"previous output");
    assert_eq!(fs::read(&still_path).unwrap(), still);
    assert_eq!(fs::read(&video_path).unwrap(), video);
    assert!(fs::read_dir(&dir)
        .unwrap()
        .filter_map(|entry| entry.ok())
        .all(|entry| !entry
            .file_name()
            .to_string_lossy()
            .starts_with(".xdremux-publish-")));
}

#[test]
fn file_export_google_jpeg_with_prepared_input_publishes_and_preserves_inputs() {
    let dir = tempdir("publish-jpeg");
    let (still, video) = valid_pair(SyntheticMovieSpec::default());
    let still_path = dir.join("IMG_JPEG.HEIC");
    let video_path = dir.join("IMG_JPEG.MOV");
    fs::write(&still_path, &still).unwrap();
    fs::write(&video_path, &video).unwrap();
    let xmp = google_jpeg_motion_xmp_for_video(&video, None).unwrap().xmp;
    let prepared_bytes = synthetic_jpeg_with_xmp(&xmp, 32);
    let prepared = PreparedJpegInput::scanned(&prepared_bytes).unwrap();
    let output_path = dir.join("IMG_JPEG_MP.jpg");
    let export = export_apple_pair_files(
        &still_path,
        &video_path,
        GoogleMotionPhotoTarget::Jpeg,
        Some(prepared),
    )
    .unwrap();
    assert_eq!(export.output_path, output_path);
    let published = fs::read(&output_path).unwrap();
    let asset = parse_motion_photo(&published).unwrap().unwrap();
    assert_eq!(
        asset
            .items
            .iter()
            .map(|item| item.semantic.as_str())
            .collect::<Vec<_>>(),
        ["Primary", "MotionPhoto"]
    );
    assert_eq!(
        &published[asset.video_range.start as usize..asset.video_range.end as usize],
        video.as_slice()
    );
    assert_eq!(fs::read(&still_path).unwrap(), still);
    assert_eq!(fs::read(&video_path).unwrap(), video);
}

#[test]
fn file_export_rejects_aliased_input_and_output() {
    let dir = tempdir("alias");
    let (still, video) = valid_pair(SyntheticMovieSpec::default());
    let still_path = dir.join("same_MP.heic");
    let video_path = dir.join("same_MP.mov");
    fs::write(&still_path, &still).unwrap();
    fs::write(&video_path, &video).unwrap();
    assert!(export_apple_pair_files_to(
        &still_path,
        &video_path,
        &still_path,
        GoogleMotionPhotoTarget::Heic,
        None,
    )
    .is_err());
    assert_eq!(fs::read(&still_path).unwrap(), still);

    // The exact output path may not overwrite the video either.  The .heic
    // suffix on this input copy is intentional: path validation must reach the
    // alias check rather than failing early on the extension.
    let video_named_output = dir.join("video_MP.heic");
    fs::write(&video_named_output, &video).unwrap();
    assert!(export_apple_pair_files_to(
        &still_path,
        &video_named_output,
        &video_named_output,
        GoogleMotionPhotoTarget::Heic,
        None,
    )
    .is_err());
    assert_eq!(fs::read(&video_named_output).unwrap(), video);

    // The Android filename pattern needs a nonempty stem before the final MP
    // and excludes backslashes even on filesystems that permit them.
    for invalid_name in ["MP.heic", "bad\\name_MP.heic"] {
        assert!(
            export_apple_pair_files_to(
                &still_path,
                &video_path,
                &dir.join(invalid_name),
                GoogleMotionPhotoTarget::Heic,
                None,
            )
            .is_err(),
            "{invalid_name}"
        );
    }
}

#[cfg(unix)]
#[test]
fn file_export_rejects_output_aliasing_input_through_symlinked_parent() {
    use std::os::unix::fs::symlink;
    let dir = tempdir("alias-symlink");
    let link = dir.join("linked");
    symlink(&dir, &link).unwrap();
    let (still, video) = valid_pair(SyntheticMovieSpec::default());
    let still_path = dir.join("IMG_LINK.HEIC");
    let video_path = dir.join("video_MP.heic");
    fs::write(&still_path, &still).unwrap();
    fs::write(&video_path, &video).unwrap();
    let aliased_output = link.join("video_MP.heic");
    assert!(export_apple_pair_files_to(
        &still_path,
        &video_path,
        &aliased_output,
        GoogleMotionPhotoTarget::Heic,
        None,
    )
    .is_err());
    assert_eq!(fs::read(&video_path).unwrap(), video);
}

#[test]
fn batch_discovery_reports_missing_and_ambiguous_candidates() {
    let dir = tempdir("batch");
    let (still, video) = valid_pair(SyntheticMovieSpec::default());
    fs::write(dir.join("IMG_ONE.HEIC"), &still).unwrap();
    fs::write(dir.join("IMG_ONE.MOV"), &video).unwrap();
    fs::write(dir.join("IMG_TWO.HEIC"), &still).unwrap();
    fs::write(dir.join("IMG_THREE.MOV"), &video).unwrap();
    fs::write(dir.join("IMG_AMB.heic"), &still).unwrap();
    fs::write(dir.join("IMG_AMB.HEIC"), &still).unwrap();

    let unique_ambiguous_names = fs::read_dir(&dir)
        .unwrap()
        .filter_map(|entry| entry.ok())
        .filter(|entry| entry.file_name().to_string_lossy().starts_with("IMG_AMB."))
        .count(); // the HEIC case variants collapse into one name on case-insensitive filesystems
    let ambiguity_is_representable = unique_ambiguous_names == 2;
    let discovery = discover_same_stem_pairs(&dir).unwrap();
    assert_eq!(discovery.candidates.len(), 1);
    assert_eq!(discovery.issues.len(), 3);
    assert!(discovery
        .issues
        .iter()
        .any(|issue| issue.stem == "IMG_TWO" && issue.reason.contains("no same-stem MOV")));
    assert!(discovery
        .issues
        .iter()
        .any(|issue| issue.stem == "IMG_THREE" && issue.reason.contains("no same-stem HEIC")));
    if ambiguity_is_representable {
        assert!(discovery
            .issues
            .iter()
            .any(|issue| issue.stem == "IMG_AMB" && issue.reason.contains("ambiguous")));
    } else {
        eprintln!("case-insensitive filesystem collapsed the synthetic ambiguity fixture");
    }

    let validated = validate_pair_files(&discovery.candidates);
    assert_eq!(validated.valid.len(), 1);
    assert!(validated.invalid.is_empty());
}

#[test]
fn batch_validation_reports_identifier_mismatch_without_fallback() {
    let dir = tempdir("batch-invalid");
    let still = fixture_still();
    let mut spec = SyntheticMovieSpec::default();
    spec.content_id = Some(OTHER_ID);
    let video = synthetic_movie(&spec);
    fs::write(dir.join("IMG_BAD.HEIC"), &still).unwrap();
    fs::write(dir.join("IMG_BAD.MOV"), &video).unwrap();
    let discovery = discover_same_stem_pairs(&dir).unwrap();
    let validated = validate_pair_files(&discovery.candidates);
    assert!(validated.valid.is_empty());
    assert_eq!(validated.invalid.len(), 1);
    assert!(validated.invalid[0]
        .reason
        .contains("identifiers do not match"));
}

// ---------------------------------------------------------------------------
// B3 low-level structural tests independent of task A's JPEG encoder/MPF owner
// ---------------------------------------------------------------------------

fn synthetic_jpeg_with_xmp(xmp: &[u8], entropy_len: usize) -> Vec<u8> {
    let mut out = vec![0xff, 0xd8];
    let xmp_id = b"http://ns.adobe.com/xap/1.0/\0";
    let app_len = (2 + xmp_id.len() + xmp.len()) as u16;
    out.extend_from_slice(&[0xff, 0xe1]);
    out.extend_from_slice(&app_len.to_be_bytes());
    out.extend_from_slice(xmp_id);
    out.extend_from_slice(xmp);
    // Minimal structurally complete one-component frame and scan header,
    // followed by non-marker entropy bytes and EOI.  This is deliberately not
    // an image-encoding test; task A owns decodable JPEG construction.
    out.extend_from_slice(&[
        0xff, 0xc0, // SOF0
        0x00, 0x0b, // length: 8 + 3 components
        8,    // precision
        0, 1, // height
        0, 1, // width
        1, // one component
        1, 0x11, 0, // id, sampling, quantization table
    ]);
    out.extend_from_slice(&[0xff, 0xda]);
    out.extend_from_slice(&8u16.to_be_bytes());
    out.extend_from_slice(&[1, 1, 0, 0, 63, 0]);
    out.extend(std::iter::repeat(0x11).take(entropy_len));
    out.extend_from_slice(&[0xff, 0xd9]);
    out
}

#[test]
fn jpeg_motion_photo_single_image_layout_and_video_bytes_are_valid() {
    let mut spec = SyntheticMovieSpec::default();
    spec.metadata_edit_list = Some(vec![(900, -1), (1, 0)]);
    let (_still, video) = valid_pair(spec);
    let timestamp = cover_timestamp_us(&video).unwrap().0;
    assert_eq!(timestamp, Some(1_500_000));
    let motion_xmp = google_jpeg_motion_xmp_for_video(&video, None).unwrap();
    assert_eq!(motion_xmp.presentation_timestamp_us, timestamp);
    assert_eq!(motion_xmp.video_mime, "video/quicktime");
    assert_eq!(motion_xmp.video_length, video.len() as u64);
    let xmp = motion_xmp.xmp;
    let primary = synthetic_jpeg_with_xmp(&xmp, 32);
    let output = append_video_to_prepared_jpeg(&primary, &video).unwrap();
    let asset = parse_motion_photo(&output.bytes).unwrap().unwrap();
    assert_eq!(
        asset
            .items
            .iter()
            .map(|item| item.semantic.as_str())
            .collect::<Vec<_>>(),
        ["Primary", "MotionPhoto"]
    );
    assert_eq!(asset.items[1].mime, "video/quicktime");
    assert_eq!(asset.items[1].length, video.len() as u64);
    assert_eq!(
        &output.bytes[asset.video_range.start as usize..asset.video_range.end as usize],
        video.as_slice()
    );
    assert_eq!(asset.video_range.start, primary.len() as u64);
    assert_eq!(asset.presentation_timestamp_us, Some(1_500_000));
    let pair = verify_apple_pair(&_still, &video).unwrap();
    let error = xdremux_core::motion_photo_export::export_google_jpeg_with_prepared_still_at(
        pair,
        &primary,
        primary.len() + 1,
    )
    .unwrap_err();
    assert!(error.contains("task-A video offset"), "{error}");
}

#[test]
fn jpeg_motion_photo_dual_image_directory_order_and_lengths_are_valid() {
    let (_still, video) = valid_pair(SyntheticMovieSpec::default());
    for gainmap_entropy in [7usize, 251, 1401] {
        let gainmap_probe = synthetic_jpeg_with_xmp(b"<x/>", gainmap_entropy);
        let xmp = google_jpeg_motion_xmp(
            Some(gainmap_probe.len() as u64),
            "video/quicktime",
            video.len() as u64,
            None,
        )
        .unwrap();
        let primary = synthetic_jpeg_with_xmp(&xmp, 32);
        let prepared = [primary.clone(), gainmap_probe.clone()].concat();
        let output = append_video_to_prepared_jpeg(&prepared, &video).unwrap();
        let asset = parse_motion_photo(&output.bytes).unwrap().unwrap();
        assert_eq!(
            asset
                .items
                .iter()
                .map(|item| item.semantic.as_str())
                .collect::<Vec<_>>(),
            ["Primary", "GainMap", "MotionPhoto"]
        );
        assert_eq!(asset.items[1].length, gainmap_probe.len() as u64);
        assert_eq!(asset.items[2].length, video.len() as u64);
        assert_eq!(
            &output.bytes[asset.video_range.start as usize..asset.video_range.end as usize],
            video.as_slice()
        );
        assert_eq!(asset.video_range.start, prepared.len() as u64);
    }
}

#[test]
fn jpeg_motion_xmp_merge_preserves_unrelated_primary_xmp() {
    let (_still, video) = valid_pair({
        let mut spec = SyntheticMovieSpec::default();
        spec.metadata_edit_list = Some(vec![(600, 0)]);
        spec
    });
    let existing = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:ex="urn:example" ex:make="kept"><ex:Extra>also kept</ex:Extra></rdf:Description></rdf:RDF></x:xmpmeta>"#;
    let merged = merge_google_jpeg_motion_xmp_for_video(Some(existing), &video, None).unwrap();
    let text = String::from_utf8(merged.clone()).unwrap();
    assert!(text.contains("ex:make=\"kept\""), "{text}");
    assert!(text.contains("<ex:Extra>also kept</ex:Extra>"), "{text}");
    assert_eq!(text.matches("MotionPhoto=\"1\"").count(), 1, "{text}");
    let primary = synthetic_jpeg_with_xmp(&merged, 32);
    let output = append_video_to_prepared_jpeg(&primary, &video).unwrap();
    let asset = parse_motion_photo(&output.bytes).unwrap().unwrap();
    assert_eq!(asset.items.len(), 2);
    assert_eq!(asset.presentation_timestamp_us, Some(0));
}

#[test]
fn motion_xmp_only_primary_item_declares_padding() {
    let (_still, video) = valid_pair(SyntheticMovieSpec::default());
    for gainmap_len in [None, Some(17)] {
        let xmp = google_jpeg_motion_xmp(gainmap_len, "video/quicktime", video.len() as u64, None)
            .unwrap();
        let text = String::from_utf8(xmp).unwrap();
        let mut saw_primary = false;
        let mut secondary_count = 0usize;
        for block in text
            .split("<rdf:li")
            .skip(1)
            .filter_map(|tail| tail.split("</rdf:li>").next())
        {
            if block.contains("Item:Semantic=\"Primary\"") {
                saw_primary = true;
                assert!(
                    block.contains("Item:Padding=\"0\""),
                    "JPEG primary padding declaration missing: {text}"
                );
            } else {
                secondary_count += 1;
                assert!(
                    !block.contains("Item:Padding"),
                    "secondary Motion Photo item must omit padding: {text}"
                );
            }
        }
        assert!(saw_primary, "primary item missing: {text}");
        assert_eq!(
            secondary_count,
            if gainmap_len.is_some() { 2 } else { 1 },
            "{text}"
        );
        assert_eq!(text.matches("Item:Padding").count(), 1, "{text}");
    }

    let pair = verify_apple_pair(&_still, &video).unwrap();
    let export = export_google_heic(pair).unwrap();
    let output_text = String::from_utf8_lossy(&export.bytes);
    assert_eq!(
        output_text.matches("Item:Padding").count(),
        1,
        "HEIC output must declare padding only on its primary item"
    );
    assert!(
        output_text.contains("Item:Semantic=\"Primary\" Item:Length=\"0\" Item:Padding=\"8\""),
        "HEIC primary padding declaration missing"
    );
}

#[test]
fn jpeg_xmp_rejects_zero_gainmap_or_video_lengths_without_panicking() {
    assert!(google_jpeg_motion_xmp(Some(0), "video/quicktime", 10, None).is_err());
    assert!(google_jpeg_motion_xmp(None, "video/quicktime", 0, None).is_err());
}

#[test]
fn jpeg_append_rejects_gainmap_length_that_disagrees_with_second_jpeg() {
    let (_still, video) = valid_pair(SyntheticMovieSpec::default());
    let gainmap = synthetic_jpeg_with_xmp(b"<x/>", 99);
    let wrong_len = gainmap.len() as u64 + 1;
    let xmp = google_jpeg_motion_xmp(Some(wrong_len), "video/quicktime", video.len() as u64, None)
        .unwrap();
    let primary = synthetic_jpeg_with_xmp(&xmp, 32);
    let prepared = [primary, gainmap].concat();
    let error = append_video_to_prepared_jpeg(&prepared, &video).unwrap_err();
    assert!(
        error.contains("does not match the actual second JPEG length"),
        "{error}"
    );
}

#[test]
fn jpeg_append_rejects_padding_and_double_append() {
    let (_still, video) = valid_pair(SyntheticMovieSpec::default());
    let xmp = google_jpeg_motion_xmp(None, "video/quicktime", video.len() as u64, None).unwrap();
    let primary = synthetic_jpeg_with_xmp(&xmp, 32);
    let mut padded = primary.clone();
    padded.push(0);
    assert!(append_video_to_prepared_jpeg(&padded, &video)
        .unwrap_err()
        .contains("trailing data or padding"));

    let output = append_video_to_prepared_jpeg(&primary, &video).unwrap();
    assert!(append_video_to_prepared_jpeg(&output.bytes, &video).is_err());
}

/// End-to-end A/B container integration using task A's public JPEG assembler.
/// The first static assembly measures the final gain-map JPEG length (which is
/// independent of primary XMP length); B then generates authoritative motion
/// XMP and appends the verified Apple video at A's exact second-image end.
#[test]
fn jpeg_motion_photo_joint_task_a_dual_image_end_to_end() {
    use xdremux_core::iso21496::build_iso_metadata;
    use xdremux_core::jpeg_export::{
        assemble_hdr_jpeg, encode_jpeg, index_dual_layer_jpeg, StaticJpegMetadata,
    };

    let (still, video) = valid_pair(SyntheticMovieSpec::default());
    let pair = verify_apple_pair(&still, &video).unwrap();

    let primary_rgb: Vec<u8> = (0..16 * 16)
        .flat_map(|index| [(index % 251) as u8, 80, 200 - (index % 113) as u8])
        .collect();
    let gain_luma: Vec<u8> = (0..8 * 8).map(|index| (96 + index % 64) as u8).collect();
    let primary_jpeg = encode_jpeg(16, 16, 3, &primary_rgb).unwrap();
    let gain_jpeg = encode_jpeg(8, 8, 1, &gain_luma).unwrap();
    let iso = build_iso_metadata(2.0);

    let measured = assemble_hdr_jpeg(
        &primary_jpeg,
        &gain_jpeg,
        &iso,
        StaticJpegMetadata::default(),
    )
    .unwrap();
    let gainmap_len = measured.gain_map_len() as u64;
    let motion_xmp = google_jpeg_motion_xmp_for_video(&video, Some(gainmap_len)).unwrap();
    let assembled = assemble_hdr_jpeg(
        &primary_jpeg,
        &gain_jpeg,
        &iso,
        StaticJpegMetadata {
            xmp_packet: Some(&motion_xmp.xmp),
            ..StaticJpegMetadata::default()
        },
    )
    .unwrap();
    assert_eq!(assembled.gain_map_len() as u64, gainmap_len);

    let output = xdremux_core::motion_photo_export::export_google_jpeg_with_prepared_still_at(
        pair,
        &assembled.bytes,
        assembled.gain_map_range.end,
    )
    .unwrap();
    let asset = parse_motion_photo(&output.bytes).unwrap().unwrap();
    assert_eq!(
        asset
            .items
            .iter()
            .map(|item| item.semantic.as_str())
            .collect::<Vec<_>>(),
        vec!["Primary", "GainMap", "MotionPhoto"]
    );
    assert_eq!(asset.items[1].length, gainmap_len);
    assert_eq!(asset.items[2].length, video.len() as u64);
    assert_eq!(
        asset.presentation_timestamp_us,
        motion_xmp.presentation_timestamp_us
    );
    assert_eq!(
        &output.bytes[output.video_range.start as usize..output.video_range.end as usize],
        video.as_slice()
    );
    assert_eq!(output.video_range.end as usize, output.bytes.len());
    assert_eq!(
        output.video_range.start as usize,
        assembled.gain_map_range.end
    );

    // Task A's reader validates MPF offsets and both JPEG streams in the
    // prefix; the video remains outside every indexed image range.
    let jpeg_prefix = &output.bytes[..output.video_range.start as usize];
    let index = index_dual_layer_jpeg(jpeg_prefix).unwrap();
    assert_eq!(index.base.range, assembled.primary_range);
    assert_eq!(index.gain_map.range, assembled.gain_map_range);
    assert_eq!(index.gain_map.range.end, output.video_range.start as usize);
    xdremux_core::jpeg_decode::decode_jpeg_to_rgb(&jpeg_prefix[index.base.range.clone()]).unwrap();
    xdremux_core::jpeg_decode::decode_jpeg_to_gray(&jpeg_prefix[index.gain_map.range.clone()])
        .unwrap();
}

/// A/B offsets must remain correct as the primary XMP packet changes length:
/// MPF is written after XMP insertion, while the video starts after the final
/// JPEG EOI rather than at a length guessed before layout.
#[test]
fn jpeg_motion_photo_joint_task_a_variable_xmp_lengths_keep_offsets() {
    use xdremux_core::iso21496::build_iso_metadata;
    use xdremux_core::jpeg_export::{
        assemble_hdr_jpeg, encode_jpeg, index_dual_layer_jpeg, StaticJpegMetadata,
    };

    let (_still, video) = valid_pair(SyntheticMovieSpec::default());
    let primary_rgb = vec![128u8; 12 * 12 * 3];
    let gain_luma = vec![180u8; 6 * 6];
    let primary_jpeg = encode_jpeg(12, 12, 3, &primary_rgb).unwrap();
    let gain_jpeg = encode_jpeg(6, 6, 1, &gain_luma).unwrap();
    let iso = build_iso_metadata(2.0);
    let measured = assemble_hdr_jpeg(
        &primary_jpeg,
        &gain_jpeg,
        &iso,
        StaticJpegMetadata::default(),
    )
    .unwrap();
    let gainmap_len = measured.gain_map_len() as u64;
    let base_xmp = google_jpeg_motion_xmp_for_video(&video, Some(gainmap_len))
        .unwrap()
        .xmp;

    for filler_len in [0usize, 137, 4096] {
        let filler = format!("<!--{}-->", "x".repeat(filler_len));
        let xmp = String::from_utf8(base_xmp.clone())
            .unwrap()
            .replacen(
                "</rdf:Description>",
                &format!("{filler}</rdf:Description>"),
                1,
            )
            .into_bytes();
        assert_eq!(
            xmp.len() as isize - base_xmp.len() as isize,
            filler_len as isize + 7
        );
        let assembled = assemble_hdr_jpeg(
            &primary_jpeg,
            &gain_jpeg,
            &iso,
            StaticJpegMetadata {
                xmp_packet: Some(&xmp),
                ..StaticJpegMetadata::default()
            },
        )
        .unwrap();
        let output = append_video_to_prepared_jpeg_at(
            &assembled.bytes,
            &video,
            assembled.gain_map_range.end,
        )
        .unwrap();
        let jpeg_prefix = &output.bytes[..output.video_range.start as usize];
        let index = index_dual_layer_jpeg(jpeg_prefix).unwrap();
        let asset = parse_motion_photo(&output.bytes).unwrap().unwrap();
        assert_eq!(index.gain_map.range.end, output.video_range.start as usize);
        assert_eq!(asset.items[1].length, gainmap_len);
        assert_eq!(asset.items[2].length, video.len() as u64);
        assert_eq!(output.video_range.end as usize, output.bytes.len());
        assert_eq!(
            &output.bytes[output.video_range.start as usize..output.video_range.end as usize],
            video.as_slice()
        );
    }
}

#[test]
fn jpeg_append_rejects_wrong_primary_mime() {
    let (_still, video) = valid_pair(SyntheticMovieSpec::default());
    let xmp = google_jpeg_motion_xmp(None, "video/quicktime", video.len() as u64, None).unwrap();
    let text = String::from_utf8(xmp).unwrap();
    let corrupted = text.replacen("Item:Mime=\"image/jpeg\"", "Item:Mime=\"image/png\"", 1);
    let primary = synthetic_jpeg_with_xmp(corrupted.as_bytes(), 32);
    let error = append_video_to_prepared_jpeg(&primary, &video)
        .expect_err("wrong primary MIME must be rejected");
    assert!(error.contains("primary MIME"), "{error}");
}

#[test]
fn corrupt_jpeg_directory_length_is_rejected() {
    let (_still, video) = valid_pair(SyntheticMovieSpec::default());
    let xmp = google_jpeg_motion_xmp(None, "video/quicktime", video.len() as u64, None).unwrap();
    let primary = synthetic_jpeg_with_xmp(&xmp, 32);
    let output = append_video_to_prepared_jpeg(&primary, &video).unwrap();
    let old = video.len().to_string();
    let new = (video.len() + 1).to_string();
    assert_eq!(old.len(), new.len());
    let needle = format!("Item:Length=\"{old}\"");
    let replacement = format!("Item:Length=\"{new}\"");
    let position = output
        .bytes
        .windows(needle.len())
        .position(|window| window == needle.as_bytes())
        .expect("directory length in output");
    let mut corrupt = output.bytes.clone();
    corrupt[position..position + needle.len()].copy_from_slice(replacement.as_bytes());
    assert!(parse_motion_photo(&corrupt).is_err());
}

#[derive(Default)]
struct SampleBatchTallies {
    candidate_issues: usize,
    invalid_candidates: usize,
    examples: Vec<String>,
}

fn visit_sample_dirs_with_report(
    dir: &Path,
    pairs: &mut Vec<(PathBuf, PathBuf)>,
    max_pairs: usize,
    tallies: &mut SampleBatchTallies,
) {
    if pairs.len() >= max_pairs {
        return;
    }
    if let Ok(discovery) = discover_same_stem_pairs(dir) {
        tallies.candidate_issues += discovery.issues.len();
        for issue in &discovery.issues {
            if tallies.examples.len() < 5 {
                tallies
                    .examples
                    .push(format!("{}: {}", issue.stem, issue.reason));
            }
        }
        let validated = validate_pair_files(&discovery.candidates);
        tallies.invalid_candidates += validated.invalid.len();
        for invalid in &validated.invalid {
            if tallies.examples.len() < 5 {
                tallies.examples.push(format!(
                    "{}: {}",
                    invalid.still_path.display(),
                    invalid.reason
                ));
            }
        }
        pairs.extend(validated.valid);
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let mut directories = entries
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.is_dir())
        .collect::<Vec<_>>();
    directories.sort();
    for path in directories {
        if pairs.len() >= max_pairs {
            return;
        }
        visit_sample_dirs_with_report(&path, pairs, max_pairs, tallies);
    }
}

fn visit_sample_dirs(dir: &Path, pairs: &mut Vec<(PathBuf, PathBuf)>, max_pairs: usize) {
    let mut tallies = SampleBatchTallies::default();
    visit_sample_dirs_with_report(dir, pairs, max_pairs, &mut tallies);
}

/// Prefer the three canonical iPhone directories named by the task plan when
/// the caller passes the shared source root.  A custom fixture directory still
/// works as a fallback.
fn live_sample_roots(root: &Path) -> (Vec<PathBuf>, bool) {
    let canonical = [
        "iphone-live-3715",
        "iphone-outdoor-live",
        "iphone-18-pro-live",
    ]
    .into_iter()
    .map(|name| root.join(name))
    .filter(|path| path.is_dir())
    .collect::<Vec<_>>();
    if canonical.is_empty() {
        (vec![root.to_path_buf()], false)
    } else {
        let complete = canonical.len() == 3;
        (canonical, complete)
    }
}

fn ffmpeg_primary_frame_md5(path: &Path) -> Option<String> {
    let output = std::process::Command::new("ffmpeg")
        .args([
            "-v",
            "error",
            "-i",
            path.to_str()?,
            "-frames:v",
            "1",
            "-f",
            "framemd5",
            "-",
        ])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let stdout = String::from_utf8(output.stdout).ok()?;
    stdout
        .lines()
        .filter(|line| !line.starts_with('#'))
        .filter_map(|line| line.rsplit(',').next().map(str::trim))
        .filter(|field| field.len() == 32 && field.bytes().all(|byte| byte.is_ascii_hexdigit()))
        .last()
        .map(str::to_string)
}

fn count_occurrences(data: &[u8], needle: &[u8]) -> usize {
    data.windows(needle.len())
        .filter(|window| *window == needle)
        .count()
}

/// Functional regression over real iPhone Live Photos when the private local
/// corpus is available.  The corpus is intentionally outside Git; set
/// XDREMUX_LIVE_SAMPLE_DIR to opt in.  This exercises real Apple timed
/// metadata, HEIF item layouts, XMP merging and byte-identical video remuxing.
#[test]
#[ignore = "private real Apple corpus; set XDREMUX_LIVE_SAMPLE_DIR"]
fn real_iphone_live_photo_samples_export_when_corpus_is_available() {
    let Some(root) = std::env::var_os("XDREMUX_LIVE_SAMPLE_DIR") else {
        eprintln!("XDREMUX_LIVE_SAMPLE_DIR not set; skipping real-sample regression");
        return;
    };
    let root = PathBuf::from(root);
    if !root.is_dir() {
        eprintln!("{} is not a directory; skipping", root.display());
        return;
    }
    let mut pairs = Vec::new();
    let mut batch_tallies = SampleBatchTallies::default();
    let (sample_roots, canonical_corpus) = live_sample_roots(&root);
    for sample_root in &sample_roots {
        visit_sample_dirs_with_report(sample_root, &mut pairs, 64, &mut batch_tallies);
    }
    assert!(
        !pairs.is_empty(),
        "no valid real Apple Live Photo pairs found"
    );
    if canonical_corpus {
        assert_eq!(pairs.len(), 20, "canonical iPhone corpus pair count");
    }
    if canonical_corpus && pairs.len() >= 2 {
        // Swapping the videos of two real same-stem pairs must never produce a
        // fallback/nearest-neighbor pairing.
        let first_still = fs::read(&pairs[0].0).unwrap();
        let second_video = fs::read(&pairs[1].1).unwrap();
        let error = verify_apple_pair(&first_still, &second_video)
            .expect_err("swapped real Live Photo videos must not validate");
        assert!(
            error.contains("identifiers do not match"),
            "unexpected swapped-pair error: {error}"
        );
    }
    let pair_count = pairs.len();
    let mut known_timestamps = 0usize;
    let mut external_decode_comparisons = 0usize;
    let mut hdr_marker_inputs = 0usize;
    for (still_path, video_path) in pairs {
        let still = fs::read(&still_path).unwrap();
        let video = fs::read(&video_path).unwrap();
        let pair = verify_apple_pair(&still, &video)
            .unwrap_or_else(|error| panic!("{}: {error}", still_path.display()));
        let export = export_google_heic(pair)
            .unwrap_or_else(|error| panic!("{}: {error}", still_path.display()));
        assert_eq!(
            &export.bytes[export.video_range.start as usize..export.video_range.end as usize],
            video.as_slice(),
            "{}",
            still_path.display()
        );
        assert_eq!(
            read_still_content_identifier(&export.bytes).as_deref(),
            read_still_content_identifier(&still).as_deref(),
            "{}: Live Photo content identifier changed",
            still_path.display()
        );
        let asset = parse_motion_photo(&export.bytes)
            .unwrap()
            .expect("real-sample output parses as Motion Photo");
        assert_eq!(asset.items[0].mime, "image/heic");
        assert_eq!(asset.items[0].padding, 8);
        assert_eq!(asset.items[1].semantic, "MotionPhoto");
        assert_eq!(asset.items[1].length, video.len() as u64);
        assert_eq!(
            asset.presentation_timestamp_us,
            export.presentation_timestamp_us
        );
        known_timestamps += usize::from(export.presentation_timestamp_us.is_some());
        hdr_marker_inputs += usize::from(count_occurrences(&still, b"HDRGainMapVersion") > 0);
        let mpvd_count = top_level_boxes(&export.bytes)
            .iter()
            .filter(|entry| entry.2 == *b"mpvd")
            .count();
        assert_eq!(mpvd_count, 1);
        let independent_dir = tempdir("real-independent-decode");
        let independent_output = independent_dir.join("motion.heic");
        fs::write(&independent_output, &export.bytes).unwrap();
        if let (Some(source_hash), Some(output_hash)) = (
            ffmpeg_primary_frame_md5(&still_path),
            ffmpeg_primary_frame_md5(&independent_output),
        ) {
            assert_eq!(
                output_hash,
                source_hash,
                "{}: external decoder primary pixels changed",
                still_path.display()
            );
            external_decode_comparisons += 1;
        }
        let motion_count = export
            .bytes
            .windows(b"GCamera:MotionPhoto=\"1\"".len())
            .filter(|window| *window == b"GCamera:MotionPhoto=\"1\"")
            .count();
        assert_eq!(motion_count, 1, "{}", still_path.display());
        let output_meta = xdremux_core::isobmff::parse_source_meta(&export.bytes)
            .unwrap_or_else(|error| panic!("{}: {error}", still_path.display()));
        let xmp_id = export.xmp_item_id.expect("HEIC XMP item id");
        assert!(
            output_meta.refs.iter().any(|reference| {
                reference.rtype == "cdsc"
                    && reference.from == xmp_id
                    && reference.to.contains(&output_meta.primary_id)
            }),
            "{}: new motion XMP is not associated with the primary image",
            still_path.display()
        );
        // Apple's auxiliary HDR/semantic-matte XMP packets are unrelated metadata
        // and must survive even though the new primary motion packet is separate.
        for needle in [
            &b"HDRGainMapVersion"[..],
            b"HDRGainMapHeadroom",
            b"semanticSegmentationMatte",
        ] {
            assert!(
                count_occurrences(&export.bytes, needle) >= count_occurrences(&still, needle),
                "{}: lost unrelated XMP marker {}",
                still_path.display(),
                String::from_utf8_lossy(needle)
            );
        }
    }
    if canonical_corpus {
        assert!(
            hdr_marker_inputs > 0,
            "canonical corpus must non-vacuously cover HDR XMP payload preservation"
        );
    }
    eprintln!(
        "real Apple corpus: {pair_count} pairs exported, {known_timestamps} with embedded cover timestamps, {external_decode_comparisons} external decoder comparisons, {hdr_marker_inputs} inputs with HDR gain-map XMP markers"
    );
    eprintln!(
        "real Apple batch: {} unpaired/ambiguous candidate groups, {} invalid identifier candidates; examples: {}",
        batch_tallies.candidate_issues,
        batch_tallies.invalid_candidates,
        if batch_tallies.examples.is_empty() {
            "none".to_string()
        } else {
            batch_tallies.examples.join(" | ")
        }
    );
}

/// Real A+B integration over the private iPhone corpus.  This uses task A's
/// real HEIF decode/encode path to obtain actual compressed JPEG layers, then
/// reassembles those same layers with B-owned motion XMP and appends the
/// byte-identical Apple video outside MPF.
#[test]
#[ignore = "private real Apple corpus and task-A JPEG implementation; set XDREMUX_LIVE_SAMPLE_DIR"]
fn real_iphone_joint_hdr_jpeg_motion_photo_when_corpus_is_available() {
    use xdremux_core::jpeg_export::{
        assemble_hdr_jpeg, export_static_hdr_jpeg_from_heif, index_dual_layer_jpeg,
        strip_assembly_owned_segments, StaticJpegMetadata,
    };

    let Some(root) = std::env::var_os("XDREMUX_LIVE_SAMPLE_DIR") else {
        eprintln!("XDREMUX_LIVE_SAMPLE_DIR not set; skipping real A+B regression");
        return;
    };
    let root = PathBuf::from(root);
    if !root.is_dir() {
        eprintln!("{} is not a directory; skipping", root.display());
        return;
    }
    let mut pairs = Vec::new();
    let (sample_roots, canonical_corpus) = live_sample_roots(&root);
    for sample_root in &sample_roots {
        visit_sample_dirs(sample_root, &mut pairs, 64);
    }
    assert!(
        !pairs.is_empty(),
        "no valid real Apple Live Photo pairs found"
    );
    if canonical_corpus {
        assert_eq!(pairs.len(), 20, "canonical iPhone corpus pair count");
    }

    let mut attempts = Vec::new();
    for (still_path, video_path) in pairs {
        let still = fs::read(&still_path).unwrap();
        let video = fs::read(&video_path).unwrap();
        let pair = match verify_apple_pair(&still, &video) {
            Ok(pair) => pair,
            Err(error) => {
                attempts.push(format!("{}: pair: {error}", still_path.display()));
                continue;
            }
        };
        let static_export = match export_static_hdr_jpeg_from_heif(&still) {
            Ok(export) => export,
            Err(error) => {
                attempts.push(format!(
                    "{}: static HDR JPEG: {error}",
                    still_path.display()
                ));
                continue;
            }
        };
        let result = (|| -> Result<String, String> {
            let base_owned = static_export.bytes[static_export.primary_range.clone()].to_vec();
            let gain_owned = static_export.bytes[static_export.gain_map_range.clone()].to_vec();
            let stripped_base = strip_assembly_owned_segments(&base_owned)?;
            let stripped_gain = strip_assembly_owned_segments(&gain_owned)?;
            let measured = assemble_hdr_jpeg(
                &stripped_base,
                &stripped_gain,
                &static_export.iso_metadata,
                StaticJpegMetadata::default(),
            )?;
            let gainmap_len = measured.gain_map_len() as u64;
            let motion_xmp = google_jpeg_motion_xmp_for_video(&video, Some(gainmap_len))?;
            let assembled = assemble_hdr_jpeg(
                &stripped_base,
                &stripped_gain,
                &static_export.iso_metadata,
                StaticJpegMetadata {
                    xmp_packet: Some(&motion_xmp.xmp),
                    ..StaticJpegMetadata::default()
                },
            )?;
            if assembled.gain_map_len() as u64 != gainmap_len {
                return Err("gain-map length changed after primary XMP insertion".into());
            }
            let output =
                xdremux_core::motion_photo_export::export_google_jpeg_with_prepared_still_at(
                    pair,
                    &assembled.bytes,
                    assembled.gain_map_range.end,
                )?;
            let asset =
                parse_motion_photo(&output.bytes)?.ok_or("joint output is not a Motion Photo")?;
            if asset
                .items
                .iter()
                .map(|item| item.semantic.as_str())
                .collect::<Vec<_>>()
                != ["Primary", "GainMap", "MotionPhoto"]
            {
                return Err(format!(
                    "unexpected joint directory order: {:?}",
                    asset.items
                ));
            }
            if asset.items[1].length != gainmap_len || asset.items[2].length != video.len() as u64 {
                return Err("joint directory lengths do not match MPF/video".into());
            }
            if output.video_range.end as usize != output.bytes.len()
                || output.video_range.start as usize != assembled.gain_map_range.end
            {
                return Err("video is not exactly outside MPF at EOF".into());
            }
            if output.bytes[output.video_range.start as usize..output.video_range.end as usize]
                != video
            {
                return Err("joint embedded video is not byte-identical".into());
            }
            let jpeg_prefix = &output.bytes[..output.video_range.start as usize];
            let index = index_dual_layer_jpeg(jpeg_prefix)?;
            if index.mp.entries[1].image_size as u64 != gainmap_len {
                return Err("MPF gain-map length disagrees with motion directory".into());
            }
            let uhdr = xdremux_core::uhdr_jpeg::parse(&output.bytes)?
                .ok_or("HDR JPEG reader did not recognize the joint output")?;
            if uhdr.gainmap_jpeg != jpeg_prefix[index.gain_map.range.clone()] {
                return Err("HDR JPEG reader extracted a different gain-map JPEG".into());
            }
            xdremux_core::jpeg_decode::decode_jpeg_to_rgb(&jpeg_prefix[index.base.range.clone()])
                .map_err(|error| error.to_string())?;
            xdremux_core::jpeg_decode::decode_jpeg_to_gray(
                &jpeg_prefix[index.gain_map.range.clone()],
            )
            .map_err(|error| error.to_string())?;
            Ok(format!(
                "{} bytes, video {:?}, timestamp {:?}",
                output.bytes.len(),
                output.video_range,
                output.presentation_timestamp_us
            ))
        })();
        match result {
            Ok(summary) => {
                eprintln!(
                    "real A+B joint output from {}: {summary}",
                    still_path.display()
                );
                return;
            }
            Err(error) => attempts.push(format!("{}: joint: {error}", still_path.display())),
        }
    }
    panic!(
        "no real A+B HDR JPEG Motion Photo succeeded:\n{}",
        attempts.join("\n")
    );
}

fn iso_live_still(dir: &Path) -> PathBuf {
    let base_still = fixture_still();
    let apple_iso_path = dir.join("IMG_ISO.HEIC");
    let mut meta_floats = vec![0.0f32; 36];
    meta_floats[0] = 3.0;
    meta_floats[33] = 4.0;
    let mask: Vec<u8> = (0..32 * 32).map(|i| ((i * 7) % 256) as u8).collect();
    xdremux_core::isobmff_write::write_lhdr_iso_output(
        &base_still,
        &mask,
        32,
        32,
        &meta_floats,
        4.0,
        xdremux_core::exif::OppoCompat::Off,
        xdremux_core::container::OppoCameraTail::Off,
        apple_iso_path.to_str().unwrap(),
    )
    .expect("build Apple-mode ISO HDR Live Photo still");
    apple_iso_path
}

#[test]
fn google_heic_pipeline_upgrades_iso_hdr_still_to_oppo_ready_and_compacts_idat_xmp() {
    let dir = tempdir("iso-hdr-google-heic");
    let apple_iso_path = iso_live_still(&dir);
    let apple_iso_bytes = fs::read(&apple_iso_path).unwrap();
    assert!(
        !xdremux_core::isobmff_write::iso_heic_is_oppo_ready(&apple_iso_bytes),
        "input still is Apple-mode monochrome ISO HDR"
    );
    assert_eq!(
        read_still_content_identifier(&apple_iso_bytes).as_deref(),
        Some(CONTENT_ID),
        "Apple ContentIdentifier survived into ISO HDR still"
    );

    let video = synthetic_movie(&SyntheticMovieSpec::default());
    let movie_path = dir.join("IMG_ISO.MOV");
    fs::write(&movie_path, &video).unwrap();
    let out_path = dir.join("IMG_ISO_MP.heic");

    let report = xdremux_core::pipeline::export_google_motion_photo(
        apple_iso_path.to_str().unwrap(),
        movie_path.to_str().unwrap(),
        out_path.to_str().unwrap(),
        "google-heic",
    );
    assert_eq!(report["success"], true, "{report}");
    assert_eq!(report["container"], "google-heic");

    let out_bytes = fs::read(&out_path).unwrap();
    let asset = parse_motion_photo(&out_bytes)
        .expect("parse motion photo")
        .expect("recognized as Motion Photo");
    assert_eq!(asset.source_kind, "androidHeifMotionPhotoV1");
    assert_eq!(
        &out_bytes[asset.video_range.start as usize..asset.video_range.end as usize],
        video.as_slice()
    );
    let still_part = &out_bytes[..asset.still_range.end as usize];
    assert!(
        xdremux_core::isobmff_write::iso_heic_is_oppo_ready(still_part),
        "google-heic still must be upgraded to OPPO-ready 3ch 4:2:0 + 142B tmap + Exif oplus_536870912"
    );
    assert!(
        existing_pair_is_valid(still_part, &video),
        "Apple ContentIdentifier must survive the OPPO upgrade and Motion Photo export"
    );

    // Re-exporting an already OPPO-ready ISO HDR still (whose XMP lives in idat)
    // must also succeed without re-encoding or failing on idat XMP compaction.
    let oppo_still_path = dir.join("IMG_OPPO.HEIC");
    let (oppo_still_bytes, _) = xdremux_core::isobmff_write::write_iso_oppo_compat_bytes(
        &apple_iso_bytes,
        xdremux_core::exif::OppoCompat::On,
    )
    .expect("upgrade still directly");
    assert!(xdremux_core::isobmff_write::iso_heic_is_oppo_ready(
        &oppo_still_bytes
    ));
    fs::write(&oppo_still_path, &oppo_still_bytes).unwrap();
    let out_path_2 = dir.join("IMG_OPPO_MP.heic");
    let report2 = xdremux_core::pipeline::export_google_motion_photo(
        oppo_still_path.to_str().unwrap(),
        movie_path.to_str().unwrap(),
        out_path_2.to_str().unwrap(),
        "google-heic",
    );
    assert_eq!(report2["success"], true, "{report2}");
    let out_bytes_2 = fs::read(&out_path_2).unwrap();
    let asset2 = parse_motion_photo(&out_bytes_2)
        .expect("parse motion photo 2")
        .expect("recognized as Motion Photo 2");
    assert!(xdremux_core::isobmff_write::iso_heic_is_oppo_ready(
        &out_bytes_2[..asset2.still_range.end as usize]
    ));

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn google_heic_pipeline_reexports_previous_iso_motion_photo() {
    let dir = tempdir("iso-hdr-google-heic-reexport");
    let apple_iso_path = iso_live_still(&dir);
    let video = synthetic_movie(&SyntheticMovieSpec::default());
    let movie_path = dir.join("IMG_ISO.MOV");
    fs::write(&movie_path, &video).unwrap();
    let first_path = dir.join("IMG_ISO_MP.heic");
    let first = xdremux_core::pipeline::export_google_motion_photo(
        apple_iso_path.to_str().unwrap(),
        movie_path.to_str().unwrap(),
        first_path.to_str().unwrap(),
        "google-heic",
    );
    assert_eq!(first["success"], true, "{first}");
    let first_bytes = fs::read(&first_path).unwrap();
    let first_asset = parse_motion_photo(&first_bytes).unwrap().unwrap();
    assert_eq!(
        first_bytes
            .windows(4)
            .filter(|window| *window == b"mpvd")
            .count(),
        1
    );

    let again_path = dir.join("IMG_ISO_AGAIN_MP.heic");
    let again = xdremux_core::pipeline::export_google_motion_photo(
        first_path.to_str().unwrap(),
        movie_path.to_str().unwrap(),
        again_path.to_str().unwrap(),
        "google-heic",
    );
    assert_eq!(again["success"], true, "{again}");
    let again_bytes = fs::read(&again_path).unwrap();
    let again_asset = parse_motion_photo(&again_bytes)
        .expect("re-exported Motion Photo parses")
        .expect("re-exported file is a Motion Photo");
    assert_eq!(again_asset.source_kind, "androidHeifMotionPhotoV1");
    assert_eq!(
        again_bytes
            .windows(4)
            .filter(|window| *window == b"mpvd")
            .count(),
        1,
        "re-export must keep exactly one mpvd"
    );
    assert_eq!(
        &again_bytes[again_asset.video_range.start as usize..again_asset.video_range.end as usize],
        video.as_slice()
    );
    let still_part = &again_bytes[..again_asset.still_range.end as usize];
    assert!(xdremux_core::isobmff_write::iso_heic_is_oppo_ready(
        still_part
    ));
    assert!(existing_pair_is_valid(still_part, &video));
    assert_eq!(
        read_still_content_identifier(still_part),
        read_still_content_identifier(&first_bytes[..first_asset.still_range.end as usize])
    );
    assert_eq!(
        again_bytes
            .windows(b"GCamera:MotionPhoto=\"1\"".len())
            .filter(|window| *window == b"GCamera:MotionPhoto=\"1\"")
            .count(),
        1
    );

    let _ = fs::remove_dir_all(&dir);
}

#[test]
#[ignore = "needs XDREMUX_ISO_LIVE_STILL and XDREMUX_ISO_LIVE_MOVIE"]
fn iphone_google_heic_reexport_keeps_one_mpvd_and_pairing() {
    let still_path = std::env::var("XDREMUX_ISO_LIVE_STILL")
        .expect("set XDREMUX_ISO_LIVE_STILL to the iPhone Live Photo still");
    let movie_path = std::env::var("XDREMUX_ISO_LIVE_MOVIE")
        .expect("set XDREMUX_ISO_LIVE_MOVIE to the paired iPhone MOV");
    let still = fs::read(&still_path).unwrap();
    let video = fs::read(&movie_path).unwrap();
    let dir = tempdir("iphone-google-heic-reexport");
    let first_path = dir.join("first_MP.heic");
    let first = xdremux_core::pipeline::export_google_motion_photo(
        &still_path,
        &movie_path,
        first_path.to_str().unwrap(),
        "google-heic",
    );
    assert_eq!(first["success"], true, "{first}");
    let again_path = dir.join("again_MP.heic");
    let again = xdremux_core::pipeline::export_google_motion_photo(
        first_path.to_str().unwrap(),
        &movie_path,
        again_path.to_str().unwrap(),
        "google-heic",
    );
    assert_eq!(again["success"], true, "{again}");
    let again_bytes = fs::read(&again_path).unwrap();
    let asset = parse_motion_photo(&again_bytes).unwrap().unwrap();
    assert_eq!(
        again_bytes
            .windows(4)
            .filter(|window| *window == b"mpvd")
            .count(),
        1
    );
    assert_eq!(
        &again_bytes[asset.video_range.start as usize..asset.video_range.end as usize],
        video.as_slice()
    );
    let still_part = &again_bytes[..asset.still_range.end as usize];
    assert!(xdremux_core::isobmff_write::iso_heic_is_oppo_ready(
        still_part
    ));
    assert!(existing_pair_is_valid(still_part, &video));
    assert_eq!(fs::read(&still_path).unwrap(), still);
    let _ = fs::remove_dir_all(&dir);
}

fn apple_iso_live_pair(dir: &Path) -> (PathBuf, PathBuf, Vec<u8>) {
    let apple_iso_path = iso_live_still(dir);
    let video = synthetic_movie(&SyntheticMovieSpec::default());
    let movie_path = dir.join("IMG_ISO.MOV");
    fs::write(&movie_path, &video).unwrap();
    (apple_iso_path, movie_path, video)
}

#[test]
fn legacy_google_heic_is_readable_but_not_the_upgraded_product() {
    let dir = tempdir("legacy-google-heic-verify");
    let (still_path, movie_path, video) = apple_iso_live_pair(&dir);
    let still = fs::read(&still_path).unwrap();
    let pair = verify_apple_pair(&still, &video).unwrap();
    let legacy = export_google_heic(pair).expect("legacy google-heic export");
    let legacy_path = dir.join("legacy_MP.heic");
    fs::write(&legacy_path, &legacy.bytes).unwrap();

    let asset = parse_motion_photo(&legacy.bytes)
        .expect("legacy Motion Photo parses")
        .expect("legacy file is a Motion Photo");
    assert_eq!(asset.source_kind, "androidHeifMotionPhotoV1");
    let still_part = &legacy.bytes[..asset.still_range.end as usize];
    assert!(
        !xdremux_core::isobmff_write::iso_heic_is_oppo_ready(still_part),
        "legacy export keeps the Apple-mode ISO still"
    );
    assert!(
        !xdremux_core::pipeline::verify_google_motion_photo_bytes(&legacy.bytes, "google-heic"),
        "an ISO HDR google-heic that still needs the OPPO upgrade is not reusable"
    );

    let upgraded_path = dir.join("upgraded_MP.heic");
    let report = xdremux_core::pipeline::export_google_motion_photo(
        still_path.to_str().unwrap(),
        movie_path.to_str().unwrap(),
        upgraded_path.to_str().unwrap(),
        "google-heic",
    );
    assert_eq!(report["success"], true, "{report}");
    let upgraded = fs::read(&upgraded_path).unwrap();
    assert!(xdremux_core::pipeline::verify_google_motion_photo_bytes(
        &upgraded,
        "google-heic"
    ));

    let jpeg_path = dir.join("pair_MP.jpg");
    let jpeg = xdremux_core::pipeline::export_google_motion_photo(
        still_path.to_str().unwrap(),
        movie_path.to_str().unwrap(),
        jpeg_path.to_str().unwrap(),
        "google-jpeg",
    );
    assert_eq!(jpeg["success"], true, "{jpeg}");
    let jpeg_bytes = fs::read(&jpeg_path).unwrap();
    assert!(xdremux_core::pipeline::verify_google_motion_photo_bytes(
        &jpeg_bytes,
        "google-jpeg"
    ));

    let _ = fs::remove_dir_all(&dir);
}

/// Writes a previous-entry Google HEIC for Flutter reuse tests.
/// No-ops unless the three fixture paths are set.
#[test]
fn legacy_google_heic_fixture_writer() {
    let (Ok(still), Ok(movie), Ok(out)) = (
        std::env::var("XDREMUX_LEGACY_GOOGLE_STILL"),
        std::env::var("XDREMUX_LEGACY_GOOGLE_MOVIE"),
        std::env::var("XDREMUX_LEGACY_GOOGLE_OUT"),
    ) else {
        return;
    };
    let still_bytes = fs::read(&still).expect("legacy still");
    let video = fs::read(&movie).expect("legacy movie");
    let pair = verify_apple_pair(&still_bytes, &video).expect("legacy pair");
    let export = export_google_heic(pair).expect("legacy google-heic");
    fs::write(&out, export.bytes).expect("write legacy google-heic");
}

fn embedded_jpeg(timestamp: Option<i64>, oppo: bool) -> (Vec<u8>, Vec<u8>) {
    let video = synthetic_movie(&SyntheticMovieSpec::default());
    let mut xmp = String::from_utf8(
        google_jpeg_motion_xmp(None, "video/quicktime", video.len() as u64, timestamp).unwrap(),
    )
    .unwrap();
    xmp = xmp.replacen(
        "<rdf:Description ",
        r#"<rdf:Description xmlns:dc="http://purl.org/dc/elements/1.1/" dc:title="A &amp; B" "#,
        1,
    );
    if oppo {
        xmp = xmp.replacen(
            "<rdf:Description ",
            r#"<rdf:Description xmlns:OpCamera="http://ns.oplus.com/photos/1.0/camera/" OpCamera:MotionPhotoOwner="oplus" OpCamera:VideoLength="9" OpCamera:MotionPhotoPrimaryPresentationTimestampUs="99" "#,
            1,
        );
    }
    let mut jpeg = synthetic_jpeg_with_xmp(xmp.as_bytes(), 64);
    jpeg.extend_from_slice(&video);
    (jpeg, video)
}

#[test]
fn android_album_targets_keep_source_time_video_and_only_requested_vendor_fields() {
    use xdremux_core::pipeline::{plan_output, run_pipeline};
    let dir = tempdir("embedded-targets");
    let src = dir.join("capture.jpg");
    let (source, video) = embedded_jpeg(Some(0), true);
    fs::write(&src, &source).unwrap();
    let mut standard = None;
    for target in [
        "android-standard",
        "standard",
        "google",
        "oppo",
        "xiaomi",
        "samsung",
    ] {
        let request = serde_json::json!({"androidMotionTarget":target}).to_string();
        let path = dir.join(format!("{target}_MP.jpg"));
        let plan = plan_output(src.to_str().unwrap(), &request);
        assert_eq!(plan["output"]["fileName"], "capture_MP.jpg", "{plan}");
        let result = run_pipeline(src.to_str().unwrap(), path.to_str().unwrap(), &request, 0);
        assert_eq!(result["success"], true, "{result}");
        assert_eq!(result["motion"], plan["motion"]);
        assert_eq!(result["motion"]["presentationTimestampUs"], 0);
        let bytes = fs::read(&path).unwrap();
        let asset = parse_motion_photo(&bytes).unwrap().unwrap();
        assert_eq!(asset.presentation_timestamp_us, Some(0));
        assert_eq!(&bytes[asset.video_range.start as usize..], video);
        let xmp = String::from_utf8_lossy(&bytes[..asset.video_range.start as usize]);
        assert!(xmp.contains("GCamera:MotionPhotoVersion=\"1\""));
        assert!(xmp.contains(r#"dc:title="A &amp; B""#));
        assert_eq!(xmp.contains("OpCamera:MotionPhotoOwner"), target == "oppo");
        if target == "oppo" {
            assert!(xmp.contains(&format!("OpCamera:VideoLength=\"{}\"", video.len())));
            assert!(xmp.contains("OpCamera:MotionPhotoPrimaryPresentationTimestampUs=\"0\""));
        } else {
            assert_eq!(&bytes, standard.get_or_insert_with(|| bytes.clone()));
        }
        let next = dir.join("redo").join(format!("{target}_MP.jpg"));
        let result = run_pipeline(path.to_str().unwrap(), next.to_str().unwrap(), &request, 0);
        assert_eq!(result["success"], true, "{result}");
        assert_eq!(bytes, fs::read(next).unwrap());
    }
    assert_eq!(fs::read(src).unwrap(), source);
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn android_vivo_cover_and_extinfo_round_trip_without_changing_the_movie() {
    use xdremux_core::pipeline::{plan_output, run_pipeline};
    let dir = tempdir("vivo-combined");
    let cfg = r#"{"androidMotionTarget":"vivo"}"#;
    for (n, pts, frame) in [(1, Some(1_333_944), 40), (2, None, 0)] {
        let src = dir.join(format!("source{n}.jpg"));
        let (source, video) = embedded_jpeg(pts, true);
        fs::write(&src, &source).unwrap();
        let path = dir.join(format!("vivo{n}_MP.jpg"));
        let input = src.to_str().unwrap();
        let out = path.to_str().unwrap();
        let plan = plan_output(input, cfg);
        assert_eq!(plan["motion"]["layout"], "vivo-combined");
        assert_eq!(plan["motion"]["vivoImageTime"], frame);
        let result = run_pipeline(input, out, cfg, 0);
        assert_eq!(result["motion"], plan["motion"], "{result}");
        assert_eq!(result["mode"], "vivo-combined");
        let bytes = fs::read(&path).unwrap();
        let asset = parse_motion_photo(&bytes).unwrap().unwrap();
        assert_eq!(asset.presentation_timestamp_us, pts);
        let start = asset.video_range.start as usize;
        assert_eq!(&bytes[start..], video);
        let xmp = String::from_utf8_lossy(&bytes[..start]);
        assert!(xmp.contains("VCamera:VMotionPhotoVersion=\"1\""));
        assert!(!xmp.contains("VMotionPhotoSource") && !xmp.contains("OpCamera:"));
        assert_eq!(&bytes[start - 58..start - 47], b"cameralbum!");
        let len = u32::from_be_bytes(bytes[start - 62..start - 58].try_into().unwrap()) as usize;
        let json_at = start - 62 - len;
        assert_eq!(&bytes[json_at - 6..json_at], b"\xff\xd9vivo");
        let json: serde_json::Value = serde_json::from_slice(&bytes[json_at..start - 62]).unwrap();
        assert_eq!(json["com.android.camera.imageTime"], frame);
        let redo = dir.join(format!("redo{n}_MP.jpg"));
        let redone = run_pipeline(out, redo.to_str().unwrap(), cfg, 0);
        assert_eq!(redone["success"], true, "{redone}");
        assert_eq!(fs::read(&redo).unwrap(), bytes);
        let standard = dir.join(format!("standard{n}_MP.jpg"));
        let receipt = run_pipeline(
            out,
            standard.to_str().unwrap(),
            r#"{"androidMotionTarget":"android-standard"}"#,
            0,
        );
        assert_eq!(
            receipt["motion"]["omittedResources"],
            serde_json::json!(["vivoExtInfo"])
        );
        let converted = fs::read(standard).unwrap();
        assert!(converted.ends_with(&video));
        assert!(!converted.windows(11).any(|w| w == b"cameralbum!"));
    }
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn android_huawei_and_honor_require_separate_fallback_and_lossy_consent() {
    use xdremux_core::pipeline::{plan_output, run_pipeline};
    let dir = tempdir("gallery-consent");
    let src = dir.join("capture.heic");
    fs::write(&src, export_default_heic().2.bytes).unwrap();
    let input = src.to_str().unwrap();
    for target in ["huawei", "honor"] {
        let dst = dir.join(format!("{target}_MP.jpg"));
        let mut options = serde_json::json!({"androidMotionTarget":target,"motionFormat":"jpeg"});
        for (allow_fallback, allow_lossy, reason) in
            [(false, true, "--allow-fallback"), (true, false, "lossy")]
        {
            options["allowMotionFallback"] = allow_fallback.into();
            options["allowLossy"] = allow_lossy.into();
            let cfg = options.to_string();
            let plan = plan_output(input, &cfg);
            assert_eq!(plan["convertible"], false);
            assert!(
                plan["convertError"].as_str().unwrap().contains(reason),
                "{plan}"
            );
            assert_eq!(
                run_pipeline(input, dst.to_str().unwrap(), &cfg, 0)["success"],
                false
            );
            assert!(!dst.exists());
        }
        options["allowLossy"] = true.into();
        let plan = plan_output(input, &options.to_string());
        assert_eq!(plan["output"]["lossy"], true);
        assert_eq!(plan["motion"]["target"], target);
        assert_eq!(plan["motion"]["effectiveTarget"], "android-standard");
        assert_eq!(plan["motion"]["requiresFallbackConfirmation"], true);
    }
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn android_huawei_preserves_native_heic_and_distinguishes_embedded_mpvd() {
    use xdremux_core::pipeline::{plan_output, run_pipeline};
    let dir = tempdir("huawei-native");
    let src = dir.join("harmony.heic");
    let mut movie = synthetic_movie(&SyntheticMovieSpec {
        major_brand: b"mp42",
        content_id: None,
        ..Default::default()
    });
    let keys = full_box(
        b"keys",
        0,
        0,
        &[
            2u32.to_be_bytes().to_vec(),
            make_box(b"mdta", b"com.openharmony.covertime"),
            make_box(b"mdta", b"com.openharmony.videoId"),
        ]
        .concat(),
    );
    let item = |id: u32, value: &[u8]| {
        make_box(
            &id.to_be_bytes(),
            &make_box(b"data", &[&[0; 8][..], value].concat()),
        )
    };
    let items = make_box(
        b"ilst",
        &[item(1, &1234.5f32.to_be_bytes()), item(2, b"5678")].concat(),
    );
    let meta = full_box(b"meta", 0, 0, &[keys, items].concat());
    let moov = movie.windows(4).rposition(|k| k == b"moov").unwrap() - 4;
    movie.extend_from_slice(&meta);
    let size = (movie.len() - moov) as u32;
    movie[moov..moov + 4].copy_from_slice(&size.to_be_bytes());
    let bytes = [fixture_still(), movie.clone(), b"v6_f27".to_vec()].concat();
    fs::write(&src, &bytes).unwrap();
    let input = src.to_str().unwrap();
    let original = dir.join("same_MP.heic");
    let native = r#"{"androidMotionTarget":"huawei"}"#;
    let plan = plan_output(input, native);
    assert_eq!(plan["motion"]["layout"], "openharmony-original", "{plan}");
    assert_eq!(plan["motion"]["requiresFallbackConfirmation"], false);
    let result = run_pipeline(input, original.to_str().unwrap(), native, 0);
    assert_eq!(plan["motion"], result["motion"], "{result}");
    assert_eq!(result["mode"], "openharmony-original");
    assert_eq!(fs::read(original).unwrap(), bytes);
    let standard = dir.join("samsung_MP.heic");
    let out = standard.to_str().unwrap();
    let report = run_pipeline(input, out, r#"{"androidMotionTarget":"samsung"}"#, 0);
    assert_eq!(report["success"], true, "{report}");
    assert_eq!(
        report["motion"]["omittedResources"],
        serde_json::json!(["huaweiTrailer"])
    );
    let output = fs::read(&standard).unwrap();
    let parsed = parse_motion_photo(&output).unwrap().unwrap();
    assert_eq!(parsed.source_kind, "androidHeifMotionPhotoV1");
    assert_eq!(parsed.presentation_timestamp_us, Some(1_234_500));
    assert!(output.ends_with(&movie));
    assert_eq!(plan_output(out, native)["convertible"], false);
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn android_target_does_not_fabricate_timestamps_or_camera_identity() {
    use xdremux_core::pipeline::{plan_output, run_pipeline};
    let dir = tempdir("embedded-unknown");
    let src = dir.join("unknown.jpg");
    let path = dir.join("unknown_MP.jpg");
    fs::write(&src, embedded_jpeg(None, false).0).unwrap();
    let input = src.to_str().unwrap();
    let out = path.to_str().unwrap();
    let xiaomi = r#"{"androidMotionTarget":"xiaomi"}"#;
    assert_eq!(plan_output(input, xiaomi)["convertible"], false);
    assert_eq!(run_pipeline(input, out, xiaomi, 0)["success"], false);
    assert!(!path.exists());
    let oppo = r#"{"androidMotionTarget":"oppo"}"#;
    let result = run_pipeline(input, out, oppo, 0);
    assert_eq!(result["success"], true, "{result}");
    let bytes = fs::read(path).unwrap();
    assert!(!bytes.windows(9).any(|w| w == b"OpCamera:"));
    assert_eq!(
        parse_motion_photo(&bytes)
            .unwrap()
            .unwrap()
            .presentation_timestamp_us,
        None
    );
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn android_refuses_lost_or_misidentified_gain_before_writing() {
    use xdremux_core::pipeline::{plan_output, run_pipeline};
    let dir = tempdir("embedded-mismatched-gain");
    let video = synthetic_movie(&SyntheticMovieSpec::default());
    let gain = synthetic_jpeg_with_xmp(b"", 32);
    let src = dir.join("source.jpg");
    let out = dir.join("source_MP.jpg");
    let request = r#"{"androidMotionTarget":"xiaomi"}"#;
    for (semantic, length, present) in [
        ("GainMap", Some(gain.len()), false),
        ("GainMap", Some(gain.len() + 1), true),
        ("Depth", Some(gain.len()), true),
        ("GainMap", None, true),
    ] {
        let xmp = google_jpeg_motion_xmp(
            length.map(|n| n as u64),
            "video/quicktime",
            video.len() as u64,
            Some(0),
        )
        .unwrap();
        let xmp = String::from_utf8(xmp).unwrap().replace("GainMap", semantic);
        let mut jpeg = synthetic_jpeg_with_xmp(xmp.as_bytes(), 64);
        if present {
            jpeg.extend_from_slice(&gain);
        }
        jpeg.extend_from_slice(&video);
        fs::write(&src, &jpeg).unwrap();
        let plan = plan_output(src.to_str().unwrap(), request);
        let result = run_pipeline(src.to_str().unwrap(), out.to_str().unwrap(), request, 0);
        assert_eq!(plan["convertible"], false, "{plan}");
        assert_eq!(result["success"], false, "{result}");
        assert_eq!(fs::read(&src).unwrap(), jpeg);
        assert!(!out.exists());
    }
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn android_container_is_independent_and_failure_preserves_inputs_and_outputs() {
    use xdremux_core::pipeline::{plan_output, run_pipeline};
    let dir = tempdir("embedded-heic");
    let src = dir.join("source_MP.heic");
    let (_, video, original) = export_default_heic();
    fs::write(&src, &original.bytes).unwrap();
    let input = src.to_str().unwrap();
    let path = dir.join("next_MP.heic");
    let out = path.to_str().unwrap();
    let apple = r#"{"androidMotionTarget":"oppo","motionFormat":"heic"}"#;
    let plan = plan_output(input, apple);
    assert_eq!(plan["output"]["fileName"], "source_MP.heic");
    assert_eq!(plan["motion"]["effectiveTarget"], "android-standard");
    let jpeg = r#"{"androidMotionTarget":"xiaomi","motionFormat":"jpeg"}"#;
    assert_eq!(plan_output(input, jpeg)["convertible"], false);
    assert_eq!(run_pipeline(input, input, apple, 0)["success"], false);
    let handle = xdremux_core::progress::begin_progress();
    xdremux_core::progress::cancel(handle);
    assert_eq!(run_pipeline(input, out, apple, handle)["cancelled"], true);
    assert!(!path.exists());
    fs::write(&path, b"KEEP").unwrap();
    assert_eq!(run_pipeline(input, out, apple, 0)["success"], false);
    assert_eq!(fs::read(&path).unwrap(), b"KEEP");
    fs::remove_file(&path).unwrap();
    let result = run_pipeline(input, out, apple, 0);
    assert_eq!(result["success"], true, "{result}");
    let bytes = fs::read(&path).unwrap();
    assert!(bytes.ends_with(&video));
    assert_eq!(
        parse_motion_photo(&bytes)
            .unwrap()
            .unwrap()
            .presentation_timestamp_us,
        original.presentation_timestamp_us
    );
    assert_eq!(fs::read(src).unwrap(), original.bytes);
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn android_jpeg_uses_the_heic_gain_graph_even_without_a_gainmap_directory_entry() {
    use xdremux_core::jpeg_export::index_dual_layer_jpeg;
    use xdremux_core::pipeline::{plan_output, run_pipeline};
    let dir = tempdir("android-jpeg-still");
    let hdr = fs::read(iso_live_still(&dir)).unwrap();
    let video = synthetic_movie(&SyntheticMovieSpec::default());
    for (name, still, has_gain) in [("hdr", hdr, true), ("sdr", fixture_still(), false)] {
        let source = export_google_heic(verify_apple_pair(&still, &video).unwrap()).unwrap();
        let original = parse_motion_photo(&source.bytes).unwrap().unwrap();
        assert_eq!(original.items.len(), 2);
        let src = dir.join(format!("{name}.heic"));
        fs::write(&src, &source.bytes).unwrap();
        let input = src.to_str().unwrap();
        let mut gain = None;
        for quality in [73, 95] {
            let cfg = serde_json::json!({"androidMotionTarget":"oppo","motionFormat":"jpeg",
                "allowLossy":true,"jpegQuality":quality})
            .to_string();
            let plan = plan_output(input, &cfg);
            assert_eq!(plan["motion"]["jpegGainMap"], has_gain, "{plan}");
            assert_eq!(plan["output"]["lossy"], true);
            let dst = dir.join(format!("{name}-{quality}_MP.jpg"));
            let result = run_pipeline(input, dst.to_str().unwrap(), &cfg, 0);
            assert_eq!(result["success"], true, "{result}");
            assert_eq!(result["motion"], plan["motion"]);
            assert_eq!(result["jpegQuality"], quality);
            let bytes = fs::read(dst).unwrap();
            let decoded = parse_motion_photo(&bytes).unwrap().unwrap();
            assert_eq!(
                decoded.presentation_timestamp_us,
                original.presentation_timestamp_us
            );
            assert_eq!(&bytes[decoded.video_range.start as usize..], video);
            let prefix = &bytes[..decoded.video_range.start as usize];
            if has_gain {
                let index = index_dual_layer_jpeg(prefix).unwrap();
                assert!(index.base_has_iso_declaration && index.gain_map_has_iso_parameters);
                assert_eq!(decoded.items[1].semantic, "GainMap");
                assert_eq!(decoded.items[1].length as usize, index.gain_map.range.len());
                let map = prefix[index.gain_map.range].to_vec();
                if let Some(previous) = gain.replace(map.clone()) {
                    assert_eq!(previous, map, "the gain map keeps at least quality 95");
                }
            } else {
                assert_eq!(decoded.items.len(), 2);
                let primary = xdremux_core::jpeg_export::scan_jpeg_image_at(prefix, 0).unwrap();
                assert_eq!(primary.range.end, prefix.len());
            }
        }
    }
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn android_incompatible_tone_maps_are_rejected_before_jpeg_export() {
    use xdremux_core::isobmff::{find_idat_box, parse_source_meta};
    use xdremux_core::pipeline::{plan_output, run_pipeline};
    let dir = tempdir("android-invalid-tmap");
    let still = fs::read(iso_live_still(&dir)).unwrap();
    let video = synthetic_movie(&SyntheticMovieSpec::default());
    let mut bytes = export_google_heic(verify_apple_pair(&still, &video).unwrap())
        .unwrap()
        .bytes;
    let meta = parse_source_meta(&bytes).unwrap();
    let tmap = meta.items.iter().find(|item| item.itype == "tmap").unwrap();
    let entry = meta
        .iloc_entries
        .iter()
        .find(|e| e.item_id == tmap.item_id)
        .unwrap();
    let base = if entry.construction_method == 1 {
        find_idat_box(&bytes).unwrap().data_start
    } else {
        0
    };
    let start = base + entry.extents[0].0 as usize;
    let src = dir.join("input.heic");
    let dst = dir.join("input_MP.jpg");
    let cfg = r#"{"androidMotionTarget":"samsung","motionFormat":"jpeg","allowLossy":true}"#;
    let assert_refused = |bytes: &[u8], reason: &str| {
        fs::write(&src, bytes).unwrap();
        let plan = plan_output(src.to_str().unwrap(), cfg);
        assert_eq!(plan["convertible"], false, "{plan}");
        assert!(
            plan["convertError"].as_str().unwrap().contains(reason),
            "{plan}"
        );
        let result = run_pipeline(src.to_str().unwrap(), dst.to_str().unwrap(), cfg, 0);
        assert_eq!(result["success"], false, "{result}");
        assert_eq!(result["errorMessage"], plan["convertError"]);
        assert!(!dst.exists());
    };
    // One HEIF version byte precedes the ISO version pair and flags.
    bytes[start + 5] &= !0x40;
    assert_refused(&bytes, "alternate gain application color space");
    bytes[start] = 127;
    assert_refused(&bytes, "tmap");
    fs::remove_dir_all(dir).unwrap();
}

#[test]
#[ignore = "set XDREMUX_ANDROID_MOTION_FIXTURES to the 1.5 real motion-photo folders"]
fn android_samsung_heic_keeps_iso_gain_video_and_portrait_geometry_in_motion_jpeg() {
    use xdremux_core::jpeg_export::{index_dual_layer_jpeg, ISO_GAIN_MAP_APP2_IDENTIFIER};
    use xdremux_core::pipeline::{plan_output, run_pipeline};
    let fixtures = PathBuf::from(std::env::var_os("XDREMUX_ANDROID_MOTION_FIXTURES").unwrap());
    let dir = tempdir("samsung-hdr-jpeg");
    for (id, target) in [("01", "android-standard"), ("02", "vivo")] {
        let src = fixtures.join(format!("samsung/heif-ultrahdr-{id}.heic"));
        let source = fs::read(&src).unwrap();
        let original = parse_motion_photo(&source).unwrap().unwrap();
        let video = primary_video_range(&source, &original);
        let out = dir.join(format!("{id}_MP.jpg"));
        let cfg = serde_json::json!({"androidMotionTarget":target,"motionFormat":"jpeg","allowLossy":true,"jpegQuality":90}).to_string();
        let plan = plan_output(src.to_str().unwrap(), &cfg);
        assert_eq!(plan["motion"]["jpegGainMap"], true, "{plan}");
        assert_eq!(
            plan["motion"]["omittedResources"],
            serde_json::json!(["samsungSEF", "samsungAutoPlayVideo"])
        );
        let result = run_pipeline(src.to_str().unwrap(), out.to_str().unwrap(), &cfg, 0);
        assert_eq!(result["success"], true, "{result}");
        assert_eq!(result["motion"], plan["motion"]);
        let bytes = fs::read(out).unwrap();
        let asset = parse_motion_photo(&bytes).unwrap().unwrap();
        assert_eq!(
            asset.presentation_timestamp_us,
            original.presentation_timestamp_us
        );
        assert_eq!(
            &bytes[asset.video_range.start as usize..],
            &source[video.start as usize..video.end as usize]
        );
        let base = xdremux_core::jpeg_export::scan_jpeg_image_at(&bytes, 0).unwrap();
        let end = base.range.end + asset.items[1].length as usize;
        let index = index_dual_layer_jpeg(&bytes[..end]).unwrap();
        assert_eq!(
            (index.base.frame.width, index.base.frame.height),
            (3000, 4000)
        );
        assert_eq!(
            (index.gain_map.frame.width, index.gain_map.frame.height),
            (750, 1000)
        );
        assert!(index.base_has_icc && index.base_has_iso_declaration);
        let parameters = index
            .gain_map
            .segments
            .iter()
            .find_map(|s| bytes[s.payload.clone()].strip_prefix(ISO_GAIN_MAP_APP2_IDENTIFIER))
            .unwrap();
        assert!(source.windows(parameters.len()).any(|b| b == parameters));
        if target == "vivo" {
            assert!(bytes[end..asset.video_range.start as usize].starts_with(b"vivo"));
            assert!(index.base.segments.iter().any(|s| s.marker == 0xe1
                && String::from_utf8_lossy(&bytes[s.payload.clone()])
                    .contains("VCamera:VMotionPhotoVersion")));
        } else {
            assert_eq!(end, asset.video_range.start as usize);
        }
        // Stop at Exif APP1 so SOF cannot mask stale orientation or dimensions.
        let exif = index
            .base
            .segments
            .iter()
            .find(|s| s.marker == 0xe1 && bytes[s.payload.clone()].starts_with(b"Exif\0\0"))
            .unwrap();
        let details = xdremux_core::photo_details::inspect_photo_details_from_bytes(
            &bytes[..exif.payload.end],
        );
        assert_eq!((details.width, details.height), (Some(3000), Some(4000)));
    }
    fs::remove_dir_all(dir).unwrap();
}

#[test]
#[ignore = "set XDREMUX_ANDROID_MOTION_FIXTURES to the 1.5 real motion-photo folders"]
fn android_real_vendor_motion_photo_matrix() {
    use xdremux_core::pipeline::{plan_output, run_pipeline};
    let fixtures = PathBuf::from(std::env::var_os("XDREMUX_ANDROID_MOTION_FIXTURES").unwrap());
    let dir = tempdir("embedded-matrix");
    let mut count = 0;
    for brand in ["oppo", "xiaomi", "samsung", "vivo"] {
        for file in fs::read_dir(fixtures.join(brand)).unwrap() {
            let src = file.unwrap().path();
            let input = src.to_str().unwrap();
            if !matches!(
                src.extension().and_then(|s| s.to_str()),
                Some("heic" | "jpg")
            ) || input.contains("duplicate")
            {
                continue;
            }
            let source = fs::read(&src).unwrap();
            let asset = parse_motion_photo(&source).unwrap().unwrap();
            let start = asset.video_range.start as usize;
            let len = xdremux_core::motion_photo::standalone_bmff_length(
                &source[start..asset.video_range.end as usize],
            )
            .unwrap();
            for target in [
                "android-standard",
                "oppo",
                "xiaomi",
                "vivo",
                "samsung",
                "huawei",
                "honor",
            ] {
                let fallback = matches!(target, "huawei" | "honor");
                let cfg = serde_json::json!({"androidMotionTarget":target,"allowMotionFallback":fallback}).to_string();
                let plan = plan_output(input, &cfg);
                assert_eq!(plan["convertible"], true, "{input}: {plan}");
                let name = plan["output"]["fileName"].as_str().unwrap();
                let out = dir.join(target).join(name);
                let result = run_pipeline(input, out.to_str().unwrap(), &cfg, 0);
                assert_eq!(result["success"], true, "{input}: {result}");
                let receipt = &result["motion"];
                assert_eq!(receipt, &plan["motion"]);
                assert_eq!(receipt["target"], target);
                assert_eq!(receipt["requiresFallbackConfirmation"], fallback);
                assert_eq!(receipt["videoBytes"], len);
                let bytes = fs::read(&out).unwrap();
                let computed = parse_motion_photo(&bytes).unwrap().unwrap();
                assert_eq!(
                    asset.presentation_timestamp_us,
                    computed.presentation_timestamp_us
                );
                assert!(
                    &source[start..start + len] == &bytes[computed.video_range.start as usize..],
                    "{input} → {target} changed the primary movie"
                );
                if target == "vivo" && brand == "vivo" {
                    assert_eq!(receipt["layout"], "vivo-original");
                    assert_eq!(result["mode"], "vivo-original");
                    assert!(source == bytes, "{input} must pass through unchanged");
                } else if target == "vivo" && input.ends_with(".jpg") {
                    assert_eq!(receipt["layout"], "vivo-combined");
                    let time = asset.presentation_timestamp_us.unwrap();
                    assert_eq!(receipt["vivoImageTime"], (time * 30 + 500_000) / 1_000_000);
                    let gain = |items: &[xdremux_core::motion_photo::MotionPhotoItem]| {
                        items
                            .iter()
                            .find(|item| item.semantic == "GainMap")
                            .map(|item| item.length)
                    };
                    assert_eq!(gain(&asset.items), gain(&computed.items));
                } else if fallback || target == "samsung" || input.ends_with(".heic") {
                    assert_eq!(receipt["layout"], "android-standard");
                    assert_eq!(
                        receipt["effectiveTarget"],
                        if target == "samsung" {
                            "samsung"
                        } else {
                            "android-standard"
                        }
                    );
                    if input.ends_with(".heic") {
                        assert_eq!(
                            &bytes[computed.video_range.start as usize - 4
                                ..computed.video_range.start as usize],
                            b"mpvd"
                        );
                    }
                }
                if brand == "samsung" {
                    assert_eq!(
                        receipt["omittedResources"],
                        serde_json::json!(["samsungSEF", "samsungAutoPlayVideo"])
                    );
                    assert!(!bytes.ends_with(b"SEFT"));
                }
                let next = dir.join("next").join(target).join(name);
                assert_eq!(
                    run_pipeline(out.to_str().unwrap(), next.to_str().unwrap(), &cfg, 0)["success"],
                    true
                );
                assert!(
                    fs::read(next).unwrap() == bytes,
                    "non-idempotent {input} → {target}"
                );
                count += 1;
            }
        }
    }
    assert!(
        count >= 84,
        "real matrix requires all twelve distinct inputs"
    );
    fs::remove_dir_all(dir).unwrap();
}
