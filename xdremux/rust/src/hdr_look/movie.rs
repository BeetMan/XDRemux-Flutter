// SPDX-License-Identifier: GPL-3.0-only
// Adapted from 21Z121Z1/XDRemux (634f1066), xdremux-motion-photo/apple_hdr_movie.rs.
//! Replace only the primary HEVC presentation. Camera tracks keep their byte offsets.
use super::Result;
use crate::iso_validate::parse_hvcc_profile;
use crate::live_photo::{handler_type, make_box, sample_pts_units, scan_boxes, track_id, MovBox};
use crate::motion_photo_export::{parse_chunk_offsets, parse_edit_list, parse_sample_sizes};

fn invalid(message: impl std::fmt::Display) -> String {
    format!("Live Photo HDR MOV: {message}")
}
fn bytes<const L: usize>(data: &[u8], at: usize) -> Result<[u8; L]> {
    data.get(at..at.saturating_add(L))
        .and_then(|b| b.try_into().ok())
        .ok_or_else(|| invalid("truncated movie field"))
}
fn u32_at(data: &[u8], at: usize) -> Result<u32> {
    Ok(u32::from_be_bytes(bytes(data, at)?))
}
fn optional<'a>(atoms: &'a [MovBox], kind: &[u8; 4]) -> Result<Option<&'a MovBox>> {
    let mut matches = atoms.iter().filter(|v| &v.kind == kind);
    let found = matches.next();
    if matches.next().is_some() {
        return Err(invalid(format!(
            "duplicate {} atom",
            String::from_utf8_lossy(kind)
        )));
    }
    Ok(found)
}
fn required<'a>(atoms: &'a [MovBox], kind: &[u8; 4]) -> Result<&'a MovBox> {
    optional(atoms, kind)?
        .ok_or_else(|| invalid(format!("missing {} atom", String::from_utf8_lossy(kind))))
}
fn clock(data: &[u8]) -> Result<(u32, u64)> {
    match data.first() {
        Some(0) => Ok((u32_at(data, 12)?, u64::from(u32_at(data, 16)?))),
        Some(1) => Ok((u32_at(data, 20)?, u64::from_be_bytes(bytes(data, 24)?))),
        _ => Err(invalid("unsupported movie timescale header")),
    }
}
struct Movie<'a> {
    data: &'a [u8],
    top: Vec<MovBox>,
    moov: MovBox,
    header: Vec<MovBox>,
    track: MovBox,
    track_children: Vec<MovBox>,
    media: Vec<MovBox>,
    info: Vec<MovBox>,
    tables: Vec<MovBox>,
    entry_start: usize,
    entry: MovBox,
    movie_scale: u32,
    media_scale: u32,
    media_duration: u64,
}

impl<'a> Movie<'a> {
    fn read(data: &'a [u8]) -> Result<Self> {
        let top = scan_boxes(data, 0, data.len())?;
        if top.iter().any(|b| {
            !matches!(
                &b.kind,
                b"ftyp" | b"moov" | b"mdat" | b"wide" | b"free" | b"skip"
            )
        }) {
            return Err(invalid("unsupported fragmented or externally indexed MOV"));
        }
        let moov = *required(&top, b"moov")?;
        let header = moov.children(data)?;
        let (movie_scale, _) = clock(&data[required(&header, b"mvhd")?.payload_range()])?;
        let mut primary = None;
        for trak in header.iter().filter(|atom| &atom.kind == b"trak") {
            if handler_type(data, trak)? == *b"vide" && primary.replace(*trak).is_some() {
                return Err(invalid("ambiguous primary video track"));
            }
        }
        let track = primary.ok_or_else(|| invalid("missing primary video track"))?;
        let track_children = track.children(data)?;
        let media = required(&track_children, b"mdia")?.children(data)?;
        let (media_scale, media_duration) =
            clock(&data[required(&media, b"mdhd")?.payload_range()])?;
        if movie_scale == 0 || media_scale == 0 || media_duration == 0 {
            return Err(invalid("zero movie or media clock"));
        }
        let info = required(&media, b"minf")?.children(data)?;
        let tables = required(&info, b"stbl")?.children(data)?;
        let stsd = required(&tables, b"stsd")?;
        let entry_start = stsd.payload_offset() + 8;
        if u32_at(&data[stsd.payload_range()], 4)? != 1 {
            return Err(invalid("expected one primary sample description"));
        }
        let entries = scan_boxes(data, entry_start, stsd.end())?;
        let entry = *required(&entries, b"hvc1")?;
        if entries.len() != 1 || entry.payload_range().len() < 78 {
            return Err(invalid("unsupported primary video sample entry"));
        }
        Ok(Self {
            data,
            top,
            moov,
            header,
            track,
            track_children,
            media,
            info,
            tables,
            entry_start,
            entry,
            movie_scale,
            media_scale,
            media_duration,
        })
    }

