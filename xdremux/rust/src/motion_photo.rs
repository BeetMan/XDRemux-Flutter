//! Cross-platform Android/OPPO Motion Photo parsing.
//!
//! Ported from upstream XDRemux v1.4 `xdremux_py/motion_photo.py` (MIT,
//! 21Z121Z1/XDRemux). Understands Android Motion Photo V1 (XMP
//! `Container:Directory`), legacy MicroVideo, HEIF `mpvd` payloads, and the
//! OPPO LPEX extensions used by ColorOS 15/16, and the appended-video form
//! observed on Huawei Mate 70/OpenHarmony.
//!
//! Everything works on in-memory bytes; the photo files we handle are at most
//! a few tens of MB and the rest of the pipeline already buffers whole files.

use serde_json::json;

const MAX_XMP_SCAN_BYTES: usize = 4 * 1024 * 1024;
const MAX_DIRECTORY_ITEMS: usize = 64;
const MAX_METADATA_STRING: usize = 4096;
const MAX_LPEX_JSON_BYTES: usize = 256 * 1024;
const MAX_VENDOR_TAIL_SCAN_BYTES: u64 = 512 * 1024 * 1024;

/// Checked half-open byte range `[start, end)`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ByteRange {
    pub start: u64,
    pub end: u64,
}

impl ByteRange {
    pub fn new(start: u64, end: u64) -> Result<Self, String> {
        if end < start {
            return Err("invalid Motion Photo byte range".into());
        }
        Ok(Self { start, end })
    }
    pub fn length(self) -> u64 {
        self.end - self.start
    }
}

/// One entry of the XMP `Container:Directory`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MotionPhotoItem {
    pub mime: String,
    pub semantic: String,
    pub length: u64,
    pub padding: u64,
}

/// OPPO LPEX vendor metadata (ColorOS Live Photo extensions).
#[derive(Debug, Clone, Default)]
pub struct OppoMetadata {
    pub cover_frame_pts_us: Option<i64>,
    pub version: i64,
    pub matrix_count: i64,
    pub video_width: Option<u32>,
    pub video_height: Option<u32>,
    pub origin_photo_width: Option<u32>,
    pub origin_photo_height: Option<u32>,
    pub photo_crop_factor: Option<f64>,
    pub stream_count: u32,
    /// ColorOS 16+ still-image crop/EIS homographies (row-major 3x3).
    pub photo_crop_matrix: Option<[f64; 9]>,
    pub photo_eis_matrix: Option<[f64; 9]>,
    /// ColorOS 16+ axis crop factors (EIS compensation scale source).
    pub photo_eis_crop_factor: Option<[f64; 2]>,
    pub eis_crop_factor: Option<[f64; 2]>,
}

/// Video & audio stream details extracted from embedded MP4 tracks.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct VideoStreamDetails {
    pub width: u32,
    pub height: u32,
    pub duration_ms: u64,
    pub frame_count: u32,
    pub fps: f64,
    pub codec: String,
    pub has_audio: bool,
    pub audio_codec: Option<String>,
    pub audio_channels: Option<u16>,
    pub audio_sample_rate: Option<u32>,
    pub audio_duration_ms: Option<u64>,
}

/// Read-only metadata observed in Mate 70/OpenHarmony appended-video files.
///
/// These fields identify the container variant and its cover-frame candidate;
/// they do not claim that the Huawei timed metadata is an Apple Live Photo
/// contract.
#[derive(Debug, Clone, Default)]
pub struct HuaweiMotionMetadata {
    pub cover_time_ms: Option<f64>,
    pub start_time_ms: Option<i64>,
    pub video_id: Option<String>,
    pub deferred_video_enhance_flag: Option<bool>,
}

/// Fully resolved Motion Photo layout.
#[derive(Debug, Clone)]
pub struct MotionPhotoAsset {
    /// "androidMotionPhotoV1" | "androidHeifMotionPhotoV1" |
    /// "legacyMicroVideoV1b" | "oppoLivePhoto" |
    /// "huaweiOpenHarmonyMotionPhoto"
    pub source_kind: String,
    pub items: Vec<MotionPhotoItem>,
    pub still_range: ByteRange,
    pub video_range: ByteRange,
    pub presentation_timestamp_us: Option<i64>,
    pub presentation_source: Option<String>,
    pub vendor_metadata: Option<OppoMetadata>,
    pub huawei_metadata: Option<HuaweiMotionMetadata>,
}

impl MotionPhotoAsset {
    /// JSON summary for the FFI report (basic ranges and XMP).
    pub fn to_json(&self) -> serde_json::Value {
        let is_dual = self.source_kind == "oppoLivePhoto"
            && self
                .vendor_metadata
                .as_ref()
                .map(|m| m.stream_count >= 2)
                .unwrap_or(false);
        let mut v = json!({
            "isMotionPhoto": true,
            "sourceKind": self.source_kind,
            "stillStart": self.still_range.start,
            "stillEnd": self.still_range.end,
            "videoStart": self.video_range.start,
            "videoEnd": self.video_range.end,
            "isDualStream": is_dual,
            "items": self
                .items
                .iter()
                .map(|it| json!({
                    "mime": it.mime,
                    "semantic": it.semantic,
                    "length": it.length,
                    "padding": it.padding,
                }))
                .collect::<Vec<_>>(),
        });
        if let Some(pts) = self.presentation_timestamp_us {
            v["presentationTimestampUs"] = pts.into();
            if let Some(src) = &self.presentation_source {
                v["presentationSource"] = src.clone().into();
            }
        }
        if let Some(meta) = &self.vendor_metadata {
            v["oppoMetadata"] = json!({
                "coverFramePtsUs": meta.cover_frame_pts_us,
                "version": meta.version,
                "matrixCount": meta.matrix_count,
                "videoWidth": meta.video_width,
                "videoHeight": meta.video_height,
                "originPhotoWidth": meta.origin_photo_width,
                "originPhotoHeight": meta.origin_photo_height,
                "photoCropFactor": meta.photo_crop_factor,
                "streamCount": meta.stream_count,
            });
        }
        if let Some(meta) = &self.huawei_metadata {
            v["huaweiMetadata"] = json!({
                "coverTimeMs": meta.cover_time_ms,
                "startTimeMs": meta.start_time_ms,
                "videoId": meta.video_id,
                "deferredVideoEnhanceFlag": meta.deferred_video_enhance_flag,
            });
        }
        v
    }

    /// Extended JSON summary that parses the embedded MP4 video and audio tracks.
    pub fn to_json_with_media(&self, data: &[u8]) -> serde_json::Value {
        let mut v = self.to_json();
        let primary = primary_video_range(data, self);
        let (video, split_primary) = trimmed_video_ranges(data, self.video_range, primary);
        v["hasSeparatePrimaryVideo"] = (video != split_primary).into();
        let p_start = primary.start as usize;
        let p_end = primary.end as usize;
        if p_end <= data.len() && p_start < p_end {
            let stream0_data = &data[p_start..p_end];
            let clean0 = split_primary.length() as usize;
            if let Some(details) = parse_stream_details(&stream0_data[..clean0]) {
                v["videoWidth"] = details.width.into();
                v["videoHeight"] = details.height.into();
                v["durationMs"] = details.duration_ms.into();
                v["fps"] = details.fps.into();
                v["frameCount"] = details.frame_count.into();
                v["videoCodec"] = details.codec.into();
                v["hasAudio"] = details.has_audio.into();
                if let Some(ac) = details.audio_codec {
                    v["audioCodec"] = ac.into();
                }
                if let Some(ch) = details.audio_channels {
                    v["audioChannels"] = ch.into();
                }
                if let Some(sr) = details.audio_sample_rate {
                    v["audioSampleRate"] = sr.into();
                }
                if let Some(ad) = details.audio_duration_ms {
                    v["audioDurationMs"] = ad.into();
                }
            }
            v["primaryBytes"] = primary.length().into();
        }
        let is_dual = self.source_kind == "oppoLivePhoto"
            && self
                .vendor_metadata
                .as_ref()
                .map(|m| m.stream_count >= 2)
                .unwrap_or(false)
            && self.video_range.end > primary.end;
        v["isDualStream"] = is_dual.into();
        if is_dual {
            let s_start = primary.end as usize;
            let s_end = self.video_range.end as usize;
            if s_end <= data.len() && s_start < s_end {
                let stream1_data = &data[s_start..s_end];
                v["secondaryBytes"] = (self.video_range.end - primary.end).into();
                let clean1 = standalone_bmff_length(stream1_data).unwrap_or(stream1_data.len());
                if let Some(s1_details) = parse_stream_details(&stream1_data[..clean1]) {
                    v["secondaryWidth"] = s1_details.width.into();
                    v["secondaryHeight"] = s1_details.height.into();
                    v["secondaryFps"] = s1_details.fps.into();
                }
            }
        }
        v
    }
}

// ---------------------------------------------------------------------------
// XMP extraction & parsing
// ---------------------------------------------------------------------------

fn extract_xmp_prefix(data: &[u8]) -> Result<Option<&[u8]>, String> {
    let prefix = &data[..data.len().min(MAX_XMP_SCAN_BYTES)];
    let starts = [
        find_sub(prefix, b"<x:xmpmeta"),
        find_sub(prefix, b"<xmpmeta"),
    ]
    .into_iter()
    .flatten()
    .collect::<Vec<_>>();
    let Some(&start) = starts.iter().min() else {
        return Ok(None);
    };
    let mut ends: Vec<usize> = Vec::new();
    for closing in [&b"</x:xmpmeta>"[..], &b"</xmpmeta>"[..]] {
        if let Some(pos) = find_sub(&prefix[start..], closing) {
            ends.push(start + pos + closing.len());
        }
    }
    if ends.is_empty() {
        return Err("Motion Photo XMP is malformed or exceeds safety limit".into());
    }
    let end = *ends.iter().min().unwrap();
    Ok(Some(&prefix[start..end]))
}

