//! Google Motion Photo export for verified Apple pairs and embedded Android sources.
//!
//! This module owns the Live-Photo-specific parts of the Google Motion Photo
//! container: pair validation, Apple cover-frame timestamp extraction, motion
//! XMP, video placement, and final container validation. Video is copied
//! unchanged. Only an explicit HEIC-to-JPEG request re-encodes the still.

pub mod android;

use crate::isobmff::{self, IlocEntry, IrefEntry};
use crate::live_photo::{
    direct_child, existing_pair_is_valid, mdhd_timescale, movie_timescale,
    read_movie_content_identifier, read_still_content_identifier, scan_boxes, MovBox,
};
use crate::motion_photo::{parse_motion_photo, parse_stream_details, ByteRange};
use quick_xml::events::{BytesEnd, BytesStart, Event};
use quick_xml::name::{Namespace, ResolveResult};
use quick_xml::reader::NsReader;
use quick_xml::Writer;
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

const RDF_NS: &str = "http://www.w3.org/1999/02/22-rdf-syntax-ns#";
const XMP_META_NS: &str = "adobe:ns:meta/";
const CAMERA_NS: &str = "http://ns.google.com/photos/1.0/camera/";
const CONTAINER_NS: &str = "http://ns.google.com/photos/1.0/container/";
const ITEM_NS: &str = "http://ns.google.com/photos/1.0/container/item/";
const APPLE_STILL_IMAGE_TIME_KEY: &[u8] = b"com.apple.quicktime.still-image-time";
const MAX_METADATA_SAMPLES: usize = 1_000_000;
const MAX_XMP_ITEM_BYTES: u64 = 4 * 1024 * 1024;

/// Google Motion Photo output container.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GoogleMotionPhotoTarget {
    /// HEIC still + trailing `mpvd` box.
    Heic,
    /// JPEG/Ultra-HDR JPEG + tightly packed trailing video.
    Jpeg,
}

impl GoogleMotionPhotoTarget {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Heic => "google-heic",
            Self::Jpeg => "google-jpeg",
        }
    }
}

/// Where the cover timestamp came from.  `Unknown` is explicit: exporters must
/// omit the optional XMP timestamp rather than inventing one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PresentationTimestampSource {
    AppleStillImageTime,
    AndroidVideoFrameMetadata,
    EmbeddedMotionPhoto,
    Unknown,
}

impl PresentationTimestampSource {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::AppleStillImageTime => "appleStillImageTime",
            Self::AndroidVideoFrameMetadata => "androidVideoFrameMetadata",
            Self::EmbeddedMotionPhoto => "embeddedMotionPhoto",
            Self::Unknown => "unknown",
        }
    }
}

/// A still/video pair whose Apple content identifiers have been verified.
///
/// The fields are private so callers cannot bypass pair validation.  The
/// borrowed input remains immutable for the lifetime of the value.
#[derive(Debug, Clone, Copy)]
pub struct VerifiedApplePair<'a> {
    still: &'a [u8],
    video: &'a [u8],
}

impl<'a> VerifiedApplePair<'a> {
    pub fn still(self) -> &'a [u8] {
        self.still
    }

    pub fn video(self) -> &'a [u8] {
        self.video
    }
}

/// Validate the two Apple content identifiers.  Both must be present,
/// non-empty after trimming, and equal (Apple treats the UUID text
/// case-insensitively in existing files).
pub fn verify_apple_pair<'a>(
    still_heic: &'a [u8],
    movie: &'a [u8],
) -> Result<VerifiedApplePair<'a>, String> {
    let still_id = read_still_content_identifier(still_heic)
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .ok_or("Apple Live Photo still has no usable content identifier")?;
    let movie_id = read_movie_content_identifier(movie)
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .ok_or("Apple Live Photo movie has no usable content identifier")?;
    if !still_id.eq_ignore_ascii_case(&movie_id) || !existing_pair_is_valid(still_heic, movie) {
        return Err(format!(
            "Apple Live Photo content identifiers do not match (still {still_id}, movie {movie_id})"
        ));
    }
    Ok(VerifiedApplePair {
        still: still_heic,
        video: movie,
    })
}

/// Result of an in-memory Google Motion Photo export.
#[derive(Debug, Clone)]
pub struct MotionPhotoExport {
    pub bytes: Vec<u8>,
    /// Actual produced container (`google-heic` or `google-jpeg`).
    pub container: String,
    /// MIME type declared for the embedded video (`video/quicktime` or
    /// `video/mp4`), derived from the video bitstream rather than the file name.
    pub video_mime: String,
    /// Byte range of the complete embedded video inside `bytes`.  For HEIC the
    /// range starts after the 8-byte `mpvd` header; for JPEG it starts directly
    /// after the final JPEG EOI and its directory padding.
    pub video_range: ByteRange,
    /// Byte range of the still-image part inside `bytes`.
    pub still_range: ByteRange,
    pub presentation_timestamp_us: Option<i64>,
    pub presentation_timestamp_source: PresentationTimestampSource,
    /// HEIF metadata item carrying the merged primary-image XMP.  `None` for JPEG.
    pub xmp_item_id: Option<u32>,
}

/// Result of a transactional file publication.
#[derive(Debug, Clone)]
pub struct MotionPhotoFileExport {
    pub output_path: PathBuf,
    pub container: String,
    pub video_mime: String,
    pub video_range: ByteRange,
    pub presentation_timestamp_us: Option<i64>,
    pub presentation_timestamp_source: PresentationTimestampSource,
}

// ---------------------------------------------------------------------------
// Apple timed-metadata track parsing
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct SampleTableRow {
    pts_units: i128,
    offset: u64,
    size: u32,
    description_index: u32,
}

fn read_u32_at(data: &[u8], offset: usize, what: &str) -> Result<u32, String> {
    let bytes = data
        .get(offset..offset + 4)
        .ok_or_else(|| format!("truncated {what}"))?;
    Ok(u32::from_be_bytes(bytes.try_into().unwrap()))
}

fn read_i32_at(data: &[u8], offset: usize, what: &str) -> Result<i32, String> {
    Ok(read_u32_at(data, offset, what)? as i32)
}

fn read_u64_at(data: &[u8], offset: usize, what: &str) -> Result<u64, String> {
    let bytes = data
        .get(offset..offset + 8)
        .ok_or_else(|| format!("truncated {what}"))?;
    Ok(u64::from_be_bytes(bytes.try_into().unwrap()))
}

fn read_i64_at(data: &[u8], offset: usize, what: &str) -> Result<i64, String> {
    Ok(read_u64_at(data, offset, what)? as i64)
}

fn require_table_bytes(end: usize, cursor: usize, needed: usize, what: &str) -> Result<(), String> {
    if cursor.checked_add(needed).is_none_or(|limit| limit > end) {
        return Err(format!("truncated {what}"));
    }
    Ok(())
}

fn parse_stts_units(moov: &[u8], stbl: &MovBox) -> Result<Vec<u64>, String> {
    let stts = direct_child(moov, stbl, b"stts")?;
    let start = stts.payload_offset();
    require_table_bytes(stts.end(), start, 8, "stts header")?;
    let count = read_u32_at(moov, start + 4, "stts entry count")? as usize;
    if count > MAX_METADATA_SAMPLES {
        return Err("stts entry count exceeds safety limit".into());
    }
    let mut cursor = start + 8;
    let mut out = Vec::new();
    let mut clock = 0u64;
    for _ in 0..count {
        require_table_bytes(stts.end(), cursor, 8, "stts entries")?;
        let sample_count = read_u32_at(moov, cursor, "stts sample count")? as usize;
        let delta = read_u32_at(moov, cursor + 4, "stts sample delta")? as u64;
        cursor += 8;
        if sample_count > MAX_METADATA_SAMPLES.saturating_sub(out.len()) {
            return Err("sample table exceeds safety limit".into());
        }
        for _ in 0..sample_count {
            out.push(clock);
            clock = clock.checked_add(delta).ok_or("stts timeline overflow")?;
        }
    }
    if cursor != stts.end() {
        // Some encoders pad tables. Extra bytes are not meaningful sample timing
        // data, but a short table already failed above.
    }
    Ok(out)
}

fn parse_ctts_offsets(moov: &[u8], stbl: &MovBox, sample_count: usize) -> Result<Vec<i64>, String> {
    let Some(ctts) = scan_boxes(moov, stbl.payload_offset(), stbl.end())?
        .into_iter()
        .find(|b| &b.kind == b"ctts")
    else {
        return Ok(vec![0; sample_count]);
    };
    let start = ctts.payload_offset();
    require_table_bytes(ctts.end(), start, 8, "ctts header")?;
    let version = *moov.get(start).ok_or("truncated ctts version")?;
    if version > 1 {
        return Err(format!("unsupported ctts version {version}"));
    }
    let count = read_u32_at(moov, start + 4, "ctts entry count")? as usize;
    if count > MAX_METADATA_SAMPLES {
        return Err("ctts entry count exceeds safety limit".into());
    }
    let mut cursor = start + 8;
    let mut out = Vec::new();
    for _ in 0..count {
        require_table_bytes(ctts.end(), cursor, 8, "ctts entries")?;
        let sample_count = read_u32_at(moov, cursor, "ctts sample count")? as usize;
        let raw = read_u32_at(moov, cursor + 4, "ctts composition offset")?;
        let offset = if version == 1 {
            raw as i32 as i64
        } else {
            raw as i64
        };
        cursor += 8;
        if sample_count > MAX_METADATA_SAMPLES.saturating_sub(out.len()) {
            return Err("ctts table exceeds safety limit".into());
        }
        out.extend(std::iter::repeat_n(offset, sample_count));
    }
    if out.len() < sample_count {
        return Err("ctts table has fewer entries than stsz".into());
    }
    out.truncate(sample_count);
    Ok(out)
}

pub(crate) fn parse_sample_sizes(moov: &[u8], stbl: &MovBox) -> Result<Vec<u32>, String> {
    let stsz = direct_child(moov, stbl, b"stsz")?;
    let start = stsz.payload_offset();
    require_table_bytes(stsz.end(), start, 12, "stsz header")?;
    let uniform = read_u32_at(moov, start + 4, "stsz sample size")?;
    let count = read_u32_at(moov, start + 8, "stsz sample count")? as usize;
    if count > MAX_METADATA_SAMPLES {
        return Err("sample count exceeds safety limit".into());
    }
    if uniform != 0 {
        return Ok(vec![uniform; count]);
    }
    let mut cursor = start + 12;
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        require_table_bytes(stsz.end(), cursor, 4, "stsz entries")?;
        out.push(read_u32_at(moov, cursor, "stsz sample entry")?);
        cursor += 4;
    }
    Ok(out)
}

pub(crate) fn parse_chunk_offsets(moov: &[u8], stbl: &MovBox) -> Result<Vec<u64>, String> {
    if let Some(stco) = scan_boxes(moov, stbl.payload_offset(), stbl.end())?
        .into_iter()
        .find(|b| &b.kind == b"stco")
    {
        let start = stco.payload_offset();
        require_table_bytes(stco.end(), start, 8, "stco header")?;
        let count = read_u32_at(moov, start + 4, "stco entry count")? as usize;
        if count > MAX_METADATA_SAMPLES {
            return Err("chunk count exceeds safety limit".into());
        }
        let mut cursor = start + 8;
        let mut out = Vec::with_capacity(count);
        for _ in 0..count {
            require_table_bytes(stco.end(), cursor, 4, "stco entries")?;
            out.push(read_u32_at(moov, cursor, "stco entry")? as u64);
            cursor += 4;
        }
        return Ok(out);
    }
    let co64 = direct_child(moov, stbl, b"co64")?;
    let start = co64.payload_offset();
    require_table_bytes(co64.end(), start, 8, "co64 header")?;
    let count = read_u32_at(moov, start + 4, "co64 entry count")? as usize;
    if count > MAX_METADATA_SAMPLES {
        return Err("chunk count exceeds safety limit".into());
    }
    let mut cursor = start + 8;
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        require_table_bytes(co64.end(), cursor, 8, "co64 entries")?;
        out.push(read_u64_at(moov, cursor, "co64 entry")?);
        cursor += 8;
    }
    Ok(out)
}

fn parse_stsc(moov: &[u8], stbl: &MovBox) -> Result<Vec<(u32, u32, u32)>, String> {
    let stsc = direct_child(moov, stbl, b"stsc")?;
    let start = stsc.payload_offset();
    require_table_bytes(stsc.end(), start, 8, "stsc header")?;
    let count = read_u32_at(moov, start + 4, "stsc entry count")? as usize;
    if count == 0 || count > MAX_METADATA_SAMPLES {
        return Err("invalid stsc entry count".into());
    }
    let mut cursor = start + 8;
    let mut out = Vec::with_capacity(count);
    let mut previous_first = 0u32;
    for _ in 0..count {
        require_table_bytes(stsc.end(), cursor, 12, "stsc entries")?;
        let first_chunk = read_u32_at(moov, cursor, "stsc first chunk")?;
        let samples_per_chunk = read_u32_at(moov, cursor + 4, "stsc samples per chunk")?;
        let description_index = read_u32_at(moov, cursor + 8, "stsc sample description")?;
        if first_chunk == 0 || first_chunk <= previous_first || samples_per_chunk == 0 {
            return Err("invalid stsc entry ordering".into());
        }
        previous_first = first_chunk;
        out.push((first_chunk, samples_per_chunk, description_index));
        cursor += 12;
    }
    Ok(out)
}

fn parse_sample_table(moov: &[u8], track: &MovBox) -> Result<Vec<SampleTableRow>, String> {
    let mdia = direct_child(moov, track, b"mdia")?;
    let minf = direct_child(moov, &mdia, b"minf")?;
    let stbl = direct_child(moov, &minf, b"stbl")?;
    let sizes = parse_sample_sizes(moov, &stbl)?;
    let dts = parse_stts_units(moov, &stbl)?;
    if dts.len() != sizes.len() {
        return Err(format!(
            "stts/stsz sample-count mismatch ({} vs {})",
            dts.len(),
            sizes.len()
        ));
    }
    let ctts = parse_ctts_offsets(moov, &stbl, sizes.len())?;
    let chunks = parse_chunk_offsets(moov, &stbl)?;
    let stsc = parse_stsc(moov, &stbl)?;

    let mut rows: Vec<Option<SampleTableRow>> = vec![None; sizes.len()];
    let mut sample_index = 0usize;
    for (chunk_zero, chunk_offset) in chunks.iter().enumerate() {
        let chunk_number = chunk_zero as u32 + 1;
        let Some(&(first_chunk, samples_per_chunk, description_index)) = stsc
            .iter()
            .rev()
            .find(|(first, _, _)| *first <= chunk_number)
        else {
            return Err("stsc does not cover the first chunk".into());
        };
        debug_assert!(first_chunk <= chunk_number);
        let mut cursor = *chunk_offset;
        for _ in 0..samples_per_chunk {
            if sample_index >= sizes.len() {
                return Err("stsc maps more samples than stsz declares".into());
            }
            let size = sizes[sample_index];
            rows[sample_index] = Some(SampleTableRow {
                pts_units: dts[sample_index] as i128 + ctts[sample_index] as i128,
                offset: cursor,
                size,
                description_index,
            });
            cursor = cursor
                .checked_add(size as u64)
                .ok_or("sample chunk offset overflow")?;
            sample_index += 1;
        }
    }
    if sample_index != sizes.len() {
        return Err("stsc maps fewer samples than stsz declares".into());
    }
    rows.into_iter()
        .map(|row| row.ok_or_else(|| "incomplete sample table".to_string()))
        .collect()
}

