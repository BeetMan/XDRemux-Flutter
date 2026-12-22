use super::*;
use crate::linear_thumbnail::MovieLinearThumbnail;
use crate::live_photo::sample_pts_seconds;
use crate::motion_photo_export::media_pts_to_movie_timeline_us;

const CID: &str = "01234567-89AB-4DEF-8DEF-0123456789AB";

fn styles(texture: bool) -> StillStyles {
    StillStyles {
        tone_curve: (0..516u32).map(|i| i as u8).collect(),
        baseline_exposure: 4.0,
        key5: 2,
        h: 0.5,
        texture: texture.then(|| StillTexture {
            preset: "Standard".into(),
            port_type: "PortTypeBack".into(),
            hardware_model: "iPhone 18 Pro".into(),
            people_data_version: 3,
        }),
    }
}

/// Paired MOV with an audio-less 3-frame portrait (90° matrix) video track.
fn paired_movie() -> Vec<u8> {
    paired_movie_with_timing(&[], &[], 90_000, 60)
}

fn paired_movie_with_timing(
    timing: &[u8],
    edits: &[u8],
    media_scale: u32,
    duration: u32,
) -> Vec<u8> {
    let mut mvhd = Vec::new();
    for v in [0u32, 0, 600, duration, 0x0001_0000] {
        mvhd.extend_from_slice(&v.to_be_bytes());
    }
    mvhd.extend_from_slice(&[0u8; 76]); // volume..next_track_id
    let mvhd = full_box(b"mvhd", 0, 0, &mvhd);

    let mut tkhd = Vec::new();
    for v in [0u32, 0, 1, 0, duration] {
        tkhd.extend_from_slice(&v.to_be_bytes());
    }
    tkhd.extend_from_slice(&[0u8; 16]);
    for v in [0i32, 0x10000, 0, -0x10000, 0, 0, 0, 0, 0x4000_0000] {
        tkhd.extend_from_slice(&v.to_be_bytes());
    }
    tkhd.extend_from_slice(&(1728u32 << 16).to_be_bytes());
    tkhd.extend_from_slice(&(1296u32 << 16).to_be_bytes());
    let tkhd = full_box(b"tkhd", 0, 0x0f, &tkhd);
    let mut mdhd = Vec::new();
    for v in [0u32, 0, media_scale, media_scale / 10] {
        mdhd.extend_from_slice(&v.to_be_bytes());
    }
    mdhd.extend_from_slice(&[0x55, 0xC4, 0, 0]);
    let mdhd = full_box(b"mdhd", 0, 0, &mdhd);
    let hdlr = handler_box(b"mhlr", b"vide", 0, b"VideoHandle");
    let entry = hvc1_entry(1728, 1296, &[1, 2, 3], (9, 18, 9), None);
    let mut stts = 1u32.to_be_bytes().to_vec();
    stts.extend_from_slice(&3u32.to_be_bytes());
    stts.extend_from_slice(&(media_scale / 30).to_be_bytes());
    let mut stsd = 1u32.to_be_bytes().to_vec();
    stsd.extend_from_slice(&entry);
    let stbl = make_box(
        b"stbl",
        &[
            full_box(b"stsd", 0, 0, &stsd),
            full_box(b"stts", 0, 0, &stts),
            timing.to_vec(),
        ]
        .concat(),
    );
    let minf = make_box(b"minf", &stbl);
    let mdia = make_box(b"mdia", &[mdhd, hdlr, minf].concat());
    let trak = make_box(b"trak", &[tkhd, edits.to_vec(), mdia].concat());
    let moov = make_box(b"moov", &[mvhd, trak].concat());
    let mut source = make_box(b"ftyp", b"qt  \0\0\0\0qt  ");
    source.extend_from_slice(&make_box(b"mdat", b"VIDEO-SAMPLES"));
    source.extend_from_slice(&moov);
    crate::live_photo::write_live_photo_movie(&source, CID, 0.05, None).expect("pair")
}