fn find_sub(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn local_name(name: &str) -> &str {
    if let Some(rest) = name.strip_prefix('{') {
        if let Some(idx) = rest.find('}') {
            return &rest[idx + 1..];
        }
    }
    name.rsplit(':').next().unwrap_or(name)
}

struct StandardXmp {
    enabled: bool,
    version: Option<i64>,
    timestamp: Option<i64>,
    legacy_offset: Option<u64>,
    items: Vec<MotionPhotoItem>,
}

fn parse_standard_xmp(xmp: &[u8]) -> Result<StandardXmp, String> {
    let upper: Vec<u8> = xmp.iter().map(|b| b.to_ascii_uppercase()).collect();
    if find_sub(&upper, b"<!DOCTYPE").is_some() || find_sub(&upper, b"<!ENTITY").is_some() {
        return Err("DTD/entity declarations are forbidden in Motion Photo XMP".into());
    }
    let text = std::str::from_utf8(xmp).map_err(|_| "Motion Photo XMP is not UTF-8".to_string())?;
    let mut reader = quick_xml::Reader::from_str(text);
    reader.config_mut().check_end_names = false;

    let mut desc_attrs: Vec<(String, String)> = Vec::new();
    let mut items: Vec<MotionPhotoItem> = Vec::new();
    let mut inside_directory = false;

    loop {
        match reader.read_event() {
            Ok(quick_xml::events::Event::Start(e)) | Ok(quick_xml::events::Event::Empty(e)) => {
                let name = e.name().as_ref().to_string();
                let local = local_name(&name).to_string();
                let mut attrs: Vec<(String, String)> = Vec::new();
                for attr in e.attributes().flatten() {
                    let key = attr.key.as_ref().to_string();
                    // XMP attributes in Motion Photo files are machine-generated
                    // plain ASCII (numbers and MIME types); entity unescaping is
                    // not needed for the fields we consume.
                    let value = attr.value.as_ref().to_string();
                    attrs.push((local_name(&key).to_string(), value));
                }
                if local == "Directory" {
                    inside_directory = true;
                } else if local == "Description" {
                    desc_attrs.extend(attrs);
                } else if inside_directory && local == "Item" {
                    let get = |k: &str| -> Option<String> {
                        attrs.iter().find(|(n, _)| n == k).map(|(_, v)| v.clone())
                    };
                    let mime = get("Mime").unwrap_or_default();
                    let semantic = get("Semantic").unwrap_or_default();
                    if mime.is_empty() || semantic.is_empty() {
                        return Err("Motion Photo container item lacks Mime/Semantic".into());
                    }
                    if mime.len() > MAX_METADATA_STRING || semantic.len() > MAX_METADATA_STRING {
                        return Err("Motion Photo metadata string exceeds safety limit".into());
                    }
                    items.push(MotionPhotoItem {
                        mime,
                        semantic,
                        length: checked_nonnegative(get("Length").as_deref())?,
                        padding: checked_nonnegative(get("Padding").as_deref())?,
                    });
                    if items.len() > MAX_DIRECTORY_ITEMS {
                        return Err("Motion Photo directory exceeds item limit".into());
                    }
                }
            }
            Ok(quick_xml::events::Event::End(e)) => {
                if local_name(e.name().as_ref()) == "Directory" {
                    inside_directory = false;
                }
            }
            Ok(quick_xml::events::Event::Eof) => break,
            Err(_) => return Err("Motion Photo XMP is malformed".into()),
            _ => {}
        }
    }

    let attr = |name: &str| -> Option<String> {
        desc_attrs
            .iter()
            .find(|(n, _)| n == name)
            .map(|(_, v)| v.clone())
    };
    let enabled =
        attr("MotionPhoto").as_deref() == Some("1") || attr("MicroVideo").as_deref() == Some("1");
    let version = attr("MotionPhotoVersion").and_then(|v| v.parse::<i64>().ok());
    let mut timestamp: Option<i64> = None;
    for name in [
        "MotionPhotoPresentationTimestampUs",
        "MicroVideoPresentationTimestampUs",
    ] {
        if let Some(raw) = attr(name) {
            let value: i64 = raw
                .parse()
                .map_err(|_| "invalid Motion Photo presentation timestamp".to_string())?;
            timestamp = if value == -1 { None } else { Some(value) };
            break;
        }
    }
    let legacy_offset = match attr("MicroVideoOffset") {
        Some(raw) => Some(checked_nonnegative(Some(&raw))?),
        None => None,
    };
    Ok(StandardXmp {
        enabled,
        version,
        timestamp,
        legacy_offset,
        items,
    })
}

fn checked_nonnegative(value: Option<&str>) -> Result<u64, String> {
    let Some(v) = value else { return Ok(0) };
    if v.len() > 32 {
        return Err("Motion Photo integer metadata is too long".into());
    }
    v.parse::<u64>()
        .map_err(|_| "invalid Motion Photo integer metadata".to_string())
}

fn validate_directory(items: &[MotionPhotoItem]) -> Result<(), String> {
    if items.len() < 2 || items.len() > MAX_DIRECTORY_ITEMS {
        return Err("invalid Motion Photo container directory".into());
    }
    if !items[0].semantic.eq_ignore_ascii_case("primary") || items[0].length != 0 {
        return Err("Motion Photo must begin with one zero-length Primary item".into());
    }
    if items[1..]
        .iter()
        .any(|it| it.semantic.eq_ignore_ascii_case("primary"))
    {
        return Err("Motion Photo contains multiple Primary items".into());
    }
    let motion: Vec<usize> = items
        .iter()
        .enumerate()
        .filter(|(_, it)| it.semantic.eq_ignore_ascii_case("motionphoto"))
        .map(|(i, _)| i)
        .collect();
    if motion != [items.len() - 1] {
        return Err("MotionPhoto resource must be unique and last".into());
    }
    let last = &items[items.len() - 1];
    let mime = last.mime.to_ascii_lowercase();
    if (mime != "video/mp4" && mime != "video/quicktime") || last.length == 0 {
        return Err("invalid MotionPhoto video resource".into());
    }
    if items[1..].iter().any(|it| it.padding != 0) {
        return Err("secondary Motion Photo padding is unsupported".into());
    }
    Ok(())
}

/// Tightly packed Android JPEG resources, walked from EOF backwards.
fn jpeg_resource_ranges(
    items: &[MotionPhotoItem],
    file_size: u64,
) -> Result<Vec<ByteRange>, String> {
    validate_directory(items)?;
    let n = items.len();
    let mut starts = vec![0u64; n];
    let mut ends = vec![0u64; n];
    let mut cursor = file_size;
    for index in (0..n).rev() {
        let item = &items[index];
        let end = cursor;
        if index == 0 {
            if end < item.padding {
                return Err("Motion Photo primary padding exceeds file size".into());
            }
            let unpadded = end - item.padding;
            starts[index] = 0;
            ends[index] = unpadded;
            cursor = 0;
        } else {
            if cursor < item.length {
                return Err("Motion Photo item range exceeds file size".into());
            }
            let start = cursor - item.length;
            starts[index] = start;
            ends[index] = end;
            cursor = start;
        }
    }
    if starts[0] != 0 || ends[n - 1] != file_size {
        return Err("invalid Motion Photo resource ranges".into());
    }
    Ok((0..n)
        .map(|i| ByteRange {
            start: starts[i],
            end: ends[i],
        })
        .collect())
}

// ---------------------------------------------------------------------------
// ISO BMFF helpers
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
struct BoxHeaderLite {
    offset: u64,
    size: u64,
    kind: [u8; 4],
    header_size: u64,
}

impl BoxHeaderLite {
    fn payload_offset(&self) -> u64 {
        self.offset + self.header_size
    }
    fn end(&self) -> u64 {
        self.offset + self.size
    }
}

fn read_box_header(data: &[u8], offset: u64, upper_bound: u64) -> Option<BoxHeaderLite> {
    if offset + 8 > upper_bound || upper_bound as usize > data.len() {
        return None;
    }
    let off = offset as usize;
    let size32 = u32::from_be_bytes([data[off], data[off + 1], data[off + 2], data[off + 3]]);
    let kind = [data[off + 4], data[off + 5], data[off + 6], data[off + 7]];
    let (size, header_size) = if size32 == 1 {
        if offset + 16 > upper_bound {
            return None;
        }
        (
            u64::from_be_bytes([
                data[off + 8],
                data[off + 9],
                data[off + 10],
                data[off + 11],
                data[off + 12],
                data[off + 13],
                data[off + 14],
                data[off + 15],
            ]),
            16u64,
        )
    } else if size32 == 0 {
        (upper_bound - offset, 8u64)
    } else {
        (size32 as u64, 8u64)
    };
    if size < header_size || offset + size > upper_bound {
        return None;
    }
    Some(BoxHeaderLite {
        offset,
        size,
        kind,
        header_size,
    })
}

fn is_ftyp_start(data: &[u8], offset: u64, upper_bound: u64) -> bool {
    let Some(b) = read_box_header(data, offset, upper_bound) else {
        return false;
    };
    if &b.kind != b"ftyp" || b.size < b.header_size + 8 {
        return false;
    }
    let p = b.payload_offset() as usize;
    data.len() >= p + 4 && data[p..p + 4].iter().all(|&v| (0x20..=0x7e).contains(&v))
}

/// All plausible ftyp offsets within `range`, validated as box starts.
fn ftyp_offsets(data: &[u8], range: ByteRange) -> Vec<u64> {
    let mut out = Vec::new();
    if range.end as usize > data.len() || range.end <= range.start + 12 {
        return out;
    }
    let slice = &data[range.start as usize..range.end as usize];
    let mut pos = 0usize;
    while let Some(found) = find_sub(&slice[pos..], b"ftyp") {
        let abs_in_slice = pos + found;
        pos = abs_in_slice + 4;
        if abs_in_slice >= 4 {
            let candidate = range.start + (abs_in_slice - 4) as u64;
            if candidate < range.end && is_ftyp_start(data, candidate, range.end) {
                if !out.contains(&candidate) {
                    out.push(candidate);
                }
            }
        }
    }
    out.sort_unstable();
    out
}

/// Walk a complete top-level ISO-BMFF range. Unlike `ftyp_offsets`, this
/// rejects a coincidental `ftyp` byte sequence inside an mdat payload.
fn top_level_boxes(data: &[u8], range: ByteRange) -> Result<Vec<BoxHeaderLite>, String> {
    if range.start > range.end || range.end > data.len() as u64 {
        return Err("ISO-BMFF range is outside the input".into());
    }
    let mut boxes = Vec::new();
    let mut cursor = range.start;
    while cursor < range.end {
        if boxes.len() >= 4096 {
            return Err("too many ISO-BMFF top-level boxes".into());
        }
        let b = read_box_header(data, cursor, range.end).ok_or("invalid ISO-BMFF top-level box")?;
        cursor = b.end();
        boxes.push(b);
    }
    Ok(boxes)
}

/// Return direct children of a box. `full_box` skips the version/flags word
/// used by containers such as `meta` before walking their children.
fn child_boxes(data: &[u8], parent: &BoxHeaderLite, full_box: bool) -> Option<Vec<BoxHeaderLite>> {
    let start = parent
        .payload_offset()
        .checked_add(if full_box { 4 } else { 0 })?;
    if start > parent.end() {
        return None;
    }
    let mut children = Vec::new();
    let mut cursor = start;
    while cursor < parent.end() {
        let child = read_box_header(data, cursor, parent.end())?;
        cursor = child.end();
        children.push(child);
    }
    Some(children)
}

fn is_heif_ftyp(data: &[u8], ftyp: &BoxHeaderLite) -> bool {
    if &ftyp.kind != b"ftyp" || ftyp.size < ftyp.header_size + 8 {
        return false;
    }
    let start = ftyp.payload_offset() as usize;
    let end = ftyp.end() as usize;
    let Some(payload) = data.get(start..end) else {
        return false;
    };
    let is_heif_brand = |brand: &[u8]| {
        brand == b"heic"
            || brand == b"heix"
            || brand == b"heis"
            || brand == b"hevs"
            || brand == b"mif1"
            || brand == b"msf1"
    };
    is_heif_brand(&payload[..4])
        || (payload.len() >= 8 && payload[8..].chunks_exact(4).any(is_heif_brand))
}

fn mdta_keys(data: &[u8], keys: &BoxHeaderLite) -> Option<Vec<String>> {
    let start = keys.payload_offset() as usize;
    let end = keys.end() as usize;
    if start.checked_add(8)? > end {
        return None;
    }
    let count = u32::from_be_bytes(data[start + 4..start + 8].try_into().ok()?) as usize;
    if count > 256 {
        return None;
    }
    let mut cursor = start + 8;
    let mut names = Vec::with_capacity(count);
    for _ in 0..count {
        if cursor.checked_add(8)? > end {
            return None;
        }
        let size = u32::from_be_bytes(data[cursor..cursor + 4].try_into().ok()?) as usize;
        if size < 8 || cursor.checked_add(size)? > end {
            return None;
        }
        let name = String::from_utf8_lossy(&data[cursor + 8..cursor + size])
            .trim_end_matches('\0')
            .to_string();
        names.push(name);
        cursor += size;
    }
    Some(names)
}

fn mdta_values(
    data: &[u8],
    ilst: &BoxHeaderLite,
    keys: &[String],
) -> Option<Vec<(String, Vec<u8>)>> {
    let mut values = Vec::new();
    for item in child_boxes(data, ilst, false)? {
        let id = u32::from_be_bytes(item.kind);
        if id == 0 {
            continue;
        }
        let Some(name) = keys.get(id as usize - 1) else {
            continue;
        };
        let Some(data_box) = child_boxes(data, &item, false)?
            .into_iter()
            .find(|child| &child.kind == b"data")
        else {
            continue;
        };
        let start = data_box.payload_offset().checked_add(8)? as usize;
        let end = data_box.end() as usize;
        if start <= end && end <= data.len() && end - start <= MAX_METADATA_STRING {
            values.push((name.clone(), data[start..end].to_vec()));
        }
    }
    Some(values)
}

/// Parse the direct `moov/meta/keys+ilst` metadata used by OpenHarmony's
/// appended video. The values are diagnostic only; unknown keys are ignored.
fn parse_huawei_movie_metadata(data: &[u8], moov: &BoxHeaderLite) -> HuaweiMotionMetadata {
    let mut values = Vec::new();
    let Some(moov_children) = child_boxes(data, moov, false) else {
        return HuaweiMotionMetadata::default();
    };
    let mut metas: Vec<BoxHeaderLite> = moov_children
        .iter()
        .filter(|child| &child.kind == b"meta")
        .copied()
        .collect();
    // Be tolerant of a vendor placing the mdta metadata under udta.
    for udta in moov_children.iter().filter(|child| &child.kind == b"udta") {
        if let Some(children) = child_boxes(data, udta, false) {
            metas.extend(children.into_iter().filter(|child| &child.kind == b"meta"));
        }
    }
    for meta in metas {
        let Some(children) = child_boxes(data, &meta, true) else {
            continue;
        };
        let Some(keys) = children.iter().find(|child| &child.kind == b"keys") else {
            continue;
        };
        let Some(ilst) = children.iter().find(|child| &child.kind == b"ilst") else {
            continue;
        };
        let Some(names) = mdta_keys(data, keys) else {
            continue;
        };
        if let Some(parsed) = mdta_values(data, ilst, &names) {
            values = parsed;
            break;
        }
    }

    let text = |name: &str| -> Option<String> {
        values
            .iter()
            .find(|(key, _)| key == name)
            .and_then(|(_, value)| std::str::from_utf8(value).ok())
            .map(|value| value.trim_end_matches('\0').to_string())
    };
    // OpenHarmony stores this float32 in network/big-endian order; the
    // neighbouring string metadata is ordinary UTF-8/ASCII.
    let cover_time_ms = values
        .iter()
        .find(|(key, value)| key == "com.openharmony.covertime" && value.len() == 4)
        .and_then(|(_, value)| {
            let value = f32::from_be_bytes(value[..4].try_into().ok()?) as f64;
            (value.is_finite() && value >= 0.0).then_some(value)
        });
    let start_time_ms = text("com.openharmony.starttime").and_then(|value| value.parse().ok());
    let video_id = text("com.openharmony.videoId")
        .filter(|value| !value.is_empty() && value.len() <= MAX_METADATA_STRING);
    let deferred_video_enhance_flag =
        text("com.openharmony.deferredVideoEnhanceFlag").and_then(|value| match value.as_str() {
            "0" => Some(false),
            "1" => Some(true),
            _ => None,
        });
    HuaweiMotionMetadata {
        cover_time_ms,
        start_time_ms,
        video_id,
        deferred_video_enhance_flag,
    }
}

fn milliseconds_to_microseconds(value: Option<f64>) -> Option<i64> {
    let value = value? * 1000.0;
    (value.is_finite() && value >= 0.0 && value <= i64::MAX as f64).then_some(value.round() as i64)
}

/// Mate 70/OpenHarmony dynamic photos keep the HEIF still as the first set of
/// top-level boxes and append a complete MP4 (`ftyp`/`mdat`/`moov`) afterwards.
/// This is deliberately conservative: both the HEIF prefix and the vendor
/// `covertime`/`videoId` metadata must be present before classification.
fn parse_huawei_appended_motion_photo(data: &[u8]) -> Result<Option<MotionPhotoAsset>, String> {
    if data.len() < 24 {
        return Ok(None);
    }
    let Some(first_ftyp) = read_box_header(data, 0, data.len() as u64) else {
        return Ok(None);
    };
    if !is_heif_ftyp(data, &first_ftyp) {
        return Ok(None);
    }
    let has_openharmony_marker = find_sub(data, b"com.openharmony.covertime").is_some()
        && find_sub(data, b"com.openharmony.videoId").is_some();
    if !has_openharmony_marker {
        return Ok(None);
    }

    // Android HEIC exports keep the original video metadata inside mpvd.
    // Only a second top-level ftyp starts a native OpenHarmony movie.
    let mut cursor = first_ftyp.end();
    while let Some(b) = read_box_header(data, cursor, data.len() as u64) {
        match &b.kind {
            b"mpvd" => return Ok(None),
            b"ftyp" => break,
            _ => cursor = b.end(),
        }
    }

    let full_range = ByteRange::new(0, data.len() as u64)?;
    let offsets = ftyp_offsets(data, full_range);
    for video_start in offsets.into_iter().filter(|offset| *offset > 0) {
        let video_range = ByteRange::new(video_start, data.len() as u64)?;
        let clean_len = match standalone_bmff_length(&data[video_start as usize..]) {
            Ok(length) => length,
            Err(_) => continue,
        };
        let clean_end = video_start.saturating_add(clean_len as u64);
        let Ok(boxes) = top_level_boxes(data, ByteRange::new(video_start, clean_end)?) else {
            continue;
        };
        if boxes.first().map(|box_| &box_.kind) != Some(b"ftyp")
            || boxes.iter().filter(|box_| &box_.kind == b"ftyp").count() != 1
            || !boxes.iter().any(|box_| &box_.kind == b"mdat")
        {
            continue;
        }
        let Some(moov) = boxes.iter().find(|box_| &box_.kind == b"moov") else {
            continue;
        };
        let metadata = parse_huawei_movie_metadata(data, moov);
        if metadata.cover_time_ms.is_none() || metadata.video_id.is_none() {
            continue;
        }
        let still_range = ByteRange::new(0, video_start)?;
        let items = vec![
            MotionPhotoItem {
                mime: "image/heic".into(),
                semantic: "Primary".into(),
                length: 0,
                padding: 0,
            },
            MotionPhotoItem {
                mime: "video/mp4".into(),
                semantic: "MotionPhoto".into(),
                length: video_range.length(),
                padding: 0,
            },
        ];
        return Ok(Some(MotionPhotoAsset {
            source_kind: "huaweiOpenHarmonyMotionPhoto".into(),
            items,
            still_range,
            video_range,
            presentation_timestamp_us: milliseconds_to_microseconds(metadata.cover_time_ms),
            presentation_source: metadata
                .cover_time_ms
                .map(|_| "huaweiOpenHarmony".to_string()),
            vendor_metadata: None,
            huawei_metadata: Some(metadata),
        }));
    }

    Err("Huawei OpenHarmony Motion Photo has no valid appended MP4".into())
}

fn heif_ranges(
    data: &[u8],
    items: &[MotionPhotoItem],
    file_size: u64,
) -> Result<(ByteRange, ByteRange), String> {
    validate_directory(items)?;
    let primary = &items[0];
    let motion = &items[items.len() - 1];
    let mime = primary.mime.to_ascii_lowercase();
    if (mime != "image/heic" && mime != "image/heif") || primary.padding != 8 {
        return Err("HEIF Motion Photo requires Primary padding=8".into());
    }
    let mut boxes: Vec<BoxHeaderLite> = Vec::new();
    let mut cursor = 0u64;
    while cursor < file_size {
        if boxes.len() >= 4096 {
            return Err("too many HEIF top-level boxes".into());
        }
        let b = read_box_header(data, cursor, file_size).ok_or("invalid HEIF top-level box")?;
        cursor = b.end();
        boxes.push(b);
    }
    if boxes.first().map(|b| &b.kind) != Some(b"ftyp") {
        return Err("HEIF Motion Photo lacks ftyp".into());
    }
    let mpvd: Vec<&BoxHeaderLite> = boxes.iter().filter(|b| &b.kind == b"mpvd").collect();
    if mpvd.len() != 1 {
        return Err("HEIF Motion Photo must contain one mpvd box".into());
    }
    let b = mpvd[0];
    let payload_start = b.payload_offset();
    if file_size.checked_sub(motion.length) != Some(payload_start) {
        return Err("HEIF Motion Photo directory does not point at mpvd payload".into());
    }
    if !is_ftyp_start(data, payload_start, b.end()) {
        return Err("mpvd payload is not ISO BMFF video".into());
    }
    Ok((
        ByteRange::new(0, b.offset)?,
        ByteRange::new(payload_start, b.end())?,
    ))
}

// ---------------------------------------------------------------------------
// Standard Android parsing
// ---------------------------------------------------------------------------

pub(crate) fn parse_android_motion_photo(data: &[u8]) -> Result<Option<MotionPhotoAsset>, String> {
    if data.len() < 16 {
        return Err("Motion Photo input is too small".into());
    }
    let Some(xmp) = extract_xmp_prefix(data)? else {
        return Ok(None);
    };
    let parsed = parse_standard_xmp(xmp)?;
    if !parsed.enabled {
        return Ok(None);
    }
    let size = data.len() as u64;
    let (items, still_range, video_range, source_kind, presentation_source);
    if !parsed.items.is_empty() {
        if parsed.version != Some(1) {
            return Err(format!(
                "unsupported Motion Photo version: {:?}",
                parsed.version
            ));
        }
        let first_mime = parsed.items[0].mime.to_ascii_lowercase();
        if first_mime == "image/heic" || first_mime == "image/heif" {
            let (still, video) = heif_ranges(data, &parsed.items, size)?;
            still_range = still;
            video_range = video;
            source_kind = "androidHeifMotionPhotoV1";
        } else {
            let ranges = jpeg_resource_ranges(&parsed.items, size)?;
            video_range = ranges[ranges.len() - 1];
            still_range = ByteRange::new(0, video_range.start)?;
            if !is_ftyp_start(data, video_range.start, video_range.end) {
                return Err("Motion Photo video is not a valid ISO BMFF stream".into());
            }
            source_kind = "androidMotionPhotoV1";
        }
        items = parsed.items.clone();
        presentation_source = parsed.timestamp.map(|_| "androidXMP".to_string());
    } else if let Some(legacy_offset) = parsed.legacy_offset {
        if legacy_offset == 0 || legacy_offset > size {
            return Err("invalid legacy MicroVideo offset".into());
        }
        video_range = ByteRange::new(size - legacy_offset, size)?;
        still_range = ByteRange::new(0, video_range.start)?;
        if !is_ftyp_start(data, video_range.start, video_range.end) {
            return Err("legacy MicroVideo payload is not ISO BMFF".into());
        }
        items = vec![
            MotionPhotoItem {
                mime: "image/jpeg".into(),
                semantic: "Primary".into(),
                length: 0,
                padding: 0,
            },
            MotionPhotoItem {
                mime: "video/mp4".into(),
                semantic: "MotionPhoto".into(),
                length: legacy_offset,
                padding: 0,
            },
        ];
        source_kind = "legacyMicroVideoV1b";
        presentation_source = parsed.timestamp.map(|_| "legacyMicroVideoXMP".to_string());
    } else {
        return Err("Motion Photo directory is missing".into());
    }
    Ok(Some(MotionPhotoAsset {
        source_kind: source_kind.into(),
        items,
        still_range,
        video_range,
        presentation_timestamp_us: parsed.timestamp,
        presentation_source,
        vendor_metadata: None,
        huawei_metadata: None,
    }))
}

// ---------------------------------------------------------------------------
// OPPO LPEX
// ---------------------------------------------------------------------------

fn extract_balanced_json(data: &[u8], brace: usize) -> Option<&[u8]> {
    let mut depth = 0i32;
    let mut in_string = false;
    let mut escaping = false;
    let end = (brace + MAX_LPEX_JSON_BYTES + 1).min(data.len());
    for (index, &byte) in data[brace..end].iter().enumerate() {
        let i = brace + index;
        if in_string {
            if escaping {
                escaping = false;
            } else if byte == b'\\' {
                escaping = true;
            } else if byte == b'"' {
                in_string = false;
            }
            continue;
        }
        match byte {
            b'"' => in_string = true,
            b'{' => depth += 1,
            b'}' => {
                depth -= 1;
                if depth == 0 {
                    return Some(&data[brace..=i]);
                }
                if depth < 0 {
                    return None;
                }
            }
            _ => {}
        }
    }
    None
}

fn parse_lpex_object(raw: &[u8]) -> Option<OppoMetadata> {
    let obj: serde_json::Value = serde_json::from_slice(raw).ok()?;
    let obj = obj.as_object()?;
    let integer = |name: &str| -> Option<i64> {
        match obj.get(name) {
            Some(serde_json::Value::Number(n)) => n.as_i64(),
            _ => None,
        }
    };
    let size_pair = |name: &str| -> (Option<u32>, Option<u32>) {
        let Some(arr) = obj.get(name).and_then(|v| v.as_array()) else {
            return (None, None);
        };
        if arr.len() < 2 {
            return (None, None);
        }
        let (w, h) = (arr[0].as_u64(), arr[1].as_u64());
        match (w, h) {
            (Some(w), Some(h)) if w > 0 && h > 0 => (Some(w as u32), Some(h as u32)),
            _ => (None, None),
        }
    };
    let (vw, vh) = size_pair("videoSize");
    let (ow, oh) = size_pair("originPhotoSize");
    let matrix = |name: &str| -> Option<[f64; 9]> {
        let arr = obj.get(name)?.as_array()?;
        if arr.len() != 9 {
            return None;
        }
        let mut out = [0.0; 9];
        for (i, v) in arr.iter().enumerate() {
            out[i] = v.as_f64().filter(|x| x.is_finite())?;
        }
        Some(out)
    };
    let pair2 = |name: &str| -> Option<[f64; 2]> {
        let arr = obj.get(name)?.as_array()?;
        if arr.is_empty() || arr.len() > 8 {
            return None;
        }
        let x = arr[0].as_f64().filter(|v| v.is_finite())?;
        let y = arr
            .get(1)
            .and_then(|v| v.as_f64())
            .filter(|v| v.is_finite())
            .unwrap_or(x);
        Some([x, y])
    };
    Some(OppoMetadata {
        cover_frame_pts_us: integer("coverFramePts"),
        version: integer("version").unwrap_or(0),
        matrix_count: integer("matrixCount").unwrap_or(0),
        video_width: vw,
        video_height: vh,
        origin_photo_width: ow,
        origin_photo_height: oh,
        photo_crop_factor: obj.get("photoCropFactor").and_then(|v| v.as_f64()),
        stream_count: 1,
        photo_crop_matrix: matrix("photoCropMatrix"),
        photo_eis_matrix: matrix("photoEisMatrix"),
        photo_eis_crop_factor: pair2("photoEisCropFactor"),
        eis_crop_factor: pair2("eisCropFactor"),
    })
}

fn parse_oppo_lpex(data: &[u8]) -> Option<OppoMetadata> {
    let needles: [&[u8]; 3] = [
        b"lpexLivePhotoExtension",
        b"LivePhotoExtension",
        b"pexLivePhotoExtension",
    ];
    for needle in needles {
        let mut search = 0usize;
        while let Some(found) = find_sub(&data[search..], needle) {
            let abs = search + found;
            let after = abs + needle.len();
            let brace_end = (after + 33).min(data.len());
            if let Some(rel_brace) = find_sub(&data[after..brace_end], b"{") {
                let brace = after + rel_brace;
                if let Some(raw) = extract_balanced_json(data, brace) {
                    if let Some(parsed) = parse_lpex_object(raw) {
                        return Some(parsed);
                    }
                }
            }
            search = after;
        }
    }
    None
}

// ---------------------------------------------------------------------------
// OPPO fallback (vendor tail heuristics)
// ---------------------------------------------------------------------------

fn xmp_integer(text: &str, names: &[&str]) -> Option<i64> {
    for name in names {
        // <name>123</name>
        if let Some(open_end) = find_sub(text.as_bytes(), format!("<{name}>").as_bytes()) {
            let rest = &text[open_end + name.len() + 2..];
            if let Some(close) = rest.find("</") {
                if let Ok(v) = rest[..close].trim().parse::<i64>() {
                    return Some(v);
                }
            }
        }
        // name="123" or name='123'
        for quote in ['"', '\''] {
            let needle = format!("{name}={quote}");
            if let Some(pos) = find_sub(text.as_bytes(), needle.as_bytes()) {
                let rest = &text[pos + needle.len()..];
                if let Some(end) = rest.find(quote) {
                    if let Ok(v) = rest[..end].trim().parse::<i64>() {
                        return Some(v);
                    }
                }
            }
            // name = "123"
            let needle2 = format!("{name} = {quote}");
            if let Some(pos) = find_sub(text.as_bytes(), needle2.as_bytes()) {
                let rest = &text[pos + needle2.len()..];
                if let Some(end) = rest.find(quote) {
                    if let Ok(v) = rest[..end].trim().parse::<i64>() {
                        return Some(v);
                    }
                }
            }
        }
    }
    None
}

fn oppo_fallback(data: &[u8], lpex: Option<&OppoMetadata>) -> Option<MotionPhotoAsset> {
    let text = extract_xmp_prefix(data)
        .ok()
        .flatten()
        .map(|x| String::from_utf8_lossy(x).into_owned())
        .unwrap_or_default();
    let lower = text.to_ascii_lowercase();
    let has_signature = lpex.is_some()
        || text.contains("OpCamera:")
        || lower.contains("oppo")
        || lower.contains("oplus");
    if !has_signature {
        return None;
    }
    let size = data.len() as u64;
    let tail = ByteRange {
        start: size.saturating_sub(MAX_VENDOR_TAIL_SCAN_BYTES),
        end: size,
    };
    let offsets = ftyp_offsets(data, tail);
    if offsets.is_empty() {
        return None;
    }

    let mut declared_lengths: Vec<u64> = Vec::new();
    // Length="123" / Item:Length="123" / <...Length>123</...>
    let bytes = text.as_bytes();
    let mut pos = 0usize;
    while let Some(found) = find_sub(&bytes[pos..], b"Length") {
        let abs = pos + found;
        let rest = &text[abs + 6..];
        let rest_trim = rest.trim_start_matches([' ', '=', '"', '\'', '>']);
        let digits: String = rest_trim
            .chars()
            .take_while(|c| c.is_ascii_digit())
            .collect();
        if let Ok(v) = digits.parse::<u64>() {
            if v > 100_000 {
                declared_lengths.push(v);
            }
        }
        pos = abs + 6;
    }
    for name in ["OpCamera:VideoLength", "GCamera:VideoLength", "VideoLength"] {
        if let Some(v) = xmp_integer(&text, &[name]) {
            if v > 100_000 {
                declared_lengths.push(v as u64);
            }
        }
    }
    let presentation = xmp_integer(
        &text,
        &[
            "GCamera:MotionPhotoPresentationTimestampUs",
            "MotionPhotoPresentationTimestampUs",
            "GCamera:MicroVideoPresentationTimestampUs",
        ],
    );

    let (video_start, stream_count) =
        if lpex.map(|l| l.version >= 1).unwrap_or(false) && offsets.len() >= 2 {
            (offsets[offsets.len() - 2], 2u32)
        } else {
            let mut start = None;
            let mut lengths = declared_lengths.clone();
            lengths.sort_unstable_by(|a, b| b.cmp(a));
            for length in lengths {
                if length > 0 && length <= size && is_ftyp_start(data, size - length, size) {
                    start = Some(size - length);
                    break;
                }
            }
            (start.unwrap_or(offsets[offsets.len() - 1]), 1u32)
        };

    let mut metadata = lpex.cloned().unwrap_or_default();
    metadata.stream_count = stream_count;
    let selected = presentation.or(metadata.cover_frame_pts_us);
    let source_name = if presentation.is_some() {
        Some("androidXMP".to_string())
    } else {
        metadata
            .cover_frame_pts_us
            .map(|_| "oppoCoverFrame".to_string())
    };
    let video_range = ByteRange::new(video_start, size).ok()?;
    Some(MotionPhotoAsset {
        source_kind: "oppoLivePhoto".into(),
        items: vec![
            MotionPhotoItem {
                mime: "image/jpeg".into(),
                semantic: "Primary".into(),
                length: 0,
                padding: 0,
            },
            MotionPhotoItem {
                mime: "video/mp4".into(),
                semantic: "MotionPhoto".into(),
                length: video_range.length(),
                padding: 0,
            },
        ],
        still_range: ByteRange::new(0, video_start).ok()?,
        video_range,
        presentation_timestamp_us: selected,
        presentation_source: source_name,
        vendor_metadata: Some(metadata),
        huawei_metadata: None,
    })
}

/// Extract OPPO LPEX metadata from any container bytes (used by the Live
/// Photo movie writer for the still-image transform).
pub fn parse_oppo_lpex_pub(data: &[u8]) -> Option<OppoMetadata> {
    parse_oppo_lpex(data)
}

// ---------------------------------------------------------------------------
// Public entry points
// ---------------------------------------------------------------------------

/// Parse a Motion Photo from in-memory bytes. Returns Ok(None) for ordinary
/// photos, Ok(Some(asset)) for recognized Motion Photos, Err for malformed
/// Motion-Photo-looking inputs.
pub fn parse_motion_photo(data: &[u8]) -> Result<Option<MotionPhotoAsset>, String> {
    if let Some(asset) = parse_huawei_appended_motion_photo(data)? {
        return Ok(Some(asset));
    }
    let lpex = parse_oppo_lpex(data);
    let base = match parse_android_motion_photo(data) {
        Ok(base) => base,
        Err(e) => {
            return oppo_fallback(data, lpex.as_ref()).map_or(Err(e), |a| Ok(Some(a)));
        }
    };
    let Some(base) = base else {
        return Ok(oppo_fallback(data, lpex.as_ref()));
    };
    let Some(lpex) = lpex else {
        return Ok(Some(base));
    };
    let size = data.len() as u64;
    let tail = ByteRange {
        start: size.saturating_sub(MAX_VENDOR_TAIL_SCAN_BYTES),
        end: size,
    };
    let offsets = ftyp_offsets(data, tail);
    let mut metadata = lpex;
    let (still_range, video_range) = if metadata.version >= 1 && offsets.len() >= 2 {
        metadata.stream_count = 2;
        (
            ByteRange::new(0, offsets[offsets.len() - 2])?,
            ByteRange::new(offsets[offsets.len() - 2], size)?,
        )
    } else {
        let inside = offsets
            .iter()
            .filter(|&&o| base.video_range.start <= o && o < base.video_range.end)
            .count();
        metadata.stream_count = inside.max(1) as u32;
        (base.still_range, base.video_range)
    };
    let (selected, selected_source) = match base.presentation_timestamp_us {
        Some(pts) => (Some(pts), base.presentation_source.clone()),
        None => (
            metadata.cover_frame_pts_us,
            metadata
                .cover_frame_pts_us
                .map(|_| "oppoCoverFrame".to_string()),
        ),
    };
    Ok(Some(MotionPhotoAsset {
        source_kind: "oppoLivePhoto".into(),
        items: base.items,
        still_range,
        video_range,
        presentation_timestamp_us: selected,
        presentation_source: selected_source,
        vendor_metadata: Some(metadata),
        huawei_metadata: None,
    }))
}

/// For OPPO dual-stream files, the primary (higher quality) video is the
/// second stream; everything else maps to the full video range.
pub fn primary_video_range(data: &[u8], asset: &MotionPhotoAsset) -> ByteRange {
    let dual = asset.source_kind == "oppoLivePhoto"
        && asset
            .vendor_metadata
            .as_ref()
            .map(|m| m.stream_count >= 2)
            .unwrap_or(false);
    if !dual {
        return asset.video_range;
    }
    let offsets = ftyp_offsets(data, asset.video_range);
    if offsets.len() < 2 {
        return asset.video_range;
    }
    ByteRange {
        start: offsets[offsets.len() - 2],
        end: offsets[offsets.len() - 1],
    }
}

pub(crate) fn split_video_ranges(data: &[u8], asset: &MotionPhotoAsset) -> (ByteRange, ByteRange) {
    trimmed_video_ranges(data, asset.video_range, primary_video_range(data, asset))
}

// A dual-stream source can yield the same standalone MP4 for both ranges.
fn trimmed_video_ranges(
    data: &[u8],
    video: ByteRange,
    primary: ByteRange,
) -> (ByteRange, ByteRange) {
    let trim_bmff = |range: ByteRange| -> ByteRange {
        let start = range.start as usize;
        let end = range.end as usize;
        if start < end && end <= data.len() {
            if let Ok(len) = standalone_bmff_length(&data[start..end]) {
                if len > 0 {
                    return ByteRange {
                        start: range.start,
                        end: range.start + len as u64,
                    };
                }
            }
        }
        range
    };
    let clean = trim_bmff(video);
    (
        clean,
        if video == primary {
            clean
        } else {
            trim_bmff(primary)
        },
    )
}

/// Length of the complete standalone BMFF prefix of an embedded video
/// stream. Some ColorOS Stream-1 payloads and Huawei OpenHarmony appended
/// movies carry opaque vendor bytes after the last complete box; those are
/// excluded. Ported from upstream
/// `motion_video.standalone_bmff_length`.
pub fn standalone_bmff_length(data: &[u8]) -> Result<usize, String> {
    let file_size = data.len();
    let mut offset = 0usize;
    let mut kinds: Vec<[u8; 4]> = Vec::new();
    while offset < file_size {
        let parsed = read_box_header(data, offset as u64, file_size as u64)
            .filter(|b| b.kind.iter().all(|&v| (0x20..=0x7e).contains(&v)));
        match parsed {
            Some(b) => {
                let has = |k: &[u8; 4]| kinds.iter().any(|x| x == k);
                if kinds.is_empty() && &b.kind != b"ftyp" {
                    return Err("embedded video does not begin with ftyp".into());
                }
                if !kinds.is_empty()
                    && &b.kind == b"ftyp"
                    && has(b"ftyp")
                    && has(b"moov")
                    && has(b"mdat")
                {
                    break;
                }
                kinds.push(b.kind);
                offset += b.size as usize;
            }
            None => {
                let has = |k: &[u8; 4]| kinds.iter().any(|x| x == k);
                if has(b"ftyp") && has(b"moov") && has(b"mdat") {
                    break;
                }
                return Err(format!("invalid ISO-BMFF data at offset {offset}"));
            }
        }
    }
    let has = |k: &[u8; 4]| kinds.iter().any(|x| x == k);
    if !has(b"ftyp") || !has(b"moov") || !has(b"mdat") {
        return Err("embedded video lacks required ftyp/moov/mdat boxes".into());
    }
    Ok(offset)
}

/// Inspect an embedded MP4/MOV byte slice and extract video/audio track details.
pub fn parse_stream_details(data: &[u8]) -> Option<VideoStreamDetails> {
    let mut offset = 0usize;
    let mut moov_range: Option<(usize, usize)> = None;
    while offset + 8 <= data.len() {
        let size32 = u32::from_be_bytes(data[offset..offset + 4].try_into().unwrap());
        let kind = &data[offset + 4..offset + 8];
        let (size, header_size) = if size32 == 1 {
            if offset + 16 > data.len() {
                break;
            }
            (
                u64::from_be_bytes(data[offset + 8..offset + 16].try_into().unwrap()) as usize,
                16usize,
            )
        } else if size32 == 0 {
            (data.len() - offset, 8usize)
        } else {
            (size32 as usize, 8usize)
        };
        if size < header_size || offset + size > data.len() {
            break;
        }
        if kind == b"moov" {
            moov_range = Some((offset, offset + size));
            break;
        }
        offset += size;
    }

    let (moov_start, moov_end) = moov_range?;
    let moov = &data[moov_start..moov_end];

    let mut movie_timescale = 1000u32;
    let mut movie_duration = 0u64;
    let mut details = VideoStreamDetails::default();

    let mut cursor = 8usize;
    while cursor + 8 <= moov.len() {
        let sz = u32::from_be_bytes(moov[cursor..cursor + 4].try_into().unwrap()) as usize;
        let kd = &moov[cursor + 4..cursor + 8];
        if sz < 8 || cursor + sz > moov.len() {
            break;
        }

        if kd == b"mvhd" && sz >= 32 {
            let ver = moov[cursor + 8];
            if ver == 0 && sz >= 28 {
                movie_timescale =
                    u32::from_be_bytes(moov[cursor + 20..cursor + 24].try_into().unwrap());
                movie_duration =
                    u32::from_be_bytes(moov[cursor + 24..cursor + 28].try_into().unwrap()) as u64;
            } else if ver == 1 && sz >= 40 {
                movie_timescale =
                    u32::from_be_bytes(moov[cursor + 28..cursor + 32].try_into().unwrap());
                movie_duration =
                    u64::from_be_bytes(moov[cursor + 32..cursor + 40].try_into().unwrap());
            }
        } else if kd == b"trak" {
            let trak = &moov[cursor..cursor + sz];
            parse_trak_into(trak, &mut details);
        }
        cursor += sz;
    }

    if movie_timescale > 0 && movie_duration > 0 && details.duration_ms == 0 {
        details.duration_ms = (movie_duration * 1000) / movie_timescale as u64;
    }

    Some(details)
}

fn parse_trak_into(trak: &[u8], out: &mut VideoStreamDetails) {
    let mut toff = 8usize;
    let mut handler = [0u8; 4];
    let mut tkhd_w = 0u32;
    let mut tkhd_h = 0u32;
    let mut sample_count = 0u32;
    let mut codec = String::new();
    let mut media_ts = 0u32;
    let mut media_dur = 0u64;
    let mut audio_ch = 0u16;
    let mut audio_sr = 0u32;

    while toff + 8 <= trak.len() {
        let sz = u32::from_be_bytes(trak[toff..toff + 4].try_into().unwrap()) as usize;
        let kd = &trak[toff + 4..toff + 8];
        if sz < 8 || toff + sz > trak.len() {
            break;
        }

        if kd == b"tkhd" {
            let ver = trak[toff + 8];
            let w_off = if ver == 0 { toff + 84 } else { toff + 96 };
            if w_off + 8 <= toff + sz {
                let w_fix = u32::from_be_bytes(trak[w_off..w_off + 4].try_into().unwrap());
                let h_fix = u32::from_be_bytes(trak[w_off + 4..w_off + 8].try_into().unwrap());
                tkhd_w = w_fix >> 16;
                tkhd_h = h_fix >> 16;
            }
        } else if kd == b"mdia" {
            let mdia = &trak[toff..toff + sz];
            let mut moff = 8usize;
            while moff + 8 <= mdia.len() {
                let msz = u32::from_be_bytes(mdia[moff..moff + 4].try_into().unwrap()) as usize;
                let mkd = &mdia[moff + 4..moff + 8];
                if msz < 8 || moff + msz > mdia.len() {
                    break;
                }

                if mkd == b"hdlr" && msz >= 20 {
                    handler.copy_from_slice(&mdia[moff + 16..moff + 20]);
                } else if mkd == b"mdhd" {
                    let ver = mdia[moff + 8];
                    if ver == 0 && msz >= 28 {
                        media_ts =
                            u32::from_be_bytes(mdia[moff + 20..moff + 24].try_into().unwrap());
                        media_dur =
                            u32::from_be_bytes(mdia[moff + 24..moff + 28].try_into().unwrap())
                                as u64;
                    } else if ver == 1 && msz >= 40 {
                        media_ts =
                            u32::from_be_bytes(mdia[moff + 28..moff + 32].try_into().unwrap());
                        media_dur =
                            u64::from_be_bytes(mdia[moff + 32..moff + 40].try_into().unwrap());
                    }
                } else if mkd == b"minf" {
                    let minf = &mdia[moff..moff + msz];
                    let mut ioff = 8usize;
                    while ioff + 8 <= minf.len() {
                        let isz =
                            u32::from_be_bytes(minf[ioff..ioff + 4].try_into().unwrap()) as usize;
                        let ikd = &minf[ioff + 4..ioff + 8];
                        if isz < 8 || ioff + isz > minf.len() {
                            break;
                        }

                        if ikd == b"stbl" {
                            let stbl = &minf[ioff..ioff + isz];
                            let mut soff = 8usize;
                            while soff + 8 <= stbl.len() {
                                let ssz =
                                    u32::from_be_bytes(stbl[soff..soff + 4].try_into().unwrap())
                                        as usize;
                                let skd = &stbl[soff + 4..soff + 8];
                                if ssz < 8 || soff + ssz > stbl.len() {
                                    break;
                                }

                                if skd == b"stsz" && ssz >= 20 {
                                    sample_count = u32::from_be_bytes(
                                        stbl[soff + 16..soff + 20].try_into().unwrap(),
                                    );
                                } else if skd == b"stsd" && ssz >= 24 {
                                    let entry_count = u32::from_be_bytes(
                                        stbl[soff + 12..soff + 16].try_into().unwrap(),
                                    );
                                    if entry_count > 0 && soff + 24 <= soff + ssz {
                                        let entry_start = soff + 16;
                                        let entry_sz = u32::from_be_bytes(
                                            stbl[entry_start..entry_start + 4].try_into().unwrap(),
                                        )
                                            as usize;
                                        if entry_sz >= 8 && entry_start + entry_sz <= soff + ssz {
                                            codec = String::from_utf8_lossy(
                                                &stbl[entry_start + 4..entry_start + 8],
                                            )
                                            .to_string();
                                            if &handler == b"soun" && entry_sz >= 36 {
                                                audio_ch = u16::from_be_bytes(
                                                    stbl[entry_start + 24..entry_start + 26]
                                                        .try_into()
                                                        .unwrap(),
                                                );
                                                audio_sr = u32::from_be_bytes(
                                                    stbl[entry_start + 32..entry_start + 36]
                                                        .try_into()
                                                        .unwrap(),
                                                ) >> 16;
                                            } else if &handler == b"vide" && entry_sz >= 32 {
                                                let w = u16::from_be_bytes(
                                                    stbl[entry_start + 32..entry_start + 34]
                                                        .try_into()
                                                        .unwrap(),
                                                )
                                                    as u32;
                                                let h = u16::from_be_bytes(
                                                    stbl[entry_start + 34..entry_start + 36]
                                                        .try_into()
                                                        .unwrap(),
                                                )
                                                    as u32;
                                                if w > 0 && h > 0 {
                                                    tkhd_w = w;
                                                    tkhd_h = h;
                                                }
                                            }
                                        }
                                    }
                                }
                                soff += ssz;
                            }
                        }
                        ioff += isz;
                    }
                }
                moff += msz;
            }
        }
        toff += sz;
    }

    if &handler == b"vide" {
        out.width = tkhd_w;
        out.height = tkhd_h;
        out.frame_count = sample_count;
        out.codec = codec;
        if media_ts > 0 && media_dur > 0 {
            let dur_sec = media_dur as f64 / media_ts as f64;
            if dur_sec > 0.0 {
                out.fps = (sample_count as f64 / dur_sec * 100.0).round() / 100.0;
            }
            if out.duration_ms == 0 {
                out.duration_ms = (media_dur * 1000) / media_ts as u64;
            }
        }
    } else if &handler == b"soun" {
        out.has_audio = true;
        out.audio_codec = Some(codec);
        out.audio_channels = if audio_ch > 0 { Some(audio_ch) } else { None };
        out.audio_sample_rate = if audio_sr > 0 { Some(audio_sr) } else { None };
        if media_ts > 0 && media_dur > 0 {
            out.audio_duration_ms = Some((media_dur * 1000) / media_ts as u64);
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn make_ftyp_stream(payload_len: usize) -> Vec<u8> {
        // ftyp(isom) box + free payload
        let mut v = Vec::new();
        v.extend_from_slice(&24u32.to_be_bytes());
        v.extend_from_slice(b"ftyp");
        v.extend_from_slice(b"isom");
        v.extend_from_slice(&0u32.to_be_bytes());
        v.extend_from_slice(b"isom");
        v.extend_from_slice(b"mp41");
        let free_len = 8 + payload_len;
        v.extend_from_slice(&(free_len as u32).to_be_bytes());
        v.extend_from_slice(b"free");
        v.extend(std::iter::repeat(0u8).take(payload_len));
        v
    }

    fn jpeg_motion_xmp(video_len: u64, padding: u64) -> String {
        format!(
            r#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:GCamera="http://ns.google.com/photos/1.0/camera/" GCamera:MotionPhoto="1" GCamera:MotionPhotoVersion="1" GCamera:MotionPhotoPresentationTimestampUs="1265580"><Container:Directory><rdf:Seq><rdf:li rdf:parseType="Resource"><Container:Item Item:Mime="image/jpeg" Item:Semantic="Primary" Item:Length="0" Item:Padding="{padding}"/></rdf:li><rdf:li rdf:parseType="Resource"><Container:Item Item:Mime="video/mp4" Item:Semantic="MotionPhoto" Item:Length="{video_len}" Item:Padding="0"/></rdf:li></rdf:Seq></Container:Directory></rdf:Description></rdf:RDF></x:xmpmeta>"#
        )
    }

    fn build_jpeg_motion_photo() -> Vec<u8> {
        let video = make_ftyp_stream(200);
        let xmp = jpeg_motion_xmp(video.len() as u64, 0);
        let mut data = vec![0xFF, 0xD8];
        data.extend(std::iter::repeat(0xABu8).take(2048));
        data.extend_from_slice(&[0xFF, 0xD9]);
        data.extend_from_slice(xmp.as_bytes());
        data.extend_from_slice(&video);
        data
    }

    #[test]
    fn parses_jpeg_motion_photo_v1() {
        let data = build_jpeg_motion_photo();
        let asset = parse_motion_photo(&data)
            .expect("parse ok")
            .expect("is motion photo");
        assert_eq!(asset.source_kind, "androidMotionPhotoV1");
        assert_eq!(asset.presentation_timestamp_us, Some(1_265_580));
        assert_eq!(asset.presentation_source.as_deref(), Some("androidXMP"));
        let video = &data[asset.video_range.start as usize..asset.video_range.end as usize];
        assert!(is_ftyp_start(video, 0, video.len() as u64));
        assert_eq!(asset.still_range.start, 0);
        assert_eq!(asset.still_range.end, asset.video_range.start);
        // still payload is the JPEG+XMP part
        assert!(asset.still_range.length() > 2048);
    }

    #[test]
    fn parses_legacy_micro_video() {
        let video = make_ftyp_stream(100);
        let xmp = format!(
            r#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:GCamera="http://ns.google.com/photos/1.0/camera/" GCamera:MicroVideo="1" GCamera:MicroVideoVersion="1" GCamera:MicroVideoOffset="{}" GCamera:MicroVideoPresentationTimestampUs="42"/></rdf:RDF></x:xmpmeta>"#,
            video.len()
        );
        let mut data = vec![0xFF, 0xD8];
        data.extend(std::iter::repeat(0xCDu8).take(1024));
        data.extend_from_slice(&[0xFF, 0xD9]);
        data.extend_from_slice(xmp.as_bytes());
        data.extend_from_slice(&video);
        let asset = parse_motion_photo(&data)
            .expect("parse ok")
            .expect("is motion photo");
        assert_eq!(asset.source_kind, "legacyMicroVideoV1b");
        assert_eq!(asset.video_range.length(), video.len() as u64);
        assert_eq!(asset.presentation_timestamp_us, Some(42));
    }

    fn make_box(kind: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut v = Vec::new();
        v.extend_from_slice(&((payload.len() + 8) as u32).to_be_bytes());
        v.extend_from_slice(kind);
        v.extend_from_slice(payload);
        v
    }

    fn make_mdta_meta() -> Vec<u8> {
        let names = [
            b"com.openharmony.covertime".as_slice(),
            b"com.openharmony.deferredVideoEnhanceFlag".as_slice(),
            b"com.openharmony.starttime".as_slice(),
            b"com.openharmony.videoId".as_slice(),
        ];
        let values: [&[u8]; 4] = [
            &1234.5f32.to_be_bytes(),
            b"0",
            b"1788718230582",
            b"20260907021031595",
        ];
        let mut keys_payload = vec![0, 0, 0, 0]; // version + flags
        keys_payload.extend_from_slice(&(names.len() as u32).to_be_bytes());
        for name in names {
            keys_payload.extend_from_slice(&((name.len() + 8) as u32).to_be_bytes());
            keys_payload.extend_from_slice(b"mdta");
            keys_payload.extend_from_slice(name);
        }
        let keys = make_box(b"keys", &keys_payload);
        let mut ilst_payload = Vec::new();
        for (index, value) in values.into_iter().enumerate() {
            let mut data_payload = vec![0; 8]; // data type + locale
            data_payload.extend_from_slice(value);
            let data = make_box(b"data", &data_payload);
            let item_id = (index as u32 + 1).to_be_bytes();
            ilst_payload.extend_from_slice(&make_box(&item_id, &data));
        }
        let ilst = make_box(b"ilst", &ilst_payload);
        let mut meta_payload = vec![0, 0, 0, 0]; // meta version + flags
        meta_payload.extend_from_slice(&make_box(b"hdlr", &[0; 8]));
        meta_payload.extend_from_slice(&keys);
        meta_payload.extend_from_slice(&ilst);
        make_box(b"meta", &meta_payload)
    }

    fn build_huawei_openharmony_motion_photo() -> Vec<u8> {
        let mut still_ftyp_payload = Vec::new();
        still_ftyp_payload.extend_from_slice(b"heic");
        still_ftyp_payload.extend_from_slice(&[0; 4]);
        still_ftyp_payload.extend_from_slice(b"heicmif1");
        let mut data = make_box(b"ftyp", &still_ftyp_payload);
        data.extend_from_slice(&make_box(b"meta", &[0; 4]));
        data.extend_from_slice(&make_box(b"mdat", b"heif-still"));

        let mut video_ftyp_payload = Vec::new();
        video_ftyp_payload.extend_from_slice(b"mp42");
        video_ftyp_payload.extend_from_slice(&[0; 4]);
        video_ftyp_payload.extend_from_slice(b"isommp42");
        data.extend_from_slice(&make_box(b"ftyp", &video_ftyp_payload));
        data.extend_from_slice(&make_box(b"free", &[]));
        data.extend_from_slice(&make_box(b"mdat", b"video-samples"));
        data.extend_from_slice(&make_box(b"moov", &make_mdta_meta()));
        // Mate 70 leaves a 60-byte vendor trailer after moov. It is kept in
        // the reported video range but must be excluded by
        // standalone_bmff_length before a future MOV rewrite.
        data.extend_from_slice(b"v6_f27");
        data.extend(std::iter::repeat(b' ').take(54));
        data
    }

    #[test]
    fn parses_huawei_openharmony_appended_motion_photo() {
        let data = build_huawei_openharmony_motion_photo();
        let asset = parse_motion_photo(&data)
            .expect("parse ok")
            .expect("is Huawei Motion Photo");
        assert_eq!(asset.source_kind, "huaweiOpenHarmonyMotionPhoto");
        assert_eq!(asset.presentation_timestamp_us, Some(1_234_500));
        assert_eq!(
            asset.presentation_source.as_deref(),
            Some("huaweiOpenHarmony")
        );
        assert_eq!(asset.still_range.start, 0);
        assert_eq!(
            &data[asset.video_range.start as usize..asset.video_range.start as usize + 4],
            &(24u32.to_be_bytes())
        );
        let metadata = asset.huawei_metadata.as_ref().expect("Huawei metadata");
        assert_eq!(metadata.cover_time_ms, Some(1234.5));
        assert_eq!(metadata.start_time_ms, Some(1_788_718_230_582));
        assert_eq!(metadata.video_id.as_deref(), Some("20260907021031595"));
        assert_eq!(metadata.deferred_video_enhance_flag, Some(false));
        assert_eq!(
            standalone_bmff_length(
                &data[asset.video_range.start as usize..asset.video_range.end as usize]
            )
            .expect("standalone MP4"),
            asset.video_range.length() as usize - 60
        );
        let json = asset.to_json();
        assert_eq!(json["huaweiMetadata"]["coverTimeMs"], 1234.5);
    }

    #[test]
    fn ordinary_heif_with_appended_mp4_is_not_huawei_motion_photo() {
        let mut data = build_huawei_openharmony_motion_photo();
        let marker = b"com.openharmony.videoId";
        let marker_start = find_sub(&data, marker).expect("test marker");
        data[marker_start..marker_start + marker.len()].fill(b'x');
        assert!(parse_motion_photo(&data).expect("parse ok").is_none());
    }

    #[test]
    fn parses_heif_mpvd_motion_photo() {
        let video = make_ftyp_stream(150);
        let xmp = format!(
            r#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:GCamera="http://ns.google.com/photos/1.0/camera/" GCamera:MotionPhoto="1" GCamera:MotionPhotoVersion="1"><Container:Directory><rdf:Seq><rdf:li rdf:parseType="Resource"><Container:Item Item:Mime="image/heic" Item:Semantic="Primary" Item:Length="0" Item:Padding="8"/></rdf:li><rdf:li rdf:parseType="Resource"><Container:Item Item:Mime="video/mp4" Item:Semantic="MotionPhoto" Item:Length="{video_len}" Item:Padding="0"/></rdf:li></rdf:Seq></Container:Directory></rdf:Description></rdf:RDF></x:xmpmeta>"#,
            video_len = video.len()
        );
        // XMP must live inside the still part... but _heif_ranges only needs
        // box structure at top level and XMP anywhere in the first 4MB. Place
        // XMP after the still boxes but before mpvd, as a 'free' box payload
        // would break box walk; instead append XMP raw — the top-level box
        // walk requires clean boxes, so keep XMP inside meta payload region.
        // Simplest: rebuild still = ftyp + free(xmp) + meta + mpvd.
        let mut data = make_box(b"ftyp", &{
            let mut f = Vec::new();
            f.extend_from_slice(b"heic");
            f.extend_from_slice(&0u32.to_be_bytes());
            f.extend_from_slice(b"heic");
            f.extend_from_slice(b"mif1");
            f
        });
        data.extend_from_slice(&make_box(b"free", xmp.as_bytes()));
        data.extend_from_slice(&make_box(b"meta", b"\x00\x00\x00\x00"));
        let mpvd_offset = data.len() as u64;
        let mut mpvd = Vec::new();
        mpvd.extend_from_slice(&((8 + video.len()) as u32).to_be_bytes());
        mpvd.extend_from_slice(b"mpvd");
        mpvd.extend_from_slice(&video);
        data.extend_from_slice(&mpvd);
        let asset = parse_motion_photo(&data)
            .expect("parse ok")
            .expect("is motion photo");
        assert_eq!(asset.source_kind, "androidHeifMotionPhotoV1");
        assert_eq!(asset.still_range.end, mpvd_offset);
        assert_eq!(asset.video_range.length(), video.len() as u64);

        let mut oversized = asset.items;
        oversized.last_mut().unwrap().length = data.len() as u64 + 1;
        assert!(heif_ranges(&data, &oversized, data.len() as u64).is_err());
    }

    #[test]
    fn rejects_dtd_in_xmp() {
        let mut data = build_jpeg_motion_photo();
        let marker = b"<rdf:RDF";
        let pos = find_sub(&data, marker).unwrap();
        let mut injected = data[..pos].to_vec();
        injected.extend_from_slice(b"<!DOCTYPE x [<!ENTITY e 'boom'>]>");
        injected.extend_from_slice(&data[pos..]);
        data = injected;
        // DTD rejection happens inside the standard parser; the OPPO fallback
        // has no signature here so parse must surface the error.
        let result = parse_motion_photo(&data);
        assert!(result.is_err(), "DTD must be rejected, got {result:?}");
    }

    #[test]
    fn plain_jpeg_is_not_motion_photo() {
        let mut data = vec![0xFF, 0xD8];
        data.extend(std::iter::repeat(0u8).take(4096));
        data.extend_from_slice(&[0xFF, 0xD9]);
        assert!(parse_motion_photo(&data).expect("ok").is_none());
    }

    #[test]
    fn parses_oppo_dual_stream_fallback() {
        let video1 = make_ftyp_stream(120);
        let video2 = make_ftyp_stream(180);
        let lpex_json =
            br#"{"version":1,"coverFramePts":1634640,"videoSize":[1920,1080],"streamCount":2}"#;
        let xmp = r#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:OpCamera="http://com.oppo/camera" OpCamera:VideoLength="0"/></rdf:RDF></x:xmpmeta>"#;
        let mut data = vec![0xFF, 0xD8];
        data.extend(std::iter::repeat(0x55u8).take(3000));
        data.extend_from_slice(&[0xFF, 0xD9]);
        data.extend_from_slice(xmp.as_bytes());
        data.extend_from_slice(&video1);
        data.extend_from_slice(&video2);
        data.extend_from_slice(b"lpexLivePhotoExtension");
        data.extend_from_slice(lpex_json);
        let asset = parse_motion_photo(&data)
            .expect("parse ok")
            .expect("is motion photo");
        assert_eq!(asset.source_kind, "oppoLivePhoto");
        let meta = asset.vendor_metadata.clone().expect("oppo metadata");
        assert_eq!(meta.stream_count, 2);
        assert_eq!(meta.cover_frame_pts_us, Some(1_634_640));
        assert_eq!(meta.video_width, Some(1920));
        assert_eq!(asset.presentation_timestamp_us, Some(1_634_640));
        assert_eq!(asset.presentation_source.as_deref(), Some("oppoCoverFrame"));
        // video range covers both streams; the primary (high quality) video
        // is the FIRST stream, the second is a proxy (matches upstream's
        // ColorOS 16 fixture expectations).
        let v1_start = asset.video_range.start;
        let primary = primary_video_range(&data, &asset);
        assert_eq!(primary.start, v1_start);
        assert_eq!(primary.length(), video1.len() as u64);
    }

    #[test]
    fn inspects_real_motion_photo_sample_if_present() {
        let sample = r"C:\Users\Beet\Desktop\Find X10\IMG20260910130211.jpg";
        if !std::path::Path::new(sample).exists() {
            return;
        }
        let data = std::fs::read(sample).expect("read sample");
        let asset = parse_motion_photo(&data)
            .expect("parse ok")
            .expect("is motion photo");
        assert_eq!(asset.source_kind, "oppoLivePhoto");
        let json = asset.to_json_with_media(&data);
        assert_eq!(json["isDualStream"], true);
        assert_eq!(json["videoWidth"], 3840);
        assert_eq!(json["videoHeight"], 2880);
        assert_eq!(json["hasAudio"], true);
        assert_eq!(json["audioCodec"], "mp4a");
        assert_eq!(json["audioChannels"], 1);
        assert_eq!(json["audioSampleRate"], 16000);
        assert_eq!(json["secondaryWidth"], 1920);
        assert_eq!(json["secondaryHeight"], 1440);
    }

    #[test]
    fn standalone_bmff_length_stops_before_second_ftyp_stream() {
        let mp4 = |mdat: &[u8]| {
            let mut v = make_box(b"ftyp", b"mp42\0\0\0\0isommp42");
            v.extend_from_slice(&make_box(b"moov", &[]));
            v.extend_from_slice(&make_box(b"mdat", mdat));
            v
        };
        let first = mp4(b"first-stream");
        let second = mp4(b"second-stream-payload");
        let mut combined = first.clone();
        combined.extend_from_slice(&second);
        assert_eq!(
            standalone_bmff_length(&combined).expect("first stream length"),
            first.len()
        );
        let both = ByteRange {
            start: 0,
            end: combined.len() as u64,
        };
        let head = ByteRange {
            start: 0,
            end: first.len() as u64,
        };
        let tail = ByteRange {
            start: head.end,
            end: both.end,
        };
        assert_eq!(trimmed_video_ranges(&combined, both, head), (head, head));
        assert_eq!(trimmed_video_ranges(&combined, both, tail), (head, tail));
    }
}