fn metadata_still_key_ids(moov: &[u8], track: &MovBox) -> Result<Vec<(u32, u32)>, String> {
    let mdia = direct_child(moov, track, b"mdia")?;
    let minf = direct_child(moov, &mdia, b"minf")?;
    let stbl = direct_child(moov, &minf, b"stbl")?;
    let stsd = direct_child(moov, &stbl, b"stsd")?;
    let start = stsd.payload_offset();
    require_table_bytes(stsd.end(), start, 8, "stsd header")?;
    let entry_count = read_u32_at(moov, start + 4, "stsd entry count")? as usize;
    let entries_start = start + 8;
    if entry_count == 0 {
        return Err("metadata track has no sample description".into());
    }
    let entries = scan_boxes(moov, entries_start, stsd.end())?;
    if entries.len() < entry_count {
        return Err("truncated metadata sample descriptions".into());
    }

    let mut out = Vec::new();
    for (index, entry) in entries.iter().take(entry_count).enumerate() {
        let description_index = index as u32 + 1;
        if &entry.kind != b"mebx" {
            // `mett` is the older keyed-metadata sample entry used by Android.
            // It does not carry the Apple `mebx/keys` key index; Android cover
            // consistency is handled by the video-frame-metadata parser below.
            continue;
        }
        // mebx is a sample entry: 6 reserved bytes + data-reference index.
        let children_start = entry.payload_offset() + 8;
        if children_start > entry.end() {
            return Err("truncated mebx sample entry".into());
        }
        let Some(keys) = scan_boxes(moov, children_start, entry.end())?
            .into_iter()
            .find(|b| &b.kind == b"keys")
        else {
            continue;
        };
        // `mebx/keys` is a concatenation of key atoms whose box type is the
        // numeric local key id.  Unlike movie-level `meta/keys`, there is no
        // full-box header or entry-count prefix here.
        for key_box in scan_boxes(moov, keys.payload_offset(), keys.end())? {
            let local_id = u32::from_be_bytes(key_box.kind);
            let Ok(keyd) = direct_child(moov, &key_box, b"keyd") else {
                continue;
            };
            let payload = &moov[keyd.payload_offset()..keyd.end()];
            if payload.len() < 4 || &payload[..4] != b"mdta" {
                continue;
            }
            let name = payload[4..]
                .split(|byte| *byte == 0)
                .next()
                .unwrap_or(&payload[4..]);
            if name == APPLE_STILL_IMAGE_TIME_KEY {
                out.push((description_index, local_id));
            }
        }
    }
    Ok(out)
}

fn sample_metadata_boxes(sample: &[u8]) -> Result<Vec<(u32, &[u8])>, String> {
    let mut out = Vec::new();
    let mut cursor = 0usize;
    while cursor < sample.len() {
        if cursor + 8 > sample.len() {
            return Err("truncated timed-metadata sample item".into());
        }
        let size32 = read_u32_at(sample, cursor, "timed-metadata sample item")? as usize;
        let local_id = u32::from_be_bytes(
            sample[cursor + 4..cursor + 8]
                .try_into()
                .map_err(|_| "invalid timed-metadata sample item")?,
        );
        let (size, header) = if size32 == 1 {
            if cursor + 16 > sample.len() {
                return Err("truncated extended timed-metadata item".into());
            }
            let large = read_u64_at(sample, cursor + 8, "timed-metadata sample item")?;
            let size = usize::try_from(large)
                .map_err(|_| "invalid extended timed-metadata item size".to_string())?;
            (size, 16usize)
        } else {
            (size32, 8usize)
        };
        if size < header || size > sample.len().saturating_sub(cursor) {
            return Err("invalid timed-metadata sample item size".into());
        }
        out.push((local_id, &sample[cursor + header..cursor + size]));
        cursor += size;
    }
    Ok(out)
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct EditListEntry {
    pub(crate) segment_duration: u64,
    pub(crate) media_time: i64,
    /// Signed 16.16 playback rate.
    pub(crate) rate: i32,
}

impl EditListEntry {
    /// Position within a nonempty edit, in media ticks. Test the end
    /// boundary before rounding between the movie and media clocks.
    fn media_delta(
        &self,
        pts: i128,
        movie_ts: i128,
        media_ts: i128,
    ) -> Result<Option<i128>, String> {
        if self.rate != 1 << 16 {
            return Err("unsupported metadata edit-list playback rate".into());
        }
        let delta = pts - self.media_time as i128;
        Ok(
            (delta >= 0 && delta * movie_ts < self.segment_duration as i128 * media_ts)
                .then_some(delta),
        )
    }
}

pub(crate) fn parse_edit_list(moov: &[u8], track: &MovBox) -> Result<Vec<EditListEntry>, String> {
    let Ok(edts) = direct_child(moov, track, b"edts") else {
        return Ok(Vec::new());
    };
    let Ok(elst) = direct_child(moov, &edts, b"elst") else {
        return Ok(Vec::new());
    };
    let start = elst.payload_offset();
    require_table_bytes(elst.end(), start, 8, "elst header")?;
    let version = *moov.get(start).ok_or("truncated elst version")?;
    if version > 1 {
        return Err(format!("unsupported elst version {version}"));
    }
    let count = read_u32_at(moov, start + 4, "elst entry count")? as usize;
    if count > 4096 {
        return Err("edit list exceeds safety limit".into());
    }
    let mut cursor = start + 8;
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        require_table_bytes(
            elst.end(),
            cursor,
            if version == 1 { 20 } else { 12 },
            "elst entries",
        )?;
        let (segment_duration, media_time) = if version == 1 {
            let duration = read_u64_at(moov, cursor, "elst segment duration")?;
            let media_time = read_i64_at(moov, cursor + 8, "elst media time")?;
            cursor += 16;
            (duration, media_time)
        } else {
            let duration = read_u32_at(moov, cursor, "elst segment duration")? as u64;
            let media_time = read_i32_at(moov, cursor + 4, "elst media time")? as i64;
            cursor += 8;
            (duration, media_time)
        };
        let rate = read_u32_at(moov, cursor, "elst media rate")? as i32;
        cursor += 4;
        out.push(EditListEntry {
            segment_duration,
            media_time,
            rate,
        });
    }
    Ok(out)
}

pub(crate) fn round_ratio_to_i64(numerator: i128, denominator: i128) -> Result<i64, String> {
    if denominator <= 0 {
        return Err("invalid timescale denominator".into());
    }
    let rounded = if numerator >= 0 {
        (numerator + denominator / 2) / denominator
    } else {
        -((-numerator + denominator / 2) / denominator)
    };
    if rounded < i64::MIN as i128 || rounded > i64::MAX as i128 {
        return Err("presentation timestamp overflow".into());
    }
    Ok(rounded as i64)
}

/// Convert a metadata sample presentation time in media units to movie-timeline
/// microseconds, honouring the track edit list.  Returns `Ok(None)` when the
/// sample is outside every normal edit and therefore has no trustworthy movie
/// timeline position.
pub(crate) fn media_pts_to_movie_timeline_us(
    moov: &[u8],
    track: &MovBox,
    pts_units: i128,
) -> Result<Option<i64>, String> {
    let media_timescale = mdhd_timescale(moov, track)? as i128;
    let (movie_ts, _) = movie_timescale(moov)?;
    let movie_ts = movie_ts as i128;
    let edits = parse_edit_list(moov, track)?;
    if edits.is_empty() {
        return round_ratio_to_i64(pts_units * 1_000_000, media_timescale).map(Some);
    }

    let mut movie_cursor = 0i128;
    for edit in edits {
        if edit.media_time == -1 {
            movie_cursor += edit.segment_duration as i128;
            continue;
        }
        if let Some(delta) = edit.media_delta(pts_units, movie_ts, media_timescale)? {
            let numerator =
                movie_cursor * media_timescale * 1_000_000 + delta * movie_ts * 1_000_000;
            let denominator = movie_ts * media_timescale;
            return round_ratio_to_i64(numerator, denominator).map(Some);
        }
        movie_cursor += edit.segment_duration as i128;
    }
    Ok(None)
}

/// Read the Apple `com.apple.quicktime.still-image-time` marker sample.
///
/// The sample payload is only a marker (iPhone files normally store int8 -1);
/// the timestamp is the sample's presentation time mapped through the metadata
/// track timescale and edit list.  No frame-rate inference is used.
pub fn apple_still_image_time_us(video: &[u8]) -> Result<Option<i64>, String> {
    let top = scan_boxes(video, 0, video.len())?;
    let moov_boxes: Vec<_> = top.iter().filter(|b| &b.kind == b"moov").collect();
    if moov_boxes.len() != 1 {
        return Err(format!(
            "video must contain exactly one moov box, found {}",
            moov_boxes.len()
        ));
    }
    let moov_box = moov_boxes[0];
    let moov = &video[moov_box.offset..moov_box.end()];
    let root = MovBox {
        offset: 0,
        size: moov.len(),
        kind: *b"moov",
        header_size: 8,
    };
    let tracks = scan_boxes(moov, root.payload_offset(), root.end())?
        .into_iter()
        .filter(|b| &b.kind == b"trak")
        .collect::<Vec<_>>();

    let mut timestamps = Vec::new();
    for track in &tracks {
        if handler_type(moov, track)? != *b"meta" {
            continue;
        }
        let key_ids = metadata_still_key_ids(moov, track)?;
        if key_ids.is_empty() {
            continue;
        }
        let rows = parse_sample_table(moov, track)?;
        for row in rows {
            if !key_ids
                .iter()
                .any(|(description, _)| *description == row.description_index)
            {
                continue;
            }
            let start = row.offset as usize;
            let end = start
                .checked_add(row.size as usize)
                .ok_or("metadata sample range overflow")?;
            let sample = video
                .get(start..end)
                .ok_or("metadata sample range outside video")?;
            for (local_id, payload) in sample_metadata_boxes(sample)? {
                let matches_key = key_ids.iter().any(|(description, key)| {
                    *description == row.description_index && *key == local_id
                });
                // Apple writes the still-image marker as a one-byte signed -1.
                // The payload value is deliberately not interpreted as time.
                if matches_key && payload == [0xff] {
                    if let Some(timestamp) =
                        media_pts_to_movie_timeline_us(moov, track, row.pts_units)?
                    {
                        timestamps.push(timestamp);
                    }
                }
            }
        }
    }

    if timestamps.is_empty() {
        return Ok(None);
    }
    let first = timestamps[0];
    if timestamps.iter().any(|value| (*value - first).abs() > 1) {
        return Err("ambiguous still-image-time metadata samples".into());
    }
    Ok(Some(first))
}

fn handler_type(moov: &[u8], track: &MovBox) -> Result<[u8; 4], String> {
    crate::live_photo::handler_type(moov, track)
}

// ---------------------------------------------------------------------------
// Android `application/motionphoto-image-meta` consistency check
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
struct Descriptor<'a> {
    tag: u8,
    payload: &'a [u8],
    next: usize,
}

/// Parse one ISO/IEC 14496-1 expandable descriptor.  The size uses the
/// standard seven-bit continuation encoding (one to four bytes).
fn parse_descriptor(data: &[u8], offset: usize) -> Result<Descriptor<'_>, String> {
    if offset + 2 > data.len() {
        return Err("truncated Motion Photo metadata descriptor".into());
    }
    let tag = data[offset];
    let mut cursor = offset + 1;
    let mut size = 0usize;
    let mut terminated = false;
    for _ in 0..4 {
        let byte = *data
            .get(cursor)
            .ok_or("truncated Motion Photo descriptor size")?;
        cursor += 1;
        size = (size << 7) | (byte & 0x7f) as usize;
        if byte & 0x80 == 0 {
            terminated = true;
            break;
        }
    }
    if !terminated {
        return Err("Motion Photo descriptor size is too long".into());
    }
    let end = cursor
        .checked_add(size)
        .ok_or("Motion Photo descriptor size overflow")?;
    if end > data.len() {
        return Err("Motion Photo descriptor payload is truncated".into());
    }
    Ok(Descriptor {
        tag,
        payload: &data[cursor..end],
        next: end,
    })
}

fn parse_frame_score_timestamp(payload: &[u8]) -> Result<i64, String> {
    if payload.len() != 12 {
        return Err("MotionPhotoFrameScoreDescriptor has an invalid length".into());
    }
    // payload[0..4] is the float score.  The timestamp is big-endian int64.
    Ok(i64::from_be_bytes(
        payload[4..12]
            .try_into()
            .map_err(|_| "invalid frame score timestamp")?,
    ))
}

/// Extract `primaryImageFrameScoreDescr.presentationTimestampUs` from the
/// optional Android `MotionPhotoMetadataDescriptor` sample.  A return value of
/// `-1` is meaningful: the track is present but intentionally unspecified.
fn parse_android_motion_photo_metadata_sample(sample: &[u8]) -> Result<i64, String> {
    let top = parse_descriptor(sample, 0)?;
    if top.tag != 0xC0 {
        return Err(
            "Motion Photo metadata sample does not start with MotionPhotoMetadataDescrTag".into(),
        );
    }
    if top.next != sample.len() {
        return Err("Motion Photo metadata sample has trailing bytes".into());
    }
    let mut cursor = 0usize;
    while cursor < top.payload.len() {
        let child = parse_descriptor(top.payload, cursor)?;
        if child.tag != 0xC1 {
            cursor = child.next;
            continue;
        }
        if child.payload.len() < 5 {
            return Err("MotionPhotoScoreDescriptor is truncated".into());
        }
        // modelVersion is a u32, followed by primaryImageFrameScoreDescr.
        let primary = parse_descriptor(child.payload, 4)?;
        if primary.tag != 0xC3 {
            return Err("MotionPhotoScoreDescriptor lacks primaryImageFrameScoreDescr".into());
        }
        return parse_frame_score_timestamp(primary.payload);
    }
    Err("Motion Photo metadata lacks MotionPhotoScoreDescrTag".into())
}

fn metadata_track_has_motionphoto_mett(moov: &[u8], track: &MovBox) -> Result<bool, String> {
    let mdia = direct_child(moov, track, b"mdia")?;
    let minf = direct_child(moov, &mdia, b"minf")?;
    let stbl = direct_child(moov, &minf, b"stbl")?;
    let stsd = direct_child(moov, &stbl, b"stsd")?;
    let start = stsd.payload_offset();
    require_table_bytes(stsd.end(), start, 8, "stsd header")?;
    let count = read_u32_at(moov, start + 4, "stsd entry count")? as usize;
    if count == 0 {
        return Ok(false);
    }
    let entries = scan_boxes(moov, start + 8, stsd.end())?;
    if entries.len() < count {
        return Err("truncated Android metadata sample descriptions".into());
    }
    for entry in entries.iter().take(count) {
        if &entry.kind != b"mett" {
            continue;
        }
        // MetadataSampleEntry: six reserved bytes + data_reference_index,
        // followed by a NUL-terminated MIME type.
        let mime_start = entry.payload_offset() + 8;
        if mime_start > entry.end() {
            return Err("truncated mett sample entry".into());
        }
        let mime_bytes = &moov[mime_start..entry.end()];
        let mime = mime_bytes
            .split(|byte| *byte == 0)
            .next()
            .unwrap_or(mime_bytes);
        return Ok(mime == b"application/motionphoto-image-meta");
    }
    Ok(false)
}