    fn dimensions(&self) -> Result<(u16, u16)> {
        let payload = &self.data[self.entry.payload_range()];
        let dimensions = (
            u16::from_be_bytes(bytes(payload, 24)?),
            u16::from_be_bytes(bytes(payload, 26)?),
        );
        if dimensions.0 == 0 || dimensions.1 == 0 {
            return Err(invalid("empty coded canvas"));
        }
        Ok(dimensions)
    }

    fn sample_entry_children(&self) -> Result<Vec<MovBox>> {
        let start = self.entry.payload_offset() + 78;
        let end = self.entry.end();
        match scan_boxes(self.data, start, end) {
            // Apple QuickTime visual sample entries use a four-byte terminator.
            Err(_) if end - start >= 4 && self.data[end - 4..end] == [0; 4] => {
                scan_boxes(self.data, start, end - 4)
            }
            parsed => parsed,
        }
    }

    fn primary(&self) -> Result<LiveHdrPrimary> {
        let (width, height) = self.dimensions()?;
        let edits = parse_edit_list(self.data, &self.track)?;
        let (start, duration) = match edits.as_slice() {
            [] => {
                let end = u128::from(self.media_duration) * u128::from(self.movie_scale);
                let scale = u128::from(self.media_scale);
                if end % scale != 0 {
                    return Err(invalid("primary duration is not integral in movie ticks"));
                }
                (
                    0,
                    u64::try_from(end / scale).map_err(|_| invalid("movie duration overflow"))?,
                )
            }
            [edit] if edit.media_time >= 0 && edit.segment_duration > 0 && edit.rate == 65536 => {
                (edit.media_time, edit.segment_duration)
            }
            _ => return Err(invalid("expected one contiguous normal-speed edit")),
        };
        let mut times = sample_pts_units(self.data, &self.track)?;
        let sample_count = times.len();
        // A camera edit can hide samples at either end of the clip. Keep the
        // displayed interval in media ticks, exactly as AVAssetReader does.
        let end = u128::from(duration) * u128::from(self.media_scale);
        times.retain(|&pts| {
            pts >= start && (pts - start) as u128 * u128::from(self.movie_scale) < end
        });
        times.sort_unstable();
        if times.first() != Some(&start) || times.windows(2).any(|p| p[0] == p[1]) {
            return Err(invalid(
                "primary presentation must start at zero with distinct timestamps",
            ));
        }
        for pts in &mut times {
            *pts -= start;
        }
        let sizes = parse_sample_sizes(self.data, required(&self.info, b"stbl")?)?;
        let total: u64 = sizes.iter().map(|&s| u64::from(s)).sum();
        if sizes.len() != sample_count || total == 0 || total > self.data.len() as u64 {
            return Err(invalid("invalid primary sample count or sizes"));
        }
        let ticks = u128::from(self.media_duration);
        let bps = (u128::from(total) * 8 * u128::from(self.media_scale) + ticks / 2) / ticks;
        Ok(LiveHdrPrimary {
            width,
            height,
            track_id: track_id(self.data, &self.track)?,
            media_timescale: self.media_scale,
            movie_timescale: self.movie_scale,
            movie_duration: duration,
            presentation_ticks: times,
            bits_per_second: u64::try_from(bps).map_err(|_| invalid("primary bitrate overflow"))?,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct LiveHdrPrimary {
    pub track_id: u32,
    pub width: u16,
    pub height: u16,
    pub media_timescale: u32,
    pub movie_timescale: u32,
    pub presentation_ticks: Vec<i64>,
    pub movie_duration: u64,
    pub bits_per_second: u64,
}

pub(super) fn live_hdr_primary(data: &[u8]) -> Result<LiveHdrPrimary> {
    Movie::read(data)?.primary()
}

fn rebuild<'a>(
    data: &[u8],
    parent: &MovBox,
    children: &[MovBox],
    substitute: impl Fn(&MovBox) -> Option<&'a [u8]>,
) -> Vec<u8> {
    let mut payload = Vec::new();
    for child in children {
        payload.extend_from_slice(substitute(child).unwrap_or(&data[child.box_range()]));
    }
    make_box(&parent.kind, &payload)
}

fn hdr_description(source: &Movie<'_>, donor: &Movie<'_>) -> Result<Vec<u8>> {
    let src_ext = source.sample_entry_children()?;
    let dst_ext = donor.sample_entry_children()?;
    let profile = parse_hvcc_profile(&donor.data[required(&dst_ext, b"hvcC")?.payload_range()])?;
    let colour = &donor.data[required(&dst_ext, b"colr")?.payload_range()];
    if profile.general_profile_idc != 2
        || profile.chroma_format_idc != 1
        || profile.luma_bit_depth != 10
        || profile.chroma_bit_depth != 10
        || !matches!(colour.get(..4), Some(b"nclc" | b"nclx"))
        || colour.get(4..10) != Some(&[0, 9, 0, 18, 0, 9])
    {
        return Err(invalid(
            "encoder must return HEVC Main 10 with BT.2020 HLG colour",
        ));
    }
    let mut payload =
        donor.data[donor.entry.payload_offset()..donor.entry.payload_offset() + 78].to_vec();
    for child in &dst_ext {
        if !matches!(&child.kind, b"clap" | b"pasp") {
            payload.extend_from_slice(&donor.data[child.box_range()]);
        }
    }
    for name in [b"clap", b"pasp"] {
        if let Some(child) = optional(&src_ext, name)? {
            payload.extend_from_slice(&source.data[child.box_range()]);
        }
    }
    let stsd = required(&donor.tables, b"stsd")?;
    Ok(make_box(
        b"stsd",
        &[
            &donor.data[stsd.payload_offset()..donor.entry_start],
            &make_box(b"hvc1", &payload),
        ]
        .concat(),
    ))
}

fn relocated_offsets<'a>(donor: &'a Movie<'_>, first_byte: u64) -> Result<(&'a MovBox, Vec<u8>)> {
    let offset = match (
        optional(&donor.tables, b"stco")?,
        optional(&donor.tables, b"co64")?,
    ) {
        (Some(value), None) | (None, Some(value)) => value,
        _ => return Err(invalid("expected one donor chunk offset table")),
    };
    let mdat = required(&donor.top, b"mdat")?;

    let stbl = required(&donor.info, b"stbl")?;
    let offsets = parse_chunk_offsets(donor.data, stbl)?;
    if offsets.is_empty() {
        return Err(invalid("empty encoded video"));
    }
    let mut co64 = vec![0; 4];
    co64.extend_from_slice(&(offsets.len() as u32).to_be_bytes());
    for old in offsets {
        let within = old
            .checked_sub(mdat.payload_offset() as u64)
            .filter(|_| old < mdat.end() as u64)
            .ok_or_else(|| invalid("encoder chunk offset outside its mdat"))?;
        co64.extend_from_slice(&(first_byte + within).to_be_bytes());
    }
    Ok((offset, make_box(b"co64", &co64)))
}

pub(super) fn replace_live_hdr_primary(
    source: &[u8],
    donor: &[u8],
) -> Result<(Vec<u8>, LiveHdrPrimary)> {
    let src = Movie::read(source)?;
    let dst = Movie::read(donor)?;
    let mut expected = src.primary()?;
    let mut encoded = dst.primary()?;
    // An edit can advertise the right end time even if the encoder repeated
    // a shorter penultimate duration and left the final frame incomplete.
    if u128::from(dst.media_duration) * u128::from(dst.movie_scale)
        < u128::from(encoded.movie_duration) * u128::from(dst.media_scale)
    {
        return Err(invalid("HLG media ends before the primary presentation"));
    }
    // Preserve the camera's track ID and use the encoder's new bitrate.
    expected.bits_per_second = encoded.bits_per_second;
    encoded.track_id = expected.track_id;
    if encoded != expected {
        return Err(invalid(
            "encoder changed coded dimensions or the exact primary PTS timeline",
        ));
    }
    let output = transplant_primary(&src, &dst)?;
    let observed = live_hdr_primary(&output)?;
    if observed != expected {
        return Err(invalid("replacement changed the primary track"));
    }
    Ok((output, observed))
}

// Interleaved audio, metadata and auxiliary tracks still point into the
// camera mdat. Reuse those offsets and append only the new HEVC chunks.
fn transplant_primary(src: &Movie<'_>, dst: &Movie<'_>) -> Result<Vec<u8>> {
    let source = src.data;
    let donor = dst.data;
    let mut output = source[..src.moov.offset].to_vec();
    if src.moov.end() != source.len() {
        let mut padding = source[src.moov.box_range()].to_vec();
        padding[4..8].copy_from_slice(b"free");
        padding[src.moov.payload_offset() - src.moov.offset..].fill(0);
        output.extend(padding);
        output.extend_from_slice(&source[src.moov.end()..]);
    }
    // Any zero-sized terminal mdat originally reached EOF. Give it its real
    // size before appending so it cannot also consume the new video.
    for mdat in src.top.iter().filter(|box_| box_.kind == *b"mdat") {
        if u32_at(source, mdat.offset)? == 0 {
            let size = u32::try_from(mdat.size).map_err(|_| invalid("oversized terminal mdat"))?;
            output[mdat.offset..mdat.offset + 4].copy_from_slice(&size.to_be_bytes());
        }
    }
    let (offset, co64) = relocated_offsets(dst, output.len() as u64 + 8)?;
    let data = &donor[required(&dst.top, b"mdat")?.payload_range()];
    if data.len() > (u32::MAX as usize) - 8 {
        return Err(invalid("encoded primary mdat exceeds 32-bit size"));
    }
    let stsd = hdr_description(src, dst)?;
    let tables = rebuild(donor, required(&dst.info, b"stbl")?, &dst.tables, |child| {
        if child.kind == *b"stsd" {
            Some(&stsd)
        } else if child.offset == offset.offset {
            Some(&co64)
        } else {
            None
        }
    });
    let info = rebuild(source, required(&src.media, b"minf")?, &src.info, |child| {
        (child.kind == *b"stbl").then_some(tables.as_slice())
    });
    let media_header = &dst.data[required(&dst.media, b"mdhd")?.box_range()];
    let media = rebuild(
        source,
        required(&src.track_children, b"mdia")?,
        &src.media,
        |child| match &child.kind {
            b"mdhd" => Some(media_header),
            b"minf" => Some(&info),
            _ => None,
        },
    );
    let edits = optional(&dst.track_children, b"edts")?.map(|child| &dst.data[child.box_range()]);
    let mut track_data = Vec::new();
    for child in &src.track_children {
        if child.kind == *b"mdia" {
            if let Some(edits) = edits {
                track_data.extend_from_slice(edits);
            }
            track_data.extend_from_slice(&media);
        } else if child.kind != *b"edts" {
            track_data.extend_from_slice(&source[child.box_range()]);
        }
    }
    let track = make_box(b"trak", &track_data);
    let moov = rebuild(source, &src.moov, &src.header, |child| {
        (child.offset == src.track.offset).then_some(track.as_slice())
    });
    output.extend(make_box(b"mdat", data));
    output.extend(moov);
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn boxed(kind: &[u8; 4], parts: &[&[u8]]) -> Vec<u8> {
        make_box(kind, &parts.concat())
    }

    fn table(kind: &[u8; 4], values: &[u32]) -> Vec<u8> {
        boxed(
            kind,
            &[&values
                .iter()
                .flat_map(|n| n.to_be_bytes())
                .collect::<Vec<_>>()],
        )
    }

    fn fixture(encoder: bool, second_duration: u32) -> Vec<u8> {
        movie_with_edit(encoder, second_duration, &[])
    }

    fn movie_with_edit(encoder: bool, second_duration: u32, edit: &[u8]) -> Vec<u8> {
        let ftyp = boxed(b"ftyp", &[b"qt  \0\0\0\0qt  "]);
        let data_start = (ftyp.len() + 8) as u32;
        let mdat = boxed(b"mdat", &[if encoder { b"abcdeFG" } else { b"sdrold!" }]);
        let header_times = [600u32.to_be_bytes(), (40 + second_duration).to_be_bytes()].concat();
        let mdhd = boxed(b"mdhd", &[&[0; 12], &header_times, &[0; 4]]);
        let handler = boxed(b"hdlr", &[&[0; 8], b"vide"]);
        let mut tkhd = [0u8; 84];
        tkhd[3] = 3;
        tkhd[7] = 113;
        tkhd[15] = 1;
        // Non-identity matrix/translation values must survive bit for bit.
        tkhd[42..58].copy_from_slice(&[0, 1, 0, 0, 0, 0, 0, 0x12, 0xff, 0xff, 1, 0, 0, 0, 1, 0]);
        let tkhd = boxed(b"tkhd", &[&tkhd]);
        let tapt = boxed(
            b"tapt",
            &[&boxed(b"clef", &[&[19; 12]]), &boxed(b"enof", &[&[23; 12]])],
        );
        let mut entry = [0; 78];
        entry[7] = 1;
        entry[24..26].copy_from_slice(&1920u16.to_be_bytes());
        entry[26..28].copy_from_slice(&1440u16.to_be_bytes());
        let mut hvcc = [0; 23];
        hvcc[0] = 1;
        hvcc[1] = if encoder { 2 } else { 1 };
        hvcc[16] = 1;
        hvcc[17] = if encoder { 2 } else { 0 };
        hvcc[18] = hvcc[17];
        let hvcc = boxed(b"hvcC", &[&hvcc]);
        let c = if encoder {
            [0, 9, 0, 18, 0, 9]
        } else {
            [0, 12, 0, 1, 0, 6]
        };
        let colr = boxed(b"colr", &[b"nclc", &c]);
        let clap = table(b"clap", &[1744, 1, 1308, 1, 0, 1, 0, 1]);
        let entry = if encoder {
            boxed(b"hvc1", &[&entry, &hvcc, &colr])
        } else {
            boxed(b"hvc1", &[&entry, &hvcc, &colr, &clap, &[0; 4]])
        };
        let stsd = boxed(b"stsd", &[&[0, 0, 0, 0, 0, 0, 0, 1], &entry]);
        let stts = table(b"stts", &[0, 3, 1, 20, 1, second_duration, 1, 20]);
        let ctts = table(b"ctts", &[0, 3, 1, 0, 1, 20, 1, (-20i32) as u32]);
        let cslg = table(b"cslg", &[0, 20, (-20i32) as u32, 20, 0, 60]);
        let stsz = table(b"stsz", &[0, 0, 3, 1, 2, 2]);
        let stsc = table(b"stsc", &[0, 1, 1, 3, 1]);
        let stco = table(b"stco", &[0, 1, data_start]);
        let mut tables: Vec<&[u8]> = vec![&stsd, &stts, &stsz, &stsc, &stco];
        if !encoder {
            tables.extend([ctts.as_slice(), cslg.as_slice()]);
        }
        let minf = boxed(b"minf", &[&boxed(b"stbl", &tables)]);
        let media = boxed(b"mdia", &[&mdhd, &handler, &minf]);
        let track = boxed(b"trak", &[&tkhd, &tapt, edit, &media]);
        let mvhd = boxed(b"mvhd", &[&[0; 12], &header_times]);
        let metadata = boxed(b"meta", &[b"captured Live Photo keys"]);
        let other = if encoder {
            Vec::new()
        } else {
            let mut header = [0; 84];
            header[15] = 5;
            let side_tkhd = boxed(b"tkhd", &[&header]);
            let side_handler = boxed(b"hdlr", &[&[0; 8], b"meta"]);
            let side_offsets = table(b"stco", &[0, 1, data_start + 5]);
            let side_sizes = table(b"stsz", &[0, 2, 1]);
            let side_times = table(b"stts", &[0, 1, 1, 60]);
            let side_tables = boxed(b"stbl", &[&side_offsets, &side_sizes, &side_times]);
            let side_info = boxed(b"minf", &[&side_tables]);
            let side_media = boxed(b"mdia", &[&mdhd, &side_handler, &side_info]);
            boxed(b"trak", &[&side_tkhd, &side_media])
        };
        let moov = boxed(b"moov", &[&mvhd, &track, &other, &metadata]);
        [ftyp, mdat, moov].concat()
    }

    #[test]
    fn a_camera_edit_excludes_hidden_leading_and_trailing_samples() {
        let edit = boxed(b"edts", &[&table(b"elst", &[0, 1, 20, 20, 65536])]);
        let primary = live_hdr_primary(&movie_with_edit(false, 20, &edit)).unwrap();
        assert_eq!(primary.presentation_ticks, [0]);
        assert_eq!(primary.movie_duration, 20);
    }

    #[test]
    fn an_edit_cannot_extend_a_short_last_encoded_sample() {
        let edit = boxed(b"edts", &[&table(b"elst", &[0, 1, 61, 0, 65536])]);
        let input = movie_with_edit(false, 20, &edit);
        let encoded = movie_with_edit(true, 20, &edit);
        assert!(replace_live_hdr_primary(&input, &encoded)
            .unwrap_err()
            .contains("ends before"));
    }

    #[test]
    fn replaces_reordered_primary_and_preserves_geometry_and_side_samples() {
        let input = fixture(false, 20);
        let donor = fixture(true, 20);
        let (output, facts) = replace_live_hdr_primary(&input, &donor).unwrap();
        let source = Movie::read(&input).unwrap();
        let encoded = Movie::read(&output).unwrap();
        assert_eq!((facts.width, facts.height), (1920, 1440));
        assert_eq!(facts.presentation_ticks, [0, 20, 40]);
        for name in [b"tkhd", b"tapt"] {
            assert_eq!(
                &input[required(&source.track_children, name).unwrap().box_range()],
                &output[required(&encoded.track_children, name).unwrap().box_range()]
            );
        }
        let (a, b) = (
            source.sample_entry_children().unwrap(),
            encoded.sample_entry_children().unwrap(),
        );
        assert_eq!(
            &input[required(&a, b"clap").unwrap().box_range()],
            &output[required(&b, b"clap").unwrap().box_range()]
        );
        let side = |movie: &Movie| {
            movie
                .header
                .iter()
                .filter(|b| b.kind == *b"trak")
                .nth(1)
                .unwrap()
                .box_range()
        };
        assert_eq!(&input[side(&source)], &output[side(&encoded)]);
        let source_samples = required(&source.top, b"mdat").unwrap().payload_range();
        assert_eq!(&output[source_samples.end - 2..source_samples.end], b"d!");
        let primary_mdat = encoded
            .top
            .iter()
            .filter(|b| b.kind == *b"mdat")
            .nth(1)
            .unwrap();
        assert_eq!(&output[primary_mdat.payload_range()], b"abcdeFG");
        let offsets = &output[required(&encoded.tables, b"co64").unwrap().payload_range()];
        assert_eq!(
            u64::from_be_bytes(bytes(offsets, 8).unwrap()),
            primary_mdat.payload_offset() as u64
        );
        assert_eq!(
            &input[required(&source.header, b"meta").unwrap().box_range()],
            &output[required(&encoded.header, b"meta").unwrap().box_range()]
        );
    }

    #[test]
    fn rejects_an_encoder_timeline_change() {
        let error = replace_live_hdr_primary(&fixture(false, 20), &fixture(true, 21)).unwrap_err();
        assert!(error.contains("exact primary PTS timeline"));
    }

    #[test]
    fn rejects_sdr_or_invalid_donor_samples() {
        let src = fixture(false, 20);
        assert!(replace_live_hdr_primary(&src, &src)
            .unwrap_err()
            .contains("Main 10"));
        let mut dst = fixture(true, 20);
        let at = dst.windows(4).position(|b| b == b"stco").unwrap() + 12;
        dst[at..at + 4].fill(0);
        assert!(replace_live_hdr_primary(&src, &dst)
            .unwrap_err()
            .contains("offset outside"));
    }
}