fn fake_thumbnail(
    seen: &std::cell::Cell<Option<(u32, u32, u32)>>,
) -> impl FnOnce(u32, u32, u32) -> Result<MovieLinearThumbnail, String> + '_ {
    move |turns, width, height| {
        seen.set(Some((turns, width, height)));
        Ok(MovieLinearThumbnail {
            sample: b"\0\0\0\x04THMB".to_vec(),
            hvcc: vec![1, 2, 3],
            width,
            height,
            bit_depth: 10,
        })
    }
}

fn attach_still(
    mov: &[u8],
    styles: &StillStyles,
    level: MovieStyleLevel,
    thumbnail: impl FnOnce(u32, u32, u32) -> Result<MovieLinearThumbnail, String>,
) -> Result<Vec<u8>, String> {
    attach_with(mov, styles, level, |video, _, w, h| {
        let thumbnail = thumbnail((4 - video.display_cw_quarter_turns()) % 4, w, h)?;
        Ok(StyleFrames::from_still(
            thumbnail,
            styles,
            level,
            video.durations.len(),
        ))
    })
}

fn moov_of(mov: &[u8]) -> &[u8] {
    let top = scan_boxes(mov, 0, mov.len()).unwrap();
    let b = top.iter().find(|b| &b.kind == b"moov").unwrap();
    &mov[b.offset..b.end()]
}

fn traks(moov: &[u8]) -> Vec<MovBox> {
    scan_boxes(moov, 8, moov.len())
        .unwrap()
        .into_iter()
        .filter(|b| &b.kind == b"trak")
        .collect()
}

fn contains(hay: &[u8], needle: &[u8]) -> bool {
    hay.windows(needle.len()).any(|w| w == needle)
}

/// First chunk offset of a track (every companion uses a single chunk).
fn chunk_offset(moov: &[u8], trak: &MovBox) -> usize {
    let mdia = direct_child(moov, trak, b"mdia").unwrap();
    let minf = direct_child(moov, &mdia, b"minf").unwrap();
    let stbl = direct_child(moov, &minf, b"stbl").unwrap();
    let stco = direct_child(moov, &stbl, b"stco").unwrap();
    let at = stco.payload_offset() + 8;
    u32::from_be_bytes(moov[at..at + 4].try_into().unwrap()) as usize
}

#[test]
fn variable_size_companion_samples_follow_presentation_timing() {
    let mov = paired_movie();
    let styles = styles(false);
    let packets = [b"first".to_vec(), b"2".to_vec(), b"last".to_vec()];
    let out = attach_with(&mov, &styles, MovieStyleLevel::Info, |video, _, _, _| {
        video.durations = vec![2_700, 3_300, 3_000];
        video.first_frame_offset = 250;
        Ok(StyleFrames {
            thumbnails: TrackSamples::individual(packets.clone()),
            hvcc: vec![1, 2, 3],
            matrix: 9,
            info: Some(TrackSamples::individual(
                packets.iter().map(|p| mebx_sample(p)),
            )),
        })
    })
    .unwrap();

    let moov = moov_of(&out);
    let tracks = traks(moov);
    for (track, samples) in [
        (&tracks[2], packets.to_vec()),
        (&tracks[4], packets.iter().map(|p| mebx_sample(p)).collect()),
    ] {
        let mdia = direct_child(moov, track, b"mdia").unwrap();
        let minf = direct_child(moov, &mdia, b"minf").unwrap();
        let stbl = direct_child(moov, &minf, b"stbl").unwrap();
        let stsz = direct_child(moov, &stbl, b"stsz").unwrap();
        let words: Vec<usize> = moov[stsz.payload_offset() + 4..stsz.end()]
            .chunks_exact(4)
            .map(be)
            .collect();
        assert_eq!(
            words,
            [vec![0, 3], samples.iter().map(Vec::len).collect()].concat()
        );
        let at = chunk_offset(moov, track);
        let data = samples.concat();
        assert_eq!(&out[at..at + data.len()], &data);
        assert_eq!(
            sample_pts_seconds(moov, track).unwrap(),
            [250, 2_950, 6_250].map(|tick| tick as f64 / 90_000.0),
        );
    }
}