fn first_video_track_frame_times_us(video: &[u8]) -> Result<Vec<i64>, String> {
    let top = scan_boxes(video, 0, video.len())?;
    let moov_box = top
        .iter()
        .find(|b| &b.kind == b"moov")
        .ok_or("video lacks a moov box")?;
    let moov = &video[moov_box.offset..moov_box.end()];
    let root = MovBox {
        offset: 0,
        size: moov.len(),
        kind: *b"moov",
        header_size: 8,
    };
    let tracks = scan_boxes(moov, root.payload_offset(), root.end())?
        .into_iter()
        .filter(|b| &b.kind == b"trak")
        .collect::<Vec<_>>();
    for track in &tracks {
        if crate::live_photo::handler_type(moov, track)? != *b"vide" {
            continue;
        }
        let mut out = Vec::new();
        for row in parse_sample_table(moov, track)? {
            if let Some(us) = media_pts_to_movie_timeline_us(moov, track, row.pts_units)? {
                out.push(us);
            }
        }
        out.sort_unstable();
        out.dedup();
        return Ok(out);
    }
    Err("video has no primary video track".into())
}

/// Read the optional Android Motion Photo metadata track timestamp.  `None`
/// means the track is absent; `Some(-1)` means present-but-unspecified.
fn android_motion_photo_metadata_timestamp_us(video: &[u8]) -> Result<Option<i64>, String> {
    let top = scan_boxes(video, 0, video.len())?;
    let Some(moov_box) = top.iter().find(|b| &b.kind == b"moov") else {
        return Ok(None);
    };
    let moov = &video[moov_box.offset..moov_box.end()];
    let root = MovBox {
        offset: 0,
        size: moov.len(),
        kind: *b"moov",
        header_size: 8,
    };
    let tracks = scan_boxes(moov, root.payload_offset(), root.end())?
        .into_iter()
        .filter(|b| &b.kind == b"trak")
        .collect::<Vec<_>>();
    let mut found = None;
    for track in &tracks {
        if crate::live_photo::handler_type(moov, track)? != *b"meta" {
            continue;
        }
        if !metadata_track_has_motionphoto_mett(moov, track)? {
            continue;
        }
        if found.is_some() {
            return Err("video contains multiple Android Motion Photo metadata tracks".into());
        }
        let rows = parse_sample_table(moov, track)?;
        if rows.len() != 1 {
            return Err(
                "Android Motion Photo metadata track must contain exactly one sample".into(),
            );
        }
        let row = &rows[0];
        let start = row.offset as usize;
        let end = start
            .checked_add(row.size as usize)
            .ok_or("Android metadata sample range overflow")?;
        let sample = video
            .get(start..end)
            .ok_or("Android metadata sample range outside video")?;
        found = Some(parse_android_motion_photo_metadata_sample(sample)?);
    }
    Ok(found)
}

fn validate_android_timestamp_is_video_frame(video: &[u8], timestamp: i64) -> Result<(), String> {
    let frames = first_video_track_frame_times_us(video)?;
    if !frames.iter().any(|frame| (*frame - timestamp).abs() <= 1) {
        return Err(format!(
            "Android Motion Photo metadata timestamp {timestamp} does not match a video frame presentation time"
        ));
    }
    Ok(())
}

/// Determine the cover timestamp.  Apple timed metadata is authoritative when
/// present.  If Android's optional machine-scoring metadata track exists, the
/// XMP timestamp written later must equal its
/// `primaryImageFrameScoreDescr.presentationTimestampUs`; contradictions are
/// rejected rather than writing a non-compliant file.
pub fn cover_timestamp_us(
    video: &[u8],
) -> Result<(Option<i64>, PresentationTimestampSource), String> {
    let apple = apple_still_image_time_us(video)?;
    let android = android_motion_photo_metadata_timestamp_us(video)?;
    if let Some(timestamp) = android.filter(|timestamp| *timestamp >= 0) {
        validate_android_timestamp_is_video_frame(video, timestamp)?;
    }
    match (apple, android) {
        (Some(apple_ts), Some(android_ts)) if android_ts >= 0 => {
            if android_ts != apple_ts {
                return Err(format!(
                    "Android Motion Photo metadata timestamp {android_ts} does not match Apple still-image time {apple_ts}"
                ));
            }
            Ok((Some(apple_ts), PresentationTimestampSource::AppleStillImageTime))
        }
        (Some(_), Some(-1)) => Err(
            "video has an unspecified Android Motion Photo timestamp but a contradictory Apple still-image time"
                .into(),
        ),
        (Some(apple_ts), _) => Ok((Some(apple_ts), PresentationTimestampSource::AppleStillImageTime)),
        (None, Some(android_ts)) if android_ts >= 0 => {
            Ok((Some(android_ts), PresentationTimestampSource::AndroidVideoFrameMetadata))
        }
        (None, Some(-1)) | (None, None) => Ok((None, PresentationTimestampSource::Unknown)),
        (None, Some(invalid)) => Err(format!(
            "invalid negative Android Motion Photo metadata timestamp {invalid}"
        )),
    }
}

// ---------------------------------------------------------------------------
// Google Camera XMP
// ---------------------------------------------------------------------------

