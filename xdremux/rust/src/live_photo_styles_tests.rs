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
    attach_with(mov, styles, level, |video, _, w, h, _| {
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
    let out = attach_with(&mov, &styles, MovieStyleLevel::Info, |video, _, _, _, _| {
        video.durations = vec![2_700, 3_300, 3_000];
        video.first_frame_offset = 250;
        Ok(StyleFrames {
            thumbnails: TrackSamples::individual(packets.clone()),
            hvcc: vec![1, 2, 3],
            observations: fixed_synthetic_observations(3),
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
fn timeline_reports_poster_orientation_crop_and_identifier() {
    let mov = paired_movie();
    let timeline = movie_timeline(&mov).unwrap();
    assert_eq!(timeline.coded_width, 1728);
    assert_eq!(timeline.coded_height, 1296);
    assert_eq!(timeline.orientation_turns, 1);
    assert_eq!(timeline.frame_count, 3);
    assert!(timeline.poster_time_us.is_some(), "still-image-time marker");
    assert_eq!(timeline.content_identifier.as_deref(), Some(CID));
    // Video track plus the Apple still-image-time marker meta track.
    assert_eq!(timeline.companions.len(), 2);
    let handlers: Vec<[u8; 4]> = timeline.companions.iter().map(|c| c.handler).collect();
    assert!(handlers.contains(&*b"vide"));
    assert!(handlers.contains(&*b"meta"));
    let marker = timeline
        .companions
        .iter()
        .find(|c| c.handler == *b"meta")
        .and_then(|c| c.tag.as_deref());
    assert_eq!(
        marker,
        Some(b"com.apple.quicktime.still-image-time".as_slice())
    );
}

#[test]
fn timeline_marks_nonzero_start_and_last_frame() {
    // Leading empty edit of 100 movie ticks; the three visible frames start
    // after it. The leading edit and the last frame's duration survive.
    let edits = make_box(
        b"edts",
        &full_box(b"elst", 0, 0, &words(&[2, 100, -1, 65536, 500, 0, 65536])),
    );
    let mov = paired_movie_with_timing(&[], &edits, 90_000, 60);
    let timeline = movie_timeline(&mov).unwrap();
    assert_eq!(timeline.leading_edit, 100);
    assert_eq!(timeline.frame_count, 3);
    assert_eq!(timeline.durations.len(), 3);
    // Every displayed duration is positive; the tail reaches the edit end.
    assert!(timeline.durations.iter().all(|&d| d > 0));
}

/// Minimal synthetic MOV timing fixture for the µs timeline tests.
struct TimingFixture {
    movie_scale: u32,
    media_scale: u32,
    /// stts runs: (sample count, sample delta in media ticks).
    stts: Vec<(u32, u32)>,
    /// ctts runs: (sample count, signed composition offset in media ticks).
    ctts: Vec<(u32, i32)>,
    /// elst entries: (track duration in movie ticks, media time, media rate).
    elst: Vec<(u32, i32, u32)>,
}

const CW_90: [i32; 9] = [0, 0x10000, 0, -0x10000, 0, 0, 0, 0, 0x4000_0000];
const UPRIGHT: [i32; 9] = [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000];

fn build_fixture(f: &TimingFixture) -> Vec<u8> {
    build_video_fixture(f, (1728, 1296), CW_90, None)
}

fn build_video_fixture(
    f: &TimingFixture,
    (width, height): (u32, u32),
    matrix: [i32; 9],
    clap: Option<[i32; 8]>,
) -> Vec<u8> {
    let media_duration: u64 = f
        .stts
        .iter()
        .map(|&(n, delta)| u64::from(n) * u64::from(delta))
        .sum();
    let movie_duration: u32 = if f.elst.is_empty() {
        u32::try_from(
            (media_duration * u64::from(f.movie_scale) + u64::from(f.media_scale) / 2)
                / u64::from(f.media_scale),
        )
        .unwrap()
    } else {
        f.elst.iter().map(|(d, _, _)| *d).sum()
    };
    let mut mvhd = Vec::new();
    for v in [0u32, 0, f.movie_scale, movie_duration, 0x0001_0000] {
        mvhd.extend_from_slice(&v.to_be_bytes());
    }
    mvhd.extend_from_slice(&[0u8; 76]);
    let mvhd = full_box(b"mvhd", 0, 0, &mvhd);

    let mut tkhd = Vec::new();
    for v in [0u32, 0, 1, 0, movie_duration] {
        tkhd.extend_from_slice(&v.to_be_bytes());
    }
    tkhd.extend_from_slice(&[0u8; 16]);
    for v in matrix {
        tkhd.extend_from_slice(&v.to_be_bytes());
    }
    tkhd.extend_from_slice(&(width << 16).to_be_bytes());
    tkhd.extend_from_slice(&(height << 16).to_be_bytes());
    let tkhd = full_box(b"tkhd", 0, 0x0f, &tkhd);

    let mut mdhd = Vec::new();
    for v in [
        0u32,
        0,
        f.media_scale,
        u32::try_from(media_duration).unwrap(),
    ] {
        mdhd.extend_from_slice(&v.to_be_bytes());
    }
    mdhd.extend_from_slice(&[0x55, 0xC4, 0, 0]);
    let mdhd = full_box(b"mdhd", 0, 0, &mdhd);

    let hdlr = handler_box(b"mhlr", b"vide", 0, b"VideoHandle");
    let mut entry = hvc1_entry(width, height, &[1, 2, 3], (9, 18, 9), None);
    if let Some(values) = clap {
        entry.extend_from_slice(&make_box(b"clap", &words(&values)));
        entry.extend_from_slice(&[0; 4]); // QuickTime extension terminator
        let len = entry.len() as u32;
        entry[..4].copy_from_slice(&len.to_be_bytes());
    }

    let mut stts = (f.stts.len() as u32).to_be_bytes().to_vec();
    for (count, delta) in &f.stts {
        stts.extend_from_slice(&count.to_be_bytes());
        stts.extend_from_slice(&delta.to_be_bytes());
    }
    let mut stsd = 1u32.to_be_bytes().to_vec();
    stsd.extend_from_slice(&entry);
    let mut stbl_children = vec![
        full_box(b"stsd", 0, 0, &stsd),
        full_box(b"stts", 0, 0, &stts),
    ];
    if !f.ctts.is_empty() {
        let mut ctts_payload = (f.ctts.len() as u32).to_be_bytes().to_vec();
        for (count, offset) in &f.ctts {
            ctts_payload.extend_from_slice(&count.to_be_bytes());
            ctts_payload.extend_from_slice(&offset.to_be_bytes());
        }
        stbl_children.push(full_box(b"ctts", 1, 0, &ctts_payload));
    }
    let stbl = make_box(b"stbl", &stbl_children.concat());
    let minf = make_box(b"minf", &stbl);
    let mdia = make_box(b"mdia", &[mdhd, hdlr, minf].concat());

    let mut trak_children = vec![tkhd];
    if !f.elst.is_empty() {
        let mut elst = (f.elst.len() as u32).to_be_bytes().to_vec();
        for (dur, mt, rate) in &f.elst {
            elst.extend_from_slice(&dur.to_be_bytes());
            elst.extend_from_slice(&mt.to_be_bytes());
            elst.extend_from_slice(&rate.to_be_bytes());
        }
        let edts = make_box(b"edts", &full_box(b"elst", 0, 0, &elst));
        trak_children.push(edts);
    }
    trak_children.push(mdia);
    let trak = make_box(b"trak", &trak_children.concat());
    let moov = make_box(b"moov", &[mvhd, trak].concat());
    let mut source = make_box(b"ftyp", b"qt  \0\0\0\0qt  ");
    source.extend_from_slice(&make_box(b"mdat", b"VIDEO-SAMPLES"));
    source.extend_from_slice(&moov);
    crate::live_photo::write_live_photo_movie(&source, CID, 0.05, None).expect("pair")
}

#[test]
fn timeline_nonzero_start_mixed_timescale_reports_microseconds() {
    // Leading empty edit of 100 movie ticks; movie timescale 600 differs from
    // the media timescale 90,000. The three visible frames start after it.
    let f = TimingFixture {
        movie_scale: 600,
        media_scale: 90_000,
        stts: vec![(3, 3000)],
        ctts: vec![],
        elst: vec![(100, -1, 65536), (500, 0, 65536)],
    };
    let timeline = movie_timeline(&build_fixture(&f)).unwrap();
    assert_eq!(timeline.frame_count, 3);
    assert_eq!(timeline.leading_edit, 100);
    assert_ne!(timeline.movie_timescale, timeline.media_timescale);
    assert_eq!(timeline.presentation_timestamps_us.len(), 3);
    assert_eq!(timeline.frame_durations_us.len(), 3);
    assert!(timeline
        .presentation_timestamps_us
        .windows(2)
        .all(|w| w[1] > w[0]));
    assert!(timeline.frame_durations_us.iter().all(|&d| d > 0));
    // First visible frame starts after the 100-tick leading edit: 166,667 µs.
    let expected_first = round_ratio_to_i64(100 * 1_000_000, 600).unwrap();
    assert_eq!(timeline.presentation_timestamps_us[0], expected_first);
}

#[test]
fn timeline_vfr_frame_durations_differ_in_microseconds() {
    // Three frames with media deltas 10, 20, 10 ticks at 300 Hz: the first two
    // displayed durations must differ in microseconds.
    let f = TimingFixture {
        movie_scale: 300,
        media_scale: 300,
        stts: vec![(1, 10), (1, 20), (1, 10)],
        ctts: vec![],
        elst: vec![],
    };
    let timeline = movie_timeline(&build_fixture(&f)).unwrap();
    assert_eq!(timeline.frame_count, 3);
    assert_ne!(
        timeline.frame_durations_us[0],
        timeline.frame_durations_us[1]
    );
    assert!(timeline.presentation_timestamps_us[1] > timeline.presentation_timestamps_us[0]);
    assert!(timeline.frame_durations_us.iter().all(|&d| d > 0));
}

#[test]
fn timeline_bframe_reorder_uses_presentation_order() {
    // DTS order [0,10,20] ticks; ctts offsets [+10,-10,0] give presentation
    // PTS [10,0,20]. The µs timeline must be sorted into presentation order.
    let f = TimingFixture {
        movie_scale: 300,
        media_scale: 300,
        stts: vec![(3, 10)],
        ctts: vec![(1, 10), (1, -10), (1, 0)],
        elst: vec![],
    };
    let timeline = movie_timeline(&build_fixture(&f)).unwrap();
    assert_eq!(timeline.frame_count, 3);
    let pts = &timeline.presentation_timestamps_us;
    assert!(pts.windows(2).all(|w| w[1] > w[0]));
    // Reordered PTS: the -10 sample (PTS 0) presents first, the +10 sample
    // (PTS 10) second, the 0 sample (PTS 20) last.
    assert_eq!(pts[0], 0);
    assert_eq!(pts[1], round_ratio_to_i64(10 * 1_000_000, 300).unwrap());
    assert_eq!(pts[2], round_ratio_to_i64(20 * 1_000_000, 300).unwrap());
}

#[test]
fn timeline_poster_index_is_zero_based() {
    // Still time 0.05 s = 50,000 µs; at 300 Hz the frame interval is 33,333
    // µs, so 50,000 µs lands in the second frame → 0-based index 1.
    let f = TimingFixture {
        movie_scale: 300,
        media_scale: 300,
        stts: vec![(3, 10)],
        ctts: vec![],
        elst: vec![],
    };
    let timeline = movie_timeline(&build_fixture(&f)).unwrap();
    assert_eq!(timeline.poster_time_us, Some(50_000));
    assert_eq!(timeline.poster_presentation_index, Some(1));
}

#[test]
fn poster_uses_the_visible_interval_and_never_defaults_to_frame_zero() {
    let mov = build_fixture(&TimingFixture {
        movie_scale: 600,
        media_scale: 600,
        stts: vec![(3, 40)],
        ctts: vec![],
        elst: vec![(440, -1, 65536), (120, 0, 65536)],
    });
    let video = video_track(moov_of(&mov), 600).unwrap();
    let pts = video.presentation_times_us(600).unwrap();
    assert_eq!(pts, [733_333, 800_000, 866_667]);
    let index = |time| video.poster_index(600, &pts, time);
    assert_eq!(index(None), None);
    assert_eq!(index(Some(733_332)), None);
    // IMG_E4091: the marker at tick 460 lies between ticks 440 and 480.
    assert_eq!(index(Some(766_667)), Some(0));
    assert_eq!(index(Some(799_999)), Some(0));
    assert_eq!(index(Some(800_000)), Some(1));
    assert_eq!(index(Some(933_332)), Some(2));
    assert_eq!(index(Some(933_333)), None);
}

#[test]
fn first_visible_frame_accepts_only_its_rounded_movie_tick_before_start() {
    let mov = build_fixture(&TimingFixture {
        movie_scale: 10_000,
        media_scale: 90_000,
        stts: vec![(3, 4501)],
        ctts: vec![(3, 4501)],
        elst: vec![],
    });
    let video = video_track(moov_of(&mov), 10_000).unwrap();
    let pts = video.presentation_times_us(10_000).unwrap();
    assert_eq!(pts[0], 50_011);
    let at = |time| video.poster_index(10_000, &pts, Some(time));
    assert_eq!(at(49_999), None);
    assert_eq!(at(50_000), Some(0));
    assert_eq!(at(50_001), None);
    assert_eq!(at(50_011), Some(0));
    assert_eq!(at(video.end_us(10_000).unwrap()), None);
}

#[test]
fn poster_recognizes_a_frame_rounded_to_the_movie_edit_clock() {
    // A 90 kHz frame starts at 50,011 µs. The still-image edit represents
    // the same frame as 500 ticks at 10 kHz, as in OPPO Motion Photos.
    let mov = build_fixture(&TimingFixture {
        movie_scale: 10_000,
        media_scale: 90_000,
        stts: vec![(3, 4501)],
        ctts: vec![],
        elst: vec![],
    });
    let timeline = movie_timeline(&mov).unwrap();
    assert_eq!(timeline.poster_time_us, Some(50_000));
    assert_eq!(timeline.presentation_timestamps_us[1], 50_011);
    assert_eq!(timeline.poster_presentation_index, Some(1));
    let video = video_track(moov_of(&mov), 10_000).unwrap();
    assert_eq!(
        video.poster_index(10_000, &timeline.presentation_timestamps_us, Some(49_999)),
        Some(0)
    );
}

#[test]
fn observations_are_per_frame_and_face_free() {
    let observations = fixed_synthetic_observations(3);
    assert_eq!(observations.len(), 3);
    for obs in &observations {
        assert!(obs.person.is_empty());
        assert!(obs.skin.is_empty());
        assert!(obs.sky.is_empty());
        assert!(obs.faces.is_empty());
        assert!(obs.mask_stats.is_empty());
        assert_eq!(obs.source, ObservationSource::FixedSynthetic);
        assert_eq!(face_record_payload(obs), LIVE_PHOTO_INFO_RECORD);
    }
    let mov = paired_movie();
    let video = video_track(moov_of(&mov), 600).unwrap();
    let (samples, _hvcc) =
        matte_samples_for_role(&video, &observations, "person", 256, 192).unwrap();
    assert_eq!(samples.sizes.len(), 3);
    assert!(samples.data.windows(samples.sizes[0] as usize).count() >= 3);
}

/// Small offline numeric fixture derived from the U3 handoff. Contains no
/// private image bytes; the real handoff is loaded separately by an
/// environment-gated ignored test.
const U3_FIXTURE_JSON: &str = r#"{
  "schema_version": 1,
  "coordinate_conventions": {
    "space": "display-oriented raster; EXIF rotation applied before inference",
    "box": "normalized [x, y, width, height], 0..=1, top-left origin, x right, y down",
    "keypoints": "normalized [x, y] in the same display space",
    "pose_deg": "[pitch, yaw, roll] degrees, estimated from 76 face landmarks",
    "masks": "0-255 matte aligned to the same display raster",
    "rotation": "orientation 6 maps display coordinates back to the stored landscape frame",
    "device_validation": false
  },
  "samples": [
    {
      "sample_id": "IMG_3754",
      "role": "Apple oracle 单人直接对照",
      "orientation": 1,
      "width": 1024,
      "height": 768,
      "faces": [
        { "bbox_xywh": [0.203327, 0.245234, 0.170641, 0.233239], "confidence": 0.899085, "pose_deg": [-0.728, 39.282, -18.702] }
      ],
      "face_count": 1,
      "masks": [
        { "role": "person", "soft_iou": 0.737549, "iou32": 0.883342, "iou128": 0.713077, "mean_portable": 0.420933, "nonzero_portable": 0.443663, "mean_native": 0.31255 }
      ],
      "false_positives": [],
      "observations": { "face": true, "skin": true, "hair": true, "sky": true }
    },
    {
      "sample_id": "IMG_3675",
      "role": "无人物风景零人对照",
      "orientation": 1,
      "width": 1024,
      "height": 768,
      "faces": [],
      "face_count": 0,
      "masks": [
        { "role": "sky", "soft_iou": 0.973006, "iou32": 0.976015, "iou128": 0.978936, "mean_portable": 0.535427, "nonzero_portable": 0.592763, "mean_native": 0.532911 }
      ],
      "false_positives": ["零人场景仍输出 1 个 person 实例（人物蒙版假阳性）；天空蒙版 soft IoU 0.973。"],
      "observations": { "face": false, "skin": false, "hair": false, "sky": true }
    },
    {
      "sample_id": "Xiaomi_IMG_20261031_203552",
      "role": "小米 Ultra HDR 侧脸人像",
      "orientation": 6,
      "faces": [
        { "bbox_xywh": [0.288317, 0.329747, 0.128234, 0.164655], "confidence": 0.8398, "pose_deg": [41.4, 60.0, 90.0] }
      ],
      "face_count": 1,
      "masks": [],
      "false_positives": ["本批次未对小米样例做人物/皮肤/头发/天空蒙版 IoU 对照；蒙版观测待后续批次补充。"],
      "observations": { "face": true, "skin": null, "hair": null, "sky": null }
    }
  ],
  "limitations": [
    "Observations are from the research-spike direct ONNX inference harness, not an end-to-end app run.",
    "No real device latency, thermal or camera-pipeline validation is included in U3a."
  ]
}"#;

#[test]
fn u3_handoff_parses_fixed_fixture() {
    let handoff = parse_u3_handoff(U3_FIXTURE_JSON.as_bytes()).unwrap();
    assert_eq!(handoff.schema_version, 1);
    assert_eq!(handoff.samples.len(), 3);
    assert!(!handoff.coordinate.device_validation);
    assert!(handoff.coordinate.space.contains("display-oriented raster"));
    assert!(handoff.coordinate.box_format.contains("normalized"));
    assert_eq!(handoff.limitations.len(), 2);

    let face = &handoff.samples[0].faces[0];
    assert_eq!(face.bbox_xywh, [0.203327, 0.245234, 0.170641, 0.233239]);
    assert!((face.confidence - 0.899085).abs() < 1e-6);
    assert_eq!(face.pose_deg, Some([-0.728, 39.282, -18.702]));
    assert_eq!(handoff.samples[0].mask_stats[0].role, "person");
    assert_eq!(handoff.samples[0].flags.face, Some(true));

    let zero = &handoff.samples[1];
    assert_eq!(zero.faces.len(), 0);
    assert_eq!(zero.flags.face, Some(false));
    assert_eq!(zero.false_positives.len(), 1);

    let xiaomi = &handoff.samples[2];
    assert_eq!(xiaomi.orientation, 6);
    assert_eq!(xiaomi.flags.skin, None);
    assert!(xiaomi.mask_stats.is_empty());
}

#[test]
fn u3_observations_route_real_sample_vs_fallback() {
    let handoff = parse_u3_handoff(U3_FIXTURE_JSON.as_bytes()).unwrap();

    let real = observations_for_sample(Some(&handoff), Some("IMG_3754"), 3);
    assert_eq!(real.len(), 3);
    for obs in &real {
        assert_eq!(obs.source, ObservationSource::U3StillFrame);
        assert_eq!(obs.faces.len(), 1);
        assert_eq!(obs.mask_stats.len(), 1);
        assert!(obs.person.is_empty()); // no raster bitmap carried
    }

    let missing = observations_for_sample(Some(&handoff), Some("NO_SUCH_SAMPLE"), 3);
    assert_eq!(missing.len(), 3);
    for obs in &missing {
        assert_eq!(obs.source, ObservationSource::Fallback);
        assert!(obs.faces.is_empty());
        assert!(obs.mask_stats.is_empty());
    }

    let fixed = observations_for_sample(None, None, 3);
    for obs in &fixed {
        assert_eq!(obs.source, ObservationSource::FixedSynthetic);
    }
}

#[test]
fn u3_handoff_rejects_out_of_range_face() {
    let bad = r#"{
      "schema_version": 1,
      "coordinate_conventions": { "space": "", "box": "", "keypoints": "", "pose_deg": "", "masks": "", "rotation": "", "device_validation": false },
      "samples": [
        { "sample_id": "bad", "role": "", "orientation": 1,
          "faces": [ { "bbox_xywh": [1.2, 0.1, 0.1, 0.1], "confidence": 0.9, "pose_deg": [0.0, 0.0, 0.0] } ],
          "face_count": 1, "masks": [], "false_positives": [], "observations": {} }
      ],
      "limitations": []
    }"#;
    let err = parse_u3_handoff(bad.as_bytes()).unwrap_err();
    assert!(err.contains("out of [0, 1]"), "{err}");
}

#[test]
#[ignore = "requires the private U3 handoff; set XDREMUX_U3_OBSERVATIONS to its observations.json path"]
fn real_u3_handoff_loads() {
    let path = std::env::var_os("XDREMUX_U3_OBSERVATIONS").expect("set XDREMUX_U3_OBSERVATIONS");
    let json = std::fs::read(&path).expect("read U3 observations handoff");
    let handoff = parse_u3_handoff(&json).expect("parse U3 handoff");
    assert_eq!(handoff.samples.len(), 5);
    assert!(!handoff.coordinate.device_validation);
    let ids: Vec<&str> = handoff
        .samples
        .iter()
        .map(|s| s.sample_id.as_str())
        .collect();
    assert!(ids.contains(&"Xiaomi_IMG_20261031_203552"));
    let xiaomi = handoff.samples.iter().find(|s| s.orientation == 6).unwrap();
    assert_eq!(xiaomi.faces.len(), 1);
    // Mask statistics only: no raster bitmap is attached anywhere.
    assert!(handoff.samples.iter().all(|s| s.mask_stats.len() <= 5));
}

#[test]
fn attach_preserves_source_video_samples_and_identifier() {
    let mov = paired_movie();
    let seen = std::cell::Cell::new(None);
    let out = attach_still(
        &mov,
        &styles(false),
        MovieStyleLevel::Info,
        fake_thumbnail(&seen),
    )
    .unwrap();

    // Original source mdat sample payload survives verbatim (container offset
    // may move). The paired still identifier is kept.
    assert!(out
        .windows(b"VIDEO-SAMPLES".len())
        .any(|w| w == b"VIDEO-SAMPLES"));
    assert_eq!(
        crate::live_photo::read_movie_content_identifier(&out).as_deref(),
        Some(CID)
    );

    let source = moov_of(&mov);
    let rebuilt = moov_of(&out);
    let before = traks(source);
    let after = traks(rebuilt);
    // Source video trak bytes are preserved; only companion tracks are added.
    assert_eq!(after.len(), before.len() + 3);
    for (src, dst) in before.iter().zip(&after) {
        assert_eq!(
            &source[src.offset..src.end()],
            &rebuilt[dst.offset..dst.end()]
        );
    }
}

#[test]
fn pvt_bundle_matches_version_one_plist_contract() {
    use crate::live_photo_bundle::{
        bundle_is_valid, read_bundle, write_bundle, METADATA_FILE, METADATA_PLIST,
    };
    let dir = std::env::temp_dir().join(format!(
        "xdremux_u4_pvt_{:?}_{}",
        std::thread::current().id(),
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let (still, movie) =
        crate::live_photo::pair_fixture::pair(crate::live_photo::pair_fixture::CONTENT_ID);
    let still_path = dir.join("IMG_1_iso.heic");
    let movie_path = dir.join("IMG_1_iso.mov");
    std::fs::write(&still_path, still).unwrap();
    std::fs::write(&movie_path, movie).unwrap();

    let bundle = dir.join("IMG_1_iso.pvt");
    write_bundle(&still_path, &movie_path, &bundle).unwrap();
    assert!(bundle_is_valid(&bundle));
    read_bundle(&bundle).unwrap();

    let plist = std::fs::read_to_string(bundle.join(METADATA_FILE)).unwrap();
    assert_eq!(plist, METADATA_PLIST);
    // Single complete XML plist: root dict, one version key, string 1.
    assert!(plist.contains("<plist version=\"1.0\"><dict>"));
    assert_eq!(
        plist.matches("PFVideoComplementMetadataVersionKey").count(),
        1
    );
    assert!(plist.contains("<key>PFVideoComplementMetadataVersionKey</key><string>1</string>"));
    let _ = std::fs::remove_dir_all(&dir);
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

// ---------------------------------------------------------------------------
// U3 adjacent-frame sequence: per-frame face records and raster mattes.
// ---------------------------------------------------------------------------

fn synthetic_sequence_path() -> std::path::PathBuf {
    std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/u3_sequence_synthetic/observations.json")
}

fn record_faces(payload: &[u8]) -> Vec<[f32; 4]> {
    assert_eq!(&payload[..4], &3u32.to_le_bytes());
    let count = u32::from_le_bytes(payload[44..48].try_into().unwrap()) as usize;
    assert_eq!(payload.len(), 136 + 32 * count);
    let end = 48 + 32 * count;
    assert_eq!(&payload[end..], &LIVE_PHOTO_INFO_RECORD[48..]);
    payload[48..end]
        .chunks_exact(32)
        .enumerate()
        .map(|(i, face)| {
            assert_eq!(&face[..8], &[0; 8]);
            assert_eq!(&face[24..28], &(i as u32 + 1).to_le_bytes());
            assert_eq!(&face[28..], &[0, 0, 7, 0]);
            std::array::from_fn(|c| {
                f32::from_le_bytes(face[8 + c * 4..12 + c * 4].try_into().unwrap())
            })
        })
        .collect()
}

#[test]
fn vision_and_portable_share_native_v3_records_across_subject_exits() {
    let boxes = [[0.11, 0.24, 0.25, 0.5], [0.63, 0.3, 0.125, 0.2]];
    for source in [
        ObservationSource::AppleVision,
        ObservationSource::U3Sequence,
        ObservationSource::U3StillFrame,
    ] {
        let mut observation = empty_observation(source);
        for bbox_xywh in boxes {
            observation.faces.push(FaceObservation {
                bbox_xywh,
                confidence: 0.96,
                pose_deg: Some([0., 5., 20.]),
            });
        }
        let record = face_record_payload(&observation);
        assert_eq!(record_faces(&record), boxes);
        assert_eq!(&record[..44], &LIVE_PHOTO_INFO_RECORD[..44]);
        observation.faces.clear();
        assert_eq!(face_record_payload(&observation), LIVE_PHOTO_INFO_RECORD);
    }
}

fn record_face_count(payload: &[u8]) -> usize {
    record_faces(payload).len()
}

/// Normalized centroid x of a gray raster (`None` when the raster is empty or
/// all-zero). Used to prove the person matte follows the moving subject.
fn gray_centroid_x(raster: &MatteRaster) -> Option<f64> {
    if raster.is_empty() {
        return None;
    }
    let mut sum_x = 0u64;
    let mut weight = 0u64;
    for y in 0..raster.height {
        for x in 0..raster.width {
            let v = raster.bytes[(y * raster.stride + x) as usize] as u64;
            sum_x += x as u64 * v;
            weight += v;
        }
    }
    (weight > 0).then_some(sum_x as f64 / weight as f64 / raster.width as f64)
}

/// Normalized centroid x of a decoded gray slice (`None` when all zero). Used
/// by the ffmpeg decode-back harness on raw `u8-gray` pixels read back from the
/// written track.
fn gray_slice_centroid_x(bytes: &[u8], width: usize, height: usize) -> Option<f64> {
    let mut sum_x = 0u64;
    let mut weight = 0u64;
    for y in 0..height {
        for x in 0..width {
            let v = bytes[y * width + x] as u64;
            sum_x += x as u64 * v;
            weight += v;
        }
    }
    (weight > 0).then_some(sum_x as f64 / weight as f64 / width as f64)
}

/// Count of pixels in a matte raster strictly above `threshold` (0..255).
/// Used to show the person matte decays in the empty-scene tail.
fn matte_strong_count(raster: &MatteRaster, threshold: u8) -> usize {
    raster.bytes.iter().filter(|&&v| v > threshold).count()
}

/// Per-sample payloads of a companion track, read back from the rebuilt MOV.
/// The mebx sample wraps the payload in an 8-byte header; it is stripped here.
fn track_sample_payloads(mov: &[u8], moov: &[u8], trak: &MovBox) -> Vec<Vec<u8>> {
    let mdia = direct_child(moov, trak, b"mdia").unwrap();
    let minf = direct_child(moov, &mdia, b"minf").unwrap();
    let stbl = direct_child(moov, &minf, b"stbl").unwrap();
    let stsz = direct_child(moov, &stbl, b"stsz").unwrap();
    let words: Vec<usize> = moov[stsz.payload_offset() + 4..stsz.end()]
        .chunks_exact(4)
        .map(be)
        .collect();
    let count = words[1];
    let entries = &words[2..2 + count];
    let at = chunk_offset(moov, trak);
    let mut out = Vec::with_capacity(count);
    let mut cursor = at;
    for &n in entries {
        let raw = &mov[cursor..cursor + n];
        let payload = if raw.len() >= 8 {
            raw[8..].to_vec()
        } else {
            raw.to_vec()
        };
        out.push(payload);
        cursor += n;
    }
    out
}

/// Load the synthetic committed sequence into per-frame observations.
fn load_synthetic_sequence() -> (U3Sequence, Vec<FrameObservation>) {
    let path = synthetic_sequence_path();
    let json = std::fs::read(&path).expect("read synthetic sequence");
    let base = path.parent().unwrap();
    let seq = parse_u3_sequence(&json, base).expect("parse synthetic sequence");
    let observations = sequence_observations(&seq);
    (seq, observations)
}

fn synthetic_video() -> Vec<u8> {
    build_video_fixture(
        &TimingFixture {
            movie_scale: 1_000_000,
            media_scale: 1_000_000,
            stts: vec![(8, 33_333)],
            ctts: vec![],
            elst: vec![],
        },
        (256, 256),
        UPRIGHT,
        None,
    )
}

fn write_sequence(mov: &[u8], seq: &U3Sequence) -> Result<Vec<u8>, String> {
    attach_with_observations(
        mov,
        &styles(false),
        MovieStyleLevel::Full,
        |video, _, w, h, observe| {
            assert!(!observe, "an explicit sequence already supplies all frames");
            Ok(StyleFrames::from_still(
                MovieLinearThumbnail {
                    sample: b"\0\0\0\x04THMB".to_vec(),
                    hvcc: vec![1, 2, 3],
                    width: w,
                    height: h,
                    bit_depth: 10,
                },
                &styles(false),
                MovieStyleLevel::Full,
                video.durations.len(),
            ))
        },
        Some(seq),
    )
}

#[test]
fn same_count_different_presentation_time_is_rejected() {
    let (mut seq, _) = load_synthetic_sequence();
    let mov = synthetic_video();
    seq.frames[4].presentation_timestamp_us += 10000;
    assert!(write_sequence(&mov, &seq)
        .unwrap_err()
        .contains("frame 4 PTS"));
    seq.frames[4].presentation_timestamp_us -= 10000;
    seq.frames[4].duration_us = Some(66666);
    assert!(write_sequence(&mov, &seq)
        .unwrap_err()
        .contains("frame 4 duration"));
    seq.frames[4].duration_us = None;
    seq.frames[4].orientation = 6;
    assert!(write_sequence(&mov, &seq)
        .unwrap_err()
        .contains("frame 4 orientation"));
    seq.frames[4].orientation = 1;
    seq.frames[4].width = 12;
    assert!(write_sequence(&mov, &seq)
        .unwrap_err()
        .contains("frame 4 display"));
    seq.frames.pop();
    assert!(write_sequence(&mov, &seq)
        .unwrap_err()
        .contains("video frames 8"));
}

#[test]
fn rotated_aperture_maps_faces_and_masks_back_to_the_same_coded_pixels() {
    // Coded 8x6, crop 4x2, offset (+1,-1) from center, rotated 90° CW.
    let mov = build_video_fixture(
        &TimingFixture {
            movie_scale: 300,
            media_scale: 300,
            stts: vec![(3, 10)],
            ctts: vec![],
            elst: vec![],
        },
        (8, 6),
        CW_90,
        Some([4, 1, 2, 1, 1, 1, -1, 1]),
    );
    let t = movie_timeline(&mov).unwrap();
    assert_eq!(
        t.display_crop,
        DisplayCrop {
            left: 3,
            top: 1,
            width: 4,
            height: 2
        }
    );
    assert_eq!((t.display_width, t.display_height), (2, 4));
    let video = video_track(moov_of(&mov), 300).unwrap();
    let raster = MatteRaster {
        width: 2,
        height: 4,
        stride: 2,
        bytes: vec![10, 20, 30, 40, 50, 60, 70, 80],
    };
    let coded = video.coded_matte(&raster, 8, 6);
    let mut expected = vec![0; 48];
    expected[11..15].copy_from_slice(&[20, 40, 60, 80]);
    expected[19..23].copy_from_slice(&[10, 30, 50, 70]);
    assert_eq!(coded, expected);
    assert_eq!(
        video.coded_face([0., 0., 0.5, 0.25]),
        [3. / 8., 2. / 6., 1. / 8., 1. / 6.]
    );
}

#[test]
fn display_box_and_mask_agree_at_every_quarter_turn_and_reflection() {
    let src = synthetic_video();
    let mut video = video_track(moov_of(&src), 1_000_000).unwrap();
    let raster = MatteRaster {
        width: 2,
        height: 2,
        stride: 2,
        bytes: vec![1, 0, 0, 0],
    };
    for (matrix, at) in [
        (UPRIGHT, 0),
        (CW_90, 2),
        ([-65536, 0, 0, 0, -65536, 0, 0, 0, 0x40000000], 3),
        ([0, -65536, 0, 65536, 0, 0, 0, 0, 0x40000000], 1),
        ([-65536, 0, 0, 0, 65536, 0, 0, 0, 0x40000000], 1),
        ([0, 65536, 0, 65536, 0, 0, 0, 0, 0x40000000], 0),
        ([65536, 0, 0, 0, -65536, 0, 0, 0, 0x40000000], 2),
        ([0, -65536, 0, -65536, 0, 0, 0, 0, 0x40000000], 3),
    ] {
        video.matrix = words(&matrix).try_into().unwrap();
        let coded = video.coded_matte(&raster, 2, 2);
        assert_eq!(coded[at], 1);
        assert_eq!(
            video.coded_face([0., 0., 0.5, 0.5]),
            [(at % 2) as f32 / 2., (at / 2) as f32 / 2., 0.5, 0.5]
        );
    }
}

#[test]
fn u3_synthetic_sequence_per_frame_write_readback() {
    let (seq, observations) = load_synthetic_sequence();
    assert_eq!(seq.frames.len(), 8);
    assert_eq!(observations.len(), 8);

    // Per-frame face records read back from the record: frames 0-5 carry one
    // face; the two leaving frames carry an empty list (no inherited face).
    let face_records: Vec<Vec<u8>> = observations.iter().map(face_record_payload).collect();
    let counts: Vec<usize> = face_records.iter().map(|r| record_face_count(r)).collect();
    assert_eq!(counts, vec![1, 1, 1, 1, 1, 1, 0, 0]);

    // Recorded boxes match the source normalized bbox.
    for (obs, record) in observations.iter().zip(&face_records) {
        let faces = record_faces(record);
        assert_eq!(faces.len(), obs.faces.len());
        for (got, want) in faces.iter().zip(&obs.faces) {
            for i in 0..4 {
                let diff = (got[i] - want.bbox_xywh[i]).abs();
                assert!(
                    diff < 1e-4,
                    "bbox[{i}] got={} want={} diff={diff}",
                    got[i],
                    want.bbox_xywh[i]
                );
            }
        }
    }

    // Person matte follows the moving subject: centroid x moves left -> right,
    // then the leaving frames report an empty raster.
    let centroids: Vec<Option<f64>> = observations
        .iter()
        .map(|o| gray_centroid_x(&o.person))
        .collect();
    assert!(centroids[0].unwrap() < centroids[4].unwrap());
    assert!(centroids[6].is_none() && centroids[7].is_none());
    // The non-empty person rasters are not all byte-identical as the subject
    // moves (the fixture repeats a pose across two frames, so compare the set).
    let distinct: std::collections::HashSet<&[u8]> = observations
        .iter()
        .filter(|o| !o.person.is_empty())
        .map(|o| o.person.bytes.as_slice())
        .collect();
    assert!(
        distinct.len() >= 2,
        "person rasters should differ as subject moves"
    );
    // On leaving frames the person/skin matte is empty while sky covers the
    // background.
    assert!(observations[6].person.is_empty() && observations[6].skin.is_empty());
    assert!(!observations[6].sky.is_empty());

    // Build the upgraded MOV and re-parse it: the faceInfo track keeps one
    // record per frame, and the three matte tracks keep one sample per frame.
    let out = write_sequence(&synthetic_video(), &seq).unwrap();

    let moov = moov_of(&out);
    let tracks = traks(moov);
    let face_track = tracks
        .iter()
        .find(|t| contains(&moov[t.offset..t.end()], b"live-photo-info"))
        .expect("faceInfo track");
    let face_payloads = track_sample_payloads(&out, moov, face_track);
    assert_eq!(face_payloads.len(), 8);
    let read_back_counts: Vec<usize> = face_payloads.iter().map(|r| record_face_count(r)).collect();
    assert_eq!(read_back_counts, vec![1, 1, 1, 1, 1, 1, 0, 0]);

    // Matte companion tracks: sky/person/skin, eight samples each.
    let matte_tags: [&[u8]; 3] = [
        b"com.apple.quicktime.video-map.sky",
        b"com.apple.quicktime.video-map.person",
        b"com.apple.quicktime.video-map.skin",
    ];
    for tag in matte_tags {
        let track = tracks
            .iter()
            .find(|t| contains(&moov[t.offset..t.end()], tag))
            .expect("matte track");
        let samples = track_sample_payloads(&out, moov, track);
        assert_eq!(samples.len(), 8, "matte {tag:?} sample count");
    }
}

#[ignore = "requires the real U3 adjacent-frame sequence; set XDREMUX_U3_SEQUENCE to its observations.json path"]
#[test]
fn real_u3_sequence_readback() {
    let path =
        std::env::var(U3_SEQUENCE_ENV).expect("set XDREMUX_U3_SEQUENCE to the real sequence");
    let json = std::fs::read(&path).expect("read U3 sequence");
    let base = std::path::Path::new(&path)
        .parent()
        .expect("sequence path has parent");
    let seq = parse_u3_sequence(&json, base).expect("parse real U3 sequence");
    let observations = sequence_observations(&seq);
    let n = observations.len();
    assert_eq!(n, seq.frames.len());

    // Face count per frame, round-tripped through the written version 3 record.
    let counts: Vec<usize> = observations
        .iter()
        .map(face_record_payload)
        .map(|r| record_face_count(&r))
        .collect();

    // Build the upgraded MOV from the real observations and re-read the
    // faceInfo companion track (write-track readback).
    let expected_pts: Vec<_> = seq
        .frames
        .iter()
        .map(|f| f.presentation_timestamp_us)
        .collect();
    let wrong = build_fixture(&TimingFixture {
        movie_scale: 300,
        media_scale: 300,
        stts: vec![(n as u32, 10)],
        ctts: vec![],
        elst: vec![],
    });
    let err = write_sequence(&wrong, &seq).unwrap_err();
    assert!(err.contains("duration") || err.contains("PTS"), "{err}");

    let out = if let Some(source) = std::env::var_os("XDREMUX_U4_SOURCE_MOV") {
        let bytes = std::fs::read(source).unwrap();
        let mov = crate::live_photo::write_live_photo_movie(&bytes, CID, 1.5, None).unwrap();
        let timeline = movie_timeline(&mov).unwrap();
        assert_eq!(timeline.presentation_timestamps_us, expected_pts);
        assert_eq!(timeline.orientation_turns, 1);
        assert_eq!(timeline.poster_time_us, Some(1_500_000));
        #[cfg(any(target_os = "macos", target_os = "ios"))]
        let result = attach_with(
            &mov,
            &styles(false),
            MovieStyleLevel::Full,
            |video, scale, w, h, observe| {
                apple::style_frames(
                    &mov,
                    video,
                    scale,
                    (w, h),
                    &styles(false),
                    MovieStyleLevel::Full,
                    observe,
                    None,
                )
            },
        )
        .unwrap();
        #[cfg(not(any(target_os = "macos", target_os = "ios")))]
        let result = write_sequence(&mov, &seq).unwrap();
        let path = std::env::temp_dir().join("xdremux-u4-sequence.mov");
        std::fs::write(&path, &result).unwrap();
        eprintln!(
            "{} frames, poster index {:?}, readback {}",
            n,
            timeline.poster_presentation_index,
            path.display()
        );
        result
    } else {
        let fixture = TimingFixture {
            movie_scale: 1_000_000,
            media_scale: 1_000_000,
            stts: seq
                .frames
                .iter()
                .map(|f| (1, f.duration_us.unwrap() as u32))
                .collect(),
            ctts: vec![],
            elst: vec![],
        };
        write_sequence(&build_fixture(&fixture), &seq).unwrap()
    };

    let moov = moov_of(&out);
    let tracks = traks(moov);
    let face_track = tracks
        .iter()
        .find(|t| contains(&moov[t.offset..t.end()], b"live-photo-info"))
        .expect("faceInfo track");
    assert_eq!(movie_pts_us(moov, face_track), expected_pts);
    let written_payloads = track_sample_payloads(&out, moov, face_track);
    assert_eq!(written_payloads.len(), n);
    for (sample, frame) in written_payloads.iter().zip(&seq.frames) {
        if frame.faces.is_empty() {
            assert_eq!(*sample, LIVE_PHOTO_INFO_RECORD);
        }
        let boxes = record_faces(sample);
        for (got, face) in boxes.iter().zip(&frame.faces) {
            let [x, y, w, h] = *got;
            let display = [1.0 - y - h, x, h, w];
            for (actual, expected) in display.into_iter().zip(face.bbox_xywh) {
                assert!((actual - expected).abs() < 1e-5);
            }
        }
    }
    let written_counts: Vec<usize> = written_payloads
        .iter()
        .map(|r| record_face_count(r))
        .collect();
    assert_eq!(
        written_counts, counts,
        "written faceInfo records must match the source face count per frame"
    );

    // Matte companion tracks keep one sample per frame.
    let matte_tags: [&[u8]; 3] = [
        b"com.apple.quicktime.video-map.sky",
        b"com.apple.quicktime.video-map.person",
        b"com.apple.quicktime.video-map.skin",
    ];
    for tag in matte_tags {
        let t = tracks
            .iter()
            .find(|t| contains(&moov[t.offset..t.end()], tag))
            .expect("matte track");
        assert_eq!(movie_pts_us(moov, t), expected_pts);
        assert_eq!(
            track_sample_payloads(&out, moov, t).len(),
            n,
            "matte {tag:?} sample count"
        );
    }

    // Real transition: frames 0..83 carry one face; 84..92 are empty (no
    // inherited face carried forward from the previous frame).
    const LAST_FACE: usize = 83;
    assert!(n > LAST_FACE + 1);
    assert_eq!(&counts[..=LAST_FACE], &vec![1usize; LAST_FACE + 1]);
    assert_eq!(counts[LAST_FACE], 1, "frame 83 still carries a face");
    assert_eq!(counts[LAST_FACE + 1], 0, "frame 84 reads back empty");
    assert!(counts[LAST_FACE + 1..].iter().all(|&c| c == 0));

    // Person raster: non-empty in the face-bearing segment; centroid moves.
    let centroids: Vec<Option<f64>> = observations
        .iter()
        .map(|o| gray_centroid_x(&o.person))
        .collect();
    let a_centroids: Vec<f64> = centroids[..=LAST_FACE].iter().filter_map(|c| *c).collect();
    assert!(a_centroids.len() >= 2);
    let a_min = a_centroids.iter().cloned().fold(f64::INFINITY, f64::min);
    let a_max = a_centroids
        .iter()
        .cloned()
        .fold(f64::NEG_INFINITY, f64::max);
    assert!(
        a_max - a_min > 1e-3,
        "person centroid should move across segment A"
    );

    // Empty-scene tail (85..92) person matte decays to near-zero strong
    // pixels; frame 84 is the transition frame and is reported separately.
    let strong: Vec<usize> = observations
        .iter()
        .map(|o| matte_strong_count(&o.person, 128))
        .collect();
    let tail_max = strong[85..].iter().cloned().fold(0usize, usize::max);
    let a_min_strong = strong[..=LAST_FACE]
        .iter()
        .cloned()
        .fold(usize::MAX, usize::min);
    assert!(
        tail_max < a_min_strong,
        "person matte must decay in the empty-scene tail"
    );

    // Every frame carries a sky raster; source face count matches record count.
    for (obs, count) in observations.iter().zip(&counts) {
        assert_eq!(*count, obs.faces.len());
        assert!(!obs.sky.is_empty());
    }

    let bbox0 = observations[0].faces.first().map(|f| f.bbox_xywh);
    let bbox_last = observations[LAST_FACE].faces.first().map(|f| f.bbox_xywh);
    eprintln!(
        "real U3 sequence: {} frames, face counts {:?}; person cx A [{:.4}, {:.4}]; strong pixels A min {}, frame 84 {}, tail(85..) max {}",
        n, counts, a_min, a_max, a_min_strong, strong[84], tail_max
    );
    eprintln!(
        "frame 0 face bbox {:?}; frame {} face bbox {:?}",
        bbox0, LAST_FACE, bbox_last
    );
}

/// Decode the three written matte tracks at their presentation timestamps.
#[ignore = "requires ffmpeg with HEVC decoding"]
#[test]
fn u3_synthetic_matte_decode_back_via_ffmpeg() {
    let ffmpeg = std::env::var("FFMPEG").unwrap_or_else(|_| "ffmpeg".to_string());
    let (seq, _) = load_synthetic_sequence();
    let out = write_sequence(&synthetic_video(), &seq).unwrap();

    let moov = moov_of(&out);
    let tracks = traks(moov);
    let matte_tags: [(&str, &[u8]); 3] = [
        ("sky", b"com.apple.quicktime.video-map.sky"),
        ("person", b"com.apple.quicktime.video-map.person"),
        ("skin", b"com.apple.quicktime.video-map.skin"),
    ];

    let dir = std::env::temp_dir().join("xdremux_matte_decode");
    let _ = std::fs::create_dir_all(&dir);
    let mov_path = dir.join("synth.mov");
    std::fs::write(&mov_path, &out).unwrap();

    // The synthetic sequence is square.
    const MW: usize = 256;
    const MH: usize = 256;
    const PER_FRAME: usize = MW * MH;
    const EXPECTED: usize = 8;

    let mut decoded: Vec<(&str, usize, Vec<u8>, Vec<Option<f64>>)> = Vec::new();
    for (name, tag) in matte_tags {
        let idx = tracks
            .iter()
            .position(|t| contains(&moov[t.offset..t.end()], tag))
            .unwrap_or_else(|| panic!("missing {name} matte track"));
        let gray = dir.join(format!("{name}.gray"));
        let status = std::process::Command::new(&ffmpeg)
            .args(["-v", "error", "-y", "-i"])
            .arg(&mov_path)
            .arg("-map")
            .arg(format!("0:{idx}"))
            .args([
                "-fps_mode",
                "passthrough",
                "-f",
                "rawvideo",
                "-pix_fmt",
                "gray",
            ])
            .arg(&gray)
            .status()
            .expect("run ffmpeg to decode the matte track");
        assert!(status.success(), "{name}: ffmpeg failed with {status}");
        let bytes = std::fs::read(&gray).expect("read decoded matte frames");
        assert_eq!(
            bytes.len(),
            EXPECTED * PER_FRAME,
            "{name}: incomplete matte track"
        );
        let frames = bytes.len() / PER_FRAME;
        let centroids: Vec<Option<f64>> = (0..frames)
            .map(|f| gray_slice_centroid_x(&bytes[f * PER_FRAME..(f + 1) * PER_FRAME], MW, MH))
            .collect();
        eprintln!(
            "{name}: decoded {} bytes, {frames}/{EXPECTED} frames (ffmpeg exit {})",
            bytes.len(),
            status.code().unwrap_or(-1)
        );
        decoded.push((name, frames, bytes, centroids));
    }

    let person = decoded
        .iter()
        .find(|(name, _, _, _)| *name == "person")
        .expect("person track");
    let pc = &person.3;
    let person_bytes = &person.2;
    assert!(
        pc[0].unwrap() < pc[4].unwrap(),
        "person centroid must move left -> right"
    );
    assert!(
        pc[6].is_none() && pc[7].is_none(),
        "leaving frames must decode empty"
    );
    // Decoded frames are not all byte-identical as the subject moves.
    let distinct: std::collections::HashSet<&[u8]> = (0..EXPECTED)
        .map(|f| &person_bytes[f * PER_FRAME..(f + 1) * PER_FRAME])
        .collect();
    assert!(distinct.len() >= 2, "decoded person mattes should differ");
}

#[test]
fn vision_keeps_empty_observations_and_omits_unavailable_tracks() {
    let mov = synthetic_video();
    let styles = styles(false);
    let out = attach_with_observations(
        &mov,
        &styles,
        MovieStyleLevel::Full,
        |video, _, w, h, observe| {
            assert!(observe);
            let mut frames = StyleFrames::from_still(
                MovieLinearThumbnail {
                    sample: b"\0\0\0\x04THMB".to_vec(),
                    hvcc: vec![1, 2, 3],
                    width: w,
                    height: h,
                    bit_depth: 10,
                },
                &styles,
                MovieStyleLevel::Full,
                video.durations.len(),
            );
            for obs in &mut frames.observations {
                obs.source = ObservationSource::AppleVision;
                obs.person = MatteRaster {
                    width: 2,
                    height: 1,
                    stride: 2,
                    bytes: vec![0, 0],
                };
            }
            let first = &mut frames.observations[0];
            first.person.bytes[0] = 255;
            first.skin = first.person.clone();
            first.faces.push(FaceObservation {
                bbox_xywh: [0.1, 0.2, 0.2, 0.3],
                confidence: 0.9,
                pose_deg: None,
            });
            Ok(frames)
        },
        None,
    )
    .unwrap();
    let moov = moov_of(&out);
    let tracks = traks(moov);
    let track = |name: &[u8]| {
        tracks
            .iter()
            .find(|t| contains(&moov[t.offset..t.end()], name))
    };
    assert!(track(MATTE_TAGS[0]).is_none(), "sky was never available");
    assert!(track(MATTE_TAGS[2]).is_none(), "skin was incomplete");
    let people = track_sample_payloads(&out, moov, track(MATTE_TAGS[1]).unwrap());
    assert_eq!(people.len(), 8);
    assert_ne!(people[0], people[1]);
    let faces = track_sample_payloads(&out, moov, track(b"live-photo-info").unwrap());
    assert_eq!(record_face_count(&faces[0]), 1);
    assert_eq!(record_faces(&faces[0]), [[0.1, 0.2, 0.2, 0.3]]);
    assert!(faces[1..]
        .iter()
        .all(|f| f.as_slice() == LIVE_PHOTO_INFO_RECORD));
}

#[cfg(target_os = "macos")]
#[test]
#[ignore = "requires the rotated 93-frame MOV and its original styled IMG_0004.HEIC"]
fn apple_vision_observes_video_and_writes_valid_bundle() {
    use crate::live_photo::{
        existing_pair_is_valid, read_still_content_identifier, write_live_photo_movie,
    };
    use crate::live_photo_bundle::{bundle_is_valid, write_bundle};
    use std::fs;
    assert!(std::env::var_os(U3_SEQUENCE_ENV).is_none());
    let source = fs::read(std::env::var_os("XDREMUX_U4_SOURCE_MOV").unwrap()).unwrap();
    let still = fs::read(std::env::var_os("XDREMUX_U4_STYLED_STILL").unwrap()).unwrap();
    let id = read_still_content_identifier(&still).unwrap();
    let paired = write_live_photo_movie(&source, &id, 1.5, None).unwrap();
    let before = movie_timeline(&paired).unwrap();
    assert_eq!(before.frame_count, 93);
    assert_eq!(before.poster_presentation_index, Some(45));
    let out = complete_style_tracks(&paired, &still, MovieStyleLevel::Full)
        .unwrap()
        .unwrap();
    assert!(existing_pair_is_valid(&still, &out));
    assert!(complete_style_tracks(&out, &still, MovieStyleLevel::Full)
        .unwrap()
        .is_none());
    let timeline = movie_timeline(&out).unwrap();
    assert_eq!(
        timeline.presentation_timestamps_us,
        before.presentation_timestamps_us
    );
    assert_eq!(timeline.poster_time_us, before.poster_time_us);
    let moov = moov_of(&out);
    let tracks = traks(moov);
    let payloads = |key: &[u8]| {
        let track = tracks
            .iter()
            .find(|t| contains(&moov[t.offset..t.end()], key))
            .unwrap();
        assert_eq!(movie_pts_us(moov, track), before.presentation_timestamps_us);
        track_sample_payloads(&out, moov, track)
    };
    let faces = payloads(b"live-photo-info");
    let counts: Vec<_> = faces.iter().map(|frame| record_face_count(frame)).collect();
    eprintln!("Vision faces {counts:?}");
    assert_eq!(counts.len(), 93);
    let center = record_faces(&faces[45]);
    assert!(!center.is_empty());
    assert!(center.iter().any(|&[x, y, w, h]| {
        (0.5..0.85).contains(&(1.0 - y - h * 0.5)) && (0.2..0.5).contains(&(x + w * 0.5))
    }));
    assert!(faces[85..]
        .iter()
        .all(|f| f.as_slice() == LIVE_PHOTO_INFO_RECORD));
    for tag in MATTE_TAGS {
        let samples = payloads(tag);
        assert_eq!(samples.len(), 93);
        // The scene contains very little sky. Only the person and skin
        // tracks must change when the foreground subject exits.
        if tag != MATTE_TAGS[0] {
            assert_ne!(samples[45], samples[92]);
        }
    }
    let dir = std::env::temp_dir().join(format!("xdremux-vision-{}", std::process::id()));
    fs::create_dir(&dir).unwrap();
    let photo = dir.join("IMG_0004.heic");
    let movie = dir.join("IMG_0004.mov");
    let bundle = dir.join("IMG_0004.pvt");
    fs::write(&photo, still).unwrap();
    fs::write(&movie, out).unwrap();
    write_bundle(&photo, &movie, &bundle).unwrap();
    assert!(bundle_is_valid(&bundle));
    eprintln!("Valid bundle {}", bundle.display());
}