#[test]
fn level_parsing_and_order() {
    assert_eq!(
        MovieStyleLevel::parse("Thumbnail"),
        Some(MovieStyleLevel::Thumbnail)
    );
    assert_eq!(MovieStyleLevel::parse(" b "), Some(MovieStyleLevel::Info));
    assert_eq!(MovieStyleLevel::parse("full"), Some(MovieStyleLevel::Full));
    assert_eq!(MovieStyleLevel::parse("off"), Some(MovieStyleLevel::Off));
    assert_eq!(MovieStyleLevel::parse("bogus"), None);
    assert!(MovieStyleLevel::Off < MovieStyleLevel::Thumbnail);
    assert!(MovieStyleLevel::Info < MovieStyleLevel::Full);
}

#[test]
fn bplist_reader_round_trips_writer_output() {
    let mut w = BplistWriter::new();
    let mut entries = Vec::new();
    for (key, value) in [("0", w.add_int(16)), ("4", w.add_real(6.5))] {
        let k = w.add_str(key);
        entries.push((k, value));
    }
    let (k, v) = (w.add_str("3"), w.add_data(&[7u8; 516]));
    entries.push((k, v));
    let (k, v) = (w.add_str("2"), w.add_bool(true));
    entries.push((k, v));
    let (k, v) = (w.add_str("Preset"), w.add_str("Studio"));
    entries.push((k, v));
    let (k, v) = (w.add_str("list"), w.add_array(&[]));
    entries.push((k, v));
    let top = w.add_dict(&entries);
    let dict = parse_bplist_dict(&w.finish(top)).expect("parse");
    assert_eq!(lookup(&dict, "0"), Some(&PlistValue::Int(16)));
    assert_eq!(lookup(&dict, "4"), Some(&PlistValue::Real(6.5)));
    assert_eq!(lookup(&dict, "3"), Some(&PlistValue::Data(vec![7u8; 516])));
    assert_eq!(lookup(&dict, "2"), Some(&PlistValue::Bool(true)));
    assert_eq!(
        lookup(&dict, "Preset"),
        Some(&PlistValue::Str("Studio".into()))
    );
    assert_eq!(lookup(&dict, "list"), Some(&PlistValue::Other));
    assert!(parse_bplist_dict(b"not a plist at all, definitely not one").is_none());
}

#[test]
fn off_level_returns_movie_unchanged() {
    let mov = paired_movie();
    let seen = std::cell::Cell::new(None);
    let out = attach_still(
        &mov,
        &styles(true),
        MovieStyleLevel::Off,
        fake_thumbnail(&seen),
    )
    .unwrap();
    assert_eq!(out, mov);
    assert!(seen.get().is_none());
}

#[test]
fn thumbnail_level_adds_linear_thumbnail_track_only() {
    let mov = paired_movie();
    let seen = std::cell::Cell::new(None);
    let out = attach_still(
        &mov,
        &styles(true),
        MovieStyleLevel::Thumbnail,
        fake_thumbnail(&seen),
    )
    .unwrap();
    // Coded 1728×1296 landscape shown through a 90° CW matrix: the
    // display-oriented still rotates 3 CW turns back to coded geometry.
    assert_eq!(seen.get(), Some((3, 128, 96)));
    // Source samples and pairing survive.
    assert!(out.starts_with(&mov[..mov.len() - moov_of(&mov).len()]));
    assert_eq!(
        crate::live_photo::read_movie_content_identifier(&out).as_deref(),
        Some(CID)
    );

    let moov = moov_of(&out);
    let tracks = traks(moov);
    assert_eq!(
        tracks.len(),
        4,
        "video + still-image-time + thumbnail + live-photo-info"
    );
    let thumb = tracks[2];
    let raw = &moov[thumb.offset..thumb.end()];
    assert!(contains(raw, THUMBNAIL_TAG));
    assert!(contains(raw, b"auxv"));
    assert!(contains(raw, b"vmap\0\0\0\x01"));
    assert!(contains(raw, b"nclc\0\x09\0\x01\0\x09"));
    assert!(contains(raw, APPLE_LOG_TRANSFER));
    // One repeated sample per video frame, pointed at by the chunk offset.
    let at = chunk_offset(moov, &thumb);
    assert_eq!(&out[at..at + 24], b"\0\0\0\x04THMB".repeat(3).as_slice());
    assert!(!contains(moov, SMARTSTYLE_INFO_KEY));
    assert!(!contains(moov, b"smartstyle.bypassed"));
    // mvhd next_track_id follows the new track.
    let mvhd = direct_child(
        moov,
        &MovBox {
            offset: 0,
            size: moov.len(),
            kind: *b"moov",
            header_size: 8,
        },
        b"mvhd",
    )
    .unwrap();
    assert_eq!(&moov[mvhd.end() - 4..mvhd.end()], &5u32.to_be_bytes());
    // live-photo-info: native key atom with dims patched to the coded size,
    // one native no-face record per frame.
    let info = tracks[3];
    let raw = &moov[info.offset..info.end()];
    assert!(contains(
        raw,
        b"com.apple.quicktime.com.apple.quicktime.live-photo-info"
    ));
    let mut dims = b"dims".to_vec();
    dims.extend_from_slice(&1728u32.to_be_bytes());
    dims.extend_from_slice(&1296u32.to_be_bytes());
    assert!(contains(raw, &dims));
    let at = chunk_offset(moov, &info);
    assert_eq!(&out[at..at + 4], &144u32.to_be_bytes());
    assert_eq!(&out[at + 8..at + 144], LIVE_PHOTO_INFO_RECORD.as_slice());
}