fn xml_escape_attr(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('"', "&quot;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

fn container_item_xml(semantic: &str, mime: &str, length: u64, padding: Option<u64>) -> String {
    let padding_attr = padding
        .map(|padding| format!(" Item:Padding=\"{padding}\""))
        .unwrap_or_default();
    format!(
        "<rdf:li rdf:parseType=\"Resource\"><Container:Item Item:Mime=\"{}\" Item:Semantic=\"{}\" Item:Length=\"{}\"{}/></rdf:li>",
        xml_escape_attr(mime),
        xml_escape_attr(semantic),
        length,
        padding_attr,
    )
}

/// Build the namespace-aware Google motion description fragment inserted into
/// the primary XMP's `rdf:RDF` element.  `gainmap_length` is the exact final
/// second-JPEG byte count supplied by the JPEG/MPF owner when the primary
/// image is an Ultra HDR dual JPEG.
pub(crate) fn google_motion_description(
    still_mime: &str,
    primary_padding: u64,
    gainmap_mime_and_length: Option<(&str, u64)>,
    video_mime: &str,
    video_length: u64,
    timestamp_us: Option<i64>,
) -> Result<String, String> {
    let timestamp_attr = timestamp_us
        .map(|value| format!(" GCamera:MotionPhotoPresentationTimestampUs=\"{value}\""))
        .unwrap_or_default();
    if video_length == 0 {
        return Err("Motion Photo video length must be non-zero".into());
    }
    let mut items = String::new();
    items.push_str(&container_item_xml(
        "Primary",
        still_mime,
        0,
        Some(primary_padding),
    ));
    if let Some((gainmap_mime, gainmap_length)) = gainmap_mime_and_length {
        if gainmap_length == 0 && still_mime != "image/heic" {
            // A HEIC gain item shares the primary container. A JPEG
            // auxiliary resource must be a separate, nonempty stream.
            return Err("gain map length must be non-zero".into());
        }
        items.push_str(&container_item_xml(
            "GainMap",
            gainmap_mime,
            gainmap_length,
            None,
        ));
    }
    items.push_str(&container_item_xml(
        "MotionPhoto",
        video_mime,
        video_length,
        None,
    ));
    Ok(format!(
        "<rdf:Description rdf:about=\"\" xmlns:GCamera=\"http://ns.google.com/photos/1.0/camera/\" xmlns:Container=\"http://ns.google.com/photos/1.0/container/\" xmlns:Item=\"http://ns.google.com/photos/1.0/container/item/\" GCamera:MotionPhoto=\"1\" GCamera:MotionPhotoVersion=\"1\"{timestamp_attr}><Container:Directory><rdf:Seq>{items}</rdf:Seq></Container:Directory></rdf:Description>"
    ))
}

/// Public XMP packet factory used by the JPEG/MPF owner (task A).  B owns the
/// motion directory and timestamp semantics; A owns merging this packet into
/// the primary JPEG and computing the final MPF layout.  `gainmap_length` must
/// include the second JPEG's own complete APP-segment layout.
pub fn google_jpeg_motion_xmp(
    gainmap_length: Option<u64>,
    video_mime: &str,
    video_length: u64,
    timestamp_us: Option<i64>,
) -> Result<Vec<u8>, String> {
    if matches!(gainmap_length, Some(0)) {
        return Err("gain map JPEG length must be non-zero".into());
    }
    if video_length == 0 {
        return Err("Motion Photo video length must be non-zero".into());
    }
    let gainmap = gainmap_length.map(|length| ("image/jpeg", length));
    merge_motion_xmp(
        None,
        "image/jpeg",
        0,
        gainmap,
        video_mime,
        video_length,
        timestamp_us,
    )
}

/// B-owned JPEG motion metadata handed to task A before JPEG assembly.
/// `xmp` is a complete primary-XMP packet.  A merges it into the primary JPEG,
/// while B later uses the other fields to validate exactly what was written.
#[derive(Debug, Clone)]
pub struct GoogleJpegMotionXmp {
    pub xmp: Vec<u8>,
    pub video_mime: String,
    pub video_length: u64,
    pub presentation_timestamp_us: Option<i64>,
    pub presentation_timestamp_source: PresentationTimestampSource,
}

/// Generate the JPEG Motion Photo XMP directly from the source video.  This is
/// the preferred A/B handoff because it prevents task A from having to
/// reimplement Apple/Android timestamp or QuickTime-vs-MP4 MIME rules.
/// `gainmap_length` must be A's final complete second-JPEG byte length,
/// including all APP segments and EOI.
pub fn google_jpeg_motion_xmp_for_video(
    video: &[u8],
    gainmap_length: Option<u64>,
) -> Result<GoogleJpegMotionXmp, String> {
    let video_mime = validate_video(video)?;
    let (timestamp, source) = cover_timestamp_us(video)?;
    let xmp = google_jpeg_motion_xmp(gainmap_length, video_mime, video.len() as u64, timestamp)?;
    Ok(GoogleJpegMotionXmp {
        xmp,
        video_mime: video_mime.to_string(),
        video_length: video.len() as u64,
        presentation_timestamp_us: timestamp,
        presentation_timestamp_source: source,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum XmpNamespace {
    Camera,
    Container,
    Rdf,
    Other,
}

fn namespace_kind(result: &ResolveResult<'_>, namespace: &str) -> bool {
    matches!(result, ResolveResult::Bound(Namespace(ns)) if *ns == namespace)
}

fn element_namespace(reader: &NsReader<&[u8]>, name: quick_xml::name::QName<'_>) -> XmpNamespace {
    let (resolved, _) = reader.resolver().resolve_element(name);
    if namespace_kind(&resolved, CAMERA_NS) {
        XmpNamespace::Camera
    } else if namespace_kind(&resolved, CONTAINER_NS) {
        XmpNamespace::Container
    } else if namespace_kind(&resolved, RDF_NS) {
        XmpNamespace::Rdf
    } else {
        XmpNamespace::Other
    }
}

fn is_camera_motion_attr(local: &str) -> bool {
    matches!(
        local,
        "MotionPhoto"
            | "MotionPhotoVersion"
            | "MotionPhotoPresentationTimestampUs"
            | "MicroVideo"
            | "MicroVideoVersion"
            | "MicroVideoOffset"
            | "MicroVideoPresentationTimestampUs"
    )
}

fn filtered_start(
    reader: &NsReader<&[u8]>,
    event: &BytesStart<'_>,
) -> Result<(BytesStart<'static>, bool), String> {
    let name = event.name().as_ref().to_string();
    let mut out = BytesStart::new(name);
    let mut removed_motion_attr = false;
    for attr in event.attributes() {
        let attr = attr.map_err(|error| format!("malformed XMP attribute: {error}"))?;
        let (ns, local) = reader.resolver().resolve_attribute(attr.key);
        if namespace_kind(&ns, CAMERA_NS) && is_camera_motion_attr(local.as_ref()) {
            removed_motion_attr = true;
            continue;
        }
        out.push_attribute(attr);
    }
    Ok((out, removed_motion_attr))
}

#[derive(Debug)]
enum XmpPiece {
    Node(XmpNode),
    Event(Event<'static>),
    Raw(Vec<u8>),
}

#[derive(Debug)]
struct XmpNode {
    start: BytesStart<'static>,
    end: BytesEnd<'static>,
    namespace: XmpNamespace,
    local_name: String,
    children: Vec<XmpPiece>,
    self_closed: bool,
    had_motion_attr: bool,
}

fn parse_xmp_node(
    reader: &mut NsReader<&[u8]>,
    element: &BytesStart<'_>,
    self_closed: bool,
) -> Result<XmpNode, String> {
    let namespace = element_namespace(reader, element.name());
    let local_name = element.local_name().as_ref().to_string();
    let (filtered, had_motion_attr) = filtered_start(reader, element)?;
    let end = filtered.to_end().into_owned();
    let mut node = XmpNode {
        start: filtered,
        end,
        namespace,
        local_name,
        children: Vec::new(),
        self_closed,
        had_motion_attr,
    };
    if self_closed {
        return Ok(node);
    }
    loop {
        let event = reader
            .read_event()
            .map_err(|error| format!("existing XMP is malformed: {error}"))?;
        match event {
            Event::Start(child) => {
                let child = parse_xmp_node(reader, &child, false)?;
                node.children.push(XmpPiece::Node(child));
            }
            Event::Empty(child) => {
                let child = parse_xmp_node(reader, &child, true)?;
                node.children.push(XmpPiece::Node(child));
            }
            Event::End(_) => return Ok(node),
            Event::Eof => return Err("existing XMP ends inside an element".into()),
            other => node.children.push(XmpPiece::Event(other.into_owned())),
        }
    }
}

fn meaningful_xmp_attr(attr: &quick_xml::events::attributes::Attribute<'_>) -> bool {
    let key = attr.key.as_ref();
    if key == "xmlns" || key.starts_with("xmlns:") {
        return false;
    }
    // An empty rdf:about is the normal structural wrapper used by Google XMP;
    // by itself it does not make an otherwise emptied motion description worth
    // keeping.  A non-empty about value is application metadata and is kept.
    if key == "rdf:about" && attr.value.as_ref().is_empty() {
        return false;
    }
    true
}

fn meaningful_xmp_event(event: &Event<'static>) -> bool {
    match event {
        Event::Text(text) => !text.as_ref().trim().is_empty(),
        Event::CData(_) | Event::Comment(_) | Event::PI(_) => true,
        _ => false,
    }
}

/// Remove old container directories and now-vacated motion descriptions.
/// The boolean result records whether the subtree originally contained motion
/// metadata; it lets parents distinguish useful unrelated content from the
/// empty shell left behind by stripping that metadata.
fn clean_xmp_node(mut node: XmpNode) -> (Option<XmpNode>, bool) {
    let mut had_motion = node.had_motion_attr;
    let mut kept = Vec::with_capacity(node.children.len());
    for child in node.children {
        match child {
            XmpPiece::Node(child_node) => {
                if child_node.namespace == XmpNamespace::Container
                    && child_node.local_name == "Directory"
                {
                    had_motion = true;
                    continue;
                }
                let (cleaned, child_had_motion) = clean_xmp_node(child_node);
                had_motion |= child_had_motion;
                if let Some(cleaned) = cleaned {
                    kept.push(XmpPiece::Node(cleaned));
                }
            }
            other => kept.push(other),
        }
    }
    node.children = kept;

    let has_meaningful_attrs = node
        .start
        .attributes()
        .flatten()
        .any(|attr| meaningful_xmp_attr(&attr));
    let has_meaningful_children = node.children.iter().any(|piece| match piece {
        XmpPiece::Node(_) => true,
        XmpPiece::Event(event) => meaningful_xmp_event(event),
        XmpPiece::Raw(_) => true,
    });
    if node.namespace == XmpNamespace::Rdf
        && node.local_name == "Description"
        && had_motion
        && !has_meaningful_attrs
        && !has_meaningful_children
    {
        return (None, true);
    }
    (Some(node), had_motion)
}

fn insert_motion_fragment(node: &mut XmpNode, fragment: &str) -> usize {
    if node.namespace == XmpNamespace::Rdf && node.local_name == "RDF" {
        node.children
            .push(XmpPiece::Raw(fragment.as_bytes().to_vec()));
        node.self_closed = false;
        return 1;
    }
    let mut inserted = 0;
    for child in &mut node.children {
        if let XmpPiece::Node(child) = child {
            inserted += insert_motion_fragment(child, fragment);
        }
    }
    inserted
}

fn write_xmp_node(writer: &mut Writer<Vec<u8>>, node: XmpNode) -> Result<(), String> {
    if node.self_closed && node.children.is_empty() {
        writer
            .write_event(Event::Empty(node.start))
            .map_err(|error| format!("failed to write XMP: {error}"))?;
        return Ok(());
    }
    let end = node.end;
    writer
        .write_event(Event::Start(node.start))
        .map_err(|error| format!("failed to write XMP: {error}"))?;
    for child in node.children {
        write_xmp_piece(writer, child)?;
    }
    writer
        .write_event(Event::End(end))
        .map_err(|error| format!("failed to write XMP: {error}"))?;
    Ok(())
}

fn write_xmp_piece(writer: &mut Writer<Vec<u8>>, piece: XmpPiece) -> Result<(), String> {
    match piece {
        XmpPiece::Node(node) => write_xmp_node(writer, node),
        XmpPiece::Event(event) => writer
            .write_event(event)
            .map_err(|error| format!("failed to write XMP: {error}")),
        XmpPiece::Raw(raw) => {
            writer.get_mut().extend_from_slice(&raw);
            Ok(())
        }
    }
}

/// Merge the Google motion declaration into an existing XMP packet.
///
/// Existing unrelated elements/attributes are streamed through unchanged at
/// the XML-event level.  Legacy or duplicate Google motion declarations are
/// removed before exactly one new declaration is inserted as a child of
/// `rdf:RDF`; vacated motion-only `rdf:Description` shells are removed rather
/// than growing the packet on every re-export.
pub(crate) fn merge_motion_xmp(
    existing_xmp: Option<&[u8]>,
    still_mime: &str,
    primary_padding: u64,
    gainmap_mime_and_length: Option<(&str, u64)>,
    video_mime: &str,
    video_length: u64,
    timestamp_us: Option<i64>,
) -> Result<Vec<u8>, String> {
    let fragment = google_motion_description(
        still_mime,
        primary_padding,
        gainmap_mime_and_length,
        video_mime,
        video_length,
        timestamp_us,
    )?;
    replace_motion_declaration(existing_xmp, Some(&fragment))
}

fn replace_motion_declaration(
    existing_xmp: Option<&[u8]>,
    replacement: Option<&str>,
) -> Result<Vec<u8>, String> {
    let Some(existing) = existing_xmp else {
        let fragment = replacement.ok_or("missing HEIF Motion Photo XMP")?;
        return Ok(format!(
            "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">{fragment}</rdf:RDF></x:xmpmeta>"
        ).into_bytes());
    };
    let upper: Vec<u8> = existing
        .iter()
        .map(|byte| byte.to_ascii_uppercase())
        .collect();
    if upper
        .windows(b"<!DOCTYPE".len())
        .any(|window| window == b"<!DOCTYPE")
        || upper
            .windows(b"<!ENTITY".len())
            .any(|window| window == b"<!ENTITY")
    {
        return Err("DTD/entity declarations are forbidden in Motion Photo XMP".into());
    }
    let text =
        std::str::from_utf8(existing).map_err(|_| "existing XMP is not UTF-8".to_string())?;
    let mut reader = NsReader::from_reader(text.as_bytes());
    reader.config_mut().check_end_names = true;
    let mut pieces = Vec::new();
    loop {
        let event = reader
            .read_event()
            .map_err(|error| format!("existing XMP is malformed: {error}"))?;
        match event {
            Event::Start(element) => {
                let node = parse_xmp_node(&mut reader, &element, false)?;
                pieces.push(XmpPiece::Node(node));
            }
            Event::Empty(element) => {
                let node = parse_xmp_node(&mut reader, &element, true)?;
                pieces.push(XmpPiece::Node(node));
            }
            Event::End(_) => return Err("existing XMP has an unmatched end element".into()),
            Event::Eof => break,
            other => pieces.push(XmpPiece::Event(other.into_owned())),
        }
    }

    let mut cleaned = Vec::with_capacity(pieces.len());
    for piece in pieces {
        match piece {
            XmpPiece::Node(node) => {
                let (node, _) = clean_xmp_node(node);
                if let Some(node) = node {
                    cleaned.push(XmpPiece::Node(node));
                }
            }
            other => cleaned.push(other),
        }
    }

    if let Some(fragment) = replacement {
        let mut insertions = 0;
        for piece in &mut cleaned {
            if let XmpPiece::Node(node) = piece {
                insertions += insert_motion_fragment(node, fragment);
            }
        }
        if insertions != 1 {
            return Err("existing XMP has no unique rdf:RDF element".into());
        }
    }
    let mut writer = Writer::new(Vec::new());
    for piece in cleaned {
        write_xmp_piece(&mut writer, piece)?;
    }
    Ok(writer.into_inner())
}

fn heif_has_mpvd(still: &[u8]) -> bool {
    scan_boxes(still, 0, still.len())
        .ok()
        .is_some_and(|boxes| boxes.iter().any(|b| &b.kind == b"mpvd"))
}

/// Drop a previous Google HEIC Motion Photo's embedded video so the still can
/// be upgraded and packaged again. Motion XMP left in the still is replaced
/// when the new Motion Photo is installed.
pub fn unpack_google_heic_still(still: &[u8]) -> Result<Vec<u8>, String> {
    match parse_motion_photo(still) {
        Ok(Some(asset)) if asset.source_kind == "androidHeifMotionPhotoV1" => {
            let end = asset.still_range.end as usize;
            if end > still.len() {
                return Err("existing Motion Photo still range is invalid".into());
            }
            Ok(still[..end].to_vec())
        }
        Ok(Some(_)) => Err("input still is already a non-HEIF Motion Photo".into()),
        Ok(None) => Ok(still.to_vec()),
        Err(error) => {
            if !heif_has_mpvd(still) {
                Ok(still.to_vec())
            } else {
                Err(format!(
                    "cannot inspect existing still Motion Photo metadata: {error}"
                ))
            }
        }
    }
}

/// Merge B-owned JPEG Motion Photo XMP into an existing primary XMP packet.
/// This is the same-crate integration point for task A; JPEG encoding, APP
/// segment ordering, and MPF remain outside this module.
pub fn merge_google_jpeg_motion_xmp(
    existing_xmp: Option<&[u8]>,
    gainmap_length: Option<u64>,
    video_mime: &str,
    video_length: u64,
    timestamp_us: Option<i64>,
) -> Result<Vec<u8>, String> {
    if matches!(gainmap_length, Some(0)) {
        return Err("gain map JPEG length must be non-zero".into());
    }
    merge_motion_xmp(
        existing_xmp,
        "image/jpeg",
        0,
        gainmap_length.map(|length| ("image/jpeg", length)),
        video_mime,
        video_length,
        timestamp_us,
    )
}

/// Same-crate A/B handoff when task A needs B to merge motion metadata into an
/// existing primary XMP packet.  The timestamp and video MIME are derived from
/// the actual video here, not duplicated in task A.
pub fn merge_google_jpeg_motion_xmp_for_video(
    existing_xmp: Option<&[u8]>,
    video: &[u8],
    gainmap_length: Option<u64>,
) -> Result<Vec<u8>, String> {
    let motion = google_jpeg_motion_xmp_for_video(video, gainmap_length)?;
    merge_motion_xmp(
        existing_xmp,
        "image/jpeg",
        0,
        gainmap_length.map(|length| ("image/jpeg", length)),
        &motion.video_mime,
        motion.video_length,
        motion.presentation_timestamp_us,
    )
}

// ---------------------------------------------------------------------------
// HEIF metadata item access and rewriting
// ---------------------------------------------------------------------------

fn strict_top_boxes(data: &[u8], what: &str) -> Result<Vec<MovBox>, String> {
    let boxes = scan_boxes(data, 0, data.len())?;
    if boxes.is_empty() {
        return Err(format!("{what} has no ISO BMFF boxes"));
    }
    Ok(boxes)
}

fn read_item_payload(
    data: &[u8],
    parsed: &isobmff::ParsedMeta,
    idat: Option<(usize, usize)>,
    item_id: u32,
) -> Result<Vec<u8>, String> {
    let entry = parsed
        .iloc_entries
        .iter()
        .find(|entry| entry.item_id == item_id)
        .ok_or_else(|| format!("item {item_id} has no iloc entry"))?;
    let mut out = Vec::new();
    for &(offset, length) in &entry.extents {
        let length = usize::try_from(length).map_err(|_| "item extent too large".to_string())?;
        let start = match entry.construction_method {
            0 => usize::try_from(offset).map_err(|_| "item extent offset too large".to_string())?,
            1 => {
                let (idat_start, idat_end) =
                    idat.ok_or("construction-method-1 item without idat")?;
                let relative = usize::try_from(offset)
                    .map_err(|_| "idat item extent offset too large".to_string())?;
                let start = idat_start
                    .checked_add(relative)
                    .ok_or("idat item extent overflow")?;
                if start
                    .checked_add(length)
                    .ok_or("idat item extent overflow")?
                    > idat_end
                {
                    return Err("idat item extent out of range".into());
                }
                start
            }
            method => return Err(format!("unsupported iloc construction method {method}")),
        };
        let end = start.checked_add(length).ok_or("item extent overflow")?;
        let bytes = data
            .get(start..end)
            .ok_or_else(|| format!("item {item_id} extent out of range"))?;
        out.extend_from_slice(bytes);
    }
    Ok(out)
}

fn looks_like_xmp(payload: &[u8]) -> bool {
    let mut start = 0usize;
    if payload.starts_with(&[0xef, 0xbb, 0xbf]) {
        start = 3;
    }
    while start < payload.len() && payload[start].is_ascii_whitespace() {
        start += 1;
    }
    if payload[start..].starts_with(b"<?xml") || payload[start..].starts_with(b"<?xpacket") {
        let Some(pos) = payload[start..]
            .windows(b"<x:xmpmeta".len())
            .position(|window| window == b"<x:xmpmeta")
            .or_else(|| {
                payload[start..]
                    .windows(b"<xmpmeta".len())
                    .position(|window| window == b"<xmpmeta")
            })
        else {
            return false;
        };
        return pos < 2048;
    }
    payload[start..].starts_with(b"<x:xmpmeta") || payload[start..].starts_with(b"<xmpmeta")
}

fn payload_has_motion_declaration(payload: &[u8]) -> bool {
    payload
        .windows(b"MotionPhoto".len())
        .any(|window| window == b"MotionPhoto")
        || payload
            .windows(b"MicroVideo".len())
            .any(|window| window == b"MicroVideo")
}

struct XmpItemCandidate {
    item_id: u32,
    payload: Vec<u8>,
    cdsc_to_primary: bool,
    has_motion_declaration: bool,
}

fn xmp_item_candidates(
    data: &[u8],
    parsed: &isobmff::ParsedMeta,
    idat: Option<(usize, usize)>,
) -> Result<Vec<XmpItemCandidate>, String> {
    let mut out = Vec::new();
    for item in &parsed.items {
        if item.itype != "mime" {
            continue;
        }
        let Some(entry) = parsed
            .iloc_entries
            .iter()
            .find(|entry| entry.item_id == item.item_id)
        else {
            continue;
        };
        let total_len = entry
            .extents
            .iter()
            .try_fold(0u64, |sum, (_, len)| sum.checked_add(*len));
        let Some(total_len) = total_len else {
            return Err("XMP item length overflow".into());
        };
        if total_len > MAX_XMP_ITEM_BYTES {
            continue;
        }
        let payload = read_item_payload(data, parsed, idat, item.item_id)?;
        if !looks_like_xmp(&payload) {
            continue;
        }
        let cdsc_to_primary = parsed.refs.iter().any(|reference| {
            reference.rtype == "cdsc"
                && reference.from == item.item_id
                && reference.to.contains(&parsed.primary_id)
        });
        let has_motion_declaration = payload_has_motion_declaration(&payload);
        out.push(XmpItemCandidate {
            item_id: item.item_id,
            payload,
            cdsc_to_primary,
            has_motion_declaration,
        });
    }
    Ok(out)
}

fn make_xmp_infe_box(item_id: u32) -> Vec<u8> {
    let mut payload = vec![2u8, 0, 0, 0];
    isobmff::write_u16be(item_id as u16, &mut payload);
    isobmff::write_u16be(0, &mut payload); // item_protection_index
    payload.extend_from_slice(b"mime");
    payload.extend_from_slice(b"xmp\0");
    payload.extend_from_slice(b"application/rdf+xml\0");
    payload.push(0);
    isobmff::make_box(b"infe", &payload)
}

fn dedupe_primary_cdsc(refs: &mut Vec<IrefEntry>, xmp_id: u32, primary_id: u32) {
    let mut merged: Option<IrefEntry> = None;
    let mut kept = Vec::with_capacity(refs.len() + 1);
    for reference in refs.drain(..) {
        if reference.rtype == "cdsc" && reference.from == xmp_id {
            let entry = merged.get_or_insert_with(|| IrefEntry {
                rtype: "cdsc".to_string(),
                from: xmp_id,
                to: Vec::new(),
            });
            for target in reference.to {
                if !entry.to.contains(&target) {
                    entry.to.push(target);
                }
            }
        } else {
            kept.push(reference);
        }
    }
    let mut entry = merged.unwrap_or(IrefEntry {
        rtype: "cdsc".to_string(),
        from: xmp_id,
        to: Vec::new(),
    });
    if !entry.to.contains(&primary_id) {
        entry.to.push(primary_id);
    }
    kept.push(entry);
    *refs = kept;
}

fn validate_extent_math(
    top: &[MovBox],
    parsed: &isobmff::ParsedMeta,
    mdat: &MovBox,
) -> Result<(), String> {
    for entry in &parsed.iloc_entries {
        if entry.data_reference_index != 0 {
            return Err(format!(
                "item {} uses an external data reference, refusing incomplete rewrite",
                entry.item_id
            ));
        }
        match entry.construction_method {
            0 => {
                for &(offset, length) in &entry.extents {
                    if length == 0 {
                        continue;
                    }
                    let end = offset.checked_add(length).ok_or("iloc extent overflow")?;
                    if offset < mdat.payload_offset() as u64 || end > mdat.end() as u64 {
                        return Err(format!(
                            "item {} has a file offset outside mdat; refusing unsafe rewrite",
                            entry.item_id
                        ));
                    }
                }
            }
            1 => {}
            method => {
                return Err(format!(
                    "unsupported iloc construction method {method} in source HEIC"
                ))
            }
        }
    }
    if top
        .iter()
        .any(|b| b.offset >= mdat.end() && !matches!(&b.kind, b"meta" | b"free"))
    {
        return Err("HEIC has unmapped boxes after mdat; refusing unsafe rewrite".into());
    }
    Ok(())
}

fn assemble_meta_box(
    still: &[u8],
    meta: &MovBox,
    children: &[MovBox],
    iinf: &[u8],
    iloc: &[u8],
    iref: Option<&[u8]>,
    idat: Option<&[u8]>,
) -> Vec<u8> {
    let mut payload = Vec::new();
    payload.extend_from_slice(&still[meta.payload_offset()..meta.payload_offset() + 4]);
    let had_iref = children.iter().any(|child| &child.kind == b"iref");
    let mut inserted_new_iref = false;
    for child in children {
        if let Some(iref) = iref {
            if !had_iref && !inserted_new_iref && &child.kind == b"idat" {
                payload.extend_from_slice(iref);
                inserted_new_iref = true;
            }
        }
        match &child.kind {
            b"iinf" => payload.extend_from_slice(iinf),
            b"iloc" => payload.extend_from_slice(iloc),
            b"iref" => {
                if let Some(iref) = iref {
                    payload.extend_from_slice(iref);
                    inserted_new_iref = true;
                }
            }
            b"idat" => {
                if let Some(idat) = idat {
                    payload.extend_from_slice(idat);
                } else {
                    payload.extend_from_slice(&still[child.offset..child.end()]);
                }
            }
            _ => payload.extend_from_slice(&still[child.offset..child.end()]),
        }
    }
    if let Some(iref) = iref {
        if !inserted_new_iref {
            payload.extend_from_slice(iref);
        }
    }
    crate::live_photo::make_box(b"meta", &payload)
}

fn normalize_removal_intervals(mut intervals: Vec<(u64, u64)>) -> Result<Vec<(u64, u64)>, String> {
    intervals.sort_unstable();
    let mut out: Vec<(u64, u64)> = Vec::new();
    for (start, end) in intervals {
        if end <= start {
            continue;
        }
        if let Some((_, last_end)) = out.last_mut() {
            if start <= *last_end {
                *last_end = (*last_end).max(end);
                continue;
            }
        }
        out.push((start, end));
    }
    if out.len() > 4096 {
        return Err("XMP removal extent count exceeds safety limit".into());
    }
    Ok(out)
}

fn removed_before(intervals: &[(u64, u64)], position: u64) -> u64 {
    let mut removed = 0u64;
    for &(start, end) in intervals {
        if position <= start {
            break;
        }
        removed += end.min(position).saturating_sub(start);
    }
    removed
}

fn trim_xmp_item_padding(mut payload: Vec<u8>) -> Vec<u8> {
    while payload.last() == Some(&0) {
        payload.pop();
    }
    payload
}

struct XmpSelection {
    item_id: Option<u32>,
    payload: Option<Vec<u8>>,
}

fn choose_xmp_item(
    still: &[u8],
    parsed: &isobmff::ParsedMeta,
    idat: Option<(usize, usize)>,
) -> Result<XmpSelection, String> {
    let candidates = xmp_item_candidates(still, parsed, idat)?;
    let motion: Vec<_> = candidates
        .iter()
        .filter(|candidate| candidate.has_motion_declaration)
        .collect();
    if motion.len() > 1 {
        return Err("source still contains multiple motion XMP packets".into());
    }
    if let Some(candidate) = motion.first() {
        return Ok(XmpSelection {
            item_id: Some(candidate.item_id),
            payload: Some(trim_xmp_item_padding(candidate.payload.clone())),
        });
    }
    let primary_associated: Vec<_> = candidates
        .iter()
        .filter(|candidate| candidate.cdsc_to_primary)
        .collect();
    if primary_associated.len() > 1 {
        return Err("source still has multiple primary-associated XMP items".into());
    }
    if let Some(candidate) = primary_associated.first() {
        return Ok(XmpSelection {
            item_id: Some(candidate.item_id),
            payload: Some(trim_xmp_item_padding(candidate.payload.clone())),
        });
    }
    Ok(XmpSelection {
        item_id: None,
        payload: None,
    })
}

/// Rewrite the HEIF still with the new Motion Photo declaration, or remove
/// it when the video moves to a separate Live Photo MOV. The input ends
/// before mpvd. Image payloads are preserved byte-for-byte.
pub(crate) fn rewrite_heif_motion_xmp(
    still: &[u8],
    replacement: Option<&str>,
) -> Result<(Vec<u8>, u32), String> {
    let top = strict_top_boxes(still, "source HEIC")?;
    let metas: Vec<_> = top.iter().filter(|b| &b.kind == b"meta").collect();
    let mdats: Vec<_> = top.iter().filter(|b| &b.kind == b"mdat").collect();
    if metas.len() != 1 || mdats.len() != 1 {
        return Err(format!(
            "source HEIC must contain exactly one meta and one mdat (found {} meta, {} mdat)",
            metas.len(),
            mdats.len()
        ));
    }
    let meta = **metas.first().unwrap();
    let mdat = **mdats.first().unwrap();
    if top.iter().any(|b| &b.kind == b"mpvd") {
        return Err("source HEIC still contains an mpvd box".into());
    }
    let parsed = isobmff::parse_source_meta(still)?;
    validate_extent_math(&top, &parsed, &mdat)?;
    if parsed.primary_id == 0 || parsed.primary_id > u16::MAX as u32 {
        return Err("unsupported HEIF primary item id".into());
    }
    if parsed
        .items
        .iter()
        .any(|item| item.item_id > u16::MAX as u32)
    {
        return Err("32-bit HEIF item ids are not supported by this writer yet".into());
    }

    let children = scan_boxes(still, meta.payload_offset() + 4, meta.end())?;
    let idat = children
        .iter()
        .find(|b| &b.kind == b"idat")
        .map(|b| (b.payload_offset(), b.end()));
    let selection = choose_xmp_item(still, &parsed, idat)?;
    let xmp_id = selection.item_id.unwrap_or_else(|| {
        parsed
            .items
            .iter()
            .map(|item| item.item_id)
            .max()
            .unwrap_or(0)
            + 1
    });
    if xmp_id == 0 || xmp_id > u16::MAX as u32 {
        return Err("no available 16-bit HEIF item id for XMP".into());
    }
    if parsed.items.iter().any(|item| item.item_id == xmp_id) && selection.item_id.is_none() {
        return Err("allocated HEIF XMP item id collides with an existing item".into());
    }
    let selected_xmp_cm = if selection.item_id.is_some() {
        let entry = parsed
            .iloc_entries
            .iter()
            .find(|entry| entry.item_id == xmp_id)
            .ok_or("selected XMP item has no iloc entry")?;
        if entry.construction_method != 0 && entry.construction_method != 1 {
            return Err(format!(
                "selected XMP item uses unsupported construction method {}",
                entry.construction_method
            ));
        }
        Some(entry.construction_method)
    } else {
        None
    };

    // When the selected XMP item lives inside `idat` (construction_method=1,
    // as emitted by XDRemux's ISO HDR writer), compact its old bytes out of
    // `idat` and relocate any subsequent `cm=1` extents so no stale XMP bytes
    // remain behind when the merged XMP is written to `mdat`.
    let mut idat_removal_intervals = Vec::new();
    let compacted_idat_box: Option<Vec<u8>> = if selected_xmp_cm == Some(1) {
        let (idat_start, idat_end) =
            idat.ok_or("selected XMP item uses idat construction without an idat box")?;
        let idat_len = (idat_end - idat_start) as u64;
        let old_xmp = parsed
            .iloc_entries
            .iter()
            .find(|entry| entry.item_id == xmp_id)
            .ok_or("selected XMP item has no iloc entry")?;
        let mut raw_intervals = Vec::new();
        for &(offset, length) in &old_xmp.extents {
            if length == 0 {
                continue;
            }
            let end = offset
                .checked_add(length)
                .ok_or("selected idat XMP extent overflow")?;
            if end > idat_len {
                return Err("selected idat XMP extent extends beyond idat".into());
            }
            raw_intervals.push((offset, end));
        }
        idat_removal_intervals = normalize_removal_intervals(raw_intervals)?;
        for entry in &parsed.iloc_entries {
            if entry.item_id == xmp_id || entry.construction_method != 1 {
                continue;
            }
            for &(offset, length) in &entry.extents {
                if length == 0 {
                    continue;
                }
                let end = offset
                    .checked_add(length)
                    .ok_or("non-XMP idat item extent overflow")?;
                if idat_removal_intervals
                    .iter()
                    .any(|&(start, removed_end)| offset < removed_end && end > start)
                {
                    return Err(
                        "existing idat XMP bytes are shared with another HEIF item; refusing unsafe compaction"
                            .into(),
                    );
                }
            }
        }
        let original_idat = &still[idat_start..idat_end];
        let mut compacted_idat = Vec::with_capacity(original_idat.len());
        let mut cursor = 0u64;
        for &(start, end) in &idat_removal_intervals {
            compacted_idat.extend_from_slice(&original_idat[cursor as usize..start as usize]);
            cursor = end;
        }
        compacted_idat.extend_from_slice(&original_idat[cursor as usize..]);
        Some(crate::live_photo::make_box(b"idat", &compacted_idat))
    } else {
        None
    };

    let merged_xmp = replace_motion_declaration(selection.payload.as_deref(), replacement)?;

    let mut refs = parsed.refs.clone();
    dedupe_primary_cdsc(&mut refs, xmp_id, parsed.primary_id);
    let existing_iref = children.iter().find(|b| &b.kind == b"iref");
    let iref_version = existing_iref
        .map(|b| *still.get(b.payload_offset()).unwrap_or(&0))
        .unwrap_or(0);
    if iref_version > 1 {
        return Err(format!("unsupported iref version {iref_version}"));
    }
    let iref_box = isobmff::make_iref_full_box(iref_version, &refs);

    let mut infes: Vec<Vec<u8>> = parsed
        .items
        .iter()
        .map(|item| item.raw_infe.clone())
        .collect();
    if selection.item_id.is_none() {
        infes.push(make_xmp_infe_box(xmp_id));
    }
    let iinf_box = isobmff::make_iinf_box(parsed.iinf_version, &infes);

    // No alignment padding is emitted: iloc extents are byte-exact, and any
    // padding left outside the item would otherwise be carried forever as
    // unreferenced mdat bytes on repeated exports.
    let xmp_padding = 0usize;
    let insertion_len = merged_xmp.len() + xmp_padding;
    let old_mdat_data_start = mdat.payload_offset() as u64;
    let old_mdat_payload_len = (mdat.end() - mdat.payload_offset()) as u64;

    // First pass: iloc size depends only on entry/extent counts, not offsets.
    let mut first_entries = parsed.iloc_entries.clone();
    if selection.item_id.is_none() {
        first_entries.push(IlocEntry {
            item_id: xmp_id,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(0, merged_xmp.len() as u64)],
        });
    } else if let Some(entry) = first_entries
        .iter_mut()
        .find(|entry| entry.item_id == xmp_id)
    {
        entry.construction_method = 0;
        entry.data_reference_index = 0;
        entry.extents = vec![(0, merged_xmp.len() as u64)];
    } else {
        return Err("selected XMP item has no iloc entry".into());
    }
    let first_iloc = isobmff::make_iloc_box(&first_entries);
    let first_meta = assemble_meta_box(
        still,
        &meta,
        &children,
        &iinf_box,
        &first_iloc,
        Some(&iref_box),
        compacted_idat_box.as_deref(),
    );

    // Samsung stores mdat before meta. Normalize to meta then mdat,
    // remapping each file offset relative to the actual old payload.
    let (first, last) = if meta.offset < mdat.offset {
        (meta, mdat)
    } else {
        (mdat, meta)
    };
    let prefix = &still[..first.offset];
    let between = &still[first.end()..last.offset];

    // Compact the previous XMP bytes out of the mdat payload instead of
    // leaving stale hidden copies behind.  All surviving construction-method-0
    // extents are then remapped individually.  Overlapping shared extents are
    // rejected because compacting them would alter another item's bytes.
    let old_payload_len_u64 = old_mdat_payload_len;
    let mut removal_intervals = Vec::new();
    if selected_xmp_cm == Some(0) {
        let old_xmp = parsed
            .iloc_entries
            .iter()
            .find(|entry| entry.item_id == xmp_id)
            .ok_or("selected XMP item has no iloc entry")?;
        for &(offset, length) in &old_xmp.extents {
            if length == 0 {
                continue;
            }
            if offset < old_mdat_data_start {
                return Err("selected XMP extent starts before mdat".into());
            }
            let relative = offset - old_mdat_data_start;
            let end = relative
                .checked_add(length)
                .ok_or("selected XMP extent overflow")?;
            if end > old_payload_len_u64 {
                return Err("selected XMP extent extends beyond mdat".into());
            }
            removal_intervals.push((relative, end));
        }
    }
    let removal_intervals = normalize_removal_intervals(removal_intervals)?;
    for entry in &parsed.iloc_entries {
        if entry.item_id == xmp_id || entry.construction_method != 0 {
            continue;
        }
        for &(offset, length) in &entry.extents {
            if length == 0 {
                continue;
            }
            let relative = offset
                .checked_sub(old_mdat_data_start)
                .ok_or("non-XMP item extent starts before mdat")?;
            let end = relative
                .checked_add(length)
                .ok_or("non-XMP item extent overflow")?;
            if removal_intervals
                .iter()
                .any(|&(start, removed_end)| relative < removed_end && end > start)
            {
                return Err(
                    "existing XMP bytes are shared with another HEIF item; refusing unsafe compaction"
                        .into(),
                );
            }
        }
    }

    let original_payload = &still[mdat.payload_offset()..mdat.end()];
    let mut preserved_payload = Vec::with_capacity(original_payload.len());
    let mut copy_cursor = 0u64;
    for &(start, end) in &removal_intervals {
        preserved_payload
            .extend_from_slice(&original_payload[copy_cursor as usize..start as usize]);
        copy_cursor = end;
    }
    preserved_payload.extend_from_slice(&original_payload[copy_cursor as usize..]);
    let new_payload_len = insertion_len as u64 + preserved_payload.len() as u64;
    let mdat_header_len = if new_payload_len + 8 <= u32::MAX as u64 {
        8u64
    } else {
        16u64
    };
    // Recompute now that compaction is known.  iloc sizes do not depend on the
    // offsets themselves, so first_meta remains a valid size predictor.
    let new_mdat_data_start =
        prefix.len() as u64 + first_meta.len() as u64 + between.len() as u64 + mdat_header_len;

    let map_file_offset = |offset: u64| -> Result<u64, String> {
        let relative = offset
            .checked_sub(old_mdat_data_start)
            .ok_or("iloc extent starts before mdat")?;
        let removed = removed_before(&removal_intervals, relative);
        let new_relative = insertion_len as u64 + relative - removed;
        let mapped = new_mdat_data_start + new_relative;
        if mapped > u32::MAX as u64 {
            return Err("shifted iloc extent does not fit 32-bit writer".into());
        }
        Ok(mapped)
    };

    let mut final_entries = parsed.iloc_entries.clone();
    for entry in &mut final_entries {
        if entry.item_id == xmp_id {
            entry.construction_method = 0;
            entry.data_reference_index = 0;
            entry.extents = vec![(new_mdat_data_start, merged_xmp.len() as u64)];
            continue;
        }
        if entry.construction_method == 0 {
            for extent in &mut entry.extents {
                if extent.1 == 0 {
                    continue;
                }
                extent.0 = map_file_offset(extent.0)?;
            }
        } else if entry.construction_method == 1 && !idat_removal_intervals.is_empty() {
            for extent in &mut entry.extents {
                if extent.1 == 0 {
                    continue;
                }
                extent.0 -= removed_before(&idat_removal_intervals, extent.0);
            }
        }
    }
    if selection.item_id.is_none() {
        final_entries.push(IlocEntry {
            item_id: xmp_id,
            construction_method: 0,
            data_reference_index: 0,
            extents: vec![(new_mdat_data_start, merged_xmp.len() as u64)],
        });
    }
    let final_iloc = isobmff::make_iloc_box(&final_entries);
    let final_meta = assemble_meta_box(
        still,
        &meta,
        &children,
        &iinf_box,
        &final_iloc,
        Some(&iref_box),
        compacted_idat_box.as_deref(),
    );
    if final_meta.len() != first_meta.len() {
        return Err("internal HEIF metadata size changed between rewrite passes".into());
    }

    let mut out = Vec::with_capacity(
        prefix.len()
            + final_meta.len()
            + between.len()
            + mdat_header_len as usize
            + new_payload_len as usize,
    );
    out.extend_from_slice(prefix);
    out.extend_from_slice(&final_meta);
    out.extend_from_slice(between);
    if mdat_header_len == 8 {
        out.extend_from_slice(&((new_payload_len + 8) as u32).to_be_bytes());
    } else {
        out.extend_from_slice(&1u32.to_be_bytes());
        out.extend_from_slice(b"mdat");
        out.extend_from_slice(&(new_payload_len + 16).to_be_bytes());
    }
    if mdat_header_len == 8 {
        out.extend_from_slice(b"mdat");
    }
    out.extend_from_slice(&merged_xmp);
    out.extend(std::iter::repeat_n(0u8, xmp_padding));
    out.extend_from_slice(&preserved_payload);
    // Only unreferenced free boxes can follow the last meta/mdat pair.
    // Live Photo pairing appends Exif inside a terminal mdat.
    if replacement.is_some() {
        out.extend_from_slice(&still[last.end()..]);
    }

    validate_heif_rewrite(still, &out, xmp_id)?;
    Ok((out, xmp_id))
}

fn compare_item_payloads(
    source: &[u8],
    output: &[u8],
    source_meta: &isobmff::ParsedMeta,
    output_meta: &isobmff::ParsedMeta,
    xmp_id: u32,
) -> Result<(), String> {
    let source_idat = isobmff::find_idat_box(source).map(|b| (b.data_start, b.data_end));
    let output_idat = isobmff::find_idat_box(output).map(|b| (b.data_start, b.data_end));
    for item in &source_meta.items {
        if item.item_id == xmp_id {
            continue;
        }
        let before = read_item_payload(source, source_meta, source_idat, item.item_id)?;
        let after = read_item_payload(output, output_meta, output_idat, item.item_id)?;
        if before != after {
            return Err(format!(
                "HEIF item {} payload changed during Motion Photo export",
                item.item_id
            ));
        }
    }
    Ok(())
}

fn validate_heif_rewrite(source: &[u8], output: &[u8], xmp_id: u32) -> Result<(), String> {
    let source_meta = isobmff::parse_source_meta(source)?;
    let output_meta = isobmff::parse_source_meta(output)?;
    if output_meta.primary_id != source_meta.primary_id {
        return Err("HEIF primary item changed during Motion Photo export".into());
    }
    let same_ipma = output_meta.ipma_entries.len() == source_meta.ipma_entries.len()
        && output_meta
            .ipma_entries
            .iter()
            .zip(&source_meta.ipma_entries)
            .all(|(after, before)| {
                after.item_id == before.item_id && after.associations == before.associations
            });
    if !same_ipma {
        // This comparison intentionally includes ordering.  The writer copies
        // iprp/ipma byte-for-byte, so any difference is an internal corruption.
        return Err("HEIF item properties changed during Motion Photo export".into());
    }
    for item in &source_meta.items {
        if !output_meta
            .items
            .iter()
            .any(|after| after.item_id == item.item_id && after.itype == item.itype)
        {
            return Err(format!(
                "HEIF item {} disappeared during export",
                item.item_id
            ));
        }
    }
    compare_item_payloads(source, output, &source_meta, &output_meta, xmp_id)?;
    if !output_meta.refs.iter().any(|reference| {
        reference.rtype == "cdsc"
            && reference.from == xmp_id
            && reference.to.contains(&output_meta.primary_id)
    }) {
        return Err("motion XMP is not associated with the HEIF primary image".into());
    }
    heif_oxide::decode_bytes(output)
        .map_err(|error| format!("rewritten HEIC does not decode: {error:?}"))?;
    Ok(())
}

// ---------------------------------------------------------------------------
// HEIC Motion Photo assembly and validation
// ---------------------------------------------------------------------------

fn strip_existing_heif_motion_video(still: &[u8]) -> Result<Vec<u8>, String> {
    unpack_google_heic_still(still)
}

fn validate_video(video: &[u8]) -> Result<&'static str, String> {
    if video.len() as u64 + 8 > u32::MAX as u64 {
        return Err("input video is too large for a Motion Photo 1.0 mpvd box".into());
    }
    let top = strict_top_boxes(video, "input video")?;
    if top.first().map(|b| &b.kind) != Some(b"ftyp") {
        return Err("input video does not start with an ISO BMFF ftyp box".into());
    }
    if !top.iter().any(|b| &b.kind == b"moov") || !top.iter().any(|b| &b.kind == b"mdat") {
        return Err("input video lacks required moov/mdat boxes".into());
    }
    let ftyp = top[0];
    if ftyp.size < 16 {
        return Err("input video ftyp box is truncated".into());
    }
    let major = &video[ftyp.payload_offset()..ftyp.payload_offset() + 4];
    let details = parse_stream_details(video).ok_or("input video has no parseable moov box")?;
    if details.width == 0 || details.height == 0 || details.frame_count == 0 {
        return Err("input video has no usable video track".into());
    }
    let mut brands = vec![major];
    let compatible_end = ftyp.end().min(video.len());
    let mut cursor = ftyp.payload_offset() + 8;
    while cursor + 4 <= compatible_end {
        brands.push(&video[cursor..cursor + 4]);
        cursor += 4;
    }
    let quicktime_brand = brands.iter().any(|brand| *brand == b"qt  ");
    let mp4_brand = brands.iter().any(|brand| {
        matches!(
            *brand,
            b"isom" | b"iso2" | b"iso5" | b"iso6" | b"mp41" | b"mp42" | b"avc1" | b"mp71"
        )
    });
    if !quicktime_brand && !mp4_brand {
        return Err(format!(
            "input video brand {:?} is neither QuickTime nor a recognized MP4 brand",
            String::from_utf8_lossy(major)
        ));
    }
    if !matches!(
        details.codec.as_str(),
        "avc1" | "avc3" | "hvc1" | "hev1" | "av01"
    ) {
        return Err(format!(
            "input video codec {:?} is not an allowed Motion Photo video codec",
            details.codec
        ));
    }
    Ok(if quicktime_brand {
        "video/quicktime"
    } else {
        "video/mp4"
    })
}

fn make_mpvd(video: &[u8]) -> Vec<u8> {
    let total = 8u64 + video.len() as u64;
    let mut out = Vec::with_capacity(total as usize);
    out.extend_from_slice(&(total as u32).to_be_bytes());
    out.extend_from_slice(b"mpvd");
    out.extend_from_slice(video);
    out
}

/// Parse and independently validate a produced Google HEIC Motion Photo.
fn validate_heic_motion_output(
    bytes: &[u8],
    video: &[u8],
    video_mime: &str,
    xmp_id: u32,
) -> Result<(crate::motion_photo::MotionPhotoAsset, ByteRange), String> {
    let asset = parse_motion_photo(bytes)?
        .ok_or("produced HEIC is not recognized as a Google Motion Photo")?;
    if asset.source_kind != "androidHeifMotionPhotoV1" {
        return Err(format!(
            "produced HEIC has unexpected Motion Photo source kind {}",
            asset.source_kind
        ));
    }
    if asset.items[0].mime != "image/heic" {
        return Err("produced HEIC XMP declares the wrong primary MIME type".into());
    }
    let primary = crate::motion_photo::primary_video_range(bytes, &asset);
    if primary != asset.video_range {
        return Err("primary embedded video range differs from the mpvd payload".into());
    }
    let start = asset.video_range.start as usize;
    let end = asset.video_range.end as usize;
    if bytes.get(start..end) != Some(video) {
        return Err("embedded video bytes differ from the input MOV/MP4".into());
    }
    if asset.video_range.start < 8 {
        return Err("embedded video is not preceded by an mpvd header".into());
    }
    let header = asset.video_range.start as usize - 8;
    let declared_size = u32::from_be_bytes(bytes[header..header + 4].try_into().unwrap()) as u64;
    if &bytes[header + 4..header + 8] != b"mpvd" || declared_size != video.len() as u64 + 8 {
        return Err("mpvd header size/type does not bound exactly the embedded video".into());
    }

    // Independently re-read the primary-associated XMP item and verify the two
    // directory entries the Google parser consumes.  This catches mistakes in
    // MIME type, ordering, padding, or video length rather than relying on the
    // writer's own in-memory values.
    let meta = isobmff::parse_source_meta(&bytes[..asset.still_range.end as usize])?;
    if !meta.refs.iter().any(|reference| {
        reference.rtype == "cdsc"
            && reference.from == xmp_id
            && reference.to.contains(&meta.primary_id)
    }) {
        return Err("output motion XMP is not associated with the primary image".into());
    }
    let idat = isobmff::find_idat_box(&bytes[..asset.still_range.end as usize])
        .map(|b| (b.data_start, b.data_end));
    let xmp = read_item_payload(
        &bytes[..asset.still_range.end as usize],
        &meta,
        idat,
        xmp_id,
    )?;
    let xmp_text = String::from_utf8(xmp).map_err(|_| "output XMP is not UTF-8")?;
    for required in [
        "GCamera:MotionPhoto=\"1\"",
        "Item:Semantic=\"Primary\"",
        "Item:Semantic=\"MotionPhoto\"",
        "Item:Mime=\"image/heic\"",
        "Item:Padding=\"8\"",
    ] {
        if !xmp_text.contains(required) {
            return Err(format!("output XMP lacks required declaration {required}"));
        }
    }
    let video_decl = format!("Item:Mime=\"{video_mime}\"");
    if !xmp_text.contains(&video_decl) {
        return Err("output XMP declares the wrong video MIME type".into());
    }
    let length_decl = format!("Item:Length=\"{}\"", video.len());
    if !xmp_text.contains(&length_decl) {
        return Err("output XMP declares the wrong video length".into());
    }
    Ok((asset, primary))
}

/// Export a verified Apple Live Photo pair as a Google HEIC Motion Photo.
pub fn export_google_heic(pair: VerifiedApplePair<'_>) -> Result<MotionPhotoExport, String> {
    let video_mime = validate_video(pair.video())?;
    let (timestamp, timestamp_source) = cover_timestamp_us(pair.video())?;
    let still = strip_existing_heif_motion_video(pair.still())?;
    pack_heic(
        &still,
        pair.video(),
        video_mime,
        timestamp,
        timestamp_source,
        false,
    )
}

fn pack_heic(
    still: &[u8],
    video: &[u8],
    video_mime: &str,
    timestamp: Option<i64>,
    timestamp_source: PresentationTimestampSource,
    shared_gain: bool,
) -> Result<MotionPhotoExport, String> {
    let fragment = google_motion_description(
        "image/heic",
        8,
        shared_gain.then_some(("image/heic", 0)),
        video_mime,
        video.len() as u64,
        timestamp,
    )?;
    let (still_out, xmp_id) = rewrite_heif_motion_xmp(still, Some(&fragment))?;
    let still_len = still_out.len() as u64;
    let mut bytes = still_out;
    bytes.extend_from_slice(&make_mpvd(video));
    let (asset, video_range) = validate_heic_motion_output(&bytes, video, video_mime, xmp_id)?;
    if asset.presentation_timestamp_us != timestamp {
        return Err("HEIC XMP presentation timestamp differs from the source".into());
    }
    if asset.still_range.end != still_len {
        return Err("mpvd does not start exactly after the rewritten HEIC still".into());
    }
    Ok(MotionPhotoExport {
        bytes,
        container: GoogleMotionPhotoTarget::Heic.as_str().to_string(),
        video_mime: video_mime.to_string(),
        video_range,
        still_range: asset.still_range,
        presentation_timestamp_us: timestamp,
        presentation_timestamp_source: timestamp_source,
        xmp_item_id: Some(xmp_id),
    })
}

// ---------------------------------------------------------------------------
// JPEG-facing helpers (the JPEG encoder/MPF owner is task A)
// ---------------------------------------------------------------------------

fn jpeg_scanner_error(message: impl Into<String>) -> String {
    format!("prepared JPEG structure: {}", message.into())
}

fn read_jpeg_marker(data: &[u8], offset: usize) -> Result<(u8, usize), String> {
    if data.get(offset) != Some(&0xff) {
        return Err(jpeg_scanner_error(format!(
            "expected marker prefix at offset {offset}"
        )));
    }
    let mut cursor = offset.checked_add(1).ok_or("JPEG marker offset overflow")?;
    while data.get(cursor) == Some(&0xff) {
        cursor = cursor.checked_add(1).ok_or("JPEG fill offset overflow")?;
    }
    let marker = *data
        .get(cursor)
        .ok_or_else(|| jpeg_scanner_error("truncated JPEG marker"))?;
    Ok((marker, cursor + 1))
}

/// Advance through entropy-coded data to the next real marker. Stuffed FF00
/// bytes and restart markers remain inside the scan.
fn scan_jpeg_entropy(data: &[u8], offset: usize) -> Result<usize, String> {
    let mut cursor = offset;
    while cursor < data.len() {
        if data[cursor] != 0xff {
            cursor += 1;
            continue;
        }
        let mut next = cursor + 1;
        while data.get(next) == Some(&0xff) {
            next += 1;
        }
        let marker = *data
            .get(next)
            .ok_or_else(|| jpeg_scanner_error("truncated entropy-coded marker"))?;
        match marker {
            0x00 | 0xd0..=0xd7 => cursor = next + 1,
            _ => return Ok(cursor),
        }
    }
    Err(jpeg_scanner_error(
        "entropy-coded data ends without a marker or End Of Image",
    ))
}

fn is_jpeg_sof_marker(marker: u8) -> bool {
    matches!(
        marker,
        0xc0..=0xc3 | 0xc5..=0xc7 | 0xc9..=0xcb | 0xcd..=0xcf
    )
}

/// Return the end (just after EOI) of the complete JPEG stream whose SOI is
/// exactly at `start`.  This scanner validates marker/segment structure only;
/// JPEG pixel encoding and MPF layout remain the responsibility of task A.
fn scan_jpeg_image_end_at(data: &[u8], start: usize) -> Result<usize, String> {
    if data.get(start..start.saturating_add(2)) != Some(&[0xff, 0xd8]) {
        return Err(jpeg_scanner_error(format!(
            "expected a Start Of Image marker at offset {start}"
        )));
    }
    let mut saw_frame = false;
    let mut cursor = start + 2;
    loop {
        let (marker, after_marker) = read_jpeg_marker(data, cursor)?;
        if marker == 0x00 {
            return Err(jpeg_scanner_error(
                "stuffed byte outside entropy-coded data",
            ));
        }
        if marker == 0xd9 {
            if !saw_frame {
                return Err(jpeg_scanner_error(
                    "End Of Image precedes any Start Of Frame",
                ));
            }
            return Ok(after_marker);
        }
        if marker == 0x01 || marker == 0xd8 || (0xd0..=0xd7).contains(&marker) {
            cursor = after_marker;
            continue;
        }
        let length_bytes = data
            .get(after_marker..after_marker.saturating_add(2))
            .ok_or_else(|| jpeg_scanner_error("truncated JPEG segment length"))?;
        let segment_length = usize::from(u16::from_be_bytes([length_bytes[0], length_bytes[1]]));
        if segment_length < 2 {
            return Err(jpeg_scanner_error(format!(
                "marker 0x{marker:02x} declares invalid segment length {segment_length}"
            )));
        }
        let payload_end = after_marker
            .checked_add(segment_length)
            .ok_or("JPEG segment end overflow")?;
        if payload_end > data.len() {
            return Err(jpeg_scanner_error("truncated JPEG segment payload"));
        }
        if is_jpeg_sof_marker(marker) {
            if saw_frame {
                return Err(jpeg_scanner_error(
                    "image declares more than one Start Of Frame",
                ));
            }
            saw_frame = true;
        }
        if marker == 0xda {
            if !saw_frame {
                return Err(jpeg_scanner_error(
                    "Start Of Scan precedes any Start Of Frame",
                ));
            }
            cursor = scan_jpeg_entropy(data, payload_end)?;
        } else {
            cursor = payload_end;
        }
    }
}

fn prepared_jpeg_stream_ends(jpeg: &[u8]) -> Result<Vec<usize>, String> {
    // A prepared Motion Photo container holds one SDR stream or exactly two
    // tightly packed Ultra-HDR streams; trailing padding before the video is
    // rejected by the caller.  This boundary scan is deliberately structural:
    // task A remains the owner of JPEG encoding, APP-segment layout and MPF.
    let mut ends = Vec::new();
    let mut pos = 0usize;
    while pos < jpeg.len() && jpeg.get(pos..pos + 2) == Some(&[0xff, 0xd8]) {
        let end = scan_jpeg_image_end_at(jpeg, pos)?;
        ends.push(end);
        pos = end;
        if ends.len() > 2 {
            return Err("prepared JPEG has more than two JPEG streams".into());
        }
    }
    if ends.is_empty() {
        return Err("prepared JPEG lacks a complete JPEG stream".into());
    }
    Ok(ends)
}

/// Return the byte offset immediately after the final JPEG EOI in a prepared
/// single- or dual-JPEG stream.  This is the exact position where the Motion
/// Photo video must be appended; the video is outside MPF.
pub fn prepared_jpeg_motion_video_offset(jpeg: &[u8]) -> Result<usize, String> {
    if jpeg.len() < 4 || jpeg[0..2] != [0xff, 0xd8] {
        return Err("prepared still is not a JPEG".into());
    }
    let ends = prepared_jpeg_stream_ends(jpeg)?;
    let end = *ends.last().unwrap();
    // In a dual JPEG the second stream is the gain map; in a single JPEG the
    // first stream is also the final stream.  The B-owned contract appends the
    // video exactly after that final EOI.  Even zero bytes are not silently
    // dropped or reinterpreted as padding here; task A must place all JPEG
    // padding inside the encoded streams/APP layout it owns.
    if end != jpeg.len() {
        return Err(
            "prepared JPEG already has trailing data or padding after its final EOI".into(),
        );
    }
    Ok(end)
}

/// Append the video at the exact final-image end reported by task A.  This is
/// the preferred integration entry point: task A owns JPEG/MPF layout and
/// supplies `video_offset` (normally `gain_map_range.end`, or
/// `primary_range.end` for single-image SDR), while this function independently
/// scans the prepared bytes as a consistency check before appending.
pub fn append_video_to_prepared_jpeg_at(
    prepared_jpeg: &[u8],
    video: &[u8],
    video_offset: usize,
) -> Result<MotionPhotoExport, String> {
    let video_mime = validate_video(video)?;
    let (timestamp, timestamp_source) = cover_timestamp_us(video)?;
    pack_jpeg(
        prepared_jpeg,
        video,
        video_offset,
        &[],
        video_mime,
        timestamp,
        timestamp_source,
    )
}

fn pack_jpeg(
    prepared_jpeg: &[u8],
    video: &[u8],
    image_end: usize,
    trailer: &[u8],
    video_mime: &str,
    timestamp: Option<i64>,
    timestamp_source: PresentationTimestampSource,
) -> Result<MotionPhotoExport, String> {
    let scanned_offset = prepared_jpeg_motion_video_offset(prepared_jpeg)?;
    if image_end != scanned_offset {
        return Err(format!(
            "task-A video offset {image_end} does not match the final JPEG EOI {scanned_offset}"
        ));
    }
    let offset = image_end + trailer.len();
    let mut bytes = Vec::with_capacity(offset + video.len());
    bytes.extend_from_slice(prepared_jpeg);
    bytes.extend_from_slice(trailer);
    bytes.extend_from_slice(video);
    // An OPPO primary MP4 can itself contain lpex in moov. Validate
    // the public directory directly, without the vendor fallback.
    let asset = crate::motion_photo::parse_android_motion_photo(&bytes)?
        .ok_or("prepared JPEG does not contain valid Google Motion Photo XMP")?;
    if asset.source_kind != "androidMotionPhotoV1" {
        return Err("prepared JPEG XMP is not Android/Google Motion Photo V1".into());
    }
    if asset.items[0].mime != "image/jpeg" {
        return Err("prepared JPEG XMP declares the wrong primary MIME type".into());
    }
    if asset.presentation_timestamp_us != timestamp {
        return Err(format!(
            "prepared JPEG XMP timestamp {:?} does not match the video cover timestamp {:?}",
            asset.presentation_timestamp_us, timestamp
        ));
    }
    let Some(motion_item) = asset
        .items
        .iter()
        .find(|item| item.semantic == "MotionPhoto")
    else {
        return Err("prepared JPEG XMP lacks a MotionPhoto directory item".into());
    };
    if motion_item.mime != video_mime {
        return Err(format!(
            "prepared JPEG XMP video MIME {} does not match actual {video_mime}",
            motion_item.mime
        ));
    }
    let stream_ends = prepared_jpeg_stream_ends(prepared_jpeg)?;
    let gainmaps: Vec<_> = asset
        .items
        .iter()
        .filter(|item| item.semantic.eq_ignore_ascii_case("gainmap"))
        .collect();
    if gainmaps.len() != stream_ends.len().saturating_sub(1) {
        return Err(format!(
            "prepared JPEG has {} image streams but XMP declares {} GainMap items",
            stream_ends.len(),
            gainmaps.len()
        ));
    }
    if asset.items[0].padding != 0 {
        return Err("prepared JPEG Motion Photo must use zero primary padding in the B/A tightly packed layout".into());
    }
    for (index, gainmap) in gainmaps.iter().enumerate() {
        let actual = stream_ends[index + 1] - stream_ends[index];
        if gainmap.length != actual as u64 {
            return Err(format!(
                "GainMap directory length {} does not match the actual second JPEG length {actual}",
                gainmap.length
            ));
        }
        if gainmap.mime != "image/jpeg" {
            return Err("GainMap directory MIME must be image/jpeg".into());
        }
    }
    if asset.video_range.start as usize != offset {
        return Err("prepared JPEG directory does not point at the video start".into());
    }
    let start = asset.video_range.start as usize;
    let end = asset.video_range.end as usize;
    if bytes.get(start..end) != Some(video) {
        return Err("JPEG embedded video bytes differ from the input video".into());
    }
    Ok(MotionPhotoExport {
        bytes,
        container: GoogleMotionPhotoTarget::Jpeg.as_str().to_string(),
        video_mime: video_mime.to_string(),
        video_range: asset.video_range,
        still_range: asset.still_range,
        presentation_timestamp_us: timestamp,
        presentation_timestamp_source: timestamp_source,
        xmp_item_id: None,
    })
}

/// Scan a prepared single/dual JPEG and append the video exactly after its
/// final EOI.  This convenience is useful for pre-A fixtures and regression
/// tests; integrated callers should prefer [`append_video_to_prepared_jpeg_at`]
/// with the byte range returned by the JPEG assembler.
pub fn append_video_to_prepared_jpeg(
    prepared_jpeg: &[u8],
    video: &[u8],
) -> Result<MotionPhotoExport, String> {
    let offset = prepared_jpeg_motion_video_offset(prepared_jpeg)?;
    append_video_to_prepared_jpeg_at(prepared_jpeg, video, offset)
}

/// Google JPEG export is coordinated with the JPEG/MPF owner: callers pass a
/// prepared JPEG whose primary XMP already embeds the motion directory.  This
/// function verifies the original Apple pair and then performs the video-only
/// half owned by this module.
pub fn export_google_jpeg_with_prepared_still_at(
    pair: VerifiedApplePair<'_>,
    prepared_jpeg: &[u8],
    video_offset: usize,
) -> Result<MotionPhotoExport, String> {
    // `pair` is already proof of matching Apple content identifiers.  The JPEG
    // bytes are task-A output derived from that verified still; this module
    // intentionally does not inspect or rewrite task-A's JPEG encoding/MPF.
    append_video_to_prepared_jpeg_at(prepared_jpeg, pair.video(), video_offset)
}

/// Compatibility wrapper for pre-A fixtures that only have contiguous prepared
/// JPEG bytes.  Product integration should use
/// [`export_google_jpeg_with_prepared_still_at`] and task A's exact image range.
pub fn export_google_jpeg_with_prepared_still(
    pair: VerifiedApplePair<'_>,
    prepared_jpeg: &[u8],
) -> Result<MotionPhotoExport, String> {
    let offset = prepared_jpeg_motion_video_offset(prepared_jpeg)?;
    export_google_jpeg_with_prepared_still_at(pair, prepared_jpeg, offset)
}

/// JPEG bytes plus the exact video insertion offset supplied by task A's JPEG
/// assembler.  For dual-layer HDR this is normally `gain_map_range.end`; for a
/// single SDR JPEG it is `primary_range.end`.
#[derive(Debug, Clone, Copy)]
pub struct PreparedJpegInput<'a> {
    pub bytes: &'a [u8],
    pub video_offset: usize,
}

impl<'a> PreparedJpegInput<'a> {
    /// Derive the insertion point by scanning a contiguous prepared JPEG.  This
    /// is suitable for tests and pre-A fixtures; production integration should
    /// pass the assembler's authoritative range instead.
    pub fn scanned(bytes: &'a [u8]) -> Result<Self, String> {
        Ok(Self {
            bytes,
            video_offset: prepared_jpeg_motion_video_offset(bytes)?,
        })
    }
}

// ---------------------------------------------------------------------------
// File convenience and transactional publication
// ---------------------------------------------------------------------------

fn canonical_or_path(path: &Path) -> PathBuf {
    if let Ok(canonical) = std::fs::canonicalize(path) {
        return canonical;
    }
    // A not-yet-existing output cannot itself be canonicalized, but its parent
    // can.  Resolving that parent still catches attempts to overwrite an input
    // through a symlinked directory.
    if let (Some(parent), Some(file_name)) = (path.parent(), path.file_name()) {
        if let Ok(canonical_parent) = std::fs::canonicalize(parent) {
            return canonical_parent.join(file_name);
        }
    }
    path.to_path_buf()
}

fn paths_alias(a: &Path, b: &Path) -> bool {
    if a == b {
        return true;
    }
    canonical_or_path(a) == canonical_or_path(b)
}

fn validate_motion_output_path(path: &Path, target: GoogleMotionPhotoTarget) -> Result<(), String> {
    let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
        return Err("Motion Photo output path has no valid file name".into());
    };
    if name.starts_with(char::is_whitespace) || name.contains('\\') {
        return Err("Motion Photo output file name does not match the required MP pattern".into());
    }
    let Some((stem, extension)) = name.rsplit_once('.') else {
        return Err("Motion Photo output must have a file extension".into());
    };
    // Android's reader-facing pattern is equivalent to a stem of at least
    // three characters ending in uppercase MP (for example `IMG_0001_MP`).
    if stem.chars().count() < 3 || !stem.ends_with("MP") {
        return Err("Motion Photo output file name must end in MP before the extension".into());
    }
    let ok = match target {
        GoogleMotionPhotoTarget::Heic => extension.eq_ignore_ascii_case("heic"),
        GoogleMotionPhotoTarget::Jpeg => {
            extension.eq_ignore_ascii_case("jpg") || extension.eq_ignore_ascii_case("jpeg")
        }
    };
    if !ok {
        return Err(format!(
            "Motion Photo output extension does not match {}",
            target.as_str()
        ));
    }
    Ok(())
}

/// Default output path beside the input still: `IMG_0001.HEIC` becomes
/// `IMG_0001_MP.heic` (lowercase extension, matching the rest of the core).
pub fn default_motion_output_path(
    still_path: &Path,
    target: GoogleMotionPhotoTarget,
) -> Result<PathBuf, String> {
    let stem = still_path
        .file_stem()
        .and_then(|stem| stem.to_str())
        .ok_or("input still path has no valid file stem")?;
    let extension = match target {
        GoogleMotionPhotoTarget::Heic => "heic",
        GoogleMotionPhotoTarget::Jpeg => "jpg",
    };
    Ok(still_path.with_file_name(format!("{stem}_MP.{extension}")))
}

/// Export one explicit file pair transactionally using caller-supplied still
/// and video bytes (for example after upgrading an ISO HDR still to
/// OPPO-compatible HEIC in memory). Path-aliasing, pair verification, and
/// transactional publication follow the same rules as
/// [`export_apple_pair_files_to`].
pub(crate) fn export_apple_pair_bytes_to(
    still_path: &Path,
    video_path: &Path,
    output_path: &Path,
    still: &[u8],
    video: &[u8],
    target: GoogleMotionPhotoTarget,
    prepared_jpeg: Option<PreparedJpegInput<'_>>,
) -> Result<MotionPhotoFileExport, String> {
    validate_motion_output_path(output_path, target)?;
    if paths_alias(still_path, output_path) || paths_alias(video_path, output_path) {
        return Err("Motion Photo output must not overwrite either input".into());
    }
    let pair = verify_apple_pair(still, video)?;
    let export = match target {
        GoogleMotionPhotoTarget::Heic => export_google_heic(pair)?,
        GoogleMotionPhotoTarget::Jpeg => {
            let prepared = prepared_jpeg.ok_or(
                "google-jpeg export requires task-A prepared JPEG bytes; JPEG encoding/MPF is not part of this module",
            )?;
            export_google_jpeg_with_prepared_still_at(pair, prepared.bytes, prepared.video_offset)?
        }
    };
    crate::live_photo_publish::publish_replacing_file(output_path, &export.bytes)
        .map_err(|error| error.to_string())?;
    Ok(MotionPhotoFileExport {
        output_path: output_path.to_path_buf(),
        container: export.container,
        video_mime: export.video_mime,
        video_range: export.video_range,
        presentation_timestamp_us: export.presentation_timestamp_us,
        presentation_timestamp_source: export.presentation_timestamp_source,
    })
}

/// Export one explicit file pair transactionally.  Neither input is ever used
/// as the output.  The output is published only after the complete byte-level
/// validation pipeline succeeds.
pub fn export_apple_pair_files_to(
    still_path: &Path,
    video_path: &Path,
    output_path: &Path,
    target: GoogleMotionPhotoTarget,
    prepared_jpeg: Option<PreparedJpegInput<'_>>,
) -> Result<MotionPhotoFileExport, String> {
    validate_motion_output_path(output_path, target)?;
    if paths_alias(still_path, output_path) || paths_alias(video_path, output_path) {
        return Err("Motion Photo output must not overwrite either input".into());
    }
    let still = std::fs::read(still_path)
        .map_err(|error| format!("failed to read {}: {error}", still_path.display()))?;
    let video = std::fs::read(video_path)
        .map_err(|error| format!("failed to read {}: {error}", video_path.display()))?;
    export_apple_pair_bytes_to(
        still_path,
        video_path,
        output_path,
        &still,
        &video,
        target,
        prepared_jpeg,
    )
}

/// Export one explicit file pair to the conventional sibling `*_MP` output.
pub fn export_apple_pair_files(
    still_path: &Path,
    video_path: &Path,
    target: GoogleMotionPhotoTarget,
    prepared_jpeg: Option<PreparedJpegInput<'_>>,
) -> Result<MotionPhotoFileExport, String> {
    let output = default_motion_output_path(still_path, target)?;
    export_apple_pair_files_to(still_path, video_path, &output, target, prepared_jpeg)
}

/// One same-stem candidate that could not be paired mechanically.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairCandidateIssue {
    pub stem: String,
    pub reason: String,
    pub still_candidates: Vec<PathBuf>,
    pub video_candidates: Vec<PathBuf>,
}

/// Same-stem discovery result.  Entries in `candidates` are still only
/// candidates: embedded content identifiers are confirmed separately.
#[derive(Debug, Clone, Default)]
pub struct SameStemPairDiscovery {
    pub candidates: Vec<(PathBuf, PathBuf)>,
    pub issues: Vec<PairCandidateIssue>,
}

/// A candidate whose embedded identifiers did not validate.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairValidationFailure {
    pub still_path: PathBuf,
    pub video_path: PathBuf,
    pub reason: String,
}

/// Batch validation result.  Invalid entries are never silently coerced into
/// a pair or replaced by a neighbouring video.
#[derive(Debug, Clone, Default)]
pub struct ValidatedPairBatch {
    pub valid: Vec<(PathBuf, PathBuf)>,
    pub invalid: Vec<PairValidationFailure>,
}

fn same_stem_candidate_decision(
    still_candidates: &[PathBuf],
    video_candidates: &[PathBuf],
) -> Result<(PathBuf, PathBuf), String> {
    if still_candidates.len() == 1 && video_candidates.len() == 1 {
        return Ok((still_candidates[0].clone(), video_candidates[0].clone()));
    }
    if still_candidates.len() > 1 || video_candidates.len() > 1 {
        return Err(format!(
            "ambiguous same-stem candidates ({} stills, {} videos)",
            still_candidates.len(),
            video_candidates.len()
        ));
    }
    if still_candidates.is_empty() {
        return Err("video has no same-stem HEIC".to_string());
    }
    Err("still has no same-stem MOV".to_string())
}

/// Batch candidate discovery by same stem and case-insensitive extensions.
/// Missing halves and ambiguous candidates are reported per stem rather than
/// guessed.  Only single `.HEIC` + single `.MOV` stems become candidates.
pub fn discover_same_stem_pairs(directory: &Path) -> Result<SameStemPairDiscovery, String> {
    let entries = std::fs::read_dir(directory)
        .map_err(|error| format!("failed to read {}: {error}", directory.display()))?;
    let mut stills: std::collections::BTreeMap<String, Vec<PathBuf>> = Default::default();
    let mut videos: std::collections::BTreeMap<String, Vec<PathBuf>> = Default::default();
    for entry in entries {
        let entry = entry.map_err(|error| format!("failed to enumerate directory: {error}"))?;
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let Some(stem) = path.file_stem().and_then(|stem| stem.to_str()) else {
            continue;
        };
        let Some(extension) = path.extension().and_then(|extension| extension.to_str()) else {
            continue;
        };
        let lower = extension.to_ascii_lowercase();
        if lower == "heic" {
            stills.entry(stem.to_string()).or_default().push(path);
        } else if lower == "mov" {
            videos.entry(stem.to_string()).or_default().push(path);
        }
    }
    for values in stills.values_mut().chain(videos.values_mut()) {
        values.sort();
    }
    let stems: BTreeSet<String> = stills.keys().chain(videos.keys()).cloned().collect();
    let mut out = SameStemPairDiscovery::default();
    for stem in stems {
        let still_candidates = stills.get(&stem).cloned().unwrap_or_default();
        let video_candidates = videos.get(&stem).cloned().unwrap_or_default();
        match same_stem_candidate_decision(&still_candidates, &video_candidates) {
            Ok(candidate) => {
                out.candidates.push(candidate);
                continue;
            }
            Err(reason) => out.issues.push(PairCandidateIssue {
                stem,
                reason,
                still_candidates,
                video_candidates,
            }),
        }
    }
    out.candidates.sort();
    Ok(out)
}