#[test]
fn info_level_adds_smartstyle_track_and_movie_keys() {
    let mov = paired_movie();
    let seen = std::cell::Cell::new(None);
    let out = attach_still(
        &mov,
        &styles(true),
        MovieStyleLevel::Info,
        fake_thumbnail(&seen),
    )
    .unwrap();
    let moov = moov_of(&out);
    let tracks = traks(moov);
    assert_eq!(tracks.len(), 5);
    let info = tracks[4];
    let raw = &moov[info.offset..info.end()];
    assert!(contains(raw, SMARTSTYLE_INFO_KEY));
    assert!(contains(raw, b"cdsc\0\0\0\x01"));
    assert!(contains(raw, b"cdep\0\0\0\x01"));
    let at = chunk_offset(moov, &info);
    let size = u32::from_be_bytes(out[at..at + 4].try_into().unwrap()) as usize;
    assert_eq!(&out[at + 4..at + 8], &1u32.to_be_bytes());
    let dict = parse_bplist_dict(&out[at + 8..at + size]).expect("sample bplist");
    assert_eq!(lookup(&dict, "0"), Some(&PlistValue::Int(16)));
    assert_eq!(lookup(&dict, "4"), Some(&PlistValue::Real(4.0)));
    assert_eq!(lookup(&dict, "5"), Some(&PlistValue::Int(2)));
    assert_eq!(lookup(&dict, "h"), Some(&PlistValue::Real(0.5)));
    assert!(lookup(&dict, "b").is_none(), "b only rides on matte frames");
    assert!(matches!(lookup(&dict, "3"), Some(PlistValue::Data(d)) if d.len() == 516));
    for key in [
        "rendering-version",
        "tone",
        "color",
        "intensity",
        "bypassed",
        "cast",
    ] {
        assert!(
            contains(
                moov,
                format!("com.apple.quicktime.smartstyle.{key}").as_bytes()
            ),
            "{key}"
        );
    }
    assert!(!contains(moov, b"texturestyle"));
    assert_eq!(
        crate::live_photo::read_movie_content_identifier(&out).as_deref(),
        Some(CID)
    );
}

#[test]
fn full_level_adds_mattes_and_texture_style() {
    let mov = paired_movie();
    let seen = std::cell::Cell::new(None);
    let out = attach_still(
        &mov,
        &styles(true),
        MovieStyleLevel::Full,
        fake_thumbnail(&seen),
    )
    .unwrap();
    let moov = moov_of(&out);
    let tracks = traks(moov);
    assert_eq!(tracks.len(), 2 + 2 + 3 + 2);
    for tag in MATTE_TAGS {
        assert!(contains(moov, tag));
    }
    assert!(contains(moov, TEXTURESTYLE_INFO_KEY));
    assert!(contains(moov, b"com.apple.quicktime.texturestyle.preset"));
    let info = tracks[7];
    let at = chunk_offset(moov, &info);
    let size = u32::from_be_bytes(out[at..at + 4].try_into().unwrap()) as usize;
    let dict = parse_bplist_dict(&out[at + 8..at + size]).unwrap();
    assert_eq!(lookup(&dict, "b"), Some(&PlistValue::Real(0.0)));
    let texture = tracks[8];
    let at = chunk_offset(moov, &texture);
    let size = u32::from_be_bytes(out[at..at + 4].try_into().unwrap()) as usize;
    let dict = parse_bplist_dict(&out[at + 8..at + size]).unwrap();
    assert_eq!(
        lookup(&dict, "CaptureMode"),
        Some(&PlistValue::Str("LivePhoto".into()))
    );
    assert_eq!(
        lookup(&dict, "Preset"),
        Some(&PlistValue::Str("Standard".into()))
    );
}