/// Validate a batch of candidates against their embedded Apple content
/// identifiers.  Missing, empty, unreadable, or mismatched identifiers are
/// reported in `invalid`; no fallback or nearest-neighbour pairing is done.
pub fn validate_pair_files(paths: &[(PathBuf, PathBuf)]) -> ValidatedPairBatch {
    let mut out = ValidatedPairBatch::default();
    for (still_path, video_path) in paths {
        let result = std::fs::read(still_path)
            .map_err(|error| format!("failed to read still: {error}"))
            .and_then(|still| {
                std::fs::read(video_path)
                    .map_err(|error| format!("failed to read video: {error}"))
                    .and_then(|video| verify_apple_pair(&still, &video).map(|_| ()))
            });
        match result {
            Ok(()) => out.valid.push((still_path.clone(), video_path.clone())),
            Err(reason) => out.invalid.push(PairValidationFailure {
                still_path: still_path.clone(),
                video_path: video_path.clone(),
                reason,
            }),
        }
    }
    out
}

// Keep the namespace constants visible to compile-time dead-code analysis in
// configurations where only one exporter path is used.
#[allow(dead_code)]
const _: (&str, &str, &str) = (XMP_META_NS, CAMERA_NS, ITEM_NS);

#[cfg(test)]
mod tests {
    use super::*;