#[test]
fn full_level_without_texture_skips_texture_track() {
    let mov = paired_movie();
    let seen = std::cell::Cell::new(None);
    let out = attach_still(
        &mov,
        &styles(false),
        MovieStyleLevel::Full,
        fake_thumbnail(&seen),
    )
    .unwrap();
    let moov = moov_of(&out);
    assert_eq!(traks(moov).len(), 2 + 2 + 3 + 1);
    assert!(!contains(moov, b"texturestyle"));
}

fn words(values: &[i32]) -> Vec<u8> {
    values.iter().flat_map(|v| v.to_be_bytes()).collect()
}

fn movie_pts_us(moov: &[u8], track: &MovBox) -> Vec<i64> {
    let mut pts: Vec<_> = sample_pts_units(moov, track)
        .unwrap()
        .into_iter()
        .filter_map(|time| media_pts_to_movie_timeline_us(moov, track, time.into()).unwrap())
        .collect();
    pts.sort_unstable();
    pts
}

#[test]
fn styles3_upgrade_matches_visible_video_pts_after_offset_and_trim() {
    let still = include_bytes!("../tests/fixtures/apple_live_flat_red.heic");
    let styled = crate::texture_styles::inject_texture_styles(still, 42).unwrap();
    let offset = full_box(b"ctts", 0, 0, &words(&[1, 3, 1800]));
    let trim = make_box(
        b"edts",
        &full_box(b"elst", 0, 0, &words(&[2, 20, -1, 65536, 40, 3000, 65536])),
    );
    for (timing, edits, expected) in [
        (&offset[..], &[][..], vec![20_000, 53_333, 86_667]),
        (&[][..], &trim[..], vec![33_333, 66_667]),
        (&offset[..], &trim[..], vec![53_333, 86_667]),
    ] {
        let seen = std::cell::Cell::new(None);
        let mov = attach_still(
            &paired_movie_with_timing(timing, edits, 90_000, 60),
            &styles(false),
            MovieStyleLevel::Info,
            fake_thumbnail(&seen),
        )
        .unwrap();
        let upgraded = complete_style_tracks(&mov, &styled, MovieStyleLevel::Full)
            .unwrap()
            .unwrap();
        let moov = moov_of(&upgraded);
        let tracks = traks(moov);
        let texture = tracks.last().unwrap();
        assert!(contains(
            &moov[texture.offset..texture.end()],
            TEXTURESTYLE_INFO_KEY
        ));
        assert_eq!(movie_pts_us(moov, &tracks[0]), expected);
        assert_eq!(movie_pts_us(moov, texture), expected);
        assert_eq!(
            sample_pts_units(moov, texture).unwrap().len(),
            expected.len()
        );
    }
}

#[test]
fn styles3_texture_track_follows_video_playback_rate() {
    let still = include_bytes!("../tests/fixtures/apple_live_flat_red.heic");
    let styled = crate::texture_styles::inject_texture_styles(still, 42).unwrap();
    for (scale, duration, rate, expected) in [
        (90_000, 60, 0x8000, vec![0, 66_667]),
        (90_000, 60, 0x18000, vec![0, 22_222, 44_444]),
        // A 30 Hz clock merges the last two samples at 1.5x. At 600 Hz a
        // cut at tick 27 can still round frame 3 (26 2/3) out of the edit.
        (30, 40, 0x18000, vec![0, 22_222, 44_444]),
        (600, 27, 0x18000, vec![0, 22_222, 44_444]),
    ] {
        let edits = make_box(
            b"edts",
            &full_box(b"elst", 0, 0, &words(&[1, duration, 0, rate])),
        );
        let seen = std::cell::Cell::new(None);
        let mov = attach_still(
            &paired_movie_with_timing(&[], &edits, scale, duration as u32),
            &styles(false),
            MovieStyleLevel::Info,
            fake_thumbnail(&seen),
        )
        .unwrap();
        let upgraded = complete_style_tracks(&mov, &styled, MovieStyleLevel::Full)
            .unwrap()
            .unwrap();
        let moov = moov_of(&upgraded);
        let tracks = traks(moov);
        assert_eq!(movie_pts_us(moov, tracks.last().unwrap()), expected);
    }
}

#[test]
fn styles3_upgrade_preserves_source_tracks_and_adds_texture_only_once() {
    // Native iPhone MOVs use a negative ctts v0 offset for B frames.
    let timing = [
        full_box(b"ctts", 0, 0, &words(&[3, 1, 0, 1, 3000, 1, -3000])),
        full_box(b"cslg", 0, 0, &words(&[3000, -3000, 3000, 0, 9000])),
    ]
    .concat();
    let seen = std::cell::Cell::new(None);
    let mov = attach_still(
        &paired_movie_with_timing(&timing, &[], 90_000, 60),
        &styles(false),
        MovieStyleLevel::Full,
        fake_thumbnail(&seen),
    )
    .unwrap();
    let still = include_bytes!("../tests/fixtures/apple_live_flat_red.heic");
    let still = crate::texture_styles::inject_uri_metadata_item(
        still,
        STYLES_URI,
        &crate::styles_native::build_style_metadata(),
    )
    .unwrap();
    assert!(complete_style_tracks(&mov, &still, MovieStyleLevel::Full)
        .unwrap()
        .is_none());
    let styled = crate::texture_styles::inject_texture_styles(&still, 42).unwrap();
    for level in [
        MovieStyleLevel::Off,
        MovieStyleLevel::Thumbnail,
        MovieStyleLevel::Info,
    ] {
        assert!(complete_style_tracks(&mov, &styled, level)
            .unwrap()
            .is_none());
    }

    let upgraded = complete_style_tracks(&mov, &styled, MovieStyleLevel::Full)
        .unwrap()
        .unwrap();
    let source = moov_of(&mov);
    let moov = moov_of(&upgraded);
    let original = traks(source);
    let tracks = traks(moov);
    assert_eq!(tracks.len(), original.len() + 1);
    assert!(upgraded.starts_with(&mov[..mov.len() - source.len()]));
    for (before, after) in original.iter().zip(&tracks) {
        assert_eq!(
            &source[before.offset..before.end()],
            &moov[after.offset..after.end()]
        );
    }
    let texture = tracks.last().unwrap();
    assert!(contains(
        &moov[texture.offset..texture.end()],
        TEXTURESTYLE_INFO_KEY
    ));
    assert_eq!(
        sample_pts_seconds(moov, &tracks[0]).unwrap(),
        [0.0, 2.0 / 30.0, 1.0 / 30.0]
    );
    assert_eq!(
        sample_pts_seconds(moov, texture).unwrap(),
        [0.0, 1.0 / 30.0, 2.0 / 30.0]
    );
    for key in ["rendering-version", "preset", "intensity", "grain"] {
        let name = format!("com.apple.quicktime.texturestyle.{key}");
        assert!(contains(moov, name.as_bytes()));
    }
    assert_eq!(
        crate::live_photo::read_movie_content_identifier(&upgraded).as_deref(),
        Some(CID)
    );
    assert!(
        complete_style_tracks(&upgraded, &styled, MovieStyleLevel::Full)
            .unwrap()
            .is_none()
    );
}

#[test]
fn second_attach_is_rejected() {
    let mov = paired_movie();
    let seen = std::cell::Cell::new(None);
    let once = attach_still(
        &mov,
        &styles(true),
        MovieStyleLevel::Thumbnail,
        fake_thumbnail(&seen),
    )
    .unwrap();
    let again = attach_still(
        &once,
        &styles(true),
        MovieStyleLevel::Thumbnail,
        fake_thumbnail(&seen),
    );
    assert!(again.is_err());
}