    fn count_occurrences(data: &[u8], needle: &[u8]) -> usize {
        data.windows(needle.len())
            .filter(|window| *window == needle)
            .count()
    }

    #[test]
    fn same_stem_decision_rejects_multiple_stills_or_videos() {
        let one = PathBuf::from("IMG.HEIC");
        let two = PathBuf::from("IMG.heic");
        let video = PathBuf::from("IMG.MOV");
        assert!(same_stem_candidate_decision(
            std::slice::from_ref(&one),
            std::slice::from_ref(&video)
        )
        .is_ok());
        let error = same_stem_candidate_decision(&[one.clone(), two], std::slice::from_ref(&video))
            .unwrap_err();
        assert!(error.contains("ambiguous"));
        let error = same_stem_candidate_decision(&[one], &[video.clone(), video]).unwrap_err();
        assert!(error.contains("ambiguous"));
    }

    #[test]
    fn xmp_merge_preserves_unrelated_metadata_and_replaces_motion_declaration() {
        let existing = br#"<?xml version="1.0"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description xmlns:GCamera="http://ns.google.com/photos/1.0/camera/" xmlns:Container="http://ns.google.com/photos/1.0/container/" xmlns:hdr="urn:example:hdr" GCamera:MotionPhoto="1" GCamera:MotionPhotoVersion="1" GCamera:MicroVideoOffset="7" hdr:gainmap="preserve">
   <Container:Directory><rdf:Seq>old motion directory</rdf:Seq></Container:Directory>
   <hdr:Extra hdr:value="1">kept</hdr:Extra>
  </rdf:Description>
 </rdf:RDF>
</x:xmpmeta>"#;
        let still = replace_motion_declaration(Some(existing), None).unwrap();
        let text = std::str::from_utf8(&still).unwrap();
        assert!(text.contains("hdr:gainmap=\"preserve\"") && text.contains("<hdr:Extra"));
        assert!(!text.contains("MotionPhoto"));
        assert!(!text.contains("MicroVideoOffset"));
        assert!(!text.contains("Container:Directory"));
        let merged = merge_motion_xmp(
            Some(existing),
            "image/heic",
            8,
            None,
            "video/quicktime",
            1234,
            Some(0),
        )
        .unwrap();
        assert!(merged
            .windows(b"hdr:gainmap=\"preserve\"".len())
            .any(|w| w == b"hdr:gainmap=\"preserve\""));
        assert!(merged
            .windows(b"<hdr:Extra".len())
            .any(|w| w == b"<hdr:Extra"));
        assert_eq!(count_occurrences(&merged, b"GCamera:MotionPhoto=\"1\""), 1);
        assert_eq!(
            count_occurrences(&merged, b"Item:Semantic=\"MotionPhoto\""),
            1
        );
        assert_eq!(
            count_occurrences(&merged, b"MotionPhotoPresentationTimestampUs=\"0\""),
            1
        );
        assert!(!merged
            .windows(b"MicroVideoOffset".len())
            .any(|w| w == b"MicroVideoOffset"));
        assert!(!merged
            .windows(b"old motion directory".len())
            .any(|w| w == b"old motion directory"));
    }

    #[test]
    fn xmp_merge_strips_motion_namespaces_independent_of_prefix() {
        let existing = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:gcam="http://ns.google.com/photos/1.0/camera/" xmlns:gcont="http://ns.google.com/photos/1.0/container/" gcam:MotionPhoto="1" gcam:MotionPhotoVersion="1"><gcont:Directory><rdf:Seq/></gcont:Directory></rdf:Description></rdf:RDF></x:xmpmeta>"#;
        let merged =
            merge_motion_xmp(Some(existing), "image/heic", 8, None, "video/mp4", 99, None).unwrap();
        assert!(!merged
            .windows(b"gcam:MotionPhoto".len())
            .any(|w| w == b"gcam:MotionPhoto"));
        assert!(!merged
            .windows(b"<gcont:Directory".len())
            .any(|w| w == b"<gcont:Directory"));
        assert_eq!(count_occurrences(&merged, b"GCamera:MotionPhoto=\"1\""), 1);
        assert!(!merged
            .windows(b"MotionPhotoPresentationTimestampUs".len())
            .any(|w| w == b"MotionPhotoPresentationTimestampUs"));
    }

    #[test]
    fn xmp_merge_rejects_dtd_malformed_and_non_rdf_input() {
        for existing in [
            &b"<!DOCTYPE x><x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"></rdf:RDF></x:xmpmeta>"[..],
            &b"<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"></x:xmpmeta>"[..],
            &b"<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"></x:xmpmeta>"[..],
        ] {
            assert!(merge_motion_xmp(Some(existing), "image/heic", 8, None, "video/mp4", 1, None).is_err());
        }
    }

    #[test]
    fn jpeg_xmp_directory_orders_primary_gainmap_then_motion() {
        let xmp = merge_google_jpeg_motion_xmp(None, Some(777), "video/quicktime", 999, Some(12))
            .unwrap();
        let text = String::from_utf8(xmp).unwrap();
        let primary = text.find("Item:Semantic=\"Primary\"").unwrap();
        let gainmap = text.find("Item:Semantic=\"GainMap\"").unwrap();
        let motion = text.find("Item:Semantic=\"MotionPhoto\"").unwrap();
        assert!(primary < gainmap && gainmap < motion);
        assert!(text.contains("Item:Length=\"777\""));
        assert!(text.contains("Item:Length=\"999\""));
        assert!(text.contains("Item:Mime=\"video/quicktime\""));
        assert_eq!(text.matches("Item:Padding=").count(), 1, "{text}");
        assert!(text.contains("Item:Padding=\"0\""), "{text}");
        assert!(merge_google_jpeg_motion_xmp(None, Some(0), "video/mp4", 1, None).is_err());
    }

    #[test]
    fn same_stem_candidate_decision_reports_ambiguity_before_missing_half() {
        let heic_a = PathBuf::from("IMG_AMB.heic");
        let heic_b = PathBuf::from("IMG_AMB.HEIC");
        let mov_a = PathBuf::from("IMG_AMB.mov");
        let mov_b = PathBuf::from("IMG_AMB.MOV");

        assert_eq!(
            same_stem_candidate_decision(&[heic_a.clone()], &[mov_a.clone()]).unwrap(),
            (heic_a.clone(), mov_a.clone())
        );
        let two_stills =
            same_stem_candidate_decision(&[heic_a.clone(), heic_b.clone()], &[]).unwrap_err();
        assert!(two_stills.contains("ambiguous"), "{two_stills}");
        let two_videos =
            same_stem_candidate_decision(&[], &[mov_a.clone(), mov_b.clone()]).unwrap_err();
        assert!(two_videos.contains("ambiguous"), "{two_videos}");
        let two_stills_one_mov =
            same_stem_candidate_decision(&[heic_a.clone(), heic_b], &[mov_a.clone()]).unwrap_err();
        assert!(
            two_stills_one_mov.contains("ambiguous"),
            "{two_stills_one_mov}"
        );
        assert!(same_stem_candidate_decision(&[heic_a], &[])
            .unwrap_err()
            .contains("no same-stem MOV"));
        assert!(same_stem_candidate_decision(&[], &[mov_a])
            .unwrap_err()
            .contains("no same-stem HEIC"));
    }
}
